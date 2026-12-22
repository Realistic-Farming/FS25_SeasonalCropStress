-- ============================================================
-- ForageLedger.lua (#262): a forage field mowed in parts keeps one drought stress per part
--
-- THE WATER MODEL (part D, #293). A field keeps two sums for its crop's drought window, in
-- mm: sumTp (potential transpiration) and sumD (the shortfall x Ky x m); its loss is
-- sumD / max(sumTp, floor), at most the cap, and fieldStress is that loss over the cap.
-- The water is the field's (one soil), but the growth state is not: so each part keeps
-- ITS OWN pair of sums (tp, d, and a forced flag), and each hour adds the field's Tp and
-- shortfall to the sums of a part whose own state is inside the drought window
-- (CropStressModifier:droughtHour). A part's stress is stressOfSums(tp, d, forced).
--
-- WHY. The stress hour reads ONE point of a field (field.posX/posZ, the label; #266). Cut
-- grass regrows (cut 5 -> greenSmall 2) at the end of the growth period it was cut in,
-- while standing grass at harvestReady 4 does not change until late autumn
-- (data/foliage/grass/grass.xml). So when a player mows part of a field, a period ends,
-- and the player mows the rest, one point cannot hold the drought stress of both parts:
--   * label mowed first: it regrows, a reset at the label clears the stress of the whole
--     field, and the rest is mowed with no drought loss;
--   * label left standing: no reset and no new stress at the label; the mowed part
--     regrows and its next cut is charged the old cycle's stress again.
-- A fix needs the position of each cut. Only the cut hooks have it.
--
-- WHAT. On a forage field (CropStressModifier.MOWER_FORAGE, a fruit that regrows), the
-- first marked cut splits the field into cohorts:
--   S0  the standing grass: the field's sums until then, sampled at an unmarked cell;
--   Ck  the cells cut in one growth step: a new cycle with no sums (stress 0), sampled at
--       one of its own cells.
-- The field is seen as 4 m x 4 m cells on a world grid (cell index floor(x / 4), signed).
-- A cut marks a cell when the state at the cell centre goes from harvest-ready to cut.
-- Each hour every cohort reads its sample, resets its sums after its own regrowth (a cut
-- state, then a lower state), and adds the field's water of the hour to its sums when its
-- own growth state is inside the drought window.
-- A cut is charged the stress of the part it cuts (rule 5, in beforeCut). The field's
-- published stress (fieldStress, read by the HUD, PDA, Market Dynamics and Soil
-- Fertilizer) is the area-weighted stress of the parts that are ready to cut.
-- When one cohort is left, the field is one part again.
--
-- The ledger runs on the server only, while SCS is on and the release-gate row of the
-- mower loss (forage_mower_loss) is live. It is saved with the field rows of both save
-- surfaces and installed by the restore barrier next to the sums. While a field is in
-- parts, the field's own sumTp and sumD hold the area-weighted mean of the parts' sums
-- (mirror), so a save read without the ledger, or land that is no longer owned, gives
-- one part with that mean.
-- ============================================================

ForageLedger = ForageLedger or {}

ForageLedger.CELL = 4                -- metres per cell side
ForageLedger.FOLD_SHARE = 0.02       -- a cohort under this share of the field can fold
ForageLedger.MIN_SHOWN_SHARE = 0.02  -- a ready cohort counts in the shown value from this share
ForageLedger.MERGE_EPS = 0.001       -- cohorts this close in stress (and in one state) merge
ForageLedger.MAX_CANDIDATES = 16     -- grid points tried for a sample

local function csLog(msg)
    if g_logManager ~= nil then
        g_logManager:devInfo("[CropStress]", msg)
    else
        print("[CropStress] " .. tostring(msg))
    end
end

local floor = math.floor
local CELL = ForageLedger.CELL

local function cellOf(v) return floor(v / CELL) end
local function centreOf(c) return c * CELL + CELL / 2 end
local function cellKey(cx, cz) return cx .. ":" .. cz end

-- ---- engine reads -------------------------------------------------------------------

ForageLedger._probe = nil

--- The fruit and growth state at a world point: fruitTypeIndex (0 = no crop), growthState;
--- nil when the point cannot be read. FieldState.new():update(x, z) is the engine's own
--- point read (FieldManager uses it at 0.5 m cells; #266 uses it at the label).
function ForageLedger.readAt(x, z)
    if FieldState == nil or type(FieldState.new) ~= "function" then return nil end
    local st = ForageLedger._probe
    if st == nil then
        local ok, made = pcall(FieldState.new)
        if not ok or type(made) ~= "table" then return nil end
        st = made
        ForageLedger._probe = st
    end
    local ok = pcall(st.update, st, x, z)
    if not ok then
        ForageLedger._probe = nil
        return nil
    end
    if st.isValid == false then return nil end
    return st.fruitTypeIndex, st.growthState
end

local function fruitDesc(fti)
    if g_fruitTypeManager == nil or type(fti) ~= "number" or fti == 0 then return nil end
    return g_fruitTypeManager:getFruitTypeByIndex(fti)
end

--- A harvest-ready state: from minHarvestingGrowthState to maxHarvestingGrowthState, the
--- states the foliage XML marks isHarvestReady (FruitTypeDesc loader). Grass: 3 and 4.
function ForageLedger.isReady(fti, gs)
    local d = fruitDesc(fti)
    if d == nil or type(gs) ~= "number" or gs <= 0 then return false end
    if ForageLedger.isCut(fti, gs) then return false end
    local lo, hi = d.minHarvestingGrowthState, d.maxHarvestingGrowthState
    return type(lo) == "number" and type(hi) == "number" and lo > 0 and gs >= lo and gs <= hi
end

--- A cut state: in cutStates (FruitTypeDesc:getIsCut), or the rolled-cut state (grass
--- cutRolled 6 is not in cutStates).
function ForageLedger.isCut(fti, gs)
    local d = fruitDesc(fti)
    if d == nil or type(gs) ~= "number" then return false end
    if type(d.rolledCutState) == "number" and d.rolledCutState ~= 0 and gs == d.rolledCutState then return true end
    return type(d.cutStates) == "table" and d.cutStates[gs] ~= nil
end

--- A fruit the ledger splits: a forage crop that takes the mower loss and regrows.
function ForageLedger.isForage(fti)
    local d = fruitDesc(fti)
    if d == nil or d.regrows ~= true then return false end
    return CropStressModifier ~= nil and CropStressModifier.isMowerForage ~= nil and CropStressModifier.isMowerForage(fti)
end

-- ---- where the ledger runs ----------------------------------------------------------

local function stressModifier()
    local mgr = g_cropStressManager
    if mgr == nil or not mgr.isInitialized then return nil end
    return mgr.stressModifier, mgr
end

--- The ledger runs on the server, with SCS on and the mower-loss gate row live.
function ForageLedger.isLive()
    if g_server == nil then return false end
    local sm, mgr = stressModifier()
    if sm == nil then return false end
    if mgr.isSwitchedOff ~= nil and mgr:isSwitchedOff() then return false end
    if ReleaseGate ~= nil and type(ReleaseGate.isSystemLive) == "function" and CropStressModifier ~= nil
       and not ReleaseGate.isSystemLive(CropStressModifier.MOWER_RELEASE_ROW) then
        return false
    end
    return true
end

local function ledgers(sm)
    sm.forageLedger = sm.forageLedger or {}
    return sm.forageLedger
end

function ForageLedger.get(sm, fieldId)
    if sm == nil or sm.forageLedger == nil then return nil end
    return sm.forageLedger[fieldId]
end

--- Drop a field's ledger (every other writer of fieldStress calls this first: the
--- restore barrier, csForceStress, resetStress).
function ForageLedger.clear(sm, fieldId)
    if sm == nil then return end
    if sm.forageLedger ~= nil then sm.forageLedger[fieldId] = nil end
end

-- ---- geometry -----------------------------------------------------------------------

local function pointInPolygon(px, pz, vx, vz, n)
    local inside = false
    local j = n
    for i = 1, n do
        local xi, zi, xj, zj = vx[i], vz[i], vx[j], vz[j]
        if ((zi > pz) ~= (zj > pz)) and (px < (xj - xi) * (pz - zi) / (zj - zi) + xi) then
            inside = not inside
        end
        j = i
    end
    return inside
end

local function polygonArea(vx, vz, n)
    local a = 0
    local j = n
    for i = 1, n do
        a = a + (vx[j] + vx[i]) * (vz[j] - vz[i])
        j = i
    end
    return math.abs(a) / 2
end

-- The field polygon and its area on the cell grid: every cell whose centre is inside
-- counts 16 m2, so the areas of the parts add up to the field's exactly. The node walk
-- first; the engine's density-map polygon when the walk fails (as SoilMoistureSystem does).
ForageLedger._polygons = setmetatable({}, { __mode = "k" })

local function polygonOf(field)
    local cached = ForageLedger._polygons[field]
    if cached ~= nil then return cached end
    local poly = ForageLedger._buildPolygon(field)
    if poly ~= nil then ForageLedger._polygons[field] = poly end
    return poly
end

function ForageLedger._buildPolygon(field)
    local mgr = g_cropStressManager
    local soil = mgr ~= nil and mgr.soilSystem or nil
    if soil == nil then return nil end
    local vx, vz, n
    if type(soil.getFieldPolygonWorld) == "function" then
        local ok, a, b, c = pcall(soil.getFieldPolygonWorld, soil, field)
        if ok then vx, vz, n = a, b, c end
    end
    if (vx == nil or type(n) ~= "number" or n < 3) and type(soil._engineFieldPolygon) == "function" then
        local ok, a, b, c = pcall(soil._engineFieldPolygon, soil, field)
        if ok then vx, vz, n = a, b, c end
    end
    if vx == nil or type(n) ~= "number" or n < 3 then return nil end
    local minX, maxX, minZ, maxZ = math.huge, -math.huge, math.huge, -math.huge
    for i = 1, n do
        minX, maxX = math.min(minX, vx[i]), math.max(maxX, vx[i])
        minZ, maxZ = math.min(minZ, vz[i]), math.max(maxZ, vz[i])
    end
    local inside = 0
    for cx = cellOf(minX), cellOf(maxX) do
        for cz = cellOf(minZ), cellOf(maxZ) do
            if pointInPolygon(centreOf(cx), centreOf(cz), vx, vz, n) then inside = inside + 1 end
        end
    end
    return { vx = vx, vz = vz, n = n, area = inside * CELL * CELL }
end

local function insideField(L, x, z)
    return pointInPolygon(x, z, L.poly.vx, L.poly.vz, L.poly.n)
end

-- Cells whose centre lies inside the parallelogram start S, width corner W, height corner H.
local function cellsInParallelogram(xs, zs, xw, zw, xh, zh)
    local ux, uz = xw - xs, zw - zs
    local vx, vz = xh - xs, zh - zs
    local det = ux * vz - uz * vx
    if det == 0 then return {} end
    local x4, z4 = xw + xh - xs, zw + zh - zs
    local minX, maxX = math.min(xs, xw, xh, x4), math.max(xs, xw, xh, x4)
    local minZ, maxZ = math.min(zs, zw, zh, z4), math.max(zs, zw, zh, z4)
    local out = {}
    for cx = cellOf(minX), cellOf(maxX) do
        for cz = cellOf(minZ), cellOf(maxZ) do
            local px, pz = centreOf(cx) - xs, centreOf(cz) - zs
            local a = (px * vz - pz * vx) / det
            local b = (ux * pz - uz * px) / det
            if a >= 0 and a <= 1 and b >= 0 and b <= 1 then out[#out + 1] = { cx = cx, cz = cz } end
        end
    end
    return out
end

-- ---- cohorts ------------------------------------------------------------------------

-- `sums`: nil (a new cycle, no sums) or { tp, d, forced } (the field's sums, for S0).
local function newCohort(L, sums, lgs, opened)
    local id = L.nextId
    L.nextId = id + 1
    -- opened: the cohort of the cells cut in the current growth step. It closes for good
    -- when its sample first reads a state that is not cut (the step has ended).
    L.cohorts[id] = { tp = sums and sums.tp or 0, d = sums and sums.d or 0, forced = sums and sums.forced or nil,
        lgs = lgs, opened = opened == true }
    L.order[#L.order + 1] = id
    return id
end

local function removeCohort(L, id)
    L.cohorts[id] = nil
    for i = #L.order, 1, -1 do
        if L.order[i] == id then table.remove(L.order, i) end
    end
end

local function cohortCount(L)
    local n = 0
    for _ in pairs(L.cohorts) do n = n + 1 end
    return n
end

--- The stress (0..1, a share of the cap) of one cohort, from its own sums.
local function stressOf(sm, c)
    return sm:stressOfSums(c.tp, c.d, c.forced)
end
ForageLedger.cohortStress = stressOf

local function resetSums(c)
    c.tp, c.d, c.forced = 0, 0, nil
end

-- Candidate sample cells for S0: the label, then up to 16 grid points inside the field
-- polygon. Only cells no cut has marked qualify.
local function s0Candidates(sm, L, field, fieldId)
    local list = {}
    local rx, rz = field.posX, field.posZ
    if type(rx) == "number" and type(rz) == "number" then list[#list + 1] = { cx = cellOf(rx), cz = cellOf(rz) } end
    local vx, vz, n = L.poly.vx, L.poly.vz, L.poly.n
    local minX, maxX, minZ, maxZ = math.huge, -math.huge, math.huge, -math.huge
    for i = 1, n do
        minX, maxX = math.min(minX, vx[i]), math.max(maxX, vx[i])
        minZ, maxZ = math.min(minZ, vz[i]), math.max(maxZ, vz[i])
    end
    for i = 1, 4 do
        for j = 1, 4 do
            local x = minX + (i - 0.5) * (maxX - minX) / 4
            local z = minZ + (j - 0.5) * (maxZ - minZ) / 4
            local cx, cz = cellOf(x), cellOf(z)
            if insideField(L, centreOf(cx), centreOf(cz)) then list[#list + 1] = { cx = cx, cz = cz } end
            if #list > ForageLedger.MAX_CANDIDATES then return list end
        end
    end
    return list
end

local function setSample(L, id, cx, cz)
    local c = L.cohorts[id]
    if c == nil then return end
    c.sx, c.sz = cx, cz
end

-- S0's sample: the first unmarked candidate (nil if none).
local function moveS0Sample(sm, L, field, fieldId)
    for _, cand in ipairs(s0Candidates(sm, L, field, fieldId)) do
        if L.cells[cellKey(cand.cx, cand.cz)] == nil then
            setSample(L, L.s0, cand.cx, cand.cz)
            return true
        end
    end
    setSample(L, L.s0, nil, nil)
    return false
end

-- Ck's sample: another cell of Ck (the lowest key, so the choice does not depend on the
-- table order), or nil.
local function moveCohortSample(L, id, notKey)
    local best
    for k, cell in pairs(L.cells) do
        if cell.c == id and k ~= notKey and (best == nil or k < best.k) then best = { k = k, cx = cell.cx, cz = cell.cz } end
    end
    if best ~= nil then setSample(L, id, best.cx, best.cz) else setSample(L, id, nil, nil) end
    return best ~= nil
end

-- The open cohort: the newest cohort, opened by a cut, while its sample reads a cut or
-- rolled-cut state (the step it was cut in has not ended), read live and kept for one
-- frame. A cohort that has read another state once is closed for good: a regrown part
-- that is cut again starts a new cohort.
local function openCohort(L)
    local id = L.order[#L.order]
    if id == nil or id == L.s0 or not L.cohorts[id].opened then return nil end
    local stamp = g_currentMission ~= nil and g_currentMission.time or 0
    if L._openStamp == stamp and L._openId ~= nil then return L._openId ~= false and L._openId or nil end
    local c = L.cohorts[id]
    local open = false
    if c.sx == nil then
        open = id
    else
        local fti, gs = ForageLedger.readAt(centreOf(c.sx), centreOf(c.sz))
        if fti ~= nil and fti == L.fti and ForageLedger.isCut(fti, gs) then open = id
        elseif fti ~= nil then c.opened = false end
    end
    L._openStamp, L._openId = stamp, open
    return open or nil
end

-- Split a field: the standing cohort S0 takes the field's stress so far.
local function startSplit(sm, fieldId, field, fti, standingGs, poly)
    poly = poly or polygonOf(field)
    if poly == nil or poly.area <= 0 then return nil end
    local L = { fti = fti, nextId = 1, order = {}, cohorts = {}, cells = {}, poly = poly }
    -- The split starts after the first marked cut, when the label may be cut already.
    -- S0's last state is the standing state: the state the first marked cell had before
    -- the cut (harvest-ready).
    L.s0 = newCohort(L, { tp = sm.sumTp[fieldId], d = sm.sumD[fieldId], forced = sm.forced[fieldId] }, standingGs)
    ledgers(sm)[fieldId] = L
    moveS0Sample(sm, L, field, fieldId)
    return L
end

-- Mark one cell as cut in this step (rules 2 to 4).
local function markCell(sm, cell, gsAfter)
    local mgr = g_cropStressManager
    local fieldId = cell.fid
    local field = fieldId ~= nil and mgr.fieldById ~= nil and mgr.fieldById[fieldId] or nil
    if field == nil then return end
    local L = ForageLedger.get(sm, fieldId)
    if L == nil then
        -- Only a field whose own crop (at its read point) is the cut fruit splits. A second
        -- field of another crop on the same farmland never starts a ledger here.
        local fti = CropStressModifier.readFieldCrop(field)
        if fti ~= cell.fti then return end
        local poly = polygonOf(field)
        if poly == nil or poly.area <= 0
           or not pointInPolygon(centreOf(cell.cx), centreOf(cell.cz), poly.vx, poly.vz, poly.n) then
            return
        end
        L = startSplit(sm, fieldId, field, cell.fti, cell.gs, poly)
        if L == nil then return end
    end
    if L.fti ~= cell.fti then return end
    -- A cell of another field on the same farmland is not marked: the kept field's
    -- polygon holds the parts (the one-field-per-farmland limit of today stays).
    if not insideField(L, centreOf(cell.cx), centreOf(cell.cz)) then return end
    local key = cellKey(cell.cx, cell.cz)
    local open = openCohort(L)
    if open == nil then
        open = newCohort(L, nil, gsAfter, true)
        setSample(L, open, cell.cx, cell.cz)
        L._openStamp, L._openId = nil, nil
    end
    local entry = L.cells[key]
    local prev = entry ~= nil and entry.c or L.s0
    if prev == open then return end
    -- The centre was never cut: its grass comes from the prior, not from the label's mark.
    if cell.behindLabel and entry ~= nil then prev = entry.p or prev end
    L.cells[key] = { cx = cell.cx, cz = cell.cz, c = open, p = prev }
    -- A cohort whose sample this cell was moves its sample before the next hour.
    for id, c in pairs(L.cohorts) do
        if id ~= open and c.sx == cell.cx and c.sz == cell.cz then
            if id == L.s0 then moveS0Sample(sm, L, field, fieldId) else moveCohortSample(L, id, key) end
        end
    end
    if L.cohorts[open].sx == nil then setSample(L, open, cell.cx, cell.cz) end
end

-- ---- the cut hooks ------------------------------------------------------------------

-- Whether this is the label's cell and the label point is not harvest-ready (cut, or
-- regrowing). Asked of a cell whose centre is ready: a pass cut the label point and not
-- (or not yet) the centre, so a mark on the cell can be for the label alone, and the grass
-- at its centre is then still the prior's.
local function labelAhead(field, cx, cz, fruit)
    if field == nil or type(field.posX) ~= "number" or type(field.posZ) ~= "number" then return false end
    if cellOf(field.posX) ~= cx or cellOf(field.posZ) ~= cz then return false end
    local fti, gs = ForageLedger.readAt(field.posX, field.posZ)
    return fti == fruit and not ForageLedger.isReady(fti, gs)
end

--- Before a cut (mower, cutter or mulcher) of the parallelogram S, W, H: read the state at
--- the centre of every cell in it, and find the cohort the cut is charged to (rule 5).
--- `fruit` is the mower's cut fruit, or nil (cutter, mulcher: the fruit read at the centre).
--- Returns nil when there is nothing to do.
function ForageLedger.beforeCut(fruit, xs, zs, xw, zw, xh, zh)
    if not ForageLedger.isLive() then return nil end
    local sm = stressModifier()
    local mx, mz = (xw + xh) / 2, (zw + zh) / 2
    local ftiX, gsX = ForageLedger.readAt(centreOf(cellOf(mx)), centreOf(cellOf(mz)))
    local useFruit = fruit or ftiX
    if useFruit == nil or not ForageLedger.isForage(useFruit) then return nil end
    local pre = { fruit = useFruit, cells = {} }
    local mgr = g_cropStressManager
    for _, cell in ipairs(cellsInParallelogram(xs, zs, xw, zw, xh, zh)) do
        local fti, gs = ForageLedger.readAt(centreOf(cell.cx), centreOf(cell.cz))
        if fti == useFruit and ForageLedger.isReady(fti, gs) then
            cell.fti, cell.gs = fti, gs
            cell.fid = CropStressModifier.getFieldIdAtPosition(centreOf(cell.cx), centreOf(cell.cz))
            cell.behindLabel = labelAhead(mgr.fieldById ~= nil and mgr.fieldById[cell.fid] or nil, cell.cx, cell.cz, useFruit)
            pre.cells[#pre.cells + 1] = cell
        end
    end
    -- The label point of the field. The one-part field hour reads this exact point, which a
    -- narrow pass can cut without covering its cell's centre: then its cell is marked too.
    -- The mark does not always last: a part under 2 % that reads the same state as another
    -- part folds into it at the next hour.
    local fieldAt = CropStressModifier.getFieldIdAtPosition(mx, mz)
    local field = fieldAt ~= nil and mgr.fieldById ~= nil and mgr.fieldById[fieldAt] or nil
    -- The density-map pixel under the label can be cut while the label point itself is
    -- just outside the footprint, so the test uses the footprint's box grown by 1 m.
    local x4, z4 = xw + xh - xs, zw + zh - zs
    local nearLabel = field ~= nil and type(field.posX) == "number" and type(field.posZ) == "number"
        and field.posX >= math.min(xs, xw, xh, x4) - 1 and field.posX <= math.max(xs, xw, xh, x4) + 1
        and field.posZ >= math.min(zs, zw, zh, z4) - 1 and field.posZ <= math.max(zs, zw, zh, z4) + 1
    if nearLabel then
        local fti, gs = ForageLedger.readAt(field.posX, field.posZ)
        if fti == useFruit and ForageLedger.isReady(fti, gs) then
            pre.label = { cx = cellOf(field.posX), cz = cellOf(field.posZ), fti = fti, gs = gs, fid = fieldAt,
                x = field.posX, z = field.posZ }
        end
    end
    -- The charge (rule 5): the cell X under the parallelogram centre. If X's centre was
    -- harvest-ready before this call, the cut is X's own cohort; otherwise its prior, or its
    -- own cohort when the prior was cleared (X's part was ready again since its mark). In the
    -- label's cell with the label point not ready, the centre counts as not ready (labelAhead).
    local fieldId = CropStressModifier.getFieldIdAtPosition(mx, mz)
    local L = fieldId ~= nil and ForageLedger.get(sm, fieldId) or nil
    if L ~= nil then
        local entry = L.cells[cellKey(cellOf(mx), cellOf(mz))]
        local ready = ftiX == useFruit and ForageLedger.isReady(ftiX, gsX)
            and not labelAhead(field, cellOf(mx), cellOf(mz), useFruit)
        local id
        if ready then id = entry ~= nil and entry.c or L.s0
        else id = entry ~= nil and (entry.p or entry.c) or L.s0 end
        pre.charge = { fieldId = fieldId, cohort = id }
    end
    return pre
end

--- After the cut: mark every read cell whose centre went from harvest-ready to cut.
function ForageLedger.afterCut(pre, changedArea)
    if pre == nil or (#pre.cells == 0 and pre.label == nil) then return end
    if type(changedArea) == "number" and changedArea <= 0 then return end
    local sm = stressModifier()
    if sm == nil then return end
    for _, cell in ipairs(pre.cells) do
        local fti, gs = ForageLedger.readAt(centreOf(cell.cx), centreOf(cell.cz))
        if fti == cell.fti and ForageLedger.isCut(fti, gs) then markCell(sm, cell, gs) end
    end
    local label = pre.label
    if label ~= nil then
        local fti, gs = ForageLedger.readAt(label.x, label.z)
        if fti == label.fti and ForageLedger.isCut(fti, gs) then markCell(sm, label, gs) end
    end
end

--- The stress a cut is charged: the cohort found before the cut (rule 5). Its prior or S0
--- may be gone (merged or removed) by then: S0, else nil (no charge from the ledger).
function ForageLedger.chargeStress(sm, charge)
    if charge == nil or charge.cohort == nil then return nil end
    local L = ForageLedger.get(sm, charge.fieldId)
    if L == nil then return nil end
    local c = L.cohorts[charge.cohort] or L.cohorts[L.s0]
    return c ~= nil and stressOf(sm, c) or nil
end

-- ---- the hour -----------------------------------------------------------------------

-- A cohort's area in m2: its marked cells whose centre is inside the field polygon. S0:
-- the field area minus all marked cells inside it, never below 0.
local function areas(L)
    local a, marked = {}, 0
    for id in pairs(L.cohorts) do a[id] = 0 end
    -- Only cells inside the polygon are ever marked (markCell), so every cell counts.
    for _, cell in pairs(L.cells) do
        if a[cell.c] ~= nil then
            a[cell.c] = a[cell.c] + CELL * CELL
            marked = marked + CELL * CELL
        end
    end
    a[L.s0] = math.max(0, L.poly.area - marked)
    return a
end

-- Move every reference to cohort `from` onto `to` (S0 has no cells: a cell moved onto S0
-- is unmarked again), then remove `from`.
local function foldInto(L, from, to)
    for k, cell in pairs(L.cells) do
        if cell.p == from then cell.p = to end
        if cell.c == from then
            if to == L.s0 then L.cells[k] = nil else cell.c = to end
        end
        if L.cells[k] ~= nil and cell.p == cell.c then cell.p = nil end
    end
    if from == L.s0 then
        L.s0 = to
        -- The new S0 keeps its cells as standing grass: they are unmarked now.
        for k, cell in pairs(L.cells) do if cell.c == to then L.cells[k] = nil end end
    end
    removeCohort(L, from)
end

local function referencedAsPrior(L, id)
    for _, cell in pairs(L.cells) do if cell.p == id then return true end end
    return false
end

--- One SCS hour for a split field (rules 6 to 11). Returns false when the ledger was
--- dropped and the caller must run the unsplit hour instead.
function ForageLedger.processHour(sm, field, fieldId, hours)
    local L = ForageLedger.get(sm, fieldId)
    if L == nil then return false end
    local fruit = fruitDesc(L.fti)
    local cropName = fruit ~= nil and type(fruit.name) == "string" and fruit.name:lower() or nil
    local readable, foreign = 0, 0
    local ids = {}
    for _, id in ipairs(L.order) do ids[#ids + 1] = id end
    for _, id in ipairs(ids) do
        local c = L.cohorts[id]
        if c ~= nil then
            if c.sx == nil then
                if id == L.s0 then moveS0Sample(sm, L, field, fieldId) else moveCohortSample(L, id) end
            end
            local fti, gs
            if c.sx ~= nil then fti, gs = ForageLedger.readAt(centreOf(c.sx), centreOf(c.sz)) end
            if fti ~= nil and fti ~= L.fti then
                -- Rule 7: try the other candidates before a reset.
                local found = false
                if id == L.s0 then
                    for _, cand in ipairs(s0Candidates(sm, L, field, fieldId)) do
                        if L.cells[cellKey(cand.cx, cand.cz)] == nil then
                            local f2, g2 = ForageLedger.readAt(centreOf(cand.cx), centreOf(cand.cz))
                            if f2 == L.fti then setSample(L, id, cand.cx, cand.cz); fti, gs, found = f2, g2, true; break end
                        end
                    end
                else
                    local tried = 0
                    for _, cell in pairs(L.cells) do
                        if cell.c == id and tried < ForageLedger.MAX_CANDIDATES then
                            tried = tried + 1
                            local f2, g2 = ForageLedger.readAt(centreOf(cell.cx), centreOf(cell.cz))
                            if f2 == L.fti then setSample(L, id, cell.cx, cell.cz); fti, gs, found = f2, g2, true; break end
                        end
                    end
                end
                if not found then
                    foreign = foreign + 1
                    resetSums(c)
                    c.lgs = nil
                    fti = nil
                end
            end
            if fti ~= nil and fti == L.fti then
                readable = readable + 1
                if not ForageLedger.isCut(L.fti, gs) then c.opened = false end
                -- #264's rule, as the maintainer narrowed it: a cut state, then a lower
                -- state, is the regrowth of this part; its stress starts again.
                if c.lgs ~= nil and ForageLedger.isCut(L.fti, c.lgs) and gs < c.lgs then
                    resetSums(c)
                end
                c.lgs = gs
                -- A part that is ready to cut again is its own: its cells' priors go.
                if ForageLedger.isReady(L.fti, gs) then
                    for _, cell in pairs(L.cells) do if cell.c == id then cell.p = nil end end
                end
                -- The field's water of this hour, added to this part's sums when its own
                -- state is in the drought window.
                if cropName ~= nil then
                    local tp, dAdd = sm:droughtHour(cropName, gs, fieldId)
                    if tp ~= nil then
                        c.tp = c.tp + tp
                        c.d = c.d + dAdd
                    end
                end
            end
        end
    end
    -- Every cohort reads another crop or none: the field was re-sown or ploughed.
    if readable == 0 and foreign > 0 then
        sm:clearDrought(fieldId)
        sm.lastFruitTypeIndex[fieldId] = nil
        return false
    end
    -- Rule 8: merge cohorts in one state and within MERGE_EPS (the newer into the older).
    local merged = true
    while merged do
        merged = false
        for i = 1, #L.order do
            for j = i + 1, #L.order do
                local a, b = L.cohorts[L.order[i]], L.cohorts[L.order[j]]
                if a ~= nil and b ~= nil and a.lgs ~= nil and a.lgs == b.lgs and math.abs(stressOf(sm, a) - stressOf(sm, b)) <= ForageLedger.MERGE_EPS then
                    local keep, drop = L.order[i], L.order[j]
                    if drop == L.s0 then keep, drop = drop, keep end
                    -- The merged part keeps the OLDER part's sums (a, order i), also when the
                    -- standing part S0, which stays the identity of the merged part, is the
                    -- newer one. A forced flag of either part stays.
                    local cKeep = L.cohorts[keep]
                    do
                        local forced = a.forced or b.forced
                        cKeep.tp, cKeep.d, cKeep.forced = a.tp, a.d, forced
                    end
                    foldInto(L, drop, keep)
                    merged = true
                    break
                end
            end
            if merged then break end
        end
    end
    -- Rule 9: a cohort under 2 % of the field folds into the largest when both read one state.
    local a = areas(L)
    local total = L.poly.area
    local largest
    for id in pairs(L.cohorts) do if largest == nil or a[id] > a[largest] then largest = id end end
    for _, id in ipairs({ unpack(L.order) }) do
        local c, big = L.cohorts[id], L.cohorts[largest]
        if c ~= nil and id ~= largest and big ~= nil and a[id] > 0 and a[id] < ForageLedger.FOLD_SHARE * total
           and c.lgs ~= nil and c.lgs == big.lgs then
            foldInto(L, id, largest)
        end
    end
    -- Rule 11: a cohort with no area, no sample and no cell naming it as prior goes.
    a = areas(L)
    for _, id in ipairs({ unpack(L.order) }) do
        local c = L.cohorts[id]
        if c ~= nil and cohortCount(L) > 1 and (a[id] or 0) <= 0 and not referencedAsPrior(L, id) then
            local hasCells = false
            for _, cell in pairs(L.cells) do if cell.c == id then hasCells = true; break end end
            if not hasCells and (id == L.s0 or c.sx == nil) then
                removeCohort(L, id)
                if id == L.s0 then
                    -- No standing grass is left: the largest part becomes the one whose
                    -- cells count as unmarked.
                    local nextS0
                    for other in pairs(L.cohorts) do
                        if nextS0 == nil or (a[other] or 0) > (a[nextS0] or 0) then nextS0 = other end
                    end
                    L.s0 = nextS0
                    for k, cell in pairs(L.cells) do
                        if cell.c == nextS0 then L.cells[k] = nil end
                    end
                end
            end
        end
    end
    -- One cohort left: the field is one part again. The whole field, the label included,
    -- is that part (merges and folds join parts only in one growth state), so the field
    -- hour reads the label again.
    if cohortCount(L) == 1 then
        local c = L.cohorts[L.order[1]]
        sm.sumTp[fieldId], sm.sumD[fieldId], sm.forced[fieldId] = c.tp, c.d, c.forced
        sm.lastFruitTypeIndex[fieldId] = L.fti
        ledgers(sm)[fieldId] = nil
        sm:refreshStress(fieldId)
        return true
    end
    -- The field's own sums follow the parts (mirror), then rule 10: the published stress.
    ForageLedger.mirror(sm, fieldId, L)
    sm.lastFruitTypeIndex[fieldId] = L.fti
    sm:refreshStress(fieldId)
    return true
end

--- Rule 10: the area-weighted stress of the cohorts that read harvest-ready and hold at
--- least 2 % of the field; if none, of every cohort with area; with no area at all, S0's.
function ForageLedger.published(sm, L)
    local a = areas(L)
    local total = L.poly.area
    local function mean(filter)
        local sum, w = 0, 0
        for id, c in pairs(L.cohorts) do
            if (a[id] or 0) > 0 and filter(id, c) then
                sum = sum + stressOf(sm, c) * a[id]
                w = w + a[id]
            end
        end
        if w > 0 then return sum / w end
        return nil
    end
    local v = mean(function(id, c)
        return c.lgs ~= nil and ForageLedger.isReady(L.fti, c.lgs) and a[id] >= ForageLedger.MIN_SHOWN_SHARE * total
    end)
    if v == nil then v = mean(function() return true end) end
    if v == nil then
        local s0 = L.cohorts[L.s0]
        v = s0 ~= nil and stressOf(sm, s0) or 0
    end
    return v
end

--- The field's own sums as the area-weighted mean of the parts' sums (forced: nil), so a
--- save read without the ledger, and land that loses its parts, hold one part's worth.
function ForageLedger.mirror(sm, fieldId, L)
    local a = areas(L)
    local w, tp, d = 0, 0, 0
    for id, c in pairs(L.cohorts) do
        local share = a[id] or 0
        w, tp, d = w + share, tp + c.tp * share, d + c.d * share
    end
    if w > 0 then
        sm.sumTp[fieldId], sm.sumD[fieldId] = tp / w, d / w
    end
    sm.forced[fieldId] = nil
end

--- The parts of a field are dropped and the field is one part again with the mirrored sums
--- (land that no farm owns, #263 on the parts). Its published stress follows at once.
function ForageLedger.dropToField(sm, fieldId)
    local L = ForageLedger.get(sm, fieldId)
    if L == nil then return end
    ForageLedger.mirror(sm, fieldId, L)
    sm.lastFruitTypeIndex[fieldId] = L.fti
    ForageLedger.clear(sm, fieldId)
    sm:refreshStress(fieldId)
end

-- ---- save and load ------------------------------------------------------------------

local function num(v) return string.format("%.6g", v) end

--- The ledger of one field as one string, or nil. Cells are run-length packed per grid
--- row, with signed indices: "2;F<fruit name>;N<next>;S<s0>;K<id>,<tp>,<d>,<forced 0|1>,<lgs>,<sx>,<sz>,<open 0|1>;...;
--- R<cz>,<cx0>,<len>,<cohort>,<prior>;..." ("-" for none).
function ForageLedger.pack(sm, fieldId)
    local L = ForageLedger.get(sm, fieldId)
    if L == nil then return nil end
    -- The fruit by name: an index can change when the fruit set of a map or mod changes.
    local fruit = fruitDesc(L.fti)
    if fruit == nil or type(fruit.name) ~= "string" then return nil end
    local parts = { "2", "F" .. fruit.name, "N" .. L.nextId, "S" .. L.s0 }
    for _, id in ipairs(L.order) do
        local c = L.cohorts[id]
        parts[#parts + 1] = string.format("K%d,%s,%s,%d,%s,%s,%s,%d", id, num(c.tp), num(c.d), c.forced and 1 or 0,
            c.lgs ~= nil and tostring(c.lgs) or "-", c.sx ~= nil and tostring(c.sx) or "-", c.sz ~= nil and tostring(c.sz) or "-",
            c.opened and 1 or 0)
    end
    local rows = {}
    for _, cell in pairs(L.cells) do
        rows[cell.cz] = rows[cell.cz] or {}
        table.insert(rows[cell.cz], cell)
    end
    local czs = {}
    for cz in pairs(rows) do czs[#czs + 1] = cz end
    table.sort(czs)
    for _, cz in ipairs(czs) do
        local row = rows[cz]
        table.sort(row, function(p, q) return p.cx < q.cx end)
        local run
        local function flush()
            if run ~= nil then
                parts[#parts + 1] = string.format("R%d,%d,%d,%d,%s", cz, run.cx0, run.len, run.c, run.p ~= nil and tostring(run.p) or "-")
            end
        end
        for _, cell in ipairs(row) do
            if run ~= nil and cell.cx == run.cx0 + run.len and cell.c == run.c and cell.p == run.p then
                run.len = run.len + 1
            else
                flush()
                run = { cx0 = cell.cx, len = 1, c = cell.c, p = cell.p }
            end
        end
        flush()
    end
    return table.concat(parts, ";")
end

--- Install a packed ledger for a field (the restore barrier). A bad string installs
--- nothing (the field loads unsplit) and says so.
function ForageLedger.unpack(sm, fieldId, s, field)
    ForageLedger.clear(sm, fieldId)
    if type(s) ~= "string" or s == "" then return false end
    local L = { cohorts = {}, order = {}, cells = {} }
    local ok = pcall(function()
        local first = true
        for tok in string.gmatch(s, "[^;]+") do
            if first then
                if tok ~= "2" then error("version") end
                first = false
            else
                local tag, rest = tok:sub(1, 1), tok:sub(2)
                if tag == "F" then
                    local ft = g_fruitTypeManager ~= nil and g_fruitTypeManager.getFruitTypeByName ~= nil
                        and g_fruitTypeManager:getFruitTypeByName(rest) or nil
                    L.fti = ft ~= nil and ft.index or nil
                elseif tag == "N" then L.nextId = tonumber(rest)
                elseif tag == "S" then L.s0 = tonumber(rest)
                elseif tag == "K" then
                    local id, tp, d, fc, lgs, sx, sz, op = rest:match("^(%-?%d+),([^,]+),([^,]+),([01]),([^,]+),([^,]+),([^,]+),([01])$")
                    id, tp, d = tonumber(id), tonumber(tp), tonumber(d)
                    if id == nil or tp == nil or d == nil or tp ~= tp or d ~= d then error("cohort") end
                    L.cohorts[id] = { tp = math.max(0, tp), d = math.max(0, d), forced = fc == "1" or nil, lgs = tonumber(lgs),
                        sx = tonumber(sx), sz = tonumber(sz), opened = op == "1" }
                    L.order[#L.order + 1] = id
                elseif tag == "R" then
                    local cz, cx0, len, c, p = rest:match("^(%-?%d+),(%-?%d+),(%d+),(%-?%d+),([^,]+)$")
                    cz, cx0, len, c = tonumber(cz), tonumber(cx0), tonumber(len), tonumber(c)
                    if cz == nil or cx0 == nil or len == nil or c == nil then error("row") end
                    for cx = cx0, cx0 + len - 1 do
                        L.cells[cellKey(cx, cz)] = { cx = cx, cz = cz, c = c, p = tonumber(p) }
                    end
                else
                    error("tag " .. tag)
                end
            end
        end
    end)
    if not ok or L.fti == nil or L.s0 == nil or L.cohorts[L.s0] == nil or L.nextId == nil then
        csLog(string.format("Forage ledger of field %s could not be read; the field loads as one part", tostring(fieldId)))
        return false
    end
    for _, cell in pairs(L.cells) do
        if L.cohorts[cell.c] == nil then
            csLog(string.format("Forage ledger of field %s names an unknown part; the field loads as one part", tostring(fieldId)))
            return false
        end
    end
    L.poly = field ~= nil and polygonOf(field) or nil
    if L.poly == nil then
        csLog(string.format("Forage ledger of field %s dropped: no field polygon; the field loads as one part", tostring(fieldId)))
        return false
    end
    ledgers(sm)[fieldId] = L
    return true
end
