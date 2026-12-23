--!load: src/WaterBalance.lua, src/IrrigationManager.lua, src/events/CropStressScheduleSyncEvent.lua, src/gui/CsDialogLoader.lua, gui/IrrigationScheduleDialog.lua, src/CropStressManager.lua
-- #299, second item: on a listen server the Irrigation Schedule dialog changed the server's live
-- schedule row directly when the hour and day buttons were pressed (the ownership check of Save came
-- after the change and did not undo it), and the key opened the first system of ANY farm. So the
-- hosting player could change another farm's hours and days. Now the dialog edits a copy, only Save
-- sends it (through the schedule event, which checks the sender), and only the local farm's systems open.
--
-- The bar goes through the real entries: CropStressManager:onOpenIrrigationDialog (the key and the
-- cross-mod entry), the dialog's button handlers, onSaveSchedule, onClose, and the real
-- CropStressScheduleSyncEvent run on a "server". Only the engine side is faked: the mission, the
-- connections, CsDialogLoader.show (the dialog is not drawn) and the dialog's GUI elements.
-- Not covered: the drawn dialog, a real second machine.

local function remoteConn()
  local c = { sent = {} }
  c.getIsServer = function(_self) return false end
  c.sendEvent = function(self, ev) self.sent[#self.sent + 1] = ev end
  return c
end

local function group(name, fn)
  local ok, err = pcall(fn)
  if not ok then T.ok(name .. " [group crashed: " .. tostring(err) .. "]", false) end
end

local broadcasts, shown, warnings

-- Systems of farm 1 (10 and 12) and of farm 2 (11); the table is built in an order that is NOT the id order.
local function fixture(localFarm)
  local irr = IrrigationManager.new({ settings = { enabled = true } })
  irr.manager = { settings = { enabled = true } }
  local function sys(id, farm)
    return { id = id, ownerFarmId = farm, type = "pivot", manualMode = false, coveredFields = { id },
             flowRatePerHour = 0.018, pressureMultiplier = 1.0,
             placeable = { getOwnerFarmId = function() return farm end },
             schedule = { startHour = 6, endHour = 10, activeDays = { true, true, true, true, true, false, false } } }
  end
  irr.systems = {}
  irr.systems[12] = sys(12, 1)
  irr.systems[11] = sys(11, 2)
  irr.systems[10] = sys(10, 1)
  irr.applyScheduleNow = function() end
  broadcasts, shown, warnings = {}, {}, {}
  g_server = { broadcastEvent = function(_s, ev) broadcasts[#broadcasts + 1] = ev end }
  local mgr = setmetatable({ irrigationManager = irr, getLocalFarmId = function() return localFarm end },
                           { __index = CropStressManager })
  g_cropStressManager = mgr
  CsDialogLoader.show = function(name, method, arg) shown[#shown + 1] = { name = name, method = method, arg = arg } return true end
  g_currentMission.showBlinkingWarning = function(_m, msg) warnings[#warnings + 1] = msg end
  return irr, mgr
end

local function senderIs(farm)
  g_currentMission.getFarmId = function(_m, c) if c == nil then return nil end return farm end
  g_currentMission.getPlayerByConnection = function(_m, _c) if farm == nil then return nil end return { farmId = farm } end
end

local function newDialog(systemId)
  local dlg = setmetatable({ systemId = nil, draft = nil, daySelected = { false, false, false, false, false, false, false } },
                           { __index = IrrigationScheduleDialog })
  dlg.close = function(self) self.closed = true end
  dlg.updatePerformance = function() end
  dlg.updateCoveredFields = function() end
  dlg:setSystemId(systemId)
  return dlg
end

-- (a) the key and the cross-mod entry open only the local farm's systems
group("(a)", function()
  local _, mgr = fixture(1)
  mgr:onOpenIrrigationDialog()
  T.eq("a1 the key opens a system of the local farm", #shown, 1)
  T.eq("a2 the lowest id of that farm (not whichever pairs meets first)", shown[1] and shown[1].arg, 10)
  T.eq("a3 through the schedule dialog", shown[1] and shown[1].name, "IrrigationScheduleDialog")

  _, mgr = fixture(2)
  mgr:onOpenIrrigationDialog()
  T.eq("a4 farm 2's key opens farm 2's system", shown[1] and shown[1].arg, 11)

  _, mgr = fixture(1)
  mgr:onOpenIrrigationDialog(11)
  T.eq("a5 an id of another farm's system opens nothing", #shown, 0)
  T.eq("a6 and says so", #warnings, 1)

  _, mgr = fixture(1)
  mgr:onOpenIrrigationDialog(12)
  T.eq("a7 an id of the local farm's own system opens it", shown[1] and shown[1].arg, 12)

  _, mgr = fixture(1)
  mgr:onOpenIrrigationDialog(99)
  T.eq("a8 an unknown id falls back to the local farm's first system", shown[1] and shown[1].arg, 10)

  _, mgr = fixture(nil)
  mgr:onOpenIrrigationDialog()
  T.eq("a9 a spectator (no local farm) opens nothing", #shown, 0)
  T.eq("a10 and gets the notice", #warnings, 1)

  _, mgr = fixture(3)
  mgr:onOpenIrrigationDialog()
  T.eq("a11 a farm with no system opens nothing", #shown, 0)
  T.eq("a12 and gets the notice", #warnings, 1)

  -- the owner is the live one: system 10 changed hands (its land was sold)
  local irr
  irr, mgr = fixture(1)
  irr.systems[10].placeable = { getOwnerFarmId = function() return 2 end }
  mgr:onOpenIrrigationDialog(10)
  T.eq("a13 a pivot that now belongs to farm 2 is not farm 1's, whatever it was registered with", #shown, 0)
  irr, mgr = fixture(2)
  irr.systems[10].placeable = { getOwnerFarmId = function() return 2 end }
  mgr:onOpenIrrigationDialog(10)
  T.eq("a14 and it is farm 2's now", shown[1] and shown[1].arg, 10)
end)

-- (b) the buttons edit a copy
group("(b)", function()
  local irr = fixture(1)
  local sys = irr.systems[10]
  local dlg = newDialog(10)
  dlg:populateDisplay()
  T.ok("b1 the dialog holds a draft", dlg.draft ~= nil)
  T.ok("b2 which is a copy, not the live row", dlg.draft ~= sys.schedule and dlg.draft.activeDays ~= sys.schedule.activeDays)
  T.eq("b3 with the live hours", dlg.draft.startHour .. "-" .. dlg.draft.endHour, "6-10")

  dlg:onDayToggle6()
  T.eq("b4 a day press changes the draft", dlg.draft.activeDays[6], true)
  T.eq("b5 and not the live row", sys.schedule.activeDays[6], false)
  dlg:onDayToggle6()
  T.eq("b6 pressing again undoes it in the draft", dlg.draft.activeDays[6], false)

  dlg:onStartHourPlus()
  T.eq("b7 an hour press changes the draft", dlg.draft.startHour, 7)
  T.eq("b8 and not the live row", sys.schedule.startHour, 6)
  dlg:onEndHourMinus()
  T.eq("b9 the end hour likewise", dlg.draft.endHour .. "/" .. sys.schedule.endHour, "9/10")
  dlg:onStartHourMinus(); dlg:onStartHourMinus()
  T.eq("b10 start hour goes down in the draft", dlg.draft.startHour, 5)
  dlg:onEndHourPlus()
  T.eq("b11 end hour goes up in the draft", dlg.draft.endHour, 10)
  T.eq("b12 the live row never moved", sys.schedule.startHour .. "-" .. sys.schedule.endHour, "6-10")

  -- the zero-length guard and the wrap, on the draft
  dlg.draft.startHour, dlg.draft.endHour = 9, 10
  dlg:onStartHourPlus()
  T.eq("b13 the start cannot reach the end hour", dlg.draft.startHour, 9)
  dlg.draft.startHour, dlg.draft.endHour = 23, 5
  dlg:onStartHourPlus()
  T.eq("b14 the hours wrap at midnight", dlg.draft.startHour, 0)

  -- closing without Save drops the draft; opening again shows the live row
  dlg:onDayToggle1()
  pcall(IrrigationScheduleDialog.onClose, dlg)
  T.eq("b15 closing drops the unsaved draft", dlg.draft, nil)
  T.eq("b16 the live row is untouched", sys.schedule.activeDays[1] and sys.schedule.startHour, 6)
  local again = newDialog(10); again:populateDisplay()
  T.eq("b17 a new dialog shows the live hours", again.draft.startHour .. "-" .. again.draft.endHour, "6-10")
end)

-- (c) Save sends the draft through the event, which checks the sender
group("(c)", function()
  local irr = fixture(1)
  local sys = irr.systems[10]
  local conn = remoteConn()
  g_client = { getServerConnection = function() return conn end }
  g_currentMission.showBlinkingWarning = function() end
  local dlg = newDialog(10)
  dlg:populateDisplay()
  dlg:onStartHourMinus(); dlg:onStartHourMinus()      -- 6 -> 4
  dlg:onDayToggle7()                                  -- Sunday on
  T.eq("c1 nothing is sent before Save", #conn.sent, 0)
  dlg:onSaveSchedule()
  T.eq("c2 Save sends one schedule event", #conn.sent, 1)
  local ev = conn.sent[1]
  T.eq("c3 for the dialog's system", ev and ev.systemId, 10)
  T.eq("c4 with the draft's hours", ev and (ev.startHour .. "-" .. ev.endHour), "4-10")
  T.eq("c5 and the draft's days", ev and ev.activeDays[7], true)
  T.eq("c6 the live row still has the old hours until the server applies it", sys.schedule.startHour, 6)
  T.eq("c7 Save closes the dialog", dlg.closed, true)

  senderIs(1)
  ev:run(remoteConn())
  T.eq("c8 the owner's event is applied: start", sys.schedule.startHour, 4)
  T.eq("c9 and the day", sys.schedule.activeDays[7], true)
  T.eq("c10 and broadcast once", #broadcasts, 1)

  -- the same draft from another farm's sender changes nothing
  local irr2 = fixture(1)
  local dlg2 = newDialog(10); dlg2:populateDisplay()
  dlg2:onStartHourPlus()
  local conn2 = remoteConn()
  g_client = { getServerConnection = function() return conn2 end }
  dlg2:onSaveSchedule()
  senderIs(2)
  conn2.sent[1]:run(remoteConn())
  T.eq("c11 a sender of another farm cannot apply it", irr2.systems[10].schedule.startHour, 6)
  T.eq("c12 and nothing is broadcast", #broadcasts, 0)
  g_client = nil
end)

-- (d) the dialog itself refuses another farm's system
group("(d)", function()
  fixture(1)
  local dlg = newDialog(11)
  dlg:populateDisplay()
  T.eq("d1 a system of another farm closes the dialog", dlg.closed, true)
  T.eq("d2 and no draft is made", dlg.draft, nil)
  dlg:onDayToggle2(); dlg:onStartHourPlus()
  T.eq("d3 the buttons then change nothing", dlg.draft, nil)
  T.eq("d4 least of all the live row", g_cropStressManager.irrigationManager.systems[11].schedule.startHour, 6)

  fixture(nil)
  local sp = newDialog(10); sp:populateDisplay()
  T.eq("d5 a spectator's dialog closes too", sp.closed, true)

  fixture(1)
  local sw = newDialog(10); sw:populateDisplay()
  T.ok("d6 the draft belongs to the system the dialog is set to", sw.draft ~= nil)
  sw:setSystemId(12)
  T.eq("d7 setting another system drops the old draft", sw.draft, nil)
end)
