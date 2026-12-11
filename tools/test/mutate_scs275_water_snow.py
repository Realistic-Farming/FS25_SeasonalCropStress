#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Water model part C (snow, melt, frozen ground, #275). Does the bar catch the wrong builds?

Each plausible wrong build of part C (a flow without the month factor, melt per game hour,
frost stepped by Euler, no snow insulation, frozen ground ignored by part B, an irrigation
path not gated, a pack not saved, a client that computes, ...) must send the suite RED.
Same harness as mutate_scs274_water_ks.py.

Run from tools/test:  python3 mutate_scs275_water_snow.py   (--list prints the ids; --only C1,C3 runs some)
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
    "WW": os.path.join(ROOT, "src", "WinterWater.lua"),
    "SMS": os.path.join(ROOT, "src", "SoilMoistureSystem.lua"),
    "SLH": os.path.join(ROOT, "src", "SaveLoadHandler.lua"),
    "WI": os.path.join(ROOT, "src", "WeatherIntegration.lua"),
    "MGR": os.path.join(ROOT, "src", "CropStressManager.lua"),
    "EV": os.path.join(ROOT, "src", "events", "CropStressWinterStateEvent.lua"),
    "HUD": os.path.join(ROOT, "src", "HUDOverlay.lua"),
}

MUTATIONS = [
    ('C1', 'snow water not x f', 'WW', [('WinterWater.SNOW_MM_PER_REAL_HOUR * snowScale * math.max(0, realHours)', 'WinterWater.SNOW_MM_PER_REAL_HOUR * snowScale', 1)]),
    ('C2', 'melt per game hour instead of per real hour', 'WW', [('WinterWater.MELT_MM_PER_C_DAY / 24 * tempC * realHours)', 'WinterWater.MELT_MM_PER_C_DAY / 24 * tempC)', 1)]),
    ('C3', 'a sleep melts on the held reading, not the day curve', 'WW', [('temp = WinterWater.dayCurveTemp(lo, hi, (abs + 0.5) % 24)', 'temp = wi.currentTemp', 1)]),
    ('C4', 'frost stepped by Euler', 'WW', [('local f = self.frostIndex * keep - drive * (1 - keep) / k', 'local f = self.frostIndex + (-k * self.frostIndex - drive) * realHours / 24', 1)]),
    ('C5', 'no frost cap', 'WW', [('math.min(WinterWater.FROST_CAP, f))\nend\n\n--- Pack', 'f)\nend\n\n--- Pack', 1)]),
    ('C6', 'snow insulation ignored', 'WW', [('local drive = tempC * math.exp(-WinterWater.FROST_INSULATION_PER_MM * self.snowWaterMm)', 'local drive = tempC', 1)]),
    ('C7', 'insulation 10 times too weak', 'WW', [('WinterWater.FROST_INSULATION_PER_MM = 0.4 * 0.57 / 4.5', 'WinterWater.FROST_INSULATION_PER_MM = 0.04 * 0.57 / 4.5', 1)]),
    ('C8', 'mild snow kept as snow', 'WW', [('    if tempC > WinterWater.RAIN_ABOVE_C then return mm end\n', '', 1)]),
    ('C9', 'no pack loss', 'WW', [('self.snowWaterMm = math.max(0, self.snowWaterMm - loss)', 'self.snowWaterMm = self.snowWaterMm', 1)]),
    ('C10', 'every sleep hour is the starting slot', 'WW', [('if slot ~= nil then scale = slot.scale else scale = (stats ~= nil and stats.scaleMean) or 0 end', 'scale = wi.snowScale or 0', 1)]),
    ('C11', 'forecast cache not kept (live slots only)', 'WW', [('slotAt(self.forecastCache, abs + 0.5) or slotAt(live, abs + 0.5)', 'slotAt(live, abs + 0.5)', 1)]),
    ('C12', 'no season share without a forecast', 'WW', [('else scale = (stats ~= nil and stats.scaleMean) or 0 end', 'else scale = 0 end', 1)]),
    ('C13', 'C inside hourlyUpdate (heat simulation melts)', 'SMS', [('    local winter = self.winterTick or SoilMoistureSystem.NO_WINTER\n', '    local winter = self.winterTick or (self.manager.winterWater and self.manager.winterWater:tick(weather, hours, f)) or SoilMoistureSystem.NO_WINTER\n', 1)]),
    ('C14', 'frozen not passed to part B', 'WW', [('frozen = shutShare > 1 - 1e-9 }', 'frozen = false }', 1)]),
    ('C15', 'snow cover not passed to part B', 'WW', [('snowCover = coveredHours * 2 > hours,', 'snowCover = false,', 1)]),
    ('C16', 'melt not passed to part B', 'WW', [('meltMm = openMeltMm,', 'meltMm = 0,', 1)]),
    ('C17', 'mild snow not passed to part B', 'SMS', [('rainMm = rainMm - shutRainMm + math.max(0, tonumber(winter.rainMm) or 0)', 'rainMm = rainMm - shutRainMm', 1)]),
    ('C18', 'irrigation not gated when frozen', 'SMS', [('    if self:_isGroundShut() then\n', '    if false then\n', 1)]),
    ('C19', 'gate stays on with SCS switched off', 'SMS', [('    if mgr.settings ~= nil and mgr.settings.enabled == false then return false end\n', '', 1)]),
    ('C20', 'gated write refused', 'SMS', [('            self:_countFrozenRunoff(fieldId, total)\n            return true', '            self:_countFrozenRunoff(fieldId, total)\n            return false', 1)]),
    ('C21', 'gated runoff not counted', 'SMS', [('    self.frozenRunoff[fieldId] = (self.frozenRunoff[fieldId] or 0) + gainMm', '    local _ = (self.frozenRunoff[fieldId] or 0) + gainMm', 1)]),
    ('C22', 'pack not saved to the XML', 'SLH', [('            setFloat(root .. "#snowWaterMm", winter.snowWaterMm)\n', '', 1)]),
    ('C23', 'frost not in the ledger', 'SLH', [('out.snowWaterMm, out.frostIndex = winter.snowWaterMm, winter.frostIndex', 'out.snowWaterMm = winter.snowWaterMm', 1)]),
    ('L1', 'cells level on frozen ground', 'SMS', [('local frac = shut and 0 or SoilMoistureSystem.settleFraction(days)', 'local frac = SoilMoistureSystem.settleFraction(days)', 1)]),
    ('L2', 'map drains on frozen ground', 'SMS', [('local drained = not shut and self:_drainFieldOnMap(fieldId, days)', 'local drained = self:_drainFieldOnMap(fieldId, days)', 1)]),
    ('L3', 'cells never level', 'SMS', [('local frac = shut and 0 or SoilMoistureSystem.settleFraction(days)', 'local frac = 0', 1)]),
    ('L4', 'map never drains', 'SMS', [('local drained = not shut and self:_drainFieldOnMap(fieldId, days)', 'local drained = false', 1)]),
    ('C24', 'loaded state not applied', 'SLH', [('        self.manager.winterWater:restore(source', '        local _ = (source', 1)]),
    ('C25', 'part A reset keeps the pack', 'MGR', [('    if self.winterWater ~= nil then self.winterWater:reset() end\n', '', 1)]),
    ('C26', 'stale getter when switched off', 'MGR', [('if w == nil or self.settings == nil or not self.settings.enabled then return nil end', 'if w == nil then return nil end', 1)]),
    ('C27', 'getter before the first live tick', 'MGR', [('if w == nil or (g_server ~= nil and not w.live) then return nil end', 'if w == nil then return nil end', 1)]),
    ('C28', 'getter stays live after a switched-off tick', 'MGR', [('        if self.winterWater ~= nil then self.winterWater.live = false end\n', '', 1)]),
    ('C29', 'never published', 'MGR', [('            self.winterWater:publish()\n        end\n', '        end\n', 1)]),
    ('C30', 'publish every tick', 'WW', [('    if last ~= nil\n', '    if false\n', 1)]),
    ('C31', 'flag flip not published', 'WW', [('       and now.frozen == last.frozen then', '       then', 1)]),
    ('C32', 'HUD pack crossing not published', 'WW', [('       and (now.pack > cover) == (last.pack > cover)\n', '', 1)]),
    ('C33', 'nothing sent at join', 'MGR', [('        connection:sendEvent(self.winterWater:newStateEvent())\n', '', 1)]),
    ('C34', 'client ignores the frozen flag', 'EV', [('applyNetState(self.snowWaterMm, self.meltMm, self.frozen)', 'applyNetState(self.snowWaterMm, self.meltMm, false)', 1)]),
    ('C35', 'client runs the model', 'MGR', [('    if g_server ~= nil then\n        -- Part C: snow', '    do\n        -- Part C: snow', 1)]),
    ('C36', 'no-snow line logged every tick', 'WW', [('    if self.noSnowLogged ~= nil then return end\n', '', 1)]),
    ('C37', 'forecast: no snow water', 'WI', [('inMm = inMm + melt + (stats ~= nil and stats.rainMm or 0) * realHours', 'inMm = inMm', 1)]),
    ('C38', 'forecast: frozen ignored', 'WI', [('local frozen = winter ~= nil and winter:isFrozen()', 'local frozen = false', 1)]),
    ('C39', 'HUD draws no winter line', 'HUD', [('            renderText(px + pad, py + panelH + pad * 0.6 + (#winterLines - i) * lineH, th, line)\n', '', 1)]),
    ('R1', "a skip takes the last hour's frozen state", 'WW', [('        if self.frostIndex > WinterWater.FROZEN_ABOVE then\n            shut = shut + 1\n', '        if false then\n            shut = shut + 1\n', 1)]),
    ('R2', 'slot temperatures ignored', 'WW', [('lo, hi = slot.tMin, slot.tMax end', 'lo, hi = tMin, tMax end', 1)]),
    ('R3', 'rain counted on forecast snow hours', 'SMS', [('    rainMm = rainMm * math.max(0, math.min(1, tonumber(winter.rainShare) or 1))\n', '', 1)]),
    ('R4', 'partly frozen span lets rain in', 'SMS', [('    local shutRainMm = rainMm * shutShare\n', '    local shutRainMm = 0\n', 1)]),
    ('R5', "frozen hours' water not counted as runoff", 'SMS', [('runoffMm = runoffMm + shutFieldMm + (self.frozenRunoff[fieldId] or 0)', 'runoffMm = runoffMm + (self.frozenRunoff[fieldId] or 0)', 1)]),
    ('R6', 'invented rain on a season without rain slots', 'WI', [('        rainPerRainHour = 0   -- a season with no rain slots rains no water\n', '', 1)]),
    ('R7', 'a light snow slot counts as a fraction of a snow hour', 'WW', [('                if scale > 0 then snowHours = snowHours + 1 end', '                snowHours = snowHours + math.min(1, scale)', 1)]),
    ('R8', "a sleep reads the temperature at the hour's start", 'WW', [('(abs + 0.5) % 24)', 'abs % 24)', 1)]),
    ('R9', 'the gate shuts before the first live tick', 'SMS', [('    if g_server ~= nil and not mgr.winterWater.live then return false end\n', '', 1)]),
    ('R10', 'the part A reset keeps the gate runoff', 'MGR', [('    soil.frozenRunoff = {}\n', '', 1)]),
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
