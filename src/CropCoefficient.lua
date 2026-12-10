-- ============================================================
-- CropCoefficient.lua
-- SCS-249 CROP WATER USE: the FAO-56 basal crop coefficient (Kcb).
--
-- FAO-56 splits crop water use into Kcb (crop transpiration) and Ke (soil
-- evaporation). SoilMoistureSystem already makes the same split with
-- TRANSPIRATION_SHARE, so it multiplies only the transpiration share by Kcb.
-- The soil-evaporation share is never scaled (the SCS-020 pinned rule).
-- Kcb 1.0 is the behaviour before SCS-249.
--
-- Pure read: this module never writes to the field, the fruit type or the
-- moisture store.
-- ============================================================

CropCoefficient = CropCoefficient or {}

-- Values: FAO Irrigation and Drainage Paper 56, Chapter 7, Table 17
-- (https://www.fao.org/4/x0490e/x0490e0c.htm). ini = sowing to about 10% ground
-- cover, mid = full cover, finish = at harvest. Where Table 17 gives a range:
--   * canola and sunflower use the high mid value (the low value is for sparse
--     rainfed stands, Table 17 note 9);
--   * wheat uses the low finish value (the high value is for hand harvest, note 10);
--   * maize uses 0.15 at the finish (field-dried grain);
--   * sorghum (mid), cotton (finish) and rice (finish) use a value near the middle
--     of the range; cotton mid uses the low value 1.10.
-- Rye, spelt and triticale use the Table 17 cereals group row. Parsnip uses its
-- own Table 17 row (roots and tubers group).
-- A crop that is not in this table keeps factor 1.0. Forage and perennial crops
-- (grass, alfalfa, clover, mint, poplar, miscanthus) regrow after each cut, so a
-- one-season curve does not fit them.
CropCoefficient.TABLE = {
    wheat         = { ini = 0.15, mid = 1.10, finish = 0.15 },
    barley        = { ini = 0.15, mid = 1.10, finish = 0.15 },
    oat           = { ini = 0.15, mid = 1.10, finish = 0.15 },
    rye           = { ini = 0.15, mid = 1.10, finish = 0.25 },
    spelt         = { ini = 0.15, mid = 1.10, finish = 0.25 },
    triticale     = { ini = 0.15, mid = 1.10, finish = 0.25 },
    maize         = { ini = 0.15, mid = 1.15, finish = 0.15 },
    sorghum       = { ini = 0.15, mid = 1.00, finish = 0.35 },
    millet        = { ini = 0.15, mid = 0.95, finish = 0.20 },
    rice          = { ini = 1.00, mid = 1.15, finish = 0.55 },
    ricelonggrain = { ini = 1.00, mid = 1.15, finish = 0.55 },
    canola        = { ini = 0.15, mid = 1.10, finish = 0.25 },
    sunflower     = { ini = 0.15, mid = 1.10, finish = 0.25 },
    soybean       = { ini = 0.15, mid = 1.10, finish = 0.30 },
    pea           = { ini = 0.15, mid = 1.10, finish = 0.20 },
    lentil        = { ini = 0.15, mid = 1.05, finish = 0.20 },
    pintobean     = { ini = 0.15, mid = 1.10, finish = 0.25 },
    greenbean     = { ini = 0.15, mid = 1.00, finish = 0.80 },
    cotton        = { ini = 0.15, mid = 1.10, finish = 0.45 },
    sugarbeet     = { ini = 0.15, mid = 1.15, finish = 0.50 },
    sugarcane     = { ini = 0.15, mid = 1.20, finish = 0.70 },
    potato        = { ini = 0.15, mid = 1.10, finish = 0.65 },
    carrot        = { ini = 0.15, mid = 0.95, finish = 0.85 },
    parsnip       = { ini = 0.15, mid = 0.95, finish = 0.85 },
    beetroot      = { ini = 0.15, mid = 0.95, finish = 0.85 },
    onion         = { ini = 0.15, mid = 0.95, finish = 0.65 },
    spinach       = { ini = 0.15, mid = 0.90, finish = 0.85 },
}

-- Other fruit names for a crop above. An alias must never be a TABLE key.
-- Some maps or mods add silagemaize, winterWheat or winterBarley as separate fruit
-- types for the same species as the base crop.
CropCoefficient.ALIASES = {
    silagemaize  = "maize",
    winterwheat  = "wheat",
    winterbarley = "barley",
}

-- Where each FAO-56 stage ends, as a fraction of the growth from the first
-- growth state to the ripe state. These are typical FAO-56 Table 11 stage
-- lengths for field crops, for example maize 30/40/50/30 days (ends at 0.20,
-- 0.47, 0.80) and barley/oats/wheat 20/25/60/30 days, sown March/April at
-- 35-45 degrees latitude (0.15, 0.33, 0.78).
CropCoefficient.INI_END = 0.15   -- the initial stage ends, development starts
CropCoefficient.DEV_END = 0.40   -- development ends, mid-season starts
CropCoefficient.MID_END = 0.80   -- mid-season ends, the late season starts

--- The Kcb row for a fruit name, or nil. Case-insensitive and alias-aware.
---@param name string|nil
---@return table|nil
function CropCoefficient.getRow(name)
    if type(name) ~= "string" then return nil end
    local key = name:lower()
    local t = CropCoefficient.TABLE
    return t[key] or t[CropCoefficient.ALIASES[key] or ""]
end

--- The ripe state of a fruit: the first harvest-ready state, or the first
--- preparable state when that comes earlier. Potato and sugar beet are ripe at
--- the preparable state; their harvest-ready state is the topped crop, which
--- comes after the dead and harvested states. FruitTypeDesc:getIsGrowing uses
--- the same limit. Returns nil when the fruit has no usable value.
---@param desc table|nil FruitTypeDesc
---@return number|nil
function CropCoefficient.ripeState(desc)
    if type(desc) ~= "table" then return nil end
    local ripe = desc.minHarvestingGrowthState
    if type(ripe) ~= "number" or ripe < 2 then return nil end
    local prep = desc.minPreparingGrowthState
    if type(prep) == "number" and prep >= 2 and prep < ripe then ripe = prep end
    return ripe
end

local function inRange(growthState, lo, hi)
    return type(lo) == "number" and type(hi) == "number" and lo >= 1
        and growthState >= lo and growthState <= hi
end

--- Kcb for one fruit in one growth state. Pure function.
--- * Growing states follow the FAO-56 curve: ini, a straight rise to mid, flat
---   mid, a straight fall to finish. The position on the curve is the progress
---   from state 1 to the ripe state, so a crop that skips a state on some
---   sowing dates still gets the correct value for each state it visits.
--- * Ripe states give finish: the harvest-ready states, or the preparable
---   states when the crop is ripe at a preparable state.
--- * Every other state of a crop in the table (dead, harvested stubble, tyre
---   tracks, a topped potato or sugar beet crop) gives 0: no canopy transpires.
--- * A crop that is not in the table, or a value that cannot be read, gives 1.0.
---@param name string|nil fruit type name
---@param desc table|nil FruitTypeDesc
---@param growthState number|nil
---@return number kcb
function CropCoefficient.forState(name, desc, growthState)
    local row = CropCoefficient.getRow(name)
    if row == nil then return 1.0 end
    local ripe = CropCoefficient.ripeState(desc)
    if ripe == nil or type(growthState) ~= "number" or growthState < 1 then return 1.0 end

    local ripeLo, ripeHi = desc.minHarvestingGrowthState, desc.maxHarvestingGrowthState
    if ripe ~= ripeLo then
        -- Ripe at the preparable state. The later harvest-ready state is the
        -- topped crop, which has no canopy.
        ripeLo, ripeHi = desc.minPreparingGrowthState, desc.maxPreparingGrowthState
    end
    if inRange(growthState, ripeLo, ripeHi) then
        return row.finish
    end
    if growthState >= ripe then return 0.0 end

    local p = (growthState - 1) / (ripe - 1)
    local iniEnd = CropCoefficient.INI_END
    local devEnd = CropCoefficient.DEV_END
    local midEnd = CropCoefficient.MID_END
    if p <= iniEnd then
        return row.ini
    elseif p < devEnd then
        return row.ini + (row.mid - row.ini) * (p - iniEnd) / (devEnd - iniEnd)
    elseif p <= midEnd then
        return row.mid
    end
    return row.mid + (row.finish - row.mid) * (p - midEnd) / (1 - midEnd)
end

--- The crop and the growth stage on a field now. In game this is the live read
--- CropStressModifier.readFieldCrop (#256): the engine does not refresh
--- field.fieldState on a player's own field, so the held state keeps the crop and
--- the stage of the load. nil means the point cannot be read this time.
--- With no FieldState class (the offline bench), no read point, or no reader, it
--- reads the held field.fieldState, and an unread held state (isValid false) is nil.
---@return number|nil fruitTypeIndex, number|nil growthState
local function readCrop(field)
    local reader = CropStressModifier ~= nil and CropStressModifier.readFieldCrop or nil
    if type(reader) == "function" and FieldState ~= nil
        and type(field.posX) == "number" and type(field.posZ) == "number" then
        return reader(field)
    end
    local fs = field.fieldState
    if type(fs) ~= "table" or fs.isValid == false then return nil end
    return fs.fruitTypeIndex, fs.growthState
end

--- Kcb for a field now, from the crop and the stage on the ground (readCrop, the
--- same read as CropStressModifier:processFieldStress). No crop (FruitType.UNKNOWN,
--- 0) gives 0. Unlike processFieldStress, a point that cannot be read is not "no
--- crop": it, or a read that fails, gives 1.0 (the behaviour before SCS-249), never
--- an error.
---@param fieldById table|nil fieldId -> FS25 Field (CropStressManager.fieldById)
---@param fieldId number
---@return number kcb
function CropCoefficient.forField(fieldById, fieldId)
    if type(fieldById) ~= "table" then return 1.0 end
    local field = fieldById[fieldId]
    if type(field) ~= "table" then return 1.0 end
    local okRead, fti, growthState = pcall(readCrop, field)
    if not okRead or fti == nil then return 1.0 end
    if fti == 0 then return 0.0 end
    if type(fti) ~= "number" or g_fruitTypeManager == nil then return 1.0 end
    local ok, kcb = pcall(function()
        local desc = g_fruitTypeManager:getFruitTypeByIndex(fti)
        if desc == nil then return 1.0 end
        return CropCoefficient.forState(desc.name, desc, growthState)
    end)
    if not ok or type(kcb) ~= "number" or kcb ~= kcb then return 1.0 end
    return kcb
end
