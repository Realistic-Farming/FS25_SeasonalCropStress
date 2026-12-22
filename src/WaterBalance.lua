-- ============================================================
-- WaterBalance.lua
-- SCS-273 FIELD WATER IN MILLIMETRES (part A of the water model, #261).
--
-- Pure maths, no engine reads except where a function says so. The field
-- water store keeps its 0..1 value; this module defines what the value holds:
--   0   = wilting point (no plant-available water)
--   0.8 = field capacity (TAW, the root zone's plant-available water)
--   1.0 = saturation (TAW plus the water above field capacity)
-- Between the points the value is linear in millimetres of water.
--
-- Rain, irrigation and crop water use are millimetres of water. Crop water use
-- is FAO-56 reference evapotranspiration (Hargreaves, eq. 52, from the day's
-- temperature window) times the dual crop coefficient (part B, #274: Kcb with
-- Ks for transpiration, Ke with Kr for soil evaporation). Every flow of
-- the hourly path is multiplied by f = (365.25 / 12) / daysPerPeriod, so one
-- game month moves one real month of water at every month length.
--
-- Sources (read 2026-12-10): FAO Irrigation and Drainage Paper 56 (Allen et al.
-- 1998): Table 19 (soil water, https://www.fao.org/4/x0490e/x0490e0c.htm),
-- eq. 21 and 28 (extraterrestrial radiation), eq. 52 (Hargreaves, units mm per
-- day for ET0 and Ra), eq. 53 (hourly Penman-Monteith,
-- https://www.fao.org/4/x0490e/x0490e07.htm and x0490e08.htm). FAO Training
-- Manual 5, Irrigation Water Management: Irrigation Methods, Annex 2 Table 7
-- (basic infiltration, https://www.fao.org/4/s8684e/s8684e0a.htm). Porosity by
-- texture (0.437 loamy sand, 0.463 loam, 0.475 clay): Rawls et al. as listed in
-- the TxDOT Hydraulic Design Manual table 4-27 (a secondary source that cites
-- Rawls et al. 1993); the Rawls 1982 paper itself was not read.
-- Part B (#274): eq. 69-77 (dual Kc, Kr), eq. 82-84 and Table 22 (Ks, p), read
-- in the FAO-56 chapters 7 and 8 (see the notes at each constant).
-- ============================================================

WaterBalance = WaterBalance or {}

-- Published value at field capacity.
WaterBalance.FC_VALUE = 0.8

-- Days in one real month. One game period stands for one real month.
WaterBalance.DAYS_PER_REAL_MONTH = 365.25 / 12

-- Rain per real hour at rain scale 1.0, in mm. A calibration constant, not a
-- measured one: chosen so that the base-map weather table (rain slots by season
-- and their rain scales) gives about Peoria's March to November total of 809 mm
-- of rain and snow water (ERA5 1991-2020, Open-Meteo archive, 40.69 N 89.59 W,
-- precipitation_sum, read 2026-12-10: 809.5 mm). Decision A-1.
WaterBalance.RAIN_MM_PER_REAL_HOUR = 2.3

-- Reference evapotranspiration is multiplied by this in an hour with rain.
-- No source: kept from the drying model it replaces. (ERA5 for Peoria shows that
-- days with 5 mm or more of rain have about two thirds of the ET0 of dry days,
-- so a rain HOUR at 0.1 is a stronger cut than the data; the hourly rain share
-- in the game is small, so the effect on the totals is small.)
WaterBalance.RAIN_HOUR_ET_FACTOR = 0.1

-- Root zone of the published store, in metres (decision A-2: one 1.0 m store
-- per field in part A).
WaterBalance.ROOT_ZONE_M = 1.0

-- Soil water by the mod's three soil classes (loamy sand, loam, clay), for a
-- 1.0 m root zone:
--   tawMm          plant-available water, FAO-56 Table 19 midpoints
--   aboveFcMm      porosity minus field capacity: porosity as above, field
--                  capacity the midpoint of the FAO-56 Table 19 range (0.15,
--                  0.25, 0.36 m3/m3). No measured source for the water above
--                  field capacity itself; it only sets how the value 0.8..1.0
--                  maps to mm.
--   drainTauHours  water above field capacity drains with this time constant.
--                  No source for the numbers: FAO-56 defines field capacity as
--                  the water held 1 to 3 days after wetting, and 6 / 12 / 24
--                  hours (sandy / loam / clay) leave 1.8 % / 0.25 % / 5 % of the
--                  excess after 1 / 3 / 3 days. A stand-in for Darcy flow.
--   infiltrationMmPerHour  basic infiltration, FAO Training Manual 5 Table 7:
--                  sand under 30, sandy loam 20-30, loam 10-20, clay 1-5 mm/h.
--                  Loam 15 and clay 3 are the range midpoints; loamy sand 25
--                  is a choice inside the sand to sandy loam ranges (absorption cap
--                  of controlled irrigation water)
--   rewMm, tewMm   readily and totally evaporable water of the 0.10 m surface
--                  layer (part B), FAO-56 Table 19 midpoints (loamy sand 4-8 /
--                  9-14, loam 8-10 / 16-22, clay 8-12 / 22-29 mm)
WaterBalance.SOILS = {
    sandy = { tawMm =  90, aboveFcMm = 287, drainTauHours =  6, infiltrationMmPerHour = 25, rewMm =  6, tewMm = 11.5 },
    loamy = { tawMm = 155, aboveFcMm = 213, drainTauHours = 12, infiltrationMmPerHour = 15, rewMm =  9, tewMm = 19.0 },
    clay  = { tawMm = 160, aboveFcMm = 115, drainTauHours = 24, infiltrationMmPerHour =  3, rewMm = 10, tewMm = 25.5 },
}

-- Part B (#274): the lower layer under the top 1.0 m, in metres. Its
-- plant-available water is the soil's TAW per metre x this depth. Only the
-- crops whose FAO-56 Table 22 root depth reaches 1.3 m or more draw from it.
WaterBalance.LOWER_LAYER_M = 0.5

-- FAO-56 eq. 72 and 76: Kc max at the standard climate (u2 2 m/s, RHmin 45 %),
-- Kc min of a dry bare soil, and the wetted share fw (Table 20: rain and
-- sprinklers wet the whole surface).
WaterBalance.KC_MAX_BASE = 1.2
WaterBalance.KC_MIN = 0.15
WaterBalance.FW = 1.0

-- FAO-56 Table 22 note: p is given for ETc 5 mm per day.
WaterBalance.P_REFERENCE_ETC = 5.0

-- getEvaporativeDemand's 1.0 (CropStressManager): reference evapotranspiration
-- of a clear midsummer day on the base maps (15 June, 17/26 C, 40.6 N: 4.63 mm).
WaterBalance.DEMAND_REFERENCE_MM_PER_DAY = 4.63

-- Day windows (min, max C) of the base-map weather table, time-weighted by
-- season (spring, summer, autumn, winter). Used only when the live window and
-- the 24-hour reads are both missing and the map's own table is unreadable.
WaterBalance.SEASON_WINDOWS = {
    [0] = { 9.5, 14.8 }, [1] = { 17.0, 26.1 }, [2] = { 9.4, 19.7 }, [3] = { -7.6, 5.5 },
}

-- Days before the first of each month (non-leap year), for the day of year.
local DAYS_BEFORE = { 0, 31, 59, 90, 120, 151, 181, 212, 243, 273, 304, 334 }

--- The soil parameters for a soil class; an unknown class reads loam.
function WaterBalance.soil(soilType)
    return WaterBalance.SOILS[soilType] or WaterBalance.SOILS.loamy
end

-- ============================================================
-- VALUE <-> MILLIMETRES
-- ============================================================

--- Water above wilting point, in mm, for a published value.
function WaterBalance.valueToMm(value, soil)
    soil = soil or WaterBalance.SOILS.loamy
    local v = math.max(0.0, math.min(1.0, value or 0))
    local fc = WaterBalance.FC_VALUE
    if v <= fc then
        return v / fc * soil.tawMm
    end
    return soil.tawMm + (v - fc) / (1 - fc) * soil.aboveFcMm
end

--- The published value for a water amount in mm (clamped to 0..1).
function WaterBalance.mmToValue(mm, soil)
    soil = soil or WaterBalance.SOILS.loamy
    local w = mm or 0
    local fc = WaterBalance.FC_VALUE
    if w <= 0 then return 0.0 end
    if w <= soil.tawMm then
        return fc * w / soil.tawMm
    end
    local v = fc + (1 - fc) * (w - soil.tawMm) / soil.aboveFcMm
    if v > 1.0 then v = 1.0 end
    return v
end

--- Add (or with a negative amount take) mm of water to a published value.
--- Below wilting point the store is empty; above saturation the water runs
--- off. Returns the new value and the mm that actually moved.
function WaterBalance.addMm(value, mm, soil)
    soil = soil or WaterBalance.SOILS.loamy
    local before = WaterBalance.valueToMm(value, soil)
    local cap = soil.tawMm + soil.aboveFcMm
    local after = math.max(0.0, math.min(cap, before + (mm or 0)))
    return WaterBalance.mmToValue(after, soil), after - before
end

-- ============================================================
-- TIME
-- ============================================================

--- f: how many real hours one game hour stands for. A game period is a real
--- month, so f = (365.25 / 12) / daysPerPeriod. An invalid count reads the
--- engine default of 1 day per period.
function WaterBalance.timeFactor(daysPerPeriod)
    local dpp = tonumber(daysPerPeriod)
    if dpp == nil or dpp ~= dpp or dpp < 1 then dpp = 1 end
    return WaterBalance.DAYS_PER_REAL_MONTH / dpp
end

--- f from the live environment (read each hour, so a changed month length
--- takes effect at once).
function WaterBalance.currentTimeFactor()
    local env = g_currentMission ~= nil and g_currentMission.environment or nil
    return WaterBalance.timeFactor(env ~= nil and env.daysPerPeriod or nil)
end

--- The calendar month (1..12) of a game period. Period 1 is March in the
--- north and September in the south (latitude below 0).
function WaterBalance.monthOfPeriod(period, latitude)
    local p = math.floor(tonumber(period) or 1)
    if p < 1 or p > 12 then p = ((p - 1) % 12) + 1 end
    local offset = 2
    if type(latitude) == "number" and latitude < 0 then offset = 8 end
    return ((p - 1 + offset) % 12) + 1
end

--- Day of the year (1..365) for a game hour: the period's month, then the
--- share of the period that has passed at the middle of the hour, stretched to
--- a real month. dayInPeriod is 1-based, hour is 0..23.
function WaterBalance.dayOfYear(period, dayInPeriod, daysPerPeriod, hour, latitude)
    local month = WaterBalance.monthOfPeriod(period, latitude)
    local dpp = tonumber(daysPerPeriod) or 1
    if dpp < 1 then dpp = 1 end
    local dip = math.max(1, math.floor(tonumber(dayInPeriod) or 1))
    local h = tonumber(hour) or 12
    local share = ((dip - 1) + (h + 0.5) / 24) / dpp
    return DAYS_BEFORE[month] + math.floor(share * WaterBalance.DAYS_PER_REAL_MONTH) + 1
end

-- ============================================================
-- EXTRATERRESTRIAL RADIATION (FAO-56 eq. 21-25, 28-31), in mm of water
-- (MJ m-2 x 0.408). The sun is at its highest at 12:00 game time.
-- ============================================================
local GSC = 0.0820   -- solar constant, MJ m-2 min-1
local MJ_TO_MM = 0.408

local function solar(latDeg, doy)
    local phi = math.rad(latDeg)
    local dr = 1 + 0.033 * math.cos(2 * math.pi * doy / 365)
    local dec = 0.409 * math.sin(2 * math.pi * doy / 365 - 1.39)
    local x = -math.tan(phi) * math.tan(dec)
    if x > 1 then x = 1 elseif x < -1 then x = -1 end
    return phi, dr, dec, math.acos(x)
end

--- Eq. 21: extraterrestrial radiation over a whole day, mm.
function WaterBalance.raDayMm(latDeg, doy)
    local phi, dr, dec, ws = solar(latDeg, doy)
    local ra = (24 * 60 / math.pi) * GSC * dr * (ws * math.sin(phi) * math.sin(dec)
        + math.cos(phi) * math.cos(dec) * math.sin(ws))
    return math.max(0.0, MJ_TO_MM * ra)
end

--- Eq. 28: extraterrestrial radiation from hour h1 to hour h2 (solar time,
--- h1 < h2, within one day), clipped to sunrise and sunset, mm.
function WaterBalance.raMm(latDeg, doy, h1, h2)
    local phi, dr, dec, ws = solar(latDeg, doy)
    local w1 = math.pi / 12 * (h1 - 12)
    local w2 = math.pi / 12 * (h2 - 12)
    if w1 < -ws then w1 = -ws end
    if w2 > ws then w2 = ws end
    if w1 >= w2 then return 0.0 end
    local ra = (12 * 60 / math.pi) * GSC * dr * ((w2 - w1) * math.sin(phi) * math.sin(dec)
        + math.cos(phi) * math.cos(dec) * (math.sin(w2) - math.sin(w1)))
    return math.max(0.0, MJ_TO_MM * ra)
end

-- ============================================================
-- REFERENCE EVAPOTRANSPIRATION
-- ============================================================

--- Eq. 52, Hargreaves, for a radiation amount in mm.
function WaterBalance.hargreaves(tMin, tMax, raMm)
    local spread = math.max(0.0, tMax - tMin)
    local et = 0.0023 * ((tMin + tMax) / 2 + 17.8) * math.sqrt(spread) * raMm
    return math.max(0.0, et)
end

local function satVapour(t)
    return 0.6108 * math.exp(17.27 * t / (t + 237.3))
end

--- Eq. 53, hourly Penman-Monteith (mm per hour). Net radiation from eq. 50
--- (Rs = 0.16 sqrt(Tmax - Tmin) Ra), eq. 38 and the hourly form of eq. 39;
--- inputs.rnMjPerHour, when given, replaces the computed net radiation.
--- rhMean is relative humidity (0..1 or 0..100), windU2 the wind at 2 m (m/s).
function WaterBalance.penmanMonteithHour(inputs)
    local t = (inputs.tMin + inputs.tMax) / 2
    local rh = inputs.rhMean
    if rh > 1 then rh = rh / 100 end
    local u2 = math.max(0.0, inputs.windU2)
    local es = satVapour(t)
    local ea = es * math.max(0.0, math.min(1.0, rh))
    local delta = 4098 * es / ((t + 237.3) ^ 2)
    local pressure = 101.3 * ((293 - 0.0065 * (inputs.elevation or 0)) / 293) ^ 5.26
    local gamma = 0.665e-3 * pressure
    local rn = inputs.rnMjPerHour
    if rn == nil then
        local raMj = WaterBalance.raMm(inputs.latitude, inputs.dayOfYear, inputs.hour, inputs.hour + 1) / MJ_TO_MM
        local ratio = math.max(0.25, math.min(1.0, 0.16 * math.sqrt(math.max(0, inputs.tMax - inputs.tMin)) / 0.75))
        local rs = ratio * 0.75 * raMj
        local rnl = 2.043e-10 * (t + 273.16) ^ 4 * (0.34 - 0.14 * math.sqrt(ea)) * (1.35 * ratio - 0.35)
        rn = 0.77 * rs - rnl
    end
    local g = (rn > 0) and 0.1 * rn or 0.5 * rn
    local et = (0.408 * delta * (rn - g) + gamma * (37 / (t + 273)) * u2 * (es - ea))
        / (delta + gamma * (1 + 0.34 * u2))
    return math.max(0.0, et)
end

--- THE DEMAND INPUT. Reference evapotranspiration over the real hour
--- [hour, hour + 1) of a day, in mm. inputs:
---   { tMin, tMax, latitude, dayOfYear, hour, isRaining, rhMean, windU2 }
--- With rhMean and windU2 nil it is Hargreaves on the hour's radiation (eq. 28;
--- the 24 hours sum to eq. 52 on eq. 21). With both set it is hourly
--- Penman-Monteith (eq. 53). In an hour with rain it is x 0.1.
function WaterBalance.referenceEt(inputs)
    local et
    if inputs.rhMean ~= nil and inputs.windU2 ~= nil then
        et = WaterBalance.penmanMonteithHour(inputs)
    else
        local ra = WaterBalance.raMm(inputs.latitude, inputs.dayOfYear, inputs.hour, inputs.hour + 1)
        et = WaterBalance.hargreaves(inputs.tMin, inputs.tMax, ra)
    end
    if inputs.isRaining then
        et = et * WaterBalance.RAIN_HOUR_ET_FACTOR
    end
    return et
end

--- Reference evapotranspiration over the span one SCS tick stands for, in mm.
--- The tick that fires at the start of game hour `hour` covers the `hours`
--- game hours before it. Each game hour stands for f real hours of the same
--- hour of day, so a 9-hour sleep from 22:00 gets the sunrise hours only.
--- args: { tMin, tMax, latitude, period, dayInPeriod, daysPerPeriod, hour,
---         hours, f, wetHours, rhMean, windU2 }
--- wetHours of the span are rain hours (x 0.1); they are taken as the last
--- hours of the span, where the held weather reading belongs.
function WaterBalance.spanReferenceEt(args)
    local hours = math.max(1, math.floor(args.hours or 1))
    local dpp = math.max(1, math.floor(tonumber(args.daysPerPeriod) or 1))
    local f = args.f or WaterBalance.timeFactor(dpp)
    local wet = math.max(0, math.min(hours, args.wetHours or 0))
    -- Game day index within the year (0-based) of today.
    local today = ((math.floor(args.period or 1) - 1) * dpp + (math.floor(args.dayInPeriod or 1) - 1))
    local yearDays = 12 * dpp
    local endHour = math.floor(args.hour or 0)
    local total = 0.0
    for j = 1, hours do
        -- Game hour j of the span, counted back from the tick hour.
        local back = hours - j + 1
        local rel = endHour - back                -- hours relative to today's 00:00
        local dayOffset = math.floor(rel / 24)
        local hourOfDay = rel - dayOffset * 24
        local g = (today + dayOffset) % yearDays
        local period = math.floor(g / dpp) + 1
        local dip = (g % dpp) + 1
        local doy = WaterBalance.dayOfYear(period, dip, dpp, hourOfDay, args.latitude)
        local et = WaterBalance.referenceEt({
            tMin = args.tMin, tMax = args.tMax, latitude = args.latitude,
            dayOfYear = doy, hour = hourOfDay, isRaining = (hours - j) < wet,
            rhMean = args.rhMean, windU2 = args.windU2,
        })
        total = total + et * f
    end
    return total
end

-- ============================================================
-- RAIN AND DRAINAGE
-- ============================================================

--- Rain in mm over `wetHours` game hours. Hail and snow hours bring none.
function WaterBalance.rainMm(rainScale, isRaining, hailScale, snowScale, wetHours, f)
    if not isRaining then return 0.0 end
    if type(rainScale) ~= "number" or rainScale <= 0 then return 0.0 end
    if type(hailScale) == "number" and hailScale > 0 then return 0.0 end
    if type(snowScale) == "number" and snowScale > 0 then return 0.0 end
    return WaterBalance.RAIN_MM_PER_REAL_HOUR * rainScale * (f or 1) * math.max(0, wetHours or 0)
end

--- The share of water above field capacity that drains over `realHours`.
function WaterBalance.drainFraction(soil, realHours)
    soil = soil or WaterBalance.SOILS.loamy
    return 1 - math.exp(-math.max(0, realHours or 0) / soil.drainTauHours)
end

--- One tick of the store, in mm, in the model's order: water in, crop demand
--- out (never below wilting point), drainage of the water above field
--- capacity, runoff above saturation. Returns the new water and the parts.
function WaterBalance.stepMm(waterMm, inMm, demandMm, soil, realHours)
    soil = soil or WaterBalance.SOILS.loamy
    local w = math.max(0.0, (waterMm or 0) + math.max(0, inMm or 0))
    local et = math.min(w, math.max(0, demandMm or 0))
    w = w - et
    local drain = 0.0
    if w > soil.tawMm then
        drain = (w - soil.tawMm) * WaterBalance.drainFraction(soil, realHours)
        w = w - drain
    end
    local runoff = 0.0
    local cap = soil.tawMm + soil.aboveFcMm
    if w > cap then
        runoff = w - cap
        w = cap
    end
    return w, { et = et, drain = drain, runoff = runoff }
end

--- One tick of a published value: the same as stepMm, on the 0..1 scale.
function WaterBalance.stepValue(value, inMm, demandMm, soil, realHours)
    local w, parts = WaterBalance.stepMm(WaterBalance.valueToMm(value, soil), inMm, demandMm, soil, realHours)
    return WaterBalance.mmToValue(w, soil), parts, w
end

-- ============================================================
-- CROP WATER USE (part B, #274): FAO-56 dual crop coefficient with Ks and Kr
-- Transpiration Tp = Kcb x ET0 (x the SCS-020 growth feedback), reduced by Ks
-- (eq. 84) on the crop's root zone; soil evaporation Ep = Ke x ET0 (eq. 71),
-- reduced by Kr (eq. 74) from the 0.10 m surface layer. Both reductions are
-- integrated over the tick, so a long tick takes the same water as many short
-- ones when no water arrives.
-- ============================================================

--- Plant-available water of the lower layer for a soil, mm.
function WaterBalance.lowerTawMm(soil)
    soil = soil or WaterBalance.SOILS.loamy
    return soil.tawMm * WaterBalance.LOWER_LAYER_M / WaterBalance.ROOT_ZONE_M
end

--- FAO-56 eq. 72 (Kc max), eq. 76 (fc, cover) and few = min(1 - fc, fw).
--- `inputs` is the referenceEt input table; wind and humidity are not read yet,
--- so Kc max is eq. 72 at the standard climate: max(1.2, Kcb + 0.05).
--- Kcb at or below Kc min (bare, sown, harvested, dead) has no cover: fc 0.
---@return number kcMax, number fc, number few
function WaterBalance.dualCoefficients(kcb, h, inputs)
    kcb = (type(kcb) == "number" and kcb == kcb) and math.max(0, kcb) or 0
    h = (type(h) == "number" and h == h) and math.max(0, h) or 0
    local kcMax = math.max(WaterBalance.KC_MAX_BASE, kcb + 0.05)
    local kcMin = WaterBalance.KC_MIN
    local fc = 0.0
    if kcb > kcMin then
        fc = ((kcb - kcMin) / (kcMax - kcMin)) ^ (1 + 0.5 * h)
        if fc > 0.99 then fc = 0.99 end
    end
    local few = math.min(1 - fc, WaterBalance.FW)
    return kcMax, fc, few
end

--- The tick's potential transpiration and soil evaporation, mm.
--- growth = the SCS-020 feedback (scales Tp only); evapMod = Soil Fertilizer's
--- organic-matter modifier (scales Ep only). Snow cover or frozen ground: 0, 0.
---@return number tp, number ep, number few
function WaterBalance.potentials(et0Mm, kcb, h, growth, evapMod, covered, frozen, inputs)
    local kcMax, _, few = WaterBalance.dualCoefficients(kcb, h, inputs)
    if covered or frozen then return 0.0, 0.0, few end
    local et0 = math.max(0, et0Mm or 0)
    local k = (type(kcb) == "number" and kcb == kcb) and math.max(0, kcb) or 0
    local tp = et0 * k * (growth or 1.0)
    local ep = et0 * math.min(kcMax - k, few * kcMax) * (evapMod or 1.0)
    return math.max(0, tp), math.max(0, ep), few
end

--- FAO-56 Table 22 note: p = p(table) + 0.04 (5 - ETc), ETc in mm per day,
--- limited to 0.1-0.8.
function WaterBalance.adjustedP(pTable, etcDay)
    local p = (pTable or 0.55) + 0.04 * (WaterBalance.P_REFERENCE_ETC - (etcDay or WaterBalance.P_REFERENCE_ETC))
    if p < 0.1 then p = 0.1 elseif p > 0.8 then p = 0.8 end
    return p
end

--- The daily ETc ring: the last 24 game hours of potential water use, each
--- game hour's mm divided by f. One game hour stands for f real hours of that
--- hour of the day, so the 24 values sum to one real day at every month length.
function WaterBalance.newEtcRing()
    return { v = {}, i = 0, n = 0 }
end

--- Push a tick's potential (Tp + Ep, mm over the tick) spread over its game hours.
function WaterBalance.pushEtc(ring, potentialMm, f, gameHours)
    local hours = math.max(1, math.floor(gameHours or 1))
    local per = math.max(0, potentialMm or 0) / hours / math.max(1e-9, f or 1)
    for _ = 1, math.min(24, hours) do
        ring.i = ring.i % 24 + 1
        ring.v[ring.i] = per
        if ring.n < 24 then ring.n = ring.n + 1 end
    end
end

--- ETc per real day from the ring: the sum of the last 24 game hours. Before
--- 24 hours are known (after a load or for a new field), the hours seen so far
--- plus Table 22's reference rate (5 mm per day) for each hour not seen yet, so
--- with none it is 5 mm (p as in Table 22) and a first noon hour does not count
--- as a whole day.
function WaterBalance.dailyEtc(ring)
    local n = (ring ~= nil) and (ring.n or 0) or 0
    local s = 0
    for k = 1, n do s = s + (ring.v[k] or 0) end
    return s + (24 - n) * WaterBalance.P_REFERENCE_ETC / 24
end

--- FAO-56 eq. 84: Ks = AW / L below L = (1 - p) TAW, else 1.
function WaterBalance.ks(aw, limit)
    if limit == nil or limit <= 0 then return 1.0 end
    return math.max(0, math.min(1, (aw or 0) / limit))
end

--- The share of Tp below which a gap between Tp and Ta is rounding, not water.
--- The field's Ta is a mean over its cells: a well watered field gives each cell
--- Ta = Tp, and summing n doubles and dividing by n can leave the mean a hair under
--- Tp, by at most about n x 2^-53 of it (IEEE 754 double rounding). 1e-9 covers
--- about 9 million cells; it is our choice above that bound, not a source value.
WaterBalance.SHORT_TOLERANCE = 1e-9

--- #276: whether an hour's transpiration fell short of its potential: Tp above Ta by
--- more than SHORT_TOLERANCE of Tp.
--- False with no demand or no reading. The host's drought Warning and the flag it
--- sends to clients both come from here.
function WaterBalance.isShort(tp, ta)
    tp = tonumber(tp) or 0
    ta = math.max(0, tonumber(ta) or 0)
    return tp == tp and ta == ta and tp > 0 and tp - ta > tp * WaterBalance.SHORT_TOLERANCE
end

--- Transpiration over a tick with Ks integrated: Ks 1 while the available
--- water AW is above L; below it dAW = -AW / L x dTp, so AW falls
--- exponentially with the tick's potential. Returns Ta (mm).
function WaterBalance.transpireIntegrated(aw, limit, tp)
    tp = tp or 0
    aw = math.max(0, aw or 0)
    if tp <= 0 then return 0.0 end
    if aw - tp >= limit then return tp end
    local t1 = math.min(tp, math.max(0, aw - limit))
    local a = aw - t1
    local rest = tp - t1
    local a2 = (limit > 0) and a * math.exp(-rest / limit) or 0
    return t1 + (a - a2)
end

--- Soil evaporation over a tick with Kr integrated (eq. 74, 77): stage 1 at
--- Kr 1 until De reaches REW (De moves by E / few), then TEW - De falls
--- exponentially with the rest of the potential. Returns E and the new De.
function WaterBalance.evaporateIntegrated(ep, de, rew, tew, few)
    few = math.max(0.01, few or 1)
    de = math.max(0, de or 0)
    ep = math.max(0, ep or 0)
    local e1 = math.min(ep, math.max(0, rew - de) * few)
    de = de + e1 / few
    local rest = ep - e1
    if rest <= 0 or tew <= rew then return e1, de end
    local x = math.max(0, tew - de)
    local x2 = x * math.exp(-rest / (few * (tew - rew)))
    return e1 + few * (x - x2), tew - x2
end

--- Root-zone limit L = (1 - p) x TAW of the crop's root zone (top, plus the
--- lower layer for a deep-rooted crop).
function WaterBalance.rootZoneLimit(soil, p, deep)
    local taw = soil.tawMm + (deep and WaterBalance.lowerTawMm(soil) or 0)
    return (1 - p) * taw, taw
end

--- The stress point on the published 0..1 scale: the top-layer value below
--- which Ks falls under 1, given the field's lower-layer water. nil when the
--- lower layer alone holds more than L (no top value stresses the crop).
function WaterBalance.stressValue(limit, awLow, soil)
    local need = limit - (awLow or 0)
    if need <= 0 then return nil end
    return math.min(WaterBalance.FC_VALUE, WaterBalance.FC_VALUE * need / soil.tawMm)
end

--- One tick of one column of soil (a field, a cell or a band's middle value),
--- in the order of spec B section 2: water in, evaporation e (the field's,
--- already Kr-integrated), transpiration with Ks over the root zone (water
--- above field capacity first, then the top and lower layers in proportion to
--- their available water), drainage above field capacity, runoff above
--- saturation. The lower layer is read, not written: the caller moves it by the
--- field mean of `lowerDraw` and `drain`.
---@param top number water above wilting point in the top layer, mm (0..TAW+aboveFC)
---@param a table { inMm, e, tp, limit, lower, deep, soil, realHours, frozen }
---@return number newTop, table parts { e, ta, lowerDraw, drain, runoff }
function WaterBalance.stepColumn(top, a)
    local soil = a.soil or WaterBalance.SOILS.loamy
    local taw = soil.tawMm
    local cap = taw + soil.aboveFcMm
    local w = math.max(0, top or 0)
    local runoff = 0.0
    local inMm = math.max(0, a.inMm or 0)
    if a.frozen then
        runoff = runoff + inMm
    else
        w = w + inMm
    end
    local e = math.min(w, math.max(0, a.e or 0))
    w = w - e
    local lower = (a.deep and math.max(0, a.lower or 0)) or 0
    local ta = WaterBalance.transpireIntegrated(w + lower, a.limit or 0, a.tp or 0)
    ta = math.min(ta, w + lower)
    local fromAbove = math.min(ta, math.max(0, w - taw))
    local rest = ta - fromAbove
    local lowerDraw = 0.0
    if rest > 0 and lower > 0 then
        local at = math.min(w, taw)
        lowerDraw = math.min(lower, rest * lower / (at + lower))
    end
    w = math.max(0, w - (ta - lowerDraw))
    local drain = 0.0
    if not a.frozen and w > taw then
        drain = (w - taw) * WaterBalance.drainFraction(soil, a.realHours)
        w = w - drain
    end
    if w > cap then
        runoff = runoff + (w - cap)
        w = cap
    end
    return w, { e = e, ta = ta, lowerDraw = lowerDraw, drain = drain, runoff = runoff }
end

--- The field's lower layer after a tick: it loses the field-mean draw of the
--- deep-rooted crop, then drainage from the top fills it to field capacity; the
--- rest of the drainage leaves the root zone. Returns the new lower water and
--- the drainage that left.
function WaterBalance.fillLower(lowerMm, drawMm, drainMm, soil)
    local cap = WaterBalance.lowerTawMm(soil)
    local l = math.max(0, math.min(cap, (lowerMm or 0) - (drawMm or 0)))
    local fill = math.min(cap - l, math.max(0, drainMm or 0))
    return l + fill, math.max(0, (drainMm or 0) - fill)
end

-- ============================================================
-- THE VALUE MAP IN BANDS (raw steps)
-- The 2 m map stores raw 1..255 (raw 0 is "no data"). Field capacity sits at
-- raw fcRaw (the encode of 0.8). One raw step below it holds TAW / (fcRaw -
-- rawMin) mm; one step above it holds aboveFC / (rawMax - fcRaw) mm. The plans
-- below return ordered operations { op = "add"|"set", lo, hi, value } on raw
-- ranges; each operation touches only pixels whose raw value is in [lo, hi]
-- at the moment it runs, and the order guarantees no pixel is moved twice.
-- The engine clamps an add at 0 and 255; raw 0 must never be reached, so a
-- loss larger than a pixel's water is a set to rawMin on the low band.
-- ============================================================

local function roundHalf(x)
    return math.floor(x + 0.5)
end

--- The mm one raw step holds below and above field capacity.
function WaterBalance.rawSteps(soil, rawMin, fcRaw, rawMax)
    soil = soil or WaterBalance.SOILS.loamy
    return soil.tawMm / (fcRaw - rawMin), soil.aboveFcMm / (rawMax - fcRaw)
end

--- Water in mm of a pixel at raw value r (the same steps as the band plans).
function WaterBalance.rawToMm(r, soil, rawMin, fcRaw, rawMax)
    soil = soil or WaterBalance.SOILS.loamy
    local stepB, stepA = WaterBalance.rawSteps(soil, rawMin, fcRaw, rawMax)
    if r <= fcRaw then return math.max(0, (r - rawMin) * stepB) end
    return soil.tawMm + (math.min(r, rawMax) - fcRaw) * stepA
end

--- The nearest raw value for a water amount in mm.
function WaterBalance.mmToRaw(mm, soil, rawMin, fcRaw, rawMax)
    soil = soil or WaterBalance.SOILS.loamy
    local stepB, stepA = WaterBalance.rawSteps(soil, rawMin, fcRaw, rawMax)
    if mm <= soil.tawMm then return rawMin + roundHalf(math.max(0, mm) / stepB) end
    return math.min(rawMax, fcRaw + roundHalf((mm - soil.tawMm) / stepA))
end

local function truncate(x)
    if x >= 0 then return math.floor(x) end
    return -math.floor(-x)
end

--- Plan one tick's net water change (mm, signed) on the map. carryBelow and
--- carryAbove are each band's sub-step remainder in mm. Returns ops and the
--- new carries. At exactly field capacity a pixel gains in the band above it
--- and loses in the band below it.
function WaterBalance.planNetBands(netMm, carryBelow, carryAbove, soil, rawMin, fcRaw, rawMax)
    local stepB, stepA = WaterBalance.rawSteps(soil, rawMin, fcRaw, rawMax)
    local pb = (carryBelow or 0) + (netMm or 0)
    local pa = (carryAbove or 0) + (netMm or 0)
    local nB = truncate(pb / stepB)
    local nA = truncate(pa / stepA)
    local ops = {}
    local function push(op, lo, hi, value)
        if lo <= hi then ops[#ops + 1] = { op = op, lo = lo, hi = hi, value = value } end
    end
    if nB > 0 or nA > 0 then
        -- Gain: the band at and above FC first, then pixels that cross FC
        -- from below (capped at FC, the rest becomes water above FC), then the
        -- rest of the band below.
        if nA > 0 then push("add", fcRaw, rawMax, nA) end
        if nB > 0 then
            local r = math.max(rawMin, fcRaw - nB)
            while r <= fcRaw - 1 do
                local target = fcRaw + roundHalf((r + nB - fcRaw) * stepB / stepA)
                if target > rawMax then target = rawMax end
                local hi = r
                while hi + 1 <= fcRaw - 1
                    and math.min(rawMax, fcRaw + roundHalf((hi + 1 + nB - fcRaw) * stepB / stepA)) == target do
                    hi = hi + 1
                end
                push("set", r, hi, target)
                r = hi + 1
            end
            push("add", rawMin, fcRaw - 1 - nB, nB)
        end
    end
    if nB < 0 or nA < 0 then
        -- Loss: the band at and below FC first (a loss larger than a pixel's
        -- water sets it to rawMin, never a plain add to 0), then pixels above FC
        -- that cross it, then the rest of the band above.
        local m = -math.min(0, nB)
        if m > 0 then
            push("set", rawMin, math.min(fcRaw, rawMin + m - 1), rawMin)
            push("add", rawMin + m, fcRaw, -m)
        end
        local mA = -math.min(0, nA)
        if mA > 0 then
            local r = fcRaw + 1
            while r <= math.min(rawMax, fcRaw + mA - 1) do
                local below = (mA - (r - fcRaw)) * stepA
                local target = math.max(rawMin, fcRaw - roundHalf(below / stepB))
                local hi = r
                while hi + 1 <= math.min(rawMax, fcRaw + mA - 1)
                    and math.max(rawMin, fcRaw - roundHalf((mA - (hi + 1 - fcRaw)) * stepA / stepB)) == target do
                    hi = hi + 1
                end
                push("set", r, hi, target)
                r = hi + 1
            end
            push("add", fcRaw + mA, rawMax, -mA)
        end
    end
    return ops, pb - nB * stepB, pa - nA * stepA
end

--- Drainage bands above field capacity: 0.80-0.85-0.90-0.95-1.00 of the
--- published value. Each band drains by the water its middle holds.
WaterBalance.DRAIN_BAND_EDGES = { 0.80, 0.85, 0.90, 0.95, 1.00 }

--- Plan one tick of drainage on the map. carries[k] is band k's sub-step
--- remainder in raw steps. encode(v) gives the raw value of a published value.
--- Bands run from the lowest up, so a pixel moved down is not drained twice;
--- no pixel is drained below field capacity.
function WaterBalance.planDrainBands(carries, soil, realHours, encode, rawMax)
    soil = soil or WaterBalance.SOILS.loamy
    local edges = WaterBalance.DRAIN_BAND_EDGES
    local fcRaw = encode(edges[1])
    local _, stepA = WaterBalance.rawSteps(soil, 1, fcRaw, rawMax)
    local frac = WaterBalance.drainFraction(soil, realHours)
    local ops, out = {}, {}
    for k = 1, #edges - 1 do
        local lo = (k == 1) and (fcRaw + 1) or encode(edges[k])
        local hi = (k == #edges - 1) and rawMax or (encode(edges[k + 1]) - 1)
        local mid = (edges[k] + edges[k + 1]) / 2
        local excessMm = (mid - edges[1]) / (1 - edges[1]) * soil.aboveFcMm
        local c = (carries and carries[k] or 0) + excessMm * frac / stepA
        local n = math.floor(c)
        out[k] = c - n
        if n > 0 and lo <= hi then
            ops[#ops + 1] = { op = "set", lo = lo, hi = math.min(hi, fcRaw + n), value = fcRaw }
            if fcRaw + n + 1 <= hi then
                ops[#ops + 1] = { op = "add", lo = math.max(lo, fcRaw + n + 1), hi = hi, value = -n }
            end
        end
    end
    return ops, out
end

-- ============================================================
-- DISPLAY
-- ============================================================

--- "NN mm (NN %)": the water in mm and as a share of field capacity.
function WaterBalance.describe(value, soilType)
    if type(value) ~= "number" then return nil end
    local soil = WaterBalance.soil(soilType)
    local mm = WaterBalance.valueToMm(value, soil)
    return mm, 100 * mm / soil.tawMm
end
