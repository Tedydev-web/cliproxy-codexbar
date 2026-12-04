import json
import os
import tempfile
import unittest

from providers.notify_state import NotifyStateProvider


class NotifyStateProviderTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp()
        self.prov = NotifyStateProvider(state_dir=self.tmp)

    def test_empty_state_dir_returns_clean_summary(self):
        s = self.prov.get_summary(now=1764800000)
        self.assertIsNone(s["silence"])
        self.assertEqual(s["open_incidents"], [])
        self.assertEqual(s["recent_24h"], {"sent": 0, "loud": 0, "silenced": 0, "failed": 0})

    def test_set_and_clear_silence(self):
        t0 = 1764800000
        code, res = self.prov.set_silence(minutes=30, reason="Đổi router", now=t0)
        self.assertEqual(code, 200)
        self.assertEqual(res["silence"]["until"], t0 + 1800)
        self.assertEqual(res["silence"]["reason"], "Đổi router")

        s = self.prov.get_summary(now=t0 + 60)
        self.assertEqual(s["silence"]["until"], t0 + 1800)

        # Expired after 31 minutes
        s_exp = self.prov.get_summary(now=t0 + 1860)
        self.assertIsNone(s_exp["silence"])

        code, res = self.prov.set_silence(clear=True, now=t0 + 60)
        self.assertEqual(code, 200)
        self.assertIsNone(res["silence"])
        self.assertFalse(os.path.exists(os.path.join(self.tmp, "silence.json")))

    def test_invalid_minutes_rejected(self):
        self.assertEqual(self.prov.set_silence(minutes=0)[0], 400)
        self.assertEqual(self.prov.set_silence(minutes=99999)[0], 400)
        self.assertEqual(self.prov.set_silence(minutes="abc")[0], 400)

    def test_reads_open_incidents_and_24h_logs(self):
        t0 = 1764800000
        with open(os.path.join(self.tmp, "notify-threads.json"), "w", encoding="utf-8") as f:
            json.dump({
                "watch-homelab": {"status": "open", "opened_at": t0 - 300, "reopen_count": 1, "messages": {"1": 10}},
                "watch-egress": {"status": "closed", "opened_at": t0 - 900, "closed_at": t0 - 600, "messages": {"1": 11}},
            }, f)
        with open(os.path.join(self.tmp, "notify.jsonl"), "w", encoding="utf-8") as f:
            for rec in (
                {"ts": t0 - 90000, "title": "Old", "severity": "info", "outcome": "sent", "quiet": True},
                {"ts": t0 - 300, "title": "Homelab mất kết nối", "severity": "critical", "outcome": "sent", "quiet": False},
                {"ts": t0 - 120, "title": "Đĩa 85%", "severity": "warning", "outcome": "silenced", "quiet": True},
            ):
                f.write(json.dumps(rec, ensure_ascii=False) + "\n")

        detail = self.prov.get_detail(now=t0)
        self.assertEqual([o["key"] for o in detail["open_incidents"]], ["watch-homelab"])
        self.assertEqual(detail["recent_24h"], {"sent": 1, "loud": 1, "silenced": 1, "failed": 0})
        self.assertEqual(len(detail["recent"]), 2)
        self.assertEqual(detail["recent"][0]["title"], "Đĩa 85%")


if __name__ == "__main__":
    unittest.main()
