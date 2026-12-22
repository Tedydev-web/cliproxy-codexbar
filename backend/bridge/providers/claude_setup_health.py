import datetime
import json
import os
import re
import tempfile
import threading
import time

from core.config import CLIPROXY_HOME
from core.utils import iso_timestamp

_LOG_DIR = os.path.join(CLIPROXY_HOME, "logs")
_CACHE = os.path.join(CLIPROXY_HOME, "claude-setup-revocations.json")
_REVOKED = re.compile(
    rb'^\[(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d)\].*?\b401\s*\|.*?'
    rb'provider=claude\b.*?\bauth_file=(claude-[A-Za-z0-9._@-]+\.json)\b'
    rb'.*?OAuth access token has been revoked\.'
)


class SetupTokenHealth:
    def __init__(self, log_dir=_LOG_DIR, cache_path=_CACHE):
        self.log_dir = log_dir
        self.cache_path = cache_path
        self.lock = threading.Lock()
        self.last_scan = None
        try:
            with open(cache_path, encoding="utf-8") as source:
                self.revoked = {name: stamp for name, stamp in json.load(source).items() if type(stamp) is int}
        except (OSError, ValueError, AttributeError):
            self.revoked = {}

    def refresh(self, generations):
        with self.lock:
            now = time.monotonic()
            if self.last_scan is not None and now - self.last_scan < 30:
                return
            self.last_scan = now
            try:
                rotated = sorted(name for name in os.listdir(self.log_dir) if name.startswith("main-") and name.endswith(".log"))
            except OSError:
                rotated = []
            found = {name: stamp for name, stamp in self.revoked.items() if name in generations and stamp >= generations[name]}
            for name in [*rotated[-2:], "main.log"]:
                try:
                    with open(os.path.join(self.log_dir, name), "rb") as source:
                        offset = max(0, os.fstat(source.fileno()).st_size - 2 * 1024 * 1024)
                        source.seek(offset)
                        if offset:
                            source.readline()
                        for line in source:
                            match = _REVOKED.search(line)
                            if not match:
                                continue
                            stamp = int(datetime.datetime.fromisoformat(match[1].decode("ascii")).timestamp())
                            token_file = match[2].decode("ascii")
                            if token_file in generations and stamp >= generations[token_file]:
                                found[token_file] = max(found.get(token_file, 0), stamp)
                except (OSError, ValueError, OverflowError):
                    continue
            if found == self.revoked:
                return
            self.revoked = found
            try:
                with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=os.path.dirname(self.cache_path), delete=False) as target:
                    json.dump(found, target)
                    pending = target.name
                try:
                    os.replace(pending, self.cache_path)
                finally:
                    if os.path.exists(pending):
                        os.unlink(pending)
            except OSError:
                pass

    def status(self, token_file, meta, observed_at=0):
        generation = iso_timestamp(meta.get("last_refresh"))
        with self.lock:
            stamp = self.revoked.get(token_file, 0)
        if stamp and stamp >= generation:
            return "revoked"
        expiry = iso_timestamp(meta.get("expired"))
        if expiry and expiry <= time.time():
            return "expired"
        if observed_at and observed_at >= generation:
            return "working"
        return "unknown"
