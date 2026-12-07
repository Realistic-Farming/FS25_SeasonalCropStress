-- ============================================================
-- IrrigatorSectorIntegration.lua
-- Vehicle irrigator (Rainstar play kit) -> SCS moisture cells.
--
-- The stock sprayer work area is a RECTANGLE swept by a moving vehicle. A
-- Rainstar stands still and throws a PIE SECTOR, so processSprayerArea cannot
-- describe where its water lands. This is the thin server-side sector sampler
-- George asked for: it spreads the litres thrown over the swept sector
-- (SoilMoistureSystem:spreadLitres), turns them into the suite's 0-1 moisture
-- fraction with the SAME constant the sprayer path defines, and writes through
-- the SAME certified door (SoilMoistureSystem:applyWaterAtCell), one write per
-- cell. No second moisture store, no ported Sherman simulation, no densmap writes.
--
-- Authority: server only. Clients read moisture through the normal Esc/HUD path
-- after the existing dirty/sync tick, exactly like the sprayer and Irrigate Now.
-- ============================================================

IrrigatorSectorIntegration = IrrigatorSectorIntegration or {}
IrrigatorSectorIntegration.__index = IrrigatorSectorIntegration

--- Vehicle types this tick drives. Keyed by modDesc vehicleType name so swapping
--- the art (i3d/textures) never touches this file - Samantha's swap-art contract.
IrrigatorSectorIntegration.VEHICLE_TYPES = {
    rwsmPlayRainstar = true,
}

--- Match a vehicle's typeName against VEHICLE_TYPES, stripping the mod prefix
--- FS25 uses "ModName.typeName" at runtime (TypeManager.lua:259).
function IrrigatorSectorIntegration.matchesType(typeName)
    if typeName == nil then return false end
    if IrrigatorSectorIntegration.VEHICLE_TYPES[typeName] then return true end
    local baseName = typeName:match("%.(.+)$")
    return baseName ~= nil and IrrigatorSectorIntegration.VEHICLE_TYPES[baseName] == true
end

IrrigatorSectorIntegration.TICK_MS      = 500    -- server sample cadence
IrrigatorSectorIntegration.FLOW_LPS     = 20.0   -- liters/second while running
IrrigatorSectorIntegration.RADIUS_M     = 28.0   -- throw radius
IrrigatorSectorIntegration.SECTOR_DEG   = 200.0  -- modelled wetted arc, centred on the sector axis
                                                 -- (the gun sweeps 220 degrees; the 200 degree arc
                                                 -- is a simplification kept for the water model spec)
IrrigatorSectorIntegration.GUN_MAPPING  = "Regner_vis" -- the turning gun; its parent is the mount
IrrigatorSectorIntegration.MAX_STEP_M   = 2.0    -- sample spacing cap (spreadLitres)

function IrrigatorSectorIntegration.new(manager)
    local self = setmetatable({}, IrrigatorSectorIntegration)
    self.manager = manager
    self.isInitialized = false
    self._accMs = 0
    self._waterFillType = nil
    -- farmlandId -> true for every field this tick actually watered. The PDA
    -- reads this so a parked Rainstar shows its field as irrigated the same way
    -- a placed pivot or drip line does; cleared at the top of each tick window.
    self._activeWateredFields = {}
    -- farmlandId -> { [vehicle] = true }: which Rainstar vehicles watered each
    -- field this tick, so the Esc PIVOT card can stop the rig for a field.
    self._activeVehiclesByField = {}
    -- farmlandId -> true: fields a Rainstar is physically parked on this tick,
    -- running or not. Kept so the Esc PIVOT card keeps showing the Rainstar seat
    -- when the rig is present but not spraying.
    self._presentFields = {}
    -- vehicle -> true: Rainstars that have spreadLitres bins in the soil system,
    -- so a vehicle that is gone has its bins dropped.
    self._binVehicles = {}
    return self
end

function IrrigatorSectorIntegration:initialize()
    if self.isInitialized then return end
    self.isInitialized = true
    print("[CropStress] IrrigatorSectorIntegration: sector irrigator tick armed")
end

--- Resolve (and cache) the WATER fill type index.
function IrrigatorSectorIntegration:_waterIndex()
    if self._waterFillType == nil and g_fillTypeManager ~= nil then
        self._waterFillType = g_fillTypeManager:getFillTypeIndexByName("WATER")
    end
    return self._waterFillType
end

--- The fill unit actually holding WATER on this vehicle.
local function resolveWaterFillUnit(vehicle, waterIndex)
    local spec = vehicle.spec_sprayer
    if spec ~= nil and spec.fillUnitIndex ~= nil then
        return spec.fillUnitIndex
    end
    if vehicle.spec_fillUnit ~= nil and vehicle.spec_fillUnit.fillUnits ~= nil then
        for i, unit in ipairs(vehicle.spec_fillUnit.fillUnits) do
            if unit ~= nil and unit.supportedFillTypes ~= nil
                    and waterIndex ~= nil and unit.supportedFillTypes[waterIndex] then
                return i
            end
        end
    end
    return 1
end

--- The node of an i3d mapping name, or nil.
local function mappedNode(vehicle, name)
    local mappings = vehicle.i3dMappings
    local entry = mappings ~= nil and mappings[name] or nil
    local node = entry ~= nil and entry.nodeId or nil
    if node == nil or node == 0 then return nil end
    return node
end

--- True when the node is the root node of one of the vehicle's components.
local function isComponentNode(vehicle, node)
    if node == nil or node == 0 or vehicle.components == nil then return false end
    for _, c in ipairs(vehicle.components) do
        if c ~= nil and c.node == node then return true end
    end
    return false
end

---@param dt number frame delta in ms (from CropStressManager:update)
function IrrigatorSectorIntegration:update(dt)
    if not self.isInitialized then return end

    -- Server authority: the write door is server-only, same as the sprayer path.
    local mission = g_currentMission
    if mission == nil or mission.getIsServer == nil or not mission:getIsServer() then
        return
    end

    self._accMs = self._accMs + (dt or 0)
    if self._accMs < IrrigatorSectorIntegration.TICK_MS then return end
    local elapsedMs = self._accMs
    self._accMs = 0
    self._activeWateredFields = {}      -- fresh window; repopulated as water lands
    self._activeVehiclesByField = {}
    self._presentFields = {}

    local soilSystem = self.manager ~= nil and self.manager.soilSystem or nil
    local canWrite = soilSystem ~= nil and type(soilSystem.spreadLitres) == "function"

    local vehicleSystem = mission.vehicleSystem
    local vehicles = (vehicleSystem ~= nil and vehicleSystem.vehicles) or mission.vehicles
    if vehicles == nil then return end

    local waterIndex = self:_waterIndex()
    local anyApplied = false
    local seen = {}

    for _, vehicle in pairs(vehicles) do
        if vehicle ~= nil and IrrigatorSectorIntegration.matchesType(vehicle.typeName) then
            seen[vehicle] = true
            self:_recordPresence(vehicle)
            if canWrite then
                anyApplied = self:_tickVehicle(vehicle, soilSystem, waterIndex, elapsedMs) or anyApplied
            end
        end
    end

    -- A Rainstar that left the vehicle list (sold, deleted) drops its bins.
    for vehicle in pairs(self._binVehicles) do
        if not seen[vehicle] then
            self._binVehicles[vehicle] = nil
            if soilSystem ~= nil and type(soilSystem.forgetLitreBins) == "function" then
                soilSystem:forgetLitreBins(vehicle)
            end
        end
    end

    -- One dirty mark per tick, not per cell: the sync bridge batches at 1 Hz and
    -- marking inside the cell loop would be pure churn.
    if anyApplied and CropStressNetworkSyncBridge ~= nil
            and type(CropStressNetworkSyncBridge.markFieldDirty) == "function" then
        CropStressNetworkSyncBridge.markFieldDirty()
    end
end

---@return boolean true when water was actually applied
function IrrigatorSectorIntegration:_tickVehicle(vehicle, soilSystem, waterIndex, elapsedMs)
    -- Gate 1: turned on (TurnOnVehicle). A parked, off Rainstar wets nothing.
    if type(vehicle.getIsTurnedOn) ~= "function" or not vehicle:getIsTurnedOn() then
        return false
    end

    -- Gate 2: it must actually be holding water.
    local fillUnitIndex = resolveWaterFillUnit(vehicle, waterIndex)
    if type(vehicle.getFillUnitFillLevel) ~= "function" then return false end
    local level = vehicle:getFillUnitFillLevel(fillUnitIndex) or 0
    if level <= 0 then return false end

    local fillType = vehicle.getFillUnitFillType ~= nil
        and vehicle:getFillUnitFillType(fillUnitIndex) or nil
    if waterIndex ~= nil and fillType ~= nil and fillType ~= waterIndex then
        return false
    end

    -- Origin and facing of the sector. The gun (`Regner_vis`) carries the nozzle
    -- 0.9 m off its pivot, on its -X side (`sprayerNozzleOutlet`, `effectMesh`, and
    -- the model's own 55 m work area). `regnerSweepAnim` turns the gun from -20 to
    -- 200 degrees on its mount. Measured in game: over one sweep the spray node's
    -- heading turned 218 degrees and its position moved about 1.7 m. The sector is
    -- one fixed area, so it must not follow the turning nozzle:
    --   origin = the gun's pivot, which the sweep does not move;
    --   facing = the +Z axis of the gun's mount (the gun cart's pendulum, a vehicle
    --            component). That is the jet's heading at the gun's rest angle of
    --            90 degrees, the middle of the sweep: away from the reel, with the
    --            dry wedge on the hose side. The mount, not the reel body: in
    --            Workmode the cart turns freely on its joint.
    -- The gun is found by its i3d mapping, which every machine loads (the spray
    -- effect nodes load on clients only). Each lookup falls back so a re-exported
    -- model cannot break the tick:
    --   origin: the gun pivot (mapping, else the spray node's parent), then the
    --           spray node, then the reel body;
    --   facing: the mount's +Z (only when it is a vehicle component), then the
    --           reel body's +Z, then the jet's heading (the spray node's -Z).
    local root = vehicle.rootNode
    if type(vehicle.getRootNode) == "function" then root = vehicle:getRootNode() or root end
    local spray = nil
    if vehicle.spec_sprayer ~= nil and vehicle.spec_sprayer.effects ~= nil then
        local eff = vehicle.spec_sprayer.effects[1]
        if eff ~= nil and eff.node ~= nil then spray = eff.node end
    end
    local pivot = mappedNode(vehicle, IrrigatorSectorIntegration.GUN_MAPPING)
    if pivot == nil and spray ~= nil and getParent ~= nil then pivot = getParent(spray) end
    if pivot == 0 then pivot = nil end
    local mount = pivot ~= nil and getParent ~= nil and getParent(pivot) or nil
    if not isComponentNode(vehicle, mount) then mount = nil end
    local originNode = pivot or spray or root
    if originNode == nil then return false end

    local ox, _, oz = getWorldTranslation(originNode)
    local dirX, dirZ = 0, 0
    for _, n in ipairs({ mount or false, root or false }) do
        if n and dirX * dirX + dirZ * dirZ < 1e-6 then
            dirX, _, dirZ = localDirectionToWorld(n, 0, 0, 1)
        end
    end
    if dirX * dirX + dirZ * dirZ < 1e-6 and spray ~= nil then
        -- Neither frame has a heading on the ground: use the jet's own (-Z).
        dirX, _, dirZ = localDirectionToWorld(spray, 0, 0, -1)
    end

    -- Liters delivered this tick, scaled by the sim clock so a fast timescale
    -- waters proportionally rather than in real seconds.
    local timeScale = 1.0
    if g_currentMission ~= nil and g_currentMission.missionInfo ~= nil
            and g_currentMission.missionInfo.timeScale ~= nil then
        timeScale = math.max(0.1, g_currentMission.missionInfo.timeScale)
    end
    local liters = IrrigatorSectorIntegration.FLOW_LPS * (elapsedMs / 1000) * timeScale
    liters = math.min(liters, level)
    if liters <= 0 then return false end

    -- Pie-sector area, then mm. 1 mm == 1 liter per square metre.
    local radius = IrrigatorSectorIntegration.RADIUS_M
    local sectorDeg = IrrigatorSectorIntegration.SECTOR_DEG
    local area = math.pi * radius * radius * (sectorDeg / 360.0)
    if area <= 0 then return false end
    local mm = liters / area

    -- The litre-to-moisture constant the sprayer path defines (0.0024 per litre
    -- per m2). This path uses it as is; the sprayer path multiplies its own gain by 5.
    local perLiter = (SprayerIntegration ~= nil and SprayerIntegration.MOISTURE_PER_LITER_PER_SQM)
        or 0.0024

    -- Each moisture cell under the sector gets the litres that land on the field
    -- part of its ground, in one write (SoilMoistureSystem:spreadLitres). Water
    -- that lands outside every field outline (a road, a yard) wets nothing.
    local grain = type(soilSystem.getWaterGrainAt) == "function" and soilSystem:getWaterGrainAt(ox, oz) or nil
    local step = math.min(IrrigatorSectorIntegration.MAX_STEP_M, (grain or 10) * 0.5)
    local footprint = { kind = "sector", x = ox, z = oz, dirX = dirX, dirZ = dirZ,
        radius = radius, arcDeg = sectorDeg, cacheKey = vehicle }
    self._binVehicles[vehicle] = true
    local watered, written, landed = soilSystem:spreadLitres({ footprint }, liters, step, perLiter)

    -- Only a field that took water counts as irrigated by this Rainstar.
    local applied = false
    for fieldId in pairs(watered) do
        self._activeWateredFields[fieldId] = true
        local vehSet = self._activeVehiclesByField[fieldId]
        if vehSet == nil then vehSet = {}; self._activeVehiclesByField[fieldId] = vehSet end
        vehSet[vehicle] = true
        applied = true
    end

    -- The tank pays when the throw reaches any farmland, in a field or not (the
    -- rule before this change); water outside every field outline is lost.
    if not landed then return false end
    -- Drain what we delivered, on the server, through the normal fill unit API.
    if type(vehicle.addFillUnitFillLevel) == "function" then
        local farmId = vehicle:getOwnerFarmId()
        pcall(function()
            vehicle:addFillUnitFillLevel(farmId, fillUnitIndex, -liters,
                fillType or waterIndex, ToolType and ToolType.UNDEFINED or nil)
        end)
    end

    if self.manager ~= nil and self.manager.debugMode then
        print(string.format(
            "[CropStress] Irrigator sector @(%.1f,%.1f): %.1f L over %.0f m2 = %.3f mm, %.1f L accepted on fields",
            ox, oz, liters, area, mm, written))
    end
    return applied
end

--- Farmland ids an active vehicle irrigator watered on the last tick.
--- The PDA merges these into its covered-fields set so a Rainstar on a field
--- shows as irrigated without needing a placed pivot or drip line.
---@return table farmlandId -> true
function IrrigatorSectorIntegration:getActiveWateredFields()
    return self._activeWateredFields
end

--- Farmland ids a Rainstar is physically present on this tick, parked or
--- running. The Esc PIVOT card uses this so the Rainstar seat stays visible
--- after the rig is stopped, instead of swapping back to an empty pivot seat.
---@return table farmlandId -> true
function IrrigatorSectorIntegration:getPresentFields()
    return self._presentFields
end

--- Mark the farmland the vehicle's root node sits on. Runs for every matched
--- Rainstar every tick, on or off, so presence does not depend on the sprayer.
function IrrigatorSectorIntegration:_recordPresence(vehicle)
    local node = vehicle.rootNode
    if type(vehicle.getRootNode) == "function" then node = vehicle:getRootNode() or node end
    if node == nil or node == 0 then return end
    local ok, ox, _, oz = pcall(getWorldTranslation, node)
    if not ok or ox == nil then return end
    local farmland = g_farmlandManager ~= nil
        and g_farmlandManager:getFarmlandAtWorldPosition(ox, oz) or nil
    if farmland ~= nil and farmland.id ~= nil then
        self._presentFields[farmland.id] = true
    end
end

--- Turn off every Rainstar that watered the given field on the last tick. The
--- Esc PIVOT card's Stop remote calls this for a vehicle-irrigated field that
--- has no placed pivot to drive. Safe to call when nothing is active.
---@param fieldId number farmland id
function IrrigatorSectorIntegration:stopForField(fieldId)
    local vehSet = self._activeVehiclesByField[fieldId]
    if vehSet == nil then return end
    for vehicle in pairs(vehSet) do
        if type(vehicle.setIsTurnedOn) == "function" then
            pcall(vehicle.setIsTurnedOn, vehicle, false)
        end
    end
    -- The next tick repopulates from real state, so do not clear here.
end

function IrrigatorSectorIntegration:delete()
    local soilSystem = self.manager ~= nil and self.manager.soilSystem or nil
    if soilSystem ~= nil and type(soilSystem.forgetLitreBins) == "function" then
        for vehicle in pairs(self._binVehicles) do
            soilSystem:forgetLitreBins(vehicle)
        end
    end
    self._binVehicles = {}
    self.isInitialized = false
    self._activeWateredFields = {}
    self._activeVehiclesByField = {}
    self._presentFields = {}
end
