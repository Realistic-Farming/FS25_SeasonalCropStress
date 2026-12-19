--!load: src/WaterBalance.lua, src/CropCoefficient.lua, src/WeatherIntegration.lua, src/SoilFineSnapshot.lua, src/CropStressModifier.lua, src/HUDOverlay.lua, src/CropConsultant.lua, src/NPCIntegration.lua, src/FinanceIntegration.lua, src/CoursePlayIntegration.lua, src/integrations/OptionScalingResolver.lua, src/ReleaseGate.lua, src/maps/CropStressValueMap.lua, src/SoilMoistureSystem.lua, src/SoilMoistureGround.lua, src/IrrigationManager.lua, src/RunoffSystem.lua, src/settings/CropStressSettings.lua, src/settings/CropStressSettingsPanel.lua, src/settings/SettingsHubBridge.lua, src/integrations/CropStressStateLedgerBridge.lua, src/integrations/CropStressNetworkSyncBridge.lua, src/integrations/CropStressMasterHUDBridge.lua, src/events/CropStressMoistureInitEvent.lua, src/events/CropStressHeatRequestEvent.lua, src/events/CropStressHeatResultEvent.lua, src/SaveLoadHandler.lua, src/gui/CsDialogLoader.lua, src/events/CropStressSettingsSyncEvent.lua, src/events/CropStressIrrigateNowEvent.lua, src/events/CropStressIrrigateNowResultEvent.lua, src/CropStressManager.lua, src/ui/CsRfPdaGuest.lua, gui/CropConsultantDialog.lua, gui/IrrigationScheduleDialog.lua, tools/test/lua/maint165_main_world.lua, tools/test/lua/SCS-273-world.lua, main.lua
-- SCS-273 FIELD WATER IN MILLIMETRES: placed irrigation, its money and its source
-- water under f (spec part A, section 4, wiring rows 5 and 8; criteria 10 and 20;
-- decision A-10).
--
-- Before part A a pivot added 0.018 of the store per running game hour and cost
-- its hourly price per game hour, whatever the month length: at 1 day per month a
-- game hour stands for 30 real hours, so a pivot gave and cost one thirtieth of a
-- real month's running per real month. Irrigate Now was free and drew one hour.
-- Now one running game hour gives and costs f running real hours (3.4875 mm per
-- real hour on any soil: 0.018 x 155 / 0.8, the water a loam field got), the
-- finite source is drawn and refilled x f, and Irrigate Now is drawn and charged
-- like one running game hour.
--
-- Every row enters through main.lua's manager: CropStressManager:onHourlyTick for
-- the scheduled pivot, IrrigationManager:runIrrigateNowHost for Irrigate Now.

local function group(name, fn)
    local ok, err = pcall(fn)
    if not ok then T.ok(name .. " [group crashed]", false, tostring(err)) end
end
local W = WaterBalance
local q = S273.quiet

local mgr
group("I0 entry", function()
    S273.setClock(4, 15, 1, 1)
    mgr = S273.start()
    T.ok("I0 [reached] main.lua built the manager and field 7 is tracked", mgr ~= nil and mgr.soilSystem.fieldData[7] ~= nil)
    T.eq("I0 field 7 is loam", mgr.soilSystem.fieldData[7].soilType, "loamy")
    T.ok("I0 the restore barrier opened the water routes", q(function() end) == nil)
end)

local MM_PER_REAL_HOUR = 0.018 * 155 / 0.8

-- A pivot leaves the way the game removes one: stopped first (its field-wide
-- rate leaves the soil's accumulator), then deregistered.
function removePivot()
    q(function() mgr.irrigationManager:deregisterIrrigationSystem(50) end)
end

-- Every 10 m cell of field 7 at one value, so the field value is the cells' own
-- (a new cell would otherwise start from the mean of the cells already wet).
local function fillCells(v)
    local soil = mgr.soilSystem
    local d = soil.fieldData[7]
    d.cells, d.cellSum, d.cellCount = {}, 0, 0
    q(function() soil:setMoisture(7, v) end)
    for cx = 10, 19 do for cz = 10, 19 do q(function() soil:_writeCell(7, cx, cz, v) end) end end
    soil._lastSettledDay = S273.env.currentMonotonicDay
end

group("C10 a pivot hour under f", function()
    -- Night, flat window: no demand. 1 day per period: f = 30.44.
    S273.setClock(4, 15, 1, 1)
    local f = W.timeFactor(1)
    local sys = S273.addPivot()
    fillCells(0.2)                          -- 31 mm + 106 mm stays below FC: no drainage
    local before = S273.waterMm(7)
    S273.MONEY = {}
    S273.tick(1)
    local gained = S273.waterMm(7) - before
    T.near("C10 one running game hour at f 30.44 gives 3.4875 x 30.44 mm on loam", gained, MM_PER_REAL_HOUR * f, 1e-6)
    T.near("C10 and costs $32 x 30.44 to the pivot's owner", S273.spent(1), 32 * f, 1e-6)
    T.near("C10 the helper says the same", mgr.irrigationManager:getApplicationMm(sys, 1), MM_PER_REAL_HOUR * f, 1e-9)
    -- At 30 days per period the same game hour gives and costs about one real hour.
    S273.setClock(4, 15, 1, 30)
    fillCells(0.2)
    before = S273.waterMm(7)
    S273.MONEY = {}
    S273.tick(1)
    local f30 = W.timeFactor(30)
    T.near("C10 at 30 days per period: 3.4875 x f mm", S273.waterMm(7) - before, MM_PER_REAL_HOUR * f30, 1e-6)
    T.near("C10 and $32 x f", S273.spent(1), 32 * f30, 1e-6)
    T.near("C10 the published rate is store per game hour x f", mgr:getIrrigationRate(7),
        (sys.isActive and 0.018 or 0) * f30, 1e-9)
    removePivot()
end)

group("C10b one real month of running costs the same at every month length", function()
    local totals = {}
    for _, dpp in ipairs({ 1, 28 }) do
        S273.setClock(4, 1, 1, dpp)
        local sys = S273.addPivot()
        sys.schedule.startHour, sys.schedule.endHour = 2, 3     -- one hour a day
        S273.MONEY = {}
        for _ = 1, dpp * 24 do S273.tick(1) end
        totals[dpp] = S273.spent(1)
        removePivot()
    end
    T.ok("C10b one game month of a daily one-hour schedule costs within 1% at 1 and 28 days per period",
        math.abs(totals[1] - totals[28]) / totals[28] < 0.01, string.format("$%.0f vs $%.0f", totals[1], totals[28]))
end)

group("C20 finite water x f", function()
    mgr.settings.finiteWater = true
    mgr.settings.experimentalSystems = true
    S273.setClock(4, 15, 1, 1)
    local f = W.timeFactor(1)
    local sys = S273.addPivot({ finite = true, capacity = 500, remaining = 100 })
    T.ok("C20 finite water is live", mgr.irrigationManager:isFiniteWaterActive() == true)
    fillCells(0.2)
    S273.MONEY = {}
    S273.tick(1)
    T.near("C20 one scheduled game hour draws f source-hours", mgr.irrigationManager.waterSources[1].waterRemaining,
        100 - f, 1e-6)
    T.near("C20 and costs $32 x f", S273.spent(1), 32 * f, 1e-6)
    -- Rain refill: one raining game hour refills 2.0 x scale x f.
    S273.SKY.rain = 0.5
    local src = mgr.irrigationManager.waterSources[1]
    local beforeRem = src.waterRemaining
    S273.tick(1)
    T.near("C20 a raining game hour refills 2.0 x 0.5 x f and the hour draws f", src.waterRemaining,
        beforeRem + 2.0 * 0.5 * f - f, 1e-6)
    S273.SKY.rain = 0
    -- A source with less than one game hour of water serves a fraction of it.
    src.waterRemaining = f / 2
    fillCells(0.2)
    local wBefore = S273.waterMm(7)
    S273.MONEY = {}
    S273.tick(1)
    T.near("C20 half a game hour of source water gives half the water", S273.waterMm(7) - wBefore,
        MM_PER_REAL_HOUR * f / 2, 1e-6)
    T.near("C20 and half the money", S273.spent(1), 32 * f / 2, 1e-6)
    removePivot()
    mgr.settings.finiteWater = false
end)

group("C20b Irrigate Now is one running hour x f (A-10)", function()
    S273.setClock(4, 15, 1, 1)
    local f = W.timeFactor(1)
    -- Unlimited source.
    local sys = S273.addPivot()
    sys.schedule.activeDays = { false, false, false, false, false, false, false }
    fillCells(0.2)
    local before = S273.waterMm(7)
    S273.MONEY = {}
    local r
    q(function() r = mgr.irrigationManager:runIrrigateNowHost(50) end)
    T.eq("C20b Irrigate Now is accepted", r and r.resultCode, "success")
    T.near("C20b it gives one running game hour of water (3.4875 x f mm)", S273.waterMm(7) - before, MM_PER_REAL_HOUR * f, 1e-6)
    T.near("C20b and is charged like one running game hour ($32 x f)", S273.spent(1), 32 * f, 1e-6)
    -- Finite source: it draws f source-hours. (#296: a system takes one Irrigate Now
    -- per game hour, so each press below is in a new game hour.)
    S273.advance(1)
    mgr.settings.finiteWater = true
    mgr.settings.experimentalSystems = true
    mgr.irrigationManager.waterSources[1].finite = true
    mgr.irrigationManager.waterSources[1].capacity = 500
    mgr.irrigationManager.waterSources[1].waterRemaining = 100
    S273.MONEY = {}
    q(function() r = mgr.irrigationManager:runIrrigateNowHost(50) end)
    T.near("C20b on a finite source it draws f source-hours", mgr.irrigationManager.waterSources[1].waterRemaining, 100 - f, 1e-6)
    T.near("C20b and is charged $32 x f", S273.spent(1), 32 * f, 1e-6)
    S273.advance(1)
    mgr.irrigationManager.waterSources[1].waterRemaining = f / 4
    S273.MONEY = {}
    q(function() r = mgr.irrigationManager:runIrrigateNowHost(50) end)
    T.eq("C20b a source with a quarter hour left serves part of it", r and r.resultCode, "partial")
    T.near("C20b and is charged for the part it served", S273.spent(1), 32 * f / 4, 1e-6)
    -- The costs setting still switches every charge off.
    S273.advance(1)
    mgr.irrigationManager.costsEnabled = false
    mgr.irrigationManager.waterSources[1].waterRemaining = 100
    S273.MONEY = {}
    q(function() r = mgr.irrigationManager:runIrrigateNowHost(50) end)
    T.eq("C20b with irrigation costs off, Irrigate Now charges nothing", S273.spent(1), 0)
    mgr.irrigationManager.costsEnabled = true
    mgr.settings.finiteWater = false
    removePivot()
end)

group("C20c a rain-key pivot settles water and money x f", function()
    S273.setClock(4, 15, 1, 1)
    local f = W.timeFactor(1)
    local sys = S273.addPivot({ fitted = true })
    fillCells(0.2)
    q(function() mgr.irrigationManager:activateSystem(50) end)
    -- The settle writes at the field's member anchor (one place, RSF-F247 item 8).
    local soil = mgr.soilSystem
    local ax, az = soil:_memberAnchor(7)
    local cx, cz = soil:worldToCell(ax, az)
    local before = W.valueToMm(soil.fieldData[7].cells[cx][cz].moisture, W.SOILS.loamy)
    S273.MONEY = {}
    sys.activeGameHoursSinceSettle = 1
    q(function() mgr.irrigationManager:settleFittedSystem(sys, "HOURLY") end)
    local after = W.valueToMm(soil.fieldData[7].cells[cx][cz].moisture, W.SOILS.loamy)
    T.near("C20c one settled game hour gives 3.4875 x f mm (at the member anchor)", after - before, MM_PER_REAL_HOUR * f, 1e-6)
    T.near("C20c and costs $32 x f", S273.spent(1), 32 * f, 1e-6)
    q(function() mgr.irrigationManager:deactivateSystem(50) end)
    removePivot()
end)

group("C20d the field-wide fallback of a running pivot x f", function()
    -- A pivot started by the schedule also feeds the field-wide accumulator (the
    -- route a field without positional water takes). One game hour of it is f real hours.
    S273.setClock(4, 15, 1, 1)
    local f = W.timeFactor(1)
    local soil = mgr.soilSystem
    local sys = S273.addPivot()
    q(function() mgr.irrigationManager:activateSystem(50) end)
    T.near("C20d the published rate of a running pivot is 0.018 x f per game hour", mgr:getIrrigationRate(7), 0.018 * f, 1e-9)
    fillCells(0.2)
    local before = S273.waterMm(7)
    q(function() soil:hourlyUpdate(mgr.weatherIntegration, 1, nil, false, {}) end)
    T.near("C20d one field-wide game hour gives 3.4875 x f mm", S273.waterMm(7) - before, MM_PER_REAL_HOUR * f, 1e-6)
    q(function() mgr.irrigationManager:deactivateSystem(50) end)
    removePivot()
end)

group("C8 the absorption cap is mm per real hour x f", function()
    S273.setClock(4, 15, 1, 10)
    T.near("C8 the field's own budget: loam 15 mm per real hour x f per game hour",
        mgr.soilSystem:infiltrationMmPerGameHour(7), 15 * W.timeFactor(10), 1e-9)
    local cap = SoilMoistureSystem.capacityPerHour(W.SOILS.loamy.infiltrationMmPerHour * W.timeFactor(10), nil, nil, 1.0)
    T.near("C8 loam: 15 mm per real hour x f per game hour", cap, 15 * W.timeFactor(10), 1e-9)
    T.near("C8 compaction 40 takes 40% off", SoilMoistureSystem.capacityPerHour(25, 40, 2, 1.0), 15, 1e-9)
end)
