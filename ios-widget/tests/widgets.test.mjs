import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { WIDGET_DIR, SECRET, fixture, makeBridge, makeDevice, runScript, texts } from "./scriptable-shim.mjs";

const loader = readFileSync(join(WIDGET_DIR, "OrbiterWidgetLoader.js"), "utf8");
const device = () => makeDevice({ keychain: { "orbiter.bridge.secret": SECRET } });

function poolWith(mutate) {
  const p = fixture("pool-status.json");
  mutate(p.accounts);
  return p;
}

for (const family of ["large", "medium", "accessoryRectangular", "accessoryCircular", "accessoryInline"]) {
  test(`claude widget renders ${family} and links to the control panel`, async () => {
    const bridge = makeBridge();
    const r = await runScript(loader, { bridge, device: device(), mode: "widget", family });
    assert.ok(r.widget, "setWidget was called");
    assert.match(String(r.widget.url), /scriptable:\/\/\/run\/OrbiterClaudeWidget\?action=control$/);
    assert.ok(bridge.calls.includes("GET /v1/pool-status"));
    assert.ok(bridge.calls.includes("GET /v1/widget/OrbiterControl.js"));
    if (family.startsWith("accessory")) assert.ok(texts(r).some((t) => /%/.test(t)), `quota text in ${family}: ${texts(r)}`);
  });
}

test("high 5h usage notifies once per window", async () => {
  const pool = poolWith((a) => { a[0].used_5h = 95; a[0].reset_5h_ts = 1893456000; });
  const bridge = makeBridge({ pool });
  const dev = device();
  await runScript(loader, { bridge, device: dev, mode: "widget" });
  await runScript(loader, { bridge, device: dev, mode: "widget" });
  const quota = dev.notifications.filter((n) => n.id.includes("|5h|"));
  assert.equal(quota.length, 1);
  assert.match(quota[0].openURL, /action=control/);
});

test("quarantined account notifies once", async () => {
  const bridge = makeBridge();
  const dev = device();
  await runScript(loader, { bridge, device: dev, mode: "widget" });
  await runScript(loader, { bridge, device: dev, mode: "widget" });
  assert.equal(dev.notifications.filter((n) => n.id.endsWith("|paused")).length, 1);
});

test("offline widget keeps rendering cached data and skips notifications", async () => {
  const dev = device();
  await runScript(loader, { bridge: makeBridge(), device: dev, mode: "widget" });
  const before = dev.notifications.length;
  const r = await runScript(loader, { bridge: makeBridge({ offline: true }), device: dev, mode: "widget" });
  assert.ok(r.widget);
  assert.equal(dev.notifications.length, before);
});

test("control panel disables an account after confirmation", async () => {
  const bridge = makeBridge();
  await runScript(loader, { bridge, device: device(), mode: "app", tableSelections: ["#2"], alerts: ["Tắt account", "Tắt"] });
  assert.deepEqual(bridge.writes, [{ path: "/v1/set-enabled", body: { email: "projecttoncorporation@gmail.com", enabled: false } }]);
});

test("control panel cancel does not write", async () => {
  const bridge = makeBridge();
  await runScript(loader, { bridge, device: device(), mode: "app", tableSelections: ["#2"], alerts: ["Tắt account", -1] });
  assert.deepEqual(bridge.writes, []);
});

test("control panel sets #1 with confirmation", async () => {
  const bridge = makeBridge();
  await runScript(loader, { bridge, device: device(), mode: "app", tableSelections: ["#2"], alerts: ["Đặt làm #1", "Đặt làm #1"] });
  assert.deepEqual(bridge.writes, [{ path: "/v1/set-priority", body: { email: "projecttoncorporation@gmail.com" } }]);
});

test("control panel re-enables a disabled account", async () => {
  const pool = poolWith((a) => { a[1].is_disabled = true; });
  const bridge = makeBridge({ pool });
  await runScript(loader, { bridge, device: device(), mode: "app", tableSelections: ["#2"], alerts: ["Bật account", "Bật"] });
  assert.deepEqual(bridge.writes, [{ path: "/v1/set-enabled", body: { email: "projecttoncorporation@gmail.com", enabled: true } }]);
});

test("refused disable surfaces the bridge error instead of crashing", async () => {
  const pool = poolWith((a) => { a[1].email = "__last__"; });
  const bridge = makeBridge({ pool });
  const r = await runScript(loader, { bridge, device: device(), mode: "app", tableSelections: ["#2"], alerts: ["Tắt account", "Tắt", 0] });
  assert.ok(r.alerts.some((a) => /last enabled/.test(a.message || "")));
});

test("control panel live-refreshes while open and stops its timer on close", async () => {
  const bridge = makeBridge();
  const r = await runScript(loader, { bridge, device: device(), mode: "app" });
  assert.equal(r.timers.length, 1);
  assert.equal(r.timers[0].repeats, true);
  assert.ok(r.timers[0].ms <= 15000);
  assert.ok(r.timers[0].invalidated);
  assert.ok(bridge.calls.filter((c) => c === "GET /v1/pool-status").length >= 2);
});

test("live refresh while offline does not pop alerts", async () => {
  const bridge = makeBridge();
  const handle = bridge.handle.bind(bridge);
  let poolCalls = 0;
  bridge.handle = (req) => {
    if (req.url.endsWith("/v1/pool-status") && ++poolCalls > 1) bridge.offline = true;
    return handle(req);
  };
  const r = await runScript(loader, { bridge, device: device(), mode: "app" });
  assert.equal(poolCalls, 2);
  assert.equal(r.alerts.length, 0);
});

test("test notification row schedules a notification", async () => {
  const dev = device();
  await runScript(loader, { bridge: makeBridge(), device: dev, mode: "app", tableSelections: ["Gửi thông báo thử"] });
  assert.ok(dev.notifications.some((n) => n.id.startsWith("test-")));
});

test("shortcut status returns a text summary", async () => {
  const r = await runScript(loader, { bridge: makeBridge(), device: device(), mode: "shortcut", shortcutParameter: "status" });
  assert.match(r.shortcutOutput, /Đang chạy: projectplayground2025/);
  assert.match(r.shortcutOutput, /đã cách ly/);
});

test("shortcut switch moves the matching account to #1", async () => {
  const bridge = makeBridge();
  const r = await runScript(loader, { bridge, device: device(), mode: "shortcut", shortcutParameter: "switch toncorp" });
  assert.deepEqual(bridge.writes, [{ path: "/v1/set-priority", body: { email: "projecttoncorporation@gmail.com" } }]);
  assert.match(r.shortcutOutput, /làm #1/);
});

test("shortcut switch refuses a disabled account", async () => {
  const pool = poolWith((a) => { a[1].is_disabled = true; });
  const bridge = makeBridge({ pool });
  const r = await runScript(loader, { bridge, device: device(), mode: "shortcut", shortcutParameter: "switch toncorp" });
  assert.deepEqual(bridge.writes, []);
  assert.match(r.shortcutOutput, /đang tắt/);
});

test("shortcut with ambiguous account does not write", async () => {
  const bridge = makeBridge();
  const r = await runScript(loader, { bridge, device: device(), mode: "shortcut", shortcutParameter: "disable project" });
  assert.deepEqual(bridge.writes, []);
  assert.match(r.shortcutOutput, /Không tìm thấy đúng một account/);
});

test("shortcut accepts dictionary input", async () => {
  const bridge = makeBridge();
  await runScript(loader, { bridge, device: device(), mode: "shortcut", shortcutParameter: { action: "enable", account: "toncorp" } });
  assert.deepEqual(bridge.writes, [{ path: "/v1/set-enabled", body: { email: "projecttoncorporation@gmail.com", enabled: true } }]);
});

test("agy widget renders and agy shortcut returns a summary", async () => {
  const bridge = makeBridge();
  const w = await runScript(loader, { bridge, device: device(), scriptName: "OrbiterAGYWidget", mode: "widget", family: "medium" });
  assert.ok(w.widget);
  const s = await runScript(loader, { bridge, device: device(), scriptName: "OrbiterAGYWidget", mode: "siri" });
  assert.match(s.shortcutOutput, /Gemini 5h/);
});

test("quarantined iOS notification is silent while high 5h usage rings loud", async () => {
  const pool = poolWith((a) => { a[0].used_5h = 95; a[0].reset_5h_ts = 1893456000; });
  const dev = device();
  await runScript(loader, { bridge: makeBridge({ pool }), device: dev, mode: "widget" });
  const q5h = dev.notifications.find((n) => n.id.includes("|5h|"));
  const paused = dev.notifications.find((n) => n.id.endsWith("|paused"));
  assert.equal(q5h.sound, "default");
  assert.equal(paused.sound, null);
});

test("active node maintenance silence suppresses iOS local notifications", async () => {
  const pool = poolWith((a) => { a[0].used_5h = 95; a[0].reset_5h_ts = 1893456000; });
  pool.notify = { silence: { until: Math.floor(Date.now() / 1000) + 1800, reason: "Đổi router" }, open_incidents: [], recent_24h: { sent: 0, loud: 0, silenced: 1, failed: 0 } };
  const dev = device();
  await runScript(loader, { bridge: makeBridge({ pool }), device: dev, mode: "widget" });
  assert.equal(dev.notifications.length, 0);
});

test("control panel toggles maintenance silence via bridge", async () => {
  const pool = fixture("pool-status.json");
  pool.notify = { silence: null, open_incidents: [], recent_24h: { sent: 1, loud: 0, silenced: 0, failed: 0 } };
  const bridge = makeBridge({ pool });
  await runScript(loader, { bridge, device: device(), mode: "app", tableSelections: ["Thông báo & Tạm im"], alerts: ["Tạm im 30 phút"] });
  assert.deepEqual(bridge.writes, [{ path: "/v1/notify-silence", body: { minutes: 30, reason: "bảo trì (iOS)" } }]);
});

test("shortcuts silence, unsilence and alerts work end to end", async () => {
  const bridge = makeBridge();
  const r1 = await runScript(loader, { bridge, device: device(), mode: "shortcut", shortcutParameter: "silence 2h" });
  assert.match(r1.shortcutOutput, /tạm im/i);
  assert.deepEqual(bridge.writes[0], { path: "/v1/notify-silence", body: { minutes: 120, reason: "bảo trì (Siri/Shortcut)" } });

  const r2 = await runScript(loader, { bridge, device: device(), mode: "shortcut", shortcutParameter: "unsilence" });
  assert.match(r2.shortcutOutput, /Đã tắt/);
  assert.deepEqual(bridge.writes[1], { path: "/v1/notify-silence", body: { clear: true } });

  const r3 = await runScript(loader, { bridge, device: device(), mode: "shortcut", shortcutParameter: "alerts" });
  assert.match(r3.shortcutOutput, /Đang bật/);
});
