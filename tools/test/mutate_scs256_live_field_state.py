#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Stress and screens read the crop on the ground now, and an unread point is not "no crop": does the bar catch the wrong fixes?

39 mutants, each a plausible wrong version, and each must send SCS-256-live_field_state_entry_test.lua RED:

  M1   processFieldStress reads the stale field.fieldState
  M2   the reader updates the shared field.fieldState
  M3   no cache: a new FieldState each read
  M4   isValid is not checked
  M5   an unreadable point counts as no crop
  M6   no bench fallback when FieldState is missing
  M7   HUD crop from the stale field.fieldState
  M8   HUD block member stage from the stale state
  M9   HUD stub row stage from the stale state
  M10  consultant crop from the stale state
  M11  consultant dialog crop from the stale state
  M12  irrigation dialog crop from the stale state
  M13  PDA screen crop from the stale state
  M14  PDA guest window stage from the stale state
  M15  PDA guest row crop from the stale state
  M16  PDA guest window crop from the stale state
  M17  a failed update keeps the cached object
  M18  no read point returns nil instead of the held state
  M19  HUD: an unread point shows as Fallow
  M20  consultant: an unread point shows as Fallow
  M21  consultant dialog: an unread point shows as Fallow
  M22  irrigation dialog: an unread point shows as Fallow
  M23  PDA screen: unread becomes 0 through "or 0" (the review finding)
  M24  PDA screen: an unread field goes to the name function, which says no crop
  M25  PDA guest tip: an unread member of a block is not looked at
  M26  PDA guest Next line: the caller does not pass the block members
  M27  PDA guest row: unread becomes 0 through "or 0" (the review finding)
  M28  PDA guest window: unread answers "has no crop"
  M29  PDA guest tip: unread gets the No crop line
  M30  HUD block: an unread member makes the block Mixed
  M31  HUD block: an unread lead is not replaced by a read member
  M32  HUD block: no crop plus unread reads as Fallow
  M33  HUD block: an unread lead is forgotten
  M34  PDA screen block: an unread member makes the block Mixed
  M35  PDA screen block: an unread lead is not replaced
  M36  PDA screen block: no crop plus unread reads as no crop
  M37  PDA guest block: a block with only unread members reads "-"
  M38  PDA guest block: no crop plus unread reads "-"
  M39  PDA guest block: one unread member hides a read crop

Selection: run-tests.mjs (the whole suite). A stale .bak next to a source means an earlier run was
killed mid-mutant; the script refuses to start until it is restored by hand.

Every edit asserts it LANDED by exact occurrence count. Restore is proved by sha256.
A mutation that fails to apply aborts rather than reporting a survivor. A bar that
crashes (a Lua error) counts as red, and its line is printed.

Run from tools/test:  python3 mutate_scs256_live_field_state.py   (--list prints the ids; --only M1,M3 runs some)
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
BAR = 'SCS-256-live_field_state_entry_test.lua'
SELECT = []
BAR_RE = re.compile(re.escape(BAR) + r"([^\n(]*)\((\d+) passed, (\d+) failed")
FILES = {
    'MOD': os.path.join(ROOT, *['src', 'CropStressModifier.lua']),
    'HUD': os.path.join(ROOT, *['src', 'HUDOverlay.lua']),
    'CON': os.path.join(ROOT, *['src', 'CropConsultant.lua']),
    'CCD': os.path.join(ROOT, *['gui', 'CropConsultantDialog.lua']),
    'ISD': os.path.join(ROOT, *['gui', 'IrrigationScheduleDialog.lua']),
    'PDA': os.path.join(ROOT, *['src', 'ui', 'CsPDAScreen.lua']),
    'GST': os.path.join(ROOT, *['src', 'ui', 'CsRfPdaGuest.lua']),
}

# (id, what it does, file key, [(needle, replacement, exact count), ...])
MUTATIONS = [
    ('M1', 'processFieldStress reads the stale field.fieldState', 'MOD',
     [('    local fruitTypeIndex, liveGrowthState = CropStressModifier.readFieldCrop(field)\n', '    local fruitTypeIndex, liveGrowthState = field.fieldState.fruitTypeIndex, field.fieldState.growthState\n', 1)]),
    ('M2', 'the reader updates the shared field.fieldState', 'MOD',
     [('    local state = states[field]\n', '    local state = field.fieldState\n', 1)]),
    ('M3', 'no cache: a new FieldState each read', 'MOD',
     [('        states[field] = state\n', '', 1)]),
    ('M4', 'isValid is not checked', 'MOD',
     [('    if state.isValid == false then return nil end\n', '', 1)]),
    ('M5', 'an unreadable point counts as no crop', 'MOD',
     [('    if fruitTypeIndex == nil then return end\n', '    if fruitTypeIndex == nil then fruitTypeIndex = 0 end\n', 1)]),
    ('M6', 'no bench fallback when FieldState is missing', 'MOD',
     [('        return held.fruitTypeIndex, held.growthState\n', '        return nil\n', 1)]),
    ('M7', 'HUD crop from the stale field.fieldState', 'HUD',
     [('    local fti, growthState = CropStressModifier.readFieldCrop(field)\n', '    local fti, growthState = field.fieldState.fruitTypeIndex, field.fieldState.growthState\n', 1)]),
    ('M8', 'HUD block member stage from the stale state', 'HUD',
     [('                        local mc, mg = self:resolveCrop(mf)\n', '                        local mc = self:resolveCrop(mf)\n                        local mg = mf.fieldState and mf.fieldState.growthState\n', 1)]),
    ('M9', 'HUD stub row stage from the stale state', 'HUD',
     [('                local cn, gs = self:resolveCrop(field)\n', '                local cn = self:resolveCrop(field)\n                local gs = field.fieldState and field.fieldState.growthState\n', 1)]),
    ('M10', 'consultant crop from the stale state', 'CON',
     [('    local fti = CropStressModifier.readFieldCrop(field)\n', '    local fti = field.fieldState and field.fieldState.fruitTypeIndex\n', 1)]),
    ('M11', 'consultant dialog crop from the stale state', 'CCD',
     [('    local fti = CropStressModifier.readFieldCrop(field)\n', '    local fti = field.fieldState and field.fieldState.fruitTypeIndex\n', 1)]),
    ('M12', 'irrigation dialog crop from the stale state', 'ISD',
     [('    local fti = CropStressModifier.readFieldCrop(field)\n', '    local fti = field.fieldState and field.fieldState.fruitTypeIndex\n', 1)]),
    ('M13', 'PDA screen crop from the stale state', 'PDA',
     [('ftiIndex = CropStressModifier.readFieldCrop(field) end', 'ftiIndex = field.fieldState.fruitTypeIndex end', 1)]),
    ('M14', 'PDA guest window stage from the stale state', 'GST',
     [('    local growthState = liveGrowthState or 0\n', '    local growthState = field.fieldState and field.fieldState.growthState or 0\n', 1)]),
    ('M15', 'PDA guest row crop from the stale state', 'GST',
     [('if field ~= nil then fti = CropStressModifier.readFieldCrop(field) end', 'if field ~= nil then fti = field.fieldState.fruitTypeIndex end', 1)]),
    ('M16', 'PDA guest window crop from the stale state', 'GST',
     [('    if field ~= nil then fti, liveGrowthState = CropStressModifier.readFieldCrop(field) end\n', '    if field ~= nil then fti, liveGrowthState = field.fieldState.fruitTypeIndex, select(2, CropStressModifier.readFieldCrop(field)) end\n', 1)]),
    ('M17', 'a failed update keeps the cached object', 'MOD',
     [('        states[field] = nil     -- the next read starts from a new object\n', '', 1)]),
    ('M18', 'no read point returns nil instead of the held state', 'MOD',
     [('        or type(field.posX) ~= "number" or type(field.posZ) ~= "number" then\n', '        then\n', 1), ('    local states = CropStressModifier._liveFieldStates\n', '    if type(field.posX) ~= "number" or type(field.posZ) ~= "number" then return nil end\n    local states = CropStressModifier._liveFieldStates\n', 1)]),
    ('M19', 'HUD: an unread point shows as Fallow', 'HUD',
     [('    if fti == nil then return CropStressModifier.UNREAD_CROP, nil end   -- not "no crop"\n', '    if fti == nil then fti = 0 end\n', 1)]),
    ('M20', 'consultant: an unread point shows as Fallow', 'CON',
     [('    if fti == nil then return CropStressModifier.UNREAD_CROP end   -- not "Fallow"\n', '    if fti == nil then return "Fallow" end\n', 1)]),
    ('M21', 'consultant dialog: an unread point shows as Fallow', 'CCD',
     [('    if fti == nil then return CropStressModifier.UNREAD_CROP end   -- not "Fallow"\n', '    if fti == nil then return "Fallow" end\n', 1)]),
    ('M22', 'irrigation dialog: an unread point shows as Fallow', 'ISD',
     [('    if fti == nil then return CropStressModifier.UNREAD_CROP end   -- not "Fallow"\n', '    if fti == nil then return "Fallow" end\n', 1)]),
    ('M23', 'PDA screen: unread becomes 0 through "or 0" (the review finding)', 'PDA',
     [('ftiIndex = CropStressModifier.readFieldCrop(field) end', 'ftiIndex = CropStressModifier.readFieldCrop(field) or 0 end', 1)]),
    ('M24', 'PDA screen: an unread field goes to the name function, which says no crop', 'PDA',
     [('ftiIndex == nil and CropStressModifier.UNREAD_CROP or getCropName(ftiIndex)', 'getCropName(ftiIndex)', 1)]),
    ('M25', 'PDA guest tip: an unread member of a block is not looked at', 'GST',
     [('    if hasCrop == false and memberIds ~= nil then\n', '    if false then\n', 1)]),
    ('M26', 'PDA guest Next line: the caller does not pass the block members', 'GST',
     [('CsRfPdaGuest.buildNextStepLine(fieldId, members)', 'CsRfPdaGuest.buildNextStepLine(fieldId)', 1)]),
    ('M27', 'PDA guest row: unread becomes 0 through "or 0" (the review finding)', 'GST',
     [('if field ~= nil then fti = CropStressModifier.readFieldCrop(field) end', 'if field ~= nil then fti = CropStressModifier.readFieldCrop(field) or 0 end', 1)]),
    ('M28', 'PDA guest window: unread answers "has no crop"', 'GST',
     [('        return false, nil, nil, 0\n', '        return false, nil, false, 0\n', 1)]),
    ('M29', 'PDA guest tip: unread gets the No crop line', 'GST',
     [('    if hasCrop == false then\n', '    if not hasCrop then\n', 1)]),
    ('M30', 'HUD block: an unread member makes the block Mixed', 'HUD',
     [('                        if mc == CropStressModifier.UNREAD_CROP then\n                            unread = true\n                        elseif', '                        if', 1)]),
    ('M31', 'HUD block: an unread lead is not replaced by a read member', 'HUD',
     [('                        elseif cropName == CropStressModifier.UNREAD_CROP then\n                            cropName = mc\n', '', 1)]),
    ('M32', 'HUD block: no crop plus unread reads as Fallow', 'HUD',
     [('            if unread and cropName == "Fallow" then cropName = CropStressModifier.UNREAD_CROP end\n', '', 1)]),
    ('M33', 'HUD block: an unread lead is forgotten', 'HUD',
     [('            local unread = cropName == CropStressModifier.UNREAD_CROP\n', '            local unread = false\n', 1)]),
    ('M34', 'PDA screen block: an unread member makes the block Mixed', 'PDA',
     [('                            if m.cropName == CropStressModifier.UNREAD_CROP then\n                                unread = true\n                            elseif', '                            if', 1)]),
    ('M35', 'PDA screen block: an unread lead is not replaced', 'PDA',
     [('                            elseif row.cropName == CropStressModifier.UNREAD_CROP then\n                                row.cropName = m.cropName\n', '', 1)]),
    ('M36', 'PDA screen block: no crop plus unread reads as no crop', 'PDA',
     [('                    if unread and row.cropName == getCropName(0) then row.cropName = CropStressModifier.UNREAD_CROP end\n', '', 1)]),
    ('M37', 'PDA guest block: a block with only unread members reads "-"', 'GST',
     [('        if cropUnread and (cropName == nil or cropName == "-") then\n', '        if cropUnread and cropName == "-" then\n', 1)]),
    ('M38', 'PDA guest block: no crop plus unread reads "-"', 'GST',
     [('        if cropUnread and (cropName == nil or cropName == "-") then\n', '        if cropUnread and cropName == nil then\n', 1)]),
    ('M39', 'PDA guest block: one unread member hides a read crop', 'GST',
     [('        if cropUnread and (cropName == nil or cropName == "-") then\n', '        if cropUnread then\n', 1)]),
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
