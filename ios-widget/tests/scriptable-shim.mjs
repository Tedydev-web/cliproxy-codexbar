import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const HERE = dirname(fileURLToPath(import.meta.url));
export const WIDGET_DIR = join(HERE, "..");
export const SECRET = "test-secret";
const AsyncFunction = Object.getPrototypeOf(async function () {}).constructor;

export function fixture(name) {
  return JSON.parse(readFileSync(join(HERE, "fixtures", name), "utf8"));
}

function makeAny(log, label = "any") {
  const target = function () {};
  return new Proxy(target, {
    get(t, prop) {
      if (prop === "then") return undefined;
      if (prop === Symbol.toPrimitive) return () => label;
      if (prop === "toString" || prop === "valueOf") return () => label;
      if (prop in t) return t[prop];
      return makeAny(log, `${label}.${String(prop)}`);
    },
    set(t, prop, value) {
      t[prop] = value;
      return true;
    },
    apply(t, thisArg, argv) {
      const name = label.split(".").pop();
      if (name.startsWith("add") || name.startsWith("present") || name === "setText") log.push({ call: name, args: argv });
      return makeAny(log, `${label}()`);
    },
    construct(t, argv) {
      log.push({ call: `new ${label}`, args: argv });
      return makeAny(log, `${label}#`);
    }
  });
}

export function makeBridge({ files = {}, secret = SECRET, pool, agy, offline = false } = {}) {
  const calls = [];
  const writes = [];
  const serve = (name) => {
    const code = (files[name] ?? readFileSync(join(WIDGET_DIR, name), "utf8")).replace("PASTE_CLIPROXY_BRIDGE_SECRET_HERE", secret);
    return { code, etag: `"${createHash("sha256").update(code).digest("hex").slice(0, 32)}"` };
  };
  return {
    calls,
    writes,
    secret,
    offline,
    pool: pool ?? fixture("pool-status.json"),
    agy: agy ?? fixture("antigravity-quota.json"),
    handle(req) {
      const url = new URL(req.url);
      const method = req.method || "GET";
      calls.push(`${method} ${url.pathname}`);
      if (this.offline) throw new Error("The network connection was lost.");
      if (req.headers?.Authorization !== `Bearer ${this.secret}`) return { status: 401, body: '{"error":"Unauthorized"}' };
      if (url.pathname.startsWith("/v1/widget/")) {
        const name = url.pathname.slice("/v1/widget/".length);
        try {
          const { code, etag } = serve(name);
          return { status: 200, headers: { Etag: etag }, body: method === "HEAD" ? "" : code };
        } catch (_) {
          return { status: 404, body: '{"error":"Unknown widget"}' };
        }
      }
      if (url.pathname === "/v1/pool-status") return { status: 200, body: JSON.stringify(this.pool) };
      if (url.pathname === "/v1/antigravity-quota") return { status: 200, body: JSON.stringify(this.agy) };
      if (url.pathname === "/v1/notify-status") {
        const n = this.pool.notify || { silence: null, open_incidents: [], recent_24h: { sent: 0, loud: 0, silenced: 0, failed: 0 } };
        return { status: 200, body: JSON.stringify({ ...n, recent: this.notifyRecent || [] }) };
      }
      if (method === "POST") {
        const body = req.body ? JSON.parse(req.body) : {};
        writes.push({ path: url.pathname, body });
        if (url.pathname === "/v1/notify-silence") {
          const until = body.clear ? null : Math.floor(Date.now() / 1000) + Number(body.minutes || 30) * 60;
          const silence = until ? { until, reason: body.reason || "bảo trì" } : null;
          if (this.pool.notify) this.pool.notify.silence = silence;
          return { status: 200, body: JSON.stringify({ ok: true, silence }) };
        }
        if (url.pathname === "/v1/set-enabled" && body.enabled === false && body.email === "__last__") {
          return { status: 409, body: '{"error":"Refusing to disable the last enabled account"}' };
        }
        return { status: 200, body: JSON.stringify({ ok: true, ...body }) };
      }
      return { status: 404, body: '{"error":"not found"}' };
    }
  };
}

export function makeDevice({ keychain = {}, docs = {} } = {}) {
  return { keychain: { ...keychain }, docs: { ...docs }, notifications: [], pasteboard: [] };
}

export async function runScript(code, { bridge, device, scriptName = "OrbiterClaudeWidget", mode = "widget", family = "large", queryParameters = {}, shortcutParameter, widgetParameter = null, alerts = [], tableSelections = [] }) {
  const log = [];
  const result = { widget: null, shortcutOutput: undefined, alerts: [], tables: [], log, completed: false, consoleLines: [] };
  const fsMap = device.docs;
  device.dirs = device.dirs || new Set(["/docs", "/lib"]);
  const fileManager = {
    documentsDirectory: () => "/docs",
    libraryDirectory: () => "/lib",
    joinPath: (a, b) => `${a}/${b}`,
    fileExists: (p) => p in fsMap || device.dirs.has(p) || Object.keys(fsMap).some((k) => k.startsWith(`${p}/`)),
    createDirectory: (p) => { device.dirs.add(p); },
    readString: (p) => fsMap[p],
    writeString: (p, s) => {
      fsMap[p] = s;
    },
    listContents: (d) => Object.keys(fsMap).filter((k) => k.startsWith(`${d}/`) && !k.slice(d.length + 1).includes("/")).map((k) => k.slice(d.length + 1)),
    remove: (p) => {
      delete fsMap[p];
    }
  };

  class Request {
    constructor(url) {
      this.url = url;
      this.method = "GET";
      this.headers = {};
      this.response = null;
    }
    async loadString() {
      const r = bridge.handle(this);
      this.response = { statusCode: r.status, headers: r.headers || {} };
      return r.body;
    }
    async loadJSON() {
      return JSON.parse(await this.loadString());
    }
  }

  class Alert {
    constructor() {
      this.actions = [];
      this.fields = [];
      result.alerts.push(this);
    }
    addAction(t) { this.actions.push(t); }
    addDestructiveAction(t) { this.actions.push(t); }
    addCancelAction(t) { this.cancel = t; }
    addTextField(p, v = "") { this.fields.push(v); }
    addSecureTextField(p, v = "") { this.fields.push(v); }
    textFieldValue(i) { return this.fields[i]; }
    async present() { return this.answer(); }
    async presentAlert() { return this.answer(); }
    async presentSheet() { return this.answer(); }
    answer() {
      const next = alerts.shift();
      if (next === undefined) return -1;
      if (typeof next === "object") {
        this.fields = next.fields ?? this.fields;
        return next.choice;
      }
      if (typeof next === "string") return this.actions.indexOf(next);
      return next;
    }
  }

  class UITableRow {
    constructor() { this.cells = []; this.dismissOnSelect = true; }
    addText(title, subtitle) { const c = { title, subtitle }; this.cells.push(c); return makeAny(log, "cell"); }
    addButton(title) { this.cells.push({ title }); return makeAny(log, "cell"); }
    addImage() { return makeAny(log, "cell"); }
  }

  result.timers = [];
  const Timer = {
    schedule(ms, repeats, cb) {
      const t = { ms, repeats, cb, invalidated: false, invalidate() { this.invalidated = true; } };
      result.timers.push(t);
      return t;
    }
  };

  class UITable {
    constructor() { this.rows = []; result.tables.push(this); }
    addRow(r) { this.rows.push(r); }
    removeAllRows() { this.rows = []; }
    reload() {}
    async present() {
      for (const pick of tableSelections.splice(0)) {
        const row = this.rows.find((r) => r.cells.some((c) => String(c.title ?? "").includes(pick)) && r.onSelect);
        if (!row) throw new Error(`table row "${pick}" not found in: ${this.rows.map((r) => r.cells.map((c) => c.title).join("|")).join(" / ")}`);
        await row.onSelect();
      }
      for (const t of result.timers.filter((x) => !x.invalidated)) await t.cb();
    }
  }

  class Notification {
    constructor() { this.title = ""; this.body = ""; this.sound = "default"; }
    async schedule() { device.notifications.push({ id: this.identifier, title: this.title, body: this.body, sound: this.sound, openURL: this.openURL }); }
    static async allPending() { return []; }
    static async allDelivered() { return []; }
    static removePending() {}
  }

  const any = (label) => makeAny(log, label);
  const globals = {
    FileManager: { local: () => fileManager, iCloud: () => fileManager },
    Keychain: {
      contains: (k) => k in device.keychain,
      get: (k) => device.keychain[k],
      set: (k, v) => { device.keychain[k] = v; },
      remove: (k) => { delete device.keychain[k]; }
    },
    args: { widgetParameter, queryParameters, shortcutParameter },
    config: {
      runsInWidget: mode === "widget",
      runsInApp: mode === "app",
      runsWithSiri: mode === "siri",
      widgetFamily: mode === "widget" ? family : null
    },
    Script: {
      name: () => scriptName,
      setWidget: (w) => { result.widget = w; },
      complete: () => { result.completed = true; },
      setShortcutOutput: (v) => { result.shortcutOutput = v; }
    },
    URLScheme: { forRunningScript: () => `scriptable:///run/${encodeURIComponent(scriptName)}` },
    Request,
    Alert,
    UITable,
    UITableRow,
    Timer,
    UITableCell: any("UITableCell"),
    Notification,
    Pasteboard: { copy: (s) => device.pasteboard.push(s), copyString: (s) => device.pasteboard.push(s) },
    ListWidget: any("ListWidget"),
    Color: any("Color"),
    Font: any("Font"),
    LinearGradient: any("LinearGradient"),
    Size: any("Size"),
    Point: any("Point"),
    Rect: any("Rect"),
    Path: any("Path"),
    DrawContext: any("DrawContext"),
    SFSymbol: any("SFSymbol"),
    Image: any("Image"),
    Data: any("Data"),
    WidgetText: any("WidgetText"),
    Device: any("Device"),
    console: { log: (s) => result.consoleLines.push(String(s)), warn: (s) => result.consoleLines.push(String(s)), error: (s) => result.consoleLines.push(String(s)) }
  };
  const saved = {};
  for (const [name, value] of Object.entries(globals)) {
    saved[name] = Object.getOwnPropertyDescriptor(globalThis, name);
    Object.defineProperty(globalThis, name, { value, configurable: true, writable: true });
  }
  try {
    await new AsyncFunction(code)();
  } finally {
    for (const [name, desc] of Object.entries(saved)) {
      if (desc) Object.defineProperty(globalThis, name, desc);
      else delete globalThis[name];
    }
  }
  return result;
}

export function texts(result) {
  return result.log.filter((e) => e.call === "addText").map((e) => String(e.args[0]));
}
