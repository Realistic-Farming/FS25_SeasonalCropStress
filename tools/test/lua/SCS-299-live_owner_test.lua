-- SCS-299-live_owner_test.lua
-- #299: each irrigation system stores `ownerFarmId` once, when it is registered. The schedule
-- event and the rain key command compared the sender with that stored value, so after a pivot
-- changed hands with its land the old owner kept control of its schedule and its rain key (until
-- the next load or the next owner sync) and the new owner was refused, while the bill went to the
-- new owner. The pivot event had the same gap for a row with no placeable behind it: there was no
-- owner compare at all, so any farm could switch it.
--
-- The rule now: the owner is read NOW, through IrrigationManager.liveOwnerOf, the helper Irrigate
-- Now, the hourly plan and the billing already use: the placeable's owner, the stored id only when
-- no placeable is attached, and farm 0 or "nobody" (15) counts as no owner. All three events use it.
--
-- THE ENTRY POINT is the events' run body on the server, with a connection. The sender is the
-- engine's answer (#298). Every refusal row has a witness on the same fixture.
--
-- Control: against origin/development 5e8fdcb the land-sale rows, the no-owner rows and the
-- no-placeable pivot row must FAIL and the rest PASS; after the fix all pass.
--!load: src/WaterBalance.lua, src/IrrigationManager.lua, src/events/CropStressPivotRemoteEvent.lua, src/events/CropStressScheduleSyncEvent.lua, src/events/CropStressRainKeyCommandEvent.lua, src/events/CropStressRainKeyResultEvent.lua

local NOBODY = 15

local function remoteConn()
  local c = { sent = {} }
  c.getIsServer = function(_self) return false end
  c.sendEvent = function(self, ev) self.sent[#self.sent + 1] = ev end
  return c
end

local broadcasts, activations

--- stored: the id kept from registration; live: what the placeable answers now (nil: no placeable)
local function fixture(stored, live)
  local irr = IrrigationManager.new({ settings = { enabled = true } })
  irr.manager = { settings = { enabled = true } }
  local placeable = nil
  if live ~= "none" then
    placeable = { id = 10, getOwnerFarmId = function() return live end }
  end
  irr.systems = {
    [10] = { id = 10, ownerFarmId = stored, type = "pivot", manualMode = false, isActive = true,
             coveredFields = { 5 }, flowRatePerHour = 0.018, pressureMultiplier = 1.0,
             activeGameHoursSinceSettle = 0, placeable = placeable,
             schedule = { startHour = 6, endHour = 10, activeDays = {} } },
  }
  irr.applyScheduleNow = function() end
  activations = {}
  irr.activateSystem = function(_s, id) activations[#activations + 1] = id end
  irr.deactivateSystem = function() end
  broadcasts = {}
  g_server = { broadcastEvent = function(_s, ev) broadcasts[#broadcasts + 1] = ev end }
  g_cropStressManager = { irrigationManager = irr, getLocalFarmId = function() return 1 end }
  g_currentMission.player = nil
  g_currentMission.placeableSystem = { placeables = placeable ~= nil and { placeable } or {} }
  return irr
end

--- the engine's answer for a connection (#298); nil with no connection
local function sender(farm)
  g_currentMission.getFarmId = function(_m, c) if c == nil then return nil end return farm end
  g_currentMission.getPlayerByConnection = nil
end

local AUTO_MANUAL = CropStressPivotRemoteEvent.ACTION.AUTO_MANUAL_TOGGLE

local function schedule(sysId) CropStressScheduleSyncEvent.new(sysId, true, 4, 22, {}):run(remoteConn()) end
local function pivot(sysId, action) CropStressPivotRemoteEvent.new(sysId, action):run(remoteConn()) end
local function rainKey(sysId)
  local conn = remoteConn()
  CropStressRainKeyCommandEvent.new(sysId, "FIT", nil, 0):run(conn)
  local ev = conn.sent[1]
  return ev ~= nil and ev.resultCode or "NO REPLY"
end

-- ── A. the schedule follows the live owner ────────────────
do
  -- the pivot's land was sold: stored owner 1, live owner 2
  local irr = fixture(1, 2); sender(2)
  schedule(10)
  T.eq("A1 the new owner rewrites the schedule", irr.systems[10].schedule.startHour, 4)
  T.eq("A2 and it is broadcast", #broadcasts, 1)
  irr = fixture(1, 2); sender(1)
  schedule(10)
  T.eq("A3 the old owner no longer can", irr.systems[10].schedule.startHour, 6)
  T.eq("A4 and nothing is broadcast", #broadcasts, 0)
  -- unchanged hands: the owner still can, another farm still cannot
  irr = fixture(1, 1); sender(1)
  schedule(10)
  T.eq("A5 an unchanged owner still can", irr.systems[10].schedule.startHour, 4)
  irr = fixture(1, 1); sender(2)
  schedule(10)
  T.eq("A6 another farm still cannot", irr.systems[10].schedule.startHour, 6)
  -- the stored id is only a fallback when no placeable is attached
  irr = fixture(1, "none"); sender(1)
  schedule(10)
  T.eq("A7 with no placeable the stored owner is used", irr.systems[10].schedule.startHour, 4)
  irr = fixture(1, "none"); sender(2)
  schedule(10)
  T.eq("A8 and another farm is refused", irr.systems[10].schedule.startHour, 6)
  -- an owner that is nobody or the spectator farm is no owner
  for _, live in ipairs({ NOBODY, 0 }) do
    irr = fixture(1, live); sender(1)
    schedule(10)
    T.eq("A9 a live owner of " .. live .. " is no owner: the stored farm cannot rewrite", irr.systems[10].schedule.startHour, 6)
  end
end

-- ── B. the rain key follows the live owner ────────────────
do
  local irr = fixture(1, 2); sender(2)
  T.eq("B1 the new owner fits the rain key", rainKey(10), "OK")
  T.eq("B2 and it is fitted", irr.systems[10].rainKeyFitted, true)
  irr = fixture(1, 2); sender(1)
  T.eq("B3 the old owner is refused", rainKey(10), "NOT_AUTHORIZED")
  T.ok("B4 and nothing is fitted", irr.systems[10].rainKeyFitted ~= true)
  irr = fixture(1, 1); sender(1)
  T.eq("B5 an unchanged owner still can", rainKey(10), "OK")
  irr = fixture(1, 1); sender(2)
  T.eq("B6 another farm still cannot", rainKey(10), "NOT_AUTHORIZED")
  irr = fixture(1, "none"); sender(1)
  T.eq("B7 with no placeable the stored owner is used", rainKey(10), "OK")
  irr = fixture(1, "none"); sender(2)
  T.eq("B8 and another farm is refused", rainKey(10), "NOT_AUTHORIZED")
  for _, live in ipairs({ NOBODY, 0 }) do
    irr = fixture(1, live); sender(1)
    T.eq("B9 a live owner of " .. live .. " is no owner: the stored farm is refused", rainKey(10), "NOT_AUTHORIZED")
  end
end

-- ── C. the pivot event: a row with no placeable has an owner compare too ──
do
  local irr = fixture(1, "none"); sender(1)
  pivot(10, AUTO_MANUAL)
  T.eq("C1 with no placeable the stored owner can switch the row", irr.systems[10].manualMode, true)
  irr = fixture(1, "none"); sender(2)
  pivot(10, AUTO_MANUAL)
  T.eq("C2 another farm cannot", irr.systems[10].manualMode, false)
  pivot(10, CropStressPivotRemoteEvent.ACTION.AUTO_START)
  T.eq("C3 nor start it", #activations, 0)
  -- with a placeable the live owner decides, as before
  irr = fixture(1, 2); sender(2)
  pivot(10, AUTO_MANUAL)
  T.eq("C4 after a sale the new owner can switch the row", irr.systems[10].manualMode, true)
  irr = fixture(1, 2); sender(1)
  pivot(10, AUTO_MANUAL)
  T.eq("C5 and the old owner cannot", irr.systems[10].manualMode, false)
  for _, live in ipairs({ NOBODY, 0 }) do
    irr = fixture(1, live); sender(1)
    pivot(10, AUTO_MANUAL)
    T.eq("C6 a live owner of " .. live .. " is no owner: nobody switches the row", irr.systems[10].manualMode, false)
  end
  -- a no placeable row whose stored owner is not a real farm is nobody's
  irr = fixture(0, "none"); sender(1)
  pivot(10, AUTO_MANUAL)
  T.eq("C7 a stored owner of 0 with no placeable is no owner", irr.systems[10].manualMode, false)
end
