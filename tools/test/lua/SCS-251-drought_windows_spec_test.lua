--!load: src/utils/GrowthStageSpans.lua, src/CropStressModifier.lua
-- #251 (SCS-A1): the drought windows sit on stem extension to grain, seed or tuber fill.
--
-- GROUND TRUTH: the foliage state lists below are copied from the base game,
-- data/foliage/<crop>/<crop>.xml of FS25 1.25.1.0 (state number = 1-based order of
-- <foliageState>, FruitTypeDesc.loadFromFoliageXMLFile). The engine double answers
-- getGrowthStateByName from that list, as FruitTypeDesc does (nil for an unknown name; any
-- case: the engine keys nameToGrowthState by upper case, FruitTypeDesc.md:588, and the base
-- XMLs pass camelCase names to it, for example eatableStartGrowthState="greenMiddle").
-- Growth tables (period rules apply at the END of a period, base rice.xml comment):
--   wheat sown early autumn: 2 mid autumn, 3 late autumn..late winter, 4 early spring,
--   5 mid spring, 6 late spring, 7 early summer, 8 mid summer (ripe).
--   barley sown early autumn: 2, 3 (late autumn..late winter), 4, 6, 7, 8.
-- The old windows were numbers: wheat {3,4,5} put four winter periods in the window and
-- left out heading and grain fill; oat and sorghum {3,4,5} held the ripe state 5.
-- Rice is not changed (paddy water is the engine's own; see CROP_WINDOWS).

local STATES = {
    WHEAT     = { "invisible", "greenSmall", "greenSmall2", "greenMiddle", "greenMiddle2", "greenBig", "greenBig2", "harvestReady", "dead", "harvested" },
    BARLEY    = { "invisible", "greenSmall", "greenSmall2", "greenMiddle", "greenMiddle2", "greenBig", "greenBig2", "harvestReady", "dead", "harvested" },
    CANOLA    = { "invisible", "greenSmall", "greenSmall2", "greenSmall3", "greenMiddle", "greenMiddle2", "greenBig", "greenBig2", "harvestReady", "dead", "harvested" },
    SUNFLOWER = { "invisible", "greenSmall", "greenSmall2", "greenMiddle", "greenMiddle2", "greenBig", "greenBig2", "harvestReady", "dead", "harvested" },
    SOYBEAN   = { "invisible", "greenSmall", "greenMiddle", "greenMiddle2", "greenBig", "greenBig2", "harvestReady", "dead", "harvested" },
    OAT       = { "invisible", "greenSmall", "greenMiddle", "greenBig", "harvestReady", "dead", "harvested" },
    SORGHUM   = { "invisible", "greenSmall", "greenMiddle", "greenBig", "harvestReady", "dead", "harvested" },
    RICE      = { "greenSmall", "greenMiddle", "greenMiddle2", "greenBig", "harvestReady", "dead", "harvested" },
    POTATO    = { "invisible", "greenSmall", "greenSmall2", "greenMiddle", "greenBig", "harvestReady", "dead", "harvested", "cutHaulm" },
    MAIZE     = { "invisible", "greenSmall", "greenMiddle", "greenBig", "harvestReadyGreen", "harvestReadyGreen2", "harvestReady3", "dead", "harvestedGreen", "harvested" },
    -- A wheat-like mod crop (no base-game data): the wheat names.
    TRITICALE = { "invisible", "greenSmall", "greenSmall2", "greenMiddle", "greenMiddle2", "greenBig", "greenBig2", "harvestReady", "dead", "harvested" },
    -- A map crop whose foliage uses other names: the span cannot resolve.
    RYE       = { "invisible", "sprout", "tiller", "stem", "boot", "ear", "milk", "ripe", "dead", "harvested" },
}
-- The ripe (isHarvestReady) states in the base XMLs, by number.
local RIPE = { WHEAT = 8, BARLEY = 8, CANOLA = 9, SUNFLOWER = 8, SOYBEAN = 7, OAT = 5, SORGHUM = 5, POTATO = 6, MAIZE = 7 }

local NAMES, INDEX = {}, {}
local function desc(name, idx)
    local list = STATES[name]
    local d = { name = name, index = idx, calls = 0 }
    function d:getGrowthStateByName(n)
        self.calls = self.calls + 1
        if type(n) ~= "string" then return nil end
        for i, s in ipairs(list) do if s:upper() == n:upper() then return i end end
        return nil
    end
    return d
end
local idx = 0
for name in pairs(STATES) do
    idx = idx + 1
    local d = desc(name, idx)
    NAMES[name] = d; INDEX[idx] = d
end
local function installManager()
    g_fruitTypeManager = {
        getFruitTypeByIndex = function(_, i) return INDEX[i] end,
        getFruitTypeByName = function(_, n) if n == nil then return nil end return NAMES[n:upper()] end,
    }
end
installManager()

-- csLog writes through g_logManager when there is one: capture it there (print is the
-- bench's result channel and stays untouched).
local LOGS = {}
local savedLogManager = g_logManager
g_logManager = { devInfo = function(_, _tag, msg) LOGS[#LOGS + 1] = tostring(msg) end }
local function logsMatching(pat) local n = 0; for _, l in ipairs(LOGS) do if l:find(pat) then n = n + 1 end end; return n end

local function windowStates(name)
    local out = {}
    for s = 1, #STATES[name] do
        if CropStressModifier.isInCriticalWindow(name, s) then out[#out + 1] = s end
    end
    return "{" .. table.concat(out, ",") .. "}"
end

-- =========================================================
-- 1. Each crop's window on the base-game state list
-- =========================================================
CropStressModifier.resetWindowCache()
for _, case in ipairs({
    { "WHEAT",     "{5,6,7}", "greenMiddle2..greenBig2: stem extension, heading, grain fill" },
    { "BARLEY",    "{5,6,7}", "greenMiddle2..greenBig2 (base barley visits 6 and 7)" },
    { "CANOLA",    "{6,7,8}", "greenMiddle2..greenBig2: bolting, flowering, pod fill" },
    { "SUNFLOWER", "{5,6,7}", "greenMiddle2..greenBig2: bud, flowering, seed fill" },
    { "SOYBEAN",   "{4,5,6}", "greenMiddle2..greenBig2: flowering, pod and seed fill" },
    { "OAT",       "{3,4}",   "greenMiddle..greenBig: the ripe state 5 is out" },
    { "SORGHUM",   "{3,4}",   "greenMiddle..greenBig: the ripe state 5 is out" },
    { "POTATO",    "{4,5}",   "greenMiddle..greenBig: tuber initiation and bulking" },
    { "MAIZE",     "{4,5}",   "greenBig..harvestReadyGreen (unchanged)" },
    { "TRITICALE", "{5,6,7}", "a wheat-like mod crop resolves the wheat span" },
}) do
    T.eq("A1.WINDOW " .. case[1] .. " " .. case[3], windowStates(case[1]), case[2])
end

-- =========================================================
-- 2. No window holds a ripe state; winter wheat takes no stress in its winter state
-- =========================================================
for name, ripe in pairs(RIPE) do
    T.ok("A1.RIPE " .. name .. " ripe state " .. ripe .. " is outside the window",
        not CropStressModifier.isInCriticalWindow(name, ripe), "window " .. windowStates(name))
end
T.ok("A1.WINTER wheat state 3 (late autumn to late winter when sown early autumn) is outside",
    not CropStressModifier.isInCriticalWindow("WHEAT", 3))
T.ok("A1.WINTER barley state 3 is outside", not CropStressModifier.isInCriticalWindow("BARLEY", 3))
T.ok("A1.WINTER canola states 2 to 4 (autumn seedling) are outside",
    not CropStressModifier.isInCriticalWindow("CANOLA", 2) and not CropStressModifier.isInCriticalWindow("CANOLA", 3)
    and not CropStressModifier.isInCriticalWindow("CANOLA", 4))

-- =========================================================
-- 3. A growth table that skips states still meets the window (a span, not a list)
-- =========================================================
-- FS25_SalemSD_Beta3: barley visits 2, 4, 6, 8; canola visits 2, 5, 7, 9 (same names).
local function visitsWindow(name, visits)
    for _, s in ipairs(visits) do if CropStressModifier.isInCriticalWindow(name, s) then return s end end
    return nil
end
T.eq("A1.SKIP barley visiting 2,4,6,8 meets the window at 6", visitsWindow("BARLEY", { 2, 4, 6, 8 }), 6)
T.eq("A1.SKIP canola visiting 2,5,7,9 meets the window at 7", visitsWindow("CANOLA", { 2, 5, 7, 9 }), 7)
-- A list cannot follow a table that renumbers: a map barley with an extra early state puts
-- greenMiddle2..greenBig2 at 6..8. The numbers {5,6,7} would hold the wrong states.
do
    local saved, savedDesc = STATES.BARLEY, NAMES.BARLEY
    STATES.BARLEY = { "invisible", "seed", "greenSmall", "greenSmall2", "greenMiddle", "greenMiddle2", "greenBig", "greenBig2", "harvestReady", "dead" }
    NAMES.BARLEY = desc("BARLEY", savedDesc.index)
    CropStressModifier.resetWindowCache()
    T.eq("A1.SPAN barley on a renumbered table: {6,7,8}, not the numbers {5,6,7}", windowStates("BARLEY"), "{6,7,8}")
    T.ok("A1.SPAN its ripe state 9 is outside", not CropStressModifier.isInCriticalWindow("BARLEY", 9))
    STATES.BARLEY, NAMES.BARLEY = saved, savedDesc
    CropStressModifier.resetWindowCache()
end

-- =========================================================
-- 4. Names that do not resolve: the numeric fallback, logged once per fruit name
-- =========================================================
CropStressModifier.resetWindowCache()
LOGS = {}
local ryeWin = windowStates("RYE")
T.eq("A1.FALLBACK rye with other state names uses its numeric stages", ryeWin,
    "{" .. table.concat(CropStressModifier.CROP_WINDOWS.rye.stages, ",") .. "}")
windowStates("RYE")
T.eq("A1.FALLBACK one log line for rye, however often it is read", logsMatching("RYE"), 1)
-- No fruit type manager (the offline bench) or no getFruitTypeByName: the numbers.
CropStressModifier.resetWindowCache()
g_fruitTypeManager = nil
T.eq("A1.FALLBACK no fruit type manager: wheat uses its numeric stages", windowStates("WHEAT"),
    "{" .. table.concat(CropStressModifier.CROP_WINDOWS.wheat.stages, ",") .. "}")
installManager()
CropStressModifier.resetWindowCache()
T.eq("A1.FALLBACK the numeric stages equal the base-game span for wheat",
    table.concat(CropStressModifier.CROP_WINDOWS.wheat.stages, ","), "5,6,7")

-- =========================================================
-- 5. The span resolves per FRUIT name (an alias gets its own fruit type's numbers)
-- =========================================================
-- WINTERWHEAT is an alias of wheat. Its fruit type here has one extra early state, so
-- the same names sit one number later. A cache keyed by the window key would give it
-- wheat's numbers.
STATES.WINTERWHEAT = { "invisible", "seed", "greenSmall", "greenSmall2", "greenMiddle", "greenMiddle2", "greenBig", "greenBig2", "harvestReady" }
NAMES.WINTERWHEAT = desc("WINTERWHEAT", 99); INDEX[99] = NAMES.WINTERWHEAT
CropStressModifier.resetWindowCache()
windowStates("WHEAT")
T.eq("A1.ALIAS winterwheat resolves on its own fruit type: {6,7,8}", windowStates("WINTERWHEAT"), "{6,7,8}")

-- Any case: the HUD and the PDA pass display names ("Wheat"), the hour the engine's ("WHEAT").
T.eq("A1.CASE \"Wheat\" and \"wheat\" resolve like WHEAT", windowStates("WHEAT") .. windowStates("WHEAT"),
    (function() local a = {}; for st = 1, 10 do if CropStressModifier.isInCriticalWindow("Wheat", st) then a[#a + 1] = st end end
        local b = {}; for st = 1, 10 do if CropStressModifier.isInCriticalWindow("wheat", st) then b[#b + 1] = st end end
        return "{" .. table.concat(a, ",") .. "}{" .. table.concat(b, ",") .. "}" end)())
T.eq("A1.RICE rice is not changed by #251: {3,4,5}", table.concat(CropStressModifier.CROP_WINDOWS.rice.stages, ","), "3,4,5")
T.ok("A1.RICE rice has no span", CropStressModifier.CROP_WINDOWS.rice.span == nil)

-- =========================================================
-- 6. The cache: resolved once per name, cleared by initialize()
-- =========================================================
CropStressModifier.resetWindowCache()
NAMES.WHEAT.calls = 0
for _ = 1, 20 do CropStressModifier.isInCriticalWindow("WHEAT", 6) end
T.eq("A1.CACHE twenty reads resolve the two names once", NAMES.WHEAT.calls, 2)
local mod = CropStressModifier.new({ debugMode = false })
mod:initialize()
for _ = 1, 3 do CropStressModifier.isInCriticalWindow("WHEAT", 6) end
T.eq("A1.CACHE initialize() clears it (a new mission resolves again)", NAMES.WHEAT.calls, 4)

-- =========================================================
-- 7. The stress hour follows the window
-- =========================================================
-- Part D: a dry hour is one where part B's Ta falls short of Tp (here none of
-- the 1 mm of potential transpiration is delivered).
local function dryHour(name, stage)
    local d = NAMES[name]
    local m = CropStressModifier.new({ debugMode = false,
        soilSystem = { fieldData = { [1] = { lastTp = 1.0, lastTa = 0.0 } } } })
    m.isInitialized = true
    m:processFieldStress({ fieldState = { fruitTypeIndex = d.index, growthState = stage } }, 1, 0.1, 1)
    return m.fieldStress[1] or 0
end
T.ok("A1.HOUR wheat at heading (6) takes stress", dryHour("WHEAT", 6) > 0)
T.eq("A1.HOUR wheat in its winter state (3) takes none", dryHour("WHEAT", 3), 0)
T.ok("A1.HOUR canola at flowering (7) takes stress", dryHour("CANOLA", 7) > 0)
T.eq("A1.HOUR oat ripe (5) takes none", dryHour("OAT", 5), 0)

g_logManager = savedLogManager
