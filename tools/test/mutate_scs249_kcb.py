#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""SCS-249 crop water use: FAO-56 Kcb scales only the transpiration share: does the bar catch the wrong fixes?

29 mutants, each a plausible wrong version, and each must send SCS-249-crop_water_use_spec_test.lua RED:

  M1  transpiration share without Kcb (the old line)            fallow and maize lose the same water
  M2  Kcb scales the soil-evaporation share too                 stubble loses less than the full soil share
  M3  SCS-020 growth feedback dropped                           the growth feedback no longer sits on top
  M4  no crop gives 1.0, not 0                                  a fallow field dries as if it had a crop
  M5  an unreadable index counts as fallow                      nil index must keep 1.0
  M6  the preparable state is not the ripe state                potato curve runs to state 9
  M7  harvest-ready and preparable states not given finish      ripe states drop to 0
  M17  the topped crop is ripe too (harvest range always ripe)  a topped potato keeps Kcb end
  M18  an unread field state counts as fallow                   isValid false with index 0 gives 0
  M19  the forecast ignores Kcb                                 the forecast no longer matches the hourly loss
  M20  the forecast scales the soil share too (factor = Kcb)    a fallow forecast must keep (1 - SHARE) * E
  M21  the late season falls toward ini                         soybean 6 and sugar beet 7 fall toward finish
  M22  the LAST harvest-ready state is the ripe state           spinach (6 and 7 harvest-ready)
  M23  winterwheat alias dropped                                a winterWheat fruit type misses the table
  M24  sugar beet finish 0.90 (irrigated late season)           the table value 0.50
  M25  rice ini 0.15 (the dry field-crop value)                 the Table 17 rice value 1.00
  M8  states after ripe give finish, not 0                      dead and stubble still transpire
  M9  progress divides by ripe, not ripe - 1                    every curve point moves
  M10  development rises from p = 0                             development values change
  M11  no late-season fall                                      wheat keeps mid until ripe
  M12  name not lower-cased                                     MAIZE from the engine misses the table
  M13  aliases ignored                                          SILAGEMAIZE and winterWheat miss the table
  M14  a throwing fruit manager is not caught                   the hourly tick errors
  M15  growth state 0 is not refused                            state 0 gives ini, not 1.0
  M16  maize finish 0.50 (harvested wet)                        the table value for field-dried grain
  M26  Kcb reads the held field.fieldState (#256)               a player's field keeps the stage of the load
  M27  an unreadable live point falls back to the held state    a failed read takes the stale crop
  M28  the stage comes from the held state                      crop live, stage stale
  M29  the live read is used only without a FieldState class    in game the held state is read

M1 to M3 change the wiring in SoilMoistureSystem:hourlyUpdate, M19 and M20 the wiring in
the forecast. M4 to M18 and M21 to M29 change CropCoefficient: the no-crop rule, the fallback to 1.0,
the ripe state, the FAO-56 curve, the names, three table values and the live crop read (#256). The bar drives
hourlyUpdate end to end for the wiring, and CropCoefficient.forState for the curve.

Selection: run-tests.mjs (the whole suite). A stale .bak next to a source means an earlier run was
killed mid-mutant; the script refuses to start until it is restored by hand.

Every edit asserts it LANDED by exact occurrence count. Restore is proved by sha256.
A mutation that fails to apply is listed as unapplied (never as a survivor) and the
run goes on. A bar that crashes (a Lua error) counts as red, and its line is printed.

Run from tools/test:  python3 mutate_scs249_kcb.py   (--list prints the ids; --only M1,M3 runs some)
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
BAR = 'SCS-249-crop_water_use_spec_test.lua'
SELECT = []
BAR_RE = re.compile(re.escape(BAR) + r"([^\n(]*)\((\d+) passed, (\d+) failed")
FILES = {
    "KCB": os.path.join(ROOT, *['src', 'CropCoefficient.lua']),
    "SMS": os.path.join(ROOT, *['src', 'SoilMoistureSystem.lua']),
    "WI": os.path.join(ROOT, *['src', 'WeatherIntegration.lua']),
}

# (id, what it does, file key, [(needle, replacement, exact count), ...])
MUTATIONS = [
    ('M1', 'transpiration share without Kcb (the old line)', 'SMS',
     [('        local transpShare   = evapPerHour * SoilMoistureSystem.TRANSPIRATION_SHARE * kcb * hours\n', '        local transpShare   = evapPerHour * SoilMoistureSystem.TRANSPIRATION_SHARE * hours\n', 1)]),
    ('M2', 'Kcb scales the soil-evaporation share too', 'SMS',
     [('        local soilEvapShare = evapPerHour * (1 - SoilMoistureSystem.TRANSPIRATION_SHARE) * hours\n', '        local soilEvapShare = evapPerHour * (1 - SoilMoistureSystem.TRANSPIRATION_SHARE) * kcb * hours\n', 1)]),
    ('M3', 'SCS-020 growth feedback dropped', 'SMS',
     [('        local evapLoss = soilEvapShare + transpShare * growthEvapMod\n', '        local evapLoss = soilEvapShare + transpShare\n', 1)]),
    ('M4', 'no crop gives 1.0, not 0', 'KCB',
     [('    if fti == 0 then return 0.0 end\n', '    if fti == 0 then return 1.0 end\n', 1)]),
    ('M5', 'an unreadable index counts as fallow', 'KCB',
     [('    if not okRead or fti == nil then return 1.0 end\n', '    if not okRead then return 1.0 end\n    if fti == nil then return 0.0 end\n', 1)]),
    ('M6', 'the preparable state is not the ripe state', 'KCB',
     [('    if type(prep) == "number" and prep >= 2 and prep < ripe then ripe = prep end\n', '', 1)]),
    ('M7', 'harvest-ready and preparable states not given finish', 'KCB',
     [('    if inRange(growthState, ripeLo, ripeHi) then\n', '    if false and inRange(growthState, ripeLo, ripeHi) then\n', 1)]),
    ('M17', 'the topped crop is ripe too (harvest range always ripe)', 'KCB',
     [('    if ripe ~= ripeLo then\n', '    if false then\n', 1)]),
    ('M18', 'an unread field state counts as fallow', 'KCB',
     [('    if type(fs) ~= "table" or fs.isValid == false then return nil end\n', '    if type(fs) ~= "table" then return nil end\n', 1)]),
    ('M19', 'the forecast ignores Kcb', 'WI',
     [('            * cropWaterFactor\n', '', 1)]),
    ('M20', 'the forecast scales the soil share too (factor = Kcb)', 'WI',
     [('        cropWaterFactor = (1 - share) + share * kcb\n', '        cropWaterFactor = kcb\n', 1)]),
    ('M21', 'the late season falls toward ini', 'KCB',
     [('    return row.mid + (row.finish - row.mid) * (p - midEnd) / (1 - midEnd)\n', '    return row.mid + (row.ini - row.mid) * (p - midEnd) / (1 - midEnd)\n', 1)]),
    ('M22', 'the LAST harvest-ready state is the ripe state', 'KCB',
     [('    local ripe = desc.minHarvestingGrowthState\n', '    local ripe = desc.maxHarvestingGrowthState\n', 1)]),
    ('M23', 'winterwheat alias dropped', 'KCB',
     [('    winterwheat  = "wheat",\n', '', 1)]),
    ('M24', 'sugar beet finish 0.90 (irrigated late season)', 'KCB',
     [('    sugarbeet     = { ini = 0.15, mid = 1.15, finish = 0.50 },\n', '    sugarbeet     = { ini = 0.15, mid = 1.15, finish = 0.90 },\n', 1)]),
    ('M25', 'rice ini 0.15 (the dry field-crop value)', 'KCB',
     [('    rice          = { ini = 1.00, mid = 1.15, finish = 0.55 },\n', '    rice          = { ini = 0.15, mid = 1.15, finish = 0.55 },\n', 1)]),
    ('M8', 'states after ripe give finish, not 0', 'KCB',
     [('    if growthState >= ripe then return 0.0 end\n', '    if growthState >= ripe then return CropCoefficient.getRow(name).finish end\n', 1)]),
    ('M9', 'progress divides by ripe, not ripe - 1', 'KCB',
     [('    local p = (growthState - 1) / (ripe - 1)\n', '    local p = (growthState - 1) / ripe\n', 1)]),
    ('M10', 'development rises from p = 0', 'KCB',
     [('        return row.ini + (row.mid - row.ini) * (p - iniEnd) / (devEnd - iniEnd)\n', '        return row.ini + (row.mid - row.ini) * p / devEnd\n', 1)]),
    ('M11', 'no late-season fall', 'KCB',
     [('    return row.mid + (row.finish - row.mid) * (p - midEnd) / (1 - midEnd)\n', '    return row.mid\n', 1)]),
    ('M12', 'name not lower-cased', 'KCB',
     [('    local key = name:lower()\n', '    local key = name\n', 1)]),
    ('M13', 'aliases ignored', 'KCB',
     [('    return t[key] or t[CropCoefficient.ALIASES[key] or ""]\n', '    return t[key]\n', 1)]),
    ('M14', 'a throwing fruit manager is not caught', 'KCB',
     [('    local ok, kcb = pcall(function()\n', '    local ok, kcb = true, (function()\n', 1), ('    end)\n    if not ok', '    end)()\n    if not ok', 1)]),
    ('M15', 'growth state 0 is not refused', 'KCB',
     [('    if ripe == nil or type(growthState) ~= "number" or growthState < 1 then return 1.0 end\n', '    if ripe == nil or type(growthState) ~= "number" then return 1.0 end\n', 1)]),
    ('M16', 'maize finish 0.50 (harvested wet)', 'KCB',
     [('    maize         = { ini = 0.15, mid = 1.15, finish = 0.15 },\n', '    maize         = { ini = 0.15, mid = 1.15, finish = 0.50 },\n', 1)]),
    ('M26', 'Kcb reads the held field.fieldState (#256)', 'KCB',
     [('        return reader(field)\n', '        local held = field.fieldState or {}\n        return held.fruitTypeIndex, held.growthState\n', 1)]),
    ('M27', 'an unreadable live point falls back to the held state', 'KCB',
     [('        return reader(field)\n', '        local a, b = reader(field)\n        if a == nil and field.fieldState then return field.fieldState.fruitTypeIndex, field.fieldState.growthState end\n        return a, b\n', 1)]),
    ('M28', 'the stage comes from the held state', 'KCB',
     [('return CropCoefficient.forState(desc.name, desc, growthState)', 'return CropCoefficient.forState(desc.name, desc, field.fieldState and field.fieldState.growthState)', 1)]),
    ('M29', 'the live read is used only without a FieldState class', 'KCB',
     [('if type(reader) == "function" and FieldState ~= nil\n', 'if type(reader) == "function" and FieldState == nil\n', 1)]),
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
