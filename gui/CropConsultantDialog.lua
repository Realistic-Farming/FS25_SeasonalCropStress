-- ============================================================
-- CropConsultantDialog.lua
-- Agronomist consultation panel.
--
-- Pattern: CsDialogLoader / NPCFavor 3-layer button pattern (FS25 v1.16)
--   • CsDialogLoader creates instance + calls g_gui:loadGui()
--   • onCreate() ONLY calls superClass().onCreate(self) in pcall
--     → FS25 auto-wires all id= elements into self.*
--   • onOpen() calls super then calls refreshContent() (reads live data)
--   • onClose() calls super for cleanup
--
-- Button pattern (3-layer, NPCFavor):
--   Bitmap bg + invisible Button hit (onFocus/onLeave) + Text label
--   applyHover() drives color changes on focus/leave events.
--
-- Auto-wired element names (must match id= in CropConsultantDialog.xml):
--   titleText, subtitleText, npcSection, npcRelLabel, npcRelValue,
--   fieldListContainer, recommendText,
--   btnOpenIrrBg, btnOpenIrr, btnOpenIrrText
--
-- Opened via CS_OPEN_CONSULTANT (Shift+C) or from Crop Consultant NPC
-- (FS25_NPCFavor integration). Reads live field/stress/moisture data on open.
-- ============================================================

CropConsultantDialog = CropConsultantDialog or {}
local CropConsultantDialog_mt = Class(CropConsultantDialog, MessageDialog)

-- Button color constants (NPCFavor pattern)
CropConsultantDialog.COLORS = {
    BTN_NORMAL = {0.15, 0.15, 0.18, 1},
    BTN_HOVER  = {0.22, 0.28, 0.38, 1},
    TXT_NORMAL = {1,    1,    1,    1},
    TXT_HOVER  = {0.7,  0.9,  1,    1},
}

-- ============================================================
-- CONSTRUCTOR
-- ============================================================

function CropConsultantDialog.new(target, customMt)
    local self = MessageDialog.new(target, customMt or CropConsultantDialog_mt)
    return self
end

-- ============================================================
-- LIFECYCLE
-- ============================================================

-- Called by FS25 GUI system after XML is parsed (via g_gui:loadGui).
-- ONLY calls superClass().onCreate(self) — triggers FS25 auto-wiring.
function CropConsultantDialog:onCreate()
    local ok, err = pcall(function()
        CropConsultantDialog:superClass().onCreate(self)
    end)
    if not ok then
        print("[CropStress] CropConsultantDialog:onCreate() superClass FAILED: " .. tostring(err))
    end
end

-- Called by FS25 GUI system each time the dialog becomes visible.
function CropConsultantDialog:onOpen()
    local ok, err = pcall(function()
        CropConsultantDialog:superClass().onOpen(self)
    end)
    if not ok then
        print("[CropStress] CropConsultantDialog:onOpen() superClass FAILED: " .. tostring(err))
        return
    end
    self:refreshContent()
end

-- Called by FS25 GUI system after the dialog has fully closed (cleanup only).
function CropConsultantDialog:onClose()
    CropConsultantDialog:superClass().onClose(self)
end

-- Initiated by close button.
function CropConsultantDialog:onCloseClicked()
    self:close()
end

-- ============================================================
-- HOVER EFFECTS (NPCFavor 3-layer pattern)
-- ============================================================

-- Apply hover highlight to an action button (suffix = "OpenIrr").
function CropConsultantDialog:applyHover(suffix, isHovered)
    local bgElem  = self["btn" .. suffix .. "Bg"]
    local txtElem = self["btn" .. suffix .. "Text"]
    if bgElem then
        local c = isHovered and self.COLORS.BTN_HOVER or self.COLORS.BTN_NORMAL
        bgElem:setImageColor(c[1], c[2], c[3], c[4])
    end
    if txtElem then
        local c = isHovered and self.COLORS.TXT_HOVER or self.COLORS.TXT_NORMAL
        txtElem:setTextColor(c[1], c[2], c[3], c[4])
    end
end

function CropConsultantDialog:onBtnOpenIrrFocus() self:applyHover("OpenIrr", true)  end
function CropConsultantDialog:onBtnOpenIrrLeave() self:applyHover("OpenIrr", false) end

-- ============================================================
-- REFRESH CONTENT
-- Rebuilds the field risk list, recommendations, and optional NPC panel.
-- ============================================================

function CropConsultantDialog:refreshContent()
    if g_cropStressManager == nil then return end

    if self.titleText ~= nil then
        local name = (g_i18n ~= nil and g_i18n:getText("cs_consultant_name")) or "Crop Consultant"
        self.titleText:setText(name)
    end

    -- NPC section (only when FS25_NPCFavor active and NPC registered)
    if self.npcSection ~= nil then
        local npcActive = g_cropStressManager.npcIntegration ~= nil
            and g_cropStressManager.npcIntegration.isRegistered
        self.npcSection:setVisible(npcActive)

        if npcActive and self.npcRelValue ~= nil then
            local rel = g_cropStressManager.npcIntegration:getRelationshipLevel()
            self.npcRelValue:setText(string.format("%d / 100", rel))
        end
    end

    self:buildFieldList()
    self:buildRecommendation()
end

-- ============================================================
-- BUILD FIELD LIST
-- Populates fieldListContainer with up to 5 fields sorted by risk.
-- ============================================================

--- BUILD 19:23 (George CLOSED DESIGN 19:12): the Soil list-row merge module on the mission bridge
--- (Soil attaches it next to soilFertilityManager; getfenv(0) does not cross mods). nil when Soil is
--- absent, and then every caller keeps today's per-farmland rows. Only Soil drives the outline walks;
--- this side only calls buildGroups (may queue a walk on Soil's driver) or readGroups (cached only).
local function getSoilMerge()
    if g_currentMission == nil or g_currentMission.soilFertilityManager == nil then
        return nil
    end
    local merge = g_currentMission.RfPdaSoilMerge
    if type(merge) ~= "table" then
        return nil
    end
    return merge
end

function CropConsultantDialog:buildFieldList()
    if self.fieldListContainer == nil then return end

    local children = self.fieldListContainer.elements
    if children ~= nil then
        for i = #children, 1, -1 do
            self.fieldListContainer:removeElement(children[i])
        end
    end

    local soilSystem     = g_cropStressManager.soilSystem
    local stressModifier = g_cropStressManager.stressModifier
    if soilSystem == nil or soilSystem.fieldData == nil then return end

    local getLocalFarmId = g_cropStressManager.getLocalFarmId
    local isFarmlandOwnedByFarm = g_cropStressManager.isFarmlandOwnedByFarm
    if getLocalFarmId == nil or isFarmlandOwnedByFarm == nil then
        print("[CropStress] CropConsultantDialog: ERROR - ownership helpers not found on manager!")
        return
    end
    local localFarmId = getLocalFarmId()

    -- RSF-F245 item 6: refresh first. A field with no current moisture keeps its
    -- entry with moisture = nil, risk = nil and unavailable = true.
    if type(soilSystem.refreshForPublication) == "function" then
        soilSystem:refreshForPublication()
    end
    local function riskEntry(fieldId, data)
        -- getStress answers nil while SCS is switched off (row 269): no stress, so the
        -- block merge below can compare members.
        local stress = g_cropStressManager:getStress(fieldId) or 0
        if data.aggregateState == "UNAVAILABLE" or type(data.moisture) ~= "number" then
            return { fieldId = fieldId, moisture = nil, stress = stress, risk = nil, unavailable = true }
        end
        local moisture = data.moisture
        -- Decision 2: the stress term is the loss over 0.30 (the stress at the default
        -- cap), so the Max Yield Loss setting does not reorder the list.
        local cap = stressModifier ~= nil and stressModifier:getMaxYieldLoss() or CropStressModifier.MAX_YIELD_LOSS
        local loss = stress * cap
        return { fieldId = fieldId, moisture = moisture, stress = stress,
                 risk = CropStressModifier.lossRiskTerm(loss) * 0.6 + (1 - moisture) * 0.4 }
    end
    -- Entries with a risk sort by risk, highest first; entries with no risk sort
    -- after every entry that has one. Ties order by field id.
    local function riskGreater(a, b)
        if a.risk == nil or b.risk == nil then
            if a.risk == nil and b.risk == nil then return a.fieldId < b.fieldId end
            return b.risk == nil
        end
        if a.risk == b.risk then return a.fieldId < b.fieldId end
        return a.risk > b.risk
    end

    local riskList = {}
    for fieldId, data in pairs(soilSystem.fieldData) do
        if isFarmlandOwnedByFarm(fieldId, localFarmId) then
            table.insert(riskList, riskEntry(fieldId, data))
        end
    end
    -- BUILD 19:23 (George CLOSED DESIGN 19:12): owned ids group into GPS-outline blocks through the
    -- Soil merge bridge; a block carries the max member risk (worst wins), min moisture, max
    -- stress and its shortLabel. Soil absent = the per-farmland list above.
    local merge = getSoilMerge()
    if merge ~= nil and type(merge.buildGroups) == "function" and #riskList > 1 then
        local byId, ids = {}, {}
        for _, e in ipairs(riskList) do
            byId[e.fieldId] = e
            ids[#ids + 1] = e.fieldId
        end
        local ok, groups = pcall(merge.buildGroups, ids)
        if ok and type(groups) == "table" then
            local grouped = {}
            for _, g in ipairs(groups) do
                local lead = byId[g.fieldId]
                local members = g.memberIds or { g.fieldId }
                if lead ~= nil then
                    -- RSF-F245 item 6: grouping keeps every member; moisture is the
                    -- minimum and risk the maximum over members with a reading, stress
                    -- the maximum over all members. A group whose lead has no reading
                    -- is never lost.
                    local e = { fieldId = g.fieldId, memberIds = members, moisture = nil, stress = lead.stress, risk = nil }
                    for _, mid in ipairs(members) do
                        local m = byId[mid]
                        if m ~= nil then
                            if type(m.moisture) == "number" and (e.moisture == nil or m.moisture < e.moisture) then
                                e.moisture = m.moisture
                            end
                            if m.stress > e.stress then e.stress = m.stress end
                            if type(m.risk) == "number" and (e.risk == nil or m.risk > e.risk) then
                                e.risk = m.risk
                            end
                        end
                    end
                    if e.moisture == nil then e.unavailable = true end
                    if #members > 1 and type(merge.shortLabel) == "function" then
                        local okL, text = pcall(merge.shortLabel, members)
                        if okL and type(text) == "string" then e.label = "Field " .. text end
                    end
                    grouped[#grouped + 1] = e
                end
            end
            riskList = grouped
        end
    end
    table.sort(riskList, riskGreater)

    -- If no owned fields, show all as a fallback so the dialog is never blank
    if #riskList == 0 and next(soilSystem.fieldData) ~= nil then
        print("[CropStress] CropConsultantDialog: No owned fields found, showing all tracked fields as a fallback.")
        for fieldId, data in pairs(soilSystem.fieldData) do
            table.insert(riskList, riskEntry(fieldId, data))
        end
        table.sort(riskList, riskGreater)
    end

    local function addRow(text, yPos)
        local label = TextElement.new()
        if g_gui ~= nil then
            local prof = g_gui:getProfile("fs25_dialogText")
            if prof ~= nil then label:loadProfile(prof, true) end
        end
        label:setPosition(5, yPos)
        label:setText(text)
        self.fieldListContainer:addElement(label)
        label:onGuiSetupFinished()
    end

    if #riskList == 0 then
        addRow((g_i18n ~= nil and g_i18n:getText("cs_consultant_no_data")) or "No field data available.", 0)
        return
    end

    local y = 0
    for i = 1, math.min(5, #riskList) do
        local entry = riskList[i]
        local cropName    = self:getCropName(entry.fieldId)
        local yieldImpact = stressModifier ~= nil and stressModifier:getYieldImpactString(entry.fieldId) or "0%"
        local labelStr
        if type(entry.moisture) == "number" then
            local severityStr
            if entry.moisture < 0.25 then
                severityStr = "[CRITICAL]"
            elseif entry.moisture < 0.40 then
                severityStr = "[WARNING]"
            else
                severityStr = "[OK]"
            end
            labelStr = string.format(
                "%s · %s  %d%% moisture  Yield %s  %s",
                entry.label or ("Field " .. tostring(entry.fieldId)), cropName, math.floor(entry.moisture * 100), yieldImpact, severityStr
            )
        else
            -- RSF-F245: a row with no reading keeps a blank moisture cell and no severity.
            labelStr = string.format(
                "%s · %s  Yield %s",
                entry.label or ("Field " .. tostring(entry.fieldId)), cropName, yieldImpact
            )
        end
        addRow(labelStr, y)
        y = y - 22
    end
end

-- ============================================================
-- BUILD RECOMMENDATION
-- ============================================================

function CropConsultantDialog:buildRecommendation()
    if self.recommendText == nil then return end

    local soilSystem   = g_cropStressManager and g_cropStressManager.soilSystem
    local weatherInteg = g_cropStressManager and g_cropStressManager.weatherIntegration

    local function t(key, ...) return (g_i18n ~= nil and string.format(g_i18n:getText(key), ...)) or key end

    -- RSF-F245 item 6: the worst field is chosen only among fields with a reading.
    -- Fields exist but none has a reading: the existing dash text, never an urgent
    -- or healthy line.
    local worst = nil
    local anyField = false
    if soilSystem ~= nil and soilSystem.fieldData ~= nil then
        if type(soilSystem.refreshForPublication) == "function" then
            soilSystem:refreshForPublication()
        end
        for fieldId, data in pairs(soilSystem.fieldData) do
            anyField = true
            if data.aggregateState ~= "UNAVAILABLE" and type(data.moisture) == "number"
               and (worst == nil or data.moisture < worst.moisture) then
                worst = { fieldId = fieldId, moisture = data.moisture }
            end
        end
    end

    if soilSystem == nil or soilSystem.fieldData == nil or (anyField and worst == nil) then
        self.recommendText:setText("—")
        return
    end

    if worst == nil then
        self.recommendText:setText(t("cs_rec_all_healthy"))
        return
    end

    local lines = {}
    if worst.moisture < 0.25 then
        table.insert(lines, t("cs_rec_urgent",  worst.fieldId, worst.moisture * 100))
    elseif worst.moisture < 0.40 then
        table.insert(lines, t("cs_rec_warning", worst.fieldId, worst.moisture * 100))
    else
        table.insert(lines, t("cs_rec_ok"))
    end
    -- SCS-274: the line above judges the top layer; a deep-rooted crop at Ks 1
    -- is still supplied from the subsoil.
    local subsoil = CropConsultant ~= nil and CropConsultant.subsoilSupplyingText ~= nil
        and CropConsultant.subsoilSupplyingText(g_cropStressManager, worst.fieldId, worst.moisture) or nil
    if subsoil ~= nil then
        table.insert(lines, subsoil)
    end

    if weatherInteg ~= nil then
        local proj = weatherInteg:getMoistureForecast(worst.fieldId, 3)
        if proj ~= nil and #proj >= 3 then
            table.insert(lines, t("cs_rec_forecast",
                (proj[1] or 0) * 100, (proj[2] or 0) * 100, (proj[3] or 0) * 100))
        end
    end

    local irrMgr = g_cropStressManager.irrigationManager
    if irrMgr ~= nil then
        local active = 0
        for _, sys in pairs(irrMgr.systems) do
            if sys.isActive then active = active + 1 end
        end
        if active > 0 then
            table.insert(lines, t("cs_rec_systems_running", active))
        else
            table.insert(lines, t("cs_rec_no_systems"))
        end
    end

    self.recommendText:setText(table.concat(lines, "\n"))
end

-- ============================================================
-- BUTTON HANDLERS
-- ============================================================

function CropConsultantDialog:onOpenIrrigationDialog()
    self:close()
    if g_cropStressManager ~= nil then
        g_cropStressManager:onOpenIrrigationDialog()
    end
end

-- ============================================================
-- HELPERS
-- ============================================================

-- Returns the field object for a fieldId using the manager's map (fast path)
-- or a linear scan of g_fieldManager.fields as fallback.
function CropConsultantDialog:getFieldObject(fieldId)
    local mgr = g_cropStressManager
    if mgr ~= nil and mgr.fieldById ~= nil then
        local f = mgr.fieldById[fieldId]
        if f ~= nil then return f end
    end
    -- #254: g_currentMission.fieldManager is nil in FS25; the list is g_fieldManager.fields.
    local fields = g_fieldManager ~= nil and g_fieldManager.fields or nil
    if fields ~= nil then
        for _, f in pairs(fields) do
            if f ~= nil and f.farmland ~= nil and f.farmland.id == fieldId then return f end
        end
    end
    return nil
end

function CropConsultantDialog:getCropName(fieldId)
    local field = self:getFieldObject(fieldId)
    if field == nil then return "?" end

    -- #256: the crop on the ground now, not the stale field.fieldState
    local fti = CropStressModifier.readFieldCrop(field)
    if fti == nil then return CropStressModifier.UNREAD_CROP end   -- not "Fallow"
    if fti > 0 and g_fruitTypeManager ~= nil then
        local ft = g_fruitTypeManager:getFruitTypeByIndex(fti)
        if ft ~= nil and ft.name ~= nil then
            return self:formatCropName(ft.name)
        end
    end
    return "Fallow"
end

function CropConsultantDialog:formatCropName(rawName)
    if rawName == nil then return "Fallow" end
    local name = rawName:lower()
    if name == "grass" or name == "drygrass" or name == "weed"
    or name == "stone" or name == "meadow" then
        return "Fallow"
    end
    return rawName:sub(1,1):upper() .. rawName:sub(2):lower()
end