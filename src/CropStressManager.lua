-- ============================================================
-- CropStressManager.lua
-- Central coordinator. Owns all subsystems, manages the lifecycle
-- (initialize to hourly tick to draw to delete to save/load) and
-- exposes the global g_cropStressManager reference.
--
-- Also houses CropEventBus : a lightweight internal event emitter
-- used for loose coupling between subsystems. Avoids depending on
-- g_messageCenter's integer-mapped MessageType IDs.
-- ============================================================

-- ============================================================
-- LOGGING HELPER
-- g_logManager may be nil during early load or late delete.
-- ============================================================
local function csLog(msg)
    if g_logManager ~= nil then
        g_logManager:devInfo("[CropStress]", msg)
    else
        print("[CropStress] " .. tostring(msg))
    end
end

-- ============================================================
-- OWNERSHIP HELPERS
-- ============================================================

--- Returns the farmId of the local player, or nil when there is none.
-- The engine answers it (FSBaseMission:getFarmId): the local player's farm, 0 on the spectator
-- farm and before a client's player exists, nil on a server with no local player. Farm 0 and nil
-- are no farm, never farm 1 (#298), so a spectator or a player of farm 2 does not get farm 1's
-- fields in the HUD and the PDA. The game never sets g_currentMission.player, and the engine's
-- User has no farmId, so neither is asked.
local function getLocalFarmId()
    local mission = g_currentMission
    if mission == nil or type(mission.getFarmId) ~= "function" then return nil end
    local farmId = mission:getFarmId()
    if type(farmId) ~= "number" or farmId <= 0 then return nil end
    return farmId
end

--- Returns true if the farmland is owned by the given farmId.
-- Uses g_farmlandManager.farmlandMapping : the authoritative FS25 ownership table.
local function isFarmlandOwnedByFarm(farmlandId, farmId)
    -- No farm owns nothing. Without this, nil == nil made every farmland the table does not hold
    -- "owned" by a local player with no farm.
    if farmId == nil then return false end
    if g_farmlandManager == nil or g_farmlandManager.farmlandMapping == nil then
        return false
    end
    return g_farmlandManager.farmlandMapping[farmlandId] == farmId
end

--- Returns true when the farmland has a real owning farm.
-- Mission fields and NPC land are stored as farm 0 in farmlandMapping. The player
-- cannot irrigate that land, so it shows no drought loss and takes no yield cut.
-- With part D its drought sums still run (CropStressModifier:showsLoss).
local function isFarmlandPlayerOwned(farmlandId)
    if g_farmlandManager == nil or g_farmlandManager.farmlandMapping == nil then
        return false
    end
    local farmId = g_farmlandManager.farmlandMapping[farmlandId]
    return farmId ~= nil and farmId > 0
end

-- ============================================================
-- CROP EVENT BUS
-- Simple publish/subscribe for mod-internal events.
-- Subscribers receive (context, data) where context is the
-- object registered as the listener's self/context.
-- ============================================================
CropEventBus = CropEventBus or {}
CropEventBus.listeners = {}

function CropEventBus.subscribe(eventName, callback, context)
    if CropEventBus.listeners[eventName] == nil then
        CropEventBus.listeners[eventName] = {}
    end
    table.insert(CropEventBus.listeners[eventName], { cb = callback, ctx = context })
end

function CropEventBus.publish(eventName, data)
    local list = CropEventBus.listeners[eventName]
    if list == nil then return end
    for _, listener in ipairs(list) do
        listener.cb(listener.ctx, data)
    end
end

function CropEventBus.unsubscribeAll(context)
    for _, list in pairs(CropEventBus.listeners) do
        for i = #list, 1, -1 do
            if list[i].ctx == context then
                table.remove(list, i)
            end
        end
    end
end

-- ============================================================
-- CROP STRESS MANAGER
-- ============================================================
CropStressManager = CropStressManager or {}
CropStressManager.__index = CropStressManager

-- RWE event id to stress rate multiplier applied during that event.
-- Values > 1.0 accelerate stress; < 1.0 suppress it.
CropStressManager.RWE_STRESS_MULTIPLIERS = {
    crop_yield_penalty  = 1.40,
    seed_growth_penalty = 1.30,
    harvest_penalty     = 1.20,
    fertilizer_penalty  = 1.20,
    crop_yield_bonus    = 0.80,
    fertilizer_bonus    = 0.85,
    harvest_bonus       = 0.85,
    seed_growth_bonus   = 0.85,
}

-- SCS-037 THE CAUGHT-UP HOUR.
-- The hourly tick is an EDGE DETECTOR: it fires once when the hour key changes,
-- however many hours the key jumped. A player sleeping three days used to get ONE
-- hour of evaporation, rain and irrigation, and the other 71 were discarded on the
-- line that computed the key. The count is now carried as a parameter and every
-- PER-HOUR term multiplies by it.
--
-- THE CAP is a deliberate ceiling on a single catch-up, not a tuning number: a
-- week of unattended weather is already a total answer for a field, and an
-- uncapped delta turns a corrupt or first-ever key into an unbounded simulation
-- step. One in-game week.
CropStressManager.MAX_CATCHUP_HOURS = 168

--- Hours elapsed between two hour keys, as the hourly path should charge them.
--- Pure and static so the bench can drive it without a mission.
--- Returns 1 for the FIRST observation (nil, nonnumeric or negative prior key).
--- Returns 0 : no hourly work : for a lower, equal, fractional-under-one or
--- invalid observed key: the live clock never re-runs already-consumed hours.
--- Otherwise returns the positive floored span, capped at MAX_CATCHUP_HOURS.
---@param lastKey number|nil  the previously seen key, or -1/nil before the first
---@param hourKey number      the key just observed
---@return number hours       0 .. MAX_CATCHUP_HOURS
function CropStressManager.elapsedHoursFrom(lastKey, hourKey)
    local now = tonumber(hourKey)
    if now == nil then return 0 end

    local last = tonumber(lastKey)
    if last == nil or last < 0 then return 1 end

    local delta = math.floor(now - last)
    if delta <= 0 then return 0 end
    return math.min(delta, CropStressManager.MAX_CATCHUP_HOURS)
end


function CropStressManager.new()
    local self = setmetatable({}, CropStressManager)

    self.eventBus = CropEventBus

    -- Ownership helpers (exposed for other modules)
    self.getLocalFarmId          = getLocalFarmId
    self.isFarmlandOwnedByFarm   = isFarmlandOwnedByFarm
    self.isFarmlandPlayerOwned   = isFarmlandPlayerOwned

    -- State
    self.isInitialized = false
    self.debugMode     = false

    -- fieldId to field object lookup. Built by buildFieldMap() in installFieldReadyUpdater().
    -- All subsystems use this instead of getFieldByIndex() or linear scans.
    self.fieldById = {}

    -- Hourly tick tracking (monotonic day * 24 + hour)
    self.lastHourKey   = -1

    -- Settings (created here with defaults; loaded and applied in onStartMission)
    self.settings = CropStressSettings.new()

    -- Guard: WeatherIntegration must be loaded before CropStressManager (see main.lua phase order)
    if WeatherIntegration == nil then
        csLog("ERROR: WeatherIntegration is nil : check main.lua source() order")
        return nil
    end
    if WeatherIntegration.new == nil then
        csLog("ERROR: WeatherIntegration.new is nil : class definition incomplete")
        return nil
    end

    -- Subsystems (constructed here, initialized in :initialize() when g_currentMission is ready)
    self.weatherIntegration = WeatherIntegration.new(self)
    self.soilSystem         = SoilMoistureSystem.new(self)
    self.soilMoistureSystem = self.soilSystem   -- FarmTablet compatibility alias
    -- Part C: the map's snow pack and frozen ground.
    self.winterWater        = (WinterWater ~= nil) and WinterWater.new(self) or nil
    -- SCS-042: the one-hop runoff sibling, a local object constructed after the
    -- moisture owner it calls back into (brief section 1); no persistent table,
    -- no event, no save payload (section 6). SCS-041's ledger reads it as
    -- manager.runoffSystem and keeps every candidate local when it is absent.
    self.runoffSystem       = (RunoffSystem ~= nil) and RunoffSystem.new(self) or nil
    self.stressModifier     = CropStressModifier.new(self)
    self.irrigationManager  = IrrigationManager.new(self)       -- Phase 2 stub
    -- BUILD 04:34 (Wizard Motherbarn 2026-08-21 02:10Z): the real HUD is BACK. The
    -- noop stub that replaced it ("HUD removed: monitoring moved to the PDA screen")
    -- left CS_TOGGLE_HUD / CS_EDIT_HUD driving nothing, which cascaded into the
    -- lit-but-dead rows of PB-H05 and their brief removal at BUILD 22:13 - both now
    -- superseded by Wizard's ruling: the actions open a moisture HUD, so a moisture
    -- HUD must exist to open. CsPDAScreen keeps the PDA monitoring unchanged; this
    -- HUD is the on-world glance beside it, hidden until toggled (isVisible=false in
    -- new, then synced from settings.hudVisible below).
    self.hudOverlay = HUDOverlay.new(self)
    self.consultant         = CropConsultant.new(self)
    self.moistureMapOverlay = CsMoistureMapOverlay ~= nil and CsMoistureMapOverlay.new(self) or nil
    self.npcIntegration     = NPCIntegration.new(self)
    self.financeIntegration = FinanceIntegration.new(self)      -- Phase 4 stub

    -- Phase 4 optional bridges : guarded so a missing source() doesn't crash the whole mod
    if UsedEquipmentMarketplace ~= nil then
        self.usedEquipmentMarketplace = UsedEquipmentMarketplace.new(self)
    else
        csLog("WARNING: UsedEquipmentMarketplace class not loaded : check main.lua source() order")
        self.usedEquipmentMarketplace = { initialize=function()end, delete=function()end, enableUsedPlusMode=function()end }
    end

    -- New optional mod bridges (loaded in main.lua)
    local function makeNoop(methods)
        local stub = {}
        for _, m in ipairs(methods) do
            if m == "isActive" then
                stub[m] = function() return false end
            elseif m == "getActiveVehicleCount" or m == "getDestinationCount" or m == "getWaterDestinationCount" then
                stub[m] = function() return 0 end
            else
                stub[m] = function() end
            end
        end
        return stub
    end

    if SoilFertilizerIntegration ~= nil then
        self.soilFertilizerIntegration = SoilFertilizerIntegration.new(self)
    else
        csLog("WARNING: SoilFertilizerIntegration class not loaded : check main.lua source() order")
        self.soilFertilizerIntegration = makeNoop({"initialize","delete","enableSoilFertilizerMode","hourlyRefresh","isActive","getFieldEvapMod","getFieldStressMod","getSummary"})
    end

    if CoursePlayIntegration ~= nil then
        self.coursePlayIntegration = CoursePlayIntegration.new(self)
    else
        csLog("WARNING: CoursePlayIntegration class not loaded : check main.lua source() order")
        self.coursePlayIntegration = makeNoop({"initialize","delete","enableCoursePlayMode","hourlyRefresh","isActive","getActiveVehicleCount","getVehiclesOnField","getContextForField"})
    end

    if AutoDriveIntegration ~= nil then
        self.autoDriveIntegration = AutoDriveIntegration.new(self)
    else
        csLog("WARNING: AutoDriveIntegration class not loaded : check main.lua source() order")
        self.autoDriveIntegration = makeNoop({"initialize","delete","enableAutoDriveMode","hourlyRefresh","isActive","getDestinationCount","getWaterDestinationCount","getCriticalAlertHint"})
    end

    if IrrigatorSectorIntegration ~= nil then
        self.irrigatorSectorIntegration = IrrigatorSectorIntegration.new(self)
    else
        csLog("WARNING: IrrigatorSectorIntegration class not loaded - check main.lua source() order")
        self.irrigatorSectorIntegration = makeNoop({"initialize","delete","update"})
    end
    if SprayerIntegration ~= nil then
        self.sprayerIntegration = SprayerIntegration.new(self)
    else
        csLog("WARNING: SprayerIntegration class not loaded : check main.lua source() order")
        self.sprayerIntegration = makeNoop({"initialize","delete"})
    end

    self.saveLoad           = SaveLoadHandler.new(self)

    -- Settings panel (custom-rendered overlay, opened with Shift+S)
    self.settingsPanel = CropStressSettingsPanel ~= nil
        and CropStressSettingsPanel.new(self)
        or nil

    return self
end

-- Called from Mission00.loadMission00Finished : g_currentMission is ready here
function CropStressManager:initialize()
    if g_currentMission == nil then
        csLog("CRITICAL: g_currentMission nil at initialize : aborting")
        return
    end

    -- Initialize subsystems in dependency order
    self.weatherIntegration:initialize()
    self.soilSystem:initialize()
    self.stressModifier:initialize()
    self.irrigationManager:initialize()
    self.hudOverlay:initialize()
    self.consultant:initialize()
    if self.moistureMapOverlay ~= nil then self.moistureMapOverlay:initialize() end

    -- Optional mod bridges: each detects its mod at runtime
    self:detectOptionalMods()
    self.npcIntegration:initialize()
    self.financeIntegration:initialize()
    self.usedEquipmentMarketplace:initialize()
    self.soilFertilizerIntegration:initialize()
    self.coursePlayIntegration:initialize()
    self.autoDriveIntegration:initialize()
    -- SCS-041 SDS 5.1: SprayerIntegration and IrrigatorSectorIntegration are
    -- NOT initialized here. The one mission-water restore barrier
    -- (tryRestoreMissionWater) enables them once, after the saved water state
    -- has been selected and applied, so no route can spend water against a
    -- state that has not been restored yet.
    local restore = self:_restoreState()
    restore.absorptionFrozen = self.soilSystem._absorptionConfigFrozen == true

    -- Persistence handler
    self.saveLoad:initialize()

    -- Settings panel
    if self.settingsPanel ~= nil then
        self.settingsPanel:initialize()
    end

    -- Capture first hour key so hourly tick fires correctly from the start.
    -- env.currentHour is a direct property : not a method call.
    local env = g_currentMission.environment
    if env ~= nil then
        local day  = env.currentMonotonicDay or 0
        local hour = env.currentHour or 0
        self.lastHourKey = day * 24 + hour
    end

    -- NOTE: settings are NOT loaded or applied here.
    -- onStartMission fires after fields are populated and is the correct
    -- lifecycle point to load settings + call applySettings().
    -- (main.lua onStartMission hook handles both.)

    self.isInitialized = true

    csLog(string.format(
        "CropStressManager initialized. Fields tracked: %d",
        self.soilSystem:getFieldCount()
    ))
end

-- Called from loadMission00Finished. Installs a self-removing frame updater
-- (NPCFavor pattern) that polls g_currentMission.isMissionStarted and
-- g_fieldManager.fields each frame. When both are ready it enumerates fields,
-- builds the fieldId lookup map, and removes itself : no lifecycle hooks needed.
function CropStressManager:installFieldReadyUpdater()
    if not self.isInitialized then return end
    if self._fieldReadyUpdaterInstalled then return end
    self._fieldReadyUpdaterInstalled = true

    local manager = self
    local updater = {
        _done = false,
        update = function(u, dt)
            if u._done then return true end

            -- Wait for mission started AND g_fieldManager with at least one field
            if not g_currentMission or not g_currentMission.isMissionStarted then
                return false
            end
            if not g_fieldManager or not g_fieldManager.fields then
                return false
            end
            if next(g_fieldManager.fields) == nil then
                return false  -- fields table exists but is empty : keep waiting
            end

            -- Ready : enumerate and map fields exactly once
            u._done = true

            local found = manager.soilSystem:enumerateFields()
            csLog(string.format("CropStressManager fieldReady: enumerateFields found %d fields", found))

            local mapped = manager:buildFieldMap()
            csLog(string.format("CropStressManager fieldReady: buildFieldMap mapped %d fields", mapped))

            -- SCS-039: stand the 2m value map up FIRST, because whether it is
            -- carrying the truth decides whether the relief pass below runs at
            -- all. Terrain is available by this point, which is what the map
            -- needs. Declines quietly on any install the engine cannot carry.
            local mapLive = false
            if manager.soilSystem.initValueMap ~= nil then
                local sgDir = g_currentMission ~= nil and g_currentMission.missionInfo ~= nil
                    and g_currentMission.missionInfo.savegameDirectory or nil
                mapLive = manager.soilSystem:initValueMap(sgDir)
            end

            -- SCS-018: once fields are ready, materialise relief cells (one pass,
            -- terrain is available after mission start) and register the daily
            -- settle with Time Guard (server). The store's relief pass and the
            -- fallback day hook handle absence.
            --
            -- UNDER THE MAP DEFAULT THE RELIEF PASS IS FALLBACK-ONLY, per the
            -- moisture brief's ratified rebase addendum: the materialisation
            -- machinery (threshold, relief trigger, backstop cap) is text that
            -- only applies when the map is absent. Running it anyway would build
            -- a second store nothing reads and pay for it every load.
            if not mapLive and manager.soilSystem.materialiseRelief ~= nil then
                for fieldId in pairs(manager.soilSystem.fieldData) do
                    manager.soilSystem:materialiseRelief(fieldId)
                end
            end
            if g_server ~= nil and manager.soilSystem.registerDailyAccrual ~= nil then
                manager.soilSystem:registerDailyAccrual()
            end

            if found == 0 then
                csLog("CropStressManager fieldReady: WARNING : enumerateFields returned 0. Check g_fieldManager.fields.")
            end

            -- SCS-039 SDS 3.8: fields are enumerated and keyed, and the native
            -- provider probe has run (mapLive decided TRUTH-capable or ZONE).
            -- Both are prerequisites of the one restore barrier; whichever of
            -- compact data, fields/map or settings arrives last runs it.
            manager._fieldsEnumerated = true
            local restore = manager:_restoreState()
            restore.fieldsReady = true
            restore.mapReady = true
            if not manager:tryRestoreMissionWater() then
                csLog("CropStressManager fieldReady: fields and provider ready, restore barrier awaiting the other prerequisites")
            end

            return true  -- remove updater
        end
    }

    if g_currentMission and g_currentMission.addUpdateable then
        g_currentMission:addUpdateable(updater)
        csLog("CropStressManager: field-ready updater installed")
    else
        csLog("CropStressManager: WARNING : addUpdateable not available, attempting immediate enumeration")
        manager.soilSystem:enumerateFields()
        manager:buildFieldMap()
    end
end

-- ============================================================
-- FIELD ID MAP
-- Builds a fieldId to field object lookup table.
-- Must be called AFTER g_fieldManager.fields is populated
-- (installFieldReadyUpdater handles the correct timing).
--
-- Why: getFieldByIndex(n) returns fields[n] : the nth element
-- of an internal array : NOT the field whose field.fieldId == n.
-- On custom maps, deleted/renumbered fields, or any map that
-- loads fields in a different order, getFieldByIndex(fieldId)
-- silently returns the WRONG field. The only correct approach
-- is to iterate getFields() once, build a hash map keyed by
-- field.fieldId, and do all subsequent lookups in O(1).
--
-- Pattern confirmed by every production FS22/FS25 mod (AdditionalFieldInfo,
-- CropRotation, CoursePlay) and explicitly documented on GDN forums.
-- ============================================================
function CropStressManager:buildFieldMap()
    self.fieldById = {}
    if g_fieldManager == nil or g_fieldManager.fields == nil then
        csLog("buildFieldMap: g_fieldManager unavailable : map will be empty")
        return 0
    end

    local count = 0
    for _, field in pairs(g_fieldManager.fields) do
        -- FS25: fields are keyed by farmland ID. field.fieldId does not exist.
        local fid = field ~= nil and field.farmland and field.farmland.id
        if fid ~= nil then
            self.fieldById[fid] = field
            count = count + 1
        end
    end

    if count ~= (self._lastFieldMapCount or -1) then
        csLog(string.format("buildFieldMap: %d fields mapped by fieldId", count))
        self._lastFieldMapCount = count
    end
    return count
end

-- Apply current settings to all subsystems.
-- NOTE: settings.enabled is NOT pushed here; it is honoured as an early-return
-- guard in onHourlyTick() and draw() so the simulation simply stops running.
function CropStressManager:applySettings()
    if not self.isInitialized then return end
    if self.settings == nil then return end

    -- Apply settings to subsystems.
    -- Use toggle() to reach the desired visibility state so that all side-effects
    -- fire (rebuildDisplayRows, firstRunShown, forecast init, etc.).  Direct
    -- assignment to isVisible skips those and leaves the HUD rendering blank even
    -- though the flag is set : the symptom reported in issue #48 follow-up where
    -- pressing the keybind logged "toggled" but nothing appeared.
    if self.hudOverlay.isVisible ~= self.settings.hudVisible then
        self.hudOverlay:toggle()
    end
    self.soilSystem:setCriticalThreshold(self.settings.criticalThreshold)
    self.stressModifier:setRateMultiplier(self.settings:getDifficultyStressMultiplier())
    -- Part D: on the server (once the saved sums are restored) a changed cap
    -- recomputes each field's published stress; clients then get it at once.
    if self.stressModifier:setMaxYieldLoss(self.settings.maxYieldLoss) then
        self:pushMoistureToClients()
    end
    self.irrigationManager:setCostsEnabled(self.settings.irrigationCosts)
    self.consultant:setAlertsEnabled(self.settings.alertsEnabled)
    self.consultant:setAlertCooldown(self.settings.alertCooldown)
    self.debugMode = self.settings.debugMode

    -- Push persisted HUD position (client-local display preference, not synced to MP)
    self.hudOverlay.panelX = self.settings.hudPanelX
    self.hudOverlay.panelY = self.settings.hudPanelY
    -- Forecast pane home: -1 sentinel = docked to the panel (leave nil), >= 0 = absolute
    if self.settings.hudForecastX ~= nil and self.settings.hudForecastX >= 0
    and self.settings.hudForecastY ~= nil and self.settings.hudForecastY >= 0 then
        self.hudOverlay.forecastX = self.settings.hudForecastX
        self.hudOverlay.forecastY = self.settings.hudForecastY
    else
        self.hudOverlay.forecastX = nil
        self.hudOverlay.forecastY = nil
    end
    -- Scale + per-pane width multipliers (Wizard 2026-08-21 width wave)
    self.hudOverlay.scale             = self.settings.hudScale         or self.hudOverlay.scale
    self.hudOverlay.widthMult         = self.settings.hudWidthMult     or self.hudOverlay.widthMult
    self.hudOverlay.forecastWidthMult = self.settings.hudForecastWMult or self.hudOverlay.forecastWidthMult

    csLog("Settings applied to all subsystems")
end

--- SCS-023 v2.3 (SDS 4): ONE authoritative settings owner. Validates and applies
--- the change on the settings object, re-applies settings to the subsystems,
--- and refreshes the effective finite-water mode (which fires the session-only
--- fill-once active-to-inactive edge). The panel, the settings sync event and
--- SettingsHub route through this owner; clients apply display state only via
--- the settings event. Returns false for an unknown key.
--- [MAINTENANCE row 259] It also broadcasts once on the server, for every origin
--- (SCS-023 v2.3 build brief :117: "broadcasts once on the server"). Before, only the
--- panel and the settings event broadcast, after calling here, so a change through
--- SettingsHub reached no client until it rejoined.
function CropStressManager:applyAuthoritativeSettingChange(key, value, origin)
    if self.settings == nil or key == nil then return false end
    if self.settings[key] == nil then return false end
    if key == "finiteWater" then value = not not value end
    self.settings[key] = value
    if self.settings.validateSettings ~= nil then
        self.settings:validateSettings()
    end
    self:applySettings()
    if self.irrigationManager ~= nil and self.irrigationManager.handleFiniteWaterModeEdge ~= nil then
        self.irrigationManager:handleFiniteWaterModeEdge()
    end
    -- The validated value, to every client (not this host: sendLocal false, Server.lua:542-553).
    if g_server ~= nil and CropStressSettingsSyncEvent ~= nil then
        g_server:broadcastEvent(CropStressSettingsSyncEvent.newSingle(key, self.settings[key]), false)
    end
    return true
end

-- ============================================================
-- PER-FRAME UPDATE (called from FSBaseMission.update hook)
-- ============================================================
function CropStressManager:update(dt)
    if not self.isInitialized then return end
    if g_currentMission == nil then return end

    -- SCS-041 SDS 5.13: a simulation frame may mutate the envelope (positional
    -- water, pending remainders, aggregates, the absorption ledger), so the
    -- cached save view is dirtied here, once per frame, ahead of any of them.
    -- A save act is synchronous inside one frame, so its pump / ledger / career
    -- XML callbacks still share the one view captured by the first of them.
    self:markMissionWaterDirty()

    -- NPCFavor deferred registration: poll each frame until npcSystem.isInitialized
    if self.npcIntegration ~= nil then
        self.npcIntegration:tryDeferredRegistration()
    end

    -- SCS-039: walk any queued moisture-map delivery a few rows per frame.
    -- Returns immediately when the queue is empty, which is the normal case.
    if g_server ~= nil and self.soilSystem ~= nil and self.soilSystem.updateMapSync ~= nil then
        self.soilSystem:updateMapSync()
    end

    -- Vehicle irrigator sector tick (server only; self-throttled to 500 ms).
    -- Placed above the environment early-return so a nil environment cannot
    -- silently stop irrigation while the rest of the mod carries on.
    if self.irrigatorSectorIntegration ~= nil then
        self.irrigatorSectorIntegration:update(dt)
    end

    -- SCS-046 RAIN KEY SENSOR (server only, continuous). Runs BEFORE the hour-key
    -- branch so a long skipped span still settles correctly and the latch trips
    -- on the first meaningful rain. Returns edge changes for the notification
    -- contract; the quiet-baseline/one-notify-per-edge rule is enforced by the
    -- _lastRainKeyPausePublished flag on each system.
    if g_server ~= nil and self.irrigationManager ~= nil
       and self.irrigationManager.updateRainKeySensor ~= nil then
        self.irrigationManager:updateRainKeySensor(dt)
    end

    local env = g_currentMission.environment
    if env == nil then return end

    -- Hourly tick detection
    -- env.currentHour is a direct property, not a method
    local day     = env.currentMonotonicDay or 0
    local hour    = env.currentHour or 0
    local hourKey = day * 24 + hour

    if hourKey ~= self.lastHourKey then
        -- SCS-037: the delta this detector already holds is the elapsed count.
        -- Read it BEFORE the key is advanced, or it is gone.
        local elapsedHours = CropStressManager.elapsedHoursFrom(self.lastHourKey, hourKey)
        -- A lower, equal or invalid observed key returns 0: no hourly work runs and
        -- the forward frontier is NOT rewound. Only a positive span advances the key.
        -- NO function-level return here : the HUD/settings tail below must still run
        -- every frame, including the refused ones.
        if elapsedHours > 0 then
            self.lastHourKey = hourKey
            -- BUILD 19:47: nothing hourly runs until the player has actually entered. During a
            -- long 4x compile this loop was rebuilding a 122-field map every thirty seconds for
            -- a world nobody was looking at yet, on the same machine that was trying to finish
            -- loading. The key is still advanced above, so no hours are lost or double counted
            -- when the gate opens; only the work is held.
            -- SCS-041 SDS 5.1: scheduled irrigation and every other hourly water
            -- consequence also wait for the shared restore-ready fact.
            if g_currentMission ~= nil and g_currentMission.isMissionStarted == true
               and self:isMissionWaterReady() then
                self:onHourlyTick(elapsedHours)
            end
        end
    end

    -- Apply-on-load. The schedule window only ran on the hour edge, so a save
    -- loaded at 07:30 with a 06-10 window sat dry until 08:00. This fires once,
    -- on the first frame after the player has actually entered AND the restore
    -- barrier has applied the saved water state, with the restored schedules and
    -- Auto/Manual flags already in place. Server only, like onHourlyTick; a
    -- disabled mod applies nothing; lastHourKey is untouched and no skipped
    -- compile hour is charged here.
    if not self._scheduleAppliedAtStart
        and g_currentMission ~= nil and g_currentMission.isMissionStarted == true
        and self:isMissionWaterReady() then
        self._scheduleAppliedAtStart = true
        if g_server ~= nil and self.settings ~= nil and self.settings.enabled
            and self.irrigationManager ~= nil
            and type(self.irrigationManager.applyScheduleNow) == "function" then
            self.irrigationManager:applyScheduleNow()
        end
    end

    -- HUD frame update (handles auto-show, input response)
    self.hudOverlay:update(dt)

    -- Settings panel update (camera freeze, cursor, auto-close)
    if self.settingsPanel ~= nil then
        self.settingsPanel:update(dt)
    end
end

--- SCS-037: `elapsedHours` is how many in-game hours this one tick stands for.
--- It defaults to 1, which is arithmetically identical to what shipped, so every
--- caller that does not care (the console heat simulator, any future direct call)
--- keeps exactly today's behaviour.
---
--- WHAT MULTIPLIES AND WHAT DOES NOT. The three PER-HOUR consumers multiply:
--- evaporation/rain/irrigation gain (SoilMoistureSystem), stress accrual
--- (CropStressModifier) and irrigation running cost (FinanceIntegration).
--- The DAILY DRAINAGE SETTLE DOES NOT: it rides its own day accrual and already
--- honours `boundariesCrossed`, and the one-clock rule says a quantity is charged
--- by exactly one clock. Weather is polled once and held: temperature and humidity
--- are last-known sky across the whole span, which is the stated approximation.
---@param elapsedHours number|nil  hours this tick covers (default 1)
function CropStressManager:onHourlyTick(elapsedHours)
    -- Respect the player's master on/off toggle
    if not self.settings.enabled then
        -- Part C stands still while switched off: its getters answer nil until a live tick.
        if self.winterWater ~= nil then self.winterWater.live = false end
        return
    end

    -- BUILD 19:47: belt for the caller gate above. This is public and reachable from more
    -- than the update loop, and the field-map rebuild below is the expensive half.
    if not (g_currentMission ~= nil and g_currentMission.isMissionStarted == true) then return end

    local hours = math.max(1, math.floor(tonumber(elapsedHours) or 1))

    -- Rebuild field map once per in-game day so newly bought/sold fields are tracked
    local env = g_currentMission and g_currentMission.environment
    local today = env and env.currentDay or 0
    if today ~= (self.lastFieldMapDay or -1) then
        self.lastFieldMapDay = today
        self.soilSystem:enumerateFields()
        self:buildFieldMap()
    end

    -- 1. Poll current weather state
    self.weatherIntegration:update()

    -- 2a. Refresh optional mod data caches before the simulation tick
    self.soilFertilizerIntegration:hourlyRefresh()  -- pH + OM modifiers per field
    self.coursePlayIntegration:hourlyRefresh()        -- CP vehicle positions
    self.autoDriveIntegration:hourlyRefresh()         -- AutoDrive destination count

    -- Simulation runs on the server (or single-player host) only.
    -- Clients receive updated values via CropStressMoistureInitEvent broadcast.
    if g_server ~= nil then
        -- Part C: snow, melt and frost for this tick, before any water lands (the
        -- irrigation block below writes at once). Not part of hourlyUpdate, so
        -- the heat-wave simulation leaves it alone.
        if self.winterWater ~= nil then
            self.soilSystem:setWinterTick(self.winterWater:tick(
                self.weatherIntegration, hours, WaterBalance.currentTimeFactor()))
            self.winterWater:publish()
        end

        -- SCS-023 v2.3 (SDS 4): every hourly act first refreshes the effective
        -- finite-water mode edge so an external mode change (SettingsHub, load)
        -- still fires the one-time fill once.
        if self.irrigationManager ~= nil and self.irrigationManager.handleFiniteWaterModeEdge ~= nil then
            self.irrigationManager:handleFiniteWaterModeEdge()
        end
        -- SCS-023 FINITE WATER PLANNER. Run BEFORE the schedule check so the
        -- planner's served hours are available to the positional gain apply and
        -- to chargeHourlyCosts. When finite water is inactive, collect incumbent
        -- scheduled hours with no source draw or refill (fraction 1.0).
        local fieldSuppression = nil
        local servedHoursBySystem = nil
        local finiteWaterActive = false
        local finitePlan = nil
        if self.irrigationManager ~= nil
           and self.irrigationManager.planFiniteWater ~= nil then
            finiteWaterActive = self.irrigationManager:isFiniteWaterActive()
            local currentHourKey = (env.currentMonotonicDay or 0) * 24 + (env.currentHour or 0)
            local rainScale, isRaining = self.weatherIntegration:getRainFromWeather()
            if finiteWaterActive then
                -- SCS-023 v2.3 (SDS 5.1/5.3): the planner is PURE and returns a
                -- plan; the plan is committed exactly once before the positional
                -- gain apply so source water is debited once for this span.
                finitePlan = self.irrigationManager:planFiniteWater(
                    hours, currentHourKey, rainScale, isRaining)
                servedHoursBySystem = finitePlan.servedHoursBySystem
                if self.irrigationManager.commitFiniteWaterPlan ~= nil then
                    self.irrigationManager:commitFiniteWaterPlan(finitePlan)
                end
            else
                servedHoursBySystem = self.irrigationManager:collectScheduledHours(
                    hours, currentHourKey)
            end
            -- Apply every positive positional-hours result through coverage.
            -- SCS-023 v2.3 (SDS 5.2): COVER returns PER-FIELD evidence. Accepted
            -- and Refused fields suppress ONLY their own incumbent field-wide
            -- accumulator; a whole-act legacy (soil machinery absent) keeps the
            -- incumbent answer for every field. Fitted pivots are F200's own act
            -- and are never double-served here.
            local mergedCodes = {}
            local legacyWholeAct = false
            for id, servedHours in pairs(servedHoursBySystem or {}) do
                if servedHours > 0 then
                    local sys = self.irrigationManager.systems[id]
                    if sys ~= nil and not (sys.rainKeyFitted == true)
                       and self.irrigationManager.applyGainToSystemCoverage ~= nil then
                        -- SCS-273: mm of water for the served game hours (x f).
                        local gain = self.irrigationManager:getApplicationMm(sys, servedHours)
                        if gain > 0 then
                            local evidence = self.irrigationManager:applyGainToSystemCoverage(sys, gain)
                            if evidence.wholeActLegacy then
                                legacyWholeAct = true
                            else
                                for fieldId, code in pairs(evidence.fields or {}) do
                                    local rank = (code == "ACCEPTED" and 3)
                                        or (code == "REFUSED" and 2) or 1
                                    if (mergedCodes[fieldId] or 0) < rank then
                                        mergedCodes[fieldId] = rank
                                    end
                                end
                            end
                        end
                    end
                end
            end
            if not legacyWholeAct then
                fieldSuppression = {}
                for fieldId in pairs(mergedCodes) do fieldSuppression[fieldId] = true end
            end
        end

        -- 2b. Activate/deactivate irrigation systems AFTER the finite planner has
        --     settled the served hours for this span, so a trip cannot double-count.
        self.irrigationManager:hourlyScheduleCheck()

        -- SCS-046: settle fitted-pivot fractional hours at the hour boundary.
        -- A fitted pivot accumulates continuous active game hours and settles
        -- water + cost here (and at any trip/Stop), so it never also runs through
        -- the legacy whole-hour gain or chargeHourlyCosts() pass.
        if self.irrigationManager.settleFittedSystem ~= nil then
            for _, sys in pairs(self.irrigationManager.systems) do
                if sys.rainKeyFitted == true and sys.isActive then
                    sys.activeGameHoursSinceSettle = (sys.activeGameHoursSinceSettle or 0) + hours
                    -- SCS-046 F200: each admitted hour settles through the one
                    -- continuous-interval path (water + cost), then the accumulator
                    -- is cleared by settleFittedSystem.
                    self.irrigationManager:settleFittedSystem(sys, "HOURLY")
                end
            end
        end

        -- SCS-018: when Time Guard is absent, the daily settle rides the
        -- fallback day-change hook (accepts the known skipped-day limitation).
        if self.soilSystem.checkDayFallback ~= nil then
            self.soilSystem:checkDayFallback()
        end

        -- 2c. Advance soil moisture simulation
        -- SCS-037 round 2: when SoilFertilizer's Water Record is reachable, the
        -- rain switch is reconstructed per skipped day rather than held at the
        -- last-known sky. nil (the case today) means round-1 behaviour exactly.
        -- One crop read per field for this tick (soil moisture and stress both read it).
        CropStressModifier.beginCropReadScope()
        self.soilSystem:hourlyUpdate(self.weatherIntegration, hours,
            self:getSkipRainHours(hours), false, fieldSuppression)

        -- 3. Apply RWE world-event stress multiplier (no-op when RWE not loaded)
        if self.rweManager then
            local activeEvent = self.rweManager.EVENT_STATE and self.rweManager.EVENT_STATE.activeEvent
            self.stressModifier:setRWEMultiplier(CropStressManager.RWE_STRESS_MULTIPLIERS[activeEvent] or 1.0)
        end

        -- 4. Accumulate crop stress where moisture is critical
        self.stressModifier:hourlyUpdate(hours)
        CropStressModifier.endCropReadScope()

        -- SCS-023 v2.3 (SDS 5.3/7): when the finite plan is present, finance
        -- debits its FROZEN financeRows exactly once; a nil plan (non-finite
        -- mode) preserves the pre-feature isActive * hours fallback.
        self.financeIntegration:chargeHourlyCosts(hours, finitePlan)

        -- Push updated moisture/stress to all connected clients.
        self:pushMoistureToClients()
    end

    -- Consultant alert evaluation runs everywhere (reads synced field data)
    self.consultant:hourlyEvaluate()

    if self.debugMode then
        local seasonName = WeatherIntegration.SEASON_NAMES[self.weatherIntegration:getCurrentSeason()]
            or tostring(self.weatherIntegration:getCurrentSeason())
        csLog(string.format(
            "Hourly tick complete (%dh). Season=%s Temp=%.1f Rain=%s",
            hours,
            seasonName,
            self.weatherIntegration:getCurrentTemp(),
            tostring(self.weatherIntegration.isRaining)
        ))
    end
end

-- ============================================================
-- SCS-037 ROUND 2: THE RAIN SWITCH ACROSS A SKIP
--
-- Round 1 holds the sky at its last-known state for the whole span, so a skip
-- that ends in rain charges the field rain for every skipped hour and a skip that
-- ends dry charges none. SoilFertilizer's Water Record (SF-49) already freezes ONE
-- VERDICT PER DAY, did water arrive, from any source, which is exactly the
-- switch needed to reconstruct those hours instead of guessing them.
--
-- LIVE since 2026-08-10. The delegate `getWaterDaysInLast(days, throughDay)` is
-- published on `g_currentMission.soilFertilityManager`, so we bind to a METHOD ON
-- THE MANAGER and nothing else, per SoilFertilizer's own cross-boundary rule (its
-- `getCellGrowthInfo` / `getFieldGrowthSummary` delegates, 2026-08-09), so a
-- refactor there cannot rename this read out from under us. Before the delegate
-- existed we probed for it and took round-1 behaviour; the nil paths in
-- `getSkipRainHours` below are kept because they are still the honest answer
-- when the record is absent or the ground_material gate is closed.
--
-- Temperature and humidity stay last-known sky either way; only the rain switch
-- is reconstructable, because only the rain switch is recorded.
-- ============================================================

--- Rain-bearing hours within a catch-up span, or nil when unknowable.
--- nil is the normal answer and means "use `hours`", i.e. round-1 behaviour.
---@param hours number  the elapsed span this tick covers
---@return number|nil rainHours
function CropStressManager:getSkipRainHours(hours)
    -- A single hour has nothing to reconstruct: the sky IS current.
    if hours == nil or hours <= 1 then return nil end

    local sfm = g_currentMission ~= nil and g_currentMission.soilFertilityManager
    if sfm == nil or type(sfm.getWaterDaysInLast) ~= "function" then return nil end

    local env = g_currentMission.environment
    local throughDay = env ~= nil and (env.currentMonotonicDay or env.currentDay) or nil
    if throughDay == nil then return nil end

    -- Ceil: a span of 30 hours touches two calendar days, both of which have a verdict.
    local days = math.ceil(hours / 24)

    local ok, wet, known = pcall(function() return sfm:getWaterDaysInLast(days, throughDay) end)
    if not ok or type(wet) ~= "number" or type(known) ~= "number" or known <= 0 then
        return nil
    end

    -- Scale the span by the fraction of KNOWN days that brought water. Days the
    -- record does not reach back to are not counted as dry : they are not counted
    -- at all, which is why the divisor is `known` and not `days`.
    return hours * (wet / known)
end

-- ============================================================
-- DRAW (called from FSBaseMission.draw hook)
-- ============================================================
function CropStressManager:draw()
    if not self.isInitialized then return end
    -- Settings panel draws regardless of mod enabled state (user needs to be able to re-enable)
    if self.settingsPanel ~= nil then
        self.settingsPanel:draw()
    end
    if not self.settings.enabled then return end
    self.hudOverlay:draw()
end

-- ============================================================
-- SAVE / LOAD
-- ============================================================
--- #255: the save hook. FS25 1.25.1.0 passes no XML file, so the state goes to
--- the mod's own file in the folder the game saves into (missionInfo's
--- savegameDirectory). This runs at every save, with or without StateLedger, so
--- removing the ledger loses nothing. A career XML handle, if an engine passes
--- one, still gets the careerSavegame.cropStress copy. Server only: the save is
--- the host's.
function CropStressManager:saveToXMLFile(xmlFile, missionInfo)
    if not self.isInitialized then return end
    if g_server == nil then return end
    local mi = missionInfo
    if mi == nil and g_currentMission ~= nil then mi = g_currentMission.missionInfo end
    self.saveLoad:saveOwnFile(mi ~= nil and mi.savegameDirectory or nil)
    if xmlFile ~= nil then
        self.saveLoad:saveToXMLFile(xmlFile)
    end
end

function CropStressManager:loadFromXMLFile()
    if not self.isInitialized then return end
    -- SCS-039 SDS 3.7/3.8: own XML and the StateLedger mirror are BOTH candidate
    -- suppliers of the same logical envelope; neither wins merely because its
    -- service exists. Each surface stages its snapshot once (non-water state
    -- applies on arrival as before; the ledger stages last so it keeps its
    -- precedence for that state), then the barrier runs if everything else is
    -- ready. Calling this again is idempotent: the stage is read once.
    -- #255: the XML copy is the own file (cropStressData.xml) when it exists;
    -- without it, the career XML path as before. Server only for the own file
    -- (the save is the host's), and only for a loaded savegame: a new career
    -- (missionInfo.isValid false, the engine's own new-savegame test) never
    -- reads a file another career left in the slot folder. The StateLedger
    -- step below is not changed.
    local restore = self:_restoreState()
    if not restore.compactReady then
        local ownLoaded = false
        local mi = g_currentMission ~= nil and g_currentMission.missionInfo or nil
        if g_server ~= nil and mi ~= nil and mi.isValid ~= false then
            ownLoaded = self.saveLoad:loadOwnFile(mi.savegameDirectory)
        end
        if not ownLoaded then
            self.saveLoad:loadFromXMLFile()
        end
        if CropStressStateLedgerBridge ~= nil and CropStressStateLedgerBridge.hasLedgerState() then
            CropStressStateLedgerBridge.applyState(self)
        end
        restore.compactReady = true
    end
    self:tryRestoreMissionWater()
end

-- ============================================================
-- SCS-039 SDS 3.7/3.8 + SCS-041 SDS 5.1/5.13: MISSION WATER SAVE CUT AND THE
-- ONE RESTORE BARRIER.
-- ============================================================

function CropStressManager:_restoreState()
    if self._restore == nil then
        self._restore = {
            compactReady = false, fieldsReady = false, mapReady = false,
            settingsLoaded = false, absorptionFrozen = false,
            applied = false, ready = false, result = nil,
        }
    end
    return self._restore
end

--- Settings are loaded and applied by the Mission00.onStartMission hook; that
--- hook declares the fact here (defaults count as loaded when no file exists).
function CropStressManager:markSettingsLoaded()
    local restore = self:_restoreState()
    restore.settingsLoaded = true
    self:tryRestoreMissionWater()
end

--- The shared restore-applied / controlled-water readiness fact. Sector update,
--- scheduled irrigation and Irrigate Now refuse simulation work until true.
function CropStressManager:isMissionWaterReady()
    return self._restore ~= nil and self._restore.ready == true
end

--- THE ONE RESTORE BARRIER. Runs once, only after compact candidates have been
--- read or declared absent, fields are enumerated and keyed, the native provider
--- decision is made, persisted settings are loaded and the absorption
--- configuration is frozen. Every arrival order converges here. It selects one
--- coherent SCS-039 view, applies the chosen envelope with its permitted
--- PENDING_ONLY overlay and absorption leaf, seeds a fresh map once, then
--- enables SprayerIntegration, IrrigatorSectorIntegration and the water routes.
--- An apply that found no enumerated field is not counted as complete.
---@return boolean applied this call
function CropStressManager:tryRestoreMissionWater()
    local restore = self:_restoreState()
    if restore.applied then return false end
    if not (restore.compactReady and restore.fieldsReady and restore.mapReady
            and restore.settingsLoaded and restore.absorptionFrozen) then
        return false
    end
    local soil = self.soilSystem
    if soil == nil or type(soil.getFieldCount) == "function" and soil:getFieldCount() == 0 then
        csLog("CropStressManager: restore barrier found no enumerated field; not counted as applied")
        return false
    end

    local sgDir = g_currentMission ~= nil and g_currentMission.missionInfo ~= nil
        and g_currentMission.missionInfo.savegameDirectory or nil
    local ctx = {
        nativeProbe = function(envelope)
            if type(soil.adoptNativeGeneration) ~= "function" then return false end
            return soil:adoptNativeGeneration(sgDir, envelope) == true
        end,
        -- RSF-F244: the legacy image import, called only from the barrier's
        -- legacy branch on a pre-generation load.
        legacyProbe = function()
            if type(soil.importLegacyNativeMap) ~= "function" then return false end
            return soil:importLegacyNativeMap(sgDir) == true
        end,
    }
    local result = nil
    if self.saveLoad ~= nil and type(self.saveLoad.restoreMissionWater) == "function" then
        result = self.saveLoad:restoreMissionWater(ctx)
    end
    restore.result = result
    restore.applied = true

    -- SCS-273 (decision A-8): a loaded save from before the millimetre model holds
    -- store values from the old drying, which mean nothing in mm. Reset them once,
    -- here (after the barrier applied them, before a fresh map seeds from them).
    self:resetOldWaterModel()

    -- Part D: the saved drought sums are in (or reset, or there were none):
    -- recompute each field's published stress from them, on the server only.
    if g_server ~= nil and self.stressModifier ~= nil and type(self.stressModifier.markSumsRestored) == "function" then
        self.stressModifier:markSumsRestored()
    end

    -- SCS-039: a FRESH native map seeds once from the fallback store so the
    -- overlay is not blank until the first write. A map restored from its own
    -- generation image is skipped: it is already the per-pixel truth.
    if type(soil.seedMapFromStore) == "function" then
        soil:seedMapFromStore()
    end

    -- Enable the routes exactly once, after the restore.
    if self.sprayerIntegration ~= nil and type(self.sprayerIntegration.initialize) == "function" then
        self.sprayerIntegration:initialize()
    end
    if self.irrigatorSectorIntegration ~= nil
       and type(self.irrigatorSectorIntegration.initialize) == "function" then
        self.irrigatorSectorIntegration:initialize()
    end
    restore.ready = true
    self:markMissionWaterDirty()
    csLog(string.format("CropStressManager: restore barrier applied (%s); water routes enabled",
        result ~= nil and tostring(result.mode) or "no handler"))
    return true
end

--- SCS-273 (decision A-8, spec part A section 6): the one-time reset of a save
--- from before the millimetre model. Server only; a loaded savegame only
--- (missionInfo.isValid is not false: a new career has no old values; the loader tests it the same way); only when the loaded
--- save does not say waterModel="mm1". Each field's water goes to the current
--- season's start value (cells and pending stores with it), the absorption
--- window rows are cleared (they hold old-unit amounts), and the saved crop
--- stress goes to 0 (stress built on the old store means nothing on the new one).
--- Returns true when it reset.
function CropStressManager:resetOldWaterModel()
    if g_server == nil then return false end
    local mi = g_currentMission ~= nil and g_currentMission.missionInfo or nil
    if mi == nil or mi.isValid == false then return false end
    if self.saveLoad ~= nil and type(self.saveLoad.getLoadedWaterModel) == "function"
       and self.saveLoad:getLoadedWaterModel() == SaveLoadHandler.WATER_MODEL then
        return false
    end
    local soil = self.soilSystem
    if soil == nil or type(soil.fieldData) ~= "table" then return false end
    local env = g_currentMission.environment
    local season = env ~= nil and env.currentSeason or 0
    if type(season) == "number" and season >= 1 and season <= 4 then season = season - 1 end
    local start = SoilMoistureSystem.SEASON_START_MOISTURE[season] or 0.50
    local count, unpainted = 0, 0
    local mapOn = type(soil.mapActive) == "function" and soil:mapActive()
    for fieldId, d in pairs(soil.fieldData) do
        if type(d.cells) == "table" then
            for _, row in pairs(d.cells) do
                for _, cell in pairs(row) do cell.moisture = start end
            end
            d.cellSum = start * (d.cellCount or 0)
        end
        -- #282: the ground with no cell holds an old-unit value too.
        if (d.cellCount or 0) > 0 then d.background = start else d.background = nil end
        if mapOn then
            -- A map restored from its own image keeps its old pixels (the seed skips
            -- it), so the reset paints each field's outline too.
            if soil:_writeFieldMoisture(fieldId, start) == nil then
                unpainted = unpainted + 1
                -- Retried each hour until the outline is complete (hourlyUpdate).
                soil._pendingRepaint = soil._pendingRepaint or {}
                soil._pendingRepaint[fieldId] = start
            end
        end
        soil:_markAggregateCurrent(d, start)
        d.mapPending, d.mapPendingAbove, d.mapDrainCarry = 0, nil, nil
        -- SCS-274: the lower layer restarts by part B's rule at the first hour.
        d.lowerMm, d.evapDepl, d.bandPending, d.etcRing = nil, 0, nil, nil
        count = count + 1
    end
    if unpainted > 0 then
        csLog(string.format("CropStressManager: %d fields could not be repainted at the reset (no complete outline yet); each is tried again every hour", unpainted))
    end
    soil._mapWaterPending = {}
    -- Part C: the snow pack and frost index restart with the water.
    if self.winterWater ~= nil then self.winterWater:reset() end
    soil.frozenRunoff = {}
    if type(soil._absorption) == "table" then soil._absorption.cells = {} end
    if self.stressModifier ~= nil and type(self.stressModifier.fieldStress) == "table" then
        local sm = self.stressModifier
        local ids = {}
        for fieldId in pairs(sm.fieldStress) do ids[fieldId] = true end
        -- Part D: the drought sums and the forced flags go with the stress.
        for _, t in ipairs({ sm.sumTp or {}, sm.sumD or {}, sm.forced or {} }) do
            for fieldId in pairs(t) do ids[fieldId] = true end
        end
        for fieldId in pairs(ids) do
            if type(sm.clearDrought) == "function" then
                sm:clearDrought(fieldId)
            else
                sm.fieldStress[fieldId] = 0
            end
        end
    end
    csLog(string.format("CropStressManager: save from the old water model: %d fields reset once to the "
        .. "season start (%.0f%%), saved crop stress cleared", count, start * 100))
    return true
end

--- SCS-041 SDS 5.13: every envelope-affecting mutation marks the cut dirty.
function CropStressManager:markMissionWaterDirty()
    local cut = self._waterSaveCut
    if cut == nil then
        cut = { view = nil, dirty = true }
        self._waterSaveCut = cut
    end
    cut.dirty = true
end

--- THE SOLE CREATOR of a provider-envelope generation. Pump saveToXMLFile,
--- StateLedger serialization and the XML copy (#255) call it before reading their SCS
--- water state. A valid clean cached view is returned as the same object with no
--- settlement, packing, native write or generation advance. While dirty: settle
--- every fitted group once for the save act, then the handler refreshes
--- aggregates, packs both pending stores and the absorption leaf, writes and
--- validates the native generation, commits one COMPLETE envelope and caches it.
--- A failed dirty capture retains the prior valid pair, advances no generation
--- and remains dirty (the retained view, with any PENDING_ONLY row, is still
--- what the mirrors write). No save-cycle token, timer or nonce exists.
---@param reason string  "PUMP" | "STATELEDGER" | "OWN_FILE" | "CAREER_XML" | bench label
---@return table view
function CropStressManager:ensureMissionWaterSaveCut(reason)
    local cut = self._waterSaveCut
    if cut == nil then
        cut = { view = nil, dirty = true }
        self._waterSaveCut = cut
    end
    if cut.view ~= nil and cut.dirty ~= true then
        return cut.view
    end

    -- Settle fitted groups for the save act: those footprint writes pass
    -- through the SCS-041 boundary via applyWaterAtCell inside settleFittedSystem.
    local irr = self.irrigationManager
    if irr ~= nil and type(irr.settleFittedSystem) == "function" and type(irr.systems) == "table" then
        for _, sys in pairs(irr.systems) do
            if sys.rainKeyFitted == true and (sys.activeGameHoursSinceSettle or 0) > 0 then
                irr:settleFittedSystem(sys, "SAVE")
            end
        end
    end

    local view, outcome = nil, "FAILED"
    if self.saveLoad ~= nil and type(self.saveLoad.performMissionWaterSaveCut) == "function" then
        view, outcome = self.saveLoad:performMissionWaterSaveCut(reason)
    end
    cut.view = view
    cut.dirty = (outcome ~= "COMPLETE")
    cut.lastOutcome = outcome
    cut.lastReason = reason
    return view
end

-- ============================================================
-- MULTIPLAYER
-- ============================================================
function CropStressManager:sendInitialClientState(connection)
    if not self.isInitialized then return end
    if g_server == nil then return end  -- only server sends

    -- 1. Push settings so the client stays in sync with host configuration
    CropStressSettingsSyncEvent.sendAllToConnection(connection)

    -- 2. Push full field moisture + stress snapshot so the client HUD is
    --    populated immediately on join rather than showing an empty screen
    --    (RSF-F245 item 6: refreshed first; an unavailable field's row is left out)
    if type(self.soilSystem.refreshForPublication) == "function" then
        self.soilSystem:refreshForPublication()
    end
    local moistureEvent = CropStressMoistureInitEvent.new(
        self.soilSystem.fieldData,
        self.stressModifier.fieldStress,
        self.stressModifier.heatStress,
        self.stressModifier.frostStress
    )
    connection:sendEvent(moistureEvent)

    -- 3. SCS-039: queue the 2m map for this client. The snapshot above already
    --    gave them every field SCALAR, so their HUD is correct immediately; the
    --    map rows fill in the sub-field detail behind it, a few per frame. A
    --    client that disconnects mid-walk simply stops receiving rows.
    if self.soilSystem.queueMapSync ~= nil then
        self.soilSystem:queueMapSync(connection)
    end

    -- Part C: the map's winter state (clients never compute it).
    if self.winterWater ~= nil and CropStressWinterStateEvent ~= nil then
        connection:sendEvent(self.winterWater:newStateEvent())
    end

    -- SCS-046 A / SDS 8: push this connection's farm's COMPLETE private
    -- irrigation snapshot so a pure client's _clientFarmCurrent becomes current.
    if self.irrigationManager ~= nil and self.irrigationManager.sendFarmPrivateState ~= nil then
        self.irrigationManager:sendFarmPrivateState(connection)
    end

    local fieldCount = 0
    for _ in pairs(self.soilSystem.fieldData) do fieldCount = fieldCount + 1 end
    csLog(string.format("MP: sent settings + moisture snapshot (%d fields) to new client", fieldCount))
end

-- ============================================================
-- COMPANION READ API
-- The single, stable read path for a field's moisture / stress. External
-- companions (CropDisease, RandomWorldEvents, MarketDynamics, FarmTablet,
-- SoilFertilizer) and the bedrock bridges call these on g_cropStressManager
-- rather than reaching into the subsystems, so the internal wiring can change
-- without breaking readers. Mirrors SoilFertilizer's getFieldInfo read contract.
-- ============================================================

-- [MAINTENANCE row 269] The master switch. Off stops the hourly simulation (onHourlyTick returns
-- at its first line), so moisture, stress and the weather reads freeze with it
-- (WeatherIntegration:update runs only from that tick). While it is off, every getter below that
-- reports simulated or weather state answers nil, the answer a reader already takes as "SCS
-- absent", so no reader acts on frozen state. Not gated: the irrigation getters (irrigation stops
-- on the switch at its own gates in IrrigationManager) and getFieldSoilType (a fixed property of
-- the field). A manager with no settings table counts as on.
function CropStressManager:isSwitchedOff()
    return self.settings ~= nil and not self.settings.enabled
end

-- Moisture (0.0-1.0) for a field, or nil if the field is not tracked.
-- With a world position (fieldId, x, z) returns the per-cell moisture where a
-- cell exists, else the field aggregate (SCS-018 positional read; never nil).
function CropStressManager:getMoisture(fieldId, x, z)
    if self:isSwitchedOff() then return nil end   -- [MAINTENANCE row 269]
    if self.soilSystem == nil then return nil end
    return self.soilSystem:getMoisture(fieldId, x, z)
end

-- Stress (0.0-1.0) for a field; 0.0 if the field is not tracked. It is the
-- drought loss as a share of the cap (keep = 1 - stress x maxYieldLoss).
-- NOTE: this is a WATER-DROUGHT scalar ONLY. Part D builds it from the crop's
-- transpiration shortfall (part B's Ks) inside its drought window and folds NO
-- temperature term, so a well-irrigated field in a heatwave reports ~0.0.
-- Heat-driven consumers (SCS-010 market heat, SCS-013 livestock heat) must read
-- getTemperature/getEvaporativeDemand below, never getStress, for heat.
function CropStressManager:getStress(fieldId)
    if self:isSwitchedOff() then return nil end   -- [MAINTENANCE row 269]
    if self.stressModifier == nil then return 0.0 end
    return self.stressModifier:getStress(fieldId)
end

--- #294: whether the mod is putting drought stress on this field now, for the screens.
--- False when the mod is switched off (the master setting, as onHourlyTick), the field has
--- no current reading, the field is not mapped, or any gate of the stress path says no.
--- `moisture` is the reading the screen shows (a block passes each member's own).
--- Read only; the rule itself is CropStressModifier.droughtRuleActive.
---@return boolean
function CropStressManager:isFieldStressing(fieldId, moisture)
    if self:isSwitchedOff() then return false end
    if self.stressModifier == nil or type(moisture) ~= "number" then return false end
    local data = self.soilSystem ~= nil and self.soilSystem.fieldData ~= nil and self.soilSystem.fieldData[fieldId] or nil
    if data ~= nil and data.aggregateState == "UNAVAILABLE" then return false end
    local field = self.fieldById ~= nil and self.fieldById[fieldId] or nil
    if field == nil then return false end
    return self.stressModifier:isStressingNow(field, fieldId, moisture) == true
end

-- #248: heat and frost stress (0.0-1.0), read-only, separate from getStress.
-- Each builds up only in its own growth-stage span, from getMeasuredTemp (a weather
-- reading, or the csSimulateHeat override after a real reading). nil while SCS is switched off, like getStress.
function CropStressManager:getHeatStress(fieldId)
    if self:isSwitchedOff() then return nil end
    if self.stressModifier == nil then return 0.0 end
    return self.stressModifier:getHeatStress(fieldId)
end

function CropStressManager:getFrostStress(fieldId)
    if self:isSwitchedOff() then return nil end
    if self.stressModifier == nil then return 0.0 end
    return self.stressModifier:getFrostStress(fieldId)
end

-- Yield KEEP-factor (0.0-1.0) that our harvest hook actually applies to a field's
-- grain: 1.0 = no reduction, 0.75 = a quarter of the crop lost to stress. #248: it
-- folds drought, heat and frost (CropStressModifier:getYieldKeepFactor).
-- This is the single number a cross-mod consumer needs to reason about SCS's share
-- of the final yield, and it is derived from the same stress + maxYieldLoss the
-- CropStressModifier harvest hook uses. Exception (#262): on a forage field mowed in parts,
-- fieldStress is the shown value of the parts that are ready to cut, while each cut is
-- charged the stress of the part it cuts (ForageLedger.beforeCut). So a cut there can
-- differ from this factor.
--
-- Promoted deliberately rather than leaving consumers to compute stress*maxLoss
-- themselves: that formula (and the RW stand-down below) must live in ONE place,
-- or a tuning change here silently desyncs every reader.
--
-- Returns 1.0 (neutral) when there is no stressModifier, or when RW mode is active
-- -- in RW mode our Cutter.processCutterArea reduction steps aside entirely and
-- FS25_RealisticWeather owns the yield penalty, so SCS contributes nothing to fold.
--- `droughtStress` (optional, 0..1): the stress of the part of a forage field mowed in parts
--- that a mower cut takes (#262); consumers pass the field only.
function CropStressManager:getYieldKeepFactor(fieldId, droughtStress)
    if self:isSwitchedOff() then return nil end   -- [MAINTENANCE row 269]
    local sm = self.stressModifier
    if sm == nil then return 1.0 end
    if sm.rwModeActive then return 1.0 end
    -- #248: drought x heat x frost, the same factor the harvest hook applies.
    return sm:getYieldKeepFactor(fieldId, droughtStress)
end

-- The drilling-window outlook over the next N in-game days. A THIN published
-- wrapper over WeatherIntegration's sky-reading (cloud coverage + current rain +
-- rain duration for days 1-2, season priors beyond). ALWAYS approximate: the
-- result carries `approximate = true` and every consumer must hedge.
function CropStressManager:getRainOutlook(daysAhead)
    if self:isSwitchedOff() then return nil end   -- [MAINTENANCE row 269]
    if self.weatherIntegration == nil or self.weatherIntegration.getRainOutlook == nil then
        return { likelihood = 0.5, approximate = true }
    end
    return self.weatherIntegration:getRainOutlook(daysAhead)
end

-- Soil class for a field: "sandy", "loamy" or "clay", or nil when the field is
-- not tracked or the class is not yet known on this peer.
--
-- NOTE: this value is DERIVED FROM THE FIELD ID, not measured from the terrain.
-- It is stable per field and across sessions and correlates with nothing a player
-- can see. A consumer needing real spatial soil truth must wait for the terrain
-- read (SoilMoistureSystem:detectSoilType step 2), not use this.
function CropStressManager:getFieldSoilType(fieldId)
    if self.soilSystem == nil or self.soilSystem.fieldData == nil then return nil end
    local record = self.soilSystem.fieldData[fieldId]
    if record == nil then return nil end
    return record.soilType
end

-- ── Irrigation & water (B3.2b) ──────────────────────────────
-- Irrigation-ops + economy consumers (SCS-006/007/008/009/011/012/015/016)
-- read irrigation state through these getters instead of reaching into
-- IrrigationManager, so the internal system model can change without breaking
-- them. All read-only and nil/neutral-safe, mirroring getMoisture.

-- Irrigation moisture-gain rate per in-game hour applied to a field by ALL
-- active systems combined (the irrigation contribution). 0.0 if not irrigated
-- or no manager. Compare with getMoisture(fieldId) (the total level) to reason
-- about irrigation-vs-natural water on a field.
function CropStressManager:getIrrigationRate(fieldId)
    if self.irrigationManager == nil then return 0.0 end
    return self.irrigationManager:getIrrigationRateForField(fieldId) or 0.0
end

-- True when at least one active irrigation system is watering the field.
function CropStressManager:isFieldIrrigated(fieldId)
    return self:getIrrigationRate(fieldId) > 0.0
end

-- Read-only snapshot list of registered irrigation systems. Each entry is a
-- COPY, never a live internal table:
--   { id, type, isActive,
--     coveredFields = { farmlandId, ... },  -- ARRAY, iterate with ipairs
--     schedule = { startHour, endHour, activeDays = {bool x7} } or nil,
--     flowRatePerHour, operationalCostPerHour }
-- Empty table if no systems / no manager. Mutating the result cannot affect the
-- live simulation, and the coveredFields ipairs-array contract is preserved.
-- SCS-023: when farmId is supplied, rows add ownerFarmId, waterSourceId and the
-- derived stopReason (dry_source / no_source). The no-argument form keeps the
-- exact old field shape for older FarmTablet versions.
function CropStressManager:getIrrigationSystems(farmId)
    local irrMgr = self.irrigationManager
    if irrMgr == nil or irrMgr.systems == nil then return {} end
    -- SCS-023 v2.3 (SDS 8): the farm-scoped public surface. A positive valid
    -- farm is current immediately on the server/listen host; a pure client
    -- returns nil until that farm's complete private snapshot applied. An
    -- invalid, spectator or not-yet-current farm returns nil. farmId nil keeps
    -- the exact legacy all-public field shape for older FarmTablet versions.
    if farmId ~= nil then
        if type(farmId) ~= "number" or farmId <= 0 then return nil end
        if g_server ~= nil then
            if irrMgr.getIrrigationSystemsRows ~= nil then
                return irrMgr:getIrrigationSystemsRows(farmId)
            end
            return nil
        end
        if irrMgr._clientFarmCurrent ~= nil and irrMgr._clientFarmCurrent[farmId] == true
           and irrMgr.getCachedFarmSystems ~= nil then
            return irrMgr:getCachedFarmSystems(farmId)
        end
        return nil
    end
    -- Legacy no-arg public copy: route through the single row builder so the
    -- public list and the farm-scoped private snapshot can never drift again.
    -- includePrivate = false keeps the all-public field shape older FarmTablet
    -- versions expect (no ownerFarmId / waterSourceId / stopReason).
    local out = {}
    for _, sys in pairs(irrMgr.systems) do
        out[#out + 1] = irrMgr:copyIrrigationSystemRow(sys, false)
    end
    return out
end

-- SCS-023 v2.3 (SDS 8): read-only farm-filtered water-source rows
-- (waterCapacity / isUnlimited / connectedSystemIds, with legacy aliases).
-- Copy-only. Server is current immediately for a positive valid farm; a pure
-- client returns nil until that farm's complete private snapshot applied.
function CropStressManager:getIrrigationWaterSources(farmId)
    local irrMgr = self.irrigationManager
    if irrMgr == nil or irrMgr.getIrrigationWaterSources == nil then return {} end
    if farmId ~= nil and (type(farmId) ~= "number" or farmId <= 0) then return nil end
    if g_server ~= nil or farmId == nil then
        return irrMgr:getIrrigationWaterSources(farmId)
    end
    if irrMgr._clientFarmCurrent ~= nil and irrMgr._clientFarmCurrent[farmId] == true
       and irrMgr.getCachedFarmSources ~= nil then
        return irrMgr:getCachedFarmSources(farmId)
    end
    return nil
end

-- Irrigation schedule covering a field: a COPY of
-- {startHour, endHour, activeDays} from the first ACTIVE scheduled system whose
-- coveredFields include the field, or nil when no active scheduled system covers it.
-- An idle system answers nil here (a read contract the facade tests pin), so a
-- screen that must show the standing window of an idle pivot reads the system's own
-- schedule instead; the Esc field row and PIVOT card do.
function CropStressManager:getIrrigationSchedule(fieldId)
    local irrMgr = self.irrigationManager
    if irrMgr == nil or irrMgr.systems == nil then return nil end
    for _, sys in pairs(irrMgr.systems) do
        -- An INACTIVE system never reports an active schedule (facade contract).
        if sys.isActive and sys.coveredFields ~= nil and sys.schedule ~= nil then
            for _, fid in ipairs(sys.coveredFields) do
                if fid == fieldId then
                    local days = {}
                    if sys.schedule.activeDays ~= nil then
                        for i = 1, #sys.schedule.activeDays do days[i] = sys.schedule.activeDays[i] end
                    end
                    return {
                        startHour  = sys.schedule.startHour,
                        endHour    = sys.schedule.endHour,
                        activeDays = days,
                    }
                end
            end
        end
    end
    return nil
end

-- Field polygon in world space for coverage / area math: returns vx, vz, n
-- (arrays of vertex world coords + count), or nil when unavailable. Promotes
-- IrrigationManager:getFieldPolygonWorld : the real field polygon, never a
-- label-point box.
function CropStressManager:getFieldPolygonWorld(field)
    if self.irrigationManager == nil then return nil end
    return self.irrigationManager:getFieldPolygonWorld(field)
end

-- ── Advisory / alert hint (B3.2b) ───────────────────────────
-- Short localised critical-stress hint (e.g. an AutoDrive water-hauling
-- suggestion), or nil when no advisory applies. Read-only.
function CropStressManager:getCriticalAlertHint()
    if self:isSwitchedOff() then return nil end   -- [MAINTENANCE row 269]
    if self.autoDriveIntegration == nil then return nil end
    return self.autoDriveIntegration:getCriticalAlertHint()
end

-- ── Heat / drought (B3.2b, SCS-010 / SCS-013) ───────────────
-- getStress does NOT fold heat (see its note above), so heat consumers read
-- these instead. Both promote existing WeatherIntegration reads : no new heat
-- mechanic is introduced; they are map-wide signals, not per-field.

-- Current ambient temperature in °C (weather-driven). Neutral 15.0 without
-- weather data.
function CropStressManager:getTemperature()
    if self:isSwitchedOff() then return nil end   -- [MAINTENANCE row 269]
    if self.weatherIntegration == nil then return 15.0 end
    return self.weatherIntegration:getCurrentTemp() or 15.0
end

-- Evaporative demand: today's reference evapotranspiration (FAO-56 Hargreaves on
-- the live day window, a whole day of sun) relative to a clear midsummer day on
-- the base maps (4.63 mm = 1.0); about 0.1 in winter, 1.0-1.5 in a summer heat
-- spell; x 0.1 while raining. The map-wide heat/drought pressure signal for
-- SCS-010/013 to compose their own response from. Neutral 1.0 without weather
-- data. SCS-273: it no longer scales the water (the water uses mm directly).
function CropStressManager:getEvaporativeDemand()
    if self:isSwitchedOff() then return nil end   -- [MAINTENANCE row 269]
    local wi = self.weatherIntegration
    if wi == nil or type(wi.getReferenceEtDayMm) ~= "function" then return 1.0 end
    local day = wi:getReferenceEtDayMm()
    if type(day) ~= "number" then return 1.0 end
    if wi.isRaining then day = day * WaterBalance.RAIN_HOUR_ET_FACTOR end
    return day / WaterBalance.DEMAND_REFERENCE_MM_PER_DAY
end

--- SCS-273 (spec part A, section 8): a field's water in mm. Returns
--- { mm, tawMm, aboveFcMm, fieldCapacity = 0.8 } or nil when the field has no
--- current value. With a position, the cell or pixel there.
function CropStressManager:getFieldWater(fieldId, x, z)
    if self:isSwitchedOff() then return nil end
    if self.soilSystem == nil then return nil end
    local v = self.soilSystem:getMoisture(fieldId, x, z)
    if type(v) ~= "number" then return nil end
    local d = self.soilSystem.fieldData[fieldId]
    local soil = WaterBalance.soil(d ~= nil and d.soilType or nil)
    local mm = WaterBalance.valueToMm(v, soil)
    -- SCS-274 (part B, section 8): the lower layer and the root zone. The root
    -- zone is the top layer plus, for a deep-rooted crop, the lower layer. With a
    -- position, the top layer is the cell or pixel there and the lower layer is
    -- the field's. lowerMm, ks and stressPoint are nil before the field's first
    -- part B hour (stressPoint is also nil when no top value stresses the crop).
    local lowerMm = (d ~= nil and type(d.lowerMm) == "number") and d.lowerMm or nil
    local lowerTawMm = WaterBalance.lowerTawMm(soil)
    local deep = d ~= nil and d.rootDeep == true
    return { mm = mm, tawMm = soil.tawMm, aboveFcMm = soil.aboveFcMm,
             fieldCapacity = WaterBalance.FC_VALUE,
             lowerMm = lowerMm, lowerTawMm = lowerTawMm, rootDeep = deep,
             rootZoneMm = math.min(mm, soil.tawMm) + ((deep and lowerMm) or 0),
             rootZoneTawMm = soil.tawMm + (deep and lowerTawMm or 0),
             ks = self:getKs(fieldId), stressPoint = self:getStressPoint(fieldId) }
end

--- SCS-274 (part B, section 8): the field's water stress coefficient Ks from its
--- last part B hour, 0..1 (1 = the crop transpires at its full rate). nil before
--- the field's first part B hour, for an unknown field, or while switched off.
function CropStressManager:getKs(fieldId)
    if self:isSwitchedOff() then return nil end
    local d = self.soilSystem ~= nil and self.soilSystem.fieldData[fieldId] or nil
    if d == nil or type(d.lastKs) ~= "number" then return nil end
    return d.lastKs
end

--- SCS-274 (part B, section 8): the top-layer value (0..1, the published scale)
--- below which the crop's transpiration falls (Ks < 1). For a deep-rooted crop it
--- moves with the lower layer. nil when no top value stresses the crop, before
--- the field's first part B hour, for an unknown field, or while switched off.
function CropStressManager:getStressPoint(fieldId)
    if self:isSwitchedOff() then return nil end
    local d = self.soilSystem ~= nil and self.soilSystem.fieldData[fieldId] or nil
    if d == nil or type(d.stressPoint) ~= "number" then return nil end
    return d.stressPoint
end

-- True when SCS is charging irrigation operating costs (the player has not disabled
-- them). Mirrors FinanceIntegration's own gate: enabled unless costsEnabled is
-- explicitly false. Lets a cost-mirroring consumer (e.g. TaxMod's irrigation expense
-- line) avoid reporting a charge the player is not actually paying. Neutral true when
-- no irrigation manager is present (no systems means nothing is charged anyway).
function CropStressManager:getIrrigationCostsEnabled()
    if self.irrigationManager == nil then return true end
    return self.irrigationManager.costsEnabled ~= false
end

-- ============================================================
-- OPTIONAL MOD DETECTION
-- ============================================================
function CropStressManager:detectOptionalMods()
    -- Cross-mod globals MUST be read via getfenv(0)["name"]. FS25 mod sandboxing
    -- means plain global access (e.g. g_NPCSystem) only sees our own mod environment.
    -- Other mods export globals via getfenv(0)["x"] = val (game shared env), so we
    -- must read them the same way. Confirmed: NPCFavor/NPCAI.lua uses getfenv(0)["g_NPCSystem"].
    -- NPCFavor detection: getfenv(0) is per-mod scoped in FS25 : NOT shared between mods.
    -- NPCFavor bridges its system via mission.npcFavorSystem (set in Mission00.load hook).
    -- g_currentMission == mission at this point (loadMission00Finished).
    if g_currentMission ~= nil and g_currentMission.npcFavorSystem ~= nil then
        csLog("FS25_NPCFavor detected : enabling NPC integration")
        self.npcIntegration.npcFavorActive = true
        -- Also enable NPCFavor mode on the consultant so alerts route through Alex Chen
        self.consultant:enableNPCFavorMode()
    end

    -- UsedPlus detection: primary path is g_currentMission.usedPlusAPI (set in UP v2.15.4.96+
    -- onStartMission : the only reliable cross-mod path in FS25's sandboxed environment).
    -- Bare UsedPlusAPI / g_usedPlusManager globals are kept as fallbacks for older versions.
    --
    -- F154: THE FINANCE ARM IS GONE. FinanceIntegration no longer reads UsedPlus at
    -- all, so arming it here would be detecting a mod that nothing reads.
    --
    -- THE DETECTION ITSELF SURVIVES ONLY BECAUSE THE MARKETPLACE STILL CONSUMES IT.
    -- The F154 fix doc names FinanceIntegration as this site's only consumer; it is
    -- not, and UsedEquipmentMarketplace is a second one that the doc does not
    -- otherwise scope. Retiring a whole listings feature is a wider decision than
    -- retiring a dead wear probe, so it is reported rather than taken here. If that
    -- decision lands as "retire", this whole block goes with it.
    local upApi = (g_currentMission and g_currentMission.usedPlusAPI) or UsedPlusAPI or g_usedPlusManager
    if upApi ~= nil then
        csLog("FS25_UsedPlus detected : enabling used-equipment marketplace")
        self.usedEquipmentMarketplace:enableUsedPlusMode()
    end

    -- FS25_SoilFertilizer (sibling mod by same author)
    -- Bridge: mission.soilFertilityManager is set by SoilFertilizer in its Mission00.load hook.
    -- g_SoilFertilityManager is per-mod scoped (getfenv(0)) and NOT cross-mod accessible.
    local sfm = g_currentMission and g_currentMission.soilFertilityManager
    if sfm ~= nil then
        csLog("FS25_SoilFertilizer detected : soil pH and organic matter will affect moisture simulation")
        self.soilFertilizerIntegration:enableSoilFertilizerMode()
    end

    -- CoursePlay FS25
    -- #283: Courseplay's g_Courseplay is a global of its own mod environment, nil here.
    -- g_modIsLoaded is shared by all mods.
    if g_modIsLoaded ~= nil and g_modIsLoaded["FS25_Courseplay"] then
        csLog("CoursePlay detected : CP vehicle activity will appear in stress alerts")
        self.coursePlayIntegration:enableCoursePlayMode()
    end

    -- AutoDrive FS25
    -- Global: AutoDrive (no g_ prefix : confirmed from AutoDrive.lua; FS22 used g_autoDrive)
    if AutoDrive ~= nil then
        csLog("AutoDrive detected : water destination hints will appear in critical alerts")
        self.autoDriveIntegration:enableAutoDriveMode()
    end

    -- FS25_RealisticWeather: WEATHER source only (temperature, rain) through
    -- WeatherIntegration. SCS-018 unwind: its moisture grid is neither read nor
    -- written; SCS owns its whole moisture simulation on every map. The wiring
    -- calls below are kept (no-op clears) so the detection stays truthful about
    -- weather without touching RW's moisture state.
    local rwMs = g_currentMission and g_currentMission.moistureSystem
    if rwMs ~= nil and type(rwMs.getValuesAtCoords) == "function" then
        csLog("FS25_RealisticWeather detected as WEATHER source; SCS moisture simulation stays ours (RW grid untouched)")
        self.soilSystem:setRWMoistureSystem(nil)
        self.stressModifier:setRWMode(false)
    end

    -- FS25_MoistureSystem (by Ozz) detection
    -- We check for the mod name and its likely global/manager.
    -- Both mods ship a moisture feature. We log our own binding only;
    -- this mod cannot read another mod's bindings.
    if g_modIsLoaded ~= nil and g_modIsLoaded["FS25_MoistureSystem"] then
        -- This states OUR OWN live binding and nothing about theirs. The previous
        -- wording asserted a specific conflicting chord on their behalf, which a
        -- mod cannot read, and which did not match our binding either before or
        -- after KEYBINDS-R220-20261006. No claim is made here about another author's
        -- keys or policy; the player is pointed at Controls to judge for himself.
        local ours = "the Toggle Moisture HUD action"
        if CsLiveKeyLabel ~= nil and CsLiveKeyLabel.get ~= nil then
            local c = CsLiveKeyLabel.get("CS_TOGGLE_HUD")
            if type(c) == "string" and c ~= "" then ours = c end
        end
        csLog("FS25_MoistureSystem (Ozz) detected. Both mods provide a moisture feature. Our Toggle Moisture HUD is bound to " .. ours .. ". If both respond to the same key on this save, rebind one under Options, Controls.")
        -- If it also provides a moisture system, we should ideally sync with it,
        -- but since we don't have its API yet, we at least warn the user.
    end

    -- FS25_RandomWorldEvents (via mission bridge set in RWE's Mission00.load hook)
    -- Field events (crop_yield_penalty, harvest_penalty, etc.) scale the stress rate multiplier.
    local rwe = g_currentMission and g_currentMission.randomWorldEvents
    if rwe ~= nil then
        csLog("FS25_RandomWorldEvents detected : field events will modulate stress accumulation rate")
        self.rweManager = rwe
    end
end

-- ============================================================
-- INPUT EVENT : CONSULTANT DIALOG
-- ============================================================
function CropStressManager:onOpenConsultantDialog()
    -- CsDialogLoader lazily loads the dialog on first call, then shows it.
    -- No data setter needed : CropConsultantDialog.onOpen() reads live data.
    CsDialogLoader.show("CropConsultantDialog")
end

-- ============================================================
-- INPUT EVENT : HUD TOGGLE
-- ============================================================
function CropStressManager:onToggleHUD()
    self.hudOverlay:toggle()
    -- Keep settings in sync so the next save/load persists the player's preference.
    if self.settings ~= nil then
        self.settings.hudVisible = self.hudOverlay.isVisible
    end
end

-- ============================================================
-- INPUT EVENT : SETTINGS PANEL TOGGLE
-- ============================================================
function CropStressManager:onToggleSettings()
    if self.settingsPanel ~= nil then
        self.settingsPanel:toggle()
    end
end

function CropStressManager:onOpenIrrigationDialog(systemId)
    local irrMgr = self.irrigationManager
    if irrMgr == nil then return end

    -- Cross-mod entry point. Callers in OTHER mods (e.g. a Reinke pivot reached
    -- via g_currentMission.cropStressManager) can pass their own system id so the
    -- dialog opens for THAT pivot. A bare CsDialogLoader global is only visible
    -- inside this mod's environment, so external mods must route through here.
    --
    -- Only the local farm's systems open (#299): before, an id the caller did not know
    -- fell back to the first system of ANY farm, so the hosting player could open and
    -- edit another farm's schedule. A known id of another farm's system opens nothing.
    -- With no id (the key) or an unknown id: the first system of the local farm, the
    -- lowest id, so it is the same one every time.
    local localFarm = self.getLocalFarmId()
    local firstId = nil
    local asked = systemId ~= nil and irrMgr.systems[systemId] or nil
    if asked ~= nil then
        if IrrigationManager.isOwnedByFarm(asked, localFarm) then firstId = systemId end
    else
        for id, system in pairs(irrMgr.systems) do
            if IrrigationManager.isOwnedByFarm(system, localFarm) then
                local a, b = tonumber(id), tonumber(firstId)
                if firstId == nil or (a ~= nil and b ~= nil and a < b)
                    or ((a == nil or b == nil) and tostring(id) < tostring(firstId)) then
                    firstId = id
                end
            end
        end
    end

    if firstId ~= nil then
        -- CsDialogLoader.show() calls setSystemId(firstId) BEFORE showDialog(),
        -- so onOpen() sees a valid systemId when it fires.
        CsDialogLoader.show("IrrigationScheduleDialog", "setSystemId", firstId)
    else
        if g_currentMission ~= nil then
            g_currentMission:showBlinkingWarning(
                (g_i18n ~= nil and g_i18n:getText("cs_no_irrigation_systems"))
                or "No irrigation systems registered.", 3000)
        end
    end
end

-- ============================================================
-- CLEANUP
-- ============================================================
function CropStressManager:delete()
    -- Unsubscribe all event bus listeners
    CropEventBus.listeners = {}

    -- Subsystem cleanup (reverse order of init)
    self.sprayerIntegration:delete()
    self.irrigatorSectorIntegration:delete()
    self.autoDriveIntegration:delete()
    self.coursePlayIntegration:delete()
    self.soilFertilizerIntegration:delete()
    self.usedEquipmentMarketplace:delete()
    self.financeIntegration:delete()
    self.npcIntegration:delete()
    self.consultant:delete()
    self.hudOverlay:delete()
    if self.moistureMapOverlay ~= nil then self.moistureMapOverlay:delete() end
    self.irrigationManager:delete()
    self.stressModifier:delete()
    if self.runoffSystem ~= nil then
        self.runoffSystem:delete()
        self.runoffSystem = nil
    end
    self.soilSystem:delete()
    self.weatherIntegration:delete()
    self.saveLoad:delete()

    if self.settingsPanel ~= nil then
        self.settingsPanel:delete()
    end

    self.isInitialized = false
    csLog("CropStressManager deleted")
end

-- ============================================================
-- DEBUG CONSOLE COMMANDS
-- ============================================================
function CropStressManager:consoleHelp()
    print("=== FS25_SeasonalCropStress Debug Commands ===")
    print("  csStatus               — Print system status overview")
    print("  csSetMoisture <id> <v> — Set field moisture (0.0-1.0)")
    print("  csSetLowerWater <id> <mm> - Set the lower-layer water (mm)")
    print("  csSetSnow <mm> - Set the map snow water (mm)")
    print("  csSetFrost <C-days> - Set the map frost index (frozen above 56)")
    print("  csForceStress <id>     : Force max stress on a field")
    print("  csSimulateHeat <days>  : Simulate heat wave for N in-game days")
    print("  csDebugLog             : Toggle verbose debug logging")
    print("  csConsultant           : Open the Crop Consultant dialog")
    print("==============================================")
end

function CropStressManager:consoleStatus()
    print("=== CropStress Status ===")
    print(string.format("  Initialized: %s", tostring(self.isInitialized)))
    print(string.format("  Debug mode:  %s", tostring(self.debugMode)))

    if self.weatherIntegration ~= nil then
        local seas = WeatherIntegration.SEASON_NAMES[self.weatherIntegration.currentSeason] or "?"
        -- [SCS-021] the sky line appends the honesty marker when humidity was
        -- defaulted (no real data); no log output on the fallback path.
        local humNote = ""
        if self.weatherIntegration.currentHumidityDefaulted then
            humNote = " (humidity defaulted)"
        end
        print(string.format("  Season: %s  Temp: %.1f°C  Raining: %s%s",
            seas, self.weatherIntegration.currentTemp,
            tostring(self.weatherIntegration.isRaining), humNote))
    end

    print(string.format("  Fields tracked: %d", self.soilSystem:getFieldCount()))

    -- Optional mod integration status
    print("  Optional integrations:")
    print(string.format("    NPCFavor:       %s", tostring(self.npcIntegration and self.npcIntegration.npcFavorActive or false)))
    -- F154: reports the marketplace, which is now UsedPlus's only consumer here.
    print(string.format("    UsedPlus:       %s", tostring(self.usedEquipmentMarketplace and self.usedEquipmentMarketplace.usedPlusActive or false)))
    print(string.format("    SoilFertilizer: %s", tostring(self.soilFertilizerIntegration and self.soilFertilizerIntegration.sfActive or false)))
    print(string.format("    CoursePlay:     %s (vehicles active: %d)",
        tostring(self.coursePlayIntegration and self.coursePlayIntegration.cpActive or false),
        self.coursePlayIntegration and self.coursePlayIntegration:getActiveVehicleCount() or 0))
    print(string.format("    AutoDrive:      %s (destinations: %d, water: %d)",
        tostring(self.autoDriveIntegration and self.autoDriveIntegration.adActive or false),
        self.autoDriveIntegration and self.autoDriveIntegration:getDestinationCount()      or 0,
        self.autoDriveIntegration and self.autoDriveIntegration:getWaterDestinationCount() or 0))

    -- Print top 5 driest fields
    local sorted = self.soilSystem:getFieldsSortedByMoisture()
    print("  Driest fields:")
    -- RSF-F245 item 6: no percent for a field with no current value; those sort
    -- last, so the top five numeric fields are printed.
    local printed = 0
    for i = 1, #sorted do
        if printed >= 5 then break end
        local f = sorted[i]
        if type(f.moisture) == "number" then
            -- [MAINTENANCE row 269] getStress answers nil while SCS is switched off.
            local stress = self:getStress(f.fieldId)
            print(string.format("    Field %d: %.1f%% moisture, stress %s",
                f.fieldId, f.moisture * 100, stress ~= nil and string.format("%.2f", stress) or "n/a (switched off)"))
            printed = printed + 1
        end
    end
end

--- SCS-039 THE FRAME-COST INSTRUMENT. The brief left in-game frame cost as its
--- one open measurement; this makes it readable rather than guessed at.
function CropStressManager:consoleMapStats()
    local soil = self.soilSystem
    if soil == nil or soil.getMapStats == nil then
        print("Moisture map: unavailable (soil system not ready)")
        return
    end
    local s = soil:getMapStats()
    print("=== Moisture value map (SCS-039) ===")
    if not s.active then
        print("  ACTIVE: no - the sparse-cell store is carrying moisture")
        print("  (engine incapable, release-gated off, or the map declined to load)")
        return
    end
    local m = s.map or {}
    print(string.format("  ACTIVE: yes   grain %.2f m/px   %dx%d   %s",
        m.grainMetres or 0, m.resolution or 0, m.resolution or 0,
        m.fromSave and "restored from savegame" or "fresh"))
    print(string.format("  one raw step = %.5f moisture (the quantisation floor)", m.unitsPerRaw or 0))
    print(string.format("  fields seeded onto the map: %d", s.seededFields or 0))
    print(string.format("  last daily settle: %s ms over %d fields / %d sampled blocks",
        tostring(s.settleMs or "n/a"), s.settleFields or 0, s.settleBlocks or 0))
    print(string.format("  MP rows sent: %d   deliveries pending: %d",
        s.syncRowsSent or 0, s.syncPending or 0))
    print(string.format("  engine paths: executeAdd=%s polygonOps=%s",
        tostring(m.executeAdd), tostring(m.polygonOps)))
end

function CropStressManager:consoleRelease()
    if not ReleaseGate then
        print("[CropStress] Release gate not loaded")
        return
    end
    local optIn = self.settings ~= nil and self.settings.experimentalSystems == true or nil
    print(ReleaseGate.status(optIn))
end

-- SCS-046: diagnostic read of one system's rain-key state. Compares both player
-- surfaces against the same shipped state (the UI brief's cross-check contract).
function CropStressManager:consoleRainKeyCheck(systemIdStr)
    local systemId = tonumber(systemIdStr)
    local irr = self.irrigationManager
    if irr == nil or irr.systems == nil then
        print("[CropStress] Irrigation manager not available")
        return
    end
    if systemId == nil then
        print("Usage: csRainKeyCheck <systemId>")
        print("Fitted systems:")
        local any = false
        for id, sys in pairs(irr.systems) do
            if sys.rainKeyFitted == true then
                print(string.format("  #%d", id))
                any = true
            end
        end
        if not any then print("  (none fitted)") end
        return
    end
    local sys = irr.systems[systemId]
    if sys == nil then
        print(string.format("System %d not found", systemId))
        return
    end
    local snap = irr:getRainKeySnapshot(sys)
    print(string.format("=== Rain-key #%d ===", systemId))
    print(string.format("  fitted=%s trip=%.1fmm accum=%.2fmm dry=%.0fmin",
        tostring(snap.rainKeyFitted), snap.rainKeyTripMm or 0,
        snap.rainKeyAccumulatedMm or 0, snap.rainKeyDryElapsedMinutes or 0))
    print(string.format("  weatherReadable=%s state=%s tripped=%s revision=%d",
        tostring(snap.weatherReadable), snap.rainKeyState,
        tostring(snap.rainKeyTripped), snap.stateRevision or 0))
    print(string.format("  activity=%s reason=%s nextWake=%s",
        snap.activityState, snap.pauseReason, snap.nextWakeKind))
    print(string.format("  ownerFarmId=%s", tostring(snap.ownerFarmId)))
end

-- SCS-023: diagnostic read of shipped finite-water state. Reports effective mode,
-- endpoint-sky posture, and source rows sorted by numeric source id. A zero-source
-- result is an explicit PASS (the brief's acceptance contract).
function CropStressManager:consoleWaterStatus(farmIdStr)
    local irr = self.irrigationManager
    if irr == nil then
        print("[CropStress] Irrigation manager not available")
        return
    end
    local farmId = farmIdStr and tonumber(farmIdStr)
    if farmId == nil then farmId = 0 end
    print("=== Finite irrigation water (SCS-023) ===")
    print(string.format("  effective mode: %s",
        irr:isFiniteWaterActive() and "FINITE" or "unlimited/inactive"))
    print("  inherited cap: 168 hours (unchanged)")
    local rain = nil
    if self.weatherIntegration ~= nil and self.weatherIntegration.getCurrentRainKey ~= nil then
        local readable, rainScale, isRaining = self.weatherIntegration:getCurrentRainKey()
        rain = { readable = readable, rainScale = rainScale, isRaining = isRaining }
    end
    if rain ~= nil then
        print(string.format("  endpoint sky: readable=%s rain=%.3f isRaining=%s",
            tostring(rain.readable), rain.rainScale or 0, tostring(rain.isRaining)))
    else
        print("  endpoint sky: unavailable")
    end
    local sources = irr:getIrrigationWaterSources(farmId)
    for _, s in ipairs(sources) do
        local isUnlimited = s.isUnlimited == true
        local capacity    = s.waterCapacity
        local remaining   = s.waterRemaining
        if s.capacity ~= nil and capacity == nil then capacity = s.capacity end
        if s.unlimited ~= nil and isUnlimited == false and s.unlimited == true then isUnlimited = true end
        if s.waterRemaining ~= nil and remaining == nil then remaining = s.waterRemaining end
        local connected = s.connectedSystemIds or s.connectedSystems or {}
        local rem = isUnlimited and "Unlimited"
            or string.format("%.1f / %.1f", remaining or 0, capacity or 0)
        print(string.format("  source %d farm=%s %s (%s) connected=[%s]",
            s.id, tostring(s.ownerFarmId), rem,
            s.hasWater and "wet" or "dry",
            table.concat(connected, ",")))
    end
    if #sources == 0 then print("  (zero sources: PASS)") end
    if farmId > 0 and irr.lastIrrigateNowResultByFarm ~= nil then
        local res = irr.lastIrrigateNowResultByFarm[farmId]
        if res ~= nil then
            print(string.format("  last Irrigate Now: %s accepted=%s served=%.3f targets=%d committed=%.3f rev=%d",
                tostring(res.resultCode), tostring(res.accepted),
                res.servedFraction or 0, res.acceptedTargetCount or 0,
                res.committedHours or 0, res.stateRevision or 0))
        end
    end
end

function CropStressManager:consoleSetMoisture(fieldIdStr, valueStr)
    local fieldId = tonumber(fieldIdStr)
    local value   = tonumber(valueStr)
    if fieldId == nil or value == nil then
        print("Usage: csSetMoisture <fieldId> <0.0-1.0>")
        return
    end
    value = math.max(0.0, math.min(1.0, value))
    if self.soilSystem:setMoisture(fieldId, value) then
        print(string.format("Field %d moisture set to %.1f%%", fieldId, value * 100))
    else
        print(string.format("Field %d not found in moisture data", fieldId))
    end
end

--- SCS-274 (debug): set a field's lower-layer water, plant-available mm
--- (0 to the layer's TAW). Debug command; the server value is the truth.
function CropStressManager:consoleSetLowerWater(fieldIdStr, mmStr)
    local fieldId = tonumber(fieldIdStr)
    local mm = tonumber(mmStr)
    if fieldId == nil or mm == nil then
        print("Usage: csSetLowerWater <fieldId> <mm>")
        return
    end
    local set = self.soilSystem ~= nil and self.soilSystem:setLowerWater(fieldId, mm) or nil
    if set ~= nil then
        print(string.format("Field %d lower-layer water set to %.1f mm", fieldId, set))
    else
        print(string.format("Field %d not found in moisture data", fieldId))
    end
end

--- Part C: the winter state a player may be shown, or nil (switched off, or a
--- client before the first winter-state event).
function CropStressManager:_shownWinter()
    local w = self.winterWater
    if w == nil or self.settings == nil or not self.settings.enabled then return nil end
    if g_server == nil and not w.netReceived then return nil end
    return w
end

--- Part C public getters (read-only, map-wide: one snow pack and one frozen
--- state for the whole map, the same for every field and every farm).
---
---   getSnowWater()   -> number|nil  mm of water in the snow pack, 0 or more
---   isGroundFrozen() -> boolean|nil true while the capped frost index is above
---                                   56 (LISFLOOD form, cap 57). While true, no
---                                   water enters any field (rain, melt and
---                                   every irrigation path run off) and soil
---                                   evaporation, transpiration and drainage
---                                   stop. false = open ground.
---   getFrostIndex()  -> number|nil  frost index in C-days, 0 to 57 (server only)
---
--- Each returns nil, never a guess, when Crop Stress cannot answer: the master
--- switch is off, the server has not run a live tick since the load, or a client
--- has not yet received the first winter-state event. A reader (Soil Fertilizer)
--- must then use its own rule. The value changes at most once per Crop Stress
--- tick (one game hour, or one span after a sleep or time skip). Callers reach
--- the manager as g_currentMission.cropStressManager.
function CropStressManager:_liveWinter()
    local w = self:_shownWinter()
    if w == nil or (g_server ~= nil and not w.live) then return nil end
    return w
end

function CropStressManager:getSnowWater()
    local w = self:_liveWinter()
    if w == nil then return nil end
    return w.snowWaterMm
end

function CropStressManager:isGroundFrozen()
    local w = self:_liveWinter()
    if w == nil then return nil end
    return w:isFrozen()
end

--- Server only: the index is not sent to clients.
function CropStressManager:getFrostIndex()
    local w = self:_liveWinter()
    if w == nil or g_server == nil then return nil end
    return w.frostIndex
end

--- The winter state as one PDA line, or nil when there is nothing to say.
function CropStressManager:getWinterStatusText()
    local lines = self:getWinterStatusLines()
    return lines ~= nil and table.concat(lines, "  -  ") or nil
end

--- The same facts one by one (the narrow HUD panel draws each on its own line).
function CropStressManager:getWinterStatusLines()
    local w = self:_shownWinter()
    if w == nil then return nil end
    local function tr(key, fallback)
        local t = g_i18n ~= nil and g_i18n:getText(key) or nil
        if type(t) ~= "string" or t == "" or t == key then return fallback end
        return t
    end
    local parts = {}
    if w:isCovered() then
        parts[#parts + 1] = string.format(tr("cs_winter_snow_water", "Snow water %d mm"),
            math.max(1, math.floor(w.snowWaterMm + 0.5)))
    end
    if w:isFrozen() then
        parts[#parts + 1] = tr("cs_winter_frozen", "Ground frozen: water runs off")
    elseif w.lastHourMeltMm > 1 then
        parts[#parts + 1] = tr("cs_winter_refilling", "Soil refilling from snow melt")
    end
    if #parts == 0 then return nil end
    return parts
end

function CropStressManager:consoleSetSnow(mmStr)
    local mm = tonumber(mmStr)
    local set = nil
    if g_server ~= nil and self.winterWater ~= nil and mm ~= nil then set = self.winterWater:setSnowWater(mm) end
    if set == nil then
        print("Usage (server): csSetSnow <mm of water>")
        return
    end
    self.winterWater:publish()
    print(string.format("Snow water set to %.1f mm", set))
end

function CropStressManager:consoleSetFrost(indexStr)
    local index = tonumber(indexStr)
    local set = nil
    if g_server ~= nil and self.winterWater ~= nil and index ~= nil then set = self.winterWater:setFrostIndex(index) end
    if set == nil then
        print("Usage (server): csSetFrost <C-days, 0-57; frozen above 56>")
        return
    end
    self.winterWater:publish()
    print(string.format("Frost index set to %.1f (%s)", set, self.winterWater:isFrozen() and "frozen" or "not frozen"))
end

function CropStressManager:consoleForceStress(fieldIdStr)
    local fieldId = tonumber(fieldIdStr)
    if fieldId == nil then
        print("Usage: csForceStress <fieldId>")
        return
    end
    -- Part D: a forced flag holds the loss at the cap until the field's next reset
    -- (sowing, regrowth, no crop); writing fieldStress alone would be diluted by
    -- the next drought hour. Server only: the sums live there.
    if not self.stressModifier:forceStress(fieldId) then
        print("csForceStress runs on the server only")
        return
    end
    self:pushMoistureToClients()
    if not self.stressModifier:showsLoss(fieldId) then
        -- #263 with part D : the flag holds, but land with no owning farm
        -- shows no loss and takes no cut until a farm owns it.
        print(string.format("Field %d forced to the maximum loss until its next sowing, regrowth or no crop; "
            .. "it has no owning farm, so it shows 0 and takes no cut until a farm owns it", fieldId))
        return
    end
    print(string.format("Field %d stress forced to maximum (1.0) until its next sowing, regrowth or no crop", fieldId))
end

--- Push updated moisture/stress to all connected clients (server). When the
--- NetworkSync bridge is active the whole field map batches through its 1Hz tick
--- (markFieldDirty); otherwise broadcast the moisture event directly. Shared by
--- the hourly act and the heat simulation.
function CropStressManager:pushMoistureToClients()
    if g_server == nil then return end
    if CropStressNetworkSyncBridge ~= nil and CropStressNetworkSyncBridge.active then
        CropStressNetworkSyncBridge.markFieldDirty()
    else
        -- RSF-F245 item 6: refresh before a client snapshot reads the slots.
        self.soilSystem:refreshForPublication()
        g_server:broadcastEvent(CropStressMoistureInitEvent.new(
            self.soilSystem.fieldData,
            self.stressModifier.fieldStress,
            self.stressModifier.heatStress,
            self.stressModifier.frostStress
        ), false)
        -- SCS-274 (part B, row 8b): the part B values of the fields that changed
        -- since the last send. The broadcast above already carries the same
        -- values for every field (see CropStressFieldWaterEvent's header).
        if CropStressFieldWaterEvent ~= nil then
            CropStressFieldWaterEvent.broadcastChanged(self)
        end
    end
end

CropStressManager.HEAT_MAX_DAYS = 30

--- A heat-wave day count the server accepts: a whole number 1-30, else nil.
function CropStressManager.validHeatDays(value)
    local days = tonumber(value)
    if days == nil or days ~= days then return nil end
    days = math.floor(days)
    if days < 1 or days > CropStressManager.HEAT_MAX_DAYS then return nil end
    return days
end

--- The text a player sees for a heat-wave outcome.
function CropStressManager.heatResultText(accepted, code, days)
    if accepted then
        return string.format("Simulated %d-day heat wave. Check field moisture: stress may have increased.", days)
    end
    if code == "NOT_ADMIN" then
        return "Only a server admin can run the heat wave simulation."
    end
    if code == "BAD_DAYS" then
        return "Usage: csSimulateHeat <1-30>"
    end
    return "Heat wave simulation refused (" .. tostring(code) .. ")."
end

--- The one entry for the console command and the settings panel button.
--- On a server (host or singleplayer) the simulation runs here; a pure client
--- sends CropStressHeatRequestEvent and claims nothing until the server answers.
---@return string status "RAN" | "SENT" | "REFUSED"
---@return string text what to show now
function CropStressManager:requestHeatWave(daysValue, origin)
    local days = CropStressManager.validHeatDays(daysValue)
    if days == nil then
        return "REFUSED", CropStressManager.heatResultText(false, "BAD_DAYS", 0)
    end
    if g_server ~= nil then
        self:runHeatSimulation(days)
        return "RAN", CropStressManager.heatResultText(true, "OK", days)
    end
    if CropStressHeatRequestEvent == nil or not CropStressHeatRequestEvent.sendToServer(days) then
        return "REFUSED", "Heat wave request could not be sent to the server."
    end
    self._pendingHeatOrigin = origin or "console"
    return "SENT", "Heat wave request sent to the server."
end

--- Client: the server answered a heat-wave request. Shows the answer where the
--- request came from.
function CropStressManager:onHeatResult(accepted, code, days)
    local text = CropStressManager.heatResultText(accepted, code, days)
    local origin = self._pendingHeatOrigin
    self._pendingHeatOrigin = nil
    if origin == "panel" and self.settingsPanel ~= nil and self.settingsPanel.showPopup ~= nil then
        self.settingsPanel:showPopup(text)
    else
        print(text)
    end
    return text
end

--- Console command. It prints its own line and returns nothing, like this mod's
--- other console commands, so the console has no status word to echo.
function CropStressManager:consoleSimulateHeat(daysStr)
    local _, text = self:requestHeatWave(daysStr, "console")
    print(text)
end

--- Server: run the heat-wave simulation for a validated day count, then push the
--- result to clients. Moisture and stress are server-authoritative (SCS #191).
function CropStressManager:runHeatSimulation(days)
    if g_server == nil then return false end
    -- Temporarily override weather state for the simulation: an extreme heat
    -- window and no rain. SCS-273: the game clock does not move during the
    -- simulation, so each simulated hour takes the heat day's mean hourly demand
    -- (a whole day of sun / 24) rather than the current hour of day 24 times;
    -- soil and stress still step hour by hour.
    local wi = self.weatherIntegration
    local saved = { wi.currentTemp, wi.isRaining, wi.rainScale, wi.rainMmPerRealHour,
                    wi.tempWindowMin, wi.tempWindowMax, wi.tempWindowSource, wi.simulatedEtPerRealHour }

    wi.currentTemp = 38.0
    wi.isRaining, wi.rainScale, wi.rainMmPerRealHour = false, 0.0, 0.0
    wi.tempWindowMin, wi.tempWindowMax, wi.tempWindowSource = 26.0, 38.0, "WINDOW"
    if type(wi.getReferenceEtDayMm) == "function" then
        wi.simulatedEtPerRealHour = wi:getReferenceEtDayMm(26.0, 38.0) / 24
    end

    for _ = 1, days do
        for _ = 1, 24 do
            self.soilSystem:hourlyUpdate(wi)
            self.stressModifier:hourlyUpdate()
        end
    end

    wi.currentTemp, wi.isRaining, wi.rainScale, wi.rainMmPerRealHour,
        wi.tempWindowMin, wi.tempWindowMax, wi.tempWindowSource, wi.simulatedEtPerRealHour = unpack(saved, 1, 8)

    -- A client admin's request would otherwise show nothing until the next hour.
    self:pushMoistureToClients()
    return true
end


function CropStressManager:consoleConsultant()
    local shown = CsDialogLoader.show("CropConsultantDialog")
    if shown then
        print("CropStress: CropConsultant dialog opened")
    else
        print("CropStress: CropConsultant dialog failed to open : check log for CsDialogLoader errors")
    end
end

function CropStressManager:consoleToggleDebug()
    self.debugMode = not self.debugMode
    print(string.format("CropStress debug mode: %s", tostring(self.debugMode)))
end