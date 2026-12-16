#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""SCS-273 part A: the hourly path through onHourlyTick: does the bar catch the wrong fixes?

10 mutants, each a plausible wrong version, and each must send SCS-273-water_hourly_entry_test.lua RED:

  H1  f not applied                                             a game day at 30 days moves a real day of water
  H2  f applied twice (demand)                                  one game day takes f^2 days of demand
  H3  f applied twice (rain)                                    rain is 2.3 x f^2
  H4  the settings' ET multiplier kept in the water path (A-3)  hard and fast dry faster
  H5  nil window gives ET0 0                                    demand stops without a window
  H6  the fallback warns every hour                             one warning per session
  H7  drainage on game hours (the hourly path passes hours)     100 mm above FC drains on the game clock
  H8  Kcb ignored in the demand                                 maize at Kcb 1.15 takes the fallow share
  H9  cells take a uniform value delta (no mm per cell)         a cell at 0.78 does not cross FC right
  H10  debug line without W / TAW                               the debug line misses the store

Part A of the water model (#273). Criterion 23 of the spec, the probe P3 floor mutant,
and own mutants. The whole suite runs; the bar file must go red.

Selection: run-tests.mjs (the whole suite). A stale .bak next to a source means an earlier run was
killed mid-mutant; the script refuses to start until it is restored by hand.

Every edit asserts it LANDED by exact occurrence count. Restore is proved by sha256.
A mutation that fails to apply aborts rather than reporting a survivor. A bar that
crashes (a Lua error) counts as red, and its line is printed.

Run from tools/test:  python3 mutate_scs273_hourly.py   (--list prints the ids; --only M1,M3 runs some)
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
BAR = 'SCS-273-water_hourly_entry_test.lua'
SELECT = []
BAR_RE = re.compile(re.escape(BAR) + r"([^\n(]*)\((\d+) passed, (\d+) failed")
FILES = {
    "SMS": os.path.join(ROOT, *['src', 'SoilMoistureSystem.lua']),
    "WB": os.path.join(ROOT, *['src', 'WaterBalance.lua']),
    "WI": os.path.join(ROOT, *['src', 'WeatherIntegration.lua']),
}

# (id, what it does, file key, [(needle, replacement, exact count), ...])
MUTATIONS = [
    ('H1', 'f not applied', 'WB',
     [('    return WaterBalance.timeFactor(env ~= nil and env.daysPerPeriod or nil)\n', '    return 1\n', 1)]),
    ('H2', 'f applied twice (demand)', 'SMS',
     [('    local et0Mm = weather:getSpanReferenceEt(hours, f, wetHours)\n', '    local et0Mm = weather:getSpanReferenceEt(hours, f, wetHours) * f\n', 1)]),
    ('H3', 'f applied twice (rain)', 'SMS',
     [('    local rainMm = weather:getRainMm(wetHours, f)\n', '    local rainMm = weather:getRainMm(wetHours, f) * f\n', 1)]),
    ('H4', "the settings' ET multiplier kept in the water path (A-3)", 'SMS',
     [('        local demandMm = WaterBalance.cropDemandMm(et0Mm, kcb, growthEvapMod,\n            SoilMoistureSystem.TRANSPIRATION_SHARE) * sfEvapMod\n', '        local demandMm = WaterBalance.cropDemandMm(et0Mm, kcb, growthEvapMod,\n            SoilMoistureSystem.TRANSPIRATION_SHARE) * sfEvapMod\n            * ((self.manager and self.manager.settings and self.manager.settings.difficulty == "hard") and 1.4 or 1.0)\n', 1)]),
    ('H5', 'nil window gives ET0 0', 'WI',
     [('    if not self._windowWarned then\n', '    do self.tempWindowMin, self.tempWindowMax, self.tempWindowSource = 0, 0, "NONE"; return end\n    if not self._windowWarned then\n', 1)]),
    ('H6', 'the fallback warns every hour', 'WI',
     [('        self._windowWarned = true\n', '', 1)]),
    ('H7', 'drainage on game hours (the hourly path passes hours)', 'SMS',
     [('            local nv, parts = WaterBalance.stepValue(data.moisture, inMm, demandMm, soil, realHours)\n', '            local nv, parts = WaterBalance.stepValue(data.moisture, inMm, demandMm, soil, hours)\n', 1)]),
    ('H8', 'Kcb ignored in the demand', 'SMS',
     [('        local demandMm = WaterBalance.cropDemandMm(et0Mm, kcb, growthEvapMod,\n', '        local demandMm = WaterBalance.cropDemandMm(et0Mm, 1.0, growthEvapMod,\n', 1)]),
    ('H9', 'cells take a uniform value delta (no mm per cell)', 'SMS',
     [('                    local nv, parts = WaterBalance.stepValue(cell.moisture, inMm, demandMm, soil, realHours)\n', '                    local fv, parts = WaterBalance.stepValue(data.moisture, inMm, demandMm, soil, realHours)\n                    local nv = math.max(0, math.min(1, cell.moisture + fv - data.moisture))\n', 1)]),
    ('H10', 'debug line without W / TAW', 'SMS',
     [('                .. "W %.1f mm / TAW %d (%.1f%% -> %.1f%%, kcb=%.2f, f=%.2f, %dh, cells=%d)",\n', '                .. "W %.1f mm (%d) (%.1f%% -> %.1f%%, kcb=%.2f, f=%.2f, %dh, cells=%d)",\n', 1)]),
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
