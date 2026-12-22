import datetime
import json
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid

from core.config import PROBE_USER_AGENT
from core.utils import fmt_relative_reset_from_dt, parse_iso_datetime

CODEX_RESET_CREDITS_URL = "https://chatgpt.com/backend-api/wham/rate-limit-reset-credits"
CODEX_RESET_CONSUME_URL = "https://chatgpt.com/backend-api/wham/rate-limit-reset-credits/consume"
CODEX_USER_AGENT = "codex_cli_rs/0.177.4"

CLAUDE_USAGE_URL = "https://api.anthropic.com/api/oauth/usage"
CLAUDE_PROFILE_URL = "https://api.anthropic.com/api/oauth/profile"
CLAUDE_RESET_URL_TEMPLATE = "https://api.anthropic.com/api/organizations/{org_uuid}/reset_rate_limits"
CLAUDE_BETA_HEADER = "oauth-2025-04-20"

_CONSUME_LOCK = threading.Lock()
_INFLIGHT_KEYS = set()


def _parse_any_dt(val):
    if val is None or val == "":
        return None
    if isinstance(val, (int, float)):
        if val <= 0:
            return None
        try:
            return datetime.datetime.fromtimestamp(float(val), datetime.timezone.utc)
        except (OSError, OverflowError, ValueError):
            return None
    if isinstance(val, str):
        stripped = val.strip()
        if not stripped:
            return None
        try:
            num = float(stripped)
            if num > 0:
                return datetime.datetime.fromtimestamp(num, datetime.timezone.utc)
        except ValueError:
            pass
        return parse_iso_datetime(stripped)
    return None


def _iso_utc(dt):
    if not dt:
        return ""
    return dt.astimezone(datetime.timezone.utc).isoformat().replace("+00:00", "Z")


def _sort_key_dt(item):
    dt = item.get("_dt")
    if dt is None:
        return (1, 0.0, str(item.get("id") or ""))
    return (0, dt.timestamp(), str(item.get("id") or ""))


def _finalize_items(raw_items):
    if not raw_items:
        return None
    raw_items.sort(key=_sort_key_dt)
    clean_items = []
    for item in raw_items:
        dt = item.get("_dt")
        clean_items.append({
            "id": str(item.get("id") or ""),
            "program": str(item.get("program") or ""),
            "expires_at": _iso_utc(dt),
            "expires_text": fmt_relative_reset_from_dt(dt) if dt else "",
            "usable_now": bool(item.get("usable_now", True)),
            "label": str(item.get("label") or "Reset giới hạn"),
        })
    first = clean_items[0]
    usable_any = any(it["usable_now"] for it in clean_items)
    return {
        "available_count": len(clean_items),
        "usable_now": usable_any,
        "program": first["program"],
        "next_expires_at": first["expires_at"],
        "next_expires_text": first["expires_text"],
        "items": clean_items,
    }


def parse_codex_reset_credits(payload, now=None):
    if not isinstance(payload, dict):
        return None
    now_dt = now if isinstance(now, datetime.datetime) else datetime.datetime.now(datetime.timezone.utc)
    credits = payload.get("credits")
    raw_items = []
    if isinstance(credits, list) and credits:
        for entry in credits:
            if not isinstance(entry, dict):
                continue
            status = str(entry.get("status") or "available").strip().lower()
            if status not in ("available", "active", "unused"):
                continue
            exp_dt = _parse_any_dt(entry.get("expires_at") or entry.get("expiresAt"))
            if exp_dt is not None and exp_dt <= now_dt:
                continue
            cid = str(entry.get("id") or entry.get("credit_id") or "")
            raw_items.append({
                "id": cid,
                "program": "codex",
                "_dt": exp_dt,
                "usable_now": True,
                "label": "Reset giới hạn Codex",
            })
    else:
        avail = payload.get("available_count")
        if avail is None:
            avail = payload.get("availableCount")
        try:
            count = int(avail or 0)
        except (TypeError, ValueError):
            count = 0
        for _ in range(max(0, min(count, 50))):
            raw_items.append({
                "id": "",
                "program": "codex",
                "_dt": None,
                "usable_now": True,
                "label": "Reset giới hạn Codex",
            })
    return _finalize_items(raw_items)


def parse_claude_reset_credits(payload, now=None):
    if not isinstance(payload, dict):
        return None
    now_dt = now if isinstance(now, datetime.datetime) else datetime.datetime.now(datetime.timezone.utc)
    raw_items = []

    cedar = payload.get("cedar_ember")
    if isinstance(cedar, dict) and cedar.get("eligible") is True:
        grants = cedar.get("grants")
        if isinstance(grants, list):
            for grant in grants[:200]:
                if not isinstance(grant, dict):
                    continue
                if grant.get("paused") is not False:
                    continue
                try:
                    left = int(grant.get("resets_left") or 0)
                except (TypeError, ValueError):
                    continue
                if left <= 0:
                    continue
                starts_dt = _parse_any_dt(grant.get("starts_at"))
                ends_dt = _parse_any_dt(grant.get("ends_at"))
                if starts_dt is not None and starts_dt > now_dt:
                    continue
                if ends_dt is not None and ends_dt <= now_dt:
                    continue
                usable_now = bool(grant.get("usable_now", True))
                gid = str(grant.get("id") or "")
                for _ in range(min(left, 50 - len(raw_items))):
                    raw_items.append({
                        "id": gid,
                        "program": "cedar_ember",
                        "_dt": ends_dt,
                        "usable_now": usable_now,
                        "label": "Reset giới hạn Claude",
                    })
                if len(raw_items) >= 50:
                    break

    juniper = payload.get("juniper_tide")
    if isinstance(juniper, dict) and juniper.get("eligible") is True:
        arm = str(juniper.get("arm") or "").strip().lower()
        if juniper.get("available") is True and (not arm or arm == "reset"):
            exp_dt = _parse_any_dt(juniper.get("weekly_resets_at"))
            raw_items.append({
                "id": "",
                "program": "juniper_tide",
                "_dt": exp_dt,
                "usable_now": True,
                "label": "Reset phiên 5h (1 lần/tuần)",
            })

    return _finalize_items(raw_items)


def read_claude_reset_credits(payload):
    parsed = parse_claude_reset_credits(payload)
    if parsed is None and isinstance(payload, dict):
        cedar, juniper = payload.get("cedar_ember"), payload.get("juniper_tide")
        if (isinstance(cedar, dict) and (cedar.get("eligible") is False or isinstance(cedar.get("grants"), list))
                or isinstance(juniper, dict) and (juniper.get("eligible") is False or isinstance(juniper.get("available"), bool))):
            return {"available_count": 0, "items": []}
    return parsed


def fetch_codex_reset_credits(access_token, account_id="", timeout=6):
    if not access_token:
        return None
    headers = {
        "Authorization": f"Bearer {access_token}",
        "Accept": "application/json",
        "User-Agent": CODEX_USER_AGENT,
    }
    if account_id:
        headers["ChatGPT-Account-Id"] = str(account_id)
    req = urllib.request.Request(CODEX_RESET_CREDITS_URL, headers=headers, method="GET")
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            raw = json.loads(resp.read().decode("utf-8"))
        parsed = parse_codex_reset_credits(raw)
        if parsed is None and isinstance(raw, dict):
            count = raw.get("available_count", raw.get("availableCount"))
            if isinstance(raw.get("credits"), list) or type(count) is int and count == 0:
                return {"available_count": 0, "items": []}
        return parsed
    except Exception:
        return None


def consume_codex_reset_credit(access_token, account_id="", credit_id=None, request_id=None, timeout=15):
    if not access_token:
        return 400, {"ok": False, "error": "Thiếu access_token Codex"}
    lock_key = f"codex:{account_id or access_token[:16]}"
    with _CONSUME_LOCK:
        if lock_key in _INFLIGHT_KEYS:
            return 409, {"ok": False, "error": "Đang xử lý yêu cầu reset cho tài khoản này"}
        _INFLIGHT_KEYS.add(lock_key)

    req_id = str(request_id or uuid.uuid4())
    body = {"redeem_request_id": req_id}
    if credit_id:
        body["credit_id"] = str(credit_id)
    headers = {
        "Authorization": f"Bearer {access_token}",
        "Accept": "application/json",
        "Content-Type": "application/json",
        "User-Agent": CODEX_USER_AGENT,
    }
    if account_id:
        headers["ChatGPT-Account-Id"] = str(account_id)

    try:
        req = urllib.request.Request(
            CODEX_RESET_CONSUME_URL,
            data=json.dumps(body).encode("utf-8"),
            headers=headers,
            method="POST",
        )
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            raw = resp.read().decode("utf-8", "replace")
            data = json.loads(raw) if raw.strip() else {}
        return 200, {
            "ok": True,
            "provider": "codex",
            "program": "codex",
            "request_id": req_id,
            "result": data.get("status") or data.get("result") or "reset",
            "response": data,
        }
    except urllib.error.HTTPError as e:
        code = getattr(e, "code", 502)
        try:
            err_body = e.read().decode("utf-8", "replace")[:300]
        except Exception:
            err_body = str(e)
        return (code if 400 <= code < 500 else 502), {
            "ok": False,
            "provider": "codex",
            "request_id": req_id,
            "error": f"Codex từ chối reset (HTTP {code}): {err_body}",
        }
    except Exception as e:
        return 502, {
            "ok": False,
            "provider": "codex",
            "request_id": req_id,
            "error": f"Lỗi kết nối Codex reset: {e}",
        }
    finally:
        with _CONSUME_LOCK:
            _INFLIGHT_KEYS.discard(lock_key)


def _fetch_claude_org_uuid(access_token, timeout=6):
    req = urllib.request.Request(
        CLAUDE_PROFILE_URL,
        headers={
            "Authorization": f"Bearer {access_token}",
            "Accept": "application/json",
            "User-Agent": PROBE_USER_AGENT,
            "anthropic-beta": CLAUDE_BETA_HEADER,
        },
        method="GET",
    )
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        data = json.loads(resp.read().decode("utf-8"))
    org = data.get("organization") if isinstance(data.get("organization"), dict) else {}
    return str(org.get("uuid") or org.get("id") or "").strip()


def _fetch_claude_fresh_usage(access_token, timeout=8):
    req = urllib.request.Request(
        f"{CLAUDE_USAGE_URL}?cedar_ember=1&at_wall=1&skip_spend=1",
        headers={
            "Authorization": f"Bearer {access_token}",
            "Accept": "application/json",
            "User-Agent": PROBE_USER_AGENT,
            "anthropic-beta": CLAUDE_BETA_HEADER,
        },
        method="GET",
    )
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return json.loads(resp.read().decode("utf-8"))


def consume_claude_reset_credit(access_token, program="cedar_ember", grant_id=None, org_uuid=None, request_id=None, timeout=20):
    if not access_token:
        return 400, {"ok": False, "error": "Thiếu OAuth access_token Claude (cần scope user:profile)"}
    program = str(program or "cedar_ember").strip()
    if program not in ("cedar_ember", "juniper_tide"):
        return 400, {"ok": False, "error": f"Program Claude không hợp lệ: {program}"}

    lock_key = f"claude:{access_token[:16]}"
    with _CONSUME_LOCK:
        if lock_key in _INFLIGHT_KEYS:
            return 409, {"ok": False, "error": "Đang xử lý yêu cầu reset cho tài khoản này"}
        _INFLIGHT_KEYS.add(lock_key)

    req_id = str(request_id or uuid.uuid4())
    try:
        resolved_org = str(org_uuid or "").strip()
        if not resolved_org:
            resolved_org = _fetch_claude_org_uuid(access_token)
        if not resolved_org:
            return 422, {"ok": False, "error": "Không lấy được organization UUID từ Anthropic profile"}

        resolved_grant = str(grant_id or "").strip()
        if program == "cedar_ember" and not resolved_grant:
            fresh = _fetch_claude_fresh_usage(access_token)
            parsed = parse_claude_reset_credits(fresh)
            cedar_items = [it for it in (parsed or {}).get("items", []) if it.get("program") == "cedar_ember" and it.get("id")]
            if cedar_items:
                resolved_grant = cedar_items[0]["id"]
            else:
                cedar = fresh.get("cedar_ember") if isinstance(fresh, dict) else {}
                resolved_grant = str((cedar or {}).get("next_grant_id") or "").strip()
            if not resolved_grant:
                return 409, {"ok": False, "error": "Không tìm thấy grant cedar_ember khả dụng trên tài khoản này"}

        payload = {"program": program}
        if program == "cedar_ember":
            payload["grant_id"] = resolved_grant
            payload["request_id"] = req_id

        url = CLAUDE_RESET_URL_TEMPLATE.format(org_uuid=urllib.parse.quote(resolved_org, safe=""))
        req = urllib.request.Request(
            url,
            data=json.dumps(payload).encode("utf-8"),
            headers={
                "Authorization": f"Bearer {access_token}",
                "Accept": "application/json",
                "Content-Type": "application/json",
                "User-Agent": PROBE_USER_AGENT,
                "anthropic-beta": CLAUDE_BETA_HEADER,
            },
            method="POST",
        )
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            raw = resp.read().decode("utf-8", "replace")
            data = json.loads(raw) if raw.strip() else {}
        result = str(data.get("result") or "reset").strip().lower()
        ok = result == "reset"
        if not ok:
            reason = data.get("reason") or result
            return 409, {
                "ok": False,
                "provider": "claude",
                "program": program,
                "request_id": req_id,
                "result": result,
                "error": f"Anthropic không cho phép reset ({reason})",
                "response": data,
            }
        return 200, {
            "ok": True,
            "provider": "claude",
            "program": program,
            "request_id": req_id,
            "result": result,
            "response": data,
        }
    except urllib.error.HTTPError as e:
        code = getattr(e, "code", 502)
        try:
            err_body = e.read().decode("utf-8", "replace")[:300]
        except Exception:
            err_body = str(e)
        return (code if 400 <= code < 500 else 502), {
            "ok": False,
            "provider": "claude",
            "program": program,
            "request_id": req_id,
            "error": f"Anthropic từ chối reset (HTTP {code}): {err_body}",
        }
    except Exception as e:
        return 502, {
            "ok": False,
            "provider": "claude",
            "program": program,
            "request_id": req_id,
            "error": f"Lỗi kết nối Claude reset: {e}",
        }
    finally:
        with _CONSUME_LOCK:
            _INFLIGHT_KEYS.discard(lock_key)
