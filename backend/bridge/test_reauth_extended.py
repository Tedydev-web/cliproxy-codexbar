import io
import json
import os
import shutil
import sys
import tempfile
import unittest
import urllib.error
from unittest import mock

os.environ.setdefault("CLIPROXY_MANAGEMENT_SECRET", "test")
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from core import mgmt  # noqa: E402
from providers import antigravity, reauth  # noqa: E402

STATE = "g" * 32
AGY_CALLBACK = f"http://localhost:51121/oauth-callback?code=goog123&state={STATE}"
VALID_TOKEN = "sk-ant-oat01-" + "A" * 60


def write_json(path, data):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as f:
        json.dump(data, f)


class ReauthExtendedTest(unittest.TestCase):
    def setUp(self):
        self.root = tempfile.mkdtemp()
        self.auth = os.path.join(self.root, "auth")
        self.paused = os.path.join(self.root, "auth-paused")
        self.backups = os.path.join(self.root, "backups")
        self.accounts = os.path.join(self.root, "accounts.json")
        os.makedirs(self.auth)
        os.makedirs(self.paused)
        os.makedirs(self.backups)
        for p in (
            mock.patch.object(reauth, "AUTH_DIR", self.auth),
            mock.patch.object(reauth, "AUTH_PAUSED_DIR", self.paused),
            mock.patch.object(reauth, "BACKUPS_DIR", self.backups),
            mock.patch.object(reauth, "ACCOUNTS_FILE", self.accounts),
            mock.patch.object(antigravity, "AUTH_DIR", self.auth),
            mock.patch.object(antigravity, "CLIPROXY_HOME", self.root),
        ):
            p.start()
            self.addCleanup(p.stop)
        reauth._pending.clear()
        self.addCleanup(shutil.rmtree, self.root, True)

    def test_antigravity_oauth_adds_new_account(self):
        with mock.patch.object(mgmt, "call_v0", return_value={"state": STATE, "url": "https://accounts.google.com/o/oauth2/v2/auth?x=1", "status": "ok"}):
            started = reauth.start(provider="agy")
        self.assertTrue(started["ok"])
        self.assertEqual(started["provider"], "antigravity")
        self.assertEqual(started["redirectPort"], 51121)
        self.assertEqual(started["callbackPath"], "/oauth-callback")

        write_json(os.path.join(self.auth, "antigravity-new@gmail.com.json"), {
            "type": "antigravity", "email": "new@gmail.com", "access_token": "ya29.x", "refresh_token": "1//r", "project_id": "p1",
        })
        seen = []

        def fake_v0(path, method="GET", body=None, timeout=10):
            seen.append((path, method, body))
            if path == "/oauth-callback":
                return {"status": "ok"}
            return {"status": "ok"}

        with mock.patch.object(mgmt, "call_v0", side_effect=fake_v0):
            res = reauth.complete(STATE, AGY_CALLBACK)

        self.assertTrue(res["ok"])
        self.assertEqual(res["provider"], "antigravity")
        self.assertEqual(res["email"], "new@gmail.com")
        self.assertTrue(res["newAccount"])
        self.assertEqual(seen[0], ("/oauth-callback", "POST", {"provider": "antigravity", "redirect_url": AGY_CALLBACK}))

        acc_doc = json.load(open(self.accounts, encoding="utf-8"))
        self.assertIn("new@gmail.com", acc_doc["providers"]["agy"]["accounts"])
        self.assertIn("new@gmail.com", acc_doc["providers"]["agy"]["drainOrder"]["orderedIds"])

    def test_setup_token_updates_existing_and_creates_backup(self):
        path = os.path.join(self.auth, "claude-team-setup-token.json")
        write_json(path, {"type": "claude", "email": "team@example.com", "access_token": "old", "priority": 9, "proxy_url": "socks5://127.0.0.1:1080"})
        write_json(os.path.join(self.paused, "claude-team-setup-token.json"), {"email": "team@example.com"})

        err429 = urllib.error.HTTPError("https://api.anthropic.com/v1/messages", 429, "Too Many Requests", {}, io.BytesIO(b"{}"))
        with mock.patch.object(reauth.urllib.request, "urlopen", side_effect=err429):
            res = reauth.update_setup_token("team@example.com", VALID_TOKEN, probe=True)

        self.assertTrue(res["ok"])
        self.assertEqual(res["probeStatus"], "rate_limited")
        self.assertEqual(res["tokenFile"], "claude-team-setup-token.json")
        saved = json.load(open(path, encoding="utf-8"))
        self.assertEqual(saved["access_token"], VALID_TOKEN)
        self.assertEqual(saved["priority"], 9)
        self.assertEqual(saved["proxy_url"], "socks5://127.0.0.1:1080")
        self.assertFalse(saved["disabled"])
        self.assertFalse(os.path.exists(os.path.join(self.paused, "claude-team-setup-token.json")))
        self.assertEqual(len(os.listdir(self.backups)), 1)

    def test_setup_token_adds_brand_new_account(self):
        class FakeResp(io.BytesIO):
            status = 200
            def __enter__(self): return self
            def __exit__(self, *a): return False

        with mock.patch.object(reauth.urllib.request, "urlopen", return_value=FakeResp(b"{}")):
            res = reauth.update_setup_token("fresh@example.com", VALID_TOKEN, probe=True)
        self.assertTrue(res["ok"])
        self.assertTrue(res["newAccount"])
        self.assertEqual(res["probeStatus"], "ok")
        self.assertEqual(res["tokenFile"], "claude-fresh-setup-token.json")
        self.assertTrue(os.path.exists(os.path.join(self.auth, "claude-fresh-setup-token.json")))

    def test_setup_token_rejects_401_without_overwriting(self):
        path = os.path.join(self.auth, "claude-team-setup-token.json")
        write_json(path, {"type": "claude", "email": "team@example.com", "access_token": "keep_me"})
        err401 = urllib.error.HTTPError("https://api.anthropic.com/v1/messages", 401, "Unauthorized", {}, io.BytesIO(b"{}"))
        with mock.patch.object(reauth.urllib.request, "urlopen", side_effect=err401):
            with self.assertRaises(reauth.ReauthError) as ctx:
                reauth.update_setup_token("team@example.com", VALID_TOKEN, probe=True)
        self.assertEqual(ctx.exception.status, 400)
        self.assertEqual(json.load(open(path, encoding="utf-8"))["access_token"], "keep_me")

    def test_antigravity_list_accounts_reads_active_and_paused(self):
        write_json(os.path.join(self.auth, "antigravity-a@gmail.com.json"), {"email": "a@gmail.com", "project_id": "p-a", "disabled": False})
        write_json(os.path.join(self.paused, "antigravity-b@gmail.com.json"), {"email": "b@gmail.com", "project_id": "p-b"})
        prov = antigravity.AntigravityProvider()
        accs = prov.list_accounts()
        self.assertEqual([(a["email"], a["is_paused"]) for a in accs], [("a@gmail.com", False), ("b@gmail.com", True)])


if __name__ == "__main__":
    unittest.main()
