--!load: src/WaterBalance.lua, src/WeatherIntegration.lua, src/SoilFineSnapshot.lua, src/CropStressModifier.lua, src/HUDOverlay.lua, src/CropConsultant.lua, src/NPCIntegration.lua, src/FinanceIntegration.lua, src/integrations/OptionScalingResolver.lua, src/ReleaseGate.lua, src/maps/CropStressValueMap.lua, src/SoilMoistureSystem.lua, src/SoilMoistureGround.lua, src/IrrigationManager.lua, src/RunoffSystem.lua, src/settings/CropStressSettings.lua, src/settings/CropStressSettingsPanel.lua, src/settings/SettingsHubBridge.lua, src/integrations/CropStressStateLedgerBridge.lua, src/integrations/CropStressNetworkSyncBridge.lua, src/integrations/CropStressMasterHUDBridge.lua, src/events/CropStressMoistureInitEvent.lua, src/events/CropStressHeatRequestEvent.lua, src/events/CropStressHeatResultEvent.lua, src/SaveLoadHandler.lua, src/gui/CsDialogLoader.lua, src/events/CropStressSettingsSyncEvent.lua, src/SoilFertilizerIntegration.lua, src/CropStressManager.lua, tools/test/lua/maint165_main_world.lua, main.lua
-- The Crop Moisture list cut crop names ("Fallo", "Parsn"),
-- and the footer hint drew on top of the last row.
--
-- Cut: drawFieldRow guessed a byte count from the text HEIGHT (0.53 * TEXT_SIZE per glyph)
-- against a gap in screen WIDTH units, and cut with string.sub: too short, no "...", and a
-- byte cut can split a UTF-8 character: the middle dot "·" of every label is 2 bytes. (The crop
-- name itself is the engine's fruit type name, ASCII only: FruitTypeDesc.lua and
-- ClassUtil.getIsValidIndexName allow [%w_.]; HUDOverlay:resolveCropName capitalises it.)
-- It now cuts the way the base game HUD does, Utils.limitTextToWidth (dataS utils/Utils.lua,
-- copied line for line in maint165_main_world.lua), to the real gap, keeping " !".
-- Footer: calcPanelHeight reserved no band, so the last row started at py + 2 * PADDING and
-- the hint, drawn at py + PADDING, reached into it. A constant footer band now sits under the
-- rows, in calcPanelHeight, so the draw and every hit test keep one height.
--
-- THE ENTRY-POINT BAR. main.lua runs (maint165_main_world.lua, the MAINT-247 bench): its
-- Mission00.load builds the manager, loadMission00Finished builds the real HUDOverlay, the
-- player's HUD key (onToggleHUD) shows it, and FSBaseMission.draw (main.lua's hook) draws it.
-- Set by hand: the HUD's rows (data the manager's rebuild would fill; set as SCS-234 sets
-- them), its scale, width and edit flag (the values the player's corner, edge and edit
-- actions write), and the render primitives, with renderText and renderOverlay recorded.
--
-- WIDTH MODEL (not the real font metric): getTextWidth(size, text) = characters * size * 0.30.
-- The engine measures the real font in screen-width units. 0.30 stands for an average glyph
-- of about 0.55 of the text height on a 16:9 screen (0.55 * 9 / 16); no source for 0.55, it
-- is a stated approximation. Every "fits" case below fits at the factory width with room to
-- spare (a 0.45 factor still fits), and every "cut" case is far over.
--
--   E  wiring: main.lua built the HUD, the HUD key shows it, the draw draws the rows
--   L  labels: whole when they fit; "..." and inside the column when not; the dot never split; " !"
--      kept; a wider pane shows more; scale keeps the result; a nil crop shows "?"
--   F  footer: the hint and the edit hint stay below the last row, for 1 to 4 rows, at
--      scale 1, 0.6 and 1.6, and inside the panel
--   C  one height: the drawn panel equals the hit rect and does not change with a selected
--      field, a click on the drawn last row
--      selects it, the empty state sits in its row slot, the scroll track stays in the panel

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

local mission = g_currentMission
g_fieldManager = { fields = {} }
g_farmlandManager = { farmlandMapping = {} }
mission.player = { farmId = 1 }

-- ── render primitives, recorded ────────────────────────────────────────────────
local TEXT, RECTS = {}, {}
local function chars(s)
    local out = {}
    for ch in tostring(s or ""):gmatch("[\1-\127\194-\244][\128-\191]*") do out[#out + 1] = ch end
    return out
end
function createImageOverlay() return 1 end
function setOverlayColor() end
function renderOverlay(_id, x, y, w, h) RECTS[#RECTS + 1] = { x = x, y = y, w = w, h = h } end
function setTextColor() end
function setTextBold() end
function setTextAlignment() end
function getTextWidth(size, text) return #chars(text) * size * 0.30 end
function renderText(x, y, size, text) TEXT[#TEXT + 1] = { x = x, y = y, size = size, text = tostring(text) } end
RenderText = RenderText or { ALIGN_LEFT = 0, ALIGN_CENTER = 1, ALIGN_RIGHT = 2 }
g_gui = g_gui or { getIsGuiVisible = function() return false end }
g_inputBinding = g_inputBinding or {}
g_inputBinding.setShowMouseCursor = g_inputBinding.setShowMouseCursor or function() end

-- A strict UTF-8 check: each lead byte is followed by exactly the continuation bytes it
-- announces (RFC 3629 lengths).
local function validUtf8(s)
    local i, n = 1, #s
    while i <= n do
        local b = s:byte(i)
        local len = (b < 0x80 and 1) or (b >= 0xC2 and b <= 0xDF and 2) or (b >= 0xE0 and b <= 0xEF and 3)
            or (b >= 0xF0 and b <= 0xF4 and 4) or nil
        if len == nil or i + len - 1 > n then return false end
        for k = i + 1, i + len - 1 do
            local c = s:byte(k)
            if c < 0x80 or c > 0xBF then return false end
        end
        i = i + len
    end
    return true
end

local hud
-- The bench g_i18n returns the key (prelude.lua), so the hint draws as its key.
local HINT_EN = "cs_hud_click_forecast"

local function draw(rows, opts)
    opts = opts or {}
    hud.displayRows = rows
    hud.totalValidFields = opts.total or #rows
    hud.scale = opts.scale or 1.0
    hud.widthMult = opts.widthMult or 1.0
    hud.editMode = opts.edit == true
    hud.selectedFieldId = opts.selected
    hud.forecastCache = nil
    TEXT, RECTS = {}, {}
    quiet(function() FSBaseMission.draw(mission) end)
end

local function rowText(fieldId)
    for _, t in ipairs(TEXT) do
        if t.text:match("^F" .. fieldId .. " ") then return t end
    end
    return nil
end
local function textMatching(pattern)
    for _, t in ipairs(TEXT) do
        if t.text:find(pattern, 1, true) then return t end
    end
    return nil
end
-- The row label's column: from its start to the bar (drawFieldRow's own layout).
local function labelGap()
    local s = hud.scale
    return hud:getPanelW() - HUDOverlay.PADDING * s * 2 - HUDOverlay.SELECTED_BORDER_W * s
        - HUDOverlay.SCROLL_GUTTER_W * s - HUDOverlay.PCT_W * s - HUDOverlay.BAR_W * s
end
local function row(fieldId, crop, extra)
    local r = { fieldId = fieldId, cropName = crop, moisture = 0.5, stress = 0 }
    for k, v in pairs(extra or {}) do r[k] = v end
    return r
end

group("E wiring", function()
    quiet(function() Mission00.load(mission) end)
    quiet(function() Mission00.loadMission00Finished(mission) end)
    local mgr = mission.cropStressManager
    hud = mgr and mgr.hudOverlay
    T.ok("E1 [reached] main.lua built the manager and the real HUDOverlay", hud ~= nil and getmetatable(hud) ~= nil)
    quiet(function() mgr:onToggleHUD() end)
    T.eq("E2 [reached] the player's HUD key shows the HUD", hud.isVisible, true)
    draw({ row(5, "Barley") })
    T.ok("E3 [reached] main.lua's draw drew the row", rowText(5) ~= nil)
end)

group("L labels", function()
    draw({ row(5, "Barley") })
    T.eq("L1 NAMED: a label that fits shows whole (\"F5 · Barley\", 11 characters; development cut it to 10 bytes)",
        rowText(5) and rowText(5).text, "F5 · Barley")

    local long = "Sunflower seed mixture for silage"
    draw({ row(12, long) })
    local t = rowText(12)
    local text = t and t.text or ""
    T.ok("L2 a label that does not fit ends in \"...\"", text:sub(-3) == "...")
    T.ok("L3 and is the start of the full label", ("F12 · " .. long):find(text:sub(1, -4), 1, true) == 1)
    T.ok("L4 and fits its column, up to the bar", getTextWidth(t.size, text) <= labelGap() + 1e-9)

    -- At the narrowest pane development's byte cap is 4: "F5 " plus the first byte of the dot.
    draw({ row(5, "Wheat") }, { widthMult = 0.75 })
    t = rowText(5)
    text = t and t.text or ""
    T.ok("L5 NAMED: at the narrowest pane the middle dot is never split (valid UTF-8)", validUtf8(text))
    T.ok("L6 and the label is cut with \"...\" to its column", text:sub(-3) == "..." and getTextWidth(t.size, text) <= labelGap() + 1e-9)

    draw({ row(12, long, { inStressWindow = true, stress = 0.5 }) })
    t = rowText(12)
    text = t and t.text or ""
    T.ok("L7 the stress mark \" !\" survives the cut", text:sub(-2) == " !")
    T.ok("L8 and the label with the mark fits the column", getTextWidth(t.size, text) <= labelGap() + 1e-9)
    draw({ row(12, long, { inStressWindow = true, stress = 0.1 }) })
    T.ok("L9 no mark at stress 0.1 (the threshold is unchanged)", (rowText(12) and rowText(12).text or ""):sub(-2) ~= " !")

    draw({ row(12, long) }, { widthMult = 1.0 })
    local n1 = #chars(rowText(12).text)
    draw({ row(12, long) }, { widthMult = 2.0 })
    local n2 = #chars(rowText(12).text)
    T.ok("L10 a pane widened with the edge drag shows more of the name", n2 > n1)
    draw({ row(12, "Sugar beet") }, { widthMult = 0.75 })
    t = rowText(12)
    T.ok("L11 at the narrowest pane the label still fits its column",
        t ~= nil and getTextWidth(t.size, t.text) <= labelGap() + 1e-9)

    draw({ row(5, "Barley") }, { scale = 1.6 })
    T.eq("L12 the same label at scale 1.6 is still whole", rowText(5) and rowText(5).text, "F5 · Barley")
    draw({ row(12, long) }, { scale = 0.6 })
    t = rowText(12)
    T.ok("L13 at scale 0.6 a long label is cut to its column",
        t ~= nil and t.text:sub(-3) == "..." and getTextWidth(t.size, t.text) <= labelGap() + 1e-9)

    draw({ row(12, long) }, { scale = 1.6 })
    t = rowText(12)
    T.ok("L16 at scale 1.6 a long label is cut to its column (measured at the drawn size)",
        t ~= nil and t.text:sub(-3) == "..." and getTextWidth(t.size, t.text) <= labelGap() + 1e-9)

    draw({ row(9, nil) })
    T.eq("L14 a row with no crop name shows \"?\"", rowText(9) and rowText(9).text, "F9 · ?")
    draw({ row(9, "Wheat", { growthStage = 3 }) })
    T.eq("L15 the growth stage stays in the label", rowText(9) and rowText(9).text, "F9 · Wheat S3")
end)

-- The footer's top edge against the bottom of the last drawn row (its label baseline less
-- one padding: drawFieldRow draws the label at rowY + PADDING).
local function footerClear(rows, opts, needle)
    draw(rows, opts)
    local s = hud.scale
    local last = rowText(rows[#rows].fieldId)
    local foot = textMatching(needle)
    if last == nil or foot == nil then return nil, "row or footer not drawn" end
    local rowBottom = last.y - HUDOverlay.PADDING * s
    return foot.y + foot.size <= rowBottom + 1e-9, string.format("footer top %.4f, row bottom %.4f", foot.y + foot.size, rowBottom), foot
end

group("F footer", function()
    local rows = { row(1, "Wheat"), row(2, "Barley"), row(3, "Oat"), row(4, "Canola") }
    for n = 1, 4 do
        local sub = {}
        for i = 1, n do sub[i] = rows[i] end
        local ok, msg = footerClear(sub, nil, HINT_EN)
        T.ok(string.format("F%d NAMED: with %d row%s the hint stays below the last row", n, n, n == 1 and "" or "s"), ok == true, msg)
    end
    local ok, msg = footerClear(rows, { scale = 1.6 }, HINT_EN)
    T.ok("F5 at scale 1.6 too", ok == true, msg)
    ok, msg = footerClear(rows, { scale = 0.6 }, HINT_EN)
    T.ok("F6 at scale 0.6 too", ok == true, msg)
    local foot
    ok, msg, foot = footerClear(rows, { edit = true }, "Corners scale")
    T.ok("F7 the edit hint (the larger footer text) stays below the last row", ok == true, msg)
    T.ok("F8 and inside the panel's bottom edge", foot ~= nil and foot.y >= hud.panelY - 1e-9)
    draw(rows, { selected = 2 })
    T.eq("F9 with a field selected no hint draws (unchanged)", textMatching(HINT_EN), nil)
    -- The HUD scales as one: the last row's height above the panel bottom grows with the scale.
    draw(rows, { scale = 1.0 })
    local base = rowText(4).y - hud.panelY
    draw(rows, { scale = 1.6 })
    local big = rowText(4).y - hud.panelY
    T.ok("F10 the footer band scales with the HUD (last row 1.6 times as high at scale 1.6)",
        math.abs(big - 1.6 * base) < 1e-9, string.format("%.5f vs %.5f", big, 1.6 * base))
end)

-- The panel background the fallback renderer draws: the rect at (panelX, panelY) of the panel's width.
local function drawnPanelH()
    local best
    for _, r in ipairs(RECTS) do
        if math.abs(r.x - hud.panelX) < 1e-9 and math.abs(r.y - hud.panelY) < 1e-9
            and math.abs(r.w - hud:getPanelW()) < 1e-9 then
            if best == nil or r.h > best then best = r.h end
        end
    end
    return best
end

group("C one height", function()
    local rows = { row(1, "Wheat"), row(2, "Barley"), row(3, "Oat") }
    draw(rows)
    local _, _, _, ph = hud:getHUDRect()
    local unselectedH = drawnPanelH()
    draw(rows, { selected = 2 })
    T.ok("C0 the panel is as tall with a field selected as without (the band is always there)",
        unselectedH ~= nil and drawnPanelH() ~= nil and math.abs(drawnPanelH() - unselectedH) < 1e-9
        and math.abs(select(4, hud:getHUDRect()) - ph) < 1e-9,
        tostring(drawnPanelH()) .. " vs " .. tostring(unselectedH))
    draw(rows)
    T.ok("C1 the drawn panel is as tall as the hit rect", drawnPanelH() ~= nil and math.abs(drawnPanelH() - ph) < 1e-9,
        tostring(drawnPanelH()) .. " vs " .. tostring(ph))
    local last = rowText(3)
    local s = hud.scale
    local midY = last.y - HUDOverlay.PADDING * s + HUDOverlay.ROW_H * s * 0.5
    hud.selectedFieldId = nil
    hud:selectRowAtPosition(hud.panelX + hud:getPanelW() / 3, midY)
    T.eq("C2 a click on the middle of the drawn last row selects that row", hud.selectedFieldId, 3)
    hud.selectedFieldId = nil
    hud:selectRowAtPosition(hud.panelX + hud:getPanelW() / 3, hud.panelY + HUDOverlay.PADDING * s * 1.5)
    T.eq("C3 a click on the footer selects no row", hud.selectedFieldId, nil)

    draw({})
    local empty = TEXT[#TEXT]
    local _, py, _, eph = hud:getHUDRect()
    local slotBottom = py + eph - HUDOverlay.HEADER_H * s - HUDOverlay.ROW_H * s
    local slotTop = slotBottom + HUDOverlay.ROW_H * s
    T.ok("C4 the empty state's text sits in its one row slot",
        empty ~= nil and empty.y >= slotBottom - 1e-9 and empty.y + empty.size <= slotTop + 1e-9,
        empty and string.format("text %.4f..%.4f, slot %.4f..%.4f", empty.y, empty.y + empty.size, slotBottom, slotTop))

    hud.maxVisibleFields = HUDOverlay.MAX_FIELDS
    hud.scrollOffset = 0
    local four = { row(1, "Wheat"), row(2, "Barley"), row(3, "Oat"), row(4, "Canola") }
    draw(four, { total = 9 })
    local _, ppy, _, pph = hud:getHUDRect()
    local inside = true
    for _, r in ipairs(RECTS) do
        if r.w <= 0.006 * hud.scale + 1e-9 and r.h > 0 and r.x > hud.panelX + hud:getPanelW() * 0.8 then
            if r.y < ppy - 1e-9 or r.y + r.h > ppy + pph + 1e-9 then inside = false end
        end
    end
    T.ok("C5 the scroll track and thumb stay inside the panel", inside)
end)
