--!load: src/WaterBalance.lua, src/WeatherIntegration.lua, src/SoilFineSnapshot.lua, src/CropStressModifier.lua, src/HUDOverlay.lua, src/CropConsultant.lua, src/NPCIntegration.lua, src/FinanceIntegration.lua, src/integrations/OptionScalingResolver.lua, src/ReleaseGate.lua, src/maps/CropStressValueMap.lua, src/SoilMoistureSystem.lua, src/SoilMoistureGround.lua, src/IrrigationManager.lua, src/RunoffSystem.lua, src/settings/CropStressSettings.lua, src/settings/CropStressSettingsPanel.lua, src/settings/SettingsHubBridge.lua, src/integrations/CropStressStateLedgerBridge.lua, src/integrations/CropStressNetworkSyncBridge.lua, src/integrations/CropStressMasterHUDBridge.lua, src/events/CropStressMoistureInitEvent.lua, src/events/CropStressHeatRequestEvent.lua, src/events/CropStressHeatResultEvent.lua, src/SaveLoadHandler.lua, src/gui/CsDialogLoader.lua, src/events/CropStressSettingsSyncEvent.lua, src/CropStressManager.lua, src/ui/CsRfPdaGuest.lua, tools/test/lua/maint165_main_world.lua, main.lua
-- SCS-T1 THE READERS. The spec bar (SCS-T1-crop_window_names_spec_test.lua) pins the
-- resolver and the stress accrual. This bar pins the two player-facing readers of the
-- crop windows, through main.lua's real entry: the HUD row's "!" stress-window flag on
-- all three paths that set it (a single row and a Soil-merged block in
-- HUDOverlay:rebuildDisplayRows, and the first-open stub rows in HUDOverlay:toggle), and
-- the PDA's next-step tip (CsRfPdaGuest.buildNextStepLine). Before SCS-T1 both indexed CROP_WINDOWS by the
-- lowercased engine name, so a maize field in its window showed no "!" and no
-- "Sensitive growth window" tip.
--
-- The world is MAINT-269's, with a second field: farmland 7 and farmland 8. Each
-- field's crop and stage are set on its fieldState; the fruit name comes from
-- g_fruitTypeManager by fruitTypeIndex (5 on field 7, 6 on field 8). Moisture
-- is 0.35: under maize's 0.40 window threshold, over the PDA's 0.25 critical band.

local function group(name, fn)
    local ok, err = pcall(fn)
    if not ok then T.ok(name .. " [group crashed]", false, tostring(err)) end
end
local function quiet(fn)
    local realPrint = print
    print = function() end
    local ok, err = pcall(fn)
    print = realPrint
    if not ok then error(err, 0) end
end

Logging = Logging or { info = function() end, warning = function() end, error = function() end, devInfo = function() end }
Permission = Permission or { MASTER_USER = 1 }
Utils.overwrittenFunction = Utils.overwrittenFunction or function(oldFunc, newFunc)
    return function(self, ...) return newFunc(self, oldFunc, ...) end
end

local FIELD = { farmland = { id = 7 }, posX = 100, posZ = 100,
                fieldState = { fruitTypeIndex = 5, growthState = 0 } }
local FIELD8 = { farmland = { id = 8 }, posX = 300, posZ = 300,
                 fieldState = { fruitTypeIndex = 6, growthState = 1 } }
g_fieldManager = { fields = { FIELD, FIELD8 } }
g_farmlandManager = {
    getFarmlandAtWorldPosition = function(_, _x, _z) return { id = 7 } end,
    getFarmlandOwner = function(_, _id) return 1 end,
}
g_vehicleTypeManager = { types = {} }
Cutter = { processCutterArea = function() return 0, 0 end }

local FRUIT = { name = "MAIZE" }
local FRUIT8 = { name = "WHEAT" }
g_fruitTypeManager = { getFruitTypeByIndex = function(_, i) if i == 6 then return FRUIT8 end return FRUIT end }

local mgr
local mission = g_currentMission
mission.settingsHub = { registerModule = function() return true end }
g_settingsHub = nil

-- Plant `engineName` at `stage` on field 7, hold it at 0.35 moisture, and read both screens.
local function readers(engineName, stage)
    FRUIT.name = engineName
    FIELD.fieldState.growthState = stage
    quiet(function() mgr.soilSystem:setMoisture(7, 0.35) end)
    local row
    quiet(function() mgr.hudOverlay:rebuildDisplayRows() end)
    for _, r in ipairs(mgr.hudOverlay.displayRows or {}) do
        if r.fieldId == 7 then row = r end
    end
    local tip
    quiet(function() tip = CsRfPdaGuest.buildNextStepLine(7) end)
    return row, tip
end
local function row7()
    for _, r in ipairs(mgr.hudOverlay.displayRows or {}) do
        if r.fieldId == 7 then return r end
    end
    return nil
end
local function windowTip(tip) return type(tip) == "string" and tip:find("Sensitive growth window", 1, true) ~= nil end

group("E0 entry", function()
    g_server, g_client = { broadcastEvent = function() end }, nil
    quiet(function() Mission00.load(mission) end)
    quiet(function() Mission00.loadMission00Finished(mission) end)
    quiet(function() Mission00.onStartMission(mission) end)
    mgr = mission.cropStressManager
    quiet(function() mgr.soilSystem:enumerateFields() end)
    quiet(function() mgr:buildFieldMap() end)
    T.ok("E0 [reached] main.lua built the manager, fields 7 and 8 are tracked and mapped",
        mgr ~= nil and mgr.soilSystem.fieldData[7] ~= nil and mgr.fieldById[7] == FIELD
        and mgr.soilSystem.fieldData[8] ~= nil and mgr.fieldById[8] == FIELD8)
    T.near("E0 [reached] field 7 holds the set moisture", (function()
        quiet(function() mgr.soilSystem:setMoisture(7, 0.35) end)
        return mgr.soilSystem:getMoisture(7)
    end)(), 0.35, 1e-6)
end)

group("W in the window", function()
    -- Stage 4: inside the maize, soybean and rice windows ({4,5}, {4,5}, {3,4,5}). A
    -- literal, so the bar still runs (and fails by name) against the old table.
    local stage = 4
    for _, name in ipairs({ "MAIZE", "SOYBEAN", "RICELONGGRAIN", "CORN" }) do
        local row, tip = readers(name, stage)
        T.ok("W " .. name .. " NAMED: the HUD row flags the stress window", row ~= nil and row.inStressWindow == true,
            "row " .. tostring(row) .. " inStressWindow " .. tostring(row and row.inStressWindow))
        T.ok("W " .. name .. " NAMED: the PDA tip says Sensitive growth window", windowTip(tip), tostring(tip))
    end
end)

group("X outside the window, or no window", function()
    local row, tip = readers("MAIZE", 1)
    T.ok("X maize at stage 1 is not flagged on the HUD", row ~= nil and row.inStressWindow == false)
    T.ok("X maize at stage 1 gets no window tip", not windowTip(tip), tostring(tip))
    row, tip = readers("GRAPE", 4)
    T.ok("X a crop with no window is not flagged on the HUD", row ~= nil and row.inStressWindow == false)
    T.ok("X a crop with no window gets no window tip", not windowTip(tip), tostring(tip))
end)

-- A Soil-merged block: lead field 7 grows wheat outside its window, member field 8 grows
-- the named crop. The block row takes the "!" from any member in its window.
group("G merged block", function()
    -- The merge runs on owned fields only (CropStressManager isFarmlandOwnedByFarm reads
    -- farmlandMapping); the local farm is the engine's answer, a player of farm 1.
    g_farmlandManager.farmlandMapping = { [7] = 1, [8] = 1 }
    mission.getFarmId = function() return 1 end
    mission.soilFertilityManager = {}
    local reads = 0
    mission.RfPdaSoilMerge = { readGroups = function(_ids)
        reads = reads + 1
        return { { fieldId = 7, memberIds = { 7, 8 } } }
    end }
    local function block(memberCrop, memberStage)
        FRUIT.name, FIELD.fieldState.growthState = "WHEAT", 1
        FRUIT8.name, FIELD8.fieldState.growthState = memberCrop, memberStage
        quiet(function()
            mgr.soilSystem:setMoisture(7, 0.35)
            mgr.soilSystem:setMoisture(8, 0.35)
            mgr.hudOverlay:rebuildDisplayRows()
        end)
        return row7()
    end
    local r = block("MAIZE", 4)
    local own8 = false
    for _, x in ipairs(mgr.hudOverlay.displayRows or {}) do if x.fieldId == 8 then own8 = true end end
    T.ok("G [reached] the HUD read the merge and folded field 8 into field 7's block row",
        reads > 0 and r ~= nil and not own8, "reads " .. reads .. " row7 " .. tostring(r) .. " row8 " .. tostring(own8))
    T.ok("G MAIZE NAMED: a member in its window flags the block", r ~= nil and r.inStressWindow == true)
    r = block("CORN", 4)
    T.ok("G CORN: an aliased member flags the block", r ~= nil and r.inStressWindow == true)
    r = block("MAIZE", 1)
    T.ok("G a member outside its window does not flag the block", r ~= nil and r.inStressWindow == false)
    mission.soilFertilityManager, mission.RfPdaSoilMerge = nil, nil
    g_farmlandManager.farmlandMapping = nil
    mission.getFarmId = nil
    FRUIT8.name, FIELD8.fieldState.growthState = "WHEAT", 1
end)

-- First open with no rows yet: toggle() builds stub rows straight from fieldById.
group("S stub rows on first open", function()
    local hud = mgr.hudOverlay
    local function stub(crop, stage)
        FRUIT.name, FIELD.fieldState.growthState = crop, stage
        hud.isVisible = false
        hud.rebuildDisplayRows = function(self) self.displayRows = {} end
        quiet(function() hud:toggle() end)
        hud.rebuildDisplayRows = nil
        return row7()
    end
    local r = stub("MAIZE", 4)
    T.ok("S [reached] toggle built a stub row for field 7", r ~= nil and r.moisture == nil)
    T.ok("S MAIZE NAMED: the stub row flags the stress window", r ~= nil and r.inStressWindow == true)
    r = stub("SOYBEANS", 4)
    T.ok("S SOYBEANS: an aliased stub row flags the stress window", r ~= nil and r.inStressWindow == true)
    r = stub("MAIZE", 1)
    T.ok("S a stub row outside the window is not flagged", r ~= nil and r.inStressWindow == false)
    hud.isVisible = false
end)

g_server, g_client, g_fruitTypeManager = nil, nil, nil
