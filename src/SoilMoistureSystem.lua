-- ============================================================
-- SoilMoistureSystem.lua
-- Maintains a soil moisture value (0.0-1.0) for every field on
-- the map. Updated every in-game hour via CropStressManager's
-- hourly tick.
--
-- SCS-273: the value holds plant-available water in millimetres
-- (WaterBalance.lua): 0 = wilting point, 0.8 = field capacity,
-- 1 = saturation, linear in mm between them, by the field's soil.
-- Water rises from:
--   • Rainfall (via WeatherIntegration poll): 2.3 mm x rain scale per real hour
--   • Irrigation (IrrigationManager): mm per running real hour
-- Water falls from:
--   • Crop demand: FAO-56 reference evapotranspiration (Hargreaves, from
--     the day's temperature window) x the crop split; the transpiration half
--     follows the crop and its growth stage (SCS-249, FAO-56 Kcb)
--   • Drainage of the water above field capacity
-- Every flow is x f = (365.25 / 12) / daysPerPeriod: one game month moves
-- one real month of water.
-- ============================================================

SoilMoistureSystem = SoilMoistureSystem or {}
SoilMoistureSystem.__index = SoilMoistureSystem

-- SCS-020 TRANSPIRATION FEEDBACK: crop transpiration (FAO-56 Tp = Kcb x ET0,
-- part B) is scaled by the 2m growth family's condition (SF-52/53's published
-- getFieldGrowthSummary). Soil evaporation is never scaled by it, so a blocked
-- cell keeps its full soil drying; only transpiration scales with the crop's
-- condition. Dials awaiting the spine (neutral defaults).
SoilMoistureSystem.BLOCKED_WEIGHT       = 0.5
SoilMoistureSystem.EXCELLENT_WEIGHT     = 0.25
SoilMoistureSystem.GROWTH_EVAP_MIN      = 0.25
SoilMoistureSystem.GROWTH_EVAP_MAX      = 1.25

-- SCS-020: the 2m growth family's per-field condition summary, duck-typed and
-- pull-only. Returns { blockedFrac, excellentFrac } or nil when SF is absent or
-- the getter is not present, which degrades to the neutral factor 1.0. Never a
-- write into SF's state (the firewall).
function SoilMoistureSystem:_growthSummary(fieldId)
    local sfm = g_currentMission ~= nil and g_currentMission.soilFertilityManager
    if sfm == nil or sfm.getFieldGrowthSummary == nil then return nil end
    local ok, summary = pcall(function() return sfm:getFieldGrowthSummary(fieldId) end)
    if not ok or type(summary) ~= "table" then return nil end
    return summary
end

-- SCS-273: the soil classes and their water (TAW, water above field capacity,
-- drainage time constant, infiltration): WaterBalance.SOILS, one table.
SoilMoistureSystem.SOIL_PARAMS = WaterBalance.SOILS

-- SCS-274: part C's winter state when part C has set none for the tick.
SoilMoistureSystem.NO_WINTER = { snowCover = false, frozen = false, meltMm = 0 }

-- SCS-274: the stress bands of the value map (spec B section 2): the range
-- below the crop's stress point is split into this many bands.
SoilMoistureSystem.KS_BANDS = 8

--- SCS-274: part C sets the tick's winter state before hourlyUpdate:
--- { snowCover = bool, frozen = bool, meltMm = mm, rainMm = mm of mild snow }.
--- Read once by the next tick.
function SoilMoistureSystem:setWinterTick(state)
    self.winterTick = (type(state) == "table") and state or nil
end

--- SCS-274: a field with no lower-layer value yet (a new field or career, an
--- old save, a save from before part B) starts it at the same share of its TAW
--- as the top layer's water below field capacity; De starts at 0.
function SoilMoistureSystem:_ensureLowerLayer(fieldId, data, soil)
    if type(data.lowerMm) == "number" and data.lowerMm == data.lowerMm then return end
    soil = soil or WaterBalance.soil(data.soilType)
    local v = self:_currentAggregate(data)
    if type(v) ~= "number" then v = data.moisture end
    -- No current value: leave the layer unset, so a later hour starts it.
    if type(v) ~= "number" then return end
    local share = math.min(1, WaterBalance.valueToMm(v, soil) / soil.tawMm)
    data.lowerMm = share * WaterBalance.lowerTawMm(soil)
    data.evapDepl = data.evapDepl or 0
end

--- SCS-274: set a field's lower-layer water (plant-available water in mm, 0 to the layer's
--- TAW), clamped to that range. The console csSetLowerWater uses it. Returns the value set.
function SoilMoistureSystem:setLowerWater(fieldId, mm)
    local d = self.fieldData[fieldId]
    if d == nil or type(mm) ~= "number" or mm ~= mm then return nil end
    local cap = WaterBalance.lowerTawMm(WaterBalance.soil(d.soilType))
    d.lowerMm = math.max(0, math.min(cap, mm))
    return d.lowerMm
end

--- SCS-274: positional water lowers the field's surface-layer depletion by its
--- field-mean mm (a strip on 5 % of the field moves De by 5 % of its mm). Drip
--- water does not wet the surface (self.dripWrite is set around drip writes).
function SoilMoistureSystem:_wetSurfaceShare(fieldId, gainMm, unitAreaM2)
    if self.dripWrite then return end
    local d = self.fieldData[fieldId]
    if d == nil or type(gainMm) ~= "number" or gainMm <= 0 then return end
    local field = self.manager and self.manager.fieldById and self.manager.fieldById[fieldId]
    local areaHa = field ~= nil and tonumber(field.areaHa) or nil
    if areaHa == nil or areaHa <= 0 or type(unitAreaM2) ~= "number" or unitAreaM2 <= 0 then return end
    local share = math.min(1, unitAreaM2 / (areaHa * 10000))
    d.evapDepl = math.max(0, (d.evapDepl or 0) - gainMm * share)
end

-- Season-aware starting moisture (used when no saved state exists)
-- 0=spring, 1=summer, 2=autumn, 3=winter
SoilMoistureSystem.SEASON_START_MOISTURE = { [0]=0.60, [1]=0.50, [2]=0.55, [3]=0.70 }

-- Critical threshold : below this, fire CS_CRITICAL_THRESHOLD
SoilMoistureSystem.CRITICAL_MOISTURE = 0.25

-- ============================================================
-- PER-CELL MOISTURE STORE (SCS-018, the certified sparse-cell body)
-- A field's moisture becomes a property of the ground, cell by cell,
-- with the field scalar as the derived aggregate. Cells materialise
-- only where the ground genuinely differs (relief) or where water is
-- applied (pivot, drip, sprayer). Numbers below are the brief's ruled
-- values; the backstop cap is sized near SoilFertilizer's 1000.
-- ============================================================
SoilMoistureSystem.CELL_SENS               = 0.03   -- relief sensitivity (brief 3.2)
SoilMoistureSystem.CELL_RELIEF_THRESHOLD   = 0.10   -- |offset| above this materialises a cell
SoilMoistureSystem.CELL_RELIEF_MAX         = 0.30   -- relief offset clamp (plus or minus)
SoilMoistureSystem.CELL_BACKSTOP_CAP       = 1000   -- per-field max materialised cells
SoilMoistureSystem.CELL_DRAIN_FRACTION     = 0.05   -- bleed per REAL day toward the mean (brief 3.4; SCS-273: x f)
SoilMoistureSystem.CELL_DRAIN_NEIGHBOURS   = 4      -- downhill neighbours sampled per step
SoilMoistureSystem.CELL_BATCH_SIZE         = 64     -- frame budget for the daily sweep
SoilMoistureSystem.DAILY_ACCURAL_ID        = "SeasonalCropStress_moisture_daily"
SoilMoistureSystem.DAILY_ACCURAL_PRIORITY  = 90     -- below 100: ground settles before any economy read
-- SCS-039 v2.1 (SDS 3.6): the per-frame redistribution budget for an open daily
-- plan. 400 is the same technical precedent as MAP_DRAIN_MAX_BLOCKS (Group A10
-- / Group I16 pin it); it is a frame ceiling, never a total work cap.
SoilMoistureSystem.DAILY_OPS_PER_FRAME     = 400

-- ============================================================
-- SCS-041 THIRSTY GROUND (controlled-irrigation absorption)
-- ============================================================
-- SCS-273: a provider cell absorbs controlled water at its soil's basic
-- infiltration (WaterBalance.SOILS: 25 / 15 / 3 mm per real hour, FAO Training Manual 5
-- Table 7) x f per game hour, at the neutral Standard restriction on open,
-- uncompacted ground. (SCS-041 SDS 5.6.)

-- ============================================================
-- LOGGING HELPER
-- ============================================================
local function csLog(msg)
    if g_logManager ~= nil then
        g_logManager:devInfo("[CropStress]", msg)
    else
        print("[CropStress] " .. tostring(msg))
    end
end

-- ============================================================
-- CELL GRID HELPERS (SCS-018)
-- Cells align to SoilFertilizer's zone grid by shared formula:
--   cellSize = max(10, floor(terrainSize / 4096) * 10)
-- 10m on a 2 km or 4 km map, 20m on an 8 km map (16x), 40m only on a 16 km
-- terrain. Key by nested integer
-- coordinates, NEVER encode into one number (brief 3.1).
-- ============================================================
function SoilMoistureSystem:getCellSize()
    if self._cellSize ~= nil then return self._cellSize end
    local terrainSize = 4096
    if g_currentMission ~= nil and g_currentMission.terrainSize ~= nil then
        terrainSize = g_currentMission.terrainSize
    end
    self._cellSize = math.max(10, math.floor(terrainSize / 4096) * 10)
    return self._cellSize
end

-- Derive integer cell coords from a world position (brief 3.1).
function SoilMoistureSystem:worldToCell(worldX, worldZ)
    local cs = self:getCellSize()
    return math.floor(worldX / cs), math.floor(worldZ / cs)
end

-- SCS-041 §4: the single provider-aware hour coordinate. Pure - reads only the
-- passed environment and optional Time Guard, never a global. Requires a finite
-- integer environment.currentHour in 0..23 (hour zero is valid). Prefers Time
-- Guard's synced monotonic day when getContext() reports synced == true with a
-- positive integer monotonicDay; otherwise a positive integer
-- environment.currentMonotonicDay. Never reads environment.currentDay, never
-- uses `or 0`, and never uses Time Guard's hour callback as the water
-- coordinate. Returns a positive integer hour key (day * 24 + hour) or nil.
function SoilMoistureSystem.resolveCurrentHourKey(environment, optionalTimeGuard)
    if type(environment) ~= "table" then return nil end
    local hour = environment.currentHour
    if type(hour) ~= "number" or hour ~= hour
            or hour == math.huge or hour == -math.huge
            or math.floor(hour) ~= hour or hour < 0 or hour > 23 then
        return nil
    end

    local day = nil
    if type(optionalTimeGuard) == "table" and type(optionalTimeGuard.getContext) == "function" then
        local ok, ctx = pcall(optionalTimeGuard.getContext, optionalTimeGuard)
        if ok and type(ctx) == "table" and ctx.synced == true then
            local md = ctx.monotonicDay
            if type(md) == "number" and md == md and math.floor(md) == md and md > 0 then
                day = md
            end
        end
    end
    if day == nil then
        local emd = environment.currentMonotonicDay
        if type(emd) == "number" and emd == emd and math.floor(emd) == emd and emd > 0 then
            day = emd
        end
    end
    if day == nil then return nil end
    return day * 24 + hour
end

-- SCS-041 §2: the agronomy-restriction declaration for the absorption budget.
-- Base and neutral 1.0 on the Agronomy dial. Static, so config resolution and
-- tests share one source of truth.
function SoilMoistureSystem.absorptionDeclaration()
    return {
        id = "irrigation_absorption_restriction",
        dial = "agronomy",
        base = 1.0,
        neutral = 1.0,
    }
end

-- SCS-041 §2: resolve the mission-frozen absorption mode and agronomy
-- restriction. Stays UNCAPPED (neutral 1.0) unless the irrigation_absorption
-- release row is registered AND open, the declaration is well formed, and the
-- resolved restriction is finite and positive. A missing SettingsHub, a missing
-- profile or Agronomy off all resolve to the neutral 1.0 while staying CAPPED (a
-- released feature does not fall back to UNCAPPED just because a dial is off). A
-- malformed declaration refuses CAPPED. Resolved once at mission freeze; there is
-- no live toggle. Returns mode ("UNCAPPED"|"CAPPED"), restriction.
function SoilMoistureSystem.resolveMissionConfiguration(gateRegistered, gateOpen, declaration, profile)
    if gateRegistered ~= true or gateOpen ~= true then return "UNCAPPED", 1.0 end
    if type(declaration) ~= "table"
            or declaration.id ~= "irrigation_absorption_restriction"
            or declaration.dial ~= "agronomy"
            or declaration.base ~= 1.0
            or declaration.neutral ~= 1.0 then
        return "UNCAPPED", 1.0
    end
    if OptionScalingResolver == nil or type(OptionScalingResolver.resolve) ~= "function" then
        return "CAPPED", 1.0   -- released with the scaling spine absent: neutral, still CAPPED
    end
    local restriction = OptionScalingResolver.resolve(declaration, profile)
    if type(restriction) ~= "number" or restriction ~= restriction
            or restriction == math.huge or restriction == -math.huge or restriction <= 0 then
        return "UNCAPPED", 1.0
    end
    return "CAPPED", restriction
end

-- Field polygon in world space (mirror of IrrigationManager:getFieldPolygonWorld,
-- kept local so SoilMoistureSystem needs no cross-mod dependency). Returns
-- vx, vz, n or nil when the field has no usable polygon.
function SoilMoistureSystem:getFieldPolygonWorld(field)
    local pts = field and field.polygonPoints
    if pts == nil then return nil end
    local n = #pts
    if n < 3 then return nil end
    local vx, vz = {}, {}
    for i = 1, n do
        local node = pts[i]
        if node == nil or node == 0 then return nil end
        -- RSF-F247 item 2: each translation is protected; a throw or a non-finite
        -- coordinate fails only this field's walk.
        local ok, wx, _, wz = pcall(getWorldTranslation, node)
        if not ok or type(wx) ~= "number" or type(wz) ~= "number"
           or wx ~= wx or wz ~= wz or math.abs(wx) == math.huge or math.abs(wz) == math.huge then
            return nil
        end
        vx[i] = wx
        vz[i] = wz
    end
    return vx, vz, n
end

--- RSF-F247 item 2: the engine's own field polygon, read through the getter when
--- it is callable (decompiled Field.lua:170-171), otherwise through the official
--- instance field `densityMapPolygon` (official Field.lua:34, :86). Vertices come
--- from getVerticesList() as x, z pairs (DensityMapPolygon.lua:67-77). Any missing
--- object, missing method, throw, odd length, fewer than three points or a
--- non-finite coordinate is a failed read (nil).
function SoilMoistureSystem:_engineFieldPolygon(field)
    if type(field) ~= "table" then return nil end
    local ok, vx, vz, n = pcall(function()
        local poly = nil
        if type(field.getDensityMapPolygon) == "function" then
            poly = field:getDensityMapPolygon()
        elseif type(field.densityMapPolygon) == "table" then
            poly = field.densityMapPolygon
        end
        if type(poly) ~= "table" or type(poly.getVerticesList) ~= "function" then return nil end
        local list = poly:getVerticesList()
        if type(list) ~= "table" then return nil end
        local len = #list
        if len % 2 ~= 0 or len < 6 then return nil end
        local ax, az = {}, {}
        for i = 1, len / 2 do
            local x, z = list[2 * i - 1], list[2 * i]
            if type(x) ~= "number" or type(z) ~= "number" or x ~= x or z ~= z
               or math.abs(x) == math.huge or math.abs(z) == math.huge then
                return nil
            end
            ax[i] = x
            az[i] = z
        end
        return ax, az, len / 2
    end)
    if not ok or vx == nil then return nil end
    return vx, vz, n
end

-- Even-odd point-in-polygon (the same guard IrrigationManager uses).
local function csPointInPolygon(px, pz, vx, vz, n)
    local inside = false
    local j = n
    for i = 1, n do
        if ((vz[i] > pz) ~= (vz[j] > pz)) and
           (px < (vx[j] - vx[i]) * (pz - vz[i]) / (vz[j] - vz[i]) + vx[i]) then
            inside = not inside
        end
        j = i
    end
    return inside
end

function SoilMoistureSystem.new(manager)
    local self = setmetatable({}, SoilMoistureSystem)
    self.manager = manager

    -- keyed by fieldId (integer)
    -- Each entry:
    -- {
    --   fieldId         = number,
    --   moisture        = float (0.0-1.0),
    --   soilType        = string ("sandy"/"loamy"/"clay"),
    --   irrigationGain  = float (0.0 = none; set by IrrigationManager in Phase 2),
    --   centerX         = float (world X of field centre, used for RW cell sampling),
    --   centerZ         = float (world Z of field centre, used for RW cell sampling),
    -- }
    self.fieldData = {}

    -- When FS25_RealisticWeather is present this is g_currentMission.moistureSystem.
    -- hourlyUpdate() reads RW cells instead of running our own evap/rain simulation.
    self.rwMoistureSystem = nil

    self.irrigationGains = {}  -- fieldId -> total gain per hour
    self.irrigationGainsDrip = {}  -- SCS-274: fieldId -> the drip share of irrigationGains

    -- Per-field cooldown to avoid spamming CS_CRITICAL_THRESHOLD
    self.criticalAlertCooldown = {}  -- fieldId to lastAlertHourKey

    -- SCS-018 per-cell store: derived-grid cell size (lazy), and a per-field
    -- relief-scan guard so the one-time materialisation pass runs once per field.
    self._cellSize = nil
    self._reliefScanned = {}   -- fieldId -> true once the relief pass ran
    -- MAINTENANCE row 91: fieldId -> true while a relief pass was asked for but the
    -- parcel's collection was refused or partial; it runs when the collection completes.
    self._reliefPending = {}

    -- SCS-018 daily settle: registered with Time Guard when present (server),
    -- otherwise driven by the fallback day-change hook inside hourlyUpdate.
    self._tgAccrualRegistered = false
    self._lastSettledDay = nil

    -- SCS-039 v2.1 (SDS 3.6): one open daily plan at a time, pinned to its
    -- target day, due count, base provider revision, carrier identity and field
    -- fingerprints. It advances under DAILY_OPS_PER_FRAME and commits once;
    -- an authoritative replacement, provider transition or geometry mismatch
    -- aborts it without moving the cursor. Save, reload and teardown discard it.
    self._dailyPlan = nil

    -- SCS-039 v2.1 (SDS 3.7): the client fine-snapshot currentness engine
    -- (staging + delta barrier). Server instances carry it inert; only a client
    -- stages rows and publishes once at COMPLETE.
    self.fineSnapshot = (SoilFineSnapshot ~= nil) and SoilFineSnapshot.new() or nil
    self._syncSnapshotGeneration = 0

    -- SCS-039: the vendored 2 m value map. nil until initValueMap runs, and
    -- still inert afterwards on any install where the engine cannot carry it.
    -- Every branch below tests mapActive(); when it is false NOTHING changes and
    -- the sparse-cell store above is the whole system, bit for bit.
    self.valueMap = nil
    -- SCS-041 §9 field-boundary correction: the geometry cache retains the
    -- COMPLETE parcel polygon collection, never a first match. An entry is one
    -- of three shapes:
    --   { vx=.., vz=.., n=.. }          legacy single-polygon seed (tests/ZONE)
    --   { polys = { {vx,vz,n}, ... } }  the full cultivated collection per parcel
    --   { n = 0 }                       cached refusal (no usable geometry)
    -- _getFieldPolygons returns the whole collection, and every map operation
    -- (paint, delta, mean, relief, drainage) runs on its set union (Iris's
    -- Design return of 2026-09-09, section 2); _getFieldVerts, the first
    -- polygon, is kept only for the single-polygon seeds the bench uses.
    self._fieldVerts = {}      -- fieldId -> parcel polygon collection cache
    self._mapSeeded  = {}      -- fieldId -> true once migrated onto the map
    -- SCS-T7: spreadLitres bins, per caller key (a Rainstar vehicle). Weak keys,
    -- mission-only memory; cleared on fail-closed and by forgetLitreBins.
    self:_dropLitreBins()
    -- RSF-F245/F247 mission-only server memory (never saved, never sent; emptied
    -- by delete). _restoreRows: fieldId -> { valueInstalled } for the fields a
    -- saved row installed this load. _restoredMoisture: fieldId -> { value, kind }
    -- (kind SAVED or FRESH_START). _carrierRecord: the carrier the barrier made
    -- current (SELECTED_PAIR | LEGACY_IMPORT | FRESH) or nil. _groundChecked: the
    -- ground check decided. _lastGoodFingerprint / _geometryRetryHour: the retry
    -- doors. _onceLogged: once-per-field-per-mission log flags.
    self._restoreRows         = {}
    self._restoredMoisture    = {}
    self._carrierRecord       = nil
    self._groundChecked       = {}
    self._lastGoodFingerprint = {}
    self._geometryRetryHour   = {}
    self._onceLogged          = {}
    -- SCS-039 quantisation remainders for positional water writes, keyed
    -- fieldId -> [pixelKey] -> pending sub-step moisture. The cell store holds
    -- a float so it never floors; the 2 m map has 254 raw steps, so a single
    -- irrigator tick's gain (liters over the whole sector) must accumulate here
    -- and spend only whole raw steps, or water lands on the map as nothing.
    -- Two key kinds coexist without collision (SDS 3.4):
    --   resolved    [px*4096+pz] (a number)      = sub-step remainder
    --   unresolved  ["WORLD:x,z"] (a string)     = {status, worldX, worldZ,
    --                                               sourceWidth, amount} leaf
    -- packMapWaterPending / unpackMapWaterPending persist both deterministically.
    self._mapWaterPending = {} -- fieldId -> resolved [px*4096+pz]=remainder | unresolved ["WORLD:x,z"]=leaf

    -- SCS-039 v2.1: the persisted server integer that stamps every readable
    -- moisture answer. Advanced ONCE per successful readable mutation (native or
    -- zone write, whole-field replacement, committed settle, migration). A
    -- pending-only sub-step remainder does not advance it. Clients adopt the
    -- server value through the sync path and never mint their own.
    self.moistureRevision = 1
    self.frozenRunoff = {}   -- part C: fieldId -> mm turned away by frozen ground
    -- The frozen per-mission carrier decision: "TRUTH" (the native 2 m map is
    -- the current authority) or "ZONE" (the sparse cell store is). nil until
    -- initValueMap runs and makes the one-way choice.
    self.providerMode = nil

    self.isInitialized = false
    return self
end

-- ============================================================
-- SCS-039 THE VALUE MAP: detection, and the one test every branch uses.
-- ============================================================

--- Stand the map up. Safe to call more than once. Returns true when the map is
--- carrying the moisture truth, false when the cell store still is.
function SoilMoistureSystem:initValueMap(savegameDir)
    if self.valueMap ~= nil then return self.valueMap.available end
    -- Once it has declined it stays declined for the session. Without this the
    -- nil-on-failure below would make every caller retry the whole engine probe.
    if self._valueMapTried then return false end
    self._valueMapTried = true
    -- SCS-039 v2.1: default the carrier to ZONE. Every decline path below leaves
    -- it here; only a live native map promotes it to TRUTH. The choice is frozen
    -- for the mission once made.
    self.providerMode = "ZONE"
    if CropStressValueMap == nil then return false end

    -- SCS-039 ships LOCKED. Until the in-game layer look clears it, the map only
    -- stands up for a player who has opted into experimental systems; everyone
    -- else runs the shipped cell store, which is exactly today.
    if ReleaseGate ~= nil and ReleaseGate.isSystemLive ~= nil
       and not ReleaseGate.isSystemLive("cs_grid_concordance") then
        csLog("Moisture: the 2m value map is release-gated off; using the cell store")
        return false
    end

    -- RSF-F244: initialize stands a FRESH map up and opens no file. Any saved
    -- image is opened later, inside the restore barrier.
    self.valueMap = CropStressValueMap.new()
    local ok = self.valueMap:initialize()
    if ok then
        self.providerMode = "TRUTH"
        csLog("Moisture: the 2m value map is live; the cell store is now the fallback only")
    else
        -- THE DEGRADE, and it is the whole reason the scalar rows stay in the
        -- savegame. A map that cannot stand up (no engine, or a .grle that is
        -- missing or refuses to load) leaves the cell store and its per-field
        -- scalars carrying the save, with nothing lost but the sub-field detail.
        csLog("Moisture: the 2m value map declined; the cell store and its scalars carry this save")
        self.valueMap = nil
    end
    return ok
end

--- SCS-039 SDS 3.8: adopt the native generation the restore barrier selected.
--- The probe stood a fresh map up; this opens the image the selected envelope
--- RECORDS (RSF-F244: by its filename, a slot name or a PR188-era g<N> name, never
--- a name rebuilt from the generation) and proves the shape. Returns true only
--- when that file is usable.
---@param savegameDir string|nil
---@param envelope table  the selected COMPLETE envelope (filename, generation, mapWidth)
---@return boolean
function SoilMoistureSystem:adoptNativeGeneration(savegameDir, envelope)
    if not self:mapActive() or savegameDir == nil or type(envelope) ~= "table" then return false end
    if envelope.filename == nil or type(envelope.generation) ~= "number" then return false end
    if type(self.valueMap.loadNativeFile) ~= "function" then return false end
    local ok = self.valueMap:loadNativeFile(savegameDir, envelope.filename, envelope.mapWidth) == true
    if ok then
        self.providerMode = "TRUTH"
    end
    return ok
end

--- RSF-F244: the barrier's legacy import (ctx.legacyProbe). Loads csMoistureMap.grle
--- as generation 0 when the save is pre-generation. A no-op returning false when
--- the map is not carrying the truth (release gate off, no engine, already
--- declined) or there is no save directory. If the map could not even be reset
--- after a failed load, it is declined for the mission.
---@param savegameDir string|nil
---@return boolean imported
function SoilMoistureSystem:importLegacyNativeMap(savegameDir)
    if not self:mapActive() or savegameDir == nil then return false end
    if type(self.valueMap.importLegacyFile) ~= "function" then return false end
    local ok = self.valueMap:importLegacyFile(savegameDir) == true
    if not ok and self.valueMap.available ~= true then
        self:declineNativeCarrier("the map could not be reset after a failed legacy load")
    end
    return ok
end

--- SCS-039 SDS 3.7/3.8: the barrier could not pair the selected compact
--- envelope with a usable native image (or found no complete native pair). The
--- zone store stays authoritative for this mission: release the carrier and
--- freeze ZONE. This is a load-time decline, not the in-mission fail-closed path.
function SoilMoistureSystem:declineNativeCarrier(reason)
    if self.valueMap ~= nil then
        if type(self.valueMap.delete) == "function" then self.valueMap:delete() end
        self.valueMap = nil
    end
    self.providerMode = "ZONE"
    self._valueMapTried = true
    csLog("Moisture: native carrier declined at restore (" .. tostring(reason) ..
        "); the cell store and its scalars carry this mission")
end

--- THE SINGLE DELEGATE TEST. Read it as "is the map carrying the truth".
--- SCS-039 v2.1 (SDS 3.3): a provider that has failed closed for the mission
--- answers false here, so getMoisture, the overlay and every native read path
--- detach from the fine map without the handle being nil-ed (teardown still
--- releases the carrier). The one-way choice is only reset by the next load.
function SoilMoistureSystem:mapActive()
    return self.valueMap ~= nil and self.valueMap.available == true
        and self.providerMode ~= "UNAVAILABLE_PENDING_RELOAD"
end

--- Collect every usable cultivated polygon whose engine field carries this
--- farmland (parcel) id, without taking a first match. Returns a list of
--- { vx=.., vz=.., n=.. } or nil when no usable polygon exists. Pure geometry:
--- existing polygon extraction stays the primitive; this is its parcel-domain
--- fan-out. (SCS-041 owner-ratified field-boundary correction.)
function SoilMoistureSystem:_collectParcelPolygons(fieldId)
    -- RSF-F247 item 2: for each engine field on this farmland, the node walk is
    -- stored whenever it is valid (it keeps the fingerprint text stable and the
    -- live nodes authoritative); the engine polygon is stored only when the walk
    -- fails. A field that fails both contributes nothing, and the collection is
    -- then PARTIAL (second return true) when another field succeeded.
    local polys, failed = {}, 0
    if g_fieldManager ~= nil and g_fieldManager.fields ~= nil then
        for _, f in pairs(g_fieldManager.fields) do
            if f.farmland ~= nil and f.farmland.id == fieldId then
                local vx, vz, n = self:getFieldPolygonWorld(f)
                local ex, ez, en = self:_engineFieldPolygon(f)
                if vx ~= nil and n ~= nil and n >= 3 then
                    polys[#polys + 1] = { vx = vx, vz = vz, n = n }
                    if ex ~= nil and SoilMoistureSystem.polygonsDiffer(vx, vz, n, ex, ez, en) then
                        self:_logOnce(fieldId, "engine-polygon-differs", string.format(
                            "Moisture: field %d engine polygon differs from its node walk (node walk kept)", fieldId))
                    end
                elseif ex ~= nil then
                    polys[#polys + 1] = { vx = ex, vz = ez, n = en }
                else
                    failed = failed + 1
                end
            end
        end
    end
    if #polys == 0 then return nil, false end
    return polys, failed > 0
end

--- Diagnostic only: point count differs, or any vertex differs by more than 0.01 m.
function SoilMoistureSystem.polygonsDiffer(ax, az, an, bx, bz, bn)
    if an ~= bn then return true end
    for i = 1, an do
        if math.abs(ax[i] - bx[i]) > 0.01 or math.abs(az[i] - bz[i]) > 0.01 then return true end
    end
    return false
end

--- One log line per field per mission for a named reason.
function SoilMoistureSystem:_logOnce(fieldId, what, msg)
    self._onceLogged = self._onceLogged or {}
    local key = tostring(what) .. ":" .. tostring(fieldId)
    if self._onceLogged[key] then return false end
    self._onceLogged[key] = true
    csLog(msg)
    return true
end

--- RSF-F247 item 5: the running mission clock in ms, or nil when unavailable.
function SoilMoistureSystem:_geometryClock()
    local t = g_currentMission ~= nil and g_currentMission.time or nil
    if type(t) ~= "number" then return nil end
    return t
end

SoilMoistureSystem.GEOMETRY_RETRY_MS = 5000

local function isRefusalEntry(entry)
    return entry ~= nil and entry.polys == nil and entry.vx == nil and entry.n == 0
end

--- Door B, expiry: a refusal or partial entry may be re-collected once both times
--- are known and GEOMETRY_RETRY_MS have passed since its refusedAt.
function SoilMoistureSystem:_geometryEntryExpired(entry)
    local now = self:_geometryClock()
    if entry.refusedAt == nil or now == nil then return false end
    return now - entry.refusedAt >= SoilMoistureSystem.GEOMETRY_RETRY_MS
end

--- Collect a parcel and cache the result. Every refused or partial collection
--- stamps its own refusedAt, so a replacement restarts the wait. A complete
--- collection runs the fingerprint reopen (item 5).
function SoilMoistureSystem:_collectAndCacheGeometry(fieldId)
    local polys, partial = self:_collectParcelPolygons(fieldId)
    local now = self:_geometryClock()
    if polys == nil then
        self._fieldVerts[fieldId] = { n = 0, refusedAt = now }
        return nil
    end
    if partial then
        self._fieldVerts[fieldId] = { polys = polys, partial = true, refusedAt = now }
        return polys
    end
    if #polys == 1 then
        local p = polys[1]
        self._fieldVerts[fieldId] = { vx = p.vx, vz = p.vz, n = p.n }
    else
        self._fieldVerts[fieldId] = { polys = polys }
    end
    -- SCS-T7: a complete outline can differ from the one cached bins were built on.
    self:_dropLitreBins()
    self:_onGeometryCollected(fieldId)
    -- MAINTENANCE row 91: a relief pass the field-ready updater asked for while this
    -- parcel's collection was refused or partial runs now, once, on THIS machine.
    -- Every machine runs its own updater and its own relief (the cells never travel:
    -- CropStressMoistureInitEvent carries each field's scalar, not its cells), and
    -- every machine completes its own collection here: door B on any machine (a
    -- positional read proves membership first, so a client's own read completes it
    -- before it reads a cell), or door C on the server, which re-collects a pending
    -- field as soon as it drops the entry. So no machine waits on another's retry and
    -- no sync is needed.
    if self._reliefPending ~= nil and self._reliefPending[fieldId] then
        self:materialiseRelief(fieldId)
    end
    return polys
end

--- RSF-F247 item 5: after a successful (complete) collection, compare the parcel
--- fingerprint with the last good one; none or different stores it and reopens
--- only this field's ground check. _mapSeeded is never cleared here.
function SoilMoistureSystem:_onGeometryCollected(fieldId)
    self._lastGoodFingerprint = self._lastGoodFingerprint or {}
    local fp = self:fieldGeometryFingerprint(fieldId)
    if fp == nil then return end
    if self._lastGoodFingerprint[fieldId] ~= fp then
        self._lastGoodFingerprint[fieldId] = fp
        if self._groundChecked ~= nil then self._groundChecked[fieldId] = nil end
    end
end

--- Door C, hourly backstop (server only): drop each refused or partial entry once
--- per hour key so a retry happens even without a clock. Walks sorted ids.
---@return integer dropped
function SoilMoistureSystem:_retryRefusedGeometry(hourKey)
    if g_server == nil then return 0 end
    self._geometryRetryHour = self._geometryRetryHour or {}
    local ids = {}
    for fieldId, entry in pairs(self._fieldVerts) do
        if (isRefusalEntry(entry) or entry.partial == true)
           and self._geometryRetryHour[fieldId] ~= hourKey then
            ids[#ids + 1] = fieldId
        end
    end
    table.sort(ids)
    for _, fieldId in ipairs(ids) do
        self._fieldVerts[fieldId] = nil
        self._geometryRetryHour[fieldId] = hourKey
        -- MAINTENANCE row 91: a field whose relief pass waits on this collection is
        -- re-collected now, so the pass completes on the server's hourly retry; the
        -- zone store (the only store relief runs on) has no other hourly lookup.
        if self._reliefPending ~= nil and self._reliefPending[fieldId] then
            self:_getFieldPolygons(fieldId)
        end
    end
    return #ids
end

--- The COMPLETE cultivated polygon collection for one parcel, cached. Prefers a
--- full collection entry; accepts a legacy single-polygon seed (tests / ZONE);
--- caches a refusal as { n = 0 } so a later call does not re-walk the field
--- list. Returns nil when the parcel has no usable geometry.
---@return table|nil list of { vx=.., vz=.., n=.. }
function SoilMoistureSystem:_getFieldPolygons(fieldId)
    local cached = self._fieldVerts[fieldId]
    if cached ~= nil then
        -- RSF-F247 item 5: a refusal or partial entry runs door B first; only if it
        -- does not re-collect does the lookup return what the entry holds.
        if isRefusalEntry(cached) or cached.partial == true then
            if not self:_geometryEntryExpired(cached) then
                if isRefusalEntry(cached) then return nil end
                return cached.polys
            end
            return self:_collectAndCacheGeometry(fieldId)
        end
        if cached.polys ~= nil then
            if #cached.polys == 0 then return nil end
            return cached.polys
        end
        if cached.vx ~= nil then return { cached } end
        return nil
    end
    return self:_collectAndCacheGeometry(fieldId)
end

--- A world point is inside the parcel when it lies inside ANY of the parcel's
--- cultivated polygons. Gaps between the parcel's fields are never filled.
function SoilMoistureSystem:_pointInParcel(fieldId, x, z)
    local polys = self:_getFieldPolygons(fieldId)
    if polys == nil then return false end
    for i = 1, #polys do
        local p = polys[i]
        if csPointInPolygon(x, z, p.vx, p.vz, p.n) then return true end
    end
    return false
end

--- A point is inside the parcel when it lies inside ANY of its polygons.
local function pointInAnyPolygon(x, z, polys)
    for pi = 1, #polys do
        local p = polys[pi]
        if csPointInPolygon(x, z, p.vx, p.vz, p.n) then return true end
    end
    return false
end

--- A point already claimed by a polygon earlier in the collection, so a block
--- centre inside two polygons is sampled once, by the first.
local function pointInEarlierPolygon(x, z, polys, index)
    for pi = 1, index - 1 do
        local p = polys[pi]
        if csPointInPolygon(x, z, p.vx, p.vz, p.n) then return true end
    end
    return false
end

--- The parcel collection only when it is COMPLETE. A partial collection (one
--- engine field of the farmland failed both polygon walks, so the entry holds
--- fewer polygons than the deed has fields) is not a parcel-wide domain: no map
--- operation paints, shifts, publishes or commits on it (brief :28, "no partial
--- union may be published as a complete aggregate or committed as a completed
--- parcel-wide operation; missing geometry retains accepted pending water").
--- The retry doors (RSF-F247 item 5) re-collect it later.
---@return table|nil polys   the complete collection
---@return string|nil reason "PARTIAL" when the entry is partial
function SoilMoistureSystem:_getCompleteFieldPolygons(fieldId)
    local polys = self:_getFieldPolygons(fieldId)
    if polys == nil then return nil end
    local entry = self._fieldVerts[fieldId]
    if entry ~= nil and entry.partial == true then return nil, "PARTIAL" end
    return polys
end

--- The first usable polygon of the parcel collection. No map operation reads it
--- any more: paint, delta, mean, relief and drainage run on the complete
--- collection's union (Design return 2026-09-09, section 2). Kept for the
--- single-polygon seeds the bench uses and for single-field readers.
function SoilMoistureSystem:_getFieldVerts(fieldId)
    local polys = self:_getFieldPolygons(fieldId)
    if polys == nil or #polys == 0 then return nil end
    local p = polys[1]
    return p.vx, p.vz, p.n
end

--- ONE-TIME MIGRATION (brief step 4): seed the map from whatever the cell store
--- already knows, once per field, at the first engine-present load.
---
--- CLAMP-HONEST: the field is painted at its aggregate first so no pixel is left
--- at the raw-0 no-data sentinel, then each materialised cell stamps its own
--- value over the top. Totals are preserved up to each tier's clamp, which is
--- the most that can be promised when 10-40 m cells land on a 2 m grid.
function SoilMoistureSystem:migrateFieldToMap(fieldId)
    if not self:mapActive() then return false end
    -- RSF-F247 item 3: once the restore barrier is ready, migration is ONLY the
    -- field ground check. It never reaches the unfiltered paint or the cell stamps
    -- below, whatever the check decided.
    if self:_missionWaterReady() then
        if type(self._checkFieldGround) == "function" then
            self:_checkFieldGround(fieldId)
        end
        return self._mapSeeded[fieldId] == true
    end
    if self._mapSeeded[fieldId] then return true end
    local d = self.fieldData[fieldId]
    if d == nil then return false end
    -- The complete parcel collection: the seed covers every cultivated polygon
    -- of the farmland, each cell once, and never the gaps between them. A
    -- partial collection is not seeded (brief :28); the retry doors re-collect it.
    local polys = self:_getCompleteFieldPolygons(fieldId)
    if polys == nil then return false end

    -- RSF-F245 item 4: the barrier's fresh-map seed takes its base from the
    -- fallback helper, never 0.5. A field with no base is not painted and has no
    -- current value.
    local base = self:_seedBase(d)
    if base == nil then
        self:_markAggregateUnavailable(d, "NO_CURRENT_VALUE")
        return false
    end
    self._mapSeeded[fieldId] = true
    self.valueMap:paintPolygons(polys, base)

    -- Stamp the materialised cells over the base coat. Absent cells were always
    -- "read the aggregate", and the base coat is exactly that, so nothing is lost.
    local cs = self:getCellSize()
    local stamped = 0
    if d.cells ~= nil then
        for cx, row in pairs(d.cells) do
            for cz, cell in pairs(row) do
                local wx = (cx + 0.5) * cs
                local wz = (cz + 0.5) * cs
                self.valueMap:writeValueAtWorld(wx, wz, cell.moisture, cs * 0.5)
                stamped = stamped + 1
            end
        end
    end
    csLog(string.format("Moisture map: field %d migrated (base=%.2f, %d cells stamped)",
        fieldId, base, stamped))
    return true
end

--- SCS-039: paint every tracked field onto the map from the store, once, so the
--- moisture overlay is not blank on the first open. A fresh map (no .grle) is
--- the only one seeded: a map restored from its own savegame file is already
--- the per-pixel truth and must not be flattened back to field averages.
--- Relief variation is painted over the aggregate base coat so a field does not
--- read as one flat average.
---@return integer number of fields painted
function SoilMoistureSystem:seedMapFromStore()
    if not self:mapActive() then return 0 end
    if self.valueMap.loadedFromSave then
        -- RSF-F245 item 4: a map loaded from its own save is never flattened. One
        -- marking pass, pure Lua: it paints nothing and reads nothing native.
        self:_markRestoredFields()
        return 0
    end
    local count = 0
    local varied = 0
    for fid in pairs(self.fieldData) do
        if self:migrateFieldToMap(fid) then
            count = count + 1
            local d = self.fieldData[fid]
            local polys = self:_getCompleteFieldPolygons(fid)
            local base = self:_seedBase(d)
            if polys ~= nil and base ~= nil then
                if self:_seedMapRelief(polys, base) > 0 then
                    varied = varied + 1
                end
            end
        end
    end
    if count > 0 then
        csLog(string.format("Moisture map: seeded %d fields from the store (%d with relief variation)", count, varied))
    end
    return count
end

--- RSF-F245 item 4: the loaded-map marking pass. Every enumerated field with a
--- saved row applied this load is marked seeded; a row that installed a value
--- stays current and dirty, a row that installed none is unavailable
--- (NO_CURRENT_VALUE). A field with no saved row is left for the post-barrier
--- ground check. Idempotent.
---@return integer marked
function SoilMoistureSystem:_markRestoredFields()
    local marked, blank = 0, 0
    for fieldId, d in pairs(self.fieldData) do
        local row = self._restoreRows ~= nil and self._restoreRows[fieldId] or nil
        if row ~= nil then
            self._mapSeeded[fieldId] = true
            if row.valueInstalled == true then
                d.aggregateDirty = true
            else
                self:_markAggregateUnavailable(d, "NO_CURRENT_VALUE")
                blank = blank + 1
            end
            marked = marked + 1
        end
    end
    csLog(string.format("Moisture map: loaded from save; %d fields marked (%d with no saved value), nothing painted",
        marked, blank))
    return marked
end

--- True once the manager's restore barrier has applied for this mission.
function SoilMoistureSystem:_missionWaterReady()
    local m = self.manager
    return m ~= nil and type(m.isMissionWaterReady) == "function" and m:isMissionWaterReady() == true
end

--- Paint per-pixel relief variation over a field's aggregate base coat so the
--- moisture map is not one flat average per field. Low ground reads wetter by
--- the same SENS/MAX the store's relief pass uses, and the offsets sum to about
--- zero over the field, so the derived field mean is unchanged. Sampled on a
--- coarse grid to bound the one-time load cost.
---@param polys table the parcel's complete polygon collection ({ vx, vz, n } each)
---@param base number field aggregate moisture
---@return integer number of varied regions painted
function SoilMoistureSystem:_seedMapRelief(polys, base)
    if not self:mapActive() then return 0 end
    if getTerrainHeightAtWorldPos == nil or g_terrainNode == nil then return 0 end
    if type(polys) ~= "table" or #polys == 0 then return 0 end
    local grain = self.valueMap:getGrainMetres() or 2
    local step = math.max(grain * 4, 8)
    local half = step * 0.5
    -- One block grid over the parcel's bounding box, a block counted once when
    -- its centre lies in ANY polygon (the union, never a per-polygon repeat), and
    -- one mean height over that union (Design return 2026-09-09, section 2).
    local minX, maxX, minZ, maxZ = math.huge, -math.huge, math.huge, -math.huge
    for pi = 1, #polys do
        local p = polys[pi]
        for i = 1, p.n do
            if p.vx[i] < minX then minX = p.vx[i] end
            if p.vx[i] > maxX then maxX = p.vx[i] end
            if p.vz[i] < minZ then minZ = p.vz[i] end
            if p.vz[i] > maxZ then maxZ = p.vz[i] end
        end
    end
    if minX == math.huge then return 0 end
    local samples, count = {}, 0
    local limit = SoilMoistureSystem.MAP_DRAIN_MAX_BLOCKS
    local x = minX + half
    while x <= maxX and count < limit do
        local z = minZ + half
        while z <= maxZ and count < limit do
            if pointInAnyPolygon(x, z, polys) then
                local ok, h = pcall(getTerrainHeightAtWorldPos, g_terrainNode, x, 0, z)
                if ok and h ~= nil then
                    count = count + 1
                    samples[count] = { x = x, z = z, h = h }
                end
            end
            z = z + step
        end
        x = x + step
    end
    if count < 4 then return 0 end
    local meanH = 0
    for i = 1, count do meanH = meanH + samples[i].h end
    meanH = meanH / count
    local SENS = SoilMoistureSystem.CELL_SENS
    local MAX = SoilMoistureSystem.CELL_RELIEF_MAX
    local written = 0
    for i = 1, count do
        local offset = SENS * (meanH - samples[i].h)
        if offset > MAX then offset = MAX elseif offset < -MAX then offset = -MAX end
        if math.abs(offset) >= 0.001 then
            local m = math.max(0.0, math.min(1.0, base + offset))
            self.valueMap:writeValueAtWorld(samples[i].x, samples[i].z, m, half)
            written = written + 1
        end
    end
    return written
end

function SoilMoistureSystem:initialize()
    -- Subscribe to irrigation events immediately (don't depend on fieldManager being ready)
    if self.manager ~= nil and self.manager.eventBus ~= nil then
        self.manager.eventBus.subscribe("CS_IRRIGATION_STARTED", self.onIrrigationStarted, self)
        self.manager.eventBus.subscribe("CS_IRRIGATION_STOPPED", self.onIrrigationStopped, self)
    end

    -- SCS-039 v2.1 (SDS 3.4): server-side farmland ownership change revalidates
    -- pending positional membership. The engine installs the new ownership and
    -- publishes (farmlandId, farmId, loadFromSavegame) after it, which is when
    -- our cached field polygons go stale. Subscription is capability-guarded so
    -- an engine without the message (or a client peer) never subscribes.
    if g_server ~= nil and g_messageCenter ~= nil and MessageType ~= nil
       and MessageType.FARMLAND_OWNER_CHANGED ~= nil
       and g_messageCenter.subscribe ~= nil then
        g_messageCenter:subscribe(MessageType.FARMLAND_OWNER_CHANGED, self.onFarmlandOwnerChanged, self)
        self._farmlandSubscribed = true
    end

    -- SCS-041 §2: freeze the absorption mode once, now that the release gate and
    -- settings are readable. Frozen for the mission; there is no live toggle.
    self:_freezeAbsorptionConfig()

    self.isInitialized = true
end

-- Populate fieldData for every field on the map.
-- Uses g_fieldManager.fields directly (NPCFavor pattern) : more reliable than
-- g_currentMission.fieldManager:getFields() which can be nil until well after
-- isMissionStarted fires. Safe to call multiple times : skips fields already
-- in fieldData to preserve any save data loaded earlier.
-- Returns the number of NEW fields added. [SCS-036] The count now ALSO
-- includes backfilled records (a record that existed without a soilType,
-- detected and repaired here), so a client that backfills every field and
-- creates none reports the right work done rather than 0.
function SoilMoistureSystem:enumerateFields()
    if g_fieldManager == nil or g_fieldManager.fields == nil then
        csLog("SoilMoistureSystem: g_fieldManager unavailable : field enumeration deferred")
        return 0
    end

    -- currentSeason is a direct property on the environment object, not a method call.
    -- Normalise to 0-based (spring=0) : some FS25 builds return 1-based (1-4).
    local season = 0
    if g_currentMission ~= nil and g_currentMission.environment ~= nil then
        local rawSeason = g_currentMission.environment.currentSeason or 0
        if rawSeason >= 1 and rawSeason <= 4 then
            rawSeason = rawSeason - 1
        end
        season = rawSeason
    end
    local startMoisture = SoilMoistureSystem.SEASON_START_MOISTURE[season] or 0.50

    local count = 0
    for _, field in pairs(g_fieldManager.fields) do
        -- FS25: fields are identified by farmland ID. field.fieldId does not exist.
        local fid = field.farmland and field.farmland.id
        if fid ~= nil and self.fieldData[fid] == nil then
            -- field.posX/posZ are confirmed FS25 properties (set from polygon centroid in Field:load).
            -- field:getCenterOfFieldWorldPosition() returns the same values and is also valid.
            local cx = field.posX or 0
            local cz = field.posZ or 0
            self.fieldData[fid] = {
                fieldId        = fid,
                moisture       = startMoisture,
                soilType       = self:detectSoilType(field),
                irrigationGain = 0.0,
                centerX        = cx,
                centerZ        = cz,
                -- SCS-018: sparse per-cell store. cells[cx][cz] = { moisture = 0..1 }.
                -- cellSum/cellCount keep the derived aggregate O(1); relief is
                -- materialised once by the relief pass (called from CropStressManager
                -- after fields are ready). Absent cells simply read the aggregate.
                cells       = {},
                cellSum     = 0,
                cellCount   = 0,
                reliefScan  = false,
                -- RSF-F245 (Bob intake finding 2, option 1): a new record is
                -- explicitly dirty, so on a map loaded from its own save the first
                -- publication door reads the field's real ground instead of
                -- trusting the season start. aggregateDirty nil means clean.
                aggregateState = "CURRENT",
                aggregateDirty = true,
            }
            count = count + 1
            -- SCS-T7: a new field can lie under a parked Rainstar's cached bins.
            self:_dropLitreBins()
        elseif fid ~= nil and self.fieldData[fid] ~= nil and self.fieldData[fid].soilType == nil then
            -- [SCS-036] THE BACKFILL: a record that EXISTS but has no soilType
            -- (a pre-fix client, or a wire handler that joined without one)
            -- gets one detected and written. The field object is already in
            -- scope from the same loop, so no new lookup is needed. Idempotent:
            -- one detection per field per peer per session; every later rebuild
            -- is a no-op. Counted so the return contract reports the repair.
            self.fieldData[fid].soilType = self:detectSoilType(field)
            count = count + 1
        end
    end

    -- #282: the field's own area, from the engine (field.areaHa), summed over every
    -- engine field that carries the farmland id (the same set the outline collection
    -- uses). The area weights of the field value come from it. Refreshed on every
    -- enumeration, so a record that existed before it was known gets it too.
    local areaHaByFarmland = {}
    for _, field in pairs(g_fieldManager.fields) do
        local fid = field.farmland and field.farmland.id
        local ha = field.areaHa
        if fid ~= nil and type(ha) == "number" and ha == ha and ha > 0 and ha < math.huge then
            areaHaByFarmland[fid] = (areaHaByFarmland[fid] or 0) + ha
        end
    end
    for fid, ha in pairs(areaHaByFarmland) do
        local rec = self.fieldData[fid]
        if rec ~= nil then rec.areaM2 = ha * 10000 end
    end

    if count > 0 then
        csLog(string.format(
            "SoilMoistureSystem: %d fields enumerated (season %d, start moisture=%.0f%%)",
            count, season, startMoisture * 100
        ))
    end
    return count
end

--- Called every in-game hour.
---
--- SCS-037 COMPOSITION SEAM: `elapsedHours` defaults to 1, which is exactly
--- today's behaviour. SCS-037 replaces the hourly EDGE DETECTOR with a real
--- elapsed count, and when it lands it passes that count here and this path
--- integrates it without any further change. The map's pending-delta
--- accumulator is what makes that safe: a 72-hour catch-up is 72 hours of
--- weather added to the accumulator, which then spends whole raw steps once,
--- rather than 72 separate sub-step writes that would each floor to nothing.
---@param weather table
---@param elapsedHours number|nil  hours since the last tick (default 1)
---@param rainHours number|nil  SCS-037 round 2: how many of those hours brought
---  rain, reconstructed from SoilFertilizer's Water Record. nil (the normal case)
---  means the sky is held at its last-known state for the whole span, which is
---  round-1 behaviour and identical to what shipped.
function SoilMoistureSystem:hourlyUpdate(weather, elapsedHours, rainHours, positionalScheduleApplied, fieldDispositions)
    if not self.isInitialized then return end
    if weather == nil then return end
    local hours = math.max(1, math.floor(elapsedHours or 1))
    -- SCS-023: when the finite planner's positional pass already delivered the
    -- scheduled moisture, the incumbent field-wide accumulator is suppressed.
    -- Finite mode controls pump scarcity, not spatial truth. SDS 5.2: the
    -- suppression is PER FIELD when a disposition map is supplied (Accepted and
    -- Refused fields only); the whole-act bool remains for legacy callers that
    -- pass no map.
    self._positionalScheduleApplied = positionalScheduleApplied == true
    self._positionalFieldDispositions = fieldDispositions
    -- Clamped to the span: the record can never say it rained for more hours than
    -- the skip actually lasted.
    local wetHours = hours
    if rainHours ~= nil then
        wetHours = math.max(0, math.min(hours, rainHours))
    end

    -- SCS-018 RW unwind: SeasonalCropStress owns its whole moisture simulation.
    -- RealisticWeather remains a read-only WEATHER source through WeatherIntegration
    -- (temperature, rain); its moisture grid is neither read nor written. So the
    -- hourly path always runs our own simulation and there is no RW moisture sync.

    -- SCS-273: the span's water, the same on every field. f is read live, so a
    -- changed month length takes effect at the next hour.
    local f = WaterBalance.currentTimeFactor()
    local realHours = f * hours
    local rainMm = weather:getRainMm(wetHours, f)
    local et0Mm = weather:getSpanReferenceEt(hours, f, wetHours)
    -- SCS-274: part C's winter state for this tick (snow cover, frozen ground,
    -- melt water, mild snow as rain), set by onHourlyTick before this call. A
    -- call without it (the heat-wave simulation) is "no snow, not frozen, no
    -- melt". Used once, then cleared.
    local winter = self.winterTick or SoilMoistureSystem.NO_WINTER
    self.winterTick = nil
    local winterCovered = winter.snowCover == true
    local winterFrozen = winter.frozen == true
    local winterMeltMm = math.max(0, tonumber(winter.meltMm) or 0)
    -- Part C: in a time skip, hours with forecast snow brought no rain; and the
    -- share of the span the ground was frozen sends rain and field-wide
    -- irrigation to runoff (all of it when the whole span was frozen: col.frozen).
    rainMm = rainMm * math.max(0, math.min(1, tonumber(winter.rainShare) or 1))
    local shutShare = (not winterFrozen) and math.max(0, math.min(1, tonumber(winter.shutShare) or 0)) or 0
    local shutMm = math.max(0, tonumber(winter.shutMm) or 0)
    local shutRainMm = rainMm * shutShare
    rainMm = rainMm - shutRainMm + math.max(0, tonumber(winter.rainMm) or 0)

    -- currentHour is a direct property on the environment object, not a method call
    local env     = g_currentMission and g_currentMission.environment
    local hourKey = 0
    if env ~= nil then
        hourKey = (env.currentMonotonicDay or 0) * 24 + (env.currentHour or 0)
    end

    -- RSF-F247 item 5, door C (server only; the explicit guard does not rely on
    -- the caller): drop each refused or partial geometry entry once per hour key.
    if g_server ~= nil then
        self:_retryRefusedGeometry(hourKey)
    end
    -- RSF-F245 item 6: one publication refresh before the field loop, so previous,
    -- current, the critical compare and the debug line start from a refreshed value.
    self:refreshForPublication()

    -- Hoist SoilFertilizer integration reference outside the field loop : it is
    -- constant for the entire tick and resolving it per-field is wasteful.
    local sfInteg = self.manager and self.manager.soilFertilizerIntegration
    local sfHasEvap   = sfInteg ~= nil and type(sfInteg.getFieldEvapMod)   == "function"
    local sfHasStress = sfInteg ~= nil and type(sfInteg.getFieldStressMod) == "function"

    -- SCS-039 v2.1 (Iris fix): one provider revision advance per hourly act that
    -- actually changed readable moisture. A pending-only sub-step remainder
    -- never advances it.
    local readableChanged = false

    for fieldId, data in pairs(self.fieldData) do
        local soil = WaterBalance.soil(data.soilType)

        -- sfEvapMod = the per-field organic matter modifier from
        -- FS25_SoilFertilizer (if present; default 1.0). Part B: it scales soil
        -- evaporation only (a mulch and surface effect), not transpiration.
        local sfEvapMod = sfHasEvap and sfInteg:getFieldEvapMod(fieldId) or 1.0

        -- SCS-020 TRANSPIRATION FEEDBACK: a field with cells blocked by SF-52's
        -- viability mask draws less water and stays wetter; a field growing at
        -- excellent credit draws more and dries faster. Only transpiration
        -- (Tp) is scaled, never soil evaporation, so a blocked cell
        -- keeps its full soil drying (the pinned invariant). Duck-typed read of
        -- SF's getFieldGrowthSummary, neutral 1.0 when absent.
        local growthEvapMod = 1.0
        local summary = self:_growthSummary(fieldId)
        if summary ~= nil then
            local blocked    = summary.blockedFrac or 0
            local excellent  = summary.excellentFrac or 0
            growthEvapMod = SoilMoistureSystem.GROWTH_EVAP_MIN
            local v = 1 - SoilMoistureSystem.BLOCKED_WEIGHT * blocked
                     + SoilMoistureSystem.EXCELLENT_WEIGHT * excellent
            if v > growthEvapMod then growthEvapMod = v end
            if growthEvapMod > SoilMoistureSystem.GROWTH_EVAP_MAX then
                growthEvapMod = SoilMoistureSystem.GROWTH_EVAP_MAX
            end
        end
        -- SCS-274 (part B): the crop on the ground gives Kcb (FAO-56, #252), its
        -- height h, its root zone and its p (CropCoefficient.inputsForField). No
        -- crop gives Kcb 0, so a fallow field loses only soil evaporation.
        local crop = (CropCoefficient ~= nil)
            and CropCoefficient.inputsForField(self.manager and self.manager.fieldById, fieldId)
            or { kcb = 1.0, h = 1.0, deep = false, p = 0.55 }
        local kcb = crop.kcb

        -- SCS-023 v2.3 (SDS 5.2): a per-field disposition map suppresses ONLY the
        -- fields the positional pass accepted or refused this act; every other
        -- field keeps its incumbent field-wide accumulator. Legacy callers with
        -- no map keep the whole-act bool suppression.
        local suppressForField = false
        if self._positionalFieldDispositions ~= nil then
            suppressForField = self._positionalFieldDispositions[fieldId] == true
        else
            suppressForField = self._positionalScheduleApplied
        end
        -- The field-wide accumulator holds running systems' rates (store per real
        -- hour, IrrigationManager:getStoreRate); the one helper turns them into mm.
        local irrigMm, irrigWetMm = 0.0, 0.0
        local gainRate = self.irrigationGains[fieldId]
        if not suppressForField and gainRate ~= nil and IrrigationManager ~= nil then
            irrigMm = IrrigationManager.applicationMm(gainRate, hours, f)
            -- SCS-274: drip water does not wet the surface layer (spec B, a
            -- stated simplification); the rest of the field-wide water does.
            local dripRate = math.min(gainRate, self.irrigationGainsDrip[fieldId] or 0)
            irrigWetMm = IrrigationManager.applicationMm(gainRate - dripRate, hours, f)
        end
        local shutFieldMm = shutMm + shutRainMm + irrigMm * shutShare
        irrigMm, irrigWetMm = irrigMm * (1 - shutShare), irrigWetMm * (1 - shutShare)
        local inMm = rainMm + irrigMm + winterMeltMm

        -- RSF-F245: a field with no current value publishes nil, never a number.
        local prevMoisture = self:_currentAggregate(data)

        -- SCS-274 (part B), spec section 2: the tick's potentials (Tp = Kcb x
        -- ET0 x growth feedback; Ep = Ke x ET0 x organic matter), p from the
        -- real-day ETc of the last 24 game hours, the surface layer De (water
        -- in lowers it; E with Kr), and the crop's root-zone limit L.
        local tp, ep, few = WaterBalance.potentials(et0Mm, kcb, crop.h, growthEvapMod, sfEvapMod,
            winterCovered, winterFrozen)
        data.etcRing = data.etcRing or WaterBalance.newEtcRing()
        WaterBalance.pushEtc(data.etcRing, tp + ep, f, hours)
        local p = WaterBalance.adjustedP(crop.p, WaterBalance.dailyEtc(data.etcRing))
        self:_ensureLowerLayer(fieldId, data, soil)
        local de = data.evapDepl or 0
        if not winterFrozen then de = math.max(0, de - (rainMm + winterMeltMm + irrigWetMm)) end
        local eMm
        local deBefore = de
        eMm, de = WaterBalance.evaporateIntegrated(ep, de, soil.rewMm, soil.tewMm, few)
        data.evapDepl = de
        local limit = WaterBalance.rootZoneLimit(soil, p, crop.deep)
        local col = { inMm = inMm, e = eMm, tp = tp, limit = limit, lower = data.lowerMm, deep = crop.deep,
                      soil = soil, realHours = realHours, frozen = winterFrozen }

        local drainMm, taMm, drawMm, eTaken, stepped = 0.0, 0.0, 0.0, 0.0, false
        local runoffMm, noLosses = 0.0, false
        if self:mapActive() then
            -- SCS-039 MAP PATH, SCS-273 IN BANDS, SCS-274 IN Ks BANDS: the water
            -- in first (whole raw steps, carried), then the losses band by band
            -- (each band's Ks at its middle value), then drainage above field
            -- capacity. A partial or missing collection keeps the water pending
            -- (brief :28): nothing is shifted and nothing is dropped.
            -- The old-save reset could not paint this field's outline at load: try again.
            local retry = self._pendingRepaint ~= nil and self._pendingRepaint[fieldId] or nil
            if retry ~= nil and self:_writeFieldMoisture(fieldId, retry) ~= nil then
                self._pendingRepaint[fieldId] = nil
                readableChanged = true
            end
            local moved, r = self:_mapWaterHour(fieldId, data, soil, col)
            if moved then readableChanged = true end
            if r ~= nil then
                drainMm, taMm, drawMm, eTaken, stepped = r.drain, r.ta, r.lowerDraw, r.e, true
                runoffMm = winterFrozen and inMm or 0.0
                if r.lossesTaken == false then noLosses = true end
            end
            if r == nil or r.lossesTaken == false then
                -- No evaporation left the map this tick, so the surface layer
                -- does not dry either: keep De as the wetting left it.
                data.evapDepl = deBefore
            end
        elseif data.aggregateState == "UNAVAILABLE" then
            -- RSF-F245: after a native fail-closed, the non-map branches do no
            -- scalar arithmetic for a field that has no current value.
        elseif data.cellCount ~= nil and data.cellCount > 0 then
            -- Each cell takes the same water in and the same E (the field's
            -- surface layer); its Ks follows its own water plus the field's
            -- lower layer. Lower-layer flows are the mean over the cells.
            -- #282: the ground with no cell takes the same step as every cell, so
            -- the field value (the area-weighted mean) moves by the same water.
            local bg = self:_background(data)
            local newSum, n = 0, 0
            for cx, row in pairs(data.cells) do
                for cz, cell in pairs(row) do
                    local w, parts = WaterBalance.stepColumn(WaterBalance.valueToMm(cell.moisture, soil), col)
                    local nv = WaterBalance.mmToValue(w, soil)
                    if nv ~= cell.moisture then readableChanged = true end
                    cell.moisture = nv
                    newSum = newSum + nv
                    drainMm, taMm = drainMm + parts.drain, taMm + parts.ta
                    drawMm, eTaken = drawMm + parts.lowerDraw, eTaken + parts.e
                    runoffMm = runoffMm + parts.runoff
                    n = n + 1
                end
            end
            data.cellSum = newSum
            local bgNew, bgParts = bg, nil
            if bg ~= nil then
                local bw
                bw, bgParts = WaterBalance.stepColumn(WaterBalance.valueToMm(bg, soil), col)
                bgNew = WaterBalance.mmToValue(bw, soil)
                if bgNew ~= bg then readableChanged = true end
                data.background = bgNew
            end
            data.moisture = self:_zoneAggregate(data, data.background)
            if n > 0 then
                drainMm, taMm, drawMm, eTaken = drainMm / n, taMm / n, drawMm / n, eTaken / n
                runoffMm = runoffMm / n
                -- The flows are field means: the cells and the ground with no
                -- cell, each weighted by its area as _zoneAggregate does. With
                -- no area or cells that fill the field, the cells alone.
                local area = self:_fieldAreaM2(data)
                local cs = self:getCellSize()
                if bgParts ~= nil and area ~= nil and n * cs * cs < area then
                    local wc = n * cs * cs / area
                    local wb = 1 - wc
                    drainMm = wc * drainMm + wb * bgParts.drain
                    taMm = wc * taMm + wb * bgParts.ta
                    drawMm = wc * drawMm + wb * bgParts.lowerDraw
                    eTaken = wc * eTaken + wb * bgParts.e
                    runoffMm = wc * runoffMm + wb * bgParts.runoff
                end
            end
            stepped = true
        else
            local w, parts = WaterBalance.stepColumn(WaterBalance.valueToMm(data.moisture, soil), col)
            local nv = WaterBalance.mmToValue(w, soil)
            if nv ~= data.moisture then readableChanged = true end
            data.moisture = nv
            drainMm, taMm, drawMm, eTaken = parts.drain, parts.ta, parts.lowerDraw, parts.e
            runoffMm = parts.runoff
            stepped = true
        end
        -- The lower layer loses the field-mean draw and fills from the
        -- field-mean drainage; Tp, Ta and Ks are left for part D's stress hour
        -- (it runs after this in the same onHourlyTick).
        local drainOut = drainMm
        if stepped then
            if data.lowerMm ~= nil then
                data.lowerMm, drainOut = WaterBalance.fillLower(data.lowerMm, drawMm, drainMm, soil)
            end
            data.lastTp, data.lastTa = tp, taMm
            if tp > 0 and not noLosses then
                data.lastKs = math.min(1, taMm / tp)
            else
                -- No demand this tick (night, no crop) or nothing taken: Ta / Tp
                -- says nothing, so Ks comes from the stored water (eq. 84).
                -- On the map path the scalar waits for the aggregate read.
                local v = self:_currentAggregate(data) or data.moisture
                if type(v) == "number" then
                    local aw = math.min(WaterBalance.valueToMm(v, soil), soil.tawMm)
                        + ((crop.deep and data.lowerMm) or 0)
                    data.lastKs = WaterBalance.ks(aw, limit)
                end
            end
            if noLosses then
                -- The map could not count its bands: nothing was taken, so spec
                -- D's sums get nothing for this tick (the drainage still counts).
                data.lastTp, data.lastTa = 0.0, 0.0
            end
            -- Part C: plus the irrigation the frozen gate turned away since the last hour.
            runoffMm = runoffMm + shutFieldMm + (self.frozenRunoff[fieldId] or 0)
            self.frozenRunoff[fieldId] = nil
            data.lastE, data.lastDrainOut, data.lastRunoff = eTaken, drainOut, runoffMm
        else
            self.frozenRunoff[fieldId] = nil   -- part C: no stale backlog for the next stepped hour
            -- No water moved this tick (no current value, or the map kept it
            -- pending): nothing for part D's sums.
            data.lastTp, data.lastTa, data.lastE, data.lastDrainOut = 0.0, 0.0, 0.0, 0.0
        end
        data.lastP = p
        data.stressPoint = WaterBalance.stressValue(limit, crop.deep and data.lowerMm or 0, soil)
        data.rootDeep = crop.deep == true

        -- Publish moisture update event
        if self.manager ~= nil and self.manager.eventBus ~= nil then
            self.manager.eventBus.publish("CS_MOISTURE_UPDATED", {
                fieldId  = fieldId,
                previous = prevMoisture,
                current  = self:_currentAggregate(data),
            })
        end

        -- Critical threshold check (12-hour cooldown per field to avoid spam).
        -- Use getCriticalMoisture() so the player's settings value is honoured;
        -- falls back to the class constant if applySettings() hasn't run yet.
        -- SoilFertilizer pH modifier raises the threshold for acid/alkaline fields,
        -- and the compaction modifier sharpens the swing on compacted ground
        -- (crops become moisture-stressed at a higher moisture level when pH is
        -- poor or the soil is compacted). Both are Arrow-2 reads, never a write.
        local sfStressMod = sfHasStress and sfInteg:getFieldStressMod(fieldId) or 0.0
        local sfCompactMod = (sfInteg ~= nil and type(sfInteg.getFieldCompactMod) == "function")
            and sfInteg:getFieldCompactMod(fieldId) or 0.0
        local agg = self:_currentAggregate(data)
        -- RSF-F245: no critical event for a field with no current value.
        if agg ~= nil and agg <= (self:getCriticalMoisture() + sfStressMod + sfCompactMod) then
            local lastAlert = self.criticalAlertCooldown[fieldId] or -999
            if (hourKey - lastAlert) >= 12 then
                self.criticalAlertCooldown[fieldId] = hourKey
                if self.manager ~= nil and self.manager.eventBus ~= nil then
                    self.manager.eventBus.publish("CS_CRITICAL_THRESHOLD", {
                        fieldId       = fieldId,
                        moistureLevel = agg,
                    })
                end
            end
        end

        -- SCS-273 / SCS-274 (part A row 12, part B row 11): the span's water in
        -- mm. drain is the field-mean drainage out of the top layer (cells: the
        -- mean of the cells; map: the field-mean of the bands), "out" the part
        -- that left the root zone below the lower layer.
        if self.manager ~= nil and self.manager.debugMode and prevMoisture ~= nil and agg ~= nil then
            csLog(string.format(
                "Field %d: rain %.2f mm, irr %.2f mm, melt %.2f mm, ET0 %.2f mm, Kcb %.2f, h %.2f, few %.2f, "
                .. "Ep %.2f mm, E %.2f mm, De %.1f mm, p %.2f, etcDay %.2f mm, Tp %.2f mm, Ta %.2f mm, Ks %.2f, "
                .. "drain %.2f mm (out %.2f), top %.1f mm / TAW %d, lower %.1f mm / %.1f%s "
                .. "(%.1f%% -> %.1f%%, f=%.2f, %dh, cells=%d%s%s)",
                fieldId, rainMm, irrigMm, winterMeltMm, et0Mm, kcb, crop.h or 0, few, ep, eTaken, data.evapDepl or 0,
                p, WaterBalance.dailyEtc(data.etcRing) or 0, tp, taMm, data.lastKs or 1,
                drainMm, drainOut, WaterBalance.valueToMm(agg, soil), soil.tawMm,
                data.lowerMm or 0, WaterBalance.lowerTawMm(soil), crop.deep and " (drawn)" or "",
                prevMoisture * 100, agg * 100, f, hours, data.cellCount or 0,
                winterCovered and ", snow" or "",
                (winterFrozen or shutFieldMm > 0 or (data.lastRunoff or 0) > 0)
                    and string.format("%s, runoff %.2f mm", winterFrozen and ", frozen" or "", data.lastRunoff or 0) or ""
            ))
        end
    end
    -- SCS-039 v2.1 (Iris fix 4): a readable hourly mutation advances the provider
    -- revision once per transaction; a pending-only remainder never does.
    if readableChanged then
        self:_advanceMoistureRevision()
    end
end

--- SCS-273 / SCS-274: one span of water on the value map, in bands. `col` is
--- the field's column of spec B (water in, the field's E, Tp, L, the lower
--- layer, deep, frozen). Order (spec B section 2, build finding 2):
---   1. the water in, as one whole-field gain in whole raw steps (part A's
---      plan and carries: data.mapPending below field capacity, saved, and
---      data.mapPendingAbove above it);
---   2. the losses: the range below the crop's stress point is split into
---      KS_BANDS bands, plus one band above it; every band is counted first,
---      then each band loses E and its own Ta (Ks integrated at the band's middle
---      value), lowest band first, so a pixel moved down lands in a band that is
---      done and is never moved twice; each band keeps its own sub-step carry
---      (data.bandPending);
---   3. drainage above field capacity (part A's drainage bands).
--- Returns moved (readable ground changed) and the field means { e, ta,
--- lowerDraw, drain } (mm), or nil when no losses were taken (missing geometry
--- or an engine refusal: the water in stays pending, as in part A).
---
--- Stated limits: only data.mapPending and data.bandPending are saved; the
--- above-FC carry and the drainage carries start from 0 after a load (part A).
function SoilMoistureSystem:_mapWaterHour(fieldId, data, soil, col)
    self:migrateFieldToMap(fieldId)
    local inMm = col.frozen and 0 or (col.inMm or 0)
    local carryB = data.mapPending or 0
    local carryA = data.mapPendingAbove or 0
    local polys = self:_getCompleteFieldPolygons(fieldId)
    if polys == nil then
        data.mapPending = carryB + inMm
        data.mapPendingAbove = carryA + inMm
        return false, nil
    end
    local vm = self.valueMap
    local def = CropStressValueMap.LAYER_DEF
    local rawMin, rawMax = CropStressValueMap.RAW_MIN, CropStressValueMap.RAW_MAX
    local encode = function(v) return CropStressValueMap._encode(v, def) end
    local fcRaw = encode(WaterBalance.FC_VALUE)
    local moved = false

    -- 1. Water in.
    local gainOps, newB, newA = WaterBalance.planNetBands(inMm, carryB, carryA, soil, rawMin, fcRaw, rawMax)
    if #gainOps > 0 then
        local okOps, partly = vm:applyRawOps(polys, gainOps)
        if not okOps then
            -- The engine refused the add path. Give the water back to the
            -- carries rather than dropping it; if some bands already moved, keep
            -- the plan's carries instead (never count the water twice).
            if partly then
                data.mapPending, data.mapPendingAbove = newB, newA
                data.aggregateDirty = true
                return true, nil
            end
            data.mapPending = carryB + inMm
            data.mapPendingAbove = carryA + inMm
            return false, nil
        end
        moved = true
    end
    data.mapPending, data.mapPendingAbove = newB, newA

    -- 2. Losses in Ks bands.
    -- lossesTaken false: the bands could not be counted (an engine refusal or
    -- no written pixel), so no E or T was taken and part D gets no Tp this tick.
    local result = { e = 0.0, ta = 0.0, lowerDraw = 0.0, drain = 0.0, lossesTaken = true }
    local carries = data.bandPending or {}
    local nBands = SoilMoistureSystem.KS_BANDS
    local bands = {}
    if (col.e or 0) > 0 or (col.tp or 0) > 0 then
        local sv = WaterBalance.stressValue(col.limit or 0, col.deep and col.lower or 0, soil)
        local stressUnread = false
        local svRaw = (sv ~= nil and (col.tp or 0) > 0) and math.max(rawMin, math.min(fcRaw, encode(sv))) or nil
        if svRaw ~= nil then
            local stressCount = vm:countRawInPolygons(polys, rawMin, svRaw)
            stressUnread = type(stressCount) ~= "number"
            if not stressUnread and stressCount > 0 then
                local width = svRaw - rawMin + 1
                for k = 1, nBands do
                    local lo = rawMin + math.floor((k - 1) * width / nBands)
                    local hi = rawMin + math.floor(k * width / nBands) - 1
                    if lo <= hi then
                        bands[#bands + 1] = { k = k, lo = lo, hi = hi, count = vm:countRawInPolygons(polys, lo, hi) }
                    end
                end
            end
        end
        bands[#bands + 1] = { k = nBands + 1, lo = (svRaw or (rawMin - 1)) + 1, hi = rawMax,
                              count = vm:countRawInPolygons(polys, (svRaw or (rawMin - 1)) + 1, rawMax) }
        local total, unread = 0, stressUnread
        for _, b in ipairs(bands) do
            if type(b.count) ~= "number" then unread = true end
            total = total + (tonumber(b.count) or 0)
        end
        if unread or total <= 0 then
            result.lossesTaken = false
        else
            local lossOps, newCarries = {}, {}
            for idx = 1, 2 * (nBands + 1) do newCarries[idx] = carries[idx] or 0 end
            for _, b in ipairs(bands) do
                local n = tonumber(b.count) or 0
                if n > 0 then
                    local midRaw = (b.lo + math.min(b.hi, rawMax)) / 2
                    local midMm = WaterBalance.rawToMm(midRaw, soil, rawMin, fcRaw, rawMax)
                    local _, parts = WaterBalance.stepColumn(midMm, { inMm = 0, e = col.e, tp = col.tp,
                        limit = col.limit, lower = col.lower, deep = col.deep, soil = soil, realHours = 0 })
                    local topLoss = parts.e + parts.ta - parts.lowerDraw
                    result.e = result.e + n * parts.e
                    result.ta = result.ta + n * parts.ta
                    result.lowerDraw = result.lowerDraw + n * parts.lowerDraw
                    local ib, ia = 2 * b.k - 1, 2 * b.k
                    local ops, cb, ca = WaterBalance.planNetBands(-topLoss, newCarries[ib], newCarries[ia],
                        soil, rawMin, fcRaw, rawMax)
                    newCarries[ib], newCarries[ia] = cb, ca
                    for _, op in ipairs(ops) do
                        local lo, hi = math.max(op.lo, b.lo), math.min(op.hi, b.hi)
                        if lo <= hi then
                            lossOps[#lossOps + 1] = { op = op.op, lo = lo, hi = hi, value = op.value }
                        end
                    end
                end
            end
            result.e, result.ta, result.lowerDraw = result.e / total, result.ta / total, result.lowerDraw / total
            local refused = false
            if #lossOps > 0 then
                local okOps, partly = vm:applyRawOps(polys, lossOps)
                if not okOps and not partly then
                    -- Refused before any band moved: no water was taken this
                    -- tick, and the carries stay as they were.
                    result.e, result.ta, result.lowerDraw, result.lossesTaken = 0.0, 0.0, 0.0, false
                    refused = true
                else
                    moved = true
                end
            end
            if not refused then data.bandPending = newCarries end
        end
    end

    -- 3. Drainage runs only where water stands above field capacity (never on
    -- frozen ground); a field with none keeps no drainage carry.
    local above = (not col.frozen) and vm:countRawInPolygons(polys, fcRaw + 1, rawMax) or nil
    if above ~= nil and above > 0 then
        local drainOps, drainCarry = WaterBalance.planDrainBands(data.mapDrainCarry, soil, col.realHours, encode, rawMax)
        if #drainOps > 0 then
            -- The field-mean drainage feeds the lower layer: drainage keeps every
            -- pixel at or above field capacity, where the value is linear in mm,
            -- so the drop of the mean value gives the mean mm exactly.
            local _, before = vm:readAverageOfPolygons(polys)
            local okOps, partly = vm:applyRawOps(polys, drainOps)
            if okOps or partly then
                moved = true
                local _, after = vm:readAverageOfPolygons(polys)
                if type(before) == "number" and type(after) == "number" and before > after then
                    result.drain = (before - after) / (1 - WaterBalance.FC_VALUE) * soil.aboveFcMm
                end
            end
            if okOps then data.mapDrainCarry = drainCarry end
        else
            data.mapDrainCarry = drainCarry
        end
    elseif above == 0 then
        data.mapDrainCarry = nil
    end
    if not moved then return false, result end
    -- The bands move pixels by different amounts, so the field value is read
    -- back from the map (the derived aggregate), not shifted by one delta.
    data.aggregateDirty = true
    self:_refreshFieldAggregate(fieldId, data)
    return true, result
end

-- Returns moisture (0.0-1.0) for a field, or nil if unknown.
-- With a world position, returns the cell moisture where a cell exists,
-- else the field aggregate (SCS-018 positional getter, never nil).
-- Without a position, returns the derived aggregate.
--- SCS-039 THE CONCORDANCE: every read now also reports the GRAIN it was
--- measured at, in metres, as a second return. A consumer that cares can tell a
--- 2 m map reading from a 10-40 m cell reading; one that does not care ignores
--- the extra value and behaves exactly as it always has. That additive shape is
--- why all six existing consumers are untouched.
---@return number|nil moisture 0..1
---@return number|nil grainMetres
function SoilMoistureSystem:getMoisture(fieldId, x, z)
    -- SCS-039 v2.1: the third return is the provider revision. It is additive, so
    -- one- and two-value callers (FarmTablet, SoilFertilizer) stay compatible.
    local rev = self.moistureRevision or 1
    local d = self.fieldData[fieldId]
    if d == nil then return nil, nil, rev end

    -- SCS-039 v2.1 (Iris fix): a POSITIONAL query needs BOTH coordinates as
    -- finite numbers. Mixed nil coordinates and non-finite input are rejected,
    -- never silently downgraded to a field query.
    if (x ~= nil) ~= (z ~= nil) then return nil, nil, rev end
    if x ~= nil and (type(x) ~= "number" or x ~= x or math.abs(x) == math.huge
        or type(z) ~= "number" or z ~= z or math.abs(z) == math.huge) then
        return nil, nil, rev
    end

    -- RSF-F247 item 7: a positional read proves membership first, on TRUTH and
    -- ZONE and before the fail-closed test. A refused outline proves nothing.
    if x ~= nil and not self:_pointInParcel(fieldId, x, z) then
        return nil, nil, rev
    end

    -- SCS-039 v2.1 (Iris fix): a native provider that has failed closed for the
    -- mission answers UNAVAILABLE. Its retained zone cells and cached aggregate
    -- are never promoted as current ground, and no zone mutation may follow.
    if self.providerMode == "UNAVAILABLE_PENDING_RELOAD" then
        return nil, nil, rev
    end

    if x ~= nil and z ~= nil then
        if self:mapActive() then
            -- SCS-039 v2.1 (SDS 3.2/3.3): the point read is TYPED. A written
            -- pixel answers with its ACTUAL carrier grain; a benign unwritten or
            -- out-of-range pixel keeps the aggregate fallback at nil grain; a
            -- genuine native refusal (pcall threw) fails the provider closed for
            -- the mission and the read answers unavailable.
            local v, grain, outcome = self.valueMap:readValueAtWorld(x, z)
            if v ~= nil then return v, grain, rev end
            if outcome == "PROVIDER_REFUSAL" then
                self:_failNativeClosed("native point-read refusal")
                return nil, nil, rev
            end
            self:_refreshFieldAggregate(fieldId, d)
            -- RSF-F245 item 3: an unwritten point on an unavailable field answers
            -- nothing, like the provider-closed path.
            if d.aggregateState == "UNAVAILABLE" then return nil, nil, rev end
            return d.moisture, nil, rev
        end
        local cx, cz = self:worldToCell(x, z)
        local row = d.cells and d.cells[cx]
        local cell = row and row[cz]
        if cell ~= nil then return cell.moisture, self:getCellSize(), rev end
        -- SCS-039 v2.1 (Iris fix): an absent zone cell falls back at NIL grain,
        -- never a fabricated zone-cell grain. #282: the ground with no cell reads
        -- the field's background value, not the field value (which has the wet
        -- cells in it). A client has no background of its own; it reads the
        -- synced field value.
        if not self:_isRemoteClient() and (d.cellCount or 0) > 0 then
            local bg = self:_background(d)
            if bg ~= nil then return bg, nil, rev end
        end
        return self:getFieldAggregate(d), nil, rev
    end

    -- Field-level read.
    if self:mapActive() then
        -- SCS-039 v2.1 (SDS 3.2): under the native map the field scalar is the
        -- revisioned polygon aggregate, refreshed when a positional write marked
        -- it dirty. It is NEVER derived from the retained zone cells.
        self:_refreshFieldAggregate(fieldId, d)
        if d.aggregateState == "UNAVAILABLE" then return nil, nil, rev end
        return d.moisture, nil, rev
    end
    return self:getFieldAggregate(d), nil, rev
end

-- Derived field aggregate, O(1).
-- RSF-F245 item 2: while the fine map is active, retained cells NEVER answer: the
-- aggregate is the current slot, or nil when the field has no current value.
-- While the map is not active (ZONE), today's rule stands: the mean of the
-- materialised cells, else the field scalar.
function SoilMoistureSystem:getFieldAggregate(d)
    if d == nil then return nil end
    if self:mapActive() then
        if d.aggregateState == "UNAVAILABLE" then return nil end
        return d.moisture
    end
    -- #282: a client with the zone store reads the field value the server sent.
    -- Its own relief cells are never the field's value (they never travel and
    -- start from the synced value on their own).
    if self:_isRemoteClient() and type(d.moisture) == "number" then
        return d.moisture
    end
    if d.cellCount ~= nil and d.cellCount > 0 then
        return self:_zoneAggregate(d)
    end
    return d.moisture
end

--- #282: a multiplayer client: it has a client and no server of its own. A single
--- player game and a dedicated server both have g_server.
function SoilMoistureSystem:_isRemoteClient()
    return g_server == nil and g_client ~= nil
end

--- #282: the field's area in m2 from the engine's field size, or nil when it is
--- not known (a record built without it, or a field with no size). Callers then
--- keep the cell mean.
function SoilMoistureSystem:_fieldAreaM2(d)
    local a = d ~= nil and d.areaM2 or nil
    if type(a) == "number" and a == a and a > 0 and a < math.huge then return a end
    return nil
end

--- #282: the value the ground of this field that has no cell reads and takes.
--- With no cell it is the field value itself. With cells it is the stored
--- background; a record that has cells and no stored background (an old save, or
--- a record built by hand) uses the field value, which is what an old save did
--- with its saved value.
function SoilMoistureSystem:_background(d)
    if d == nil then return nil end
    local n = d.cellCount or 0
    if n > 0 then
        if type(d.background) == "number" then return d.background end
        if type(d.moisture) == "number" then return d.moisture end
        return d.cellSum / n
    end
    if type(d.moisture) == "number" then return d.moisture end
    return nil
end

--- #282: fix the background at the moment the first cell appears. Before that
--- the field value is the background, and it is the value of the whole field.
function SoilMoistureSystem:_ensureBackground(d)
    if (d.cellCount or 0) <= 0 then
        if type(d.moisture) == "number" then d.background = d.moisture end
    elseif type(d.background) ~= "number" then
        d.background = self:_background(d)
    end
end

--- #282: the field value on the zone store. The mean of the cells and the
--- background, each weighted by its area inside the field outline. Cells count
--- cellSize squared each (never more than the field), the background takes the
--- rest. A moisture value is a depth of the same soil, so the area mean of the
--- values is the mean in mm, then back to 0..1 by the same factor. With no area
--- known, or cells that cover the whole field, the cell mean is the answer.
function SoilMoistureSystem:_zoneAggregate(d, bg)
    local n = d.cellCount or 0
    if n <= 0 then return d.moisture end
    local cellMean = d.cellSum / n
    local area = self:_fieldAreaM2(d)
    if area == nil then return cellMean end
    local cs = self:getCellSize()
    local cellsArea = n * cs * cs
    if cellsArea >= area then return cellMean end
    bg = bg or self:_background(d)
    if bg == nil then return cellMean end
    return (d.cellSum * cs * cs + bg * (area - cellsArea)) / area
end

--- RSF-F245 item 2: the value a new cell, a relief cell or the map's base coat
--- starts from, whatever the mode. Only ZONE paths and the seed base use it; it
--- is never a read. #282: with cells it is the background (the ground that has no
--- cell), no longer the mean of the cells.
function SoilMoistureSystem:_fallbackAggregate(d)
    if d == nil then return nil end
    return self:_background(d)
end

--- RSF-F245 item 2: the seed base. The fallback value, else the field's own
--- last-known value (for a new field, its enumeration start moved aside by an
--- earlier unavailable read). Never 0.5; nil when there is none.
function SoilMoistureSystem:_seedBase(d)
    local v = self:_fallbackAggregate(d)
    if v ~= nil then return v end
    if d ~= nil and type(d.moistureLastKnown) == "number" then return d.moistureLastKnown end
    return nil
end

--- The value a publication may use: nil for a field with no current value (in
--- any mode), else getFieldAggregate.
function SoilMoistureSystem:_currentAggregate(d)
    if d == nil or d.aggregateState == "UNAVAILABLE" then return nil end
    return self:getFieldAggregate(d)
end

--- RSF-F245 item 1: mark a field's aggregate current. Dirty is left to the caller.
function SoilMoistureSystem:_markAggregateCurrent(d, value)
    d.moisture = value
    d.aggregateState = "CURRENT"
    d.aggregateUnavailableReason = nil
    d.moistureLastKnown = nil
end

--- RSF-F245 item 1: mark a field's aggregate unavailable. A numeric current value
--- moves to moistureLastKnown (memory only; never saved, sent or read as current);
--- the current slot empties; the field stays dirty so the next door reads again.
function SoilMoistureSystem:_markAggregateUnavailable(d, reason)
    if type(d.moisture) == "number" then d.moistureLastKnown = d.moisture end
    d.moisture = nil
    d.aggregateState = "UNAVAILABLE"
    d.aggregateUnavailableReason = reason
    d.aggregateDirty = true
end

--- RSF-F245 item 6: THE publication refresh. Every host path that reads
--- fieldData[*].moisture directly calls this once first. While the map is active
--- it refreshes every dirty field, current or unavailable, in ascending field id
--- order (the bench's fengari pairs is insertion ordered, so the order is made
--- explicit). Nothing under ZONE.
---@return integer refreshed
function SoilMoistureSystem:refreshForPublication()
    -- Host only. A pure client keeps the numbers the host sends; client truth is
    -- RSF-F249's (F245 brief :155, :186). Without this a client whose streamed map
    -- has no pixels for a field marks it unavailable and blanks the host's value.
    if g_server == nil then return 0 end
    if not self:mapActive() then return 0 end
    local ids = {}
    for fieldId, d in pairs(self.fieldData) do
        if d.aggregateDirty == true then ids[#ids + 1] = fieldId end
    end
    table.sort(ids)
    local refreshed = 0
    for _, fieldId in ipairs(ids) do
        if not self:mapActive() then break end
        local d = self.fieldData[fieldId]
        if d ~= nil then
            self:_refreshFieldAggregate(fieldId, d)
            refreshed = refreshed + 1
        end
    end
    return refreshed
end

--- SCS-039 v2.1 (SDS 3.2): refresh the cached native field aggregate when a
--- positional write has marked it dirty. Under TRUTH the scalar `d.moisture`
--- holds the polygon mean read from the map, never a mean of the zone cells. A
--- nil native answer leaves the last cached scalar in place rather than zeroing.
function SoilMoistureSystem:_refreshFieldAggregate(fieldId, d)
    if not self:mapActive() then return end
    -- RSF-F245: nil dirty means clean (the certified paired contract model), and
    -- every new record is created dirty (enumerateFields).
    if d.aggregateDirty ~= true then return end
    -- RSF-F245 item 3: typed outcomes, and no silent return. A provider without the
    -- typed polygon read is a capability refusal (Design, ledger a2ae501, Bob intake
    -- finding 3), tested before any geometry. No usable geometry is
    -- INVALID_FIELD_GEOMETRY. OK with a numeric mean makes the field current and
    -- clean. EMPTY, INVALID_FIELD_GEOMETRY and OK with no mean make it unavailable
    -- and leave it dirty, so a later door reads again; the old value never stays
    -- current. PROVIDER_REFUSAL marks the field unavailable too (the certified
    -- contract model's refresh) and takes the one-way fail-closed path.
    local outcome, mean, refusal
    if type(self.valueMap.readAverageOfPolygon) ~= "function"
       or type(self.valueMap.readAverageOfPolygons) ~= "function" then
        outcome, refusal = "PROVIDER_REFUSAL", "provider has no polygon-aggregate read"
    else
        -- The mean over the unique written cells of the whole parcel, never an
        -- average of polygon averages (Design return 2026-09-09, section 2). A
        -- partial collection is not published as a complete aggregate (brief
        -- :28): it is unavailable geometry until the retry doors complete it.
        local polys = self:_getCompleteFieldPolygons(fieldId)
        if polys == nil then
            outcome = "INVALID_FIELD_GEOMETRY"
        else
            outcome, mean = self.valueMap:readAverageOfPolygons(polys)
        end
    end
    if outcome == "OK" and mean ~= nil then
        self:_markAggregateCurrent(d, mean)
        d.aggregateDirty = false
    elseif outcome == "PROVIDER_REFUSAL" then
        if g_server ~= nil then
            self:_markAggregateUnavailable(d, "PROVIDER_REFUSAL")
        end
        self:_failNativeClosed(refusal or "polygon-aggregate refusal on field refresh")
    elseif g_server == nil then
        -- A pure client never marks a field unavailable from its own streamed map:
        -- it keeps the host's number, as before F245 (client truth is RSF-F249's).
    elseif outcome == "INVALID_FIELD_GEOMETRY" then
        self:_markAggregateUnavailable(d, "INVALID_FIELD_GEOMETRY")
    else
        self:_markAggregateUnavailable(d, "EMPTY")
        -- RSF-F247 item 3, call site b: the ground check is this branch's last act,
        -- and only for EMPTY (the certified model's refresh, model :97). OK with no
        -- mean, or an unknown outcome, is unavailable without a probe.
        if outcome == "EMPTY" and type(self._checkFieldGround) == "function" then
            self:_checkFieldGround(fieldId)
        end
    end
end

-- ============================================================
-- SCS-039 v2.1: PROVIDER REVISION AND HONEST PUBLIC READS (SDS 3.2).
-- The revision is one persisted server integer; every readable answer carries
-- it so an aggregate and a fine consumer can agree on which ground they saw.
-- ============================================================

--- The current server provider revision. Consumers stamp their reads with it and
--- a client never mints its own; it adopts the server value through the sync path.
function SoilMoistureSystem:getMoistureRevision()
    return self.moistureRevision or 1
end

--- True only while the native 2 m map is the current authority. A ZONE carrier,
--- an absent map, or a native provider that has failed closed for the mission all
--- answer false, so a consumer never draws a stale or partial fine map as current.
function SoilMoistureSystem:isMoistureMapCurrent()
    return self:mapActive() and self.providerMode == "TRUTH"
end

--- The live native map, and ONLY while it is current. nil otherwise, so the host
--- overlay falls back to the aggregate rather than drawing non-current bytes.
function SoilMoistureSystem:getMoistureDisplayMap()
    if not self:isMoistureMapCurrent() then return nil end
    return self.valueMap
end

--- Advance the persisted revision exactly once for a successful readable mutation.
--- A pending-only sub-step remainder must never call this.
function SoilMoistureSystem:_advanceMoistureRevision()
    self.moistureRevision = (self.moistureRevision or 1) + 1
    return self.moistureRevision
end

--- SCS-039 v2.1 (SDS 3.3): a native refusal AFTER TRUTH became the current
--- authority is a ONE-WAY transition for the rest of the mission. A native point
--- read, valid-polygon aggregate read, region write or native save that refuses
--- calls this one path. It changes the mode exactly once, makes the fine map
--- non-current and detaches it from public reads and the overlay (mapActive() now
--- answers false), HOLDS the readable revision, leaves BOTH accepted-water pending
--- stores intact, and never promotes the retained zone cells. Only the next
--- mission load selects a readable TRUTH or ZONE carrier again. Invalid geometry
--- and an empty polygon are NOT provider refusals and must never call this.
function SoilMoistureSystem:_failNativeClosed(reason)
    if self.providerMode ~= "TRUTH" then return end   -- once only, from current TRUTH
    self.providerMode = "UNAVAILABLE_PENDING_RELOAD"
    self._nativeFailedReason = reason
    -- SCS-T7: spreadLitres bins hold map pixels; the store mode changed, so drop them.
    self:_dropLitreBins()
    -- The revision is intentionally NOT advanced and the pending stores are left
    -- exactly as they are. The native handle is retained (not nil-ed) so teardown
    -- can still release the carrier; mapActive() is what detaches the reads.
    if csLog ~= nil then
        csLog("Moisture: native provider failed closed (" .. tostring(reason) ..
            "); reads fall to the aggregate then the cell store until the next load")
    end
end

--- SCS-039 v2.1 (SDS 3.3): the native-save call site. saveToSavegame already
--- requires the engine's inner true (slice 1); this routes its refusal through
--- the one fail-closed path so a save that never reached disk cannot leave the
--- mission still trusting the fine map. The per-field scalar rows the save
--- handler writes next are the honest degrade layer, and the next load re-selects
--- a readable TRUTH or ZONE carrier. Returns the literal save receipt.
---@param savegameDir string|nil
---@param filename string  RSF-F244: the slot name the save cut chose, written as is
function SoilMoistureSystem:saveNativeMap(savegameDir, filename)
    if self.valueMap == nil or not self.valueMap.available then return false end
    local savedOk = self.valueMap:saveToSavegame(savegameDir, filename) == true
    if not savedOk then
        self:_failNativeClosed("native save refusal")
    end
    return savedOk
end

-- THE SINGLE WRITE PATH (SCS-018 brief 3.3): read the cell, compute, write the
-- cell, adjust the field's running sum by the delta, in that order. All eight
-- simulation doors fold through here. Returns the new aggregate.
function SoilMoistureSystem:_writeCell(fieldId, cx, cz, newValue)
    local d = self.fieldData[fieldId]
    if d == nil then return nil end
    if d.cells == nil then d.cells = {} end
    if d.cellCount == nil then d.cellCount = 0 end
    if d.cellSum == nil then d.cellSum = 0 end
    newValue = math.max(0.0, math.min(1.0, newValue or 0))
    local row = d.cells[cx]
    if row == nil then
        row = {}
        d.cells[cx] = row
    end
    local cell = row[cz]
    if cell == nil then
        -- New cell seeds from the field's CURRENT aggregate (brief 3.2). RSF-F245:
        -- through the fallback helper; with no value at all it seeds at newValue.
        local seed = self:_fallbackAggregate(d) or newValue
        self:_ensureBackground(d)
        cell = { moisture = seed }
        row[cz] = cell
        d.cellCount = d.cellCount + 1
        d.cellSum = d.cellSum + seed
    end
    local delta = newValue - cell.moisture
    cell.moisture = newValue
    d.cellSum = d.cellSum + delta
    if not self:_isRemoteClient() then d.moisture = self:_zoneAggregate(d) end
    return self:getFieldAggregate(d)
end

-- Field-level write: adjusts the scalar and (where cells exist) every cell
-- uniformly, so the aggregate follows. Used by the weather/irrigation gains
-- that land field-wide (doors 1/5/7 keep their per-cell form where geometry
-- applies; this is the flat-gain fallback).
function SoilMoistureSystem:_writeFieldMoisture(fieldId, newValue)
    local d = self.fieldData[fieldId]
    if d == nil then return nil end
    newValue = math.max(0.0, math.min(1.0, newValue or 0))

    -- SCS-039: a field-level set must reach the MAP, or the daily re-derive
    -- reads the untouched ground back over it and the write silently reverts.
    -- That would make csSetMoisture and the sprayer path look like they worked
    -- for a few hours and then undo themselves, which is worse than refusing.
    if self:mapActive() then
        self:migrateFieldToMap(fieldId)
        -- A partial collection is never committed as a completed parcel-wide
        -- operation (brief :28): the replacement refuses and the caller keeps the
        -- old ground.
        local polys = self:_getCompleteFieldPolygons(fieldId)
        local painted = false
        if polys ~= nil then
            painted = self.valueMap:paintPolygons(polys, newValue) == true
        end
        -- SCS-039 v2.1 (Iris fix 2): a whole-field replacement commits ONLY when
        -- the native paint was accepted. A failed polygon binding or a thrown
        -- native write leaves BOTH pending stores, the cached scalar and the
        -- readable revision exactly as they were; the caller keeps the old ground.
        if not painted then
            return nil
        end
        -- The scalar is the derived aggregate, and a uniform paint makes the
        -- mean exactly the painted value. Any carried sub-step delta is now
        -- stale: it was accumulated against ground that no longer exists.
        -- SCS-039 v2.1: a whole-field replacement supersedes BOTH pending stores
        -- together, the field-wide carry and every positional leaf, or a stale
        -- leaf would re-spend onto ground the replacement already overwrote.
        d.mapPending = 0
        d.mapPendingAbove, d.mapDrainCarry = nil, nil
        self._mapWaterPending[fieldId] = nil
        self:_markAggregateCurrent(d, newValue)
        -- A uniform paint makes the polygon mean exactly newValue: cache is clean.
        d.aggregateDirty = false
        self:_advanceMoistureRevision()
        return newValue
    end

    if d.cellCount ~= nil and d.cellCount > 0 then
        -- #282: a field-wide set moves the ground with no cell and every cell by
        -- the same amount, measured from the field value, so the field value
        -- lands on newValue (up to the 0..1 clamp).
        local current = self:_zoneAggregate(d) or newValue
        local delta = newValue - current
        local sum = 0
        for _, row in pairs(d.cells) do
            for _, cell in pairs(row) do
                cell.moisture = math.max(0.0, math.min(1.0, cell.moisture + delta))
                sum = sum + cell.moisture
            end
        end
        d.cellSum = sum
        d.background = math.max(0.0, math.min(1.0, self:_background(d) + delta))
        newValue = self:_zoneAggregate(d, d.background) or newValue
    end
    self:_markAggregateCurrent(d, newValue)
    -- ZONE whole-field replacement is a readable mutation too.
    self:_advanceMoistureRevision()
    return newValue
end

-- Force-set moisture (debug console + SprayerIntegration). Field-level keeps
-- today's signature; the sprayer per-cell path calls _writeCell directly.
function SoilMoistureSystem:setMoisture(fieldId, value)
    if self.fieldData[fieldId] ~= nil then
        -- SCS-039 v2.1 (Iris fix 2): the receipt is the write result, so a
        -- whole-field replacement the native paint refused reports false.
        return self:_writeFieldMoisture(fieldId, value) ~= nil
    end
    return false
end

function SoilMoistureSystem:getFieldCount()
    local count = 0
    for _ in pairs(self.fieldData) do count = count + 1 end
    return count
end

-- ============================================================
-- SCS-018 RELIEF MATERIALISATION (brief 3.2)
-- A cell materialises when its relief offset from the field mean exceeds
-- the threshold:  offset = CELL_SENS * (meanHeight - cellHeight), clamped
-- to plus/minus CELL_RELIEF_MAX. The backstop cap bounds materialised cells
-- per field. Runs once per field after fields are ready.
-- ============================================================
function SoilMoistureSystem:materialiseRelief(fieldId)
    local d = self.fieldData[fieldId]
    if d == nil or d.reliefScan then return end

    -- MAINTENANCE row 91: the COMPLETE collection (the moisture brief's parcel domain,
    -- as the comment on _getCompleteFieldPolygons says), and the latch only after it
    -- is in hand. A refused or partial collection used to latch the pass for the
    -- mission before collecting, so a field whose first walk failed never had relief;
    -- now the pass is kept pending and _collectAndCacheGeometry runs it when the
    -- collection completes.
    local polys = self:_getCompleteFieldPolygons(fieldId)
    if polys == nil then
        self._reliefPending = self._reliefPending or {}
        self._reliefPending[fieldId] = true
        return
    end
    if self._reliefPending ~= nil then self._reliefPending[fieldId] = nil end
    d.reliefScan = true
    if d.cells == nil then d.cells = {} end
    if d.cellCount == nil then d.cellCount = 0 end
    if d.cellSum == nil then d.cellSum = 0 end
    self._reliefScanned[fieldId] = true

    local cs = self:getCellSize()
    -- Parcel bounding box over the complete collection, never a first match.
    local minX, maxX, minZ, maxZ = math.huge, -math.huge, math.huge, -math.huge
    for pi = 1, #polys do
        local p = polys[pi]
        for i = 1, p.n do
            if p.vx[i] < minX then minX = p.vx[i] end
            if p.vx[i] > maxX then maxX = p.vx[i] end
            if p.vz[i] < minZ then minZ = p.vz[i] end
            if p.vz[i] > maxZ then maxZ = p.vz[i] end
        end
    end
    local function inAny(cx, cz)
        for pi = 1, #polys do
            local p = polys[pi]
            if csPointInPolygon(cx, cz, p.vx, p.vz, p.n) then return true end
        end
        return false
    end

    -- Sample terrain height at every cell centre inside the parcel union,
    -- collect them, then materialise cells whose relief offset exceeds the
    -- threshold. Each cell centre is sampled once even when parcel polygons
    -- touch or overlap (the union is membership, not repeated per-polygon).
    local heights = {}
    local count = 0
    local cellMinX = math.floor(minX / cs)
    local cellMaxX = math.floor(maxX / cs)
    local cellMinZ = math.floor(minZ / cs)
    local cellMaxZ = math.floor(maxZ / cs)
    for cx = cellMinX, cellMaxX do
        for cz = cellMinZ, cellMaxZ do
            local wx = (cx + 0.5) * cs
            local wz = (cz + 0.5) * cs
            if inAny(wx, wz) then
                local ok, h = pcall(getTerrainHeightAtWorldPos, g_terrainNode, wx, 0, wz)
                if ok and h ~= nil then
                    count = count + 1
                    heights[count] = { cx = cx, cz = cz, h = h }
                end
            end
        end
    end
    if count == 0 then return end

    local meanH = 0
    for i = 1, count do meanH = meanH + heights[i].h end
    meanH = meanH / count

    -- RSF-F245 item 2: relief seeds from the fallback helper; with no value there is
    -- nothing honest to seed a cell from.
    local reliefSeed = self:_fallbackAggregate(d)
    if reliefSeed == nil then return end
    -- #282: the ground with no cell keeps the value it has now; relief cells start
    -- from it, so the field value does not move.
    self:_ensureBackground(d)
    local materialised = 0
    for i = 1, count do
        if materialised >= SoilMoistureSystem.CELL_BACKSTOP_CAP then break end
        local entry = heights[i]
        local offset = SoilMoistureSystem.CELL_SENS * (meanH - entry.h)
        if offset > SoilMoistureSystem.CELL_RELIEF_MAX then offset = SoilMoistureSystem.CELL_RELIEF_MAX end
        if offset < -SoilMoistureSystem.CELL_RELIEF_MAX then offset = -SoilMoistureSystem.CELL_RELIEF_MAX end
        if math.abs(offset) > SoilMoistureSystem.CELL_RELIEF_THRESHOLD then
            local cell = d.cells[entry.cx]
            if cell == nil then cell = {}; d.cells[entry.cx] = cell end
            cell[entry.cz] = { moisture = reliefSeed }
            d.cellCount = d.cellCount + 1
            d.cellSum = d.cellSum + cell[entry.cz].moisture
            materialised = materialised + 1
        end
    end

    csLog(string.format("Moisture store: field %d materialised %d/%d relief cells (mean=%.2f)",
        fieldId, materialised, count, meanH))
end

-- ============================================================
-- SCS-018 PER-CELL WATER (brief 3.5)
-- Water lands on places, not fields. These apply a gain at a specific cell,
-- materialising it if needed (the materialisation door for water application).
-- SCS-273: the gain is mm of water; the cell or pixel takes it on its own
-- place on the curve (below or above field capacity, by the field's soil).
-- Every pending store here holds mm.
-- ============================================================
function SoilMoistureSystem:_rawWaterStore(fieldId, x, z, gain)
    -- SCS-039 v2.1: return a literal boolean receipt. true = the accepted water
    -- joined its store (even a sub-step amount that floored to no write yet);
    -- false = an invalid field, non-positive gain or an unresolved position.
    -- SCS-023's COVER step consumes only this boolean.
    local d = self.fieldData[fieldId]
    if d == nil or type(gain) ~= "number" or gain <= 0 then return false end

    -- SCS-039 v2.1 (Iris fix): a native provider that has failed closed for the
    -- mission must never have its retained zone cells MUTATED as if they were
    -- current ground. Accepted water is still conserved into the field-wide
    -- pending namespace (pending-only, no revision) until the next mission load.
    if self.providerMode == "UNAVAILABLE_PENDING_RELOAD" then
        d.mapPending = (d.mapPending or 0) + gain
        return true
    end

    -- SCS-039: water lands on a PLACE, and on the map that place is a 2 m pixel
    -- instead of a 10-40 m cell. Read what is there, add the gain, write it back.
    -- QUANTISATION LAW (CropStressValueMap): the tick's gain, spread over the
    -- whole sector area, is far below one raw step (~0.0039 moisture). Writing
    -- it straight through floors to nothing and the map never moves while the
    -- cell store does. Accumulate per pixel and spend only whole raw steps, the
    -- same shape as the hourly weather path's mapPending.
    if self:mapActive() then
        self:migrateFieldToMap(fieldId)
        local px, pz = self.valueMap:worldToPixel(x, z)
        if px == nil then
            -- SCS-039 v2.1 (SDS 3.4): a member position whose native pixel cannot
            -- yet resolve is NOT dropped. Accepted water is never lost. Keep it as
            -- an UNRESOLVED positional leaf keyed by canonical world coordinates
            -- (never a fabricated pixel id) and carrying the source grain, so a
            -- later membership revalidation can re-key it onto a real pixel. This
            -- is pending-only: the readable revision does not advance.
            -- (Deterministic persistence + geometry-change re-key are a later slice.)
            local grain = (type(self.valueMap.getGrainMetres) == "function"
                and self.valueMap:getGrainMetres()) or 2
            local fieldAcc = self._mapWaterPending[fieldId]
            if fieldAcc == nil then fieldAcc = {}; self._mapWaterPending[fieldId] = fieldAcc end
            local leafKey = "WORLD:" .. x .. "," .. z
            local leaf = fieldAcc[leafKey]
            if leaf == nil then
                leaf = { status = "UNRESOLVED", worldX = x, worldZ = z, sourceWidth = grain, amount = 0 }
                fieldAcc[leafKey] = leaf
            end
            leaf.amount = leaf.amount + gain
            return true
        end
        local fieldAcc = self._mapWaterPending[fieldId]
        if fieldAcc == nil then fieldAcc = {}; self._mapWaterPending[fieldId] = fieldAcc end
        local key = px * 4096 + pz
        local pending = (fieldAcc[key] or 0) + gain
        -- SCS-039 v2.1 (SDS 3.4): debit pending only after the destination
        -- READ and WRITE both succeed exactly. A genuine native refusal at
        -- either point (SDS 3.3: a point-read or region-write refusal while
        -- TRUTH is current) fails the provider closed for the mission and
        -- keeps the FULL pre-spend amount in the pending store, so accepted
        -- water is never lost and no false revision is minted. The water was
        -- accepted into pending before the spend, so the receipt stays true.
        local current, _, readOutcome = self.valueMap:readValueAtWorld(x, z)
        if readOutcome == "PROVIDER_REFUSAL" then
            fieldAcc[key] = pending
            self:_failNativeClosed("native destination-read refusal on water spend")
            return true
        end
        if current == nil then
            -- RSF-F245 item 2: an unwritten destination with no current aggregate
            -- does not invent 0. The water stays pending and nothing is written.
            current = self:getFieldAggregate(d)
            if current == nil then
                fieldAcc[key] = pending
                return true
            end
        end
        -- SCS-273: whole raw steps of this pixel's band; the rest stays pending.
        local def = CropStressValueMap.LAYER_DEF
        local rawMin, rawMax = CropStressValueMap.RAW_MIN, CropStressValueMap.RAW_MAX
        local fcRaw = CropStressValueMap._encode(WaterBalance.FC_VALUE, def)
        local soil = WaterBalance.soil(d.soilType)
        local curRaw = CropStressValueMap._encode(current, def)
        local curMm = WaterBalance.rawToMm(curRaw, soil, rawMin, fcRaw, rawMax)
        local newRaw = WaterBalance.mmToRaw(curMm + pending, soil, rawMin, fcRaw, rawMax)
        if newRaw == curRaw and curRaw >= rawMax and pending > 0 then
            -- A saturated pixel takes no more: the water runs off, it is not kept.
            pending = 0
        end
        if newRaw ~= curRaw then
            local grain = self.valueMap:getGrainMetres() or 2
            local _, writeOutcome = self.valueMap:writeValueAtWorld(x, z,
                CropStressValueMap._decode(newRaw, def), grain * 0.5)
            if writeOutcome == "PROVIDER_REFUSAL" then
                fieldAcc[key] = pending
                self:_failNativeClosed("native region-write refusal on water spend")
                return true
            end
            local remainder = pending - (WaterBalance.rawToMm(newRaw, soil, rawMin, fcRaw, rawMax) - curMm)
            -- A saturated pixel sheds the rest (runoff), it does not hold it.
            if newRaw >= rawMax and remainder > 0 then remainder = 0 end
            fieldAcc[key] = remainder
            -- A whole-raw-step spend moved readable ground: the cached field
            -- aggregate is now stale, and the revision advances once.
            d.aggregateDirty = true
            self:_advanceMoistureRevision()
        else
            fieldAcc[key] = pending
        end
        -- Accepted. The field aggregate is re-derived from the map on the daily
        -- settle; a single pixel's gain is below the field-mean noise until then.
        return true
    end

    local cx, cz = self:worldToCell(x, z)
    local row = d.cells[cx]
    local cell = row and row[cz]
    if cell == nil then
        if (d.cellCount or 0) >= SoilMoistureSystem.CELL_BACKSTOP_CAP then
            -- #282: at the relief cap we cannot materialise a new cell. The water
            -- lands on ground that has no cell, so it goes to the background of
            -- the field, spread over the area the background covers (and, when
            -- the cells cover the whole field, over the cells). It stays in the
            -- soil; it no longer goes to the pending sub-step carry, which the
            -- zone store never spends. With no field area known the old
            -- pending carry stays. Accepted water is never discarded (SCS-039
            -- v2.1 SDS 3.4); a ceiling at 1.0 is the soil's own limit.
            if self:_waterToBackground(d, gain) then
                if not self:_isRemoteClient() then d.moisture = self:_zoneAggregate(d) end
                self:_advanceMoistureRevision()
            else
                d.mapPending = (d.mapPending or 0) + gain
            end
            return true
        end
        local seed = self:_fallbackAggregate(d)
        if seed == nil then
            -- RSF-F245: no current value to start the new cell from. Accepted water
            -- stays field-wide pending, like the cap branch above, rather than
            -- landing on an invented 0; pending-only does not advance the revision.
            d.mapPending = (d.mapPending or 0) + gain
            return true
        end
        -- #282: the new cell starts from the background (what the ground had
        -- before this water), not from the mean of the other cells.
        self:_ensureBackground(d)
        if row == nil then
            row = {}
            d.cells[cx] = row
        end
        cell = { moisture = seed }
        row[cz] = cell
        d.cellCount = d.cellCount + 1
        d.cellSum = d.cellSum + cell.moisture
    end
    -- SCS-T7: the running sum takes the change the cell really made. A cell at the
    -- saturation ceiling takes less than the gain; adding the full gain made the
    -- field aggregate drift above the mean of its cells.
    local before = cell.moisture
    cell.moisture = WaterBalance.addMm(before, gain, WaterBalance.soil(d.soilType))
    d.cellSum = d.cellSum + (cell.moisture - before)
    if d.cellSum > d.cellCount then d.cellSum = d.cellCount end
    -- Vera F1 (BUILD 19:44): keep the field scalar level with the cell aggregate.
    -- Readers are split: getMoisture/getFieldAggregate compute from cells, but the
    -- Esc field table and CropStressNetworkSyncBridge:serializeFields both paint
    -- the raw d.moisture scalar. Without this line water lands, cells rise, and
    -- every surface the player actually looks at keeps showing the old number.
    -- #282: the value is the area-weighted field value, computed here and not read
    -- back through getFieldAggregate.
    if not self:_isRemoteClient() then d.moisture = self:_zoneAggregate(d) end
    -- ZONE positional water moved readable ground: advance the revision and
    -- return the accept receipt.
    self:_advanceMoistureRevision()
    return true
end

--- #282: water that reaches ground with no cell and no cell can be made (the cap).
--- gain is the mm the write would have given one cell of cellSize squared. The
--- water raises the background by gain * cellArea / backgroundArea mm (at most to
--- saturation, by the field's soil). When the cells already cover the whole field there is no background
--- ground, and the water spreads over the cells. Returns false when the field
--- area is not known: the caller keeps the old carry.
function SoilMoistureSystem:_waterToBackground(d, gain)
    local area = self:_fieldAreaM2(d)
    if area == nil then return false end
    local n = d.cellCount or 0
    local cs = self:getCellSize()
    local cellArea = cs * cs
    local bgArea = area - n * cellArea
    if bgArea > 0 then
        local bg = self:_background(d)
        if bg == nil then return false end
        d.background = WaterBalance.addMm(bg, gain * cellArea / bgArea, WaterBalance.soil(d.soilType))
    elseif n > 0 then
        local share = gain / n
        local soil = WaterBalance.soil(d.soilType)
        local sum = 0
        for _, r in pairs(d.cells) do
            for _, c in pairs(r) do
                c.moisture = WaterBalance.addMm(c.moisture, share, soil)
                sum = sum + c.moisture
            end
        end
        d.cellSum = sum
    else
        return false
    end
    return true
end

-- ============================================================
-- SCS-041 §3: ONE PUBLIC WATER DOOR, ONE RAW OWNER
-- applyWaterAtCell stays the only public controlled-water entry. The storage
-- body above is now the private raw owner (_rawWaterStore). _applyRawWaterAtCell
-- wraps it to also report whether the readable answer moved, and
-- applyWaterAtCell accepts either one numeric gain (source-compatible with every
-- existing caller) or an SCS-023 coverage-span list routed through the
-- controlled boundary. The first return is always a literal boolean.
-- ============================================================

-- Private raw door: apply one numeric gain to storage and report acceptance
-- plus whether the readable answer changed. readableChanged is derived from the
-- moisture revision, which _rawWaterStore advances exactly when real ground
-- moved and never on a pending-only accept. (SCS-041 §3.)
function SoilMoistureSystem:_applyRawWaterAtCell(fieldId, x, z, gain)
    local revBefore = self.moistureRevision or 1
    local accepted = self:_rawWaterStore(fieldId, x, z, gain)
    if accepted ~= true then return false, false end
    -- SCS-274: the place's water wets the field's surface layer by its share of
    -- the field (one 2 m pixel on the map, one cell on the cell store).
    local unit
    if self:mapActive() and self.valueMap ~= nil and (self.valueMap.resolution or 0) > 0 then
        unit = (self.valueMap.terrainSize / self.valueMap.resolution) ^ 2
    else
        unit = (self:getCellSize() or 0) ^ 2
    end
    self:_wetSurfaceShare(fieldId, gain, unit)
    local readableChanged = (self.moistureRevision or 1) ~= revBefore
    -- SCS-041 §3: readable water landing before the config freezes pins the
    -- mission UNCAPPED, so a cap can never appear after uncapped water landed.
    if readableChanged and self._absorptionConfigFrozen ~= true then
        self._preFreezeWaterObserved = true
    end
    return true, readableChanged
end

local function finiteNumber(v)
    return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

local function finiteInteger(v)
    return finiteNumber(v) and math.floor(v) == v
end

-- Validate an SCS-023 coverage-span list: a non-empty array of
-- { firstWindowId, windowCount, requestedGainPerWindow }, each positive and
-- finite, in strictly ascending, non-overlapping window order. Returns the
-- summed total gain, or nil when anything is invalid (the caller then mutates
-- nothing). (SCS-041 §3.)
local function validateSpanList(spans)
    if type(spans) ~= "table" then return nil end
    local n = #spans
    if n <= 0 then return nil end
    local total, prevEnd = 0, nil
    for i = 1, n do
        local s = spans[i]
        if type(s) ~= "table"
                or not finiteInteger(s.firstWindowId)
                or not finiteInteger(s.windowCount) or s.windowCount < 1 or s.windowCount > 168
                or not finiteNumber(s.requestedGainPerWindow) or s.requestedGainPerWindow <= 0 then
            return nil
        end
        if prevEnd ~= nil and s.firstWindowId <= prevEnd then
            return nil   -- non-ascending or overlapping
        end
        prevEnd = s.firstWindowId + s.windowCount - 1
        total = total + s.requestedGainPerWindow * s.windowCount
    end
    if not finiteNumber(total) or total <= 0 then return nil end
    return total
end

-- The span-aware controlled boundary. Until the mission opens the
-- irrigation_absorption release row the mission is frozen UNCAPPED, so a valid
-- span list becomes exactly one raw write of its total gain (bar Group B:
-- "UNCAPPED performs one existing raw write"). The CAPPED capacity ledger is a
-- later slice; invalid span input mutates nothing. (SCS-041 §3/§6.)
function SoilMoistureSystem:_applyControlledWaterSpans(fieldId, x, z, spans)
    if self.fieldData[fieldId] == nil or not finiteNumber(x) or not finiteNumber(z) then
        return false
    end
    local total = validateSpanList(spans)
    if total == nil then return false end
    if self.absorptionMode ~= "CAPPED" then
        local accepted = self:_applyRawWaterAtCell(fieldId, x, z, total)
        return accepted == true
    end
    -- CAPPED: run each span through the capacity ledger at this position.
    for i = 1, #spans do
        local s = spans[i]
        self:_absorptionApplyOne(fieldId, x, z, s.firstWindowId + s.windowCount - 1,
            s.windowCount, s.requestedGainPerWindow)
    end
    return true
end

--- Part C: true while the ground is frozen and SCS is switched on.
function SoilMoistureSystem:_isGroundShut()
    local mgr = self.manager
    if mgr == nil or mgr.winterWater == nil then return false end
    if mgr.settings ~= nil and mgr.settings.enabled == false then return false end
    -- The same answer as isGroundFrozen(): until the first live tick after a load
    -- the state is "not known", and unknown ground takes water.
    if g_server ~= nil and not mgr.winterWater.live then return false end
    return mgr.winterWater:isFrozen()
end

--- The field-mean mm of one place's water (one map pixel or one store cell).
function SoilMoistureSystem:_countFrozenRunoff(fieldId, gainMm)
    local unit
    if self:mapActive() and self.valueMap ~= nil and (self.valueMap.resolution or 0) > 0 then
        unit = (self.valueMap.terrainSize / self.valueMap.resolution) ^ 2
    else
        unit = (self:getCellSize() or 0) ^ 2
    end
    local field = self.manager.fieldById ~= nil and self.manager.fieldById[fieldId] or nil
    local areaHa = field ~= nil and tonumber(field.areaHa) or nil
    if areaHa == nil or areaHa <= 0 or unit <= 0 then return end
    self.frozenRunoff[fieldId] = (self.frozenRunoff[fieldId] or 0) + gainMm * math.min(1, unit / (areaHa * 10000))
end

-- Public controlled-water entry (SCS-041 §3). One numeric gain, or a
-- coverage-span table routed through the controlled boundary. SCS-273: every
-- gain is mm of water (1 L per m2 = 1 mm). The first return is a literal boolean.
function SoilMoistureSystem:applyWaterAtCell(fieldId, x, z, gainOrSpans)
    -- RSF-F247 item 7: before any routing, the field is known, both coordinates are
    -- finite and the point lies inside the field's complete outline. Otherwise
    -- nothing is written and nothing enters either pending store.
    if self.fieldData[fieldId] == nil or not finiteNumber(x) or not finiteNumber(z) then
        return false
    end
    if not self:_pointInParcel(fieldId, x, z) then return false end
    -- Part C: frozen ground takes no water. The write is accepted (the water
    -- was pumped or sprayed and is paid for) and counted as runoff.
    if self:_isGroundShut() then
        local total
        if type(gainOrSpans) == "number" then total = gainOrSpans else total = validateSpanList(gainOrSpans) end
        if finiteNumber(total) and total > 0 then
            self:_countFrozenRunoff(fieldId, total)
            return true
        end
    end
    if type(gainOrSpans) == "number" then
        if self.absorptionMode == "CAPPED" then
            return self:_applyControlledNumeric(fieldId, x, z, gainOrSpans)
        end
        local accepted = self:_applyRawWaterAtCell(fieldId, x, z, gainOrSpans)
        return accepted == true
    elseif type(gainOrSpans) == "table" then
        return self:_applyControlledWaterSpans(fieldId, x, z, gainOrSpans)
    end
    return false
end

-- SCS-041 §5: resolve the actual carrier cell for a world position before
-- budgeting absorption. TRUTH on the native value map (physical pixel grain,
-- pixel coords, pixel-centre world position); ZONE on the fallback store (the
-- 10/20/40 m cell grain, cell coords, cell-centre world position). Returns a
-- descriptor table, or nil when the native pixel cannot resolve (the caller then
-- takes the neutral route and offers no runoff). Execution spacing is diagnostic
-- only and never substitutes for the storage grain.
function SoilMoistureSystem:_resolveProviderCell(worldX, worldZ)
    if not finiteNumber(worldX) or not finiteNumber(worldZ) then return nil end
    if self:mapActive() then
        local vm = self.valueMap
        local px, pz = vm:worldToPixel(worldX, worldZ)
        if px == nil then return nil end
        local grain = vm:getGrainMetres()
        if not finiteNumber(grain) or grain <= 0 then return nil end
        local cx, cz = vm:pixelCentreWorld(px, pz)
        if cx == nil then return nil end
        return {
            mode = "TRUTH", grain = grain,
            cellX = px, cellZ = pz, centerX = cx, centerZ = cz,
            cellKey = string.format("TRUTH:%g:%d:%d", grain, px, pz),
        }
    end
    local cs = self:getCellSize()
    if not finiteNumber(cs) or cs <= 0 then return nil end
    local cx, cz = self:worldToCell(worldX, worldZ)
    return {
        mode = "ZONE", grain = cs,
        cellX = cx, cellZ = cz,
        centerX = (cx + 0.5) * cs, centerZ = (cz + 0.5) * cs,
        cellKey = string.format("ZONE:%g:%d:%d", cs, cx, cz),
    }
end

-- SCS-T7: the spreadLitres bins (SoilMoistureSpread.lua) are dropped from here,
-- where the store, a field or an outline changes.
--- Drop every cached bin plan (a store, field or outline change).
function SoilMoistureSystem:_dropLitreBins()
    self._litreBinCache = setmetatable({}, { __mode = "k" })
end

-- SCS-041 §5: read local soil compaction (0..100) at a provider-cell centre
-- through SoilFertilizer, guarded and pcall-wrapped. Returns compaction, grain
-- only when the manager, the getter, a valid 0..100 value and a positive grain
-- are all present; otherwise nil, so the caller treats it as neutral compaction.
-- Never a field average and never an unlabelled fallback.
function SoilMoistureSystem:_readCompactionAtWorld(centerX, centerZ)
    local mission = g_currentMission
    if mission == nil then return nil end
    local mgr = mission.soilFertilityManager
    if mgr == nil or type(mgr.getSoilValueAtWorld) ~= "function" then return nil end
    local ok, value, grain = pcall(mgr.getSoilValueAtWorld, mgr, "compaction", centerX, centerZ)
    if not ok then return nil end
    if not finiteNumber(value) or value < 0 or value > 100 then return nil end
    if not finiteNumber(grain) or grain <= 0 then return nil end
    return value, grain
end

-- ============================================================
-- SCS-041 §6: THE HOURLY CAPACITY LEDGER
-- Ported faithfully from the SCS-041 contract model (the spec bar's Groups C-G).
-- The pure math is exposed as static functions so it is directly testable; the
-- per-cell/per-hour ledger lives on the instance and the raw door, compaction
-- read and SCS-042 runoff offer are injected so the same body serves production
-- and the bench.
-- ============================================================

-- One provider cell's absorption budget for one in-game hour, in mm (brief
-- §5.6, SCS-273 units):
--   baseMm * (1 - compaction/100) / agronomyRestriction
-- baseMm is the soil's infiltration for the game hour (mm per real hour x f,
-- SoilMoistureSystem:infiltrationMmPerGameHour). A nil/invalid restriction
-- refuses (INVALID_RESTRICTION). A nil compaction or nil grain is neutral
-- (factor 1.0), never a field-average fallback.
function SoilMoistureSystem.capacityPerHour(baseMm, compaction, compactionGrain, agronomyRestriction)
    if not finiteNumber(agronomyRestriction) or agronomyRestriction <= 0 then
        return nil, "INVALID_RESTRICTION"
    end
    if not finiteNumber(baseMm) or baseMm < 0 then return nil, "INVALID_SOIL" end
    local compactionFactor = 1.0
    if finiteNumber(compaction) and finiteNumber(compactionGrain) and compactionGrain > 0 then
        compactionFactor = 1.0 - math.max(0, math.min(100, compaction)) / 100
    end
    return baseMm * compactionFactor / agronomyRestriction, nil
end

--- SCS-273: a field's controlled-water infiltration for one game hour, mm (the
--- soil's mm per real hour x f).
function SoilMoistureSystem:infiltrationMmPerGameHour(fieldId)
    local d = self.fieldData[fieldId]
    local soil = WaterBalance.soil(d ~= nil and d.soilType or nil)
    return soil.infiltrationMmPerHour * WaterBalance.currentTimeFactor()
end

local function absorptionAppendSpan(spans, firstWindowId, windowCount, candidatePerWindow)
    if windowCount <= 0 or candidatePerWindow <= 0 then return end
    spans[#spans + 1] = {
        firstWindowId = firstWindowId,
        windowCount = windowCount,
        candidatePerWindow = candidatePerWindow,
    }
end

-- Plan one uniform request over [windowEnd-windowCount+1 .. windowEnd] against a
-- per-window capacity, isolating the single carried current-hour window (which
-- may already have spent part of its capacity) as its own exception span. At
-- most three compact candidate spans result. Pure. (Contract Group E.)
function SoilMoistureSystem.absorptionPlanSpan(requestPerWindow, capacity, windowEnd, windowCount,
                                               carriedWindowId, carriedUsed, carriedCapacity)
    local first = windowEnd - windowCount + 1
    local uniformAbsorbed = math.min(requestPerWindow, capacity)
    local uniformCandidate = requestPerWindow - uniformAbsorbed
    local totalAbsorbed = uniformAbsorbed * windowCount
    local totalCandidate = uniformCandidate * windowCount
    local spans = {}

    if carriedWindowId ~= nil and carriedWindowId >= first and carriedWindowId <= windowEnd then
        local exceptionCap = carriedCapacity or capacity
        local exceptionalRemaining = math.max(0, exceptionCap - carriedUsed)
        local exceptionalAbsorbed = math.min(requestPerWindow, exceptionalRemaining)
        local exceptionalCandidate = requestPerWindow - exceptionalAbsorbed
        totalAbsorbed = totalAbsorbed - uniformAbsorbed + exceptionalAbsorbed
        totalCandidate = totalCandidate - uniformCandidate + exceptionalCandidate

        absorptionAppendSpan(spans, first, carriedWindowId - first, uniformCandidate)
        absorptionAppendSpan(spans, carriedWindowId, 1, exceptionalCandidate)
        absorptionAppendSpan(spans, carriedWindowId + 1, windowEnd - carriedWindowId, uniformCandidate)
    else
        absorptionAppendSpan(spans, first, windowCount, uniformCandidate)
    end

    local currentAbsorbed = uniformAbsorbed
    if carriedWindowId == windowEnd then
        local exceptionCap = carriedCapacity or capacity
        currentAbsorbed = math.min(requestPerWindow, math.max(0, exceptionCap - carriedUsed))
    end

    return {
        firstWindowId = first,
        totalRequested = requestPerWindow * windowCount,
        totalAbsorbed = totalAbsorbed,
        totalCandidate = totalCandidate,
        currentAbsorbed = currentAbsorbed,
        spans = spans,
    }
end

-- Sum what the SCS-042 runoff sibling accepts across the candidate spans, each
-- clamped to its own candidate total; a thrown, negative, non-finite or
-- over-accepting answer contributes zero. (Contract Group F.)
local function absorptionAcceptedForSpans(spans, acceptFn)
    local accepted = 0
    for _, span in ipairs(spans) do
        local candidateTotal = span.candidatePerWindow * span.windowCount
        local result = 0
        if type(acceptFn) == "function" then
            local ok, value = pcall(acceptFn, span, candidateTotal)
            if ok then result = value end
        end
        if not finiteNumber(result) or result < 0 or result > candidateTotal then result = 0 end
        accepted = accepted + result
    end
    return accepted
end

local function absorptionValidWindow(windowEnd, windowCount)
    return finiteNumber(windowEnd) and math.floor(windowEnd) == windowEnd
        and finiteNumber(windowCount) and math.floor(windowCount) == windowCount
        and windowCount >= 1 and windowCount <= 168
end

local function absorptionCellRow(cells, cellKey)
    local row = cells[cellKey]
    if row == nil then
        row = { windowId = nil, used = 0, capacity = nil, providerMode = nil,
                providerGrain = nil, compactionGrain = nil }
        cells[cellKey] = row
    end
    return row
end

-- Lazily-initialised per-mission absorption ledger. Only the one carried current
-- window is retained as sparse state; historical windows expire after settlement.
function SoilMoistureSystem:_absorptionState()
    if self._absorption == nil then
        self._absorption = {
            cells = {},
            carriedWindowId = nil,
            lastObservedHour = nil,
            standDownThroughHourKey = nil,
            standDownAwaitingFirstValidHour = false,
            standDownReason = nil,
        }
    end
    return self._absorption
end

-- Apply one uniform request span at one resolved provider cell through the
-- capacity ledger. Faithful port of the contract model. Reads self.absorptionMode
-- and self.agronomyRestriction (frozen at mission config). args carries the
-- request, the resolved provider identity, baseMm (the soil's infiltration for
-- the game hour, mm) and the injected hooks:
--   rawWrite(localWrite) -> accepted           (production: the real raw door)
--   compactionReader(cx, cz) -> compaction, grain
--   acceptFn(span, candidateTotal) -> acceptedRunoff   (SCS-042 seam, nil = none)
-- Returns a result table { requestedGain, localWriteRequest, candidateSurplus,
-- acceptedSurplus, neutralReason }.
function SoilMoistureSystem:_applyAbsorptionSpan(args)
    local st = self:_absorptionState()
    local totalRequested = (args.requestPerWindow or 0) * (args.windowCount or 1)

    local function result(requested, localWrite, candidate, accepted, neutral)
        return {
            requestedGain = requested, localWriteRequest = localWrite,
            candidateSurplus = candidate, acceptedSurplus = accepted,
            providerGrainMetres = args.providerGrain, neutralReason = neutral,
        }
    end
    local function doRaw(localWrite)
        if type(args.rawWrite) == "function" then
            return args.rawWrite(localWrite) ~= false
        end
        return true
    end
    local function neutralWrite(reason)
        doRaw(totalRequested)
        return result(totalRequested, totalRequested, 0, 0, reason)
    end

    -- SDS 5.2: mission-frozen UNCAPPED performs one existing raw write only.
    if self.absorptionMode == "UNCAPPED" then
        doRaw(totalRequested)
        return result(totalRequested, totalRequested, 0, 0, "UNCAPPED")
    end

    if not absorptionValidWindow(args.windowEnd, args.windowCount) then
        return neutralWrite("INVALID_WINDOW")
    end
    if st.lastObservedHour ~= nil and args.windowEnd < st.lastObservedHour then
        return neutralWrite("CLOCK_REWIND")
    end
    if st.standDownAwaitingFirstValidHour then
        st.standDownAwaitingFirstValidHour = false
        st.standDownThroughHourKey = args.windowEnd
        st.standDownReason = st.standDownReason or "CORRUPT_STATE"
        return neutralWrite("RESTORE_STAND_DOWN")
    end
    if st.standDownThroughHourKey ~= nil then
        local marker = st.standDownThroughHourKey
        local windowStart = args.windowEnd - args.windowCount + 1
        if args.windowEnd <= marker then
            return neutralWrite("RESTORE_STAND_DOWN")
        end
        st.standDownThroughHourKey = nil
        st.standDownReason = nil
        local neutralCount = math.max(0, marker - windowStart + 1)
        if neutralCount > 0 then
            local prefixRequested = args.requestPerWindow * neutralCount
            doRaw(prefixRequested)
            local suffixArgs = {}
            for k, v in pairs(args) do suffixArgs[k] = v end
            suffixArgs.windowCount = args.windowCount - neutralCount
            local suffix = self:_applyAbsorptionSpan(suffixArgs)
            return result(totalRequested,
                prefixRequested + suffix.localWriteRequest,
                suffix.candidateSurplus, suffix.acceptedSurplus, "RESTORE_SPLIT")
        end
    end
    st.lastObservedHour = args.windowEnd

    if args.providerMode == nil or not finiteNumber(args.providerGrain) or args.providerGrain <= 0
            or args.cellKey == nil
            or not finiteNumber(args.providerCenterX) or not finiteNumber(args.providerCenterZ) then
        return neutralWrite("PROVIDER_UNAVAILABLE")
    end

    local row = absorptionCellRow(st.cells, args.cellKey)
    local firstWindowId = args.windowEnd - args.windowCount + 1
    if row.windowId ~= nil and row.windowId >= firstWindowId and row.windowId <= args.windowEnd
            and row.providerMode ~= nil
            and (row.providerMode ~= args.providerMode or row.providerGrain ~= args.providerGrain) then
        st.standDownThroughHourKey = args.windowEnd
        st.standDownReason = "PROVIDER_CHANGED"
        return neutralWrite("PROVIDER_CHANGED")
    end

    local carriedWindowId = row.windowId
    local carriedUsed = row.used
    local carriedCapacity = row.capacity
    local currentCapacity = row.capacity
    local compaction, compactionGrain = args.compaction, args.compactionGrain
    if row.capacity == nil or row.windowId ~= args.windowEnd then
        if type(args.compactionReader) == "function" then
            local ok, value, grain = pcall(args.compactionReader, args.providerCenterX, args.providerCenterZ)
            if ok then compaction, compactionGrain = value, grain
            else compaction, compactionGrain = nil, nil end
        end
        local cap = SoilMoistureSystem.capacityPerHour(args.baseMm, compaction, compactionGrain,
            self.agronomyRestriction)
        if cap == nil then return neutralWrite("CAPACITY_UNAVAILABLE") end
        currentCapacity = cap
    end

    local plan = SoilMoistureSystem.absorptionPlanSpan(args.requestPerWindow, currentCapacity,
        args.windowEnd, args.windowCount, carriedWindowId, carriedUsed, carriedCapacity)
    local accepted = absorptionAcceptedForSpans(plan.spans, args.acceptFn)
    local localWrite = plan.totalAbsorbed + plan.totalCandidate - accepted

    st.carriedWindowId = args.windowEnd
    row.windowId = args.windowEnd
    row.capacity = currentCapacity
    row.providerMode = args.providerMode
    row.providerGrain = args.providerGrain
    row.compactionGrain = compactionGrain
    row.fieldId = args.fieldId
    row.cellX = args.cellX
    row.cellZ = args.cellZ
    local priorUsed = ((carriedWindowId == args.windowEnd) and carriedUsed or 0)
    local rawAccepted = false
    if localWrite > 0 then
        rawAccepted = doRaw(localWrite)
    end
    row.used = priorUsed + (rawAccepted and plan.currentAbsorbed or 0)

    return result(plan.totalRequested, localWrite, plan.totalCandidate, accepted, nil)
end

-- SCS-041: resolve the provider cell for a position, build the ledger args (soil
-- factor from the field's soil type, the injected raw door, compaction reader
-- and the SCS-042 runoff seam) and apply one span through the capacity ledger.
function SoilMoistureSystem:_absorptionApplyOne(fieldId, x, z, windowEnd, windowCount, requestPerWindow)
    local cell = self:_resolveProviderCell(x, z)
    local args = {
        requestPerWindow = requestPerWindow, windowEnd = windowEnd, windowCount = windowCount,
        baseMm = self:infiltrationMmPerGameHour(fieldId), fieldId = fieldId,
        rawWrite = function(lw) return (self:_applyRawWaterAtCell(fieldId, x, z, lw)) end,
        compactionReader = function(cx, cz) return self:_readCompactionAtWorld(cx, cz) end,
        acceptFn = nil,
    }
    if cell ~= nil then
        args.providerMode = cell.mode
        args.providerGrain = cell.grain
        args.cellKey = cell.cellKey
        args.providerCenterX = cell.centerX
        args.providerCenterZ = cell.centerZ
        args.executionGrain = cell.grain
        args.cellX = cell.cellX
        args.cellZ = cell.cellZ
        -- SCS-041 §7: the SCS-042 runoff seam. When the manager carries a live
        -- runoff sibling, offer each compact candidate span the surplus over the
        -- source cell's hourly budget; the sibling picks one downhill destination
        -- inside the same cultivated field and returns what it accepted. The
        -- ORIGINAL source position (x, z), not the provider-cell centre, is the
        -- field-eligibility anchor the sibling forwards to the destination helper
        -- (owner-ratified correction 2026-09-05). An absent sibling leaves
        -- acceptFn nil, so every candidate folds back into the local write.
        -- absorptionAcceptedForSpans pcall-wraps the call and clamps the answer
        -- to each span's candidate total, so an over-accepting, negative or
        -- throwing sibling contributes zero.
        local mgr = self.manager
        local runoff = (mgr ~= nil) and mgr.runoffSystem or nil
        if runoff ~= nil and type(runoff.acceptSurplusSpan) == "function" then
            local providerGrain = cell.grain
            args.acceptFn = function(span)
                return runoff:acceptSurplusSpan(fieldId, x, z, providerGrain,
                    span.firstWindowId, span.windowCount, span.candidatePerWindow)
            end
        end
    end
    return self:_applyAbsorptionSpan(args)
end

-- SCS-041 §7 / SCS-042 §5: the private terminal destination helper, the ONLY
-- entry the SCS-042 runoff sibling calls back into. It re-applies the SCS-041
-- soil, optional compaction, Agronomy restriction and hourly-capacity rules at
-- one already-chosen downhill destination, commits only after literal raw
-- acceptance, and returns exactly the aggregate the destination absorbed.
--
-- Field eligibility (owner-ratified correction 2026-09-05): the SOURCE position
-- is the anchor. Resolve the one current cultivated polygon that contains the
-- source, then require the destination inside that same polygon. A shared
-- farmland id (a deed margin) is not membership. Missing or non-finite source
-- context, unavailable geometry, a source outside the field, or a destination
-- outside the source's field returns zero before any capacity or raw write. A
-- caller that omits the trailing source context gets zero, not a first-field
-- fallback.
--
-- The destination shares SCS-041's live capacity rows (keyed by the destination
-- provider cell), so competing sources in one window cannot overbook the last
-- headroom, and it never offers runoff again: a destination remainder stays
-- local at the source and never hops twice.
function SoilMoistureSystem:_acceptRunoffDestinationSpan(fieldId, destX, destZ, providerGrain,
                                                         firstWindowId, windowCount, candidateGainPerWindow,
                                                         sourceX, sourceZ)
    if not finiteNumber(destX) or not finiteNumber(destZ)
            or not finiteNumber(sourceX) or not finiteNumber(sourceZ)
            or not finiteNumber(providerGrain) or providerGrain <= 0
            or not finiteInteger(firstWindowId)
            or not finiteInteger(windowCount) or windowCount < 1 or windowCount > 168
            or not finiteNumber(candidateGainPerWindow) or candidateGainPerWindow <= 0 then
        return 0
    end
    local candidateTotal = candidateGainPerWindow * windowCount
    if not finiteNumber(candidateTotal) or candidateTotal <= 0 then return 0 end

    -- Field membership (runoff domain). The source falls in exactly ONE of the
    -- parcel's cultivated polygons; the destination must lie inside that same
    -- polygon. A farmland-id match alone is not eligibility, a point inside two
    -- polygons is ambiguous, and neither a missing parcel nor an outside
    -- destination can accept. (Owner-ratified field-boundary correction.)
    local polys = self:_getFieldPolygons(fieldId)
    if polys == nil then return 0 end
    local sourcePoly = nil
    for pi = 1, #polys do
        local p = polys[pi]
        if csPointInPolygon(sourceX, sourceZ, p.vx, p.vz, p.n) then
            if sourcePoly ~= nil then return 0 end   -- ambiguous source field
            sourcePoly = p
        end
    end
    if sourcePoly == nil then return 0 end
    if not csPointInPolygon(destX, destZ, sourcePoly.vx, sourcePoly.vz, sourcePoly.n) then return 0 end

    -- The destination's own carrier cell supplies its capacity budget.
    local cell = self:_resolveProviderCell(destX, destZ)
    if cell == nil then return 0 end

    local windowEnd = firstWindowId + windowCount - 1
    local st = self:_absorptionState()
    local row = absorptionCellRow(st.cells, cell.cellKey)

    -- Freeze the destination soil/compaction sample on the first touch of this
    -- cell/window; a later source in the same window reuses the frozen capacity.
    local currentCapacity = row.capacity
    local compactionGrain = row.compactionGrain
    if row.capacity == nil or row.windowId ~= windowEnd then
        local compaction, grain = self:_readCompactionAtWorld(cell.centerX, cell.centerZ)
        local cap = SoilMoistureSystem.capacityPerHour(self:infiltrationMmPerGameHour(fieldId), compaction, grain,
            self.agronomyRestriction)
        if cap == nil then return 0 end
        currentCapacity = cap
        compactionGrain = grain
    end

    local carriedWindowId = row.windowId
    local carriedUsed = row.used
    local carriedCapacity = row.capacity
    local plan = SoilMoistureSystem.absorptionPlanSpan(candidateGainPerWindow, currentCapacity,
        windowEnd, windowCount, carriedWindowId, carriedUsed, carriedCapacity)

    -- The destination writes only its capacity-absorbed portion; the surplus it
    -- cannot take folds back at the source. Nothing offered here can exceed the
    -- candidate total (belt and suspenders on the clamp).
    local localWrite = math.min(plan.totalAbsorbed, candidateTotal)
    if localWrite <= 0 then return 0 end

    local rawAccepted = (self:_applyRawWaterAtCell(fieldId, destX, destZ, localWrite)) == true
    if not rawAccepted then return 0 end

    -- Commit only after literal raw acceptance. Retain the one carried current
    -- window; historical windows in a catch-up span aggregate arithmetically.
    local priorUsed = ((carriedWindowId == windowEnd) and carriedUsed or 0)
    row.windowId = windowEnd
    row.capacity = currentCapacity
    row.providerMode = cell.mode
    row.providerGrain = cell.grain
    row.compactionGrain = compactionGrain
    row.fieldId = fieldId
    row.cellX = cell.cellX
    row.cellZ = cell.cellZ
    row.used = priorUsed + plan.currentAbsorbed

    return localWrite
end

-- SCS-041 §3/§4: the CAPPED numeric path. Resolve the current hour; a nil or
-- backward key takes the neutral raw route (no capacity row, no runoff). A valid
-- hour applies one current-hour window through the capacity ledger.
function SoilMoistureSystem:_applyControlledNumeric(fieldId, x, z, gain)
    local d = self.fieldData[fieldId]
    if d == nil or type(gain) ~= "number" or gain <= 0
            or not finiteNumber(x) or not finiteNumber(z) then
        return false
    end
    local env = g_currentMission ~= nil and g_currentMission.environment or nil
    local tg = (g_currentMission ~= nil and g_currentMission.timeGuard) or g_timeGuard
    local hourKey = SoilMoistureSystem.resolveCurrentHourKey(env, tg)
    if hourKey == nil then
        return (self:_applyRawWaterAtCell(fieldId, x, z, gain))
    end
    self:_absorptionApplyOne(fieldId, x, z, hourKey, 1, gain)
    return true
end

-- SCS-041 §2: freeze the mission absorption mode and agronomy restriction once,
-- at initialize. UNCAPPED unless the irrigation_absorption release row is
-- registered and live; if uncapped water already landed before the freeze the
-- mission stays UNCAPPED so a cap can never appear after the fact.
function SoilMoistureSystem:_freezeAbsorptionConfig()
    local registered = (ReleaseGate ~= nil and ReleaseGate.EXPERIMENTAL ~= nil
        and ReleaseGate.EXPERIMENTAL.irrigation_absorption ~= nil) == true
    local open = false
    if registered and ReleaseGate.isSystemLive ~= nil then
        open = ReleaseGate.isSystemLive("irrigation_absorption") == true
    end
    local profile = nil
    if OptionScalingResolver ~= nil and OptionScalingResolver.readProfile ~= nil then
        local sh = (g_currentMission ~= nil and g_currentMission.settingsHub) or nil
        profile = OptionScalingResolver.readProfile(sh)
    end
    local mode, restriction = SoilMoistureSystem.resolveMissionConfiguration(
        registered, open, SoilMoistureSystem.absorptionDeclaration(), profile)
    if self._preFreezeWaterObserved == true then
        mode, restriction = "UNCAPPED", 1.0
    end
    self.absorptionMode = mode
    self.agronomyRestriction = restriction
    self._absorptionConfigFrozen = true
    csLog(string.format("Absorption mode frozen: %s (agronomy restriction %.3f)",
        tostring(mode), restriction or 1.0))
end

-- ============================================================
-- SCS-041 §8: SCHEMA-3 SPARSE ABSORPTION PERSISTENCE
-- Faithful port of the contract model (spec bar Group I). Only the one carried
-- current-hour window is persisted, as a canonical, Adler-32-checked leaf that
-- SCS-039 nests inside its provider envelope (SCS-039 owns the envelope; this
-- adds only the leaf, no new save callback, timer, nonce or file). Old windows
-- expire on load; a corrupt, future or provider-mismatched leaf stands the
-- mission down conservatively rather than inventing capacity, and a stand-down
-- marker persists across the save so a suspicious hour is not re-consumed.
-- ============================================================

local function absorptionCanonicalNumber(value)
    return string.format("%.17g", value)
end

local function absorptionRowLess(a, b)
    if a.fieldId ~= b.fieldId then return a.fieldId < b.fieldId end
    if a.cellX ~= b.cellX then return a.cellX < b.cellX end
    return a.cellZ < b.cellZ
end

-- Canonical, numerically-sorted row encoding. One row is
--   fieldId,cellX,cellZ,capacity,used,compactionGrain   ("-" when no grain)
-- rows joined by ";". Returns the packed string and the sorted row array.
local function absorptionCanonicalRows(rows)
    local ordered = {}
    for i, row in ipairs(rows) do ordered[i] = row end
    table.sort(ordered, absorptionRowLess)
    local encoded = {}
    for i, row in ipairs(ordered) do
        encoded[i] = table.concat({
            tostring(row.fieldId), tostring(row.cellX), tostring(row.cellZ),
            absorptionCanonicalNumber(row.capacity), absorptionCanonicalNumber(row.used),
            row.compactionGrain == nil and "-" or absorptionCanonicalNumber(row.compactionGrain),
        }, ",")
    end
    return table.concat(encoded, ";"), ordered
end

local function absorptionAdler32(bytes)
    local a, b = 1, 0
    for i = 1, #bytes do
        a = (a + string.byte(bytes, i)) % 65521
        b = (b + a) % 65521
    end
    return string.format("%08X", b * 65536 + a)
end

-- Parse and revalidate a packed row string; returns the ordered rows, or nil if
-- any column is missing, out of range, non-canonical (re-encoding differs) or a
-- duplicate cell. used may never exceed capacity.
local function absorptionParseRows(packed)
    local rows = {}
    if packed == "" then return rows end
    for encoded in string.gmatch(packed or "", "([^;]+)") do
        local cols = {}
        for value in string.gmatch(encoded, "([^,]+)") do cols[#cols + 1] = value end
        if #cols ~= 6 then return nil end
        local fieldId, cellX, cellZ = tonumber(cols[1]), tonumber(cols[2]), tonumber(cols[3])
        local capacity, used = tonumber(cols[4]), tonumber(cols[5])
        local compactionGrain = cols[6] == "-" and nil or tonumber(cols[6])
        if not finiteNumber(fieldId) or math.floor(fieldId) ~= fieldId or fieldId <= 0
                or not finiteNumber(cellX) or math.floor(cellX) ~= cellX
                or not finiteNumber(cellZ) or math.floor(cellZ) ~= cellZ
                or not finiteNumber(capacity) or capacity < 0
                or not finiteNumber(used) or used < 0 or used > capacity
                or (compactionGrain ~= nil and (not finiteNumber(compactionGrain) or compactionGrain <= 0)) then
            return nil
        end
        rows[#rows + 1] = {
            fieldId = fieldId, cellX = cellX, cellZ = cellZ,
            capacity = capacity, used = used, compactionGrain = compactionGrain,
        }
    end
    local canonical, ordered = absorptionCanonicalRows(rows)
    if canonical ~= packed then return nil end
    for i = 2, #ordered do
        local a, b = ordered[i - 1], ordered[i]
        if a.fieldId == b.fieldId and a.cellX == b.cellX and a.cellZ == b.cellZ then return nil end
    end
    return ordered
end

-- Pack the one carried current window's capacity rows plus any live stand-down
-- marker into an outer-schema-3 / absorption-schema-2 leaf. Only rows on the
-- carried window are packed (historical windows have already expired). Returns
-- the leaf table SCS-039 attaches to its envelope. (Spec Group I.)
function SoilMoistureSystem:packAbsorptionWindow()
    local st = self:_absorptionState()
    local windowId, cells = st.carriedWindowId, st.cells
    local rows, providerMode, providerGrain = {}, nil, nil
    for _, row in pairs(cells) do
        if windowId ~= nil and row.windowId == windowId then
            providerMode = providerMode or row.providerMode
            providerGrain = providerGrain or row.providerGrain
            rows[#rows + 1] = {
                fieldId = row.fieldId, cellX = row.cellX, cellZ = row.cellZ,
                capacity = row.capacity, used = row.used, compactionGrain = row.compactionGrain,
            }
        end
    end
    local packed, ordered = absorptionCanonicalRows(rows)
    return {
        outerSchema = 3,
        schema = 2,
        windowId = windowId,
        providerMode = providerMode,
        providerGrainMetres = providerGrain,
        standDownThroughHourKey = st.standDownThroughHourKey,
        standDownAwaitingFirstValidHour = st.standDownAwaitingFirstValidHour == true,
        standDownReason = st.standDownReason,
        rowCount = #ordered,
        rowsPacked = packed,
        rowsAdler32 = absorptionAdler32(packed),
    }
end

-- Restore an absorption leaf into the current-hour ledger, replacing (never
-- adding to) any prior rows. UNCAPPED missions ignore it; an absent leaf means
-- no prior state; a schema-2 outer save predates absorption entirely. A live
-- stand-down marker restores before capacity rows and normalizes a future or
-- unreadable-hour marker to the conservative bound. An ordinary window in the
-- future/past, a provider mismatch, an Adler or row-count mismatch or a
-- malformed block never restores partial rows. Returns ok, dispositionReason.
-- (Spec Group I.)
function SoilMoistureSystem:loadAbsorptionWindow(block, liveMode, liveGrain, currentHour)
    local st = self:_absorptionState()
    st.cells = {}
    st.carriedWindowId = nil
    st.standDownThroughHourKey = nil
    st.standDownAwaitingFirstValidHour = false
    st.standDownReason = nil

    if self.absorptionMode == "UNCAPPED" then return true, "UNCAPPED_IGNORED" end
    if block == nil then return true, "EMPTY_ABSORPTION" end
    if block.outerSchema == 2 then return true, "MIGRATED_SCHEMA_2" end

    local function reject(reason)
        if finiteInteger(currentHour) then
            st.standDownThroughHourKey = currentHour
        else
            st.standDownAwaitingFirstValidHour = true
        end
        st.standDownReason = (reason == "PROVIDER_MISMATCH") and "PROVIDER_MISMATCH" or "CORRUPT_STATE"
        return false, reason
    end

    if block.outerSchema ~= 3 or (block.schema ~= 1 and block.schema ~= 2) then
        return reject("MALFORMED_BLOCK")
    end

    if block.schema == 2 then
        local marker = block.standDownThroughHourKey
        local awaiting = block.standDownAwaitingFirstValidHour == true
        local reasonOk = block.standDownReason == nil
            or block.standDownReason == "CORRUPT_STATE"
            or block.standDownReason == "PROVIDER_MISMATCH"
            or block.standDownReason == "PROVIDER_CHANGED"
        if (marker ~= nil and (not finiteNumber(marker) or math.floor(marker) ~= marker))
                or (marker ~= nil and awaiting) or not reasonOk then
            return reject("MALFORMED_MARKER")
        end
        if marker ~= nil or awaiting then
            if awaiting then
                st.standDownAwaitingFirstValidHour = true
                st.standDownReason = block.standDownReason or "CORRUPT_STATE"
            elseif not finiteInteger(currentHour) then
                st.standDownAwaitingFirstValidHour = true
                st.standDownReason = "CORRUPT_STATE"
            elseif marker > currentHour then
                st.standDownThroughHourKey = currentHour
                st.standDownReason = "CORRUPT_STATE"
            else
                st.standDownThroughHourKey = marker
                st.standDownReason = block.standDownReason or "CORRUPT_STATE"
            end
            return true, "RESTORED_STAND_DOWN"
        end
    end

    if block.windowId == nil and block.rowCount == 0 and block.rowsPacked == ""
            and block.rowsAdler32 == absorptionAdler32("") then
        return true, "EMPTY_ABSORPTION"
    end

    if not finiteNumber(block.windowId) or math.floor(block.windowId) ~= block.windowId
            or (block.providerMode ~= "TRUTH" and block.providerMode ~= "ZONE")
            or not finiteNumber(block.providerGrainMetres) or block.providerGrainMetres <= 0
            or not finiteNumber(block.rowCount) or math.floor(block.rowCount) ~= block.rowCount
            or type(block.rowsPacked) ~= "string" or type(block.rowsAdler32) ~= "string" then
        return reject("MALFORMED_BLOCK")
    end
    if not finiteInteger(currentHour) then return reject("UNREADABLE_CURRENT_HOUR") end
    if block.windowId > currentHour then return reject("FUTURE_WINDOW") end
    if block.windowId < currentHour then return true, "EXPIRED_WINDOW" end
    if block.providerMode ~= liveMode or block.providerGrainMetres ~= liveGrain then
        return reject("PROVIDER_MISMATCH")
    end
    if absorptionAdler32(block.rowsPacked) ~= block.rowsAdler32 then return reject("ADLER_MISMATCH") end
    local rows = absorptionParseRows(block.rowsPacked)
    if rows == nil or #rows ~= block.rowCount then return reject("ROW_MISMATCH") end

    for _, row in ipairs(rows) do
        local key = string.format("%s:%g:%d:%d", liveMode, liveGrain, row.cellX, row.cellZ)
        st.cells[key] = {
            fieldId = row.fieldId, cellX = row.cellX, cellZ = row.cellZ,
            capacity = row.capacity, used = row.used, compactionGrain = row.compactionGrain,
            providerMode = liveMode, providerGrain = liveGrain, windowId = block.windowId,
        }
    end
    st.carriedWindowId = block.windowId
    return true, "RESTORED"
end

-- Drop capacity rows whose field is no longer live (field sold or removed), so
-- a stale field id cannot carry capacity forward. Returns the count removed.
-- (Spec I84; the parcel-domain owner supplies the live-field set.)
function SoilMoistureSystem:pruneAbsorptionMissingFields(liveFields)
    local st = self:_absorptionState()
    local removed = 0
    for key, row in pairs(st.cells or {}) do
        if liveFields[row.fieldId] ~= true then
            st.cells[key] = nil
            removed = removed + 1
        end
    end
    return removed
end

-- ============================================================
-- SCS-018 DAILY SETTLE (brief 3.4): decay + drainage on the day cadence.
-- Settled once per elapsed in-game day via Time Guard (server) or the fallback
-- day-change hook. Decay conserves the field total exactly (measured).
-- ============================================================
function SoilMoistureSystem:settleDaily(boundariesCrossed)
    local days = math.max(1, boundariesCrossed or 1)
    -- Part C: no water moves within a field on frozen ground. The state at the
    -- settle decides for the whole span, and the skipped days are not owed later.
    local shut = self:_isGroundShut()

    -- SCS-039: on the map, the daily settle is also where the field scalar is
    -- RE-DERIVED from the ground rather than trusted. The hourly path keeps it
    -- exact for uniform shifts, but positional writes (a pivot wetting its
    -- circle) move the real mean by an area fraction we do not track per write.
    -- Re-deriving once a day makes the scalar self-correcting instead of
    -- slowly drifting away from the map it is supposed to describe.
    if self:mapActive() then
        -- Instrumented: the brief's one open measurement is the in-game frame
        -- cost of this pass, so it is measured rather than estimated. Read it
        -- with csMapStats.
        local t0 = (g_currentMission ~= nil and g_currentMission.time) or nil
        local fields, blocks = 0, 0
        for fieldId, d in pairs(self.fieldData) do
            local drained = not shut and self:_drainFieldOnMap(fieldId, days)
            if drained then
                fields = fields + 1
                blocks = blocks + (self._lastFieldBlocks or 0)
            end
            -- RSF-F245 item 3: the settle re-derive follows the refresh rules and never
            -- writes nil into the current slot. OK with a mean makes the field current
            -- and clean; EMPTY, OK with no mean and missing geometry make it
            -- unavailable and dirty; a refusal (a missing typed read included, ledger
            -- a2ae501) marks the field unavailable and fails the provider closed.
            local outcome, mean, refusal
            if type(self.valueMap.readAverageOfPolygon) ~= "function"
               or type(self.valueMap.readAverageOfPolygons) ~= "function" then
                outcome, refusal = "PROVIDER_REFUSAL", "provider has no polygon-aggregate read"
            else
                local polys = self:_getCompleteFieldPolygons(fieldId)
                if polys == nil then
                    outcome = "INVALID_FIELD_GEOMETRY"
                else
                    outcome, mean = self.valueMap:readAverageOfPolygons(polys)
                end
            end
            if outcome == "OK" and mean ~= nil then
                self:_markAggregateCurrent(d, mean)
                d.aggregateDirty = false
            elseif outcome == "PROVIDER_REFUSAL" then
                self:_markAggregateUnavailable(d, "PROVIDER_REFUSAL")
                self:_failNativeClosed(refusal or "polygon-aggregate refusal on daily settle")
                break
            elseif outcome == "INVALID_FIELD_GEOMETRY" then
                self:_markAggregateUnavailable(d, "INVALID_FIELD_GEOMETRY")
            else
                self:_markAggregateUnavailable(d, "EMPTY")
                -- RSF-F247 item 3, call site b, only for EMPTY (model :97).
                if outcome == "EMPTY" and type(self._checkFieldGround) == "function" then
                    self:_checkFieldGround(fieldId)
                end
                if not self:mapActive() then break end
            end
        end
        self._lastSettleFields = fields
        self._lastSettleBlocks = blocks
        if t0 ~= nil and g_currentMission.time ~= nil then
            self._lastSettleMs = g_currentMission.time - t0
        end
        self._lastSettledDay = (g_currentMission ~= nil and g_currentMission.environment ~= nil
            and g_currentMission.environment.currentMonotonicDay) or nil
        return
    end

    -- SCS-273: the fraction is per REAL day, 1 - (1 - CELL_DRAIN_FRACTION) ^ (f x
    -- days), so a game month moves a real month of redistribution at every month
    -- length, and it is applied in mm (a cell above field capacity holds more mm
    -- per unit of value than one below).
    local frac = shut and 0 or SoilMoistureSystem.settleFraction(days)
    for fieldId, d in pairs(self.fieldData) do
        -- RSF-F245: after a native fail-closed, no scalar arithmetic for a field
        -- that has no current value.
        if d.aggregateState ~= "UNAVAILABLE" and d.cellCount ~= nil and d.cellCount > 0 then
            -- Drainage: bleed a fraction of each cell's water toward the field's
            -- mean, conserving the field total in mm (the write path keeps cellSum
            -- honest; drainage only moves water between cells). Simplest
            -- conserving form: a uniform redistribution. This keeps "the hollow
            -- stays wetter" while conserving the total.
            local soil = WaterBalance.soil(d.soilType)
            local sumMm = 0
            for _, row in pairs(d.cells) do
                for _, cell in pairs(row) do sumMm = sumMm + WaterBalance.valueToMm(cell.moisture, soil) end
            end
            local meanMm = sumMm / d.cellCount
            for cx, row in pairs(d.cells) do
                for cz, cell in pairs(row) do
                    local w = WaterBalance.valueToMm(cell.moisture, soil)
                    cell.moisture = WaterBalance.mmToValue(w - (w - meanMm) * frac, soil)
                end
            end
            -- Recompute the sum; conservation in mm is exact because the drifts
            -- sum to zero over the field (cells above the mean give, below take).
            local sum = 0
            for cx, row in pairs(d.cells) do
                for cz, cell in pairs(row) do
                    sum = sum + cell.moisture
                end
            end
            d.cellSum = sum
            -- #282: the spread moves water among the cells only; the ground with
            -- no cell keeps its value, so the water of a strip stays in the strip.
            if not self:_isRemoteClient() then d.moisture = self:_zoneAggregate(d) end
        end
    end
    self._lastSettledDay = (g_currentMission ~= nil and g_currentMission.environment ~= nil
        and g_currentMission.environment.currentMonotonicDay) or nil
end

-- ============================================================
-- SCS-039 CONSERVED DRAINAGE ON THE MAP (brief step 4 / the geometry audit's
-- build law). Water moves DOWNHILL and the field total does not change.
--
-- FRESH HEIGHT READS EVERY TIME, and that is the audit's law rather than a
-- preference: terrain is deformable (levelling placeables, rice fields), so a
-- cached relief picture goes stale the day a player reshapes the ground and
-- then drains water toward a hollow that no longer exists.
--
-- Conservation is by construction, the same additive shape the rest of this
-- work uses: every block's drift is measured against the block mean, so the
-- drifts sum to zero and the field total cannot move. Drainage only ever
-- REDISTRIBUTES; evaporation and rain are the hourly path's job.
-- ============================================================
SoilMoistureSystem.MAP_DRAIN_BLOCK      = 16     -- metres per sampled block
SoilMoistureSystem.MAP_DRAIN_MAX_BLOCKS = 400    -- per field, per settle

function SoilMoistureSystem:_drainFieldOnMap(fieldId, days)
    if not self:mapActive() then return false end
    if getTerrainHeightAtWorldPos == nil or g_terrainNode == nil then return false end
    -- The complete parcel collection, drained POLYGON BY POLYGON: each cultivated
    -- field levels toward its own mean over its own block set, so water never
    -- crosses between a parcel's fields (the runoff fence, in the same words),
    -- and a block centre inside two polygons is sampled once, by the first
    -- (Design return 2026-09-09, section 2). One polygon drains exactly as before.
    -- A partial collection is not drained: its known fields would settle while
    -- the missing one waits, which is a parcel-wide operation left half done.
    --
    -- A stated limit: a block's 16 m write square is not clipped to its polygon,
    -- so at the seam between two fields of a deed the later field's squares
    -- overwrite the earlier field's within 8 m of the seam, exactly as one field's
    -- squares already reach 8 m beyond its outline today.
    local polys = self:_getCompleteFieldPolygons(fieldId)
    if polys == nil then return false end

    local step = SoilMoistureSystem.MAP_DRAIN_BLOCK
    local half = step * 0.5
    local limit = SoilMoistureSystem.MAP_DRAIN_MAX_BLOCKS
    -- SCS-273: per real day and in mm, as the cell store's settle.
    -- The block spread keeps the old bound of 0.5 (its relief term is not tied to the
    -- water gap, so a larger share is not zero-sum at the clamps).
    local frac = math.min(0.5, SoilMoistureSystem.settleFraction(days))
    local d = self.fieldData[fieldId]
    local soil = WaterBalance.soil(d ~= nil and d.soilType or nil)
    -- The relief sensitivity is value per metre on the band below field capacity.
    local reliefMmPerMetre = SoilMoistureSystem.CELL_SENS * soil.tawMm / WaterBalance.FC_VALUE
    local total, drained = 0, false

    for pi = 1, #polys do
        local p = polys[pi]
        local vx, vz, n = p.vx, p.vz, p.n
        local minX, maxX, minZ, maxZ = math.huge, -math.huge, math.huge, -math.huge
        for i = 1, n do
            if vx[i] < minX then minX = vx[i] end
            if vx[i] > maxX then maxX = vx[i] end
            if vz[i] < minZ then minZ = vz[i] end
            if vz[i] > maxZ then maxZ = vz[i] end
        end

        -- Pass 1: sample the ground and the water at each block centre inside this
        -- polygon and not inside an earlier one. Both reads are fresh; neither is
        -- cached between settles. The block budget is the parcel's.
        local bx, bz, bh, bm = {}, {}, {}, {}
        local count = 0
        local x = minX + half
        while x <= maxX and total + count < limit do
            local z = minZ + half
            while z <= maxZ and total + count < limit do
                if csPointInPolygon(x, z, vx, vz, n) and not pointInEarlierPolygon(x, z, polys, pi) then
                    local ok, h = pcall(getTerrainHeightAtWorldPos, g_terrainNode, x, 0, z)
                    local m = self.valueMap:readValueAtWorld(x, z)
                    if ok and h ~= nil and m ~= nil then
                        count = count + 1
                        bx[count], bz[count], bh[count], bm[count] = x, z, h, WaterBalance.valueToMm(m, soil)
                    end
                end
                z = z + step
            end
            x = x + step
        end
        total = total + count

        if count >= 2 then
            -- Pass 2: the drift. A block's share of the move is set by how far its
            -- GROUND sits from this field's mean ground, so water leaves high blocks
            -- and arrives at low ones; the amount it can give is bounded by how much
            -- water it holds relative to the field's mean water, so a dry ridge
            -- cannot donate water it does not have.
            local sumH, sumM = 0, 0
            for i = 1, count do
                sumH = sumH + bh[i]
                sumM = sumM + bm[i]
            end
            local meanH, meanM = sumH / count, sumM / count

            -- TWO TERMS, AND EACH ONE SUMS TO ZERO ON ITS OWN, so their sum does too
            -- and conservation needs no correction pass to rescue it:
            --   waterTerm  = (meanM - m_i)  levels the water toward the field mean
            --   reliefTerm = (meanH - h_i) * CELL_SENS  pushes it downhill, positive
            --                for low ground, so a hollow gains and a ridge gives
            -- Both are deviations from a mean over the same block set, which is
            -- exactly why they are zero-sum for every possible field shape.
            for i = 1, count do
                local waterTerm  = (meanM - bm[i])
                local reliefTerm = (meanH - bh[i]) * reliefMmPerMetre
                local addition   = frac * (waterTerm + reliefTerm)
                -- The write clamps to 0..1. On a field already sitting at a bound the
                -- clamp absorbs part of the move, which is the known clamp residual
                -- and the one place conservation is approximate rather than exact.
                self.valueMap:writeValueAtWorld(bx[i], bz[i], WaterBalance.mmToValue(bm[i] + addition, soil), half)
            end
            drained = true
        end
    end
    self._lastFieldBlocks = total
    return drained
end

--- SCS-273: the settle fraction for `days` game days: CELL_DRAIN_FRACTION per
--- REAL day, compounded over f x days real days.
function SoilMoistureSystem.settleFraction(days)
    local realDays = WaterBalance.currentTimeFactor() * math.max(1, days or 1)
    return 1 - (1 - SoilMoistureSystem.CELL_DRAIN_FRACTION) ^ realDays
end

--- The drainage maths, pure and engine-free so the bench can prove the two
--- claims that matter: the additions sum to zero (the field total does not
--- move) and low ground gains while high ground gives.
---@param heights number[]   terrain height per block
---@param moistures number[] current moisture per block
---@param frac number        settle fraction for the elapsed days
---@return number[] additions  signed moisture change per block
function SoilMoistureSystem.computeDrainageAdditions(heights, moistures, frac)
    local n = heights and #heights or 0
    if n < 2 or moistures == nil or #moistures ~= n then return nil end
    local sumH, sumM = 0, 0
    for i = 1, n do
        sumH = sumH + heights[i]
        sumM = sumM + moistures[i]
    end
    local meanH, meanM = sumH / n, sumM / n
    local out = {}
    for i = 1, n do
        out[i] = frac * ((meanM - moistures[i])
                       + (meanH - heights[i]) * SoilMoistureSystem.CELL_SENS)
    end
    return out
end

-- ============================================================
-- SCS-039 MP DELIVERY: the server walks the map to a joining client a few rows
-- per frame. Never in one payload: a 2048x2048 map is 4 MB of raw bytes, and
-- sending it whole would stall the join for everyone already in the game.
-- ============================================================
SoilMoistureSystem.SYNC_ROWS_PER_FRAME = 8

--- Queue the whole map for a connection. Safe to call for each joining client.
--- SDS 3.7: each join is one immutable snapshot generation of its own.
function SoilMoistureSystem:queueMapSync(connection)
    if not self:mapActive() or connection == nil then return false end
    if g_server == nil then return false end
    self._syncQueue = self._syncQueue or {}
    self._syncSnapshotGeneration = (self._syncSnapshotGeneration or 0) + 1
    self._syncQueue[#self._syncQueue + 1] = {
        conn = connection,
        nextRow = 0,
        snapshotGeneration = self._syncSnapshotGeneration,
        baseRevision = self.moistureRevision or 1,
        controlSent = false,
    }
    return true
end

--- Drive the queue. Called from the manager's per-frame update on the server.
--- Returns the number of rows sent this frame (0 when there is nothing to do),
--- which is also what makes the cost visible to the instrument below.
--- SDS 3.7: CONTROL START opens the client snapshot before the first row and
--- CONTROL COMPLETE is the publish barrier after the final row.
function SoilMoistureSystem:updateMapSync()
    local q = self._syncQueue
    if q == nil or #q == 0 then return 0 end
    if not self:mapActive() then
        self._syncQueue = nil
        return 0
    end

    local job = q[1]
    local total = self.valueMap:getSyncRowCount()
    if not job.controlSent then
        if CropStressMoistureControlEvent ~= nil then
            g_server:sendEvent(CropStressMoistureControlEvent.new(
                CropStressMoistureControlEvent.KIND_START,
                job.snapshotGeneration, job.baseRevision, total,
                self.valueMap.resolution or 0), false, nil, job.conn)
        end
        job.controlSent = true
    end

    local sent = 0
    while sent < SoilMoistureSystem.SYNC_ROWS_PER_FRAME and job.nextRow < total do
        local raw = self.valueMap:readSyncRow(job.nextRow)
        if raw ~= nil and CropStressMoistureRowEvent ~= nil then
            local packed = CropStressValueMap.packRow(raw)
            g_server:sendEvent(CropStressMoistureRowEvent.new(job.nextRow, packed,
                job.snapshotGeneration), false, nil, job.conn)
        end
        job.nextRow = job.nextRow + 1
        sent = sent + 1
    end

    if job.nextRow >= total then
        if CropStressMoistureControlEvent ~= nil then
            g_server:sendEvent(CropStressMoistureControlEvent.new(
                CropStressMoistureControlEvent.KIND_COMPLETE,
                job.snapshotGeneration, job.baseRevision, total,
                self.valueMap.resolution or 0), false, nil, job.conn)
        end
        table.remove(q, 1)
        csLog(string.format("Moisture map: delivered %d rows to a client (snapshot gen %d)",
            total, job.snapshotGeneration))
    end
    self._syncTotalRowsSent = (self._syncTotalRowsSent or 0) + sent
    return sent
end

--- SCS-039 v2.1 (SDS 3.7): the client publish barrier. Applies the staged raw
--- rows of a completed snapshot to the live map, then stamps the published
--- absolute per-pixel delta values, exactly once.
function SoilMoistureSystem:_publishFineSnapshot(snapshot)
    local vm = self.valueMap
    if vm == nil or not vm.available then return end
    local width = (snapshot.mapWidth and snapshot.mapWidth > 0) and snapshot.mapWidth
        or (vm.resolution or 0)
    if width <= 0 then return end
    for index = 0, snapshot.totalRows - 1 do
        local packed = snapshot.rows[index]
        if packed ~= nil then
            local row = CropStressValueMap.unpackRow(packed, width)
            vm:applySyncRow(index, row)
        end
    end
    for pixelKey, value in pairs(snapshot.pixelValues or {}) do
        if type(vm.writePixelValue) == "function" then
            vm:writePixelValue(pixelKey, value)
        end
    end
end

-- ============================================================
-- SCS-039 THE FRAME-COST INSTRUMENT (the brief's one named open measurement).
-- Nothing here changes behaviour; it makes the cost the brief asked K to
-- measure READABLE in-game instead of guessed at, via csMapStats.
-- ============================================================
function SoilMoistureSystem:getMapStats()
    local s = {
        active         = self:mapActive(),
        settleMs       = self._lastSettleMs,
        settleBlocks   = self._lastSettleBlocks,
        settleFields   = self._lastSettleFields,
        syncRowsSent   = self._syncTotalRowsSent or 0,
        syncPending    = (self._syncQueue ~= nil) and #self._syncQueue or 0,
        seededFields   = 0,
    }
    for _ in pairs(self._mapSeeded or {}) do s.seededFields = s.seededFields + 1 end
    if self.valueMap ~= nil and self.valueMap.getDebugStats ~= nil then
        s.map = self.valueMap:getDebugStats()
    end
    return s
end

-- Register the daily accrual with Time Guard when present (server only).
-- Returns true when registered, false when Time Guard is absent (fallback used).
function SoilMoistureSystem:registerDailyAccrual()
    if self._tgAccrualRegistered then return true end
    local tg = (g_currentMission ~= nil and g_currentMission.timeGuard) or g_timeGuard
    if tg == nil or type(tg.registerAccrual) ~= "function" then
        return false
    end
    -- Version-skew guard (brief 3.4): an old Time Guard silently coerces an
    -- unknown flowClass to calendar. The simulation class first shipped in Time
    -- Guard v1.0.1.0 (v1.0.0.0 lacks it); if it is absent, do not register
    -- against a mislabelled flow.
    -- [MAINTENANCE row 268] Read the class list through the instance. Time Guard
    -- publishes no flow-class field (the old tg.flowClasses read was always nil),
    -- and TimeGuardScheduler is a global in Time Guard's own mod environment,
    -- never ours, so this reads its internal scheduler: TimeGuard.lua:38 sets
    -- tg.scheduler in every version, and the class table resolves through its
    -- metatable. Brief 3.4 names TimeGuardScheduler.FLOW_CLASSES itself and asks
    -- for a check after registering; this refuses before registering instead
    -- (DESIGN-CHECK: DEVIATES on both counts).
    local fc = type(tg.scheduler) == "table" and tg.scheduler.FLOW_CLASSES or nil
    if type(fc) == "table" and fc.simulation ~= true then
        csLog("Moisture store: Time Guard has no 'simulation' flow class; using fallback day hook")
        return false
    end
    local ok, err = pcall(function()
        tg:registerAccrual(SoilMoistureSystem.DAILY_ACCURAL_ID, {
            cadence = "day",
            flowClass = "simulation",
            firstPeriodPolicy = "skip",
            priority = SoilMoistureSystem.DAILY_ACCURAL_PRIORITY,
            onSettle = function(ctx)
                self:settleDaily(ctx ~= nil and ctx.boundariesCrossed or 1)
            end,
        })
    end)
    if ok then
        self._tgAccrualRegistered = true
        csLog("Moisture store: registered daily settle with Time Guard")
        return true
    end
    csLog("Moisture store: Time Guard registration failed (%s); using fallback day hook", tostring(err))
    return false
end

-- Fallback day-change hook: called from CropStressManager on the day rollover
-- when Time Guard is absent. Accepts the known skipped-day limitation.
function SoilMoistureSystem:checkDayFallback()
    if self._tgAccrualRegistered then return end
    local env = g_currentMission ~= nil and g_currentMission.environment
    if env == nil then return end
    local day = env.currentMonotonicDay or env.currentDay or 0
    if self._lastSettledDay ~= nil and day ~= self._lastSettledDay then
        self:settleDaily(1)
    end
    self._lastSettledDay = day
end

-- ============================================================
-- SCS-039 v2.1 (SDS 3.6): THE DAILY PLAN CORE.
--
-- One open plan at a time handles positive due day spans. It is pinned to its
-- target day, due count, base provider revision, carrier identity and the
-- current field fingerprints, advances at most DAILY_OPS_PER_FRAME operations
-- per frame, and commits once. Staging never mutates live moisture; the commit
-- moves the settled-day cursor and advances the readable revision once.
-- Authoritative replacement, provider transition or geometry mismatch abort
-- the plan without moving the cursor, so the unchanged cursor reoffers the
-- work. The runtime mapping of plan operations to per-field redistribution
-- work, the Time Guard subscribeTick registration and the retirement of the
-- accrual registration are the follow-on wiring slices; this is the engine-free
-- state machine (Group J mirrors the same contract).
-- ============================================================

--- Pure due-span: how many whole days are owed between the settled cursor and
--- the current monotonic day. A missing, zero, negative, duplicate or
--- non-finite span owes nothing and moves no cursor.
function SoilMoistureSystem.computeDueDays(cursor, currentDay)
    if type(cursor) ~= "number" or type(currentDay) ~= "number" then return 0 end
    if cursor ~= cursor or currentDay ~= currentDay then return 0 end
    if math.abs(cursor) == math.huge or math.abs(currentDay) == math.huge then return 0 end
    local due = currentDay - cursor
    if due <= 0 then return 0 end
    return math.floor(due)
end

--- Stable combined signature of every current field polygon fingerprint, used
--- as one pin so a geometry change aborts an open plan.
function SoilMoistureSystem:fieldFingerprintSignature()
    local parts = {}
    for fieldId in pairs(self.fieldData) do
        parts[#parts + 1] = tostring(fieldId) .. ":" .. tostring(self:fieldGeometryFingerprint(fieldId))
    end
    table.sort(parts)
    return table.concat(parts, "|")
end

--- Wake the daily plan for a current monotonic day. Returns:
---   "INVALID"  non-finite current day
---   "SEEDED"   first ever wake: the cursor seeds to the current day, no work
---   "IDLE"     zero, negative or duplicate span; nothing owed
---   "PENDING"  positive due work; opens or resumes the pinned daily plan
function SoilMoistureSystem:wakeDailyPlan(currentDay, totalOps)
    if type(currentDay) ~= "number" or currentDay ~= currentDay
       or math.abs(currentDay) == math.huge then
        return "INVALID"
    end
    if self._lastSettledDay == nil then
        self._lastSettledDay = currentDay
        return "SEEDED"
    end
    local due = SoilMoistureSystem.computeDueDays(self._lastSettledDay, currentDay)
    if due <= 0 then return "IDLE" end
    if self._dailyPlan == nil then
        self._dailyPlan = {
            due          = due,
            targetDay    = currentDay,
            baseRevision = self.moistureRevision or 1,
            carrier      = self.providerMode,
            fingerprint  = self:fieldFingerprintSignature(),
            totalOps     = totalOps or (due * SoilMoistureSystem.DAILY_OPS_PER_FRAME),
            cursor       = 0,
        }
    end
    return "PENDING"
end

--- Advance the open plan by at most `budget` operations. Returns step, status:
---   step    operations performed this frame
---   "IDLE"      no plan open
---   "ABORTED"   a pin broke (revision, carrier or geometry moved); plan cleared,
---               cursor unchanged, the unchanged cursor reoffers the work
---   "PAUSED"    zero budget; nothing done, nothing claimed
---   "PENDING"   more work remains next frame
---   "COMMITTED" the plan finished this frame: cursor moves to the target day
---               and the readable revision advances once
function SoilMoistureSystem:advanceDailyPlan(currentDay, budget)
    local plan = self._dailyPlan
    if plan == nil then return 0, "IDLE" end
    if plan.targetDay ~= currentDay
       or plan.baseRevision ~= (self.moistureRevision or 1)
       or plan.carrier ~= self.providerMode
       or plan.fingerprint ~= self:fieldFingerprintSignature() then
        self._dailyPlan = nil
        return 0, "ABORTED"
    end
    if budget == nil or budget <= 0 then return 0, "PAUSED" end
    local step = math.min(budget, plan.totalOps - plan.cursor)
    plan.cursor = plan.cursor + step
    if plan.cursor < plan.totalOps then return step, "PENDING" end
    self._lastSettledDay = plan.targetDay
    self:_advanceMoistureRevision()
    self._dailyPlan = nil
    return step, "COMMITTED"
end

-- ============================================================
-- SCS-018 SERIALIZATION HELPERS (brief 3.8)
-- One packed leaf per field for both StateLedger and the XML safety copy.
-- Format: "cx,cz:m;cx,cz:m;..." with moisture as an integer 0..10000.
-- ============================================================
function SoilMoistureSystem:packCells(fieldId)
    local d = self.fieldData[fieldId]
    if d == nil or d.cellCount == nil or d.cellCount == 0 then return nil end
    local parts = {}
    for cx, row in pairs(d.cells) do
        for cz, cell in pairs(row) do
            parts[#parts + 1] = string.format("%d,%d:%d", cx, cz, math.floor(cell.moisture * 10000 + 0.5))
        end
    end
    return table.concat(parts, ";")
end

function SoilMoistureSystem:unpackCells(fieldId, packed)
    local d = self.fieldData[fieldId]
    if d == nil or packed == nil or packed == "" then return end
    d.cells = {}
    d.cellSum = 0
    d.cellCount = 0
    for part in string.gmatch(packed, "[^;]+") do
        -- A cell coordinate is negative where its world coordinate is below 0
        -- (the map origin is its centre; worldToCell floors), and packCells
        -- writes the sign.
        local cxStr, czStr, valStr = part:match("^(%-?%d+),(%-?%d+):(%d+)$")
        if cxStr ~= nil then
            local cx = tonumber(cxStr)
            local cz = tonumber(czStr)
            local val = tonumber(valStr)
            local row = d.cells[cx]
            if row == nil then row = {}; d.cells[cx] = row end
            row[cz] = { moisture = val / 10000 }
            d.cellCount = d.cellCount + 1
            d.cellSum = d.cellSum + val / 10000
        end
    end
    -- RSF-F245 item 5: unpack no longer writes the scalar. The carrier is not final
    -- at unpack time (the decline step runs after rows, cells and the envelope);
    -- the restore settles a ZONE field's scalar from its cells after that step, and
    -- under TRUTH cells are migration evidence only.
end

-- ============================================================
-- SCS-039 v2.1 POSITIONAL PENDING PERSISTENCE (SDS 3.4 tail, slice 8)
--
-- The accepted-water store (_mapWaterPending) held resolved pixel remainders and
-- UNRESOLVED world leaves in-mission only; slice 3 preserved the leaves until a
-- reload but nothing wrote them to the save. These seams pack the store into a
-- deterministic ordered row list (and a string form for the own-XML path) so no
-- accepted water is lost across save and reload. The rows are what the later
-- SDS 3.5 compact envelope will pack, so this is not throwaway work.
--
-- ORDER (SDS 3.4): resolved leaves ascend by field id then pixel key, then
-- unresolved leaves ascend by field id then canonical world coordinates. Only
-- non-zero amounts are emitted and there is no 1024-entry ceiling (Group C).
-- ============================================================

-- ============================================================
-- RSF-F245 item 5 / RSF-F247 items 3 and 6: the per-load restore record. The
-- restore handler calls these; everything is mission-only memory.
-- ============================================================

--- Start of each restore: clear the per-load record, the restored values and the
--- carrier record.
function SoilMoistureSystem:beginRestoreRecord()
    self._restoreRows = {}
    self._restoredMoisture = {}
    self._carrierRecord = nil
end

--- A saved row (or envelope aggregate) for a current field. valueInstalled true
--- records the SAVED number actually installed (after the clamp); false records
--- the enumeration start still in the slot as FRESH_START context.
function SoilMoistureSystem:recordRestoredField(fieldId, valueInstalled, value)
    self._restoreRows = self._restoreRows or {}
    self._restoredMoisture = self._restoredMoisture or {}
    self._restoreRows[fieldId] = { valueInstalled = valueInstalled == true }
    if valueInstalled == true then
        self._restoredMoisture[fieldId] = { value = value, kind = "SAVED" }
    elseif type(value) == "number" then
        self._restoredMoisture[fieldId] = { value = value, kind = "FRESH_START" }
    else
        self._restoredMoisture[fieldId] = nil
    end
end

--- The carrier the barrier made current for this load: SELECTED_PAIR,
--- LEGACY_IMPORT, FRESH, or nil when none was proven.
function SoilMoistureSystem:setCarrierRecord(tag)
    self._carrierRecord = tag
end

--- Pack the whole positional pending store into a deterministic row array.
---@return table rows  {fieldId, status, ...} sorted; empty array when nothing
---  is pending. RESOLVED rows carry pixelKey + amount; UNRESOLVED rows carry
---  worldX, worldZ, sourceWidth + amount.
function SoilMoistureSystem:packMapWaterPending()
    local rows = {}
    if type(self._mapWaterPending) ~= "table" then return rows end
    local fieldIds = {}
    for fieldId in pairs(self._mapWaterPending) do fieldIds[#fieldIds + 1] = fieldId end
    table.sort(fieldIds)
    for i = 1, #fieldIds do
        local fieldId = fieldIds[i]
        local acc = self._mapWaterPending[fieldId]
        local resolved, unresolved = {}, {}
        for key, value in pairs(acc or {}) do
            if type(key) == "number" then
                if value ~= nil and value ~= 0 then
                    resolved[#resolved + 1] = { pixelKey = key, amount = value }
                end
            elseif type(key) == "string" and type(value) == "table" then
                if value.amount ~= nil and value.amount ~= 0 then
                    unresolved[#unresolved + 1] = {
                        worldX = value.worldX, worldZ = value.worldZ,
                        sourceWidth = value.sourceWidth, amount = value.amount,
                    }
                end
            end
        end
        table.sort(resolved, function(a, b) return a.pixelKey < b.pixelKey end)
        table.sort(unresolved, function(a, b)
            local ax = tostring(a.worldX)
            local az = tostring(a.worldZ)
            local bx = tostring(b.worldX)
            local bz = tostring(b.worldZ)
            return ax .. "," .. az < bx .. "," .. bz
        end)
        for j = 1, #resolved do
            rows[#rows + 1] = {
                fieldId = fieldId, status = "RESOLVED",
                pixelKey = resolved[j].pixelKey, amount = resolved[j].amount,
            }
        end
        for j = 1, #unresolved do
            rows[#rows + 1] = {
                fieldId = fieldId, status = "UNRESOLVED",
                worldX = unresolved[j].worldX, worldZ = unresolved[j].worldZ,
                sourceWidth = unresolved[j].sourceWidth, amount = unresolved[j].amount,
            }
        end
    end
    return rows
end

--- Rebuild the whole positional pending store from a packMapWaterPending row
--- array. The store is replaced, mirroring unpackCells (a load is a fresh
--- mission store). Returns the number of leaves restored.
function SoilMoistureSystem:unpackMapWaterPending(rows)
    self._mapWaterPending = {}
    if type(rows) ~= "table" then return 0 end
    local count = 0
    for i = 1, #rows do
        local r = rows[i]
        if type(r) == "table" and r.fieldId ~= nil then
            local acc = self._mapWaterPending[r.fieldId]
            if acc == nil then acc = {}; self._mapWaterPending[r.fieldId] = acc end
            if r.status == "RESOLVED" and type(r.pixelKey) == "number" then
                acc[r.pixelKey] = r.amount
                count = count + 1
            elseif r.status == "UNRESOLVED" and r.worldX ~= nil and r.worldZ ~= nil then
                local leafKey = "WORLD:" .. tostring(r.worldX) .. "," .. tostring(r.worldZ)
                acc[leafKey] = {
                    status = "UNRESOLVED", worldX = r.worldX, worldZ = r.worldZ,
                    sourceWidth = r.sourceWidth, amount = r.amount,
                }
                count = count + 1
            end
        end
    end
    return count
end

--- String form of packMapWaterPending for the own-XML save path. Rows are
--- ';'-separated and fields '|'-separated; numbers use tostring/tonumber, so a
--- load returns the exact same doubles the save captured. nil when empty.
function SoilMoistureSystem:packMapWaterPendingString()
    local rows = self:packMapWaterPending()
    if #rows == 0 then return nil end
    local parts = {}
    for i = 1, #rows do
        local r = rows[i]
        if r.status == "RESOLVED" then
            parts[#parts + 1] = table.concat(
                { "R", tostring(r.fieldId), tostring(r.pixelKey), tostring(r.amount) }, "|")
        else
            parts[#parts + 1] = table.concat(
                { "U", tostring(r.fieldId), tostring(r.worldX), tostring(r.worldZ),
                  tostring(r.sourceWidth), tostring(r.amount) }, "|")
        end
    end
    return table.concat(parts, ";")
end

--- Inverse of packMapWaterPendingString. Returns the number of leaves restored.
function SoilMoistureSystem:unpackMapWaterPendingString(packed)
    if packed == nil or packed == "" then return 0 end
    local rows = {}
    for part in string.gmatch(packed, "[^;]+") do
        local fields = {}
        for token in string.gmatch(part, "[^|]+") do fields[#fields + 1] = token end
        if fields[1] == "R" and #fields == 4 then
            rows[#rows + 1] = {
                status = "RESOLVED", fieldId = tonumber(fields[2]),
                pixelKey = tonumber(fields[3]), amount = tonumber(fields[4]),
            }
        elseif fields[1] == "U" and #fields == 6 then
            rows[#rows + 1] = {
                status = "UNRESOLVED", fieldId = tonumber(fields[2]),
                worldX = tonumber(fields[3]), worldZ = tonumber(fields[4]),
                sourceWidth = tonumber(fields[5]), amount = tonumber(fields[6]),
            }
        end
    end
    return self:unpackMapWaterPending(rows)
end

-- ============================================================
-- SCS-039 v2.1 GEOMETRY-CHANGE RE-KEY (SDS 3.4 tail, slice 9)
--
-- On a farmland ownership/geometry change the engine installs the new state and
-- publishes FARMLAND_OWNER_CHANGED. Our cached field polygons go stale, so the
-- handler invalidates them and revalidates every pending positional leaf against
-- the CURRENT geometry. Accepted water is never lost and never moves by
-- identifier accident: a leaf re-keys only when exactly one current field owns
-- its world position. Ambiguous or missing membership stays an UNRESOLVED
-- world leaf (a resolved pixel leaf whose membership vanished is demoted to
-- one), so it is never applied to the wrong field.
-- ============================================================

--- Ordered polygon fingerprint for a field, as a stable string of the vertex
--- world coordinates. Two equal polygons produce equal strings; a geometry
--- change changes the string (the SDS 3.6 daily-plan pinning compares these).
--- nil when the field has no resolvable polygon.
function SoilMoistureSystem:fieldGeometryFingerprint(fieldId)
    local polys = self:_getFieldPolygons(fieldId)
    if polys == nil then return nil end
    -- Deterministic fold over the COMPLETE parcel collection. Polygons are
    -- sorted by their canonical vertex text so the fingerprint never depends on
    -- engine iteration order; each polygon's ring keeps its own vertex order.
    local blocks = {}
    for pi = 1, #polys do
        local p = polys[pi]
        local parts = {}
        for i = 1, p.n do
            parts[i] = string.format("%.2f,%.2f", p.vx[i], p.vz[i])
        end
        blocks[#blocks + 1] = table.concat(parts, ";")
    end
    table.sort(blocks)
    return table.concat(blocks, "|")
end

--- Exactly one current parcel contains the world position, else nil. Membership
--- is point-in-ANY of the parcel's cultivated polygons (the complete collection,
--- never a first match). A parcel whose geometry cannot be resolved (deleted
--- farmland still in fieldData) can never own a point, and a point inside two
--- parcels is ambiguous, so neither answers.
function SoilMoistureSystem:_uniqueFieldOwnerAt(worldX, worldZ)
    local owner, count = nil, 0
    for fieldId in pairs(self.fieldData) do
        if self:_pointInParcel(fieldId, worldX, worldZ) then
            count = count + 1
            owner = fieldId
        end
    end
    if count == 1 then return owner end
    return nil
end

--- Revalidate every pending positional leaf against current field geometry and
--- re-key the ones that now belong to a different field. Returns the number of
--- leaves whose home changed (bucket move or a resolved demotion to unresolved).
function SoilMoistureSystem:rekeyPositionalWaterForOwnership()
    if type(self._mapWaterPending) ~= "table" then return 0 end

    local m = self.valueMap
    local hasPixelMap = m ~= nil and m.available == true
        and type(m.resolution) == "number" and m.resolution > 0
        and type(m.terrainSize) == "number" and m.terrainSize > 0
    local function pixelToWorld(px, pz)
        local g = m.terrainSize / m.resolution
        local half = m.terrainSize * 0.5
        return (px + 0.5) * g - half, (pz + 0.5) * g - half, g
    end

    local newStore = {}
    local moved = 0
    for fieldId, acc in pairs(self._mapWaterPending) do
        for key, value in pairs(acc) do
            local isResolved = type(key) == "number"
            local amount = isResolved and value or (value ~= nil and value.amount) or 0
            if amount == 0 then
                -- Zero carries no water; pack never emits it, and re-key need not
                -- preserve an empty remainder.
            else
                local worldX, worldZ, grain = nil, nil, nil
                if isResolved then
                    if not hasPixelMap then
                        -- A resolved remainder without the map cannot be
                        -- reconstructed to a world position: keep it exactly
                        -- where it is rather than guess at a home.
                        local acc2 = newStore[fieldId]
                        if acc2 == nil then acc2 = {}; newStore[fieldId] = acc2 end
                        acc2[key] = value
                    else
                        local px = math.floor(key / 4096)
                        local pz = key - px * 4096
                        worldX, worldZ, grain = pixelToWorld(px, pz)
                    end
                else
                    worldX, worldZ = value.worldX, value.worldZ
                    grain = value.sourceWidth
                end
                if worldX == nil then
                    -- handled above for the no-map resolved case
                else
                    local owner = self:_uniqueFieldOwnerAt(worldX, worldZ)
                    local destField = owner or fieldId
                    local demote = (owner == nil and isResolved)
                    if destField ~= fieldId or demote then moved = moved + 1 end
                    local acc2 = newStore[destField]
                    if acc2 == nil then acc2 = {}; newStore[destField] = acc2 end
                    if isResolved and not demote then
                        acc2[key] = (acc2[key] or 0) + amount
                    else
                        local leafKey = "WORLD:" .. tostring(worldX) .. "," .. tostring(worldZ)
                        local leaf = acc2[leafKey]
                        if leaf == nil then
                            leaf = { status = "UNRESOLVED", worldX = worldX, worldZ = worldZ,
                                     sourceWidth = grain, amount = 0 }
                            acc2[leafKey] = leaf
                        end
                        leaf.amount = leaf.amount + amount
                    end
                end
            end
        end
    end
    self._mapWaterPending = newStore
    return moved
end

--- Farmland ownership/geometry change handler (server). The engine installs the
--- new ownership before publishing, which is exactly when our cached field
--- polygons become stale. Replays during load (loadFromSavegame) only invalidate
--- caches; the load door restores a fresh pending store afterwards, so re-keying
--- now would run against the previous mission's leaves.
function SoilMoistureSystem:onFarmlandOwnerChanged(farmlandId, farmId, loadFromSavegame)
    if g_server == nil then return end
    self._fieldVerts = {}
    if loadFromSavegame then return end
    -- #263 with part D : the published loss follows the new owner at
    -- once (0 on land with no owning farm, the window's loss on land a farm owns),
    -- so a field bought back and harvested in the same hour takes its loss. Only
    -- once the saved sums are restored, and only for a field with drought state.
    local sm = self.manager ~= nil and self.manager.stressModifier or nil
    if sm ~= nil and sm.sumsReady and type(sm.refreshStress) == "function"
       and (sm.fieldStress[farmlandId] ~= nil or sm.sumTp[farmlandId] ~= nil or sm.forced[farmlandId]) then
        sm:refreshStress(farmlandId)
        if type(self.manager.pushMoistureToClients) == "function" then
            self.manager:pushMoistureToClients()
        end
    end
    local moved = self:rekeyPositionalWaterForOwnership()
    if moved > 0 and csLog ~= nil then
        csLog(string.format("Moisture: farmland change re-keyed %d positional water leaves (field %s)",
            moved, tostring(farmlandId)))
    end
end

-- Returns a sorted list of {fieldId, moisture, soilType} for HUD display
-- RSF-F245 item 6: every tracked field stays in the list. A field with no current
-- value carries moisture = nil and unavailable = true and sorts after every
-- numeric field; no `or 0` in the comparator. Ties order by field id.
function SoilMoistureSystem:getFieldsSortedByMoisture()
    self:refreshForPublication()
    local list = {}
    for fieldId, data in pairs(self.fieldData) do
        local unavailable = data.aggregateState == "UNAVAILABLE" or type(data.moisture) ~= "number"
        table.insert(list, {
            fieldId = fieldId,
            moisture = (not unavailable) and data.moisture or nil,
            soilType = data.soilType,
            unavailable = unavailable,
        })
    end
    table.sort(list, function(a, b)
        if a.moisture == nil or b.moisture == nil then
            if a.moisture == nil and b.moisture == nil then return a.fieldId < b.fieldId end
            return b.moisture == nil
        end
        if a.moisture == b.moisture then return a.fieldId < b.fieldId end
        return a.moisture < b.moisture
    end)
    return list
end

function SoilMoistureSystem:onIrrigationStarted(data)
    self.irrigationGains[data.fieldId] = (self.irrigationGains[data.fieldId] or 0) + data.ratePerHour
    -- SCS-274: the drip share of the gain (it does not wet the surface layer).
    if data.drip == true then
        self.irrigationGainsDrip[data.fieldId] = (self.irrigationGainsDrip[data.fieldId] or 0) + data.ratePerHour
    end
end

function SoilMoistureSystem:onIrrigationStopped(data)
    -- math.max ensures the gain never goes negative on a rate mismatch
    -- (e.g. if stopped fires twice or the rate differs from what was added).
    local remaining = math.max(0, (self.irrigationGains[data.fieldId] or 0) - data.ratePerHour)
    self.irrigationGains[data.fieldId] = (remaining > 0.001) and remaining or nil
    if data.drip == true or remaining <= 0.001 then
        local dripLeft = math.max(0, (self.irrigationGainsDrip[data.fieldId] or 0)
            - ((data.drip == true) and data.ratePerHour or 0))
        self.irrigationGainsDrip[data.fieldId] = (remaining > 0.001 and dripLeft > 0.001) and dripLeft or nil
    end
end

-- Detect soil type from FS25 map metadata.
-- FS25 maps vary widely in what metadata they expose.
-- This uses a best-effort hierarchy; falls back to weighted random per field.
function SoilMoistureSystem:detectSoilType(field)
    -- 1. Try field's custom attribute if map author set it
    if field.soilType ~= nil then
        local s = tostring(field.soilType):lower()
        if SoilMoistureSystem.SOIL_PARAMS[s] ~= nil then return s end
    end

    -- 2. Try terrain detail layer at field center
    -- (Requires map support : many vanilla maps don't expose this)
    -- NOTE: If FS25 LUADOC documents getTerrainAttributeAtWorldPos, implement here.

    -- 3. Heuristic: use field position's biome/map region if available
    -- (Placeholder for future PF soil map support)

    -- 4. Weighted random seeded by field ID : consistent per field, no save needed.
    --    Distribution: sandy 20%, loamy 70%, clay 10% (realistic temperate farmland).
    local fid = (field.farmland and field.farmland.id) or 0
    local r = ((fid * 2654435761) % 1000) / 1000.0
    if r < 0.20 then return "sandy"
    elseif r < 0.90 then return "loamy"
    else return "clay" end
end

-- ============================================================
-- RW MOISTURE INTEGRATION (SCS-018 UNWIND)
-- SeasonalCropStress owns its whole moisture simulation on every map.
-- RealisticWeather remains a read-only WEATHER source (temperature, rain)
-- through WeatherIntegration; its moisture grid is neither read nor written.
-- setRWMoistureSystem is kept as a no-op clearing method so any existing
-- wiring site stays callable without touching RW's grid.
-- ============================================================
function SoilMoistureSystem:setRWMoistureSystem(rwSystem)
    self.rwMoistureSystem = nil
    if rwSystem ~= nil then
        csLog("SoilMoistureSystem: RW weather detected; moisture simulation stays ours (RW grid untouched)")
    end
end

function SoilMoistureSystem:delete()
    -- SCS-039 v2.1: release the native carrier so its engine handle is freed and a
    -- teardown or same-process reload starts from a clean map, not a stale one.
    if self.valueMap ~= nil and self.valueMap.delete ~= nil then
        self.valueMap:delete()
    end
    -- SCS-039 v2.1 (SDS 3.4): drop the farmland-ownership subscription so a
    -- same-process reload does not keep a stale handler attached to the mission.
    if g_messageCenter ~= nil and g_messageCenter.unsubscribeAll ~= nil then
        g_messageCenter:unsubscribeAll(self)
    end
    self._farmlandSubscribed = false
    -- RSF-F247 item 9: every mission-only table this repair uses empties on
    -- teardown, so a same-process reload starts with no refusal, partial entry,
    -- anchor, flag or restored value.
    self._fieldVerts          = {}
    self._mapSeeded           = {}
    self._restoreRows         = {}
    self._restoredMoisture    = {}
    self._carrierRecord       = nil
    self._groundChecked       = {}
    self._lastGoodFingerprint = {}
    self._geometryRetryHour   = {}
    self._onceLogged          = {}
    self:_dropLitreBins()
    self.isInitialized = false
end

-- Set critical moisture threshold from settings
function SoilMoistureSystem:setCriticalThreshold(threshold)
    self.criticalMoisture = math.max(0.15, math.min(0.35, threshold or 0.25))
end

-- Override CRITICAL_MOISTURE for settings compatibility
function SoilMoistureSystem:getCriticalMoisture()
    return self.criticalMoisture or SoilMoistureSystem.CRITICAL_MOISTURE
end

-- (field enumeration is now handled by CropStressManager's addUpdateable init pattern)