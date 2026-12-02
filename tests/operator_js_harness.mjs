// Node-level harness for packages/telephony-operator/webroot/operator.js.
//
// The dashboard logic is an IIFE over a handful of DOM globals, so the
// real file runs unchanged inside a vm context whose document, fetch and
// timers are fakes. Three behaviours are pinned here because they were
// fixed without a test and must not regress: the latest request wins a
// race, a failed load shows a banner whose Retry re-runs the load, and a
// failed refresh keeps the previous render on screen (dimmed, called
// out as stale).
//
// Run: OPERATOR_JS=<path to operator.js> node --test tests/operator_js_harness.mjs
// (wired as checks.x86_64-linux.operator-js-harness).

import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";
import vm from "node:vm";

const operatorSource = readFileSync(
  process.env.OPERATOR_JS ??
    new URL("../packages/telephony-operator/webroot/operator.js", import.meta.url),
  "utf8",
);

class FakeElement {
  constructor(tagName, { id = "", className = "", classes = [] } = {}) {
    this.tagName = tagName.toUpperCase();
    this.id = id;
    this.className = className;
    this.classes = new Set([...className.split(/\s+/).filter(Boolean), ...classes]);
    this.children = [];
    this.parentNode = null;
    this.listeners = new Map();
    this.dataset = {};
    this.style = {};
    this.value = "";
    this.checked = false;
    this.hidden = false;
    this.disabled = false;
    this.textContent = "";
  }

  get firstChild() {
    return this.children[0] ?? null;
  }

  get parentElement() {
    return this.parentNode;
  }

  classList = {
    add: (name) => this.classes.add(name),
    remove: (name) => this.classes.delete(name),
    contains: (name) => this.classes.has(name),
  };

  append(...nodes) {
    for (const node of nodes) {
      const child = typeof node === "string" ? { textContent: node, parentNode: this } : node;
      if (child.parentNode?.children) {
        child.parentNode.children = child.parentNode.children.filter((c) => c !== child);
      }
      child.parentNode = this;
      this.children.push(child);
    }
  }

  replaceChildren(...nodes) {
    for (const child of this.children) child.parentNode = null;
    this.children = [];
    this.append(...nodes);
  }

  before(node) {
    if (!this.parentNode) throw new Error("before(): no parent");
    node.remove();
    const siblings = this.parentNode.children;
    siblings.splice(siblings.indexOf(this), 0, node);
    node.parentNode = this.parentNode;
  }

  remove() {
    if (!this.parentNode) return;
    this.parentNode.children = this.parentNode.children.filter((c) => c !== this);
    this.parentNode = null;
  }

  addEventListener(type, listener) {
    this.listeners.set(type, [...(this.listeners.get(type) ?? []), listener]);
  }

  dispatch(type) {
    for (const listener of this.listeners.get(type) ?? []) listener({ preventDefault() {} });
  }

  click() {
    this.dispatch("click");
  }

  querySelector(selector) {
    const tag = selector.toUpperCase();
    return this.children.find((c) => c.tagName === tag) ?? null;
  }

  findText() {
    const walk = (node) =>
      typeof node === "string"
        ? node
        : (node.textContent ?? "") + (node.children ?? []).map(walk).join("");
    return this.children.map(walk).join("");
  }
}

function boot() {
  const byId = new Map();
  const el = (id, tagName = "div", opts = {}) => {
    const node = new FakeElement(tagName, { id, ...opts });
    byId.set(id, node);
    return node;
  };

  for (const name of [
    "cdr-number",
    "cdr-limit",
    "cdr-newer",
    "cdr-window",
    "cdr-older",
    "cdr-export",
    "sim-dest",
    "sim-when",
    "sim-out",
    "health-pill",
  ]) {
    el(name);
  }
  byId.get("cdr-limit").value = "50";
  const cdrTable = el("cdr-table", "table");
  const cdrHost = el("cdr-host");
  cdrTable.parentNode = cdrHost;
  cdrHost.children.push(cdrTable);
  cdrTable.append(new FakeElement("tbody"));
  el("cdr-auto");
  el("health-auto");
  const cdrFilter = el("cdr-filter", "form");
  const smsList = el("sms-list", "ul");
  const simForm = el("sim-form", "form");
  const healthCards = el("health-cards");
  const tabs = ["calls", "sms", "simulate", "health"].map((name) => {
    const tab = new FakeElement("button", { classes: ["tab"] });
    tab.dataset.tab = name;
    return tab;
  });
  const panels = ["calls", "sms", "simulate", "health"].map((name) => {
    const panel = new FakeElement("section", { classes: ["panel"] });
    panel.id = `tab-${name}`;
    byId.set(panel.id, panel);
    return panel;
  });

  const document = {
    getElementById: (id) => byId.get(id) ?? null,
    createElement: (tagName) => new FakeElement(tagName),
    querySelectorAll: (selector) =>
      selector === ".tab" ? tabs : selector === ".panel" ? panels : [],
  };

  // Scripted fetch: every call lands in the queue with its own resolvers.
  const calls = [];
  const fetch = (url, { signal } = {}) =>
    new Promise((resolve, reject) => {
      calls.push({ url, signal, resolve, reject });
    });

  const intervals = new Map();
  let nextTimer = 1;
  const sandbox = {
    document,
    fetch,
    console: { error() {}, log() {} },
    AbortController,
    AbortSignal,
    DOMException,
    URLSearchParams,
    WeakMap,
    setTimeout,
    clearTimeout,
    setInterval: (fn) => {
      const id = nextTimer++;
      intervals.set(id, fn);
      return id;
    },
    clearInterval: (id) => intervals.delete(id),
  };
  // Banners are inserted BEFORE their host, so every host needs a parent.
  const body = new FakeElement("body");
  for (const host of [cdrHost, smsList, healthCards]) body.append(host);

  vm.runInNewContext(operatorSource, sandbox, { filename: "operator.js" });

  const respond = (call, body, status = 200) =>
    call.resolve({ ok: status < 400, status, json: async () => body });
  const bannerFor = (host) =>
    (host.parentNode?.children ?? []).find((c) => c !== host && c.tagName === "P");

  return {
    byId,
    calls,
    respond,
    bannerFor,
    cdrHost,
    cdrTable,
    smsList,
    healthCards,
    cdrFilter,
    simForm,
    tabs,
  };
}

const settle = () => new Promise((resolve) => setImmediate(resolve));

test("latest request wins: a slow earlier CDR response never overwrites the newer page", async () => {
  const app = boot();
  assert.equal(app.calls.length, 2, "boot fires the CDR and the health load");
  const first = app.calls[0];
  assert.match(first.url, /^\/operator-api\/cdr\?limit=50&offset=0$/);

  app.byId.get("cdr-older").click();
  assert.equal(app.calls.length, 3);
  const second = app.calls[2];
  assert.match(second.url, /offset=50$/);
  assert.equal(first.signal.aborted, true, "the loser's request is aborted");

  app.respond(second, { entries: [{ destination_number: "newer", billsec: 1 }], more: false });
  await settle();
  await settle();
  app.respond(first, { entries: [{ destination_number: "older", billsec: 1 }], more: false });
  await settle();
  await settle();

  const rows = app.cdrTable.querySelector("tbody").children;
  assert.equal(rows.length, 1);
  assert.match(rows[0].children[2].textContent, /newer/);
  assert.equal(app.byId.get("cdr-window").textContent, "51-51");
});

test("a failed load shows a banner whose Retry re-runs the load and a success clears it", async () => {
  const app = boot();
  const [cdrCall, healthCall] = app.calls;
  app.respond(healthCall, { ok: true, checks: {} });
  cdrCall.reject(new Error("HTTP 500"));
  await settle();
  await settle();

  const banner = app.bannerFor(app.cdrHost);
  assert.ok(banner, "a banner sits before the table");
  assert.equal(
    banner.firstChild.textContent,
    "Call record refresh failed: HTTP 500. No call data has loaded yet.",
  );
  const retry = banner.children.find((c) => c.tagName === "BUTTON");
  assert.equal(retry.textContent, "Retry");

  retry.click();
  assert.equal(app.calls.length, 3, "Retry issues a fresh request");
  assert.equal(app.bannerFor(app.cdrHost), banner, "the banner stays until a load succeeds");

  app.respond(app.calls[2], { entries: [], more: false });
  await settle();
  await settle();
  assert.equal(app.bannerFor(app.cdrHost), undefined, "success removes the banner");
  assert.equal(app.cdrHost.style.opacity, "");
});

test("a failed refresh keeps the previous render on screen, dimmed and called out as stale", async () => {
  const app = boot();
  const [cdrCall, healthCall] = app.calls;
  app.respond(healthCall, { ok: true, checks: {} });
  app.respond(cdrCall, {
    entries: [{ caller_id_number: "1000", destination_number: "2000", billsec: 7 }],
    more: true,
  });
  await settle();
  await settle();
  const rowsBefore = app.cdrTable.querySelector("tbody").children;
  assert.equal(rowsBefore.length, 1);

  app.byId.get("cdr-newer").click();
  app.calls[2].reject(new DOMException("deadline", "TimeoutError"));
  await settle();
  await settle();

  const rowsAfter = app.cdrTable.querySelector("tbody").children;
  assert.equal(rowsAfter.length, 1, "the table still holds the last good load");
  assert.match(rowsAfter[0].children[1].textContent, /1000/);
  assert.equal(app.cdrHost.style.opacity, "0.6");
  assert.match(
    app.bannerFor(app.cdrHost).firstChild.textContent,
    /^Call record refresh failed: request timed out\. The table still shows the last successful load and is stale\.$/,
  );
});

test("the SMS tab loads on demand and the health failure degrades the pill", async () => {
  const app = boot();
  const [, healthCall] = app.calls;
  healthCall.reject(new Error("HTTP 502"));
  await settle();
  await settle();
  assert.equal(app.byId.get("health-pill").dataset.state, "error");
  assert.equal(app.byId.get("health-pill").textContent, "health unavailable");

  app.tabs[1].click();
  const smsCall = app.calls.at(-1);
  assert.equal(smsCall.url, "/operator-api/sms");
  app.respond(smsCall, {
    entries: [{ received_at: "t", channel: "whatsapp", from: "a", to: "b", body: "hi" }],
  });
  await settle();
  await settle();
  assert.match(app.smsList.findText(), /WHATSAPP/);
  assert.match(app.smsList.findText(), /hi/);
});
