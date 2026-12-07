--!load: src/WaterBalance.lua, src/CropCoefficient.lua, src/WeatherIntegration.lua, src/SoilFineSnapshot.lua, src/CropStressModifier.lua, src/HUDOverlay.lua, src/CropConsultant.lua, src/NPCIntegration.lua, src/FinanceIntegration.lua, src/CoursePlayIntegration.lua, src/integrations/OptionScalingResolver.lua, src/ReleaseGate.lua, src/maps/CropStressValueMap.lua, src/SoilMoistureSystem.lua, src/SoilMoistureGround.lua, src/IrrigationManager.lua, src/RunoffSystem.lua, src/settings/CropStressSettings.lua, src/settings/CropStressSettingsPanel.lua, src/settings/SettingsHubBridge.lua, src/integrations/CropStressStateLedgerBridge.lua, src/integrations/CropStressNetworkSyncBridge.lua, src/integrations/CropStressMasterHUDBridge.lua, src/events/CropStressMoistureInitEvent.lua, src/events/CropStressHeatRequestEvent.lua, src/events/CropStressHeatResultEvent.lua, src/SaveLoadHandler.lua, src/gui/CsDialogLoader.lua, src/events/CropStressSettingsSyncEvent.lua, src/CropStressManager.lua, src/ui/CsRfPdaGuest.lua, gui/CropConsultantDialog.lua, gui/IrrigationScheduleDialog.lua, tools/test/lua/maint165_main_world.lua, main.lua
-- SCS #263: the land rule (R-87, R-99). Mission and NPC land has no owning farm, so the
-- player cannot irrigate it. It must not show a drought loss, and a harvest there must
-- not take the drought yield cut. Land that any farm owns is unchanged. With water model
-- part D (decision 1, 2026-12-07) the drought sums run on all land; only the published
-- loss and the cut are gated, so a sale does not clear a drought loss.
--
-- THE ENGINE: g_farmlandManager.farmlandMapping stores unowned land as
-- NO_OWNER_FARM_ID = 0, never nil (FarmlandManager.lua:2 and :95), and getFarmlandOwner
-- returns 0 for it. The double below does the same, so the `farmId > 0` half of the
-- ownership helper is exercised. A second field belongs to farm 2, not the local farm 1:
-- land that another farm owns still takes stress.
--
-- Every row goes through main.lua's real entry (Mission00.load and friends). The stress
-- rows go through the stress modifier's hourly update and the manager's hourly tick, and
-- the harvest rows through the Cutter.processCutterArea that onStartMission wrapped.
--
-- Water model part D (#261): the stress hour reads part B's transpiration amounts of the
-- tick (fieldData.lastTp, lastTa, mm). This bench has no part B weather, so each hour
-- sets them as part B would: Tp 1 mm and Ta 0.5 mm, a shortfall of 0.5 mm. Maize (Ky 1.0)
-- then loses 0.5 / max(sumTp, 100 mm floor) = 0.005 of its yield per hour, and the
-- published stress is that loss over the cap.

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

-- ---- the engine: the ground, FieldState and the fields ------------------------------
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

local MAIZE = 5
g_fruitTypeManager = { getFruitTypeByIndex = function(_, i)
    if i == MAIZE then return { name = "MAIZE" } end
    return nil
end }

local function setCrop(field, fti, gs)
    GROUND[key(field.posX, field.posZ)] = { fti = fti, gs = gs }
    field.fieldState = { fruitTypeIndex = fti, growthState = gs, isValid = true }
end

local OWNED, MISSION, OTHER = 7, 9, 11
local function fieldWith(id, x)
    return { farmland = { id = id }, posX = x, posZ = x,
             getCenterOfFieldWorldPosition = function() return x + 50, x + 50 end }
end
local FIELD7, FIELD9, FIELD11 = fieldWith(OWNED, 100), fieldWith(MISSION, 500), fieldWith(OTHER, 900)
for _, f in ipairs({ FIELD7, FIELD9, FIELD11 }) do setCrop(f, MAIZE, 4) end

g_fieldManager = { fields = { FIELD7, FIELD9, FIELD11 } }
-- Field 7 belongs to farm 1 (the local farm), field 11 to farm 2, and field 9 is a mission
-- or NPC field with no farm: stored as 0, as the engine stores it.
local MAPPING = { [OWNED] = 1, [MISSION] = 0, [OTHER] = 2 }
g_farmlandManager = {
    farmlandMapping = MAPPING,
    getFarmlandAtWorldPosition = function(_, x, _z)
        if x < 300 then return { id = OWNED } end
        if x < 700 then return { id = MISSION } end
        return { id = OTHER }
    end,
    getFarmlandOwner = function(_, id) return MAPPING[id] or 0 end,
}
g_vehicleTypeManager = { types = {} }
function getWorldTranslation(node) return node.x, 0, node.z end

-- A cutter pass adds 100 to lastMultiplierArea through the original function.
Cutter = { processCutterArea = function(self, _workArea, _dt)
    local p = self.spec_cutter.workAreaParameters
    p.lastMultiplierArea = p.lastMultiplierArea + 100
    return 100, 100
end }

local mission = g_currentMission
mission.settingsHub = { registerModule = function() return true end }
mission.fieldManager = nil      -- FS25: there is no mission field manager
mission.missionDynamicInfo = mission.missionDynamicInfo or { isMultiplayer = false }
g_settingsHub = nil

local mgr
local function stress(id) return mgr.stressModifier.fieldStress[id] or 0 end
local function loss(id) return stress(id) * mgr.stressModifier:getMaxYieldLoss() end
-- Part B's amounts of one tick, as SoilMoistureSystem:hourlyUpdate leaves them.
local function partB()
    for _, id in ipairs({ OWNED, MISSION, OTHER }) do
        local d = mgr.soilSystem.fieldData[id]
        d.lastTp, d.lastTa = 1.0, 0.5
    end
end
local function hour(moisture)
    for _, id in ipairs({ OWNED, MISSION, OTHER }) do
        quiet(function() mgr.soilSystem:setMoisture(id, moisture) end)
    end
    partB()
    quiet(function() mgr.stressModifier:hourlyUpdate(1) end)
end
local function harvestAt(x)
    local self = { spec_cutter = { workAreaParameters = { lastMultiplierArea = 0 } } }
    Cutter.processCutterArea(self, { start = { x = x, z = 0 } }, 1)
    return self.spec_cutter.workAreaParameters.lastMultiplierArea
end

group("E0 entry", function()
    g_server, g_client = { broadcastEvent = function() end }, nil
    quiet(function() Mission00.load(mission) end)
    quiet(function() Mission00.loadMission00Finished(mission) end)
    quiet(function() Mission00.onStartMission(mission) end)
    mgr = mission.cropStressManager
    quiet(function() mgr.soilSystem:enumerateFields() end)
    quiet(function() mgr:buildFieldMap() end)
    T.ok("E0 [reached] main.lua built the manager and all three fields are tracked and mapped",
        mgr ~= nil and mgr.fieldById[OWNED] == FIELD7 and mgr.fieldById[MISSION] == FIELD9
        and mgr.fieldById[OTHER] == FIELD11 and CropStressModifier.harvestHookInstalled == true)
    T.ok("E0 the ownership helper is on the manager", type(mgr.isFarmlandPlayerOwned) == "function")
    T.eq("E0 the engine double stores unowned land as 0, not nil", MAPPING[MISSION], 0)
    T.ok("E0 the engine double: no mission field manager", g_currentMission.fieldManager == nil)
end)

group("H the ownership helper", function()
    local owned = mgr.isFarmlandPlayerOwned
    T.eq("H land owned by the local farm is player owned", owned(OWNED), true)
    T.eq("H land owned by another farm is player owned", owned(OTHER), true)
    T.eq("H land stored as no owner (0) is not player owned", owned(MISSION), false)
    T.eq("H land missing from the table is not player owned", owned(999), false)
    T.eq("H a nil id is not player owned", owned(nil), false)
end)

group("A the hourly stress: owned land shows a loss, mission land shows none", function()
    for _, id in ipairs({ OWNED, MISSION, OTHER }) do mgr.stressModifier:resetStress(id) end
    hour(0.15)
    -- maize, Ky 1.0: a 0.5 mm shortfall over the 100 mm floor is a loss of 0.005
    T.near("A land owned by the local farm loses 0.005", loss(OWNED), 0.005, 1e-9)
    T.near("A land owned by another farm loses the same, the rule does not read the local farm",
        loss(OTHER), 0.005, 1e-9)
    T.eq("A mission land stays at zero stress", stress(MISSION), 0)
    hour(0.15)
    T.near("A a second hour adds the same again on owned land", loss(OWNED), 0.010, 1e-9)
    T.eq("A mission land still zero after a second hour", stress(MISSION), 0)
    T.near("A ...but its sums run (decision 1): the same loss as owned land behind the gate",
        mgr.stressModifier:getDroughtLoss(MISSION), 0.010, 1e-9)
end)

group("B the manager's hourly tick, the call the game's update loop makes", function()
    mission.isMissionStarted = true
    for _, id in ipairs({ OWNED, MISSION, OTHER }) do
        quiet(function() mgr.soilSystem:setMoisture(id, 0.15) end)
    end
    -- The tick's real soil hour runs first; part B's amounts are then set as in partB().
    local soilHour = mgr.soilSystem.hourlyUpdate
    mgr.soilSystem.hourlyUpdate = function(self, ...)
        local r = soilHour(self, ...)
        partB()
        return r
    end
    local before = stress(OWNED)
    quiet(function() mgr:onHourlyTick(1) end)
    mgr.soilSystem.hourlyUpdate = soilHour
    T.ok("B the tick adds stress on owned land", stress(OWNED) > before,
        string.format("%.4f to %.4f", before, stress(OWNED)))
    T.eq("B the tick leaves mission land at zero", stress(MISSION), 0)
end)

group("C a harvest takes the cut on owned land and not on mission land", function()
    mgr.stressModifier.fieldStress[OWNED] = 0.5
    mgr.stressModifier.fieldStress[MISSION] = 0.5
    mgr.stressModifier.fieldStress[OTHER] = 0.5
    local keep = 100 * (1 - 0.5 * mgr.stressModifier:getMaxYieldLoss())
    T.near("C a harvest on land owned by the local farm takes the cut", harvestAt(100), keep, 1e-9)
    T.near("C a harvest on land owned by another farm takes the cut", harvestAt(900), keep, 1e-9)
    T.eq("C a harvest on mission land keeps the full area", harvestAt(500), 100)
end)

group("S land that stops being owned shows no loss; its sums run on (decision 1)", function()
    local sm = mgr.stressModifier
    local before = sm:getDroughtLoss(OWNED)
    T.ok("S [reached] the owned field carries a loss before the sale", before > 0, tostring(before))
    MAPPING[OWNED] = 0      -- the field is sold
    hour(0.15)
    T.eq("S the field shows no loss on the next hour", stress(OWNED), 0)
    T.eq("S the yield getter agrees: no cut on land nobody owns", mgr:getYieldKeepFactor(OWNED), 1.0)
    T.near("S the sums ran through the hour nobody owned it", sm:getDroughtLoss(OWNED), before + 0.005, 1e-9)
    MAPPING[OWNED] = 1      -- bought back, the same crop still standing
    hour(0.15)
    T.near("S bought back, the field shows the whole window's loss, not a restart from zero",
        loss(OWNED), before + 0.010, 1e-9)
end)
