"use strict";

const { core: { invoke }, event: { listen } } = window.__TAURI__;
const byId = (id) => document.getElementById(id);
const rows = new Map();
const form = byId("settings-form").elements;
const theme = matchMedia("(prefers-color-scheme: dark)");

let settings;
let snapshot;
let revision = 0;
let samplingError;
let processes = false;
let pending;
let quitInFlight = false;
let previousHeight = 0;

function formatBytes(bytes) {
  const gib = bytes / 1073741824;
  if (gib >= 1) return gib.toFixed(gib >= 10 ? 1 : 2) + " GB";
  if (bytes >= 1048576) return Math.round(bytes / 1048576) + " MB";
  return Math.round(bytes / 1024) + " KB";
}

function status(id, message = "", error = false) {
  const element = byId(id);
  element.textContent = message;
  element.hidden = !message;
  element.dataset.error = String(error);
}

function sparkline(id, points, colorName) {
  const canvas = byId(id);
  const width = canvas.clientWidth;
  const height = canvas.clientHeight;
  if (!width || !height) return;
  const scale = window.devicePixelRatio || 1;
  canvas.width = Math.round(width * scale);
  canvas.height = Math.round(height * scale);
  const context = canvas.getContext("2d");
  context.scale(scale, scale);
  if (points.length < 2) return;

  const color = getComputedStyle(canvas).getPropertyValue(colorName).trim();
  const locations = points.map(({ seconds_ago, percent }) => [
    1 + (width - 2) * (1 - Math.min(180, seconds_ago) / 180),
    2 + (height - 4) * (1 - Math.min(100, Math.max(0, percent)) / 100),
  ]);
  const line = new Path2D();
  line.moveTo(...locations[0]);
  for (const point of locations.slice(1)) line.lineTo(...point);
  const area = new Path2D(line);
  area.lineTo(locations.at(-1)[0], height);
  area.lineTo(locations[0][0], height);
  area.closePath();

  const gradient = context.createLinearGradient(0, 0, 0, height);
  gradient.addColorStop(0, color + "55");
  gradient.addColorStop(1, color + "08");
  context.fillStyle = gradient;
  context.fill(area);
  context.lineWidth = 1.5;
  context.lineCap = "round";
  context.lineJoin = "round";
  context.strokeStyle = color;
  context.stroke(line);
}

function renderMemory() {
  const pressure = byId("pressure");
  const bar = byId("memory-bar");
  const legend = byId("memory-legend");
  bar.replaceChildren();
  legend.replaceChildren();
  pressure.hidden = !snapshot;
  byId("commit").hidden = !snapshot?.memory.commit;
  if (!snapshot) {
    byId("memory-percent").textContent = "—";
    byId("memory-total").textContent = samplingError ? "Memory reading unavailable" : "Reading memory…";
    bar.hidden = true;
    legend.hidden = true;
    sparkline("memory-history", [], "--normal");
    return;
  }

  const { memory, severity, used_percent } = snapshot;
  const { total_bytes, available_bytes, free_bytes, compressed_bytes, commit } = memory;
  const used = total_bytes - available_bytes;
  const compressed = Math.min(used, compressed_bytes ?? 0);
  pressure.textContent = severity;
  pressure.dataset.severity = severity;
  pressure.setAttribute("aria-label", "Memory pressure " + severity);
  byId("memory-percent").textContent = Math.round(used_percent) + "%";
  byId("memory-total").textContent = formatBytes(used) + " of " + formatBytes(total_bytes);
  bar.hidden = false;
  legend.hidden = false;

  const segments = [["In use", used - compressed, "in-use"]];
  if (compressed_bytes !== null) segments.push(["Compressed", compressed, "compressed"]);
  if (free_bytes === null) {
    segments.push(["Available", available_bytes, "cached"]);
  } else {
    segments.push(["Standby / cached", available_bytes - free_bytes, "cached"], ["Free", free_bytes, "free"]);
  }

  for (const [label, bytes, color] of segments) {
    const segment = document.createElement("span");
    segment.className = color;
    segment.style.width = 100 * bytes / total_bytes + "%";
    bar.append(segment);

    const item = document.createElement("li");
    const swatch = document.createElement("i");
    swatch.className = "legend-swatch " + color;
    swatch.setAttribute("aria-hidden", "true");
    const value = document.createElement("span");
    value.className = "legend-value";
    value.textContent = formatBytes(bytes);
    item.append(swatch, label, value);
    legend.append(item);
  }
  bar.setAttribute("aria-label", segments.map(([label, bytes]) => label + " " + formatBytes(bytes)).join(", "));
  if (commit) {
    byId("commit-total").textContent = formatBytes(commit.used_bytes) + " of " + formatBytes(commit.limit_bytes);
  }
  sparkline("memory-history", snapshot.memory_history, "--" + severity.toLowerCase());
}

function renderCpu() {
  byId("cpu-card").hidden = !settings?.show_cpu;
  if (!settings?.show_cpu) return;

  const total = snapshot?.cpu.total;
  byId("cpu-percent").textContent = total == null ? "—" : Math.round(total) + "%";
  const cores = snapshot?.cpu.cores ?? [];
  const bars = byId("cpu-cores");
  bars.hidden = !cores.length;
  bars.replaceChildren(...cores.map((load, index) => {
    const bar = document.createElement("span");
    bar.className = "core";
    bar.title = "Core " + (index + 1) + " · " + Math.round(load) + "%";
    const value = document.createElement("i");
    value.style.height = Math.max(0, Math.min(load, 100)) + "%";
    bar.append(value);
    return bar;
  }));
  sparkline("cpu-history", snapshot?.cpu_history ?? [], "--blue");
}

function targetKey(target) {
  return target.kind + ":" + target.id + ":" + (target.started_at ?? "");
}

function createRow() {
  const item = document.createElement("li");
  item.className = "process-row";
  const name = document.createElement("span");
  name.className = "process-name";
  const caption = document.createElement("small");
  const memory = document.createElement("span");
  memory.className = "process-memory";
  const actions = document.createElement("span");
  actions.className = "process-actions";
  const cancel = document.createElement("button");
  cancel.type = "button";
  cancel.textContent = "Cancel";
  cancel.addEventListener("click", () => {
    pending = undefined;
    renderRows();
  });
  const actionTip = document.createElement("span");
  const quit = document.createElement("button");
  quit.type = "button";
  quit.textContent = "Quit";
  const force = document.createElement("button");
  force.type = "button";
  force.textContent = "Force quit";
  force.title = "Force quit can lose unsaved work";
  const confirm = document.createElement("button");
  confirm.type = "button";
  confirm.className = "confirmation";
  const row = { item, name, caption, memory, cancel, actionTip, quit, force, confirm };
  quit.addEventListener("click", () => requestQuit(row.data, false));
  force.addEventListener("click", () => requestQuit(row.data, true));
  confirm.addEventListener("click", () => {
    if (pending?.key === targetKey(row.data.target)) {
      requestQuit(row.data, pending.force, pending.confirmation);
    }
  });
  actionTip.append(force, quit);
  actions.append(actionTip, confirm, cancel);
  item.append(name, memory, actions);
  return row;
}

function renderRows() {
  const list = byId("process-list");
  byId("show-apps").setAttribute("aria-pressed", String(!processes));
  byId("show-processes").setAttribute("aria-pressed", String(processes));
  list.setAttribute("aria-label", (processes ? "Processes" : "Apps") + " using the most memory");

  const entries = (processes ? snapshot?.processes : snapshot?.groups) ?? [];
  const empty = byId("process-state");
  empty.hidden = entries.length > 0;
  if (!entries.length) {
    empty.textContent = snapshot?.process_error ?? (samplingError ? "Process readings unavailable" : "Reading processes…");
  }

  const keys = new Set(entries.map(({ target }) => targetKey(target)));
  for (const [key, row] of rows) {
    if (keys.has(key)) continue;
    row.item.remove();
    rows.delete(key);
  }
  if (pending && !keys.has(pending.key)) pending = undefined;

  const largest = Math.max(1, entries[0]?.memory_bytes ?? 1);
  const focused = document.activeElement;
  for (const [index, data] of entries.entries()) {
    const key = targetKey(data.target);
    const row = rows.get(key) ?? createRow();
    rows.set(key, row);
    row.data = data;
    const confirming = pending?.key === key && pending.membership === data.membership && data.can_quit;
    if (pending?.key === key && !confirming) pending = undefined;
    const actionLabel = confirming && pending.force ? "force quit" : "quit";

    row.item.classList.toggle("confirming", confirming);
    row.item.style.setProperty("--share-width", 100 * data.memory_bytes / largest + "%");
    row.name.textContent = data.name;
    row.name.title = data.name + (data.process_count > 1 ? " · " + data.process_count + " processes" : "");
    if (confirming) {
      row.caption.textContent = "Protected · confirm " + actionLabel;
      row.name.append(row.caption);
    }
    row.memory.hidden = confirming;
    row.memory.textContent = data.memory_label;
    row.cancel.hidden = !confirming;
    row.confirm.hidden = !confirming;
    row.confirm.textContent = "Confirm " + actionLabel;
    row.confirm.disabled = quitInFlight;
    row.confirm.setAttribute("aria-label", row.confirm.textContent + " " + data.name);
    row.actionTip.hidden = confirming;
    row.quit.hidden = !data.has_window;
    row.force.hidden = !data.force;
    row.quit.disabled = row.force.disabled = !data.can_quit || quitInFlight;
    row.quit.setAttribute("aria-label", "Quit " + data.name);
    row.force.setAttribute("aria-label", "Force quit " + data.name);
    row.actionTip.classList.toggle("disabled", !data.can_quit);
    row.actionTip.title = data.quit_disabled_reason
      ?? (data.protected ? "Protected · confirmation required" : "");
    if (list.children[index] !== row.item) list.insertBefore(row.item, list.children[index] ?? null);
  }
  if (focused !== document.activeElement && list.contains(focused)) focused.focus({ preventScroll: true });
}

async function requestQuit(data, force, confirmation = null) {
  if (quitInFlight || !data.can_quit) return;
  const key = targetKey(data.target);
  const { target, membership } = data;

  quitInFlight = true;
  pending = undefined;
  status("quit-status");
  renderRows();
  try {
    const reply = await invoke("quit_app", { target, force, confirmation, membership });
    if (reply.status === "confirm") {
      pending = { key, force, membership, confirmation: reply.confirmation };
    } else {
      if (reply.allow_force) data.force = true;
      status("quit-status", reply.message);
    }
  } catch (error) {
    status("quit-status", String(error), true);
  } finally {
    quitInFlight = false;
    renderRows();
    if (pending?.key === key) rows.get(key)?.cancel.focus({ preventScroll: true });
  }
}

function showProcesses(show) {
  processes = show;
  pending = undefined;
  status("quit-status");
  renderRows();
}

function renderSettings(value) {
  settings = value;
  form.open_at_login.checked = value.open_at_login;
  form.show_cpu.checked = value.show_cpu;
  form.color_by_pressure.checked = value.color_by_pressure;
  form.refresh_seconds.value = String(value.refresh_seconds);
  byId("settings-fields").disabled = false;
  renderCpu();
}

function showSettings(show, focus = true) {
  pending = undefined;
  byId("monitor-panel").hidden = show;
  byId("settings-panel").hidden = !show;
  if (!show) render();
  if (focus) byId(show ? "back" : "open-settings").focus();
}

function render() {
  renderMemory();
  renderCpu();
  renderRows();
}

function setSnapshot(value) {
  if (!value || value.revision <= revision) return;
  revision = value.revision;
  snapshot = value;
  samplingError = undefined;
  render();
}

async function start() {
  showSettings(window.wamShowSettings === true, false);
  await Promise.all([
    listen("snapshot", (event) => setSnapshot(event.payload)),
    listen("sampling-error", (event) => {
      samplingError = event.payload;
      snapshot = undefined;
      render();
    }),
    listen("show-settings", () => showSettings(true)),
    listen("show-monitor", () => showSettings(false)),
  ]);
  const [firstSettings, firstSnapshot] = await Promise.all([invoke("get_settings"), invoke("get_snapshot")]);
  renderSettings(firstSettings);
  setSnapshot(firstSnapshot);

  new ResizeObserver(() => {
    const height = Math.ceil(byId("popover").getBoundingClientRect().height);
    if (height !== previousHeight) {
      previousHeight = height;
      void invoke("resize_popover", { height }).catch(console.error);
    }
  }).observe(byId("popover"));
  theme.addEventListener("change", render);
}

byId("show-apps").addEventListener("click", () => showProcesses(false));
byId("show-processes").addEventListener("click", () => showProcesses(true));
for (const id of ["open-settings", "more-features"]) {
  byId(id).addEventListener("click", () => {
    showSettings(true);
    void invoke("open_settings").catch((error) => status("settings-status", String(error), true));
  });
}
byId("back").addEventListener("click", () => showSettings(false));
byId("quit-monitor").addEventListener("click", () => {
  void invoke("quit_monitor").catch((error) => status("quit-status", String(error), true));
});
document.addEventListener("keydown", (event) => {
  if (event.key !== "Escape" || event.defaultPrevented) return;
  if (!byId("settings-panel").hidden) showSettings(false);
  else void invoke("close_popover").catch(console.error);
});
byId("settings-form").addEventListener("change", async () => {
  byId("settings-fields").disabled = true;
  status("settings-status");
  try {
    const saved = await invoke("set_settings", {
      settings: {
        open_at_login: form.open_at_login.checked,
        show_cpu: form.show_cpu.checked,
        color_by_pressure: form.color_by_pressure.checked,
        refresh_seconds: Number(form.refresh_seconds.value),
      },
    });
    renderSettings(saved);
  } catch (error) {
    renderSettings(settings);
    status("settings-status", String(error), true);
  }
});

void start().catch((error) => {
  status("quit-status", String(error), true);
  status("settings-status", String(error), true);
});
