"""Local voice assistant router and loopback Brave bridge for GodBrain.

Architecture:
- Layer 1 (CPU, zero GPU): deterministic intent router for OS commands
  ("launch <app>", "kill <app>", status) and Foodora multi-turn deal/order
  commands.
- Layer 2 (optional local mouth on :8888): short spoken fallback when no local
  command matches and the 27B model is running.
- Browser steering: loopback HTTP long-poll bridge on 127.0.0.1:8089 for the
  dedicated `brave_voice_bridge` MV3 extension running inside the user's real
  Brave session. Never clicks final payment/place-order buttons.
"""

from __future__ import annotations

import argparse
import ctypes
import ctypes.wintypes as wintypes
import hmac
import hashlib
import json
import os
import re
import secrets
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

try:
    import winreg
except ImportError:  # pragma: no cover
    winreg = None

REPO_ROOT = Path(__file__).resolve().parents[1]
LOGS_DIR = REPO_ROOT / "logs"
TOKEN_FILE = LOGS_DIR / "voice-bridge-token.txt"
STATE_FILE = LOGS_DIR / "voice-state.json"
HISTORY_FILE = LOGS_DIR / "voice-assistant.jsonl"
APPS_FILE = LOGS_DIR / "voice-apps.json"
DESK_VOICE_EXE = REPO_ROOT / "godbrain_core" / "cpp_tools" / "desk-voice.exe"

VOICE_DOOR_URL = "http://127.0.0.1:8001"
KERNEL_URL = "http://127.0.0.1:8083"
MOUTH_URL = "http://127.0.0.1:8888"
DEFAULT_BRIDGE_PORT = 8089
DEFAULT_VOICE = "en_US-lessac-medium"

PROTECTED_PROCESSES = frozenset({
    "system",
    "idle",
    "registry",
    "smss.exe",
    "csrss.exe",
    "wininit.exe",
    "winlogon.exe",
    "services.exe",
    "lsass.exe",
    "svchost.exe",
    "dwm.exe",
    "explorer.exe",
    "fontdrvhost.exe",
    "sihost.exe",
    "taskhostw.exe",
    "runtimebroker.exe",
    "conhost.exe",
    "audiodg.exe",
    "godbrain-kernel.exe",
    "memory-store.exe",
    "rag-service.exe",
    "rag-rebuild.exe",
    "mongod.exe",
    "cs2.exe",
    "tailscaled.exe",
    "tailscale.exe",
    "sshd.exe",
    "rustdesk.exe",
    "pwsh.exe",
    "powershell.exe",
    "python.exe",
    "pythonw.exe",
    "desk-voice.exe",
    "desk-monitor.exe",
    "desk-airplay.exe",
    "desk-shell.exe",
    "cmd.exe",
    "windowsterminal.exe",
})

BUILTIN_APP_ALIASES: dict[str, dict[str, object]] = {
    "brave": {
        "exe": "brave.exe",
        "paths": [
            r"C:\Program Files\BraveSoftware\Brave-Browser\Application\brave.exe",
            r"C:\Program Files (x86)\BraveSoftware\Brave-Browser\Application\brave.exe",
        ],
    },
    "brave browser": {
        "exe": "brave.exe",
        "paths": [
            r"C:\Program Files\BraveSoftware\Brave-Browser\Application\brave.exe",
        ],
    },
    "notepad": {"exe": "notepad.exe", "paths": [r"C:\Windows\System32\notepad.exe"]},
    "calculator": {"exe": "CalculatorApp.exe", "launch": "calc.exe"},
    "calc": {"exe": "CalculatorApp.exe", "launch": "calc.exe"},
    "explorer": {"exe": "explorer.exe", "paths": [r"C:\Windows\explorer.exe"]},
    "file explorer": {"exe": "explorer.exe", "paths": [r"C:\Windows\explorer.exe"]},
    "task manager": {"exe": "Taskmgr.exe", "paths": [r"C:\Windows\System32\Taskmgr.exe"]},
    "powershell": {"exe": "pwsh.exe", "paths": [r"C:\pwsh\pwsh.exe"]},
    "pwsh": {"exe": "pwsh.exe", "paths": [r"C:\pwsh\pwsh.exe"]},
    "terminal": {"exe": "pwsh.exe", "paths": [r"C:\pwsh\pwsh.exe"]},
    "steam": {
        "exe": "steam.exe",
        "paths": [r"C:\Program Files (x86)\Steam\steam.exe", r"C:\Program Files\Steam\steam.exe"],
    },
    "discord": {
        "exe": "Discord.exe",
        "paths": [os.path.expandvars(r"%LOCALAPPDATA%\Discord\Update.exe")],
        "args": ["--processStart", "Discord.exe"],
    },
    "spotify": {
        "exe": "Spotify.exe",
        "paths": [os.path.expandvars(r"%APPDATA%\Spotify\Spotify.exe")],
    },
    "vs code": {
        "exe": "Code.exe",
        "paths": [
            os.path.expandvars(r"%LOCALAPPDATA%\Programs\Microsoft VS Code\Code.exe"),
            r"C:\Program Files\Microsoft VS Code\Code.exe",
        ],
    },
    "vscode": {
        "exe": "Code.exe",
        "paths": [
            os.path.expandvars(r"%LOCALAPPDATA%\Programs\Microsoft VS Code\Code.exe"),
            r"C:\Program Files\Microsoft VS Code\Code.exe",
        ],
    },
    "paint": {"exe": "mspaint.exe", "paths": [r"C:\Windows\System32\mspaint.exe"]},
    "vlc": {
        "exe": "vlc.exe",
        "paths": [r"C:\Program Files\VideoLAN\VLC\vlc.exe", r"C:\Program Files (x86)\VideoLAN\VLC\vlc.exe"],
    },
    "foodora": {
        "exe": "brave.exe",
        "paths": [r"C:\Program Files\BraveSoftware\Brave-Browser\Application\brave.exe"],
        "args": ["https://www.foodora.se/"],
    },
}

FOOD_SYNONYMS: dict[str, list[str]] = {
    "burger": ["burgare", "burger", "hamburgare", "cheeseburger", "smash"],
    "burgers": ["burgare", "burger", "hamburgare", "cheeseburger", "smash"],
    "pizza": ["pizza", "pizzeria"],
    "chicken": ["kyckling", "chicken", "wings"],
    "sushi": ["sushi"],
    "kebab": ["kebab", "gyros", "shawarma"],
    "salad": ["sallad", "salad"],
    "thai": ["thai"],
    "indian": ["indiskt", "indian", "curry"],
    "tacos": ["tacos", "mexikanskt", "burrito"],
    "sandwich": ["smörgås", "smörgåsar", "macka", "sub"],
    "pasta": ["pasta", "italienskt"],
    "coffee": ["kaffe", "café", "cafe"],
}

MODIFIER_SYNONYMS: dict[str, list[str]] = {
    "pickle": ["pickle", "pickles", "saltgurka", "inlagd gurka", "gurka"],
    "pickles": ["pickle", "pickles", "saltgurka", "inlagd gurka", "gurka"],
    "burger patty": ["patty", "puck", "köttpuck", "extra kött", "extra puck", "kött", "biff", "dubbel"],
    "patty": ["patty", "puck", "köttpuck", "extra kött", "extra puck", "kött", "biff"],
    "extra patty": ["patty", "puck", "köttpuck", "extra kött", "extra puck", "kött", "biff"],
    "meat": ["kött", "extra kött", "puck", "patty", "biff"],
    "cheese": ["cheese", "ost", "cheddar", "extra ost"],
    "onion": ["onion", "lök", "rödlök", "silverlök"],
    "onions": ["onion", "lök", "rödlök", "silverlök"],
    "tomato": ["tomato", "tomat"],
    "tomatoes": ["tomato", "tomat"],
    "lettuce": ["lettuce", "sallad", "isbergssallad"],
    "bacon": ["bacon", "extra bacon"],
    "jalapeno": ["jalapeno", "jalapeño", "chili"],
    "jalapenos": ["jalapeno", "jalapeño", "chili"],
    "mayo": ["mayo", "majonnäs", "aioli"],
    "ketchup": ["ketchup"],
    "mustard": ["mustard", "senap"],
    "fries": ["fries", "pommes", "pommes frites"],
    "drink": ["drink", "dryck", "läsk", "cola"],
    "sauce": ["sauce", "sås", "dip", "dressing"],
}

ORDINAL_MAP = {
    "1": 1, "one": 1, "first": 1,
    "2": 2, "two": 2, "second": 2,
    "3": 3, "three": 3, "third": 3,
}


def ensure_bridge_token(token_path: Path = TOKEN_FILE) -> str:
    token_path.parent.mkdir(parents=True, exist_ok=True)
    if token_path.is_file():
        existing = token_path.read_text(encoding="utf-8").strip()
        if len(existing) >= 32:
            return existing
    token = secrets.token_hex(24)
    token_path.write_text(token + "\n", encoding="utf-8")
    return token


def secret_equals(presented: str, expected: str) -> bool:
    if not presented or not expected:
        return False
    left = hashlib.sha256(presented.encode("utf-8")).digest()
    right = hashlib.sha256(expected.encode("utf-8")).digest()
    return hmac.compare_digest(left, right)


def load_custom_apps(apps_path: Path = APPS_FILE) -> dict[str, dict[str, object]]:
    if not apps_path.is_file():
        return {}
    try:
        data = json.loads(apps_path.read_text(encoding="utf-8"))
        if isinstance(data, dict):
            return {str(k).strip().lower(): v for k, v in data.items() if isinstance(v, dict)}
    except (OSError, json.JSONDecodeError):
        pass
    return {}


def clean_utterance(text: str) -> str:
    cleaned = re.sub(r"\s+", " ", (text or "").strip())
    return cleaned.strip(" \t\r\n")


def strip_trailing_punct(text: str) -> str:
    return re.sub(r"[.!?,;:]+$", "", text.strip()).strip()


def expand_food_terms(query: str) -> list[str]:
    q = strip_trailing_punct(query).lower()
    terms: list[str] = []
    if q:
        terms.append(q)
    for key, syns in FOOD_SYNONYMS.items():
        if key == q or re.search(rf"\b{re.escape(key)}\b", q):
            for s in syns:
                if s not in terms:
                    terms.append(s)
    return terms or ["burgare", "burger"]


def expand_modifier_spec(phrase: str, kind: str) -> dict[str, object]:
    cleaned = strip_trailing_punct(phrase).lower()
    cleaned = re.sub(r"^(?:a|an|the|some|any|extra)\s+", "", cleaned).strip()
    tokens: list[str] = []
    if cleaned:
        tokens.append(cleaned)
    if cleaned in MODIFIER_SYNONYMS:
        for s in MODIFIER_SYNONYMS[cleaned]:
            if s not in tokens:
                tokens.append(s)
    else:
        for key, syns in MODIFIER_SYNONYMS.items():
            if re.search(rf"\b{re.escape(key)}\b", cleaned):
                for s in syns:
                    if s not in tokens:
                        tokens.append(s)
    return {"label": cleaned, "kind": kind, "match_tokens": tokens}


def parse_order_modifiers(tail: str) -> tuple[list[dict[str, object]], list[dict[str, object]]]:
    """Parse phrases like 'without pickles and add a burger patty'."""
    remove_items: list[dict[str, object]] = []
    add_items: list[dict[str, object]] = []
    if not tail:
        return remove_items, add_items

    normalized = " " + strip_trailing_punct(tail) + " "
    pattern = re.compile(
        r"(?:^|\b(?:and|but|,)\s+|\s+)"
        r"(?P<verb>without|no|remove|hold\s+the|hold|skip|add|plus|with\s+extra|extra|with)\s+"
        r"(?P<obj>.+?)(?=(?:\s+(?:and|but)\s+(?:without|no|remove|hold|skip|add|plus|with|extra)\b"
        r"|,\s*(?:without|no|remove|hold|skip|add|plus|with|extra)\b"
        r"|\s+(?:without|add|plus)\b|$))",
        re.IGNORECASE,
    )
    for match in pattern.finditer(normalized):
        verb = match.group("verb").strip().lower()
        obj = match.group("obj").strip(" ,.")
        if not obj:
            continue
        subparts = [p.strip() for p in re.split(r"\s*,\s*|\s+and\s+", obj) if p.strip()]
        is_remove = verb in ("without", "no", "remove", "hold", "hold the", "skip")
        target_list = remove_items if is_remove else add_items
        kind = "remove" if is_remove else "add"
        for part in subparts:
            target_list.append(expand_modifier_spec(part, kind))
    return remove_items, add_items


def parse_intent(text: str) -> dict[str, object]:
    """Deterministic local intent parser for English voice commands."""
    raw = clean_utterance(text)
    stripped = strip_trailing_punct(raw)
    low = stripped.lower()

    if not low:
        return {"intent": "empty", "raw": raw}

    # 1. Foodora order option ("order option 1 without pickles and add a burger patty")
    order_match = re.match(
        r"^(?:please\s+)?(?:order|pick|choose|select|get|buy)\s+"
        r"(?:option|number|deal|#)?\s*(?P<num>1|2|3|one|two|three|first|second|third)\b(?P<rest>.*)$",
        low,
    )
    if order_match:
        idx = ORDINAL_MAP[order_match.group("num")]
        rest = order_match.group("rest").strip()
        remove_mods, add_mods = parse_order_modifiers(rest)
        return {
            "intent": "foodora_order",
            "option_index": idx,
            "remove": remove_mods,
            "add": add_mods,
            "raw": raw,
        }

    # 2. Foodora deal search ("find out if there's any good deals for burgers", "search foodora for pizza")
    deal_patterns = [
        r"(?:find(?:\s+out)?(?:\s+if\s+there(?:'s|s|\s+is|\s+are))?|check(?:\s+if\s+there(?:'s|s|\s+is|\s+are))?|search(?:\s+foodora)?(?:\s+for)?|look\s+for|show(?:\s+me)?|any)\s+"
        r"(?:any\s+)?(?:good\s+)?(?:deals?|offers?|discounts?|promos?)\s+(?:for|on)\s+(?P<food>.+?)(?:\s+on\s+foodora)?$",
        r"(?:find|check|search|show(?:\s+me)?)\s+foodora\s+(?:for\s+)?(?P<food>.+)$",
        r"(?:any\s+)?(?:good\s+)?(?P<food>[a-z][a-z\s]{1,30}?)\s+(?:deals?|offers?|discounts?)(?:\s+on\s+foodora)?$",
    ]
    for pat in deal_patterns:
        m = re.search(pat, low)
        if m:
            food = strip_trailing_punct(m.group("food"))
            food = re.sub(r"\bon\s+foodora$", "", food).strip()
            if food:
                return {
                    "intent": "foodora_deals",
                    "query": food,
                    "terms": expand_food_terms(food),
                    "raw": raw,
                }

    # 3. Launch application
    launch_match = re.match(
        r"^(?:please\s+)?(?:launch|open|start|run)\s+(?:the\s+)?(?:application\s+|app\s+|program\s+)?(?P<app>.+)$",
        low,
    )
    if launch_match:
        app = strip_trailing_punct(launch_match.group("app"))
        if app:
            return {"intent": "launch_app", "target": app, "raw": raw}

    # 4. Kill application
    kill_match = re.match(
        r"^(?:please\s+)?(?:kill|close|terminate|quit|stop|end|exit)\s+"
        r"(?:the\s+)?(?:application\s+|app\s+|program\s+|process\s+)?(?P<app>.+)$",
        low,
    )
    if kill_match:
        app = strip_trailing_punct(kill_match.group("app"))
        if app:
            return {"intent": "kill_app", "target": app, "raw": raw}

    # 5. Quick desk/GodBrain status
    if re.match(r"^(?:what(?:'s|s|\s+is)\s+(?:my\s+|the\s+)?)?(?:godbrain\s+)?status$", low) or low in (
        "check status",
        "system status",
        "brief",
    ):
        return {"intent": "status", "raw": raw}

    return {"intent": "fallback_llm", "raw": raw}


def lookup_app_path_registry(exe_name: str) -> str | None:
    if winreg is None:
        return None
    subkey = rf"SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\{exe_name}"
    for hive in (winreg.HKEY_CURRENT_USER, winreg.HKEY_LOCAL_MACHINE):
        try:
            with winreg.OpenKey(hive, subkey) as key:
                val, _ = winreg.QueryValueEx(key, None)
                if isinstance(val, str) and val.strip():
                    candidate = val.strip().strip('"')
                    if Path(candidate).is_file():
                        return candidate
        except OSError:
            continue
    return None


def resolve_launch_target(target: str, custom_apps: dict[str, dict[str, object]] | None = None) -> tuple[str | None, list[str], str]:
    key = strip_trailing_punct(target).lower()
    merged = dict(BUILTIN_APP_ALIASES)
    if custom_apps:
        merged.update(custom_apps)

    entry = merged.get(key)
    if entry:
        args = [str(a) for a in (entry.get("args") or [])]
        if entry.get("launch"):
            resolved = shutil.which(str(entry["launch"])) or str(entry["launch"])
            return resolved, args, str(entry.get("exe") or key)
        for p in entry.get("paths") or []:
            expanded = os.path.expandvars(str(p))
            if Path(expanded).is_file():
                return expanded, args, str(entry.get("exe") or Path(expanded).name)
        exe = str(entry.get("exe") or "")
        if exe:
            reg = lookup_app_path_registry(exe)
            if reg:
                return reg, args, exe
            found = shutil.which(exe)
            if found:
                return found, args, exe
        return None, args, exe or key

    # Safe single-token executable fallback (no spaces/shell metacharacters)
    if re.fullmatch(r"[a-z0-9._-]{2,48}", key):
        exe = key if key.endswith(".exe") else f"{key}.exe"
        reg = lookup_app_path_registry(exe)
        if reg:
            return reg, [], exe
        found = shutil.which(exe)
        if found:
            return found, [], exe
    return None, [], key


def resolve_kill_exe(target: str, custom_apps: dict[str, dict[str, object]] | None = None) -> str | None:
    key = strip_trailing_punct(target).lower()
    merged = dict(BUILTIN_APP_ALIASES)
    if custom_apps:
        merged.update(custom_apps)
    entry = merged.get(key)
    if entry and entry.get("exe"):
        return str(entry["exe"])
    if re.fullmatch(r"[a-z0-9._-]{2,48}", key):
        return key if key.endswith(".exe") else f"{key}.exe"
    return None


def is_protected_process(exe_name: str) -> bool:
    low = (exe_name or "").strip().lower()
    stem = low[:-4] if low.endswith(".exe") else low
    return low in PROTECTED_PROCESSES or f"{stem}.exe" in PROTECTED_PROCESSES or stem in PROTECTED_PROCESSES


class PROCESSENTRY32W(ctypes.Structure):
    _fields_ = [
        ("dwSize", wintypes.DWORD),
        ("cntUsage", wintypes.DWORD),
        ("th32ProcessID", wintypes.DWORD),
        ("th32DefaultHeapID", ctypes.c_size_t),
        ("th32ModuleID", wintypes.DWORD),
        ("cntThreads", wintypes.DWORD),
        ("th32ParentProcessID", wintypes.DWORD),
        ("pcPriClassBase", ctypes.c_long),
        ("dwFlags", wintypes.DWORD),
        ("szExeFile", wintypes.WCHAR * 260),
    ]


def list_matching_pids(exe_name: str) -> list[int]:
    if sys.platform != "win32":
        return []
    kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
    TH32CS_SNAPPROCESS = 0x00000002
    INVALID_HANDLE_VALUE = ctypes.c_void_p(-1).value
    kernel32.CreateToolhelp32Snapshot.restype = wintypes.HANDLE
    snap = kernel32.CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0)
    if snap == INVALID_HANDLE_VALUE or not snap:
        return []
    target_low = exe_name.lower()
    self_pid = os.getpid()
    parent_pid = os.getppid()
    pids: list[int] = []
    try:
        entry = PROCESSENTRY32W()
        entry.dwSize = ctypes.sizeof(PROCESSENTRY32W)
        if kernel32.Process32FirstW(snap, ctypes.byref(entry)):
            while True:
                name = str(entry.szExeFile).lower()
                pid = int(entry.th32ProcessID)
                if name == target_low and pid not in (0, 4, self_pid, parent_pid):
                    pids.append(pid)
                if not kernel32.Process32NextW(snap, ctypes.byref(entry)):
                    break
    finally:
        kernel32.CloseHandle(snap)
    return pids


def terminate_pids(pids: list[int]) -> tuple[int, list[int]]:
    if sys.platform != "win32":
        return 0, list(pids)
    kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
    PROCESS_TERMINATE = 0x0001
    killed = 0
    failed: list[int] = []
    for pid in pids:
        handle = kernel32.OpenProcess(PROCESS_TERMINATE, False, int(pid))
        if not handle:
            failed.append(pid)
            continue
        try:
            if kernel32.TerminateProcess(handle, 1):
                killed += 1
            else:
                failed.append(pid)
        finally:
            kernel32.CloseHandle(handle)
    return killed, failed


def execute_launch_app(target: str, custom_apps: dict[str, dict[str, object]] | None = None) -> dict[str, object]:
    exe_path, args, label = resolve_launch_target(target, custom_apps)
    if not exe_path:
        return {
            "ok": False,
            "action": "launch_app",
            "reply": f"I could not find an application matching {target}. You can add custom paths in logs/voice-apps.json.",
        }
    creation_flags = getattr(subprocess, "DETACHED_PROCESS", 0) | getattr(subprocess, "CREATE_NEW_PROCESS_GROUP", 0)
    try:
        proc = subprocess.Popen(
            [exe_path, *args],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            stdin=subprocess.DEVNULL,
            creationflags=creation_flags,
            close_fds=True,
        )
        return {
            "ok": True,
            "action": "launch_app",
            "data": {"exe": exe_path, "pid": proc.pid, "label": label},
            "reply": f"Launched {target}.",
        }
    except OSError as exc:
        return {
            "ok": False,
            "action": "launch_app",
            "reply": f"Failed to launch {target}: {exc.strerror or exc}.",
        }


def execute_kill_app(
    target: str,
    custom_apps: dict[str, dict[str, object]] | None = None,
    pid_lister=list_matching_pids,
    pid_terminator=terminate_pids,
) -> dict[str, object]:
    exe = resolve_kill_exe(target, custom_apps)
    if not exe:
        return {
            "ok": False,
            "action": "kill_app",
            "reply": f"Could not resolve a safe executable name for {target}.",
        }
    if is_protected_process(exe):
        return {
            "ok": False,
            "action": "kill_app",
            "data": {"exe": exe, "blocked": True},
            "reply": f"Refused to kill {exe}. It is a protected process.",
        }
    pids = pid_lister(exe)
    if not pids:
        return {
            "ok": False,
            "action": "kill_app",
            "data": {"exe": exe, "killed": 0},
            "reply": f"No running process matched {exe}.",
        }
    killed, failed = pid_terminator(pids)
    if killed == 0:
        return {
            "ok": False,
            "action": "kill_app",
            "data": {"exe": exe, "killed": 0, "failed": failed},
            "reply": f"Found {exe}, but could not terminate it.",
        }
    noun = "process" if killed == 1 else "processes"
    extra = f" ({len(failed)} could not be stopped.)" if failed else ""
    return {
        "ok": True,
        "action": "kill_app",
        "data": {"exe": exe, "killed": killed, "failed": failed},
        "reply": f"Closed {exe}, {killed} {noun}.{extra}",
    }


def format_foodora_deals_reply(query: str, deals: list[dict[str, object]]) -> str:
    if not deals:
        return f"I checked Foodora for {query} deals, but found no matching offers right now."
    top = deals[:3]
    parts = [f"Top {len(top)} {query} deals on Foodora."]
    for idx, item in enumerate(top, start=1):
        name = str(item.get("name") or "Unknown restaurant").strip()
        deal = str(item.get("deal") or "deal available").strip()
        rating = str(item.get("rating") or "").strip()
        eta = str(item.get("eta") or "").strip()
        fee = str(item.get("fee") or "").strip()
        bits = [f"Option {idx}: {name}", deal]
        if rating:
            bits.append(f"rated {rating}")
        if eta:
            bits.append(eta)
        if fee:
            bits.append(fee)
        parts.append(", ".join(bits) + ".")
    parts.append("Say order option 1, 2, or 3 with any changes.")
    return " ".join(parts)


def format_foodora_order_reply(result: dict[str, object]) -> str:
    restaurant = str(result.get("restaurant") or "Foodora")
    item = str(result.get("item") or "your item")
    applied = [str(x) for x in (result.get("applied_modifiers") or [])]
    unmatched = [str(x) for x in (result.get("unmatched_modifiers") or [])]
    total = str(result.get("cart_total") or "").strip()
    parts = [f"Cart prepared in Brave for {item} from {restaurant}."]
    if applied:
        parts.append("Applied: " + ", ".join(applied) + ".")
    if unmatched:
        parts.append("Could not find on menu: " + ", ".join(unmatched) + ".")
    if total:
        parts.append(f"Total is {total}.")
    parts.append("Checkout is open in Brave for your final review and payment.")
    return " ".join(parts)


class BraveBridgeQueue:
    """Thread-safe loopback long-poll broker for the brave_voice_bridge MV3 extension."""

    def __init__(self) -> None:
        self._cond = threading.Condition()
        self._pending: list[dict[str, object]] = []
        self._waiters: dict[str, dict[str, object]] = {}
        self.last_seen: float = 0.0
        self.last_tab_url: str = ""
        self.extension_version: str = ""

    def note_heartbeat(self, tab_url: str = "", version: str = "") -> None:
        with self._cond:
            self.last_seen = time.time()
            if tab_url:
                self.last_tab_url = tab_url[:300]
            if version:
                self.extension_version = version[:32]

    def status(self) -> dict[str, object]:
        with self._cond:
            age = round(time.time() - self.last_seen, 1) if self.last_seen > 0 else None
            connected = age is not None and age <= 45.0
            return {
                "connected": connected,
                "age_sec": age,
                "tab_url": self.last_tab_url,
                "extension_version": self.extension_version,
                "pending_tasks": len(self._pending),
            }

    def poll(self, timeout: float = 20.0, tab_url: str = "", version: str = "") -> dict[str, object] | None:
        deadline = time.time() + max(0.2, min(timeout, 25.0))
        with self._cond:
            self.last_seen = time.time()
            if tab_url:
                self.last_tab_url = tab_url[:300]
            if version:
                self.extension_version = version[:32]
            while not self._pending:
                rem = deadline - time.time()
                if rem <= 0:
                    return None
                self._cond.wait(timeout=rem)
            return self._pending.pop(0)

    def submit_result(self, task_id: str, ok: bool, result: object = None, error: str = "") -> bool:
        with self._cond:
            self.last_seen = time.time()
            waiter = self._waiters.get(task_id)
            if not waiter:
                return False
            waiter["done"] = True
            waiter["ok"] = bool(ok)
            waiter["result"] = result
            waiter["error"] = str(error or "")
            waiter["event"].set()
            return True

    def dispatch(self, action: str, payload: dict[str, object], timeout: float = 35.0) -> dict[str, object]:
        st = self.status()
        if not st["connected"]:
            return {
                "ok": False,
                "error": "Brave Voice Bridge extension is not connected. Load brave_voice_bridge in Brave and open foodora.se.",
            }
        task_id = secrets.token_hex(8)
        ev = threading.Event()
        waiter = {"event": ev, "done": False, "ok": False, "result": None, "error": ""}
        task = {
            "task_id": task_id,
            "action": action,
            "payload": payload,
            "created_at": time.time(),
        }
        with self._cond:
            self._waiters[task_id] = waiter
            self._pending.append(task)
            self._cond.notify_all()
        completed = ev.wait(timeout=timeout)
        with self._cond:
            self._waiters.pop(task_id, None)
            self._pending = [t for t in self._pending if t.get("task_id") != task_id]
        if not completed:
            return {"ok": False, "error": f"Timed out waiting for Brave extension on {action}."}
        return {"ok": waiter["ok"], "result": waiter["result"], "error": waiter["error"]}


class VoiceAssistantEngine:
    def __init__(self, repo_root: Path = REPO_ROOT, bridge: BraveBridgeQueue | None = None) -> None:
        self.repo_root = repo_root
        self.logs_dir = repo_root / "logs"
        self.state_file = self.logs_dir / "voice-state.json"
        self.history_file = self.logs_dir / "voice-assistant.jsonl"
        self.apps_file = self.logs_dir / "voice-apps.json"
        self.bridge = bridge or BraveBridgeQueue()
        self._lock = threading.Lock()
        self.state = self._load_state()

    def _load_state(self) -> dict[str, object]:
        if self.state_file.is_file():
            try:
                data = json.loads(self.state_file.read_text(encoding="utf-8"))
                if isinstance(data, dict):
                    return data
            except (OSError, json.JSONDecodeError):
                pass
        return {"foodora_options": [], "foodora_query": "", "last_command": None}

    def _save_state(self) -> None:
        self.logs_dir.mkdir(parents=True, exist_ok=True)
        self.state_file.write_text(json.dumps(self.state, indent=2), encoding="utf-8")

    def _append_history(self, entry: dict[str, object]) -> None:
        try:
            self.logs_dir.mkdir(parents=True, exist_ok=True)
            with self.history_file.open("a", encoding="utf-8") as fh:
                fh.write(json.dumps(entry, ensure_ascii=False) + "\n")
        except OSError:
            pass

    def read_history(self, limit: int = 20) -> list[dict[str, object]]:
        if not self.history_file.is_file():
            return []
        try:
            lines = self.history_file.read_text(encoding="utf-8").splitlines()[-limit:]
            out = []
            for line in lines:
                try:
                    out.append(json.loads(line))
                except json.JSONDecodeError:
                    continue
            return out
        except OSError:
            return []

    def _query_kernel_brief(self) -> dict[str, object]:
        try:
            with urllib.request.urlopen(f"{KERNEL_URL}/api/brief", timeout=3) as resp:
                data = json.loads(resp.read().decode("utf-8"))
            text = str(data.get("response") or data.get("brief") or data).strip()
            short = re.sub(r"\s+", " ", text)[:260]
            return {"ok": True, "action": "status", "reply": f"GodBrain status: {short}"}
        except (OSError, ValueError) as exc:
            return {"ok": False, "action": "status", "reply": f"Could not reach GodBrain kernel on port 8083: {exc}"}

    def _query_local_mouth(self, text: str) -> dict[str, object]:
        try:
            with urllib.request.urlopen(f"{MOUTH_URL}/v1/models", timeout=2) as resp:
                models = json.loads(resp.read().decode("utf-8"))
            model_id = models["data"][0]["id"]
        except (OSError, ValueError, KeyError, IndexError):
            return {
                "ok": False,
                "action": "fallback_llm",
                "reply": "No local voice command matched, and the local model on port 8888 is currently down.",
            }
        body = {
            "model": model_id,
            "temperature": 0.2,
            "max_tokens": 140,
            "stream": False,
            "messages": [
                {
                    "role": "system",
                    "content": "You are a concise local desktop voice assistant. Reply in 1 to 2 plain spoken English sentences with no markdown or lists.",
                },
                {"role": "user", "content": text},
            ],
        }
        req = urllib.request.Request(
            f"{MOUTH_URL}/v1/chat/completions",
            data=json.dumps(body).encode("utf-8"),
            headers={"Content-Type": "application/json"},
            method="POST",
        )
        try:
            with urllib.request.urlopen(req, timeout=45) as resp:
                payload = json.loads(resp.read().decode("utf-8"))
            reply = str(payload["choices"][0]["message"]["content"]).strip()
            reply = re.sub(r"[*`#_]+", "", reply)
            return {"ok": True, "action": "fallback_llm", "reply": reply or "Done."}
        except (OSError, ValueError, KeyError, IndexError) as exc:
            return {"ok": False, "action": "fallback_llm", "reply": f"Local model request failed: {exc}"}

    def handle_text(self, text: str) -> dict[str, object]:
        parsed = parse_intent(text)
        intent = str(parsed.get("intent") or "empty")
        custom_apps = load_custom_apps(self.apps_file)

        if intent == "empty":
            result = {"ok": False, "action": "empty", "reply": "I did not hear a command."}
        elif intent == "launch_app":
            result = execute_launch_app(str(parsed["target"]), custom_apps)
        elif intent == "kill_app":
            result = execute_kill_app(str(parsed["target"]), custom_apps)
        elif intent == "status":
            result = self._query_kernel_brief()
        elif intent == "foodora_deals":
            query = str(parsed["query"])
            terms = list(parsed["terms"])
            br = self.bridge.dispatch("foodora.search_deals", {"query": query, "terms": terms, "limit": 3})
            if not br.get("ok"):
                result = {"ok": False, "action": "foodora_deals", "reply": str(br.get("error") or "Foodora search failed.")}
            else:
                payload = br.get("result") or {}
                deals = list(payload.get("deals") or [])[:3] if isinstance(payload, dict) else []
                with self._lock:
                    self.state["foodora_options"] = deals
                    self.state["foodora_query"] = query
                    self._save_state()
                result = {
                    "ok": True,
                    "action": "foodora_deals",
                    "data": {"query": query, "deals": deals},
                    "reply": format_foodora_deals_reply(query, deals),
                }
        elif intent == "foodora_order":
            idx = int(parsed["option_index"])
            with self._lock:
                options = list(self.state.get("foodora_options") or [])
                food_query = str(self.state.get("foodora_query") or "burger")
            if idx < 1 or idx > len(options):
                result = {
                    "ok": False,
                    "action": "foodora_order",
                    "reply": f"Option {idx} is not available. Ask me to find deals on Foodora first.",
                }
            else:
                chosen = options[idx - 1]
                br = self.bridge.dispatch(
                    "foodora.prepare_order",
                    {
                        "option": chosen,
                        "query": food_query,
                        "query_terms": expand_food_terms(food_query),
                        "remove": parsed["remove"],
                        "add": parsed["add"],
                        "checkout_mode": "cart_only_front",
                    },
                    timeout=45.0,
                )
                if not br.get("ok"):
                    result = {"ok": False, "action": "foodora_order", "reply": str(br.get("error") or "Foodora order preparation failed.")}
                else:
                    order_data = br.get("result") if isinstance(br.get("result"), dict) else {}
                    result = {
                        "ok": True,
                        "action": "foodora_order",
                        "data": order_data,
                        "reply": format_foodora_order_reply(order_data),
                    }
        else:
            result = self._query_local_mouth(str(parsed["raw"]))

        record = {
            "at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
            "heard": str(parsed.get("raw") or text),
            "intent": intent,
            "ok": bool(result.get("ok")),
            "action": str(result.get("action") or intent),
            "reply": str(result.get("reply") or ""),
            "data": result.get("data"),
        }
        with self._lock:
            self.state["last_command"] = record
            self._save_state()
        self._append_history(record)
        return record


def stt_transcribe_wav(wav_path: Path, language: str = "en", voice_door_url: str = VOICE_DOOR_URL) -> str:
    audio = wav_path.read_bytes()
    url = f"{voice_door_url}/v1/audio/transcriptions?language={urllib.parse.quote(language)}"
    req = urllib.request.Request(
        url,
        data=audio,
        headers={"Content-Type": "audio/wav"},
        method="POST",
    )
    with urllib.request.urlopen(req, timeout=60) as resp:
        payload = json.loads(resp.read().decode("utf-8"))
    return str(payload.get("text") or "").strip()


def tts_speak_text(text: str, voice: str = DEFAULT_VOICE, voice_door_url: str = VOICE_DOOR_URL) -> tuple[bool, str]:
    spoken = clean_utterance(text)
    if not spoken:
        return False, "empty text"
    if not DESK_VOICE_EXE.is_file():
        return False, f"missing {DESK_VOICE_EXE}"
    req = urllib.request.Request(
        f"{voice_door_url}/v1/audio/speech",
        data=json.dumps({"input": spoken[:1200], "voice": voice}).encode("utf-8"),
        headers={"Content-Type": "application/json"},
        method="POST",
    )
    fd, temp_wav = tempfile.mkstemp(prefix="godbrain-tts-", suffix=".wav")
    os.close(fd)
    wav_path = Path(temp_wav)
    try:
        with urllib.request.urlopen(req, timeout=60) as resp:
            wav_path.write_bytes(resp.read())
        proc = subprocess.run(
            [str(DESK_VOICE_EXE), "play", "--in", str(wav_path)],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            timeout=60,
            check=False,
        )
        if proc.returncode != 0:
            return False, proc.stderr.decode("utf-8", "replace").strip() or "play failed"
        return True, "ok"
    except (OSError, urllib.error.URLError, subprocess.SubprocessError) as exc:
        return False, str(exc)
    finally:
        wav_path.unlink(missing_ok=True)


def probe_http_ok(url: str, timeout: float = 0.4) -> bool:
    import socket
    parsed = urllib.parse.urlparse(url)
    host = parsed.hostname or "127.0.0.1"
    port = parsed.port or 80
    try:
        with socket.create_connection((host, port), timeout=min(timeout, 0.2)):
            pass
    except OSError:
        return False
    try:
        with urllib.request.urlopen(url, timeout=timeout) as resp:
            return 200 <= resp.status < 300
    except OSError:
        return False


def make_handler(engine: VoiceAssistantEngine, bridge_token: str, port: int):
    class VoiceAssistantHandler(BaseHTTPRequestHandler):
        def log_message(self, fmt, *args):
            sys.stderr.write("voice-assistant %s %s\n" % (self.command, self.path.split("?", 1)[0]))

        def _is_loopback(self) -> bool:
            if self.client_address[0] not in ("127.0.0.1", "::1"):
                return False
            host = (self.headers.get("Host") or "").strip().lower()
            if host and not (host.startswith("127.0.0.1") or host.startswith("[::1]") or host.startswith("localhost")):
                return False
            origin = (self.headers.get("Origin") or "").strip().lower()
            if origin and not origin.startswith("chrome-extension://"):
                return False
            return True

        def _send_json(self, payload: object, code: int = 200) -> None:
            body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def _read_json(self) -> dict[str, object]:
            ctype = (self.headers.get("Content-Type") or "").lower()
            if "application/json" not in ctype:
                raise ValueError("Content-Type must be application/json")
            length = int(self.headers.get("Content-Length") or "0")
            if length <= 0 or length > 2 * 1024 * 1024:
                raise ValueError("body empty or too large")
            raw = self.rfile.read(length)
            data = json.loads(raw.decode("utf-8"))
            if not isinstance(data, dict):
                raise ValueError("json body must be an object")
            return data

        def _bridge_authorized(self) -> bool:
            if not self._is_loopback():
                return False
            auth = self.headers.get("Authorization") or ""
            presented = auth[7:].strip() if auth.lower().startswith("bearer ") else (self.headers.get("X-Bridge-Token") or "").strip()
            return secret_equals(presented, bridge_token)

        def do_GET(self):
            if not self._is_loopback():
                self._send_json({"ok": False, "error": "loopback only"}, 403)
                return
            parsed = urllib.parse.urlparse(self.path)
            if parsed.path == "/health":
                st = engine.bridge.status()
                self._send_json({
                    "ok": True,
                    "service": "voice-assistant",
                    "port": port,
                    "bridge": st,
                    "foodora_options_count": len(engine.state.get("foodora_options") or []),
                    "speech_door_up": probe_http_ok(f"{VOICE_DOOR_URL}/health", 0.8),
                    "model_8888_up": probe_http_ok(f"{MOUTH_URL}/health", 0.8),
                })
                return
            if parsed.path == "/v1/state":
                if not self._bridge_authorized():
                    self._send_json({"ok": False, "error": "unauthorized bridge token"}, 401)
                    return
                self._send_json({
                    "ok": True,
                    "bridge": engine.bridge.status(),
                    "state": engine.state,
                    "history": engine.read_history(20),
                })
                return
            if parsed.path == "/bridge/poll":
                if not self._bridge_authorized():
                    self._send_json({"ok": False, "error": "unauthorized bridge token"}, 401)
                    return
                qs = urllib.parse.parse_qs(parsed.query)
                try:
                    timeout = float((qs.get("timeout") or ["20"])[0])
                except ValueError:
                    timeout = 20.0
                tab_url = self.headers.get("X-Tab-Url") or ""
                ext_ver = self.headers.get("X-Extension-Version") or ""
                task = engine.bridge.poll(timeout=timeout, tab_url=tab_url, version=ext_ver)
                self._send_json({"ok": True, "task": task})
                return
            self._send_json({"ok": False, "error": "not found"}, 404)

        def do_POST(self):
            if not self._is_loopback():
                self._send_json({"ok": False, "error": "loopback only"}, 403)
                return
            path = urllib.parse.urlparse(self.path).path
            try:
                if path == "/bridge/result":
                    if not self._bridge_authorized():
                        self._send_json({"ok": False, "error": "unauthorized bridge token"}, 401)
                        return
                    body = self._read_json()
                    matched = engine.bridge.submit_result(
                        str(body.get("task_id") or ""),
                        bool(body.get("ok")),
                        body.get("result"),
                        str(body.get("error") or ""),
                    )
                    self._send_json({"ok": True, "matched": matched})
                    return

                if path == "/v1/command":
                    if not self._bridge_authorized():
                        self._send_json({"ok": False, "error": "unauthorized bridge token"}, 401)
                        return
                    body = self._read_json()
                    text = str(body.get("text") or "")
                    speak = bool(body.get("speak", False))
                    voice = str(body.get("voice") or DEFAULT_VOICE)
                    rec = engine.handle_text(text)
                    spoke = False
                    speak_error = ""
                    if speak and rec.get("reply"):
                        spoke, speak_error = tts_speak_text(str(rec["reply"]), voice=voice)
                    rec["spoke"] = spoke
                    if speak and not spoke:
                        rec["speak_error"] = speak_error
                    self._send_json(rec)
                    return

                if path == "/v1/speak":
                    if not self._bridge_authorized():
                        self._send_json({"ok": False, "error": "unauthorized bridge token"}, 401)
                        return
                    body = self._read_json()
                    text = str(body.get("text") or "")
                    voice = str(body.get("voice") or DEFAULT_VOICE)
                    ok, detail = tts_speak_text(text, voice=voice)
                    self._send_json({"ok": ok, "detail": detail}, 200 if ok else 503)
                    return

                self._send_json({"ok": False, "error": "not found"}, 404)
            except ValueError as exc:
                self._send_json({"ok": False, "error": str(exc)}, 400)
            except Exception as exc:
                self._send_json({"ok": False, "error": str(exc)[:300]}, 500)

    return VoiceAssistantHandler


def run_server(port: int, repo_root: Path) -> None:
    token = ensure_bridge_token(repo_root / "logs" / "voice-bridge-token.txt")
    engine = VoiceAssistantEngine(repo_root=repo_root)
    handler = make_handler(engine, token, port)
    server = ThreadingHTTPServer(("127.0.0.1", port), handler)
    server.daemon_threads = True
    sys.stderr.write(f"voice-assistant listening on http://127.0.0.1:{port}\n")
    sys.stderr.flush()
    server.serve_forever()


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="GodBrain local voice assistant & Brave Foodora bridge")
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_srv = sub.add_parser("server", help="Run loopback voice assistant + Brave bridge server")
    p_srv.add_argument("--port", type=int, default=DEFAULT_BRIDGE_PORT)
    p_srv.add_argument("--repo", default=str(REPO_ROOT))

    p_cmd = sub.add_parser("command", help="Run a single text command (via running server if up)")
    p_cmd.add_argument("--text", required=True)
    p_cmd.add_argument("--port", type=int, default=DEFAULT_BRIDGE_PORT)
    p_cmd.add_argument("--speak", action="store_true")
    p_cmd.add_argument("--voice", default=DEFAULT_VOICE)

    p_wav = sub.add_parser("transcribe-and-run", help="Transcribe WAV via :8001 (EN) and execute command")
    p_wav.add_argument("--wav", required=True)
    p_wav.add_argument("--port", type=int, default=DEFAULT_BRIDGE_PORT)
    p_wav.add_argument("--speak", action="store_true")
    p_wav.add_argument("--voice", default=DEFAULT_VOICE)

    p_tok = sub.add_parser("token", help="Ensure and print bridge token file path")
    p_tok.add_argument("--show", action="store_true")

    args = parser.parse_args(argv)

    if args.cmd == "token":
        tok = ensure_bridge_token()
        out = {"ok": True, "path": str(TOKEN_FILE)}
        if args.show:
            out["token"] = tok
        print(json.dumps(out))
        return 0

    if args.cmd == "server":
        run_server(args.port, Path(args.repo))
        return 0

    def post_or_local(text: str, port: int, speak: bool, voice: str) -> dict[str, object]:
        try:
            tok = ensure_bridge_token()
            req = urllib.request.Request(
                f"http://127.0.0.1:{port}/v1/command",
                data=json.dumps({"text": text, "speak": speak, "voice": voice}).encode("utf-8"),
                headers={
                    "Content-Type": "application/json",
                    "Authorization": f"Bearer {tok}",
                },
                method="POST",
            )
            with urllib.request.urlopen(req, timeout=50) as resp:
                return json.loads(resp.read().decode("utf-8"))
        except OSError:
            engine = VoiceAssistantEngine()
            rec = engine.handle_text(text)
            if speak and rec.get("reply"):
                spoke, err = tts_speak_text(str(rec["reply"]), voice=voice)
                rec["spoke"] = spoke
                if not spoke:
                    rec["speak_error"] = err
            return rec

    if args.cmd == "command":
        rec = post_or_local(args.text, args.port, args.speak, args.voice)
        print(json.dumps(rec, ensure_ascii=False))
        return 0 if rec.get("ok") else 1

    if args.cmd == "transcribe-and-run":
        wav_path = Path(args.wav)
        if not wav_path.is_file():
            print(json.dumps({"ok": False, "error": f"WAV not found: {wav_path}"}))
            return 1
        try:
            heard = stt_transcribe_wav(wav_path, language="en")
        except (OSError, ValueError) as exc:
            print(json.dumps({"ok": False, "error": f"STT failed on :8001: {exc}"}))
            return 1
        rec = post_or_local(heard, args.port, args.speak, args.voice)
        print(json.dumps(rec, ensure_ascii=False))
        return 0 if rec.get("ok") else 1

    return 2


if __name__ == "__main__":
    raise SystemExit(main())
