"""
Antigravity (Google Cloud Code) Provider
Handles Google CloudCode quota summary and available models endpoints.
"""

import os
import json
import sys
import time
import datetime
import urllib.request
import urllib.error
import base64

from concurrent.futures import ThreadPoolExecutor

from core import mgmt
from core.config import ACCOUNTS_FILE, AUTH_DIR, CLIPROXY_HOME, get_agy_auth_file, AGY_CACHE_SEC, AGY_USER_AGENT, AGY_HUB_USER_AGENT
from core.cooldown import empty_cooldown_info, summarize_auth_cooldowns
from core.utils import fmt_relative_reset_from_iso, fmt_local_datetime, parse_iso_datetime, iso_timestamp

WEEKLY_HORIZON_HOURS = 36
TIER_CACHE_SEC = 6 * 3600


def _tier_text(raw):
    if isinstance(raw, dict):
        return str(raw.get("id") or raw.get("name") or "").strip()
    return str(raw or "").strip()


def normalize_agy_tier(raw):
    t = _tier_text(raw).lower()
    if "ultra" in t:
        return "Ultra"
    if "pro" in t or "plus" in t or "g1-pro" in t:
        return "Pro"
    if "free" in t or "standard" in t or "legacy" in t:
        return "Free"
    return "Pro"


def _tier_from_auth_dict(d):
    if not isinstance(d, dict):
        return ""
    hints = d.get("antigravity_capability_hints") if isinstance(d.get("antigravity_capability_hints"), dict) else {}
    for val in (
        d.get("paid_tier"),
        hints.get("paid_tier"),
        d.get("subscription_tier"),
        d.get("current_tier"),
        hints.get("current_tier"),
        hints.get("tier"),
    ):
        txt = _tier_text(val)
        if txt:
            return txt
    return ""


def _model_capabilities(d, raw_models=None):
    ids = set()
    if isinstance(d, dict):
        hints = d.get("antigravity_capability_hints")
        if isinstance(hints, dict):
            mtl = hints.get("modelThinkingLevels")
            if isinstance(mtl, dict):
                ids.update(str(k).lower() for k in mtl.keys())
            atm = hints.get("adaptiveThinkingModelIds")
            if isinstance(atm, list):
                ids.update(str(k).lower() for k in atm)
            tmi = hints.get("tieredModelIds")
            if isinstance(tmi, dict):
                for vals in tmi.values():
                    if isinstance(vals, list):
                        ids.update(str(k).lower() for k in vals)
    if isinstance(raw_models, dict):
        models = raw_models.get("models")
        if isinstance(models, dict):
            ids.update(str(k).lower() for k in models.keys())
    has_neon = any("neon" in m for m in ids)
    has_carbon = any("carbon" in m for m in ids)
    has_hydrogen = any("hydrogen" in m for m in ids)
    tags = []
    if has_neon:
        tags.append("Neon")
    if has_carbon:
        tags.append("Carbon")
    if has_hydrogen:
        tags.append("Hydrogen")
    return {
        "has_neon": has_neon,
        "has_carbon": has_carbon,
        "has_hydrogen": has_hydrogen,
        "model_tags": tags,
        "model_ids": sorted(ids),
    }


def format_agy_tier(raw, caps=None):
    base = normalize_agy_tier(raw)
    if base == "Pro" and isinstance(caps, dict) and (caps.get("has_carbon") or caps.get("has_neon")):
        return "Pro+"
    return base


def _format_http_error(err):
    code = getattr(err, "code", 0)
    raw = ""
    try:
        raw = err.read().decode("utf-8", "replace")
    except Exception:
        pass
    reason = ""
    message = ""
    try:
        parsed = json.loads(raw) if raw else {}
        eobj = parsed.get("error") if isinstance(parsed, dict) else {}
        if isinstance(eobj, dict):
            message = str(eobj.get("message") or "").strip()
            for det in eobj.get("details") or []:
                if isinstance(det, dict) and det.get("reason"):
                    reason = str(det["reason"]).strip()
                    break
            if not reason and eobj.get("status"):
                reason = str(eobj["status"]).strip()
    except Exception:
        pass
    short_msg = message.splitlines()[0][:120] if message else ""
    if reason and short_msg and reason.lower() not in short_msg.lower():
        return f"HTTP {code} · {reason}: {short_msg}"
    if reason:
        return f"HTTP {code} · {reason}"
    if short_msg:
        return f"HTTP {code}: {short_msg}"
    return f"HTTP {code}"


def hours_until(raw_reset, now=None):
    dt = parse_iso_datetime(raw_reset) if raw_reset else None
    if not dt:
        return None
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=datetime.timezone.utc)
    now = now or datetime.datetime.now(datetime.timezone.utc)
    return (dt - now).total_seconds() / 3600


def fold_quota(groups, buckets, now=None):
    out = {"g5": None, "gw": None, "c5": None, "cw": None}
    for grp in groups:
        grp_name = grp.get("displayName", "").lower()
        for b in grp.get("buckets", []):
            b_id = b.get("bucketId", "")
            window = b.get("window")
            value = (int(round(b.get("remainingFraction", 1.0) * 100)), fmt_relative_reset_from_iso(b.get("resetTime", "")), iso_timestamp(b.get("resetTime")))
            if b_id == "gemini-5h" or ("gemini" in grp_name and window == "5h"):
                out["g5"] = value
            elif b_id == "gemini-weekly" or ("gemini" in grp_name and window == "weekly"):
                out["gw"] = value
            elif b_id == "3p-5h" or (("claude" in grp_name or "gpt" in grp_name) and window == "5h"):
                out["c5"] = value
            elif b_id == "3p-weekly" or (("claude" in grp_name or "gpt" in grp_name) and window == "weekly"):
                out["cw"] = value
    if out["g5"] is None or out["gw"] is None:
        for b in buckets:
            if "gemini" not in b.get("modelId", ""):
                continue
            hours = hours_until(b.get("resetTime"), now)
            if hours is None:
                continue
            key = "gw" if hours >= WEEKLY_HORIZON_HOURS else "g5"
            if out[key] is None:
                out[key] = (int(round(b.get("remainingFraction", 1.0) * 100)), fmt_relative_reset_from_iso(b.get("resetTime", "")), iso_timestamp(b.get("resetTime")))
    return out

class AntigravityProvider:
    def __init__(self):
        self._cache_data = None
        self._last_probe_time = 0
        self._tier_cache = {}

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
        return list(doc.get("providers", {}).get("agy", {}).get("drainOrder", {}).get("orderedIds", []))

    def list_accounts(self):
        out = []
        seen = set()
        paused_dir = os.path.join(CLIPROXY_HOME, "auth-paused")
        for directory, is_paused in ((AUTH_DIR, False), (paused_dir, True)):
            if not os.path.isdir(directory):
                continue
            for fn in sorted(os.listdir(directory)):
                if not (fn.startswith("antigravity-") and fn.endswith(".json")):
                    continue
                path = os.path.join(directory, fn)
                try:
                    with open(path, "r", encoding="utf-8") as f:
                        d = json.load(f)
                except (OSError, ValueError):
                    d = {}
                email = d.get("email") or fn[len("antigravity-"):-5]
                key = email.lower()
                if key in seen:
                    continue
                seen.add(key)
                hints = d.get("antigravity_capability_hints", {}) if isinstance(d, dict) else {}
                caps = _model_capabilities(d)
                out.append({
                    "email": email,
                    "file": fn,
                    "project_id": (d.get("project_id") or hints.get("project_id") or "") if isinstance(d, dict) else "",
                    "tier": format_agy_tier(_tier_from_auth_dict(d), caps),
                    "has_neon": caps["has_neon"],
                    "has_carbon": caps["has_carbon"],
                    "has_hydrogen": caps["has_hydrogen"],
                    "model_tags": caps["model_tags"],
                    "disabled": bool(d.get("disabled")) if isinstance(d, dict) else False,
                    "is_paused": is_paused,
                    "expired": str(d.get("expired") or "") if isinstance(d, dict) else "",
                })
        order = [e.lower() for e in self._ordered_emails()]
        rank = {e: i for i, e in enumerate(order)}
        out.sort(key=lambda a: (a["is_paused"], rank.get(a["email"].lower(), 999), a["disabled"], a["email"].lower()))
        return out

    def _resolve_active_auth_file(self):
        for acc in self.list_accounts():
            if not acc["is_paused"] and not acc["disabled"]:
                p = os.path.join(AUTH_DIR, acc["file"])
                if os.path.exists(p):
                    return p
        return get_agy_auth_file()

    def _find_account(self, email):
        want = str(email or "").strip().lower()
        for acc in self.list_accounts():
            if acc["email"].lower() == want:
                return acc
        return None

    def _write_priority_to_file(self, filename, priority):
        path = os.path.join(AUTH_DIR, filename)
        if not os.path.exists(path):
            return
        try:
            with open(path, "r", encoding="utf-8") as f:
                data = json.load(f)
            if not isinstance(data, dict) or data.get("priority") == priority:
                return
            data["priority"] = priority
            tmp = f"{path}.tmp.{os.getpid()}"
            fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
            with os.fdopen(fd, "w", encoding="utf-8") as f:
                json.dump(data, f, indent=2, ensure_ascii=False)
            os.replace(tmp, path)
        except (OSError, ValueError):
            pass

    def set_order(self, ordered_emails):
        if not isinstance(ordered_emails, list) or not ordered_emails:
            return 400, {"ok": False, "error": "Danh sách thứ tự Antigravity không hợp lệ"}
        accounts = [a for a in self.list_accounts() if not a["is_paused"]]
        if not accounts:
            return 404, {"ok": False, "error": "Không có tài khoản Antigravity hoạt động"}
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
            return 404, {"ok": False, "error": "Không khớp tài khoản Antigravity nào"}
        doc = self._read_accounts_doc()
        agy_doc = doc.setdefault("providers", {}).setdefault("agy", {})
        agy_doc.setdefault("drainOrder", {})["orderedIds"] = new_order
        self._write_accounts_doc(doc)
        total = len(new_order)
        for idx, em in enumerate(new_order):
            item = by_lower.get(em.lower())
            if item:
                prio = max(1, total - idx + 1)
                self._write_priority_to_file(item["file"], prio)
                try:
                    mgmt.request("credentials_fields", "PATCH", {"name": item["file"], "priority": prio}, timeout=5)
                except Exception:
                    pass
        self.invalidate_cache()
        return 200, {"ok": True, "primary": new_order[0], "order": new_order}

    def set_primary(self, email):
        acc = self._find_account(email)
        if not acc:
            return 404, {"ok": False, "error": f"Không tìm thấy tài khoản Antigravity '{email}'"}
        if acc["is_paused"] or acc["disabled"]:
            return 409, {"ok": False, "error": f"Tài khoản '{acc['email']}' đang bị tắt hoặc cách ly"}
        accounts = [a for a in self.list_accounts() if not a["is_paused"]]
        new_order = [acc["email"]] + [a["email"] for a in accounts if a["email"].lower() != acc["email"].lower()]
        return self.set_order(new_order)

    def set_account_enabled(self, email, enabled):
        acc = self._find_account(email)
        if not acc:
            return 404, {"ok": False, "error": f"Không tìm thấy tài khoản Antigravity '{email}'"}
        if acc["is_paused"]:
            return 409, {"ok": False, "error": f"Tài khoản '{acc['email']}' đang bị cách ly — hãy đăng nhập lại OAuth"}
        if not enabled:
            active_others = [a for a in self.list_accounts() if not a["is_paused"] and not a["disabled"] and a["email"].lower() != acc["email"].lower()]
            if not active_others:
                return 409, {"ok": False, "error": "Không thể tắt tài khoản Antigravity hoạt động cuối cùng"}
        try:
            mgmt.request("credentials_fields", "PATCH", {"name": acc["file"], "disabled": not enabled}, timeout=5)
        except Exception:
            pass
        path = os.path.join(AUTH_DIR, acc["file"])
        try:
            with open(path, "r", encoding="utf-8") as f:
                data = json.load(f)
            data["disabled"] = not enabled
            tmp = f"{path}.tmp.{os.getpid()}"
            fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
            with os.fdopen(fd, "w", encoding="utf-8") as f:
                json.dump(data, f, indent=2, ensure_ascii=False)
            os.replace(tmp, path)
        except (OSError, ValueError) as e:
            return 500, {"ok": False, "error": f"Không cập nhật được file credential: {e}"}
        self.invalidate_cache()
        return 200, {"ok": True, "email": acc["email"], "enabled": enabled}

    def set_project_id(self, email, project_id, personal=False):
        acc = self._find_account(email)
        if not acc or acc["is_paused"]:
            return 404, {"ok": False, "error": f"Không tìm thấy tài khoản Antigravity hoạt động '{email}'"}
        clean = str(project_id or "").strip().removeprefix("projects/")
        if not personal and (not clean or any(c.isspace() for c in clean) or len(clean) > 128):
            return 400, {"ok": False, "error": "GCP Project ID không hợp lệ"}
        path = os.path.join(AUTH_DIR, acc["file"])
        try:
            with open(path, "r", encoding="utf-8") as f:
                data = json.load(f)
            if personal:
                data.pop("project_id", None)
                hints = data.get("antigravity_capability_hints")
                if isinstance(hints, dict):
                    hints.pop("project_id", None)
            else:
                data["project_id"] = clean
            tmp = f"{path}.tmp.{os.getpid()}"
            fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
            with os.fdopen(fd, "w", encoding="utf-8") as f:
                json.dump(data, f, indent=2, ensure_ascii=False)
            os.replace(tmp, path)
        except (OSError, ValueError) as e:
            return 500, {"ok": False, "error": f"Không ghi được project_id: {e}"}
        self.invalidate_cache()
        return 200, {"ok": True, "email": acc["email"], "project_id": "" if personal else clean}

    def ensure_fresh_token(self, auth_file, auth_data):
        """Check if Google OAuth token is near expiration (<15m) and auto-refresh via CLIProxy."""
        
        # If auth_data is directly from antigravity-oauth-token
        if "token" in auth_data:
            t = auth_data["token"]
            exp = t.get("expiry")
            needs_refresh = False
            if exp:
                try:
                    exp_dt = datetime.datetime.fromisoformat(exp)
                    diff = (exp_dt - datetime.datetime.now(exp_dt.tzinfo or datetime.timezone.utc)).total_seconds()
                    if diff < 900:
                        needs_refresh = True
                except Exception:
                    needs_refresh = True
            if needs_refresh:
                try:
                    fn = os.path.basename(get_agy_auth_file())
                    if fn.endswith(".json"):
                        resp_d = mgmt.request("credentials_refresh", "POST", {"name": fn}, timeout=5)
                        if resp_d.get("ok"):
                            meta = resp_d.get("auth", {}).get("metadata", {})
                            if meta.get("access_token"):
                                return meta.get("access_token")
                except Exception:
                    pass
            return t.get("access_token")

        exp = auth_data.get("expired")
        needs_refresh = False
        if not exp:
            needs_refresh = True
        else:
            try:
                exp_dt = datetime.datetime.fromisoformat(exp)
                diff = (exp_dt - datetime.datetime.now(exp_dt.tzinfo or datetime.timezone.utc)).total_seconds()
                if diff < 900:  # Less than 15 minutes left
                    needs_refresh = True
            except Exception:
                needs_refresh = True

        if needs_refresh:
            try:
                fn = os.path.basename(auth_file)
                resp_d = mgmt.request("credentials_refresh", "POST", {"name": fn}, timeout=5)
                if resp_d.get("ok"):
                    meta = resp_d.get("auth", {}).get("metadata", {})
                    if meta.get("access_token"):
                        auth_data["access_token"] = meta.get("access_token")
            except Exception:
                pass
        return auth_data.get("access_token")

    def _lookup_code_assist_tier(self, email, endpoint, req_headers):
        key = str(email or "").lower()
        now = time.time()
        cached = self._tier_cache.get(key)
        if cached and (now - cached[0] < TIER_CACHE_SEC):
            return cached[1]
        found = ""
        try:
            payload = json.dumps({"metadata": {"ideType": "ANTIGRAVITY"}}).encode("utf-8")
            req = urllib.request.Request(f"{endpoint}/v1internal:loadCodeAssist", data=payload, headers=req_headers)
            with urllib.request.urlopen(req, timeout=5) as resp:
                data = json.loads(resp.read().decode("utf-8"))
            if isinstance(data, dict):
                found = _tier_text(data.get("paidTier")) or _tier_text(data.get("currentTier"))
        except Exception:
            found = ""
        self._tier_cache[key] = (now, found)
        return found

    def _probe_account_file(self, auth_file, include_models=False):
        with open(auth_file, "r", encoding="utf-8") as f:
            d = json.load(f)

        token = self.ensure_fresh_token(auth_file, d)
        email = d.get("email")
        if not email and "id_token" in d:
            try:
                payload = json.loads(base64.b64decode(d["id_token"].split(".")[1] + "==").decode("utf-8"))
                email = payload.get("email")
            except Exception:
                pass
        if not email:
            base = os.path.basename(auth_file)
            if base.startswith("antigravity-") and base.endswith(".json"):
                email = base[len("antigravity-"):-5]
            else:
                email = "dat.donghieu@gmail.com"

        hints = d.get("antigravity_capability_hints", {}) if isinstance(d.get("antigravity_capability_hints"), dict) else {}
        endpoint = hints.get("endpoint", "https://daily-cloudcode-pa.googleapis.com")
        project = d.get("project_id") or hints.get("project_id", "default-cli-project")

        req_headers = {
            "Authorization": f"Bearer {token}",
            "Content-Type": "application/json",
            "User-Agent": AGY_USER_AGENT,
        }
        body = json.dumps({"project": project} if project else {}).encode("utf-8")

        def _fetch_endpoint(target):
            url_target, headers = target
            try:
                req = urllib.request.Request(url_target, data=body, headers=headers)
                with urllib.request.urlopen(req, timeout=5) as resp:
                    return json.loads(resp.read().decode("utf-8")), None
            except urllib.error.HTTPError as e:
                detail = _format_http_error(e)
                ep_name = url_target.rsplit("/", 1)[-1]
                sys.stderr.write(f"[antigravity] probe {email} ({ep_name}) -> {detail}\n")
                return None, detail
            except Exception as e:
                ep_name = url_target.rsplit("/", 1)[-1]
                sys.stderr.write(f"[antigravity] probe {email} ({ep_name}) -> {type(e).__name__}\n")
                return None, "Lỗi kết nối"

        hub_headers = dict(req_headers, **{"User-Agent": AGY_HUB_USER_AGENT})
        targets = [
            ("summary", (f"{endpoint}/v1internal:retrieveUserQuotaSummary", hub_headers)),
            ("quota", (f"{endpoint}/v1internal:retrieveUserQuota", req_headers)),
        ]
        if include_models:
            targets.append(("models", (f"{endpoint}/v1internal:fetchAvailableModels", req_headers)))
        if "cloudcode-pa.googleapis.com" not in endpoint:
            targets.append(("prod_summary", ("https://cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary", hub_headers)))

        with ThreadPoolExecutor(max_workers=len(targets)) as executor:
            raw_results = list(executor.map(lambda item: _fetch_endpoint(item[1]), targets))

        by_name = {}
        errors = []
        for (name, _), (payload, err) in zip(targets, raw_results):
            if payload is not None:
                by_name[name] = payload
            elif err:
                errors.append(err)

        summary_data = by_name.get("summary") or {}
        quota_data = by_name.get("quota") or {}
        raw_models = by_name.get("models") or {}
        prod_summary = by_name.get("prod_summary") or {}

        has_quota_resp = any(k in by_name for k in ("summary", "quota", "prod_summary"))
        is_probe_error = not has_quota_resp
        error_hint = errors[0] if is_probe_error and errors else ""

        gemini_5h_rem = 100
        gemini_5h_rel = ""
        gemini_wk_rem = 100
        gemini_wk_rel = ""
        claude_5h_rem = 100
        claude_5h_rel = "5h 0m"
        claude_wk_rem = 100
        claude_wk_rel = ""

        all_groups = (summary_data.get("groups", []) or []) + (prod_summary.get("groups", []) or [])
        folded = fold_quota(all_groups, quota_data.get("buckets", []))
        gemini_5h_rem, gemini_5h_rel, gemini_5h_ts = folded["g5"] or (gemini_5h_rem, gemini_5h_rel, 0)
        gemini_wk_rem, gemini_wk_rel, gemini_wk_ts = folded["gw"] or (gemini_wk_rem, gemini_wk_rel, 0)
        claude_5h_rem, claude_5h_rel, claude_5h_ts = folded["c5"] or (claude_5h_rem, claude_5h_rel, 0)
        claude_wk_rem, claude_wk_rel, claude_wk_ts = folded["cw"] or (claude_wk_rem, claude_wk_rel, 0)
        claude_5h_rel = claude_5h_rel or "5h 0m"
        if not gemini_5h_rel and not is_probe_error:
            gemini_5h_rel = "5h 0m"

        models_list = []
        for m_id, m_data in raw_models.get("models", {}).items():
            qi = m_data.get("quotaInfo")
            if qi:
                rem = qi.get("remainingFraction", 1.0)
                used = int(round((1.0 - rem) * 100))
                raw_reset = qi.get("resetTime", "")
                models_list.append({
                    "id": m_id,
                    "name": m_data.get("displayName", m_id),
                    "used": used,
                    "remaining": int(round(rem * 100)),
                    "reset": fmt_local_datetime(raw_reset),
                    "reset_time": raw_reset,
                })
        models_list.sort(key=lambda x: x["id"])

        caps = _model_capabilities(d, raw_models)
        raw_tier = (
            _tier_text(d.get("paid_tier"))
            or _tier_text(hints.get("paid_tier"))
            or _tier_text(summary_data.get("paidTier"))
            or _tier_text(prod_summary.get("paidTier"))
            or _tier_text(summary_data.get("userTier"))
            or _tier_text(prod_summary.get("userTier"))
            or _tier_text(summary_data.get("tier"))
            or _tier_text(prod_summary.get("tier"))
            or _tier_text(d.get("subscription_tier"))
            or self._lookup_code_assist_tier(email, endpoint, req_headers)
            or _tier_text(d.get("current_tier"))
            or _tier_text(hints.get("current_tier"))
            or _tier_text(hints.get("tier"))
        )
        tier = format_agy_tier(raw_tier, caps)
        is_available = (not is_probe_error) and (gemini_5h_rem > 0) and (gemini_wk_rem > 0)

        return {
            "email": email,
            "project_id": project or "",
            "tier": tier,
            "has_neon": caps["has_neon"],
            "has_carbon": caps["has_carbon"],
            "has_hydrogen": caps["has_hydrogen"],
            "model_tags": caps["model_tags"],
            "quota_loaded": has_quota_resp,
            "quota_observed_at": int(time.time()) if has_quota_resp and not is_probe_error and any(folded.values()) else 0,
            "is_available": is_available,
            "is_probe_error": is_probe_error,
            "error_hint": error_hint,
            "gemini_5h_remaining": gemini_5h_rem,
            "gemini_5h_used": 100 - gemini_5h_rem,
            "gemini_5h_reset": gemini_5h_rel,
            "gemini_5h_reset_ts": gemini_5h_ts,
            "gemini_weekly_remaining": gemini_wk_rem,
            "gemini_weekly_used": 100 - gemini_wk_rem,
            "gemini_weekly_reset": gemini_wk_rel,
            "gemini_weekly_reset_ts": gemini_wk_ts,
            "claude_5h_remaining": claude_5h_rem,
            "claude_5h_reset": claude_5h_rel,
            "claude_5h_reset_ts": claude_5h_ts,
            "claude_weekly_remaining": claude_wk_rem,
            "claude_weekly_reset": claude_wk_rel,
            "claude_weekly_reset_ts": claude_wk_ts,
            "models": models_list,
        }

    def _mgmt_credentials_payload(self):
        try:
            data = mgmt.request("credentials", timeout=2.5)
            return data if isinstance(data, dict) else None
        except Exception:
            return None

    def get_quota(self):
        now = time.time()
        if self._cache_data and (now - self._last_probe_time < AGY_CACHE_SEC):
            return self._cache_data

        cooldown_map = summarize_auth_cooldowns(AUTH_DIR, self._mgmt_credentials_payload())
        accounts = self.list_accounts()
        if not accounts:
            auth_file = get_agy_auth_file()
            if not os.path.exists(auth_file):
                return None
            try:
                probed = self._probe_account_file(auth_file, include_models=True)
            except Exception:
                return None
            result = self._build_quota_response(probed, [])
            self._cache_data = result
            self._last_probe_time = now
            return result

        first_enabled_email = next(
            (a["email"].lower() for a in accounts if not a["is_paused"] and not a["disabled"]),
            None,
        )
        probe_targets = []
        for acc in accounts:
            if acc["is_paused"] or acc["disabled"]:
                continue
            path = os.path.join(AUTH_DIR, acc["file"])
            if os.path.exists(path):
                probe_targets.append((acc, path, acc["email"].lower() == first_enabled_email))

        probed_by_email = {}
        if probe_targets:
            def _run_probe(item):
                acc, path, include_models = item
                try:
                    return acc["email"].lower(), self._probe_account_file(path, include_models=include_models)
                except Exception:
                    return acc["email"].lower(), None

            with ThreadPoolExecutor(max_workers=min(6, len(probe_targets))) as executor:
                for key, data in executor.map(_run_probe, probe_targets):
                    if data is not None:
                        probed_by_email[key] = data

        enriched_accounts = []
        for idx, acc in enumerate(accounts):
            key = acc["email"].lower()
            p = probed_by_email.get(key)
            cd = cooldown_map.get(acc["file"], empty_cooldown_info())
            if p is not None and not acc["is_paused"] and not acc["disabled"]:
                quota_avail = bool(p["is_available"])
                is_avail = quota_avail and not cd["has_credential_wide_cooldown"]
                enriched_accounts.append({
                    **acc,
                    **cd,
                    "project_id": p["project_id"] or acc["project_id"],
                    "priority": idx + 1,
                    "tier": p["tier"],
                    "has_neon": p["has_neon"],
                    "has_carbon": p["has_carbon"],
                    "has_hydrogen": p["has_hydrogen"],
                    "model_tags": p["model_tags"],
                    "quota_loaded": p["quota_loaded"],
                    "quota_observed_at": p.get("quota_observed_at", 0),
                    "gemini_5h_reset_ts": p.get("gemini_5h_reset_ts", 0),
                    "gemini_weekly_reset_ts": p.get("gemini_weekly_reset_ts", 0),
                    "claude_5h_reset_ts": p.get("claude_5h_reset_ts", 0),
                    "claude_weekly_reset_ts": p.get("claude_weekly_reset_ts", 0),
                    "claude_5h_used": 100 - p["claude_5h_remaining"],
                    "claude_weekly_used": 100 - p["claude_weekly_remaining"],
                    "quota_available": quota_avail,
                    "is_available": is_avail,
                    "is_probe_error": p["is_probe_error"],
                    "error_hint": p["error_hint"],
                    "gemini_5h_remaining": p["gemini_5h_remaining"],
                    "gemini_5h_used": p["gemini_5h_used"],
                    "gemini_5h_reset": p["gemini_5h_reset"],
                    "gemini_weekly_remaining": p["gemini_weekly_remaining"],
                    "gemini_weekly_used": p["gemini_weekly_used"],
                    "gemini_weekly_reset": p["gemini_weekly_reset"],
                })
            else:
                enriched_accounts.append({
                    **acc,
                    **cd,
                    "priority": idx + 1,
                    "tier": acc.get("tier") or "Pro",
                    "quota_loaded": False,
                    "quota_available": False,
                    "is_available": False,
                    "is_probe_error": False,
                    "error_hint": "",
                    "gemini_5h_remaining": 0,
                    "gemini_5h_used": 0,
                    "gemini_5h_reset": "",
                    "gemini_weekly_remaining": 0,
                    "gemini_weekly_used": 0,
                    "gemini_weekly_reset": "",
                })

        active_key = next(
            (a["email"].lower() for a in enriched_accounts if not a["is_paused"] and not a["disabled"] and a["is_available"] and not a["in_cooldown"]),
            None,
        ) or next(
            (a["email"].lower() for a in enriched_accounts if not a["is_paused"] and not a["disabled"] and a["is_available"]),
            None,
        ) or first_enabled_email or enriched_accounts[0]["email"].lower()
        active_probed = probed_by_email.get(active_key)
        if active_probed is None:
            fallback_acc = next((a for a in enriched_accounts if a["email"].lower() == active_key), enriched_accounts[0])
            active_probed = {
                "email": fallback_acc["email"],
                "project_id": fallback_acc["project_id"],
                "tier": fallback_acc["tier"],
                "gemini_5h_remaining": 0,
                "gemini_5h_reset": "",
                "gemini_weekly_remaining": 0,
                "gemini_weekly_reset": "",
                "claude_5h_remaining": 0,
                "claude_5h_reset": "",
                "claude_weekly_remaining": 0,
                "claude_weekly_reset": "",
                "models": [],
            }

        result = self._build_quota_response(active_probed, enriched_accounts)
        self._cache_data = result
        self._last_probe_time = now
        return result

    def _build_quota_response(self, active, accounts):
        g5_rem = active["gemini_5h_remaining"]
        g5_rel = active["gemini_5h_reset"]
        gw_rem = active["gemini_weekly_remaining"]
        gw_rel = active["gemini_weekly_reset"]
        c5_rem = active["claude_5h_remaining"]
        c5_rel = active["claude_5h_reset"]
        cw_rem = active["claude_weekly_remaining"]
        cw_rel = active["claude_weekly_reset"]
        return {
            "email": active["email"],
            "project_id": active["project_id"],
            "tier": active["tier"],
            "gemini": {
                "group_title": "GEMINI MODELS",
                "group_subtitle": "Models in this group: Gemini Flash, Gemini Pro",
                "five_hour_remaining": g5_rem,
                "five_hour_refresh": g5_rel,
                "weekly_remaining": gw_rem,
                "weekly_refresh": gw_rel,
            },
            "claude_gpt": {
                "group_title": "CLAUDE AND GPT MODELS",
                "group_subtitle": "Models in this group: Claude Opus, Claude Sonnet, GPT-OSS",
                "five_hour_text": "Quota available",
                "five_hour_remaining": c5_rem,
                "five_hour_refresh": c5_rel,
                "weekly_remaining": cw_rem,
                "weekly_refresh": cw_rel,
            },
            "summary": {
                "gemini_5h": 100 - g5_rem,
                "gemini_5h_remaining": g5_rem,
                "gemini_5h_reset": g5_rel,
                "gemini_weekly": 100 - gw_rem,
                "gemini_weekly_remaining": gw_rem,
                "gemini_weekly_reset": gw_rel,
                "claude_used": 100 - cw_rem,
                "claude_remaining": cw_rem,
                "claude_reset": cw_rel,
            },
            "models": active.get("models", []),
            "accounts": accounts,
        }
