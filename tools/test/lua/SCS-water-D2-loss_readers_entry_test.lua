--!load: src/WaterBalance.lua, src/CropCoefficient.lua, src/WeatherIntegration.lua, src/SoilFineSnapshot.lua, src/CropStressModifier.lua, src/HUDOverlay.lua, src/CropConsultant.lua, src/NPCIntegration.lua, src/FinanceIntegration.lua, src/CoursePlayIntegration.lua, src/integrations/OptionScalingResolver.lua, src/ReleaseGate.lua, src/maps/CropStressValueMap.lua, src/SoilMoistureSystem.lua, src/SoilMoistureGround.lua, src/IrrigationManager.lua, src/RunoffSystem.lua, src/settings/CropStressSettings.lua, src/settings/CropStressSettingsPanel.lua, src/settings/SettingsHubBridge.lua, src/integrations/CropStressStateLedgerBridge.lua, src/integrations/CropStressNetworkSyncBridge.lua, src/integrations/CropStressMasterHUDBridge.lua, src/events/CropStressMoistureInitEvent.lua, src/events/CropStressHeatRequestEvent.lua, src/events/CropStressHeatResultEvent.lua, src/SaveLoadHandler.lua, src/gui/CsDialogLoader.lua, src/events/CropStressSettingsSyncEvent.lua, src/CropStressManager.lua, src/ui/CsPDAScreen.lua, src/ui/CsRfPdaGuest.lua, gui/CropConsultantDialog.lua, gui/IrrigationScheduleDialog.lua, tools/test/lua/maint165_main_world.lua, tools/test/lua/SCS-273-world.lua, tools/test/lua/SCS-274-trace_fixture.lua, main.lua
-- SCS water part D, decision 2 (user 2026-12-07): every warning and cut-off reads the
-- actual loss (a share of the yield), not fieldStress (the loss as a share of the Max
-- Yield Loss setting), so the setting does not move them. Each threshold keeps its value
-- at the default cap 0.30. For each reader, the same loss just under and just over its
-- threshold gives the same answer at cap 0.30 and at cap 0.75:
--   HUD "!" 4.5 %, irrigation schedule dialog "!" 6 %, PDA mean colour 6 / 15 %, PDA row
--   colour 6.3 / 15.3 %, PDA "Stress is high" tip 1.5 %, consultant INFO 0.3 %, harvest
--   hook 0.3 %, consultant risk score (dialog and PDA) loss / 0.30 in place of stress.
--
-- Entered as the game enters each one: main.lua's FSBaseMission.update and draw (HUD),
-- the dialog's populateDisplay step (updateCoveredFields), the PDA screen's rebuild and
-- the SmoothList cell callback, the RF PDA host's next-step and consultant paint calls,
-- the consultant dialog's field list, the manager's hourly tick (consultant INFO) and the
-- Cutter.processCutterArea wrapper. The loss is set through the restore barrier's sums
-- and the cap through the settings owner (applyAuthoritativeSettingChange).

local W = WaterBalance
local LOAM = W.SOILS.loamy
local q = S273.quiet
local function group(name, fn)
    local ok, err = pcall(fn)
    if not ok then T.ok(name .. " [group crashed]", false, tostring(err)) end
end

-- Render primitives, with renderText recorded (the HUD draws through them).
local TEXT = {}
function createImageOverlay() return 1 end
function setOverlayColor() end
function renderOverlay() end
function setTextColor() end
function setTextBold() end
function setTextAlignment() end
function getTextWidth(_size, text) return #tostring(text or "") * 0.005 end
function renderText(_x, _y, _size, text) TEXT[#TEXT + 1] = tostring(text) end
RenderText = RenderText or { ALIGN_LEFT = 0, ALIGN_CENTER = 1, ALIGN_RIGHT = 2 }
g_gui = g_gui or { getIsGuiVisible = function() return false end }
g_gui.getProfile = g_gui.getProfile or function() return nil end

-- GUI text elements (dialog rows) and containers, recording their text.
TextElement = { new = function()
    local e = { text = nil }
    function e:loadProfile() end
    function e:setPosition() end
    function e:setText(v) self.text = v end
    function e:onGuiSetupFinished() end
    return e
end }
local function container()
    local c = { elements = {} }
    function c:addElement(e) self.elements[#self.elements + 1] = e end
    function c:removeElement(e)
        for i, x in ipairs(self.elements) do if x == e then table.remove(self.elements, i) return end end
    end
    return c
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

local MAIZE = 5
g_fruitTypeManager = { getFruitTypeByIndex = function(_, i)
    if i == MAIZE then return { name = "MAIZE", minHarvestingGrowthState = 7, maxHarvestingGrowthState = 7 } end
    return nil
end }
local function setCrop(fti, gs)
    S273.FIELD7.fieldState = { fruitTypeIndex = fti or 0, growthState = gs or 0, isValid = true }
end
S273.FIELD7.farmland.farmId = 1
GrowthMode = GrowthMode or { SEASONAL = 1, DAILY = 2, DISABLED = 3 }
g_currentMission.growthSystem = { getGrowthMode = function() return GrowthMode.SEASONAL end }
g_currentMission.showBlinkingWarning = function() end

local mgr, soil
local function sm() return mgr.stressModifier end
local function d7() return soil.fieldData[7] end
local function setMoisture(v)
    local d = d7()
    d.cells, d.cellSum, d.cellCount = {}, 0, 0
    soil:setMoisture(7, v)
    d.soilType = "loamy"
end

--- A fresh game whose field 7 carries `loss` (sums Tp 100 mm, D = loss x 100 mm through
--- the restore barrier) at the Max Yield Loss `cap` (through the settings owner).
local function game(loss, cap, cropState)
    g_server = { broadcastEvent = function() end }
    mgr = S273.start({ barrier = false })
    soil = mgr.soilSystem
    g_cropStressManager = mgr
    q(function() mgr.saveLoad:stageSnapshot({
        fields = { [7] = { moisture = 0.6, stress = 0, soilType = "loamy", tp = 100, d = loss * 100 } },
        irrigation = {}, source = "XML", fieldCount = 1, waterModel = "mm1" }, "XML") end)
    S273.openBarrier(mgr)
    q(function() mgr:applyAuthoritativeSettingChange("maxYieldLoss", cap, "test") end)
    setCrop(MAIZE, cropState or 6)
    setMoisture(0.6)
    return mgr
end

local CAPS = { 0.30, 0.75 }
--- For each cap and for the loss just under and just over `threshold`, run `probe`
--- (true = the warning shows) and check: under gives false, over gives true, at both caps.
local function bothCaps(tag, threshold, probe, opts)
    opts = opts or {}
    local delta = opts.delta or 0.001
    for _, cap in ipairs(CAPS) do
        for _, case in ipairs({ { threshold - delta, false, "under" }, { threshold + delta, true, "over" } }) do
            local loss, want, word = case[1], case[2], case[3]
            local ok, got = pcall(function()
                game(loss, cap, opts.cropState)
                T.near(string.format("%s [reached] loss %.4f at cap %.2f", tag, loss, cap), sm():getDroughtLoss(7), loss, 1e-12)
                return probe(loss, cap)
            end)
            if not ok then T.ok(string.format("%s cap %.2f %s [crashed]", tag, cap, word), false, tostring(got))
            else
                T.eq(string.format("%s cap %.2f, loss %.1f %% (%s %.1f %%)", tag, cap, loss * 100, word, threshold * 100),
                    got, want)
            end
        end
    end
end

-- ---- HUD "!": loss above 4.5 % -----------------------------------------------------------
group("H HUD mark", function()
    bothCaps("H HUD '!'", 0.045, function()
        -- the player's HUD key, if the HUD is not shown yet
        if not mgr.hudOverlay.isVisible then q(function() mgr:onToggleHUD() end) end
        if not mgr.hudOverlay.isVisible then error("the HUD key did not show the HUD") end
        local mission = g_currentMission
        q(function() FSBaseMission.update(mission, 1000) end)
        q(function() FSBaseMission.update(mission, 1000) end)
        TEXT = {}
        q(function() FSBaseMission.draw(mission) end)
        local label
        for _, t in ipairs(TEXT) do if t:match("^F7 ") then label = t end end
        if label == nil then error("no row label for field 7 was drawn; drawn: " .. table.concat(TEXT, " | ")
            .. " visible=" .. tostring(mgr.hudOverlay.isVisible) .. " rows=" .. tostring(#(mgr.hudOverlay.displayRows or {}))) end
        return label:sub(-2) == " !"
    end, { cropState = 5 })    -- the "!" is only for a crop in its window
end)

-- ---- irrigation schedule dialog "!": loss above 6 % ------------------------------------------
group("I irrigation schedule dialog mark", function()
    bothCaps("I dialog '!'", 0.06, function()
        local dlg = setmetatable({ coveredFieldsContainer = container() }, { __index = IrrigationScheduleDialog })
        dlg:updateCoveredFields({ coveredFields = { 7 } })
        local row = dlg.coveredFieldsContainer.elements[1]
        if row == nil or type(row.text) ~= "string" then error("no covered-field row") end
        return row.text:sub(-2) == " !"
    end)
end)

-- ---- PDA screen: the mean colour (6 / 15 %) and the irrigation row colour (6.3 / 15.3 %) ----
local function colourOf(rgb)
    if rgb == nil then return "none" end
    if rgb[1] == 0.88 and rgb[2] == 0.25 then return "critical" end
    if rgb[1] == 0.90 and rgb[2] == 0.82 then return "warning" end
    return "other"
end
local function pdaScreen()
    local function el()
        local e = {}
        function e:setText(v) self.text = v end
        function e:setTextColor(r, g, b) self.rgb = { r, g, b } end
        function e:setVisible() end
        return e
    end
    local screen = setmetatable({ showOwnedOnly = false, fieldList = {}, irrigationList = {},
        statsAvgStress = el() }, { __index = CsPDAScreen })
    q(function() screen:_rebuildData() end)
    q(function() screen:_rebuildStats() end)
    local cells = {}
    local cell = { getDescendantByName = function(_, name)
        cells[name] = cells[name] or el()
        return cells[name]
    end }
    screen:populateCellForItemInSection(screen.irrigationList, 1, 1, cell)
    return colourOf(screen.statsAvgStress.rgb), colourOf(cells.irrRowStress and cells.irrRowStress.rgb)
end
group("P PDA colours", function()
    bothCaps("P mean colour yellow", 0.06, function() return pdaScreen() == "warning" end)
    bothCaps("P mean colour red", 0.15, function() return pdaScreen() == "critical" end)
    bothCaps("P row colour yellow", 0.063, function() local _, r = pdaScreen(); return r == "warning" end)
    bothCaps("P row colour red", 0.153, function() local _, r = pdaScreen(); return r == "critical" end)
end)

-- ---- RF PDA "Stress is high" tip: loss 1.5 % and up -----------------------------------------
group("T PDA tip", function()
    bothCaps("T 'Stress is high' tip", 0.015, function()
        local body = CsRfPdaGuest.buildNextStepLine(7)
        return type(body) == "string" and body:find("Stress is high", 1, true) ~= nil
    end)
end)

-- ---- consultant INFO: loss above 0.3 %, outside the window, moisture 0.40-0.50 ------------------
group("C consultant INFO", function()
    bothCaps("C consultant INFO", 0.003, function()
        local seen = {}
        local c = mgr.consultant
        c:setAlertsEnabled(true)
        c.alertCooldowns = {}
        local real = c.showAlert
        c.showAlert = function(self, fid, m, severity, crop)
            seen[#seen + 1] = severity
            return real(self, fid, m, severity, crop)
        end
        setMoisture(0.46)
        S273.tick(1)
        c.showAlert = real
        local m = d7().moisture
        if not (m >= 0.40 and m <= 0.50) then error(string.format("moisture %.3f left the INFO band", m)) end
        for _, s in ipairs(seen) do if s == "INFO" then return true end end
        return false
    end, { delta = 0.0005 })
end)

-- ---- harvest hook: no cut at or below 0.3 % --------------------------------------------------
group("K harvest hook", function()
    bothCaps("K the harvest takes a cut", 0.003, function(loss)
        local area = cut()
        if area < 10 and math.abs(area - 10 * (1 - loss)) > 1e-9 then
            error(string.format("cut area %.6f is not 10 x (1 - loss)", area))
        end
        return area < 10
    end, { delta = 0.0005 })
end)

-- ---- risk score: loss / 0.30 in place of stress -----------------------------------------------
group("R risk: RF PDA consultant tab, with its 0.20 floor", function()
    -- moisture 0.6: (1 - 0.6) x 0.4 = 0.16; a loss of 3 % adds 0.1 x 0.6 = 0.06, risk 0.22
    for _, cap in ipairs(CAPS) do
        game(0.03, cap)
        local els = {}
        local page = { getDescendantById = function(_, id)
            els[id] = els[id] or { setText = function(self, v) self.text = v end, setVisible = function(self, v) self.visible = v end }
            return els[id]
        end }
        q(function() CsRfPdaGuest.onPaintConsultant(page) end)
        local risk = els.csConsRow1Risk
        T.eq(string.format("R cap %.2f: field 7 is listed at risk 22 %% (over the 0.20 floor)", cap),
            risk and risk.visible ~= false and risk.text or nil, "22%")
    end
    -- a loss over 0.30 (cap 0.75) counts as a full stress term: 0.6 + 0.16 = 76 %
    game(0.45, 0.75)
    local els = {}
    local page = { getDescendantById = function(_, id)
        els[id] = els[id] or { setText = function(self, v) self.text = v end, setVisible = function(self, v) self.visible = v end }
        return els[id]
    end }
    q(function() CsRfPdaGuest.onPaintConsultant(page) end)
    T.eq("R a 45 % loss at cap 0.75: the stress term stops at 1 (risk 76 %)",
        els.csConsRow1Risk and els.csConsRow1Risk.text or nil, "76%")
end)

group("D risk: the consultant dialog's order", function()
    -- field 7: loss 6 %, moisture 0.6: 0.2 x 0.6 + 0.16 = 0.28. Field 8: no loss, moisture
    -- 0.45: 0.22. Field 7 heads the list at every cap.
    for _, cap in ipairs(CAPS) do
        game(0.06, cap)
        g_farmlandManager.farmlandMapping[8] = 1
        soil.fieldData[8] = { fieldId = 8, moisture = 0.45, soilType = "loamy" }
        local dlg = setmetatable({ fieldListContainer = container() }, { __index = CropConsultantDialog })
        q(function() dlg:buildFieldList() end)
        local first = dlg.fieldListContainer.elements[1]
        T.ok(string.format("D cap %.2f: field 7 heads the list", cap),
            first ~= nil and type(first.text) == "string" and first.text:find("Field 7", 1, true) == 1,
            first and tostring(first.text))
        soil.fieldData[8] = nil
        g_farmlandManager.farmlandMapping[8] = nil
    end
end)

group("D the consultant dialog while SCS is switched off, with Soil's block merge", function()
    -- getStress answers nil while switched off (row 269); the merge compares members' stress
    game(0.06, 0.30)
    g_farmlandManager.farmlandMapping[8] = 1
    soil.fieldData[8] = { fieldId = 8, moisture = 0.45, soilType = "loamy" }
    local mission = g_currentMission
    local sfmBefore, mergeBefore = mission.soilFertilityManager, mission.RfPdaSoilMerge
    mission.soilFertilityManager = mission.soilFertilityManager or {}
    mission.RfPdaSoilMerge = { buildGroups = function(ids) return { { fieldId = 7, memberIds = { 7, 8 } } } end }
    mgr.settings.enabled = false
    local dlg = setmetatable({ fieldListContainer = container() }, { __index = CropConsultantDialog })
    local ok, err = pcall(function() dlg:buildFieldList() end)
    mgr.settings.enabled = true
    mission.soilFertilityManager, mission.RfPdaSoilMerge = sfmBefore, mergeBefore
    soil.fieldData[8] = nil
    g_farmlandManager.farmlandMapping[8] = nil
    T.ok("D switched off: the field list builds (no compare on nil)", ok, tostring(err))
    T.ok("D switched off: [reached] one block row is listed", #dlg.fieldListContainer.elements == 1,
        tostring(#dlg.fieldListContainer.elements))
end)

T.summary()
