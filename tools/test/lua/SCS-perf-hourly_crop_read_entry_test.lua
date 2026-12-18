--!load: src/WaterBalance.lua, src/CropCoefficient.lua, src/WeatherIntegration.lua, src/SoilFineSnapshot.lua, src/CropStressModifier.lua, src/HUDOverlay.lua, src/CropConsultant.lua, src/NPCIntegration.lua, src/FinanceIntegration.lua, src/CoursePlayIntegration.lua, src/integrations/OptionScalingResolver.lua, src/ReleaseGate.lua, src/maps/CropStressValueMap.lua, src/SoilMoistureSystem.lua, src/SoilMoistureGround.lua, src/IrrigationManager.lua, src/RunoffSystem.lua, src/settings/CropStressSettings.lua, src/settings/CropStressSettingsPanel.lua, src/settings/SettingsHubBridge.lua, src/integrations/CropStressStateLedgerBridge.lua, src/integrations/CropStressNetworkSyncBridge.lua, src/integrations/CropStressMasterHUDBridge.lua, src/events/CropStressMoistureInitEvent.lua, src/events/CropStressHeatRequestEvent.lua, src/events/CropStressHeatResultEvent.lua, src/SaveLoadHandler.lua, src/gui/CsDialogLoader.lua, src/events/CropStressSettingsSyncEvent.lua, src/CropStressManager.lua, src/ui/CsRfPdaGuest.lua, gui/CropConsultantDialog.lua, gui/IrrigationScheduleDialog.lua, tools/test/lua/maint165_main_world.lua, main.lua
-- SCS-perf-hourly-crop-read: one crop read per field per hourly tick.
--   The soil moisture hour (CropCoefficient.forField) and the stress hour (drought, and
--   heat and frost) each read the field's crop from the ground with the engine's
--   FieldState:update, so a field was read two or three times in the same frame (perf audit
--   2026-12-12: the hourly tick cost 3.3 ms with 91 fields). CropStressManager:onHourlyTick
--   now opens a read scope around the two hours: one read per field, and no cache outside it.
--   The tests count the engine's FieldState:update calls through main.lua's real entry and
--   the manager's real hourly tick, and check that the stress numbers did not move.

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

-- ---- the engine: the ground and FieldState (every update is counted) -----------------
local GROUND, UPDATES = {}, 0
local function key(x, z) return tostring(x) .. ":" .. tostring(z) end
FieldState = {}
FieldState.__index = FieldState
function FieldState.new()
    return setmetatable({ isValid = false, fruitTypeIndex = 0, growthState = 0 }, FieldState)
end
function FieldState:update(x, z)
    UPDATES = UPDATES + 1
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

local NFIELDS = 20
local FIELDS = {}
local function setCrop(field, fti, gs)
    GROUND[key(field.posX, field.posZ)] = { fti = fti, gs = gs }
    field.fieldState = { fruitTypeIndex = fti, growthState = gs, isValid = true }
end
for id = 1, NFIELDS do
    local f = { farmland = { id = id }, posX = id * 100, posZ = id * 100,
                getCenterOfFieldWorldPosition = function() return id * 100 + 50, id * 100 + 50 end }
    setCrop(f, MAIZE, 4)
    FIELDS[id] = f
end
g_fieldManager = { fields = FIELDS }
g_farmlandManager = {
    getFarmlandAtWorldPosition = function(_, x, _z) return { id = math.floor((x or 0) / 100) } end,
    getFarmlandOwner = function(_, _id) return 1 end,
}
g_vehicleTypeManager = { types = {} }

local mgr
local mission = g_currentMission
mission.settingsHub = { registerModule = function() return true end }
mission.fieldManager = nil
mission.missionDynamicInfo = mission.missionDynamicInfo or { isMultiplayer = false }
g_settingsHub = nil

local function tickAll(moisture)
    for id = 1, NFIELDS do quiet(function() mgr.soilSystem:setMoisture(id, moisture) end) end
    UPDATES = 0
    quiet(function() mgr:onHourlyTick(1) end)
    return UPDATES
end

group("E0 entry", function()
    g_server, g_client = { broadcastEvent = function() end }, nil
    quiet(function() Mission00.load(mission) end)
    quiet(function() Mission00.loadMission00Finished(mission) end)
    quiet(function() Mission00.onStartMission(mission) end)
    mgr = mission.cropStressManager
    quiet(function() mgr.soilSystem:enumerateFields() end)
    quiet(function() mgr:buildFieldMap() end)
    mission.isMissionStarted = true
    mgr.weatherIntegration.getMeasuredTemp = function() return 20 end   -- a reading: the temperature hour reads the crop too
    local tracked = 0
    for id = 1, NFIELDS do if mgr.soilSystem.fieldData[id] ~= nil and mgr.fieldById[id] == FIELDS[id] then tracked = tracked + 1 end end
    T.eq("E0 [reached] main.lua built the manager and all 20 fields are tracked and mapped", tracked, NFIELDS)
end)

group("A one read per field per hour", function()
    local n = tickAll(0.15)
    T.ok("A1 the hourly tick reads the ground at least once per field (not vacuous)", n >= NFIELDS, tostring(n))
    T.ok("A2 and no more than once per field (was 2 to 3 per field)", n <= NFIELDS, tostring(n) .. " reads for " .. NFIELDS .. " fields")
    local n2 = tickAll(0.15)
    T.ok("A3 the next hour reads each field once again (no cache across ticks)", n2 >= NFIELDS and n2 <= NFIELDS, tostring(n2))
    T.eq("A4 the scope is closed after the tick", CropStressModifier._cropReadScope, nil)
end)

group("A2 unread fields are read once too", function()
    for id = 18, 20 do GROUND[key(FIELDS[id].posX, FIELDS[id].posZ)] = nil end   -- the engine cannot read these points
    local n = tickAll(0.15)
    T.ok("A2a three unreadable fields: still at most one engine read per field", n <= NFIELDS, tostring(n))
    for id = 18, 20 do setCrop(FIELDS[id], MAIZE, 4) end
end)

group("B results are the same as per-read results", function()
    -- The oracle: the two hours the tick runs, called by hand with no scope (every read goes to
    -- the ground), from the same starting state. Part D (#276): the drought loss comes from
    -- the hour's transpiration shortfall, so the hour needs a crop demand (the heat-wave
    -- simulation's flat ET0 on both sides; the clock gives none here), and both sides start
    -- from the same whole field water state (parts B and D keep more than the moisture).
    local weather = mgr.weatherIntegration
    local realEt = weather.simulatedEtPerRealHour
    weather.simulatedEtPerRealHour = 0.5
    local function copy(v)
        if type(v) ~= "table" then return v end
        local c = {}
        for k, x in pairs(v) do c[k] = copy(x) end
        return c
    end
    local sm = mgr.stressModifier
    for id = 1, NFIELDS do
        quiet(function() mgr.soilSystem:setMoisture(id, 0.15) end)
        if type(sm.clearDrought) == "function" then sm:clearDrought(id) end
        sm.fieldStress[id] = 0
        sm.lastFruitTypeIndex[id] = nil
        sm.lastGrowthState[id] = nil
    end
    local saved = { fd = {}, sm = {} }
    for id = 1, NFIELDS do saved.fd[id] = copy(mgr.soilSystem.fieldData[id]) end
    for k, v in pairs(sm) do if type(v) == "table" and k ~= "manager" then saved.sm[k] = copy(v) end end
    local function startState()
        for id = 1, NFIELDS do mgr.soilSystem.fieldData[id] = copy(saved.fd[id]) end
        for k, v in pairs(saved.sm) do sm[k] = copy(v) end
    end
    startState()
    quiet(function() mgr.soilSystem:hourlyUpdate(mgr.weatherIntegration, 1, mgr:getSkipRainHours(1), false, nil) end)
    quiet(function() mgr.stressModifier:hourlyUpdate(1) end)
    local want, wantM = mgr.stressModifier.fieldStress[1] or 0, mgr.soilSystem:getMoisture(1)
    startState()
    quiet(function() mgr:onHourlyTick(1) end)
    T.ok("B0 the oracle accrued stress (not vacuous)", want > 0, tostring(want))
    T.near("B1 the tick's stress on field 1 equals the unscoped result", mgr.stressModifier.fieldStress[1] or 0, want, 1e-12)
    T.near("B2 and on field 20", mgr.stressModifier.fieldStress[NFIELDS] or 0, want, 1e-12)
    T.near("B3 the moisture after the tick equals the unscoped result", mgr.soilSystem:getMoisture(1), wantM, 1e-12)
    weather.simulatedEtPerRealHour = realEt
end)

group("C a change on the ground is seen at the next read", function()
    tickAll(0.15)
    setCrop(FIELDS[3], 0, 0)                       -- harvested: no crop
    T.eq("C1 a read outside a tick sees the new ground at once", (CropStressModifier.readFieldCrop(FIELDS[3])), 0)
    mgr.stressModifier.fieldStress[3] = 0.4
    tickAll(0.15)
    T.eq("C2 the next tick sees the bare field and resets its stress", mgr.stressModifier.fieldStress[3] or 0, 0)
    setCrop(FIELDS[3], SOY, 3)
    T.eq("C3 and a read after the tick sees the new crop", (CropStressModifier.readFieldCrop(FIELDS[3])), SOY)
end)

group("D the scope", function()
    local f = FIELDS[1]
    UPDATES = 0
    CropStressModifier.beginCropReadScope()
    CropStressModifier.readFieldCrop(f); CropStressModifier.readFieldCrop(f); CropStressModifier.readFieldCrop(f)
    T.eq("D1 three reads in a scope: one engine read", UPDATES, 1)
    setCrop(f, SOY, 3)
    T.eq("D2 inside the scope the read is the one taken (same frame)", (CropStressModifier.readFieldCrop(f)), MAIZE)
    CropStressModifier.endCropReadScope()
    T.eq("D3 after the scope the ground is read again", (CropStressModifier.readFieldCrop(f)), SOY)
    UPDATES = 0
    CropStressModifier.readFieldCrop(f); CropStressModifier.readFieldCrop(f)
    T.eq("D4 outside a scope every read goes to the ground", UPDATES, 2)
    -- A scope left open by an error ends with the frame that opened it.
    mission.time = 5000
    CropStressModifier.beginCropReadScope()
    CropStressModifier.readFieldCrop(f)           -- the ground holds SOY here: cached as SOY
    setCrop(f, MAIZE, 4)
    T.eq("D4b in the same frame the read is still the cached one", (CropStressModifier.readFieldCrop(f)), SOY)
    mission.time = 5016
    T.eq("D5 a scope left open does not hold into the next frame", (CropStressModifier.readFieldCrop(f)), MAIZE)
    T.eq("D6 and it is dropped", CropStressModifier._cropReadScope, nil)
    mission.time = nil
    -- An unread point is kept as unread for the scope.
    local bad = { posX = 1e6, posZ = 1e6 }
    CropStressModifier.beginCropReadScope()
    local r1 = CropStressModifier.readFieldCrop(bad)
    GROUND[key(1e6, 1e6)] = { fti = SOY, gs = 2 }
    local r2 = CropStressModifier.readFieldCrop(bad)
    CropStressModifier.endCropReadScope()
    T.eq("D7 a point that could not be read is nil", r1, nil)
    T.eq("D8 and inside the scope it stays unread (kept, not read again)", r2, nil)
    T.eq("D8b after the scope the ground is read again", (CropStressModifier.readFieldCrop(bad)), SOY)
    T.eq("D8c an unread point costs one engine read per scope", (function()
        GROUND[key(1e6, 1e6)] = nil
        UPDATES = 0
        CropStressModifier.beginCropReadScope()
        CropStressModifier.readFieldCrop(bad); CropStressModifier.readFieldCrop(bad); CropStressModifier.readFieldCrop(bad)
        CropStressModifier.endCropReadScope()
        return UPDATES
    end)(), 1)
    -- A scope opened again without an end starts clean.
    setCrop(f, MAIZE, 4)
    CropStressModifier.beginCropReadScope()
    CropStressModifier.readFieldCrop(f)
    setCrop(f, SOY, 3)
    CropStressModifier.beginCropReadScope()
    T.eq("D10 a new scope holds nothing of the one before", (CropStressModifier.readFieldCrop(f)), SOY)
    CropStressModifier.endCropReadScope()
    T.eq("D9 a non-table field is nil, in a scope too", (CropStressModifier.readFieldCrop(nil)), nil)
end)

g_server, g_client, g_fruitTypeManager, FieldState = nil, nil, nil, nil
