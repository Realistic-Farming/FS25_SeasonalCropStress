#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""SCS-T7: the Rainstar writes the water it throws, once per cell: does the bar catch the wrong fixes?

41 mutants, each a plausible wrong version, and each must send SCS-T7-rainstar_cell_writes_spec_test.lua RED:

  M1  the old 24-point loop: the full sector depth at each of 24 points           zone and map totals, one write per cell
  M2  design A: the full sector depth once to each touched cell                   zone totals x1.35 and x2.4
  M3  design B: 24 points weighted by their count                                 each cell's share (L1)
  M4  bins kept after a move (no distance check)                                  bins.moveRebuilds
  M5  grouping by farmland without the outline test                               halfOutline.halfTheWater
  M6  the gain added to cellSum                                                   cellSum.equalsCells
  M7  the sprayer's x5 applied to the Rainstar                                    every total
  M8  write at the bin's first sample, never the cell centre                      map2 writesAtPixelCentre
  M9  bins kept after a turn (no heading check)                                   bins.turnRebuilds
  M10  bins kept after the store changes (no mode in the key)                     bins.grainChangeRebuilds
  M11  fail-closed keeps the bins                                                 bins.failClosedClears
  M12  a vehicle that left keeps its bins                                         bins.deletedVehicleCleared
  M13  the integration's delete keeps the bins                                    bins.integrationDeleteClears
  M14  the litres divided over the field part only (no loss outside the outline)  halfOutline.halfTheWater
  M15  the arc ignored (a full circle)                                            each cell's share, halfOutline
  M16  the parallelogram area as side x side (not the cross product)              helper.splitByArea
  M17  no sample for a sector smaller than one step                               helper.tinySector
  M18  the step not capped at 2 m (grain / 2 only)                                each cell's share on 20 m cells
  M19  the parallelogram sampled on one axis only                                 helper.squareEachCellItsShare
  M20  the cell area left out of the gain                                         every total
  M21  a field marked before the door accepts its water                           stale.refusedFieldNotMarked
  M22  a plan the door refused stays cached                                       stale.planDropped
  M23  a plan built on a refused outline kept with no use limit                   provisional.limitedUses
  M24  a new complete outline keeps the bins                                      drop.onGeometryCollected
  M25  a new field keeps the bins                                                 drop.onNewField
  M26  delete keeps the bins                                                      drop.onDelete
  M27  no jet heading when the mount and reel axes are flat                       flatBody.written
  M28  a sector footprint without its position and heading checked                helper.malformedFootprints
  M29  the sector follows the spray node's +Z (the old facing)                    bodyAxis.sectorOnMountAxis, gunTurnKeepsBins
  M30  the origin at the spray node, not the gun pivot                            bodyAxis.gunTurnKeepsBins
  M31  the sector direction not normalised                                        bodyAxis.sectorOnMountAxis (a mount axis of length 3)
  M32  the mount's -Z taken as the sector axis (the reel side)                    bodyAxis.sectorOnMountAxis
  M33  the sector axis from the reel body, not the gun mount                      bodyAxis.sectorOnMountAxis
  M34  no reel-body fallback when the mount is flat                               flatMount.reelHeading
  M35  the step from the cell at the gun only (no map grain)                      grain.mapOffTerrain
  M36  the gun not found by its i3d mapping (a server has no spray node)          server.noEffectNode
  M37  a mount that is not a vehicle component accepted                           reexport.mountNotComponent
  M38  the tank drains only when a field took water                               drain.yardTankPays
  M39  the jet fallback on the spray node's +Z                                    flatBody.sprayHeading
  M40  the tank drains also when the throw reaches no farmland                    drain.noFarmlandNoDrain
  M41  the plan never records a farmland under the throw                          drain.yardTankPays

M1 to M7 are the fix brief's list (criterion 1). M8 to M41 are the builder's own: M21 to
M28 for the code-review fixes (cached bins that go out of date, a flat body axis,
malformed footprints), M29 to M35 for the sector axis (the spray node turns with the
gun; the cart turns against the reel in Workmode; the gun by its i3d mapping; the jet is
the spray node's -Z), the map-grain step (M35) and the tank drain (M38, M40, M41: the
tank pays when the throw reaches any farmland, as before). Not run, and why: the max(1,
...) on the parallelogram axis counts is equivalent for a footprint with area (ceil of a
positive length over a positive step is at least 1). The plan's unresolved-pixel case is
not reachable: an in-outline sample is on the terrain, and worldToPixel fails only off
the terrain.

Selection: run-tests.mjs (the whole suite). A stale .bak next to a source means an earlier run was
killed mid-mutant; the script refuses to start until it is restored by hand.

Every edit asserts it LANDED by exact occurrence count. Restore is proved by sha256.
A mutation that fails to apply aborts rather than reporting a survivor. A bar that
crashes (a Lua error) counts as red, and its line is printed.

Run from tools/test:  python3 mutate_scs_t7.py   (--list prints the ids; --only M1,M3 runs some)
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
BAR = 'SCS-T7-rainstar_cell_writes_spec_test.lua'
SELECT = []
BAR_RE = re.compile(re.escape(BAR) + r"([^\n(]*)\((\d+) passed, (\d+) failed")
FILES = {
    "SMS": os.path.join(ROOT, *['src', 'SoilMoistureSystem.lua']),
    "SMS2": os.path.join(ROOT, *['src', 'SoilMoistureSpread.lua']),
    "ISI": os.path.join(ROOT, *['src', 'IrrigatorSectorIntegration.lua']),
}

# (id, what it does, file key, [(needle, replacement, exact count), ...])
MUTATIONS = [
    ('M1', 'the old 24-point loop: the full sector depth at each of 24 points', 'ISI',
     [('    local watered, written, landed = soilSystem:spreadLitres({ footprint }, liters, step, perLiter)\n', '    local watered, written, landed = {}, 0, false\n    local gain = mm * perLiter\n    local baseAng = math.atan2(dirX, dirZ)\n    local half = math.rad(sectorDeg) * 0.5\n    for r = 1, 3 do\n        local rr = radius * (r / 3)\n        for s = 1, 8 do\n            local ang = baseAng - half + (2 * half * ((s - 1) / 7))\n            local x, z = ox + math.sin(ang) * rr, oz + math.cos(ang) * rr\n            local farmland = g_farmlandManager:getFarmlandAtWorldPosition(x, z)\n            if farmland ~= nil then\n                soilSystem:applyWaterAtCell(farmland.id, x, z, gain)\n                watered[farmland.id] = true\n                landed = true\n            end\n        end\n    end\n', 1)]),
    ('M2', 'design A: the full sector depth once to each touched cell', 'SMS2',
     [('        local gain = share / (grain * grain) * moisturePerLitre\n', '        local gain = litres / plan.totalArea * moisturePerLitre\n', 1)]),
    ('M3', 'design B: 24 points weighted by their count', 'SMS2',
     [('        local n = math.max(1, math.ceil(2 * r / step))\n        local h = 2 * r / n\n        for i = 0, n - 1 do\n            local u = -r + (i + 0.5) * h\n            for j = 0, n - 1 do\n                local v = -r + (j + 0.5) * h\n                local d2 = u * u + v * v\n                if d2 <= r * r and v >= math.sqrt(d2) * cosHalf then\n                    out[#out + 1] = ox + v * fx + u * rx\n                    out[#out + 1] = oz + v * fz + u * rz\n                    count = count + 1\n                end\n            end\n        end\n', '        local half = math.acos(cosHalf)\n        for ring = 1, 3 do\n            local rr = r * (ring / 3)\n            for s = 1, 8 do\n                local a = -half + 2 * half * ((s - 1) / 7)\n                local u, v = math.sin(a) * rr, math.cos(a) * rr\n                out[#out + 1] = ox + v * fx + u * rx\n                out[#out + 1] = oz + v * fz + u * rz\n                count = count + 1\n            end\n        end\n', 1)]),
    ('M4', 'bins kept after a move (no distance check)', 'SMS2',
     [('        local dx, dz = fp.x - old.x, fp.z - old.z\n        if dx * dx + dz * dz >= m * m then return false end\n', '        local dx, dz = fp.x - old.x, fp.z - old.z\n', 1)]),
    ('M5', 'grouping by farmland without the outline test', 'SMS2',
     [('local inside = fid ~= nil and self.fieldData[fid] ~= nil and self:_pointInParcel(fid, x, z)\n', 'local inside = fid ~= nil and self.fieldData[fid] ~= nil and (self:_pointInParcel(fid, x, z) or true)\n', 1)]),
    ('M6', 'the gain added to cellSum', 'SMS',
     [('    d.cellSum = d.cellSum + (cell.moisture - before)\n', '    d.cellSum = d.cellSum + gain\n', 1)]),
    ('M7', "the sprayer's x5 applied to the Rainstar", 'ISI',
     [('    local watered, written, landed = soilSystem:spreadLitres({ footprint }, liters, step, perLiter)\n', '    local watered, written, landed = soilSystem:spreadLitres({ footprint }, liters, step, perLiter * 5)\n', 1)]),
    ('M8', "write at the bin's first sample, never the cell centre", 'SMS2',
     [('            b.wx, b.wz = b.cell.centerX, b.cell.centerZ\n', '', 1)]),
    ('M9', 'bins kept after a turn (no heading check)', 'SMS2',
     [('        return cosTurn > math.cos(math.rad(SoilMoistureSystem.LITRE_BIN_TURN_DEG))\n', '        return true\n', 1)]),
    ('M10', 'bins kept after the store changes (no mode in the key)', 'SMS2',
     [('if entry ~= nil and entry.step == step and entry.plan.mode == self:_litreBinMode()\n', 'if entry ~= nil and entry.step == step\n', 1)]),
    ('M11', 'fail-closed keeps the bins', 'SMS',
     [('    -- SCS-T7: spreadLitres bins hold map pixels; the store mode changed, so drop them.\n    self:_dropLitreBins()\n', '', 1)]),
    ('M12', 'a vehicle that left keeps its bins', 'ISI',
     [('                soilSystem:forgetLitreBins(vehicle)\n            end\n        end\n    end\n', '            end\n        end\n    end\n', 1)]),
    ('M13', "the integration's delete keeps the bins", 'ISI',
     [('        for vehicle in pairs(self._binVehicles) do\n            soilSystem:forgetLitreBins(vehicle)\n        end\n', '        for vehicle in pairs(self._binVehicles) do\n        end\n', 1)]),
    ('M14', 'the litres divided over the field part only (no loss outside the outline)', 'SMS2',
     [('    for _, b in ipairs(plan.bins) do\n        local share = litres * (b.area / plan.totalArea)\n', '    local inside = 0\n    for _, b0 in ipairs(plan.bins) do inside = inside + b0.area end\n    for _, b in ipairs(plan.bins) do\n        local share = litres * (b.area / inside)\n', 1)]),
    ('M15', 'the arc ignored (a full circle)', 'SMS2',
     [('        local cosHalf = math.cos(math.rad(math.min(fp.arcDeg, 360)) * 0.5)\n', '        local cosHalf = -1\n', 1)]),
    ('M16', 'the parallelogram area as side x side (not the cross product)', 'SMS2',
     [('        local a = math.abs(ax * bz - az * bx)\n', '        local a = math.sqrt(ax * ax + az * az) * math.sqrt(bx * bx + bz * bz)\n', 1)]),
    ('M17', 'no sample for a sector smaller than one step', 'SMS2',
     [('        if count == 0 then\n', '        if false then\n', 1)]),
    ('M18', 'the step not capped at 2 m (grain / 2 only)', 'ISI',
     [('    local step = math.min(IrrigatorSectorIntegration.MAX_STEP_M, (grain or 10) * 0.5)\n', '    local step = (grain or 10) * 0.5\n', 1)]),
    ('M19', 'the parallelogram sampled on one axis only', 'SMS2',
     [('                local t = (j + 0.5) / nt\n', '                local t = 0.5\n', 1)]),
    ('M20', 'the cell area left out of the gain', 'SMS2',
     [('        local gain = share / (grain * grain) * moisturePerLitre\n', '        local gain = share * moisturePerLitre\n', 1)]),
    ('M21', 'a field marked before the door accepts its water', 'SMS2',
     [('        if gain > 0 then\n            if self:applyWaterAtCell', '        if gain > 0 then\n            watered[b.fieldId] = true\n            if self:applyWaterAtCell', 1)]),
    ('M22', 'a plan the door refused stays cached', 'SMS2',
     [('    if key ~= nil and plan.stale then self._litreBinCache[key] = nil end\n', '', 1)]),
    ('M23', 'a plan built on a refused outline kept with no use limit', 'SMS2',
     [('                uses = plan.provisional and SoilMoistureSystem.LITRE_BIN_PROVISIONAL_USES or nil }\n', '                uses = nil }\n', 1)]),
    ('M24', 'a new complete outline keeps the bins', 'SMS',
     [('    -- SCS-T7: a complete outline can differ from the one cached bins were built on.\n    self:_dropLitreBins()\n', '', 1)]),
    ('M25', 'a new field keeps the bins', 'SMS',
     [("            -- SCS-T7: a new field can lie under a parked Rainstar's cached bins.\n            self:_dropLitreBins()\n", '', 1)]),
    ('M26', 'delete keeps the bins', 'SMS',
     [('    self._onceLogged          = {}\n    self:_dropLitreBins()\n', '    self._onceLogged          = {}\n', 1)]),
    ('M27', 'no jet heading when the mount and reel axes are flat', 'ISI',
     [('    if dirX * dirX + dirZ * dirZ < 1e-6 and spray ~= nil then\n', '    if false then\n', 1)]),
    ('M28', 'a sector footprint without its position and heading checked', 'SMS2',
     [('        for _, k in ipairs({ "x", "z", "dirX", "dirZ", "radius", "arcDeg" }) do\n', '        for _, k in ipairs({ "radius", "arcDeg" }) do\n', 1)]),
    ('M29', "the sector follows the spray node's +Z (the old facing)", 'ISI',
     [('            dirX, _, dirZ = localDirectionToWorld(n, 0, 0, 1)\n', '            dirX, _, dirZ = localDirectionToWorld(spray or n, 0, 0, 1)\n', 1)]),
    ('M30', 'the origin at the spray node, not the gun pivot', 'ISI',
     [('    local originNode = pivot or spray or root\n', '    local originNode = spray or root\n', 1)]),
    ('M31', 'the sector direction not normalised', 'SMS2',
     [('        local fx, fz = fp.dirX / len, fp.dirZ / len     -- forward\n', '        local fx, fz = fp.dirX, fp.dirZ     -- forward\n', 1)]),
    ('M32', "the mount's -Z taken as the sector axis (the reel side)", 'ISI',
     [('            dirX, _, dirZ = localDirectionToWorld(n, 0, 0, 1)\n', '            dirX, _, dirZ = localDirectionToWorld(n, 0, 0, -1)\n', 1)]),
    ('M33', 'the sector axis from the reel body, not the gun mount', 'ISI',
     [('    for _, n in ipairs({ mount or false, root or false }) do\n', '    for _, n in ipairs({ root or false, mount or false }) do\n', 1)]),
    ('M34', 'no reel-body fallback when the mount is flat', 'ISI',
     [('    for _, n in ipairs({ mount or false, root or false }) do\n', '    for _, n in ipairs({ mount or false }) do\n', 1)]),
    ('M35', 'the step from the cell at the gun only (no map grain)', 'SMS2',
     [('    if self:mapActive() then\n        local g = self.valueMap:getGrainMetres()\n', '    if false then\n        local g = self.valueMap:getGrainMetres()\n', 1)]),
    ('M36', 'the gun not found by its i3d mapping (a server has no spray node)', 'ISI',
     [('    local pivot = mappedNode(vehicle, IrrigatorSectorIntegration.GUN_MAPPING)\n', '    local pivot = nil\n', 1)]),
    ('M37', 'a mount that is not a vehicle component accepted', 'ISI',
     [('    if not isComponentNode(vehicle, mount) then mount = nil end\n', '', 1)]),
    ('M38', 'the tank drains only when a field took water', 'ISI',
     [('    if not landed then return false end\n', '    if not applied then return false end\n', 1)]),
    ('M39', "the jet fallback on the spray node's +Z", 'ISI',
     [('        dirX, _, dirZ = localDirectionToWorld(spray, 0, 0, -1)\n', '        dirX, _, dirZ = localDirectionToWorld(spray, 0, 0, 1)\n', 1)]),
    ('M40', 'the tank drains also when the throw reaches no farmland', 'ISI',
     [('    if not landed then return false end\n', '', 1)]),
    ('M41', 'the plan never records a farmland under the throw', 'SMS2',
     [('                    if fid ~= nil then plan.landed = true end\n', '', 1)]),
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
