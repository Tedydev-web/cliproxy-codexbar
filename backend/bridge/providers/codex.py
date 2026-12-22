import datetime
import json
import os
import time
import urllib.error
import urllib.request
from concurrent.futures import ThreadPoolExecutor

from core import mgmt
from core.config import ACCOUNTS_FILE, AUTH_DIR, CLIPROXY_HOME
from core.cooldown import empty_cooldown_info, summarize_auth_cooldowns
from core.utils import fmt_relative_reset_from_ts, parse_iso_datetime
from providers.reset_credits import consume_codex_reset_credit, fetch_codex_reset_credits

CODEX_CACHE_SEC = 90
CODEX_USAGE_URL = "https://chatgpt.com/backend-api/wham/usage"
CODEX_USER_AGENT = "codex_cli_rs/0.177.4"


def normalize_codex_plan(raw, filename=""):
    text = str(raw or "").strip().lower()
    if not text:
        fn = str(filename or "").lower()
        for key in ("enterprise", "team", "pro", "plus", "free"):
            if f"-{key}." in fn or f"-{key}-" in fn:
                text = key
                break
    if "enterprise" in text:
        return "Enterprise"
    if "team" in text:
        return "Team"
    if "pro" in text:
        return "Pro"
    if "plus" in text:
        return "Plus"
    if "free" in text:
        return "Free"
    return "Team"


def _fmt_window_reset(win, now=None):
    if not isinstance(win, dict):
        return "", 0
    now = now if now is not None else time.time()
    reset_at = win.get("reset_at")
    if reset_at is not None:
        try:
            ts = int(float(reset_at))
            if ts > 0:
                return fmt_relative_reset_from_ts(ts), ts
        except (TypeError, ValueError):
            pass
    after = win.get("reset_after_seconds")
    if after is not None:
        try:
            sec = max(0, int(float(after)))
            ts = int(now + sec)
            return fmt_relative_reset_from_ts(ts), ts
        except (TypeError, ValueError):
            pass
    return "", 0


def parse_wham_usage(payload, filename="", now=None):
    if not isinstance(payload, dict):
        return None
    now = now if now is not None else time.time()
    rl = payload.get("rate_limit") if isinstance(payload.get("rate_limit"), dict) else {}
    primary = rl.get("primary_window") if isinstance(rl.get("primary_window"), dict) else {}
    secondary = rl.get("secondary_window") if isinstance(rl.get("secondary_window"), dict) else {}

    def _pct(win):
        val = win.get("used_percent")
        if val is None:
            return None
        try:
            return max(0, min(100, int(round(float(val)))))
        except (TypeError, ValueError):
            return None

    u5 = _pct(primary)
    uwk = _pct(secondary)
    if u5 is None and uwk is None:
        return None

    used_5h = u5 if u5 is not None else 0
    used_wk = uwk if uwk is not None else 0
    r5_rel, r5_ts = _fmt_window_reset(primary, now=now)
    rwk_rel, rwk_ts = _fmt_window_reset(secondary, now=now)
    plan = normalize_codex_plan(payload.get("plan_type"), filename=filename)

    credits = payload.get("credits") if isinstance(payload.get("credits"), dict) else {}
    return {
        "plan": plan,
        "has_5h": u5 is not None,
        "used_5h": used_5h,
        "remaining_5h": max(0, 100 - used_5h),
        "reset_5h": r5_rel,
        "reset_5h_ts": r5_ts,
        "used_weekly": used_wk,
        "remaining_weekly": max(0, 100 - used_wk),
        "reset_weekly": rwk_rel,
        "reset_weekly_ts": rwk_ts,
        "limit_reached": bool(rl.get("limit_reached")) or used_5h >= 100 or used_wk >= 100,
        "has_credits": bool(credits.get("has_credits")),
    }


def _is_expired_without_refresh(data, now_dt=None):
    if not isinstance(data, dict):
        return True
    if not data.get("access_token"):
        return True
    if data.get("refresh_token"):
        return False
    exp = parse_iso_datetime(data.get("expired"))
    if not exp:
        return False
    now_dt = now_dt or datetime.datetime.now(datetime.timezone.utc)
    return exp <= now_dt


class CodexPoolProvider:
    def __init__(self):
        self._cache_data = None
        self._last_probe_time = 0
        self._per_account_cache = {}

    def invalidate_cache(self):
        self._cache_data = None
        self._last_probe_time = 0

    def _read_accounts_doc(self):
        try:
            with open(ACCOUNTS_FILE, "r", encoding="utf-8") as f:
                data = json.load(f)
            return data if isinstance(data, dict) else {}
        except (OSError, ValueError):
            return {}

    def _write_accounts_doc(self, data):
        os.makedirs(os.path.dirname(ACCOUNTS_FILE), exist_ok=True)
        tmp = f"{ACCOUNTS_FILE}.tmp.{os.getpid()}"
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(data, f, indent=2, ensure_ascii=False)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, ACCOUNTS_FILE)

    def _ordered_emails(self):
        doc = self._read_accounts_doc()
        return list(doc.get("providers", {}).get("codex", {}).get("drainOrder", {}).get("orderedIds", []))

    def _mgmt_credentials_payload(self):
        try:
            data = mgmt.request("credentials", timeout=2.5)
            return data if isinstance(data, dict) else {"files": []}
        except Exception:
            return {"files": []}

    def _mgmt_credentials_map(self):
        data = self._mgmt_credentials_payload()
        out = {}
        for item in data.get("files", []):
            name = str(item.get("name") or "")
            if item.get("type") == "codex" or name.startswith("codex-"):
                out[name] = item
        return out

    def list_accounts(self):
        mgmt_map = self._mgmt_credentials_map()
        out = []
        seen = set()
        paused_dir = os.path.join(CLIPROXY_HOME, "auth-paused")
        for directory, is_paused in ((AUTH_DIR, False), (paused_dir, True)):
            if not os.path.isdir(directory):
                continue
            for fn in sorted(os.listdir(directory)):
                if not (fn.startswith("codex-") and fn.endswith(".json")):
                    continue
                path = os.path.join(directory, fn)
                try:
                    with open(path, "r", encoding="utf-8") as f:
                        d = json.load(f)
                except (OSError, ValueError):
                    d = {}
                if not isinstance(d, dict):
                    d = {}
                email = str(d.get("email") or fn[len("codex-"):-5]).strip()
                key = email.lower()
                if not key or key in seen:
                    continue
                seen.add(key)
                m = mgmt_map.get(fn, {})
                disabled = bool(m.get("disabled")) if "disabled" in m else bool(d.get("disabled"))
                raw_prio = m.get("priority") if m.get("priority") is not None else d.get("priority")
                try:
                    prio = int(raw_prio) if raw_prio is not None else 0
                except (TypeError, ValueError):
                    prio = 0
                out.append({
                    "email": email,
                    "file": fn,
                    "account_id": str(d.get("account_id") or ""),
                    "plan": normalize_codex_plan(d.get("plan_type") or d.get("plan"), filename=fn),
                    "disabled": disabled,
                    "is_paused": is_paused,
                    "expired": str(d.get("expired") or ""),
                    "token_expired": _is_expired_without_refresh(d),
                    "file_priority": prio,
                    "mgmt_status": str(m.get("status") or ""),
                })
        order = [e.lower() for e in self._ordered_emails()]
        rank = {e: i for i, e in enumerate(order)}
        out.sort(key=lambda a: (
            a["is_paused"],
            rank.get(a["email"].lower(), 999),
            -a["file_priority"],
            a["disabled"],
            a["email"].lower(),
        ))
        return out

    def _find_account(self, email):
        want = str(email or "").strip().lower()
        for acc in self.list_accounts():
            if acc["email"].lower() == want:
                return acc
        return None

    def _write_json_field(self, filename, field, value):
        path = os.path.join(AUTH_DIR, filename)
        if not os.path.exists(path):
            return
        try:
            with open(path, "r", encoding="utf-8") as f:
                data = json.load(f)
            if not isinstance(data, dict) or data.get(field) == value:
                return
            data[field] = value
            tmp = f"{path}.tmp.{os.getpid()}"
            fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
            with os.fdopen(fd, "w", encoding="utf-8") as f:
                json.dump(data, f, indent=2, ensure_ascii=False)
            os.replace(tmp, path)
        except (OSError, ValueError):
            pass

    def _probe_account_file(self, path, filename):
        try:
            with open(path, "r", encoding="utf-8") as f:
                d = json.load(f)
        except (OSError, ValueError) as e:
            return {"is_probe_error": True, "token_invalid": True, "error_hint": str(e)}

        token = d.get("access_token")
        if not token:
            return {"is_probe_error": True, "token_invalid": True, "error_hint": "Thiếu access_token"}

        headers = {
            "Authorization": f"Bearer {token}",
            "Accept": "application/json",
            "User-Agent": CODEX_USER_AGENT,
        }
        acc_id = d.get("account_id")
        if acc_id:
            headers["ChatGPT-Account-Id"] = str(acc_id)

        req = urllib.request.Request(CODEX_USAGE_URL, headers=headers, method="GET")
        try:
            with urllib.request.urlopen(req, timeout=8) as resp:
                raw = json.loads(resp.read().decode("utf-8"))
        except urllib.error.HTTPError as e:
            code = getattr(e, "code", 0)
            token_invalid = code in (401, 403)
            return {
                "is_probe_error": True,
                "token_invalid": token_invalid,
                "error_hint": f"HTTP {code}",
            }
        except Exception as e:
            return {
                "is_probe_error": True,
                "token_invalid": False,
                "error_hint": str(e)[:120],
            }

        parsed = parse_wham_usage(raw, filename=filename)
        if not parsed:
            return {
                "is_probe_error": True,
                "token_invalid": False,
                "error_hint": "Không đọc được rate_limit từ wham/usage",
            }
        reset_credits = fetch_codex_reset_credits(token, account_id=str(acc_id or ""))
        return {
            **parsed,
            "quota_observed_at": int(time.time()),
            "reset_credits": reset_credits,
            "quota_loaded": True,
            "is_probe_error": False,
            "token_invalid": False,
            "error_hint": "",
        }

    def get_quota(self, force=False):
        now = time.time()
        if not force and self._cache_data is not None and (now - self._last_probe_time < CODEX_CACHE_SEC):
            return self._cache_data

        creds_payload = self._mgmt_credentials_payload()
        cooldown_map = summarize_auth_cooldowns(AUTH_DIR, creds_payload)
        accounts = self.list_accounts()
        if not accounts:
            empty = {
                "has_usable_accounts": False,
                "usable_count": 0,
                "total_count": 0,
                "email": "",
                "plan": "",
                "used_5h": 0,
                "remaining_5h": 100,
                "reset_5h": "",
                "used_weekly": 0,
                "remaining_weekly": 100,
                "reset_weekly": "",
                "accounts": [],
            }
            self._cache_data = empty
            self._last_probe_time = now
            return empty

        probe_targets = []
        for acc in accounts:
            if acc["is_paused"] or acc["disabled"] or acc["token_expired"]:
                continue
            path = os.path.join(AUTH_DIR, acc["file"])
            if os.path.exists(path):
                probe_targets.append((acc, path))

        probed_by_email = {}
        if probe_targets:
            def _run(item):
                acc, path = item
                return acc["email"].lower(), self._probe_account_file(path, acc["file"])

            with ThreadPoolExecutor(max_workers=min(6, len(probe_targets))) as executor:
                for key, res in executor.map(_run, probe_targets):
                    probed_by_email[key] = res

        enriched = []
        for idx, acc in enumerate(accounts):
            key = acc["email"].lower()
            p = probed_by_email.get(key)
            cd = cooldown_map.get(acc["file"], empty_cooldown_info())
            if p is not None and not acc["is_paused"] and not acc["disabled"]:
                if not p.get("is_probe_error"):
                    self._per_account_cache[key] = p
                elif not p.get("token_invalid") and key in self._per_account_cache:
                    prev = self._per_account_cache[key]
                    p = {**prev, "quota_stale": True, "error_hint": p.get("error_hint", "")}

                token_invalid = bool(p.get("token_invalid"))
                is_usable = not token_invalid
                used_5h = int(p.get("used_5h", 0))
                used_wk = int(p.get("used_weekly", 0))
                is_available = is_usable and not p.get("is_probe_error") and used_5h < 100 and used_wk < 100 and not cd["has_credential_wide_cooldown"]
                enriched.append({
                    **cd,
                    "email": acc["email"],
                    "file": acc["file"],
                    "account_id": acc["account_id"],
                    "plan": p.get("plan") or acc["plan"],
                    "priority": idx + 1,
                    "disabled": acc["disabled"],
                    "is_paused": acc["is_paused"],
                    "is_usable": is_usable,
                    "is_available": is_available,
                    "quota_loaded": bool(p.get("quota_loaded")),
                    "quota_observed_at": p.get("quota_observed_at", 0),
                    "quota_stale": bool(p.get("quota_stale")),
                    "reset_credits_status": ("stale" if p.get("quota_stale") else "known") if p.get("reset_credits") is not None else "unknown",
                    "is_probe_error": bool(p.get("is_probe_error")),
                    "error_hint": str(p.get("error_hint") or ""),
                    "used_5h": used_5h,
                    "remaining_5h": int(p.get("remaining_5h", max(0, 100 - used_5h))),
                    "reset_5h": str(p.get("reset_5h") or ""),
                    "reset_5h_ts": int(p.get("reset_5h_ts") or 0),
                    "used_weekly": used_wk,
                    "remaining_weekly": int(p.get("remaining_weekly", max(0, 100 - used_wk))),
                    "reset_weekly": str(p.get("reset_weekly") or ""),
                    "reset_weekly_ts": int(p.get("reset_weekly_ts") or 0),
                    "reset_credits": p.get("reset_credits"),
                })
            else:
                enriched.append({
                    **cd,
                    "email": acc["email"],
                    "file": acc["file"],
                    "account_id": acc["account_id"],
                    "plan": acc["plan"],
                    "priority": idx + 1,
                    "disabled": acc["disabled"],
                    "is_paused": acc["is_paused"],
                    "is_usable": False,
                    "is_available": False,
                    "quota_loaded": False,
                    "is_probe_error": bool(acc["token_expired"]) and not acc["disabled"] and not acc["is_paused"],
                    "error_hint": "Token hết hạn" if (acc["token_expired"] and not acc["disabled"]) else "",
                    "used_5h": 0,
                    "remaining_5h": 0,
                    "reset_5h": "",
                    "reset_5h_ts": 0,
                    "used_weekly": 0,
                    "remaining_weekly": 0,
                    "reset_weekly": "",
                    "reset_weekly_ts": 0,
                })

        usable_accounts = [a for a in enriched if a["is_usable"]]
        active = (
            next((a for a in usable_accounts if a["is_available"] and not a["in_cooldown"]), None)
            or next((a for a in usable_accounts if a["is_available"]), None)
            or (usable_accounts[0] if usable_accounts else enriched[0])
        )

        result = {
            "has_usable_accounts": len(usable_accounts) > 0,
            "usable_count": len(usable_accounts),
            "total_count": len(enriched),
            "email": active["email"],
            "plan": active["plan"],
            "used_5h": active["used_5h"],
            "remaining_5h": active["remaining_5h"],
            "reset_5h": active["reset_5h"],
            "used_weekly": active["used_weekly"],
            "remaining_weekly": active["remaining_weekly"],
            "reset_weekly": active["reset_weekly"],
            "reset_credits": active.get("reset_credits"),
            "accounts": enriched,
        }
        self._cache_data = result
        self._last_probe_time = now
        return result

    def set_order(self, ordered_emails):
        if not isinstance(ordered_emails, list) or not ordered_emails:
            return 400, {"ok": False, "error": "Danh sách thứ tự Codex không hợp lệ"}
        accounts = [a for a in self.list_accounts() if not a["is_paused"]]
        if not accounts:
            return 404, {"ok": False, "error": "Không có tài khoản Codex hoạt động"}
        by_lower = {a["email"].lower(): a for a in accounts}
        new_order = []
        seen = set()
        for raw in ordered_emails:
            key = str(raw or "").strip().lower()
            if key in by_lower and key not in seen:
                new_order.append(by_lower[key]["email"])
                seen.add(key)
        for acc in accounts:
            key = acc["email"].lower()
            if key not in seen:
                new_order.append(acc["email"])
                seen.add(key)
        if not new_order:
            return 404, {"ok": False, "error": "Không khớp tài khoản Codex nào"}
        doc = self._read_accounts_doc()
        codex_doc = doc.setdefault("providers", {}).setdefault("codex", {})
        codex_doc.setdefault("drainOrder", {})["orderedIds"] = new_order
        self._write_accounts_doc(doc)
        total = len(new_order)
        for idx, em in enumerate(new_order):
            item = by_lower.get(em.lower())
            if item:
                prio = max(1, total - idx + 1)
                self._write_json_field(item["file"], "priority", prio)
                try:
                    mgmt.request("credentials_fields", "PATCH", {"name": item["file"], "priority": prio}, timeout=5)
                except Exception:
                    pass
        self.invalidate_cache()
        return 200, {"ok": True, "primary": new_order[0], "order": new_order}

    def set_primary(self, email):
        acc = self._find_account(email)
        if not acc:
            return 404, {"ok": False, "error": f"Không tìm thấy tài khoản Codex '{email}'"}
        if acc["is_paused"] or acc["disabled"]:
            return 409, {"ok": False, "error": f"Tài khoản '{acc['email']}' đang bị tắt hoặc cách ly"}
        accounts = [a for a in self.list_accounts() if not a["is_paused"]]
        new_order = [acc["email"]] + [a["email"] for a in accounts if a["email"].lower() != acc["email"].lower()]
        return self.set_order(new_order)

    def set_account_enabled(self, email, enabled):
        acc = self._find_account(email)
        if not acc:
            return 404, {"ok": False, "error": f"Không tìm thấy tài khoản Codex '{email}'"}
        if acc["is_paused"]:
            return 409, {"ok": False, "error": f"Tài khoản '{acc['email']}' đang bị cách ly"}
        disabled = not bool(enabled)
        self._write_json_field(acc["file"], "disabled", disabled)
        try:
            mgmt.request("credentials_fields", "PATCH", {"name": acc["file"], "disabled": disabled}, timeout=5)
        except Exception:
            pass
        self.invalidate_cache()
        return 200, {"ok": True, "email": acc["email"], "enabled": bool(enabled)}

    def consume_reset_credit(self, email, credit_id=None, request_id=None):
        acc = self._find_account(email)
        if not acc:
            return 404, {"ok": False, "error": f"Không tìm thấy tài khoản Codex '{email}'"}
        if acc["is_paused"]:
            return 409, {"ok": False, "error": f"Tài khoản '{acc['email']}' đang bị cách ly"}
        path = os.path.join(AUTH_DIR, acc["file"])
        try:
            with open(path, "r", encoding="utf-8") as f:
                d = json.load(f)
        except (OSError, ValueError) as e:
            return 500, {"ok": False, "error": f"Không đọc được file credential Codex: {e}"}
        token = d.get("access_token")
        acc_id = str(d.get("account_id") or acc.get("account_id") or "")
        status, res = consume_codex_reset_credit(
            token,
            account_id=acc_id,
            credit_id=credit_id,
            request_id=request_id,
        )
        if res.get("ok"):
            self._per_account_cache.pop(acc["email"].lower(), None)
            self.invalidate_cache()
        return status, res
