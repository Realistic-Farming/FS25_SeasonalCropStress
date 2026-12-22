--!load: src/WaterBalance.lua, src/WinterWater.lua, tools/test/lua/SCS-275-trace_fixture.lua
-- SCS water part C (winter and snow, #275): the model itself.
-- Group names (c1, c2 ...) number the acceptance rows of the part C design; the rows are listed in the PR body.

local W = WinterWater
g_server = {}   -- the server's model
local function group(name, fn)
    local ok, err = pcall(fn)
    if not ok then T.ok(name .. " [group crashed]", false, tostring(err)) end
end
local function fresh(pack, frost)
    local w = W.new(nil)
    w.snowWaterMm, w.frostIndex = pack or 0, frost or 0
    return w
end

group("c1 one snow hour", function()
    local f = WaterBalance.timeFactor(30)
    local w = fresh()
    local rain = w:addPrecipitation(1.0, -3, f)
    T.near("c1 -3 C: pack +0.345 mm", w.snowWaterMm, 0.345, 0.001)
    T.eq("c1 -3 C: no rain", rain, 0)
    w = fresh()
    rain = w:addPrecipitation(1.0, 2, f)
    T.near("c1 +2 C: rain +0.345 mm", rain, 0.345, 0.001)
    T.eq("c1 +2 C: pack unchanged", w.snowWaterMm, 0)
    w = fresh()
    T.eq("c1 +1.0 C is still snow", w:addPrecipitation(1.0, 1.0, f), 0)
    w = fresh()
    T.eq("c1 SNOW_DUST (scale 0): nothing", w:addPrecipitation(0, -3, f) + w.snowWaterMm, 0)
end)

group("c2 melt, c3 pack loss", function()
    local function day(pack, temp)
        local w, melt = fresh(pack), 0
        for _ = 1, 24 do melt = melt + w:step(temp, 1) end
        return w, melt
    end
    local w, melt = day(30, 5)
    T.near("c2 30 mm at +5 C for a day: melt 15 mm less the loss", melt, 15, 0.05)
    T.near("c2 pack left", w.snowWaterMm, 30 - 15 - 0.4, 0.05)
    w, melt = day(10, 5)
    T.near("c2 a 10 mm pack melts whole (less the loss it had)", melt, 10, 0.3)
    T.eq("c2 pack empty", w.snowWaterMm, 0)
    w, melt = day(20, -4)
    T.near("c3 a covered day loses 0.4 mm", w.snowWaterMm, 19.6, 1e-9)
    T.eq("c3 no melt below 0", melt, 0)
    T.ok("c3 covered above 0.5 mm", w:isCovered())
    T.ok("c3 not covered at 0.5 mm", not fresh(0.5):isCovered())
end)

group("c4 frost index", function()
    local function cold(pack, days)
        local w = fresh(pack)
        for _ = 1, days do
            w.snowWaterMm = pack      -- hold the pack: this row is the index alone
            w:stepFrost(-5, 24)
        end
        return w
    end
    local w = cold(0, 30)
    T.eq("c4 30 days at -5 C reaches the cap 57", w.frostIndex, 57)
    T.ok("c4 frozen", w:isFrozen())
    local one = fresh(0); one:stepFrost(-5, 24 * 10)
    T.near("c4 10 days, below the cap", one.frostIndex, 5 * (1 - math.exp(-0.3)) / 0.03, 1e-6)
    T.ok("c4 135 mm pack: F stays near 0.1", cold(135, 30).frostIndex < 0.2)
    local a, b = fresh(0), fresh(10)
    a:stepFrost(-5, 24); b:stepFrost(-5, 24)
    T.near("c4 10 mm pack: insulation 0.60", b.frostIndex / a.frostIndex, 0.60, 0.005)
    T.ok("c4 56 is not frozen", not fresh(0, 56):isFrozen())
end)

group("c5 a long span stays finite", function()
    local w = fresh()
    w:stepFrost(-5, 168 * WaterBalance.timeFactor(1))
    T.eq("c5 -5 C over 213 real days: 57", w.frostIndex, 57)
    w:stepFrost(5, 168 * WaterBalance.timeFactor(1))
    T.eq("c5 +5 C from 57: 0", w.frostIndex, 0)
end)

group("c6 the month rule", function()
    local seg = 70 * WaterBalance.timeFactor(1)          -- 2130.8 real hours
    local trace = { { -4, 1.0 }, { 3, 0 }, { -8, 0.3 }, { 6, 0 } }
    local function run(dpp)
        local f = WaterBalance.timeFactor(dpp)
        local w, melt, out = fresh(), 0, {}
        for _, s in ipairs(trace) do
            for _ = 1, math.floor(seg / f + 0.5) do
                local _, m = w:gameHour(s[2] * 0.5, s[1], f)
                melt = melt + m
            end
            out[#out + 1] = { w.snowWaterMm, melt, w.frostIndex }
        end
        return out
    end
    local base = run(28)
    for _, dpp in ipairs({ 1, 3, 10 }) do
        local got = run(dpp)
        for i = 1, #base do
            for k, name in ipairs({ "pack", "melt", "F" }) do
                local tol = math.max(0.2, 0.01 * base[i][k])
                T.near(string.format("c6 %d dpp segment %d %s", dpp, i, name), got[i][k], base[i][k], tol)
            end
        end
    end
end)

group("c13 the Python run", function()
    local w, melt, row = fresh(), 0, 1
    for i = 0, 80 * 24 - 1 do
        local d = i / 24
        local mid = d < 20 and -9 or (d < 28 and 3 or (d < 60 and -14 or 6))
        local t = mid + 4 * math.cos(2 * math.pi * ((i % 24) - 15) / 24)
        local scale = (math.floor(i / 7) % 5 == 0) and 1 or 0
        if t <= 1.0 then w:addPrecipitation(scale, t, 1) end
        melt = melt + w:step(t, 1)
        local want = SCSC_TRACE[row]
        if want ~= nil and i + 1 == want[1] then
            local function close(a, b) return math.abs(a - b) <= math.max(0.01, 0.005 * math.abs(b)) end
            T.ok(string.format("c13 hour %d: pack %.3f/%.3f melt %.3f/%.3f F %.3f/%.3f", i + 1,
                w.snowWaterMm, want[2], melt, want[3], w.frostIndex, want[4]),
                close(w.snowWaterMm, want[2]) and close(melt, want[3]) and close(w.frostIndex, want[4]))
            row = row + 1
        end
    end
    T.eq("c13 every row compared", row - 1, #SCSC_TRACE)
end)

group("c15 the day curve", function()
    T.near("c15 peak at 15:00", W.dayCurveTemp(-5, 4, 15), 4, 1e-9)
    T.near("c15 low at 03:00", W.dayCurveTemp(-5, 4, 3), -5, 1e-9)
    T.ok("c15 -5/+4: below 0 at 09:00, above at 10:00", W.dayCurveTemp(-5, 4, 9) < 0 and W.dayCurveTemp(-5, 4, 10) > 0)
end)

group("c22 the table's shares", function()
    local function var(tMin, tMax, snow) return { weight = 1, minHours = 2, maxHours = 4,
        minTemperature = tMin, maxTemperature = tMax, rain = snow and { snowfallScale = snow } or nil } end
    local weather = { weatherObjects = { {}, {}, {}, {
        { weight = 3, variations = { var(-4, -4) } },                 -- sun, cold
        { weight = 1, variations = { var(-2, -2, 1) } },              -- snow, cold
        { weight = 1, variations = { var(4, 4, 1) } },                -- snow, mild
    } } }
    local s = W.readSeasonStats(weather, 3)
    T.near("c22 pack water per real hour", s.packMm, 0.34 * 0.2, 1e-9)
    T.near("c22 rain water per real hour", s.rainMm, 0.34 * 0.2, 1e-9)
    T.near("c22 snow scale share", s.scaleMean, 0.4, 1e-9)
    T.near("c22 melt degrees per hour", s.meltDeg, 0.2 * 4, 1e-9)
    T.eq("c22 unreadable table", W.readSeasonStats({}, 3), nil)
end)
