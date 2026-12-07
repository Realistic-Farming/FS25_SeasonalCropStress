--!load: src/WaterBalance.lua, src/SoilMoistureSystem.lua, src/events/CropStressMoistureInitEvent.lua, src/CropStressManager.lua, src/settings/CropStressSettingsPanel.lua, src/events/CropStressHeatRequestEvent.lua, src/events/CropStressHeatResultEvent.lua
-- SCS #191: csSimulateHeat and the settings panel's Simulate Heat Wave button never
-- run the hourly moisture and stress simulation on a pure multiplayer client. The
-- engine creates g_server only for singleplayer and a hosted game
-- (MPLoadingScreen:startLocal :416, :startServer :436); a joining client has
-- g_client only. The soil hourly update is the REAL SoilMoistureSystem one, counted.

local function group(name, fn)
    local ok, err = pcall(fn)
    if not ok then T.ok(name .. " [group crashed]", false, tostring(err)) end
    g_server = { broadcastEvent = function() end }
    g_cropStressManager = nil
end

--- A manager with a real ZONE soil system (field 1 at 0.6), a counted stress
--- modifier and a weather double whose evaporation follows the temperature.
local function heatManager()
    -- A bare instance: CropStressManager.new() constructs every subsystem; this
    -- spec needs only consoleSimulateHeat and the three members it reads.
    local mgr = setmetatable({}, CropStressManager)
    local soil = SoilMoistureSystem.new(mgr)
    soil.isInitialized = true
    soil.providerMode = "ZONE"
    soil.fieldData[1] = { fieldId = 1, moisture = 0.6, soilType = "loamy", cells = {}, cellSum = 0, cellCount = 0 }
    local counts = { soil = 0, stress = 0 }
    local realHourly = soil.hourlyUpdate
    soil.hourlyUpdate = function(self, ...) counts.soil = counts.soil + 1; return realHourly(self, ...) end
    mgr.soilSystem = soil
    mgr.stressModifier = { hourlyUpdate = function() counts.stress = counts.stress + 1 end }
    mgr.weatherIntegration = {
        -- SCS-273: the weather hands the soil its span's rain and demand in mm.
        currentTemp = 20.0, isRaining = true, rainScale = 0.2, rainMmPerRealHour = 0.46,
        tempWindowMin = 12.0, tempWindowMax = 20.0, tempWindowSource = "WINDOW",
        getRainMm = function(self, wetHours) return self.isRaining and self.rainMmPerRealHour * (wetHours or 1) or 0 end,
        getSpanReferenceEt = function(self, hours) return ((self.tempWindowMax or 0) > 30 and 2.0 or 1.0) * (hours or 1) end,
    }
    return mgr, soil, counts
end

local function panelFor(mgr)
    g_cropStressManager = mgr
    local popups = {}
    local panel = setmetatable({}, { __index = CropStressSettingsPanel })
    panel.showPopup = function(self, msg) popups[#popups + 1] = msg end
    return panel, popups
end

group("C client", function()
    local mgr, soil, counts = heatManager()
    g_server = nil
    local ret = mgr:consoleSimulateHeat("3")
    T.eq("C1a a client's csSimulateHeat returns nothing for the console to echo (#191 follow-up: it may send a request)", ret, nil)
    T.eq("C1b and runs no soil hourly update", counts.soil, 0)
    T.eq("C1c nor any stress hourly update", counts.stress, 0)
    T.eq("C1d the client's field moisture is untouched", soil.fieldData[1].moisture, 0.6)
    T.eq("C1e the weather is never overridden", mgr.weatherIntegration.currentTemp, 20.0)

    local panel, popups = panelFor(mgr)
    panel:handleClick("admin_action_admin_heat", { actionId = "admin_heat" })
    T.eq("C2a a client admin's panel button runs no hourly update", counts.soil + counts.stress, 0)
    T.ok("C2b and never claims a simulation ran", type(popups[#popups]) == "string" and popups[#popups]:find("Simulated", 1, true) == nil, popups[#popups])
end)

group("H host", function()
    local mgr, soil, counts = heatManager()
    g_server = { broadcastEvent = function() end }
    local ret = mgr:consoleSimulateHeat("1")
    T.eq("H1a the host's csSimulateHeat returns nothing for the console to echo (H1b proves it ran)", ret, nil)
    -- SCS-273: each simulated day is one 24-hour span (a whole day of sun).
    T.eq("H1b one day is one 24-hour soil span", counts.soil, 1)
    T.eq("H1c and one 24-hour stress span", counts.stress, 1)
    T.ok("H1d the host's field dried", soil.fieldData[1].moisture < 0.6)
    T.eq("H1e the weather is restored", tostring(mgr.weatherIntegration.currentTemp) .. ":" .. tostring(mgr.weatherIntegration.rainMmPerRealHour)
        .. ":" .. tostring(mgr.weatherIntegration.tempWindowMax), "20.0:0.46:20.0")

    counts.soil, counts.stress = 0, 0
    local panel, popups = panelFor(mgr)
    panel:handleClick("admin_action_admin_heat", { actionId = "admin_heat" })
    T.eq("H2a the host panel button runs three days", counts.soil, 3)
    T.ok("H2b and reports the simulation", type(popups[#popups]) == "string" and popups[#popups]:find("Simulated 3-day heat wave", 1, true) ~= nil)
end)
