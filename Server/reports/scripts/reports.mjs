// Reads problem reports from the server (for the developer). Run from Server/reports:
//   node scripts/reports.mjs               list reports (code, time, version, Mac, note)
//   node scripts/reports.mjs CODE          download one report's zip into ./downloaded
//   node scripts/reports.mjs delete CODE   delete one report
import { execFileSync } from "node:child_process";
import { mkdirSync, openSync } from "node:fs";

const wr = (args) => execFileSync("npx", ["wrangler", ...args], { encoding: "utf8", maxBuffer: 64 * 1024 * 1024 });
const kv = ["--binding", "REPORTS", "--remote"];
const [a, b] = process.argv.slice(2);
const when = (t) => new Date(t).toLocaleString("en-GB");

if (!a) {
  const keys = JSON.parse(wr(["kv", "key", "list", ...kv]));
  const all = keys.map((k) => ({ code: k.name.slice(2), ...(k.metadata ?? {}) })).sort((x, y) => y.at - x.at);
  for (const r of all)
    console.log(`${r.code}  ${when(r.at)}  ${r.kind || "report"}  ${r.version}  ${r.mac}  ${r.macos}  ${Math.round(r.size / 1024)} KB\n    ${r.note || "(no note)"}`);
  if (!all.length) console.log("No reports.");
} else if (a === "delete") {
  wr(["kv", "key", "delete", "r:" + b.toUpperCase(), ...kv]);
  console.log("Deleted", b.toUpperCase());
} else {
  mkdirSync("downloaded", { recursive: true });
  const file = `downloaded/${a.toUpperCase()}.zip`;
  execFileSync("npx", ["wrangler", "kv", "key", "get", "r:" + a.toUpperCase(), ...kv], { stdio: ["ignore", openSync(file, "w"), "inherit"] });
  console.log("Saved", file);
}

