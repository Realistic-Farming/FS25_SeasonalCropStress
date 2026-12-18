-- ============================================================
-- CropStressModifier.lua
-- Tracks accumulated yield stress per field and hooks into the
-- harvesting pipeline to reduce yield proportionally.
--
-- Stress accumulates each in-game hour when:
--   • The field has a crop in a "critical growth window" AND
--   • Soil moisture is below the crop's criticalMoisture threshold
--
-- At harvest, yield is reduced by: stress * MAX_YIELD_LOSS (factory 30%, settings clamp 30-75%)
--
-- HARVEST HOOK IMPLEMENTATION NOTES:
--   Wraps Cutter.processCutterArea with Utils.overwrittenFunction and scales
--   the grain each cut pass adds (lastMultiplierArea). See the HARVEST HOOK
--   INSTALLATION block for the four places the wrapper goes.
-- ============================================================

CropStressModifier = CropStressModifier or {}
CropStressModifier.__index = CropStressModifier

-- ============================================================
-- LOGGING HELPER
-- g_logManager may be nil during early load; fall back to print().
-- ============================================================
local function csLog(msg)
    if g_logManager ~= nil then
        g_logManager:devInfo("[CropStress]", msg)
    else
        print("[CropStress] " .. tostring(msg))
    end
end

-- Maximum yield reduction at stress = 1.0 (full stress).
--
-- 0.30 is the GENTLE END of the existing 0.30-0.75 settings clamp, ruled by Arissani
-- 2026-07-30 when the harvest hook was found never to have installed. Every balance
-- observation ever made about this mod was made with the penalty inert, so the old
-- 0.60 describes a system nobody has actually played. Shipping the repair at the
-- gentle end avoids a surprise tax on existing saves mid-season; the full value is
-- routed to the suite balance pass, where it rises with every other magnitude
-- considered together rather than alone. This is a DEFAULT, not new machinery.
CropStressModifier.MAX_YIELD_LOSS = 0.30

-- SCS-T2: drought stress per growth period, not per game hour. A crop's growth advances at
-- most once a period (daysPerPeriod days; a winter state can hold for several), so the
-- hours a crop spends in a stage grow with the month length: the same soil moisture on the
-- same stage gave 10 times more stress at 10 days per month than at 1.
-- Each hourly increment is now multiplied by DROUGHT_ANCHOR_DAYS / daysPerPeriod, so one
-- period at the same soil moisture gives the same stress at every month length: what the
-- per-hour numbers give at 15 days per month.
--
-- Why 15: FAO's yield response factor Ky (FAO Irrigation and Drainage Paper 33; the
-- seasonal values in FAO-56 Table 24) is the yield loss share per unit of water deficit.
-- At 15, a mild deficit through a crop's whole window, at the default 30% cap and normal
-- difficulty (the cap and the difficulty both scale it), loses per
-- unit of deficit ratio: wheat 0.97 (Ky 1.05 winter wheat), maize 1.30 (1.25), potato
-- 1.30 (1.1), soybean 1.30 (0.85), sunflower 0.65 (0.95), sorghum 0.43 (0.9). The spread
-- comes from the per-crop rates and window lengths; one factor cannot remove it. The
-- window lengths are those of the base-game growth tables with the stem-extension to
-- grain-fill windows proposed in #251; with another window table the numbers differ. At 10 the
-- wheat and maize slopes are about two thirds of Ky; at 30 about twice Ky.
--
-- Only stress is scaled. Drying and rain stay per hour: the weather runs per game day.
-- While growth is paused (GrowthMode.DISABLED) no crop leaves its state, so a scaled
-- accrual would reach the cap within days: drought stress then does not build (scale 0).
CropStressModifier.DROUGHT_ANCHOR_DAYS = 15

-- Soil-moisture coupling (B3.5): the moisture-extreme bands and the waterlog
-- stress rate. Availability is reduced at these extremes (drought < 30%, waterlog
-- > 90%); the magnitudes are balance-pass numbers.
CropStressModifier.EXTREME_DROUGHT      = 0.30
CropStressModifier.EXTREME_WATERLOG     = 0.90
CropStressModifier.WATERLOG_STRESS_RATE = 0.001

-- Crop stress configuration (matches cropStressDefaults.xml)
-- key = lowercase FS25 fruit type name (g_fruitTypeManager:getFruitTypeByIndex(i).name,
-- e.g. "MAIZE" -> maize). Look windows up through CropStressModifier.getCropWindow,
-- never by indexing this table directly: it lowercases and resolves aliases.
-- SCS-T1: FS25 names these MAIZE / SOYBEAN / RICELONGGRAIN (MoreRealistic_FS25 and
-- FS25_CombineXP data/fruitTypes.xml). The old corn / soybeans keys never matched.
--
-- #251: a window with a `span` runs from the stage just before flowering (stem
-- extension, bud, tuber initiation) to the last green state before ripe: the stages
-- where a water deficit costs the most yield (FAO-33). The span is written as foliage
-- state NAMES and resolved to the state numbers of the loaded fruit type
-- (isInCriticalWindow), so a map that renumbers or skips states still meets it.
-- `stages` is then only the fallback for a fruit type that does not define the names;
-- for a crop with a span it holds the numbers the span gives on the base-game table
-- (data/foliage/<crop>/<crop>.xml, FS25 1.25.1.0). Base-game calendar of each span
-- (growth rules apply at the end of a period): wheat sown in early autumn is in it from
-- mid spring to early summer, maize sown in mid spring from mid to late summer.
-- Maize is the one exception to "last green state": its span ends at harvestReadyGreen
-- (silking and early grain fill) and leaves out harvestReadyGreen2 (late dent), where a
-- deficit costs little.
-- Crops without a span keep their numeric windows, unchanged.
local CEREAL_SPAN = { first = "greenMiddle2", last = "greenBig2" }
CropStressModifier.CROP_WINDOWS = {
    -- Base game crops
    wheat        = { stages = {5,6,7},   span = CEREAL_SPAN, criticalMoisture = 0.35, stressRatePerHour = 0.003 },
    barley       = { stages = {5,6,7},   span = CEREAL_SPAN, criticalMoisture = 0.30, stressRatePerHour = 0.003 },
    maize        = { stages = {4,5},     span = { first = "greenBig", last = "harvestReadyGreen" }, criticalMoisture = 0.40, stressRatePerHour = 0.006 },
    canola       = { stages = {6,7,8},   span = CEREAL_SPAN, criticalMoisture = 0.45, stressRatePerHour = 0.005 },
    sunflower    = { stages = {5,6,7},   span = CEREAL_SPAN, criticalMoisture = 0.30, stressRatePerHour = 0.002 },
    soybean      = { stages = {4,5,6},   span = CEREAL_SPAN, criticalMoisture = 0.40, stressRatePerHour = 0.004 },
    sugarbeet    = { stages = {2,3,4},   criticalMoisture = 0.50, stressRatePerHour = 0.005 },
    potato       = { stages = {4,5},     span = { first = "greenMiddle", last = "greenBig" }, criticalMoisture = 0.55, stressRatePerHour = 0.006 },
    -- Small grains (rye, spelt and triticale are not base-game crops: the wheat span)
    oat          = { stages = {3,4},     span = { first = "greenMiddle", last = "greenBig" }, criticalMoisture = 0.30, stressRatePerHour = 0.003 },
    rye          = { stages = {5,6,7},   span = CEREAL_SPAN, criticalMoisture = 0.25, stressRatePerHour = 0.002 },
    spelt        = { stages = {5,6,7},   span = CEREAL_SPAN, criticalMoisture = 0.35, stressRatePerHour = 0.003 },
    triticale    = { stages = {5,6,7},   span = CEREAL_SPAN, criticalMoisture = 0.30, stressRatePerHour = 0.003 },
    -- Drought-tolerant row crops
    sorghum      = { stages = {3,4},     span = { first = "greenMiddle", last = "greenBig" }, criticalMoisture = 0.25, stressRatePerHour = 0.002 },
    millet       = { stages = {3,4,5},   criticalMoisture = 0.25, stressRatePerHour = 0.002 },
    -- High-water row crops. Rice is not changed by #251: base-game rice grows in flooded
    -- paddies with the engine's own water rules (rice.xml min/maxWaterLitersPerSqm), which
    -- this mod's soil moisture does not model. Its window needs its own review (its
    -- state 5 is harvestReady, so {3,4,5} still holds the ripe state).
    rice         = { stages = {3,4,5},   criticalMoisture = 0.70, stressRatePerHour = 0.008 },
    ricelonggrain = { stages = {3,4,5},  criticalMoisture = 0.70, stressRatePerHour = 0.008 },
    sugarcane    = { stages = {3,4,5},   criticalMoisture = 0.55, stressRatePerHour = 0.006 },
    cotton       = { stages = {3,4,5},   criticalMoisture = 0.45, stressRatePerHour = 0.005 },
    -- Legumes
    pintobean    = { stages = {3,4},     criticalMoisture = 0.40, stressRatePerHour = 0.004 },
    pea          = { stages = {2,3},     criticalMoisture = 0.40, stressRatePerHour = 0.004 },
    lentil       = { stages = {2,3},     criticalMoisture = 0.35, stressRatePerHour = 0.003 },
    -- Forage & cover crops
    alfalfa      = { stages = {2,3,4},   criticalMoisture = 0.45, stressRatePerHour = 0.004 },
    clover       = { stages = {2,3},     criticalMoisture = 0.45, stressRatePerHour = 0.003 },
    grass        = { stages = {1,2,3},   criticalMoisture = 0.35, stressRatePerHour = 0.002 },
    buckwheat    = { stages = {2,3,4},   criticalMoisture = 0.40, stressRatePerHour = 0.004 },
    -- Industrial / specialty
    hemp         = { stages = {2,3,4},   criticalMoisture = 0.45, stressRatePerHour = 0.004 },
    miscanthus   = { stages = {2,3,4},   criticalMoisture = 0.30, stressRatePerHour = 0.002 },
    poplar       = { stages = {2,3},     criticalMoisture = 0.40, stressRatePerHour = 0.003 },
    mint         = { stages = {2,3,4},   criticalMoisture = 0.55, stressRatePerHour = 0.005 },
    -- Root vegetables
    onion        = { stages = {2,3,4},   criticalMoisture = 0.50, stressRatePerHour = 0.005 },
    carrot       = { stages = {2,3,4},   criticalMoisture = 0.45, stressRatePerHour = 0.004 },
    beetroot     = { stages = {2,3,4},   criticalMoisture = 0.50, stressRatePerHour = 0.005 },
    parsnip      = { stages = {2,3,4},   criticalMoisture = 0.45, stressRatePerHour = 0.004 },
    -- Leafy / pod vegetables
    spinach      = { stages = {1,2,3},   criticalMoisture = 0.50, stressRatePerHour = 0.005 },
    greenbean    = { stages = {2,3,4},   criticalMoisture = 0.45, stressRatePerHour = 0.004 },
}

-- Other names a map or mod may use for a crop above -> its canonical key. An alias
-- must never also be a CROP_WINDOWS key, or it would shadow the canonical entry.
-- silagemaize / winterwheat / winterbarley are separate fruit types in some mods
-- (FS25_CombineXP data/fruitTypes.xml) for the same species as the base crop.
CropStressModifier.CROP_WINDOW_ALIASES = {
    corn         = "maize",
    soybeans     = "soybean",
    silagemaize  = "maize",
    winterwheat  = "wheat",
    winterbarley = "barley",
}

-- Fruit names already reported as having no window: name -> true. Module-level so a
-- savegame reload in the same session does not report them again.
CropStressModifier._unknownFruitLogged = CropStressModifier._unknownFruitLogged or {}

--- The stress window for a fruit name, or nil. Case-insensitive ("MAIZE", "Maize",
--- "maize") and alias-aware ("corn"). Every reader of CROP_WINDOWS goes through here.
---@param name string|nil
---@return table|nil
function CropStressModifier.getCropWindow(name)
    if type(name) ~= "string" then return nil end
    local key = name:lower()
    local windows = CropStressModifier.CROP_WINDOWS
    return windows[key] or windows[CropStressModifier.CROP_WINDOW_ALIASES[key] or ""]
end

-- #251: resolved spans per upper-case fruit name: { first = n, last = n }, or false
-- when the fruit type does not define a span name (then the numeric stages apply).
-- Keyed by the FRUIT name, not the window key: an alias crop (winterwheat) resolves on
-- its own fruit type. Cleared by resetWindowCache() (initialize: a new mission can have
-- other fruit types).
CropStressModifier._windowSpanCache = {}

function CropStressModifier.resetWindowCache()
    CropStressModifier._windowSpanCache = {}
end

--- The resolved span of a fruit's window, or nil when the numeric stages apply.
local function resolvedSpan(name, window)
    if window.span == nil or GrowthStageSpans == nil then return nil end
    local key = name:upper()
    local cache = CropStressModifier._windowSpanCache
    local hit = cache[key]
    if hit ~= nil then return hit or nil end
    local ftm = g_fruitTypeManager
    if ftm == nil or type(ftm.getFruitTypeByName) ~= "function" then return nil end
    local ok, desc = pcall(ftm.getFruitTypeByName, ftm, key)
    -- No fruit type of that name (yet): the numbers, and ask again next time.
    if not ok or type(desc) ~= "table" then return nil end
    local first, last = GrowthStageSpans.resolve(desc, window.span)
    if first == nil then
        cache[key] = false
        csLog(string.format(
            "Fruit type %s does not define the growth states %s to %s in that order; its drought window uses the state numbers {%s}",
            key, tostring(window.span.first), tostring(window.span.last), table.concat(window.stages, ",")))
        return nil
    end
    local span = { first = first, last = last }
    cache[key] = span
    return span
end

--- Whether growthState is one of the crop's critical stages.
---@return boolean inWindow, table|nil window
function CropStressModifier.isInCriticalWindow(name, growthState)
    local window = CropStressModifier.getCropWindow(name)
    if window == nil or type(growthState) ~= "number" then return false, window end
    local span = resolvedSpan(name, window)
    if span ~= nil then
        return growthState >= span.first and growthState <= span.last, window
    end
    for _, s in ipairs(window.stages) do
        if growthState == s then return true, window end
    end
    return false, window
end

-- Whether the harvest hook has been installed (static flag, module-level)
CropStressModifier.harvestHookInstalled = false

-- ============================================================
-- THE CROP ON A FIELD NOW (#256)
-- ============================================================
-- field.fieldState is the engine's own copy. The engine refreshes it in each growth
-- period for fields that no player owns, but not for the player's own fields: in game
-- it kept the crop and the stage of its last refresh (the load, or a field update task)
-- through sowing, growth periods, a harvest, a save and a reload. So the mod keeps its
-- own FieldState for each field and updates it at
-- field.posX/posZ (the point the engine itself uses) before each read. It never
-- writes or updates the shared field.fieldState. FieldState.new():update(x, z) is the
-- read that Soil Fertilizer and Farm Tablet use.
-- One sample point: a field with two crops reads the crop at posX/posZ only.
CropStressModifier._liveFieldStates = setmetatable({}, { __mode = "k" })

--- The crop name a screen shows when the point cannot be read. It is not "no crop".
CropStressModifier.UNREAD_CROP = "?"

--- True when growthState is a state the crop leaves only by being sown again or by
--- regrowing: a cut state, the rolled-cut state or the withered state. A prepared
--- root crop (sugar beet, potato) and the late-autumn grass knockback are not.
--- FruitTypeDesc fields: getIsCut (cutStates), rolledCutState (0 when the fruit
--- has none), witheredState (nil when the fruit has none).
---@return boolean
function CropStressModifier.isTerminalState(fruitType, growthState)
    if type(fruitType) ~= "table" or type(growthState) ~= "number" then return false end
    if type(fruitType.getIsCut) == "function" and fruitType:getIsCut(growthState) then
        return true
    end
    local rolled = fruitType.rolledCutState
    if type(rolled) == "number" and rolled > 0 and growthState == rolled then return true end
    local withered = fruitType.witheredState
    if type(withered) == "number" and growthState == withered then return true end
    return false
end

--- One crop read per field per hourly tick. The soil moisture hour (CropCoefficient.forField)
--- and the stress hour (drought and temperature) all read each field's crop from the ground in
--- the same frame; the ground cannot change between them. CropStressManager:onHourlyTick opens
--- a scope around that work and closes it, and a read inside it is kept per field. Outside a
--- scope every read goes to the ground as before. A scope left open (an error between begin
--- and end) ends by itself: it only counts for the engine frame that opened it.
CropStressModifier._cropReadScope = nil

local function currentFrameTime()
    local mission = g_currentMission
    return mission ~= nil and mission.time or nil
end

function CropStressModifier.beginCropReadScope()
    CropStressModifier._cropReadScope = { time = currentFrameTime(), reads = {} }
end

function CropStressModifier.endCropReadScope()
    CropStressModifier._cropReadScope = nil
end

--- The crop and the growth stage on the field now.
--- Returns fruitTypeIndex (0 = no crop), growthState; or nil when the point cannot be
--- read this time (the caller then changes nothing).
---@return number|nil, number|nil
function CropStressModifier.readFieldCrop(field)
    local scope = CropStressModifier._cropReadScope
    if scope == nil or type(field) ~= "table" then return CropStressModifier._readFieldCropNow(field) end
    if scope.time ~= currentFrameTime() then
        CropStressModifier._cropReadScope = nil     -- a scope from an earlier frame: not valid
        return CropStressModifier._readFieldCropNow(field)
    end
    local held = scope.reads[field]
    if held ~= nil then return held[1], held[2] end
    local fti, growthState = CropStressModifier._readFieldCropNow(field)
    -- An unread point (nil) is kept too: on a field the engine does not read, every caller of
    -- the tick would otherwise read it again (36 of 91 fields on the base map).
    scope.reads[field] = { fti, growthState }
    return fti, growthState
end

function CropStressModifier._readFieldCropNow(field)
    if type(field) ~= "table" then return nil end
    if FieldState == nil or type(FieldState.new) ~= "function"
        or type(field.posX) ~= "number" or type(field.posZ) ~= "number" then
        -- No engine class (the offline test bench) or no read point (not seen in game):
        -- the held state, as before #256.
        local held = field.fieldState
        if type(held) ~= "table" then return nil end
        return held.fruitTypeIndex, held.growthState
    end
    local states = CropStressModifier._liveFieldStates
    local state = states[field]
    if state == nil then
        local ok, made = pcall(FieldState.new)
        if not ok or type(made) ~= "table" then return nil end
        state = made
        states[field] = state
    end
    local ok = pcall(state.update, state, field.posX, field.posZ)
    if not ok then
        states[field] = nil     -- the next read starts from a new object
        return nil
    end
    if state.isValid == false then return nil end
    return state.fruitTypeIndex, state.growthState
end

-- ============================================================
-- #248 HEAT AND FROST STRESS
-- Two more stresses next to drought. Each builds up hourly inside its own
-- growth-stage spans and is applied at harvest. getStress stays moisture-only.
-- The harvest keeps yield x (1 - drought loss) x (1 - heat loss) x (1 - frost
-- loss), never below 1 - Max Yield Loss, so the combined loss stays within that
-- setting.
--
-- The spans are NOT CROP_WINDOWS. A drought window can miss the heat window (wheat
-- drought {3,4,5} is tillering to jointing; wheat heat is greenBig2, state 7), and the
-- frost threshold changes at each stage. Spans are state-name ranges, resolved per fruit type
-- through GrowthStageSpans; a name the fruit type does not define gives that
-- crop no heat or frost stress.
--
-- Stage names: the mapping posted in the #248 thread (a map's foliage XMLs),
-- checked against the state names, their order and the growth tables in the
-- base-game foliage (data/foliage/<crop>/<crop>.xml) and in one map
-- (FS25_SalemSD_Beta3). The maintainers have not confirmed the mapping yet.
--   wheat (base and Salem): greenSmall2/greenMiddle = tillering, greenMiddle2
--           = jointing, greenBig = boot, greenBig2 = heading, flowering and
--           early grain fill.
--   barley: base game greenBig = early spring (jointing, boot), greenBig2 =
--           mid spring (flowering, grain fill). Salem barley skips greenBig2:
--           its greenBig runs from jointing to grain fill.
--   maize:  greenSmall and greenMiddle = young plant (growing point near or
--           below ground), greenBig onward = above ground, harvestReadyGreen =
--           silking and pollination, harvestReady3 = ripe.
-- Thresholds: heat, U of Minnesota Extension (small grains 30 C onset, 34 C
-- severe) and Nebraska CropWatch (corn 35 C). Frost, K-State C646 Table 1
-- (wheat by stage) and Purdue (corn -2 C, young corn recovers).
--
-- COARSE STATES. One FS25 state can cover several real stages. Such a state
-- takes the MOST TOLERANT threshold, and that stage's severity, of all the
-- stages it can cover on a known growth table. No data means no stress: a
-- state is charged only for the damage every stage inside it would take.
-- The same rule decides heat: a state gets flowering heat only when every
-- stage it covers is heat-sensitive (flowering or grain fill).
-- Crops not listed get no heat or frost stress.
-- ============================================================

-- Maximum yield loss at heatStress = 1.0 and at frostStress = 1.0. Gentle
-- defaults, the same as the MAX_YIELD_LOSS default (0.30).
CropStressModifier.HEAT_MAX_YIELD_LOSS  = 0.30
CropStressModifier.FROST_MAX_YIELD_LOSS = 0.30
-- Heat stress per hour at or above the severe temperature, on dry ground.
-- 6 such hours in a day give 0.06 stress, 1.8% yield at the 0.30 cap.
CropStressModifier.HEAT_STRESS_RATE = 0.01
-- Heat rate when soil moisture is above the crop's criticalMoisture. A crop
-- with enough water stays cooler, and pollination heat damage occurs mostly
-- with drought (Purdue, Nebraska).
CropStressModifier.HEAT_WET_FACTOR = 0.5
-- Frost injures after this many hours in a row at or below the stage's
-- threshold (K-State C646: 2 hours). The first cold hour costs nothing.
CropStressModifier.FROST_MIN_HOURS = 2

-- Heat groups. A ramp from onset (0) to severe (full rate). onset == severe is
-- a step: full rate at or above onset.
CropStressModifier.HEAT_GROUPS = {
    smallGrain = { onset = 30, severe = 34 },
    maize      = { onset = 35, severe = 35 },
}

-- Frost severity per hour once FROST_MIN_HOURS is reached, by the yield
-- effect K-State C646 gives for the stage.
local FROST_SLIGHT   = 0.05   -- "slight to moderate"
local FROST_MODERATE = 0.10   -- "moderate to severe"
local FROST_SEVERE   = 0.20   -- "severe"

-- key = lowercase fruit type name. Read through getTemperatureStages, which
-- also resolves CROP_WINDOW_ALIASES (corn, silagemaize, winterwheat, ...).
CropStressModifier.TEMPERATURE_STAGES = {
    wheat = {
        heat = { first = "greenBig2", last = "greenBig2", group = "smallGrain" },
        frost = {
            { first = "greenSmall2",  last = "greenMiddle",  threshold = -11, ratePerHour = FROST_SLIGHT },
            { first = "greenMiddle2", last = "greenMiddle2", threshold = -4,  ratePerHour = FROST_MODERATE },
            { first = "greenBig",     last = "greenBig",     threshold = -2,  ratePerHour = FROST_MODERATE },
            -- Heading and flowering (-1 C, severe) and early grain fill, milk
            -- (-2 C, moderate to severe): the most tolerant is milk.
            { first = "greenBig2",    last = "greenBig2",    threshold = -2,  ratePerHour = FROST_MODERATE },
        },
    },
    -- Barley follows the wheat stages.
    barley = {
        -- Base game: greenBig2 is flowering and grain fill. Salem's greenBig also
        -- covers jointing and boot, so it gets no flowering heat.
        heat = { first = "greenBig2", last = "greenBig2", group = "smallGrain" },
        frost = {
            { first = "greenSmall2",  last = "greenMiddle",  threshold = -11, ratePerHour = FROST_SLIGHT },
            { first = "greenMiddle2", last = "greenMiddle2", threshold = -4,  ratePerHour = FROST_MODERATE },
            -- Base game: jointing and boot. Salem: jointing to grain fill.
            -- The most tolerant is jointing.
            { first = "greenBig",     last = "greenBig",     threshold = -4,  ratePerHour = FROST_MODERATE },
            -- Flowering (-1 C) and grain fill, milk (-2 C): the most tolerant is milk.
            { first = "greenBig2",    last = "greenBig2",    threshold = -2,  ratePerHour = FROST_MODERATE },
        },
    },
    maize = {
        heat = { first = "harvestReadyGreen", last = "harvestReadyGreen", group = "maize" },
        frost = {
            -- greenMiddle can still hold a plant with its growing point below
            -- ground (the most tolerant case): frost scorches leaves, it recovers.
            { first = "greenSmall",  last = "greenMiddle",        threshold = -2, ratePerHour = 0.02 },
            { first = "greenBig",    last = "harvestReadyGreen2", threshold = -2, ratePerHour = FROST_SEVERE },
        },
    },
}

--- The heat and frost stage table for a fruit name, or nil.
---@return table|nil
function CropStressModifier.getTemperatureStages(name)
    if type(name) ~= "string" then return nil end
    local key = name:lower()
    local stages = CropStressModifier.TEMPERATURE_STAGES
    return stages[key] or stages[CropStressModifier.CROP_WINDOW_ALIASES[key] or ""]
end

-- Resolved spans per fruitTypeIndex: { heat = {..}|false, frost = {..}|false }.
-- Cleared by initialize(), so a new mission resolves against its own map.
CropStressModifier._tempSpanCache = {}

--- Resolve a fruit type's heat and frost spans. Each part is a resolved list, or
--- false when the crop has no entry or a name does not resolve.
---@return table
function CropStressModifier.resolveTemperatureSpans(fruitTypeIndex, fruitType)
    local cache = CropStressModifier._tempSpanCache
    local hit = cache[fruitTypeIndex]
    if hit ~= nil then return hit end
    -- No fruit type (no manager yet): answer without caching, so a later call
    -- with a real fruit type resolves.
    if type(fruitType) ~= "table" then return { heat = false, frost = false } end
    local entry = { heat = false, frost = false }
    local stages = CropStressModifier.getTemperatureStages(fruitType.name)
    if stages ~= nil and GrowthStageSpans ~= nil then
        if stages.heat ~= nil then
            entry.heat = GrowthStageSpans.resolveAll(fruitType, { stages.heat }) or false
        end
        if stages.frost ~= nil then
            entry.frost = GrowthStageSpans.resolveAll(fruitType, stages.frost) or false
        end
        if (stages.heat ~= nil and entry.heat == false) or (stages.frost ~= nil and entry.frost == false) then
            csLog(string.format(
                "Fruit type %s: a heat or frost stage name is not defined on this map; it takes no %s stress",
                tostring(fruitType.name),
                (entry.heat == false and entry.frost == false) and "heat or frost"
                    or (entry.heat == false and "heat" or "frost")))
        end
    end
    cache[fruitTypeIndex] = entry
    return entry
end

--- Heat intensity 0..1 for a temperature and a heat group.
---@return number
function CropStressModifier.heatIntensity(tempC, group)
    if type(group) ~= "table" or type(tempC) ~= "number" then return 0 end
    if tempC < group.onset then return 0 end
    if group.severe <= group.onset then return 1 end
    return math.min(1, (tempC - group.onset) / (group.severe - group.onset))
end

function CropStressModifier.new(manager)
    local self = setmetatable({}, CropStressModifier)
    self.manager = manager

    -- Per-field accumulated stress: fieldId → float (0.0–1.0)
    self.fieldStress = {}

    -- #248: per-field heat and frost stress (0.0-1.0), and the run of cold
    -- hours in a row at or below the current frost threshold (not saved).
    self.heatStress = {}
    self.frostStress = {}
    self.frostHours = {}

    -- Per-field last seen fruitTypeIndex: fieldId → int
    -- Used to detect when a new crop is planted after harvest so that
    -- accumulated stress from the previous crop does not bleed into the new one.
    self.lastFruitTypeIndex = {}

    -- Per-field growth state seen at the last hourly read: fieldId -> int.
    -- Stress clears when the field leaves a cut, rolled-cut or withered state for a
    -- lower state (see processFieldStress). Not saved: after a load the first read
    -- sets it again.
    self.lastGrowthState = {}

    -- When FS25_RealisticWeather is present, its getHarvestScaleMultiplier hook
    -- handles the yield penalty. We skip our Cutter.processCutterArea reduction
    -- to avoid stacking. Stress still accumulates for HUD display.
    self.rwModeActive = false

    -- External multiplier applied on top of settings rateMultiplier.
    -- Set by CropStressManager when FS25_RandomWorldEvents is active.
    self.rweMultiplier = 1.0

    self.isInitialized = false
    return self
end

function CropStressModifier:initialize()
    self.isInitialized = true
    -- Re-arm the one-shot "first reduction" log per mission load. The hook itself is
    -- installed once per game process, so without this a second savegame loaded in the
    -- same session would never print its proof line.
    CropStressModifier._loggedFirstReduction = false
    -- #251: resolve the drought window spans against this mission's fruit types.
    CropStressModifier.resetWindowCache()
    -- #248: resolve heat and frost spans against this mission's fruit types.
    CropStressModifier._tempSpanCache = {}
    -- The mower's own proof line (#262), re-armed the same way.
    CropStressModifier._loggedFirstMowerReduction = false
    CropStressModifier._mowerReasonLogged = {}
end

-- ============================================================
-- HOURLY STRESS ACCUMULATION
-- Called by CropStressManager:onHourlyTick()
-- ============================================================
--- SCS-037: `elapsedHours` is how many in-game hours this tick stands for. Stress
--- is a PER-HOUR accrual, so a three-day skip must accrue three days of it rather
--- than one hour. Defaults to 1. SCS-T2: processFieldStress scales each hour by
--- getSeasonScale and charges at most one period of hours in one tick.
---@param elapsedHours number|nil
function CropStressModifier:hourlyUpdate(elapsedHours)
    if not self.isInitialized then return end
    -- #254: no g_currentMission.fieldManager check here. It is nil in FS25 (the field
    -- manager is g_fieldManager), and this hour reads only the manager's fieldById map.

    local hours = math.max(1, math.floor(tonumber(elapsedHours) or 1))

    local soilSystem = self.manager.soilSystem
    if soilSystem == nil then return end

    -- Use the manager's pre-built fieldId→field map (built in lateInitialize).
    -- Avoids rebuilding it every hour and eliminates the getFieldByIndex trap:
    -- getFieldByIndex(n) returns fields[n] (array index), NOT the field with fieldId==n.
    local fieldById = (self.manager ~= nil) and self.manager.fieldById or {}

    -- RSF-F245 item 6: refresh before reading the slots; a field with no current
    -- value is skipped this hour (no drought, waterlog or nutrient change).
    if type(soilSystem.refreshForPublication) == "function" then
        soilSystem:refreshForPublication()
    end
    -- #248: nil when no weather route gave a reading; then no heat or frost.
    local weather = self.manager.weatherIntegration
    local tempC = nil
    if weather ~= nil and type(weather.getMeasuredTemp) == "function" then
        tempC = weather:getMeasuredTemp()
    end
    for fieldId, data in pairs(soilSystem.fieldData) do
        local field = fieldById[fieldId]
        if field ~= nil and data.aggregateState ~= "UNAVAILABLE" and type(data.moisture) == "number" then
            -- #262: a forage field mowed in parts runs one hour per part.
            local split = false
            -- Mission and NPC land takes no drought stress, so it keeps no parts either (R-87,
            -- #263 on the parts, decision 5 of #278): the field hour below clears its stress.
            if ForageLedger ~= nil and ForageLedger.get(self, fieldId) ~= nil and not self:isLandOwned(field, fieldId) then
                ForageLedger.clear(self, fieldId)
            end
            if ForageLedger ~= nil and ForageLedger.get(self, fieldId) ~= nil and ForageLedger.isLive() then
                local ok, handled = pcall(ForageLedger.processHour, self, field, fieldId, data.moisture, hours)
                if ok then
                    split = handled == true
                elseif not CropStressModifier._ledgerErrorLogged then
                    CropStressModifier._ledgerErrorLogged = true
                    csLog("Forage ledger hour failed (field " .. tostring(fieldId) .. "): " .. tostring(handled))
                end
            end
            if not split then
                self:processFieldStress(field, fieldId, data.moisture, hours)
            end
            self:processFieldTemperature(field, fieldId, data.moisture, tempC, hours)
        end
        -- If field not in map this tick, skip silently — map will be rebuilt on next lateInitialize
    end
end

--- Whether a farm owns the field's farmland (mission and NPC land has no owning farm).
--- True when the farmland map is not there yet, as in the gate of processFieldStress.
function CropStressModifier:isLandOwned(field, fieldId)
    if self.manager ~= nil and self.manager.isFarmlandPlayerOwned ~= nil
       and g_farmlandManager ~= nil and g_farmlandManager.farmlandMapping ~= nil then
        local farmlandId = (field.farmland and field.farmland.id) or fieldId
        return farmlandId ~= nil and self.manager.isFarmlandPlayerOwned(farmlandId) == true
    end
    return true
end

---@param elapsedHours number|nil  SCS-037: hours this accrual covers (default 1)
function CropStressModifier:processFieldStress(field, fieldId, moisture, elapsedHours)
    -- Mission and NPC land has no owning farm, so the player cannot irrigate it. It never
    -- accrues drought stress, and a drought value it was already holding (the land was
    -- sold, or a farm was deleted) is cleared, so the PDA, the yield getter and a later
    -- buy-back all agree. This gate sits on the drought term only (R-87, R-99): heat and
    -- frost still accrue there, so the crop tracking and its resets below run on all land.
    local owned = true
    if self.manager ~= nil and self.manager.isFarmlandPlayerOwned ~= nil
       and g_farmlandManager ~= nil and g_farmlandManager.farmlandMapping ~= nil then
        local farmlandId = (field.farmland and field.farmland.id) or fieldId
        if farmlandId == nil or not self.manager.isFarmlandPlayerOwned(farmlandId) then
            owned = false
            if (self.fieldStress[fieldId] or 0) ~= 0 then self.fieldStress[fieldId] = 0 end
        end
    end

    -- #256: the crop and the stage on the ground now, not the stale field.fieldState.
    -- An unreadable point changes nothing this hour (no reset, no stress).
    local fruitTypeIndex, liveGrowthState = CropStressModifier.readFieldCrop(field)
    if fruitTypeIndex == nil then return end

    if fruitTypeIndex == 0 then
        -- No crop on this field — reset any accumulated stress so next season starts clean
        if (self.fieldStress[fieldId] or 0) > 0 then
            self.fieldStress[fieldId] = 0
            if self.manager ~= nil and self.manager.debugMode then
                csLog(string.format("Field %d: no crop — stress reset to 0", fieldId))
            end
        end
        self:_resetTemperatureStress(fieldId)
        -- Clear the last-seen crop and growth state so the next planting is fresh
        self.lastFruitTypeIndex[fieldId] = nil
        self.lastGrowthState[fieldId] = nil
        return
    end

    -- Detect crop change: player planted a new crop after harvest.
    -- The old fruitTypeIndex → new fruitTypeIndex transition means any stress
    -- accumulated for the previous crop must not carry over to the new one.
    local lastIndex = self.lastFruitTypeIndex[fieldId]
    if lastIndex ~= nil and lastIndex ~= fruitTypeIndex then
        local prevStress = self.fieldStress[fieldId] or 0
        self.fieldStress[fieldId] = 0
        self:_resetTemperatureStress(fieldId)
        if self.manager ~= nil and self.manager.debugMode then
            csLog(string.format(
                "Field %d: crop changed (fti %d → %d) — stress reset from %.3f to 0",
                fieldId, lastIndex, fruitTypeIndex, prevStress
            ))
        end
        -- The remembered growth state belonged to the old crop.
        self.lastGrowthState[fieldId] = nil
    end
    self.lastFruitTypeIndex[fieldId] = fruitTypeIndex

    local fruitType = g_fruitTypeManager ~= nil and g_fruitTypeManager:getFruitTypeByIndex(fruitTypeIndex)
    if fruitType == nil then return end

    -- FS25 fruit names are uppercase ("WHEAT", "MAIZE"); getCropWindow lowercases.
    if type(fruitType.name) ~= "string" then return end
    local cropName = fruitType.name:lower()
    local window = CropStressModifier.getCropWindow(cropName)
    if window == nil then
        -- SCS-T1: a planted crop with no window takes no drought stress. Say so once
        -- per name, so the next naming mismatch shows up in log.txt instead of silently.
        if not CropStressModifier._unknownFruitLogged[cropName] then
            CropStressModifier._unknownFruitLogged[cropName] = true
            csLog(string.format("Fruit type %s has no stress window; it will not take drought stress", fruitType.name))
        end
        return
    end

    local growthState = liveGrowthState or 0
    if growthState == 0 then return end

    -- Stress stays while the cut crop stands and clears when the field leaves a
    -- cut, rolled-cut or withered state for a lower state: the next crop sown on
    -- the stubble, or the regrowth starting. Any other drop keeps it. Sugar beet and
    -- potato go down from their prepared state to their cut state during the
    -- harvest (sugar beet 11 to 10, potato 9 to 8), and the base game knocks uncut
    -- harvest-ready grass back from 4 to 3 in late autumn. The accrual reads one
    -- point of the field, so every pass of one harvest sees the same stress.
    local lastGrowth = self.lastGrowthState[fieldId]
    if lastGrowth ~= nil and growthState < lastGrowth
        and CropStressModifier.isTerminalState(fruitType, lastGrowth) then
        local prevStress = self.fieldStress[fieldId] or 0
        self.fieldStress[fieldId] = 0
        -- Heat and frost belong to the crop that was cut, like drought: the same reset.
        self:_resetTemperatureStress(fieldId)
        if self.manager ~= nil and self.manager.debugMode then
            csLog(string.format(
                "Field %d: growth restarted from stage %d to %d, stress reset from %.3f to 0",
                fieldId, lastGrowth, growthState, prevStress
            ))
        end
    end
    self.lastGrowthState[fieldId] = growthState

    -- Drought accrues only on land the player can irrigate (R-87, R-99).
    if not owned then return end

    -- Check if in a critical growth window
    if not CropStressModifier.isInCriticalWindow(cropName, growthState) then return end

    -- Below critical moisture threshold → accumulate stress
    if moisture < window.criticalMoisture then
        local hours = math.max(1, math.floor(tonumber(elapsedHours) or 1))
        -- SCS-T2: a catch-up tick is read at one growth state and one moisture, and can
        -- span several periods (up to 168 hours, 7 periods at 1 day per month). It
        -- charges at most one period.
        local periodHours = CropStressModifier.getPeriodHours()
        if periodHours ~= nil then hours = math.min(hours, periodHours) end
        local seasonScale = self:getSeasonScale()
        -- droughtIncrement applies the season scale itself (SCS-T2), so a part of a field
        -- mowed in parts (#262) takes the same per-period stress as the field.
        local stressIncrease = self:droughtIncrement(cropName, growthState, moisture, fieldId, hours)

        local prev = self.fieldStress[fieldId] or 0.0
        self.fieldStress[fieldId] = math.min(1.0, prev + stressIncrease)

        if self.manager ~= nil and self.manager.debugMode then
            csLog(string.format(
                "Stress Field %d (%s stage %d): +%.4f over %dh (season scale %.3f) → total %.3f (moisture %.1f%% < %.0f%%)",
                fieldId, cropName, growthState, stressIncrease, hours, seasonScale,
                self.fieldStress[fieldId], moisture * 100, window.criticalMoisture * 100
            ))
        end
    end
    -- NOTE (waterlog > 90%): the brief names waterlog as an uptake-reducing
    -- extreme, but the shipped model's contract is "no drying deficit, no
    -- stress". A standalone waterlog stress term would break that contract, so
    -- it stays a future refinement at assembly; the coupling here is the
    -- drought side, where the deficit model already runs.
end

--- The drought stress one field part gains over `hours` at growth state `growthState`
--- and `moisture`: 0 outside the crop's window or at or above its threshold. The one
--- formula of the field hour (processFieldStress) and of each part of a field mowed in
--- parts (#262, ForageLedger.processHour).
function CropStressModifier:droughtIncrement(cropName, growthState, moisture, fieldId, hours)
    local inWindow, window = CropStressModifier.isInCriticalWindow(cropName, growthState)
    if not inWindow or window == nil or type(moisture) ~= "number" or moisture >= window.criticalMoisture then
        return 0
    end
    hours = math.max(1, math.floor(tonumber(hours) or 1))
    -- SCS-T2: at most one period of hours in one catch-up tick.
    local periodHours = CropStressModifier.getPeriodHours()
    if periodHours ~= nil then hours = math.min(hours, periodHours) end
    local deficit      = window.criticalMoisture - moisture
    local deficitRatio = deficit / window.criticalMoisture
    local rateMultiplier = (self.rateMultiplier or 1.0) * (self.rweMultiplier or 1.0)
    -- stressRatePerHour is per hour by its own name, so the elapsed count is a
    -- plain multiply. The caller's min(1.0) cap still bounds a long catch-up.
    local stressIncrease = window.stressRatePerHour * deficitRatio * rateMultiplier * hours
    -- SCS-T2: per growth period, not per hour.
    stressIncrease = stressIncrease * self:getSeasonScale()

    -- Soil-moisture coupling (B3.5): at moisture extremes effective nutrient
    -- uptake is reduced, so the same deficit stresses the crop harder. The
    -- availability factor (0.5..1.0, neutral 1.0) divides the accrual.
    local availability = self:_nutrientAvailability(fieldId, moisture)
    if availability < 1.0 then
        stressIncrease = stressIncrease / availability
    end
    return stressIncrease
end

-- #248: clear heat, frost and the cold-hour run (no crop, or a new crop).
function CropStressModifier:_resetTemperatureStress(fieldId)
    if self.heatStress  ~= nil then self.heatStress[fieldId]  = nil end
    if self.frostStress ~= nil then self.frostStress[fieldId] = nil end
    if self.frostHours  ~= nil then self.frostHours[fieldId]  = nil end
end

--- #248: heat and frost accrual for one field and one tick. Runs after
--- processFieldStress, which already reset the values on a crop change or a restart,
--- on every kind of land (the ownership gate there is on the drought term only).
---
--- tempC is the measured temperature, or nil (then nothing accrues). The tick
--- has one temperature reading, so a catch-up tick (elapsedHours > 1) counts as
--- one observed hour: the skipped hours have no reading and are not guessed.
---@param tempC number|nil
---@param elapsedHours number|nil
function CropStressModifier:processFieldTemperature(field, fieldId, moisture, tempC, elapsedHours)
    if type(tempC) ~= "number" or tempC ~= tempC then
        self.frostHours[fieldId] = nil
        return
    end
    -- #256: the crop and the stage on the ground now (the same read as
    -- processFieldStress), not the stale field.fieldState. An unreadable point
    -- changes nothing this hour.
    local fruitTypeIndex, growthState = CropStressModifier.readFieldCrop(field)
    if fruitTypeIndex == nil or fruitTypeIndex == 0 then return end
    if type(growthState) ~= "number" or growthState == 0 then return end
    local fruitType = nil
    if g_fruitTypeManager ~= nil then fruitType = g_fruitTypeManager:getFruitTypeByIndex(fruitTypeIndex) end
    if type(fruitType) ~= "table" then return end

    local spans = CropStressModifier.resolveTemperatureSpans(fruitTypeIndex, fruitType)
    local rateMultiplier = self.rateMultiplier or 1.0
    local skipped = (tonumber(elapsedHours) or 1) > 1

    -- Heat: flowering span only, scaled down on wet ground.
    local heatSpan = spans.heat and GrowthStageSpans.find(spans.heat, growthState) or nil
    if heatSpan ~= nil then
        local group = CropStressModifier.HEAT_GROUPS[heatSpan.span.group]
        local intensity = CropStressModifier.heatIntensity(tempC, group)
        if intensity > 0 then
            local rate = CropStressModifier.HEAT_STRESS_RATE * intensity * rateMultiplier
            local window = CropStressModifier.getCropWindow(fruitType.name)
            if window ~= nil and type(moisture) == "number" and moisture > window.criticalMoisture then
                rate = rate * CropStressModifier.HEAT_WET_FACTOR
            end
            self.heatStress[fieldId] = math.min(1.0, (self.heatStress[fieldId] or 0) + rate)
            if self.manager ~= nil and self.manager.debugMode then
                csLog(string.format("Heat Field %d (%s stage %d): %.1f C, +%.4f -> %.3f",
                    fieldId, fruitType.name, growthState, tempC, rate, self.heatStress[fieldId]))
            end
        end
    end

    -- Frost: the current stage's threshold, after FROST_MIN_HOURS in a row.
    local frostSpan = spans.frost and GrowthStageSpans.find(spans.frost, growthState) or nil
    if frostSpan == nil or tempC > frostSpan.span.threshold then
        self.frostHours[fieldId] = nil
        return
    end
    -- A catch-up tick breaks the run: the hours between have no reading.
    local run = skipped and 1 or ((self.frostHours[fieldId] or 0) + 1)
    self.frostHours[fieldId] = run
    if run < CropStressModifier.FROST_MIN_HOURS then return end
    local add = frostSpan.span.ratePerHour * rateMultiplier
    self.frostStress[fieldId] = math.min(1.0, (self.frostStress[fieldId] or 0) + add)
    if self.manager ~= nil and self.manager.debugMode then
        csLog(string.format("Frost Field %d (%s stage %d): %.1f C <= %d C for %dh, +%.4f -> %.3f",
            fieldId, fruitType.name, growthState, tempC, frostSpan.span.threshold, run, add,
            self.frostStress[fieldId]))
    end
end

--- [SF-73] The availability base from Soil's crop-relative FIELD_REPORT
--- (SoilFertilitySystem:getCropNutrientRelationship(fieldId), no coordinates):
--- three BELOW keep 0.70, one or two BELOW keep 0.85, an APPROACHING nutrient
--- interpolates from 1 at its lower edge to 0.85 one window below, IDEAL and ABOVE
--- contribute 1. Returns nil for anything but a COMPLETE field report (a missing
--- getter, another scope, a missing nutrient, UNDETERMINED, an unusable distance),
--- so the caller takes the whole legacy path rather than mixing scopes. A vehicle
--- footprint (scope FOOTPRINT) never reaches this: only FIELD_REPORT is accepted.
---@return number|nil
function CropStressModifier.relationshipAvailability(rel)
    if type(rel) ~= "table" or rel.scope ~= "FIELD_REPORT" or type(rel.nutrients) ~= "table" then return nil end
    local below, approach = 0, 1.0
    for _, n in ipairs({ "N", "P", "K" }) do
        local x = rel.nutrients[n]
        if type(x) ~= "table" then return nil end
        local kind = x.relationship
        if kind == "BELOW" then
            below = below + 1
        elseif kind == "APPROACHING" then
            local d, w = x.approachingDistance, x.approachingWidth
            if type(d) ~= "number" or type(w) ~= "number" or d ~= d or w ~= w or w <= 0 then return nil end
            local fraction = math.max(0, math.min(1, d / w))
            approach = math.min(approach, 1 - 0.15 * fraction)
        elseif kind ~= "IDEAL" and kind ~= "ABOVE" then
            return nil
        end
    end
    if below == 3 then return 0.70 end
    if below > 0 then return 0.85 end
    return approach
end

-- The effective nutrient-availability factor for a field, 0.5..1.0 (neutral 1.0).
-- The soil-moisture coupling: at moisture extremes (drought < 30%, waterlog >
-- 90%) uptake is reduced, and a field whose SF nutrients sit below the crop's
-- window is hit harder. A pull-only read of SF; SF absent or a nil read is
-- neutral, and this never writes SF (the single-writer firewall). [SF-73] A
-- complete crop-relative FIELD_REPORT decides the base; without one, the whole
-- legacy Poor count of getFieldInfo does, unchanged.
function CropStressModifier:_nutrientAvailability(fieldId, moisture)
    local availability = 1.0
    pcall(function()
        local sf = g_currentMission ~= nil and g_currentMission.soilFertilityManager
        if sf == nil or sf.soilSystem == nil then return end
        if type(sf.soilSystem.getCropNutrientRelationship) == "function" then
            local okRel, rel = pcall(sf.soilSystem.getCropNutrientRelationship, sf.soilSystem, fieldId)
            local fromReport = okRel and CropStressModifier.relationshipAvailability(rel) or nil
            if fromReport ~= nil then
                availability = fromReport
                return
            end
        end
        if sf.soilSystem.getFieldInfo == nil then return end
        local info = sf.soilSystem:getFieldInfo(fieldId)
        if info == nil then return end
        local poor = 0
        for _, k in ipairs({ "nitrogen", "phosphorus", "potassium" }) do
            local v = info[k]
            if v ~= nil and v.status == "Poor" then poor = poor + 1 end
        end
        availability = (poor == 3) and 0.70 or (poor > 0) and 0.85 or 1.0
    end)
    -- The moisture-extreme penalty scales the availability down toward its floor.
    if moisture < CropStressModifier.EXTREME_DROUGHT then
        local dryness = math.max(0, CropStressModifier.EXTREME_DROUGHT - moisture)
        availability = availability * (0.5 + 0.5 * (moisture / CropStressModifier.EXTREME_DROUGHT))
    elseif moisture > CropStressModifier.EXTREME_WATERLOG then
        availability = availability * 0.75
    end
    if availability < 0.5 then availability = 0.5 end
    return availability
end

-- ============================================================
-- SCS-T2: SEASON SCALE
-- ============================================================
--- The hours in one period (daysPerPeriod * 24), read live; nil when the month length is
--- missing or bad.
---@return number|nil
function CropStressModifier.getPeriodHours()
    local env = g_currentMission ~= nil and g_currentMission.environment or nil
    local dpp = env ~= nil and tonumber(env.daysPerPeriod) or nil
    if dpp == nil or dpp ~= dpp or dpp <= 0 then return nil end
    return dpp * 24
end

--- The factor for one hour of drought stress: DROUGHT_ANCHOR_DAYS / daysPerPeriod; 0 while
--- growth is paused. daysPerPeriod is read from the environment every call, so a month
--- length change that the game applies mid-save counts from the next hour. A missing or
--- bad month length gives 1 (the unscaled hourly number) for that hour.
--- Daily growth is not a special case: in game, with GrowthMode.DAILY set at 3 days per
--- month, no crop changed state over a day inside a period and the states moved at the next
--- period change, so a stage is taken to last a period there too.
---@return number
function CropStressModifier:getSeasonScale()
    local mission = g_currentMission
    if mission ~= nil and GrowthMode ~= nil and GrowthMode.DISABLED ~= nil then
        local gs = mission.growthSystem
        if type(gs) == "table" and type(gs.getGrowthMode) == "function" then
            local ok, mode = pcall(gs.getGrowthMode, gs)
            if ok and mode == GrowthMode.DISABLED then return 0.0 end
        end
    end
    local periodHours = CropStressModifier.getPeriodHours()
    if periodHours == nil then return 1.0 end
    return CropStressModifier.DROUGHT_ANCHOR_DAYS * 24 / periodHours
end

-- ============================================================
-- GETTERS
-- ============================================================
function CropStressModifier:getStress(fieldId)
    return self.fieldStress[fieldId] or 0.0
end

-- #248: read-only. Heat and frost stress (0.0-1.0) for the HUD and other mods.
-- getStress above stays moisture-only.
function CropStressModifier:getHeatStress(fieldId)
    return (self.heatStress and self.heatStress[fieldId]) or 0.0
end

function CropStressModifier:getFrostStress(fieldId)
    return (self.frostStress and self.frostStress[fieldId]) or 0.0
end

--- The drought stress that a harvest takes: the stored value on land the player can
--- irrigate, 0 on mission and NPC land (R-87, R-99). Heat and frost have no such gate.
---@return number
function CropStressModifier:getTakenDroughtStress(fieldId)
    local mgr = self.manager
    if mgr ~= nil and mgr.isFarmlandPlayerOwned ~= nil
       and g_farmlandManager ~= nil and g_farmlandManager.farmlandMapping ~= nil
       and not mgr.isFarmlandPlayerOwned(fieldId) then
        return 0.0
    end
    return self:getStress(fieldId)
end

--- #248: the share of yield the harvest keeps, 0.0-1.0. The harvest hook,
--- the manager's getYieldKeepFactor and getYieldImpactString all read this.
--- Each stress has its own cap, and the three keeps multiply. The player's
--- "Max Yield Loss" setting stays the maximum of the COMBINED loss:
---   keep = max(1 - maxYieldLoss, droughtKeep * heatKeep * frostKeep)
--- droughtOverride: the drought stress of one part of a field mowed in parts (#262),
--- in place of the field's (keepForStress).
---@param droughtOverride number|nil
---@return number
function CropStressModifier:getYieldKeepFactor(fieldId, droughtOverride)
    local maxLoss = self:getMaxYieldLoss()
    local drought = droughtOverride or self:getTakenDroughtStress(fieldId)
    local keep = (1.0 - drought * maxLoss)
        * (1.0 - self:getHeatStress(fieldId) * CropStressModifier.HEAT_MAX_YIELD_LOSS)
        * (1.0 - self:getFrostStress(fieldId) * CropStressModifier.FROST_MAX_YIELD_LOSS)
    keep = math.max(1.0 - maxLoss, keep)
    if keep < 0.0 then return 0.0 end
    if keep > 1.0 then return 1.0 end
    return keep
end

--- #248: a client takes the host's heat and frost for one field (multiplayer
--- sync). A value of 0 or less clears it. A nil value (not sent) changes nothing.
function CropStressModifier:setSyncedTemperatureStress(fieldId, heat, frost)
    if type(heat) == "number" and heat == heat and self.heatStress ~= nil then
        self.heatStress[fieldId] = heat > 0 and math.min(1.0, heat) or nil
    end
    if type(frost) == "number" and frost == frost and self.frostStress ~= nil then
        self.frostStress[fieldId] = frost > 0 and math.min(1.0, frost) or nil
    end
end

function CropStressModifier:resetStress(fieldId)
    if ForageLedger ~= nil then ForageLedger.clear(self, fieldId) end   -- #262
    self.fieldStress[fieldId] = 0.0
    self.lastFruitTypeIndex[fieldId] = nil
    self:_resetTemperatureStress(fieldId)
    if self.lastGrowthState ~= nil then self.lastGrowthState[fieldId] = nil end
end

-- Returns estimated yield impact as a display string, e.g. "-18%".
-- Uses the instance method (not the class constant) so the player's
-- configured max yield loss setting is reflected in dialog display.
--- The keep factor of one part of a field mowed in parts (#262): getYieldKeepFactor
--- with the part's drought stress in place of the field's, and the field's heat and
--- frost (#248), so a part and an unsplit field take the same formula. 1 in the
--- unused RW mode.
function CropStressModifier:keepForStress(stress, fieldId)
    if self.rwModeActive then return 1.0 end
    return self:getYieldKeepFactor(fieldId, stress or 0)
end

-- #248: includes heat and frost loss (the same keep factor the harvest uses).
function CropStressModifier:getYieldImpactString(fieldId)
    local loss = (1.0 - self:getYieldKeepFactor(fieldId)) * 100
    if loss < 0.5 then return "0%" end
    return string.format("-%.0f%%", loss)
end

-- ============================================================
-- POSITION → FIELD ID HELPER
-- FS25 confirmed pattern: g_farmlandManager:getFarmlandAtWorldPosition(x, z)
-- returns the farmland object; farmland.id is the field identifier.
-- (field:containsPoint() does not exist in FS25.)
-- ============================================================
function CropStressModifier.getFieldIdAtPosition(x, z)
    if g_farmlandManager == nil then return nil end
    local farmland = g_farmlandManager:getFarmlandAtWorldPosition(x, z)
    return farmland and farmland.id or nil
end

-- ============================================================
-- HARVEST HOOK INSTALLATION
-- Called from main.lua at Mission00.onStartMission, after the savegame's vehicles load,
-- and from the per-frame retry in FSBaseMission.update until the first install succeeds.
--
-- FS25 harvest flow (confirmed from SDK):
--   Cutter:processCutterArea(workArea, dt)
--     → calls FSDensityMapUtil.cutFruitArea  (removes crop from density map)
--     → calls g_currentMission:getHarvestScaleMultiplier(...)
--     → stores: spec.workAreaParameters.lastMultiplierArea += area * multiplier
--   Combine reads lastMultiplierArea each update and calls addFillUnitFillLevel
--
-- We hook processCutterArea and scale lastMultiplierArea by our stress keep-factor.
-- This is equivalent to reducing yield — the combine receives less grain per pass.
--
-- HarvestingMachine does NOT exist in FS25. setFillUnitFillLevel does NOT exist.
-- ============================================================
-- WHY PATCHING THE CLASS ALONE IS NOT ENOUGH (certified 2026-07-30).
--
-- `SpecializationUtil.registerFunction(objectType, funcName, func)` does exactly
-- `objectType.functions[funcName] = func` (Community LUADOC, SpecializationUtil.md:473),
-- and Cutter registers processCutterArea that way (Cutter.md:2206). The pointer is
-- COPIED into each vehicle type's function table at type-registration time, then into
-- each vehicle when it loads (SpecializationUtil.copyTypeFunctionsInto, Vehicle.md:3501),
-- and each work area stores its own copy (WorkArea.md:665). So assigning
-- Cutter.processCutterArea afterwards patches a table nothing reads: the hook reported
-- "installed" and its wrapper was never
-- once invoked, while SoilFertilizer's Combine.addCutterArea hook fired on the same cuts.
-- Measured on savegame14 with stress forced to 1.0: no reduction and not even a
-- diagnostic line, because the wrapper simply never ran.
--
-- The same four places as SoilFertilizer's zone yield hook (HookManager.lua
-- installZoneYieldCutterHook):
--   Layer 1: the class, so any type registered LATER picks the wrapper up.
--   Layer 2: every already-registered vehicle type carrying the cutter spec, so a
--            vehicle that loads later copies the wrapper.
--   Layer 3: the processCutterArea field of each vehicle that exists now.
--   Layer 4: the stored work area pointer of each vehicle that exists now. This is
--            the pointer the engine calls for a vehicle from the savegame (#271).
-- ============================================================
-- Every wrapper this file makes, so a sweep can skip a slot that already holds one.
-- Weak keys: a wrapper that nothing holds any more is not kept alive by this set.
local harvestWrappers = setmetatable({}, { __mode = "k" })

-- Factory so the identical body wraps whatever chain sits beneath it, at any
-- layer, without duplicating the logic.
local function makeWrapper(chainFn)
    local wrapper = Utils.overwrittenFunction(chainFn,
    function(self, superFunc, workArea, dt)
        -- One cut pass takes the drought cut one time only, however many SCS wrappers
        -- are in the chain under the one the engine called (for example a Layer 4
        -- wrapper over a chain that already holds an SCS wrapper, or a second install
        -- after the mod scripts were loaded again). The outer wrapper measures the
        -- whole pass. An inner one runs the rest of the chain and changes nothing.
        if self._csHarvestCutActive then
            return superFunc(self, workArea, dt)
        end

        -- Capture accumulated multiplier area before this cut pass
        local spec = self.spec_cutter
        local multAreaBefore = spec ~= nil and spec.workAreaParameters ~= nil
            and spec.workAreaParameters.lastMultiplierArea or 0

        -- Only a wrapper that can apply the cut sets the flag. A wrapper whose manager is
        -- not ready (for example one left from an earlier load of the mod scripts) does
        -- not, so a ready SCS wrapper under it still applies the cut.
        -- pcall, so an error below cannot leave the flag set and stop every later
        -- reduction on this vehicle. The error message goes on to the caller unchanged,
        -- with its file and line; the stack trace in the log then starts at this wrapper.
        -- #262 part-mowed field: a direct-cut header on forage marks and charges
        -- like a mower (read the cells before the cut, mark the cut ones after).
        local forage = nil
        if ForageLedger ~= nil and g_server ~= nil and workArea ~= nil then
            local okPre, made = pcall(function()
                local xs, _, zs = getWorldTranslation(workArea.start)
                local xw, _, zw = getWorldTranslation(workArea.width)
                local xh, _, zh = getWorldTranslation(workArea.height)
                return ForageLedger.beforeCut(nil, xs, zs, xw, zw, xh, zh)
            end)
            if okPre then forage = made end
        end

        local lastArea, totalArea
        if g_cropStressManager ~= nil and g_cropStressManager.isInitialized then
            self._csHarvestCutActive = true
            local ok
            ok, lastArea, totalArea = pcall(superFunc, self, workArea, dt)
            self._csHarvestCutActive = nil
            if not ok then error(lastArea, 0) end
        else
            lastArea, totalArea = superFunc(self, workArea, dt)
        end
        if forage ~= nil then pcall(ForageLedger.afterCut, forage, lastArea) end

        -- Why this reports instead of returning silently: this hook spent its whole
        -- life installed-but-never-called, and when the install was finally fixed it
        -- STILL produced no yield change with no way to see which gate closed. Every
        -- exit below is a legitimate no-op, but an unexplained no-op is what cost us
        -- the original bug. The local diag below throttles to once per 2s per
        -- vehicle so the harvest path stays cheap.
        local function diag(reason, fieldId, stress)
            local now = (g_currentMission and g_currentMission.time) or 0
            if (now - (self._csDiagAt or 0)) < 2000 then return end
            self._csDiagAt = now
            csLog(string.format("[HarvestDiag] no reduction: %s (fieldId=%s stress=%s cap=%s)",
                reason, tostring(fieldId), tostring(stress),
                tostring(g_cropStressManager and g_cropStressManager.stressModifier
                         and g_cropStressManager.stressModifier:getMaxYieldLoss())))
        end

        -- No area cut this pass, or manager not ready: nothing to do.
        -- This one reports too. It is the ONLY path that was left silent, which meant
        -- "wrapper never ran" and "wrapper ran but cut nothing" looked identical from
        -- the log, and distinguishing those two is the whole diagnostic question.
        if lastArea == nil or lastArea <= 0 then
            diag("wrapper ran but lastArea was nil/zero", nil, nil)
            return lastArea, totalArea
        end
        if g_cropStressManager == nil or not g_cropStressManager.isInitialized then
            diag("manager not initialized", nil, nil)
            return lastArea, totalArea
        end
        -- [MAINTENANCE row 269] The master switch: off stops the stress simulation, so a cut
        -- taken while SCS is switched off gets no SCS reduction from the stress it froze at.
        if g_cropStressManager.isSwitchedOff ~= nil and g_cropStressManager:isSwitchedOff() then
            diag("SCS switched off", nil, nil)
            return lastArea, totalArea
        end

        local stressModifier = g_cropStressManager.stressModifier

        -- SCS-018 RW unwind: the harvest penalty is OURS on every map now.
        -- RealisticWeather is a read-only weather source; its moisture grid
        -- and its yield hook are neither read nor deferred to. (The old
        -- rwModeActive step-aside was removed with the unwind.)

        -- Identify field from the cut position
        local xs, _, zs = getWorldTranslation(workArea.start)
        local fieldId = CropStressModifier.getFieldIdAtPosition(xs, zs)
        if fieldId == nil then
            diag("no farmland resolved at cut position", nil, nil)
            return lastArea, totalArea
        end

        -- A mission or NPC field has no owning farm and cannot be irrigated, so a harvest
        -- there never takes the drought yield cut (R-87). Heat and frost still apply
        -- (R-99): getTakenDroughtStress is 0 there, and the keep factor below is the one
        -- the screens show.
        local stress = stressModifier:getTakenDroughtStress(fieldId)
        -- #262: on a forage field mowed in parts, the part this header cuts.
        -- The part is found at the footprint centre, as for the mower; its field can
        -- differ from the start-corner field above when the header crosses a border.
        local partStress = nil
        if forage ~= nil and forage.charge ~= nil then
            partStress = ForageLedger.chargeStress(stressModifier, forage.charge)
            if partStress ~= nil then stress = partStress end
        end
        -- #248: heat and frost reduce yield too; skip only when all three are ~0.
        local heat  = stressModifier:getHeatStress(fieldId)
        local frost = stressModifier:getFrostStress(fieldId)
        if stress <= 0.01 and heat <= 0.01 and frost <= 0.01 then
            -- The id-space trap: csForceStress writes whatever number was typed, while
            -- this resolves g_farmlandManager:getFarmlandAtWorldPosition(...).id. If
            -- those differ, stress reads 0 here while SoilFertilizer's panel (which
            -- passes its own fieldId) correctly shows a reduction. Printing the
            -- RESOLVED id is what tells the two apart.
            diag("stress at or below 0.01 for the resolved field", fieldId, stress)
            return lastArea, totalArea
        end

        -- Scale the grain added during this pass.
        -- lastMultiplierArea was incremented by superFunc; we reduce that delta.
        if spec ~= nil and spec.workAreaParameters ~= nil then
            local keepFactor = stressModifier:getYieldKeepFactor(fieldId, partStress)
            local added = spec.workAreaParameters.lastMultiplierArea - multAreaBefore
            if added > 0 then
                spec.workAreaParameters.lastMultiplierArea = multAreaBefore + added * keepFactor
            end

            -- The FIRST reduction of a session always logs, then it falls back to
            -- debugMode. One line is enough to prove the feature is alive without
            -- needing csDebugLog enabled at the right moment (that ordering cost three
            -- test runs), and without spamming a normal harvest afterwards.
            if not CropStressModifier._loggedFirstReduction or g_cropStressManager.debugMode then
                CropStressModifier._loggedFirstReduction = true
                csLog(string.format(
                    "Harvest field %d: stress=%.2f heat=%.2f frost=%.2f → yield reduced by %.0f%% (area %.1f → %.1f)",
                    fieldId, stress, heat, frost, (1.0 - keepFactor) * 100,
                    added, added * keepFactor
                ))
            end
        end

        return lastArea, totalArea
    end)
    harvestWrappers[wrapper] = true
    return wrapper
end

-- Layer 4: the stored pointer of every cutter work area of the vehicles that exist now.
--
-- The engine copies self[functionName] into workArea.processingFunction when the
-- vehicle loads (LUADOC WorkArea.md:665), and the work area update calls only that
-- stored pointer (WorkArea.md:873). A vehicle from the savegame loads before
-- Mission00.onStartMission, so its stored pointer is the function from before the
-- install, and Layers 1 to 3 do not change it. In game (FS25 1.25.1.0) a header from
-- the save took no drought cut, while the same header spawned after the start did.
-- A vehicle that loads after the install copies the wrapped type function. When that
-- pointer is an SCS wrapper, this sweep skips it. When another mod wrapped the type
-- function on top, the sweep wraps it one more time, and the re-entry flag in the
-- wrapper keeps the cut to one per pass.
---@return number workAreasPatched
function CropStressModifier.wrapCutterWorkAreas()
    local patched = 0
    local vehicleSystem = g_currentMission and g_currentMission.vehicleSystem
    if vehicleSystem == nil or vehicleSystem.vehicles == nil then return patched end
    for _, vehicle in pairs(vehicleSystem.vehicles) do
        local workAreas = vehicle.spec_cutter ~= nil and vehicle.spec_workArea ~= nil
                          and vehicle.spec_workArea.workAreas or nil
        if workAreas ~= nil then
            for _, workArea in pairs(workAreas) do
                if workArea.functionName == "processCutterArea"
                   and type(workArea.processingFunction) == "function"
                   and not harvestWrappers[workArea.processingFunction] then
                    workArea.processingFunction = makeWrapper(workArea.processingFunction)
                    patched = patched + 1
                end
            end
        end
    end
    return patched
end

-- Called at every Mission00.onStartMission and by the per-frame retry in main.lua.
-- Layers 1 to 3 install one time. Layer 4 runs at each call, because each mission
-- loads its own saved vehicles.
function CropStressModifier.installHarvestHook()
    if CropStressModifier.harvestHookInstalled then
        local workAreas = CropStressModifier.wrapCutterWorkAreas()
        if workAreas > 0 then
            csLog(string.format("Harvest yield hook: %d more cutter work areas patched", workAreas))
        end
        return
    end
    if Cutter == nil then
        csLog("Cutter specialization not found: harvest hook skipped")
        return
    end
    if Cutter.processCutterArea == nil then
        csLog("Cutter.processCutterArea not found: harvest hook skipped")
        return
    end

    -- Layer 1: the class, for any vehicle type registered after this point.
    Cutter.processCutterArea = makeWrapper(Cutter.processCutterArea)

    -- Layer 2: every already-registered vehicle type that carries the cutter spec.
    -- Existing types already hold their own copy of the original pointer, and a vehicle
    -- that loads after this point copies the wrapper from its type. A vehicle that
    -- loaded before this point is reached by Layer 4 only.
    local typesPatched, typesSeen = 0, 0
    if g_vehicleTypeManager and g_vehicleTypeManager.types then
        for _, typeDef in pairs(g_vehicleTypeManager.types) do
            typesSeen = typesSeen + 1
            local hasCutter = typeDef.specializationsByName ~= nil
                              and typeDef.specializationsByName.cutter ~= nil
            if hasCutter and typeDef.functions ~= nil
               and type(typeDef.functions.processCutterArea) == "function" then
                typeDef.functions.processCutterArea = makeWrapper(typeDef.functions.processCutterArea)
                typesPatched = typesPatched + 1
            end
        end
    end

    -- Layer 3: live vehicle INSTANCES carrying the cutter spec.
    --
    -- Added 2026-07-30, when Layers 1+2 patched the class and 10/156 vehicle types and
    -- the wrapper still never ran on the active cutter. The instance field is not what
    -- the work area calls: the work area calls the pointer it stored at load (Layer 4
    -- below). In game, a header from the save had this flag set and the wrapper still
    -- made no pass. Kept as it was; Layer 4 does not depend on it.
    --
    -- A cutter attached or bought after this sweep is not covered here, and the type
    -- patch is what catches those.
    local instancesPatched = 0
    local vehicleSystem = g_currentMission and g_currentMission.vehicleSystem
    if vehicleSystem and vehicleSystem.vehicles then
        for _, vehicle in pairs(vehicleSystem.vehicles) do
            if vehicle.spec_cutter ~= nil and type(vehicle.processCutterArea) == "function"
               and not vehicle._csCutterPatched then
                vehicle.processCutterArea = makeWrapper(vehicle.processCutterArea)
                vehicle._csCutterPatched = true
                instancesPatched = instancesPatched + 1
            end
        end
    end

    -- Layer 4: the stored pointer the engine calls, on the vehicles loaded before now.
    local workAreasPatched = CropStressModifier.wrapCutterWorkAreas()

    CropStressModifier.harvestHookInstalled = true
    csLog(string.format(
        "Harvest yield hook installed on Cutter.processCutterArea (class + %d/%d vehicle types + %d live instances + %d cutter work areas patched)",
        typesPatched, typesSeen, instancesPatched, workAreasPatched))
    if typesPatched == 0 and instancesPatched == 0 and workAreasPatched == 0 then
        -- Loud, because this is the exact failure that made the hook a no-op before:
        -- "installed" with nothing actually wired is the state we must never ship again.
        csLog("WARNING: nothing was actually wired - the yield reduction will NOT apply. "
              .. "Check that g_vehicleTypeManager / vehicleSystem are populated at this point.")
    end
end

-- ============================================================
-- MOWER HOOK (#262): the drought loss on a mowed forage crop
--
-- The engine's mower cut (Mower:processMowerArea, LUADOC Mower.md:1214-1292), per fruit
-- converter of each work area:
--   changedArea = FSDensityMapUtil.updateMowerArea(fruit, xs, zs, xw, zw, xh, zh, ...)
--   if changedArea > 0:
--       multiplier = g_currentMission:getHarvestScaleMultiplier(fruit, ...)
--       litres     = areaLiters x multiplier x conversionFactor  (windrow or tank)
-- processMowerArea itself is NOT wrapped: each work area keeps the function it saw when
-- the vehicle loaded (WorkArea.md:665) and calls only that (WorkArea.md:873), so a mower
-- from the savegame would never see a wrapper there. The three layers below are looked
-- up when the cut runs, so they reach every mower, saved or new:
--   L1 Mower.onStartWorkAreaProcessing / onEndWorkAreaProcessing (class table; the
--      engine's raiseEvent calls spec[eventName] at call time, SpecializationUtil.md:310):
--      open and close the mower frame.
--   L2 FSDensityMapUtil.updateMowerArea (table field): after the original, inside a
--      frame, on the server, with changedArea > 0 and a forage fruit, note the cut.
--   L3 g_currentMission.getHarvestScaleMultiplier (an instance field on each mission):
--      after the original, take the noted cut (once) and, if it is the same fruit,
--      multiply the result by the keep factor: the field's, the number the HUD and PDA
--      show, or on a field mowed in parts the part's that is cut (ForageLedger).
-- Each layer calls its original exactly once with the same arguments and returns all of
-- its values. This mod's own code in L2 and L3 runs under pcall; L1 only sets two fields.
-- ============================================================

-- The mowed crops that take the loss: forage with a drought window. GRASS only for now.
-- ALFALFA and CLOVER (map or mod fruits) join after their normal-year check on the water
-- model; until then their screen estimate is not matched by the cut (#262).
CropStressModifier.MOWER_FORAGE = { grass = true }

-- The layers this mod installed: function -> true. Weak keys, so a dropped function goes.
CropStressModifier._mowerWrappers = CropStressModifier._mowerWrappers or setmetatable({}, { __mode = "k" })
-- The mission the mower hook last finished installing on (the frame-update retry stops then).
CropStressModifier._mowerHookMission = nil
-- The vehicle whose work areas are being processed now, or nil.
CropStressModifier._mowerFrame = nil
-- The last mower cut: { fruit, x, z, vehicle, charge }, used once by the next multiplier
-- call (charge: the part of a field mowed in parts, from ForageLedger.beforeCut).
CropStressModifier._mowerCut = nil
-- The live crop of each field, read once per game hour: field -> { stamp, fruitTypeIndex }.
CropStressModifier._mowerCropCache = setmetatable({}, { __mode = "k" })

local function packValues(...)
    return { n = select("#", ...), ... }
end

--- Whether a fruit type index is a forage crop that the mower loss applies to.
function CropStressModifier.isMowerForage(fruitTypeIndex)
    if g_fruitTypeManager == nil or type(fruitTypeIndex) ~= "number" then return false end
    local fruitType = g_fruitTypeManager:getFruitTypeByIndex(fruitTypeIndex)
    if fruitType == nil or type(fruitType.name) ~= "string" then return false end
    local key = fruitType.name:lower()
    local forage = CropStressModifier.MOWER_FORAGE
    return forage[key] == true or forage[CropStressModifier.CROP_WINDOW_ALIASES[key] or ""] == true
end

--- The live crop of a field (#266's read), kept for the current game hour, so a mower
--- does not read the ground at every cut.
local function mowerFieldCrop(field)
    local env = g_currentMission ~= nil and g_currentMission.environment or nil
    local stamp = env ~= nil and ((env.currentDay or 0) * 24 + (env.currentHour or 0)) or 0
    local cache = CropStressModifier._mowerCropCache
    local entry = cache[field]
    if entry ~= nil and entry.stamp == stamp then return entry.fruitTypeIndex end
    local fruitTypeIndex = CropStressModifier.readFieldCrop(field)
    if fruitTypeIndex ~= nil then cache[field] = { stamp = stamp, fruitTypeIndex = fruitTypeIndex } end
    return fruitTypeIndex
end

--- The keep factor for one mower cut of `fruitTypeIndex` at world position (x, z).
--- Returns keep (1 = unchanged), then the reason, field id and stress when it is 1.
---@return number keep, string|nil reason, number|nil fieldId, number|nil stress
function CropStressModifier.mowerKeepFor(fruitTypeIndex, x, z, charge)
    local mgr = g_cropStressManager
    if mgr == nil or not mgr.isInitialized or mgr.stressModifier == nil then
        return 1, "manager not initialized"
    end
    if mgr.isSwitchedOff ~= nil and mgr:isSwitchedOff() then return 1, "SCS switched off" end
    local fieldId = CropStressModifier.getFieldIdAtPosition(x, z)
    if fieldId == nil then return 1, "no farmland resolved at the cut" end
    -- A mission or NPC field has no owning farm and cannot be irrigated, so a cut there
    -- takes no loss (R-87, R-99); the same check as the cutter's. The hourly clear runs
    -- only for a field the hour reads, so it is not enough on its own.
    if mgr.isFarmlandPlayerOwned ~= nil
       and g_farmlandManager ~= nil and g_farmlandManager.farmlandMapping ~= nil
       and not mgr.isFarmlandPlayerOwned(fieldId) then
        return 1, "mission or NPC land, no loss", fieldId
    end
    local field = mgr.fieldById ~= nil and mgr.fieldById[fieldId] or nil
    if field == nil then return 1, "no field on this farmland", fieldId end
    local sm = mgr.stressModifier
    -- A charge from the part ledger has checked the fruit at the cut cells already; the
    -- label of a field in parts may read anything (a bare spot, another part's state).
    if (charge == nil or charge.fieldId ~= fieldId) and mowerFieldCrop(field) ~= fruitTypeIndex then
        return 1, "the field's crop is not the mowed fruit", fieldId
    end
    -- #262 part-mowed field: the cut is charged the stress of the part it cuts. An unsplit
    -- field's part is the field.
    local stress = sm:getStress(fieldId)
    local partStress = nil
    if charge ~= nil and charge.fieldId == fieldId and ForageLedger ~= nil then
        partStress = ForageLedger.chargeStress(sm, charge)
    end
    if partStress ~= nil then stress = partStress end
    if stress <= 0.01 then return 1, "stress at or below 0.01", fieldId, stress end
    local keep
    if partStress ~= nil then
        keep = sm:keepForStress(partStress, fieldId)
    else
        keep = mgr:getYieldKeepFactor(fieldId)
    end
    if type(keep) ~= "number" then return 1, "no keep factor", fieldId, stress end
    if keep >= 1 then return 1, "keep factor 1", fieldId, stress end
    if not CropStressModifier._loggedFirstMowerReduction or mgr.debugMode then
        CropStressModifier._loggedFirstMowerReduction = true
        csLog(string.format("Mower cut on field %d: stress=%.2f -> mowed litres reduced by %.0f%%",
            fieldId, stress, (1.0 - keep) * 100))
    end
    return keep
end

-- L2: note a mower cut. Only inside a mower frame, on the server, when area was cut.
local function noteMowerCut(fruitTypeIndex, changedArea, xw, zw, xh, zh, pre)
    local vehicle = CropStressModifier._mowerFrame
    if vehicle == nil or g_server == nil then return end
    if type(changedArea) ~= "number" or changedArea <= 0 then return end
    if type(xw) ~= "number" or type(zw) ~= "number" or type(xh) ~= "number" or type(zh) ~= "number" then return end
    if not CropStressModifier.isMowerForage(fruitTypeIndex) then return end
    -- The work area is a parallelogram (start, width, height corners); its centre is the
    -- midpoint of the width and height corners. The charge is read there.
    CropStressModifier._mowerCut = { fruit = fruitTypeIndex, x = (xw + xh) / 2, z = (zw + zh) / 2, vehicle = vehicle,
        charge = pre ~= nil and pre.charge or nil }
end

-- Reasons that are normal play (most grass has no stress, and mission land takes no loss):
-- logged once per session each, then only with debug on. Any other reason is logged at
-- most once per 2 s per vehicle, as the cutter's [HarvestDiag].
CropStressModifier.MOWER_QUIET_REASONS = {
    ["mission or NPC land, no loss"] = true,
    ["SCS switched off"] = true,
    ["stress at or below 0.01"] = true,
    ["the field's crop is not the mowed fruit"] = true,
}
CropStressModifier._mowerReasonLogged = {}

-- L3: the keep factor of the noted cut, and a line when a forage cut is not reduced.
local function mowerKeepForCut(cut)
    local keep, reason, fieldId, stress = CropStressModifier.mowerKeepFor(cut.fruit, cut.x, cut.z, cut.charge)
    if reason ~= nil then
        local quiet = CropStressModifier.MOWER_QUIET_REASONS[reason] == true
        local debugOn = g_cropStressManager ~= nil and g_cropStressManager.debugMode == true
        local firstTime = not CropStressModifier._mowerReasonLogged[reason]
        local vehicle = cut.vehicle
        local now = (g_currentMission and g_currentMission.time) or 0
        local throttled = type(vehicle) == "table" and (now - (vehicle._csMowerDiagAt or -math.huge)) < 2000
        if firstTime or ((not quiet or debugOn) and not throttled) then
            CropStressModifier._mowerReasonLogged[reason] = true
            if type(vehicle) == "table" then vehicle._csMowerDiagAt = now end
            csLog(string.format("[MowerDiag] no reduction: %s (fieldId=%s stress=%s)",
                reason, tostring(fieldId), tostring(stress)))
        end
    end
    return keep
end

--- Install the three mower layers. Safe to call at every mission start: a layer that is
--- already this mod's is left alone, and a layer that another mod's uninstall put back
--- to the engine function is wrapped again. Returns true when all three are in place.
function CropStressModifier.installMowerHook(mission)
    local wrappers = CropStressModifier._mowerWrappers
    mission = mission or g_currentMission
    if type(Mower) ~= "table" or type(FSDensityMapUtil) ~= "table" or type(mission) ~= "table" then return false end
    local startFn, endFn = Mower.onStartWorkAreaProcessing, Mower.onEndWorkAreaProcessing
    local cutFn, multFn = FSDensityMapUtil.updateMowerArea, mission.getHarvestScaleMultiplier
    if type(startFn) ~= "function" or type(endFn) ~= "function"
       or type(cutFn) ~= "function" or type(multFn) ~= "function" then
        return false
    end
    local added = {}

    -- L1: the mower frame. Prepended: this mod's part runs first and the engine function
    -- runs after it with the same arguments (Utils.prependedFunction, as Farm Tablet's
    -- main.lua uses on Mission00.load).
    if not wrappers[startFn] then
        local w = Utils.prependedFunction(startFn, function(vehicle)
            CropStressModifier._mowerFrame = vehicle
            CropStressModifier._mowerCut = nil
        end)
        wrappers[w] = true
        Mower.onStartWorkAreaProcessing = w
        added[#added + 1] = "Mower.onStartWorkAreaProcessing"
    end
    if not wrappers[endFn] then
        local w = Utils.prependedFunction(endFn, function()
            CropStressModifier._mowerFrame = nil
            CropStressModifier._mowerCut = nil
        end)
        wrappers[w] = true
        Mower.onEndWorkAreaProcessing = w
        added[#added + 1] = "Mower.onEndWorkAreaProcessing"
    end

    -- L2: the cut.
    if not wrappers[cutFn] then
        local w = function(...)
            CropStressModifier._mowerCut = nil
            local fruitTypeIndex, xs, zs, xw, zw, xh, zh = ...
            -- #262 part-mowed field: read the cells before the cut, mark the cut ones after.
            local pre = nil
            if CropStressModifier._mowerFrame ~= nil and ForageLedger ~= nil then
                local okPre, made = pcall(ForageLedger.beforeCut, fruitTypeIndex, xs, zs, xw, zw, xh, zh)
                if okPre then pre = made end
            end
            local r = packValues(cutFn(...))
            if pre ~= nil then pcall(ForageLedger.afterCut, pre, r[1]) end
            pcall(noteMowerCut, fruitTypeIndex, r[1], xw, zw, xh, zh, pre)
            return unpack(r, 1, r.n)
        end
        wrappers[w] = true
        FSDensityMapUtil.updateMowerArea = w
        added[#added + 1] = "FSDensityMapUtil.updateMowerArea"
    end

    -- L3: the harvest multiplier of this mission. The engine's function is a class method
    -- (no instance field on the mission). This layer is an instance field, so it would hide
    -- a class wrap that another mod adds later. So, when there was no instance field, each
    -- call looks the class method up again (the instance field is taken off for that one
    -- lookup); a function that was already an instance field is called as it was found.
    if not wrappers[multFn] then
        local instanceFn = rawget(mission, "getHarvestScaleMultiplier")
        local w
        w = function(self, fruitTypeIndex, ...)
            local original = instanceFn
            if original == nil then
                -- Put back whatever the field holds now: this layer, or another mod's
                -- wrapper that was installed on top of it later.
                local current = rawget(self, "getHarvestScaleMultiplier")
                rawset(self, "getHarvestScaleMultiplier", nil)
                original = self.getHarvestScaleMultiplier
                rawset(self, "getHarvestScaleMultiplier", current)
            end
            local r = packValues(original(self, fruitTypeIndex, ...))
            local cut = CropStressModifier._mowerCut
            if cut ~= nil then
                CropStressModifier._mowerCut = nil
                if cut.fruit == fruitTypeIndex and type(r[1]) == "number" then
                    local ok, keep = pcall(mowerKeepForCut, cut)
                    if ok and type(keep) == "number" and keep < 1 then
                        r[1] = r[1] * keep
                    end
                end
            end
            return unpack(r, 1, r.n)
        end
        wrappers[w] = true
        mission.getHarvestScaleMultiplier = w
        added[#added + 1] = "getHarvestScaleMultiplier"
    end

    -- L4 (#262 part-mowed field): a mulcher also puts standing grass into the cut state.
    -- Marking only; a mulcher drops no litres. FSDensityMapUtil.updateMulcherArea(xs, zs,
    -- xw, zw, xh, zh) has no fruit argument (Mulcher.md:819): the fruit is read at the centre.
    local mulchFn = FSDensityMapUtil.updateMulcherArea
    if type(mulchFn) == "function" and not wrappers[mulchFn] then
        local w = function(...)
            local pre = nil
            if ForageLedger ~= nil then
                local xs, zs, xw, zw, xh, zh = ...
                local okPre, made = pcall(ForageLedger.beforeCut, nil, xs, zs, xw, zw, xh, zh)
                if okPre then pre = made end
            end
            local r = packValues(mulchFn(...))
            if pre ~= nil then pcall(ForageLedger.afterCut, pre, r[1]) end
            return unpack(r, 1, r.n)
        end
        wrappers[w] = true
        FSDensityMapUtil.updateMulcherArea = w
        added[#added + 1] = "FSDensityMapUtil.updateMulcherArea"
    end

    CropStressModifier._mowerHookMission = mission
    if #added > 0 then
        csLog("Mower drought-loss hook installed on " .. table.concat(added, ", "))
    end
    return true
end

function CropStressModifier:delete()
    self.isInitialized = false
    -- Note: the harvest hook patch cannot be uninstalled without storing the original.
    -- On mod reload, the whole game restarts so this is not a concern.
end

-- SCS-018 RW unwind: the harvest penalty is ours on every map. RealisticWeather
-- remains a read-only weather source; nothing here defers to RW's yield hook.
-- Kept callable as a no-op so any wiring site stays safe.
function CropStressModifier:setRWMode(active)
    self.rwModeActive = false
end

-- Set stress rate multiplier from settings
function CropStressModifier:setRateMultiplier(multiplier)
    self.rateMultiplier = multiplier or 1.0
end

-- Set external multiplier from FS25_RandomWorldEvents active events.
-- Layered on top of rateMultiplier; reset to 1.0 when no event is active.
function CropStressModifier:setRWEMultiplier(multiplier)
    self.rweMultiplier = multiplier or 1.0
end

-- Set maximum yield loss from settings
function CropStressModifier:setMaxYieldLoss(loss)
    self.maxYieldLoss = math.max(0.30, math.min(0.75, loss or CropStressModifier.MAX_YIELD_LOSS))
end

-- Override MAX_YIELD_LOSS for settings compatibility
function CropStressModifier:getMaxYieldLoss()
    return self.maxYieldLoss or CropStressModifier.MAX_YIELD_LOSS
end
