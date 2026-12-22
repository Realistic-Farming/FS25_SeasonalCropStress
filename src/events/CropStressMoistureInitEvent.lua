-- ============================================================
-- CropStressMoistureInitEvent.lua
-- Network event for syncing field moisture and stress data to
-- multiplayer clients.
--
-- Used in two ways:
--   1. Initial join: server sends full snapshot to the new client
--      inside CropStressManager:sendInitialClientState().
--   2. Hourly broadcast: server pushes updated snapshot to all
--      clients after each simulation tick in onHourlyTick().
--
-- Wire format (per field):
--   farmlandId : UInt16
--   moisture   : Float32  (0.0–1.0)
--   stress     : Float32  (0.0–1.0)
--   lowerMm    : Float32  (SCS-274: lower layer water, mm; -1 = none yet)
--   ks         : Float32  (SCS-274: Ks, 0..1; -1 = none yet)
--   stressPoint: Float32  (SCS-274: 0..1; -1 = none)
--   rootDeep   : Bool     (SCS-274: the crop draws the lower layer)
--   heat/frost : Float32  (#248, after the part B values above)
--   evapDepl   : Float32  (SCS-274: surface-layer depletion De, mm; -1 = none;
--                          after heat/frost)
--   waterShort : Bool     (#276: the host's last hour fell short, WaterBalance.isShort;
--                          last in the row. No version byte: client and server
--                          run the same mod files)
-- ============================================================

local function csLog(msg)
    if g_logManager ~= nil then
        g_logManager:devInfo("[CropStress]", msg)
    else
        print("[CropStress] " .. tostring(msg))
    end
end

-- SCS-274: a part B value that is nil goes on the wire as -1 (all real values
-- are 0 or more) and comes back as nil.
local function toWire(v)
    if type(v) ~= "number" or v ~= v then return -1 end
    return v
end
local function fromWire(v)
    if type(v) ~= "number" or v < 0 then return nil end
    return v
end

CropStressMoistureInitEvent = CropStressMoistureInitEvent or {}
CropStressMoistureInitEvent_mt = Class(CropStressMoistureInitEvent, Event)

InitEventClass(CropStressMoistureInitEvent, "CropStressMoistureInitEvent")

--- BUILD 18:55: the engine's EVENT path calls emptyNew() and then readStream on
--- what it returns, so an event class without one is a nil call the moment its
--- packet arrives on a joining client. Vanilla shape, matching
--- CropStressPivotRemoteEvent: construct and return, nothing else.
--- No field defaults on purpose. readStream fills the instance, and pre-seeding
--- here would quietly paper over a short or mismatched read instead of failing.
function CropStressMoistureInitEvent.emptyNew()
    local self = Event.new(CropStressMoistureInitEvent_mt)
    return self
end

-- fieldData   : soilSystem.fieldData   (farmlandId -> {moisture=float, ...})
-- fieldStress : stressModifier.fieldStress (farmlandId -> float)
-- heatStress, frostStress : #248, stressModifier.heatStress / frostStress (farmlandId -> float)
function CropStressMoistureInitEvent.new(fieldData, fieldStress, heatStress, frostStress)
    local self = Event.new(CropStressMoistureInitEvent_mt)
    self.fieldData   = fieldData   or {}
    self.fieldStress = fieldStress or {}
    self.heatStress  = heatStress  or {}
    self.frostStress = frostStress or {}
    return self
end

-- ── Serialisation ─────────────────────────────────────────

function CropStressMoistureInitEvent:writeStream(streamId, connection)
    -- Collect field IDs into a list so we know the count before writing
    -- RSF-F245 item 5: an unavailable field's row is left out entirely, never sent
    -- as 0.0; the count covers only the rows written.
    local ids = {}
    for fid, entry in pairs(self.fieldData) do
        if entry ~= nil and entry.aggregateState ~= "UNAVAILABLE" and type(entry.moisture) == "number" then
            table.insert(ids, fid)
        end
    end

    streamWriteUInt16(streamId, #ids)
    for _, fid in ipairs(ids) do
        local entry  = self.fieldData[fid]
        local stress = self.fieldStress[fid] or 0.0
        streamWriteUInt16(streamId, fid)
        streamWriteFloat32(streamId, entry.moisture)
        streamWriteFloat32(streamId, stress)
        streamWriteFloat32(streamId, toWire(entry.lowerMm))
        streamWriteFloat32(streamId, toWire(entry.lastKs))
        streamWriteFloat32(streamId, toWire(entry.stressPoint))
        streamWriteBool(streamId, entry.rootDeep == true)
        -- #248: heat and frost ride the same row, after the part B values.
        streamWriteFloat32(streamId, (self.heatStress  and self.heatStress[fid])  or 0.0)
        streamWriteFloat32(streamId, (self.frostStress and self.frostStress[fid]) or 0.0)
        streamWriteFloat32(streamId, toWire(entry.evapDepl))   -- SCS-274: De
        streamWriteBool(streamId, WaterBalance.isShort(entry.lastTp, entry.lastTa))   -- #276, last
    end
end

function CropStressMoistureInitEvent:readStream(streamId, connection)
    local count = streamReadUInt16(streamId)
    self.fieldData   = {}
    self.fieldStress = {}
    self.heatStress  = {}
    self.frostStress = {}
    for _ = 1, count do
        local fid      = streamReadUInt16(streamId)
        local moisture = streamReadFloat32(streamId)
        local stress   = streamReadFloat32(streamId)
        local lowerMm  = fromWire(streamReadFloat32(streamId))
        local ks       = fromWire(streamReadFloat32(streamId))
        local point    = fromWire(streamReadFloat32(streamId))
        local deep     = streamReadBool(streamId)
        local heat     = streamReadFloat32(streamId)
        local frost    = streamReadFloat32(streamId)
        local de       = fromWire(streamReadFloat32(streamId))
        local short    = streamReadBool(streamId)
        self.fieldData[fid]   = { moisture = moisture, lowerMm = lowerMm, lastKs = ks,
                                  stressPoint = point, rootDeep = deep == true, evapDepl = de,
                                  waterShort = short == true }
        self.fieldStress[fid] = stress
        self.heatStress[fid]  = heat
        self.frostStress[fid] = frost
    end
    self:run(connection)
end

-- ── Execution (runs on the receiving side) ────────────────

--- SCS-274: copy a received row's part B values into the client's field entry.
--- A nil value (sent as -1) clears the client's copy, as the server has none.
--- A client never computes part B; these copies are all it has.
function CropStressMoistureInitEvent.applyFieldWater(target, row)
    target.lowerMm     = row.lowerMm
    target.lastKs      = row.lastKs
    target.stressPoint = row.stressPoint
    target.rootDeep    = row.rootDeep == true
    target.evapDepl    = row.evapDepl
    target.waterShort  = row.waterShort == true   -- #276: the client's Warning reads it
end

function CropStressMoistureInitEvent:run(connection)
    -- Server never processes events it sent itself
    if g_server ~= nil then return end

    local mgr = g_cropStressManager
    if mgr == nil or mgr.soilSystem == nil or mgr.stressModifier == nil then
        csLog("MP: moisture sync received but manager not ready — ignored")
        return
    end

    local applied = 0
    for fid, entry in pairs(self.fieldData) do
        local existing = mgr.soilSystem.fieldData[fid]
        if type(entry.moisture) ~= "number" then
            -- RSF-F245: the receive never writes a non-number.
        elseif existing ~= nil then
            -- Preserve soilType and other local data; update only simulation values
            existing.moisture = entry.moisture
            CropStressMoistureInitEvent.applyFieldWater(existing, entry)
        else
            -- Field not yet enumerated locally — create a minimal entry.
            -- [SCS-036] NO soilType key: an absent key is detectable and the
            -- backfill (enumerateFields) repairs it on the next rebuild. The old
            -- "loamy" placeholder was the same string as a real answer, so no
            -- code could tell them apart; an absent key can. The hourly loop
            -- already lands missing classes on loam, so the join window behaves
            -- identically to today and the first rebuild makes the value right.
            mgr.soilSystem.fieldData[fid] = { moisture = entry.moisture }
            CropStressMoistureInitEvent.applyFieldWater(mgr.soilSystem.fieldData[fid], entry)
        end
        mgr.stressModifier.fieldStress[fid] = self.fieldStress[fid] or 0.0
        -- #248: the host's heat and frost (0 clears the client value).
        if type(mgr.stressModifier.setSyncedTemperatureStress) == "function" then
            mgr.stressModifier:setSyncedTemperatureStress(fid,
                self.heatStress and self.heatStress[fid], self.frostStress and self.frostStress[fid])
        end
        applied = applied + 1
    end

    -- Rebuild fieldById map so the PDA screen can look up field objects.
    -- Only do this when fields are ready; on MP join, the field manager may not
    -- be fully populated yet. The field-ready updater installFieldReadyUpdater()
    -- handles the initial enumeration and field map build when fields become
    -- available, so it's safe to skip here.
    -- BUILD 19:47: the moisture numbers above are applied unconditionally, because a join
    -- packet has to be fully read whenever it lands. Only the field-map walk waits for the
    -- player to be in; the field-ready updater rebuilds it afterwards either way.
    if g_currentMission ~= nil and g_currentMission.isMissionStarted == true
        and g_fieldManager ~= nil and g_fieldManager.fields ~= nil then
        mgr:buildFieldMap()
    end

    csLog(string.format("MP: moisture sync applied for %d fields", applied))
end
