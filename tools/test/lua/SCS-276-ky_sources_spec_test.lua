--!load: src/CropStressModifier.lua
-- SCS #276: every Ky_w of the drought windows traces to a source row, or is listed as an estimate.
--
-- THE SOURCE ROWS below are typed in from the two FAO tables (read 2026-12-10):
--   FAO Water Reports 22, Table 1 and FAO "Yield response to water", Table 2 / Figure 1
--   (fao.org/4/Y3655E/y3655e04.htm, fao.org/4/i2800e/i2800e02.pdf): the FAO-33 stage values,
--   columns Tr.0111 initial, Tr.1011 development, Tr.1101 mid-season, Tr.1110 late. A blank
--   cell is nil. Maize: Figure 1 names the stages vegetative 0.40, flowering 1.50, yield
--   formation 0.50, ripening 0.20.
--   FAO-56 Table 24 (fao.org/4/x0490e/x0490e0e.htm): the seasonal Ky.
-- The WINDOW STAGES a crop's drought window covers (stem extension to the end of grain fill,
-- #258) are the decided mapping of the part D proposal (#276): the Ky_w is the mean of the
-- listed stage values.
-- Not covered: that the mapping of a game growth state to a FAO stage is right (a design
-- choice, not a source value).
local function mean(list) local s = 0 for _, v in ipairs(list) do s = s + v end return s / #list end

-- crop key -> the stage values the window covers (mean = Ky_w)
local STAGE = {
    wheat     = { 0.60, 0.50 },   -- winter wheat Tr.1011, Tr.1101
    spelt     = { 0.60, 0.50 },   -- a wheat species, read as winter wheat
    maize     = { 1.50, 0.50 },   -- flowering, yield formation
    soybean   = { 0.80, 1.00 },   -- Tr.1011, Tr.1101
    sunflower = { 1.00, 0.80 },   -- Tr.1011, Tr.1101
    potato    = { 0.70 },         -- Tr.1101 (Tr.1011 is blank in the table)
    pintobean = { 1.10, 0.75 },   -- bean Tr.1011, Tr.1101
    greenbean = { 1.10, 0.75 },
    cotton    = { 0.50 },         -- Tr.1011 (Tr.1101 blank)
    sugarcane = { 0.50, 0.50 },   -- Tr.1011, Tr.1101
}
local SEASONAL = { sugarbeet = 1.0, sorghum = 0.9, pea = 1.15, onion = 1.1, alfalfa = 1.1 }   -- Table 24
local ESTIMATE = {
    barley = 0.55, oat = 0.55, rye = 0.55, triticale = 0.55,   -- as winter wheat
    millet = 0.9,                                             -- as sorghum
    canola = 1.0, buckwheat = 1.0, hemp = 1.0, miscanthus = 1.0, poplar = 1.0, lentil = 1.0,
    clover = 1.0, mint = 1.0, carrot = 1.0, parsnip = 1.0, beetroot = 1.0, spinach = 1.0,
}

local W = CropStressModifier.CROP_WINDOWS
local byBasis, total = { stage = 0, seasonal = 0, estimate = 0, forage = 0, none = 0 }, 0
for name, w in pairs(W) do
    total = total + 1
    T.ok("ky basis of " .. name .. " is named", byBasis[w.kyBasis] ~= nil, tostring(w.kyBasis))
    if byBasis[w.kyBasis] ~= nil then byBasis[w.kyBasis] = byBasis[w.kyBasis] + 1 end
    if w.kyBasis == "stage" then
        T.ok(name .. " has stage source rows", STAGE[name] ~= nil)
        if STAGE[name] then T.near(name .. " Ky_w is the mean of its source stage values", w.ky, mean(STAGE[name]), 1e-9) end
    elseif w.kyBasis == "seasonal" then
        T.near(name .. " Ky_w is FAO-56 Table 24", w.ky, SEASONAL[name] or -1, 1e-9)
    elseif w.kyBasis == "estimate" then
        T.near(name .. " Ky_w is the listed estimate", w.ky, ESTIMATE[name] or -1, 1e-9)
    end
end
T.eq("35 windows", total, 35)
T.eq("10 crops from FAO-33 stage values", byBasis.stage, 10)
T.eq("5 crops from the FAO-56 seasonal value", byBasis.seasonal, 5)
T.eq("17 crops with no FAO-33 value are an estimate", byBasis.estimate, 17)
T.eq("grass is the forage decision", byBasis.forage, 1)
T.eq("rice and long-grain rice take no part D loss", byBasis.none, 2)
T.eq("rice ky 0", W.rice.ky + W.ricelonggrain.ky, 0)
T.eq("grass 0.45", W.grass.ky, 0.45)
