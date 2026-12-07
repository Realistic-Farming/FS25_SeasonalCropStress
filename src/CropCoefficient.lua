-- ============================================================
-- CropCoefficient.lua
-- SCS-249 CROP WATER USE: the FAO-56 basal crop coefficient (Kcb).
--
-- FAO-56 splits crop water use into Kcb (crop transpiration) and Ke (soil
-- evaporation). Part B of the water model (#274) uses the dual form as FAO-56
-- writes it (WaterBalance.potentials): Tp = Kcb x ET0, Ep = Ke x ET0. Each row
-- also carries the crop's height h, its root-zone flag and its p for Ks.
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
-- A crop that is not in this table keeps factor 1.0. Perennial crops without a
-- row (mint, poplar, miscanthus) keep it too.
--
-- Part B (#274) columns, FAO-56 read at fao.org/4/x0490e on 2026-12-07:
--   h     maximum crop height, m (Table 12; a range gives its midpoint: sorghum
--         1-2, soybean 0.5-1.0, cotton 1.2-1.5). No row: 1.0 (rye, spelt,
--         triticale).
--   deep  true = the root zone is 1.5 m (the top 1.0 m plus the lower 0.5 m
--         layer): Table 22's upper rooting depth is 1.3 m or more. Rows read
--         (m): winter wheat 1.5-1.8, barley 1.0-1.5, oats 1.0-1.5, maize (grain)
--         1.0-1.7, sorghum 1.0-2.0, millet 1.0-2.0, canola 1.0-1.5, sunflower
--         0.8-1.5, soybeans 0.6-1.3, cotton 1.0-1.7, sugar cane 1.2-2.0: deep.
--         Rice 0.5-1.0, peas (dry) 0.6-1.0, lentil 0.6-0.8, beans dry 0.6-0.9,
--         beans green 0.5-0.7, sugar beet 0.7-1.2, potato 0.4-0.6, carrots
--         0.5-1.0, parsnip 0.5-1.0, beets (table) 0.6-1.0, onions (dry)
--         0.3-0.6, spinach 0.3-0.5: 1.0 m. Rye, spelt and triticale have no row:
--         1.0 m. Table 22's footnote: the larger values are for modelling water
--         stress and rainfed crops.
--   p     the depletion fraction at ETc 5 mm per day (Table 22); rice 0.20 is
--         Table 22's share of saturation (paddy crops are not judged by it);
--         no row: 0.55, the small-grain value.
CropCoefficient.TABLE = {
    wheat         = { ini = 0.15, mid = 1.10, finish = 0.15, h = 1.00, deep = true,  p = 0.55 },
    barley        = { ini = 0.15, mid = 1.10, finish = 0.15, h = 1.00, deep = true,  p = 0.55 },
    oat           = { ini = 0.15, mid = 1.10, finish = 0.15, h = 1.00, deep = true,  p = 0.55 },
    rye           = { ini = 0.15, mid = 1.10, finish = 0.25, h = 1.00, deep = false, p = 0.55 },
    spelt         = { ini = 0.15, mid = 1.10, finish = 0.25, h = 1.00, deep = false, p = 0.55 },
    triticale     = { ini = 0.15, mid = 1.10, finish = 0.25, h = 1.00, deep = false, p = 0.55 },
    maize         = { ini = 0.15, mid = 1.15, finish = 0.15, h = 2.00, deep = true,  p = 0.55 },
    sorghum       = { ini = 0.15, mid = 1.00, finish = 0.35, h = 1.50, deep = true,  p = 0.55 },
    millet        = { ini = 0.15, mid = 0.95, finish = 0.20, h = 1.50, deep = true,  p = 0.55 },
    rice          = { ini = 1.00, mid = 1.15, finish = 0.55, h = 1.00, deep = false, p = 0.20 },
    ricelonggrain = { ini = 1.00, mid = 1.15, finish = 0.55, h = 1.00, deep = false, p = 0.20 },
    canola        = { ini = 0.15, mid = 1.10, finish = 0.25, h = 0.60, deep = true,  p = 0.60 },
    sunflower     = { ini = 0.15, mid = 1.10, finish = 0.25, h = 2.00, deep = true,  p = 0.45 },
    soybean       = { ini = 0.15, mid = 1.10, finish = 0.30, h = 0.75, deep = true,  p = 0.50 },
    pea           = { ini = 0.15, mid = 1.10, finish = 0.20, h = 0.50, deep = false, p = 0.40 },
    lentil        = { ini = 0.15, mid = 1.05, finish = 0.20, h = 0.50, deep = false, p = 0.50 },
    pintobean     = { ini = 0.15, mid = 1.10, finish = 0.25, h = 0.40, deep = false, p = 0.45 },
    greenbean     = { ini = 0.15, mid = 1.00, finish = 0.80, h = 0.40, deep = false, p = 0.45 },
    cotton        = { ini = 0.15, mid = 1.10, finish = 0.45, h = 1.35, deep = true,  p = 0.65 },
    sugarbeet     = { ini = 0.15, mid = 1.15, finish = 0.50, h = 0.50, deep = false, p = 0.55 },
    sugarcane     = { ini = 0.15, mid = 1.20, finish = 0.70, h = 3.00, deep = true,  p = 0.65 },
    potato        = { ini = 0.15, mid = 1.10, finish = 0.65, h = 0.60, deep = false, p = 0.35 },
    carrot        = { ini = 0.15, mid = 0.95, finish = 0.85, h = 0.30, deep = false, p = 0.35 },
    parsnip       = { ini = 0.15, mid = 0.95, finish = 0.85, h = 0.40, deep = false, p = 0.40 },
    beetroot      = { ini = 0.15, mid = 0.95, finish = 0.85, h = 0.40, deep = false, p = 0.50 },
    onion         = { ini = 0.15, mid = 0.95, finish = 0.65, h = 0.40, deep = false, p = 0.30 },
    spinach       = { ini = 0.15, mid = 0.90, finish = 0.85, h = 0.30, deep = false, p = 0.20 },
    -- Forage (part B): these regrow after each cut, and the game sets the
    -- growth state back after a cut, so the curve runs again for each regrowth:
    -- ini just after a cut, mid at full cover. Table 17 rows: rotated grazing
    -- pasture 0.30 / 0.80-1.00 (mid 0.90, the midpoint) / 0.80; alfalfa hay and
    -- clover hay (Berseem), individual cutting periods, 0.30 / 1.15 / 1.10 and
    -- 0.30 / 1.10 / 1.05. Height (Table 12): grazing pasture 0.15-0.30 (0.225),
    -- alfalfa 0.7, clover 0.6. Root zone (Table 22): alfalfa for hay 1.0-2.0
    -- (deep), clover hay 0.6-0.9, and for grass the rye grass hay row 0.6-1.0
    -- (the game's grass is cut for hay and silage; the grazing pasture row reads
    -- 0.5-1.5). p: alfalfa 0.55, clover 0.50, grass 0.60.
    grass         = { ini = 0.30, mid = 0.90, finish = 0.80, h = 0.225, deep = false, p = 0.60, regrows = true },
    alfalfa       = { ini = 0.30, mid = 1.15, finish = 1.10, h = 0.70, deep = true,  p = 0.55, regrows = true },
    clover        = { ini = 0.30, mid = 1.10, finish = 1.05, h = 0.60, deep = false, p = 0.50, regrows = true },
}

-- Part B defaults for a crop with no row: FAO-56 Table 22's small-grain p,
-- a 1.0 m height (assumed) and the 1.0 m root zone.
CropCoefficient.DEFAULT_INPUTS = { h = 1.0, deep = false, p = 0.55 }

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

--- True when the fruit type says this state is the cut (mown) state.
local function isCutState(desc, growthState)
    if type(desc.getIsCut) == "function" then return desc:getIsCut(growthState) == true end
    return type(desc.cutStates) == "table" and desc.cutStates[growthState] == true
end

--- Kcb for one fruit in one growth state. Pure function.
--- * Growing states follow the FAO-56 curve: ini, a straight rise to mid, flat
---   mid, a straight fall to finish. The position on the curve is the progress
---   from state 1 to the ripe state, so a crop that skips a state on some
---   sowing dates still gets the correct value for each state it visits.
--- * Ripe states give finish: the harvest-ready states, or the preparable
---   states when the crop is ripe at a preparable state.
--- * A mown forage crop (grass, alfalfa, clover) in its cut state gives ini: the
---   stubble regrows.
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
    if row.regrows and isCutState(desc, growthState) then return row.ini end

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

-- ============================================================
-- Part B (#274): the crop inputs of the water use (Kcb, h, root zone, p)
-- ============================================================

-- Fruit names already logged as having no row (one line per name per session).
CropCoefficient.loggedUnknown = {}

local function logUnknown(name)
    local key = tostring(name)
    if CropCoefficient.loggedUnknown[key] then return end
    CropCoefficient.loggedUnknown[key] = true
    local d = CropCoefficient.DEFAULT_INPUTS
    local msg = string.format("Crop water: no crop row for fruit '%s'; it uses Kcb 1.0, h %.1f m, p %.2f and the 1.0 m root zone",
        key, d.h, d.p)
    if g_logManager ~= nil then
        g_logManager:devInfo("[CropStress]", msg)
    else
        print("[CropStress] " .. msg)
    end
end

--- Kcb, h, the root-zone flag and p for one fruit in one growth state. Pure.
--- h follows the crop's rise from Kcb ini to Kcb mid and is held at the row's
--- height from mid-season on (it does not shrink in the late season); it is 0
--- when Kcb is 0. The fifth value is false for a crop with no row.
---@return number kcb, number h, boolean deep, number p, boolean known
function CropCoefficient.inputsForState(name, desc, growthState)
    local kcb = CropCoefficient.forState(name, desc, growthState)
    local row = CropCoefficient.getRow(name)
    local d = CropCoefficient.DEFAULT_INPUTS
    if row == nil then
        return kcb, (kcb > 0) and d.h or 0.0, d.deep, d.p, false
    end
    local h = 0.0
    if kcb > 0 and not (row.regrows and type(growthState) == "number" and isCutState(desc, growthState)) then
        h = row.h or d.h
        local ripe = CropCoefficient.ripeState(desc)
        if ripe ~= nil and type(growthState) == "number" and growthState >= 1 and growthState < ripe
            and row.mid > row.ini then
            local progress = (growthState - 1) / (ripe - 1)
            if progress < CropCoefficient.DEV_END then
                h = h * math.max(0, math.min(1, (kcb - row.ini) / (row.mid - row.ini)))
            end
        end
    end
    return kcb, h, row.deep == true, row.p or d.p, true
end

--- The crop inputs on a field now (the same read as forField). Returns a table
--- { kcb, h, deep, p, name }. No crop: Kcb 0, h 0, not deep. A point that cannot
--- be read: Kcb 1.0 and the defaults (as forField). A crop with no row: the
--- defaults and one log line per fruit name.
function CropCoefficient.inputsForField(fieldById, fieldId)
    local d = CropCoefficient.DEFAULT_INPUTS
    local out = { kcb = 1.0, h = d.h, deep = d.deep, p = d.p, name = nil }
    if type(fieldById) ~= "table" then return out end
    local field = fieldById[fieldId]
    if type(field) ~= "table" then return out end
    local okRead, fti, growthState = pcall(readCrop, field)
    if not okRead or fti == nil then return out end
    if fti == 0 then
        out.kcb, out.h = 0.0, 0.0
        return out
    end
    if type(fti) ~= "number" or g_fruitTypeManager == nil then return out end
    local okDesc, desc = pcall(function() return g_fruitTypeManager:getFruitTypeByIndex(fti) end)
    if not okDesc or type(desc) ~= "table" then return out end
    local ok, kcb, h, deep, p, known = pcall(CropCoefficient.inputsForState, desc.name, desc, growthState)
    if not ok or type(kcb) ~= "number" or kcb ~= kcb then return out end
    out.kcb, out.h, out.deep, out.p, out.name = kcb, h, deep, p, desc.name
    if not known then logUnknown(desc.name) end
    return out
end
