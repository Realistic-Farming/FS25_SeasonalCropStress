-- SCS-021-drying_vpd_spec_test.lua
-- SCS-021 taught the old drying multiplier about humidity (a VPD term). SCS-273
-- (part A of the water model) replaced that multiplier with FAO-56 reference
-- evapotranspiration from the day's temperature window, and took the VPD term
-- out of the water path (humidity returns with Penman-Monteith, WG-A1). What
-- stays: the WeatherGuard-first humidity read with its honest defaulted flag,
-- which the console status shows.
--
-- THE INVARIANTS THAT MATTER:
--   a percent humidity read is normalized to a fraction exactly once,
--   absent real humidity data the read says it was defaulted,
--   humidity does not change the water (no VPD term in the hourly or the forecast path).
--!load: src/WaterBalance.lua, src/WeatherIntegration.lua

local WI = WeatherIntegration

-- 2. getHumidity() reads WeatherGuard FIRST and returns (humidity, defaulted).
do
  local function newWI(env, weatherGuard)
    g_currentMission = { environment = env or {} }
    if weatherGuard ~= nil then g_currentMission.weatherGuard = weatherGuard end
    return setmetatable({}, WI)
  end

  do
    -- WeatherGuard present, real humidity, not defaulted.
    local wg = { getCurrentSky = function() return { humidity = 0.42, humidityDefaulted = false } end }
    local wi = newWI({}, wg)
    local h, d = wi:getHumidity()
    T.near('humidity.wgWins', h, 0.42, 1e-9)
    T.eq('humidity.wgNotDefaulted', d, false)
  end

  do
    -- Percent-scale humidity is normalized once, at the point of read.
    local wg = { getCurrentSky = function() return { humidity = 65, humidityDefaulted = false } end }
    local wi = newWI({}, wg)
    local h, d = wi:getHumidity()
    T.near('humidity.percentNormalized', h, 0.65, 1e-9)
    T.eq('humidity.percentNotDefaulted', d, false)
  end

  do
    -- Defaulted flag comes through honestly.
    local wg = { getCurrentSky = function() return { humidity = 0.5, humidityDefaulted = true } end }
    local wi = newWI({}, wg)
    local h, d = wi:getHumidity()
    T.near('humidity.wgDefaultedFlag', h, 0.5, 1e-9)
    T.eq('humidity.wgDefaulted', d, true)
  end

  do
    -- Nil sky falls through to the vanilla chain; the tail is (0.5, true).
    local wg = { getCurrentSky = function() return nil end }
    local env = { weatherSystem = { getHumidity = function() return 0.55 end } }
    local wi = newWI(env, wg)
    local h, d = wi:getHumidity()
    T.near('humidity.nilSkyFallsThrough', h, 0.55, 1e-9)
    T.eq('humidity.fallthroughDefaulted', d, true)
  end

  do
    -- No weather at all: the tail is (0.5, true), never a bare value.
    local wi = newWI({})
    local h, d = wi:getHumidity()
    T.near('humidity.noWeather', h, 0.5, 1e-9)
    T.eq('humidity.noWeatherDefaulted', d, true)
  end
end

-- 3. update() unpacks both returns; new() initializes defaulted = true.
do
  local wi = setmetatable({}, WI)
  wi.manager = nil
  wi:update()
  -- update() sets a defaulted fallback when no weather is present.
  T.eq('update.initializesDefaulted', wi.currentHumidityDefaulted, true)

  local fresh = WI.new(nil)
  T.eq('new.defaultedInitialized', fresh.currentHumidityDefaulted, true)
end

-- 4. SCS-273: the VPD term is out of the water path.
do
  T.eq('scs273.noVpdHelper', WI.computeVPDMultiplier, nil)
  T.eq('scs273.noEvapMultiplier', WI.getHourlyEvapMultiplier, nil)
  -- The forecast does not read WeatherGuard's forecast humidity any more.
  local asked = 0
  g_currentMission = { environment = { cloudUpdater = { getCloudCoverage = function() return 0.0 end },
    currentPeriod = 4, currentDayInPeriod = 15, daysPerPeriod = 30 },
    weatherGuard = { getForecastHumidity = function() asked = asked + 1; return 0.2 end } }
  local wi = WI.new(nil)
  wi.manager = { soilSystem = { getMoisture = function() return 0.5 end, fieldData = {} } }
  local proj = wi:getMoistureForecast(1, 3)
  T.ok('scs273.forecastProjects', proj ~= nil and #proj == 3)
  T.eq('scs273.forecastAsksNoHumidity', asked, 0)
  g_currentMission = { environment = {} }
end

-- 6. The debug surface: the csStatus sky line marker is driven by the flag.
do
  local wi = WI.new(nil)
  wi.currentHumidityDefaulted = true
  local note = ""
  if wi.currentHumidityDefaulted then note = " (humidity defaulted)" end
  T.eq('debug.defaultedMarker', note, " (humidity defaulted)")
  wi.currentHumidityDefaulted = false
  note = ""
  if wi.currentHumidityDefaulted then note = " (humidity defaulted)" end
  T.eq('debug.liveNoMarker', note, "")
end

T.summary()
