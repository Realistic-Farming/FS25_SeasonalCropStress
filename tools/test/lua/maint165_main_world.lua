-- maint165_main_world.lua
--
-- The engine surface main.lua touches when the game loads it and runs its mission
-- hooks: the hook tables it appends to, Utils.appendedFunction, and a console that
-- records every addConsoleCommand. Nothing here builds a manager, a subsystem or a
-- registration: main.lua's own Mission00.load creates the manager, and its own
-- loadMission00Finished registers the console commands.
--
-- source() is a no-op here. The engine would load each module from the mod folder;
-- on the bench a test --!loads the modules it needs, before main.lua.

g_currentModDirectory = g_currentModDirectory or "FS25_SeasonalCropStress/"
g_currentModName = g_currentModName or "FS25_SeasonalCropStress"
function source(_path) end
function addModEventListener(_listener) end

Utils = Utils or {}
Utils.appendedFunction = Utils.appendedFunction or function(orig, fn)
    return function(...)
        if orig ~= nil then orig(...) end
        return fn(...)
    end
end

-- The engine's text cut, copied line for line from dataS utils/Utils.lua:16-33
-- (engine decompile 2026-12-10). It is Lua in the game, so the copy is the real
-- logic. Under it are the C functions it calls, which have no Lua source: models.
--   utf8Strlen(s): the number of UTF-8 characters (LUADOC engine/String).
--   utf8Substr(s, startIndex, length): startIndex counts from 0, as every base game
--   caller writes it (Utils.lua:27, PlaceableObjectStorage.lua:799); a nil length
--   runs to the end.
--   getTextLineLength(size, s, maxWidth): how many characters from the start fit
--   in maxWidth, measured with whatever getTextWidth the test defines (the real one
--   measures the font; a test's getTextWidth is a stated approximation).
Utils.limitTextToWidth = Utils.limitTextToWidth or function(text, textSize, width, trimFront, trimReplaceText)
    local replaceTextWidth = getTextWidth(textSize, trimReplaceText)
    local indexOfFirstCharacter = 1
    local indexOfLastCharacter = utf8Strlen(text)
    if 0 <= width then
        local totalWidth = getTextWidth(textSize, text)
        if width < totalWidth then
            if trimFront then
                indexOfFirstCharacter = getTextLineLength(textSize, text, totalWidth - width + replaceTextWidth)
                text = trimReplaceText .. utf8Substr(text, indexOfFirstCharacter)
            else
                indexOfLastCharacter = getTextLineLength(textSize, text, width - replaceTextWidth)
                text = utf8Substr(text, 0, indexOfLastCharacter) .. trimReplaceText
            end
        end
    end
    return text, indexOfFirstCharacter, indexOfLastCharacter
end
local function utf8Chars(s)
    local out = {}
    for ch in tostring(s or ""):gmatch("[\1-\127\194-\244][\128-\191]*") do out[#out + 1] = ch end
    return out
end
utf8Strlen = utf8Strlen or function(s) return #utf8Chars(s) end
utf8Substr = utf8Substr or function(s, startIndex, length)
    local chars = utf8Chars(s)
    local first = (startIndex or 0) + 1
    local last = (length ~= nil) and (first + length - 1) or #chars
    return table.concat(chars, "", first, math.min(last, #chars))
end
getTextLineLength = getTextLineLength or function(textSize, s, maxWidth)
    local chars, n = utf8Chars(s), 0
    while n < #chars and getTextWidth(textSize, table.concat(chars, "", 1, n + 1)) <= maxWidth do n = n + 1 end
    return n
end

Mission00 = Mission00 or {}
FSBaseMission = FSBaseMission or {}
FSCareerMissionInfo = FSCareerMissionInfo or {}
Vehicle = Vehicle or {}

-- The console: addConsoleCommand(name, description, functionName, target), as the
-- base game calls it (AISystem.lua:82 at game 1.24.0.0). A command runs as
-- target[functionName](target, args...), and the console shows whatever the handler
-- returns, which is how base-game handlers are written (AISystem.lua:536-601 and
-- AdsSystem.lua:98 return their output instead of printing it). The echo itself
-- happens in the engine, which the decompile does not show: this model is read from
-- control flow, not seen in game.
MAINT165Console = { commands = {} }
function addConsoleCommand(name, description, functionName, target)
    MAINT165Console.commands[name] = { description = description, functionName = functionName, target = target }
end
function removeConsoleCommand(name) MAINT165Console.commands[name] = nil end

local function collect(...) return select("#", ...), { ... } end

--- Run a registered command. Returns { returned = how many values the handler
--- returned, echoed = what the console would show for them }, or nil if the name is
--- not registered.
function MAINT165Console.run(name, ...)
    local c = MAINT165Console.commands[name]
    if c == nil then return nil end
    local n, values = collect(c.target[c.functionName](c.target, ...))
    local echoed = {}
    for i = 1, n do echoed[i] = tostring(values[i]) end
    return { returned = n, echoed = echoed }
end
