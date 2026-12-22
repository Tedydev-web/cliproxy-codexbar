"""
RESTful HTTP API Handlers for CLIProxy CodexBar Bridge
"""

import os
import json
import urllib.parse
import hmac
import hashlib
import subprocess
import threading
from http.server import BaseHTTPRequestHandler
from core import mgmt
from core.config import MGMT_SECRET, WIDGET_DIR, WIDGET_FILES
from providers import reauth

ORBITER_NOTIFY_BIN = os.environ.get("ORBITER_NOTIFY_BIN", "/usr/local/bin/orbiter-notify")


def _notify_reset_credit_used(provider, email, result):
    notify_bin = os.environ.get("ORBITER_NOTIFY_BIN", ORBITER_NOTIFY_BIN)
    if not notify_bin or not os.path.isfile(notify_bin):
        return False
    label = "Claude" if provider == "claude" else ("Codex" if provider == "codex" else provider)
    program = str(result.get("program") or "").strip()
    cooldown_text = "Đã xóa" if result.get("cooldown_cleared") else "Chưa xóa / không có"
    cmd = [
        notify_bin,
        "--event", "reset_credit_used",
        "--state", "fire",
        "--var", f"provider={label}",
        "--var", f"account={email}",
        "--field", f"Provider={label}",
        "--field", f"Tài khoản={email}",
        "--field", f"Xóa cooldown={cooldown_text}",
    ]
    if program:
        cmd += ["--field", f"Chương trình={program}"]

    def _run():
        try:
            subprocess.run(cmd, timeout=20, check=False)
        except (OSError, subprocess.SubprocessError):
            pass

    threading.Thread(target=_run, daemon=True).start()
    return True

class BridgeApiHandler(BaseHTTPRequestHandler):
    timeout = 15
    claude_provider = None
    agy_provider = None
    codex_provider = None
    console_provider = None
    backup_provider = None
    usage_collector = None
    gateway_provider = None
    system_provider = None
    ops_provider = None
    notify_provider = None

    def is_authorized(self):
        auth = self.headers.get("Authorization", "")
        token = auth[len("Bearer "):] if auth.startswith("Bearer ") else ""
        return hmac.compare_digest(token, MGMT_SECRET)

    def send_json(self, status_code, data):
        payload = json.dumps(data, ensure_ascii=False).encode("utf-8")
        self.send_response(status_code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    def send_widget(self, name, head=False):
        if name not in WIDGET_FILES:
            self.send_json(404, {"error": f"Unknown widget '{name}'"})
            return
        try:
            with open(os.path.join(WIDGET_DIR, name), "r", encoding="utf-8") as f:
                code = f.read()
        except OSError as e:
            self.send_json(404, {"error": f"Widget '{name}' not deployed: {e}"})
            return
        payload = code.encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "application/javascript; charset=utf-8")
        self.send_header("Cache-Control", "no-store")
        self.send_header("ETag", '"' + hashlib.sha256(payload).hexdigest()[:32] + '"')
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        if not head:
            self.wfile.write(payload)

    def do_HEAD(self):
        if not self.is_authorized():
            self.send_response(401)
            self.end_headers()
            return
        if self.path.startswith("/v1/widget/"):
            self.send_widget(self.path[len("/v1/widget/"):].split("?")[0], head=True)
        else:
            self.send_response(405)
            self.end_headers()

    def routing_order(self, accounts, console_keys):
        prio = self.claude_provider.get_priority_map()
        items = [(prio.get(a["email"], 0), 0, a["email"]) for a in accounts if not a.get("is_paused")]
        items += [(k["priority"], 1, k["id"]) for k in console_keys]
        items.sort(key=lambda t: (-t[0], t[1], t[2]))
        return [t[2] for t in items]

    def pool_payload(self, accounts, gw_info):
        keys = self.console_provider.get_keys() if self.console_provider else []
        payload = {
            "accounts": accounts,
            "gateway": gw_info,
            "console": {"keys": keys},
            "backup": self.backup_provider.get_state() if self.backup_provider else None,
            "order": self.routing_order(accounts, keys),
        }
        if self.notify_provider:
            payload["notify"] = self.notify_provider.get_summary()
        return payload

    def apply_order(self, order):
        from providers.console_route import is_console_id
        order = [str(x) for x in order]
        pool_ids = [x for x in order if not is_console_id(x)]
        console_ids = [x for x in order if is_console_id(x)]
        paused = {a["email"] for a in self.claude_provider.get_pool_status() if a.get("is_paused")}
        effective = [x for x in order if x not in paused]
        ranks = {x: i for i, x in enumerate(effective)}
        total = len(effective)
        if console_ids and self.console_provider:
            status, result = self.console_provider.set_priorities({c: max(1, total - ranks[c] + 1) for c in console_ids})
            if status != 200:
                return status, result
        if pool_ids and not self.claude_provider.set_accounts_order(pool_ids, ranks=ranks, total=total):
            return 400, {"error": "Invalid order payload"}
        return 200, {"ok": True, "order": order}

    def reauth_respond(self, action, *args):
        try:
            res = action(*args)
            if isinstance(res, dict) and res.get("ok"):
                if self.agy_provider and hasattr(self.agy_provider, "invalidate_cache"):
                    self.agy_provider.invalidate_cache()
                if self.claude_provider and hasattr(self.claude_provider, "_last_probe_time"):
                    self.claude_provider._last_probe_time = 0
                if self.codex_provider and hasattr(self.codex_provider, "invalidate_cache"):
                    self.codex_provider.invalidate_cache()
            self.send_json(200, res)
        except reauth.ReauthError as e:
            self.send_json(e.status, {"ok": False, "error": e.message})

    def do_GET(self):
        if self.path == "/health":
            self.send_json(200, {"status": "healthy", "service": "cliproxy-quota-bridge"})
            return
        if not self.is_authorized():
            self.send_json(401, {"error": "Unauthorized"})
            return
        if self.path.startswith("/v1/pool-status"):
            accounts = self.claude_provider.get_pool_status()
            gw_info = self.gateway_provider.get_gateway_info() if self.gateway_provider else None
            self.send_json(200, self.pool_payload(accounts, gw_info))
        elif self.path.startswith("/v1/gateway-telemetry"):
            gw_info = self.gateway_provider.get_gateway_info() if self.gateway_provider else {}
            self.send_json(200, gw_info)
        elif self.path.startswith("/v1/antigravity-quota"):
            data = self.agy_provider.get_quota()
            if data:
                self.send_json(200, data)
            else:
                self.send_json(404, {"error": "Antigravity credentials not found or offline"})
        elif self.path.startswith("/v1/codex-quota"):
            if not self.codex_provider:
                self.send_json(503, {"error": "Codex provider unavailable"})
                return
            query = urllib.parse.parse_qs(urllib.parse.urlsplit(self.path).query)
            force = (query.get("refresh") or ["0"])[0] in ("1", "true", "yes")
            self.send_json(200, self.codex_provider.get_quota(force=force))
        elif self.path.startswith("/v1/system-telemetry"):
            if not self.system_provider:
                self.send_json(503, {"error": "System provider not initialized"})
                return
            metrics = self.system_provider.get_system_metrics()
            ports = self.system_provider.get_listening_ports()
            services = self.system_provider.get_services_status()
            docker_list = self.system_provider.get_docker_containers()
            tunnels = self.system_provider.get_active_tunnels()
            self.send_json(200, {
                "metrics": metrics,
                "ports": ports,
                "services": services,
                "docker": docker_list,
                "tunnels": tunnels
            })
        elif self.path.startswith("/v1/system-metrics"):
            metrics = self.system_provider.get_system_metrics() if self.system_provider else {}
            self.send_json(200, metrics)
        elif self.path.startswith("/v1/usage-summary"):
            if not self.usage_collector:
                self.send_json(503, {"error": "Usage collector unavailable"})
                return
            query = urllib.parse.parse_qs(urllib.parse.urlsplit(self.path).query)
            try:
                days = int((query.get("days") or ["7"])[0])
            except ValueError:
                self.send_json(400, {"error": "'days' must be an integer"})
                return
            self.send_json(200, self.usage_collector.summary(days))
        elif self.path.startswith("/v1/widget/"):
            self.send_widget(self.path[len("/v1/widget/"):].split("?")[0])
        elif self.path.startswith("/v1/system-ports"):
            ports = self.system_provider.get_listening_ports() if self.system_provider else []
            self.send_json(200, {"ports": ports})
        elif self.path.startswith("/v1/ops-status"):
            if not self.ops_provider:
                self.send_json(503, {"error": "Ops provider unavailable"})
                return
            payload = self.ops_provider.get_status()
            payload["metrics"] = self.system_provider.get_system_metrics() if self.system_provider else None
            self.send_json(200, payload)
        elif self.path.startswith("/v1/ops-events"):
            if not self.ops_provider:
                self.send_json(503, {"error": "Ops provider unavailable"})
                return
            query = urllib.parse.parse_qs(urllib.parse.urlsplit(self.path).query)
            try:
                after = int((query.get("after") or ["0"])[0])
                limit = int((query.get("limit") or ["200"])[0])
            except ValueError:
                self.send_json(400, {"error": "'after' and 'limit' must be integers"})
                return
            self.send_json(200, self.ops_provider.get_events(after, limit))
        elif self.path.startswith("/v1/ops-logs"):
            if not self.ops_provider:
                self.send_json(503, {"error": "Ops provider unavailable"})
                return
            query = urllib.parse.parse_qs(urllib.parse.urlsplit(self.path).query)
            arg = lambda k, d="": (query.get(k) or [d])[0]
            try:
                lines = int(arg("lines", "200"))
            except ValueError:
                self.send_json(400, {"error": "'lines' must be an integer"})
                return
            status, result = self.ops_provider.get_logs(arg("unit"), arg("scope", "system"), lines, arg("cursor"), arg("priority"), arg("q"))
            self.send_json(status, result)
        elif self.path.startswith("/v1/notify-status"):
            if not self.notify_provider:
                self.send_json(503, {"error": "Notify provider unavailable"})
                return
            self.send_json(200, self.notify_provider.get_detail())
        elif self.path.startswith("/v1/reauth-status"):
            query = urllib.parse.parse_qs(urllib.parse.urlsplit(self.path).query)
            self.reauth_respond(reauth.status, (query.get("state") or [""])[0])
        else:
            # Default fallback for CodexBar clients
            accounts = self.claude_provider.get_pool_status()
            gw_info = self.gateway_provider.get_gateway_info() if self.gateway_provider else None
            self.send_json(200, self.pool_payload(accounts, gw_info))

    def do_POST(self):
        if not self.is_authorized():
            self.send_json(401, {"error": "Unauthorized"})
            return
        content_length = int(self.headers.get("Content-Length", 0))
        body = self.rfile.read(content_length)
        try:
            req_data = json.loads(body.decode("utf-8")) if body else {}
        except Exception:
            self.send_json(400, {"error": "Invalid JSON body"})
            return

        if self.path.startswith("/v1/set-priority"):
            target = req_data.get("email") or req_data.get("id")
            if not target:
                self.send_json(400, {"error": "Missing 'email' field"})
                return
            from providers.console_route import is_console_id
            keys = self.console_provider.get_keys() if self.console_provider else []
            pool = self.claude_provider.get_pool_status()
            order = self.routing_order(pool, keys)
            if target not in order:
                self.send_json(404, {"error": f"'{target}' not found in routing order"})
                return
            order.remove(target)
            status, result = self.apply_order([target] + order)
            self.send_json(status, result)

        elif self.path.startswith("/v1/set-order"):
            new_order = req_data.get("order", [])
            if not isinstance(new_order, list) or not new_order:
                self.send_json(400, {"error": "Invalid order payload"})
                return
            status, result = self.apply_order(new_order)
            self.send_json(status, result)

        elif self.path.startswith("/v1/set-backup"):
            if not self.backup_provider:
                self.send_json(503, {"error": "Backup provider unavailable"})
                return
            enabled = req_data.get("enabled")
            if enabled is not None and not isinstance(enabled, bool):
                self.send_json(400, {"error": "'enabled' must be boolean"})
                return
            status, result = self.backup_provider.set_fallback(enabled=enabled, model=req_data.get("model"))
            self.send_json(status, result)

        elif self.path.startswith("/v1/set-enabled"):
            email = req_data.get("email")
            enabled = req_data.get("enabled")
            if not email or not isinstance(enabled, bool):
                self.send_json(400, {"error": "Need 'email' (string) and 'enabled' (bool)"})
                return
            from providers.console_route import is_console_id
            if is_console_id(email):
                status, result = self.console_provider.set_enabled(email, enabled) if self.console_provider else (503, {"error": "Console route provider unavailable"})
            else:
                status, result = self.claude_provider.set_account_enabled(email, enabled)
            self.send_json(status, result)

        elif self.path.startswith("/v1/kill-port"):
            if not self.system_provider:
                self.send_json(503, {"error": "System provider unavailable"})
                return
            port = req_data.get("port")
            pid = req_data.get("pid")
            if not port:
                self.send_json(400, {"error": "Missing 'port' field"})
                return
            res = self.system_provider.kill_port_process(int(port), pid=pid)
            self.send_json(200, res)

        elif self.path.startswith("/v1/tunnel-start"):
            if not self.system_provider:
                self.send_json(503, {"error": "System provider unavailable"})
                return
            port = req_data.get("port")
            if not port:
                self.send_json(400, {"error": "Missing 'port' field"})
                return
            res = self.system_provider.start_quick_tunnel(int(port))
            self.send_json(200, res)

        elif self.path.startswith("/v1/tunnel-stop"):
            if not self.system_provider:
                self.send_json(503, {"error": "System provider unavailable"})
                return
            tunnel_id = req_data.get("tunnel_id")
            if not tunnel_id:
                self.send_json(400, {"error": "Missing 'tunnel_id' field"})
                return
            res = self.system_provider.stop_quick_tunnel(tunnel_id)
            self.send_json(200, res)

        elif self.path.startswith("/v1/restart-service"):
            if not self.system_provider:
                self.send_json(503, {"error": "System provider unavailable"})
                return
            svc = req_data.get("service")
            res = self.system_provider.restart_service(svc)
            self.send_json(200, res)

        elif self.path.startswith("/v1/update-herdr"):
            if not self.system_provider:
                self.send_json(503, {"error": "System provider unavailable"})
                return
            res = self.system_provider.update_herdr()
            self.send_json(200, res)

        elif self.path.startswith("/v1/ops-restart"):
            if not self.ops_provider:
                self.send_json(503, {"error": "Ops provider unavailable"})
                return
            status, result = self.ops_provider.restart(str(req_data.get("unit", "")), str(req_data.get("scope", "system")))
            self.send_json(status, result)

        elif self.path.startswith("/v1/notify-silence"):
            if not self.notify_provider:
                self.send_json(503, {"error": "Notify provider unavailable"})
                return
            status, result = self.notify_provider.set_silence(
                minutes=req_data.get("minutes"),
                reason=req_data.get("reason", ""),
                clear=bool(req_data.get("clear", False)),
            )
            self.send_json(status, result)

        elif self.path.startswith("/v1/reauth-account"):
            self.reauth_respond(reauth.start, req_data.get("email"), req_data.get("provider", "claude"))

        elif self.path.startswith("/v1/reauth-complete"):
            self.reauth_respond(reauth.complete, req_data.get("state"), req_data.get("redirect_url"), req_data.get("project_id"))

        elif self.path.startswith("/v1/reauth-status"):
            self.reauth_respond(reauth.status, req_data.get("state"))

        elif self.path.startswith("/v1/reauth-cancel"):
            self.reauth_respond(reauth.cancel, req_data.get("state"))

        elif self.path.startswith("/v1/claude-setup-token"):
            self.reauth_respond(
                reauth.update_setup_token,
                req_data.get("email"),
                req_data.get("token"),
                bool(req_data.get("probe", True)),
            )

        elif self.path.startswith("/v1/claude-api-key"):
            if not self.console_provider:
                self.send_json(503, {"error": "Console route provider unavailable"})
                return
            status, result = self.console_provider.upsert_key(
                req_data.get("api_key"),
                key_id=req_data.get("id"),
                probe=bool(req_data.get("probe", True)),
            )
            self.send_json(status, result)

        elif self.path.startswith("/v1/agy-set-priority"):
            if not self.agy_provider:
                self.send_json(503, {"error": "Antigravity provider unavailable"})
                return
            status, result = self.agy_provider.set_primary(req_data.get("email"))
            self.send_json(status, result)

        elif self.path.startswith("/v1/agy-set-order"):
            if not self.agy_provider:
                self.send_json(503, {"error": "Antigravity provider unavailable"})
                return
            status, result = self.agy_provider.set_order(req_data.get("order"))
            self.send_json(status, result)

        elif self.path.startswith("/v1/agy-set-enabled"):
            if not self.agy_provider:
                self.send_json(503, {"error": "Antigravity provider unavailable"})
                return
            enabled = req_data.get("enabled")
            if not isinstance(enabled, bool):
                self.send_json(400, {"error": "Need 'email' and boolean 'enabled'"})
                return
            status, result = self.agy_provider.set_account_enabled(req_data.get("email"), enabled)
            self.send_json(status, result)

        elif self.path.startswith("/v1/agy-set-project"):
            if not self.agy_provider:
                self.send_json(503, {"error": "Antigravity provider unavailable"})
                return
            status, result = self.agy_provider.set_project_id(req_data.get("email"), req_data.get("project_id"), personal=req_data.get("personal") is True)
            self.send_json(status, result)

        elif self.path.startswith("/v1/codex-set-priority"):
            if not self.codex_provider:
                self.send_json(503, {"error": "Codex provider unavailable"})
                return
            status, result = self.codex_provider.set_primary(req_data.get("email"))
            self.send_json(status, result)

        elif self.path.startswith("/v1/codex-set-order"):
            if not self.codex_provider:
                self.send_json(503, {"error": "Codex provider unavailable"})
                return
            status, result = self.codex_provider.set_order(req_data.get("order"))
            self.send_json(status, result)

        elif self.path.startswith("/v1/codex-set-enabled"):
            if not self.codex_provider:
                self.send_json(503, {"error": "Codex provider unavailable"})
                return
            enabled = req_data.get("enabled")
            if not isinstance(enabled, bool):
                self.send_json(400, {"error": "Need 'email' and boolean 'enabled'"})
                return
            status, result = self.codex_provider.set_account_enabled(req_data.get("email"), enabled)
            self.send_json(status, result)

        elif self.path.startswith("/v1/routing-cooldown-reset"):
            try:
                res = mgmt.reset_cooldown(
                    auth_index=req_data.get("auth_index"),
                    auth_file=req_data.get("auth_file") or req_data.get("file"),
                    email=req_data.get("email"),
                    provider=req_data.get("provider"),
                    reset_all=bool(req_data.get("all", False)),
                )
            except mgmt.MgmtError as e:
                status = e.status if 400 <= e.status < 500 else 502
                self.send_json(status, {"ok": False, "error": str(e)})
                return
            except OSError as e:
                self.send_json(502, {"ok": False, "error": f"CLIProxy không phản hồi: {e}"})
                return
            if self.agy_provider and hasattr(self.agy_provider, "invalidate_cache"):
                self.agy_provider.invalidate_cache()
            if self.claude_provider and hasattr(self.claude_provider, "_last_probe_time"):
                self.claude_provider._last_probe_time = 0
            if self.codex_provider and hasattr(self.codex_provider, "invalidate_cache"):
                self.codex_provider.invalidate_cache()
            self.send_json(200, res)

        elif self.path.startswith("/v1/provider-reset-credit"):
            provider = str(req_data.get("provider") or "").strip().lower()
            email = str(req_data.get("email") or "").strip()
            if not provider or not email:
                self.send_json(400, {"ok": False, "error": "Cần cung cấp 'provider' và 'email'"})
                return
            if provider == "codex":
                if not self.codex_provider:
                    self.send_json(503, {"ok": False, "error": "Codex provider unavailable"})
                    return
                status, res = self.codex_provider.consume_reset_credit(
                    email=email,
                    credit_id=req_data.get("credit_id"),
                    request_id=req_data.get("request_id"),
                )
            elif provider == "claude":
                if not self.claude_provider:
                    self.send_json(503, {"ok": False, "error": "Claude provider unavailable"})
                    return
                status, res = self.claude_provider.consume_reset_credit(
                    email=email,
                    program=req_data.get("program") or "cedar_ember",
                    grant_id=req_data.get("grant_id") or req_data.get("credit_id"),
                    request_id=req_data.get("request_id"),
                )
            else:
                self.send_json(400, {"ok": False, "error": f"Provider '{provider}' không hỗ trợ Limit Reset Credits"})
                return
            if res.get("ok"):
                cooldown_cleared = False
                try:
                    mgmt.reset_cooldown(email=email, provider=provider)
                    cooldown_cleared = True
                except Exception:
                    cooldown_cleared = False
                res["cooldown_cleared"] = cooldown_cleared
                _notify_reset_credit_used(provider, email, res)
            self.send_json(status, res)

        else:
            self.send_json(404, {"error": "Endpoint not found"})
