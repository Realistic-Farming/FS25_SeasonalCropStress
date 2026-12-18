-- 2026-08-22 (Wizard): with MasterHUD installed this mod's own moisture HUD hide/move keys
-- must not merely be inert, they must not REGISTER at all - that is what removes their rows
-- from the F1 legend and the Controls list. Probed on TaxMod first. Only CS_TOGGLE_HUD and
-- CS_EDIT_HUD are gated; irrigation, consultant and settings register as always.
-- Passed through a function rather than "cond and nil or x": in Lua nil is falsy, so that
-- idiom would hand back the action every time and silently do nothing.
local function __rfMhOwnsHudKeys()
    return ((g_currentMission ~= nil and g_currentMission.masterHUD) or g_masterHUD) ~= nil
end
local function __rfHudAct(actionId)
    if __rfMhOwnsHudKeys() then return nil end
    return actionId
end

-- ============================================================
-- FS25_SeasonalCropStress : main.lua
-- Entry point. Loads all modules via source() in strict dependency
-- order, then wires up FS25 lifecycle hooks.
--
-- Load order:
--   1. Weather bridge
--   2. Core simulation (soil, stress, irrigation)
--   3. Settings
--   4. Player-facing systems (HUD, consultant)
--   5. Optional mod bridges (activated at runtime if mods present)
--   6. Event bus
--   7. Persistence
--   8. GUI dialogs
--   9. Central coordinator (depends on everything above)
-- ============================================================

-- Hot-reload latch (FuelCosts reference): g_currentModDirectory and
-- g_currentModName are nil on a live re-source, so they are latched into
-- module globals on first load, with a g_modsDirectory loose-folder fallback.
SeasonalCropStressModDirectory = SeasonalCropStressModDirectory
    or g_currentModDirectory
    or (g_modsDirectory ~= nil and (g_modsDirectory .. "FS25_SeasonalCropStress/") or nil)
SeasonalCropStressModName = SeasonalCropStressModName or g_currentModName or "FS25_SeasonalCropStress"
local modDir = SeasonalCropStressModDirectory

-- Weather bridge
-- Live Controls chord for an InputAction, so hints show the real
-- binding rather than a factory default (KEYBINDS-R220-20261006).
source(modDir .. "src/utils/CsLiveKeyLabel.lua")
-- SCS-273: the water model in millimetres (pure maths). WeatherIntegration and
-- SoilMoistureSystem read it, and SoilMoistureSystem's soil table is its table.
source(modDir .. "src/WaterBalance.lua")
source(modDir .. "src/WeatherIntegration.lua")

-- Value-map substrate (SCS-039): loads BEFORE SoilMoistureSystem, which
-- delegates to it when the engine is capable and falls back to its own
-- cell store when it is not.
source(modDir .. "src/maps/CropStressValueMap.lua")

-- Client fine-snapshot currentness (SCS-039 / SDS 3.7): engine-free staging
-- and semantic currentness for the row/delta delivery. SoilMoistureSystem
-- instantiates it at construction, so it must load before first use.
source(modDir .. "src/SoilFineSnapshot.lua")

-- Core simulation
-- SCS-249: the FAO-56 crop coefficient. SoilMoistureSystem reads it each hour.
source(modDir .. "src/CropCoefficient.lua")
source(modDir .. "src/WinterWater.lua")   -- part C: before SoilMoistureSystem
source(modDir .. "src/SoilMoistureSystem.lua")
-- SCS-T7: spreadLitres, one write per moisture cell for a machine's footprint
-- (adds methods to SoilMoistureSystem, so it loads right after it).
source(modDir .. "src/SoilMoistureSpread.lua")
-- RSF-F247: the parcel probe, fill, ground check and member anchor (adds methods
-- to SoilMoistureSystem, so it loads right after it).
source(modDir .. "src/SoilMoistureGround.lua")
-- #248 and #251: growth-stage spans by state name (heat and frost stages and the drought windows read them).
source(modDir .. "src/utils/GrowthStageSpans.lua")
source(modDir .. "src/CropStressModifier.lua")
source(modDir .. "src/ForageLedger.lua")        -- #262: a forage field mowed in parts
source(modDir .. "src/IrrigationManager.lua")
-- SCS-042 one-hop runoff: after IrrigationManager, before CropStressManager, which
-- constructs it beside the moisture owner.
source(modDir .. "src/RunoffSystem.lua")

-- Option-Scaling Spine (pure library, vendored from SettingsHub)
source(modDir .. "src/integrations/OptionScalingResolver.lua")

-- Settings
source(modDir .. "src/ReleaseGate.lua")
source(modDir .. "src/settings/CropStressSettings.lua")
source(modDir .. "src/settings/CropStressSettingsPanel.lua")
source(modDir .. "src/settings/CropStressSettingsIntegration.lua")
source(modDir .. "src/settings/SettingsHubBridge.lua")

-- Player-facing systems
source(modDir .. "src/HUDOverlay.lua")
source(modDir .. "src/CropConsultant.lua")

-- Optional mod bridges
source(modDir .. "src/NPCIntegration.lua")
source(modDir .. "src/FinanceIntegration.lua")
source(modDir .. "src/UsedEquipmentMarketplace.lua")
source(modDir .. "src/SoilFertilizerIntegration.lua")
source(modDir .. "src/CoursePlayIntegration.lua")
source(modDir .. "src/AutoDriveIntegration.lua")
source(modDir .. "src/SprayerIntegration.lua")
source(modDir .. "src/IrrigatorSectorIntegration.lua")

-- Bedrock bridges (optional, delegate-when-present against the four core APIs)
source(modDir .. "src/integrations/CropStressStateLedgerBridge.lua")
source(modDir .. "src/integrations/CropStressNetworkSyncBridge.lua")
source(modDir .. "src/integrations/CropStressMasterHUDBridge.lua")

-- Event bus
source(modDir .. "src/events/CropStressSettingsSyncEvent.lua")
source(modDir .. "src/events/CropStressMoistureInitEvent.lua")
-- SCS-274: part B values of changed fields, hourly, when NetworkSync is absent
source(modDir .. "src/events/CropStressFieldWaterEvent.lua")
source(modDir .. "src/events/CropStressWinterStateEvent.lua")
source(modDir .. "src/events/CropStressIrrigateNowEvent.lua")
source(modDir .. "src/events/CropStressIrrigateNowResultEvent.lua")
source(modDir .. "src/events/CropStressIrrigationStateEvent.lua")
source(modDir .. "src/events/CropStressMoistureRowEvent.lua")
source(modDir .. "src/events/CropStressMoistureControlEvent.lua")
source(modDir .. "src/events/CropStressMoistureDeltaEvent.lua")
source(modDir .. "src/events/CropStressPivotRemoteEvent.lua")
-- [BUILD 00:33] schedule + Auto/Manual sync (dialog Save -> server -> clients)
source(modDir .. "src/events/CropStressScheduleSyncEvent.lua")
-- SCS-046 rain-key command + result events (server-authoritative rain-key controls)
source(modDir .. "src/events/CropStressRainKeyCommandEvent.lua")
source(modDir .. "src/events/CropStressRainKeyResultEvent.lua")
-- SCS #191 follow-up: a client admin's Simulate Heat Wave request + server result
source(modDir .. "src/events/CropStressHeatRequestEvent.lua")
source(modDir .. "src/events/CropStressHeatResultEvent.lua")

-- Persistence
source(modDir .. "src/SaveLoadHandler.lua")

-- Map overlay & PDA screen (load before CropStressManager so hooks install in time)
source(modDir .. "src/ui/CsMoistureMapOverlay.lua")
source(modDir .. "src/ui/CsMapHooks.lua")
source(modDir .. "src/ui/CsPDAScreen.lua")
-- RF Esc greenfield (NO-HOST Option B): shared door + Crop Stress module.
-- Legacy CsPDAScreen Esc tab stands down when menuRealisticFarming is live.
-- CsMapHooks left on development path (Map overlay only; no Esc MapFrame rewrite).
source(modDir .. "src/ui/RfEscModules.lua")
source(modDir .. "src/ui/RfPdaMenuPage.lua")
source(modDir .. "src/ui/RfEscBootstrap.lua")
-- DEV: Esc UIDebugger (F6). Install no-ops if Soil (or another mod) already registered.
source(modDir .. "src/ui/RfEscUiDebugger.lua")
-- FarmPatchUtil is deliberately NOT shipped: Wizard's leftover wave excluded the
-- farm-patch code (it stays local). CsRfPdaGuest references it nil-guarded, so
-- this mod works without it. Do not re-add the source line without the file.
source(modDir .. "src/ui/CsRfPdaGuest.lua")
source(modDir .. "src/ui/CsHelpDialog.lua")

-- GUI dialog loader (must precede dialog scripts)
source(modDir .. "src/gui/CsDialogLoader.lua")

-- GUI dialogs
source(modDir .. "gui/FieldMoisturePanel.lua")
source(modDir .. "gui/IrrigationScheduleDialog.lua")
source(modDir .. "gui/CropConsultantDialog.lua")

-- Central coordinator (must load last : depends on all modules above)
source(modDir .. "src/CropStressManager.lua")

-- ============================================================
-- INPUT BINDING (NPCFavor pattern : confirmed working)
-- Hook PlayerInputComponent.registerActionEvents. This is the ONLY
-- correct point to register action events in FS25; calling
-- g_inputBinding:registerActionEvent directly in loadMission00Finished
-- is not inside the player input context and silently does nothing.
-- ============================================================
-- BUILD 04:34 (Wizard ruling, supersedes the BUILD 22:13 removal): the moisture HUD
-- callbacks are restored WITH their surface - CropStressManager constructs the real
-- HUDOverlay again instead of the noop stub, which is what made these rows
-- lit-but-dead in the first place (PB-H05). The 22:13 principle stands satisfied the
-- other way around: the actions now drive a HUD that exists.
local function csToggleHUDCallback(_, _, inputValue)
    -- 2026-08-22 (Wizard): MasterHUD takeover. When MasterHUD is installed it owns the
    -- suite-wide hide/move binds, so this mod's own per-mod key is deliberately inert:
    -- one surface, one way to reach it. Standalone (no MasterHUD) this runs normally.
    -- Canonical presence check, the same expression the suite's MasterHUD bridges use.
    if ((g_currentMission ~= nil and g_currentMission.masterHUD) or g_masterHUD) ~= nil then
        return
    end
    if (inputValue or 0) <= 0 then return end
    if g_cropStressManager ~= nil then g_cropStressManager:onToggleHUD() end
end

local function csEditHUDCallback(_, _, inputValue)
    -- 2026-08-22 (Wizard): MasterHUD takeover. When MasterHUD is installed it owns the
    -- suite-wide hide/move binds, so this mod's own per-mod key is deliberately inert:
    -- one surface, one way to reach it. Standalone (no MasterHUD) this runs normally.
    -- Canonical presence check, the same expression the suite's MasterHUD bridges use.
    if ((g_currentMission ~= nil and g_currentMission.masterHUD) or g_masterHUD) ~= nil then
        return
    end
    if (inputValue or 0) <= 0 then return end
    if g_cropStressManager ~= nil and g_cropStressManager.hudOverlay ~= nil then
        local hud = g_cropStressManager.hudOverlay
        if hud.editMode then
            hud:exitEditMode()
        elseif hud.isVisible then
            hud:enterEditMode()
        end
    end
end

local function csOpenIrrigationCallback(_, _, inputValue)
    if (inputValue or 0) <= 0 then return end
    if g_cropStressManager ~= nil then g_cropStressManager:onOpenIrrigationDialog() end
end

local function csOpenConsultantCallback(_, _, inputValue)
    if (inputValue or 0) <= 0 then return end
    if g_cropStressManager ~= nil then g_cropStressManager:onOpenConsultantDialog() end
end

local function csOpenSettingsCallback(_, _, inputValue)
    if (inputValue or 0) <= 0 then return end
    if g_cropStressManager ~= nil then g_cropStressManager:onToggleSettings() end
end

do
    if PlayerInputComponent ~= nil and PlayerInputComponent.registerActionEvents ~= nil then
        local origFn = PlayerInputComponent.registerActionEvents
        PlayerInputComponent.registerActionEvents = function(inputComponent, ...)
            origFn(inputComponent, ...)
            if inputComponent.player ~= nil and inputComponent.player.isOwner then
                g_inputBinding:beginActionEventsModification(PlayerInputComponent.INPUT_CONTEXT_NAME)

                local function reg(actionId, callback, labelKey, labelFallback)
                    if actionId == nil then return end
                    local ok, eventId = g_inputBinding:registerActionEvent(
                        actionId, CropStressManager, callback,
                        false, true, false, false, nil, true
                    )
                    if ok and eventId ~= nil then
                        g_inputBinding:setActionEventActive(eventId, true)
                        g_inputBinding:setActionEventTextPriority(eventId, GS_PRIO_NORMAL)
                        local label = (g_i18n ~= nil and g_i18n:getText(labelKey)) or labelFallback
                        g_inputBinding:setActionEventText(eventId, label)
                    end
                end

                reg(__rfHudAct(InputAction.CS_TOGGLE_HUD),      csToggleHUDCallback,      "input_CS_TOGGLE_HUD",      "Toggle Moisture HUD")
                reg(InputAction.CS_OPEN_IRRIGATION, csOpenIrrigationCallback, "input_CS_OPEN_IRRIGATION", "Open Irrigation Manager")
                reg(InputAction.CS_OPEN_CONSULTANT, csOpenConsultantCallback, "input_CS_OPEN_CONSULTANT", "Open Crop Consultant")
                reg(__rfHudAct(InputAction.CS_EDIT_HUD),        csEditHUDCallback,        "input_CS_EDIT_HUD",        "Edit/Move Moisture HUD")
                reg(InputAction.CS_OPEN_SETTINGS,   csOpenSettingsCallback,   "input_CS_OPEN_SETTINGS",   "Open Crop Stress Settings")

                g_inputBinding:endActionEventsModification()
            end
        end
        print("[CropStress] PlayerInputComponent hook installed")
    else
        print("[CropStress] WARNING: PlayerInputComponent.registerActionEvents not available : keybinds will not work")
    end
end

-- ============================================================
-- VEHICLE INPUT HOOK
-- Register CS_TOGGLE_HUD, CS_EDIT_HUD and CS_OPEN_SETTINGS in the vehicle input
-- context so the HUD keys work while driving (PlayerInputComponent context is
-- on-foot only; vehicles require a separate registration via Vehicle).
-- BUILD 04:34: the two moisture HUD actions are back with their restored HUD.
-- ============================================================
do
    if Vehicle ~= nil and type(Vehicle.registerActionEvents) == "function" then
        Vehicle.registerActionEvents = Utils.appendedFunction(
            Vehicle.registerActionEvents,
            function(vehicle, isActiveForInput, isSelected)
                if not isActiveForInput then return end
                if not g_inputBinding then return end

                local function regV(actionId, callback)
                    if actionId == nil then return end
                    g_inputBinding:registerActionEvent(
                        actionId, CropStressManager, callback,
                        false, true, false, true
                    )
                end

                regV(__rfHudAct(InputAction.CS_TOGGLE_HUD),    csToggleHUDCallback)
                regV(__rfHudAct(InputAction.CS_EDIT_HUD),      csEditHUDCallback)
                regV(InputAction.CS_OPEN_SETTINGS, csOpenSettingsCallback)
            end
        )
        print("[CropStress] Vehicle action hook installed for in-vehicle HUD keys")
    else
        print("[CropStress] WARNING: Vehicle.registerActionEvents not available : in-vehicle keybinds disabled")
    end
end

-- ============================================================
-- Lifecycle reference -- set in Mission00.load, cleared in FSBaseMission.delete
-- ============================================================
local g_csManager = nil

-- 1. Mission load: create the manager
Mission00.load = Utils.appendedFunction(Mission00.load, function(self, ...)
    g_csManager = CropStressManager.new()
    getfenv(0)["g_cropStressManager"] = g_csManager
    -- Cross-mod bridge: g_currentMission is a shared C++ object visible to all mods.
    -- getfenv(0) is per-mod scoped in FS25; use mission property for reliable cross-mod detection.
    self.cropStressManager = g_csManager
    print("[CropStress] CropStressManager created (v1.2.0.0)")
end)

-- 2. Mission fully loaded: initialize all systems
Mission00.loadMission00Finished = Utils.appendedFunction(Mission00.loadMission00Finished, function(self, ...)
    if g_csManager == nil then return end

    g_csManager:initialize()

    -- Register with SettingsHub (if installed) so FarmTablet's System Settings
    -- app can list Seasonal Crop Stress' settings. No-ops safely if absent.
    SeasonalSettingsHubBridge.register(g_csManager)

    -- Register with StateLedger (if installed) so crop-stress state persists into
    -- the shared master save file. cropStressData.xml stays the safety copy (#255).
    -- No-ops safely if absent.
    CropStressStateLedgerBridge.register(g_csManager)

    -- Register with NetworkSync (if installed) so the hourly moisture/stress
    -- broadcast batches through NetworkSync's 1Hz map. The join full-sync and the
    -- moisture event class stay as the fallback. No-ops safely if absent.
    CropStressNetworkSyncBridge.register(g_csManager)

    -- Register with MasterHUD (if installed) so the crop-stress HUD draws through
    -- its single suspend-aware loop; the FSBaseMission.draw hook stands down when
    -- active. No-ops safely if absent.
    CropStressMasterHUDBridge.register(g_csManager)

    -- Install field-ready updater immediately after initialize (NPCFavor pattern).
    -- The updater polls g_currentMission.isMissionStarted + g_fieldManager.fields
    -- each frame and self-removes once enumeration succeeds.
    g_csManager:installFieldReadyUpdater()

    -- Register dialogs with CsDialogLoader (NPCFavor confirmed pattern).
    -- Dialogs are lazily loaded on first CsDialogLoader.show() call:
    --   ensureLoaded() creates the instance + calls g_gui:loadGui()
    --   to g_gui:loadGui() calls onCreate() to superClass().onCreate() auto-wires elements
    --   show() calls the data setter BEFORE g_gui:showDialog() fires onOpen()
    -- No stored instance references needed on g_csManager.
    CsDialogLoader.init(modDir)
    CsDialogLoader.register("IrrigationScheduleDialog", IrrigationScheduleDialog, "gui/IrrigationScheduleDialog.xml")
    CsDialogLoader.register("CropConsultantDialog",     CropConsultantDialog,     "gui/CropConsultantDialog.xml")
    CsDialogLoader.register("CsHelpDialog",             CsHelpDialog,             "xml/gui/CsHelpDialog.xml")

    -- Register PDA screen with InGameMenu
    if CsPDAScreen ~= nil then
        CsPDAScreen.register(modDir)
    end

    -- Register console debug commands
    if addConsoleCommand ~= nil then
        addConsoleCommand("csHelp",        "List all CropStress debug commands",                           "consoleHelp",        g_csManager)
        addConsoleCommand("csStatus",      "Print full system status to log",                              "consoleStatus",      g_csManager)
        addConsoleCommand("csSetMoisture", "Set field moisture: csSetMoisture <fieldId> <0.0-1.0>",        "consoleSetMoisture", g_csManager)
        addConsoleCommand("csSetLowerWater", "Set lower-layer water: csSetLowerWater <fieldId> <mm>",   "consoleSetLowerWater", g_csManager)
        addConsoleCommand("csSetSnow", "Set the map snow water: csSetSnow <mm>", "consoleSetSnow", g_csManager)
        addConsoleCommand("csSetFrost", "Set the map frost index: csSetFrost <C-days 0-57>", "consoleSetFrost", g_csManager)
        addConsoleCommand("csForceStress", "Force maximum stress: csForceStress <fieldId>",                "consoleForceStress", g_csManager)
        addConsoleCommand("csSimulateHeat","Simulate heat wave: csSimulateHeat <days>",                    "consoleSimulateHeat",g_csManager)
        -- Cultivator Settings owns csDebug; keep our toggle distinct and remove only our command on unload.
        addConsoleCommand("csDebugLog",    "Toggle verbose debug logging",                                 "consoleToggleDebug", g_csManager)
        addConsoleCommand("csConsultant",  "Open the Crop Consultant dialog",                              "consoleConsultant",  g_csManager)
        addConsoleCommand("csRelease",     "Release gate: show STABLE vs experimental-LOCKED systems",     "consoleRelease",     g_csManager)
        addConsoleCommand("csMapStats",    "Moisture value map: grain, settle cost, sync progress",       "consoleMapStats",    g_csManager)
        addConsoleCommand("csRainKeyCheck","SCS-046 rain key: state of one system (csRainKeyCheck <id>)", "consoleRainKeyCheck",g_csManager)
        addConsoleCommand("csWaterStatus","SCS-023 finite water: sources + mode (csWaterStatus <farmId>)","consoleWaterStatus", g_csManager)
    end
end)

-- 3. Per-frame update
FSBaseMission.update = Utils.appendedFunction(FSBaseMission.update, function(self, dt)
    if g_csManager ~= nil then g_csManager:update(dt) end
    -- Retry PDA registration each frame until InGameMenu is ready
    if CsPDAScreen ~= nil then CsPDAScreen._attemptDeferredRegister(dt) end
    -- Harvest-hook liveness backstop (see the install block near the bottom of this
    -- file). Guarded on the specialization actually being present so a genuinely
    -- absent Cutter cannot spam its skip message once per frame; the flag makes this
    -- a single boolean test for the rest of the session once the hook lands.
    if CropStressModifier ~= nil and not CropStressModifier.harvestHookInstalled
       and Cutter ~= nil and type(Cutter.processCutterArea) == "function" then
        CropStressModifier.installHarvestHook()
    end
    -- Mower-hook backstop (#262, block 8b below): one comparison per frame once the
    -- hook is in place on this mission.
    if CropStressModifier ~= nil and CropStressModifier._mowerHookMission ~= self
       and CropStressModifier.installMowerHook ~= nil then
        CropStressModifier.installMowerHook(self)
    end
    -- A mower frame lives inside one work tick. Close any frame that an error left open,
    -- so a later cut outside a mower is never charged (#262).
    if CropStressModifier ~= nil then
        CropStressModifier._mowerFrame = nil
        CropStressModifier._mowerCut = nil
    end
end)

-- 4. Draw hook (HUD rendering)
-- When FS25_MasterHUD is installed it owns our draw (its single suspend-aware loop
-- calls CropStressMasterHUDBridge.drawStack), so this hook stands down to avoid
-- double drawing. When MasterHUD is absent this hook runs the exact same body via
-- drawStack, so the two paths can never diverge.
FSBaseMission.draw = Utils.appendedFunction(FSBaseMission.draw, function(self)
    if CropStressMasterHUDBridge ~= nil and CropStressMasterHUDBridge.active then return end
    -- BUILD 21:53 (PB-H03, George TASK 21:39): the suite hide-all must govern this
    -- fallback too. When MasterHUD is present but the bridge registration failed or
    -- has not run yet, this hook is the path that draws - and before this gate it
    -- drew straight through the player's hide-all. Registered draws are gated inside
    -- MasterHUD itself; this closes the only RF-side leak. MasterHUD absent means
    -- there is no suite hide state to honor and the gate passes through.
    local suiteHud = (g_currentMission ~= nil and g_currentMission.masterHUD) or g_masterHUD
    if suiteHud ~= nil and suiteHud.hudsHidden == true then return end
    if CropStressMasterHUDBridge ~= nil then
        CropStressMasterHUDBridge.drawStack()
    elseif g_csManager ~= nil then
        g_csManager:draw()
    end
end)

-- 5. Cleanup on mission unload
FSBaseMission.delete = Utils.appendedFunction(FSBaseMission.delete, function(self)
    -- Reset dialog instances so the next mission load creates fresh ones.
    CsDialogLoader.cleanup()

    -- The mower hook (#262) keeps no reference to this mission or its vehicles.
    if CropStressModifier ~= nil then
        CropStressModifier._mowerHookMission = nil
        CropStressModifier._mowerFrame = nil
        CropStressModifier._mowerCut = nil
    end

    -- Retained deep page must not survive a mission unload.
    if CsPDAScreen ~= nil then
        CsPDAScreen._retainedDeepScreen = nil
    end

    if g_csManager ~= nil then
        g_csManager:delete()
        g_csManager = nil
        getfenv(0)["g_cropStressManager"] = nil
        if g_currentMission then g_currentMission.cropStressManager = nil end
        if removeConsoleCommand ~= nil then
            removeConsoleCommand("csHelp")
            removeConsoleCommand("csStatus")
            removeConsoleCommand("csSetMoisture")
            removeConsoleCommand("csSetLowerWater")
            removeConsoleCommand("csSetSnow")
            removeConsoleCommand("csSetFrost")
            removeConsoleCommand("csForceStress")
            removeConsoleCommand("csSimulateHeat")
            removeConsoleCommand("csDebugLog")
            removeConsoleCommand("csConsultant")
            removeConsoleCommand("csRelease")
            removeConsoleCommand("csMapStats")
            removeConsoleCommand("csRainKeyCheck")
            removeConsoleCommand("csWaterStatus")
        end
    end
end)

-- 6. Save
-- 'self' here is the FSCareerMissionInfo object, which IS the missionInfo
-- (it has savegameDirectory etc.; the same object CropStressSettings:load() receives).
-- #255: FS25 1.25.1.0 calls this with no xmlFile, and self.xmlFile is nil
-- (in-game probe), so the field data goes to the mod's own file. During the
-- call, self is g_currentMission.missionInfo and self.savegameDirectory is the
-- tempsavegame folder that the game then puts in place of the save (probe).
FSCareerMissionInfo.saveToXMLFile = Utils.appendedFunction(FSCareerMissionInfo.saveToXMLFile, function(self, xmlFile)
    if g_csManager == nil then return end
    -- Save field moisture / stress / irrigation schedules into the own file
    -- cropStressData.xml (and into xmlFile, if the engine passes one)
    g_csManager:saveToXMLFile(xmlFile, self)
    -- Save settings into separate sidecar cropStressSettings.xml
    if g_csManager.settings ~= nil then
        g_csManager.settings:saveToXMLFile(self)
    end
end)

-- 7. Mission start: load settings, install field-ready updater (NPCFavor pattern),
--    load saved field data. Field enumeration itself happens inside the updater
--    once g_currentMission.isMissionStarted + g_fieldManager.fields are ready.
Mission00.onStartMission = Utils.appendedFunction(Mission00.onStartMission, function(self, ...)
    if g_csManager == nil then return end

    -- FocusManager nil-node guard : installed here where FocusManager is guaranteed available
    if type(FocusManager) == "table" and type(FocusManager.loadSharedI3DFileFinished) == "function" then
        if not FocusManager._csNilNodeGuardInstalled then
            local origFn = FocusManager.loadSharedI3DFileFinished
            FocusManager.loadSharedI3DFileFinished = function(fm, i3dNode, failedReason, args)
                if i3dNode == nil then
                    print("[CropStress] FocusManager nil-node guard triggered : suppressed")
                    return
                end
                return origFn(fm, i3dNode, failedReason, args)
            end
            FocusManager._csNilNodeGuardInstalled = true
            print("[CropStress] FocusManager nil-node guard applied")
        end
    end

    -- Load settings first so subsystems get correct thresholds before fields init
    if self.missionInfo ~= nil then
        g_csManager.settings:load(self.missionInfo)
        g_csManager:applySettings()
    end
    -- SCS-041 SDS 5.1: persisted settings are now loaded (defaults when no file);
    -- the restore barrier waits on this fact alongside compact data, fields and
    -- the provider decision.
    if g_csManager.markSettingsLoaded ~= nil then
        g_csManager:markSettingsLoaded()
    end

    -- Install the self-removing frame updater that waits for g_fieldManager.fields
    -- to be populated, then enumerates fields and builds the fieldId map exactly once.
    g_csManager:installFieldReadyUpdater()

    -- Load saved moisture/stress/irrigation state (fresh game = no-op)
    g_csManager:loadFromXMLFile()
end)

-- 8a. Install the harvest yield hook.
--
-- HISTORY, kept because the old comment here was confidently wrong and cost us a
-- shipped-but-dead feature. It claimed FSBaseMission.onAllVehiclesLoaded was "the
-- first guaranteed-safe hook point" and cited NPCFavor and CoursePlay as witnesses.
-- NEITHER MOD USES IT, it appears in no reference doc, and it never fires: a full
-- session log contains none of installHarvestHook's three outcome lines (success or
-- either skip). Cutter.processCutterArea was therefore never wrapped and the yield
-- penalty had never run on any save. Certified in-game 2026-07-30 by forcing stress
-- to 1.0 and measuring litres per area across the harvest: a flat 0.4 L/m2 before
-- and after, i.e. no reduction at all.
--
-- Mission00.onStartMission is the proven point. SoilFertilizer installs its own
-- vehicle-specialization hooks there (Combine.addCutterArea,
-- FillUnit.addFillUnitFillLevel, Mower.onStartWorkAreaProcessing) and all three
-- install successfully every session, so the Cutter specialization is registered by
-- then. Cutter:processCutterArea(workArea, dt) is confirmed in the Community LUADOC
-- (Cutter.md:1853, registered via SpecializationUtil.registerFunction).
--
-- The per-frame retry in FSBaseMission.update below is the liveness backstop: if the
-- specialization is somehow not ready at onStartMission, we keep trying instead of
-- silently doing nothing for the rest of the session. installHarvestHook() sets
-- harvestHookInstalled only on success, so the retry costs one boolean test per frame
-- once it lands, and a genuine "Cutter absent" case still logs its reason.
--
-- Called at every mission start, with no flag check here: the savegame's vehicles
-- loaded before this point, so the work area pointers they stored at load hold no
-- wrapper. installHarvestHook() wraps those pointers at each call (Layer 4) and
-- installs Layers 1 to 3 one time only.
Mission00.onStartMission = Utils.appendedFunction(Mission00.onStartMission, function(self, ...)
    CropStressModifier.installHarvestHook()
end)

-- 8b. Install the mower drought-loss hook (#262). At EVERY mission start, with no
-- once-per-process flag: the harvest multiplier layer lives on the mission object, so
-- each mission needs its own, and a layer that another mod's unload put back to the
-- engine function is wrapped again. Layers that are already this mod's are left alone.
-- (CropStressModifier.installMowerHook explains the three layers.)
Mission00.onStartMission = Utils.appendedFunction(Mission00.onStartMission, function(self, ...)
    if CropStressModifier ~= nil and CropStressModifier.installMowerHook ~= nil then
        CropStressModifier.installMowerHook(self)
    end
end)

-- 8. Multiplayer: send initial state to new client
FSBaseMission.sendInitialClientState = Utils.appendedFunction(
    FSBaseMission.sendInitialClientState,
    function(self, connection, objectId, farmId)
        if g_csManager ~= nil then g_csManager:sendInitialClientState(connection) end
    end
)

-- 9. Mouse events : RMB repositions the HUD panel.
-- addModEventListener is the correct FS25 pattern for raw mouse input in mods.
-- FS25 button numbers: 1=left, 3=right, 2=middle (confirmed via FS25_NPCFavor).
--
-- Defensive stubs for the listener table. Per confirmed FS25_NPCFavor research, FS25 DOES
-- nil-check before calling keyEvent/update/draw/delete : ESC works correctly without stubs
-- (NPCFavor omits them and ESC functions fine). These stubs are kept as defensive practice
-- only; they do NOT prevent any crash.
addModEventListener({
    update   = function(self, dt) end,
    draw     = function(self) end,
    delete   = function(self) end,
    keyEvent = function(self, unicode, sym, modifier, isDown) end,
    mouseEvent = function(self, posX, posY, isDown, isUp, button)
        if g_csManager == nil then return end
        if g_gui ~= nil and g_gui:getIsGuiVisible() then return end
        -- Settings panel gets full mouse priority when open
        if g_csManager.settingsPanel ~= nil and g_csManager.settingsPanel:isOpen() then
            g_csManager.settingsPanel:onMouseEvent(posX, posY, isDown, isUp, button)
            return
        end
        if g_csManager.hudOverlay == nil then return end
        g_csManager.hudOverlay:onMouseEvent(posX, posY, isDown, isUp, button)
    end
})

-- ---------------------------------------------------------
-- Realistic Farming Control Center: publish runnable delegates.
--
-- CS_EDIT_HUD stays button-less: moving the panel needs the in-world drag, not a
-- dialog button. CS_TOGGLE_HUD now grows a hide/show button below (tison, 2026-08-27,
-- reversing the earlier "no CC button" call): the moisture HUD is hidden by default
-- and its physical key is suppressed under MasterHUD, which left MasterHUD players
-- unable to open it at all - the Control Center button restores that per-mod access.
-- __rfHudAct still gates the physical key; only the "no button" half is reversed.
-- ---------------------------------------------------------
local function registerControlCenterActions()
    local registry = g_currentMission ~= nil and g_currentMission.rfActionRegistry or nil
    if registry == nil then return end

    registry.registerAction({
        action     = "CS_OPEN_IRRIGATION",
        button     = "Open",
        order      = 1,
        closeFirst = true,
        run = function()
            if g_cropStressManager ~= nil then g_cropStressManager:onOpenIrrigationDialog() end
        end,
    })

    registry.registerAction({
        action     = "CS_OPEN_CONSULTANT",
        button     = "Open",
        order      = 2,
        closeFirst = true,
        run = function()
            if g_cropStressManager ~= nil then g_cropStressManager:onOpenConsultantDialog() end
        end,
    })

    registry.registerAction({
        action     = "CS_OPEN_SETTINGS",
        button     = "Open",
        order      = 3,
        closeFirst = true,
        run = function()
            if g_cropStressManager ~= nil then g_cropStressManager:onToggleSettings() end
        end,
    })

    -- Per-mod moisture HUD hide/show. onToggleHUD flips hudOverlay.isVisible and
    -- syncs settings.hudVisible; it is not MasterHUD-gated (only its key is), and
    -- HUDOverlay:draw honours isVisible under both draw paths. Live caption.
    registry.registerAction({
        action = "CS_TOGGLE_HUD", order = 4,
        button = function()
            local mgr = g_cropStressManager
            local hud = mgr ~= nil and mgr.hudOverlay or nil
            return (hud ~= nil and hud.isVisible) and "Hide" or "Show"
        end,
        run = function()
            local mgr = g_cropStressManager
            if mgr ~= nil and mgr.onToggleHUD ~= nil then
                mgr:onToggleHUD()
                local hud = mgr.hudOverlay
                return (hud ~= nil and hud.isVisible) and "Moisture HUD shown" or "Moisture HUD hidden"
            end
        end,
    })
end

Mission00.loadMission00Finished = Utils.appendedFunction(
    Mission00.loadMission00Finished, registerControlCenterActions)
