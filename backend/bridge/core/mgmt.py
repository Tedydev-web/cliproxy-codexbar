import json
import time
import urllib.error
import urllib.request

from core.config import MGMT_HOST, MGMT_PORT, MGMT_SECRET

ROUTES = {
    "credentials": ("/v8/management/credentials", "/v0/management/auth-files"),
    "credentials_fields": ("/v8/management/credentials/fields", "/v0/management/auth-files/fields"),
    "credentials_refresh": ("/v8/management/credentials/refresh", "/v0/management/auth-files/refresh"),
    "usage_queue": ("/v8/management/observability/usage/queue", "/v0/management/usage-queue"),
}
V8_RETRY_SEC = 3600
_legacy_until = {}


class MgmtError(Exception):
    def __init__(self, status, body):
        super().__init__(f"HTTP {status}: {body[:120]}")
        self.status = status
        self.body = body


def _is_json(body):
    try:
        json.loads(body)
        return True
    except ValueError:
        return False


def _call(path, method, body, timeout):
    data = json.dumps(body).encode("utf-8") if body is not None else None
    req = urllib.request.Request(
        f"http://{MGMT_HOST}:{MGMT_PORT}{path}",
        data=data,
        method=method,
        headers={"Authorization": f"Bearer {MGMT_SECRET}", "Content-Type": "application/json"},
    )
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            raw = resp.read().decode("utf-8")
    except urllib.error.HTTPError as e:
        raise MgmtError(e.code, e.read().decode("utf-8", "replace"))
    return json.loads(raw) if raw else {}


def request(kind, method="GET", body=None, timeout=3, query=""):
    v8, v0 = ROUTES[kind]
    suffix = f"?{query}" if query else ""
    now = time.time()
    if _legacy_until.get(kind, 0) <= now:
        try:
            return _call(v8 + suffix, method, body, timeout)
        except MgmtError as e:
            if e.status != 404 or _is_json(e.body):
                raise
            _legacy_until[kind] = now + V8_RETRY_SEC
    return _call(v0 + suffix, method, body, timeout)


def call_v0(path, method="GET", body=None, timeout=10):
    return _call("/v0/management" + path, method, body, timeout)


def call_v8(path, method="GET", body=None, timeout=10):
    return _call("/v8/management" + path, method, body, timeout)


def find_credential(auth_file=None, email=None, provider=None, timeout=3):
    data = request("credentials", timeout=timeout)
    files = data.get("files") if isinstance(data, dict) else None
    if not isinstance(files, list):
        return None
    want_file = str(auth_file or "").strip()
    want_email = str(email or "").strip().lower()
    want_provider = str(provider or "").strip().lower()
    if want_file:
        for item in files:
            name = str(item.get("name") or item.get("id") or "")
            if name == want_file:
                return item
    if want_email:
        for item in files:
            item_provider = str(item.get("provider") or item.get("type") or "").strip().lower()
            if want_provider and item_provider and item_provider != want_provider:
                continue
            item_email = str(item.get("email") or item.get("account") or "").strip().lower()
            name = str(item.get("name") or item.get("id") or "").strip().lower()
            if item_email == want_email or want_email in name:
                return item
    return None


def reset_cooldown(auth_index=None, auth_file=None, email=None, provider=None, reset_all=False, timeout=5):
    if reset_all:
        res = call_v8("/routing/cooldown/reset", "POST", {"all": True}, timeout=timeout)
        return {"ok": True, "all": True, "response": res}
    resolved_index = str(auth_index or "").strip()
    resolved_file = str(auth_file or "").strip()
    if not resolved_index:
        cred = find_credential(auth_file=resolved_file, email=email, provider=provider, timeout=timeout)
        if cred:
            resolved_index = str(cred.get("auth_index") or cred.get("authIndex") or "").strip()
            if not resolved_file:
                resolved_file = str(cred.get("name") or cred.get("id") or "").strip()
    if not resolved_index:
        raise MgmtError(404, '{"error":"auth_index not found for credential"}')
    res = call_v8("/routing/cooldown/reset", "POST", {"auth_index": resolved_index}, timeout=timeout)
    return {
        "ok": True,
        "auth_index": resolved_index,
        "auth_file": resolved_file,
        "response": res,
    }


def reset_state():
    _legacy_until.clear()
