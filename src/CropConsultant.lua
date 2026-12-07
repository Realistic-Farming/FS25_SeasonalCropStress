-- ============================================================
-- CropConsultant.lua
-- Phase 3 implementation.
--
-- Subscribes to CS_CRITICAL_THRESHOLD events and generates
-- player-facing alerts at three severity levels.
-- Enforces a 12-in-game-hour cooldown per field to prevent spam.
--
-- In standalone mode:  shows blinkingWarning notifications.
-- With FS25_NPCFavor:  forwards alerts to NPCIntegration which
--                      presents them as NPC dialog from Alex Chen.
--
-- Alert severity levels, outside a crop's drought window (soil-water advice):
--   INFO     (40-50% moisture) — "monitor conditions"          4s
--   WARNING  (25-40% moisture) — "irrigation recommended"      6s
--   CRITICAL (at or below the Critical Threshold setting, plus Soil Fertilizer's
--            pH and compaction offsets) — "irrigate NOW!" 10s + auto-show HUD
-- Inside a crop's drought window (water model part D, spec section 6) the alert
-- follows the crop's water stress coefficient Ks from part B, because the yield
-- is lost from Ks < 1: WARNING while Ks < 1 (below 0.8 x (1 - p) on a 1.0 m root
-- zone), CRITICAL while Ks < 0.5. hourlyEvaluate gives them; the moisture-band
-- alerts stay silent for that field.
-- ============================================================

CropConsultant = CropConsultant or {}
CropConsultant.__index = CropConsultant

-- Severity thresholds (moisture fractions)
CropConsultant.SEVERITY_INFO_MAX     = 0.50   -- 40-50%: monitor
CropConsultant.SEVERITY_WARNING_MAX  = 0.40   -- 25-40%: recommend
CropConsultant.SEVERITY_CRITICAL_MAX = 0.25   -- <25%:   emergency

-- Alert display durations (milliseconds)
CropConsultant.DURATION_INFO     = 4000
CropConsultant.DURATION_WARNING  = 6000
CropConsultant.DURATION_CRITICAL = 10000

-- Cooldown: minimum in-game hours between alerts for the same field
CropConsultant.COOLDOWN_HOURS = 12

-- ============================================================
-- LOGGING HELPER
-- ============================================================
local function csLog(msg)
    if g_logManager ~= nil then
        g_logManager:devInfo("[CropStress]", msg)
    else
        print("[CropStress] " .. tostring(msg))
    end
end

-- ============================================================
-- OWNERSHIP HELPER
-- Returns the local player's farmId, or nil if unavailable.
-- In singleplayer farmId is always 1; MP uses g_currentMission.player.farmId.
-- ============================================================
local function getLocalFarmId()
    if g_currentMission == nil then return nil end
    if not g_currentMission.missionDynamicInfo.isMultiplayer then
        return 1
    end
    local player = g_currentMission.player
    if player ~= nil and player.farmId ~= nil then
        return player.farmId
    end
    return nil
end

-- ============================================================
-- CONSTRUCTOR
-- ============================================================
function CropConsultant.new(manager)
    local self = setmetatable({}, CropConsultant)
    self.manager = manager

    -- fieldId_type → last alert hourKey (monotonic day * 24 + hour)
    self.alertCooldowns = {}

    -- Part D: fieldId → the in-window severity of the last evaluation (0 none,
    -- 1 WARNING, 2 CRITICAL). An in-window alert fires when it rises, not every
    -- cooldown: a dry summer crop can sit at Ks < 1 for weeks.
    self.windowAlertRank = {}

    -- Whether NPCFavor integration is delegating our alerts
    self.npcFavorMode = false

    self.isInitialized = false
    return self
end

-- ============================================================
-- INITIALIZE
-- Called by CropStressManager:initialize() after all subsystems exist.
-- ============================================================
function CropConsultant:initialize()
    if self.manager == nil or self.manager.eventBus == nil then
        csLog("CropConsultant: eventBus unavailable at init")
        self.isInitialized = true
        return
    end

    -- Subscribe to critical threshold events from SoilMoistureSystem
    self.manager.eventBus.subscribe("CS_CRITICAL_THRESHOLD", self.onCriticalThreshold, self)

    -- Subscribe to moisture updates for WARNING-level band-crossing detection
    self.manager.eventBus.subscribe("CS_MOISTURE_UPDATED", self.onMoistureUpdated, self)

    self.isInitialized = true
    csLog("CropConsultant initialized (standalone mode)")
end

-- ============================================================
-- ENABLE NPC FAVOR MODE
-- Called by CropStressManager:detectOptionalMods() when NPCFavor is present.
-- ============================================================
function CropConsultant:enableNPCFavorMode()
    self.npcFavorMode = true
    csLog("CropConsultant: NPCFavor mode enabled — alerts will route through Alex Chen")
end

-- ============================================================
-- OWNERSHIP CHECK
-- Returns true if the field is owned by the local player's farm.
-- Unowned fields (farmId == 0 or nil) and other-farm fields in MP
-- always return false.
-- ============================================================
function CropConsultant:isOwnedByLocalPlayer(fieldId)
    if self.manager == nil then return false end
    local field = self.manager.fieldById and self.manager.fieldById[fieldId]
    if field == nil then return false end
    local fl = field.farmland
    if fl == nil then return false end
    local farmId = getLocalFarmId()
    if farmId == nil then return false end
    return fl.farmId == farmId
end

-- ============================================================
-- HOURLY EVALUATE
-- Called by CropStressManager:onHourlyTick().
-- Proactively checks fields for INFO-level alerts (40-50% moisture
-- while a crop is in its critical window). CS_CRITICAL_THRESHOLD
-- only fires below 0.25, so this fills the gap.
-- ============================================================
function CropConsultant:hourlyEvaluate()
    if not self.isInitialized then return end
    -- Respect the alertsEnabled setting (nil = not yet set = default true)
    if self.alertsEnabled == false then return end
    if self.manager == nil or self.manager.soilSystem == nil then return end

    local env     = g_currentMission and g_currentMission.environment
    local hourKey = 0
    if env ~= nil then
        hourKey = (env.currentMonotonicDay or 0) * 24 + (env.currentHour or 0)
    end

    -- Use configured cooldown; fall back to class constant if not yet applied
    local cooldownHours = self.alertCooldown or CropConsultant.COOLDOWN_HOURS

    -- RSF-F245 item 6: refresh before the band check; a field with no current value
    -- is skipped.
    if type(self.manager.soilSystem.refreshForPublication) == "function" then
        self.manager.soilSystem:refreshForPublication()
    end
    for fieldId, data in pairs(self.manager.soilSystem.fieldData) do
        -- Only alert for fields the local player owns
        if self:isOwnedByLocalPlayer(fieldId) and data.aggregateState ~= "UNAVAILABLE"
           and type(data.moisture) == "number" then
            local moisture = data.moisture
            -- Part D: a crop in its drought window is judged by its Ks. It alerts
            -- when its severity rises (and within the cooldown), and not while
            -- growth is disabled (no yield is lost then).
            local inWindow = self:windowAlert(fieldId, moisture)
            local rank = (inWindow == "CRITICAL" and 2) or (inWindow == "WARNING" and 1) or 0
            local lastRank = self.windowAlertRank[fieldId] or 0
            self.windowAlertRank[fieldId] = rank
            if rank > lastRank and not CropStressModifier.isGrowthDisabled() then
                local cooldownKey = fieldId .. (inWindow == "CRITICAL" and "_critical" or "_warning")
                local lastAlert   = self.alertCooldowns[cooldownKey] or -999
                if (hourKey - lastAlert) >= cooldownHours then
                    self.alertCooldowns[cooldownKey] = hourKey
                    self:showAlert(fieldId, moisture, inWindow, self:getCropName(fieldId))
                end
            end

            -- INFO range, outside a crop's drought window only (WARNING is covered by the
            -- band crossing in onMoistureUpdated). With part D the stress is kept after the
            -- window, so this fires there for a field that already carries a loss.
            if inWindow == nil and moisture >= CropConsultant.SEVERITY_WARNING_MAX
            and moisture <= CropConsultant.SEVERITY_INFO_MAX then
                -- Only for a field that carries a drought loss. Decision 2: the loss
                -- (stress x cap) above 0.3 % of the yield (stress 0.01 at the default
                -- cap 0.30), whatever the Max Yield Loss setting.
                local loss = 0
                if self.manager.stressModifier ~= nil then
                    local stress = self.manager:getStress(fieldId) or 0   -- nil while switched off (row 269)
                    loss = stress * self.manager.stressModifier:getMaxYieldLoss()
                end

                if loss > CropStressModifier.LOSS_INFO_ALERT then
                    local cooldownKey = fieldId .. "_info"
                    local lastAlert   = self.alertCooldowns[cooldownKey] or -999
                    if (hourKey - lastAlert) >= cooldownHours then
                        self.alertCooldowns[cooldownKey] = hourKey
                        local cropName = self:getCropName(fieldId)
                        self:showAlert(fieldId, moisture, "INFO", cropName)
                    end
                end
            end
        end
    end
end

-- ============================================================
-- EVENT HANDLER: CS_CRITICAL_THRESHOLD
-- Fires when moisture drops to or below 0.25.
-- ============================================================
function CropConsultant:onCriticalThreshold(data)
    if not self.isInitialized then return end
    if self.alertsEnabled == false then return end
    if data == nil or data.fieldId == nil then return end

    local fieldId = data.fieldId
    if not self:isOwnedByLocalPlayer(fieldId) then return end
    local env     = g_currentMission and g_currentMission.environment
    local hourKey = 0
    if env ~= nil then
        hourKey = (env.currentMonotonicDay or 0) * 24 + (env.currentHour or 0)
    end

    -- RSF-F245: never an alert on an invented 0 (the hourly act publishes no
    -- critical event for a field with no current value). Tested before the
    -- cooldown so an event with no number never uses up the field's cooldown.
    if type(data.moistureLevel) ~= "number" then return end
    -- Part D: a crop in its drought window gets its alert from hourlyEvaluate (Ks).
    if self:windowAlert(fieldId, data.moistureLevel) ~= nil then return end

    local cooldownHours = self.alertCooldown or CropConsultant.COOLDOWN_HOURS
    local cooldownKey = fieldId .. "_critical"
    local lastAlert   = self.alertCooldowns[cooldownKey] or -999
    if (hourKey - lastAlert) < cooldownHours then return end

    self.alertCooldowns[cooldownKey] = hourKey

    local moisture = data.moistureLevel
    local cropName = self:getCropName(fieldId)
    self:showAlert(fieldId, moisture, "CRITICAL", cropName)
end

-- ============================================================
-- EVENT HANDLER: CS_MOISTURE_UPDATED
-- Watches for moisture entering the WARNING band from above.
-- ============================================================
function CropConsultant:onMoistureUpdated(data)
    if not self.isInitialized then return end
    if self.alertsEnabled == false then return end
    if data == nil then return end

    local fieldId  = data.fieldId
    if not self:isOwnedByLocalPlayer(fieldId) then return end
    -- RSF-F245 item 6: a missing previous or current value is no crossing.
    if type(data.previous) ~= "number" or type(data.current) ~= "number" then return end
    local previous = data.previous
    local current  = data.current
    -- Part D: a crop in its drought window gets its alert from hourlyEvaluate (Ks).
    if self:windowAlert(fieldId, current) ~= nil then return end

    -- Trigger when crossing INTO the warning band from healthy
    if previous >= CropConsultant.SEVERITY_WARNING_MAX
    and current  < CropConsultant.SEVERITY_WARNING_MAX
    and current  >= CropConsultant.SEVERITY_CRITICAL_MAX then
        local env     = g_currentMission and g_currentMission.environment
        local hourKey = 0
        if env ~= nil then
            hourKey = (env.currentMonotonicDay or 0) * 24 + (env.currentHour or 0)
        end

        local cooldownHours = self.alertCooldown or CropConsultant.COOLDOWN_HOURS
        local cooldownKey = fieldId .. "_warning"
        local lastAlert   = self.alertCooldowns[cooldownKey] or -999
        if (hourKey - lastAlert) < cooldownHours then return end
        self.alertCooldowns[cooldownKey] = hourKey

        local cropName = self:getCropName(fieldId)
        self:showAlert(fieldId, current, "WARNING", cropName)
    end
end

-- ============================================================
-- SHOW ALERT
-- Builds i18n message, shows blinking warning, optionally
-- forwards to NPCIntegration.
-- ============================================================
function CropConsultant:showAlert(fieldId, moisture, severity, cropName)
    if g_currentMission == nil then return end

    local msgKey   = "cs_alert_info"
    local duration = CropConsultant.DURATION_INFO

    if severity == "CRITICAL" then
        msgKey   = "cs_alert_critical"
        duration = CropConsultant.DURATION_CRITICAL
    elseif severity == "WARNING" then
        msgKey   = "cs_alert_warning"
        duration = CropConsultant.DURATION_WARNING
    end

    local template = (g_i18n ~= nil) and g_i18n:getText(msgKey) or msgKey
    local msg = string.format(template, fieldId, cropName or "?")

    g_currentMission:showBlinkingWarning(msg, duration)

    csLog(string.format("CropConsultant [%s] Field %d (%.0f%%): %s",
        severity, fieldId, moisture * 100, msg))

    -- CoursePlay context: if CP vehicles are on this stressed field, show a follow-up hint
    if self.manager ~= nil and self.manager.coursePlayIntegration ~= nil then
        local cpCtx = self.manager.coursePlayIntegration:getContextForField(fieldId)
        if cpCtx ~= nil then
            g_currentMission:showBlinkingWarning(cpCtx, 4000)
        end
    end

    -- AutoDrive context: for CRITICAL alerts, suggest setting up a water hauling route.
    -- Read through the manager facade (getCriticalAlertHint) rather than the subsystem.
    if severity == "CRITICAL" and self.manager ~= nil then
        local adHint = self.manager:getCriticalAlertHint()
        if adHint ~= nil then
            g_currentMission:showBlinkingWarning(adHint, 5000)
        end
    end

    -- Forward to NPC integration for dialog / favor generation
    if self.npcFavorMode
    and self.manager ~= nil
    and self.manager.npcIntegration ~= nil then
        self.manager.npcIntegration:sendConsultantAlert({
            fieldId  = fieldId,
            moisture = moisture,
            severity = severity,
            cropName = cropName,
        })
    end
end

-- ============================================================
-- PART D (spec section 6): ALERTS INSIDE A CROP'S DROUGHT WINDOW
-- ============================================================
--- nil when the field's crop is not in its drought window (no crop, an unread
--- point, a crop with no window or no part D loss, outside the window); else
--- "CRITICAL" (Ks < 0.5), "WARNING" (Ks < 1) or "NONE". Ks is part B's value of
--- the field's last hour (the server's, on a client). Before the field's first
--- part B hour there is no Ks: WARNING when `moisture` is below the crop's
--- display threshold 0.8 x (1 - p).
---@return string|nil
function CropConsultant:windowAlert(fieldId, moisture)
    local mgr = self.manager
    if mgr == nil or CropStressModifier == nil then return nil end
    local field = self:getFieldObject(fieldId)
    if field == nil then return nil end
    local fti, growthState = CropStressModifier.readFieldCrop(field)
    if type(fti) ~= "number" or fti <= 0 or type(growthState) ~= "number" or g_fruitTypeManager == nil then return nil end
    local ft = g_fruitTypeManager:getFruitTypeByIndex(fti)
    if ft == nil or type(ft.name) ~= "string" then return nil end
    local inWindow, window = CropStressModifier.isInCriticalWindow(ft.name, growthState)
    if not inWindow or window == nil or (tonumber(window.ky) or 0) <= 0 then return nil end
    local ks = type(mgr.getKs) == "function" and mgr:getKs(fieldId) or nil
    if type(ks) == "number" then
        if ks < CropStressModifier.KS_CRITICAL then return "CRITICAL" end
        if ks < CropConsultant.KS_FULL then return "WARNING" end
        return "NONE"
    end
    local point = CropStressModifier.displayCriticalMoisture(ft.name)
    if type(moisture) == "number" and type(point) == "number" and moisture < point then return "WARNING" end
    return "NONE"
end

-- ============================================================
-- SCS-274 (spec part B, section 6): TOPSOIL DRY, SUBSOIL SUPPLYING
-- The critical alert and the map colours judge the top layer. A deep-rooted
-- crop draws the lower layer too, so its top layer can be below the critical
-- moisture while the crop still transpires at its full rate (Ks 1). The advice
-- text says so instead of only "irrigate".
-- ============================================================

-- Ks counts as 1 from here: the cell and band paths average Ta over the field,
-- so a full rate can come out a rounding step under 1.
CropConsultant.KS_FULL = 0.999

--- True when the field's crop is deep-rooted, its top layer (`moisture`, 0..1)
--- is below the critical moisture, and its Ks is 1. Reads the manager's getters,
--- so on a client it judges the values the server sent.
function CropConsultant.isSubsoilSupplying(mgr, fieldId, moisture)
    if mgr == nil or type(moisture) ~= "number" or type(mgr.getFieldWater) ~= "function" then return false end
    local critical = CropConsultant.SEVERITY_CRITICAL_MAX
    local soil = mgr.soilSystem
    if soil ~= nil and type(soil.getCriticalMoisture) == "function" then
        critical = soil:getCriticalMoisture() or critical
    end
    if moisture >= critical then return false end
    local fw = mgr:getFieldWater(fieldId)
    if fw == nil or fw.rootDeep ~= true then return false end
    return type(fw.ks) == "number" and fw.ks >= CropConsultant.KS_FULL
end

--- The advice line for that case, or nil when it does not apply.
function CropConsultant.subsoilSupplyingText(mgr, fieldId, moisture)
    if not CropConsultant.isSubsoilSupplying(mgr, fieldId, moisture) then return nil end
    local tpl = (g_i18n ~= nil) and g_i18n:getText("cs_rec_subsoil_supplying") or nil
    if type(tpl) ~= "string" or tpl == "" or tpl == "cs_rec_subsoil_supplying" then
        tpl = "Field %d: topsoil dry, subsoil still supplying the crop."
    end
    return string.format(tpl, fieldId)
end

-- ============================================================
-- HELPERS
-- ============================================================
-- Look up a field object by fieldId using the manager's pre-built map.
-- Falls back to a linear scan of g_fieldManager.fields if the map isn't ready yet
-- (e.g. called before lateInitialize completes on a slow-loading map).
--
-- WHY NOT getFieldByIndex(fieldId):
--   getFieldByIndex(n) returns fieldManager.fields[n] — the nth element
--   of the internal array. On any map where fields aren't in strict
--   fieldId order (custom maps, deleted fields, modded farmlands) it
--   silently returns the WRONG field. Confirmed on GDN forums + source.
function CropConsultant:getFieldObject(fieldId)
    -- Fast path: use the manager's cached map (O(1))
    if self.manager ~= nil and self.manager.fieldById ~= nil then
        local f = self.manager.fieldById[fieldId]
        if f ~= nil then return f end
    end

    -- Slow fallback: linear scan (map not built yet or field was added dynamically)
    -- #254: g_currentMission.fieldManager is nil in FS25; the list is g_fieldManager.fields.
    local fields = g_fieldManager ~= nil and g_fieldManager.fields or nil
    if fields ~= nil then
        for _, f in pairs(fields) do
            if f ~= nil and f.farmland ~= nil and f.farmland.id == fieldId then return f end
        end
    end
    return nil
end

-- Returns display name for the crop on a field, e.g. "Wheat", "Corn", "Fallow".
-- Reads the crop on the ground now (CropStressModifier.readFieldCrop, #256).
function CropConsultant:getCropName(fieldId)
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

-- Format an internal fruit type name for display.
-- Capitalises first letter, lowercases rest; maps grass/weed/etc → "Fallow".
function CropConsultant:formatCropName(rawName)
    if rawName == nil then return "Fallow" end
    local name = rawName:lower()
    if name == "grass" or name == "drygrass" or name == "weed"
    or name == "stone" or name == "meadow" then
        return "Fallow"
    end
    return rawName:sub(1,1):upper() .. rawName:sub(2):lower()
end

-- ============================================================
-- CLEANUP
-- ============================================================
function CropConsultant:delete()
    if self.manager ~= nil and self.manager.eventBus ~= nil then
        self.manager.eventBus.unsubscribeAll(self)
    end
    self.alertCooldowns = {}
    self.isInitialized  = false
end

-- Set alerts enabled flag from settings
function CropConsultant:setAlertsEnabled(enabled)
    self.alertsEnabled = not not enabled
end

-- Set alert cooldown from settings
function CropConsultant:setAlertCooldown(hours)
    self.alertCooldown = math.max(4, math.min(24, hours or 12))
end