"""Offline unit & HTTP integration tests for lyrics_loop.py and lyrics_studio.py."""
from __future__ import annotations

import json
import sys
import tempfile
import threading
import unittest
import urllib.error
import urllib.request
import wave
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

        # Path traversal is rejected
        c_trav, _, _ = self._req("/api/track/..%2F..%2FWindows/export?fmt=lrc", auth=True)
        self.assertIn(c_trav, (400, 404))

    def test_non_loopback_without_token_refuses(self):
        with self.assertRaises(SystemExit):
            ls.create_server("0.0.0.0", 0, self.root, token="")


if __name__ == "__main__":
    unittest.main()
