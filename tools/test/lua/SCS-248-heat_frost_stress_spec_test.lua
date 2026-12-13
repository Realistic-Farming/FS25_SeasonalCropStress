--!load: src/WaterBalance.lua, src/WeatherIntegration.lua, src/utils/GrowthStageSpans.lua, src/CropStressModifier.lua, src/SaveLoadHandler.lua, src/CropStressManager.lua, src/events/CropStressMoistureInitEvent.lua, src/integrations/CropStressNetworkSyncBridge.lua
-- #248 HEAT AND FROST STRESS. Before this change temperature never cost a crop any
-- yield: a heatwave at wheat flowering or a hard frost on heading wheat left the
-- harvest as it was. This bar pins:
--   H  heat builds up only in the flowering span, by temperature, half rate on wet ground
--   F  frost builds up after 2 cold hours in a row, at the current stage's threshold
--   N  no temperature reading means no heat or frost, never a guess
--   R  span names resolve per fruit type; an unknown name gives no heat or frost
--   K  the harvest keeps yield x (1 - drought) x (1 - heat) x (1 - frost), never below
--      1 - Max Yield Loss
--   S  heat and frost survive save and load; an old save loads 0
--   G  getStress stays moisture-only
--   M  the manager's read API: getHeatStress, getFrostStress, getYieldKeepFactor
--   P  multiplayer: the init event and the NetworkSync payload carry heat and frost
--
-- The fake FruitTypeDesc copies the engine contract: getGrowthStateByName returns
-- the state number for a name the fruit type defines, nil for any other name
-- (Community LUADOC Fruits/FruitTypeDesc.md; every engine caller nil-checks it).
-- The state names from invisible (1) to harvested have the same order in the
-- base-game foliage (data/foliage/<crop>/<crop>.xml) and in FS25_SalemSD_Beta3,
-- which adds tireTracks states after harvested for wheat and maize.

local function group(name, fn)
    local ok, err = pcall(fn)
    if not ok then T.ok(name .. " [group crashed]", false, tostring(err)) end
end

local STATES = {
    WHEAT  = { "invisible", "greenSmall", "greenSmall2", "greenMiddle", "greenMiddle2",
               "greenBig", "greenBig2", "harvestReady", "dead", "harvested" },
    BARLEY = { "invisible", "greenSmall", "greenSmall2", "greenMiddle", "greenMiddle2",
               "greenBig", "greenBig2", "harvestReady", "dead", "harvested" },
    MAIZE  = { "invisible", "greenSmall", "greenMiddle", "greenBig", "harvestReadyGreen",
               "harvestReadyGreen2", "harvestReady3", "dead", "harvestedGreen", "harvested" },
}

local function fruitDesc(name, states)
    local byName = {}
    for i, n in ipairs(states or STATES[name] or {}) do byName[n] = i end
    return {
        name = name,
        getGrowthStateByName = function(_self, n) return byName[n] end,
    }
end

local FRUITS = {}
local function useFruit(index, desc)
    FRUITS[index] = desc
    g_fruitTypeManager = { getFruitTypeByIndex = function(_, i) return FRUITS[i] end }
end

local function newModifier()
    local mod = CropStressModifier.new({ debugMode = false })
    if mod.initialize then mod:initialize() end
    mod.isInitialized = true
    return mod
end

local function field(fti, stage) return { fieldState = { fruitTypeIndex = fti, growthState = stage } } end

-- One tick of the temperature path, if it exists. Returns false when the
-- method is missing (the unchanged code), so the checks below fail by name.
local function tempHour(mod, f, fieldId, moisture, tempC, hours)
    if type(mod.processFieldTemperature) ~= "function" then return false end
    mod:processFieldStress(f, fieldId, moisture, hours)
    mod:processFieldTemperature(f, fieldId, moisture, tempC, hours)
    return true
end
local function heat(mod, id) return type(mod.getHeatStress) == "function" and mod:getHeatStress(id) or nil end
local function frost(mod, id) return type(mod.getFrostStress) == "function" and mod:getFrostStress(id) or nil end

local WET = 0.60   -- above wheat 0.35, barley 0.30, maize 0.40
local DRY = 0.32   -- below wheat and maize, above the 0.30 extreme-drought band

-- =========================================================
-- H. Heat
-- =========================================================
group("H heat", function()
    useFruit(1, fruitDesc("WHEAT"))
    local rate = CropStressModifier.HEAT_STRESS_RATE

    -- The bug: a 36 C hour at wheat flowering (greenBig2 = 7) on dry ground.
    local mod = newModifier()
    local ran = tempHour(mod, field(1, 7), 1, DRY, 36)
    T.ok("H1 NAMED: a 36 C hour at wheat flowering builds heat stress", ran and (heat(mod, 1) or 0) > 0,
        "heat " .. tostring(heat(mod, 1)) .. (ran and "" or " (no temperature path)"))
    T.near("H1 dry, at or above severe (34 C): one full rate", heat(mod, 1) or -1, rate or 0, 1e-12)

    mod = newModifier(); tempHour(mod, field(1, 7), 1, WET, 36)
    T.near("H2 wet ground (above criticalMoisture): half rate", heat(mod, 1) or -1, (rate or 0) * 0.5, 1e-12)

    mod = newModifier(); tempHour(mod, field(1, 7), 1, DRY, 32)
    T.near("H3 32 C: half way up the 30-34 ramp", heat(mod, 1) or -1, (rate or 0) * 0.5, 1e-12)

    mod = newModifier(); tempHour(mod, field(1, 7), 1, DRY, 30)
    T.near("H4 30 C (onset): nothing yet", heat(mod, 1) or -1, 0, 1e-12)

    mod = newModifier(); tempHour(mod, field(1, 6), 1, DRY, 40)
    T.near("H5 wheat boot (greenBig = 6) is outside the heat span", heat(mod, 1) or -1, 0, 1e-12)

    -- Maize: a step at 35 C, silking (harvestReadyGreen = 5) only.
    useFruit(2, fruitDesc("MAIZE"))
    mod = newModifier(); tempHour(mod, field(2, 5), 2, DRY, 35)
    T.near("H6 maize silking at 35 C: full rate", heat(mod, 2) or -1, rate or 0, 1e-12)
    mod = newModifier(); tempHour(mod, field(2, 5), 2, DRY, 34.9)
    T.near("H7 maize at 34.9 C: nothing", heat(mod, 2) or -1, 0, 1e-12)
    mod = newModifier(); tempHour(mod, field(2, 4), 2, DRY, 40)
    T.near("H8 maize greenBig (4) is outside the heat span", heat(mod, 2) or -1, 0, 1e-12)

    -- Barley: greenBig2 (7) is flowering on the base game. greenBig (6) also covers
    -- jointing and boot (coarse state), so it gets no flowering heat.
    useFruit(3, fruitDesc("BARLEY"))
    mod = newModifier(); tempHour(mod, field(3, 7), 3, 0.25, 40)   -- below barley 0.30
    T.near("H9 barley flowering (greenBig2 = 7) builds heat", heat(mod, 3) or -1, rate or 0, 1e-12)
    mod = newModifier(); tempHour(mod, field(3, 6), 3, 0.25, 40)
    T.near("H9b barley greenBig (coarse: jointing to flowering): no heat", heat(mod, 3) or -1, 0, 1e-12)

    -- Accrual caps at 1.0.
    mod = newModifier()
    for _ = 1, 500 do tempHour(mod, field(1, 7), 1, DRY, 40) end
    T.near("H10 heat stress caps at 1.0", heat(mod, 1) or -1, 1.0, 1e-12)

    -- A catch-up tick counts as one observed hour, not elapsedHours of the snapshot.
    mod = newModifier(); tempHour(mod, field(1, 7), 1, DRY, 36, 24)
    T.near("H11 a 24-hour catch-up tick adds one hour of heat", heat(mod, 1) or -1, rate or 0, 1e-12)

    -- The difficulty rateMultiplier scales heat like it scales drought.
    mod = newModifier(); mod:setRateMultiplier(2.0); tempHour(mod, field(1, 7), 1, DRY, 36)
    T.near("H12 rateMultiplier 2.0 doubles heat", heat(mod, 1) or -1, (rate or 0) * 2, 1e-12)
end)

-- =========================================================
-- F. Frost
-- =========================================================
group("F frost", function()
    useFruit(1, fruitDesc("WHEAT"))
    local mod = newModifier()
    -- greenBig2 covers heading, flowering (-1 C) and early grain fill (milk, -2 C).
    -- Coarse state: the most tolerant stage decides, so -2 C and moderate.
    local f = field(1, 7)
    tempHour(mod, f, 1, WET, -2.5)
    T.near("F1 first cold hour at heading costs nothing", frost(mod, 1) or -1, 0, 1e-12)
    tempHour(mod, f, 1, WET, -2.5)
    T.ok("F2 NAMED: a second hour at -2.5 C on heading wheat builds frost stress", (frost(mod, 1) or 0) > 0,
        "frost " .. tostring(frost(mod, 1)))
    T.near("F2 greenBig2 rate (moderate)", frost(mod, 1) or -1, 0.10, 1e-12)
    tempHour(mod, f, 1, WET, -2.0)
    T.near("F3 exactly at the threshold still counts (at or below)", frost(mod, 1) or -1, 0.20, 1e-12)
    tempHour(mod, f, 1, WET, 2)
    tempHour(mod, f, 1, WET, -3)
    T.near("F4 a warm hour breaks the run: the next cold hour is hour 1 again", frost(mod, 1) or -1, 0.20, 1e-12)
    mod = newModifier()
    for _ = 1, 4 do tempHour(mod, f, 1, WET, -1.9) end
    T.near("F4b coarse state: -1.9 C on greenBig2 wheat costs nothing", frost(mod, 1) or -1, 0, 1e-12)

    -- Tillering (greenSmall2 = 3) is hardy to -11 C.
    mod = newModifier()
    for _ = 1, 4 do tempHour(mod, field(1, 3), 1, WET, -8) end
    T.near("F5 -8 C on tillering wheat: no frost stress", frost(mod, 1) or -1, 0, 1e-12)
    for _ = 1, 2 do tempHour(mod, field(1, 3), 1, WET, -11) end
    T.near("F6 exactly -11 C for 2 hours on tillering wheat: slight", frost(mod, 1) or -1, 0.05, 1e-12)
    mod = newModifier()
    for _ = 1, 3 do tempHour(mod, field(1, 4), 1, WET, -10.9) end
    T.near("F6b -10.9 C on tillering wheat (greenMiddle): nothing", frost(mod, 1) or -1, 0, 1e-12)

    -- Jointing (greenMiddle2 = 5): -4 C. Boot (greenBig = 6): -2 C.
    mod = newModifier()
    for _ = 1, 2 do tempHour(mod, field(1, 5), 1, WET, -3) end
    T.near("F7 -3 C on jointing wheat: above -4, nothing", frost(mod, 1) or -1, 0, 1e-12)
    mod = newModifier()
    for _ = 1, 2 do tempHour(mod, field(1, 6), 1, WET, -2) end
    T.near("F8 -2 C for 2 hours at boot: moderate", frost(mod, 1) or -1, 0.10, 1e-12)

    -- Ripe wheat (harvestReady = 8) takes no frost.
    mod = newModifier()
    for _ = 1, 4 do tempHour(mod, field(1, 8), 1, WET, -15) end
    T.near("F9 ripe wheat: no frost stress", frost(mod, 1) or -1, 0, 1e-12)

    -- A catch-up tick breaks the run: the skipped hours have no reading.
    mod = newModifier()
    tempHour(mod, f, 1, WET, -5)
    tempHour(mod, f, 1, WET, -5, 6)
    T.near("F10 a catch-up tick restarts the cold run", frost(mod, 1) or -1, 0, 1e-12)

    -- Frost stress caps at 1.0.
    mod = newModifier()
    for _ = 1, 40 do tempHour(mod, field(1, 6), 1, WET, -5) end
    T.near("F10b frost stress caps at 1.0", frost(mod, 1) or -1, 1.0, 1e-12)

    -- Maize: young plants recover (greenSmall, greenMiddle), later stages are lethal at -2 C.
    useFruit(2, fruitDesc("MAIZE"))
    mod = newModifier()
    for _ = 1, 2 do tempHour(mod, field(2, 2), 2, WET, -3) end
    T.near("F11 young maize (greenSmall): leaf scorch only", frost(mod, 2) or -1, 0.02, 1e-12)
    mod = newModifier()
    for _ = 1, 2 do tempHour(mod, field(2, 3), 2, WET, -3) end
    T.near("F11b maize greenMiddle (coarse: growing point may be below ground): scorch only",
        frost(mod, 2) or -1, 0.02, 1e-12)
    mod = newModifier()
    for _ = 1, 2 do tempHour(mod, field(2, 4), 2, WET, -2) end
    T.near("F11c maize greenBig: the lethal span starts here, at exactly -2 C", frost(mod, 2) or -1, 0.20, 1e-12)
    mod = newModifier()
    for _ = 1, 3 do tempHour(mod, field(2, 4), 2, WET, -1.9) end
    T.near("F11d maize greenBig at -1.9 C: nothing", frost(mod, 2) or -1, 0, 1e-12)
    mod = newModifier()
    for _ = 1, 2 do tempHour(mod, field(2, 5), 2, WET, -3) end
    T.near("F12 maize at silking: severe", frost(mod, 2) or -1, 0.20, 1e-12)
    mod = newModifier()
    for _ = 1, 4 do tempHour(mod, field(2, 7), 2, WET, -10) end
    T.near("F12b ripe maize (harvestReady3): no frost", frost(mod, 2) or -1, 0, 1e-12)

    -- Barley. greenBig is jointing and boot on the base game and jointing to grain
    -- fill on Salem: the most tolerant stage (jointing, -4 C) decides.
    useFruit(3, fruitDesc("BARLEY"))
    mod = newModifier()
    for _ = 1, 3 do tempHour(mod, field(3, 6), 3, WET, -1) end
    T.near("F13 NAMED (coarse state): three hours at -1 C on barley greenBig cost nothing",
        frost(mod, 3) or -1, 0, 1e-12)
    for _ = 1, 3 do tempHour(mod, field(3, 6), 3, WET, -3.9) end
    T.near("F13b -3.9 C on barley greenBig: nothing", frost(mod, 3) or -1, 0, 1e-12)
    mod = newModifier()
    for _ = 1, 2 do tempHour(mod, field(3, 6), 3, WET, -4) end
    T.near("F14 exactly -4 C for 2 hours on barley greenBig: moderate", frost(mod, 3) or -1, 0.10, 1e-12)
    mod = newModifier()
    for _ = 1, 2 do tempHour(mod, field(3, 7), 3, WET, -2) end
    T.near("F15 barley heading (greenBig2) at exactly -2 C: moderate", frost(mod, 3) or -1, 0.10, 1e-12)
    mod = newModifier()
    for _ = 1, 3 do tempHour(mod, field(3, 7), 3, WET, -1.9) end
    T.near("F15b barley heading at -1.9 C: nothing", frost(mod, 3) or -1, 0, 1e-12)
    mod = newModifier()
    for _ = 1, 2 do tempHour(mod, field(3, 4), 3, WET, -11) end
    T.near("F16 barley tillering (greenMiddle) at -11 C: slight", frost(mod, 3) or -1, 0.05, 1e-12)
    mod = newModifier()
    for _ = 1, 3 do tempHour(mod, field(3, 4), 3, WET, -10.9) end
    T.near("F16b barley tillering at -10.9 C: nothing", frost(mod, 3) or -1, 0, 1e-12)
end)

-- =========================================================
-- N. No reading, no stress
-- =========================================================
group("N no temperature", function()
    useFruit(1, fruitDesc("WHEAT"))
    local mod = newModifier()
    tempHour(mod, field(1, 7), 1, DRY, nil)
    tempHour(mod, field(1, 7), 1, DRY, nil)
    T.near("N1 nil temperature: no heat", heat(mod, 1) or -1, 0, 1e-12)
    T.near("N1 nil temperature: no frost", frost(mod, 1) or -1, 0, 1e-12)
    tempHour(mod, field(1, 7), 1, DRY, -5)
    tempHour(mod, field(1, 7), 1, DRY, nil)
    tempHour(mod, field(1, 7), 1, DRY, -5)
    T.near("N2 an hour with no reading breaks the cold run", frost(mod, 1) or -1, 0, 1e-12)

    -- WeatherIntegration: the 15.0 fallback is marked as a placeholder.
    local saved = g_currentMission
    g_currentMission = { environment = {} }
    local wi = WeatherIntegration.new({})
    local t, defaulted = wi:getTemperatureFromWeather()
    T.eq("N3 no weather route: getTemperatureFromWeather says defaulted", defaulted, true)
    T.near("N3 the placeholder value is unchanged", t, 15.0, 1e-12)
    T.ok("N4 getMeasuredTemp exists", type(wi.getMeasuredTemp) == "function")
    if type(wi.getMeasuredTemp) == "function" then
        T.eq("N4 before any read: getMeasuredTemp is nil", wi:getMeasuredTemp(), nil)
        wi:update()
        T.eq("N5 after a read with no route: still nil", wi:getMeasuredTemp(), nil)
        T.near("N5 currentTemp still the 15.0 placeholder for evaporation", wi.currentTemp, 15.0, 1e-12)
        g_currentMission = { environment = {}, weatherGuard = {
            getCurrentSky = function() return { temperature = 33.5 } end } }
        wi:update()
        T.near("N6 a WeatherGuard reading is measured", wi:getMeasuredTemp() or -99, 33.5, 1e-12)
        g_currentMission = { environment = { weather = { getCurrentTemperature = function() return -4 end } } }
        wi:update()
        T.near("N7 a vanilla reading is measured", wi:getMeasuredTemp() or -99, -4, 1e-12)
        g_currentMission = { environment = {} }
        wi:update()
        T.eq("N8 losing the route goes back to nil", wi:getMeasuredTemp(), nil)
        wi.realisticWeatherActive = true
        g_realisticWeather = { getTemperature = function() return 31 end }
        wi:update()
        T.near("N8b a RealisticWeather reading is measured", wi:getMeasuredTemp() or -99, 31, 1e-12)
        g_realisticWeather = nil
        wi.realisticWeatherActive = false
    end
    g_currentMission = saved

    -- The hourly loop reads getMeasuredTemp and passes it on.
    useFruit(1, fruitDesc("WHEAT"))
    local readTemp = nil
    local mgr = {
        debugMode = false,
        fieldById = { [1] = field(1, 7) },
        soilSystem = { fieldData = { [1] = { moisture = DRY, aggregateState = "CURRENT" } } },
        weatherIntegration = { getMeasuredTemp = function() return readTemp end },
    }
    local m = CropStressModifier.new(mgr); m:initialize()
    g_currentMission = { fieldManager = {} }
    m:hourlyUpdate(1)
    T.near("N9 hourlyUpdate with no reading: no heat", heat(m, 1) or -1, 0, 1e-12)
    readTemp = 36
    m:hourlyUpdate(1)
    T.near("N10 hourlyUpdate with 36 C: one hour of heat", heat(m, 1) or -1,
        CropStressModifier.HEAT_STRESS_RATE or 0, 1e-12)
    g_currentMission = saved
end)

-- =========================================================
-- R. Resolution by name
-- =========================================================
group("R resolution", function()
    T.ok("R0 GrowthStageSpans loaded", GrowthStageSpans ~= nil and type(GrowthStageSpans.resolve) == "function")
    local desc = fruitDesc("WHEAT")
    local a, b = GrowthStageSpans.resolve(desc, { first = "greenSmall2", last = "greenMiddle" })
    T.eq("R1 greenSmall2..greenMiddle resolves to 3..4", tostring(a) .. ".." .. tostring(b), "3..4")
    T.eq("R2 an unknown name does not resolve", GrowthStageSpans.resolve(desc, { first = "greenBig", last = "nope" }), nil)
    T.eq("R3 a reversed span does not resolve", GrowthStageSpans.resolve(desc, { first = "greenBig2", last = "greenBig" }), nil)
    T.eq("R4 a fruit type with no getGrowthStateByName does not resolve",
        GrowthStageSpans.resolve({ name = "X" }, { first = "a", last = "b" }), nil)
    T.eq("R5 resolveAll fails when one span fails",
        GrowthStageSpans.resolveAll(desc, { { first = "greenBig", last = "greenBig" }, { first = "x", last = "y" } }), nil)
    local boom = { getGrowthStateByName = function() error("engine error") end }
    T.eq("R6 an engine error is contained", GrowthStageSpans.resolve(boom, { first = "a", last = "a" }), nil)

    -- A map whose wheat has no greenBig2 state: no heat, no frost, no error.
    useFruit(4, fruitDesc("WHEAT", { "invisible", "greenSmall", "greenSmall2", "greenMiddle",
                                     "greenMiddle2", "greenBig", "harvestReady" }))
    local mod = newModifier()
    local ok, err = pcall(function()
        for _ = 1, 3 do tempHour(mod, field(4, 6), 4, DRY, -20) end
        tempHour(mod, field(4, 6), 4, DRY, 45)
    end)
    T.ok("R7 an unresolved stage name raises no error", ok, tostring(err))
    T.near("R7 unresolved names: no frost", frost(mod, 4) or -1, 0, 1e-12)
    T.near("R7 unresolved names: no heat", heat(mod, 4) or -1, 0, 1e-12)

    -- The same growth state number on another fruit type means another stage:
    -- resolution is per fruitTypeIndex, not per name.
    useFruit(5, fruitDesc("WINTERWHEAT", STATES.WHEAT))
    mod = newModifier(); tempHour(mod, field(5, 7), 5, DRY, 36)
    T.near("R8 the WINTERWHEAT alias takes the wheat stages", heat(mod, 5) or -1,
        CropStressModifier.HEAT_STRESS_RATE or 0, 1e-12)
    useFruit(6, fruitDesc("GRAPE", STATES.WHEAT))
    mod = newModifier(); tempHour(mod, field(6, 7), 6, DRY, 45)
    tempHour(mod, field(6, 7), 6, DRY, -20); tempHour(mod, field(6, 7), 6, DRY, -20)
    T.near("R9 a crop with no stage table: no heat", heat(mod, 6) or -1, 0, 1e-12)
    T.near("R9 a crop with no stage table: no frost", frost(mod, 6) or -1, 0, 1e-12)

    -- A new mission resolves again: initialize() drops the spans of the last map.
    useFruit(7, fruitDesc("WHEAT"))
    mod = newModifier(); tempHour(mod, field(7, 7), 7, DRY, 36)
    T.ok("R11 [reached] wheat on the first map builds heat", (heat(mod, 7) or 0) > 0)
    useFruit(7, fruitDesc("WHEAT", { "invisible", "greenSmall", "greenSmall2", "greenMiddle",
                                     "greenMiddle2", "greenBig", "harvestReady" }))
    mod = newModifier(); tempHour(mod, field(7, 7), 7, DRY, 36)
    T.near("R11 the next mission's map has no greenBig2: no heat", heat(mod, 7) or -1, 0, 1e-12)

    -- Every stage name in the table exists in the foliage state list of its crop.
    for crop, stages in pairs(CropStressModifier.TEMPERATURE_STAGES or {}) do
        local d = fruitDesc(crop:upper())
        local spans = {}
        if stages.heat then spans[#spans + 1] = stages.heat end
        for _, s in ipairs(stages.frost or {}) do spans[#spans + 1] = s end
        T.ok("R10 " .. crop .. ": every span resolves on the foliage states",
            GrowthStageSpans.resolveAll(d, spans) ~= nil)
    end
end)

-- =========================================================
-- G. getStress stays moisture-only; resets
-- =========================================================
group("G getStress and resets", function()
    useFruit(1, fruitDesc("WHEAT"))
    local mod = newModifier()
    tempHour(mod, field(1, 7), 1, WET, 40)
    tempHour(mod, field(1, 7), 1, WET, -5)
    tempHour(mod, field(1, 7), 1, WET, -5)
    T.ok("G1 [reached] heat and frost built up", (heat(mod, 1) or 0) > 0 and (frost(mod, 1) or 0) > 0)
    T.near("G1 getStress stays 0 on wet ground", mod:getStress(1), 0, 1e-12)

    useFruit(2, fruitDesc("BARLEY"))
    mod:processFieldStress(field(2, 2), 1, WET)
    T.near("G2 a new crop clears heat", heat(mod, 1) or -1, 0, 1e-12)
    T.near("G2 a new crop clears frost", frost(mod, 1) or -1, 0, 1e-12)

    tempHour(mod, field(1, 7), 1, WET, 40)
    mod:processFieldStress({ fieldState = { fruitTypeIndex = 0, growthState = 0 } }, 1, WET)
    T.near("G3 no crop clears heat", heat(mod, 1) or -1, 0, 1e-12)

    tempHour(mod, field(1, 7), 1, WET, 40)
    mod:resetStress(1)
    T.near("G4 resetStress clears heat", heat(mod, 1) or -1, 0, 1e-12)
end)

-- =========================================================
-- K. Harvest keep factor
-- =========================================================
group("K keep factor", function()
    local mod = newModifier()
    T.ok("K0 getYieldKeepFactor exists", type(mod.getYieldKeepFactor) == "function")
    mod.fieldStress[1] = 1.0
    mod.heatStress = mod.heatStress or {}
    mod.frostStress = mod.frostStress or {}
    mod.heatStress[1], mod.frostStress[1] = 1.0, 1.0
    local keep = type(mod.getYieldKeepFactor) == "function" and mod:getYieldKeepFactor(1) or nil
    T.near("K1 the combined loss stops at Max Yield Loss (0.30): keep 0.70, not 0.7^3",
        keep or -1, 0.70, 1e-12)
    mod:setMaxYieldLoss(0.75)
    mod.fieldStress[1] = 0.4   -- drought keep 1 - 0.4 x 0.75 = 0.70
    keep = type(mod.getYieldKeepFactor) == "function" and mod:getYieldKeepFactor(1) or nil
    T.near("K1b at Max Yield Loss 0.75 the three keeps multiply: 0.7^3", keep or -1, 0.7 * 0.7 * 0.7, 1e-12)
    mod.fieldStress[1] = 1.0
    keep = type(mod.getYieldKeepFactor) == "function" and mod:getYieldKeepFactor(1) or nil
    T.near("K1c full stress at 0.75: the floor 1 - 0.75 holds", keep or -1, 0.25, 1e-12)
    mod:setMaxYieldLoss(0.30)
    mod.fieldStress[2], mod.heatStress[2] = 0.0, 0.5
    keep = type(mod.getYieldKeepFactor) == "function" and mod:getYieldKeepFactor(2) or nil
    T.near("K2 heat alone: 1 - 0.5 x 0.30", keep or -1, 0.85, 1e-12)
    T.eq("K3 the impact string includes heat", mod:getYieldImpactString(2), "-15%")
    T.near("K4 an untracked field keeps 1.0",
        type(mod.getYieldKeepFactor) == "function" and mod:getYieldKeepFactor(99) or -1, 1.0, 1e-12)

    -- The harvest hook applies heat on a field with no drought stress.
    Utils = Utils or {}
    Utils.overwrittenFunction = Utils.overwrittenFunction or function(oldFunc, newFunc)
        return function(self, ...) return newFunc(self, oldFunc, ...) end
    end
    Cutter = { processCutterArea = function(self, _wa, _dt)
        self.spec_cutter.workAreaParameters.lastMultiplierArea =
            self.spec_cutter.workAreaParameters.lastMultiplierArea + 100
        return 100, 100
    end }
    g_vehicleTypeManager = { types = {} }
    getWorldTranslation = function() return 0, 0, 0 end
    g_farmlandManager = { getFarmlandAtWorldPosition = function() return { id = 2 } end }
    g_cropStressManager = { isInitialized = true, stressModifier = mod,
                            isSwitchedOff = function() return false end }
    local savedMission = g_currentMission
    g_currentMission = { time = 0 }
    CropStressModifier.harvestHookInstalled = false
    CropStressModifier.installHarvestHook()
    local cutter = { spec_cutter = { workAreaParameters = { lastMultiplierArea = 0 } } }
    Cutter.processCutterArea(cutter, { start = 1 }, 16)
    T.near("K5 NAMED: the harvest keeps 85 of 100 on a heat-stressed field with no drought",
        cutter.spec_cutter.workAreaParameters.lastMultiplierArea, 85, 1e-9)

    -- Frost only: the harvest must not skip it.
    mod.fieldStress[3], mod.heatStress[3], mod.frostStress[3] = 0.0, 0.0, 0.5
    g_farmlandManager = { getFarmlandAtWorldPosition = function() return { id = 3 } end }
    cutter = { spec_cutter = { workAreaParameters = { lastMultiplierArea = 0 } } }
    Cutter.processCutterArea(cutter, { start = 1 }, 16)
    T.near("K6 a frost-only field keeps 85 of 100",
        cutter.spec_cutter.workAreaParameters.lastMultiplierArea, 85, 1e-9)

    -- Drought and heat together: drought counts once.
    mod:setMaxYieldLoss(0.75)
    mod.fieldStress[4], mod.heatStress[4], mod.frostStress[4] = 0.5, 0.5, 0.0
    g_farmlandManager = { getFarmlandAtWorldPosition = function() return { id = 4 } end }
    cutter = { spec_cutter = { workAreaParameters = { lastMultiplierArea = 0 } } }
    Cutter.processCutterArea(cutter, { start = 1 }, 16)
    T.near("K7 drought 0.5 at 0.75 and heat 0.5: keeps (1 - 0.375) x (1 - 0.15) = 53.125 of 100",
        cutter.spec_cutter.workAreaParameters.lastMultiplierArea, 100 * 0.625 * 0.85, 1e-9)
    mod:setMaxYieldLoss(0.30)
    g_currentMission = savedMission
    g_cropStressManager = nil
end)

-- =========================================================
-- S. Save and load
-- =========================================================
group("S save and load", function()
    SoilMoistureSystem = SoilMoistureSystem or { SOIL_PARAMS = { loamy = {} } }
    local function handler(sm)
        local mgr = {
            soilSystem = { fieldData = { [1] = { moisture = 0.5, soilType = "loamy" },
                                         [2] = { moisture = 0.5, soilType = "loamy" } } },
            stressModifier = sm,
            irrigationManager = { systems = {}, activateSystem = function() end },
            hudOverlay = { isVisible = false, firstRunShown = false },
        }
        local sl = SaveLoadHandler.new(mgr)
        sl.isInitialized = true
        return sl, mgr
    end
    local src = newModifier()
    src.fieldStress[1] = 0.25
    src.heatStress = src.heatStress or {}
    src.frostStress = src.frostStress or {}
    src.heatStress[1], src.frostStress[1] = 0.4, 0.6

    -- StateLedger table path.
    local a = handler(src)
    local snap = a:buildStateTable()
    local dstMod = newModifier()
    local b = handler(dstMod)
    b:applyStateTable(snap)
    b:restoreMissionWater()
    T.near("S1 ledger: heat round-trips", heat(dstMod, 1) or -1, 0.4, 1e-6)
    T.near("S1 ledger: frost round-trips", frost(dstMod, 1) or -1, 0.6, 1e-6)
    T.near("S1 ledger: drought stress unchanged", dstMod:getStress(1), 0.25, 1e-6)
    T.eq("S2 ledger: a zero field writes no heat key", snap.fields[2] and snap.fields[2].heatStress, nil)

    -- Career XML path (the prelude's in-memory XML handle).
    local xml = {}
    local okSave, errSave = pcall(function() a:saveToXMLFile(xml) end)
    T.ok("S3 [reached] saveToXMLFile ran", okSave, tostring(errSave))
    local wroteHeat = false
    for k, v in pairs(xml) do
        if type(k) == "string" and k:find("#heatStress", 1, true) and math.abs(v - 0.4) < 1e-6 then wroteHeat = true end
    end
    T.ok("S3 the career XML holds heatStress", wroteHeat)
    dstMod = newModifier()
    b = handler(dstMod)
    b:loadFromXMLFile(xml)
    b:restoreMissionWater()
    T.near("S4 XML: heat round-trips", heat(dstMod, 1) or -1, 0.4, 1e-6)
    T.near("S4 XML: frost round-trips", frost(dstMod, 1) or -1, 0.6, 1e-6)

    -- A save from before #248: no heat or frost attributes.
    local old = {}
    for k, v in pairs(xml) do
        if not (type(k) == "string" and (k:find("#heatStress", 1, true) or k:find("#frostStress", 1, true))) then
            old[k] = v
        end
    end
    dstMod = newModifier()
    dstMod.heatStress = dstMod.heatStress or {}
    dstMod.heatStress[1] = 0.9   -- stale value from before the load
    b = handler(dstMod)
    b:loadFromXMLFile(old)
    b:restoreMissionWater()
    T.near("S5 an old save loads heat 0", heat(dstMod, 1) or -1, 0, 1e-12)
    T.near("S5 an old save loads frost 0", frost(dstMod, 1) or -1, 0, 1e-12)
    T.near("S5 an old save keeps its drought stress", dstMod:getStress(1), 0.25, 1e-6)
end)

-- =========================================================
-- M. The manager's read API
-- =========================================================
group("M manager", function()
    local mod = newModifier()
    mod.fieldStress[1] = 0.5
    mod.heatStress[1], mod.frostStress[1] = 0.2, 0.4
    local off = false
    local m = setmetatable({ stressModifier = mod }, CropStressManager)
    m.isSwitchedOff = function() return off end
    T.ok("M0 getHeatStress and getFrostStress exist",
        type(m.getHeatStress) == "function" and type(m.getFrostStress) == "function")
    if type(m.getHeatStress) ~= "function" then return end
    T.near("M1 getHeatStress delegates", m:getHeatStress(1), 0.2, 1e-12)
    T.near("M1 getFrostStress delegates", m:getFrostStress(1), 0.4, 1e-12)
    T.near("M2 getStress stays drought only", m:getStress(1), 0.5, 1e-12)
    T.near("M3 getYieldKeepFactor is the combined factor",
        m:getYieldKeepFactor(1), (1 - 0.5 * 0.30) * (1 - 0.2 * 0.30) * (1 - 0.4 * 0.30), 1e-12)
    mod.fieldStress[2], mod.heatStress[2], mod.frostStress[2] = 1.0, 1.0, 1.0
    T.near("M3b the manager keeps the Max Yield Loss floor", m:getYieldKeepFactor(2), 0.70, 1e-12)
    off = true
    T.eq("M4 switched off: getHeatStress nil", m:getHeatStress(1), nil)
    T.eq("M4 switched off: getFrostStress nil", m:getFrostStress(1), nil)
    off = false
    local bare = setmetatable({}, CropStressManager)
    T.near("M5 no stressModifier: heat 0", bare:getHeatStress(1), 0, 1e-12)
    T.near("M5 no stressModifier: frost 0", bare:getFrostStress(1), 0, 1e-12)
end)

-- =========================================================
-- P. Multiplayer: the host's heat and frost reach the client
-- =========================================================
group("P multiplayer", function()
    -- The prelude's typed FIFO has no u16; the same pair f245_harness.lua adds.
    streamWriteUInt16 = streamWriteUInt16 or function(st, v) st.q[#st.q + 1] = { t = "u16", v = v } end
    streamReadUInt16 = streamReadUInt16 or function(st)
        local e = st.q[st.r]
        if e == nil then st.underflows = st.underflows + 1; return nil end
        st.r = st.r + 1
        if e.t ~= "u16" then st.typeErrors = st.typeErrors + 1 end
        return e.v
    end
    local savedServer, savedMgr = g_server, g_cropStressManager
    local fieldData = { [1] = { moisture = 0.4, aggregateState = "CURRENT" },
                        [2] = { moisture = 0.5, aggregateState = "CURRENT" } }
    local host = newModifier()
    host.fieldStress[1] = 0.2
    host.heatStress[1], host.frostStress[1] = 0.3, 0.6

    -- The init event (join and hourly push without NetworkSync).
    local s = _sfMockStream()
    local ev = CropStressMoistureInitEvent.new(fieldData, host.fieldStress, host.heatStress, host.frostStress)
    ev:writeStream(s)
    g_server = nil
    local client = newModifier()
    client.heatStress[2] = 0.9   -- stale client value; the host says 0
    g_cropStressManager = { soilSystem = { fieldData = {} }, stressModifier = client }
    local rx = CropStressMoistureInitEvent.emptyNew()
    local ok, err = pcall(function() rx:readStream(s) end)
    T.ok("P1 [reached] the event read ran", ok, tostring(err))
    T.eq("P1 the stream drains exactly", tostring(s.r - 1 == #s.q) .. ":" .. s.typeErrors .. ":" .. s.underflows, "true:0:0")
    T.near("P2 NAMED: the client takes the host's heat (event)", heat(client, 1) or -1, 0.3, 1e-12)
    T.near("P2 the client takes the host's frost (event)", frost(client, 1) or -1, 0.6, 1e-12)
    T.near("P3 a host 0 clears a stale client value (event)", heat(client, 2) or -1, 0, 1e-12)
    T.near("P4 the client's keep factor matches the host's", client:getYieldKeepFactor(1), host:getYieldKeepFactor(1), 1e-12)

    -- The NetworkSync payload.
    local B = CropStressNetworkSyncBridge
    local arr = B.serializeFields(fieldData, host.fieldStress, host.heatStress, host.frostStress)
    local _fd, _fs, _irr, _w, temp = B.deserializeFields(arr)
    T.ok("P5 the payload carries a heat and frost block", type(temp) == "table" and temp[1] ~= nil)
    client = newModifier()
    client.heatStress[2] = 0.9
    g_cropStressManager = { soilSystem = { fieldData = {} }, stressModifier = client }
    B._onReadState(arr)
    T.near("P6 NAMED: the client takes the host's heat (NetworkSync)", heat(client, 1) or -1, 0.3, 1e-12)
    T.near("P6 the client takes the host's frost (NetworkSync)", frost(client, 1) or -1, 0.6, 1e-12)
    T.near("P7 a host 0 clears a stale client value (NetworkSync)", heat(client, 2) or -1, 0, 1e-12)

    -- An older payload without the block changes no client heat or frost.
    client = newModifier()
    client.heatStress[1] = 0.4
    g_cropStressManager = { soilSystem = { fieldData = {} }, stressModifier = client }
    B._onReadState(B.serializeFields(fieldData, host.fieldStress))
    T.near("P8 a payload without the block keeps the client value", heat(client, 1) or -1, 0.4, 1e-12)
    T.near("P8 and still applies drought stress", client:getStress(1), 0.2, 1e-12)

    -- The irrigation block still parses after the heat and frost block.
    local withIrr = B.serializeFields(fieldData, host.fieldStress, host.heatStress, host.frostStress)
    withIrr[#withIrr + 1] = B.IRR_MARKER
    withIrr[#withIrr + 1] = 0
    local _a, _b, irr = B.deserializeFields(withIrr)
    T.ok("P9 the irrigation block after it still parses", type(irr) == "table")

    -- The three server send sites pass the host's heat and frost.
    local soil = { fieldData = fieldData, refreshForPublication = function() end }
    g_cropStressManager = { soilSystem = soil, stressModifier = host }
    local _d, _s, _i, _w2, sent = B.deserializeFields(B._onWriteState())
    T.near("P10 the NetworkSync write sends the host's heat", sent and sent[1] and sent[1].heat or -1, 0.3, 1e-12)

    local m = setmetatable({ isInitialized = true, soilSystem = soil, stressModifier = host }, CropStressManager)
    local captured = nil
    g_server = { broadcastEvent = function(_self, e) captured = e end }
    local savedActive = B.active
    B.active = false
    m:pushMoistureToClients()
    B.active = savedActive
    T.near("P11 the hourly push event carries the host's heat",
        captured and captured.heatStress and captured.heatStress[1] or -1, 0.3, 1e-12)
    T.near("P11 and the host's frost",
        captured and captured.frostStress and captured.frostStress[1] or -1, 0.6, 1e-12)

    CropStressSettingsSyncEvent = CropStressSettingsSyncEvent or { sendAllToConnection = function() end }
    captured = nil
    m:sendInitialClientState({ sendEvent = function(_self, e)
        if getmetatable(e) == getmetatable(CropStressMoistureInitEvent.emptyNew()) then captured = e end
    end })
    T.near("P12 the join event carries the host's heat",
        captured and captured.heatStress and captured.heatStress[1] or -1, 0.3, 1e-12)
    T.near("P12 and the host's frost",
        captured and captured.frostStress and captured.frostStress[1] or -1, 0.6, 1e-12)

    g_server, g_cropStressManager = savedServer, savedMgr
end)

-- =========================================================
-- L. Heat and frost read the crop on the ground now (#256)
-- =========================================================
-- In game the engine does not refresh field.fieldState on a player's own field: it
-- keeps the crop and the stage of the load (#256). Heat and frost must take the same
-- live read as drought (CropStressModifier.readFieldCrop), never the held state.
-- The fake FieldState reads a ground table at the point it gets; the held
-- field.fieldState says something else.
group("L live crop read", function()
    local savedFS = FieldState
    local GROUND = {}
    local heldCalls = 0
    FieldState = {}
    FieldState.__index = FieldState
    function FieldState.new() return setmetatable({ isValid = false, fruitTypeIndex = 0, growthState = 0 }, FieldState) end
    function FieldState:update(x, z)
        local g = GROUND[x .. "," .. z]
        self.isValid = g ~= nil
        self.fruitTypeIndex = g and g.fti or 0
        self.growthState = g and g.stage or 0
    end
    local function liveField(x, heldFti, heldStage)
        local held = setmetatable({}, { __index = function(_, k)
            heldCalls = heldCalls + 1
            if k == "fruitTypeIndex" then return heldFti end
            if k == "growthState" then return heldStage end
        end })
        return { posX = x, posZ = 0, fieldState = held }
    end
    useFruit(1, fruitDesc("WHEAT"))
    useFruit(2, fruitDesc("MAIZE"))

    -- Held: wheat greenBig (6, outside the heat span). Ground: wheat flowering (7).
    GROUND["10,0"] = { fti = 1, stage = 7 }
    local mod = newModifier()
    local f = liveField(10, 1, 6)
    tempHour(mod, f, 1, DRY, 36)
    T.near("L1 heat follows the ground (wheat flowering), not the held boot stage",
        heat(mod, 1) or -1, CropStressModifier.HEAT_STRESS_RATE or 0, 1e-12)

    -- Held: wheat flowering (7). Ground: no crop. No heat.
    GROUND["20,0"] = { fti = 0, stage = 0 }
    mod = newModifier()
    tempHour(mod, liveField(20, 1, 7), 2, DRY, 40)
    T.near("L2 no crop on the ground: no heat, even with a held flowering crop", heat(mod, 2) or -1, 0, 1e-12)

    -- Frost: held maize harvestReady3 (7, no frost span), ground maize greenBig (4,
    -- -2 C, severe). Two cold hours in a row: frost builds from the ground stage.
    GROUND["30,0"] = { fti = 2, stage = 4 }
    mod = newModifier()
    local mf = liveField(30, 2, 7)
    tempHour(mod, mf, 3, WET, -5); tempHour(mod, mf, 3, WET, -5)
    T.ok("L3 frost follows the ground (maize greenBig), not the held ripe stage", (frost(mod, 3) or 0) > 0,
        "frost " .. tostring(frost(mod, 3)))

    -- An unreadable point (isValid false) changes nothing: no heat, no reset.
    mod = newModifier()
    local fu = liveField(10, 1, 7)
    tempHour(mod, fu, 4, DRY, 36)
    local before = heat(mod, 4) or -1
    fu.posX = 99   -- no ground at x = 99
    tempHour(mod, fu, 4, DRY, 36)
    T.near("L4 an unreadable point keeps the heat as it was", heat(mod, 4) or -1, before, 1e-12)

    T.ok("L5 heat and frost never read the held field.fieldState", heldCalls == 0, heldCalls .. " reads of the held state")
    FieldState = savedFS
end)

-- =========================================================
-- O. Restart and ownership (the review of 2026-12-10)
--   O1-O2  a field that leaves a cut state for a lower state clears heat and frost with
--          drought (#264), also for the same fruit sown on the stubble
--   O3-O8  mission and NPC land (R-87, R-99): heat and frost accrue, reset and are taken
--          there, drought is not; the screens and the harvest read one keep factor
-- =========================================================
group("O restart and ownership", function()
    local wheat = fruitDesc("WHEAT")
    wheat.getIsCut = function(_, s) return s == 10 end   -- the cut state of a harvested field
    useFruit(1, wheat)
    local savedFM, savedCSM = g_farmlandManager, g_cropStressManager
    local owner = {}                                     -- farmland id -> owned
    local function ownedMod()
        local mod = newModifier()
        mod.manager.isFarmlandPlayerOwned = function(id) return owner[id] == true end
        g_farmlandManager = { farmlandMapping = {}, getFarmlandAtWorldPosition = function() return { id = 1 } end }
        return mod
    end

    -- O1: harvested (cut state 10), then the same fruit sown again (state 1), on owned land
    owner[1] = true
    local mod = ownedMod()
    mod:processFieldStress(field(1, 10), 1, WET, 1)
    mod.fieldStress[1], mod.heatStress[1], mod.frostStress[1], mod.frostHours[1] = 0.5, 0.01, 0.2, 3
    mod:processFieldStress(field(1, 1), 1, WET, 1)
    T.near("O1 NAMED: same fruit sown on the stubble: drought is cleared", mod:getStress(1), 0, 1e-12)
    T.near("O1 and heat is cleared", heat(mod, 1) or -1, 0, 1e-12)
    T.near("O1 and frost is cleared", frost(mod, 1) or -1, 0, 1e-12)
    T.eq("O1 and the cold-hour run", mod.frostHours[1], nil)

    -- O2: a drop that is not from a cut state keeps heat and frost (uncut ripe wheat knocked back)
    mod = ownedMod()
    mod:processFieldStress(field(1, 7), 1, WET, 1)
    mod.heatStress[1], mod.frostStress[1] = 0.1, 0.2
    mod:processFieldStress(field(1, 6), 1, WET, 1)
    T.near("O2 a drop from an uncut stage keeps heat", heat(mod, 1) or -1, 0.1, 1e-12)
    T.near("O2 and frost", frost(mod, 1) or -1, 0.2, 1e-12)

    -- O3: mission or NPC land: heat accrues, drought does not (R-99, R-87)
    owner[1] = false
    mod = ownedMod()
    tempHour(mod, field(1, 7), 1, DRY, 36)
    T.near("O3 NAMED: NPC land at wheat flowering in 36 C takes heat", heat(mod, 1) or -1, CropStressModifier.HEAT_STRESS_RATE or 0, 1e-12)
    -- Part D: the drought sums run on every field with a crop, and the published stress is
    -- zero on land that is not owned (showsLoss). Sums of a dry window, set directly:
    mod = ownedMod()
    mod.sumTp[1], mod.sumD[1] = 100, 50
    mod:refreshStress(1)
    T.near("O3 and takes no published drought stress from the sums on land that is not owned", mod:getStress(1), 0, 1e-12)
    T.near("O3 and the harvest reads no drought either", mod:getTakenDroughtStress(1), 0, 1e-12)
    owner[1] = true
    mod = ownedMod()
    mod.sumTp[1], mod.sumD[1] = 100, 50
    mod:refreshStress(1)
    T.ok("O3 control: the same sums on owned land take drought", mod:getStress(1) > 0, "drought " .. tostring(mod:getStress(1)))

    -- O4: land that is not owned publishes no drought value but keeps heat and frost
    owner[1] = false
    mod = ownedMod()
    mod.fieldStress[1], mod.heatStress[1], mod.frostStress[1] = 0.4, 0.2, 0.3
    mod:refreshStress(1)
    mod:processFieldStress(field(1, 7), 1, WET, 1)
    T.near("O4 a held drought value on land that is not owned is cleared", mod:getStress(1), 0, 1e-12)
    T.near("O4 heat is kept", heat(mod, 1) or -1, 0.2, 1e-12)
    T.near("O4 frost is kept", frost(mod, 1) or -1, 0.3, 1e-12)

    -- O5: on land that is not owned the resets still run: no crop, and a restart
    mod = ownedMod()
    mod.heatStress[1], mod.frostStress[1] = 0.2, 0.3
    mod:processFieldStress(field(0, 0), 1, WET, 1)
    T.near("O5 NAMED: no crop on NPC land clears heat", heat(mod, 1) or -1, 0, 1e-12)
    T.near("O5 and frost", frost(mod, 1) or -1, 0, 1e-12)
    mod = ownedMod()
    mod:processFieldStress(field(1, 10), 1, WET, 1)
    mod.heatStress[1], mod.frostStress[1] = 0.2, 0.3
    mod:processFieldStress(field(1, 1), 1, WET, 1)
    T.near("O5 a restart on NPC land clears heat", heat(mod, 1) or -1, 0, 1e-12)
    T.near("O5 and frost", frost(mod, 1) or -1, 0, 1e-12)

    -- O6: one keep factor on every kind of land: drought counts only on owned land
    mod = ownedMod()
    mod.fieldStress[1], mod.heatStress[1] = 0.5, 0.5
    owner[1] = true
    local keepOwned = mod:getYieldKeepFactor(1)
    owner[1] = false
    local keepNpc = mod:getYieldKeepFactor(1)
    T.near("O6 owned: drought 0.5 and heat 0.5 multiply (0.85 x 0.85)", keepOwned, 0.85 * 0.85, 1e-12)
    T.near("O6 NAMED: NPC land: heat alone, 0.85", keepNpc, 0.85, 1e-12)
    T.eq("O6 the impact string says the same", mod:getYieldImpactString(1), "-15%")

    -- O7: the harvest on NPC land takes what the screen shows (heat, no drought)
    Utils = Utils or {}
    Utils.overwrittenFunction = Utils.overwrittenFunction or function(oldFunc, newFunc)
        return function(self, ...) return newFunc(self, oldFunc, ...) end
    end
    Cutter = { processCutterArea = function(self, _wa, _dt)
        self.spec_cutter.workAreaParameters.lastMultiplierArea = self.spec_cutter.workAreaParameters.lastMultiplierArea + 100
        return 100, 100
    end }
    g_vehicleTypeManager = { types = {} }
    getWorldTranslation = function() return 0, 0, 0 end
    g_cropStressManager = { isInitialized = true, stressModifier = mod, isSwitchedOff = function() return false end,
                            isFarmlandPlayerOwned = mod.manager.isFarmlandPlayerOwned }
    local savedMission = g_currentMission
    g_currentMission = { time = 0 }
    CropStressModifier.harvestHookInstalled = false
    CropStressModifier.installHarvestHook()
    local cutter = { spec_cutter = { workAreaParameters = { lastMultiplierArea = 0 } } }
    Cutter.processCutterArea(cutter, { start = 1 }, 16)
    T.near("O7 NAMED: the harvest on NPC land keeps 85 of 100 (heat), the same as the screen", cutter.spec_cutter.workAreaParameters.lastMultiplierArea, 85, 1e-9)
    owner[1] = true
    cutter = { spec_cutter = { workAreaParameters = { lastMultiplierArea = 0 } } }
    Cutter.processCutterArea(cutter, { start = 1 }, 16)
    T.near("O7 the harvest on owned land keeps 72.25 of 100 (drought and heat)", cutter.spec_cutter.workAreaParameters.lastMultiplierArea, 100 * 0.85 * 0.85, 1e-9)

    -- O8: NPC land with no heat and no frost is not touched (drought alone is never taken there)
    owner[1] = false
    mod.fieldStress[1], mod.heatStress[1], mod.frostStress[1] = 0.9, nil, nil
    cutter = { spec_cutter = { workAreaParameters = { lastMultiplierArea = 0 } } }
    Cutter.processCutterArea(cutter, { start = 1 }, 16)
    T.near("O8 NPC land with drought only: the harvest is whole", cutter.spec_cutter.workAreaParameters.lastMultiplierArea, 100, 1e-9)

    g_currentMission = savedMission
    g_cropStressManager, g_farmlandManager = savedCSM, savedFM
end)
