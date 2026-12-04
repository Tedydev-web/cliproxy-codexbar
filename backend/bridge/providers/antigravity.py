"""
Antigravity (Google Cloud Code) Provider
Handles Google CloudCode quota summary and available models endpoints.
"""

import os
import json
import time
import datetime
import urllib.request
import urllib.error
import base64

from core import mgmt
from core.config import ACCOUNTS_FILE, AUTH_DIR, CLIPROXY_HOME, get_agy_auth_file, AGY_CACHE_SEC, AGY_USER_AGENT, AGY_HUB_USER_AGENT
from core.utils import fmt_relative_reset_from_iso, fmt_local_datetime, parse_iso_datetime

WEEKLY_HORIZON_HOURS = 36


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
            value = (int(round(b.get("remainingFraction", 1.0) * 100)), fmt_relative_reset_from_iso(b.get("resetTime", "")))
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
                out[key] = (int(round(b.get("remainingFraction", 1.0) * 100)), fmt_relative_reset_from_iso(b.get("resetTime", "")))
    return out

class AntigravityProvider:
    def __init__(self):
        self._cache_data = None
        self._last_probe_time = 0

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
                out.append({
                    "email": email,
                    "file": fn,
                    "project_id": (d.get("project_id") or hints.get("project_id") or "") if isinstance(d, dict) else "",
                    "disabled": bool(d.get("disabled")) if isinstance(d, dict) else False,
                    "is_paused": is_paused,
                    "expired": str(d.get("expired") or "") if isinstance(d, dict) else "",
                })
        order = [e.lower() for e in self._ordered_emails()]
        rank = {e: i for i, e in enumerate(order)}
        out.sort(key=lambda a: (a["is_paused"], a["disabled"], rank.get(a["email"].lower(), 999), a["email"].lower()))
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

    def set_primary(self, email):
        acc = self._find_account(email)
        if not acc:
            return 404, {"ok": False, "error": f"Không tìm thấy tài khoản Antigravity '{email}'"}
        if acc["is_paused"] or acc["disabled"]:
            return 409, {"ok": False, "error": f"Tài khoản '{acc['email']}' đang bị tắt hoặc cách ly"}
        accounts = [a for a in self.list_accounts() if not a["is_paused"]]
        new_order = [acc["email"]] + [a["email"] for a in accounts if a["email"].lower() != acc["email"].lower()]
        doc = self._read_accounts_doc()
        agy_doc = doc.setdefault("providers", {}).setdefault("agy", {})
        agy_doc.setdefault("drainOrder", {})["orderedIds"] = new_order
        self._write_accounts_doc(doc)
        total = len(new_order)
        for idx, em in enumerate(new_order):
            item = self._find_account(em)
            if item and not item["is_paused"]:
                try:
                    mgmt.request("credentials_fields", "PATCH", {"name": item["file"], "priority": max(1, total - idx + 1)}, timeout=5)
                except Exception:
                    pass
        self.invalidate_cache()
        return 200, {"ok": True, "primary": acc["email"], "order": new_order}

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

    def set_project_id(self, email, project_id):
        acc = self._find_account(email)
        if not acc or acc["is_paused"]:
            return 404, {"ok": False, "error": f"Không tìm thấy tài khoản Antigravity hoạt động '{email}'"}
        clean = str(project_id or "").strip()
        if not clean or any(c.isspace() for c in clean) or len(clean) > 128:
            return 400, {"ok": False, "error": "GCP Project ID không hợp lệ"}
        path = os.path.join(AUTH_DIR, acc["file"])
        try:
            with open(path, "r", encoding="utf-8") as f:
                data = json.load(f)
            data["project_id"] = clean
            tmp = f"{path}.tmp.{os.getpid()}"
            fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
            with os.fdopen(fd, "w", encoding="utf-8") as f:
                json.dump(data, f, indent=2, ensure_ascii=False)
            os.replace(tmp, path)
        except (OSError, ValueError) as e:
            return 500, {"ok": False, "error": f"Không ghi được project_id: {e}"}
        self.invalidate_cache()
        return 200, {"ok": True, "email": acc["email"], "project_id": clean}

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

    def get_quota(self):
        now = time.time()
        if self._cache_data and (now - self._last_probe_time < AGY_CACHE_SEC):
            return self._cache_data

        auth_file = self._resolve_active_auth_file()
        if not os.path.exists(auth_file):
            return None

        try:
            with open(auth_file, "r", encoding="utf-8") as f:
                d = json.load(f)

            token = self.ensure_fresh_token(auth_file, d)
            
            # Resolve email & project
            email = d.get("email")
            if not email and "id_token" in d:
                try:
                    payload = json.loads(base64.b64decode(d["id_token"].split(".")[1] + "==").decode("utf-8"))
                    email = payload.get("email")
                except Exception:
                    pass
            if not email:
                email = "dat.donghieu@gmail.com"

            hints = d.get("antigravity_capability_hints", {})
            endpoint = hints.get("endpoint", "https://daily-cloudcode-pa.googleapis.com")
            project = d.get("project_id") or hints.get("project_id", "default-cli-project")

            req_headers = {
                "Authorization": f"Bearer {token}",
                "Content-Type": "application/json",
                "User-Agent": AGY_USER_AGENT
            }
            body = json.dumps({"project": project} if project else {}).encode("utf-8")

            gemini_5h_rem = 100
            gemini_5h_rel = ""
            gemini_wk_rem = 100
            gemini_wk_rel = ""
            claude_5h_rem = 100
            claude_5h_rel = "5h 0m"
            claude_wk_rem = 100
            claude_wk_rel = ""

            def _fetch_endpoint(target):
                url_target, headers = target
                try:
                    req = urllib.request.Request(url_target, data=body, headers=headers)
                    with urllib.request.urlopen(req, timeout=5) as resp:
                        return json.loads(resp.read().decode("utf-8"))
                except Exception:
                    return None

            hub_headers = dict(req_headers, **{"User-Agent": AGY_HUB_USER_AGENT})
            targets = [
                (f"{endpoint}/v1internal:retrieveUserQuotaSummary", hub_headers),
                (f"{endpoint}/v1internal:retrieveUserQuota", req_headers),
                (f"{endpoint}/v1internal:fetchAvailableModels", req_headers),
            ]
            include_prod_summary = "cloudcode-pa.googleapis.com" not in endpoint
            if include_prod_summary:
                targets.append(("https://cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary", hub_headers))

            from concurrent.futures import ThreadPoolExecutor
            with ThreadPoolExecutor(max_workers=4) as executor:
                fetch_results = list(executor.map(_fetch_endpoint, targets))

            summary_data = fetch_results[0] or {}
            quota_data = fetch_results[1] or {}
            raw_models = fetch_results[2] or {}
            prod_summary = fetch_results[3] if include_prod_summary and len(fetch_results) > 3 and fetch_results[3] else {}

            all_groups = (summary_data.get("groups", []) or []) + (prod_summary.get("groups", []) or [])
            folded = fold_quota(all_groups, quota_data.get("buckets", []))
            gemini_5h_rem, gemini_5h_rel = folded["g5"] or (gemini_5h_rem, gemini_5h_rel)
            gemini_wk_rem, gemini_wk_rel = folded["gw"] or (gemini_wk_rem, gemini_wk_rel)
            claude_5h_rem, claude_5h_rel = folded["c5"] or (claude_5h_rem, claude_5h_rel)
            claude_wk_rem, claude_wk_rel = folded["cw"] or (claude_wk_rem, claude_wk_rel)
            claude_5h_rel = claude_5h_rel or "5h 0m"

            # 3. Detailed Models (fetchAvailableModels)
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
                        "reset_time": raw_reset
                    })
            models_list.sort(key=lambda x: x["id"])

            if not gemini_5h_rel:
                gemini_5h_rel = "5h 0m"

            result = {
                "email": email,
                "project_id": project or "",
                "tier": "Pro",
                "gemini": {
                    "group_title": "GEMINI MODELS",
                    "group_subtitle": "Models in this group: Gemini Flash, Gemini Pro",
                    "five_hour_remaining": gemini_5h_rem,
                    "five_hour_refresh": gemini_5h_rel,
                    "weekly_remaining": gemini_wk_rem,
                    "weekly_refresh": gemini_wk_rel
                },
                "claude_gpt": {
                    "group_title": "CLAUDE AND GPT MODELS",
                    "group_subtitle": "Models in this group: Claude Opus, Claude Sonnet, GPT-OSS",
                    "five_hour_text": "Quota available",
                    "five_hour_remaining": claude_5h_rem,
                    "five_hour_refresh": claude_5h_rel,
                    "weekly_remaining": claude_wk_rem,
                    "weekly_refresh": claude_wk_rel
                },
                "summary": {
                    "gemini_5h": 100 - gemini_5h_rem,
                    "gemini_5h_remaining": gemini_5h_rem,
                    "gemini_5h_reset": gemini_5h_rel,
                    "gemini_weekly": 100 - gemini_wk_rem,
                    "gemini_weekly_remaining": gemini_wk_rem,
                    "gemini_weekly_reset": gemini_wk_rel,
                    "claude_used": 100 - claude_wk_rem,
                    "claude_remaining": claude_wk_rem,
                    "claude_reset": claude_wk_rel
                },
                "models": models_list,
                "accounts": self.list_accounts(),
            }

            self._cache_data = result
            self._last_probe_time = now
            return result
        except Exception as e:
            return None
