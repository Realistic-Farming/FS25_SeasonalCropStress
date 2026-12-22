--!load: src/CropStressModifier.lua
-- SCS-T1 CROP WINDOW NAMES. processFieldStress looks the crop up by
-- fruitType.name:lower(). FS25 names maize and soybean MAIZE and SOYBEAN, but the
-- table was keyed `corn` and `soybeans`, so the lookup returned nil and the two
-- biggest irrigated crops never took drought stress. RICELONGGRAIN had no entry.
--
-- Ground truth for the engine names: MoreRealistic_FS25 data/fruitTypes.xml
-- (MAIZE, SOYBEAN, RICELONGGRAIN) and FS25_CombineXP data/fruitTypes.xml
-- (maize, soybean, ricelonggrain).

local FTI = 7

local function fruitManager(name)
    return { getFruitTypeByIndex = function(_self, _i) return { name = name } end }
end

-- Part D: the hour reads part B's Tp and Ta for field 1 (1 mm wanted, none given).
local function newModifier()
    local mod = CropStressModifier.new({ debugMode = false,
        soilSystem = { fieldData = { [1] = { lastTp = 1.0, lastTa = 0.0 } } } })
    mod.isInitialized = true
    return mod
end

local function field(stage)
    return { fieldState = { fruitTypeIndex = FTI, growthState = stage } }
end

-- Run one in-window, dry hour for an engine fruit name. Returns the stress.
-- `stage` comes from the canonical window so the test does not hard-code it.
local function dryHour(engineName, canonicalKey)
    local window = CropStressModifier.CROP_WINDOWS[canonicalKey]
    if window == nil then return nil, "no CROP_WINDOWS." .. canonicalKey end
    g_fruitTypeManager = fruitManager(engineName)
    local mod = newModifier()
    local ok, err = pcall(mod.processFieldStress, mod, field(window.stages[1]), 1, 0.2)
    g_fruitTypeManager = nil
    if not ok then return nil, "error: " .. tostring(err) end
    return mod.fieldStress[1] or 0
end

-- =========================================================
-- 1. The engine names accrue stress (the bug)
-- =========================================================
do
    for _, case in ipairs({
        { "MAIZE",         "maize" },
        { "SOYBEAN",       "soybean" },
    }) do
        local s, why = dryHour(case[1], case[2])
        T.ok("T1." .. case[1] .. " NAMED: a dry hour in the window accrues stress",
             s ~= nil and s > 0, why or ("stress stayed " .. tostring(s)))
    end
    -- Part D: rice takes no part D loss (Ky 0, a paddy crop), but its engine name
    -- still finds its window.
    T.ok("T1.RICELONGGRAIN NAMED: the engine name finds the ricelonggrain window",
         CropStressModifier.getCropWindow("RICELONGGRAIN") == CropStressModifier.CROP_WINDOWS.ricelonggrain)
    local s = dryHour("RICELONGGRAIN", "ricelonggrain")
    T.eq("T1.RICELONGGRAIN NAMED: no part D loss (Ky 0)", s, 0)
end

-- Outside the window a dry field accrues nothing: the stage gate, not just the name.
do
    local w = CropStressModifier.CROP_WINDOWS.maize
    g_fruitTypeManager = fruitManager("MAIZE")
    for _, stage in ipairs({ w.stages[1] - 1, w.stages[#w.stages] + 1 }) do
        local mod = newModifier()
        mod:processFieldStress(field(stage), 1, 0.2)
        T.eq("T1.MAIZE stage " .. stage .. " (outside the window) accrues no stress", mod.fieldStress[1], nil)
    end
    g_fruitTypeManager = nil
end

-- =========================================================
-- 2. Legacy names keep working (maps or mods that really say CORN)
-- =========================================================
do
    for _, case in ipairs({ { "CORN", "maize" }, { "SOYBEANS", "soybean" } }) do
        local s, why = dryHour(case[1], case[2])
        T.ok("T1." .. case[1] .. " alias still accrues stress",
             s ~= nil and s > 0, why or ("stress stayed " .. tostring(s)))
    end
    -- An alias accrues exactly what the canonical name does: same window, not a copy.
    local a = dryHour("CORN", "maize")
    local b = dryHour("MAIZE", "maize")
    T.ok("T1.aliasEqualsCanonical", a ~= nil and b ~= nil and math.abs(a - b) < 1e-12,
         "CORN " .. tostring(a) .. " vs MAIZE " .. tostring(b))
end

-- =========================================================
-- 3. The resolver every reader shares
-- =========================================================
local get = CropStressModifier.getCropWindow
local inWin = CropStressModifier.isInCriticalWindow
T.ok("T1.resolverExists", type(get) == "function" and type(inWin) == "function",
     "getCropWindow / isInCriticalWindow missing")

if type(get) == "function" and type(inWin) == "function" then
    -- Case-insensitive: the engine gives MAIZE, the HUD's resolveCropName gives Maize.
    local w = CropStressModifier.CROP_WINDOWS.maize
    T.ok("T1.resolver.upper", get("MAIZE") == w, "MAIZE did not resolve")
    T.ok("T1.resolver.title", get("Maize") == w, "Maize did not resolve")
    T.ok("T1.resolver.alias", get("corn") == w, "corn did not resolve")
    T.eq("T1.resolver.nil", get(nil), nil)
    T.eq("T1.resolver.unknown", get("GRAPE"), nil)
    local okNum, numWin = pcall(get, 42)
    T.ok("T1.resolver.nonString", okNum and numWin == nil, "getCropWindow(42): " .. tostring(numWin))

    -- Every alias lands on a real window, and no alias shadows a canonical key
    -- (that would make the canonical entry unreachable).
    local aliases = CropStressModifier.CROP_WINDOW_ALIASES or {}
    local n = 0
    for alias, target in pairs(aliases) do
        n = n + 1
        T.ok("T1.alias." .. alias .. ".target", CropStressModifier.CROP_WINDOWS[target] ~= nil,
             alias .. " -> " .. tostring(target) .. " has no window")
        T.eq("T1.alias." .. alias .. ".noShadow", CropStressModifier.CROP_WINDOWS[alias], nil)
    end
    T.ok("T1.aliasesPresent", n >= 5, "expected 5 aliases, found " .. n)
    -- Same species under a mod's separate fruit type takes the base crop's window.
    for alias, target in pairs({ SILAGEMAIZE = "maize", winterWheat = "wheat", WINTERBARLEY = "barley" }) do
        T.ok("T1.alias." .. alias .. ".resolves", get(alias) == CropStressModifier.CROP_WINDOWS[target],
             alias .. " did not resolve to " .. target)
    end

    -- isInCriticalWindow: in, out, boundary, missing inputs.
    local first, last = w.stages[1], w.stages[#w.stages]
    T.eq("T1.inWindow.first", (inWin("MAIZE", first)), true)
    T.eq("T1.inWindow.last", (inWin("MAIZE", last)), true)
    T.eq("T1.inWindow.before", (inWin("MAIZE", first - 1)), false)
    T.eq("T1.inWindow.after", (inWin("MAIZE", last + 1)), false)
    T.eq("T1.inWindow.zero", (inWin("MAIZE", 0)), false)
    T.eq("T1.inWindow.nilStage", (inWin("MAIZE", nil)), false)
    T.eq("T1.inWindow.unknownCrop", (inWin("GRAPE", first)), false)
    T.eq("T1.inWindow.nilCrop", (inWin(nil, first)), false)
    local _, win = inWin("Soybean", CropStressModifier.CROP_WINDOWS.soybean.stages[1])
    T.ok("T1.inWindow.returnsWindow", win == CropStressModifier.CROP_WINDOWS.soybean,
         "second return should be the window")
end

-- =========================================================
-- 4. Unknown planted fruit: no stress, no crash, one log line per name
-- =========================================================
do
    local lines = {}
    local realPrint = print
    print = function(msg) lines[#lines + 1] = tostring(msg) end

    -- Own the state this block counts against, whatever ran before it.
    CropStressModifier._unknownFruitLogged.grape = nil
    CropStressModifier._unknownFruitLogged.olive = nil

    g_fruitTypeManager = fruitManager("GRAPE")
    local mod = newModifier()
    local okRun = true
    for _ = 1, 24 do
        okRun = pcall(mod.processFieldStress, mod, field(3), 1, 0.05) and okRun
    end
    -- A second modifier instance (a savegame reload in the same session) must not log again.
    local mod2 = newModifier()
    okRun = pcall(mod2.processFieldStress, mod2, field(3), 1, 0.05) and okRun
    g_fruitTypeManager = fruitManager("OLIVE")
    okRun = pcall(mod2.processFieldStress, mod2, field(3), 1, 0.05) and okRun

    -- A fruit type with no name must not throw.
    g_fruitTypeManager = { getFruitTypeByIndex = function() return {} end }
    local okNil, errNil = pcall(mod2.processFieldStress, mod2, field(3), 1, 0.05)
    g_fruitTypeManager = nil
    print = realPrint

    local grape, olive = 0, 0
    for _, l in ipairs(lines) do
        if l:find("GRAPE", 1, true) then grape = grape + 1 end
        if l:find("OLIVE", 1, true) then olive = olive + 1 end
    end
    T.ok("T1.unknown.noError", okRun, "processFieldStress threw on an unknown crop")
    T.eq("T1.unknown.noStress", mod.fieldStress[1], nil)
    T.eq("T1.unknown.GRAPE NAMED: logged exactly once across 25 hours and two instances", grape, 1)
    T.eq("T1.unknown.OLIVE logged once (per name, not one global flag)", olive, 1)
    T.ok("T1.unknown.nilName", okNil, "fruit type without a name threw: " .. tostring(errNil))

    -- Known crops never log the unknown line.
    lines = {}
    print = function(msg) lines[#lines + 1] = tostring(msg) end
    dryHour("MAIZE", "maize")
    print = realPrint
    local noisy = false
    for _, l in ipairs(lines) do if l:find("no stress window", 1, true) then noisy = true end end
    T.ok("T1.known.silent", not noisy, "a known crop logged the unknown-crop line")
end
