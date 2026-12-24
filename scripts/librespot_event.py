"""librespot --onevent hook: records live track metadata (title, artist, album, duration) atomically."""
from __future__ import annotations

import json
import os
import time
from pathlib import Path

OUT_FILE = Path(os.environ.get("LYRICS_ROOT", r"C:\nvme\stt\lyrics")) / "librespot-now.json"


ACTIVE_EVENTS = {"track_changed", "playing", "paused", "stopped", "end_of_track"}


def main() -> None:
    ev = os.environ.get("PLAYER_EVENT", "").strip().lower()
    # Ignore 'preloading' (fires ~29s before track end with the NEXT track's ID),
    # 'volume_set', 'seeked', 'loading', etc. so they never cause early splits.
    if ev not in ACTIVE_EVENTS:
        return
    prev = {}
    if OUT_FILE.is_file():
        try:
            prev = json.loads(OUT_FILE.read_text(encoding="utf-8"))
        except Exception:
            prev = {}
    data = {
        "event": ev,
        "updated_at": round(time.time(), 3),
        "track_id": os.environ.get("TRACK_ID") or prev.get("track_id") or "",
        "name": os.environ.get("NAME") or prev.get("name") or "",
        "artists": os.environ.get("ARTISTS") or prev.get("artists") or "",
        "album": os.environ.get("ALBUM") or prev.get("album") or "",
        "duration_ms": int(os.environ.get("DURATION_MS") or prev.get("duration_ms") or 0),
        "position_ms": int(os.environ.get("POSITION_MS") or 0),
    }
    OUT_FILE.parent.mkdir(parents=True, exist_ok=True)
    tmp = OUT_FILE.with_name(f"{OUT_FILE.name}.{os.getpid()}.tmp")
    try:
        tmp.write_text(json.dumps(data, indent=2, ensure_ascii=False), encoding="utf-8")
        for _ in range(8):
            try:
                os.replace(tmp, OUT_FILE)
                return
            except PermissionError:
                time.sleep(0.025)
        os.replace(tmp, OUT_FILE)
    finally:
        if tmp.exists():
            try:
                tmp.unlink()
            except OSError:
                pass


if __name__ == "__main__":
    main()
