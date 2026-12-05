--!load: src/WeatherIntegration.lua, src/SoilFineSnapshot.lua, src/CropStressModifier.lua, src/HUDOverlay.lua, src/CropConsultant.lua, src/NPCIntegration.lua, src/FinanceIntegration.lua, src/CoursePlayIntegration.lua, src/integrations/OptionScalingResolver.lua, src/ReleaseGate.lua, src/maps/CropStressValueMap.lua, src/SoilMoistureSystem.lua, src/SoilMoistureGround.lua, src/IrrigationManager.lua, src/RunoffSystem.lua, src/settings/CropStressSettings.lua, src/settings/CropStressSettingsPanel.lua, src/settings/SettingsHubBridge.lua, src/integrations/CropStressStateLedgerBridge.lua, src/integrations/CropStressNetworkSyncBridge.lua, src/integrations/CropStressMasterHUDBridge.lua, src/events/CropStressMoistureInitEvent.lua, src/events/CropStressHeatRequestEvent.lua, src/events/CropStressHeatResultEvent.lua, src/SaveLoadHandler.lua, src/gui/CsDialogLoader.lua, src/events/CropStressSettingsSyncEvent.lua, src/CropStressManager.lua, src/ui/CsRfPdaGuest.lua, gui/CropConsultantDialog.lua, gui/IrrigationScheduleDialog.lua, tools/test/lua/maint165_main_world.lua, main.lua
-- SCS-254: the hourly stress runs in FS25, and the field lookups find fields.
--
-- THE ENGINE, as an in-game probe found it (FS25 1.25.1.0): g_currentMission.fieldManager
-- is nil. The field manager is the global g_fieldManager, and g_fieldManager.fields is
-- the field list. Here the mission has no fieldManager.
--
-- A field's crop is set on field.fieldState and on the ground at field.posX/posZ
-- together, as on a field the engine has just refreshed (an unowned field each growth
-- period, an owned field after a load or a field update task). So this bar holds
-- whichever of the two the mod reads. It does NOT show an owned field whose held state
-- has gone stale: there this change alone judges the wrong crop. That is #256, a
-- separate change with its own bar.
--
-- Every row goes through main.lua's real entry (Mission00.load and friends). The stress
-- rows go through the manager's hourly tick and the stress modifier's hourly update, and
-- the harvest row through the Cutter.processCutterArea that onStartMission wrapped.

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

local MAIZE, SOY = 5, 7
local FRUITS = { [MAIZE] = { name = "MAIZE" }, [SOY] = { name = "SOYBEAN" } }
g_fruitTypeManager = { getFruitTypeByIndex = function(_, i) return FRUITS[i] end }

local function setCrop(field, fti, gs)
    GROUND[key(field.posX, field.posZ)] = { fti = fti, gs = gs }
    field.fieldState = { fruitTypeIndex = fti, growthState = gs, isValid = true }
end

-- Field 7: tracked and mapped. Field 9: in the engine's list but not in the manager's
-- map, so only the fallback scan can find it. Field 10: the same, a second one, so a
-- scan that takes the first field fails.
local FIELD7 = { farmland = { id = 7 }, posX = 100, posZ = 100,
                 getCenterOfFieldWorldPosition = function() return 150, 150 end }
local FIELD9 = { farmland = { id = 9 }, posX = 500, posZ = 500,
                 getCenterOfFieldWorldPosition = function() return 550, 550 end }
local FIELD10 = { farmland = { id = 10 }, posX = 900, posZ = 900,
                  getCenterOfFieldWorldPosition = function() return 950, 950 end }
setCrop(FIELD7, MAIZE, 4)
setCrop(FIELD9, SOY, 3)
setCrop(FIELD10, MAIZE, 3)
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

local function stress7() return mgr.stressModifier.fieldStress[7] or 0 end
local function hour(moisture)
    quiet(function() mgr.soilSystem:setMoisture(7, moisture) end)
    quiet(function() mgr.stressModifier:hourlyUpdate(1) end)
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
    T.ok("E0 the engine double: no mission field manager", g_currentMission.fieldManager == nil)
end)

group("A254 the hourly stress runs in FS25", function()
    mgr.stressModifier.fieldStress[7] = 0
    T.eq("A254 before any stress a cut yields in full", cut(), 10)
    hour(0.15)
    -- maize: 0.006 per hour * (0.40 - 0.15) / 0.40 = 0.00375, divided by the drought
    -- availability at 0.15 (0.5 + 0.5 * 0.15 / 0.30 = 0.75, no Soil): 0.005
    T.near("A254 one hour on dry maize in its window, no mission field manager: stress 0.005", stress7(), 0.005, 1e-9)
    hour(0.15)
    T.near("A254 a second hour adds the same again", stress7(), 0.010, 1e-9)

    -- The manager's hourly tick, the call the game's update loop makes.
    mission.isMissionStarted = true
    quiet(function() mgr.soilSystem:setMoisture(7, 0.15) end)
    local before = stress7()
    quiet(function() mgr:onHourlyTick(1) end)
    T.ok("A254 the manager's hourly tick adds stress", stress7() > before, string.format("%.4f to %.4f", before, stress7()))

    for _ = 1, 20 do hour(0.15) end
    local s = stress7()
    -- keep factor 1 - stress * 0.30
    T.near("A254 the harvest then takes the yield cut for that stress", cut(), 10 * (1 - s * mgr.stressModifier:getMaxYieldLoss()), 1e-9)
    T.ok("A254 and the cut is below the full 10", s > 0.1 and cut() < 10, tostring(s))
end)

group("F254 field lookups use g_fieldManager", function()
    g_fieldManager.fields[2], g_fieldManager.fields[3] = FIELD9, FIELD10
    local dlg = setmetatable({}, { __index = CropConsultantDialog })
    local idlg = setmetatable({}, { __index = IrrigationScheduleDialog })
    for _, want in ipairs({ FIELD9, FIELD10 }) do
        local id = want.farmland.id
        T.ok("F254 consultant finds field " .. id .. ", which is not in the map", mgr.consultant:getFieldObject(id) == want)
        T.ok("F254 consultant dialog finds field " .. id, dlg:getFieldObject(id) == want)
        T.ok("F254 irrigation dialog finds field " .. id, idlg:getFieldObject(id) == want)
    end
    T.ok("F254 a field id that no field has is not found", mgr.consultant:getFieldObject(11) == nil
        and dlg:getFieldObject(11) == nil and idlg:getFieldObject(11) == nil)
    T.eq("F254 the consultant names the crop of a field it found by the scan", mgr.consultant:getCropName(9), "Soybean")
    T.eq("F254 the consultant dialog names it", dlg:getCropName(9), "Soybean")
    T.eq("F254 the irrigation dialog names it", idlg:getCropName(9), "Soybean")
    g_fieldManager.fields[2], g_fieldManager.fields[3] = nil, nil

    -- The vehicle list here is the test's own. In game, hourlyRefresh reads
    -- g_currentMission.vehicles first, which a probe found nil in FS25 1.25.1.0, so the
    -- match is not reached there. That read is not changed by this fix; this row covers
    -- only the field list.
    local cp = CoursePlayIntegration.new(mgr)
    cp.cpActive, cp.isInitialized = true, true
    local node = {}
    local realWT = getWorldTranslation
    getWorldTranslation = function(n) if n == node then return 110, 0, 95 end return realWT(n) end
    mission.vehicles = { { rootNode = node, getIsCpActive = function() return true end } }
    quiet(function() cp:hourlyRefresh() end)
    getWorldTranslation = realWT
    mission.vehicles = nil
    T.eq("F254 Courseplay: a CP vehicle on field 7 is counted on field 7", cp:getVehiclesOnField(7), 1)
end)

g_server, g_client, g_fruitTypeManager, FieldState = nil, nil, nil, nil
