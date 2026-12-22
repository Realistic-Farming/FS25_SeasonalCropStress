--!load: src/WaterBalance.lua, src/WeatherIntegration.lua, src/SoilFineSnapshot.lua, src/CropStressModifier.lua, src/ForageLedger.lua, src/HUDOverlay.lua, src/CropConsultant.lua, src/NPCIntegration.lua, src/FinanceIntegration.lua, src/CoursePlayIntegration.lua, src/integrations/OptionScalingResolver.lua, src/ReleaseGate.lua, src/maps/CropStressValueMap.lua, src/SoilMoistureSystem.lua, src/SoilMoistureGround.lua, src/IrrigationManager.lua, src/RunoffSystem.lua, src/settings/CropStressSettings.lua, src/settings/CropStressSettingsPanel.lua, src/settings/SettingsHubBridge.lua, src/integrations/CropStressStateLedgerBridge.lua, src/integrations/CropStressNetworkSyncBridge.lua, src/integrations/CropStressMasterHUDBridge.lua, src/events/CropStressMoistureInitEvent.lua, src/events/CropStressHeatRequestEvent.lua, src/events/CropStressHeatResultEvent.lua, src/SaveLoadHandler.lua, src/gui/CsDialogLoader.lua, src/events/CropStressSettingsSyncEvent.lua, src/CropStressManager.lua, src/ui/CsRfPdaGuest.lua, gui/CropConsultantDialog.lua, gui/IrrigationScheduleDialog.lua, tools/test/lua/maint165_main_world.lua, main.lua
-- #262: a mower cut of a forage crop takes the drought loss that the HUD and PDA show.
--
-- THE ENGINE, as this double copies it (Community LUADOC):
--   * Mower:processMowerArea(workArea, dt) (Mower.md:1214-1292): for each fruit converter,
--     changedArea = FSDensityMapUtil.updateMowerArea(fruit, xs, zs, xw, zw, xh, zh, limit);
--     if changedArea > 0: multiplier = g_currentMission:getHarvestScaleMultiplier(fruit, ...);
--     litres = areaLiters x multiplier x conversionFactor, added to the drop area.
--     Both functions are looked up when the cut runs (a table field and a colon call).
--   * Each work area keeps the processing function it saw when the vehicle loaded
--     (WorkArea.md:665) and calls only that (WorkArea.md:873). So a mower loaded from the
--     savegame, before the mod installs, never sees a wrapper of processMowerArea.
--   * The work-area events: raiseEvent calls spec[eventName] on the specialization CLASS
--     table at call time (SpecializationUtil.md:310-313, registered with the class at :423),
--     so a wrapper on Mower.onStartWorkAreaProcessing reaches every mower.
--   * getHarvestScaleMultiplier is a class method of the mission (no instance field before
--     the mod; the in-game probe of 2026-12-06 found the same).
-- Every row goes through main.lua's real entry: Mission00.load, loadMission00Finished and
-- onStartMission, then the work tick of a mower double, as WorkArea:onUpdateTick runs it.

local function group(name, fn)
    local ok, err = pcall(fn)
    if not ok then T.ok(name .. " [group crashed]", false, tostring(err)) end
end
local LOG = {}
local function quiet(fn)
    local realPrint = print
    print = function(...) local t = {}; for i = 1, select("#", ...) do t[#t + 1] = tostring(select(i, ...)) end; LOG[#LOG + 1] = table.concat(t, " ") end
    local ok, err = pcall(fn)
    print = realPrint
    if not ok then error(err, 0) end
end
local function logCount(pattern)
    local n = 0
    for _, l in ipairs(LOG) do if string.find(l, pattern, 1, true) then n = n + 1 end end
    return n
end

Logging = Logging or { info = function() end, warning = function() end, error = function() end, devInfo = function() end }
Permission = Permission or { MASTER_USER = 1 }
Utils.overwrittenFunction = Utils.overwrittenFunction or function(oldFunc, newFunc)
    return function(self, ...) return newFunc(self, oldFunc, ...) end
end
-- The engine's Utils.prependedFunction (Utils.lua:387-393): the new function first, then the
-- old one with the same arguments. It returns nothing (raiseEvent drops returns anyway).
Utils.prependedFunction = Utils.prependedFunction or function(oldFunc, newFunc)
    return function(...) newFunc(...); oldFunc(...) end
end

-- ---- fruits ------------------------------------------------------------------------
local WHEAT, GRASS, MEADOW, ALFALFA, CLOVER = 2, 24, 25, 30, 31
local FRUITS = {
    [WHEAT] = { index = WHEAT, name = "WHEAT", lpa = 1.0 },
    [GRASS] = { index = GRASS, name = "GRASS", lpa = 4.37 },
    [MEADOW] = { index = MEADOW, name = "MEADOW", lpa = 4.0 },
    [ALFALFA] = { index = ALFALFA, name = "ALFALFA", lpa = 4.0 },
    [CLOVER] = { index = CLOVER, name = "clover", lpa = 4.0 },   -- a map's own spelling
}
g_fruitTypeManager = {
    getFruitTypeByIndex = function(_, i) return FRUITS[i] end,
    getFruitTypeAreaLiters = function(_, i, area, _real) return area * FRUITS[i].lpa end,
}

-- ---- the ground: farmland 7 below x = 1000, farmland 8 from x = 1000 up -------------
-- GROUND[farmland] = the fruit standing on that farmland (uncut, cuttable);
-- GROUND.none = the fruit standing on land with no farmland (x above 5000).
local GROUND = {}
local function farmlandAt(x, _z)
    if x < 0 or x > 5000 then return nil end
    if x < 1000 then return 7 end
    if x < 2000 then return 8 end
    return 9
end
g_farmlandManager = {
    getFarmlandAtWorldPosition = function(_, x, z)
        local id = farmlandAt(x, z)
        return id and { id = id } or nil
    end,
    getFarmlandOwner = function(_, _id) return 1 end,
}
-- FieldState at the label point reads the field's crop (#266's read).
local LABEL = {}
FieldState = {}
FieldState.__index = FieldState
function FieldState.new() return setmetatable({ isValid = false, fruitTypeIndex = 0, growthState = 0 }, FieldState) end
function FieldState:update(x, z)
    local g = LABEL[tostring(x) .. ":" .. tostring(z)]
    if g == nil then self.isValid, self.fruitTypeIndex, self.growthState = false, 0, 0
    else self.isValid, self.fruitTypeIndex, self.growthState = true, g.fti, g.gs end
end
local FIELD7 = { farmland = { id = 7 }, posX = 100, posZ = 100, getCenterOfFieldWorldPosition = function() return 150, 150 end }
local FIELD8 = { farmland = { id = 8 }, posX = 1100, posZ = 100, getCenterOfFieldWorldPosition = function() return 1150, 150 end }
local FIELD9 = { farmland = { id = 9 }, posX = 2100, posZ = 100, getCenterOfFieldWorldPosition = function() return 2150, 150 end }
local function setCrop(field, fti, gs)
    LABEL[tostring(field.posX) .. ":" .. tostring(field.posZ)] = { fti = fti, gs = gs }
    field.fieldState = { fruitTypeIndex = fti, growthState = gs, isValid = true }
end
g_fieldManager = { fields = { FIELD7, FIELD8, FIELD9 } }
g_vehicleTypeManager = { types = {} }
Cutter = { processCutterArea = function(_v, _wa, _dt) return 0, 0 end }

-- ---- the engine functions the mower uses -------------------------------------------
local CALLS = { U = 0, H = 0, S = 0, E = 0 }
local LAST_U_ARGS
local ORIG = {}
FSDensityMapUtil = {}
-- Returns the engine's eleven values: changedArea, totalArea, sprayFactor, plowFactor,
-- limeFactor, weedFactor, stubbleFactor, rollerFactor, beeYieldBonusPerc, growthState, _
ORIG.U = function(fruit, xs, zs, xw, zw, xh, zh, limit)
    CALLS.U = CALLS.U + 1
    LAST_U_ARGS = { fruit, xs, zs, xw, zw, xh, zh, limit }
    local cx = (xw + xh) / 2
    local fl = farmlandAt(cx, (zw + zh) / 2)
    local standing = GROUND[fl or "none"]
    if standing == fruit then return 2, 2, 0.1, 0.2, 0.3, 0.4, 0.5, 0.6, 0.7, 4, "x" end
    return 0, 2, 0, 0, 0, 0, 0, 0, 0, 0, nil
end
FSDensityMapUtil.updateMowerArea = ORIG.U
local MissionClass = {}
MissionClass.__index = MissionClass
ORIG.H = function(_self, _fruit, ...)
    CALLS.H = CALLS.H + 1
    return 1.5, "second"
end
MissionClass.getHarvestScaleMultiplier = ORIG.H

-- The Mower specialization (class table). processMowerArea follows Mower.md:1214-1292.
Mower = {}
ORIG.S = function(self, _dt) CALLS.S = CALLS.S + 1; self.spec_mower.isWorking = false end
ORIG.E = function(_self, _dt, _hasProcessed) CALLS.E = CALLS.E + 1 end
Mower.onStartWorkAreaProcessing = ORIG.S
Mower.onEndWorkAreaProcessing = ORIG.E
function Mower.processMowerArea(self, workArea, _dt)
    local spec = self.spec_mower
    local xs, _, zs = getWorldTranslation(workArea.start)
    local xw, _, zw = getWorldTranslation(workArea.width)
    local xh, _, zh = getWorldTranslation(workArea.height)
    for _, conv in ipairs(spec.converters) do
        local changedArea = FSDensityMapUtil.updateMowerArea(conv.fruit, xs, zs, xw, zw, xh, zh, false)
        if changedArea > 0 then
            local multiplier = g_currentMission:getHarvestScaleMultiplier(conv.fruit, 0, 0, 0, 0, 0, 0, 0)
            local litres = g_fruitTypeManager:getFruitTypeAreaLiters(conv.fruit, changedArea, true) * multiplier * conv.factor
            workArea.dropped = (workArea.dropped or 0) + litres
            spec.workAreaParameters.lastInputFruitType = conv.fruit
        end
    end
end
-- Nodes are tables {x, z}; the engine's getWorldTranslation reads them.
local realWT = getWorldTranslation
getWorldTranslation = function(n)
    if type(n) == "table" and n.x ~= nil then return n.x, 0, n.z end
    return realWT(n)
end
-- A work area as a parallelogram: start corner, width corner, height corner.
local function area(x0, z0, x1, z1)
    return { start = { x = x0, z = z0 }, width = { x = x1, z = z0 }, height = { x = x0, z = z1 } }
end
-- A mower as the engine loads it: the event listeners hold the CLASS table; each work
-- area keeps the processing function it saw at load.
local function loadMower(workAreas)
    local v = { spec_mower = { converters = {
        { fruit = GRASS, factor = 1 }, { fruit = WHEAT, factor = 1 }, { fruit = MEADOW, factor = 1 },
        { fruit = ALFALFA, factor = 1 }, { fruit = CLOVER, factor = 1 } },
        workAreaParameters = {} } }
    v.eventListeners = { onStartWorkAreaProcessing = { Mower }, onEndWorkAreaProcessing = { Mower } }
    v.processMowerArea = Mower.processMowerArea
    for _, wa in ipairs(workAreas) do wa.processingFunction = v.processMowerArea end
    v.workAreas = workAreas
    return v
end
-- One work tick (WorkArea:onUpdateTick): start event, every work area, end event.
local function tick(v)
    for _, wa in ipairs(v.workAreas) do wa.dropped = 0 end
    for _, spec in ipairs(v.eventListeners.onStartWorkAreaProcessing) do spec.onStartWorkAreaProcessing(v, 16) end
    for _, wa in ipairs(v.workAreas) do wa.processingFunction(v, wa, 16) end
    for _, spec in ipairs(v.eventListeners.onEndWorkAreaProcessing) do spec.onEndWorkAreaProcessing(v, 16, true) end
    local out = {}
    for i, wa in ipairs(v.workAreas) do out[i] = wa.dropped end
    return out
end
-- Full litres of one work area of 2 m2 at multiplier 1.5
local function full(fruit) return 2 * FRUITS[fruit].lpa * 1.5 end

-- ---- main.lua's entry ---------------------------------------------------------------
local mission = setmetatable(g_currentMission, MissionClass)
mission.environment.currentHour = 8
mission.settingsHub = { registerModule = function() return true end }
mission.missionDynamicInfo = mission.missionDynamicInfo or { isMultiplayer = false }
g_settingsHub = nil
local mgr
local SAVED = loadMower({ area(100, 100, 109, 101.5) })   -- loaded before the mod installs

local function stress(fid, s) mgr.stressModifier.fieldStress[fid] = s end
-- The live-crop read is kept for the game hour; a new hour reads the ground again.
local function nextHour() mission.environment.currentHour = mission.environment.currentHour + 1 end
local function optIn(on) mgr.settings.experimentalSystems = on end

group("E0 entry", function()
    g_server, g_client = { broadcastEvent = function() end }, nil
    quiet(function() Mission00.load(mission) end)
    quiet(function() Mission00.loadMission00Finished(mission) end)
    quiet(function() Mission00.onStartMission(mission) end)
    mgr = mission.cropStressManager
    quiet(function() mgr:buildFieldMap() end)
    setCrop(FIELD7, GRASS, 4); setCrop(FIELD8, WHEAT, 7); setCrop(FIELD9, GRASS, 4)
    GROUND[7], GROUND[8], GROUND[9] = GRASS, WHEAT, GRASS
    T.ok("E0 [reached] main.lua built the manager and mapped the fields", mgr ~= nil and mgr.fieldById[7] == FIELD7 and mgr.fieldById[8] == FIELD8)
    T.ok("E0 onStartMission wrapped the mower cut (FSDensityMapUtil.updateMowerArea)", FSDensityMapUtil.updateMowerArea ~= ORIG.U)
    T.ok("E0 onStartMission wrapped the mission's harvest multiplier", rawget(mission, "getHarvestScaleMultiplier") ~= nil)
    T.ok("E0 onStartMission wrapped the mower work-area events", Mower.onStartWorkAreaProcessing ~= ORIG.S and Mower.onEndWorkAreaProcessing ~= ORIG.E)
    T.ok("E0 the release gate has no row for the mower loss (R-106: it ships live)", ReleaseGate.EXPERIMENTAL.forage_mower_loss == nil)
end)

local SPAWNED = loadMower({ area(100, 100, 109, 101.5) })   -- spawned after the install

group("A1 grass, stress 0.5, cap 0.30: the mowed litres x 0.85", function()
    optIn(true); stress(7, 0.5)
    local s, b
    quiet(function() s = tick(SAVED); b = tick(SPAWNED) end)
    T.near("A1 a mower loaded from the save (before the install): x 0.85", s[1] / full(GRASS), 0.85, 1e-9)
    T.near("A1 a mower spawned after the install: x 0.85", b[1] / full(GRASS), 0.85, 1e-9)
    T.near("A16 the PDA keep factor of the field is the same number", mgr:getYieldKeepFactor(7), 0.85, 1e-9)
    T.eq("A1 the impact text the HUD shows", mgr.stressModifier:getYieldImpactString(7), "-15%")
    T.eq("A1 the first reduction is logged once, on its own flag", logCount("Mower cut on field 7"), 1)
    stress(7, 1.0)
    quiet(function() s = tick(SAVED) end)
    T.near("A1 stress 1.0: x 0.70", s[1] / full(GRASS), 0.70, 1e-9)
    mgr.stressModifier:setMaxYieldLoss(0.75)
    quiet(function() s = tick(SAVED) end)
    T.near("A1 stress 1.0 at the highest cap setting 0.75: x 0.25", s[1] / full(GRASS), 0.25, 1e-9)
    mgr.stressModifier:setMaxYieldLoss(0.30)
end)

group("A2 no stress, no entry, no farmland: unchanged", function()
    stress(7, 0.01)
    local s
    quiet(function() s = tick(SAVED) end)
    T.near("A2 stress 0.01 (the cutter's threshold): unchanged", s[1], full(GRASS), 1e-9)
    stress(7, 0.02)
    quiet(function() s = tick(SAVED) end)
    T.near("A2 stress 0.02, just above the threshold: x 0.994 (A16 at small stress)", s[1] / full(GRASS), 0.994, 1e-9)
    -- Part D: the threshold is a loss of 0.3 % of the yield, as the cutter's, at every cap.
    mgr.stressModifier:setMaxYieldLoss(0.75)
    stress(7, 0.005)
    quiet(function() s = tick(SAVED) end)
    T.near("A2 cap 0.75, stress 0.005 (loss 0.375 %, over the cutter's 0.3 %): x 0.99625", s[1] / full(GRASS), 1 - 0.005 * 0.75, 1e-9)
    stress(7, 0.003)
    quiet(function() s = tick(SAVED) end)
    T.near("A2 cap 0.75, stress 0.003 (loss 0.225 %, under it): unchanged", s[1], full(GRASS), 1e-9)
    mgr.stressModifier:setMaxYieldLoss(0.30)
    stress(7, nil)
    quiet(function() s = tick(SAVED) end)
    T.near("A2 no stress entry: unchanged", s[1], full(GRASS), 1e-9)
    stress(7, 0.5)
    local off = loadMower({ area(6000, 100, 6009, 101.5) })
    GROUND.none = GRASS
    quiet(function() s = tick(off) end)
    T.near("A2 grass cut on land with no farmland: unchanged", s[1], full(GRASS), 1e-9)
    GROUND.none = nil
end)

group("A3 A4 only a forage cut of the field's own crop", function()
    stress(8, 0.8)
    local w = loadMower({ area(1100, 100, 1109, 101.5) })
    local s
    quiet(function() s = tick(w) end)
    T.near("A3 WHEAT mowed (to straw) on a stressed wheat field: unchanged", s[1], full(WHEAT), 1e-9)
    GROUND[8] = MEADOW; setCrop(FIELD8, MEADOW, 4)
    quiet(function() s = tick(w) end)
    T.near("A3 MEADOW (no window) on a stressed field: unchanged", s[1], full(MEADOW), 1e-9)
    GROUND[8] = GRASS; setCrop(FIELD8, WHEAT, 7)
    nextHour()
    quiet(function() s = tick(w) end)
    T.near("A4 grass cut where the field's crop is WHEAT: unchanged", s[1], full(GRASS), 1e-9)
    GROUND[8] = WHEAT
end)

group("A5 A10 two work areas in one tick", function()
    stress(7, 0.6); stress(8, 0.6)
    local v = loadMower({ area(100, 100, 109, 101.5), area(1100, 100, 1109, 101.5) })
    local s
    quiet(function() s = tick(v) end)
    T.near("A5 the grass work area on field 7 (stress 0.6): x 0.82", s[1] / full(GRASS), 0.82, 1e-9)
    T.near("A5 the wheat work area on field 8 after it: x 1", s[2] / full(WHEAT), 1.0, 1e-9)
    stress(7, 0.2); stress(9, 0.6)
    local g = loadMower({ area(100, 100, 109, 101.5), area(2100, 100, 2109, 101.5) })
    quiet(function() s = tick(g) end)
    T.near("A10 two grass work areas on two farmlands, stress 0.2: x 0.94", s[1] / full(GRASS), 0.94, 1e-9)
    T.near("A10 and stress 0.6: x 0.82", s[2] / full(GRASS), 0.82, 1e-9)
    -- The charge point is the footprint centre, not the start corner: start on farmland 7,
    -- centre on farmland 9 (grass, stress 0.6).
    local edge = loadMower({ area(1990, 100, 2030, 101.5) })
    quiet(function() s = tick(edge) end)
    T.near("A10 a work area whose start corner is on farmland 8 and centre on 9: farmland 9's keep", s[1] / full(GRASS), 0.82, 1e-9)
end)

group("A6 the context is used once, and only inside a mower frame", function()
    stress(7, 0.5)
    local m
    quiet(function() m = mission:getHarvestScaleMultiplier(GRASS) end)
    T.near("A6 a multiplier call with no cut before it (a cutter): unchanged", m, 1.5, 1e-9)
    quiet(function()
        Mower.onStartWorkAreaProcessing(SAVED, 16)
        FSDensityMapUtil.updateMowerArea(GRASS, 100, 100, 109, 100, 100, 101.5, false)
        m = mission:getHarvestScaleMultiplier(GRASS)
    end)
    T.near("A6 inside a frame, after a grass cut: reduced", m, 1.5 * 0.85, 1e-9)
    local second
    quiet(function() second = mission:getHarvestScaleMultiplier(GRASS) end)
    T.near("A6 a second multiplier call after the context is used: unchanged", second, 1.5, 1e-9)
    quiet(function()
        FSDensityMapUtil.updateMowerArea(GRASS, 100, 100, 109, 100, 100, 101.5, false)
        Mower.onEndWorkAreaProcessing(SAVED, 16, true)
        m = mission:getHarvestScaleMultiplier(GRASS)
    end)
    T.near("A6 a cut, then the frame closes before the multiplier: unchanged", m, 1.5, 1e-9)
    quiet(function()
        FSDensityMapUtil.updateMowerArea(GRASS, 100, 100, 109, 100, 100, 101.5, false)
        m = mission:getHarvestScaleMultiplier(GRASS)
    end)
    T.near("A6 a cut outside any mower frame (another caller): unchanged", m, 1.5, 1e-9)
    quiet(function()
        Mower.onStartWorkAreaProcessing(SAVED, 16)
        FSDensityMapUtil.updateMowerArea(GRASS, 100, 100, 109, 100, 100, 101.5, false)
        m = mission:getHarvestScaleMultiplier(WHEAT)
        second = mission:getHarvestScaleMultiplier(GRASS)
        Mower.onEndWorkAreaProcessing(SAVED, 16, true)
    end)
    T.near("A6 a multiplier for another fruit after a grass cut: unchanged", m, 1.5, 1e-9)
    T.near("A6 and the context is gone after it", second, 1.5, 1e-9)
end)

group("A7 A8 server only, switch, no release gate", function()
    stress(7, 0.5)
    local s
    local server = g_server
    g_server = nil
    quiet(function() s = tick(SAVED) end)
    T.near("A7 a client (g_server nil): unchanged", s[1], full(GRASS), 1e-9)
    g_server = server
    mgr.settings.enabled = false
    quiet(function() s = tick(SAVED) end)
    T.near("A8 SCS switched off: unchanged", s[1], full(GRASS), 1e-9)
    mgr.settings.enabled = true
    optIn(false)
    quiet(function() s = tick(SAVED) end)
    T.near("A8 experimental systems off (the default): the loss applies, x 0.85 (R-106: no release gate)", s[1] / full(GRASS), 0.85, 1e-9)
    T.eq("A8 and nothing in the log says the loss is locked", logCount("locked by the release gate"), 0)
    optIn(true)
    quiet(function() s = tick(SAVED) end)
    T.near("A8 experimental systems on: the same, x 0.85", s[1] / full(GRASS), 0.85, 1e-9)
end)

group("A8b owner farm", function()
    stress(7, 0.5)
    local realOwner = g_farmlandManager.getFarmlandOwner
    g_farmlandManager.getFarmlandOwner = function() return 2 end
    local s
    quiet(function() s = tick(SAVED) end)
    T.near("A8b farmland owned by farm 2 while the host farm is 1: the loss applies", s[1] / full(GRASS), 0.85, 1e-9)
    g_farmlandManager.getFarmlandOwner = realOwner
end)

group("A8d mission and NPC land takes no loss (R-87, R-99), checked at the cut", function()
    stress(7, 0.5)
    local fm = g_farmlandManager
    local s
    fm.farmlandMapping = { [7] = 1 }
    quiet(function() s = tick(SAVED) end)
    T.near("A8d farmland 7 owned by farm 1: the loss applies, x 0.85", s[1] / full(GRASS), 0.85, 1e-9)
    fm.farmlandMapping = { [7] = 0 }
    quiet(function() s = tick(SAVED) end)
    T.near("A8d farmland 7 with no owning farm (0): unchanged, with stress 0.5", s[1], full(GRASS), 1e-9)
    fm.farmlandMapping = {}
    quiet(function() s = tick(SAVED) end)
    T.near("A8d farmland 7 absent from the mapping (NPC land): unchanged", s[1], full(GRASS), 1e-9)
    T.near("A8d the stress is still 0.5: the cut does not clear it, the hourly read does", mgr.stressModifier.fieldStress[7], 0.5, 1e-9)
    local n = logCount("mission or NPC land, no loss")
    quiet(function() for _ = 1, 3 do mission.time = mission.time + 2500; tick(SAVED) end end)
    T.ok("A8d the reason is normal play: logged at most once, no spam", logCount("mission or NPC land, no loss") <= math.max(n, 1))
    fm.farmlandMapping = nil
end)

group("A8c alfalfa and clover wait for their normal-year check", function()
    stress(9, 0.5)
    local v = loadMower({ area(2100, 100, 2109, 101.5) })
    local s
    for _, f in ipairs({ ALFALFA, CLOVER }) do
        GROUND[9] = f; setCrop(FIELD9, f, 3); nextHour()
        quiet(function() s = tick(v) end)
        T.near("A8c " .. FRUITS[f].name .. " with stress 0.5: unchanged (not in the forage list yet)", s[1], full(f), 1e-9)
    end
    T.ok("A8c the forage list holds GRASS only", CropStressModifier.MOWER_FORAGE.grass == true
        and CropStressModifier.MOWER_FORAGE.alfalfa == nil and CropStressModifier.MOWER_FORAGE.clover == nil)
    GROUND[9] = GRASS; setCrop(FIELD9, GRASS, 4); nextHour()
end)

group("A9 install twice, and again after another mod restored the engine functions", function()
    stress(7, 0.5)
    local before = { FSDensityMapUtil.updateMowerArea, rawget(mission, "getHarvestScaleMultiplier"),
                     Mower.onStartWorkAreaProcessing, Mower.onEndWorkAreaProcessing }
    quiet(function() Mission00.onStartMission(mission) end)
    T.ok("A9 a second onStartMission adds no layer (the four functions are the same objects)",
        before[1] == FSDensityMapUtil.updateMowerArea and before[2] == rawget(mission, "getHarvestScaleMultiplier")
        and before[3] == Mower.onStartWorkAreaProcessing and before[4] == Mower.onEndWorkAreaProcessing)
    local s
    quiet(function() s = tick(SAVED) end)
    T.near("A9 a second onStartMission: still one reduction (x 0.85, not 0.7225)", s[1] / full(GRASS), 0.85, 1e-9)
    -- Another mod's uninstall puts back the functions it saw before this mod.
    FSDensityMapUtil.updateMowerArea = ORIG.U
    Mower.onStartWorkAreaProcessing, Mower.onEndWorkAreaProcessing = ORIG.S, ORIG.E
    mission.getHarvestScaleMultiplier = nil
    quiet(function() s = tick(SAVED) end)
    T.near("A9 after the restore, before the next mission start: no reduction", s[1], full(GRASS), 1e-9)
    quiet(function() Mission00.onStartMission(mission) end)
    quiet(function() s = tick(SAVED) end)
    T.near("A9 the next mission start installs again: x 0.85", s[1] / full(GRASS), 0.85, 1e-9)
    -- The frame update retries an install that the mission start could not finish.
    FSDensityMapUtil.updateMowerArea = ORIG.U
    mission.getHarvestScaleMultiplier = nil
    CropStressModifier._mowerHookMission = nil
    quiet(function() FSBaseMission.update(mission, 16) end)
    quiet(function() s = tick(SAVED) end)
    T.near("A9 the frame update installs a missing layer: x 0.85", s[1] / full(GRASS), 0.85, 1e-9)
end)

group("A11 originals run once with their own arguments and values, also on an error", function()
    stress(7, 0.5)
    local u0, h0, s0, e0 = CALLS.U, CALLS.H, CALLS.S, CALLS.E
    local s
    quiet(function() s = tick(SAVED) end)
    T.eq("A11 the start event original ran once", CALLS.S - s0, 1)
    T.eq("A11 the end event original ran once", CALLS.E - e0, 1)
    T.eq("A11 updateMowerArea's original ran once per converter (5)", CALLS.U - u0, 5)
    T.eq("A11 the multiplier's original ran once (the one grass cut)", CALLS.H - h0, 1)
    local r
    quiet(function()
        Mower.onStartWorkAreaProcessing(SAVED, 16)
        r = { FSDensityMapUtil.updateMowerArea(GRASS, 100, 100, 109, 100, 100, 101.5, "lim") }
    end)
    T.eq("A11 updateMowerArea returns all eleven values", r[11], "x")
    T.eq("A11 updateMowerArea's arguments reached the original unchanged", table.concat({ LAST_U_ARGS[1], LAST_U_ARGS[4], LAST_U_ARGS[7], LAST_U_ARGS[8] }, ","), "24,109,101.5,lim")
    local m, extra
    quiet(function() m, extra = mission:getHarvestScaleMultiplier(GRASS); Mower.onEndWorkAreaProcessing(SAVED, 16, true) end)
    T.eq("A11 the multiplier's second return value passes through", extra, "second")
    -- An error inside this mod's code: the cut goes on, unreduced.
    local realKeep = mgr.getYieldKeepFactor
    mgr.getYieldKeepFactor = function() error("boom") end
    local ok
    u0, h0 = CALLS.U, CALLS.H
    quiet(function() ok = pcall(function() s = tick(SAVED) end) end)
    mgr.getYieldKeepFactor = realKeep
    T.ok("A11 an error in the mod's keep lookup does not stop the cut", ok == true)
    T.near("A11 and the litres are the engine's own", s and s[1], full(GRASS), 1e-9)
    T.eq("A11 the originals still ran exactly once", (CALLS.U - u0) * 10 + (CALLS.H - h0), 51)
    -- An error while the cut is noted (the fruit lookup raises): the cut goes on, unreduced.
    local realGet = g_fruitTypeManager.getFruitTypeByIndex
    g_fruitTypeManager.getFruitTypeByIndex = function() error("boom") end
    ok = nil
    quiet(function() ok = pcall(function() s = tick(SAVED) end) end)
    g_fruitTypeManager.getFruitTypeByIndex = realGet
    T.ok("A11 an error while the cut is noted does not stop the cut", ok == true)
    T.near("A11 and those litres are the engine's own too", s and s[1], full(GRASS), 1e-9)
end)

group("D diagnostics", function()
    stress(7, 0)
    mission.time = mission.time + 2500
    local before = logCount("[MowerDiag]")
    quiet(function() for _ = 1, 5 do mission.time = mission.time + 2500; tick(SAVED) end end)
    T.eq("D unstressed grass (normal play) says why once per session, not at every cut", logCount("no reduction: stress at or below 0.01"), 1)
    mgr.debugMode = true
    quiet(function() for _ = 1, 5 do tick(SAVED) end end)
    T.eq("D with debug on it says it again, throttled to once per 2 s per vehicle", logCount("no reduction: stress at or below 0.01"), 2)
    mgr.debugMode = false
    -- An unexpected reason (a farmland with no field) logs, throttled, without debug.
    GROUND[9] = GRASS
    local nofield = loadMower({ area(2100, 100, 2109, 101.5) })
    local realMap = mgr.fieldById[9]
    mgr.fieldById[9] = nil
    stress(9, 0.5)
    mission.time = mission.time + 2500
    quiet(function() tick(nofield); tick(nofield); mission.time = mission.time + 2500; tick(nofield) end)
    mgr.fieldById[9] = realMap
    T.eq("D an unexpected reason logs at most once per 2 s per vehicle", logCount("no reduction: no field on this farmland"), 2)
end)

group("L a class wrap added later still runs, and a frame left open is closed", function()
    stress(7, 0.5)
    local realClass = MissionClass.getHarvestScaleMultiplier
    MissionClass.getHarvestScaleMultiplier = function(self, fruit, ...)
        local v, b = realClass(self, fruit, ...)
        return v * 2, b
    end
    local s, m
    quiet(function() s = tick(SAVED); m = mission:getHarvestScaleMultiplier(WHEAT) end)
    MissionClass.getHarvestScaleMultiplier = realClass
    T.near("L another mod wraps the class method after the install: its x2 and this mod's x0.85 both apply", s[1] / full(GRASS), 2 * 0.85, 1e-9)
    T.near("L and a plain call (a combine) gets the later class wrap too", m, 3.0, 1e-9)
    -- Another mod wraps the mission's instance field on top of this layer, later.
    local ours = rawget(mission, "getHarvestScaleMultiplier")
    local theirs = function(self, fruit, ...)
        local v, b = ours(self, fruit, ...)
        return v * 3, b
    end
    mission.getHarvestScaleMultiplier = theirs
    quiet(function() m = mission:getHarvestScaleMultiplier(WHEAT); s = tick(SAVED) end)
    T.ok("L another mod's later instance wrapper stays in place after a call", rawget(mission, "getHarvestScaleMultiplier") == theirs)
    T.near("L and both apply: its x3 and this mod's x0.85 on a cut", s[1] / full(GRASS), 3 * 0.85, 1e-9)
    mission.getHarvestScaleMultiplier = ours
    -- An error between the start and end events leaves the frame open; the next frame
    -- update closes it.
    quiet(function() Mower.onStartWorkAreaProcessing(SAVED, 16) end)
    quiet(function() FSBaseMission.update(mission, 16) end)
    quiet(function()
        FSDensityMapUtil.updateMowerArea(GRASS, 100, 100, 109, 100, 100, 101.5, false)
        m = mission:getHarvestScaleMultiplier(GRASS)
    end)
    T.near("L a frame left open by an error is closed at the next frame update: a later cut is not charged", m, 1.5, 1e-9)
    quiet(function() FSBaseMission.delete(mission) end)
    T.ok("L the mission unload drops the hook's references to the mission and vehicles",
        CropStressModifier._mowerHookMission == nil and CropStressModifier._mowerFrame == nil and CropStressModifier._mowerCut == nil)
end)

g_server, g_client, g_fruitTypeManager, FieldState, Mower, FSDensityMapUtil = nil, nil, nil, nil, nil, nil
