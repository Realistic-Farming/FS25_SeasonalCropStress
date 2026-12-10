-- ============================================================
-- WinterWater.lua  (SCS water part C, #275)
--
-- One snow pack (mm of water) and one frost index (C-days) for the whole map.
-- Snow, melt and frost are weather, so every field gets the same.
--
--   snow hour:   0.34 mm x snowfall scale per real hour; rain above +1 C
--   pack loss:   0.4 mm per real day while there is a pack
--   melt:        3.0 mm per C per real day above 0 C
--   frost index: LISFLOOD (Molnau and Bissell form), solved exactly over the
--                step, cap 57, frozen above 56
--
-- "Real hours" are game hours x f (part A's time factor), so a game month holds
-- a real month of winter at every month length.
--
-- The server computes; a client holds only what CropStressWinterStateEvent
-- brought. CropStressManager:onHourlyTick calls tick() once per live tick,
-- before the irrigation block. SoilMoistureSystem:hourlyUpdate never calls it,
-- so the heat-wave simulation neither melts the pack nor thaws the ground.
-- ============================================================

WinterWater = {}
local WinterWater_mt = { __index = WinterWater }

WinterWater.SNOW_MM_PER_REAL_HOUR = 0.34
WinterWater.RAIN_ABOVE_C          = 1.0
WinterWater.MELT_MM_PER_C_DAY     = 3.0
WinterWater.PACK_LOSS_MM_PER_DAY  = 0.4
WinterWater.COVER_ABOVE_MM        = 0.5
WinterWater.FROST_DECAY_PER_DAY   = 0.03
-- 0.4 x K 0.57 per cm of snow, at snow density 0.45 (4.5 mm of water per cm).
WinterWater.FROST_INSULATION_PER_MM = 0.4 * 0.57 / 4.5
WinterWater.FROZEN_ABOVE          = 56
WinterWater.FROST_CAP             = 57

local function csLog(msg)
    if g_logManager ~= nil then g_logManager:devInfo("[CropStress]", msg)
    else print("[CropStress] " .. tostring(msg)) end
end

local function finite(v)
    return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

function WinterWater.new(manager)
    local self = setmetatable({}, WinterWater_mt)
    self.manager = manager
    self.snowWaterMm = 0
    self.frostIndex = 0
    self.lastHourMeltMm = 0     -- melt of the last game hour (HUD, consultant)
    self.lastTickMeltMm = 0
    self.live = false           -- server: a tick has run since the load
    self.netReceived = false    -- client: an event has arrived
    self.netFrozen = false
    self.forecastCache = nil
    self.seasonStats = {}
    self.lastSent = nil
    return self
end

function WinterWater:isCovered()
    return self.snowWaterMm > WinterWater.COVER_ABOVE_MM
end

function WinterWater:isFrozen()
    if g_server == nil then return self.netFrozen == true end
    return self.frostIndex > WinterWater.FROZEN_ABOVE
end

--- The temperature of an hour of the day on the window's curve: warmest at
--- 15:00, coldest at 03:00 (probe P-C2: the engine within 1.5 C).
function WinterWater.dayCurveTemp(tMin, tMax, hourOfDay)
    return (tMin + tMax) / 2 + (tMax - tMin) / 2 * math.cos(2 * math.pi * (hourOfDay - 15) / 24)
end

--- One game hour's precipitation of a snow slot: onto the pack, or rain above
--- +1 C. Returns the rain mm.
function WinterWater:addPrecipitation(snowScale, tempC, realHours)
    if not finite(snowScale) or snowScale <= 0 then return 0 end
    local mm = WinterWater.SNOW_MM_PER_REAL_HOUR * snowScale * math.max(0, realHours)
    if tempC > WinterWater.RAIN_ABOVE_C then return mm end
    self.snowWaterMm = self.snowWaterMm + mm
    return 0
end

--- The frost index over `realHours` at one temperature, with the current pack.
--- The exact solution for a constant temperature, so a long step stays finite.
function WinterWater:stepFrost(tempC, realHours)
    local k = WinterWater.FROST_DECAY_PER_DAY
    local keep = math.exp(-k * math.max(0, realHours) / 24)
    local drive = tempC * math.exp(-WinterWater.FROST_INSULATION_PER_MM * self.snowWaterMm)
    local f = self.frostIndex * keep - drive * (1 - keep) / k
    self.frostIndex = math.max(0, math.min(WinterWater.FROST_CAP, f))
end

--- Pack loss, melt and frost over `realHours` at one temperature. Returns the melt.
function WinterWater:step(tempC, realHours)
    local melt = 0
    if self.snowWaterMm > 0 then
        local loss = WinterWater.PACK_LOSS_MM_PER_DAY * realHours / 24
        self.snowWaterMm = math.max(0, self.snowWaterMm - loss)
        if tempC > 0 then
            melt = math.min(self.snowWaterMm, WinterWater.MELT_MM_PER_C_DAY / 24 * tempC * realHours)
            self.snowWaterMm = self.snowWaterMm - melt
        end
    end
    self:stepFrost(tempC, realHours)
    return melt
end

--- One game hour (`f` real hours) of one sky, in steps of at most one real
--- hour, so the pack that insulates and melts is the same at every month length.
--- Returns rain mm, melt mm, then the parts of each that fell on open (not
--- frozen) ground, then the share of the hour the ground was frozen.
function WinterWater:gameHour(snowScale, tempC, f)
    local n = math.max(1, math.ceil(f - 1e-9))
    local rain, melt, openRain, openMelt, shut = 0, 0, 0, 0, 0
    for _ = 1, n do
        local r = self:addPrecipitation(snowScale, tempC, f / n)
        local m = self:step(tempC, f / n)
        rain, melt = rain + r, melt + m
        if self.frostIndex > WinterWater.FROZEN_ABOVE then
            shut = shut + 1
        else
            openRain, openMelt = openRain + r, openMelt + m
        end
    end
    return rain, melt, openRain, openMelt, shut / n
end

-- ============================================================
-- THE MAP'S WEATHER TABLE
-- ============================================================

--- A season's expected winter water per real hour from the map's weather
--- objects, each variation weighted as the engine draws it, on its day curve:
--- { scaleMean, rainMm (snow above +1 C), packMm, meltDeg (mean of T above 0) }.
--- nil when the table cannot be read.
function WinterWater.readSeasonStats(weather, season)
    if type(weather) ~= "table" or type(weather.weatherObjects) ~= "table" then return nil end
    local objs = weather.weatherObjects[season + 1]
    if type(objs) ~= "table" then return nil end
    local objTotal = 0
    for _, o in ipairs(objs) do objTotal = objTotal + (tonumber(o.weight) or 0) end
    local sumW, scale, rain, pack, deg = 0, 0, 0, 0, 0
    for _, o in ipairs(objs) do
        local ow = tonumber(o.weight) or 0
        if type(o.variations) == "table" and ow > 0 and objTotal > 0 then
            local varTotal = 0
            for _, v in ipairs(o.variations) do varTotal = varTotal + (tonumber(v.weight) or 0) end
            for _, v in ipairs(o.variations) do
                local vw = tonumber(v.weight) or 0
                local hours = ((tonumber(v.minHours) or 0) + (tonumber(v.maxHours) or 0)) / 2
                local tMin, tMax = tonumber(v.minTemperature), tonumber(v.maxTemperature)
                if varTotal > 0 and vw > 0 and hours > 0 and tMin ~= nil and tMax ~= nil then
                    local w = (ow / objTotal) * (vw / varTotal) * hours / 24
                    local s = type(v.rain) == "table" and tonumber(v.rain.snowfallScale) or 0
                    for h = 0, 23 do
                        local t = WinterWater.dayCurveTemp(tMin, tMax, h)
                        sumW = sumW + w
                        scale = scale + w * s
                        if t > WinterWater.RAIN_ABOVE_C then rain = rain + w * s else pack = pack + w * s end
                        deg = deg + w * math.max(0, t)
                    end
                end
            end
        end
    end
    if sumW <= 0 then return nil end
    return {
        scaleMean = scale / sumW,
        rainMm = WinterWater.SNOW_MM_PER_REAL_HOUR * rain / sumW,
        packMm = WinterWater.SNOW_MM_PER_REAL_HOUR * pack / sumW,
        meltDeg = deg / sumW,
    }
end

local function engineWeather()
    local env = g_currentMission ~= nil and g_currentMission.environment or nil
    return env ~= nil and env.weather or nil, env
end

--- The season's stats, cached; nil when the table is unreadable.
function WinterWater:getSeasonStats(season)
    local s = self.seasonStats[season]
    if s == nil then
        s = WinterWater.readSeasonStats((engineWeather()), season)
        self.seasonStats[season] = s
    end
    return s
end

--- One log line on a map whose table has no snow slot in any season.
function WinterWater:_checkSnowSlots()
    if self.noSnowLogged ~= nil then return end
    local any, read = false, 0
    for season = 0, 3 do
        local s = self:getSeasonStats(season)
        if s ~= nil then
            read = read + 1
            if s.scaleMean > 0 then any = true end
        end
    end
    if read < 4 then return end
    self.noSnowLogged = not any
    if not any then
        csLog("WinterWater: no snow slots on this map: winter water comes from the rain slots")
    end
end

-- ============================================================
-- THE FORECAST SLOTS (snow hours inside a sleep or a time skip)
-- ============================================================

--- A copy of the engine's forecast slots: { start, stop (absolute game hours),
--- scale, tMin, tMax (the slot's own temperature range) }. nil when there are none to read.
function WinterWater.snapshotForecast()
    local weather = engineWeather()
    if weather == nil or type(weather.forecastItems) ~= "table" then return nil end
    local out = {}
    for _, it in ipairs(weather.forecastItems) do
        if type(it) == "table" and finite(it.startDay) and finite(it.startDayTime) and finite(it.duration) then
            local variation
            if type(weather.getForecastInstanceVariation) == "function" then
                local ok, v = pcall(weather.getForecastInstanceVariation, weather, it)
                if ok then variation = v end
            end
            if type(variation) == "table" then
                local start = it.startDay * 24 + it.startDayTime / 3600000
                out[#out + 1] = {
                    start = start,
                    stop = start + it.duration / 3600000,
                    scale = type(variation.rain) == "table" and tonumber(variation.rain.snowfallScale) or 0,
                    tMin = tonumber(variation.minTemperature),
                    tMax = tonumber(variation.maxTemperature),
                }
            end
        end
    end
    return (#out > 0) and out or nil
end

local function slotAt(slots, absHour)
    if slots == nil then return nil end
    for _, s in ipairs(slots) do
        if absHour >= s.start and absHour < s.stop then return s end
    end
    return nil
end

-- ============================================================
-- THE TICK (server)
-- ============================================================

--- One live SCS tick of `hours` game hours. Returns what part B needs:
--- { rainMm, meltMm (water on open ground), shutMm (water that met frozen
---   ground), shutShare (share of the span frozen), rainShare (share of the
---   span without forecast snow, for part A's rain), snowCover, frozen }.
--- A one-hour tick reads the current sky. A longer one (sleep, time skip) holds
--- one sky reading, so each hour takes its snow and its temperature range from
--- the forecast slots cached at the last one-hour tick (then the live slots),
--- on the day curve. An hour no slot covers takes the current window and the
--- season's mean snow share.
function WinterWater:tick(wi, hours, f)
    hours = math.max(1, math.floor(hours or 1))
    local _, env = engineWeather()
    self:_checkSnowSlots()

    local tMin, tMax = wi:getTemperatureWindow()
    local endHour = env ~= nil and ((env.currentMonotonicDay or 0) * 24 + (env.currentHour or 0)) or 0
    local live, stats
    if hours > 1 then
        live = WinterWater.snapshotForecast()
        stats = self:getSeasonStats(wi:getSeasonOfPeriod())
    end

    local rainMm, meltMm, openRainMm, openMeltMm, waterMm, tempSum = 0, 0, 0, 0, 0, 0
    local shutSum, coveredHours, snowHours = 0, 0, 0
    for j = 1, hours do
        local scale, temp
        if hours == 1 then
            scale = wi.snowScale or 0
            temp = finite(wi.currentTemp) and wi.currentTemp or (tMin + tMax) / 2
        else
            local abs = endHour - (hours - j + 1)
            local slot = slotAt(self.forecastCache, abs + 0.5) or slotAt(live, abs + 0.5)
            local lo, hi = tMin, tMax
            if slot ~= nil and slot.tMin ~= nil and slot.tMax ~= nil then lo, hi = slot.tMin, slot.tMax end
            temp = WinterWater.dayCurveTemp(lo, hi, (abs + 0.5) % 24)   -- the hour's middle, as the slot is read
            if slot ~= nil then scale = slot.scale else scale = (stats ~= nil and stats.scaleMean) or 0 end
            -- The engine counts no rain in any hour with a snow scale above 0
            -- (WaterBalance.rainMm), so a slot with snow takes the whole hour from
            -- part A's rain; with no slot the hour counts as the season's snow share.
            if slot ~= nil then
                if scale > 0 then snowHours = snowHours + 1 end
            else
                snowHours = snowHours + math.max(0, math.min(1, scale))
            end
        end
        waterMm = waterMm + WinterWater.SNOW_MM_PER_REAL_HOUR * scale * f
        tempSum = tempSum + temp
        local rain, melt, openRain, openMelt, shut = self:gameHour(scale, temp, f)
        rainMm, meltMm = rainMm + rain, meltMm + melt
        openRainMm, openMeltMm = openRainMm + openRain, openMeltMm + openMelt
        shutSum = shutSum + shut
        if self:isCovered() then coveredHours = coveredHours + 1 end
        self.lastHourMeltMm = melt
    end
    self.lastTickMeltMm = meltMm
    self.forecastCache = WinterWater.snapshotForecast()
    self.live = true

    if self.manager ~= nil and self.manager.debugMode then
        csLog(string.format("WinterWater: snow %.2f mm, T %.1f C, rain %.2f mm, pack %.2f mm, melt %.2f mm, "
            .. "F %.1f, frozen %s (%dh, f=%.2f)", waterMm, tempSum / hours, rainMm, self.snowWaterMm, meltMm,
            self.frostIndex, tostring(self:isFrozen()), hours, f))
    end
    local shutShare = shutSum / hours
    return { rainMm = openRainMm, meltMm = openMeltMm,
             shutMm = (rainMm - openRainMm) + (meltMm - openMeltMm),
             shutShare = shutShare, rainShare = 1 - snowHours / hours,
             snowCover = coveredHours * 2 > hours, frozen = shutShare > 1 - 1e-9 }
end

-- ============================================================
-- STATE: console, load, sync
-- ============================================================

function WinterWater:setSnowWater(mm)
    if not finite(mm) then return nil end
    self.snowWaterMm = math.max(0, mm)
    return self.snowWaterMm
end

function WinterWater:setFrostIndex(f)
    if not finite(f) then return nil end
    self.frostIndex = math.max(0, math.min(WinterWater.FROST_CAP, f))
    return self.frostIndex
end

function WinterWater:reset()
    self.snowWaterMm, self.frostIndex, self.lastHourMeltMm, self.lastTickMeltMm = 0, 0, 0, 0
    self.forecastCache, self.lastSent, self.live = nil, nil, false
end

--- The loaded save's winter state. A save without it starts at 0 and 0.
function WinterWater:restore(snap)
    self:reset()
    if type(snap) ~= "table" then return end
    local pack, frost = tonumber(snap.snowWaterMm), tonumber(snap.frostIndex)
    if pack == nil and frost == nil then
        csLog("WinterWater: the save has no snow water or frost index; both start at 0")
        return
    end
    self:setSnowWater(pack or 0)
    self:setFrostIndex(frost or 0)
end

function WinterWater:newStateEvent()
    return CropStressWinterStateEvent.new(self.snowWaterMm, self.lastHourMeltMm, self:isFrozen())
end

--- Server: send to the clients when the pack moved 1 mm or crossed the HUD's
--- 0.5 mm, the last hour's melt crossed 1 mm, or the frozen flag flipped.
function WinterWater:publish()
    if g_server == nil or CropStressWinterStateEvent == nil then return false end
    local now = { pack = self.snowWaterMm, melt = self.lastHourMeltMm, frozen = self:isFrozen() }
    local last = self.lastSent
    local cover = WinterWater.COVER_ABOVE_MM
    if last ~= nil
       and math.abs(now.pack - last.pack) < 1
       and (now.pack > cover) == (last.pack > cover)
       and (now.melt > 1) == (last.melt > 1)
       and now.frozen == last.frozen then
        return false
    end
    self.lastSent = now
    g_server:broadcastEvent(self:newStateEvent())
    return true
end

function WinterWater:applyNetState(pack, melt, frozen)
    self.snowWaterMm = finite(pack) and math.max(0, pack) or 0
    self.lastHourMeltMm = finite(melt) and math.max(0, melt) or 0
    self.netFrozen = frozen == true
    self.netReceived = true
end
