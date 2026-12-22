-- SCS-298-event_sender_farm_test.lua
-- #298: CropStressPivotRemoteEvent and CropStressScheduleSyncEvent worked out the farm of the
-- sender with a fallback chain: the connection's player farm, the user's farm, the manager's
-- getLocalFarmId (which ends in `return 1`), and g_currentMission.player.farmId. A player on the
-- spectator farm (farm id 0, for example one who has just joined) failed the first two steps and
-- the third answered 1 on the server, so that player could start, stop and switch to manual mode
-- any farm 1 pivot, drive a standalone Reinke's door, power and spray, and rewrite farm 1's
-- schedules, with farm 1 billed every hour the pivot ran.
--
-- The rule now: the server resolves the sender only with the engine's own
-- g_currentMission:getFarmId(connection), through IrrigationManager:resolveRequesterFarmId, as
-- Irrigate Now and the rain key already do. nil and 0 (the spectator farm) are refused. No local
-- farm, no farm 1 fallback.
--
-- THE ENTRY POINT is the events' run body on the server, with a connection. The fixture keeps
-- every old fallback alive on purpose (the manager answers farm 1 as local, the mission's
-- player is farm 1, the connection's player lookup answers 0) so a row fails if any of them is
-- still consulted. A refusal row carries a witness: an owned delivery on the SAME fixture that
-- must visibly apply.
--
-- Control: against origin/development 6606d6a the spectator rows (B, C) and the engine-follows
-- rows (D) must FAIL and the rest PASS; after the fix all pass.
--!load: src/WaterBalance.lua, src/IrrigationManager.lua, src/events/CropStressPivotRemoteEvent.lua, src/events/CropStressScheduleSyncEvent.lua

local function remoteConn()
  local c = { sent = {} }
  c.getIsServer = function(_self) return false end
  c.sendEvent = function(self, ev) self.sent[#self.sent + 1] = ev end
  return c
end

local activations, broadcasts

local function fixture()
  local irr = IrrigationManager.new({ settings = { enabled = true } })
  irr.manager = { settings = { enabled = true } }
  irr.systems = {
    [10] = { id = 10, ownerFarmId = 1, type = "pivot", manualMode = false,
             coveredFields = { 5 }, flowRatePerHour = 0.018, pressureMultiplier = 1.0,
             schedule = { startHour = 6, endHour = 10, activeDays = {} } },
    [11] = { id = 11, ownerFarmId = 2, type = "pivot", manualMode = false,
             coveredFields = { 6 }, flowRatePerHour = 0.018, pressureMultiplier = 1.0,
             schedule = { startHour = 6, endHour = 10, activeDays = {} } },
    -- a row with no placeable behind it (the pivot event has no placeable owner to compare)
    [12] = { id = 12, ownerFarmId = 1, type = "drip", manualMode = false,
             coveredFields = { 7 }, flowRatePerHour = 0.018, pressureMultiplier = 1.0,
             schedule = { startHour = 6, endHour = 10, activeDays = {} } },
  }
  irr.applyScheduleNow = function() end
  activations = {}
  irr.activateSystem = function(_s, id) activations[#activations + 1] = id end
  irr.deactivateSystem = function() end
  broadcasts = {}
  g_server = { broadcastEvent = function(_s, ev) broadcasts[#broadcasts + 1] = ev end }
  -- every old fallback alive: the manager says farm 1 is the local farm, and so does the mission
  g_cropStressManager = { irrigationManager = irr, getLocalFarmId = function() return 1 end }
  g_currentMission.player = { farmId = 1 }
  g_currentMission.placeableSystem = {
    placeables = {
      { id = 10, getOwnerFarmId = function() return 1 end },
      { id = 11, getOwnerFarmId = function() return 2 end },
    },
  }
  return irr
end

--- The sender as the engine knows it. `farm` is what FSBaseMission:getFarmId(connection) answers
--- on the server (FSBaseMission.lua:1069): the player's farm id, 0 for a spectator, nil when the
--- connection has no player. The connection's own player lookup (the old first step) answers the
--- same player, so only the old fallbacks can turn a 0 into farm 1.
local function sender(farm)
  -- the engine answers for a connection; with none and no local player it answers nil
  g_currentMission.getFarmId = function(_m, c) if c == nil then return nil end return farm end
  g_currentMission.getPlayerByConnection = function(_m, _c)
    if farm == nil then return nil end
    return { farmId = farm }
  end
end

local AUTO_MANUAL = CropStressPivotRemoteEvent.ACTION.AUTO_MANUAL_TOGGLE
local AUTO_START  = CropStressPivotRemoteEvent.ACTION.AUTO_START

local function pivot(sysId, action) CropStressPivotRemoteEvent.new(sysId, action):run(remoteConn()) end
local function schedule(sysId, manual, s, e)
  CropStressScheduleSyncEvent.new(sysId, manual, s, e, {}):run(remoteConn())
end

-- ── A. the owner and a real other farm: as before ─────────
do
  local irr = fixture(); sender(1)
  pivot(10, AUTO_MANUAL)
  T.eq("A1 farm 1 switches its own pivot to manual", irr.systems[10].manualMode, true)
  irr = fixture(); sender(1)
  pivot(10, AUTO_START)
  T.eq("A2 farm 1 starts its own pivot", #activations, 1)
  irr = fixture(); sender(2)
  pivot(10, AUTO_MANUAL)
  T.eq("A3 farm 2 cannot switch farm 1's pivot", irr.systems[10].manualMode, false)
  pivot(11, AUTO_MANUAL)
  T.eq("A4 but its own it can", irr.systems[11].manualMode, true)
  irr = fixture(); sender(1)
  schedule(10, true, 4, 22)
  T.eq("A5 farm 1 rewrites its own schedule: manual", irr.systems[10].manualMode, true)
  T.eq("A6 start hour", irr.systems[10].schedule.startHour, 4)
  T.eq("A7 end hour", irr.systems[10].schedule.endHour, 22)
  T.eq("A8 and the change is broadcast once", #broadcasts, 1)
  irr = fixture(); sender(2)
  schedule(10, true, 4, 22)
  T.eq("A9 farm 2 cannot rewrite farm 1's schedule", irr.systems[10].schedule.startHour, 6)
  T.eq("A10 and nothing is broadcast", #broadcasts, 0)
end

-- ── B. a spectator farm player is nobody ──────────────────
do
  local irr = fixture(); sender(0)
  pivot(10, AUTO_MANUAL)
  T.eq("B1 a spectator cannot switch farm 1's pivot to manual", irr.systems[10].manualMode, false)
  pivot(10, AUTO_START)
  T.eq("B2 a spectator cannot start farm 1's pivot", #activations, 0)
  pivot(10, AUTO_STOP or CropStressPivotRemoteEvent.ACTION.AUTO_STOP)
  T.eq("B3 nor stop it (no state change)", irr.systems[10].manualMode, false)
  -- the witness: the owner on the same fixture does apply
  sender(1)
  pivot(10, AUTO_MANUAL)
  T.eq("B4 witness: the owner on the same fixture applies", irr.systems[10].manualMode, true)

  irr = fixture(); sender(0)
  schedule(10, true, 0, 23)
  T.eq("B5 a spectator cannot rewrite farm 1's schedule: manual stays off", irr.systems[10].manualMode, false)
  T.eq("B6 the start hour stays", irr.systems[10].schedule.startHour, 6)
  T.eq("B7 the end hour stays", irr.systems[10].schedule.endHour, 10)
  T.eq("B8 nothing is broadcast", #broadcasts, 0)
  sender(1)
  schedule(10, true, 4, 22)
  T.eq("B9 witness: the owner on the same fixture applies", irr.systems[10].schedule.startHour, 4)
end

-- ── B2. a row with no placeable: the sender guard is all there is ──
do
  local irr = fixture(); sender(0)
  pivot(12, AUTO_MANUAL)
  T.eq("B10 a spectator cannot switch a row that has no placeable", irr.systems[12].manualMode, false)
  pivot(12, AUTO_START)
  T.eq("B11 nor start it", #activations, 0)
  sender(nil)
  pivot(12, AUTO_MANUAL)
  T.eq("B12 a connection with no player cannot switch it either", irr.systems[12].manualMode, false)
  sender(1)
  pivot(12, AUTO_MANUAL)
  T.eq("B13 witness: the owner on the same fixture applies", irr.systems[12].manualMode, true)
end

-- ── C. a sender with no player is nobody ──────────────────
do
  local irr = fixture(); sender(nil)
  pivot(10, AUTO_MANUAL)
  T.eq("C1 a connection with no player cannot switch a pivot", irr.systems[10].manualMode, false)
  pivot(10, AUTO_START)
  T.eq("C2 nor start one", #activations, 0)
  schedule(10, true, 0, 23)
  T.eq("C3 nor rewrite a schedule", irr.systems[10].schedule.startHour, 6)
  T.eq("C4 and nothing is broadcast", #broadcasts, 0)
end

-- ── D. the engine's answer is the only source ─────────────
do
  -- the connection's player lookup says farm 1, the engine says farm 2: the engine wins
  local irr = fixture()
  g_currentMission.getFarmId = function() return 2 end
  g_currentMission.getPlayerByConnection = function() return { farmId = 1 } end
  pivot(10, AUTO_MANUAL)
  T.eq("D1 the player lookup is not consulted: engine farm 2 is refused on farm 1's pivot", irr.systems[10].manualMode, false)
  schedule(10, true, 4, 22)
  T.eq("D2 nor on its schedule", irr.systems[10].schedule.startHour, 6)

  -- the engine says farm 1, the lookup says farm 2: the engine wins the other way
  irr = fixture()
  g_currentMission.getFarmId = function() return 1 end
  g_currentMission.getPlayerByConnection = function() return { farmId = 2 } end
  pivot(10, AUTO_MANUAL)
  T.eq("D3 engine farm 1 is accepted whatever the lookup says", irr.systems[10].manualMode, true)

  -- no engine function at all: refused, never a fallback
  irr = fixture()
  g_currentMission.getFarmId = nil
  g_currentMission.getPlayerByConnection = function() return { farmId = 1 } end
  pivot(10, AUTO_MANUAL)
  T.eq("D4 with no getFarmId the event does not fall back to the player lookup", irr.systems[10].manualMode, false)
  schedule(10, true, 4, 22)
  T.eq("D5 nor for the schedule", irr.systems[10].schedule.startHour, 6)

  -- the manager's local farm and the mission's player are not sources
  irr = fixture()
  g_currentMission.getFarmId = function() return nil end
  g_currentMission.getPlayerByConnection = nil
  g_cropStressManager.getLocalFarmId = function() return 1 end
  g_currentMission.player = { farmId = 1 }
  pivot(10, AUTO_MANUAL)
  T.eq("D6 neither the manager's local farm nor the mission's player is a source", irr.systems[10].manualMode, false)
end

-- ── E. the host's own call (no connection) ────────────────
do
  local irr = fixture()
  g_currentMission.getFarmId = function(_m, c) if c == nil then return 1 end return nil end
  g_currentMission.getPlayerByConnection = nil
  CropStressPivotRemoteEvent.new(10, AUTO_MANUAL):run(nil)
  T.eq("E1 the host's own call resolves through the engine's host branch", irr.systems[10].manualMode, true)
  CropStressScheduleSyncEvent.new(10, true, 4, 22, {}):run(nil)
  T.eq("E2 and so does its schedule", irr.systems[10].schedule.startHour, 4)
end
