#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""#251 drought windows on stem extension to grain fill, as state-name spans: does the bar catch the wrong fixes?

13 mutants, each a plausible wrong version, and each must send SCS-251-drought_windows_spec_test.lua RED:

  M1  wheat back to the old numbers, no span                wheat stressed in winter, not at heading
  M2  cereal span starts at greenBig                        stem extension (5) leaves the window
  M3  wheat fallback numbers stay old                       the fallback is not the base span
  M4  oat span ends at harvestReady                         the ripe state is in the window
  M5  soybean without a span (numbers 4,5)                  seed fill out
  M6  the span is exclusive at its last state               grain fill (7) out
  M7  the cache is keyed by the window, not the fruit name  an alias crop gets wheat's numbers
  M8  initialize() does not clear the cache                 a new mission keeps old numbers
  M9  no numeric fallback when names do not resolve         rye on another map takes no stress
  M10  an unresolved name is not cached                     one log line per read
  M11  potato span starts at greenSmall2                    early growth in the window
  M12  canola keeps the old seedling numbers                autumn seedling stressed
  M13  the span path is off (numbers only)                  a renumbered table misses the window

M1 to M5 and M11 to M12 change the table; M6 to M10 change the resolver or the reader.
The bar uses base-game state lists and a fruit type with an extra early state.

Selection: run-tests.mjs --loads src/CropStressModifier.lua. A stale .bak next to a source means an earlier run was
killed mid-mutant; the script refuses to start until it is restored by hand.

Every edit asserts it LANDED by exact occurrence count. Restore is proved by sha256.
A mutation that fails to apply aborts rather than reporting a survivor. A bar that
crashes (a Lua error) counts as red, and its line is printed.

Run from tools/test:  python3 mutate_scs251_drought_windows.py   (--list prints the ids; --only M1,M3 runs some)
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
BAR = 'SCS-251-drought_windows_spec_test.lua'
SELECT = ['--loads', 'src/CropStressModifier.lua']
BAR_RE = re.compile(re.escape(BAR) + r"([^\n(]*)\((\d+) passed, (\d+) failed")
FILES = {
    "CSM": os.path.join(ROOT, *['src', 'CropStressModifier.lua']),
}

# (id, what it does, file key, [(needle, replacement, exact count), ...])
MUTATIONS = [
    ('M1', 'wheat back to the old numbers, no span', 'CSM',
     [('    wheat        = { stages = {5,6,7},   span = CEREAL_SPAN, criticalMoisture = 0.35, stressRatePerHour = 0.003 },\n', '    wheat        = { stages = {3,4,5},   criticalMoisture = 0.35, stressRatePerHour = 0.003 },\n', 1)]),
    ('M2', 'cereal span starts at greenBig', 'CSM',
     [('local CEREAL_SPAN = { first = "greenMiddle2", last = "greenBig2" }', 'local CEREAL_SPAN = { first = "greenBig", last = "greenBig2" }', 1)]),
    ('M3', 'wheat fallback numbers stay old', 'CSM',
     [('    wheat        = { stages = {5,6,7},   span = CEREAL_SPAN, criticalMoisture = 0.35, stressRatePerHour = 0.003 },\n', '    wheat        = { stages = {3,4,5},   span = CEREAL_SPAN, criticalMoisture = 0.35, stressRatePerHour = 0.003 },\n', 1)]),
    ('M4', 'oat span ends at harvestReady', 'CSM',
     [('    oat          = { stages = {3,4},     span = { first = "greenMiddle", last = "greenBig" }, criticalMoisture = 0.30, stressRatePerHour = 0.003 },\n', '    oat          = { stages = {3,4},     span = { first = "greenMiddle", last = "harvestReady" }, criticalMoisture = 0.30, stressRatePerHour = 0.003 },\n', 1)]),
    ('M5', 'soybean without a span (numbers 4,5)', 'CSM',
     [('    soybean      = { stages = {4,5,6},   span = CEREAL_SPAN, criticalMoisture = 0.40, stressRatePerHour = 0.004 },\n', '    soybean      = { stages = {4,5},     criticalMoisture = 0.40, stressRatePerHour = 0.004 },\n', 1)]),
    ('M6', 'the span is exclusive at its last state', 'CSM',
     [('return growthState >= span.first and growthState <= span.last, window', 'return growthState >= span.first and growthState < span.last, window', 1)]),
    ('M7', 'the cache is keyed by the window, not the fruit name', 'CSM',
     [('    local key = name:upper()\n', '    local key = tostring(window)\n', 1)]),
    ('M8', 'initialize() does not clear the cache', 'CSM',
     [('    CropStressModifier.resetWindowCache()\nend', 'end', 1)]),
    ('M9', 'no numeric fallback when names do not resolve', 'CSM',
     [('    for _, s in ipairs(window.stages) do\n        if growthState == s then return true, window end\n    end\n    return false, window\nend', '    return false, window\nend', 1)]),
    ('M10', 'an unresolved name is not cached', 'CSM',
     [('        cache[key] = false\n', '', 1)]),
    ('M11', 'potato span starts at greenSmall2', 'CSM',
     [('    potato       = { stages = {4,5},     span = { first = "greenMiddle", last = "greenBig" }, criticalMoisture = 0.55, stressRatePerHour = 0.006 },\n', '    potato       = { stages = {4,5},     span = { first = "greenSmall2", last = "greenBig" }, criticalMoisture = 0.55, stressRatePerHour = 0.006 },\n', 1)]),
    ('M12', 'canola keeps the old seedling numbers', 'CSM',
     [('    canola       = { stages = {6,7,8},   span = CEREAL_SPAN, criticalMoisture = 0.45, stressRatePerHour = 0.005 },\n', '    canola       = { stages = {2,3},     criticalMoisture = 0.45, stressRatePerHour = 0.005 },\n', 1)]),
    ('M13', 'the span path is off (numbers only)', 'CSM',
     [('    local span = resolvedSpan(name, window)\n', '    local span = nil\n', 1)]),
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
