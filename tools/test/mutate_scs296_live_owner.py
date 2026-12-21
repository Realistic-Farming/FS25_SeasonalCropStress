#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""#296 PR 1 (live owner on every path, Irrigate Now limit): does the bar catch the wrong versions?

Each mutant is a plausible wrong version and must send SCS-296-live_owner_irrigate_now_entry_test.lua RED.
Selection: run-tests.mjs (the whole suite). A stale .bak next to a source means an earlier run was killed
mid-mutant; the script refuses to start until it is restored by hand. Every edit asserts it LANDED by exact
occurrence count. Restore is proved by sha256. A mutation that fails to apply aborts rather than reporting a
survivor. A bar that crashes (a Lua error) counts as red.

Run from tools/test:  python3 mutate_scs296_live_owner.py   (--list prints the ids; --only M1,M3 runs some)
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
BAR = 'SCS-296-live_owner_irrigate_now_entry_test.lua'
SELECT = []
BAR_RE = re.compile(re.escape(BAR) + r"([^\n(]*)\((\d+) passed, (\d+) failed")
FILES = {
    "IM": os.path.join(ROOT, *['src', 'IrrigationManager.lua']),
    "FIN": os.path.join(ROOT, *['src', 'FinanceIntegration.lua']),
    "SLH": os.path.join(ROOT, *['src', 'SaveLoadHandler.lua']),
}
# (id, what it does, file key, [(needle, replacement, exact count), ...])
MUTATIONS = [
    ('M1', 'the owner is the id stored at registration (the placeable is not asked)', 'IM',
     [('        owner = placeable:getOwnerFarmId()\n    end\n    if IrrigationManager.isRealFarmId(owner)', '        owner = retained\n    end\n    if IrrigationManager.isRealFarmId(owner)', 1)]),
    ('M2', 'NOBODY (15) counts as an owner', 'IM',
     [('    return type(id) == "number" and id > 0 and id ~= nobody\n', '    return type(id) == "number" and id > 0\n', 1)]),
    ('M3', 'the spectator farm (0) counts as an owner', 'IM',
     [('    return type(id) == "number" and id > 0 and id ~= nobody\n', '    return type(id) == "number" and id >= 0 and id ~= nobody\n', 1)]),
    ('M4', 'the pump binding is never revalidated', 'IM',
     [('    local bindingOk = (system.waterSourceId == nil and owner == nil)\n', '    local bindingOk = true\n    if false then return owner end\n    local _unused = (system.waterSourceId == nil and owner == nil)\n', 1)]),
    ('M5', 'the new owner is not stored on the system', 'IM',
     [('    local ownerChanged = owner ~= system.ownerFarmId\n    system.ownerFarmId = owner\n', '    local ownerChanged = owner ~= system.ownerFarmId\n', 1)]),
    ('M6', 'a system with no owner may bind to any pump', 'IM',
     [('    if owner ~= nil then\n        srcId, dist = self:findNearestWaterSource(system.x, system.z, owner, false)\n    end\n    -- Still no pump', '    do\n        srcId, dist = self:findNearestWaterSource(system.x, system.z, owner, false)\n    end\n    -- Still no pump', 1)]),
    ('M7', 'Irrigate Now ignores a running system', 'IM',
     [('    if system.isActive == true\n       or (system.lastWaterHourKey', '    if false\n       or (system.lastWaterHourKey', 1)]),
    ('M8', 'Irrigate Now ignores the hour key (only a running system refuses)', 'IM',
     [('       or (system.lastWaterHourKey ~= nil and system.lastWaterHourKey >= IrrigationManager.currentHourKey()) then', '       or false then', 1)]),
    ('M9', 'the limit compares with > (the same hour passes)', 'IM',
     [('system.lastWaterHourKey >= IrrigationManager.currentHourKey()) then', 'system.lastWaterHourKey > IrrigationManager.currentHourKey()) then', 1)]),
    ('M10', 'a served press does not record its hour', 'IM',
     [('system.lastWaterHourKey = IrrigationManager.currentHourKey()', 'local _unused = IrrigationManager.currentHourKey()', 2)]),
    ('M11', 'the scheduled service does not record its hour', 'IM',
     [('system.lastWaterHourKey = math.max(system.lastWaterHourKey or hourKey, hourKey)', 'local _unused = hourKey', 3)]),
    ('M12', 'the XML save does not write the hour key', 'SLH',
     [('                setInt(key .. "#lastWaterHour", math.floor(system.lastWaterHourKey))\n', '                local _unused = system.lastWaterHourKey\n', 1)]),
    ('M13', 'the ledger state does not carry the hour key', 'SLH',
     [('                lastWaterHour = system.lastWaterHourKey,\n', '', 1)]),
    ('M14', 'the XML load does not read the hour key', 'SLH',
     [('            lastWaterHour = getInt(key .. "#lastWaterHour", nil),\n', '', 1)]),
    ('M15', 'the load does not restore the hour key', 'SLH',
     [('                    system.lastWaterHourKey = s.lastWaterHour\n', '                    local _unused = s.lastWaterHour\n', 1)]),
    ('M16', 'the legacy bill asks the placeable directly (NOBODY is billed)', 'FIN',
     [('IrrigationManager.liveOwnerOf(system.placeable, system.ownerFarmId)', '(system.placeable ~= nil and system.placeable:getOwnerFarmId() or nil)', 1)]),
    ('M18', 'the fitted settle reads the stored owner', 'IM',
     [('    local farmId = self:syncSystemOwner(system)\n    if farmId == nil then\n        system.activeGameHoursSinceSettle = 0', '    self:syncSystemOwner(system)\n    local farmId = system.placeable ~= nil and system.placeable.ownerFarmId or 1\n    if system.ownerFarmId == nil then\n        system.activeGameHoursSinceSettle = 0', 1)]),
    ('M19', 'Irrigate Now authorises the stored owner', 'IM',
     [('    local liveOwner = IrrigationManager.liveOwnerOf(system.placeable, system.ownerFarmId)\n    if requesterFarmId == nil', '    self:syncSystemOwner(system)\n    local liveOwner = system.placeable ~= nil and system.placeable.ownerFarmId or 1\n    if requesterFarmId == nil', 1)]),
    ('M20', 'the coverage owner test reads the stored id, not the live one', 'IM',
     [('    local systemFarm = self:syncSystemOwner(system)\n    local ownerInvalid = systemFarm == nil', '    local systemFarm = system.storedFarm or 1\n    local ownerInvalid = systemFarm == nil', 1)]),
    ('M21', 'the pump search reads the pump farm stored at registration', 'IM',
     [('IrrigationManager.sourceOwner(source) == farmId then', 'source.farmId == farmId then', 1)]),
    ('M22', 'a pump row ignores its placeable (stored farm id)', 'IM',
     [('    return IrrigationManager.liveOwnerOf(source.placeable, source.farmId)\n', '    return IrrigationManager.liveOwnerOf(nil, source.farmId)\n', 1)]),
    ('M23', 'the schedule check does not sync owners', 'IM',
     [('        self:syncSystemOwner(system)\n        -- Check if water source is still valid', '        -- Check if water source is still valid', 1)]),
    ('M24', 'registration reads the placeable field, not the live owner', 'IM',
     [('    local ownerFarmId = IrrigationManager.liveOwnerOf(placeable, placeable.ownerFarmId)\n    local waterSourceId, distance = nil, nil', '    local ownerFarmId = placeable.ownerFarmId\n    local waterSourceId, distance = nil, nil', 1)]),
    ('M25', 'a pump registered with the placeable field, not the live owner', 'IM',
     [('        farmId       = IrrigationManager.liveOwnerOf(placeable, placeable.ownerFarmId),', '        farmId       = placeable.ownerFarmId,', 1)]),
    ('M26', 'the scheduled pass does not sync owners', 'IM',
     [('    local served = {}\n    self:syncAllOwners()\n    for i = 1, elapsedHours do\n        local hourKey = currentHourKey - elapsedHours + i\n        for id, system in pairs(self.systems) do\n            if self:isScheduledAtHour(system, hourKey)\n               and not', '    local served = {}\n    for i = 1, elapsedHours do\n        local hourKey = currentHourKey - elapsedHours + i\n        for id, system in pairs(self.systems) do\n            if self:isScheduledAtHour(system, hourKey)\n               and not', 1)]),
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
