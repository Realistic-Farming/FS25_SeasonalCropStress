#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""A Courseplay driver on a dry field shows in that field's alert: does the bar catch the wrong fixes?

15 mutants, each a plausible wrong version, and each must send SCS-283-courseplay_field_match_entry_test.lua RED:

  M1  detection reads Courseplay's own global again   not active
  M2  the integration is on without Courseplay        C283 rows
  M3  no nil guard on g_modIsLoaded                   C283 crashes
  M4  the mission vehicle list again                  no driver counted
  M5  no nil guard on the vehicle system              B283 crashes
  M6  no field ground test                            a driver in the yard counts
  M7  x and z swapped in the farmland lookup          wrong field
  M8  no field number on the line                     two fields share a line
  M9  the translated line returns without the number  translated row
  M10  the cache is not reset each hour               a second hour counts twice
  M11  an idle vehicle counts                         idle row
  M12  no pcall round the position read               broken node crashes
  M13  no pcall round getIsCpActive                   failing vehicle crashes
  M14  no root node guard                             nodeless vehicle
  M15  the plural line for one vehicle                singular rows

Selection: run-tests.mjs (the whole suite). A stale .bak next to a source means an earlier run was
killed mid-mutant; the script refuses to start until it is restored by hand.

Every edit asserts it LANDED by exact occurrence count. Restore is proved by sha256.
A mutation that fails to apply aborts rather than reporting a survivor. A bar that
crashes (a Lua error) counts as red, and its line is printed.

Run from tools/test:  python3 mutate_scs283_courseplay.py   (--list prints the ids; --only M1,M3 runs some)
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
BAR = 'SCS-283-courseplay_field_match_entry_test.lua'
SELECT = []
BAR_RE = re.compile(re.escape(BAR) + r"([^\n(]*)\((\d+) passed, (\d+) failed")
FILES = {
    "CP": os.path.join(ROOT, *['src', 'CoursePlayIntegration.lua']),
    "MGR": os.path.join(ROOT, *['src', 'CropStressManager.lua']),
}

# (id, what it does, file key, [(needle, replacement, exact count), ...])
MUTATIONS = [
    ('M1', "detection reads Courseplay's own global again", 'MGR',
     [('if g_modIsLoaded ~= nil and g_modIsLoaded["FS25_Courseplay"] then', 'if g_Courseplay ~= nil then', 1)]),
    ('M2', 'the integration is on without Courseplay', 'MGR',
     [('if g_modIsLoaded ~= nil and g_modIsLoaded["FS25_Courseplay"] then', 'if true then', 1)]),
    ('M3', 'no nil guard on g_modIsLoaded', 'MGR',
     [('if g_modIsLoaded ~= nil and g_modIsLoaded["FS25_Courseplay"] then', 'if g_modIsLoaded["FS25_Courseplay"] then', 1)]),
    ('M4', 'the mission vehicle list again', 'CP',
     [('local vehicles = vehicleSystem ~= nil and vehicleSystem.vehicles or nil', 'local vehicles = g_currentMission.vehicles', 1)]),
    ('M5', 'no nil guard on the vehicle system', 'CP',
     [('local vehicles = vehicleSystem ~= nil and vehicleSystem.vehicles or nil', 'local vehicles = vehicleSystem.vehicles', 1)]),
    ('M6', 'no field ground test', 'CP',
     [('    if not FSDensityMapUtil.getFieldDataAtWorldPosition(vx, vy, vz) then return nil end\n', '', 1)]),
    ('M7', 'x and z swapped in the farmland lookup', 'CP',
     [('CropStressModifier.getFieldIdAtPosition(vx, vz)', 'CropStressModifier.getFieldIdAtPosition(vz, vx)', 1)]),
    ('M8', 'no field number on the line', 'CP',
     [(' .. string.format(" (#%d)", fieldId)', '', 1)]),
    ('M9', 'the translated line returns without the number', 'CP',
     [('    if template == nil or template == key then\n', '    if template ~= nil and template ~= key then return string.format(template, count) end\n    if template == nil or template == key then\n', 1)]),
    ('M10', 'the cache is not reset each hour', 'CP',
     [('    self.vehiclesPerField    = {}\n    self.totalActiveVehicles = 0\n\n    -- #283', '    -- #283', 1)]),
    ('M11', 'an idle vehicle counts', 'CP',
     [('if ok and isActive then', 'if ok then', 1)]),
    ('M12', 'no pcall round the position read', 'CP',
     [('    local ok, vx, vy, vz = pcall(function()\n        return getWorldTranslation(vehicle.rootNode)\n    end)\n    if not ok then return nil end\n', '    local vx, vy, vz = getWorldTranslation(vehicle.rootNode)\n', 1)]),
    ('M13', 'no pcall round getIsCpActive', 'CP',
     [('            local ok, isActive = pcall(function()\n                return vehicle:getIsCpActive()\n            end)\n', '            local ok, isActive = true, vehicle:getIsCpActive()\n', 1)]),
    ('M14', 'no root node guard', 'CP',
     [('    if vehicle.rootNode == nil then return nil end\n\n    local ok', '    local ok', 1)]),
    ('M15', 'the plural line for one vehicle', 'CP',
     [('template = count == 1\n', 'template = count == 0\n', 1)]),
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
