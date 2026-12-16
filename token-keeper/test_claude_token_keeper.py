import datetime
import importlib.machinery
import importlib.util
import json
import os
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch, MagicMock
import io
import urllib.error

HERE = os.path.dirname(os.path.abspath(__file__))
loader = importlib.machinery.SourceFileLoader("keeper", os.path.join(HERE, "claude-token-keeper"))
spec = importlib.util.spec_from_loader("keeper", loader)
keeper = importlib.util.module_from_spec(spec)
loader.exec_module(keeper)


class ConsentLifecycleTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.auth = os.path.join(self.tmp.name, "auth")
        os.makedirs(self.auth)
        self.logs, self.alerts = [], []
        keeper.AUTH_DIR = self.auth
        keeper.ACCOUNTS_FILE = os.path.join(self.tmp.name, "accounts.json")
        keeper.log = self.logs.append
        keeper.alert_herdr = lambda title, body: self.alerts.append(title)

    def tearDown(self):
        self.tmp.cleanup()

    def write_accounts(self, accounts):
        with open(keeper.ACCOUNTS_FILE, "w") as f:
            json.dump({"providers": {"claude": {"accounts": accounts}}}, f)

    def write_auth(self, name, refresh_token, expired):
        with open(os.path.join(self.auth, name), "w") as f:
            json.dump({"access_token": "x", "refresh_token": refresh_token, "expired": expired}, f)

    def iso(self, **delta):
        return (datetime.datetime.now().astimezone() + datetime.timedelta(**delta)).isoformat()

    def test_paused_account_is_ignored(self):
        self.write_accounts({"p@x": {"tokenFile": "claude-p.json", "status": "paused", "authorizedAt": self.iso(days=-29)}})
        keeper.check_30day_consent_lifecycle()
        self.assertEqual(self.logs, [])
        self.assertEqual(self.alerts, [])

    def test_setup_token_expiring_within_30_days_alerts(self):
        self.write_auth("claude-s.json", "", self.iso(days=10, hours=1))
        self.write_accounts({"s@x": {"tokenFile": "claude-s.json", "authorizedAt": self.iso(days=-355)}})
        keeper.check_30day_consent_lifecycle()
        self.assertEqual(len(self.alerts), 1)
        self.assertIn("setup-token còn 10 ngày", self.logs[0])

    def test_fresh_setup_token_is_silent(self):
        self.write_auth("claude-s.json", "", self.iso(days=365))
        self.write_accounts({"s@x": {"tokenFile": "claude-s.json", "authorizedAt": self.iso(days=-40)}})
        keeper.check_30day_consent_lifecycle()
        self.assertEqual(self.logs, [])

    def test_oauth_near_30_days_still_alerts(self):
        self.write_auth("claude-o.json", "rt", self.iso(hours=8))
        self.write_accounts({"o@x": {"tokenFile": "claude-o.json", "authorizedAt": self.iso(days=-26)}})
        keeper.check_30day_consent_lifecycle()
        self.assertEqual(len(self.alerts), 1)
        self.assertIn("là hết hạn 28 ngày", self.logs[0])


class RecoveryTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.auth, self.vault, self.paused = (self.root / name for name in ("auth", "vault", "paused"))
        for path in (self.auth, self.vault, self.paused):
            path.mkdir()
        self.target = self.auth / "claude-demo.json"
        self.accounts = self.root / "accounts.json"
        self.logs = []
        settings = patch.multiple(keeper, AUTH_DIR=str(self.auth), BACKUP_VAULT=str(self.vault),
                                  AUTH_PAUSED_DIR=str(self.paused), ACCOUNTS_FILE=str(self.accounts),
                                  MANAGEMENT_SECRET="fixture", log=self.logs.append)
        settings.start()
        self.addCleanup(settings.stop)
        self.setup = dict(type="claude", email="demo@example.invalid", refresh_token="",
                          access_token="synthetic-access-only", expired="2099-01-01T00:00:00Z")
        self.oauth = dict(self.setup, refresh_token="synthetic-refresh-token")
        self.broken = dict(self.setup, access_token="")
        self.write(self.broken)

    def write(self, data):
        self.target.write_text(json.dumps(data))

    def snapshot(self, data, seq=1):
        path = self.vault / f"{self.target.name}.20260101_{seq:06d}.bak"
        path.write_text(json.dumps(data))
        return path

    def restore(self):
        return keeper.restore_latest_from_vault(self.target.name)

    def test_expired_newest_and_corrupt_skipped_for_older_valid_setup(self):
        self.snapshot(self.setup)
        self.snapshot(dict(self.setup, expired="2000-01-01T00:00:00+00:00"), 2)
        self.snapshot(None, 3).write_text("{")
        self.assertTrue(self.restore())
        self.assertEqual(json.loads(self.target.read_bytes()), self.setup)
        self.assertEqual(self.target.stat().st_mode & 0o777, 0o600)
        self.assertFalse(self.restore())

    def test_unusable_or_wrong_identity_never_replaces_destination(self):
        before = self.target.read_bytes()
        near = datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(seconds=45)
        for change in ({"expired": exp} for exp in [None, "2099-01-01", "bad", near.isoformat(),
                                                   "2000-01-01T00:00:00Z"]):
            self.snapshot(dict(self.setup, **change))
            self.assertFalse(self.restore())
        for data in [self.oauth, None, [], dict(self.setup, disabled=True), dict(self.setup, type="other"),
                     dict(self.setup, email="other"), dict(self.setup, access_token=" " * 40),
                     dict(self.setup, access_token=["bad"] * 30), dict(self.oauth, access_token="")]:
            self.snapshot(data)
            self.assertFalse(self.restore())
        self.assertEqual(before, self.target.read_bytes())

    def test_never_resurrect_removed_paused_disabled_or_ambiguous_credentials(self):
        self.snapshot(self.setup)
        self.target.unlink()
        self.assertFalse(self.restore())
        self.assertFalse(self.target.exists())
        self.target.write_text("{")
        self.assertFalse(self.restore())
        for data in [dict(self.broken, disabled=True), dict(self.oauth, access_token=""),
                     dict(self.broken, refresh_token=None), self.setup, dict(self.setup, expired="2000-01-01T00:00:00Z")]:
            self.write(data)
            self.assertFalse(self.restore())
        self.write(self.broken)
        marker = self.paused / self.target.name
        marker.touch()
        self.assertFalse(self.restore())
        marker.unlink()
        for raw in ["{", "[]", json.dumps({"providers":{"claude":{"accounts":{"demo":{
                "status":"paused", "tokenFile":self.target.name}}}}})]:
            self.accounts.write_text(raw)
            self.assertFalse(self.restore())

    def test_links_glob_and_paths_are_not_candidates(self):
        backup = self.snapshot(self.setup)
        other = self.root / "other"
        backup.rename(other)
        backup.symlink_to(other)
        self.assertFalse(self.restore())
        self.assertFalse(keeper.restore_latest_from_vault("../other"))
        self.assertFalse(keeper.restore_latest_from_vault("claude-*.json"))
        backup.unlink()
        self.snapshot(self.setup)
        self.target.unlink()
        self.target.symlink_to(other)
        self.assertFalse(self.restore())
        self.assertTrue(self.target.is_symlink())

    def test_atomic_error_or_concurrent_replacement_preserves_live_file(self):
        self.snapshot(self.setup)
        with patch.object(os, "replace", side_effect=OSError):
            self.assertFalse(self.restore())
        self.assertEqual(json.loads(self.target.read_text()), self.broken)
        self.assertEqual(list(self.auth.iterdir()), [self.target])
        with patch.object(os, "fsync", side_effect=lambda fd: self.write(self.oauth)):
            self.assertFalse(self.restore())
        self.assertEqual(json.loads(self.target.read_text()), self.oauth)

    def test_backup_excludes_oauth_expired_and_broken_data(self):
        for data in [self.oauth, self.broken, dict(self.setup, expired="2000-01-01T00:00:00Z")]:
            self.write(data)
            keeper.backup_tokens()
            self.assertEqual(list(self.vault.iterdir()), [])
        self.write(self.setup)
        keeper.backup_tokens()
        backup, = self.vault.iterdir()
        self.assertEqual(backup.stat().st_mode & 0o777, 0o600)
        self.assertEqual(self.vault.stat().st_mode & 0o777, 0o700)
        self.assertEqual(backup.read_bytes(), self.target.read_bytes())

    def request(self, body, after=None):
        def respond(*args, **kwargs):
            if after:
                self.write(after)
            if isinstance(body, Exception):
                raise body
            result = MagicMock()
            result.__enter__.return_value.read.return_value = json.dumps(body).encode()
            return result
        with patch.object(keeper, "request_api", side_effect=respond):
            return keeper.refresh_single_account(self.target.name, max_retries=1)

    def test_ok_requires_advanced_disk_expiry_and_same_oauth_identity(self):
        original = dict(self.oauth, expired="2000-01-01T00:00:00Z")
        self.snapshot(self.setup)
        for data in [original, self.setup, dict(self.oauth, email="other"), self.broken,
                     dict(self.oauth, disabled=True), dict(self.oauth, access_token="")]:
            self.write(original)
            self.assertFalse(self.request({"ok": True}, data))
            self.assertEqual(json.loads(self.target.read_text()), data)
        self.write(original)
        self.assertTrue(self.request({"ok": True}, self.oauth))
        self.assertFalse(self.request({"ok": True}, self.oauth))

    def test_transient_failures_do_not_replay_or_disclose_secrets(self):
        original = dict(self.oauth, expired="2000-01-01T00:00:00Z")
        self.write(original)
        self.snapshot(self.setup)
        secret = "PRIVATE_TEST_MARKER"
        with patch.object(keeper, "notify_quarantine") as alert:
            for error in [urllib.error.HTTPError("url", 503, secret, {}, io.BytesIO(secret.encode())),
                          {"ok": False, "note": secret}, TimeoutError(secret)]:
                self.assertFalse(self.request(error))
                self.assertEqual(json.loads(self.target.read_text()), original)
            self.assertFalse(self.request(urllib.error.HTTPError("url", 400, secret, {},
                                      io.BytesIO(json.dumps({"error": "invalid_grant", "detail": secret}).encode()))))
            alert.assert_called_once()
            self.assertNotIn(secret, str(alert.call_args_list))
            self.assertNotIn(secret, str(self.logs))

    def test_skip_repair_and_failure_do_not_count_as_refresh(self):
        with patch.object(keeper, "refresh_single_account", side_effect=AssertionError):
            self.write(self.oauth)
            self.assertTrue(keeper.refresh_tokens())
            self.assertIn("refreshed=0 skipped=1", self.logs[-1])
            self.write(self.broken)
            self.snapshot(self.setup)
            self.assertFalse(keeper.refresh_tokens())
            self.assertIn("refreshed=0 skipped=0 restored=1 failed=0", self.logs)
            self.assertEqual(json.loads(self.target.read_text()), self.setup)
            self.write(dict(self.setup, expired="2000-01-01T00:00:00Z"))
            self.assertFalse(keeper.refresh_tokens())

    def test_ambiguous_error_cannot_quarantine_or_change_registry(self):
        self.write(self.oauth)
        registry = {"providers": {"claude": {"accounts": {"demo": {"tokenFile": self.target.name}},
                                             "drainOrder": {"orderedIds": ["demo"]}}}}
        self.accounts.write_text(json.dumps(registry))
        with patch.object(keeper, "notify_quarantine") as alert:
            for body in [b"invalid_grant", b'{"info":"invalid_grant"}', b'{"error":"invalid_client"}']:
                self.assertFalse(self.request(urllib.error.HTTPError("url", 400, "", {}, io.BytesIO(body))))
                self.assertTrue(self.target.exists())
                self.assertEqual(json.loads(self.accounts.read_text()), registry)
                alert.assert_not_called()
            body = b'{"error":"invalid_grant"}'
            self.assertFalse(self.request(urllib.error.HTTPError("url", 400, "", {}, io.BytesIO(body))))
            alert.assert_called_once()
            self.assertTrue((self.paused / self.target.name).is_file())
            provider = json.loads(self.accounts.read_text())["providers"]["claude"]
            self.assertEqual(provider["accounts"]["demo"]["status"], "paused")
            self.assertEqual(provider["drainOrder"]["orderedIds"], [])

    def test_busy_vault_and_duplicate_fields_fail_closed(self):
        backup = self.snapshot(self.setup)
        with keeper.locked_vault():
            self.assertFalse(self.restore())
        backup.write_text('{"disabled":true,"disabled":false,' + json.dumps(self.setup)[1:])
        self.assertFalse(self.restore())
        self.assertEqual(json.loads(self.target.read_text()), self.broken)

    def test_concurrent_login_stops_retries_and_quarantine(self):
        for error in [TimeoutError(), urllib.error.HTTPError("url", 400, "", {}, io.BytesIO(b'{"error":"invalid_grant"}'))]:
            self.write(dict(self.oauth, expired="2000-01-01T00:00:00Z"))
            def login(*args, **kwargs):
                self.write(self.oauth)
                raise error
            with patch.object(keeper, "request_api", side_effect=login) as request, \
                    patch.object(keeper.time, "sleep"), patch.object(keeper, "quarantine_account") as quarantine:
                self.assertFalse(keeper.refresh_single_account(self.target.name))
                request.assert_called_once()
                quarantine.assert_not_called()
                self.assertEqual(json.loads(self.target.read_text()), self.oauth)

    def test_console_health_rejects_wrong_shape_and_redacts_error(self):
        secret = "PRIVATE_TEST_MARKER"
        with patch.object(keeper, "load_console_api_key", return_value="fixture"), \
                patch.object(keeper.subprocess, "run") as alert, patch.object(keeper, "request_api") as request:
            request.return_value.__enter__.return_value.read.return_value = b'{"ok":true}'
            self.assertFalse(keeper.check_capi_health())
            request.side_effect = urllib.error.HTTPError("url", 401, secret, {}, io.BytesIO(secret.encode()))
            self.assertFalse(keeper.check_capi_health())
            self.assertNotIn(secret, str(alert.call_args_list))
            self.assertNotIn(secret, str(self.logs))

    def test_exit_status_propagates_failure(self):
        self.addCleanup(os.umask, os.umask(0o077))
        with patch.object(keeper.sys, "argv", ["keeper"]), patch.object(keeper, "backup_tokens", return_value=True), \
                patch.object(keeper, "check_30day_consent_lifecycle"), patch.object(keeper, "refresh_tokens", return_value=False), \
                patch.object(keeper, "check_capi_health", return_value=True):
            self.assertEqual(keeper.main(), 1)
        with patch.object(keeper.sys, "argv", ["keeper", "--check"]), patch.object(keeper, "check_30day_consent_lifecycle"), \
                patch.object(keeper, "check_capi_health", return_value=False):
            self.assertEqual(keeper.main(), 1)


if __name__ == "__main__":
    unittest.main()
