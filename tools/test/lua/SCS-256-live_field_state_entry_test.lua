--!load: src/WaterBalance.lua, src/WeatherIntegration.lua, src/SoilFineSnapshot.lua, src/CropStressModifier.lua, src/HUDOverlay.lua, src/CropConsultant.lua, src/NPCIntegration.lua, src/FinanceIntegration.lua, src/CoursePlayIntegration.lua, src/integrations/OptionScalingResolver.lua, src/ReleaseGate.lua, src/maps/CropStressValueMap.lua, src/SoilMoistureSystem.lua, src/SoilMoistureGround.lua, src/IrrigationManager.lua, src/RunoffSystem.lua, src/settings/CropStressSettings.lua, src/settings/CropStressSettingsPanel.lua, src/settings/SettingsHubBridge.lua, src/integrations/CropStressStateLedgerBridge.lua, src/integrations/CropStressNetworkSyncBridge.lua, src/integrations/CropStressMasterHUDBridge.lua, src/events/CropStressMoistureInitEvent.lua, src/events/CropStressHeatRequestEvent.lua, src/events/CropStressHeatResultEvent.lua, src/SaveLoadHandler.lua, src/gui/CsDialogLoader.lua, src/events/CropStressSettingsSyncEvent.lua, src/CropStressManager.lua, src/ui/CsPDAScreen.lua, src/ui/CsRfPdaGuest.lua, gui/CropConsultantDialog.lua, gui/IrrigationScheduleDialog.lua, tools/test/lua/maint165_main_world.lua, main.lua
-- SCS-256: the mod reads the crop and the growth stage that are on the field now,
-- in the stress accrual and on every screen.
--
-- THE ENGINE, as the in-game probes found it (FS25 1.25.1.0):
--   * field.fieldState on a field the player owns is NOT refreshed when the ground
--     changes (sowing, growth periods, a harvest, a save, a reload): it keeps the old
--     crop and stage (#256 probe). Here it is a
--     FieldState that never changes; any write to it or any update call on it is
--     counted, because the mod must not touch the shared object.
--   * FieldState.new() then :update(x, z) fills fruitTypeIndex, growthState and
--     isValid from the ground at (x, z). field.posX/posZ is the point the engine's own
--     Field:updateState passes (probe hook log). Here the ground is a table keyed by
--     the point. The double sets isValid = false off the ground table: an assumption
--     of this bench, not seen in game (posX/posZ is always on its field).
--
-- Every row goes through main.lua's real entry (Mission00.load and friends). The screen
-- rows then call the production function the screen calls. The stress rows call
-- CropStressModifier:processFieldStress, the per-field function of the hour: the hour
-- itself stops at the mission field manager check without the #254 fix, which is a
-- separate change with its own bar.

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
-- so a reader at the center is caught. Field 8: owned, a second field. Field 10: a third,
-- used only for the three-member blocks.
local function centerAt(cx, cz) return function() return cx, cz end end
local FIELD7 = { farmland = { id = 7 }, posX = 100, posZ = 100, fieldState = staleState(0, 0),
                 getCenterOfFieldWorldPosition = centerAt(150, 150) }
local FIELD8 = { farmland = { id = 8 }, posX = 300, posZ = 300, fieldState = staleState(WHEAT, 1),
                 getCenterOfFieldWorldPosition = centerAt(350, 350) }
local FIELD10 = { farmland = { id = 10 }, posX = 900, posZ = 900, fieldState = staleState(WHEAT, 1) }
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
-- Part D: the hour reads part B's Tp and Ta of the tick (default: 1 mm wanted,
-- 0.25 mm given, a dry hour).
local function hour(moisture, tp, ta)
    quiet(function() mgr.soilSystem:setMoisture(7, moisture) end)
    local d = mgr.soilSystem.fieldData[7]
    d.lastTp, d.lastTa = tp or 1.0, ta or 0.25
    quiet(function() mgr.stressModifier:processFieldStress(mgr.fieldById[7], 7, moisture, 1) end)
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
end)

-- #256: stress reads the ground, not the stale shared state.
group("B256 stress reads the crop on the ground now", function()
    -- Part D, maize stage 4 or 5 (Ky 1.0), Tp 1 mm, Ta 0.25 mm: a 0.75 mm shortfall
    -- under the 100 mm floor is a loss of 0.0075, stress 0.0075 / 0.30 = 0.025
    -- The shared state says no crop (what the player's field held at load); the ground
    -- has maize in its window. The old reader saw no crop and did nothing.
    FIELD7.fieldState = staleState(0, 0)
    setGround(100, 100, MAIZE, 5)
    mgr.stressModifier.fieldStress[7], mgr.stressModifier.lastFruitTypeIndex[7] = 0, nil
    hour(0.15)
    T.near("B256 stale says no crop, ground has maize stage 5: stress builds", stress7(), 0.025, 1e-9)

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
    hour(0.50, 1.0, 1.0)                 -- soybean at 0.50 gets all its water (Ks 1)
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
    -- The local farm is the engine's answer (a player of farm 1); the manager no longer assumes farm 1.
    mission.getFarmId = function() return 1 end
    mission.soilFertilityManager = {}
    mission.RfPdaSoilMerge = { readGroups = function() return { { fieldId = 8, memberIds = { 8, 7 } } } end }
    quiet(function() mgr.soilSystem:setMoisture(8, 0.35) end)
    local block = hudRow(8)
    T.ok("S256 HUD block: member 7's maize makes the block Mixed", block ~= nil and block.cropName == "Mixed", tostring(block and block.cropName))
    T.ok("S256 HUD block: member 7 in its window flags the block", block ~= nil and block.inStressWindow == true)
    mission.soilFertilityManager, mission.RfPdaSoilMerge, g_farmlandManager.farmlandMapping = nil, nil, nil
    mission.getFarmId = nil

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

-- An unread point is not "no crop": no screen may call the field empty.
group("U256 an unreadable point shows as unread, not as no crop", function()
    local dlg = setmetatable({}, { __index = CropConsultantDialog })
    local idlg = setmetatable({}, { __index = IrrigationScheduleDialog })
    local function pdaRow(fid)
        local screen = setmetatable({ showOwnedOnly = false }, { __index = CsPDAScreen })
        quiet(function() screen:_rebuildData() end)
        for _, r in ipairs(screen.fieldData or {}) do if r.fieldId == fid then return r end end
        return nil
    end
    local function guestRow(fid)
        mission.getFarmId = function() return 1 end
        local rows
        quiet(function() rows = CsRfPdaGuest.buildFieldRows() end)
        mission.getFarmId = nil
        for _, r in ipairs(rows or {}) do if r.fieldId == fid then return r end end
        return nil
    end
    local function tipFor(fid)
        local tip
        quiet(function() tip = CsRfPdaGuest.buildNextStepLine(fid) end)
        return tip
    end
    local function stubRow(fid)
        local hud = mgr.hudOverlay
        hud.isVisible = false
        hud.rebuildDisplayRows = function(self) self.displayRows = {} end
        quiet(function() hud:toggle() end)
        hud.rebuildDisplayRows = nil
        hud.isVisible = false
        for _, r in ipairs(hud.displayRows or {}) do if r.fieldId == fid then return r end end
        return nil
    end

    FIELD7.fieldState = staleState(MAIZE, 4)
    GROUND[key(100, 100)] = nil              -- unreadable
    quiet(function() mgr.soilSystem:setMoisture(7, 0.15) end)

    local row = hudRow(7)
    T.ok("U256 HUD row: ?, no stage, no window flag", row ~= nil and row.cropName == "?" and row.growthStage == nil and row.inStressWindow == false,
        tostring(row and row.cropName))
    local stub = stubRow(7)
    T.ok("U256 HUD stub row: ?", stub ~= nil and stub.cropName == "?", tostring(stub and stub.cropName))
    T.eq("U256 consultant: ?", mgr.consultant:getCropName(7), "?")
    T.eq("U256 consultant dialog: ?", dlg:getCropName(7), "?")
    T.eq("U256 irrigation dialog: ?", idlg:getCropName(7), "?")
    local p = pdaRow(7)
    T.ok("U256 PDA screen row: ?", p ~= nil and p.cropName == "?", tostring(p and p.cropName))
    local g = guestRow(7)
    T.ok("U256 PDA guest row: ?", g ~= nil and g.cropName == "?", tostring(g and g.cropName))
    local tip = tipFor(7)
    T.ok("U256 PDA guest tip: does not say No crop", type(tip) == "string" and tip:find("No crop", 1, true) == nil, tostring(tip))
    T.ok("U256 PDA guest tip: keeps the moisture advice", type(tip) == "string" and tip:find("Moisture critical", 1, true) ~= nil, tostring(tip))

    -- The contrast: a point that reads as empty is still shown as no crop.
    setGround(100, 100, 0, 0)
    row, p, g = hudRow(7), pdaRow(7), guestRow(7)
    T.ok("U256 empty ground: HUD says Fallow", row ~= nil and row.cropName == "Fallow", tostring(row and row.cropName))
    T.eq("U256 empty ground: consultant dialog says Fallow", dlg:getCropName(7), "Fallow")
    T.eq("U256 empty ground: irrigation dialog says Fallow", idlg:getCropName(7), "Fallow")
    T.ok("U256 empty ground: PDA screen shows its no-crop dash", p ~= nil and p.cropName ~= "?" and p.cropName ~= "Maize", tostring(p and p.cropName))
    local emptyDash = p and p.cropName
    T.ok("U256 empty ground: PDA guest row shows its no-crop dash", g ~= nil and g.cropName == "-", tostring(g and g.cropName))

    -- Blocks of fields (the Soil merge bridge). Each case: lead first, then members, each
    -- "unread", "empty" or a crop; then the crop each block row must show.
    local FIELDS = { [7] = FIELD7, [8] = FIELD8, [10] = FIELD10 }
    local function put(fid, what)
        local f = FIELDS[fid]
        if what == "unread" then GROUND[key(f.posX, f.posZ)] = nil
        elseif what == "empty" then setGround(f.posX, f.posZ, 0, 0)
        else setGround(f.posX, f.posZ, what, 2) end
    end
    local savedData10 = mgr.soilSystem.fieldData[10]
    mgr.fieldById[10] = FIELD10
    mgr.soilSystem.fieldData[10] = {}
    for k, v in pairs(mgr.soilSystem.fieldData[8]) do mgr.soilSystem.fieldData[10][k] = v end
    local function blockCrops(members, whats)
        for i, fid in ipairs(members) do put(fid, whats[i]) end
        for _, fid in ipairs({ 7, 8, 10 }) do
            local used = false
            for _, m in ipairs(members) do used = used or m == fid end
            if not used then put(fid, "empty") end
        end
        local lead = members[1]
        local groups = { { fieldId = lead, memberIds = members } }
        for _, fid in ipairs({ 7, 8, 10 }) do
            local used = false
            for _, m in ipairs(members) do used = used or m == fid end
            if not used then groups[#groups + 1] = { fieldId = fid, memberIds = { fid } } end
        end
        g_farmlandManager.farmlandMapping = { [7] = 1, [8] = 1, [10] = 1 }
        mission.getFarmId = function() return 1 end
        mission.soilFertilityManager = {}
        mission.RfPdaSoilMerge = { readGroups = function() return groups end, buildGroups = function() return groups end }
        for _, fid in ipairs({ 7, 8, 10 }) do quiet(function() mgr.soilSystem:setMoisture(fid, 0.35) end) end
        local h, s, gr = hudRow(lead), pdaRow(lead), guestRow(lead)
        mission.soilFertilityManager, mission.RfPdaSoilMerge, g_farmlandManager.farmlandMapping = nil, nil, nil
        mission.getFarmId = nil
        return h and h.cropName, s and s.cropName, gr and gr.cropName
    end
    local function expect(label, members, whats, hudName, pdaName, guestName)
        local h, s, gr = blockCrops(members, whats)
        T.eq("U256 block " .. label .. ": HUD", h, hudName)
        T.eq("U256 block " .. label .. ": PDA screen", s, pdaName)
        T.eq("U256 block " .. label .. ": PDA guest", gr, guestName)
    end
    local mixed = "cs_rf_pda_crop_mixed"      -- the PDA screen's tr() gives the key here
    expect("wheat + unread", { 8, 7 }, { WHEAT, "unread" }, "Wheat", "Wheat", "Wheat")
    expect("unread + wheat", { 7, 8 }, { "unread", WHEAT }, "Wheat", "Wheat", "Wheat")
    expect("empty + unread", { 8, 7 }, { "empty", "unread" }, "?", "?", "?")
    expect("unread + empty", { 7, 8 }, { "unread", "empty" }, "?", "?", "?")
    expect("unread + unread", { 7, 8 }, { "unread", "unread" }, "?", "?", "?")
    expect("wheat + unread + maize", { 8, 7, 10 }, { WHEAT, "unread", MAIZE }, "Mixed", mixed, "Mixed")
    expect("unread + wheat + maize", { 7, 8, 10 }, { "unread", WHEAT, MAIZE }, "Mixed", mixed, "Mixed")
    -- The Next line of the selected block, drawn by the guest's own onShow, which is what
    -- the PDA page calls. Lead 8 is empty; member 7 decides.
    local function nextLine(seven)
        put(8, "empty"); put(7, seven); put(10, "empty")
        mgr.fieldById[8] = FIELD8
        quiet(function() mgr.soilSystem:setMoisture(8, 0.15) end)
        local texts = {}
        local function element(id)
            return { setText = function(_, t) texts[id] = t end, setVisible = function() end,
                     setTextColor = function() end, setDisabled = function() end }
        end
        local container = { getDescendantById = function(_, id)
            if id == "csDetailField" or id == "csDetailMoisture" then return element(id) end
            return nil
        end }
        local saved = g_inGameMenu
        g_inGameMenu = { menuRealisticFarming = { csSelectedFieldId = 8,
            csFieldData = { { fieldId = 8, memberFieldIds = { 8, 7 }, cropName = "-" } } } }
        local ok, err = pcall(quiet, function() CsRfPdaGuest.onShow(container, true) end)
        g_inGameMenu = saved
        return ok and tostring(texts.csDetailMoisture) or ("error " .. tostring(err))
    end
    local line = nextLine("unread")
    T.ok("U256 block Next line, empty lead and unread member: the moisture advice, not No crop",
        line:find("Moisture critical", 1, true) ~= nil and line:find("No crop", 1, true) == nil, line)
    line = nextLine("empty")
    T.ok("U256 block Next line, all members empty: No crop", line:find("No crop", 1, true) ~= nil, line)

    -- No unread member: the blocks answer as before.
    expect("empty + empty", { 8, 7 }, { "empty", "empty" }, "Fallow", emptyDash, "-")
    expect("wheat + maize", { 8, 7 }, { WHEAT, MAIZE }, "Mixed", mixed, "Mixed")

    mgr.fieldById[10], mgr.soilSystem.fieldData[10] = nil, savedData10
    setGround(100, 100, MAIZE, 4)
    setGround(300, 300, WHEAT, 1)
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
