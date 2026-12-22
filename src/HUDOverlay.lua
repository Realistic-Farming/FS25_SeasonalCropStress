-- ============================================================
-- HUDOverlay.lua
-- Renders the field moisture panel in the lower-left corner.
-- Uses FS25 immediate-mode render functions (renderText, renderOverlay, setOverlayColor).
--
-- Phase 1: Basic moisture bars with auto-show/auto-hide
-- Phase 3: +Forecast strip for selected field, +click-based row selection
--
-- Layout (bottom-left, above minimap). BUILD 05:40: the header no longer carries a
-- key glyph - the toggle ships unbound (Rule 1) and Controls is the binding's truth.
-- ┌─────────────────────────────────────────────┐
-- │  CROP MOISTURE MONITOR                      │
-- │  Field 7 · Wheat S4    ████████░░ 78%  [SEL]│
-- │  Field 3 · Corn  S5 !  ███░░░░░░░ 32%       │
-- │  Field 5 · Corn  S3    ██████████ 80%       │
-- ├─────────────────────────────────────────────┤
-- │  5-DAY FORECAST : Field 7                   │
-- │  Today  D+1   D+2   D+3   D+4               │
-- │   78%    72%   65%   58%   52%               │
-- └─────────────────────────────────────────────┘
--
-- HUD coordinates: bottom-left origin. Y=0 at BOTTOM, increases UP.
-- All values are normalized screen fractions (0.0-1.0).
-- ============================================================

-- BUILD 17:57 + ATTN 18:02 (Wizard hot-reload law, FS25-HotReload-Guide.md Part 1):
-- reuse the existing class table on Ctrl+R reload so updated methods land on the
-- table live metatables already reference, instead of orphaning it.
HUDOverlay = HUDOverlay or {}
HUDOverlay.__index = HUDOverlay

local function getHUDRenderer()
    local masterHUD = (g_currentMission and g_currentMission.masterHUD) or g_masterHUD
    return masterHUD and masterHUD.renderer or nil
end

-- ── Main panel layout ──────────────────────────────────────
-- BUILD 15:47 (Sam DESIGN 15:46): fresh-save home is LEFT at (0.010, 0.180), panel
-- narrowed to 0.160 wide, rows capped at 4 - top edge 0.312, under Favors at 0.370.
-- The 5-day forecast strip moved from BELOW the panel to its RIGHT (see the
-- FORECAST constants and the draw call). A saved layout still wins (settings
-- hudPanelX/Y override these on load; their DEFAULTS mirror these values).
-- Wizard 2026-08-21: factory home is the suite layout Wizard arranged in-game
-- (must match CropStressSettings DEFAULTS hudPanelX/Y).
HUDOverlay.PANEL_X          = 0.012604
-- update(dt) receives milliseconds (BaseMission:update adds dt to mission time).
HUDOverlay.REBUILD_INTERVAL_MS = 1000
-- A critical alert shows the hidden HUD for two minutes, counted in dt milliseconds.
HUDOverlay.AUTO_HIDE_MS = 120000
-- Edit-mode border pulse: 4 radians per second (period about 1.57 s), the rate the
-- `sin(animTimer * 4)` pulse was written for, expressed per millisecond of dt.
HUDOverlay.PULSE_RAD_PER_MS = 0.004
HUDOverlay.PANEL_Y          = 0.236481
HUDOverlay.PANEL_W          = 0.160
HUDOverlay.ROW_H            = 0.024
HUDOverlay.HEADER_H         = 0.028
HUDOverlay.PADDING          = 0.004
-- BUILD 15:47: bar narrowed with the panel (was 0.080 in the 0.230-wide layout) so
-- the row label keeps proportional room; drawFieldRow also clips the label so it
-- can never run under the bar in the narrow layout.
-- Wizard 2026-08-21 (overlap repair): narrowed again to 0.045 and the row's right
-- side now reserves explicit columns INSIDE the panel: bar | pct text | scroll
-- gutter. The pct text used to start at panelW - pad (the panel's right edge) and
-- painted straight over whatever sat to the right - the forecast strip at factory
-- dock - and the blue scroll thumb painted over the pct/bar column. Both live in
-- reserved space now, so nothing crosses the panel border.
HUDOverlay.BAR_W            = 0.045
HUDOverlay.BAR_H            = 0.005556 -- 6 px at 1080p, base fill-level height
HUDOverlay.PCT_W            = 0.024   -- reserved width for the row's "NN%" text
HUDOverlay.SCROLL_GUTTER_W  = 0.010   -- reserved gutter for the scroll indicator
HUDOverlay.TEXT_SIZE         = 0.013
HUDOverlay.HEADER_TEXT_SIZE  = 0.014
-- BUILD 14:39 (Sam DESIGN 14:20): 6 -> 4 visible rows. At the factory home
-- (PANEL_Y 0.236481, scale 1) the four-row box tops out at about 0.380: header
-- 0.028 + rows 0.096 + paddings 0.008 + footer band 0.012. Every consumer (row paint, panel height, scroll
-- clamps) derives from this one constant, and scrolling still reaches the rest.
HUDOverlay.MAX_FIELDS        = 4
-- The footer line (the forecast hint or the edit hint, drawn at py + PADDING at a
-- text size of up to 0.011) gets its own band below the rows. calcPanelHeight adds
-- it, so the draw and every hit test keep one height. Without it the hint drew
-- into the last row, which started at py + 2 * PADDING.
HUDOverlay.FOOTER_H          = 0.012

-- ── Forecast strip layout ──────────────────────────────────
-- BUILD 15:47 (Sam DESIGN 15:46): the strip renders to the RIGHT of the main panel
-- (bottom-aligned with it, so at factory it sits at 0.180/0.180 with its top edge
-- at 0.260 - it never draws below py). It now has its OWN width (it used to borrow
-- PANEL_W), and the interior compressed to fit Sam's 0.100 x 0.080 box:
--   PADDING | PCT_ROW | BAR_AREA | PADDING | LABEL | HEADER  ≈ 0.080
HUDOverlay.FORECAST_W        = 0.100   -- strip width (no longer PANEL_W)
HUDOverlay.FORECAST_H        = 0.080   -- total height of the forecast panel
HUDOverlay.FORECAST_HEADER_H = 0.016
HUDOverlay.FORECAST_BAR_AREA = 0.026   -- height of vertical bars
HUDOverlay.FORECAST_ROW_H    = 0.014   -- pct text row below bars
HUDOverlay.FORECAST_LABEL_H  = 0.012   -- day label row above bars
HUDOverlay.FORECAST_COLS     = 5
HUDOverlay.FORECAST_COL_W    = 0.018   -- width per forecast column
HUDOverlay.FORECAST_BAR_H    = 0.010
HUDOverlay.FORECAST_TEXT_SZ  = 0.009

-- ── Scale & resize ─────────────────────────────────────────
HUDOverlay.MIN_SCALE          = 0.6
HUDOverlay.MAX_SCALE          = 1.6
HUDOverlay.RESIZE_HANDLE_SIZE = 0.008
-- A press on the fields pane that stays within this distance (screen fraction, per
-- axis) until release is a row click, not a drag (#234).
HUDOverlay.CLICK_SLOP         = 0.004

-- ── Width (edge-drag) ──────────────────────────────────────
-- Wizard 2026-08-21: NPCFavor/Workplace pattern - dragging the left/right edge
-- adjusts a width multiplier, independent of the corner-scale. The fields pane
-- floor is higher than Workplace's 0.5 because its right side carries fixed
-- columns (bar + pct + scroll gutter, ~0.083 of the 0.160 base) that must fit.
HUDOverlay.MIN_WIDTH_MULT = 0.75
HUDOverlay.MAX_WIDTH_MULT = 2.0
HUDOverlay.EDGE_BAND_W    = 0.008   -- hit band centred on each edge
HUDOverlay.EDGE_SENS      = 3.0     -- mouse dx -> width multiplier (Workplace value)

-- ── Selection highlight ────────────────────────────────────
-- A thin colored border is drawn on the selected row
HUDOverlay.SELECTED_BORDER_W  = 0.003
HUDOverlay.COLOR_SELECTED_BDR = {0.40, 0.80, 1.00, 0.90}  -- light blue

-- ── Colors ─────────────────────────────────────────────────
HUDOverlay.COLOR_BG          = {0.05, 0.05, 0.05, 0.78}
HUDOverlay.COLOR_HEADER_BG   = {0.10, 0.10, 0.10, 0.85}
HUDOverlay.COLOR_ROW_HOVER   = {0.15, 0.15, 0.15, 0.60}  -- subtle row highlight
HUDOverlay.COLOR_TEXT         = {0.90, 0.90, 0.90, 1.00}
HUDOverlay.COLOR_HEADER_TEXT  = {1.00, 1.00, 1.00, 1.00}
HUDOverlay.COLOR_BAR_BG      = {0.20, 0.20, 0.20, 0.80}
HUDOverlay.COLOR_HEALTHY     = {0.20, 0.75, 0.20, 1.00}  -- green  >60%
HUDOverlay.COLOR_WARNING     = {0.85, 0.70, 0.10, 1.00}  -- yellow 30-60%
HUDOverlay.COLOR_CRITICAL    = {0.85, 0.20, 0.10, 1.00}  -- red    <30%
HUDOverlay.COLOR_FORECAST_BG = {0.08, 0.08, 0.12, 0.82}
HUDOverlay.COLOR_DIM_TEXT    = {0.60, 0.60, 0.60, 1.00}
HUDOverlay.COLOR_EDIT_BORDER = {1.00, 0.60, 0.10, 0.90}  -- orange : edit mode indicator
HUDOverlay.EDIT_BORDER_W     = 0.002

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
-- CONSTRUCTOR
-- ============================================================
function HUDOverlay.new(manager)
    local self = setmetatable({}, HUDOverlay)
    self.manager        = manager
    self.isVisible      = false
    self.firstRunShown  = false

    -- Display rows rebuilt each frame
    self.displayRows    = {}

    -- Phase 3: selected field for forecast strip
    self.selectedFieldId   = nil
    self.forecastCache     = nil   -- cached {fieldId, projections[5]} : rebuilt when selection changes
    self.forecastDirty     = true

    -- Scrolling support
    self.scrollOffset      = 0     -- index of first visible field (0-based)
    self.maxVisibleFields  = HUDOverlay.MAX_FIELDS
    self.totalValidFields  = 0     -- cached by rebuildDisplayRows(); used by scroll() and drawScrollIndicator()

    -- Auto-show / auto-hide state
    self.autoShowActive = false
    self.autoHideTimer  = 0   -- milliseconds left; 0 = no auto-hide
    self.rebuildTimer   = 0   -- throttles row rebuilds

    -- LMB click-vs-drag detection: set true on LMB-down inside HUD, cleared on LMB-up.
    -- If LMB-up fires and we never started dragging/resizing, it counts as a row click.
    self.lmbDownOnHUD   = false

    -- Panel position : initialized from class constants, overridable via drag in edit mode
    self.panelX         = HUDOverlay.PANEL_X
    self.panelY         = HUDOverlay.PANEL_Y
    self.lastResolution = {g_screenWidth or 1920, g_screenHeight or 1080}

    -- Forecast pane position. nil,nil = docked to the panel's right edge (factory).
    -- Once the player drags the strip in edit mode it becomes an absolute position,
    -- persisted separately (settings hudForecastX/Y; -1 sentinel = still docked).
    self.forecastX      = nil
    self.forecastY      = nil

    -- Edit mode / drag state (mirrors NPCFavorHUD pattern)
    self.editMode       = false
    self.dragging       = false
    self.dragTarget     = nil   -- "panel" | "forecast" while dragging
    self.dragOffsetX    = 0
    self.dragOffsetY    = 0

    -- Scale & resize state
    self.scale            = 1.0
    self.resizing         = false
    self.resizeStartX     = 0
    self.resizeStartY     = 0
    self.resizeStartScale = 1.0
    self.hoverCorner      = nil
    self.animTimer        = 0

    -- Width state (edge-drag, NPCFavor/Workplace pattern). One multiplier per
    -- pane - the forecast strip widens independently of the fields pane.
    self.widthMult          = 1.0
    self.forecastWidthMult  = 1.0
    self.edgeDragging       = nil   -- nil | "left" | "right"
    self.edgeTarget         = nil   -- "panel" | "forecast" while edge-dragging
    self.edgeDragStartX     = 0
    self.edgeDragStartWidth = 1.0

    -- Camera freeze state (NPCFavor pattern)
    self.savedCamRotX     = nil
    self.savedCamRotY     = nil
    self.savedCamRotZ     = nil

    self.isInitialized  = false
    return self
end

-- ============================================================
-- INITIALIZE
-- ============================================================
function HUDOverlay:initialize()
    if self.manager ~= nil and self.manager.eventBus ~= nil then
        self.manager.eventBus.subscribe("CS_MOISTURE_UPDATED",   self.onMoistureUpdated,   self)
        self.manager.eventBus.subscribe("CS_CRITICAL_THRESHOLD", self.onCriticalThreshold, self)
    end

    -- Single shared overlay handle used for every filled-rect draw call.
    -- "dataS/menu/base/graph_pixel.dds" is a 1×1 white pixel in FS25 game data :
    -- tinted at draw time via setOverlayColor(handle, r, g, b, a).
    -- Guard: createImageOverlay is always available in FS25 PC/Console builds, but
    -- we check defensively so a missing function doesn't crash at draw time (see draw()).
    if createImageOverlay ~= nil then
        self.fillOverlay = createImageOverlay("dataS/menu/base/graph_pixel.dds")
    else
        csLog("WARNING: createImageOverlay not available : HUD rect rendering disabled")
    end

    self.isInitialized = true
    csLog("HUDOverlay initialized (Phase 3 : with forecast strip)")
end

-- ============================================================
-- UPDATE  (called every frame by CropStressManager:update())
-- ============================================================
function HUDOverlay:update(dt)
    if not self.isInitialized then return end
    if not self.isVisible then return end

    -- BUILD 04:34: suite hide-all governs this HUD's live state, not only its paint.
    -- Both draw paths (the MasterHUD self-draw and the gated FSBaseMission fallback)
    -- already skip while the suite is hidden, but this update ran on regardless - so
    -- hide-all during edit mode would have kept asserting the cursor and the frozen
    -- camera for a HUD the player could no longer see. Same rule MasterHUD applies to
    -- its own edit listeners: entering hide exits edit. The isVisible flag is NOT
    -- touched - a toggle-on while hidden stays an honest pending state that paints
    -- the moment the suite is shown again.
    local suiteHud = (g_currentMission ~= nil and g_currentMission.masterHUD) or g_masterHUD
    if suiteHud ~= nil and suiteHud.hudsHidden == true then
        if self.editMode then
            self:exitEditMode()
        end
        return
    end

    self.animTimer = self.animTimer + dt

    -- Edit mode: assert cursor every frame + freeze free-roam camera (NPCFavor pattern).
    -- When in a vehicle we still keep the cursor unlocked, but we must NOT touch the
    -- camera transforms : the vehicle controller owns them and fighting it causes the
    -- twitchy/locked camera bug reported by in-vehicle users.
    if self.editMode then
        if g_inputBinding and g_inputBinding.setShowMouseCursor then
            g_inputBinding:setShowMouseCursor(true)
        end
        if not self:isPlayerInVehicle() and self.savedCamRotX and getCamera and setRotation then
            local ok, cam = pcall(getCamera)
            if ok and cam and cam ~= 0 then
                pcall(setRotation, cam, self.savedCamRotX, self.savedCamRotY, self.savedCamRotZ)
            end
        end
        -- Auto-exit if a GUI/dialog opens
        if g_gui and (g_gui:getIsGuiVisible() or g_gui:getIsDialogVisible()) then
            self:exitEditMode()
        end
        -- Hover detection for corner handles
        if not self.dragging and not self.resizing and self.edgeDragging == nil then
            if g_inputBinding and g_inputBinding.mousePosXLast and g_inputBinding.mousePosYLast then
                self.hoverCorner = self:hitTestCorner(g_inputBinding.mousePosXLast, g_inputBinding.mousePosYLast)
            else
                self.hoverCorner = nil
            end
        end
    else
        self.hoverCorner = nil
    end

    -- Detect resolution changes and recalculate coordinates
    local currentResolution = { g_screenWidth, g_screenHeight }
    if self.lastResolution[1] ~= currentResolution[1] or self.lastResolution[2] ~= currentResolution[2] then
        self.lastResolution = currentResolution
        self:recalculateCoordinates()
    end

    -- LMB row click detection (rising-edge poll : must run every frame)
    self:detectRowClick()

    -- Throttle row rebuilds to once per second to avoid per-frame cost
    self.rebuildTimer = self.rebuildTimer + dt
    if self.rebuildTimer >= HUDOverlay.REBUILD_INTERVAL_MS then
        self.rebuildTimer = 0
        self:rebuildDisplayRows()
    end

    -- Rebuild forecast when selection changes or moisture is updated.
    -- Runs after rebuildDisplayRows so selectedFieldId is always up-to-date.
    if self.forecastDirty then
        self.forecastDirty = false
        self:rebuildForecast()
    end

    -- Auto-hide countdown: tick down and hide when the timer expires.
    -- Set by onCriticalThreshold() to auto-dismiss after a critical alert.
    if self.autoShowActive and self.autoHideTimer > 0 then
        self.autoHideTimer = self.autoHideTimer - dt
        if self.autoHideTimer <= 0 then
            self.autoHideTimer  = 0
            self.autoShowActive = false
            self.isVisible      = false
        end
    end
end

--- The edit-mode border pulse, 0..1. animTimer accumulates dt milliseconds.
function HUDOverlay:editPulse()
    return 0.5 + 0.5 * math.sin(self.animTimer * HUDOverlay.PULSE_RAD_PER_MS)
end

-- Recalculate panel position from saved relative coordinates when resolution changes.
-- Position is stored as normalized fractions in settings so it survives resolution changes.
function HUDOverlay:recalculateCoordinates()
    local settings = self.manager and self.manager.settings
    if settings == nil then return end
    self.panelX = settings.hudPanelX or HUDOverlay.PANEL_X
    self.panelY = settings.hudPanelY or HUDOverlay.PANEL_Y
    self.scale  = settings.hudScale  or 1.0
end

-- ============================================================
-- EDIT MODE (NPCFavor pattern : cursor unlock + camera freeze)
-- ============================================================

--- Returns true when the local player is seated in a vehicle.
-- In that context we still unlock the cursor, but we must NOT freeze the
-- vehicle camera : the vehicle's own camera controller owns those transforms.
--
-- FS25 1.24: a seated player stays g_localPlayer and reports the vehicle through
-- getCurrentVehicle(), a state function of the player's state machine (Player.lua:979;
-- nil on foot, PlayerOnFootStateMachine.lua:67; the vehicle when driving,
-- PlayerStateDriving.lua:83). The base game reads it the same way (LoadTrigger.lua:329,
-- VehicleSystem.lua:741). g_localPlayer is cleared only when the Player object is
-- deleted (BaseMission.lua:272) and nothing sets mission.controlledVehicle, so the
-- checks after Check 0 never saw a seated player (#234). They stay as fallbacks.
function HUDOverlay:isPlayerInVehicle()
    local mission = g_currentMission
    if mission == nil then return false end

    -- Check 0: the engine's own accessor.
    if g_localPlayer ~= nil and type(g_localPlayer.getCurrentVehicle) == "function" then
        local ok, vehicle = pcall(g_localPlayer.getCurrentVehicle, g_localPlayer)
        if ok and vehicle ~= nil then return true end
    end

    -- Check 1: controlledVehicle on mission : the authoritative FS25 in-vehicle flag.
    -- Set by BaseMission:setControlledVehicle() whenever the local player enters any vehicle.
    if mission.controlledVehicle ~= nil then return true end

    -- Check 2: Input binding context name.
    -- FS25 switches the active input context to a vehicle-specific name when driving.
    -- On foot the context is "PLAYER" or "ALL". Driving uses "VEHICLE", "COMBINE", etc.
    --
    -- IMPORTANT: Context name alone is NOT reliable : sibling mods (e.g. FS25_SoilFertilizer)
    -- may push custom input contexts (e.g. "SOIL_TOOL") while the player is still on foot.
    -- Guard with g_localPlayer: if a player pawn exists, we are on foot regardless of context.
    if g_localPlayer == nil and g_inputBinding ~= nil then
        local ok, ctx = pcall(function()
            if type(g_inputBinding.getContextName) == "function" then
                return g_inputBinding:getContextName()
            end
            return g_inputBinding.currentContextName or g_inputBinding.contextName
        end)
        if ok and ctx ~= nil then
            local upper = tostring(ctx):upper()
            if upper ~= "PLAYER" and upper ~= "ALL" and upper ~= "MENU" and upper ~= "" then
                return true
            end
        end
    end

    -- Check 3: g_localPlayer nil-implies-vehicle.
    -- FS25 despawns the player pawn when entering a vehicle. If the mission has
    -- started but g_localPlayer is nil, the local client is driving.
    if mission.isMissionStarted and g_localPlayer == nil then return true end

    -- Check 4: Explicit flags on g_localPlayer when it is present
    if g_localPlayer ~= nil then
        if g_localPlayer.controlledVehicle ~= nil then return true end
        if g_localPlayer.currentVehicle    ~= nil then return true end
        if g_localPlayer.isOnFoot == false          then return true end
    end

    -- Check 5: mission.player fallback
    local mPlayer = mission.player
    if mPlayer ~= nil then
        if mPlayer.controlledVehicle ~= nil then return true end
        if mPlayer.currentVehicle    ~= nil then return true end
    end

    return false
end

function HUDOverlay:enterEditMode()
    self.editMode   = true
    self.dragging   = false
    self.dragTarget = nil
    if g_inputBinding and g_inputBinding.setShowMouseCursor then
        g_inputBinding:setShowMouseCursor(true)
    end
    -- Only freeze the free-roam camera. When the player is driving, the
    -- vehicle's camera controller owns those transforms and fighting it causes
    -- the twitchy/locked camera the user reported. Cursor still unlocks fine.
    if not self:isPlayerInVehicle() then
        if getCamera and getRotation then
            local ok, cam = pcall(getCamera)
            if ok and cam and cam ~= 0 then
                local ok2, rx, ry, rz = pcall(getRotation, cam)
                if ok2 then
                    self.savedCamRotX, self.savedCamRotY, self.savedCamRotZ = rx, ry, rz
                end
            end
        end
    end
    csLog("HUD edit mode ON : drag to move, corners to resize (inVehicle=" .. tostring(self:isPlayerInVehicle()) .. ")")
end

-- One writer for every layout persist site (drag end, edit exit, hide mid-edit).
-- The forecast pane saves -1,-1 while docked; an absolute position once dragged.
function HUDOverlay:persistLayout()
    if self.manager == nil or self.manager.settings == nil then return end
    self.manager.settings.hudPanelX        = self.panelX
    self.manager.settings.hudPanelY        = self.panelY
    self.manager.settings.hudScale         = self.scale
    self.manager.settings.hudWidthMult     = self.widthMult
    self.manager.settings.hudForecastX     = self.forecastX or -1
    self.manager.settings.hudForecastY     = self.forecastY or -1
    self.manager.settings.hudForecastWMult = self.forecastWidthMult
end

function HUDOverlay:exitEditMode()
    self.editMode     = false
    self.dragging     = false
    self.dragTarget   = nil
    self.resizing     = false
    self.edgeDragging = nil
    self.edgeTarget   = nil
    self.hoverCorner  = nil
    self.savedCamRotX, self.savedCamRotY, self.savedCamRotZ = nil, nil, nil
    if g_inputBinding and g_inputBinding.setShowMouseCursor then
        g_inputBinding:setShowMouseCursor(false)
    end
    self:persistLayout()
    csLog("HUD edit mode OFF : position saved")
end

-- ── Geometry helpers ──────────────────────────────────────

-- ONE width source per pane. Every consumer (rect, rows, scroll gutter, hit
-- tests, chrome) reads these so an edge-drag reshapes everything together.
function HUDOverlay:getPanelW()
    return HUDOverlay.PANEL_W * (self.widthMult or 1.0) * self.scale
end

function HUDOverlay:getForecastW()
    return HUDOverlay.FORECAST_W * (self.forecastWidthMult or 1.0) * self.scale
end

function HUDOverlay:getHUDRect()
    local s      = self.scale
    local panelW = self:getPanelW()
    -- Use max(actual rows, 1) so hit-testing uses the same height the panel visually renders at.
    -- Previously, if displayRows was empty, numRows=0 forced calcPanelHeight(1) which is correct,
    -- but the real draw path passes max(numRows,1) as well. Keep consistent so dragging always works.
    local numRows = math.max(1, math.min(#self.displayRows, HUDOverlay.MAX_FIELDS))
    local panelH = self:calcPanelHeight(numRows)
    return self.panelX, self.panelY, panelW, panelH
end

-- Forecast pane rect. Docked to the panel's right edge until the player has
-- dragged it (forecastX/Y nil), absolute afterwards. The strip is a real pane
-- now: its own drag target, its own persisted home.
function HUDOverlay:getForecastRect()
    local s = self.scale
    local w = self:getForecastW()
    local h = HUDOverlay.FORECAST_H * s
    if self.forecastX ~= nil and self.forecastY ~= nil then
        return self.forecastX, self.forecastY, w, h
    end
    local px, py, pw, ph = self:getHUDRect()
    return px + pw + HUDOverlay.PADDING * s, py, w, h
end

-- The forecast pane participates in hit tests when it paints: with a selected
-- field's cache, or as the edit-mode placeholder (so it can be placed even
-- before a field is selected).
function HUDOverlay:isForecastShown()
    return self.forecastCache ~= nil or self.editMode
end

function HUDOverlay:isPointerOverPanel(posX, posY)
    local px, py, pw, ph = self:getHUDRect()
    return posX >= px and posX <= px + pw and posY >= py and posY <= py + ph
end

function HUDOverlay:isPointerOverForecast(posX, posY)
    if not self:isForecastShown() then return false end
    local fx, fy, fw, fh = self:getForecastRect()
    return posX >= fx and posX <= fx + fw and posY >= fy and posY <= fy + fh
end

function HUDOverlay:isPointerOverHUD(posX, posY)
    return self:isPointerOverPanel(posX, posY) or self:isPointerOverForecast(posX, posY)
end

function HUDOverlay:getResizeHandleRects()
    local px, py, pw, ph = self:getHUDRect()
    local hs = HUDOverlay.RESIZE_HANDLE_SIZE
    return {
        bl = {x = px,        y = py,        w = hs, h = hs},
        br = {x = px+pw-hs,  y = py,        w = hs, h = hs},
        tl = {x = px,        y = py+ph-hs,  w = hs, h = hs},
        tr = {x = px+pw-hs,  y = py+ph-hs,  w = hs, h = hs},
    }
end

function HUDOverlay:hitTestCorner(posX, posY)
    local handles = self:getResizeHandleRects()
    for key, rect in pairs(handles) do
        if posX >= rect.x and posX <= rect.x + rect.w
        and posY >= rect.y and posY <= rect.y + rect.h then
            return key
        end
    end
    return nil
end

-- Left/right edge bands on both panes (NPCFavor/Workplace width pattern).
-- Returns pane ("panel"|"forecast") and edge ("left"|"right"), or nil.
function HUDOverlay:hitTestEdge(posX, posY)
    local band = HUDOverlay.EDGE_BAND_W
    local px, py, pw, ph = self:getHUDRect()
    if posY >= py and posY <= py + ph then
        if posX >= px - band / 2 and posX <= px + band / 2 then return "panel", "left" end
        if posX >= px + pw - band / 2 and posX <= px + pw + band / 2 then return "panel", "right" end
    end
    if self:isForecastShown() then
        local fx, fy, fw, fh = self:getForecastRect()
        if posY >= fy and posY <= fy + fh then
            if posX >= fx - band / 2 and posX <= fx + band / 2 then return "forecast", "left" end
            if posX >= fx + fw - band / 2 and posX <= fx + fw + band / 2 then return "forecast", "right" end
        end
    end
    return nil, nil
end

function HUDOverlay:clampPosition()
    local px, py, pw, ph = self:getHUDRect()
    self.panelX = math.max(0.01, math.min(1.0 - pw - 0.01, self.panelX))
    self.panelY = math.max(ph + 0.01, math.min(0.99, self.panelY))
    -- Undocked forecast pane clamps on-screen independently.
    if self.forecastX ~= nil and self.forecastY ~= nil then
        local s  = self.scale
        local fw = self:getForecastW()
        local fh = HUDOverlay.FORECAST_H * s
        self.forecastX = math.max(0.01, math.min(1.0 - fw - 0.01, self.forecastX))
        self.forecastY = math.max(0.01, math.min(1.0 - fh - 0.01, self.forecastY))
    end
end

-- ============================================================
-- SELECT ROW AT POSITION  (shared by LMB and RMB paths)
-- Returns true if a row was hit.
-- ============================================================
function HUDOverlay:selectRowAtPosition(mx, my)
    local s       = self.scale
    local panelW  = self:getPanelW()
    local rowH    = HUDOverlay.ROW_H * s
    local headerH = HUDOverlay.HEADER_H * s
    local numRows = math.min(#self.displayRows, HUDOverlay.MAX_FIELDS)
    local panelH  = self:calcPanelHeight(numRows)
    local px      = self.panelX
    local py      = self.panelY

    for i = 1, numRows do
        local rowY = py + panelH - headerH - (i * rowH)
        if mx >= px and mx <= px + panelW
        and my >= rowY and my <= rowY + rowH then
            local newId = self.displayRows[i].fieldId
            if self.selectedFieldId == newId then
                self.selectedFieldId = nil
                self.forecastCache   = nil
            else
                self.selectedFieldId = newId
                self.forecastDirty   = true
            end
            return true
        end
    end
    return false
end

-- ============================================================
-- CLICK DETECTION (stub : row selection moved to onMouseEvent LMB path)
-- Row clicks are now handled inside onMouseEvent: LMB-up in edit mode
-- without a drag/resize counts as a row selection click.
-- ============================================================
function HUDOverlay:detectRowClick()
    -- No-op: handled by onMouseEvent button==1 isUp logic.
end

-- ============================================================
-- SCROLLING
-- ============================================================
function HUDOverlay:scroll(delta)
    if #self.displayRows == 0 and self.totalValidFields == 0 then return end

    -- Use the count cached by rebuildDisplayRows() : avoids a redundant full
    -- re-enumeration and guarantees both paths use identical field-counting logic.
    local totalFields = self.totalValidFields

    if totalFields <= self.maxVisibleFields then return end

    -- Apply scroll delta (negative delta = scroll up, positive = scroll down)
    self.scrollOffset = self.scrollOffset - delta

    -- Clamp scroll offset
    local maxOffset = math.max(0, totalFields - self.maxVisibleFields)
    self.scrollOffset = math.max(0, math.min(maxOffset, self.scrollOffset))

    -- Rebuild display rows to show the new visible slice, and mark forecast dirty
    self.forecastDirty = true
    self:rebuildDisplayRows()
end

-- ============================================================
-- MOUSE EVENT : edit toggle, drag, resize, scroll, row selection
-- Called from main.lua addModEventListener mouseEvent handler.
-- FS25 button numbers: 1=left, 2=middle, 3=right, 4=wheel up, 5=wheel down.
--
-- Interaction model (NPCFavor pattern):
--   RMB on HUD          to toggle edit mode on/off
--   In edit mode, LMB   to drag body, corner-resize, OR row select (click without drag)
--   Scroll wheel        to always works over HUD (no edit mode required)
--
-- With setShowMouseCursor(true) active during edit mode, FS25 fires
-- mouseEvent on every mouse MOVEMENT as well as clicks, enabling true
-- continuous drag (NPCFavor pattern).
-- ============================================================
function HUDOverlay:onMouseEvent(posX, posY, isDown, isUp, button)
    if not self.isVisible then return end

    -- ── Mouse wheel: scroll field list (always, no edit mode or cursor needed) ──
    -- NOTE: posX/posY from wheel events are unreliable when the cursor is hidden
    -- (no-edit-mode). We intentionally skip isPointerOverHUD here : if the HUD is
    -- visible and the player scrolls, we scroll. Simple and reliable.
    if button == 4 then
        self:scroll(-1)
        return
    elseif button == 5 then
        self:scroll(1)
        return
    end

    -- ── RMB ──────────────────────────────────────────────────────────────────
    -- On foot: RMB on HUD enters edit mode (and selects the clicked row).
    -- In vehicle: RMB is captured by the vehicle camera, so we only allow it
    --   to EXIT edit mode (cursor is visible when in edit mode, suppressing
    --   the vehicle camera, so this is safe). Entering edit mode in a vehicle
    --   must be done via the CS_EDIT_HUD keybind (player-assigned; no default ships).
    if isDown and button == 3 then
        if self:isPointerOverHUD(posX, posY) then
            if self.editMode then
                self:exitEditMode()
            elseif not self:isPlayerInVehicle() then
                self:selectRowAtPosition(posX, posY)
                self:enterEditMode()
            end
        end
        return
    end

    -- ── LMB without edit mode: row selection while in a vehicle ──────────────
    -- Allows the player to select a field for the forecast panel without
    -- needing to enter full edit mode (which requires the CS_EDIT_HUD key in a vehicle).
    if isDown and button == 1 and not self.editMode then
        if self:isPlayerInVehicle() and self:isPointerOverHUD(posX, posY) then
            self.lmbDownOnHUD = true
        end
        return
    end
    if isUp and button == 1 and not self.editMode then
        if self.lmbDownOnHUD and self:isPlayerInVehicle() then
            self:selectRowAtPosition(posX, posY)
        end
        self.lmbDownOnHUD = false
        return
    end

    -- Everything below is edit-mode only
    if not self.editMode then return end

    -- ── LMB down: start corner-resize, body-drag, or mark intent for row-select ──
    -- No early return after drag-start so the movement block runs immediately
    -- on the same event (NPCFavor pattern : zero 1-frame lag).
    if isDown and button == 1 then
        local corner = self:hitTestCorner(posX, posY)
        if corner then
            self.resizing         = true
            self.dragging         = false
            self.lmbDownOnHUD     = false  -- corner resize, not a row-click candidate
            self.resizeStartX     = posX
            self.resizeStartY     = posY
            self.resizeStartScale = self.scale
            csLog("HUD resize started : corner=" .. corner)
            -- Fall through so resize block below runs immediately
        elseif select(1, self:hitTestEdge(posX, posY)) ~= nil then
            -- Left/right edge: width-only drag (NPCFavor/Workplace pattern).
            local pane, edge = self:hitTestEdge(posX, posY)
            self.edgeTarget         = pane
            self.edgeDragging       = edge
            self.dragging           = false
            self.resizing           = false
            self.lmbDownOnHUD       = false
            self.edgeDragStartX     = posX
            self.edgeDragStartWidth = ((pane == "forecast") and self.forecastWidthMult or self.widthMult) or 1.0
            if pane == "forecast" and self.forecastX == nil then
                -- Undock first so the pane widens in place instead of the dock
                -- point sliding with the fields pane mid-drag.
                local fx, fy = self:getForecastRect()
                self.forecastX, self.forecastY = fx, fy
            end
            csLog("HUD width drag started : " .. pane .. "/" .. edge)
        elseif self:isPointerOverPanel(posX, posY) then
            self.dragging    = true
            self.dragTarget  = "panel"
            self.resizing    = false
            self.lmbDownOnHUD = true   -- may become a row-select if released without moving
            self.dragOffsetX = posX - self.panelX
            self.dragOffsetY = posY - self.panelY
            -- Where the press began, so a release in place can count as a row click (#234)
            self.pressX, self.pressY           = posX, posY
            self.pressPanelX, self.pressPanelY = self.panelX, self.panelY
            self.pressMoved                    = false
            csLog(string.format("HUD drag started : pos=%.3f,%.3f", self.panelX, self.panelY))
            -- Fall through so drag block below runs immediately
        elseif self:isPointerOverForecast(posX, posY) then
            -- The forecast strip is its own drag target. On first grab, a docked
            -- strip latches its current docked position as absolute, then moves
            -- independently of the fields pane from here on.
            local fx, fy = self:getForecastRect()
            self.forecastX   = fx
            self.forecastY   = fy
            self.dragging    = true
            self.dragTarget  = "forecast"
            self.resizing    = false
            self.lmbDownOnHUD = false  -- forecast is not a row-click candidate
            self.dragOffsetX = posX - self.forecastX
            self.dragOffsetY = posY - self.forecastY
            csLog(string.format("Forecast drag started : pos=%.3f,%.3f", fx, fy))
            -- Fall through so drag block below runs immediately
        end
    end

    -- ── LMB up: end drag/resize OR fire row selection if it was a clean click ──
    if isUp and button == 1 then
        local wasDragging  = self.dragging
        local wasResizing  = self.resizing
        local wasEdge      = self.edgeDragging ~= nil
        local clickIntent  = self.lmbDownOnHUD
        -- The fields-pane drag starts on the press, so the press alone already counts
        -- as dragging. A release that never left CLICK_SLOP of the press is a click.
        local inPlace      = self.dragTarget == "panel" and self.pressX ~= nil
            and not self.pressMoved
            and math.abs(posX - self.pressX) <= HUDOverlay.CLICK_SLOP
            and math.abs(posY - self.pressY) <= HUDOverlay.CLICK_SLOP
        local pressPanelX, pressPanelY = self.pressPanelX, self.pressPanelY

        self.dragging     = false
        self.dragTarget   = nil
        self.resizing     = false
        self.edgeDragging = nil
        self.edgeTarget   = nil
        self.lmbDownOnHUD = false
        self.pressX, self.pressY, self.pressMoved = nil, nil, false
        self.pressPanelX, self.pressPanelY        = nil, nil

        if wasDragging and clickIntent and inPlace then
            -- Row click (#234): put the pane back exactly where the press found it
            -- (the press itself ran the drag block), then select the row under it.
            self.panelX, self.panelY = pressPanelX, pressPanelY
            self:selectRowAtPosition(posX, posY)
        elseif wasDragging or wasResizing or wasEdge then
            self:clampPosition()
            self:persistLayout()
            csLog(string.format("HUD repositioned to %.3f,%.3f scale=%.2f forecast=%s,%s",
                self.panelX, self.panelY, self.scale,
                self.forecastX and string.format("%.3f", self.forecastX) or "docked",
                self.forecastY and string.format("%.3f", self.forecastY) or "docked"))
        elseif clickIntent then
            -- LMB pressed-and-released on HUD body without moving to row select
            self:selectRowAtPosition(posX, posY)
        end
        return
    end

    -- ── Mouse movement: continuous drag / resize ──────────
    -- Fires every frame while cursor is unlocked.
    -- Also runs on the isDown event (no early return above) for immediate response.
    if self.dragging then
        local s = self.scale
        if self.pressX ~= nil and not self.pressMoved
        and (math.abs(posX - self.pressX) > HUDOverlay.CLICK_SLOP
          or math.abs(posY - self.pressY) > HUDOverlay.CLICK_SLOP) then
            self.pressMoved = true   -- left the click slop once: a drag from here on
        end
        if self.dragTarget == "forecast" then
            local fw = self:getForecastW()
            local fh = HUDOverlay.FORECAST_H * s
            self.forecastX = math.max(0.01, math.min(1.0 - fw - 0.01, posX - self.dragOffsetX))
            self.forecastY = math.max(0.01, math.min(1.0 - fh - 0.01, posY - self.dragOffsetY))
        else
            local panelW = self:getPanelW()
            local panelH = self:calcPanelHeight(math.max(1, math.min(#self.displayRows, HUDOverlay.MAX_FIELDS)))
            self.panelX  = math.max(0.01, math.min(1.0 - panelW - 0.01, posX - self.dragOffsetX))
            self.panelY  = math.max(panelH + 0.01, math.min(0.99, posY - self.dragOffsetY))
        end
    end

    if self.resizing then
        local px, py, pw, ph = self:getHUDRect()
        local cx = px + pw * 0.5
        local cy = py + ph * 0.5
        local startDist = math.sqrt((self.resizeStartX - cx)^2 + (self.resizeStartY - cy)^2)
        local currDist  = math.sqrt((posX - cx)^2 + (posY - cy)^2)
        local delta     = (currDist - startDist) * 2.5
        self.scale = math.max(HUDOverlay.MIN_SCALE, math.min(HUDOverlay.MAX_SCALE, self.resizeStartScale + delta))
        self:clampPosition()
    end

    -- Edge width drag (NPCFavor/Workplace pattern): dx scaled by EDGE_SENS,
    -- left edge inverted so pulling outward always widens.
    if self.edgeDragging then
        local dx = posX - self.edgeDragStartX
        if self.edgeDragging == "left" then dx = -dx end
        local newMult = self.edgeDragStartWidth + dx * HUDOverlay.EDGE_SENS
        newMult = math.max(HUDOverlay.MIN_WIDTH_MULT, math.min(HUDOverlay.MAX_WIDTH_MULT, newMult))
        if self.edgeTarget == "forecast" then
            self.forecastWidthMult = newMult
        else
            self.widthMult = newMult
        end
        self:clampPosition()
    end

    -- Hover detection for corner handles (movement events only)
    if not self.dragging and not self.resizing and self.edgeDragging == nil then
        self.hoverCorner = self:hitTestCorner(posX, posY)
    end
end

-- ============================================================
-- REBUILD FORECAST
-- Requests a 5-day moisture projection from WeatherIntegration
-- for the currently selected field.
-- ============================================================
function HUDOverlay:rebuildForecast()
    if self.selectedFieldId == nil then
        self.forecastCache = nil
        return
    end
    if self.manager == nil or self.manager.weatherIntegration == nil then return end

    -- Request FORECAST_COLS-1 projected days: the first display column is "Now"
    -- (current moisture from soilSystem), so we only need 4 future projections
    -- to fill the remaining 4 columns.
    local projections = self.manager.weatherIntegration:getMoistureForecast(
        self.selectedFieldId, HUDOverlay.FORECAST_COLS - 1)

    -- All forecasts are approximate (no FS25 forecast API exists : Issue #69).
    -- Query WeatherIntegration for the flag so HUD can show visual indicator.
    local isApprox = true
    if self.manager.weatherIntegration ~= nil
    and type(self.manager.weatherIntegration.isForecastApproximate) == "function" then
        isApprox = self.manager.weatherIntegration:isForecastApproximate()
    end

    self.forecastCache = {
        fieldId       = self.selectedFieldId,
        projections   = projections,
        isApproximate = isApprox,
    }
    self:refreshRootZoneText()
end

-- ============================================================
-- CALC PANEL HEIGHT (pure function, used in update + draw)
-- ============================================================
function HUDOverlay:calcPanelHeight(numRows)
    local s = self.scale
    return HUDOverlay.HEADER_H * s
        + (numRows * HUDOverlay.ROW_H * s)
        + HUDOverlay.PADDING * 2 * s
        + HUDOverlay.FOOTER_H * s
end

-- ============================================================
-- DRAW  (called every frame by CropStressManager:draw())
-- ============================================================
function HUDOverlay:draw()
    if not self.isInitialized or not self.isVisible then return end
    if g_currentMission == nil then return end
    if g_gui ~= nil and g_gui:getIsGuiVisible() then return end
    if self.fillOverlay == nil then return end

    local s        = self.scale
    local panelW   = self:getPanelW()
    local rowH     = HUDOverlay.ROW_H * s
    local headerH  = HUDOverlay.HEADER_H * s
    local pad      = HUDOverlay.PADDING * s
    local numRows  = math.min(#self.displayRows, HUDOverlay.MAX_FIELDS)
    local showEmpty = (numRows == 0)
    local panelH   = self:calcPanelHeight(showEmpty and 1 or numRows)
    local px       = self.panelX
    local py       = self.panelY

    -- ── Debug: log vehicle detection state once every 5s (only when debug mode on) ──
    if self.manager ~= nil and self.manager.debugMode then
        self._vehicleDebugTimer = (self._vehicleDebugTimer or 0) + 0.016
        if self._vehicleDebugTimer >= 5.0 then
            self._vehicleDebugTimer = 0
            local mission = g_currentMission
            local ctv = mission and mission.controlledVehicle
            local ctxName = "?"
            if g_inputBinding ~= nil then
                local ok, ctx = pcall(function()
                    if type(g_inputBinding.getContextName) == "function" then return g_inputBinding:getContextName() end
                    return g_inputBinding.currentContextName or g_inputBinding.contextName
                end)
                if ok and ctx ~= nil then ctxName = tostring(ctx) end
            end
            csLog(string.format(
                "VehicleDetect: controlledVehicle=%s g_localPlayer=%s inputCtx=%s inVehicle=%s",
                tostring(ctv ~= nil), tostring(g_localPlayer ~= nil), ctxName,
                tostring(self:isPlayerInVehicle())
            ))
        end
    end

    -- Wizard 2026-08-21: the forecast strip is its OWN pane now. Factory dock is
    -- still the panel's right edge (bottom-aligned), but once dragged in edit mode
    -- it keeps an absolute home (forecastX/Y, persisted separately). In edit mode
    -- it paints even with no field selected, as a placeholder, so it can be placed.
    if self:isForecastShown() then
        local fx, fy, fw, fh = self:getForecastRect()
        self:drawForecastStrip(fx, fy)
        if self.editMode then
            local pulse = self:editPulse()
            local bw = 0.002
            local ec = HUDOverlay.COLOR_EDIT_BORDER
            setOverlayColor(self.fillOverlay, ec[1], ec[2], ec[3], 0.4 + 0.4 * pulse)
            renderOverlay(self.fillOverlay, fx,           fy + fh - bw, fw, bw)
            renderOverlay(self.fillOverlay, fx,           fy,           fw, bw)
            renderOverlay(self.fillOverlay, fx,           fy,           bw, fh)
            renderOverlay(self.fillOverlay, fx + fw - bw, fy,           bw, fh)

            -- Edge width handles for the forecast pane (same chrome as the
            -- fields pane, so both panes read as one edit vocabulary).
            local ehW    = 0.004
            local inset  = fh * 0.15
            local ehY    = fy + inset
            local ehH    = fh - inset * 2
            local active = {ec[1], math.min(1, ec[2] + 0.20), math.min(1, ec[3] + 0.25), 0.90}
            local idle   = {ec[1], ec[2], ec[3], 0.65}
            local onFc   = (self.edgeTarget == "forecast")
            setOverlayColor(self.fillOverlay, unpack((onFc and self.edgeDragging == "left") and active or idle))
            renderOverlay(self.fillOverlay, fx - ehW / 2, ehY, ehW, ehH)
            setOverlayColor(self.fillOverlay, unpack((onFc and self.edgeDragging == "right") and active or idle))
            renderOverlay(self.fillOverlay, fx + fw - ehW / 2, ehY, ehW, ehH)
        end
    end

    local renderer = getHUDRenderer()
    local renderedNativePanel = renderer ~= nil and type(renderer.renderPanel) == "function"
        and renderer:renderPanel(px, py, panelW, panelH, HUDOverlay.COLOR_BG[4])

    if not renderedNativePanel then
        -- Drop shadow
        local shadowOff = 0.002 * s
        setOverlayColor(self.fillOverlay, 0, 0, 0, 0.35)
        renderOverlay(self.fillOverlay, px + shadowOff, py - shadowOff, panelW, panelH)

        -- Background panel
        setOverlayColor(self.fillOverlay, unpack(HUDOverlay.COLOR_BG))
        renderOverlay(self.fillOverlay, px, py, panelW, panelH)

        -- Permanent subtle border
        local bwN = 0.001
        setOverlayColor(self.fillOverlay, 0.30, 0.40, 0.55, 0.50)
        renderOverlay(self.fillOverlay, px,             py + panelH - bwN, panelW, bwN)
        renderOverlay(self.fillOverlay, px,             py,                panelW, bwN)
        renderOverlay(self.fillOverlay, px,             py,                bwN, panelH)
        renderOverlay(self.fillOverlay, px + panelW - bwN, py,            bwN, panelH)

        -- Header bar
        setOverlayColor(self.fillOverlay, unpack(HUDOverlay.COLOR_HEADER_BG))
        renderOverlay(self.fillOverlay, px, py + panelH - headerH, panelW, headerH)
    end

    -- Header text + key hint
    setTextColor(unpack(HUDOverlay.COLOR_HEADER_TEXT))
    setTextBold(true)
    renderText(px + pad, py + panelH - headerH + pad, HUDOverlay.HEADER_TEXT_SIZE * s,
        (g_i18n ~= nil and g_i18n:getText("cs_hud_title")) or "CROP MOISTURE")
    -- BUILD 05:40 (PB-H02): the hardcoded "[M]" key glyph is GONE. It claimed a
    -- binding this action does not ship (Rule 1: no defaults, player assigns), so it
    -- lied to everyone except a player who happened to bind M. Omitting the glyph is
    -- the honest state; the Controls row is the binding's one source of truth.
    setTextBold(false)

    -- Edit mode: pulsing border + corner resize handles.
    -- BUILD 05:40 (PB-H01, George TASK 05:22): border and handles draw from
    -- COLOR_EDIT_BORDER - the orange this file itself declares as "edit mode
    -- indicator" (:77) - instead of the hardcoded cyan/blue family that ignored it.
    -- The pulse Brian scored PASS is kept; only the colour was the defect. Handles
    -- derive from the same constant: idle at reduced alpha, hover lifted toward
    -- white so the hovered corner still reads brighter, never a different hue.
    if self.editMode then
        local pulse = self:editPulse()
        local bw = 0.002
        local ec = HUDOverlay.COLOR_EDIT_BORDER
        setOverlayColor(self.fillOverlay, ec[1], ec[2], ec[3], 0.4 + 0.4 * pulse)
        renderOverlay(self.fillOverlay, px,             py + panelH - bw, panelW, bw)
        renderOverlay(self.fillOverlay, px,             py,               panelW, bw)
        renderOverlay(self.fillOverlay, px,             py,               bw, panelH)
        renderOverlay(self.fillOverlay, px + panelW - bw, py,            bw, panelH)

        local handles = self:getResizeHandleRects()
        for key, rect in pairs(handles) do
            local hc = (self.hoverCorner == key)
                and {ec[1], math.min(1, ec[2] + 0.20), math.min(1, ec[3] + 0.25), 0.90}
                or  {ec[1], ec[2], ec[3], 0.65}
            setOverlayColor(self.fillOverlay, unpack(hc))
            renderOverlay(self.fillOverlay, rect.x, rect.y, rect.w, rect.h)
        end

        -- Left/right edge width handles (Workplace chrome shape, orange family):
        -- inset vertical bars, lifted while their edge is being dragged.
        local ehW    = 0.004
        local inset  = panelH * 0.15
        local ehY    = py + inset
        local ehH    = panelH - inset * 2
        local active = {ec[1], math.min(1, ec[2] + 0.20), math.min(1, ec[3] + 0.25), 0.90}
        local idle   = {ec[1], ec[2], ec[3], 0.65}
        local onPanel = (self.edgeTarget == "panel")
        setOverlayColor(self.fillOverlay, unpack((onPanel and self.edgeDragging == "left") and active or idle))
        renderOverlay(self.fillOverlay, px - ehW / 2, ehY, ehW, ehH)
        setOverlayColor(self.fillOverlay, unpack((onPanel and self.edgeDragging == "right") and active or idle))
        renderOverlay(self.fillOverlay, px + panelW - ehW / 2, ehY, ehW, ehH)
    end

    -- Part C: snow water and frozen ground, on a strip above the panel (also
    -- with no field rows: it is the map's state).
    local winterLines = self.manager ~= nil and type(self.manager.getWinterStatusLines) == "function"
        and self.manager:getWinterStatusLines() or nil
    if winterLines ~= nil then
        local th = HUDOverlay.TEXT_SIZE * s
        local lineH = th + pad * 0.5
        setOverlayColor(self.fillOverlay, 0, 0, 0, 0.6)
        renderOverlay(self.fillOverlay, px, py + panelH, panelW, #winterLines * lineH + pad * 0.5)
        setTextColor(unpack(HUDOverlay.COLOR_HEADER_TEXT))
        for i, line in ipairs(winterLines) do
            renderText(px + pad, py + panelH + pad * 0.6 + (#winterLines - i) * lineH, th, line)
        end
    end

    -- Empty state
    if showEmpty then
        setTextColor(unpack(HUDOverlay.COLOR_DIM_TEXT))
        -- In the one row slot, above the footer band.
        renderText(px + pad, py + pad + HUDOverlay.FOOTER_H * s + (rowH - HUDOverlay.TEXT_SIZE * s) * 0.5,
            HUDOverlay.TEXT_SIZE * s,
            (g_i18n ~= nil and g_i18n:getText("cs_hud_no_crop")) or "No field data")
        setTextAlignment(RenderText.ALIGN_LEFT)
        setTextColor(1, 1, 1, 1)
        return
    end

    -- Field rows
    for i = 1, numRows do
        local row  = self.displayRows[i]
        local rowY = py + panelH - headerH - (i * rowH)

        if row.fieldId == self.selectedFieldId then
            setOverlayColor(self.fillOverlay, unpack(HUDOverlay.COLOR_ROW_HOVER))
            renderOverlay(self.fillOverlay, px, rowY, panelW, rowH)
            setOverlayColor(self.fillOverlay, unpack(HUDOverlay.COLOR_SELECTED_BDR))
            renderOverlay(self.fillOverlay, px, rowY, HUDOverlay.SELECTED_BORDER_W * s, rowH)
        end

        self:drawFieldRow(row, px, rowY, s)
    end

    -- Footer hint.
    -- BUILD 05:40 (PB-H02): the "Shift+H" strings are GONE - that chord was a stale
    -- fiction from before Rule 1 stripped the defaults, so the footer lied the moment
    -- it painted. Mouse affordances (LMB/RMB/corners) are real hardware truths and
    -- stay; the rebindable action is named by its Controls label ("Edit/Move"), never
    -- by an invented glyph. The edit-hint text colour joins the orange family so the
    -- edit state reads as one vocabulary.
    if self.editMode then
        local ec = HUDOverlay.COLOR_EDIT_BORDER
        setTextColor(ec[1], math.min(1, ec[2] + 0.20), math.min(1, ec[3] + 0.30), 0.85)
        local editHint = self:isPlayerInVehicle()
            and "LMB drag  |  Corners scale  |  Edges width  |  Edit/Move key to exit"
            or  "LMB drag/select  |  Corners scale  |  Edges width  |  RMB to exit"
        renderText(px + pad, py + pad, HUDOverlay.TEXT_SIZE * s * 0.85, editHint)
    elseif self.selectedFieldId == nil then
        setTextColor(unpack(HUDOverlay.COLOR_DIM_TEXT))
        -- One translated hint in both contexts. The cab used to carry its own English-only
        -- line, which never showed while isPlayerInVehicle missed a seated player (#234).
        local hintText = (g_i18n ~= nil and g_i18n:getText("cs_hud_click_forecast")) or "RMB = select row / edit mode"
        renderText(px + pad, py + pad, 0.010 * s, hintText)
    elseif self.rootZoneText ~= nil then
        -- SCS-274: the footer line of the selected field (the row above shows its
        -- top layer in percent).
        setTextColor(unpack(HUDOverlay.COLOR_DIM_TEXT))
        renderText(px + pad, py + pad, 0.010 * s, self.rootZoneText)
    end

    -- Scroll indicator (show when there are more fields than visible)
    self:drawScrollIndicator(px, py, s)

    setTextAlignment(RenderText.ALIGN_LEFT)
    setTextColor(1, 1, 1, 1)
end

-- ============================================================
-- DRAW FIELD ROW
-- ============================================================
function HUDOverlay:drawFieldRow(row, px, rowY, s)
    s = s or self.scale
    -- RSF-F245 item 6: a row with no current moisture draws no bar, no percent and
    -- no severity colour; its label still shows.
    local hasMoisture = type(row.moisture) == "number"
    local moisture = row.moisture
    local stress   = row.stress   or 0
    local barW     = HUDOverlay.BAR_W * s
    local barH     = HUDOverlay.BAR_H * s
    local pad      = HUDOverlay.PADDING * s
    local panelW   = self:getPanelW()
    local rowH     = HUDOverlay.ROW_H * s

    local cropLabel = row.cropName or "?"
    local stageStr  = row.growthStage and (" S" .. tostring(row.growthStage)) or ""
    local label     = string.format("F%d · %s%s", row.fieldId, cropLabel, stageStr)
    -- The label fits the gap between its start and the bar, so a long crop name
    -- never runs under the bar, and widening the pane with an edge drag shows more.
    -- It is measured and cut the way the base game HUD cuts a text
    -- (Utils.limitTextToWidth, dataS utils/Utils.lua: by character with
    -- getTextWidth, ending in "..."). The old cut guessed a byte count from the
    -- text height, which was too short and could split the 2-byte middle dot.
    -- The stress " !" is kept out of the cut, and its width is reserved, so it
    -- always shows.
    local textSize    = HUDOverlay.TEXT_SIZE * s
    local labelStartX = px + pad + HUDOverlay.SELECTED_BORDER_W * s
    local labelEndX   = px + panelW - pad - HUDOverlay.SCROLL_GUTTER_W * s
                        - HUDOverlay.PCT_W * s - barW
    -- the "!" reads the loss (stress x cap), so the Max Yield Loss
    -- setting does not move it: above 4.5 % of the yield (stress 0.15 at cap 0.30).
    local sm = self.manager ~= nil and self.manager.stressModifier or nil
    local cap = (sm ~= nil and sm.getMaxYieldLoss ~= nil) and sm:getMaxYieldLoss() or CropStressModifier.MAX_YIELD_LOSS
    local stressStr = (row.inStressWindow and stress * cap > CropStressModifier.LOSS_HUD_MARK) and " !" or ""
    local labelW = labelEndX - labelStartX - getTextWidth(textSize, stressStr)
    label = Utils.limitTextToWidth(label, textSize, math.max(0, labelW), false, "...")

    setTextColor(unpack(HUDOverlay.COLOR_TEXT))
    renderText(labelStartX, rowY + pad, textSize, label .. stressStr)

    -- Right-side columns, all INSIDE the panel: bar | pct | scroll gutter | pad.
    -- The pct text used to start at panelW - pad and painted past the panel's
    -- right edge (over the docked forecast strip); the gutter keeps the blue
    -- scroll indicator off the pct/bar column.
    local gutW = HUDOverlay.SCROLL_GUTTER_W * s
    local pctW = HUDOverlay.PCT_W * s
    local barX = px + panelW - pad - gutW - pctW - barW
    local barY = rowY + (rowH - barH) * 0.5
    if hasMoisture then
        local renderer = getHUDRenderer()
        local moistureColor = self:getRowMoistureColor(moisture, row.stressingNow)
        local renderedNativeBar = renderer ~= nil and type(renderer.renderProgressBar) == "function"
            and renderer:renderProgressBar(barX, barY, barW, barH, moisture, moistureColor)
        if not renderedNativeBar then
            setOverlayColor(self.fillOverlay, unpack(HUDOverlay.COLOR_BAR_BG))
            renderOverlay(self.fillOverlay, barX, barY, barW, barH)

            setOverlayColor(self.fillOverlay, unpack(moistureColor))
            renderOverlay(self.fillOverlay, barX, barY, barW * moisture, barH)
        end

        setTextColor(unpack(HUDOverlay.COLOR_TEXT))
        renderText(barX + barW + pad * 0.5, rowY + pad, HUDOverlay.TEXT_SIZE * s * 0.90,
            string.format("%d%%", math.floor(moisture * 100 + 0.5)))
    end

    -- SoilFertilizer enrichment: render a compact pressure/needs strip
    -- below the moisture bar when SF data is available for this field.
    -- Indicators: W=weed pressure, P=pest pressure, D=disease pressure, F=needs fertilizer
    -- Each is only shown when the value is above a meaningful threshold (15%).
    -- [MAINTENANCE row 262] Soil's pressures run 0 to 100 (SoilNetworkSyncBridge.lua:74), so the
    -- threshold is 15 on that scale; 0.15 lit every field with any pressure at all.
    -- Soil's on/off switches gate each letter as they gate Soil's own HUD rows (SoilHUD.lua:433-444):
    -- a switched-off system keeps its last pressure (Soil stops growing and reducing it), so W, P
    -- and D show only while that system is on, and a field whose sim Soil has disabled shows none.
    if row.sfInfo ~= nil and not row.sfInfo.simDisabled then
        local sf      = row.sfInfo
        local on      = row.sfSettings or {}
        local icons   = {}
        if on.weedPressure and (sf.weedPressure or 0) > 15 then table.insert(icons, "W") end
        if on.pestPressure and (sf.pestPressure or 0) > 15 then table.insert(icons, "P") end
        -- [MAINTENANCE row 263] D reads Soil's gated value, nil until the field is scouted
        -- (SoilFertilitySystem:getFieldInfo's shownDiseasePressure), as Soil's own HUD does: an
        -- unscouted infection counts as 0 and never leaks (the per-consumer reveal gate).
        if on.diseasePressure and (sf.shownDiseasePressure or 0) > 15 then table.insert(icons, "D") end
        if sf.needsFertilization           then table.insert(icons, "F") end
        if #icons > 0 then
            -- Dim orange tint so it's visible but subordinate to moisture bar
            setTextColor(0.90, 0.60, 0.20, 0.85)
            local sfLabel = table.concat(icons, " ")
            renderText(px + pad + HUDOverlay.SELECTED_BORDER_W * s,
                rowY + rowH - HUDOverlay.TEXT_SIZE * s * 1.1,
                HUDOverlay.TEXT_SIZE * s * 0.80, sfLabel)
        end
    end
end

-- ============================================================
-- DRAW FORECAST STRIP
-- Renders a 5-column bar-chart below the main panel.
--
-- Explicit section layout (bottom to top), all relative to strip py:
--   py + 0                                      bottom edge
--   py + PADDING                                pct % text baseline
--   py + PADDING + FORECAST_ROW_H               bar area bottom
--   py + PADDING + FORECAST_ROW_H + BAR_AREA    bar area top
--   py + PADDING + FORECAST_ROW_H + BAR_AREA + PADDING  day labels
--   py + FORECAST_H - FORECAST_HEADER_H + PADDING       header text
--   py + FORECAST_H                             top edge
-- ============================================================
function HUDOverlay:drawForecastStrip(px, py)
    -- Wizard 2026-08-21: with no selected field the strip still paints as an
    -- empty placeholder in edit mode, so the pane can be found and placed.
    if self.forecastCache == nil and not self.editMode then return end

    local s           = self.scale
    local cache       = self.forecastCache
    local projections = cache ~= nil and cache.projections or nil
    local fieldId     = cache ~= nil and cache.fieldId or nil
    -- Declared before ANY use. The old code read isApprox in the header suffix
    -- a dozen lines before its local declaration, so the "~" approximation
    -- marker on the header could never render (nil at that point).
    local isApprox    = cache == nil or cache.isApproximate ~= false  -- default true
    local fH          = HUDOverlay.FORECAST_H * s
    local pad         = HUDOverlay.PADDING * s
    -- BUILD 15:47: the strip has its own width now; it no longer borrows PANEL_W.
    local panelW      = self:getForecastW()
    local textSz      = HUDOverlay.FORECAST_TEXT_SZ * s

    local renderer = getHUDRenderer()
    local renderedNativePanel = renderer ~= nil and type(renderer.renderPanel) == "function"
        and renderer:renderPanel(px, py, panelW, fH, HUDOverlay.COLOR_FORECAST_BG[4])

    if not renderedNativePanel then
        -- Drop shadow
        local shadowOff = 0.002 * s
        setOverlayColor(self.fillOverlay, 0, 0, 0, 0.30)
        renderOverlay(self.fillOverlay, px + shadowOff, py - shadowOff, panelW, fH)

        -- Background
        setOverlayColor(self.fillOverlay, unpack(HUDOverlay.COLOR_FORECAST_BG))
        renderOverlay(self.fillOverlay, px, py, panelW, fH)

        -- Subtle border
        local bwN = 0.001
        setOverlayColor(self.fillOverlay, 0.25, 0.35, 0.50, 0.45)
        renderOverlay(self.fillOverlay, px,             py + fH - bwN, panelW, bwN)
        renderOverlay(self.fillOverlay, px,             py,            panelW, bwN)
        renderOverlay(self.fillOverlay, px,             py,            bwN, fH)
        renderOverlay(self.fillOverlay, px + panelW - bwN, py,        bwN, fH)
    end

    -- Header text (top section, clearly separated from column labels)
    -- ~ suffix indicates all projected values are approximations (no FS25 forecast API)
    setTextColor(unpack(HUDOverlay.COLOR_HEADER_TEXT))
    setTextBold(true)
    local forecastLabel = (g_i18n ~= nil and g_i18n:getText("cs_hud_forecast")) or "5-Day Forecast"
    if isApprox then forecastLabel = forecastLabel .. " ~" end
    renderText(px + pad, py + fH - HUDOverlay.FORECAST_HEADER_H * s + pad, textSz,
        fieldId ~= nil and string.format("%s : F%d", forecastLabel, fieldId)
                       or  string.format("%s : click a row", forecastLabel))
    setTextBold(false)

    -- Placeholder mode (edit, no selected field): frame + header only.
    if cache == nil then
        setTextAlignment(RenderText.ALIGN_LEFT)
        setTextColor(1, 1, 1, 1)
        return
    end

    -- Explicit section anchors (bottom to top): pct | bars | labels | header
    local pctBaseY = py + pad
    local barBaseY = pctBaseY + HUDOverlay.FORECAST_ROW_H * s
    local barAreaH = HUDOverlay.FORECAST_BAR_AREA * s
    local labelY   = barBaseY + barAreaH + pad

    local colLabels  = {"Now", "D+1", "D+2", "D+3", "D+4"}
    -- RSF-F245 item 6: a field with no current moisture draws no column at all; "Now"
    -- and its projections are not defaulted.
    local currentMoisture = nil
    if self.manager ~= nil and self.manager.soilSystem ~= nil then
        currentMoisture = self.manager:getMoisture(fieldId)
    end
    local proj = projections or {}
    local displayVals = {}
    if type(currentMoisture) == "number" and projections == nil then
        -- SCS-274: no projection (a pure client, where the forecast runs on the
        -- server only): "Now" alone, never the current value drawn as a forecast.
        displayVals = { currentMoisture }
    elseif type(currentMoisture) == "number" then
        displayVals = {
            currentMoisture,
            proj[1] or currentMoisture,
            proj[2] or currentMoisture,
            proj[3] or currentMoisture,
            proj[4] or currentMoisture,
        }
    end
    local colGap    = (panelW - pad * 2) / HUDOverlay.FORECAST_COLS
    local colStartX = px + pad

    for i = 1, HUDOverlay.FORECAST_COLS do
        local val = displayVals[i]
        if type(val) == "number" then
            local cx  = colStartX + (i - 1) * colGap + pad
            -- Bar width derives from the column gap (not the fixed FORECAST_COL_W)
            -- so an edge-drag widening of the pane stretches the bars with it.
            local bw  = math.max(0.004, colGap - pad)

            -- Day label: "Now" uses normal color; projected days (i>1) use a dimmer
            -- tone when forecast is approximate, signalling reduced certainty.
            local isProjected = (i > 1) and isApprox
            if isProjected then
                setTextColor(0.55, 0.65, 0.75, 0.80)    -- desaturated blue-grey
            else
                setTextColor(unpack(HUDOverlay.COLOR_DIM_TEXT))
            end
            renderText(cx, labelY, textSz, colLabels[i] or "?")

            setOverlayColor(self.fillOverlay, unpack(HUDOverlay.COLOR_BAR_BG))
            renderOverlay(self.fillOverlay, cx, barBaseY, bw, barAreaH)

            setOverlayColor(self.fillOverlay, unpack(self:getMoistureColor(val)))
            renderOverlay(self.fillOverlay, cx, barBaseY, bw, barAreaH * val)

            -- Percentage text: prefix "~" on projected columns to signal approximation.
            setTextColor(unpack(HUDOverlay.COLOR_TEXT))
            local pctStr = isProjected
                and string.format("~%d%%", math.floor(val * 100 + 0.5))
                or  string.format("%d%%",  math.floor(val * 100 + 0.5))
            renderText(cx, pctBaseY, textSz, pctStr)
        end
    end
end

-- ============================================================
-- MOISTURE COLOR
-- ============================================================
function HUDOverlay:getMoistureColor(moisture)
    -- The soil bands, the same numbers as CropConsultant's WARNING and CRITICAL alert bands.
    -- A field row also follows the crop (getRowMoistureColor), so on a row the colour is no
    -- longer the consultant's alert level: a crop in its window below its own threshold shows
    -- yellow while the consultant stays silent (#294). The forecast bars keep these bands.
    if moisture >= CropConsultant.SEVERITY_WARNING_MAX then return HUDOverlay.COLOR_HEALTHY   -- >= 0.40 green
    elseif moisture >= CropConsultant.SEVERITY_CRITICAL_MAX then return HUDOverlay.COLOR_WARNING  -- >= 0.25 yellow
    else return HUDOverlay.COLOR_CRITICAL end  -- < 0.25 red
end

--- #294: a field row's colour: the soil band, but never green while the mod is putting
--- drought stress on the field (row.stressingNow). Warning only; Critical stays the soil
--- band. The forecast bars call getMoistureColor and keep the soil band.
function HUDOverlay:getRowMoistureColor(moisture, stressingNow)
    local color = self:getMoistureColor(moisture)
    if stressingNow == true and color == HUDOverlay.COLOR_HEALTHY then return HUDOverlay.COLOR_WARNING end
    return color
end

--- #294: whether the mod is putting drought stress on the row's field now (any member
--- of a block, each at its own moisture). One manager call per member.
function HUDOverlay:isRowStressing(entry)
    local mgr = self.manager
    if mgr == nil or type(mgr.isFieldStressing) ~= "function" then return false end
    if entry.memberIds ~= nil and #entry.memberIds > 1 then
        for _, mid in ipairs(entry.memberIds) do
            if mgr:isFieldStressing(mid, mgr:getMoisture(mid)) then return true end
        end
        return false
    end
    return mgr:isFieldStressing(entry.fieldId, entry.moisture)
end

function HUDOverlay:resolveCropName(field)
    return (self:resolveCrop(field))
end

--- #256: the crop name and the growth stage on the field now, from one read of the
--- ground (CropStressModifier.readFieldCrop), not the stale field.fieldState.
---@return string, number|nil
function HUDOverlay:resolveCrop(field)
    if field == nil then return "?", nil end

    local ft = nil
    local fti, growthState = CropStressModifier.readFieldCrop(field)
    if fti == nil then return CropStressModifier.UNREAD_CROP, nil end   -- not "no crop"
    if fti > 0 and g_fruitTypeManager ~= nil then
        ft = g_fruitTypeManager:getFruitTypeByIndex(fti)
    end

    if ft ~= nil and ft.name ~= nil then
        local name = ft.name:lower()
        if name == "grass" or name == "drygrass" or name == "weed"
        or name == "stone" or name == "meadow" then
            return "Fallow", growthState
        end
        return ft.name:sub(1,1):upper() .. ft.name:sub(2):lower(), growthState
    end
    return "Fallow", growthState
end

--- BUILD 19:23 (George CLOSED DESIGN 19:12): the Soil list-row merge module on the mission bridge
--- (Soil attaches it next to soilFertilityManager; getfenv(0) does not cross mods). nil when Soil is
--- absent, and then every caller keeps today's per-farmland rows. Only Soil drives the outline walks;
--- this side only calls buildGroups (may queue a walk on Soil's driver) or readGroups (cached only).
local function getSoilMerge()
    if g_currentMission == nil or g_currentMission.soilFertilityManager == nil then
        return nil
    end
    local merge = g_currentMission.RfPdaSoilMerge
    if type(merge) ~= "table" then
        return nil
    end
    return merge
end

function HUDOverlay:rebuildDisplayRows()
    self.displayRows = {}
    if self.manager == nil or self.manager.soilSystem == nil then return end

    local sortedFields = self.manager.soilSystem:getFieldsSortedByMoisture()
    if sortedFields == nil then return end
    -- [MAINTENANCE row 269] Switched off, the store holds frozen moisture: every row keeps its
    -- field and shows the no-reading state (RSF-F245 item 6), never a frozen percent.
    if self.manager.isSwitchedOff ~= nil and self.manager:isSwitchedOff() then
        local blank = {}
        for _, e in ipairs(sortedFields) do
            blank[#blank + 1] = { fieldId = e.fieldId, moisture = nil, soilType = e.soilType, unavailable = true }
        end
        table.sort(blank, function(a, b) return a.fieldId < b.fieldId end)
        sortedFields = blank
    end

    -- Use the manager's pre-built fieldIdtofield map (O(1) per lookup, correct on all maps).
    -- getFieldByIndex(n) returns fields[n] by array position, NOT the field with fieldId==n
    -- : silently wrong on custom maps, renumbered fields, or non-sequential farmlands.
    local fieldById = (self.manager ~= nil) and self.manager.fieldById or {}

    -- Get ownership helpers from the manager
    local getLocalFarmId = self.manager.getLocalFarmId
    local isFarmlandOwnedByFarm = self.manager.isFarmlandOwnedByFarm
    if getLocalFarmId == nil or isFarmlandOwnedByFarm == nil then
        csLog("HUDOverlay: ERROR - ownership helpers not found on manager!")
        return
    end
    local localFarmId = getLocalFarmId()

    -- Filter and collect all valid fields
    local ownedFields = {}
    for _, entry in ipairs(sortedFields) do
        if isFarmlandOwnedByFarm(entry.fieldId, localFarmId) then
            table.insert(ownedFields, entry)
        end
    end

    -- If no owned fields found, fall back to showing all tracked fields
    local fieldsToDisplay = #ownedFields > 0 and ownedFields or sortedFields
    if #ownedFields == 0 and #sortedFields > 0 then
        csLog("HUDOverlay: No owned fields found, showing all tracked fields as a fallback.")
    end

    -- BUILD 19:23 (George CLOSED DESIGN 19:12): owned entries group into GPS-outline blocks
    -- through the Soil merge bridge, readGroups ONLY: this runs on the HUD refresh, and
    -- readGroups reads the cached outlines without ever queueing a walk. A block entry keeps
    -- the lead farmland id, the min moisture and every member id; the per-member math (max
    -- stress, Mixed crop, any stress window) runs in the loop below. Soil absent = per-farmland.
    local merge = getSoilMerge()
    if merge ~= nil and type(merge.readGroups) == "function" and #ownedFields > 1 and fieldsToDisplay == ownedFields then
        local byId, ids = {}, {}
        for _, e in ipairs(fieldsToDisplay) do
            byId[e.fieldId] = e
            ids[#ids + 1] = e.fieldId
        end
        local ok, groups = pcall(merge.readGroups, ids)
        if ok and type(groups) == "table" then
            local grouped = {}
            for _, g in ipairs(groups) do
                local lead = byId[g.fieldId]
                local members = g.memberIds or { g.fieldId }
                if lead ~= nil then
                    local e = { fieldId = g.fieldId, moisture = lead.moisture, memberIds = members }
                    for _, mid in ipairs(members) do
                        local m = byId[mid]
                        if m ~= nil and m.moisture ~= nil and (e.moisture == nil or m.moisture < e.moisture) then
                            e.moisture = m.moisture
                        end
                    end
                    grouped[#grouped + 1] = e
                end
            end
            -- driest first, the order getFieldsSortedByMoisture gave the singles.
            -- RSF-F245 item 6: a block with no current member sorts last; no `or 0`.
            table.sort(grouped, function(a, b)
                if a.moisture == nil or b.moisture == nil then
                    if a.moisture == nil and b.moisture == nil then return a.fieldId < b.fieldId end
                    return b.moisture == nil
                end
                if a.moisture == b.moisture then return a.fieldId < b.fieldId end
                return a.moisture < b.moisture
            end)
            fieldsToDisplay = grouped
        end
    end

    -- BUG FIX: allValidFields was never declared : table.insert into nil silently
    -- errored and fields were lost, causing the HUD to show fewer rows than expected.
    local allValidFields = {}

    -- #294: the row's crop is read once for the name and again for the status colour. In one
    -- scope the second read is the first one (the ground cannot change inside a frame). A scope
    -- another caller opened (the hourly tick) is left as it is.
    local ownScope = CropStressModifier._cropReadScope == nil
    if ownScope then CropStressModifier.beginCropReadScope() end

    for _, entry in ipairs(fieldsToDisplay) do
        local stress      = 0
        local cropName    = nil
        local growthStage = nil

        if self.manager.stressModifier ~= nil then
            stress = self.manager:getStress(entry.fieldId) or 0   -- nil while switched off (row 269)
        end

        local field = fieldById[entry.fieldId]
        if field ~= nil then
            -- #256: crop and stage from one read of the ground now
            cropName, growthStage = self:resolveCrop(field)
        end

        -- BUG FIX: Previously this block filtered out any field whose crop wasn't in
        -- CROP_WINDOWS (fallow, harvested, or unrecognised crops all return "Fallow" from
        -- resolveCropName and were silently dropped). With 10+ fields that caused the HUD
        -- to show only the small handful currently in a tracked growth stage.
        --
        -- Fix: show ALL owned fields that have moisture data. The CROP_WINDOWS lookup now
        -- only drives the "!" stress-window indicator : it no longer gates row visibility.
        local inStressWindow = false
        if cropName ~= nil then
            -- SCS-T1: the shared resolver, so Maize / Soybean match their windows
            inStressWindow = CropStressModifier.isInCriticalWindow(cropName, growthStage)
        end

        -- BUILD 19:23: the other members of a block fold in here: max stress, Mixed when a
        -- member grows something else, any member in its stress window. HUD-local math only.
        if entry.memberIds ~= nil and #entry.memberIds > 1 then
            -- A member that cannot be read does not make the block Mixed or Fallow.
            local unread = cropName == CropStressModifier.UNREAD_CROP
            for _, mid in ipairs(entry.memberIds) do
                if mid ~= entry.fieldId then
                    if self.manager.stressModifier ~= nil then
                        local ms = self.manager:getStress(mid)
                        if type(ms) == "number" and ms > stress then stress = ms end
                    end
                    local mf = fieldById[mid]
                    if mf ~= nil then
                        local mc, mg = self:resolveCrop(mf)
                        if mc == CropStressModifier.UNREAD_CROP then
                            unread = true
                        elseif cropName == CropStressModifier.UNREAD_CROP then
                            cropName = mc
                        elseif mc ~= nil and cropName ~= nil and mc ~= cropName then
                            cropName = "Mixed"
                        end
                        if mc ~= nil and CropStressModifier.isInCriticalWindow(mc, mg) then
                            inStressWindow = true
                        end
                    end
                end
            end
            if unread and cropName == "Fallow" then cropName = CropStressModifier.UNREAD_CROP end
        end

        -- Collect SoilFertilizer per-field data if the integration is active.
        -- Reads from the SF mod's soilSystem directly (pcall-wrapped : zero cost when absent).
        local sfInfo, sfSettings = nil, nil
        if self.manager ~= nil
        and self.manager.soilFertilizerIntegration ~= nil
        and self.manager.soilFertilizerIntegration:isActive() then
            -- [MAINTENANCE row 247] Soil's system through the mission, as SoilFertilizerIntegration's
            -- refreshField reads it (:145-148): Soil writes g_SoilFertilityManager into its own mod
            -- environment, so a bare read here is nil in a game. The bare global stays as the fallback.
            local sfm = (g_currentMission ~= nil and g_currentMission.soilFertilityManager) or g_SoilFertilityManager
            local sfSys = sfm and sfm.soilSystem
            if sfSys ~= nil then
                local ok, info = pcall(function() return sfSys:getFieldInfo(entry.fieldId) end)
                if ok and info ~= nil then sfInfo, sfSettings = info, sfm.settings end
            end
        end

        table.insert(allValidFields, {
            fieldId        = entry.fieldId,
            moisture       = entry.moisture,
            stress         = stress,
            cropName       = cropName or "Fallow",
            growthStage    = growthStage,
            inStressWindow = inStressWindow,
            stressingNow   = self:isRowStressing(entry),   -- #294: the colour follows the crop rule
            sfInfo         = sfInfo,   -- nil when SoilFertilizer is absent
            sfSettings     = sfSettings,   -- Soil's on/off switches, read with the info
        })
    end

    if ownScope then CropStressModifier.endCropReadScope() end

    -- Apply scrolling: show only visible fields based on scroll offset
    local totalFields = #allValidFields
    self.totalValidFields = totalFields   -- cache for scroll() and drawScrollIndicator()
    local maxVisible = self.maxVisibleFields
    
    -- Ensure scroll offset is valid
    if self.scrollOffset < 0 then self.scrollOffset = 0 end
    if self.scrollOffset > math.max(0, totalFields - maxVisible) then
        self.scrollOffset = math.max(0, totalFields - maxVisible)
    end

    -- Copy visible fields to displayRows
    local startIndex = self.scrollOffset + 1
    local endIndex = math.min(startIndex + maxVisible - 1, totalFields)
    
    for i = startIndex, endIndex do
        table.insert(self.displayRows, allValidFields[i])
    end

    -- If selected field is no longer in the display list, mark forecast dirty
    if self.selectedFieldId ~= nil then
        local found = false
        for _, row in ipairs(self.displayRows) do
            if row.fieldId == self.selectedFieldId then found = true; break end
        end
        if not found then
            -- Reselect top (driest) field if previous selected fell off the list
            if #self.displayRows > 0 then
                local newId = self.displayRows[1].fieldId
                if self.selectedFieldId ~= newId then
                    self.selectedFieldId = newId
                    self.forecastDirty   = true
                end
            else
                self.selectedFieldId = nil
                self.forecastCache   = nil
            end
        end
    end
    self:refreshRootZoneText()
end

--- SCS-274 (part B, row 9): the selected field's root-zone line, "Root zone NN mm
--- of NN mm" (top layer plus, for a deep-rooted crop, the lower layer), from
--- getFieldWater. nil with no selection or no value (switched off, no reading).
function HUDOverlay:refreshRootZoneText()
    self.rootZoneText = nil
    local mgr = self.manager
    if self.selectedFieldId == nil or mgr == nil or type(mgr.getFieldWater) ~= "function" then return end
    local fw = mgr:getFieldWater(self.selectedFieldId)
    if fw == nil or type(fw.rootZoneMm) ~= "number" or type(fw.rootZoneTawMm) ~= "number" then return end
    local tpl = (g_i18n ~= nil and g_i18n:getText("cs_root_zone_mm")) or "Root zone %d mm of %d mm"
    self.rootZoneText = string.format(tpl, math.floor(fw.rootZoneMm + 0.5), math.floor(fw.rootZoneTawMm + 0.5))
end

-- ============================================================
-- TOGGLE (bound to CS_TOGGLE_HUD)
-- ============================================================
function HUDOverlay:toggle()
    self.isVisible      = not self.isVisible
    self.autoShowActive = false
    self.autoHideTimer  = 0

    if self.isVisible then
        if not self.firstRunShown then
            self.firstRunShown = true
        end

        -- Rebuild display rows immediately so auto-select below has data.
        -- (update() normally rebuilds rows, but it runs next frame : after toggle() returns.)
        self:rebuildDisplayRows()

        -- FIX: soilSystem may not have its moisture table yet on first open.
        -- Build stub rows from fieldById so the panel is never blank.
        if #self.displayRows == 0 then
            local fieldById = (self.manager ~= nil) and self.manager.fieldById or {}
            local count = 0
            for fid, field in pairs(fieldById) do
                if count >= HUDOverlay.MAX_FIELDS then break end
                local cn, gs = self:resolveCrop(field)
                -- BUG FIX: removed CROP_WINDOWS gate : show all fields in the stub fallback,
                -- same as the main rebuildDisplayRows path (fallow fields are now visible).
                local stress = 0
                if self.manager ~= nil and self.manager.stressModifier ~= nil then
                    stress = self.manager:getStress(fid) or 0
                end
                local inSW = false
                if cn ~= nil then
                    inSW = CropStressModifier.isInCriticalWindow(cn, gs)
                end
                table.insert(self.displayRows, {
                    fieldId        = fid,
                    moisture       = nil,   -- RSF-F245: a stub row invents no 0 percent
                    stress         = stress,
                    cropName       = cn or "Fallow",
                    growthStage    = gs,
                    inStressWindow = inSW,
                    stressingNow   = false,   -- #294: no reading, no colour
                    sfInfo         = nil,
                })
                count = count + 1
            end
        end
        
        -- Auto-select driest field when opening
        if self.selectedFieldId == nil and #self.displayRows > 0 then
            self.selectedFieldId = self.displayRows[1].fieldId
            self.forecastDirty   = true
        end
    else
        -- Exit edit mode when hiding : orange border should not persist invisibly
        if self.editMode then
            self.editMode   = false
            self.dragging   = false
            self.dragTarget = nil
            -- Persist position so the drag position is saved even if they hid mid-edit
            self:persistLayout()
        end
    end

    csLog("HUD toggled: " .. tostring(self.isVisible))
end

-- ============================================================
-- EVENT: CS_CRITICAL_THRESHOLD
-- ============================================================
function HUDOverlay:onCriticalThreshold(data)
    if not self.isInitialized then return end

    if not self.isVisible then
        self.isVisible      = true
        self.autoShowActive = true
        self.autoHideTimer  = HUDOverlay.AUTO_HIDE_MS

        -- Auto-select the critical field
        if data ~= nil and data.fieldId ~= nil then
            self.selectedFieldId = data.fieldId
            self.forecastDirty   = true
        end
    end

    -- First-run tooltip (once)
    if not self.firstRunShown then
        self.firstRunShown = true
        if g_currentMission ~= nil then
            local msg = (g_i18n ~= nil and g_i18n:getText("cs_hud_first_run"))
                or "Crop Moisture Monitor active. Open the moisture HUD with the Toggle Moisture HUD action."
            if CsLiveKeyLabel ~= nil and CsLiveKeyLabel.relabel ~= nil then
                msg = CsLiveKeyLabel.relabel(msg, "CS_TOGGLE_HUD", "M")
            end
            g_currentMission:showBlinkingWarning(msg, 6000)
        end
    end
end

-- ============================================================
-- EVENT: CS_MOISTURE_UPDATED
-- Forces a row rebuild so moisture bars update immediately, and marks the
-- forecast dirty when the selected field is affected.
-- BUG FIX: Previously only marked forecastDirty for the selected field :
-- this meant bar values in all other rows only refreshed via the 1s rebuildTimer,
-- and crop/stage changes after harvest/replanting were not reflected promptly.
-- ============================================================
function HUDOverlay:onMoistureUpdated(data)
    -- Always force a row rebuild so bar values reflect the latest moisture data.
    self.rebuildTimer = HUDOverlay.REBUILD_INTERVAL_MS  -- force rebuild on next update() tick

    -- Also refresh the forecast when the selected field's moisture changed.
    if data ~= nil and data.fieldId == self.selectedFieldId then
        self.forecastDirty = true
    end
end

-- ============================================================
-- DRAW SCROLL INDICATOR
-- Shows when there are more fields than can be displayed
-- ============================================================
function HUDOverlay:drawScrollIndicator(px, py, s)
    -- Use the count cached by rebuildDisplayRows() : same source of truth as scroll().
    local totalFields = self.totalValidFields

    -- Only show scroll indicator if there are more fields than visible
    if totalFields <= self.maxVisibleFields then return end
    
    local pad = HUDOverlay.PADDING * s
    local panelW = self:getPanelW()
    local numRows = math.min(#self.displayRows, HUDOverlay.MAX_FIELDS)
    local panelH = self:calcPanelHeight(numRows)
    local headerH = HUDOverlay.HEADER_H * s
    
    -- Wizard 2026-08-21: the indicator lives in the reserved SCROLL_GUTTER_W column
    -- inside the panel now (drawFieldRow keeps the bar/pct clear of it), and the
    -- "Scroll: Mouse Wheel" hint text is gone - it painted at py + pad, the exact
    -- anchor the footer hints already use, so the two overlapped whenever both drew.
    -- The blue thumb itself is the scroll affordance.
    local trackW     = 0.006 * s
    local indicatorX = px + panelW - pad - (HUDOverlay.SCROLL_GUTTER_W * s + trackW) * 0.5
    local indicatorY = py + pad
    local indicatorH = panelH - headerH - pad * 2

    -- Background of scroll indicator
    setOverlayColor(self.fillOverlay, 0.20, 0.20, 0.20, 0.60)
    renderOverlay(self.fillOverlay, indicatorX, indicatorY, trackW, indicatorH)

    -- Scroll thumb
    local thumbHeight = math.max(0.010 * s, indicatorH * (self.maxVisibleFields / totalFields))
    local thumbPosition = indicatorY + (indicatorH - thumbHeight) * (self.scrollOffset / math.max(1, totalFields - self.maxVisibleFields))

    setOverlayColor(self.fillOverlay, 0.40, 0.80, 1.00, 0.80)
    renderOverlay(self.fillOverlay, indicatorX, thumbPosition, trackW, thumbHeight)
end

-- ============================================================
-- CLEANUP
-- ============================================================
function HUDOverlay:delete()
    if self.manager ~= nil and self.manager.eventBus ~= nil then
        self.manager.eventBus.unsubscribeAll(self)
    end
    if self.fillOverlay ~= nil and delete ~= nil then
        delete(self.fillOverlay)
        self.fillOverlay = nil
    end
    self.forecastCache   = nil
    self.selectedFieldId = nil
    self.isInitialized   = false
end


-- =========================================================
-- BUILD 17:57 + ATTN 18:02 (hot-reload guide Part 2): force-patch the live
-- instance after a Ctrl+R reload - g_cropStressManager or mission.cropStressManager; holds .hudOverlay.
local __hrMgr = g_cropStressManager or (g_currentMission ~= nil and g_currentMission.cropStressManager or nil)
if __hrMgr ~= nil and __hrMgr.hudOverlay ~= nil then
    local inst = __hrMgr.hudOverlay
    for k, v in pairs(HUDOverlay) do
        if type(v) == "function" then
            inst[k] = v
        end
    end
    -- Fields new in the width wave that a pre-wave live instance lacks.
    if inst.widthMult         == nil then inst.widthMult         = 1.0 end
    if inst.forecastWidthMult == nil then inst.forecastWidthMult = 1.0 end
    -- Delivery proof in log.txt - silent patch blocks made this session's dropped
    -- reloads invisible (Wizard 2026-08-21).
    print("[CropStress] HUDOverlay hot-patched onto live instance")
end
