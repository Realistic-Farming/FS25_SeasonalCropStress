-- ============================================================
-- CropStressModifier.lua
-- Tracks accumulated yield stress per field and hooks into the
-- harvesting pipeline to reduce yield proportionally.
--
-- Stress accumulates each in-game hour when:
--   • The field has a crop in a "critical growth window" AND
--   • Soil moisture is below the crop's criticalMoisture threshold
--
-- At harvest, yield is reduced by: stress * MAX_YIELD_LOSS (factory 30%, settings clamp 30-75%)
--
-- HARVEST HOOK IMPLEMENTATION NOTES:
--   Uses Utils.overwrittenFunction on HarvestingMachine.doGroundWorkArea.
--   This intercepts before+after fill levels and removes the stress
--   portion. If two mods both overwrite this function, the last one loaded
--   wins — flag this in modDesc.xml compatibility notes if needed.
--   Verify exact function signature against LUADOC before testing.
-- ============================================================

CropStressModifier = CropStressModifier or {}
CropStressModifier.__index = CropStressModifier

-- Maximum yield reduction at stress = 1.0 (full stress).
--
-- 0.30 is the GENTLE END of the existing 0.30-0.75 settings clamp, ruled by Arissani
-- 2026-07-30 when the harvest hook was found never to have installed. Every balance
-- observation ever made about this mod was made with the penalty inert, so the old
-- 0.60 describes a system nobody has actually played. Shipping the repair at the
-- gentle end avoids a surprise tax on existing saves mid-season; the full value is
-- routed to the suite balance pass, where it rises with every other magnitude
-- considered together rather than alone. This is a DEFAULT, not new machinery.
CropStressModifier.MAX_YIELD_LOSS = 0.30

-- SCS-T2: drought stress per growth period, not per game hour. A crop's growth advances at
-- most once a period (daysPerPeriod days; a winter state can hold for several), so the
-- hours a crop spends in a stage grow with the month length: the same soil moisture on the
-- same stage gave 10 times more stress at 10 days per month than at 1.
-- Each hourly increment is now multiplied by DROUGHT_ANCHOR_DAYS / daysPerPeriod, so one
-- period at the same soil moisture gives the same stress at every month length: what the
-- per-hour numbers give at 15 days per month.
--
-- Why 15: FAO's yield response factor Ky (FAO Irrigation and Drainage Paper 33; the
-- seasonal values in FAO-56 Table 24) is the yield loss share per unit of water deficit.
-- At 15, a mild deficit through a crop's whole window, at the default 30% cap and normal
-- difficulty (the cap and the difficulty both scale it), loses per
-- unit of deficit ratio: wheat 0.97 (Ky 1.05 winter wheat), maize 1.30 (1.25), potato
-- 1.30 (1.1), soybean 1.30 (0.85), sunflower 0.65 (0.95), sorghum 0.43 (0.9). The spread
-- comes from the per-crop rates and window lengths; one factor cannot remove it. The
-- window lengths are those of the base-game growth tables with the stem-extension to
-- grain-fill windows proposed in #251; with another window table the numbers differ. At 10 the
-- wheat and maize slopes are about two thirds of Ky; at 30 about twice Ky.
--
-- Only stress is scaled. Drying and rain stay per hour: the weather runs per game day.
-- While growth is paused (GrowthMode.DISABLED) no crop leaves its state, so a scaled
-- accrual would reach the cap within days: drought stress then does not build (scale 0).
CropStressModifier.DROUGHT_ANCHOR_DAYS = 15

-- Soil-moisture coupling (B3.5): the moisture-extreme bands and the waterlog
-- stress rate. Availability is reduced at these extremes (drought < 30%, waterlog
-- > 90%); the magnitudes are balance-pass numbers.
CropStressModifier.EXTREME_DROUGHT      = 0.30
CropStressModifier.EXTREME_WATERLOG     = 0.90
CropStressModifier.WATERLOG_STRESS_RATE = 0.001

-- Crop stress configuration (matches cropStressDefaults.xml)
-- key = lowercase FS25 fruit type name (g_fruitTypeManager:getFruitTypeByIndex(i).name,
-- e.g. "MAIZE" -> maize). Look windows up through CropStressModifier.getCropWindow,
-- never by indexing this table directly: it lowercases and resolves aliases.
-- SCS-T1: FS25 names these MAIZE / SOYBEAN / RICELONGGRAIN (MoreRealistic_FS25 and
-- FS25_CombineXP data/fruitTypes.xml). The old corn / soybeans keys never matched.
CropStressModifier.CROP_WINDOWS = {
    -- Base game crops
    wheat        = { stages = {3,4,5},   criticalMoisture = 0.35, stressRatePerHour = 0.003 },
    barley       = { stages = {3,4,5},   criticalMoisture = 0.30, stressRatePerHour = 0.003 },
    maize        = { stages = {4,5},     criticalMoisture = 0.40, stressRatePerHour = 0.006 },
    canola       = { stages = {2,3},     criticalMoisture = 0.45, stressRatePerHour = 0.005 },
    sunflower    = { stages = {3,4,5},   criticalMoisture = 0.30, stressRatePerHour = 0.002 },
    soybean      = { stages = {4,5},     criticalMoisture = 0.40, stressRatePerHour = 0.004 },
    sugarbeet    = { stages = {2,3,4},   criticalMoisture = 0.50, stressRatePerHour = 0.005 },
    potato       = { stages = {2,3,4},   criticalMoisture = 0.55, stressRatePerHour = 0.006 },
    -- Small grains
    oat          = { stages = {3,4,5},   criticalMoisture = 0.30, stressRatePerHour = 0.003 },
    rye          = { stages = {3,4,5},   criticalMoisture = 0.25, stressRatePerHour = 0.002 },
    spelt        = { stages = {3,4,5},   criticalMoisture = 0.35, stressRatePerHour = 0.003 },
    triticale    = { stages = {3,4,5},   criticalMoisture = 0.30, stressRatePerHour = 0.003 },
    -- Drought-tolerant row crops
    sorghum      = { stages = {3,4,5},   criticalMoisture = 0.25, stressRatePerHour = 0.002 },
    millet       = { stages = {3,4,5},   criticalMoisture = 0.25, stressRatePerHour = 0.002 },
    -- High-water row crops
    rice         = { stages = {3,4,5},   criticalMoisture = 0.70, stressRatePerHour = 0.008 },
    ricelonggrain = { stages = {3,4,5},  criticalMoisture = 0.70, stressRatePerHour = 0.008 },
    sugarcane    = { stages = {3,4,5},   criticalMoisture = 0.55, stressRatePerHour = 0.006 },
    cotton       = { stages = {3,4,5},   criticalMoisture = 0.45, stressRatePerHour = 0.005 },
    -- Legumes
    pintobean    = { stages = {3,4},     criticalMoisture = 0.40, stressRatePerHour = 0.004 },
    pea          = { stages = {2,3},     criticalMoisture = 0.40, stressRatePerHour = 0.004 },
    lentil       = { stages = {2,3},     criticalMoisture = 0.35, stressRatePerHour = 0.003 },
    -- Forage & cover crops
    alfalfa      = { stages = {2,3,4},   criticalMoisture = 0.45, stressRatePerHour = 0.004 },
    clover       = { stages = {2,3},     criticalMoisture = 0.45, stressRatePerHour = 0.003 },
    grass        = { stages = {1,2,3},   criticalMoisture = 0.35, stressRatePerHour = 0.002 },
    buckwheat    = { stages = {2,3,4},   criticalMoisture = 0.40, stressRatePerHour = 0.004 },
    -- Industrial / specialty
    hemp         = { stages = {2,3,4},   criticalMoisture = 0.45, stressRatePerHour = 0.004 },
    miscanthus   = { stages = {2,3,4},   criticalMoisture = 0.30, stressRatePerHour = 0.002 },
    poplar       = { stages = {2,3},     criticalMoisture = 0.40, stressRatePerHour = 0.003 },
    mint         = { stages = {2,3,4},   criticalMoisture = 0.55, stressRatePerHour = 0.005 },
    -- Root vegetables
    onion        = { stages = {2,3,4},   criticalMoisture = 0.50, stressRatePerHour = 0.005 },
    carrot       = { stages = {2,3,4},   criticalMoisture = 0.45, stressRatePerHour = 0.004 },
    beetroot     = { stages = {2,3,4},   criticalMoisture = 0.50, stressRatePerHour = 0.005 },
    parsnip      = { stages = {2,3,4},   criticalMoisture = 0.45, stressRatePerHour = 0.004 },
    -- Leafy / pod vegetables
    spinach      = { stages = {1,2,3},   criticalMoisture = 0.50, stressRatePerHour = 0.005 },
    greenbean    = { stages = {2,3,4},   criticalMoisture = 0.45, stressRatePerHour = 0.004 },
}

-- Other names a map or mod may use for a crop above -> its canonical key. An alias
-- must never also be a CROP_WINDOWS key, or it would shadow the canonical entry.
-- silagemaize / winterwheat / winterbarley are separate fruit types in some mods
-- (FS25_CombineXP data/fruitTypes.xml) for the same species as the base crop.
CropStressModifier.CROP_WINDOW_ALIASES = {
    corn         = "maize",
    soybeans     = "soybean",
    silagemaize  = "maize",
    winterwheat  = "wheat",
    winterbarley = "barley",
}

-- Fruit names already reported as having no window: name -> true. Module-level so a
-- savegame reload in the same session does not report them again.
CropStressModifier._unknownFruitLogged = CropStressModifier._unknownFruitLogged or {}

--- The stress window for a fruit name, or nil. Case-insensitive ("MAIZE", "Maize",
--- "maize") and alias-aware ("corn"). Every reader of CROP_WINDOWS goes through here.
---@param name string|nil
---@return table|nil
function CropStressModifier.getCropWindow(name)
    if type(name) ~= "string" then return nil end
    local key = name:lower()
    local windows = CropStressModifier.CROP_WINDOWS
    return windows[key] or windows[CropStressModifier.CROP_WINDOW_ALIASES[key] or ""]
end

--- Whether growthState is one of the crop's critical stages.
---@return boolean inWindow, table|nil window
function CropStressModifier.isInCriticalWindow(name, growthState)
    local window = CropStressModifier.getCropWindow(name)
    if window == nil or growthState == nil then return false, window end
    for _, s in ipairs(window.stages) do
        if growthState == s then return true, window end
    end
    return false, window
end

-- Whether the harvest hook has been installed (static flag, module-level)
CropStressModifier.harvestHookInstalled = false

-- ============================================================
-- LOGGING HELPER
-- g_logManager may be nil during early load; fall back to print().
-- ============================================================
local function csLog(msg)
    if g_logManager ~= nil then
        g_logManager:devInfo("[CropStress]", msg)
    else
        print("[CropStress] " .. tostring(msg))
    end
end

-- ============================================================
-- THE CROP ON A FIELD NOW (#256)
-- ============================================================
-- field.fieldState is the engine's own copy. The engine refreshes it in each growth
-- period for fields that no player owns, but not for the player's own fields: in game
-- it kept the crop and the stage of its last refresh (the load, or a field update task)
-- through sowing, growth periods, a harvest, a save and a reload. So the mod keeps its
-- own FieldState for each field and updates it at
-- field.posX/posZ (the point the engine itself uses) before each read. It never
-- writes or updates the shared field.fieldState. FieldState.new():update(x, z) is the
-- read that Soil Fertilizer and Farm Tablet use.
-- One sample point: a field with two crops reads the crop at posX/posZ only.
CropStressModifier._liveFieldStates = setmetatable({}, { __mode = "k" })

--- The crop name a screen shows when the point cannot be read. It is not "no crop".
CropStressModifier.UNREAD_CROP = "?"

--- The crop and the growth stage on the field now.
--- Returns fruitTypeIndex (0 = no crop), growthState; or nil when the point cannot be
--- read this time (the caller then changes nothing).
---@return number|nil, number|nil
function CropStressModifier.readFieldCrop(field)
    if type(field) ~= "table" then return nil end
    if FieldState == nil or type(FieldState.new) ~= "function"
        or type(field.posX) ~= "number" or type(field.posZ) ~= "number" then
        -- No engine class (the offline test bench) or no read point (not seen in game):
        -- the held state, as before #256.
        local held = field.fieldState
        if type(held) ~= "table" then return nil end
        return held.fruitTypeIndex, held.growthState
    end
    local states = CropStressModifier._liveFieldStates
    local state = states[field]
    if state == nil then
        local ok, made = pcall(FieldState.new)
        if not ok or type(made) ~= "table" then return nil end
        state = made
        states[field] = state
    end
    local ok = pcall(state.update, state, field.posX, field.posZ)
    if not ok then
        states[field] = nil     -- the next read starts from a new object
        return nil
    end
    if state.isValid == false then return nil end
    return state.fruitTypeIndex, state.growthState
end

function CropStressModifier.new(manager)
    local self = setmetatable({}, CropStressModifier)
    self.manager = manager

    -- Per-field accumulated stress: fieldId → float (0.0–1.0)
    self.fieldStress = {}

    -- Per-field last seen fruitTypeIndex: fieldId → int
    -- Used to detect when a new crop is planted after harvest so that
    -- accumulated stress from the previous crop does not bleed into the new one.
    self.lastFruitTypeIndex = {}

    -- When FS25_RealisticWeather is present, its getHarvestScaleMultiplier hook
    -- handles the yield penalty. We skip our Cutter.processCutterArea reduction
    -- to avoid stacking. Stress still accumulates for HUD display.
    self.rwModeActive = false

    -- External multiplier applied on top of settings rateMultiplier.
    -- Set by CropStressManager when FS25_RandomWorldEvents is active.
    self.rweMultiplier = 1.0

    self.isInitialized = false
    return self
end

function CropStressModifier:initialize()
    self.isInitialized = true
    -- Re-arm the one-shot "first reduction" log per mission load. The hook itself is
    -- installed once per game process, so without this a second savegame loaded in the
    -- same session would never print its proof line.
    CropStressModifier._loggedFirstReduction = false
end

-- ============================================================
-- HOURLY STRESS ACCUMULATION
-- Called by CropStressManager:onHourlyTick()
-- ============================================================
--- SCS-037: `elapsedHours` is how many in-game hours this tick stands for. Stress
--- is a PER-HOUR accrual, so a three-day skip must accrue three days of it rather
--- than one hour. Defaults to 1. SCS-T2: processFieldStress scales each hour by
--- getSeasonScale and charges at most one period of hours in one tick.
---@param elapsedHours number|nil
function CropStressModifier:hourlyUpdate(elapsedHours)
    if not self.isInitialized then return end
    -- #254: no g_currentMission.fieldManager check here. It is nil in FS25 (the field
    -- manager is g_fieldManager), and this hour reads only the manager's fieldById map.

    local hours = math.max(1, math.floor(tonumber(elapsedHours) or 1))

    local soilSystem = self.manager.soilSystem
    if soilSystem == nil then return end

    -- Use the manager's pre-built fieldId→field map (built in lateInitialize).
    -- Avoids rebuilding it every hour and eliminates the getFieldByIndex trap:
    -- getFieldByIndex(n) returns fields[n] (array index), NOT the field with fieldId==n.
    local fieldById = (self.manager ~= nil) and self.manager.fieldById or {}

    -- RSF-F245 item 6: refresh before reading the slots; a field with no current
    -- value is skipped this hour (no drought, waterlog or nutrient change).
    if type(soilSystem.refreshForPublication) == "function" then
        soilSystem:refreshForPublication()
    end
    for fieldId, data in pairs(soilSystem.fieldData) do
        local field = fieldById[fieldId]
        if field ~= nil and data.aggregateState ~= "UNAVAILABLE" and type(data.moisture) == "number" then
            self:processFieldStress(field, fieldId, data.moisture, hours)
        end
        -- If field not in map this tick, skip silently — map will be rebuilt on next lateInitialize
    end
end

---@param elapsedHours number|nil  SCS-037: hours this accrual covers (default 1)
function CropStressModifier:processFieldStress(field, fieldId, moisture, elapsedHours)
    -- Mission and NPC land has no owning farm, so the player cannot irrigate it. It never
    -- accrues drought stress, and a value it was already holding (the land was sold, or a
    -- farm was deleted) is cleared, so the PDA, the yield getter and a later buy-back all
    -- agree. This gate sits on the drought path only (R-87, R-99).
    if self.manager ~= nil and self.manager.isFarmlandPlayerOwned ~= nil
       and g_farmlandManager ~= nil and g_farmlandManager.farmlandMapping ~= nil then
        local farmlandId = (field.farmland and field.farmland.id) or fieldId
        if farmlandId == nil or not self.manager.isFarmlandPlayerOwned(farmlandId) then
            if (self.fieldStress[fieldId] or 0) ~= 0 then self:resetStress(fieldId) end
            return
        end
    end

    -- #256: the crop and the stage on the ground now, not the stale field.fieldState.
    -- An unreadable point changes nothing this hour (no reset, no stress).
    local fruitTypeIndex, liveGrowthState = CropStressModifier.readFieldCrop(field)
    if fruitTypeIndex == nil then return end

    if fruitTypeIndex == 0 then
        -- No crop on this field — reset any accumulated stress so next season starts clean
        if (self.fieldStress[fieldId] or 0) > 0 then
            self.fieldStress[fieldId] = 0
            if self.manager ~= nil and self.manager.debugMode then
                csLog(string.format("Field %d: no crop — stress reset to 0", fieldId))
            end
        end
        -- Clear the last-seen crop index so the next planting is treated as fresh
        self.lastFruitTypeIndex[fieldId] = nil
        return
    end

    -- Detect crop change: player planted a new crop after harvest.
    -- The old fruitTypeIndex → new fruitTypeIndex transition means any stress
    -- accumulated for the previous crop must not carry over to the new one.
    local lastIndex = self.lastFruitTypeIndex[fieldId]
    if lastIndex ~= nil and lastIndex ~= fruitTypeIndex then
        local prevStress = self.fieldStress[fieldId] or 0
        self.fieldStress[fieldId] = 0
        if self.manager ~= nil and self.manager.debugMode then
            csLog(string.format(
                "Field %d: crop changed (fti %d → %d) — stress reset from %.3f to 0",
                fieldId, lastIndex, fruitTypeIndex, prevStress
            ))
        end
    end
    self.lastFruitTypeIndex[fieldId] = fruitTypeIndex

    local fruitType = g_fruitTypeManager ~= nil and g_fruitTypeManager:getFruitTypeByIndex(fruitTypeIndex)
    if fruitType == nil then return end

    -- FS25 fruit names are uppercase ("WHEAT", "MAIZE"); getCropWindow lowercases.
    if type(fruitType.name) ~= "string" then return end
    local cropName = fruitType.name:lower()
    local window = CropStressModifier.getCropWindow(cropName)
    if window == nil then
        -- SCS-T1: a planted crop with no window takes no drought stress. Say so once
        -- per name, so the next naming mismatch shows up in log.txt instead of silently.
        if not CropStressModifier._unknownFruitLogged[cropName] then
            CropStressModifier._unknownFruitLogged[cropName] = true
            csLog(string.format("Fruit type %s has no stress window; it will not take drought stress", fruitType.name))
        end
        return
    end

    local growthState = liveGrowthState or 0
    if growthState == 0 then return end

    -- Check if in a critical growth window
    if not CropStressModifier.isInCriticalWindow(cropName, growthState) then return end

    -- Below critical moisture threshold → accumulate stress
    if moisture < window.criticalMoisture then
        local hours        = math.max(1, math.floor(tonumber(elapsedHours) or 1))
        -- SCS-T2: a catch-up tick is read at one growth state and one moisture, and can
        -- span several periods (up to 168 hours, 7 periods at 1 day per month). It
        -- charges at most one period.
        local periodHours  = CropStressModifier.getPeriodHours()
        if periodHours ~= nil then hours = math.min(hours, periodHours) end
        local deficit      = window.criticalMoisture - moisture
        local deficitRatio = deficit / window.criticalMoisture
        local rateMultiplier = (self.rateMultiplier or 1.0) * (self.rweMultiplier or 1.0)
        -- stressRatePerHour is per hour by its own name, so the elapsed count is a
        -- plain multiply. The min(1.0) cap below still bounds a long catch-up.
        local stressIncrease = window.stressRatePerHour * deficitRatio * rateMultiplier * hours
        -- SCS-T2: per growth period, not per hour.
        local seasonScale = self:getSeasonScale()
        stressIncrease = stressIncrease * seasonScale

        -- Soil-moisture coupling (B3.5): at moisture extremes effective nutrient
        -- uptake is reduced, so the same deficit stresses the crop harder. The
        -- availability factor (0.5..1.0, neutral 1.0) divides the accrual.
        local availability = self:_nutrientAvailability(fieldId, moisture)
        if availability < 1.0 then
            stressIncrease = stressIncrease / availability
        end

        local prev = self.fieldStress[fieldId] or 0.0
        self.fieldStress[fieldId] = math.min(1.0, prev + stressIncrease)

        if self.manager ~= nil and self.manager.debugMode then
            csLog(string.format(
                "Stress Field %d (%s stage %d): +%.4f over %dh (season scale %.3f) → total %.3f (moisture %.1f%% < %.0f%%)",
                fieldId, cropName, growthState, stressIncrease, hours, seasonScale,
                self.fieldStress[fieldId], moisture * 100, window.criticalMoisture * 100
            ))
        end
    end
    -- NOTE (waterlog > 90%): the brief names waterlog as an uptake-reducing
    -- extreme, but the shipped model's contract is "no drying deficit, no
    -- stress". A standalone waterlog stress term would break that contract, so
    -- it stays a future refinement at assembly; the coupling here is the
    -- drought side, where the deficit model already runs.
end

--- [SF-73] The availability base from Soil's crop-relative FIELD_REPORT
--- (SoilFertilitySystem:getCropNutrientRelationship(fieldId), no coordinates):
--- three BELOW keep 0.70, one or two BELOW keep 0.85, an APPROACHING nutrient
--- interpolates from 1 at its lower edge to 0.85 one window below, IDEAL and ABOVE
--- contribute 1. Returns nil for anything but a COMPLETE field report (a missing
--- getter, another scope, a missing nutrient, UNDETERMINED, an unusable distance),
--- so the caller takes the whole legacy path rather than mixing scopes. A vehicle
--- footprint (scope FOOTPRINT) never reaches this: only FIELD_REPORT is accepted.
---@return number|nil
function CropStressModifier.relationshipAvailability(rel)
    if type(rel) ~= "table" or rel.scope ~= "FIELD_REPORT" or type(rel.nutrients) ~= "table" then return nil end
    local below, approach = 0, 1.0
    for _, n in ipairs({ "N", "P", "K" }) do
        local x = rel.nutrients[n]
        if type(x) ~= "table" then return nil end
        local kind = x.relationship
        if kind == "BELOW" then
            below = below + 1
        elseif kind == "APPROACHING" then
            local d, w = x.approachingDistance, x.approachingWidth
            if type(d) ~= "number" or type(w) ~= "number" or d ~= d or w ~= w or w <= 0 then return nil end
            local fraction = math.max(0, math.min(1, d / w))
            approach = math.min(approach, 1 - 0.15 * fraction)
        elseif kind ~= "IDEAL" and kind ~= "ABOVE" then
            return nil
        end
    end
    if below == 3 then return 0.70 end
    if below > 0 then return 0.85 end
    return approach
end

-- The effective nutrient-availability factor for a field, 0.5..1.0 (neutral 1.0).
-- The soil-moisture coupling: at moisture extremes (drought < 30%, waterlog >
-- 90%) uptake is reduced, and a field whose SF nutrients sit below the crop's
-- window is hit harder. A pull-only read of SF; SF absent or a nil read is
-- neutral, and this never writes SF (the single-writer firewall). [SF-73] A
-- complete crop-relative FIELD_REPORT decides the base; without one, the whole
-- legacy Poor count of getFieldInfo does, unchanged.
function CropStressModifier:_nutrientAvailability(fieldId, moisture)
    local availability = 1.0
    pcall(function()
        local sf = g_currentMission ~= nil and g_currentMission.soilFertilityManager
        if sf == nil or sf.soilSystem == nil then return end
        if type(sf.soilSystem.getCropNutrientRelationship) == "function" then
            local okRel, rel = pcall(sf.soilSystem.getCropNutrientRelationship, sf.soilSystem, fieldId)
            local fromReport = okRel and CropStressModifier.relationshipAvailability(rel) or nil
            if fromReport ~= nil then
                availability = fromReport
                return
            end
        end
        if sf.soilSystem.getFieldInfo == nil then return end
        local info = sf.soilSystem:getFieldInfo(fieldId)
        if info == nil then return end
        local poor = 0
        for _, k in ipairs({ "nitrogen", "phosphorus", "potassium" }) do
            local v = info[k]
            if v ~= nil and v.status == "Poor" then poor = poor + 1 end
        end
        availability = (poor == 3) and 0.70 or (poor > 0) and 0.85 or 1.0
    end)
    -- The moisture-extreme penalty scales the availability down toward its floor.
    if moisture < CropStressModifier.EXTREME_DROUGHT then
        local dryness = math.max(0, CropStressModifier.EXTREME_DROUGHT - moisture)
        availability = availability * (0.5 + 0.5 * (moisture / CropStressModifier.EXTREME_DROUGHT))
    elseif moisture > CropStressModifier.EXTREME_WATERLOG then
        availability = availability * 0.75
    end
    if availability < 0.5 then availability = 0.5 end
    return availability
end

-- ============================================================
-- SCS-T2: SEASON SCALE
-- ============================================================
--- The hours in one period (daysPerPeriod * 24), read live; nil when the month length is
--- missing or bad.
---@return number|nil
function CropStressModifier.getPeriodHours()
    local env = g_currentMission ~= nil and g_currentMission.environment or nil
    local dpp = env ~= nil and tonumber(env.daysPerPeriod) or nil
    if dpp == nil or dpp ~= dpp or dpp <= 0 then return nil end
    return dpp * 24
end

--- The factor for one hour of drought stress: DROUGHT_ANCHOR_DAYS / daysPerPeriod; 0 while
--- growth is paused. daysPerPeriod is read from the environment every call, so a month
--- length change that the game applies mid-save counts from the next hour. A missing or
--- bad month length gives 1 (the unscaled hourly number) for that hour.
--- Daily growth is not a special case: in game, with GrowthMode.DAILY set at 3 days per
--- month, no crop changed state over a day inside a period and the states moved at the next
--- period change, so a stage is taken to last a period there too.
---@return number
function CropStressModifier:getSeasonScale()
    local mission = g_currentMission
    if mission ~= nil and GrowthMode ~= nil and GrowthMode.DISABLED ~= nil then
        local gs = mission.growthSystem
        if type(gs) == "table" and type(gs.getGrowthMode) == "function" then
            local ok, mode = pcall(gs.getGrowthMode, gs)
            if ok and mode == GrowthMode.DISABLED then return 0.0 end
        end
    end
    local periodHours = CropStressModifier.getPeriodHours()
    if periodHours == nil then return 1.0 end
    return CropStressModifier.DROUGHT_ANCHOR_DAYS * 24 / periodHours
end

-- ============================================================
-- GETTERS
-- ============================================================
function CropStressModifier:getStress(fieldId)
    return self.fieldStress[fieldId] or 0.0
end

function CropStressModifier:resetStress(fieldId)
    self.fieldStress[fieldId] = 0.0
    self.lastFruitTypeIndex[fieldId] = nil
end

-- Returns estimated yield impact as a display string, e.g. "-18%".
-- Uses the instance method (not the class constant) so the player's
-- configured max yield loss setting is reflected in dialog display.
function CropStressModifier:getYieldImpactString(fieldId)
    local stress = self:getStress(fieldId)
    local loss = stress * self:getMaxYieldLoss() * 100
    if loss < 0.5 then return "0%" end
    return string.format("-%.0f%%", loss)
end

-- ============================================================
-- POSITION → FIELD ID HELPER
-- FS25 confirmed pattern: g_farmlandManager:getFarmlandAtWorldPosition(x, z)
-- returns the farmland object; farmland.id is the field identifier.
-- (field:containsPoint() does not exist in FS25.)
-- ============================================================
function CropStressModifier.getFieldIdAtPosition(x, z)
    if g_farmlandManager == nil then return nil end
    local farmland = g_farmlandManager:getFarmlandAtWorldPosition(x, z)
    return farmland and farmland.id or nil
end

-- ============================================================
-- HARVEST HOOK INSTALLATION
-- Called from main.lua at module-load time (before vehicles exist).
--
-- FS25 harvest flow (confirmed from SDK):
--   Cutter:processCutterArea(workArea, dt)
--     → calls FSDensityMapUtil.cutFruitArea  (removes crop from density map)
--     → calls g_currentMission:getHarvestScaleMultiplier(...)
--     → stores: spec.workAreaParameters.lastMultiplierArea += area * multiplier
--   Combine reads lastMultiplierArea each update and calls addFillUnitFillLevel
--
-- We hook processCutterArea and scale lastMultiplierArea by our stress keep-factor.
-- This is equivalent to reducing yield — the combine receives less grain per pass.
--
-- HarvestingMachine does NOT exist in FS25. setFillUnitFillLevel does NOT exist.
-- ============================================================
-- WHY PATCHING THE CLASS ALONE IS NOT ENOUGH (certified 2026-07-30).
--
-- `SpecializationUtil.registerFunction(objectType, funcName, func)` does exactly
-- `objectType.functions[funcName] = func` (Community LUADOC, SpecializationUtil.md:473),
-- and Cutter registers processCutterArea that way (Cutter.md:2206). The pointer is
-- COPIED into each vehicle type's function table at type-registration time, and
-- instances resolve through their type. So assigning Cutter.processCutterArea afterwards
-- patches a table nothing reads: the hook reported "installed" and its wrapper was never
-- once invoked, while SoilFertilizer's Combine.addCutterArea hook fired on the same cuts.
-- Measured on savegame14 with stress forced to 1.0: no reduction and not even a
-- diagnostic line, because the wrapper simply never ran.
--
-- SoilFertilizer already solved this and its two-layer shape is what we copy here
-- (see HookManager.lua "Layer 2: patch g_vehicleTypeManager.types[*].functions"):
--   Layer 1: the class, so any type registered LATER picks the wrapper up.
--   Layer 2: every already-registered vehicle type carrying the cutter spec.
-- ============================================================
function CropStressModifier.installHarvestHook()
    if CropStressModifier.harvestHookInstalled then return end
    if Cutter == nil then
        csLog("Cutter specialization not found — harvest hook skipped")
        return
    end
    if Cutter.processCutterArea == nil then
        csLog("Cutter.processCutterArea not found — harvest hook skipped")
        return
    end

    -- Factory so the identical body wraps whatever chain sits beneath it, at either
    -- layer, without duplicating the logic.
    local function makeWrapper(chainFn)
        return Utils.overwrittenFunction(chainFn,
        function(self, superFunc, workArea, dt)
            -- Capture accumulated multiplier area before this cut pass
            local spec = self.spec_cutter
            local multAreaBefore = spec ~= nil and spec.workAreaParameters ~= nil
                and spec.workAreaParameters.lastMultiplierArea or 0

            local lastArea, totalArea = superFunc(self, workArea, dt)

            -- Why this reports instead of returning silently: this hook spent its whole
            -- life installed-but-never-called, and when the install was finally fixed it
            -- STILL produced no yield change with no way to see which gate closed. Every
            -- exit below is a legitimate no-op, but an unexplained no-op is what cost us
            -- the original bug. CropStressModifier._diag throttles to once per 2s per
            -- vehicle so the harvest path stays cheap.
            local function diag(reason, fieldId, stress)
                local now = (g_currentMission and g_currentMission.time) or 0
                if (now - (self._csDiagAt or 0)) < 2000 then return end
                self._csDiagAt = now
                csLog(string.format("[HarvestDiag] no reduction: %s (fieldId=%s stress=%s cap=%s)",
                    reason, tostring(fieldId), tostring(stress),
                    tostring(g_cropStressManager and g_cropStressManager.stressModifier
                             and g_cropStressManager.stressModifier:getMaxYieldLoss())))
            end

            -- No area cut this pass, or manager not ready — nothing to do.
            -- This one reports too. It is the ONLY path that was left silent, which meant
            -- "wrapper never ran" and "wrapper ran but cut nothing" looked identical from
            -- the log, and distinguishing those two is the whole diagnostic question.
            if lastArea == nil or lastArea <= 0 then
                diag("wrapper ran but lastArea was nil/zero", nil, nil)
                return lastArea, totalArea
            end
            if g_cropStressManager == nil or not g_cropStressManager.isInitialized then
                diag("manager not initialized", nil, nil)
                return lastArea, totalArea
            end
            -- [MAINTENANCE row 269] The master switch: off stops the stress simulation, so a cut
            -- taken while SCS is switched off gets no SCS reduction from the stress it froze at.
            if g_cropStressManager.isSwitchedOff ~= nil and g_cropStressManager:isSwitchedOff() then
                diag("SCS switched off", nil, nil)
                return lastArea, totalArea
            end

            local stressModifier = g_cropStressManager.stressModifier

            -- SCS-018 RW unwind: the harvest penalty is OURS on every map now.
            -- RealisticWeather is a read-only weather source; its moisture grid
            -- and its yield hook are neither read nor deferred to. (The old
            -- rwModeActive step-aside was removed with the unwind.)

            -- Identify field from the cut position
            local xs, _, zs = getWorldTranslation(workArea.start)
            local fieldId = CropStressModifier.getFieldIdAtPosition(xs, zs)
            if fieldId == nil then
                diag("no farmland resolved at cut position", nil, nil)
                return lastArea, totalArea
            end

            -- A mission or NPC field has no owning farm and cannot be irrigated,
            -- so a harvest there must never take the drought yield cut (R-87).
            if g_cropStressManager.isFarmlandPlayerOwned ~= nil
               and g_farmlandManager ~= nil and g_farmlandManager.farmlandMapping ~= nil
               and not g_cropStressManager.isFarmlandPlayerOwned(fieldId) then
                diag("mission or NPC land, no yield cut", fieldId, nil)
                return lastArea, totalArea
            end

            local stress = stressModifier:getStress(fieldId)
            if stress <= 0.01 then
                -- The id-space trap: csForceStress writes whatever number was typed, while
                -- this resolves g_farmlandManager:getFarmlandAtWorldPosition(...).id. If
                -- those differ, stress reads 0 here while SoilFertilizer's panel (which
                -- passes its own fieldId) correctly shows a reduction. Printing the
                -- RESOLVED id is what tells the two apart.
                diag("stress at or below 0.01 for the resolved field", fieldId, stress)
                return lastArea, totalArea
            end

            -- Scale the grain added during this pass.
            -- lastMultiplierArea was incremented by superFunc; we reduce that delta.
            if spec ~= nil and spec.workAreaParameters ~= nil then
                local maxLoss    = stressModifier:getMaxYieldLoss()
                local keepFactor = 1.0 - (stress * maxLoss)
                local added = spec.workAreaParameters.lastMultiplierArea - multAreaBefore
                if added > 0 then
                    spec.workAreaParameters.lastMultiplierArea = multAreaBefore + added * keepFactor
                end

                -- The FIRST reduction of a session always logs, then it falls back to
                -- debugMode. One line is enough to prove the feature is alive without
                -- needing csDebugLog enabled at the right moment (that ordering cost three
                -- test runs), and without spamming a normal harvest afterwards.
                if not CropStressModifier._loggedFirstReduction or g_cropStressManager.debugMode then
                    CropStressModifier._loggedFirstReduction = true
                    csLog(string.format(
                        "Harvest field %d: stress=%.2f → yield reduced by %.0f%% (area %.1f → %.1f)",
                        fieldId, stress, (1.0 - keepFactor) * 100,
                        added, added * keepFactor
                    ))
                end
            end

            return lastArea, totalArea
        end)
    end

    -- Layer 1: the class, for any vehicle type registered after this point.
    Cutter.processCutterArea = makeWrapper(Cutter.processCutterArea)

    -- Layer 2: every already-registered vehicle type that carries the cutter spec.
    -- This is the layer that actually makes the reduction happen, because existing
    -- types already hold their own copy of the original pointer.
    local typesPatched, typesSeen = 0, 0
    if g_vehicleTypeManager and g_vehicleTypeManager.types then
        for _, typeDef in pairs(g_vehicleTypeManager.types) do
            typesSeen = typesSeen + 1
            local hasCutter = typeDef.specializationsByName ~= nil
                              and typeDef.specializationsByName.cutter ~= nil
            if hasCutter and typeDef.functions ~= nil
               and type(typeDef.functions.processCutterArea) == "function" then
                typeDef.functions.processCutterArea = makeWrapper(typeDef.functions.processCutterArea)
                typesPatched = typesPatched + 1
            end
        end
    end

    -- Layer 3: live vehicle INSTANCES carrying the cutter spec.
    --
    -- UNVERIFIED IN-GAME as of 2026-07-30. Added because Layers 1+2 patched the class
    -- and 10/156 vehicle types and the wrapper STILL never ran on the active cutter:
    -- a harvest at forced stress 1.0 produced no reduction and no diagnostic at all.
    -- Instance patching is the shape SoilFertilizer uses successfully for the very same
    -- harvest path (HookManager.installYieldModifierHook logs "N existing combines
    -- patched"), and an instance assignment shadows the type function, so it wins
    -- regardless of how the type tables were populated.
    --
    -- Kept ALONGSIDE layers 1+2 rather than replacing them: a cutter attached or bought
    -- after this sweep is not covered here, and the type patch is what catches those.
    local instancesPatched = 0
    local vehicleSystem = g_currentMission and g_currentMission.vehicleSystem
    if vehicleSystem and vehicleSystem.vehicles then
        for _, vehicle in pairs(vehicleSystem.vehicles) do
            if vehicle.spec_cutter ~= nil and type(vehicle.processCutterArea) == "function"
               and not vehicle._csCutterPatched then
                vehicle.processCutterArea = makeWrapper(vehicle.processCutterArea)
                vehicle._csCutterPatched = true
                instancesPatched = instancesPatched + 1
            end
        end
    end

    CropStressModifier.harvestHookInstalled = true
    csLog(string.format(
        "Harvest yield hook installed on Cutter.processCutterArea (class + %d/%d vehicle types + %d live instances patched)",
        typesPatched, typesSeen, instancesPatched))
    if typesPatched == 0 and instancesPatched == 0 then
        -- Loud, because this is the exact failure that made the hook a no-op before:
        -- "installed" with nothing actually wired is the state we must never ship again.
        csLog("WARNING: nothing was actually wired - the yield reduction will NOT apply. "
              .. "Check that g_vehicleTypeManager / vehicleSystem are populated at this point.")
    end
end

function CropStressModifier:delete()
    self.isInitialized = false
    -- Note: the harvest hook patch cannot be uninstalled without storing the original.
    -- On mod reload, the whole game restarts so this is not a concern.
end

-- SCS-018 RW unwind: the harvest penalty is ours on every map. RealisticWeather
-- remains a read-only weather source; nothing here defers to RW's yield hook.
-- Kept callable as a no-op so any wiring site stays safe.
function CropStressModifier:setRWMode(active)
    self.rwModeActive = false
end

-- Set stress rate multiplier from settings
function CropStressModifier:setRateMultiplier(multiplier)
    self.rateMultiplier = multiplier or 1.0
end

-- Set external multiplier from FS25_RandomWorldEvents active events.
-- Layered on top of rateMultiplier; reset to 1.0 when no event is active.
function CropStressModifier:setRWEMultiplier(multiplier)
    self.rweMultiplier = multiplier or 1.0
end

-- Set maximum yield loss from settings
function CropStressModifier:setMaxYieldLoss(loss)
    self.maxYieldLoss = math.max(0.30, math.min(0.75, loss or CropStressModifier.MAX_YIELD_LOSS))
end

-- Override MAX_YIELD_LOSS for settings compatibility
function CropStressModifier:getMaxYieldLoss()
    return self.maxYieldLoss or CropStressModifier.MAX_YIELD_LOSS
end
