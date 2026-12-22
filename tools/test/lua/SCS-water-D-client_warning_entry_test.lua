--!load: src/WaterBalance.lua, src/CropStressModifier.lua, src/integrations/CropStressNetworkSyncBridge.lua, src/events/CropStressMoistureInitEvent.lua, src/events/CropStressFieldWaterEvent.lua, src/CropStressManager.lua
-- #276 part D: a multiplayer client shows the crop Warning (#294) on the fields the host
-- shows it on. The host's rule reads part B's last hour (Tp above Ta); a client never
-- computes part B, so the host sends "short of water" with each field's water values.
--
-- Entry points: CropStressManager:pushMoistureToClients (the hourly push),
-- CropStressManager:sendInitialClientState (join), the events' writeStream -> readStream
-- (the engine's receive calls readStream only), the bridge's _onWriteState ->
-- _onReadState, and CropStressManager:isFieldStressing on the client, the one call every
-- screen makes.
--
-- BENCH ASSUMPTION: no FS25 engine. FieldState is a double (potato at stage 4, inside its
-- window). Float32 values go through float32 rounding, as on the wire.

-- ── engine doubles ─────────────────────────────────────────
function streamWriteUInt16(s, v) s.q[#s.q + 1] = { t = "u16", v = v } end
function streamReadUInt16(s)
    local e = s.q[s.r]
    if e == nil then s.underflows = s.underflows + 1; return nil end
    s.r = s.r + 1
    if e.t ~= "u16" then s.typeErrors = s.typeErrors + 1 end
    return e.v
end
local realWriteF32 = streamWriteFloat32
function streamWriteFloat32(s, v)
    realWriteF32(s, (string.unpack("<f", string.pack("<f", v))))
end
local function drained(s)
    return tostring(s.r == #s.q + 1) .. ":" .. s.typeErrors .. ":" .. s.underflows
end

FieldState = {}
FieldState.__index = FieldState
function FieldState.new() return setmetatable({ isValid = false }, FieldState) end
function FieldState:update() self.isValid, self.fruitTypeIndex, self.growthState = true, 5, 4 end
g_fruitTypeManager = { getFruitTypeByIndex = function(_, i) return i == 5 and { name = "POTATO" } or nil end }
CropStressSettingsSyncEvent = { sendAllToConnection = function() end }
g_fieldManager = nil
g_farmlandManager = nil
g_currentMission.isMissionStarted = false

local IDS = { 3, 5 }

local function newManager(fieldData)
    local m = setmetatable({ isInitialized = true }, CropStressManager)
    m.settings = { enabled = true }
    m.soilSystem = { fieldData = fieldData, refreshForPublication = function() return 0 end }
    m.stressModifier = CropStressModifier.new(m)
    m.fieldById = {}
    for _, fid in ipairs(IDS) do m.fieldById[fid] = { farmland = { id = fid }, posX = fid, posZ = fid } end
    return m
end

-- The host's fields after one hour of part B. 3 is short, 5 is not.
local function hostFields()
    return {
        [3] = { moisture = 0.48, soilType = "loamy", lastKs = 0.6, lastTp = 0.5, lastTa = 0.3 },
        [5] = { moisture = 0.48, soilType = "loamy", lastKs = 1.0, lastTp = 0.5, lastTa = 0.5 },
    }
end
local function clientFields()
    return { [3] = { moisture = 0.9, soilType = "loamy" }, [5] = { moisture = 0.9, soilType = "loamy" } }
end

local outbox
local function asHost(mgr)
    g_client = {}
    g_server = { broadcastEvent = function(_, ev) outbox[#outbox + 1] = ev end }
    g_cropStressManager = mgr
end
local function asClient(mgr)
    g_server, g_client, g_cropStressManager = nil, {}, mgr
end

local CLASSES = {}
local function deliver(cls, ev, client)
    local s = _sfMockStream()
    ev:writeStream(s, nil)          -- still the host's globals
    asClient(client)
    local rx = cls.emptyNew()
    rx:readStream(s, nil)
    return s
end
local function classOf(ev)
    local mt = getmetatable(ev)
    if mt == CropStressMoistureInitEvent_mt then return CropStressMoistureInitEvent end
    if mt == CropStressFieldWaterEvent_mt then return CropStressFieldWaterEvent end
end

-- One hourly push from the host, delivered to the client. `only` keeps one event class.
local function push(host, client, only)
    outbox = {}
    asHost(host)
    CropStressNetworkSyncBridge.active = false
    host:pushMoistureToClients()
    local sent = outbox
    local drains = {}
    for _, ev in ipairs(sent) do
        local cls = classOf(ev)
        if cls ~= nil and (only == nil or cls == only) then
            asHost(host)
            drains[#drains + 1] = drained(deliver(cls, ev, client))
        end
    end
    asClient(client)
    return table.concat(drains, " "), sent
end

local function shows(mgr)
    local out = {}
    for _, fid in ipairs(IDS) do
        local d = mgr.soilSystem.fieldData[fid]
        out[#out + 1] = tostring(mgr:isFieldStressing(fid, d and d.moisture))
    end
    return table.concat(out, ",")
end
local function onHost(host) asHost(host); return shows(host) end

local function group(name, fn)
    local ok, err = pcall(fn)
    if not ok then T.ok(name .. " [group crashed]", false, tostring(err)) end
end

-- =====================================================================
-- H: the hourly push without NetworkSync
-- =====================================================================
group("H", function()
    local host, client = newManager(hostFields()), newManager(clientFields())
    T.eq("H0 the host shows Warning on the short field only", onHost(host), "true,false")
    local d = push(host, client)
    T.eq("H1 [client] after the hourly push the client shows the same", shows(client), "true,false")
    T.eq("H2 both events drain exactly (write order = read order)", d, "true:0:0 true:0:0")

    -- the changed-fields event alone carries a flip, with no other value moving
    host.soilSystem.fieldData[3].lastTa = 0.5
    host.soilSystem.fieldData[5].lastTa = 0.3
    push(host, client, CropStressFieldWaterEvent)
    T.eq("H3 [client] the changed-fields event alone carries the flip both ways", shows(client), "false,true")
    local _, sent = push(host, client)
    local rows = 0
    for _, ev in ipairs(sent) do if classOf(ev) == CropStressFieldWaterEvent then rows = rows + #ev.rows end end
    T.eq("H4 nothing changed: the changed-fields event is not sent again", rows, 0)

    -- an hour with no reading (no water moved) ends the Warning
    host.soilSystem.fieldData[5].lastTp, host.soilSystem.fieldData[5].lastTa = 0.0, 0.0
    push(host, client, CropStressMoistureInitEvent)
    T.eq("H5 an hour with no reading: neither side shows it", onHost(host) .. " " .. shows(client),
        "false,false false,false")
end)

-- =====================================================================
-- J: join in progress (CropStressManager:sendInitialClientState)
-- =====================================================================
group("J", function()
    local host = newManager(hostFields())
    local client = newManager({ [5] = { moisture = 0.9, soilType = "loamy" } })   -- 3 not enumerated yet
    local got = {}
    outbox = {}
    asHost(host)
    host:sendInitialClientState({ sendEvent = function(_, ev) got[#got + 1] = ev end })
    for _, ev in ipairs(got) do
        local cls = classOf(ev)
        if cls ~= nil then asHost(host); deliver(cls, ev, client) end
    end
    asClient(client)
    T.eq("J1 [client] a joining client shows the Warning before the next hour", shows(client), "true,false")

    local fresh = hostFields()
    for _, d in pairs(fresh) do d.lastTp, d.lastTa, d.lastKs = nil, nil, nil end   -- loaded save, no hour yet
    local h2, c2 = newManager(fresh), newManager(clientFields())
    push(h2, c2, CropStressMoistureInitEvent)
    T.eq("J2 before the host's first hour neither side shows it", onHost(h2) .. " " .. shows(c2),
        "false,false false,false")
end)

-- =====================================================================
-- B: the NetworkSync bridge (hourly batch and its join snapshot)
-- =====================================================================
group("B", function()
    local function sync(host, client)
        asHost(host)
        local arr = CropStressNetworkSyncBridge._onWriteState()
        asClient(client)
        CropStressNetworkSyncBridge._onReadState(arr)
        return arr
    end
    local host, client = newManager(hostFields()), newManager(clientFields())
    local arr = sync(host, client)
    T.eq("B1 [client] the bridge payload gives the client the host's Warning", shows(client), "true,false")

    host.soilSystem.fieldData[3].lastTa = 0.5
    host.soilSystem.fieldData[5].lastTa = 0.3
    sync(host, client)
    T.eq("B2 [client] the next batch carries the flip both ways", shows(client), "false,true")

    -- a current fine map stands the moisture mirror down, not the water values
    client.soilSystem.isMoistureMapCurrent = function() return true end
    host.soilSystem.fieldData[3].lastTa = 0.3
    sync(host, client)
    T.eq("B3 [client] with a current fine map on the client the flag still applies", shows(client), "true,true")

    -- join: the field is not on the client yet
    local late = newManager({})
    sync(host, late)
    T.eq("B4 [client] a field the client did not have gets the flag with it", shows(late), "true,true")

    -- the blocks after the new one are still read
    host.stressModifier.heatStress[3] = 0.25
    local c3 = newManager(clientFields())
    sync(host, c3)
    T.near("B5 the heat block after the water blocks still arrives", c3.stressModifier.heatStress[3] or -1, 0.25, 1e-6)

    -- with all five blocks in one payload the last one, irrigation, is still read
    host.irrigationManager = { systems = { [11] = { isActive = true } } }
    local c5 = newManager(clientFields())
    c5.irrigationManager = {}
    sync(host, c5)
    local rows = c5.irrigationManager._publicAnimationStates or {}
    T.eq("B7 the irrigation block, after every field block, still arrives",
        tostring(#rows) .. ":" .. tostring(rows[1] and rows[1].systemId), "1:11")
    host.irrigationManager = nil

    -- a payload with no shortfall block (nothing to say) leaves no Warning
    local cut = {}
    for _, v in ipairs(arr) do
        if v == CropStressNetworkSyncBridge.SHORT_MARKER then break end
        cut[#cut + 1] = v
    end
    local c4 = newManager(clientFields())
    c4.soilSystem.fieldData[3].waterShort = true
    asClient(c4)
    CropStressNetworkSyncBridge._onReadState(cut)
    T.eq("B6 a payload without the shortfall block reads as not short", shows(c4), "false,false")
end)

-- =====================================================================
-- R: the rule's edges, the same on both sides
-- =====================================================================
group("R", function()
    local function both(tp, ta)
        local f = hostFields()
        f[3].lastTp, f[3].lastTa = tp, ta
        local host, client = newManager(f), newManager(clientFields())
        local h = onHost(host)
        push(host, client, CropStressMoistureInitEvent)
        return h .. " " .. shows(client)
    end
    T.eq("R1 a shortfall too small for Float32 reads the same on both sides",
        both(0.5, 0.5 - 1e-8), "true,false true,false")
    T.eq("R8 rounding noise (Ta one step under Tp) is not a shortfall, on either side",
        both(0.1 * 3, 0.3), "false,false false,false")
    T.eq("R2 no Ta with a Tp: short", both(0.5, nil), "true,false true,false")
    T.eq("R3 a negative Ta counts as 0: short", both(0.5, -1), "true,false true,false")
    T.eq("R4 no demand (Tp 0): not short", both(0.0, 0.0), "false,false false,false")
    T.eq("R5 a NaN reading: not short", both(0 / 0, 0.1), "false,false false,false")

    -- the host's own rule follows its hour, never a received flag
    local host = newManager(hostFields())
    host.soilSystem.fieldData[3].lastTa = 0.5
    host.soilSystem.fieldData[3].waterShort = true
    T.eq("R6 on the host the hour decides, not a stored flag", onHost(host), "false,false")

    -- the switch is the client's synced setting
    local h, client = newManager(hostFields()), newManager(clientFields())
    push(h, client)
    client.settings.enabled = false
    asClient(client)
    T.eq("R7 switched off: the client shows nothing", shows(client), "false,false")
end)
