-- ============================================================
-- WeatherIntegration.lua
-- Bridges FS25's environment/weather API to the moisture system.
-- Polled every in-game hour by CropStressManager:onHourlyTick().
--
-- Does NOT subscribe to MessageType events (FS25 event IDs are
-- integer-mapped and may differ by version). Instead, polls the
-- weather state directly — reliable and version-agnostic.
--
-- OPTIONAL MOD INTEGRATION:
-- - FS25_RealisticWeather: Detected at runtime, uses enhanced temperature/rain if present
-- ============================================================

-- Export to the global environment so other modules can access it.
-- getfenv(0) writes to the shared mod-global table, which is required because
-- plain module-level assignments stay in this file's local scope in FS25.
WeatherIntegration = WeatherIntegration or {}
WeatherIntegration.__index = WeatherIntegration
getfenv(0)["WeatherIntegration"] = WeatherIntegration

print("[CropStress] WeatherIntegration module loaded")

-- Season indices (matches g_currentMission.environment.currentSeason)
WeatherIntegration.SEASON_SPRING = 0
WeatherIntegration.SEASON_SUMMER = 1
WeatherIntegration.SEASON_AUTUMN = 2
WeatherIntegration.SEASON_WINTER = 3

-- Season display names (English — UI uses i18n keys)
WeatherIntegration.SEASON_NAMES = { [0]="Spring", [1]="Summer", [2]="Autumn", [3]="Winter" }

-- SCS-273: the day window and its fallbacks. The live window is
-- environment.weather:getCurrentMinMaxTemperatures() (two numbers in every hour
-- of the 2026-12-06 probe). Without it: the min and max of the last 24 hourly
-- temperature reads; with fewer than 12 reads, the season's time-weighted mean
-- window from the map's weather objects (else WaterBalance.SEASON_WINDOWS).
WeatherIntegration.WINDOW_READS_KEPT = 24
WeatherIntegration.WINDOW_READS_MIN  = 12

-- Latitude when the map gives none (the base maps' latitude, degrees north).
WeatherIntegration.DEFAULT_LATITUDE = 40.6

-- ============================================================
-- LOGGING HELPER
-- ============================================================
local function csLog(msg)
    if g_logManager ~= nil then
        g_logManager:devInfo("[CropStress]", msg)
    else
        print("[CropStress] " .. tostring(msg))
    end
end

function WeatherIntegration.new(manager)
    local self = setmetatable({}, WeatherIntegration)
    self.manager = manager

    -- Cached state (updated each hourly poll)
    self.currentTemp     = 15.0   -- degrees Celsius
    -- #248: true when the last poll had no reading (currentTemp then holds 15.0;
    -- csSimulateHeat can override currentTemp without changing this flag). Heat and
    -- frost stress read getMeasuredTemp, which is nil in that case.
    self.currentTempDefaulted = true
    self.currentSeason   = WeatherIntegration.SEASON_SPRING
    self.currentHumidity = 0.5    -- 0.0-1.0
    self.currentHumidityDefaulted = true  -- [SCS-021] until a real read proves otherwise

    -- Rain state: rainScale is the FS25 normalized rain intensity (0.0-1.0)
    self.rainScale        = 0.0
    self.isRaining        = false
    -- SCS-273: hail and snow scales of the current slot (rain then brings no water).
    self.hailScale        = 0.0
    self.snowScale        = 0.0

    -- SCS-046 RAIN KEY SENSOR. A center-pivot rain key watches current rain at
    -- that machine. The read is WeatherGuard-first, base-game second, UNAVAILABLE
    -- only when both routes fail. It never treats nil as zero or dry.
    self.rainKeyInputState  = "UNAVAILABLE"  -- "OK" | "UNAVAILABLE"
    self.rainKeyRainScale   = 0.0            -- normalized intensity (0.0-1.0)
    self.rainKeyIsRaining   = false

    -- SCS-273: rain in mm per real hour this hour (2.3 x rain scale while it
    -- rains; 0 in hail and snow hours).
    self.rainMmPerRealHour = 0.0

    -- SCS-273: the day window (min, max C) and where it came from
    -- ("WINDOW" | "READS" | "SEASON"), the last 24 hourly temperature reads, and
    -- the season windows read from the map's weather objects (nil until read).
    self.tempWindowMin, self.tempWindowMax, self.tempWindowSource = nil, nil, nil
    self.temperatureReads = {}
    self.seasonWindows = nil
    self._windowWarned = false

    -- Optional mod integration flags
    self.realisticWeatherActive = false

    self.isInitialized = false
    return self
end

function WeatherIntegration:initialize()
    if g_currentMission == nil then
        csLog("WeatherIntegration: g_currentMission nil at init")
        return
    end

    -- Detect optional mods
    self:detectOptionalMods()

    -- Do an immediate poll to populate cached values
    self:update()
    self.isInitialized = true

    -- SEASON_NAMES is 0-indexed. currentSeason is normalised in update() so the
    -- lookup is always valid here (no more "Season=?" in the log).
    csLog(string.format(
        "WeatherIntegration initialized. Season=%s Temp=%.1f°C Rain=%s%s",
        WeatherIntegration.SEASON_NAMES[self.currentSeason] or tostring(self.currentSeason),
        self.currentTemp,
        tostring(self.isRaining),
        self.realisticWeatherActive and " (RealisticWeather)" or ""
    ))
end

-- ============================================================
-- OPTIONAL MOD DETECTION
-- ============================================================
function WeatherIntegration:detectOptionalMods()
    -- FS25_RealisticWeather detection. The mod publishes the bare global
    -- g_realisticWeather (RealisticWeather.lua:109); whether that bare global is
    -- visible here depends on the engine's mod-environment scoping, so probe every
    -- surface the handle could live on (_rwHandle) and log which one matched, so a
    -- csDebugLog session can confirm the real cross-mod path.
    if self:_rwHandle() ~= nil then
        self.realisticWeatherActive = true
        csLog(string.format("FS25_RealisticWeather detected (%s) - using enhanced weather data", self._rwSurface))
    end
end

-- FS25_RealisticWeather handle resolution. Probes every surface the handle could
-- live on in order: the bare global, the g_currentMission bridge (the ecosystem's
-- delegate-when-present shape), then getfenv(0). Falls back to the g_weatherSystem
-- family the same way. g_weatherSystem may be a vanilla global on some builds, but
-- the RW-path reads fail safe to vanilla when its API is absent, so a false
-- positive here is harmless. Records which surface matched on self._rwSurface.
function WeatherIntegration:_rwHandle()
    local surface, h
    h = g_realisticWeather
    if h ~= nil then surface = "g_realisticWeather" end
    if h == nil and g_currentMission ~= nil and g_currentMission.realisticWeather ~= nil then
        h = g_currentMission.realisticWeather
        surface = "g_currentMission.realisticWeather"
    end
    if h == nil and getfenv ~= nil and getfenv(0) ~= nil and getfenv(0).g_realisticWeather ~= nil then
        h = getfenv(0).g_realisticWeather
        surface = "getfenv(0).g_realisticWeather"
    end
    if h == nil then
        h = g_weatherSystem
        if h ~= nil then surface = "g_weatherSystem" end
    end
    if h == nil and g_currentMission ~= nil and g_currentMission.weatherSystem ~= nil then
        h = g_currentMission.weatherSystem
        surface = "g_currentMission.weatherSystem"
    end
    if h == nil and getfenv ~= nil and getfenv(0) ~= nil and getfenv(0).g_weatherSystem ~= nil then
        h = getfenv(0).g_weatherSystem
        surface = "getfenv(0).g_weatherSystem"
    end
    self._rwSurface = surface or "none"
    return h
end

-- Called every in-game hour by CropStressManager:onHourlyTick()
function WeatherIntegration:update()
    if g_currentMission == nil then return end
    local env = g_currentMission.environment
    if env == nil then return end

    -- Season: direct property access, not a method call.
    -- FS25 uses 0–3 (spring/summer/autumn/winter) in most builds but some
    -- return 1–4.  Normalise to 0-based so SEASON_NAMES / SEASON_START_MOISTURE
    -- always index correctly.
    local rawSeason = env.currentSeason or 0
    if rawSeason >= 1 and rawSeason <= 4 then
        rawSeason = rawSeason - 1   -- convert 1-based → 0-based
    end
    self.currentSeason = rawSeason

    -- Temperature - check RealisticWeather first, then fall back to vanilla
    local temp, tempDefaulted = self:getTemperatureFromWeather()
    if type(temp) == "number" and temp == temp then
        self.currentTemp = temp
        self.currentTempDefaulted = (tempDefaulted == true)
    else
        self.currentTemp = 15.0
        self.currentTempDefaulted = true
    end

    -- Humidity (optional; fall back gracefully). SCS-273: not in the water path
    -- (crop demand is Hargreaves on the day window); the console status shows it.
    -- [SCS-021] unpacks both returns: the fraction and whether it was defaulted.
    -- currentHumidityDefaulted is never persisted; recomputed every tick.
    self.currentHumidity, self.currentHumidityDefaulted = self:getHumidity()

    -- Rain intensity
    self.rainScale, self.isRaining = self:getRainFromWeather()
    self.hailScale, self.snowScale = self:getHailAndSnowScales()

    -- SCS-273: rain in mm per real hour (2.3 mm x rain scale; nothing in a hail
    -- or snow hour).
    self.rainMmPerRealHour = WaterBalance.rainMm(self.rainScale, self.isRaining,
        self.hailScale, self.snowScale, 1, 1)

    -- SCS-273: the day window that drives the demand.
    self:updateTemperatureWindow()

    if self.manager ~= nil and self.manager.debugMode then
        csLog(string.format(
            "WeatherUpdate: Rain=%s Scale=%.3f Rain=%.2f mm/real h Window=%s/%s (%s)",
            tostring(self.isRaining), self.rainScale, self.rainMmPerRealHour,
            tostring(self.tempWindowMin), tostring(self.tempWindowMax), tostring(self.tempWindowSource)
        ))
    end
end

-- ============================================================
-- SCS-273 THE DAY WINDOW, THE CALENDAR AND THE SPAN'S WATER
-- ============================================================

--- Hail and snow scales of the current slot, from the engine (0 when unread).
function WeatherIntegration:getHailAndSnowScales()
    local env = g_currentMission ~= nil and g_currentMission.environment or nil
    local w = env ~= nil and env.weather or nil
    if w == nil then return 0.0, 0.0 end
    local function read(name)
        if type(w[name]) ~= "function" then return 0.0 end
        local ok, v = pcall(w[name], w)
        if ok and type(v) == "number" then return v end
        return 0.0
    end
    return read("getHailFallScale"), read("getSnowFallScale")
end

--- The season index 0..3 (spring..winter) of the current period, by hemisphere.
function WeatherIntegration:getSeasonOfPeriod()
    local env = g_currentMission ~= nil and g_currentMission.environment or nil
    local period = env ~= nil and tonumber(env.currentPeriod) or nil
    if period == nil then return self.currentSeason or 0 end
    return math.floor((math.floor(period) - 1) / 3) % 4
end

--- The season windows from the map's weather objects: each variation's window
--- weighted by its object's weight, its own weight and its mean hours (so the
--- mean is over time, as the engine draws the slots). nil when unreadable.
function WeatherIntegration.readSeasonWindows(weather)
    if type(weather) ~= "table" or type(weather.weatherObjects) ~= "table" then return nil end
    local out = {}
    for season = 0, 3 do
        local objs = weather.weatherObjects[season + 1]
        if type(objs) ~= "table" then return nil end
        local sumW, sumMin, sumMax = 0, 0, 0
        local objTotal = 0
        for _, o in ipairs(objs) do objTotal = objTotal + (tonumber(o.weight) or 0) end
        for _, o in ipairs(objs) do
            local vars = o.variations
            local ow = tonumber(o.weight) or 0
            if type(vars) == "table" and ow > 0 and objTotal > 0 then
                local varTotal = 0
                for _, v in ipairs(vars) do varTotal = varTotal + (tonumber(v.weight) or 0) end
                for _, v in ipairs(vars) do
                    local vw = tonumber(v.weight) or 0
                    local hours = ((tonumber(v.minHours) or 0) + (tonumber(v.maxHours) or 0)) / 2
                    local tMin, tMax = tonumber(v.minTemperature), tonumber(v.maxTemperature)
                    if varTotal > 0 and vw > 0 and hours > 0 and tMin ~= nil and tMax ~= nil then
                        local w = (ow / objTotal) * (vw / varTotal) * hours
                        sumW = sumW + w
                        sumMin = sumMin + w * tMin
                        sumMax = sumMax + w * tMax
                    end
                end
            end
        end
        if sumW <= 0 then return nil end
        out[season] = { sumMin / sumW, sumMax / sumW }
    end
    return out
end

--- Expected rain in mm per real hour of a season, and the share of hours with
--- rain, from the map's weather objects (time-weighted like readSeasonWindows;
--- hail and snow bring none). nil when unreadable.
function WeatherIntegration.readSeasonRainMm(weather, season)
    if type(weather) ~= "table" or type(weather.weatherObjects) ~= "table" then return nil end
    local objs = weather.weatherObjects[season + 1]
    if type(objs) ~= "table" then return nil end
    local objTotal, sumW, sumRain, sumWet = 0, 0, 0, 0
    for _, o in ipairs(objs) do objTotal = objTotal + (tonumber(o.weight) or 0) end
    for _, o in ipairs(objs) do
        local ow = tonumber(o.weight) or 0
        if type(o.variations) == "table" and ow > 0 and objTotal > 0 then
            local varTotal = 0
            for _, v in ipairs(o.variations) do varTotal = varTotal + (tonumber(v.weight) or 0) end
            for _, v in ipairs(o.variations) do
                local vw = tonumber(v.weight) or 0
                local hours = ((tonumber(v.minHours) or 0) + (tonumber(v.maxHours) or 0)) / 2
                if varTotal > 0 and vw > 0 and hours > 0 then
                    local w = (ow / objTotal) * (vw / varTotal) * hours
                    local rain = type(v.rain) == "table" and v.rain or {}
                    local mm = WaterBalance.rainMm(tonumber(rain.rainfallScale) or 0, true,
                        tonumber(rain.hailfallScale) or 0, tonumber(rain.snowfallScale) or 0, 1, 1)
                    sumW = sumW + w
                    sumRain = sumRain + w * mm
                    if mm > 0 then sumWet = sumWet + w end
                end
            end
        end
    end
    if sumW <= 0 then return nil end
    return sumRain / sumW, sumWet / sumW
end

--- Read the live day window; keep the hourly temperature reads for the
--- fallback. Warns once per session when the live window is missing.
function WeatherIntegration:updateTemperatureWindow()
    local reads = self.temperatureReads
    if reads == nil then
        reads = {}
        self.temperatureReads = reads
    end
    if type(self.currentTemp) == "number" then
        reads[#reads + 1] = self.currentTemp
        while #reads > WeatherIntegration.WINDOW_READS_KEPT do table.remove(reads, 1) end
    end

    local env = g_currentMission ~= nil and g_currentMission.environment or nil
    local w = env ~= nil and env.weather or nil
    local tMin, tMax
    if w ~= nil and type(w.getCurrentMinMaxTemperatures) == "function" then
        local ok, a, b = pcall(w.getCurrentMinMaxTemperatures, w)
        if ok and type(a) == "number" and type(b) == "number" and a == a and b == b then
            tMin, tMax = math.min(a, b), math.max(a, b)
        end
    end
    if tMin ~= nil then
        self.tempWindowMin, self.tempWindowMax, self.tempWindowSource = tMin, tMax, "WINDOW"
        return
    end

    if not self._windowWarned then
        self._windowWarned = true
        csLog("WeatherIntegration: no temperature window from the weather; crop demand uses the "
            .. "last 24 hourly temperature reads, or the season's mean window")
    end
    if #reads >= WeatherIntegration.WINDOW_READS_MIN then
        local lo, hi = math.huge, -math.huge
        for _, t in ipairs(reads) do
            if t < lo then lo = t end
            if t > hi then hi = t end
        end
        self.tempWindowMin, self.tempWindowMax, self.tempWindowSource = lo, hi, "READS"
        return
    end
    if self.seasonWindows == nil and w ~= nil then
        self.seasonWindows = WeatherIntegration.readSeasonWindows(w)
    end
    local season = self:getSeasonOfPeriod()
    local win = (self.seasonWindows ~= nil and self.seasonWindows[season])
        or WaterBalance.SEASON_WINDOWS[season] or WaterBalance.SEASON_WINDOWS[0]
    self.tempWindowMin, self.tempWindowMax, self.tempWindowSource = win[1], win[2], "SEASON"
end

--- The day window driving the demand: tMin, tMax, source.
function WeatherIntegration:getTemperatureWindow()
    if self.tempWindowMin == nil then
        local win = WaterBalance.SEASON_WINDOWS[self:getSeasonOfPeriod()] or WaterBalance.SEASON_WINDOWS[0]
        return win[1], win[2], "SEASON"
    end
    return self.tempWindowMin, self.tempWindowMax, self.tempWindowSource
end

--- Latitude of the map in degrees (environment.daylight.latitude, probe P2).
function WeatherIntegration:getLatitude()
    local env = g_currentMission ~= nil and g_currentMission.environment or nil
    local lat = env ~= nil and env.daylight ~= nil and env.daylight.latitude or nil
    if type(lat) ~= "number" or lat ~= lat then return WeatherIntegration.DEFAULT_LATITUDE end
    return lat
end

--- Rain in mm over `wetHours` game hours of the span (each game hour is f real hours).
function WeatherIntegration:getRainMm(wetHours, f)
    return WaterBalance.rainMm(self.rainScale, self.isRaining, self.hailScale, self.snowScale, wetHours, f)
end

--- Reference evapotranspiration in mm over the span of the tick that fires now:
--- the `hours` game hours before the current hour, each standing for f real
--- hours of the same hour of day. `wetHours` of them are rain hours while it rains.
function WeatherIntegration:getSpanReferenceEt(hours, f, wetHours)
    -- The heat-wave simulation (CropStressManager:runHeatSimulation) sets a flat
    -- demand per real hour while it runs: the clock does not move then.
    if self.simulatedEtPerRealHour ~= nil then
        return self.simulatedEtPerRealHour * (f or 1) * math.max(1, hours or 1)
    end
    local env = g_currentMission ~= nil and g_currentMission.environment or nil
    if env == nil then return 0.0 end
    local tMin, tMax = self:getTemperatureWindow()
    return WaterBalance.spanReferenceEt({
        tMin = tMin, tMax = tMax, latitude = self:getLatitude(),
        period = env.currentPeriod, dayInPeriod = env.currentDayInPeriod,
        daysPerPeriod = env.daysPerPeriod, hour = env.currentHour,
        hours = hours, f = f, wetHours = self.isRaining and (wetHours or hours) or 0,
    })
end

--- Reference evapotranspiration of one real day at today's date and window, mm.
function WeatherIntegration:getReferenceEtDayMm(tMin, tMax)
    local env = g_currentMission ~= nil and g_currentMission.environment or nil
    if tMin == nil then tMin, tMax = self:getTemperatureWindow() end
    local lat = self:getLatitude()
    local doy = WaterBalance.dayOfYear(env and env.currentPeriod or 1, env and env.currentDayInPeriod or 1,
        env and env.daysPerPeriod or 1, 12, lat)
    return WaterBalance.hargreaves(tMin, tMax, WaterBalance.raDayMm(lat, doy))
end

-- ============================================================
-- WEATHER DATA ACCESSORS (with RealisticWeather support)
-- ============================================================
function WeatherIntegration:getTemperatureFromWeather()
    -- [F93] WeatherGuard FIRST, when present. WeatherGuard is the ecosystem's
    -- sixth core service and publishes the certified temperature route:
    -- getCurrentSky().temperature reads weather.temperatureUpdater:getTemperatureAtTime()
    -- (certified in WeatherGuard.lua against four shipping call sites), and it
    -- warns once rather than substituting a number when the route is unreadable.
    -- The cross-mod handle is the mission bridge (g_currentMission.weatherGuard),
    -- exactly the delegate-when-present shape every core service uses. A bare
    -- global would be per-mod scoped and invisible here.
    local wg = g_currentMission and g_currentMission.weatherGuard
    if wg ~= nil and type(wg.getCurrentSky) == "function" then
        local ok, sky = pcall(function() return wg:getCurrentSky() end)
        if ok and sky and type(sky.temperature) == "number" then
            return sky.temperature
        end
    end

    -- Try RealisticWeather first if active.
    if self.realisticWeatherActive then
        local rw = self:_rwHandle()
        if rw ~= nil then
            local val = nil
            if type(rw.getTemperature) == "function" then
                val = rw:getTemperature()
            elseif type(rw.getCurrentTemperature) == "function" then
                val = rw:getCurrentTemperature()
            elseif rw.temperature ~= nil then
                val = rw.temperature
            elseif rw.currentTemp ~= nil then
                val = rw.currentTemp
            end
            if val ~= nil then return val end
        end
    end

    -- Fall back to vanilla FS25 weather
    local env = g_currentMission.environment
    if env ~= nil then
        -- [F93] The certified vanilla route. There is NO WeatherSystem class in
        -- FS25: Environment.weather is a Weather instance, and
        -- Weather:getCurrentTemperature() exists (certified at VehicleSystem.lua:158
        -- and in the decompile, Weather.lua:671-672 via temperatureUpdater). The old
        -- weatherSystem:getTemperature() probe below never matched anything, so SCS
        -- believed it was permanently 15 degrees.
        if env.weather ~= nil then
            if type(env.weather.getCurrentTemperature) == "function" then
                local ok, v = pcall(function() return env.weather:getCurrentTemperature() end)
                if ok and v ~= nil then return v end
            end
            if env.weather.temperature ~= nil then
                return env.weather.temperature
            end
        end

        -- Legacy or alternative access (FS22 style)
        if env.weatherSystem ~= nil then
            if type(env.weatherSystem.getTemperature) == "function" then
                return env.weatherSystem:getTemperature()
            elseif type(env.weatherSystem.getCurrentTemperature) == "function" then
                return env.weatherSystem:getCurrentTemperature()
            elseif env.weatherSystem.temperature ~= nil then
                return env.weatherSystem.temperature
            end
        end
    end

    -- #248: the second value says this is a placeholder, not a reading.
    return 15.0, true
end

function WeatherIntegration:getHumidity()
    -- [SCS-021] WeatherGuard FIRST, when present: the certified humidity route
    -- with its honest defaulted flag. sky.humidity and sky.humidityDefaulted are
    -- table fields, never positional. Normalize ONCE at the point of read (a
    -- percent value lands as a fraction), and return (humidityFrac, defaulted).
    -- A nil sky or nil flag falls through to the existing chain untouched.
    local wg = g_currentMission and g_currentMission.weatherGuard
    if wg ~= nil and type(wg.getCurrentSky) == "function" then
        local ok, sky = pcall(function() return wg:getCurrentSky() end)
        if ok and sky and type(sky.humidity) == "number" then
            local h = sky.humidity
            if h > 1.0 then h = h / 100.0 end
            return h, (sky.humidityDefaulted == true)
        end
    end

    -- Try RealisticWeather first if active.
    if self.realisticWeatherActive then
        local rw = self:_rwHandle()
        if rw ~= nil then
            local val = nil
            if type(rw.getHumidity) == "function" then
                val = rw:getHumidity()
            elseif rw.humidity ~= nil then
                val = rw.humidity
            elseif rw.relativeHumidity ~= nil then
                val = rw.relativeHumidity
            end
            if val ~= nil then return val, true end
        end
    end

    -- Fall back to vanilla
    local env = g_currentMission.environment
    if env ~= nil then
        -- FS25 primary weather system
        if env.weatherSystem ~= nil then
            if type(env.weatherSystem.getHumidity) == "function" then
                return env.weatherSystem:getHumidity(), true
            elseif env.weatherSystem.relativeHumidity ~= nil then
                return env.weatherSystem.relativeHumidity, true
            elseif env.weatherSystem.humidity ~= nil then
                return env.weatherSystem.humidity, true
            end
        end

        -- Legacy access
        if env.weather ~= nil and env.weather.relativeHumidity ~= nil then
            return env.weather.relativeHumidity, true
        end
    end

    return 0.5, true
end

function WeatherIntegration:getRainFromWeather()
    local rainScale = 0.0
    local isRaining = false

    -- SCS-023: WeatherGuard is the suite sky authority. When both rainScale and
    -- isRaining are readable they are authoritative; a readable isRaining=false
    -- yields planner rain scale zero. When the WeatherGuard handle, sky row, or
    -- either required field is unavailable, fall through to the existing route.
    local wg = g_currentMission ~= nil and g_currentMission.weatherGuard or nil
    if wg ~= nil and type(wg.getCurrentSky) == "function" then
        local ok, sky = pcall(function() return wg:getCurrentSky() end)
        if ok and type(sky) == "table"
           and type(sky.rainScale) == "number"
           and type(sky.isRaining) == "boolean" then
            rainScale = sky.rainScale
            isRaining = sky.isRaining
            return rainScale, isRaining
        end
    end

    -- Try RealisticWeather first if active
    if self.realisticWeatherActive then
        local rw = self:_rwHandle()
        if rw ~= nil then
            -- RealisticWeather rain methods - check multiple possible APIs
            if type(rw.getRainIntensity) == "function" then
                rainScale = rw:getRainIntensity() or 0.0
            elseif type(rw.getRainScale) == "function" then
                rainScale = rw:getRainScale() or 0.0
            elseif type(rw.getRainFallScale) == "function" then
                rainScale = rw:getRainFallScale() or 0.0
            elseif rw.rainIntensity ~= nil then
                rainScale = rw.rainIntensity
            elseif rw.rainScale ~= nil then
                rainScale = rw.rainScale
            end
            isRaining = rainScale > 0.01
            if isRaining then
                return rainScale, isRaining
            end
        end
    end

    -- Fall back to vanilla FS25 weather
    local env = g_currentMission.environment
    if env ~= nil then
        -- FS25 primary weather system
        if env.weatherSystem ~= nil then
            if type(env.weatherSystem.getRainFallScale) == "function" then
                rainScale = env.weatherSystem:getRainFallScale() or 0.0
            elseif type(env.weatherSystem.getRainScale) == "function" then
                rainScale = env.weatherSystem:getRainScale() or 0.0
            elseif env.weatherSystem.rainScale ~= nil then
                rainScale = env.weatherSystem.rainScale or 0.0
            end
        end

        -- Legacy or alternative access
        if rainScale <= 0.01 and env.weather ~= nil then
            if env.weather.rainScale ~= nil then
                rainScale = env.weather.rainScale or 0.0
            elseif type(env.weather.getRainFallScale) == "function" then
                rainScale = env.weather:getRainFallScale() or 0.0
            end
        end
    end
    isRaining = rainScale > 0.01

    return rainScale, isRaining
end

-- ============================================================
-- SCS-046 RAIN KEY CURRENT-RAIN READ
--
-- A fitted rain key needs current rain AT THE MACHINE. This is the one
-- rain-key read, ordered per the build brief:
--   1. WeatherGuard first: g_currentMission.weatherGuard:getCurrentSky()
--      under pcall. When both rainScale and isRaining are readable they are
--      authoritative.
--   2. Base-game fallback: environment.weather:getRainFallScale() plus
--      getIsRaining().
--   3. Both routes fail: UNAVAILABLE, and the caller accumulates neither rain
--      nor dry time. A nil rain field is NEVER treated as zero or dry.
--
-- Return values: readable (boolean), rainScale (number|nil), isRaining (boolean|nil).
-- ============================================================
function WeatherIntegration:getCurrentRainKey()
    -- WeatherGuard first (the suite sky authority). Both fields must be readable.
    local wg = g_currentMission ~= nil and g_currentMission.weatherGuard or nil
    if wg ~= nil and type(wg.getCurrentSky) == "function" then
        local ok, sky = pcall(function() return wg:getCurrentSky() end)
        if ok and type(sky) == "table"
           and type(sky.rainScale) == "number"
           and type(sky.isRaining) == "boolean" then
            self.rainKeyInputState = "OK"
            self.rainKeyRainScale  = sky.rainScale
            self.rainKeyIsRaining  = sky.isRaining
            return true, sky.rainScale, sky.isRaining
        end
    end

    -- Base-game fallback: environment.weather:getRainFallScale() + getIsRaining().
    local env = g_currentMission ~= nil and g_currentMission.environment or nil
    if env ~= nil and env.weather ~= nil then
        local ok, rainScale, isRaining = pcall(function()
            local rs = env.weather:getRainFallScale()
            local ir = env.weather:getIsRaining()
            if type(rs) ~= "number" then rs = nil end
            if type(ir) ~= "boolean" then ir = nil end
            return rs, ir
        end)
        if ok and type(rainScale) == "number" and type(isRaining) == "boolean" then
            self.rainKeyInputState = "OK"
            self.rainKeyRainScale  = rainScale
            self.rainKeyIsRaining  = isRaining
            return true, rainScale, isRaining
        end
    end

    -- Both routes failed. UNAVAILABLE, never zero or dry.
    self.rainKeyInputState = "UNAVAILABLE"
    self.rainKeyRainScale  = 0.0
    self.rainKeyIsRaining  = false
    return false, nil, nil
end

-- ============================================================
-- RAIN KEY INPUT READABILITY (pure, no side effects)
-- ============================================================
function WeatherIntegration:getRainKeyInputState()
    return self.rainKeyInputState
end

function WeatherIntegration:getCurrentSeason()
    return self.currentSeason
end

function WeatherIntegration:getCurrentTemp()
    return self.currentTemp
end

--- #248: the current temperature in degrees C, or nil when no weather route gave
--- a reading. Heat and frost stress read this, so no reading means no heat or frost
--- stress, never a guess. (The csSimulateHeat console command overrides currentTemp
--- after a real reading, and this then returns the override.)
---@return number|nil
function WeatherIntegration:getMeasuredTemp()
    if self.currentTempDefaulted == true then return nil end
    local t = self.currentTemp
    if type(t) ~= "number" or t ~= t then return nil end
    return t
end

function WeatherIntegration:delete()
    -- No subscriptions to clean up (we poll instead)
    self.isInitialized = false
end
-- ============================================================
-- FORECAST API INVESTIGATION RESULT (Issue #69)
-- ============================================================
-- No FS25 weather forecast Lua API exists.
--
-- Investigation performed against FS25-Community-LUADOC and FS25-lua-scripting
-- reference packages (confirmed 2025). Specifically checked:
--   • env.weatherSystem — exposes current temp/rain/humidity only; no future states
--   • env.cloudUpdater  — exposes getCloudCoverage() only; no forecast queue
--   • Weather.getForecast() / weather:getForecast() — method does not exist
--   • XML savegame <forecast> block — no confirmed Lua accessor
--   • FS25_RealisticWeather (g_realisticWeather / g_weatherSystem) — enhanced
--     current-state data only; no getForecast() or equivalent method found
--
-- CONCLUSION: All projections below are APPROXIMATIONS based on:
--   Day 1-2 : cloud coverage signal + current rain state + rain duration heuristic
--   Day 3+  : the season's expected rain from the map's weather objects
--   All days: the season's mean day window for the demand (not a snapshot)
--
-- isForecastApproximate() always returns true. HUD must show visual indicator.
-- ============================================================

-- SCS-273: the forecast's rain per raining real hour when the map's weather
-- objects cannot be read: the 0.010 of the store it used before, on a loam store
-- (0.010 x 155 / 0.8 mm).
WeatherIntegration.FORECAST_RAIN_MM_PER_RAIN_HOUR = 0.010 * 155 / 0.8

-- Seasonal baseline rain probability (fraction of hours with rain, season average).
-- 0=spring(wettest), 1=summer(dry), 2=autumn(high), 3=winter(moderate)
-- #740 one-story tune: reshaped to mirror SoilFertilizer's Normal-climate SEASONAL SHAPE
-- (spring > autumn > winter > summer) so SF's short-month fill and this forecast agree on
-- which seasons run wet. NOTE the unit gap: SF's CLIMATE_PRECIP is a per-DAY rain-day
-- fraction, this is a per-HOUR fraction, so the SHAPE is matched, not the raw magnitudes
-- (copying SF's day-fractions here would overstate the forecast). Magnitudes stay in this
-- constant's native band; retune is Arissani's balance call.
WeatherIntegration.SEASON_RAIN_PROB = { [0]=0.30, [1]=0.15, [2]=0.28, [3]=0.24 }

-- Returns true always: no FS25 forecast API exists, all projections are approximate.
function WeatherIntegration:isForecastApproximate()
    return true
end

-- ============================================================
-- 5-DAY MOISTURE FORECAST
-- Projects moisture for a field over the next N in-game days.
-- ALL RESULTS ARE APPROXIMATE — see API investigation note above.
-- ============================================================

-- The drilling-window outlook: how likely rain is over the next `daysAhead`
-- in-game days, 0..1. A THIN published wrapper over the same sky-reading the
-- moisture forecast uses (cloud coverage + current rain + rain-duration for days
-- 1-2, season priors beyond). No new model, no new tracking, and the result is
-- ALWAYS approximate: every consumer must hedge (the forecast law, carried in
-- the returned approximate flag). The per-day near-term formula below mirrors
-- getMoistureForecast's nearRainProb exactly; keep the two in lockstep.
function WeatherIntegration:getRainOutlook(daysAhead)
    daysAhead = math.max(1, math.floor(daysAhead or 3))

    local cloudCoverage = 0.0
    local env = g_currentMission and g_currentMission.environment
    if env ~= nil and env.cloudUpdater ~= nil
    and type(env.cloudUpdater.getCloudCoverage) == "function" then
        local ok, val = pcall(env.cloudUpdater.getCloudCoverage, env.cloudUpdater)
        if ok and val ~= nil then cloudCoverage = val end
    end

    local baseRainProb = WeatherIntegration.SEASON_RAIN_PROB[self.currentSeason] or 0.25

    local rainDurationBoost = 0.0
    if self.isRaining then
        rainDurationBoost = cloudCoverage * 0.15
    end

    local sum = 0
    for day = 1, daysAhead do
        local prob
        if day <= 2 then
            if self.isRaining then
                prob = math.min(0.80, math.max(0.20, cloudCoverage) + rainDurationBoost)
            else
                prob = cloudCoverage * 0.40
            end
            if day == 2 then
                prob = prob * 0.65 + baseRainProb * 0.35
            end
        else
            prob = baseRainProb
        end
        sum = sum + prob
    end
    return { likelihood = sum / daysAhead, approximate = true }
end

function WeatherIntegration:getMoistureForecast(fieldId, days)
    days = days or 5

    -- SCS-274 (part B, section 6): the forecast reads the field's surface-layer
    -- depletion De (evapDepl). The server has it; a pure client gets the
    -- server's value in the join event, the hourly event and the NetworkSync
    -- block. A client with no De for the field projects nothing (nil), never
    -- from a made-up 0. The callers (HUD, PDA, consultant) show no projection
    -- for nil.
    if g_server == nil and g_client ~= nil then
        local sys = self.manager and self.manager.soilSystem
        local fd = sys ~= nil and sys.fieldData ~= nil and sys.fieldData[fieldId] or nil
        if fd == nil or type(fd.evapDepl) ~= "number" then return nil end
    end

    local soilSystem = self.manager and self.manager.soilSystem
    if soilSystem == nil then
        local t = {}
        for i = 1, days do t[i] = 0.5 end
        return t
    end

    -- RSF-F245 item 6: no projections for a field with no current value, rather
    -- than projecting from 0.5.
    local current = soilSystem:getMoisture(fieldId)
    if type(current) ~= "number" then return nil end

    local soilType = "loamy"
    if soilSystem.fieldData ~= nil and soilSystem.fieldData[fieldId] ~= nil then
        soilType = soilSystem.fieldData[fieldId].soilType or "loamy"
    end
    local soil = WaterBalance.soil(soilType)
    local f = WaterBalance.currentTimeFactor()

    -- Cloud coverage (confirmed FS25 API: env.cloudUpdater:getCloudCoverage() → 0.0-1.0)
    local cloudCoverage = 0.0
    local env = g_currentMission and g_currentMission.environment
    if env ~= nil and env.cloudUpdater ~= nil
    and type(env.cloudUpdater.getCloudCoverage) == "function" then
        local ok, val = pcall(env.cloudUpdater.getCloudCoverage, env.cloudUpdater)
        if ok and val ~= nil then cloudCoverage = val end
    end

    -- SCS-273: the season's weather from the map's weather objects: its mean day
    -- window and its expected rain. Fallback: the constants this forecast used
    -- before (a raining hour of 0.010 of a loam store = 1.94 mm, x the season's
    -- rain probability).
    local season = self:getSeasonOfPeriod()
    local weather = env ~= nil and env.weather or nil
    if self.seasonWindows == nil and weather ~= nil then
        self.seasonWindows = WeatherIntegration.readSeasonWindows(weather)
    end
    local win = (self.seasonWindows ~= nil and self.seasonWindows[season])
        or WaterBalance.SEASON_WINDOWS[season] or WaterBalance.SEASON_WINDOWS[0]
    local baseRainProb = WeatherIntegration.SEASON_RAIN_PROB[season] or 0.25
    local seasonRainMm, seasonWetShare = WeatherIntegration.readSeasonRainMm(weather, season)
    local rainPerRainHour = WeatherIntegration.FORECAST_RAIN_MM_PER_RAIN_HOUR
    if seasonRainMm == nil then
        seasonRainMm = rainPerRainHour * baseRainProb
    elseif seasonWetShare ~= nil and seasonWetShare > 0 then
        rainPerRainHour = seasonRainMm / seasonWetShare
    else
        rainPerRainHour = 0   -- a season with no rain slots rains no water
    end

    -- Irrigation contribution (assumes currently active systems keep running):
    -- the published rate is store per game hour x f on the loam basis.
    local irrigMmPerGameHour = 0.0
    if self.manager ~= nil and self.manager.irrigationManager ~= nil then
        irrigMmPerGameHour = (self.manager.irrigationManager:getIrrigationRateForField(fieldId) or 0)
            * IrrigationManager.MM_PER_STORE_UNIT
    end
    -- Drip water does not wet the surface layer, as in the hourly path.
    local dripMmPerGameHour = 0.0
    local soilSystem = self.manager ~= nil and self.manager.soilSystem or nil
    local gain = soilSystem ~= nil and soilSystem.irrigationGains ~= nil and soilSystem.irrigationGains[fieldId] or 0
    if gain > 0 and soilSystem.irrigationGainsDrip ~= nil then
        dripMmPerGameHour = irrigMmPerGameHour * math.min(1, (soilSystem.irrigationGainsDrip[fieldId] or 0) / gain)
    end

    -- Demand: the same referenceEt the hourly path uses, on the season's mean
    -- window over a whole day, and the same crop water use as the hourly path
    -- (SCS-274: FAO-56 dual form, Ks on the root zone, Kr on the surface layer,
    -- the field's lower layer and De; today's crop and stage, as #252).
    local et0PerRealDay = self:getReferenceEtDayMm(win[1], win[2])
    local crop = (CropCoefficient ~= nil)
        and CropCoefficient.inputsForField(self.manager and self.manager.fieldById, fieldId)
        or { kcb = 1.0, h = 1.0, deep = false, p = 0.55 }
    local fieldData = soilSystem.fieldData ~= nil and soilSystem.fieldData[fieldId] or nil
    local lowerMm = fieldData ~= nil and tonumber(fieldData.lowerMm) or nil
    if lowerMm == nil then
        lowerMm = math.min(1, WaterBalance.valueToMm(current, soil) / soil.tawMm) * WaterBalance.lowerTawMm(soil)
    end
    local de = fieldData ~= nil and tonumber(fieldData.evapDepl) or 0

    -- ── Rain duration heuristic for near-term signal (day 1-2).
    -- If it has been raining for a while AND cloud coverage is high, persistence
    -- is more likely than immediate clearing. This is a heuristic only.
    -- rainDurationBoost: 0.0 if dry, up to +0.15 if raining + heavy cloud.
    local rainDurationBoost = 0.0
    if self.isRaining then
        rainDurationBoost = cloudCoverage * 0.15
    end

    local projections = {}
    local water = WaterBalance.valueToMm(current, soil)

    -- Part C: the season's snow water from the map's table, the pack's melt, and
    -- the frozen state held as it is now.
    local winter = self.manager ~= nil and self.manager.winterWater or nil
    local stats = winter ~= nil and winter:getSeasonStats(season) or nil
    local pack = winter ~= nil and winter.snowWaterMm or 0
    local frozen = winter ~= nil and winter:isFrozen()

    for day = 1, days do
        local rainPerHour

        if day <= 2 then
            -- Near-term: combine cloud coverage + rain persistence heuristic.
            -- isRaining=true  → cloud coverage sustains rain probability (+ duration boost)
            -- isRaining=false → partial cloud coverage suggests rain may arrive (40% weight)
            local nearRainProb
            if self.isRaining then
                nearRainProb = math.max(0.20, cloudCoverage) + rainDurationBoost
                nearRainProb = math.min(nearRainProb, 0.80)    -- cap: we can't know for certain
            else
                nearRainProb = cloudCoverage * 0.40
            end
            -- Decay rain persistence signal on day 2 (uncertainty grows)
            if day == 2 then
                nearRainProb = nearRainProb * 0.65 + baseRainProb * 0.35
            end
            local nowRate = self.rainMmPerRealHour or 0
            local sourceRate = (nowRate > 0) and nowRate or rainPerRainHour
            rainPerHour = sourceRate * nearRainProb
        else
            -- Medium/far-term (day 3+): the season's expected rain.
            rainPerHour = seasonRainMm
        end

        -- One game day is 24 x f real hours of rain, irrigation, water use and
        -- drainage, in the hourly path's order (WaterBalance.stepColumn).
        local inMm = rainPerHour * 24 * f + irrigMmPerGameHour * 24
        local covered = false
        if winter ~= nil then
            local realHours = 24 * f
            pack = pack + (stats ~= nil and stats.packMm or 0) * realHours
            pack = math.max(0, pack - WinterWater.PACK_LOSS_MM_PER_DAY * realHours / 24)
            local melt = math.min(pack,
                WinterWater.MELT_MM_PER_C_DAY / 24 * (stats ~= nil and stats.meltDeg or 0) * realHours)
            pack = pack - melt
            covered = pack > WinterWater.COVER_ABOVE_MM
            inMm = inMm + melt + (stats ~= nil and stats.rainMm or 0) * realHours
        end
        local tp, ep, few = WaterBalance.potentials(et0PerRealDay * f, crop.kcb, crop.h, 1.0, 1.0, covered, frozen)
        local p = WaterBalance.adjustedP(crop.p, (tp + ep) / f)
        if not frozen then de = math.max(0, de - (inMm - dripMmPerGameHour * 24)) end
        local e
        e, de = WaterBalance.evaporateIntegrated(ep, de, soil.rewMm, soil.tewMm, few)
        local limit = WaterBalance.rootZoneLimit(soil, p, crop.deep)
        local parts
        water, parts = WaterBalance.stepColumn(water, { inMm = inMm, e = e, tp = tp, limit = limit, lower = lowerMm,
            deep = crop.deep, soil = soil, realHours = 24 * f, frozen = frozen })
        lowerMm = WaterBalance.fillLower(lowerMm, parts.lowerDraw, parts.drain, soil)
        projections[day] = WaterBalance.mmToValue(water, soil)
    end

    return projections
end
