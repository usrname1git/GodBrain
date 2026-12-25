"""Offline unit & HTTP integration tests for lyrics_loop.py and lyrics_studio.py."""
from __future__ import annotations

import io
import json
import sys
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.parse
import urllib.request
import wave
import zipfile
from pathlib import Path
from xml.etree import ElementTree as ET

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))
import lyrics_loop as ll
import lyrics_studio as ls


def _sample_segments():
    return [
        {
            "t0": 1.5,
            "t1": 3.8,
            "text": "Hello darkness my old friend",
            "asr_text": "Hello darkness my old friend",
            "locked": True,
            "agree": 0.96,
            "words": [
                {"t0": 1.5, "t1": 1.9, "w": "Hello"},
                {"t0": 1.95, "t1": 2.4, "w": "darkness"},
                {"t0": 2.45, "t1": 2.7, "w": "my"},
                {"t0": 2.75, "t1": 3.1, "w": "old"},
                {"t0": 3.15, "t1": 3.8, "w": "friend"},
            ],
        },
        {
            "t0": 4.2,
            "t1": 6.6,
            "text": "I've come to talk with you & <sing>",
            "asr_text": "I come to walk with you",
            "locked": True,
            "edited": True,
            "agree": 1.0,
            "words": [
                {"t0": 4.2, "t1": 4.5, "w": "I've"},
                {"t0": 4.55, "t1": 4.9, "w": "come"},
                {"t0": 4.95, "t1": 5.2, "w": "to"},
                {"t0": 5.25, "t1": 5.6, "w": "talk"},
                {"t0": 5.65, "t1": 5.9, "w": "with"},
                {"t0": 5.95, "t1": 6.2, "w": "you"},
                {"t0": 6.22, "t1": 6.35, "w": "&"},
                {"t0": 6.36, "t1": 6.6, "w": "<sing>"},
            ],
        },
    ]


class LyricsLoopTests(unittest.TestCase):
    def test_lrc_and_enhanced_lrc_formatting_with_preroll(self):
        segs = _sample_segments()
        lrc = ll.render_lrc(segs, title="Test Song", artist="Autismo", album="LP1", preroll=0.5, enhanced=False)
        self.assertIn("[ar:Autismo]", lrc)
        self.assertIn("[ti:Test Song]", lrc)
        self.assertIn("[al:LP1]", lrc)
        self.assertIn("[00:01.00] Hello darkness my old friend", lrc)
        self.assertIn("[00:03.70] I've come to talk with you & <sing>", lrc)

        elrc = ll.render_lrc(segs, title="Test Song", artist="Autismo", preroll=0.5, enhanced=True)
        self.assertIn("<00:01.00> Hello <00:01.45> darkness", elrc)
        self.assertIn("<00:03.70> I've", elrc)

    def test_ttml_is_valid_xml_and_escapes_special_chars(self):
        segs = _sample_segments()
        xml_text = ll.render_ttml(segs, title="Rock & <Roll>", artist="A & B", language="en", preroll=0.5)
        root = ET.fromstring(xml_text)
        self.assertTrue(root.tag.endswith("}tt"))
        self.assertIn("Rock &amp; &lt;Roll&gt;", xml_text)
        self.assertIn("&lt;sing&gt;", xml_text)
        self.assertIn('begin="00:00:01.000"', xml_text)

    def test_merge_passes_and_rewrite_preserve_words_and_asr_text(self):
        pass_a = [
            {
                "t0": 2.0,
                "t1": 4.0,
                "text": "ride into the knight",
                "words": [
                    {"t0": 2.0, "t1": 2.5, "w": "ride"},
                    {"t0": 2.5, "t1": 3.0, "w": "into"},
                    {"t0": 3.0, "t1": 3.3, "w": "the"},
                    {"t0": 3.3, "t1": 4.0, "w": "knight"},
                ],
            }
        ]
        pass_b = [{"t0": 2.0, "t1": 4.0, "text": "ride into the knight"}]
        merged = ll.merge_passes(pass_a, pass_b)
        self.assertEqual(len(merged), 1)
        self.assertTrue(merged[0]["locked"])
        self.assertEqual(len(merged[0]["words"]), 4)
        self.assertEqual(merged[0]["asr_text"], "ride into the knight")

        ll.apply_rewrite(merged, "2.0-4.0:ride into the night")
        self.assertEqual(merged[0]["text"], "ride into the night")
        self.assertEqual(merged[0]["asr_text"], "ride into the knight")
        self.assertTrue(merged[0]["edited"])
        # Stale word timings from "knight" must be cleared so eLRC/TTML export the corrected text.
        self.assertNotIn("words", merged[0])
        self.assertIn("ride into the night", ll.render_lrc(merged, enhanced=True))
        self.assertNotIn("knight", ll.render_ttml(merged))

    def test_forced_alignment_never_drops_lines_on_overlapping_asr_words(self):
        asr = [
            {
                "t0": 1.0,
                "t1": 4.0,
                "text": "stay oh go",
                "words": [
                    {"t0": 1.0, "t1": 3.0, "w": "stay"},
                    {"t0": 2.0, "t1": 2.2, "w": "oh"},
                    {"t0": 3.5, "t1": 4.0, "w": "go"},
                ],
            }
        ]
        aligned = ll.align_known_lyrics("stay\noh\ngo\n", asr)
        self.assertEqual(len(aligned), 3)
        cues = ll._clipped_segments(aligned)
        self.assertEqual([c["text"] for c in cues], ["stay", "oh", "go"])
        for i in range(len(aligned) - 1):
            self.assertLessEqual(aligned[i]["t1"], aligned[i + 1]["t0"] + 0.01)

    def test_export_correction_diffs_skips_slicing_when_wav_empty(self):
        with tempfile.TemporaryDirectory() as tmp:
            out_jsonl = Path(tmp) / "diffs.jsonl"
            slices = Path(tmp) / "slices"
            state = {"name": "NoWav", "artist": "A", "wav": "", "segments": _sample_segments()}
            recs = ll.export_correction_diffs(state, out_jsonl, audio_slices_dir=slices)
            self.assertEqual(len(recs), 1)
            self.assertNotIn("audio_slice", recs[0])
            self.assertFalse(slices.exists())

    def test_forced_alignment_snaps_misheard_words_and_is_monotonic(self):
        asr = [
            {
                "t0": 1.0,
                "t1": 3.2,
                "text": "we are runnin thru the knight",
                "words": [
                    {"t0": 1.0, "t1": 1.2, "w": "we"},
                    {"t0": 1.25, "t1": 1.5, "w": "are"},
                    {"t0": 1.55, "t1": 2.0, "w": "runnin"},
                    {"t0": 2.05, "t1": 2.3, "w": "thru"},
                    {"t0": 2.35, "t1": 2.6, "w": "the"},
                    {"t0": 2.65, "t1": 3.2, "w": "knight"},
                ],
            },
            {
                "t0": 4.0,
                "t1": 6.0,
                "text": "never looking back again",
                "words": [
                    {"t0": 4.0, "t1": 4.5, "w": "never"},
                    {"t0": 4.55, "t1": 5.0, "w": "looking"},
                    {"t0": 5.05, "t1": 5.4, "w": "back"},
                    {"t0": 5.45, "t1": 6.0, "w": "again"},
                ],
            },
        ]
        known = "[Verse 1]\nWe are running through the night\n\n[Chorus]\nNever ever looking back again\n"
        aligned = ll.align_known_lyrics(known, asr)
        self.assertEqual(len(aligned), 2)
        self.assertEqual(aligned[0]["text"], "We are running through the night")
        self.assertEqual(aligned[1]["text"], "Never ever looking back again")
        self.assertTrue(all(s["locked"] and s["aligned"] for s in aligned))
        # Verify strict monotonic word timestamps across both lines
        all_words = [w for s in aligned for w in s["words"]]
        self.assertEqual(len(all_words), 11)
        prev_t0 = -1.0
        for w in all_words:
            self.assertGreaterEqual(w["t0"], prev_t0)
            self.assertGreater(w["t1"], w["t0"])
            prev_t0 = w["t0"]
        # Anchor sanity: line 1 starts near 1.0s, line 2 starts near 4.0s
        self.assertAlmostEqual(aligned[0]["t0"], 1.0, delta=0.15)
        self.assertAlmostEqual(aligned[1]["t0"], 4.0, delta=0.15)

    def test_opt_in_correction_diff_export_filters_only_changed_or_aligned(self):
        with tempfile.TemporaryDirectory() as tmp:
            out_jsonl = Path(tmp) / "diffs.jsonl"
            state = {
                "name": "Track X",
                "artist": "Bee & Autismo",
                "language": "en",
                "segments": _sample_segments(),
            }
            recs = ll.export_correction_diffs(state, out_jsonl, consent_id="artist-optin-001")
            # Segment 0 was unchanged ASR (locked, not edited/aligned); segment 1 was edited.
            self.assertEqual(len(recs), 1)
            self.assertEqual(recs[0]["schema"], "lyrics-correction-v1")
            self.assertEqual(recs[0]["consent_id"], "artist-optin-001")
            self.assertEqual(recs[0]["asr_text"], "I come to walk with you")
            self.assertEqual(recs[0]["corrected_text"], "I've come to talk with you & <sing>")
            self.assertGreater(recs[0]["wer_proxy"], 0.0)
            lines = out_jsonl.read_text(encoding="utf-8").strip().splitlines()
            self.assertEqual(len(lines), 1)

    def test_save_state_writes_all_formats_and_detect_preroll(self):
        with tempfile.TemporaryDirectory() as tmp:
            tdir = Path(tmp) / "artist" / "song"
            tdir.mkdir(parents=True)
            wav_path = tdir / "mix.wav"
            # 0.5s silence + 0.5s 440Hz tone
            sr = 16000
            silence = np.zeros(int(sr * 0.5), dtype=np.float32)
            t = np.linspace(0, 0.5, int(sr * 0.5), endpoint=False, dtype=np.float32)
            tone = 0.3 * np.sin(2 * np.pi * 440 * t)
            ll.write_wav_f32(wav_path, np.concatenate([silence, tone]), sr)
            pr = ll.detect_preroll(wav_path)
            self.assertAlmostEqual(pr, 0.5, delta=0.1)

            st = tdir / "state.json"
            state = {"name": "Song", "artist": "Artist", "language": "en", "preroll_seconds": pr, "segments": _sample_segments()}
            ll.save_state(st, state)
            for fname in ("state.json", "lyrics.md", "lyrics.srt", "lyrics.lrc", "lyrics.elrc", "lyrics.ttml", "lyrics.txt"):
                self.assertTrue((tdir / fname).is_file(), f"missing {fname}")
            # Locked lines prevent accidental overwrite without --force
            self.assertIsNotNone(ll.refuse_overwrite(st, new_take=True, force=False))
            self.assertIsNone(ll.refuse_overwrite(st, new_take=True, force=True))


class LyricsStudioServerTests(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.root = Path(self._tmp.name)
        tdir = self.root / "autismo" / "demo_track"
        tdir.mkdir(parents=True)
        # Write tiny valid mix.wav
        ll.write_wav_f32(tdir / "mix.wav", np.zeros(1600, dtype=np.float32), 16000)
        state = {
            "name": "Demo Track",
            "artist": "Autismo",
            "album": "Studio Test",
            "language": "en",
            "preroll_seconds": 0.0,
            "pass_a": _sample_segments(),
            "segments": _sample_segments(),
        }
        ll.save_state(tdir / "state.json", state)
        self.token = "secret-test-token"
        self.srv = ls.create_server("127.0.0.1", 0, self.root, token=self.token)
        self.port = self.srv.server_address[1]
        self.thread = threading.Thread(target=self.srv.serve_forever, daemon=True)
        self.thread.start()

    def tearDown(self):
        self.srv.shutdown()
        self.srv.server_close()
        self.thread.join(timeout=3)
        self._tmp.cleanup()

    def _req(self, path: str, method: str = "GET", body: dict | None = None, auth: bool = False, extra_headers: dict | None = None):
        url = f"http://127.0.0.1:{self.port}{path}"
        data = json.dumps(body).encode("utf-8") if body is not None else None
        headers = dict(extra_headers or {})
        if data is not None:
            headers["Content-Type"] = "application/json"
        if auth:
            headers["Authorization"] = f"Bearer {self.token}"
        req = urllib.request.Request(url, data=data, headers=headers, method=method)
        try:
            with urllib.request.urlopen(req, timeout=5) as resp:
                return resp.status, resp.read().decode("utf-8", errors="replace"), dict(resp.headers)
        except urllib.error.HTTPError as e:
            return e.code, e.read().decode("utf-8", errors="replace"), dict(e.headers)

    def test_tracks_export_align_save_auth_and_traversal_refusal(self):
        # /api/health stays open without leaking host root path
        c_h, b_h, _ = self._req("/api/health")
        self.assertEqual(c_h, 200)
        h_obj = json.loads(b_h)
        self.assertTrue(h_obj["auth_required"])
        self.assertNotIn("root", h_obj)

        # All other /api/* routes fail closed without bearer when token configured
        for protected in (
            "/api/tracks",
            "/api/track/autismo/demo_track",
            "/api/track/autismo/demo_track/export?fmt=lrc",
            "/api/track/autismo/demo_track/export?fmt=diffs",
            "/api/track/autismo/demo_track/audio?kind=mix",
        ):
            c_u, _, _ = self._req(protected)
            self.assertEqual(c_u, 401, protected)

        code, body, _ = self._req("/api/tracks", auth=True)
        self.assertEqual(code, 200)
        tracks = json.loads(body)["tracks"]
        self.assertEqual(len(tracks), 1)
        self.assertEqual(tracks[0]["id"], "autismo/demo_track")

        # Export LRC / eLRC / TTML / SRT / diffs with auth
        for fmt, needle in [
            ("lrc", "[00:01.50] Hello darkness"),
            ("elrc", "<00:01.50> Hello"),
            ("ttml", "<tt xml:lang="),
            ("srt", "00:00:01,500 -->"),
            ("diffs", '"schema": "lyrics-correction-v1"'),
        ]:
            c, b, _ = self._req(f"/api/track/autismo/demo_track/export?fmt={fmt}", auth=True)
            self.assertEqual(c, 200, fmt)
            self.assertIn(needle, b)

        # RFC 9110 Range header edge cases
        wav_size = (self.root / "autismo" / "demo_track" / "mix.wav").stat().st_size
        c_suf, _, h_suf = self._req(
            "/api/track/autismo/demo_track/audio?kind=mix",
            auth=True,
            extra_headers={"Range": "bytes=-100"},
        )
        self.assertEqual(c_suf, 206)
        self.assertEqual(h_suf.get("Content-Range"), f"bytes {wav_size - 100}-{wav_size - 1}/{wav_size}")
        c_bad0, _, _ = self._req("/api/track/autismo/demo_track/audio?kind=mix", auth=True, extra_headers={"Range": "bytes=-0"})
        self.assertEqual(c_bad0, 416)
        c_empty, _, _ = self._req("/api/track/autismo/demo_track/audio?kind=mix", auth=True, extra_headers={"Range": "bytes=-"})
        self.assertEqual(c_empty, 416)

        # POST without auth fails closed
        c_post_unauth, _, _ = self._req("/api/track/autismo/demo_track/align", method="POST", body={"known_text": "Hello darkness my old friend"})
        self.assertEqual(c_post_unauth, 401)

        # Invalid/NaN/Infinity numbers on /save return 400 and never corrupt state.json
        for bad_seg in (
            {"t0": "not-a-number", "t1": 2.0, "text": "x"},
            {"t0": 1.0, "t1": "Infinity", "text": "x"},
            {"t0": "NaN", "t1": 2.0, "text": "x"},
        ):
            c_bad, _, _ = self._req("/api/track/autismo/demo_track/save", method="POST", body={"segments": [bad_seg]}, auth=True)
            self.assertEqual(c_bad, 400)
        # state.json must still parse cleanly
        self.assertEqual(len(ll.load_state(self.root / "autismo" / "demo_track" / "state.json")["segments"]), 2)

        # Track literally named 'save' stays reachable via GET
        save_dir = self.root / "autismo" / "save"
        save_dir.mkdir(parents=True)
        ll.save_state(save_dir / "state.json", {"name": "Save", "artist": "Autismo", "segments": _sample_segments()})
        c_named, b_named, _ = self._req("/api/track/autismo/save", auth=True)
        self.assertEqual(c_named, 200)
        self.assertEqual(json.loads(b_named)["name"], "Save")

        # POST align with auth succeeds and updates state + exports
        c_align, b_align, _ = self._req(
            "/api/track/autismo/demo_track/align",
            method="POST",
            body={"known_text": "Hello darkness my old friend\nI've come to talk with you again"},
            auth=True,
        )
        self.assertEqual(c_align, 200)
        aligned_state = json.loads(b_align)["state"]
        self.assertEqual(len(aligned_state["segments"]), 2)
        self.assertEqual(aligned_state["segments"][1]["text"], "I've come to talk with you again")

        # POST /meta renames track/artist/album and updates exported headers
        c_meta_bad, _, _ = self._req("/api/track/autismo/demo_track/meta", method="POST", body={"name": "  "}, auth=True)
        self.assertEqual(c_meta_bad, 400)
        c_meta, b_meta, _ = self._req(
            "/api/track/autismo/demo_track/meta",
            method="POST",
            body={"name": "Forty Dollars and a Six-String", "artist": "Gravel N Bones", "album": "At The Crossroads"},
            auth=True,
        )
        self.assertEqual(c_meta, 200)
        self.assertEqual(json.loads(b_meta)["state"]["name"], "Forty Dollars and a Six-String")
        c_lrc2, b_lrc2, _ = self._req("/api/track/autismo/demo_track/export?fmt=lrc", auth=True)
        self.assertEqual(c_lrc2, 200)
        self.assertIn("[ti:Forty Dollars and a Six-String]", b_lrc2)

        # POST /split losslessly splits WAV + shifts word timestamps, then POST /delete removes Part 2
        long_dir = self.root / "autismo" / "glued_take"
        long_dir.mkdir(parents=True)
        ll.write_wav_f32(long_dir / "mix.wav", np.zeros(16000 * 10, dtype=np.float32), 16000)
        ll.save_state(
            long_dir / "state.json",
            {
                "name": "Glued Take",
                "artist": "Autismo",
                "album": "Studio Test",
                "language": "en",
                "segments": [
                    {"t0": 1.0, "t1": 3.0, "text": "First half", "locked": True, "agree": 1.0, "words": [{"t0": 1.0, "t1": 2.0, "w": "First"}, {"t0": 2.1, "t1": 3.0, "w": "half"}]},
                    {"t0": 6.0, "t1": 8.0, "text": "Second half", "locked": True, "agree": 1.0, "words": [{"t0": 6.0, "t1": 7.0, "w": "Second"}, {"t0": 7.1, "t1": 8.0, "w": "half"}]},
                ],
            },
        )
        c_sp, b_sp, _ = self._req(
            "/api/track/autismo/glued_take/split",
            method="POST",
            body={"split_sec": 5.0, "first_name": "Song One", "second_name": "Song Two"},
            auth=True,
        )
        self.assertEqual(c_sp, 200)
        sp_obj = json.loads(b_sp)
        self.assertEqual(sp_obj["first_state"]["name"], "Song One")
        self.assertEqual(len(sp_obj["first_state"]["segments"]), 1)
        self.assertEqual(sp_obj["second_state"]["name"], "Song Two")
        self.assertEqual(len(sp_obj["second_state"]["segments"]), 1)
        self.assertAlmostEqual(sp_obj["second_state"]["segments"][0]["t0"], 1.0, places=2)
        self.assertAlmostEqual(sp_obj["second_state"]["segments"][0]["words"][0]["t0"], 1.0, places=2)

        c_del, b_del, _ = self._req(f"/api/track/{sp_obj['second_id']}/delete", method="POST", body={}, auth=True)
        self.assertEqual(c_del, 200)
        self.assertFalse((self.root / sp_obj["second_id"]).exists())

        # POST /api/tracks/reorder persists track_number order and album move
        c_ro, b_ro, _ = self._req(
            "/api/tracks/reorder",
            method="POST",
            body={"track_ids": ["autismo/save", "autismo/demo_track"], "album": "Reordered Album"},
            auth=True,
        )
        self.assertEqual(c_ro, 200)
        self.assertEqual(json.loads(b_ro)["updated"], 2)
        c_tr, b_tr, _ = self._req("/api/tracks", auth=True)
        self.assertEqual(c_tr, 200)
        reordered = [t for t in json.loads(b_tr)["tracks"] if t["album"] == "Reordered Album"]
        self.assertEqual([t["id"] for t in reordered], ["autismo/save", "autismo/demo_track"])
        self.assertEqual([t["track_number"] for t in reordered], [1, 2])

        # Anti-duplicate matcher finds existing track by normalized (artist, album, name)
        found = ls.find_existing_track_dir(self.root, "Gravel N Bones", "Reordered Album", "forty dollars and a six-string")
        self.assertIsNotNone(found)
        self.assertEqual(found.resolve(), (self.root / "autismo" / "demo_track").resolve())

        # Album ZIP export requires auth and bundles all 5 formats for every track in the album
        c_zip_u, _, _ = self._req("/api/album/export?album=Reordered%20Album")
        self.assertEqual(c_zip_u, 401)
        url_zip = f"http://127.0.0.1:{self.port}/api/album/export?album=Reordered%20Album"
        req_zip = urllib.request.Request(url_zip, headers={"Authorization": f"Bearer {self.token}"})
        with urllib.request.urlopen(req_zip, timeout=5) as resp_zip:
            self.assertEqual(resp_zip.status, 200)
            self.assertIn("application/zip", resp_zip.headers.get("Content-Type", ""))
            raw_zip = resp_zip.read()
        with zipfile.ZipFile(io.BytesIO(raw_zip), "r") as zf:
            names = zf.namelist()
            self.assertEqual(len(names), 10)  # 2 tracks x 5 formats
            self.assertTrue(any(n.startswith("01_") and n.endswith(".elrc") for n in names))
            self.assertTrue(any(n.startswith("02_") and n.endswith(".ttml") for n in names))

        # Non-Latin-1 album + colliding track prefixes export cleanly without UnicodeEncodeError or duplicate ZIP names
        for slug, title, artist in (("jp_a", "Intro", "Artist A"), ("jp_b", "Intro!", "Artist A feat. B")):
            d_jp = self.root / "jp" / slug
            d_jp.mkdir(parents=True)
            ll.save_state(
                d_jp / "state.json",
                {"name": title, "artist": artist, "album": "東京 Album", "track_number": 1, "segments": _sample_segments()},
            )
        url_jp = f"http://127.0.0.1:{self.port}/api/album/export?album=" + urllib.parse.quote("東京 Album")
        req_jp = urllib.request.Request(url_jp, headers={"Authorization": f"Bearer {self.token}"})
        with urllib.request.urlopen(req_jp, timeout=5) as resp_jp:
            self.assertEqual(resp_jp.status, 200)
            raw_jp = resp_jp.read()
        with zipfile.ZipFile(io.BytesIO(raw_jp), "r") as zf:
            jp_names = zf.namelist()
            self.assertEqual(len(jp_names), 10)
            self.assertEqual(len(set(jp_names)), 10)
            self.assertTrue(any(n.startswith("01_Intro_2.") for n in jp_names))

        # Path traversal is rejected
        c_trav, _, _ = self._req("/api/track/..%2F..%2FWindows/export?fmt=lrc", auth=True)
        self.assertIn(c_trav, (400, 404))

    def test_stage_mode_html_served_on_root_and_stage(self):
        for route in ("/", "/stage", "/lyrics"):
            code, body, hdrs = self._req(route)
            self.assertEqual(code, 200, route)
            self.assertIn("text/html", hdrs.get("Content-Type", ""))
            for marker in (
                'id="stageView"',
                'id="btnModeStage"',
                'id="btnModeEditor"',
                'id="lyricsFlow"',
                'id="scrubTrack"',
                'id="folderModal"',
                'id="captureModal"',
                'id="magicBanner"',
                'id="artistFilter"',
                'id="trackSearch"',
                'Listen to Album',
            ):
                self.assertIn(marker, body, f"{route} missing {marker}")
            # Guard against Python triple-quoted unescaping breaking JS esc()
            self.assertNotIn('""":"&quot;"', body)

    def test_magic_gpu_guard_serial_queue_and_auth(self):
        # Magic & capture routes require bearer auth when token configured
        for protected in ("/api/magic/status", "/api/capture/status", "/api/capture/processes"):
            c_u, _, _ = self._req(protected)
            self.assertEqual(c_u, 401, protected)

        # Dedicated server with deterministic gpu_probe & fake runner (no Whisper run)
        gpu_free = [False]
        seen_cmds = []

        def fake_probe():
            return (True, "") if gpu_free[0] else (False, "GPU slot busy: EXL3 on :8888")

        def fake_runner(item):
            seen_cmds.append(dict(item))
            return [sys.executable, "-c", "print('LYRICS_RATE tok_per_sec=148.5 tokens=512 audio_sec=84.2 rt_x=24.1'); print('DONE')"]

        srv2 = ls.create_server("127.0.0.1", 0, self.root, token=self.token, gpu_probe=fake_probe, runner_cmd_builder=fake_runner)
        port2 = srv2.server_address[1]
        th = threading.Thread(target=srv2.serve_forever, daemon=True)
        th.start()
        try:
            def req2(path, method="GET", body=None):
                url = f"http://127.0.0.1:{port2}{path}"
                data = json.dumps(body).encode("utf-8") if body is not None else None
                headers = {"Authorization": f"Bearer {self.token}"}
                if data is not None:
                    headers["Content-Type"] = "application/json"
                r = urllib.request.Request(url, data=data, headers=headers, method=method)
                try:
                    with urllib.request.urlopen(r, timeout=5) as resp:
                        return resp.status, json.loads(resp.read().decode("utf-8"))
                except urllib.error.HTTPError as e:
                    return e.code, json.loads(e.read().decode("utf-8"))

            # GPU busy -> fast=True must fail closed with 409 Conflict
            c409, b409 = req2("/api/magic/album", method="POST", body={"album": "Studio Test", "track_ids": ["autismo/demo_track"], "fast": True})
            self.assertEqual(c409, 409)
            self.assertIn("8888", b409["error"])
            self.assertEqual(len(seen_cmds), 0)

            # GPU busy -> CPU Make Magic (fast=False) succeeds and completes cleanly
            c_ok, b_ok = req2("/api/magic/album", method="POST", body={"album": "Studio Test", "track_ids": ["autismo/demo_track"], "fast": False})
            self.assertEqual(c_ok, 200)
            self.assertEqual(b_ok["queued"], 1)
            deadline = time.time() + 5.0
            st = {}
            while time.time() < deadline:
                _, st = req2("/api/magic/status")
                if st.get("status") in ("done", "error"):
                    break
                time.sleep(0.05)
            self.assertEqual(st.get("status"), "done")
            self.assertEqual(st.get("completed"), 1)
            self.assertAlmostEqual(st.get("tok_per_sec"), 148.5, places=1)
            self.assertEqual(st.get("tokens"), 512)
            self.assertAlmostEqual(st.get("rt_x"), 24.1, places=1)
            self.assertEqual(seen_cmds[-1]["device"], "cpu")
            self.assertTrue(seen_cmds[-1]["sync_words"])

            # GPU free -> fast=True succeeds with cuda + float16
            gpu_free[0] = True
            c_gpu, _ = req2("/api/magic/album", method="POST", body={"album": "Studio Test", "track_ids": ["autismo/demo_track"], "fast": True})
            self.assertEqual(c_gpu, 200)
            deadline = time.time() + 5.0
            while time.time() < deadline:
                _, st = req2("/api/magic/status")
                if st.get("status") in ("done", "error"):
                    break
                time.sleep(0.05)
            self.assertEqual(st.get("status"), "done")
            self.assertEqual(seen_cmds[-1]["device"], "cuda")
            self.assertEqual(seen_cmds[-1]["compute_type"], "float16")
        finally:
            srv2.shutdown()
            srv2.server_close()
            th.join(timeout=3)

    def test_non_loopback_without_token_refuses(self):
        with self.assertRaises(SystemExit):
            ls.create_server("0.0.0.0", 0, self.root, token="")


if __name__ == "__main__":
    unittest.main()
