"""Read Orbiter notification state and toggle maintenance silence."""

import json
import os
import time


def default_state_dir():
    env_dir = os.environ.get("ORBITER_STATE_DIR")
    if env_dir:
        return env_dir
    if os.path.isdir("/var/lib/orbiter"):
        return "/var/lib/orbiter"
    return os.path.expanduser("~/.local/state/orbiter")


class NotifyStateProvider:
    def __init__(self, state_dir=None):
        self.state_dir = state_dir or default_state_dir()

    def _path(self, name):
        return os.path.join(self.state_dir, name)

    def _read_json(self, name, default):
        try:
            with open(self._path(name), encoding="utf-8") as f:
                return json.load(f)
        except (OSError, ValueError):
            return default

    def _active_silence(self, now):
        data = self._read_json("silence.json", None)
        if isinstance(data, dict) and data.get("until", 0) > now:
            return {
                "until": int(data["until"]),
                "reason": str(data.get("reason") or "bảo trì"),
            }
        return None

    def _open_incidents(self):
        threads = self._read_json("notify-threads.json", {})
        if not isinstance(threads, dict):
            return []
        opened = []
        for key, entry in threads.items():
            if isinstance(entry, dict) and entry.get("status") == "open":
                opened.append({
                    "key": key,
                    "opened_at": int(entry.get("opened_at") or 0),
                    "reopen_count": int(entry.get("reopen_count") or 0),
                })
        opened.sort(key=lambda item: item["opened_at"], reverse=True)
        return opened

    def _recent_logs(self, now, limit=15):
        cutoff = now - 86400
        stats = {"sent": 0, "loud": 0, "silenced": 0, "failed": 0}
        items = []
        path = self._path("notify.jsonl")
        try:
            with open(path, encoding="utf-8") as f:
                for line in f:
                    raw = line.strip()
                    if not raw:
                        continue
                    try:
                        rec = json.loads(raw)
                    except ValueError:
                        continue
                    if rec.get("ts", 0) < cutoff:
                        continue
                    outcome = rec.get("outcome", "")
                    if outcome in ("sent", "edited", "merged_reopen"):
                        stats["sent"] += 1
                        if outcome == "sent" and not rec.get("quiet"):
                            stats["loud"] += 1
                    elif outcome == "silenced":
                        stats["silenced"] += 1
                    elif outcome == "failed":
                        stats["failed"] += 1
                    items.append({
                        "ts": int(rec.get("ts") or 0),
                        "title": str(rec.get("title") or rec.get("event") or ""),
                        "severity": str(rec.get("severity") or "info"),
                        "outcome": outcome,
                        "quiet": bool(rec.get("quiet")),
                    })
        except OSError:
            pass
        return stats, list(reversed(items[-limit:]))

    def get_summary(self, now=None):
        now = time.time() if now is None else now
        silence = self._active_silence(now)
        opened = self._open_incidents()
        stats, _ = self._recent_logs(now, limit=1)
        return {
            "silence": silence,
            "open_incidents": [o["key"] for o in opened],
            "recent_24h": stats,
        }

    def get_detail(self, limit=15, now=None):
        now = time.time() if now is None else now
        silence = self._active_silence(now)
        opened = self._open_incidents()
        stats, recent = self._recent_logs(now, limit=limit)
        return {
            "silence": silence,
            "open_incidents": opened,
            "recent_24h": stats,
            "recent": recent,
        }

    def set_silence(self, minutes=None, reason="", clear=False, now=None):
        now = time.time() if now is None else now
        path = self._path("silence.json")
        if clear:
            try:
                os.remove(path)
            except FileNotFoundError:
                pass
            except OSError as e:
                return 500, {"ok": False, "error": str(e)}
            return 200, {"ok": True, "silence": None}

        try:
            mins = int(minutes)
        except (TypeError, ValueError):
            return 400, {"ok": False, "error": "'minutes' must be an integer"}
        if mins < 1 or mins > 10080:
            return 400, {"ok": False, "error": "'minutes' must be between 1 and 10080"}

        payload = {
            "until": int(now + mins * 60),
            "reason": str(reason or "bảo trì (iOS)").strip()[:120],
            "created_at": int(now),
        }
        try:
            os.makedirs(self.state_dir, exist_ok=True)
            tmp = f"{path}.tmp.{os.getpid()}"
            with open(tmp, "w", encoding="utf-8") as f:
                json.dump(payload, f, ensure_ascii=False)
            os.replace(tmp, path)
        except OSError as e:
            return 500, {"ok": False, "error": str(e)}
        return 200, {"ok": True, "silence": {"until": payload["until"], "reason": payload["reason"]}}
