--!load: src/WeatherIntegration.lua, src/SoilFineSnapshot.lua, src/CropStressModifier.lua, src/HUDOverlay.lua, src/CropConsultant.lua, src/NPCIntegration.lua, src/FinanceIntegration.lua, src/CoursePlayIntegration.lua, src/integrations/OptionScalingResolver.lua, src/ReleaseGate.lua, src/maps/CropStressValueMap.lua, src/SoilMoistureSystem.lua, src/SoilMoistureGround.lua, src/IrrigationManager.lua, src/RunoffSystem.lua, src/settings/CropStressSettings.lua, src/settings/CropStressSettingsPanel.lua, src/settings/SettingsHubBridge.lua, src/integrations/CropStressStateLedgerBridge.lua, src/integrations/CropStressNetworkSyncBridge.lua, src/integrations/CropStressMasterHUDBridge.lua, src/events/CropStressMoistureInitEvent.lua, src/events/CropStressHeatRequestEvent.lua, src/events/CropStressHeatResultEvent.lua, src/SaveLoadHandler.lua, src/gui/CsDialogLoader.lua, src/events/CropStressSettingsSyncEvent.lua, src/CropStressManager.lua, src/ui/CsPDAScreen.lua, src/ui/CsRfPdaGuest.lua, gui/CropConsultantDialog.lua, gui/IrrigationScheduleDialog.lua, tools/test/lua/maint165_main_world.lua, main.lua
-- SCS #257 carryover rule (R-88). The engine's cut states sit ABOVE the growing
-- states (maize: growing 1 to 7, withered 8, cut 9 and 10; grass: growing 1 to 4,
-- cut 5), so a harvest raises the growth state and never lowers it. The stress of
-- the cut crop therefore has to stay through the harvest: the hourly accrual reads
-- one point of the field, and every cutter pass of one harvest must see the same
-- stress. It clears when the next crop is sown or the regrowth starts, which IS a
-- lower growth state, and when the field goes bare. The reset lives in the hourly
-- accrual, not in the cutter hook, because one harvest makes many cutter passes.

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

local MAIZE, GRASS = 5, 6
g_fruitTypeManager = { getFruitTypeByIndex = function(_, i)
    if i == MAIZE then return { name = "MAIZE" } end
    if i == GRASS then return { name = "GRASS" } end
    return nil
end }

local STATE = { fruitTypeIndex = MAIZE, growthState = 5, isValid = true }
local FIELD = { farmland = { id = 7 }, posX = 100, posZ = 100, fieldState = STATE }
g_fieldManager = { fields = { FIELD } }
g_farmlandManager = {
    getFarmlandAtWorldPosition = function(_, _x, _z) return { id = 7 } end,
    getFarmlandOwner = function(_, _id) return 1 end,
}
g_vehicleTypeManager = { types = {} }
Cutter = { processCutterArea = function() return 0, 0 end }

local mission = g_currentMission
mission.settingsHub = { registerModule = function() return true end }
mission.fieldManager = nil
g_server, g_client = { broadcastEvent = function() end }, nil

local mgr
local function hour(moisture)
    quiet(function() mgr.stressModifier:processFieldStress(FIELD, 7, moisture, 1) end)
end
local function stress() return mgr.stressModifier.fieldStress[7] or 0 end

group("E0 entry", function()
    quiet(function() Mission00.load(mission) end)
    quiet(function() Mission00.loadMission00Finished(mission) end)
    quiet(function() Mission00.onStartMission(mission) end)
    mgr = mission.cropStressManager
    quiet(function() mgr.soilSystem:enumerateFields() end)
    quiet(function() mgr:buildFieldMap() end)
    T.ok("E0 main.lua built the manager and the field is mapped", mgr ~= nil and mgr.fieldById[7] == FIELD)
end)

group("A stress keeps building within one crop", function()
    mgr.stressModifier:resetStress(7)
    STATE.growthState = 5
    hour(0.15)
    local first = stress()
    T.ok("A one dry hour in the maize window gains stress", first > 0)
    hour(0.15)
    T.ok("A a second hour at the same stage adds more, no reset", stress() > first)
end)

group("B arable harvest keeps the stress until the stubble is sown again", function()
    mgr.stressModifier:resetStress(7)
    STATE.fruitTypeIndex, STATE.growthState = MAIZE, 5
    hour(0.15)
    hour(0.15)
    local carried = stress()
    T.ok("B the field carries stress at harvest time", carried > 0)
    STATE.growthState = 7
    hour(0.15)
    STATE.growthState = 10
    hour(0.15)
    T.eq("B the cut state (10, above the growing states) keeps the stress for the rest of the harvest",
        stress(), carried)
    STATE.growthState = 1
    hour(0.15)
    T.eq("B the same crop sown again on the stubble starts from zero", stress(), 0)
    T.eq("B the new growth state is remembered", mgr.stressModifier.lastGrowthState[7], 1)
end)

group("C forage cut keeps the stress until the regrowth starts", function()
    mgr.stressModifier:resetStress(7)
    STATE.fruitTypeIndex, STATE.growthState = GRASS, 3
    hour(0.15)
    local carried = stress()
    T.ok("C grass in its window gains stress", carried > 0)
    STATE.growthState = 4
    hour(0.15)
    STATE.growthState = 5
    hour(0.15)
    T.eq("C the cut state (5) keeps the stress for the rest of the cut", stress(), carried)
    STATE.growthState = 2
    hour(0.9)
    T.eq("C the regrowth restarting at state 2 clears the stress", stress(), 0)
    hour(0.15)
    T.ok("C a dry hour after the regrowth builds from zero, not from the carried value",
        stress() > 0 and stress() < carried * 1.5)
end)

group("D bare ground clears the remembered stage", function()
    STATE.fruitTypeIndex, STATE.growthState = MAIZE, 5
    hour(0.15)
    T.ok("D a fresh crop gains stress", stress() > 0)
    STATE.fruitTypeIndex = 0
    hour(0.15)
    T.eq("D no crop resets stress", stress(), 0)
    T.eq("D no crop also clears the remembered stage", mgr.stressModifier.lastGrowthState[7], nil)
    STATE.fruitTypeIndex = MAIZE
    hour(0.15)
    T.ok("D the next crop starts from zero without a false cutback reset", stress() > 0)
end)

group("E explicit reset clears the stage", function()
    mgr.stressModifier:resetStress(7)
    T.eq("E resetStress clears growth state memory", mgr.stressModifier.lastGrowthState[7], nil)
end)
