#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""T2 drought stress per crop stage, the same at every month length: does the bar catch the wrong fixes?

12 mutants, each a plausible wrong version, and each must send SCS-T2-drought_season_scale_spec_test.lua RED:

  M1  the scale is not applied                   per-hour stress again
  M2  the scale is inverted (dpp / anchor)       short months get less
  M3  anchor 10                                  under FAO's Ky for wheat and maize
  M4  anchor 30                                  about twice FAO's Ky
  M5  dpp read once and kept                     a mid-save change is missed
  M6  paused growth is not special               stress builds while paused
  M7  daily growth treated as one day per stage  daily mode too high
  M8  a bad dpp is not guarded                   NaN or error
  M9  a failing getGrowthMode counts as paused   no stress on an engine error
  M10 a catch-up tick is not capped             one reading fills several periods
  M11 paused growth wipes built stress          a pause becomes a cure
  M12 no scale below 30% moisture               severe drought per hour again

Selection: run-tests.mjs (the whole suite). A stale .bak next to a source means an earlier run was
killed mid-mutant; the script refuses to start until it is restored by hand.

Every edit asserts it LANDED by exact occurrence count. Restore is proved by sha256.
A mutation that fails to apply aborts rather than reporting a survivor. A bar that
crashes (a Lua error) counts as red, and its line is printed.

Run from tools/test:  python3 mutate_scst2_drought_season_scale.py   (--list prints the ids; --only M1,M3 runs some)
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
BAR = 'SCS-T2-drought_season_scale_spec_test.lua'
SELECT = []
BAR_RE = re.compile(re.escape(BAR) + r"([^\n(]*)\((\d+) passed, (\d+) failed")
FILES = {
    "CSM": os.path.join(ROOT, *['src', 'CropStressModifier.lua']),
}

# (id, what it does, file key, [(needle, replacement, exact count), ...])
MUTATIONS = [
    ('M1', 'the scale is not applied', 'CSM',
     [('    stressIncrease = stressIncrease * self:getSeasonScale()\n', '', 1)]),
    ('M2', 'the scale is inverted (dpp / anchor)', 'CSM',
     [('    return CropStressModifier.DROUGHT_ANCHOR_DAYS * 24 / periodHours\n', '    return periodHours / (CropStressModifier.DROUGHT_ANCHOR_DAYS * 24)\n', 1)]),
    ('M3', 'anchor 10', 'CSM',
     [('CropStressModifier.DROUGHT_ANCHOR_DAYS = 15\n', 'CropStressModifier.DROUGHT_ANCHOR_DAYS = 10\n', 1)]),
    ('M4', 'anchor 30', 'CSM',
     [('CropStressModifier.DROUGHT_ANCHOR_DAYS = 15\n', 'CropStressModifier.DROUGHT_ANCHOR_DAYS = 30\n', 1)]),
    ('M5', 'dpp read once and kept', 'CSM',
     [('    local periodHours = CropStressModifier.getPeriodHours()\n    if periodHours == nil', '    self._ph = self._ph or CropStressModifier.getPeriodHours()\n    local periodHours = self._ph\n    if periodHours == nil', 1)]),
    ('M6', 'paused growth is not special', 'CSM',
     [('            if ok and mode == GrowthMode.DISABLED then return 0.0 end\n', '', 1)]),
    ('M7', 'daily growth treated as one day per stage', 'CSM',
     [('            if ok and mode == GrowthMode.DISABLED then return 0.0 end\n', '            if ok and mode == GrowthMode.DISABLED then return 0.0 end\n            if ok and mode == GrowthMode.DAILY then return CropStressModifier.DROUGHT_ANCHOR_DAYS end\n', 1)]),
    ('M8', 'a bad dpp is not guarded', 'CSM',
     [('    if dpp == nil or dpp ~= dpp or dpp <= 0 then return nil end\n', '    if dpp == nil then return nil end\n', 1)]),
    ('M9', 'a failing getGrowthMode counts as paused', 'CSM',
     [('            if ok and mode == GrowthMode.DISABLED then return 0.0 end\n', '            if not ok or mode == GrowthMode.DISABLED then return 0.0 end\n', 1)]),
    ('M10', 'a catch-up tick is not capped at one period', 'CSM',
     [('        if periodHours ~= nil then hours = math.min(hours, periodHours) end\n', '', 1),
      ('    -- SCS-T2: at most one period of hours in one catch-up tick.\n    local periodHours = CropStressModifier.getPeriodHours()\n    if periodHours ~= nil then hours = math.min(hours, periodHours) end\n', '', 1)]),
    ('M11', 'paused growth wipes the stress already built', 'CSM',
     [('    stressIncrease = stressIncrease * self:getSeasonScale()\n', '    local sc = self:getSeasonScale()\n    stressIncrease = stressIncrease * sc\n    if sc == 0 then self.fieldStress[fieldId] = 0 end\n', 1)]),
    ('M12', 'no scale below 30% moisture', 'CSM',
     [('    stressIncrease = stressIncrease * self:getSeasonScale()\n', '    if moisture >= CropStressModifier.EXTREME_DROUGHT then stressIncrease = stressIncrease * self:getSeasonScale() end\n', 1)]),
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
