import { compute } from "./cost.js";

const $ = (id) => document.getElementById(id);

const FIELDS = {
  watts: $("watts"),
  hours: $("hours"),
  days: $("days"),
  price: $("price"),
  currency: $("currency"),
  efficiency: $("efficiency"),
};

const PRESETS = [
  { name: "Pi 5 idle", watts: "3" },
  { name: "Pi 5 busy", watts: "8" },
  { name: "Pi 4", watts: "6" },
  { name: "Laptop", watts: "45" },
  { name: "NAS", watts: "35" },
  { name: "Monitor", watts: "20" },
  { name: "Gaming PC", watts: "300" },
];

const DEFAULTS = { watts: "65", hours: "8", days: "365", price: "0.30", currency: "", efficiency: "" };
const STORAGE_NAME = "wattpulse-cost-v1";
let lastOk = null;

const params = new URLSearchParams(location.search);

function savedValues() {
  try {
    const raw = localStorage.getItem(STORAGE_NAME);
    return raw ? JSON.parse(raw) : {};
  } catch {
    return {};
  }
}

function initialValues() {
  const saved = savedValues();
  const fromUrl = {
    watts: params.get("w") ?? undefined,
    hours: params.get("h") ?? undefined,
    days: params.get("d") ?? undefined,
    price: params.get("p") ?? undefined,
    currency: params.get("cur") ?? undefined,
    efficiency: params.get("e") ?? undefined,
  };
  const values = { ...DEFAULTS, ...saved };
  for (const [key, value] of Object.entries(fromUrl)) {
    if (value !== undefined) values[key] = value;
  }
  return values;
}

function readValues() {
  return Object.fromEntries(Object.entries(FIELDS).map(([key, el]) => [key, el.value]));
}

function setValues(values) {
  for (const [key, el] of Object.entries(FIELDS)) {
    if (values[key] !== undefined && values[key] !== null) el.value = values[key];
  }
}

function money(value, currency) {
  return currency ? `${value} ${currency}` : value;
}

function resetResults() {
  for (const id of ["cost-day", "cost-month", "cost-year", "kwh-day", "kwh-month", "kwh-year"]) {
    $(id).textContent = "\u2013";
  }
  $("assumptions").textContent = "";
}

function render(result) {
  $("cost-day").textContent = money(result.costDay, result.currency);
  $("cost-month").textContent = money(result.costMonth, result.currency);
  $("cost-year").textContent = money(result.costYear, result.currency);
  $("kwh-day").textContent = `${result.kwhDay} kWh`;
  $("kwh-month").textContent = `${result.kwhMonth} kWh`;
  $("kwh-year").textContent = `${result.kwhYear} kWh`;

  const wall = result.efficiencyPct
    ? `At ${result.efficiencyPct}% adapter efficiency that is ${result.wallW} W at the wall.`
    : "These are device-side figures. Add an adapter efficiency to include the losses in the supply.";
  $("assumptions").textContent =
    `${result.drawW} W for ${result.hours} h/day, ${result.days} days/year at ${result.price} per kWh. ${wall} ` +
    "A label rating is a maximum; the bill follows the draw.";
}

function syncUrl(values) {
  const query = new URLSearchParams();
  query.set("w", values.watts);
  query.set("h", values.hours);
  query.set("d", values.days);
  query.set("p", values.price);
  if (values.currency) query.set("cur", values.currency);
  if (values.efficiency) query.set("e", values.efficiency);
  history.replaceState(null, "", `?${query.toString()}`);
}

function save(values) {
  try {
    localStorage.setItem(STORAGE_NAME, JSON.stringify(values));
  } catch {
    // Private mode or a full quota: the calculator still works, it just forgets.
  }
}

function update() {
  const values = readValues();
  const result = compute(values);
  const error = $("error");

  if (!result.ok) {
    error.hidden = false;
    error.textContent = result.error;
    lastOk = null;
    resetResults();
    return;
  }

  error.hidden = true;
  lastOk = result;
  render(result);
  syncUrl(values);
  save(values);
  markPreset(values.watts);
}

function markPreset(watts) {
  for (const button of $("presets").children) {
    button.setAttribute("aria-pressed", String(button.dataset.watts === watts));
  }
}

function buildJson(result) {
  return JSON.stringify(
    {
      draw_w: Number(result.drawW),
      wall_w: Number(result.wallW),
      efficiency_pct: result.efficiencyPct === null ? null : Number(result.efficiencyPct),
      hours_per_day: Number(result.hours),
      days_per_year: result.days,
      price_per_kwh: Number(result.price),
      currency: result.currency,
      kwh_day: Number(result.kwhDay),
      kwh_month: Number(result.kwhMonth),
      kwh_year: Number(result.kwhYear),
      cost_day: Number(result.costDay),
      cost_month: Number(result.costMonth),
      cost_year: Number(result.costYear),
      source: "web: entered draw",
    },
    null,
    2,
  );
}

async function copyText(text, message) {
  const feedback = $("feedback");
  try {
    await navigator.clipboard.writeText(text);
    feedback.textContent = message;
  } catch {
    const area = document.createElement("textarea");
    area.value = text;
    area.setAttribute("readonly", "");
    area.style.position = "fixed";
    area.style.opacity = "0";
    document.body.append(area);
    area.select();
    const copied = document.execCommand("copy");
    area.remove();
    feedback.textContent = copied ? message : "Copy failed; select the address bar instead.";
  }
  setTimeout(() => { feedback.textContent = ""; }, 3500);
}

for (const preset of PRESETS) {
  const button = document.createElement("button");
  button.type = "button";
  button.className = "preset";
  button.dataset.watts = preset.watts;
  button.setAttribute("aria-pressed", "false");
  button.innerHTML = `${preset.name} <span>${preset.watts} W</span>`;
  button.addEventListener("click", () => {
    FIELDS.watts.value = preset.watts;
    update();
  });
  $("presets").append(button);
}

$("form").addEventListener("input", update);
$("form").addEventListener("submit", (event) => {
  event.preventDefault();
  update();
  $("feedback").textContent = lastOk ? "Updated." : "";
  setTimeout(() => { $("feedback").textContent = ""; }, 2000);
});

$("share").addEventListener("click", async () => {
  if (!lastOk) {
    $("feedback").textContent = "Fix the highlighted field first.";
    return;
  }
  const url = location.href;
  if (navigator.share) {
    try {
      await navigator.share({ title: "WattPulse running cost", text: "What this device costs to run", url });
      return;
    } catch {
      // The user dismissed the sheet; fall through to the clipboard.
    }
  }
  await copyText(url, "Link copied. It carries the values.");
});

$("copy").addEventListener("click", () => {
  if (!lastOk) {
    $("feedback").textContent = "Fix the highlighted field first.";
    return;
  }
  copyText(buildJson(lastOk), "JSON copied, in the same shape as --cost --json.");
});

setValues(initialValues());
update();

if ("serviceWorker" in navigator && location.protocol.startsWith("http")) {
  navigator.serviceWorker.register("./sw.js").catch(() => {
    // Offline support is a bonus; the calculator still works without it.
  });
}
