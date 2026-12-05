--!load: src/WeatherIntegration.lua, src/SoilFineSnapshot.lua, src/CropStressModifier.lua, src/HUDOverlay.lua, src/CropConsultant.lua, src/NPCIntegration.lua, src/FinanceIntegration.lua, src/CoursePlayIntegration.lua, src/integrations/OptionScalingResolver.lua, src/ReleaseGate.lua, src/maps/CropStressValueMap.lua, src/SoilMoistureSystem.lua, src/SoilMoistureGround.lua, src/IrrigationManager.lua, src/RunoffSystem.lua, src/settings/CropStressSettings.lua, src/settings/CropStressSettingsPanel.lua, src/settings/SettingsHubBridge.lua, src/integrations/CropStressStateLedgerBridge.lua, src/integrations/CropStressNetworkSyncBridge.lua, src/integrations/CropStressMasterHUDBridge.lua, src/events/CropStressMoistureInitEvent.lua, src/events/CropStressHeatRequestEvent.lua, src/events/CropStressHeatResultEvent.lua, src/SaveLoadHandler.lua, src/gui/CsDialogLoader.lua, src/events/CropStressSettingsSyncEvent.lua, src/CropStressManager.lua, src/ui/CsPDAScreen.lua, src/ui/CsRfPdaGuest.lua, gui/CropConsultantDialog.lua, gui/IrrigationScheduleDialog.lua, tools/test/lua/maint165_main_world.lua, main.lua
-- SCS #257 carryover rule (R-88): a harvest or a later cut takes the crop back
-- to an earlier growth state, and the stress of the cut crop must not carry into
-- the regrowth. The reset happens in the hourly accrual, not in the cutter hook,
-- because one harvest makes many cutter passes and only the first would be cut.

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

group("B harvest cutback resets the stress", function()
    local before = stress()
    T.ok("B the field carried stress before the cut", before > 0)
    STATE.growthState = 2
    hour(0.15)
    T.eq("B stage went back from 5 to 2: stress is zero", stress(), 0)
    T.eq("B the current growth state is remembered", mgr.stressModifier.lastGrowthState[7], 2)
end)

group("C later cuts reset again", function()
    STATE.growthState = 4
    hour(0.15)
    T.ok("C a later dry hour back in the window gains stress again", stress() > 0)
    STATE.growthState = 2
    hour(0.15)
    T.eq("C a second cutback from 4 to 2 resets again", stress(), 0)
end)

group("D bare ground clears the remembered stage", function()
    STATE.growthState = 5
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
