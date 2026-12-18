--!load: src/WaterBalance.lua, src/WinterWater.lua, src/CropCoefficient.lua, src/WeatherIntegration.lua, src/SoilFineSnapshot.lua, src/CropStressModifier.lua, src/HUDOverlay.lua, src/CropConsultant.lua, src/NPCIntegration.lua, src/FinanceIntegration.lua, src/CoursePlayIntegration.lua, src/integrations/OptionScalingResolver.lua, src/ReleaseGate.lua, src/maps/CropStressValueMap.lua, src/SoilMoistureSystem.lua, src/SoilMoistureGround.lua, src/IrrigationManager.lua, src/RunoffSystem.lua, src/settings/CropStressSettings.lua, src/settings/CropStressSettingsPanel.lua, src/settings/SettingsHubBridge.lua, src/integrations/CropStressStateLedgerBridge.lua, src/integrations/CropStressNetworkSyncBridge.lua, src/integrations/CropStressMasterHUDBridge.lua, src/events/CropStressMoistureInitEvent.lua, src/events/CropStressWinterStateEvent.lua, src/events/CropStressHeatRequestEvent.lua, src/events/CropStressHeatResultEvent.lua, src/SaveLoadHandler.lua, src/gui/CsDialogLoader.lua, src/events/CropStressSettingsSyncEvent.lua, src/CropStressManager.lua, src/ui/CsRfPdaGuest.lua, gui/CropConsultantDialog.lua, gui/IrrigationScheduleDialog.lua, tools/test/lua/maint165_main_world.lua, tools/test/lua/SCS-273-world.lua, main.lua
-- SCS water part C (winter and snow, #275), entered the way the game enters it:
-- CropStressManager:onHourlyTick, applyWaterAtCell, applyGainToSystemCoverage,
-- runHeatSimulation, the two save surfaces, the join hook and the event.
-- Group names (c7, c19 ...) number the acceptance rows of the part C design; the rows are listed in the PR body.

local W = WaterBalance
local LOAM = W.SOILS.loamy
local function group(name, fn)
    local ok, err = pcall(fn)
    if not ok then T.ok(name .. " [group crashed]", false, tostring(err)) end
end

local SENT = {}
g_server = { broadcastEvent = function(_, ev)
    if getmetatable(ev) == CropStressWinterStateEvent_mt then SENT[#SENT + 1] = ev end
end }
local mgr = S273.start()
local soil = mgr.soilSystem
local winter = mgr.winterWater
local env = S273.env
g_cropStressManager = mgr
local function d7() return soil.fieldData[7] end
local function setTop(mm)
    local d = d7()
    d.cells, d.cellSum, d.cellCount = {}, 0, 0
    soil:setMoisture(7, W.mmToValue(mm, LOAM))
    d.soilType = "loamy"
end
local function topMm() return W.valueToMm(d7().moisture, LOAM) end
local function sky(tMin, tMax, temp, snow, rain)
    local s = S273.SKY
    s.tMin, s.tMax, s.temp, s.snow, s.rain = tMin, tMax, temp, snow or 0, rain or 0
end
local function reset(pack, frost)
    winter.snowWaterMm, winter.frostIndex, winter.lastHourMeltMm = pack or 0, frost or 0, 0
    winter.forecastCache, winter.lastSent = nil, nil
    d7().etcRing, d7().lowerMm, d7().evapDepl = nil, 30, 0
    SENT = {}
end
local winterClock = function(dpp) S273.setClock(11, 1, 12, dpp or 30) end

group("c1 through the tick", function()
    reset(); winterClock(); sky(-8, 0, -3, 1); setTop(60)
    S273.tick(1)
    T.near("entry: pack after one snow hour (0.345 less loss 0.017)", winter.snowWaterMm,
        0.34 * W.timeFactor(30) - 0.4 * W.timeFactor(30) / 24, 1e-6)
    T.near("entry: snow adds no soil water", topMm(), 60 - d7().lastTa - d7().lastE, 1e-3)
    reset(); sky(0, 5, 2, 1); setTop(60); d7().evapDepl = 10
    S273.tick(1)
    T.near("c1 mild snow reaches the soil as rain", topMm() - 60, 0.34 * W.timeFactor(30) - d7().lastTa - d7().lastE, 1e-3)
    T.ok("c1 mild snow wets the surface layer", d7().evapDepl < 10)
end)

group("melt reaches the soil; snow cover stops water use", function()
    reset(30); winterClock(); sky(0, 6, 4); setTop(60)
    S273.tick(1)
    local f = W.timeFactor(30)
    local melt = 3.0 / 24 * 4 * f
    T.near("melt of the hour", winter.lastHourMeltMm, melt, 1e-6)
    T.near("melt goes into the field water", topMm() - 60, melt, 0.01)
    T.eq("covered: no transpiration", d7().lastTp, 0)
    T.eq("covered: no soil evaporation", d7().lastE, 0)
end)

group("c7 frozen ground", function()
    reset(20, 57); winterClock(); sky(-3, 8, 6, 0, 1); setTop(60); d7().evapDepl = 8
    S273.tick(1)
    T.ok("c7 still frozen after one mild hour", winter:isFrozen())
    T.near("c7 no field water changes", topMm(), 60, 1e-9)
    T.near("c7 lower layer unchanged", d7().lowerMm, 30, 1e-9)
    T.near("c7 surface layer not wetted", d7().evapDepl, 8, 1e-9)
    T.ok("c7 rain and melt counted as runoff", d7().lastRunoff > 2)
    reset(0, 57); sky(-8, -6, -7); setTop(LOAM.tawMm + 20)
    S273.tick(1)
    T.near("c7 no drainage on frozen ground", topMm(), LOAM.tawMm + 20, 1e-9)
end)

group("c19 every irrigation path on frozen ground", function()
    mgr.fieldById[7].areaHa = 1.0
    reset(0, 57); winterClock(); sky(-8, -6, -7); setTop(60); d7().evapDepl = 8
    T.eq("c19 sprayer / Rainstar write is accepted", soil:applyWaterAtCell(7, 150, 150, 20), true)
    T.near("c19 and adds nothing", topMm(), 60, 1e-9)
    T.eq("c19 span list too", soil:applyWaterAtCell(7, 150, 150,
        { { firstWindowId = 1, windowCount = 1, requestedGainPerWindow = 5 } }), true)
    T.near("c19 span list adds nothing", topMm(), 60, 1e-9)
    T.near("c19 surface layer not wetted", d7().evapDepl, 8, 1e-9)
    T.eq("c19 outside the field is still refused", soil:applyWaterAtCell(7, 900, 900, 5), false)
    T.eq("c19 a gain that is no number is still refused", soil:applyWaterAtCell(7, 150, 150, "5"), false)
    local sys = S273.addPivot()
    local ev = mgr.irrigationManager:applyGainToSystemCoverage(sys, 10)
    T.eq("c19 coverage write: field accepted", ev.fields and ev.fields[7], "ACCEPTED")
    T.near("c19 coverage write adds nothing", topMm(), 60, 1e-9)
    local spent = S273.spent(1)
    S273.tick(1); S273.tick(1); S273.tick(1)
    T.ok("c19 pivot is running", sys.isActive == true)
    T.near("c19 scheduled pivot hours add nothing", topMm(), 60, 1e-9)
    T.ok("c19 and are still charged", S273.spent(1) > spent)
    T.ok("c19 runoff counted on the field", d7().lastRunoff > 0)
    winter.frostIndex = 0
    soil:applyWaterAtCell(7, 150, 150, 20)
    T.ok("c19 thawed: the same write lands", topMm() > 60)
    mgr.settings.enabled = false
    winter.frostIndex = 57
    local before = topMm()
    soil:applyWaterAtCell(7, 150, 150, 20)
    T.ok("c19 SCS switched off: no gate", topMm() > before)
    mgr.settings.enabled = true
    S273.quiet(function() mgr.irrigationManager:deactivateSystem(50) end)
    mgr.irrigationManager.systems[50] = nil
    T.eq("c19 cleanup: no field-wide water left", soil.irrigationGains[7] or 0, 0)
end)

group("c18 the heat-wave simulation", function()
    reset(25, 40); winterClock(); sky(-8, 0, -3)
    S273.quiet(function() mgr:runHeatSimulation(5) end)
    T.eq("c18 pack unchanged", winter.snowWaterMm, 25)
    T.eq("c18 frost unchanged", winter.frostIndex, 40)
end)

-- A forecast of the slots, as environment.weather holds them.
local function forecast(slots)
    local items, vars = {}, {}
    local day, hour = env.currentMonotonicDay, env.currentHour
    local abs = day * 24 + hour
    for i, s in ipairs(slots) do
        items[i] = { startDay = math.floor(abs / 24), startDayTime = (abs % 24) * 3600000,
                     duration = s[1] * 3600000, season = 4, objectIndex = i }
        vars[items[i]] = { rain = s[2] and { snowfallScale = s[2] } or nil }
        abs = abs + s[1]
    end
    env.weather.forecastItems = items
    env.weather.getForecastInstanceVariation = function(_, it) return vars[it] end
end

group("c17 a sleep takes its snow hours from the cached forecast", function()
    reset(); S273.setClock(11, 1, 21, 1); sky(-8, -8, -8, 1)
    local f = W.timeFactor(1)
    forecast({ { 2, 1 }, { 3, 1 }, { 6 } })       -- from 21:00: snow to 02:00, then dry
    S273.tick(1)                                   -- 22:00, one-hour tick: caches the forecast
    local pack = winter.snowWaterMm
    env.weather.forecastItems = {}                 -- the engine drops past slots
    S273.tick(9)                                   -- to 07:00, still reading the SNOW slot
    local added = winter.snowWaterMm - pack
    local want = 4 * 0.34 * f - 9 * 0.4 * f / 24   -- 22:00-02:00 snow
    T.near("c17 four forecast snow hours, not nine", added, want, 0.5)
end)

group("c17 without a forecast: the season's share", function()
    reset(); S273.setClock(11, 1, 12, 1); sky(-8, -8, -8, 1)
    env.weather.forecastItems = nil
    env.weather.weatherObjects = { {}, {}, {}, {
        { weight = 3, variations = { { weight = 1, minHours = 2, maxHours = 2, minTemperature = -8, maxTemperature = -8 } } },
        { weight = 1, variations = { { weight = 1, minHours = 2, maxHours = 2, minTemperature = -8, maxTemperature = -8,
            rain = { snowfallScale = 1 } } } },
    } }
    winter.seasonStats = {}
    S273.tick(8)
    local f = W.timeFactor(1)
    T.near("c17 a quarter of 8 hours", winter.snowWaterMm, 0.25 * 8 * 0.34 * f - 8 * 0.4 * f / 24, 0.5)
    env.weather.weatherObjects = nil
    winter.seasonStats = {}
end)

group("c15 a sleep melts by the day curve", function()
    reset(500); S273.setClock(11, 1, 22, 1); sky(-5, 4, 4)
    env.weather.forecastItems = nil
    S273.tick(9)                                   -- 22:00 to 07:00
    T.eq("c15 no melt overnight although the sky reads +4 C", winter.lastTickMeltMm, 0)
    reset(5000); S273.setClock(11, 1, 9, 1); sky(-5, 4, -5)
    S273.tick(9)                                   -- 09:00 to 18:00
    T.ok("c15 the afternoon melts although the sky reads -5 C", winter.lastTickMeltMm > 50)
end)

group("c8 a map with no snow slots", function()
    reset()
    local dry = { { weight = 1, variations = { { weight = 1, minHours = 2, maxHours = 2, minTemperature = -8, maxTemperature = -8 } } } }
    env.weather.weatherObjects = { dry, dry, dry, dry }
    winter.seasonStats, winter.noSnowLogged = {}, nil
    S273.LOG = {}
    winterClock(); sky(-8, -8, -8)
    for _ = 1, 3 do S273.tick(1) end
    T.eq("c8 one log line", S273.logCount("no snow slots"), 1)
    T.eq("c8 no snow water", winter.snowWaterMm, 0)
    T.ok("c8 the frost index still runs", winter.frostIndex > 0)
    env.weather.weatherObjects = nil
    winter.seasonStats = {}
end)

group("c22 the forecast in a snow season", function()
    reset(); winterClock(30); sky(-2, -2, -2)
    local function var(t, snow) return { weight = 1, minHours = 2, maxHours = 2, minTemperature = t, maxTemperature = t,
        rain = snow and { snowfallScale = snow } or nil } end
    local objs = { { weight = 1, variations = { var(4, 1) } }, { weight = 1, variations = { var(4) } } }
    env.weather.weatherObjects = { objs, objs, objs, objs }
    winter.seasonStats, mgr.weatherIntegration.seasonWindows = {}, nil
    setTop(40); d7().lowerMm = 30
    local before = topMm()
    local fc = mgr.weatherIntegration:getMoistureForecast(7, 3)
    local perDay = 0.34 * 0.5 * 24 * W.timeFactor(30)
    local day3 = W.valueToMm(fc[3], LOAM) - W.valueToMm(fc[2], LOAM)
    T.ok(string.format("c22 winter gain per day %.2f mm against %.2f", day3, perDay),
        day3 > 0.85 * perDay and day3 < 1.1 * perDay)
    winter.frostIndex = 57
    fc = mgr.weatherIntegration:getMoistureForecast(7, 3)
    T.near("c22 frozen: no gain and no loss", W.valueToMm(fc[3], LOAM), before, 1e-6)
    env.weather.weatherObjects = nil
    winter.seasonStats, mgr.weatherIntegration.seasonWindows = {}, nil
end)

group("c12 getters", function()
    reset(12, 57); winterClock(); sky(-8, -6, -7)
    winter.live = false
    T.eq("c12 before the first live tick: nil pack", mgr:getSnowWater(), nil)
    T.eq("c12 nil frozen", mgr:isGroundFrozen(), nil)
    T.eq("c12 nil index", mgr:getFrostIndex(), nil)
    S273.tick(1)
    T.near("c12 pack", mgr:getSnowWater(), winter.snowWaterMm, 1e-9)
    T.eq("c12 frozen", mgr:isGroundFrozen(), true)
    T.eq("c12 index", mgr:getFrostIndex(), 57)
    mgr.settings.enabled = false
    T.eq("c12 switched off: nil", mgr:getSnowWater(), nil)
    T.eq("c12 switched off: nil frozen", mgr:isGroundFrozen(), nil)
    S273.tick(1)
    mgr.settings.enabled = true
    T.eq("c12 back on, before a tick: still nil", mgr:getSnowWater(), nil)
    S273.tick(1)
    T.ok("c12 after a tick: values again", mgr:getSnowWater() ~= nil)
end)

group("c10 save and load", function()
    local function xmlStub()
        local xml = {}
        function xml:setInt(k, v) self[k] = v end
        function xml:setFloat(k, v) self[k] = v end
        function xml:setBool(k, v) self[k] = v end
        function xml:setString(k, v) self[k] = v end
        return xml
    end
    local function reader(xml)
        local get = {}
        for k, v in pairs(xml) do if type(v) ~= "function" then get[k] = v end end
        function get:getInt(k) return rawget(self, k) end
        function get:getFloat(k) return rawget(self, k) end
        function get:getBool(k) return rawget(self, k) end
        function get:getString(k) return rawget(self, k) end
        function get:hasProperty(k) return rawget(self, k) ~= nil end
        return get
    end
    local function restore()
        winter.snowWaterMm, winter.frostIndex, winter.live = -1, -1, true
        S273.LOG = {}
        S273.quiet(function() mgr.saveLoad:restoreMissionWater({}) end)
    end
    reset(42.5, 31.25)
    local xml = xmlStub()
    S273.quiet(function() mgr.saveLoad:saveToXMLFile(xml) end)
    mgr.saveLoad._staged = nil
    S273.quiet(function() mgr.saveLoad:loadFromXMLFile(reader(xml)) end)
    restore()
    T.near("c10 XML pack", winter.snowWaterMm, 42.5, 1e-6)
    T.near("c10 XML index", winter.frostIndex, 31.25, 1e-6)
    T.eq("c10 a loaded state is not live yet", winter.live, false)
    reset(7, 12)
    local tbl
    S273.quiet(function() tbl = mgr.saveLoad:buildStateTable() end)
    mgr.saveLoad._staged = nil
    S273.quiet(function() mgr.saveLoad:applyStateTable(tbl) end)
    restore()
    T.near("c10 ledger pack", winter.snowWaterMm, 7, 1e-6)
    T.near("c10 ledger index", winter.frostIndex, 12, 1e-6)
    tbl.snowWaterMm, tbl.frostIndex = nil, nil
    mgr.saveLoad._staged = nil
    S273.quiet(function() mgr.saveLoad:applyStateTable(tbl) end)
    restore()
    T.eq("c10 old save: pack 0", winter.snowWaterMm, 0)
    T.eq("c10 old save: index 0", winter.frostIndex, 0)
    T.eq("c10 old save: one log line", S273.logCount("no snow water"), 1)
    reset(9, 9)
    mgr.saveLoad._staged = nil
    g_currentMission.missionInfo = g_currentMission.missionInfo or {}
    local was = g_currentMission.missionInfo.isValid
    g_currentMission.missionInfo.isValid = true
    S273.quiet(function() mgr:resetOldWaterModel() end)
    g_currentMission.missionInfo.isValid = was
    T.eq("c10 part A's reset: pack 0", winter.snowWaterMm, 0)
    T.eq("c10 part A's reset: index 0", winter.frostIndex, 0)
end)

group("c11 and c21 sync", function()
    local function deliver(ev)
        local s = _sfMockStream()
        ev:writeStream(s, nil)
        local server, client = g_server, g_client
        g_server, g_client = nil, {}
        local rx = CropStressWinterStateEvent.emptyNew()
        rx:readStream(s, nil)
        g_server, g_client = server, client
    end
    reset(10); winterClock(); sky(-8, -6, -7)
    S273.tick(1)
    T.eq("c11 first tick sends", #SENT, 1)
    S273.tick(1)
    T.eq("c11 a 0.02 mm change does not send", #SENT, 1)
    winter.snowWaterMm = winter.snowWaterMm + 1.2
    S273.tick(1)
    T.eq("c11 1 mm change sends", #SENT, 2)
    winter.frostIndex = 57
    S273.tick(1)
    T.eq("c11 a flag flip sends", #SENT, 3)
    winter.frostIndex = 0; winter.snowWaterMm = 0.8
    winter.lastSent = { pack = 0.8, melt = 0, frozen = false }
    sky(-8, -6, -7); winter.snowWaterMm = 0.4
    S273.tick(1)
    T.eq("c11 the pack leaving the HUD sends", #SENT, 4)
    winter.snowWaterMm = 400; sky(8, 12, 10)
    S273.setClock(11, 1, 12, 1)
    S273.tick(1)
    T.eq("c21 melt over 1 mm sends", #SENT, 5)

    -- The join hook sends the state to the new connection.
    local joined = {}
    reset(33, 57); winter.lastHourMeltMm = 2.5
    local conn = { sendEvent = function(_, ev)
        if getmetatable(ev) == CropStressWinterStateEvent_mt then joined[#joined + 1] = ev end
    end }
    S273.quiet(function() pcall(mgr.sendInitialClientState, mgr, conn) end)
    T.eq("c11 join sends the winter state", #joined, 1)

    -- Receive it on a client manager.
    local serverWinter = mgr.winterWater
    mgr.winterWater = WinterWater.new(mgr)
    local server = g_server
    g_server = nil
    T.eq("c12 a client before the first event: nil", mgr:getSnowWater(), nil)
    T.eq("c12 client: no status line either", mgr:getWinterStatusText(), nil)
    g_server = server
    deliver(joined[1])
    g_server = nil
    T.near("c11 client pack", mgr:getSnowWater(), 33, 1e-6)
    T.eq("c11 client frozen", mgr:isGroundFrozen(), true)
    T.eq("c12 client: the index is not sent", mgr:getFrostIndex(), nil)
    local text = mgr:getWinterStatusText()
    T.ok("c21 client text: snow water", text ~= nil and text:find("Snow water 33 mm", 1, true) ~= nil, tostring(text))
    T.ok("c21 client text: frozen", text ~= nil and text:find("Ground frozen", 1, true) ~= nil)
    T.ok("c21 frozen: no refilling claim", text ~= nil and text:find("snow melt", 1, true) == nil)
    g_server = server
    local sender = WinterWater.new(mgr)
    sender.snowWaterMm, sender.lastHourMeltMm = 33, 2.5
    deliver(sender:newStateEvent())
    g_server = nil
    text = mgr:getWinterStatusText()
    T.ok("c21 client text: refilling", text ~= nil and text:find("snow melt", 1, true) ~= nil, tostring(text))
    local client = mgr.winterWater
    local packBefore = client.snowWaterMm
    g_client = {}
    S273.tick(1)
    T.eq("c11 a client never runs the winter model", client.snowWaterMm, packBefore)
    g_client = nil
    g_server = server
    mgr.winterWater = serverWinter
end)

group("console", function()
    reset(); winterClock()
    S273.quiet(function() mgr:consoleSetSnow("20") end)
    S273.quiet(function() mgr:consoleSetFrost("99") end)
    T.eq("csSetSnow", winter.snowWaterMm, 20)
    T.eq("csSetFrost clamps to the cap", winter.frostIndex, 57)
    S273.quiet(function() mgr:consoleSetSnow("-3") end)
    T.eq("csSetSnow clamps at 0", winter.snowWaterMm, 0)
    S273.quiet(function() mgr:consoleSetSnow("x") end)
    T.eq("csSetSnow ignores junk", winter.snowWaterMm, 0)
end)

group("the HUD line, entered through draw", function()
    reset(12); winterClock()
    local hud = mgr.hudOverlay
    local drawn = {}
    local realRender, realGui = renderText, g_gui
    for _, n in ipairs({ "setOverlayColor", "renderOverlay", "setTextColor", "setTextBold", "setTextAlignment" }) do
        _G[n] = _G[n] or function() end
    end
    RenderText = RenderText or { ALIGN_LEFT = 1, ALIGN_CENTER = 2, ALIGN_RIGHT = 3 }
    renderText = function(_, _, _, text) drawn[#drawn + 1] = tostring(text) end
    g_gui = nil
    hud.isVisible, hud.fillOverlay, hud.displayRows = true, hud.fillOverlay or 1, {}
    hud.selectedFieldId = nil
    local ok, err = pcall(hud.draw, hud)
    renderText, g_gui = realRender, realGui
    T.ok("HUD draw runs", ok, tostring(err))
    local seen = false
    for _, t in ipairs(drawn) do if t:find("Snow water 12 mm", 1, true) then seen = true end end
    T.ok("HUD with no field rows still shows the snow water", seen, table.concat(drawn, " | "))
end)

-- A forecast with a window per slot: { hours, snow scale, tMin, tMax }.
local function forecastT(slots)
    forecast(slots)
    for i, it in ipairs(env.weather.forecastItems) do
        local v = env.weather:getForecastInstanceVariation(it)
        v.minTemperature, v.maxTemperature = slots[i][3], slots[i][4]
    end
end

group("review 1: a skip that thaws and refreezes splits its water by the hour", function()
    -- 12 mild hours thaw the ground (their melt soaks in), 12 hard hours refreeze it.
    local function setup()
        reset(40, 57); S273.setClock(11, 1, 0, 1); setTop(40)
        forecastT({ { 3, nil, 8, 8 }, { 6, nil, -20, -20 } })
    end
    setup(); sky(-20, -20, -20)
    winter.forecastCache = WinterWater.snapshotForecast()
    S273.tick(9)
    local melt = winter.lastTickMeltMm
    T.ok("review 1: the mild hours melted", melt > 5)
    T.ok("review 1: frozen again at the end", winter:isFrozen())
    T.ok(string.format("review 1: the thawed hours' melt soaked in (%.1f mm of %.1f)", topMm() - 40, melt),
        topMm() - 40 > 0.5 * melt)
end)

group("review 1: a skip mostly thawed keeps the water of its frozen hours out", function()
    reset(400, 57); S273.setClock(11, 1, 0, 1); setTop(40); sky(8, 8, 8)
    forecastT({ { 12, nil, 8, 8 } })
    winter.forecastCache = WinterWater.snapshotForecast()
    S273.tick(9)
    T.ok("review 1: thawed at the end", not winter:isFrozen())
    local melt = winter.lastTickMeltMm
    T.ok("review 1: the first frozen hour ran off", d7().lastRunoff > 0)
    T.near("review 1: melt = soaked in + runoff", topMm() - 40 + d7().lowerMm - 30 + d7().lastRunoff + d7().lastDrainOut, melt, 1.0)
end)

group("review 2: each skipped hour takes its slot's temperatures", function()
    reset(); S273.setClock(11, 1, 0, 1)
    forecastT({ { 6, 1, -8, -8 }, { 6, nil, 10, 10 } })
    winter.forecastCache = WinterWater.snapshotForecast()
    sky(10, 10, 10)                                  -- the sky the player wakes to
    S273.tick(6)
    local f = W.timeFactor(1)
    T.near("review 2: six snow hours at -8 C stayed snow", winter.snowWaterMm, 6 * (0.34 * f - 0.4 * f / 24), 0.5)
    T.eq("review 2: nothing melted", winter.lastTickMeltMm, 0)
end)

group("review 3: a skip past forecast snow that ends in rain counts rain once", function()
    local function run(snowHours)
        reset(); S273.setClock(11, 1, 0, 1); setTop(20)
        forecastT({ { snowHours, 1, 5, 5 }, { 20, nil, 5, 5 } })
        winter.forecastCache = WinterWater.snapshotForecast()
        sky(5, 5, 5, 0, 0.2)                          -- raining when the player wakes
        S273.tick(6)
        return topMm() - 20 + d7().lowerMm - 30 + d7().lastDrainOut + d7().lastE + d7().lastTa
    end
    local f = W.timeFactor(1)
    local rainOnly, half = run(0), run(3)
    T.ok("review 3: rain without snow hours", rainOnly > 0)
    T.near("review 3: three snow hours replace three rain hours", half, rainOnly * 0.5 + 3 * 0.34 * f, 1.0)
end)

group("review 4: no rain slots, no invented rain on forecast days 1-2", function()
    reset(); winterClock(30); sky(-2, -2, -2)
    local dry = { { weight = 1, variations = { { weight = 1, minHours = 2, maxHours = 2, minTemperature = -2, maxTemperature = -2 } } } }
    env.weather.weatherObjects = { dry, dry, dry, dry }
    env.cloudUpdater = { getCloudCoverage = function() return 1.0 end }
    winter.seasonStats, mgr.weatherIntegration.seasonWindows = {}, nil
    mgr.weatherIntegration.isRaining, mgr.weatherIntegration.rainMmPerRealHour = false, 0
    setTop(40)
    local fc = mgr.weatherIntegration:getMoistureForecast(7, 3)
    T.ok("review 4: day 1 adds no water", W.valueToMm(fc[1], LOAM) <= 40 + 1e-6, tostring(W.valueToMm(fc[1], LOAM)))
    env.cloudUpdater, env.weather.weatherObjects = nil, nil
    winter.seasonStats, mgr.weatherIntegration.seasonWindows = {}, nil
end)

group("review 6: the HUD puts each winter fact on its own line", function()
    reset(12, 57); winterClock()
    local lines = mgr:getWinterStatusLines()
    T.eq("two lines", lines and #lines, 2)
    local hud, drawn = mgr.hudOverlay, {}
    local realRender, realGui = renderText, g_gui
    renderText = function(_, _, _, text) drawn[tostring(text)] = true end
    g_gui = nil
    hud.isVisible, hud.displayRows, hud.selectedFieldId = true, {}, nil
    pcall(hud.draw, hud)
    renderText, g_gui = realRender, realGui
    T.ok("HUD drew them separately", lines ~= nil and drawn[lines[1]] == true and drawn[lines[2] or ""] == true)
end)

group("review 1: a half-frozen span takes half of part A's rain", function()
    reset(); S273.setClock(5, 5, 1, 30); sky(10, 10, 10, 0, 0.5)
    mgr.weatherIntegration:update()
    local function run(state)
        setTop(40); d7().lowerMm = 30; d7().evapDepl = LOAM.tewMm
        soil:setWinterTick(state)
        S273.quiet(function() soil:hourlyUpdate(mgr.weatherIntegration, 1) end)
        return topMm() - 40 + d7().lastTa + d7().lastE, d7().lastRunoff
    end
    local open = run(nil)
    local half, runoff = run({ shutShare = 0.5 })
    T.ok("half-frozen: it rained", open > 0.5)
    T.near("half-frozen: half the rain soaks in", half, open / 2, 0.02)
    T.near("half-frozen: the other half runs off", runoff, open / 2, 0.02)
end)

group("frozen ground: the daily settle moves no water between places", function()
    reset(); S273.setClock(11, 1, 0, 30)
    local d = d7()
    local function cells()
        d.cells, d.cellSum, d.cellCount = {}, 0, 0
        S273.quiet(function()
            soil:_writeCell(7, 10, 10, 0.9)
            soil:_writeCell(7, 11, 10, 0.2)
        end)
    end
    cells(); winter.frostIndex = 57
    S273.quiet(function() soil:settleDaily(1) end)
    T.near("level: frozen, the wet cell keeps its water", d.cells[10][10].moisture, 0.9, 1e-9)
    T.near("level: frozen, the dry cell keeps its water", d.cells[11][10].moisture, 0.2, 1e-9)
    winter.frostIndex = 0
    S273.quiet(function() soil:settleDaily(1) end)
    T.ok("level: thawed, the wet cell gives water", d.cells[10][10].moisture < 0.9 - 1e-6)
    T.ok("level: thawed, the dry cell takes water", d.cells[11][10].moisture > 0.2 + 1e-6)

    -- The map path: no drain call while frozen, but the field mean is still re-read.
    local saved = { soil.mapActive, soil._drainFieldOnMap, soil.valueMap, soil._getCompleteFieldPolygons,
        soil._markAggregateCurrent, d.aggregateDirty }
    local drains, reads, marks = 0, 0, 0
    soil.mapActive = function() return true end
    soil._drainFieldOnMap = function() drains = drains + 1; return true end
    soil._getCompleteFieldPolygons = function() return { {} } end
    soil._markAggregateCurrent = function() marks = marks + 1 end
    soil.valueMap = { readAverageOfPolygon = function() end,
        readAverageOfPolygons = function() reads = reads + 1; return "OK", 0.5 end }
    winter.frostIndex = 57
    S273.quiet(function() soil:settleDaily(1) end)
    T.eq("level: map, frozen, no drain", drains, 0)
    T.ok("level: map, frozen, the mean is still re-read", reads > 0 and marks == reads)
    winter.frostIndex = 0
    S273.quiet(function() soil:settleDaily(1) end)
    T.ok("level: map, thawed, drains", drains > 0)
    soil.mapActive, soil._drainFieldOnMap, soil.valueMap, soil._getCompleteFieldPolygons,
        soil._markAggregateCurrent, d.aggregateDirty = saved[1], saved[2], saved[3], saved[4], saved[5], saved[6]
end)

group("review 2: a light snow slot takes its whole hours from part A's rain", function()
    reset(); S273.setClock(11, 1, 16, 1); sky(-8, -8, -8, 0.3)
    forecast({ { 8, 0.3 } })                       -- 16:00 to 24:00
    S273.tick(1)                                   -- caches the forecast
    env.weather.forecastItems = {}
    S273.setClock(11, 1, 20, 1)                    -- a sleep of 4 hours ends: hours 16 to 19
    local r = winter:tick(mgr.weatherIntegration, 4, W.timeFactor(1))
    T.eq("review 2: no rain share in four snow hours of scale 0.3", r.rainShare, 0)
end)

group("review 2: the sleep reads each hour's temperature at the hour's middle", function()
    -- window -2 / +2: hours 08:00 and 09:00 read at 08:30 and 09:30 are -0.26 and +0.26 C;
    -- read at the hour's start they are -0.52 and 0.00 C, which melts nothing.
    reset(500); S273.setClock(11, 1, 8, 1); sky(-2, 2, -2)
    env.weather.forecastItems = nil
    S273.tick(2)
    local want = math.max(0, WinterWater.dayCurveTemp(-2, 2, 9.5)) * 3.0 / 24 * W.timeFactor(1)
    T.near("review 2: the 09:00 hour melts at its 09:30 temperature", winter.lastTickMeltMm, want, 0.15)
    T.ok("review 2: and does melt", winter.lastTickMeltMm > 0.5)
end)

group("review 2: ground not yet known after a load takes water, as isGroundFrozen() says", function()
    mgr.fieldById[7].areaHa = 1.0
    reset(0, 57); winterClock(); sky(-8, -6, -7); setTop(60)
    winter.live = false
    T.eq("review 2: getter says unknown", mgr:isGroundFrozen(), nil)
    soil:applyWaterAtCell(7, 150, 150, 20)
    T.ok("review 2: the write lands", topMm() > 60)
    winter.live = true
end)

group("review 2: gate runoff does not outlive a reset", function()
    mgr.fieldById[7].areaHa = 1.0
    reset(0, 57); winterClock(); sky(-8, -6, -7); setTop(60)
    soil:applyWaterAtCell(7, 150, 150, 20)
    T.ok("review 2: counted", (soil.frozenRunoff[7] or 0) > 0)
    mgr.saveLoad._staged = nil
    g_currentMission.missionInfo = g_currentMission.missionInfo or {}
    local was = g_currentMission.missionInfo.isValid
    g_currentMission.missionInfo.isValid = true
    S273.quiet(function() mgr:resetOldWaterModel() end)
    g_currentMission.missionInfo.isValid = was
    T.eq("review 2: cleared by the reset", soil.frozenRunoff[7], nil)
end)
