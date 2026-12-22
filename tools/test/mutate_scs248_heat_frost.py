#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""#248 heat and frost stress: does the bar catch the wrong fixes?

57 mutants, each a plausible wrong version, and each must send SCS-248-heat_frost_stress_spec_test.lua RED:

  M1  heat wet factor inverted                                    heat on wet ground is not halved
  M2  heat ignores the flowering span                             heat builds at any stage
  M3  frost needs no run of cold hours                            the first cold hour costs yield
  M4  frost threshold strict                                      a temperature exactly at the threshold is missed
  M5  catch-up tick multiplies heat by elapsed hours              a skip guesses the unseen hours
  M6  catch-up tick keeps the cold run                            a skip joins two cold readings
  M7  keep factor adds the losses                                 losses add instead of multiply
  M8  harvest hook still skips a field with no drought stress     heat alone never reaches the harvest
  M9  harvest hook applies drought only                           the harvest ignores heat and frost
  M10  getMeasuredTemp ignores the placeholder flag               15 C is read as a measurement
  M11  the 15.0 fallback is not flagged                           no reading looks like a reading
  M12  update never clears the placeholder flag                   real readings are dropped
  M13  hourlyUpdate does not run the temperature path             the temperature path never runs (see also #254)
  M14  an hour with no reading keeps the cold run                 two readings around a gap join
  M15  a crop change keeps heat and frost                         the last crop's heat carries over
  M16  career XML does not write heat                             heat is lost on save
  M17  an old save keeps a stale heat value                       load does not clear heat
  M18  ledger mirror drops heat                                   a StateLedger save loses heat
  M19  a reversed span resolves                                   first after last is accepted
  M20  resolveAll keeps a partial list                            an unknown name drops one span, not the crop
  M21  initialize keeps the old map's spans                       a new mission reads stale state numbers
  M22  aliases ignored for the stage table                        WINTERWHEAT gets no heat or frost
  M23  heat is a step at onset for every group                    the 30-34 C ramp is lost
  M24  rateMultiplier not applied                                 difficulty does not scale heat or frost
  M25  wheat greenBig2 frost at -1 C (not the coarse-state rule)  heading wheat pays at -1.9 C
  M26  getStress folds in heat                                    getStress is no longer moisture-only
  M27  manager getYieldKeepFactor stays drought only              cross-mod readers miss heat and frost
  M28  manager getHeatStress ignores the switch                   a switched-off SCS still reports heat
  M29  maize heat span is greenBig                                maize heat lands one stage early
  M30  barley heat on greenBig too (coarse state)                 barley jointing gets flowering heat
  M31  harvest hook applies drought twice                         drought counts once in the keep factor and again in the hook
  M32  harvest skip ignores frost                                 a frost-only field loses no yield
  M33  frost cap removed                                          frost stress passes 1.0
  M34  a RealisticWeather reading is marked as a placeholder      RW players get no heat or frost
  M35  wheat tillering at -12 C                                   a K-State threshold drifts down
  M36  wheat tillering at -10 C                                   a K-State threshold drifts up
  M37  barley heading at -1 C                                     barley greenBig2 ignores the coarse-state rule
  M38  barley greenBig at -1 C, severe (the old table)            a -1 C night costs Salem barley at jointing
  M39  maize lethal span starts at greenMiddle                    young maize pays the lethal rate
  M40  maize lethal span starts at harvestReadyGreen              greenBig maize takes no lethal frost
  M41  barley tillering span stops at greenSmall2                 barley greenMiddle takes no frost
  M42  no Max Yield Loss clamp on the combined loss               the setting is no longer a maximum
  M43  init event does not apply heat and frost on the client     a client shows drought only
  M44  NetworkSync client ignores the heat and frost block        a NetworkSync client shows drought only
  M45  NetworkSync write omits heat and frost                     the server never sends them
  M46  hourly push event omits heat and frost                     the broadcast carries drought only
  M47  join event omits heat and frost                            a joining client starts with drought only
  M48  a host 0 does not clear the client value                   a stale client heat stays
  M49  heat and frost read the held field.fieldState (#256)       a player's field keeps the stage of the load
  M50  an unreadable point reads as the held state               a failed live read falls back to the stale crop
  M51  the temperature path reads the stage from the held state  crop live, stage stale
  M52  the restart reset leaves heat and frost                    a new crop sown on the stubble keeps the last crop's heat and frost
  M53  the ownership gate returns before the crop tracking        NPC land never clears heat and frost (R-99)
  M54  the harvest keep takes drought on land that is not owned   the screen and the harvest disagree on NPC land
  M55  drought is published on land that is not owned                  the gate is dropped
  M56  a held drought value on unowned land is not cleared        a sold field keeps its drought
  M57  a field that is not owned loses heat and frost with drought  land sold clears the wrong values

Each mutant is a plausible wrong version of the feature: a gate dropped, a threshold off
by one comparison, a catch-up tick that guesses, a save or sync path that drops a value,
a reader that still sees drought only. The whole suite runs for each mutant, but a
mutant counts as KILLED only when the bar file (SCS-248-heat_frost_stress_spec_test.lua)
goes red. Failures in other files are not counted.

Selection: run-tests.mjs (the whole suite). A stale .bak next to a source means an earlier run was
killed mid-mutant; the script refuses to start until it is restored by hand.

Every edit asserts it LANDED by exact occurrence count. Restore is proved by sha256.
A mutation that fails to apply is reported as unapplied (never as a survivor) and the
run goes on. A bar that crashes (a Lua error) counts as red, and its line is printed.

Run from tools/test:  python3 mutate_scs248_heat_frost.py   (--list prints the ids; --only M1,M3 runs some)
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
BAR = 'SCS-248-heat_frost_stress_spec_test.lua'
SELECT = []
BAR_RE = re.compile(re.escape(BAR) + r"([^\n(]*)\((\d+) passed, (\d+) failed")
FILES = {
    "EV": os.path.join(ROOT, *['src', 'events', 'CropStressMoistureInitEvent.lua']),
    "NSB": os.path.join(ROOT, *['src', 'integrations', 'CropStressNetworkSyncBridge.lua']),
    "CM": os.path.join(ROOT, *['src', 'CropStressModifier.lua']),
    "WI": os.path.join(ROOT, *['src', 'WeatherIntegration.lua']),
    "SLH": os.path.join(ROOT, *['src', 'SaveLoadHandler.lua']),
    "CSM": os.path.join(ROOT, *['src', 'CropStressManager.lua']),
    "GSS": os.path.join(ROOT, *['src', 'utils', 'GrowthStageSpans.lua']),
}

# (id, what it does, file key, [(needle, replacement, exact count), ...])
MUTATIONS = [
    ('M1', 'heat wet factor inverted', 'CM',
     [('moisture > wetLine then', 'moisture < wetLine then', 1)]),
    ('M2', 'heat ignores the flowering span', 'CM',
     [('local heatSpan = spans.heat and GrowthStageSpans.find(spans.heat, growthState) or nil', 'local heatSpan = spans.heat and spans.heat[1] or nil', 1)]),
    ('M3', 'frost needs no run of cold hours', 'CM',
     [('    if run < CropStressModifier.FROST_MIN_HOURS then return end\n', '', 1)]),
    ('M4', 'frost threshold strict', 'CM',
     [('if frostSpan == nil or tempC > frostSpan.span.threshold then', 'if frostSpan == nil or tempC >= frostSpan.span.threshold then', 1)]),
    ('M5', 'catch-up tick multiplies heat by elapsed hours', 'CM',
     [('local rate = CropStressModifier.HEAT_STRESS_RATE * intensity * rateMultiplier', 'local rate = CropStressModifier.HEAT_STRESS_RATE * intensity * rateMultiplier * (tonumber(elapsedHours) or 1)', 1)]),
    ('M6', 'catch-up tick keeps the cold run', 'CM',
     [('local run = skipped and 1 or ((self.frostHours[fieldId] or 0) + 1)', 'local run = (self.frostHours[fieldId] or 0) + 1', 1)]),
    ('M7', 'keep factor adds the losses', 'CM',
     [('    local keep = (1.0 - (droughtStress or self:getTakenDroughtStress(fieldId)) * maxLoss)\n        * (1.0 - self:getHeatStress(fieldId) * CropStressModifier.HEAT_MAX_YIELD_LOSS)\n        * (1.0 - self:getFrostStress(fieldId) * CropStressModifier.FROST_MAX_YIELD_LOSS)\n', '    local keep = 1.0 - (droughtStress or self:getTakenDroughtStress(fieldId)) * maxLoss\n        - self:getHeatStress(fieldId) * CropStressModifier.HEAT_MAX_YIELD_LOSS\n        - self:getFrostStress(fieldId) * CropStressModifier.FROST_MAX_YIELD_LOSS\n', 1)]),
    ('M8', 'harvest hook still skips a field with no drought stress', 'CM',
     [('if loss <= CropStressModifier.LOSS_CUT_MIN and heat <= 0.01 and frost <= 0.01 then', 'if loss <= CropStressModifier.LOSS_CUT_MIN then', 1)]),
    ('M9', 'harvest hook applies drought only', 'CM',
     [('local keepFactor = stressModifier:getYieldKeepFactor(fieldId, partStress)', 'local keepFactor = 1.0 - (stress * stressModifier:getMaxYieldLoss())', 1)]),
    ('M10', 'getMeasuredTemp ignores the placeholder flag', 'WI',
     [('    if self.currentTempDefaulted == true then return nil end\n', '', 1)]),
    ('M11', 'the 15.0 fallback is not flagged', 'WI',
     [('    return 15.0, true\nend', '    return 15.0\nend', 1)]),
    ('M12', 'update never clears the placeholder flag', 'WI',
     [('self.currentTempDefaulted = (tempDefaulted == true)', 'self.currentTempDefaulted = true', 1)]),
    ('M13', 'hourlyUpdate does not run the temperature path', 'CM',
     [('            self:processFieldTemperature(field, fieldId, data.moisture, tempC, hours)\n', '', 1)]),
    ('M14', 'an hour with no reading keeps the cold run', 'CM',
     [('    if type(tempC) ~= "number" or tempC ~= tempC then\n        self.frostHours[fieldId] = nil\n        return', '    if type(tempC) ~= "number" or tempC ~= tempC then\n        return', 1)]),
    ('M15', 'a crop change keeps heat and frost', 'CM',
     [('        local prevStress = self.fieldStress[fieldId] or 0\n        self:clearDrought(fieldId)\n        self:_resetTemperatureStress(fieldId)\n', '        local prevStress = self.fieldStress[fieldId] or 0\n        self:clearDrought(fieldId)\n', 1)]),
    ('M16', 'career XML does not write heat', 'SLH',
     [('                if heat  > 0 then setFloat(key .. "#heatStress",  heat)  end\n', '', 1)]),
    ('M17', 'an old save keeps a stale heat value', 'SLH',
     [('                stressModifier.heatStress[fieldId]  = heat  > 0 and heat  or nil\n', '                if heat > 0 then stressModifier.heatStress[fieldId] = heat end\n', 1)]),
    ('M18', 'ledger mirror drops heat', 'SLH',
     [('                if heat  > 0 then entry.heatStress  = heat  end\n', '', 1)]),
    ('M19', 'a reversed span resolves', 'GSS',
     [('if a == nil or b == nil or a > b then return nil end', 'if a == nil or b == nil then return nil end', 1)]),
    ('M20', 'resolveAll keeps a partial list', 'GSS',
     [('        if a == nil then return nil end\n', '        if a == nil then break end\n', 1)]),
    ('M21', "initialize keeps the old map's spans", 'CM',
     [('    CropStressModifier._tempSpanCache = {}\n    -- The mower', '    -- The mower', 1)]),
    ('M22', 'aliases ignored for the stage table', 'CM',
     [('    return stages[key] or stages[CropStressModifier.CROP_WINDOW_ALIASES[key] or ""]', '    return stages[key]', 1)]),
    ('M23', 'heat is a step at onset for every group', 'CM',
     [('    if group.severe <= group.onset then return 1 end\n', '    if true then return 1 end\n', 1)]),
    ('M24', 'rateMultiplier not applied', 'CM',
     [('    local rateMultiplier = self.rateMultiplier or 1.0\n    local skipped', '    local rateMultiplier = 1.0\n    local skipped', 1)]),
    ('M25', 'wheat greenBig2 frost at -1 C (not the coarse-state rule)', 'CM',
     [('(-2 C, moderate to severe): the most tolerant is milk.\n            { first = "greenBig2",    last = "greenBig2",    threshold = -2,', '(-2 C, moderate to severe): the most tolerant is milk.\n            { first = "greenBig2",    last = "greenBig2",    threshold = -1,', 1)]),
    ('M26', 'getStress folds in heat', 'CM',
     [('function CropStressModifier:getStress(fieldId)\n    return self.fieldStress[fieldId] or 0.0\n', 'function CropStressModifier:getStress(fieldId)\n    return (self.fieldStress[fieldId] or 0.0) + ((self.heatStress and self.heatStress[fieldId]) or 0)\n', 1)]),
    ('M27', 'manager getYieldKeepFactor stays drought only', 'CSM',
     [('    return sm:getYieldKeepFactor(fieldId, droughtStress)\nend', '    return 1.0 - sm:getStress(fieldId) * sm:getMaxYieldLoss()\nend', 1)]),
    ('M28', 'manager getHeatStress ignores the switch', 'CSM',
     [('function CropStressManager:getHeatStress(fieldId)\n    if self:isSwitchedOff() then return nil end\n', 'function CropStressManager:getHeatStress(fieldId)\n', 1)]),
    ('M29', 'maize heat span is greenBig', 'CM',
     [('heat = { first = "harvestReadyGreen", last = "harvestReadyGreen", group = "maize" }', 'heat = { first = "greenBig", last = "greenBig", group = "maize" }', 1)]),
    ('M30', 'barley heat on greenBig too (coarse state)', 'CM',
     [('covers jointing and boot, so it gets no flowering heat.\n        heat = { first = "greenBig2",', 'covers jointing and boot, so it gets no flowering heat.\n        heat = { first = "greenBig",', 1)]),
    ('M31', 'harvest hook applies drought twice', 'CM',
     [('local keepFactor = stressModifier:getYieldKeepFactor(fieldId, partStress)', 'local keepFactor = stressModifier:getYieldKeepFactor(fieldId, partStress) * (1.0 - stress * stressModifier:getMaxYieldLoss())', 1)]),
    ('M32', 'harvest skip ignores frost', 'CM',
     [('if loss <= CropStressModifier.LOSS_CUT_MIN and heat <= 0.01 and frost <= 0.01 then', 'if loss <= CropStressModifier.LOSS_CUT_MIN and heat <= 0.01 then', 1)]),
    ('M33', 'frost cap removed', 'CM',
     [('self.frostStress[fieldId] = math.min(1.0, (self.frostStress[fieldId] or 0) + add)', 'self.frostStress[fieldId] = (self.frostStress[fieldId] or 0) + add', 1)]),
    ('M34', 'a RealisticWeather reading is marked as a placeholder', 'WI',
     [('            if val ~= nil then return val end\n', '            if val ~= nil then return val, true end\n', 1)]),
    ('M35', 'wheat tillering at -12 C', 'CM',
     [('    wheat = {\n        heat = { first = "greenBig2", last = "greenBig2", group = "smallGrain" },\n        frost = {\n            { first = "greenSmall2",  last = "greenMiddle",  threshold = -11,', '    wheat = {\n        heat = { first = "greenBig2", last = "greenBig2", group = "smallGrain" },\n        frost = {\n            { first = "greenSmall2",  last = "greenMiddle",  threshold = -12,', 1)]),
    ('M36', 'wheat tillering at -10 C', 'CM',
     [('    wheat = {\n        heat = { first = "greenBig2", last = "greenBig2", group = "smallGrain" },\n        frost = {\n            { first = "greenSmall2",  last = "greenMiddle",  threshold = -11,', '    wheat = {\n        heat = { first = "greenBig2", last = "greenBig2", group = "smallGrain" },\n        frost = {\n            { first = "greenSmall2",  last = "greenMiddle",  threshold = -10,', 1)]),
    ('M37', 'barley heading at -1 C', 'CM',
     [('grain fill, milk (-2 C): the most tolerant is milk.\n            { first = "greenBig2",    last = "greenBig2",    threshold = -2,', 'grain fill, milk (-2 C): the most tolerant is milk.\n            { first = "greenBig2",    last = "greenBig2",    threshold = -1,', 1)]),
    ('M38', 'barley greenBig at -1 C, severe (the old table)', 'CM',
     [('{ first = "greenBig",     last = "greenBig",     threshold = -4,  ratePerHour = FROST_MODERATE },', '{ first = "greenBig",     last = "greenBig",     threshold = -1,  ratePerHour = FROST_SEVERE },', 1)]),
    ('M39', 'maize lethal span starts at greenMiddle', 'CM',
     [('{ first = "greenSmall",  last = "greenMiddle",        threshold = -2, ratePerHour = 0.02 },\n            { first = "greenBig",', '{ first = "greenSmall",  last = "greenSmall",         threshold = -2, ratePerHour = 0.02 },\n            { first = "greenMiddle",', 1)]),
    ('M40', 'maize lethal span starts at harvestReadyGreen', 'CM',
     [('            { first = "greenBig",    last = "harvestReadyGreen2",', '            { first = "harvestReadyGreen", last = "harvestReadyGreen2",', 1)]),
    ('M41', 'barley tillering span stops at greenSmall2', 'CM',
     [('covers jointing and boot, so it gets no flowering heat.\n        heat = { first = "greenBig2", last = "greenBig2", group = "smallGrain" },\n        frost = {\n            { first = "greenSmall2",  last = "greenMiddle",', 'covers jointing and boot, so it gets no flowering heat.\n        heat = { first = "greenBig2", last = "greenBig2", group = "smallGrain" },\n        frost = {\n            { first = "greenSmall2",  last = "greenSmall2",', 1)]),
    ('M42', 'no Max Yield Loss clamp on the combined loss', 'CM',
     [('    keep = math.max(1.0 - maxLoss, keep)\n', '', 1)]),
    ('M43', 'init event does not apply heat and frost on the client', 'EV',
     [('        if type(mgr.stressModifier.setSyncedTemperatureStress) == "function" then\n            mgr.stressModifier:setSyncedTemperatureStress(fid,', '        if false then\n            mgr.stressModifier:setSyncedTemperatureStress(fid,', 1)]),
    ('M44', 'NetworkSync client ignores the heat and frost block', 'NSB',
     [('if t ~= nil and type(mgr.stressModifier.setSyncedTemperatureStress) == "function" then', 'if false then', 1)]),
    ('M45', 'NetworkSync write omits heat and frost', 'NSB',
     [('        stressModifier and stressModifier.fieldStress or {},\n        stressModifier and stressModifier.heatStress or {},\n        stressModifier and stressModifier.frostStress or {}\n', '        stressModifier and stressModifier.fieldStress or {}\n', 1)]),
    ('M46', 'hourly push event omits heat and frost', 'CSM',
     [('        g_server:broadcastEvent(CropStressMoistureInitEvent.new(\n            self.soilSystem.fieldData,\n            self.stressModifier.fieldStress,\n            self.stressModifier.heatStress,\n            self.stressModifier.frostStress\n', '        g_server:broadcastEvent(CropStressMoistureInitEvent.new(\n            self.soilSystem.fieldData,\n            self.stressModifier.fieldStress\n', 1)]),
    ('M47', 'join event omits heat and frost', 'CSM',
     [('    local moistureEvent = CropStressMoistureInitEvent.new(\n        self.soilSystem.fieldData,\n        self.stressModifier.fieldStress,\n        self.stressModifier.heatStress,\n        self.stressModifier.frostStress\n', '    local moistureEvent = CropStressMoistureInitEvent.new(\n        self.soilSystem.fieldData,\n        self.stressModifier.fieldStress\n', 1)]),
    ('M48', 'a host 0 does not clear the client value', 'CM',
     [('        self.heatStress[fieldId] = heat > 0 and math.min(1.0, heat) or nil\n', '        if heat > 0 then self.heatStress[fieldId] = math.min(1.0, heat) end\n', 1)]),
    ('M49', 'heat and frost read the held field.fieldState (#256)', 'CM',
     [('    local fruitTypeIndex, growthState = CropStressModifier.readFieldCrop(field)\n    if fruitTypeIndex == nil or fruitTypeIndex == 0 then return end\n', '    local fs = field.fieldState or {}\n    local fruitTypeIndex, growthState = fs.fruitTypeIndex, fs.growthState\n    if fruitTypeIndex == nil or fruitTypeIndex == 0 then return end\n', 1)]),
    ('M50', 'an unreadable point reads as the held state', 'CM',
     [('    local fruitTypeIndex, growthState = CropStressModifier.readFieldCrop(field)\n    if fruitTypeIndex == nil or fruitTypeIndex == 0 then return end\n', '    local fruitTypeIndex, growthState = CropStressModifier.readFieldCrop(field)\n    if fruitTypeIndex == nil and field.fieldState then fruitTypeIndex, growthState = field.fieldState.fruitTypeIndex, field.fieldState.growthState end\n    if fruitTypeIndex == nil or fruitTypeIndex == 0 then return end\n', 1)]),
    ('M51', 'the temperature path reads the stage from the held state', 'CM',
     [('    local fruitTypeIndex, growthState = CropStressModifier.readFieldCrop(field)\n    if fruitTypeIndex == nil or fruitTypeIndex == 0 then return end\n', '    local fruitTypeIndex = CropStressModifier.readFieldCrop(field)\n    local growthState = field.fieldState and field.fieldState.growthState\n    if fruitTypeIndex == nil or fruitTypeIndex == 0 then return end\n', 1)]),
    ('M52', 'the restart reset leaves heat and frost', 'CM',
     [('        -- Heat and frost belong to the crop that was cut, like drought: the same reset.\n        self:_resetTemperatureStress(fieldId)\n', '', 1)]),
    ('M53', 'the ownership gate returns before the crop tracking', 'CM',
     [('    local debug = self.manager ~= nil and self.manager.debugMode\n    if fruitTypeIndex == 0 then\n', '    if not self:showsLoss(fieldId) then return end\n    local debug = self.manager ~= nil and self.manager.debugMode\n    if fruitTypeIndex == 0 then\n', 1)]),
    ('M54', 'the harvest keep takes drought on land that is not owned', 'CM',
     [('    if not self:showsLoss(fieldId) then\n        return 0.0\n    end\n', '', 1)]),
    ('M55', 'drought is published on land that is not owned', 'CM',
     [('    if not self:showsLoss(fieldId) then\n        self.fieldStress[fieldId] = 0\n        return\n    end\n', '', 1)]),
    ('M56', 'a held drought value on unowned land is not cleared', 'CM',
     [('    if not self:showsLoss(fieldId) then\n        self.fieldStress[fieldId] = 0\n        return\n    end\n', '    if not self:showsLoss(fieldId) then\n        return\n    end\n', 1)]),
    ('M57', 'a field that is not owned loses heat and frost with drought', 'CM',
     [('    if not self:showsLoss(fieldId) then\n        self.fieldStress[fieldId] = 0\n        return\n    end\n', '    if not self:showsLoss(fieldId) then\n        self.fieldStress[fieldId] = 0\n        self:_resetTemperatureStress(fieldId)\n        return\n    end\n', 1)]),
]


def read(path):
    with io.open(path, "r", encoding="utf-8", newline="") as fh:
        return fh.read()


def write(path, s):
    with io.open(path, "w", encoding="utf-8", newline="") as fh:
        fh.write(s)


def digest(path):
    return hashlib.sha256(read(path).encode("utf-8")).hexdigest()[:12]


def run_bar():
    """(passed, failed, crashed, tail). A Lua error on the bar line is a crash."""
    proc = subprocess.run(["node", "run-tests.mjs"] + SELECT, cwd=HERE, capture_output=True, text=True)
    out = re.sub(r"\x1b\[[0-9;]*m", "", (proc.stdout or "") + (proc.stderr or ""))
    m = BAR_RE.search(out)
    if not m:
        return None, None, False, out.strip()[-600:]
    crashed = "error" in m.group(1).lower()
    return int(m.group(2)), int(m.group(3)), crashed, m.group(0)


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
            print("  %-48s KILLED (%d red)" % (label, mf))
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
