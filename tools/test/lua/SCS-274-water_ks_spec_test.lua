--!load: src/WaterBalance.lua, src/CropCoefficient.lua, tools/test/lua/SCS-274-trace_fixture.lua
-- SCS-274 CROP WATER USE SLOWS AS THE SOIL DRIES (part B of #261): the model, pure.
--
-- Before part B a crop took its full demand until the store was empty, the soil
-- half of #252's split (0.5 x ET0) ran on a dry surface and a stubble field, and
-- every crop used the same 1.0 m store. Part B uses FAO-56's dual crop
-- coefficient: Tp = Kcb x ET0 reduced by Ks (eq. 84) on the crop's root zone,
-- Ep = Ke x ET0 reduced by Kr (eq. 74) from a 0.10 m surface layer, both
-- integrated over the tick; p follows the real-day ETc of the last 24 game
-- hours; the deep-rooted crops (FAO-56 Table 22, 1.3 m or more) also draw a
-- 0.5 m lower layer.
--
-- Criteria (spec part B, section 9) covered here: 1, 2, 3, 4, 5, 6, 11, 14, 18
-- (pure), 20, 23 (pure), 24 (pure), 25.

local W = WaterBalance
local LOAM = W.SOILS.loamy

local function group(name, fn)
    local ok, err = pcall(fn)
    if not ok then T.ok(name .. " [group raised: " .. tostring(err) .. "]", false) end
end
local function rel(a, b) return math.abs(a - b) / math.abs(b) end

-- ---- criterion 1: Ks on a 1.0 m loam ----------------------------------------------------
group("c1 Ks", function()
    local limit, taw = W.rootZoneLimit(LOAM, 0.55, false)
    T.near("c1 TAW of the 1.0 m loam root zone is 155 mm", taw, 155, 1e-9)
    T.near("c1 L = (1 - p) TAW = 69.75 mm", limit, 69.75, 1e-9)
    T.near("c1 Dr 100 mm: Ks = 55 / 69.75 = 0.789", W.ks(155 - 100, limit), 0.7885, 1e-3)
    T.near("c1 above L: Ks 1", W.ks(100, limit), 1.0, 1e-12)
    local limitDeep, tawDeep = W.rootZoneLimit(LOAM, 0.55, true)
    T.near("c1 deep root zone: TAW 155 + 77.5 mm", tawDeep, 232.5, 1e-9)
    T.near("c1 deep root zone: L 104.625 mm", limitDeep, 104.625, 1e-9)
end)

-- ---- criterion 2: p adjusted by the daily ETc ---------------------------------------------
group("c2 p", function()
    T.near("c2 ETc 3 mm/day: p 0.63", W.adjustedP(0.55, 3), 0.63, 1e-9)
    T.near("c2 ETc 8 mm/day: p 0.43", W.adjustedP(0.55, 8), 0.43, 1e-9)
    T.near("c2 ETc 5 mm/day: Table 22 p", W.adjustedP(0.55, 5), 0.55, 1e-9)
    T.near("c2 lower limit 0.1", W.adjustedP(0.20, 20), 0.1, 1e-9)
    T.near("c2 upper limit 0.8", W.adjustedP(0.65, -10), 0.8, 1e-9)
end)

-- ---- criterion 3: the daily judgement --------------------------------------------------------
group("c3 daily ETc from the last 24 game hours", function()
    for _, dpp in ipairs({ 1, 28 }) do
        local f = W.timeFactor(dpp)
        local ring = W.newEtcRing()
        -- 23 earlier game hours that sum to 4.5 mm per real day
        for _ = 1, 23 do W.pushEtc(ring, 4.5 / 23 * f, f, 1) end
        -- the noon tick: its own rate x 24 is 12 mm per day
        local noonMm = 12 / 24 * f
        W.pushEtc(ring, noonMm, f, 1)
        local etc = W.dailyEtc(ring)
        T.near(string.format("c3 %d days per month: daily ETc 5 mm", dpp), etc, 5.0, 1e-9)
        T.near(string.format("c3 %d days per month: p 0.55, not 0.27", dpp), W.adjustedP(0.55, etc), 0.55, 1e-9)
        T.ok(string.format("c3 %d days per month: the hourly rate x 24 would give 0.27", dpp),
            math.abs(W.adjustedP(0.55, noonMm / f * 24) - 0.27) < 1e-9)
    end
    T.near("c3 empty ring: ETc 5 mm (Table 22's p)", W.dailyEtc(W.newEtcRing()), 5, 1e-12)
    local r = W.newEtcRing()
    W.pushEtc(r, 3 * 0.25, 1, 3)
    T.near("c3 before 24 hours: the hours seen plus 5 mm per day for the hours not seen", W.dailyEtc(r),
        0.75 + 21 * 5 / 24, 1e-9)
    local r2 = W.newEtcRing()
    W.pushEtc(r2, 48, 2, 48)
    T.near("c3 a 48-hour tick fills the ring once (24 values)", W.dailyEtc(r2), 12, 1e-9)
end)

-- ---- criterion 4: Ks integrated over the tick ------------------------------------------------
group("c4 integrated Ks", function()
    T.near("c4 AW 50, L 69.75, Tp 10: Ta 6.68 mm", W.transpireIntegrated(50, 69.75, 10), 6.678, 1e-3)
    T.near("c4 well above L: Ta = Tp", W.transpireIntegrated(150, 69.75, 10), 10, 1e-12)
    -- full cover, no water in: one 72-hour tick equals 72 one-hour ticks
    local function run(ticks, tpPer)
        local top, lower = 90, 40
        local limit = W.rootZoneLimit(LOAM, 0.55, true)
        local taSum = 0
        for _ = 1, ticks do
            local nt, parts = W.stepColumn(top, { inMm = 0, e = 0, tp = tpPer, limit = limit,
                lower = lower, deep = true, soil = LOAM, realHours = 1 })
            top = nt
            lower = W.fillLower(lower, parts.lowerDraw, parts.drain, LOAM)
            taSum = taSum + parts.ta
        end
        return taSum, top + lower
    end
    local taLong, wLong = run(1, 72 * 0.5)
    local taShort, wShort = run(72, 0.5)
    T.ok(string.format("c4 one 72-hour tick = 72 one-hour ticks within 0.1 %% (%.4f / %.4f)", taLong, taShort),
        rel(taLong, taShort) < 0.001)
    T.ok("c4 the root-zone water agrees too", math.abs(wLong - wShort) < 0.1)
    -- part cover, wet surface (few 0.5): E is taken first in the long tick, so
    -- the long tick's Ta is never higher and differs by at most 19 mm x Tp / L
    local function runPart(ticks, et0Per)
        local top, de = 130, 0
        local ring = nil
        local taSum, tpSum = 0, 0
        local limit = W.rootZoneLimit(LOAM, 0.55, false)
        for _ = 1, ticks do
            local tp, ep, few = W.potentials(et0Per, 0.70, 1.0, 1, 1, false, false)
            local e
            e, de = W.evaporateIntegrated(ep, de, LOAM.rewMm, LOAM.tewMm, few)
            local nt, parts = W.stepColumn(top, { inMm = 0, e = e, tp = tp, limit = limit, lower = 0,
                deep = false, soil = LOAM, realHours = 1 })
            top = nt
            taSum, tpSum = taSum + parts.ta, tpSum + tp
        end
        return taSum, tpSum
    end
    local tl, tpL = runPart(1, 72 * 1.0)
    local ts = runPart(72, 1.0)
    local bound = 19 * tpL / 69.75
    T.ok(string.format("c4 part cover: long tick Ta %.2f not above the short ticks' %.2f", tl, ts), tl <= ts + 1e-9)
    T.ok(string.format("c4 part cover: within the TEW bound (%.2f <= %.2f)", ts - tl, bound), ts - tl <= bound)
end)

-- ---- criterion 5: the dual form ---------------------------------------------------------
group("c5 dual form", function()
    local kcMax, fc, few = W.dualCoefficients(1.15, 2.0)
    T.near("c5 maize Kcb 1.15, h 2.0: Kc max 1.20", kcMax, 1.20, 1e-9)
    T.near("c5 fc 0.907", fc, 0.907, 1e-3)
    T.near("c5 few 0.093", few, 0.093, 1e-3)
    local tp, ep = W.potentials(4.63, 1.15, 2.0, 1, 1, false, false)
    T.near("c5 wet surface: ETc = 1.20 x ET0", (tp + ep) / 4.63, 1.20, 1e-9)
    T.near("c5 part A's fixed day (4.63 mm ET0): 5.56 mm", tp + ep, 5.556, 1e-3)
    T.near("c5 Tp = Kcb x ET0 (not 0.5 x Kcb x ET0)", tp, 1.15 * 4.63, 1e-9)
    T.ok("c5 #252's split is gone from the model", W.cropDemandMm == nil)
end)

-- ---- criterion 6: Kr on a bare loam --------------------------------------------------------
group("c6 Kr", function()
    local kcMax, fc, few = W.dualCoefficients(0, 0)
    T.near("c6 bare: Kc max 1.2", kcMax, 1.2, 1e-12)
    T.near("c6 bare: fc 0, few 1", fc + (1 - few), 0, 1e-12)
    local tp, ep, fw = W.potentials(5 * 10, 0, 0, 1, 1, false, false)
    local e, de = W.evaporateIntegrated(ep, 0, LOAM.rewMm, LOAM.tewMm, fw)
    T.near("c6 10 real days at ET0 5 mm, no rain: E = 18.9 mm", e, 18.94, 0.01)
    T.ok("c6 De ends below TEW 19", de < LOAM.tewMm and de > 18.9)
    local _, ep1 = W.potentials(5, 0, 0, 1, 1, false, false)
    local e1 = W.evaporateIntegrated(ep1, 0, LOAM.rewMm, LOAM.tewMm, 1)
    T.near("c6 the first day's E is 6.0 mm", e1, 6.0, 1e-9)
    local _, ep15, few15 = W.potentials(5, 0.15, 0, 1, 1, false, false)
    T.near("c6 Kcb 0.15 would give 5.25 mm", W.evaporateIntegrated(ep15, 0, LOAM.rewMm, LOAM.tewMm, few15), 5.25, 1e-9)
    local e9 = W.evaporateIntegrated(9, 0, LOAM.rewMm, LOAM.tewMm, 1)
    T.near("c6 stage 1: the first 9 mm (REW) at Kr 1", e9, 9.0, 1e-9)
end)

-- ---- criterion 11: the month rule ------------------------------------------------------------
-- One fixed real-weather trace (120 real days: ET0 by day, rain events) replayed
-- at f for 1, 3, 10 and 28 days per month: every game hour takes f real hours of
-- the trace.
group("c11 month rule", function()
    local days = 120
    local et0Day, rainDay = {}, {}
    for d = 1, days do
        et0Day[d] = 3.5 + 2.0 * math.sin(d / days * math.pi)
        rainDay[d] = (d % 9 == 0) and 18 or ((d % 23 == 0) and 6 or 0)
    end
    local function realSpan(a, b, perDay)
        -- the sum of a per-day series over real hours [a, b)
        local s, t = 0, a
        while t < b - 1e-9 do
            local d = math.floor(t / 24) + 1
            local nextT = math.min(b, d * 24)
            if d >= 1 and d <= days then s = s + perDay[d] * (nextT - t) / 24 end
            t = nextT
        end
        return s
    end
    local ratios = {}
    for _, dpp in ipairs({ 1, 3, 10, 28 }) do
        local f = W.timeFactor(dpp)
        local top, lower, de = 150, 70, 0
        local ring = W.newEtcRing()
        local tpSum, taSum, t = 0, 0, 0
        local kcb, h, pTab, deep = 1.15, 2.0, 0.55, true
        while t < days * 24 - 1e-9 do
            local span = math.min(f, days * 24 - t)
            local et0 = realSpan(t, t + span, et0Day)
            local rain = realSpan(t, t + span, rainDay)
            de = math.max(0, de - rain)
            local tp, ep, few = W.potentials(et0, kcb, h, 1, 1, false, false)
            W.pushEtc(ring, tp + ep, f, 1)
            local p = W.adjustedP(pTab, W.dailyEtc(ring))
            local e
            e, de = W.evaporateIntegrated(ep, de, LOAM.rewMm, LOAM.tewMm, few)
            local limit = W.rootZoneLimit(LOAM, p, deep)
            local nt, parts = W.stepColumn(top, { inMm = rain, e = e, tp = tp, limit = limit, lower = lower,
                deep = deep, soil = LOAM, realHours = span })
            top = nt
            lower = W.fillLower(lower, parts.lowerDraw, parts.drain, LOAM)
            tpSum, taSum = tpSum + tp, taSum + parts.ta
            t = t + span
        end
        ratios[dpp] = taSum / tpSum
    end
    T.ok(string.format("c11 the trace is dry enough to stress (Ta/Tp at 10 days %.3f < 0.95)", ratios[10]), ratios[10] < 0.95)
    for _, dpp in ipairs({ 1, 3, 28 }) do
        T.ok(string.format("c11 season Ta/Tp at %d days per month %.4f within 1 %% of 10 days' %.4f", dpp, ratios[dpp], ratios[10]),
            rel(ratios[dpp], ratios[10]) < 0.01)
    end
end)

-- ---- criterion 14: the Lua port of the reference simulation on a fixed trace ------------
group("c14 trace port", function()
    local tr = SCS274_TRACE
    T.ok("c14 fixture loaded (one game year at 10 days per month)", tr ~= nil and #tr.rain == 2880)
    for name, c in pairs(tr.crops) do
        local top, lower, de = c.top, c.lower, c.de
        local ring = W.newEtcRing()
        for k = 1, 24 do ring.v[k] = c.ring[k] end
        ring.n, ring.i = 24, 0
        local hour, tpW, taW = 0, 0, 0
        local monTop, monLow, monN = {}, {}, {}
        for _, run in ipairs(c.runs) do
            local n, kcb, h, win = run[1], run[2], run[3], run[4]
            for _ = 1, n do
                hour = hour + 1
                local rain, et0, per = tr.rain[hour], tr.et0[hour], tr.period[hour]
                de = math.max(0, de - rain)
                local tp, ep, few = W.potentials(et0, kcb, h, 1, 1, false, false)
                W.pushEtc(ring, tp + ep, tr.f, 1)
                local p = W.adjustedP(c.p, W.dailyEtc(ring))
                local e
                e, de = W.evaporateIntegrated(ep, de, LOAM.rewMm, LOAM.tewMm, few)
                local limit = W.rootZoneLimit(LOAM, p, c.deep)
                local nt, parts = W.stepColumn(top, { inMm = rain, e = e, tp = tp, limit = limit, lower = lower,
                    deep = c.deep, soil = LOAM, realHours = tr.f })
                top = nt
                lower = W.fillLower(lower, parts.lowerDraw, parts.drain, LOAM)
                if win == 1 then tpW, taW = tpW + tp, taW + parts.ta end
                monTop[per] = (monTop[per] or 0) + W.mmToValue(top, LOAM)
                monLow[per] = (monLow[per] or 0) + lower
                monN[per] = (monN[per] or 0) + 1
            end
        end
        local loss = 0
        if tpW > 0 then loss = math.min(0.30, c.ky * (tpW - taW) / math.max(tpW, 100)) end
        T.ok(string.format("c14 %s: loss %.2f %% vs simulator %.2f %% (within 0.5 point)", name, loss * 100, c.ref.loss * 100),
            math.abs(loss - c.ref.loss) * 100 <= 0.5)
        local r, rr = (tpW > 0) and taW / tpW or 1, (c.ref.tp > 0) and c.ref.ta / c.ref.tp or 1
        T.ok(string.format("c14 %s: Ta/Tp %.4f vs simulator %.4f (within 0.5 point)", name, r, rr), math.abs(r - rr) * 100 <= 0.5)
        local worst = 0
        for q = 0, 11 do
            worst = math.max(worst, math.abs(monTop[q] / monN[q] - c.ref.top[q + 1]),
                math.abs(monLow[q] / monN[q] - c.ref.lower[q + 1]) / 100)
        end
        T.ok(string.format("c14 %s: monthly top value and lower mm follow the simulator (worst %.4f)", name, worst), worst < 0.005)
    end
end)

-- ---- criterion 18 (pure): mass balance --------------------------------------------------
group("c18 mass balance", function()
    local cases = {
        { top = 150, lower = 20, de = 15, inMm = 30, e = 2, tp = 6, deep = true, frozen = false, rh = 30 },
        { top = 40, lower = 60, de = 0, inMm = 0, e = 3, tp = 8, deep = true, frozen = false, rh = 1 },
        { top = 300, lower = 77.5, de = 0, inMm = 120, e = 0, tp = 0, deep = false, frozen = false, rh = 5 },
        { top = 360, lower = 10, de = 5, inMm = 80, e = 1, tp = 2, deep = true, frozen = false, rh = 2 },
        { top = 100, lower = 30, de = 5, inMm = 25, e = 0, tp = 0, deep = true, frozen = true, rh = 24 },
        { top = 1, lower = 0, de = 19, inMm = 0, e = 5, tp = 5, deep = false, frozen = false, rh = 30 },
    }
    for i, k in ipairs(cases) do
        local limit = W.rootZoneLimit(LOAM, 0.55, k.deep)
        local nt, parts = W.stepColumn(k.top, { inMm = k.inMm, e = k.e, tp = k.tp, limit = limit, lower = k.lower,
            deep = k.deep, soil = LOAM, realHours = k.rh, frozen = k.frozen })
        local nl, out = W.fillLower(k.lower, parts.lowerDraw, parts.drain, LOAM)
        local change = (nt + nl) - (k.top + k.lower)
        local budget = k.inMm - parts.runoff - parts.e - parts.ta - out
        T.near(string.format("c18 case %d: change of top + lower = in - runoff - E - Ta - drainage out", i), change, budget, 1e-9)
        T.ok(string.format("c18 case %d: no store below 0", i), nt >= 0 and nl >= 0)
    end
    -- rain on a field with De 15 mm adds its full mm to the top layer
    local nt = W.stepColumn(50, { inMm = 10, e = 0, tp = 0, limit = 69.75, lower = 0, deep = false, soil = LOAM, realHours = 1 })
    T.near("c18 rain on De 15: the top layer gains the full 10 mm", nt, 60, 1e-12)
    local frozenTop, fp = W.stepColumn(50, { inMm = 10, e = 0, tp = 0, limit = 69.75, lower = 0, deep = false,
        soil = LOAM, realHours = 1, frozen = true })
    T.ok("c18 frozen: the water in runs off", frozenTop == 50 and fp.runoff == 10)
end)

-- ---- criterion 20: Kcb 0 (stubble, topped, dead): finite everywhere ----------------------
group("c20 Kcb 0", function()
    for _, kcb in ipairs({ 0, 0.1, 0.15 }) do
        local kcMax, fc, few = W.dualCoefficients(kcb, 0)
        T.ok(string.format("c20 Kcb %.2f: fc 0, few 1, all finite", kcb), fc == 0 and few == 1 and kcMax == kcMax)
    end
    local _, fcNan, fewNan = W.dualCoefficients(0 / 0, 0 / 0)
    T.ok("c20 a NaN Kcb or h reads as bare soil", fcNan == 0 and fewNan == 1)
    local tp, ep = W.potentials(5, 0, 0, 1, 1, false, false)
    T.ok("c20 Kcb 0: Tp 0, Ep finite", tp == 0 and ep == ep and ep > 0)
    local _, fcHigh = W.dualCoefficients(1.4, 3)
    T.ok("c20 fc is limited to 0.99", fcHigh <= 0.99)
end)

-- ---- criterion 23 (pure): the deep-root flag by Table 22 ----------------------------------
group("c23 deep flag", function()
    local wheatDesc = { minHarvestingGrowthState = 8, maxHarvestingGrowthState = 8 }
    local _, _, deepWheat = CropCoefficient.inputsForState("winterwheat", wheatDesc, 5)
    local _, _, deepPotato = CropCoefficient.inputsForState("potato", { minHarvestingGrowthState = 9,
        maxHarvestingGrowthState = 9, minPreparingGrowthState = 6, maxPreparingGrowthState = 6 }, 4)
    T.ok("c23 winter wheat draws the lower layer", deepWheat == true)
    T.ok("c23 potato does not", deepPotato == false)
    local list = { maize = true, soybean = true, sunflower = true, wheat = true, barley = true, canola = true,
        alfalfa = true, potato = false, sugarbeet = false, grass = false }
    for name, want in pairs(list) do
        local row = CropCoefficient.getRow(name)
        T.ok(string.format("c23 %s: deep %s (B-5 (b))", name, tostring(want)), row ~= nil and row.deep == want)
    end
    for name, row in pairs(CropCoefficient.TABLE) do
        T.ok(string.format("c23 row %s has h, deep and p", name), type(row.h) == "number" and type(row.deep) == "boolean"
            and type(row.p) == "number" and row.p >= 0.1 and row.p <= 0.8)
    end
    local kcb, h, deep, p, known = CropCoefficient.inputsForState("oilseedradish", { minHarvestingGrowthState = 3,
        maxHarvestingGrowthState = 3 }, 2)
    T.ok("c23 a crop with no row: Kcb 1.0, h 1.0, 1.0 m, p 0.55", kcb == 1.0 and h == 1.0 and deep == false
        and p == 0.55 and known == false)
    local maize = { minHarvestingGrowthState = 7, maxHarvestingGrowthState = 7 }
    local k1, h1 = CropCoefficient.inputsForState("maize", maize, 1)
    local k5, h5 = CropCoefficient.inputsForState("maize", maize, 5)
    local k7, h7 = CropCoefficient.inputsForState("maize", maize, 7)
    local k8, h8 = CropCoefficient.inputsForState("maize", maize, 8)
    T.ok("c23 h: 0 at Kcb ini, full height at mid-season", h1 == 0 and k1 == 0.15 and h5 == 2.0)
    T.ok("c23 h is held at the row's height in the late season (Kcb finish)", k7 == 0.15 and h7 == 2.0)
    T.ok("c23 h is 0 when Kcb is 0 (after harvest)", k8 == 0 and h8 == 0)
end)

-- ---- criterion 24 (pure): organic matter scales E only ------------------------------------
group("c24 organic matter", function()
    local tp1, ep1 = W.potentials(5, 0.6, 1.0, 1, 1.0, false, false)
    local tp2, ep2 = W.potentials(5, 0.6, 1.0, 1, 0.8, false, false)
    T.near("c24 Tp unchanged by the evaporation modifier", tp2, tp1, 1e-12)
    T.near("c24 Ep x 0.8", ep2, ep1 * 0.8, 1e-12)
    local tp3 = W.potentials(5, 0.6, 1.0, 1.2, 1.0, false, false)
    T.near("c24 the growth feedback scales Tp only", tp3, tp1 * 1.2, 1e-12)
end)

-- ---- criterion 25: forage rows ---------------------------------------------------------
group("c25 forage", function()
    for _, name in ipairs({ "grass", "alfalfa", "clover" }) do
        local row = CropCoefficient.getRow(name)
        T.ok(string.format("c25 %s has its own Kcb row", name), row ~= nil and row.mid ~= nil)
    end
    local grassDesc = { minHarvestingGrowthState = 3, maxHarvestingGrowthState = 4 }
    local kcbFull = CropCoefficient.forState("grass", grassDesc, 3)
    T.ok("c25 grass at full cover: Kcb not 1.0", kcbFull ~= 1.0 and kcbFull <= 1.0)
    local tp = W.potentials(4, CropCoefficient.getRow("grass").mid, CropCoefficient.getRow("grass").h, 1, 1, false, false)
    T.ok(string.format("c25 wet grass at full cover transpires at most 1.0 x ET0 (Tp %.2f of 4)", tp), tp <= 4.0)
    local kcbCut = CropCoefficient.forState("grass", grassDesc, 1)
    T.near("c25 grass just after a cut: Kcb ini 0.30", kcbCut, 0.30, 1e-12)
end)

group("review: mown forage restarts at Kcb ini", function()
    local grass = { minHarvestingGrowthState = 3, maxHarvestingGrowthState = 4, cutStates = { [5] = true } }
    T.near("r6 grass in its cut state: ini 0.30", CropCoefficient.forState("grass", grass, 5), 0.30, 1e-12)
    local viaMethod = { minHarvestingGrowthState = 3, maxHarvestingGrowthState = 4,
                        getIsCut = function(_, s) return s == 5 end }
    T.near("r6 the same through getIsCut", CropCoefficient.forState("alfalfa", viaMethod, 5), 0.30, 1e-12)
    T.eq("r6 a dead grass state stays 0", CropCoefficient.forState("grass", grass, 6), 0.0)
    local wheat = { minHarvestingGrowthState = 8, maxHarvestingGrowthState = 8, cutStates = { [9] = true } }
    T.eq("r6 wheat stubble stays 0", CropCoefficient.forState("wheat", wheat, 9), 0.0)
    local kcb, h = CropCoefficient.inputsForState("grass", grass, 5)
    T.ok("r6 mown grass has no height", kcb > 0 and h == 0)
end)

T.summary()
