-- ============================================================
-- CropStressWinterStateEvent.lua  (SCS water part C, #275)
--
-- Server to clients: the map's winter state, at join and when it changes
-- (WinterWater:publish). A client never computes part C.
--
-- Wire format:
--   snowWaterMm : Float32
--   meltMm      : Float32  (melt of the last game hour)
--   frozen      : Bool
-- ============================================================

CropStressWinterStateEvent = CropStressWinterStateEvent or {}
CropStressWinterStateEvent_mt = Class(CropStressWinterStateEvent, Event)

InitEventClass(CropStressWinterStateEvent, "CropStressWinterStateEvent")

function CropStressWinterStateEvent.emptyNew()
    return Event.new(CropStressWinterStateEvent_mt)
end

function CropStressWinterStateEvent.new(snowWaterMm, meltMm, frozen)
    local self = Event.new(CropStressWinterStateEvent_mt)
    self.snowWaterMm, self.meltMm, self.frozen = snowWaterMm or 0, meltMm or 0, frozen == true
    return self
end

function CropStressWinterStateEvent:writeStream(streamId, connection)
    streamWriteFloat32(streamId, self.snowWaterMm)
    streamWriteFloat32(streamId, self.meltMm)
    streamWriteBool(streamId, self.frozen)
end

function CropStressWinterStateEvent:readStream(streamId, connection)
    self.snowWaterMm = streamReadFloat32(streamId)
    self.meltMm = streamReadFloat32(streamId)
    self.frozen = streamReadBool(streamId) == true
    -- The engine's dispatch calls readStream only, never run (SCS #191).
    self:run(connection)
end

function CropStressWinterStateEvent:run(connection)
    if g_server ~= nil then return end   -- the server never applies its own values
    local mgr = g_cropStressManager
    if mgr == nil or mgr.winterWater == nil then return end
    mgr.winterWater:applyNetState(self.snowWaterMm, self.meltMm, self.frozen)
end
