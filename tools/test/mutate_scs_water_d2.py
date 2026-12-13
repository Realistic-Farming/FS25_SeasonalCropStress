#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Water model part D, the land gate and the loss readers. Does the bar catch the wrong builds?

#263's land gate sits on the published loss and the harvest cut, not on the
drought sums. warnings and cut-offs read the loss, not the stress scale, and
keep their value at the factory cap. Each mutant must send the suite RED. Same harness as
mutate_scs_water_d.py (copied, not imported). Nothing runs on import.

Run from tools/test:  python3 mutate_scs_water_d2.py   (--list prints the ids; --only G1,T3 runs some)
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
SELECT = []
FILES = {
    "CSM": os.path.join(ROOT, "src", "CropStressModifier.lua"),
    "MGR": os.path.join(ROOT, "src", "CropStressManager.lua"),
    "SMS": os.path.join(ROOT, "src", "SoilMoistureSystem.lua"),
    "HUD": os.path.join(ROOT, "src", "HUDOverlay.lua"),
    "IRR": os.path.join(ROOT, "gui", "IrrigationScheduleDialog.lua"),
    "PDA": os.path.join(ROOT, "src", "ui", "CsPDAScreen.lua"),
    "RFP": os.path.join(ROOT, "src", "ui", "CsRfPdaGuest.lua"),
    "CON": os.path.join(ROOT, "src", "CropConsultant.lua"),
    "CDL": os.path.join(ROOT, "gui", "CropConsultantDialog.lua"),
}

GATE = '    if not self:showsLoss(fieldId) then\n        self.fieldStress[fieldId] = 0\n        return\n    end\n'
D1_NOTE = '    -- cut: refreshStress publishes 0 there, and the harvest hook checks the owner.\n'
MUTATIONS = [
    # the gate on the published loss and the cut, not on the sums
    ('G1', 'refreshStress publishes the loss on land with no owner', 'CSM', [(GATE, '', 1)]),
    ('G2', 'showsLoss: every farmland counts as owned', 'CSM', [('    return fieldId ~= nil and mgr.isFarmlandPlayerOwned(fieldId) == true', '    return true', 1)]),
    ('G3', 'showsLoss: no gate means no loss', 'CSM', [('        return true\n    end\n    return fieldId ~= nil and mgr.isFarmlandPlayerOwned', '        return false\n    end\n    return fieldId ~= nil and mgr.isFarmlandPlayerOwned', 1)]),
    ('G4', "#263's early return kept: no sums on land with no owner", 'CSM', [(D1_NOTE, D1_NOTE + '    if not self:showsLoss(fieldId) then return end\n', 1)]),
    ('G5', "#263's reset kept: a sale clears the sums", 'CSM', [(D1_NOTE, D1_NOTE + '    if not self:showsLoss(fieldId) then\n        if (self.fieldStress[fieldId] or 0) ~= 0 then self:resetStress(fieldId) end\n        return\n    end\n', 1)]),
    ('G6', 'no hourly publish (only in-window hours refresh)', 'CSM', [('    -- does it at once where the engine sends it).\n    self:refreshAll()\n', '    -- does it at once where the engine sends it).\n', 1)]),
    ('G7', 'owner message does not refresh', 'SMS', [('        sm:refreshStress(farmlandId)\n', '', 1)]),
    ('G8', 'owner message does not push to clients', 'SMS', [('            self.manager:pushMoistureToClients()\n        end\n    end\n    local moved', '        end\n    end\n    local moved', 1)]),
    ('G9', 'owner message refreshes before the restore', 'SMS', [('    if sm ~= nil and sm.sumsReady and type(sm.refreshStress)', '    if sm ~= nil and type(sm.refreshStress)', 1)]),
    ('G10', 'owner message writes a row for a field with no drought state', 'SMS', [('       and (sm.fieldStress[farmlandId] ~= nil or sm.sumTp[farmlandId] ~= nil or sm.forced[farmlandId]) then', '       then', 1)]),
    ('G11', "the harvest hook's owner check removed", 'CSM', [('    if not self:showsLoss(fieldId) then\n        return 0.0\n    end\n    return self:getStress(fieldId)', '    if false then\n        return 0.0\n    end\n    return self:getStress(fieldId)', 1)]),
    ('G12', 'console: no word that the field has no owner', 'MGR', [('    if not self.stressModifier:showsLoss(fieldId) then', '    if false then', 1)]),
    ('G13', 'owner message refreshes on a client', 'SMS', [('function SoilMoistureSystem:onFarmlandOwnerChanged(farmlandId, farmId, loadFromSavegame)\n    if g_server == nil then return end\n', 'function SoilMoistureSystem:onFarmlandOwnerChanged(farmlandId, farmId, loadFromSavegame)\n', 1)]),
    # each reader reads the loss and keeps its value at the factory cap
    ('T1', 'HUD "!" reads the stress scale', 'HUD', [('stress * cap > CropStressModifier.LOSS_HUD_MARK', 'stress > 0.15', 1)]),
    ('T2', 'HUD "!" at 5 %', 'CSM', [('CropStressModifier.LOSS_HUD_MARK      = 0.045', 'CropStressModifier.LOSS_HUD_MARK      = 0.05', 1)]),
    ('T3', 'dialog "!" reads the stress scale', 'IRR', [('if stress * cap > CropStressModifier.LOSS_DIALOG_MARK then', 'if stress > 0.2 then', 1)]),
    ('T4', 'dialog "!" at 7 %', 'CSM', [('CropStressModifier.LOSS_DIALOG_MARK   = 0.06', 'CropStressModifier.LOSS_DIALOG_MARK   = 0.07', 1)]),
    ('T5', 'PDA mean red reads the stress scale', 'PDA', [('yieldLoss > CropStressModifier.LOSS_PDA_CRITICAL and COLOR_CRITICAL', 'avgStress > 0.5 and COLOR_CRITICAL', 1)]),
    ('T6', 'PDA mean yellow reads the stress scale', 'PDA', [('or yieldLoss > CropStressModifier.LOSS_PDA_WARNING and COLOR_WARNING', 'or avgStress > 0.2 and COLOR_WARNING', 1)]),
    ('T7', 'PDA mean red at 16 %', 'CSM', [('CropStressModifier.LOSS_PDA_CRITICAL  = 0.15', 'CropStressModifier.LOSS_PDA_CRITICAL  = 0.16', 1)]),
    ('T8', 'PDA mean yellow at 7 %', 'CSM', [('CropStressModifier.LOSS_PDA_WARNING   = 0.06', 'CropStressModifier.LOSS_PDA_WARNING   = 0.07', 1)]),
    ('T9', 'PDA row colour with the factory cap, not the live one', 'PDA', [('        local loss = row.stress * cap\n', '        local loss = row.stress * 0.30\n', 1)]),
    ('T10', 'PDA row yellow at 6 % (the floor dropped)', 'CSM', [('CropStressModifier.LOSS_PDA_ROW_WARNING  = 0.063', 'CropStressModifier.LOSS_PDA_ROW_WARNING  = 0.06', 1)]),
    ('T11', 'PDA row red at 15 % (the floor dropped)', 'CSM', [('CropStressModifier.LOSS_PDA_ROW_CRITICAL = 0.153', 'CropStressModifier.LOSS_PDA_ROW_CRITICAL = 0.15', 1)]),
    ('T12', 'PDA tip reads the stress scale', 'RFP', [('elseif meaningfulLoss and (1.0 - keep) >= CropStressModifier.LOSS_PDA_TIP then', 'elseif meaningfulLoss and stress >= 0.05 then', 1)]),
    ('T13', 'PDA tip at 2 %', 'CSM', [('CropStressModifier.LOSS_PDA_TIP       = 0.015', 'CropStressModifier.LOSS_PDA_TIP       = 0.02', 1)]),
    ('T14', 'consultant INFO reads the stress scale', 'CON', [('                if loss > CropStressModifier.LOSS_INFO_ALERT then', '                if loss / self.manager.stressModifier:getMaxYieldLoss() > 0.01 then', 1)]),
    ('T15', 'consultant INFO at 0.4 %', 'CSM', [('CropStressModifier.LOSS_INFO_ALERT    = 0.003', 'CropStressModifier.LOSS_INFO_ALERT    = 0.004', 1)]),
    ('T16', 'harvest hook skip reads the stress scale', 'CSM', [('        if loss <= CropStressModifier.LOSS_CUT_MIN and heat <= 0.01', '        if stress <= 0.01 and heat <= 0.01', 1)]),
    ('T17', 'harvest hook skip at 0.4 %', 'CSM', [('CropStressModifier.LOSS_CUT_MIN       = 0.003', 'CropStressModifier.LOSS_CUT_MIN       = 0.004', 1)]),
    ('T18', 'harvest cut with the factory cap, not the loss', 'CSM', [('            local keepFactor = stressModifier:getYieldKeepFactor(fieldId, partStress)\n', '            local keepFactor = 1.0 - stress * 0.30\n', 1)]),
    ('T19', 'the harvest hook reads the stress as the loss (no cap)', 'CSM', [('        local loss = stress * stressModifier:getMaxYieldLoss()\n', '        local loss = stress\n', 1)]),
    ('T20', 'PDA risk reads the stress scale', 'RFP', [('            local risk = CropStressModifier.lossRiskTerm(loss) * 0.6 + (1 - moisture) * 0.4', '            local risk = stress * 0.6 + (1 - moisture) * 0.4', 1)]),
    ('T21', 'dialog risk reads the stress scale', 'CDL', [('                 risk = CropStressModifier.lossRiskTerm(loss) * 0.6 + (1 - moisture) * 0.4 }', '                 risk = (stress or 0) * 0.6 + (1 - moisture) * 0.4 }', 1)]),
    ('T22', 'risk scale the cap 0.75', 'CSM', [('CropStressModifier.LOSS_RISK_SCALE    = 0.30', 'CropStressModifier.LOSS_RISK_SCALE    = 0.75', 1)]),
    ('T23', 'risk term not stopped at 1', 'CSM', [('    return math.min(1.0, v)\nend', '    return v\nend', 1)]),
    # review fix (2026-12-07)
    ('R1', 'dialog: a switched-off read stays nil (block merge compares nil)', 'CDL', [('        local stress = g_cropStressManager:getStress(fieldId) or 0\n', '        local stress = g_cropStressManager:getStress(fieldId)\n', 1)]),
]

def read(path):
    with io.open(path, "r", encoding="utf-8", newline="") as fh:
        return fh.read()


def write(path, s):
    with io.open(path, "w", encoding="utf-8", newline="") as fh:
        fh.write(s)


def digest(path):
    return hashlib.sha256(read(path).encode("utf-8")).hexdigest()[:12]


SUITE_RE = re.compile(r"(PASS|FAIL) - (\d+) assertions passed, (\d+) failed across (\d+) files")


def run_bar():
    """(passed, failed, crashed, tail) for the whole suite. A Lua error in any file is a crash."""
    proc = subprocess.run(["node", "run-tests.mjs"] + SELECT, cwd=HERE, capture_output=True, text=True)
    out = re.sub(r"\x1b\[[0-9;]*m", "", (proc.stdout or "") + (proc.stderr or ""))
    m = SUITE_RE.search(out)
    crashed = "Lua error while loading/running" in out
    if not m:
        return None, None, crashed, out.strip()[-600:]
    first = ""
    for line in out.splitlines():
        if line.startswith("\u2717") or "FAIL " in line:
            first = line.strip()[:110]
            break
    return int(m.group(2)), int(m.group(3)), crashed, first or m.group(0)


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
            print("  %-48s KILLED (%d red: %s)" % (label, mf, mtail))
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
