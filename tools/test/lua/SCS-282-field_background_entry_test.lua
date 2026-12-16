--!load: src/WaterBalance.lua, src/WeatherIntegration.lua, src/SoilFineSnapshot.lua, src/CropStressModifier.lua, src/HUDOverlay.lua, src/CropConsultant.lua, src/NPCIntegration.lua, src/FinanceIntegration.lua, src/CoursePlayIntegration.lua, src/integrations/OptionScalingResolver.lua, src/ReleaseGate.lua, src/maps/CropStressValueMap.lua, src/SoilMoistureSystem.lua, src/SoilMoistureSpread.lua, src/SoilMoistureGround.lua, src/IrrigationManager.lua, src/SprayerIntegration.lua, src/IrrigatorSectorIntegration.lua, src/RunoffSystem.lua, src/settings/CropStressSettings.lua, src/settings/CropStressSettingsPanel.lua, src/settings/SettingsHubBridge.lua, src/integrations/CropStressStateLedgerBridge.lua, src/integrations/CropStressNetworkSyncBridge.lua, src/integrations/CropStressMasterHUDBridge.lua, src/events/CropStressMoistureInitEvent.lua, src/events/CropStressHeatRequestEvent.lua, src/events/CropStressHeatResultEvent.lua, src/SaveLoadHandler.lua, src/gui/CsDialogLoader.lua, src/events/CropStressSettingsSyncEvent.lua, src/CropStressManager.lua, src/ui/CsRfPdaGuest.lua, gui/CropConsultantDialog.lua, gui/IrrigationScheduleDialog.lua, tools/test/lua/maint165_main_world.lua, main.lua
-- SCS-282: partial watering raises the field moisture by the water that was applied, and no more.
--
-- THE BUG (issue #282, found on development): on the zone store a positional write
-- (Rainstar, Irrigate Now, a sprayer) started a NEW cell from the MEAN OF THE EXISTING CELLS, and the
-- field value was the mean of the cells that exist. A small wet strip then set the value of the whole
-- field, and the unwatered ground read as wet too. The field moved by several times the water applied.
--
-- THE ENTRY: main.lua's real entry (Mission00.load, loadMission00Finished, onStartMission) builds
-- the manager, its soil system, its irrigation manager and its Rainstar integration. Every row then
-- uses the same doors the game uses: SoilMoistureSystem:applyWaterAtCell (the one public positional
-- door, behind the Rainstar, Irrigate Now and the sprayer), the real IrrigatorSectorIntegration tick
-- with a stub Rainstar, the real IrrigationManager:applyIrrigateNowTransaction, SoilMoistureSystem:
-- hourlyUpdate, setMoisture, and the real SaveLoadHandler on both save surfaces.
--
-- WHAT IS NOT TAKEN FROM THE MOD: the expected numbers. Since part A of the water model (#273) the
-- door takes mm and a loam field's value moves 0.8 / 155 per mm below field capacity (FAO-56
-- Table 19, written here), a cell is 10 m by 10 m, and the correct rise of the field
-- mean in mm is the water that landed (litres, or mm x cell area) divided by the field area. Every
-- row computes it from the cells it wrote or from the litres the tank gave, never from a mod getter.
--
-- WHAT IS MODELLED (the engine is not available): fields are rectangles of field.polygonPoints
-- nodes (getWorldTranslation returns the node position) with the engine's own field.areaHa; a flat
-- ground (no relief cells unless a row asks for them); XMLFile as the SCS-255 bar models it.

local function group(name, fn)
    local ok, err = pcall(fn)
    if not ok then T.ok(name .. " [group crashed]", false, tostring(err)) end
end
local function quiet(fn)
    local realPrint = print
    print = function() end
    local ok, err = pcall(fn)
    print = realPrint
    if not ok then error(err, 0) end
end

Logging = Logging or { info = function() end, warning = function() end, error = function() end, devInfo = function() end }
Permission = Permission or { MASTER_USER = 1 }
Utils.overwrittenFunction = Utils.overwrittenFunction or function(oldFunc, newFunc)
    return function(self, ...) return newFunc(self, oldFunc, ...) end
end
math.atan2 = math.atan2 or function(y, x) return math.atan(y, x) end

local PER_MM = 0.8 / 155         -- value per mm on loam below field capacity (155 mm to 0.8), written here, not read from the mod
local CELL = 10                 -- the cell size on a 4 km terrain
local CELL_M2 = CELL * CELL

-- ---- the world: rectangular fields --------------------------------------------------
function getWorldTranslation(node) return node.x, 0, node.z end
local RECTS = {}
local function rect(id, x0, z0, x1, z1, areaHa)
    local pts = { { x = x0, z = z0 }, { x = x1, z = z0 }, { x = x1, z = z1 }, { x = x0, z = z1 } }
    local f = { farmland = { id = id }, posX = (x0 + x1) / 2, posZ = (z0 + z1) / 2, areaHa = areaHa,
                polygonPoints = pts,
                getCenterOfFieldWorldPosition = function() return (x0 + x1) / 2, (z0 + z1) / 2 end }
    RECTS[id] = { x0 = x0, z0 = z0, x1 = x1, z1 = z1 }
    return f
end
-- Every cell is whole inside its rectangle, so the cells' area is the field's area.
local F_STRIP = rect(1,  0,    0,   60,   230, 1.38)    -- the strip is the field: 6 x 23 cells
local F_5HA   = rect(5,  1000, 0,   1230, 220, 5.06)    -- 23 x 22 cells
local F_10HA  = rect(10, 2000, 0,   2450, 220, 9.90)    -- 45 x 22 cells
local F_BIG   = rect(20, 3000, 0,   3600, 340, 20.40)   -- 60 x 34 = 2040 cells: past the 1000 cap
local F_NOAREA = rect(30, 4000, 0,  4230, 220, nil)     -- no areaHa
local F_ZERO  = rect(31, 4500, 0,   4730, 220, 0)       -- areaHa 0
local F_STAR  = rect(6,  5000, 0,   5230, 220, 5.06)    -- the Rainstar field
local F_SAVE  = rect(7,  6000, 0,   6230, 220, 5.06)    -- save and reload
g_fieldManager = { fields = { F_STRIP, F_5HA, F_10HA, F_BIG, F_NOAREA, F_ZERO, F_STAR, F_SAVE } }
g_farmlandManager = {
    getFarmlandAtWorldPosition = function(_, x, z)
        for id, r in pairs(RECTS) do
            if x >= r.x0 and x < r.x1 and z >= r.z0 and z < r.z1 then return { id = id } end
        end
        return nil
    end,
    getFarmlandOwner = function(_, _id) return 1 end,
}
g_vehicleTypeManager = { types = {} }
g_fillTypeManager = { getFillTypeIndexByName = function(_, n) if n == "WATER" then return 7 end return nil end }
ToolType = ToolType or { UNDEFINED = 0 }

local mission = g_currentMission
mission.settingsHub = { registerModule = function() return true end }
mission.fieldManager = nil
mission.addMoney = mission.addMoney or function() end   -- Irrigate Now charges one running hour (SCS-273)
mission.missionDynamicInfo = mission.missionDynamicInfo or { isMultiplayer = false }
g_settingsHub = nil

local mgr, soil
local function cellsOf(id, x0, z0, x1, z1)
    local out = {}
    for cx = math.floor(x0 / CELL), math.floor(x1 / CELL) - 1 do
        for cz = math.floor(z0 / CELL), math.floor(z1 / CELL) - 1 do out[#out + 1] = { (cx + 0.5) * CELL, (cz + 0.5) * CELL } end
    end
    return out
end
-- A clean field at a value, with no cell and no background.
local function clean(id, value)
    local d = soil.fieldData[id]
    d.cells, d.cellCount, d.cellSum, d.background = {}, 0, 0, nil
    d.moisture, d.mapPending, d.aggregateState = value, 0, "CURRENT"
    return d
end
-- One pull: depth mm on every cell of a rectangle, through the public door. Returns the water in m3 x 1000 (litres).
local function pull(id, x0, z0, x1, z1, mm)
    local n, refused = 0, 0
    for _, c in ipairs(cellsOf(id, x0, z0, x1, z1)) do
        if soil:applyWaterAtCell(id, c[1], c[2], mm) ~= true then refused = refused + 1 end
        n = n + 1
    end
    T.eq(string.format("pull: field %d, %d cells at %g mm, none refused", id, n, mm), refused, 0)
    return n * CELL_M2 * mm
end
local function areaM2(id) local r = RECTS[id]; return (r.x1 - r.x0) * (r.z1 - r.z0) end
local function mmOf(v) return v / PER_MM end
local function fieldValue(id) return (soil:getMoisture(id)) end

group("E0 entry", function()
    g_server, g_client = { broadcastEvent = function() end }, nil
    quiet(function() Mission00.load(mission) end)
    quiet(function() Mission00.loadMission00Finished(mission) end)
    quiet(function() Mission00.onStartMission(mission) end)
    mgr = mission.cropStressManager
    soil = mgr.soilSystem
    quiet(function() soil:enumerateFields() end)
    quiet(function() mgr:buildFieldMap() end)
    -- The soil class is a seeded random pick per field; every number here is loam.
    for _, d in pairs(soil.fieldData) do d.soilType = "loamy" end
    T.ok("E0 [reached] main.lua built the manager and its soil system tracks the fields",
        mgr ~= nil and soil ~= nil and soil.fieldData[5] ~= nil and soil.fieldData[1] ~= nil)
    T.ok("E0 the zone store is the store (no moisture map)", soil:mapActive() == false)
    T.eq("E0 the cell is 10 m", soil:getCellSize(), CELL)
    T.near("E0 the field record has the engine's area (5.06 ha)", soil.fieldData[5].areaM2 or -1, 50600, 1e-6)
    T.eq("E0 no areaHa gives a record with no area", soil.fieldData[30].areaM2, nil)
    T.eq("E0 areaHa 0 gives a record with no area", soil.fieldData[31].areaM2, nil)
end)

-- A. ONE PULL on a strip. Each row: the correct rise of the field mean = water / field area.
local function rise(id, strip, mm)
    local d = clean(id, 0.50)
    local before = fieldValue(id)
    local litres = pull(id, strip[1], strip[2], strip[3], strip[4], mm)
    local got = mmOf(fieldValue(id) - before)
    local want = litres / areaM2(id)          -- L per m2 = mm
    return got, want, litres
end

group("A1 one pull, the field is the strip (1.38 ha)", function()
    local got, want = rise(1, { 0, 0, 60, 230 }, 43)
    T.near("A1 the field mean rises by the water applied (43 mm)", got, want, 0.01)
    T.near("A1 ratio 1.00", got / want, 1.0, 0.001)
end)
group("A2 one pull on a 5 ha field", function()
    local got, want = rise(5, { 1000, 0, 1060, 220 }, 43)
    T.near("A2 want = 43 x 132 cells x 100 m2 / 50 600 m2 = 11.2 mm", want, 11.2174, 0.001)
    T.near("A2 the field mean rises by the water applied", got, want, 0.01)
    T.near("A2 ratio 1.00", got / want, 1.0, 0.001)
    local strip = soil:getMoisture(5, 1005, 5)
    local away = soil:getMoisture(5, 1205, 105)
    T.near("A2 the strip is wet (0.50 + 43 mm)", strip, 0.50 + 43 * PER_MM, 1e-9)
    T.near("A2 the unwatered ground keeps its own value (0.50)", away, 0.50, 1e-9)
end)
group("A3 one pull on a 10 ha field", function()
    local got, want = rise(10, { 2000, 0, 2060, 220 }, 43)
    T.near("A3 want = 43 x 132 x 100 / 99 000 = 5.73 mm", want, 5.7333, 0.001)
    T.near("A3 the field mean rises by the water applied", got, want, 0.01)
    T.near("A3 ratio 1.00", got / want, 1.0, 0.001)
end)
group("A4 four pulls that cover a 5 ha field", function()
    clean(5, 0.50)
    local before = fieldValue(5)
    local litres = 0
    local strips = { { 1000, 1060 }, { 1060, 1120 }, { 1120, 1180 }, { 1180, 1230 } }
    for i, s in ipairs(strips) do
        litres = litres + pull(5, s[1], 0, s[2], 220, 43)
        T.near("A4 after pull " .. i .. " the field mean is the water applied so far",
            mmOf(fieldValue(5) - before), litres / 50600, 0.01)
    end
    T.near("A4 the field is covered: it rose 43 mm, not more", mmOf(fieldValue(5) - before), 43, 0.01)
    T.near("A4 the cell mean and the field value now agree", soil:getFieldAggregate(soil.fieldData[5]), 0.50 + 43 * PER_MM, 1e-9)
end)

-- B. A parked Rainstar, the real integration tick, for the water of one game hour at 20 L/s.
local function rainstar(x, z)
    local mount = { x = x, z = z, dx = 0, dz = 1 }
    local pivot = { x = x, z = z, dx = 0, dz = 1, parent = mount }
    local spray = { x = x + 0.9, z = z, dx = 9.9, dz = 0, parent = pivot }
    local root = { x = x, z = z - 30, dx = 1, dz = 0 }
    local v = { typeName = "FS25_SeasonalCropStress.rwsmPlayRainstar", rootNode = root,
        mount = mount, pivot = pivot, spray = spray, level = 1e9, drained = 0,
        components = { { node = root }, { node = {} }, { node = mount } },
        i3dMappings = { Regner_vis = { nodeId = pivot } },
        spec_sprayer = { fillUnitIndex = 1, effects = { { node = spray } } } }
    function v:getIsTurnedOn() return true end
    function v:getFillUnitFillLevel(_) return self.level end
    function v:getFillUnitFillType(_) return 7 end
    function v:getOwnerFarmId() return 1 end
    function v:addFillUnitFillLevel(_farm, _fu, delta) self.level = self.level + delta; self.drained = self.drained - delta end
    return v
end
function getWorldTranslation(node) return node.x, 0, node.z end
function localDirectionToWorld(node, _lx, _ly, lz) return node.dx * lz, 0, node.dz * lz end
function getParent(node) return node.parent end

group("B a Rainstar parked for one game hour on a 5 ha field", function()
    clean(6, 0.50)
    local v = rainstar(5115, 110)
    mission.vehicleSystem = { vehicles = { v } }
    mission.getIsServer = function() return true end
    mission.missionInfo = mission.missionInfo or {}
    mission.missionInfo.timeScale = 12
    local integ = IrrigatorSectorIntegration.new(mgr)
    integ:initialize()
    local before = fieldValue(6)
    -- 20 L/s x 3600 s = 72 000 L. At time scale 12 a 500 ms tick throws 120 L: 600 ticks.
    for _ = 1, 600 do quiet(function() integ:update(500) end) end
    T.near("B the tank gave one game hour of water (72 000 L)", v.drained, 72000, 72)
    local want = v.drained / 50600             -- the sector is wholly inside the field
    T.near("B want = about 1.4 mm", want, 1.42, 0.01)
    T.near("B the field mean rises by the litres thrown, spread on the field", mmOf(fieldValue(6) - before), want, 0.02)
    T.near("B ratio 1.00", mmOf(fieldValue(6) - before) / want, 1.0, 0.002)
    local d = soil.fieldData[6]
    T.ok("B the water stayed in a few cells (the rest of the field is untouched)", d.cellCount > 0 and d.cellCount < 40, tostring(d.cellCount))
    T.near("B the ground far from the gun keeps its value", soil:getMoisture(6, 5015, 15), 0.50, 1e-9)
    mission.vehicleSystem = { vehicles = {} }
end)

-- C. Irrigate Now: the real transaction, a pivot of 150 m radius on a 9.9 ha field.
group("C Irrigate Now from a pivot of 150 m radius on a 9.9 ha field", function()
    clean(10, 0.20)   -- low enough that the whole running hour stays below field capacity (the value is linear in mm there)
    local im = mgr.irrigationManager
    im.waterSources[1] = { id = 1, finite = false, hasWater = true }
    local px, pz = 2225, 110
    im.systems[10] = { id = 10, type = "pivot", waterSourceId = 1, ownerFarmId = 1, coveredFields = { 10 },
        x = px, z = pz, radius = 150, flowRatePerHour = 3 * PER_MM, pressureMultiplier = 1.0 }
    im.isFiniteWaterActive = function() return false end
    mgr.settings = mgr.settings or { enabled = true }
    local before = fieldValue(10)
    local r = im:applyIrrigateNowTransaction(10, 1, -1)
    T.ok("C Irrigate Now succeeded", r.accepted == true, tostring(r.resultCode))
    -- the cells whose centre is in the circle and in the field, counted here
    local n = 0
    for _, c in ipairs(cellsOf(10, 2000, 0, 2450, 220)) do
        local dx, dz = c[1] - px, c[2] - pz
        if dx * dx + dz * dz <= 150 * 150 then n = n + 1 end
    end
    T.eq("C the transaction wrote the cells the circle covers", r.acceptedTargetCount, n)
    -- One running GAME hour is f real hours (SCS-273, A-10): f = 30.44 / 1 day per period, written here.
    local fHere = 30.44 / g_currentMission.environment.daysPerPeriod
    local want = n * CELL_M2 * 3 * fHere / 99000
    T.ok("C the pivot covers part of the field, not all of it", n > 100 and n < 990, tostring(n))
    T.near("C the field mean rises by the water applied", mmOf(fieldValue(10) - before), want, 0.01)
    T.near("C ratio 1.00", mmOf(fieldValue(10) - before) / want, 1.0, 0.002)
    T.near("C ground outside the circle keeps 0.20", soil:getMoisture(10, 2445, 5), 0.20, 1e-9)
end)

-- D. The ground with no cell, hour by hour and by a field-wide set.
group("D1 the hourly step moves the ground with no cell like the cells", function()
    clean(5, 0.50)
    pull(5, 1000, 0, 1060, 220, 43)
    local strip0, away0, field0 = soil:getMoisture(5, 1005, 5), soil:getMoisture(5, 1205, 105), fieldValue(5)
    -- SCS-273: the span's water in mm: 2 mm of rain, no demand (the same on every field).
    local weather = { getRainMm = function() return 2.0 end, getSpanReferenceEt = function() return 0.0 end }
    quiet(function() soil:hourlyUpdate(weather, 1) end)
    local strip1, away1, field1 = soil:getMoisture(5, 1005, 5), soil:getMoisture(5, 1205, 105), fieldValue(5)
    local net = strip1 - strip0
    T.ok("D1 the hour put water on the strip", net > 0, tostring(net))
    T.near("D1 the ground with no cell took the same water", away1 - away0, net, 1e-12)
    T.near("D1 the field value took the same water", field1 - field0, net, 1e-12)
    T.near("D1 the strip is still wetter than the rest by the same 43 mm", strip1 - away1, 43 * PER_MM, 1e-12)
end)
group("D2 a field-wide set moves the ground with no cell and every cell by the same amount", function()
    clean(5, 0.50)
    pull(5, 1000, 0, 1060, 220, 43)
    soil:setMoisture(5, 0.40)
    T.near("D2 the field value is the value that was set", fieldValue(5), 0.40, 1e-9)
    T.near("D2 the strip is still 43 mm wetter than the rest",
        soil:getMoisture(5, 1005, 5) - soil:getMoisture(5, 1205, 105), 43 * PER_MM, 1e-9)
end)
group("D3 the daily spread keeps the water of a strip in the strip", function()
    clean(5, 0.50)
    pull(5, 1000, 0, 1060, 220, 43)
    -- two cells of the strip unequal, so the spread has something to move
    soil:applyWaterAtCell(5, 1005, 5, 10)   -- stays below field capacity: the value is linear in mm there
    local away0, field0 = soil:getMoisture(5, 1205, 105), fieldValue(5)
    local nCells = soil.fieldData[5].cellCount
    quiet(function() soil:settleDaily(3) end)
    T.near("D3 the ground with no cell did not take any water from the strip", soil:getMoisture(5, 1205, 105), away0, 1e-12)
    T.near("D3 the field value is unchanged by the spread", fieldValue(5), field0, 1e-9)
    T.eq("D3 the cells are the same cells", soil.fieldData[5].cellCount, nCells)
end)

-- E. The cell cap: water that cannot get a cell goes to the ground with no cell.
group("E the cell cap", function()
    clean(20, 0.50)
    local before = fieldValue(20)
    local litres = 0
    local cells = cellsOf(20, 3000, 0, 3600, 340)
    for i = 1, 1000 do
        soil:applyWaterAtCell(20, cells[i][1], cells[i][2], 10)
        litres = litres + 10 * CELL_M2
    end
    T.eq("E 1000 cells exist (the cap)", soil.fieldData[20].cellCount, 1000)
    T.near("E at the cap the field mean is the water applied", mmOf(fieldValue(20) - before), litres / 204000, 0.005)
    local pending0 = soil.fieldData[20].mapPending or 0
    -- 40 more cells past the cap, 43 mm each
    for i = 1001, 1040 do
        local ok = soil:applyWaterAtCell(20, cells[i][1], cells[i][2], 43)
        if ok ~= true then T.ok("E past the cap the water is accepted", false) end
        litres = litres + 43 * CELL_M2
    end
    T.eq("E no new cell past the cap", soil.fieldData[20].cellCount, 1000)
    T.near("E the water past the cap is not parked in the pending carry", soil.fieldData[20].mapPending or 0, pending0, 1e-12)
    T.near("E the field mean rose by all the water applied", mmOf(fieldValue(20) - before), litres / 204000, 0.005)
    -- the 40 cells x 100 m2 x 43 mm spread on the 104 000 m2 that has no cell: 1.654 mm on top of 0.50
    local bgRise = mmOf(soil:getMoisture(20, cells[2000][1], cells[2000][2]) - 0.50)
    T.near("E the ground with no cell took that water (1.65 mm)", bgRise, 40 * CELL_M2 * 43 / 104000, 0.005)
end)

-- E2. The cell cap with cells that cover the whole field (SCS-273: the water shares over the cells, in mm).
group("E2 at the cap with the cells covering the whole field the water is shared over the cells in mm", function()
    clean(20, 0.20)
    local d = soil.fieldData[20]
    local cells = cellsOf(20, 3000, 0, 3600, 340)
    for i = 1, 1000 do soil:applyWaterAtCell(20, cells[i][1], cells[i][2], 10) end
    d.areaM2 = 1000 * CELL_M2          -- the 1000 cells are the whole field
    local first = soil:getMoisture(20, cells[1][1], cells[1][2])
    soil:applyWaterAtCell(20, cells[1500][1], cells[1500][2], 30)   -- no cell can be made: 30 mm shared by 1000 cells
    T.eq("E2 still 1000 cells", d.cellCount, 1000)
    T.near("E2 each cell took 30 / 1000 mm", mmOf(soil:getMoisture(20, cells[1][1], cells[1][2]) - first), 0.03, 1e-6)
end)

-- F. Edge cases: no area, area 0.
group("F no field area: the cell mean, no division by zero", function()
    for _, id in ipairs({ 30, 31 }) do
        clean(id, 0.50)
        local ok = soil:applyWaterAtCell(id, RECTS[id].x0 + 5, 5, 43)
        T.ok("F field " .. id .. " takes the water", ok == true)
        local v = fieldValue(id)
        T.ok("F field " .. id .. " reads a finite number", type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge, tostring(v))
        T.near("F field " .. id .. " keeps the cell mean (the old rule: the one cell)", v, 0.50 + 43 * PER_MM, 1e-9)
        quiet(function() soil:hourlyUpdate({ getRainMm = function() return 0 end, getSpanReferenceEt = function() return 0 end }, 1) end)
        T.ok("F field " .. id .. " survives an hour", type(fieldValue(id)) == "number")
        soil:setMoisture(id, 0.30)
        T.near("F field " .. id .. " takes a set", fieldValue(id), 0.30, 1e-9)
    end
end)
group("F1 an area of 0 on a record is no area", function()
    local d = clean(5, 0.50)
    pull(5, 1000, 0, 1060, 220, 43)
    d.areaM2 = 0
    local v = fieldValue(5)
    T.ok("F1 an area of 0 gives a finite value", type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge, tostring(v))
    T.near("F1 and it is the cell mean", v, 0.50 + 43 * PER_MM, 1e-9)
    d.areaM2 = 5000          -- smaller than the 132 cells it holds: the cells fill the field
    T.near("F1 cells that fill the field are the field value (no negative background weight)", fieldValue(5), 0.50 + 43 * PER_MM, 1e-9)
    d.areaM2 = 50600
end)
group("F3 a record that has cells and no stored background uses the field value", function()
    local d = clean(5, 0.45)
    d.cells = { [100] = { [0] = { moisture = 0.70 } } }
    d.cellCount, d.cellSum = 1, 0.70
    T.near("F3 the ground with no cell reads the field value, not 0", soil:getMoisture(5, 1205, 105), 0.45, 1e-12)
    soil:applyWaterAtCell(5, 1215, 105, 10)
    T.near("F3 a new cell starts from it", soil:getMoisture(5, 1215, 105), 0.45 + 10 * PER_MM, 1e-12)
end)
group("F2 a field with no cell reads its own value", function()
    clean(5, 0.37)
    T.near("F2 getMoisture(field)", fieldValue(5), 0.37, 1e-12)
    T.near("F2 getMoisture(field, x, z)", soil:getMoisture(5, 1005, 5), 0.37, 1e-12)
    soil:applyWaterAtCell(5, 1005, 5, 10)
    T.near("F2 the first cell starts from the field value (0.37 + 10 mm)", soil:getMoisture(5, 1005, 5), 0.37 + 10 * PER_MM, 1e-12)
    T.near("F2 the rest of the field still reads 0.37", soil:getMoisture(5, 1205, 105), 0.37, 1e-12)
    T.near("F2 a second cell starts from 0.37, not from the first cell", (function()
        soil:applyWaterAtCell(5, 1015, 5, 10)
        return soil:getMoisture(5, 1015, 5)
    end)(), 0.37 + 10 * PER_MM, 1e-12)
end)

-- G. A multiplayer client reads the synced field value, not its own cells.
group("G a client with the zone store", function()
    clean(5, 0.50)
    pull(5, 1000, 0, 1060, 220, 43)
    local server = fieldValue(5)
    T.ok("G the server value is not the 0.50 start", server > 0.50)
    local sg, cg = g_server, g_client
    g_server, g_client = nil, { getServerConnection = function() return {} end }
    local d = soil.fieldData[5]
    local keep = d.moisture
    d.moisture = 0.5215          -- the value the server synced
    local ok, err = pcall(function()
        T.near("G a client's field read is the synced value", (soil:getMoisture(5)), 0.5215, 1e-12)
        T.near("G a client's aggregate is the synced value", soil:getFieldAggregate(d), 0.5215, 1e-12)
        T.near("G a client's positional read in its own cell stays the cell", soil:getMoisture(5, 1005, 5), 0.50 + 43 * PER_MM, 1e-9)
    end)
    local okw, errw = pcall(function()
        soil:applyWaterAtCell(5, 1215, 5, 5)
        T.near("G a client's own water write leaves the synced field value alone", d.moisture, 0.5215, 1e-12)
    end)
    if not okw then T.ok("G [write crashed]", false, tostring(errw)) end
    g_server, g_client = sg, cg
    d.moisture = keep
    if not ok then T.ok("G [crashed]", false, tostring(err)) end
    server = server + 5 * PER_MM * CELL_M2 / 50600     -- the client's one extra cell write
    T.near("G the server reads its cells and background as before", fieldValue(5), server, 1e-9)
    local sg2 = g_server
    g_server, g_client = nil, nil
    T.near("G no server and no client (a bench) is not a client: it reads the cells", fieldValue(5), server, 1e-9)
    g_server = sg2
end)

-- H. Save and reload on both surfaces, and an old save.
local DISK = {}
local function copy(t) local o = {}; for k, v in pairs(t) do o[k] = v end; return o end
fileExists = function(p) return DISK[p] ~= nil end
local XMLObj = {}
XMLObj.__index = XMLObj
local function set(self, k, v) self.data[k] = v end
local function get(self, k) return self.data[k] end
XMLObj.setInt, XMLObj.setFloat, XMLObj.setBool, XMLObj.setString = set, set, set, set
XMLObj.getInt, XMLObj.getFloat, XMLObj.getString = get, get, get
function XMLObj:getBool(k) return self.data[k] end
function XMLObj:hasProperty(k) return self.data[k] ~= nil end
function XMLObj:save() DISK[self.path] = copy(self.data); return true end
function XMLObj:delete() end
XMLFile = {
    create = function(_n, path, root) return setmetatable({ path = path, root = root, data = {} }, XMLObj) end,
    load = function(_n, path)
        if DISK[path] == nil then return nil end
        return setmetatable({ path = path, data = copy(DISK[path]) }, XMLObj)
    end,
}
local OWN = "sg/cropStressData.xml"
local function deepCopy(v)
    if type(v) ~= "table" then return v end
    local o = {}
    for k, x in pairs(v) do o[k] = deepCopy(x) end
    return o
end

-- A manager over the real handler and a real soil system that has this field enumerated.
local function loadedManager(ledgerBlock)
    CropStressStateLedgerBridge.active = ledgerBlock ~= nil
    CropStressStateLedgerBridge.delivered = ledgerBlock ~= nil
    CropStressStateLedgerBridge.pendingState = deepCopy(ledgerBlock)
    local m = setmetatable({}, CropStressManager)
    m.isInitialized = true
    m.soilSystem = SoilMoistureSystem.new({})
    m.soilSystem.providerMode = "ZONE"
    m.soilSystem.valueMap = nil
    m.soilSystem.fieldData[7] = { fieldId = 7, moisture = 0.50, soilType = "loamy", areaM2 = 50600 }
    m.stressModifier = { fieldStress = {}, getStress = function(self, fid) return self.fieldStress[fid] or 0 end }
    m.irrigationManager = { systems = {}, activateSystem = function() end }
    m.hudOverlay = { isVisible = false, firstRunShown = false }
    m.npcIntegration = { getRetainedLegacyTrust = function() return nil end, applyLoadedState = function() end }
    m.sprayerIntegration = { initialize = function() end }
    m.irrigatorSectorIntegration = { initialize = function() end }
    m.saveLoad = SaveLoadHandler.new(m)
    m.saveLoad:initialize()
    local r = m:_restoreState()
    r.fieldsReady, r.mapReady, r.settingsLoaded, r.absorptionFrozen = true, true, true, true
    m:loadFromXMLFile()
    return m
end
local function savedManager()
    local m = loadedManager(nil)
    local d = m.soilSystem.fieldData[7]
    d.cells, d.cellCount, d.cellSum = {}, 0, 0
    d.moisture, d.background = 0.50, nil
    return m
end

local function stripCells(m)
    local s = m.soilSystem
    for _, c in ipairs(cellsOf(7, 6000, 0, 6060, 220)) do
        if s:applyWaterAtCell(7, c[1], c[2], 43) ~= true then T.ok("H the strip cell takes its water", false) end
    end
end
local function reads(m)
    local s = m.soilSystem
    return (s:getMoisture(7)), s:getMoisture(7, 6005, 5), s:getMoisture(7, 6205, 105)
end
local function sayReads(tag, m, field, strip, away)
    local f, st, aw = reads(m)
    T.near(tag .. " the field value", f, field, 1e-4)
    T.near(tag .. " the strip cell", st, strip, 1e-4)
    T.near(tag .. " the ground with no cell", aw, away, 1e-4)
end
local function resetSave()
    for k in pairs(DISK) do DISK[k] = nil end
    g_currentMission.missionInfo = { savegameDirectory = "sg" }
    g_currentMission.environment = g_currentMission.environment or {}
    local env = g_currentMission.environment
    env.currentHour, env.currentMonotonicDay, env.currentDay, env.daysPerPeriod, env.dayTime = 2, 2, 2, 1, 7200000
    CropStressStateLedgerBridge.active, CropStressStateLedgerBridge.delivered, CropStressStateLedgerBridge.pendingState = false, false, nil
end

local WET = 0.50 + 43 * PER_MM
group("H1 own save file", function()
    resetSave()
    local m = savedManager()
    stripCells(m)
    local field = reads(m)
    local want = 0.50 + 43 * PER_MM * (6 * 22 * CELL_M2) / 50600
    T.near("H1 before the save the field value is the water applied over the area", field, want, 1e-9)
    m:saveToXMLFile(nil, g_currentMission.missionInfo)
    T.near("H1 the file carries the background of the ground with no cell",
        DISK[OWN]["cropStress.fields.field(0)#background"] or -1, 0.50, 1e-9)
    local m2 = loadedManager(nil)
    sayReads("H1 after the reload", m2, want, WET, 0.50)
    T.near("H1 the reloaded record keeps the background", m2.soilSystem.fieldData[7].background or -1, 0.50, 1e-9)
end)
group("H2 StateLedger copy", function()
    resetSave()
    local m = savedManager()
    stripCells(m)
    local want = 0.50 + 43 * PER_MM * (6 * 22 * CELL_M2) / 50600
    local block = deepCopy(CropStressStateLedgerBridge.buildState(m))
    T.near("H2 the ledger row carries the background", block.state.fields[7].background or -1, 0.50, 1e-9)
    for k in pairs(DISK) do DISK[k] = nil end
    local m2 = loadedManager(block)
    sayReads("H2 after the reload", m2, want, WET, 0.50)
end)
-- What the code before this change saved for a strip of wet cells: the field value was the mean of
-- the cells (the envelope's aggregate too), and there was no background.
local function oldRuleState(m)
    stripCells(m)
    local d = m.soilSystem.fieldData[7]
    d.moisture = WET
    d.background = nil
end
group("H3 an old save: no background, the saved field value is the background, the wet cells stay", function()
    resetSave()
    local m = savedManager()
    oldRuleState(m)
    local block = deepCopy(CropStressStateLedgerBridge.buildState(m))
    block.state.fields[7].background = nil
    local m2 = loadedManager(block)
    sayReads("H3 ledger, old row", m2, WET, WET, WET)
    -- and the own file
    resetSave()
    m = savedManager()
    oldRuleState(m)
    m:saveToXMLFile(nil, g_currentMission.missionInfo)
    DISK[OWN]["cropStress.fields.field(0)#background"] = nil
    local m3 = loadedManager(nil)
    sayReads("H3 own file, old row", m3, WET, WET, WET)
    T.near("H3 the background is the saved value, not 0", m3.soilSystem.fieldData[7].background or -1, WET, 1e-9)
    T.eq("H3 the wet cells are kept", m3.soilSystem.fieldData[7].cellCount, 132)
    -- a new cell on that old save starts from the background (the saved value)
    m3.soilSystem:applyWaterAtCell(7, 6205, 105, 10)
    T.near("H3 a new cell starts from the background", m3.soilSystem:getMoisture(7, 6205, 105), WET + 10 * PER_MM, 1e-4)
    -- an old row with no value at all and cells: the cell mean is the background
    resetSave()
    m = savedManager()
    oldRuleState(m)
    block = deepCopy(CropStressStateLedgerBridge.buildState(m))
    block.state.fields[7].background, block.state.fields[7].moisture = nil, nil
    block.state.moistureEnvelope = nil
    local m4 = loadedManager(block)
    sayReads("H3 old row with no saved value", m4, WET, WET, WET)
end)
group("H3b an old save whose saved value is not the cell mean: the saved value is the background", function()
    resetSave()
    local m = savedManager()
    stripCells(m)
    local d = m.soilSystem.fieldData[7]
    d.moisture, d.background = 0.55, nil
    local block = deepCopy(CropStressStateLedgerBridge.buildState(m))
    block.state.fields[7].background = nil
    local m2 = loadedManager(block)
    sayReads("H3b", m2, 0.55 + (WET - 0.55) * (6 * 22 * CELL_M2) / 50600, WET, 0.55)
end)
group("H4 a field with no cell saves no background", function()
    resetSave()
    local m = savedManager()
    m:saveToXMLFile(nil, g_currentMission.missionInfo)
    T.eq("H4 no cells, no background in the file", DISK[OWN]["cropStress.fields.field(0)#background"], nil)
    local block = deepCopy(CropStressStateLedgerBridge.buildState(m))
    T.eq("H4 no cells, no background in the ledger row", block.state.fields[7].background, nil)
end)

-- I. Relief cells start from the field's value, and the water that follows is counted by area.
group("I relief cells, then a pull", function()
    clean(5, 0.50)
    getTerrainHeightAtWorldPos = function(_node, x, _y, _z) return ((math.floor(x / 10)) % 4 == 0) and 10 or 0 end
    g_terrainNode = 1
    local d = soil.fieldData[5]
    d.reliefScan = false
    quiet(function() soil:materialiseRelief(5) end)
    getTerrainHeightAtWorldPos, g_terrainNode = nil, nil
    local relief = d.cellCount
    T.ok("I the relief pass made cells (a quarter of the field's 506)", relief > 100 and relief < 160, tostring(relief))
    T.near("I the field value did not move", fieldValue(5), 0.50, 1e-12)
    local before = fieldValue(5)
    local litres = pull(5, 1000, 0, 1060, 220, 43)
    T.near("I the field mean rises by the water applied", mmOf(fieldValue(5) - before), litres / 50600, 0.01)
    T.near("I a cell outside the strip is still 0.50", soil:getMoisture(5, 1205, 105), 0.50, 1e-12)
end)
