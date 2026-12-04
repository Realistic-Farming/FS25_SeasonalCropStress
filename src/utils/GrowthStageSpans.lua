-- ============================================================
-- GrowthStageSpans.lua
-- Growth-stage spans written as state NAMES, resolved to the state numbers of
-- the loaded fruit type.
--
-- Why names, not numbers: a map can change the growth table of a crop, and
-- some crops skip states (base-game barley skips greenMiddle2; barley in the
-- map FS25_SalemSD_Beta3 visits only states 2, 4, 6 and 8).
-- A span from a first name to a last name matches whichever state the crop
-- visits inside it. A list of numbers can lose a full window when one state is
-- skipped.
--
-- FruitTypeDesc:getGrowthStateByName(name) returns the state number, or nil
-- when the fruit type does not define that name (Community LUADOC,
-- Fruits/FruitTypeDesc.md, and its callers in PlaceableHusbandryMeadow and
-- FruitTypeDesc.loadFromFoliageXMLFile, which all nil-check the result).
--
-- A span that does not resolve gives nil. A caller that needs all of its
-- spans (one stage table for one crop) uses resolveAll, which returns nil when
-- any span fails, so the crop gets no effect rather than a partial one.
-- ============================================================

GrowthStageSpans = GrowthStageSpans or {}

--- The state number for one name, or nil.
local function stateFor(fruitTypeDesc, name)
    if type(name) ~= "string" then return nil end
    local ok, state = pcall(fruitTypeDesc.getGrowthStateByName, fruitTypeDesc, name)
    if not ok or type(state) ~= "number" then return nil end
    return state
end

--- Resolve one span { first = "<name>", last = "<name>" }.
---@return number|nil firstState, number|nil lastState
function GrowthStageSpans.resolve(fruitTypeDesc, span)
    if type(fruitTypeDesc) ~= "table" or type(fruitTypeDesc.getGrowthStateByName) ~= "function" then
        return nil
    end
    if type(span) ~= "table" then return nil end
    local a = stateFor(fruitTypeDesc, span.first)
    local b = stateFor(fruitTypeDesc, span.last)
    if a == nil or b == nil or a > b then return nil end
    return a, b
end

--- Resolve a list of spans. Returns a new list of { first = n, last = n, span = <input> }
--- in the input order, or nil when any span does not resolve.
---@return table|nil
function GrowthStageSpans.resolveAll(fruitTypeDesc, spans)
    if type(spans) ~= "table" then return nil end
    local out = {}
    for i, span in ipairs(spans) do
        local a, b = GrowthStageSpans.resolve(fruitTypeDesc, span)
        if a == nil then return nil end
        out[i] = { first = a, last = b, span = span }
    end
    return out
end

--- The first resolved span that holds growthState, or nil.
---@return table|nil
function GrowthStageSpans.find(resolved, growthState)
    if type(resolved) ~= "table" or type(growthState) ~= "number" then return nil end
    for _, r in ipairs(resolved) do
        if growthState >= r.first and growthState <= r.last then return r end
    end
    return nil
end
