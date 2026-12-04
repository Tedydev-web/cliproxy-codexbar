import base64
import datetime
import json
import os
import time
import urllib.error
import urllib.request
from concurrent.futures import ThreadPoolExecutor

from core import mgmt
from core.config import AGY_CACHE_SEC, AGY_HUB_USER_AGENT, AGY_USER_AGENT, get_agy_auth_file
from core.utils import fmt_local_datetime, fmt_relative_reset_from_iso, parse_iso_datetime

WEEKLY_HORIZON_HOURS = 36
DIRECT_PROBE_ENV = "CLIPROXY_AGY_DIRECT_PROBE"


def direct_probe_enabled():
    return os.environ.get(DIRECT_PROBE_ENV, "").strip().lower() in ("1", "true", "yes", "on")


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


def _resolve_identity(auth_data, mgmt_entry=None):
    mgmt_entry = mgmt_entry or {}
    email = mgmt_entry.get("email") or auth_data.get("email")
    if not email and "id_token" in auth_data:
        try:
            payload = json.loads(base64.b64decode(auth_data["id_token"].split(".")[1] + "==").decode("utf-8"))
            email = payload.get("email")
        except Exception:
            pass
    if not email:
        email = "dat.donghieu@gmail.com"
    hints = auth_data.get("antigravity_capability_hints", {})
    project = mgmt_entry.get("project_id") or auth_data.get("project_id") or hints.get("project_id", "default-cli-project")
    return email, project, hints


def _match_mgmt_entry(files, auth_file):
    basename = os.path.basename(auth_file) if auth_file else ""
    fallback = None
    for entry in files:
        if not isinstance(entry, dict):
            continue
        name = str(entry.get("name") or "")
        provider = str(entry.get("provider") or entry.get("type") or "").lower()
        if basename and name == basename:
            return entry
        if fallback is None and (provider == "antigravity" or name.startswith("antigravity-")):
            fallback = entry
    return fallback


def _build_payload(email, project, g5_rem, g5_rel, gw_rem, gw_rel, c5_rem, c5_rel, cw_rem, cw_rel, five_hour_text, models_list, extra=None):
    g5_rel = g5_rel or "5h 0m"
    c5_rel = c5_rel or "5h 0m"
    payload = {
        "email": email,
        "project_id": project or "",
        "tier": "Pro",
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
            "five_hour_text": five_hour_text,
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
        "models": models_list,
    }
    if extra:
        payload.update(extra)
    return payload


class AntigravityProvider:
    def __init__(self):
        self._cache_data = None
        self._last_probe_time = 0

    def ensure_fresh_token(self, auth_file, auth_data):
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
                if diff < 900:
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

    def _passive_quota(self, auth_file, auth_data):
        mgmt_entry = None
        try:
            resp = mgmt.request("credentials", timeout=3)
            mgmt_entry = _match_mgmt_entry(resp.get("files") or [], auth_file)
        except Exception:
            mgmt_entry = None

        if not auth_data and not mgmt_entry:
            return None

        email, project, _ = _resolve_identity(auth_data, mgmt_entry)
        disabled = bool((mgmt_entry or {}).get("disabled"))
        unavailable = bool((mgmt_entry or {}).get("unavailable"))
        status = str((mgmt_entry or {}).get("status") or ("disabled" if disabled else "active"))
        status_msg = str((mgmt_entry or {}).get("status_message") or "")
        next_retry = str((mgmt_entry or {}).get("next_retry_after") or "")
        reset_rel = fmt_relative_reset_from_iso(next_retry) if next_retry else ""
        blocked = disabled or unavailable or status.lower() in ("disabled", "error")
        rem = 0 if blocked else 100
        if disabled:
            text = "Disabled in CLIProxy"
        elif blocked:
            text = status_msg or (f"Cooldown ({reset_rel})" if reset_rel else "Unavailable")
        else:
            text = "Passive (ACP-safe, direct probe off)"

        models_list = []
        model_quotas = (mgmt_entry or {}).get("model_quotas") or {}
        if isinstance(model_quotas, dict):
            for m_id, m_obs in model_quotas.items():
                signals = (m_obs or {}).get("signals") or {}
                raw_rem = signals.get("remaining_fraction")
                m_rem = rem
                if raw_rem is not None:
                    try:
                        m_rem = int(round(float(raw_rem) * 100))
                    except ValueError:
                        m_rem = rem
                raw_reset = str(signals.get("reset_time") or next_retry or "")
                models_list.append({
                    "id": m_id,
                    "name": m_id,
                    "used": 100 - m_rem,
                    "remaining": m_rem,
                    "reset": fmt_local_datetime(raw_reset) if raw_reset else "",
                    "reset_time": raw_reset,
                })
            models_list.sort(key=lambda x: x["id"])

        extra = {
            "passive": True,
            "status": status,
            "status_message": status_msg,
        }
        if mgmt_entry and mgmt_entry.get("tos_appeal_url"):
            extra["tos_appeal_url"] = mgmt_entry["tos_appeal_url"]

        return _build_payload(
            email,
            project,
            rem,
            reset_rel,
            rem,
            reset_rel,
            rem,
            reset_rel,
            rem,
            reset_rel,
            text,
            models_list,
            extra=extra,
        )

    def get_quota(self):
        now = time.time()
        if self._cache_data and (now - self._last_probe_time < AGY_CACHE_SEC):
            return self._cache_data

        auth_file = get_agy_auth_file()
        auth_data = {}
        if auth_file and os.path.exists(auth_file):
            try:
                with open(auth_file, "r", encoding="utf-8") as f:
                    loaded = json.load(f)
                if isinstance(loaded, dict):
                    auth_data = loaded
            except Exception:
                auth_data = {}

        if not direct_probe_enabled():
            result = self._passive_quota(auth_file, auth_data)
            if result is not None:
                self._cache_data = result
                self._last_probe_time = now
            return result

        if not auth_data:
            return None

        try:
            token = self.ensure_fresh_token(auth_file, auth_data)
            email, project, hints = _resolve_identity(auth_data)
            endpoint = hints.get("endpoint", "https://daily-cloudcode-pa.googleapis.com")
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

            with ThreadPoolExecutor(max_workers=4) as executor:
                fetch_results = list(executor.map(_fetch_endpoint, targets))

            summary_data = fetch_results[0] or {}
            quota_data = fetch_results[1] or {}
            raw_models = fetch_results[2] or {}
            prod_summary = fetch_results[3] if include_prod_summary and len(fetch_results) > 3 and fetch_results[3] else {}

            all_groups = (summary_data.get("groups", []) or []) + (prod_summary.get("groups", []) or [])
            folded = fold_quota(all_groups, quota_data.get("buckets", []))
            gemini_5h_rem, gemini_5h_rel = folded["g5"] or (100, "")
            gemini_wk_rem, gemini_wk_rel = folded["gw"] or (100, "")
            claude_5h_rem, claude_5h_rel = folded["c5"] or (100, "5h 0m")
            claude_wk_rem, claude_wk_rel = folded["cw"] or (100, "")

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

            result = _build_payload(
                email,
                project,
                gemini_5h_rem,
                gemini_5h_rel,
                gemini_wk_rem,
                gemini_wk_rel,
                claude_5h_rem,
                claude_5h_rel,
                claude_wk_rem,
                claude_wk_rel,
                "Quota available",
                models_list,
                extra={"passive": False},
            )
            self._cache_data = result
            self._last_probe_time = now
            return result
        except Exception:
            return None
