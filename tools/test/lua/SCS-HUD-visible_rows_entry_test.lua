--!load: src/WaterBalance.lua, src/WeatherIntegration.lua, src/SoilFineSnapshot.lua, src/CropStressModifier.lua, src/HUDOverlay.lua, src/CropConsultant.lua, src/NPCIntegration.lua, src/FinanceIntegration.lua, src/CoursePlayIntegration.lua, src/integrations/OptionScalingResolver.lua, src/ReleaseGate.lua, src/maps/CropStressValueMap.lua, src/SoilMoistureSystem.lua, src/SoilMoistureGround.lua, src/IrrigationManager.lua, src/RunoffSystem.lua, src/settings/CropStressSettings.lua, src/settings/CropStressSettingsPanel.lua, src/settings/SettingsHubBridge.lua, src/integrations/CropStressStateLedgerBridge.lua, src/integrations/CropStressNetworkSyncBridge.lua, src/integrations/CropStressMasterHUDBridge.lua, src/events/CropStressMoistureInitEvent.lua, src/events/CropStressHeatRequestEvent.lua, src/events/CropStressHeatResultEvent.lua, src/SaveLoadHandler.lua, src/gui/CsDialogLoader.lua, src/events/CropStressSettingsSyncEvent.lua, src/CropStressManager.lua, src/ui/CsPDAScreen.lua, src/ui/CsRfPdaGuest.lua, gui/CropConsultantDialog.lua, gui/IrrigationScheduleDialog.lua, tools/test/lua/maint165_main_world.lua, main.lua
-- HUD refresh reads only the rows it shows.
--
-- The moisture HUD rebuilds its rows once a second. The list is sorted driest first and
-- the panel shows a window of MAX_FIELDS rows, but the rebuild used to read the crop (a
-- ground read), the stress and Soil's field info for EVERY owned field and then threw all
-- but five rows away. With 91 owned fields that was 93 getFieldInfo and 94 crop reads a second
-- (a performance audit measured it in game on 2026-12-12: 1.29 ms and 427 KB per refresh).
--
-- THE ENTRY: main.lua's real Mission00.load / loadMission00Finished / onStartMission build
-- the manager and the HUD; every row below goes through HUDOverlay:rebuildDisplayRows (the
-- function update() calls each second) and HUDOverlay:scroll (the mouse wheel).
--
-- THE BAR counts reads: FieldState:update (one per crop read of the ground), Soil's
-- getFieldInfo, and the manager's getStress. It also checks the rows are the same rows as
-- before: the reference is the same function with a window wide enough to show every
-- field (every entry read in full, the old cost), sliced to the window, and an expected
-- order computed here from the moisture values set.
--
-- Groups: E wiring, R reads per rebuild, W rows equal the full read at several scroll
-- offsets, K counts and scroll clamp, B blocks (merged fields), F the fallback list.

local function group(name, fn)
    local ok, err = pcall(fn)
    if not ok then T.ok(name .. " [group crashed]", false, tostring(err)) end
end
local function quiet(fn)
    local realPrint = print
    print = function() end
    local ok, err = pcall(fn)
    print = realPrint
    if not ok then error(err, 0) end
end

Logging = Logging or { info = function() end, warning = function() end, error = function() end, devInfo = function() end }
Permission = Permission or { MASTER_USER = 1 }
Utils.overwrittenFunction = Utils.overwrittenFunction or function(oldFunc, newFunc)
    return function(self, ...) return newFunc(self, oldFunc, ...) end
end

-- ---- the engine: the ground and FieldState ------------------------------------------
local GROUND = {}
local function key(x, z) return tostring(x) .. ":" .. tostring(z) end
local COUNT = { groundReads = 0, fieldInfo = 0, stress = 0 }
FieldState = {}
FieldState.__index = FieldState
function FieldState.new() return setmetatable({ isValid = false, fruitTypeIndex = 0, growthState = 0 }, FieldState) end
function FieldState:update(x, z)
    COUNT.groundReads = COUNT.groundReads + 1
    local g = GROUND[key(x, z)]
    if g == nil then
        self.isValid, self.fruitTypeIndex, self.growthState = false, 0, 0
    else
        self.isValid, self.fruitTypeIndex, self.growthState = true, g.fti, g.gs
    end
end

local MAIZE, WHEAT, SOY, GRASS = 5, 6, 7, 8
local FRUITS = { [MAIZE] = { name = "MAIZE" }, [WHEAT] = { name = "WHEAT" }, [SOY] = { name = "SOYBEAN" }, [GRASS] = { name = "GRASS" } }
g_fruitTypeManager = { getFruitTypeByIndex = function(_, i) return FRUITS[i] end }
g_vehicleTypeManager = { types = {} }
Cutter = { processCutterArea = function() return 0, 0 end }

-- 40 owned fields (ids 101..140), 3 fields of another farm (201..203). Moisture is a
-- distinct value per field so the order is known: dry = 0.20 + 0.01 * ((i * 7) % 40).
local OWNED, OTHER = 40, 3
local FIRST = 101
local CROPS = { { MAIZE, 5 }, { WHEAT, 2 }, { SOY, 4 }, { GRASS, 3 }, { 0, 0 }, { MAIZE, 1 } }
local fields, moistureOf, cropOf = {}, {}, {}
for i = 1, OWNED + OTHER do
    local id = i <= OWNED and (FIRST + i - 1) or (200 + i - OWNED)
    local f = { farmland = { id = id }, posX = id * 10, posZ = id * 10 + 1,
                fieldState = { fruitTypeIndex = 0, growthState = 0, isValid = true } }
    fields[#fields + 1] = f
    local c = CROPS[(i % #CROPS) + 1]
    GROUND[key(f.posX, f.posZ)] = { fti = c[1], gs = c[2] }
    cropOf[id] = c
    moistureOf[id] = 0.20 + 0.01 * ((i * 7) % 40) + (i > OWNED and 0.005 or 0)
end
g_fieldManager = { fields = fields }
local mapping = {}
for i = 1, OWNED + OTHER do
    local id = fields[i].farmland.id
    mapping[id] = i <= OWNED and 1 or 2
end
g_farmlandManager = {
    farmlandMapping = mapping,
    getFarmlandAtWorldPosition = function(_, _x, _z) return { id = FIRST } end,
    getFarmlandOwner = function(_, id) return mapping[id] end,
}

local mgr, hud
local WIN = HUDOverlay.MAX_FIELDS   -- rows the panel shows
local mission = g_currentMission
mission.settingsHub = { registerModule = function() return true end }
mission.fieldManager = nil
g_settingsHub = nil
g_server, g_client = { broadcastEvent = function() end }, nil

local function ownedIdsByMoisture()
    local ids = {}
    for i = 1, OWNED do ids[#ids + 1] = FIRST + i - 1 end
    table.sort(ids, function(a, b) return moistureOf[a] < moistureOf[b] end)
    return ids
end

-- Soil's side: a getFieldInfo that counts and answers per field.
mission.soilFertilityManager = {
    settings = { tag = "soil-settings" },
    soilSystem = { getFieldInfo = function(_, id) COUNT.fieldInfo = COUNT.fieldInfo + 1; return { fieldId = id, n = id * 2 } end },
}

local function resetCounts() COUNT.groundReads, COUNT.fieldInfo, COUNT.stress = 0, 0, 0 end
local function rebuild()
    resetCounts()
    quiet(function() hud:rebuildDisplayRows() end)
    return hud.displayRows
end
local function snapshot(rows)
    local out = {}
    for i, r in ipairs(rows) do
        out[i] = { id = r.fieldId, m = r.moisture, s = r.stress, c = r.cropName, g = r.growthStage,
                   w = r.inStressWindow, sf = r.sfInfo and r.sfInfo.n, sfs = r.sfSettings and r.sfSettings.tag }
    end
    return out
end
local function same(a, b)
    if #a ~= #b then return false, "row count " .. #a .. " vs " .. #b end
    for i = 1, #a do
        for k, v in pairs(a[i]) do
            if b[i][k] ~= v then return false, "row " .. i .. " key " .. k .. ": " .. tostring(v) .. " vs " .. tostring(b[i][k]) end
        end
        for k, v in pairs(b[i]) do
            if a[i][k] ~= v then return false, "row " .. i .. " key " .. k .. ": " .. tostring(a[i][k]) .. " vs " .. tostring(v) end
        end
    end
    return true
end

--- The old full computation: every entry read in full (window wide enough for all), then
--- the window sliced. offset is 0-based, as scrollOffset.
local function fullRows(offset)
    local savedMax, savedOff = hud.maxVisibleFields, hud.scrollOffset
    hud.maxVisibleFields, hud.scrollOffset = 100000, 0
    local rows = snapshot(rebuild())
    local readsAll = COUNT.groundReads
    hud.maxVisibleFields, hud.scrollOffset = savedMax, savedOff
    local total = hud.totalValidFields
    local maxOff = math.max(0, total - savedMax)
    local o = math.max(0, math.min(offset, maxOff))
    local out = {}
    for i = o + 1, math.min(o + savedMax, #rows) do out[#out + 1] = rows[i] end
    return out, readsAll, total
end

group("E wiring", function()
    quiet(function() Mission00.load(mission) end)
    quiet(function() Mission00.loadMission00Finished(mission) end)
    quiet(function() Mission00.onStartMission(mission) end)
    mgr = mission.cropStressManager
    quiet(function() mgr.soilSystem:enumerateFields() end)
    quiet(function() mgr:buildFieldMap() end)
    hud = mgr and mgr.hudOverlay
    T.ok("E1 [reached: main.lua built the manager and the HUD, 43 fields tracked]",
        mgr ~= nil and hud ~= nil and mgr.soilSystem.fieldData[FIRST] ~= nil and mgr.soilSystem.fieldData[203] ~= nil)
    for id, m in pairs(moistureOf) do
        quiet(function() mgr.soilSystem:setMoisture(id, m) end)
        mgr.stressModifier.fieldStress[id] = (id % 10) / 20
    end
    mgr.soilFertilizerIntegration = { isActive = function() return true end }
    local realGetStress = mgr.getStress
    mgr.getStress = function(self, id) COUNT.stress = COUNT.stress + 1; return realGetStress(self, id) end
    hud.scrollOffset = 0
    T.eq("E2 [reached: the window is MAX_FIELDS rows]", hud.maxVisibleFields, WIN)
    local rows = rebuild()
    T.eq("E3 [reached: a rebuild fills the rows of the window]", #rows, WIN)
    T.eq("E4 [reached: and counts the 40 owned fields (not the 3 of the other farm)]", hud.totalValidFields, OWNED)
end)

group("R reads per rebuild are bounded by the rows shown", function()
    hud.scrollOffset = 0
    local rows = rebuild()
    T.ok("R1 NAMED: 40 owned fields, the window rows shown: at most one ground read per window row (was 40)", COUNT.groundReads <= WIN, tostring(COUNT.groundReads))
    T.ok("R2 NAMED: at most one Soil getFieldInfo call per window row (was 40)", COUNT.fieldInfo <= WIN, tostring(COUNT.fieldInfo))
    T.ok("R3 NAMED: at most one stress read per window row (was 40)", COUNT.stress <= WIN, tostring(COUNT.stress))
    T.eq("R4 [reached: the rows are there]", #rows, WIN)
    hud.scrollOffset = 17
    rebuild()
    T.ok("R5 NAMED: scrolled to offset 17 the reads still stay at the window size (ground)", COUNT.groundReads <= WIN, tostring(COUNT.groundReads))
    T.ok("R6 NAMED: (Soil)", COUNT.fieldInfo <= WIN, tostring(COUNT.fieldInfo))
    local _, readsAll = fullRows(17)
    T.ok("R7 [the reference reads all 40: the old cost]", readsAll >= OWNED, tostring(readsAll))
    hud.scrollOffset = 0
end)

group("W rows equal the full read", function()
    local order = ownedIdsByMoisture()
    for _, off in ipairs({ 0, 1, 7, 17, 30, OWNED - WIN }) do
        hud.scrollOffset = off
        local want = fullRows(off)
        hud.scrollOffset = off
        local got = snapshot(rebuild())
        local ok, why = same(got, want)
        T.ok("W1 offset " .. off .. ": the rows equal the full computation (fields, moisture, stress, crop, stage, window flag, Soil data)", ok, why)
        local idsOk = #got == WIN
        for i = 1, #got do idsOk = idsOk and got[i].id == order[off + i] end
        T.ok("W2 offset " .. off .. ": the rows are the driest-first slice " .. (off + 1) .. " to " .. (off + WIN), idsOk)
        T.eq("W3 offset " .. off .. ": the offset is unchanged", hud.scrollOffset, off)
        local cropsOk = true
        for _, r in ipairs(got) do
            local c = cropOf[r.id]
            local nm = FRUITS[c[1]] and FRUITS[c[1]].name:sub(1, 1) .. FRUITS[c[1]].name:sub(2):lower() or "Fallow"
            if nm == "Grass" then nm = "Fallow" end
            cropsOk = cropsOk and r.c == nm and r.sf == r.id * 2 and r.sfs == "soil-settings" and r.s == (r.id % 10) / 20
                and r.w == CropStressModifier.isInCriticalWindow(nm, c[2])
        end
        T.ok("W4 offset " .. off .. ": each row's crop, stress and Soil data are its own (no placeholder values)", cropsOk)
    end
    hud.scrollOffset = 0
end)

group("K counts, clamp and scroll", function()
    hud.scrollOffset = 99
    local rows = rebuild()
    T.eq("K1 offset beyond the end clamps to the last window", hud.scrollOffset, OWNED - WIN)
    T.eq("K2 and shows the last rows", #rows, WIN)
    local order = ownedIdsByMoisture()
    T.eq("K3 the last row is the wettest field", rows[WIN].fieldId, order[OWNED])
    T.eq("K4 the count is still 40", hud.totalValidFields, OWNED)
    T.ok("K5 reads stay at the window size", COUNT.groundReads <= WIN and COUNT.fieldInfo <= WIN, COUNT.groundReads .. "/" .. COUNT.fieldInfo)
    hud.scrollOffset = -4
    rows = rebuild()
    T.eq("K6 a negative offset clamps to 0", hud.scrollOffset, 0)
    T.eq("K7 and shows the driest field first", rows[1].fieldId, order[1])
    hud.scrollOffset = 0
    quiet(function() hud:scroll(-3) end)
    T.eq("K8 scroll(-3) moves down by 3 (offset 3)", hud.scrollOffset, 3)
    T.eq("K9 and the first row is the 4th driest", hud.displayRows[1].fieldId, order[4])
    quiet(function() hud:scroll(1) end)
    T.eq("K10 scroll(1) moves back to 2", hud.scrollOffset, 2)
    quiet(function() hud:scroll(100) end)
    T.eq("K11 scrolling up past the top stops at 0", hud.scrollOffset, 0)
    quiet(function() hud:scroll(-500) end)
    T.eq("K12 scrolling down past the end stops at the last window", hud.scrollOffset, OWNED - WIN)
    hud.scrollOffset = 0

    -- the selection: a selected field that scrolls out falls back to the top row
    hud.selectedFieldId = order[2]
    hud.forecastDirty = false
    hud.scrollOffset = 10
    rows = rebuild()
    T.eq("K13 a selected field that left the window: the top row is selected", hud.selectedFieldId, order[11])
    T.ok("K14 and the forecast is marked dirty", hud.forecastDirty == true)
    hud.selectedFieldId = order[13]
    hud.forecastDirty = false
    rebuild()
    T.eq("K15 a selected field still in the window stays selected", hud.selectedFieldId, order[13])
    T.ok("K16 and the forecast is not marked dirty", hud.forecastDirty == false)
    hud.selectedFieldId, hud.scrollOffset = nil, 0
end)

group("K2 fewer fields than the window, and none", function()
    local savedMapping = {}
    for id, v in pairs(mapping) do savedMapping[id] = v end
    local order = ownedIdsByMoisture()
    -- three owned fields
    for id in pairs(mapping) do mapping[id] = 2 end
    for i = 1, 3 do mapping[order[i]] = 1 end
    hud.scrollOffset = 2
    local rows = rebuild()
    T.eq("K2a three owned fields: three rows", #rows, 3)
    T.eq("K2b the offset clamps to 0", hud.scrollOffset, 0)
    T.eq("K2c the count is 3", hud.totalValidFields, 3)
    T.ok("K2d the order is driest first", rows[1].fieldId == order[1] and rows[2].fieldId == order[2] and rows[3].fieldId == order[3])
    T.ok("K2e reads are one per row", COUNT.groundReads <= 3 and COUNT.fieldInfo <= 3, COUNT.groundReads .. "/" .. COUNT.fieldInfo)
    local want = fullRows(0)
    T.ok("K2f the rows equal the full computation", same(snapshot(rows), want))
    -- exactly the window
    for i = 1, WIN do mapping[order[i]] = 1 end
    hud.scrollOffset = 0
    rows = rebuild()
    T.eq("K2g exactly a window of owned fields: a window of rows", #rows, WIN)
    T.eq("K2h the count is the window size", hud.totalValidFields, WIN)
    -- six: one past the window
    mapping[order[WIN + 1]] = 1
    hud.scrollOffset = 1
    rows = rebuild()
    T.eq("K2i one more than the window, offset 1: the window size rows", #rows, WIN)
    T.eq("K2j the first is the second driest", rows[1].fieldId, order[2])
    -- none owned: the fallback shows every tracked field (43)
    for id in pairs(mapping) do mapping[id] = 7 end
    hud.scrollOffset = 0
    rows = rebuild()
    T.eq("K2k nobody owns anything: the old fallback shows all tracked fields, 43 counted", hud.totalValidFields, 43)
    T.eq("K2l and the window size rows", #rows, WIN)
    T.ok("K2m with the window size reads at most", COUNT.groundReads <= WIN and COUNT.fieldInfo <= WIN, COUNT.groundReads .. "/" .. COUNT.fieldInfo)
    -- zero tracked fields
    local saved = mgr.soilSystem.fieldData
    mgr.soilSystem.fieldData = {}
    hud.scrollOffset = 3
    rows = rebuild()
    T.eq("K2n zero fields: no rows", #rows, 0)
    T.eq("K2o the count is 0", hud.totalValidFields, 0)
    T.eq("K2p the offset clamps to 0", hud.scrollOffset, 0)
    T.eq("K2q no reads", COUNT.groundReads + COUNT.fieldInfo + COUNT.stress, 0)
    mgr.soilSystem.fieldData = saved
    for id, v in pairs(savedMapping) do mapping[id] = v end
    hud.scrollOffset = 0
end)

group("B merged blocks", function()
    local order = ownedIdsByMoisture()
    -- Soil's merge bridge: the fields pair up (order[1]+order[2], order[3]+order[4], ...),
    -- 20 blocks led by the driest member.
    local calls = 0
    local mateOf = {}
    mission.RfPdaSoilMerge = { readGroups = function(ids)
        calls = calls + 1
        local seen, groups = {}, {}
        for _, id in ipairs(order) do
            if not seen[id] then
                local mate
                for _, o in ipairs(order) do if not seen[o] and o ~= id then mate = o; break end end
                seen[id] = true
                if mate then seen[mate] = true end
                mateOf[id] = mate
                groups[#groups + 1] = { fieldId = id, memberIds = mate and { id, mate } or { id } }
            end
        end
        return groups
    end }
    for _, off in ipairs({ 0, 6, 15, 99 }) do
        hud.scrollOffset = off
        local want, readsAll, total = fullRows(off)
        hud.scrollOffset = off
        local got = snapshot(rebuild())
        local ok, why = same(got, want)
        T.ok("B1 blocks, offset " .. off .. ": the rows equal the full computation", ok, why)
        T.eq("B2 blocks, offset " .. off .. ": the count is 20 blocks", hud.totalValidFields, 20)
        T.ok("B3 NAMED: blocks, offset " .. off .. ": reads are 2 per shown block, not 40",
            COUNT.groundReads <= 10 and COUNT.fieldInfo <= WIN and COUNT.stress <= 10,
            COUNT.groundReads .. "/" .. COUNT.fieldInfo .. "/" .. COUNT.stress)
        T.ok("B4 [the reference read all 40 members]", readsAll >= OWNED, tostring(readsAll))
        -- the reference runs the same code, so the fold is also checked against the values set
        local folded, raised = true, 0
        for _, r in ipairs(got) do
            local own, mate = (r.id % 10) / 20, mateOf[r.id]
            local other = mate and (mate % 10) / 20 or 0
            folded = folded and r.s == math.max(own, other)
            if other > own then raised = raised + 1 end
        end
        T.ok("B5 NAMED: blocks, offset " .. off .. ": a block row carries its worst member's stress", folded)
        if off == 0 then T.ok("B6 [at least one shown block has the worse stress on its other member]", raised > 0, tostring(raised)) end
    end
    mission.RfPdaSoilMerge = nil
    hud.scrollOffset = 0
end)

group("S Soil absent", function()
    mgr.soilFertilizerIntegration = { isActive = function() return false end }
    hud.scrollOffset = 4
    local rows = rebuild()
    T.eq("S1 the window size rows", #rows, WIN)
    T.ok("S2 no Soil data on the rows", rows[1].sfInfo == nil and rows[WIN].sfInfo == nil)
    T.eq("S3 no getFieldInfo call", COUNT.fieldInfo, 0)
    mgr.soilFertilizerIntegration = { isActive = function() return true end }
    hud.scrollOffset = 0
end)
