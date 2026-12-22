import os
import re
import sys
import json
import time
import glob
import threading
import urllib.request
import urllib.error
from email.utils import parsedate_to_datetime

from core.config import AUTH_DIR, CLIPROXY_HOME, PROBE_USER_AGENT
from core.utils import fmt_relative_reset_from_iso
from providers.reset_credits import CLAUDE_BETA_HEADER, read_claude_reset_credits

REFRESH_SEC = 300
STAGGER_SEC = 45
MAX_AGE_SEC = 6 * 3600
SAMPLES_FILE = os.path.join(CLIPROXY_HOME, "cloud-credit-samples.jsonl")
CACHE_FILE = os.path.join(CLIPROXY_HOME, "claude-usage-extras-cache.json")
USAGE_URL = "https://api.anthropic.com/api/oauth/usage"
USAGE_EXTRAS_URL = "https://api.anthropic.com/api/oauth/usage?cedar_ember=1&at_wall=1"


class UsageRateLimited(Exception):
    def __init__(self, retry_after):
        self.retry_after = retry_after


class UsageAuthRejected(Exception):
    pass


def retry_deadline(value, now, fallback):
    try:
        return now + max(1, int(value))
    except (ValueError, TypeError):
        try:
            return max(now + 1, parsedate_to_datetime(value).timestamp())
        except (ValueError, TypeError, OverflowError):
            return now + fallback


def num(value):
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return None
    return float(value)


def slug(text):
    return re.sub(r"[^a-z0-9]+", "-", (text or "").lower()).strip("-")


def scoped_weekly(limits):
    out, seen = [], set()
    for entry in limits if isinstance(limits, list) else []:
        if not isinstance(entry, dict) or entry.get("group") != "weekly" or entry.get("kind") != "weekly_scoped":
            continue
        pct = num(entry.get("percent"))
        scope = entry.get("scope") if isinstance(entry.get("scope"), dict) else {}
        model = scope.get("model") if isinstance(scope.get("model"), dict) else {}
        name = (model.get("display_name") or "").strip()
        ident = model.get("id") or name
        if pct is None or not name or "all-models" in slug(name) or slug(ident).endswith("all-models"):
            continue
        key = slug(ident)
        if key in seen:
            continue
        seen.add(key)
        reset = entry.get("resets_at")
        out.append({"model": name, "used": pct, "reset": reset, "reset_text": fmt_relative_reset_from_iso(reset) if reset else ""})
    return out


def cloud_credits(block):
    if not isinstance(block, dict):
        return None
    limit, used, remaining = num(block.get("limit_dollars")), num(block.get("used_dollars")), num(block.get("remaining_dollars"))
    if limit is None or limit <= 0:
        return None
    if remaining is None and used is not None:
        remaining = limit - used
    if remaining is None or remaining < 0 or remaining > limit:
        return None
    return {"limit": limit, "remaining": remaining, "used": limit - remaining,
            "expires_at": block.get("resets_at"), "locked": bool(block.get("locked_reason"))}


def parse_extras(data):
    extra = data.get("extra_usage") if isinstance(data.get("extra_usage"), dict) else {}
    out = {}
    scoped = scoped_weekly(data.get("limits"))
    if scoped:
        out["scoped_weekly"] = scoped
    credits = cloud_credits(data.get("iguana_necktie"))
    if credits:
        out["cloud_credits"] = credits
    if extra:
        out["extra_usage"] = {"enabled": bool(extra.get("is_enabled")), "limit_reached": bool(extra.get("spend_limit_reached"))}
    reset_credits = read_claude_reset_credits(data)
    if reset_credits:
        out["reset_credits"] = reset_credits
    return out


def reader_files():
    out = []
    for path in sorted(glob.glob(os.path.join(AUTH_DIR, "claude-*.json"))):
        try:
            with open(path, "r", encoding="utf-8") as f:
                d = json.load(f)
        except (OSError, ValueError):
            continue
        if d.get("refresh_token") and not d.get("disabled"):
            out.append(os.path.basename(path))
    return out


def fetch_usage(token_file):
    try:
        with open(os.path.join(AUTH_DIR, token_file), "r", encoding="utf-8") as f:
            token = json.load(f).get("access_token")
        headers = {
            "Authorization": f"Bearer {token}",
            "User-Agent": PROBE_USER_AGENT,
            "Accept": "application/json",
            "anthropic-beta": CLAUDE_BETA_HEADER,
        }
        req = urllib.request.Request(USAGE_EXTRAS_URL, headers=headers)
        try:
            with urllib.request.urlopen(req, timeout=8) as resp:
                return json.loads(resp.read().decode("utf-8"))
        except urllib.error.HTTPError as e:
            body_text = ""
            try:
                body_text = e.read().decode("utf-8", "ignore")
            except Exception:
                pass
            if e.code in (400, 403) and "user:profile" not in body_text:
                fallback_req = urllib.request.Request(USAGE_URL, headers={
                    "Authorization": f"Bearer {token}",
                    "User-Agent": PROBE_USER_AGENT,
                    "Accept": "application/json",
                })
                with urllib.request.urlopen(fallback_req, timeout=8) as resp:
                    return json.loads(resp.read().decode("utf-8"))
            raise
    except urllib.error.HTTPError as e:
        retry_after = e.headers.get("Retry-After") if e.headers else None
        suffix = f" (Retry-After: {retry_after})" if retry_after else ""
        print(f"oauth usage extras failed for {token_file}: {e}{suffix}", file=sys.stderr)
        if e.code == 429:
            raise UsageRateLimited(retry_after) from e
        if e.code in (401, 403):
            raise UsageAuthRejected() from e
        return None
    except (OSError, ValueError, urllib.error.URLError) as e:
        print(f"oauth usage extras failed for {token_file}: {e}", file=sys.stderr)
        return None


def log_sample(token_file, data):
    block = data.get("iguana_necktie")
    if not isinstance(block, dict) or num(block.get("used_dollars")) is None:
        return
    sd = data.get("seven_day") or {}
    row = {"t": int(time.time()), "file": token_file.replace(".json", ""), "used_dollars": block.get("used_dollars"),
           "limit_dollars": block.get("limit_dollars"), "resets_at": block.get("resets_at"), "weekly": sd.get("utilization")}
    try:
        last = None
        if os.path.exists(SAMPLES_FILE):
            with open(SAMPLES_FILE, "rb") as f:
                tail = f.read()[-4000:].decode("utf-8", "ignore").strip().splitlines()
            for line in reversed(tail):
                try:
                    prev = json.loads(line)
                except ValueError:
                    continue
                if prev.get("file") == row["file"]:
                    last = prev
                    break
        if last and last.get("used_dollars") == row["used_dollars"] and last.get("weekly") == row["weekly"]:
            return
        fd = os.open(SAMPLES_FILE, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
        with os.fdopen(fd, "a", encoding="utf-8") as f:
            f.write(json.dumps(row) + "\n")
    except OSError as e:
        print(f"cloud credit sample not saved: {e}", file=sys.stderr)


class UsageExtrasCache:
    def __init__(self, fetcher=fetch_usage, lister=reader_files, interval=REFRESH_SEC, sampler=log_sample, cache_file=None):
        self._fetcher = fetcher
        self._lister = lister
        self._interval = interval
        self._sampler = sampler
        self._cache_file = cache_file
        self._data = {}
        self._retry_at = {}
        self._failed_fetches = set()
        self._auth_rejected = set()
        self._lock = threading.Lock()
        self._started = False
        if self._cache_file:
            self._load_disk_cache()

    def _load_disk_cache(self):
        try:
            with open(self._cache_file, "r", encoding="utf-8") as f:
                raw = json.load(f)
            if isinstance(raw, dict):
                now = time.time()
                for k, v in raw.items():
                    if k == "__retry_at__" and isinstance(v, dict):
                        self._retry_at = {name: ts for name, ts in v.items() if isinstance(ts, (int, float)) and ts > now}
                        continue
                    if isinstance(v, dict) and isinstance(v.get("extras"), dict) and now - float(v.get("at") or 0) <= MAX_AGE_SEC:
                        self._data[k] = {"at": float(v["at"]), "extras": v["extras"]}
        except (OSError, ValueError, TypeError):
            pass

    def _save_disk_cache(self):
        if not self._cache_file:
            return
        try:
            with self._lock:
                snapshot = {**self._data, "__retry_at__": self._retry_at}
                os.makedirs(os.path.dirname(self._cache_file), exist_ok=True)
                tmp = f"{self._cache_file}.tmp.{os.getpid()}"
                fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
                with os.fdopen(fd, "w", encoding="utf-8") as f:
                    json.dump(snapshot, f, ensure_ascii=False)
                os.replace(tmp, self._cache_file)
        except OSError:
            pass

    def start(self):
        with self._lock:
            if self._started:
                return
            self._started = True
        threading.Thread(target=self._loop, daemon=True, name="claude-usage-extras").start()

    def _loop(self):
        while True:
            self.refresh_all()
            time.sleep(self._interval)

    def refresh_all(self):
        files = self._lister()
        with self._lock:
            ordered = sorted(files, key=lambda n: (n in self._data, self._data.get(n, {}).get("at", 0)))
        fetched = 0
        for name in ordered:
            with self._lock:
                entry = self._data.get(name)
                recently_fresh = bool(entry) and (time.time() - entry["at"] < self._interval)
            if recently_fresh or self.retry_at(name):
                continue
            if fetched > 0:
                time.sleep(STAGGER_SEC)
            self.refresh(name)
            fetched += 1
        with self._lock:
            for name in list(self._data):
                if name not in files:
                    del self._data[name]
            self._failed_fetches.intersection_update(files)
            self._auth_rejected.intersection_update(files)
            now = time.time()
            self._retry_at = {name: ts for name, ts in self._retry_at.items() if ts > now}
        self._save_disk_cache()

    def ingest(self, token_file, data):
        if not token_file or not isinstance(data, dict):
            return
        extras = parse_extras(data)
        with self._lock:
            self._data[token_file] = {"at": time.time(), "extras": extras}
            self._failed_fetches.discard(token_file)
            self._auth_rejected.discard(token_file)
        self._sampler(token_file, data)
        self._save_disk_cache()

    def record_rate_limit(self, token_file, retry_after):
        deadline = retry_deadline(retry_after, time.time(), self._interval)
        with self._lock:
            self._retry_at[token_file] = max(deadline, self._retry_at.get(token_file, 0))
            self._failed_fetches.add(token_file)
        self._save_disk_cache()

    def retry_at(self, token_file):
        with self._lock:
            deadline = self._retry_at.get(token_file, 0)
        return deadline if deadline > time.time() else 0

    def record_auth_rejection(self, token_file):
        with self._lock:
            self._auth_rejected.add(token_file)
            self._failed_fetches.add(token_file)

    def reader_status(self, token_file):
        if not token_file:
            return "missing"
        if self.retry_at(token_file):
            return "rate_limited"
        with self._lock:
            if token_file in self._auth_rejected:
                return "rejected"
            entry = self._data.get(token_file)
            if token_file in self._failed_fetches or not entry or time.time() - entry["at"] >= 3 * self._interval:
                return "unknown"
            return "working"

    def refresh(self, token_file):
        if self.retry_at(token_file):
            return
        try:
            data = self._fetcher(token_file)
        except UsageRateLimited as error:
            self.record_rate_limit(token_file, error.retry_after)
            return
        except UsageAuthRejected:
            self.record_auth_rejection(token_file)
            return
        if not isinstance(data, dict):
            with self._lock:
                self._failed_fetches.add(token_file)
            return
        self.ingest(token_file, data)

    def get(self, token_file):
        if not token_file:
            return {}
        with self._lock:
            entry = self._data.get(token_file)
            failed = token_file in self._failed_fetches
        now = time.time()
        retry_at = self.retry_at(token_file)
        age = now - entry["at"] if entry else MAX_AGE_SEC + 1
        out = dict(entry["extras"]) if entry and age <= MAX_AGE_SEC else {}
        if retry_at:
            out.update(reset_credits_status="stale", reset_credits_retry_at=int(retry_at))
        if not entry or age > MAX_AGE_SEC:
            return out
        if age > 3 * self._interval:
            out["extras_stale"] = True
        if "reset_credits" in out:
            out["reset_credits_checked_at"] = int(entry["at"])
            if not retry_at:
                out["reset_credits_status"] = "stale" if failed or out.get("extras_stale") else "known"
        return out

    def invalidate(self, token_file=None):
        with self._lock:
            if token_file:
                self._data.pop(token_file, None)
                self._failed_fetches.discard(token_file)
                self._auth_rejected.discard(token_file)
            else:
                self._data.clear()
                self._failed_fetches.clear()
                self._auth_rejected.clear()
