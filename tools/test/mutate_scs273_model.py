#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""SCS-273 part A: the water model (pure): does the bar catch the wrong fixes?

12 mutants, each a plausible wrong version, and each must send SCS-273-water_balance_spec_test.lua RED:

  A1  Ra at the tick hour x h (every hour of a span is its last hour)       a 9-hour sleep is nine copies of 06:00
  A2  no night zero (a flat hourly share of the day's Ra)                   night hours give ET0
  A3  FC at 1.0                                                             field capacity publishes 1.0
  A4  latitude sign ignored                                                 period 1 is March in the south
  A5  rain in hail                                                          a hail hour adds rain
  A6  no x 0.1 in rain hours                                                rain hours keep full ET0
  A7  one delta for every pixel across 0.8 (the below step for both bands)  a pixel above FC moves by the below step
  A8  floor skipped instead of clamped (probe P3)                           a loss larger than the water leaves the pixel
  A9  the crossing water above FC counted in below steps                    10 mm into 0.78 overshoots
  A10  drainage on game hours (no f on the clock)                           drainage clock is not real hours
  A11  the drain bands drain below field capacity                           a strip drains below FC
  A12  Kcb scales the soil share too                                        the #252 split breaks

Part A of the water model (#273). Criterion 23 of the spec, the probe P3 floor mutant,
and own mutants. The whole suite runs; the bar file must go red.

Selection: run-tests.mjs (the whole suite). A stale .bak next to a source means an earlier run was
killed mid-mutant; the script refuses to start until it is restored by hand.

Every edit asserts it LANDED by exact occurrence count. Restore is proved by sha256.
A mutation that fails to apply aborts rather than reporting a survivor. A bar that
crashes (a Lua error) counts as red, and its line is printed.

Run from tools/test:  python3 mutate_scs273_model.py   (--list prints the ids; --only M1,M3 runs some)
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
BAR = 'SCS-273-water_balance_spec_test.lua'
SELECT = []
BAR_RE = re.compile(re.escape(BAR) + r"([^\n(]*)\((\d+) passed, (\d+) failed")
FILES = {
    "WB": os.path.join(ROOT, *['src', 'WaterBalance.lua']),
}

# (id, what it does, file key, [(needle, replacement, exact count), ...])
MUTATIONS = [
    ('A1', 'Ra at the tick hour x h (every hour of a span is its last hour)', 'WB',
     [('        local back = hours - j + 1\n', '        local back = 1\n', 1)]),
    ('A2', "no night zero (a flat hourly share of the day's Ra)", 'WB',
     [('        local ra = WaterBalance.raMm(inputs.latitude, inputs.dayOfYear, inputs.hour, inputs.hour + 1)\n', '        local ra = WaterBalance.raDayMm(inputs.latitude, inputs.dayOfYear) / 24\n', 1)]),
    ('A3', 'FC at 1.0', 'WB',
     [('WaterBalance.FC_VALUE = 0.8\n', 'WaterBalance.FC_VALUE = 1.0\n', 1)]),
    ('A4', 'latitude sign ignored', 'WB',
     [('    if type(latitude) == "number" and latitude < 0 then offset = 8 end\n', '', 1)]),
    ('A5', 'rain in hail', 'WB',
     [('    if type(hailScale) == "number" and hailScale > 0 then return 0.0 end\n', '', 1)]),
    ('A6', 'no x 0.1 in rain hours', 'WB',
     [('    if inputs.isRaining then\n        et = et * WaterBalance.RAIN_HOUR_ET_FACTOR\n    end\n', '', 1)]),
    ('A7', 'one delta for every pixel across 0.8 (the below step for both bands)', 'WB',
     [('    local nA = truncate(pa / stepA)\n', '    local nA = truncate(pa / stepB)\n', 1)]),
    ('A8', 'floor skipped instead of clamped (probe P3)', 'WB',
     [('            push("set", rawMin, math.min(fcRaw, rawMin + m - 1), rawMin)\n', '', 1)]),
    ('A9', 'the crossing water above FC counted in below steps', 'WB',
     [('                local target = fcRaw + roundHalf((r + nB - fcRaw) * stepB / stepA)\n', '                local target = fcRaw + (r + nB - fcRaw)\n', 1)]),
    ('A10', 'drainage on game hours (no f on the clock)', 'WB',
     [('    return 1 - math.exp(-math.max(0, realHours or 0) / soil.drainTauHours)\n', '    return 1 - math.exp(-math.max(0, (realHours or 0) / 2) / soil.drainTauHours)\n', 1)]),
    ('A11', 'the drain bands drain below field capacity', 'WB',
     [('            ops[#ops + 1] = { op = "set", lo = lo, hi = math.min(hi, fcRaw + n), value = fcRaw }\n', '            ops[#ops + 1] = { op = "add", lo = lo, hi = math.min(hi, fcRaw + n), value = -n }\n', 1)]),
    ('A12', 'Kcb scales the soil share too', 'WB',
     [('    return et0Mm * ((1 - share) + share * (kcb or 1.0) * (growthEvapMod or 1.0))\n', '    return et0Mm * (kcb or 1.0) * ((1 - share) + share * (growthEvapMod or 1.0))\n', 1)]),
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
