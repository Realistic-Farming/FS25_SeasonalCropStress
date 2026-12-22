#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""#262 part-mowed field: each part keeps its own drought stress: does the bar catch the wrong fixes?

35 mutants, each a plausible wrong version, and each must send SCS-262-part_mowed_field_entry_test.lua RED:

  M1  no ledger (the mower hook alone)                            order (ii), whole-field display, regrowth charges
  M2  charge the centre cell's own cohort always (no prior)       PM16, PM22
  M3  S0's sample stays on the mowed label                        PM21, PM1
  M4  no 2 % floor for the shown value                            PM3 with a corner
  M5  unsigned cell indices in the unpack                         PM8 negative cells
  M6  fold without the same-state rule                            PM17
  M7  no mulcher input                                            PM18
  M8  the open cohort from the hourly read (no live read)         PM19
  M9  a reset in one part resets every part                       PM1, PM2
  M10  the ledger runs on clients                                 PM13
  M11  a regrown part that is cut again reopens (no closed flag)  PM2
  M12  the ledger is not installed by the restore barrier         PM8
  M13  csForceStress keeps the ledger                             PM14
  M14  S0's last state read after the cut                         PM17 (a false reset of the standing part)
  M15  the cutter does not charge the part                        PM6
  M16  a prior falls back to S0 when it was cleared               PM2 second cut
  M17  a ledger starts whatever the kept field's crop             PM24 (grass beside a wheat field)
  M18  cells outside the kept field's polygon are marked          PM24
  M19  the label pixel cut without a cell centre is not marked    PM25 (exploit (i) through a narrow pass at the label)
  M20  the label check also gates a part's charge                 PM25 (a bare label stops every charge)
  M21  a ready centre in the label's cell charges the label mark  PM26 (a pass over an off-centre label)
  M22  the centre mark takes the label mark's part as its prior   PM26 (the same, a period later)
  M23  the prior without reading the label point                  PM26 (regrown, cut before the next hour)
  M24  only a cut label point counts                              PM26 (the label regrowing at 2)
  M25  the parts of a field on land with no owning farm are kept   a mission field keeps and shows part stress (LG2, LG3)

M1 is the build without the ledger (the mower hook alone). M2 to M16 are the spec's
wrong builds and the faults found while building. Not run: "multi-point majority read"
and "one regrowth slot" are other designs, not text edits.

Selection: run-tests.mjs (the whole suite). A stale .bak next to a source means an earlier run was
killed mid-mutant; the script refuses to start until it is restored by hand.

Every edit asserts it LANDED by exact occurrence count. Restore is proved by sha256.
A mutation that fails to apply aborts rather than reporting a survivor. A bar that
crashes (a Lua error) counts as red, and its line is printed.

Run from tools/test:  python3 mutate_scs262_part_mowed.py   (--list prints the ids; --only M1,M3 runs some)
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
BAR = 'SCS-262-part_mowed_field_entry_test.lua'
SELECT = []
BAR_RE = re.compile(re.escape(BAR) + r"([^\n(]*)\((\d+) passed, (\d+) failed")
FILES = {
    "FL": os.path.join(ROOT, *['src', 'ForageLedger.lua']),
    "CSM": os.path.join(ROOT, *['src', 'CropStressModifier.lua']),
    "SLH": os.path.join(ROOT, *['src', 'SaveLoadHandler.lua']),
    "MGR": os.path.join(ROOT, *['src', 'CropStressManager.lua']),
}

# (id, what it does, file key, [(needle, replacement, exact count), ...])
MUTATIONS = [
    ('M1', 'no ledger (the mower hook alone)', 'FL',
     [('function ForageLedger.isLive()\n    if g_server == nil then return false end\n', 'function ForageLedger.isLive()\n    if true then return false end\n', 1)]),
    ('M2', "charge the centre cell's own cohort always (no prior)", 'FL',
     [('        if ready then id = entry ~= nil and entry.c or L.s0\n', '        if true then id = entry ~= nil and entry.c or L.s0\n', 1)]),
    ('M3', "S0's sample stays on the mowed label", 'FL',
     [('            if id == L.s0 then moveS0Sample(sm, L, field, fieldId) else moveCohortSample(L, id, key) end\n', '            if id == L.s0 then else moveCohortSample(L, id, key) end\n', 1)]),
    ('M4', 'no 2 % floor for the shown value', 'FL',
     [('ForageLedger.MIN_SHOWN_SHARE = 0.02', 'ForageLedger.MIN_SHOWN_SHARE = 0', 1)]),
    ('M5', 'unsigned cell indices in the unpack', 'FL',
     [('rest:match("^(%-?%d+),(%-?%d+),(%d+),(%-?%d+),([^,]+)$")', 'rest:match("^(%d+),(%d+),(%d+),(%-?%d+),([^,]+)$")', 1)]),
    ('M6', 'fold without the same-state rule', 'FL',
     [('           and c.lgs ~= nil and c.lgs == big.lgs then\n', '           then\n', 1)]),
    ('M7', 'no mulcher input', 'CSM',
     [('            if pre ~= nil then pcall(ForageLedger.afterCut, pre, r[1]) end\n            return unpack(r, 1, r.n)\n        end\n        wrappers[w] = true\n        FSDensityMapUtil.updateMulcherArea = w\n', '            return unpack(r, 1, r.n)\n        end\n        wrappers[w] = true\n        FSDensityMapUtil.updateMulcherArea = w\n', 1)]),
    ('M8', 'the open cohort from the hourly read (no live read)', 'FL',
     [('        if fti ~= nil and fti == L.fti and ForageLedger.isCut(fti, gs) then open = id\n        elseif fti ~= nil then c.opened = false end\n', '        open = id\n', 1)]),
    ('M9', 'a reset in one part resets every part', 'FL',
     [('                if c.lgs ~= nil and ForageLedger.isCut(L.fti, c.lgs) and gs < c.lgs then\n                    resetSums(c)\n', '                if c.lgs ~= nil and ForageLedger.isCut(L.fti, c.lgs) and gs < c.lgs then\n                    for _, o in pairs(L.cohorts) do resetSums(o) end\n', 1)]),
    ('M10', 'the ledger runs on clients', 'FL',
     [('function ForageLedger.isLive()\n    if g_server == nil then return false end\n', 'function ForageLedger.isLive()\n', 1)]),
    ('M11', 'a regrown part that is cut again reopens (no closed flag)', 'FL',
     [('    if id == nil or id == L.s0 or not L.cohorts[id].opened then return nil end\n', '    if id == nil or id == L.s0 then return nil end\n', 1)]),
    ('M12', 'the ledger is not installed by the restore barrier', 'SLH',
     [('                        ForageLedger.unpack(stressModifier, fieldId, f.forageLedger, fieldObj)\n', '', 1)]),
    ('M13', 'csForceStress keeps the ledger', 'CSM',
     [('    if ForageLedger ~= nil then ForageLedger.clear(self, fieldId) end\n    self.forced[fieldId] = true', '    self.forced[fieldId] = true', 1)]),
    ('M14', "S0's last state read after the cut", 'FL',
     [('        L = startSplit(sm, fieldId, field, cell.fti, cell.gs, poly)\n', '        L = startSplit(sm, fieldId, field, cell.fti, gsAfter, poly)\n', 1)]),
    ('M15', 'the cutter does not charge the part', 'CSM',
     [('            if partStress ~= nil and forage.charge.fieldId == fieldId then stress = partStress else partStress = nil end\n', '            partStress = nil\n', 1)]),
    ('M16', 'a prior falls back to S0 when it was cleared', 'FL',
     [('        else id = entry ~= nil and (entry.p or entry.c) or L.s0 end\n', '        else id = entry ~= nil and entry.p or L.s0 end\n', 1)]),
    ('M17', "a ledger starts whatever the kept field's crop", 'FL',
     [('        if fti ~= cell.fti then return end\n        local poly = polygonOf(field)\n', '        local poly = polygonOf(field)\n', 1)]),
    ('M18', "cells outside the kept field's polygon are marked", 'FL',
     [('    if not insideField(L, centreOf(cell.cx), centreOf(cell.cz)) then return end\n', '', 1)]),
    ('M19', 'the label pixel cut without a cell centre is not marked', 'FL',
     [('    local label = pre.label\n    if label ~= nil then\n', '    local label = nil\n    if label ~= nil then\n', 1)]),
    ('M20', "the label check also gates a part's charge", 'CSM',
     [('    if (charge == nil or charge.fieldId ~= fieldId) and mowerFieldCrop(field) ~= fruitTypeIndex then\n', '    if mowerFieldCrop(field) ~= fruitTypeIndex then\n', 1)]),
    ('M21', "a ready centre in the label's cell is charged the label mark's part", 'FL',
     [('            and not labelAhead(field, cellOf(mx), cellOf(mz), useFruit)\n', '', 1)]),
    ('M22', "the centre mark takes the label mark's part as its prior", 'FL',
     [('    if cell.behindLabel and entry ~= nil then prev = entry.p or prev end\n', '', 1)]),
    ('M23', "the label's cell is charged the prior without reading the label point", 'FL',
     [('    return fti == fruit and not ForageLedger.isReady(fti, gs)\n', '    return true\n', 1)]),
    ('M24', 'only a cut label point counts, not a regrowing one', 'FL',
     [('    return fti == fruit and not ForageLedger.isReady(fti, gs)\n', '    return fti == fruit and ForageLedger.isCut(fti, gs)\n', 1)]),
    ('M25', 'the parts of a field on land with no owning farm are kept', 'CSM',
     [('and not self:showsLoss(fieldId) then\n                ForageLedger.dropToField', 'and false then\n                ForageLedger.dropToField', 1)]),
    ('M26', 'a regrowth does not reset the sums of its part', 'FL',
     [('local function resetSums(c)\n    c.tp, c.d, c.forced = 0, 0, nil\nend', 'local function resetSums(c)\nend', 1)]),
    ('M27', "the field's shortfall is not added to a part's sums", 'FL',
     [('                        c.d = c.d + dAdd\n', '', 1)]),
    ('M28', "S0 starts the split with no sums (not the field's)", 'FL',
     [('{ tp = sm.sumTp[fieldId], d = sm.sumD[fieldId], forced = sm.forced[fieldId] }', 'nil', 1)]),
    ('M29', "a cut is charged the field's drought, not the part's (the keep factor)", 'CSM',
     [('    local keep = mgr:getYieldKeepFactor(fieldId, partStress)', '    local keep = mgr:getYieldKeepFactor(fieldId)', 1)]),
    ('M30', "the shown value ignores the parts (the field's own sums)", 'CSM',
     [('    if ForageLedger ~= nil and ForageLedger.get(self, fieldId) ~= nil and ForageLedger.isLive() then\n        self.fieldStress[fieldId] = ForageLedger.published', '    if false then\n        self.fieldStress[fieldId] = ForageLedger.published', 1)]),
    ('M31', 'the dropped parts leave no sums behind', 'FL',
     [('    if w > 0 then\n        sm.sumTp[fieldId], sm.sumD[fieldId] = tp / w, d / w\n    end', '    sm.sumTp[fieldId], sm.sumD[fieldId] = nil, nil', 1)]),
    ('M32', "the part's saved forced flag is lost", 'FL',
     [('forced = fc == "1" or nil,', 'forced = nil,', 1)]),
    ('M34', "no land check at the cut (a part's charge on land sold since the last hour)", 'CSM',
     [('    if mgr.isFarmlandPlayerOwned ~= nil\n       and g_farmlandManager ~= nil and g_farmlandManager.farmlandMapping ~= nil\n       and not mgr.isFarmlandPlayerOwned(fieldId) then\n        return 1, "mission or NPC land, no loss", fieldId\n', '    if false then\n        return 1, "mission or NPC land, no loss", fieldId\n', 1)]),
    ('M33', "a part's heat and frost are lost on its cut (drought only)", 'CSM',
     [('        * (1.0 - self:getHeatStress(fieldId) * CropStressModifier.HEAT_MAX_YIELD_LOSS)', '        * (droughtStress ~= nil and 1.0 or (1.0 - self:getHeatStress(fieldId) * CropStressModifier.HEAT_MAX_YIELD_LOSS))', 1)]),
    ('M35', "merged parts keep the newer standing part's sums, not the older part's", 'FL',
     [('                        cKeep.tp, cKeep.d, cKeep.forced = a.tp, a.d, forced\n', '                        cKeep.tp, cKeep.d, cKeep.forced = cKeep.tp, cKeep.d, forced\n', 1)]),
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
