#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""A field that takes drought stress stops showing Healthy: does the bar catch the wrong fixes?: does the bar catch the wrong fixes?

23 mutants, each a plausible wrong version, and each must send SCS-294-status_follows_crop_entry_test.lua RED:

  M1  the helper ignores the growth window                    potato out of its window shows Warning
  M2  an hour with no shortfall counts as stress              potato with Ta equal to Tp shows Warning
  M3  the rule is reversed                                    a short hour shows Healthy
  M4  land no farm owns is judged                             unowned land shows Warning
  M5  the switched-off gate is dropped                        Warning while the mod is off
  M6  the no-reading gate is dropped                          Warning on a field with no reading
  M7  the crop is read from the held field state              the live crop is ignored
  M8  the HUD row ignores the flag                            HUD bar stays green
  M9  the crop rule lifts Critical to Warning in the HUD      potato at 0.20 shows yellow
  M10  the HUD judges only the lead of a block                block with a stressed member
  M11  the HUD judges every member by the lead's water        a short member behind a full lead
  M12  the RF PDA status ignores the flag                     word stays Healthy
  M13  the RF PDA moisture colour ignores the flag            moisture text stays green
  M14  the RF PDA judges every member by the lead's water     a short member behind a full lead
  M15  the RF PDA glance counts a stressed field Healthy      healthy count stays
  M16  the Crop Moisture PDA counts a stressed field Healthy  healthy count stays
  M17  the Crop Moisture PDA cell status ignores the flag     word stays Healthy
  M18  a PDA block takes the lead's flag only                 block with a stressed member
  M19  the PDA row never sets the flag                        every PDA row stays Healthy
  M20  the HUD rebuild opens no read scope                    two reads per field
  M21  the HUD rebuild leaves its scope open                  a held read outlives the rebuild
  M22  the RF PDA block takes the last member's flag          first member stressed, last not
  M23  a crop with no Ky is judged                            rice with a short hour shows Warning

Each mutant is one plausible wrong version of the change. Selection: the whole suite via
run-tests.mjs.

Selection: run-tests.mjs (the whole suite). A stale .bak next to a source means an earlier run was
killed mid-mutant; the script refuses to start until it is restored by hand.

Every edit asserts it LANDED by exact occurrence count. Restore is proved by sha256.
A mutation that fails to apply aborts rather than reporting a survivor. A bar that
crashes (a Lua error) counts as red, and its line is printed.

Run from tools/test:  python3 mutate_scs294_status_follows_crop.py   (--list prints the ids; --only M1,M3 runs some)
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
BAR = 'SCS-294-status_follows_crop_entry_test.lua'
SELECT = []
BAR_RE = re.compile(re.escape(BAR) + r"([^\n(]*)\((\d+) passed, (\d+) failed")
FILES = {
    "MOD": os.path.join(ROOT, *['src', 'CropStressModifier.lua']),
    "WB": os.path.join(ROOT, *['src', 'WaterBalance.lua']),
    "MGR": os.path.join(ROOT, *['src', 'CropStressManager.lua']),
    "HUD": os.path.join(ROOT, *['src', 'HUDOverlay.lua']),
    "RF": os.path.join(ROOT, *['src', 'ui', 'CsRfPdaGuest.lua']),
    "PDA": os.path.join(ROOT, *['src', 'ui', 'CsPDAScreen.lua']),
}

# (id, what it does, file key, [(needle, replacement, exact count), ...])
MUTATIONS = [
    ('M1', 'the helper ignores the growth window', 'MOD',
     [('    if not inWindow or window == nil then return false end\n    return CropStressModifier.droughtRuleActive', '    if window == nil then return false end\n    return CropStressModifier.droughtRuleActive', 1)]),
    ('M2', 'an hour with no shortfall counts as stress', 'WB',
     [('return tp == tp and ta == ta and tp > 0 and tp - ta > tp * WaterBalance.SHORT_TOLERANCE', 'return tp == tp and ta == ta and tp > 0 and tp - ta >= 0', 1)]),
    ('M3', 'the rule is reversed', 'WB',
     [('return tp == tp and ta == ta and tp > 0 and tp - ta > tp * WaterBalance.SHORT_TOLERANCE', 'return tp == tp and ta == ta and tp > 0 and tp - ta <= 0', 1)]),
    ('M4', 'land no farm owns is judged', 'MOD',
     [('    if not self:isLandOwned(field, fieldId) then return false end\n    local fruitTypeIndex, growthState', '    local fruitTypeIndex, growthState', 1)]),
    ('M5', 'the switched-off gate is dropped', 'MGR',
     [('    if self:isSwitchedOff() then return false end\n    if self.stressModifier == nil or type(moisture)', '    if self.stressModifier == nil or type(moisture)', 1)]),
    ('M6', 'the no-reading gate is dropped', 'MGR',
     [('    if data ~= nil and data.aggregateState == "UNAVAILABLE" then return false end\n', '', 1)]),
    ('M7', 'the crop is read from the held field state', 'MOD',
     [('local fruitTypeIndex, growthState = CropStressModifier.readFieldCrop(field)\n    if fruitTypeIndex == nil or fruitTypeIndex == 0 then return false end\n    local fruitType = g_fruitTypeManager ~= nil and g_fruitTypeManager:getFruitTypeByIndex(fruitTypeIndex)\n    if not fruitType', 'local fruitTypeIndex, growthState = field.fieldState.fruitTypeIndex, field.fieldState.growthState\n    if fruitTypeIndex == nil or fruitTypeIndex == 0 then return false end\n    local fruitType = g_fruitTypeManager ~= nil and g_fruitTypeManager:getFruitTypeByIndex(fruitTypeIndex)\n    if not fruitType', 1)]),
    ('M8', 'the HUD row ignores the flag', 'HUD',
     [('self:getRowMoistureColor(moisture, row.stressingNow)', 'self:getMoistureColor(moisture)', 1)]),
    ('M9', 'the crop rule lifts Critical to Warning in the HUD', 'HUD',
     [('if stressingNow == true and color == HUDOverlay.COLOR_HEALTHY then', 'if stressingNow == true then', 1)]),
    ('M10', 'the HUD judges only the lead of a block', 'HUD',
     [('if entry.memberIds ~= nil and #entry.memberIds > 1 then\n        for _, mid in ipairs(entry.memberIds) do\n            if mgr:isFieldStressing', 'if false then\n        for _, mid in ipairs(entry.memberIds) do\n            if mgr:isFieldStressing', 1)]),
    ('M11', "the HUD judges every member by the lead's water", 'HUD',
     [('if mgr:isFieldStressing(mid, mgr:getMoisture(mid)) then return true end', 'if mgr:isFieldStressing(entry.fieldId, mgr:getMoisture(mid)) then return true end', 1)]),
    ('M12', 'the RF PDA status ignores the flag', 'RF',
     [('moistureStatus(minMoist, anyStressing)', 'moistureStatus(minMoist)', 1)]),
    ('M13', 'the RF PDA moisture colour ignores the flag', 'RF',
     [('moistureColor(minMoist, anyStressing)', 'moistureColor(minMoist)', 1)]),
    ('M14', "the RF PDA judges every member by the lead's water", 'RF',
     [('isStressing(mgr, fid, moisture) then anyStressing = true end', 'isStressing(mgr, members[1], moisture) then anyStressing = true end', 1)]),
    ('M15', 'the RF PDA glance counts a stressed field Healthy', 'RF',
     [('if m >= 0.40 and not isStressing(mgr, fid, m) then', 'if m >= 0.40 then', 1)]),
    ('M16', 'the Crop Moisture PDA counts a stressed field Healthy', 'PDA',
     [('if m >= 0.40 and not stressing then healthy = healthy + 1', 'if m >= 0.40 then healthy = healthy + 1', 1)]),
    ('M17', 'the Crop Moisture PDA cell status ignores the flag', 'PDA',
     [('getMoistureStatus(row.moisture, row.stressing)', 'getMoistureStatus(row.moisture)', 1)]),
    ('M18', "a PDA block takes the lead's flag only", 'PDA',
     [('                            if m.stressing then row.stressing = true end\n', '', 1)]),
    ('M19', 'the PDA row never sets the flag', 'PDA',
     [('and mgr:isFieldStressing(fid, moisture) == true or false,', 'and false or false,', 1)]),
    ('M20', 'the HUD rebuild opens no read scope', 'HUD',
     [('    if ownScope then CropStressModifier.beginCropReadScope() end\n', '', 1)]),
    ('M21', 'the HUD rebuild leaves its scope open', 'HUD',
     [('    if ownScope then CropStressModifier.endCropReadScope() end\n', '', 1)]),
    ('M22', "the RF PDA block takes the last member's flag", 'RF',
     [('isStressing(mgr, fid, moisture) then anyStressing = true end', 'isStressing(mgr, fid, moisture) then anyStressing = true else anyStressing = false end', 1)]),
    ('M23', 'a crop with no Ky is judged', 'MOD',
     [('if window == nil or (tonumber(window.ky) or 0) <= 0 then return false end\n    local mgr', 'if window == nil then return false end\n    local mgr', 1)]),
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
