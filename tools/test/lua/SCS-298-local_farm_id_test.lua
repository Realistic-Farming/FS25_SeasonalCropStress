--!load: src/WaterBalance.lua, src/WeatherIntegration.lua, src/SoilFineSnapshot.lua, src/CropStressModifier.lua, src/HUDOverlay.lua, src/CropConsultant.lua, src/NPCIntegration.lua, src/FinanceIntegration.lua, src/integrations/OptionScalingResolver.lua, src/ReleaseGate.lua, src/maps/CropStressValueMap.lua, src/SoilMoistureSystem.lua, src/SoilMoistureGround.lua, src/IrrigationManager.lua, src/RunoffSystem.lua, src/settings/CropStressSettings.lua, src/settings/CropStressSettingsPanel.lua, src/settings/SettingsHubBridge.lua, src/integrations/CropStressStateLedgerBridge.lua, src/integrations/CropStressNetworkSyncBridge.lua, src/integrations/CropStressMasterHUDBridge.lua, src/events/CropStressMoistureInitEvent.lua, src/events/CropStressHeatRequestEvent.lua, src/events/CropStressHeatResultEvent.lua, src/SaveLoadHandler.lua, src/gui/CsDialogLoader.lua, src/CropStressManager.lua, src/ui/CsPDAScreen.lua, tools/test/lua/maint165_main_world.lua, main.lua
-- Issue #298, the menu half: the HUD and the PDA read "which farm am I" from the manager's
-- getLocalFarmId. It looked for a player the game never sets (g_currentMission.player), then for
-- a farm id on the user (the engine's User has none), and then answered farm 1. So a spectator
-- (farm 0) and every player of farm 2 and up saw farm 1's fields in the HUD and the PDA.
--
-- The fix: the local farm is whatever the engine says it is, g_currentMission:getFarmId()
-- (FSBaseMission.lua:1069-1088: the local player's farm; nil with no player on a server, 0 on a
-- client before the player exists, 0 on the spectator farm), and nothing else. Farm 0 and nil
-- come back as nil. A nil farm owns nothing: isFarmlandOwnedByFarm(id, nil) is false (it used to
-- be true for any farmland the mapping did not hold, because nil == nil), and the PDA's
-- "fields owned" count compares with the same helper and the farmland's own id (it compared a
-- field `ownerFarmId` that the game's Farmland class does not have, Farmland.lua:56 names it
-- `farmId`, so the count was 0 for everyone).
--
-- THE ENTRY-POINT BAR (R-18). main.lua itself runs: its Mission00.load creates the manager
-- through the real CropStressManager.new() and its loadMission00Finished runs the real
-- initialize(). Everything below goes through that manager's own getLocalFarmId and
-- isFarmlandOwnedByFarm, the real HUDOverlay:rebuildDisplayRows and the real
-- CsPDAScreen:_rebuildData and :_rebuildStats. Set by hand: the player (g_localPlayer, as the
-- engine has it) and the data the manager's update would fill (the moisture rows, the field
-- table, the farmland owner table).
--
-- Groups: E the wiring, A the local farm, B the ownership helper, H the HUD rows, P the PDA
-- rows and counts.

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

local mission = g_currentMission

-- The engine's FSBaseMission:getFarmId (FSBaseMission.lua:1069-1088), the branch without a
-- connection. A server (single player, host or dedicated) answers from g_localPlayer and has
-- nil when there is none; a client answers 0 before its player exists.
local isServer = true
function mission:getIsServer() return isServer end
function mission:getFarmId(connection)
    if self:getIsServer() then
        if g_localPlayer == nil or connection ~= nil then
            return nil
        end
        return g_localPlayer.farmId
    end
    return g_localPlayer == nil and 0 or g_localPlayer.farmId
end

local function playAs(farmId)
    g_localPlayer = farmId ~= nil and { farmId = farmId } or nil
end

local mgr, hud

local function ids(rows, key)
    local out = {}
    for _, r in ipairs(rows) do out[#out + 1] = r[key] end
    table.sort(out)
    return table.concat(out, ",")
end

-- Three tracked fields. Farmland 1 and 3 are farm 1's, 2 is farm 2's (the engine's
-- farmlandMapping, FarmlandManager.lua:26 and :243), 4 is NPC land (farm 0).
local function world()
    g_farmlandManager = { farmlandMapping = { [1] = 1, [2] = 2, [3] = 1, [4] = 0 } }
end

group("E wiring", function()
    quiet(function() Mission00.load(mission) end)
    quiet(function() Mission00.loadMission00Finished(mission) end)
    mgr = mission.cropStressManager
    T.ok("E1 [reached: main.lua's Mission00.load created the manager]", mgr ~= nil)
    hud = mgr and mgr.hudOverlay
    T.ok("E2 [reached: initialize() built the real HUDOverlay]", hud ~= nil and getmetatable(hud) ~= nil)
    T.ok("E3 [reached: the manager carries getLocalFarmId and isFarmlandOwnedByFarm]",
        mgr ~= nil and type(mgr.getLocalFarmId) == "function" and type(mgr.isFarmlandOwnedByFarm) == "function")
    g_cropStressManager = mgr
end)

group("A local farm", function()
    isServer = true
    playAs(1)
    T.eq("A1 a player of farm 1 is farm 1", mgr.getLocalFarmId(), 1)
    playAs(2)
    T.eq("A2 NAMED: a player of farm 2 is farm 2, not farm 1", mgr.getLocalFarmId(), 2)
    playAs(5)
    T.eq("A3 a player of farm 5 is farm 5", mgr.getLocalFarmId(), 5)
    playAs(0)
    T.eq("A4 NAMED: a player on the spectator farm (0) has no farm, not farm 1", mgr.getLocalFarmId(), nil)
    isServer = false
    playAs(nil)
    T.eq("A5 NAMED: a client whose player does not exist yet (the engine answers 0) has no farm", mgr.getLocalFarmId(), nil)
    playAs(3)
    T.eq("A5b a client with its player is that farm", mgr.getLocalFarmId(), 3)
    isServer = true
    playAs(nil)
    T.eq("A6 a server with no local player (the engine answers nil) has no farm", mgr.getLocalFarmId(), nil)

    -- The lookups the old code tried first do not answer any more.
    mission.player = { farmId = 3 }
    mission.playerUserId = 77
    mission.userManager = { getUserByUserId = function() return { farmId = 4 } end }
    playAs(0)
    T.eq("A7 NAMED: a stray mission.player and a user farm do not answer for a spectator", mgr.getLocalFarmId(), nil)
    playAs(2)
    T.eq("A8 and do not override the engine's farm", mgr.getLocalFarmId(), 2)
    mission.player, mission.playerUserId, mission.userManager = nil, nil, nil

    local realGet = mission.getFarmId
    mission.getFarmId = nil
    T.eq("A9 a mission with no getFarmId has no farm, not farm 1", mgr.getLocalFarmId(), nil)
    mission.getFarmId = function() return "2" end
    T.eq("A10 an answer that is not a number is no farm", mgr.getLocalFarmId(), nil)
    mission.getFarmId = function() return -1 end
    T.eq("A11 a negative answer is no farm", mgr.getLocalFarmId(), nil)
    mission.getFarmId = realGet
    g_currentMission = nil
    T.eq("A12 NAMED: no mission at all has no farm, not farm 1", mgr.getLocalFarmId(), nil)
    g_currentMission = mission
    T.eq("A13 the engine's farm is read again once the stubs are removed", (function() playAs(4); return mgr.getLocalFarmId() end)(), 4)
end)

group("B ownership helper", function()
    world()
    local owns = mgr.isFarmlandOwnedByFarm
    T.ok("B1 farmland 1 is farm 1's", owns(1, 1) == true)
    T.ok("B2 farmland 1 is not farm 2's", owns(1, 2) == false)
    T.ok("B3 farmland 2 is farm 2's", owns(2, 2) == true)
    T.ok("B4 NAMED: a nil farm owns no farmland", owns(1, nil) == false)
    T.ok("B5 NAMED: a nil farm does not own a farmland the table does not hold", owns(999, nil) == false)
    T.ok("B6 a farm does not own a farmland the table does not hold", owns(999, 1) == false)
    T.ok("B7 [unchanged] NPC land is farm 0's", owns(4, 0) == true)
    g_farmlandManager = nil
    T.ok("B8 [unchanged] no farmland manager: nothing is owned", owns(1, 1) == false)
    world()
end)

-- The HUD's rows. The soil system is the real one, only its sorted list is set (data the
-- manager's update would fill).
local function hudRows(farmId)
    world()
    playAs(farmId)
    mgr.fieldById = {}
    mgr.soilSystem.getFieldsSortedByMoisture = function()
        return {
            { fieldId = 1, moisture = 0.20, soilType = "LOAM" },
            { fieldId = 2, moisture = 0.35, soilType = "LOAM" },
            { fieldId = 3, moisture = 0.50, soilType = "LOAM" },
        }
    end
    hud:rebuildDisplayRows()
    return ids(hud.displayRows, "fieldId")
end

group("H HUD rows", function()
    isServer = true
    T.eq("H1 a player of farm 1 sees farm 1's fields", hudRows(1), "1,3")
    T.eq("H2 NAMED: a player of farm 2 sees farm 2's field and not farm 1's", hudRows(2), "2")
    -- The HUD's own fallback, not changed here: a local farm that owns no tracked field gets the
    -- whole tracked list, so the panel is not blank for a new farm. A spectator has no farm, so
    -- it takes the same fallback; it no longer gets farm 1's list as if it were farm 1.
    T.eq("H3 [unchanged fallback] a farm that owns no tracked field gets the tracked list", hudRows(7), "1,2,3")
    T.eq("H4 NAMED: a spectator takes that fallback and not farm 1's list", hudRows(0), "1,2,3")
    T.eq("H5 a server with no local player takes the same fallback", hudRows(nil), "1,2,3")
end)

-- The PDA. The fields are the engine's shape: a field's farmland is the Farmland object, with
-- its own id (Farmland.lua:25) and its owner under `farmId` (Farmland.lua:56), and no
-- `ownerFarmId`.
local function pdaWorld(farmId)
    world()
    playAs(farmId)
    g_cropStressManager = mgr
    mgr.fieldById = {
        [1] = { farmland = { id = 1, farmId = 1 } },
        [2] = { farmland = { id = 2, farmId = 2 } },
        [3] = { farmland = { id = 3, farmId = 1 } },
    }
    mgr.soilSystem.fieldData = {
        [1] = { moisture = 0.20, aggregateState = "CURRENT" },
        [2] = { moisture = 0.35, aggregateState = "CURRENT" },
        [3] = { moisture = 0.50, aggregateState = "CURRENT" },
    }
    mgr.soilSystem.refreshForPublication = nil
end

local function textStub()
    local t = { text = "?" }
    function t:setText(v) self.text = v end
    function t:setTextColor() end
    return t
end

local function pdaRows(farmId, ownedOnly)
    pdaWorld(farmId)
    local screen = setmetatable({ showOwnedOnly = ownedOnly }, { __index = CsPDAScreen })
    screen:_rebuildData()
    return ids(screen.fieldData, "fieldId")
end

local function pdaOwnedCount(farmId)
    pdaWorld(farmId)
    local screen = setmetatable({ statsFieldsOwned = textStub(), statsFieldsTracked = textStub() }, { __index = CsPDAScreen })
    screen:_rebuildStats()
    return screen.statsFieldsOwned.text, screen.statsFieldsTracked.text
end

group("P PDA", function()
    isServer = true
    T.eq("P1 [control] without the owned-only filter every tracked field is listed", pdaRows(2, false), "1,2,3")
    T.eq("P2 a player of farm 1 with the owned-only filter sees farm 1's fields", pdaRows(1, true), "1,3")
    T.eq("P3 NAMED: a player of farm 2 with the owned-only filter sees farm 2's field and not farm 1's", pdaRows(2, true), "2")
    T.eq("P4 NAMED: a spectator with the owned-only filter sees no field, not farm 1's", pdaRows(0, true), "")
    T.eq("P5 a server with no local player with the owned-only filter sees no field", pdaRows(nil, true), "")

    local owned, tracked = pdaOwnedCount(1)
    T.eq("P6 NAMED: farm 1 owns two of the three tracked fields (the count was 0)", owned, "2")
    T.eq("P7 [control] the tracked count is all three", tracked, "3")
    T.eq("P8 NAMED: farm 2 owns one", (pdaOwnedCount(2)), "1")
    T.eq("P9 a farm that owns none owns zero", (pdaOwnedCount(7)), "0")
    T.eq("P10 NAMED: a spectator owns none, not every field", (pdaOwnedCount(0)), "0")
    T.eq("P11 a server with no local player owns none", (pdaOwnedCount(nil)), "0")
end)
