-- ============================================================
-- CoursePlayIntegration.lua
-- Optional integration with CoursePlay for FS25.
--
-- Detects CoursePlay presence and reads vehicle activity to
-- enrich crop stress alerts with context about which stressed
-- fields are currently being worked by autonomous vehicles.
--
-- This integration is READ-ONLY. We never start, stop, or
-- redirect CoursePlay vehicles. We only report status to the
-- player via the Crop Consultant alert system.
--
-- Detection: g_modIsLoaded["FS25_Courseplay"]. Courseplay's own global
-- g_Courseplay lives in Courseplay's mod environment and is nil here (#283).
--
-- Vehicle API used (Courseplay 8.1, CpAIWorker.lua specialization):
--   vehicle:getIsCpActive()    → truthy while a Courseplay job runs
-- Vehicles: g_currentMission.vehicleSystem.vehicles.
--
-- A vehicle works a field when the ground under its root node is field
-- ground; the field id is the farmland at that point.
-- ============================================================

local function csLog(msg)
    if g_logManager ~= nil then g_logManager:devInfo("[CropStress]", msg)
    else print("[CropStress] " .. tostring(msg)) end
end

CoursePlayIntegration = CoursePlayIntegration or {}
CoursePlayIntegration.__index = CoursePlayIntegration

-- ============================================================
-- CONSTRUCTOR
-- ============================================================
function CoursePlayIntegration.new(manager)
    local self = setmetatable({}, CoursePlayIntegration)
    self.manager       = manager
    self.cpActive      = false     -- set by CropStressManager:detectOptionalMods()
    self.isInitialized = false

    -- Cache: fieldId → vehicle count; refreshed each hourly tick
    self.vehiclesPerField  = {}
    self.totalActiveVehicles = 0

    return self
end

-- ============================================================
-- INITIALIZE
-- ============================================================
function CoursePlayIntegration:initialize()
    self.isInitialized = true
    if not self.cpActive then
        csLog("CoursePlayIntegration: CoursePlay not detected — running without CP context")
        return
    end
    csLog("CoursePlayIntegration: active — CP vehicle activity will appear in stress alerts")
end

-- ============================================================
-- ACTIVATION
-- Called by CropStressManager:detectOptionalMods().
-- ============================================================
function CoursePlayIntegration:enableCoursePlayMode()
    self.cpActive = true
end

-- ============================================================
-- IS ACTIVE
-- ============================================================
function CoursePlayIntegration:isActive()
    return self.cpActive and self.isInitialized
end

-- ============================================================
-- HOURLY REFRESH
-- Scans all vehicles, counts CP-active ones, and maps them to
-- fields by world position. Called from CropStressManager:onHourlyTick().
-- ============================================================
function CoursePlayIntegration:hourlyRefresh()
    if not self:isActive() then return end
    if g_currentMission == nil then return end

    -- Reset counters
    self.vehiclesPerField    = {}
    self.totalActiveVehicles = 0

    -- #283: g_currentMission.vehicles is nil in FS25.
    local vehicleSystem = g_currentMission.vehicleSystem
    local vehicles = vehicleSystem ~= nil and vehicleSystem.vehicles or nil
    if vehicles == nil then return end

    for _, vehicle in pairs(vehicles) do
        if type(vehicle.getIsCpActive) == "function" then
            local ok, isActive = pcall(function()
                return vehicle:getIsCpActive()
            end)
            if ok and isActive then
                self.totalActiveVehicles = self.totalActiveVehicles + 1
                -- Map to field
                local fieldId = self:getFieldForVehicle(vehicle)
                if fieldId ~= nil then
                    self.vehiclesPerField[fieldId] = (self.vehiclesPerField[fieldId] or 0) + 1
                end
            end
        end
    end

    if self.manager and self.manager.debugMode then
        csLog(string.format("CoursePlayIntegration: %d active CP vehicles", self.totalActiveVehicles))
    end
end

-- ============================================================
-- FIELD LOOKUP FOR A VEHICLE
-- Returns the fieldId of the field the vehicle is on, or nil when it
-- is off field ground (yard, road) or on no farmland.
-- ============================================================
function CoursePlayIntegration:getFieldForVehicle(vehicle)
    if vehicle.rootNode == nil then return nil end

    local ok, vx, vy, vz = pcall(function()
        return getWorldTranslation(vehicle.rootNode)
    end)
    if not ok then return nil end

    if not FSDensityMapUtil.getFieldDataAtWorldPosition(vx, vy, vz) then return nil end
    return CropStressModifier.getFieldIdAtPosition(vx, vz)
end

-- ============================================================
-- PUBLIC ACCESSORS
-- ============================================================

-- Total number of CoursePlay-active vehicles across the entire map.
function CoursePlayIntegration:getActiveVehicleCount()
    return self.totalActiveVehicles
end

-- Number of CP-active vehicles currently on a specific field.
-- Returns 0 if none.
function CoursePlayIntegration:getVehiclesOnField(fieldId)
    return self.vehiclesPerField[fieldId] or 0
end

-- Returns a snapshot of {fieldId → vehicleCount} for all fields
-- that have at least one active CP vehicle.
function CoursePlayIntegration:getVehiclesOnStressedFields()
    if not self:isActive() then return {} end

    local result = {}
    local soilSystem = self.manager and self.manager.soilSystem
    if soilSystem == nil then return result end

    local critThreshold = (self.manager.soilSystem.getCriticalMoisture ~= nil)
        and self.manager.soilSystem:getCriticalMoisture()
        or 0.30  -- fallback to conservative threshold

    for fieldId, vehicleCount in pairs(self.vehiclesPerField) do
        if vehicleCount > 0 then
            local moisture = soilSystem:getMoisture(fieldId)
            if moisture ~= nil and moisture <= critThreshold * 1.5 then
                -- Include fields that are stressed or approaching stress
                result[fieldId] = vehicleCount
            end
        end
    end

    return result
end

-- Returns a short localised context string for alert messages.
-- Returns nil when CoursePlay is inactive or no vehicles are relevant.
-- The line ends with the field number: the HUD merges warnings with equal
-- text, so two fields with the same count would otherwise share one line.
function CoursePlayIntegration:getContextForField(fieldId)
    if not self:isActive() then return nil end

    local count = self:getVehiclesOnField(fieldId)
    if count == 0 then return nil end

    -- getText() returns the key itself when a translation is missing — the standard FS25 pattern.
    -- Falling back to hardcoded English ensures players never see a raw "cs_cp_..." key.
    local key = (count == 1) and "cs_cp_vehicle_on_field" or "cs_cp_vehicles_on_field"
    local template = g_i18n ~= nil and g_i18n:getText(key) or nil
    if template == nil or template == key then
        template = count == 1
            and "CoursePlay: %d vehicle on this field"
            or  "CoursePlay: %d vehicles on this field"
    end
    return string.format(template, count) .. string.format(" (#%d)", fieldId)
end

-- ============================================================
-- CLEANUP
-- ============================================================
function CoursePlayIntegration:delete()
    self.vehiclesPerField    = {}
    self.totalActiveVehicles = 0
    self.isInitialized       = false
end
