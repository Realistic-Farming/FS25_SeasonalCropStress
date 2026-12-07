-- scs023_disposition_suppression_test.lua
-- SCS-023 / GRID-1 (SDS 5.2): a per-field disposition map suppresses ONLY the
-- fields the positional COVER pass accepted or refused this act. Every other
-- field keeps its incumbent field-wide accumulator, and a legacy caller with no
-- map keeps the whole-act bool suppression.
--!load: src/WaterBalance.lua, src/SoilMoistureSystem.lua, src/IrrigationManager.lua

local function newSys()
  local s = SoilMoistureSystem.new({})
  s.isInitialized = true
  s.fieldData[1] = { fieldId = 1, moisture = 0.5, soilType = "loamy" }
  s.fieldData[2] = { fieldId = 2, moisture = 0.5, soilType = "loamy" }
  -- SCS-273: running rates are store per real hour; one game hour gives
  -- IrrigationManager.applicationMm(rate, 1, f) mm (f = 30.44 at the bench's
  -- 1 day per period).
  s.irrigationGains[1] = 0.001
  s.irrigationGains[2] = 0.002
  return s
end
local LOAM = WaterBalance.SOILS.loamy
local F = WaterBalance.timeFactor(1)
local W1 = WaterBalance.addMm(0.5, IrrigationManager.applicationMm(0.001, 1, F), LOAM)
local W2 = WaterBalance.addMm(0.5, IrrigationManager.applicationMm(0.002, 1, F), LOAM)

local function fakeWeather()
  return { getRainMm = function() return 0 end, getSpanReferenceEt = function() return 0 end }
end

-- 1. PER-FIELD MAP: only the suppressed field loses its accumulator.
do
  local s = newSys()
  s:hourlyUpdate(fakeWeather(), 1, 0, false, { [1] = true })
  T.near('perfield.field1Suppressed', s.fieldData[1].moisture, 0.5, 1e-9)
  T.near('perfield.field2KeepsIncumbent', s.fieldData[2].moisture, W2, 1e-9)
end

-- 2. EMPTY MAP suppresses nothing (nothing was covered this act).
do
  local s = newSys()
  s:hourlyUpdate(fakeWeather(), 1, 0, false, {})
  T.near('empty.field1Keeps', s.fieldData[1].moisture, W1, 1e-9)
  T.near('empty.field2Keeps', s.fieldData[2].moisture, W2, 1e-9)
end

-- 3. NO MAP: legacy whole-act bool still suppresses every field.
do
  local s = newSys()
  s:hourlyUpdate(fakeWeather(), 1, 0, true, nil)
  T.near('legacy.field1Suppressed', s.fieldData[1].moisture, 0.5, 1e-9)
  T.near('legacy.field2Suppressed', s.fieldData[2].moisture, 0.5, 1e-9)
end

-- 4. NO MAP AND NO BOOL: incumbent accumulators apply everywhere.
do
  local s = newSys()
  s:hourlyUpdate(fakeWeather(), 1, 0, false, nil)
  T.near('off.field1Keeps', s.fieldData[1].moisture, W1, 1e-9)
  T.near('off.field2Keeps', s.fieldData[2].moisture, W2, 1e-9)
end

T.summary()
