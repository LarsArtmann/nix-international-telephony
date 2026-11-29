/* Operator window logic: fetch same-origin JSON (basic auth handled by
 * the browser's native prompt), render, auto-refresh. Read-only by
 * design: nothing here mutates PBX state. */
(() => {
  "use strict";

  const $ = (id) => document.getElementById(id);

  // Every fetch gets a hard deadline so a hung request ends in a visible
  // panel error instead of a silent stall.
  const FETCH_TIMEOUT_MS = 20000;
  const REFRESH_INTERVAL_MS = 15000;

  // --- tabs -----------------------------------------------------------------
  document.querySelectorAll(".tab").forEach((tab) => {
    tab.addEventListener("click", () => {
      document
        .querySelectorAll(".tab")
        .forEach((t) => t.classList.remove("active"));
      tab.classList.add("active");
      document.querySelectorAll(".panel").forEach((p) => (p.hidden = true));
      $(`tab-${tab.dataset.tab}`).hidden = false;
      if (tab.dataset.tab === "calls") refreshCdr();
      if (tab.dataset.tab === "sms") refreshSms();
      if (tab.dataset.tab === "health") refreshHealth();
    });
  });

  async function fetchJson(url, signal) {
    const res = await fetch(url, {
      headers: { Accept: "application/json" },
      // AbortSignal.any combines the caller's race abort with the deadline.
      signal: AbortSignal.any([signal, AbortSignal.timeout(FETCH_TIMEOUT_MS)]),
    });
    if (res.status === 401) {
      // The browser shows its native basic-auth prompt for this request.
      throw new Error("unauthorized (operator sign-in required)");
    }
    if (!res.ok) throw new Error(`HTTP ${res.status}`);
    return res.json();
  }

  // --- panel error banners ----------------------------------------------------
  // A failed request must never look like "no data": the banner states
  // what failed, the previous render stays on screen (dimmed and called
  // out as stale) and Retry re-runs the load. A successful refresh
  // clears the banner and restores full opacity.
  const banners = new WeakMap();

  function showError(host, message, onRetry) {
    let banner = banners.get(host);
    if (!banner) {
      banner = document.createElement("p");
      banner.className = "hint";
      const text = document.createElement("span");
      const retry = document.createElement("button");
      retry.type = "button";
      retry.textContent = "Retry";
      retry.addEventListener("click", onRetry);
      banner.append(text, " ", retry);
      banners.set(host, banner);
    }
    banner.firstChild.textContent = message;
    banner.style.color = "var(--bad)";
    host.style.opacity = "0.6";
    host.before(banner);
  }

  function clearError(host) {
    banners.get(host)?.remove();
    host.style.opacity = "";
  }

  // Deadline aborts arrive as DOMExceptions; a short phrase reads better.
  function errorText(err) {
    return err instanceof DOMException && err.name === "TimeoutError"
      ? "request timed out"
      : err.message;
  }

  // --- CDR viewer -----------------------------------------------------------
  function directionClass(row) {
    if (row.context === "public") return "dir-in";
    if (row.accountcode) return "dir-out";
    return "dir-internal";
  }

  function renderCdr(entries) {
    const tbody = $("cdr-table").querySelector("tbody");
    if (!entries.length) {
      tbody.replaceChildren(
        Object.assign(document.createElement("tr"), {
          innerHTML: '<td colspan="7" class="empty">no call records yet</td>',
        }),
      );
      return;
    }
    tbody.replaceChildren(
      ...entries.map((row) => {
        const tr = document.createElement("tr");
        const cells = [
          [directionClass(row), row.context === "public" ? "in" : "out"],
          ["", row.caller_id_number || "-"],
          ["", row.destination_number],
          ["", row.start ? row.start.replace("T", " ") : "-"],
          ["num", String(row.billsec)],
          ["", row.hangup_cause],
        ];
        cells.forEach(([cls, text]) => {
          const td = document.createElement("td");
          if (cls) td.className = cls;
          td.textContent = text;
          tr.append(td);
        });
        const recTd = document.createElement("td");
        if (row.recording) {
          const a = document.createElement("a");
          a.className = "rec";
          a.href = row.recording;
          a.textContent = "listen";
          a.target = "_blank";
          a.rel = "noopener";
          recTd.append(a);
        } else {
          recTd.textContent = "-";
        }
        tr.append(recTd);
        return tr;
      }),
    );
  }

  // Latest request wins: each refresh draws a ticket from a monotonic
  // counter and may touch the panel only while it is still the newest
  // ticket. Two quick pager clicks must not let the earlier response
  // overwrite the later one, and a stale failure must not disturb the
  // newer request's in-flight state. Starting a refresh also aborts the
  // previous request so the loser stops downloading instead of racing.
  let cdrSeq = 0;
  let cdrController = null;
  let cdrHasEntries = false;

  async function refreshCdr() {
    const ticket = ++cdrSeq;
    const controller = new AbortController();
    cdrController?.abort();
    cdrController = controller;
    const number = $("cdr-number").value.trim();
    const limit = $("cdr-limit").value;
    const params = new URLSearchParams({ limit, offset: cdrOffset });
    if (number) params.set("number", number);
    try {
      const data = await fetchJson(
        `/operator-api/cdr?${params}`,
        controller.signal,
      );
      if (ticket !== cdrSeq) return;
      renderCdr(data.entries);
      cdrHasEntries = data.entries.length > 0;
      $("cdr-newer").disabled = cdrOffset === 0;
      $("cdr-older").disabled = !data.more;
      const from = data.entries.length ? cdrOffset + 1 : 0;
      $("cdr-window").textContent =
        `${from}-${cdrOffset + data.entries.length}`;
      const exportParams = new URLSearchParams();
      if (number) exportParams.set("number", number);
      $("cdr-export").href = `/operator-api/cdr.csv?${exportParams}`;
      clearError($("cdr-table").parentElement);
    } catch (err) {
      // An aborted request lost the race to a newer one; the winner owns
      // the panel, so the loser returns without touching anything.
      if (controller.signal.aborted || ticket !== cdrSeq) return;
      const staleNote = cdrHasEntries
        ? " The table still shows the last successful load and is stale."
        : " No call data has loaded yet.";
      showError(
        $("cdr-table").parentElement,
        `Call record refresh failed: ${errorText(err)}.${staleNote}`,
        refreshCdr,
      );
      console.error("cdr refresh failed:", err);
    }
  }

  // Paging walks in steps of the selected limit; filters restart at page 1.
  let cdrOffset = 0;
  const cdrStep = () => Number($("cdr-limit").value);
  $("cdr-newer").addEventListener("click", () => {
    cdrOffset = Math.max(0, cdrOffset - cdrStep());
    refreshCdr();
  });
  $("cdr-older").addEventListener("click", () => {
    cdrOffset += cdrStep();
    refreshCdr();
  });

  $("cdr-filter").addEventListener("submit", (event) => {
    event.preventDefault();
    cdrOffset = 0;
    refreshCdr();
  });

  // --- SMS ------------------------------------------------------------------
  function renderSms(entries) {
    const list = $("sms-list");
    if (!entries.length) {
      list.replaceChildren(
        Object.assign(document.createElement("li"), {
          textContent: "no messages",
        }),
      );
      return;
    }
    list.replaceChildren(
      ...entries.map((msg) => {
        const li = document.createElement("li");
        const meta = document.createElement("div");
        meta.className = "meta";
        const parts = [msg.received_at];
        const channel = String(msg.channel || "SMS").toUpperCase();
        if (channel !== "SMS") {
          const badge = document.createElement("span");
          badge.className = `chan chan-${channel.toLowerCase()}`;
          badge.textContent = channel;
          parts.push(badge);
        }
        parts.push(`${msg.from} → ${msg.to}`);
        meta.replaceChildren(
          ...parts.flatMap((part, index) => {
            if (index === 0) return [part, " · "];
            if (typeof part === "string") return [part];
            return [part, " "];
          }),
        );
        const body = document.createElement("div");
        body.textContent = msg.body;
        li.append(meta, body);
        return li;
      }),
    );
  }

  // Same latest-wins gate as the CDR panel: a slow auto-refresh tick must
  // not overwrite what a fresher request already rendered.
  let smsSeq = 0;
  let smsController = null;
  let smsHasEntries = false;

  async function refreshSms() {
    const ticket = ++smsSeq;
    const controller = new AbortController();
    smsController?.abort();
    smsController = controller;
    try {
      const data = await fetchJson("/operator-api/sms", controller.signal);
      if (ticket !== smsSeq) return;
      renderSms(data.entries);
      smsHasEntries = data.entries.length > 0;
      clearError($("sms-list"));
    } catch (err) {
      if (controller.signal.aborted || ticket !== smsSeq) return;
      const staleNote = smsHasEntries
        ? " The list still shows the last successful load and is stale."
        : "";
      showError(
        $("sms-list"),
        `SMS refresh failed: ${errorText(err)}.${staleNote}`,
        refreshSms,
      );
      console.error("sms refresh failed:", err);
    }
  }

  // --- Simulator --------------------------------------------------------------
  $("sim-form").addEventListener("submit", async (event) => {
    event.preventDefault();
    const dest = $("sim-dest").value.trim();
    const when = $("sim-when").value;
    const params = new URLSearchParams({ dest });
    if (when) params.set("when", when);
    const out = $("sim-out");
    out.hidden = false;
    out.textContent = "simulating …";
    try {
      const data = await fetchJson(`/operator-api/simulate?${params}`);
      out.textContent = formatSim(data);
    } catch (err) {
      out.textContent = `simulation failed: ${err.message}`;
    }
  });

  function formatSim(result) {
    const lines = [
      `call to ${result.destination} at ${result.time}`,
      ...result.matched_extensions.map((name) => `  extension ${name}`),
      ...result.trace.map(
        (entry) =>
          `  - ${entry.application} ${entry.data}${entry.note ? `  (${entry.note})` : ""}`,
      ),
    ];
    const outcome = result.outcome || {};
    if (outcome.type === "bridge") {
      for (const target of outcome.targets) {
        if (target.type === "extension")
          lines.push(`  => ring ${target.target}`);
        else if (target.type === "pstn")
          lines.push(`  => PSTN ${target.number} via ${target.gateway}`);
        else lines.push(`  => ${target.dial_string}`);
      }
    } else if (outcome.type === "voicemail") {
      lines.push(
        `  => voicemail (${outcome.mode}, box ${outcome.box ?? "n/a"})`,
      );
    } else if (outcome.type === "ivr") {
      lines.push(
        `  => IVR menu ${outcome.menu}${outcome.input ? ` (input ${outcome.input})` : ""}`,
      );
    } else if (outcome.type === "fax") {
      lines.push(`  => receive fax to ${outcome.file}`);
    } else {
      lines.push(`  => ${JSON.stringify(outcome)}`);
    }
    return lines.join("\n");
  }

  // --- Health -----------------------------------------------------------------
  function renderHealth(report) {
    const pill = $("health-pill");
    pill.dataset.state = report.ok ? "ok" : "degraded";
    pill.textContent = report.ok ? "healthy" : "degraded";
    const cards = $("health-cards");
    cards.replaceChildren(
      ...Object.entries(report.checks || {}).map(([name, check]) => {
        const card = document.createElement("div");
        card.className = "card";
        const h = document.createElement("h3");
        h.textContent = name;
        const state = document.createElement("div");
        state.className = `state ${check.state}`;
        state.textContent = check.state;
        card.append(h, state);
        const detail = check.profiles || check.gateways || check.units;
        if (detail) {
          const dl = document.createElement("dl");
          for (const [key, value] of Object.entries(detail)) {
            const dt = document.createElement("dt");
            dt.textContent = key;
            const dd = document.createElement("dd");
            dd.textContent = value;
            dl.append(dt, dd);
          }
          card.append(dl);
        }
        if (check.not_after) {
          const dl = document.createElement("dl");
          const dt = document.createElement("dt");
          dt.textContent = "expires";
          const dd = document.createElement("dd");
          dd.textContent = check.not_after;
          dl.append(dt, dd);
          card.append(dl);
        }
        if (check.error) {
          const p = document.createElement("p");
          p.className = "hint";
          p.textContent = check.error;
          card.append(p);
        }
        return card;
      }),
    );
  }

  let healthSeq = 0;
  let healthController = null;
  let healthHasReport = false;

  async function refreshHealth() {
    const ticket = ++healthSeq;
    const controller = new AbortController();
    healthController?.abort();
    healthController = controller;
    try {
      const report = await fetchJson("/operator-api/health", controller.signal);
      if (ticket !== healthSeq) return;
      renderHealth(report);
      healthHasReport = true;
      clearError($("health-cards"));
    } catch (err) {
      if (controller.signal.aborted || ticket !== healthSeq) return;
      $("health-pill").dataset.state = "error";
      $("health-pill").textContent = "health unavailable";
      const staleNote = healthHasReport
        ? " The cards still show the last successful report and are stale."
        : "";
      showError(
        $("health-cards"),
        `Health refresh failed: ${errorText(err)}. Retries every ${
          REFRESH_INTERVAL_MS / 1000
        } s while auto-refresh is on.${staleNote}`,
        refreshHealth,
      );
      console.error("health refresh failed:", err);
    }
  }

  // --- auto refresh -----------------------------------------------------------
  // Both checkboxes arrive checked from the markup, so their timers must
  // start at load, not only after the first toggle. One sync function
  // owns both start and stop, so the timer can never disagree with the
  // checked state.
  function bindAutoRefresh(boxId, refresh) {
    let timer = null;
    const sync = () => {
      clearInterval(timer);
      timer = $(boxId).checked
        ? setInterval(refresh, REFRESH_INTERVAL_MS)
        : null;
    };
    $(boxId).addEventListener("change", sync);
    sync();
  }
  bindAutoRefresh("cdr-auto", refreshCdr);
  bindAutoRefresh("health-auto", refreshHealth);

  // --- boot ---------------------------------------------------------------------
  refreshCdr();
  refreshHealth();
})();
