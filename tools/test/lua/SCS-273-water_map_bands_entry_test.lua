--!load: src/WaterBalance.lua, src/maps/CropStressValueMap.lua, tools/test/lua/f245_harness.lua, src/integrations/OptionScalingResolver.lua, src/ReleaseGate.lua, src/WeatherIntegration.lua, src/SoilMoistureSystem.lua, src/SoilMoistureGround.lua, src/SaveLoadHandler.lua, src/CropStressManager.lua
-- SCS-273 FIELD WATER IN MILLIMETRES on the 2 m value map (spec part A, section 2
-- "Per pixel and per cell", wiring row 8c, criteria 18 and 19, probe P3).
--
-- The engine is the F245 pixel-grid harness under the REAL CropStressValueMap. Its
-- executeAdd clamps at raw 0 and 255, which is what the engine does (probe P3,
-- 2026-12-06). Raw 0 is SCS's "no data" value, so a loss larger than a pixel's
-- water must leave the pixel at raw 1 (published 0), not skip it and not make a
-- hole. Every row enters through SoilMoistureSystem:hourlyUpdate, the door
-- CropStressManager:onHourlyTick calls, with a real WeatherIntegration polling the
-- engine double.

local function group(name, fn)
    local ok, err = pcall(fn)
    if not ok then T.ok(name .. " [group raised: " .. tostring(err) .. "]", false) end
end
local function quiet(fn)
    local realPrint = print
    print = function() end
    local ok, err = pcall(fn)
    print = realPrint
    if not ok then error(err, 0) end
end

local W = WaterBalance
local DEF = CropStressValueMap.LAYER_DEF
local rawOf = F245H.rawOf
local function decode(r) return CropStressValueMap._decode(r, DEF) end
local FCR = rawOf(0.8)

local SKY = { tMin = 17, tMax = 17, rain = 0 }
local env = g_currentMission.environment
env.daylight = { latitude = 40.6 }
env.weather = {
    getCurrentMinMaxTemperatures = function() return SKY.tMin, SKY.tMax end,
    getCurrentTemperature = function() return (SKY.tMin + SKY.tMax) / 2 end,
    getRainFallScale = function() return SKY.rain end,
    getHailFallScale = function() return 0 end,
    getSnowFallScale = function() return 0 end,
}
env.currentPeriod, env.currentDayInPeriod, env.currentHour, env.daysPerPeriod = 4, 15, 12, 30
env.currentMonotonicDay, env.currentSeason = 100, 1

local function pixel(grid, wx, wz)
    local half = grid.size / 2
    return grid.raw[(wx + half - 0.5) * grid.size + (wz + half - 0.5) + 1] or 0
end

local function newWorld()
    local sys, vm, grid, mgr = F245H.newSystem({ size = 64 })
    local wi = WeatherIntegration.new(mgr)
    mgr.weatherIntegration = wi
    local field = F245H.square(-8, -8, 8, 8)
    local d = F245H.addField(sys, 1, field, 0.45)
    F245H.paint(grid, -8, -8, 8, 8, rawOf(0.45))
    -- A Rainstar strip at 0.95 inside the field.
    F245H.paint(grid, -8, -8, -5, 8, rawOf(0.95))
    d.aggregateDirty = true
    return sys, vm, grid, wi, d
end

local function hour(sys, wi, n)
    quiet(function()
        wi:update()
        sys:hourlyUpdate(wi, n or 1)
    end)
end

group("M18 a wet strip drains, the rest of the field does not", function()
    local sys, _, grid, wi = newWorld()
    env.daysPerPeriod = 30
    SKY.tMin, SKY.tMax, SKY.rain = 17, 17, 0   -- a flat window: no demand
    local f = W.timeFactor(30)
    local hours = 0
    while pixel(grid, -6.5, 0.5) > FCR and hours < 200 do
        hour(sys, wi, 1)
        hours = hours + 1
    end
    local realHours = hours * f
    T.ok("M18 a strip at 0.95 falls to field capacity within 1-3 real days",
        realHours >= 24 and realHours <= 72, string.format("%.1f real hours", realHours))
    T.ok("M18 and is then below 0.8 on the published scale", decode(pixel(grid, -6.5, 0.5)) < 0.8)
    T.eq("M18 pixels at 0.45 do not move from drainage", pixel(grid, 3.5, 3.5), rawOf(0.45))
    T.eq("M18 the strip never drains below field capacity", pixel(grid, -6.5, 0.5), FCR)
end)

group("M18b at short months a strip drains in fewer game hours, the same real hours", function()
    local sys, _, grid, wi = newWorld()
    env.daysPerPeriod = 3
    SKY.tMin, SKY.tMax = 17, 17
    local f = W.timeFactor(3)
    local hours = 0
    while pixel(grid, -6.5, 0.5) > FCR and hours < 200 do
        hour(sys, wi, 1)
        hours = hours + 1
    end
    T.ok("M18b 3 days per period: within 1-3 real days too", hours * f >= 20 and hours * f <= 80,
        string.format("%d game hours, %.1f real hours", hours, hours * f))
    T.eq("M18b the field at 0.45 has not moved", pixel(grid, 3.5, 3.5), rawOf(0.45))
    env.daysPerPeriod = 30
end)

group("M18c a loss larger than a pixel's water leaves it at 0, not skipped", function()
    local sys, _, grid, wi, d = newWorld()
    F245H.paint(grid, 0, 0, 8, 8, 3)        -- raw 3: about 1.5 mm of water
    F245H.paint(grid, -4, 0, -1, 8, 20)     -- raw 20: about 14.5 mm
    env.daysPerPeriod = 1                   -- f 30.44: one game hour at noon takes about 15 mm
    SKY.tMin, SKY.tMax = 17, 26
    env.currentHour = 13
    hour(sys, wi, 1)
    T.eq("M18c a pixel with less water than the loss is at raw 1 (published 0)", pixel(grid, 3.5, 3.5), 1)
    T.ok("M18c no field pixel became raw 0 (no data)", F245H.count(grid, 0) == 0
        or pixel(grid, 3.5, 3.5) ~= 0)
    local zero = 0
    for px = -8, 7 do for pz = -8, 7 do
        if pixel(grid, px + 0.5, pz + 0.5) == 0 then zero = zero + 1 end
    end end
    T.eq("M18c no pixel inside the field is raw 0", zero, 0)
    T.ok("M18c a pixel with more water than the loss loses the loss", pixel(grid, -2.5, 3.5) < 20
        and pixel(grid, -2.5, 3.5) > 1, tostring(pixel(grid, -2.5, 3.5)))
    T.ok("M18c the field value is re-read from the map after the bands moved",
        math.abs(d.moisture - select(2, sys.valueMap:readAverageOfPolygons(sys:_getCompleteFieldPolygons(1)))) < 1e-9)
    env.daysPerPeriod, env.currentHour = 30, 12
end)

group("M19 a gain that crosses field capacity on the map", function()
    local sys, _, grid, wi = newWorld()
    F245H.paint(grid, -8, -8, 8, 8, rawOf(0.78))
    F245H.paint(grid, -8, -8, -7, 8, rawOf(0.9))   -- a strip above FC
    -- 30 days per period: one hour's drainage of the water above FC is below one
    -- raw step there, so it waits in the band's carry and the crossing shows alone.
    env.daysPerPeriod = 30
    env.currentHour = 2                     -- night: no demand
    SKY.tMin, SKY.tMax = 17, 26
    local f = W.timeFactor(30)
    SKY.rain = 10 / (2.3 * f)               -- 10 mm in the hour
    hour(sys, wi, 1)
    SKY.rain = 0
    local soil = W.SOILS.loamy
    local exact = W.addMm(decode(rawOf(0.78)), 10, soil)
    local got = pixel(grid, 0.5, 0.5)
    T.ok("M19 10 mm into a loam pixel at 0.78 ends within one raw step of 0.80 + 0.2 x (10 - 3.9) / 213",
        math.abs(got - rawOf(exact)) <= 1, string.format("raw %d vs %d", got, rawOf(exact)))
    T.ok("M19 the pixel is above field capacity", got > FCR, tostring(got))
    -- Above FC one raw step holds 213 / 51 mm: 10 mm is two whole steps there (and the
    -- hour's drainage of that band takes about as much back).
    local strip = pixel(grid, -7.5, 0.5)
    T.ok("M19 a pixel already above FC moves by its own band's steps (at most +2)", strip >= rawOf(0.9) - 3
        and strip <= rawOf(0.9) + 2, tostring(strip))
    env.currentHour = 12
end)

group("M20 the same rules on a parcel of two fields (the union mask)", function()
    local sys, vm, grid, mgr = F245H.newSystem({ size = 64 })
    local wi = WeatherIntegration.new(mgr)
    local a, b = F245H.square(-8, -8, 0, 8), F245H.square(2, -8, 10, 8)
    sys.fieldData[1] = { fieldId = 1, moisture = 0.45, soilType = "loamy", cells = {}, cellSum = 0,
        cellCount = 0, aggregateState = "CURRENT", aggregateDirty = true, centerX = 0, centerZ = 0 }
    sys._fieldVerts[1] = { vx = a.vx, vz = a.vz, n = a.n }
    local realPolys = sys._getCompleteFieldPolygons
    sys._getCompleteFieldPolygons = function(self, fid)
        if fid == 1 then return { a, b } end
        return realPolys(self, fid)
    end
    F245H.paint(grid, -8, -8, 10, 8, 3)
    F245H.paint(grid, 0.5, -8, 1.5, 8, 50)  -- the gap between the two fields: another field's pixels
    env.daysPerPeriod = 1
    env.currentHour = 13
    SKY.tMin, SKY.tMax = 17, 26
    hour(sys, wi, 1)
    T.eq("M20 field A's pixel floors at raw 1", pixel(grid, -3.5, 0.5), 1)
    T.eq("M20 field B's pixel floors at raw 1", pixel(grid, 5.5, 0.5), 1)
    T.eq("M20 the gap between them (another field's pixels) is not written", pixel(grid, 1.5, 0.5), 50)
    env.daysPerPeriod, env.currentHour = 30, 12
end)

group("M21 the parcel delta door floors too (probe P3)", function()
    local _, vm, grid = F245H.newSystem({ size = 64 })
    local a, b = F245H.square(-8, -8, 0, 8), F245H.square(2, -8, 10, 8)
    F245H.paint(grid, -8, -8, 10, 8, 3)
    F245H.paint(grid, 5, -8, 10, 8, 40)
    local UPR = CropStressValueMap._unitsPerRaw(DEF)
    vm:applyDeltaToPolygons({ a, b }, -10 * UPR)
    T.eq("M21 a loss larger than the value sets raw 1 on the union, never 0 and never skipped", pixel(grid, -3.5, 0.5), 1)
    T.eq("M21 the rest moves by the loss", pixel(grid, 7.5, 0.5), 30)
    vm:applyDeltaToPolygon(a.vx, a.vz, a.n, 300 * UPR)
    T.eq("M21 a gain past the top clamps at raw 255", pixel(grid, -3.5, 0.5), 255)
end)

group("M22 the old-save reset repaints the map (a map loaded from its own image)", function()
    local sys, _, grid = newWorld()
    F245H.paint(grid, -8, -8, 8, 8, rawOf(0.3))       -- an old-model image
    sys.valueMap.loadedFromSave = true
    local fake = { soilSystem = sys, saveLoad = { getLoadedWaterModel = function() return nil end },
                   stressModifier = { fieldStress = { [1] = 0.4 } } }
    local savedServer, savedValid, savedSeason = g_server, g_currentMission.missionInfo.isValid, env.currentSeason
    g_server = g_server or {}
    g_currentMission.missionInfo.isValid = true
    env.currentSeason = 2                               -- summer (1-based): start 0.50
    local reset
    quiet(function() reset = CropStressManager.resetOldWaterModel(fake) end)
    T.ok("M22 [reached] the reset ran", reset == true)
    T.eq("M22 every pixel of the field is the season start", pixel(grid, 3.5, 3.5), rawOf(0.5))
    T.eq("M22 the strip too", pixel(grid, -6.5, 0.5), rawOf(0.5))
    T.eq("M22 and the stress is cleared", fake.stressModifier.fieldStress[1], 0)
    g_server, g_currentMission.missionInfo.isValid, env.currentSeason = savedServer, savedValid, savedSeason
end)

group("M23 a saturated pixel sheds water, it does not keep it pending", function()
    local sys, vm, grid = newWorld()
    F245H.paint(grid, -8, -8, 8, 8, 255)
    quiet(function() sys:applyWaterAtCell(1, 0.5, 0.5, 50) end)
    local px, pz = vm:worldToPixel(0.5, 0.5)
    local pend = sys._mapWaterPending[1] and sys._mapWaterPending[1][px * 4096 + pz]
    T.eq("M23 the pixel stays at saturation", pixel(grid, 0.5, 0.5), 255)
    T.eq("M23 and nothing is kept pending for it", pend, 0)
end)

group("M24 a refusal after some bands moved does not count the water twice", function()
    local sys, vm, grid, wi, d = newWorld()
    F245H.paint(grid, -8, -8, 8, 8, 3)
    vm.modifier.executeAdd = function() error("refused") end
    env.daysPerPeriod, env.currentHour = 1, 13
    SKY.tMin, SKY.tMax = 17, 26
    hour(sys, wi, 1)
    T.eq("M24 [reached] the floor set ran before the add was refused", pixel(grid, 3.5, 3.5), 1)
    local stepB = W.rawSteps(W.SOILS.loamy, 1, FCR, 255)
    T.ok("M24 the carry keeps only the plan's sub-step remainder", math.abs(d.mapPending or 0) < stepB,
        tostring(d.mapPending))
    env.daysPerPeriod, env.currentHour = 30, 12
end)
