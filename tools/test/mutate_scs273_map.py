#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""SCS-273 part A: the value map in bands: does the bar catch the wrong fixes?

11 mutants, each a plausible wrong version, and each must send SCS-273-water_map_bands_entry_test.lua RED:

  M1  drainage on the field mean only (no per-pixel bands)                         a wet strip in a dry field never drains
  M2  floor skipped instead of clamped (probe P3)                                  a pixel with less water than the loss is skipped
  M3  floor by a plain add (the engine clamps to raw 0, no data)                   a field pixel becomes a hole
  M4  drainage runs only when the band count is unknown (count read ignored as 0)  no strip drains
  M5  union ops without the mask                                                   the gap between the fields is written
  M6  the parcel delta door skips the floor (the old filter)                       the union door leaves a low pixel
  M7  the field value shifted by one delta, not re-read                            the field value does not follow the bands
  M8  all bands carried in the below step (no above carry)                         the crossing pixel overshoots or stays
  M9  the old-save reset does not repaint a map loaded from its image              old pixels stay under the mm meaning
  M10  a saturated pixel keeps the water pending                                   pending grows without a limit
  M11  a refusal after some bands moved gives all the water back                   the loss is counted twice

Part A of the water model (#273). Criterion 23 of the spec, the probe P3 floor mutant,
and own mutants. The whole suite runs; the bar file must go red.

Selection: run-tests.mjs (the whole suite). A stale .bak next to a source means an earlier run was
killed mid-mutant; the script refuses to start until it is restored by hand.

Every edit asserts it LANDED by exact occurrence count. Restore is proved by sha256.
A mutation that fails to apply aborts rather than reporting a survivor. A bar that
crashes (a Lua error) counts as red, and its line is printed.

Run from tools/test:  python3 mutate_scs273_map.py   (--list prints the ids; --only M1,M3 runs some)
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
BAR = 'SCS-273-water_map_bands_entry_test.lua'
SELECT = []
BAR_RE = re.compile(re.escape(BAR) + r"([^\n(]*)\((\d+) passed, (\d+) failed")
FILES = {
    "SMS": os.path.join(ROOT, *['src', 'SoilMoistureSystem.lua']),
    "VM": os.path.join(ROOT, *['src', 'maps', 'CropStressValueMap.lua']),
    "WB": os.path.join(ROOT, *['src', 'WaterBalance.lua']),
    "CSM": os.path.join(ROOT, *['src', 'CropStressManager.lua']),
}

# (id, what it does, file key, [(needle, replacement, exact count), ...])
MUTATIONS = [
    ('M1', 'drainage on the field mean only (no per-pixel bands)', 'SMS',
     [('            local moved, drained = self:_mapWaterHour(fieldId, data, soil, inMm - demandMm, realHours)\n', '            local fieldAbove = math.max(0, WaterBalance.valueToMm(data.moisture or 0, soil) - soil.tawMm)\n            local moved, drained = self:_mapWaterHour(fieldId, data, soil,\n                inMm - demandMm - fieldAbove * WaterBalance.drainFraction(soil, realHours), 0)\n', 1)]),
    ('M2', 'floor skipped instead of clamped (probe P3)', 'WB',
     [('            push("set", rawMin, math.min(fcRaw, rawMin + m - 1), rawMin)\n', '', 1)]),
    ('M3', 'floor by a plain add (the engine clamps to raw 0, no data)', 'WB',
     [('            push("set", rawMin, math.min(fcRaw, rawMin + m - 1), rawMin)\n            push("add", rawMin + m, fcRaw, -m)\n', '            push("add", rawMin, fcRaw, -m)\n', 1)]),
    ('M4', 'drainage runs only when the band count is unknown (count read ignored as 0)', 'SMS',
     [('    if above ~= nil and above > 0 then\n', '    if above ~= nil and above < 0 then\n', 1)]),
    ('M5', 'union ops without the mask', 'VM',
     [('    local m, f, mask = self.modifier, self.filter, union and self.maskFilter or nil\n', '    local m, f, mask = self.modifier, self.filter, nil\n', 1)]),
    ('M6', 'the parcel delta door skips the floor (the old filter)', 'VM',
     [('            { op = "set", lo = RAW_MIN, hi = math.min(RAW_MAX, RAW_MIN + m - 1), value = RAW_MIN },\n', '', 1)]),
    ('M7', 'the field value shifted by one delta, not re-read', 'SMS',
     [('    data.aggregateDirty = true\n    self:_refreshFieldAggregate(fieldId, data)\n    if drainBefore', '    if drainBefore', 1)]),
    ('M8', 'all bands carried in the below step (no above carry)', 'WB',
     [('    local nA = truncate(pa / stepA)\n', '    local nA = truncate(pa / stepB)\n', 1)]),
    ('M9', 'the old-save reset does not repaint a map loaded from its image', 'CSM',
     [('            if soil:_writeFieldMoisture(fieldId, start) == nil then unpainted = unpainted + 1 end\n', '', 1)]),
    ('M10', 'a saturated pixel keeps the water pending', 'SMS',
     [('        if newRaw == curRaw and curRaw >= rawMax and pending > 0 then\n', '        if false then\n', 1)]),
    ('M11', 'a refusal after some bands moved gives all the water back', 'SMS',
     [('            if partly then\n', '            if false then\n', 1)]),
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
