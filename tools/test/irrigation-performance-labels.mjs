// irrigation-performance-labels.mjs - the Performance block of the irrigation schedule
// dialog names each figure one time, in every language.
//
// The bug: gui/IrrigationScheduleDialog.xml put a label cell before each value cell
// ("Flow Rate", "Efficiency", "Est. Cost"), and updatePerformance fills the value cell
// with cs_irr_*_value, a text that carries the label itself ("Flow Rate: %.3f/hr").
// The row read "Flow Rate  Flow Rate: 0.040/hr".
//
// THE ENTRY-POINT BAR. The test runner's Lua cannot read files, so this check is a
// node script. It reads the real dialog XML (rows, cells, positions, sizes, profiles)
// and the real translation files, then runs the real gui/IrrigationScheduleDialog.lua
// in fengari through its own onOpen (onOpen -> populateDisplay -> updatePerformance),
// with one element object for each id= in the XML, wired as the engine wires them
// (an element with an id becomes self[id]). Class follows the game's Class
// (shared/class.lua: members:superClass() returns the base class, so onOpen's
// superClass().onOpen call works). Then it reads each Performance row the way the
// player sees it: the static cells with their translated text, and the id cells with
// the text and visibility the dialog code set.
//
// Groups, for each of the 26 languages:
//   N  each figure (flow rate, efficiency, cost) is named by exactly one visible cell
//   V  that cell also shows the figure's value
//   W  the hidden wear row stays hidden
// and once:
//   E  the dialog opened without an error and reached updatePerformance
//   L  the visible cells of a row do not overlap and stay inside the 760 px row
//   C  each figure's cell starts in its label's old column (0 or 390 px), at y 0, 22 px high
//   F  an estimate that the longest value text fits its cell: characters x text size
//      x 0.53 (the glyph width ratio HUDOverlay.lua drawFieldRow uses for the same
//      font). An estimate, not a font measurement.
//
// Usage:  node irrigation-performance-labels.mjs     Exit: 0 all pass, 1 any failure.
// Output line (read by mutate_scs_irrigation_labels.py, the run-tests.mjs format):
//   "<mark> irrigation-performance-labels.mjs (P passed, F failed)"
import { readFileSync, readdirSync } from "node:fs";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import fengari from "fengari";
import { REPO_ROOT } from "./lib.mjs";

const { lua, lauxlib, lualib, to_luastring } = fengari;
const NAME = "irrigation-performance-labels.mjs";
const LUA_DIR = fileURLToPath(new URL("./lua", import.meta.url));
const XML_PATH = join(REPO_ROOT, "gui", "IrrigationScheduleDialog.xml");
const DIALOG_LUA = join(REPO_ROOT, "gui", "IrrigationScheduleDialog.lua");
const TRANS_DIR = join(REPO_ROOT, "translations");
const GLYPH_RATIO = 0.53;

let pass = 0, fail = 0;
const fails = [];
function ok(name, cond, detail = "") {
  if (cond) pass++;
  else { fail++; fails.push(name + (detail ? "  [" + detail + "]" : "")); }
}

// ── XML ───────────────────────────────────────────────────────────────────────
const decode = (s) => s
  .replace(/&lt;/g, "<").replace(/&gt;/g, ">").replace(/&quot;/g, '"').replace(/&apos;/g, "'")
  .replace(/&#(\d+);/g, (_, n) => String.fromCodePoint(+n))
  .replace(/&#x([0-9a-f]+);/gi, (_, n) => String.fromCodePoint(parseInt(n, 16)))
  .replace(/&amp;/g, "&");
const attrs = (s) => Object.fromEntries([...s.matchAll(/([A-Za-z_]+)="([^"]*)"/g)].map((m) => [m[1], decode(m[2])]));
const px = (s) => (s || "").split(/\s+/).map((v) => parseFloat(v));

const xml = readFileSync(XML_PATH, "utf8").replace(/<!--[\s\S]*?-->/g, "");
const profiles = {};
for (const m of xml.matchAll(/<Profile\s+([^>]*)>([\s\S]*?)<\/Profile>/g)) {
  const a = attrs(m[1]);
  const size = m[2].match(/<size\s+value="([^"]+)"/);
  profiles[a.name] = { size: size ? px(size[1]) : null, extends: a.extends };
}
const sizeOf = (el) => {
  if (el.size) return px(el.size);               // the element's own size wins (GuiElement:loadFromXML reads #size after the profile)
  let p = profiles[el.profile];
  while (p && !p.size && profiles[p.extends]) p = profiles[p.extends];
  return p && p.size ? p.size : null;
};

// Every id in the dialog (the engine sets self[id] for each).
const ids = [...xml.matchAll(/<(?:Text|Bitmap|Button|GuiElement)\s+([^>]*?)\/?>/g)]
  .map((m) => attrs(m[1]).id).filter(Boolean);

// The Performance rows: the row containers between the cs_irr_performance header and
// the next divider.
const perfStart = xml.indexOf("$l10n_cs_irr_performance");
const perfEnd = xml.indexOf("csDivider", perfStart);
const perfXml = perfStart > 0 && perfEnd > perfStart ? xml.slice(perfStart, perfEnd) : "";
const rows = [...perfXml.matchAll(/<GuiElement\s+([^>]*profile="csRowContainer[^"]*"[^>]*)>([\s\S]*?)<\/GuiElement>/g)]
  .map((m) => ({
    attrs: attrs(m[1]),
    cells: [...m[2].matchAll(/<Text\s+([^>]*?)\/?>/g)].map((c) => attrs(c[1])),
  }));
const rowWidth = (r) => (sizeOf(r.attrs) || [760])[0];

// ── translations ──────────────────────────────────────────────────────────────
function texts(file) {
  const t = readFileSync(file, "utf8").replace(/<!--[\s\S]*?-->/g, "");
  const out = {};
  for (const m of t.matchAll(/<text\s+name="([^"]+)"\s+text="([^"]*)"/g)) out[m[1]] = decode(m[2]);
  return out;
}
const langs = readdirSync(TRANS_DIR).filter((f) => /^translation_[a-z]+\.xml$/.test(f)).sort()
  .map((f) => ({ code: f.slice(12, -4), t: texts(join(TRANS_DIR, f)) }));

// ── Lua run ───────────────────────────────────────────────────────────────────
const luaStr = (s) => '"' + String(s).replace(/\\/g, "\\\\").replace(/"/g, '\\"').replace(/\n/g, "\\n").replace(/\r/g, "\\r") + '"';

// The system the dialog shows: flow 0.05 per hour, pressure 0.8, no wear, 12 an hour.
// updatePerformance: effective = 0.05 * 0.8 * (1 - 0 * 0.3) = 0.040, efficiency
// floor(0.8 * 100) = 80, cost 12.
const EXPECT = { flowRate: "0.040", efficiency: "80", cost: "12" };

function runDialog(lang) {
  const prelude = readFileSync(join(LUA_DIR, "prelude.lua"), "utf8");
  const table = "{" + Object.entries(lang.t).map(([k, v]) => `[${luaStr(k)}]=${luaStr(v)}`).join(",") + "}";
  const driver = `
-- The game's Class (shared/class.lua), enough of it for this dialog.
function Class(members, baseClass)
  members = members or {}
  local mt = { __index = members, __metatable = members }
  if baseClass ~= nil then setmetatable(members, { __index = baseClass }) end
  function members:class() return members end
  function members:superClass() return baseClass end
  return mt
end
MessageDialog = { onOpen = function() end, onCreate = function() end, close = function() end }
function MessageDialog.new(target, mt) return setmetatable({}, mt) end
local TEXT = ${table}
g_i18n = { getText = function(_self, key) return TEXT[key] or ("Missing '" .. tostring(key) .. "' in l10n") end }
TextElement = { new = function()
  return { loadProfile = function() end, setPosition = function() end, setText = function() end, onGuiSetupFinished = function() end }
end }
g_gui = { getProfile = function() return nil end }
local real_print = print
OPEN_ERRORS = {}
print = function(s) OPEN_ERRORS[#OPEN_ERRORS + 1] = tostring(s) end
`;
  const after = `
local PERF_CALLS = 0
local realUpdate = IrrigationScheduleDialog.updatePerformance
IrrigationScheduleDialog.updatePerformance = function(self, system) PERF_CALLS = PERF_CALLS + 1; return realUpdate(self, system) end
g_cropStressManager = { irrigationManager = { systems = { [7] = {
  type = "drip", waterSourceId = 1,
  schedule = { activeDays = { true, false, true, false, true, false, false }, startHour = 6, endHour = 10 },
  flowRatePerHour = 0.05, pressureMultiplier = 0.8, wearLevel = nil, operationalCostPerHour = 12,
  coveredFields = {},
} } } }
local dlg = IrrigationScheduleDialog.new(nil)
local ELEMENTS = {}
for _, id in ipairs({ ${ids.map(luaStr).join(", ")} }) do
  local e = { id = id, visible = true }
  function e:setText(s) self.text = s end
  function e:setVisible(v) self.visible = v end
  function e:setImageColor() end
  function e:setTextColor() end
  function e:removeElement() end
  function e:addElement() end
  e.elements = {}
  dlg[id] = e
  ELEMENTS[#ELEMENTS + 1] = e
end
dlg:setSystemId(7)
dlg:onOpen()
print = real_print
print("##PERF_CALLS\\t" .. PERF_CALLS)
for _, s in ipairs(OPEN_ERRORS) do print("##LOG\\t" .. s) end
for _, e in ipairs(ELEMENTS) do
  print("##CELL\\t" .. e.id .. "\\t" .. tostring(e.visible ~= false) .. "\\t" .. tostring(e.text))
end
`;
  const program = [prelude, driver, readFileSync(DIALOG_LUA, "utf8"), after].join("\n");
  let out = "";
  const orig = process.stdout.write.bind(process.stdout);
  process.stdout.write = (s) => { out += s; return true; };
  let rc, err = "";
  try {
    const L = lauxlib.luaL_newstate();
    lualib.luaL_openlibs(L);
    rc = lauxlib.luaL_dostring(L, to_luastring(program));
    if (rc !== lua.LUA_OK) err = lua.lua_tojsstring(L, -1);
  } finally {
    process.stdout.write = orig;
  }
  const cells = {};
  for (const m of out.matchAll(/^##CELL\t([^\t]*)\t([^\t]*)\t(.*)$/gm)) {
    cells[m[1]] = { visible: m[2] === "true", text: m[3] === "nil" ? null : m[3] };
  }
  const calls = +(out.match(/^##PERF_CALLS\t(\d+)/m) || [0, 0])[1];
  const logs = [...out.matchAll(/^##LOG\t(.*)$/gm)].map((m) => m[1]);
  return { rc, err, cells, calls, logs };
}

// What the player sees in one row: [{x, w, text, visible, id}]
function seen(row, run, lang) {
  return row.cells.map((c) => {
    const pos = px(c.position);
    const size = sizeOf(c) || [0];
    let text = c.text || "";
    const key = text.match(/^\$l10n_(.+)$/);
    if (key) text = lang.t[key[1]] ?? text;
    let visible = c.visible !== "false";
    if (c.id && run.cells[c.id]) {
      if (run.cells[c.id].text != null) text = run.cells[c.id].text;
      visible = run.cells[c.id].visible;
    }
    return { id: c.id, x: pos[0], w: size[0], text, visible };
  });
}

// A cell names a figure when it shows the figure's label text, or the name part of its
// value text (the words before the first format specifier, without the colon).
function namesOf(lang, fig) {
  const names = [];
  const label = lang.t["cs_irr_" + fig];
  if (label) names.push(label.trim());
  const value = lang.t["cs_irr_" + fig + "_value"];
  if (value) {
    const head = value.split("%")[0].replace(/[$€£]/g, "").replace(/[\s:：]+$/u, "").trim();
    if (head) names.push(head);
  }
  return names;
}

const FIGS = [
  { fig: "flow_rate", id: "flowRate" },
  { fig: "efficiency", id: "efficiency" },
  { fig: "cost", id: "cost" },
];

ok("E0 [reached: the dialog XML has the two Performance rows]", rows.length === 2, `rows ${rows.length}`);
ok("E0b [reached: 26 translation files]", langs.length === 26, `files ${langs.length}`);

let firstRun = null;
for (const lang of langs) {
  const run = runDialog(lang);
  if (firstRun === null) {
    firstRun = run;
    ok("E1 [reached: the dialog Lua loaded and onOpen ran]", run.rc === lua.LUA_OK, run.err);
    ok("E2 [reached: onOpen called updatePerformance once]", run.calls === 1, `calls ${run.calls}`);
    ok("E3 onOpen logged no failure", run.logs.length === 0, run.logs.join(" | "));
  }
  if (run.rc !== lua.LUA_OK) { ok(`${lang.code} Lua run`, false, run.err); continue; }
  const all = rows.flatMap((r) => seen(r, run, lang)).filter((c) => c.visible);
  for (const { fig, id } of FIGS) {
    const names = namesOf(lang, fig);
    const naming = all.filter((c) => names.some((n) => c.text.includes(n)));
    ok(`N ${lang.code} ${fig}: one visible cell names it`, naming.length === 1,
      `cells: ${naming.map((c) => JSON.stringify(c.text)).join(", ")}`);
    const valueCell = all.find((c) => c.id === id);
    ok(`V ${lang.code} ${fig}: the named cell shows the value ${EXPECT[id]}`,
      naming.length >= 1 && naming.some((c) => c.id === id) && valueCell != null && valueCell.text.includes(EXPECT[id]),
      valueCell ? JSON.stringify(valueCell.text) : "no visible value cell");
  }
  ok(`W ${lang.code} the wear row stays hidden`,
    run.cells.wear && run.cells.wear.visible === false && (run.cells.wearLabel == null || run.cells.wearLabel.visible === false),
    JSON.stringify([run.cells.wear, run.cells.wearLabel]));
}

// L: geometry, language independent (English run).
const en = langs.find((l) => l.code === "en");
rows.forEach((row, i) => {
  const cells = seen(row, firstRun, en).filter((c) => c.visible).sort((a, b) => a.x - b.x);
  let overlap = "";
  for (let k = 1; k < cells.length; k++) {
    if (cells[k - 1].x + cells[k - 1].w > cells[k].x) overlap = `${cells[k - 1].id || cells[k - 1].text} ends at ${cells[k - 1].x + cells[k - 1].w}px, next starts at ${cells[k].x}px`;
  }
  ok(`L row ${i + 1}: visible cells do not overlap`, overlap === "", overlap);
  const last = cells[cells.length - 1];
  ok(`L row ${i + 1}: visible cells stay inside the ${rowWidth(row)} px row`, last && last.x + last.w <= rowWidth(row),
    last ? `ends at ${last.x + last.w}px` : "no cell");
});

// C: each figure's cell takes its label's old column (the row's two columns start at
// 0 and 390 px: the label cells of the layout before this fix), so no blank column
// is left before a value.
const COLUMN = { flowRate: 0, efficiency: 390, cost: 0 };
for (const [id, x] of Object.entries(COLUMN)) {
  const cell = rows.flatMap((r) => r.cells).find((c) => c.id === id);
  ok(`C ${id} starts at ${x} px`, cell != null && px(cell.position)[0] === x, cell ? cell.position : "no cell");
  // In its row: y 0 and the row's 22 px height, so the cell neither drifts out of its
  // row nor grows into the next one.
  ok(`C ${id} sits at y 0 in its row`, cell != null && px(cell.position)[1] === 0, cell ? cell.position : "no cell");
  const sz = cell ? sizeOf(cell) : null;
  ok(`C ${id} is 22 px high`, sz != null && sz[1] === 22, sz ? sz.join(" x ") : "no size");
}

// F: fit estimate for each value cell, the longest text over all languages.
for (const { fig, id } of FIGS) {
  const cell = rows.flatMap((r) => r.cells).find((c) => c.id === id);
  const w = cell ? (sizeOf(cell) || [0])[0] : 0;
  const size = cell && profiles[cell.profile] ? 13 : 13; // csRowValue textSize is 13px
  let longest = "";
  for (const lang of langs) {
    const v = lang.t["cs_irr_" + fig + "_value"] || "";
    const shown = v.replace(/%\.3f/, "0.040").replace(/%d/, fig === "cost" ? "1200" : "100").replace(/%%/g, "%");
    if ([...shown].length > [...longest].length) longest = shown;
  }
  const est = [...longest].length * size * GLYPH_RATIO;
  ok(`F ${fig}: the longest value text (estimate ${est.toFixed(0)} px) fits the ${w} px cell`, est <= w,
    JSON.stringify(longest));
}

const mark = fail === 0 ? "✓" : "✗";
console.log(`${mark} ${NAME} (${pass} passed, ${fail} failed)`);
for (const f of fails) console.log("    FAIL " + f);
process.exit(fail === 0 ? 0 : 1);
