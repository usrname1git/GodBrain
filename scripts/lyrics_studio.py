"""GodBrain Lyrics Sync Studio: zero-dependency dark-mode web editor & export API.

Serves a self-contained Old Glory dark-mode browser studio over existing
lyrics_loop.py track folders (state.json, mix.wav, vocals.wav):
  - Live karaoke line & word-level highlight synced to audio playback (mix or vocals)
  - Inline lyric editing, +/-0.1s timestamp nudging, lock/unlock, forced alignment
  - 1-click exports: LRC, Enhanced LRC (word-level), TTML (XML), SRT, Plain TXT
  - Strictly opt-in human-correction diff JSONL export for singing-ASR fine-tuning

Binds to 127.0.0.1 by default. Non-loopback bindings require --token / LYRICS_STUDIO_TOKEN.
"""
from __future__ import annotations

import argparse
import hmac
import json
import os
import re
import urllib.parse
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

import lyrics_loop as ll

MAX_JSON_BYTES = 2 * 1024 * 1024
RANGE_RE = re.compile(r"^bytes=(\d*)-(\d*)$")


def is_loopback_host(host: str) -> bool:
    return host in {"127.0.0.1", "localhost", "::1"}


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
  :root{--bg:#08101E;--panel:#0D182B;--panel2:#0A1424;--border:#2B497D;--ink:#F4F6F8;--muted:#9EB1CB;--crimson:#BF0A30;--crimson-hi:#DC1C43;--blue:#60A5FA;--ok:#2ECC71;--warn:#F59E0B}
  *{box-sizing:border-box}
  body{margin:0;background:var(--bg);color:var(--ink);font:14px/1.45 "Segoe UI",system-ui,sans-serif;border-top:4px solid var(--crimson);height:100vh;display:flex;flex-direction:column}
  header{display:flex;align-items:center;justify-content:space-between;padding:12px 20px;background:var(--panel);border-bottom:1px solid var(--border);gap:12px;flex-wrap:wrap}
  .brand{display:flex;align-items:center;gap:10px;font-weight:700;font-size:18px}
  .brand::before{content:"";width:4px;height:20px;background:var(--crimson-hi);border-radius:2px;display:inline-block}
  .toolbar{display:flex;gap:8px;flex-wrap:wrap;align-items:center}
  button,.btn{background:#111F38;color:var(--ink);border:1px solid #3C65A6;border-radius:6px;padding:6px 12px;font-size:12px;font-weight:600;cursor:pointer;text-decoration:none}
  button:hover,.btn:hover{background:#182C50;border-color:var(--crimson-hi)}
  button.primary{background:var(--crimson);border-color:#E0314B}
  button.primary:hover{background:var(--crimson-hi)}
  button.ok{background:#134E2E;border-color:var(--ok)}
  .layout{flex:1;display:grid;grid-template-columns:280px 1fr;min-height:0}
  aside{background:var(--panel2);border-right:1px solid var(--border);overflow-y:auto;padding:12px}
  .track{padding:10px;border:1px solid #1F355C;border-radius:6px;background:var(--panel);margin-bottom:8px;cursor:pointer}
  .track:hover,.track.active{border-color:var(--blue);background:#132340}
  .track .t-title{font-weight:700;font-size:13px}
  .track .t-meta{color:var(--muted);font-size:11px;margin-top:3px}
  main{display:flex;flex-direction:column;min-height:0;padding:16px;gap:12px;overflow:hidden}
  .player-card{background:var(--panel);border:1px solid var(--border);border-radius:8px;padding:12px 14px;display:flex;flex-direction:column;gap:10px}
  .player-row{display:flex;align-items:center;gap:10px;flex-wrap:wrap}
  audio{flex:1;min-width:240px;height:36px}
  .karaoke{min-height:46px;padding:10px 14px;border-radius:6px;background:#060D19;border:1px solid #1F355C;font-size:18px;font-weight:600;display:flex;flex-wrap:wrap;gap:6px;align-items:center}
  .karaoke .kw{color:var(--muted);transition:color .08s}
  .karaoke .kw.on{color:#FFFFFF;text-shadow:0 0 12px rgba(96,165,250,.8);border-bottom:2px solid var(--crimson-hi)}
  .seg-list{flex:1;overflow-y:auto;display:flex;flex-direction:column;gap:6px;padding-right:4px}
  .seg{display:grid;grid-template-columns:150px 1fr 180px;gap:8px;align-items:center;background:var(--panel);border:1px solid #1F355C;border-radius:6px;padding:8px 10px}
  .seg.now{border-color:var(--blue);background:#132340}
  .seg.locked{border-left:3px solid var(--ok)}
  .times{display:flex;gap:4px;align-items:center;font-family:Consolas,monospace;font-size:12px}
  .times input{width:62px;background:#060D19;color:var(--ink);border:1px solid #2B497D;border-radius:4px;padding:3px 5px;font-family:Consolas,monospace;font-size:12px}
  .seg input.txt{width:100%;background:#060D19;color:var(--ink);border:1px solid #2B497D;border-radius:4px;padding:6px 8px;font-size:13px}
  .seg .ops{display:flex;gap:4px;justify-content:flex-end}
  .drawer{background:var(--panel);border:1px solid var(--border);border-radius:8px;padding:12px;display:none;flex-direction:column;gap:8px}
  .drawer.open{display:flex}
  textarea{width:100%;min-height:110px;background:#060D19;color:var(--ink);border:1px solid var(--border);border-radius:6px;padding:8px;font-family:Consolas,monospace;font-size:12px}
  .status{font-size:12px;color:var(--blue)}
  @media(max-width:860px){.layout{grid-template-columns:1fr}.seg{grid-template-columns:1fr}}
</style>
</head>
<body>
<header>
  <div class="brand">GodBrain Lyrics Sync Studio</div>
  <div class="toolbar">
    <button id="btnAlignDrawer">Forced Align Lyrics</button>
    <button id="btnSave" class="primary">Save &amp; Rebuild Exports</button>
    <a id="dlLrc" class="btn" href="#">LRC</a>
    <a id="dlElrc" class="btn" href="#">eLRC (Word)</a>
    <a id="dlTtml" class="btn" href="#">TTML</a>
    <a id="dlSrt" class="btn" href="#">SRT</a>
    <a id="dlDiffs" class="btn" href="#">Opt-In Diffs JSONL</a>
  </div>
</header>
<div class="layout">
  <aside>
    <div style="color:var(--muted);font-size:11px;font-weight:700;letter-spacing:.06em;margin-bottom:8px">TRACKS</div>
    <div id="trackList"></div>
  </aside>
  <main>
    <div class="player-card">
      <div class="player-row">
        <strong id="curTitle">Select a track</strong>
        <span id="status" class="status"></span>
        <div style="margin-left:auto;display:flex;gap:6px">
          <button id="btnSrcMix">Full Mix</button>
          <button id="btnSrcVocals">Isolated Vocals</button>
        </div>
      </div>
      <div class="player-row">
        <audio id="player" controls preload="metadata"></audio>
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
<script>
let currentId = null;
let currentState = null;
let audioKind = "mix";
const player = document.getElementById("player");
const statusEl = document.getElementById("status");
const karaokeEl = document.getElementById("karaoke");
const segListEl = document.getElementById("segList");

function setStatus(msg){ statusEl.textContent = msg; }
function esc(s){ return String(s||"").replace(/[&<>"']/g, c => ({"&":"&amp;","<":"&lt;",">":"&gt;","\"":"&quot;","'":"&#39;"}[c])); }
function encId(id){ return id.split("/").map(encodeURIComponent).join("/"); }

async function loadTracks(){
  const res = await fetch("/api/tracks");
  const data = await res.json();
  const list = document.getElementById("trackList");
  list.innerHTML = "";
  for(const t of data.tracks){
    const div = document.createElement("div");
    div.className = "track" + (t.id === currentId ? " active" : "");
    div.innerHTML = `<div class="t-title">${esc(t.name)}</div><div class="t-meta">${esc(t.artist||"Unknown")} &middot; ${t.segments_locked}/${t.segments_total} locked${t.has_words?" &middot; word-sync":""}</div>`;
    div.onclick = () => selectTrack(t.id);
    list.appendChild(div);
  }
  if(!currentId && data.tracks.length > 0) selectTrack(data.tracks[0].id);
}

function updateDownloads(){
  if(!currentId) return;
  const eid = encId(currentId);
  document.getElementById("dlLrc").href = `/api/track/${eid}/export?fmt=lrc`;
  document.getElementById("dlElrc").href = `/api/track/${eid}/export?fmt=elrc`;
  document.getElementById("dlTtml").href = `/api/track/${eid}/export?fmt=ttml`;
  document.getElementById("dlSrt").href = `/api/track/${eid}/export?fmt=srt`;
  document.getElementById("dlDiffs").href = `/api/track/${eid}/export?fmt=diffs`;
}

async function selectTrack(id){
  currentId = id;
  const res = await fetch(`/api/track/${encId(id)}`);
  currentState = await res.json();
  document.getElementById("curTitle").textContent = (currentState.artist ? currentState.artist + " - " : "") + (currentState.name || id);
  updateDownloads();
  setAudioSource(audioKind);
  renderSegments();
  loadTracks();
  setStatus(`Loaded ${currentState.segments.length} segments`);
}

function setAudioSource(kind){
  audioKind = kind;
  if(!currentId) return;
  const t = player.currentTime || 0;
  player.src = `/api/track/${encId(currentId)}/audio?kind=${encodeURIComponent(kind)}`;
  player.onloadedmetadata = () => { if(t > 0 && t < player.duration) player.currentTime = t; };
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
        <input type="number" step="0.05" value="${Number(s.t0).toFixed(2)}" data-f="t0">
        <span>&ndash;</span>
        <input type="number" step="0.05" value="${Number(s.t1).toFixed(2)}" data-f="t1">
      </div>
      <input class="txt" type="text" value="${esc(s.text)}">
      <div class="ops">
        <button data-op="play">&#9654;</button>
        <button data-op="lock">${s.locked ? "Locked" : "Draft"}</button>
        <button data-op="del">&times;</button>
      </div>`;
    row.querySelector('[data-f="t0"]').onchange = e => { s.t0 = parseFloat(e.target.value)||0; };
    row.querySelector('[data-f="t1"]').onchange = e => { s.t1 = parseFloat(e.target.value)||0; };
    row.querySelector('.txt').onchange = e => {
      if(s.asr_text === undefined) s.asr_text = s.text;
      s.text = e.target.value;
      s.edited = true;
      s.locked = true;
      renderSegments();
    };
    row.querySelector('[data-op="play"]').onclick = () => { player.currentTime = Math.max(0, Number(s.t0)); player.play(); };
    row.querySelector('[data-op="lock"]').onclick = () => { s.locked = !s.locked; renderSegments(); };
    row.querySelector('[data-op="del"]').onclick = () => { currentState.segments.splice(idx, 1); renderSegments(); };
    segListEl.appendChild(row);
  });
}

player.ontimeupdate = () => {
  if(!currentState) return;
  const t = player.currentTime;
  let activeIdx = -1;
  for(let i = 0; i < currentState.segments.length; i++){
    const s = currentState.segments[i];
    if(t >= s.t0 && t <= s.t1){ activeIdx = i; break; }
  }
  for(const el of segListEl.children){
    el.classList.toggle("now", Number(el.dataset.idx) === activeIdx);
  }
  if(activeIdx < 0){
    karaokeEl.innerHTML = `<span class="kw">&hellip;</span>`;
    return;
  }
  const seg = currentState.segments[activeIdx];
  if(seg.words && seg.words.length){
    karaokeEl.innerHTML = seg.words.map(w => `<span class="kw${t >= w.t0 && t <= w.t1 + 0.08 ? " on" : ""}">${esc(w.w)}</span>`).join(" ");
  } else {
    karaokeEl.innerHTML = `<span class="kw on">${esc(seg.text)}</span>`;
  }
};

document.getElementById("btnSrcMix").onclick = () => setAudioSource("mix");
document.getElementById("btnSrcVocals").onclick = () => setAudioSource("vocals");
document.getElementById("btnAlignDrawer").onclick = () => document.getElementById("alignDrawer").classList.toggle("open");

document.getElementById("btnSave").onclick = async () => {
  if(!currentId || !currentState) return;
  const res = await fetch(`/api/track/${encId(currentId)}/save`, {
    method: "POST",
    headers: {"Content-Type": "application/json"},
    body: JSON.stringify({segments: currentState.segments})
  });
  const out = await res.json();
  if(!res.ok){ setStatus("Save failed: " + (out.error||res.status)); return; }
  currentState = out.state;
  renderSegments();
  setStatus("Saved & regenerated .lrc / .elrc / .ttml / .srt");
};

document.getElementById("btnDoAlign").onclick = async () => {
  if(!currentId) return;
  const known = document.getElementById("knownText").value;
  if(!known.trim()){ setStatus("Paste known lyrics first"); return; }
  const res = await fetch(`/api/track/${encId(currentId)}/align`, {
    method: "POST",
    headers: {"Content-Type": "application/json"},
    body: JSON.stringify({known_text: known})
  });
  const out = await res.json();
  if(!res.ok){ setStatus("Align failed: " + (out.error||res.status)); return; }
  currentState = out.state;
  renderSegments();
  document.getElementById("alignDrawer").classList.remove("open");
  setStatus(`Aligned ${currentState.segments.length} lines with word timestamps`);
};

loadTracks();
</script>
</body>
</html>
"""


def make_handler(root: Path, token: str = ""):
    class StudioHandler(BaseHTTPRequestHandler):
        def log_message(self, format, *args):  # noqa: A002
            return

        def _send_json(self, status: int, obj: dict):
            raw = json.dumps(obj, ensure_ascii=False).encode("utf-8")
            self.send_response(status)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)

        def _send_text(self, status: int, text: str, content_type: str, filename: str = ""):
            raw = text.encode("utf-8")
            self.send_response(status)
            self.send_header("Content-Type", content_type)
            self.send_header("Content-Length", str(len(raw)))
            if filename:
                self.send_header("Content-Disposition", f'attachment; filename="{filename}"')
            self.end_headers()
            self.wfile.write(raw)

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

        def _parse_track_route(self, path: str) -> tuple[str, str]:
            # /api/track/<id>[/<action>]
            rest = path[len("/api/track/") :]
            if rest.endswith("/save"):
                return urllib.parse.unquote(rest[: -len("/save")]), "save"
            if rest.endswith("/align"):
                return urllib.parse.unquote(rest[: -len("/align")]), "align"
            if rest.endswith("/export"):
                return urllib.parse.unquote(rest[: -len("/export")]), "export"
            if rest.endswith("/audio"):
                return urllib.parse.unquote(rest[: -len("/audio")]), "audio"
            return urllib.parse.unquote(rest), "get"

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
                if m:
                    s_str, e_str = m.group(1), m.group(2)
                    if s_str:
                        start = int(s_str)
                    if e_str:
                        end = min(size - 1, int(e_str))
                    if start >= size or end < start:
                        self.send_response(HTTPStatus.REQUESTED_RANGE_NOT_SATISFIABLE)
                        self.send_header("Content-Range", f"bytes */{size}")
                        self.end_headers()
                        return
                    partial = True
            length = end - start + 1
            self.send_response(HTTPStatus.PARTIAL_CONTENT if partial else HTTPStatus.OK)
            self.send_header("Content-Type", "audio/wav")
            self.send_header("Accept-Ranges", "bytes")
            self.send_header("Content-Length", str(length))
            if partial:
                self.send_header("Content-Range", f"bytes {start}-{end}/{size}")
            self.end_headers()
            with wav_path.open("rb") as f:
                f.seek(start)
                remaining = length
                while remaining > 0:
                    chunk = f.read(min(65536, remaining))
                    if not chunk:
                        break
                    self.wfile.write(chunk)
                    remaining -= len(chunk)

        def do_GET(self):  # noqa: N802
            parsed = urllib.parse.urlsplit(self.path)
            path = parsed.path
            qs = urllib.parse.parse_qs(parsed.query)

            if path == "/" or path == "/index.html":
                self._send_text(HTTPStatus.OK, STUDIO_HTML, "text/html; charset=utf-8")
                return
            if path == "/api/health":
                self._send_json(HTTPStatus.OK, {"ok": True, "root": str(root)})
                return
            if path == "/api/tracks":
                self._send_json(HTTPStatus.OK, {"tracks": list_tracks(root)})
                return
            if path.startswith("/api/track/"):
                tid, action = self._parse_track_route(path)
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
            if not path.startswith("/api/track/"):
                self._send_json(HTTPStatus.NOT_FOUND, {"error": "not found"})
                return
            tid, action = self._parse_track_route(path)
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
                for s in raw_segs:
                    if not isinstance(s, dict):
                        continue
                    t0 = round(max(0.0, float(s.get("t0", 0.0))), 2)
                    t1 = round(max(t0 + 0.05, float(s.get("t1", t0 + 0.5))), 2)
                    row = {
                        "t0": t0,
                        "t1": t1,
                        "text": str(s.get("text") or "").strip(),
                        "locked": bool(s.get("locked", False)),
                        "agree": round(float(s.get("agree", 1.0)), 3),
                    }
                    if s.get("asr_text") is not None:
                        row["asr_text"] = str(s.get("asr_text"))
                    if s.get("edited"):
                        row["edited"] = True
                    if s.get("aligned"):
                        row["aligned"] = True
                    if isinstance(s.get("words"), list):
                        row["words"] = [
                            {
                                "t0": round(float(w["t0"]), 3),
                                "t1": round(float(w["t1"]), 3),
                                "w": str(w["w"]),
                            }
                            for w in s["words"]
                            if isinstance(w, dict) and w.get("w")
                        ]
                    if row["text"]:
                        cleaned.append(row)
                state["segments"] = cleaned
                ll.save_state(stpath, state)
                self._send_json(HTTPStatus.OK, {"ok": True, "state": state})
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


def create_server(host: str, port: int, root: Path, token: str = "") -> ThreadingHTTPServer:
    if not is_loopback_host(host) and not token:
        raise SystemExit("Refuse: non-loopback --host requires --token or LYRICS_STUDIO_TOKEN")
    return ThreadingHTTPServer((host, port), make_handler(root, token=token))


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
