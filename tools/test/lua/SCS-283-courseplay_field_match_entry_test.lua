--!load: src/WaterBalance.lua, src/WeatherIntegration.lua, src/SoilFineSnapshot.lua, src/CropStressModifier.lua, src/HUDOverlay.lua, src/CropConsultant.lua, src/NPCIntegration.lua, src/FinanceIntegration.lua, src/CoursePlayIntegration.lua, src/integrations/OptionScalingResolver.lua, src/ReleaseGate.lua, src/maps/CropStressValueMap.lua, src/SoilMoistureSystem.lua, src/SoilMoistureGround.lua, src/IrrigationManager.lua, src/RunoffSystem.lua, src/settings/CropStressSettings.lua, src/settings/CropStressSettingsPanel.lua, src/settings/SettingsHubBridge.lua, src/integrations/CropStressStateLedgerBridge.lua, src/integrations/CropStressNetworkSyncBridge.lua, src/integrations/CropStressMasterHUDBridge.lua, src/events/CropStressMoistureInitEvent.lua, src/events/CropStressHeatRequestEvent.lua, src/events/CropStressHeatResultEvent.lua, src/SaveLoadHandler.lua, src/gui/CsDialogLoader.lua, src/events/CropStressSettingsSyncEvent.lua, src/CropStressManager.lua, src/ui/CsRfPdaGuest.lua, gui/CropConsultantDialog.lua, gui/IrrigationScheduleDialog.lua, tools/test/lua/maint165_main_world.lua, main.lua
-- SCS-283: a Courseplay driver on a dry field shows in that field's alert.
--
-- THE ENGINE, as this bar doubles it:
--   * each mod runs in its own environment. Courseplay's g_Courseplay is a global of
--     Courseplay's environment, so it is NOT visible here. g_modIsLoaded is shared.
--   * the mission has no vehicle list of its own; it is mission.vehicleSystem.vehicles.
--   * a field is the farmland at a point; FSDensityMapUtil.getFieldDataAtWorldPosition
--     says whether the point is field ground (not a yard, a road or a meadow).
--
-- The alert rows go through main.lua's entry, the manager's hourly tick, the soil
-- system's own critical event and the consultant, and read what reached
-- g_currentMission:showBlinkingWarning.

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

-- ---- the map ------------------------------------------------------------------------
-- farmland 7: x 0 to 1000. farmland 9: x 1000 to 2000. Elsewhere: no farmland.
-- Field ground is z >= 0; z < 0 is the yard and the road (still on the farmland).
local FARMLAND7, FARMLAND9 = { id = 7, farmId = 1 }, { id = 9, farmId = 1 }
local function farmlandAt(x)
    if x >= 0 and x < 1000 then return FARMLAND7 end
    if x >= 1000 and x < 2000 then return FARMLAND9 end
    return nil
end
g_farmlandManager = {
    getFarmlandAtWorldPosition = function(_, x, _z) return farmlandAt(x) end,
    getFarmlandOwner = function(_, _id) return 1 end,
}
FSDensityMapUtil = FSDensityMapUtil or {}
FSDensityMapUtil.getFieldDataAtWorldPosition = function(_x, _y, z) return z >= 0, 0 end

-- The label point of field 7 is 40 m from the border, so a 75 m circle round it takes
-- in ground of farmland 9 and of the yard.
local FIELD7 = { farmland = FARMLAND7, posX = 960, posZ = 40,
                 getCenterOfFieldWorldPosition = function() return 500, 500 end }
local FIELD9 = { farmland = FARMLAND9, posX = 1500, posZ = 500,
                 getCenterOfFieldWorldPosition = function() return 1500, 500 end }
g_fieldManager = { fields = { FIELD7, FIELD9 } }
g_fruitTypeManager = { getFruitTypeByIndex = function() return { name = "MAIZE" } end }
-- Part D: a crop inside its drought window gets the stress-point alert of the water model
-- (Ks), not the moisture-band alert this bar is about. State 1 is outside every window.
local GROWTH_STATE = 1
FieldState = {}
FieldState.__index = FieldState
function FieldState.new() return setmetatable({ isValid = false, fruitTypeIndex = 0, growthState = 0 }, FieldState) end
function FieldState:update() self.isValid, self.fruitTypeIndex, self.growthState = true, 5, GROWTH_STATE end
g_vehicleTypeManager = { types = {} }
Cutter = { processCutterArea = function() return 0, 0 end }

-- ---- vehicles -----------------------------------------------------------------------
local NODES = {}
local realWT = getWorldTranslation
getWorldTranslation = function(n)
    local p = NODES[n]
    if p ~= nil then return p[1], 0, p[2] end
    if n == "broken" then error("deleted node") end
    return realWT(n)
end
local function at(x, z, active)
    local node = {}
    NODES[node] = { x, z }
    if active == nil then active = true end
    return { rootNode = node, getIsCpActive = function() return active end }
end

local mgr
local mission = g_currentMission
local warnings = {}
mission.showBlinkingWarning = function(_, text, _ms) warnings[#warnings + 1] = text end
mission.settingsHub = { registerModule = function() return true end }
mission.fieldManager = nil
mission.vehicles = nil
mission.vehicleSystem = { vehicles = {} }
mission.missionDynamicInfo = { isMultiplayer = false }
mission.environment = { currentDay = 1, currentMonotonicDay = 1, currentHour = 6, daysPerPeriod = 1 }
g_settingsHub = nil
g_Courseplay = nil                                   -- Courseplay's global: not visible here
g_modIsLoaded = { FS25_Courseplay = true }

local function fleet(list) mission.vehicleSystem.vehicles = list end
local function cp() return mgr.coursePlayIntegration end
local function refresh() quiet(function() cp():hourlyRefresh() end) end

-- One in-game hour on dry fields, through the manager's own tick. The cooldowns are
-- cleared so that each call raises the alert again.
local function dryHour(ids)
    warnings = {}
    quiet(function()
        local dry = {}
        for _, id in ipairs(ids) do dry[id] = true end
        for _, id in ipairs({ 7, 9 }) do mgr.soilSystem:setMoisture(id, dry[id] and 0.15 or 0.9) end
        mgr.soilSystem.criticalAlertCooldown = {}
        mgr.consultant.alertCooldowns = {}
        mgr:onHourlyTick(1)
    end)
end
local function countWith(pattern)
    local n = 0
    for _, w in ipairs(warnings) do if string.find(w, pattern, 1, true) then n = n + 1 end end
    return n
end
local function has(text)
    for _, w in ipairs(warnings) do if w == text then return true end end
    return false
end
local function dump() return table.concat(warnings, " | ") end

group("E0 entry", function()
    g_server, g_client = { broadcastEvent = function() end }, nil
    quiet(function() Mission00.load(mission) end)
    quiet(function() Mission00.loadMission00Finished(mission) end)
    quiet(function() Mission00.onStartMission(mission) end)
    mgr = mission.cropStressManager
    mission.isMissionStarted = true
    quiet(function() mgr.soilSystem:enumerateFields() end)
    quiet(function() mgr:buildFieldMap() end)
    T.ok("E0 [reached] fields 7 and 9 are tracked and mapped",
        mgr.soilSystem.fieldData[7] ~= nil and mgr.soilSystem.fieldData[9] ~= nil and mgr.fieldById[7] == FIELD7)
    T.ok("E0 Courseplay is found although g_Courseplay is not visible", cp():isActive() == true)
end)

group("A283 the alert names the Courseplay drivers on the field", function()
    fleet({ at(500, 500) })
    dryHour({ 7 })
    T.eq("A283 [reached] one critical alert for field 7", countWith("cs_alert_critical"), 1)
    T.ok("A283 one driver 650 m from the label point shows with the alert",
        has("CoursePlay: 1 vehicle on this field (#7)"), dump())

    fleet({ at(500, 500), at(100, 100) })
    dryHour({ 7 })
    T.ok("A283 two drivers", has("CoursePlay: 2 vehicles on this field (#7)"), dump())

    -- The HUD merges warnings with equal text, so each field needs its own line.
    fleet({ at(500, 500), at(1500, 500) })
    dryHour({ 7, 9 })
    T.ok("A283 two fields, one driver each: field 7 has its line", has("CoursePlay: 1 vehicle on this field (#7)"), dump())
    T.ok("A283 two fields, one driver each: field 9 has its own", has("CoursePlay: 1 vehicle on this field (#9)"), dump())

    fleet({})
    dryHour({ 7 })
    T.eq("A283 [reached] the alert still shows", countWith("cs_alert_critical"), 1)
    T.eq("A283 no driver, no Courseplay line", countWith("CoursePlay"), 0)

    g_i18n.getText = function(_, key)
        if key == "cs_cp_vehicle_on_field" then return "%d Fahrzeug hier" end
        if key == "cs_cp_vehicles_on_field" then return "%d Fahrzeuge hier" end
        return key
    end
    fleet({ at(500, 500) })
    dryHour({ 7 })
    T.ok("A283 the translated line carries the field number too", has("1 Fahrzeug hier (#7)"), dump())
    g_i18n.getText = function(_, key) return key end
end)

group("B283 which vehicles count", function()
    fleet({ at(1010, 40) })                          -- 50 m from field 7's label, on farmland 9
    refresh()
    T.eq("B283 a driver over the border is not on field 7", cp():getVehiclesOnField(7), 0)
    T.eq("B283 it is on field 9", cp():getVehiclesOnField(9), 1)

    fleet({ at(960, -20) })                          -- 60 m from the label, in the yard
    refresh()
    T.eq("B283 a driver in the yard is not working the field", cp():getVehiclesOnField(7), 0)
    T.eq("B283 but it is an active driver", cp():getActiveVehicleCount(), 1)

    fleet({ at(3000, 40) })
    refresh()
    T.eq("B283 no farmland: no field", next(cp().vehiclesPerField), nil)

    local broken = { rootNode = "broken", getIsCpActive = function() return true end }
    local thrower = at(500, 500)
    thrower.getIsCpActive = function() error("cp error") end
    local nilAnswer = at(500, 500)
    nilAnswer.getIsCpActive = function() return nil end   -- CP's `a and b and c` can answer nil
    fleet({ broken, thrower, nilAnswer, at(500, 500, false), { rootNode = {} },
            { getIsCpActive = function() return true end }, at(500, 500) })
    refresh()
    T.eq("B283 idle, failing, nodeless and plain vehicles do not break the count", cp():getVehiclesOnField(7), 1)

    fleet({ at(500, 500) })
    refresh()
    refresh()
    T.eq("B283 a second hour does not add the same driver again", cp():getVehiclesOnField(7), 1)
    mission.vehicleSystem = nil
    refresh()
    T.eq("B283 no vehicle system: nothing counted, no error", cp():getActiveVehicleCount(), 0)
    mission.vehicleSystem = { vehicles = {} }
end)

group("C283 without Courseplay", function()
    for _, loaded in ipairs({ {}, false }) do
        g_modIsLoaded = loaded or nil
        local c = CoursePlayIntegration.new(mgr)
        mgr.coursePlayIntegration = c
        quiet(function() mgr:detectOptionalMods() end)
        quiet(function() c:initialize() end)
        fleet({ at(500, 500) })
        dryHour({ 7 })
        T.eq("C283 [reached] the alert shows", countWith("cs_alert_critical"), 1)
        T.ok("C283 Courseplay not loaded: not active, no line",
            c:isActive() == false and countWith("CoursePlay") == 0, dump())
    end
end)

getWorldTranslation = realWT
g_server, g_client, g_fruitTypeManager, FieldState, g_modIsLoaded = nil, nil, nil, nil, nil
