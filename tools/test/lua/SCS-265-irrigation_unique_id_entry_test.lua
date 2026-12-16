--!load: src/WaterBalance.lua, src/WeatherIntegration.lua, src/SoilFineSnapshot.lua, src/CropStressModifier.lua, src/HUDOverlay.lua, src/CropConsultant.lua, src/NPCIntegration.lua, src/FinanceIntegration.lua, src/CoursePlayIntegration.lua, src/integrations/OptionScalingResolver.lua, src/ReleaseGate.lua, src/maps/CropStressValueMap.lua, src/SoilMoistureSystem.lua, src/SoilMoistureGround.lua, src/IrrigationManager.lua, src/RunoffSystem.lua, src/settings/CropStressSettings.lua, src/settings/CropStressSettingsPanel.lua, src/settings/SettingsHubBridge.lua, src/integrations/CropStressStateLedgerBridge.lua, src/integrations/CropStressNetworkSyncBridge.lua, src/integrations/CropStressMasterHUDBridge.lua, src/events/CropStressMoistureInitEvent.lua, src/events/CropStressHeatRequestEvent.lua, src/events/CropStressHeatResultEvent.lua, src/SaveLoadHandler.lua, src/gui/CsDialogLoader.lua, src/events/CropStressSettingsSyncEvent.lua, src/CropStressManager.lua, src/ui/CsRfPdaGuest.lua, gui/CropConsultantDialog.lua, gui/IrrigationScheduleDialog.lua, tools/test/lua/maint165_main_world.lua, main.lua
-- SCS-265: irrigation schedules are saved under the placeable's unique id.
--
-- THE BUG: the save keyed each pivot's schedule by the run-time placeable.id. That id
-- is not stable across loads, so a save restored a schedule onto whichever pivot took
-- the old id: the wrong pivot, or none. The fix writes the placeable's unique id
-- (getUniqueId, which the game saves with the placeable) and resolves the live pivot
-- by it. A save with no unique id (written before the fix, or a placeable without
-- one) restores by the run-time id as before.
--
-- THE BAR STARTS FROM PRODUCTION'S ENTRY POINT. Every row runs main.lua's own hooks:
--   * Mission00.load builds the real CropStressManager, Mission00.loadMission00Finished
--     initialises it and registers the real CropStressStateLedgerBridge with the ledger
--     double, Mission00.onStartMission runs the real load (loadFromXMLFile, own file
--     first, then the ledger copy), and FSCareerMissionInfo.saveToXMLFile is the save
--     hook the game calls (it writes cropStressData.xml through saveOwnFile).
--   * Pivots are registered through the real IrrigationManager:registerIrrigationSystem
--     (placeable). The real activateSystem runs behind a spy that records the id it is
--     called with and calls through.
--   * The ledger path is the real bridge: the ledger double hands back the serialize
--     and deserialize hooks the bridge registered, and calls them the way StateLedger
--     does (serialize at save, deserialize before the mission starts).
--
-- MODELLED (the engine is not available): the XMLFile object over a fake disk (create,
-- load, save, delete, typed getters; a missing key answers nil, a missing boolean nil
-- as the engine does), fileExists, the placeable double (run-time id, getUniqueId,
-- pivot fields), a StateLedger double, g_fieldManager with no fields (the pivots cover
-- no field, which these rows do not need), g_vehicleTypeManager and Cutter as in
-- SCS-254. Session 2 is a second Mission00.load in the same Lua state: a new manager,
-- new irrigation manager, new handler, same fake disk. Nothing else is shared.
--
-- An OLD save (rows E) is a real save with the #uniqueId attribute removed from the
-- disk, which is exactly what the pre-fix writer left there.

local function group(name, fn)
    local ok, err = pcall(fn)
    if not ok then T.ok(name .. " [group crashed]", false, tostring(err)) end
end
local function quiet(fn, ...)
    local realPrint = print
    print = function() end
    local ok, err = pcall(fn, ...)
    print = realPrint
    if not ok then error(err, 0) end
end

Logging = Logging or { info = function() end, warning = function() end, error = function() end, devInfo = function() end }
Permission = Permission or { MASTER_USER = 1 }
Utils.overwrittenFunction = Utils.overwrittenFunction or function(oldFunc, newFunc)
    return function(self, ...) return newFunc(self, oldFunc, ...) end
end

-- ---- the engine doubles -------------------------------------------------------------
local DISK = {}
local function copy(t)
    local o = {}
    for k, v in pairs(t) do o[k] = v end
    return o
end
fileExists = function(p) return DISK[p] ~= nil end

local XMLObj = {}
XMLObj.__index = XMLObj
local function set(self, k, v) self.data[k] = v end
local function get(self, k) return self.data[k] end
XMLObj.setInt, XMLObj.setFloat, XMLObj.setBool, XMLObj.setString = set, set, set, set
XMLObj.getInt, XMLObj.getFloat, XMLObj.getString, XMLObj.getBool = get, get, get, get
function XMLObj:hasProperty(k) return self.data[k] ~= nil end
function XMLObj:save() DISK[self.path] = copy(self.data); return true end
function XMLObj:delete() self.deleted = true end
XMLFile = {
    create = function(_name, path, root)
        return setmetatable({ path = path, root = root, data = {} }, XMLObj)
    end,
    load = function(_name, path)
        if DISK[path] == nil then return nil end
        return setmetatable({ path = path, data = copy(DISK[path]) }, XMLObj)
    end,
}
local OWN = "sg/cropStressData.xml"

g_fieldManager = { fields = {} }
g_farmlandManager = {
    getFarmlandAtWorldPosition = function() return nil end,
    getFarmlandOwner = function() return 1 end,
}
g_vehicleTypeManager = { types = {} }
Cutter = { processCutterArea = function() return 0, 0 end }

local mission = g_currentMission
mission.settingsHub = { registerModule = function() return true end }
mission.fieldManager = nil
mission.missionDynamicInfo = mission.missionDynamicInfo or { isMultiplayer = false }
g_settingsHub = nil

-- A StateLedger double: it keeps the hooks the real bridge registers.
local function newLedger()
    return { registerModule = function(self, id, def) self.id = id; self.def = def; return true end }
end

local function deepCopy(v)
    if type(v) ~= "table" then return v end
    local o = {}
    for k, x in pairs(v) do o[k] = deepCopy(x) end
    return o
end

-- A placeable as the game hands it to registerIrrigationSystem: a run-time id and a
-- unique id (nil: the placeable has none).
local function placeable(id, uid, extra)
    local p = { id = id, irrigationType = "pivot", posX = 5000, posZ = 5000, ownerFarmId = 1, radius = 200 }
    p.getUniqueId = function() return uid end
    for k, v in pairs(extra or {}) do p[k] = v end
    return p
end

-- ---- one game session, through main.lua's own hooks ---------------------------------
local mgr
local function startSession(ledger)
    g_server, g_client = { broadcastEvent = function() end }, nil
    mission.missionInfo = { savegameDirectory = "sg" }
    mission.stateLedger = ledger
    mission.isMissionStarted = false
    quiet(function() Mission00.load(mission) end)
    quiet(function() Mission00.loadMission00Finished(mission) end)
    mgr = mission.cropStressManager
    return mgr
end

local function register(p)
    quiet(function() mgr.irrigationManager:registerIrrigationSystem(p) end)
end

local function spyActivate()
    local calls = {}
    local im = mgr.irrigationManager
    local real = im.activateSystem
    im.activateSystem = function(self, id, ...)
        calls[#calls + 1] = id
        return real(self, id, ...)
    end
    return calls
end

local function save()
    quiet(function() FSCareerMissionInfo.saveToXMLFile(mission.missionInfo, nil) end)
end

local function startMission()
    quiet(function() Mission00.onStartMission(mission) end)
end

local function sys(id) return mgr.irrigationManager.systems[id] end
local function daysStr(s)
    local t = {}
    for _, v in ipairs(s.schedule.activeDays) do t[#t + 1] = v and "1" or "0" end
    return table.concat(t, ",")
end

local DAYS_NON_DEFAULT = "0,1,0,1,0,1,1"
local function setSchedule(s, startHour, endHour, days, manual)
    s.schedule.startHour = startHour
    s.schedule.endHour = endHour
    local d = {}
    for v in string.gmatch(days, "[^,]+") do d[#d + 1] = (v == "1") end
    s.schedule.activeDays = d
    s.manualMode = manual
end

-- Session 1 on the chosen surface. pivots: list of placeable doubles. mutate(): sets
-- the schedules. Returns the ledger block (ledger surface) or nil (XML surface).
local function session1(surface, pivots, mutate)
    for k in pairs(DISK) do DISK[k] = nil end
    local ledger = newLedger()
    startSession(ledger)
    for _, p in ipairs(pivots) do register(p) end
    mutate()
    if surface == "ledger" then
        T.ok("[" .. surface .. "] the real bridge registered with the ledger double", ledger.def ~= nil and ledger.id == "SeasonalCropStress_State")
        return deepCopy(ledger.def.serialize())
    end
    save()
    return nil
end

-- Session 2: a new manager. Returns the activateSystem calls.
local function session2(surface, block, pivots)
    local ledger = newLedger()
    startSession(ledger)
    if surface == "ledger" then
        for k in pairs(DISK) do DISK[k] = nil end
        ledger.def.deserialize(deepCopy(block))
    end
    for _, p in ipairs(pivots) do register(p) end
    local calls = spyActivate()
    startMission()
    return calls
end

local function has(list, id)
    for _, v in ipairs(list) do if v == id then return true end end
    return false
end

-- A and B share one scenario, so the XML and ledger surfaces are held to the same rows.
for _, surface in ipairs({ "xml", "ledger" }) do
    local row = (surface == "xml") and "A" or "B"
    group(row .. " " .. surface .. " one pivot, new run-time id", function()
        local block = session1(surface, { placeable(65, "uid-A") }, function()
            local s = sys(65)
            setSchedule(s, 9, 17, DAYS_NON_DEFAULT, true)
            quiet(function() mgr.irrigationManager:activateSystem(65) end)
        end)
        T.ok(row .. ".s1 the pivot was registered by the real function and is running",
            sys(65) ~= nil and sys(65).isActive == true and sys(65).placeable.id == 65)
        if surface == "xml" then
            T.ok(row .. ".s1 the own file was written by the save hook", DISK[OWN] ~= nil)
        else
            T.eq(row .. ".s1 the ledger state names the unique id", block.state.irrigation[65].uniqueId, "uid-A")
        end

        local calls = session2(surface, block, { placeable(66, "uid-A") })
        local s = sys(66)
        T.ok(row .. ".s2 the live pivot is run-time id 66 and the old id 65 is not registered",
            s ~= nil and s.placeable.id == 66 and sys(65) == nil)
        T.eq(row .. ".startHour restored on 66", s.schedule.startHour, 9)
        T.eq(row .. ".endHour restored on 66", s.schedule.endHour, 17)
        T.eq(row .. ".activeDays restored on 66", daysStr(s), DAYS_NON_DEFAULT)
        T.eq(row .. ".manualMode restored on 66", s.manualMode, true)
        T.eq(row .. ".isActive restored on 66", s.isActive, true)
        T.ok(row .. ".activateSystem called with the live id 66", has(calls, 66))
        T.ok(row .. ".activateSystem never called with the saved id 65", not has(calls, 65))
        T.eq(row .. ".activateSystem called once", #calls, 1)
    end)
end

-- C. Two pivots swap run-time ids between sessions.
for _, surface in ipairs({ "xml", "ledger" }) do
    group("C " .. surface .. " swap", function()
        local block = session1(surface, { placeable(65, "uid-A"), placeable(66, "uid-B") }, function()
            setSchedule(sys(65), 7, 11, "1,1,1,1,1,1,1", true)
            setSchedule(sys(66), 13, 20, "0,0,0,0,0,1,1", false)
            quiet(function() mgr.irrigationManager:activateSystem(65) end)
        end)
        -- After the load A is 66 and B is 65.
        local calls = session2(surface, block, { placeable(65, "uid-B"), placeable(66, "uid-A") })
        T.eq("C." .. surface .. ".A (now 66) startHour", sys(66).schedule.startHour, 7)
        T.eq("C." .. surface .. ".A (now 66) endHour", sys(66).schedule.endHour, 11)
        T.eq("C." .. surface .. ".A (now 66) days", daysStr(sys(66)), "1,1,1,1,1,1,1")
        T.eq("C." .. surface .. ".A (now 66) manual", sys(66).manualMode, true)
        T.eq("C." .. surface .. ".A (now 66) running", sys(66).isActive, true)
        T.eq("C." .. surface .. ".B (now 65) startHour", sys(65).schedule.startHour, 13)
        T.eq("C." .. surface .. ".B (now 65) endHour", sys(65).schedule.endHour, 20)
        T.eq("C." .. surface .. ".B (now 65) days", daysStr(sys(65)), "0,0,0,0,0,1,1")
        T.eq("C." .. surface .. ".B (now 65) manual", sys(65).manualMode, false)
        T.eq("C." .. surface .. ".B (now 65) not running", sys(65).isActive, false)
        T.eq("C." .. surface .. ".only the live id of A was activated", table.concat(calls, ","), "66")
    end)
end

-- D. The saved pivot is gone (sold); another pivot now has its old run-time id.
for _, surface in ipairs({ "xml", "ledger" }) do
    group("D " .. surface .. " sold pivot", function()
        local block = session1(surface, { placeable(65, "uid-A") }, function()
            setSchedule(sys(65), 9, 17, DAYS_NON_DEFAULT, true)
            quiet(function() mgr.irrigationManager:activateSystem(65) end)
        end)
        local calls = session2(surface, block, { placeable(65, "uid-Z") })
        local s = sys(65)
        T.ok("D." .. surface .. " the other pivot holds the old id 65", s ~= nil and s.placeable.getUniqueId() == "uid-Z")
        T.eq("D." .. surface .. ".startHour untouched", s.schedule.startHour, 6)
        T.eq("D." .. surface .. ".endHour untouched", s.schedule.endHour, 10)
        T.eq("D." .. surface .. ".days untouched", daysStr(s), "1,1,1,1,1,0,0")
        T.eq("D." .. surface .. ".manualMode untouched", s.manualMode, false)
        T.eq("D." .. surface .. ".not activated", s.isActive, false)
        T.eq("D." .. surface .. ".activateSystem never called", #calls, 0)
        -- No live pivot at all: nothing to restore, nothing crashes.
        local calls2 = session2(surface, block, {})
        T.eq("D." .. surface .. ".no pivot, no activation", #calls2, 0)
    end)
end

-- E. An old save has no #uniqueId: it restores by the run-time id it was saved under.
group("E xml old save", function()
    session1("xml", { placeable(65, "uid-A") }, function()
        setSchedule(sys(65), 9, 17, DAYS_NON_DEFAULT, true)
        quiet(function() mgr.irrigationManager:activateSystem(65) end)
    end)
    local k = "cropStress.irrigation.system(0)#uniqueId"
    T.ok("E.xml the save under test has an id and the attribute is then removed", DISK[OWN][k] == "uid-A" and DISK[OWN]["cropStress.irrigation.system(0)#id"] == 65)
    DISK[OWN][k] = nil
    local calls = session2("xml", nil, { placeable(65, "uid-A") })
    T.eq("E.xml.startHour restored by run-time id 65", sys(65).schedule.startHour, 9)
    T.eq("E.xml.endHour", sys(65).schedule.endHour, 17)
    T.eq("E.xml.days", daysStr(sys(65)), DAYS_NON_DEFAULT)
    T.eq("E.xml.manualMode", sys(65).manualMode, true)
    T.eq("E.xml.isActive", sys(65).isActive, true)
    T.eq("E.xml.activateSystem called with 65", table.concat(calls, ","), "65")
    -- The old behaviour is exact: a pivot that now has another id gets nothing.
    local calls2 = session2("xml", nil, { placeable(66, "uid-A") })
    T.eq("E.xml.old save, id moved: nothing restored", sys(66).schedule.startHour, 6)
    T.eq("E.xml.old save, id moved: not activated", #calls2, 0)
end)

group("E ledger old block", function()
    local block = session1("ledger", { placeable(65, "uid-A") }, function()
        setSchedule(sys(65), 9, 17, DAYS_NON_DEFAULT, true)
        quiet(function() mgr.irrigationManager:activateSystem(65) end)
    end)
    block.state.irrigation[65].uniqueId = nil
    local calls = session2("ledger", block, { placeable(65, "uid-A") })
    T.eq("E.ledger.startHour restored by run-time id 65", sys(65).schedule.startHour, 9)
    T.eq("E.ledger.manualMode", sys(65).manualMode, true)
    T.eq("E.ledger.activateSystem called with 65", table.concat(calls, ","), "65")
    local calls2 = session2("ledger", block, { placeable(66, "uid-A") })
    T.eq("E.ledger.old block, id moved: nothing restored", sys(66).schedule.startHour, 6)
    T.eq("E.ledger.old block, id moved: not activated", #calls2, 0)
end)

-- F. A placeable with no unique id: no #uniqueId is written, the load uses the run-time id.
group("F xml no unique id", function()
    session1("xml", { placeable(65, nil) }, function()
        setSchedule(sys(65), 9, 17, DAYS_NON_DEFAULT, true)
        quiet(function() mgr.irrigationManager:activateSystem(65) end)
    end)
    T.eq("F.xml the save wrote the run-time id", DISK[OWN]["cropStress.irrigation.system(0)#id"], 65)
    T.eq("F.xml the save wrote no #uniqueId", DISK[OWN]["cropStress.irrigation.system(0)#uniqueId"], nil)
    local calls = session2("xml", nil, { placeable(65, nil) })
    T.eq("F.xml.startHour restored by run-time id", sys(65).schedule.startHour, 9)
    T.eq("F.xml.isActive", sys(65).isActive, true)
    T.eq("F.xml.activateSystem called with 65", table.concat(calls, ","), "65")
end)

group("F ledger no unique id", function()
    local block = session1("ledger", { placeable(65, nil) }, function()
        setSchedule(sys(65), 9, 17, DAYS_NON_DEFAULT, true)
        quiet(function() mgr.irrigationManager:activateSystem(65) end)
    end)
    T.eq("F.ledger the state carries no uniqueId", block.state.irrigation[65].uniqueId, nil)
    local calls = session2("ledger", block, { placeable(65, nil) })
    T.eq("F.ledger.startHour restored by run-time id", sys(65).schedule.startHour, 9)
    T.eq("F.ledger.activateSystem called with 65", table.concat(calls, ","), "65")
end)

-- I. An empty unique id is no unique id (the game never sends one, but a bad double
-- or a modded placeable could): no attribute is written, the run-time id is used.
group("I empty unique id", function()
    session1("xml", { placeable(65, "") }, function()
        setSchedule(sys(65), 9, 17, DAYS_NON_DEFAULT, true)
    end)
    T.eq("I.xml an empty unique id writes no #uniqueId", DISK[OWN]["cropStress.irrigation.system(0)#uniqueId"], nil)
    session2("xml", nil, { placeable(65, "") })
    T.eq("I.xml restored by the run-time id", sys(65).schedule.startHour, 9)
    local block = session1("ledger", { placeable(65, "") }, function()
        setSchedule(sys(65), 9, 17, DAYS_NON_DEFAULT, true)
    end)
    T.eq("I.ledger an empty unique id is carried as none", block.state.irrigation[65].uniqueId, nil)
    -- A saved empty id must not match a live pivot whose unique id is also empty
    -- when the run-time id moved: it is an old-style row, the run-time id decides.
    block.state.irrigation[65].uniqueId = ""
    session2("ledger", block, { placeable(66, "") })
    T.eq("I.ledger a saved empty id does not match a live empty id on another run-time id", sys(66).schedule.startHour, 6)
end)

-- G. The saved XML carries both #id and #uniqueId.
group("G saved xml keys", function()
    session1("xml", { placeable(65, "uid-A"), placeable(66, "uid-B") }, function()
        setSchedule(sys(65), 9, 17, DAYS_NON_DEFAULT, true)
    end)
    local byId = {}
    for i = 0, 1 do
        local base = string.format("cropStress.irrigation.system(%d)", i)
        byId[DISK[OWN][base .. "#id"]] = DISK[OWN][base .. "#uniqueId"]
    end
    T.eq("G.#id and #uniqueId written for run-time id 65", byId[65], "uid-A")
    T.eq("G.#id and #uniqueId written for run-time id 66", byId[66], "uid-B")
end)

-- H. The rain-key fields restore on the live system. The live pivot is registered
-- WITHOUT a rain key, so a restore that misses it leaves rainKeyFitted false.
for _, surface in ipairs({ "xml", "ledger" }) do
    group("H " .. surface .. " rain key", function()
        local block = session1(surface, { placeable(65, "uid-A", { rainKeyFitted = true }) }, function()
            local s = sys(65)
            setSchedule(s, 9, 17, DAYS_NON_DEFAULT, true)
            s.rainKeyTripMm = 4.0
            s.rainKeyAccumulatedMm = 1.5
            s.rainKeyDryElapsedMinutes = 30
            s.rainKeyTripped = true
            s.rainKeyStateRevision = 7
            s.rainKeyInputState = "RAIN"
        end)
        session2(surface, block, { placeable(66, "uid-A") })
        local s = sys(66)
        T.eq("H." .. surface .. " the live pivot was registered without the key", sys(65), nil)
        T.eq("H." .. surface .. ".rkFitted on 66", s.rainKeyFitted, true)
        T.near("H." .. surface .. ".rkTripMm on 66", s.rainKeyTripMm, 4.0, 1e-9)
        T.near("H." .. surface .. ".rkAccMm on 66", s.rainKeyAccumulatedMm, 1.5, 1e-9)
        T.near("H." .. surface .. ".rkDryMin on 66", s.rainKeyDryElapsedMinutes, 30, 1e-9)
        T.eq("H." .. surface .. ".rkTripped on 66", s.rainKeyTripped, true)
        T.eq("H." .. surface .. ".rkRev on 66", s.rainKeyStateRevision, 7)
        T.eq("H." .. surface .. ".rkInput on 66", s.rainKeyInputState, "RAIN")
        T.eq("H." .. surface .. ".schedule restored on 66 too", s.schedule.startHour, 9)
    end)
end

mission.stateLedger = nil
g_server, g_client = nil, nil
