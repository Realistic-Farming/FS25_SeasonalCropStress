--!load: src/WaterBalance.lua, src/CropCoefficient.lua, src/WeatherIntegration.lua, src/CropConsultant.lua, src/integrations/CropStressNetworkSyncBridge.lua, src/events/CropStressMoistureInitEvent.lua, src/events/CropStressFieldWaterEvent.lua, src/CropStressModifier.lua, src/CropStressManager.lua
-- SCS-274 (spec part B) criterion 22: after join and after an hourly push, a
-- client's getFieldWater, getKs and getStressPoint equal the server's, with
-- NetworkSync (the bridge) and without it (CropStressFieldWaterEvent); a client
-- never computes part B.
--
-- Entry points: CropStressMoistureInitEvent writeStream -> readStream (the
-- engine's receive calls readStream only), CropStressManager:pushMoistureToClients
-- (the hourly push), the bridge's _onWriteState -> _onReadState, and the
-- manager's real getters on both sides. Float32 values go through float32
-- rounding here (the prelude passes doubles through), so "equal" is within
-- float32 rounding on the event wire.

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

local function fakeSoil(fieldData)
    return {
        fieldData = fieldData,
        hourlyCalls = 0,
        getMoisture = function(self, fid) local d = self.fieldData[fid]; return d and d.moisture or nil end,
        refreshForPublication = function() return 0 end,
        hourlyUpdate = function(self) self.hourlyCalls = self.hourlyCalls + 1 end,
        checkDayFallback = function() end,
        getCriticalMoisture = function() return 0.25 end,
    }
end

local function newManager(fieldData)
    local m = setmetatable({}, CropStressManager)
    m.settings = { enabled = true }
    m.soilSystem = fakeSoil(fieldData)
    m.stressModifier = { fieldStress = {}, hourlyUpdate = function() end }
    return m
end

local function serverFields()
    return {
        -- deep-rooted, top layer dry, the lower layer carries it (Ks 1, no stress point)
        [3] = { moisture = 0.20, soilType = "loamy", lowerMm = 60.25, lastKs = 1.0, stressPoint = nil, rootDeep = true },
        -- shallow, stressed
        [5] = { moisture = 0.45, soilType = "sandy", lowerMm = 12.5, lastKs = 0.789, stressPoint = 0.52, rootDeep = false },
        -- before its first part B hour
        [8] = { moisture = 0.60, soilType = "clay" },
        -- unavailable (RSF-F245): never sent
        [9] = { moisture = nil, aggregateState = "UNAVAILABLE", soilType = "loamy", lowerMm = 50, lastKs = 0.5, stressPoint = 0.4, rootDeep = true },
    }
end

-- The client as enumerateFields leaves it: soil types known, stale values.
local function clientFields()
    local stale = { moisture = 0.9, lowerMm = 999, lastKs = 0.1, stressPoint = 0.7, rootDeep = false }
    local out = {}
    for fid, st in pairs({ [3] = "loamy", [5] = "sandy", [8] = "clay" }) do
        local d = { soilType = st }
        for k, v in pairs(stale) do d[k] = v end
        out[fid] = d
    end
    return out
end

local function same(a, b, tol)
    if a == nil or b == nil then return a == b end
    if type(a) == "number" then return math.abs(a - b) <= tol end
    return a == b
end

local WATER_KEYS = { "mm", "tawMm", "lowerMm", "lowerTawMm", "rootZoneMm", "rootZoneTawMm", "ks", "stressPoint", "rootDeep" }

--- One row per field: the client's getters equal the server's.
local function compare(label, server, client, fid, tol)
    tol = tol or 1e-4
    local sw, cw = server:getFieldWater(fid), client:getFieldWater(fid)
    local bad = {}
    if (sw == nil) ~= (cw == nil) then
        bad[#bad + 1] = "getFieldWater nil on one side"
    elseif sw ~= nil then
        for _, k in ipairs(WATER_KEYS) do
            if not same(sw[k], cw[k], tol) then
                bad[#bad + 1] = string.format("%s server %s client %s", k, tostring(sw[k]), tostring(cw[k]))
            end
        end
    end
    if not same(server:getKs(fid), client:getKs(fid), 1e-6) then
        bad[#bad + 1] = "getKs " .. tostring(server:getKs(fid)) .. " vs " .. tostring(client:getKs(fid))
    end
    if not same(server:getStressPoint(fid), client:getStressPoint(fid), 1e-6) then
        bad[#bad + 1] = "getStressPoint " .. tostring(server:getStressPoint(fid)) .. " vs " .. tostring(client:getStressPoint(fid))
    end
    T.ok(label .. " field " .. fid, #bad == 0, table.concat(bad, "; "))
end

local function asServer(mgr, sink)
    g_client = {}
    g_server = { broadcastEvent = function(_, ev) if sink then sink[#sink + 1] = ev end end }
    g_cropStressManager = mgr
end

local function asClient(mgr)
    g_server = nil
    g_client = {}
    g_cropStressManager = mgr
end

g_currentMission.isMissionStarted = false   -- the field-map walk after a receive stays out

-- Delivers an event the way the engine's receive does: write, read (no run).
local function deliver(cls, ev, server, client)
    asServer(server)
    local s = _sfMockStream()
    ev:writeStream(s, nil)
    asClient(client)
    local rx = cls.emptyNew()
    rx:readStream(s, nil)
    return s
end

-- =====================================================================
-- J: join (CropStressMoistureInitEvent)
-- =====================================================================
local server = newManager(serverFields())
local client = newManager(clientFields())
do
    local s = deliver(CropStressMoistureInitEvent,
        CropStressMoistureInitEvent.new(server.soilSystem.fieldData, server.stressModifier.fieldStress), server, client)
    T.eq("J0 [the join stream drains exactly: write order = read order]", drained(s), "true:0:0")
    T.eq("J0b three rows of eleven values (eight, heat and frost, the #276 flag; the unavailable field is left out)", #s.q, 1 + 3 * 11)
    for _, fid in ipairs({ 3, 5, 8 }) do compare("J1 after join the client's getters equal the server's:", server, client, fid) end
    T.eq("J2 a nil stress point arrives as nil (sent as -1)", client:getStressPoint(3), nil)
    T.eq("J3 a field before its first part B hour has no Ks or lower layer on the client",
        tostring(client:getKs(8)) .. ":" .. tostring(client.soilSystem.fieldData[8].lowerMm), "nil:nil")
    T.eq("J4 the unavailable field is not created on the client", client.soilSystem.fieldData[9], nil)
    local fw = client:getFieldWater(3)
    T.near("J5 deep crop: root zone = top + lower layer", fw.rootZoneMm, WaterBalance.valueToMm(0.20, WaterBalance.SOILS.loamy) + 60.25, 1e-3)
    T.near("J6 deep crop: root zone TAW = 155 + 77.5", fw.rootZoneTawMm, 232.5, 1e-9)
    local fw5 = client:getFieldWater(5)
    T.near("J7 shallow crop: root zone = top layer only", fw5.rootZoneMm, fw5.mm, 1e-9)
end

-- =====================================================================
-- H: hourly push without NetworkSync (CropStressFieldWaterEvent)
-- =====================================================================
do
    CropStressNetworkSyncBridge.active = false
    local sent = {}
    asServer(server, sent)
    server:pushMoistureToClients()
    local fw = {}
    for _, ev in ipairs(sent) do
        if getmetatable(ev) == CropStressFieldWaterEvent_mt then fw[#fw + 1] = ev end
    end
    T.eq("H0 [reached: the hourly push sends one field-water event beside the init broadcast]", #sent .. ":" .. #fw, "2:1")
    local ids = {}
    for _, r in ipairs(fw[1].rows) do ids[#ids + 1] = r.fieldId end
    T.eq("H1 the first send carries every field with part B values (not 8, not the unavailable 9)", table.concat(ids, ","), "3,5")

    -- An hour later: field 5 moves past every step, field 3 by under 1 mm, field 8 gets its first values.
    local d = server.soilSystem.fieldData
    d[5].lastKs, d[5].lowerMm, d[5].stressPoint = 0.70, 10.0, 0.55
    d[3].lowerMm = 59.5
    d[8].lastKs, d[8].lowerMm, d[8].stressPoint, d[8].rootDeep = 0.95, 70.0, 0.31, true
    sent = {}
    asServer(server, sent)
    server:pushMoistureToClients()
    fw = nil
    for _, ev in ipairs(sent) do
        if getmetatable(ev) == CropStressFieldWaterEvent_mt then fw = ev end
    end
    ids = {}
    for _, r in ipairs(fw and fw.rows or {}) do ids[#ids + 1] = r.fieldId end
    T.eq("H2 the second send carries the changed fields only (3 moved 0.75 mm)", table.concat(ids, ","), "5,8")

    -- The client receives only the field-water event (the init broadcast is held back here).
    local s = deliver(CropStressFieldWaterEvent, fw, server, client)
    T.eq("H3 [the field-water stream drains exactly]", drained(s), "true:0:0")
    T.eq("H3b two rows of seven values", #s.q, 1 + 2 * 7)
    compare("H4 after the push the client's getters equal the server's:", server, client, 5)
    compare("H4", server, client, 8)
    T.near("H5 field 3, not sent, stays within the 1 mm step of the server",
        client.soilSystem.fieldData[3].lowerMm - server.soilSystem.fieldData[3].lowerMm, 0.75, 1e-4)

    -- The init broadcast of the same hour brings every field to the server's values.
    for _, ev in ipairs(sent) do
        if getmetatable(ev) == CropStressMoistureInitEvent_mt then deliver(CropStressMoistureInitEvent, ev, server, client) end
    end
    for _, fid in ipairs({ 3, 5, 8 }) do compare("H6 after the hour's init broadcast:", server, client, fid) end
end

-- =====================================================================
-- N: hourly push with NetworkSync (the bridge)
-- =====================================================================
do
    local srv = newManager(serverFields())
    local cli = newManager(clientFields())
    local dirty = 0
    g_currentMission.networkSync = { markDirty = function() dirty = dirty + 1 end }
    CropStressNetworkSyncBridge.active = true
    local sent = {}
    asServer(srv, sent)
    srv:pushMoistureToClients()
    T.eq("N0 [reached: with the bridge active the push marks it dirty and broadcasts nothing]", dirty .. ":" .. #sent, "1:0")

    asServer(srv)
    local arr = CropStressNetworkSyncBridge._onWriteState()
    asClient(cli)
    CropStressNetworkSyncBridge._onReadState(arr)
    for _, fid in ipairs({ 3, 5, 8 }) do compare("N1 after the bridge push the client's getters equal the server's:", srv, cli, fid, 1e-9) end
    T.eq("N2 the unavailable field is not created on the client", cli.soilSystem.fieldData[9], nil)

    -- A current fine map owns moisture; part B's values still apply.
    srv.soilSystem.fieldData[5].lastKs, srv.soilSystem.fieldData[5].moisture = 0.61, 0.40
    cli.soilSystem.isMoistureMapCurrent = function() return true end
    asServer(srv)
    arr = CropStressNetworkSyncBridge._onWriteState()
    asClient(cli)
    CropStressNetworkSyncBridge._onReadState(arr)
    T.eq("N3 with the fine map current the client takes the new Ks and keeps its own moisture",
        string.format("%.2f:%.2f", cli:getKs(5), cli.soilSystem.fieldData[5].moisture), "0.61:0.45")
    cli.soilSystem.isMoistureMapCurrent = nil

    -- Old payloads: a 3-value payload without the block leaves part B's values as they are.
    local ksBefore = cli:getKs(5)
    local ok = pcall(CropStressNetworkSyncBridge._onReadState, { 1, 5, 0.3, 0.1 })
    T.ok("N4 an old 3-value payload reads without error", ok)
    T.eq("N5 and leaves the client's Ks as it was", cli:getKs(5), ksBefore)
    T.near("N5b while its moisture applies", cli.soilSystem.fieldData[5].moisture, 0.3, 1e-9)
    local _d, _s, _i, water = CropStressNetworkSyncBridge.deserializeFields({ 1, 5, 0.3, 0.1 })
    T.eq("N6 deserialize of an old payload returns no part B block", water, nil)

    -- A short block and the blocks in either order never crash.
    local W, I = CropStressNetworkSyncBridge.WATER_MARKER, CropStressNetworkSyncBridge.IRR_MARKER
    ok = pcall(CropStressNetworkSyncBridge.deserializeFields, { 0, W, 2, 5, 10 })
    T.ok("N7 a short part B block reads without error", ok)
    local _a, _b, irr, w2 = CropStressNetworkSyncBridge.deserializeFields(
        { 1, 5, 0.3, 0.1, I, 1, 7, 1, 0, 1, 0, 0, 4, W, 1, 5, 20.0, 0.8, -1, 1 })
    T.eq("N8 an irrigation block before the part B block: both read",
        tostring(irr and #irr) .. ":" .. tostring(w2 and w2[5] and w2[5].lastKs) .. ":" .. tostring(w2 and w2[5] and w2[5].stressPoint),
        "1:0.8:nil")

    -- Bridge payload width: a server field before its first part B hour adds no block.
    local plain = CropStressNetworkSyncBridge.serializeFields({ [8] = { moisture = 0.6 } }, {})
    T.eq("N9 no part B block before the first part B hour", #plain, 4)
    local mixed = CropStressNetworkSyncBridge.serializeFields(
        { [8] = { moisture = 0.6 }, [5] = { moisture = 0.5, lastKs = 0.9 } }, {})
    local _m1, _m2, _m3, mw = CropStressNetworkSyncBridge.deserializeFields(mixed)
    T.eq("N10 once any field has one, every row is in the block (none as nil)",
        tostring(mw and mw[8] ~= nil) .. ":" .. tostring(mw and mw[8] and mw[8].lastKs), "true:nil")

    CropStressNetworkSyncBridge.active = false
    g_currentMission.networkSync = nil
end

-- =====================================================================
-- E: the field-water event's change steps
-- =====================================================================
do
    local fd = { [1] = { moisture = 0.5, lowerMm = 10.0, lastKs = 0.80, stressPoint = 0.40, rootDeep = true } }
    local sentRec = {}
    T.eq("E0 first call sends the field", #CropStressFieldWaterEvent.changedRows(fd, sentRec), 1)
    local function step(mut)
        mut(fd[1])
        return #CropStressFieldWaterEvent.changedRows(fd, sentRec)
    end
    T.eq("E1 lowerMm +0.9 mm: not sent", step(function(d) d.lowerMm = 10.9 end), 0)
    T.eq("E2 lowerMm +1.1 mm from the last send: sent", step(function(d) d.lowerMm = 11.1 end), 1)
    T.eq("E3 Ks -0.019: not sent", step(function(d) d.lastKs = 0.781 end), 0)
    T.eq("E4 Ks -0.021 from the last send: sent", step(function(d) d.lastKs = 0.779 end), 1)
    T.eq("E5 stress point +0.009: not sent", step(function(d) d.stressPoint = 0.409 end), 0)
    T.eq("E6 stress point +0.011: sent", step(function(d) d.stressPoint = 0.411 end), 1)
    T.eq("E7 stress point to nil: sent", step(function(d) d.stressPoint = nil end), 1)
    T.eq("E8 deep flag flips: sent", step(function(d) d.rootDeep = false end), 1)
    T.eq("E9 unavailable: never sent", step(function(d) d.aggregateState = "UNAVAILABLE"; d.lastKs = 0.1 end), 0)
end

-- =====================================================================
-- C: a client never computes part B
-- =====================================================================
do
    -- The forecast (part B's model) runs on the server only.
    g_currentMission = { isMissionStarted = false, environment = { cloudUpdater = { getCloudCoverage = function() return 0.0 end },
        currentPeriod = 4, currentDayInPeriod = 15, daysPerPeriod = 30 } }
    local wi = WeatherIntegration.new(nil)
    wi.manager = { soilSystem = { getMoisture = function() return 0.5 end, fieldData = {} } }
    asServer(server)
    local proj = wi:getMoistureForecast(1, 3)
    T.ok("C0 [witness: on the server the forecast projects]", proj ~= nil and #proj == 3)
    asClient(client)
    T.eq("C1 on a pure client the forecast returns nil", wi:getMoistureForecast(1, 3), nil)

    -- The hourly tick on a client does not run the soil hour; lowerMm moves only by a receive.
    local function hourly(mgr)
        mgr.weatherIntegration = { update = function() end }
        mgr.soilFertilizerIntegration = { hourlyRefresh = function() end }
        mgr.coursePlayIntegration = { hourlyRefresh = function() end }
        mgr.autoDriveIntegration = { hourlyRefresh = function() end }
        mgr.consultant = { hourlyEvaluate = function() end }
        mgr.financeIntegration = { chargeHourlyCosts = function() end }
        mgr.getSkipRainHours = function() return nil end
        mgr.irrigationManager = { hourlyScheduleCheck = function() end, systems = {} }
        mgr.lastFieldMapDay = 1
        mgr.debugMode = false
    end
    g_currentMission.isMissionStarted = true
    g_currentMission.environment.currentDay = 1
    hourly(client)
    local lowerBefore = client.soilSystem.fieldData[5].lowerMm
    asClient(client)
    client:onHourlyTick(1)
    T.eq("C2 a client's hourly tick never runs the soil hour",
        client.soilSystem.hourlyCalls .. ":" .. tostring(client.soilSystem.fieldData[5].lowerMm == lowerBefore), "0:true")
    local srv = newManager(serverFields())
    hourly(srv)
    asServer(srv)
    CropStressNetworkSyncBridge.active = false
    srv:onHourlyTick(1)
    T.eq("C3 [witness: the server's hourly tick runs it once]", srv.soilSystem.hourlyCalls, 1)
    g_currentMission.isMissionStarted = false

    -- The consultant reads the synced values on the client.
    asClient(client)
    T.eq("C4 client: deep crop, top 20 %, Ks 1: topsoil dry, subsoil still supplying",
        CropConsultant.isSubsoilSupplying(client, 3, client:getMoisture(3)), true)
    T.eq("C5 client: shallow crop: no subsoil line", CropConsultant.isSubsoilSupplying(client, 5, 0.10), false)
    local shallowFull = newManager({ [4] = { moisture = 0.10, soilType = "loamy", lowerMm = 60, lastKs = 1.0, rootDeep = false } })
    T.eq("C5a shallow crop at Ks 1: no subsoil line", CropConsultant.isSubsoilSupplying(shallowFull, 4, 0.10), false)
    local deepStressed = newManager({ [4] = { moisture = 0.10, soilType = "loamy", lowerMm = 5, lastKs = 0.8, stressPoint = 0.3, rootDeep = true } })
    T.eq("C5b deep crop with Ks 0.8: no subsoil line", CropConsultant.isSubsoilSupplying(deepStressed, 4, 0.10), false)
    T.eq("C5c deep crop at Ks 1 with the top above the critical moisture: no subsoil line",
        CropConsultant.isSubsoilSupplying(client, 3, 0.30), false)

    -- Switched off: every new getter answers nil (row 269).
    client.settings.enabled = false
    T.eq("C6 switched off: getKs, getStressPoint, getFieldWater nil",
        tostring(client:getKs(5)) .. ":" .. tostring(client:getStressPoint(5)) .. ":" .. tostring(client:getFieldWater(5)), "nil:nil:nil")
    client.settings.enabled = true
end

-- =====================================================================
-- D: the client's forecast strip equals the server's (De is synced)
-- =====================================================================
do
    local srvFd, cliFd = serverFields(), clientFields()
    srvFd[3].evapDepl, srvFd[5].evapDepl = 12.5, 3.0
    cliFd[3].evapDepl, cliFd[8].evapDepl = 99.0, 99.0     -- stale values on the client
    local srvM, cliM = newManager(srvFd), newManager(cliFd)
    local wiS, wiC = WeatherIntegration.new(nil), WeatherIntegration.new(nil)
    wiS.manager, wiC.manager = srvM, cliM
    local function forecast(side, wi, fid)
        if side == "server" then asServer(srvM) else asClient(cliM) end
        return wi:getMoistureForecast(fid, 4)
    end
    local function sameForecast(a, b)
        if a == nil or b == nil then return a == b end
        for i = 1, #a do if math.abs(a[i] - b[i]) > 1e-6 then return false end end
        return #a == #b
    end

    cliFd[3].evapDepl = nil
    T.eq("D0 a client with no De for the field: no forecast, no error", forecast("client", wiC, 3), nil)

    -- join
    deliver(CropStressMoistureInitEvent,
        CropStressMoistureInitEvent.new(srvM.soilSystem.fieldData, srvM.stressModifier.fieldStress), srvM, cliM)
    local fs, fc = forecast("server", wiS, 3), forecast("client", wiC, 3)
    T.ok("D1 [reached] the server forecast exists", fs ~= nil and #fs == 4)
    T.ok("D1b after join the client's forecast strip equals the server's (field 3, De 12.5 mm)", sameForecast(fs, fc))
    T.ok("D1c and for field 5 (De 3.0 mm)", sameForecast(forecast("server", wiS, 5), forecast("client", wiC, 5)))
    T.eq("D1d a field the server has no De for clears the client's stale one", cliFd[8].evapDepl, nil)
    T.eq("D1e and its forecast is nil on the client", forecast("client", wiC, 8), nil)

    -- hourly event (De moves by 4.25 mm: past the 1 mm step)
    srvFd[5].evapDepl = 7.25
    local rows = CropStressFieldWaterEvent.changedRows(srvFd, {})
    local s = deliver(CropStressFieldWaterEvent, CropStressFieldWaterEvent.new(rows), srvM, cliM)
    T.eq("D2 [the field-water stream drains exactly with De in the row]", drained(s), "true:0:0")
    T.ok("D2b after the hourly event the client's forecast equals the server's (De 7.25 mm)",
        sameForecast(forecast("server", wiS, 5), forecast("client", wiC, 5)))
    local rec = {}
    CropStressFieldWaterEvent.changedRows(srvFd, rec)
    srvFd[5].evapDepl = 7.9
    T.eq("D2c De moving 0.65 mm is not sent", #CropStressFieldWaterEvent.changedRows(srvFd, rec), 0)
    srvFd[5].evapDepl = 8.4
    T.eq("D2d De moving 1.15 mm from the last send is sent", #CropStressFieldWaterEvent.changedRows(srvFd, rec), 1)

    -- NetworkSync block
    srvFd[5].evapDepl = 7.25
    asServer(srvM)
    local arr = CropStressNetworkSyncBridge.serializeFields(srvFd, {})
    local _a, _b, _c, water = CropStressNetworkSyncBridge.deserializeFields(arr)
    T.eq("D3 the bridge carries De (field 3 and 5)",
        tostring(water and water[3].evapDepl) .. ":" .. tostring(water and water[5].evapDepl), "12.5:7.25")
    T.eq("D3b a field with no De reads as nil, not 0", water and water[8].evapDepl, nil)
    -- a payload without the De block (an older writer): everything else reads, De is nil
    local cut = {}
    for i = 1, #arr do
        if arr[i] == CropStressNetworkSyncBridge.DE_MARKER then break end
        cut[#cut + 1] = arr[i]
    end
    local ok2, _a2, _b2, _c2, w2 = pcall(CropStressNetworkSyncBridge.deserializeFields, cut)
    T.ok("D4 a payload without the De block reads without error", ok2 and w2 ~= nil)
    T.eq("D4b and reads De as nil", w2 and w2[3].evapDepl, nil)
    T.eq("D4c while Ks and the lower layer still read", tostring(w2 and w2[5].lastKs ~= nil) .. ":" .. tostring(w2 and w2[5].lowerMm ~= nil), "true:true")
    -- through the real read
    cliFd[5].evapDepl = nil
    asClient(cliM)
    CropStressNetworkSyncBridge.active = false
    CropStressNetworkSyncBridge._onReadState(arr)
    T.ok("D5 after the bridge read the client's forecast equals the server's",
        sameForecast(forecast("server", wiS, 5), forecast("client", wiC, 5)))

    -- #248 next to part B: the heat and frost block and the water blocks ride one payload
    local arrT = CropStressNetworkSyncBridge.serializeFields(srvFd, {}, { [3] = 0.3, [5] = 0.1 }, { [3] = 0.6 })
    local _fd, _fs, _ir, wT, tT = CropStressNetworkSyncBridge.deserializeFields(arrT)
    T.eq("D6 the water block still reads with a heat and frost block in the payload",
        tostring(wT and wT[3].evapDepl) .. ":" .. tostring(wT and wT[5].evapDepl), "12.5:7.25")
    T.eq("D6b and the heat and frost block reads too",
        tostring(tT and tT[3].heat) .. ":" .. tostring(tT and tT[3].frost) .. ":" .. tostring(tT and tT[5].heat), "0.3:0.6:0.1")
end

g_server,g_client, g_cropStressManager = nil, nil, nil
