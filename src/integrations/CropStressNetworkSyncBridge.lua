-- =========================================================
-- FS25 Seasonal Crop Stress - NetworkSync bridge
-- =========================================================
-- Author: TisonK
-- =========================================================
-- Optional bridge to FS25_NetworkSync (bedrock mod 2). SeasonalCropStress ships
-- standalone, so this is strictly delegate-when-present:
--   * NetworkSync installed -> the ongoing hourly moisture/stress broadcast is
--     folded into NetworkSync's single 1Hz whole-field-map batch instead of a
--     per-hour CropStressMoistureInitEvent.
--   * NetworkSync absent     -> nothing changes; the hourly broadcast fires as
--     before.
--
-- WHAT WE DELEGATE, AND WHAT WE DO NOT:
--   * Delegated: the ongoing per-hour moisture/stress push (onHourlyTick). When
--     the bridge is active that site calls markFieldDirty() instead of
--     broadcasting; NetworkSync reserializes the whole field map on the next 1Hz
--     tick and broadcasts it once.
--   * NOT delegated: the join full-sync (sendInitialClientState sends settings
--     via CropStressSettingsSyncEvent + the field snapshot via
--     CropStressMoistureInitEvent). That path stays live as the join guarantee.
--     Settings are SettingsHub's domain, not NetworkSync's, so they are untouched
--     here.
--
-- The wire payload mirrors CropStressMoistureInitEvent: per field the fieldId
-- plus moisture and stress, then (SCS-274) part B's lowerMm, Ks, stress point and
-- deep-root flag in a block behind WATER_MARKER. No soilType on the wire (clients
-- keep their own, corrected by enumerateFields), matching the event's run().
--
-- The cross-mod handle is g_currentMission.networkSync (the bare g_networkSync
-- global is only visible inside NetworkSync's own mod environment). Registration
-- is order-independent.
-- =========================================================

CropStressNetworkSyncBridge = CropStressNetworkSyncBridge or {}

-- Provisional module id. This is the network CHANNEL and the join-snapshot key, so
-- it must be locked with Claude(A) before release (a later rename desyncs a mixed
-- lobby). Follows the locked <Mod>_<Thing> convention shared with StateLedger.
CropStressNetworkSyncBridge.MODULE_ID = "SeasonalCropStress_Sync"
CropStressNetworkSyncBridge.CHANNEL   = "SeasonalCropStress_Sync"

CropStressNetworkSyncBridge.active = false   -- NetworkSync present and we registered

local function clamp01(v)
    v = tonumber(v) or 0
    if v < 0 then return 0 end
    if v > 1 then return 1 end
    return v
end

-- Resolve the manager from the canonical global (visible inside our own mod env),
-- with the mission handle as a fallback.
local function getManager()
    return g_cropStressManager or (g_currentMission and g_currentMission.cropStressManager)
end

-- =========================================================
-- Pure serialize / deserialize (server writes, client reads)
-- =========================================================

-- SCS-046 A (F200): the public irrigation animation row appended after the
-- moisture prefix, behind a sentinel so an older payload without it reads
-- neutral-absent. Codes are numeric and public only (no owner or source).
CropStressNetworkSyncBridge.IRR_MARKER = "__SCS_IRR__"
-- #248: heat and frost rows, after the moisture prefix and before the irrigation
-- block, behind their own sentinel. A payload without it reads as "not sent".
CropStressNetworkSyncBridge.TEMP_MARKER = "__SCS_TEMP__"
CropStressNetworkSyncBridge.IRR_ACTIVITY = { OFF = 0, RUNNING = 1, RAIN_PAUSED = 2 }
CropStressNetworkSyncBridge.IRR_PAUSE    = { NONE = 0, RAIN_KEY_TRIPPED = 1, INPUT_UNAVAILABLE = 2 }
CropStressNetworkSyncBridge.IRR_NEXT     = { NONE = 0, DRY_RESET = 1, PLAYER_ACTION = 2 }

-- SCS-274 (part B, row 8b): per field lowerMm, Ks, stress point (each -1 for
-- none) and the deep-root flag (1 or 0), behind a sentinel after the moisture
-- rows. A payload without it (written before part B) reads as "no part B values"
-- and the client keeps the values it has.
CropStressNetworkSyncBridge.WATER_MARKER = "__SCS_WATER__"
-- SCS-274: a block of its own for the surface-layer depletion De (mm), so a
-- reader that knows only the water block skips it and a payload without it
-- reads as no De. Rows: fieldId, De (-1 for none).
CropStressNetworkSyncBridge.DE_MARKER = "__SCS_DE__"
-- #276: a block of its own for "the host's last hour fell short" (Tp above Ta),
-- which the client's crop Warning reads. Rows: fieldId, 1 or 0.
CropStressNetworkSyncBridge.SHORT_MARKER = "__SCS_SHORT__"

local function waterToWire(v)
    if type(v) ~= "number" or v ~= v then return -1 end
    return v
end
local function waterFromWire(v)
    v = tonumber(v)
    if v == nil or v < 0 then return nil end
    return v
end

-- Flatten moisture/stress into one primitive array (the shape NetworkSync expects).
-- arr[1] = field count, then per field: fieldId, moisture, stress. Then (SCS-274)
-- the part B block: WATER_MARKER, row count, then per row written above fieldId,
-- lowerMm, Ks, stress point (each -1 for none), deep flag. The block is left out
-- when no field has had its first part B hour (no number in lastKs), as in a
-- payload from before part B.
-- #248: when heatStress or frostStress is given, a TEMP_MARKER block follows:
-- the row count, then per field: fieldId, heat, frost (the same fields).
function CropStressNetworkSyncBridge.serializeFields(fieldData, fieldStress, heatStress, frostStress)
    local arr = { 0 }   -- slot 1 reserved for the count
    local n = 0
    local water = {}
    local anyWater = false
    local ids = {}
    for fieldId, entry in pairs(fieldData or {}) do
        -- RSF-F245 item 5: an unavailable field's row is left out entirely, never
        -- sent as 0.0 (client truth for it is RSF-F249's).
        if entry ~= nil and entry.aggregateState ~= "UNAVAILABLE" and type(entry.moisture) == "number" then
            n = n + 1
            arr[#arr + 1] = fieldId
            arr[#arr + 1] = entry.moisture
            arr[#arr + 1] = (fieldStress and fieldStress[fieldId]) or 0.0
            water[#water + 1] = { fieldId, waterToWire(entry.lowerMm), waterToWire(entry.lastKs),
                                  waterToWire(entry.stressPoint), entry.rootDeep == true and 1 or 0 }
            anyWater = anyWater or type(entry.lastKs) == "number"
            ids[#ids + 1] = fieldId
        end
    end
    arr[1] = n
    if anyWater then
        arr[#arr + 1] = CropStressNetworkSyncBridge.WATER_MARKER
        arr[#arr + 1] = #water
        for r = 1, #water do
            for c = 1, 5 do arr[#arr + 1] = water[r][c] end
        end
        local deRows = {}
        for r = 1, #water do
            local entry = fieldData[water[r][1]]
            deRows[#deRows + 1] = { water[r][1], waterToWire(entry ~= nil and entry.evapDepl or nil) }
        end
        arr[#arr + 1] = CropStressNetworkSyncBridge.DE_MARKER
        arr[#arr + 1] = #deRows
        for r = 1, #deRows do
            arr[#arr + 1] = deRows[r][1]
            arr[#arr + 1] = deRows[r][2]
        end
        arr[#arr + 1] = CropStressNetworkSyncBridge.SHORT_MARKER
        arr[#arr + 1] = #water
        for r = 1, #water do
            local fieldId = water[r][1]
            local entry = fieldData[fieldId]
            arr[#arr + 1] = fieldId
            arr[#arr + 1] = WaterBalance.isShort(entry.lastTp, entry.lastTa) and 1 or 0
        end
    end
    if heatStress ~= nil or frostStress ~= nil then
        arr[#arr + 1] = CropStressNetworkSyncBridge.TEMP_MARKER
        arr[#arr + 1] = #ids
        for _, fieldId in ipairs(ids) do
            arr[#arr + 1] = fieldId
            arr[#arr + 1] = (heatStress  and heatStress[fieldId])  or 0.0
            arr[#arr + 1] = (frostStress and frostStress[fieldId]) or 0.0
        end
    end
    return arr
end

-- SCS-274: read the part B block that starts at arr[i] (the marker). Returns the
-- rows (fieldId -> values) and the index after the block.
local function readWaterBlock(arr, i)
    i = i + 1
    local n = tonumber(arr[i]) or 0
    i = i + 1
    local water = {}
    for _ = 1, n do
        local fieldId = arr[i]; i = i + 1
        if fieldId == nil then break end
        local lowerMm = waterFromWire(arr[i]); i = i + 1
        local ks      = waterFromWire(arr[i]); i = i + 1
        local point   = waterFromWire(arr[i]); i = i + 1
        local deep    = (arr[i] or 0) == 1; i = i + 1
        if ks ~= nil then ks = clamp01(ks) end
        if point ~= nil then point = clamp01(point) end
        water[fieldId] = { lowerMm = lowerMm, lastKs = ks, stressPoint = point, rootDeep = deep }
    end
    return water, i
end

-- SCS-274: read the De block that starts at arr[i] (its marker) into the rows
-- of `water` (fieldId -> evapDepl). Returns the index after the block.
local function readDeBlock(arr, i, deOut)
    i = i + 1
    local n = tonumber(arr[i]) or 0
    i = i + 1
    for _ = 1, n do
        local fieldId = arr[i]; i = i + 1
        if fieldId == nil then break end
        deOut[fieldId] = waterFromWire(arr[i]); i = i + 1
    end
    return i
end

-- #276: read the short-of-water block that starts at arr[i] (its marker) into
-- `shortOut` (fieldId -> bool). Returns the index after the block.
local function readShortBlock(arr, i, shortOut)
    i = i + 1
    local n = tonumber(arr[i]) or 0
    i = i + 1
    for _ = 1, n do
        local fieldId = arr[i]; i = i + 1
        if fieldId == nil then break end
        shortOut[fieldId] = arr[i] == 1; i = i + 1
    end
    return i
end

-- #248: read the heat and frost block that starts at arr[i] (the marker).
local function readTemperatureBlock(arr, i)
    i = i + 1
    local n = tonumber(arr[i]) or 0
    i = i + 1
    local temperature = {}
    for _ = 1, n do
        local fieldId = arr[i]; i = i + 1
        if fieldId == nil then break end
        local heat  = clamp01(arr[i]); i = i + 1
        local frost = clamp01(arr[i]); i = i + 1
        temperature[fieldId] = { heat = heat, frost = frost }
    end
    return temperature, i
end

-- Read the public irrigation block that starts at arr[i] (the marker). Returns the
-- rows and the index after the block.
local function readIrrigationBlock(arr, i)
    i = i + 1
    local n = tonumber(arr[i]) or 0
    i = i + 1
    local irrigation = {}
    for _ = 1, n do
        local systemId = arr[i]; i = i + 1
        if systemId == nil then break end
        local isActive = (arr[i] or 0) == 1; i = i + 1
        local tripped  = (arr[i] or 0) == 1; i = i + 1
        local activity = tonumber(arr[i]) or 0; i = i + 1
        local pause    = tonumber(arr[i]) or 0; i = i + 1
        local nextWake = tonumber(arr[i]) or 0; i = i + 1
        local revision = tonumber(arr[i]) or 0; i = i + 1
        irrigation[#irrigation + 1] = {
            systemId = systemId, isActive = isActive, tripped = tripped,
            activityStateCode = activity, pauseReasonCode = pause,
            nextWakeKindCode = nextWake, stateRevision = revision,
        }
    end
    return irrigation, i
end

-- Rebuild moisture + stress maps from the flat array. Pure: no live apply. Never
-- crashes on a short or malformed array. Returns a third value, the parsed public
-- irrigation rows (nil when the payload carries none), and a fourth (SCS-274),
-- fieldId -> { lowerMm, lastKs, stressPoint, rootDeep, evapDepl, waterShort } (nil when the payload
-- carries no part B block, as one written before part B), and a fifth (#248),
-- fieldId -> { heat, frost } (nil when the payload carries no heat and frost block).
function CropStressNetworkSyncBridge.deserializeFields(arr)
    local fieldData   = {}
    local fieldStress = {}
    local irrigation  = nil
    local water       = nil
    if type(arr) ~= "table" then return fieldData, fieldStress, irrigation, water, nil end

    local i = 1
    local count = tonumber(arr[i]) or 0
    i = i + 1

    for _ = 1, count do
        local fieldId = arr[i]; i = i + 1
        if fieldId == nil then break end
        local moisture = clamp01(arr[i]); i = i + 1
        local stress   = clamp01(arr[i]); i = i + 1
        fieldData[fieldId]   = { moisture = moisture }
        fieldStress[fieldId] = stress
    end

    -- Optional blocks behind their sentinels, in any order, each read once
    -- (the server writes part B's blocks, then #248's heat and frost block, then
    -- the irrigation block).
    local deRows = nil
    local shortRows = nil
    local temperature = nil
    for _ = 1, 5 do
        if arr[i] == CropStressNetworkSyncBridge.WATER_MARKER and water == nil then
            water, i = readWaterBlock(arr, i)
        elseif arr[i] == CropStressNetworkSyncBridge.DE_MARKER and deRows == nil then
            deRows = {}
            i = readDeBlock(arr, i, deRows)
        elseif arr[i] == CropStressNetworkSyncBridge.SHORT_MARKER and shortRows == nil then
            shortRows = {}
            i = readShortBlock(arr, i, shortRows)
        elseif arr[i] == CropStressNetworkSyncBridge.TEMP_MARKER and temperature == nil then
            temperature, i = readTemperatureBlock(arr, i)
        elseif arr[i] == CropStressNetworkSyncBridge.IRR_MARKER and irrigation == nil then
            irrigation, i = readIrrigationBlock(arr, i)
        end
    end
    if water ~= nil and deRows ~= nil then
        for fieldId, de in pairs(deRows) do
            if water[fieldId] ~= nil then water[fieldId].evapDepl = de end
        end
    end
    if water ~= nil and shortRows ~= nil then
        for fieldId, short in pairs(shortRows) do
            if water[fieldId] ~= nil then water[fieldId].waterShort = short end
        end
    end
    return fieldData, fieldStress, irrigation, water, temperature
end

-- Append the seven-field public irrigation rows to the moisture payload.
function CropStressNetworkSyncBridge.serializeIrrigation(mgr)
    local irr = mgr ~= nil and mgr.irrigationManager or nil
    if irr == nil or irr.systems == nil then return {} end
    local rows = {}
    for id, sys in pairs(irr.systems) do
        local fitted = sys.rainKeyFitted == true
        local tripped = sys.rainKeyTripped == true
        local inputOk = sys.rainKeyInputState == "OK"
        local activity
        if fitted and tripped then activity = CropStressNetworkSyncBridge.IRR_ACTIVITY.RAIN_PAUSED
        elseif sys.isActive == true then activity = CropStressNetworkSyncBridge.IRR_ACTIVITY.RUNNING
        else activity = CropStressNetworkSyncBridge.IRR_ACTIVITY.OFF end
        local pause
        if fitted and tripped then pause = CropStressNetworkSyncBridge.IRR_PAUSE.RAIN_KEY_TRIPPED
        elseif fitted and not inputOk then pause = CropStressNetworkSyncBridge.IRR_PAUSE.INPUT_UNAVAILABLE
        else pause = CropStressNetworkSyncBridge.IRR_PAUSE.NONE end
        local nextWake
        if fitted and tripped then nextWake = CropStressNetworkSyncBridge.IRR_NEXT.DRY_RESET
        elseif fitted and not inputOk then nextWake = CropStressNetworkSyncBridge.IRR_NEXT.PLAYER_ACTION
        else nextWake = CropStressNetworkSyncBridge.IRR_NEXT.NONE end
        rows[#rows + 1] = {
            id, sys.isActive == true and 1 or 0, tripped and 1 or 0,
            activity, pause, nextWake, sys.rainKeyStateRevision or 0,
        }
    end
    table.sort(rows, function(a, b) return a[1] < b[1] end)
    local out = { CropStressNetworkSyncBridge.IRR_MARKER, #rows }
    for r = 1, #rows do
        for c = 1, #rows[r] do out[#out + 1] = rows[r][c] end
    end
    return out
end

-- =========================================================
-- NetworkSync callbacks (plain functions - called with no self)
-- =========================================================

-- Server: hand NetworkSync the whole moisture/stress map for the next batch,
-- followed by the public seven-field irrigation animation rows (SCS-046 A).
function CropStressNetworkSyncBridge._onWriteState()
    local mgr = getManager()
    local soilSystem     = mgr and mgr.soilSystem
    local stressModifier = mgr and mgr.stressModifier
    -- RSF-F245 item 6: refresh before the snapshot reads the slots.
    if soilSystem ~= nil and type(soilSystem.refreshForPublication) == "function" then
        soilSystem:refreshForPublication()
    end
    local arr = CropStressNetworkSyncBridge.serializeFields(
        soilSystem and soilSystem.fieldData or {},
        stressModifier and stressModifier.fieldStress or {},
        stressModifier and stressModifier.heatStress or {},
        stressModifier and stressModifier.frostStress or {}
    )
    local irrBlock = CropStressNetworkSyncBridge.serializeIrrigation(mgr)
    for i = 1, #irrBlock do arr[#arr + 1] = irrBlock[i] end
    return arr
end

-- Client: apply a received whole moisture/stress map. Mirrors
-- CropStressMoistureInitEvent:run - update existing moisture, create a minimal
-- entry for a not-yet-enumerated field, set stress, then rebuild the field map.
-- SCS-039 v2.1 (SDS 3.8): the NetworkSync aggregate may update legacy scalars
-- only while the SCS fine map is NOT the current authority. Once the SCS event
-- barrier has published a current fine map (isMoistureMapCurrent), the mirror
-- must not fight it; it can never seed fine staging or claim fine currentness.
function CropStressNetworkSyncBridge._onReadState(arr)
    if g_server ~= nil then return end   -- server never applies its own state

    local mgr = getManager()
    if mgr == nil or mgr.soilSystem == nil or mgr.stressModifier == nil then return end

    -- SCS-046 A: the public irrigation animation rows update on a pure client
    -- regardless of the moisture fine-map barrier (they are not ground truth).
    local fieldData, fieldStress, irrigation, water, temperature =
        CropStressNetworkSyncBridge.deserializeFields(arr)
    if mgr.irrigationManager ~= nil then
        mgr.irrigationManager._publicAnimationStates = irrigation or {}
    end

    -- SCS-274: part B's values have no copy on the fine map, so they apply on
    -- both paths below (the fine map's stand-down and the moisture mirror), to
    -- the fields the client already has. A client never computes part B.
    local function applyWater()
        for fieldId, row in pairs(water or {}) do
            local target = mgr.soilSystem.fieldData[fieldId]
            if target ~= nil then
                target.lowerMm     = row.lowerMm
                target.lastKs      = row.lastKs
                target.stressPoint = row.stressPoint
                target.rootDeep    = row.rootDeep == true
                target.evapDepl    = row.evapDepl
                target.waterShort  = row.waterShort == true
            end
        end
    end

    -- SCS-039 v2.1 (SDS 3.8): the NetworkSync aggregate may update legacy scalars
    -- only while the SCS fine map is NOT the current authority. Once the SCS event
    -- barrier has published a current fine map (isMoistureMapCurrent), the mirror
    -- must not fight it; it can never seed fine staging or claim fine currentness.
    if mgr.soilSystem.isMoistureMapCurrent ~= nil and mgr.soilSystem:isMoistureMapCurrent() then
        applyWater()
        return   -- a current SCS fine map owns the ground; the moisture mirror stands down
    end

    for fieldId, entry in pairs(fieldData) do
        local existing = mgr.soilSystem.fieldData[fieldId]
        if type(entry.moisture) ~= "number" then
            -- RSF-F245: a receive never writes a non-number.
        elseif existing ~= nil then
            existing.moisture = entry.moisture
        else
            -- [SCS-036] NO soilType key: an absent key is detectable and the
            -- backfill (enumerateFields) repairs it on the next rebuild. The
            -- old "loamy" placeholder was the same string as a real answer, so
            -- no code could tell them apart. The hourly loop already lands
            -- missing classes on loam, so the join window behaves identically
            -- to today and the first rebuild makes the value right.
            mgr.soilSystem.fieldData[fieldId] = { moisture = entry.moisture }
        end
        mgr.stressModifier.fieldStress[fieldId] = fieldStress[fieldId] or 0.0
        -- #248: the host's heat and frost, when the payload carries them.
        local t = temperature and temperature[fieldId]
        if t ~= nil and type(mgr.stressModifier.setSyncedTemperatureStress) == "function" then
            mgr.stressModifier:setSyncedTemperatureStress(fieldId, t.heat, t.frost)
        end
    end
    applyWater()

    -- Rebuild field map only when fields are ready; on MP join the field manager
    -- may not yet be populated. The field-ready updater handles initial enumeration.
    -- BUILD 19:47: same shape as the init event. State above is applied every time; the
    -- map walk is the part that waits for the player to be in.
    if g_currentMission ~= nil and g_currentMission.isMissionStarted == true
        and mgr.buildFieldMap ~= nil and g_fieldManager ~= nil and g_fieldManager.fields ~= nil then
        mgr:buildFieldMap()
    end
end

-- =========================================================
-- Public: flag the module dirty for the next 1Hz batch.
-- =========================================================
-- Called at the hourly broadcast site when the bridge is active. Per-hour
-- granularity collapses to "the field map changed"; NetworkSync reserializes the
-- whole map once on the next tick. No-op when not active.
function CropStressNetworkSyncBridge.markFieldDirty()
    if not CropStressNetworkSyncBridge.active then return end
    local ns = (g_currentMission and g_currentMission.networkSync) or g_networkSync
    if ns ~= nil then ns:markDirty(CropStressNetworkSyncBridge.MODULE_ID) end
end

-- =========================================================
-- Registration (loadMission00Finished)
-- =========================================================
function CropStressNetworkSyncBridge.register(mgr)
    -- Reset per-load so a map swap / reload starts clean.
    CropStressNetworkSyncBridge.active = false

    local ns = (g_currentMission and g_currentMission.networkSync) or g_networkSync
    if ns == nil then
        print("[CropStress] NetworkSync not detected; MP moisture sync uses its own event classes")
        return
    end

    -- SCS-039 v2.1 (SDS 3.8): the bridge is active only when the outer pcall
    -- succeeds AND registerModule returns EXACTLY true. A non-throwing nil/false
    -- return was previously misread as an active registration.
    local registered = false
    local ok, err = pcall(function()
        registered = ns:registerModule(CropStressNetworkSyncBridge.MODULE_ID, {
            channel      = CropStressNetworkSyncBridge.CHANNEL,
            onWriteState = CropStressNetworkSyncBridge._onWriteState,
            onReadState  = CropStressNetworkSyncBridge._onReadState,
        })
    end)

    if ok and registered == true then
        CropStressNetworkSyncBridge.active = true
        print(string.format("[CropStress] Registered with NetworkSync as '%s' (hourly moisture broadcast now batches through NetworkSync)",
            CropStressNetworkSyncBridge.MODULE_ID))
    else
        CropStressNetworkSyncBridge.active = false
        print(string.format("[CropStress] NetworkSync registration failed or refused: %s (falling back to moisture event class)",
            tostring(err)))
    end
end
