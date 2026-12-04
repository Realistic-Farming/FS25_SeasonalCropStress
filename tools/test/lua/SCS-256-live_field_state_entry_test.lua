--!load: src/WeatherIntegration.lua, src/SoilFineSnapshot.lua, src/CropStressModifier.lua, src/HUDOverlay.lua, src/CropConsultant.lua, src/NPCIntegration.lua, src/FinanceIntegration.lua, src/CoursePlayIntegration.lua, src/integrations/OptionScalingResolver.lua, src/ReleaseGate.lua, src/maps/CropStressValueMap.lua, src/SoilMoistureSystem.lua, src/SoilMoistureGround.lua, src/IrrigationManager.lua, src/RunoffSystem.lua, src/settings/CropStressSettings.lua, src/settings/CropStressSettingsPanel.lua, src/settings/SettingsHubBridge.lua, src/integrations/CropStressStateLedgerBridge.lua, src/integrations/CropStressNetworkSyncBridge.lua, src/integrations/CropStressMasterHUDBridge.lua, src/events/CropStressMoistureInitEvent.lua, src/events/CropStressHeatRequestEvent.lua, src/events/CropStressHeatResultEvent.lua, src/SaveLoadHandler.lua, src/gui/CsDialogLoader.lua, src/events/CropStressSettingsSyncEvent.lua, src/CropStressManager.lua, src/ui/CsPDAScreen.lua, src/ui/CsRfPdaGuest.lua, gui/CropConsultantDialog.lua, gui/IrrigationScheduleDialog.lua, tools/test/lua/maint165_main_world.lua, main.lua
-- SCS-256 and SCS-254: the mod reads the crop and the growth stage that are on the
-- field now, and the hourly stress runs in FS25.
--
-- THE ENGINE, as the in-game probes found it (FS25 1.25.1.0):
--   * g_currentMission.fieldManager is nil. The field manager is g_fieldManager, and
--     g_fieldManager.fields is the field list (#254 probe).
--   * field.fieldState on a field the player owns is NOT refreshed when the ground
--     changes (sowing, growth periods, a harvest, a save, a reload): it keeps the old
--     crop and stage (#256 probe, evidence SCS-fieldstate-20261203). Here it is a
--     FieldState that never changes; any write to it or any update call on it is
--     counted, because the mod must not touch the shared object.
--   * FieldState.new() then :update(x, z) fills fruitTypeIndex, growthState and
--     isValid from the ground at (x, z). field.posX/posZ is the point the engine's own
--     Field:updateState passes (probe hook log). Here the ground is a table keyed by
--     the point. The double sets isValid = false off the ground table: an assumption
--     of this bench, not seen in game (posX/posZ is always on its field).
--
-- Every row goes through main.lua's real entry (Mission00.load and friends), then the
-- production function a player's hour or screen calls.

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
local function setGround(x, z, fti, gs) GROUND[key(x, z)] = { fti = fti, gs = gs } end

local COUNT = { new = 0, privateUpdates = {}, sharedUpdates = 0, sharedWrites = 0 }
FieldState = {}
FieldState.__index = FieldState
function FieldState.new()
    COUNT.new = COUNT.new + 1
    return setmetatable({ isValid = false, fruitTypeIndex = 0, growthState = 0 }, FieldState)
end
function FieldState:update(x, z)
    if rawget(self, "_sharedData") ~= nil then
        COUNT.sharedUpdates = COUNT.sharedUpdates + 1
        return
    end
    COUNT.privateUpdates[#COUNT.privateUpdates + 1] = { obj = self, x = x, z = z }
    local g = GROUND[key(x, z)]
    if g == nil then
        self.isValid, self.fruitTypeIndex, self.growthState = false, 0, 0
    else
        self.isValid, self.fruitTypeIndex, self.growthState = true, g.fti, g.gs
    end
end

--- The shared field.fieldState: holds what the field had at load, forever.
local function staleState(fti, gs)
    local data = { fruitTypeIndex = fti, growthState = gs, isValid = true }
    return setmetatable({ _sharedData = data }, {
        __index = function(_, k) if data[k] ~= nil then return data[k] end return FieldState[k] end,
        __newindex = function(_, _k, _v) COUNT.sharedWrites = COUNT.sharedWrites + 1 end,
    })
end

local MAIZE, WHEAT, SOY = 5, 6, 7
local FRUITS = { [MAIZE] = { name = "MAIZE" }, [WHEAT] = { name = "WHEAT" }, [SOY] = { name = "SOYBEAN" } }
g_fruitTypeManager = { getFruitTypeByIndex = function(_, i) return FRUITS[i] end }

-- Field 7: owned, read at posX/posZ (100, 100). Its center (150, 150) holds other ground,
-- so a reader at the center is caught. Field 8: owned, a second field. Field 9: in the
-- engine's list but not in the manager's map (the getFieldObject fallbacks).
local function centerAt(cx, cz) return function() return cx, cz end end
local FIELD7 = { farmland = { id = 7 }, posX = 100, posZ = 100, fieldState = staleState(0, 0),
                 getCenterOfFieldWorldPosition = centerAt(150, 150) }
local FIELD8 = { farmland = { id = 8 }, posX = 300, posZ = 300, fieldState = staleState(WHEAT, 1),
                 getCenterOfFieldWorldPosition = centerAt(350, 350) }
local FIELD9 = { farmland = { id = 9 }, posX = 500, posZ = 500, fieldState = staleState(WHEAT, 4),
                 getCenterOfFieldWorldPosition = centerAt(550, 550) }
setGround(150, 150, WHEAT, 2)
setGround(350, 350, WHEAT, 2)
setGround(300, 300, WHEAT, 1)
g_fieldManager = { fields = { FIELD7, FIELD8 } }
g_farmlandManager = {
    getFarmlandAtWorldPosition = function(_, _x, _z) return { id = 7 } end,
    getFarmlandOwner = function(_, _id) return 1 end,
}
g_vehicleTypeManager = { types = {} }
Cutter = { processCutterArea = function() return 0, 0 end }

local mgr
local mission = g_currentMission
mission.settingsHub = { registerModule = function() return true end }
mission.fieldManager = nil      -- FS25: there is no mission field manager
g_settingsHub = nil

local function stress7() return mgr.stressModifier.fieldStress[7] or 0 end
local function hour(moisture)
    quiet(function() mgr.soilSystem:setMoisture(7, moisture) end)
    quiet(function() mgr.stressModifier:hourlyUpdate(1) end)
end
local function hudRow(fid)
    quiet(function() mgr.hudOverlay:rebuildDisplayRows() end)
    for _, r in ipairs(mgr.hudOverlay.displayRows or {}) do if r.fieldId == fid then return r end end
    return nil
end

group("E0 entry", function()
    g_server, g_client = { broadcastEvent = function() end }, nil
    quiet(function() Mission00.load(mission) end)
    quiet(function() Mission00.loadMission00Finished(mission) end)
    quiet(function() Mission00.onStartMission(mission) end)
    mgr = mission.cropStressManager
    quiet(function() mgr.soilSystem:enumerateFields() end)
    quiet(function() mgr:buildFieldMap() end)
    T.ok("E0 [reached] main.lua built the manager, fields 7 and 8 are tracked and mapped",
        mgr ~= nil and mgr.soilSystem.fieldData[7] ~= nil and mgr.fieldById[7] == FIELD7 and mgr.fieldById[8] == FIELD8)
    T.ok("E0 the engine double: no mission field manager", g_currentMission.fieldManager == nil)
end)

-- SCS-T2: the rows below pin per-hour numbers. At the anchor month length the season
-- scale is 1, so the mission runs at that length here.
mission.environment.daysPerPeriod = CropStressModifier.DROUGHT_ANCHOR_DAYS

-- #254: the hour runs with g_currentMission.fieldManager nil.
group("A254 the hourly stress runs in FS25", function()
    setGround(100, 100, MAIZE, 4)        -- maize stage 4: inside its {4,5} window
    mgr.stressModifier.fieldStress[7] = 0
    hour(0.15)
    -- maize: 0.006 per hour * (0.40 - 0.15) / 0.40 = 0.00375, divided by the drought
    -- availability at 0.15 (0.5 + 0.5 * 0.15 / 0.30 = 0.75, no Soil): 0.005
    T.near("A254 one hour on dry maize in its window, no mission field manager: stress 0.005", stress7(), 0.005, 1e-9)
    hour(0.15)
    T.near("A254 a second hour adds the same again", stress7(), 0.010, 1e-9)
end)

-- #256: stress reads the ground, not the stale shared state.
group("B256 stress reads the crop on the ground now", function()
    -- The shared state says no crop (what the player's field held at load); the ground
    -- has maize in its window. The old reader saw no crop and did nothing.
    FIELD7.fieldState = staleState(0, 0)
    setGround(100, 100, MAIZE, 5)
    mgr.stressModifier.fieldStress[7], mgr.stressModifier.lastFruitTypeIndex[7] = 0, nil
    hour(0.15)
    T.near("B256 stale says no crop, ground has maize stage 5: stress builds", stress7(), 0.005, 1e-9)

    -- The shared state says maize in its window; the ground was harvested and worked
    -- (no crop). The old reader went on stressing a crop that is gone.
    FIELD7.fieldState = staleState(MAIZE, 4)
    setGround(100, 100, 0, 0)
    mgr.stressModifier.fieldStress[7] = 0.5
    hour(0.15)
    T.eq("B256 stale says maize stage 4, ground has no crop: stress resets to 0", stress7(), 0)

    -- The shared state says maize stage 4; the ground has maize stage 1 (resown).
    setGround(100, 100, MAIZE, 1)
    mgr.stressModifier.fieldStress[7] = 0
    hour(0.15)
    T.eq("B256 stale says stage 4, ground says stage 1 (outside the window): no stress", stress7(), 0)

    -- The crop changed on the ground while the shared state holds the old one.
    setGround(100, 100, MAIZE, 5)
    mgr.stressModifier.fieldStress[7] = 0
    hour(0.15)
    mgr.stressModifier.fieldStress[7] = 0.4
    setGround(100, 100, SOY, 4)
    hour(0.50)                           -- soybean at 0.50 is above its 0.40 threshold
    T.eq("B256 maize to soybean on the ground, stale holds maize: the old crop's stress resets", stress7(), 0)
end)

group("C256 an unreadable point changes nothing", function()
    FIELD7.fieldState = staleState(MAIZE, 4)
    GROUND[key(100, 100)] = nil          -- the double says isValid = false here
    mgr.stressModifier.fieldStress[7] = 0.3
    mgr.stressModifier.lastFruitTypeIndex[7] = MAIZE
    hour(0.15)
    T.eq("C256 isValid false: stress is kept, not reset and not raised", stress7(), 0.3)
    T.eq("C256 isValid false: the last crop is kept", mgr.stressModifier.lastFruitTypeIndex[7], MAIZE)
    setGround(100, 100, MAIZE, 4)
end)

group("D256 the read point, the cache, and the shared state", function()
    local before = COUNT.new
    COUNT.privateUpdates = {}
    for _ = 1, 5 do hour(0.15) end
    quiet(function() mgr.hudOverlay:rebuildDisplayRows() end)
    T.ok("D256 [reached] the reads went through a FieldState", #COUNT.privateUpdates >= 5, tostring(#COUNT.privateUpdates))
    local atPos, wrong = 0, nil
    for _, u in ipairs(COUNT.privateUpdates) do
        local f = (u.x == FIELD7.posX and u.z == FIELD7.posZ) and FIELD7
            or (u.x == FIELD8.posX and u.z == FIELD8.posZ) and FIELD8 or nil
        if f ~= nil then atPos = atPos + 1 else wrong = string.format("%s,%s", tostring(u.x), tostring(u.z)) end
    end
    T.ok("D256 every read is at the field's posX/posZ (the engine's own point)", wrong == nil and atPos == #COUNT.privateUpdates, tostring(wrong))
    T.ok("D256 no new FieldState after the first read of a field (one cached object per field)", COUNT.new == before, (COUNT.new - before) .. " new")
    local objs, n = {}, 0
    for _, u in ipairs(COUNT.privateUpdates) do if not objs[u.obj] then objs[u.obj] = true; n = n + 1 end end
    T.ok("D256 two fields read, two private objects", n == 2, tostring(n))
    T.eq("D256 the shared field.fieldState is never updated by the mod", COUNT.sharedUpdates, 0)
    T.eq("D256 the shared field.fieldState is never written by the mod", COUNT.sharedWrites, 0)
end)

-- The screens: each reads the ground. Ground: maize stage 4 at field 7; stale: wheat 1.
group("S256 the screens read the crop on the ground", function()
    FIELD7.fieldState = staleState(WHEAT, 1)
    setGround(100, 100, MAIZE, 4)
    quiet(function() mgr.soilSystem:setMoisture(7, 0.35) end)

    local row = hudRow(7)
    T.ok("S256 HUD row: crop is Maize", row ~= nil and row.cropName == "Maize", tostring(row and row.cropName))
    T.ok("S256 HUD row: stage is 4", row ~= nil and row.growthStage == 4, tostring(row and row.growthStage))
    T.ok("S256 HUD row: the stress window is flagged", row ~= nil and row.inStressWindow == true)

    -- Merged block: lead 8 (ground wheat 1), member 7 (ground maize 4, stale wheat 1).
    g_farmlandManager.farmlandMapping = { [7] = 1, [8] = 1 }
    mission.soilFertilityManager = {}
    mission.RfPdaSoilMerge = { readGroups = function() return { { fieldId = 8, memberIds = { 8, 7 } } } end }
    quiet(function() mgr.soilSystem:setMoisture(8, 0.35) end)
    local block = hudRow(8)
    T.ok("S256 HUD block: member 7's maize makes the block Mixed", block ~= nil and block.cropName == "Mixed", tostring(block and block.cropName))
    T.ok("S256 HUD block: member 7 in its window flags the block", block ~= nil and block.inStressWindow == true)
    mission.soilFertilityManager, mission.RfPdaSoilMerge, g_farmlandManager.farmlandMapping = nil, nil, nil

    -- First open with no rows: toggle() builds stub rows from fieldById.
    local hud = mgr.hudOverlay
    hud.isVisible = false
    hud.rebuildDisplayRows = function(self) self.displayRows = {} end
    quiet(function() hud:toggle() end)
    hud.rebuildDisplayRows = nil
    local stub
    for _, r in ipairs(hud.displayRows or {}) do if r.fieldId == 7 then stub = r end end
    T.ok("S256 HUD stub row: Maize, stage 4, flagged", stub ~= nil and stub.cropName == "Maize" and stub.growthStage == 4 and stub.inStressWindow == true,
        tostring(stub and stub.cropName) .. " " .. tostring(stub and stub.growthStage))
    hud.isVisible = false

    T.eq("S256 consultant: crop name", mgr.consultant:getCropName(7), "Maize")
    local dlg = setmetatable({}, { __index = CropConsultantDialog })
    T.eq("S256 consultant dialog: crop name", dlg:getCropName(7), "Maize")
    local idlg = setmetatable({}, { __index = IrrigationScheduleDialog })
    T.eq("S256 irrigation dialog: crop name", idlg:getCropName(7), "Maize")

    local screen = setmetatable({ showOwnedOnly = false }, { __index = CsPDAScreen })
    quiet(function() screen:_rebuildData() end)
    local prow
    for _, r in ipairs(screen.fieldData or {}) do if r.fieldId == 7 then prow = r end end
    T.ok("S256 PDA screen row: crop is Maize", prow ~= nil and prow.cropName == "Maize", tostring(prow and prow.cropName))

    local tip
    quiet(function() tip = CsRfPdaGuest.buildNextStepLine(7) end)
    T.ok("S256 PDA guest tip: Sensitive growth window", type(tip) == "string" and tip:find("Sensitive growth window", 1, true) ~= nil, tostring(tip))
    mission.getFarmId = function() return 1 end
    local rows
    quiet(function() rows = CsRfPdaGuest.buildFieldRows() end)
    local grow
    for _, r in ipairs(rows or {}) do if r.fieldId == 7 then grow = r end end
    T.ok("S256 PDA guest row: crop is Maize", grow ~= nil and grow.cropName == "Maize", tostring(grow and grow.cropName))
    mission.getFarmId = nil

    -- No crop on the ground, stale says wheat: the screens say so.
    setGround(100, 100, 0, 0)
    T.eq("S256 consultant: no crop on the ground reads Fallow", mgr.consultant:getCropName(7), "Fallow")
    quiet(function() tip = CsRfPdaGuest.buildNextStepLine(7) end)
    T.ok("S256 PDA guest tip: no crop", type(tip) == "string" and tip:find("No crop", 1, true) ~= nil, tostring(tip))
    setGround(100, 100, MAIZE, 4)
    T.eq("S256 screens: the shared field.fieldState is never updated", COUNT.sharedUpdates, 0)
    T.eq("S256 screens: the shared field.fieldState is never written", COUNT.sharedWrites, 0)
end)

-- #254: the other readers of g_currentMission.fieldManager use g_fieldManager.
group("F254 field lookups use g_fieldManager", function()
    g_fieldManager.fields[3] = FIELD9
    setGround(500, 500, SOY, 3)
    T.ok("F254 consultant finds a field that is not in the map", mgr.consultant:getFieldObject(9) == FIELD9)
    local dlg = setmetatable({}, { __index = CropConsultantDialog })
    T.ok("F254 consultant dialog finds a field that is not in the map", dlg:getFieldObject(9) == FIELD9)
    local idlg = setmetatable({}, { __index = IrrigationScheduleDialog })
    T.ok("F254 irrigation dialog finds a field that is not in the map", idlg:getFieldObject(9) == FIELD9)
    T.eq("F254 and reads its crop on the ground", mgr.consultant:getCropName(9), "Soybean")
    g_fieldManager.fields[3] = nil

    local cp = CoursePlayIntegration.new(mgr)
    cp.cpActive, cp.isInitialized = true, true
    local node = {}
    local realWT = getWorldTranslation
    getWorldTranslation = function(n) if n == node then return 110, 0, 95 end return realWT(n) end
    mission.vehicles = { { rootNode = node, getIsCpActive = function() return true end } }
    quiet(function() cp:hourlyRefresh() end)
    getWorldTranslation = realWT
    mission.vehicles = nil
    T.eq("F254 Courseplay: a CP vehicle on field 7 is counted on field 7", cp:getVehiclesOnField(7), 1)
end)

-- The bench path: with no FieldState class (other tests, never in game) the reader
-- falls back to field.fieldState, so older fixtures keep working.
group("G no FieldState class: the held state", function()
    local saved = FieldState
    FieldState = nil
    FIELD7.fieldState = { fruitTypeIndex = MAIZE, growthState = 5 }
    local fti, gs = CropStressModifier.readFieldCrop(FIELD7)
    T.ok("G fallback reads field.fieldState", fti == MAIZE and gs == 5, tostring(fti) .. ":" .. tostring(gs))
    FieldState = saved
    FIELD7.fieldState = staleState(WHEAT, 1)
end)

group("H no read point, and a failed update", function()
    local noPos = { farmland = { id = 11 }, fieldState = { fruitTypeIndex = SOY, growthState = 3 } }
    local fti, gs = CropStressModifier.readFieldCrop(noPos)
    T.ok("H no posX/posZ: the held state, as before", fti == SOY and gs == 3, tostring(fti) .. ":" .. tostring(gs))

    local f = { farmland = { id = 12 }, posX = 700, posZ = 700, fieldState = staleState(0, 0) }
    setGround(700, 700, MAIZE, 4)
    CropStressModifier.readFieldCrop(f)
    local first = CropStressModifier._liveFieldStates[f]
    local realUpdate = FieldState.update
    FieldState.update = function() error("engine error") end
    local r = CropStressModifier.readFieldCrop(f)
    FieldState.update = realUpdate
    T.ok("H a failed update reads nil", r == nil, tostring(r))
    T.ok("H a failed update drops the cached object", CropStressModifier._liveFieldStates[f] == nil and first ~= nil)
    fti, gs = CropStressModifier.readFieldCrop(f)
    T.ok("H the next read works with a new object", fti == MAIZE and gs == 4 and CropStressModifier._liveFieldStates[f] ~= first)
end)

g_server, g_client, g_fruitTypeManager, FieldState = nil, nil, nil, nil
