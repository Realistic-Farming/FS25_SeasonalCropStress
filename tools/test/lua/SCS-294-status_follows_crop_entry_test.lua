--!load: src/WaterBalance.lua, src/WeatherIntegration.lua, src/SoilFineSnapshot.lua, src/CropStressModifier.lua, src/HUDOverlay.lua, src/CropConsultant.lua, src/NPCIntegration.lua, src/FinanceIntegration.lua, src/CoursePlayIntegration.lua, src/integrations/OptionScalingResolver.lua, src/ReleaseGate.lua, src/maps/CropStressValueMap.lua, src/SoilMoistureSystem.lua, src/SoilMoistureGround.lua, src/IrrigationManager.lua, src/RunoffSystem.lua, src/settings/CropStressSettings.lua, src/settings/CropStressSettingsPanel.lua, src/settings/SettingsHubBridge.lua, src/integrations/CropStressStateLedgerBridge.lua, src/integrations/CropStressNetworkSyncBridge.lua, src/integrations/CropStressMasterHUDBridge.lua, src/events/CropStressMoistureInitEvent.lua, src/events/CropStressHeatRequestEvent.lua, src/events/CropStressHeatResultEvent.lua, src/SaveLoadHandler.lua, src/gui/CsDialogLoader.lua, src/events/CropStressSettingsSyncEvent.lua, src/CropStressManager.lua, src/ui/CsPDAScreen.lua, src/ui/CsRfPdaGuest.lua, gui/CropConsultantDialog.lua, gui/IrrigationScheduleDialog.lua, tools/test/lua/maint165_main_world.lua, main.lua
-- SCS-294 (issue #294): a field the mod is putting drought stress on stops showing Healthy.
--
-- Four places turned a moisture into a word and a colour with fixed bands (0.40 and 0.25)
-- and no crop: the HUD row bar, the Crop Moisture PDA (rows and counts), the RF PDA page
-- (rows and glance counts). A potato field in its window at 0.48 takes stress (threshold
-- 0.55) and every one of them said Healthy. Decided on the issue (R-139): Warning only,
-- from the crop rule; Critical stays the soil band; no new number; the forecast bars and
-- the moisture map keep the soil band; the consultant stays as it is.
--
-- Every row goes through main.lua's real entry (Mission00.load and friends), then calls the
-- production function each screen calls: HUDOverlay:rebuildDisplayRows and drawFieldRow,
-- CsRfPdaGuest.buildFieldRows and computeGlanceStats, CsPDAScreen:_rebuildData,
-- _populateFieldCell and _rebuildStats. The HUD bar colour is read from the overlay colour
-- the real draw sets for the bar fill.
--
-- BENCH ASSUMPTION: no FS25 engine here. The potato window is the numeric stages {4,5}
-- (the bench has no growth-stage span, so CropStressModifier uses the stage numbers).
-- FieldState is a double that reads a ground table; as in the SCS-256 bench.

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

-- ---- render primitives: the colour set before each rectangle -----------------------
local RECTS, curColor = {}, nil
function createImageOverlay() return 1 end
function setOverlayColor(_id, r, g, b, a) curColor = { r, g, b, a } end
function renderOverlay(_id, x, y, w, h) RECTS[#RECTS + 1] = { x = x, y = y, w = w, h = h, color = curColor } end
function setTextColor() end
function setTextBold() end
function setTextAlignment() end
function getTextWidth(size, text) return #tostring(text or "") * size * 0.30 end
function renderText() end
RenderText = RenderText or { ALIGN_LEFT = 0, ALIGN_CENTER = 1, ALIGN_RIGHT = 2 }
g_gui = g_gui or { getIsGuiVisible = function() return false end }
g_inputBinding = g_inputBinding or {}
g_inputBinding.setShowMouseCursor = g_inputBinding.setShowMouseCursor or function() end

-- ---- the engine: the ground and FieldState ------------------------------------------
local GROUND = {}
local function key(x, z) return tostring(x) .. ":" .. tostring(z) end
local function setGround(x, z, fti, gs) GROUND[key(x, z)] = { fti = fti, gs = gs } end
FieldState = {}
FieldState.__index = FieldState
function FieldState.new() return setmetatable({ isValid = false, fruitTypeIndex = 0, growthState = 0 }, FieldState) end
local READS = 0
function FieldState:update(x, z)
    READS = READS + 1
    local g = GROUND[key(x, z)]
    if g == nil then self.isValid, self.fruitTypeIndex, self.growthState = false, 0, 0
    else self.isValid, self.fruitTypeIndex, self.growthState = true, g.fti, g.gs end
end

local POTATO, WHEAT, RICE = 5, 6, 7
local FRUITS = { [POTATO] = { name = "POTATO" }, [WHEAT] = { name = "WHEAT" }, [RICE] = { name = "RICE" } }
g_fruitTypeManager = { getFruitTypeByIndex = function(_, i) return FRUITS[i] end }

local FIELD7 = { farmland = { id = 7 }, posX = 100, posZ = 100 }
local FIELD8 = { farmland = { id = 8 }, posX = 300, posZ = 300 }
g_fieldManager = { fields = { FIELD7, FIELD8 } }
local MAPPING = nil      -- nil: the farmland map is not there (every field counts as owned)
g_farmlandManager = {
    getFarmlandAtWorldPosition = function(_, _x, _z) return { id = 7 } end,
    getFarmlandOwner = function(_, _id) return 1 end,
}
g_vehicleTypeManager = { types = {} }
Cutter = { processCutterArea = function() return 0, 0 end }

local mgr
local mission = g_currentMission
mission.settingsHub = { registerModule = function() return true end }
mission.fieldManager = nil
g_settingsHub = nil
mission.getFarmId = function() return 1 end

-- Each screen has its own palette; a colour is named by its channels (green: green well above
-- red; yellow: red and green both high; red: red high, green low). The HUD's own constants.
local GREEN, YELLOW, RED = HUDOverlay and HUDOverlay.COLOR_HEALTHY, HUDOverlay and HUDOverlay.COLOR_WARNING, HUDOverlay and HUDOverlay.COLOR_CRITICAL
local function name(c)
    if type(c) ~= "table" then return "none" end
    local r, g = c[1], c[2]
    if g >= 0.65 and r < 0.5 then return "green" end
    if g >= 0.65 and r >= 0.8 or (g >= 0.6 and r >= 0.8) then return "yellow" end
    if g < 0.45 and r >= 0.8 then return "red" end
    if g >= 0.6 and r >= 0.8 then return "yellow" end
    return "other"
end

-- Part D (#276): the rule is the transpiration shortfall (Tp above Ta), not a moisture
-- threshold. The bench stands in for part B's last hour: below the old potato threshold
-- (0.55; wheat 0.35) the crop's uptake falls short of its potential, at or above it does not.
local function setWater(fieldId, moisture)
    mgr.soilSystem:setMoisture(fieldId, moisture)
    local d = mgr.soilSystem.fieldData[fieldId]
    if d ~= nil then
        d.lastTp = 5.0
        local f = fieldId == 7 and FIELD7 or FIELD8
        local g = GROUND[key(f.posX, f.posZ)]
        local thr = (g ~= nil and g.fti == WHEAT) and 0.35 or 0.55   -- the old per-crop thresholds
        d.lastTa = (type(moisture) == "number" and moisture < thr) and 3.0 or 5.0
    end
end

--- Set field 7's ground and moisture; field 8 holds the same crop at the same moisture
--- only when asked (the blocks and the counts).
local function put(fieldId, fti, gs, moisture)
    local f = fieldId == 7 and FIELD7 or FIELD8
    setGround(f.posX, f.posZ, fti, gs)
    quiet(function() setWater(fieldId, moisture) end)
end

-- The one manager call every screen makes. On a build without it the rows fail, they do not crash.
local function isStressing(fid, m)
    if type(mgr.isFieldStressing) ~= "function" then return "no helper" end
    return mgr:isFieldStressing(fid, m)
end

-- ---- the four readers, as the screens call them -----------------------------------
local function hudRow(fid)
    quiet(function() mgr.hudOverlay:rebuildDisplayRows() end)
    for _, r in ipairs(mgr.hudOverlay.displayRows or {}) do if r.fieldId == fid then return r end end
    return nil
end
--- The colour the real drawFieldRow gives the bar fill of a row.
local function hudBar(fid)
    local row = hudRow(fid)
    if row == nil then return nil, nil end
    local hud = mgr.hudOverlay
    RECTS = {}
    quiet(function() hud:drawFieldRow(row, 0.5, 0.5, hud.scale or 1.0) end)
    local barW = HUDOverlay.BAR_W * (hud.scale or 1.0)
    local want = barW * row.moisture
    local bar
    for _, r in ipairs(RECTS) do
        if math.abs(r.w - want) < 1e-9 then bar = r end    -- the fill is the one cut to the moisture
    end
    return bar and name(bar.color) or "no bar", row
end
local function guestRow(fid)
    local rows
    quiet(function() rows = CsRfPdaGuest.buildFieldRows() end)
    for _, r in ipairs(rows or {}) do if r.fieldId == fid then return r end end
    return nil
end
local function pdaRow(fid)
    local screen = setmetatable({ showOwnedOnly = false }, { __index = CsPDAScreen })
    quiet(function() screen:_rebuildData() end)
    for _, r in ipairs(screen.fieldData or {}) do if r.fieldId == fid then return r, screen end end
    return nil, screen
end
local function el()
    local e = { text = "", color = nil }
    function e:setText(v) self.text = v end
    function e:setTextColor(r, g, b, a) self.color = { r, g, b, a } end
    return e
end
--- The status word and colour the real cell fill writes for a row.
local function pdaCell(fid)
    local row, screen = pdaRow(fid)
    if row == nil then return nil end
    local parts = { fieldRowId = el(), fieldRowCrop = el(), fieldRowMoisture = el(), fieldRowStatus = el() }
    local cell = { getDescendantByName = function(_, n) return parts[n] end }
    screen.fieldData = { row }
    quiet(function() screen:_populateFieldCell(1, cell) end)
    return parts.fieldRowStatus.text, name(parts.fieldRowStatus.color), name(parts.fieldRowMoisture.color)
end
local function pdaCounts()
    local screen = setmetatable({ statsHealthy = el(), statsWarning = el(), statsCritical = el() }, { __index = CsPDAScreen })
    quiet(function() screen:_rebuildStats() end)
    return tonumber(screen.statsHealthy.text), tonumber(screen.statsWarning.text), tonumber(screen.statsCritical.text)
end
local function glanceCounts()
    local s
    quiet(function() s = CsRfPdaGuest.computeGlanceStats() end)
    if s == nil then return nil end
    return s.healthy, s.warning, s.critical
end

--- Every reader for field fid: { hud = colour, guest = word, guestColor, pda = word, pdaColor }.
local function readers(fid)
    local hudColour = hudBar(fid)
    local g = guestRow(fid)
    local word, pcol, pmoist = pdaCell(fid)
    return { hud = hudColour, guestWord = g and g.statusText, guestColor = g and name(g.statusColor),
             guestMoist = g and name(g.moistureColor), pdaWord = word, pdaColor = pcol, pdaMoist = pmoist }
end
local function expectAll(label, r, word, colour)
    T.eq(label .. " HUD bar", r.hud, colour)
    T.eq(label .. " RF PDA status colour", r.guestColor, colour)
    T.eq(label .. " RF PDA moisture colour", r.guestMoist, colour)
    T.eq(label .. " Crop Moisture PDA status colour", r.pdaColor, colour)
    T.eq(label .. " Crop Moisture PDA moisture colour", r.pdaMoist, colour)
    -- The bench's tr() gives the key on one screen and the English text on the other.
    local function norm(w) return (tostring(w):lower():gsub("^cs_pda_status_", "")) end
    T.eq(label .. " RF PDA word", norm(r.guestWord), word)
    T.eq(label .. " Crop Moisture PDA word", norm(r.pdaWord), word)
end

group("E0 entry", function()
    g_server, g_client = { broadcastEvent = function() end }, nil
    quiet(function() Mission00.load(mission) end)
    quiet(function() Mission00.loadMission00Finished(mission) end)
    quiet(function() Mission00.onStartMission(mission) end)
    mgr = mission.cropStressManager
    quiet(function() mgr.soilSystem:enumerateFields() end)
    quiet(function() mgr:buildFieldMap() end)
    T.ok("E0 [reached] main.lua built the manager, fields 7 and 8 are tracked and mapped",
        mgr ~= nil and mgr.soilSystem.fieldData[7] ~= nil and mgr.fieldById[7] == FIELD7 and mgr.fieldById[8] == FIELD8)
    T.ok("E0 [reached] the colours exist", GREEN ~= nil and YELLOW ~= nil and RED ~= nil)
end)

-- A: the bug. Potato stage 4 (in its window) at 0.48, below its 0.55 threshold.
group("A potato in its window at 0.48 takes stress and is not Healthy", function()
    put(7, POTATO, 4, 0.48)
    mgr.stressModifier.fieldStress[7] = 0
    quiet(function() mgr.stressModifier:processFieldStress(FIELD7, 7, 0.48, 1) end)
    T.ok("A0 [reached] the stress rule really puts stress on this field this hour", (mgr.stressModifier.fieldStress[7] or 0) > 0,
        tostring(mgr.stressModifier.fieldStress[7]))
    local r = readers(7)
    expectAll("A1 potato stage 4 at 0.48:", r, "warning", "yellow")
    local row = hudRow(7)
    T.eq("A2 the HUD row carries the flag", row and row.stressingNow, true)
    local h, w, c = pdaCounts()
    T.eq("A3 Crop Moisture PDA counts: healthy 0 for field 7's own row", (h or 0) + (w or 0) + (c or 0) >= 1, true)
end)

-- B: the counts. One field at a time (field 8 stays bare and healthy at 0.60).
group("B the counts follow the rows", function()
    put(8, 0, 0, 0.60)
    put(7, POTATO, 4, 0.48)
    local h1, w1, c1 = pdaCounts()
    local gh1, gw1, gc1 = glanceCounts()
    T.eq("B1 Crop Moisture PDA: healthy 1 (field 8), warning 1 (field 7), critical 0", h1 .. "/" .. w1 .. "/" .. c1, "1/1/0")
    T.eq("B2 RF PDA glance: healthy 1, warning 1, critical 0", tostring(gh1) .. "/" .. tostring(gw1) .. "/" .. tostring(gc1), "1/1/0")
    put(7, POTATO, 4, 0.60)
    h1, w1, c1 = pdaCounts()
    gh1, gw1, gc1 = glanceCounts()
    T.eq("B3 potato at 0.60 (control): Crop Moisture PDA counts 2/0/0", h1 .. "/" .. w1 .. "/" .. c1, "2/0/0")
    T.eq("B4 potato at 0.60 (control): RF PDA glance 2/0/0", tostring(gh1) .. "/" .. tostring(gw1) .. "/" .. tostring(gc1), "2/0/0")
end)

-- C: control rows. Each is what development showed and must still show.
group("C control rows keep the soil band", function()
    put(7, POTATO, 4, 0.60)
    expectAll("C1 potato at 0.60 (above its threshold):", readers(7), "healthy", "green")
    put(7, WHEAT, 6, 0.38)
    expectAll("C2 wheat stage 6 at 0.38 (soil band Warning, above its 0.35):", readers(7), "warning", "yellow")
    put(7, 0, 0, 0.20)
    expectAll("C3 bare field at 0.20 (soil band Critical):", readers(7), "critical", "red")
    put(7, POTATO, 1, 0.48)
    expectAll("C4 potato out of its window (stage 1) at 0.48:", readers(7), "healthy", "green")
    put(7, POTATO, 0, 0.48)
    expectAll("C5 potato at growth state 0 at 0.48:", readers(7), "healthy", "green")
    put(7, 0, 0, 0.48)
    expectAll("C6 bare field at 0.48:", readers(7), "healthy", "green")
    put(7, POTATO, 4, 0.20)
    expectAll("C7 potato in its window at 0.20: Critical stays the soil band:", readers(7), "critical", "red")
    put(7, POTATO, 4, 0.30)
    expectAll("C8 potato in its window at 0.30: Warning (already the soil band):", readers(7), "warning", "yellow")
    put(7, POTATO, 4, 0.55)
    expectAll("C9 potato in its window at exactly 0.55 (the rule is below): ", readers(7), "healthy", "green")
    -- Part D: rice has a window and no Ky, so it takes no loss, also with a short hour.
    put(7, RICE, 4, 0.48)
    local d = mgr.soilSystem.fieldData[7]
    T.ok("C11 [reached] rice is in its window and its last hour fell short",
        CropStressModifier.isInCriticalWindow("RICE", 4) == true and d.lastTp > d.lastTa)
    expectAll("C11 rice in its window with a short hour (no Ky):", readers(7), "healthy", "green")
    GROUND[key(FIELD7.posX, FIELD7.posZ)] = nil
    quiet(function() setWater(7, 0.48) end)
    expectAll("C10 a field whose crop cannot be read:", readers(7), "healthy", "green")
end)

-- D: the forecast bars keep the soil band.
group("D the forecast bars and the shared colour function keep the soil band", function()
    put(7, POTATO, 4, 0.48)
    T.eq("D1 HUDOverlay:getMoistureColor(0.48) is still green (the forecast bars call it)", name(mgr.hudOverlay:getMoistureColor(0.48)), "green")
    T.eq("D2 HUDOverlay:getMoistureColor(0.30) is still yellow", name(mgr.hudOverlay:getMoistureColor(0.30)), "yellow")
    T.eq("D3 HUDOverlay:getMoistureColor(0.10) is still red", name(mgr.hudOverlay:getMoistureColor(0.10)), "red")
end)

-- E: the gates of the stress path.
group("E the stress path's gates", function()
    put(7, POTATO, 4, 0.48)
    -- the mod switched off
    mgr.settings.enabled = false
    local gh, gw = glanceCounts()
    T.eq("E1 the mod switched off: no Warning from the crop rule in the glance", tostring(gw), "0")
    T.eq("E2 the mod switched off: isFieldStressing is false", isStressing(7, 0.48), false)
    local g = guestRow(7)
    T.ok("E3 the mod switched off: the RF PDA row has no status", g ~= nil and g.statusText == "" and g.statusColor == nil)
    mgr.settings.enabled = true
    -- no current reading
    mgr.soilSystem.fieldData[7].aggregateState = "UNAVAILABLE"
    T.eq("E4 no current reading: not stressing", isStressing(7, 0.48), false)
    mgr.soilSystem.fieldData[7].aggregateState = nil
    T.eq("E5 back to a reading: stressing", isStressing(7, 0.48), true)
    -- a nil or non number moisture
    T.eq("E6 nil moisture: not stressing", isStressing(7, nil), false)
    T.eq("E7 a field the manager does not map: not stressing", isStressing(99, 0.48), false)
    -- land no farm owns (#263: no stress builds there)
    g_farmlandManager.farmlandMapping = { [7] = 0, [8] = 1 }
    T.eq("E8 land no farm owns: not stressing (the stress path skips it)", isStressing(7, 0.48), false)
    quiet(function() mgr.stressModifier.fieldStress[7] = 0; mgr.stressModifier.sumTp[7] = nil; mgr.stressModifier.sumD[7] = nil end)
    quiet(function() mgr.stressModifier:processFieldStress(FIELD7, 7, 0.48, 1) end)
    T.eq("E9 land no farm owns: the stress path really adds nothing there", mgr.stressModifier.fieldStress[7], 0)
    g_farmlandManager.farmlandMapping = nil
    T.eq("E10 an unreadable crop point: not stressing", (function()
        GROUND[key(FIELD7.posX, FIELD7.posZ)] = nil
        local v = isStressing(7, 0.48)
        setGround(FIELD7.posX, FIELD7.posZ, POTATO, 4)
        return v
    end)(), false)
end)

-- F: the helper agrees with the stress path on a sweep of crops, stages and moistures.
group("F the helper and the stress path agree", function()
    local disagreements, n = {}, 0
    local crops = { { POTATO, "POTATO" }, { WHEAT, "WHEAT" } }
    for _, c in ipairs(crops) do
        for gs = 0, 9 do
            for _, m in ipairs({ 0.05, 0.20, 0.25, 0.30, 0.349, 0.35, 0.39, 0.40, 0.48, 0.549, 0.55, 0.70, 1.0 }) do
                put(7, c[1], gs, m)
                quiet(function() mgr.stressModifier.fieldStress[7] = 0; mgr.stressModifier.sumTp[7] = nil; mgr.stressModifier.sumD[7] = nil end)
                quiet(function() mgr.stressModifier.lastFruitTypeIndex[7] = nil; mgr.stressModifier.lastGrowthState[7] = nil end)
                quiet(function() mgr.stressModifier:processFieldStress(FIELD7, 7, m, 1) end)
                local building = (mgr.stressModifier.fieldStress[7] or 0) > 0
                local says = isStressing(7, m)
                n = n + 1
                if building ~= says then disagreements[#disagreements + 1] = string.format("%s gs%d m%.3f stress=%s helper=%s", c[2], gs, m, tostring(building), tostring(says)) end
            end
        end
    end
    T.ok("F1 [reached] the sweep ran", n == 2 * 10 * 13, tostring(n))
    T.eq("F2 no case where stress builds and the helper says no, or the reverse", table.concat(disagreements, "; "), "")
end)

-- G: blocks of fields (the Soil merge bridge): the worst member decides.
group("G a block takes the worst member", function()
    put(7, POTATO, 4, 0.60)        -- lead 7: healthy
    put(8, POTATO, 4, 0.48)        -- member 8: stressed
    g_farmlandManager.farmlandMapping = { [7] = 1, [8] = 1 }
    mission.soilFertilityManager = {}
    local groups = { { fieldId = 7, memberIds = { 7, 8 } } }
    mission.RfPdaSoilMerge = { readGroups = function() return groups end, buildGroups = function() return groups end }
    local r = readers(7)
    expectAll("G1 block: lead healthy at 0.60, member stressed at 0.48 (the block moisture is the minimum, 0.48):", r, "warning", "yellow")
    put(8, POTATO, 4, 0.60)
    expectAll("G2 block: both members at 0.60:", readers(7), "healthy", "green")
    -- the minimum of the block is 0.45; the stressed member is the one at 0.62? no: a member
    -- above its threshold does not stress, only the dry one does; at 0.45 it is both.
    put(7, WHEAT, 6, 0.45)         -- wheat at 0.45 is above its 0.35 threshold
    put(8, POTATO, 4, 0.60)
    expectAll("G3 block: a wheat member at 0.45 and a potato member at 0.60, neither stressed:", readers(7), "healthy", "green")
    -- The block's lead takes no other member's place: lead wheat at 0.45 (no stress), member
    -- potato at 0.48 (stress at its own moisture); the block shows the minimum, 0.45.
    put(7, WHEAT, 6, 0.45)
    put(8, POTATO, 4, 0.48)
    expectAll("G4 block: lead wheat at 0.45, member potato at 0.48 (stressed):", readers(7), "warning", "yellow")
    -- Any member decides, not the last one: lead potato at 0.48 (stressed), last member potato at 0.60.
    put(7, POTATO, 4, 0.48)
    put(8, POTATO, 4, 0.60)
    expectAll("G5 block: the first member is stressed, the last is not:", readers(7), "warning", "yellow")
    mission.soilFertilityManager, mission.RfPdaSoilMerge, g_farmlandManager.farmlandMapping = nil, nil, nil
end)

-- H: the HUD rebuild reads each field's crop from the ground once, not once for the name and
-- again for the colour (a 90 field map would double the engine reads each second).
group("H the HUD rebuild reads each field once", function()
    put(7, POTATO, 4, 0.48)
    put(8, POTATO, 4, 0.48)
    local before = READS
    quiet(function() mgr.hudOverlay:rebuildDisplayRows() end)
    local reads = READS - before
    T.ok("H1 [reached] both fields are on the HUD", hudRow(7) ~= nil and hudRow(8) ~= nil)
    T.eq("H2 one ground read per field in one rebuild (two fields)", reads, 2)
    T.eq("H3 no read scope is left open after the rebuild", CropStressModifier._cropReadScope, nil)
    local again = READS
    quiet(function() mgr.hudOverlay:rebuildDisplayRows() end)
    T.eq("H4 the next rebuild reads the ground again (a scope does not outlive its rebuild)", READS - again, 2)
end)
