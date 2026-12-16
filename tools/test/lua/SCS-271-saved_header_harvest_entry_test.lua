--!load: src/WaterBalance.lua, src/WeatherIntegration.lua, src/SoilFineSnapshot.lua, src/CropStressModifier.lua, src/HUDOverlay.lua, src/CropConsultant.lua, src/NPCIntegration.lua, src/FinanceIntegration.lua, src/CoursePlayIntegration.lua, src/integrations/OptionScalingResolver.lua, src/ReleaseGate.lua, src/maps/CropStressValueMap.lua, src/SoilMoistureSystem.lua, src/SoilMoistureGround.lua, src/IrrigationManager.lua, src/RunoffSystem.lua, src/settings/CropStressSettings.lua, src/settings/CropStressSettingsPanel.lua, src/settings/SettingsHubBridge.lua, src/integrations/CropStressStateLedgerBridge.lua, src/integrations/CropStressNetworkSyncBridge.lua, src/integrations/CropStressMasterHUDBridge.lua, src/events/CropStressMoistureInitEvent.lua, src/events/CropStressHeatRequestEvent.lua, src/events/CropStressHeatResultEvent.lua, src/SaveLoadHandler.lua, src/gui/CsDialogLoader.lua, src/events/CropStressSettingsSyncEvent.lua, src/CropStressManager.lua, src/ui/CsRfPdaGuest.lua, gui/CropConsultantDialog.lua, gui/IrrigationScheduleDialog.lua, tools/test/lua/maint165_main_world.lua, main.lua
-- SCS-271: a cutter header loaded from the savegame takes the drought yield cut.
--
-- THE ENGINE, as the Community LUADOC shows it, and as this bar copies it:
--   * SpecializationUtil.registerFunction puts Cutter.processCutterArea into each
--     vehicle type's functions table (SpecializationUtil.md:448).
--   * At vehicle load, SpecializationUtil.copyTypeFunctionsInto copies the type's
--     functions into the vehicle (Vehicle.md:3501), and the work area stores
--     self[functionName] in workArea.processingFunction (WorkArea.md:665).
--   * The work area update calls only workArea.processingFunction(self, workArea, dt)
--     (WorkArea.md:873).
-- The savegame's vehicles load before Mission00.onStartMission, where the mod installs
-- its hook. So their stored pointer is the function from before the install. In game
-- (FS25 1.25.1.0) such a header got no drought cut, and the same header spawned after
-- the start got the cut.
--
-- Every row goes through main.lua's real Mission00 entry. The cut is the engine's call:
-- the stored pointer of each work area.

local function group(name, fn)
    local ok, err = pcall(fn)
    if not ok then T.ok(name .. " [group crashed]", false, tostring(err)) end
end
local function quiet(fn)
    local realPrint = print
    print = function() end
    local ok, err = pcall(fn)
    print = realPrint
    if not ok then error(err, 0) end
end

Logging = Logging or { info = function() end, warning = function() end, error = function() end, devInfo = function() end }
Permission = Permission or { MASTER_USER = 1 }
-- Utils.overwrittenFunction as the engine has it: the new function gets the old one as
-- its second argument.
Utils.overwrittenFunction = Utils.overwrittenFunction or function(oldFunc, newFunc)
    return function(self, ...) return newFunc(self, oldFunc, ...) end
end

-- ---- the engine ----------------------------------------------------------------------
g_fieldManager = { fields = {} }
g_farmlandManager = {
    getFarmlandAtWorldPosition = function(_, _x, _z) return { id = 7 } end,
    getFarmlandOwner = function(_, _id) return 1 end,
}
-- The engine's cutter: each pass adds 10 multiplier units, the grain the combine receives.
Cutter = { processCutterArea = function(vehicle, _workArea, _dt)
    local p = vehicle.spec_cutter.workAreaParameters
    p.lastMultiplierArea = p.lastMultiplierArea + 10
    return 10, 10
end }
local ORIG_CUT = Cutter.processCutterArea
local function mowerArea(_vehicle, _workArea, _dt) return 5, 5 end
-- Type registration (SpecializationUtil.md:448): the type holds its own copy.
local CUTTER_TYPE = { name = "cutter", specializationsByName = { cutter = {} },
                      functions = { processCutterArea = Cutter.processCutterArea } }
local OTHER_TYPE = { name = "tractor", specializationsByName = {}, functions = {} }
g_vehicleTypeManager = { types = { cutter = CUTTER_TYPE, tractor = OTHER_TYPE } }

local mission = g_currentMission
mission.vehicleSystem = { vehicles = {} }

-- Vehicle load: copy the type functions (Vehicle.md:3501), then each work area stores
-- self[functionName] (WorkArea.md:665).
local function loadVehicle(name, cutterAreas, withMowerArea)
    local v = { name = name, type = CUTTER_TYPE,
                spec_cutter = { workAreaParameters = { lastMultiplierArea = 0 } },
                spec_workArea = { workAreas = {} },
                processMowerArea = mowerArea }
    for fname, f in pairs(CUTTER_TYPE.functions) do v[fname] = f end
    local list = {}
    for _ = 1, cutterAreas or 1 do list[#list + 1] = "processCutterArea" end
    if withMowerArea then list[#list + 1] = "processMowerArea" end
    for _, functionName in ipairs(list) do
        local wa = { functionName = functionName, start = 1 }
        wa.processingFunction = v[functionName]
        table.insert(v.spec_workArea.workAreas, wa)
    end
    table.insert(mission.vehicleSystem.vehicles, v)
    return v
end
-- One cut pass: the work area update calls the stored pointer of each cutter work area
-- (WorkArea.md:873). Returns the grain of the pass.
local function cut(v)
    local p = v.spec_cutter.workAreaParameters
    p.lastMultiplierArea = 0
    for _, wa in ipairs(v.spec_workArea.workAreas) do
        if wa.functionName == "processCutterArea" then
            -- The engine compares the first return with 0 (WorkArea.md:873-875).
            local realArea = wa.processingFunction(v, wa, 16)
            if type(realArea) ~= "number" then error("the stored pointer returned " .. tostring(realArea) .. ", not a number") end
        end
    end
    return p.lastMultiplierArea
end
-- Another mod that scales the grain of a pass by its own factor, the way Soil
-- Fertilizer's zone yield wrapper does: it scales only the delta of the pass.
local function foreignWrapper(chainFn, factor)
    return function(self, workArea, dt)
        local p = self.spec_cutter.workAreaParameters
        local before = p.lastMultiplierArea
        local a, b = chainFn(self, workArea, dt)
        p.lastMultiplierArea = before + (p.lastMultiplierArea - before) * factor
        return a, b
    end
end

local mgr
local function setStress(s) mgr.stressModifier.fieldStress[7] = s end
local KEEP -- 1 - stress 1.0 x the cap

-- Saved vehicles: they load before the mission starts.
local SAVED, SAVED_TWO, SAVED_SF_FIRST, SAVED_SF_AFTER, SAVED_ERR
local SPAWNED

group("H0 entry", function()
    mission.settingsHub = { registerModule = function() return true end }
    mission.missionDynamicInfo = mission.missionDynamicInfo or { isMultiplayer = false }
    g_settingsHub = nil
    g_server, g_client = { broadcastEvent = function() end }, nil
    quiet(function() Mission00.load(mission) end)
    quiet(function() Mission00.loadMission00Finished(mission) end)

    SAVED = loadVehicle("saved header", 1, true)
    SAVED_TWO = loadVehicle("saved header with two cutter work areas", 2, true)
    SAVED_SF_FIRST = loadVehicle("saved header, another mod wrapped it before SCS")
    SAVED_SF_AFTER = loadVehicle("saved header, another mod wraps it after SCS")
    SAVED_ERR = loadVehicle("saved header whose chain fails one time")
    -- Another mod that installs before SCS wraps the stored pointer.
    local waF = SAVED_SF_FIRST.spec_workArea.workAreas[1]
    waF.processingFunction = foreignWrapper(waF.processingFunction, 0.5)
    -- A chain that throws on its next pass only.
    local waE = SAVED_ERR.spec_workArea.workAreas[1]
    local inner = waE.processingFunction
    SAVED_ERR.failNext = true
    waE.processingFunction = function(self, workArea, dt)
        if self.failNext then self.failNext = false; error("engine fault in the chain") end
        return inner(self, workArea, dt)
    end

    quiet(function() Mission00.onStartMission(mission) end)
    mgr = mission.cropStressManager
    KEEP = 1 - 1.0 * mgr.stressModifier:getMaxYieldLoss()

    -- Another mod that installs after SCS wraps the stored pointer on top.
    local waA = SAVED_SF_AFTER.spec_workArea.workAreas[1]
    waA.processingFunction = foreignWrapper(waA.processingFunction, 0.5)

    SPAWNED = loadVehicle("header spawned after the start")
    T.ok("H0 [reached] main.lua built the manager and the harvest hook is installed",
        mgr ~= nil and CropStressModifier.harvestHookInstalled == true)
    T.near("H0 the cap is the default 0.30, so stress 1.0 keeps 0.70", KEEP, 0.70, 1e-9)
end)

group("H1 a header loaded from the save takes the drought cut", function()
    setStress(1.0)
    T.near("H1 saved header at stress 1.0: 10 x 0.70", cut(SAVED), 10 * KEEP, 1e-9)
    T.near("H1 header spawned after the start at stress 1.0: 10 x 0.70", cut(SPAWNED), 10 * KEEP, 1e-9)
    T.near("H1 a second pass of the saved header: the same cut again", cut(SAVED), 10 * KEEP, 1e-9)
    setStress(0)
    T.near("H1 saved header at stress 0: no cut", cut(SAVED), 10, 1e-9)
    T.near("H1 spawned header at stress 0: no cut", cut(SPAWNED), 10, 1e-9)
    setStress(0.5)
    T.near("H1 saved header at stress 0.5: 10 x (1 - 0.5 x 0.30)", cut(SAVED), 10 * (1 - 0.5 * 0.30), 1e-9)
end)

group("H2 every cutter work area, and only those", function()
    setStress(1.0)
    T.near("H2 a saved header with two cutter work areas: 2 x 10 x 0.70", cut(SAVED_TWO), 20 * KEEP, 1e-9)
    local areas = SAVED_TWO.spec_workArea.workAreas
    T.ok("H2 the two cutter work areas each hold a new pointer",
        areas[1].processingFunction ~= ORIG_CUT and areas[2].processingFunction ~= ORIG_CUT
        and areas[1].processingFunction ~= areas[2].processingFunction)
    T.ok("H2 a work area of another function keeps its stored pointer",
        areas[3].processingFunction == mowerArea and SAVED.spec_workArea.workAreas[2].processingFunction == mowerArea)
end)

group("H3 a second mission start does not cut twice", function()
    setStress(1.0)
    quiet(function() Mission00.onStartMission(mission) end)
    T.near("H3 saved header after a second start: 10 x 0.70 (not 0.49)", cut(SAVED), 10 * KEEP, 1e-9)
    T.near("H3 spawned header after a second start: 10 x 0.70", cut(SPAWNED), 10 * KEEP, 1e-9)
    local later = loadVehicle("header loaded after the second start")
    T.near("H3 a header loaded after it: 10 x 0.70", cut(later), 10 * KEEP, 1e-9)
end)

group("H4 an install after the mod scripts load again does not cut twice", function()
    -- ASSUMPTION, not verified against a source: the engine keeps Cutter and the vehicle
    -- types across a second savegame in one game process, while the mod scripts load
    -- again and set the flag to false (CropStressModifier.lua). If so, Layers 1 and 2
    -- wrap tables that already hold a wrapper. The fix does not depend on it.
    setStress(1.0)
    CropStressModifier.harvestHookInstalled = false
    quiet(function() Mission00.onStartMission(mission) end)
    local later = loadVehicle("header loaded after the second install")
    T.near("H4 a header that copies the twice-wrapped type function: 10 x 0.70 (not 0.49)", cut(later), 10 * KEEP, 1e-9)
    T.near("H4 saved header: 10 x 0.70", cut(SAVED), 10 * KEEP, 1e-9)
end)

group("H5 another mod's wrapper in the chain", function()
    setStress(1.0)
    T.near("H5 the other mod wrapped the stored pointer first: 10 x 0.5 x 0.70", cut(SAVED_SF_FIRST), 10 * 0.5 * KEEP, 1e-9)
    T.near("H5 the other mod wrapped it after SCS: 10 x 0.5 x 0.70", cut(SAVED_SF_AFTER), 10 * 0.5 * KEEP, 1e-9)
    -- A chain with an SCS wrapper the sweep does not know (made before the mod scripts
    -- loaded again), under another mod's wrapper: the sweep wraps it one more time.
    local v = loadVehicle("header with SCS, other mod, SCS in its chain")
    local wa = v.spec_workArea.workAreas[1]
    wa.processingFunction = foreignWrapper(wa.processingFunction, 0.5)
    quiet(function() Mission00.onStartMission(mission) end)
    T.near("H5 two SCS wrappers and another mod in one chain: 10 x 0.5 x 0.70", cut(v), 10 * 0.5 * KEEP, 1e-9)
end)

group("H6 an error in the chain does not stop later cuts", function()
    setStress(1.0)
    local ok, err = pcall(cut, SAVED_ERR)
    T.ok("H6 the error goes on to the caller", not ok and tostring(err):find("engine fault in the chain", 1, true) ~= nil, tostring(err))
    T.near("H6 the next pass of that header still takes the cut", cut(SAVED_ERR), 10 * KEEP, 1e-9)
end)

group("H7 an SCS wrapper whose manager is not ready does not block a ready one", function()
    -- Models an SCS wrapper left from an earlier load of the mod scripts, on top of the
    -- wrapper of this load. The old one sees no ready manager. Here a wrapper between the
    -- two makes the manager ready only for the inner call. Chain: SCS (sweep), then the
    -- wrapper between, then SCS (the type function this header copied at load).
    setStress(1.0)
    local v = loadVehicle("header with an SCS wrapper that is not ready on top")
    local wa = v.spec_workArea.workAreas[1]
    local chainFn = wa.processingFunction
    wa.processingFunction = function(self, workArea, dt)
        mgr.isInitialized = true
        local a, b = chainFn(self, workArea, dt)
        mgr.isInitialized = false
        return a, b
    end
    local swept
    quiet(function() swept = CropStressModifier.wrapCutterWorkAreas() end)
    mgr.isInitialized = false
    local ok, got = pcall(cut, v)
    mgr.isInitialized = true
    T.ok("H7 the sweep wrapped the top of that chain", swept == 1, tostring(swept))
    T.near("H7 the outer wrapper is not ready, the inner one is: 10 x 0.70", ok and got or -1, 10 * KEEP, 1e-9)
end)
