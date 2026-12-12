#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""A cutter header loaded from the savegame takes the drought cut one time: does the bar catch the wrong fixes?

8 mutants, each a plausible wrong version, and each must send SCS-271-saved_header_harvest_entry_test.lua RED:

  M1  no Layer 4 at the first install                                  the saved header keeps its old pointer
  M2  no re-entry flag                                                 two SCS wrappers in one chain cut twice (0.49)
  M3  onStartMission calls the install only when the flag is false     a later start does not sweep
  M4  an install after the first one returns at once                   the old early return
  M5  the sweep stops at the first cutter work area of a vehicle       a header with two areas loses half its cut
  M6  the sweep wraps every work area, of any function                 a mower area gets a cutter wrapper
  M7  the flag is not cleared when the chain raises an error (rule c)  one error stops every later cut on that header
  M8  a wrapper that is not ready sets the flag too (rule b)           an old wrapper blocks the ready one under it

M1 is the bug. M2 is the doubled reduction. M3 and M4 put Layer 4 back behind the flag.
M5 to M8 break the sweep or the re-entry rules a to c.

Selection: run-tests.mjs (the whole suite). A stale .bak next to a source means an earlier run was
killed mid-mutant; the script refuses to start until it is restored by hand.

Every edit asserts it LANDED by exact occurrence count. Restore is proved by sha256.
A mutation that fails to apply aborts rather than reporting a survivor. A bar that
crashes (a Lua error) counts as red, and its line is printed.

Run from tools/test:  python3 mutate_scs271_saved_header.py   (--list prints the ids; --only M1,M3 runs some)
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
BAR = 'SCS-271-saved_header_harvest_entry_test.lua'
SELECT = []
BAR_RE = re.compile(re.escape(BAR) + r"([^\n(]*)\((\d+) passed, (\d+) failed")
FILES = {
    "MOD": os.path.join(ROOT, *['src', 'CropStressModifier.lua']),
    "MAIN": os.path.join(ROOT, *['main.lua']),
}

# (id, what it does, file key, [(needle, replacement, exact count), ...])
MUTATIONS = [
    ('M1', 'no Layer 4 at the first install', 'MOD',
     [('    local workAreasPatched = CropStressModifier.wrapCutterWorkAreas()\n', '    local workAreasPatched = 0\n', 1)]),
    ('M2', 'no re-entry flag', 'MOD',
     [('        if self._csHarvestCutActive then\n            return superFunc(self, workArea, dt)\n', '        if false then\n            return superFunc(self, workArea, dt)\n', 1)]),
    ('M3', 'onStartMission calls the install only when the flag is false', 'MAIN',
     [('Mission00.onStartMission = Utils.appendedFunction(Mission00.onStartMission, function(self, ...)\n    CropStressModifier.installHarvestHook()\n', 'Mission00.onStartMission = Utils.appendedFunction(Mission00.onStartMission, function(self, ...)\n    if not CropStressModifier.harvestHookInstalled then CropStressModifier.installHarvestHook() end\n', 1)]),
    ('M4', 'an install after the first one returns at once', 'MOD',
     [('    if CropStressModifier.harvestHookInstalled then\n        local workAreas = CropStressModifier.wrapCutterWorkAreas()\n', '    if CropStressModifier.harvestHookInstalled then\n        do return end\n        local workAreas = CropStressModifier.wrapCutterWorkAreas()\n', 1)]),
    ('M5', 'the sweep stops at the first cutter work area of a vehicle', 'MOD',
     [('                    patched = patched + 1\n', '                    patched = patched + 1\n                    break\n', 1)]),
    ('M6', 'the sweep wraps every work area, of any function', 'MOD',
     [('                if workArea.functionName == "processCutterArea"\n                   and type(', '                if true\n                   and type(', 1)]),
    ('M7', 'the flag is not cleared when the chain raises an error (rule c)', 'MOD',
     [('            ok, lastArea, totalArea = pcall(superFunc, self, workArea, dt)\n', '            ok, lastArea, totalArea = true, superFunc(self, workArea, dt)\n', 1)]),
    ('M8', 'a wrapper that is not ready sets the flag too (rule b)', 'MOD',
     [('        if g_cropStressManager ~= nil and g_cropStressManager.isInitialized then\n            self._csHarvestCutActive = true\n', '        if true then\n            self._csHarvestCutActive = true\n', 1)]),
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
