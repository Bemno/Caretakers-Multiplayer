-- From meigrafd's fork; here only M.questStep (quests.lua), the rest of his notes taken out.
-- A short note in the world when a player joins or leaves ("Bot2 joined the
-- game"), shown for SHOW_SECONDS at the top of the screen. It is a copy of the
-- game's save notice (BP_SaveGameIndicator_C: a blurred box with one text,
-- StatusTB), made by the mod and taken away again, so the game's own save
-- notices stay as they are. Only notes from after this game settled in its
-- world: a guest arriving hears of everyone already there and says nothing.
-- Should the widget fail, the notes stop with one log line.
local M = {}

local T = require("text")
local log = require("log")

local WBL = "/Script/UMG.Default__WidgetBlueprintLibrary"
local WLL = "/Script/UMG.Default__WidgetLayoutLibrary"
local NOTICE_CLASS = "BP_SaveGameIndicator_C"
-- The game's own save notices sit where this note does ("Backup created" as
-- the host saves for a joining player): the note waits until they are gone,
-- at most WAIT_MAX s, and one cut short by them is shown again in full.
local GAME_NOTICES = { "BP_SaveGameIndicator_C", "BP_CloudSaveGameNotificationWidget_C" }
local WAIT_MAX = 10
local BUSY_EVERY = 0.25
local SHOW_SECONDS = 4
local WARN_SECONDS = 12      -- the version warning is longer, and has to be read
-- The small note (M.saved): the same box at SMALL_SCALE in the top right
-- corner, for SMALL_SECONDS. The host's silent autosave says with it that it
-- saved (user 2026-12-04: a quiet sign, not the game's big notice).
local SMALL_SECONDS, SMALL_SCALE, SMALL_MARGIN, SMALL_TOP = 2.5, 0.6, 24, 0.03
local MAX_QUEUED = 6        -- a burst (a whole session leaving) is cut short
-- The box fits its text: the text's own width (slate units) plus the
-- notice's margins, the same on every side (the text starts 16 in and 20 down); CHAR_X
-- estimates it when the text cannot be measured.
local SIZE_Y, TOP = 68, 0.12
local PAD_X, CHAR_X, MIN_X, MAX_X = 32, 13, 200, 1400
local TRANSFORM_NONE = 0    -- ETextTransformPolicy::None (the notice writes in capitals)
local HIT_TEST_INVISIBLE = 3
local VIEWPORT_Z = 1000     -- above the game's HUD

local localPC
local queue = {}
local current, shownAt = nil, 0
local small = false          -- current is the small note
local pendingSmall           -- the small note waiting
local waitSince
local shownOverBusy = false     -- shown after WAIT_MAX with the game's notice up: not cut short again
local ready = false
local broken = false
local widgetPath
-- For tests: replaces the widget calls.
M.ui = nil

function M.init(logFn, localPCFn)
    log, localPC = log.of(logFn), localPCFn
end

local function pathOf(o) return o:GetFullName():match("%S+%s+(%S+)") end

local function lookup(path)
    if not path then return nil end
    local o = StaticFindObject(path)
    if o and o:IsValid() then return o end
end

-- The game's notice in its HUD, for its class (the asset path is not known).
local function noticeClass()
    local w = FindFirstOf(NOTICE_CLASS)
    if not (w and w:IsValid()) then return nil end
    return w:GetClass()
end

-- The game's notice starts hidden and is faded in by the game: the copy is
-- made visible by hand, every part of it, at full opacity.
local panelClass
local function reveal(w, depth, seen)
    if depth > 8 or not (w and w:IsValid()) then return end
    pcall(function() w:SetRenderOpacity(1) end)
    pcall(function()
        local v = w:GetVisibility()
        if v == 1 or v == 2 then w:SetVisibility(HIT_TEST_INVISIBLE) end
    end)
    pcall(function()
        seen[#seen + 1] = string.format("%s v%s o%s", w:GetFName():ToString(), tostring(w:GetVisibility()), tostring(w:GetRenderOpacity()))
    end)
    -- Only a panel has children (a text asked for them is an error).
    panelClass = panelClass or StaticFindObject("/Script/UMG.PanelWidget")
    if not (panelClass and panelClass:IsValid() and w:IsA(panelClass)) then return end
    local ok, arr = pcall(function() return w:GetAllChildren() end)
    for _, c in ipairs((ok and arr) or {}) do
        local okW, cw = pcall(function() return c:get() end)
        reveal(okW and cw or c, depth + 1, seen)
    end
end

local function gameShow(text, isSmall)
    local w = lookup(widgetPath)
    if not w then
        local cls = noticeClass()
        if not cls then return false end
        local pc = localPC()
        w = StaticFindObject(WBL):Create(pc, cls, pc)
        if not (w and w:IsValid()) then return false end
        w:AddToViewport(VIEWPORT_Z)
        widgetPath = pathOf(w)
    end
    local tb = w.StatusTB
    tb:SetText(FText(text))
    -- As written, like the mod's menus (the notice's style is all capitals).
    local okT = pcall(function() tb:SetTextTransformPolicy(TRANSFORM_NONE) end)
    if not okT then pcall(function() tb.TextTransformPolicy = TRANSFORM_NONE end) end
    local textX = 0
    pcall(function()
        tb:ForceLayoutPrepass()
        textX = tb:GetDesiredSize().X or 0
    end)
    if not (textX > 0) then textX = (utf8.len(text) or #text) * CHAR_X end
    local sizeX = math.max(MIN_X, math.min(MAX_X, textX + PAD_X))
    -- A size of its own: added to the viewport it would stretch over the
    -- whole screen, blur and all.
    local vp = StaticFindObject(WLL):GetViewportSize(localPC())
    w:SetDesiredSizeInViewport({ X = sizeX, Y = SIZE_Y })
    if isSmall then
        -- Scaled about its top right corner, which sits in the screen's.
        pcall(function() w:SetRenderTransformPivot({ X = 1, Y = 0 }) end)
        pcall(function() w:SetRenderScale({ X = SMALL_SCALE, Y = SMALL_SCALE }) end)
        w:SetAlignmentInViewport({ X = 1, Y = 0 })
        w:SetPositionInViewport({ X = (vp.X or 1920) - SMALL_MARGIN, Y = (vp.Y or 1080) * SMALL_TOP }, true)
    else
        pcall(function() w:SetRenderScale({ X = 1, Y = 1 }) end)
        w:SetAlignmentInViewport({ X = 0.5, Y = 0 })
        w:SetPositionInViewport({ X = (vp.X or 1920) / 2, Y = (vp.Y or 1080) * TOP }, true)
    end
    w:SetVisibility(HIT_TEST_INVISIBLE)
    local seen = {}
    reveal(w.WidgetTree.RootWidget, 0, seen)
    pcall(function() w:SetRenderOpacity(1) end)
    log.debug("notice: box %s in view %s, view %.0f x %.0f, text %.0f -> width %.0f (caps off: %s), parts: %s", widgetPath,
        tostring(w:IsInViewport()), vp.X or -1, vp.Y or -1, textX, sizeX, tostring(okT), table.concat(seen, ", "))
    return true
end

local function gameHide()
    local w = lookup(widgetPath)
    if w then w:RemoveFromParent() end
    widgetPath = nil
end

local function shownOnScreen(w)
    if not (w and w:IsValid() and w:IsVisible()) then return false end
    if (w:GetRenderOpacity() or 1) < 0.05 then return false end
    local okR, root = pcall(function() return w.WidgetTree.RootWidget end)
    if okR and root and root:IsValid() then
        if not root:IsVisible() or (root:GetRenderOpacity() or 1) < 0.05 then return false end
    end
    return true
end

local function gameBusy()
    for _, cls in ipairs(GAME_NOTICES) do
        for _, w in ipairs(FindAllOf(cls) or {}) do
            local ok, up = pcall(function()
                if M.isOwn(w) or w:GetFullName():find("Default__", 1, true) then return false end
                return shownOnScreen(w)
            end)
            if ok and up then return true end
        end
    end
    return false
end

local busyAt, busyNow = -100, false
local function busy(now)
    if M.ui then return M.ui.busy and M.ui.busy() or false end
    if now - busyAt < BUSY_EVERY then return busyNow end
    busyAt = now
    local ok, b = pcall(gameBusy)
    busyNow = ok and b or false
    return busyNow
end

local function show(text, isSmall)
    if M.ui then return M.ui.show(text, isSmall) end
    return gameShow(text, isSmall)
end

local function hide()
    if M.ui then return M.ui.hide() end
    return gameHide()
end

-- pausemenu.lua hides the game's save notices on a guest: not this one.
function M.isOwn(w)
    return widgetPath ~= nil and w ~= nil and pathOf(w) == widgetPath
end

local function add(key, name)
    if not ready or broken then return end
    if #queue >= MAX_QUEUED then return end
    queue[#queue + 1] = T(key, name)
end

-- lobby.lua: a player new in the session, and one gone from it.
-- Whether this game is settled in its world and shows notes: players
-- known before that were already there (lobby.lua).
function M.active() return ready and not broken end

-- quests.lua: another player did a mission step the game keeps open here.
function M.questStep(name) add("ntc_queststep", name) end
-- lobby.lua: the host's world was saved on the guest's computer too. It comes while the
-- guest still loads the world, so it waits until notes can show.
local arrival
function M.worldCopied(name) arrival = { "ntc_worldcopied", name } end
function M.worldKept(name) arrival = { "ntc_worldkept", name } end
-- lobby.lua: the other player runs another release of the mod (a ready text).
local warning, warned
function M.versions(text) warning = text end
-- bugreport.lua: the other player sent a report and this one is asked for their logs.
local logsName, logsNote
function M.logsAsked(name) logsName = name end
-- pausemenu.lua: the Esc menu shows the question itself, and the note lay over its buttons.
function M.logsSeen()
    logsName = nil
    if not logsNote then return end
    for i = #queue, 1, -1 do if queue[i] == logsNote then table.remove(queue, i) end end
    if current == logsNote then
        current, small = nil, false
        pcall(hide)
    end
    logsNote = nil
end


-- Every tick. inWorld: settled in the world (main.lua); notes only then.
function M.tick(now, inWorld)
    ready = inWorld and true or false
    if broken then return end
    if current and (now - shownAt >= (small and SMALL_SECONDS or (current == warned or current == logsNote) and WARN_SECONDS or SHOW_SECONDS) or not ready) then
        current, small = nil, false
        local ok, err = pcall(hide)
        if not ok then log.debug("notice: hide: %s", tostring(err)) end
    end
    if not ready then queue, waitSince, pendingSmall = {}, nil, nil return end
    if arrival then
        add(arrival[1], arrival[2])
        arrival = nil
    end
    if logsName then
        logsNote, logsName = T("ntc_logsask", logsName), nil
        queue[#queue + 1] = logsNote
    end
    if warning then
        table.insert(queue, 1, warning)
        warned, warning = warning, nil
    end
    -- A player note comes first: the small one gives way.
    if current and small and #queue > 0 then
        current, small = nil, false
        pcall(hide)
    end
    if current and small then return end
    if current and not shownOverBusy and busy(now) then
        -- The game's notice came up over it: again, in full, once it is gone.
        table.insert(queue, 1, current)
        current = nil
        pcall(hide)
        log.debug("notice: game's box arrived, shown again afterwards")
    end
    if not current and #queue == 0 and pendingSmall then
        -- Not over the game's notice, and never waiting long for it.
        if busy(now) then return end
        current, small, pendingSmall = pendingSmall, true, nil
        shownAt = now
        local okS, resS = pcall(show, current, true)
        if not okS or resS == false then current, small = nil, false end
        log.debug("notice (small): %s", tostring(current))
        return
    end
    if current or #queue == 0 then waitSince = nil return end
    shownOverBusy = false
    if busy(now) then
        if not waitSince then log.debug("notice: waiting until game's box is gone") end
        waitSince = waitSince or now
        if now - waitSince < WAIT_MAX then return end
        shownOverBusy = true
    end
    waitSince = nil
    current = table.remove(queue, 1)
    shownAt = now
    local ok, res = pcall(show, current)
    if not ok or res == false then
        broken = true
        queue, current = {}, nil
        pcall(hide)
        log.warn("notice: cannot be shown (%s), player notices off", ok and "no box to copy" or tostring(res))
    else
        log.debug("notice: %s", current)
    end
end

function M.reset()
    queue, current, ready, waitSince, shownOverBusy = {}, nil, false, nil, false
    small, pendingSmall = false, nil
    pcall(hide)
    -- A failure may be passing (the game's notice not there yet): each world
    -- tries again, with at most one log line per world.
    broken = false
end

return M
