#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""One crop read per field per hourly tick: does the bar catch the wrong versions?

Each mutant is a plausible wrong version and must send the bar RED. Every edit asserts it
landed by exact occurrence count. The sources are restored byte for byte (sha256 checked).
The bar is run alone through a filtered copy of run-tests.mjs written beside it and deleted.

Run from tools/test:  python3 mutate_scs_perf_hourly_crop_read.py   (--list prints the ids)
"""
import hashlib
import os
import re
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
SELECTED = ["SCS-perf-hourly_crop_read_entry_test.lua"]
FROM = 'const testFiles = readdirSync(LUA_DIR).filter((f) => f.endsWith("_test.lua")).sort();'
TO = ('const testFiles = readdirSync(LUA_DIR).filter((f) => f.endsWith("_test.lua") && '
      'process.env.MUTATE_SELECTED.split(",").includes(f)).sort();')
MOD = "src/CropStressModifier.lua"
MGR = "src/CropStressManager.lua"
MUTATIONS = [
    ("M1", "the manager never opens the scope", MGR,
     [("        CropStressModifier.beginCropReadScope()\n", "", 1)]),
    ("M2", "the manager never closes the scope", MGR,
     [("        CropStressModifier.endCropReadScope()\n", "", 1)]),
    ("M3", "the scope opens after the soil hour (soil read not shared)", MGR,
     [("        CropStressModifier.beginCropReadScope()\n        self.soilSystem:hourlyUpdate(self.weatherIntegration, hours,\n            self:getSkipRainHours(hours), false, fieldSuppression)\n",
       "        self.soilSystem:hourlyUpdate(self.weatherIntegration, hours,\n            self:getSkipRainHours(hours), false, fieldSuppression)\n        CropStressModifier.beginCropReadScope()\n", 1)]),
    ("M4", "the scope closes before the stress hour", MGR,
     [("        self.stressModifier:hourlyUpdate(hours)\n        CropStressModifier.endCropReadScope()\n",
       "        CropStressModifier.endCropReadScope()\n        self.stressModifier:hourlyUpdate(hours)\n", 1)]),
    ("M5", "reads are never stored", MOD,
     [("    scope.reads[field] = { fti, growthState }\n    return fti", "    local _ = { fti, growthState }\n    return fti", 1)]),
    ("M6", "the growth state is lost in the cache", MOD,
     [("    scope.reads[field] = { fti, growthState }\n    return fti", "    scope.reads[field] = { fti }\n    return fti", 1)]),
    ("M7", "a scope outlives its frame", MOD,
     [("    if scope.time ~= currentFrameTime() then", "    if false then", 1)]),
    ("M8", "a stale scope is not dropped", MOD,
     [("        CropStressModifier._cropReadScope = nil     -- a scope from an earlier frame: not valid\n", "", 1)]),
    ("M9", "an unread point is read again by each caller", MOD,
     [("    scope.reads[field] = { fti, growthState }\n    return fti, growthState", "    if fti ~= nil then scope.reads[field] = { fti, growthState } end\n    return fti, growthState", 1)]),
    ("M10", "the cache is not per field", MOD,
     [("    local held = scope.reads[field]", "    local held = scope.reads[1]", 1)]),
    ("M11", "the scope never ends (end is a no-op)", MOD,
     [("function CropStressModifier.endCropReadScope()\n    CropStressModifier._cropReadScope = nil", "function CropStressModifier.endCropReadScope()\n    local keep = nil", 1)]),
    ("M12", "no caching at all", MOD,
     [("    if scope == nil or type(field) ~= \"table\" then return", "    if true then return", 1)]),
    ("M13", "the scope frame time is not taken", MOD,
     [("CropStressModifier._cropReadScope = { time = currentFrameTime(), reads = {} }", "CropStressModifier._cropReadScope = { time = nil, reads = {} }", 1)]),
    ("M14", "the cache is kept across scopes", MOD,
     [("CropStressModifier._cropReadScope = { time = currentFrameTime(), reads = {} }", "CropStressModifier._cropReadScope = { time = currentFrameTime(), reads = (CropStressModifier._cropReadScope or { reads = {} }).reads }", 1)]),
]


def p(rel):
    return os.path.join(ROOT, rel)


def read(rel):
    with open(p(rel), "rb") as f:
        return f.read()


def run_bar():
    runner = open(os.path.join(HERE, "run-tests.mjs"), encoding="utf-8").read()
    if runner.count(FROM) != 1:
        raise SystemExit("run-tests.mjs changed: the selection anchor is not found once")
    sel = os.path.join(HERE, "_mutate_selected_runner.mjs")
    with open(sel, "w", encoding="utf-8", newline="\n") as f:
        f.write(runner.replace(FROM, TO))
    try:
        env = dict(os.environ, MUTATE_SELECTED=",".join(SELECTED))
        r = subprocess.run(["node", "_mutate_selected_runner.mjs"], cwd=HERE, env=env,
                           capture_output=True, text=True, encoding="utf-8", errors="replace")
    finally:
        os.remove(sel)
    out = re.sub(r"\x1b\[[0-9;]*m", "", r.stdout + r.stderr)
    m = re.search(r"\((\d+) passed, (\d+) failed", out)
    crashed = "Lua error" in out or "crashed" in out
    return (int(m.group(1)), int(m.group(2)), crashed, out) if m else (None, None, crashed, out)


def main(argv):
    if "--list" in argv:
        for mid, why, _, _ in MUTATIONS:
            print(mid, why)
        return 0
    stale = [p(rel) + ".bak" for rel in (MOD, MGR) if os.path.exists(p(rel) + ".bak")]
    if stale:
        print("ABORT: stale backup(s): " + ", ".join(stale))
        return 1
    base = {rel: hashlib.sha256(read(rel)).hexdigest() for rel in (MOD, MGR)}
    pa, fa, ca, out = run_bar()
    if pa is None or fa != 0 or ca:
        print("ABORT: the bar is not green before mutating.\n" + out[-600:])
        return 1
    print("baseline: %d passed, %d failed\n" % (pa, fa))
    killed, bad = 0, []
    for mid, why, rel, edits in MUTATIONS:
        data = read(rel).decode("utf-8")
        mut = data
        for old, new, want in edits:
            if mut.count(old) != want:
                bad.append("%s %s (anchor found %d, want %d)" % (mid, why, mut.count(old), want))
                mut = None
                break
            mut = mut.replace(old, new)
        if mut is None or mut == data:
            print("  %-4s %-60s DID NOT APPLY" % (mid, why))
            continue
        with open(p(rel) + ".bak", "wb") as f:
            f.write(data.encode("utf-8"))
        try:
            with open(p(rel), "wb") as f:
                f.write(mut.encode("utf-8"))
            mp, mf, mc, mo = run_bar()
        finally:
            with open(p(rel) + ".bak", "rb") as f:
                orig = f.read()
            with open(p(rel), "wb") as f:
                f.write(orig)
            os.remove(p(rel) + ".bak")
        if mc or (mf or 0) > 0:
            killed += 1
            print("  %-4s %-60s KILLED (%s)" % (mid, why, "crash" if mc else "%d red" % mf))
        else:
            bad.append("%s %s (SURVIVED)" % (mid, why))
            print("  %-4s %-60s SURVIVED" % (mid, why))
    if any(hashlib.sha256(read(rel)).hexdigest() != base[rel] for rel in base):
        print("RESULT: restore FAILED, a source is not byte-identical.")
        return 1
    print("\nsources byte-identical after restore")
    if bad:
        print("RESULT: %d killed; PROBLEMS: %s" % (killed, "; ".join(bad)))
        return 1
    print("RESULT: %d killed, 0 survived, 0 unapplied." % killed)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
