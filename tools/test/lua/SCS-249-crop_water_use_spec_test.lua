--!load: src/WaterBalance.lua, src/CropCoefficient.lua, src/SoilMoistureSystem.lua, src/WeatherIntegration.lua, src/CropStressModifier.lua
-- SCS-249 CROP WATER USE (FAO-56 basal crop coefficient, Kcb).
--
-- Before SCS-249 the transpiration share of each hour's water loss was a fixed
-- half with no crop or stage term. So a fallow field and a field of maize at full
-- cover lost the same water. SCS-249 multiplied the transpiration share by
-- Kcb(crop, growth state). Part B of the water model (#274) replaced the split
-- with FAO-56's dual form: transpiration Tp = Kcb x ET0 (published per field as
-- lastTp), soil evaporation Ke x ET0 with Kr. The rows below check Kcb through
-- Tp; soil evaporation is never scaled by the crop's condition (SCS-020).
--
-- The fruit descriptions below copy the foliage-state order of the FS25 foliage
-- XML files (data/foliage/<crop>/<crop>.xml) and the fields that
-- FruitTypeDesc:loadFromFoliageXMLFile sets from them: minHarvestingGrowthState
-- and maxHarvestingGrowthState from isHarvestReady, minPreparingGrowthState and
-- maxPreparingGrowthState from isPreparable (default -1).
--
--   maize:   1 invisible .. 4 greenBig, 5 harvestReadyGreen, 6 harvestReadyGreen2,
--            7 harvestReady3 (isHarvestReady), 8 dead, 9 harvestedGreen, 10 harvested
--   wheat:   1 invisible .. 7 greenBig2, 8 harvestReady, 9 dead, 10 harvested
--   potato:  1 invisible .. 5 greenBig, 6 harvestReady (isPreparable), 7 dead,
--            8 harvested, 9 cutHaulm (isHarvestReady)
--   spinach: 1 invisible .. 5 greenBigSecond, 6 harvestReady and 7 harvestReadySecond
--            (both isHarvestReady), 8 dead, 9-10 harvested
--   soybean: 1 invisible .. 6 greenBig2, 7 harvestReady, 8 dead, 9 harvested
--   sugarbeet: 1 invisible .. 7 greenBig2, 8 harvestReady (isPreparable), 9 dead,
--            10 harvested, 11 cutHaulm (isHarvestReady)
--   rice:    1 greenSmall .. 4 greenBig, 5 harvestReady, 6 dead, 7 harvested
-- (base-game data/foliage/<crop>/<crop>.xml)

local MAIZE  = { name = "MAIZE",  minHarvestingGrowthState = 7, maxHarvestingGrowthState = 7,
                 minPreparingGrowthState = -1, maxPreparingGrowthState = -1 }
local WHEAT  = { name = "WHEAT",  minHarvestingGrowthState = 8, maxHarvestingGrowthState = 8,
                 minPreparingGrowthState = -1, maxPreparingGrowthState = -1 }
local BARLEY = { name = "BARLEY", minHarvestingGrowthState = 8, maxHarvestingGrowthState = 8,
                 minPreparingGrowthState = -1, maxPreparingGrowthState = -1 }
local POTATO = { name = "POTATO", minHarvestingGrowthState = 9, maxHarvestingGrowthState = 9,
                 minPreparingGrowthState = 6, maxPreparingGrowthState = 6 }
local SPINACH = { name = "SPINACH", minHarvestingGrowthState = 6, maxHarvestingGrowthState = 7,
                  minPreparingGrowthState = -1, maxPreparingGrowthState = -1 }
local SOYBEAN = { name = "SOYBEAN", minHarvestingGrowthState = 7, maxHarvestingGrowthState = 7,
                  minPreparingGrowthState = -1, maxPreparingGrowthState = -1 }
local SUGARBEET = { name = "SUGARBEET", minHarvestingGrowthState = 11, maxHarvestingGrowthState = 11,
                    minPreparingGrowthState = 8, maxPreparingGrowthState = 8 }
local RICE    = { name = "RICE", minHarvestingGrowthState = 5, maxHarvestingGrowthState = 5,
                  minPreparingGrowthState = -1, maxPreparingGrowthState = -1 }
local GRASS  = { name = "GRASS",  minHarvestingGrowthState = 4, maxHarvestingGrowthState = 5,
                 minPreparingGrowthState = -1, maxPreparingGrowthState = -1 }

local POPLAR = { name = "POPLAR", minHarvestingGrowthState = 5, maxHarvestingGrowthState = 5,
                 minPreparingGrowthState = -1, maxPreparingGrowthState = -1 }
local FRUITS = { [1] = MAIZE, [2] = WHEAT, [3] = BARLEY, [4] = POTATO, [5] = GRASS, [6] = POPLAR }

-- Engine contract: getFruitTypeByIndex returns nil for an index it does not know.
g_fruitTypeManager = {
    getFruitTypeByIndex = function(_self, i) return FRUITS[i] end,
}
g_currentMission = { environment = {} }

local kcb = CropCoefficient.forState

-- =========================================================
-- 1. THE PROBLEM: a fallow field and full-cover maize lost the same water.
-- =========================================================
local function newSoil(fieldById)
    local m = { eventBus = { subscribe = function() end, publish = function() end },
                fieldById = fieldById }
    local s = SoilMoistureSystem.new(m)
    s._cellSize = 10
    s.isInitialized = true
    return s
end

-- SCS-273: the weather hands the hour its reference evapotranspiration in mm
-- (evapMult mm here) and its rain in mm. A loss below field capacity on loam
-- is 0.8 / 155 of the store per mm (BASE); demand has no soil multiplier.
local function weather(evapMult)
    return {
        getSpanReferenceEt = function() return evapMult end,
        getRainMm          = function() return 0 end,
    }
end

local BASE  = 0.8 / WaterBalance.SOILS.loamy.tawMm
local LOAM  = 1.0

-- One hour of drying for each field. Returns fieldId -> water lost.
local function oneHour(fieldStates, evapMult)
    local fieldById = {}
    for id, fs in pairs(fieldStates) do fieldById[id] = { fieldState = fs } end
    local s = newSoil(fieldById)
    for id in pairs(fieldStates) do
        s.fieldData[id] = { fieldId = id, moisture = 0.6, soilType = "loamy" }
    end
    s:hourlyUpdate(weather(evapMult or 1.0))
    local lost, tp = {}, {}
    for id in pairs(fieldStates) do
        lost[id] = 0.6 - s.fieldData[id].moisture
        tp[id] = s.fieldData[id].lastTp
    end
    return lost, s, tp
end

do
    local lost, s, tp = oneHour({
        [1] = { fruitTypeIndex = 0, growthState = 0 },   -- fallow (FruitType.UNKNOWN)
        [2] = { fruitTypeIndex = 1, growthState = 5 },   -- maize at silking, full cover
    })
    T.ok("bug.fallowAndMaizeDiffer: full-cover maize transpires, fallow does not",
         tp[2] > tp[1] + 1e-9, string.format("fallow Tp %.6f, maize Tp %.6f", tp[1], tp[2]))
    T.near("bug.fallowTranspiresNothing", tp[1], 0, 1e-12)
    T.near("bug.fallowWetSurfaceEvaporatesKcMax", lost[1], BASE * LOAM * 1.2, 1e-12)
    T.near("bug.maizeMidUsesKcb1.15", tp[2], 1.15, 1e-12)
end

-- Freshly sown maize (state 1) uses far less water than maize at full cover.
do
    local _, _, tp = oneHour({
        [1] = { fruitTypeIndex = 1, growthState = 1 },
        [2] = { fruitTypeIndex = 1, growthState = 4 },
    })
    T.near("bug.sownMaizeKcbIni", tp[1], 0.15, 1e-12)
    T.ok("bug.sownLessThanFullCover", tp[1] < tp[2])
end

-- =========================================================
-- 2. NO Kcb: factor 1.0 (Tp = ET0), as before.
-- =========================================================
do
    local old = 1.0   -- Tp at Kcb 1.0 for an ET0 of 1 mm
    local _, _, lost = oneHour({
        [1] = { fruitTypeIndex = 6, growthState = 3 },     -- a fruit the table does not list
        [2] = { fruitTypeIndex = 99, growthState = 3 },    -- index the engine does not know
        [3] = { fruitTypeIndex = nil, growthState = 3 },   -- unreadable index
        [4] = { fruitTypeIndex = 1, growthState = 0 },     -- crop with no growth state
    })
    T.near("keep.cropNotInTable", lost[1], old, 1e-12)
    T.near("keep.unknownIndex", lost[2], old, 1e-12)
    T.near("keep.nilIndex", lost[3], old, 1e-12)
    T.near("keep.zeroGrowthState", lost[4], old, 1e-12)
end

-- No field map, no field, or no field state: factor 1.0.
do
    local s = newSoil(nil)
    s.fieldData[1] = { fieldId = 1, moisture = 0.6, soilType = "loamy" }
    s:hourlyUpdate(weather(1.0))
    T.near("keep.noFieldMap", s.fieldData[1].lastTp, 1.0, 1e-12)

    s = newSoil({ [2] = { fieldState = { fruitTypeIndex = 0 } } })
    s.fieldData[1] = { fieldId = 1, moisture = 0.6, soilType = "loamy" }
    s:hourlyUpdate(weather(1.0))
    T.near("keep.fieldNotInMap", s.fieldData[1].lastTp, 1.0, 1e-12)

    T.eq("keep.noFieldState", CropCoefficient.forField({ [1] = {} }, 1), 1.0)
    -- FieldState.new() starts with isValid = false and fruitTypeIndex = 0
    -- (FruitType.UNKNOWN) until the engine reads the field. That default is not
    -- a fallow field.
    T.eq("keep.unreadFieldStateNotFallow", CropCoefficient.forField(
        { [1] = { fieldState = { isValid = false, fruitTypeIndex = 0, growthState = 0 } } }, 1), 1.0)
    T.eq("bug.readFallowIsZero", CropCoefficient.forField(
        { [1] = { fieldState = { isValid = true, fruitTypeIndex = 0, growthState = 0 } } }, 1), 0.0)
    T.eq("bug.readMaizeIsMid", CropCoefficient.forField(
        { [1] = { fieldState = { isValid = true, fruitTypeIndex = 1, growthState = 5 } } }, 1), 1.15)
    T.eq("keep.noFruitManager", (function()
        local saved = g_fruitTypeManager
        g_fruitTypeManager = nil
        local v = CropCoefficient.forField({ [1] = { fieldState = { fruitTypeIndex = 1, growthState = 4 } } }, 1)
        g_fruitTypeManager = saved
        return v
    end)(), 1.0)
end

-- A fruit manager that throws, or a description with no harvest state: 1.0, no error.
do
    local saved = g_fruitTypeManager
    g_fruitTypeManager = { getFruitTypeByIndex = function() error("engine error") end }
    local ok, v = pcall(CropCoefficient.forField,
        { [1] = { fieldState = { fruitTypeIndex = 1, growthState = 4 } } }, 1)
    T.ok("keep.throwingManagerNoError", ok, tostring(v))
    T.eq("keep.throwingManagerIsOne", v, 1.0)
    g_fruitTypeManager = saved

    T.eq("keep.noHarvestState", kcb("MAIZE", { minHarvestingGrowthState = 0 }, 4), 1.0)
    T.eq("keep.nilDesc", kcb("MAIZE", nil, 4), 1.0)
    T.eq("keep.nilName", kcb(nil, MAIZE, 4), 1.0)
end

-- =========================================================
-- 3. SOIL EVAPORATION IS NEVER SCALED BY THE CROP, and SCS-020 stays on top.
-- =========================================================
do
    -- Harvested maize stubble (state 10): Kcb 0. Only soil evaporation remains:
    -- on a wet surface Kc max x ET0 (FAO-56 eq. 71, 72).
    local lost, _, tp = oneHour({ [1] = { fruitTypeIndex = 1, growthState = 10 } }, 1.3)
    T.near("soil.stubbleTranspiresNothing", tp[1], 0, 1e-12)
    T.near("soil.stubbleWetSurfaceEvaporates", lost[1], BASE * 1.3 * LOAM * 1.2, 1e-12)
end

do
    -- SCS-020 growth feedback multiplies the transpiration Kcb x ET0.
    local fieldById = { [1] = { fieldState = { fruitTypeIndex = 1, growthState = 5 } } }
    local s = newSoil(fieldById)
    s._growthSummary = function() return { blockedFrac = 0.5, excellentFrac = 0 } end
    s.fieldData[1] = { fieldId = 1, moisture = 0.6, soilType = "loamy" }
    s:hourlyUpdate(weather(1.0))
    local growth = 1 - SoilMoistureSystem.BLOCKED_WEIGHT * 0.5
    T.near("soil.growthFeedbackOnTop", s.fieldData[1].lastTp, 1.15 * growth, 1e-12)
end

-- =========================================================
-- 4. THE FAO-56 CURVE over the FS25 growth states.
-- =========================================================
do
    -- Maize, ripe state 7: progress = (state - 1) / 6.
    T.eq("curve.maize1.ini", kcb("MAIZE", MAIZE, 1), 0.15)
    T.near("curve.maize2.earlyDevelopment", kcb("MAIZE", MAIZE, 2),
           0.15 + 1.00 * (1/6 - 0.15) / 0.25, 1e-12)
    T.near("curve.maize3.development", kcb("MAIZE", MAIZE, 3),
           0.15 + 1.00 * (2/6 - 0.15) / 0.25, 1e-12)
    T.eq("curve.maize4.mid", kcb("MAIZE", MAIZE, 4), 1.15)
    T.eq("curve.maize5.silkingMid", kcb("MAIZE", MAIZE, 5), 1.15)
    T.near("curve.maize6.lateFalls", kcb("MAIZE", MAIZE, 6),
           1.15 + (0.15 - 1.15) * (5/6 - 0.80) / 0.20, 1e-12)
    T.eq("curve.maize7.ripeFinish", kcb("MAIZE", MAIZE, 7), 0.15)
    T.eq("curve.maize8.deadZero", kcb("MAIZE", MAIZE, 8), 0.0)
    T.eq("curve.maize9.harvestedGreenZero", kcb("MAIZE", MAIZE, 9), 0.0)
    T.eq("curve.maize10.harvestedZero", kcb("MAIZE", MAIZE, 10), 0.0)
end

do
    -- Wheat stops pulling water as it ripens: late spring below mid, ripe at 0.15.
    local w7, w8 = kcb("WHEAT", WHEAT, 7), kcb("WHEAT", WHEAT, 8)
    T.ok("curve.wheat7.lateBelowMid", w7 < 1.10 and w7 > 0.15, tostring(w7))
    T.eq("curve.wheat8.ripe", w8, 0.15)
    T.eq("curve.wheat6.bootMid", kcb("WHEAT", WHEAT, 6), 1.10)
end

do
    -- A crop that skips states: base-game barley skips greenMiddle2 (5), going from
    -- 4 straight to 6. Each visited state gets its own value; state 6 is mid-season.
    local b2, b4, b6, b8 = kcb("BARLEY", BARLEY, 2), kcb("BARLEY", BARLEY, 4),
                           kcb("BARLEY", BARLEY, 6), kcb("BARLEY", BARLEY, 8)
    T.eq("curve.barley2.ini", b2, 0.15)
    -- State 4 is progress 3/7 = 0.43, past DEV_END (0.40): mid-season.
    T.eq("curve.barley4.pastDevelopment", b4, 1.10)
    T.near("curve.barley3.development", kcb("BARLEY", BARLEY, 3),
           0.15 + 0.95 * (2/7 - 0.15) / 0.25, 1e-12)
    T.eq("curve.barley6.flowerMid", b6, 1.10)
    T.eq("curve.barley8.ripe", b8, 0.15)
end

do
    -- Potato is ripe at the preparable state (6), which comes before dead (7),
    -- harvested (8) and the topped crop (9, harvest-ready).
    -- State 5 is progress 4/5 = 0.80, the last mid-season point.
    T.eq("curve.potato5.mid", kcb("POTATO", POTATO, 5), 1.10)
    T.eq("curve.potato6.preparableFinish", kcb("POTATO", POTATO, 6), 0.65)
    T.eq("curve.potato7.deadZero", kcb("POTATO", POTATO, 7), 0.0)
    T.eq("curve.potato8.harvestedZero", kcb("POTATO", POTATO, 8), 0.0)
    -- The topped crop has no canopy: 0, as for the dead and harvested states.
    T.eq("curve.potato9.toppedZero", kcb("POTATO", POTATO, 9), 0.0)
end

do
    -- Two harvest-ready states (spinach 6 and 7): the ripe state is the FIRST one,
    -- and both harvest-ready states give finish.
    T.near("curve.spinach2.development", kcb("SPINACH", SPINACH, 2),
           0.15 + (0.90 - 0.15) * (1/5 - 0.15) / 0.25, 1e-12)
    T.eq("curve.spinach5.mid", kcb("SPINACH", SPINACH, 5), 0.90)
    T.eq("curve.spinach6.firstRipe", kcb("SPINACH", SPINACH, 6), 0.85)
    T.eq("curve.spinach7.secondRipe", kcb("SPINACH", SPINACH, 7), 0.85)
    T.eq("curve.spinach8.deadZero", kcb("SPINACH", SPINACH, 8), 0.0)
end

do
    -- The late season falls toward FINISH, not toward ini. Soybean state 6 is
    -- progress 5/6: 1.10 + (0.30 - 1.10) * (5/6 - 0.80) / 0.20 = 0.9667.
    T.near("curve.soybean6.lateTowardFinish", kcb("SOYBEAN", SOYBEAN, 6),
           1.10 + (0.30 - 1.10) * (5/6 - 0.80) / 0.20, 1e-12)
    -- Sugar beet state 7 is progress 6/7: 1.15 + (0.50 - 1.15) * (6/7 - 0.80) / 0.20.
    T.near("curve.sugarbeet7.lateTowardFinish", kcb("SUGARBEET", SUGARBEET, 7),
           1.15 + (0.50 - 1.15) * (6/7 - 0.80) / 0.20, 1e-12)
    T.eq("curve.sugarbeet8.preparableFinish", kcb("SUGARBEET", SUGARBEET, 8), 0.50)
    T.eq("curve.sugarbeet11.toppedZero", kcb("SUGARBEET", SUGARBEET, 11), 0.0)
    -- Rice starts at the FAO-56 Table 17 rice value, Kcb ini 1.00.
    T.eq("curve.rice1.ini", kcb("RICE", RICE, 1), 1.00)
    T.eq("curve.rice5.ripe", kcb("RICE", RICE, 5), 0.55)
end

do
    -- Names: case-insensitive, aliases share the canonical row.
    T.eq("names.lower", kcb("maize", MAIZE, 4), 1.15)
    -- Names that some maps or mods use for separate fruit types of the same species.
    T.eq("names.silagemaize", kcb("SILAGEMAIZE", MAIZE, 4), 1.15)
    T.eq("names.winterWheat", kcb("winterWheat", WHEAT, 6), 1.10)
    T.eq("names.winterBarley", kcb("winterBarley", BARLEY, 8), 0.15)
    T.near("names.grassHasForageRow", kcb("GRASS", GRASS, 3), 0.90, 1e-12)   -- part B: Table 17 pasture
end

do
    -- No alias is also a table key (it would shadow the canonical row).
    for alias in pairs(CropCoefficient.ALIASES) do
        T.ok("table.aliasNotAKey." .. alias, CropCoefficient.TABLE[alias] == nil)
        T.ok("table.aliasTargetExists." .. alias,
             CropCoefficient.TABLE[CropCoefficient.ALIASES[alias]] ~= nil)
    end
    -- Every row stays inside the span of the Table 17 values used here. The
    -- forage rows of part B (#274) regrow after each cut and end high (Table 17
    -- hay rows: finish 1.05-1.10); they are checked in the part B tests.
    local FORAGE = { grass = true, alfalfa = true, clover = true }
    for name, row in pairs(CropCoefficient.TABLE) do
        if not FORAGE[name] then T.ok("table.inRange." .. name,
             row.ini >= 0.15 and row.ini <= 1.00 and row.mid >= 0.90 and row.mid <= 1.20
             and row.finish >= 0.15 and row.finish <= 0.85,
             string.format("%s ini %.2f mid %.2f finish %.2f", name, row.ini, row.mid, row.finish)) end
    end
end

-- =========================================================
-- 5. THE MOISTURE FORECAST uses the same crop water use.
-- =========================================================
do
    local function forecastFor(fieldById)
        g_currentMission = { environment = { cloudUpdater = { getCloudCoverage = function() return 0.0 end },
            currentPeriod = 4, currentDayInPeriod = 15, daysPerPeriod = 30, daylight = { latitude = 40.6 } } }
        local wi = setmetatable({}, { __index = WeatherIntegration })
        wi.manager = {
            soilSystem = { getMoisture = function() return 0.6 end,
                           fieldData = { [1] = { soilType = "loamy" } } },
            fieldById = fieldById,
        }
        wi.currentSeason = 1
        wi.isRaining = false
        wi.rainMmPerRealHour = 0.0
        local proj = wi:getMoistureForecast(1, 1)
        g_currentMission = { environment = {} }
        return proj[1]
    end
    -- Day 1 with no rain and a clear sky has no rain term (nearRainProb = 0).
    -- SCS-273: the reference evapotranspiration of 15 June on the summer mean
    -- window (17.0 / 26.1 C, no weather objects to read), x f for one game day at
    -- 30 days per period. Part B (#274): the day runs the hourly path's water use
    -- (FAO-56 dual form, the lower layer for maize), computed here the same way.
    local noMap  = forecastFor(nil)
    local fallow = forecastFor({ [1] = { fieldState = { isValid = true, fruitTypeIndex = 0, growthState = 0 } } })
    local maize  = forecastFor({ [1] = { fieldState = { isValid = true, fruitTypeIndex = 1, growthState = 5 } } })
    local unknown = forecastFor({ [1] = { fieldState = { isValid = true, fruitTypeIndex = 6, growthState = 3 } } })
    T.eq("forecast.noKcbKeepsDefault", unknown, noMap)
    local W = WaterBalance
    local soil = W.SOILS.loamy
    local f = W.timeFactor(30)
    local doy = W.dayOfYear(4, 15, 30, 12, 40.6)
    local et0 = W.hargreaves(17.0, 26.1, W.raDayMm(40.6, doy)) * f
    local function day(kcb, h, p, deep)
        local tp, ep, few = W.potentials(et0, kcb, h, 1, 1, false, false)
        local e = W.evaporateIntegrated(ep, 0, soil.rewMm, soil.tewMm, few)
        local limit = W.rootZoneLimit(soil, W.adjustedP(p, (tp + ep) / f), deep)
        local top0 = W.valueToMm(0.6, soil)
        local w = W.stepColumn(top0, { inMm = 0, e = e, tp = tp, limit = limit, lower = 0.75 * W.lowerTawMm(soil),
            deep = deep, soil = soil, realHours = 24 * f })
        return W.mmToValue(w, soil)
    end
    T.near("forecast.fallowEvaporatesOnly", fallow, day(0, 0, 0.55, false), 1e-9)
    T.near("forecast.maizeIsDualForm", maize, day(1.15, 2.0, 0.55, true), 1e-9)
end

-- =========================================================
-- LIVE READ (#256): Kcb follows the crop on the ground now.
-- =========================================================
-- In game the engine does not refresh field.fieldState on a player's own field: it
-- keeps the crop and the stage of the load (#256). Kcb must take the live read
-- (CropStressModifier.readFieldCrop), never the held state. The fake FieldState
-- reads a ground table at the point it gets; the held field.fieldState says
-- something else, and counts every read of it.
do
    local savedFS = FieldState
    local GROUND = {}
    local heldReads = 0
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
            heldReads = heldReads + 1
            if k == "isValid" then return true end
            if k == "fruitTypeIndex" then return heldFti end
            if k == "growthState" then return heldStage end
        end })
        return { posX = x, posZ = 0, fieldState = held }
    end

    -- Held: maize sown (state 1, Kcb ini 0.15). Ground: maize silking (5, Kcb mid 1.15).
    GROUND["10,0"] = { fti = 1, stage = 5 }
    T.eq("live.kcbFollowsGroundStage", CropCoefficient.forField({ [1] = liveField(10, 1, 1) }, 1), 1.15)
    -- Held: maize silking. Ground: no crop (harvested and cultivated).
    GROUND["20,0"] = { fti = 0, stage = 0 }
    T.eq("live.groundFallowIsZero", CropCoefficient.forField({ [1] = liveField(20, 1, 5) }, 1), 0.0)
    -- Held: no crop (the load). Ground: maize silking (sown and grown since).
    T.eq("live.groundCropAfterHeldFallow", CropCoefficient.forField({ [1] = liveField(10, 0, 0) }, 1), 1.15)
    -- A point that cannot be read (isValid false) keeps 1.0, never the held crop.
    T.eq("live.unreadablePointKeepsOne", CropCoefficient.forField({ [1] = liveField(99, 1, 5) }, 1), 1.0)

    -- The hourly loss follows the ground: held fallow, ground maize silking.
    local s = newSoil({ [1] = liveField(10, 0, 0), [2] = liveField(20, 1, 5) })
    s.fieldData[1] = { fieldId = 1, moisture = 0.6, soilType = "loamy" }
    s.fieldData[2] = { fieldId = 2, moisture = 0.6, soilType = "loamy" }
    s:hourlyUpdate(weather(1.0))
    T.near("live.hourGroundMaize", s.fieldData[1].lastTp, 1.15, 1e-12)
    T.near("live.hourGroundFallow", s.fieldData[2].lastTp, 0, 1e-12)
    T.ok("live.noHeldReads", heldReads == 0, heldReads .. " reads of the held field.fieldState")
    FieldState = savedFS
end
