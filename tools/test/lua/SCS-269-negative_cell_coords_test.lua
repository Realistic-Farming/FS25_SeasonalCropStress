-- SCS-269-negative_cell_coords_test.lua - saved moisture cells with negative coordinates (#269).
--
-- The map origin is its centre and worldToCell floors world / cellSize, so a cell
-- whose world x or z is below 0 has a negative coordinate, and packCells writes it
-- with its sign ("12,-87:2710"). unpackCells matched only "^(%d+),(%d+):(%d+)$", so
-- a load dropped those cells. The next save then wrote the field without them. On a
-- field where the relief pass makes cells, the load after that reset the field to
-- the start value: the relief pass seeds cells at the start value before the
-- restore, and the ZONE settle in restoreMissionWater sets the scalar to the mean of
-- those seeds when the save brings no cells.
--
-- Real code under test: SoilMoistureSystem.packCells / unpackCells, the StateLedger
-- table path (buildStateTable / applyStateTable through CropStressStateLedgerBridge)
-- and the career XML path (SaveLoadHandler saveToXMLFile / loadFromXMLFile), with
-- the restore barrier in CropStressManager (ZONE soil, no map).
-- Stand-ins: a deep copy for the StateLedger master file, an XMLFile mock for the
-- career XML, and seedRelief below for the relief pass (CropStressManager.lua
-- fieldReady runs materialiseRelief before it marks the restore's fieldsReady, so on
-- a real load the seeds are in place before the cells unpack).
--!load: src/WaterBalance.lua, src/integrations/OptionScalingResolver.lua, src/ReleaseGate.lua, src/maps/CropStressValueMap.lua, src/SoilMoistureSystem.lua, src/SaveLoadHandler.lua, src/CropStressManager.lua, src/integrations/CropStressStateLedgerBridge.lua

local function deepCopy(t)
  if type(t) ~= "table" then return t end
  local o = {}
  for k, v in pairs(t) do o[k] = deepCopy(v) end
  return o
end

-- Career XML mock: one flat key table per file, object API as FS25 XMLFile.
local XMLObj = {}
XMLObj.__index = XMLObj
local function set(self, k, v) self.data[k] = v end
local function get(self, k) return self.data[k] end
XMLObj.setInt, XMLObj.setFloat, XMLObj.setBool, XMLObj.setString = set, set, set, set
XMLObj.getInt, XMLObj.getFloat, XMLObj.getString = get, get, get
function XMLObj:getBool(k) return self.data[k] end
function XMLObj:hasProperty(k) return self.data[k] ~= nil end
local function newXML(data) return setmetatable({ data = data or {} }, XMLObj) end

g_server = {}
g_currentMission = {
  time = 1000,
  environment = { currentHour = 2, currentMonotonicDay = 2, currentDay = 2, daysPerPeriod = 1, dayTime = 7200000 },
  missionInfo = { savegameDirectory = "sg" },
}

-- Cells as a sorted "cx,cz=moisture" list, so two stores compare as strings.
local function cellList(d)
  local out = {}
  for cx, row in pairs(d.cells or {}) do
    for cz, cell in pairs(row) do
      out[#out + 1] = string.format("%d,%d=%.4f", cx, cz, cell.moisture)
    end
  end
  table.sort(out)
  return table.concat(out, " ")
end

local function newSoil()
  local soil = SoilMoistureSystem.new({})
  soil.fieldData[12] = { fieldId = 12, moisture = 0.50, soilType = "sandy" }
  soil.fieldData[13] = { fieldId = 13, moisture = 0.50, soilType = "loamy" }
  soil.providerMode = "ZONE"
  soil.valueMap = nil
  return soil
end

local function newManager()
  local m = setmetatable({}, CropStressManager)
  m.isInitialized = true
  m.soilSystem = newSoil()
  m.stressModifier = { fieldStress = {}, getStress = function(self, fid) return self.fieldStress[fid] or 0 end }
  m.irrigationManager = { systems = {}, activateSystem = function() end }
  m.hudOverlay = { isVisible = false, firstRunShown = true }
  m.npcIntegration = { getRetainedLegacyTrust = function() return nil end, applyLoadedState = function() end }
  m.sprayerIntegration = { initialize = function() end }
  m.irrigatorSectorIntegration = { initialize = function() end }
  m.saveLoad = SaveLoadHandler.new(m)
  m.saveLoad:initialize()
  local r = m:_restoreState()
  r.fieldsReady, r.mapReady, r.settingsLoaded, r.absorptionFrozen = true, true, true, true
  return m
end

-- The relief pass on a fresh load: cells at the field's value at that time (its
-- start value; 0.5 here, the real start value is 0.50 to 0.70 by season), placed
-- before the restore. The coordinates are the field's own, as materialiseRelief finds them.
local function seedRelief(d, coords)
  d.cells, d.cellCount, d.cellSum, d.reliefScan = {}, 0, 0, true
  for _, c in ipairs(coords) do
    local row = d.cells[c[1]]
    if row == nil then row = {}; d.cells[c[1]] = row end
    row[c[2]] = { moisture = 0.5 }
    d.cellCount = d.cellCount + 1
    d.cellSum = d.cellSum + 0.5
  end
end

local F12 = { { 11, -86 }, { 12, -87 }, { 12, -85 }, { 13, -88 } }   -- all z negative
local F13 = { { -1, 5 }, { 0, 5 }, { -2, -3 } }                      -- crosses x = 0

-- Field 13 cells on each side of x = 0 with different values (mean 0.3), built
-- directly so the setup does not go through the parser under test.
local function setField13(m)
  local d13 = m.soilSystem.fieldData[13]
  d13.cells = { [-1] = { [5] = { moisture = 0.25 } }, [0] = { [5] = { moisture = 0.4 } },
                [-2] = { [-3] = { moisture = 0.25 } } }
  d13.cellCount, d13.cellSum = 3, 0.9
  m.soilSystem:setMoisture(13, 0.3)
end

-- One load. ledgerBlock: what StateLedger delivers (nil = no ledger). careerXML:
-- what the engine hands over as missionInfo.xmlFile (nil = none, as FS25 1.25.1.0).
local function load(ledgerBlock, careerXML)
  local m = newManager()
  seedRelief(m.soilSystem.fieldData[12], F12)
  seedRelief(m.soilSystem.fieldData[13], F13)
  CropStressStateLedgerBridge.active = ledgerBlock ~= nil
  CropStressStateLedgerBridge.delivered = ledgerBlock ~= nil
  CropStressStateLedgerBridge.pendingState = deepCopy(ledgerBlock)
  g_currentMission.missionInfo.xmlFile = careerXML
  m:loadFromXMLFile()
  CropStressStateLedgerBridge.active, CropStressStateLedgerBridge.delivered = false, false
  CropStressStateLedgerBridge.pendingState = nil
  g_currentMission.missionInfo.xmlFile = nil
  return m
end

-- One save act through StateLedger: the bridge's serialize hook, copied as the
-- master file would carry it.
local function ledgerSave(m)
  m:markMissionWaterDirty()
  return deepCopy(CropStressStateLedgerBridge.buildState(m))
end

-- One save act through the career XML (an engine that passes an xmlFile).
local function careerSave(m)
  m:markMissionWaterDirty()
  local x = newXML()
  m:saveToXMLFile(x)
  return newXML(deepCopy(x.data))
end

local function careerCells(x, fieldId)
  local i = 0
  while x.data["careerSavegame.cropStress.fields.field(" .. i .. ")#id"] ~= nil do
    if x.data["careerSavegame.cropStress.fields.field(" .. i .. ")#id"] == fieldId then
      return x.data["careerSavegame.cropStress.fields.field(" .. i .. ")#cells"]
    end
    i = i + 1
  end
  return nil
end

-- ============================================================
-- A. unpackCells reads negative coordinates on either axis.
-- ============================================================
do
  local z = newSoil()
  local d = z.fieldData[12]
  z:unpackCells(12, "12,-87:2710;-3,5:4000;-1,-1:1000;0,0:5000")
  T.eq("A1 four cells, signs kept", d.cellCount, 4)
  T.near("A2 cell (12,-87)", d.cells[12] and d.cells[12][-87] and d.cells[12][-87].moisture or -1, 0.271, 1e-9)
  T.near("A3 cell (-3,5)", d.cells[-3] and d.cells[-3][5] and d.cells[-3][5].moisture or -1, 0.4, 1e-9)
  T.near("A4 cell (-1,-1)", d.cells[-1] and d.cells[-1][-1] and d.cells[-1][-1].moisture or -1, 0.1, 1e-9)
  T.eq("A5 \"-1,-1\" is not read as (1,-1) without its sign", d.cells[1], nil)
  T.near("A6 cellSum", d.cellSum, 0.271 + 0.4 + 0.1 + 0.5, 1e-9)
end

-- ============================================================
-- F. A world position below 0 gives a negative cell, and that cell survives
--    packCells and unpackCells (cell size 10 on a 4096 m map).
-- ============================================================
do
  local z = newSoil()
  local cx, cz = z:worldToCell(-0.5, 5)
  T.eq("F1 worldToCell(-0.5, 5) x", cx, -1)
  T.eq("F2 worldToCell(-0.5, 5) z", cz, 0)
  local cx2, cz2 = z:worldToCell(123.4, -870.1)
  T.eq("F3 worldToCell(123.4, -870.1)", string.format("%d,%d", cx2, cz2), "12,-88")
  local d = z.fieldData[12]
  d.cells = { [cx] = { [cz] = { moisture = 0.3 } }, [cx2] = { [cz2] = { moisture = 0.2 } } }
  d.cellCount, d.cellSum = 2, 0.5
  local z2 = newSoil()
  z2:unpackCells(12, z:packCells(12))
  T.eq("F4 cells from world positions below 0 survive pack and unpack",
    cellList(z2.fieldData[12]), "-1,0=0.3000 12,-88=0.2000")
end

-- ============================================================
-- B. packCells then unpackCells gives back the same store.
-- ============================================================
do
  local z = newSoil()
  local d = z.fieldData[12]
  z:unpackCells(12, "-1,-1:1234;0,0:5000;-87,12:2222;12,-87:3333;3,4:9999;-400,-399:0;400,399:10000")
  local before = cellList(d)
  T.eq("B0 [reached: all seven cells unpacked]", d.cellCount, 7)
  local packed = z:packCells(12)
  local z2 = newSoil()
  z2:unpackCells(12, packed)
  T.eq("B1 round trip keeps every cell", cellList(z2.fieldData[12]), before)
  T.eq("B2 round trip count", z2.fieldData[12].cellCount, 7)
end

-- ============================================================
-- C. Tokens packCells never writes are still skipped.
-- ============================================================
do
  local z = newSoil()
  local d = z.fieldData[12]
  z:unpackCells(12, "1,2:-5;--1,2:5;-,2:5;1.5,2:5;1,2:5x;+1,2:5;1,-:5;7,8:4000")
  T.eq("C1 only the good token is read", cellList(d), "7,8=0.4000")
  T.eq("C2 count", d.cellCount, 1)
end

-- ============================================================
-- D. StateLedger installed (the save path FS25 1.25.1.0 uses): save, load, save,
--    load keeps the field's moisture and cells.
-- ============================================================
do
  local m = load(nil, nil)          -- first load of the save: no ledger block yet
  local d12, d13 = m.soilSystem.fieldData[12], m.soilSystem.fieldData[13]
  m.soilSystem:setMoisture(12, 0.271)
  setField13(m)
  T.eq("D0 [reached: field 13 cells on both sides of x = 0]", cellList(d13), "-1,5=0.2500 -2,-3=0.2500 0,5=0.4000")
  local cells12, cells13 = cellList(d12), cellList(d13)
  local block1 = ledgerSave(m)
  T.ok("D1 the ledger block holds field 12's negative cells",
    type(block1.state) == "table" and type(block1.state.fields) == "table" and block1.state.fields[12] ~= nil
    and tostring(block1.state.fields[12].cells):find("12,-87:", 1, true) ~= nil)

  local m2 = load(block1, nil)
  T.eq("D2 [reached: the ledger copy was restored]", m2:_restoreState().result.source, "LEDGER")
  T.eq("D3 load 1: field 12 keeps every cell", cellList(m2.soilSystem.fieldData[12]), cells12)
  T.eq("D4 load 1: field 13 keeps every cell", cellList(m2.soilSystem.fieldData[13]), cells13)
  T.near("D5 load 1: field 12 moisture", m2.soilSystem.fieldData[12].moisture, 0.271, 1e-4)
  T.near("D6 load 1: field 13 moisture (mean of both sides)", m2.soilSystem.fieldData[13].moisture, 0.3, 1e-4)

  local block2 = ledgerSave(m2)
  T.ok("D7 save 2 still writes field 12's cells",
    block2.state.fields[12] ~= nil and block2.state.fields[12].cells ~= nil)

  local m3 = load(block2, nil)
  T.near("D8 NAMED: load 2: field 12 moisture is the saved value, not the start value 0.5",
    m3.soilSystem.fieldData[12].moisture, 0.271, 1e-4)
  T.near("D9 load 2: field 13 moisture", m3.soilSystem.fieldData[13].moisture, 0.3, 1e-4)
  T.eq("D10 load 2: field 12 cells unchanged", cellList(m3.soilSystem.fieldData[12]), cells12)
end

-- ============================================================
-- E. The career XML copy (an engine that passes an xmlFile) reaches the same
--    unpack, with the same result.
-- ============================================================
do
  local m = load(nil, nil)
  m.soilSystem:setMoisture(12, 0.188)
  setField13(m)
  local cells12, cells13 = cellList(m.soilSystem.fieldData[12]), cellList(m.soilSystem.fieldData[13])
  local x1 = careerSave(m)
  T.ok("E1 the career XML holds field 12's negative cells", (careerCells(x1, 12) or ""):find("12,-87:", 1, true) ~= nil)
  local m2 = load(nil, x1)
  T.eq("E2 [reached: the career XML copy was restored]", m2:_restoreState().result.source, "XML")
  T.eq("E3 load 1: field 12 keeps every cell", cellList(m2.soilSystem.fieldData[12]), cells12)
  T.eq("E4 load 1: field 13 keeps every cell", cellList(m2.soilSystem.fieldData[13]), cells13)
  local x2 = careerSave(m2)
  local m3 = load(nil, x2)
  T.near("E5 load 2: field 12 moisture is the saved value", m3.soilSystem.fieldData[12].moisture, 0.188, 1e-4)
  T.near("E6 load 2: field 13 moisture", m3.soilSystem.fieldData[13].moisture, 0.3, 1e-4)
end
