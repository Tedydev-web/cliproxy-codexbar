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

from core import config_file, mgmt  # noqa: E402
from providers import antigravity, console_route, reauth  # noqa: E402

STATE = "g" * 32
AGY_REDIRECT = "http://localhost:51121/oauth-callback"
AGY_CALLBACK = f"{AGY_REDIRECT}?code=goog123&state={STATE}"
VALID_TOKEN = "sk-ant-oat01-" + "A" * 60
VALID_API_KEY = "sk-ant-api03-" + "B" * 40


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
        self.cfg_path = os.path.join(self.root, "config.yaml")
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
            mock.patch.object(antigravity, "ACCOUNTS_FILE", self.accounts),
            mock.patch.object(config_file, "CONFIG_FILE", self.cfg_path),
        ):
            p.start()
            self.addCleanup(p.stop)
        reauth._pending.clear()
        self.addCleanup(shutil.rmtree, self.root, True)

    def test_universal_callback_parser_accepts_raw_code_and_code_hash_state(self):
        # 1. Raw Google AGY code
        got = reauth.normalize_callback_input("4/0AanRRrt_testCode-123", STATE, AGY_REDIRECT, "antigravity")
        self.assertIn("code=4%2F0AanRRrt_testCode-123", got)
        self.assertIn(f"state={STATE}", got)
        self.assertTrue(got.startswith(AGY_REDIRECT + "?"))

        # 2. Anthropic code#state
        claude_red = "http://localhost:54545/callback"
        got2 = reauth.normalize_callback_input(f"anthCode99#{STATE}", STATE, claude_red, "claude")
        self.assertEqual(got2, f"{claude_red}?code=anthCode99&state={STATE}")

        # 3. 127.0.0.1 and antigravity.google callback URLs
        got3 = reauth.normalize_callback_input(f"https://antigravity.google/oauth-callback?code=g456&state={STATE}&iss=https://accounts.google.com", STATE, AGY_REDIRECT, "antigravity")
        self.assertEqual(got3, f"{AGY_REDIRECT}?code=g456&state={STATE}")

        # 4. Security & error rejections
        with self.assertRaises(reauth.ReauthError) as e_iss:
            reauth.normalize_callback_input(f"http://localhost:51121/oauth-callback?code=x&state={STATE}&iss=https://evil.example", STATE, AGY_REDIRECT, "antigravity")
        self.assertEqual(e_iss.exception.status, 400)

        with self.assertRaises(reauth.ReauthError) as e_deny:
            reauth.normalize_callback_input(f"http://localhost:51121/oauth-callback?error=access_denied&state={STATE}", STATE, AGY_REDIRECT, "antigravity")
        self.assertIn("từ chối", e_deny.exception.message)

        with self.assertRaises(reauth.ReauthError):
            reauth.normalize_callback_input(f"http://user:pass@localhost:51121/oauth-callback?code=x&state={STATE}", STATE, AGY_REDIRECT, "antigravity")

        with self.assertRaises(reauth.ReauthError):
            reauth.normalize_callback_input("anthCode99#wrong_state", STATE, claude_red, "claude")

    def test_antigravity_oauth_accepts_raw_code_and_project_id(self):
        auth_url = f"https://accounts.google.com/o/oauth2/v2/auth?redirect_uri=http%3A%2F%2Flocalhost%3A51121%2Foauth-callback&state={STATE}"
        with mock.patch.object(mgmt, "call_v8", return_value={"state": STATE, "url": auth_url, "status": "ok"}):
            started = reauth.start(provider="agy")
        self.assertTrue(started["ok"])
        self.assertEqual(started["provider"], "antigravity")
        self.assertEqual(started["redirectPort"], 51121)

        seen = []

        def fake_v0(path, method="GET", body=None, timeout=10):
            seen.append((path, method, body))
            if path == "/oauth-callback":
                write_json(os.path.join(self.auth, "antigravity-new@example.com.json"), {
                    "type": "antigravity", "email": "new@example.com", "access_token": "fixture", "refresh_token": "fixture",
                })
            return {"status": "ok"}

        with mock.patch.object(mgmt, "call_v0", side_effect=fake_v0):
            res = reauth.complete(STATE, "4/0AanRRrt_rawCode", project_id="my-gcp-proj")

        self.assertTrue(res["ok"])
        self.assertEqual(res["email"], "new@example.com")
        self.assertEqual(seen[0][2]["provider"], "antigravity")
        self.assertIn("code=4%2F0AanRRrt_rawCode", seen[0][2]["redirect_url"])
        with open(os.path.join(self.auth, "antigravity-new@example.com.json"), encoding="utf-8") as f:
            self.assertEqual(json.load(f)["project_id"], "my-gcp-proj")

    def test_wrong_browser_account_is_not_registered_and_original_is_restored(self):
        path = os.path.join(self.auth, "claude-other@example.com.json")
        original = {"email": "other@example.com", "access_token": "previous", "refresh_token": "fixture"}
        write_json(path, original)
        with mock.patch.object(mgmt, "call_v8", return_value={"state": STATE, "url": "https://claude.ai/oauth/authorize"}):
            reauth.start(email="wanted@example.com")

        def fake_v0(path_arg, method="GET", body=None, timeout=10):
            if path_arg == "/oauth-callback":
                write_json(path, {**original, "access_token": "wrong-account"})
            return {"status": "ok"}

        with mock.patch.object(mgmt, "call_v0", side_effect=fake_v0) as mgmt_call:
            result = reauth.complete(STATE, "fixtureOAuthCode123")
            self.assertEqual(reauth.complete(STATE, "fixtureOAuthCode123"), result)
        self.assertFalse(result["ok"])
        self.assertTrue(result["emailMismatch"])
        self.assertEqual(sum(c.args[0] == "/oauth-callback" for c in mgmt_call.call_args_list), 1)
        with open(path, encoding="utf-8") as f:
            self.assertEqual(json.load(f), original)

    def test_cancel_removes_pending_session(self):
        with mock.patch.object(mgmt, "call_v8", return_value={"state": STATE, "url": "https://accounts.google.com/o/oauth2/v2/auth?x=1"}):
            reauth.start(provider="antigravity")
        self.assertTrue(reauth.cancel(STATE)["cancelled"])
        self.assertFalse(reauth.cancel(STATE)["cancelled"])

    def test_oauth_reader_reauth_keeps_paused_setup_token_and_priority(self):
        email = "reader@example.com"
        primary = "claude-reader-setup-token.json"
        paused = os.path.join(self.paused, primary)
        write_json(paused, {"email": email, "access_token": "setup-token-fixture"})
        account = {"email": email, "tokenFile": primary, "status": "paused"}
        write_json(self.accounts, {"providers": {"claude": {
            "accounts": {email: account}, "drainOrder": {"orderedIds": [email]},
        }}})
        before = reauth._provider_files("claude-")
        name = "claude-reader-oauth-quota.json"
        write_json(os.path.join(self.auth, name), {"email": email, "refresh_token": "fixture"})
        with mock.patch.object(reauth, "_clear_credential_cooldown", return_value=True) as reset:
            result = reauth._finalize({"provider": "claude", "email": email, "before": before})
        self.assertTrue(result["ok"])
        self.assertEqual(result["tokenFile"], name)
        self.assertTrue(os.path.exists(paused))
        with open(self.accounts, encoding="utf-8") as file:
            self.assertEqual(json.load(file)["providers"]["claude"]["accounts"][email], account)
        reset.assert_called_once_with(name, email=email, provider="claude")

    def test_setup_token_updates_existing_and_creates_backup(self):
        path = os.path.join(self.auth, "claude-team-setup-token.json")
        write_json(path, {"type": "claude", "email": "team@example.com", "access_token": "old", "priority": 9, "proxy_url": "socks5://127.0.0.1:1080"})
        write_json(os.path.join(self.paused, "claude-team-setup-token.json"), {"email": "team@example.com"})

        err429 = urllib.error.HTTPError("https://api.anthropic.com/v1/messages", 429, "Too Many Requests", {}, io.BytesIO(b"{}"))
        with mock.patch.object(reauth.urllib.request, "urlopen", side_effect=err429):
            res = reauth.update_setup_token("team@example.com", VALID_TOKEN, probe=True)

        self.assertTrue(res["ok"])
        self.assertEqual(res["probeStatus"], "rate_limited")
        with open(path, encoding="utf-8") as f:
            saved = json.load(f)
        self.assertEqual(saved["access_token"], VALID_TOKEN)
        self.assertEqual(saved["priority"], 9)
        self.assertFalse(os.path.exists(os.path.join(self.paused, "claude-team-setup-token.json")))
        self.assertEqual(len(os.listdir(self.backups)), 1)

    def test_setup_token_rejects_401_without_overwriting(self):
        path = os.path.join(self.auth, "claude-team-setup-token.json")
        write_json(path, {"type": "claude", "email": "team@example.com", "access_token": "keep_me"})
        err401 = urllib.error.HTTPError("https://api.anthropic.com/v1/messages", 401, "Unauthorized", {}, io.BytesIO(b"{}"))
        with mock.patch.object(reauth.urllib.request, "urlopen", side_effect=err401):
            with self.assertRaises(reauth.ReauthError) as ctx:
                reauth.update_setup_token("team@example.com", VALID_TOKEN, probe=True)
        self.assertEqual(ctx.exception.status, 400)
        with open(path, encoding="utf-8") as f:
            self.assertEqual(json.load(f)["access_token"], "keep_me")

    def test_antigravity_multi_account_switch_toggle_and_project(self):
        write_json(os.path.join(self.auth, "antigravity-a@gmail.com.json"), {"email": "a@gmail.com", "project_id": "p-a", "disabled": False})
        write_json(os.path.join(self.auth, "antigravity-b@gmail.com.json"), {"email": "b@gmail.com", "project_id": "p-b", "disabled": False})
        prov = antigravity.AntigravityProvider()

        with mock.patch.object(mgmt, "request", return_value={"ok": True}):
            code, res = prov.set_primary("b@gmail.com")
            self.assertEqual(code, 200)
            self.assertEqual(res["primary"], "b@gmail.com")
            self.assertTrue(prov._resolve_active_auth_file().endswith("antigravity-b@gmail.com.json"))

            code, _ = prov.set_account_enabled("a@gmail.com", False)
            self.assertEqual(code, 200)
            # Refuses disabling the last enabled AGY account
            code_last, _ = prov.set_account_enabled("b@gmail.com", False)
            self.assertEqual(code_last, 409)

        code_p, _ = prov.set_project_id("b@gmail.com", "enterprise-gcp-42")
        self.assertEqual(code_p, 200)
        with open(os.path.join(self.auth, "antigravity-b@gmail.com.json"), encoding="utf-8") as f:
            self.assertEqual(json.load(f)["project_id"], "enterprise-gcp-42")

    def test_console_api_key_upsert_updates_and_appends(self):
        with open(self.cfg_path, "w", encoding="utf-8") as f:
            f.write(
                "api-keys:\n"
                "  claude:\n"
                "    - name: console-capi1\n"
                "      priority: 1\n"
                "      base-url: https://api.anthropic.com\n"
                "      keys:\n"
                "      - api-key: sk-ant-api03-oldoldoldoldoldoldoldoldoldold\n"
            )
        prov = console_route.ConsoleRouteProvider()
        with mock.patch.object(console_route, "probe_key", return_value=("invalid", "")):
            st, _ = prov.upsert_key(VALID_API_KEY, key_id="capi1", probe=True)
            self.assertEqual(st, 400)

        with mock.patch.object(console_route, "probe_key", return_value=("ok", "AcmeOrg")):
            st1, r1 = prov.upsert_key(VALID_API_KEY, key_id="capi1", probe=True)
            self.assertEqual(st1, 200)
            self.assertFalse(r1["created"])
            st2, r2 = prov.upsert_key(VALID_API_KEY + "2", probe=True)
            self.assertEqual(st2, 200)
            self.assertTrue(r2["created"])
            self.assertEqual(r2["id"], "capi2")
        entries = prov._entries(config_file.read())
        self.assertEqual([e["id"] for e in entries], ["capi1", "capi2"])


if __name__ == "__main__":
    unittest.main()
