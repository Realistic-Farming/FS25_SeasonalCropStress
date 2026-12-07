--!load: src/WaterBalance.lua, src/CropCoefficient.lua, src/WeatherIntegration.lua, src/SoilFineSnapshot.lua, src/CropStressModifier.lua, src/HUDOverlay.lua, src/CropConsultant.lua, src/NPCIntegration.lua, src/FinanceIntegration.lua, src/CoursePlayIntegration.lua, src/integrations/OptionScalingResolver.lua, src/ReleaseGate.lua, src/maps/CropStressValueMap.lua, src/SoilMoistureSystem.lua, src/SoilMoistureGround.lua, src/IrrigationManager.lua, src/RunoffSystem.lua, src/settings/CropStressSettings.lua, src/settings/CropStressSettingsPanel.lua, src/settings/SettingsHubBridge.lua, src/integrations/CropStressStateLedgerBridge.lua, src/integrations/CropStressNetworkSyncBridge.lua, src/integrations/CropStressMasterHUDBridge.lua, src/events/CropStressMoistureInitEvent.lua, src/events/CropStressHeatRequestEvent.lua, src/events/CropStressHeatResultEvent.lua, src/SaveLoadHandler.lua, src/gui/CsDialogLoader.lua, src/events/CropStressSettingsSyncEvent.lua, src/CropStressManager.lua, src/ui/CsRfPdaGuest.lua, gui/CropConsultantDialog.lua, gui/IrrigationScheduleDialog.lua, tools/test/lua/maint165_main_world.lua, tools/test/lua/SCS-273-year_trace.lua, main.lua
-- SCS-273 FIELD WATER IN MILLIMETRES: the hourly path, entered the way the game
-- enters it. main.lua builds the manager (Mission00.load and friends); every row
-- below runs CropStressManager:onHourlyTick, which polls WeatherIntegration from
-- the engine double and runs SoilMoistureSystem:hourlyUpdate. Nothing calls the
-- model directly to make a row pass.
--
-- THE ENGINE DOUBLE follows the in-game probes of 2026-12-06 (spec part A, section
-- 3): environment.weather:getCurrentMinMaxTemperatures() returns the slot's window
-- (two numbers); getRainFallScale / getHailFallScale / getSnowFallScale return the
-- slot's scales (hail and snow slots read rain 0, but the double can say otherwise
-- to test the guard); environment.daylight.latitude is in degrees;
-- currentPeriod (1 = March), currentDayInPeriod, daysPerPeriod and currentHour are
-- plain fields.
--
-- Criteria (spec part A, section 9): 1, 2, 3, 4, 12, 15, 16, 17, 19 (cell store),
-- and the debug line (wiring row 12).

local function group(name, fn)
    local ok, err = pcall(fn)
    if not ok then T.ok(name .. " [group crashed]", false, tostring(err)) end
end
local LOG = {}
local function quiet(fn)
    local realPrint = print
    print = function(...)
        local parts = {}
        for i = 1, select("#", ...) do parts[#parts + 1] = tostring((select(i, ...))) end
        LOG[#LOG + 1] = table.concat(parts, " ")
    end
    local ok, err = pcall(fn)
    print = realPrint
    if not ok then error(err, 0) end
end
local function logCount(pattern)
    local n = 0
    for _, line in ipairs(LOG) do if line:find(pattern) then n = n + 1 end end
    return n
end

Logging = Logging or { info = function() end, warning = function() end, error = function() end, devInfo = function() end }
Permission = Permission or { MASTER_USER = 1 }
Utils.overwrittenFunction = Utils.overwrittenFunction or function(oldFunc, newFunc)
    return function(self, ...) return newFunc(self, oldFunc, ...) end
end

-- ---- the engine: crops on the ground ------------------------------------------------
local GROUND = {}
local function key(x, z) return tostring(x) .. ":" .. tostring(z) end
FieldState = {}
FieldState.__index = FieldState
function FieldState.new() return setmetatable({ isValid = false, fruitTypeIndex = 0, growthState = 0 }, FieldState) end
function FieldState:update(x, z)
    local g = GROUND[key(x, z)]
    if g == nil then self.isValid, self.fruitTypeIndex, self.growthState = false, 0, 0
    else self.isValid, self.fruitTypeIndex, self.growthState = true, g.fti, g.gs end
end
local MAIZE = 5
local FRUITS = { [MAIZE] = { name = "MAIZE", minHarvestingGrowthState = 7, maxHarvestingGrowthState = 7,
                             minPreparingGrowthState = -1, maxPreparingGrowthState = -1 } }
g_fruitTypeManager = { getFruitTypeByIndex = function(_, i) return FRUITS[i] end }
local function setCrop(field, fti, gs)
    GROUND[key(field.posX, field.posZ)] = (fti ~= nil) and { fti = fti, gs = gs } or nil
    field.fieldState = { fruitTypeIndex = fti or 0, growthState = gs or 0, isValid = true }
end

-- Field 7 is loam (the seeded soil pick for farmland 7). Field 5 is clay, field 2 sandy.
local FIELD7 = { farmland = { id = 7 }, posX = 100, posZ = 100,
                 getCenterOfFieldWorldPosition = function() return 150, 150 end }
setCrop(FIELD7, MAIZE, 4)      -- maize at full cover: Kcb 1.15
g_fieldManager = { fields = { FIELD7 } }
g_farmlandManager = {
    getFarmlandAtWorldPosition = function(_, _x, _z) return { id = 7 } end,
    getFarmlandOwner = function(_, _id) return 1 end,
}
g_vehicleTypeManager = { types = {} }
Cutter = { processCutterArea = function() return 0, 0 end }

-- ---- the weather and the calendar ----------------------------------------------------
local SKY = { tMin = 17, tMax = 26, rain = 0, hail = 0, snow = 0, temp = 21, window = true }
local env = g_currentMission.environment
env.daylight = { latitude = 40.6 }
env.weather = {
    getCurrentMinMaxTemperatures = function(_)
        if not SKY.window then return nil end
        return SKY.tMin, SKY.tMax
    end,
    getCurrentTemperature = function(_) return SKY.temp end,
    getRainFallScale = function(_) return SKY.rain end,
    getHailFallScale = function(_) return SKY.hail end,
    getSnowFallScale = function(_) return SKY.snow end,
    getIsRaining = function(_) return SKY.rain > 0 end,
}
-- A monotonic hour counter drives the calendar: period, day in period and hour.
local CLOCK = { dpp = 30, abs = 0 }
local function setClock(period, dip, hour, dpp)
    CLOCK.dpp = dpp
    CLOCK.abs = ((period - 1) * dpp + (dip - 1)) * 24 + hour
    env.daysPerPeriod = dpp
    env.currentPeriod, env.currentDayInPeriod, env.currentHour = period, dip, hour
    env.currentMonotonicDay = math.floor(CLOCK.abs / 24) + 1
    env.currentDay = env.currentMonotonicDay
    env.currentSeason = math.floor((period - 1) / 3) + 1
end
local function advance(hours)
    CLOCK.abs = CLOCK.abs + hours
    local dpp = CLOCK.dpp
    local day = math.floor(CLOCK.abs / 24)
    env.currentHour = CLOCK.abs % 24
    env.currentPeriod = math.floor(day / dpp) % 12 + 1
    env.currentDayInPeriod = day % dpp + 1
    env.currentMonotonicDay = day + 1
    env.currentDay = day + 1
    env.currentSeason = math.floor((env.currentPeriod - 1) / 3) + 1   -- 1-based, as the engine reports it (probe 2026-12-06)
end

local mgr
local mission = g_currentMission
mission.settingsHub = { registerModule = function() return true end }
mission.fieldManager = nil
mission.missionDynamicInfo = mission.missionDynamicInfo or { isMultiplayer = false }
g_settingsHub = nil

local W = WaterBalance
local function waterMm(fid)
    local v = mgr.soilSystem:getMoisture(fid)
    local d = mgr.soilSystem.fieldData[fid]
    return W.valueToMm(v, W.soil(d.soilType)), v
end
-- One hourly tick of `hours` game hours: the clock moves, then the manager's tick runs.
local function tick(hours)
    advance(hours)
    quiet(function() mgr:onHourlyTick(hours) end)
end

group("E0 entry", function()
    g_server, g_client = { broadcastEvent = function() end }, nil
    setClock(4, 15, 0, 30)
    quiet(function() Mission00.load(mission) end)
    quiet(function() Mission00.loadMission00Finished(mission) end)
    quiet(function() Mission00.onStartMission(mission) end)
    mgr = mission.cropStressManager
    quiet(function() mgr.soilSystem:enumerateFields() end)
    quiet(function() mgr:buildFieldMap() end)
    mission.isMissionStarted = true
    mgr.lastFieldMapDay = env.currentDay
    T.ok("E0 [reached] main.lua built the manager and field 7 is tracked",
        mgr ~= nil and mgr.soilSystem.fieldData[7] ~= nil and mgr.fieldById[7] == FIELD7)
    T.eq("E0 field 7 is loam", mgr.soilSystem.fieldData[7].soilType, "loamy")
    T.near("E0 maize at full cover has Kcb 1.15", CropCoefficient.forField(mgr.fieldById, 7), 1.15, 1e-12)
end)

local function atFc() quiet(function() mgr.soilSystem:setMoisture(7, 0.8) end) end

group("E1 one day of demand at field capacity", function()
    setClock(4, 15, 0, 30)
    SKY.tMin, SKY.tMax, SKY.rain = 17, 26, 0
    atFc()
    local before = waterMm(7)
    for _ = 1, 24 do tick(1) end
    local lost = before - waterMm(7)
    local f = W.timeFactor(30)
    T.ok("E1 loam at FC, 15 June, 17/26 C, maize Kcb 1.15, 30 days per period: one game day takes 4.63 x 1.075 x f mm (within 1%)",
        math.abs(lost - 4.63 * 1.075 * f) / (4.63 * 1.075 * f) < 0.01, string.format("lost %.3f mm, want %.3f", lost, 4.63 * 1.075 * f))
end)

group("E2 the month length", function()
    -- One game day at 30, 10 and 3 days per period stands for 1, 3 and 10 real days
    -- from 1 June: f x the same real-day demand (the sun moves little in 10 days).
    local real
    for _, dpp in ipairs({ 30, 10, 3 }) do
        setClock(4, 1, 0, dpp)
        mgr.soilSystem._lastSettledDay = env.currentMonotonicDay
        SKY.tMin, SKY.tMax, SKY.rain = 17, 26, 0
        atFc()
        local before = waterMm(7)
        for _ = 1, 24 do tick(1) end
        local lost = before - waterMm(7)
        local perReal = lost / W.timeFactor(dpp)
        if real == nil then real = perReal end
        T.ok("E2 one game day at " .. dpp .. " days per period takes f x the real-day demand (within 1%)",
            math.abs(perReal - real) / real < 0.01, string.format("%.3f mm per real day vs %.3f", perReal, real))
    end
    -- One game month (June) at 1 day per period and at 28: the same mm. A 17/22
    -- window takes about 110 mm in the month, less than the 155 mm at field
    -- capacity, so the store never runs empty and nothing drains.
    local month = {}
    for _, dpp in ipairs({ 1, 28 }) do
        setClock(4, 1, 0, dpp)
        SKY.tMin, SKY.tMax = 17, 22
        atFc()
        local before = waterMm(7)
        for _ = 1, dpp * 24 do tick(1) end
        month[dpp] = before - waterMm(7)
    end
    T.ok("E2 one game month moves the same mm at 1 and at 28 days per period (within 1%)",
        math.abs(month[1] - month[28]) / month[28] < 0.01, string.format("%.1f vs %.1f mm", month[1], month[28]))
end)

group("E3 rain", function()
    -- Night (no sun, no demand): only the rain moves the water.
    setClock(4, 15, 1, 10)
    atFc()
    quiet(function() mgr.soilSystem:setMoisture(7, 0.3) end)
    SKY.rain, SKY.hail = 1.0, 0
    local before = waterMm(7)
    tick(1)
    local gained = waterMm(7) - before
    SKY.rain = 0
    T.near("E3 one night hour at rain scale 1.0, 10 days per period, adds 2.3 x f mm", gained, 2.3 * W.timeFactor(10), 1e-6)
    -- Hail: the guard holds even when the rain read says it rains.
    setClock(4, 15, 1, 10)
    quiet(function() mgr.soilSystem:setMoisture(7, 0.3) end)
    SKY.rain, SKY.hail = 1.0, 1.0
    before = waterMm(7)
    tick(1)
    T.near("E3 a hail hour adds nothing", waterMm(7) - before, 0.0, 1e-9)
    SKY.rain, SKY.hail = 0, 0
end)

group("E4 drainage above field capacity", function()
    -- A flat window (17/17) gives no demand at any hour, so only drainage moves.
    setClock(4, 15, 0, 30)
    SKY.tMin, SKY.tMax, SKY.rain = 17, 17, 0
    local soil = W.SOILS.loamy
    quiet(function() mgr.soilSystem:setMoisture(7, W.mmToValue(soil.tawMm + 100, soil)) end)
    local f = W.timeFactor(30)
    for _ = 1, 12 do tick(1) end
    local above = waterMm(7) - soil.tawMm
    T.near("E4 100 mm above FC on loam: after 12 game hours (12 x f real hours) 100 x exp(-12 f / 12) mm stay",
        above, 100 * math.exp(-12 * f / 12), 1e-6)
    SKY.tMin, SKY.tMax = 17, 26
end)

group("E15 no ET multiplier in the water path", function()
    local function dayLoss()
        setClock(4, 15, 0, 30)
        atFc()
        local before = waterMm(7)
        for _ = 1, 24 do tick(1) end
        return before - waterMm(7)
    end
    local s = mgr.settings
    s.difficulty, s.evapotranspiration = "normal", "normal"
    quiet(function() mgr:applySettings() end)
    local normal = dayLoss()
    s.difficulty, s.evapotranspiration = "hard", "fast"
    quiet(function() mgr:applySettings() end)
    local hard = dayLoss()
    s.difficulty, s.evapotranspiration = "easy", "slow"
    quiet(function() mgr:applySettings() end)
    local easy = dayLoss()
    s.difficulty, s.evapotranspiration = "normal", "normal"
    quiet(function() mgr:applySettings() end)
    T.near("E15 hard difficulty and fast evapotranspiration take the same water as normal", hard, normal, 1e-9)
    T.near("E15 easy and slow take the same water as normal", easy, normal, 1e-9)
    T.ok("E15 the hourly multiplier of the old drying model is gone", WeatherIntegration.getHourlyEvapMultiplier == nil)
end)

group("E16 a long tick", function()
    SKY.tMin, SKY.tMax, SKY.rain = 17, 26, 0
    setClock(4, 15, 22, 30)
    atFc()
    local b1 = waterMm(7)
    for _ = 1, 9 do tick(1) end
    local nineOnes = b1 - waterMm(7)
    setClock(4, 15, 22, 30)
    atFc()
    local b2 = waterMm(7)
    tick(9)
    local oneNine = b2 - waterMm(7)
    T.ok("E16 one 9-hour tick 22:00-07:00 takes the same water as nine 1-hour ticks (within 1%)",
        nineOnes > 0 and math.abs(oneNine - nineOnes) / nineOnes < 0.01,
        string.format("%.4f vs %.4f", oneNine, nineOnes))
    setClock(4, 16, 9, 30)
    atFc()
    local b3 = waterMm(7)
    for _ = 1, 12 do tick(1) end
    local twelveOnes = b3 - waterMm(7)
    setClock(4, 16, 9, 30)
    atFc()
    local b4 = waterMm(7)
    tick(12)
    local oneTwelve = b4 - waterMm(7)
    T.ok("E16 one 12-hour tick 09:00-21:00 takes the same water as twelve 1-hour ticks (within 1%)",
        math.abs(oneTwelve - twelveOnes) / twelveOnes < 0.01, string.format("%.4f vs %.4f", oneTwelve, twelveOnes))
end)

group("E17 no temperature window", function()
    -- A fresh weather poller with no window: the 24-hour reads, then the season means.
    local wi = WeatherIntegration.new(mgr)
    SKY.window = false
    setClock(4, 15, 0, 30)
    LOG = {}
    SKY.temp = 20
    quiet(function() wi:update() end)
    local tMin, tMax, source = wi:getTemperatureWindow()
    T.eq("E17 with fewer than 12 hourly reads: the season means (summer 17.0 / 26.1)", tMin, 17.0)
    T.eq("E17 and the max", tMax, 26.1)
    T.eq("E17 the source says so", source, "SEASON")
    for h = 1, 12 do
        advance(1)
        SKY.temp = 10 + h
        quiet(function() wi:update() end)
    end
    tMin, tMax, source = wi:getTemperatureWindow()
    T.eq("E17 with 12 or more reads: the min of the last 24 reads", tMin, 11)
    T.eq("E17 and the max", tMax, 22)
    T.eq("E17 the source is the hourly reads", source, "READS")
    T.eq("E17 one warning per session, not one per hour", logCount("temperature window"), 1)
    SKY.window = true
    SKY.temp = 21
    quiet(function() wi:update() end)
    tMin, tMax, source = wi:getTemperatureWindow()
    T.ok("E17 the live window wins when it is back", tMin == 17 and tMax == 26 and source == "WINDOW")
    -- The manager's own poller: demand does not fall to 0 without a window. (Its
    -- hourly reads here are all one temperature, so they are cleared: the season
    -- means then stand in.)
    SKY.window = false
    mgr.weatherIntegration.temperatureReads = {}
    setClock(4, 15, 12, 30)
    atFc()
    local before = waterMm(7)
    tick(1)
    SKY.window = true
    T.ok("E17 a nil window does not give ET0 0 at noon", before - waterMm(7) > 0)
end)

group("E19 the cell store crosses field capacity exactly", function()
    setClock(4, 15, 1, 3)
    SKY.tMin, SKY.tMax = 17, 17          -- no demand
    atFc()
    local soil = mgr.soilSystem
    soil._lastSettledDay = env.currentMonotonicDay   -- no daily settle in this hour
    quiet(function() soil:_writeCell(7, 3, 4, 0.78) end)
    quiet(function() soil:_writeCell(7, 3, 5, 0.40) end)
    local f = W.timeFactor(3)
    SKY.rain = 10 / (2.3 * f)            -- 10 mm in one hour
    tick(1)
    SKY.rain = 0
    local d = soil.fieldData[7]
    local c = d.cells[3][4].moisture
    -- 10 mm in, then one hour of drainage of the part above FC.
    local toFc = (0.8 - 0.78) / 0.8 * 155
    local above = (10 - toFc) * math.exp(-f / 12)
    T.near("E19 10 mm into a loam cell at 0.78 ends at 0.80 + 0.2 x (the rest, after one hour's drainage) / 213",
        c, 0.8 + 0.2 * above / 213, 1e-9)
    T.near("E19 a cell at 0.40 gains 10 mm below FC", d.cells[3][5].moisture, 0.40 + 0.8 * 10 / 155, 1e-9)
    T.near("E19 the field value is the mean of its cells", d.moisture, d.cellSum / d.cellCount, 1e-12)
    d.cells, d.cellSum, d.cellCount = {}, 0, 0
    SKY.tMin, SKY.tMax = 17, 26
end)

group("E12 the debug line", function()
    setClock(4, 15, 12, 30)
    atFc()
    mgr.debugMode = true
    LOG = {}
    tick(1)
    mgr.debugMode = false
    local found = false
    for _, line in ipairs(LOG) do
        if line:find("rain [%d%.]+ mm") and line:find("ET0 [%d%.]+ mm") and line:find("ETc [%d%.]+ mm")
           and line:find("drain [%d%.]+ mm") and line:find("W [%d%.]+ mm / TAW 155") then
            found = true
        end
    end
    T.ok("E12 the hourly debug line says rain, ET0, ETc, drainage and W / TAW in mm", found)
end)

group("E20 the heat-wave simulation dries a whole day of sun per day, hour by hour", function()
    setClock(4, 15, 1, 30)                      -- night: the current hour has no sun
    atFc()
    local before = waterMm(7)
    local ran
    quiet(function() ran = mgr:runHeatSimulation(1) end)
    local lost = before - waterMm(7)
    local day = mgr.weatherIntegration:getReferenceEtDayMm(26, 38) * 1.075 * W.timeFactor(30)
    T.ok("E20 [reached] the simulation ran", ran == true)
    T.ok("E20 one simulated day takes the heat day's demand (within 1%), not 24 copies of a night hour",
        math.abs(lost - day) / day < 0.01, string.format("%.2f vs %.2f mm", lost, day))
    T.eq("E20 the flat demand is gone after the simulation", mgr.weatherIntegration.simulatedEtPerRealHour, nil)
end)

group("E21 the forecast adds no rain in a season whose weather has none", function()
    setClock(4, 15, 1, 30)
    local dry = { weight = 1, variations = { { weight = 1, minHours = 6, maxHours = 12, minTemperature = 20,
        maxTemperature = 30, rain = { rainfallScale = 0, hailfallScale = 0, snowfallScale = 0 } } } }
    env.weather.weatherObjects = { { dry }, { dry }, { dry }, { dry } }
    local wi = mgr.weatherIntegration
    wi.seasonWindows = nil
    quiet(function() mgr.soilSystem:setMoisture(7, 0.6) end)
    local proj
    quiet(function() proj = wi:getMoistureForecast(7, 5) end)
    T.ok("E21 day 3 to 5 only dry (no rain from a fallback constant)", proj ~= nil and proj[4] < proj[3] and proj[5] < proj[4],
        proj and string.format("%.3f %.3f %.3f", proj[3], proj[4], proj[5]) or "nil")
    env.weather.weatherObjects = nil
    wi.seasonWindows = nil
end)

group("E12b the whole-year bench (criterion 12)", function()
    -- One game year of base-map weather drawn by the spec's reference simulation,
    -- played through the manager's hourly tick. Kcb is the trace's constant.
    local tr = SCS273Trace
    env.daylight.latitude = tr.latitude
    local realForField = CropCoefficient.forField
    CropCoefficient.forField = function() return tr.kcb end
    setClock(1, 1, 0, tr.dpp)
    atFc()
    local sums, counts = {}, {}
    local slot, left = 1, tr.slots[1][1]
    local hoursInYear = 12 * tr.dpp * 24
    for _ = 1, hoursInYear do
        local s = tr.slots[slot]
        -- The hour that elapses carries this slot's weather.
        SKY.rain, SKY.snow, SKY.tMin, SKY.tMax = s[2], s[3], s[4], s[5]
        local p = env.currentPeriod
        tick(1)
        local v = mgr.soilSystem:getMoisture(7)
        sums[p] = (sums[p] or 0) + v
        counts[p] = (counts[p] or 0) + 1
        left = left - 1
        if left == 0 and slot < #tr.slots then slot = slot + 1; left = tr.slots[slot][1] end
    end
    CropCoefficient.forField = realForField
    env.daylight.latitude = 40.6
    SKY.rain, SKY.snow, SKY.tMin, SKY.tMax = 0, 0, 17, 26
    local worst, worstP = 0, 0
    for p = 1, 12 do
        local mean = sums[p] / counts[p]
        local diff = math.abs(mean - tr.monthly[p])
        if diff > worst then worst, worstP = diff, p end
    end
    T.ok("C12 every monthly mean within 0.02 of the reference simulation (worst period " .. worstP .. ")",
        worst <= 0.02, string.format("%.4f", worst))
end)

g_server, g_client, g_fruitTypeManager, FieldState = nil, nil, nil, nil
