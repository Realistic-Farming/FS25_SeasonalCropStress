#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Water model part D (drought loss from the transpiration shortfall, #261). Does the bar catch the wrong builds?

The wrong builds of part D. Each must send the
suite RED. Same harness as mutate_scs_water_c.py.

Run from tools/test:  python3 mutate_scs_water_d.py   (--list prints the ids; --only D1,D3 runs some)
"""
import hashlib
import io
import os
import re
import shutil
import subprocess
import sys

try:
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
except Exception:
    pass

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, "..", ".."))
SELECT = []
FILES = {
    "CSM": os.path.join(ROOT, "src", "CropStressModifier.lua"),
    "MGR": os.path.join(ROOT, "src", "CropStressManager.lua"),
    "SLH": os.path.join(ROOT, "src", "SaveLoadHandler.lua"),
    "CON": os.path.join(ROOT, "src", "CropConsultant.lua"),
}

ADD = '    self.sumD[fieldId] = (self.sumD[fieldId] or 0) + ky * m * short\n'
MUTATIONS = [
    # the wrong builds
    ('D1', 'month-length anchor kept (x 15 / daysPerPeriod)', 'CSM', [(ADD, '    self.sumD[fieldId] = (self.sumD[fieldId] or 0) + ky * m * short * 15 / ((g_currentMission.environment or {}).daysPerPeriod or 15)\n', 1)]),
    ('D2', 'the 0.30 drought divide kept', 'CSM', [('        / self:_nutrientAvailability(fieldId)\n', '        / self:_nutrientAvailability(fieldId) / (((tonumber(moisture) or 1) < 0.30) and (0.5 + 0.5 * (tonumber(moisture) or 1) / 0.30) or 1)\n', 1)]),
    ('D3', 'Ky not applied', 'CSM', [(ADD, ADD.replace('ky * m * short', 'm * short'), 1)]),
    ('D4', 'seasonal Ky instead of the window Ky (potato 1.1)', 'CSM', [('span = { first = "greenMiddle", last = "greenBig" }, ky = 0.7, kyBasis = "stage" },', 'span = { first = "greenMiddle", last = "greenBig" }, ky = 1.1, kyBasis = "stage" },', 1)]),
    ('D4b', 'seasonal Ky instead of the window Ky (wheat 1.05)', 'CSM', [('wheat        = { stages = {5,6,7},   span = CEREAL_SPAN, ky = 0.55, kyBasis = "stage" },', 'wheat        = { stages = {5,6,7},   span = CEREAL_SPAN, ky = 1.05, kyBasis = "stage" },', 1)]),
    ('D5', 'ratio over the whole season, not the window', 'CSM', [('    if not CropStressModifier.isInCriticalWindow(cropName, growthState) then return end\n', '', 1)]),
    ('D6', 'sums not reset at regrowth', 'CSM', [('        local prevStress = self.fieldStress[fieldId] or 0\n        self:clearDrought(fieldId)\n        if debug then\n            csLog(string.format(\n                "Field %d: growth restarted', '        local prevStress = self.fieldStress[fieldId] or 0\n        self.fieldStress[fieldId] = 0\n        if debug then\n            csLog(string.format(\n                "Field %d: growth restarted', 1)]),
    ('D7', 'floor 0', 'CSM', [('CropStressModifier.TP_FLOOR_MM = 100', 'CropStressModifier.TP_FLOOR_MM = 0', 1)]),
    ('D7b', 'floor 50 (before the 100 mm floor)', 'CSM', [('CropStressModifier.TP_FLOOR_MM = 100', 'CropStressModifier.TP_FLOOR_MM = 50', 1)]),
    ('D8', 'cap applied as a scale', 'CSM', [('    self.fieldStress[fieldId] = math.min(1.0, self:getDroughtLoss(fieldId) / cap)', '    self.fieldStress[fieldId] = math.min(1.0, self:getDroughtLoss(fieldId) / CropStressModifier.MAX_YIELD_LOSS)', 1)]),
    ('D9', 'f applied again in part D', 'CSM', [('    local tp = tonumber(data.lastTp) or 0\n    local ta = tonumber(data.lastTa) or 0\n', '    local tp = (tonumber(data.lastTp) or 0) * (WaterBalance ~= nil and WaterBalance.currentTimeFactor() or 1)\n    local ta = (tonumber(data.lastTa) or 0) * (WaterBalance ~= nil and WaterBalance.currentTimeFactor() or 1)\n', 1)]),
    ('D10', 'm applied at read time, not per hour', 'CSM', [(ADD, ADD.replace('ky * m * short', 'ky * short'), 1), ('    return math.min(cap, d / math.max(tp, CropStressModifier.TP_FLOOR_MM))', '    return math.min(cap, d * (self.rateMultiplier or 1) * (self.rweMultiplier or 1) / math.max(tp, CropStressModifier.TP_FLOOR_MM))', 1)]),
    ('D11', 'nutrient factor dropped', 'CSM', [('        / self:_nutrientAvailability(fieldId)\n', '\n', 1)]),
    # the wrong builds of the wrong builds
    ('W1', 'csForceStress writes fieldStress only', 'MGR', [('    if not self.stressModifier:forceStress(fieldId) then', '    self.stressModifier.fieldStress[fieldId] = 1.0\n    if false then', 1)]),
    ('W2', 'sums cleared at the window end', 'CSM', [('    if not CropStressModifier.isInCriticalWindow(cropName, growthState) then return end\n', '    if not CropStressModifier.isInCriticalWindow(cropName, growthState) then self:clearDrought(fieldId); return end\n', 1)]),
    ('W3', 'span totals multiplied by the hours again', 'CSM', [('    local short = math.max(0, tp - math.max(0, ta))\n', '    local hrs = math.max(1, math.floor(tonumber(elapsedHours) or 1))\n    tp, ta = tp * hrs, ta * hrs\n    local short = math.max(0, tp - math.max(0, ta))\n', 1)]),
    ('W4', 'sums run while growth is disabled', 'CSM', [('    if frozen then return end\n', '', 1)]),
    ('W5', 'client recomputes on a settings sync', 'CSM', [('    if g_server == nil or not self.sumsReady then return false end', '    if not self.sumsReady then return false end', 1)]),
    ('W6', 'StateLedger surface without the sums', 'SLH', [('                entry.tp, entry.d, forced = SaveLoadHandler.droughtRow(stressModifier, fieldId)', '                forced = false', 1)]),
    ('W7', 'XML surface without tp', 'SLH', [('            setFloat(key .. "#tp", tp)\n', '', 1)]),
    ('W8', 'forced not saved', 'SLH', [('            if forced then setBool(key .. "#forced", true) end\n', '', 1)]),
    ('W9', 'cap change before the restore recomputes', 'CSM', [('    if g_server == nil or not self.sumsReady then return false end', '    if g_server == nil then return false end', 1)]),
    ('W10', 'no refresh after the restore', 'MGR', [('        self.stressModifier:markSumsRestored()\n', '        self.stressModifier.sumsReady = true\n', 1)]),
    ('W11', 'cap change not pushed to clients', 'MGR', [('    if self.stressModifier:setMaxYieldLoss(self.settings.maxYieldLoss) then\n        self:pushMoistureToClients()\n    end', '    self.stressModifier:setMaxYieldLoss(self.settings.maxYieldLoss)', 1)]),
    # part D's own pieces
    ('P1', 'sowing does not clear the sums', 'CSM', [('        local prevStress = self.fieldStress[fieldId] or 0\n        self:clearDrought(fieldId)\n        if debug then\n            csLog(string.format(\n                "Field %d: crop changed', '        local prevStress = self.fieldStress[fieldId] or 0\n        self.fieldStress[fieldId] = 0\n        if debug then\n            csLog(string.format(\n                "Field %d: crop changed', 1)]),
    ('P2', 'no crop does not clear the sums', 'CSM', [('        if (self.fieldStress[fieldId] or 0) > 0 or self.sumTp[fieldId] ~= nil or self.forced[fieldId] then\n            self:clearDrought(fieldId)', '        if (self.fieldStress[fieldId] or 0) > 0 or self.sumTp[fieldId] ~= nil or self.forced[fieldId] then\n            self.fieldStress[fieldId] = 0', 1)]),
    ('P3', 'forced flag kept across a reset', 'CSM', [('    self.sumD[fieldId] = nil\n    self.forced[fieldId] = nil\nend', '    self.sumD[fieldId] = nil\nend', 1)]),
    ('P4', 'rice takes a part D loss', 'CSM', [('    if ky <= 0 then\n        -- A crop', '    if false then\n        -- A crop', 1)]),
    ('P5', 'restore ignores the saved sums', 'SLH', [('        stressModifier.sumTp[fieldId] = (tp > 0) and tp or nil\n        stressModifier.sumD[fieldId] = (d > 0) and d or nil\n        return false', '        return false', 1)]),
    ('P6', 'no seed for a millimetre save from before part D', 'SLH', [('    if not mmSave or stress <= 0 then return false end', '    if true then return false end', 1)]),
    ('P7', 'seed with no stress dilutes the next window', 'SLH', [('    if not mmSave or stress <= 0 then return false end', '    if not mmSave then return false end', 1)]),
    ('P8', "the old 50 mm seed window", 'SLH', [('    local floor = CropStressModifier ~= nil and CropStressModifier.TP_FLOOR_MM or 100\n    local loss', '    local floor = 50\n    local loss', 1)]),
    ('P9', 'old-water-model reset keeps the sums', 'MGR', [('            if type(sm.clearDrought) == "function" then', '            if false then', 1)]),
    ('P10', 'growth mode never read', 'CSM', [('    return ok and mode == GrowthMode.DISABLED', '    return false', 1)]),
    ('P11', 'in-window alert not shown', 'CON', [('            if rank > lastRank and not CropStressModifier.isGrowthDisabled() then', '            if false then', 1)]),
    ('P12', 'band crossing not silenced in the window', 'CON', [('    if self:windowAlert(fieldId, current) ~= nil then return end\n', '', 1)]),
    ('P13', 'CRITICAL at Ks 0.25', 'CSM', [('CropStressModifier.KS_CRITICAL = 0.5', 'CropStressModifier.KS_CRITICAL = 0.25', 1)]),
    ('P14', 'display threshold ignores the alias', 'CSM', [('        key = CropStressModifier.CROP_WINDOW_ALIASES[key] or key\n', '', 1)]),
    ('P15', 'shortfall not clamped (Ta above Tp counts negative)', 'CSM', [('    local short = math.max(0, tp - math.max(0, ta))', '    local short = tp - ta', 1)]),
    # review fixes (2026-12-07)
    ('R1', 'in-window alert repeats every cooldown', 'CON', [('            if rank > lastRank and not CropStressModifier.isGrowthDisabled() then', '            if rank > 0 and not CropStressModifier.isGrowthDisabled() then', 1)]),
    ('R2', 'in-window alert while growth is disabled', 'CON', [('            if rank > lastRank and not CropStressModifier.isGrowthDisabled() then', '            if rank > lastRank then', 1)]),
    ('R3', "the seed reads only the rows' surface", 'SLH', [('    local mmSave = self:getLoadedWaterModel() == SaveLoadHandler.WATER_MODEL\n', '    local mmSave = (self._staged or {})[source] ~= nil and self._staged[source].waterModel == SaveLoadHandler.WATER_MODEL\n', 1)]),
    ('R4', 'the mower cut-off reads the stress scale (cap 0.75 moves it)', 'CSM', [('    if sm:getLoss(fieldId) <= CropStressModifier.LOSS_CUT_MIN then', '    if stress <= 0.01 then', 1)]),
    ('R5', 'a loss seeded onto rice is kept', 'CSM', [('        if self.sumTp[fieldId] ~= nil or self.sumD[fieldId] ~= nil or (self.fieldStress[fieldId] or 0) > 0 then\n            self:clearDrought(fieldId)\n        end\n        return\n', '        return\n', 1)]),
]


def read(path):
    with io.open(path, "r", encoding="utf-8", newline="") as fh:
        return fh.read()


def write(path, s):
    with io.open(path, "w", encoding="utf-8", newline="") as fh:
        fh.write(s)


def digest(path):
    return hashlib.sha256(read(path).encode("utf-8")).hexdigest()[:12]


SUITE_RE = re.compile(r"(PASS|FAIL) - (\d+) assertions passed, (\d+) failed across (\d+) files")


def run_bar():
    """(passed, failed, crashed, tail) for the whole suite. A Lua error in any file is a crash."""
    proc = subprocess.run(["node", "run-tests.mjs"] + SELECT, cwd=HERE, capture_output=True, text=True)
    out = re.sub(r"\x1b\[[0-9;]*m", "", (proc.stdout or "") + (proc.stderr or ""))
    m = SUITE_RE.search(out)
    crashed = "Lua error while loading/running" in out
    if not m:
        return None, None, crashed, out.strip()[-600:]
    first = ""
    for line in out.splitlines():
        if line.startswith("\u2717") or "FAIL " in line:
            first = line.strip()[:110]
            break
    return int(m.group(2)), int(m.group(3)), crashed, first or m.group(0)


def apply(src, edits):
    for needle, repl, count in edits:
        n = src.count(needle)
        if n != count:
            crlf = needle.replace("\n", "\r\n")
            if src.count(crlf) != count:
                return None, "needle found %d time(s), expected %d: %r" % (n, count, needle[:60])
            needle, repl = crlf, repl.replace("\n", "\r\n")
        src = src.replace(needle, repl, count)
    return src, ""


def main(argv):
    if "--list" in argv:
        print(" ".join(m[0] for m in MUTATIONS))
        return 0
    only = None
    if "--only" in argv:
        only = set(argv[argv.index("--only") + 1].split(","))
        unknown = only - {m[0] for m in MUTATIONS}
        if unknown:
            print("ABORT: unknown mutant id(s): %s" % ", ".join(sorted(unknown)))
            return 1
    files = sorted(set(FILES.values()))
    stale = [f + ".bak" for f in files if os.path.exists(f + ".bak")]
    if stale:
        print("ABORT: a stale backup exists (an earlier run was killed mid-mutant): %s\n"
              "Restore the source from it (or from git) and delete it first." % ", ".join(stale))
        return 1
    base = {f: digest(f) for f in files}
    p, f, crashed, tail = run_bar()
    if p is None or crashed or f != 0 or p == 0:
        print("ABORT: the bar is not green before mutating.\n" + tail)
        return 1
    print("baseline        : %d passed, %d failed\n" % (p, f))

    killed, survived, unapplied = 0, [], []
    for mid, name, key, edits in MUTATIONS:
        if only is not None and mid not in only:
            continue
        label = "%s %s" % (mid, name)
        path = FILES[key]
        base_src = read(path)
        mutated, why = apply(base_src, edits)
        if mutated is None or mutated == base_src:
            unapplied.append(label)
            print("  %-48s MUTATION DID NOT APPLY (%s)" % (label, why or "no change"))
            continue
        shutil.copyfile(path, path + ".bak")
        try:
            write(path, mutated)
            mp, mf, mcrash, mtail = run_bar()
        finally:
            shutil.copyfile(path + ".bak", path)
            os.remove(path + ".bak")
        if mf is None:
            print("  %-48s DID NOT RUN\n%s" % (label, mtail))
            survived.append(label)
        elif mcrash:
            killed += 1
            print("  %-48s KILLED (the bar crashed: %s)" % (label, mtail))
        elif mf > 0:
            killed += 1
            print("  %-48s KILLED (%d red: %s)" % (label, mf, mtail))
        else:
            survived.append(label)
            print("  %-48s SURVIVED" % label)

    if any(digest(f) != base[f] for f in files):
        print("\nRESULT: restore FAILED, a file is not byte-identical.")
        return 1
    p2, f2, c2, _ = run_bar()
    print("\nafter restore   : %d passed, %d failed (sources byte-identical)" % (p2, f2))
    if c2 or f2 != 0 or p2 != p:
        print("RESULT: the bar is not green again after restore.")
        return 1
    if unapplied or survived:
        print("RESULT: %d killed, %d SURVIVED, %d unapplied.%s%s" % (
            killed, len(survived), len(unapplied),
            (" Survived: " + "; ".join(survived) + ".") if survived else "",
            (" Not applied (a red result would be unattributable): " + "; ".join(unapplied) + ".") if unapplied else ""))
        return 1
    print("RESULT: %d killed, 0 survived, 0 unapplied." % killed)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
