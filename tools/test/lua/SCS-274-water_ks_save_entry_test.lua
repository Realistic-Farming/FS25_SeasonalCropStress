--!load: src/WaterBalance.lua, src/CropCoefficient.lua, src/WeatherIntegration.lua, src/SoilFineSnapshot.lua, src/CropStressModifier.lua, src/HUDOverlay.lua, src/CropConsultant.lua, src/NPCIntegration.lua, src/FinanceIntegration.lua, src/CoursePlayIntegration.lua, src/integrations/OptionScalingResolver.lua, src/ReleaseGate.lua, src/maps/CropStressValueMap.lua, src/SoilMoistureSystem.lua, src/SoilMoistureGround.lua, src/IrrigationManager.lua, src/RunoffSystem.lua, src/settings/CropStressSettings.lua, src/settings/CropStressSettingsPanel.lua, src/settings/SettingsHubBridge.lua, src/integrations/CropStressStateLedgerBridge.lua, src/integrations/CropStressNetworkSyncBridge.lua, src/integrations/CropStressMasterHUDBridge.lua, src/events/CropStressMoistureInitEvent.lua, src/events/CropStressHeatRequestEvent.lua, src/events/CropStressHeatResultEvent.lua, src/SaveLoadHandler.lua, src/gui/CsDialogLoader.lua, src/events/CropStressSettingsSyncEvent.lua, src/CropStressManager.lua, src/ui/CsRfPdaGuest.lua, gui/CropConsultantDialog.lua, gui/IrrigationScheduleDialog.lua, tools/test/lua/maint165_main_world.lua, tools/test/lua/SCS-273-world.lua, main.lua
-- SCS-274 (part B): save and load of the lower layer, the surface layer and the
-- Ks band carries through both save surfaces, the own career XML rows and the
-- StateLedger table (wiring row 10, criterion 13); a save without them starts
-- the lower layer by the rule of spec B section 2, with one log line.

local W = WaterBalance
local LOAM = W.SOILS.loamy
local function group(name, fn)
    local ok, err = pcall(fn)
    if not ok then T.ok(name .. " [group crashed]", false, tostring(err)) end
end
local q = S273.quiet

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
local BANDS = { 0.25, 0, -0.5, 0, 0, 0.125, 0, 0, 0.75, -1.5 }
local function setState(mgr)
    local d = mgr.soilSystem.fieldData[7]
    d.lowerMm, d.evapDepl, d.bandPending = 41.25, 7.5, { unpack(BANDS) }
end
local function check(label, d)
    T.near(label .. ": lowerMm round trips", d.lowerMm, 41.25, 1e-4)
    T.near(label .. ": evapDepl round trips", d.evapDepl, 7.5, 1e-4)
    local ok = type(d.bandPending) == "table" and #d.bandPending == #BANDS
    if ok then for k = 1, #BANDS do if math.abs(d.bandPending[k] - BANDS[k]) > 1e-4 then ok = false end end end
    T.ok(label .. ": bandPending round trips (10 carries)", ok)
end

S273.setClock(5, 1, 0, 10)
g_currentMission.missionInfo.isValid = true

group("c13 the career XML rows", function()
    local mgr = S273.start()
    setState(mgr)
    local xml = xmlStub()
    q(function() mgr.saveLoad:saveToXMLFile(xml) end)
    local mgr2 = S273.start({ barrier = false })
    q(function() mgr2.saveLoad:loadFromXMLFile(reader(xml)) end)
    S273.openBarrier(mgr2)
    check("c13 XML", mgr2.soilSystem.fieldData[7])
end)

group("c13 the StateLedger table", function()
    local mgr = S273.start()
    setState(mgr)
    local tbl
    q(function() tbl = mgr.saveLoad:buildStateTable() end)
    T.ok("c13 the ledger row carries lowerMm", tbl and tbl.fields and tbl.fields[7] and tbl.fields[7].lowerMm == 41.25)
    local mgr2 = S273.start({ barrier = false })
    q(function() mgr2.saveLoad:applyStateTable(tbl) end)
    S273.openBarrier(mgr2)
    check("c13 ledger", mgr2.soilSystem.fieldData[7])
end)

group("c13 a save from before part B", function()
    local mgr = S273.start({ barrier = false })
    q(function() mgr.saveLoad:stageSnapshot({
        fields = { [7] = { moisture = 0.4, stress = 0, soilType = "loamy", mapPending = 0 } },
        irrigation = {}, source = "XML", fieldCount = 1, waterModel = "mm1" }, "XML") end)
    S273.LOG = {}
    S273.openBarrier(mgr)
    local d = mgr.soilSystem.fieldData[7]
    T.eq("c13 one log line", S273.logCount("no lower%-layer water"), 1)
    T.ok("c13 no lower layer until the first hour", d.lowerMm == nil)
    S273.tick(1)
    T.near("c13 the first hour starts it at the top layer's share of TAW (0.4 / 0.8 of 77.5 mm)", d.lowerMm,
        0.5 * W.lowerTawMm(LOAM), 0.6)
end)

group("c13 an old save (no water model) resets, and the lower layer follows", function()
    local mgr = S273.start({ barrier = false })
    local d0 = mgr.soilSystem.fieldData[7]
    d0.lowerMm, d0.evapDepl = 70, 12
    q(function() mgr.saveLoad:stageSnapshot({
        fields = { [7] = { moisture = 0.05, stress = 0.4, soilType = "loamy", mapPending = 0 } },
        irrigation = {}, source = "XML", fieldCount = 1, waterModel = nil }, "XML") end)
    S273.openBarrier(mgr)
    local d = mgr.soilSystem.fieldData[7]
    T.ok("c13 the reset clears the lower layer and De", d.lowerMm == nil and d.evapDepl == 0)
    local v = d.moisture
    S273.tick(1)
    T.ok("c13 after the reset the first hour starts it by the rule", type(d.lowerMm) == "number"
        and math.abs(d.lowerMm - math.min(1, v / 0.8) * W.lowerTawMm(LOAM)) < 0.6)
end)

group("c13 pack and unpack", function()
    T.ok("c13 no carries: nothing written", SaveLoadHandler.packBandPending(nil) == nil
        and SaveLoadHandler.packBandPending({ 0, 0 }) == nil)
    local back = SaveLoadHandler.unpackBandPending("0.5000;nan;-1.2500")
    T.ok("c13 a bad number reads 0", back ~= nil and back[1] == 0.5 and back[2] == 0 and back[3] == -1.25)
end)

T.summary()
