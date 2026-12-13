"""Offline unit tests for scripts/voice_assistant.py."""

import json
import tempfile
import threading
import unittest
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
import voice_assistant as va


class TestVoiceIntentParsing(unittest.TestCase):
    def test_launch_and_kill_intents(self):
        p = va.parse_intent("Launch Brave.")
        self.assertEqual(p["intent"], "launch_app")
        self.assertEqual(p["target"], "brave")

        k = va.parse_intent("kill application Notepad")
        self.assertEqual(k["intent"], "kill_app")
        self.assertEqual(k["target"], "notepad")

        k2 = va.parse_intent("Close Discord!")
        self.assertEqual(k2["intent"], "kill_app")
        self.assertEqual(k2["target"], "discord")

    def test_foodora_deal_search_parsing(self):
        p = va.parse_intent("find out if there's any good deals for burgers")
        self.assertEqual(p["intent"], "foodora_deals")
        self.assertEqual(p["query"], "burgers")
        self.assertIn("burgare", p["terms"])

        p2 = va.parse_intent("search foodora for pizza")
        self.assertEqual(p2["intent"], "foodora_deals")
        self.assertEqual(p2["query"], "pizza")

    def test_foodora_order_option_and_modifiers(self):
        p = va.parse_intent("Order option 1 without pickles and add a burger patty")
        self.assertEqual(p["intent"], "foodora_order")
        self.assertEqual(p["option_index"], 1)
        self.assertEqual(len(p["remove"]), 1)
        self.assertEqual(p["remove"][0]["label"], "pickles")
        self.assertIn("saltgurka", p["remove"][0]["match_tokens"])
        self.assertEqual(len(p["add"]), 1)
        self.assertEqual(p["add"][0]["label"], "burger patty")
        self.assertIn("köttpuck", p["add"][0]["match_tokens"])

    def test_foodora_order_word_ordinal(self):
        p = va.parse_intent("pick option two without onion and extra cheese")
        self.assertEqual(p["intent"], "foodora_order")
        self.assertEqual(p["option_index"], 2)
        self.assertEqual(p["remove"][0]["label"], "onion")
        self.assertEqual(p["add"][0]["label"], "cheese")


class TestKillGuardrails(unittest.TestCase):
    def test_protected_processes_cannot_be_killed(self):
        for name in ("cs2", "godbrain-kernel", "mongod", "explorer", "svchost", "pwsh", "python"):
            res = va.execute_kill_app(
                name,
                pid_lister=lambda exe: [9999],
                pid_terminator=lambda pids: (_ for _ in ()).throw(AssertionError("must not terminate protected")),
            )
            self.assertFalse(res["ok"])
            self.assertIn("protected", res["reply"].lower())

    def test_user_app_kill_uses_exact_pids(self):
        killed_seen = []

        def fake_term(pids):
            killed_seen.extend(pids)
            return len(pids), []

        res = va.execute_kill_app(
            "notepad",
            pid_lister=lambda exe: [4242] if exe.lower() == "notepad.exe" else [],
            pid_terminator=fake_term,
        )
        self.assertTrue(res["ok"])
        self.assertEqual(killed_seen, [4242])
        self.assertIn("1 process", res["reply"])


class TestFoodoraBridgeFlow(unittest.TestCase):
    def test_multi_turn_deals_then_order_cart_only(self):
        with tempfile.TemporaryDirectory() as tmp:
            bridge = va.BraveBridgeQueue()
            engine = va.VoiceAssistantEngine(repo_root=Path(tmp), bridge=bridge)
            bridge.note_heartbeat(tab_url="https://www.foodora.se/", version="1.0.0")

            received_tasks = []

            def fake_extension():
                for _ in range(2):
                    task = bridge.poll(timeout=5.0, tab_url="https://www.foodora.se/")
                    if not task:
                        break
                    received_tasks.append(task)
                    if task["action"] == "foodora.search_deals":
                        bridge.submit_result(
                            task["task_id"],
                            True,
                            {
                                "deals": [
                                    {"name": "Bastard Burgers", "deal": "25% off", "rating": "4.6", "eta": "25 min", "fee": "19 kr", "url": "https://www.foodora.se/restaurant/bastard"},
                                    {"name": "Max Burgers", "deal": "2 for 1", "rating": "4.2", "eta": "30 min", "fee": "29 kr", "url": "https://www.foodora.se/restaurant/max"},
                                    {"name": "Brödernas", "deal": "Free delivery", "rating": "4.4", "eta": "20 min", "fee": "0 kr", "url": "https://www.foodora.se/restaurant/brodernas"},
                                ]
                            },
                        )
                    elif task["action"] == "foodora.prepare_order":
                        self.assertEqual(task["payload"]["checkout_mode"], "cart_only_front")
                        bridge.submit_result(
                            task["task_id"],
                            True,
                            {
                                "restaurant": "Bastard Burgers",
                                "item": "Classic Smash",
                                "applied_modifiers": ["without saltgurka", "extra köttpuck"],
                                "unmatched_modifiers": [],
                                "cart_total": "149 kr",
                                "checkout_ready": True,
                            },
                        )

            worker = threading.Thread(target=fake_extension, daemon=True)
            worker.start()

            r1 = engine.handle_text("find out if there's any good deals for burgers")
            self.assertTrue(r1["ok"])
            self.assertIn("Option 1: Bastard Burgers", r1["reply"])
            self.assertIn("Option 3: Brödernas", r1["reply"])

            r2 = engine.handle_text("Order option 1 without pickles and add a burger patty")
            self.assertTrue(r2["ok"])
            self.assertIn("Bastard Burgers", r2["reply"])
            self.assertIn("149 kr", r2["reply"])
            self.assertIn("review and payment", r2["reply"])
            worker.join(timeout=3)
            self.assertEqual(len(received_tasks), 2)

    def test_disconnected_bridge_fails_honestly(self):
        with tempfile.TemporaryDirectory() as tmp:
            engine = va.VoiceAssistantEngine(repo_root=Path(tmp))
            r = engine.handle_text("find deals for burgers")
            self.assertFalse(r["ok"])
            self.assertIn("not connected", r["reply"].lower())

    def test_http_endpoints_require_bearer_and_reject_web_origin(self):
        import urllib.error
        import urllib.request
        from http.server import ThreadingHTTPServer

        with tempfile.TemporaryDirectory() as tmp:
            token = "test-bridge-token-1234567890"
            engine = va.VoiceAssistantEngine(repo_root=Path(tmp))
            handler = va.make_handler(engine, token, 0)
            srv = ThreadingHTTPServer(("127.0.0.1", 0), handler)
            port = srv.server_address[1]
            t = threading.Thread(target=srv.serve_forever, daemon=True)
            t.start()
            try:
                base = f"http://127.0.0.1:{port}"
                # Unauthenticated /v1/command -> 401
                req = urllib.request.Request(
                    f"{base}/v1/command",
                    data=b'{"text":"status"}',
                    headers={"Content-Type": "application/json"},
                    method="POST",
                )
                with self.assertRaises(urllib.error.HTTPError) as ctx:
                    urllib.request.urlopen(req, timeout=3)
                self.assertEqual(ctx.exception.code, 401)

                # Unauthenticated /v1/state -> 401
                with self.assertRaises(urllib.error.HTTPError) as ctx2:
                    urllib.request.urlopen(f"{base}/v1/state", timeout=3)
                self.assertEqual(ctx2.exception.code, 401)

                # Web Origin CSRF attempt even with token -> 403
                req_csrf = urllib.request.Request(
                    f"{base}/v1/command",
                    data=b'{"text":"status"}',
                    headers={
                        "Content-Type": "application/json",
                        "Authorization": f"Bearer {token}",
                        "Origin": "https://evil.example",
                    },
                    method="POST",
                )
                with self.assertRaises(urllib.error.HTTPError) as ctx3:
                    urllib.request.urlopen(req_csrf, timeout=3)
                self.assertEqual(ctx3.exception.code, 403)

                # Authenticated local call -> 200
                req_ok = urllib.request.Request(
                    f"{base}/v1/command",
                    data=b'{"text":"status"}',
                    headers={
                        "Content-Type": "application/json",
                        "Authorization": f"Bearer {token}",
                    },
                    method="POST",
                )
                with urllib.request.urlopen(req_ok, timeout=3) as resp:
                    self.assertEqual(resp.status, 200)
                    data = json.loads(resp.read().decode("utf-8"))
                    self.assertTrue(data["ok"])
            finally:
                srv.shutdown()
                srv.server_close()


if __name__ == "__main__":
    unittest.main()
