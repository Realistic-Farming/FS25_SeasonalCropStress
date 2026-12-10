--!load: src/CropStressModifier.lua
-- SCS-T2: drought stress per growth period, not per game hour.
--
-- THE BUG. Stress accrues per game hour, and a growth state lasts one period, which is
-- daysPerPeriod days. So the same drought on the same crop stage gave stress in
-- proportion to the month length: 1 day per month gave a tenth of 10 days per month.
-- THE FIX. The hourly increment is multiplied by DROUGHT_ANCHOR_DAYS (15) / daysPerPeriod,
-- read live from g_currentMission.environment each hour. One period at the same soil
-- moisture then gives the same stress at every month length: the stress that the per-hour
-- numbers give at 15 days per month. While growth is paused no drought stress builds.
-- There is no setting: the value is a calibration against FAO's yield response factor Ky
-- (section 7).
--
-- THE ENGINE, as found in game (FS25 1.25.1.0):
--   * environment.daysPerPeriod changes without a reload when a planned change applies at a
--     season start (TimeGuard #11 in-game test); so the scale reads it every hour.
--   * Growth rules apply at the end of a period; with GrowthMode.DAILY set at 3 days per
--     month, no crop changed state over a day inside a period, and the states moved at the
--     next period change (in game, 2026-12-03). So a stage is taken to last a period in
--     daily growth too. GrowthMode: SEASONAL=1 DAILY=2 DISABLED=3 (the same run).

local FTI = 7
g_fruitTypeManager = { getFruitTypeByIndex = function(_, _i) return { name = "WHEAT" } end }
local W = CropStressModifier.CROP_WINDOWS.wheat
local STAGE = W.stages[1]
-- 0.315: under wheat's 0.35 threshold and above the 0.30 drought band, so availability
-- stays 1 and the expected numbers stay simple.
local MILD = 0.315
local PER_HOUR = W.stressRatePerHour * ((W.criticalMoisture - MILD) / W.criticalMoisture)

local env = g_currentMission.environment
local A = CropStressModifier.DROUGHT_ANCHOR_DAYS
local function newMod()
    local m = CropStressModifier.new({ debugMode = false })
    m.isInitialized = true
    return m
end
local function field() return { fieldState = { fruitTypeIndex = FTI, growthState = STAGE } } end
local function hours(m, n, perTick)
    perTick = perTick or 1
    for _ = 1, n / perTick do m:processFieldStress(field(), 1, MILD, perTick) end
    return m.fieldStress[1] or 0
end
local function onePeriod(dpp)
    env.daysPerPeriod = dpp
    return hours(newMod(), dpp * 24)
end

-- =========================================================
-- 1. The constant
-- =========================================================
T.eq("T2.CONSTANT the anchor is 15 days per month", A, 15)

-- =========================================================
-- 2. The bug, and the fix: one period at the same moisture at every month length
-- =========================================================
local ref = onePeriod(15)
T.near("T2.REF one period at 15 days per month = 360 hours of the per-hour number", ref, PER_HOUR * 360, 1e-9)
for _, dpp in ipairs({ 1, 2, 3, 7, 10, 28 }) do
    T.near("T2.SEASON one period at " .. dpp .. " days per month gives the same stress as at 15", onePeriod(dpp), ref, 1e-9)
end
env.daysPerPeriod = 1
T.near("T2.SCALE at 1 day per month one day is 15 times the per-hour number", hours(newMod(), 24), PER_HOUR * 24 * 15, 1e-9)

-- The same below 30% moisture (a severe drought, where the availability factor divides).
do
    local function dry(dpp)
        env.daysPerPeriod = dpp
        local m = newMod()
        for _ = 1, dpp * 2 do m:processFieldStress(field(), 1, 0.25, 1) end
        return m.fieldStress[1] or 0
    end
    -- two hours per day of the period: the same share of the stage at every month length
    local want = W.stressRatePerHour * ((W.criticalMoisture - 0.25) / W.criticalMoisture) / (0.5 + 0.5 * 0.25 / 0.30) * 2 * A
    T.near("T2.SEVERE moisture 0.25 at 1 day per month", dry(1), want, 1e-9)
    T.near("T2.SEVERE moisture 0.25 at 28 days per month: the same", dry(28), want, 1e-9)
end

-- =========================================================
-- 3. A catch-up tick of N hours = N single hours
-- =========================================================
env.daysPerPeriod = 2
T.near("T2.CATCHUP one 12-hour tick = twelve 1-hour ticks", hours(newMod(), 12, 12), hours(newMod(), 12, 1), 1e-12)
env.daysPerPeriod = 1
T.near("T2.CATCHUP at 1 day per month a 72-hour tick charges one period (24 hours)", hours(newMod(), 72, 72), PER_HOUR * 24 * A, 1e-9)
env.daysPerPeriod = 3
T.near("T2.CATCHUP at 3 days per month a 168-hour tick charges 72 hours", hours(newMod(), 168, 168), PER_HOUR * 72 * 5, 1e-9)
env.daysPerPeriod = 28
T.near("T2.CATCHUP at 28 days per month a 168-hour tick charges all of it", hours(newMod(), 168, 168), PER_HOUR * 168 * A / 28, 1e-9)
env.daysPerPeriod = nil
T.near("T2.CATCHUP no month length: all the hours, unscaled", hours(newMod(), 48, 48), PER_HOUR * 48, 1e-12)

-- =========================================================
-- 4. daysPerPeriod is read every hour (a change applies from the next hour)
-- =========================================================
do
    env.daysPerPeriod = 1
    local m = newMod()
    local a = hours(m, 1)
    env.daysPerPeriod = 5
    local b = hours(m, 1) - a
    T.near("T2.LIVE at 1 day per month one hour adds 15 per-hour units", a, PER_HOUR * 15, 1e-12)
    T.near("T2.LIVE after the change to 5, one hour adds 3", b, PER_HOUR * 3, 1e-12)
end

-- =========================================================
-- 5. Missing or bad month length: scale 1 for that hour, no error
-- =========================================================
for _, bad in ipairs({ { "nil", nil }, { "0", 0 }, { "-3", -3 }, { "NaN", 0 / 0 }, { "a string", "x" } }) do
    env.daysPerPeriod = bad[2]
    local ok, s = pcall(function() return hours(newMod(), 1) end)
    T.ok("T2.BAD daysPerPeriod " .. bad[1] .. ": no error, the unscaled number", ok and math.abs(s - PER_HOUR) < 1e-12, tostring(s))
end
do
    local saved = g_currentMission.environment
    g_currentMission.environment = nil
    local ok, s = pcall(function() return hours(newMod(), 1) end)
    T.ok("T2.BAD no environment: no error, the unscaled number", ok and math.abs(s - PER_HOUR) < 1e-12, tostring(s))
    g_currentMission.environment = saved
end
env = g_currentMission.environment

-- =========================================================
-- 6. Growth paused: no drought stress; daily growth: as seasonal
-- =========================================================
do
    local savedGM, savedGS = GrowthMode, g_currentMission.growthSystem
    GrowthMode = { SEASONAL = 1, DAILY = 2, DISABLED = 3 }
    local mode = 3
    g_currentMission.growthSystem = { getGrowthMode = function() return mode end }
    env.daysPerPeriod = 3
    T.eq("T2.PAUSED growth disabled: no drought stress", hours(newMod(), 5), 0)
    local kept = newMod()
    kept.lastFruitTypeIndex[1] = FTI
    kept.fieldStress[1] = 0.4
    T.near("T2.PAUSED stress already built stays as it is while growth is disabled", hours(kept, 5), 0.4, 1e-12)
    mode = 2
    T.near("T2.DAILY daily growth: 15 / daysPerPeriod as in seasonal growth", hours(newMod(), 1), PER_HOUR * 5, 1e-12)
    mode = 1
    T.near("T2.SEASONAL seasonal growth: 15 / daysPerPeriod", hours(newMod(), 1), PER_HOUR * 5, 1e-12)
    g_currentMission.growthSystem = { getGrowthMode = function() error("engine error") end }
    T.near("T2.PAUSED a failing getGrowthMode is not treated as paused", hours(newMod(), 1), PER_HOUR * 5, 1e-12)
    GrowthMode, g_currentMission.growthSystem = savedGM, savedGS
end

-- =========================================================
-- 7. The size, in yield loss against FAO's Ky (FAO-56 Table 24, from FAO-33)
-- =========================================================
-- A deficit ratio of 0.1 through the whole base-game window of the #251 windows (periods
-- in the window: wheat 3, maize 2), at the default 30% cap. FAO: loss = Ky x deficit:
-- winter wheat 1.05 x 0.1 = 10.5%, maize 1.25 x 0.1 = 12.5%. The bar allows 1.5 points:
-- an anchor of 10 gives 6.5% and 8.6%, an anchor of 30 gives 19% and 26%.
do
    local function loss(crop, periods, dpp)
        g_fruitTypeManager = { getFruitTypeByIndex = function() return { name = crop:upper() } end }
        local w = CropStressModifier.CROP_WINDOWS[crop]
        local moisture = w.criticalMoisture * 0.9
        env.daysPerPeriod = dpp
        local m = newMod()
        local f = { fieldState = { fruitTypeIndex = FTI, growthState = w.stages[1] } }
        for _ = 1, periods * dpp * 24 do m:processFieldStress(f, 1, moisture, 1) end
        return (m.fieldStress[1] or 0) * CropStressModifier.MAX_YIELD_LOSS
    end
    for _, dpp in ipairs({ 1, 28 }) do
        T.near("T2.FAO wheat, mild drought through 3 periods at " .. dpp .. " days per month: about Ky 1.05", loss("wheat", 3, dpp), 1.05 * 0.1, 0.015)
        T.near("T2.FAO maize, mild drought through 2 periods at " .. dpp .. " days per month: about Ky 1.25", loss("maize", 2, dpp), 1.25 * 0.1, 0.015)
    end
end

env.daysPerPeriod = 1
