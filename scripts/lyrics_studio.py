"""GodBrain Lyrics Sync Studio: zero-dependency dark-mode web player, editor & export API.

Serves a self-contained Old Glory dark-mode browser studio over existing
lyrics_loop.py track folders (state.json, mix.wav, vocals.wav):
  - Spotify/Apple-Music-style Stage Mode: full-bleed scrolling lyrics with 60fps
    word-level highlight, album queue, custom transport bar, fullscreen & hotkeys
  - Editor Mode: inline lyric editing, timestamp nudging, lock/unlock, forced alignment
  - 1-click exports: LRC, Enhanced LRC (word-level), TTML (XML), SRT, Plain TXT
  - Strictly opt-in human-correction diff JSONL export for singing-ASR fine-tuning

Binds to 127.0.0.1 by default. Non-loopback bindings require --token / LYRICS_STUDIO_TOKEN.
"""
from __future__ import annotations

import argparse
import hmac
import io
import json
import math
import os
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse
import wave
import zipfile
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

import lyrics_loop as ll

MAX_JSON_BYTES = 2 * 1024 * 1024
RANGE_RE = re.compile(r"^bytes=(\d*)-(\d*)$")
AUDIO_EXTS = {".wav", ".mp3", ".flac", ".m4a", ".ogg"}
REPO_ROOT = Path(__file__).resolve().parent.parent


def _tcp_listening(port: int, host: str = "127.0.0.1", timeout: float = 0.15) -> bool:
    try:
        with socket.create_connection((host, port), timeout=timeout):
            return True
    except OSError:
        return False


def _is_simple_http_server(port: int, host: str = "127.0.0.1", timeout: float = 0.25) -> bool:
    """Return True only when a loopback listener explicitly identifies as Python SimpleHTTP."""
    try:
        with socket.create_connection((host, port), timeout=timeout) as sock:
            sock.settimeout(timeout)
            sock.sendall(b"HEAD / HTTP/1.0\r\nHost: 127.0.0.1\r\n\r\n")
            head = sock.recv(512).decode("latin1", errors="ignore")
        for line in head.splitlines():
            if line.lower().startswith("server:") and "simplehttp/" in line.lower():
                return True
    except OSError:
        return False
    return False


def check_gpu_slot_free(repo_root: Path | None = None) -> tuple[bool, str]:
    """Fail-closed check for the host's single 4080 GPU slot."""
    base = repo_root or REPO_ROOT
    cs2_pause = base / "logs" / "cs2-pause.json"
    if cs2_pause.is_file():
        try:
            d = json.loads(cs2_pause.read_text(encoding="utf-8"))
            if d.get("paused"):
                return False, "CS2 pause hold is active (logs/cs2-pause.json)."
        except Exception:
            return False, "CS2 pause state is unreadable (fail-closed)."
    for port, label in (
        (8888, "EXL3 model on :8888"),
        (8000, "llama-server on :8000"),
        (8871, "image server on :8871"),
    ):
        if _tcp_listening(port):
            if port == 8000 and _is_simple_http_server(8000):
                continue
            return False, f"GPU slot busy: {label} is running. Stop it in Command Center first or use CPU Make Magic."
    return True, ""


def _norm_key(s: str) -> str:
    return re.sub(r"[\W_]+", "", (s or "").casefold(), flags=re.UNICODE)


def find_existing_track_dir(root: Path, artist: str, album: str, name: str) -> Path | None:
    """Find an existing track directory matching (album, name) so we merge instead of duplicating."""
    want_name = _norm_key(name)
    if not want_name:
        return None
    want_album = _norm_key(album)
    want_artist = _norm_key(artist)
    for t in list_tracks(root):
        if _norm_key(t["name"]) != want_name:
            continue
        if want_album and _norm_key(t["album"]) != want_album:
            continue
        if want_artist and _norm_key(t["artist"]) and _norm_key(t["artist"]) != want_artist:
            continue
        try:
            return resolve_track_dir(root, t["id"])
        except (ValueError, FileNotFoundError):
            continue
    return None


def _natural_sort_key(text: str):
    return [int(tok) if tok.isdigit() else tok.lower() for tok in re.split(r"(\d+)", text)]


def _wav_duration_sec(path: Path) -> float:
    with wave.open(str(path), "rb") as wf:
        sr = wf.getframerate()
        return (wf.getnframes() / float(sr)) if sr > 0 else 0.0


def _slice_wav_pcm(src: Path, dst: Path, start_sec: float, end_sec: float | None = None) -> float:
    """Lossless sample-exact PCM WAV slice using stdlib wave (zero external deps)."""
    with wave.open(str(src), "rb") as r:
        params = r.getparams()
        sr = r.getframerate()
        total = r.getnframes()
        f0 = max(0, min(total, int(round(max(0.0, start_sec) * sr))))
        f1 = total if end_sec is None else max(f0, min(total, int(round(end_sec * sr))))
        remaining = f1 - f0
        r.setpos(f0)
        dst.parent.mkdir(parents=True, exist_ok=True)
        with wave.open(str(dst), "wb") as w:
            w.setnchannels(params.nchannels)
            w.setsampwidth(params.sampwidth)
            w.setframerate(sr)
            while remaining > 0:
                take = min(131072, remaining)
                chunk = r.readframes(take)
                if not chunk:
                    break
                w.writeframes(chunk)
                remaining -= take
        return (f1 - f0) / float(sr) if sr > 0 else 0.0


def _split_segments(segs: list[dict], split_sec: float) -> tuple[list[dict], list[dict]]:
    part1: list[dict] = []
    part2: list[dict] = []
    for s in segs or []:
        t0 = float(s.get("t0", 0.0))
        t1 = float(s.get("t1", t0 + 0.5))
        if t0 < split_sec:
            s1 = dict(s)
            s1["t0"] = round(max(0.0, t0), 2)
            s1["t1"] = round(max(s1["t0"] + 0.05, min(t1, split_sec)), 2)
            if isinstance(s.get("words"), list):
                w1 = [
                    {**w, "t0": round(float(w["t0"]), 3), "t1": round(min(float(w["t1"]), split_sec), 3)}
                    for w in s["words"]
                    if float(w.get("t0", 0.0)) < split_sec
                ]
                if w1:
                    s1["words"] = w1
                else:
                    s1.pop("words", None)
            part1.append(s1)
        if t1 > split_sec + 0.05:
            s2 = dict(s)
            nt0 = max(0.0, round(t0 - split_sec, 2))
            nt1 = max(nt0 + 0.05, round(t1 - split_sec, 2))
            s2["t0"] = nt0
            s2["t1"] = nt1
            if isinstance(s.get("words"), list):
                w2 = []
                for w in s["words"]:
                    wt1 = float(w.get("t1", 0.0))
                    if wt1 <= split_sec:
                        continue
                    wt0 = max(0.0, round(float(w.get("t0", 0.0)) - split_sec, 3))
                    nwt1 = max(wt0, round(wt1 - split_sec, 3))
                    w2.append({**w, "t0": wt0, "t1": nwt1})
                if w2:
                    s2["words"] = w2
                else:
                    s2.pop("words", None)
            part2.append(s2)
    return part1, part2


def _replace_with_retry(src: Path, dst: Path, attempts: int = 8, delay: float = 0.1) -> None:
    last_err: OSError | None = None
    for _ in range(attempts):
        try:
            src.replace(dst)
            return
        except OSError as exc:
            last_err = exc
            time.sleep(delay)
    assert last_err is not None
    raise last_err


def split_track_at(
    root: Path,
    tdir: Path,
    split_sec: float,
    first_name: str = "",
    second_name: str = "",
) -> dict:
    mix = tdir / "mix.wav"
    if not mix.is_file():
        raise ValueError("mix.wav not found for this track")
    dur = _wav_duration_sec(mix)
    if not math.isfinite(split_sec) or split_sec <= 0.5 or split_sec >= dur - 0.5:
        raise ValueError(f"split_sec must be between 0.5 and {max(0.5, dur - 0.5):.1f}s")

    stpath = tdir / "state.json"
    state = ll.load_state(stpath)
    name1 = first_name.strip() or str(state.get("name") or tdir.name)
    name2 = second_name.strip() or f"{name1} (Part 2)"

    base_slug = ll.slug_part(name2) or "part_2"
    dir2 = tdir.parent / base_slug
    suffix = 2
    while dir2.exists():
        dir2 = tdir.parent / f"{base_slug}_{suffix}"
        suffix += 1
    dir2.mkdir(parents=True, exist_ok=True)

    tmp_mix1 = tdir / ".mix.part1.wav"
    tmp_voc1 = tdir / ".vocals.part1.wav"
    try:
        dur1 = _slice_wav_pcm(mix, tmp_mix1, 0.0, split_sec)
        dur2 = _slice_wav_pcm(mix, dir2 / "mix.wav", split_sec, None)
        _replace_with_retry(tmp_mix1, mix)

        vocals = tdir / "vocals.wav"
        if vocals.is_file():
            _slice_wav_pcm(vocals, tmp_voc1, 0.0, split_sec)
            _slice_wav_pcm(vocals, dir2 / "vocals.wav", split_sec, None)
            _replace_with_retry(tmp_voc1, vocals)
    except Exception:
        tmp_mix1.unlink(missing_ok=True)
        tmp_voc1.unlink(missing_ok=True)
        shutil.rmtree(dir2, ignore_errors=True)
        raise

    segs1, segs2 = _split_segments(state.get("segments") or [], split_sec)
    pa1, pa2 = _split_segments(state.get("pass_a") or [], split_sec)

    state1 = dict(state)
    state1["name"] = name1
    state1["song_seconds"] = round(dur1, 2)
    state1["segments"] = segs1
    if pa1:
        state1["pass_a"] = pa1
    ll.save_state(stpath, state1)

    state2 = {
        "name": name2,
        "artist": state.get("artist") or "",
        "album": state.get("album") or "",
        "language": state.get("language") or "en",
        "preroll_seconds": 0.0,
        "song_seconds": round(dur2, 2),
        "wav": str(dir2 / "vocals.wav"),
        "mix": str(dir2 / "mix.wav"),
        "segments": segs2,
    }
    if pa2:
        state2["pass_a"] = pa2
    ll.save_state(dir2 / "state.json", state2)

    id1 = tdir.resolve().relative_to(root.resolve()).as_posix()
    id2 = dir2.resolve().relative_to(root.resolve()).as_posix()
    return {
        "ok": True,
        "first_id": id1,
        "second_id": id2,
        "first_state": state1,
        "second_state": state2,
    }


class MagicJobManager:
    """Single serial background worker for album/folder Whisper word-sync."""

    def __init__(self, root: Path, gpu_probe=None, runner_cmd_builder=None):
        self.root = root.resolve()
        self._gpu_probe = gpu_probe or check_gpu_slot_free
        self._runner_cmd_builder = runner_cmd_builder
        self._lock = threading.Lock()
        self._queue: list[dict] = []
        self._worker: threading.Thread | None = None
        self._proc: subprocess.Popen | None = None
        self._cancel_flag = False
        self._state = {
            "status": "idle",
            "label": "",
            "fast": False,
            "device": "cpu",
            "total": 0,
            "completed": 0,
            "failed": 0,
            "current_track": "",
            "current_step": "",
            "tok_per_sec": 0.0,
            "tokens": 0,
            "rt_x": 0.0,
            "errors": [],
            "log_tail": [],
            "version": 0,
        }

    def gpu_status(self) -> dict:
        free, blocker = self._gpu_probe()
        return {"gpu_free": bool(free), "gpu_blocker": blocker}

    def snapshot(self) -> dict:
        gs = self.gpu_status()
        with self._lock:
            out = dict(self._state)
            out["errors"] = list(self._state["errors"])
            out["log_tail"] = list(self._state["log_tail"])
            out["queued"] = len(self._queue)
        out.update(gs)
        return out

    def enqueue(self, items: list[dict], label: str, fast: bool = False) -> tuple[bool, int, str]:
        if not items:
            return False, HTTPStatus.BAD_REQUEST, "no tracks to sync"
        if fast:
            free, blocker = self._gpu_probe()
            if not free:
                return False, HTTPStatus.CONFLICT, blocker
        device = "cuda" if fast else "cpu"
        compute_type = "float16" if fast else "int8"
        prepared = []
        for it in items:
            row = dict(it)
            row["device"] = device
            row["compute_type"] = compute_type
            prepared.append(row)
        with self._lock:
            running = self._worker is not None and self._worker.is_alive()
            if running and bool(self._state["fast"]) != bool(fast):
                return False, HTTPStatus.CONFLICT, "another sync job is already running with a different device; wait or cancel it first"
            self._cancel_flag = False
            self._queue.extend(prepared)
            if not running:
                self._state.update(
                    {
                        "status": "running",
                        "label": label,
                        "fast": bool(fast),
                        "device": device,
                        "total": len(self._queue),
                        "completed": 0,
                        "failed": 0,
                        "current_track": "",
                        "current_step": "Starting...",
                        "tok_per_sec": 0.0,
                        "tokens": 0,
                        "rt_x": 0.0,
                        "errors": [],
                        "log_tail": [],
                    }
                )
                self._worker = threading.Thread(target=self._run_loop, daemon=True)
                self._worker.start()
            else:
                self._state["total"] += len(prepared)
                if label and not self._state["label"]:
                    self._state["label"] = label
        return True, HTTPStatus.OK, "queued"

    def cancel(self) -> dict:
        with self._lock:
            self._cancel_flag = True
            self._queue.clear()
            proc = self._proc
            if self._state["status"] == "running":
                self._state["current_step"] = "Cancelling..."
        if proc is not None and proc.poll() is None:
            try:
                proc.terminate()
            except Exception:
                pass
        return self.snapshot()

    def _build_cmd(self, item: dict) -> list[str]:
        if self._runner_cmd_builder is not None:
            return self._runner_cmd_builder(item)
        script = Path(__file__).resolve().parent / "lyrics_loop.py"
        cmd = [
            sys.executable,
            str(script),
            "--track-dir",
            str(item["track_dir"]),
            "--name",
            str(item["name"]),
            "--language",
            str(item.get("language") or "en"),
            "--device",
            str(item.get("device") or "cpu"),
            "--compute-type",
            str(item.get("compute_type") or "int8"),
        ]
        if item.get("artist"):
            cmd += ["--artist", str(item["artist"])]
        if item.get("album"):
            cmd += ["--album", str(item["album"])]
        if item.get("sync_words"):
            cmd.append("--sync-words")
        if item.get("audio_path"):
            cmd += ["--path", str(item["audio_path"])]
        if item.get("skip_demucs"):
            cmd.append("--skip-demucs")
        if item.get("force"):
            cmd.append("--force")
        return cmd

    def _run_loop(self):
        while True:
            with self._lock:
                if self._cancel_flag or not self._queue:
                    if self._cancel_flag:
                        self._state["status"] = "cancelled"
                        self._state["current_step"] = "Cancelled"
                    elif self._state["failed"] > 0 and self._state["completed"] == 0:
                        self._state["status"] = "error"
                        self._state["current_step"] = "Failed"
                    else:
                        self._state["status"] = "done"
                        self._state["current_step"] = (
                            f"Done ({self._state['completed']}/{self._state['total']} synced"
                            + (f", {self._state['failed']} failed)" if self._state["failed"] else ")")
                        )
                    self._state["current_track"] = ""
                    self._proc = None
                    return
                item = self._queue.pop(0)
                self._state["current_track"] = str(item.get("name") or Path(item["track_dir"]).name)
                self._state["current_step"] = f"Launching ({item.get('device', 'cpu')})..."
                self._state["tok_per_sec"] = 0.0
                self._state["tokens"] = 0
                self._state["rt_x"] = 0.0

            # Re-verify GPU slot before each CUDA track in case EXL3/CS2 started mid-album.
            if item.get("device") == "cuda":
                free, blocker = self._gpu_probe()
                if not free:
                    with self._lock:
                        self._state["failed"] += 1
                        self._state["errors"].append(f"{item.get('name')}: {blocker}")
                        self._queue.clear()
                        self._state["status"] = "error"
                        self._state["current_step"] = blocker
                    return

            cmd = self._build_cmd(item)
            rc = 1
            try:
                proc = subprocess.Popen(
                    cmd,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.STDOUT,
                    text=True,
                    encoding="utf-8",
                    errors="replace",
                    bufsize=1,
                )
                with self._lock:
                    self._proc = proc
                assert proc.stdout is not None
                try:
                    for raw_line in proc.stdout:
                        line = raw_line.strip()
                        if not line:
                            continue
                        if line.startswith("LYRICS_RATE "):
                            m_tps = re.search(r"tok_per_sec=([0-9.]+)", line)
                            m_tok = re.search(r"tokens=(\d+)", line)
                            m_rt = re.search(r"rt_x=([0-9.]+)", line)
                            with self._lock:
                                if m_tps:
                                    self._state["tok_per_sec"] = round(float(m_tps.group(1)), 1)
                                if m_tok:
                                    self._state["tokens"] = int(m_tok.group(1))
                                if m_rt:
                                    self._state["rt_x"] = round(float(m_rt.group(1)), 1)
                                tps = self._state["tok_per_sec"]
                                rtx = self._state["rt_x"]
                                self._state["current_step"] = f"Whisper {tps:.0f} T/s ({rtx:.1f}x RT)"
                            continue
                        with self._lock:
                            self._state["log_tail"].append(line)
                            if len(self._state["log_tail"]) > 40:
                                self._state["log_tail"] = self._state["log_tail"][-40:]
                            low = line.lower()
                            if any(k in low for k in ("htdemucs", "load faster-whisper", "sync-words", "pass a", "pass b", "done", "skip demucs", "loaded ")):
                                self._state["current_step"] = line[:96]
                finally:
                    proc.stdout.close()
                rc = proc.wait()
            except Exception as exc:
                with self._lock:
                    self._state["log_tail"].append(f"ERROR: {exc}")
                    self._state["errors"].append(f"{item.get('name')}: {exc}")
                rc = 1
            finally:
                with self._lock:
                    self._proc = None

            with self._lock:
                if self._cancel_flag:
                    continue
                if rc == 0:
                    self._state["completed"] += 1
                    self._state["version"] += 1
                else:
                    self._state["failed"] += 1
                    tail = self._state["log_tail"][-1] if self._state["log_tail"] else f"exit {rc}"
                    self._state["errors"].append(f"{item.get('name')}: {tail}")


class LiveCaptureManager:
    """Manages native C++ per-process WASAPI album capture + auto-enqueue into MagicJobManager."""

    def __init__(self, root: Path, magic: MagicJobManager):
        self.root = root.resolve()
        self.magic = magic
        self._lock = threading.Lock()
        self._proc: subprocess.Popen | None = None
        self._thread: threading.Thread | None = None
        self._stop_file: Path | None = None
        self._staging: Path | None = None
        self._state = {
            "active": False,
            "mode": "",
            "artist": "",
            "album": "",
            "tracks_captured": 0,
            "recording_now": False,
            "discontinuities": 0,
            "message": "Idle",
            "version": 0,
        }

    def exe_path(self) -> Path | None:
        return ll.find_wasapi_loopback_exe()

    def list_processes(self) -> list[dict]:
        exe = self.exe_path()
        if exe is None:
            return []
        try:
            out = subprocess.check_output([str(exe), "--list-audio-procs"], text=True, timeout=6, encoding="utf-8", errors="replace")
            data = json.loads(out)
            return data.get("processes") or []
        except Exception:
            return []

    def snapshot(self) -> dict:
        with self._lock:
            out = dict(self._state)
        out["native_available"] = self.exe_path() is not None
        return out

    def start(
        self,
        artist: str,
        album: str,
        process_name: str = "",
        pid: int = 0,
        track_names: list[str] | None = None,
        silence_sec: float = 2.2,
        min_track_sec: float = 20.0,
        fast: bool = False,
        language: str = "en",
        lock_album: bool = True,
    ) -> tuple[bool, int, str]:
        exe = self.exe_path()
        if exe is None:
            return False, HTTPStatus.SERVICE_UNAVAILABLE, "wasapi-loopback.exe not found under godbrain_core/cpp_tools"
        if fast:
            free, blocker = self.magic._gpu_probe()
            if not free:
                return False, HTTPStatus.CONFLICT, blocker
        with self._lock:
            if self._state["active"]:
                return False, HTTPStatus.CONFLICT, "live capture is already active"
            staging = Path(tempfile.mkdtemp(prefix="godbrain-capture-"))
            stop_file = staging / ".stop"
            self._staging = staging
            self._stop_file = stop_file
            self._state.update(
                {
                    "active": True,
                    "mode": f"PID {pid}" if pid > 0 else (process_name or "System Default"),
                    "artist": artist,
                    "album": album,
                    "tracks_captured": 0,
                    "recording_now": False,
                    "discontinuities": 0,
                    "message": "Starting WASAPI loopback...",
                }
            )

        use_librespot_events = process_name.lower() == "librespot.exe"
        split_file = staging / ".split"
        cmd = [
            str(exe),
            "--out-dir",
            str(staging),
            "--split-silence",
            "--silence-sec",
            "0" if use_librespot_events else f"{max(0.6, float(silence_sec)):.2f}",
            "--min-track-sec",
            f"{max(5.0, float(min_track_sec)):.1f}",
            "--stop-file",
            str(stop_file),
            "--split-file",
            str(split_file),
        ]
        if pid > 0:
            cmd += ["--pid", str(pid)]
        elif process_name:
            cmd += ["--process", process_name]

        names_clean = [n.strip() for n in (track_names or []) if n and n.strip()]
        now_file = self.root / "librespot-now.json"
        meta_fifo: list[dict] = []
        meta_lock = threading.Lock()
        watcher_stop = threading.Event()
        current_ls_meta = {"track_id": "", "name": "", "artists": "", "album": ""}

        def _read_librespot_now() -> dict | None:
            if not now_file.is_file():
                return None
            try:
                return json.loads(now_file.read_text(encoding="utf-8"))
            except Exception:
                return None

        def _norm_album(s: str) -> str:
            return re.sub(r"[^a-z0-9]+", "", (s or "").lower())

        def _librespot_watcher():
            last_tid = ""
            last_mtime = 0.0
            seen_tids: set[str] = set()
            locked_album_norm = _norm_album(album) if lock_album and album else ""
            init = _read_librespot_now()
            if init and str(init.get("event") or "").lower() in ("playing", "track_changed"):
                last_tid = str(init.get("track_id") or "")
                init_alb = str(init.get("album") or "")
                if lock_album and not locked_album_norm and init_alb:
                    locked_album_norm = _norm_album(init_alb)
                with meta_lock:
                    current_ls_meta.update(
                        {
                            "track_id": last_tid,
                            "name": str(init.get("name") or ""),
                            "artists": str(init.get("artists") or ""),
                            "album": init_alb,
                        }
                    )
            while not watcher_stop.wait(0.2):
                if not now_file.is_file():
                    continue
                try:
                    mt = now_file.stat().st_mtime
                except OSError:
                    continue
                if mt == last_mtime:
                    continue
                last_mtime = mt
                d = _read_librespot_now()
                if not d:
                    continue
                ev_name = str(d.get("event") or "").lower()
                if ev_name not in ("track_changed", "playing", "end_of_track", "stopped"):
                    continue
                tid = str(d.get("track_id") or "")
                alb = str(d.get("album") or "")
                alb_norm = _norm_album(alb)
                with self._lock:
                    is_rec = bool(self._state["recording_now"])

                if ev_name in ("track_changed", "playing") and tid and tid != last_tid:
                    if lock_album and not locked_album_norm and alb_norm:
                        locked_album_norm = alb_norm
                    album_drifted = bool(lock_album and locked_album_norm and alb_norm and alb_norm != locked_album_norm)
                    track_repeated = bool(lock_album and tid in seen_tids)
                    if last_tid and is_rec:
                        seen_tids.add(last_tid)
                        with meta_lock:
                            meta_fifo.append(dict(current_ls_meta))
                    if album_drifted or track_repeated:
                        reason = "album repeated" if track_repeated else f"left locked album -> '{alb}'"
                        with self._lock:
                            self._state["message"] = f"Album Lock auto-stopped ({reason})"
                        try:
                            stop_file.write_text("stop", encoding="utf-8")
                        except OSError:
                            pass
                        return
                    if last_tid and is_rec:
                        try:
                            split_file.write_text("split", encoding="utf-8")
                        except OSError:
                            pass
                    last_tid = tid
                    with meta_lock:
                        current_ls_meta.update(
                            {
                                "track_id": tid,
                                "name": str(d.get("name") or ""),
                                "artists": str(d.get("artists") or ""),
                                "album": alb,
                            }
                        )
                elif ev_name in ("end_of_track", "stopped") and last_tid and is_rec:
                    seen_tids.add(last_tid)
                    with meta_lock:
                        meta_fifo.append(dict(current_ls_meta))
                    if ev_name == "stopped" and lock_album:
                        with self._lock:
                            self._state["message"] = "Playback stopped — Album Lock finalized!"
                        try:
                            stop_file.write_text("stop", encoding="utf-8")
                        except OSError:
                            pass
                        return
                    try:
                        split_file.write_text("split", encoding="utf-8")
                    except OSError:
                        pass
                    last_tid = ""

        def _worker():
            watcher = None
            if use_librespot_events:
                watcher = threading.Thread(target=_librespot_watcher, daemon=True)
                watcher.start()
            try:
                proc = subprocess.Popen(
                    cmd,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.STDOUT,
                    text=True,
                    encoding="utf-8",
                    errors="replace",
                    bufsize=1,
                )
                with self._lock:
                    self._proc = proc
                assert proc.stdout is not None
                try:
                    for raw in proc.stdout:
                        line = raw.strip()
                        if not line:
                            continue
                        try:
                            ev = json.loads(line)
                        except Exception:
                            with self._lock:
                                self._state["message"] = line[:100]
                            continue
                        kind = ev.get("event")
                        if kind == "listening":
                            mode_tag = "librespot exact track-event split" if use_librespot_events else str(ev.get("mode") or self._state["mode"])
                            with self._lock:
                                self._state["mode"] = mode_tag
                                self._state["message"] = f"Listening ({mode_tag}) — press Play on your player!"
                        elif kind == "track_start":
                            idx = int(ev.get("index") or 1)
                            with meta_lock:
                                ls_name = current_ls_meta.get("name") or ""
                            tlabel = ls_name or (names_clean[idx - 1] if idx - 1 < len(names_clean) else f"Track {idx:02d}")
                            with self._lock:
                                self._state["recording_now"] = True
                                self._state["message"] = f"Recording #{idx:02d}: {tlabel}..."
                        elif kind == "track_done":
                            idx = int(ev.get("index") or 1)
                            src = Path(str(ev.get("path") or ""))
                            disc = int(ev.get("discontinuities") or 0)
                            with meta_lock:
                                popped = meta_fifo.pop(0) if meta_fifo else dict(current_ls_meta)
                            tlabel = (popped.get("name") if use_librespot_events else "") or (
                                names_clean[idx - 1] if idx - 1 < len(names_clean) else f"Track {idx:02d}"
                            )
                            eff_artist = (popped.get("artists") if use_librespot_events else "") or artist or ""
                            eff_album = (popped.get("album") if use_librespot_events else "") or album or ""
                            existing_dir = find_existing_track_dir(self.root, eff_artist, eff_album, tlabel)
                            if existing_dir is not None:
                                tdir = existing_dir
                            else:
                                dir_slug = f"{idx:02d}_{ll.slug_part(tlabel) or 'track'}"
                                tdir = ll.work_dir(eff_artist, eff_album, dir_slug, root=self.root)
                                tdir.mkdir(parents=True, exist_ok=True)
                            dst_mix = tdir / "mix.wav"
                            if src.is_file():
                                new_dur = _wav_duration_sec(src)
                                old_dur = _wav_duration_sec(dst_mix) if dst_mix.is_file() else 0.0
                                if existing_dir is not None and old_dur > 30.0 and new_dur < old_dur * 0.5:
                                    # Protect a full existing take from being overwritten by a short fragment.
                                    src.unlink(missing_ok=True)
                                    with self._lock:
                                        self._state["recording_now"] = False
                                        self._state["message"] = f"Skipped short fragment ({new_dur:.0f}s) for existing '{tlabel}' ({old_dur:.0f}s)"
                                else:
                                    shutil.move(str(src), str(dst_mix))
                                    stale_voc = tdir / "vocals.wav"
                                    if stale_voc.is_file():
                                        stale_voc.unlink(missing_ok=True)
                                    st_exists = (tdir / "state.json").is_file()
                                    has_existing_segs = bool(ll.load_state(tdir / "state.json").get("segments")) if st_exists else False
                                    self.magic.enqueue(
                                        [
                                            {
                                                "track_dir": str(tdir),
                                                "name": tlabel,
                                                "artist": eff_artist,
                                                "album": eff_album,
                                                "audio_path": "" if has_existing_segs else str(dst_mix),
                                                "language": language or "en",
                                                "sync_words": has_existing_segs,
                                                "force": not has_existing_segs,
                                            }
                                        ],
                                        label=f"Live Capture: {eff_album or eff_artist or 'Album'}",
                                        fast=fast,
                                    )
                                    with self._lock:
                                        self._state["tracks_captured"] += 1
                                        self._state["recording_now"] = False
                                        self._state["discontinuities"] += disc
                                        self._state["version"] += 1
                                        verb = "Merged into existing" if existing_dir is not None else f"Captured #{idx:02d}"
                                        self._state["message"] = f"{verb} ({tlabel}) -> queued for Whisper sync!"
                        elif kind == "track_discarded":
                            with meta_lock:
                                if meta_fifo:
                                    meta_fifo.pop(0)
                            with self._lock:
                                self._state["recording_now"] = False
                                self._state["message"] = f"Skipped short clip ({float(ev.get('duration_sec') or 0):.0f}s) — still listening"
                        elif kind == "album_done":
                            with self._lock:
                                self._state["recording_now"] = False
                                self._state["message"] = f"Capture finished ({self._state['tracks_captured']} track(s), {int(ev.get('discontinuities') or 0)} drops)"
                finally:
                    proc.stdout.close()
                proc.wait()
            except Exception as exc:
                with self._lock:
                    self._state["message"] = f"Capture error: {exc}"
            finally:
                watcher_stop.set()
                if watcher is not None:
                    watcher.join(timeout=2)
                with self._lock:
                    self._proc = None
                    self._state["active"] = False
                    self._state["recording_now"] = False
                    stg = self._staging
                    self._staging = None
                    self._stop_file = None
                if stg and stg.exists():
                    shutil.rmtree(stg, ignore_errors=True)

        self._thread = threading.Thread(target=_worker, daemon=True)
        self._thread.start()
        return True, HTTPStatus.OK, "listening"

    def stop(self) -> dict:
        with self._lock:
            sf = self._stop_file
            if self._state["active"]:
                self._state["message"] = "Stopping & finalizing current track..."
        if sf is not None:
            try:
                sf.write_text("stop", encoding="utf-8")
            except Exception:
                pass
        return self.snapshot()


def is_loopback_host(host: str) -> bool:
    return host in {"127.0.0.1", "localhost", "::1"}


def _infer_track_number(data: dict, dir_name: str) -> int | None:
    raw = data.get("track_number")
    if raw is not None and str(raw).strip() != "":
        try:
            n = int(raw)
            if n > 0:
                return n
        except (TypeError, ValueError):
            pass
    m = re.match(r"^(\d+)[_\-\s]", dir_name or "")
    if m:
        try:
            n = int(m.group(1))
            if n > 0:
                return n
        except ValueError:
            pass
    return None


def list_tracks(root: Path) -> list[dict]:
    root = root.resolve()
    tracks = []
    if not root.exists():
        return tracks
    for st in sorted(root.rglob("state.json")):
        try:
            rel_dir = st.parent.resolve().relative_to(root)
        except ValueError:
            continue
        track_id = rel_dir.as_posix()
        try:
            data = ll.load_state(st)
        except Exception:
            continue
        segs = data.get("segments") or []
        locked = sum(1 for s in segs if s.get("locked"))
        has_words = any(bool(s.get("words")) for s in segs)
        tracks.append(
            {
                "id": track_id,
                "name": data.get("name") or st.parent.name,
                "artist": data.get("artist") or "",
                "album": data.get("album") or "",
                "track_number": _infer_track_number(data, st.parent.name),
                "language": data.get("language") or "en",
                "segments_total": len(segs),
                "segments_locked": locked,
                "has_words": has_words,
                "has_mix": (st.parent / "mix.wav").is_file(),
                "has_vocals": (st.parent / "vocals.wav").is_file(),
                "preroll_seconds": float(data.get("preroll_seconds") or 0.0),
                "song_seconds": data.get("song_seconds"),
            }
        )
    tracks.sort(key=lambda t: (t["track_number"] if t["track_number"] is not None else 9999, t["id"].lower()))
    return tracks


def resolve_track_dir(root: Path, track_id: str) -> Path:
    if not track_id or "\x00" in track_id or "\\" in track_id:
        raise ValueError("invalid track id")
    parts = [p for p in track_id.split("/") if p]
    if not parts or any(p in {".", ".."} or ":" in p for p in parts):
        raise ValueError("invalid track id")
    base = root.resolve()
    candidate = (base.joinpath(*parts)).resolve()
    try:
        candidate.relative_to(base)
    except ValueError as exc:
        raise ValueError("track path escapes root") from exc
    if candidate == base or not (candidate / "state.json").is_file():
        raise FileNotFoundError("track not found")
    return candidate


STUDIO_HTML = """<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>GodBrain Lyrics Sync Studio</title>
<style>
  :root{
    --bg:#060B16;--panel:#0C1628;--panel2:#091121;--border:#233D6B;
    --ink:#F4F6F8;--muted:#8FA4C2;--dim:#546987;
    --crimson:#BF0A30;--crimson-hi:#E11D48;--blue:#60A5FA;--ok:#2ECC71;--warn:#F59E0B;
    --mood-a:225,29,72;--mood-b:59,130,246;--pulse:0;
  }
  *{box-sizing:border-box}
  html,body{height:100%}
  body{
    margin:0;background:var(--bg);color:var(--ink);
    font:14px/1.45 "Segoe UI",system-ui,-apple-system,sans-serif;
    border-top:3px solid var(--crimson);
    display:flex;flex-direction:column;overflow:hidden;
  }
  header{
    position:relative;z-index:20;
    display:flex;align-items:center;justify-content:space-between;
    padding:10px 18px;background:rgba(12,22,40,.92);
    backdrop-filter:blur(12px);
    border-bottom:1px solid var(--border);gap:10px;flex-wrap:wrap;
  }
  .brand-wrap{display:flex;align-items:center;gap:14px}
  .brand{display:flex;align-items:center;gap:9px;font-weight:700;font-size:16px;letter-spacing:.01em}
  .brand::before{content:"";width:4px;height:18px;background:var(--crimson-hi);border-radius:2px;display:inline-block}
  .mode-switch{
    display:inline-flex;background:#070E1C;border:1px solid var(--border);
    border-radius:999px;padding:3px;gap:2px;
  }
  .mode-switch button{
    border:0;background:transparent;color:var(--muted);
    padding:5px 14px;border-radius:999px;font-size:12px;font-weight:700;cursor:pointer;
    transition:background .15s,color .15s;
  }
  .mode-switch button.active{background:var(--crimson);color:#fff}
  .mode-switch button:hover:not(.active){color:var(--ink);background:rgba(255,255,255,.06)}
  .toolbar{display:flex;gap:7px;flex-wrap:wrap;align-items:center}
  button,.btn{
    background:#111F38;color:var(--ink);border:1px solid #31538C;border-radius:7px;
    padding:6px 11px;font-size:12px;font-weight:600;cursor:pointer;text-decoration:none;
    transition:background .14s,border-color .14s,transform .08s;
  }
  button:hover,.btn:hover{background:#182C50;border-color:var(--crimson-hi)}
  button:active{transform:translateY(1px)}
  button.primary{background:var(--crimson);border-color:#E0314B}
  button.primary:hover{background:var(--crimson-hi)}
  button.ok{background:#134E2E;border-color:var(--ok)}
  button.pill-on{background:rgba(96,165,250,.18);border-color:var(--blue);color:#fff}
  .save-pill{
    display:none;align-items:center;gap:5px;padding:3px 9px;border-radius:999px;
    font-size:11px;font-weight:700;border:1px solid rgba(46,204,113,.35);
    background:rgba(19,78,46,.35);color:#86EFAC;
  }
  body.mode-editor .save-pill{display:inline-flex}
  .save-pill.saving{background:rgba(245,158,11,.18);border-color:rgba(245,158,11,.5);color:#FDE68A}
  .save-pill.err{background:rgba(191,10,48,.25);border-color:var(--crimson-hi);color:#FCA5A5}
  .editor-only{display:none}
  body.mode-editor .editor-only{display:inline-flex;align-items:center}

  .workspace{flex:1;display:flex;min-height:0;position:relative;overflow:hidden}
  aside{
    width:288px;flex-shrink:0;background:rgba(9,17,33,.94);
    border-right:1px solid var(--border);padding:12px;
    display:flex;flex-direction:column;min-height:0;
    z-index:10;transition:margin-left .2s ease,opacity .2s ease;
  }
  #trackList{flex:1;overflow-y:auto;min-height:0;padding-right:2px}
  .gtfo-bin{
    margin-top:10px;padding:11px 10px;border-radius:9px;flex-shrink:0;
    border:1.5px dashed rgba(225,29,72,.45);background:rgba(127,29,29,.16);
    color:#FDA4AF;font-size:12px;font-weight:800;letter-spacing:.04em;text-align:center;
    text-transform:uppercase;user-select:none;
    transition:background .15s,border-color .15s,transform .12s,box-shadow .15s;
  }
  .gtfo-bin.hot{
    background:rgba(191,10,48,.42);border-color:#FB7185;color:#fff;
    transform:scale(1.02);box-shadow:0 0 22px rgba(225,29,72,.55);
  }
  .track-del-btn{
    opacity:0;flex-shrink:0;width:22px;height:22px;padding:0;border-radius:6px;
    background:rgba(127,29,29,.45);border:1px solid rgba(248,113,113,.4);color:#FCA5A5;
    font-size:13px;font-weight:800;line-height:1;display:inline-flex;align-items:center;justify-content:center;
    transition:opacity .12s,background .12s;
  }
  .track:hover .track-del-btn{opacity:.85}
  .track-del-btn:hover{opacity:1;background:var(--crimson-hi);border-color:#fff;color:#fff}
  body.sidebar-hidden aside{margin-left:-288px;opacity:0;pointer-events:none}
  .aside-head{
    display:flex;align-items:center;justify-content:space-between;
    color:var(--muted);font-size:11px;font-weight:700;letter-spacing:.08em;margin-bottom:10px;
  }
  .aside-filters{display:flex;flex-direction:column;gap:6px;margin-bottom:10px;flex-shrink:0}
  .aside-filters select,.aside-filters input{
    width:100%;background:#060D19;color:var(--ink);border:1px solid #233D6B;
    border-radius:6px;padding:5px 8px;font-size:12px;font-family:inherit;outline:none;
  }
  .aside-filters select:focus,.aside-filters input:focus{border-color:var(--blue)}
  .album-group{margin-bottom:10px}
  .album-title{
    font-size:11px;font-weight:700;letter-spacing:.05em;text-transform:uppercase;
    color:var(--blue);padding:6px 6px;border-radius:7px;background:rgba(16,32,60,.55);
    border:1px solid rgba(35,61,107,.55);margin-bottom:6px;cursor:pointer;
    display:flex;align-items:center;justify-content:space-between;gap:6px;user-select:none;
  }
  .album-title:hover{border-color:rgba(96,165,250,.75);background:rgba(19,38,72,.8)}
  .album-title-left{display:flex;align-items:center;gap:5px;min-width:0;overflow:hidden}
  .album-title-name{white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
  .album-done-dot{
    display:inline-flex;align-items:center;justify-content:center;flex-shrink:0;
    padding:1px 5px;border-radius:4px;font-size:9px;font-weight:800;
    background:rgba(46,204,113,.2);color:#6EE7B7;border:1px solid rgba(46,204,113,.45);
  }
  .album-group.collapsed .album-tracks{display:none}
  .album-acts{display:inline-flex;gap:3px;flex-shrink:0}
  .album-acts button{
    padding:2px 6px;font-size:10px;border-radius:5px;font-weight:700;
    background:#10203C;border:1px solid #2B4B82;color:#D6E6FF;
  }
  .album-acts button.fast-btn{
    background:rgba(245,158,11,.15);border-color:rgba(245,158,11,.55);color:#FDE68A;
  }
  .album-acts button.fast-btn:hover{background:rgba(245,158,11,.28);border-color:#F59E0B}
  .album-acts button:hover{border-color:var(--crimson-hi);color:#fff}
  .track{
    padding:9px 10px;border:1px solid rgba(35,61,107,.55);border-radius:8px;
    background:rgba(12,22,40,.85);margin-bottom:6px;cursor:pointer;
    display:flex;align-items:center;gap:10px;transition:border-color .14s,background .14s;
  }
  .track:hover{border-color:rgba(96,165,250,.7);background:#12223F}
  .track.active{border-color:var(--crimson-hi);background:linear-gradient(90deg,rgba(191,10,48,.22),rgba(19,35,64,.95))}
  .track.dragging{opacity:.4}
  .track.drag-over{border-top:2px solid var(--blue);box-shadow:0 -3px 10px rgba(96,165,250,.45)}
  .album-group.drag-over-album{outline:1px dashed var(--blue);border-radius:8px;background:rgba(96,165,250,.06)}
  .track-idx{
    width:22px;height:22px;border-radius:6px;background:rgba(255,255,255,.06);
    display:flex;align-items:center;justify-content:center;
    font-size:11px;font-weight:700;color:var(--muted);flex-shrink:0;
  }
  .track.active .track-idx{background:var(--crimson);color:#fff}
  .eq-bars{display:none;align-items:flex-end;gap:2px;height:12px}
  .eq-bars span{width:2.5px;background:#fff;border-radius:2px;animation:eq .7s ease-in-out infinite alternate}
  .eq-bars span:nth-child(2){animation-delay:.18s}
  .eq-bars span:nth-child(3){animation-delay:.36s}
  body.is-playing .track.active .track-num{display:none}
  body.is-playing .track.active .eq-bars{display:flex}
  @keyframes eq{from{height:3px}to{height:12px}}
  .track-info{min-width:0;flex:1}
  .track .t-title{font-weight:700;font-size:13px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
  .track .t-meta{color:var(--muted);font-size:11px;margin-top:2px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
  .badge-ws{
    display:inline-block;padding:1px 5px;border-radius:4px;font-size:10px;font-weight:700;
    background:rgba(96,165,250,.15);color:var(--blue);border:1px solid rgba(96,165,250,.35);margin-left:4px;
  }

  /* STAGE MODE (Spotify / Apple Music Live Lyrics) */
  #stageView{
    flex:1;position:relative;display:flex;flex-direction:column;min-width:0;min-height:0;overflow:hidden;
    background:linear-gradient(180deg, #070D1B 0%, #050912 100%);
  }
  #stageView::before{
    content:"";position:absolute;inset:-18%;pointer-events:none;z-index:0;
    background:
      radial-gradient(56% 52% at 24% 24%, rgba(var(--mood-a), .24), transparent 70%),
      radial-gradient(54% 50% at 78% 74%, rgba(var(--mood-b), .22), transparent 72%);
    opacity:.78;transform:translate3d(0,0,0) scale(1);
    will-change:transform,opacity;
  }
  body.is-playing #stageView::before{animation:ambientDrift 11s ease-in-out infinite alternate}
  @keyframes ambientDrift{
    0%{transform:translate3d(-1.5%,-1%,0) scale(1);opacity:.72}
    100%{transform:translate3d(1.8%,1.4%,0) scale(1.06);opacity:.96}
  }
  body.mode-editor #stageView{display:none}
  .magic-banner{
    position:relative;z-index:9;display:none;align-items:center;gap:12px;flex-wrap:wrap;
    padding:8px 20px;background:rgba(13,26,49,.94);border-bottom:1px solid rgba(96,165,250,.35);
    font-size:12px;
  }
  .magic-banner.show{display:flex}
  .magic-pill{
    display:inline-flex;align-items:center;gap:6px;padding:2px 9px;border-radius:999px;
    font-size:11px;font-weight:800;background:rgba(191,10,48,.22);border:1px solid var(--crimson-hi);color:#fff;
  }
  .magic-pill.gpu{background:rgba(245,158,11,.2);border-color:#F59E0B;color:#FDE68A}
  .magic-pill.live{background:rgba(46,204,113,.2);border-color:var(--ok);color:#86EFAC}
  .magic-bar{width:140px;height:6px;border-radius:999px;background:rgba(143,164,194,.2);overflow:hidden}
  .magic-bar-fill{height:100%;width:0%;background:linear-gradient(90deg, var(--crimson-hi), var(--blue));transition:width .25s ease}
  .magic-step{color:var(--muted);flex:1;min-width:160px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}

  /* MODALS */
  .modal-bg{
    position:fixed;inset:0;z-index:50;background:rgba(3,7,16,.76);backdrop-filter:blur(6px);
    display:none;align-items:center;justify-content:center;padding:18px;
  }
  .modal-bg.open{display:flex}
  .modal{
    width:100%;max-width:520px;background:var(--panel);border:1px solid var(--border);
    border-radius:12px;padding:18px 20px;box-shadow:0 20px 60px rgba(0,0,0,.7);
    display:flex;flex-direction:column;gap:12px;
  }
  .modal h3{margin:0;font-size:16px;display:flex;align-items:center;justify-content:space-between}
  .field{display:flex;flex-direction:column;gap:4px}
  .field label{font-size:11px;font-weight:700;color:var(--muted);text-transform:uppercase;letter-spacing:.05em}
  .field input,.field select,.field textarea{
    background:#060D19;color:var(--ink);border:1px solid #2B497D;border-radius:6px;
    padding:7px 9px;font-size:13px;font-family:inherit;
  }
  .field-row{display:grid;grid-template-columns:1fr 1fr;gap:10px}
  .modal-note{font-size:12px;color:var(--muted);background:#071020;border:1px solid #1E355C;border-radius:7px;padding:8px 10px}
  .modal-acts{display:flex;gap:8px;justify-content:flex-end;flex-wrap:wrap;margin-top:4px}
  .stage-topbar{
    position:relative;z-index:5;
    display:flex;align-items:center;justify-content:space-between;gap:12px;
    padding:16px 28px 8px;
  }
  .stage-meta{display:flex;align-items:center;gap:14px;min-width:0}
  .cover-art{
    width:52px;height:52px;border-radius:12px;flex-shrink:0;
    background:linear-gradient(135deg, rgba(var(--mood-a), .95), rgba(var(--mood-b), .9));
    box-shadow:0 8px 24px rgba(0,0,0,.45), inset 0 1px 0 rgba(255,255,255,.25);
    display:flex;align-items:center;justify-content:center;
    font-weight:800;font-size:18px;letter-spacing:.03em;color:#fff;position:relative;overflow:hidden;
  }
  .cover-art::after{
    content:"";position:absolute;inset:0;
    background:radial-gradient(circle at 30% 25%, rgba(255,255,255,.28), transparent 55%);
  }
  .stage-titles{min-width:0}
  .stage-track-name{font-size:20px;font-weight:800;letter-spacing:-.01em;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
  .stage-sub{font-size:13px;color:var(--muted);display:flex;align-items:center;gap:8px;flex-wrap:wrap}
  .sync-pill{
    display:inline-flex;align-items:center;gap:5px;padding:2px 8px;border-radius:999px;
    font-size:11px;font-weight:700;background:rgba(46,204,113,.14);color:#6EE7B7;border:1px solid rgba(46,204,113,.32);
  }
  .sync-pill .dot{width:6px;height:6px;border-radius:50%;background:var(--ok)}
  body.is-playing .sync-pill .dot{animation:blink 1.2s ease-in-out infinite}
  @keyframes blink{0%,100%{opacity:1}50%{opacity:.25}}
  .stage-quick{display:flex;align-items:center;gap:8px;flex-shrink:0}
  .recenter-btn{
    position:absolute;right:28px;bottom:22px;z-index:8;
    background:rgba(12,22,40,.92);border:1px solid var(--blue);color:#fff;
    padding:7px 14px;border-radius:999px;font-size:12px;font-weight:700;
    box-shadow:0 8px 24px rgba(0,0,0,.5);display:none;
  }
  .recenter-btn.show{display:inline-flex;align-items:center;gap:6px}

  .lyrics-viewport{
    flex:1;overflow-y:auto;position:relative;scroll-behavior:smooth;
    padding:30vh 8vw 36vh;
    mask-image:linear-gradient(180deg, transparent 0%, #000 13%, #000 84%, transparent 100%);
    -webkit-mask-image:linear-gradient(180deg, transparent 0%, #000 13%, #000 84%, transparent 100%);
  }
  .lyrics-viewport::-webkit-scrollbar{width:6px}
  .lyrics-viewport::-webkit-scrollbar-thumb{background:rgba(143,164,194,.22);border-radius:999px}
  .lyrics-flow{max-width:860px;margin:0 auto;display:flex;flex-direction:column;gap:22px}
  .stage-line{
    position:relative;
    font-size:clamp(22px, 3vw, 36px);line-height:1.28;font-weight:800;letter-spacing:-.015em;
    color:rgba(244,246,248,.34);cursor:pointer;
    transform-origin:left center;
    transition:color .22s ease, opacity .22s ease, transform .24s cubic-bezier(.2,.8,.2,1), filter .22s ease;
    padding:4px 40px 4px 0;user-select:none;
  }
  .stage-line .line-edit-btn{
    position:absolute;right:0;top:50%;transform:translateY(-50%);
    opacity:0;pointer-events:none;
    background:rgba(12,22,40,.92);border:1px solid #3B62A8;color:#DCE9FF;
    border-radius:7px;padding:4px 8px;font-size:12px;font-weight:700;line-height:1;
    transition:opacity .14s ease, border-color .14s ease;
  }
  .stage-line:hover .line-edit-btn,.stage-line.active .line-edit-btn{opacity:.82;pointer-events:auto}
  .stage-line .line-edit-btn:hover{opacity:1;border-color:var(--crimson-hi);color:#fff}
  .stage-edit-box{
    display:flex;align-items:center;gap:8px;flex-wrap:wrap;
    background:rgba(10,19,36,.96);border:1px solid var(--blue);border-radius:10px;
    padding:10px 12px;box-shadow:0 12px 32px rgba(0,0,0,.55);
  }
  .stage-edit-box input{
    flex:1;min-width:220px;background:#050B16;color:#fff;
    border:1px solid #31538C;border-radius:7px;padding:8px 11px;
    font-size:18px;font-weight:700;font-family:inherit;outline:none;
  }
  .stage-edit-box input:focus{border-color:var(--crimson-hi)}
  .stage-edit-ts{font-family:Consolas,monospace;font-size:11px;color:var(--muted)}
  .stage-toast{
    position:absolute;left:50%;bottom:24px;transform:translateX(-50%);z-index:12;
    background:rgba(19,78,46,.95);border:1px solid var(--ok);color:#ECFDF5;
    padding:7px 15px;border-radius:999px;font-size:12px;font-weight:700;
    box-shadow:0 10px 28px rgba(0,0,0,.55);opacity:0;pointer-events:none;transition:opacity .18s ease;
  }
  .stage-toast.show{opacity:1}
  .stage-line:hover{color:rgba(244,246,248,.82)}
  .stage-line.past{color:rgba(244,246,248,.28)}
  .stage-line.upcoming{color:rgba(203,218,238,.48)}
  .stage-line.next-up{color:rgba(226,236,248,.66)}
  .stage-line.active{
    color:#FFFFFF;transform:scale(1.03);
    text-shadow:0 4px 28px rgba(var(--mood-b), .32);
  }
  .stage-line .sw{
    display:inline-block;margin-right:.24em;position:relative;
    transition:color .09s linear, transform .12s ease, text-shadow .12s ease;
  }
  .stage-line.active .sw{color:rgba(244,246,248,.42)}
  .stage-line.active .sw.done{color:#FFFFFF}
  .stage-line.active .sw.now{
    color:#FFFFFF;transform:translateY(-2px);
    text-shadow:0 0 18px rgba(var(--mood-a), .85), 0 0 28px rgba(96,165,250,.55);
  }
  .stage-line.active .sw.now::after{
    content:"";position:absolute;left:0;right:0;bottom:-3px;height:3px;border-radius:3px;
    background:linear-gradient(90deg, var(--crimson-hi), var(--blue));
  }
  .stage-wait{
    display:none;align-items:center;gap:10px;padding:6px 0;
  }
  .stage-wait.show{display:flex}
  .stage-wait .wd{
    width:11px;height:11px;border-radius:50%;background:rgba(244,246,248,.75);
    animation:waitpulse 1.2s ease-in-out infinite;
  }
  .stage-wait .wd:nth-child(2){animation-delay:.22s}
  .stage-wait .wd:nth-child(3){animation-delay:.44s}
  .stage-wait .wt{font-size:13px;font-weight:700;color:var(--muted);letter-spacing:.04em;text-transform:uppercase;margin-left:4px}
  @keyframes waitpulse{0%,100%{opacity:.28;transform:scale(.85)}50%{opacity:1;transform:scale(1.18)}}
  .stage-empty{
    text-align:center;color:var(--muted);padding:12vh 20px;font-size:18px;font-weight:600;
  }

  /* EDITOR MODE */
  #editorView{
    flex:1;display:none;flex-direction:column;min-width:0;min-height:0;padding:14px 16px;gap:12px;overflow:hidden;
  }
  body.mode-editor #editorView{display:flex}
  .player-card{background:var(--panel);border:1px solid var(--border);border-radius:8px;padding:12px 14px;display:flex;flex-direction:column;gap:10px}
  .player-row{display:flex;align-items:center;gap:10px;flex-wrap:wrap}
  audio{flex:1;min-width:240px;height:36px}
  .karaoke{min-height:46px;padding:10px 14px;border-radius:6px;background:#060D19;border:1px solid #1F355C;font-size:18px;font-weight:600;display:flex;flex-wrap:wrap;gap:6px;align-items:center}
  .karaoke .kw{color:var(--muted);transition:color .08s}
  .karaoke .kw.on{color:#FFFFFF;text-shadow:0 0 12px rgba(96,165,250,.8);border-bottom:2px solid var(--crimson-hi)}
  .seg-list{flex:1;overflow-y:auto;display:flex;flex-direction:column;gap:6px;padding-right:4px}
  .seg{display:grid;grid-template-columns:256px 1fr 212px;gap:8px;align-items:center;background:var(--panel);border:1px solid #1F355C;border-radius:6px;padding:8px 10px}
  .seg.now{border-color:var(--blue);background:#132340}
  .seg.locked{border-left:3px solid var(--ok)}
  .times{display:flex;gap:4px;align-items:center;font-family:Consolas,monospace;font-size:12px}
  .times input{width:76px;background:#060D19;color:var(--ink);border:1px solid #2B497D;border-radius:4px;padding:3px 5px;font-family:Consolas,monospace;font-size:12px}
  .times button.nudge{padding:3px 6px;font-size:11px;font-family:Consolas,monospace;min-width:34px}
  .seg input.txt{width:100%;background:#060D19;color:var(--ink);border:1px solid #2B497D;border-radius:4px;padding:6px 8px;font-size:13px}
  .seg .ops{display:flex;gap:4px;justify-content:flex-end}
  .drawer{background:var(--panel);border:1px solid var(--border);border-radius:8px;padding:12px;display:none;flex-direction:column;gap:8px}
  .drawer.open{display:flex}
  textarea{width:100%;min-height:110px;background:#060D19;color:var(--ink);border:1px solid var(--border);border-radius:6px;padding:8px;font-family:Consolas,monospace;font-size:12px}
  .status{font-size:12px;color:var(--blue)}

  /* BOTTOM SPOTIFY-STYLE TRANSPORT BAR */
  .transport{
    position:relative;z-index:20;
    background:rgba(9,16,30,.96);backdrop-filter:blur(14px);
    border-top:1px solid var(--border);
    padding:10px 18px;
    display:grid;grid-template-columns:250px 1fr 270px;align-items:center;gap:16px;
  }
  .tp-left{display:flex;align-items:center;gap:11px;min-width:0}
  .tp-mini-art{
    width:40px;height:40px;border-radius:8px;flex-shrink:0;
    background:linear-gradient(135deg, rgba(var(--mood-a), .95), rgba(var(--mood-b), .9));
    display:flex;align-items:center;justify-content:center;font-weight:800;font-size:14px;color:#fff;
  }
  .tp-meta{min-width:0}
  .tp-title{font-weight:700;font-size:13px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
  .tp-artist{font-size:11px;color:var(--muted);white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
  .tp-center{display:flex;flex-direction:column;align-items:center;gap:6px;min-width:0}
  .tp-buttons{display:flex;align-items:center;gap:10px}
  .tp-icon{
    background:transparent;border:1px solid transparent;color:var(--muted);
    width:32px;height:32px;border-radius:50%;padding:0;
    display:inline-flex;align-items:center;justify-content:center;font-size:14px;
  }
  .tp-icon:hover{color:#fff;background:rgba(255,255,255,.08);border-color:rgba(255,255,255,.14)}
  .tp-icon.on{color:var(--blue)}
  .tp-play{
    width:38px;height:38px;border-radius:50%;padding:0;
    background:#fff;color:#060B16;border:0;
    display:inline-flex;align-items:center;justify-content:center;font-size:15px;font-weight:900;
    box-shadow:0 4px 16px rgba(255,255,255,.22);
  }
  .tp-play:hover{background:#F1F5F9;border:0;transform:scale(1.06)}
  .tp-scrub{width:100%;max-width:620px;display:flex;align-items:center;gap:9px}
  .tp-time{font-family:Consolas,monospace;font-size:11px;color:var(--muted);min-width:38px;text-align:center}
  .scrub-track{
    flex:1;height:6px;border-radius:999px;background:rgba(143,164,194,.22);
    position:relative;cursor:pointer;overflow:visible;
  }
  .scrub-fill{
    height:100%;width:0%;border-radius:999px;
    background:linear-gradient(90deg, var(--crimson-hi), var(--blue));
    position:relative;pointer-events:none;
  }
  .scrub-fill::after{
    content:"";position:absolute;right:-6px;top:50%;transform:translateY(-50%) scale(0);
    width:12px;height:12px;border-radius:50%;background:#fff;box-shadow:0 0 10px rgba(96,165,250,.8);
    transition:transform .12s;
  }
  .scrub-track:hover .scrub-fill::after,.scrub-track.dragging .scrub-fill::after{transform:translateY(-50%) scale(1)}
  .tp-right{display:flex;align-items:center;justify-content:flex-end;gap:8px}
  .src-pill{
    display:inline-flex;background:#070E1C;border:1px solid var(--border);border-radius:999px;padding:2px;
  }
  .src-pill button{
    border:0;background:transparent;color:var(--muted);padding:4px 9px;border-radius:999px;font-size:11px;font-weight:700;
  }
  .src-pill button.active{background:rgba(96,165,250,.22);color:#fff}
  .vol-range{width:74px;accent-color:var(--blue);cursor:pointer}
  .kbd-hint{font-size:11px;color:var(--dim)}

  body.fullscreen-stage header,
  body.fullscreen-stage aside{display:none}
  body.fullscreen-stage .lyrics-viewport{padding:32vh 11vw 38vh}

  @media(max-width:960px){
    .transport{grid-template-columns:1fr;gap:8px}
    .tp-left,.tp-right{justify-content:space-between}
    aside{position:absolute;top:0;bottom:0;left:0;box-shadow:8px 0 32px rgba(0,0,0,.6)}
    .seg{grid-template-columns:1fr}
  }
</style>
</head>
<body class="mode-stage">
<header>
  <div class="brand-wrap">
    <button id="btnSidebar" title="Toggle Track Queue (Q)">&#9776;</button>
    <div class="brand">GodBrain Lyrics Sync Studio</div>
    <div class="mode-switch" role="tablist">
      <button id="btnModeStage" class="active" role="tab" aria-selected="true">&#9654; Stage</button>
      <button id="btnModeEditor" role="tab" aria-selected="false">&#9998; Editor</button>
    </div>
  </div>
  <div class="toolbar">
    <button id="btnAuth" style="display:none">Set Token</button>
    <button id="btnOpenFolder" title="Batch-sync a local folder of audio files">+ Folder</button>
    <button id="btnOpenCapture" title="Per-process WASAPI album capture (no ShareX/system bleed)">&#127897; Listen to Album</button>
    <button id="btnAlignDrawer" class="editor-only">Forced Align Lyrics</button>
    <button id="btnUndo" class="editor-only" disabled title="Undo last edit on this track">&#8617; Undo</button>
    <span id="savePill" class="save-pill">&#10003; Saved</span>
    <button id="btnSave" class="primary editor-only" title="Auto-saves after every edit; click to force immediate rebuild">Rebuild Exports</button>
    <button id="dlLrc" class="editor-only">LRC</button>
    <button id="dlElrc" class="editor-only">eLRC (Word)</button>
    <button id="dlTtml" class="editor-only">TTML</button>
    <button id="dlSrt" class="editor-only">SRT</button>
    <button id="dlDiffs" class="editor-only">Opt-In Diffs JSONL</button>
    <button id="btnFullscreen" title="Fullscreen Stage (F)">&#9974; Fullscreen</button>
  </div>
</header>

<div id="magicBanner" class="magic-banner">
  <span id="magicPill" class="magic-pill">SYNCING</span>
  <strong id="magicTrack"></strong>
  <div id="magicBarWrap" class="magic-bar"><div id="magicBarFill" class="magic-bar-fill"></div></div>
  <span id="magicStep" class="magic-step"></span>
  <button id="btnStopCapture" style="display:none">Stop Listening</button>
  <button id="btnCancelMagic" style="display:none">Cancel Sync</button>
</div>

<div class="workspace">
  <aside id="sidebar">
    <div class="aside-head">
      <span>LIBRARY &amp; PROJECTS</span>
      <span id="trackCount">0</span>
    </div>
    <div class="aside-filters">
      <select id="artistFilter" aria-label="Filter by Artist"><option value="">All Artists</option></select>
      <input id="trackSearch" type="search" placeholder="Filter albums or tracks..." aria-label="Filter albums or tracks">
    </div>
    <div id="trackList"></div>
    <div id="gtfoBin" class="gtfo-bin" title="Drag any track here to delete it from disk">&#128465; GTFO &middot; Drop Track to Delete</div>
  </aside>

  <section id="stageView" aria-label="Live Lyrics Stage">
    <div class="stage-topbar">
      <div class="stage-meta">
        <div id="stageCover" class="cover-art">GB</div>
        <div class="stage-titles">
          <div style="display:flex;align-items:center;gap:8px;min-width:0">
            <div id="stageTitle" class="stage-track-name">Select a track</div>
            <button id="btnStageRename" title="Edit track title, artist & album" style="padding:3px 8px;font-size:11px;flex-shrink:0">&#9998; Rename</button>
            <button id="btnStageResyncGpu" title="Re-run 4080 GPU word-sync on this track only (~12s)" style="padding:3px 8px;font-size:11px;flex-shrink:0;background:rgba(245,158,11,.15);border-color:rgba(245,158,11,.55);color:#FDE68A">&#9889; Re-sync GPU</button>
          </div>
          <div class="stage-sub">
            <span id="stageSubtitle">GodBrain Local Synced Lyrics</span>
            <span id="stageSyncBadge" class="sync-pill"><span class="dot"></span><span id="stageSyncText">READY</span></span>
          </div>
        </div>
      </div>
      <div class="stage-quick">
        <span class="kbd-hint">Space play &middot; Dbl-click / &#9998; edit line &middot; F fullscreen</span>
      </div>
    </div>

    <div id="lyricsViewport" class="lyrics-viewport">
      <div id="lyricsFlow" class="lyrics-flow">
        <div class="stage-empty">Select a track from the queue to start live synced lyrics.</div>
      </div>
    </div>
    <div id="stageToast" class="stage-toast"></div>
    <button id="btnRecenter" class="recenter-btn">&#8635; Sync to Live Line</button>
  </section>

  <main id="editorView" aria-label="Lyrics Sync Editor">
    <div class="player-card">
      <div class="player-row">
        <strong id="curTitle">Select a track</strong>
        <button id="btnEditorRename" title="Edit track title, artist & album" style="padding:3px 8px;font-size:11px">&#9998; Rename</button>
        <button id="btnEditorResyncGpu" title="Re-run 4080 GPU word-sync on this track only (~12s)" style="padding:3px 8px;font-size:11px;background:rgba(245,158,11,.15);border-color:rgba(245,158,11,.55);color:#FDE68A">&#9889; Re-sync GPU</button>
        <button id="btnEditorSplit" title="Losslessly split this track into two at the current playhead" style="padding:3px 8px;font-size:11px">&#9986; Split at Playhead</button>
        <span id="status" class="status"></span>
        <div style="margin-left:auto;display:flex;gap:6px">
          <button id="btnSrcMix">Full Mix</button>
          <button id="btnSrcVocals">Isolated Vocals</button>
        </div>
      </div>
      <div class="player-row">
        <audio id="player" controls preload="auto"></audio>
      </div>
      <div id="karaoke" class="karaoke"><span class="kw">Play audio to preview live karaoke word sync</span></div>
    </div>
    <div id="alignDrawer" class="drawer">
      <div style="display:flex;justify-content:space-between;align-items:center">
        <strong>Paste Artist Lyrics &rarr; Forced Alignment (Needleman-Wunsch onto Vocal Timestamps)</strong>
        <button id="btnDoAlign" class="ok">Run Forced Align</button>
      </div>
      <textarea id="knownText" placeholder="[Verse 1]&#10;Paste exact lyric lines here..."></textarea>
    </div>
    <div id="segList" class="seg-list"></div>
  </main>
</div>

<footer class="transport">
  <div class="tp-left">
    <div id="tpArt" class="tp-mini-art">GB</div>
    <div class="tp-meta">
      <div id="tpTitle" class="tp-title">No track loaded</div>
      <div id="tpArtist" class="tp-artist">Select a track</div>
    </div>
  </div>

  <div class="tp-center">
    <div class="tp-buttons">
      <button id="tpPrev" class="tp-icon" title="Previous Track (P)">&#9198;</button>
      <button id="tpPlay" class="tp-play" title="Play / Pause (Space)">&#9654;</button>
      <button id="tpNext" class="tp-icon" title="Next Track (N)">&#9197;</button>
      <button id="tpAutoNext" class="tp-icon on" title="Auto-advance Queue">&#8635;</button>
    </div>
    <div class="tp-scrub">
      <span id="tpCurTime" class="tp-time">0:00</span>
      <div id="scrubTrack" class="scrub-track" role="slider" aria-label="Playback position">
        <div id="scrubFill" class="scrub-fill"></div>
      </div>
      <span id="tpDurTime" class="tp-time">0:00</span>
    </div>
  </div>

  <div class="tp-right">
    <div class="src-pill">
      <button id="tpMix" class="active">Mix</button>
      <button id="tpVocals">Vocals</button>
    </div>
    <button id="tpMute" class="tp-icon" title="Mute (M)">&#128266;</button>
    <input id="tpVol" class="vol-range" type="range" min="0" max="1" step="0.02" value="1" aria-label="Volume">
  </div>
</footer>

<div id="metaModal" class="modal-bg" role="dialog" aria-modal="true">
  <div class="modal">
    <h3><span>&#9998; Edit Track Info</span><button id="closeMetaModal">&times;</button></h3>
    <div class="field-row" style="grid-template-columns:1fr 92px">
      <div class="field"><label>Track Title</label><input id="metaName" type="text" placeholder="Forty Dollars and a Six-String"></div>
      <div class="field"><label>Track #</label><input id="metaNum" type="number" min="1" step="1" placeholder="1"></div>
    </div>
    <div class="field-row">
      <div class="field"><label>Artist</label><input id="metaArtist" type="text" placeholder="Gravel N Bones"></div>
      <div class="field"><label>Album (type a new name to move)</label><input id="metaAlbum" type="text" list="albumSuggestions" placeholder="At The Crossroads"></div>
    </div>
    <datalist id="albumSuggestions"></datalist>
    <div class="modal-acts" style="justify-content:space-between">
      <button id="btnMetaDelete" style="border-color:#991B1B;color:#FCA5A5">&#128465; Delete Track</button>
      <div style="display:flex;gap:8px">
        <button id="btnMetaCancel">Cancel</button>
        <button id="btnMetaSave" class="primary">Save &amp; Update Exports</button>
      </div>
    </div>
  </div>
</div>

<div id="splitModal" class="modal-bg" role="dialog" aria-modal="true">
  <div class="modal">
    <h3><span>&#9986; Lossless Split Track</span><button id="closeSplitModal">&times;</button></h3>
    <div class="field">
      <label>Split Time (MM:SS or seconds — pre-filled from playhead)</label>
      <input id="splTime" type="text" placeholder="5:01">
    </div>
    <div class="field-row">
      <div class="field"><label>Part 1 Title (keeps 0:00 → split)</label><input id="splName1" type="text"></div>
      <div class="field"><label>Part 2 Title (new track from split → end)</label><input id="splName2" type="text"></div>
    </div>
    <div class="modal-note">Slices mix.wav (and vocals.wav) losslessly in &lt;0.2s and shifts existing word timestamps into two clean tracks—no Whisper re-run needed.</div>
    <div class="modal-acts">
      <button id="btnSplitCancel">Cancel</button>
      <button id="btnSplitGo" class="primary">&#9986; Split Now</button>
    </div>
  </div>
</div>

<div id="folderModal" class="modal-bg" role="dialog" aria-modal="true">
  <div class="modal">
    <h3><span>+ Sync Local Album Folder</span><button id="closeFolderModal">&times;</button></h3>
    <div class="field">
      <label>Local Audio Folder Path (.wav / .mp3 / .flac / .m4a / .ogg)</label>
      <input id="fldPath" type="text" placeholder="C:\\Music\\At The Crossroads">
    </div>
    <div class="field-row">
      <div class="field"><label>Artist</label><input id="fldArtist" type="text" placeholder="Gravel N Bones"></div>
      <div class="field"><label>Album</label><input id="fldAlbum" type="text" placeholder="At The Crossroads"></div>
    </div>
    <div class="field-row">
      <div class="field"><label>Language</label><input id="fldLang" type="text" value="en"></div>
      <div class="field" style="justify-content:flex-end">
        <label style="display:flex;align-items:center;gap:6px;text-transform:none;font-size:12px;color:var(--ink);cursor:pointer">
          <input id="fldSkipDemucs" type="checkbox"> Skip Demucs (faster, mix only)
        </label>
      </div>
    </div>
    <div id="fldGpuNote" class="modal-note">Checking 4080 GPU slot...</div>
    <div class="modal-acts">
      <button id="btnFolderMagic" class="primary">&#10024; Make Magic (CPU)</button>
      <button id="btnFolderFast" class="ok">&#9889; Make Magic FAST (GPU)</button>
    </div>
  </div>
</div>

<div id="captureModal" class="modal-bg" role="dialog" aria-modal="true">
  <div class="modal">
    <h3><span>&#127897; Listen to Album (Per-Process WASAPI)</span><button id="closeCaptureModal">&times;</button></h3>
    <div class="field">
      <label>Target Audio Process (isolates player — zero ShareX / Discord bleed)</label>
      <div style="display:flex;gap:6px">
        <select id="capProc" style="flex:1"></select>
        <button id="btnRefreshProcs">Refresh</button>
      </div>
    </div>
    <div class="field-row">
      <div class="field"><label>Artist</label><input id="capArtist" type="text" placeholder="Gravel N Bones"></div>
      <div class="field"><label>Album</label><input id="capAlbum" type="text" placeholder="At The Crossroads"></div>
    </div>
    <div class="field-row">
      <div class="field"><label>Silence Split (sec)</label><input id="capSilence" type="number" step="0.2" value="2.2"></div>
      <div class="field"><label>Language</label><input id="capLang" type="text" value="en"></div>
    </div>
    <label style="display:flex;align-items:center;gap:7px;font-size:12px;color:var(--ink);cursor:pointer">
      <input id="capLockAlbum" type="checkbox" checked>
      <strong>&#128274; Album Lock (auto-stop when album ends, repeats, or Spotify drifts to another album)</strong>
    </label>
    <div class="field">
      <label>Optional Tracklist (one title per line, in playback order)</label>
      <textarea id="capTrackNames" style="min-height:82px" placeholder="Forty Dollars and a Six-String&#10;Sell Your Soul&#10;Paid My Dues&#10;The Devil in Disguise"></textarea>
    </div>
    <div id="capGpuNote" class="modal-note">Hit Start Listening, then press Play on iPhone AirPlay (ShairportQt) or your player. Each song auto-splits on silence and queues straight into Whisper.</div>
    <div class="modal-acts">
      <button id="btnCaptureStartCpu" class="primary">&#127897; Listen + Magic (CPU)</button>
      <button id="btnCaptureStartGpu" class="ok">&#9889; Listen + FAST (GPU)</button>
    </div>
  </div>
</div>

<script>
let allTracks = [];
let currentId = null;
let currentState = null;
let audioKind = "mix";
let apiToken = sessionStorage.getItem("lyrics_studio_token") || "";
let audioBlobUrl = null;
let viewMode = (location.hash === "#editor") ? "editor" : "stage";
let autoNext = true;
let lastActiveIdx = -999;
let userScrollUntil = 0;
let isScrubbing = false;
let rafId = null;
let lastMagicVersion = -1;
let lastCaptureVersion = -1;
let lastGpuStatus = { gpu_free: false, gpu_blocker: "" };

const player = document.getElementById("player");
const statusEl = document.getElementById("status");
const karaokeEl = document.getElementById("karaoke");
const segListEl = document.getElementById("segList");
const btnAuth = document.getElementById("btnAuth");
const lyricsViewport = document.getElementById("lyricsViewport");
const lyricsFlow = document.getElementById("lyricsFlow");
const btnRecenter = document.getElementById("btnRecenter");
const scrubTrack = document.getElementById("scrubTrack");
const scrubFill = document.getElementById("scrubFill");
const tpPlay = document.getElementById("tpPlay");
const tpCurTime = document.getElementById("tpCurTime");
const tpDurTime = document.getElementById("tpDurTime");
const tpVol = document.getElementById("tpVol");
const tpMute = document.getElementById("tpMute");
const magicBanner = document.getElementById("magicBanner");
const magicPill = document.getElementById("magicPill");
const magicTrack = document.getElementById("magicTrack");
const magicBarWrap = document.getElementById("magicBarWrap");
const magicBarFill = document.getElementById("magicBarFill");
const magicStep = document.getElementById("magicStep");
const btnCancelMagic = document.getElementById("btnCancelMagic");
const btnStopCapture = document.getElementById("btnStopCapture");

const MOOD_PALETTES = [
  ["225,29,72",  "59,130,246"],
  ["217,70,239", "56,189,248"],
  ["245,158,11", "225,29,72"],
  ["16,185,129", "59,130,246"],
  ["239,68,68",  "139,92,246"],
  ["99,102,241", "236,72,153"]
];

function setStatus(msg){ statusEl.textContent = msg; }
function esc(s){ return String(s||"").replace(/[&<>"']/g, c => ({"&":"&amp;","<":"&lt;",">":"&gt;",'"':"&quot;","'":"&#39;"}[c])); }
function encId(id){ return id.split("/").map(encodeURIComponent).join("/"); }
function fmtTime(sec){
  if(!Number.isFinite(sec) || sec < 0) return "0:00";
  const m = Math.floor(sec / 60);
  const s = Math.floor(sec % 60);
  return m + ":" + String(s).padStart(2, "0");
}
function initials(name, artist){
  const src = (name || artist || "GB").trim().split(/\\s+/).filter(Boolean);
  if(src.length >= 2) return (src[0][0] + src[1][0]).toUpperCase();
  return (src[0] || "GB").slice(0, 2).toUpperCase();
}
function applyMood(seed){
  let h = 0;
  for(let i = 0; i < seed.length; i++){ h = ((h << 5) - h + seed.charCodeAt(i)) | 0; }
  const pal = MOOD_PALETTES[Math.abs(h) % MOOD_PALETTES.length];
  document.documentElement.style.setProperty("--mood-a", pal[0]);
  document.documentElement.style.setProperty("--mood-b", pal[1]);
}
function setMode(mode){
  viewMode = (mode === "editor") ? "editor" : "stage";
  document.body.classList.toggle("mode-stage", viewMode === "stage");
  document.body.classList.toggle("mode-editor", viewMode === "editor");
  document.getElementById("btnModeStage").classList.toggle("active", viewMode === "stage");
  document.getElementById("btnModeStage").setAttribute("aria-selected", String(viewMode === "stage"));
  document.getElementById("btnModeEditor").classList.toggle("active", viewMode === "editor");
  document.getElementById("btnModeEditor").setAttribute("aria-selected", String(viewMode === "editor"));
  if(viewMode === "stage" && lastActiveIdx >= 0){
    scrollStageTo(lastActiveIdx, true);
  }
}
document.getElementById("btnModeStage").onclick = () => setMode("stage");
document.getElementById("btnModeEditor").onclick = () => setMode("editor");
document.getElementById("btnSidebar").onclick = () => document.body.classList.toggle("sidebar-hidden");

function toggleFullscreen(){
  if(!document.fullscreenElement){
    document.body.classList.add("fullscreen-stage");
    setMode("stage");
    if(document.documentElement.requestFullscreen){
      document.documentElement.requestFullscreen().catch(() => {});
    }
  } else {
    document.body.classList.remove("fullscreen-stage");
    document.exitFullscreen().catch(() => {});
  }
}
document.getElementById("btnFullscreen").onclick = toggleFullscreen;
document.addEventListener("fullscreenchange", () => {
  if(!document.fullscreenElement) document.body.classList.remove("fullscreen-stage");
});

function authHeaders(extra){
  const h = Object.assign({}, extra || {});
  if(apiToken) h["Authorization"] = "Bearer " + apiToken;
  return h;
}
async function apiFetch(url, opts){
  const cfg = Object.assign({}, opts || {});
  cfg.headers = authHeaders(cfg.headers);
  const res = await fetch(url, cfg);
  if(res.status === 401 || res.status === 403){
    btnAuth.style.display = "inline-block";
    setStatus("Auth required: click Set Token");
  }
  return res;
}
btnAuth.onclick = () => {
  const val = window.prompt("Enter Studio Bearer Token:", apiToken);
  if(val !== null){
    apiToken = val.trim();
    sessionStorage.setItem("lyrics_studio_token", apiToken);
    loadTracks();
  }
};

async function initAuth(){
  try{
    const res = await fetch("/api/health");
    const h = await res.json();
    if(h.auth_required){
      btnAuth.style.display = "inline-block";
      if(!apiToken){
        const val = window.prompt("Enter Studio Bearer Token:");
        if(val){ apiToken = val.trim(); sessionStorage.setItem("lyrics_studio_token", apiToken); }
      }
    }
  }catch(_){}
}

function prettyLabel(s){ return String(s || "").replace(/_/g, " ").trim(); }

let draggedTrackId = null;

async function deleteTrackById(tid, label, skipConfirm){
  if(!tid) return;
  if(!skipConfirm && !window.confirm("Delete '" + (label || tid) + "' from disk?")) return;
  if(currentId === tid){
    // Release <audio> handle FIRST so Windows unlocks mix.wav before rmtree!
    player.pause();
    player.removeAttribute("src");
    try { player.load(); } catch(_){}
    if(audioBlobUrl){ URL.revokeObjectURL(audioBlobUrl); audioBlobUrl = null; }
    await new Promise(r => setTimeout(r, 90));
  }
  const res = await apiFetch(`/api/track/${encId(tid)}/delete`, {
    method: "POST",
    headers: {"Content-Type": "application/json"},
    body: "{}"
  });
  let out = {};
  try { out = await res.json(); } catch(_){}
  if(!res.ok){
    window.alert("Delete failed: " + (out.error || res.status));
    return;
  }
  if(currentId === tid){
    currentId = null;
    currentState = null;
    document.getElementById("stageTitle").textContent = "Select a track";
    document.getElementById("tpTitle").textContent = "No track loaded";
    lyricsFlow.innerHTML = `<div class="stage-empty">Track deleted. Pick another track from the queue.</div>`;
    segListEl.innerHTML = "";
  }
  await loadTracks();
  showStageToast("GTFO'd: " + (label || tid));
}

const gtfoBin = document.getElementById("gtfoBin");
if(gtfoBin){
  gtfoBin.ondragover = ev => { if(draggedTrackId){ ev.preventDefault(); gtfoBin.classList.add("hot"); } };
  gtfoBin.ondragleave = () => gtfoBin.classList.remove("hot");
  gtfoBin.ondrop = ev => {
    gtfoBin.classList.remove("hot");
    if(!draggedTrackId) return;
    ev.preventDefault();
    ev.stopPropagation();
    const tid = draggedTrackId;
    draggedTrackId = null;
    const row = allTracks.find(x => x.id === tid);
    deleteTrackById(tid, row ? row.name : tid, true);
  };
}

async function commitTrackReorder(orderedIds, targetAlbum){
  const body = { track_ids: orderedIds };
  if(targetAlbum !== undefined && targetAlbum !== null) body.album = targetAlbum;
  const res = await apiFetch("/api/tracks/reorder", {
    method: "POST",
    headers: {"Content-Type": "application/json"},
    body: JSON.stringify(body)
  });
  if(!res.ok){ setStatus("Reorder failed: " + res.status); return; }
  await loadTracks();
  if(currentId){
    const r = await apiFetch(`/api/track/${encId(currentId)}`);
    if(r.ok){ currentState = await r.json(); updateTrackMetaUI(); }
  }
  showStageToast("Track order saved");
}

let selectedArtistFilter = "";
let trackSearchQuery = "";
let expandedAlbumKeys = new Set();
let didAutoExpandFirst = false;
const artistFilterEl = document.getElementById("artistFilter");
const trackSearchEl = document.getElementById("trackSearch");
if(artistFilterEl){
  artistFilterEl.onchange = () => { selectedArtistFilter = artistFilterEl.value; renderTrackList(); };
}
if(trackSearchEl){
  trackSearchEl.oninput = () => { trackSearchQuery = trackSearchEl.value.trim().toLowerCase(); renderTrackList(); };
}

function albumGroupKeyOf(t){
  return (prettyLabel(t.album) || prettyLabel(t.artist) || "Singles & Drafts").toLowerCase();
}

async function downloadAlbumZip(albumLabel, artistLabel){
  const qs = new URLSearchParams({ album: albumLabel || "" });
  if(artistLabel) qs.set("artist", artistLabel);
  const res = await apiFetch("/api/album/export?" + qs.toString());
  if(!res.ok){
    let msg = String(res.status);
    try { const j = await res.json(); if(j.error) msg = j.error; } catch(_){}
    window.alert("Album export failed: " + msg);
    return;
  }
  const blob = await res.blob();
  const url = URL.createObjectURL(blob);
  const a = document.createElement("a");
  a.href = url;
  a.download = (albumLabel || "album").replace(/[^\\w\\-]+/g, "_") + "-lyrics.zip";
  document.body.appendChild(a);
  a.click();
  a.remove();
  setTimeout(() => URL.revokeObjectURL(url), 1000);
  showStageToast("Exported " + albumLabel + " ZIP");
}

function renderTrackList(){
  const list = document.getElementById("trackList");
  list.innerHTML = "";

  // Populate Artist filter dropdown cleanly
  if(artistFilterEl){
    const artistMap = new Map();
    for(const t of allTracks){
      const a = prettyLabel(t.artist) || "Unknown Artist";
      const k = a.toLowerCase();
      if(!artistMap.has(k)) artistMap.set(k, { label: a, count: 0 });
      artistMap.get(k).count++;
    }
    const prev = selectedArtistFilter;
    artistFilterEl.innerHTML = `<option value="">All Artists (${artistMap.size})</option>`;
    for(const [k, info] of artistMap.entries()){
      const opt = document.createElement("option");
      opt.value = k;
      opt.textContent = info.label + " (" + info.count + ")";
      artistFilterEl.appendChild(opt);
    }
    artistFilterEl.value = artistMap.has(prev) ? prev : "";
    selectedArtistFilter = artistFilterEl.value;
  }

  const filtered = allTracks.filter(t => {
    if(selectedArtistFilter){
      const ak = (prettyLabel(t.artist) || "Unknown Artist").toLowerCase();
      if(ak !== selectedArtistFilter) return false;
    }
    if(trackSearchQuery){
      const hay = (prettyLabel(t.name) + " " + prettyLabel(t.artist) + " " + prettyLabel(t.album)).toLowerCase();
      if(!hay.includes(trackSearchQuery)) return false;
    }
    return true;
  });

  document.getElementById("trackCount").textContent = filtered.length + "/" + allTracks.length;
  const groups = new Map();
  for(const t of filtered){
    const rawKey = prettyLabel(t.album) || prettyLabel(t.artist) || "Singles & Drafts";
    const normKey = rawKey.toLowerCase();
    if(!groups.has(normKey)) groups.set(normKey, { key: normKey, label: rawKey, rawAlbum: t.album || "", artistLabel: prettyLabel(t.artist) || "", items: [] });
    groups.get(normKey).items.push(t);
  }
  // Auto-expand first album only once on initial load (never re-expand after manual collapse)
  if(!didAutoExpandFirst && groups.size > 0){
    const curRow = allTracks.find(x => x.id === currentId);
    expandedAlbumKeys.add(curRow ? albumGroupKeyOf(curRow) : groups.keys().next().value);
    didAutoExpandFirst = true;
  }

  const dl = document.getElementById("albumSuggestions");
  if(dl){
    dl.innerHTML = "";
    const seenAlb = new Set();
    for(const t of allTracks){
      const al = prettyLabel(t.album);
      if(al && !seenAlb.has(al.toLowerCase())){
        seenAlb.add(al.toLowerCase());
        const opt = document.createElement("option");
        opt.value = al;
        dl.appendChild(opt);
      }
    }
  }
  for(const grp of groups.values()){
    const items = grp.items.slice().sort((a, b) => {
      const na = (a.track_number != null) ? a.track_number : 9999;
      const nb = (b.track_number != null) ? b.track_number : 9999;
      if(na !== nb) return na - nb;
      return String(a.id).localeCompare(String(b.id));
    });
    const isExpanded = Boolean(trackSearchQuery) || groups.size === 1 || expandedAlbumKeys.has(grp.key);
    const isComplete = items.length > 0 && items.every(t => t.has_words && t.segments_total > 0 && t.segments_locked >= t.segments_total);
    const g = document.createElement("div");
    g.className = "album-group" + (isExpanded ? "" : " collapsed");
    g.ondragover = ev => { if(draggedTrackId){ ev.preventDefault(); g.classList.add("drag-over-album"); } };
    g.ondragleave = () => g.classList.remove("drag-over-album");
    g.ondrop = ev => {
      g.classList.remove("drag-over-album");
      if(!draggedTrackId) return;
      ev.preventDefault();
      const ids = items.map(x => x.id).filter(id => id !== draggedTrackId);
      ids.push(draggedTrackId);
      draggedTrackId = null;
      expandedAlbumKeys.add(grp.key);
      commitTrackReorder(ids, grp.label === "Singles & Drafts" ? "" : grp.label);
    };
    const h = document.createElement("div");
    h.className = "album-title";
    h.title = "Click to expand/collapse album project";
    h.onclick = () => {
      if(expandedAlbumKeys.has(grp.key)) expandedAlbumKeys.delete(grp.key);
      else expandedAlbumKeys.add(grp.key);
      renderTrackList();
    };
    const left = document.createElement("span");
    left.className = "album-title-left";
    const caret = document.createElement("span");
    caret.textContent = isExpanded ? "▾" : "▸";
    const titleSpan = document.createElement("span");
    titleSpan.className = "album-title-name";
    titleSpan.textContent = grp.label + " (" + items.length + ")";
    left.appendChild(caret);
    left.appendChild(titleSpan);
    if(isComplete){
      const doneBadge = document.createElement("span");
      doneBadge.className = "album-done-dot";
      doneBadge.textContent = "✓";
      doneBadge.title = "All tracks word-synced & locked";
      left.appendChild(doneBadge);
    }
    h.appendChild(left);
    const playableIds = items.filter(t => t.has_mix || t.has_vocals).map(t => t.id);
    const acts = document.createElement("span");
    acts.className = "album-acts";
    if(playableIds.length){
      const bCpu = document.createElement("button");
      bCpu.textContent = "✨";
      bCpu.title = "Make Magic (CPU): word-sync all tracks in " + grp.label;
      bCpu.onclick = ev => { ev.stopPropagation(); triggerAlbumMagic(grp.label, playableIds, false); };
      const bGpu = document.createElement("button");
      bGpu.className = "fast-btn";
      bGpu.textContent = "⚡";
      bGpu.title = "Make Magic FAST (4080 GPU): word-sync all tracks in " + grp.label;
      bGpu.onclick = ev => { ev.stopPropagation(); triggerAlbumMagic(grp.label, playableIds, true); };
      acts.appendChild(bCpu);
      acts.appendChild(bGpu);
    }
    const bZip = document.createElement("button");
    bZip.textContent = "⬇";
    bZip.title = "Export Album ZIP (.elrc / .lrc / .ttml / .srt / .txt)";
    bZip.onclick = ev => {
      ev.stopPropagation();
      const artistParam = selectedArtistFilter ? grp.artistLabel : "";
      downloadAlbumZip(grp.rawAlbum || grp.label, artistParam);
    };
    acts.appendChild(bZip);
    h.appendChild(acts);
    g.appendChild(h);

    const tracksWrap = document.createElement("div");
    tracksWrap.className = "album-tracks";
    items.forEach((t, idx) => {
      const div = document.createElement("div");
      div.className = "track" + (t.id === currentId ? " active" : "");
      div.draggable = true;
      div.title = "Click to play · Drag to reorder or move between albums";
      const dur = t.song_seconds ? " &middot; " + fmtTime(Number(t.song_seconds)) : "";
      const ws = t.has_words ? `<span class="badge-ws">WORD</span>` : "";
      const numDisp = (t.track_number != null) ? t.track_number : (idx + 1);
      div.innerHTML = `
        <div class="track-idx">
          <span class="track-num">${numDisp}</span>
          <span class="eq-bars"><span></span><span></span><span></span></span>
        </div>
        <div class="track-info">
          <div class="t-title">${esc(prettyLabel(t.name))}${ws}</div>
          <div class="t-meta">${esc(prettyLabel(t.artist) || "Local Track")} &middot; ${t.segments_locked}/${t.segments_total} locked${dur}</div>
        </div>
        <button class="track-del-btn" type="button" title="Delete track">&times;</button>`;
      div.querySelector(".track-del-btn").onclick = ev => {
        ev.stopPropagation();
        deleteTrackById(t.id, prettyLabel(t.name), false);
      };
      div.onclick = () => selectTrack(t.id, true);
      div.ondragstart = ev => {
        draggedTrackId = t.id;
        div.classList.add("dragging");
        try { ev.dataTransfer.effectAllowed = "move"; ev.dataTransfer.setData("text/plain", t.id); } catch(_){}
      };
      div.ondragend = () => {
        div.classList.remove("dragging");
        document.querySelectorAll(".track.drag-over,.album-group.drag-over-album").forEach(el => {
          el.classList.remove("drag-over");
          el.classList.remove("drag-over-album");
        });
        draggedTrackId = null;
      };
      div.ondragover = ev => {
        if(!draggedTrackId || draggedTrackId === t.id) return;
        ev.preventDefault();
        ev.stopPropagation();
        div.classList.add("drag-over");
      };
      div.ondragleave = () => div.classList.remove("drag-over");
      div.ondrop = ev => {
        div.classList.remove("drag-over");
        if(!draggedTrackId || draggedTrackId === t.id) return;
        ev.preventDefault();
        ev.stopPropagation();
        const ids = items.map(x => x.id).filter(id => id !== draggedTrackId);
        const targetPos = ids.indexOf(t.id);
        if(targetPos >= 0) ids.splice(targetPos, 0, draggedTrackId);
        else ids.push(draggedTrackId);
        draggedTrackId = null;
        commitTrackReorder(ids, grp.label === "Singles & Drafts" ? "" : grp.label);
      };
      tracksWrap.appendChild(div);
    });
    g.appendChild(tracksWrap);
    list.appendChild(g);
  }
}

async function loadTracks(){
  const res = await apiFetch("/api/tracks");
  if(!res.ok) return;
  const data = await res.json();
  allTracks = data.tracks || [];
  renderTrackList();
  if(!currentId && allTracks.length > 0){
    const preferred = allTracks.find(t => t.has_mix && t.has_words) || allTracks.find(t => t.has_mix) || allTracks[0];
    selectTrack(preferred.id, false);
  }
}

async function downloadExport(fmt, ext){
  if(!currentId) return;
  const res = await apiFetch(`/api/track/${encId(currentId)}/export?fmt=${encodeURIComponent(fmt)}`);
  if(!res.ok){ setStatus("Export failed: " + res.status); return; }
  const blob = await res.blob();
  const url = URL.createObjectURL(blob);
  const a = document.createElement("a");
  a.href = url;
  a.download = ((currentState && currentState.name) || "lyrics").replace(/[^\\w\\-]+/g,"_") + "." + ext;
  document.body.appendChild(a);
  a.click();
  a.remove();
  setTimeout(() => URL.revokeObjectURL(url), 1000);
}
document.getElementById("dlLrc").onclick = () => downloadExport("lrc", "lrc");
document.getElementById("dlElrc").onclick = () => downloadExport("elrc", "elrc");
document.getElementById("dlTtml").onclick = () => downloadExport("ttml", "ttml");
document.getElementById("dlSrt").onclick = () => downloadExport("srt", "srt");
document.getElementById("dlDiffs").onclick = () => downloadExport("diffs", "jsonl");

function updateTrackMetaUI(){
  const title = (currentState && currentState.name) || currentId || "Select a track";
  const artist = (currentState && currentState.artist) || "";
  const album = (currentState && currentState.album) || "";
  const fullSub = [artist, album].filter(Boolean).join(" · ") || "GodBrain Local Synced Lyrics";
  const mono = initials(title, artist);
  document.getElementById("curTitle").textContent = (artist ? artist + " - " : "") + title;
  document.getElementById("stageTitle").textContent = title;
  document.getElementById("stageSubtitle").textContent = fullSub;
  document.getElementById("stageCover").textContent = mono;
  document.getElementById("tpArt").textContent = mono;
  document.getElementById("tpTitle").textContent = title;
  document.getElementById("tpArtist").textContent = fullSub;
  const segs = (currentState && currentState.segments) || [];
  const hasWordSync = segs.some(s => s.words && s.words.length);
  document.getElementById("stageSyncText").textContent = hasWordSync ? "WORD-SYNC LIVE" : "LINE-SYNC LIVE";
  applyMood((artist || "") + "|" + (album || "") + "|" + title);
}

function renderStageLyrics(){
  lyricsFlow.innerHTML = "";
  lastActiveIdx = -999;
  const segs = (currentState && currentState.segments) || [];
  if(!segs.length){
    lyricsFlow.innerHTML = `<div class="stage-empty">No synced lyrics segments for this track yet.</div>`;
    return;
  }
  const waitEl = document.createElement("div");
  waitEl.id = "stageWait";
  waitEl.className = "stage-wait";
  waitEl.innerHTML = `<span class="wd"></span><span class="wd"></span><span class="wd"></span><span class="wt">Instrumental</span>`;
  lyricsFlow.appendChild(waitEl);

  segs.forEach((s, idx) => {
    const line = document.createElement("div");
    line.className = "stage-line upcoming";
    line.dataset.idx = String(idx);
    if(s.words && s.words.length){
      line.dataset.mode = "word";
      s.words.forEach((w, wi) => {
        const sp = document.createElement("span");
        sp.className = "sw";
        sp.dataset.wi = String(wi);
        sp.textContent = w.w;
        sp.onclick = ev => {
          ev.stopPropagation();
          seekAndPlay(Number(w.t0));
        };
        line.appendChild(sp);
      });
    } else {
      line.dataset.mode = "line";
      const toks = String(s.text || "").trim().split(/\\s+/).filter(Boolean);
      const totalChars = Math.max(1, toks.reduce((acc, w) => acc + w.length + 1, 0));
      const span = Math.max(0.15, (Number(s.t1) - Number(s.t0)));
      let acc = 0;
      toks.forEach((tok, wi) => {
        const w0 = Number(s.t0) + (acc / totalChars) * span;
        acc += tok.length + 1;
        const w1 = Number(s.t0) + (acc / totalChars) * span;
        const sp = document.createElement("span");
        sp.className = "sw";
        sp.dataset.wi = String(wi);
        sp.dataset.t0 = w0.toFixed(3);
        sp.dataset.t1 = w1.toFixed(3);
        sp.textContent = tok;
        line.appendChild(sp);
      });
    }
    line.onclick = () => seekAndPlay(Number(s.t0));
    line.ondblclick = ev => { ev.stopPropagation(); openInlineStageEdit(idx); };
    const ebtn = document.createElement("button");
    ebtn.className = "line-edit-btn";
    ebtn.type = "button";
    ebtn.title = "Edit this lyric line inline (double-click line)";
    ebtn.innerHTML = "&#9998;";
    ebtn.onclick = ev => { ev.stopPropagation(); openInlineStageEdit(idx); };
    line.appendChild(ebtn);
    lyricsFlow.appendChild(line);
  });
}

let stageToastTimer = null;
function showStageToast(msg){
  const el = document.getElementById("stageToast");
  if(!el) return;
  el.textContent = msg;
  el.classList.add("show");
  if(stageToastTimer) clearTimeout(stageToastTimer);
  stageToastTimer = setTimeout(() => el.classList.remove("show"), 2400);
}

function openInlineStageEdit(idx){
  if(!currentState || !currentState.segments || idx < 0 || idx >= currentState.segments.length) return;
  const line = lyricsFlow.querySelector(`.stage-line[data-idx="${idx}"]`);
  if(!line) return;
  const seg = currentState.segments[idx];
  const wasPlaying = !player.paused && !player.ended;
  if(wasPlaying) player.pause();
  userScrollUntil = Date.now() + 60000;

  const box = document.createElement("div");
  box.className = "stage-edit-box";
  box.onclick = ev => ev.stopPropagation();
  const inp = document.createElement("input");
  inp.type = "text";
  inp.value = String(seg.text || "");
  const ts = document.createElement("span");
  ts.className = "stage-edit-ts";
  ts.textContent = fmtTime(Number(seg.t0)) + " - " + fmtTime(Number(seg.t1));
  const bSave = document.createElement("button");
  bSave.className = "primary";
  bSave.type = "button";
  bSave.textContent = "Save";
  const bDel = document.createElement("button");
  bDel.type = "button";
  bDel.textContent = "Delete";
  const bCancel = document.createElement("button");
  bCancel.type = "button";
  bCancel.textContent = "Cancel";

  const restore = () => {
    userScrollUntil = 0;
    renderStageLyrics();
    updateSyncFrame();
    if(wasPlaying) playAudio();
  };

  const commit = async (removeLine) => {
    if(removeLine){
      currentState.segments.splice(idx, 1);
    } else {
      const nextText = inp.value.trim();
      if(!nextText){ restore(); return; }
      if(seg.asr_text === undefined) seg.asr_text = seg.text;
      if(seg.text !== nextText) delete seg.words;
      seg.text = nextText;
      seg.edited = true;
      seg.locked = true;
    }
    const res = await apiFetch(`/api/track/${encId(currentId)}/save`, {
      method: "POST",
      headers: {"Content-Type": "application/json"},
      body: JSON.stringify({ segments: currentState.segments })
    });
    const out = await res.json();
    if(!res.ok){
      window.alert("Save failed: " + (out.error || res.status));
      restore();
      return;
    }
    currentState = out.state;
    userScrollUntil = 0;
    renderSegments();
    renderStageLyrics();
    updateSyncFrame();
    showStageToast(removeLine ? "Line deleted & exports rebuilt" : "Line saved, locked & exports rebuilt");
    if(wasPlaying){
      player.currentTime = Math.max(0, Number(seg.t0) - 0.15);
      playAudio();
    }
  };

  bSave.onclick = () => commit(false);
  bDel.onclick = () => commit(true);
  bCancel.onclick = restore;
  inp.onkeydown = ev => {
    ev.stopPropagation();
    if(ev.key === "Enter"){ ev.preventDefault(); commit(false); }
    else if(ev.key === "Escape"){ ev.preventDefault(); restore(); }
  };

  box.appendChild(inp);
  box.appendChild(ts);
  box.appendChild(bSave);
  box.appendChild(bDel);
  box.appendChild(bCancel);
  line.replaceWith(box);
  inp.focus();
  inp.select();
}

function seekAndPlay(sec){
  if(!currentId) return;
  userScrollUntil = 0;
  btnRecenter.classList.remove("show");
  player.currentTime = Math.max(0, sec || 0);
  playAudio();
}

function playAudio(){
  player.play().catch(() => {});
}

function scrollStageTo(idx, force){
  if(viewMode !== "stage") return;
  if(!force && Date.now() < userScrollUntil){
    btnRecenter.classList.add("show");
    return;
  }
  const target = lyricsFlow.querySelector(`.stage-line[data-idx="${idx}"]`);
  if(!target) return;
  const top = target.offsetTop - (lyricsViewport.clientHeight * 0.38) + (target.clientHeight / 2);
  lyricsViewport.scrollTo({ top: Math.max(0, top), behavior: force ? "smooth" : "smooth" });
  btnRecenter.classList.remove("show");
}

lyricsViewport.addEventListener("wheel", () => {
  userScrollUntil = Date.now() + 4500;
  if(lastActiveIdx >= 0) btnRecenter.classList.add("show");
}, { passive: true });
lyricsViewport.addEventListener("touchstart", () => {
  userScrollUntil = Date.now() + 4500;
}, { passive: true });
btnRecenter.onclick = () => {
  userScrollUntil = 0;
  btnRecenter.classList.remove("show");
  if(lastActiveIdx >= 0) scrollStageTo(lastActiveIdx, true);
};

async function selectTrack(id, autoplay){
  if(autoSaveTimer){ clearTimeout(autoSaveTimer); autoSaveTimer = null; await persistSegmentsNow(); }
  undoStack = [];
  if(btnUndo) btnUndo.disabled = true;
  setSavePill("saved", "✓ Saved");
  currentId = id;
  const selRow = allTracks.find(x => x.id === id);
  if(selRow){ expandedAlbumKeys.add(albumGroupKeyOf(selRow)); didAutoExpandFirst = true; }
  const res = await apiFetch(`/api/track/${encId(id)}`);
  if(!res.ok) return;
  currentState = await res.json();
  updateTrackMetaUI();
  renderStageLyrics();
  renderSegments();
  renderTrackList();
  await setAudioSource(audioKind, !!autoplay);
  setStatus(`Loaded ${currentState.segments.length} segments`);
  lyricsViewport.scrollTo({ top: 0, behavior: "auto" });
}

function syncSourceButtons(){
  document.getElementById("tpMix").classList.toggle("active", audioKind === "mix");
  document.getElementById("tpVocals").classList.toggle("active", audioKind === "vocals");
  document.getElementById("btnSrcMix").classList.toggle("pill-on", audioKind === "mix");
  document.getElementById("btnSrcVocals").classList.toggle("pill-on", audioKind === "vocals");
}

async function setAudioSource(kind, autoplay){
  const wasPlaying = !player.paused && !player.ended;
  const shouldPlay = (autoplay === undefined) ? wasPlaying : autoplay;
  const prevTime = (autoplay === undefined) ? (player.currentTime || 0) : 0;
  audioKind = kind;
  syncSourceButtons();
  if(!currentId) return;
  const url = `/api/track/${encId(currentId)}/audio?kind=${encodeURIComponent(kind)}`;
  if(apiToken){
    if(audioBlobUrl){ URL.revokeObjectURL(audioBlobUrl); audioBlobUrl = null; }
    const res = await apiFetch(url);
    if(!res.ok){ setStatus("Audio not found (" + kind + ")"); return; }
    const blob = await res.blob();
    audioBlobUrl = URL.createObjectURL(blob);
    player.src = audioBlobUrl;
  } else {
    player.src = url;
  }
  player.onloadedmetadata = () => {
    tpDurTime.textContent = fmtTime(player.duration);
    if(prevTime > 0 && prevTime < player.duration) player.currentTime = prevTime;
    if(shouldPlay) playAudio();
  };
}

function stepTrack(delta){
  if(!allTracks.length) return;
  const cur = allTracks.find(t => t.id === currentId);
  let pool = allTracks;
  if(cur){
    const wantKey = albumGroupKeyOf(cur);
    const sameAlbum = allTracks.filter(t => albumGroupKeyOf(t) === wantKey).sort((a, b) => {
      const na = (a.track_number != null) ? a.track_number : 9999;
      const nb = (b.track_number != null) ? b.track_number : 9999;
      return (na !== nb) ? (na - nb) : String(a.id).localeCompare(String(b.id));
    });
    if(sameAlbum.length) pool = sameAlbum;
  }
  const idx = pool.findIndex(t => t.id === currentId);
  const next = (idx < 0 ? 0 : (idx + delta + pool.length) % pool.length);
  selectTrack(pool[next].id, true);
}
document.getElementById("tpPrev").onclick = () => stepTrack(-1);
document.getElementById("tpNext").onclick = () => stepTrack(1);
document.getElementById("tpAutoNext").onclick = () => {
  autoNext = !autoNext;
  document.getElementById("tpAutoNext").classList.toggle("on", autoNext);
};
tpPlay.onclick = () => {
  if(!currentId) return;
  if(player.paused) playAudio();
  else player.pause();
};
player.addEventListener("play", () => {
  document.body.classList.add("is-playing");
  tpPlay.innerHTML = "&#10074;&#10074;";
  startFrameLoop();
});
player.addEventListener("pause", () => {
  document.body.classList.remove("is-playing");
  tpPlay.innerHTML = "&#9654;";
});
player.addEventListener("ended", () => {
  document.body.classList.remove("is-playing");
  tpPlay.innerHTML = "&#9654;";
  if(autoNext && allTracks.length > 1) stepTrack(1);
});

tpVol.oninput = () => {
  player.volume = Number(tpVol.value);
  player.muted = (player.volume === 0);
  tpMute.innerHTML = player.muted ? "&#128263;" : "&#128266;";
};
tpMute.onclick = () => {
  player.muted = !player.muted;
  tpMute.innerHTML = player.muted ? "&#128263;" : "&#128266;";
};

function scrubToClientX(clientX){
  const rect = scrubTrack.getBoundingClientRect();
  const ratio = Math.max(0, Math.min(1, (clientX - rect.left) / Math.max(1, rect.width)));
  scrubFill.style.width = (ratio * 100).toFixed(2) + "%";
  if(Number.isFinite(player.duration) && player.duration > 0){
    player.currentTime = ratio * player.duration;
    tpCurTime.textContent = fmtTime(player.currentTime);
    updateSyncFrame();
  }
}
scrubTrack.addEventListener("mousedown", e => {
  isScrubbing = true;
  scrubTrack.classList.add("dragging");
  scrubToClientX(e.clientX);
});
window.addEventListener("mousemove", e => { if(isScrubbing) scrubToClientX(e.clientX); });
window.addEventListener("mouseup", () => {
  if(isScrubbing){ isScrubbing = false; scrubTrack.classList.remove("dragging"); }
});

function remapWordsToSpan(seg){
  const t0 = Number(seg.t0) || 0;
  const t1 = Math.max(t0 + 0.05, Number(seg.t1) || (t0 + 0.5));
  const toks = String(seg.text || "").trim().split(/\\s+/).filter(Boolean);
  if(!toks.length){ delete seg.words; return; }
  const totalChars = Math.max(1, toks.reduce((acc, w) => acc + w.length + 1, 0));
  const span = t1 - t0;
  let acc = 0;
  seg.words = toks.map(tok => {
    const w0 = t0 + (acc / totalChars) * span;
    acc += tok.length + 1;
    const w1 = t0 + (acc / totalChars) * span;
    return { t0: Number(w0.toFixed(3)), t1: Number(w1.toFixed(3)), w: tok };
  });
}

let autoSaveTimer = null;
let autoSaveInFlight = false;
let autoSavePending = false;
let undoStack = [];
const savePill = document.getElementById("savePill");
const btnUndo = document.getElementById("btnUndo");

function setSavePill(state, label){
  if(!savePill) return;
  savePill.className = "save-pill" + (state === "saving" ? " saving" : (state === "err" ? " err" : ""));
  savePill.textContent = label;
}
function pushUndoSnapshot(){
  if(!currentState || !currentState.segments) return;
  undoStack.push(JSON.parse(JSON.stringify(currentState.segments)));
  if(undoStack.length > 25) undoStack.shift();
  if(btnUndo) btnUndo.disabled = (undoStack.length === 0);
}
async function persistSegmentsNow(){
  if(!currentId || !currentState) return;
  if(autoSaveInFlight){ autoSavePending = true; return; }
  autoSaveInFlight = true;
  autoSavePending = false;
  const saveId = currentId;
  setSavePill("saving", "● Saving...");
  try{
    const res = await apiFetch(`/api/track/${encId(saveId)}/save`, {
      method: "POST",
      headers: {"Content-Type": "application/json"},
      body: JSON.stringify({segments: currentState.segments})
    });
    const out = await res.json();
    if(!res.ok){
      setSavePill("err", "Save failed");
      setStatus("Save failed: " + (out.error||res.status));
    } else {
      if(currentId === saveId){
        currentState = out.state;
        renderStageLyrics();
        updateSyncFrame();
      }
      setSavePill("saved", "✓ Saved");
      setStatus("Auto-saved & rebuilt .lrc / .elrc / .ttml / .srt");
    }
  }catch(e){
    setSavePill("err", "Save error");
  }finally{
    autoSaveInFlight = false;
    if(autoSavePending) persistSegmentsNow();
  }
}
function scheduleAutoSave(){
  setSavePill("saving", "● Saving...");
  if(autoSaveTimer) clearTimeout(autoSaveTimer);
  autoSaveTimer = setTimeout(() => { autoSaveTimer = null; persistSegmentsNow(); }, 500);
}
if(btnUndo){
  btnUndo.onclick = () => {
    if(!undoStack.length || !currentState) return;
    currentState.segments = undoStack.pop();
    btnUndo.disabled = (undoStack.length === 0);
    renderSegments();
    renderStageLyrics();
    updateSyncFrame();
    scheduleAutoSave();
    showStageToast("Reverted last edit");
  };
}

function renderSegments(){
  segListEl.innerHTML = "";
  const segs = (currentState && currentState.segments) || [];
  segs.forEach((s, idx) => {
    const row = document.createElement("div");
    row.className = "seg" + (s.locked ? " locked" : "");
    row.dataset.idx = idx;
    row.innerHTML = `
      <div class="times">
        <button class="nudge" type="button" data-nudge="-0.2" title="Shift line -0.2s">-0.2</button>
        <input type="number" step="0.05" value="${Number(s.t0).toFixed(2)}" data-f="t0">
        <span>&ndash;</span>
        <input type="number" step="0.05" value="${Number(s.t1).toFixed(2)}" data-f="t1">
        <button class="nudge" type="button" data-nudge="0.2" title="Shift line +0.2s">+0.2</button>
      </div>
      <input class="txt" type="text" value="${esc(s.text)}">
      <div class="ops">
        <button data-op="play" title="Play from line start">&#9654;</button>
        <button data-op="add" title="Insert a new lyric line below this one">+</button>
        <button data-op="lock">${s.locked ? "Locked" : "Draft"}</button>
        <button data-op="del" title="Delete line">&times;</button>
      </div>`;
    const t0Inp = row.querySelector('[data-f="t0"]');
    const t1Inp = row.querySelector('[data-f="t1"]');
    const getSeg = () => (currentState && currentState.segments && currentState.segments[idx]) || null;
    const applyShift = (delta) => {
      const seg = getSeg();
      if(!seg) return;
      pushUndoSnapshot();
      const span = Math.max(0.1, Number(seg.t1) - Number(seg.t0));
      seg.t0 = Number(Math.max(0, Number(seg.t0) + delta).toFixed(2));
      seg.t1 = Number((seg.t0 + span).toFixed(2));
      t0Inp.value = seg.t0.toFixed(2);
      t1Inp.value = seg.t1.toFixed(2);
      remapWordsToSpan(seg);
      renderStageLyrics();
      updateSyncFrame();
      scheduleAutoSave();
    };
    row.querySelectorAll('button.nudge').forEach(btn => {
      btn.onclick = () => applyShift(parseFloat(btn.dataset.nudge) || 0);
    });
    t0Inp.onchange = e => {
      const seg = getSeg();
      if(!seg) return;
      pushUndoSnapshot();
      const prevDur = Math.max(0.5, Number(seg.t1) - Number(seg.t0));
      seg.t0 = Math.max(0, parseFloat(e.target.value) || 0);
      if(Number(seg.t1) <= seg.t0 + 0.05){
        seg.t1 = Number((seg.t0 + prevDur).toFixed(2));
        t1Inp.value = seg.t1.toFixed(2);
      }
      remapWordsToSpan(seg);
      renderStageLyrics();
      updateSyncFrame();
      scheduleAutoSave();
    };
    t1Inp.onchange = e => {
      const seg = getSeg();
      if(!seg) return;
      pushUndoSnapshot();
      seg.t1 = Math.max(Number(seg.t0) + 0.05, parseFloat(e.target.value) || (Number(seg.t0) + 0.5));
      t1Inp.value = seg.t1.toFixed(2);
      remapWordsToSpan(seg);
      renderStageLyrics();
      updateSyncFrame();
      scheduleAutoSave();
    };
    row.querySelector('.txt').onchange = e => {
      const seg = getSeg();
      if(!seg) return;
      pushUndoSnapshot();
      if(seg.asr_text === undefined) seg.asr_text = seg.text;
      if(seg.text !== e.target.value) delete seg.words;
      seg.text = e.target.value;
      seg.edited = true;
      seg.locked = true;
      renderSegments();
      renderStageLyrics();
      scheduleAutoSave();
    };
    row.querySelector('[data-op="play"]').onclick = () => { const seg = getSeg(); if(seg) seekAndPlay(Number(seg.t0)); };
    row.querySelector('[data-op="add"]').onclick = () => {
      const seg = getSeg();
      if(!seg) return;
      pushUndoSnapshot();
      const nextSeg = currentState.segments[idx + 1] || null;
      const newT0 = Number(Number(seg.t1).toFixed(2));
      const gapEnd = (nextSeg && Number(nextSeg.t0) > newT0 + 0.15) ? Number(nextSeg.t0) : (newT0 + 2.0);
      const newSeg = { t0: newT0, t1: Number(gapEnd.toFixed(2)), text: "", locked: true, agree: 1.0, edited: true };
      currentState.segments.splice(idx + 1, 0, newSeg);
      renderSegments();
      const inserted = segListEl.children[idx + 1];
      if(inserted){
        const inp = inserted.querySelector('.txt');
        if(inp){ inp.placeholder = "Type missing lyric line, then press Enter..."; inp.focus(); }
      }
    };
    row.querySelector('[data-op="lock"]').onclick = () => { const seg = getSeg(); if(!seg) return; pushUndoSnapshot(); seg.locked = !seg.locked; renderSegments(); scheduleAutoSave(); };
    row.querySelector('[data-op="del"]').onclick = () => { if(!getSeg()) return; pushUndoSnapshot(); currentState.segments.splice(idx, 1); renderSegments(); renderStageLyrics(); scheduleAutoSave(); };
    segListEl.appendChild(row);
  });
}

function updateSyncFrame(){
  const t = player.currentTime || 0;
  const dur = Number.isFinite(player.duration) ? player.duration : 0;
  if(!isScrubbing){
    tpCurTime.textContent = fmtTime(t);
    if(dur > 0){
      tpDurTime.textContent = fmtTime(dur);
      scrubFill.style.width = Math.min(100, (t / dur) * 100).toFixed(2) + "%";
    }
  }
  if(!currentState) return;
  const segs = currentState.segments || [];
  let activeIdx = -1;
  let nextIdx = -1;
  for(let i = 0; i < segs.length; i++){
    const s = segs[i];
    if(t >= s.t0 && t <= s.t1 + 0.06){ activeIdx = i; break; }
    if(nextIdx < 0 && s.t0 > t){ nextIdx = i; }
  }

  // Update Stage Mode lines & 60fps word highlight (exact for word-sync, clean per-word sweep for wrapped line-sync)
  const waitEl = document.getElementById("stageWait");
  const lines = lyricsFlow.querySelectorAll(".stage-line");
  lines.forEach(line => {
    const i = Number(line.dataset.idx);
    const isAct = (i === activeIdx);
    const isPast = (activeIdx >= 0 ? i < activeIdx : (nextIdx >= 0 ? i < nextIdx : segs[i] && t > segs[i].t1));
    const isNext = (activeIdx >= 0 ? i === activeIdx + 1 : i === nextIdx);
    line.classList.toggle("active", isAct);
    line.classList.toggle("past", !isAct && isPast);
    line.classList.toggle("upcoming", !isAct && !isPast);
    line.classList.toggle("next-up", !isAct && isNext);
    if(isAct){
      const seg = segs[i];
      const spans = line.querySelectorAll("span.sw");
      if(seg && seg.words && seg.words.length){
        for(let wi = 0; wi < seg.words.length && wi < spans.length; wi++){
          const w = seg.words[wi];
          const isNow = (t >= w.t0 && t <= w.t1 + 0.08);
          const isDone = (t > w.t1 + 0.08);
          spans[wi].classList.toggle("now", isNow);
          spans[wi].classList.toggle("done", isDone);
        }
      } else if(seg && spans.length){
        for(let wi = 0; wi < spans.length; wi++){
          const wt0 = Number(spans[wi].dataset.t0 || seg.t0);
          const wt1 = Number(spans[wi].dataset.t1 || seg.t1);
          const isNow = (t >= wt0 && t <= wt1);
          const isDone = (t > wt1);
          spans[wi].classList.toggle("now", isNow);
          spans[wi].classList.toggle("done", isDone);
        }
      }
    }
  });
  if(waitEl){
    const showWait = (activeIdx < 0 && nextIdx >= 0 && (segs[nextIdx].t0 - t) > 1.8 && !player.paused);
    waitEl.classList.toggle("show", showWait);
    if(showWait){
      const targetLine = lyricsFlow.querySelector(`.stage-line[data-idx="${nextIdx}"]`);
      if(targetLine && waitEl.nextSibling !== targetLine){
        lyricsFlow.insertBefore(waitEl, targetLine);
      }
    }
  }
  if(activeIdx !== lastActiveIdx){
    lastActiveIdx = activeIdx;
    if(activeIdx >= 0){
      scrollStageTo(activeIdx, false);
    } else if(nextIdx === 0 && t < 1.5){
      lyricsViewport.scrollTo({ top: 0, behavior: "smooth" });
    }
  }

  // Update Editor Mode rows + single-line karaoke bar
  if(viewMode === "editor"){
    for(const el of segListEl.children){
      el.classList.toggle("now", Number(el.dataset.idx) === activeIdx);
    }
    if(activeIdx < 0){
      karaokeEl.innerHTML = `<span class="kw">&hellip;</span>`;
    } else {
      const seg = segs[activeIdx];
      if(seg.words && seg.words.length){
        karaokeEl.innerHTML = seg.words.map(w => `<span class="kw${t >= w.t0 && t <= w.t1 + 0.08 ? " on" : ""}">${esc(w.w)}</span>`).join(" ");
      } else {
        karaokeEl.innerHTML = `<span class="kw on">${esc(seg.text)}</span>`;
      }
    }
  }
}

function startFrameLoop(){
  if(rafId) return;
  const tick = () => {
    updateSyncFrame();
    if(!player.paused && !player.ended){
      rafId = requestAnimationFrame(tick);
    } else {
      rafId = null;
    }
  };
  rafId = requestAnimationFrame(tick);
}
player.ontimeupdate = updateSyncFrame;

document.getElementById("btnSrcMix").onclick = () => setAudioSource("mix");
document.getElementById("btnSrcVocals").onclick = () => setAudioSource("vocals");
document.getElementById("tpMix").onclick = () => setAudioSource("mix");
document.getElementById("tpVocals").onclick = () => setAudioSource("vocals");
document.getElementById("btnAlignDrawer").onclick = () => document.getElementById("alignDrawer").classList.toggle("open");

document.addEventListener("keydown", e => {
  const tag = (e.target && e.target.tagName) || "";
  if(tag === "INPUT" || tag === "TEXTAREA" || tag === "SELECT") return;
  if(e.code === "Space"){ e.preventDefault(); tpPlay.click(); }
  else if(e.code === "ArrowLeft"){ e.preventDefault(); player.currentTime = Math.max(0, (player.currentTime || 0) - 5); updateSyncFrame(); }
  else if(e.code === "ArrowRight"){ e.preventDefault(); player.currentTime = Math.min(player.duration || 99999, (player.currentTime || 0) + 5); updateSyncFrame(); }
  else if(e.code === "ArrowUp" && currentState && currentState.segments.length){
    e.preventDefault();
    const target = Math.max(0, (lastActiveIdx > 0 ? lastActiveIdx - 1 : 0));
    seekAndPlay(Number(currentState.segments[target].t0));
  }
  else if(e.code === "ArrowDown" && currentState && currentState.segments.length){
    e.preventDefault();
    const target = Math.min(currentState.segments.length - 1, Math.max(0, lastActiveIdx + 1));
    seekAndPlay(Number(currentState.segments[target].t0));
  }
  else if(e.key === "f" || e.key === "F"){ toggleFullscreen(); }
  else if(e.key === "e" || e.key === "E"){ setMode(viewMode === "stage" ? "editor" : "stage"); }
  else if(e.key === "q" || e.key === "Q"){ document.body.classList.toggle("sidebar-hidden"); }
  else if(e.key === "v" || e.key === "V"){ setAudioSource(audioKind === "mix" ? "vocals" : "mix"); }
  else if(e.key === "m" || e.key === "M"){ tpMute.click(); }
  else if(e.key === "n" || e.key === "N"){ stepTrack(1); }
  else if(e.key === "p" || e.key === "P"){ stepTrack(-1); }
});

document.getElementById("btnSave").onclick = async () => {
  if(autoSaveTimer){ clearTimeout(autoSaveTimer); autoSaveTimer = null; }
  await persistSegmentsNow();
  renderSegments();
};

document.getElementById("btnDoAlign").onclick = async () => {
  if(!currentId) return;
  const known = document.getElementById("knownText").value;
  if(!known.trim()){ setStatus("Paste known lyrics first"); return; }
  const res = await apiFetch(`/api/track/${encId(currentId)}/align`, {
    method: "POST",
    headers: {"Content-Type": "application/json"},
    body: JSON.stringify({known_text: known})
  });
  const out = await res.json();
  if(!res.ok){ setStatus("Align failed: " + (out.error||res.status)); return; }
  currentState = out.state;
  renderSegments();
  renderStageLyrics();
  document.getElementById("alignDrawer").classList.remove("open");
  setStatus(`Aligned ${currentState.segments.length} lines with word timestamps`);
};

// --- Edit Track Metadata (Rename Track / Artist / Album) ---
const metaModal = document.getElementById("metaModal");
function openMetaModal(){
  if(!currentId || !currentState) return;
  const metaRow = allTracks.find(t => t.id === currentId);
  document.getElementById("metaName").value = currentState.name || "";
  document.getElementById("metaNum").value = (currentState.track_number != null) ? String(currentState.track_number) : ((metaRow && metaRow.track_number != null) ? String(metaRow.track_number) : "");
  document.getElementById("metaArtist").value = currentState.artist || "";
  document.getElementById("metaAlbum").value = currentState.album || "";
  metaModal.classList.add("open");
  const inp = document.getElementById("metaName");
  inp.focus();
  inp.select();
}
document.getElementById("btnStageRename").onclick = openMetaModal;
document.getElementById("btnEditorRename").onclick = openMetaModal;
function resyncCurrentTrackGpu(){
  if(!currentId || !currentState) return;
  const label = currentState.name || currentId;
  if(!window.confirm("Re-run 4080 Whisper word-sync on '" + label + "'?\\n\\nThis recomputes all timestamps from audio and overwrites manual timing edits.\\n(To keep manual Editor edits, click 'Save & Rebuild Exports' instead.)")) return;
  triggerAlbumMagic(label, [currentId], true);
}
document.getElementById("btnStageResyncGpu").onclick = resyncCurrentTrackGpu;
document.getElementById("btnEditorResyncGpu").onclick = resyncCurrentTrackGpu;
document.getElementById("closeMetaModal").onclick = () => metaModal.classList.remove("open");
document.getElementById("btnMetaCancel").onclick = () => metaModal.classList.remove("open");
metaModal.onclick = e => { if(e.target === metaModal) metaModal.classList.remove("open"); };
document.getElementById("btnMetaSave").onclick = async () => {
  if(!currentId) return;
  const name = document.getElementById("metaName").value.trim();
  const numRaw = document.getElementById("metaNum").value.trim();
  const artist = document.getElementById("metaArtist").value.trim();
  const album = document.getElementById("metaAlbum").value.trim();
  if(!name){ window.alert("Track title cannot be empty."); return; }
  const payload = { name, artist, album };
  if(numRaw === ""){ payload.track_number = null; }
  else {
    const parsedNum = parseInt(numRaw, 10);
    if(!Number.isFinite(parsedNum) || parsedNum < 1){ window.alert("Track # must be a positive integer."); return; }
    payload.track_number = parsedNum;
  }
  const res = await apiFetch(`/api/track/${encId(currentId)}/meta`, {
    method: "POST",
    headers: {"Content-Type": "application/json"},
    body: JSON.stringify(payload)
  });
  const out = await res.json();
  if(!res.ok){ window.alert("Rename failed: " + (out.error || res.status)); return; }
  currentState = out.state;
  metaModal.classList.remove("open");
  updateTrackMetaUI();
  await loadTracks();
  setStatus("Track info updated & exports rebuilt");
  showStageToast("Saved " + name);
};
document.getElementById("metaName").onkeydown = e => { if(e.key === "Enter"){ e.preventDefault(); document.getElementById("btnMetaSave").click(); } };

document.getElementById("btnMetaDelete").onclick = async () => {
  if(!currentId || !currentState) return;
  const tid = currentId;
  const label = currentState.name || currentId;
  metaModal.classList.remove("open");
  await deleteTrackById(tid, label, false);
};

// --- Lossless Split at Playhead ---
const splitModal = document.getElementById("splitModal");
function parseSplitTime(raw){
  const s = String(raw || "").trim();
  if(!s) return NaN;
  if(s.includes(":")){
    const parts = s.split(":").map(Number);
    if(parts.length === 2 && Number.isFinite(parts[0]) && Number.isFinite(parts[1])) return parts[0] * 60 + parts[1];
    return NaN;
  }
  return Number(s);
}
document.getElementById("btnEditorSplit").onclick = () => {
  if(!currentId || !currentState) return;
  const cur = player.currentTime || 0;
  document.getElementById("splTime").value = fmtTime(cur);
  const baseName = currentState.name || "Track";
  document.getElementById("splName1").value = baseName;
  document.getElementById("splName2").value = baseName + " (Part 2)";
  splitModal.classList.add("open");
  document.getElementById("splTime").focus();
};
document.getElementById("closeSplitModal").onclick = () => splitModal.classList.remove("open");
document.getElementById("btnSplitCancel").onclick = () => splitModal.classList.remove("open");
splitModal.onclick = e => { if(e.target === splitModal) splitModal.classList.remove("open"); };
document.getElementById("btnSplitGo").onclick = async () => {
  if(!currentId) return;
  const sec = parseSplitTime(document.getElementById("splTime").value);
  if(!Number.isFinite(sec) || sec <= 0.5){ window.alert("Enter a valid split time (e.g. 5:01 or 301)."); return; }
  // Release <audio> handle FIRST so Windows unlocks mix.wav/vocals.wav before atomic replace!
  player.pause();
  player.removeAttribute("src");
  try { player.load(); } catch(_){}
  if(audioBlobUrl){ URL.revokeObjectURL(audioBlobUrl); audioBlobUrl = null; }
  await new Promise(r => setTimeout(r, 90));
  const res = await apiFetch(`/api/track/${encId(currentId)}/split`, {
    method: "POST",
    headers: {"Content-Type": "application/json"},
    body: JSON.stringify({
      split_sec: sec,
      first_name: document.getElementById("splName1").value.trim(),
      second_name: document.getElementById("splName2").value.trim()
    })
  });
  const out = await res.json();
  if(!res.ok){ window.alert("Split failed: " + (out.error || res.status)); return; }
  splitModal.classList.remove("open");
  await loadTracks();
  await selectTrack(out.first_id, false);
  setStatus("Split cleanly -> created '" + (out.second_state && out.second_state.name || out.second_id) + "'");
  showStageToast("Track split losslessly!");
};

// --- Make Magic (CPU / GPU FAST) & Live Per-Process Capture ---
const folderModal = document.getElementById("folderModal");
const captureModal = document.getElementById("captureModal");

function updateGpuNotes(){
  const msg = lastGpuStatus.gpu_free
    ? "⚡ 4080 GPU slot is FREE — Make Magic FAST (~15s/track) is ready!"
    : ("GPU slot busy: " + (lastGpuStatus.gpu_blocker || "held by another model") + " CPU Make Magic works anytime.");
  document.getElementById("fldGpuNote").textContent = msg;
  document.getElementById("btnFolderFast").disabled = !lastGpuStatus.gpu_free;
  document.getElementById("btnCaptureStartGpu").disabled = !lastGpuStatus.gpu_free;
}

async function triggerAlbumMagic(albumLabel, trackIds, fast){
  const res = await apiFetch("/api/magic/album", {
    method: "POST",
    headers: {"Content-Type": "application/json"},
    body: JSON.stringify({ album: albumLabel, track_ids: trackIds, fast: !!fast })
  });
  const out = await res.json();
  if(!res.ok){
    window.alert((fast ? "Make Magic FAST blocked:\\n\\n" : "Make Magic failed:\\n\\n") + (out.error || res.status));
    return;
  }
  pollLiveStatus();
}

document.getElementById("btnOpenFolder").onclick = async () => {
  await pollLiveStatus();
  updateGpuNotes();
  folderModal.classList.add("open");
};
document.getElementById("closeFolderModal").onclick = () => folderModal.classList.remove("open");
folderModal.onclick = e => { if(e.target === folderModal) folderModal.classList.remove("open"); };

async function startFolderSync(fast){
  const folder = document.getElementById("fldPath").value.trim();
  if(!folder){ window.alert("Enter a local folder path containing .wav/.mp3/.flac audio files."); return; }
  const res = await apiFetch("/api/magic/folder", {
    method: "POST",
    headers: {"Content-Type": "application/json"},
    body: JSON.stringify({
      folder,
      artist: document.getElementById("fldArtist").value.trim(),
      album: document.getElementById("fldAlbum").value.trim(),
      language: document.getElementById("fldLang").value.trim() || "en",
      skip_demucs: document.getElementById("fldSkipDemucs").checked,
      fast: !!fast
    })
  });
  const out = await res.json();
  if(!res.ok){ window.alert(out.error || ("Folder sync failed: " + res.status)); return; }
  folderModal.classList.remove("open");
  pollLiveStatus();
}
document.getElementById("btnFolderMagic").onclick = () => startFolderSync(false);
document.getElementById("btnFolderFast").onclick = () => startFolderSync(true);

async function refreshAudioProcesses(){
  const sel = document.getElementById("capProc");
  sel.innerHTML = `<option value="">System Default Speaker (captures all audio)</option>`;
  const res = await apiFetch("/api/capture/processes");
  if(!res.ok) return;
  const data = await res.json();
  for(const p of (data.processes || [])){
    const opt = document.createElement("option");
    opt.value = JSON.stringify({ pid: p.pid, name: p.name });
    opt.textContent = p.name + " (PID " + p.pid + ")" + (p.active ? " [ACTIVE AUDIO]" : "");
    sel.appendChild(opt);
  }
  const preferred = (data.processes || []).find(p => /librespot|shairportqt|spotify|ncspot/i.test(p.name)) || (data.processes || []).find(p => p.active);
  if(preferred){
    sel.value = JSON.stringify({ pid: preferred.pid, name: preferred.name });
  }
}
document.getElementById("btnRefreshProcs").onclick = refreshAudioProcesses;
document.getElementById("btnOpenCapture").onclick = async () => {
  await pollLiveStatus();
  updateGpuNotes();
  await refreshAudioProcesses();
  captureModal.classList.add("open");
};
document.getElementById("closeCaptureModal").onclick = () => captureModal.classList.remove("open");
captureModal.onclick = e => { if(e.target === captureModal) captureModal.classList.remove("open"); };

async function startLiveCapture(fast){
  const rawSel = document.getElementById("capProc").value;
  let pid = 0, procName = "";
  if(rawSel){
    try { const o = JSON.parse(rawSel); pid = o.pid || 0; procName = o.name || ""; } catch(_){}
  }
  const names = document.getElementById("capTrackNames").value.split(/\\r?\\n/).map(s => s.trim()).filter(Boolean);
  const res = await apiFetch("/api/capture/start", {
    method: "POST",
    headers: {"Content-Type": "application/json"},
    body: JSON.stringify({
      artist: document.getElementById("capArtist").value.trim(),
      album: document.getElementById("capAlbum").value.trim(),
      process: procName,
      pid,
      track_names: names,
      silence_sec: parseFloat(document.getElementById("capSilence").value) || 2.2,
      language: document.getElementById("capLang").value.trim() || "en",
      lock_album: document.getElementById("capLockAlbum").checked,
      fast: !!fast
    })
  });
  const out = await res.json();
  if(!res.ok){ window.alert(out.error || ("Capture failed: " + res.status)); return; }
  captureModal.classList.remove("open");
  pollLiveStatus();
}
document.getElementById("btnCaptureStartCpu").onclick = () => startLiveCapture(false);
document.getElementById("btnCaptureStartGpu").onclick = () => startLiveCapture(true);
btnCancelMagic.onclick = async () => { await apiFetch("/api/magic/cancel", { method: "POST", body: "{}" }); pollLiveStatus(); };
btnStopCapture.onclick = async () => { await apiFetch("/api/capture/stop", { method: "POST", body: "{}" }); pollLiveStatus(); };

async function pollLiveStatus(){
  try{
    const [mRes, cRes] = await Promise.all([apiFetch("/api/magic/status"), apiFetch("/api/capture/status")]);
    if(!mRes.ok || !cRes.ok) return;
    const m = await mRes.json();
    const c = await cRes.json();
    lastGpuStatus = { gpu_free: !!m.gpu_free, gpu_blocker: m.gpu_blocker || "" };

    const showMagic = (m.status === "running");
    const showDone = (m.status === "done" || m.status === "error") && m.total > 0;
    const showCap = !!c.active;
    if(showCap || showMagic || showDone){
      magicBanner.classList.add("show");
      if(showCap){
        magicPill.className = "magic-pill live";
        magicPill.textContent = c.recording_now ? "● RECORDING" : "🎙 LISTENING";
        magicTrack.textContent = (c.album || c.artist || c.mode) + " (" + c.tracks_captured + " captured)";
        magicStep.textContent = c.message + (showMagic ? " | Sync: " + m.current_track + " (" + m.current_step + ")" : "");
      } else {
        magicPill.className = "magic-pill" + (m.fast ? " gpu" : "");
        magicPill.textContent = m.fast ? "⚡ FAST GPU" : "✨ MAGIC CPU";
        magicTrack.textContent = (m.label || "Album Sync") + " · " + m.completed + "/" + m.total + (m.current_track ? " · " + m.current_track : "");
        magicStep.textContent = m.current_step || m.status;
      }
      const pct = m.total > 0 ? Math.round((m.completed / m.total) * 100) : 0;
      magicBarWrap.style.display = (m.total > 0) ? "block" : "none";
      magicBarFill.style.width = pct + "%";
      btnStopCapture.style.display = showCap ? "inline-flex" : "none";
      btnCancelMagic.style.display = showMagic ? "inline-flex" : "none";
    } else {
      magicBanner.classList.remove("show");
    }

    let changed = false;
    if(lastMagicVersion >= 0 && m.version !== lastMagicVersion) changed = true;
    if(lastCaptureVersion >= 0 && c.version !== lastCaptureVersion) changed = true;
    lastMagicVersion = m.version;
    lastCaptureVersion = c.version;
    if(changed){
      await loadTracks();
      if(currentId){
        const r = await apiFetch(`/api/track/${encId(currentId)}`);
        if(r.ok){
          currentState = await r.json();
          updateTrackMetaUI();
          renderStageLyrics();
          renderSegments();
        }
      }
    }
  }catch(_){}
}

setMode(viewMode);
initAuth().then(() => {
  loadTracks();
  pollLiveStatus();
  setInterval(pollLiveStatus, 2000);
});
</script>
</body>
</html>
"""


def make_handler(
    root: Path,
    token: str = "",
    magic: MagicJobManager | None = None,
    capture: LiveCaptureManager | None = None,
):
    magic_mgr = magic or MagicJobManager(root)
    capture_mgr = capture or LiveCaptureManager(root, magic_mgr)

    class StudioHandler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, format, *args):  # noqa: A002
            return

        def _send_json(self, status: int, obj: dict):
            raw = json.dumps(obj, ensure_ascii=False).encode("utf-8")
            self.send_response(status)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            try:
                self.wfile.write(raw)
            except (BrokenPipeError, ConnectionAbortedError, ConnectionResetError):
                pass

        def _send_text(self, status: int, text: str, content_type: str, filename: str = ""):
            raw = text.encode("utf-8")
            self.send_response(status)
            self.send_header("Content-Type", content_type)
            self.send_header("Content-Length", str(len(raw)))
            if filename:
                self.send_header("Content-Disposition", f'attachment; filename="{filename}"')
            self.end_headers()
            try:
                self.wfile.write(raw)
            except (BrokenPipeError, ConnectionAbortedError, ConnectionResetError):
                pass

        def _check_auth(self) -> bool:
            if not token:
                return True
            hdr = self.headers.get("Authorization", "")
            if not hdr.startswith("Bearer "):
                self._send_json(HTTPStatus.UNAUTHORIZED, {"error": "bearer token required"})
                return False
            supplied = hdr[7:].strip()
            if not hmac.compare_digest(supplied, token):
                self._send_json(HTTPStatus.FORBIDDEN, {"error": "invalid token"})
                return False
            return True

        def _read_json(self) -> dict:
            length = int(self.headers.get("Content-Length") or "0")
            if length < 0 or length > MAX_JSON_BYTES:
                raise ValueError("request body too large")
            raw = self.rfile.read(length) if length else b"{}"
            obj = json.loads(raw.decode("utf-8"))
            if not isinstance(obj, dict):
                raise ValueError("JSON object required")
            return obj

        def _parse_track_route(self, path: str, method: str) -> tuple[str, str]:
            # /api/track/<id>[/<action>]
            rest = path[len("/api/track/") :]
            full_id = urllib.parse.unquote(rest)
            if method == "POST":
                if rest.endswith("/save"):
                    return urllib.parse.unquote(rest[: -len("/save")]), "save"
                if rest.endswith("/align"):
                    return urllib.parse.unquote(rest[: -len("/align")]), "align"
                if rest.endswith("/meta"):
                    return urllib.parse.unquote(rest[: -len("/meta")]), "meta"
                if rest.endswith("/split"):
                    return urllib.parse.unquote(rest[: -len("/split")]), "split"
                if rest.endswith("/delete"):
                    return urllib.parse.unquote(rest[: -len("/delete")]), "delete"
                return full_id, "unknown"
            # On GET, resolve exact track path first so tracks named 'save'/'audio'/'export' stay reachable.
            try:
                resolve_track_dir(root, full_id)
                return full_id, "get"
            except (ValueError, FileNotFoundError):
                pass
            if rest.endswith("/export"):
                return urllib.parse.unquote(rest[: -len("/export")]), "export"
            if rest.endswith("/audio"):
                return urllib.parse.unquote(rest[: -len("/audio")]), "audio"
            return full_id, "get"

        def _serve_audio(self, wav_path: Path):
            if not wav_path.is_file():
                self._send_json(HTTPStatus.NOT_FOUND, {"error": "audio file not found"})
                return
            size = wav_path.stat().st_size
            rng = self.headers.get("Range", "").strip()
            start, end = 0, size - 1
            partial = False
            if rng:
                m = RANGE_RE.match(rng)
                if not m:
                    self.send_response(HTTPStatus.REQUESTED_RANGE_NOT_SATISFIABLE)
                    self.send_header("Content-Range", f"bytes */{size}")
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return
                s_str, e_str = m.group(1), m.group(2)
                if not s_str and not e_str:
                    self.send_response(HTTPStatus.REQUESTED_RANGE_NOT_SATISFIABLE)
                    self.send_header("Content-Range", f"bytes */{size}")
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return
                if not s_str:
                    suffix = int(e_str)
                    if suffix <= 0 or size == 0:
                        self.send_response(HTTPStatus.REQUESTED_RANGE_NOT_SATISFIABLE)
                        self.send_header("Content-Range", f"bytes */{size}")
                        self.send_header("Content-Length", "0")
                        self.end_headers()
                        return
                    start = max(0, size - suffix)
                    end = size - 1
                else:
                    start = int(s_str)
                    end = min(size - 1, int(e_str)) if e_str else (size - 1)
                    if size == 0 or start >= size or end < start:
                        self.send_response(HTTPStatus.REQUESTED_RANGE_NOT_SATISFIABLE)
                        self.send_header("Content-Range", f"bytes */{size}")
                        self.send_header("Content-Length", "0")
                        self.end_headers()
                        return
                partial = True
            length = end - start + 1
            self.send_response(HTTPStatus.PARTIAL_CONTENT if partial else HTTPStatus.OK)
            self.send_header("Content-Type", "audio/wav")
            self.send_header("Accept-Ranges", "bytes")
            self.send_header("Cache-Control", "no-cache")
            self.send_header("Content-Length", str(length))
            if partial:
                self.send_header("Content-Range", f"bytes {start}-{end}/{size}")
            self.end_headers()
            try:
                with wav_path.open("rb") as f:
                    f.seek(start)
                    remaining = length
                    while remaining > 0:
                        chunk = f.read(min(262144, remaining))
                        if not chunk:
                            break
                        self.wfile.write(chunk)
                        remaining -= len(chunk)
            except (BrokenPipeError, ConnectionAbortedError, ConnectionResetError):
                pass

        def do_GET(self):  # noqa: N802
            parsed = urllib.parse.urlsplit(self.path)
            path = parsed.path
            qs = urllib.parse.parse_qs(parsed.query)

            if path in ("/", "/index.html", "/stage", "/lyrics"):
                self._send_text(HTTPStatus.OK, STUDIO_HTML, "text/html; charset=utf-8")
                return
            if path == "/api/health":
                self._send_json(HTTPStatus.OK, {"ok": True, "auth_required": bool(token)})
                return
            if path.startswith("/api/") and not self._check_auth():
                return
            if path == "/api/tracks":
                self._send_json(HTTPStatus.OK, {"tracks": list_tracks(root)})
                return
            if path == "/api/album/export":
                want_album = _norm_key((qs.get("album") or [""])[0])
                want_artist = _norm_key((qs.get("artist") or [""])[0])
                if not want_album:
                    self._send_json(HTTPStatus.BAD_REQUEST, {"error": "album query parameter required"})
                    return
                tracks = list_tracks(root)
                matched = []
                for t in tracks:
                    alb_key = _norm_key(t["album"] or t["artist"] or "Singles & Drafts")
                    if alb_key != want_album:
                        continue
                    if want_artist and _norm_key(t["artist"]) and _norm_key(t["artist"]) != want_artist:
                        continue
                    matched.append(t)
                if not matched:
                    self._send_json(HTTPStatus.NOT_FOUND, {"error": "no tracks matched album"})
                    return
                buf = io.BytesIO()
                seen_prefixes: set[str] = set()
                with zipfile.ZipFile(buf, "w", compression=zipfile.ZIP_DEFLATED) as zf:
                    for pos, t in enumerate(matched, 1):
                        try:
                            tdir = resolve_track_dir(root, t["id"])
                        except (ValueError, FileNotFoundError):
                            continue
                        st = ll.load_state(tdir / "state.json")
                        segs = st.get("segments") or []
                        song = st.get("song_seconds")
                        pr = float(st.get("preroll_seconds") or 0.0)
                        title = st.get("name") or tdir.name
                        art = st.get("artist") or ""
                        alb = st.get("album") or ""
                        lang = st.get("language") or "en"
                        num = t["track_number"] if t["track_number"] is not None else pos
                        base_prefix = f"{num:02d}_{ll.slug_part(title) or 'track'}"
                        prefix = base_prefix
                        dup_n = 2
                        while prefix.casefold() in seen_prefixes:
                            prefix = f"{base_prefix}_{dup_n}"
                            dup_n += 1
                        seen_prefixes.add(prefix.casefold())
                        zf.writestr(f"{prefix}.elrc", ll.render_lrc(segs, title=title, artist=art, album=alb, song=song, preroll=pr, enhanced=True))
                        zf.writestr(f"{prefix}.lrc", ll.render_lrc(segs, title=title, artist=art, album=alb, song=song, preroll=pr, enhanced=False))
                        zf.writestr(f"{prefix}.ttml", ll.render_ttml(segs, title=title, artist=art, language=lang, song=song, preroll=pr))
                        zf.writestr(f"{prefix}.srt", ll.render_srt(segs, song=song, preroll=pr))
                        zf.writestr(f"{prefix}.txt", "\n".join(str(s.get("text") or "").strip() for s in segs if str(s.get("text") or "").strip()) + "\n")
                raw_zip = buf.getvalue()
                raw_alb = (qs.get("album") or ["album"])[0]
                ascii_slug = re.sub(r"[^A-Za-z0-9._-]+", "_", raw_alb).strip("._-") or "album"
                utf8_slug = urllib.parse.quote(f"{ll.slug_part(raw_alb) or 'album'}-lyrics.zip")
                self.send_response(HTTPStatus.OK)
                self.send_header("Content-Type", "application/zip")
                self.send_header(
                    "Content-Disposition",
                    f"attachment; filename=\"{ascii_slug}-lyrics.zip\"; filename*=UTF-8''{utf8_slug}",
                )
                self.send_header("Content-Length", str(len(raw_zip)))
                self.end_headers()
                try:
                    self.wfile.write(raw_zip)
                except (BrokenPipeError, ConnectionAbortedError, ConnectionResetError):
                    pass
                return
            if path == "/api/magic/status":
                self._send_json(HTTPStatus.OK, magic_mgr.snapshot())
                return
            if path == "/api/capture/status":
                self._send_json(HTTPStatus.OK, capture_mgr.snapshot())
                return
            if path == "/api/capture/processes":
                self._send_json(HTTPStatus.OK, {"processes": capture_mgr.list_processes()})
                return
            if path.startswith("/api/track/"):
                tid, action = self._parse_track_route(path, "GET")
                try:
                    tdir = resolve_track_dir(root, tid)
                except ValueError as e:
                    self._send_json(HTTPStatus.BAD_REQUEST, {"error": str(e)})
                    return
                except FileNotFoundError:
                    self._send_json(HTTPStatus.NOT_FOUND, {"error": "track not found"})
                    return

                stpath = tdir / "state.json"
                if action == "get":
                    self._send_json(HTTPStatus.OK, ll.load_state(stpath))
                    return
                if action == "audio":
                    kind = (qs.get("kind") or ["mix"])[0]
                    wav = tdir / ("vocals.wav" if kind == "vocals" else "mix.wav")
                    self._serve_audio(wav)
                    return
                if action == "export":
                    fmt = (qs.get("fmt") or ["lrc"])[0].lower()
                    state = ll.load_state(stpath)
                    segs = state.get("segments") or []
                    song = state.get("song_seconds")
                    pr = float(state.get("preroll_seconds") or 0.0)
                    title = state.get("name") or tdir.name
                    artist = state.get("artist") or ""
                    album = state.get("album") or ""
                    lang = state.get("language") or "en"
                    base_name = ll.slug_part(title) or "lyrics"
                    if fmt == "lrc":
                        self._send_text(
                            HTTPStatus.OK,
                            ll.render_lrc(segs, title=title, artist=artist, album=album, song=song, preroll=pr, enhanced=False),
                            "text/plain; charset=utf-8",
                            f"{base_name}.lrc",
                        )
                    elif fmt == "elrc":
                        self._send_text(
                            HTTPStatus.OK,
                            ll.render_lrc(segs, title=title, artist=artist, album=album, song=song, preroll=pr, enhanced=True),
                            "text/plain; charset=utf-8",
                            f"{base_name}.elrc",
                        )
                    elif fmt == "ttml":
                        self._send_text(
                            HTTPStatus.OK,
                            ll.render_ttml(segs, title=title, artist=artist, language=lang, song=song, preroll=pr),
                            "application/ttml+xml; charset=utf-8",
                            f"{base_name}.ttml",
                        )
                    elif fmt == "srt":
                        self._send_text(
                            HTTPStatus.OK,
                            ll.render_srt(segs, song=song, preroll=pr),
                            "application/x-subrip; charset=utf-8",
                            f"{base_name}.srt",
                        )
                    elif fmt == "diffs":
                        if not self._check_auth():
                            return
                        consent = (qs.get("consent_id") or ["studio-opt-in"])[0]
                        recs = ll.build_correction_diffs(state, consent_id=consent, track_id=tid)
                        jsonl = "\n".join(json.dumps(r, ensure_ascii=False) for r in recs) + ("\n" if recs else "")
                        self._send_text(
                            HTTPStatus.OK,
                            jsonl,
                            "application/x-ndjson; charset=utf-8",
                            f"{base_name}-diffs.jsonl",
                        )
                    else:
                        self._send_json(HTTPStatus.BAD_REQUEST, {"error": f"unsupported format: {fmt}"})
                    return

            self._send_json(HTTPStatus.NOT_FOUND, {"error": "not found"})

        def do_POST(self):  # noqa: N802
            if not self._check_auth():
                return
            parsed = urllib.parse.urlsplit(self.path)
            path = parsed.path
            if path == "/api/tracks/reorder":
                try:
                    body = self._read_json()
                except ValueError as e:
                    self._send_json(HTTPStatus.BAD_REQUEST, {"error": str(e)})
                    return
                raw_ids = body.get("track_ids")
                if not isinstance(raw_ids, list) or not raw_ids:
                    self._send_json(HTTPStatus.BAD_REQUEST, {"error": "track_ids list required"})
                    return
                set_album = "album" in body
                new_album = str(body.get("album") or "").strip() if set_album else None
                updated = 0
                for pos, tid in enumerate(raw_ids, 1):
                    try:
                        tdir = resolve_track_dir(root, str(tid))
                    except (ValueError, FileNotFoundError):
                        continue
                    stpath = tdir / "state.json"
                    st = ll.load_state(stpath)
                    st["track_number"] = pos
                    if set_album:
                        st["album"] = new_album
                    ll.save_state(stpath, st)
                    updated += 1
                self._send_json(HTTPStatus.OK, {"ok": True, "updated": updated})
                return

            if path in ("/api/magic/album", "/api/magic/folder", "/api/magic/cancel", "/api/capture/start", "/api/capture/stop"):
                try:
                    body = self._read_json()
                except ValueError as e:
                    self._send_json(HTTPStatus.BAD_REQUEST, {"error": str(e)})
                    return
                if path == "/api/magic/cancel":
                    self._send_json(HTTPStatus.OK, {"ok": True, "status": magic_mgr.cancel()})
                    return
                if path == "/api/capture/stop":
                    self._send_json(HTTPStatus.OK, {"ok": True, "status": capture_mgr.stop()})
                    return
                if path == "/api/capture/start":
                    ok, code, msg = capture_mgr.start(
                        artist=str(body.get("artist") or "").strip(),
                        album=str(body.get("album") or "").strip(),
                        process_name=str(body.get("process") or "").strip(),
                        pid=int(body.get("pid") or 0),
                        track_names=body.get("track_names") if isinstance(body.get("track_names"), list) else [],
                        silence_sec=float(body.get("silence_sec") or 2.2),
                        min_track_sec=float(body.get("min_track_sec") or 20.0),
                        fast=bool(body.get("fast", False)),
                        language=str(body.get("language") or "en").strip() or "en",
                        lock_album=bool(body.get("lock_album", True)),
                    )
                    if not ok:
                        self._send_json(code, {"error": msg})
                        return
                    self._send_json(HTTPStatus.OK, {"ok": True, "status": capture_mgr.snapshot()})
                    return
                if path == "/api/magic/album":
                    raw_ids = body.get("track_ids")
                    if not isinstance(raw_ids, list) or not raw_ids:
                        self._send_json(HTTPStatus.BAD_REQUEST, {"error": "track_ids list required"})
                        return
                    fast = bool(body.get("fast", False))
                    items = []
                    for tid in raw_ids:
                        try:
                            tdir = resolve_track_dir(root, str(tid))
                        except (ValueError, FileNotFoundError):
                            continue
                        if not ((tdir / "mix.wav").is_file() or (tdir / "vocals.wav").is_file()):
                            continue
                        st = ll.load_state(tdir / "state.json")
                        has_segs = bool(st.get("segments"))
                        item = {
                            "track_dir": str(tdir),
                            "name": str(st.get("name") or tdir.name),
                            "artist": str(st.get("artist") or ""),
                            "album": str(st.get("album") or ""),
                            "language": str(st.get("language") or "en"),
                            "sync_words": has_segs,
                            "force": not has_segs,
                        }
                        if not has_segs and (tdir / "mix.wav").is_file():
                            item["audio_path"] = str(tdir / "mix.wav")
                        items.append(item)
                    ok, code, msg = magic_mgr.enqueue(items, label=str(body.get("album") or "Album Sync"), fast=fast)
                    if not ok:
                        self._send_json(code, {"error": msg})
                        return
                    self._send_json(HTTPStatus.OK, {"ok": True, "queued": len(items), "status": magic_mgr.snapshot()})
                    return
                if path == "/api/magic/folder":
                    folder_str = str(body.get("folder") or "").strip()
                    if not folder_str:
                        self._send_json(HTTPStatus.BAD_REQUEST, {"error": "folder path required"})
                        return
                    folder_p = Path(folder_str)
                    if not folder_p.is_dir():
                        self._send_json(HTTPStatus.BAD_REQUEST, {"error": f"folder not found: {folder_str}"})
                        return
                    files = sorted(
                        [p for p in folder_p.iterdir() if p.is_file() and p.suffix.lower() in AUDIO_EXTS],
                        key=lambda p: _natural_sort_key(p.name),
                    )
                    if not files:
                        self._send_json(HTTPStatus.BAD_REQUEST, {"error": "no .wav/.mp3/.flac/.m4a/.ogg files found in folder"})
                        return
                    artist = str(body.get("artist") or "").strip()
                    album = str(body.get("album") or folder_p.name).strip()
                    lang = str(body.get("language") or "en").strip() or "en"
                    skip_demucs = bool(body.get("skip_demucs", False))
                    fast = bool(body.get("fast", False))
                    items = []
                    for idx, af in enumerate(files, 1):
                        stem = af.stem.strip()
                        slug = ll.slug_part(stem) or f"track_{idx:02d}"
                        pretty = stem.replace("_", " ").strip() or slug
                        existing_dir = find_existing_track_dir(root, artist, album, pretty)
                        tdir = existing_dir if existing_dir is not None else ll.work_dir(artist, album, slug, root=root)
                        has_existing = existing_dir is not None and bool(ll.load_state(tdir / "state.json").get("segments"))
                        items.append(
                            {
                                "track_dir": str(tdir),
                                "name": pretty,
                                "artist": artist,
                                "album": album,
                                "audio_path": str(af),
                                "language": lang,
                                "skip_demucs": skip_demucs,
                                "sync_words": has_existing,
                                "force": True,
                            }
                        )
                    ok, code, msg = magic_mgr.enqueue(items, label=f"Folder: {album}", fast=fast)
                    if not ok:
                        self._send_json(code, {"error": msg})
                        return
                    self._send_json(HTTPStatus.OK, {"ok": True, "queued": len(items), "status": magic_mgr.snapshot()})
                    return

            if not path.startswith("/api/track/"):
                self._send_json(HTTPStatus.NOT_FOUND, {"error": "not found"})
                return
            tid, action = self._parse_track_route(path, "POST")
            try:
                tdir = resolve_track_dir(root, tid)
            except ValueError as e:
                self._send_json(HTTPStatus.BAD_REQUEST, {"error": str(e)})
                return
            except FileNotFoundError:
                self._send_json(HTTPStatus.NOT_FOUND, {"error": "track not found"})
                return

            try:
                body = self._read_json()
            except ValueError as e:
                self._send_json(HTTPStatus.BAD_REQUEST, {"error": str(e)})
                return

            stpath = tdir / "state.json"
            state = ll.load_state(stpath)

            if action == "save":
                raw_segs = body.get("segments")
                if not isinstance(raw_segs, list):
                    self._send_json(HTTPStatus.BAD_REQUEST, {"error": "segments list required"})
                    return
                cleaned = []
                try:
                    for s in raw_segs:
                        if not isinstance(s, dict):
                            raise ValueError("each segment must be an object")
                        raw_t0 = float(s.get("t0", 0.0))
                        raw_t1 = float(s.get("t1", raw_t0 + 0.5))
                        raw_agree = float(s.get("agree", 1.0))
                        if not (math.isfinite(raw_t0) and math.isfinite(raw_t1) and math.isfinite(raw_agree)):
                            raise ValueError("non-finite timestamp or agree value")
                        t0 = round(max(0.0, raw_t0), 2)
                        t1 = round(max(t0 + 0.05, raw_t1), 2)
                        text = str(s.get("text") or "").strip()
                        if not text:
                            continue
                        row = {
                            "t0": t0,
                            "t1": t1,
                            "text": text,
                            "locked": bool(s.get("locked", False)),
                            "agree": round(raw_agree, 3),
                        }
                        if s.get("asr_text") is not None:
                            row["asr_text"] = str(s.get("asr_text"))
                        if s.get("edited"):
                            row["edited"] = True
                        if s.get("aligned"):
                            row["aligned"] = True
                        if isinstance(s.get("words"), list):
                            words_clean = []
                            for w in s["words"]:
                                if not isinstance(w, dict) or not w.get("w"):
                                    continue
                                wt0 = float(w["t0"])
                                wt1 = float(w["t1"])
                                if not (math.isfinite(wt0) and math.isfinite(wt1)):
                                    raise ValueError("non-finite word timestamp")
                                words_clean.append(
                                    {
                                        "t0": round(max(0.0, wt0), 3),
                                        "t1": round(max(max(0.0, wt0), wt1), 3),
                                        "w": str(w["w"]),
                                    }
                                )
                            # Drop stale word timings if their text no longer matches edited line text,
                            # and remap words proportionally if manual t0/t1 edits moved the line outside its words.
                            joined_words = " ".join(w["w"] for w in words_clean)
                            if words_clean and ll.norm(joined_words) == ll.norm(text):
                                if words_clean[0]["t0"] < t0 - 0.15 or words_clean[-1]["t1"] > t1 + 0.15:
                                    total_chars = max(1, sum(len(w["w"]) + 1 for w in words_clean))
                                    span = max(0.05, t1 - t0)
                                    acc = 0
                                    remapped = []
                                    for w in words_clean:
                                        wt0 = t0 + (acc / total_chars) * span
                                        acc += len(w["w"]) + 1
                                        wt1 = t0 + (acc / total_chars) * span
                                        remapped.append({"t0": round(wt0, 3), "t1": round(wt1, 3), "w": w["w"]})
                                    row["words"] = remapped
                                else:
                                    row["words"] = words_clean
                        cleaned.append(row)
                except (ValueError, TypeError, KeyError) as e:
                    self._send_json(HTTPStatus.BAD_REQUEST, {"error": f"invalid segment data: {e}"})
                    return
                state["segments"] = cleaned
                ll.save_state(stpath, state)
                self._send_json(HTTPStatus.OK, {"ok": True, "state": state})
                return

            if action == "meta":
                new_name = str(body.get("name") or "").strip()
                if not new_name:
                    self._send_json(HTTPStatus.BAD_REQUEST, {"error": "name required"})
                    return
                state["name"] = new_name
                if "artist" in body:
                    state["artist"] = str(body.get("artist") or "").strip()
                if "album" in body:
                    state["album"] = str(body.get("album") or "").strip()
                if "track_number" in body:
                    tn = body.get("track_number")
                    if tn is None or str(tn).strip() == "":
                        state.pop("track_number", None)
                    else:
                        try:
                            n = int(tn)
                            if n < 1:
                                raise ValueError("must be >= 1")
                            state["track_number"] = n
                        except (TypeError, ValueError):
                            self._send_json(HTTPStatus.BAD_REQUEST, {"error": "track_number must be a positive integer"})
                            return
                ll.save_state(stpath, state)
                self._send_json(HTTPStatus.OK, {"ok": True, "state": state})
                return

            if action == "split":
                try:
                    split_sec = float(body.get("split_sec"))
                except (TypeError, ValueError):
                    self._send_json(HTTPStatus.BAD_REQUEST, {"error": "valid split_sec required"})
                    return
                try:
                    result = split_track_at(
                        root,
                        tdir,
                        split_sec,
                        first_name=str(body.get("first_name") or ""),
                        second_name=str(body.get("second_name") or ""),
                    )
                except ValueError as e:
                    self._send_json(HTTPStatus.BAD_REQUEST, {"error": str(e)})
                    return
                except OSError as e:
                    self._send_json(HTTPStatus.CONFLICT, {"error": f"audio file locked on disk ({e}); pause playback and retry"})
                    return
                self._send_json(HTTPStatus.OK, result)
                return

            if action == "delete":
                snap = magic_mgr.snapshot()
                if snap.get("status") == "running" and snap.get("current_track") in (tdir.name, state.get("name")):
                    self._send_json(HTTPStatus.CONFLICT, {"error": "cannot delete track while it is actively syncing"})
                    return
                last_err = None
                for _attempt in range(8):
                    try:
                        def _clear_ro(func, p, exc):
                            try:
                                os.chmod(p, 0o666)
                            except OSError:
                                pass
                            func(p)
                        shutil.rmtree(tdir, onexc=_clear_ro)
                        last_err = None
                        break
                    except OSError as exc:
                        last_err = exc
                        time.sleep(0.12)
                if tdir.exists():
                    err_msg = str(last_err) if last_err is not None else "directory still present"
                    self._send_json(HTTPStatus.CONFLICT, {"error": f"file still locked on disk ({err_msg}); pause/switch track and try again"})
                    return
                self._send_json(HTTPStatus.OK, {"ok": True, "deleted": tid})
                return

            if action == "align":
                known = str(body.get("known_text") or "")
                if not known.strip():
                    self._send_json(HTTPStatus.BAD_REQUEST, {"error": "known_text required"})
                    return
                asr_basis = state.get("pass_a") or state.get("segments") or []
                state["segments"] = ll.align_known_lyrics(known, asr_basis)
                state["aligned_source"] = "studio-paste"
                ll.save_state(stpath, state)
                self._send_json(HTTPStatus.OK, {"ok": True, "state": state})
                return

            self._send_json(HTTPStatus.NOT_FOUND, {"error": "unknown track action"})

    return StudioHandler


def create_server(
    host: str,
    port: int,
    root: Path,
    token: str = "",
    gpu_probe=None,
    runner_cmd_builder=None,
) -> ThreadingHTTPServer:
    if not is_loopback_host(host) and not token:
        raise SystemExit("Refuse: non-loopback --host requires --token or LYRICS_STUDIO_TOKEN")
    magic = MagicJobManager(root, gpu_probe=gpu_probe, runner_cmd_builder=runner_cmd_builder)
    capture = LiveCaptureManager(root, magic)
    srv = ThreadingHTTPServer((host, port), make_handler(root, token=token, magic=magic, capture=capture))
    srv.magic_manager = magic  # type: ignore[attr-defined]
    srv.capture_manager = capture  # type: ignore[attr-defined]
    return srv


def main():
    ap = argparse.ArgumentParser(description="GodBrain Lyrics Sync Studio web editor & API")
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--port", type=int, default=8765)
    ap.add_argument("--root", default=str(ll.ROOT))
    ap.add_argument("--token", default=os.environ.get("LYRICS_STUDIO_TOKEN", ""))
    args = ap.parse_args()

    srv = create_server(args.host, args.port, Path(args.root), token=args.token)
    print(f"Lyrics Sync Studio listening on http://{args.host}:{args.port} (root={args.root})", flush=True)
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        srv.server_close()


if __name__ == "__main__":
    main()
