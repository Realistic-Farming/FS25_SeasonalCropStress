-- SCS-T7-rainstar_cell_writes_spec_test.lua
-- The Rainstar sector irrigator writes the water it throws, once per cell.
--
-- Each tick the Rainstar throws FLOW_LPS x seconds x timeScale litres evenly over
-- its 200 degree, 28 m sector. Each moisture cell (10 m or 20 m zone cell, or 2 m
-- pixel on the value map) must get the litres that land on the field part of its
-- ground, divided by the cell area, as mm (1 L per m2 = 1 mm, SCS-273), in one write per tick.
-- The old sampler wrote the full sector depth at each of 24 points, so a cell
-- with several points got the depth several times (x1.75 on 10 m cells, x7 on
-- 20 m cells, 7 % of the water on the 2 m map).
--
-- The test drives the real IrrigatorSectorIntegration tick with stub vehicles and
-- the real SoilMoistureSystem write door, and records every accepted write at
-- applyWaterAtCell. It converts written mm back to litres with 1 mm per L per m2 written
-- here, not read from the mod, so a changed factor fails.
--!load: src/WaterBalance.lua, src/integrations/OptionScalingResolver.lua, src/ReleaseGate.lua, src/maps/CropStressValueMap.lua, src/SoilMoistureSystem.lua, src/SoilMoistureSpread.lua, src/SprayerIntegration.lua, src/IrrigatorSectorIntegration.lua

local PER_L  = 1.0        -- mm per litre per square metre (1 L/m2 = 1 mm, SCS-273)
local R      = 28.0       -- throw radius the test expects
local HALF   = math.rad(100.0)
local LITRES = 10.0       -- 20 L/s x 0.5 s x timeScale 1

-- ---- engine stubs ------------------------------------------------------------------
-- The bench runs Lua 5.3 (fengari), where math.atan2 is math.atan(y, x); the game runs 5.1.
math.atan2 = math.atan2 or function(y, x) return math.atan(y, x) end
-- A node is { x, z, dx, dz, parent }: its position, the world direction of its
-- local +Z axis (any length, as in game where the spray node is scaled) and its parent.
function getWorldTranslation(node) return node.x, 0, node.z end
function localDirectionToWorld(node, _lx, _ly, lz) return node.dx * lz, 0, node.dz * lz end
function getParent(node) return node.parent end
g_fillTypeManager = { getFillTypeIndexByName = function(_, n) if n == "WATER" then return 7 end return nil end }
ToolType = { UNDEFINED = 0 }
CropStressNetworkSyncBridge = nil

local FARMLAND_AT = function(_x, _z) return 1 end
g_farmlandManager = {
  getFarmlandAtWorldPosition = function(_, x, z)
    local id = FARMLAND_AT(x, z)
    if id == nil then return nil end
    return { id = id }
  end,
}

local function setMission(vehicles, ts)
  g_currentMission = {
    time = 1000,
    environment = { currentDay = 1, daysPerPeriod = 1 },
    missionInfo = { timeScale = ts or 1 },
    getIsServer = function() return true end,
    vehicleSystem = { vehicles = vehicles },
  }
end

-- A Rainstar whose sector sits at (x, z) and points along (dx, dz). As in the
-- model: the gun (i3d mapping Regner_vis) is the pivot and the origin; its parent,
-- the mount, is a vehicle component whose +Z is the sector axis; the spray node
-- sits 0.9 m off the pivot and its jet (-Z) points 90 degrees away (it turns with
-- the gun); the reel body is turned 90 degrees against the cart (Workmode lets the
-- cart turn on its joint). The fix must follow the mount, not the spray node and
-- not the reel.
local function setPose(v, x, z, dx, dz)
  local n = math.sqrt(dx * dx + dz * dz)
  v.mount.x, v.mount.z = x, z
  v.mount.dx, v.mount.dz = dx, dz                   -- as given: not always unit length
  v.rootNode.x, v.rootNode.z = x - 30 * dx / n, z - 30 * dz / n
  v.rootNode.dx, v.rootNode.dz = dz / n, -dx / n    -- the reel is turned 90 degrees
  v.pivot.x, v.pivot.z = x, z
  v.spray.x, v.spray.z = x + 0.9 * dz / n, z - 0.9 * dx / n
  v.spray.dx, v.spray.dz = 9.9 * dz / n, -9.9 * dx / n   -- 90 degrees off the axis
end

local function rainstar(x, z, dx, dz)
  local mount = { x = 0, z = 0, dx = 0, dz = 1 }
  local pivot = { x = 0, z = 0, dx = 0, dz = 1, parent = mount }
  local spray = { x = 0, z = 0, dx = 0, dz = 1, parent = pivot }
  local root = { x = 0, z = 0, dx = 0, dz = 1 }
  local v = { typeName = "FS25_SeasonalCropStress.rwsmPlayRainstar", rootNode = root,
    mount = mount, pivot = pivot, spray = spray, level = 12000, drained = 0,
    components = { { node = root }, { node = {} }, { node = mount } },
    i3dMappings = { Regner_vis = { nodeId = pivot } },
    spec_sprayer = { fillUnitIndex = 1, effects = { { node = spray } } } }
  setPose(v, x, z, dx, dz)
  function v:getIsTurnedOn() return true end
  function v:getFillUnitFillLevel(_) return self.level end
  function v:getFillUnitFillType(_) return 7 end
  function v:getOwnerFarmId() return 1 end
  function v:addFillUnitFillLevel(_farm, _fu, delta) self.level = self.level + delta; self.drained = self.drained - delta end
  return v
end

local function soil(cs)
  local s = SoilMoistureSystem.new({})
  s._cellSize = cs
  s.valueMap = nil
  s.providerMode = "ZONE"
  return s
end

local function addField(s, fid, x0, z0, x1, z1, m)
  s.fieldData[fid] = { fieldId = fid, moisture = m or 0.4, soilType = "loam", irrigationGain = 0.0,
    cells = {}, cellCount = 0, cellSum = 0 }
  s._fieldVerts[fid] = { vx = { x0, x1, x1, x0 }, vz = { z0, z0, z1, z1 }, n = 4 }
end

-- A 2 m value map stub: pixels keyed by index, region writes set every pixel whose
-- centre lies inside the square (the engine's parallelogram covers pixel centres).
local function mapStub(terrain, res)
  local vm = { available = true, terrainSize = terrain, resolution = res, px = {}, regionWrites = {} }
  vm.worldToPixel = CropStressValueMap.worldToPixel
  vm.pixelCentreWorld = CropStressValueMap.pixelCentreWorld
  function vm:getGrainMetres() return self.terrainSize / self.resolution end
  function vm:readValueAtWorld(x, z)
    local px, pz = self:worldToPixel(x, z)
    if px == nil then return nil, nil, "OUT_OF_RANGE" end
    local v = self.px[px * 100000 + pz]
    if v == nil then return nil, self:getGrainMetres(), "EMPTY" end
    return v, self:getGrainMetres(), "OK"
  end
  function vm:writeValueAtWorld(x, z, value, radius)
    local covered = 0
    local g = self:getGrainMetres()
    local r = math.max(radius or 0, g * 0.5)
    local p0x, p0z = self:worldToPixel(x - r, z - r)
    local p1x, p1z = self:worldToPixel(x + r, z + r)
    for px = p0x, p1x do for pz = p0z, p1z do
      local cx, cz = self:pixelCentreWorld(px, pz)
      if cx >= x - r and cx < x + r and cz >= z - r and cz < z + r then
        self.px[px * 100000 + pz] = value; covered = covered + 1
      end
    end end
    self.regionWrites[#self.regionWrites + 1] = { x = x, z = z, covered = covered }
    return true, "OK"
  end
  return vm
end

local function useMap(s)
  s.valueMap = mapStub(2048, 1024)
  s.providerMode = "TRUTH"
  s.migrateFieldToMap = function() return true end
  return s.valueMap
end

-- Record every accepted write at the public door.
local function spy(s)
  local rec = { writes = {} }
  local orig = s.applyWaterAtCell
  s.applyWaterAtCell = function(self, fid, x, z, g)
    local ok = orig(self, fid, x, z, g)
    if ok == true and type(g) == "number" then
      local c = self:_resolveProviderCell(x, z)
      rec.writes[#rec.writes + 1] = { fid = fid, x = x, z = z, g = g, c = c,
        key = tostring(fid) .. "|" .. c.cellKey }
    end
    return ok
  end
  function rec:reset() self.writes = {} end
  function rec:sum()
    local total, perField, perCell, counts, maxRep = 0, {}, {}, {}, 0
    for _, w in ipairs(self.writes) do
      local L = w.g * w.c.grain * w.c.grain / PER_L
      total = total + L
      perField[w.fid] = (perField[w.fid] or 0) + L
      local ck = w.c.cellX .. "," .. w.c.cellZ
      perCell[ck] = (perCell[ck] or 0) + L
      counts[w.key] = (counts[w.key] or 0) + 1
      if counts[w.key] > maxRep then maxRep = counts[w.key] end
    end
    return total, perField, perCell, maxRep
  end
  return rec
end

local function integ(s)
  local i = IrrigatorSectorIntegration.new({ soilSystem = s })
  i:initialize()
  return i
end

-- Fine world-grid reference of the share of the sector on each cell (independent of
-- the mod's sampler). Returns cellKey -> fraction of the sector area.
local function refShare(ox, oz, dx, dz, cs, h)
  local n = math.sqrt(dx * dx + dz * dz); dx, dz = dx / n, dz / n
  local acc, total = {}, 0
  local m = math.ceil(2 * R / h)
  for i = 0, m - 1 do
    local px = -R + (i + 0.5) * h
    for j = 0, m - 1 do
      local pz = -R + (j + 0.5) * h
      if px * px + pz * pz <= R * R then
        local ang = math.atan2(px * dz - pz * dx, px * dx + pz * dz)
        if math.abs(ang) <= HALF then
          local k = math.floor((ox + px) / cs) .. "," .. math.floor((oz + pz) / cs)
          acc[k] = (acc[k] or 0) + 1; total = total + 1
        end
      end
    end
  end
  for k, c in pairs(acc) do acc[k] = c / total end
  return acc
end

local function l1(perCell, ref, litres)
  local seen, err = {}, 0
  for k, f in pairs(ref) do seen[k] = true; err = err + math.abs((perCell[k] or 0) / litres - f) end
  for k, L in pairs(perCell) do if not seen[k] then err = err + math.abs(L / litres) end end
  return err
end

local POSITIONS = {
  { 103.7, 251.2, 0, 1 },
  { -47.3, 12.9, 0.6, 0.8 },
  { 0.4, -0.6, -0.34, -0.94 },
  { 333.3, -222.2, -0.94, 0.34 },
}

-- 1-2. A sector wholly in one field, on 10 m and on 20 m cells: the water written
-- equals the litres, each cell gets one write, and each cell gets its share.
for _, cs in ipairs({ 10, 20 }) do
  for pi, p in ipairs(POSITIONS) do
    local s = soil(cs); addField(s, 1, -500, -500, 500, 500)
    FARMLAND_AT = function() return 1 end
    local rec = spy(s)
    local v = rainstar(p[1], p[2], p[3], p[4])
    setMission({ v }, 1)
    local i = integ(s)
    i:update(500)
    local total, _, perCell, maxRep = rec:sum()
    local tag = string.format("zone%d.p%d", cs, pi)
    T.near(tag .. ".writtenEqualsLitres", total, LITRES, LITRES * 0.01)
    T.eq(tag .. ".oneWritePerCell", maxRep, 1)
    T.near(tag .. ".tankDrainsLitres", v.drained, LITRES, 1e-9)
    if pi <= 2 then
      local e = l1(perCell, refShare(p[1], p[2], p[3], p[4], cs, 0.25), LITRES)
      T.ok(tag .. ".eachCellGetsItsShare", e <= 0.10, string.format("L1 distribution error %.3f (limit 0.10)", e))
    end
    T.eq(tag .. ".fieldMarkedWatered", i:getActiveWateredFields()[1], true)
  end
end

-- 3. The 2 m value map: the water written equals the litres, one write per pixel,
-- and each write lands on the pixel of its bin (at the pixel centre when inside).
for pi, p in ipairs(POSITIONS) do
  local s = soil(10); addField(s, 1, -500, -500, 500, 500)
  FARMLAND_AT = function() return 1 end
  local vm = useMap(s)
  local rec = spy(s)
  local v = rainstar(p[1], p[2], p[3], p[4])
  setMission({ v }, 1)
  local i = integ(s)
  i:update(500)
  local total, _, _, maxRep = rec:sum()
  local tag = string.format("map2.p%d", pi)
  T.near(tag .. ".writtenEqualsLitres", total, LITRES, LITRES * 0.01)
  T.eq(tag .. ".oneWritePerPixel", maxRep, 1)
  local offCentre = 0
  for _, w in ipairs(rec.writes) do
    local cx, cz = vm:pixelCentreWorld(w.c.cellX, w.c.cellZ)
    if math.abs(w.x - cx) > 1e-6 or math.abs(w.z - cz) > 1e-6 then offCentre = offCentre + 1 end
  end
  T.ok(tag .. ".writesAtPixelCentre", #rec.writes > 0 and offCentre == 0,
    string.format("%d of %d writes off their pixel centre", offCentre, #rec.writes))
  T.ok(tag .. ".coversTheSector", #rec.writes >= 300,
    string.format("%d pixels written (the sector covers about 342)", #rec.writes))
end

-- 4. Half the sector outside the field outline, inside the same farmland: half the
-- water. The outline edge (x = 406) is not on a 10 m cell edge, so a bin grouped by
-- farmland without the outline test would add the strip 406-410 to the edge cells.
do
  local s = soil(10); addField(s, 1, -500, -500, 406, 500)
  FARMLAND_AT = function() return 1 end
  local rec = spy(s)
  local v = rainstar(406, 0, 0, 1)
  setMission({ v }, 1)
  local i = integ(s)
  i:update(500)
  local total, _, _, maxRep = rec:sum()
  T.near("halfOutline.halfTheWater", total, LITRES * 0.5, LITRES * 0.01)
  T.eq("halfOutline.oneWritePerCell", maxRep, 1)
  T.near("halfOutline.tankDrainsAllLitres", v.drained, LITRES, 1e-9)
end

-- 5. A sector across two fields splits by area.
do
  local s = soil(10); addField(s, 1, -500, -500, 406, 500); addField(s, 2, 406, -500, 900, 500)
  FARMLAND_AT = function(x) if x < 406 then return 1 end return 2 end
  local rec = spy(s)
  local v = rainstar(406, 0, 0, 1)
  setMission({ v }, 1)
  local i = integ(s)
  i:update(500)
  local total, perField = rec:sum()
  T.near("twoFields.total", total, LITRES, LITRES * 0.01)
  T.near("twoFields.field1Half", perField[1] or 0, LITRES * 0.5, LITRES * 0.01)
  T.near("twoFields.field2Half", perField[2] or 0, LITRES * 0.5, LITRES * 0.01)
  T.eq("twoFields.bothMarked", (i:getActiveWateredFields()[1] == true) and (i:getActiveWateredFields()[2] == true), true)
end

-- 6. Two Rainstars in one tick each write their own litres (separate fields, then
-- overlapping in one field).
do
  local s = soil(10); addField(s, 1, -500, -500, 0, 500); addField(s, 2, 0, -500, 500, 500)
  FARMLAND_AT = function(x) if x < 0 then return 1 end return 2 end
  local rec = spy(s)
  local a, b = rainstar(-200, 0, 0, 1), rainstar(200, 37, 1, 0)
  setMission({ a, b }, 1)
  local i = integ(s)
  i:update(500)
  local total, perField = rec:sum()
  T.near("twoRainstars.field1", perField[1] or 0, LITRES, LITRES * 0.01)
  T.near("twoRainstars.field2", perField[2] or 0, LITRES, LITRES * 0.01)
  T.near("twoRainstars.total", total, 2 * LITRES, 2 * LITRES * 0.01)
  T.near("twoRainstars.drainA", a.drained, LITRES, 1e-9)
  T.near("twoRainstars.drainB", b.drained, LITRES, 1e-9)

  local s2 = soil(10); addField(s2, 1, -500, -500, 500, 500)
  FARMLAND_AT = function() return 1 end
  local rec2 = spy(s2)
  setMission({ rainstar(0, 0, 0, 1), rainstar(10, 5, 0, -1) }, 1)
  integ(s2):update(500)
  local t2 = rec2:sum()
  T.near("twoRainstars.overlapTotal", t2, 2 * LITRES, 2 * LITRES * 0.01)
end

-- 7. Bins: a moved gun, a changed store mode and a deleted vehicle rebuild or clear them.
do
  local s = soil(10); addField(s, 1, -500, -500, 500, 500)
  FARMLAND_AT = function() return 1 end
  local rec = spy(s)
  local v = rainstar(0, 0, 0, 1)
  local vehicles = { v }
  setMission(vehicles, 1)
  local i = integ(s)
  i:update(500)
  local cache = s._litreBinCache
  T.ok("bins.cachedAfterTick", type(cache) == "table" and cache[v] ~= nil, "no bin entry for the vehicle")
  local first = type(cache) == "table" and cache[v] or nil

  -- A small move (0.2 m, 0.5 degree) keeps the bins.
  local a = math.rad(0.5); setPose(v, 0.2, 0, math.sin(a), math.cos(a))
  rec:reset(); i:update(500)
  T.ok("bins.smallMoveKeepsBins", first ~= nil and s._litreBinCache[v] == first, "the entry was rebuilt")
  T.near("bins.smallMoveWritten", (rec:sum()), LITRES, LITRES * 0.01)

  -- A 30 m move rebuilds: every written cell lies under the sector at its new place.
  local function outside(ox, oz, dx, dz)
    local ref, n = refShare(ox, oz, dx, dz, 10, 0.25), 0
    for _, w in ipairs(rec.writes) do
      if ref[w.c.cellX .. "," .. w.c.cellZ] == nil then n = n + 1 end
    end
    return n
  end
  setPose(v, 30, 0, 0, 1)
  rec:reset(); i:update(500)
  local far = outside(30, 0, 0, 1)
  T.ok("bins.moveRebuilds", #rec.writes > 0 and far == 0, string.format("%d of %d written cells not under the moved sector", far, #rec.writes))
  T.ok("bins.moveNewEntry", type(s._litreBinCache) == "table" and s._litreBinCache[v] ~= first, "the entry was not rebuilt")

  -- A heading change of 90 degrees rebuilds too.
  setPose(v, 30, 0, 1, 0)
  rec:reset(); i:update(500)
  local behind = outside(30, 0, 1, 0)
  T.ok("bins.turnRebuilds", #rec.writes > 0 and behind == 0, string.format("%d of %d written cells not under the turned sector", behind, #rec.writes))

  -- A cell size change (store grain) rebuilds with the new grain.
  s._cellSize = 20
  rec:reset(); i:update(500)
  local wrongGrain = 0
  for _, w in ipairs(rec.writes) do if w.c.grain ~= 20 then wrongGrain = wrongGrain + 1 end end
  T.ok("bins.grainChangeRebuilds", #rec.writes > 0 and wrongGrain == 0, string.format("%d writes on the old grain", wrongGrain))
  T.near("bins.grainChangeWritten", (rec:sum()), LITRES, LITRES * 0.01)

  -- The vehicle is gone: its entry is cleared on the next tick.
  vehicles[1] = nil
  i:update(500)
  T.ok("bins.deletedVehicleCleared", type(s._litreBinCache) == "table" and s._litreBinCache[v] == nil, "entry still held")

  -- The integration's delete clears what it built.
  vehicles[1] = v
  i:update(500)
  i:delete()
  T.ok("bins.integrationDeleteClears", type(s._litreBinCache) == "table" and s._litreBinCache[v] == nil, "entry still held")
end

-- 7b. The store mode changes (the native map fails closed): the bins are cleared.
do
  local s = soil(10); addField(s, 1, -500, -500, 500, 500)
  FARMLAND_AT = function() return 1 end
  useMap(s)
  local rec = spy(s)
  local v = rainstar(0, 0, 0, 1)
  setMission({ v }, 1)
  local i = integ(s)
  i:update(500)
  local before = type(s._litreBinCache) == "table" and s._litreBinCache[v] or nil
  T.ok("bins.mapEntry", before ~= nil, "no entry on the map")
  s:_failNativeClosed("test refusal")
  T.ok("bins.failClosedClears", type(s._litreBinCache) == "table" and next(s._litreBinCache) == nil, "entries kept after fail-closed")
  rec:reset(); i:update(500)
  local after = type(s._litreBinCache) == "table" and s._litreBinCache[v] or nil
  T.ok("bins.failClosedRebuilds", after ~= nil and after ~= before, "no new entry after fail-closed")
end

-- 8. After cells fill to 1.0, the field's running sum equals the sum of its cells.
do
  local s = soil(10); addField(s, 1, -500, -500, 500, 500, 0.4)
  FARMLAND_AT = function() return 1 end
  s:_writeCell(1, 20, 20, 0.3)            -- one dry relief cell that gets no water
  for _ = 1, 3 do
    s:applyWaterAtCell(1, 5, 5, 0.5)
    s:applyWaterAtCell(1, 15, 5, 0.5)
  end
  local d = s.fieldData[1]
  local sum = 0
  for _, row in pairs(d.cells) do for _, c in pairs(row) do sum = sum + c.moisture end end
  T.near("cellSum.equalsCells", d.cellSum, sum, 1e-9)
  T.near("cellSum.aggregate", s:getFieldAggregate(d), sum / d.cellCount, 1e-9)
end

-- 9. A farmland with no accepted write is not marked as watered. The throw reaches
-- field 1's outline (x <= 400), its farmland margin (400-406) and farmland 2, whose
-- outline is far away.
do
  local s = soil(10); addField(s, 1, -500, -500, 400, 500); addField(s, 2, 2000, -500, 2100, 500)
  FARMLAND_AT = function(x) if x < 406 then return 1 end return 2 end
  local rec = spy(s)
  local v = rainstar(395, 0, 1, 0)
  setMission({ v }, 1)
  local i = integ(s)
  i:update(500)
  local _, perField = rec:sum()
  T.ok("marking.field1Watered", i:getActiveWateredFields()[1] == true and (perField[1] or 0) > 0, "field 1 not marked")
  T.ok("marking.field2NotMarked", i:getActiveWateredFields()[2] == nil, "field 2 marked with no accepted write")
  T.ok("marking.field2NoVehicle", i._activeVehiclesByField[2] == nil, "field 2 lists the Rainstar")
end

-- 10. The time scale multiplies the litres.
do
  local s = soil(10); addField(s, 1, -500, -500, 500, 500)
  FARMLAND_AT = function() return 1 end
  local rec = spy(s)
  local v = rainstar(10, 10, 0, 1)
  setMission({ v }, 3)
  integ(s):update(500)
  T.near("timeScale.x3", (rec:sum()), 3 * LITRES, 3 * LITRES * 0.01)
  T.near("timeScale.drain", v.drained, 3 * LITRES, 1e-9)
end

-- 11. The helper on its own: the parallelogram footprint (the sprayer fix uses it),
-- several footprints split by area, a sector smaller than one step, bad input.
local function pgramShare(fp, cs, h)
  local ax, az = fp.x1 - fp.x0, fp.z1 - fp.z0
  local bx, bz = fp.x2 - fp.x0, fp.z2 - fp.z0
  local det = ax * bz - az * bx
  local xs = { fp.x0, fp.x1, fp.x2, fp.x1 + bx }
  local zs = { fp.z0, fp.z1, fp.z2, fp.z1 + bz }
  local x0, x1 = math.min(unpack(xs)), math.max(unpack(xs))
  local z0, z1 = math.min(unpack(zs)), math.max(unpack(zs))
  local acc, total = {}, 0
  for x = x0 + h / 2, x1, h do
    for z = z0 + h / 2, z1, h do
      local px, pz = x - fp.x0, z - fp.z0
      local s = (px * bz - pz * bx) / det
      local t = (ax * pz - az * px) / det
      if s >= 0 and s <= 1 and t >= 0 and t <= 1 then
        local k = math.floor(x / cs) .. "," .. math.floor(z / cs)
        acc[k] = (acc[k] or 0) + 1; total = total + 1
      end
    end
  end
  for k, c in pairs(acc) do acc[k] = c / total end
  return acc
end

do
  local s = soil(10); addField(s, 1, -500, -500, 500, 500)
  FARMLAND_AT = function() return 1 end
  local rec = spy(s)
  -- A thin boom strip, 27 m wide and 0.4 m deep, turned 30 degrees.
  local c, sn = math.cos(math.rad(30)), math.sin(math.rad(30))
  local strip = { kind = "parallelogram", x0 = 12.3, z0 = 7.1, x1 = 12.3 + 27 * c, z1 = 7.1 + 27 * sn,
    x2 = 12.3 - 0.4 * sn, z2 = 7.1 + 0.4 * c }
  local watered, written = s:spreadLitres({ strip }, 5.0, 2.0, PER_L)
  local total, _, _, maxRep = rec:sum()
  T.near("helper.stripWritten", total, 5.0, 0.05)
  T.near("helper.stripReturnsWritten", written, 5.0, 0.05)
  T.eq("helper.stripOneWritePerCell", maxRep, 1)
  T.ok("helper.stripCells", #rec.writes >= 3, string.format("%d cells written", #rec.writes))
  T.eq("helper.stripWatered", watered[1], true)

  -- A 20 m square turned 20 degrees: each cell gets its share.
  rec:reset()
  local c2, s2 = math.cos(math.rad(20)), math.sin(math.rad(20))
  local sq = { kind = "parallelogram", x0 = -33.3, z0 = 41.7, x1 = -33.3 + 20 * c2, z1 = 41.7 + 20 * s2,
    x2 = -33.3 - 20 * s2, z2 = 41.7 + 20 * c2 }
  s:spreadLitres({ sq }, 8.0, 2.0, PER_L)
  local t2, _, perCell = rec:sum()
  T.near("helper.squareWritten", t2, 8.0, 0.08)
  local e = l1(perCell, pgramShare(sq, 10, 0.25), 8.0)
  T.ok("helper.squareEachCellItsShare", e <= 0.10, string.format("L1 distribution error %.3f (limit 0.10)", e))
end

do
  -- Two footprints in two fields split the litres by area: a skewed parallelogram
  -- (area 200 m2, side lengths 20 m and 14.1 m) and a 10 m square (100 m2).
  local s = soil(10); addField(s, 1, -500, -500, 0, 500); addField(s, 2, 0, -500, 500, 500)
  FARMLAND_AT = function(x) if x < 0 then return 1 end return 2 end
  local rec = spy(s)
  local skew = { kind = "parallelogram", x0 = -100, z0 = 0, x1 = -80, z1 = 0, x2 = -90, z2 = 10 }
  local sq = { kind = "parallelogram", x0 = 100, z0 = 0, x1 = 110, z1 = 0, x2 = 100, z2 = 10 }
  s:spreadLitres({ skew, sq }, 9.0, 2.0, PER_L)
  local _, perField = rec:sum()
  T.near("helper.splitByArea1", perField[1] or 0, 6.0, 0.06)
  T.near("helper.splitByArea2", perField[2] or 0, 3.0, 0.03)

  -- A narrow sector that no grid sample hits (2 m radius, 20 degrees, step 2 m:
  -- the four samples are 45 degrees off its axis) still gets one sample.
  rec:reset()
  local _, w = s:spreadLitres({ { kind = "sector", x = -50, z = 50, dirX = 0, dirZ = 1, radius = 2, arcDeg = 20 } }, 2.0, 2.0, PER_L)
  T.near("helper.tinySectorWritten", (rec:sum()), 2.0, 0.02)
  T.near("helper.tinySectorReturn", w, 2.0, 0.02)

  -- Bad input writes nothing.
  rec:reset()
  local okCount = 0
  for _, args in ipairs({ { nil, 1, 2, PER_L }, { {}, 0, 2, PER_L }, { { sq }, 1, 0, PER_L }, { { sq }, 1, 2, 0 },
      { { sq }, 0 / 0, 2, PER_L }, { { { kind = "parallelogram", x0 = 0, z0 = 0, x1 = 1, z1 = 0 } }, 1, 2, PER_L } }) do
    local watered2, w2 = s:spreadLitres(args[1], args[2], args[3], args[4])
    if next(watered2) == nil and w2 == 0 then okCount = okCount + 1 end
  end
  T.eq("helper.badInputWritesNothing", okCount, 6)
  T.eq("helper.badInputNoWrites", #rec.writes, 0)
end

-- 12. Review fixes: cached bins that go out of date.
do
  -- A cached bin the door refuses (its field went away): the field is not marked,
  -- and the plan is dropped and rebuilt.
  local s = soil(10); addField(s, 1, -500, -500, 406, 500); addField(s, 2, 406, -500, 900, 500)
  FARMLAND_AT = function(x) if x < 406 then return 1 end return 2 end
  local rec = spy(s)
  local v = rainstar(406, 0, 0, 1)
  setMission({ v }, 1)
  local i = integ(s)
  i:update(500)
  local first = s._litreBinCache[v]
  s.fieldData[2] = nil
  rec:reset(); i:update(500)
  local _, perField = rec:sum()
  T.ok("stale.refusedFieldNotMarked", i:getActiveWateredFields()[2] == nil and i._activeVehiclesByField[2] == nil, "field 2 marked after the door refused it")
  T.ok("stale.otherFieldStillWatered", i:getActiveWateredFields()[1] == true and math.abs((perField[1] or 0) - LITRES * 0.5) <= LITRES * 0.01,
    string.format("field 1 got %.3f L", perField[1] or 0))
  T.ok("stale.planDropped", first ~= nil and s._litreBinCache[v] == nil, "the refused plan is still cached")
  i:update(500)
  T.ok("stale.planRebuilt", s._litreBinCache[v] ~= nil and s._litreBinCache[v] ~= first, "no new plan")
end

do
  -- An outline refused now completes later. The plan built on the refusal is kept
  -- for a limited number of reuses only, and a completed outline drops it at once.
  local s = soil(10); addField(s, 1, -500, -500, 500, 500)
  local complete = s._fieldVerts[1]
  s._fieldVerts[1] = { n = 0, refusedAt = 0 }
  FARMLAND_AT = function() return 1 end
  local rec = spy(s)
  local v = rainstar(0, 0, 0, 1)
  setMission({ v }, 1)
  local i = integ(s)
  local prevUses = SoilMoistureSystem.LITRE_BIN_PROVISIONAL_USES
  SoilMoistureSystem.LITRE_BIN_PROVISIONAL_USES = 2
  i:update(500)
  T.eq("provisional.noWaterWhileRefused", #rec.writes, 0)
  T.ok("provisional.limitedUses", s._litreBinCache[v] ~= nil and s._litreBinCache[v].uses == 2, "the plan has no use limit")
  -- The outline appears without a collection: the plan runs out after its uses.
  s._fieldVerts[1] = complete
  i:update(500); i:update(500)
  T.eq("provisional.reusedWithinLimit", #rec.writes, 0)
  i:update(500)
  T.near("provisional.replannedAfterLimit", (rec:sum()), LITRES, LITRES * 0.01)
  -- A complete plan has no use limit.
  T.ok("provisional.completeKeptFreely", s._litreBinCache[v] ~= nil and s._litreBinCache[v].uses == nil, "a complete plan has a use limit")
  SoilMoistureSystem.LITRE_BIN_PROVISIONAL_USES = prevUses

  -- A refused outline completed by a collection drops the plan at once.
  local s2 = soil(10); addField(s2, 1, -500, -500, 500, 500)
  s2._fieldVerts[1] = { n = 0, refusedAt = 0 }
  local rec2 = spy(s2)
  local v2 = rainstar(0, 0, 0, 1)
  setMission({ v2 }, 1)
  local i2 = integ(s2)
  i2:update(500)
  s2._collectParcelPolygons = function() return { { vx = { -500, 500, 500, -500 }, vz = { -500, -500, 500, 500 }, n = 4 } }, false end
  s2._onGeometryCollected = function() end
  s2:_collectAndCacheGeometry(1)
  rec2:reset(); i2:update(500)
  T.near("provisional.waterAfterCollection", (rec2:sum()), LITRES, LITRES * 0.01)
end

do
  -- A complete outline collected, a new field enumerated, the system deleted: all drop the bins.
  local s = soil(10); addField(s, 1, -500, -500, 500, 500)
  FARMLAND_AT = function() return 1 end
  local v = rainstar(0, 0, 0, 1)
  setMission({ v }, 1)
  local i = integ(s)
  i:update(500)
  s._collectParcelPolygons = function() return { { vx = { -500, 500, 500, -500 }, vz = { -500, -500, 500, 500 }, n = 4 } }, false end
  s._onGeometryCollected = function() end
  s:_collectAndCacheGeometry(1)
  T.ok("drop.onGeometryCollected", next(s._litreBinCache) == nil, "bins kept after a new outline")
  i:update(500)
  local prevFM = g_fieldManager
  g_fieldManager = { fields = { { farmland = { id = 7 }, posX = 900, posZ = 900 } } }
  s.detectSoilType = function() return "loam" end
  local ok = pcall(s.enumerateFields, s)
  g_fieldManager = prevFM
  T.ok("drop.onNewField", ok and s.fieldData[7] ~= nil and next(s._litreBinCache) == nil, "bins kept after a new field (enumerate ok=" .. tostring(ok) .. ")")
  i:update(500)
  s:delete()
  T.ok("drop.onDelete", next(s._litreBinCache) == nil, "bins kept after delete")
end

do
  -- The mount has no heading on the ground: the reel body's +Z is used; with
  -- neither, the jet's heading (the spray node's -Z).
  local s = soil(10); addField(s, 1, -500, -500, 500, 500)
  FARMLAND_AT = function() return 1 end
  local rec = spy(s)
  local v = rainstar(0, 0, 0, 1)
  v.mount.dx, v.mount.dz = 0, 0
  v.rootNode.dx, v.rootNode.dz = 0, 1       -- the reel's +Z points north
  setMission({ v }, 1)
  local i = integ(s)
  i:update(500)
  local north = 0
  for _, w in ipairs(rec.writes) do if w.z > -6 then north = north + 1 end end
  T.near("flatMount.written", (rec:sum()), LITRES, LITRES * 0.01)
  T.eq("flatMount.reelHeading", north, #rec.writes)
  rec:reset()
  v.rootNode.dx, v.rootNode.dz = 0, 0
  v.spray.dx, v.spray.dz = -9.9, 0          -- the jet (-Z) points east
  i:update(500)
  local east = 0
  for _, w in ipairs(rec.writes) do if w.x > -6 then east = east + 1 end end
  T.near("flatBody.written", (rec:sum()), LITRES, LITRES * 0.01)
  T.eq("flatBody.sprayHeading", east, #rec.writes)

  -- Malformed footprints write nothing and do not throw.
  local s2 = soil(10); addField(s2, 1, -500, -500, 500, 500)
  local okAll = true
  for _, fps in ipairs({ { { kind = "sector", x = 0, z = 0, dirZ = 1, radius = 5, arcDeg = 90 } }, { 42 },
      { { kind = "sector", x = 0, z = 0, dirX = 0, dirZ = 0, radius = 5, arcDeg = 90 } }, { { kind = "circle" } } }) do
    local ok2, watered, w = pcall(s2.spreadLitres, s2, fps, 1, 2, PER_L)
    if not ok2 or next(watered) ~= nil or w ~= 0 then okAll = false end
  end
  T.ok("helper.malformedFootprints", okAll, "a malformed footprint threw or wrote")
end

-- 13. The spray node turns with the gun (218 degrees over a sweep in game) and sits
-- 0.9 m off the pivot. The sector does not follow it, nor the reel body: it stays
-- on the mount's +Z axis at the pivot, keeps its bins, and covers the same cells.
do
  local s = soil(10); addField(s, 1, -500, -500, 500, 500)
  FARMLAND_AT = function() return 1 end
  local rec = spy(s)
  local v = rainstar(33.3, -21.7, 1.8, -2.4)        -- a body axis of length 3
  setMission({ v }, 1)
  local i = integ(s)
  i:update(500)
  local ref = refShare(33.3, -21.7, 0.6, -0.8, 10, 0.25)
  local total, _, perCell = rec:sum()
  local e = l1(perCell, ref, LITRES)
  T.near("bodyAxis.written", total, LITRES, LITRES * 0.01)
  T.ok("bodyAxis.sectorOnMountAxis", e <= 0.10, string.format("L1 error %.3f against the sector on the mount's +Z axis at the pivot", e))
  local first = s._litreBinCache[v]
  local cells1 = {}
  for _, w in ipairs(rec.writes) do cells1[w.key] = true end
  -- The gun turns 110 degrees: the spray node swings round the pivot.
  local sx, sz = v.spray.x - 33.3, v.spray.z + 21.7
  local c, sn = math.cos(math.rad(110)), math.sin(math.rad(110))
  v.spray.x, v.spray.z = 33.3 + sx * c - sz * sn, -21.7 + sx * sn + sz * c
  v.spray.dx, v.spray.dz = v.spray.dx * c - v.spray.dz * sn, v.spray.dx * sn + v.spray.dz * c
  rec:reset(); i:update(500)
  local same = 0
  for _, w in ipairs(rec.writes) do if cells1[w.key] then same = same + 1 end end
  T.ok("bodyAxis.gunTurnKeepsBins", first ~= nil and s._litreBinCache[v] == first, "the bins were rebuilt when only the gun turned")
  T.ok("bodyAxis.gunTurnSameCells", #rec.writes > 0 and same == #rec.writes, string.format("%d of %d cells the same", same, #rec.writes))
end

-- 14. With the 2 m map on, the sample step comes from the map grain, also where
-- the gun's own point does not resolve to a pixel (off the terrain).
do
  local s = soil(10); addField(s, 1, -500, -500, 500, 500)
  useMap(s)
  T.eq("grain.mapAtPixel", s:getWaterGrainAt(10, 10), 2)
  T.eq("grain.mapOffTerrain", s:getWaterGrainAt(5000, 5000), 2)
  local z = soil(20)
  T.eq("grain.zone", z:getWaterGrainAt(10, 10), 20)
end

-- 15. The gun on a dedicated server: no spray effect node (effects load on clients
-- only). The gun is found by its i3d mapping, so the sector still sits at the cart.
do
  local s = soil(10); addField(s, 1, -500, -500, 500, 500)
  FARMLAND_AT = function() return 1 end
  local rec = spy(s)
  local v = rainstar(120, 40, 0, 1)
  v.spec_sprayer.effects = nil
  setMission({ v }, 1)
  integ(s):update(500)
  local e = l1(select(3, rec:sum()), refShare(120, 40, 0, 1, 10, 0.25), LITRES)
  T.ok("server.noEffectNode", e <= 0.10, string.format("L1 error %.3f against the sector at the cart", e))

  -- A re-exported model whose gun parent is not a component: the reel body is used.
  local s2 = soil(10); addField(s2, 1, -500, -500, 500, 500)
  local rec2 = spy(s2)
  local v2 = rainstar(0, 0, 0, 1)
  v2.components = { { node = v2.rootNode } }
  v2.rootNode.dx, v2.rootNode.dz = 1, 0        -- the reel's +Z points east
  setMission({ v2 }, 1)
  integ(s2):update(500)
  local e2 = l1(select(3, rec2:sum()), refShare(0, 0, 1, 0, 10, 0.25), LITRES)
  T.ok("reexport.mountNotComponent", e2 <= 0.10, string.format("L1 error %.3f against the sector on the reel's +Z", e2))
end

-- 16. The tank pays as before this change: when the throw reaches any farmland,
-- in a field outline or not (a yard), and not when it reaches no farmland.
do
  local s = soil(10); addField(s, 1, 400, -500, 900, 500)
  FARMLAND_AT = function() return 1 end
  local rec = spy(s)
  local v = rainstar(0, 0, 0, 1)               -- on farmland, 400 m from the outline
  setMission({ v }, 1)
  local i = integ(s)
  i:update(500)
  T.eq("drain.yardNoWrite", #rec.writes, 0)
  T.near("drain.yardTankPays", v.drained, LITRES, 1e-9)
  T.ok("drain.yardNoFieldMarked", next(i:getActiveWateredFields()) == nil, "a field is marked with no water")

  local s2 = soil(10); addField(s2, 1, 400, -500, 900, 500)
  FARMLAND_AT = function() return nil end      -- no farmland under the throw
  local v2 = rainstar(0, 0, 0, 1)
  setMission({ v2 }, 1)
  integ(s2):update(500)
  T.eq("drain.noFarmlandNoDrain", v2.drained, 0)
end
