import json
import os
import shutil
import sys
import tempfile
import unittest
from unittest import mock

os.environ.setdefault("CLIPROXY_MANAGEMENT_SECRET", "test")
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from core import mgmt  # noqa: E402
from providers import antigravity  # noqa: E402


class FakeResponse:
    def __init__(self, payload):
        self._raw = json.dumps(payload).encode("utf-8")

    def read(self):
        return self._raw

    def __enter__(self):
        return self

    def __exit__(self, *args):
        return False


class AntigravityMultiAccountTest(unittest.TestCase):
    def setUp(self):
        self.root = tempfile.mkdtemp()
        self.auth_dir = os.path.join(self.root, "auth")
        os.makedirs(self.auth_dir)
        self.accounts_file = os.path.join(self.root, "accounts.json")
        self.addCleanup(shutil.rmtree, self.root, True)

        self._write_auth("a@example.com", token="tok-a", project="proj-a")
        self._write_auth("b@example.com", token="tok-b", project="proj-b")
        self._write_auth("c@example.com", token="tok-c", project="proj-c", disabled=True)

    def _write_auth(self, email, token, project, disabled=False):
        path = os.path.join(self.auth_dir, f"antigravity-{email}.json")
        with open(path, "w", encoding="utf-8") as f:
            json.dump({
                "email": email,
                "access_token": token,
                "expired": "2099-01-01T00:00:00+00:00",
                "project_id": project,
                "disabled": disabled,
            }, f)
        return path

    def test_set_order_persists_drain_order_and_file_priorities(self):
        with mock.patch.object(antigravity, "CLIPROXY_HOME", self.root), \
                mock.patch.object(antigravity, "AUTH_DIR", self.auth_dir), \
                mock.patch.object(antigravity, "ACCOUNTS_FILE", self.accounts_file), \
                mock.patch.object(mgmt, "request", return_value={"ok": True}) as mgmt_req:
            provider = antigravity.AntigravityProvider()
            status, res = provider.set_order(["b@example.com", "c@example.com", "a@example.com"])

        self.assertEqual(status, 200)
        self.assertEqual(res["order"], ["b@example.com", "c@example.com", "a@example.com"])
        with open(self.accounts_file, "r", encoding="utf-8") as f:
            saved = json.load(f)
        self.assertEqual(
            saved["providers"]["agy"]["drainOrder"]["orderedIds"],
            ["b@example.com", "c@example.com", "a@example.com"],
        )
        with open(os.path.join(self.auth_dir, "antigravity-b@example.com.json"), "r", encoding="utf-8") as f:
            self.assertEqual(json.load(f)["priority"], 4)
        with open(os.path.join(self.auth_dir, "antigravity-a@example.com.json"), "r", encoding="utf-8") as f:
            self.assertEqual(json.load(f)["priority"], 2)
        self.assertEqual(mgmt_req.call_count, 3)

        with mock.patch.object(antigravity, "CLIPROXY_HOME", self.root), \
                mock.patch.object(antigravity, "AUTH_DIR", self.auth_dir), \
                mock.patch.object(antigravity, "ACCOUNTS_FILE", self.accounts_file):
            ordered = provider.list_accounts()
        self.assertEqual([a["email"] for a in ordered], ["b@example.com", "c@example.com", "a@example.com"])

    def test_get_quota_probes_all_enabled_accounts_and_skips_disabled(self):
        seen_tokens = []

        def fake_urlopen(req, timeout=5):
            auth = req.headers.get("Authorization", "")
            seen_tokens.append(auth)
            url = req.full_url
            if "tok-a" in auth:
                if "retrieveUserQuotaSummary" in url:
                    return FakeResponse({
                        "userTier": "PRO",
                        "groups": [
                            {"displayName": "Gemini", "buckets": [
                                {"bucketId": "gemini-5h", "window": "5h", "remainingFraction": 0.0, "resetTime": "2099-01-01T05:00:00Z"},
                                {"bucketId": "gemini-weekly", "window": "weekly", "remainingFraction": 0.30, "resetTime": "2099-01-05T00:00:00Z"},
                            ]},
                        ],
                    })
                return FakeResponse({"buckets": [], "models": {}})
            if "tok-b" in auth:
                if "retrieveUserQuotaSummary" in url:
                    return FakeResponse({
                        "userTier": "ULTRA",
                        "groups": [
                            {"displayName": "Gemini", "buckets": [
                                {"bucketId": "gemini-5h", "window": "5h", "remainingFraction": 0.85, "resetTime": "2099-01-01T04:00:00Z"},
                                {"bucketId": "gemini-weekly", "window": "weekly", "remainingFraction": 0.62, "resetTime": "2099-01-06T00:00:00Z"},
                            ]},
                        ],
                    })
                return FakeResponse({"buckets": [], "models": {}})
            raise AssertionError(f"unexpected token probed: {auth}")

        with mock.patch.object(antigravity, "CLIPROXY_HOME", self.root), \
                mock.patch.object(antigravity, "AUTH_DIR", self.auth_dir), \
                mock.patch.object(antigravity, "ACCOUNTS_FILE", self.accounts_file), \
                mock.patch.object(antigravity.urllib.request, "urlopen", side_effect=fake_urlopen):
            provider = antigravity.AntigravityProvider()
            res = provider.get_quota()

        self.assertFalse(any("tok-c" in t for t in seen_tokens))
        self.assertEqual(res["email"], "b@example.com")
        self.assertEqual(res["tier"], "Ultra")
        self.assertEqual(res["gemini"]["five_hour_remaining"], 85)
        self.assertEqual(res["gemini"]["weekly_remaining"], 62)

        by_email = {a["email"]: a for a in res["accounts"]}
        self.assertEqual(by_email["a@example.com"]["gemini_5h_used"], 100)
        self.assertFalse(by_email["a@example.com"]["is_available"])
        self.assertTrue(by_email["a@example.com"]["quota_loaded"])

        self.assertEqual(by_email["b@example.com"]["gemini_5h_used"], 15)
        self.assertEqual(by_email["b@example.com"]["gemini_weekly_used"], 38)
        self.assertEqual(by_email["b@example.com"]["tier"], "Ultra")
        self.assertTrue(by_email["b@example.com"]["is_available"])

        self.assertTrue(by_email["c@example.com"]["disabled"])
        self.assertFalse(by_email["c@example.com"]["quota_loaded"])
        self.assertFalse(by_email["c@example.com"]["is_available"])

    def test_probe_http_403_extracts_google_reason_and_message(self):
        import io
        import urllib.error

        err_body = json.dumps({
            "error": {
                "code": 403,
                "message": "Verify your account to continue.",
                "status": "PERMISSION_DENIED",
                "details": [{"reason": "VALIDATION_REQUIRED"}],
            }
        }).encode("utf-8")

        def fail_403(req, timeout=5):
            raise urllib.error.HTTPError(req.full_url, 403, "Forbidden", {}, io.BytesIO(err_body))

        with mock.patch.object(antigravity, "CLIPROXY_HOME", self.root), \
                mock.patch.object(antigravity, "AUTH_DIR", self.auth_dir), \
                mock.patch.object(antigravity, "ACCOUNTS_FILE", self.accounts_file), \
                mock.patch.object(antigravity.urllib.request, "urlopen", side_effect=fail_403):
            provider = antigravity.AntigravityProvider()
            res = provider.get_quota()

        by_email = {a["email"]: a for a in res["accounts"]}
        self.assertTrue(by_email["a@example.com"]["is_probe_error"])
        self.assertIn("HTTP 403", by_email["a@example.com"]["error_hint"])
        self.assertIn("VALIDATION_REQUIRED", by_email["a@example.com"]["error_hint"])
        self.assertIn("Verify your account", by_email["a@example.com"]["error_hint"])

    def test_paid_tier_from_auth_file_overrides_current_tier_and_falls_back_to_load_code_assist(self):
        with open(os.path.join(self.auth_dir, "antigravity-a@example.com.json"), "r+", encoding="utf-8") as f:
            d = json.load(f)
            d["current_tier"] = "free-tier"
            d["paid_tier"] = "g1-ultra-tier"
            f.seek(0)
            json.dump(d, f)
            f.truncate()

        def fake_urlopen(req, timeout=5):
            if "loadCodeAssist" in req.full_url:
                if "tok-a" in req.headers.get("Authorization", ""):
                    raise AssertionError("should not call loadCodeAssist when paid_tier is already in auth file")
                return FakeResponse({"paidTier": {"id": "g1-ultra-tier", "name": "Google AI Ultra"}})
            return FakeResponse({"groups": [], "buckets": [], "models": {}})

        with mock.patch.object(antigravity, "CLIPROXY_HOME", self.root), \
                mock.patch.object(antigravity, "AUTH_DIR", self.auth_dir), \
                mock.patch.object(antigravity, "ACCOUNTS_FILE", self.accounts_file), \
                mock.patch.object(antigravity.urllib.request, "urlopen", side_effect=fake_urlopen):
            provider = antigravity.AntigravityProvider()
            res = provider.get_quota()

        by_email = {a["email"]: a for a in res["accounts"]}
        self.assertEqual(res["tier"], "Ultra")
        self.assertEqual(by_email["a@example.com"]["tier"], "Ultra")
        self.assertEqual(by_email["b@example.com"]["tier"], "Ultra")

    def test_pro_plus_badge_when_carbon_or_neon_available_and_plain_pro_for_hydrogen_only(self):
        with open(os.path.join(self.auth_dir, "antigravity-a@example.com.json"), "r+", encoding="utf-8") as f:
            d = json.load(f)
            d["paid_tier"] = "g1-pro-tier"
            d["antigravity_capability_hints"] = {
                "modelThinkingLevels": {
                    "gemini-4-carbon-high": "high",
                    "gemini-4-neon-xhigh": "xhigh",
                    "gemini-4-hydrogen-high": "high",
                }
            }
            f.seek(0)
            json.dump(d, f)
            f.truncate()

        with open(os.path.join(self.auth_dir, "antigravity-b@example.com.json"), "r+", encoding="utf-8") as f:
            d = json.load(f)
            d["paid_tier"] = "g1-pro-tier"
            d["antigravity_capability_hints"] = {
                "modelThinkingLevels": {
                    "gemini-4-hydrogen-high": "high",
                    "gemini-3-flash": "high",
                }
            }
            f.seek(0)
            json.dump(d, f)
            f.truncate()

        with mock.patch.object(antigravity, "CLIPROXY_HOME", self.root), \
                mock.patch.object(antigravity, "AUTH_DIR", self.auth_dir), \
                mock.patch.object(antigravity, "ACCOUNTS_FILE", self.accounts_file), \
                mock.patch.object(antigravity.urllib.request, "urlopen", return_value=FakeResponse({"groups": [], "buckets": [], "models": {}})):
            provider = antigravity.AntigravityProvider()
            res = provider.get_quota()

        by_email = {a["email"]: a for a in res["accounts"]}
        self.assertEqual(res["tier"], "Pro+")
        self.assertEqual(by_email["a@example.com"]["tier"], "Pro+")
        self.assertEqual(by_email["a@example.com"]["model_tags"], ["Neon", "Carbon", "Hydrogen"])
        self.assertEqual(by_email["b@example.com"]["tier"], "Pro")
        self.assertEqual(by_email["b@example.com"]["model_tags"], ["Hydrogen"])


if __name__ == "__main__":
    unittest.main()
