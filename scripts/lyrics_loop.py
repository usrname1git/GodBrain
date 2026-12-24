"""Lyrics loop: two Whisper passes, word timestamps, forced alignment, synced exports.

Repo source. Local defaults keep audio, stems, and state under C:\\nvme\\stt\\lyrics
and Whisper weights at C:\\nvme\\faster-whisper-large-v3 on CPU. Override via CLI flags
or LYRICS_FFMPEG / LYRICS_MODEL / LYRICS_ROOT / LYRICS_DEVICE for cross-platform use.
"""
from __future__ import annotations

import argparse
import datetime as _dt
import json
import math
import os
import re
import shutil
import subprocess
import time
import wave
from difflib import SequenceMatcher
from pathlib import Path
from xml.sax.saxutils import escape as xml_escape

import numpy as np


def _default_ffmpeg() -> str:
    env = os.environ.get("LYRICS_FFMPEG", "").strip()
    if env:
        return env
    win_default = r"C:\Tools\ffmpeg\ffmpeg.exe"
    if os.name == "nt" and Path(win_default).exists():
        return win_default
    return shutil.which("ffmpeg") or win_default


FFMPEG = _default_ffmpeg()
MODEL = os.environ.get("LYRICS_MODEL", r"C:\nvme\faster-whisper-large-v3")
ROOT = Path(os.environ.get("LYRICS_ROOT", r"C:\nvme\stt\lyrics"))
AGREE = 0.82


def slug_part(s: str) -> str:
    s = (s or "").strip().replace(" ", "_")
    s = re.sub(r"[^\w\-]+", "_", s)
    return s.strip("_-")


def work_dir(artist: str, album: str, name: str, root: Path | None = None) -> Path:
    parts = [p for p in (slug_part(artist), slug_part(album), slug_part(name)) if p]
    if not parts:
        raise SystemExit("need --name (and optionally --artist --album)")
    base = Path(root) if root is not None else ROOT
    return base.joinpath(*parts)


WINDOW = 8.0
HALLUC = re.compile(
    r"^(thank you\.?|thanks for watching\.?|thanks for listening\.?|subscribe\.?|you)$",
    re.I,
)
SECTION_HEADER = re.compile(r"^\s*\[[^\]]+\]\s*$")


def norm(s: str) -> str:
    s = s.lower().strip()
    s = re.sub(r"[^a-z0-9' ]+", " ", s)
    return re.sub(r"\s+", " ", s).strip()


def similar(a: str, b: str) -> float:
    na, nb = norm(a), norm(b)
    if not na and not nb:
        return 1.0
    if not na or not nb:
        return 0.0
    return SequenceMatcher(None, na, nb).ratio()


def write_wav_f32(path: Path, data: np.ndarray, sr: int) -> None:
    pcm = np.clip(data, -1, 1)
    if pcm.ndim == 1:
        pcm = pcm[:, None]
    ch = pcm.shape[1]
    pcm = (pcm * 32767.0).astype(np.int16)
    with wave.open(str(path), "wb") as w:
        w.setnchannels(ch)
        w.setsampwidth(2)
        w.setframerate(sr)
        w.writeframes(pcm.tobytes())


def _register_cuda12_dll_dirs() -> list[Path]:
    """Expose pip-installed nvidia-cublas-cu12 / nvidia-cudnn-cu12 DLLs to ctranslate2 on Windows."""
    import importlib.util

    added: list[Path] = []
    cur_path = os.environ.get("PATH", "")
    path_parts = [p for p in cur_path.split(os.pathsep) if p]
    for pkg in ("nvidia.cublas", "nvidia.cudnn", "nvidia.cuda_runtime"):
        try:
            spec = importlib.util.find_spec(pkg)
        except Exception:
            spec = None
        if not spec or not spec.submodule_search_locations:
            continue
        for loc in spec.submodule_search_locations:
            bdir = Path(loc) / "bin"
            if not bdir.is_dir():
                continue
            bstr = str(bdir)
            if hasattr(os, "add_dll_directory"):
                try:
                    os.add_dll_directory(bstr)
                except OSError:
                    pass
            if bstr not in path_parts:
                path_parts.insert(0, bstr)
            added.append(bdir)
    if added:
        os.environ["PATH"] = os.pathsep.join(path_parts)
    return added


def find_wasapi_loopback_exe() -> Path | None:
    repo_root = Path(__file__).resolve().parent.parent
    candidate = repo_root / "godbrain_core" / "cpp_tools" / "wasapi-loopback.exe"
    if candidate.is_file():
        return candidate
    return None


def record_loopback(out_wav: Path, seconds: float, process: str = "", pid: int = 0) -> None:
    native = find_wasapi_loopback_exe()
    if native is not None:
        cmd = [str(native), "--out", str(out_wav), "--seconds", f"{seconds:.3f}"]
        if pid > 0:
            cmd += ["--pid", str(pid)]
        elif process:
            cmd += ["--process", process]
        subprocess.check_call(cmd)
        return

    import warnings

    import soundcard as sc

    try:
        from soundcard.mediafoundation import SoundcardRuntimeWarning
    except Exception:
        SoundcardRuntimeWarning = UserWarning

    spk = sc.default_speaker()
    mic = sc.get_microphone(id=str(spk.name), include_loopback=True)
    sr = 48000
    block = sr // 5
    need = int(sr * seconds)
    print(f"record loopback {spk.name} {seconds:.0f}s chunk={block}", flush=True)
    chunks = []
    drops = 0
    with warnings.catch_warnings(record=True) as caught:
        warnings.simplefilter("always", SoundcardRuntimeWarning)
        with mic.recorder(samplerate=sr, blocksize=block) as rec:
            got = 0
            while got < need:
                n = min(block, need - got)
                c = rec.record(numframes=n)
                chunks.append(c)
                got += c.shape[0]
        drops = sum(
            1
            for w in caught
            if "discontinuity" in str(w.message).lower()
        )
    buf = np.concatenate(chunks, axis=0)
    if drops:
        print(f"loopback dropped {drops} buffers (WASAPI underrun, not fatal)", flush=True)
    write_wav_f32(out_wav, buf, sr)


def separate_vocals(mix: Path, vocals_16k: Path, device: str = "cpu") -> Path:
    """htdemucs vocal separation (CPU by default so the 4080 stays free for EXL3)."""
    out_root = mix.parent / "demucs"
    use_cuda = str(device or "cpu").lower().startswith("cuda")
    demucs_dev = "cuda" if use_cuda else "cpu"
    shifts = "1" if use_cuda else "0"
    cmd = [
        "python",
        "-m",
        "demucs",
        "--two-stems",
        "vocals",
        "-n",
        "htdemucs",
        "-d",
        demucs_dev,
        "--shifts",
        shifts,
        "-o",
        str(out_root),
        str(mix),
    ]
    print(f"htdemucs {demucs_dev} shifts={shifts} (first run may download weights)", flush=True)
    t0 = time.time()
    subprocess.check_call(cmd)
    found = list(out_root.rglob("vocals.wav"))
    if not found:
        raise FileNotFoundError(f"demucs produced no vocals.wav under {out_root}")
    raw = found[0]
    print(f"htdemucs done {time.time()-t0:.1f}s -> {raw}", flush=True)
    to_16k_wav(raw, vocals_16k)
    return vocals_16k


def to_16k_wav(src: Path, dst: Path) -> None:
    subprocess.check_call(
        [
            FFMPEG,
            "-y",
            "-hide_banner",
            "-loglevel",
            "error",
            "-i",
            str(src),
            "-ac",
            "1",
            "-ar",
            "16000",
            "-c:a",
            "pcm_s16le",
            str(dst),
        ]
    )


def slice_wav(src: Path, dst: Path, t0: float, t1: float) -> None:
    subprocess.check_call(
        [
            FFMPEG,
            "-y",
            "-hide_banner",
            "-loglevel",
            "error",
            "-ss",
            f"{t0:.3f}",
            "-t",
            f"{max(0.2, t1 - t0):.3f}",
            "-i",
            str(src),
            "-ac",
            "1",
            "-ar",
            "16000",
            "-c:a",
            "pcm_s16le",
            str(dst),
        ]
    )


def transcribe(
    model,
    wav: Path,
    language: str,
    hint: str,
    beam: int,
    temperature: float,
    prev: bool,
    word_timestamps: bool = True,
    ignore_pattern: str = "",
):
    kw = dict(
        language=language,
        beam_size=beam,
        vad_filter=False,
        condition_on_previous_text=prev,
        temperature=temperature,
        word_timestamps=word_timestamps,
    )
    ignore_re = re.compile(ignore_pattern, re.I) if ignore_pattern else None
    t_start = time.time()
    last_emit = t_start
    tok_total = 0
    last_audio_end = 0.0
    segs, info = model.transcribe(str(wav), **kw)
    out = []
    for s in segs:
        seg_toks = getattr(s, "tokens", None)
        tok_total += len(seg_toks) if seg_toks else max(1, len((s.text or "").split()))
        try:
            last_audio_end = max(last_audio_end, float(getattr(s, "end", 0.0) or 0.0))
        except (TypeError, ValueError):
            pass
        now_t = time.time()
        elapsed = max(0.05, now_t - t_start)
        if now_t - last_emit >= 0.35:
            last_emit = now_t
            print(
                f"LYRICS_RATE tok_per_sec={tok_total / elapsed:.1f} tokens={tok_total} audio_sec={last_audio_end:.1f} rt_x={last_audio_end / elapsed:.1f}",
                flush=True,
            )
        text = (s.text or "").strip()
        if not text:
            continue
        if hint and similar(text, hint) >= 0.55:
            continue
        if ignore_re and ignore_re.search(text):
            continue
        if not re.search(r"[A-Za-z0-9]", text):
            continue
        words = []
        for w in getattr(s, "words", None) or []:
            wt = (getattr(w, "word", "") or "").strip()
            if not wt:
                continue
            wt0 = round(float(getattr(w, "start", s.start)), 3)
            wt1 = round(float(getattr(w, "end", s.end)), 3)
            if wt1 < wt0:
                wt1 = wt0
            entry = {"t0": wt0, "t1": wt1, "w": wt}
            prob = getattr(w, "probability", None)
            if prob is not None:
                entry["p"] = round(float(prob), 3)
            words.append(entry)
        row = {
            "t0": round(float(s.start), 2),
            "t1": round(float(s.end), 2),
            "text": text,
        }
        if words:
            row["words"] = words
        if is_hallucination(row):
            continue
        out.append(row)
    if tok_total > 0:
        elapsed = max(0.05, time.time() - t_start)
        print(
            f"LYRICS_RATE tok_per_sec={tok_total / elapsed:.1f} tokens={tok_total} audio_sec={last_audio_end:.1f} rt_x={last_audio_end / elapsed:.1f}",
            flush=True,
        )
    return out, info


def overlap(a0, a1, b0, b1) -> float:
    lo, hi = max(a0, b0), min(a1, b1)
    return max(0.0, hi - lo)


def is_hallucination(sa) -> bool:
    t = (sa.get("text") or "").strip()
    dur = float(sa["t1"]) - float(sa["t0"])
    words = len(norm(t).split())
    if HALLUC.match(t) and dur >= 6.0:
        return True
    if words <= 2 and dur >= 12.0:
        return True
    return False


def contain_ratio(a: str, b: str) -> float:
    na, nb = norm(a), norm(b)
    if not na or not nb:
        return 0.0
    if na == nb:
        return 1.0
    if len(na) >= 6 and na in nb:
        return 0.94
    if len(nb) >= 6 and nb in na:
        return 0.94
    wa, wb = na.split(), nb.split()
    if not wa or not wb:
        return similar(a, b)
    if len(wa) <= len(wb):
        best = 0.0
        n = len(wa)
        for i in range(0, len(wb) - n + 1):
            best = max(best, SequenceMatcher(None, wa, wb[i : i + n]).ratio())
        return best
    return similar(a, b)


def window_b_text(sa, b) -> str:
    bits = []
    for sb in b:
        if sb["t1"] < sa["t0"] - WINDOW:
            continue
        if sb["t0"] > sa["t1"] + WINDOW:
            continue
        bits.append(sb["text"])
    return " ".join(bits)


def merge_passes(a, b):
    """Lock A's lines when B says the same words nearby. Time overlap is optional."""
    segs = []
    for sa in a:
        if is_hallucination(sa):
            continue
        blob = window_b_text(sa, b)
        if blob:
            agree = max(similar(sa["text"], blob), contain_ratio(sa["text"], blob))
        elif b:
            agree = max(similar(sa["text"], sb["text"]) for sb in b)
        else:
            agree = 0.0
        entry = {
            "t0": sa["t0"],
            "t1": sa["t1"],
            "text": sa["text"],
            "asr_text": sa.get("asr_text", sa["text"]),
            "locked": agree >= AGREE,
            "agree": round(agree, 3),
        }
        if sa.get("words"):
            entry["words"] = [dict(w) for w in sa["words"]]
        segs.append(entry)
    return segs


def refuse_overwrite(stpath: Path, new_take: bool, force: bool) -> str | None:
    """A new mix must not land on top of locked lines unless --force."""
    if not new_take or force or not stpath.exists():
        return None
    try:
        state = load_state(stpath)
    except Exception:
        return None
    locked = [s for s in (state.get("segments") or []) if s.get("locked")]
    if not locked:
        return None
    return (
        f"locked lines exist ({len(locked)}); refusing to overwrite the mix. "
        "Pass --force to record again."
    )


def preserve_locks(new_segs, old_locked):
    """Operator-crowned lines survive a rematch of the same take."""
    out = [dict(s) for s in new_segs]
    for old in old_locked:
        hit = False
        for n in out:
            if overlap(n["t0"], n["t1"], old["t0"], old["t1"]) > 0.2:
                if "asr_text" not in n:
                    n["asr_text"] = n["text"]
                n["locked"] = True
                n["text"] = old["text"]
                if old.get("asr_text"):
                    n["asr_text"] = old["asr_text"]
                if old.get("words"):
                    n["words"] = [dict(w) for w in old["words"]]
                elif norm(old.get("text") or "") != norm(n.get("asr_text") or ""):
                    n.pop("words", None)
                if old.get("aligned"):
                    n["aligned"] = True
                n["agree"] = max(float(n.get("agree") or 0), float(old.get("agree") or 1))
                hit = True
        if not hit:
            out.append(dict(old))
    return sorted(out, key=lambda s: s["t0"])


def apply_locks(segs, ranges, locked: bool):
    for s in segs:
        for a, b in ranges:
            if overlap(s["t0"], s["t1"], a, b) > 0.2:
                s["locked"] = locked
    return segs


def parse_ranges(s: str):
    out = []
    if not s:
        return out
    for part in s.split(","):
        part = part.strip()
        if not part:
            continue
        a, b = part.split("-", 1)
        out.append((float(a), float(b)))
    return out


def apply_rewrite(segs, spec: str):
    """'0-30:(umm);40-50:hello' sets text and locks overlapping lines."""
    if not spec:
        return segs
    for part in spec.split(";"):
        part = part.strip()
        if not part or ":" not in part:
            continue
        rng, text = part.split(":", 1)
        a, b = rng.split("-", 1)
        a, b = float(a.strip()), float(b.strip())
        for s in segs:
            if overlap(s["t0"], s["t1"], a, b) > 0.2:
                if "asr_text" not in s:
                    s["asr_text"] = s["text"]
                if s["text"] != text:
                    s.pop("words", None)
                s["text"] = text
                s["locked"] = True
                s["agree"] = 1.0
                s["edited"] = True
    return segs


def is_hum(text: str) -> bool:
    t = re.sub(r"[^a-z]", "", (text or "").lower())
    return t in {"umm", "um", "mm", "mmm", "hmm"} or bool(re.fullmatch(r"m+", t))


def parse_song(s: str):
    if not s:
        return None
    s = s.strip()
    if ":" in s:
        parts = [float(p) for p in s.split(":")]
        if len(parts) == 2:
            return parts[0] * 60.0 + parts[1]
        if len(parts) == 3:
            return parts[0] * 3600.0 + parts[1] * 60.0 + parts[2]
    return float(s)


def drop_ranges(segs, ranges):
    return [
        s
        for s in segs
        if not any(overlap(s["t0"], s["t1"], a, b) > 0.2 for a, b in ranges)
    ]


def insert_lines(segs, spec: str):
    """'36.5-39.8:MMmmmmm;40.2-41.3:MMmmmm' appends locked cues."""
    out = list(segs)
    if not spec:
        return out
    for part in spec.split(";"):
        part = part.strip()
        if not part or ":" not in part:
            continue
        rng, text = part.split(":", 1)
        a, b = rng.split("-", 1)
        out.append(
            {
                "t0": round(float(a.strip()), 2),
                "t1": round(float(b.strip()), 2),
                "text": text,
                "locked": True,
                "agree": 1.0,
            }
        )
    return sorted(out, key=lambda s: s["t0"])


def snap_first(segs, t: float):
    """Move the first sung line's start to t (YouTube / song clock)."""
    if t <= 0:
        return segs
    for s in segs:
        if is_hum(s.get("text") or ""):
            continue
        if s["t0"] < t:
            s["t0"] = round(t, 2)
            if s["t1"] <= s["t0"] + 0.3:
                s["t1"] = round(s["t0"] + 1.0, 2)
        break
    return segs


def srt_ts(t: float) -> str:
    t = max(0.0, float(t))
    h = int(t // 3600)
    m = int((t % 3600) // 60)
    sec = t % 60
    return f"{h:02d}:{m:02d}:{sec:06.3f}".replace(".", ",")


def detect_preroll(path: Path, thresh: float = 0.001, hop: float = 0.05) -> float:
    """Seconds of leading silence on mix.wav (record started, then play)."""
    if not path.exists():
        return 0.0
    with wave.open(str(path), "rb") as w:
        sr = w.getframerate()
        ch = w.getnchannels()
        n = min(w.getnframes(), int(sr * 15))
        raw = w.readframes(n)
    pcm = np.frombuffer(raw, dtype=np.int16).astype(np.float32)
    if ch > 1:
        pcm = pcm.reshape(-1, ch).mean(axis=1)
    pcm /= 32768.0
    hop_n = max(1, int(sr * hop))
    for i in range(0, len(pcm), hop_n):
        sl = pcm[i : i + hop_n]
        if float(np.sqrt(np.mean(sl * sl))) >= thresh:
            return round(i / sr, 2)
    return 0.0


def _clipped_segments(segs, song: float | None = None, preroll: float = 0.0):
    pr = float(preroll or 0.0)
    out = []
    prev_end = -1.0
    for s in segs:
        t0 = float(s["t0"]) - pr
        t1 = float(s["t1"]) - pr
        if t1 <= 0:
            continue
        t0 = max(0.0, t0)
        if song is not None:
            if t0 >= song:
                continue
            t1 = min(t1, song)
        if t1 <= t0:
            continue
        if t0 < prev_end:
            t0 = prev_end
        if t1 <= t0:
            continue
        words = []
        for w in s.get("words") or []:
            wt = (w.get("w") or "").strip()
            if not wt:
                continue
            wt0 = max(t0, min(t1, float(w["t0"]) - pr))
            wt1 = max(wt0, min(t1, float(w["t1"]) - pr))
            words.append({"t0": round(wt0, 3), "t1": round(wt1, 3), "w": wt})
        out.append({"t0": t0, "t1": t1, "text": s["text"], "words": words})
        prev_end = t1
    return out


def lrc_ts(t: float) -> str:
    t = max(0.0, float(t))
    cs = int(round(t * 100.0))
    m = cs // 6000
    rem = cs % 6000
    s = rem // 100
    h = rem % 100
    return f"{m:02d}:{s:02d}.{h:02d}"


def ttml_ts(t: float) -> str:
    t = max(0.0, float(t))
    ms = int(round(t * 1000.0))
    h = ms // 3600000
    rem = ms % 3600000
    m = rem // 60000
    rem %= 60000
    s = rem // 1000
    f = rem % 1000
    return f"{h:02d}:{m:02d}:{s:02d}.{f:03d}"


def render_lrc(
    segs,
    *,
    title: str = "",
    artist: str = "",
    album: str = "",
    song: float | None = None,
    preroll: float = 0.0,
    enhanced: bool = False,
) -> str:
    header = []
    if artist:
        header.append(f"[ar:{artist}]")
    if title:
        header.append(f"[ti:{title}]")
    if album:
        header.append(f"[al:{album}]")
    header.append("[by:GodBrain Lyrics Sync Studio]")
    lines = list(header)
    if header:
        lines.append("")
    for c in _clipped_segments(segs, song=song, preroll=preroll):
        if enhanced and c["words"]:
            body = " ".join(f"<{lrc_ts(w['t0'])}> {w['w']}" for w in c["words"])
            lines.append(f"[{lrc_ts(c['t0'])}] {body}")
        else:
            lines.append(f"[{lrc_ts(c['t0'])}] {c['text']}")
    return "\n".join(lines) + "\n"


def render_ttml(
    segs,
    *,
    title: str = "",
    artist: str = "",
    language: str = "en",
    song: float | None = None,
    preroll: float = 0.0,
) -> str:
    lang = xml_escape(language or "en")
    cues = _clipped_segments(segs, song=song, preroll=preroll)
    head_meta = []
    if title:
        head_meta.append(f"      <ttm:title>{xml_escape(title)}</ttm:title>")
    if artist:
        head_meta.append(f"      <ttm:agent type=\"person\" xml:id=\"artist\"><ttm:name type=\"full\">{xml_escape(artist)}</ttm:name></ttm:agent>")
    meta_block = ""
    if head_meta:
        meta_block = "  <head>\n    <metadata>\n" + "\n".join(head_meta) + "\n    </metadata>\n  </head>\n"
    p_lines = []
    for c in cues:
        b = ttml_ts(c["t0"])
        e = ttml_ts(c["t1"])
        if c["words"]:
            spans = " ".join(
                f"<span begin=\"{ttml_ts(w['t0'])}\" end=\"{ttml_ts(w['t1'])}\">{xml_escape(w['w'])}</span>"
                for w in c["words"]
            )
            p_lines.append(f"      <p begin=\"{b}\" end=\"{e}\">{spans}</p>")
        else:
            p_lines.append(f"      <p begin=\"{b}\" end=\"{e}\">{xml_escape(c['text'])}</p>")
    body = "\n".join(p_lines)
    return (
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
        f"<tt xml:lang=\"{lang}\" xmlns=\"http://www.w3.org/ns/ttml\" "
        "xmlns:ttm=\"http://www.w3.org/ns/ttml#metadata\">\n"
        f"{meta_block}"
        "  <body>\n"
        "    <div>\n"
        f"{body}\n"
        "    </div>\n"
        "  </body>\n"
        "</tt>\n"
    )


def render_srt(segs, song: float | None = None, preroll: float = 0.0) -> str:
    cues = []
    for idx, c in enumerate(_clipped_segments(segs, song=song, preroll=preroll), start=1):
        cues.append(f"{idx}\n{srt_ts(c['t0'])} --> {srt_ts(c['t1'])}\n{c['text']}\n")
    return "\n".join(cues) + ("\n" if cues else "")


def write_srt(path: Path, segs, song: float | None = None, preroll: float = 0.0):
    path.write_text(render_srt(segs, song=song, preroll=preroll), encoding="utf-8")


def write_lrc(
    path: Path,
    segs,
    *,
    title: str = "",
    artist: str = "",
    album: str = "",
    song: float | None = None,
    preroll: float = 0.0,
    enhanced: bool = False,
):
    path.write_text(
        render_lrc(
            segs,
            title=title,
            artist=artist,
            album=album,
            song=song,
            preroll=preroll,
            enhanced=enhanced,
        ),
        encoding="utf-8",
    )


def write_ttml(
    path: Path,
    segs,
    *,
    title: str = "",
    artist: str = "",
    language: str = "en",
    song: float | None = None,
    preroll: float = 0.0,
):
    path.write_text(
        render_ttml(
            segs,
            title=title,
            artist=artist,
            language=language,
            song=song,
            preroll=preroll,
        ),
        encoding="utf-8",
    )


def _flatten_asr_words(asr_segments) -> list[dict]:
    tokens = []
    for s in sorted(asr_segments or [], key=lambda x: (float(x["t0"]), float(x["t1"]))):
        words = s.get("words") or []
        if words:
            for w in words:
                wt = (w.get("w") or "").strip()
                nw = norm(wt)
                if not nw:
                    continue
                tokens.append(
                    {
                        "raw": wt,
                        "norm": nw,
                        "t0": float(w["t0"]),
                        "t1": max(float(w["t0"]), float(w["t1"])),
                    }
                )
        else:
            raw_words = [tok for tok in (s.get("text") or "").split() if norm(tok)]
            if not raw_words:
                continue
            t0, t1 = float(s["t0"]), max(float(s["t0"]) + 0.05, float(s["t1"]))
            step = (t1 - t0) / len(raw_words)
            for idx, wt in enumerate(raw_words):
                tokens.append(
                    {
                        "raw": wt,
                        "norm": norm(wt),
                        "t0": t0 + idx * step,
                        "t1": t0 + (idx + 1) * step,
                    }
                )
    return tokens


def _word_match_score(a: str, b: str) -> float:
    if a == b:
        return 3.0
    if not a or not b:
        return -2.0
    ratio = SequenceMatcher(None, a, b).ratio()
    if ratio >= 0.72:
        return 2.0 * ratio
    return -1.5


def align_known_lyrics(known_text: str, asr_segments) -> list[dict]:
    """Align artist-supplied lyric lines onto ASR word timestamps via Needleman-Wunsch.

    Returns locked segments with monotonic word-level timestamps and preserved `asr_text`.
    """
    raw_lines = []
    for ln in (known_text or "").splitlines():
        s = ln.strip()
        if not s or SECTION_HEADER.match(s):
            continue
        raw_lines.append(s)
    if not raw_lines:
        return []

    ref_words = []
    for line_idx, line in enumerate(raw_lines):
        toks = line.split()
        for tok in toks:
            ref_words.append({"line_idx": line_idx, "raw": tok, "norm": norm(tok)})

    asr_words = _flatten_asr_words(asr_segments)
    if not ref_words:
        return []

    # Fallback when no ASR timing exists: evenly space lines at 2.5s cadence.
    if not asr_words:
        out = []
        t = 0.0
        for line in raw_lines:
            toks = line.split()
            dur = max(1.0, len(toks) * 0.35)
            step = dur / max(1, len(toks))
            w_entries = [
                {"t0": round(t + i * step, 3), "t1": round(t + (i + 1) * step, 3), "w": tok}
                for i, tok in enumerate(toks)
            ]
            out.append(
                {
                    "t0": round(t, 2),
                    "t1": round(t + dur, 2),
                    "text": line,
                    "asr_text": "",
                    "words": w_entries,
                    "locked": True,
                    "aligned": True,
                    "agree": 1.0,
                }
            )
            t += dur + 0.4
        return out

    n = len(ref_words)
    m = len(asr_words)
    gap_ref = -1.2
    gap_asr = -0.8
    dp = [[0.0] * (m + 1) for _ in range(n + 1)]
    bt = [[0] * (m + 1) for _ in range(n + 1)]  # 1=diag, 2=up(ref gap), 3=left(asr skip)
    for i in range(1, n + 1):
        dp[i][0] = i * gap_ref
        bt[i][0] = 2
    for j in range(1, m + 1):
        dp[0][j] = j * gap_asr
        bt[0][j] = 3

    for i in range(1, n + 1):
        rn = ref_words[i - 1]["norm"]
        row_dp = dp[i]
        prev_dp = dp[i - 1]
        row_bt = bt[i]
        for j in range(1, m + 1):
            sc_diag = prev_dp[j - 1] + _word_match_score(rn, asr_words[j - 1]["norm"])
            sc_up = prev_dp[j] + gap_ref
            sc_left = row_dp[j - 1] + gap_asr
            if sc_diag >= sc_up and sc_diag >= sc_left:
                row_dp[j] = sc_diag
                row_bt[j] = 1
            elif sc_up >= sc_left:
                row_dp[j] = sc_up
                row_bt[j] = 2
            else:
                row_dp[j] = sc_left
                row_bt[j] = 3

    matched_asr: list[int | None] = [None] * n
    i, j = n, m
    while i > 0 or j > 0:
        move = bt[i][j]
        if move == 1 and i > 0 and j > 0:
            rn = ref_words[i - 1]["norm"]
            an = asr_words[j - 1]["norm"]
            if rn and an and (rn == an or SequenceMatcher(None, rn, an).ratio() >= 0.55):
                matched_asr[i - 1] = j - 1
            i -= 1
            j -= 1
        elif move == 2 and i > 0:
            i -= 1
        else:
            j -= 1

    # Assign anchored timestamps and interpolate unaligned gaps monotonically.
    min_t = asr_words[0]["t0"]
    max_t = max(w["t1"] for w in asr_words)
    anchors = [idx for idx, aj in enumerate(matched_asr) if aj is not None]
    word_times: list[tuple[float, float]] = [(0.0, 0.0)] * n

    if not anchors:
        span = max(0.5, max_t - min_t)
        step = span / n
        for idx in range(n):
            word_times[idx] = (min_t + idx * step, min_t + (idx + 1) * step)
    else:
        for idx in anchors:
            aw = asr_words[matched_asr[idx]]
            word_times[idx] = (aw["t0"], max(aw["t0"] + 0.04, aw["t1"]))
        # Leading unaligned words
        first_a = anchors[0]
        if first_a > 0:
            end_t = word_times[first_a][0]
            start_t = max(0.0, min(min_t, end_t - first_a * 0.35))
            step = max(0.02, (end_t - start_t) / first_a)
            for idx in range(first_a):
                word_times[idx] = (start_t + idx * step, start_t + (idx + 1) * step)
        # Interior gaps
        for k in range(len(anchors) - 1):
            a0, a1 = anchors[k], anchors[k + 1]
            gap_n = a1 - a0 - 1
            if gap_n <= 0:
                continue
            g_start = word_times[a0][1]
            g_end = max(g_start + gap_n * 0.04, word_times[a1][0])
            step = (g_end - g_start) / gap_n
            for off in range(gap_n):
                idx = a0 + 1 + off
                word_times[idx] = (g_start + off * step, g_start + (off + 1) * step)
        # Trailing unaligned words
        last_a = anchors[-1]
        trail_n = n - 1 - last_a
        if trail_n > 0:
            t_start = word_times[last_a][1]
            t_end = max(max_t, t_start + trail_n * 0.35)
            step = max(0.04, (t_end - t_start) / trail_n)
            for off in range(trail_n):
                idx = last_a + 1 + off
                word_times[idx] = (t_start + off * step, t_start + (off + 1) * step)

    # Enforce strict monotonic, non-overlapping timestamps so exporters never clip or drop lines.
    cursor = 0.0
    for idx in range(n):
        t0, t1 = word_times[idx]
        t0 = max(cursor, t0)
        t1 = max(t0 + 0.02, t1)
        word_times[idx] = (round(t0, 3), round(t1, 3))
        cursor = round(t1, 3)

    # Regroup back into artist lines and capture overlapping ASR text for correction-diff tracking.
    by_line: list[list[int]] = [[] for _ in raw_lines]
    for idx, rw in enumerate(ref_words):
        by_line[rw["line_idx"]].append(idx)

    aligned_segs = []
    for line_idx, line in enumerate(raw_lines):
        idxs = by_line[line_idx]
        if not idxs:
            continue
        w_entries = [
            {"t0": word_times[idx][0], "t1": word_times[idx][1], "w": ref_words[idx]["raw"]}
            for idx in idxs
        ]
        lt0 = round(w_entries[0]["t0"], 2)
        lt1 = round(max(w_entries[-1]["t1"], lt0 + 0.1), 2)
        overlap_asr = [
            w["raw"]
            for w in asr_words
            if overlap(lt0, lt1, w["t0"], w["t1"]) > 0.01
        ]
        aligned_segs.append(
            {
                "t0": lt0,
                "t1": lt1,
                "text": line,
                "asr_text": " ".join(overlap_asr),
                "words": w_entries,
                "locked": True,
                "aligned": True,
                "agree": 1.0,
            }
        )
    return aligned_segs


def token_error_rate(reference: str, hypothesis: str) -> float:
    ref = norm(reference).split()
    hyp = norm(hypothesis).split()
    if not ref:
        return 0.0 if not hyp else 1.0
    m = SequenceMatcher(None, ref, hyp)
    matched = sum(b.size for b in m.get_matching_blocks())
    edits = max(len(ref), len(hyp)) - matched
    return round(min(1.0, edits / len(ref)), 4)


def build_correction_diffs(
    state: dict,
    *,
    consent_id: str = "",
    track_id: str = "",
) -> list[dict]:
    """Collect opt-in human-corrected / forced-aligned segments vs raw ASR hypothesis."""
    now = _dt.datetime.now(_dt.timezone.utc).isoformat()
    tid = track_id or slug_part(
        f"{state.get('artist', '')}_{state.get('name', '')}"
    ) or "unknown"
    diffs = []
    for seg in state.get("segments") or []:
        if not seg.get("locked"):
            continue
        corrected = (seg.get("text") or "").strip()
        asr_raw = (seg.get("asr_text") or "").strip()
        changed = bool(asr_raw) and norm(asr_raw) != norm(corrected)
        if not (changed or seg.get("edited") or seg.get("aligned")):
            continue
        source = (
            "forced_align"
            if seg.get("aligned")
            else ("manual_edit" if seg.get("edited") or changed else "verified")
        )
        diffs.append(
            {
                "schema": "lyrics-correction-v1",
                "exported_at": now,
                "track_id": tid,
                "artist": state.get("artist") or "",
                "album": state.get("album") or "",
                "name": state.get("name") or "",
                "language": state.get("language") or "en",
                "t0": round(float(seg["t0"]), 3),
                "t1": round(float(seg["t1"]), 3),
                "asr_text": asr_raw,
                "corrected_text": corrected,
                "words": seg.get("words") or [],
                "wer_proxy": token_error_rate(corrected, asr_raw) if asr_raw else None,
                "source": source,
                "consent_id": consent_id or "local-operator-opt-in",
            }
        )
    return diffs


def export_correction_diffs(
    state: dict,
    out_jsonl: Path,
    *,
    consent_id: str = "",
    track_id: str = "",
    audio_slices_dir: Path | None = None,
) -> list[dict]:
    records = build_correction_diffs(state, consent_id=consent_id, track_id=track_id)
    out_jsonl.parent.mkdir(parents=True, exist_ok=True)
    wav_raw = str(state.get("wav") or "").strip()
    if audio_slices_dir is not None and wav_raw and Path(wav_raw).is_file():
        wav_src = Path(wav_raw)
        audio_slices_dir.mkdir(parents=True, exist_ok=True)
        for idx, rec in enumerate(records):
            slice_name = f"{rec['track_id']}_{idx:04d}_{rec['t0']:.2f}-{rec['t1']:.2f}.wav"
            dst = audio_slices_dir / slice_name
            slice_wav(wav_src, dst, max(0.0, rec["t0"] - 0.1), rec["t1"] + 0.1)
            rec["audio_slice"] = slice_name
    lines = [json.dumps(r, ensure_ascii=False, allow_nan=False) for r in records]
    out_jsonl.write_text("\n".join(lines) + ("\n" if lines else ""), encoding="utf-8")
    return records


def write_plain(path: Path, segs):
    lines = []
    last_t1 = None
    for s in segs:
        if is_hum(s.get("text") or ""):
            continue
        if last_t1 is not None and s["t0"] - last_t1 >= 2.8:
            lines.append("")
        lines.append(s["text"])
        last_t1 = s["t1"]
    path.write_text("\n".join(lines) + ("\n" if lines else ""), encoding="utf-8")


def fmt_song(wav_t, preroll) -> str:
    t = max(0.0, float(wav_t) - float(preroll or 0.0))
    whole = int(round(t))
    return f"{whole // 60}:{whole % 60:02d}"


def timing_note_lines(locked, fresh, preroll, min_shift=0.5):
    """Suggest a song-clock move. Do not change the locked line."""
    notes = []
    for i, s in enumerate(locked, start=1):
        best = None
        best_rank = -1.0
        for f in fresh:
            score = max(similar(s["text"], f["text"]), contain_ratio(s["text"], f["text"]))
            if score < 0.72:
                continue
            dist = abs(float(f["t0"]) - float(s["t0"]))
            rank = score - min(dist, 40.0) * 0.008
            if rank > best_rank:
                best_rank = rank
                best = f
        if not best:
            continue
        if abs(float(best["t0"]) - float(s["t0"])) < min_shift:
            continue
        want = fmt_song(best["t0"], preroll)
        have = fmt_song(s["t0"], preroll)
        if want == have:
            continue
        notes.append(f"line {i} should be at {want} not {have}")
    return notes


def write_md(path: Path, name: str, segs, timing_notes=None):
    locked = [s for s in segs if s["locked"]]
    draft = [s for s in segs if not s["locked"]]
    notes = [n for n in (timing_notes or []) if n]
    lines = [
        f"# {name}",
        f"# locked={len(locked)} draft={len(draft)}  (redo only DRAFT; locked is never overwritten)",
        "# times below are wav clock; lyrics.srt subtracts preroll for YouTube",
        "",
        "## LOCKED",
        "",
    ]
    if not locked:
        lines.append("_(none yet)_")
        lines.append("")
    for s in locked:
        lines.append(f"[{s['t0']:7.1f} -> {s['t1']:7.1f}] {s['text']}")
    lines += ["", "## DRAFT", ""]
    if notes:
        lines.append("_(song clock — locked lines were not moved)_")
        lines.append("")
        lines.extend(notes)
        lines.append("")
    if not draft and not notes:
        lines.append("_(empty — all locked)_")
        lines.append("")
    for s in draft:
        lines.append(f"[{s['t0']:7.1f} -> {s['t1']:7.1f}] {s['text']}  {{agree={s['agree']:.2f}}}")
    path.write_text("\n".join(lines) + "\n", encoding="utf-8")


def load_state(st: Path):
    return json.loads(st.read_text(encoding="utf-8"))


def save_state(st: Path, state):
    state["segments"] = sorted(state["segments"], key=lambda s: (float(s["t0"]), float(s["t1"])))
    serialized = json.dumps(state, indent=2, allow_nan=False)
    segs = state["segments"]
    song = state.get("song_seconds")
    preroll = state.get("preroll_seconds") or 0.0
    title = state.get("name") or ""
    artist = state.get("artist") or ""
    album = state.get("album") or ""
    lang = state.get("language") or "en"
    # Render before writing state.json so any validation error leaves disk untouched.
    srt_text = render_srt(segs, song=song, preroll=preroll)
    lrc_text = render_lrc(segs, title=title, artist=artist, album=album, song=song, preroll=preroll, enhanced=False)
    elrc_text = render_lrc(segs, title=title, artist=artist, album=album, song=song, preroll=preroll, enhanced=True)
    ttml_text = render_ttml(segs, title=title, artist=artist, language=lang, song=song, preroll=preroll)

    tmp_st = st.with_name(f".{st.name}.tmp")
    tmp_st.write_text(serialized, encoding="utf-8")
    os.replace(tmp_st, st)
    write_md(st.with_name("lyrics.md"), title, segs, state.get("timing_notes") or [])
    st.with_name("lyrics.srt").write_text(srt_text, encoding="utf-8")
    st.with_name("lyrics.lrc").write_text(lrc_text, encoding="utf-8")
    st.with_name("lyrics.elrc").write_text(elrc_text, encoding="utf-8")
    st.with_name("lyrics.ttml").write_text(ttml_text, encoding="utf-8")
    write_plain(st.with_name("lyrics.txt"), segs)


def main():
    global FFMPEG, MODEL, ROOT
    ap = argparse.ArgumentParser()
    ap.add_argument("--name", required=True)
    ap.add_argument("--artist", default="")
    ap.add_argument("--album", default="")
    ap.add_argument("--path")
    ap.add_argument("--record", default="0")
    ap.add_argument("--language", default="en")
    ap.add_argument("--hint", default="")
    ap.add_argument("--threads", type=int, default=20)
    ap.add_argument("--lock", default="")
    ap.add_argument("--unlock", default="")
    ap.add_argument("--rewrite", default="")
    ap.add_argument("--drop", default="")
    ap.add_argument("--insert", default="")
    ap.add_argument("--snap-first", type=float, default=0)
    ap.add_argument("--song", default="")
    ap.add_argument("--preroll", type=float, default=None)
    ap.add_argument("--accept-draft", action="store_true")
    ap.add_argument("--force", action="store_true")
    ap.add_argument("--redo-unlocked", action="store_true")
    ap.add_argument("--recheck", action="store_true")
    ap.add_argument("--skip-demucs", action="store_true")
    ap.add_argument("--align-lyrics", default="", help="Path to plain-text known lyrics to force-align against vocal timestamps")
    ap.add_argument("--export-diffs", default="", help="Opt-in path to write human-correction diff JSONL for training")
    ap.add_argument("--export-audio-slices", default="", help="Optional directory for sliced vocal WAV clips paired with --export-diffs")
    ap.add_argument("--consent-id", default="", help="Explicit consent identifier stored in opt-in diff exports")
    ap.add_argument("--root", default="", help="Override lyrics storage root directory (default: LYRICS_ROOT or C:\\nvme\\stt\\lyrics)")
    ap.add_argument("--model", default="", help="Override Whisper model path or HuggingFace repo id")
    ap.add_argument("--ffmpeg", default="", help="Override ffmpeg executable path")
    ap.add_argument("--device", default=os.environ.get("LYRICS_DEVICE", "cpu"))
    ap.add_argument("--compute-type", default=os.environ.get("LYRICS_COMPUTE_TYPE", "int8"))
    ap.add_argument("--ignore-pattern", default="", help="Optional regex for prompt-leak lines to ignore")
    ap.add_argument("--no-word-timestamps", action="store_true", help="Disable Whisper word-level timestamps")
    ap.add_argument("--track-dir", default="", help="Target an exact track folder without deriving path from --name")
    ap.add_argument("--sync-words", action="store_true", help="Upgrade existing track lyrics with fresh word-level timestamps while preserving locked lines")
    ap.add_argument("--capture-process", default="", help="Isolate WASAPI loopback capture to this process name (e.g. ShairportQt.exe)")
    ap.add_argument("--capture-pid", type=int, default=0, help="Isolate WASAPI loopback capture to this PID")
    args = ap.parse_args()

    if args.ffmpeg:
        FFMPEG = args.ffmpeg
    if args.model:
        MODEL = args.model
    if args.root:
        ROOT = Path(args.root)
    use_word_ts = not args.no_word_timestamps

    work = Path(args.track_dir) if args.track_dir else work_dir(args.artist, args.album, args.name, root=ROOT)
    work.mkdir(parents=True, exist_ok=True)
    mix = work / "mix.wav"
    wav = work / "vocals.wav"
    stpath = work / "state.json"
    rec = parse_song(args.record) or 0.0
    new_take = rec > 0 or bool(args.path)
    blocked = refuse_overwrite(stpath, new_take, args.force)
    if blocked:
        raise SystemExit(blocked)

    if rec > 0:
        record_loopback(mix, rec, process=args.capture_process, pid=args.capture_pid)
    elif args.path:
        src_p = Path(args.path)
        if not mix.exists() or src_p.resolve() != mix.resolve():
            subprocess.check_call(
                [
                    FFMPEG,
                    "-y",
                    "-hide_banner",
                    "-loglevel",
                    "error",
                    "-i",
                    str(src_p),
                    "-ar",
                    "48000",
                    "-c:a",
                    "pcm_s16le",
                    str(mix),
                ]
            )
    has_edit = bool(
        args.lock
        or args.unlock
        or args.accept_draft
        or args.rewrite
        or args.drop
        or args.insert
        or args.snap_first
        or args.song
        or args.preroll is not None
        or args.align_lyrics
        or args.export_diffs
    )
    # --song / --align-lyrics / --export-diffs operate on existing state without re-running Whisper.
    pure_edit = (
        has_edit
        and rec <= 0
        and not args.path
        and not args.force
        and not args.redo_unlocked
        and not args.sync_words
        and stpath.exists()
    )
    if not (wav.exists() or mix.exists()) and not pure_edit:
        raise SystemExit("pass --path or --record seconds")

    if not pure_edit:
        if args.skip_demucs:
            if not wav.exists():
                to_16k_wav(mix, wav)
            print("skip demucs, whisper on mix->16k", flush=True)
        elif mix.exists() and (rec > 0 or args.path or not wav.exists()):
            try:
                separate_vocals(mix, wav, device=args.device)
            except Exception as e:
                print(f"htdemucs failed ({e}); falling back to mix", flush=True)
                to_16k_wav(mix, wav)
        if not wav.exists() and mix.exists():
            print(f"vocals missing after demucs; 16k from mix -> {wav}", flush=True)
            to_16k_wav(mix, wav)

    if pure_edit:
        state = load_state(stpath)
        if args.align_lyrics:
            known = Path(args.align_lyrics).read_text(encoding="utf-8")
            asr_basis = state.get("pass_a") or state.get("segments") or []
            state["segments"] = align_known_lyrics(known, asr_basis)
            state["aligned_source"] = str(Path(args.align_lyrics))
        if args.drop:
            state["segments"] = drop_ranges(state["segments"], parse_ranges(args.drop))
        if args.insert:
            state["segments"] = insert_lines(state["segments"], args.insert)
        if args.rewrite:
            apply_rewrite(state["segments"], args.rewrite)
        if args.snap_first:
            snap_first(state["segments"], args.snap_first)
        if args.accept_draft:
            for s in state["segments"]:
                s["locked"] = True
                s["agree"] = max(float(s.get("agree") or 0), 1.0)
        if args.lock:
            apply_locks(state["segments"], parse_ranges(args.lock), True)
        if args.unlock:
            apply_locks(state["segments"], parse_ranges(args.unlock), False)
        state["name"] = args.name
        state["wav"] = str(wav)
        state["mix"] = str(mix)
        if args.artist:
            state["artist"] = args.artist
        if args.album:
            state["album"] = args.album
        if args.song:
            state["song_seconds"] = parse_song(args.song)
        if args.preroll is not None:
            state["preroll_seconds"] = args.preroll
        elif "preroll_seconds" not in state:
            pr = detect_preroll(mix)
            state["preroll_seconds"] = pr
            print(f"preroll {pr:.2f}s (leading silence on mix)", flush=True)
        save_state(stpath, state)
        if args.export_diffs:
            slices_dir = Path(args.export_audio_slices) if args.export_audio_slices else None
            recs = export_correction_diffs(
                state,
                Path(args.export_diffs),
                consent_id=args.consent_id,
                audio_slices_dir=slices_dir,
            )
            print(f"exported {len(recs)} opt-in correction diff(s) -> {args.export_diffs}")
        print(f"locks updated -> {work / 'lyrics.md'}")
        print(f"synced lrc   -> {work / 'lyrics.lrc'} (+ .elrc / .ttml)")
        print(f"youtube srt  -> {work / 'lyrics.srt'}")
        print(f"plain text   -> {work / 'lyrics.txt'}")
        return

    args.check_times = False
    if args.recheck:
        if not stpath.exists():
            raise SystemExit("no lyrics yet for this track; record first")
        prev = load_state(stpath)
        prev_segs = prev.get("segments") or []
        if not prev_segs:
            raise SystemExit("no segments yet; record first")
        n_draft = sum(1 for s in prev_segs if not s.get("locked"))
        if n_draft:
            args.redo_unlocked = True
            print(f"recheck: {n_draft} draft, re-running whisper", flush=True)
        else:
            args.check_times = True
            print("recheck: all locked, checking timestamps", flush=True)

    if (
        stpath.exists()
        and rec <= 0
        and not args.path
        and not args.force
        and not args.redo_unlocked
        and not args.check_times
        and not args.sync_words
    ):
        state = load_state(stpath)
        if state.get("pass_a") and state.get("pass_b"):
            print("rematch saved A/B (pass --force to re-transcribe)", flush=True)
            old_locked = [s for s in state["segments"] if s.get("locked")]
            segs = merge_passes(state["pass_a"], state["pass_b"])
            segs = preserve_locks(segs, old_locked)
            state["segments"] = segs
            state.pop("timing_notes", None)
            save_state(stpath, state)
            nlock = sum(1 for s in segs if s["locked"])
            print(f"DONE locked={nlock}/{len(segs)} (rematch) -> {work / 'lyrics.md'}")
            return
        print(
            "state exists; refusing to wipe. --force re-transcribe, --accept-draft, --lock, --rewrite",
            flush=True,
        )
        return

    os.environ["OMP_NUM_THREADS"] = str(args.threads)
    os.environ["MKL_NUM_THREADS"] = str(args.threads)
    if str(args.device or "").lower().startswith("cuda"):
        _register_cuda12_dll_dirs()
    from faster_whisper import WhisperModel

    print(f"load faster-whisper {args.device} {args.compute_type}", flush=True)
    t0 = time.time()
    model = WhisperModel(
        MODEL,
        device=args.device,
        compute_type=args.compute_type,
        cpu_threads=args.threads,
    )
    print(f"loaded {time.time()-t0:.1f}s", flush=True)

    hint = args.hint or ""

    if args.sync_words and stpath.exists():
        state = load_state(stpath)
        prev_segs = state.get("segments") or []
        if prev_segs:
            if not wav.exists() and mix.exists():
                to_16k_wav(mix, wav)
            if not wav.exists():
                raise SystemExit("no vocals.wav or mix.wav for --sync-words")
            t_sw = time.time()
            print(f"sync-words pass ({args.device} {args.compute_type})", flush=True)
            fresh, _info = transcribe(
                model, wav, args.language, hint, 5, 0.0, False,
                word_timestamps=True, ignore_pattern=args.ignore_pattern,
            )
            print(f"  word pass {len(fresh)} lines in {time.time() - t_sw:.1f}s", flush=True)
            known_text = "\n".join(str(s.get("text") or "").strip() for s in prev_segs if str(s.get("text") or "").strip())
            aligned = align_known_lyrics(known_text, fresh)
            if len(aligned) == len(prev_segs):
                for idx, seg in enumerate(aligned):
                    seg["locked"] = bool(prev_segs[idx].get("locked", True))
                    if prev_segs[idx].get("asr_text") is not None:
                        seg["asr_text"] = prev_segs[idx]["asr_text"]
                    if prev_segs[idx].get("edited"):
                        seg["edited"] = True
            state["pass_a"] = fresh
            state["segments"] = aligned
            if "preroll_seconds" not in state and mix.exists():
                state["preroll_seconds"] = detect_preroll(mix)
            save_state(stpath, state)
            nwords = sum(len(s.get("words") or []) for s in aligned)
            print(f"DONE sync-words lines={len(aligned)} words={nwords} -> {work / 'lyrics.elrc'}", flush=True)
            return

    if args.check_times:
        if not wav.exists() and mix.exists():
            to_16k_wav(mix, wav)
        if not wav.exists():
            raise SystemExit("no vocals.wav or mix.wav to check")
        state = load_state(stpath)
        locked = [s for s in state["segments"] if s.get("locked")]
        print("pass A timing check", flush=True)
        fresh, _info = transcribe(
            model, wav, args.language, hint, 1, 0.0, False,
            word_timestamps=use_word_ts, ignore_pattern=args.ignore_pattern,
        )
        notes = timing_note_lines(locked, fresh, state.get("preroll_seconds") or 0.0)
        state["timing_notes"] = notes
        save_state(stpath, state)
        print(f"DONE timing notes={len(notes)} -> {work / 'lyrics.md'}")
        return

    if args.redo_unlocked:
        state = load_state(stpath)
        segs = state["segments"]
        unlocked = [s for s in segs if not s["locked"]]
        if not unlocked:
            print("nothing unlocked")
            return
        # merge adjacent unlocked into clips
        groups = []
        cur = dict(unlocked[0])
        for s in unlocked[1:]:
            if s["t0"] <= cur["t1"] + 0.8:
                cur["t1"] = max(cur["t1"], s["t1"])
            else:
                groups.append(cur)
                cur = dict(s)
        groups.append(cur)
        new_unlocked = []
        for g in groups:
            clip = work / f"redo-{g['t0']:.1f}-{g['t1']:.1f}.wav"
            pad0 = max(0.0, g["t0"] - 0.25)
            slice_wav(wav if wav.exists() else mix, clip, pad0, g["t1"] + 0.25)
            print(f"redo {g['t0']:.1f}-{g['t1']:.1f}", flush=True)
            a, _ = transcribe(
                model, clip, args.language, hint, 1, 0.0, False,
                word_timestamps=use_word_ts, ignore_pattern=args.ignore_pattern,
            )
            b, _ = transcribe(
                model, clip, args.language, hint, 5, 0.0, False,
                word_timestamps=use_word_ts, ignore_pattern=args.ignore_pattern,
            )
            merged = merge_passes(a, b)
            for m in merged:
                m["t0"] = round(m["t0"] + pad0, 2)
                m["t1"] = round(m["t1"] + pad0, 2)
                if m.get("words"):
                    for w in m["words"]:
                        w["t0"] = round(float(w["t0"]) + pad0, 3)
                        w["t1"] = round(float(w["t1"]) + pad0, 3)
            new_unlocked.extend(merged)
        locked = [s for s in segs if s["locked"]]
        state["segments"] = sorted(locked + new_unlocked, key=lambda s: s["t0"])
        state.pop("timing_notes", None)
        save_state(stpath, state)
        nlock = sum(1 for s in state["segments"] if s["locked"])
        print(f"DONE locked={nlock}/{len(state['segments'])} -> {work / 'lyrics.md'}")
        return

    old_locked = []
    # A new recording has a new clock. Do not stamp the previous take's
    # locked sentences onto it.
    if stpath.exists() and not new_take:
        try:
            old_locked = [s for s in load_state(stpath)["segments"] if s.get("locked")]
        except Exception:
            old_locked = []

    # Pass B must stay temperature 0. Any temperature above 0 forces beam_size=1
    # inside faster-whisper, and condition_on_previous_text makes sung lines repeat
    # until the chunk is rejected. That is how pass B came back empty.
    t_pass = time.time()
    print("pass A", flush=True)
    a, info = transcribe(
        model, wav, args.language, hint, 1, 0.0, False,
        word_timestamps=use_word_ts, ignore_pattern=args.ignore_pattern,
    )
    print(f"  pass A {len(a)} lines in {time.time() - t_pass:.0f}s", flush=True)
    t_pass = time.time()
    print("pass B", flush=True)
    b, _ = transcribe(
        model, wav, args.language, hint, 5, 0.0, False,
        word_timestamps=use_word_ts, ignore_pattern=args.ignore_pattern,
    )
    print(f"  pass B {len(b)} lines in {time.time() - t_pass:.0f}s", flush=True)
    if not b:
        print("pass B empty, retry beam 5", flush=True)
        t_pass = time.time()
        b, _ = transcribe(
            model, wav, args.language, hint, 5, 0.0, False,
            word_timestamps=use_word_ts, ignore_pattern=args.ignore_pattern,
        )
        print(f"  pass B retry {len(b)} lines in {time.time() - t_pass:.0f}s", flush=True)
    segs = preserve_locks(merge_passes(a, b), old_locked)
    if args.align_lyrics:
        known = Path(args.align_lyrics).read_text(encoding="utf-8")
        segs = align_known_lyrics(known, a or segs)
    state = {
        "name": args.name,
        "artist": args.artist,
        "album": args.album,
        "wav": str(wav),
        "mix": str(mix),
        "language": args.language,
        "hint": hint,
        "lang_prob": getattr(info, "language_probability", None),
        "pass_a": a,
        "pass_b": b,
        "segments": segs,
    }
    if args.align_lyrics:
        state["aligned_source"] = str(Path(args.align_lyrics))
    if args.song:
        state["song_seconds"] = parse_song(args.song)
    if args.preroll is not None:
        state["preroll_seconds"] = args.preroll
    elif mix.exists():
        state["preroll_seconds"] = detect_preroll(mix)
        print(f"preroll {state['preroll_seconds']:.2f}s (leading silence on mix)", flush=True)
    save_state(stpath, state)
    if args.export_diffs:
        slices_dir = Path(args.export_audio_slices) if args.export_audio_slices else None
        recs = export_correction_diffs(
            state,
            Path(args.export_diffs),
            consent_id=args.consent_id,
            audio_slices_dir=slices_dir,
        )
        print(f"exported {len(recs)} opt-in correction diff(s) -> {args.export_diffs}")
    nlock = sum(1 for s in segs if s["locked"])
    print(f"DONE locked={nlock}/{len(segs)} lang={info.language} -> {work / 'lyrics.md'}")
    print(f"synced lrc   -> {work / 'lyrics.lrc'} (+ .elrc / .ttml)")
    print(f"youtube srt  -> {work / 'lyrics.srt'}")


if __name__ == "__main__":
    main()
