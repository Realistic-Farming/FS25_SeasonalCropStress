--!load: src/WaterBalance.lua, src/CropCoefficient.lua, src/WeatherIntegration.lua, src/SoilFineSnapshot.lua, src/CropStressModifier.lua, src/HUDOverlay.lua, src/CropConsultant.lua, src/NPCIntegration.lua, src/FinanceIntegration.lua, src/CoursePlayIntegration.lua, src/integrations/OptionScalingResolver.lua, src/ReleaseGate.lua, src/maps/CropStressValueMap.lua, src/SoilMoistureSystem.lua, src/SoilMoistureGround.lua, src/IrrigationManager.lua, src/RunoffSystem.lua, src/settings/CropStressSettings.lua, src/settings/CropStressSettingsPanel.lua, src/settings/SettingsHubBridge.lua, src/integrations/CropStressStateLedgerBridge.lua, src/integrations/CropStressNetworkSyncBridge.lua, src/integrations/CropStressMasterHUDBridge.lua, src/events/CropStressMoistureInitEvent.lua, src/events/CropStressHeatRequestEvent.lua, src/events/CropStressHeatResultEvent.lua, src/SaveLoadHandler.lua, src/gui/CsDialogLoader.lua, src/events/CropStressSettingsSyncEvent.lua, src/CropStressManager.lua, src/ui/CsRfPdaGuest.lua, gui/CropConsultantDialog.lua, gui/IrrigationScheduleDialog.lua, tools/test/lua/maint165_main_world.lua, tools/test/lua/SCS-273-world.lua, tools/test/lua/SCS-274-trace_fixture.lua, main.lua
-- SCS water part D with #263 (decision 1, user 2026-12-07): land with no owning farm
-- (mission and NPC land, stored as farm 0) shows no drought loss and takes no harvest
-- cut, but its drought sums run as on any field. So a field sold in a drought and bought
-- back, or an NPC field bought in the middle of its window, shows the whole window's loss.
-- Criteria 10 and 23 of spec D, plus the land cases: own land, another farm's land,
-- unowned or contract land, a sale and a buy-back inside and after the window, the
-- console, both save surfaces, and a client.
--
-- Entered the way the game enters the code: CropStressManager:onHourlyTick (S273.tick:
-- parts A to C's soil hour, then the stress hour), the engine's FARMLAND_OWNER_CHANGED
-- message through g_messageCenter (the engine publishes (farmlandId, farmId,
-- loadFromSavegame) after it installs the new owner), the harvest hook main.lua installs
-- on Cutter.processCutterArea, the console command, the save surfaces and the barrier.

local W = WaterBalance
local LOAM = W.SOILS.loamy
local q = S273.quiet
local function group(name, fn)
    local ok, err = pcall(fn)
    if not ok then T.ok(name .. " [group crashed]", false, tostring(err)) end
end

-- The engine's message center, recording subscribers so a publish reaches them.
MessageType = MessageType or {}
MessageType.FARMLAND_OWNER_CHANGED = MessageType.FARMLAND_OWNER_CHANGED or 1201
local SUBS = {}
g_messageCenter = {
    subscribe = function(_, msg, fn, target) SUBS[#SUBS + 1] = { msg = msg, fn = fn, target = target } end,
    unsubscribe = function() end,
    unsubscribeAll = function() end,
    publish = function(_, msg, ...)
        for _, s in ipairs(SUBS) do
            if s.msg == msg then
                if s.target ~= nil then s.fn(s.target, ...) else s.fn(...) end
            end
        end
    end,
}
local MAPPING = g_farmlandManager.farmlandMapping
g_farmlandManager.getFarmlandOwner = function(_, id) return MAPPING[id] or 0 end
--- The engine's setLandOwnership: install the owner, then publish (FarmlandManager).
local function setOwner(farmId, withMessage)
    MAPPING[7] = farmId
    if withMessage ~= false then
        q(function() g_messageCenter:publish(MessageType.FARMLAND_OWNER_CHANGED, 7, farmId, false) end)
    end
end

-- The engine's cutter: each pass adds 10 multiplier units (main.lua wraps it).
Cutter.processCutterArea = function(vehicle, _workArea, _dt)
    local p = vehicle.spec_cutter.workAreaParameters
    p.lastMultiplierArea = p.lastMultiplierArea + 10
    return 10, 10
end
local function cut()
    local vehicle = { spec_cutter = { workAreaParameters = { lastMultiplierArea = 0 } } }
    Cutter.processCutterArea(vehicle, { start = { x = 150, z = 150 } }, 16)
    return vehicle.spec_cutter.workAreaParameters.lastMultiplierArea
end

local MAIZE = 5
g_fruitTypeManager = { getFruitTypeByIndex = function(_, i)
    -- cut states 9 and 10: only a drop from a cut state is a regrowth (#264)
    if i == MAIZE then return { name = "MAIZE", minHarvestingGrowthState = 7, maxHarvestingGrowthState = 7,
        cutStates = { [9] = true, [10] = true }, getIsCut = function(self, st) return self.cutStates[st] ~= nil end } end
    return nil
end }
local function setCrop(fti, gs)
    S273.FIELD7.fieldState = { fruitTypeIndex = fti or 0, growthState = gs or 0, isValid = true }
end
GrowthMode = GrowthMode or { SEASONAL = 1, DAILY = 2, DISABLED = 3 }
g_currentMission.growthSystem = { getGrowthMode = function() return GrowthMode.SEASONAL end }
g_currentMission.showBlinkingWarning = function() end

local mgr, soil
local function start(opts)
    SUBS = {}
    g_server = { broadcastEvent = function() end }
    MAPPING[7] = 1
    mgr = S273.start(opts)
    soil = mgr.soilSystem
    g_cropStressManager = mgr
    return mgr
end
local function sm() return mgr.stressModifier end
local function d7() return soil.fieldData[7] end
local function stress7() return sm().fieldStress[7] or 0 end
local function keep7() return mgr:getYieldKeepFactor(7) end
local function sums7() return sm().sumTp[7] or 0, sm().sumD[7] or 0 end
local function tick(n) for _ = 1, (n or 1) do S273.tick(1) end end
--- A dry maize field in its window (maize {4, 5}) at the same hour, so every run
--- below gets the same weather and the same part B amounts.
local function dryMaize()
    setCrop(MAIZE, 5)
    sm():resetStress(7)
    S273.SKY.tMin, S273.SKY.tMax, S273.SKY.temp, S273.SKY.rain = 17, 30, 25, 0
    local d = d7()
    d.cells, d.cellSum, d.cellCount = {}, 0, 0
    soil:setMoisture(7, W.mmToValue(30, LOAM))
    d.soilType = "loamy"
    d.lowerMm = 0; d.evapDepl = LOAM.tewMm
    S273.setClock(5, 5, 6, 30)
end

-- The reference: the field owned by farm 1 for 24 and for 48 dry hours.
local REF = {}
group("R the reference run, owned the whole time", function()
    start()
    dryMaize()
    tick(24)
    REF.tp24, REF.d24 = sums7()
    REF.loss24 = sm():getDroughtLoss(7)
    tick(24)
    REF.tp48, REF.d48 = sums7()
    REF.loss48 = sm():getDroughtLoss(7)
    T.ok(string.format("R [reached] 48 dry window hours give a loss (%.4f) under the cap", REF.loss48),
        REF.loss48 > REF.loss24 and REF.loss24 > 0.003 and REF.loss48 < 0.30)
    T.near("R own land shows it: fieldStress = loss / cap", stress7(), REF.loss48 / 0.30, 1e-12)
    T.near("R own land: the harvest takes it", cut(), 10 * (1 - REF.loss48), 1e-9)
end)

-- ---- criterion 10: land with no owning farm ------------------------------------------------
group("c10 NPC or contract land (owner 0): the sums run, no loss shown, no cut", function()
    start()
    setOwner(0)
    dryMaize()
    tick(48)
    local tp, d = sums7()
    T.near("c10 the sums run as on owned land: sumTp", tp, REF.tp48, 1e-9)
    T.near("c10 ...and sumD", d, REF.d48, 1e-9)
    T.eq("c10 fieldStress is 0", stress7(), 0)
    T.eq("c10 the keep factor is 1 (the mower reads it)", keep7(), 1.0)
    T.eq("c10 a harvest keeps the full area", cut(), 10)
    T.eq("c10 the manager's helper says the land has no owning farm", mgr.isFarmlandPlayerOwned(7), false)
end)

-- ---- criterion 23: bought in the middle of the window ---------------------------------------
group("c23 NPC field with a shortfall, bought mid-window: the whole window's loss", function()
    start()
    setOwner(0)
    dryMaize()
    tick(24)
    T.eq("c23 not owned: published loss 0", stress7(), 0)
    setOwner(1)
    T.near("c23 bought: at once (owner message) the whole window's loss so far",
        stress7(), REF.loss24 / 0.30, 1e-12)
    T.near("c23 a harvest in the same hour takes it", cut(), 10 * (1 - REF.loss24), 1e-9)
    tick(24)
    T.near("c23 24 hours later: the same loss as a field owned all along", stress7(), REF.loss48 / 0.30, 1e-12)
end)

group("L1 sold in a drought and bought back: the loss is not wiped", function()
    start()
    dryMaize()
    tick(24)
    setOwner(0)
    T.eq("L1 sold: at once no loss shown", stress7(), 0)
    T.eq("L1 sold: no cut", cut(), 10)
    tick(24)
    T.eq("L1 still not owned after 24 hours: no loss shown", stress7(), 0)
    setOwner(1)
    T.near("L1 bought back: the loss of all 48 hours", stress7(), REF.loss48 / 0.30, 1e-12)
    T.near("L1 ...and the harvest takes it", cut(), 10 * (1 - REF.loss48), 1e-9)
end)

group("L2 an engine with no owner message: the next hour publishes, also after the window", function()
    start()
    dryMaize()
    tick(48)
    setCrop(MAIZE, 6)                   -- the window closed (maize {4, 5})
    tick(1)
    local s = stress7()
    T.near("L2 after the window the loss stands", s, REF.loss48 / 0.30, 1e-12)
    setOwner(0, false)
    T.near("L2 sold, before the next hour: the published value is the old one", stress7(), s, 1e-12)
    T.eq("L2 ...but the harvest hook reads the owner at the cut: no cut", cut(), 10)
    tick(1)
    T.eq("L2 the next hour publishes 0 (outside the window, from the hourly publish)", stress7(), 0)
    setOwner(1, false)
    tick(1)
    T.near("L2 bought back, the next hour publishes the window's loss again", stress7(), s, 1e-12)
end)

group("L3 land another farm owns (farm 2): the loss is shown and taken", function()
    start()
    setOwner(2)
    dryMaize()
    tick(48)
    T.near("L3 farm 2's field shows the loss", stress7(), REF.loss48 / 0.30, 1e-12)
    T.near("L3 a harvest there takes it", cut(), 10 * (1 - REF.loss48), 1e-9)
end)

group("L4 resets still apply on land nobody owns", function()
    start()
    setOwner(0)
    dryMaize()
    tick(24)
    T.ok("L4 [reached] sums ran on NPC land", (sm().sumTp[7] or 0) > 0)
    setCrop(MAIZE, 9)                   -- the NPC cut it ...
    tick(1)
    setCrop(MAIZE, 1)                   -- ... and the regrowth started
    tick(1)
    T.ok("L4 the regrowth cleared the sums", sm().sumTp[7] == nil and sm().sumD[7] == nil)
    setOwner(1)
    T.eq("L4 bought after the reset: no old loss comes back", stress7(), 0)
end)

group("L5 csForceStress on land nobody owns", function()
    start()
    setOwner(0)
    dryMaize()
    tick(1)
    S273.LOG = {}
    q(function() mgr:consoleForceStress("7") end)
    T.eq("L5 the flag is set", sm().forced[7], true)
    T.eq("L5 no loss shown on land nobody owns", stress7(), 0)
    T.eq("L5 the console says why", S273.logCount("no owning farm"), 1)
    T.eq("L5 no cut", cut(), 10)
    setOwner(1)
    T.near("L5 bought: the forced loss (the cap) shows", stress7(), 1.0, 1e-12)
end)

-- ---- both save surfaces ----------------------------------------------------------------------
local function xmlStub()
    local xml = {}
    function xml:setInt(k, v) self[k] = v end
    function xml:setFloat(k, v) self[k] = v end
    function xml:setBool(k, v) self[k] = v end
    function xml:setString(k, v) self[k] = v end
    return xml
end
local function reader(xml)
    local get = {}
    for k, v in pairs(xml) do if type(v) ~= "function" then get[k] = v end end
    function get:getInt(k) return rawget(self, k) end
    function get:getFloat(k) return rawget(self, k) end
    function get:getBool(k) return rawget(self, k) end
    function get:getString(k) return rawget(self, k) end
    function get:hasProperty(k) return rawget(self, k) ~= nil end
    return get
end
g_currentMission.missionInfo.isValid = true

group("L6 a save with an unowned field (XML): the sums come back, the loss shows when bought", function()
    start()
    setOwner(0)
    dryMaize()
    tick(48)
    local xml = xmlStub()
    q(function() mgr.saveLoad:saveToXMLFile(xml) end)
    local m2 = start({ barrier = false })
    MAPPING[7] = 0                      -- the save's farmland: still nobody's
    q(function() m2.saveLoad:loadFromXMLFile(reader(xml)) end)
    S273.openBarrier(m2)
    local tp, d = sums7()
    T.near("L6 XML: sumTp round trip", tp, REF.tp48, 1e-3)
    T.near("L6 XML: sumD round trip", d, REF.d48, 1e-3)
    T.eq("L6 XML: after the load no loss shown", stress7(), 0)
    setOwner(1)
    T.near("L6 bought after the load: the saved window's loss", stress7() * 0.30, REF.loss48, 1e-4)
end)

group("L7 a save with an unowned field (StateLedger table)", function()
    start()
    setOwner(0)
    dryMaize()
    tick(48)
    local tbl
    q(function() tbl = mgr.saveLoad:buildStateTable() end)
    local m2 = start({ barrier = false })
    MAPPING[7] = 0
    q(function() m2.saveLoad:applyStateTable(tbl) end)
    S273.openBarrier(m2)
    T.eq("L7 ledger: after the load no loss shown", stress7(), 0)
    setOwner(1)
    T.near("L7 bought after the load: the saved window's loss", stress7() * 0.30, REF.loss48, 1e-9)
end)

group("L9 the owner message: pushed to clients; nothing before the restore; no new rows", function()
    start()
    dryMaize()
    tick(24)
    local sent = {}
    g_server.broadcastEvent = function(_, ev) sent[#sent + 1] = ev end
    setOwner(0)
    local pushed = false
    for _, ev in ipairs(sent) do
        if getmetatable(ev) == CropStressMoistureInitEvent_mt and ev.fieldStress[7] == 0 then pushed = true end
    end
    T.ok("L9 a sale pushes the new published value (0) to clients at once", pushed)
    -- before the saved sums are restored the message does not recompute (it would read
    -- empty sums); the barrier's refresh does it
    local m2 = start({ barrier = false })
    m2.stressModifier.fieldStress[7] = 0.5
    setOwner(2)
    T.eq("L9 before the restore the published value is left alone", m2.stressModifier.fieldStress[7], 0.5)
    -- the engine's load-time call (loadFromSavegame true) leaves it to the barrier
    start()
    dryMaize()
    tick(24)
    local held = stress7()
    MAPPING[7] = 0
    q(function() g_messageCenter:publish(MessageType.FARMLAND_OWNER_CHANGED, 7, 0, true) end)
    T.near("L9 a load-time owner call does not republish", stress7(), held, 1e-12)
    -- a field with no drought state gets no stress row from the message
    start()
    sm().fieldStress[7] = nil
    setOwner(0)
    T.eq("L9 a field with no drought state gets no stress row", sm().fieldStress[7], nil)
end)

group("L8 a client: the owner message changes nothing; it reads the synced value", function()
    start()
    dryMaize()
    tick(24)
    local s = stress7()
    g_server = nil
    local ok, err = pcall(function() setOwner(0) end)
    g_server = { broadcastEvent = function() end }
    if not ok then error(err, 0) end
    T.near("L8 on a client the published value is not recomputed", stress7(), s, 1e-12)
end)

T.summary()
