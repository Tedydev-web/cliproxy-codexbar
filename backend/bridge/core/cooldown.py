import datetime
import json
import os

from core.utils import fmt_relative_reset_from_dt, parse_iso_datetime


def empty_cooldown_info(auth_index=""):
    return {
        "auth_index": str(auth_index or ""),
        "in_cooldown": False,
        "has_credential_wide_cooldown": False,
        "cooldown_remaining": "",
        "cooldown_max_sec": 0,
        "cooldown_models": [],
        "cooldown_summary": "",
        "cooldowns": [],
    }


def _parse_active_until(raw_ts, now_dt):
    dt = parse_iso_datetime(raw_ts)
    if not dt or dt.year < 2000:
        return None
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=datetime.timezone.utc)
    if dt <= now_dt:
        return None
    return dt


def _extract_record_list(records, now_dt):
    out = []
    if not isinstance(records, list):
        return out
    for rec in records:
        if not isinstance(rec, dict):
            continue
        status = str(rec.get("status") or "").strip().lower()
        quota = rec.get("quota") if isinstance(rec.get("quota"), dict) else {}
        exceeded = bool(quota.get("exceeded"))
        if status and status != "cooling" and not exceeded:
            continue
        if not status and not exceeded and not rec.get("cooldown_until") and not rec.get("next_retry_after"):
            continue
        raw_until = rec.get("next_retry_after") or quota.get("next_recover_at") or rec.get("cooldown_until") or ""
        dt = _parse_active_until(raw_until, now_dt)
        if not dt:
            continue
        rem_sec = max(1, int((dt - now_dt).total_seconds()))
        model = str(rec.get("model") or "").strip()
        reason = str(rec.get("reason") or rec.get("cooldown_reason") or quota.get("reason") or "cooldown").strip()
        out.append({
            "model": model,
            "reason": reason,
            "reset_at": dt.astimezone(datetime.timezone.utc).isoformat(),
            "remaining_sec": rem_sec,
            "remaining": fmt_relative_reset_from_dt(dt),
        })
    return out


def read_cds_dir(auth_dir, now=None):
    now_dt = now or datetime.datetime.now(datetime.timezone.utc)
    by_auth = {}
    if not auth_dir or not os.path.isdir(auth_dir):
        return by_auth
    try:
        names = sorted(os.listdir(auth_dir))
    except OSError:
        return by_auth
    for fn in names:
        if not fn.endswith(".cds"):
            continue
        path = os.path.join(auth_dir, fn)
        try:
            with open(path, "r", encoding="utf-8") as f:
                doc = json.load(f)
        except (OSError, ValueError):
            continue
        if not isinstance(doc, dict):
            continue
        auth_id = str(doc.get("auth_id") or "").strip()
        if not auth_id:
            continue
        items = _extract_record_list(doc.get("records"), now_dt)
        if items:
            by_auth.setdefault(auth_id, []).extend(items)
    return by_auth


def summarize_auth_cooldowns(auth_dir, credentials_payload=None, now=None):
    now_dt = now or datetime.datetime.now(datetime.timezone.utc)
    cds_by_auth = read_cds_dir(auth_dir, now=now_dt)
    cred_meta = {}
    cred_records = {}
    files = credentials_payload.get("files") if isinstance(credentials_payload, dict) else None
    if isinstance(files, list):
        for entry in files:
            if not isinstance(entry, dict):
                continue
            name = str(entry.get("name") or entry.get("id") or "").strip()
            if not name:
                continue
            auth_index = str(entry.get("auth_index") or entry.get("authIndex") or "").strip()
            cred_meta[name] = auth_index
            recs = []
            snap = entry.get("cooldown_snapshot") or entry.get("cooldownSnapshot")
            if isinstance(snap, dict):
                recs.extend(_extract_record_list(snap.get("records"), now_dt))
            mstates = entry.get("model_states")
            if isinstance(mstates, dict):
                for model_id, st in mstates.items():
                    if isinstance(st, dict):
                        recs.extend(_extract_record_list([dict(st, model=st.get("model") or model_id)], now_dt))
            elif isinstance(mstates, list):
                recs.extend(_extract_record_list(mstates, now_dt))
            if entry.get("unavailable") and entry.get("next_retry_after"):
                dt = _parse_active_until(entry.get("next_retry_after"), now_dt)
                if dt:
                    recs.append({
                        "model": "",
                        "reason": str(entry.get("status_message") or entry.get("status") or "cooldown"),
                        "reset_at": dt.astimezone(datetime.timezone.utc).isoformat(),
                        "remaining_sec": max(1, int((dt - now_dt).total_seconds())),
                        "remaining": fmt_relative_reset_from_dt(dt),
                    })
            if recs:
                cred_records[name] = recs

    out = {}
    for auth_file in sorted(set(cds_by_auth) | set(cred_meta) | set(cred_records)):
        combined = []
        seen = set()
        for rec in cds_by_auth.get(auth_file, []) + cred_records.get(auth_file, []):
            key = (rec["model"], rec["reset_at"])
            if key in seen:
                continue
            seen.add(key)
            combined.append(rec)
        combined.sort(key=lambda r: (-r["remaining_sec"], r["model"]))
        auth_index = cred_meta.get(auth_file, "")
        if not combined:
            out[auth_file] = empty_cooldown_info(auth_index=auth_index)
            continue
        top = combined[0]
        models = []
        for rec in combined:
            if rec["model"] and rec["model"] not in models:
                models.append(rec["model"])
        summary_parts = []
        for rec in combined[:2]:
            label = rec["model"] or "Toàn tài khoản"
            summary_parts.append(f"{label} ({rec['remaining']})")
        if len(combined) > 2:
            summary_parts.append(f"+{len(combined) - 2}")
        out[auth_file] = {
            "auth_index": auth_index,
            "in_cooldown": True,
            "has_credential_wide_cooldown": any(not r["model"] for r in combined),
            "cooldown_remaining": top["remaining"],
            "cooldown_max_sec": top["remaining_sec"],
            "cooldown_models": models,
            "cooldown_summary": ", ".join(summary_parts),
            "cooldowns": combined,
        }
    return out
