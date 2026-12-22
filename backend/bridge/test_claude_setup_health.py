import datetime
import os
from pathlib import Path
import tempfile
import unittest
from unittest import mock

os.environ.setdefault("CLIPROXY_MANAGEMENT_SECRET", "fixture")
from providers.claude_setup_health import SetupTokenHealth
from providers.claude_usage_extras import UsageAuthRejected, UsageExtrasCache


class SetupTokenHealthTest(unittest.TestCase):
    def test_revocation_survives_log_rotation_and_clears_for_replacement(self):
        name = "claude-fixture-setup-token.json"
        event = "2026-12-22 13:09:38"
        stamp = int(datetime.datetime.fromisoformat(event).timestamp())
        old = {"last_refresh": datetime.datetime.fromtimestamp(stamp - 3600).astimezone().isoformat()}
        new = {"last_refresh": datetime.datetime.fromtimestamp(stamp + 900).astimezone().isoformat()}
        with tempfile.TemporaryDirectory() as tmp:
            log = Path(tmp) / "main.log"
            cache = str(Path(tmp) / "revoked.json")
            log.write_text(
                f"[{event}] [req] [warn ] [conductor_execution.go:4606] 401 | upstream execution failed: "
                f"provider=claude model=claude-opus auth=provider=claude auth_file={name} "
                'err={"error":{"type":"authentication_error","message":"OAuth access token has been revoked."}}\n',
                encoding="utf-8",
            )
            health = SetupTokenHealth(tmp, cache)
            health.refresh({name: stamp - 3600})
            self.assertEqual(health.status(name, old, stamp + 10), "revoked")
            log.unlink()
            restarted = SetupTokenHealth(tmp, cache)
            restarted.refresh({name: stamp - 3600})
            self.assertEqual(restarted.status(name, old), "revoked")
            self.assertEqual(restarted.status(name, new, stamp + 10), "unknown")
            self.assertEqual(restarted.status(name, new, stamp + 901), "working")

    def test_reader_status_uses_its_own_requests(self):
        fetch = mock.Mock(side_effect=[{"seven_day": {}}, UsageAuthRejected(), {"seven_day": {}}])
        cache = UsageExtrasCache(fetcher=fetch, sampler=lambda *_: None)
        name = "claude-fixture-oauth-quota.json"
        self.assertEqual(cache.reader_status(None), "missing")
        self.assertEqual(cache.reader_status(name), "unknown")
        cache.refresh(name)
        self.assertEqual(cache.reader_status(name), "working")
        cache.refresh(name)
        self.assertEqual(cache.reader_status(name), "rejected")
        cache.refresh(name)
        self.assertEqual(cache.reader_status(name), "working")
        cache.record_rate_limit(name, "240")
        self.assertEqual(cache.reader_status(name), "rate_limited")
