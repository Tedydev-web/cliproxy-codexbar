import datetime
import io
import json
import os
import sys
import unittest
from unittest.mock import patch

os.environ.setdefault("CLIPROXY_MANAGEMENT_SECRET", "test-secret")
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from providers import claude_usage_extras, reset_credits


class _FakeResponse:
    def __init__(self, payload, status=200):
        self._raw = json.dumps(payload).encode("utf-8")
        self.status = status

    def read(self):
        return self._raw

    def __enter__(self):
        return self

    def __exit__(self, *args):
        return False


class ResetCreditsTests(unittest.TestCase):
    def test_parse_codex_reset_credits_filters_and_sorts(self):
        now = datetime.datetime(2026, 12, 22, 12, 0, tzinfo=datetime.timezone.utc)
        payload = {
            "credits": [
                {"id": "c-expired", "status": "available", "expires_at": "2026-12-20T00:00:00Z"},
                {"id": "c-used", "status": "consumed", "expires_at": "2026-12-30T00:00:00Z"},
                {"id": "c-late", "status": "available", "expires_at": "2026-12-30T00:00:00Z"},
                {"id": "c-soon", "status": "available", "expires_at": "2026-12-24T12:00:00Z"},
                {"id": "c-none", "status": "available", "expires_at": None},
            ]
        }
        res = reset_credits.parse_codex_reset_credits(payload, now=now)
        self.assertIsNotNone(res)
        self.assertEqual(res["available_count"], 3)
        self.assertEqual([it["id"] for it in res["items"]], ["c-soon", "c-late", "c-none"])
        self.assertEqual(res["program"], "codex")
        self.assertEqual(res["next_expires_at"], "2026-12-24T12:00:00Z")

    def test_parse_codex_reset_credits_count_fallback(self):
        res = reset_credits.parse_codex_reset_credits({"available_count": 2, "credits": []})
        self.assertIsNotNone(res)
        self.assertEqual(res["available_count"], 2)
        self.assertEqual(len(res["items"]), 2)

    def test_parse_claude_reset_credits_cedar_and_juniper(self):
        now = datetime.datetime(2026, 12, 22, 12, 0, tzinfo=datetime.timezone.utc)
        payload = {
            "cedar_ember": {
                "eligible": True,
                "grants": [
                    {"id": "g-paused", "resets_left": 1, "paused": True, "ends_at": "2026-12-28T00:00:00Z"},
                    {"id": "g-future", "resets_left": 1, "paused": False, "starts_at": "2026-12-25T00:00:00Z", "ends_at": "2026-12-30T00:00:00Z"},
                    {"id": "g-ok", "resets_left": 2, "paused": False, "ends_at": "2026-12-26T00:00:00Z", "usable_now": True},
                ],
            },
            "juniper_tide": {
                "eligible": True,
                "arm": "reset",
                "available": True,
                "weekly_resets_at": "2026-12-23T00:00:00Z",
            },
        }
        res = reset_credits.parse_claude_reset_credits(payload, now=now)
        self.assertIsNotNone(res)
        self.assertEqual(res["available_count"], 3)
        self.assertEqual(res["items"][0]["program"], "juniper_tide")
        self.assertEqual(res["items"][1]["id"], "g-ok")
        self.assertEqual(res["items"][2]["id"], "g-ok")

    def test_claude_usage_extras_includes_reset_credits(self):
        future = (datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(days=5)).isoformat().replace("+00:00", "Z")
        extras = claude_usage_extras.parse_extras({
            "cedar_ember": {
                "eligible": True,
                "grants": [{"id": "g1", "resets_left": 1, "paused": False, "ends_at": future, "usable_now": True}],
            }
        })
        self.assertIn("reset_credits", extras)
        self.assertEqual(extras["reset_credits"]["available_count"], 1)

    def test_consume_codex_reset_credit_posts_expected_body(self):
        captured = {}

        def fake_urlopen(req, timeout=0):
            captured["url"] = req.full_url
            captured["method"] = req.get_method()
            captured["body"] = json.loads(req.data.decode("utf-8"))
            captured["account_id"] = req.get_header("Chatgpt-account-id")
            return _FakeResponse({"status": "reset"})

        with patch("urllib.request.urlopen", side_effect=fake_urlopen):
            status, res = reset_credits.consume_codex_reset_credit(
                "tok-123",
                account_id="acc-9",
                credit_id="cred-1",
                request_id="req-uuid-1",
            )
        self.assertEqual(status, 200)
        self.assertTrue(res["ok"])
        self.assertEqual(captured["url"], reset_credits.CODEX_RESET_CONSUME_URL)
        self.assertEqual(captured["method"], "POST")
        self.assertEqual(captured["body"], {"redeem_request_id": "req-uuid-1", "credit_id": "cred-1"})
        self.assertEqual(captured["account_id"], "acc-9")

    def test_consume_claude_reset_credit_resolves_org_and_grant(self):
        future = (datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(days=3)).isoformat().replace("+00:00", "Z")
        calls = []

        def fake_urlopen(req, timeout=0):
            calls.append((req.get_method(), req.full_url, json.loads(req.data.decode("utf-8")) if req.data else None))
            if "/api/oauth/profile" in req.full_url:
                return _FakeResponse({"organization": {"uuid": "org-abc"}})
            if "/api/oauth/usage" in req.full_url:
                return _FakeResponse({
                    "cedar_ember": {
                        "eligible": True,
                        "grants": [{"id": "grant-42", "resets_left": 1, "paused": False, "ends_at": future, "usable_now": True}],
                    }
                })
            if "/api/organizations/org-abc/reset_rate_limits" in req.full_url:
                return _FakeResponse({"result": "reset", "resets_left": 0})
            raise AssertionError(f"Unexpected URL: {req.full_url}")

        with patch("urllib.request.urlopen", side_effect=fake_urlopen):
            status, res = reset_credits.consume_claude_reset_credit(
                "tok-claude",
                program="cedar_ember",
                request_id="req-claude-1",
            )
        self.assertEqual(status, 200)
        self.assertTrue(res["ok"])
        self.assertEqual(res["result"], "reset")
        self.assertEqual(len(calls), 3)
        self.assertEqual(calls[2][2], {"program": "cedar_ember", "grant_id": "grant-42", "request_id": "req-claude-1"})

    def test_consume_claude_rejects_not_limited_result(self):
        def fake_urlopen(req, timeout=0):
            if "/api/oauth/profile" in req.full_url:
                return _FakeResponse({"organization": {"uuid": "org-abc"}})
            return _FakeResponse({"result": "not_limited", "reason": "not at limit"})

        with patch("urllib.request.urlopen", side_effect=fake_urlopen):
            status, res = reset_credits.consume_claude_reset_credit(
                "tok-claude",
                program="juniper_tide",
            )
        self.assertEqual(status, 409)
        self.assertFalse(res["ok"])
        self.assertEqual(res["result"], "not_limited")

    def test_notify_reset_credit_used_invokes_orbiter_notify(self):
        from api import handler as api_handler

        invoked = []

        class _SyncThread:
            def __init__(self, target=None, daemon=None):
                self._target = target

            def start(self):
                if self._target:
                    self._target()

        def fake_run(cmd, timeout=0, check=False):
            invoked.append(cmd)

        with patch.object(api_handler.os.path, "isfile", return_value=True), \
             patch.object(api_handler.threading, "Thread", _SyncThread), \
             patch.object(api_handler.subprocess, "run", side_effect=fake_run):
            ok = api_handler._notify_reset_credit_used(
                "claude",
                "user@example.com",
                {"ok": True, "program": "cedar_ember", "cooldown_cleared": True},
            )
        self.assertTrue(ok)
        self.assertEqual(len(invoked), 1)
        cmd = invoked[0]
        self.assertIn("reset_credit_used", cmd)
        self.assertIn("provider=Claude", cmd)
        self.assertIn("account=user@example.com", cmd)
        self.assertIn("Chương trình=cedar_ember", cmd)
        self.assertIn("Xóa cooldown=Đã xóa", cmd)


if __name__ == "__main__":
    unittest.main()
