-- SCS-255-own_save_file_test.lua - #255: field data survives a save without StateLedger.
--
-- FS25 1.25.1.0 calls FSCareerMissionInfo:saveToXMLFile() with no XML file, and
-- missionInfo.xmlFile is nil at load, so the careerSavegame.cropStress path wrote and
-- read nothing. The fix writes the state to the mod's own file, cropStressData.xml, in
-- the savegame folder at every save, and reads it first at load. The StateLedger path
-- is not changed: the ledger copy is still staged after the XML copy, so it still
-- applies last.
--
-- Real code under test: SaveLoadHandler (own file, career XML path, staging, restore
-- barrier), CropStressManager (save and load entry, restore barrier),
-- CropStressStateLedgerBridge (buildState and applyState not changed; its comments
-- and its 3 log lines now name cropStressData.xml, group H).
-- Stand-ins: an XMLFile mock over a fake disk (FS25 XMLFile.create / load / save /
-- delete and the typed getters), and the table StateLedger delivers.
--!load: src/WaterBalance.lua, src/integrations/OptionScalingResolver.lua, src/ReleaseGate.lua, src/maps/CropStressValueMap.lua, src/SoilMoistureSystem.lua, src/SaveLoadHandler.lua, src/CropStressManager.lua, src/integrations/CropStressStateLedgerBridge.lua

-- ── fake disk + XMLFile mock ───────────────────────────────
local DISK = {}
local function copy(t)
  local o = {}
  for k, v in pairs(t) do o[k] = v end
  return o
end
fileExists = function(p) return DISK[p] ~= nil end

local XMLObj = {}
XMLObj.__index = XMLObj
local function set(self, k, v) self.data[k] = v end
local function get(self, k) return self.data[k] end
XMLObj.setInt, XMLObj.setFloat, XMLObj.setBool, XMLObj.setString = set, set, set, set
XMLObj.getInt, XMLObj.getFloat, XMLObj.getString = get, get, get
-- FS25 getBool answers nil for a missing key (not false).
function XMLObj:getBool(k) return self.data[k] end
function XMLObj:hasProperty(k) return self.data[k] ~= nil end
function XMLObj:save()
  if XMLFile.failSave then return false end
  DISK[self.path] = copy(self.data)
  return true
end
function XMLObj:delete() self.deleted = true end

XMLFile = {
  failSave = false,
  created = {},
  create = function(_name, path, root)
    local x = setmetatable({ path = path, root = root, data = {} }, XMLObj)
    XMLFile.created[#XMLFile.created + 1] = x
    return x
  end,
  loaded = {},
  load = function(_name, path)
    if DISK[path] == nil then return nil end
    local x = setmetatable({ path = path, data = copy(DISK[path]) }, XMLObj)
    XMLFile.loaded[#XMLFile.loaded + 1] = x
    return x
  end,
}

local OWN = "sg/cropStressData.xml"
local function own(k) return (DISK[OWN] or {})[k] end
g_server = {}
g_currentMission = {
  time = 1000,
  environment = { currentHour = 2, currentMonotonicDay = 2, currentDay = 2, daysPerPeriod = 1, dayTime = 7200000 },
  missionInfo = { savegameDirectory = "sg" },
}

-- ── a manager over the real handler (ZONE soil: no native map file) ──
local function newSoil()
  local soil = SoilMoistureSystem.new({})
  soil.fieldData[1] = { fieldId = 1, moisture = 0.50, soilType = "loamy" }
  soil.fieldData[2] = { fieldId = 2, moisture = 0.50, soilType = "sandy" }
  soil.providerMode = "ZONE"
  soil.valueMap = nil
  return soil
end

local function newManager()
  local m = setmetatable({}, CropStressManager)
  m.isInitialized = true
  m.soilSystem = newSoil()
  m.stressModifier = { fieldStress = {}, getStress = function(self, fid) return self.fieldStress[fid] or 0 end }
  m.irrigationManager = {
    systems = {
      [42] = { schedule = { startHour = 6, endHour = 10, activeDays = { true, true, true, true, true, false, false } },
               isActive = false, manualMode = false },
    },
    activateSystem = function(self, id) self.systems[id].isActive = true end,
  }
  m.hudOverlay = { isVisible = false, firstRunShown = false }
  m.npcIntegration = { retained = nil, applied = {},
    getRetainedLegacyTrust = function(self) return self.retained end,
    applyLoadedState = function(self, v) self.applied[#self.applied + 1] = v end }
  m.sprayerIntegration = { calls = 0, initialize = function(self) self.calls = self.calls + 1 end }
  m.irrigatorSectorIntegration = { calls = 0, initialize = function(self) self.calls = self.calls + 1 end }
  m.saveLoad = SaveLoadHandler.new(m)
  m.saveLoad:initialize()
  local r = m:_restoreState()
  r.fieldsReady, r.mapReady, r.settingsLoaded, r.absorptionFrozen = true, true, true, true
  return m
end

-- Put a recognisable state into a manager: moisture, stress, HUD, one schedule.
local function setState(m, moisture, stress, hudVisible, startHour, manual, active, npc)
  m.soilSystem.fieldData[1].moisture = moisture
  m.irrigationManager.systems[42].isActive = active == true
  m.npcIntegration.retained = npc
  m.stressModifier.fieldStress[1] = stress
  m.hudOverlay.isVisible = hudVisible
  m.hudOverlay.firstRunShown = true
  local s = m.irrigationManager.systems[42]
  s.schedule.startHour = startHour
  s.schedule.endHour = startHour + 4
  s.manualMode = manual
  m:markMissionWaterDirty()
end

-- The ledger as delivered: a deep copy of what serialize returned (or nil).
local function deepCopy(v)
  if type(v) ~= "table" then return v end
  local o = {}
  for k, x in pairs(v) do o[k] = deepCopy(x) end
  return o
end
local function deliverLedger(block)
  CropStressStateLedgerBridge.active = block ~= nil
  CropStressStateLedgerBridge.delivered = block ~= nil
  CropStressStateLedgerBridge.pendingState = deepCopy(block)
end
local function ledgerSave(m) return deepCopy(CropStressStateLedgerBridge.buildState(m)) end

-- One save act as FS25 1.25.1.0 runs it: StateLedger's serialize (when present) and
-- SCS's save hook, which gets no XML file. Returns the ledger block (nil without).
local function saveAct(m, withLedger)
  local block = nil
  if withLedger then block = ledgerSave(m) end
  m:saveToXMLFile(nil, g_currentMission.missionInfo)
  return block
end

local function load(ledgerBlock)
  deliverLedger(ledgerBlock)
  local m = newManager()
  m:loadFromXMLFile()
  return m
end

local function state(m)
  local s = m.irrigationManager.systems[42]
  return {
    moisture = m.soilSystem.fieldData[1].moisture,
    stress = m.stressModifier.fieldStress[1],
    hud = m.hudOverlay.isVisible,
    startHour = s.schedule.startHour,
    manual = s.manualMode,
  }
end

local function expectState(prefix, m, moisture, stress, hud, startHour, manual)
  local s = state(m)
  T.near(prefix .. ".moisture", s.moisture, moisture, 1e-9)
  T.near(prefix .. ".stress", s.stress or -1, stress, 1e-9)
  T.eq(prefix .. ".hud", s.hud, hud)
  T.eq(prefix .. ".startHour", s.startHour, startHour)
  T.eq(prefix .. ".manual", s.manual, manual)
end

local function reset()
  for k in pairs(DISK) do DISK[k] = nil end
  XMLFile.failSave = false
  g_server = {}
  g_currentMission.missionInfo = { savegameDirectory = "sg" }
  deliverLedger(nil)
end

-- Each group runs on its own, so an error in one (for example on code without
-- the fix) shows as a FAIL line and the other groups still run.
local function group(name, fn)
  local ok, err = pcall(fn)
  if not ok then T.ok(name .. " [group crashed]", false, tostring(err)) end
end

-- ============================================================
-- A. Without StateLedger (the #255 bug case): the own file round trip.
-- ============================================================
group("A", function()
  reset()
  local m = newManager()
  setState(m, 0.15, 0.40, true, 3, true, true, 37)
  saveAct(m, false)
  T.ok("own.fileWritten", DISK[OWN] ~= nil)
  local made = XMLFile.created[#XMLFile.created] or {}
  T.eq("own.rootIsCropStress", made.root, "cropStress")
  T.eq("own.handleDeleted", made.deleted, true)
  T.eq("own.fieldRowUnderOwnRoot", own("cropStress.fields.field(0)#id") ~= nil, true)
  T.eq("own.generationWritten", own("cropStress#saveGeneration"), 1)
  T.eq("own.noCareerKey", own("careerSavegame.cropStress#saveGeneration"), nil)

  local m2 = load(nil)
  expectState("own.reload", m2, 0.15, 0.40, true, 3, true)
  T.eq("own.reloadPivotActive", m2.irrigationManager.systems[42].isActive, true)
  T.eq("own.reloadNpcRow", table.concat(m2.npcIntegration.applied, ","), "37")
  T.eq("own.reloadBarrierApplied", m2:isMissionWaterReady(), true)
  T.eq("own.reloadGenerationCarried", m2.saveLoad._completePair.current.generation, 1)
  T.eq("own.reloadSource", m2:_restoreState().result.source, "XML")
  local opened = XMLFile.loaded[#XMLFile.loaded] or {}
  T.eq("own.loadHandleDeleted", opened.deleted, true)
  T.near("own.reloadField2Untouched", m2.soilSystem.fieldData[2].moisture, 0.50, 1e-9)

  -- A second load call reads nothing again (the stage is read once).
  DISK[OWN]["cropStress.hud#visible"] = false
  m2:loadFromXMLFile()
  T.eq("own.loadIdempotent", m2.hudOverlay.isVisible, true)

  -- The next save from the reloaded game writes the next generation.
  setState(m2, 0.27, 0.45, false, 9, false)
  saveAct(m2, false)
  T.eq("own.nextGeneration", own("cropStress#saveGeneration"), 2)
  local m3 = load(nil)
  expectState("own.secondReload", m3, 0.27, 0.45, false, 9, false)

  -- Before the fix the load read only missionInfo.xmlFile, nil in FS25 1.25.1.0:
  -- with no own file nothing comes back (the defaults stay).
  DISK[OWN] = nil
  local m4 = load(nil)
  -- SCS-273: a loaded game with no saved water model gets the one reset to the season
  -- start (0.60 in the bench's spring), not the enumeration default 0.50.
  expectState("own.noFileDefaults", m4, 0.60, -1, false, 6, false)
end)

-- ============================================================
-- B. Server only; a failed or impossible write does not break the save hook.
-- ============================================================
group("B", function()
  reset()
  g_server = nil
  local m = newManager()
  setState(m, 0.15, 0.40, true, 3, true)
  saveAct(m, false)
  T.eq("client.noOwnFileWritten", DISK[OWN], nil)

  g_server = {}
  saveAct(m, false)
  T.ok("server.ownFileWritten", DISK[OWN] ~= nil)
  g_server = nil
  local mc = load(nil)
  expectState("client.doesNotReadOwnFile", mc, 0.50, -1, false, 6, false)
  g_server = {}

  -- No missionInfo argument: the mission's missionInfo is used.
  DISK[OWN] = nil
  m:saveToXMLFile(nil, nil)
  T.ok("server.missionInfoFallback", DISK[OWN] ~= nil)

  -- A new career in a slot folder that still holds another career's own file:
  -- missionInfo.isValid is false (the engine's new-savegame test), so the file
  -- is not read. A loaded savegame (isValid true) reads it.
  g_currentMission.missionInfo.isValid = false
  local mn = load(nil)
  expectState("newCareer.doesNotReadOldFile", mn, 0.50, -1, false, 6, false)
  T.eq("newCareer.nothingStaged", mn.saveLoad._staged.XML, nil)
  g_currentMission.missionInfo.isValid = true
  local mv = load(nil)
  expectState("loadedSave.readsOwnFile", mv, 0.15, 0.40, true, 3, true)
  g_currentMission.missionInfo.isValid = nil

  reset()
  XMLFile.failSave = true
  local mf = newManager()
  local ok = pcall(function() mf:saveToXMLFile(nil, g_currentMission.missionInfo) end)
  T.eq("saveFail.noError", ok, true)
  T.eq("saveFail.returnsFalse", mf.saveLoad:saveOwnFile("sg"), false)
  T.eq("saveFail.noFile", DISK[OWN], nil)
  XMLFile.failSave = false
  T.eq("noDir.returnsFalse", mf.saveLoad:saveOwnFile(nil), false)
  local okNoDir = pcall(function() mf:saveToXMLFile(nil, {}) end)
  T.eq("noDir.noError", okNoDir, true)
end)

-- ============================================================
-- C. The own file first; the career XML path stays for an engine that passes one.
-- ============================================================
group("C", function()
  reset()
  local m = newManager()
  setState(m, 0.22, 0.10, true, 4, false)
  local career = {}
  m:saveToXMLFile(career, g_currentMission.missionInfo)
  T.eq("career.stillWrittenWhenPassed", career["careerSavegame.cropStress#saveGeneration"], 1)
  T.ok("career.ownAlsoWritten", DISK[OWN] ~= nil)

  -- Only a career XML (no own file): read through missionInfo.xmlFile, as before.
  DISK[OWN] = nil
  g_currentMission.missionInfo.xmlFile = career
  local mc = load(nil)
  expectState("career.fallbackRead", mc, 0.22, 0.10, true, 4, false)

  -- Both: the own file is read, the career copy is not.
  setState(m, 0.33, 0.20, false, 7, true)
  saveAct(m, false)
  local mo = load(nil)
  expectState("career.ownFileFirst", mo, 0.33, 0.20, false, 7, true)

  -- An own file the engine cannot open: the career path is tried.
  local realLoad = XMLFile.load
  XMLFile.load = function() return nil end
  local mu = load(nil)
  expectState("career.unreadableOwnFileFallsBack", mu, 0.22, 0.10, true, 4, false)
  -- An own file that breaks while it is read: the career path is tried.
  XMLFile.load = function(_n, path)
    local x = realLoad(_n, path)
    if x ~= nil then x.getInt = function() error("broken own file") end end
    return x
  end
  local mb = load(nil)
  expectState("career.brokenOwnFileFallsBack", mb, 0.22, 0.10, true, 4, false)
  XMLFile.load = realLoad
  g_currentMission.missionInfo.xmlFile = nil
end)

-- ============================================================
-- D. With StateLedger: both copies of one save act. The ledger path is unchanged:
--    the ledger copy is staged after the own file, so it still applies last.
-- ============================================================
group("D", function()
  reset()
  local m = newManager()
  setState(m, 0.18, 0.30, true, 5, true)
  local block = saveAct(m, true)
  T.ok("ledger.ownFileAlsoWritten", DISK[OWN] ~= nil)
  T.eq("ledger.sameGeneration", block.state.saveGeneration, own("cropStress#saveGeneration"))

  local m2 = load(block)
  expectState("ledger.reload", m2, 0.18, 0.30, true, 5, true)
  T.eq("ledger.bothStaged", m2.saveLoad._staged.XML ~= nil and m2.saveLoad._staged.LEDGER ~= nil, true)
  -- One generation, one digest in both copies: no conflict, the generation restores.
  local res = m2:_restoreState().result
  T.eq("ledger.noConflict", res.mode ~= "NONE" and res.generation == 1, true)
  T.eq("ledger.ledgerSuppliesFieldRows", res.source, "LEDGER")

  -- The ledger keeps its priority: an own copy with a different HUD flag and
  -- schedule does not override the ledger's.
  DISK[OWN]["cropStress.hud#visible"] = false
  DISK[OWN]["cropStress.irrigation.system(0)#startHour"] = 11
  local m3 = load(block)
  T.eq("ledger.ledgerHudWins", m3.hudOverlay.isVisible, true)
  T.eq("ledger.ledgerScheduleWins", m3.irrigationManager.systems[42].schedule.startHour, 5)

  -- A save made with the ledger before this fix has no own file: the ledger
  -- alone restores, as before.
  DISK[OWN] = nil
  local m4 = load(block)
  expectState("ledger.oldSaveLedgerOnly", m4, 0.18, 0.30, true, 5, true)
  T.eq("ledger.oldSaveOnlyLedgerStaged", m4.saveLoad._staged.XML, nil)
end)

-- ============================================================
-- E. Add, remove, add back StateLedger. FS25 keeps only the files written in a
--    save (in-game probe, FS25 1.25.1.0 macOS), so a save without the ledger
--    removes its master file and the ledger has no block when it comes back.
-- ============================================================
group("E", function()
  reset()
  -- Session 1: ledger present.
  local s1 = load(nil)
  setState(s1, 0.20, 0.25, true, 5, false)
  local master = saveAct(s1, true)
  T.ok("addRemove.s1MasterWritten", master ~= nil)
  -- Session 2: ledger removed. The own file carries the data.
  local s2 = load(nil)
  expectState("addRemove.s2LoadsOwnFile", s2, 0.20, 0.25, true, 5, false)
  setState(s2, 0.10, 0.50, false, 8, true)
  saveAct(s2, false)
  master = nil
  -- Session 3: ledger added back; it has no block yet.
  local s3 = load(master)
  expectState("addRemove.s3AddBack", s3, 0.10, 0.50, false, 8, true)
  setState(s3, 0.05, 0.60, true, 9, true)
  master = saveAct(s3, true)
  -- Session 4: ledger stays; both copies from one act.
  local s4 = load(master)
  expectState("addRemove.s4BothCopies", s4, 0.05, 0.60, true, 9, true)
end)

-- ============================================================
-- F. The ledger path as it is, when the ledger copy is OLDER than the own file.
--    In game this needs a master file that survives a save without StateLedger,
--    which FS25 1.25.1.0 did not do. Pinned here as the behaviour this PR keeps
--    (the PR asks the maintainers about it): the field water follows the higher
--    save generation, the HUD and the schedules follow the ledger, which applies
--    last.
-- ============================================================
group("F", function()
  reset()
  local m = newManager()
  setState(m, 0.30, 0.10, false, 5, false)
  local oldBlock = saveAct(m, true)                    -- generation 1, both copies
  setState(m, 0.12, 0.55, true, 8, true)
  saveAct(m, false)                                    -- generation 2, own file only
  local m2 = load(oldBlock)
  local res = m2:_restoreState().result
  T.eq("olderLedger.waterFromHigherGeneration", res.generation, 2)
  T.eq("olderLedger.fieldRowsFromOwnFile", res.source, "XML")
  T.near("olderLedger.moisture", m2.soilSystem.fieldData[1].moisture, 0.12, 1e-9)
  T.near("olderLedger.stress", m2.stressModifier.fieldStress[1], 0.55, 1e-9)
  T.eq("olderLedger.hudFromLedger", m2.hudOverlay.isVisible, false)
  T.eq("olderLedger.scheduleFromLedger", m2.irrigationManager.systems[42].schedule.startHour, 5)
end)

-- ============================================================
-- G. Map (TRUTH) mode, the SCS hook first and its first native write does not
--    count (modelled as a false receipt; in the game, an image reported saved
--    but not on disk): the cut stays dirty, the ledger's serialize cuts again
--    and commits. The ledger copy has the higher generation, so the selection
--    takes it.
-- ============================================================
group("G", function()
  reset()
  local m = newManager()
  local soil = m.soilSystem
  soil.providerMode = "TRUTH"
  soil.valueMap = { available = true, resolution = 1024, loadedFromSave = true,
    getGrainMetres = function() return 2 end,
    loadNativeFile = function() return true, true end,
    delete = function(self) self.available = false end }
  local answers = { false, true }
  soil.saveNativeMap = function(self, dir, filename)
    return table.remove(answers, 1) ~= false
  end
  -- The written slot image is on disk (the cut checks it with fileExists).
  local realExists = fileExists
  fileExists = function(p) return p:find("csMoistureMap", 1, true) ~= nil or realExists(p) end
  setState(m, 0.19, 0.42, true, 6, true)
  m:saveToXMLFile(nil, g_currentMission.missionInfo)     -- SCS hook first: cut fails
  local block = ledgerSave(m)                            -- ledger serialize: cut commits
  T.eq("mapFail.ownGeneration", own("cropStress#saveGeneration"), 0)
  T.eq("mapFail.ledgerGeneration", block.state.saveGeneration, 1)
  fileExists = realExists
  local m2 = load(block)
  local res = m2:_restoreState().result
  T.eq("mapFail.ledgerGenerationSelected", res.generation, 1)
  T.eq("mapFail.ledgerRows", res.source, "LEDGER")
  T.near("mapFail.stress", m2.stressModifier.fieldStress[1], 0.42, 1e-9)
  T.eq("mapFail.schedule", m2.irrigationManager.systems[42].schedule.startHour, 6)
end)

-- ============================================================
-- H. The StateLedger bridge log lines name the file that the data goes to,
--    cropStressData.xml, and not careerSavegame.xml: StateLedger absent,
--    registered, and refused.
-- ============================================================
group("H", function()
  reset()
  local m = newManager()
  local lines = {}
  local realPrint, realLedger = print, g_currentMission.stateLedger
  print = function(s) lines[#lines + 1] = tostring(s) end
  local ok, err = pcall(function()
    g_currentMission.stateLedger = nil
    CropStressStateLedgerBridge.register(m)
    g_currentMission.stateLedger = { registerModule = function() return true end }
    CropStressStateLedgerBridge.register(m)
    g_currentMission.stateLedger = { registerModule = function() return false end }
    CropStressStateLedgerBridge.register(m)
  end)
  print, g_currentMission.stateLedger = realPrint, realLedger
  deliverLedger(nil)
  T.ok("bridgeLog.noError", ok == true, tostring(err))
  T.eq("bridgeLog.threeLines", #lines, 3)
  for i, want in ipairs({ "not detected", "Registered with StateLedger", "refused" }) do
    local s = lines[i] or ""
    T.eq("bridgeLog." .. i .. ".path", s:find(want, 1, true) ~= nil, true)
    T.eq("bridgeLog." .. i .. ".ownFile", s:find("cropStressData.xml", 1, true) ~= nil, true)
    T.eq("bridgeLog." .. i .. ".noCareerXml", s:find("careerSavegame", 1, true), nil)
  end
end)

T.summary()
