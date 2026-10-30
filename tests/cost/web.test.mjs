// Golden-case test for the PWA arithmetic. Run through
// tests/cost/run-cost-tests.sh, or directly: node tests/cost/web.test.mjs
//
// The cases are shared with tests/run-tests.sh, so a change in the shell and a
// change in the browser cannot drift apart without one of the two suites going
// red on the same line.

import { readFileSync } from "node:fs";
import { compute } from "../../web/cost.js";

const file = process.argv[2] ?? new URL("./cases.tsv", import.meta.url);
const lines = readFileSync(file, "utf8").split("\n");

let pass = 0;
let fail = 0;
const ok = (name) => {
  pass += 1;
  console.log(`  ok    ${name}`);
};
const no = (name, detail) => {
  fail += 1;
  console.log(`  FAIL  ${name}`);
  if (detail) console.log(`        ${detail}`);
};

for (const raw of lines) {
  const line = raw.trim();
  if (!line || line.startsWith("#")) continue;
  const [watts, hours, days, priceMilli, effBp, kwhYear, costYear] = line.split("\t");
  const got = compute({
    watts,
    hours,
    days,
    priceMilli,
    efficiencyBp: effBp,
    currency: "EUR",
  });
  const name = `${watts} W, ${hours} h/day, ${days} d/year, ${priceMilli}/1000 per kWh, ${effBp} bp`;
  if (!got.ok) {
    no(name, got.error);
    continue;
  }
  if (got.kwhYear === kwhYear && got.costYear === costYear) {
    ok(name);
  } else {
    no(name, `got ${got.kwhYear} kWh / ${got.costYear}, want ${kwhYear} kWh / ${costYear}`);
  }
}

// The mode has to refuse values it cannot mean, like the CLI does.
const bad = [
  ["zero draw", { watts: "0", hours: "1", days: "365", price: "0.30" }],
  ["hours over a day", { watts: "10", hours: "25", days: "365", price: "0.30" }],
  ["missing price", { watts: "10", hours: "1", days: "365" }],
  ["days out of range", { watts: "10", hours: "1", days: "0", price: "0.30" }],
  ["efficiency over 100", { watts: "10", hours: "1", days: "365", price: "0.30", efficiency: "101" }],
];
for (const [name, input] of bad) {
  const got = compute(input);
  if (got.ok) no(`rejects ${name}`, "it was accepted");
  else ok(`rejects ${name}`);
}

// Decimal input keeps the same truncation as split_decimal in the shell.
const trunc = compute({ watts: "4.5678", hours: "1.239", days: "365", price: "0.3059" });
if (trunc.ok && trunc.drawW === "4.56" && trunc.price === "0.305") {
  ok("extra decimals are truncated, not rounded");
} else {
  no("extra decimals are truncated, not rounded", trunc.ok ? `${trunc.drawW} / ${trunc.price}` : trunc.error);
}

console.log(`\n${pass} passed, ${fail} failed`);
process.exit(fail === 0 ? 0 : 1);
