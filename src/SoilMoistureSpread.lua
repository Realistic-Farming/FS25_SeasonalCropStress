-- ============================================================
-- SoilMoistureSpread.lua
-- SCS-T7: SPREAD LITRES OVER A FOOTPRINT
--
-- Loaded by main.lua right after SoilMoistureSystem.lua; it only adds methods
-- to SoilMoistureSystem. The write door (applyWaterAtCell), the cell resolver
-- (_resolveProviderCell), the outline test (_pointInParcel) and the points that
-- drop the kept bins (_dropLitreBins) live in SoilMoistureSystem.lua.
--
-- A machine throws a known number of litres evenly over a known piece of ground.
-- Each moisture cell (zone cell or map pixel) gets the litres that land on the
-- field part of its ground, divided by the cell area, times mmPerLitrePerM2 (mm; 1 L per m2 = 1 mm), in
-- ONE applyWaterAtCell call. The footprint is sampled on a grid in its own
-- coordinates with spacing `step` (at least one sample on each axis); each sample
-- stands for an equal part of the footprint area. Samples outside every SCS field
-- outline keep their share out: that water is lost, as before.
--
-- Footprints:
--   { kind = "sector", x, z, dirX, dirZ, radius, arcDeg }  arc centred on (dirX, dirZ)
--   { kind = "parallelogram", x0, z0, x1, z1, x2, z2 }     corner, width end, height end
-- Optional `cacheKey` on a single footprint keeps its bins while the footprint
-- moves less than 0.5 m and turns less than 1 degree, in the same store mode.
-- Server memory only: nothing here is saved or sent.
-- ============================================================
SoilMoistureSystem.LITRE_BIN_MOVE_M   = 0.5
SoilMoistureSystem.LITRE_BIN_TURN_DEG = 1.0
-- A plan that touched an outline that is not complete yet (refused or partial)
-- is kept for this many reuses, then planned again: about one minute at the
-- Rainstar's 500 ms tick. A completed outline drops it sooner.
SoilMoistureSystem.LITRE_BIN_PROVISIONAL_USES = 120

local function finiteNumber(v)
    return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

local function footprintArea(fp)
    if type(fp) ~= "table" then return 0 end
    if fp.kind == "sector" then
        for _, k in ipairs({ "x", "z", "dirX", "dirZ", "radius", "arcDeg" }) do
            if not finiteNumber(fp[k]) then return 0 end
        end
        if fp.radius <= 0 or fp.arcDeg <= 0 or fp.dirX * fp.dirX + fp.dirZ * fp.dirZ <= 0 then
            return 0
        end
        return math.pi * fp.radius * fp.radius * (math.min(fp.arcDeg, 360) / 360)
    elseif fp.kind == "parallelogram" then
        for _, k in ipairs({ "x0", "z0", "x1", "z1", "x2", "z2" }) do
            if not finiteNumber(fp[k]) then return 0 end
        end
        local ax, az = fp.x1 - fp.x0, fp.z1 - fp.z0
        local bx, bz = fp.x2 - fp.x0, fp.z2 - fp.z0
        local a = math.abs(ax * bz - az * bx)
        if not finiteNumber(a) then return 0 end
        return a
    end
    return 0
end

-- World sample points of one footprint, appended to `out` as x1, z1, x2, z2, ...
-- Returns the number of samples.
local function footprintSamples(fp, step, out)
    local count = 0
    if fp.kind == "sector" then
        local ox, oz, r = fp.x, fp.z, fp.radius
        local len = math.sqrt(fp.dirX * fp.dirX + fp.dirZ * fp.dirZ)
        local fx, fz = fp.dirX / len, fp.dirZ / len     -- forward
        local rx, rz = fz, -fx                          -- right
        -- Inside the arc: the angle from forward is at most half the arc, so
        -- v >= |(u, v)| x cos(half arc).
        local cosHalf = math.cos(math.rad(math.min(fp.arcDeg, 360)) * 0.5)
        local n = math.max(1, math.ceil(2 * r / step))
        local h = 2 * r / n
        for i = 0, n - 1 do
            local u = -r + (i + 0.5) * h
            for j = 0, n - 1 do
                local v = -r + (j + 0.5) * h
                local d2 = u * u + v * v
                if d2 <= r * r and v >= math.sqrt(d2) * cosHalf then
                    out[#out + 1] = ox + v * fx + u * rx
                    out[#out + 1] = oz + v * fz + u * rz
                    count = count + 1
                end
            end
        end
        if count == 0 then
            -- A sector smaller than one step: one sample on its axis.
            out[#out + 1] = ox + fx * r * 0.5
            out[#out + 1] = oz + fz * r * 0.5
            count = 1
        end
    elseif fp.kind == "parallelogram" then
        local ax, az = fp.x1 - fp.x0, fp.z1 - fp.z0
        local bx, bz = fp.x2 - fp.x0, fp.z2 - fp.z0
        local ns = math.max(1, math.ceil(math.sqrt(ax * ax + az * az) / step))
        local nt = math.max(1, math.ceil(math.sqrt(bx * bx + bz * bz) / step))
        for i = 0, ns - 1 do
            local s = (i + 0.5) / ns
            for j = 0, nt - 1 do
                local t = (j + 0.5) / nt
                out[#out + 1] = fp.x0 + s * ax + t * bx
                out[#out + 1] = fp.z0 + s * az + t * bz
                count = count + 1
            end
        end
    end
    return count
end

--- True when the field's outline entry is complete: it holds geometry (not
--- missing, not a refusal) and is not partial, so a plan built on it can be kept.
function SoilMoistureSystem:_outlineSettled(fieldId)
    local entry = self._fieldVerts[fieldId]
    return entry ~= nil and (entry.polys ~= nil or entry.vx ~= nil) and entry.partial ~= true
end

--- The store a bin plan was built for: the provider mode and its grain.
function SoilMoistureSystem:_litreBinMode()
    if self:mapActive() then
        return "TRUTH:" .. tostring(self.valueMap:getGrainMetres())
    end
    return tostring(self.providerMode) .. ":" .. tostring(self:getCellSize())
end

--- The grain (metres) of the moisture cells: the map pixel when the value map
--- is active (also where the point itself does not resolve), else the zone cell.
function SoilMoistureSystem:getWaterGrainAt(x, z)
    if self:mapActive() then
        local g = self.valueMap:getGrainMetres()
        if finiteNumber(g) and g > 0 then return g end
    end
    local c = self:_resolveProviderCell(x, z)
    if c ~= nil then return c.grain end
    return self:getCellSize()
end

--- Sample the footprints and bin the samples by field and moisture cell.
function SoilMoistureSystem:_planLitreBins(footprints, step)
    local plan = { bins = {}, totalArea = 0, mode = self:_litreBinMode() }
    local byKey = {}
    local fm = g_farmlandManager
    for _, fp in ipairs(footprints) do
        local area = footprintArea(fp)
        if area > 0 then
            local pts = {}
            local count = footprintSamples(fp, step, pts)
            if count > 0 then
                plan.totalArea = plan.totalArea + area
                local w = area / count
                for k = 1, 2 * count, 2 do
                    local x, z = pts[k], pts[k + 1]
                    local farmland = fm ~= nil and fm:getFarmlandAtWorldPosition(x, z) or nil
                    local fid = farmland ~= nil and farmland.id or nil
                    if fid ~= nil then plan.landed = true end
                    local inside = fid ~= nil and self.fieldData[fid] ~= nil and self:_pointInParcel(fid, x, z)
                    if fid ~= nil and self.fieldData[fid] ~= nil then
                        -- An outline that is refused or partial now can complete
                        -- later: a plan built on it is kept for a limited time only.
                        if not self:_outlineSettled(fid) then
                            plan.provisional = true
                        end
                    end
                    if inside then
                        local c = self:_resolveProviderCell(x, z)
                        if c ~= nil then
                            local key = tostring(fid) .. "|" .. c.cellKey
                            local b = byKey[key]
                            if b == nil then
                                b = { fieldId = fid, cell = c, area = 0, wx = x, wz = z }
                                byKey[key] = b
                                plan.bins[#plan.bins + 1] = b
                            end
                            b.area = b.area + w
                        end
                    end
                end
            end
        end
    end
    -- Write at the cell centre when it is inside the outline, so a map write
    -- covers exactly its pixel; else at the bin's first sample, which is inside.
    for _, b in ipairs(plan.bins) do
        if self:_pointInParcel(b.fieldId, b.cell.centerX, b.cell.centerZ) then
            b.wx, b.wz = b.cell.centerX, b.cell.centerZ
        end
    end
    return plan
end

--- One write per bin: the bin's share of the litres over its cell area.
function SoilMoistureSystem:_applyLitreBins(plan, litres, mmPerLitrePerM2)
    local watered, written = {}, 0
    if plan == nil or not (plan.totalArea > 0) then return watered, written end
    for _, b in ipairs(plan.bins) do
        local share = litres * (b.area / plan.totalArea)
        local grain = b.cell.grain
        local gain = share / (grain * grain) * mmPerLitrePerM2
        if gain > 0 then
            if self:applyWaterAtCell(b.fieldId, b.wx, b.wz, gain) == true then
                watered[b.fieldId] = true
                written = written + share
            else
                -- The door refused a bin (the field or its outline changed):
                -- the plan is out of date.
                plan.stale = true
            end
        end
    end
    return watered, written
end

-- True when a cached footprint is still within the move and turn limits.
local function footprintStillFits(old, fp)
    if old.kind ~= fp.kind then return false end
    local m = SoilMoistureSystem.LITRE_BIN_MOVE_M
    if fp.kind == "sector" then
        if old.radius ~= fp.radius or old.arcDeg ~= fp.arcDeg then return false end
        local dx, dz = fp.x - old.x, fp.z - old.z
        if dx * dx + dz * dz >= m * m then return false end
        local la = math.sqrt(fp.dirX * fp.dirX + fp.dirZ * fp.dirZ)
        local lb = math.sqrt(old.dirX * old.dirX + old.dirZ * old.dirZ)
        if not (la > 0 and lb > 0) then return false end
        local cosTurn = (fp.dirX * old.dirX + fp.dirZ * old.dirZ) / (la * lb)
        return cosTurn > math.cos(math.rad(SoilMoistureSystem.LITRE_BIN_TURN_DEG))
    end
    for _, c in ipairs({ { "x0", "z0" }, { "x1", "z1" }, { "x2", "z2" } }) do
        local dx, dz = fp[c[1]] - old[c[1]], fp[c[2]] - old[c[2]]
        if dx * dx + dz * dz >= m * m then return false end
    end
    return true
end

--- Spread `litres` evenly over the footprints into the moisture cells under them.
---@param footprints table list of sector or parallelogram footprints (see above)
---@param litres number litres thrown this tick
---@param step number sample spacing in metres
---@param mmPerLitrePerM2 number mm of water per litre per square metre (1.0)
---@return table farmland ids that took water (id -> true)
---@return number litres the write door accepted (into cells or a pending store)
---@return boolean true when any sample lies on a farmland (in a field or not)
function SoilMoistureSystem:spreadLitres(footprints, litres, step, mmPerLitrePerM2)
    if type(footprints) ~= "table" or not finiteNumber(litres) or litres <= 0
            or not finiteNumber(step) or step <= 0
            or not finiteNumber(mmPerLitrePerM2) or mmPerLitrePerM2 <= 0 then
        return {}, 0, false
    end
    local fp1 = footprints[1]
    local key = (#footprints == 1 and type(fp1) == "table") and fp1.cacheKey or nil
    local plan
    if key ~= nil and self._litreBinCache == nil then
        self:_dropLitreBins()
    end
    if key ~= nil then
        local entry = self._litreBinCache[key]
        if entry ~= nil and entry.step == step and entry.plan.mode == self:_litreBinMode()
                and footprintStillFits(entry.footprint, fp1)
                and (entry.uses == nil or entry.uses > 0) then
            plan = entry.plan
            if entry.uses ~= nil then entry.uses = entry.uses - 1 end
        end
    end
    if plan == nil then
        plan = self:_planLitreBins(footprints, step)
        if key ~= nil then
            local snap = {}
            for k, v in pairs(fp1) do if k ~= "cacheKey" then snap[k] = v end end
            self._litreBinCache[key] = { footprint = snap, step = step, plan = plan,
                uses = plan.provisional and SoilMoistureSystem.LITRE_BIN_PROVISIONAL_USES or nil }
        end
    end
    local watered, written = self:_applyLitreBins(plan, litres, mmPerLitrePerM2)
    if key ~= nil and plan.stale then self._litreBinCache[key] = nil end
    return watered, written, plan.landed == true
end

--- Drop the bins kept for a cache key (a Rainstar that left or was deleted).
function SoilMoistureSystem:forgetLitreBins(key)
    if key ~= nil and self._litreBinCache ~= nil then
        self._litreBinCache[key] = nil
    end
end
