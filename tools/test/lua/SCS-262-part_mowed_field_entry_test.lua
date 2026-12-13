--!load: src/WaterBalance.lua, src/WeatherIntegration.lua, src/SoilFineSnapshot.lua, src/CropStressModifier.lua, src/ForageLedger.lua, src/HUDOverlay.lua, src/CropConsultant.lua, src/NPCIntegration.lua, src/FinanceIntegration.lua, src/CoursePlayIntegration.lua, src/integrations/OptionScalingResolver.lua, src/ReleaseGate.lua, src/maps/CropStressValueMap.lua, src/SoilMoistureSystem.lua, src/SoilMoistureGround.lua, src/IrrigationManager.lua, src/RunoffSystem.lua, src/settings/CropStressSettings.lua, src/settings/CropStressSettingsPanel.lua, src/settings/SettingsHubBridge.lua, src/integrations/CropStressStateLedgerBridge.lua, src/integrations/CropStressNetworkSyncBridge.lua, src/integrations/CropStressMasterHUDBridge.lua, src/events/CropStressMoistureInitEvent.lua, src/events/CropStressHeatRequestEvent.lua, src/events/CropStressHeatResultEvent.lua, src/SaveLoadHandler.lua, src/gui/CsDialogLoader.lua, src/events/CropStressSettingsSyncEvent.lua, src/CropStressManager.lua, src/ui/CsRfPdaGuest.lua, gui/CropConsultantDialog.lua, gui/IrrigationScheduleDialog.lua, tools/test/lua/maint165_main_world.lua, main.lua
-- #262 part-mowed field: each part of a forage field cut in a different growth step keeps
-- its own drought stress, and each cut is charged the stress of the part it cuts.
-- On the part D water model (#293): a field keeps drought sums (sumTp, sumD, mm); each part
-- keeps its own pair, and an hour adds the field's water (lastTp, lastTa) to the sums of the
-- parts whose own growth state is in the drought window. A stress of s is the pair
-- (tp 100, d s x cap x 100) (the loss d / max(tp, 100) = s x cap).
--
-- THE ENGINE, as this double copies it:
--   * The ground is 1 m pixels of grass. FieldState.new():update(x, z) reads the pixel at
--     (x, z) (the engine's point read, FieldManager uses it at 0.5 m cells).
--   * A mower cut (FSDensityMapUtil.updateMowerArea) turns every harvest-ready pixel
--     (3 or 4) whose centre is inside the work-area parallelogram into cut (5), and
--     returns that pixel count as changedArea; then the mower asks
--     g_currentMission:getHarvestScaleMultiplier (Mower.md:1214-1292).
--   * A growth step (the end of a period, grass.xml:69-149): cut 5 -> greenSmall 2,
--     greenSmall 2 -> greenMiddle 3, greenMiddle 3 -> harvestReady 4; 4 stays.
--   * GRASS: regrows, harvest-ready 3 and 4 (minHarvestingGrowthState 3,
--     maxHarvestingGrowthState 4), cut 5 (cutStates), rolled cut 6.
-- Every row runs through main.lua's real entry, the mower layers it installs, and the
-- stress modifier's hourly update.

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
Utils.prependedFunction = Utils.prependedFunction or function(oldFunc, newFunc)
    return function(...) newFunc(...); return oldFunc(...) end
end

-- ---- fruits -------------------------------------------------------------------------
local WHEAT, GRASS = 2, 24
local FRUITS = {
    [WHEAT] = { index = WHEAT, name = "WHEAT", regrows = false, minHarvestingGrowthState = 7, maxHarvestingGrowthState = 7, cutStates = { [9] = true }, rolledCutState = 0 },
    [GRASS] = { index = GRASS, name = "GRASS", regrows = true, minHarvestingGrowthState = 3, maxHarvestingGrowthState = 4, cutStates = { [5] = true }, rolledCutState = 6 },
}
g_fruitTypeManager = {
    getFruitTypeByIndex = function(_, i) return FRUITS[i] end,
    getFruitTypeByName = function(_, n) for _, f in pairs(FRUITS) do if f.name == n then return f end end return nil end,
    getFruitTypeAreaLiters = function(_, _i, area, _real) return area * 4.37 end,
}

-- ---- the ground: 1 m pixels ---------------------------------------------------------
local PIX = {}          -- "x:z" -> { fti, gs }
local function pkey(x, z) return math.floor(x) .. ":" .. math.floor(z) end
local function setRect(x0, z0, x1, z1, fti, gs)
    for x = x0, x1 - 1 do for z = z0, z1 - 1 do PIX[x .. ":" .. z] = { fti = fti, gs = gs } end end
end
local function stateAt(x, z) local p = PIX[pkey(x, z)]; return p and p.gs or nil end
FieldState = {}
FieldState.__index = FieldState
function FieldState.new() return setmetatable({ isValid = false, fruitTypeIndex = 0, growthState = 0 }, FieldState) end
function FieldState:update(x, z)
    local p = PIX[pkey(x, z)]
    if p == nil then self.isValid, self.fruitTypeIndex, self.growthState = false, 0, 0
    else self.isValid, self.fruitTypeIndex, self.growthState = true, p.fti, p.gs end
end
local NEXT = { [5] = 2, [2] = 3, [3] = 4, [4] = 4, [1] = 2 }
local function growthStep()
    for _, p in pairs(PIX) do if p.fti == GRASS then p.gs = NEXT[p.gs] or p.gs end end
end

-- Field 7: grass, x 0..100, z 0..40 (4000 m2), label at (10, 10).
-- Field 8: grass at negative coordinates, x -100..0, z -40..0, label at (-90, -30).
-- Field 9: wheat, x 200..260, z 0..40.
local function nodes(pts) local t = {}; for i, p in ipairs(pts) do t[i] = { x = p[1], z = p[2] } end; return t end
local FIELD7 = { farmland = { id = 7 }, posX = 10, posZ = 10, getCenterOfFieldWorldPosition = function() return 50, 20 end,
    polygonPoints = nodes({ { 0, 0 }, { 100, 0 }, { 100, 40 }, { 0, 40 } }) }
local FIELD8 = { farmland = { id = 8 }, posX = -90, posZ = -30, getCenterOfFieldWorldPosition = function() return -50, -20 end,
    polygonPoints = nodes({ { -100, -40 }, { 0, -40 }, { 0, 0 }, { -100, 0 } }) }
local FIELD9 = { farmland = { id = 9 }, posX = 210, posZ = 10, getCenterOfFieldWorldPosition = function() return 230, 20 end,
    polygonPoints = nodes({ { 200, 0 }, { 260, 0 }, { 260, 40 }, { 200, 40 } }) }
local function farmlandAt(x, z)
    if x >= 0 and x < 120 and z >= 0 and z < 40 then return 7 end   -- field 7 is 0..100; farmland 7 runs on to 120
    if x >= -100 and x < 0 and z >= -40 and z < 0 then return 8 end
    if x >= 200 and x < 300 and z >= 0 and z < 40 then return 9 end   -- field 9 (wheat) is 200..260; grass beside it
    return nil
end
g_farmlandManager = {
    getFarmlandAtWorldPosition = function(_, x, z) local id = farmlandAt(x, z); return id and { id = id } or nil end,
    getFarmlandOwner = function() return 1 end,
}
g_fieldManager = { fields = { FIELD7, FIELD8, FIELD9 } }
g_vehicleTypeManager = { types = {} }
local realWT = getWorldTranslation
getWorldTranslation = function(n)
    if type(n) == "table" and n.x ~= nil then return n.x, 0, n.z end
    return realWT(n)
end

-- ---- the engine's cut functions ------------------------------------------------------
local function inPara(px, pz, xs, zs, xw, zw, xh, zh)
    local ux, uz, vx, vz = xw - xs, zw - zs, xh - xs, zh - zs
    local det = ux * vz - uz * vx
    local qx, qz = px - xs, pz - zs
    local a = (qx * vz - qz * vx) / det
    local b = (ux * qz - uz * qx) / det
    return a >= 0 and a <= 1 and b >= 0 and b <= 1
end
local function cutPixels(fruit, xs, zs, xw, zw, xh, zh, toState)
    local n = 0
    local minX = math.floor(math.min(xs, xw, xh, xw + xh - xs)); local maxX = math.ceil(math.max(xs, xw, xh, xw + xh - xs))
    local minZ = math.floor(math.min(zs, zw, zh, zw + zh - zs)); local maxZ = math.ceil(math.max(zs, zw, zh, zw + zh - zs))
    for x = minX, maxX do for z = minZ, maxZ do
        local p = PIX[x .. ":" .. z]
        if p ~= nil and (fruit == nil or p.fti == fruit) and (p.gs == 3 or p.gs == 4) and inPara(x + 0.5, z + 0.5, xs, zs, xw, zw, xh, zh) then
            p.gs = toState; n = n + 1
        end
    end end
    return n
end
FSDensityMapUtil = {
    updateMowerArea = function(fruit, xs, zs, xw, zw, xh, zh, _limit)
        local n = cutPixels(fruit, xs, zs, xw, zw, xh, zh, 5)
        return n, n, 0, 0, 0, 0, 0, 0, 0, 4, nil
    end,
    updateMulcherArea = function(xs, zs, xw, zw, xh, zh)
        local n = cutPixels(nil, xs, zs, xw, zw, xh, zh, 5)
        return n, n
    end,
}
local MissionClass = {}
MissionClass.__index = MissionClass
MissionClass.getHarvestScaleMultiplier = function(_self, _fruit) return 1.0 end
Mower = {
    onStartWorkAreaProcessing = function() end,
    onEndWorkAreaProcessing = function() end,
}
function Mower.processMowerArea(self, workArea, _dt)
    local xs, _, zs = getWorldTranslation(workArea.start)
    local xw, _, zw = getWorldTranslation(workArea.width)
    local xh, _, zh = getWorldTranslation(workArea.height)
    local changed = FSDensityMapUtil.updateMowerArea(GRASS, xs, zs, xw, zw, xh, zh, false)
    if changed > 0 then
        local m = g_currentMission:getHarvestScaleMultiplier(GRASS)
        self.cutArea = self.cutArea + changed
        self.litres = self.litres + changed * m
    end
end
-- The engine's cutter (a direct-cut header): it cuts grass and adds area x multiplier.
Cutter = { processCutterArea = function(vehicle, workArea, _dt)
    local xs, _, zs = getWorldTranslation(workArea.start)
    local xw, _, zw = getWorldTranslation(workArea.width)
    local xh, _, zh = getWorldTranslation(workArea.height)
    local n = cutPixels(GRASS, xs, zs, xw, zw, xh, zh, 5)
    local p = vehicle.spec_cutter.workAreaParameters
    p.lastMultiplierArea = p.lastMultiplierArea + n
    return n, n
end }

-- A mower that drives in +x along a band z0..z1: the work area is `depth` m deep (in x)
-- and spans the band (in z). One tick per `stepX` m.
local mower = { spec_mower = {}, cutArea = 0, litres = 0 }
mower.eventListeners = { onStartWorkAreaProcessing = { Mower }, onEndWorkAreaProcessing = { Mower } }
local function drive(x0, x1, z0, z1, depth, stepX)
    depth, stepX = depth or 1.5, stepX or 0.5
    mower.cutArea, mower.litres = 0, 0
    local x = x0
    while x + depth <= x1 + 1e-9 do
        local wa = { start = { x = x, z = z0 }, width = { x = x, z = z1 }, height = { x = x + depth, z = z0 } }
        Mower.onStartWorkAreaProcessing(mower, 16)
        Mower.processMowerArea(mower, wa, 16)
        Mower.onEndWorkAreaProcessing(mower, 16, true)
        g_currentMission.time = g_currentMission.time + 16
        x = x + stepX
    end
    return mower.cutArea > 0 and mower.litres / mower.cutArea or nil, mower.cutArea
end
local function mulch(x0, x1, z0, z1)
    local x = x0
    while x + 1.5 <= x1 + 1e-9 do
        FSDensityMapUtil.updateMulcherArea(x, z0, x, z1, x + 1.5, z0)
        x = x + 0.5
    end
end
local function directCut(x0, x1, z0, z1)
    local v = { spec_cutter = { workAreaParameters = { lastMultiplierArea = 0 } } }
    local area = 0
    local x = x0
    while x + 1.5 <= x1 + 1e-9 do
        local wa = { start = { x = x, z = z0 }, width = { x = x, z = z1 }, height = { x = x + 1.5, z = z0 } }
        local n = Cutter.processCutterArea(v, wa, 16)
        area = area + (n or 0)
        x = x + 0.5
    end
    return area > 0 and v.spec_cutter.workAreaParameters.lastMultiplierArea / area or nil
end

-- ---- main.lua's entry ---------------------------------------------------------------
local mission = setmetatable(g_currentMission, MissionClass)
mission.environment.currentHour = 8
mission.settingsHub = { registerModule = function() return true end }
mission.missionDynamicInfo = mission.missionDynamicInfo or { isMultiplayer = false }
g_settingsHub = nil
local mgr, sm
local CAP = 0.30
local function keepOf(s) return 1 - s * CAP end
-- The water of one hour (part B's amounts, mm, totals of the span): potential transpiration
-- TP per hour; at moisture below 0.35 the crop gets DRYF less of it than it needs (a dry
-- hour), above it all of it. Grass has Ky 0.45 (drought window: growth states 1 to 3), so a
-- part in the window after any number of dry hours has the loss 0.45 x DRYF = 0.03 and the
-- stress 0.03 / 0.30 = 0.1 (the loss is sumD / max(sumTp, 100) mm: 100 or more dry hours).
local TP, DRYF = 1.0, 1 / 15
local S1 = 0.45 * DRYF / CAP
local function hour(moisture, hours)
    quiet(function()
        for fid, d in pairs(mgr.soilSystem.fieldData) do
            mgr.soilSystem:setMoisture(fid, moisture)
            d.lastTp = TP * (hours or 1)
            d.lastTa = TP * (hours or 1) * (moisture < 0.35 and (1 - DRYF) or 1)
        end
        sm:hourlyUpdate(hours or 1)
    end)
    mission.environment.currentHour = mission.environment.currentHour + (hours or 1)
end
-- A field with the stress s as drought sums (a published value of s).
local function setStress(fid, s)
    sm.sumTp[fid], sm.sumD[fid], sm.forced[fid] = 100, s * CAP * 100, nil
    sm.fieldStress[fid] = s
end
local function stressOfPart(c) return ForageLedger.cohortStress(sm, c) end
local function freshField(s0)
    PIX = {}
    setRect(0, 0, 100, 40, GRASS, 4)
    setRect(-100, -40, 0, 0, GRASS, 4)
    setRect(200, 0, 260, 40, WHEAT, 7)
    for _, fid in ipairs({ 7, 8, 9 }) do
        ForageLedger.clear(sm, fid); setStress(fid, s0); sm.lastFruitTypeIndex[fid] = nil
        sm.lastGrowthState[fid] = nil
    end
end

group("E0 entry", function()
    g_server, g_client = { broadcastEvent = function() end }, nil
    quiet(function() Mission00.load(mission) end)
    quiet(function() Mission00.loadMission00Finished(mission) end)
    quiet(function() Mission00.onStartMission(mission) end)
    mgr = mission.cropStressManager
    sm = mgr.stressModifier
    quiet(function() mgr.soilSystem:enumerateFields() end)
    quiet(function() mgr:buildFieldMap() end)
    mgr.settings.experimentalSystems = true
    sm.sumsReady = true
    freshField(0.6)
    T.ok("E0 [reached] the manager, the fields and the ledger module are there",
        mgr ~= nil and mgr.fieldById[7] == FIELD7 and mgr.soilSystem.fieldData[7] ~= nil and ForageLedger ~= nil)
    T.ok("E0 the mulcher layer is installed", FSDensityMapUtil.updateMulcherArea ~= nil and CropStressModifier._mowerWrappers[FSDensityMapUtil.updateMulcherArea] == true)
end)

group("PM2 order (ii): the label stays standing; the mowed half is charged its own regrowth", function()
    freshField(0.6)
    local k = drive(50, 100, 0, 40)
    T.near("PM2 the first cut of the half: the field's stress 0.6", k, keepOf(0.6), 1e-6)
    growthStep(); hour(0.20, 100)   -- the half at 2, dry
    growthStep(); hour(0.20, 100)   -- at 3, dry
    growthStep(); hour(0.50, 1)     -- at 4, wet
    local s1 = S1
    k = drive(50, 100, 0, 40)
    T.near("PM2 the second cut of the half is charged its own regrowth (" .. string.format("%.3f", s1) .. "), not the old 0.6", k, keepOf(s1), 1e-3)
    k = drive(0, 50, 0, 40)
    -- The pass ends on the 4 m cell that straddles the seam: up to 2 m there is charged the
    -- neighbour part (a simplification of the spec), so the tolerance is 1 %.
    T.near("PM2 the standing half is still charged 0.6 (within 1 %: the seam cell)", k, keepOf(0.6), 0.01 * keepOf(0.6))
end)

group("PM1 PM21 order (i): the label is mowed first; the rest keeps the standing stress", function()
    freshField(0.6)
    drive(0, 20, 0, 40)               -- the label (10, 10) is in this strip
    local L = ForageLedger.get(sm, 7)
    local s0 = L ~= nil and L.cohorts[L.s0] or nil
    T.ok("PM21 the standing part's sample moved off the mowed label at the mark",
        s0 ~= nil and s0.sx ~= nil and not (s0.sx == 2 and s0.sz == 2) and stateAt(s0.sx * 4 + 2, s0.sz * 4 + 2) == 4)
    growthStep(); hour(0.50, 1)
    local k = drive(20, 100, 0, 40)
    T.near("PM1 the rest, mowed after the step, is charged 0.6 (not 0)", k, keepOf(0.6), 1e-6)
end)

group("PM3 a whole field mowed in one step: 0 shown, the next cycle its own", function()
    freshField(0.6)
    drive(0, 100, 0, 40)
    hour(0.50, 1)
    T.near("PM3 the field shows 0 at the next hour (the shown value is the mowed part's)", sm:getStress(7), 0, 1e-9)
    freshField(0.6)
    drive(0, 100, 8, 40); drive(0, 96, 0, 8)   -- a 4 m x 8 m corner stays standing (0.8 %)
    hour(0.50, 1)
    -- No ready part holds 2 %, so the shown value is the area mean of all parts: 0.6 x 0.8 %.
    T.near("PM3 with a 0.8 % uncut corner at harvestReady, the shown value is the area mean (0.0048), not the corner's 0.6", sm:getStress(7), 0.6 * 32 / 4000, 1e-9)
    T.eq("PM3 and the HUD text reads 0%", sm:getYieldImpactString(7), "0%")
    growthStep(); hour(0.50, 1); growthStep(); hour(0.50, 1); growthStep(); hour(0.50, 1)
    local k = drive(0, 96, 0, 40)
    T.near("PM3 the next cut after a wet regrowth: no loss (the old 0.6 does not carry)", k, 1.0, 1e-9)
end)

group("PM16 PM22 the charge inside cut cells and on regrown strips", function()
    freshField(0.6)
    local k = drive(0, 100, 0, 9)
    T.near("PM16 a continuous 9 m pass over standing grass: litre-weighted keep 0.82", k, keepOf(0.6), 0.01 * keepOf(0.6))
    freshField(0.6)
    k = drive(0, 100, 0, 3.1)
    T.near("PM16 the same with a 3.1 m mower", k, keepOf(0.6), 0.01 * keepOf(0.6))
    -- Step p: mow strip A (z 0..4); step p+1 (A at 2): a pass whose centre is on A cells
    -- cuts the standing grass beside it.
    freshField(0.6)
    drive(0, 100, 0, 4)
    growthStep(); hour(0.50, 1)
    k = drive(0, 100, 2, 10)          -- centre z = 6? the footprint spans z 2..10, centre 6 (standing)
    T.near("PM22 a pass centred on standing grass next to a regrown strip: 0.6", k, keepOf(0.6), 1e-6)
    freshField(0.6)
    drive(0, 100, 0, 8)               -- strip A: z 0..8 (cells z 0, 1)
    growthStep(); hour(0.50, 1)
    k = drive(0, 100, 0, 12)          -- centre z = 6: an A cell (regrown, 2); the pixels cut are z 8..12
    T.near("PM22 a pass centred on a regrown strip cuts standing grass: charged 0.6, not the strip's 0", k, keepOf(0.6), 1e-6)
end)

group("PM17 PM18 PM19 small cuts, mulch and the first hour after a step", function()
    freshField(0.6)
    drive(8, 12, 8, 12)               -- 16 m2 round the label: 0.4 %
    growthStep(); hour(0.50, 1)
    local k = drive(12, 100, 0, 40)
    T.near("PM17 mow 0.4 % with the label, sleep one step, mow the rest: charged 0.6", k, keepOf(0.6), 1e-6)
    -- The other way round: mow 98.4 %, leave a standing corner (1.6 %), sleep: the corner
    -- does not fold into the mowed part while the two read different states.
    freshField(0.6)
    drive(0, 100, 8, 40); drive(0, 92, 0, 8)
    growthStep(); hour(0.50, 1)
    k = drive(92, 100, 0, 8)
    T.near("PM17 a 1.6 % standing corner, mowed after the step: charged 0.6, not the mowed part's 0", k, keepOf(0.6), 1e-6)
    freshField(0.6)
    quiet(function() mulch(0, 20, 0, 40) end)
    growthStep(); hour(0.50, 1)
    local L = ForageLedger.get(sm, 7)
    T.ok("PM18 the mulcher split the field", L ~= nil)
    T.near("PM18 the standing part keeps 0.6", L and stressOfPart(L.cohorts[L.s0]), 0.6, 1e-9)
    k = drive(20, 100, 0, 40)
    T.near("PM18 mulch round the label, sleep: the rest is charged 0.6", k, keepOf(0.6), 1e-6)
    freshField(0.6)
    drive(50, 60, 0, 40)              -- step p: C1
    growthStep()                      -- the step ends; no hour has run yet
    drive(60, 70, 0, 40)              -- the first cut after the step
    L = ForageLedger.get(sm, 7)
    local n = 0
    for _ in pairs(L and L.cohorts or {}) do n = n + 1 end
    T.eq("PM19 a cut before the first hour after a step opens a new part (S0, C1, C2)", n, 3)
end)

group("PM4 PM7 three parts, merge, and the narrowed reset per part", function()
    freshField(0.6)
    drive(0, 30, 0, 40)                -- C1 in step p
    growthStep(); hour(0.50, 1)        -- C1 at 2 (its reset), wet
    drive(30, 60, 0, 40)               -- C2 in step p+1, charged S0
    local L = ForageLedger.get(sm, 7)
    local n = 0
    for _ in pairs(L.cohorts) do n = n + 1 end
    T.eq("PM4 three parts after cuts in two steps", n, 3)
    growthStep(); hour(0.50, 1)        -- C1 at 3, C2 at 2 (reset)
    growthStep(); hour(0.50, 1)        -- C1 at 4, C2 at 3
    growthStep(); hour(0.50, 1)        -- C1 4, C2 4, both 0: merge
    n = 0
    for _ in pairs(L.cohorts) do n = n + 1 end
    T.eq("PM4 two parts in one state with the same stress merge (S0 and one regrown part)", n, 2)
    -- The late-autumn knock-back (4 -> 3) on standing grass is not a reset.
    for _, p in pairs(PIX) do if p.fti == GRASS and p.gs == 4 then p.gs = 3 end end
    hour(0.50, 1)
    -- State 3 is in the drought window, so the wet hour adds its 1 mm of Tp and no shortfall:
    -- the sums are the 100 mm and the 18 mm of 0.6 plus that 1 mm, so 0.6 x 100 / 101 (the
    -- old rate model added nothing on a wet hour). A reset would read 0.
    T.near("PM7 a knock-back from harvestReady 4 to 3 resets nothing (the standing part keeps its sums: 0.6 x 100 / 101)", L.cohorts[L.s0] and stressOfPart(L.cohorts[L.s0]), 0.6 * 100 / 101, 1e-9)
    T.near("PM7 and its shortfall sum is unchanged (18 mm)", L.cohorts[L.s0] and L.cohorts[L.s0].d, 18, 1e-9)
end)

group("PM10 the shown value and the keep factor", function()
    freshField(0.6)
    drive(0, 50, 0, 40)                -- half cut, half standing at 0.6
    hour(0.50, 1)
    T.near("PM10 the shown value is the ready part's (0.6), not the area mean (0.3)", sm:getStress(7), 0.6, 1e-9)
    T.near("PM10 getYieldKeepFactor = 1 - shown x cap", mgr:getYieldKeepFactor(7), keepOf(0.6), 1e-9)
end)

group("PM5 PM12 PM13 PM14 marking rules and other writers", function()
    freshField(0.6)
    drive(0, 20, 0, 40)
    local L = ForageLedger.get(sm, 7)
    local before = 0
    for _ in pairs(L.cells) do before = before + 1 end
    drive(0, 20, 0, 40)                -- the same ground again: nothing cut
    local after = 0
    for _ in pairs(L.cells) do after = after + 1 end
    T.eq("PM5 a footprint over cut ground marks nothing", after, before)
    T.eq("PM5 20 m x 40 m marks the 5 x 10 cells whose centres it covered", before, 50)
    freshField(0.6)
    local server = g_server
    g_server = nil
    drive(0, 20, 0, 40)
    g_server = server
    T.ok("PM13 a client (g_server nil) marks nothing", ForageLedger.get(sm, 7) == nil)
    mgr.settings.experimentalSystems = false
    drive(0, 20, 0, 40)
    mgr.settings.experimentalSystems = true
    T.ok("PM13 the locked release gate marks nothing", ForageLedger.get(sm, 7) == nil)
    freshField(0.6)
    setStress(9, 0.5)
    directCut(200, 220, 0, 40)
    T.ok("PM12 wheat (no regrowth, no forage) gets no ledger", ForageLedger.get(sm, 9) == nil)
    drive(0, 20, 0, 40)
    quiet(function() mgr:consoleForceStress("7") end)
    T.ok("PM14 csForceStress drops the ledger", ForageLedger.get(sm, 7) == nil)
    drive(20, 40, 0, 40)
    sm:resetStress(7)
    T.ok("PM14 resetStress drops the ledger", ForageLedger.get(sm, 7) == nil)
end)

group("PM6 the cutter (a direct-cut header) marks and charges like a mower", function()
    freshField(0.6)
    drive(50, 100, 0, 40)              -- the mower cuts half
    growthStep(); hour(0.20, 100); growthStep(); hour(0.20, 100); growthStep(); hour(0.50, 1)
    local s1 = S1
    local k = directCut(50, 100, 0, 40)
    T.near("PM6 a direct-cut header on the regrown half: its own stress", k, keepOf(s1), 1e-3)
    k = directCut(0, 50, 0, 40)
    T.near("PM6 and on the standing half: 0.6 (within 1 %: the seam cell)", k, keepOf(0.6), 0.01 * keepOf(0.6))
end)

group("PM23 a regrown part cut again in part", function()
    freshField(0.6)
    drive(50, 100, 0, 40)                                    -- C1
    growthStep(); hour(0.20, 100); growthStep(); hour(0.20, 100); growthStep(); hour(0.50, 1)
    local s1 = S1
    drive(50, 75, 0, 40)                                     -- half of C1 again: a new part
    hour(0.50, 1)                                            -- an hour sees it cut
    growthStep(); hour(0.50, 1)                              -- that half regrows (5 -> 2)
    local k = drive(75, 100, 0, 40)
    T.near("PM23 the rest of the regrown part keeps its own stress after the re-cut half regrows", k, keepOf(s1), 0.01 * keepOf(s1))
    -- A pass whose first frame cuts a cell's centre pixel while the centre is outside the
    -- footprint leaves that cell unmarked: its uncut pixels stay its own part's.
    freshField(0.6)
    drive(50, 100, 0, 40)
    growthStep(); hour(0.20, 100); growthStep(); hour(0.20, 100); growthStep(); hour(0.50, 1)
    k = drive(54.5, 100, 0, 40)
    T.near("PM23 a pass that starts inside a regrown part's cell: that part's stress", k, keepOf(s1), 0.01 * keepOf(s1))
    -- The charge of one cut call, read directly: an unmarked cell of the regrown part whose
    -- centre is cut already (its prior was cleared when the part was ready again).
    local L = ForageLedger.get(sm, 7)
    local c1
    for id in pairs(L.cohorts) do if id ~= L.s0 and (c1 == nil or id < c1) then c1 = id end end
    L.cells["20:5"] = { cx = 20, cz = 5, c = c1, p = nil }
    PIX["82:22"] = { fti = GRASS, gs = 5 }
    local pre = ForageLedger.beforeCut(GRASS, 81, 20, 81, 24, 82.5, 20)
    T.eq("PM23 a cut centred on a cell whose centre is cut and whose prior is cleared is charged that cell's own part", pre and pre.charge and pre.charge.cohort, c1)
end)

group("PM8 PM9 save and load on both surfaces, negative cells", function()
    freshField(0.6)
    drive(-100, -60, -40, 0)           -- field 8, negative cells
    growthStep(); hour(0.20, 50)
    local L = ForageLedger.get(sm, 8)
    local packed = ForageLedger.pack(sm, 8)
    T.ok("PM8 the pack carries signed cell indices", packed ~= nil and packed:find("R%-") ~= nil)
    local cohorts, cells = {}, 0
    for id, c in pairs(L.cohorts) do cohorts[id] = stressOfPart(c) end
    for _ in pairs(L.cells) do cells = cells + 1 end
    -- StateLedger surface: build, drop the live state, apply, restore.
    local tbl
    quiet(function() tbl = mgr.saveLoad:buildStateTable() end)
    ForageLedger.clear(sm, 8); setStress(8, 0)
    quiet(function() mgr.saveLoad._staged = nil; mgr.saveLoad:applyStateTable(tbl); mgr.saveLoad:restoreMissionWater({}) end)
    local R = ForageLedger.get(sm, 8)
    local rcells = 0
    for _ in pairs(R and R.cells or {}) do rcells = rcells + 1 end
    local same = R ~= nil
    for id, s in pairs(cohorts) do same = same and R.cohorts[id] ~= nil and math.abs(stressOfPart(R.cohorts[id]) - s) < 1e-5 end
    T.ok("PM8 StateLedger: the parts and their stress come back", same)
    T.eq("PM8 StateLedger: every marked cell comes back, negative ones too", rcells, cells)
    -- XML surface.
    local xml = {}
    quiet(function() mgr.saveLoad:saveToXMLFile(xml) end)
    ForageLedger.clear(sm, 8); setStress(8, 0)
    quiet(function() mgr.saveLoad._staged = nil; mgr.saveLoad:loadFromXMLFile(xml); mgr.saveLoad:restoreMissionWater({}) end)
    R = ForageLedger.get(sm, 8)
    rcells = 0
    for _ in pairs(R and R.cells or {}) do rcells = rcells + 1 end
    T.eq("PM8 XML: every marked cell comes back", rcells, cells)
    -- The two surfaces disagree: the field rows and the ledger come from one source.
    local other = { fields = { [8] = { moisture = 0.5, stress = 0.1, soilType = "loamy" } } }
    quiet(function() mgr.saveLoad._staged = nil; mgr.saveLoad:applyStateTable(other); mgr.saveLoad:restoreMissionWater({}) end)
    T.ok("PM9 a row with no ledger loads as one part (no ledger left over)", ForageLedger.get(sm, 8) == nil)
    T.near("PM9 and its stress is the row's", sm:getStress(8), 0.1, 1e-9)
    ForageLedger.unpack(sm, 8, "2;F24;N2;S9;K1,100,50,0,4,-,-,0", FIELD8)
    T.ok("PM8 a ledger whose standing part is unknown is not installed", ForageLedger.get(sm, 8) == nil)
end)

group("PM20 samples on bare points, area outside the polygon", function()
    freshField(0.6)
    drive(0, 20, 0, 40)
    local L = ForageLedger.get(sm, 7)
    -- The S0 sample cell turns bare: the hour tries the next candidate, no reset.
    local s0 = L.cohorts[L.s0]
    PIX[(s0.sx * 4 + 2) .. ":" .. (s0.sz * 4 + 2)] = { fti = 0, gs = 0 }
    hour(0.50, 1)
    T.near("PM20 a bare S0 sample is skipped, not a reset", stressOfPart(L.cohorts[L.s0]), 0.6, 1e-9)
    T.ok("PM20 the sample moved to a grass cell", stateAt(L.cohorts[L.s0].sx * 4 + 2, L.cohorts[L.s0].sz * 4 + 2) == 4)
    T.ok("PM20 the shown value is never NaN", sm:getStress(7) == sm:getStress(7))
end)

group("PM24 two fields on one farmland", function()
    freshField(0.6)
    setRect(260, 0, 300, 40, GRASS, 4)        -- grass on farmland 9, outside the wheat field 9
    setStress(9, 0.5)
    drive(260, 300, 0, 40)
    T.ok("PM24 grass mowed beside a wheat field on one farmland starts no ledger", ForageLedger.get(sm, 9) == nil)
    hour(0.50, 1)
    -- Wheat at state 7 is inside its drought window on part D, so each wet hour adds its 1 mm of
    -- Tp to the field's own sums (the rate model added nothing): 0.5 x 100 / 101 after one hour.
    T.near("PM24 and the wheat field keeps its stress (its own sums, 0.5 x 100 / 101)", sm:getStress(9), 0.5 * 100 / 101, 1e-9)
    setRect(240, 0, 260, 40, GRASS, 4)        -- a grass patch inside the wheat field's outline
    drive(240, 260, 0, 40)
    T.ok("PM24 a grass patch inside a wheat field (its label reads wheat) starts no ledger", ForageLedger.get(sm, 9) == nil)
    hour(0.50, 1)
    T.near("PM24 and the wheat field still keeps its stress (0.5 x 100 / 102 after the second hour)", sm:getStress(9), 0.5 * 100 / 102, 1e-9)
    freshField(0.6)
    setRect(100, 0, 120, 40, GRASS, 4)        -- grass on farmland 7 outside the polygon of field 7
    drive(100, 120, 0, 40)
    T.ok("PM24 grass mowed outside the kept grass field's polygon starts no ledger", ForageLedger.get(sm, 7) == nil)
    drive(0, 20, 0, 40)
    local L = ForageLedger.get(sm, 7)
    local n0 = 0
    for _ in pairs(L.cells) do n0 = n0 + 1 end
    setRect(100, 0, 120, 40, GRASS, 4)
    drive(100, 120, 0, 40)
    local n1 = 0
    for _ in pairs(L.cells) do n1 = n1 + 1 end
    T.eq("PM24 on a split field, cells outside its polygon are not marked", n1, n0)
end)

group("PM25 the label point itself", function()
    -- A 3.6 m band that cuts the label pixel (10, 10; its centre z 10.5) but covers no cell
    -- centre (cell centres sit at z 10 and 14, outside 10.2..13.8): the label's cell is
    -- marked all the same.
    freshField(0.6)
    drive(0, 100, 10.2, 13.8)
    local L = ForageLedger.get(sm, 7)
    T.ok("PM25 cutting the label pixel without a cell centre still splits the field and marks the label cell",
        L ~= nil and L.cells["2:2"] ~= nil)
    -- A bare spot at the label of a field in parts does not stop the part's charge.
    freshField(0.6)
    drive(50, 100, 0, 40)
    PIX["10:10"] = { fti = 0, gs = 0 }
    mission.environment.currentHour = mission.environment.currentHour + 1   -- a new hour: the label is read again
    local k = drive(0, 40, 20, 40)
    T.near("PM25 a bare label on a field in parts: the standing part is still charged 0.6", k, keepOf(0.6), 1e-6)
end)

group("PM26 the label cell: cut at the label, still standing at the cell centre", function()
    -- The label at (8.2, 9): 1.8 m short of its cell's centre (10, 10) for a mower that drives
    -- in +x. In game this was farmland 46 (label x -87.8, cell centre x -86).
    local x0, z0 = FIELD7.posX, FIELD7.posZ
    FIELD7.posX, FIELD7.posZ = 8.2, 9.0
    local ok, err = pcall(function()
        freshField(0.6)
        local k = drive(0, 20, 6, 14)
        T.near("PM26 a pass over the label: every cut takes the standing stress 0.6", k, keepOf(0.6), 1e-6)
        freshField(0.6)
        k = drive(8, 20, 6, 14)
        T.near("PM26 the same when the label is the first mark of the pass", k, keepOf(0.6), 1e-6)
        freshField(0.6)
        k = directCut(0, 20, 6, 14)
        T.near("PM26 the same with a direct-cut header", k, keepOf(0.6), 1e-6)
        -- A narrow pass cuts the label and no cell centre; the part it joins regrows; the
        -- grass at that cell's centre is still the standing grass.
        freshField(0.6)
        drive(50, 60, 0, 40)
        drive(6, 12, 8.6, 9.6)
        growthStep(); hour(0.50, 1)
        k = drive(8, 12, 9.6, 12)
        T.near("PM26 a period later, the standing grass at the label cell's centre takes 0.6", k, keepOf(0.6), 1e-6)
        -- The second cut of a regrown part reaches the label before the centre.
        freshField(0.6)
        drive(0, 40, 0, 40)
        growthStep(); hour(0.20, 100); growthStep(); hour(0.20, 100); growthStep(); hour(0.50, 1)
        local s1 = S1
        k = drive(0, 20, 6, 14)
        T.near("PM26 the second cut of a regrown part, over the label: its own stress", k, keepOf(s1), 1e-3)
        -- Regrown and ready again before the first hour after the step: still its own part
        -- (stress 0 here), not the part it came from.
        freshField(0.6)
        drive(0, 40, 0, 40)
        growthStep(); hour(0.50, 1); growthStep()
        k = drive(8, 12, 6, 14)
        T.near("PM26 a regrown label cell cut before the next hour is not charged the old 0.6", k, 1.0, 1e-9)
    end)
    FIELD7.posX, FIELD7.posZ = x0, z0
    if not ok then error(err, 0) end
end)

group("LG the land gate on the parts (R-87, #263, decision 5 of #278)", function()
    freshField(0.6)
    drive(0, 50, 0, 40)
    T.ok("LG a field with parts has a ledger", ForageLedger.get(sm, 7) ~= nil)
    local fm = g_farmlandManager
    fm.farmlandMapping = { [7] = 1, [8] = 1, [9] = 1 }
    hour(0.20, 1)
    T.ok("LG1 owned land keeps its parts through the dry hour", ForageLedger.get(sm, 7) ~= nil)
    fm.farmlandMapping = { [7] = 0, [8] = 1, [9] = 1 }
    hour(0.20, 1)
    T.ok("LG2 NAMED: land with no owning farm drops its parts", ForageLedger.get(sm, 7) == nil)
    T.near("LG2 and holds no drought stress", sm:getStress(7), 0, 1e-12)
    fm.farmlandMapping = { [7] = 1, [8] = 1, [9] = 1 }
    freshField(0.6)
    drive(0, 50, 0, 40)
    fm.farmlandMapping = {}
    hour(0.20, 1)
    T.ok("LG3 farmland absent from the mapping (NPC land): parts dropped", ForageLedger.get(sm, 7) == nil)
    fm.farmlandMapping = nil
end)

group("PM27 a part cut by a machine the ledger does not see regrows and starts its sums again", function()
    freshField(0.6)
    drive(0, 20, 0, 40)
    local L = ForageLedger.get(sm, 7)
    local c0 = L.cohorts[L.s0]
    setRect(c0.sx * 4, c0.sz * 4, c0.sx * 4 + 4, c0.sz * 4 + 4, GRASS, 5)   -- the standing part's sample cell is cut, unmarked
    hour(0.50, 1)
    T.near("PM27 cut but not regrown: the standing part keeps 0.6", stressOfPart(L.cohorts[L.s0]), 0.6, 1e-9)
    growthStep(); hour(0.50, 1)
    -- Its sums start again at the regrowth (5 to 2): it now equals the other cut part (no sums,
    -- the same state), the two merge, one part is left, and the field is one part with no
    -- shortfall. Without the reset it would still hold 0.6 and differ from the cut part.
    T.ok("PM27 the parts merged to one field", ForageLedger.get(sm, 7) == nil)
    T.near("PM27 the field's shortfall sum starts again (0 mm)", sm.sumD[7] or 0, 0, 1e-9)
    T.near("PM27 and the field shows 0", sm:getStress(7), 0, 1e-9)
end)

group("PM28 parts that merge keep the older part's sums, also when the standing part is the newer one", function()
    freshField(0.6)
    drive(0, 30, 0, 40)                -- C1 in step p
    growthStep(); hour(0.50, 1)        -- C1 at 2
    drive(30, 60, 0, 40)               -- C2 in step p+1
    growthStep(); hour(0.50, 1)
    growthStep(); hour(0.50, 1)
    growthStep(); hour(0.50, 1)        -- C1 and C2 merged: S0 and one regrown part, both at 4
    local L = ForageLedger.get(sm, 7)
    T.eq("PM28 two parts", #L.order, 2)
    -- Put S0 second in the order and give both parts one stress (0.2) with different water
    -- totals: the older part tp 100, the standing part tp 200.
    local older = L.order[1] == L.s0 and L.order[2] or L.order[1]
    L.order = { older, L.s0 }
    local cs, co = L.cohorts[L.s0], L.cohorts[older]
    co.tp, co.d, co.forced = 100, 6, nil
    cs.tp, cs.d, cs.forced = 200, 12, nil
    hour(0.50, 1)                      -- one wet hour (state 4 is outside the window: no addition)
    L = ForageLedger.get(sm, 7)
    local tp
    if L == nil then
        tp = sm.sumTp[7]
    else
        T.eq("PM28 one part is left", #L.order, 1)
        tp = L.cohorts[L.order[1]].tp
    end
    T.near("PM28 the merged part has the older part's total (100), not the standing part's (200)", tp, 100, 1.5)
end)

group("LG4 the parts' sums are kept when the land has no owner and comes back (part D)", function()
    -- Part D keeps the sums of land with no owning farm running (a field sold in a drought and
    -- bought back carries its loss). A field mowed in parts that loses its owner drops its
    -- parts to one part with the area-weighted sums: half standing (tp 100, d 18) and half
    -- cut (none) give the means: the pass cuts 12 cells of 4 m (48 m wide) so the standing share is 0.52,
    -- tp 52, d 9.36, the loss 9.36 / max(52, 100) = 0.0936 (stress 0.312) on return.
    freshField(0.6)
    drive(0, 50, 0, 40)
    local fm = g_farmlandManager
    fm.farmlandMapping = { [7] = 0, [8] = 1, [9] = 1 }
    hour(0.50, 1)
    T.ok("LG4 no owner: the parts are dropped", ForageLedger.get(sm, 7) == nil)
    T.near("LG4 the sums are the area-weighted mean (tp 52)", sm.sumTp[7], 52, 1e-6)
    T.near("LG4 and d 9.36", sm.sumD[7], 9.36, 1e-6)
    fm.farmlandMapping = { [7] = 1, [8] = 1, [9] = 1 }
    hour(0.50, 1)
    T.near("LG4 owned again: the field shows the mean's stress 0.312", sm:getStress(7), 0.312, 1e-6)
    fm.farmlandMapping = nil
end)

group("LG5 a cut on land sold since the last hour takes no part's loss (the check at the cut, #279)", function()
    freshField(0.6)
    drive(0, 50, 0, 40)
    local fm = g_farmlandManager
    fm.farmlandMapping = { [7] = 0, [8] = 1, [9] = 1 }
    local k = drive(50, 100, 0, 40)      -- no hour has run: the parts are still there
    T.ok("LG5 the parts are still there before the hour", ForageLedger.get(sm, 7) ~= nil)
    T.near("LG5 the cut of the standing part on unowned land takes no loss", k, 1.0, 1e-9)
    fm.farmlandMapping = nil
end)

group("HF heat and frost stay the field's on a cut of one part; a forced part saves", function()
    freshField(0.6)
    sm.heatStress[7] = 0.5
    local k = drive(50, 100, 0, 40)
    local want = math.max(1 - CAP, (1 - 0.6 * CAP) * (1 - 0.5 * CropStressModifier.HEAT_MAX_YIELD_LOSS))
    T.near("HF the cut of the standing part: its drought 0.6 and the field's heat 0.5", k, want, 1e-6)
    sm.heatStress[7] = nil
    freshField(0.6)
    sm.forced[7] = true
    drive(0, 20, 0, 40)
    local L = ForageLedger.get(sm, 7)
    T.ok("HF the standing part keeps the field's forced flag", L ~= nil and L.cohorts[L.s0].forced == true and not L.cohorts[L.order[2]].forced)
    local packed = ForageLedger.pack(sm, 7)
    ForageLedger.clear(sm, 7)
    T.ok("HF the pack installs again", ForageLedger.unpack(sm, 7, packed, FIELD7))
    local R = ForageLedger.get(sm, 7)
    T.ok("HF and the forced flag comes back on the standing part only", R ~= nil and R.cohorts[R.s0].forced == true and not R.cohorts[R.order[2]].forced)
    T.near("HF the forced part is at the cap", stressOfPart(R.cohorts[R.s0]), 1.0, 1e-9)
    sm.forced[7] = nil
end)

group("RS a re-sown field drops the ledger", function()
    freshField(0.6)
    drive(0, 50, 0, 40)
    setRect(0, 0, 100, 40, WHEAT, 1)
    hour(0.50, 1)
    T.ok("RS every part reads another crop: the ledger is gone", ForageLedger.get(sm, 7) == nil)
end)

g_server, g_client, g_fruitTypeManager, FieldState, Mower, FSDensityMapUtil = nil, nil, nil, nil, nil, nil
