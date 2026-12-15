#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""SCS-273 part A: placed irrigation, money and source water under f: does the bar catch the wrong fixes?

12 mutants, each a plausible wrong version, and each must send SCS-273-water_irrigation_entry_test.lua RED:

  I1  the coverage site bypasses the helper (old store gain)  a pivot hour gives 0.018 of the store
  I2  f not applied to the hourly cost                        a pivot hour costs one real hour
  I3  f missing on the finite draw                            a scheduled hour draws one source-hour
  I4  f missing on the rain refill                            a raining hour refills one hour
  I5  f missing on Irrigate Now's draw                        Irrigate Now draws one source-hour
  I6  Irrigate Now free (not charged)                         Irrigate Now costs nothing
  I7  Irrigate Now charged when costs are off                 costs off still charges
  I8  the fitted settle's cost without f                      a settled hour costs one real hour
  I9  the published rate without f                            getIrrigationRate is per real hour
  I10  the helper without f                                   every site gives one real hour per game hour
  I11  the absorption cap without f                           the cap is per real hour
  I12  the plan's finance rows without f                      finite-mode money is one real hour

Part A of the water model (#273). Criterion 23 of the spec, the probe P3 floor mutant,
and own mutants. The whole suite runs; the bar file must go red.

Selection: run-tests.mjs (the whole suite). A stale .bak next to a source means an earlier run was
killed mid-mutant; the script refuses to start until it is restored by hand.

Every edit asserts it LANDED by exact occurrence count. Restore is proved by sha256.
A mutation that fails to apply aborts rather than reporting a survivor. A bar that
crashes (a Lua error) counts as red, and its line is printed.

Run from tools/test:  python3 mutate_scs273_irrigation.py   (--list prints the ids; --only M1,M3 runs some)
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
BAR = 'SCS-273-water_irrigation_entry_test.lua'
SELECT = []
BAR_RE = re.compile(re.escape(BAR) + r"([^\n(]*)\((\d+) passed, (\d+) failed")
FILES = {
    "CSM": os.path.join(ROOT, *['src', 'CropStressManager.lua']),
    "FIN": os.path.join(ROOT, *['src', 'FinanceIntegration.lua']),
    "IM": os.path.join(ROOT, *['src', 'IrrigationManager.lua']),
    "SMS": os.path.join(ROOT, *['src', 'SoilMoistureSystem.lua']),
}

# (id, what it does, file key, [(needle, replacement, exact count), ...])
MUTATIONS = [
    ('I1', 'the coverage site bypasses the helper (old store gain)', 'CSM',
     [('                        local gain = self.irrigationManager:getApplicationMm(sys, servedHours)\n', '                        local gain = (sys.flowRatePerHour or 0) * (sys.pressureMultiplier or 0) * servedHours\n', 1)]),
    ('I2', 'f not applied to the hourly cost', 'FIN',
     [('* f * chargeHours, farmId)', '* chargeHours, farmId)', 1)]),
    ('I3', 'f missing on the finite draw', 'IM',
     [('                    requested = requested * drawScale * f\n', '                    requested = requested * drawScale\n', 1)]),
    ('I4', 'f missing on the rain refill', 'IM',
     [('                        local refill = refillPerHour(source) * rainScale * f\n', '                        local refill = refillPerHour(source) * rainScale\n', 1)]),
    ('I5', "f missing on Irrigate Now's draw", 'IM',
     [('        local requestedDraw = f\n', '        local requestedDraw = 1.0\n', 1)]),
    ('I6', 'Irrigate Now free (not charged)', 'IM',
     [('    if acceptedCount > 0 then\n        self:_chargeIrrigateNow(system, liveOwner, 1)\n    end\n', '', 1)]),
    ('I7', 'Irrigate Now charged when costs are off', 'IM',
     [('    if self.costsEnabled == false then return end\n', '', 1)]),
    ('I8', "the fitted settle's cost without f", 'IM',
     [('        local cost = self:getRunningCost(system, hours) or ((system.operationalCostPerHour or 0) * f * hours)\n', '        local cost = (self:getEffectiveCostPerHour(system) or system.operationalCostPerHour or 0) * hours\n', 1)]),
    ('I9', 'the published rate without f', 'IM',
     [('    return total * f\nend\n', '    return total\nend\n', 1)]),
    ('I10', 'the helper without f', 'IM',
     [('    return (storeRatePerRealHour or 0) * IrrigationManager.MM_PER_STORE_UNIT * (f or 1) * (gameHours or 0)\n', '    return (storeRatePerRealHour or 0) * IrrigationManager.MM_PER_STORE_UNIT * (gameHours or 0)\n', 1)]),
    ('I11', 'the absorption cap without f', 'SMS',
     [('    return soil.infiltrationMmPerHour * WaterBalance.currentTimeFactor()\n', '    return soil.infiltrationMmPerHour\n', 1)]),
    ('I12', "the plan's finance rows without f", 'IM',
     [('                amount = effCost * f * servedHours,     -- SCS-273: x f\n', '                amount = effCost * servedHours,\n', 1)]),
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
