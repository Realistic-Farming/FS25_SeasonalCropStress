--!load: src/WeatherIntegration.lua, src/SoilFineSnapshot.lua, src/CropStressModifier.lua, src/HUDOverlay.lua, src/CropConsultant.lua, src/NPCIntegration.lua, src/FinanceIntegration.lua, src/CoursePlayIntegration.lua, src/integrations/OptionScalingResolver.lua, src/ReleaseGate.lua, src/maps/CropStressValueMap.lua, src/SoilMoistureSystem.lua, src/SoilMoistureGround.lua, src/IrrigationManager.lua, src/RunoffSystem.lua, src/settings/CropStressSettings.lua, src/settings/CropStressSettingsPanel.lua, src/settings/SettingsHubBridge.lua, src/integrations/CropStressStateLedgerBridge.lua, src/integrations/CropStressNetworkSyncBridge.lua, src/integrations/CropStressMasterHUDBridge.lua, src/events/CropStressMoistureInitEvent.lua, src/events/CropStressHeatRequestEvent.lua, src/events/CropStressHeatResultEvent.lua, src/SaveLoadHandler.lua, src/gui/CsDialogLoader.lua, src/events/CropStressSettingsSyncEvent.lua, src/CropStressManager.lua, src/ui/CsPDAScreen.lua, src/ui/CsRfPdaGuest.lua, gui/CropConsultantDialog.lua, gui/IrrigationScheduleDialog.lua, tools/test/lua/maint165_main_world.lua, main.lua
-- SCS #257 land rule (R-87): mission and NPC land has no owning farm, so it
-- cannot be irrigated. It must not accrue drought stress and a harvest there
-- must not take the yield cut. Player-owned farmland is unchanged.
--
-- Every row enters through main.lua's real mission hooks. The engine double is
-- small and explicit: farmlandMapping is the authoritative ownership table, and
-- a field resolves its farmland through getFarmlandAtWorldPosition.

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
Utils.overwrittenFunction = Utils.overwrittenFunction or function(old, fn)
    return function(self, ...) return fn(self, old, ...) end
end

local MAIZE = 5
g_fruitTypeManager = { getFruitTypeByIndex = function(_, i)
    if i == MAIZE then return { name = "MAIZE" } end
    return nil
end }

local function fieldWith(id)
    return { farmland = { id = id }, posX = id * 100, posZ = id * 100,
             fieldState = { fruitTypeIndex = MAIZE, growthState = 4, isValid = true } }
end
local OWNED, MISSION = 7, 9
local FIELD7, FIELD9 = fieldWith(OWNED), fieldWith(MISSION)

g_fieldManager = { fields = { FIELD7, FIELD9 } }
g_farmlandManager = {
    -- Field 7 belongs to farm 1. Field 9 is a mission/NPC field with no farm.
    farmlandMapping = { [OWNED] = 1 },
    getFarmlandAtWorldPosition = function(_, x, _z)
        if x < 300 then return { id = OWNED } end
        return { id = MISSION }
    end,
    getFarmlandOwner = function(_, id)
        if id == OWNED then return 1 end
        return nil
    end,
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
mission.fieldManager = nil
g_server, g_client = { broadcastEvent = function() end }, nil

local mgr
local function harvestAt(x)
    local self = { spec_cutter = { workAreaParameters = { lastMultiplierArea = 0 } } }
    local added = Cutter.processCutterArea(self, { start = { x = x, z = 0 } }, 1)
    return self.spec_cutter.workAreaParameters.lastMultiplierArea, added
end

group("E0 entry", function()
    quiet(function() Mission00.load(mission) end)
    quiet(function() Mission00.loadMission00Finished(mission) end)
    quiet(function() Mission00.onStartMission(mission) end)
    mgr = mission.cropStressManager
    quiet(function() mgr.soilSystem:enumerateFields() end)
    quiet(function() mgr:buildFieldMap() end)
    T.ok("E0 main.lua built the manager and both fields are mapped",
        mgr ~= nil and mgr.fieldById[OWNED] == FIELD7 and mgr.fieldById[MISSION] == FIELD9)
    T.ok("E0 the ownership helper is on the manager", type(mgr.isFarmlandPlayerOwned) == "function")
end)

group("A owned land still accrues stress", function()
    mgr.stressModifier.fieldStress[OWNED], mgr.stressModifier.lastFruitTypeIndex[OWNED] = 0, nil
    quiet(function() mgr.stressModifier:processFieldStress(FIELD7, OWNED, 0.15, 1) end)
    T.ok("A an owned field with dry maize in its window gains stress",
        (mgr.stressModifier.fieldStress[OWNED] or 0) > 0)
end)

group("B mission land never accrues stress", function()
    mgr.stressModifier.fieldStress[MISSION], mgr.stressModifier.lastFruitTypeIndex[MISSION] = 0, nil
    quiet(function() mgr.stressModifier:processFieldStress(FIELD9, MISSION, 0.15, 1) end)
    T.eq("B the unowned field stays at zero stress", mgr.stressModifier.fieldStress[MISSION] or 0, 0)
end)

group("C mission land harvest takes no cut", function()
    mgr.stressModifier.fieldStress[MISSION] = 0.5
    local area = harvestAt(500)
    T.eq("C a harvest on unowned land keeps the full added area", area, 100)
end)

group("D owned land harvest still takes the cut", function()
    mgr.stressModifier.fieldStress[OWNED] = 0.5
    local area = harvestAt(100)
    T.ok("D a harvest on owned land loses 0.5 times the 0.30 cap", area < 100 and area >= 84)
end)
