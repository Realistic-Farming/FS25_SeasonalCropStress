--!load: src/WaterBalance.lua, src/WeatherIntegration.lua, src/SoilFineSnapshot.lua, src/CropStressModifier.lua, src/HUDOverlay.lua, src/CropConsultant.lua, src/NPCIntegration.lua, src/FinanceIntegration.lua, src/CoursePlayIntegration.lua, src/integrations/OptionScalingResolver.lua, src/ReleaseGate.lua, src/maps/CropStressValueMap.lua, src/SoilMoistureSystem.lua, src/SoilMoistureGround.lua, src/IrrigationManager.lua, src/RunoffSystem.lua, src/settings/CropStressSettings.lua, src/settings/CropStressSettingsPanel.lua, src/settings/SettingsHubBridge.lua, src/integrations/CropStressStateLedgerBridge.lua, src/integrations/CropStressNetworkSyncBridge.lua, src/integrations/CropStressMasterHUDBridge.lua, src/events/CropStressMoistureInitEvent.lua, src/events/CropStressHeatRequestEvent.lua, src/events/CropStressHeatResultEvent.lua, src/SaveLoadHandler.lua, src/gui/CsDialogLoader.lua, src/events/CropStressSettingsSyncEvent.lua, src/CropStressManager.lua, src/ui/CsRfPdaGuest.lua, gui/CropConsultantDialog.lua, gui/IrrigationScheduleDialog.lua, tools/test/lua/maint165_main_world.lua, main.lua
-- SCS-264: stress resets when the next crop or the regrowth starts, and not before.
--
-- THE ENTRY: main.lua's real entry (Mission00.load, loadMission00Finished, onStartMission)
-- builds the manager, its stress modifier and the harvest hook. Every row then drives the
-- hour through CropStressModifier:hourlyUpdate(1), which walks g_fieldManager.fields via the
-- manager's fieldById map and reads the crop and the stage from the ground through
-- CropStressModifier.readFieldCrop. The crop and the stage are never set into the modifier.
--
-- WHAT IS MODELLED (the engine is not available):
--   * The ground and FieldState: FieldState.new():update(x, z) fills fruitTypeIndex,
--     growthState and isValid from a ground table keyed by the point (the SCS-256 double).
--     field.fieldState is a held copy that says "no crop" for the whole run, so a reader
--     that used it would see nothing.
--   * The fruit type: g_fruitTypeManager returns doubles shaped like FruitTypeDesc
--     (FS25_Decoded dataS/scripts_decompiled/fruits/FruitTypeDesc.lua): name, cutStates (a
--     set), getIsCut(self, s) = cutStates[s] ~= nil (:710-711), rolledCutState (0 when none,
--     :149), witheredState (nil when none, :146). Each number below is the 1-based position
--     of its foliageState in the first foliageLayer of the game's own XML, as
--     FruitTypeDesc.lua:221-245 counts it, in
--     D:\SteamLibrary\steamapps\common\Farming Simulator 25\data\foliage\<crop>\<crop>.xml:
--       maize (maize.xml): 1 invisible :39, 2 greenSmall :41, 3 greenMiddle :56, 4 greenBig :71,
--         5 harvestReadyGreen :86, 6 harvestReadyGreen2 :101, 7 harvestReady3 :116,
--         8 dead isWithered :131, 9 harvestedGreen isCut :146, 10 harvested isCut :164.
--       grass (grass.xml): 1 invisible :21, 2 greenSmall :23 (regrowthStart), 3 greenMiddle :30,
--         4 harvestReady :37, 5 cut isCut :44, 6 cutRolled isRolledCut :51. No withered state.
--       sugar beet (sugarbeet.xml): 1 invisible :36, 2 greenSmall :38, 3 greenSmall2 :49,
--         4 greenMiddle :60, 5 greenMiddle2 :71, 6 greenBig :82, 7 greenBig2 :93,
--         8 harvestReady :104, 9 dead isWithered :123, 10 harvested isCut :142,
--         11 cutHaulm isPrepared (NOT isCut) :144.
--       potato (potato.xml): 1 invisible :34, 2 greenSmall :36, 3 greenSmall2 :55,
--         4 greenMiddle :74, 5 greenBig :93, 6 harvestReady :112, 7 dead isWithered :131,
--         8 harvested isCut :150, 9 cutHaulm isPrepared (NOT isCut) :152.
--       wheat (wheat.xml): 1 invisible :36, 2 greenSmall :38, 3 greenSmall2 :46,
--         4 greenMiddle :54, 5 greenMiddle2 :62, 6 greenBig :70, 7 greenBig2 :78,
--         8 harvestReady :86, 9 dead isWithered :94, 10 harvested isCut :102.
--     So the sugar beet drop is 11 (cutHaulm) to 10 (harvested) and the potato drop is
--     9 (cutHaulm) to 8 (harvested): the comment in src/CropStressModifier.lua matches the XML.
--     The oilseed radish double (index 12) has no stress window and is only ever read at
--     state 1; it carries no XML number.
--   * A load: row L builds a second CropStressModifier with CropStressModifier.new(mgr), the
--     constructor CropStressManager.lua:189 calls, so nothing is remembered.
--
-- WHERE THE BAR TOUCHES MODIFIER STATE BY HAND (and only here):
--   * SEEDS a starting stress value: fieldStress[7] = n in rows J2, K2, L1 and L2.
--     (a load restores stress from the save, SaveLoadHandler.lua:1519).
--   * READS (never writes) lastGrowthState[7] and lastFruitTypeIndex[7] in rows I2, J1 and K1,
--     because a cleared remembered state has no other observable effect on its own: the
--     stress is already 0 whenever the branch that clears it runs. Rows J2 and K2 add the
--     behavioural version, with a seeded stress.
--   * Every other stress value comes from dry hours through hourlyUpdate.
--
-- The harvest keep factor is read through the Cutter.processCutterArea that onStartMission
-- wrapped (the SCS-254 double: each pass adds 10 multiplier units).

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

-- ---- the engine: the ground, FieldState and the fruit types -------------------------
local GROUND = {}
local function key(x, z) return tostring(x) .. ":" .. tostring(z) end
FieldState = {}
FieldState.__index = FieldState
function FieldState.new()
    return setmetatable({ isValid = false, fruitTypeIndex = 0, growthState = 0 }, FieldState)
end
function FieldState:update(x, z)
    local g = GROUND[key(x, z)]
    if g == nil then
        self.isValid, self.fruitTypeIndex, self.growthState = false, 0, 0
    else
        self.isValid, self.fruitTypeIndex, self.growthState = true, g.fti, g.gs
    end
end

local function fruit(name, cut, rolled, withered)
    local set = {}
    for _, s in ipairs(cut) do set[s] = true end
    return {
        name = name, cutStates = set, rolledCutState = rolled or 0, witheredState = withered,
        getIsCut = function(self, s) return self.cutStates[s] ~= nil end,
    }
end
local MAIZE, WHEAT, GRASS, BEET, POTATO, RADISH = 5, 6, 9, 10, 11, 12
local FRUITS = {
    [MAIZE]  = fruit("MAIZE", { 9, 10 }, 0, 8),          -- maize.xml:146,164 cut; :131 dead
    [WHEAT]  = fruit("WHEAT", { 10 }, 0, 9),             -- wheat.xml:102 cut; :94 dead
    [GRASS]  = fruit("GRASS", { 5 }, 6, nil),            -- grass.xml:44 cut; :51 cutRolled
    [BEET]   = fruit("SUGARBEET", { 10 }, 0, 9),         -- sugarbeet.xml:142 cut; :123 dead
    [POTATO] = fruit("POTATO", { 8 }, 0, 7),             -- potato.xml:150 cut; :131 dead
    [RADISH] = fruit("OILSEEDRADISH", {}, 0, nil),       -- no stress window, state 1 only
}
g_fruitTypeManager = { getFruitTypeByIndex = function(_, i) return FRUITS[i] end }

local FIELD7 = { farmland = { id = 7 }, posX = 100, posZ = 100,
                 fieldState = { fruitTypeIndex = 0, growthState = 0, isValid = true },
                 getCenterOfFieldWorldPosition = function() return 150, 150 end }
local function sow(fti, gs) GROUND[key(100, 100)] = { fti = fti, gs = gs } end
g_fieldManager = { fields = { FIELD7 } }
g_farmlandManager = {
    getFarmlandAtWorldPosition = function(_, _x, _z) return { id = 7 } end,
    getFarmlandOwner = function(_, _id) return 1 end,
}
g_vehicleTypeManager = { types = {} }
-- The engine's cutter: each pass adds 10 multiplier units, the grain the combine receives.
Cutter = { processCutterArea = function(vehicle, _workArea, _dt)
    local p = vehicle.spec_cutter.workAreaParameters
    p.lastMultiplierArea = p.lastMultiplierArea + 10
    return 10, 10
end }
local function cut()
    local vehicle = { spec_cutter = { workAreaParameters = { lastMultiplierArea = 0 } } }
    Cutter.processCutterArea(vehicle, { start = 1 }, 16)
    return vehicle.spec_cutter.workAreaParameters.lastMultiplierArea
end

local mgr
local mission = g_currentMission
mission.settingsHub = { registerModule = function() return true end }
mission.fieldManager = nil      -- FS25: there is no mission field manager
mission.missionDynamicInfo = mission.missionDynamicInfo or { isMultiplayer = false }
g_settingsHub = nil

local LOW, HIGH = 0.15, 0.70    -- LOW is under every crop's critical moisture, HIGH over every one
-- Part D: the hour reads part B's Tp and Ta of the tick. A dry field (LOW) gets
-- 0.5 of its 1 mm of potential transpiration, a wet one (HIGH) all of it.
local function hour(m, moisture)
    quiet(function() mgr.soilSystem:setMoisture(7, moisture) end)
    local d = mgr.soilSystem.fieldData[7]
    d.lastTp, d.lastTa = 1.0, (moisture < 0.5) and 0.5 or 1.0
    quiet(function() m:hourlyUpdate(1) end)
end
local function hours(m, n, moisture) for _ = 1, n do hour(m, moisture) end end
local function S(m) return m.fieldStress[7] or 0 end
-- Part D: one dry hour of maize (Ky_w 1.0): 0.5 mm of 1 mm short, over the 100 mm floor, is a
-- loss of 0.005; the published stress is that over the cap.
local HOUR_MAIZE = 0.5 / 100 / 0.30
-- Part D: a stress "seeded" by hand is a sum, because the hour computes the stress from them
-- (a number written to fieldStress alone is overwritten by the next window hour).
local function seed(m, stress)
    m.sumTp[7], m.sumD[7] = 0, stress * m:getMaxYieldLoss() * 100
    m.fieldStress[7] = stress
end
-- the remembered growth state of field 7, read only (nil when the modifier keeps none)
local function rem(m) return m.lastGrowthState ~= nil and m.lastGrowthState[7] or nil end
local function fresh()
    local m = CropStressModifier.new(mgr)
    m:initialize()
    mgr.stressModifier = m
    return m
end

group("E0 entry", function()
    g_server, g_client = { broadcastEvent = function() end }, nil
    quiet(function() Mission00.load(mission) end)
    quiet(function() Mission00.loadMission00Finished(mission) end)
    quiet(function() Mission00.onStartMission(mission) end)
    mgr = mission.cropStressManager
    quiet(function() mgr.soilSystem:enumerateFields() end)
    quiet(function() mgr:buildFieldMap() end)
    T.ok("E0 [reached] main.lua built the manager, field 7 is tracked and mapped, the harvest hook is installed",
        mgr ~= nil and mgr.soilSystem.fieldData[7] ~= nil and mgr.fieldById[7] == FIELD7
        and CropStressModifier.harvestHookInstalled == true)
    T.ok("E0 the entry built the modifier and it keeps a remembered state per field",
        type(mgr.stressModifier) == "table" and type(mgr.stressModifier.lastGrowthState) == "table")
end)

-- A. Maize through a harvest and a new sowing. Uses the modifier the entry built.
group("A maize: the harvest keeps the stress, the sowing clears it", function()
    local m = mgr.stressModifier
    sow(MAIZE, 4); hours(m, 10, LOW)
    sow(MAIZE, 5); hours(m, 10, LOW)
    -- maize stages 4 and 5 are its window: Ky 1.0 x 0.5 mm short of 1 mm an hour, over the
    -- 100 mm floor, is a loss of 0.005 an hour, a stress of 0.005 / 0.30 (the cap)
    local s = S(m)
    T.near("A stress built while growing: 20 dry hours at 0.005 of loss", s, 20 * HOUR_MAIZE, 1e-9)
    sow(MAIZE, 6); hour(m, LOW)
    sow(MAIZE, 7); hour(m, LOW)
    T.eq("A the ripe states 6 and 7 (outside the window) add nothing and clear nothing", S(m), s)
    local keepBefore = cut()
    T.near("A the cutter keeps 10 * (1 - stress * max loss) while standing", keepBefore,
        10 * (1 - s * m:getMaxYieldLoss()), 1e-9)
    T.ok("A that keep factor is a real cut (under the full 10)", keepBefore < 10, tostring(keepBefore))
    sow(MAIZE, 10); hour(m, LOW)
    T.eq("A the harvest moves the read point to the cut state 10 (a rise): stress unchanged", S(m), s)
    for i = 1, 5 do
        hour(m, LOW)
        T.eq("A stubble hour " .. i .. " at the cut state: stress unchanged", S(m), s)
    end
    T.eq("A the cutter's keep factor is the same after the state changed to cut", cut(), keepBefore)
    sow(MAIZE, 1); hour(m, LOW)
    T.eq("A the same crop sown again (state 1): stress 0", S(m), 0)
    T.eq("A the cutter yields in full once the stress is 0", cut(), 10)
    sow(MAIZE, 4); hour(m, LOW)
    T.near("A the new season accrues from 0", S(m), HOUR_MAIZE, 1e-9)
end)

-- B. Grass cut, then the regrowth.
group("B grass: cut then regrowth", function()
    local m = fresh()
    sow(GRASS, 2); hours(m, 20, LOW)
    sow(GRASS, 3); hours(m, 20, LOW)
    local s = S(m)
    T.ok("B stress built in the grass window (states 1 to 3)", s > 0.05, tostring(s))
    sow(GRASS, 4); hour(m, HIGH)
    T.eq("B harvest-ready 4: stress kept", S(m), s)
    sow(GRASS, 5); hour(m, HIGH)
    T.eq("B the cut state 5 (a rise): stress kept", S(m), s)
    hours(m, 3, HIGH)
    T.eq("B three hours at the cut state: stress kept", S(m), s)
    sow(GRASS, 2); hour(m, HIGH)
    T.eq("B regrowth to greenSmall 2, a lower state than the cut: stress 0", S(m), 0)
    hour(m, LOW)
    T.ok("B and it accrues again from there, not reset every hour", S(m) > 0 and S(m) < 0.03, tostring(S(m)))
end)

-- C. Grass cut and rolled, then the regrowth.
group("C grass: rolled cut then regrowth", function()
    local m = fresh()
    sow(GRASS, 2); hours(m, 20, LOW)
    sow(GRASS, 3); hours(m, 20, LOW)
    local s = S(m)
    T.ok("C stress built in the grass window", s > 0.05, tostring(s))
    sow(GRASS, 4); hour(m, HIGH)
    sow(GRASS, 6); hour(m, HIGH)
    T.eq("C the rolled-cut state 6 (a rise): stress kept", S(m), s)
    hours(m, 3, HIGH)
    T.eq("C three hours at the rolled-cut state: stress kept", S(m), s)
    sow(GRASS, 2); hour(m, HIGH)
    T.eq("C regrowth to 2 after the rolled cut: stress 0", S(m), 0)
end)

-- D. The late-autumn grass knockback: no cut in between.
group("D grass winter knockback 4 to 3", function()
    local m = fresh()
    sow(GRASS, 2); hours(m, 20, LOW)
    sow(GRASS, 3); hours(m, 20, LOW)
    local s = S(m)
    T.ok("D stress built", s > 0.05, tostring(s))
    sow(GRASS, 4); hour(m, HIGH)
    T.eq("D harvest-ready 4: stress kept", S(m), s)
    sow(GRASS, 3); hour(m, HIGH)
    T.eq("D knocked back 4 to 3 with no cut in between: stress kept", S(m), s)
    sow(GRASS, 4); hour(m, HIGH)
    sow(GRASS, 3); hour(m, HIGH)
    T.eq("D a second 4 to 3 knockback: stress still kept", S(m), s)
    sow(GRASS, 4); hour(m, HIGH)
    sow(GRASS, 5); hour(m, HIGH)
    T.eq("D then a real cut: stress kept", S(m), s)
    sow(GRASS, 2); hour(m, HIGH)
    T.eq("D and the regrowth after that cut clears it", S(m), 0)
end)

-- E. Sugar beet: the prepared state 11 is above the cut state 10, and the harvest goes 11 to 10.
group("E sugar beet: 8, 11, 10, then sown", function()
    local m = fresh()
    sow(BEET, 2); hours(m, 10, LOW)
    sow(BEET, 3); hours(m, 10, LOW)
    sow(BEET, 4); hours(m, 10, LOW)
    local s = S(m)
    T.ok("E stress built in the sugar beet window (states 2 to 4)", s > 0.05, tostring(s))
    sow(BEET, 8); hour(m, LOW)
    T.eq("E harvest-ready 8: stress kept", S(m), s)
    sow(BEET, 11); hour(m, LOW)
    T.eq("E prepared cutHaulm 11 (a rise): stress kept", S(m), s)
    sow(BEET, 10); hour(m, LOW)
    T.eq("E harvested 10 (a drop from the prepared 11): stress KEPT", S(m), s)
    hours(m, 3, LOW)
    T.eq("E three hours at the cut state: stress kept", S(m), s)
    sow(BEET, 1); hour(m, LOW)
    T.eq("E sown again at 1: stress 0", S(m), 0)
end)

-- F. Potato, the same sequence with its own numbers: prepared 9, cut 8.
group("F potato: 6, 9, 8, then sown", function()
    local m = fresh()
    sow(POTATO, 2); hours(m, 10, LOW)
    sow(POTATO, 3); hours(m, 10, LOW)
    sow(POTATO, 4); hours(m, 10, LOW)
    local s = S(m)
    T.ok("F stress built in the potato window (states 2 to 4)", s > 0.05, tostring(s))
    sow(POTATO, 6); hour(m, LOW)
    T.eq("F harvest-ready 6: stress kept", S(m), s)
    sow(POTATO, 9); hour(m, LOW)
    T.eq("F prepared cutHaulm 9 (a rise): stress kept", S(m), s)
    sow(POTATO, 8); hour(m, LOW)
    T.eq("F harvested 8 (a drop from the prepared 9): stress KEPT", S(m), s)
    hours(m, 3, LOW)
    T.eq("F three hours at the cut state: stress kept", S(m), s)
    sow(POTATO, 1); hour(m, LOW)
    T.eq("F sown again at 1: stress 0", S(m), 0)
end)

-- G. A withered crop, then sown again.
group("G withered then sown", function()
    local m = fresh()
    sow(MAIZE, 4); hours(m, 10, LOW)
    sow(MAIZE, 5); hours(m, 10, LOW)
    local s = S(m)
    T.near("G maize stress built", s, 20 * HOUR_MAIZE, 1e-9)
    sow(MAIZE, 8); hour(m, LOW)
    T.eq("G the maize dies (witheredState 8, a rise): stress kept", S(m), s)
    hours(m, 3, LOW)
    T.eq("G three hours withered: stress kept", S(m), s)
    sow(MAIZE, 1); hour(m, LOW)
    T.eq("G maize sown again at 1 after the withered state: stress 0", S(m), 0)

    local w = fresh()
    sow(WHEAT, 5); hours(w, 10, LOW)
    sow(WHEAT, 6); hours(w, 10, LOW)
    local ws = S(w)
    T.ok("G wheat stress built (window 5 to 7, #251)", ws > 0.03, tostring(ws))
    sow(WHEAT, 9); hour(w, LOW)
    T.eq("G the wheat dies (witheredState 9): stress kept", S(w), ws)
    sow(WHEAT, 1); hour(w, LOW)
    T.eq("G wheat sown again at 1 after the withered state: stress 0", S(w), 0)
end)

-- H. A one-step drop between two growing states keeps the stress.
group("H a drop between growing states", function()
    local m = fresh()
    sow(MAIZE, 4); hours(m, 10, LOW)
    sow(MAIZE, 5); hours(m, 10, LOW)
    local s = S(m)
    sow(MAIZE, 4); hour(m, HIGH)
    T.eq("H maize 5 down to 4: stress kept", S(m), s)
    local g = fresh()
    sow(GRASS, 3); hours(g, 20, LOW)
    local gs = S(g)
    sow(GRASS, 2); hour(g, HIGH)
    T.eq("H grass 3 down to 2 (no cut seen): stress kept", S(g), gs)
    local b = fresh()
    sow(BEET, 4); hours(b, 10, LOW)
    local bs = S(b)
    sow(BEET, 8); hour(b, HIGH)
    sow(BEET, 7); hour(b, HIGH)
    T.eq("H sugar beet 8 down to 7: stress kept", S(b), bs)
end)

-- I. A crop change.
group("I crop change", function()
    local m = fresh()
    sow(MAIZE, 4); hours(m, 10, LOW)
    sow(MAIZE, 5); hours(m, 10, LOW)
    T.ok("I maize stress built", S(m) > 0.05, tostring(S(m)))
    sow(MAIZE, 10); hour(m, LOW)
    T.ok("I the stubble keeps it", S(m) > 0.05, tostring(S(m)))
    sow(WHEAT, 1); hour(m, LOW)
    T.eq("I1 wheat sown on the maize stubble: stress 0", S(m), 0)
    -- wheat window 5 to 7 (#251): Ky_w 0.55, 0.5 mm short of 1 mm an hour
    local per = HOUR_MAIZE * CropStressModifier.getCropWindow("wheat").ky
    sow(WHEAT, 5)
    local last = 0
    for i = 1, 6 do
        hour(m, LOW)
        T.ok("I1 wheat hour " .. i .. ": stress grows, no second reset", S(m) > last, tostring(S(m)))
        last = S(m)
        if i == 3 then sow(WHEAT, 6) end
    end
    T.near("I1 six dry wheat hours add exactly six hours of accrual", S(m), 6 * per, 1e-9)

    local r = fresh()
    sow(MAIZE, 5); hours(r, 10, LOW)
    sow(MAIZE, 10); hour(r, LOW)
    T.eq("I2 [precondition] the stubble remembered the cut state", rem(r), 10)
    sow(RADISH, 1); hour(r, LOW)
    T.eq("I2 a crop with no stress window sown on the stubble: stress 0", S(r), 0)
    T.eq("I2 the crop change cleared the remembered state (it is the old crop's)", rem(r), nil)
end)

-- J. Bare ground.
group("J bare ground", function()
    local m = fresh()
    sow(MAIZE, 5); hours(m, 10, LOW)
    sow(MAIZE, 10); hour(m, LOW)
    T.ok("J1 [precondition] stress is held on the stubble and the cut state is remembered",
        S(m) > 0.04 and rem(m) == 10, tostring(S(m)) .. " " .. tostring(rem(m)))
    sow(0, 0); hour(m, LOW)
    T.eq("J1 bare ground (fruit index 0): stress 0", S(m), 0)
    T.eq("J1 bare ground clears the remembered state", rem(m), nil)
    T.eq("J1 bare ground clears the remembered crop", m.lastFruitTypeIndex[7], nil)
    sow(MAIZE, 1); hour(m, LOW)
    T.eq("J1 a crop sown after bare ground starts from 0", S(m), 0)
    sow(MAIZE, 4); hour(m, LOW)
    T.near("J1 and accrues from 0", S(m), HOUR_MAIZE, 1e-9)

    -- The behavioural version: a stress SEEDED after the bare ground (J2) is not cleared
    -- by the old stubble's remembered state.
    local b = fresh()
    sow(MAIZE, 5); hours(b, 4, LOW)
    sow(MAIZE, 10); hour(b, LOW)
    sow(0, 0); hour(b, LOW)
    seed(b, 0.30)                                 -- SEED
    sow(MAIZE, 1); hour(b, HIGH)
    T.eq("J2 stress seeded after bare ground survives the next crop's state 1 (nothing remembered)", S(b), 0.30)
end)

-- K. resetStress.
group("K resetStress clears the remembered state too", function()
    local m = fresh()
    sow(MAIZE, 5); hours(m, 10, LOW)
    sow(MAIZE, 10); hour(m, LOW)
    T.ok("K1 [precondition] the stubble holds stress and remembers the cut state",
        S(m) > 0.04 and rem(m) == 10, tostring(S(m)) .. " " .. tostring(rem(m)))
    m:resetStress(7)
    T.eq("K1 resetStress: stress 0", S(m), 0)
    T.eq("K1 resetStress: the remembered state is cleared", rem(m), nil)
    T.eq("K1 resetStress: the remembered crop is cleared", m.lastFruitTypeIndex[7], nil)

    local b = fresh()
    sow(MAIZE, 5); hours(b, 4, LOW)
    sow(MAIZE, 10); hour(b, LOW)
    b:resetStress(7)
    seed(b, 0.30)                                 -- SEED
    sow(MAIZE, 4); hour(b, HIGH)
    T.eq("K2 stress seeded after resetStress survives a lower state (the stubble is forgotten)", S(b), 0.30)
end)

-- L. After a load.
group("L a load remembers nothing", function()
    local m = fresh()
    m.fieldStress[7] = 0.12                       -- SEED: the load restores it from the save
    sow(MAIZE, 10); hour(m, HIGH)
    T.eq("L1 first read after the load is at a cut state: stress kept", S(m), 0.12)
    hours(m, 2, HIGH)
    T.eq("L1 and it is kept while the stubble stands", S(m), 0.12)
    sow(MAIZE, 1); hour(m, HIGH)
    T.eq("L1 the first read was remembered: a later sowing resets", S(m), 0)

    -- The documented limit: the remembered state is not saved.
    local n = fresh()
    n.fieldStress[7] = 0.12                       -- SEED
    sow(MAIZE, 1); hour(n, HIGH)
    T.eq("L2 limit: first read after a load is already the new crop at state 1, the old stress stays", S(n), 0.12)
end)

-- N. The debug-log lines run.
group("N the reset log line runs in debug mode", function()
    mgr.debugMode = true
    local m = fresh()
    sow(MAIZE, 5); hours(m, 10, LOW)
    sow(MAIZE, 10); hour(m, LOW)
    sow(MAIZE, 1); hour(m, LOW)
    mgr.debugMode = nil
    T.eq("N debugMode on: the restart reset runs without an error and clears the stress", S(m), 0)
end)

g_server, g_client, g_fruitTypeManager, FieldState = nil, nil, nil, nil
