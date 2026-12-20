"use strict";

const $ = (id) => document.getElementById(id);
const toF = (c) => Math.round(c * 9 / 5 + 32);

const CHOICES = {
  cpuAlertF: [140, 150, 160, 176, 185, 194, 203].map((v) => [v, v + "°F"]),
  batteryTempAlertF: [100, 104, 108, 113, 118, 122].map((v) => [v, v + "°F"]),
  lowBattery: [50, 40, 30, 25, 20, 15].map((v) => [v, v + "%"]),
  criticalBattery: [15, 10, 8, 5].map((v) => [v, v + "%"]),
};

let settings = null;
let busy = false;

async function api(path, options) {
  const response = await fetch(path, options);
  if (!response.ok) {
    const body = await response.json().catch(() => ({}));
    throw new Error(body.error || "Request failed (" + response.status + ")");
  }
  return response.json();
}

const post = (path, body) =>
  api(path, { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(body || {}) });

function setValue(id, value, unit) {
  const el = $(id);
  el.textContent = value == null ? "–" : String(value);
  if (value != null) {
    const small = document.createElement("small");
    small.textContent = unit;
    el.appendChild(small);
  }
}

function say(text) {
  $("msg").textContent = text || "";
}

function render(s) {
  $("host").textContent = s.host ? s.host.replace(/\.local$/, "") : "MacAwake";
  setValue("cpu", s.cpuC == null ? null : toF(s.cpuC), "°F");
  setValue("batTemp", s.batteryTempC == null ? null : toF(s.batteryTempC), "°F");
  $("cpuCard").classList.toggle("hot", s.cpuC != null && toF(s.cpuC) >= s.settings.cpuAlertF);
  $("batTempCard").classList.toggle("hot", s.batteryTempC != null && toF(s.batteryTempC) >= s.settings.batteryTempAlertF);

  setValue("charge", s.batteryPercent, "%");
  let note = s.onAC ? (s.charging ? "Charging" : "Plugged in") : "On battery";
  if (!s.onAC && s.minutesRemaining) {
    note += ", about " + Math.floor(s.minutesRemaining / 60) + " h " + (s.minutesRemaining % 60) + " min left";
  }
  note += s.lidClosed ? ". Lid closed." : ". Lid open.";
  $("chargeNote").textContent = note;

  $("wake").checked = s.wakeMode;
  $("wake").disabled = !s.canChangeWake;
  $("wakeNote").textContent = s.canChangeWake
    ? "Stay awake with the lid closed"
    : "Needs the MacAwake installer's setup on the Mac";

  renderApps(s.apps || []);

  settings = s.settings;
  for (const [key, options] of Object.entries(CHOICES)) {
    const select = $(key);
    if (!select.options.length) {
      for (const [value, label] of options) {
        select.add(new Option(label, value));
      }
    }
    if (document.activeElement !== select) {
      select.value = String(settings[key]);
    }
  }
  $("autoWakeOff").checked = settings.autoWakeOff;

  $("updated").className = "sub";
  $("updated").textContent = "Updated " + new Date().toLocaleTimeString([], { hour: "numeric", minute: "2-digit", second: "2-digit" });
}

function renderApps(apps) {
  $("appsCard").hidden = apps.length === 0;
  const list = $("apps");
  list.replaceChildren();
  for (const app of apps) {
    const row = document.createElement("div");
    row.className = "app" + (app.running ? " on" : "");
    const dot = document.createElement("span");
    dot.className = "dot";
    const name = document.createElement("span");
    name.className = "name";
    name.textContent = app.name;
    const button = document.createElement("button");
    const quit = app.running && !app.startOnly;
    button.className = quit ? "quiet" : "";
    button.textContent = quit ? "Quit" : app.startOnly ? "Open" : "Start";
    button.addEventListener("click", () =>
      guarded(() => post(quit ? "api/app/quit" : "api/app/start", { name: app.name })));
    row.append(dot, name, button);
    list.appendChild(row);
  }
}

async function refresh() {
  if (busy || document.hidden) {
    return;
  }
  try {
    render(await api("api/status"));
    say("");
  } catch (error) {
    $("updated").className = "sub bad";
    $("updated").textContent = "Can't reach the Mac. Is Tailscale on, and is the Mac awake?";
  }
}

async function guarded(action) {
  busy = true;
  try {
    render(await action());
    say("");
  } catch (error) {
    say(error.message);
  } finally {
    busy = false;
  }
}

$("wake").addEventListener("change", (event) => guarded(() => post("api/wake", { on: event.target.checked })));

$("startAll").addEventListener("click", () => guarded(() => post("api/app/start-all")));

$("sleep").addEventListener("click", async () => {
  if (!confirm("Put the Mac to sleep? You can't wake it from here.")) {
    return;
  }
  try {
    await post("api/sleep");
    say("Sleeping. The connection will drop.");
  } catch (error) {
    say(error.message);
  }
});

for (const key of Object.keys(CHOICES)) {
  $(key).addEventListener("change", (event) =>
    guarded(() => post("api/settings", { ...settings, [key]: Number(event.target.value) })));
}
$("autoWakeOff").addEventListener("change", (event) =>
  guarded(() => post("api/settings", { ...settings, autoWakeOff: event.target.checked })));

// ---- Notifications ----

function urlBase64ToUint8Array(base64) {
  const padded = base64 + "=".repeat((4 - (base64.length % 4)) % 4);
  const raw = atob(padded.replace(/-/g, "+").replace(/_/g, "/"));
  return Uint8Array.from(raw, (c) => c.charCodeAt(0));
}

function notifyState(text, canTest) {
  $("notifyNote").textContent = text;
  $("test").hidden = !canTest;
}

async function setUpNotifications() {
  const standalone = window.navigator.standalone === true;
  if (!("serviceWorker" in navigator) || !("PushManager" in window)) {
    notifyState(
      standalone
        ? "This browser can't receive notifications."
        : "Add this page to your Home Screen (Share, then Add to Home Screen), open it from there, and come back to this button.",
      false);
    return;
  }
  const registration = await navigator.serviceWorker.register("sw.js");
  await navigator.serviceWorker.ready;
  const existing = await registration.pushManager.getSubscription();
  if (existing && Notification.permission === "granted") {
    await post("api/subscribe", existing.toJSON());
    $("notify").textContent = "Notifications are on";
    notifyState("This iPhone receives alerts. Alerts need the Mac to have internet.", true);
  }
}

$("notify").addEventListener("click", async () => {
  try {
    const permission = await Notification.requestPermission();
    if (permission !== "granted") {
      notifyState("Notifications are blocked. Turn them on for MacAwake in Settings, Notifications.", false);
      return;
    }
    const registration = await navigator.serviceWorker.ready;
    const { key } = await api("api/vapid");
    const subscription = await registration.pushManager.subscribe({
      userVisibleOnly: true,
      applicationServerKey: urlBase64ToUint8Array(key),
    });
    await post("api/subscribe", subscription.toJSON());
    $("notify").textContent = "Notifications are on";
    notifyState("This iPhone receives alerts. Alerts need the Mac to have internet.", true);
  } catch (error) {
    notifyState(error.message, false);
  }
});

$("test").addEventListener("click", () => post("api/test-push").then(() => say("Test alert sent.")).catch((e) => say(e.message)));

setUpNotifications().catch((error) => notifyState(error.message, false));
refresh();
setInterval(refresh, 5000);
document.addEventListener("visibilitychange", refresh);
