--!load: src/WaterBalance.lua, src/CropCoefficient.lua, src/WeatherIntegration.lua, src/SoilFineSnapshot.lua, src/CropStressModifier.lua, src/HUDOverlay.lua, src/CropConsultant.lua, src/NPCIntegration.lua, src/FinanceIntegration.lua, src/CoursePlayIntegration.lua, src/integrations/OptionScalingResolver.lua, src/ReleaseGate.lua, src/maps/CropStressValueMap.lua, src/SoilMoistureSystem.lua, src/SoilMoistureGround.lua, src/IrrigationManager.lua, src/RunoffSystem.lua, src/settings/CropStressSettings.lua, src/settings/CropStressSettingsPanel.lua, src/settings/SettingsHubBridge.lua, src/integrations/CropStressStateLedgerBridge.lua, src/integrations/CropStressNetworkSyncBridge.lua, src/integrations/CropStressMasterHUDBridge.lua, src/events/CropStressMoistureInitEvent.lua, src/events/CropStressHeatRequestEvent.lua, src/events/CropStressHeatResultEvent.lua, src/SaveLoadHandler.lua, src/gui/CsDialogLoader.lua, src/events/CropStressSettingsSyncEvent.lua, src/CropStressManager.lua, src/ui/CsRfPdaGuest.lua, gui/CropConsultantDialog.lua, gui/IrrigationScheduleDialog.lua, tools/test/lua/maint165_main_world.lua, tools/test/lua/SCS-273-world.lua, main.lua
-- SCS-274 CROP WATER USE SLOWS AS THE SOIL DRIES (part B of #261): the hourly
-- path, entered the way the game enters it. main.lua builds the manager; every
-- row runs CropStressManager:onHourlyTick (S273.tick), which polls the weather
-- double and runs SoilMoistureSystem:hourlyUpdate.
--
-- Criteria (spec part B, section 9): 4, 7, 9, 10, 12, 18, 19, 23, 24 on the
-- scalar and cell stores, the lower-layer console and the debug line (row 11).

local W = WaterBalance
local LOAM = W.SOILS.loamy
local function group(name, fn)
    local ok, err = pcall(fn)
    if not ok then T.ok(name .. " [group crashed]", false, tostring(err)) end
end

-- Crops on field 7 (the held field state; the bench has no FieldState class).
local MAIZE, POTATO, WHEAT = 5, 6, 7
local FRUITS = {
    [MAIZE]  = { name = "MAIZE", minHarvestingGrowthState = 7, maxHarvestingGrowthState = 7 },
    [POTATO] = { name = "POTATO", minHarvestingGrowthState = 9, maxHarvestingGrowthState = 9,
                 minPreparingGrowthState = 6, maxPreparingGrowthState = 6 },
    [WHEAT]  = { name = "WINTERWHEAT", minHarvestingGrowthState = 8, maxHarvestingGrowthState = 8 },
}
g_fruitTypeManager = { getFruitTypeByIndex = function(_, i) return FRUITS[i] end }
local function setCrop(fti, gs)
    S273.FIELD7.fieldState = { fruitTypeIndex = fti or 0, growthState = gs or 0, isValid = true }
end

local mgr = S273.start()
local soil = mgr.soilSystem
local function d7() return soil.fieldData[7] end
local function setTop(mm)
    local d = d7()
    d.cells, d.cellSum, d.cellCount = {}, 0, 0
    soil:setMoisture(7, W.mmToValue(mm, LOAM))
    d.soilType = "loamy"
end
local function topMm() return W.valueToMm(d7().moisture, LOAM) end
local function noon(dpp) S273.setClock(5, 5, 12, dpp or 30) end
local function night(dpp) S273.setClock(5, 5, 1, dpp or 30) end
local function sunny() S273.SKY.tMin, S273.SKY.tMax, S273.SKY.rain = 17, 30, 0 end
-- one tick that ends at the clock's hour: S273.tick advances the clock first
local function tickAt(setClock, hours)
    setClock()
    S273.advance(-(hours or 1))
    S273.tick(hours or 1)
end

group("c4 integrated Ks through the entry: one 72-hour tick = 72 one-hour ticks", function()
    setCrop(MAIZE, 5)
    sunny()
    local function run(long)
        d7().etcRing = nil
        S273.setClock(5, 4, 0, 30)
        for _ = 1, 24 do S273.tick(1) end     -- the same full p ring before both runs
        setTop(60); d7().lowerMm = 30; d7().evapDepl = LOAM.tewMm
        local taSum = 0
        if long then
            S273.tick(72); taSum = d7().lastTa
        else
            for _ = 1, 72 do S273.tick(1); taSum = taSum + d7().lastTa end
        end
        return taSum, topMm() + d7().lowerMm
    end
    local tl, wl = run(true)
    local ts, ws = run(false)
    T.ok(string.format("c4 entry: Ta %.3f (one tick) vs %.3f (72 ticks) within 0.5 %%", tl, ts),
        tl > 0 and math.abs(tl - ts) / ts < 0.005)
    T.ok(string.format("c4 entry: root-zone water %.2f vs %.2f mm", wl, ws), math.abs(wl - ws) < 0.5)
end)

group("c7 two layers", function()
    -- (a) drainage from the top of a maize field fills the empty lower layer
    setCrop(MAIZE, 5)
    sunny()
    setTop(LOAM.tawMm + 20); d7().lowerMm = 0; d7().evapDepl = 0
    local before = topMm() + d7().lowerMm
    tickAt(function() night(1) end, 1)
    local drained = LOAM.tawMm + 20 - topMm()
    T.ok(string.format("c7 a night hour at 1 day per month drains %.2f of the 20 mm", drained), drained > 18)
    T.near("c7 the drained water is in the lower layer", d7().lowerMm, drained, 1e-6)
    T.near("c7 no water lost at night (no demand)", topMm() + d7().lowerMm, before, 1e-6)
    -- (b) a potato field's lower layer does not change over 100 hours of transpiration
    setCrop(POTATO, 4)
    setTop(120); d7().lowerMm = 40; d7().evapDepl = LOAM.tewMm
    local tp = 0
    S273.setClock(5, 5, 0, 30)
    for _ = 1, 100 do S273.tick(1); tp = tp + d7().lastTp end
    T.ok(string.format("c7 potato transpired %.1f mm over 100 hours", tp), tp > 10)
    T.near("c7 potato: the lower layer does not move", d7().lowerMm, 40, 1e-9)
    -- (c) maize -> potato -> maize: no water appears or vanishes, the published value does not jump
    setCrop(MAIZE, 5)
    setTop(100); d7().lowerMm = 50
    local v0, w0 = d7().moisture, topMm() + d7().lowerMm
    setCrop(POTATO, 4); tickAt(function() night(30) end, 1)
    setCrop(MAIZE, 5); tickAt(function() night(30) end, 1)
    T.near("c7 crop changes keep top + lower mm", topMm() + d7().lowerMm, w0, 1e-6)
    T.near("c7 crop changes keep the published value", d7().moisture, v0, 1e-9)
end)

group("c9 spec D interface: two cells at Ks 1 and 0.5", function()
    setCrop(POTATO, 4)     -- 1.0 m: no lower layer
    sunny()
    setTop(150); d7().lowerMm = 0; d7().evapDepl = LOAM.tewMm
    -- fill the p ring with this noon hour's own value, so p is the same next tick
    for _ = 1, 24 do tickAt(function() noon(30) end, 1); setTop(150); d7().evapDepl = LOAM.tewMm end
    local p = d7().lastP
    local limit = (1 - p) * LOAM.tawMm
    local d = d7()
    d.cells = { [1] = { [1] = { moisture = W.mmToValue(150, LOAM) } },
                [2] = { [1] = { moisture = W.mmToValue(0.5 * limit, LOAM) } } }
    d.cellCount, d.cellSum = 2, d.cells[1][1].moisture + d.cells[2][1].moisture
    local seen = nil
    local realHourly = mgr.stressModifier.hourlyUpdate
    mgr.stressModifier.hourlyUpdate = function(sm, ...)
        seen = { tp = soil.fieldData[7].lastTp, ta = soil.fieldData[7].lastTa }
        return realHourly(sm, ...)
    end
    tickAt(function() noon(30) end, 1)
    mgr.stressModifier.hourlyUpdate = realHourly
    local ratio = d.lastTa / d.lastTp
    T.ok(string.format("c9 field Ta / Tp %.3f = 0.75 (cells at Ks 1 and 0.5)", ratio), math.abs(ratio - 0.75) < 0.01)
    T.ok("c9 the stress hour reads this tick's Tp and Ta", seen ~= nil and seen.tp == d.lastTp and seen.ta == d.lastTa
        and seen.tp > 0)
    T.near("c9 Ks published as Ta / Tp", d.lastKs, ratio, 1e-12)
    d.cells, d.cellCount, d.cellSum = {}, 0, 0
end)

group("c26 the ground with no cell (#282) steps with its own Ks, the field value follows", function()
    setCrop(POTATO, 4)     -- 1.0 m: no lower layer
    sunny()
    setTop(150); d7().lowerMm = 0; d7().evapDepl = LOAM.tewMm
    for _ = 1, 24 do tickAt(function() noon(30) end, 1); setTop(150); d7().evapDepl = LOAM.tewMm end
    local limit = (1 - d7().lastP) * LOAM.tawMm
    local d = d7()
    local cs = soil:getCellSize()
    local cellMm, bgMm = 150, 0.5 * limit
    d.cells = { [1] = { [1] = { moisture = W.mmToValue(cellMm, LOAM) } } }
    d.cellCount, d.cellSum = 1, d.cells[1][1].moisture
    d.background = W.mmToValue(bgMm, LOAM)
    d.areaM2 = 10 * cs * cs
    d.moisture = soil:_zoneAggregate(d, d.background)
    tickAt(function() noon(30) end, 1)
    local cellLoss = cellMm - W.valueToMm(d.cells[1][1].moisture, LOAM)
    local bgLoss = bgMm - W.valueToMm(d.background, LOAM)
    T.ok(string.format("c26 the background lost water (%.3f mm)", bgLoss), bgLoss > 0)
    T.ok(string.format("c26 the background at Ks < 1 lost less than the cell at Ks 1 (%.3f < %.3f mm)", bgLoss, cellLoss),
        bgLoss < cellLoss)
    T.ok(string.format("c26 field Ks %.3f follows the ground (Ks < 1 on 90 percent of the area), not the one cell", d.lastKs),
        d.lastKs < 0.75)
    T.near("c26 the field value is the area-weighted mean of the cell and the background", d.moisture,
        (d.cellSum * cs * cs + d.background * (d.areaM2 - cs * cs)) / d.areaM2, 1e-9)
    d.cells, d.cellCount, d.cellSum, d.background, d.areaM2 = {}, 0, 0, nil, nil
end)

group("c27 root-zone water never exceeds the root-zone capacity (saturated ground)", function()
    setCrop(POTATO, 4)
    setTop(LOAM.tawMm + 100); d7().lowerMm = 0
    local fw = mgr:getFieldWater(7)
    T.ok(string.format("c27 saturated: top %.1f mm of the field, root zone %.1f of %.1f mm", topMm(), fw.rootZoneMm, fw.rootZoneTawMm),
        topMm() > LOAM.tawMm and fw.rootZoneMm <= fw.rootZoneTawMm + 1e-9)
    setCrop(MAIZE, 5)
    d7().lowerMm = W.lowerTawMm(LOAM); d7().rootDeep = true
    fw = mgr:getFieldWater(7)
    T.ok(string.format("c27 deep crop, full lower layer: %.1f of %.1f mm", fw.rootZoneMm, fw.rootZoneTawMm),
        fw.rootZoneMm <= fw.rootZoneTawMm + 1e-9)
end)

group("c10 part C flags", function()
    setCrop(MAIZE, 5)
    sunny()
    setTop(100); d7().lowerMm = 50; d7().evapDepl = 5
    soil:setWinterTick({ snowCover = true, frozen = false, meltMm = 0 })
    tickAt(function() noon(30) end, 1)
    T.ok("c10 snow cover: Tp 0 and Ta 0 for spec D's sums", d7().lastTp == 0 and d7().lastTa == 0)
    T.near("c10 snow cover: no water use", topMm(), 100, 1e-6)
    T.near("c10 snow cover: De does not move", d7().evapDepl, 5, 1e-9)
    tickAt(function() noon(30) end, 1)
    T.ok("c10 the flags hold one tick only", d7().lastTp > 0)
    setTop(LOAM.tawMm + 30); d7().lowerMm = 10
    S273.SKY.rain = 1
    soil:setWinterTick({ snowCover = false, frozen = true, meltMm = 0 })
    tickAt(function() noon(30) end, 1)
    T.near("c10 frozen: no drainage and the rain runs off", topMm(), LOAM.tawMm + 30, 1e-6)
    T.near("c10 frozen: the lower layer does not fill", d7().lowerMm, 10, 1e-9)
    T.ok("c10 frozen: the rain is runoff", d7().lastRunoff > 0 and d7().lastTp == 0)
    S273.SKY.rain = 0
    setTop(60)
    soil:setWinterTick({ snowCover = false, frozen = false, meltMm = 12 })
    tickAt(function() night(30) end, 1)
    T.near("c10 melt water from part C joins the water in", topMm(), 72, 1e-6)
end)

group("c18 mass balance through the entry", function()
    setCrop(MAIZE, 5)
    for _, k in ipairs({ { top = 150, lower = 20, rain = 1, hour = 12 }, { top = 40, lower = 60, rain = 0, hour = 13 },
                         { top = 300, lower = 70, rain = 0.5, hour = 3 } }) do
        S273.SKY.tMin, S273.SKY.tMax, S273.SKY.rain = 17, 30, k.rain
        setTop(k.top); d7().lowerMm = k.lower; d7().evapDepl = 10
        local w0 = topMm() + d7().lowerMm
        tickAt(function() S273.setClock(5, 5, k.hour, 10) end, 1)
        local inMm = W.rainMm(k.rain, k.rain > 0, 0, 0, 1, W.timeFactor(10))
        local d = d7()
        local budget = inMm - d.lastRunoff - d.lastE - d.lastTa - d.lastDrainOut
        T.near(string.format("c18 top %d lower %d rain %.1f: change = in - runoff - E - Ta - drainage out", k.top, k.lower, k.rain),
            topMm() + d.lowerMm - w0, budget, 1e-6)
    end
    S273.SKY.rain = 0
    -- rain on a field with De 15 mm adds its full mm to the top layer
    setCrop(nil)
    setTop(60); d7().evapDepl = 15
    S273.SKY.rain = 1
    tickAt(function() night(30) end, 1)
    local rain = W.rainMm(1, true, 0, 0, 1, W.timeFactor(30))
    T.near("c18 rain on De 15 mm: the top layer gains all of it", topMm(), 60 + rain, 1e-6)
    T.near("c18 and De falls by the rain", d7().evapDepl, math.max(0, 15 - rain), 1e-9)
    S273.SKY.rain = 0
end)

group("c19 area weighting: a strip drains into the lower layer by its share", function()
    setCrop(nil)
    tickAt(function() night(1) end, 1)       -- settle the calendar first (no day boundary in the row)
    local d = d7()
    d.cells, d.cellCount, d.cellSum = {}, 0, 0
    for cx = 1, 20 do d.cells[cx] = { [1] = { moisture = 0.6 } }; d.cellCount = d.cellCount + 1; d.cellSum = d.cellSum + 0.6 end
    -- one cell in twenty (5 %) with water above field capacity that drains about 10 mm
    local excess = 10 / (1 - math.exp(-W.timeFactor(1) / LOAM.drainTauHours))
    d.cells[1][1].moisture = W.mmToValue(LOAM.tawMm + excess, LOAM)
    d.lowerMm = 0
    tickAt(function() night(1) end, 1)
    local cellDrain = LOAM.tawMm + excess - W.valueToMm(d.cells[1][1].moisture, LOAM)
    T.near("c19 the strip drained 10 mm", cellDrain, 10, 1e-6)
    T.near("c19 lowerMm rose by 0.5 mm (10 mm x 5 %), not 10", d.lowerMm, 0.5, 1e-6)
    d.cells, d.cellCount, d.cellSum = {}, 0, 0
end)

group("c23 the root zone follows the crop", function()
    sunny()
    for _, c in ipairs({ { WHEAT, 5, true, "winter wheat" }, { POTATO, 4, false, "potato" } }) do
        setCrop(c[1], c[2])
        setTop(50); d7().lowerMm = 60; d7().evapDepl = LOAM.tewMm
        S273.setClock(5, 5, 0, 30)
        for _ = 1, 48 do S273.tick(1) end
        if c[3] then
            T.ok(string.format("c23 %s draws the lower layer (%.2f mm left of 60)", c[4], d7().lowerMm), d7().lowerMm < 59)
        else
            T.near("c23 potato leaves the lower layer alone", d7().lowerMm, 60, 1e-9)
        end
    end
end)

group("c24 organic matter scales E only", function()
    setCrop(MAIZE, 3)     -- part cover: both Tp and E
    sunny()
    local sf = mgr.soilFertilizerIntegration
    local realMod = sf.getFieldEvapMod
    local function run(mod, top)
        sf.getFieldEvapMod = (mod ~= nil) and function() return mod end or realMod
        setTop(top); d7().lowerMm = 30; d7().evapDepl = 0; d7().etcRing = nil
        tickAt(function() noon(30) end, 1)
        return d7().lastTp, d7().lastKs, d7().lastE
    end
    local tp1, ks1, e1 = run(nil, 150)
    local tp2, ks2, e2 = run(0.5, 150)
    local _, ksDry1 = run(nil, 40)
    local _, ksDry2 = run(0.5, 40)
    sf.getFieldEvapMod = realMod
    T.near("c24 Tp unchanged by the organic-matter modifier", tp2, tp1, 1e-12)
    T.near("c24 Ks unchanged by it on a wet field", ks2, ks1, 1e-12)
    T.near("c24 E x 0.5", e2, e1 * 0.5, 1e-9)
    T.ok(string.format("c24 on a dry field less evaporation leaves more water for the crop (Ks %.3f >= %.3f)", ksDry2, ksDry1),
        ksDry2 >= ksDry1)
end)

group("c12 forecast equals the hourly path", function()
    setCrop(MAIZE, 5)
    S273.SKY.tMin, S273.SKY.tMax, S273.SKY.rain = 17.0, 26.1, 0   -- the summer window the forecast uses
    local realRead = WeatherIntegration.readSeasonRainMm
    WeatherIntegration.readSeasonRainMm = function() return 0, 0 end
    local realProb = WeatherIntegration.SEASON_RAIN_PROB
    WeatherIntegration.SEASON_RAIN_PROB = { [0] = 0, [1] = 0, [2] = 0, [3] = 0 }   -- a dry spell: no rain in either path
    setTop(70); d7().lowerMm = 30; d7().evapDepl = LOAM.tewMm
    S273.setClock(5, 5, 0, 30)
    for _ = 1, 24 do S273.tick(1) end           -- fill the p ring
    setTop(70); d7().lowerMm = 30; d7().evapDepl = LOAM.tewMm
    local proj = mgr.weatherIntegration:getMoistureForecast(7, 3)
    local hourly, minKs = {}, 1
    for day = 1, 3 do
        for _ = 1, 24 do S273.tick(1); minKs = math.min(minKs, d7().lastKs) end
        hourly[day] = d7().moisture
    end
    WeatherIntegration.readSeasonRainMm = realRead
    WeatherIntegration.SEASON_RAIN_PROB = realProb
    for day = 1, 3 do
        T.ok(string.format("c12 day %d: forecast %.4f vs hourly path %.4f (within 2 %%)", day, proj[day], hourly[day]),
            math.abs(proj[day] - hourly[day]) / hourly[day] < 0.02)
    end
    T.ok(string.format("c12 the dry spell stresses the crop (lowest Ks %.3f)", minKs), minKs < 1)
end)

group("console csSetLowerWater and the debug line", function()
    setCrop(MAIZE, 5)
    S273.quiet(function() mgr:consoleSetLowerWater("7", "33.5") end)
    T.near("console sets the lower layer", d7().lowerMm, 33.5, 1e-12)
    S273.quiet(function() mgr:consoleSetLowerWater("7", "500") end)
    T.near("console clamps to the layer's TAW", d7().lowerMm, 77.5, 1e-12)
    mgr.debugMode = true
    S273.LOG = {}
    tickAt(function() noon(30) end, 1)
    mgr.debugMode = false
    T.ok("debug line: Kcb, h, few, Ke, De, p, etcDay, Tp, Ta, Ks, top and lower mm",
        S273.logCount("Kcb [%d.]+, h [%d.]+, few [%d.]+, Ep [%d.]+ mm, E [%d.]+ mm, De [%d.]+ mm, p [%d.]+, etcDay [%d.]+ mm, "
            .. "Tp [%d.]+ mm, Ta [%d.]+ mm, Ks [%d.]+") >= 1 and S273.logCount("lower [%d.]+ mm") >= 1)
end)

group("surface layer: positional and field-wide irrigation wet it by share; drip does not", function()
    setCrop(MAIZE, 5)
    S273.FIELD7.areaHa = 1.0
    setTop(100); d7().evapDepl = 10
    local cell = soil:getCellSize()
    local share = cell * cell / 10000
    IrrigationManager.applySystemWater(soil, { type = "pivot" }, 7, 150, 150, 20)
    T.near("De falls by the pivot water's field-mean mm", d7().evapDepl, 10 - 20 * share, 1e-9)
    d7().evapDepl = 10
    IrrigationManager.applySystemWater(soil, { type = "drip" }, 7, 150, 150, 20)
    T.near("drip water does not wet the surface layer", d7().evapDepl, 10, 1e-12)
    T.ok("the drip flag is cleared after the write", soil.dripWrite == nil)
    -- field-wide system water: the drip share does not lower De
    S273.SKY.rain = 0
    for _, drip in ipairs({ true, false }) do
        setTop(100); d7().evapDepl = 10
        soil:onIrrigationStarted({ fieldId = 7, ratePerHour = 0.01, drip = drip })
        tickAt(function() night(30) end, 1)
        soil:onIrrigationStopped({ fieldId = 7, ratePerHour = 0.01, drip = drip })
        if drip then
            T.near("field-wide drip water: De unchanged at night", d7().evapDepl, 10, 1e-9)
        else
            T.ok("field-wide pivot water lowers De", d7().evapDepl < 10)
        end
    end
    T.ok("the drip share is cleared when the system stops", soil.irrigationGainsDrip[7] == nil)
    S273.FIELD7.areaHa = nil
end)

group("c9b Tp and Ta are span totals in mm (f counted once)", function()
    setCrop(MAIZE, 5)
    sunny()
    setTop(150); d7().lowerMm = 77.5; d7().evapDepl = LOAM.tewMm
    tickAt(function() noon(1) end, 1)
    local d = d7()
    T.ok(string.format("c9b a wet field at 1 day per month: Ta %.3f = Tp %.3f", d.lastTa, d.lastTp),
        d.lastTp > 1 and math.abs(d.lastTa - d.lastTp) < 1e-9)
end)

group("review: Ks in an hour with no demand comes from the stored water", function()
    setCrop(MAIZE, 5)
    sunny()
    setTop(15); d7().lowerMm = 0; d7().evapDepl = LOAM.tewMm
    tickAt(function() night(30) end, 1)
    local d = d7()
    T.ok(string.format("r1 a dry field at night is not at Ks 1 (Ks %s, Tp %s)", tostring(d.lastKs), tostring(d.lastTp)),
        d.lastTp == 0 and d.lastKs < 0.5)
    setTop(150); d.lowerMm = 77.5
    tickAt(function() night(30) end, 1)
    T.near("r1 a wet field at night: Ks 1", d7().lastKs, 1, 1e-12)
end)

group("review: no current value, no lower-layer start", function()
    local d = { soilType = "loamy", aggregateState = "UNAVAILABLE" }
    soil:_ensureLowerLayer(99, d, LOAM)
    T.eq("r2 the lower layer is left unset", d.lowerMm, nil)
end)

group("review: the forecast keeps drip water off the surface layer", function()
    setCrop(MAIZE, 2)
    sunny()
    local mgr = soil.manager
    local im = mgr.irrigationManager
    local real = im.getIrrigationRateForField
    im.getIrrigationRateForField = function() return 0.002 end
    local function run(drip)
        setTop(80); d7().lowerMm = 20; d7().evapDepl = LOAM.tewMm
        soil.irrigationGains[7] = 0.002
        soil.irrigationGainsDrip[7] = drip
        noon(3)
        local p = mgr.weatherIntegration:getMoistureForecast(7, 3)
        return p and p[3]
    end
    local sprinkler, drip = run(0), run(0.002)
    im.getIrrigationRateForField = real
    soil.irrigationGains[7], soil.irrigationGainsDrip[7] = nil, nil
    T.ok(string.format("r3 drip leaves more water than sprinklers (%s against %s)", tostring(drip), tostring(sprinkler)),
        type(drip) == "number" and type(sprinkler) == "number" and drip > sprinkler + 1e-6)
end)

T.summary()
