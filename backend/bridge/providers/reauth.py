import json
import os
import re
import shutil
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timedelta, timezone

from core import mgmt
from core.config import ACCOUNTS_FILE, AUTH_DIR, CLIPROXY_HOME

AUTH_PAUSED_DIR = os.path.join(CLIPROXY_HOME, "auth-paused")
BACKUPS_DIR = os.path.join(CLIPROXY_HOME, "backups")
OAUTH_PROXY_URL = os.environ.get("CLIPROXY_OAUTH_PROXY_URL", "").strip()
STATE_TTL_SEC = 600
COMPLETE_WAIT_SEC = 12
MAX_CALLBACK_LEN = 16384
RAW_CODE_RE = re.compile(r"^[A-Za-z0-9._/~:%+-]{8,2048}$")
PROJECT_ID_RE = re.compile(r"[a-z0-9][a-z0-9-]{0,126}[a-z0-9]|[a-z0-9]")

PROVIDER_CONFIG = {
    "claude": {
        "prefix": "claude-",
        "auth_path_v0": "/anthropic-auth-url?is_webui=true",
        "v8_provider": "claude",
        "callback_provider": "anthropic",
        "callback_paths": ("/callback",),
        "redirect_port": 54545,
        "default_redirect_uri": "http://localhost:54545/callback",
        "accounts_key": "claude",
    },
    "antigravity": {
        "prefix": "antigravity-",
        "auth_path_v0": "/antigravity-auth-url?is_webui=true",
        "v8_provider": "antigravity",
        "callback_provider": "antigravity",
        "callback_paths": ("/oauth-callback", "/callback"),
        "redirect_port": 51121,
        "default_redirect_uri": "http://localhost:51121/oauth-callback",
        "accounts_key": "agy",
    },
}

_lock = threading.Lock()
_pending = {}


class ReauthError(Exception):
    def __init__(self, status, message):
        super().__init__(message)
        self.status = status
        self.message = message


def normalize_provider(provider):
    p = str(provider or "claude").strip().lower()
    if p in ("claude", "anthropic"):
        return "claude"
    if p in ("antigravity", "agy", "gemini"):
        return "antigravity"
    raise ReauthError(400, f"Provider không hỗ trợ: {provider}")


def _provider_files(prefix):
    try:
        names = os.listdir(AUTH_DIR)
    except OSError:
        return {}
    out = {}
    for name in names:
        if name.startswith(prefix) and name.endswith(".json"):
            try:
                out[name] = os.stat(os.path.join(AUTH_DIR, name)).st_mtime_ns
            except OSError:
                continue
    return out


def _claude_files():
    return _provider_files("claude-")


def _read_json(path):
    try:
        with open(path, "r", encoding="utf-8") as f:
            data = json.load(f)
        return data if isinstance(data, dict) else {}
    except (OSError, ValueError):
        return {}


def _write_json_atomic(path, data, mode=0o600):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = f"{path}.tmp.{os.getpid()}"
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, mode)
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        json.dump(data, f, indent=2, ensure_ascii=False)
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, path)


def _is_json_text(body):
    try:
        json.loads(body)
        return True
    except (TypeError, ValueError):
        return False


def _mgmt_call(path, method="GET", body=None, timeout=15, v8=False):
    try:
        return (mgmt.call_v8 if v8 else mgmt.call_v0)(path, method, body, timeout)
    except mgmt.MgmtError as e:
        status = e.status if 400 <= e.status < 500 else 502
        raise ReauthError(status, f"CLIProxy từ chối yêu cầu ({e.status}): {e.body[:160]}")
    except OSError as e:
        raise ReauthError(502, f"Không gọi được CLIProxy: {e}")


def _prune(now):
    for state in [s for s, job in _pending.items() if now - job["started"] > STATE_TTL_SEC]:
        del _pending[state]


def _extract_redirect_info(auth_url, cfg):
    fallback_uri = cfg["default_redirect_uri"]
    fallback_port = cfg["redirect_port"]
    fallback_path = cfg["callback_paths"][0]
    try:
        q = urllib.parse.parse_qs(urllib.parse.urlsplit(auth_url).query)
        raw_uri = (q.get("redirect_uri") or [""])[0]
        if raw_uri:
            parts = urllib.parse.urlsplit(raw_uri)
            port = parts.port or fallback_port
            path = parts.path or fallback_path
            return raw_uri, port, path
    except Exception:
        pass
    return fallback_uri, fallback_port, fallback_path


def start(email=None, provider="claude"):
    prov = normalize_provider(provider)
    cfg = PROVIDER_CONFIG[prov]
    v8_body = {"provider": cfg["v8_provider"]}
    if prov == "claude" and OAUTH_PROXY_URL:
        v8_body["proxy_url"] = OAUTH_PROXY_URL

    try:
        res = mgmt.call_v8("/oauth/auth-url", "POST", v8_body, timeout=15)
    except mgmt.MgmtError as e:
        if e.status == 404 and not _is_json_text(e.body) and not (prov == "claude" and OAUTH_PROXY_URL):
            res = _mgmt_call(cfg["auth_path_v0"])
        else:
            status = e.status if 400 <= e.status < 500 else 502
            raise ReauthError(status, f"CLIProxy từ chối yêu cầu ({e.status}): {e.body[:160]}")
    except OSError as e:
        raise ReauthError(502, f"Không gọi được CLIProxy: {e}")

    state, url = res.get("state"), res.get("url")
    if not state or not url:
        raise ReauthError(502, "CLIProxy không trả về phiên OAuth")
    redirect_uri, redirect_port, callback_path = _extract_redirect_info(url, cfg)
    now = time.time()
    clean_email = (email or "").strip() or None
    with _lock:
        _prune(now)
        _pending[state] = {
            "provider": prov,
            "email": clean_email,
            "started": now,
            "redirect_uri": redirect_uri,
            "before": _provider_files(cfg["prefix"]),
            "result": None,
        }
    return {
        "ok": True,
        "provider": prov,
        "state": state,
        "url": url,
        "email": clean_email,
        "redirectUri": redirect_uri,
        "redirectPort": redirect_port,
        "callbackPath": callback_path,
        "expiresInSec": STATE_TTL_SEC,
        "expiresAt": datetime.fromtimestamp(now + STATE_TTL_SEC, timezone.utc).isoformat(),
    }


def _check_single_param(query, name, label):
    vals = query.get(name, [])
    if len(vals) > 1:
        raise ReauthError(400, f"Tham số {label} bị lặp trong URL callback")
    return vals[0] if vals else ""


def _build_canonical_callback(redirect_uri, code, state, scope=""):
    params = [("code", code), ("state", state)]
    if scope:
        params.append(("scope", scope))
    return f"{redirect_uri}?{urllib.parse.urlencode(params)}"


def normalize_project_id(value):
    project = str(value or "").strip().removeprefix("projects/")
    if project and not PROJECT_ID_RE.fullmatch(project):
        raise ValueError("GCP Project ID không hợp lệ")
    return project


def normalize_callback_input(raw_input, expected_state, expected_redirect_uri, provider="claude"):
    """Accept full callback URL, Anthropic code#state, query fragment, or raw authorization code."""
    prov = normalize_provider(provider)
    val = str(raw_input or "").strip()
    if not val:
        raise ReauthError(400, "Vui lòng dán mã xác thực (code) hoặc URL callback đầy đủ.")
    if len(val) > MAX_CALLBACK_LEN or any(c in val for c in ("\r", "\n")):
        raise ReauthError(400, "Dữ liệu callback không hợp lệ (quá dài hoặc có xuống dòng).")

    # 1. Full URL (http://localhost:..., http://127.0.0.1:..., https://antigravity.google/oauth-callback?...)
    if val.startswith("http://") or val.startswith("https://"):
        parts = urllib.parse.urlsplit(val)
        if parts.username or parts.password:
            raise ReauthError(400, "URL callback không được chứa thông tin đăng nhập.")
        query = urllib.parse.parse_qs(parts.query, keep_blank_values=False)
        err = _check_single_param(query, "error", "error")
        code = _check_single_param(query, "code", "code")
        st = _check_single_param(query, "state", "state")
        iss = _check_single_param(query, "iss", "iss")
        scope = _check_single_param(query, "scope", "scope")
        if prov == "antigravity" and iss and iss != "https://accounts.google.com":
            raise ReauthError(400, "URL callback không đến từ trang đăng nhập Google.")
        if err and code:
            raise ReauthError(400, "URL callback không hợp lệ (vừa có code vừa có error).")
        if err:
            if "access_denied" in err or "cancel" in err:
                raise ReauthError(400, "Bạn đã từ chối hoặc huỷ quyền đăng nhập trên trình duyệt.")
            raise ReauthError(400, f"Nhà cung cấp trả về lỗi đăng nhập: {err}")
        if not code:
            raise ReauthError(400, "Không tìm thấy mã code trong URL callback.")
        if st and st != expected_state:
            raise ReauthError(400, "URL callback không khớp phiên đăng nhập hiện tại (state khác).")
        return _build_canonical_callback(expected_redirect_uri, code, expected_state, scope)

    # 2. Query-only fragment (code=...&state=... or ?code=...)
    if "code=" in val:
        query = urllib.parse.parse_qs(val.lstrip("?"), keep_blank_values=False)
        err = _check_single_param(query, "error", "error")
        code = _check_single_param(query, "code", "code")
        st = _check_single_param(query, "state", "state")
        if err:
            raise ReauthError(400, f"Đăng nhập bị từ chối: {err}")
        if not code:
            raise ReauthError(400, "Không tìm thấy mã code.")
        if st and st != expected_state:
            raise ReauthError(400, "Mã state không khớp phiên đăng nhập hiện tại.")
        return _build_canonical_callback(expected_redirect_uri, code, expected_state)

    # 3. Anthropic code#state format
    if "#" in val:
        code, st = val.split("#", 1)
        code, st = code.strip(), st.strip()
        if not code or not RAW_CODE_RE.match(code):
            raise ReauthError(400, "Mã xác thực dạng code#state không hợp lệ.")
        if st and st != expected_state:
            raise ReauthError(400, "Phần state trong code#state không khớp phiên hiện tại.")
        return _build_canonical_callback(expected_redirect_uri, code, expected_state)

    # 4. Raw authorization code (e.g. Google AGY 4/0AanRRrt... or standalone OAuth code)
    if RAW_CODE_RE.match(val):
        return _build_canonical_callback(expected_redirect_uri, val, expected_state)

    raise ReauthError(400, "Không nhận diện được mã xác thực. Hãy dán mã code (vd: 4/0A...) hoặc URL callback đầy đủ.")


def callback_state(redirect_url, provider="claude"):
    prov = normalize_provider(provider)
    cfg = PROVIDER_CONFIG[prov]
    parts = urllib.parse.urlsplit((redirect_url or "").strip())
    query = urllib.parse.parse_qs(parts.query)
    if parts.path not in cfg["callback_paths"] or not query.get("code") or not query.get("state"):
        sample = f"http://localhost:{cfg['redirect_port']}{cfg['callback_paths'][0]}?code=...&state=..."
        raise ReauthError(400, f"redirect_url phải có dạng {sample}")
    return query["state"][0]


def cancel(state):
    with _lock:
        job = _pending.get(state)
        if job and job.get("submitted") and not job.get("result"):
            return {"ok": False, "pending": True}
        removed = _pending.pop(state, None)
    return {"ok": True, "cancelled": removed is not None}


def complete(state, redirect_url, project_id=None):
    with _lock:
        _prune(time.time())
        job = _pending.get(state)
    if not job:
        raise ReauthError(404, "Phiên đăng nhập không tồn tại hoặc đã hết hạn")
    prov = job.get("provider", "claude")
    cfg = PROVIDER_CONFIG[prov]
    canonical_url = normalize_callback_input(
        redirect_url,
        expected_state=state,
        expected_redirect_uri=job.get("redirect_uri") or cfg["default_redirect_uri"],
        provider=prov,
    )
    if project_id is not None and prov == "antigravity":
        try:
            project_id = normalize_project_id(project_id)
        except ValueError as error:
            raise ReauthError(400, str(error)) from error
    with _lock:
        if _pending.get(state) is not job:
            raise ReauthError(404, "Phiên đăng nhập không tồn tại hoặc đã hết hạn")
        submitted = job.get("submitted", False)
        if not submitted:
            if any(other is not job and other.get("provider") == prov and other.get("submitted") and not other.get("result") for other in _pending.values()):
                raise ReauthError(409, "Một phiên đăng nhập khác đang hoàn tất. Thử lại sau khi phiên đó kết thúc.")
            job["before"] = _provider_files(cfg["prefix"])
            if job.get("email"):
                job["original_auth"] = {
                    name: _read_json(os.path.join(AUTH_DIR, name)) for name in job["before"]
                }
            if project_id is not None:
                job["project_id"] = project_id
            job["submitted"] = True
            job["sending"] = True
    if not submitted:
        try:
            _mgmt_call("/oauth-callback", "POST", {"provider": cfg["callback_provider"], "redirect_url": canonical_url})
        except ReauthError:
            with _lock:
                job["submitted"] = False
            raise
        finally:
            with _lock:
                job["sending"] = False
    return status(state, wait=COMPLETE_WAIT_SEC)


def status(state, wait=0):
    with _lock:
        _prune(time.time())
        job = _pending.get(state)
    if not job:
        raise ReauthError(404, "Phiên đăng nhập không tồn tại hoặc đã hết hạn")
    deadline = time.time() + wait
    while True:
        with _lock:
            if job["result"]:
                return job["result"]
            if job.get("sending"):
                return {"ok": False, "pending": True}
        res = _mgmt_call("/get-auth-status?state=" + urllib.parse.quote(state), timeout=10)
        state_name = res.get("status")
        if state_name == "ok":
            with _lock:
                if not job["result"]:
                    job["result"] = _finalize(job)
                return job["result"]
        if state_name == "error":
            with _lock:
                job["result"] = {"ok": False, "error": res.get("error") or "Đăng nhập thất bại"}
                return job["result"]
        if time.time() >= deadline:
            return {"ok": False, "pending": True}
        time.sleep(1)


def _locate_new_token(job):
    prov = job.get("provider", "claude")
    prefix = PROVIDER_CONFIG[prov]["prefix"]
    before = job["before"]
    after = _provider_files(prefix)
    changed = [n for n, m in after.items() if before.get(n) != m]
    fresh = [n for n in changed if n not in before]
    candidates = fresh
    if not candidates and job["email"]:
        want = job["email"].lower()
        candidates = [n for n in changed if str(_read_json(os.path.join(AUTH_DIR, n)).get("email", "")).lower() == want]
    if not candidates and len(changed) == 1:
        candidates = changed
    candidates = [n for n in candidates if _read_json(os.path.join(AUTH_DIR, n)).get("refresh_token")]
    if len(candidates) != 1:
        raise ReauthError(500, "Không xác định được file token mới sau khi đăng nhập")
    return candidates[0]


def _write_accounts(data):
    _write_json_atomic(ACCOUNTS_FILE, data, mode=0o600)


def _clear_credential_cooldown(auth_file, email=None, provider=None):
    for attempt in range(2):
        try:
            mgmt.reset_cooldown(auth_file=auth_file, email=email, provider=provider, timeout=5)
            return True
        except mgmt.MgmtError as e:
            if e.status == 404 and attempt == 0:
                time.sleep(0.35)
                continue
            return False
        except OSError:
            return False
    return False


def _email_from_filename(filename, prefix):
    stem = filename[len(prefix):-5] if filename.startswith(prefix) and filename.endswith(".json") else ""
    return stem if "@" in stem else ""


def _finalize(job):
    try:
        prov = job.get("provider", "claude")
        cfg = PROVIDER_CONFIG[prov]
        name = _locate_new_token(job)
        data = _read_json(os.path.join(AUTH_DIR, name))
        email = data.get("email") or _email_from_filename(name, cfg["prefix"])
        if not email:
            raise ReauthError(500, "File token mới không có email")
        expected = job.get("email")
        if expected and expected.casefold() != email.casefold():
            path = os.path.join(AUTH_DIR, name)
            original = job.get("original_auth", {}).get(name)
            if name not in job["before"]:
                os.unlink(path)
            elif original:
                _write_json_atomic(path, original)
            return {"ok": False, "emailMismatch": True,
                    "error": "Trình duyệt đã chọn tài khoản khác. Hãy mở phiên mới và chọn đúng email."}
        accounts_doc = _read_json(ACCOUNTS_FILE)
        prov_doc = accounts_doc.setdefault("providers", {}).setdefault(cfg["accounts_key"], {})
        accounts = prov_doc.setdefault("accounts", {})
        account_key = next((key for key in accounts if key.casefold() == email.casefold()), email)
        info = accounts.get(account_key)
        target = name
        reader_only = False
        if info:
            token_file = info.get("tokenFile")
            primary = (_read_json(os.path.join(AUTH_DIR, token_file))
                       or _read_json(os.path.join(AUTH_PAUSED_DIR, token_file))) if token_file else {}
            reader_only = prov == "claude" and bool(token_file) and (
                "setup-token" in token_file or bool(primary) and not primary.get("refresh_token")
            )
            if reader_only:
                siblings = [
                    n for n in sorted(_provider_files(cfg["prefix"]))
                    if n != name and n != token_file
                    and str(_read_json(os.path.join(AUTH_DIR, n)).get("email", "")).lower() == email.lower()
                    and _read_json(os.path.join(AUTH_DIR, n)).get("refresh_token")
                ]
                target = siblings[0] if siblings else name
            else:
                target = token_file or name
            if target != name:
                os.replace(os.path.join(AUTH_DIR, name), os.path.join(AUTH_DIR, target))
            if not reader_only:
                info["status"] = "active"
                info["authorizedAt"] = datetime.now(timezone.utc).isoformat()
            info.setdefault("tokenFile", target)
        else:
            stamp = datetime.now(timezone.utc).isoformat()
            accounts[email] = {
                "email": email,
                "nickname": email.split("@")[0],
                "tokenFile": name,
                "createdAt": stamp,
                "authorizedAt": stamp,
                "status": "active",
            }
        # Apply optional GCP project_id for Antigravity Enterprise/Workspace accounts
        if prov == "antigravity" and "project_id" in job:
            target_path = os.path.join(AUTH_DIR, target)
            cred = _read_json(target_path)
            if cred:
                if job["project_id"]:
                    cred["project_id"] = job["project_id"]
                else:
                    cred.pop("project_id", None)
                _write_json_atomic(target_path, cred, mode=0o600)
        ordered = prov_doc.setdefault("drainOrder", {}).setdefault("orderedIds", [])
        if account_key not in ordered:
            ordered.append(account_key)
        _write_accounts(accounts_doc)
        for paused in {name, target, None if reader_only else (info or {}).get("tokenFile")}:
            if paused:
                try:
                    os.remove(os.path.join(AUTH_PAUSED_DIR, paused))
                except OSError:
                    pass
        cooldown_cleared = _clear_credential_cooldown(target, email=email, provider=prov)
        wanted = (job["email"] or "").lower()
        return {
            "ok": True,
            "provider": prov,
            "email": email,
            "tokenFile": target,
            "status": "active",
            "newAccount": info is None,
            "emailMismatch": bool(wanted and wanted != email.lower()),
            "cooldownCleared": cooldown_cleared,
        }
    except ReauthError as e:
        return {"ok": False, "error": e.message}
    except OSError as e:
        return {"ok": False, "error": f"Không ghi được credential: {e}"}


def _probe_claude_token(token):
    body = json.dumps({
        "model": "claude-haiku-4-5-20251001",
        "max_tokens": 1,
        "messages": [{"role": "user", "content": "hi"}],
    }).encode("utf-8")
    req = urllib.request.Request(
        "https://api.anthropic.com/v1/messages",
        data=body,
        method="POST",
        headers={
            "Authorization": f"Bearer {token}",
            "Content-Type": "application/json",
            "anthropic-version": "2023-06-01",
            "anthropic-beta": "oauth-2025-04-20",
            "User-Agent": "claude-cli/2.1.296 (external, cli)",
        },
    )
    try:
        with urllib.request.urlopen(req, timeout=12) as resp:
            return "ok", resp.status
    except urllib.error.HTTPError as e:
        if e.code == 401:
            raise ReauthError(400, "Anthropic từ chối token (401 — token không hợp lệ hoặc đã bị thu hồi). Chưa lưu.")
        if e.code == 429:
            return "rate_limited", 429
        if e.code == 403:
            raise ReauthError(400, "Anthropic từ chối quyền của token (403). Chưa lưu.")
        return f"http_{e.code}", e.code
    except OSError:
        return "unverified", 0


def _sanitize_slug(email):
    local = email.split("@", 1)[0]
    slug = re.sub(r"[^A-Za-z0-9._-]+", "-", local).strip("-.")
    return slug or "account"


def _find_setup_token_file(email):
    want = email.lower()
    files = sorted(_provider_files("claude-"))
    for name in files:
        data = _read_json(os.path.join(AUTH_DIR, name))
        if str(data.get("email", "")).lower() == want and ("setup-token" in name or not data.get("refresh_token")):
            return name, data, False
    return f"claude-{_sanitize_slug(email)}-setup-token.json", {}, True


def update_setup_token(email, token, probe=True):
    email = str(email or "").strip()
    token = str(token or "").strip()
    if not email or "@" not in email or "/" in email or ".." in email:
        raise ReauthError(400, "Email không hợp lệ")
    if not token.startswith("sk-ant-oat01-") or len(token) < 40:
        raise ReauthError(400, "Setup-token phải bắt đầu bằng sk-ant-oat01- (lấy từ lệnh claude setup-token)")

    probe_status = "skipped"
    if probe:
        probe_status, _ = _probe_claude_token(token)

    filename, existing, is_new_file = _find_setup_token_file(email)
    target_path = os.path.join(AUTH_DIR, filename)
    if os.path.exists(target_path):
        try:
            os.makedirs(BACKUPS_DIR, exist_ok=True)
            stamp = datetime.now(timezone.utc).strftime("%Y%m%d-%H%M%S")
            shutil.copy2(target_path, os.path.join(BACKUPS_DIR, f"{filename}.{stamp}.bak"))
        except OSError:
            pass

    now_dt = datetime.now(timezone.utc)
    now_iso = now_dt.isoformat()
    exp_iso = (now_dt + timedelta(days=365)).strftime("%Y-%m-%dT%H:%M:%S+00:00")
    doc = dict(existing)
    doc.update({
        "type": "claude",
        "email": email,
        "access_token": token,
        "disabled": False,
        "last_refresh": now_iso,
        "expired": exp_iso,
    })
    doc.setdefault("refresh_token", "")
    _write_json_atomic(target_path, doc, mode=0o600)

    try:
        os.remove(os.path.join(AUTH_PAUSED_DIR, filename))
    except OSError:
        pass

    accounts_doc = _read_json(ACCOUNTS_FILE)
    claude = accounts_doc.setdefault("providers", {}).setdefault("claude", {})
    accounts = claude.setdefault("accounts", {})
    info = accounts.get(email)
    new_account = info is None
    if info:
        info["status"] = "active"
        info["authorizedAt"] = now_iso
        info.setdefault("tokenFile", filename)
    else:
        accounts[email] = {
            "email": email,
            "nickname": email.split("@")[0],
            "tokenFile": filename,
            "createdAt": now_iso,
            "authorizedAt": now_iso,
            "status": "active",
        }
    ordered = claude.setdefault("drainOrder", {}).setdefault("orderedIds", [])
    if email not in ordered:
        ordered.append(email)
    _write_accounts(accounts_doc)
    cooldown_cleared = _clear_credential_cooldown(filename, email=email, provider="claude")

    return {
        "ok": True,
        "provider": "claude",
        "email": email,
        "tokenFile": filename,
        "expired": exp_iso,
        "probeStatus": probe_status,
        "newAccount": new_account,
        "newFile": is_new_file,
        "cooldownCleared": cooldown_cleared,
    }
