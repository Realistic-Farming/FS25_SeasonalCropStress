#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""#262: a mowed forage crop takes the drought loss the screens show: does the bar catch the wrong fixes?

19 mutants, each a plausible wrong version, and each must send SCS-262-mower_drought_loss_entry_test.lua RED:

  M1  the cut is noted outside a mower frame                             a cut by another caller is reduced
  M2  the noted cut is not used up                                       a second multiplier call is reduced too
  M3  any fruit takes the noted cut                                      a multiplier for another fruit is reduced
  M4  every fruit with a drought window (D1 (b))                         wheat mowed to straw is reduced
  M5  alfalfa and clover included before their check (D5 (a))            A8c
  M6  the field gate reads lastFruitTypeIndex (not saved)                a cut before the first hour after load is not reduced
  M7  a keep threshold other than the cutter's                           stress 0.02 is not reduced
  M8  no pcall round this mod's keep lookup                              an error stops the cut
  M9  no pcall round the cut note                                        an error stops the cut
  M10  the charge at a corner, not the footprint centre                  the border row reads the wrong farmland
  M11  the frame is not closed at the end event                          a later cut outside a frame is reduced
  M12  no land check at the cut                                          a cut on mission or NPC land is reduced (A8d)
  M13  installed once per process (no install at a later mission start)  the restore row
  M14  applies on clients too                                            A7
  M15  no check for a layer that is already this mod's                   a second start adds a layer
  M16  the multiplier layer keeps the class method it saw at install     a later class wrap by another mod is skipped
  M17  no frame sweep at the end of each frame update                    a frame left open by an error charges a later cut
  M18  every normal-play reason logs every 2 s                           log spam on mission land
  M19  the multiplier layer puts itself back after the class lookup      another mod's later instance wrapper is removed (in-game finding)

M1 to M12 are the wrong builds of the spec that apply to this design (the lever is the
harvest multiplier inside the cut). Not run, and why: "reduce dropArea.litersToDrop
after the cut", "write conversionFactor" and "use lastInputFruitType" belong to designs
this build does not use; "wrap processMowerArea" is a different build, not a text edit
(the bar's saved mower keeps its load-time pointer, so such a build reduces only the
spawned mower); "gate on the local farm" has no code to mutate (the bar's owner-farm row
covers it).

Selection: run-tests.mjs (the whole suite). A stale .bak next to a source means an earlier run was
killed mid-mutant; the script refuses to start until it is restored by hand.

Every edit asserts it LANDED by exact occurrence count. Restore is proved by sha256.
A mutation that fails to apply aborts rather than reporting a survivor. A bar that
crashes (a Lua error) counts as red, and its line is printed.

Run from tools/test:  python3 mutate_scs262_mower_loss.py   (--list prints the ids; --only M1,M3 runs some)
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
BAR = 'SCS-262-mower_drought_loss_entry_test.lua'
SELECT = []
BAR_RE = re.compile(re.escape(BAR) + r"([^\n(]*)\((\d+) passed, (\d+) failed")
FILES = {
    "CSM": os.path.join(ROOT, *['src', 'CropStressModifier.lua']),
    "MAIN": os.path.join(ROOT, *['main.lua']),
    "RG": os.path.join(ROOT, *['src', 'ReleaseGate.lua']),
}

# (id, what it does, file key, [(needle, replacement, exact count), ...])
MUTATIONS = [
    ('M1', 'the cut is noted outside a mower frame', 'CSM',
     [('    if vehicle == nil or g_server == nil then return end\n', '    if g_server == nil then return end\n', 1)]),
    ('M2', 'the noted cut is not used up', 'CSM',
     [('            if cut ~= nil then\n                CropStressModifier._mowerCut = nil\n', '            if cut ~= nil then\n', 1)]),
    ('M3', 'any fruit takes the noted cut', 'CSM',
     [('                if cut.fruit == fruitTypeIndex and type(r[1]) == "number" then\n', '                if type(r[1]) == "number" then\n', 1)]),
    ('M4', 'every fruit with a drought window (D1 (b))', 'CSM',
     [('    if not CropStressModifier.isMowerForage(fruitTypeIndex) then return end\n', '    if CropStressModifier.getCropWindow((g_fruitTypeManager:getFruitTypeByIndex(fruitTypeIndex) or {}).name) == nil then return end\n', 1)]),
    ('M5', 'alfalfa and clover included before their check (D5 (a))', 'CSM',
     [('CropStressModifier.MOWER_FORAGE = { grass = true }\n', 'CropStressModifier.MOWER_FORAGE = { grass = true, alfalfa = true, clover = true }\n', 1)]),
    ('M6', 'the field gate reads lastFruitTypeIndex (not saved)', 'CSM',
     [('and mowerFieldCrop(field) ~= fruitTypeIndex then\n', 'and sm.lastFruitTypeIndex[fieldId] ~= fruitTypeIndex then\n', 1)]),
    ('M7', "a keep threshold other than the cutter's", 'CSM',
     [('    if stress <= 0.01 then return 1, "stress at or below 0.01", fieldId, stress end\n', '    if stress <= 0.05 then return 1, "stress at or below 0.01", fieldId, stress end\n', 1)]),
    ('M8', "no pcall round this mod's keep lookup", 'CSM',
     [('                    local ok, keep = pcall(mowerKeepForCut, cut)\n', '                    local ok, keep = true, mowerKeepForCut(cut)\n', 1)]),
    ('M9', 'no pcall round the cut note', 'CSM',
     [('            pcall(noteMowerCut, fruitTypeIndex, r[1], xw, zw, xh, zh, pre)\n', '            noteMowerCut(fruitTypeIndex, r[1], xw, zw, xh, zh, pre)\n', 1)]),
    ('M10', 'the charge at a corner, not the footprint centre', 'CSM',
     [('x = (xw + xh) / 2, z = (zw + zh) / 2', 'x = xh, z = zh', 1)]),
    ('M11', 'the frame is not closed at the end event', 'CSM',
     [('        local w = Utils.prependedFunction(endFn, function()\n            CropStressModifier._mowerFrame = nil\n', '        local w = Utils.prependedFunction(endFn, function()\n', 1)]),
    ('M12', 'no land check at the cut', 'CSM',
     [('    if mgr.isFarmlandPlayerOwned ~= nil\n       and g_farmlandManager ~= nil and g_farmlandManager.farmlandMapping ~= nil\n       and not mgr.isFarmlandPlayerOwned(fieldId) then\n        return 1, "mission or NPC land, no loss", fieldId\n', '    if false then\n        return 1, "mission or NPC land, no loss", fieldId\n', 1)]),
    ('M13', 'installed once per process (no install at a later mission start)', 'MAIN',
     [('        CropStressModifier.installMowerHook(self)\n    end\nend)\n\n-- 8. Multiplayer', '        if CropStressModifier._mowerHookMission == nil then CropStressModifier.installMowerHook(self) end\n    end\nend)\n\n-- 8. Multiplayer', 1)]),
    ('M14', 'applies on clients too', 'CSM',
     [('    if vehicle == nil or g_server == nil then return end\n', '    if vehicle == nil then return end\n', 1)]),
    ('M15', "no check for a layer that is already this mod's", 'CSM',
     [('    if not wrappers[cutFn] then\n', '    if true then\n', 1)]),
    ('M16', 'the multiplier layer keeps the class method it saw at install', 'CSM',
     [('            local original = instanceFn\n            if original == nil then\n', '            local original = instanceFn or multFn\n            if original == nil then\n', 1)]),
    ('M17', 'no frame sweep at the end of each frame update', 'MAIN',
     [('    if CropStressModifier ~= nil then\n        CropStressModifier._mowerFrame = nil\n        CropStressModifier._mowerCut = nil\n    end\nend)\n\n-- 4. Draw hook', 'end)\n\n-- 4. Draw hook', 1)]),
    ('M18', 'every normal-play reason logs every 2 s', 'CSM',
     [('        local quiet = CropStressModifier.MOWER_QUIET_REASONS[reason] == true\n', '        local quiet = false\n', 1)]),
    ('M19', 'the multiplier layer puts itself back after the class lookup', 'CSM',
     [('                rawset(self, "getHarvestScaleMultiplier", current)\n', '                rawset(self, "getHarvestScaleMultiplier", w)\n', 1)]),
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
