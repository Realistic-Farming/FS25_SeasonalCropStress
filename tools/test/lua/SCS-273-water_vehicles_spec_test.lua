--!load: src/WaterBalance.lua, src/SprayerIntegration.lua, src/IrrigatorSectorIntegration.lua
-- SCS-273 FIELD WATER IN MILLIMETRES: the vehicle paths' unit (spec part A,
-- section 4 "Vehicles", wiring rows 6 and 7, decision A-5, the unit half of
-- criterion 9). 1 L per m2 = 1 mm; vehicles carry physical litres (no f); the
-- sprayer's x5 is gone.
--
-- Before part A the door took a share of a unitless store, and both paths
-- converted 1 mm with 0.0024; the sprayer then multiplied by 5. Which litres and
-- which area each path counts is not part A's: the sprayer hook, its area unit and
-- its litres are the SCS-T6 fix, the Rainstar's one write per cell is SCS-T7.
-- Here only the conversion is checked, at the door.

local function group(name, fn)
    local ok, err = pcall(fn)
    if not ok then T.ok(name .. " [group raised: " .. tostring(err) .. "]", false) end
end
local function quiet(fn)
    local realPrint = print
    print = function() end
    local ok, err = pcall(fn)
    print = realPrint
    if not ok then error(err, 0) end
end

-- Lua 5.1 (the engine) has math.atan2; the bench's Lua has the two-argument atan.
math.atan2 = math.atan2 or function(y, x) return math.atan(y, x) end

local WATER = 7
g_fillTypeManager = { getFillTypeIndexByName = function(_, name) return name == "WATER" and WATER or nil end }
FillType = FillType or { UNKNOWN = 0 }
g_farmlandManager = { getFarmlandAtWorldPosition = function() return { id = 3 } end }

local WRITES = {}
local soil = {
    applyWaterAtCell = function(_self, fid, x, z, gain)
        WRITES[#WRITES + 1] = { fid = fid, gain = gain }
        return true
    end,
    getMoisture = function() return 0.5 end,
}
g_cropStressManager = { soilSystem = soil, debugMode = false }

group("V1 the sprayer: litres per m2 are mm, no x5", function()
    WRITES = {}
    local vehicle = {
        isServer = true, typeName = "someMod.waterSprayer",
        spec_sprayer = { workAreaParameters = { sprayFillType = WATER, usage = 10000 } },
    }
    -- 10,000 L over 1 ha (the area the path reads as m2 today).
    local superFunc = function() return 10000, 10000 end
    quiet(function() SprayerIntegration.overwrittenProcessSprayerArea(vehicle, superFunc, { start = 1 }, 16) end)
    T.eq("V1a one write at the boom", #WRITES, 1)
    T.near("V1b 10,000 L over 10,000 m2 is 1.0 mm", WRITES[1] and WRITES[1].gain, 1.0, 1e-12)
    T.eq("V1c the conversion is 1 mm per L per m2", SprayerIntegration.MM_PER_LITRE_PER_M2, 1.0)
end)

group("V2 the Rainstar: 72 m3 over its sector is 52.6 mm", function()
    WRITES = {}
    local isi = IrrigatorSectorIntegration.new({ debugMode = false })
    isi.isInitialized = true
    local node = {}
    getWorldTranslation = function() return 0, 0, 0 end
    localDirectionToWorld = function() return 0, 0, 1 end
    g_currentMission.missionInfo = { timeScale = 1 }
    local vehicle = {
        rootNode = node,
        getIsTurnedOn = function() return true end,
        getFillUnitFillLevel = function() return 1e9 end,
        getFillUnitFillType = function() return WATER end,
        addFillUnitFillLevel = function() end,
        getOwnerFarmId = function() return 1 end,
    }
    -- One real hour of throw at time scale 1: 20 L/s x 3600 s = 72,000 L.
    local applied
    quiet(function() applied = isi:_tickVehicle(vehicle, soil, WATER, 3600 * 1000) end)
    T.ok("V2a [reached] the tick watered", applied == true)
    local area = math.pi * 28 * 28 * (200 / 360)
    T.near("V2b each write carries the sector's depth, 72,000 L / 1,368 m2 = 52.6 mm",
        WRITES[1] and WRITES[1].gain, 72000 / area, 1e-9)
    T.ok("V2c it is about 52.6 mm", WRITES[1] and math.abs(WRITES[1].gain - 52.6) < 0.1)
    T.ok("V2d no write is a store share (0.0024 per mm)", WRITES[1] and WRITES[1].gain > 1)
end)
