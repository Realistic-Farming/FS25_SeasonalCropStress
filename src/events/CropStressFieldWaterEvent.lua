-- ============================================================
-- CropStressFieldWaterEvent.lua  (SCS-274, spec part B, wiring row 8b)
--
-- Server to clients: part B's per-field values (lower layer, Ks, stress
-- point, deep-root flag, surface-layer depletion De, and #276's short-of-water
-- flag) for the fields whose values changed since the last
-- send. Sent once per SCS hour after the soil hour, only when the NetworkSync
-- bridge is not active (with it, CropStressNetworkSyncBridge carries the same
-- values). A client never computes part B: it shows the values it receives.
--
-- Overlap (for the maintainer): without NetworkSync, pushMoistureToClients
-- also broadcasts the full CropStressMoistureInitEvent every SCS hour, and that
-- event carries the same values for every field. This event is the spec's
-- changed-fields carrier; it is built as the spec states and the hourly init
-- broadcast is left as it is.
--
-- A field is sent when it has a current value (the RSF-F245 rule) and has had
-- its first part B hour (a number in lastKs), and since its last send:
-- lowerMm moved by 1 mm or more, Ks by 0.02 or more, the stress point by 0.01
-- or more, De by 1 mm or more, or a value went from nil to a number or back,
-- or the deep flag or the short-of-water flag changed.
--
-- De (evapDepl) is what the client's moisture forecast needs from the server.
-- The short-of-water flag (#276) follows it, LAST in each row: the client's
-- crop Warning reads it. The stream has no version byte: a client
-- and a server must run the same mod files (the game refuses mismatched mod
-- files at join; mixed versions were not tested). A row that carries no De
-- (-1) leaves the client with no De, and its forecast shows nothing, as before.
--
-- Wire format:
--   count        : UInt16
--   per field:
--     fieldId    : UInt16
--     lowerMm    : Float32  (plant-available mm; -1 = none)
--     ks         : Float32  (0..1; -1 = none)
--     stressPoint: Float32  (0..1; -1 = none)
--     rootDeep   : Bool
--     evapDepl   : Float32  (mm, 0..TEW; -1 = none)
--     waterShort : Bool     (the host's last hour fell short, WaterBalance.isShort)
-- ============================================================

CropStressFieldWaterEvent = CropStressFieldWaterEvent or {}
CropStressFieldWaterEvent_mt = Class(CropStressFieldWaterEvent, Event)

InitEventClass(CropStressFieldWaterEvent, "CropStressFieldWaterEvent")

CropStressFieldWaterEvent.LOWER_STEP_MM = 1.0
CropStressFieldWaterEvent.KS_STEP       = 0.02
CropStressFieldWaterEvent.POINT_STEP    = 0.01
CropStressFieldWaterEvent.DE_STEP       = 1.0

local function toWire(v)
    if type(v) ~= "number" or v ~= v then return -1 end
    return v
end
local function fromWire(v)
    if type(v) ~= "number" or v < 0 then return nil end
    return v
end

function CropStressFieldWaterEvent.emptyNew()
    return Event.new(CropStressFieldWaterEvent_mt)
end

---@param rows table list of { fieldId, lowerMm, ks, stressPoint, rootDeep, evapDepl, waterShort }
function CropStressFieldWaterEvent.new(rows)
    local self = Event.new(CropStressFieldWaterEvent_mt)
    self.rows = rows or {}
    return self
end

function CropStressFieldWaterEvent:writeStream(streamId, connection)
    streamWriteUInt16(streamId, #self.rows)
    for _, row in ipairs(self.rows) do
        streamWriteUInt16(streamId, row.fieldId)
        streamWriteFloat32(streamId, toWire(row.lowerMm))
        streamWriteFloat32(streamId, toWire(row.ks))
        streamWriteFloat32(streamId, toWire(row.stressPoint))
        streamWriteBool(streamId, row.rootDeep == true)
        streamWriteFloat32(streamId, toWire(row.evapDepl))
        streamWriteBool(streamId, row.waterShort == true)
    end
end

function CropStressFieldWaterEvent:readStream(streamId, connection)
    local count = streamReadUInt16(streamId) or 0
    self.rows = {}
    for _ = 1, count do
        local row = { fieldId = streamReadUInt16(streamId) }
        row.lowerMm     = fromWire(streamReadFloat32(streamId))
        row.ks          = fromWire(streamReadFloat32(streamId))
        row.stressPoint = fromWire(streamReadFloat32(streamId))
        row.rootDeep    = streamReadBool(streamId) == true
        row.evapDepl    = fromWire(streamReadFloat32(streamId))
        row.waterShort  = streamReadBool(streamId) == true
        self.rows[#self.rows + 1] = row
    end
    -- The engine's dispatch calls readStream only, never run (SCS #191).
    self:run(connection)
end

function CropStressFieldWaterEvent:run(connection)
    if g_server ~= nil then return end   -- the server never applies its own values

    local mgr = g_cropStressManager
    local fieldData = mgr ~= nil and mgr.soilSystem ~= nil and mgr.soilSystem.fieldData or nil
    if fieldData == nil then return end
    for _, row in ipairs(self.rows or {}) do
        -- A field the client does not have yet gets its values from the next
        -- full snapshot (CropStressMoistureInitEvent), which creates it.
        local target = fieldData[row.fieldId]
        if target ~= nil then
            target.lowerMm     = row.lowerMm
            target.lastKs      = row.ks
            target.stressPoint = row.stressPoint
            target.rootDeep    = row.rootDeep == true
            target.evapDepl    = row.evapDepl
            target.waterShort  = row.waterShort == true
        end
    end
end

-- ── Server: which fields to send ───────────────────────────

local function moved(a, b, step)
    if (a == nil) ~= (b == nil) then return true end
    if a == nil then return false end
    return math.abs(a - b) >= step
end

--- The rows to send now, sorted by field id, and the record of the last send
--- brought up to date for them. Pure apart from `sent`.
---@param fieldData table soilSystem.fieldData
---@param sent table fieldId -> the values last sent (kept by the caller)
function CropStressFieldWaterEvent.changedRows(fieldData, sent)
    local rows = {}
    for fieldId, d in pairs(fieldData or {}) do
        if d ~= nil and d.aggregateState ~= "UNAVAILABLE" and type(d.moisture) == "number"
           and type(d.lastKs) == "number" then
            local now = {
                fieldId = fieldId,
                lowerMm = type(d.lowerMm) == "number" and d.lowerMm or nil,
                ks = d.lastKs,
                stressPoint = type(d.stressPoint) == "number" and d.stressPoint or nil,
                rootDeep = d.rootDeep == true,
                evapDepl = type(d.evapDepl) == "number" and d.evapDepl or nil,
                waterShort = WaterBalance.isShort(d.lastTp, d.lastTa),
            }
            local last = sent[fieldId]
            if last == nil
               or moved(now.lowerMm, last.lowerMm, CropStressFieldWaterEvent.LOWER_STEP_MM)
               or moved(now.ks, last.ks, CropStressFieldWaterEvent.KS_STEP)
               or moved(now.stressPoint, last.stressPoint, CropStressFieldWaterEvent.POINT_STEP)
               or moved(now.evapDepl, last.evapDepl, CropStressFieldWaterEvent.DE_STEP)
               or now.rootDeep ~= last.rootDeep
               or now.waterShort ~= last.waterShort then
                rows[#rows + 1] = now
                sent[fieldId] = now
            end
        end
    end
    table.sort(rows, function(a, b) return a.fieldId < b.fieldId end)
    return rows
end

--- Server: broadcast the changed fields to every client. The record of the last
--- send lives on the manager, so a new mission starts with none. Returns the
--- number of fields sent.
function CropStressFieldWaterEvent.broadcastChanged(mgr)
    if g_server == nil or mgr == nil or mgr.soilSystem == nil then return 0 end
    mgr.fieldWaterSent = mgr.fieldWaterSent or {}
    local rows = CropStressFieldWaterEvent.changedRows(mgr.soilSystem.fieldData, mgr.fieldWaterSent)
    if #rows == 0 then return 0 end
    g_server:broadcastEvent(CropStressFieldWaterEvent.new(rows), false)
    return #rows
end
