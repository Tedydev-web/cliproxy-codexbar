#!/usr/bin/env python3
"""
CLIProxy Quota Bridge - Main Entry Point (Production-Grade Modular Edition)
High-performance REST API Adapter between CLIProxy and CodexBar macOS.
"""

import sys
import os

# Ensure package modules can be imported
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from http.server import ThreadingHTTPServer
from core.config import BRIDGE_PORT
from providers.claude import ClaudePoolProvider
from providers.antigravity import AntigravityProvider
from providers.codex import CodexPoolProvider
from providers.console_route import ConsoleRouteProvider
from providers.backup import BackupProvider
from providers.usage_store import UsageCollector
from providers.gateway import GatewayProvider
from providers.system import SystemProvider
from providers.ops import OpsProvider
from providers.ops_events import OpsEvents
from providers.notify_state import NotifyStateProvider
from api.handler import BridgeApiHandler

def main():
    claude_prov = ClaudePoolProvider()
    claude_prov._extras.start()
    agy_prov = AntigravityProvider()
    codex_prov = CodexPoolProvider()
    console_prov = ConsoleRouteProvider()
    backup_prov = BackupProvider()
    usage_collector = UsageCollector()
    usage_collector.start()
    gateway_prov = GatewayProvider()
    system_prov = SystemProvider()

    BridgeApiHandler.claude_provider = claude_prov
    BridgeApiHandler.agy_provider = agy_prov
    BridgeApiHandler.codex_provider = codex_prov
    BridgeApiHandler.console_provider = console_prov
    BridgeApiHandler.backup_provider = backup_prov
    BridgeApiHandler.usage_collector = usage_collector
    BridgeApiHandler.gateway_provider = gateway_prov
    BridgeApiHandler.system_provider = system_prov
    ops_prov = OpsProvider()
    ops_prov.events = OpsEvents(ops_prov)
    ops_prov.events.start()
    BridgeApiHandler.ops_provider = ops_prov
    BridgeApiHandler.notify_provider = NotifyStateProvider()

    ThreadingHTTPServer.daemon_threads = True
    server = ThreadingHTTPServer(("0.0.0.0", BRIDGE_PORT), BridgeApiHandler)
    print(f"🚀 CLIProxy Quota Bridge v2 running on port {BRIDGE_PORT}...")
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print("\nStopping server gracefully...")
        server.server_close()

if __name__ == "__main__":
    main()
