#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""SCS-274 part B: crop water use slows as the soil dries. Does the bar catch the wrong fixes?

Criterion 17 of spec B (K1-K12) and own mutants (K13-K23). Each is a plausible wrong
version; each must send the suite RED (any failed row or a Lua error in any file).

Part B of the water model (#274). The whole suite runs (node run-tests.mjs).
A stale .bak next to a source means an earlier run was killed mid-mutant; the script
refuses to start until it is restored by hand.

Every edit asserts it LANDED by exact occurrence count. Restore is proved by sha256.
A mutation that fails to apply aborts rather than reporting a survivor.

Run from tools/test:  python3 mutate_scs274_water_ks.py   (--list prints the ids; --only K1,K3 runs some)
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
    "WB": os.path.join(ROOT, "src", "WaterBalance.lua"),
    "SMS": os.path.join(ROOT, "src", "SoilMoistureSystem.lua"),
    "SLH": os.path.join(ROOT, "src", "SaveLoadHandler.lua"),
    "WI": os.path.join(ROOT, "src", "WeatherIntegration.lua"),
    "MGR": os.path.join(ROOT, "src", "CropStressManager.lua"),
    "EV": os.path.join(ROOT, "src", "events", "CropStressFieldWaterEvent.lua"),
    "INIT": os.path.join(ROOT, "src", "events", "CropStressMoistureInitEvent.lua"),
    "NSB": os.path.join(ROOT, "src", "integrations", "CropStressNetworkSyncBridge.lua"),
    "CC": os.path.join(ROOT, "src", "CropConsultant.lua"),
    "CO": os.path.join(ROOT, "src", "CropCoefficient.lua"),
}

MUTATIONS = [
    ('K1', 'Ks read once per tick instead of integrated', 'WB',
     [('    if aw - tp >= limit then return tp end\n', '    do return math.min(tp, tp * WaterBalance.ks(aw, limit)) end\n', 1)]),
    ('K2', 'p from the hourly rate x 24', 'SMS',
     [('WaterBalance.adjustedP(crop.p, WaterBalance.dailyEtc(data.etcRing))', 'WaterBalance.adjustedP(crop.p, (tp + ep) / realHours * 24)', 1)]),
    ('K3', 'p window in real hours (a long game hour fills the ring)', 'WB',
     [('    for _ = 1, math.min(24, hours) do\n', '    for _ = 1, math.min(24, math.ceil(hours * (f or 1))) do\n', 1)]),
    ('K4', 'Kr missing (E at its potential)', 'WB',
     [('    local e1 = math.min(ep, math.max(0, rew - de) * few)\n', '    do return ep, math.min(tew, de + ep / few) end\n    local e1 = math.min(ep, math.max(0, rew - de) * few)\n', 1)]),
    ('K5', 'few = 1 under a canopy', 'WB',
     [('    local few = math.min(1 - fc, WaterBalance.FW)\n', '    local few = WaterBalance.FW\n', 1)]),
    ('K6', 'Tp at 0.5 x Kcb (#252 half kept)', 'WB',
     [('    local tp = et0 * k * (growth or 1.0)\n', '    local tp = et0 * 0.5 * k * (growth or 1.0)\n', 1)]),
    ('K7', 'lower layer drawn by a 1.0 m crop', 'WB',
     [('    local lower = (a.deep and math.max(0, a.lower or 0)) or 0\n', '    local lower = math.max(0, a.lower or 0)\n', 1)]),
    ('K8', 'lower layer resized at crop change (emptied for a 1.0 m crop)', 'SMS',
     [('        self:_ensureLowerLayer(fieldId, data, soil)\n', '        self:_ensureLowerLayer(fieldId, data, soil)\n        if not crop.deep then data.lowerMm = 0 end\n', 1)]),
    ('K9', 'drainage not filling the lower layer', 'WB',
     [('    local fill = math.min(cap - l, math.max(0, drainMm or 0))\n', '    local fill = 0\n', 1)]),
    ('K10', 'field Ta from the mean moisture instead of the bands (map)', 'SMS',
     [('                    local midMm = WaterBalance.rawToMm(midRaw, soil, rawMin, fcRaw, rawMax)\n', '                    local midMm = WaterBalance.valueToMm(data.moisture or 0.5, soil)\n', 1)]),
    ('K10b', 'field Ta from the mean moisture instead of the cells', 'SMS',
     [('WaterBalance.stepColumn(WaterBalance.valueToMm(cell.moisture, soil), col)', 'WaterBalance.stepColumn(WaterBalance.valueToMm(data.moisture, soil), col)', 1)]),
    ('K11', "C's snow-cover flag ignored", 'SMS',
     [('    local winterCovered = winter.snowCover == true\n', '    local winterCovered = false\n', 1)]),
    ('K11b', "C's frozen flag ignored", 'SMS',
     [('    local winterFrozen = winter.frozen == true\n', '    local winterFrozen = false\n', 1)]),
    ('K12', 'f applied again on Ta', 'SMS',
     [('            data.lastTp, data.lastTa = tp, taMm\n', '            data.lastTp, data.lastTa = tp, taMm * f\n', 1)]),
    ('K13', 'rain spent on De and lost', 'WB',
     [('        w = w + inMm\n', '        w = w + math.max(0, inMm - 5)\n', 1)]),
    ('K14', 'strip drainage added to the whole lower layer (no area weighting)', 'SMS',
     [('drainMm, taMm, drawMm, eTaken = drainMm / n, taMm / n', 'drainMm, taMm, drawMm, eTaken = drainMm, taMm / n', 1)]),
    ('K15', 'eq. 76 on a bare soil (no Kc min guard): NaN or a negative cover', 'WB',
     [('    if kcb > kcMin then\n', '    if true then\n', 1)]),
    ('K16', 'band losses in the wrong order (a pixel hit twice)', 'SMS',
     [('lossOps[#lossOps + 1] = { op = op.op, lo = lo, hi = hi, value = op.value }', 'table.insert(lossOps, 1, { op = op.op, lo = lo, hi = hi, value = op.value })', 1)]),
    ('K17', 'no band carry', 'SMS',
     [('newCarries[ib], newCarries[ia] = cb, ca', 'newCarries[ib], newCarries[ia] = 0, 0', 1)]),
    ('K18', 'one save surface (the ledger drops the lower layer)', 'SLH',
     [('            if type(data.lowerMm) == "number" then entry.lowerMm = data.lowerMm end\n', '', 1)]),
    ('K19', 'the forecast ignores the lower layer', 'WI',
     [('deep = crop.deep, soil = soil, realHours = 24 * f, frozen = frozen })', 'deep = false, soil = soil, realHours = 24 * f, frozen = frozen })', 1)]),
    ('K20', 'drip water wets the surface layer', 'SMS',
     [('    if self.dripWrite then return end\n', '', 1)]),
    ('K21', 'frozen ground still drains', 'WB',
     [('    if not a.frozen and w > taw then\n', '    if w > taw then\n', 1)]),
    ('K23', 'the growth feedback scales soil evaporation too', 'WB',
     [('    local ep = et0 * math.min(kcMax - k, few * kcMax) * (evapMod or 1.0)\n', '    local ep = et0 * math.min(kcMax - k, few * kcMax) * (evapMod or 1.0) * (growth or 1.0)\n', 1)]),
    ('K24', 'the changed-fields event never sent', 'MGR',
     [('            CropStressFieldWaterEvent.broadcastChanged(self)\n', '', 1)]),
    ('K25', 'the event sends every field every hour', 'EV',
     [('            if last == nil\n', '            if true\n', 1)]),
    ('K26', 'the event ignores a changed deep-root flag', 'EV',
     [('               or now.rootDeep ~= last.rootDeep then\n', '               then\n', 1)]),
    ('K27', 'the join event drops the deep-root flag', 'INIT',
     [('        streamWriteBool(streamId, entry.rootDeep == true)\n', '        streamWriteBool(streamId, false)\n', 1)]),
    ('K28', 'the client keeps a stale value when the server has none', 'INIT',
     [('    target.stressPoint = row.stressPoint\n', '    target.stressPoint = row.stressPoint or target.stressPoint\n', 1)]),
    ('K29', 'the bridge applies no part B values under a current fine map', 'NSB',
     [('        applyWater()\n        return', '        return', 1)]),
    ('K30', 'the bridge drops the part B block', 'NSB',
     [('    if anyWater then\n', '    if false then\n', 1)]),
    ('K31', 'subsoil advice for a shallow crop', 'CC',
     [('    if fw == nil or fw.rootDeep ~= true then return false end\n', '    if fw == nil then return false end\n', 1)]),
    ('K32', 'an hour with no demand reports Ks 1', 'SMS',
     [('                    data.lastKs = WaterBalance.ks(aw, limit)\n', '                    data.lastKs = 1.0\n', 1)]),
    ('K33', 'a tick that took nothing reports Ks from Ta / Tp', 'SMS',
     [('            if tp > 0 and not noLosses then\n', '            if tp > 0 then\n', 1)]),
    ('K34', 'the lower layer starts at 0 with no current value', 'SMS',
     [('    if type(v) ~= "number" then return end\n    local share', '    v = tonumber(v) or 0\n    local share', 1)]),
    ('K35', 'a failed count below the stress point is ignored', 'SMS',
     [('        local total, unread = 0, stressUnread\n', '        local total, unread = 0, false\n', 1)]),
    ('K36', 'mown forage transpires nothing', 'CO',
     [('    if row.regrows and isCutState(desc, growthState) then return row.ini end\n', '', 1)]),
    ('K38', 'the ground with no cell is not stepped', 'SMS',
     [('                bgNew = WaterBalance.mmToValue(bw, soil)\n', '                bgNew = bg\n', 1)]),
    ('K39', 'the ground with no cell takes the cells\' Ks (stepped at the first cell value)', 'SMS',
     [('bw, bgParts = WaterBalance.stepColumn(WaterBalance.valueToMm(bg, soil), col)', 'bw, bgParts = WaterBalance.stepColumn(WaterBalance.valueToMm(data.cells[next(data.cells)][next(data.cells[next(data.cells)])].moisture, soil), col)', 1)]),
    ('K40', 'the flows are the mean over the cells only (the ground with no cell has no weight)', 'SMS',
     [('                if bgParts ~= nil and area ~= nil and n * cs * cs < area then\n', '                if false then\n', 1)]),
    ('K41', 'De keeps its rise when no water left the map', 'SMS',
     [('                data.evapDepl = deBefore\n', '', 1)]),
    ('K42', 'root-zone water counts the water above field capacity', 'MGR',
     [('rootZoneMm = math.min(mm, soil.tawMm) + ', 'rootZoneMm = mm + ', 1)]),
    ('K43', 'the client forecast never runs (nil on every client)', 'WI',
     [('        if fd == nil or type(fd.evapDepl) ~= "number" then return nil end\n', '        return nil\n', 1)]),
    ('K44', 'a client with no synced De projects from 0', 'WI',
     [('        if fd == nil or type(fd.evapDepl) ~= "number" then return nil end\n', '        if fd == nil then return nil end\n', 1)]),
    ('K45', 'the join event drops De on receive', 'INIT',
     [('    target.evapDepl    = row.evapDepl\n', '', 1)]),
    ('K46', 'the hourly event ignores a De change', 'EV',
     [('               or moved(now.evapDepl, last.evapDepl, CropStressFieldWaterEvent.DE_STEP)\n', '', 1)]),
    ('K47', 'the hourly event drops De on receive', 'EV',
     [('            target.evapDepl    = row.evapDepl\n', '', 1)]),
    ('K48', 'the bridge applies no De', 'NSB',
     [('                target.evapDepl    = row.evapDepl\n', '', 1)]),
    ('K49', 'the bridge writes no De block', 'NSB',
     [('        arr[#arr + 1] = CropStressNetworkSyncBridge.DE_MARKER\n', '        arr[#arr + 1] = "__NOT_DE__"\n', 1)]),
    ('K37', 'drip water wets the surface layer in the forecast', 'WI',
     [('(inMm - dripMmPerGameHour * 24)', 'inMm', 1)]),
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
