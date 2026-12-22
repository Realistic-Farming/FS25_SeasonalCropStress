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
-- field row, which is what the PDA page calls. Every pivot is put in the world through
-- IrrigationManager:registerIrrigationSystem, as the game does, so its schedule is the one the game gives it
-- (from the placeable's defaults) and its coverage is worked out from the field positions. Field 7 sits at the
-- first pivot; field 6 sits far away, so a patch of fields 6 and 7 has its lead field (6) uncovered.
--
--   E0  [reached] main.lua built the manager and both fields are tracked
--   A   idle pivot with a schedule: the Status line shows the hours and the days, not "no schedule"
--   B   the facade read is unchanged: getIrrigationSchedule still answers nil for the idle system
--   C   defensive branch only: a covering system whose schedule is nil (the game never builds one, as
--       registration always sets a schedule and nothing clears it) still reads "Covered - no schedule"
--   D   an active pivot still shows its hours (the old path)
--   F   merged patch of fields 6 and 7, pivot over 7 only (the lead field is not covered): the hours show
--   G   two idle pivots over one field, registered highest id first: the lowest id's hours show
--   H   an idle pivot and an active pivot, both over the patch member only: the active one's hours show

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

g_fieldManager = { fields = {
    { farmland = { id = 7 }, posX = 100, posZ = 100 },
    { farmland = { id = 6 }, posX = 5000, posZ = 5000 },
} }
g_farmlandManager = {
    getFarmlandAtWorldPosition = function(_, x, _z) return { id = (x ~= nil and x > 1000) and 6 or 7 } end,
    getFarmlandOwner = function(_, _id) return 1 end,
}
g_vehicleTypeManager = { types = {} }
Cutter = { processCutterArea = function() return 10, 10 end }

local mgr
local mission = g_currentMission
g_settingsHub = nil
mission.settingsHub = { registerModule = function() return true end }
local SERVER = { broadcastEvent = function() end }

local ALL_DAYS = { true, true, true, true, true, true, true }

-- Put a pivot in the world through the game's own registration. at is the field it sits on (7 at the first
-- field, 6 at the far one); opts are placeable fields (the default window registration copies into the system).
-- A registered system starts idle, with the placeable's default schedule (6-10, Monday to Friday, unless given).
local function pivot(id, at, opts)
    local x = (at == 6) and 5000 or 100
    local p = { id = id, irrigationType = "pivot", ownerFarmId = 1, radius = 200, posX = x, posZ = x,
                getUniqueId = function() return id end }
    for k, v in pairs(opts or {}) do p[k] = v end
    quiet(function() mgr.irrigationManager:registerIrrigationSystem(p) end)
    return mgr.irrigationManager.systems[id]
end
local function clearPivots() mgr.irrigationManager.systems = {} end

-- Read the Status line the guest paints for the selected field (the patch lead) and its member fields.
local function statusLine(fieldId, members)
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
    g_inGameMenu = { menuRealisticFarming = { csSelectedFieldId = fieldId,
        csFieldData = { { fieldId = fieldId, memberFieldIds = members, cropName = "-", statusText = "OK" } } } }
    local ok, err = pcall(quiet, function() CsRfPdaGuest.onShow(container, true) end)
    g_inGameMenu = saved
    if not ok then return "error " .. tostring(err) end
    return tostring(texts.csDetailStatus)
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
    clearPivots()
    local s = pivot(1, 7)
    local line = statusLine(7, { 7 })
    T.ok("A the pivot registered idle, with the game's own schedule", s.isActive == false and type(s.schedule) == "table")
    T.ok("A the Status line shows the standing hours", line:find("Sched 6-10", 1, true) ~= nil, line)
    T.ok("A and the days", line:find("weekdays", 1, true) ~= nil, line)
    T.ok("A and not 'no schedule'", line:find("no schedule", 1, true) == nil, line)
    T.ok("A the rate reads off, as the idle pivot is not watering", line:find("Rate off", 1, true) ~= nil, line)
end)

group("B facade read unchanged", function()
    clearPivots()
    pivot(1, 7)
    T.eq("B getIrrigationSchedule still answers nil for an idle system", mgr:getIrrigationSchedule(7), nil)
end)

group("C defensive branch: no schedule table", function()
    -- The game never builds this (registration always sets a schedule and nothing clears it); the row pins
    -- the guard against a system record that carries none.
    clearPivots()
    pivot(1, 7).schedule = nil
    local line = statusLine(7, { 7 })
    T.ok("C a covering system with no schedule still reads Covered - no schedule",
        line:find("Covered - no schedule", 1, true) ~= nil, line)
end)

group("D active pivot", function()
    clearPivots()
    pivot(1, 7).isActive = true
    local line = statusLine(7, { 7 })
    T.ok("D an active pivot still shows its hours", line:find("Sched 6-10", 1, true) ~= nil, line)
end)

group("F merged patch, pivot over a member and not the lead", function()
    -- Fields 6 and 7 are one patch led by 6; the idle pivot sits over 7 only. The lead field has no covering
    -- system, so the facade answers nil for it and the clause must read the member's pivot.
    clearPivots()
    pivot(1, 7)
    local line = statusLine(6, { 6, 7 })
    T.ok("F the Status line shows the member pivot's hours", line:find("Sched 6-10", 1, true) ~= nil, line)
    T.ok("F and the days", line:find("weekdays", 1, true) ~= nil, line)
    T.ok("F and not 'no schedule'", line:find("no schedule", 1, true) == nil, line)
    T.ok("F and the patch is covered", line:find("No coverage", 1, true) == nil, line)
end)

group("G two idle pivots over one field", function()
    -- Registered highest id first, so a clause that skips the id order reads the id 2 window.
    clearPivots()
    pivot(2, 7, { defaultStartHour = 20, defaultEndHour = 23, defaultActiveDays = ALL_DAYS })
    pivot(1, 7)
    local line = statusLine(7, { 7 })
    T.ok("G the lowest id's hours show", line:find("Sched 6-10", 1, true) ~= nil, line)
    T.ok("G and not the other pivot's", line:find("Sched 20-23", 1, true) == nil, line)
end)

group("H an idle and an active pivot over the patch member", function()
    -- The clause reads the active pivot, not the idle lower id: the rate on the same line is the active one's.
    clearPivots()
    pivot(1, 7)
    pivot(2, 7, { defaultStartHour = 20, defaultEndHour = 23, defaultActiveDays = ALL_DAYS }).isActive = true
    local line = statusLine(6, { 6, 7 })
    T.ok("H the active pivot's hours show", line:find("Sched 20-23", 1, true) ~= nil, line)
    T.ok("H and its days", line:find("daily", 1, true) ~= nil, line)
    T.ok("H and not the idle pivot's", line:find("Sched 6-10", 1, true) == nil, line)
end)

g_server, g_client = nil, nil
