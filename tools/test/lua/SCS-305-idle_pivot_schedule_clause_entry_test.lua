--!load: src/WaterBalance.lua, src/WeatherIntegration.lua, src/SoilFineSnapshot.lua, src/CropStressModifier.lua, src/HUDOverlay.lua, src/CropConsultant.lua, src/NPCIntegration.lua, src/FinanceIntegration.lua, src/integrations/OptionScalingResolver.lua, src/ReleaseGate.lua, src/maps/CropStressValueMap.lua, src/SoilMoistureSystem.lua, src/SoilMoistureGround.lua, src/IrrigationManager.lua, src/RunoffSystem.lua, src/settings/CropStressSettings.lua, src/settings/CropStressSettingsPanel.lua, src/settings/SettingsHubBridge.lua, src/integrations/CropStressStateLedgerBridge.lua, src/integrations/CropStressNetworkSyncBridge.lua, src/integrations/CropStressMasterHUDBridge.lua, src/events/CropStressMoistureInitEvent.lua, src/events/CropStressHeatRequestEvent.lua, src/events/CropStressHeatResultEvent.lua, src/SaveLoadHandler.lua, src/gui/CsDialogLoader.lua, src/events/CropStressSettingsSyncEvent.lua, src/CropStressManager.lua, src/ui/CsRfPdaGuest.lua, tools/test/lua/maint165_main_world.lua, main.lua
-- SCS #305: the Esc field row says "Covered - no schedule" for a pivot that is idle but has a standing schedule.
--
-- WHY. buildScheduleRateClause (the Schedule - Rate part of the field row's Status line) read the schedule
-- through CropStressManager:getIrrigationSchedule, which answers nil unless the system is running (the
-- facade read contract, pinned by facade_readapi_test.lua). So a pivot that was switched off between its
-- windows showed "Covered - no schedule" while the PIVOT card beside it showed the same pivot's hours. The
-- clause now falls back to the covering system's own schedule; the facade read is unchanged.
--
-- THE ENTRY-POINT BAR. main.lua itself runs (maint165_main_world.lua), then the guest's own onShow paints the
-- field row, which is what the PDA page calls. Field 7 is covered by one pivot.
--
--   E0  [reached] main.lua built the manager and the field is tracked
--   A   idle pivot with a schedule: the Status line shows the hours and the days, not "no schedule"
--   B   the facade read is unchanged: getIrrigationSchedule still answers nil for the idle system
--   C   a covering system with no schedule at all still reads "Covered - no schedule"
--   D   an active pivot still shows its hours (the old path)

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

g_fieldManager = { fields = { { farmland = { id = 7 }, posX = 100, posZ = 100 } } }
g_farmlandManager = {
    getFarmlandAtWorldPosition = function(_, _x, _z) return { id = 7 } end,
    getFarmlandOwner = function(_, _id) return 1 end,
}
g_vehicleTypeManager = { types = {} }
Cutter = { processCutterArea = function() return 10, 10 end }

local mgr
local mission = g_currentMission
g_settingsHub = nil
mission.settingsHub = { registerModule = function() return true end }
local SERVER = { broadcastEvent = function() end }

local WEEKDAYS = { true, true, true, true, true, false, false }

-- Put exactly one system over field 7 and read the Status line the guest paints for it.
local function statusLine(sys)
    mgr.irrigationManager.systems = { [1] = sys }
    local texts = {}
    local function element(id)
        return { setText = function(_, t) texts[id] = t end, setVisible = function() end,
                 setTextColor = function() end, setDisabled = function() end }
    end
    local container = { getDescendantById = function(_, id)
        if id == "csDetailStatus" or id == "csDetailField" then return element(id) end
        return nil
    end }
    local saved = g_inGameMenu
    g_inGameMenu = { menuRealisticFarming = { csSelectedFieldId = 7,
        csFieldData = { { fieldId = 7, memberFieldIds = { 7 }, cropName = "-", statusText = "OK" } } } }
    local ok, err = pcall(quiet, function() CsRfPdaGuest.onShow(container, true) end)
    g_inGameMenu = saved
    if not ok then return "error " .. tostring(err) end
    return tostring(texts.csDetailStatus)
end

local function system(isActive, schedule)
    return { id = 1, type = "pivot", isActive = isActive, coveredFields = { 7 }, schedule = schedule,
             waterSourceId = 1, pressureMultiplier = 1.0, flowRatePerHour = 1, effectiveRatePerField = {} }
end

group("E0 entry", function()
    g_server, g_client = SERVER, nil
    quiet(function() Mission00.load(mission) end)
    quiet(function() Mission00.loadMission00Finished(mission) end)
    quiet(function() Mission00.onStartMission(mission) end)
    mgr = mission.cropStressManager
    quiet(function() mgr.soilSystem:enumerateFields() end)
    T.ok("E0 [reached] main.lua built the manager and the store tracks field 7",
        mgr ~= nil and mgr.soilSystem.fieldData[7] ~= nil)
end)

group("A idle pivot with a schedule", function()
    local line = statusLine(system(false, { startHour = 6, endHour = 10, activeDays = WEEKDAYS }))
    T.ok("A the Status line shows the standing hours", line:find("Sched 6-10", 1, true) ~= nil, line)
    T.ok("A and the days", line:find("weekdays", 1, true) ~= nil, line)
    T.ok("A and not 'no schedule'", line:find("no schedule", 1, true) == nil, line)
    T.ok("A the rate reads off, as the idle pivot is not watering", line:find("Rate off", 1, true) ~= nil, line)
end)

group("B facade read unchanged", function()
    mgr.irrigationManager.systems = { [1] = system(false, { startHour = 6, endHour = 10, activeDays = WEEKDAYS }) }
    T.eq("B getIrrigationSchedule still answers nil for an idle system", mgr:getIrrigationSchedule(7), nil)
end)

group("C no schedule at all", function()
    local line = statusLine(system(false, nil))
    T.ok("C a covering system with no schedule still reads Covered - no schedule",
        line:find("Covered - no schedule", 1, true) ~= nil, line)
end)

group("D active pivot", function()
    local line = statusLine(system(true, { startHour = 6, endHour = 10, activeDays = WEEKDAYS }))
    T.ok("D an active pivot still shows its hours", line:find("Sched 6-10", 1, true) ~= nil, line)
end)

g_server, g_client = nil, nil
