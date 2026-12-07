-- SCS-273-world.lua: the engine double for the part A entry tests that drive
-- main.lua's manager (irrigation, money, the daily settle and the old-save
-- reset). Loaded through --!load before main.lua. One loam field (farmland 7)
-- with a 100 m square outline, owned by farm 1; a clock with period, day in
-- period, hour and days per period; a sky with the probed engine reads.

S273 = {}

Logging = Logging or { info = function() end, warning = function() end, error = function() end, devInfo = function() end }
Permission = Permission or { MASTER_USER = 1 }
Utils.overwrittenFunction = Utils.overwrittenFunction or function(oldFunc, newFunc)
    return function(self, ...) return newFunc(self, oldFunc, ...) end
end

S273.LOG = {}
function S273.quiet(fn)
    local realPrint = print
    print = function(...)
        local parts = {}
        for i = 1, select("#", ...) do parts[#parts + 1] = tostring((select(i, ...))) end
        S273.LOG[#S273.LOG + 1] = table.concat(parts, " ")
    end
    local ok, err = pcall(fn)
    print = realPrint
    if not ok then error(err, 0) end
end
function S273.logCount(pattern)
    local n = 0
    for _, line in ipairs(S273.LOG) do if line:find(pattern) then n = n + 1 end end
    return n
end

-- Field outline nodes: getWorldTranslation reads {x, z} tables.
local realWT = getWorldTranslation
function getWorldTranslation(node)
    if type(node) == "table" and node.x ~= nil then return node.x, 0, node.z end
    return realWT(node)
end
local function square(x0, z0, x1, z1)
    return { { x = x0, z = z0 }, { x = x1, z = z0 }, { x = x1, z = z1 }, { x = x0, z = z1 } }
end
S273.FIELD7 = { farmland = { id = 7 }, posX = 150, posZ = 150, polygonPoints = square(100, 100, 200, 200),
    getCenterOfFieldWorldPosition = function() return 150, 150 end }
function S273.FIELD7:getDensityMapPolygon()
    return { getVerticesList = function() return { 100, 100, 200, 100, 200, 200, 100, 200 } end }
end
S273.FIELD7.fieldState = { fruitTypeIndex = 0, growthState = 0, isValid = true }
g_fieldManager = { fields = { S273.FIELD7 } }
g_farmlandManager = {
    farmlandMapping = { [7] = 1 },
    getFarmlandAtWorldPosition = function(_, _x, _z) return { id = 7 } end,
    getFarmlandOwner = function(_, _id) return 1 end,
}
g_vehicleTypeManager = { types = {} }
Cutter = { processCutterArea = function() return 0, 0 end }
g_fruitTypeManager = { getFruitTypeByIndex = function() return nil end }

-- The sky and the calendar.
S273.SKY = { tMin = 17, tMax = 17, rain = 0, hail = 0, snow = 0, temp = 17 }
local env = g_currentMission.environment
S273.env = env
env.daylight = { latitude = 40.6 }
env.weather = {
    getCurrentMinMaxTemperatures = function() return S273.SKY.tMin, S273.SKY.tMax end,
    getCurrentTemperature = function() return S273.SKY.temp end,
    getRainFallScale = function() return S273.SKY.rain end,
    getHailFallScale = function() return S273.SKY.hail end,
    getSnowFallScale = function() return S273.SKY.snow end,
    getIsRaining = function() return S273.SKY.rain > 0 end,
}
S273.CLOCK = { dpp = 30, abs = 0 }
local function applyClock()
    local dpp = S273.CLOCK.dpp
    local day = math.floor(S273.CLOCK.abs / 24)
    env.daysPerPeriod = dpp
    env.currentHour = S273.CLOCK.abs % 24
    env.currentPeriod = math.floor(day / dpp) % 12 + 1
    env.currentDayInPeriod = day % dpp + 1
    env.currentMonotonicDay = day + 1
    env.currentDay = day + 1
    env.currentSeason = math.floor((env.currentPeriod - 1) / 3) + 1   -- 1-based, as the engine reports it (probe 2026-12-06)
end
function S273.setClock(period, dip, hour, dpp)
    S273.CLOCK.dpp = dpp
    S273.CLOCK.abs = ((period - 1) * dpp + (dip - 1)) * 24 + hour
    applyClock()
end
function S273.advance(hours)
    S273.CLOCK.abs = S273.CLOCK.abs + hours
    applyClock()
end

-- Money: every addMoney call is recorded.
S273.MONEY = {}
g_currentMission.addMoney = function(_m, amount, farmId, _moneyType, _addChange)
    S273.MONEY[#S273.MONEY + 1] = { amount = amount, farmId = farmId }
end
function S273.spent(farmId)
    local s = 0
    for _, m in ipairs(S273.MONEY) do if m.farmId == farmId then s = s - m.amount end end
    return s
end
g_currentMission.getFarmId = function() return 1 end

--- main.lua's real entry: Mission00.load, loadMission00Finished, onStartMission,
--- then the fields. Returns the manager.
function S273.start(opts)
    local mission = g_currentMission
    mission.settingsHub = { registerModule = function() return true end }
    mission.fieldManager = nil
    mission.missionDynamicInfo = mission.missionDynamicInfo or { isMultiplayer = false }
    g_settingsHub = nil
    g_server, g_client = g_server or { broadcastEvent = function() end }, nil
    S273.quiet(function() Mission00.load(mission) end)
    S273.quiet(function() Mission00.loadMission00Finished(mission) end)
    S273.quiet(function() Mission00.onStartMission(mission) end)
    local mgr = mission.cropStressManager
    S273.quiet(function() mgr.soilSystem:enumerateFields() end)
    S273.quiet(function() mgr:buildFieldMap() end)
    mission.isMissionStarted = true
    mgr.lastFieldMapDay = env.currentDay
    S273.mgr = mgr
    if opts == nil or opts.barrier ~= false then S273.openBarrier(mgr) end
    return mgr
end

--- The one restore barrier, as the field-ready updater and onStartMission run it
--- in game once compact data, fields, the map probe and settings are in.
function S273.openBarrier(mgr)
    local r = mgr:_restoreState()
    r.compactReady, r.fieldsReady, r.mapReady, r.settingsLoaded, r.absorptionFrozen = true, true, true, true, true
    local applied
    S273.quiet(function() applied = mgr:tryRestoreMissionWater() end)
    return applied
end

function S273.tick(hours)
    S273.advance(hours)
    S273.quiet(function() S273.mgr:onHourlyTick(hours) end)
end

function S273.waterMm(fid)
    local soil = S273.mgr.soilSystem
    local v = soil:getMoisture(fid)
    return WaterBalance.valueToMm(v, WaterBalance.soil(soil.fieldData[fid].soilType)), v
end

--- A placed pivot on field 7, owned by farm 1, fed by source 1.
function S273.addPivot(opts)
    opts = opts or {}
    local im = S273.mgr.irrigationManager
    im.waterSources[1] = { id = 1, x = 150, y = 0, z = 150, ownerFarmId = 1, hasWater = true,
        finite = opts.finite == true, capacity = opts.capacity or 0,
        waterRemaining = opts.remaining or 0, waterUnitsRefillPerRainHour = 2.0 }
    local placeable = { id = 50, getOwnerFarmId = function() return 1 end }
    im.systems[50] = {
        id = 50, type = "pivot", placeable = placeable, ownerFarmId = 1,
        x = 150, y = 0, z = 150, radius = 369, coveredFields = { 7 },
        waterSourceId = 1, distanceToSource = 0, pressureMultiplier = 1.0,
        flowRatePerHour = 0.018, operationalCostPerHour = 32, liftCoeff = 0,
        schedule = { startHour = 0, endHour = 24, activeDays = { true, true, true, true, true, true, true } },
        isActive = false, manualMode = false, effectiveRatePerField = {},
        rainKeyFitted = opts.fitted == true, rainKeyStateRevision = 0,
    }
    return im.systems[50]
end
