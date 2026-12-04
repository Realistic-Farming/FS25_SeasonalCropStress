#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Stress and screens read the crop on the ground now; the hour runs without g_currentMission.fieldManager: does the bar catch the wrong fixes?

23 mutants, each a plausible wrong version, and each must send SCS-256-live_field_state_entry_test.lua RED:

  M1  the #254 guard is back in hourlyUpdate                    A254: no stress with the mission field manager nil
  M2  processFieldStress reads the stale field.fieldState       B256: stress follows the stale crop
  M3  the reader updates the shared field.fieldState            D256: shared update counted, stale read
  M4  no cache: a new FieldState each read                      D256: new objects after the first read
  M5  isValid is not checked                                    C256: an unreadable point resets stress
  M6  an unreadable point counts as no crop                     C256: stress reset
  M7  no bench fallback when FieldState is missing              G: nil read
  M8  HUD crop from the stale field.fieldState                  S256 HUD row crop
  M9  HUD block member stage from the stale state               S256 HUD block flag
  M10  HUD stub row stage from the stale state                  S256 HUD stub row
  M11  consultant crop from the stale state                     S256 consultant
  M12  consultant dialog crop from the stale state              S256 consultant dialog
  M13  irrigation dialog crop from the stale state              S256 irrigation dialog
  M14  PDA screen crop from the stale state                     S256 PDA screen row
  M15  PDA guest window stage from the stale state              S256 PDA guest tip
  M16  PDA guest row crop from the stale state                  S256 PDA guest row
  M17  PDA guest window crop from the stale state               S256 PDA guest no-crop tip
  M18  consultant lookup uses the mission field manager         F254 consultant
  M19  consultant dialog lookup uses the mission field manager  F254 consultant dialog
  M20  irrigation dialog lookup uses the mission field manager  F254 irrigation dialog
  M21  Courseplay uses the mission field manager                F254 Courseplay
  M22  a failed update keeps the cached object                  H: cache not dropped
  M23  no read point returns nil instead of the held state      H: no posX/posZ

M1 puts back the #254 guard. M2 to M7 break the live reader (stale read, shared object,
no cache, no isValid check, unreadable treated as no crop, no bench fallback). M8 to M17
put the stale read back in one screen each. M18 to M21 put g_currentMission.fieldManager
back in one lookup each.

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
    "MOD": os.path.join(ROOT, *['src', 'CropStressModifier.lua']),
    "HUD": os.path.join(ROOT, *['src', 'HUDOverlay.lua']),
    "CON": os.path.join(ROOT, *['src', 'CropConsultant.lua']),
    "CCD": os.path.join(ROOT, *['gui', 'CropConsultantDialog.lua']),
    "ISD": os.path.join(ROOT, *['gui', 'IrrigationScheduleDialog.lua']),
    "PDA": os.path.join(ROOT, *['src', 'ui', 'CsPDAScreen.lua']),
    "GST": os.path.join(ROOT, *['src', 'ui', 'CsRfPdaGuest.lua']),
    "CP": os.path.join(ROOT, *['src', 'CoursePlayIntegration.lua']),
}

# (id, what it does, file key, [(needle, replacement, exact count), ...])
MUTATIONS = [
    ('M1', 'the #254 guard is back in hourlyUpdate', 'MOD',
     [('    if not self.isInitialized then return end\n    -- #254:', '    if not self.isInitialized then return end\n    if g_currentMission == nil or g_currentMission.fieldManager == nil then return end\n    -- #254:', 1)]),
    ('M2', 'processFieldStress reads the stale field.fieldState', 'MOD',
     [('    local fruitTypeIndex, liveGrowthState = CropStressModifier.readFieldCrop(field)\n', '    local fruitTypeIndex, liveGrowthState = field.fieldState.fruitTypeIndex, field.fieldState.growthState\n', 1)]),
    ('M3', 'the reader updates the shared field.fieldState', 'MOD',
     [('    local state = states[field]\n', '    local state = field.fieldState\n', 1)]),
    ('M4', 'no cache: a new FieldState each read', 'MOD',
     [('        states[field] = state\n', '', 1)]),
    ('M5', 'isValid is not checked', 'MOD',
     [('    if state.isValid == false then return nil end\n', '', 1)]),
    ('M6', 'an unreadable point counts as no crop', 'MOD',
     [('    if fruitTypeIndex == nil then return end\n', '    if fruitTypeIndex == nil then fruitTypeIndex = 0 end\n', 1)]),
    ('M7', 'no bench fallback when FieldState is missing', 'MOD',
     [('        return held.fruitTypeIndex, held.growthState\n', '        return nil\n', 1)]),
    ('M8', 'HUD crop from the stale field.fieldState', 'HUD',
     [('    local fti, growthState = CropStressModifier.readFieldCrop(field)\n', '    local fti, growthState = field.fieldState.fruitTypeIndex, field.fieldState.growthState\n', 1)]),
    ('M9', 'HUD block member stage from the stale state', 'HUD',
     [('                        local mc, mg = self:resolveCrop(mf)\n', '                        local mc = self:resolveCrop(mf)\n                        local mg = mf.fieldState and mf.fieldState.growthState\n', 1)]),
    ('M10', 'HUD stub row stage from the stale state', 'HUD',
     [('                local cn, gs = self:resolveCrop(field)\n', '                local cn = self:resolveCrop(field)\n                local gs = field.fieldState and field.fieldState.growthState\n', 1)]),
    ('M11', 'consultant crop from the stale state', 'CON',
     [('    local fti = CropStressModifier.readFieldCrop(field)\n', '    local fti = field.fieldState and field.fieldState.fruitTypeIndex\n', 1)]),
    ('M12', 'consultant dialog crop from the stale state', 'CCD',
     [('    local fti = CropStressModifier.readFieldCrop(field)\n', '    local fti = field.fieldState and field.fieldState.fruitTypeIndex\n', 1)]),
    ('M13', 'irrigation dialog crop from the stale state', 'ISD',
     [('    local fti = CropStressModifier.readFieldCrop(field)\n', '    local fti = field.fieldState and field.fieldState.fruitTypeIndex\n', 1)]),
    ('M14', 'PDA screen crop from the stale state', 'PDA',
     [('            local ftiIndex   = field and CropStressModifier.readFieldCrop(field) or 0\n', '            local ftiIndex   = field and field.fieldState and field.fieldState.fruitTypeIndex or 0\n', 1)]),
    ('M15', 'PDA guest window stage from the stale state', 'GST',
     [('    local growthState = liveGrowthState or 0\n', '    local growthState = field.fieldState and field.fieldState.growthState or 0\n', 1)]),
    ('M16', 'PDA guest row crop from the stale state', 'GST',
     [('            local fti = field and CropStressModifier.readFieldCrop(field) or 0\n', '            local fti = field and field.fieldState and field.fieldState.fruitTypeIndex or 0\n', 1)]),
    ('M17', 'PDA guest window crop from the stale state', 'GST',
     [('    if field ~= nil then fti, liveGrowthState = CropStressModifier.readFieldCrop(field) end\n', '    if field ~= nil then fti, liveGrowthState = field.fieldState.fruitTypeIndex, select(2, CropStressModifier.readFieldCrop(field)) end\n', 1)]),
    ('M18', 'consultant lookup uses the mission field manager', 'CON',
     [('    -- #254: g_currentMission.fieldManager is nil in FS25; the list is g_fieldManager.fields.\n    local fields = g_fieldManager ~= nil and g_fieldManager.fields or nil\n', '    local fields = g_currentMission.fieldManager ~= nil and g_currentMission.fieldManager.fields or nil\n', 1)]),
    ('M19', 'consultant dialog lookup uses the mission field manager', 'CCD',
     [('    -- #254: g_currentMission.fieldManager is nil in FS25; the list is g_fieldManager.fields.\n    local fields = g_fieldManager ~= nil and g_fieldManager.fields or nil\n', '    local fields = g_currentMission.fieldManager ~= nil and g_currentMission.fieldManager.fields or nil\n', 1)]),
    ('M20', 'irrigation dialog lookup uses the mission field manager', 'ISD',
     [('    -- #254: g_currentMission.fieldManager is nil in FS25; the list is g_fieldManager.fields.\n    local fields = g_fieldManager ~= nil and g_fieldManager.fields or nil\n', '    local fields = g_currentMission.fieldManager ~= nil and g_currentMission.fieldManager.fields or nil\n', 1)]),
    ('M21', 'Courseplay uses the mission field manager', 'CP',
     [('    -- #254: g_currentMission.fieldManager is nil in FS25; the list is g_fieldManager.fields.\n    local fields = g_fieldManager ~= nil and g_fieldManager.fields or nil\n', '    local fields = g_currentMission.fieldManager ~= nil and g_currentMission.fieldManager.fields or nil\n', 1)]),
    ('M22', 'a failed update keeps the cached object', 'MOD',
     [('        states[field] = nil     -- the next read starts from a new object\n', '', 1)]),
    ('M23', 'no read point returns nil instead of the held state', 'MOD',
     [('        or type(field.posX) ~= "number" or type(field.posZ) ~= "number" then\n', '        then\n', 1), ('    local states = CropStressModifier._liveFieldStates\n', '    if type(field.posX) ~= "number" or type(field.posZ) ~= "number" then return nil end\n    local states = CropStressModifier._liveFieldStates\n', 1)]),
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
