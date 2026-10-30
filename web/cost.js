// WattPulse running-cost arithmetic, shared by the CLI tests and the PWA.
//
// The shell implementation keeps everything in integers, in milliwatts,
// hundredths of an hour and thousandths of the currency. This mirrors it with
// BigInt so both sides produce the same numbers, down to the truncation rules.
// If you change a formula here, change lib/core/measure.sh and re-run
// tests/cost/run-cost-tests.sh, which reads the same cases.

export const SCALE = {
  watts: 3, // milliwatts
  hours: 2, // hundredths of an hour
  price: 3, // milli-currency per kWh
  efficiency: 2, // basis points
};

// scaled("8.5", 3) -> 8500n. Truncates extra digits, like split_decimal does.
export function scaled(text, places) {
  const value = String(text ?? "").trim();
  if (!/^\d+(\.\d+)?$/.test(value)) return null;
  const [whole, fraction = ""] = value.split(".");
  const padded = (fraction + "0".repeat(places)).slice(0, places);
  return BigInt(whole) * 10n ** BigInt(places) + BigInt(padded || "0");
}

// jdec(value, divisor, places) from lib/core/measure.sh, truncating.
export function formatFixed(value, divisor, places) {
  const v = BigInt(value);
  const div = BigInt(divisor);
  const sign = v < 0n ? "-" : "";
  const abs = v < 0n ? -v : v;
  const scale = 10n ** BigInt(places);
  const whole = abs / div;
  const fraction = (((abs % div) * scale) / div).toString().padStart(places, "0");
  return `${sign}${whole}.${fraction}`;
}

export function wallMilliwatts(milliwatts, efficiencyBp) {
  if (!efficiencyBp || efficiencyBp <= 0n) return milliwatts;
  return (milliwatts * 10000n) / efficiencyBp;
}

export function milliwattHoursYear(milliwatts, hoursHundredths, days) {
  return (milliwatts * hoursHundredths * BigInt(days)) / 100n;
}

export function moneyMilliYear(milliwattHours, priceMilliPerKwh) {
  return (milliwattHours * priceMilliPerKwh) / 1000000n;
}

// compute({
//   watts: "65", hours: "8", days: "365",
//   price: "0.30" | priceMilli: "300",
//   efficiency: "88" | efficiencyBp: "8800",
// }) -> { ok, error } or the numbers and their formatted strings.
export function compute(input) {
  const mw = input.watts === undefined ? null : scaled(input.watts, SCALE.watts);
  if (mw === null) return { ok: false, error: "Enter a draw in watts, for example 65 or 4.5." };
  if (mw <= 0n) return { ok: false, error: "The draw must be more than 0 W." };

  const hoursC = scaled(input.hours, SCALE.hours);
  if (hoursC === null || hoursC < 0n || hoursC > 2400n) {
    return { ok: false, error: "Hours per day must be between 0 and 24." };
  }

  const days = Number.parseInt(String(input.days), 10);
  if (!Number.isInteger(days) || days < 1 || days > 366) {
    return { ok: false, error: "Days per year must be between 1 and 366." };
  }

  let priceMilli;
  if (input.priceMilli !== undefined) {
    priceMilli = BigInt(input.priceMilli);
  } else {
    priceMilli = scaled(input.price, SCALE.price);
  }
  if (priceMilli === null || priceMilli <= 0n) {
    return { ok: false, error: "Enter the price you pay per kWh, for example 0.30." };
  }

  let effBp = 0n;
  if (input.efficiencyBp !== undefined && input.efficiencyBp !== "") {
    effBp = BigInt(input.efficiencyBp);
  } else if (input.efficiency !== undefined && String(input.efficiency).trim() !== "") {
    effBp = scaled(input.efficiency, SCALE.efficiency);
  }
  if (effBp === null || effBp < 0n || effBp > 10000n) {
    return { ok: false, error: "Efficiency must be between 0 and 100, or left empty." };
  }

  const wallMw = wallMilliwatts(mw, effBp);
  const mwh = milliwattHoursYear(wallMw, hoursC, days);
  const moneyMilli = moneyMilliYear(mwh, priceMilli);

  return {
    ok: true,
    drawW: formatFixed(mw, 1000, 2),
    wallW: formatFixed(wallMw, 1000, 2),
    efficiencyPct: effBp > 0n ? formatFixed(effBp, 100, 2) : null,
    hours: formatFixed(hoursC, 100, 2),
    days,
    price: formatFixed(priceMilli, 1000, 3),
    kwhDay: formatFixed(mwh / BigInt(days), 1000000, 2),
    kwhMonth: formatFixed(mwh / 12n, 1000000, 2),
    kwhYear: formatFixed(mwh, 1000000, 2),
    costDay: formatFixed(moneyMilli / BigInt(days), 1000, 2),
    costMonth: formatFixed(moneyMilli / 12n, 1000, 2),
    costYear: formatFixed(moneyMilli, 1000, 2),
    currency: String(input.currency ?? "").trim().slice(0, 8),
  };
}
