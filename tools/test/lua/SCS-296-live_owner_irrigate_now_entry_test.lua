--!load: src/WaterBalance.lua, src/CropCoefficient.lua, src/WeatherIntegration.lua, src/SoilFineSnapshot.lua, src/CropStressModifier.lua, src/HUDOverlay.lua, src/CropConsultant.lua, src/NPCIntegration.lua, src/FinanceIntegration.lua, src/CoursePlayIntegration.lua, src/integrations/OptionScalingResolver.lua, src/ReleaseGate.lua, src/maps/CropStressValueMap.lua, src/SoilMoistureSystem.lua, src/SoilMoistureGround.lua, src/IrrigationManager.lua, src/RunoffSystem.lua, src/settings/CropStressSettings.lua, src/settings/CropStressSettingsPanel.lua, src/settings/SettingsHubBridge.lua, src/integrations/CropStressStateLedgerBridge.lua, src/integrations/CropStressNetworkSyncBridge.lua, src/integrations/CropStressMasterHUDBridge.lua, src/events/CropStressMoistureInitEvent.lua, src/events/CropStressHeatRequestEvent.lua, src/events/CropStressHeatResultEvent.lua, src/SaveLoadHandler.lua, src/gui/CsDialogLoader.lua, src/events/CropStressSettingsSyncEvent.lua, src/events/CropStressIrrigateNowEvent.lua, src/events/CropStressIrrigateNowResultEvent.lua, src/CropStressManager.lua, src/ui/CsRfPdaGuest.lua, gui/CropConsultantDialog.lua, gui/IrrigationScheduleDialog.lua, tools/test/lua/maint165_main_world.lua, tools/test/lua/SCS-273-world.lua, main.lua
-- SCS-296 PR 1: the LIVE OWNER on every path, and the Irrigate Now limit (decisions 6
-- and 7 of the proposal on #296, accepted as R-137).
--
-- Before: a pivot's owner was read once at registration. After a sale the field-owner
-- test still used the old farm (the new owner's own field got no water), the pump binding
-- kept the old farm's pump, the fitted-pivot bill went to the old farm, and a pivot whose
-- owner is NOBODY (15) was served and billed. Irrigate Now could be pressed again and
-- again: each press was another running hour of water and money, also in the hour the
-- schedule already watered.
--
-- Every row enters through main.lua's manager: CropStressManager:onHourlyTick for the
-- scheduled pivot, IrrigationManager:runIrrigateNowHost for Irrigate Now, and the two
-- save surfaces (saveToXMLFile / loadFromXMLFile, buildStateTable / applyStateTable).

local function group(name, fn)
    local ok, err = pcall(fn)
    if not ok then T.ok(name .. " [group crashed]", false, tostring(err)) end
end
local W = WaterBalance
local q = S273.quiet

local mgr, im
group("O0 entry", function()
    S273.setClock(4, 15, 1, 15)
    mgr = S273.start()
    im = mgr.irrigationManager
    T.ok("O0 [reached] main.lua built the manager and field 7 is tracked", mgr ~= nil and mgr.soilSystem.fieldData[7] ~= nil)
end)

local OWNER = 1
local function addPivot(opts)
    local sys = S273.addPivot(opts)
    -- The pump is a placeable too; its owner is read live.
    local src = im.waterSources[1]
    src.farmId = 1
    src.placeable = { id = 1, getOwnerFarmId = function() return 1 end }
    sys.placeable.getOwnerFarmId = function() return OWNER end
    return sys
end
local function removePivot()
    q(function() im:deregisterIrrigationSystem(50) end)
    im.waterSources[1], im.waterSources[2] = nil, nil
    OWNER = 1
    g_farmlandManager.farmlandMapping[7] = 1
    g_currentMission.getFarmId = function() return 1 end
end
local function fillCells(v)
    local soil = mgr.soilSystem
    local d = soil.fieldData[7]
    d.cells, d.cellSum, d.cellCount = {}, 0, 0
    q(function() soil:setMoisture(7, v) end)
    for cx = 10, 19 do for cz = 10, 19 do q(function() soil:_writeCell(7, cx, cz, v) end) end end
    soil._lastSettledDay = S273.env.currentMonotonicDay
end

group("O1 a sold pivot waters, binds and bills by its new owner", function()
    S273.setClock(4, 15, 1, 15)
    local sys = addPivot()
    -- The pivot is sold to farm 2, which also owns the field and has its own pump.
    OWNER = 2
    g_farmlandManager.farmlandMapping[7] = 2
    im.waterSources[2] = { id = 2, x = 150, y = 0, z = 150, farmId = 2, hasWater = true, finite = false,
        capacity = 0, waterRemaining = 0, waterUnitsRefillPerRainHour = 2.0,
        placeable = { id = 2, getOwnerFarmId = function() return 2 end } }
    fillCells(0.2)
    local before = S273.waterMm(7)
    S273.MONEY = {}
    S273.tick(1)
    T.eq("O1 the system's owner is the live owner", sys.ownerFarmId, 2)
    T.eq("O1 the pivot binds to the new owner's pump", sys.waterSourceId, 2)
    T.ok("O1 the new owner's field gets the water", S273.waterMm(7) - before > 1)
    T.ok("O1 the new owner pays", S273.spent(2) > 0)
    T.eq("O1 the old owner pays nothing", S273.spent(1), 0)
    removePivot()
end)

group("O2 a pivot with no owner is not served and not billed", function()
    for _, nobody in ipairs({ 15, 0 }) do
        S273.setClock(4, 15, 1, 15)
        local sys = addPivot()
        OWNER = nobody
        fillCells(0.2)
        local before = S273.waterMm(7)
        S273.MONEY = {}
        S273.tick(1)
        T.eq("O2 owner " .. nobody .. ": no water", S273.waterMm(7) - before, 0)
        T.eq("O2 owner " .. nobody .. ": no bill to farm " .. nobody, S273.spent(nobody), 0)
        T.eq("O2 owner " .. nobody .. ": no bill to the old owner", S273.spent(1), 0)
        T.eq("O2 owner " .. nobody .. ": no money moved", #S273.MONEY, 0)
        T.eq("O2 owner " .. nobody .. ": the pivot has no pump bound", sys.waterSourceId, nil)
        removePivot()
    end
end)

group("O2b the finite-water planner serves and bills by the live owner too", function()
    mgr.settings.finiteWater = true
    mgr.settings.experimentalSystems = true
    S273.setClock(4, 15, 1, 15)
    local sys = addPivot({ finite = true, capacity = 500, remaining = 100 })
    OWNER = 15
    S273.MONEY = {}
    S273.tick(1)
    T.eq("O2b NOBODY's pivot draws nothing from the finite pump", im.waterSources[1].waterRemaining, 100)
    T.eq("O2b and moves no money", #S273.MONEY, 0)
    removePivot()
    mgr.settings.finiteWater = false
end)

group("O3 a fitted pivot's settle is billed to the live owner", function()
    S273.setClock(4, 15, 1, 15)
    local sys = addPivot({ fitted = true })
    OWNER = 2
    g_farmlandManager.farmlandMapping[7] = 2
    im.waterSources[2] = { id = 2, x = 150, y = 0, z = 150, farmId = 2, hasWater = true, finite = false,
        capacity = 0, waterRemaining = 0, waterUnitsRefillPerRainHour = 2.0,
        placeable = { id = 2, getOwnerFarmId = function() return 2 end } }
    sys.activeGameHoursSinceSettle = 1
    S273.MONEY = {}
    q(function() im:settleFittedSystem(sys, "HOURLY") end)
    T.ok("O3 the new owner pays the settle", S273.spent(2) > 0)
    T.eq("O3 the old owner pays nothing", S273.spent(1), 0)
    -- And a fitted pivot with no owner settles nothing.
    sys.activeGameHoursSinceSettle = 1
    OWNER = 15
    S273.MONEY = {}
    q(function() im:settleFittedSystem(sys, "HOURLY") end)
    T.eq("O3 NOBODY's fitted pivot is not billed", #S273.MONEY, 0)
    removePivot()
end)

group("O4 Irrigate Now answers the live owner only", function()
    S273.setClock(4, 15, 1, 15)
    local sys = addPivot()
    sys.schedule.activeDays = { false, false, false, false, false, false, false }
    -- The retained id says farm 1; the live owner is farm 2: farm 1 is refused.
    OWNER = 2
    g_farmlandManager.farmlandMapping[7] = 2
    im.waterSources[2] = { id = 2, x = 150, y = 0, z = 150, farmId = 2, hasWater = true, finite = false,
        capacity = 0, waterRemaining = 0, waterUnitsRefillPerRainHour = 2.0,
        placeable = { id = 2, getOwnerFarmId = function() return 2 end } }
    local r
    q(function() r = im:applyIrrigateNowTransaction(50, 1) end)
    T.eq("O4 the old owner is refused", r.resultCode, "wrong_farm")
    -- A requester that the engine resolves to farm 15 is no owner either.
    OWNER = 15
    q(function() r = im:applyIrrigateNowTransaction(50, 15) end)
    T.eq("O4 farm 15 is not served as an owner", r.accepted, false)
    T.eq("O4 and is refused as the wrong farm", r.resultCode, "wrong_farm")
    -- The new owner gets its water.
    OWNER = 2
    fillCells(0.2)
    local before = S273.waterMm(7)
    S273.MONEY = {}
    q(function() r = im:applyIrrigateNowTransaction(50, 2) end)
    T.eq("O4 the new owner is served", r.resultCode, "success")
    T.ok("O4 and its field gets the water", S273.waterMm(7) - before > 1)
    T.ok("O4 and it pays", S273.spent(2) > 0)
    removePivot()
end)

group("O5 one Irrigate Now per system per game hour", function()
    S273.setClock(4, 15, 1, 15)
    local f = W.timeFactor(15)
    local sys = addPivot()
    sys.schedule.activeDays = { false, false, false, false, false, false, false }
    fillCells(0.2)
    local before = S273.waterMm(7)
    S273.MONEY = {}
    local r
    q(function() r = im:runIrrigateNowHost(50) end)
    T.eq("O5 the first press is served", r.resultCode, "success")
    local gained1 = S273.waterMm(7) - before
    local spent1 = S273.spent(1)
    T.ok("O5 the first press gives water and costs money", gained1 > 1 and spent1 > 0)
    q(function() r = im:runIrrigateNowHost(50) end)
    T.eq("O5 the second press in the same game hour is refused", r.resultCode, "hour_used")
    T.eq("O5 it is not accepted", r.accepted, false)
    T.near("O5 it gives no water", S273.waterMm(7) - before, gained1, 1e-9)
    T.near("O5 it costs nothing", S273.spent(1), spent1, 1e-9)
    q(function() r = im:runIrrigateNowHost(50) end)
    T.eq("O5 the third press is refused too", r.resultCode, "hour_used")
    T.near("O5 and still costs nothing", S273.spent(1), spent1, 1e-9)
    -- The next game hour a press is served again.
    S273.advance(1)
    q(function() r = im:runIrrigateNowHost(50) end)
    T.eq("O5 the next game hour a press is served", r.resultCode, "success")
    T.near("O5 and costs the same one hour again", S273.spent(1) - spent1, spent1, 1e-9)
    removePivot()
end)

group("O5b a press in the hour the schedule watered or is watering is refused", function()
    S273.setClock(4, 15, 1, 15)
    local sys = addPivot()          -- scheduled every hour
    fillCells(0.2)
    S273.tick(1)                    -- the hour's scheduled water
    T.ok("O5b the pivot ran this hour", sys.isActive == true)
    local before = S273.waterMm(7)
    S273.MONEY = {}
    local r
    q(function() r = im:runIrrigateNowHost(50) end)
    T.eq("O5b a press while the window runs is refused", r.resultCode, "hour_used")
    T.eq("O5b it gives no water", S273.waterMm(7), before)
    T.eq("O5b it costs nothing", #S273.MONEY, 0)
    -- The window ends: the hour after it, a press is served.
    sys.schedule.activeDays = { false, false, false, false, false, false, false }
    S273.tick(1)
    T.ok("O5b the pivot stopped", sys.isActive == false)
    q(function() r = im:runIrrigateNowHost(50) end)
    T.eq("O5b after the window a press is served", r.resultCode, "success")
    removePivot()
end)

group("O5c a refused press leaves the finite source alone", function()
    mgr.settings.finiteWater = true
    mgr.settings.experimentalSystems = true
    S273.setClock(4, 15, 1, 15)
    local sys = addPivot({ finite = true, capacity = 500, remaining = 100 })
    sys.schedule.activeDays = { false, false, false, false, false, false, false }
    fillCells(0.2)
    local r
    q(function() r = im:runIrrigateNowHost(50) end)
    local after1 = im.waterSources[1].waterRemaining
    T.ok("O5c the first press drew from the pump", r.resultCode == "success" and after1 < 100)
    q(function() r = im:runIrrigateNowHost(50) end)
    T.eq("O5c the second press is refused", r.resultCode, "hour_used")
    T.eq("O5c and the pump keeps its water", im.waterSources[1].waterRemaining, after1)
    removePivot()
    mgr.settings.finiteWater = false
end)

local function pump2(farm)
    im.waterSources[2] = { id = 2, x = 150, y = 0, z = 150, farmId = farm, hasWater = true, finite = false,
        capacity = 0, waterRemaining = 0, waterUnitsRefillPerRainHour = 2.0,
        placeable = { id = 2, getOwnerFarmId = function() return farm end } }
end

group("O1b the field-owner test of the coverage write reads the live owner", function()
    S273.setClock(4, 15, 1, 15)
    local sys = addPivot()
    OWNER = 2
    g_farmlandManager.farmlandMapping[7] = 2
    pump2(2)
    fillCells(0.2)
    local ev
    q(function() ev = im:applyGainToSystemCoverage(sys, 5) end)
    T.eq("O1b the new owner's field is written", ev.fields[7], "ACCEPTED")
    -- The same call by a pivot whose live owner does not own the field is refused.
    OWNER = 1
    q(function() ev = im:applyGainToSystemCoverage(sys, 5) end)
    T.eq("O1b a pivot whose owner does not own the field is refused", ev.fields[7], "REFUSED")
    removePivot()
end)

group("O1c a sold pump leaves its old farm's pivots, and the pivot finds the new owner's pump", function()
    S273.setClock(4, 15, 1, 15)
    local sys = addPivot()
    -- The pump (source 1) is sold to farm 2; the row's stored farm id is stale.
    local pumpOwner = 2
    im.waterSources[1].placeable.getOwnerFarmId = function() return pumpOwner end
    q(function() im:syncSystemOwner(sys) end)
    T.eq("O1c the farm 1 pivot no longer uses farm 2's pump", sys.waterSourceId, nil)
    T.eq("O1c and has no pressure", sys.pressureMultiplier, 0)
    -- The pivot is sold to farm 2 as well: it binds to the pump by the live owner of the pump.
    OWNER = 2
    q(function() im:syncSystemOwner(sys) end)
    T.eq("O1c the farm 2 pivot binds to the pump farm 2 now owns", sys.waterSourceId, 1)
    T.ok("O1c with pressure", sys.pressureMultiplier > 0)
    removePivot()
end)

group("O1d the schedule check stops a running pivot that lost its owner", function()
    S273.setClock(4, 15, 1, 15)
    local sys = addPivot()
    sys.manualMode = true
    q(function() im:activateSystem(50) end)
    T.ok("O1d a manual pivot is running", sys.isActive == true)
    OWNER = 15
    q(function() im:applyScheduleNow() end)
    T.ok("O1d it stops when its owner is NOBODY", sys.isActive == false)
    T.eq("O1d and has no pump", sys.waterSourceId, nil)
    -- The owner is back: it binds again.
    OWNER = 1
    q(function() im:applyScheduleNow() end)
    T.eq("O1d a pivot whose owner is back binds to the pump again", sys.waterSourceId, 1)
    removePivot()
end)

group("O5d a press in an hour the schedule watered a stopped (manual) pivot is refused", function()
    S273.setClock(4, 15, 1, 15)
    local sys = addPivot()
    sys.manualMode = true            -- the player owns Start/Stop; the schedule still waters (SCS-E3)
    fillCells(0.2)
    local before = S273.waterMm(7)
    S273.tick(1)
    T.ok("O5d the window watered the stopped pivot", S273.waterMm(7) - before > 1 and sys.isActive == false)
    local r
    q(function() r = im:runIrrigateNowHost(50) end)
    T.eq("O5d a press in that hour is refused", r.resultCode, "hour_used")
    removePivot()
end)

group("O7 registration reads the live owner of the pivot and of the pump", function()
    S273.setClock(4, 15, 1, 15)
    local pump = { id = 61, posX = 150, posZ = 150, ownerFarmId = 1, waterFlowCapacity = 1000,
        getOwnerFarmId = function() return 2 end }
    q(function() im:registerWaterSource(pump) end)
    T.eq("O7 the pump row has the live owner, not the placeable's old field", im.waterSources[61].farmId, 2)
    local piv = { id = 62, irrigationType = "pivot", posX = 150, posZ = 150, ownerFarmId = 1, radius = 100,
        getOwnerFarmId = function() return 2 end }
    q(function() im:registerIrrigationSystem(piv) end)
    T.eq("O7 the pivot row has the live owner", im.systems[62].ownerFarmId, 2)
    T.eq("O7 and binds to the pump of that owner", im.systems[62].waterSourceId, 61)
    -- An owner of NOBODY at registration binds nothing.
    local nobodyPiv = { id = 63, irrigationType = "pivot", posX = 150, posZ = 150, ownerFarmId = 1, radius = 100,
        getOwnerFarmId = function() return 15 end }
    q(function() im:registerIrrigationSystem(nobodyPiv) end)
    T.eq("O7 a pivot registered with no owner has no owner", im.systems[63].ownerFarmId, nil)
    T.eq("O7 and no pump", im.systems[63].waterSourceId, nil)
    q(function() im:deregisterIrrigationSystem(62); im:deregisterIrrigationSystem(63); im:deregisterWaterSource(61) end)
end)

group("O2c the finite planner draws the new owner's pump", function()
    mgr.settings.finiteWater = true
    mgr.settings.experimentalSystems = true
    S273.setClock(4, 15, 1, 15)
    local sys = addPivot({ finite = true, capacity = 500, remaining = 100 })
    OWNER = 2
    g_farmlandManager.farmlandMapping[7] = 2
    pump2(2)
    im.waterSources[2].finite, im.waterSources[2].capacity, im.waterSources[2].waterRemaining = true, 500, 100
    S273.MONEY = {}
    S273.tick(1)
    T.eq("O2c the old owner's pump keeps its water", im.waterSources[1].waterRemaining, 100)
    T.ok("O2c the new owner's pump gives it", im.waterSources[2].waterRemaining < 100)
    T.ok("O2c the new owner pays", S273.spent(2) > 0 and S273.spent(1) == 0)
    removePivot()
    mgr.settings.finiteWater = false
end)

group("O2e the incumbent scheduled pass serves no system without an owner", function()
    S273.setClock(4, 15, 1, 15)
    local sys = addPivot()
    local key = S273.env.currentMonotonicDay * 24 + S273.env.currentHour
    local served
    q(function() served = im:collectScheduledHours(1, key) end)
    T.eq("O2e a pivot with an owner is served", served[50], 1)
    OWNER = 15
    q(function() served = im:collectScheduledHours(1, key) end)
    T.eq("O2e a pivot of NOBODY is not served", served[50], nil)
    -- Also when its pump belongs to NOBODY too.
    OWNER = 1
    im.waterSources[1].placeable.getOwnerFarmId = function() return 15 end
    OWNER = 15
    q(function() served = im:collectScheduledHours(1, key) end)
    T.eq("O2e a pivot and a pump of NOBODY: not served", served[50], nil)
    removePivot()
end)

group("O5e a press on a manual pivot that is running is refused", function()
    S273.setClock(4, 15, 1, 15)
    local sys = addPivot()
    sys.schedule.activeDays = { false, false, false, false, false, false, false }
    sys.manualMode = true
    q(function() im:activateSystem(50) end)
    local r
    q(function() r = im:runIrrigateNowHost(50) end)
    T.eq("O5e a running pivot refuses a press", r.resultCode, "hour_used")
    q(function() im:deactivateSystem(50) end)
    removePivot()
end)

group("O2d the hourly bill skips a running system whose owner is NOBODY", function()
    S273.setClock(4, 15, 1, 15)
    local sys = addPivot()
    sys.manualMode = true
    q(function() im:activateSystem(50) end)
    OWNER = 15
    S273.MONEY = {}
    q(function() mgr.financeIntegration:chargeHourlyCosts(1) end)
    T.eq("O2d nothing is billed", #S273.MONEY, 0)
    OWNER = 1
    S273.MONEY = {}
    q(function() mgr.financeIntegration:chargeHourlyCosts(1) end)
    T.ok("O2d the live owner is billed while the pivot runs", S273.spent(1) > 0)
    q(function() im:deactivateSystem(50) end)
    removePivot()
end)

-- A save and a reload cannot repeat a press: the hour key is saved on both surfaces.
local function fakeXml()
    local x = { data = {} }
    local set = function(self, k, v) self.data[k] = v end
    local get = function(self, k, d) local v = self.data[k]; if v == nil then return d end return v end
    x.setInt, x.setFloat, x.setBool, x.setString = set, set, set, set
    x.getInt, x.getFloat, x.getBool, x.getString = get, get, get, get
    x.hasProperty = function(self, k) return self.data[k] ~= nil end
    return x
end

group("O6 a reload cannot repeat an Irrigate Now (both save surfaces)", function()
    S273.setClock(4, 15, 1, 15)
    local sys = addPivot()
    sys.schedule.activeDays = { false, false, false, false, false, false, false }
    fillCells(0.2)
    local r
    q(function() r = im:runIrrigateNowHost(50) end)
    T.eq("O6 the press is served", r.resultCode, "success")
    local xml = fakeXml()
    q(function() mgr.saveLoad:saveToXMLFile(xml, "cs") end)
    local state
    q(function() state = mgr.saveLoad:buildStateTable() end)
    T.ok("O6 the XML save carries the hour key", xml.data["cs.irrigation.system(0)#lastWaterHour"] ~= nil)
    T.ok("O6 the ledger state carries the hour key", state.irrigation[50] ~= nil and state.irrigation[50].lastWaterHour ~= nil)
    -- The reload: the runtime key is gone, the saved state is applied.
    sys.lastWaterHourKey = nil
    q(function() r = nil; mgr.saveLoad:applyStateTable(state) end)
    T.ok("O6 the ledger load restores the key", sys.lastWaterHourKey ~= nil)
    q(function() r = im:runIrrigateNowHost(50) end)
    T.eq("O6 a press after the ledger reload is refused", r.resultCode, "hour_used")
    sys.lastWaterHourKey = nil
    q(function() mgr.saveLoad:loadFromXMLFile(xml, "cs") end)
    T.ok("O6 the XML load restores the key", sys.lastWaterHourKey ~= nil)
    q(function() r = im:runIrrigateNowHost(50) end)
    T.eq("O6 a press after the XML reload is refused", r.resultCode, "hour_used")
    -- An old save has no key: the first press is served.
    sys.lastWaterHourKey = nil
    local old = fakeXml()
    q(function() mgr.saveLoad:saveToXMLFile(old, "cs") end)
    old.data["cs.irrigation.system(0)#lastWaterHour"] = nil
    q(function() mgr.saveLoad:loadFromXMLFile(old, "cs") end)
    T.eq("O6 an old save restores no key", sys.lastWaterHourKey, nil)
    q(function() r = im:runIrrigateNowHost(50) end)
    T.eq("O6 and its first press is served", r.resultCode, "success")
    removePivot()
end)
