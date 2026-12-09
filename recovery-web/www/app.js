// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Flipper FZCO
"use strict";

const $ = (sel, el = document) => el.querySelector(sel);

function h(tag, attrs = {}, ...kids) {
  const el = document.createElement(tag);
  for (const [k, v] of Object.entries(attrs)) {
    if (v == null || v === false) continue;
    if (k.startsWith("on")) el.addEventListener(k.slice(2), v);
    else if (k === "class") el.className = v;
    else el.setAttribute(k, v === true ? "" : v);
  }
  for (const kid of kids.flat()) {
    if (kid != null) el.append(kid);
  }
  return el;
}

class LoggedOut extends Error {}

// The same API the docs at /api/docs describe; the page logs in with a cookie, so
// its POSTs carry X-Recovery to show they came from it.
async function api(path, { method = "GET", form, json, body } = {}) {
  const opts = { method, headers: {} };
  if (method !== "GET") opts.headers["X-Recovery"] = "1";
  if (form) opts.body = form instanceof URLSearchParams ? form : new URLSearchParams(form);
  else if (json !== undefined) {
    opts.headers["Content-Type"] = "application/json";
    opts.body = JSON.stringify(json);
  } else if (body !== undefined) opts.body = body;
  const r = await fetch("/api/" + path, opts);
  if (r.status === 401 && path !== "login") {
    showLogin();
    throw new LoggedOut("Log in first");
  }
  const data = await r.json().catch(() => ({}));
  if (!r.ok) throw new Error(data.error || r.statusText);
  return data;
}

// Read a streamed response, handing each piece to onData.
async function follow(url, onData, signal) {
  const r = await fetch(url, { signal });
  if (r.status === 401) {
    showLogin();
    throw new LoggedOut("Log in first");
  }
  if (!r.ok) throw new Error(r.statusText);
  const reader = r.body.getReader();
  for (;;) {
    const { value, done } = await reader.read();
    if (done) return r;
    onData(value, r);
  }
}

const STATES = { running: "Running", ok: "Done", failed: "Failed", cancelled: "Cancelled" };
const stateTag = (s) => h("span", { class: "state " + s }, STATES[s] || s);

function fmtBytes(n) {
  if (n == null) return "?";
  const u = ["B", "KB", "MB", "GB", "TB"];
  let i = 0;
  while (n >= 1024 && i < u.length - 1) { n /= 1024; i++; }
  return n.toFixed(i ? 1 : 0) + " " + u[i];
}

function fmtUptime(s) {
  const d = Math.floor(s / 86400), hr = Math.floor(s / 3600) % 24, m = Math.floor(s / 60) % 60;
  return (d ? d + "d " : "") + (d || hr ? hr + "h " : "") + m + "m";
}

// --- login ---

function showLogin() {
  $("#app").hidden = true;
  $("#login").hidden = false;
  $("#password").focus();
}

$("#login-form").addEventListener("submit", async (e) => {
  e.preventDefault();
  const btn = $("#login-form button");
  btn.disabled = true;
  $("#login-error").textContent = "";
  try {
    await api("login", { method: "POST", form: { password: $("#password").value } });
    $("#password").value = "";
    start();
  } catch (err) {
    $("#login-error").textContent = err.message;
  } finally {
    btn.disabled = false;
  }
});

$("#logout").addEventListener("click", async () => {
  await api("logout", { method: "POST" }).catch(() => {});
  showLogin();
});

// --- output of a job ---

const ANSI = /\x1b\[[0-9;?]*[A-Za-z]/g;

class OutputView {
  constructor() {
    this.pre = h("pre");
    this.title = h("span", { class: "title" });
    this.args = h("span", { class: "args" });
    this.state = h("span");
    this.cancel = h("button", { class: "ghost", onclick: () => this.doCancel() }, "Cancel");
    this.copy = h("button", { class: "ghost", onclick: () => navigator.clipboard?.writeText(this.pre.textContent) }, "Copy");
    this.el = h("div", { class: "output", hidden: true },
      h("div", { class: "output-head" }, this.title, this.args, this.state,
        h("div", { class: "spacer" }), this.copy, this.cancel),
      this.pre);
    this.ctrl = null;
    this.job = null;
  }

  setJob(job) {
    this.job = job;
    this.title.textContent = job.title;
    this.args.textContent = job.args.join(" ");
    this.state.replaceChildren(stateTag(job.state));
    this.cancel.hidden = job.state !== "running";
  }

  async show(job) {
    this.ctrl?.abort();
    const ctrl = (this.ctrl = new AbortController());
    this.el.hidden = false;
    this.pre.textContent = "";
    this.setJob(job);
    const dec = new TextDecoder();
    try {
      await follow(`/api/jobs/${job.id}/output`, (chunk) => {
        const stick = this.pre.scrollTop + this.pre.clientHeight >= this.pre.scrollHeight - 4;
        this.pre.append(dec.decode(chunk, { stream: true }).replace(ANSI, ""));
        if (stick) this.pre.scrollTop = this.pre.scrollHeight;
      }, ctrl.signal);
    } catch (err) {
      if (ctrl.signal.aborted) return;
      this.pre.append(`\n${err.message}\n`);
    }
    if (ctrl.signal.aborted) return;
    // The stream ends just before the job records its exit status.
    for (let i = 0; i < 20; i++) {
      const now = await api(`jobs/${job.id}`).catch(() => null);
      if (!now || this.ctrl !== ctrl) return;
      this.setJob(now);
      if (now.state !== "running") break;
      await new Promise((r) => setTimeout(r, 150));
    }
    pollJobs();
    this.onDone?.();
  }

  async doCancel() {
    if (this.job) this.setJob(await api(`jobs/${this.job.id}/cancel`, { method: "POST" }));
  }
}

// --- tools ---

let catalogue = null;
const views = {};

function confirmAction(action) {
  const dlg = $("#confirm");
  $("#confirm-title").textContent = action.title;
  $("#confirm-text").textContent = action.confirm;
  $("#confirm-ok").textContent = action.title;
  dlg.returnValue = "";
  dlg.showModal();
  return new Promise((resolve) => {
    dlg.addEventListener("close", () => resolve(dlg.returnValue === "ok"), { once: true });
  });
}

// An action's values, in its parameters' order, by their names.
const named = (action, values) =>
  Object.fromEntries((action.params || []).map((p, i) => [p.name, values[i] ?? ""]));

// A data query's path, with its parameters by name.
const dataPath = (name, values) => `data/${name}?${new URLSearchParams(values)}`;

async function runAction(action, values, view) {
  if (action.confirm && !(await confirmAction(action))) return;
  if (action.download) {
    location.href = `/api/download/${action.id}?${new URLSearchParams(named(action, values))}`;
    return;
  }
  try {
    const job = await api(`actions/${action.id}`, { method: "POST", json: named(action, values) });
    view.show(job);
    pollJobs();
  } catch (err) {
    if (!(err instanceof LoggedOut)) alert(err.message);
  }
}

// Parameter kinds whose choices the device lists.
const LISTED = ["profile", "snapshot", "boot", "volume", "mount"];

// Fill each listed select of a page from the device, keeping what was picked.
function refreshLists(selects) {
  const kinds = [...new Set(selects.map(([kind]) => kind))];
  for (const kind of kinds) {
    api(`choices/${kind}`).then((items) => {
      for (const [k, sel] of selects) {
        if (k !== kind) continue;
        const keep = sel.value;
        sel.replaceChildren(...items.map((i) => h("option", { value: i.value }, i.label)));
        if (!items.length) sel.append(h("option", { value: "" }, "None found"));
        if (items.some((i) => i.value === keep)) sel.value = keep;
      }
    }).catch(() => {
      for (const [k, sel] of selects) {
        if (k === kind && !sel.value) sel.replaceChildren(h("option", { value: "" }, "Could not list"));
      }
    });
  }
}

function paramInput(p, selects) {
  if (p.kind === "choice") {
    return h("select", {}, p.options.map(([v, label]) => h("option", { value: v }, label)));
  }
  if (LISTED.includes(p.kind)) {
    const sel = h("select", {}, h("option", { value: "" }, "Loading..."));
    selects.push([p.kind, sel]);
    return sel;
  }
  const placeholder = p.placeholder || (p.optional ? "Optional" : null);
  if (p.kind === "note") return h("textarea", { rows: 3, maxlength: 2000, placeholder });
  return h("input", { type: p.kind === "secret" ? "password" : "text", placeholder });
}

// What to run each time a page is shown.
const onShow = {};

function renderGroup(group, page) {
  const view = (views[group.id] = new OutputView());
  if (group.custom) return;
  const selects = [];
  const actions = catalogue.actions.filter((a) => a.group === group.id);
  const cards = actions.map((a) => {
    const inputs = (a.params || []).map((p) => [p, paramInput(p, selects)]);
    const btn = h("button", { class: a.confirm ? "danger" : "primary" }, a.download ? "Download" : "Run");
    btn.addEventListener("click", () => runAction(a, inputs.map(([, el]) => el.value), view));
    return h("div", { class: "card", "data-action": a.id },
      h("h3", {}, a.title),
      h("p", {}, a.help),
      inputs.map(([p, el]) => h("label", { class: "field" }, p.label, el)),
      h("div", { class: "row" }, btn));
  });
  page.replaceChildren(h("h1", {}, group.title), h("div", { class: "cards" }, cards), view.el);
  if (selects.length) {
    onShow[group.id] = () => refreshLists(selects);
    // A job can add or remove what the lists show: a mount, a profile, a snapshot.
    view.onDone = onShow[group.id];
  }
}

// --- versions: the running system and the metadata partition's records ---

const PART_LABELS = {
  rootfs: "Root FS",
  "u-boot": "U-Boot",
  "boot-menu": "Boot Menu",
  recovery: "Recovery",
  "mcu-firmware": "MCU Firmware",
};
const PART_ORDER = Object.keys(PART_LABELS);
const partLabel = (k) => PART_LABELS[k] || k;

// A build record: `#82 2026-12-04 03:20` off the build server, or an update's version.
function buildText(r) {
  if (r.version) return r.version;
  const b = r.build || {};
  const when = (b.timestamp || "").replace("T", " ").slice(0, 16);
  return [b.number != null ? "#" + b.number : "", when].filter(Boolean).join(" ");
}

function kvTable(rows) {
  return h("table", { class: "kv" }, rows.map(([k, v]) => h("tr", {}, h("th", {}, k), h("td", {}, v))));
}

function sourcesTable(stamps) {
  return h("table", { class: "sources" },
    h("thead", {}, h("tr", {}, h("th", {}, "Codebase"), h("th", {}, "Branch"), h("th", {}, "Revision"))),
    h("tbody", {}, stamps.map((s) => h("tr", {},
      h("td", {}, s.codebase), h("td", {}, s.branch),
      h("td", { class: "mono", title: s.revision }, (s.revision || "").slice(0, 12))))));
}

// One installed or updated part: its summary, and its sources when it has them.
function recordRow(label, r) {
  const summary = h("span", {}, buildText(r));
  if (r.build?.url) summary.replaceChildren(h("a", { href: r.build.url, target: "_blank", rel: "noopener" }, buildText(r)));
  if (r.channel) summary.append(h("span", { class: "muted" }, "  " + r.channel));
  if (!r.sourcestamps?.length) return [label, summary];
  return [label, h("details", {}, h("summary", {}, summary), sourcesTable(r.sourcestamps))];
}

function byPart(obj) {
  return Object.entries(obj || {}).sort(([a], [b]) => PART_ORDER.indexOf(a) - PART_ORDER.indexOf(b));
}

async function loadVersions(box) {
  box.replaceChildren(h("p", { class: "hint" }, "Reading versions..."));
  const [o, meta] = await Promise.all([
    api("overview"),
    api("data/metadata").catch((e) => ({ error: e.message })),
  ]);
  const osr = o.os_release || {};
  const running = [
    ["System", osr.PRETTY_NAME],
    ["Version", osr.BUILD_GIT || osr.VERSION],
    ["Built", osr.BUILD_DATE],
    ["Kernel", o.kernel],
    ...Object.entries(osr)
      .filter(([k]) => k.endsWith("_GIT") && k !== "BUILD_GIT")
      .map(([k, v]) => [k.slice(0, -4).replaceAll("_", " ").toLowerCase().replace(/\b\w/g, (c) => c.toUpperCase()), h("span", { class: "mono" }, v)]),
  ].filter(([, v]) => v);
  const sections = [h("h3", {}, "Running"), kvTable(running)];
  if (meta.error) {
    sections.push(h("h3", {}, "Installed"), h("p", { class: "hint" }, "No metadata partition: " + meta.error));
  } else {
    const inst = meta.install || {};
    const rows = [];
    if (inst.bundle) {
      rows.push(["Install Type", "Bundle"], recordRow("Bundle", { ...inst.bundle, channel: inst.bundle.channel }));
    } else if (inst.components) {
      rows.push(["Install Type", "Custom"]);
      for (const [k, r] of byPart(inst.components)) rows.push(recordRow(partLabel(k), r));
    }
    sections.push(h("h3", {}, "Installed"), rows.length ? kvTable(rows) : h("p", { class: "hint" }, "No install record."));
    const updates = byPart(meta.updates);
    if (updates.length) {
      sections.push(h("h3", {}, "Updated Since"), kvTable(updates.map(([k, r]) => recordRow(partLabel(k), r))));
    }
  }
  box.replaceChildren(...sections);
  return meta;
}

function renderVersions() {
  const page = $('.page[data-page="system"]');
  const box = h("div", { class: "versions" });
  page.insertBefore(h("div", {}, h("h2", { class: "first" }, "Versions"), box), page.querySelector(".cards"));
  page.insertBefore(h("h2", {}, "Actions"), page.querySelector(".cards"));
  onShow.system = () => loadVersions(box).catch((e) => box.replaceChildren(h("p", { class: "error" }, e.message)));
}

// --- update: the parts outside the profiles ---

function renderUpdate() {
  const page = groupPage("update");
  const view = views.update;
  const update = catalogue.actions.find((a) => a.id === "firmware-update");
  const channels = catalogue.data.firmware.params[0].options;
  const channel = h("select", { class: "narrow" }, channels.map(([v, l]) => h("option", { value: v }, l)));
  const check = h("button", { class: "primary" }, "Check for Updates");
  const rows = h("tbody");
  const note = h("p", { class: "hint" });
  const runInstaller = catalogue.actions.find((a) => a.id === "installer-run");
  const manual = manualUpdate(view);
  const instRow = h("tbody");
  let meta = {};
  let status = {};
  // The channel's installer, or the reason there is none; undefined until checked.
  let installer;

  const installed = (key) => {
    const u = meta.updates?.[key];
    const c = meta.install?.components?.[key];
    if (u) return buildText(u) + (u.channel ? " (" + u.channel + ")" : "");
    if (c) return buildText(c);
    return meta.install?.bundle ? "Bundle" : "Unknown";
  };
  const STATUS = {
    current: () => h("span", { class: "state ok" }, "Up to Date"),
    offer: () => h("span", { class: "state running" }, "Update Available"),
    absent: () => h("span", { class: "state" }, "Not on This Device"),
    unknown: (s) => h("span", { class: "state failed", title: s.error }, s.error || "Unknown"),
  };
  const draw = () => {
    rows.replaceChildren(...["u-boot", "boot-menu", "recovery", "mcu-firmware"].map((key) => {
      const s = status[key];
      const canWrite = key !== "u-boot";
      const btn = h("button", { class: "danger", disabled: !s || s.state === "absent" || s.state === "unknown" }, "Update");
      btn.addEventListener("click", () => runAction(update, [key, channel.value], view));
      const there = [installed(key), s?.device ? h("div", { class: "muted mono" }, "Running " + s.device) : null];
      return h("tr", {},
        h("th", {}, partLabel(key)),
        h("td", {}, there),
        h("td", { class: "mono" }, s?.offer?.version || (canWrite ? "" : "Not offered")),
        h("td", {}, s ? STATUS[s.state](s) : canWrite ? h("span", { class: "state" }, "Not Checked") : ""),
        h("td", { class: "act" }, canWrite ? btn : ""));
    }));
  };
  const drawInstaller = () => {
    const btn = h("button", { class: "danger", disabled: installer?.error ? true : null }, runInstaller.title);
    btn.addEventListener("click", () => runAction(runInstaller, [channel.value], view));
    instRow.replaceChildren(h("tr", {},
      h("th", {}, "Installer"),
      h("td", { class: "mono" }, installer && !installer.error ?
        [installer.version, h("div", { class: "muted" }, installer.revision.slice(0, 7))] : ""),
      h("td", {}, installer === undefined ? h("span", { class: "state" }, "Not Checked") :
        installer.error ? h("span", { class: "state failed" }, installer.error) : h("span", { class: "state ok" }, "Available")),
      h("td", { class: "act" }, btn)));
  };
  const loadMeta = () => api("data/metadata").then((m) => { meta = m; draw(); }).catch(() => draw());

  const runCheck = async () => {
    check.disabled = true;
    note.textContent = "Checking the " + channel.value + " channel. This reads each part back and takes a few seconds.";
    const inst = api(dataPath("installer", { channel: channel.value }))
      .then((r) => { installer = r; }, (e) => { installer = { error: e.message }; })
      .finally(drawInstaller);
    try {
      const list = await api(dataPath("firmware", { channel: channel.value }));
      status = Object.fromEntries(list.map((s) => [s.key, s]));
      note.textContent = "";
    } catch (e) {
      if (!(e instanceof LoggedOut)) note.textContent = e.message;
    } finally {
      await inst;
      check.disabled = false;
      draw();
    }
  };
  check.addEventListener("click", runCheck);
  channel.addEventListener("change", () => { status = {}; installer = undefined; draw(); drawInstaller(); });

  page.replaceChildren(
    h("div", { class: "page-head" }, h("h1", {}, "Update"), h("div", { class: "spacer" }),
      h("label", { class: "inline" }, "Channel", channel), check),
    h("h2", { class: "first" }, "Update Flipper OS"),
    h("p", { class: "hint" },
      "What boots the device, outside the profiles. Boot Menu and Recovery are written to internal storage; " +
      "the MCU takes new firmware at the next restart."),
    h("table", { class: "parts" },
      h("thead", {}, h("tr", {}, h("th", {}, "Part"), h("th", {}, "On the Device"), h("th", {}, "Available"),
        h("th", {}, "Status"), h("th", {}))),
      rows),
    note,
    h("h2", {}, "Reinstall Flipper OS"),
    h("p", { class: "hint" }, "Restart into the Flipper OS installer, downloaded from the update server."),
    h("table", { class: "parts" },
      h("thead", {}, h("tr", {}, h("th", {}, "Image"), h("th", {}, "Available"), h("th", {}, "Status"), h("th", {}))),
      instRow),
    manual.el,
    view.el);
  draw();
  drawInstaller();
  onShow.update = () => { loadMeta(); manual.load(); };
  // A finished job changed the device, so a shown check is stale.
  view.onDone = () => { loadMeta(); if (Object.keys(status).length) runCheck(); };
}

// The part a file's published name says it is, as firmware.sh's named_part reads it.
function namedPart(name) {
  const n = name.toLowerCase();
  if (/^(bootmenu|boot-menu)/.test(n)) return "boot-menu";
  if (n.startsWith("recovery")) return "recovery";
  if (n.startsWith("installer")) return "installer";
  if (n.endsWith(".uf2")) return "mcu-firmware";
  return "";
}

// A file dropped or chosen, sent to the device, then written by manual-update.
function manualUpdate(view) {
  const action = catalogue.actions.find((a) => a.id === "manual-update");
  const parts = action.params[0].options;
  const picker = h("input", { type: "file", accept: ".itb,.uf2,.bin,.img", hidden: true });
  const choose = h("button", { class: "ghost" }, "Choose File");
  const zone = h("div", { class: "drop" },
    h("div", {}, "Drop a Boot Menu, Recovery, MCU or installer file here"),
    h("div", { class: "muted" }, "bootmenu-falcon.itb, recovery-falcon.itb, flipperone-mcu-firmware.uf2, installer-falcon.itb"),
    choose, picker);
  const bar = h("progress", { max: 1, value: 0, hidden: true });
  const msg = h("p", { class: "hint" });
  const part = h("select", { class: "narrow" });
  const write = h("button", { class: "danger" }, action.title);
  const fileRow = h("tbody");
  const table = h("table", { class: "parts", hidden: true }, fileRow);
  let file = null;

  const draw = () => {
    table.hidden = !file;
    if (!file) return;
    const named = namedPart(file.name);
    part.replaceChildren(
      ...(named ? [] : [h("option", { value: "" }, "Choose a Part")]),
      ...parts.map(([v, l]) => h("option", { value: v, disabled: named && v !== named ? true : null }, l)));
    part.value = named;
    write.disabled = !part.value;
    fileRow.replaceChildren(h("tr", {},
      h("td", {}, file.name, h("div", { class: "muted mono", title: file.sha256 }, "sha256 " + file.sha256.slice(0, 16))),
      h("td", { class: "mono" }, fmtBytes(file.bytes)),
      h("td", {}, part),
      h("td", { class: "act" }, write)));
  };
  part.addEventListener("change", () => { write.disabled = !part.value; });
  write.addEventListener("click", () => runAction(action, [part.value, file.id], view));

  const send = (f) => {
    msg.textContent = "Sending " + f.name;
    bar.hidden = false;
    bar.value = 0;
    choose.disabled = true;
    const xhr = new XMLHttpRequest();
    xhr.open("POST", "/api/upload?name=" + encodeURIComponent(f.name));
    xhr.setRequestHeader("X-Recovery", "1");
    xhr.upload.onprogress = (e) => { if (e.lengthComputable) bar.value = e.loaded / e.total; };
    xhr.onloadend = () => {
      bar.hidden = true;
      choose.disabled = false;
      if (xhr.status === 401) return showLogin();
      let r = {};
      try { r = JSON.parse(xhr.responseText); } catch { /* not JSON */ }
      if (xhr.status === 200) {
        file = r;
        msg.textContent = "";
      } else {
        msg.textContent = r.error || "The file did not reach the device.";
      }
      draw();
    };
    xhr.send(f);
  };
  choose.addEventListener("click", () => picker.click());
  picker.addEventListener("change", () => { if (picker.files[0]) send(picker.files[0]); picker.value = ""; });
  zone.addEventListener("dragover", (e) => { e.preventDefault(); zone.classList.add("over"); });
  zone.addEventListener("dragleave", () => zone.classList.remove("over"));
  zone.addEventListener("drop", (e) => {
    e.preventDefault();
    zone.classList.remove("over");
    const f = e.dataTransfer.files[0];
    if (f) send(f);
  });

  return {
    el: h("div", {},
      h("h2", {}, "Manual Update"),
      h("p", { class: "hint" },
        "Write a part from a file instead of the update server. The file is checked against the part it is named for, " +
        "then written and read back."),
      zone, bar, msg, table),
    load: () => api("upload").then((r) => { if (r && !file) { file = r; draw(); } }).catch(() => {}),
  };
}

// --- bootloader: the entries in /boot ---

function renderBootloader() {
  const page = groupPage("bootloader");
  const view = views.bootloader;
  const act = Object.fromEntries(catalogue.actions.filter((a) => a.group === "bootloader").map((a) => [a.id, a]));
  const check = h("button", { class: "primary" }, "Check");
  const rebuildAll = h("button", { class: "danger" }, "Rebuild All");
  const clean = h("button", { class: "danger" }, "Remove Broken");
  const summary = h("p", { class: "hint" });
  const rows = h("tbody");
  const profRows = h("tbody");
  const editTitle = h("h3");
  const editText = h("textarea", { class: "mono", rows: 14, spellcheck: "false" });
  const editNote = h("p", { class: "hint" });
  const save = h("button", { class: "danger" }, "Save");
  const revert = h("button", { class: "ghost" }, "Revert");
  const close = h("button", { class: "ghost" }, "Close");
  const editor = h("div", { class: "card editor", hidden: true },
    editTitle, editText, editNote, h("div", { class: "row" }, save, revert, close));
  let editing = null;
  let original = "";

  const status = (e) => {
    if (e.problems.length) {
      return [h("span", { class: "state failed" }, "Broken"),
        h("ul", { class: "issues" }, e.problems.map((p) => h("li", {}, p)), e.notes.map((p) => h("li", { class: "muted" }, p)))];
    }
    if (e.notes.length) {
      return [h("span", { class: "state running" }, "Note"),
        h("ul", { class: "issues" }, e.notes.map((p) => h("li", { class: "muted" }, p)))];
    }
    return h("span", { class: "state ok" }, "OK");
  };
  const button = (label, cls, onclick) => {
    const b = h("button", { class: cls }, label);
    b.addEventListener("click", onclick);
    return b;
  };

  const open = async (file) => {
    try {
      const e = await api(dataPath("boot-entry", { entry: file }));
      editing = file;
      original = e.text;
      editTitle.textContent = file;
      editText.value = e.text;
      editNote.textContent = "Comments, blank lines and \"key value\" lines. The file keeps its name, boot counter included.";
      editor.hidden = false;
      editor.scrollIntoView({ behavior: "smooth", block: "nearest" });
    } catch (e) {
      if (!(e instanceof LoggedOut)) alert(e.message);
    }
  };
  save.addEventListener("click", () => runAction(act["entry-save"], [editing, editText.value], view));
  revert.addEventListener("click", () => { editText.value = original; });
  close.addEventListener("click", () => { editor.hidden = true; editing = null; });

  const draw = (r) => {
    const broken = r.entries.filter((e) => e.problems.length).length;
    const first = r.entries[0];
    summary.textContent = !r.present ? "There is no /boot/loader/entries on this filesystem." :
      `${r.entries.length} entries, ${broken ? broken + " broken" : "none broken"}.` +
      (first ? ` Boots first: ${first.title || first.file}.` : "");
    rows.replaceChildren(...r.entries.map((e) => h("tr", {},
      h("td", { class: "mono" }, String(e.order)),
      h("td", {}, e.title || "(no title)", h("div", { class: "muted mono" }, e.file)),
      h("td", { class: "mono" }, e.subvol || ""),
      h("td", { class: "mono" }, e.version || ""),
      h("td", { class: "mono" }, e.tries === "" ? "-" : e.tries === "0" ? "Bad" : e.tries),
      h("td", {}, status(e)),
      h("td", { class: "act" },
        button("Edit", "ghost", () => open(e.file)),
        button("Boot This Kernel", "ghost", () => runAction(act["entry-kernel"], [e.file], view)),
        button("Delete", "danger", () => runAction(act["entry-delete"], [e.file], view))))));
    if (!r.entries.length) rows.append(h("tr", {}, h("td", { colspan: 7, class: "muted" }, "No entries.")));
    if (editing && !r.entries.some((e) => e.file === editing)) close.click();
  };
  const drawProfiles = (r, profiles) => {
    profRows.replaceChildren(...profiles.map(({ value }) => {
      const n = r.entries.filter((e) => e.subvol === value).length;
      return h("tr", {},
        h("th", { class: "mono" }, value),
        h("td", {}, n ? `${n} ${n === 1 ? "entry" : "entries"}` : h("span", { class: "state failed" }, "No Entry")),
        h("td", { class: "act" }, button("Rebuild", "danger", () => runAction(act["entry-rebuild"], [value], view))));
    }));
  };

  const load = async () => {
    check.disabled = true;
    summary.textContent = "Checking every entry against the filesystem.";
    try {
      const [r, profiles] = await Promise.all([api("data/boot-entries"), api("choices/profile").catch(() => [])]);
      draw(r);
      drawProfiles(r, profiles);
    } catch (e) {
      if (!(e instanceof LoggedOut)) summary.textContent = e.message;
    } finally {
      check.disabled = false;
    }
  };
  check.addEventListener("click", load);
  rebuildAll.addEventListener("click", () => runAction(act["entries-rebuild"], [], view));
  clean.addEventListener("click", () => runAction(act["entries-clean"], [], view));

  page.replaceChildren(
    h("div", { class: "page-head" }, h("h1", {}, "Bootloader"), h("div", { class: "spacer" }), check, rebuildAll, clean),
    h("p", { class: "hint" },
      "The boot entries in /boot, in the order the boot menu tries them. U-Boot reads them from the top of the " +
      "filesystem, so each kernel, initrd and device tree path is checked there."),
    summary,
    h("table", { class: "parts entries" },
      h("thead", {}, h("tr", {}, h("th", {}, "#"), h("th", {}, "Entry"), h("th", {}, "Profile"), h("th", {}, "Kernel"),
        h("th", {}, "Tries"), h("th", {}, "Status"), h("th", {}))),
      rows),
    editor,
    h("h2", {}, "Profiles"),
    h("p", { class: "hint" }, "Rebuild writes a profile's entry again from the kernel inside it, the way an update does."),
    h("table", { class: "parts" }, profRows),
    view.el);
  onShow.bootloader = load;
  view.onDone = load;
}

function groupPage(id) {
  let page = $(`.page[data-page="${id}"]`);
  if (!page) {
    page = h("section", { class: "page", "data-page": id });
    $("#main").insertBefore(page, $('.page[data-page="console"]'));
  }
  return page;
}

// --- overview ---

function tile(label, value, sub, accent) {
  return h("div", { class: "tile" + (accent ? " accent" : "") },
    h("div", { class: "label" }, label),
    h("div", { class: "value" }, value ?? "Unknown"),
    sub ? h("div", { class: "sub" }, sub) : null);
}

async function loadAbout() {
  const o = await api("overview");
  const osr = o.os_release || {};
  $("#about-info").replaceChildren(kvTable([
    ["Version", osr.BUILD_GIT || osr.VERSION],
    ["Built", osr.BUILD_DATE],
    ["System", osr.PRETTY_NAME],
    ["Kernel", o.kernel],
    ["Device", o.model],
    ["Serial", o.serial],
  ].filter(([, v]) => v)));
}

async function loadOverview() {
  const o = await api("overview");
  $("#device").textContent = [o.model, o.serial && "Serial " + o.serial].filter(Boolean).join("  |  ");
  const bat = o.battery;
  const mem = o.memory;
  $("#tiles").replaceChildren(
    tile("Running", o.recovery ? "Recovery" : o.profile, o.system, true),
    tile("Device", o.model, o.serial && "Serial " + o.serial),
    tile("Version", o.version, o.build_date && "Built " + o.build_date),
    tile("Kernel", o.kernel),
    tile("Battery", bat ? (bat.capacity ?? "?") + "%" : "No battery", bat?.status),
    tile("Memory", fmtBytes(mem.available) + " free", "of " + fmtBytes(mem.total)),
    tile("Uptime", fmtUptime(o.uptime)),
    tile("Addresses", o.addresses.length ? o.addresses.map((a) => a.addr.split("/")[0]).join(", ") : "None",
      o.addresses.map((a) => a.ifname).join(", ")),
    tile("System Storage", o.os_device || "Not found"));
}

function renderQuick() {
  const by = Object.fromEntries(catalogue.actions.map((a) => [a.id, a]));
  const go = (label, hash) => h("button", { class: "ghost", onclick: () => (location.hash = hash) }, label);
  const act = (id) => {
    const a = by[id];
    if (!a) return null;
    const view = views[a.group];
    return h("button", {
      class: a.confirm ? "danger" : "ghost",
      onclick: () => {
        runAction(a, [], view);
        if (!a.download && !a.confirm) location.hash = "#" + a.group;
      },
    }, a.title);
  };
  $("#quick").replaceChildren(
    go("Boot a Profile", "#profiles"),
    act("support-bundle"),
    go("Open Console", "#console"),
    act("reboot"),
    act("poweroff"));
}

// --- activity ---

const activityView = new OutputView();
$('.page[data-page="activity"] .output-slot').replaceWith(activityView.el);
let pollTimer = null;

async function pollJobs() {
  clearTimeout(pollTimer);
  try {
    const jobs = await api("jobs");
    const running = jobs.filter((j) => j.state === "running").length;
    $("#running").hidden = !running;
    $("#running").textContent = running;
    $("#jobs").replaceChildren(...jobs.map((j) =>
      h("tr", { onclick: () => activityView.show(j) },
        h("td", {}, new Date(j.started * 1000).toLocaleTimeString()),
        h("td", {}, j.title),
        h("td", { class: "args" }, j.args.join(" ")),
        h("td", {}, stateTag(j.state)))));
    pollTimer = setTimeout(pollJobs, running ? 2000 : 10000);
  } catch (err) {
    if (!(err instanceof LoggedOut)) pollTimer = setTimeout(pollJobs, 10000);
  }
}

// --- console ---

const con = {
  term: null,
  fit: null,
  id: sessionStorage.getItem("console") || null,
  ctrl: null,
  queue: Promise.resolve(),
};

function setConsoleState(text) {
  $("#console-state").textContent = text;
}

function consoleInit() {
  if (con.term) return;
  con.term = new Terminal({
    fontFamily: 'ui-monospace, "DejaVu Sans Mono", Menlo, Consolas, monospace',
    fontSize: 14,
    cursorBlink: true,
    scrollback: 5000,
    theme: {
      background: "#000000",
      foreground: "#E8EAED",
      cursor: "#FF8200",
      cursorAccent: "#000000",
      selectionBackground: "rgba(255, 130, 0, 0.35)",
    },
  });
  con.fit = new FitAddon.FitAddon();
  con.term.loadAddon(con.fit);
  con.term.open($("#term"));
  con.term.onData((d) => {
    const id = con.id;
    if (!id) return;
    con.queue = con.queue.then(() => api(`console/${id}/input`, { method: "POST", body: d })).catch(() => {});
  });
  con.term.onResize(({ rows, cols }) => {
    if (con.id) api(`console/${con.id}/resize`, { method: "POST", form: { rows, cols } }).catch(() => {});
  });
  new ResizeObserver(() => {
    if (current === "console") con.fit.fit();
  }).observe($("#term"));
}

async function consoleAttach() {
  if (con.ctrl) return;
  const ctrl = (con.ctrl = new AbortController());
  try {
    if (!con.id) {
      con.term.reset();
      const r = await api("console", { method: "POST", form: { rows: con.term.rows, cols: con.term.cols } });
      con.id = r.id;
      sessionStorage.setItem("console", r.id);
    } else {
      con.term.reset();
    }
    setConsoleState("Connected");
    let pos = 0;
    for (;;) {
      try {
        await follow(`/api/console/${con.id}/output?from=${pos}`, (chunk, r) => {
          if (!pos) pos = Number(r.headers.get("X-Start")) || 0;
          pos += chunk.length;
          con.term.write(chunk);
        }, ctrl.signal);
      } catch (err) {
        if (ctrl.signal.aborted || err instanceof LoggedOut) throw err;
        setConsoleState("Reconnecting");
        await new Promise((r) => setTimeout(r, 1000));
      }
      const st = await api(`console/${con.id}`).catch(() => ({ alive: true }));
      if (!st.alive) break;
      setConsoleState("Connected");
    }
    setConsoleState("Closed");
    con.id = null;
    sessionStorage.removeItem("console");
  } catch (err) {
    if (!ctrl.signal.aborted) setConsoleState(err.message);
    if (/no such console/.test(err.message)) {
      con.id = null;
      sessionStorage.removeItem("console");
    }
  } finally {
    if (con.ctrl === ctrl) con.ctrl = null;
  }
}

$("#console-new").addEventListener("click", async () => {
  con.ctrl?.abort();
  con.ctrl = null;
  if (con.id) api(`console/${con.id}/close`, { method: "POST" }).catch(() => {});
  con.id = null;
  sessionStorage.removeItem("console");
  await consoleAttach();
});

$("#console-close").addEventListener("click", () => {
  if (con.id) api(`console/${con.id}/close`, { method: "POST" }).catch(() => {});
});

// --- search: every page and tool, by name or what it does ---

function initSearch() {
  const input = $("#search");
  const box = $("#search-results");
  const titles = Object.fromEntries(catalogue.groups.map((g) => [g.id, g.title]));
  const items = [
    ...[...document.querySelectorAll('#nav a[href^="#"]')].map((a) => ({
      title: a.firstChild.textContent.trim(), where: "Page", page: a.hash.slice(1),
    })),
    ...catalogue.actions.map((a) => ({
      title: a.title, help: a.help || "", where: titles[a.group], page: a.group, action: a.id,
    })),
  ];
  for (const it of items) it.text = [it.title, it.help, it.where].join(" ").toLowerCase();
  let found = [];
  let at = 0;

  // Every word has to appear; a match in the title ranks first, at its start before inside.
  const rank = (it, words) => {
    const t = it.title.toLowerCase();
    if (!words.every((w) => it.text.includes(w))) return -1;
    return words.reduce((s, w) => s + (t.startsWith(w) ? 3 : t.includes(w) ? 2 : 0), 0);
  };
  const draw = () => {
    box.replaceChildren(...found.map((it, i) => {
      const row = h("div", { class: "result" + (i === at ? " active" : "") },
        h("div", {}, it.title, h("span", { class: "where" }, it.where)),
        it.help ? h("div", { class: "muted" }, it.help) : null);
      row.addEventListener("mousedown", (e) => { e.preventDefault(); go(it); });
      return row;
    }));
    if (!found.length) box.append(h("div", { class: "result muted" }, "Nothing found"));
    box.hidden = !input.value.trim();
  };
  const update = () => {
    const words = input.value.toLowerCase().split(/\s+/).filter(Boolean);
    found = items.map((it) => [rank(it, words), it]).filter(([r]) => r >= 0)
      .sort((a, b) => b[0] - a[0]).slice(0, 8).map(([, it]) => it);
    at = 0;
    draw();
  };
  const go = (it) => {
    input.value = "";
    box.hidden = true;
    input.blur();
    const card = it.action && $(`.page[data-page="${it.page}"] [data-action="${it.action}"]`);
    const show = () => {
      if (!card) return;
      card.scrollIntoView({ behavior: "smooth", block: "center" });
      card.classList.remove("flash");
      void card.offsetWidth;
      card.classList.add("flash");
      card.querySelector("select, input, button")?.focus({ preventScroll: true });
    };
    // The page is hidden until route() runs on the hash change.
    if (location.hash === "#" + it.page) return show();
    window.addEventListener("hashchange", () => requestAnimationFrame(show), { once: true });
    location.hash = "#" + it.page;
  };

  input.addEventListener("input", update);
  input.addEventListener("focus", () => input.value.trim() && update());
  input.addEventListener("blur", () => { box.hidden = true; });
  input.addEventListener("keydown", (e) => {
    if (e.key === "ArrowDown" || e.key === "ArrowUp") {
      e.preventDefault();
      if (found.length) at = (at + (e.key === "ArrowDown" ? 1 : found.length - 1)) % found.length;
      draw();
    } else if (e.key === "Enter" && found[at]) {
      go(found[at]);
    } else if (e.key === "Escape") {
      input.value = "";
      input.blur();
    }
  });
  // "/" searches from anywhere but a text field or the console.
  document.addEventListener("keydown", (e) => {
    const t = e.target;
    if (e.key !== "/" || e.ctrlKey || e.metaKey || e.altKey) return;
    if (t.closest("input, textarea, select, .term, [contenteditable]")) return;
    e.preventDefault();
    input.focus();
  });
}

// --- pages ---

let current = null;

function route() {
  const id = location.hash.slice(1) || "overview";
  const page = $(`.page[data-page="${id}"]`) || $('.page[data-page="overview"]');
  current = page.dataset.page;
  document.querySelectorAll(".page").forEach((p) => p.classList.toggle("active", p === page));
  document.querySelectorAll("#nav a").forEach((a) => a.classList.toggle("active", a.hash === "#" + current));
  if (current === "overview") loadOverview().catch(() => {});
  if (current === "about") loadAbout().catch(() => {});
  onShow[current]?.();
  if (current === "console") {
    consoleInit();
    requestAnimationFrame(() => {
      con.fit.fit();
      con.term.focus();
    });
    consoleAttach();
  }
  if (current === "screen" && !$("#screen").src) {
    const host = location.hostname.includes(":") ? `[${location.hostname}]` : location.hostname;
    const url = `${location.protocol}//${host}:8899/`;
    $("#screen").src = url;
    $("#screen-open").href = url;
  }
  if (current === "activity") pollJobs();
}

window.addEventListener("hashchange", route);

async function start() {
  $("#login").hidden = true;
  $("#app").hidden = false;
  if (!catalogue) {
    catalogue = await api("actions");
    for (const g of catalogue.groups) renderGroup(g, groupPage(g.id));
    renderVersions();
    renderUpdate();
    renderBootloader();
    renderQuick();
    initSearch();
  }
  // Fills the header too, whichever page opens first.
  loadOverview().catch(() => {});
  route();
  pollJobs();
}

api("session").then(start).catch(() => {});
