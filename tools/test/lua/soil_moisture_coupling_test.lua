-- soil_moisture_coupling_test.lua
-- Arrow-2 (compaction sharpens the wet/dry swing) + the nutrient coupling (poor
-- nutrients make the same water shortfall cost more yield; part D removed the
-- moisture-extreme term). All SCS-side reads of SF's getFieldInfo, never a
-- write: the single-writer firewall holds.
--
--!load: src/SoilFertilizerIntegration.lua, src/CropStressModifier.lua

g_currentMission = { _isServer = true }
function g_currentMission:getIsServer() return self._isServer end

-- ══════════════════════════════════════════════════════════
-- ARROW-2: THE COMPACTION MODIFIER
-- ══════════════════════════════════════════════════════════

do
  local sf = SoilFertilizerIntegration.new(nil)
  T.eq('compact.neutralAtNil', sf:computeCompactMod(nil), 0.0)
  T.eq('compact.neutralBelowMid', sf:computeCompactMod(10), 0.0)
  T.eq('compact.midAt50', sf:computeCompactMod(50), 0.02)
  T.eq('compact.highAt80', sf:computeCompactMod(80), 0.05)
  T.eq('compact.highAbove80', sf:computeCompactMod(100), 0.05)
end

-- The cache stores it and the accessor returns it.
do
  local sf = SoilFertilizerIntegration.new(nil)
  sf.isActive = function() return true end
  sf.fieldCache[7] = { evapMod = 1.0, stressMod = 0.01, compactMod = 0.05, lastHourKey = 1 }
  T.eq('compact.cachedRead', sf:getFieldCompactMod(7), 0.05)
  T.eq('compact.neutralWhenEmpty', sf:getFieldCompactMod(99), 0.0)
end

-- refreshField captures compaction alongside OM/pH (a nil SF is neutral).
do
  local sf = SoilFertilizerIntegration.new(nil)
  sf.isActive = function() return true end
  g_currentMission.soilFertilityManager = { soilSystem = {
    getFieldInfo = function() return { organicMatter = 4, pH = 6.5, compaction = 85 } end,
  } }
  sf.fieldCache = {}
  sf:refreshField(3, 100)
  T.near('compact.capturedInRefresh', sf.fieldCache[3].compactMod, 0.05, 1e-9)
  g_currentMission.soilFertilityManager = nil
end

-- ══════════════════════════════════════════════════════════
-- THE SOIL-MOISTURE COUPLING: NUTRIENT AVAILABILITY
-- ══════════════════════════════════════════════════════════

local function cm()
  return setmetatable({ fieldStress = {} }, { __index = CropStressModifier })
end

-- Normal moisture, good NPK: neutral 1.0.
do
  local m = cm()
  g_currentMission.soilFertilityManager = { soilSystem = {
    getFieldInfo = function() return {
      nitrogen = { status = "Good" }, phosphorus = { status = "Good" }, potassium = { status = "Good" },
    } end,
  } }
  T.near('avail.neutralAtNormal', m:_nutrientAvailability(1, 0.5), 1.0, 1e-9)
  g_currentMission.soilFertilityManager = nil
end

-- Part D (water model, #261): the moisture-extreme term is gone. Part B's Ks
-- already falls as the store empties; dividing the shortfall again below 0.30
-- (or above 0.90) counted dryness twice. Availability is the nutrient part only.
do
  local m = cm()
  T.eq('avail.noDroughtTerm', m:_nutrientAvailability(1, 0.10), m:_nutrientAvailability(1, 0.50))
  T.eq('avail.noWaterlogTerm', m:_nutrientAvailability(1, 0.95), m:_nutrientAvailability(1, 0.50))
end

-- Poor NPK lowers availability (three Poor keep 0.70), at any moisture.
do
  local m = cm()
  g_currentMission.soilFertilityManager = { soilSystem = {
    getFieldInfo = function() return {
      nitrogen = { status = "Poor" }, phosphorus = { status = "Poor" }, potassium = { status = "Poor" },
    } end,
  } }
  local poor = m:_nutrientAvailability(1, 0.10)
  g_currentMission.soilFertilityManager = nil
  local good = m:_nutrientAvailability(1, 0.10)   -- SF absent -> neutral
  T.near('avail.poorNutrientsHitHarder', poor, 0.70, 1e-12)
  T.eq('avail.noSFNeutral', good, 1.0)
end

-- SF absent entirely: neutral at every moisture.
do
  local m = cm()
  g_currentMission.soilFertilityManager = nil
  T.eq('avail.noSFStillNeutralAtNormal', m:_nutrientAvailability(1, 0.5), 1.0)
  T.eq('avail.noSFNeutralWhenDry', m:_nutrientAvailability(1, 0.05), 1.0)
end

T.summary()
