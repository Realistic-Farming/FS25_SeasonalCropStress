--!load: src/WaterBalance.lua
-- SCS-273 FIELD WATER IN MILLIMETRES (part A of #261): the model, pure.
--
-- Before part A the store had no unit: drying took 0.004 of the store per hour
-- times a weather multiplier, rain added 0.012 x rain scale, and nothing read the
-- month length, so the soil ran empty in about two game weeks all year. Part A
-- defines the store in millimetres (FAO-56 Table 19), computes crop demand with
-- FAO-56 Hargreaves from the day's temperature window, and multiplies every flow
-- by f = (365.25 / 12) / daysPerPeriod.
--
-- Criteria (spec part A, section 9) covered here: 1, 2, 3, 4, 5, 6, 7, 8, 16, 19
-- (the pure half of each), and the band plans the value map runs (18, P3 floor).

local W = WaterBalance
local LOAM = W.SOILS.loamy

local function group(name, fn)
    local ok, err = pcall(fn)
    if not ok then T.ok(name .. " [group raised: " .. tostring(err) .. "]", false) end
end

local function rel(a, b) return math.abs(a - b) / math.abs(b) end

-- One real day of hourly ET0 on 15 June at the base-map latitude (window 17/26 C).
local function dayEt0(lat, period, dip, dpp, tMin, tMax)
    local sum = 0
    for h = 0, 23 do
        sum = sum + W.referenceEt({ tMin = tMin, tMax = tMax, latitude = lat,
            dayOfYear = W.dayOfYear(period, dip, dpp, h, lat), hour = h })
    end
    return sum
end

group("C1 one day of demand", function()
    local day = dayEt0(40.6, 4, 15, 30, 17, 26)
    T.ok("C1 Hargreaves over the 24 hours of 15 June, 17/26 C, 40.6 N is 4.63 mm (within 1%)",
        rel(day, 4.63) < 0.01, string.format("%.4f", day))
    local f = W.timeFactor(30)
    local span = W.spanReferenceEt({ tMin = 17, tMax = 26, latitude = 40.6, period = 4,
        dayInPeriod = 16, daysPerPeriod = 30, hour = 0, hours = 24, f = f })
    -- Part B (#274, spec B criterion 5) restates this row: the demand is the
    -- FAO-56 dual form, Tp = Kcb x ET0 plus Ke x ET0 (wet surface, maize h 2.0:
    -- Ke 0.05), so maize at full cover on a wet surface takes 1.20 x ET0.
    local tp, ep = W.potentials(span, 1.15, 2.0, 1.0, 1.0, false, false)
    local demand = tp + ep
    -- A game day at 30 days per period stands for f = 30.44 / 30 real days.
    T.ok("C1 maize at Kcb 1.15 takes 4.63 x 1.20 x f mm in one game day at 30 days per period (within 1%)",
        rel(demand, 4.63 * 1.20 * f) < 0.01, string.format("%.4f vs %.4f", demand, 4.63 * 1.20 * f))
    local tp1, ep1 = W.potentials(1, 1.15, 2.0, 1.0, 1.0, false, false)
    T.near("C1 the dual form: Kcb + Ke = 1.20", tp1 + ep1, 1.20, 1e-12)
    local tpG = W.potentials(1, 1.0, 1.0, 0.5, 1.0, false, false)
    T.near("C1 the growth feedback scales only transpiration", tpG, 0.5, 1e-12)
end)

group("C2 the month length", function()
    local real = dayEt0(40.6, 4, 15, 30, 17, 26)
    for _, dpp in ipairs({ 1, 3, 10, 28 }) do
        local f = W.timeFactor(dpp)
        T.near("C2 f at " .. dpp .. " days per period is 30.44 / " .. dpp, f, (365.25 / 12) / dpp, 1e-12)
        -- One game month at this length: every game hour of every game day.
        local month = 0
        for d = 1, dpp do
            -- hour 24: the span is the 24 hours of game day d itself.
            month = month + W.spanReferenceEt({ tMin = 17, tMax = 26, latitude = 40.6, period = 4,
                dayInPeriod = d, daysPerPeriod = dpp, hour = 24, hours = 24, f = f })
        end
        T.ok("C2 one game month at " .. dpp .. " days per period moves about 30.44 real days of demand",
            rel(month, real * 30.44) < 0.06, string.format("%.1f vs %.1f", month, real * 30.44))
    end
    local m1, m28 = 0, 0
    for d = 1, 1 do m1 = m1 + W.spanReferenceEt({ tMin = 17, tMax = 26, latitude = 40.6, period = 4,
        dayInPeriod = 1, daysPerPeriod = 1, hour = 24, hours = 24, f = W.timeFactor(1) }) end
    for d = 1, 28 do m28 = m28 + W.spanReferenceEt({ tMin = 17, tMax = 26, latitude = 40.6, period = 4,
        dayInPeriod = d, daysPerPeriod = 28, hour = 24, hours = 24, f = W.timeFactor(28) }) end
    T.ok("C2 the same month at 1 and at 28 days per period moves the same mm (within 2%)",
        rel(m1, m28) < 0.02, string.format("%.1f vs %.1f", m1, m28))
    T.near("C2 an invalid month length reads the engine default of 1", W.timeFactor(nil), 365.25 / 12, 1e-12)
end)

group("C3 rain", function()
    for _, dpp in ipairs({ 1, 3, 30 }) do
        local f = W.timeFactor(dpp)
        T.near("C3 one hour at rain scale 1.0 adds 2.3 x f mm (" .. dpp .. " days)", W.rainMm(1.0, true, 0, 0, 1, f), 2.3 * f, 1e-9)
    end
    T.near("C3 rain scale 0.45 for 3 hours at f 1", W.rainMm(0.45, true, 0, 0, 3, 1), 2.3 * 0.45 * 3, 1e-9)
    T.eq("C3 a hail hour adds nothing, whatever the rain read says", W.rainMm(1.0, true, 1.0, 0, 1, 1), 0.0)
    T.eq("C3 a snow hour adds nothing", W.rainMm(1.0, true, 0, 1.0, 1, 1), 0.0)
    T.eq("C3 no rain when not raining", W.rainMm(1.0, false, 0, 0, 1, 1), 0.0)
end)

group("C4 drainage above field capacity", function()
    local w, parts = W.stepMm(LOAM.tawMm + 100, 0, 0, LOAM, 12)
    T.ok("C4 100 mm above FC on loam: 63% drained after 12 real hours",
        rel(parts.drain, 100 * (1 - math.exp(-1))) < 1e-9, string.format("%.3f", parts.drain))
    T.near("C4 the rest stays above FC", w, LOAM.tawMm + 100 * math.exp(-1), 1e-9)
    -- 12 real hours are 12 / f game hours.
    local f = W.timeFactor(10)
    local _, p2 = W.stepMm(LOAM.tawMm + 100, 0, 0, LOAM, f * (12 / f))
    T.near("C4 the clock is real hours (f x game hours)", p2.drain, parts.drain, 1e-9)
    local _, p3 = W.stepMm(LOAM.tawMm - 20, 0, 0, LOAM, 12)
    T.eq("C4 water below FC does not drain", p3.drain, 0.0)
    T.near("C4 sandy drains faster (tau 6 h)", 1 - math.exp(-12 / 6), W.drainFraction(W.SOILS.sandy, 12), 1e-12)
    T.near("C4 clay drains slower (tau 24 h)", 1 - math.exp(-12 / 24), W.drainFraction(W.SOILS.clay, 12), 1e-12)
    local wFull, pf = W.stepMm(LOAM.tawMm + LOAM.aboveFcMm, 50, 0, LOAM, 0)
    T.near("C4 water above saturation runs off", pf.runoff, 50, 1e-9)
    T.near("C4 the store stops at saturation", wFull, LOAM.tawMm + LOAM.aboveFcMm, 1e-9)
end)

group("C5 the published value", function()
    for name, soil in pairs(W.SOILS) do
        T.near("C5 " .. name .. ": 0 at wilting point", W.mmToValue(0, soil), 0.0, 1e-12)
        T.near("C5 " .. name .. ": 0.8 at field capacity", W.mmToValue(soil.tawMm, soil), 0.8, 1e-12)
        T.near("C5 " .. name .. ": 1.0 at saturation", W.mmToValue(soil.tawMm + soil.aboveFcMm, soil), 1.0, 1e-12)
        T.near("C5 " .. name .. ": value -> mm -> value", W.mmToValue(W.valueToMm(0.37, soil), soil), 0.37, 1e-12)
        T.near("C5 " .. name .. ": above FC too", W.mmToValue(W.valueToMm(0.93, soil), soil), 0.93, 1e-12)
    end
    T.eq("C5 loam holds 155 mm", LOAM.tawMm, 155)
    T.eq("C5 loamy sand 90 mm, clay 160 mm", W.SOILS.sandy.tawMm + W.SOILS.clay.tawMm, 250)
    T.eq("C5 above FC: 287 / 213 / 115 mm", W.SOILS.sandy.aboveFcMm + LOAM.aboveFcMm + W.SOILS.clay.aboveFcMm, 615)
    local v, moved = W.addMm(0.1, -50, LOAM)
    T.eq("C5 a loss larger than the water empties the store, no lower", v, 0.0)
    T.near("C5 and moves only the water that was there", moved, -W.valueToMm(0.1, LOAM), 1e-12)
end)

group("C6 radiation", function()
    local night = 0
    for _, h in ipairs({ 0, 1, 2, 3, 21, 22, 23 }) do
        night = night + W.referenceEt({ tMin = 17, tMax = 26, latitude = 40.6, dayOfYear = 166, hour = h })
    end
    T.eq("C6 night hours give 0 ET0", night, 0.0)
    for _, c in ipairs({ { 40.6, 166 }, { 40.6, 355 }, { 52.4, 80 }, { -33.9, 15 }, { 0, 200 } }) do
        local sum = 0
        for h = 0, 23 do sum = sum + W.raMm(c[1], c[2], h, h + 1) end
        local day = W.raDayMm(c[1], c[2])
        T.ok(string.format("C6 Ra over 24 hours equals eq. 21 (lat %.1f, day %d) within 1%%", c[1], c[2]),
            rel(sum, day) < 0.01, string.format("%.4f vs %.4f", sum, day))
    end
    T.ok("C6 noon is the peak", W.raMm(40.6, 166, 11.5, 12.5) > W.raMm(40.6, 166, 8, 9))
end)

group("C7 the southern hemisphere", function()
    T.eq("C7 north: period 1 is March", W.monthOfPeriod(1, 40.6), 3)
    T.eq("C7 south: period 1 is September", W.monthOfPeriod(1, -33.9), 9)
    local dN = W.dayOfYear(1, 1, 1, 12, 40.6)
    local dS = W.dayOfYear(1, 1, 1, 12, -33.9)
    T.ok("C7 north: day of year in March", dN >= 60 and dN <= 90, tostring(dN))
    T.ok("C7 south: day of year in September", dS >= 244 and dS <= 273, tostring(dS))
    T.eq("C7 south: period 12 is August", W.monthOfPeriod(12, -33.9), 8)
    -- The same period gives a southern spring sun, not a northern one.
    local raN = W.raDayMm(-33.9, W.dayOfYear(4, 15, 30, 12, 40.6))
    local raS = W.raDayMm(-33.9, W.dayOfYear(4, 15, 30, 12, -33.9))
    T.ok("C7 the sign of the latitude moves the calendar (period 4 is December in the south)", raS > raN * 1.5,
        string.format("%.1f vs %.1f", raS, raN))
end)

group("C8 the demand input", function()
    local base = { tMin = 17, tMax = 26, latitude = 40.6, dayOfYear = 166, hour = 13 }
    local harg = W.hargreaves(17, 26, W.raMm(40.6, 166, 13, 14))
    T.near("C8 without humidity and wind: Hargreaves", W.referenceEt(base), harg, 1e-12)
    local real = W.penmanMonteithHour
    local seen
    W.penmanMonteithHour = function(inputs) seen = inputs; return 0.777 end
    local pm = W.referenceEt({ tMin = 17, tMax = 26, latitude = 40.6, dayOfYear = 166, hour = 13,
        rhMean = 0.6, windU2 = 2.0 })
    W.penmanMonteithHour = real
    T.eq("C8 with rhMean and windU2: Penman-Monteith", pm, 0.777)
    T.ok("C8 the same inputs reach it", seen ~= nil and seen.rhMean == 0.6 and seen.windU2 == 2.0)
    T.near("C8 only one of the two keeps Hargreaves", W.referenceEt({ tMin = 17, tMax = 26, latitude = 40.6,
        dayOfYear = 166, hour = 13, rhMean = 0.6 }), harg, 1e-12)
    T.near("C8 rain hours are x 0.1 in both", W.referenceEt({ tMin = 17, tMax = 26, latitude = 40.6,
        dayOfYear = 166, hour = 13, isRaining = true }), harg * 0.1, 1e-12)
    -- FAO-56 Example 19 (hourly, 14:00-15:00, Rn 1.749 MJ, 38 C, 52 %, 3.3 m/s, 8 m): 0.63 mm.
    local ex = W.penmanMonteithHour({ tMin = 38, tMax = 38, rhMean = 52, windU2 = 3.3, elevation = 8,
        rnMjPerHour = 1.749, latitude = 16.2, dayOfYear = 274, hour = 14 })
    T.ok("C8 the Penman-Monteith form gives FAO-56 Example 19 (0.63 mm)", math.abs(ex - 0.63) < 0.01,
        string.format("%.3f", ex))
end)

group("C16 a long tick stands for its real hours", function()
    local function tick(dip, hour, hours)
        return W.spanReferenceEt({ tMin = 17, tMax = 26, latitude = 40.6, period = 4, dayInPeriod = dip,
            daysPerPeriod = 30, hour = hour, hours = hours, f = 1 })
    end
    local one = 0
    for k = 1, 9 do
        local h = (22 + k) % 24
        one = one + tick(h <= 7 and 16 or 15, h, 1)
    end
    local nine = tick(16, 7, 9)
    T.ok("C16 one 9-hour tick 22:00-07:00 = nine 1-hour ticks (within 1%)", rel(nine, one) < 0.01,
        string.format("%.4f vs %.4f", nine, one))
    T.ok("C16 and it is the sunrise hours only, not nine copies of 06:00-07:00", nine < 9 * tick(16, 7, 1) * 0.5,
        string.format("%.4f vs %.4f", nine, 9 * tick(16, 7, 1)))
    local twelve, ones = tick(16, 21, 12), 0
    for h = 10, 21 do ones = ones + tick(16, h, 1) end
    T.ok("C16 one 12-hour tick 09:00-21:00 = twelve 1-hour ticks (within 1%)", rel(twelve, ones) < 0.01,
        string.format("%.4f vs %.4f", twelve, ones))
    local wet = W.spanReferenceEt({ tMin = 17, tMax = 26, latitude = 40.6, period = 4, dayInPeriod = 16,
        daysPerPeriod = 30, hour = 21, hours = 12, f = 1, wetHours = 12 })
    T.near("C16 rain hours of a span are x 0.1", wet, twelve * 0.1, 1e-9)
    T.near("C16 f multiplies the span", W.spanReferenceEt({ tMin = 17, tMax = 26, latitude = 40.6, period = 4,
        dayInPeriod = 16, daysPerPeriod = 30, hour = 21, hours = 12, f = 3 }), 3 * twelve, 1e-9)
end)

group("C19 a gain that crosses field capacity", function()
    local v = W.addMm(0.78, 10, LOAM)
    local toFc = (0.8 - 0.78) / 0.8 * LOAM.tawMm
    T.near("C19 10 mm into loam at 0.78 ends at 0.80 + 0.2 x (10 - " .. string.format("%.3f", toFc) .. ") / 213",
        v, 0.8 + 0.2 * (10 - toFc) / LOAM.aboveFcMm, 1e-12)
    T.near("C19 and a loss from above FC crosses back the same way", W.addMm(v, -10, LOAM), 0.78, 1e-12)
end)

-- The value map holds raw 1..255; raw 0 is "no data". FC is raw 204 (the encode of 0.8).
local RMIN, FCR, RMAX = 1, 204, 255
local function apply(ops, pixels)
    -- Run a plan on a list of raw pixels the way the engine runs ranged adds and
    -- sets: each op sees the values left by the ones before it; an add clamps.
    local out = {}
    for i, r in ipairs(pixels) do out[i] = r end
    for _, o in ipairs(ops) do
        for i, r in ipairs(out) do
            if r >= o.lo and r <= o.hi then
                if o.op == "add" then out[i] = math.max(0, math.min(255, r + o.value))
                else out[i] = o.value end
            end
        end
        -- (the loop reads `r` from the snapshot of this op, never the value it wrote)
    end
    return out
end
local function encode(v) return RMIN + math.floor(v * 254 + 0.5) end

group("B the value map in bands", function()
    local stepB, stepA = W.rawSteps(LOAM, RMIN, FCR, RMAX)
    T.near("B a step below FC is TAW / 203 mm", stepB, 155 / 203, 1e-12)
    T.near("B a step above FC is aboveFC / 51 mm", stepA, 213 / 51, 1e-12)
    T.eq("B FC is raw 204", encode(0.8), FCR)

    -- Loss larger than a pixel's water: the floor is a set to raw 1, never a skip and never raw 0.
    local ops = W.planNetBands(-10 * stepB, 0, 0, LOAM, RMIN, FCR, RMAX)
    local px = apply(ops, { 3, 10, 11, 20, 150 })
    T.eq("B P3 floor: raw 3 -> 1", px[1], 1)
    T.eq("B P3 floor: raw 10 -> 1", px[2], 1)
    T.eq("B P3 floor: raw 11 -> 1", px[3], 1)
    T.eq("B P3 floor: raw 20 -> 10", px[4], 10)
    T.eq("B P3 floor: raw 150 -> 140", px[5], 140)
    local zero = false
    for _, r in ipairs(px) do if r == 0 then zero = true end end
    T.ok("B no pixel ever reaches raw 0 (no data)", not zero)

    -- A gain: the band below moves by its own step, the band above by its own.
    local gops, cB, cA = W.planNetBands(5 * stepA, 0, 0, LOAM, RMIN, FCR, RMAX)
    local g = apply(gops, { 100, 220, 204 })
    T.eq("B gain: a pixel below FC moves 5 x stepA / stepB raw steps", g[1], 100 + math.floor(5 * stepA / stepB))
    T.eq("B gain: a pixel above FC moves 5 raw steps", g[2], 225)
    T.eq("B gain: a pixel at FC gains in the band above", g[3], 209)
    T.ok("B carries hold the sub-step remainders", cB >= 0 and cB < stepB and math.abs(cA) < 1e-9)

    -- C19 on the map: 10 mm into a pixel at 0.78.
    local r78 = encode(0.78)
    local c = apply(W.planNetBands(10, 0, 0, LOAM, RMIN, FCR, RMAX), { r78 })
    local exact = encode(W.addMm((r78 - 1) / 254, 10, LOAM))
    T.ok("C19 on the map the crossing pixel lands within one raw step of the exact value",
        math.abs(c[1] - exact) <= 1, string.format("%d vs %d", c[1], exact))

    -- Loss from above FC crosses down into the band below.
    local lops = W.planNetBands(-3 * stepA, 0, 0, LOAM, RMIN, FCR, RMAX)
    local l = apply(lops, { 205, 230, 204, 100 })
    T.ok("B loss: a pixel one step above FC crosses below it", l[1] < FCR, tostring(l[1]))
    T.eq("B loss: a pixel well above FC moves 3 steps", l[2], 227)
    T.ok("B loss: a pixel at FC loses in the band below", l[3] < FCR, tostring(l[3]))
    T.eq("B loss: a pixel below FC moves its own steps", l[4], 100 - math.floor(3 * stepA / stepB))

    -- Sub-step amounts wait in the carries.
    local nops, nB, nA = W.planNetBands(0.3, 0, 0, LOAM, RMIN, FCR, RMAX)
    T.eq("B a sub-step amount moves nothing", #nops, 0)
    T.near("B and is carried in both bands", nB + nA, 0.6, 1e-12)
end)

group("B drainage bands", function()
    local f = W.timeFactor(30)
    local pix = { encode(0.95), encode(0.45), encode(0.82), encode(0.8) }
    local carries = { 0, 0, 0, 0 }
    local hours = 0
    while pix[1] > FCR and hours < 200 do
        local ops
        ops, carries = W.planDrainBands(carries, LOAM, f, encode, RMAX)
        pix = apply(ops, pix)
        hours = hours + 1
    end
    T.ok("B18 a strip at 0.95 on loam falls to field capacity within 1-3 real days",
        hours * f >= 24 and hours * f <= 72, string.format("%.1f real hours", hours * f))
    T.eq("B18 a pixel at 0.45 does not move from drainage", pix[2], encode(0.45))
    T.eq("B18 a pixel above FC stops at FC, never below", pix[3], FCR)
    T.eq("B18 a pixel at FC does not drain", pix[4], FCR)
    -- One game hour at 1 day per period is 30 real hours: band 1 drains many steps at
    -- once, and a pixel close to FC stops at FC.
    local ops = W.planDrainBands({ 0, 0, 0, 0 }, LOAM, W.timeFactor(1), encode, RMAX)
    local near = apply(ops, { encode(0.81), encode(0.84) })
    T.eq("B18 a long tick stops a pixel just above FC at FC, never below", near[1], FCR)
    -- (A pixel higher in the band drains its band's steps: the band middle sets the rate.)
    T.ok("B18 one higher in the band drains toward FC, not below it", near[2] >= FCR and near[2] < encode(0.84),
        tostring(near[2]))
end)
