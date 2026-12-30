-- Multiplayer entry in the game's main menu. The menu's own buttons live in
-- BP_VoyageMainMenu_C.ButtonRoot; this adds a "Multiplayer" button there, and
-- while a multiplayer page is open it hides the game's buttons and fills the
-- panel with its own (same button class, so it looks like the game's menu).
-- No widget references are kept between ticks: buttons are recognised by
-- address and the menu is looked up again each time.
local M = {}
local T = require("text")
local net = require("net")
local bugreport = require("bugreport")
local reportbox = require("reportbox")
local options = require("options")
local modsync = require("modsync")
local UEHelpers = require("UEHelpers")

local BTN_CLASS = "/Game/UI/Focusable/BP_FocusableButton.BP_FocusableButton_C"
local BOX_CLASS = "/Game/UI/Focusable/BP_FocusableTextBox.BP_FocusableTextBox_C"
local WBL = "/Script/UMG.Default__WidgetBlueprintLibrary"
local RF_CLASS_DEFAULT = 0x10
local VISIBLE, COLLAPSED, HIDDEN = 0, 1, 2
local MAX_LIST = 6
-- release.lua is written by package.py; a source install has none.
local okRelease, RELEASE = pcall(require, "release")
if not okRelease then RELEASE = "dev" end
-- changelog.lua (the newest CHANGELOG section) is written by package.py too.
local okLog, CHANGELOG = pcall(require, "changelog")
if not okLog or type(CHANGELOG) ~= "string" then CHANGELOG = nil end

local lobby, log, localPC, friends
local page = "main"
local selected           -- world chosen in the archive
local selectedFriend     -- friend id chosen in the friend list
local drafts = {}        -- box key -> its text; kept when the page is redrawn
local boxes = {}         -- box key -> address of the text box drawn for it
local focusKey           -- box that takes the keyboard once drawn
local rows = {}          -- address of a row holding two widgets side by side
local hostSlot           -- slot picked on the Host tab; nil = the newest
local hostNet = 1         -- 1 Steam, 2 LAN: the game's list box holds numbers
local reportWhich, reportBack = "last", "options"
local logsBack = "options" -- page the question about this player's logs returns to
local ours = {}          -- address -> action (false for the status line)
local origVis = {}       -- address of a game button -> its visibility
local clicked = {}
local hooked = false
local mouseWas = false
local hoverWas = nil
-- With two games on one computer (Spelstartare, ProtoInput) the button under the cursor stops
-- being hovered in the frame the button goes down, so the press found no button and most clicks
-- were lost (user 2026-12-17, Update 8). A press counts on the button hovered just before.
local HOVER_GRACE = 0.4
local hoverLast, hoverLastAt = nil, -100
local function recentHover()
    if hoverWas then return hoverWas end
    if hoverLast and os.clock() - hoverLastAt < HOVER_GRACE then return hoverLast end
end
local pressedWas = {}    -- address -> SubBtn was pressed last tick
local lastClickAt = {}   -- address -> os.clock() of its last click, so two click paths don't fire twice
-- Slate marks a widget hovered only when the mouse moves, so a button drawn under a still cursor
-- (Play where the world name was) ignored the first click. Our entries are equal height until a
-- text box, so the same list position is the same place on screen; the cached geometry reads
-- back as zeros through UE4SS (testbank/motor/menygeometri.lua).
local placeAddr = {}     -- list position -> our button's address (only above any text box)
local addrPlace = {}     -- our button's address -> list position
local stillPlace, stillAt = nil, nil   -- position hovered at the redraw, and the cursor then
local WLL = "/Script/UMG.Default__WidgetLayoutLibrary"

-- The multiplayer pages show in the game's own Options window, rebuilt (user 2026-12-13):
-- its first five tabs are renamed and carry our pages, the rest are hidden. Only a window
-- this module opened is changed; the game's own Options stays as it is.
-- Host, Join, Options and Mods (user 2026-12-13).
local TABS = {
    { key = "tab_host", page = "host" },
    { key = "tab_join", page = "join" },
    { key = "tab_options", page = "options" },
    { key = "tab_mods", page = "mods" },
}
local PAGE_TAB = {
    join = 2, modsync = 2,
    options = 3, manage = 3, autos = 3, archive = 3, world = 3, confirm = 3, rename = 3, import = 3,
    friend = 3, confirmfriend = 3, addfriend = 3, report = 3, logsask = 3,
    mods = 4,
}
local TAB_PAGES = { "BP_Options_Game", "BP_Options_Accessability", "BP_Options_Audio", "BP_Options_Video", "BP_Options_Graphics" }
local win = { addr = nil, openedAt = nil, tab = nil, sig = nil }
local values = {}        -- address of our list box/check box -> { get, value, fn }
local helpOf = {}        -- address of our widget -> { title, text } for the help column
-- The window's right half: one info column with the name and text of the row hovered or
-- pressed last; all buttons stand in the left half (user 2026-12-20).
local infoCol = {}          -- header, text: TextBlocks of the current page
local function showInfo(inf)
    if not (inf and infoCol.text) then return false end
    local ok = pcall(function()
        if not infoCol.text:IsValid() then return error("borta") end
        if infoCol.header:GetText():ToString() ~= (inf.title or "") then infoCol.header:SetText(FText(inf.title or "")) end
        if infoCol.text:GetText():ToString() ~= (inf.text or "") then infoCol.text:SetText(FText(inf.text or "")) end
    end)
    return ok
end
local function showDesc(a)
    if a and helpOf[a] then showInfo(helpOf[a]) end
end
local mainRendered       -- address of the title menu our Multiplayer button was put in

local function mousePos()
    local ok, p = pcall(function()
        local v = StaticFindObject(WLL):GetMousePositionOnPlatform()
        return { X = v.X, Y = v.Y }
    end)
    return ok and p or nil
end

local cheatUntil = 0
local mpAddr, cheatScan = nil, 0

local function addClick(a, how)
    local t = os.clock()
    cheatUntil = t + 3
    if lastClickAt[a] and t - lastClickAt[a] < 0.6 then log("menyklick via %s (redan taget)", how) return end
    lastClickAt[a] = t
    clicked[#clicked + 1] = a
    showDesc(a)
    log("menyklick via %s", how)
end
local lastCheck = 0

local function children(panel)
    local out = {}
    local ok, arr = pcall(function() return panel:GetAllChildren() end)
    if not ok or not arr then return out end
    for _, c in ipairs(arr) do
        local okW, w = pcall(function() return c:get() end)
        w = okW and w or c
        if w and w:IsValid() then out[#out + 1] = w end
    end
    return out
end

-- The game's own buttons (Continue, New Game...) share one panel; ButtonRoot
-- is the row of social links at the bottom.
local function buttonPanel(menu)
    local ok, p = pcall(function() return menu.NewBtn:GetParent() end)
    if ok and p and p:IsValid() then return p end
    return menu.ButtonRoot
end

-- The Options window takes the title menu out of the viewport while it is open, so then
-- any live title menu will do.
local function findMenu(windowOpen)
    local ok, found = pcall(FindObjects, 0, "BP_VoyageMainMenu_C", "", 0, RF_CLASS_DEFAULT, true)
    local hidden
    for _, m in ipairs((ok and found) or {}) do
        local okV, inView = pcall(function() return m:IsValid() and m:IsInViewport() end)
        if okV and inView then return m end
        if okV and windowOpen and not hidden and m:IsValid() then
            local okL, f = pcall(function() return m:GetFullName() end)
            if okL and f:find("/Engine/Transient", 1, true) then hidden = m end
        end
    end
    return hidden
end

local function stamp(t)
    return t and os.date("%Y-%m-%d %H:%M", t) or ""
end

local function go(p) return function() page = p friends.message = nil end end

local function friendText(e)
    local s = friends.statusOf(e)
    local t
    if s == "host" or s == "full" then t = T("st_" .. s, e.name, e.world or "")
    elseif s == "waiting" or s == "declined" or s == "removed" or s == "offline" or s == "guest" or s == "menu" or s == "lan" then
        t = T("st_" .. s, e.name)
    else t = e.name end
    if friends.online(e) and e.version and e.version ~= "" and e.version ~= lobby.VERSION then
        t = t .. "  " .. T("other_version", e.version)
    end
    return t
end

local function isLive(x)
    local ok, f = pcall(function() return x:GetFullName() end)
    return ok and f:find("/Engine/Transient", 1, true) ~= nil
end

-- FindAllOf also returns the class's template inside its WidgetTree; touching that one
-- crashed the game (bench 2026-12-13), hence the Transient check.
local function shownDialog()
    for _, d in ipairs(FindAllOf("BP_Options_Dialog_C") or {}) do
        if d:IsValid() and isLive(d) then
            local ok, shown = pcall(function() return d:IsInViewport() end)
            if ok and shown then return d end
        end
    end
end

-- The Options window shows the game's own settings until ours are drawn in it, so it stays
-- unseen that long: pressing Multiplayer looked like jumping between windows (user 2026-12-27).
function M.veil(on)
    if not on and not win.veiled then return end
    local d = shownDialog()
    if d then pcall(function() d:SetRenderOpacity(on and 0 or 1) end) end
    win.veiled = on and d ~= nil or nil
end

local function ownDialog()
    if not win.addr then return nil end
    local d = shownDialog()
    if d and d:GetAddress() == win.addr then return d end
end

local function listPanel(d, tab)
    local ok, p = pcall(function() return d[TAB_PAGES[tab]].WidgetTree.RootWidget:GetChildAt(0) end)
    if ok and p and p:IsValid() then return p end
end

-- The panels our widgets sit in now: the title menu's buttons and the window's open page.
local function ourPanels(menu)
    local out = { buttonPanel(menu) }
    local d = win.tab and ownDialog()
    local p = d and listPanel(d, win.tab)
    if p then out[#out + 1] = p end
    return out
end

-- Our widgets, including those inside a side-by-side row.
local function ourChildren(menu)
    local out = {}
    -- Rows nest: the page's split holds the left column, which holds paired rows.
    local function walk(w)
        out[#out + 1] = w
        if rows[w:GetAddress()] then
            for _, c in ipairs(children(w)) do walk(c) end
        end
    end
    for _, p in ipairs(ourPanels(menu)) do
        for _, w in ipairs(children(p)) do walk(w) end
    end
    return out
end

local function boxWidget(menu, key)
    local a = boxes[key]
    if not a then return nil end
    for _, w in ipairs(ourChildren(menu)) do
        if w:GetAddress() == a then return w end
    end
end

local function readBox(menu, key)
    local w = boxWidget(menu, key)
    if not w then return drafts[key] or "" end
    local ok, t = pcall(function() return reportbox.inner(w):GetText():ToString() end)
    if ok and t then drafts[key] = t end
    return drafts[key] or ""
end

local currentMenu
local function typed(key) return readBox(currentMenu, key) end

local copiedUntil = 0    -- the Copy button says "Copied" until then

-- After a mod install the game has to start again: UE4SS loads the mods
-- while the game starts.
local function restartGame()
    log("mods: restarting the game")
    UEHelpers.GetKismetSystemLibrary():QuitGame(localPC(), localPC(), 0, false)
end

local function copyLabel()
    return os.time() < copiedUntil and T("copy_done") or T("copy")
end

-- coopnet found a newer release on GitHub (update|0|available|x.y.z). The
-- download is verified there; quitting lets coopnet run the installer, which
-- starts the game again through Steam.
local upd = { version = nil, pct = nil, ready = false, failed = false, check = nil, checkAt = 0, channel = nil }
local CHANNELS = { "stable", "nightly" }
-- Asked when the Multiplayer window opens on a newer version, Yes installs straight
-- through (user 2026-12-20). declined: the version answered No, not asked again.
local ask = { declined = nil, install = false, quit = false, checkedAt = 0 }

local function startDownload()
    upd.pct, upd.failed = 0, false
    net.send("update", "get")
end

local function quitToInstall()
    log("uppdatering: avslutar för installation av %s", upd.version)
    UEHelpers.GetKismetSystemLibrary():QuitGame(localPC(), localPC(), 0, false)
end

local function updateEntry(add)
    if not upd.version then return end
    if upd.ready then
        add(T("update_restart", upd.version), quitToInstall, "help_update")
    elseif upd.pct then
        add(T("update_downloading", upd.pct), false, "help_update")
    else
        add(T(upd.failed and "update_failed" or "update_to", upd.version), startDownload, "help_update")
    end
end

-- What is installed, under the update button's help (user 2026-12-20). UE4SS writes
-- its version at the top of its log, which is where coopnet's report reads it too.
local ue4ssVersion
local function installedText()
    if not ue4ssVersion then
        ue4ssVersion = "?"
        for _, path in ipairs({ "ue4ss/UE4SS.log", "UE4SS.log" }) do
            local f = io.open(path, "r")
            if f then
                local head = f:read(4000) or ""
                f:close()
                local v = head:match("UE4SS %- (v[%w%.%-]+)")
                if v then ue4ssVersion = v break end
            end
        end
    end
    return string.format("Caretakers Multiplayer %s\nUE4SS %s", tostring(RELEASE), ue4ssVersion)
end

-- The Options tab asks coopnet on demand. A source install has no updater and never
-- answers, hence the time limit.
local function checkEntry(rawAdd)
    local function add(text, fn, help)
        local row = rawAdd(text, fn, help)
        row.helpText = T(help) .. "\n\n" .. installedText()
        return row
    end
    if upd.version then updateEntry(add) return end
    if upd.check == "checking" and os.time() - upd.checkAt > 20 then upd.check = "unavailable" end
    local label = upd.check == "checking" and T("checking")
        or upd.check == "latest" and T("up_to_date")
        or upd.check == "unavailable" and T("update_unavailable")
        or T("check_update")
    add(label, upd.check ~= "checking" and function()
        upd.check, upd.checkAt = "checking", os.time()
        net.send("update", "check")
    end or false, "help_check_update")
end

-- Another channel offers another version, so what was found on the old one is dropped.
local function setChannel(i)
    if CHANNELS[i] == upd.channel then return end
    upd.channel = CHANNELS[i]
    upd.version, upd.ready, upd.failed = nil, false, false
    upd.check, upd.checkAt = "checking", os.time()
    ask.install, ask.declined = false, nil
    net.send("update", "channel", upd.channel)
end

local SLOTS = 10
local worldBack             -- page the world page returns to
local function slotOf(name)
    local n = tonumber((name or ""):match("^[Ss]lot(%d+)$"))
    return n and n >= 1 and n <= SLOTS and n or nil
end
local function firstFreeSlot()
    local used = {}
    for _, w in ipairs(lobby.worlds) do local n = slotOf(w.name) if n then used[n] = true end end
    for i = 1, SLOTS do if not used[i] then return i end end
end
local function slotWorld(i)
    for _, w in ipairs(lobby.worlds) do
        if slotOf(w.name) == i then return w end
    end
end
-- The slot the Host tab starts: the player's pick, else the world played last.
local function chosenSlot()
    if hostSlot then return hostSlot end
    local best
    for _, w in ipairs(lobby.worlds) do
        local n = slotOf(w.name)
        if n and (not best or (w.time or 0) > (best.time or 0)) then best = w end
    end
    return best and slotOf(best.name) or firstFreeSlot() or 1
end
local function slotText(i)
    local w = slotWorld(i)
    return w and T("slot_name", i) .. "\n" .. lobby.savedLine(w) or T("slot", i, T("new_world"))
end

local function openTab(p)
    page = p
    friends.message = nil
    if p == "host" then
        if not upd.version and os.time() - ask.checkedAt >= 60 then
            ask.checkedAt = os.time()
            net.send("update", "check")
        end
        lobby.refresh()
        drafts.name = lobby.playerName
        net.send("steam", "lanip")
        -- Asked here too: the answer adds a row to Options, which moved the page as it was opened.
        if not upd.channel then net.send("update", "channel") end
    elseif p == "join" then
        lobby.refresh()
        drafts.name = lobby.playerName
        drafts.manual = lobby.loadLastIp()
    elseif p == "options" then
        lobby.refresh()
        net.send("update", "channel")
    elseif p == "mods" then modsync.requestCatalog() end
end

local function entries()
    local e = {}
    -- help: a text key shown in the help column while the row is hovered.
    local function add(text, fn, help) e[#e + 1] = { text = text, fn = fn, help = help } return e[#e] end
    local function box(key, hint, max, help, focus) e[#e + 1] = { box = key, text = "[box]" .. key, hint = hint, max = max, help = help, focus = focus } end
    local function choice(text, opts, value, fn, help) e[#e + 1] = { kind = "list", text = text, opts = opts, value = value, fn = fn, help = help } end
    local function check(text, value, fn, help) e[#e + 1] = { kind = "check", text = text, value = value, fn = fn, help = help } return e[#e] end
    local function back(p) add(T("back"), go(p), "help_back") end
    local function cancel(p) return add(T("cancel"), go(p), "help_cancel") end
    local function nameBox() box("name", "player_hint", 30, "help_player_name") end
    -- The mods of the host are a question, so it is answerable while the join
    -- still runs: that is exactly when the host asks.
    if page == "modsync" then
        for _, line in ipairs(modsync.lines()) do add(line, false) end
        if modsync.pending() then
            add(T("mods_install"), function() modsync.accept() page = "join" end, "help_mods_install")
            add(T("mods_decline"), function()
                modsync.decline()
                if lobby.canCancel() then lobby.cancelJoin() end
                page = "join"
            end, "help_mods_decline").withPrev = true
        elseif modsync.toRestart() then
            add(T("mods_restart"), restartGame, "help_restart")
        end
        back("join")
        return e
    end
    -- Joining (also after following the host out of a world) waits until the
    -- host answers, however long; only a way out is offered meanwhile.
    if lobby.isConnecting() then
        add(lobby.statusText() ~= "" and lobby.statusText() or T("joining"), false)
        if modsync.pending() or modsync.busy() then
            add(modsync.summary(), modsync.pending() and function() page = "modsync" end or false, "help_mods_install")
        end
        if modsync.toRestart() then add(T("mods_restart"), restartGame, "help_restart") end
        if lobby.canCancel() then add(T("cancel"), function() lobby.cancelJoin() page = "join" end, "help_cancel_join") end
        return e
    end
    local function openReport(which, back)
        return function() drafts.report, reportWhich, reportBack = "", which, back bugreport.reset() page = "report" end
    end
    if page == "main" then return e end
    if page == "updateask" then
        add(T("update_ask", upd.version), false)
        add(T("update_yes", upd.version), function()
            ask.install = true
            if upd.ready then ask.quit = true elseif not upd.pct then startDownload() end
            page = "host"
        end, "help_update_yes")
        add(T("update_no"), function() ask.declined = upd.version page = "host" end, "help_update_no").withPrev = true
        return e
    end
    -- On Host and Join as well as Options (user 2026-12-17).
    local function reportEntry(backTo)
        if bugreport.disabled() then return end
        local who = bugreport.asks()
        if who then add(T("logs_ask", who), function() logsBack = backTo page = "logsask" end, "help_logs_ask") end
        local which = bugreport.which()
        local label = which == "now" and "report_bug" or bugreport.pendingCrash and "report_crash" or "report_last"
        add(T(label), openReport(which, backTo), "help_report")
    end
    local function statusLine()
        local status = lobby.statusText()
        if friends.message then status = friends.message end
        if lobby.versionWarning then add(lobby.versionWarning, false) end
        if status ~= "" or lobby.modWarning then
            add((lobby.modWarning and T("mods_differ", lobby.modWarning) or status), false)
        end
    end
    if page == "host" then
        nameBox()
        updateEntry(add)
        local slot = chosenSlot()
        add(T("save_pick", slotText(slot)), go("saves"), "help_pick_save")
        local mode = (lobby.noSteam or hostNet == 2) and "lan" or "online"
        if not lobby.noSteam then
            choice(T("net_h"), { { 1, T("net_steam") }, { 2, T("net_lan") } }, hostNet, function(v)
                hostNet = v
                if v == 2 then net.send("steam", "lanip") end
            end, "help_network")
        end
        -- What the friend needs: the Steam invite code, or this computer's LAN address.
        local invite = mode == "lan" and (lobby.lanIps ~= "" and lobby.lanIps or "…") or (lobby.code or "…")
        e[#e + 1] = { kind = "invite", text = "[invite]" .. invite, value = invite, help = "help_invite", helpCopy = "help_copy",
            fn = function()
                if mode == "lan" then
                    local first = (lobby.lanIps or ""):match("^[^,]+")
                    if first then
                        net.send("steam", "cliptext", first)
                        copiedUntil = os.time() + 4
                    end
                else
                    lobby.copyInvite()
                    copiedUntil = os.time() + 4
                end
            end, copy = copyLabel() }
        local name = "Slot" .. slot
        local exists = slotWorld(slot) ~= nil
        add(T("host_start"), function()
            if not exists then return lobby.newWorld(name, mode) end
            if lobby.newerAutosave(slotWorld(slot).name) then page = "newer" return end
            lobby.host(slotWorld(slot).name, mode)
        end, "help_host_start")
        reportEntry("host")
        statusLine()
    elseif page == "newer" then
        -- The world was played after the slot was last saved (report 20261224-123811-e985).
        local w = slotWorld(chosenSlot())
        local auto = w and lobby.newerAutosave(w.name)
        if not auto then page = "host" return entries() end
        local mode = (lobby.noSteam or hostNet == 2) and "lan" or "online"
        add(T("newer_question"), false, "help_newer")
        add(T("newer_auto", stamp(auto.time)), function() page = "host" lobby.host(auto.name, mode) end, "help_newer")
        add(T("newer_slot", stamp(w.time)), function() page = "host" lobby.host(w.name, mode) end, "help_newer")
        cancel("host")
    elseif page == "saves" then
        -- Ten numbered slots like singleplayer (user 2026-11-20); a slot is the
        -- world named Slot<n>. Picking one returns to Host (user 2026-12-13).
        local cur = chosenSlot()
        for i = 1, SLOTS do
            add((i == cur and "» " or "") .. slotText(i), function() hostSlot = i page = "host" end,
                slotWorld(i) and "help_pick_slot" or "help_pick_new")
        end
        back("host")
    elseif page == "join" then
        nameBox()
        updateEntry(add)
        if modsync.pending() or modsync.busy() then
            add(modsync.summary(), modsync.pending() and function() page = "modsync" end or false, "help_mods_install")
        elseif modsync.notice() then
            -- The join is cancelled after a declined sync: say why it is over.
            add(T(modsync.notice()), false)
        end
        if modsync.toRestart() then add(T("mods_restart"), restartGame, "help_restart") end
        -- Hosts that can be joined now are green (user 2026-12-13).
        local shown = 0
        for _, l in ipairs(lobby.lanList()) do
            local addr = l.addr
            add(T("join_lan", l.world, l.name) .. "  " .. addr:gsub(":%d+$", ""), function() lobby.join("lan:" .. addr) end, "help_join_lan").green = true
            shown = shown + 1
        end
        for _, f in ipairs(friends.list()) do
            if f.state == "ok" and shown < MAX_LIST * 2 then
                local id = f.id
                if friends.online(f) and f.mode == "host" then
                    add(T("join_server", f.world or "", f.name), function() lobby.join(id) end, "help_join_server").green = true
                elseif friends.online(f) then
                    add(friendText(f), false, "help_friend_online").green = true
                else
                    add(friendText(f), false, "help_friend_offline")
                end
                shown = shown + 1
            end
        end
        if shown == 0 then add(T("no_hosts"), false, "help_no_hosts") end
        box("manual", "join_hint", 80, "help_join_manual")
        add(T("connect"), function() lobby.joinText(typed("manual")) end, "help_connect")
        reportEntry("join")
        statusLine()
    elseif page == "options" then
        add(T("manage_saves"), go("manage"), "help_manage_saves")
        -- The host's settings: used when this player hosts; a guest plays with the host's choices.
        for _, d in ipairs(options.DEFS) do
            if d.hidden then goto nextDef end
            local key = d.key
            local opts = {}
            for _, v in ipairs(d.values) do opts[#opts + 1] = { v, options.valueText(key, v) } end
            choice(T(d.header), opts, options.get(key), function(v) options.set(key, v) end, d.help)
            ::nextDef::
        end
        for _, r in ipairs(friends.requests()) do
            local id = r.id
            add(T("approve", r.name), function() friends.approve(id) end, "help_approve")
            add(T("decline", r.name), function() friends.decline(id) end, "help_decline").withPrev = true
        end
        local list = friends.list()
        if #list == 0 then add(T("no_friends_yet"), false, "help_add_friend") end
        for i, f in ipairs(list) do
            if i > MAX_LIST * 2 then break end
            local id = f.id
            local row = add(friendText(f), function() selectedFriend = id page = "friend" end, "help_friend_entry")
            row.key = id           -- the same friend with a new status stays the same row
            row.green = friends.online(f) and f.state == "ok"
        end
        add(T("add_friend"), function() drafts.friend = "" page = "addfriend" end, "help_add_friend")
        -- coopnet answers only when the updater is on; not offered during a download.
        if upd.channel and not upd.pct then
            choice(T("update_channel"), { { 1, T("channel_stable") }, { 2, T("channel_nightly") } },
                upd.channel == "nightly" and 2 or 1, setChannel, "help_update_channel")
        end
        checkEntry(add)
        reportEntry("options")
        local v = add(T("version_line", RELEASE), false, "help_version")
        if CHANGELOG then v.helpText = T("help_version") .. "\n\n" .. CHANGELOG end
        statusLine()
    elseif page == "manage" then
        for i = 1, SLOTS do
            local w = slotWorld(i)
            if w then
                local wn = w.name
                add(slotText(i), function() selected, worldBack = wn, "manage" page = "world" end, "help_slot")
            end
        end
        if #lobby.autosaves() > 0 then add(T("autosaves"), go("autos"), "help_autosaves") end
        local others = 0
        for _, w in ipairs(lobby.worlds) do
            if not slotOf(w.name) and not lobby.isAuto(w.name) then others = others + 1 end
        end
        if others > 0 then add(T("other_worlds"), go("archive"), "help_other_worlds") end
        add(T("import"), go("import"), "help_import")
        statusLine()
        back("options")
    elseif page == "mods" then
        add(T("mods_hint"), false, "help_mods")
        local list = modsync.catalog()
        if not list then
            add(T("mods_loading"), false)
        elseif #list == 0 then
            add(T("mods_none"), false, "help_mods")
        else
            for _, m in ipairs(list) do
                local name = m.name
                local c = check(modsync.label(name) .. (m.version ~= "" and ("  v" .. m.version) or ""), modsync.ticked(name),
                    function(on) if modsync.ticked(name) ~= on then modsync.toggle(name) end end, "help_mods")
                local about = {}
                if m.version ~= "" then about[#about + 1] = "v" .. m.version end
                if (m.url or "") ~= "" then about[#about + 1] = m.url end
                if #about > 0 then c.helpText = T("help_mods") .. "\n\n" .. table.concat(about, "\n") end
            end
        end
        if modsync.applied() and not modsync.changed() then
            add(T("mods_restart"), restartGame, "help_restart")
        elseif modsync.changed() then
            add(T("mods_apply"), function() modsync.apply() end, "help_mods_apply")
        end
    elseif page == "report" then
        box("report", "report_hint", reportbox.MAX, "help_report", true)
        check(T("report_dumps"), bugreport.dumps, function(on) bugreport.dumps = on end, "help_report_dumps")
        if bugreport.status() ~= "" then add(bugreport.status(), false) end
        if bugreport.canSend() then add(T("send"), function() bugreport.send(reportWhich, typed("report")) end, "help_send") end
        if reportWhich == "last" and bugreport.pendingCrash then
            add(T("dont_send"), function() bugreport.dismiss() page = reportBack end, "help_dont_send")
        end
        back(reportBack)
    elseif page == "logsask" then
        local who = bugreport.asks()
        if not who then page = logsBack return entries() end
        add(T("logs_ask", who), false, "help_logs_ask")
        add(T("logs_yes"), function() bugreport.answer(true) page = logsBack end, "help_logs_ask")
        add(T("logs_no"), function() bugreport.answer(false) page = logsBack end, "help_logs_ask").withPrev = true
        back(logsBack)
    elseif page == "autos" then
        for _, w in ipairs(lobby.autosaves()) do
            local name = w.name
            add(lobby.displayName(name), function() selected, worldBack = name, "autos" page = "world" end, "help_autosave_entry")
        end
        back("manage")
    elseif page == "addfriend" then
        box("friend", "id_hint", 80, "help_add_friend", true)
        add(T("add"), function() friends.add(typed("friend")) drafts.friend = "" page = "options" end, "help_add_friend")
        back("options")
    elseif page == "friend" then
        -- A friend hosting can be joined or removed; otherwise the click asks
        -- whether to remove.
        local f = selectedFriend and friends.entries[selectedFriend]
        if not f then page = "options" return entries() end
        local id = f.id
        if f.state == "ok" and friends.online(f) and f.mode == "host" then
            add(T("join_server", f.world or "", f.name), function() lobby.join(id) end, "help_join_server").green = true
            add(T("remove_friend", f.name), go("confirmfriend"), "help_remove_friend")
            back("options")
        else
            add(T("remove_question", f.name), false)
            add(T("confirm_remove", f.name), function() friends.remove(id) selectedFriend = nil page = "options" end, "help_remove_friend")
            cancel("options").withPrev = true
        end
    elseif page == "confirmfriend" then
        local f = selectedFriend and friends.entries[selectedFriend]
        if not f then page = "options" return entries() end
        local id = f.id
        add(T("confirm_remove", f.name), function() friends.remove(id) selectedFriend = nil page = "options" end, "help_remove_friend")
        cancel("friend").withPrev = true
    elseif page == "rename" then
        box("rename", "name_hint", 40, "help_rename", true)
        local old = selected
        add(T("save_name"), function()
            if lobby.renameWorld(old, typed("rename")) then page = "manage" end
        end, "help_rename")
        cancel("world").withPrev = true
    elseif page == "archive" then
        local shown = 0
        for _, w in ipairs(lobby.worlds) do
            if not slotOf(w.name) and not lobby.isAuto(w.name) and shown < MAX_LIST * 2 then
                shown = shown + 1
                add(w.name .. "\n" .. lobby.savedLine(w), function() selected, worldBack = w.name, "archive" page = "world" end, "help_slot")
            end
        end
        if shown == 0 then add(T("no_worlds"), false) end
        back("manage")
    elseif page == "world" then
        local name = selected
        local shown = lobby.displayName(name)
        if not lobby.noSteam then add(T("play_online", shown), function() lobby.host(name, "online") end, "help_play_online") end
        add(T("play_lan", shown), function() lobby.host(name, "lan") end, "help_play_lan")
        if not slotOf(name) then
            local free = firstFreeSlot()
            if free then
                add(T("to_slot", free), function() if lobby.renameWorld(name, "Slot" .. free) then page = "manage" end end, "help_to_slot")
            end
            if not lobby.isAuto(name) then add(T("rename"), function() drafts.rename = name page = "rename" end, "help_rename") end
        end
        add(T("delete", shown), go("confirm"), "help_delete")
        back(worldBack or "manage")
    elseif page == "confirm" then
        local name = selected
        add(T("confirm_delete", lobby.displayName(name)), function() lobby.deleteWorld(name) page = worldBack or "manage" end, "help_delete")
        cancel("world").withPrev = true
    elseif page == "import" then
        for _, s in ipairs(lobby.spSlots) do
            add(T("slot", s.index, stamp(s.time)), function() lobby.import(s.index) page = "manage" end, "help_import")
        end
        if #lobby.spSlots == 0 then add(T("no_worlds"), false, "help_import") end
        back("manage")
    end
    return e
end

local function signature(list)
    local t = { page }
    for _, x in ipairs(list) do t[#t + 1] = x.text .. (x.kind and ("=" .. tostring(x.value)) or "") end
    return table.concat(t, "\n")
end

-- What a page is built of. The same rows with another text or value are changed where they
-- stand (freshen): picking a setting took the whole page away and drew it again. A button
-- that does something else is another row: the release of a long press on "Apply" would
-- have been taken for a press on "Restart game", drawn on the same button.
local rowAt = {}            -- place in the list -> { a = address, text = shown }
local function shape(list)
    local t = { page }
    for _, x in ipairs(list) do
        local r = { x.kind or x.box or "button", tostring(x.withPrev), tostring(x.fn and true), tostring(x.green and true),
            tostring(x.max), tostring(x.hint), tostring(x.help) }
        if x.key then r[#r + 1] = x.key
        elseif not x.box and x.kind ~= "invite" and (x.kind or x.fn) then r[#r + 1] = x.text end
        for _, o in ipairs(x.opts or {}) do r[#r + 1] = tostring(o[1]) .. "=" .. o[2] end
        t[#t + 1] = table.concat(r, "|")
    end
    return table.concat(t, "\n")
end

-- Created buttons start with class defaults; the menu's buttons were set up in
-- the designer. The widget applies these settings when its Slate widget is
-- built (PreConstruct), so they are copied before the button is added.
local LOOK = {
    "bShowBackground", "bOverrideAlignment", "MainTextHorizontalAlingment", "MainTextVerticalAlingment",
    "RootPanelHorizontalAlingment", "RootPanelVerticalAlingment",
    "bOverrideHeaderSizeRule", "bOverrideHeaderSizeRuleFill", "bOverrideHeaderSize", "HeaderSizeBoxMinWidth",
    "HeaderSizeBoxHorizontalAlingment", "bOverrideValueSizeRule", "bOverrideValueSizeRuleFill",
    "bOverrideValueSize", "ValueSizeBoxMinWidth", "ValueSizeBoxHorizontalAlingment",
    "bOverrideRootSize", "WidthOverride", "HeightOverride", "MinDesiredWidth", "MinDesiredHeight",
    "MaxDesiredWidth", "MaxDesiredHeight", "MinAspectRatio", "MaxAspectRatio",
    "bOverrideMainFont", "MainFontOverrideSize", "bOverrideMainFontPadding", "MainFontOverridePadding",
    "bOverrideMainFontTransformPolicy", "MainFontTextTransformPolicy",
    "bCanFocus", "bCanHover", "bFocusOnHover", "bCanSelect", "bFocusOnSelect", "bFocusOnActivation",
    "FocusableSoundData", "ActivateAnimData", "FocusAnimData", "HoverAnimData", "SelectAnimData",
    "LeftMouseActivation", "PrimaryActionActivation", "bAutoBindToOwningMenuWidget",
}

local function copyLook(from, to, quiet)
    for _, k in ipairs(LOOK) do
        local ok, err = pcall(function() to[k] = from[k] end)
        if not ok and not quiet then log("meny: kan inte kopiera %s: %s", k, tostring(err)) end
    end
end

M.copyLook = function(from, to) copyLook(from, to) end

local function slotOf(w)
    local s = w.Slot
    return { Padding = s.Padding, H = s.HorizontalAlignment, V = s.VerticalAlignment, Size = s.Size }
end

local function applySlot(slot, src)
    if not (slot and slot:IsValid() and src) then return end
    pcall(function() slot:SetPadding(src.Padding) end)
    pcall(function() slot:SetHorizontalAlignment(src.H) end)
    pcall(function() slot:SetVerticalAlignment(src.V) end)
    pcall(function() slot:SetSize(src.Size) end)
end

-- UMG has no insert, so the game's buttons from Options down are taken out
-- and put back after ours, which puts the Multiplayer button just above Options.
local function renderMain(menu)
    stillPlace = hoverWas and addrPlace[hoverWas]
    stillAt = stillPlace and mousePos()
    placeAddr, addrPlace = {}, {}
    local root = buttonPanel(menu)
    for _, w in ipairs(children(root)) do
        local a = w:GetAddress()
        if ours[a] ~= nil then
            w:RemoveFromParent()
            ours[a] = nil
        else
            if origVis[a] == nil then origVis[a] = w:GetVisibility() end
            w:SetVisibility(origVis[a])
        end
    end
    local tail = {}
    local okO, opt = pcall(function() return menu.OptionsBtn end)
    local optAddr = okO and opt and opt:IsValid() and opt:GetAddress()
    local moving = false
    for _, w in ipairs(children(root)) do
        if w:GetAddress() == optAddr then moving = true end
        if moving then tail[#tail + 1] = { w = w, slot = slotOf(w) } end
    end
    for _, t in ipairs(tail) do root:RemoveChild(t.w) end
    -- No OwningPlayer: then the menu's WidgetTree becomes the outer, as for the game's own buttons,
    -- and the button binds to the menu, which is what gamepad navigation goes by (GitHub #18).
    local btn = StaticFindObject(WBL):Create(menu, StaticFindObject(BTN_CLASS), nil)
    if btn and btn:IsValid() then
        -- Bound to the menu (copied from NewBtn) so a controller can step to it; unbound,
        -- the controller skipped it (NosYaMx, 0.2.73). The menu's own handler then also opens
        -- the hidden Developer maps dialog, which shutCheat closes again.
        copyLook(menu.NewBtn, btn)
        applySlot(root:AddChild(btn), slotOf(menu.NewBtn))
        btn:SetText(FText(T("multiplayer")), 0)
        btn:SetVisibility(VISIBLE)
        local a = btn:GetAddress()
        ours[a] = function() openTab("host") end
        placeAddr[1], addrPlace[a] = a, 1
        mpAddr = a
    end
    for _, t in ipairs(tail) do applySlot(root:AddChild(t.w), t.slot) end
end

local LIST_CLASS = "/Game/UI/Focusable/BP_FocusableListBox.BP_FocusableListBox_C"
local CHECK_CLASS = "/Game/UI/Focusable/BP_FocusableCheckBox.BP_FocusableCheckBox_C"

-- The parts of the Options window that belong to the game's settings: their buttons
-- and every setting on the pages we use. The game shows some of them
-- again by itself (Apply after a change), so this runs at every redraw.
local function hideGameParts(d)
    for _, f in ipairs({ "DefaultsBtn", "RevertBtn", "ApplyBtn" }) do
        pcall(function() d[f]:GetParent():SetVisibility(COLLAPSED) end)
    end
    for i = 1, #TABS do
        local p = listPanel(d, i)
        if p then
            for _, w in ipairs(children(p)) do
                if ours[w:GetAddress()] == nil then w:SetVisibility(COLLAPSED) end
            end
        end
    end
end

local function detailsWidget(d)
    local ok, w = pcall(function() return d.OptionDetailsWidget end)
    if ok and w and w:IsValid() then return w end
    ok, w = pcall(function() return d.DetailsRootSB:GetChildAt(0):GetChildAt(1) end)
    if ok and w and w:IsValid() then return w end
end

-- The help column on the right, as the game's Options has it: the hovered row's name and
-- what it does. The game writes its own text there when focus moves, so it is checked
-- again at every look and put back.
local function showHelp(d, info)
    if not info then return end
    if showInfo(info) then return end
    -- The game collapses the column when focus is on something it has no details for,
    -- such as a text box. Showing it again fought the game every tick and the window
    -- jumped between two widths (GitHub #15, 2026-12-14), so the game decides.
    local w = detailsWidget(d)
    if not w then return end
    pcall(function()
        if w.HeaderTB:GetText():ToString() ~= info.title then w.HeaderTB:SetText(FText(info.title)) end
        if w.DescriptionTB:GetText():ToString() ~= info.text then w.DescriptionTB:SetText(FText(info.text)) end
    end)
    for _, f in ipairs({ "DetailsRTB", "ChangedRoot", "MotionComfortPreview" }) do
        pcall(function()
            if tostring(w[f]:GetVisibility()) ~= "1" then w[f]:SetVisibility(COLLAPSED) end
        end)
    end
end

local function labelTabs(d)
    local reqs = #friends.requests()
    for i, tab in ipairs(children(d.RootTabControl.ButtonRootPanel)) do
        local t = TABS[i]
        if t then
            local text = (i == 3 and reqs > 0) and (T(t.key) .. " (" .. reqs .. ")") or T(t.key)
            pcall(function() tab:SetText(FText(text), 0) end)
        else
            tab:SetVisibility(COLLAPSED)
        end
    end
end

-- The game's settings on the Game page are the look our widgets copy: created widgets
-- start with class defaults and come out narrow (bench 2026-12-13).
local function template(d, field)
    local ok, w = pcall(function() return d.BP_Options_Game[field] end)
    if ok and w and w:IsValid() then return w end
end

local function infoFor(x, title, key)
    return { title = title, text = (key == x.help and x.helpText) or T(key) }
end

-- New texts, values and actions for the rows already on the page. False: a row is missing.
local function freshen(menu, d, list)
    local byAddr = {}
    for _, w in ipairs(ourChildren(menu)) do byAddr[w:GetAddress()] = w end
    for i in ipairs(list) do
        if not (rowAt[i] and byAddr[rowAt[i].a]) then return false end
    end
    for i, x in ipairs(list) do
        local a, w = rowAt[i].a, byAddr[rowAt[i].a]
        if x.kind == "list" or x.kind == "check" then
            local v = values[a]
            local value = x.value
            if x.kind == "check" then value = x.value and true or false end
            v.fn = x.fn
            if v.value ~= value then
                v.value = value
                if x.kind == "list" then w:SetSelectedByValue(value) else w:SetIsChecked(value, false) end
            end
        elseif x.kind == "invite" then
            if rowAt[i].text ~= x.text then w:SetEditTextNoDelegate(FText(x.value)) end
            if rowAt[i].copy then ours[rowAt[i].copy] = x.fn end
        elseif not x.box then
            if rowAt[i].text ~= x.text then w:SetText(FText(x.text), 0) end
            ours[a] = x.fn or false
        end
        rowAt[i].text = x.text
        if helpOf[a] and x.help and not x.box and x.kind ~= "invite" then
            local was = helpOf[a]
            helpOf[a] = infoFor(x, x.text, x.help)
            if win.help == was then win.help = helpOf[a] end
        end
    end
    -- The game shows its Apply button again after a change.
    hideGameParts(d)
    labelTabs(d)
    showHelp(d, win.help)
    return true
end

local function renderWindow(d, list, tab)
    rowAt = {}
    labelTabs(d)
    local function forget(w)
        local a = w:GetAddress()
        if rows[a] then
            for _, c in ipairs(children(w)) do forget(c) end
            rows[a] = nil
        end
        ours[a], values[a], helpOf[a] = nil, nil, nil
    end
    for _, p in ipairs({ listPanel(d, 1), listPanel(d, 2), listPanel(d, 3), listPanel(d, 4), listPanel(d, 5) }) do
        for _, w in ipairs(children(p)) do
            if ours[w:GetAddress()] ~= nil then
                forget(w)
                w:RemoveFromParent()
            end
        end
    end
    infoCol = {}
    hideGameParts(d)
    local panel = listPanel(d, tab)
    if not panel then log("meny: ingen sida för flik %s", tostring(tab)) return end
    local owner = d[TAB_PAGES[tab]]
    local wbl = StaticFindObject(WBL)
    local tplList, tplCheck = template(d, "Autosave"), template(d, "AutoPickup")
    local function make(path, look, header, parent, size)
        local w = wbl:Create(owner, StaticFindObject(path), nil)
        if not (w and w:IsValid()) then log("meny: kunde inte skapa %s", path) return nil end
        if look then copyLook(look, w, true) end
        local slot = (parent or panel):AddChild(w)
        local src = look and slotOf(look)
        if src and size then src.Size = size end
        applySlot(slot, src)
        -- The game's settings show their name from Text, not Header (bench 2026-12-13).
        if header then pcall(function() w:SetText(FText(header), 0) end) end
        w:SetVisibility(VISIBLE)
        return w
    end
    placeAddr, addrPlace = {}, {}
    boxes = {}
    win.help = nil
    local function help(w, x, title, key)
        key = key or x.help
        if not (w and key) then return end
        local info = infoFor(x, title, key)
        helpOf[w:GetAddress()] = info
        win.help = win.help or info
    end
    -- The page as two halves (user 2026-12-20): every button in the left column, one info
    -- column filling the right with the hovered or pressed row's name and text.
    local function newWidget(cls)
        return StaticConstructObject(StaticFindObject(cls), owner.WidgetTree, 0, 0, 0, nil, false, false, nil)
    end
    local function mine(w, isRow)
        local a = w:GetAddress()
        ours[a] = false
        if isRow then rows[a] = true end
    end
    local outer = panel
    local okSplit, errSplit = pcall(function()
        local split, left, right = newWidget("/Script/UMG.HorizontalBox"), newWidget("/Script/UMG.VerticalBox"), newWidget("/Script/UMG.VerticalBox")
        local header, text = newWidget("/Script/UMG.TextBlock"), newWidget("/Script/UMG.TextBlock")
        applySlot(outer:AddChild(split), tplList and slotOf(tplList))
        mine(split, true)
        local ls = split:AddChild(left)
        ls:SetSize({ SizeRule = 1, Value = 1 })
        mine(left, true)
        local rs = split:AddChild(right)
        rs:SetSize({ SizeRule = 1, Value = 1 })
        rs:SetPadding({ Left = 32, Top = 4, Right = 16, Bottom = 0 })
        mine(right, true)
        right:AddChild(header)
        local ts = right:AddChild(text)
        pcall(function() ts:SetPadding({ Left = 0, Top = 10, Right = 0, Bottom = 0 }) end)
        mine(header) mine(text)
        local dw = detailsWidget(d)
        for _, pair in ipairs({ { header, "HeaderTB" }, { text, "DescriptionTB" } }) do
            local tb, from = pair[1], pair[2]
            tb:SetAutoWrapText(true)
            pcall(function() tb:SetFont(dw[from].Font) end)
            pcall(function() tb:SetColorAndOpacity(dw[from].ColorAndOpacity) end)
        end
        infoCol = { header = header, text = text }
        panel = left
    end)
    if not okSplit then
        log("meny: ingen tvådelning (%s), en kolumn", tostring(errSplit))
        infoCol, panel = {}, outer
    end
    -- Two buttons that belong together (Approve/Decline, Delete/Cancel) share one row of
    -- the left half (user 2026-12-20).
    local function pairRow()
        local row
        pcall(function()
            local hb = newWidget("/Script/UMG.HorizontalBox")
            if hb and hb:IsValid() then
                applySlot(panel:AddChild(hb), tplList and slotOf(tplList))
                mine(hb, true)
                row = hb
            end
        end)
        return row
    end
    local function textBox(x, parent, size)
        if x.box == "report" then
            local b = reportbox.create(owner, owner.WidgetTree, T(x.hint))
            if b then
                applySlot(panel:AddChild(b), tplList and slotOf(tplList))
                ours[b:GetAddress()] = false
                return b
            end
            log("meny: flerradsrutan gick inte att skapa, spelets ruta används")
        end
        local b = make(BOX_CLASS, tplList, nil, parent, size)
        if not b then return nil end
        pcall(function() b.MaxTextLength = x.max or 40 end)
        pcall(function() b:SetHintText(FText(T(x.hint or "name_hint"))) end)
        ours[b:GetAddress()] = false
        return b
    end
    local row
    for i, x in ipairs(list) do
        if not x.withPrev then row = nil end
        if x.box then
            local b = textBox(x)
            if b then
                if x.box == "report" then
                    pcall(function() reportbox.inner(b):SetText(FText(drafts.report or "")) end)
                else
                    pcall(function() b:SetEditTextNoDelegate(FText(drafts[x.box] or "")) end)
                end
                boxes[x.box] = b:GetAddress()
                rowAt[i] = { a = b:GetAddress(), text = x.text }
                if x.focus then focusKey = x.box end
                help(b, x, T(x.hint or "name_hint"))
            end
        elseif x.kind == "invite" then
            -- The invite text and Copy side by side (user 2026-12-13); stacked if no row can be made.
            local row
            pcall(function()
                local hb = StaticConstructObject(StaticFindObject("/Script/UMG.HorizontalBox"), owner.WidgetTree, 0, 0, 0, nil, false, false, nil)
                if hb and hb:IsValid() then
                    applySlot(panel:AddChild(hb), tplList and slotOf(tplList))
                    row = hb
                end
            end)
            if row then
                local a = row:GetAddress()
                rows[a], ours[a] = true, false
            else
                log("meny: ingen rad för inbjudan, staplar")
            end
            local b = textBox({ max = 200, hint = "invite_h" }, row, row and { SizeRule = 1, Value = 1 })
            if b then
                pcall(function() b:SetEditTextNoDelegate(FText(x.value)) end)
                pcall(function() b.EditableTextBox:SetIsReadOnly(true) end)
                rowAt[i] = { a = b:GetAddress(), text = x.text }
                help(b, x, T("invite_h"))
            end
            local c = make(BTN_CLASS, tplList, nil, row, row and { SizeRule = 0, Value = 1 })
            if c then
                c:SetText(FText(x.copy), 0)
                ours[c:GetAddress()] = x.fn
                if rowAt[i] then rowAt[i].copy = c:GetAddress() end
                help(c, x, x.copy, x.helpCopy)
            end
        elseif x.kind == "list" then
            local w = make(LIST_CLASS, tplList, x.text)
            if w then
                for _, o in ipairs(x.opts) do pcall(function() w:AddOptionK2(FText(o[2]), o[1]) end) end
                pcall(function() w:SetSelectedByValue(x.value) end)
                local a = w:GetAddress()
                ours[a] = false
                values[a] = { get = function(v) return v:GetSelectedValue() end, value = x.value, fn = x.fn }
                rowAt[i] = { a = a, text = x.text }
                help(w, x, x.text)
            end
        elseif x.kind == "check" then
            local w = make(CHECK_CLASS, tplCheck, x.text)
            if w then
                pcall(function() w:SetIsChecked(x.value and true or false, false) end)
                local a = w:GetAddress()
                ours[a] = false
                values[a] = { get = function(v) return v:IsChecked() end, value = x.value and true or false, fn = x.fn }
                rowAt[i] = { a = a, text = x.text }
                help(w, x, x.text)
            end
        else
            local nxt = list[i + 1]
            if not row and nxt and nxt.withPrev and not (nxt.box or nxt.kind) then row = pairRow() end
            local w = make(BTN_CLASS, tplList, nil, row, row and { SizeRule = 1, Value = 1 })
            if w then
                w:SetText(FText(x.text), 0)
                ours[w:GetAddress()] = x.fn or false
                rowAt[i] = { a = w:GetAddress(), text = x.text }
                help(w, x, x.text)
                if x.green then
                    pcall(function() w.MainTB:SetColorAndOpacity({ SpecifiedColor = { R = 0.3, G = 0.9, B = 0.35, A = 1 }, ColorUseRule = 0 }) end)
                end
            end
        end
    end
    showHelp(d, win.help)
end

local function onActivated(widget)
    local ok, a = pcall(function()
        local w = widget:get()
        return type(w) == "userdata" and w:IsValid() and w:GetAddress()
    end)
    if ok and a and ours[a] ~= nil then addClick(a, "händelse") end
end

-- Developer maps opens inside the press itself (see renderMain) and shutCheat closes it a
-- tick later; unseen from the start it never flashes by.
local function afterActivated(ctx, widget)
    pcall(onActivated, type(widget) == "userdata" and widget or ctx)
    local pressed = false
    -- After a call the second value can be what it returned instead of a button.
    for _, w in ipairs({ ctx, type(widget) == "userdata" and widget or nil }) do
        local ok, a = pcall(function() local o = w:get() return type(o) == "userdata" and o:GetAddress() end)
        pressed = pressed or ok and a == mpAddr
    end
    if not (pressed and mpAddr) then return end
    for _, w in ipairs(FindAllOf("BP_Dialog_Cheat_Maps_C") or {}) do
        if w:IsValid() and isLive(w) then w:SetRenderOpacity(0) end
    end
end

local function hook()
    if hooked then return end
    hooked = true
    local okL, l = pcall(function()
        return StaticFindObject("/Script/Engine.Default__KismetInternationalizationLibrary"):GetCurrentLanguage():ToString()
    end)
    log("spelets språk: %s", okL and l or ("okänt: " .. tostring(l)))
    local paths = {
        "/Script/Voyage.VoyageBaseMenuUserWidget:OnMenuButtonActivation",
        "/Script/Voyage.VoyageFocusableButtonWidget:Click",
        -- Bound to the inner button's OnClicked: fires on the click event itself. Under ProtoInput (split
        -- screen) press and release can land in the same frame, so polling the button state misses them.
        "/Script/Voyage.VoyageFocusableButtonWidget:SubBtnClicked",
    }
    for _, path in ipairs(paths) do
        local ok, err = pcall(RegisterHook, path,
            function(ctx, widget) if widget then pcall(onActivated, widget) else pcall(onActivated, ctx) end end,
            function(ctx, widget) pcall(afterActivated, ctx, widget) end)
        log("menyhook %s: %s", path, ok and "ok" or tostring(err))
    end
end

-- Fallback when the game never reports a click on an added button: a left
-- mouse press while one of ours is hovered.
local function pollMouse(menu)
    local pc = localPC()
    local okD, down = pcall(function() return pc:IsInputKeyDown({ KeyName = FName("LeftMouseButton") }) end)
    down = okD and down
    local hovered
    for _, w in ipairs(ourChildren(menu)) do
        local a = w:GetAddress()
        if ours[a] ~= nil and w:IsHovered() then hovered = a end
        -- The button's own pressed state is read inside the game, so it also works when the mouse
        -- reaches the game through ProtoInput (split screen), where coopnet sees no Windows click.
        if ours[a] then
            local okP, pressed = pcall(function()
                local b = w.SubBtn
                return b and b:IsValid() and b:IsPressed()
            end)
            pressed = okP and pressed or false
            if pressed and not pressedWas[a] then addClick(a, "knapp") end
            pressedWas[a] = pressed
        end
    end
    if stillPlace then
        local p = mousePos()
        if hovered or not (p and stillAt and math.abs(p.X - stillAt.X) < 1 and math.abs(p.Y - stillAt.Y) < 1) then
            stillPlace = nil
        else
            hovered = placeAddr[stillPlace]
        end
    end
    if hovered ~= hoverWas then
        log("meny: hover %s, mus %s", tostring(hovered), tostring(down))
        hoverWas = hovered
        showDesc(hovered)
    end
    if hovered then hoverLast, hoverLastAt = hovered, os.clock() end
    if down ~= mouseWas then log("meny: musknapp %s", tostring(down)) end
    if down and not mouseWas then
        local any = false
        for _, w in ipairs(ourChildren(menu)) do
            local a = w:GetAddress()
            if ours[a] and w:IsHovered() then addClick(a, "mus") any = true end
        end
        local r = not any and recentHover()
        if r and ours[r] then addClick(r, "mus, nyss under") end
    end
    mouseWas = down
end

-- coopnet reports the left mouse button straight from Windows.
function M.handle(msg)
    if msg[1] == "update" then
        local what = msg[3]
        log("uppdatering: %s %s", tostring(what), tostring(msg[4]))
        if what == "available" then upd.version, upd.check = msg[4], nil
        elseif what == "progress" then upd.pct = tonumber(msg[4]) or upd.pct
        elseif what == "ready" then
            upd.ready, upd.pct = true, nil
            if ask.install then ask.quit = true end
        elseif what == "channel" then upd.channel = msg[4]
        elseif what == "latest" then upd.check = "latest"
        elseif what == "unavailable" then upd.check = "unavailable"
        elseif what == "error" and upd.version then upd.failed, upd.pct = true, nil
        end
        return true
    end
    if msg[1] ~= "mouse" then return false end
    -- Clicks only: every press and release over a hovered button filled reports mid-game.
    local h = msg[3] == "1" and recentHover()
    if msg[3] == "1" and (h or mainRendered) then log("meny: mus %s, hover %s", tostring(msg[3]), tostring(h)) end
    if h and ours[h] then addClick(h, "coopnet") end
    return true
end

function M.init(lobbyModule, logFn, localPCFn, friendsModule)
    lobby, log, localPC, friends = lobbyModule, logFn, localPCFn, friendsModule
end

local function activeTab(d)
    local ok, i = pcall(function() return d.WidgetSwitcher:GetActiveWidgetIndex() end)
    return ok and i and i + 1 or nil
end

local function showTab(d, i)
    pcall(function() d.RootTabControl:SetActiveTab(i - 1) end)
    if activeTab(d) ~= i then pcall(function() d.WidgetSwitcher:SetActiveWidgetIndex(i - 1) end) end
end

-- A list box or check box the player changed since the last tick.
local function pollValues(menu)
    for _, w in ipairs(ourChildren(menu)) do
        local v = values[w:GetAddress()]
        if v then
            local ok, now = pcall(v.get, w)
            if ok and now ~= nil and now ~= v.value then
                log("meny: värde %s -> %s", tostring(v.value), tostring(now))
                v.value = now
                local okF, err = pcall(v.fn, now)
                if not okF then log("menyfel: %s", tostring(err)) end
            end
        end
    end
end

-- Opens the Options window for the multiplayer pages, adopts it when it shows, and notices
-- when the player closed it. Returns the window while it is ours and open.
local function window(menu, wanted)
    local d = ownDialog()
    if wanted and not d then
        if win.addr then
            log("meny: rutan stängd")
            win.addr, win.tab, win.sig = nil, nil, nil
            if lobby.isConnecting() and lobby.canCancel() then lobby.cancelJoin() end
            page = "main"
            return nil
        end
        local shown = win.openedAt and shownDialog()
        if shown then
            win.addr, win.openedAt, win.tab, win.sig = shown:GetAddress(), nil, nil, nil
            log("meny: rutan öppen")
            return shown
        end
        if not win.openedAt or os.time() - win.openedAt >= 3 then
            win.openedAt = os.time()
            local ok, err = pcall(function() menu.OptionsBtn:Click() end)
            M.veil(true)
            log("meny: öppnar rutan (%s)", ok and "ok" or tostring(err))
        end
        return nil
    end
    if not wanted then M.veil(false) end
    if not wanted and d then
        pcall(function() d.BackBtn:Click() end)
        win.addr, win.tab, win.sig = nil, nil, nil
        return nil
    end
    return d
end

-- Only live, shown ones: FindAllOf also returns the WidgetTree templates (see isLive).
local function shutCheat()
    local shut = false
    for _, w in ipairs(FindAllOf("BP_Dialog_Cheat_Maps_C") or {}) do
        if w:IsValid() and isLive(w) then
            local okV, inV = pcall(function() return w:IsInViewport() end)
            if okV and inV then
                local okC = pcall(function() w.CancelBtn:Click() end)
                if not okC then pcall(function() w:RemoveFromParent() end) end
                log("meny: Developer maps stängd (%s)", okC and "Cancel" or "ur viewport")
                shut = true
            end
        end
    end
    return shut
end

-- With a real mouse the game opens Developer maps unheard by our hooks, and it was seen until
-- shutCheat found it, up to 0.4 s (user 2026-12-28). Looked for every frame on the title
-- screen: a press is handled before this runs and drawn after it. Set beforehand it does
-- not help: the game sets its opacity to 1 as it opens (bench 2026-12-28, menyblink.lua).
function M.hideCheat()
    for _, w in ipairs(require("native").all("BP_Dialog_Cheat_Maps_C", 0x10) or {}) do
        if w:IsValid() and isLive(w) and w:IsInViewport() and w:GetRenderOpacity() > 0 then
            w:SetRenderOpacity(0)
            cheatScan = -1
            log("meny: Developer maps dold i samma bildruta")
        end
    end
end

local draw
local lastTick = -100

-- A new tab is empty until its page is drawn, and that was looked for four times a second:
-- the page was blank for up to 0.25 s (measured 2026-12-28). Looked for every frame.
function M.watchTab()
    -- Only while the title screen ticks: after a world is loaded its menu is freed memory.
    if os.clock() - lastTick > 0.25 or not (win.addr and win.tab) or lobby.isConnecting() then return end
    for _, d in ipairs(require("native").all("BP_Options_Dialog_C", 0x10) or {}) do
        if d:IsValid() and d:GetAddress() == win.addr and isLive(d) and d:IsInViewport() then
            local cur = activeTab(d)
            if cur and cur ~= win.tab and TABS[cur] and currentMenu and currentMenu:IsValid() then draw(currentMenu) end
            return
        end
    end
end

function M.watchCheat()
    if M.watching then return end
    M.watching = true
    LoopInGameThreadWithDelay(1, function()
        if not mainRendered then M.watching = false return true end
        pcall(M.hideCheat)
        pcall(M.watchTab)
        return false
    end)
end

-- The Multiplayer window: opened or closed as the page asks, and drawn when it differs.
function draw(menu)
    local connecting = lobby.isConnecting()
    local d = window(menu, page ~= "main" or connecting)
    if not d then return end
    local cur = activeTab(d)
    if win.tab and cur and cur ~= win.tab and TABS[cur] and not connecting then
        log("meny: flik %d", cur)
        openTab(TABS[cur].page)
    end
    local want = connecting and 1 or PAGE_TAB[page] or 1
    if cur ~= want then showTab(d, want) end
    win.tab = want
    if focusKey then
        -- Typing goes to the box only once it has keyboard focus.
        local w = boxWidget(menu, focusKey)
        if w and pcall(function() reportbox.inner(w):SetKeyboardFocus() end) then focusKey = nil end
    end
    -- The name is saved as it is typed, on both Host and Join (user 2026-12-13).
    if boxes.name then
        local n = readBox(menu, "name")
        if n:gsub("%s", "") ~= "" and n:gsub("^%s+", ""):gsub("%s+$", "") ~= lobby.playerName then lobby.setPlayerName(n) end
    end
    local list = entries()
    local sig = want .. signature(list)
    if sig ~= win.sig then
        local form = want .. shape(list)
        local okF, same = false, false
        if win.sig and form == win.form then
            okF, same = pcall(freshen, menu, d, list)
            if not okF then log("meny: raderna ritas om: %s", tostring(same)) end
        end
        if not (okF and same) then
            for key in pairs(boxes) do readBox(menu, key) end
            local ok, err = pcall(renderWindow, d, list, want)
            if not ok then log("meny-ritfel: %s", tostring(err)) end
        end
        win.sig, win.form = sig, form
    else
        showHelp(d, win.help)
    end
    M.veil(false)
end

-- Runs on the title screen only.
function M.tick()
    -- The cheat button is hidden, so Developer maps only opens from our Multiplayer button
    -- through the menu's own handler. A controller's A went that way without any click
    -- we heard (NosYaMx, 0.2.76): the dialog is then taken as the click.
    local now = os.clock()
    if now < cheatUntil or now - cheatScan >= 0.25 then
        cheatScan = now
        if shutCheat() and now >= cheatUntil and mpAddr and ours[mpAddr] then addClick(mpAddr, "Developer maps") end
    end
    local menu = findMenu(win.addr ~= nil or win.openedAt ~= nil)
    friends.setActive(menu ~= nil and (page == "join" or page == "options" or page == "friend"))
    if not menu then
        M.veil(false)
        mainRendered, win.addr, win.openedAt, win.tab, win.sig = nil, nil, nil, nil, nil
        return
    end
    hook()
    currentMenu, lastTick = menu, os.clock()
    local q = clicked
    clicked = {}
    local seen = {}
    for _, a in ipairs(q) do
        if not seen[a] and ours[a] then
            seen[a] = true
            local ok, err = pcall(ours[a])
            if not ok then log("menyfel: %s", tostring(err)) end
        end
    end
    pollValues(menu)
    pollMouse(menu)
    if hoverWas and helpOf[hoverWas] and helpOf[hoverWas] ~= win.help then
        win.help = helpOf[hoverWas]
        local d = ownDialog()
        if d then showHelp(d, win.help) end
    end
    if os.clock() - lastCheck < 0.25 and #q == 0 and not win.openedAt then return end
    lastCheck = os.clock()
    if menu:GetAddress() ~= mainRendered then
        local ok, err = pcall(renderMain, menu)
        if not ok then log("meny-ritfel: %s", tostring(err)) end
        mainRendered = menu:GetAddress()
    end
    M.watchCheat()
    if ask.quit then
        ask.quit = false
        quitToInstall()
        return
    end
    if upd.version and upd.version ~= ask.declined and not ask.install and win.addr
        and (page == "host" or page == "join") then
        page = "updateask"
    end
    draw(menu)
end

return M
