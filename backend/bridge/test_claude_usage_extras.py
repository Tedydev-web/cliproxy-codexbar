import datetime
import json
import os
import sys
import tempfile
import time
import unittest
from unittest import mock

os.environ.setdefault("CLIPROXY_MANAGEMENT_SECRET", "test")
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import providers.claude as claude  # noqa: E402
import providers.claude_usage_extras as ex  # noqa: E402


def iso_in(seconds):
    return (datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(seconds=seconds)).isoformat()


def usage_payload(**over):
    base = {
        "five_hour": {"utilization": 10.0, "resets_at": iso_in(3600)},
        "seven_day": {"utilization": 77.0, "resets_at": iso_in(86400)},
        "limits": [
            {"kind": "weekly_all", "group": "weekly", "percent": 77, "scope": None},
            {"kind": "weekly_scoped", "group": "weekly", "percent": 20, "scope": {"model": {"id": None, "display_name": "Fable"}}, "resets_at": iso_in(3 * 86400 + 3600)},
        ],
        "iguana_necktie": {"limit_dollars": 250, "used_dollars": 150.0, "remaining_dollars": 100.0, "resets_at": iso_in(86400), "locked_reason": None},
        "extra_usage": {"is_enabled": False, "spend_limit_reached": False},
    }
    base.update(over)
    return base


class ParseTest(unittest.TestCase):
    def test_parse_extras_shapes(self):
        out = ex.parse_extras(usage_payload())
        self.assertEqual(out["scoped_weekly"][0]["model"], "Fable")
        self.assertEqual(out["scoped_weekly"][0]["used"], 20.0)
        self.assertRegex(out["scoped_weekly"][0]["reset_text"], r"^3d \dh$")
        self.assertEqual(out["cloud_credits"]["remaining"], 100.0)
        self.assertEqual(out["extra_usage"], {"enabled": False, "limit_reached": False})

    def test_all_models_scope_and_bad_credit_are_dropped(self):
        data = usage_payload(limits=[{"kind": "weekly_scoped", "group": "weekly", "percent": 5, "scope": {"model": {"display_name": "All models"}}}],
                             iguana_necktie={"limit_dollars": 250, "remaining_dollars": 900})
        out = ex.parse_extras(data)
        self.assertNotIn("scoped_weekly", out)
        self.assertNotIn("cloud_credits", out)


class CacheTest(unittest.TestCase):
    def make(self, fetcher):
        return ex.UsageExtrasCache(fetcher=fetcher, lister=lambda: ["claude-a.json"], sampler=lambda *a: None)

    def test_get_empty_until_refreshed_and_never_fetches(self):
        fetcher = mock.Mock(return_value=usage_payload())
        cache = self.make(fetcher)
        self.assertEqual(cache.get("claude-a.json"), {})
        fetcher.assert_not_called()
        cache.refresh("claude-a.json")
        self.assertEqual(cache.get("claude-a.json")["scoped_weekly"][0]["model"], "Fable")
        self.assertEqual(cache.get(None), {})

    def test_failed_fetch_keeps_previous_and_marks_stale_when_old(self):
        results = iter([usage_payload(), None])
        cache = self.make(lambda f: next(results))
        cache.refresh("claude-a.json")
        cache.refresh("claude-a.json")
        self.assertNotIn("extras_stale", cache.get("claude-a.json"))
        cache._data["claude-a.json"]["at"] = time.time() - 4 * ex.REFRESH_SEC
        self.assertTrue(cache.get("claude-a.json")["extras_stale"])
        cache._data["claude-a.json"]["at"] = time.time() - ex.MAX_AGE_SEC - 5
        self.assertEqual(cache.get("claude-a.json"), {})

    def test_retry_after_blocks_fetch_until_deadline_across_restart(self):
        fetcher = mock.Mock(side_effect=[ex.UsageRateLimited("2393"), usage_payload()])
        with tempfile.TemporaryDirectory() as tmp, mock.patch.object(ex.time, "time", return_value=10_000) as clock:
            path = os.path.join(tmp, "extras.json")
            cache = ex.UsageExtrasCache(fetcher=fetcher, cache_file=path, sampler=lambda *args: None)
            cache.refresh("claude-a.json")
            cache = ex.UsageExtrasCache(fetcher=fetcher, cache_file=path, sampler=lambda *args: None)
            cache.invalidate("claude-a.json")
            cache.refresh("claude-a.json")
            fetcher.assert_called_once_with("claude-a.json")
            self.assertEqual(cache.get("claude-a.json")["reset_credits_retry_at"], 12_393)
            self.assertEqual(cache.get("claude-b.json"), {})
            clock.return_value = 12_393
            cache.refresh("claude-a.json")
            self.assertEqual(fetcher.call_count, 2)
            self.assertNotIn("reset_credits_retry_at", cache.get("claude-a.json"))

    def test_refresh_all_drops_removed_files(self):
        files = ["claude-a.json", "claude-b.json"]
        cache = ex.UsageExtrasCache(fetcher=lambda f: usage_payload(), lister=lambda: files, sampler=lambda *a: None)
        with mock.patch.object(ex, "STAGGER_SEC", 0):
            cache.refresh_all()
            files.remove("claude-b.json")
            cache.refresh_all()
        self.assertEqual(cache.get("claude-b.json"), {})
        self.assertTrue(cache.get("claude-a.json"))

    def test_sample_log_writes_only_on_change(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, "samples.jsonl")
            with mock.patch.object(ex, "SAMPLES_FILE", path):
                ex.log_sample("claude-a.json", usage_payload())
                ex.log_sample("claude-a.json", usage_payload())
                ex.log_sample("claude-a.json", usage_payload(iguana_necktie={"limit_dollars": 250, "used_dollars": 160.0, "remaining_dollars": 90.0}))
            lines = open(path).read().strip().splitlines()
            self.assertEqual(len(lines), 2)
            self.assertEqual(json.loads(lines[1])["used_dollars"], 160.0)
            self.assertEqual(oct(os.stat(path).st_mode & 0o777), "0o600")


class PoolWithExtrasTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.auth = os.path.join(self.tmp.name, "auth")
        os.makedirs(self.auth)
        self.accounts = os.path.join(self.tmp.name, "accounts.json")
        for p in (mock.patch.object(claude, "AUTH_DIR", self.auth), mock.patch.object(claude, "ACCOUNTS_FILE", self.accounts)):
            p.start()
            self.addCleanup(p.stop)
        self.addCleanup(self.tmp.cleanup)
        self.cache = ex.UsageExtrasCache(fetcher=lambda f: None, lister=lambda: [], sampler=lambda *a: None)
        self.provider = claude.ClaudePoolProvider(extras_cache=self.cache)
        self.provider.get_plan_tier = lambda email: "Ultra"
        self.provider._auth_disabled_map = lambda: {}
        year = (datetime.datetime.now().astimezone() + datetime.timedelta(days=365)).isoformat()
        with open(os.path.join(self.auth, "claude-s.json"), "w") as f:
            json.dump({"access_token": "x", "refresh_token": "", "expired": year, "email": "s@real"}, f)
        with open(self.accounts, "w") as f:
            json.dump({"providers": {"claude": {"accounts": {"s@x": {"tokenFile": "claude-s.json"}}, "drainOrder": {"orderedIds": ["s@x"]}}}}, f)
        self.provider.fetch_passive_quota = lambda: {}
        self.provider._oauth_reader_file = lambda *a: "claude-s-reader.json"

    def row(self):
        return self.provider.get_pool_status()[0]

    def put(self, data):
        self.cache._data["claude-s-reader.json"] = {"at": time.time(), "extras": ex.parse_extras(data)}

    def test_fresh_passive_gets_oauth_extras(self):
        self.put(usage_payload())
        fresh = {"claude-s.json": {"used_5h": 30, "reset_5h": "a", "reset_5h_ts": int(time.time()) + 600,
                                   "used_weekly": 10, "reset_weekly": "b", "reset_weekly_ts": int(time.time()) + 6000, "age_sec": 5}}
        self.provider.fetch_passive_quota = lambda: fresh
        r = self.row()
        self.assertEqual((r["source"], r["used_5h"]), ("passive", 30))
        self.assertEqual(r["scoped_weekly"][0]["model"], "Fable")
        self.assertEqual(r["cloud_credits"]["limit"], 250.0)

    def test_pool_avoids_oauth_reader_during_persisted_retry_after(self):
        token_file = "claude-s-reader.json"
        with open(os.path.join(self.auth, token_file), "w") as f:
            json.dump({"access_token": "fixture"}, f)
        self.cache.record_rate_limit(token_file, "2393")
        now = int(time.time())
        self.provider._header_probe = lambda _: {
            "used_5h": 5, "reset_5h": "", "reset_5h_ts": now + 600,
            "used_weekly": 6, "reset_weekly": "", "reset_weekly_ts": now + 6000,
        }
        with mock.patch.object(claude.urllib.request, "urlopen") as oauth:
            row = self.row()
        oauth.assert_not_called()
        self.assertEqual(row["source"], "header-probe")
        self.assertEqual(row["reset_credits_status"], "stale")
        self.assertGreater(row["reset_credits_retry_at"], now)
        self.assertNotIn("reset_credits", row)

    def test_header_probe_used_when_no_reader_and_no_extras(self):
        self.provider._oauth_reader_file = lambda *a: None
        probe = {"used_5h": 5, "reset_5h": "", "reset_5h_ts": int(time.time()) + 600,
                 "used_weekly": 6, "reset_weekly": "", "reset_weekly_ts": int(time.time()) + 6000}
        self.provider._header_probe = lambda tf: probe
        r = self.row()
        self.assertEqual((r["source"], r["used_5h"]), ("header-probe", 5))
        self.assertNotIn("cloud_credits", r)
        self.assertNotIn("web_error", r)


if __name__ == "__main__":
    unittest.main()
