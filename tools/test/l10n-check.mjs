// l10n-check.mjs - translation checks for FS25_SeasonalCropStress.
//
//   1. USED KEYS: every literal key the mod's code asks the i18n for (getText("key"),
//      "$l10n_key" in a gui or vehicle XML) must be defined in translations/translation_en.xml.
//      A key defined in no file shows the player "Missing 'key'" (the engine returns that
//      text, so an `or "fallback"` after getText never runs). Only keys of the base game are
//      exempt (BASE_GAME_KEY below). Keys passed through a variable (getText(key)) are NOT
//      checked: only string literals are read.
//   2. PARITY: every key in translation_en.xml is defined in every other translation file
//      (a file that misses a key shows "Missing" to its players). A language that has no
//      translation yet carries the English text, the convention of the existing files.
//   3. NO DUPLICATE NAMES inside one file, and no key in a file that English lacks.
//   XML comments and Lua comments are ignored.
//
// Usage:  node l10n-check.mjs        Exit: 0 clean, 1 any finding.
import { readFileSync, readdirSync, statSync } from "node:fs";
import { join, relative } from "node:path";
import { REPO_ROOT } from "./lib.mjs";

// Keys the base game defines (the game's own i18n holds them; this mod does not).
const BASE_GAME_KEY = /^(button_|configuration_|unit_)/;
const TRANS_DIR = join(REPO_ROOT, "translations");

function keysOf(file) {
  const text = readFileSync(file, "utf8").replace(/<!--[\s\S]*?-->/g, "");
  return [...text.matchAll(/<text\s+name="([^"]+)"/g)].map((m) => m[1]);
}

const SKIP_AT_ROOT = new Set([".git", "node_modules", "translations", "tools", "docs"]);
function walk(dir, out = []) {
  for (const entry of readdirSync(dir)) {
    if (dir === REPO_ROOT && SKIP_AT_ROOT.has(entry)) continue;
    const full = join(dir, entry);
    if (statSync(full).isDirectory()) walk(full, out);
    else if (/\.(lua|xml)$/.test(entry)) out.push(full);
  }
  return out;
}

const problems = [];
const enKeys = keysOf(join(TRANS_DIR, "translation_en.xml"));
const en = new Set(enKeys);
if (en.size < 100) problems.push(`translation_en.xml reads only ${en.size} keys (wrong working tree?)`);

// 1. used keys
let usedCount = 0;
for (const file of walk(REPO_ROOT)) {
  let text = readFileSync(file, "utf8");
  text = file.endsWith(".lua") ? text.replace(/--[^\n]*/g, "") : text.replace(/<!--[\s\S]*?-->/g, "");
  const found = new Set();
  for (const m of text.matchAll(/getText\(\s*["']([A-Za-z0-9_]+)["']/g)) found.add(m[1]);
  for (const m of text.matchAll(/\$l10n_([A-Za-z0-9_]+)/g)) found.add(m[1]);
  for (const key of found) {
    if (BASE_GAME_KEY.test(key) && !en.has(key)) continue;
    usedCount++;
    if (!en.has(key)) problems.push(`used key missing from translation_en.xml: ${key} (${relative(REPO_ROOT, file)})`);
  }
}

// 2 and 3. parity and duplicates
const files = readdirSync(TRANS_DIR).filter((f) => /^translation_.+\.xml$/.test(f)).sort();
for (const f of files) {
  const keys = keysOf(join(TRANS_DIR, f));
  const have = new Set(keys);
  if (keys.length !== have.size) {
    const seen = new Set();
    for (const k of keys) { if (seen.has(k)) problems.push(`${f}: duplicate key ${k}`); seen.add(k); }
  }
  if (f === "translation_en.xml") continue;
  const orphans = keys.filter((k) => !en.has(k));
  if (orphans.length) problems.push(`${f}: ${orphans.length} key(s) English does not define: ${orphans.slice(0, 5).join(", ")}`);
  const missing = enKeys.filter((k) => !have.has(k));
  if (missing.length) problems.push(`${f}: misses ${missing.length} key(s): ${missing.slice(0, 5).join(", ")}${missing.length > 5 ? ", ..." : ""}`);
}

if (problems.length) {
  console.error(`l10n-check: ${problems.length} problem(s)`);
  for (const p of problems) console.error("  " + p);
  process.exit(1);
}
console.log(`l10n-check: ${files.length} translation files, ${en.size} keys, ${usedCount} own used keys: clean`);
