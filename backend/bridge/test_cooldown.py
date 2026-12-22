import datetime
import io
import json
import os
import shutil
import sys
import tempfile
import unittest
from unittest import mock

os.environ.setdefault("CLIPROXY_MANAGEMENT_SECRET", "test")
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import api.handler as handler  # noqa: E402
from core import cooldown, mgmt  # noqa: E402
from providers import antigravity, reauth  # noqa: E402


class FakeResponse:
    def __init__(self, payload):
        self._raw = json.dumps(payload).encode("utf-8")

    def read(self):
        return self._raw

    def __enter__(self):
        return self

    def __exit__(self, *args):
        return False


class CooldownIntegrationTest(unittest.TestCase):
    def setUp(self):
        self.root = tempfile.mkdtemp()
        self.auth_dir = os.path.join(self.root, "auth")
        self.paused_dir = os.path.join(self.root, "auth-paused")
        self.backups_dir = os.path.join(self.root, "backups")
        self.accounts_file = os.path.join(self.root, "accounts.json")
        os.makedirs(self.auth_dir)
        os.makedirs(self.paused_dir)
        os.makedirs(self.backups_dir)
        self.addCleanup(shutil.rmtree, self.root, True)
        mgmt.reset_state()
        reauth._pending.clear()

    def test_summarize_auth_cooldowns_reads_cds_and_merges_auth_index(self):
        future = (datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(hours=160)).isoformat()
        expired = (datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(minutes=5)).isoformat()
        with open(os.path.join(self.auth_dir, "antigravity-dat_example.com.cds"), "w", encoding="utf-8") as f:
            json.dump({
                "version": 1,
                "auth_id": "antigravity-dat@example.com.json",
                "provider": "antigravity",
                "records": [
                    {"model": "gemini-4-hydrogen-high", "status": "cooling", "next_retry_after": future, "reason": "quota"},
                    {"model": "gemini-4-hydrogen-medium", "status": "cooling", "next_retry_after": expired, "reason": "quota"},
                ],
            }, f)
        creds = {"files": [{"name": "antigravity-dat@example.com.json", "auth_index": "idx-agy-1"}]}
        out = cooldown.summarize_auth_cooldowns(self.auth_dir, creds)
        info = out["antigravity-dat@example.com.json"]
        self.assertTrue(info["in_cooldown"])
        self.assertFalse(info["has_credential_wide_cooldown"])
        self.assertEqual(info["auth_index"], "idx-agy-1")
        self.assertEqual(info["cooldown_models"], ["gemini-4-hydrogen-high"])
        self.assertIn("gemini-4-hydrogen-high", info["cooldown_summary"])

    def test_antigravity_get_quota_exposes_cooldown_and_prefers_non_cooling_active(self):
        for em in ("dat@example.com", "backup@example.com"):
            with open(os.path.join(self.auth_dir, f"antigravity-{em}.json"), "w", encoding="utf-8") as f:
                json.dump({"email": em, "access_token": f"tok-{em}", "expired": "2099-01-01T00:00:00+00:00", "project_id": "p"}, f)
        future = (datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(hours=160)).isoformat()
        with open(os.path.join(self.auth_dir, "antigravity-dat_example.com.cds"), "w", encoding="utf-8") as f:
            json.dump({
                "auth_id": "antigravity-dat@example.com.json",
                "records": [{"model": "gemini-4-hydrogen-high", "status": "cooling", "next_retry_after": future, "reason": "quota"}],
            }, f)
        with open(self.accounts_file, "w", encoding="utf-8") as f:
            json.dump({"providers": {"agy": {"drainOrder": {"orderedIds": ["dat@example.com", "backup@example.com"]}}}}, f)

        def fake_urlopen(req, timeout=5):
            return FakeResponse({
                "groups": [{"displayName": "Gemini", "buckets": [
                    {"bucketId": "gemini-5h", "window": "5h", "remainingFraction": 0.96, "resetTime": "2099-01-01T05:00:00Z"},
                    {"bucketId": "gemini-weekly", "window": "weekly", "remainingFraction": 0.99, "resetTime": "2099-01-05T00:00:00Z"},
                ]}]
            })

        creds = {"files": [
            {"name": "antigravity-dat@example.com.json", "auth_index": "idx-dat"},
            {"name": "antigravity-backup@example.com.json", "auth_index": "idx-bk"},
        ]}
        with mock.patch.object(antigravity, "CLIPROXY_HOME", self.root), \
                mock.patch.object(antigravity, "AUTH_DIR", self.auth_dir), \
                mock.patch.object(antigravity, "ACCOUNTS_FILE", self.accounts_file), \
                mock.patch.object(mgmt, "request", return_value=creds), \
                mock.patch.object(antigravity.urllib.request, "urlopen", side_effect=fake_urlopen):
            res = antigravity.AntigravityProvider().get_quota()

        self.assertEqual(res["email"], "backup@example.com")
        by_email = {a["email"]: a for a in res["accounts"]}
        self.assertTrue(by_email["dat@example.com"]["in_cooldown"])
        self.assertEqual(by_email["dat@example.com"]["auth_index"], "idx-dat")
        self.assertFalse(by_email["backup@example.com"]["in_cooldown"])

    def test_reauth_finalize_and_setup_token_reset_cooldown(self):
        state = "r" * 32
        with mock.patch.object(reauth, "AUTH_DIR", self.auth_dir), \
                mock.patch.object(reauth, "AUTH_PAUSED_DIR", self.paused_dir), \
                mock.patch.object(reauth, "BACKUPS_DIR", self.backups_dir), \
                mock.patch.object(reauth, "ACCOUNTS_FILE", self.accounts_file), \
                mock.patch.object(mgmt, "call_v8", return_value={"state": state, "url": "https://accounts.google.com/o/oauth2/v2/auth?x=1"}):
            reauth.start("dat@example.com", provider="antigravity")

        calls = []

        def fake_v0(path, method="GET", body=None, timeout=10):
            if path == "/oauth-callback":
                with open(os.path.join(self.auth_dir, "antigravity-dat@example.com.json"), "w", encoding="utf-8") as f:
                    json.dump({"email": "dat@example.com", "access_token": "ya29", "refresh_token": "1//new"}, f)
            return {"status": "ok"}

        def fake_reset(**kwargs):
            calls.append(kwargs)
            return {"ok": True, "auth_index": "idx-dat"}

        with mock.patch.object(reauth, "AUTH_DIR", self.auth_dir), \
                mock.patch.object(reauth, "AUTH_PAUSED_DIR", self.paused_dir), \
                mock.patch.object(reauth, "ACCOUNTS_FILE", self.accounts_file), \
                mock.patch.object(mgmt, "call_v0", side_effect=fake_v0), \
                mock.patch.object(mgmt, "reset_cooldown", side_effect=fake_reset):
            res = reauth.complete(state, "4/0A_new_code")

        self.assertTrue(res["ok"])
        self.assertTrue(res["cooldownCleared"])
        self.assertEqual(calls[0]["auth_file"], "antigravity-dat@example.com.json")

        with mock.patch.object(reauth, "AUTH_DIR", self.auth_dir), \
                mock.patch.object(reauth, "AUTH_PAUSED_DIR", self.paused_dir), \
                mock.patch.object(reauth, "BACKUPS_DIR", self.backups_dir), \
                mock.patch.object(reauth, "ACCOUNTS_FILE", self.accounts_file), \
                mock.patch.object(mgmt, "reset_cooldown", side_effect=fake_reset):
            st_res = reauth.update_setup_token("c@example.com", "sk-ant-oat01-" + "A" * 50, probe=False)
        self.assertTrue(st_res["cooldownCleared"])
        self.assertEqual(calls[1]["provider"], "claude")

    def test_mgmt_reset_cooldown_and_handler_endpoint(self):
        creds = {"files": [{"name": "antigravity-dat@example.com.json", "auth_index": "idx-dat"}]}
        seen = []

        def fake_call_v8(path, method="GET", body=None, timeout=10):
            seen.append((path, method, body))
            return {"status": "ok", "auth_index": body.get("auth_index")}

        with mock.patch.object(mgmt, "request", return_value=creds), \
                mock.patch.object(mgmt, "call_v8", side_effect=fake_call_v8):
            res = mgmt.reset_cooldown(auth_file="antigravity-dat@example.com.json")
        self.assertTrue(res["ok"])
        self.assertEqual(seen, [("/routing/cooldown/reset", "POST", {"auth_index": "idx-dat"})])

        h = handler.BridgeApiHandler.__new__(handler.BridgeApiHandler)
        h.path = "/v1/routing-cooldown-reset"
        payload = json.dumps({"email": "dat@example.com", "provider": "antigravity"}).encode("utf-8")
        h.headers = {"Authorization": f"Bearer {handler.MGMT_SECRET}", "Content-Length": str(len(payload))}
        h.rfile = io.BytesIO(payload)
        h.wfile = io.BytesIO()
        h.status = None
        h.send_response = lambda code: setattr(h, "status", code)
        h.send_header = lambda k, v: None
        h.end_headers = lambda: None
        h.agy_provider = mock.Mock()
        h.claude_provider = mock.Mock()
        h.codex_provider = mock.Mock()

        with mock.patch.object(mgmt, "reset_cooldown", return_value={"ok": True, "auth_index": "idx-dat"}):
            h.do_POST()
        self.assertEqual(h.status, 200)
        h.agy_provider.invalidate_cache.assert_called_once()
        h.codex_provider.invalidate_cache.assert_called_once()


if __name__ == "__main__":
    unittest.main()
