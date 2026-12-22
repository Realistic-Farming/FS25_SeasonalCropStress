--!load: src/WaterBalance.lua, src/CropCoefficient.lua, src/WeatherIntegration.lua, src/SoilFineSnapshot.lua, src/CropStressModifier.lua, src/HUDOverlay.lua, src/CropConsultant.lua, src/NPCIntegration.lua, src/FinanceIntegration.lua, src/CoursePlayIntegration.lua, src/integrations/OptionScalingResolver.lua, src/ReleaseGate.lua, src/maps/CropStressValueMap.lua, src/SoilMoistureSystem.lua, src/SoilMoistureGround.lua, src/IrrigationManager.lua, src/RunoffSystem.lua, src/settings/CropStressSettings.lua, src/settings/CropStressSettingsPanel.lua, src/settings/SettingsHubBridge.lua, src/integrations/CropStressStateLedgerBridge.lua, src/integrations/CropStressNetworkSyncBridge.lua, src/integrations/CropStressMasterHUDBridge.lua, src/events/CropStressMoistureInitEvent.lua, src/events/CropStressHeatRequestEvent.lua, src/events/CropStressHeatResultEvent.lua, src/SaveLoadHandler.lua, src/gui/CsDialogLoader.lua, src/events/CropStressSettingsSyncEvent.lua, src/CropStressManager.lua, src/ui/CsRfPdaGuest.lua, gui/CropConsultantDialog.lua, gui/IrrigationScheduleDialog.lua, tools/test/lua/maint165_main_world.lua, tools/test/lua/SCS-273-world.lua, tools/test/lua/SCS-274-trace_fixture.lua, main.lua
-- SCS water part D (#261): the drought loss from the crop's transpiration
-- shortfall (FAO-33 Ky on part B's Tp and Ta), entered the way the game enters
-- it: CropStressManager:onHourlyTick (S273.tick: the real soil hour of parts A
-- to C, then the stress hour), the harvest hook main.lua installs on
-- Cutter.processCutterArea, the settings owner and the settings sync event,
-- the console command, both save surfaces and the restore barrier, and the
-- consultant's hourly evaluation.
-- Not here: land ownership (SCS-water-D2-land_entry_test.lua), the Ks and the daily
-- ETc (part B's own bar), the in-game run, the mutation battery, and Market Dynamics.

local W = WaterBalance
local LOAM = W.SOILS.loamy
local q = S273.quiet
local function group(name, fn)
    local ok, err = pcall(fn)
    if not ok then T.ok(name .. " [group crashed]", false, tostring(err)) end
end

-- The engine's cutter: each pass adds 10 multiplier units (main.lua wraps it).
Cutter.processCutterArea = function(vehicle, _workArea, _dt)
    local p = vehicle.spec_cutter.workAreaParameters
    p.lastMultiplierArea = p.lastMultiplierArea + 10
    return 10, 10
end
local function cut()
    local vehicle = { spec_cutter = { workAreaParameters = { lastMultiplierArea = 0 } } }
    Cutter.processCutterArea(vehicle, { start = { x = 150, z = 150 } }, 16)
    return vehicle.spec_cutter.workAreaParameters.lastMultiplierArea
end

-- Crops on field 7 (the held field state; the bench has no FieldState class).
local MAIZE, POTATO, WHEAT, SILAGE, CORN, MIXED, RICE, SOY = 5, 6, 7, 9, 10, 11, 12, 13
local FRUITS = {
    -- cut states 9 and 10 (#264: only a drop from a cut, rolled-cut or withered state is a regrowth)
    [MAIZE]  = { name = "MAIZE", minHarvestingGrowthState = 7, maxHarvestingGrowthState = 7,
                 cutStates = { [9] = true, [10] = true },
                 getIsCut = function(self, st) return self.cutStates[st] ~= nil end },
    [POTATO] = { name = "POTATO", minHarvestingGrowthState = 9, maxHarvestingGrowthState = 9,
                 minPreparingGrowthState = 6, maxPreparingGrowthState = 6 },
    [WHEAT]  = { name = "WINTERWHEAT", minHarvestingGrowthState = 8, maxHarvestingGrowthState = 8 },
    [SILAGE] = { name = "SILAGEMAIZE", minHarvestingGrowthState = 7, maxHarvestingGrowthState = 7 },
    [CORN]   = { name = "CORN", minHarvestingGrowthState = 7, maxHarvestingGrowthState = 7 },
    [MIXED]  = { name = "Maize", minHarvestingGrowthState = 7, maxHarvestingGrowthState = 7 },
    [RICE]   = { name = "RICE", minHarvestingGrowthState = 5, maxHarvestingGrowthState = 5 },
    [SOY]    = { name = "SOYBEAN", minHarvestingGrowthState = 8, maxHarvestingGrowthState = 8 },
}
g_fruitTypeManager = { getFruitTypeByIndex = function(_, i) return FRUITS[i] end }
local function setCrop(fti, gs)
    S273.FIELD7.fieldState = { fruitTypeIndex = fti or 0, growthState = gs or 0, isValid = true }
end
S273.FIELD7.farmland.farmId = 1          -- the player's own field (consultant alerts)
g_currentMission.showBlinkingWarning = function() end

-- Growth modes: the engine enum (values as read in game).
GrowthMode = GrowthMode or { SEASONAL = 1, DAILY = 2, DISABLED = 3 }
local GROWTH = GrowthMode.SEASONAL
g_currentMission.growthSystem = { getGrowthMode = function() return GROWTH end }

local mgr, soil
local function start(opts)
    g_server = { broadcastEvent = function() end }
    mgr = S273.start(opts)
    soil = mgr.soilSystem
    g_cropStressManager = mgr
    return mgr
end
local function sm() return mgr.stressModifier end
local function d7() return soil.fieldData[7] end
local function setTop(mm)
    local d = d7()
    d.cells, d.cellSum, d.cellCount = {}, 0, 0
    soil:setMoisture(7, W.mmToValue(mm, LOAM))
    d.soilType = "loamy"
end
local function sunny() S273.SKY.tMin, S273.SKY.tMax, S273.SKY.temp, S273.SKY.rain = 17, 30, 25, 0 end
local function stress7() return sm().fieldStress[7] or 0 end
local function sums7() return sm().sumTp[7] or 0, sm().sumD[7] or 0 end
local function keep7() return mgr:getYieldKeepFactor(7) end
-- One dry tick; returns this tick's Tp and Ta (part B's values the stress hour read).
local function tick(hours)
    S273.tick(hours or 1)
    return d7().lastTp or 0, d7().lastTa or 0
end
local function freshDryMaize(topMm)
    setCrop(MAIZE, 5)
    sm():resetStress(7)
    sunny()
    setTop(topMm or 30); d7().lowerMm = 0; d7().evapDepl = LOAM.tewMm
end

start()
S273.setClock(5, 5, 6, 30)

-- ---- the loss from the sums; the cap is a ceiling only -------------
group("d1 d8 sums Tp 200 mm, D 50 mm, maize, loaded through the restore barrier", function()
    local m = start({ barrier = false })
    q(function() m.saveLoad:stageSnapshot({
        fields = { [7] = { moisture = 0.4, stress = 0, soilType = "loamy", tp = 200, d = 50 } },
        irrigation = {}, source = "XML", fieldCount = 1, waterModel = "mm1" }, "XML") end)
    S273.openBarrier(m)
    T.near("d1 loss 25 %", sm():getDroughtLoss(7), 0.25, 1e-12)
    T.near("d1 fieldStress 0.833 at the 0.30 cap", stress7(), 0.25 / 0.30, 1e-12)
    T.near("d1 keep 0.75", keep7(), 0.75, 1e-12)
    T.near("d1 the harvest cut takes 25 %", cut(), 7.5, 1e-9)
    local sent = {}
    g_server.broadcastEvent = function(_, ev) sent[#sent + 1] = ev end
    q(function() m:applyAuthoritativeSettingChange("maxYieldLoss", 0.75, "test") end)
    T.near("d8 cap 0.75: fieldStress 0.333", stress7(), 0.25 / 0.75, 1e-12)
    T.near("d8 cap 0.75: loss still 25 % (a ceiling, not a slope)", sm():getDroughtLoss(7), 0.25, 1e-12)
    T.near("d8 cap 0.75: keep 0.75", keep7(), 0.75, 1e-12)
    T.near("d8 cap 0.75: the harvest cut still takes 25 %", cut(), 7.5, 1e-9)
    local pushed = false
    for _, ev in ipairs(sent) do
        if getmetatable(ev) == CropStressMoistureInitEvent_mt and ev.fieldStress[7] ~= nil
            and math.abs(ev.fieldStress[7] - 0.25 / 0.75) < 1e-12 then pushed = true end
    end
    T.ok("d21 the server pushes the recomputed stress to clients", pushed)
    q(function() m:applyAuthoritativeSettingChange("maxYieldLoss", 0.30, "test") end)
    T.near("d8 back to 0.30: fieldStress 0.833", stress7(), 0.25 / 0.30, 1e-12)
    -- A loss above the cap: 60 mm short of 100 is 60 %, cut at the cap.
    sm().sumTp[7], sm().sumD[7] = 100, 60
    q(function() m:applyAuthoritativeSettingChange("maxYieldLoss", 0.45, "test") end)
    T.near("d1 a loss above the cap is held at the cap (0.45)", sm():getDroughtLoss(7), 0.45, 1e-12)
    T.near("d1 ...and fieldStress is 1", stress7(), 1.0, 1e-12)
    q(function() m:applyAuthoritativeSettingChange("maxYieldLoss", 0.30, "test") end)
end)

-- ---- no month-length term, no per-hour rate, no extra divide ------------
group("d3 the drought path reads no daysPerPeriod, anchor, rate or drought band", function()
    local function body(fn)
        local info = debug.getinfo(fn, "S")
        local lines, n = {}, 0
        for line in (info.source .. "\n"):gmatch("([^\n]*)\n") do
            n = n + 1
            if n >= info.linedefined and n <= info.lastlinedefined then
                lines[#lines + 1] = line:gsub("%-%-.*$", "")
            end
        end
        return table.concat(lines, "\n")
    end
    local banned = { "daysPerPeriod", "DROUGHT_ANCHOR_DAYS", "stressRatePerHour", "EXTREME_DROUGHT",
                     "EXTREME_WATERLOG", "criticalMoisture", "getSeasonScale", "currentTimeFactor", "elapsedHours" }
    local fns = {
        processFieldStress = CropStressModifier.processFieldStress,
        hourlyUpdate = CropStressModifier.hourlyUpdate,
        refreshStress = CropStressModifier.refreshStress,
        getDroughtLoss = CropStressModifier.getDroughtLoss,
        nutrientAvailability = CropStressModifier._nutrientAvailability,
    }
    for name, fn in pairs(fns) do
        local src = body(fn)
        T.ok("d3 " .. name .. " source read", #src > 50)
        for _, word in ipairs(banned) do
            -- elapsedHours is the hour's parameter name: it may be passed on, never multiplied
            local hit
            if word == "elapsedHours" then hit = src:find("elapsedHours%s*%*") else hit = src:find(word, 1, true) end
            T.ok("d3 " .. name .. " does not read " .. word, hit == nil)
        end
    end
    T.ok("d3 the drought band constants are gone", CropStressModifier.EXTREME_DROUGHT == nil
        and CropStressModifier.EXTREME_WATERLOG == nil)
    local stale = {}
    for key, w in pairs(CropStressModifier.CROP_WINDOWS) do
        if w.stressRatePerHour ~= nil or w.criticalMoisture ~= nil then stale[#stale + 1] = key end
    end
    T.eq("d3 no window carries a rate or a threshold", #stale, 0)
end)

-- ---- each hour adds Ky x (Tp - Ta) only -----------------------------------
group("d4 100 hours at moisture 0.10: each hour adds (Tp - Ta) x m, no extra divide", function()
    start()
    freshDryMaize(0)
    local v = 0.10
    S273.setClock(5, 5, 0, 30)
    local tpSum, shortSum, worst, hoursShort = 0, 0, 0, 0
    for _ = 1, 100 do
        soil:setMoisture(7, v); d7().lowerMm = 0
        local _, d0 = sums7()
        local tp, ta = tick(1)
        local _, d1 = sums7()
        if tp > 0 then
            worst = math.max(worst, math.abs((d1 - d0) - 1.0 * (tp - ta)))
            tpSum, shortSum = tpSum + tp, shortSum + (tp - ta)
            if ta < tp then hoursShort = hoursShort + 1 end
        end
    end
    T.ok(string.format("d4 the store at 0.10 is short in %d daylight hours (Ks < 1)", hoursShort), hoursShort > 20)
    T.ok(string.format("d4 every hour's D step is Ky 1.0 x (Tp - Ta) (worst %.2e mm)", worst), worst < 1e-9)
    local tp, d = sums7()
    T.near("d4 sumTp is the sum of the hours' Tp", tp, tpSum, 1e-9)
    T.near("d4 loss = D / max(Tp, 100): no divide by a drought band", sm():getDroughtLoss(7),
        math.min(0.30, shortSum / math.max(tpSum, 100)), 1e-9)
    -- A tick whose Ta reads above its Tp (a rounding step on the band path) adds no
    -- negative shortfall.
    local realSoilHour = soil.hourlyUpdate
    soil.hourlyUpdate = function(self, ...)
        local r = realSoilHour(self, ...)
        self.fieldData[7].lastTp, self.fieldData[7].lastTa = 1.0, 1.2
        return r
    end
    local ok, err = pcall(tick, 1)
    soil.hourlyUpdate = realSoilHour
    if not ok then error(err, 0) end
    T.near("d4 Ta above Tp: D does not fall", select(2, sums7()), d, 1e-12)
end)

-- Part B's Tp and Ta are already the span totals x f; part D must not apply f again.
group("d4 f is not applied again: at 10 days per month the sums are part B's totals as given", function()
    start()
    freshDryMaize(0)
    S273.setClock(5, 5, 6, 10)
    T.ok("d4 f is not 1 here", W.currentTimeFactor() > 3)
    local realSoilHour = soil.hourlyUpdate
    soil.hourlyUpdate = function(self, ...)
        local r = realSoilHour(self, ...)
        self.fieldData[7].lastTp, self.fieldData[7].lastTa = 2.0, 1.0
        return r
    end
    local ok, err = pcall(tick, 1)
    soil.hourlyUpdate = realSoilHour
    if not ok then error(err, 0) end
    local tp, d = sums7()
    T.near("d4 sumTp is part B's Tp, not x f", tp, 2.0, 1e-12)
    T.near("d4 sumD is part B's shortfall (Ky 1.0), not x f", d, 1.0, 1e-12)
end)

-- ---- the 100 mm floor -------------------------------------------------------
group("d5 floor: the first ~10 mm of Tp all short on maize read 10 %, not 30 %", function()
    start()
    freshDryMaize(0)
    S273.setClock(5, 5, 0, 30)
    local n = 0
    while (sm().sumTp[7] or 0) < 10 and n < 200 do
        soil:setMoisture(7, 0); d7().lowerMm = 0
        tick(1); n = n + 1
    end
    local tp, d = sums7()
    T.ok(string.format("d5 the dry store gives no water (D %.3f = Tp %.3f)", d, tp), tp > 9 and math.abs(d - tp) < 1e-9)
    T.near(string.format("d5 loss = 1.0 x %.2f / 100", tp), sm():getDroughtLoss(7), tp / 100, 1e-12)
    T.ok("d5 not the cap", sm():getDroughtLoss(7) < 0.15)
end)

-- ---- difficulty acts per hour -----------------------------------------------
group("d6 hard for the first half, normal for the second: D = 1.5 D1 + D2", function()
    start()
    freshDryMaize(40)
    S273.setClock(5, 5, 0, 30)
    q(function() mgr:applyAuthoritativeSettingChange("difficulty", "hard", "test") end)
    local s1, s2 = 0, 0
    for _ = 1, 48 do local tp, ta = tick(1); s1 = s1 + (tp - ta) end
    q(function() mgr:applyAuthoritativeSettingChange("difficulty", "normal", "test") end)
    for _ = 1, 48 do local tp, ta = tick(1); s2 = s2 + (tp - ta) end
    local _, d = sums7()
    T.ok(string.format("d6 both halves are short (%.2f, %.2f mm)", s1, s2), s1 > 1 and s2 > 1)
    T.near("d6 D = 1.5 x D1 + D2", d, 1.5 * s1 + s2, 1e-9)
    q(function() mgr:applyAuthoritativeSettingChange("difficulty", "easy", "test") end)
    local _, before = sums7()
    local tp, ta = tick(1)
    T.near("d6 easy: the next hour adds 0.5 x its shortfall", select(2, sums7()) - before, 0.5 * (tp - ta), 1e-9)
    q(function() mgr:applyAuthoritativeSettingChange("difficulty", "normal", "test") end)
end)

-- ---- sowing, regrowth and no crop clear both sums and the stress ----------
group("d7 resets", function()
    start()
    local function build()
        freshDryMaize(30)
        S273.setClock(5, 5, 6, 30)
        for _ = 1, 12 do tick(1) end
        local tp, d = sums7()
        return tp > 0 and d > 0 and stress7() > 0
    end
    T.ok("d7 a dry half day builds sums and stress", build())
    setCrop(WHEAT, 1); tick(1)
    T.ok("d7 sowing another crop clears both sums and the stress",
        sm().sumTp[7] == nil and sm().sumD[7] == nil and stress7() == 0)
    T.ok("d7 (again) a dry half day builds them", build())
    -- another crop at the same growth state (no #264 restart): the crop change alone clears
    setCrop(SOY, 5)
    local before = select(1, sums7())
    local tp = tick(1)
    T.ok(string.format("d7 another crop at the same state starts its own sums (%.3f mm, was %.3f)", sm().sumTp[7] or 0, before),
        before > tp + 0.5 and math.abs((sm().sumTp[7] or 0) - tp) < 1e-9)
    T.ok("d7 (again) a dry half day builds them", build())
    setCrop(MAIZE, 9); tick(1)
    T.ok("d7 harvest (the cut state 9) keeps them", (sm().sumTp[7] or 0) > 0 and stress7() > 0)
    setCrop(MAIZE, 1); tick(1)
    T.ok("d7 the next crop on the stubble (state goes down, #264) clears both sums and the stress",
        sm().sumTp[7] == nil and sm().sumD[7] == nil and stress7() == 0)
    T.ok("d7 (again) a dry half day builds them", build())
    setCrop(0, 0); tick(1)
    T.ok("d7 no crop clears both sums and the stress",
        sm().sumTp[7] == nil and sm().sumD[7] == nil and stress7() == 0)
end)

-- ---- the same real weather at 1, 3, 10 and 28 days per month -------------
-- (a) The form of a part B stub: one fixed trace of real hours (Tp and Ta in
-- mm per real hour, a dry month with a diurnal cycle) is replayed through the
-- real onHourlyTick at each month length. The stub hands the stress hour the
-- trace's totals over the game hour's f real hours, as part B does.
local function stubTrace(label, REAL, dry)
    local tpR, taR = {}, {}
    for k = 1, REAL do
        local hod = (k - 1) % 24
        local sun = math.max(0, math.sin(math.pi * (hod - 6) / 12))
        tpR[k] = 0.45 * sun                           -- about 5.7 mm per real day
        taR[k] = tpR[k] * (1 - dry * k / REAL)        -- the store dries over the trace
    end
    local function window(x0, x1)                     -- totals over real hours [x0, x1)
        local tp, ta = 0, 0
        for k = math.floor(x0) + 1, math.min(REAL, math.ceil(x1)) do
            local w = math.min(x1, k) - math.max(x0, k - 1)
            if w > 0 then tp, ta = tp + w * tpR[k], ta + w * taR[k] end
        end
        return tp, ta
    end
    local losses = {}
    for _, dpp in ipairs({ 1, 3, 10, 28 }) do
        start()
        S273.setClock(5, 1, 0, dpp)
        freshDryMaize(155)
        local f = (365.25 / 12) / dpp
        local x = 0
        local real = soil.hourlyUpdate
        soil.hourlyUpdate = function(self, ...)
            local r = real(self, ...)
            self.fieldData[7].lastTp, self.fieldData[7].lastTa = window(x, x + f)
            x = x + f
            return r
        end
        local ok, err = pcall(function() while x < REAL do tick(1) end end)
        soil.hourlyUpdate = real
        if not ok then error(err, 0) end
        losses[dpp] = sm():getDroughtLoss(7)
    end
    T.ok(string.format("d2 %s: the trace stresses maize (%.2f %% at 10 days)", label, losses[10] * 100),
        losses[10] > 0.002 and losses[10] < 0.30)
    for _, dpp in ipairs({ 1, 3, 28 }) do
        T.ok(string.format("d2 %s stub, %d days per month: %.3f %% vs %.3f %% at 10 (within 0.5 point)",
            label, dpp, losses[dpp] * 100, losses[10] * 100), math.abs(losses[dpp] - losses[10]) * 100 <= 0.5)
    end
end
group("d2 a fixed real-hour trace at 1, 3, 10 and 28 days per month (B stub): the same loss", function()
    stubTrace("one month", 730, 0.3)
    -- One real day (about 6 mm of Tp): under the 100 mm floor, where a second x f
    -- in part D would show (it would scale the loss with f).
    stubTrace("one day", 24, 0.9)
end)

-- (b) The same through the real part B: one game month of dry weather from a full
-- store. 3, 10 and 28 days per month agree within 0.5 point. At 1 day per month
-- part B's 30-real-hour tick gives about 1 point more shortfall (part B's
-- discretisation, not part D's arithmetic): pinned at
-- 1.5 points so a larger drift shows.
group("d2 one game month of dry weather through the real part B", function()
    local losses = {}
    for _, dpp in ipairs({ 1, 3, 10, 28 }) do
        start()
        S273.setClock(5, 1, 0, dpp)
        freshDryMaize(LOAM.tawMm)
        d7().lowerMm, d7().etcRing = W.lowerTawMm(LOAM), nil
        for _ = 1, 24 * dpp do tick(1) end
        losses[dpp] = sm():getDroughtLoss(7)
    end
    T.ok(string.format("d2 the month stresses maize (%.2f %% at 10 days)", losses[10] * 100),
        losses[10] > 0.05 and losses[10] < 0.30)
    for _, dpp in ipairs({ 3, 28 }) do
        T.ok(string.format("d2 real B, %d days per month: %.2f %% vs %.2f %% at 10 (within 0.5 point)",
            dpp, losses[dpp] * 100, losses[10] * 100), math.abs(losses[dpp] - losses[10]) * 100 <= 0.5)
    end
    T.ok(string.format("d2 real B, 1 day per month: %.2f %% vs %.2f %% (within 1.5 points)",
        losses[1] * 100, losses[10] * 100), math.abs(losses[1] - losses[10]) * 100 <= 1.5)
end)

-- ---- one 72-hour tick adds what 72 one-hour ticks add --------------------
group("d18 one 72-hour tick = 72 one-hour ticks", function()
    start()
    local function run(long)
        freshDryMaize(60)
        d7().etcRing = nil
        S273.setClock(5, 4, 0, 30)
        for _ = 1, 24 do S273.tick(1) end     -- the same full p ring before both runs
        sm():resetStress(7); setCrop(MAIZE, 5)
        setTop(60); d7().lowerMm = 30; d7().evapDepl = LOAM.tewMm
        if long then tick(72) else for _ = 1, 72 do tick(1) end end
        return sums7()
    end
    local tl, dl = run(true)
    local ts, ds = run(false)
    T.ok(string.format("d18 sumTp %.3f (one tick) vs %.3f (72 ticks) within 0.5 %%", tl, ts),
        ts > 0 and math.abs(tl - ts) / ts < 0.005)
    T.ok(string.format("d18 sumD %.3f vs %.3f within 0.5 %% (not multiplied by 72 again)", dl, ds),
        ds > 0 and math.abs(dl - ds) / ds < 0.005)
end)

-- ---- csForceStress -----------------------------------------------------
group("d15 csForceStress holds the cap until the next reset", function()
    start()
    freshDryMaize(30)
    S273.setClock(5, 5, 6, 30)
    tick(1)
    q(function() mgr:consoleForceStress("7") end)
    T.near("d15 forced: the loss is the cap", sm():getDroughtLoss(7), 0.30, 1e-12)
    T.near("d15 forced: fieldStress 1", stress7(), 1, 1e-12)
    setTop(LOAM.tawMm); d7().lowerMm = W.lowerTawMm(LOAM)
    for _ = 1, 100 do tick(1) end
    local tp = sums7()
    T.ok(string.format("d15 100 wet hours later in the window (sumTp %.1f mm) the loss is still the cap", tp),
        tp > 20 and math.abs(stress7() - 1) < 1e-12 and math.abs(keep7() - 0.70) < 1e-12)
    setCrop(MAIZE, 9); tick(1)
    setCrop(MAIZE, 1); tick(1)
    T.ok("d15 cleared at the next reset (regrowth)", sm().forced[7] == nil and stress7() == 0)
    g_server = nil
    T.eq("d15 a client does not force", sm():forceStress(7), false)
    g_server = { broadcastEvent = function() end }
end)

-- ---- the window closes, the loss stays to the harvest ---------------------
group("d17 500 h after the window closes the loss is unchanged; the harvest takes it", function()
    start()
    freshDryMaize(30)
    S273.setClock(5, 5, 6, 30)
    for _ = 1, 48 do tick(1) end
    local tp, d = sums7()
    local s = stress7()
    T.ok("d17 the window left a loss", s > 0.05)
    setCrop(MAIZE, 6)          -- after the window (maize {4, 5})
    S273.SKY.rain = 1          -- and it rains every hour
    for _ = 1, 500 do tick(1) end
    sunny()
    local tp2, d2 = sums7()
    T.ok("d17 the sums did not move", tp2 == tp and d2 == d)
    T.eq("d17 fieldStress did not move", stress7(), s)
    setCrop(MAIZE, 7); tick(1)
    T.near("d17 the harvest takes the window's loss", cut(), 10 * (1 - s * 0.30), 1e-9)
end)

-- ---- aliases ---------------------------------------------------------------
group("d19 SILAGEMAIZE, CORN and Maize take the maize row (Ky and p)", function()
    local maize = CropStressModifier.CROP_WINDOWS.maize
    for _, fti in ipairs({ SILAGE, CORN, MIXED }) do
        local name = FRUITS[fti].name
        T.ok("d19 " .. name .. " finds the maize window", CropStressModifier.getCropWindow(name) == maize)
        T.near("d19 " .. name .. " display threshold 0.8 x (1 - 0.55)",
            CropStressModifier.displayCriticalMoisture(name) or -1, 0.8 * 0.45, 1e-12)
        start()
        freshDryMaize(30)
        setCrop(fti, 5)
        S273.setClock(5, 5, 6, 30)
        local short = 0
        for _ = 1, 6 do local tp, ta = tick(1); short = short + (tp - ta) end
        T.ok("d19 " .. name .. " is short", short > 0.1)
        T.near("d19 " .. name .. " accrues with Ky 1.0", select(2, sums7()), 1.0 * short, 1e-9)
    end
    T.near("d19 SOYBEANS (alias) takes soybean's p 0.50: 0.40",
        CropStressModifier.displayCriticalMoisture("SOYBEANS") or -1, 0.40, 1e-12)
    T.near("d19 potato's display threshold 0.8 x (1 - 0.35) = 0.52",
        CropStressModifier.displayCriticalMoisture("POTATO"), 0.52, 1e-12)
end)

-- ---- rice: no part D loss ------------------------------------------------------------------
group("d-rice rice takes no part D loss (a paddy crop)", function()
    start()
    freshDryMaize(10)
    setCrop(RICE, 4)
    S273.setClock(5, 5, 6, 30)
    for _ = 1, 12 do tick(1) end
    T.ok("d-rice no sums and no stress", sm().sumTp[7] == nil and stress7() == 0)
end)

group("d-rice a loss seeded from an older save on rice is dropped at the first hour", function()
    start()
    freshDryMaize(10)
    setCrop(RICE, 4)
    sm().sumTp[7], sm().sumD[7], sm().fieldStress[7] = 100, 12, 0.4   -- what the seed of a pre-part-D save writes
    S273.setClock(5, 5, 6, 30)
    tick(1)
    T.ok("d-rice the seeded loss is gone, no sums, stress 0",
        sm().sumTp[7] == nil and sm().sumD[7] == nil and stress7() == 0 and keep7() == 1)
end)

-- ---- growth disabled -------------------------------------------------------
group("d20 growth disabled: 200 dry hours add nothing; seasonal and daily add them", function()
    for _, mode in ipairs({ GrowthMode.DISABLED, GrowthMode.SEASONAL, GrowthMode.DAILY }) do
        start()
        freshDryMaize(30)
        S273.setClock(5, 5, 0, 30)
        GROWTH = mode
        local ok, err = pcall(function() for _ = 1, 200 do tick(1) end end)
        GROWTH = GrowthMode.SEASONAL
        if not ok then error(err, 0) end
        local tp, d = sums7()
        if mode == GrowthMode.DISABLED then
            T.ok("d20 disabled: no sums, no stress", tp == 0 and d == 0 and stress7() == 0)
        else
            T.ok("d20 mode " .. tostring(mode) .. ": the sums grow", tp > 10 and d > 1 and stress7() > 0)
        end
    end
end)

-- ---- a client never recomputes; the load refreshes after the restore -----
group("d21 a client's settings sync does not change fieldStress", function()
    start()
    sm().sumTp[7], sm().sumD[7] = 200, 50
    sm():refreshStress(7)
    local before = stress7()
    g_server = nil
    q(function() CropStressSettingsSyncEvent.newSingle("maxYieldLoss", 0.75):run(nil) end)
    T.near("d21 the client took the cap", sm():getMaxYieldLoss(), 0.75, 1e-12)
    T.eq("d21 the client's fieldStress is the server's, unchanged", stress7(), before)
    g_server = { broadcastEvent = function() end }
    q(function() mgr:applyAuthoritativeSettingChange("maxYieldLoss", 0.30, "test") end)
end)

group("d21 a cap change before the restore does nothing; the restore then refreshes", function()
    local m = start({ barrier = false })
    q(function() m.saveLoad:stageSnapshot({
        fields = { [7] = { moisture = 0.4, stress = 0.1, soilType = "loamy", tp = 200, d = 50 } },
        irrigation = {}, source = "XML", fieldCount = 1, waterModel = "mm1" }, "XML") end)
    sm().fieldStress[7] = 0.1
    q(function() m:applyAuthoritativeSettingChange("maxYieldLoss", 0.75, "test") end)
    T.eq("d21 before the restore: fieldStress untouched", stress7(), 0.1)
    q(function() m:applyAuthoritativeSettingChange("maxYieldLoss", 0.30, "test") end)
    S273.openBarrier(m)
    T.near("d21 after the restore: fieldStress from the restored sums", stress7(), 0.25 / 0.30, 1e-12)
end)

-- ---- both save surfaces --------------------------------------------------
local function xmlStub()
    local xml = {}
    function xml:setInt(k, v) self[k] = v end
    function xml:setFloat(k, v) self[k] = v end
    function xml:setBool(k, v) self[k] = v end
    function xml:setString(k, v) self[k] = v end
    return xml
end
local function reader(xml)
    local get = {}
    for k, v in pairs(xml) do if type(v) ~= "function" then get[k] = v end end
    function get:getInt(k) return rawget(self, k) end
    function get:getFloat(k) return rawget(self, k) end
    function get:getBool(k) return rawget(self, k) end
    function get:getString(k) return rawget(self, k) end
    function get:hasProperty(k) return rawget(self, k) ~= nil end
    return get
end
g_currentMission.missionInfo.isValid = true

group("d9 d22 the career XML rows", function()
    start()
    sm().sumTp[7], sm().sumD[7], sm().forced[7] = 212.5, 31.25, true
    sm():refreshStress(7)
    local xml = xmlStub()
    q(function() mgr.saveLoad:saveToXMLFile(xml) end)
    local m2 = start({ barrier = false })
    q(function() m2.saveLoad:loadFromXMLFile(reader(xml)) end)
    S273.openBarrier(m2)
    T.near("d22 XML: sumTp", sm().sumTp[7] or -1, 212.5, 1e-4)
    T.near("d22 XML: sumD", sm().sumD[7] or -1, 31.25, 1e-4)
    T.eq("d22 XML: forced", sm().forced[7], true)
    T.near("d22 XML: fieldStress (forced: 1)", stress7(), 1, 1e-12)
    sm().forced[7] = nil; sm():refreshStress(7)
    T.near("d22 XML: unforced, the loss is the sums' 31.25 / 212.5", sm():getDroughtLoss(7), 31.25 / 212.5, 1e-6)
end)

group("d9 d22 the StateLedger table", function()
    start()
    sm().sumTp[7], sm().sumD[7] = 150, 15
    sm():refreshStress(7)
    local tbl
    q(function() tbl = mgr.saveLoad:buildStateTable() end)
    local row = tbl and tbl.fields and tbl.fields[7]
    T.ok("d22 the ledger row carries tp and d", row ~= nil and row.tp == 150 and row.d == 15 and row.forced == nil)
    local m2 = start({ barrier = false })
    q(function() m2.saveLoad:applyStateTable(tbl) end)
    S273.openBarrier(m2)
    T.ok("d22 ledger: sums round trip", sm().sumTp[7] == 150 and sm().sumD[7] == 15)
    T.near("d22 ledger: fieldStress", stress7(), 0.10 / 0.30, 1e-12)
end)

group("d9 a save from before the water model: all 0", function()
    local m = start({ barrier = false })
    q(function() m.saveLoad:stageSnapshot({
        fields = { [7] = { moisture = 0.05, stress = 0.4, soilType = "loamy", mapPending = 0, tp = 100, d = 5 } },
        irrigation = {}, source = "XML", fieldCount = 1, waterModel = nil }, "XML") end)
    S273.openBarrier(m)
    T.ok("d9 old save: sums and stress 0", sm().sumTp[7] == nil and sm().sumD[7] == nil and stress7() == 0)
end)

group("d9 a millimetre save from before part D: the shown loss is kept", function()
    local m = start({ barrier = false })
    q(function() m.saveLoad:stageSnapshot({
        fields = { [7] = { moisture = 0.4, stress = 0.5, soilType = "loamy", mapPending = 0 } },
        irrigation = {}, source = "XML", fieldCount = 1, waterModel = "mm1" }, "XML") end)
    S273.LOG = {}
    S273.openBarrier(m)
    T.near("d9 the shown loss is unchanged (0.5 x 0.30 = 15 %)", sm():getDroughtLoss(7), 0.15, 1e-12)
    T.near("d9 ...and fieldStress", stress7(), 0.5, 1e-12)
    T.near("d9 seeded as a 100 mm window", sm().sumTp[7] or -1, 100, 1e-12)
    T.eq("d9 one log line", S273.logCount("before part D"), 1)
    -- later hours dilute it: one wet window hour adds Tp and no shortfall
    setCrop(MAIZE, 5); sunny(); setTop(LOAM.tawMm); d7().lowerMm = W.lowerTawMm(LOAM)
    S273.setClock(5, 5, 11, 30)
    tick(1)
    T.ok("d9 a wet hour after the load dilutes it", sm():getDroughtLoss(7) < 0.15)
end)

group("d9 the seed reads the water model of every surface (rows from the ledger, mm1 in the XML)", function()
    local m = start({ barrier = false })
    q(function() m.saveLoad:stageSnapshot({
        fields = { [7] = { moisture = 0.4, stress = 0.5, soilType = "loamy", mapPending = 0 } },
        irrigation = {}, fieldCount = 1 }, "LEDGER") end)
    q(function() m.saveLoad:stageSnapshot({
        fields = { [7] = { moisture = 0.4, stress = 0.5, soilType = "loamy", mapPending = 0 } },
        irrigation = {}, source = "XML", fieldCount = 1, waterModel = "mm1" }, "XML") end)
    S273.openBarrier(m)
    T.near("d9 the shown loss is kept (no reset, and the seed ran)", sm():getDroughtLoss(7), 0.15, 1e-12)
end)

group("d9 a row without sums and no stress seeds nothing", function()
    local m = start({ barrier = false })
    q(function() m.saveLoad:stageSnapshot({
        fields = { [7] = { moisture = 0.4, stress = 0, soilType = "loamy", mapPending = 0 } },
        irrigation = {}, source = "XML", fieldCount = 1, waterModel = "mm1" }, "XML") end)
    S273.openBarrier(m)
    T.ok("d9 no sums (a later window is not diluted by a seed)", sm().sumTp[7] == nil and sm().sumD[7] == nil)
end)

-- ---- the stress arithmetic on part B's fixed trace equals the simulator ---
group("d13 the stress hour on the reference trace equals watersim.py within 0.5 point", function()
    local tr = SCS274_TRACE
    T.ok("d13 fixture loaded", tr ~= nil and #tr.rain == 2880)
    for name, c in pairs(tr.crops) do
        local window = CropStressModifier.getCropWindow(name)
        T.near("d13 " .. name .. ": the window's Ky is the simulator's", window.ky, c.ky, 1e-9)
        local field = { fieldState = { fruitTypeIndex = 1, growthState = 1, isValid = true } }
        local data = { moisture = 0.5 }
        local m = CropStressModifier.new({ debugMode = false, fieldById = { [7] = field },
            soilSystem = { fieldData = { [7] = data } } })
        m:initialize()
        local saved = g_fruitTypeManager
        g_fruitTypeManager = { getFruitTypeByIndex = function() return { name = name:upper() } end }
        local top, lower, de = c.top, c.lower, c.de
        local ring = W.newEtcRing()
        for k = 1, 24 do ring.v[k] = c.ring[k] end
        ring.n, ring.i = 24, 0
        local hour, seen = 0, false
        local inStage, before, after = window.stages[1], 1, window.stages[#window.stages] + 1
        for _, run in ipairs(c.runs) do
            local n, kcb, h, win = run[1], run[2], run[3], run[4]
            if win == 1 then seen = true end
            field.fieldState.growthState = (win == 1) and inStage or (seen and after or before)
            for _ = 1, n do
                hour = hour + 1
                local rain, et0 = tr.rain[hour], tr.et0[hour]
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
                data.lastTp, data.lastTa, data.moisture = tp, parts.ta, W.mmToValue(top, LOAM)
                m:hourlyUpdate(1)
            end
        end
        g_fruitTypeManager = saved
        local loss = m:getDroughtLoss(7)
        T.ok(string.format("d13 %s: loss %.2f %% vs simulator %.2f %% (within 0.5 point)", name, loss * 100, c.ref.loss * 100),
            math.abs(loss - c.ref.loss) * 100 <= 0.5)
    end
end)

-- ---- alerts inside the window follow Ks -------------------------------------
group("d25 alerts", function()
    start()
    local shown = {}
    g_currentMission.showBlinkingWarning = function(_, msg) shown[#shown + 1] = msg end
    mgr.consultant:setAlertsEnabled(true)
    local function alerts(pattern)
        local n = 0
        for _, m in ipairs(shown) do if m:find(pattern) then n = n + 1 end end
        return n
    end
    -- potato in its window at 0.50 (below 0.8 x (1 - 0.35) = 0.52): part B's Ks < 1
    setCrop(POTATO, 4); sunny()
    S273.setClock(5, 5, 11, 30)
    setTop(W.valueToMm(0.505, LOAM)); d7().evapDepl = LOAM.tewMm
    mgr.consultant.alertCooldowns = {}
    tick(1)
    local ks = mgr:getKs(7)
    T.ok(string.format("d25 potato at %.3f has Ks %.3f (< 1, >= 0.5)", d7().moisture, ks or -1),
        type(ks) == "number" and ks < 1 and ks >= 0.5)
    T.eq("d25 in the window: WARNING", mgr.consultant:windowAlert(7, d7().moisture), "WARNING")
    T.ok("d25 the WARNING alert is shown", alerts("irrigation recommended") + alerts("cs_alert_warning") >= 1)
    -- still at Ks < 1 after the cooldown: no repeat (the alert fires when the severity rises)
    shown = {}
    mgr.consultant.alertCooldowns = {}
    setTop(W.valueToMm(0.505, LOAM))
    tick(1)
    T.eq("d25 still WARNING", mgr.consultant:windowAlert(7, d7().moisture), "WARNING")
    T.eq("d25 no repeat of the same in-window alert", #shown, 0)
    -- the moisture-band crossing does not alert a crop in its window
    shown = {}
    mgr.consultant.alertCooldowns = {}
    mgr.consultant:onMoistureUpdated({ fieldId = 7, previous = 0.45, current = 0.35 })
    T.eq("d25 in the window the band crossing is silent", #shown, 0)
    -- CRITICAL below Ks 0.5
    shown = {}
    mgr.consultant.alertCooldowns = {}
    setTop(W.valueToMm(0.21, LOAM))
    tick(1)
    T.ok(string.format("d25 potato at 0.21: Ks %.3f in [0.3, 0.5)", mgr:getKs(7) or -1),
        (mgr:getKs(7) or 1) < 0.5 and (mgr:getKs(7) or 0) >= 0.3)
    T.eq("d25 in the window: CRITICAL", mgr.consultant:windowAlert(7, d7().moisture), "CRITICAL")
    T.ok("d25 the CRITICAL alert is shown", alerts("irrigate NOW") + alerts("cs_alert_critical") >= 1)
    -- growth disabled: no in-window alert (no yield is lost)
    shown = {}
    mgr.consultant.alertCooldowns, mgr.consultant.windowAlertRank = {}, {}
    GROWTH = GrowthMode.DISABLED
    local okG, errG = pcall(function() setTop(W.valueToMm(0.21, LOAM)); tick(1) end)
    GROWTH = GrowthMode.SEASONAL
    if not okG then error(errG, 0) end
    T.eq("d25 growth disabled: no in-window alert", #shown, 0)
    -- outside the window: today's bands
    shown = {}
    mgr.consultant.alertCooldowns = {}
    setCrop(POTATO, 2)
    T.eq("d25 outside the window there is no window alert", mgr.consultant:windowAlert(7, 0.35), nil)
    mgr.consultant:onMoistureUpdated({ fieldId = 7, previous = 0.45, current = 0.35 })
    T.ok("d25 outside the window the band crossing gives WARNING", #shown == 1)
    -- before any part B value: the display threshold
    d7().lastKs = nil
    setCrop(POTATO, 4)
    T.eq("d25 no Ks yet: 0.50 is below 0.52, WARNING", mgr.consultant:windowAlert(7, 0.50), "WARNING")
    T.eq("d25 no Ks yet: 0.60 is above it", mgr.consultant:windowAlert(7, 0.60), "NONE")
end)

-- ---- #276: the mean of a field's cells rounds; rounding is not a shortfall ------
group("a well watered field of cells shows no Warning", function()
    local demand, warned = 0, {}
    for _, n in ipairs({ 7, 10, 25, 49, 333 }) do
        for _ = 1, 12 do
            freshDryMaize(100)
            local v = W.mmToValue(100, LOAM)
            local d = d7()
            d.cells = { [1] = {} }
            for i = 1, n do d.cells[1][i] = { moisture = v } end
            d.cellSum, d.cellCount = n * v, n
            d.lowerMm = 50
            if tick(1) > 0 then
                demand = demand + 1
                if mgr:isFieldStressing(7, d.moisture) then warned[#warned + 1] = n end
            end
        end
    end
    T.ok("d40 the hours had a crop demand", demand > 10, tostring(demand))
    T.eq("d41 no hour of a wet field reads as short, whatever the number of cells", #warned, 0)
end)

T.summary()
