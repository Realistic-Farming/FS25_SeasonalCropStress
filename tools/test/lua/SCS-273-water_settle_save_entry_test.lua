--!load: src/WaterBalance.lua, src/CropCoefficient.lua, src/WeatherIntegration.lua, src/SoilFineSnapshot.lua, src/CropStressModifier.lua, src/HUDOverlay.lua, src/CropConsultant.lua, src/NPCIntegration.lua, src/FinanceIntegration.lua, src/CoursePlayIntegration.lua, src/integrations/OptionScalingResolver.lua, src/ReleaseGate.lua, src/maps/CropStressValueMap.lua, src/SoilMoistureSystem.lua, src/SoilMoistureGround.lua, src/IrrigationManager.lua, src/RunoffSystem.lua, src/settings/CropStressSettings.lua, src/settings/CropStressSettingsPanel.lua, src/settings/SettingsHubBridge.lua, src/integrations/CropStressStateLedgerBridge.lua, src/integrations/CropStressNetworkSyncBridge.lua, src/integrations/CropStressMasterHUDBridge.lua, src/events/CropStressMoistureInitEvent.lua, src/events/CropStressHeatRequestEvent.lua, src/events/CropStressHeatResultEvent.lua, src/SaveLoadHandler.lua, src/gui/CsDialogLoader.lua, src/events/CropStressSettingsSyncEvent.lua, src/CropStressManager.lua, src/ui/CsRfPdaGuest.lua, gui/CropConsultantDialog.lua, gui/IrrigationScheduleDialog.lua, tools/test/lua/maint165_main_world.lua, tools/test/lua/SCS-273-world.lua, main.lua
-- SCS-273 FIELD WATER IN MILLIMETRES: the daily lateral settle under f (wiring
-- row 8b, criterion 21) and the one reset of an old save (row 11, criteria 11 and
-- 22, decision A-8).
--
-- Before part A the daily settle moved 0.05 of each cell's difference from the
-- field mean per GAME day, so at 1 day per month a real month of redistribution
-- took 30 game months. An old save holds store values from the old drying, which
-- mean nothing in millimetres; part A resets them once, on the server, for a
-- loaded savegame only, after the restore barrier applied them and before the
-- fresh map seeds from the store.

local function group(name, fn)
    local ok, err = pcall(fn)
    if not ok then T.ok(name .. " [group crashed]", false, tostring(err)) end
end
local W = WaterBalance
local q = S273.quiet
local LOAM = W.SOILS.loamy

group("C21 the daily settle moves the same mm per real month at every month length", function()
    local results = {}
    for _, dpp in ipairs({ 1, 28 }) do
        S273.setClock(4, 1, 0, dpp)
        local mgr = S273.start()
        local soil = mgr.soilSystem
        local d = soil.fieldData[7]
        d.cells, d.cellSum, d.cellCount = {}, 0, 0
        q(function() soil:_writeCell(7, 10, 10, 0.9) end)   -- above FC
        q(function() soil:_writeCell(7, 11, 10, 0.2) end)
        for _ = 1, dpp do q(function() soil:settleDaily(1) end) end
        results[dpp] = { W.valueToMm(d.cells[10][10].moisture, LOAM), W.valueToMm(d.cells[11][10].moisture, LOAM) }
    end
    T.near("C21 the wet cell holds the same mm after one game month at 1 and 28 days per period",
        results[1][1], results[28][1], 1e-6)
    T.near("C21 the dry cell too", results[1][2], results[28][2], 1e-6)
    local a, b = W.valueToMm(0.9, LOAM), W.valueToMm(0.2, LOAM)
    local mean = (a + b) / 2
    T.near("C21 the difference from the mean shrinks by 0.95 per real day (0.95 ^ 30.44 per month)",
        results[1][1] - mean, (a - mean) * 0.95 ^ (365.25 / 12), 1e-6)
    T.near("C21 and the settle conserves the field's water in mm", results[1][1] + results[1][2], a + b, 1e-6)
end)

-- ---- the old-save reset -------------------------------------------------------------
-- A loaded save's staged snapshot (the shape SaveLoadHandler:loadFromXMLFile stages).
local function oldSnapshot(waterModel)
    return {
        fields = { [7] = { moisture = 0.05, stress = 0.4, soilType = "loamy", mapPending = 0.003 } },
        irrigation = {}, source = "XML", fieldCount = 1, waterModel = waterModel,
    }
end

local function loadWith(snapshot, opts)
    opts = opts or {}
    S273.setClock(7, 1, 0, 3)                       -- autumn: season start 0.55
    g_currentMission.missionInfo.isValid = opts.isValid ~= false
    if opts.isValidNil then g_currentMission.missionInfo.isValid = nil end
    local mgr = S273.start({ barrier = false })
    if opts.client then g_server = nil end
    local soil = mgr.soilSystem
    local order = {}
    local realSeed = soil.seedMapFromStore
    soil.seedMapFromStore = function(self, ...)
        order[#order + 1] = { "seed", self.fieldData[7].moisture }
        return realSeed(self, ...)
    end
    -- The pending stores and the absorption window hold old-unit values.
    soil.fieldData[7].mapPending = 0.003
    if opts.cells then
        -- What the restore leaves on a field with saved cells (#282): old-unit cells
        -- and the old-unit value of the ground with no cell.
        local d = soil.fieldData[7]
        d.cells = { [10] = { [10] = { moisture = 0.9 } } }
        d.cellCount, d.cellSum, d.background, d.areaM2 = 1, 0.9, 0.05, 100000
    end
    soil._mapWaterPending[7] = { [5] = 0.002 }
    soil:_absorptionState().cells["ZONE:10:1:1"] = { windowId = 5, used = 0.01, capacity = 0.018 }
    mgr.stressModifier.fieldStress = mgr.stressModifier.fieldStress or {}
    mgr.stressModifier.fieldStress[7] = 0.4
    -- Part D: the stress of a live field comes from its drought sums (the barrier
    -- recomputes it from them): 24 mm short of 200 mm on maize is a 12 % loss,
    -- 0.4 of the 0.30 cap.
    mgr.stressModifier.sumTp[7], mgr.stressModifier.sumD[7] = 200, 24
    if snapshot ~= nil then
        q(function() mgr.saveLoad:stageSnapshot(snapshot, "XML") end)
    end
    S273.LOG = {}
    S273.openBarrier(mgr)
    g_server = g_server or { broadcastEvent = function() end }
    return mgr, order
end

group("C11 an old save (no water model) resets once to the season start", function()
    local mgr, order = loadWith(oldSnapshot(nil))
    local soil = mgr.soilSystem
    T.near("C11 field water reset to the autumn season start (0.55)", soil.fieldData[7].moisture, 0.55, 1e-12)
    T.eq("C11 the saved crop stress is cleared", mgr.stressModifier.fieldStress[7] or 0, 0)
    T.eq("C22 the field-wide pending carry is cleared", soil.fieldData[7].mapPending or 0, 0)
    T.ok("C22 the positional pending store is cleared", soil._mapWaterPending[7] == nil)
    T.ok("C22 the absorption window rows are cleared", next(soil:_absorptionState().cells) == nil)
    T.ok("C22 the reset runs before the map seeds from the store", order[1] ~= nil and order[1][1] == "seed"
        and math.abs(order[1][2] - 0.55) < 1e-12)
    T.eq("C11 one log line", S273.logCount("old water model"), 1)
    -- The barrier runs once: a second call does not reset again.
    soil.fieldData[7].moisture = 0.3
    S273.openBarrier(mgr)
    T.near("C11 a second barrier call does not reset again", soil.fieldData[7].moisture, 0.3, 1e-12)
end)

group("C11b an old save with cells: the ground with no cell is reset with them (#282)", function()
    local mgr = loadWith(oldSnapshot(nil), { cells = true })
    local soil = mgr.soilSystem
    local d = soil.fieldData[7]
    T.near("C11b the cell is at the season start", d.cells[10][10].moisture, 0.55, 1e-12)
    T.near("C11b the background is at the season start", soil:_background(d), 0.55, 1e-12)
    T.near("C11b so the area-weighted field value is the season start", soil:getMoisture(7), 0.55, 1e-9)
end)

group("C11c an old save whose missionInfo.isValid is nil still resets (the loader treats only false as a new career)", function()
    local mgr = loadWith(oldSnapshot(nil), { isValidNil = true })
    T.eq("C11c one reset line", S273.logCount("old water model"), 1)
    T.near("C11c field water at the season start", mgr.soilSystem.fieldData[7].moisture, 0.55, 1e-12)
end)

group("C11 a save with the water model does not reset", function()
    local mgr = loadWith(oldSnapshot("mm1"))
    T.eq("C11 no reset line", S273.logCount("old water model"), 0)
    T.near("C11 the saved stress stays", mgr.stressModifier.fieldStress[7], 0.4, 1e-12)
end)

group("C22 a new career does not reset", function()
    local mgr = loadWith(nil, { isValid = false })
    T.eq("C22 no reset on a new career (missionInfo.isValid false)", S273.logCount("old water model"), 0)
    T.near("C22 the stress is untouched", mgr.stressModifier.fieldStress[7], 0.4, 1e-12)
end)

group("C22 a client does not reset", function()
    local mgr = loadWith(oldSnapshot(nil), { client = true })
    T.eq("C22 no reset off the server", S273.logCount("old water model"), 0)
    T.near("C22 the stress is untouched on the client", mgr.stressModifier.fieldStress[7], 0.4, 1e-12)
end)

group("C11 the save carries the water model", function()
    local mgr = loadWith(oldSnapshot("mm1"))
    local xml = {}
    function xml:setInt(k, v) self[k] = v end
    function xml:setFloat(k, v) self[k] = v end
    function xml:setBool(k, v) self[k] = v end
    function xml:setString(k, v) self[k] = v end
    q(function() mgr.saveLoad:saveToXMLFile(xml) end)
    T.eq("C11 the career XML root says waterModel=\"mm1\"", xml["careerSavegame.cropStress#waterModel"], "mm1")
    local tbl
    q(function() tbl = mgr.saveLoad:buildStateTable() end)
    T.eq("C11 the StateLedger table carries it too", tbl and tbl.waterModel, "mm1")
    -- A load reads it back into the staged snapshot.
    local get = {}
    for k, v in pairs(xml) do get[k] = v end
    function get:getInt(k) return rawget(self, k) end
    function get:getFloat(k) return rawget(self, k) end
    function get:getBool(k) return rawget(self, k) end
    function get:getString(k) return rawget(self, k) end
    function get:hasProperty(k) return rawget(self, k) ~= nil end
    q(function() mgr.saveLoad:loadFromXMLFile(get) end)
    T.eq("C11 a load stages the water model it read", mgr.saveLoad._staged.XML.waterModel, "mm1")
end)
