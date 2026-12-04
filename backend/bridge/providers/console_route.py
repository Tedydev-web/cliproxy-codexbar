import hashlib
import json
import os
import re
import threading
import time
import urllib.error
import urllib.request
from concurrent.futures import ThreadPoolExecutor

from core import config_file
from core.config import PROBE_CACHE_SEC

API = "https://api.anthropic.com/v1"
PROBE_MODEL = "claude-haiku-4-5-20251001"
ID_PATTERN = re.compile(r"^capi\d+$")
ENTRY = re.compile(r"^([ \t]*)-[ \t]+name: console-(capi\d+)\n((?:(?:\1[ \t]+[^\n]*)?\n)*)", re.M)
PRIORITY = re.compile(r"^([ \t]+priority: )(-?\d+)$", re.M)
KEY = re.compile(r"^[ \t]+-[ \t]+api-key: (\S+)\s*$", re.M)
EXCLUDE_BLOCK = re.compile(r"^[ \t]+excluded-models:\n(?:[ \t]*-[ \t]+[^\n]*\n)+", re.M)
BASE_URL_LINE = re.compile(r"^([ \t]+)base-url: [^\n]*\n", re.M)


def is_console_id(value):
    return bool(ID_PATTERN.match(str(value or "")))


def _call(key, path, body=None):
    headers = {"x-api-key": key, "anthropic-version": "2023-06-01", "content-type": "application/json"}
    data = json.dumps(body).encode() if body is not None else None
    try:
        with urllib.request.urlopen(urllib.request.Request(API + path, data=data, headers=headers), timeout=8) as r:
            return r.status, json.loads(r.read().decode() or "{}")
    except urllib.error.HTTPError as e:
        try:
            return e.code, json.loads(e.read().decode() or "{}")
        except Exception:
            return e.code, {}
    except Exception:
        return 0, {}


def probe_key(key, org_cache):
    status, body = _call(key, "/messages", {"model": PROBE_MODEL, "max_tokens": 1, "messages": [{"role": "user", "content": "hi"}]})
    message = ((body.get("error") or {}).get("message") or "").lower()
    if status == 200:
        state = "ok"
    elif "credit balance" in message:
        state = "no_credit"
    elif status in (401, 403):
        state = "invalid"
    elif status == 429:
        state = "rate_limited"
    else:
        state = "error"
    tag = hashlib.sha256(key.encode()).hexdigest()
    if tag not in org_cache and state != "invalid":
        s2, org = _call(key, "/organizations/me")
        if s2 == 200:
            org_cache[tag] = org.get("name", "")
    return state, org_cache.get(tag, "")


class ConsoleRouteProvider:
    def __init__(self):
        self._probe_lock = threading.Lock()
        self._status = {}
        self._org_cache = {}
        self._last_probe = 0.0

    def _read(self):
        return config_file.read()

    def _entries(self, text):
        out = []
        for m in ENTRY.finditer(text):
            body = m.group(3)
            pm = PRIORITY.search(body)
            km = KEY.search(body)
            out.append({
                "id": m.group(2),
                "priority": int(pm.group(2)) if pm else 0,
                "enabled": not EXCLUDE_BLOCK.search(body),
                "key": km.group(1) if km else "",
            })
        return sorted(out, key=lambda e: int(e["id"][4:]))

    def _refresh_status(self, entries):
        now = time.time()
        if now - self._last_probe < PROBE_CACHE_SEC and self._status:
            return
        if not self._probe_lock.acquire(blocking=False):
            return
        try:
            live = [e for e in entries if e["enabled"] and e["key"]]
            with ThreadPoolExecutor(max_workers=max(1, len(live))) as pool:
                results = list(pool.map(lambda e: probe_key(e["key"], self._org_cache), live))
            fresh = {}
            for e, (state, org) in zip(live, results):
                fresh[e["id"]] = {"state": state, "org": org, "checked_at": int(now)}
            self._status = fresh
            self._last_probe = now
        finally:
            self._probe_lock.release()

    def get_keys(self):
        try:
            entries = self._entries(self._read())
        except OSError:
            return []
        self._refresh_status(entries)
        keys = []
        for e in entries:
            st = self._status.get(e["id"], {})
            keys.append({
                "id": e["id"],
                "priority": e["priority"],
                "enabled": e["enabled"],
                "state": st.get("state", "disabled" if not e["enabled"] else "unknown"),
                "org": st.get("org", ""),
                "checked_at": st.get("checked_at", 0),
            })
        return keys

    def _edit(self, edits):
        with config_file.LOCK:
            try:
                text = self._read()
            except OSError as e:
                return 500, {"error": f"config unreadable: {e}"}
            known = {e["id"] for e in self._entries(text)}
            missing = [i for i in edits if i not in known]
            if missing:
                return 404, {"error": f"unknown console key: {missing[0]}"}

            def apply(m):
                fn = edits.get(m.group(2))
                return m.group(0) if not fn else fn(m.group(0))

            config_file.write_in_place(ENTRY.sub(apply, text), text, ".bak-console-route")
        self._last_probe = 0.0
        return 200, {"ok": True}

    def set_priorities(self, mapping):
        if not mapping:
            return 200, {"ok": True}
        edits = {i: (lambda block, p=p: PRIORITY.sub(lambda m: m.group(1) + str(p), block, count=1)) for i, p in mapping.items()}
        return self._edit(edits)

    def set_enabled(self, console_id, enabled):
        def fn(block):
            stripped = EXCLUDE_BLOCK.sub("", block)
            if enabled:
                return stripped
            return BASE_URL_LINE.sub(
                lambda m: m.group(0) + f'{m.group(1)}excluded-models:\n{m.group(1)}  - "*"\n', stripped, count=1
            )

        return self._edit({console_id: fn})

    def upsert_key(self, api_key, key_id=None, probe=True):
        key = str(api_key or "").strip()
        if not key.startswith("sk-ant-api") or len(key) < 30 or any(c.isspace() for c in key):
            return 400, {"ok": False, "error": "Anthropic Console API key phải bắt đầu bằng sk-ant-api..."}

        probe_state, org = ("skipped", "")
        if probe:
            probe_state, org = probe_key(key, self._org_cache)
            if probe_state == "invalid":
                return 400, {"ok": False, "error": "Anthropic từ chối API key này (401/403). Chưa lưu."}

        with config_file.LOCK:
            try:
                text = self._read()
            except OSError as e:
                return 500, {"ok": False, "error": f"Không đọc được config.yaml: {e}"}

            entries = self._entries(text)
            target_id = str(key_id or "").strip()
            known_ids = [e["id"] for e in entries]

            if target_id and target_id in known_ids:
                def repl(m):
                    if m.group(2) != target_id:
                        return m.group(0)
                    return KEY.sub(lambda km: km.group(0).replace(km.group(1), key), m.group(0), count=1)

                new_text = ENTRY.sub(repl, text)
                config_file.write_in_place(new_text, text, ".bak-console-key")
                created = False
            else:
                if target_id and not is_console_id(target_id):
                    return 400, {"ok": False, "error": f"Tên key không hợp lệ: {target_id} (dạng capi1, capi2...)"}
                if not target_id:
                    next_num = max((int(i[4:]) for i in known_ids), default=0) + 1
                    target_id = f"capi{next_num}"
                matches = list(ENTRY.finditer(text))
                if not matches:
                    return 500, {"ok": False, "error": "Không tìm thấy khối console-capi trong config.yaml để thêm mới"}
                last = matches[-1]
                indent = last.group(1)
                sub = indent + "  "
                new_block = (
                    f"{indent}- name: console-{target_id}\n"
                    f"{sub}priority: 1\n"
                    f"{sub}base-url: https://api.anthropic.com\n"
                    f"{sub}keys:\n"
                    f"{sub}- api-key: {key}\n"
                )
                pos = last.end()
                prefix = text[:pos]
                if prefix and not prefix.endswith("\n"):
                    prefix += "\n"
                new_text = prefix + new_block + text[pos:]
                config_file.write_in_place(new_text, text, ".bak-console-key")
                created = True

        self._last_probe = 0.0
        return 200, {"ok": True, "id": target_id, "created": created, "probeState": probe_state, "org": org}
