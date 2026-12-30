-- The in-game (Esc) menu in multiplayer. The game's Save opens its slot list,
-- which writes singleplayer slots, and Load from file loads a singleplayer
-- world; both are hidden. The host gets Save…, a page with the ten multiplayer
-- slots to save into (user 2026-11-30), and Load world…, the slots and the
-- autosaves. The guest saves nothing: the host's world is the one that counts.
local M = {}
local T = require("text")
local bugreport = require("bugreport")
local reportbox = require("reportbox")
local net = require("net")
local options = require("options")
local notice = require("notice")

local BTN_CLASS = "/Game/UI/Focusable/BP_FocusableButton.BP_FocusableButton_C"
local BOX_CLASS = "/Game/UI/Focusable/BP_FocusableTextBox.BP_FocusableTextBox_C"
local WBL = "/Script/UMG.Default__WidgetBlueprintLibrary"
local RF_CLASS_DEFAULT = 0x10
local VISIBLE, COLLAPSED = 0, 1
local CENTER = 1         -- ETextJustify::Center

local log, localPC, lobby
local doneFor            -- address of the menu we changed
local ours = {}          -- address -> action
local hoverWas, pending
local resultWas, resultAt = nil, 0
local RESULT_SECONDS = 5
-- Load world… opens a page in the same panel listing the multiplayer worlds
-- (user 2026-11-21); picking one loads it and the guest follows.
local page = "main"
local made = {}          -- address -> true for every button the mod put in the panel
local hidden = {}        -- address -> visibility of a game button hidden on the list page
local listSig
local askShown = false       -- the main page shows the question about this player's logs
local boxAddr, focusBox     -- the report text box, while the report page is open
local focusLog = false
local boxLost, boxLen = 0, 0  -- focus losses and text length on the open report page
-- Keys read by coopnet while the report page is open (report efbd 2026-12-05: the box
-- had the focus at each click but lost it every tick and took no keys). Used only
-- while the game itself puts nothing in the box.
local typingSent, keyQueue, gameTyped = false, {}, false
local KEY_WAIT = 0.15
local MAX_LEN = reportbox.MAX
local SLOTS = 10

-- The menu sits inside the game's overlay widget, so it is never "in the
-- viewport" itself; an open menu is the one that has a parent.
local function isOpen(m)
    if not (m:IsValid() and m:IsVisible()) then return false end
    if m:IsInViewport() then return true end
    local p = m:GetParent()
    return p ~= nil and p:IsValid()
end

-- Searching every object for the menu each tick cost 0.3-0.6 ms (2026-11-21).
-- The widget stays when closed, so once found its path is checked instead,
-- and a new search is made at most every MENU_SEARCH_GAP seconds.
local menuPath, lastMenuSearch = nil, -100
local MENU_SEARCH_GAP = 0.5

local function findMenu()
    if menuPath then
        local m = StaticFindObject(menuPath)
        if m and m:IsValid() then
            local okO, open = pcall(isOpen, m)
            if okO and open then return m end
        else
            menuPath = nil
        end
    end
    if os.clock() - lastMenuSearch < MENU_SEARCH_GAP then return nil end
    lastMenuSearch = os.clock()
    local ok, found = pcall(FindObjects, 0, "BP_VoyageInGameMenu_C", "", 0, RF_CLASS_DEFAULT, true)
    if ok and found and #found > 0 and not M.reported then
        M.reported = true
        for _, m in ipairs(found) do
            pcall(function()
                local p = m:GetParent()
                log("pausmeny hittad: %s synlig %s i vy %s förälder %s", m:GetFullName(), tostring(m:IsVisible()),
                    tostring(m:IsInViewport()), (p and p:IsValid()) and p:GetFullName() or "-")
            end)
        end
    end
    for _, m in ipairs((ok and found) or {}) do
        local okV, v = pcall(isOpen, m)
        if okV and v then
            menuPath = m:GetFullName():match("%S+%s+(%S+)")
            return m
        end
    end
end

local function children(panel)
    local out = {}
    local ok, arr = pcall(function() return panel:GetAllChildren() end)
    for _, c in ipairs((ok and arr) or {}) do
        local okW, w = pcall(function() return c:get() end)
        w = okW and w or c
        if w and w:IsValid() then out[#out + 1] = w end
    end
    return out
end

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

local function slotTime(n)
    for _, w in ipairs(lobby.worlds) do
        if w.name:lower() == ("slot" .. n) and w.time then return lobby.savedLine(w) end
    end
end
local function slotLabel(n)
    local saved = slotTime(n)
    return saved and T("slot_name", n) .. "\n" .. saved or T("slot", n, T("empty"))
end

-- Save… until a save is asked for, then how it went for a few seconds.
local function saveLabel()
    local r = lobby.saveResult
    if r ~= resultWas then resultWas, resultAt = r, os.time() end
    if r == "saving" then return T("saving", lobby.displayName(lobby.world())) end
    if r and os.time() - resultAt < RESULT_SECONDS then
        return r == "saved" and T("saved", lobby.displayName(lobby.world())) or T("save_failed")
    end
    return T("save_game")
end

local function labelOf(action)
    if action == "save" then return saveLabel() end
    if action == "load" then return T("load_list") end
    if action == "autos" then return T("autosaves") end
    if action == "noautos" then return T("no_autosaves") end
    local into = tonumber(action:match("^s:(%d+)$"))
    if into then return slotLabel(into) end
    if action == "back" then return T("back") end
    if action == "options" then return T("mp_options") end
    local opt = action:match("^o:(.+)$")
    if opt then return options.text(opt, lobby.role() == "guest") end
    if action == "report" then return T("report_bug") end
    if action == "dumps" then return T("report_dumps") .. ": " .. T(bugreport.dumps and "opt_on" or "opt_off") end
    if action == "logs" or action == "logsinfo" then return T("logs_ask", bugreport.asks() or "?") end
    if action == "logsyes" then return T("logs_yes") end
    if action == "logsno" then return T("logs_no") end
    if action == "versions" then return lobby.versionWarning or "" end
    if action == "send" then return bugreport.status() ~= "" and bugreport.status() or T("send") end
    local empty = tonumber(action:match("^e:(%d+)$"))
    if empty then return T("slot", empty, T("empty")) end
    local name = action:match("^w:(.*)$") or action
    local n = tonumber(name:match("^[Ss]lot(%d+)$"))
    if not n then return lobby.displayName(name) end
    return slotLabel(n)
end

-- Buttons the mod made earlier are taken out first, so a menu the game opens
-- again never gets them twice.
local function removeMade(panel)
    for _, w in ipairs(children(panel)) do
        if made[w:GetAddress()] then panel:RemoveChild(w) end
    end
    made, ours, boxAddr, focusBox = {}, {}, nil, false
end

local function restoreHidden(panel)
    for _, w in ipairs(children(panel)) do
        local v = hidden[w:GetAddress()]
        if v ~= nil then pcall(function() w:SetVisibility(v) end) end
    end
    hidden = {}
end

local function addButton(menu, panel, action, slot)
    local btn = StaticFindObject(WBL):Create(menu, StaticFindObject(BTN_CLASS), localPC())
    if not (btn and btn:IsValid()) then return end
    require("menu").copyLook(menu.SaveBtn, btn)
    applySlot(panel:AddChild(btn), slot)
    btn:SetText(FText(labelOf(action)), 0)
    -- A label of two lines is centred like the short ones, not set from the left.
    pcall(function() btn.MainTB:SetJustification(CENTER) end)
    btn:SetVisibility(VISIBLE)
    made[btn:GetAddress()] = true
    ours[btn:GetAddress()] = action
end

-- Our buttons take the place of Save: the buttons from Save down are taken
-- out and put back after them (UMG has no insert).
local function change(menu)
    local save = menu.SaveBtn
    local panel = save:GetParent()
    removeMade(panel)
    restoreHidden(panel)
    page = "main"
    save:SetVisibility(COLLAPSED)
    pcall(function() menu.LoadFromFileBtn:SetVisibility(COLLAPSED) end)
    local actions = lobby.role() == "host" and { "save", "load", "options", "report" } or { "options", "report" }
    askShown = bugreport.asks() ~= nil
    if askShown then
        table.insert(actions, 1, "logs")
        pcall(notice.logsSeen)
    end
    if lobby.versionWarning then table.insert(actions, 1, "versions") end
    local tail, moving = {}, false
    for _, w in ipairs(children(panel)) do
        if w:GetAddress() == save:GetAddress() then moving = true end
        if moving then tail[#tail + 1] = { w = w, slot = slotOf(w) } end
    end
    for _, t in ipairs(tail) do panel:RemoveChild(t.w) end
    for _, action in ipairs(actions) do addButton(menu, panel, action, slotOf(menu.ContinueBtn)) end
    for _, t in ipairs(tail) do applySlot(panel:AddChild(t.w), t.slot) end
end

-- A text over the buttons that grows with it: a button keeps its height, and more than
-- two lines ran over the button below. The question alone, as a button, if it fails.
local TEXT_WIDTH = 450
local function addText(menu, panel, text, slot)
    local size
    local ok, err = pcall(function()
        local function new(cls) return StaticConstructObject(StaticFindObject(cls), menu.WidgetTree, 0, 0, 0, nil, false, false, nil) end
        local box, back, tb = new("/Script/UMG.SizeBox"), new("/Script/UMG.Border"), new("/Script/UMG.TextBlock")
        box:SetWidthOverride(TEXT_WIDTH)
        back:SetBrushColor({ R = 0, G = 0, B = 0, A = 0.85 })
        back:SetPadding({ Left = 20, Top = 14, Right = 20, Bottom = 14 })
        tb:SetFont(menu.ContinueBtn.MainTB.Font)
        tb:SetAutoWrapText(true)
        tb:SetJustification(CENTER)
        tb:SetText(FText(text))
        back:AddChild(tb)
        box:AddChild(back)
        size = box
    end)
    if not ok then
        log("pausmeny: texten gick inte att skapa: %s", tostring(err))
        addButton(menu, panel, "logsinfo", slot)
        return
    end
    applySlot(panel:AddChild(size), slot)
    size:SetVisibility(VISIBLE)
    made[size:GetAddress()] = true
end

-- The ten multiplayer slots as on the Host page (user 2026-11-21): a slot's
-- world is loaded, an empty slot makes a new world there (user 2026-11-23).
-- Other named worlds are not listed.
local function worldList()
    local byNo = {}
    for _, w in ipairs(lobby.worlds) do
        local n = tonumber(w.name:match("^[Ss]lot(%d+)$"))
        if n and n >= 1 and n <= SLOTS then byNo[n] = w.name end
    end
    local out = {}
    for n = 1, SLOTS do out[#out + 1] = byNo[n] and ("w:" .. byNo[n]) or ("e:" .. n) end
    out[#out + 1] = "autos"
    return out
end

-- The newest autosaves of all worlds (coopnet keeps five).
local function autoList()
    local out = {}
    for _, w in ipairs(lobby.autosaves()) do out[#out + 1] = "w:" .. w.name end
    return out
end

-- Save…: the ten slots; the slot's date shows what is written over.
local function saveList()
    local out = {}
    for n = 1, SLOTS do out[#out + 1] = "s:" .. n .. ":" .. (slotTime(n) or "") end
    return out
end

-- Multiplayer options: the host changes them, the guest sees the host's.
local function optionList()
    local out = {}
    -- No host mods or "Set by the host" here (user 2026-12-20): nothing to change in game.
    for _, d in ipairs(options.DEFS) do
        if not d.hidden then out[#out + 1] = "o:" .. d.key end
    end
    return out
end

-- The other player sent a bug report: whether this player's logs go too. The question and
-- what is sent stand over the answers (showList).
local function logsList() return { "logsyes", "logsno" } end

local LISTS = { list = worldList, autos = autoList, save = saveList, options = optionList, logs = logsList }

local function hideAll(panel)
    for _, w in ipairs(children(panel)) do
        local a = w:GetAddress()
        if hidden[a] == nil then hidden[a] = w:GetVisibility() end
        w:SetVisibility(COLLAPSED)
    end
end

local function showList(menu, which)
    which = which or "list"
    local panel = menu.SaveBtn:GetParent()
    local slot = slotOf(menu.ContinueBtn)
    removeMade(panel)
    hideAll(panel)
    local entries = LISTS[which]()
    if which == "autos" and #entries == 0 then
        addButton(menu, panel, "noautos", slot)
    end
    if which == "logs" then addText(menu, panel, labelOf("logsinfo") .. "\n\n" .. T("help_logs_ask"), slot) end
    for _, action in ipairs(entries) do addButton(menu, panel, action:match("^(s:%d+)") or action, slot) end
    addButton(menu, panel, "back", slot)
    listSig = table.concat(entries, "|")
    page = which
end

-- A text box, whether crash dumps go too, and Send.
local function showReport(menu)
    local panel = menu.SaveBtn:GetParent()
    local slot = slotOf(menu.ContinueBtn)
    removeMade(panel)
    hideAll(panel)
    local box = reportbox.create(menu, menu.WidgetTree, T("report_hint"))
    if not box then
        log("pausmeny: flerradsrutan gick inte att skapa, spelets ruta används")
        box = StaticFindObject(WBL):Create(menu, StaticFindObject(BOX_CLASS), localPC())
        pcall(function() box.MaxTextLength = 200 end)
        pcall(function() box:SetHintText(FText(T("report_hint"))) end)
    end
    if box and box:IsValid() then
        applySlot(panel:AddChild(box), slot)
        box:SetVisibility(VISIBLE)
        made[box:GetAddress()] = true
        boxAddr, focusBox = box:GetAddress(), true
        boxLost, boxLen = 0, 0
        keyQueue, gameTyped = {}, false
    end
    for _, action in ipairs({ "dumps", "send", "back" }) do addButton(menu, panel, action, slot) end
    page = "report"
end

local function reportBox(menu)
    for _, w in ipairs(children(menu.SaveBtn:GetParent())) do
        if w:GetAddress() == boxAddr then return w end
    end
end

local function typedReport(menu)
    local w = reportBox(menu)
    local ok, text = pcall(function() return reportbox.inner(w):GetText():ToString() end)
    return ok and text or ""
end

local function pollHover(menu)
    local hovered
    for _, w in ipairs(children(menu.SaveBtn:GetParent())) do
        local a = w:GetAddress()
        if ours[a] then
            if w:IsHovered() then hovered = a end
            pcall(function() w:SetText(FText(labelOf(ours[a])), 0) end)
        end
    end
    hoverWas = hovered
end

function M.mouse(msg)
    if msg[3] == "1" and doneFor then
        log("pausmeny: klick, över %s", hoverWas and tostring(ours[hoverWas]) or "-")
    end
    if msg[3] == "1" and hoverWas and ours[hoverWas] then pending = ours[hoverWas] end
    -- Players clicked the report box again and again without it taking text (three
    -- reports 2-4/12, not on the bench): every click off our buttons focuses it again.
    if msg[3] == "1" and boxAddr and not (hoverWas and ours[hoverWas]) then focusBox, focusLog = true, true end
end

-- Keys typed into the report box must not also work as the mod's key binds.
function M.typing() return boxAddr ~= nil end

-- The test bench opens the report page as the Report button does.
function M.openReport() pending = "report" end
function M.press(action) pending = action end

function M.key(msg)
    -- The multi-line box keeps Escape to itself.
    if msg[3] == "27" then
        if boxAddr then pending = "back" end
        return
    end
    if boxAddr and not gameTyped then keyQueue[#keyQueue + 1] = { cp = tonumber(msg[3]), t = os.clock() } end
end

-- Backspace and P are bound to the pause menu (IA_Action_PauseMenu) and Backspace to
-- IA_Menu_Back. When the report box did not hold the keyboard itself, Backspace and P closed
-- the menu mid-sentence (Zanek31 2026-12-07). Enter pressed the focused Back button the same
-- way (Zanek31 2026-12-08). They are ignored while the page is open; Escape still closes it.
-- Every mapping context, not only those two: "båtstopp" closed the menu at its p while the
-- two were blocked (the user 2026-12-20, 0.2.77). Only what was switched here is put back.
-- Since Update 8 the player's own key profile adds every key of an action as long as one of
-- the action's mappings follows the profile, whatever bShouldBeIgnored says: P and Backspace
-- closed the page again through the Escape row (player report 2026-12-23). So every mapping of
-- those actions is cut loose from the profile, and the three keys are taken out.
local BLOCK_KEYS = { BackSpace = true, P = true, Enter = true }
local IGNORE_PROFILE = 2   -- EPlayerMappableKeySettingBehaviors::IgnoreSettings
local blocked = {}
local function blockMenuKeys(on)
    local n, contexts = 0, {}
    if on then
        local function eachMapping(fn)
            for _, ctx in ipairs(FindAllOf("InputMappingContext") or {}) do
                if ctx:IsValid() then
                    pcall(function()
                        local m = ctx.DefaultKeyMappings.Mappings
                        for i = 1, #m do fn(ctx, i, m[i], m[i].Key.KeyName:ToString()) end
                    end)
                end
            end
        end
        local actions = {}
        eachMapping(function(_, _, row, key)
            if BLOCK_KEYS[key] then actions[row.Action:GetAddress()] = true end
        end)
        eachMapping(function(ctx, i, row, key)
            if not actions[row.Action:GetAddress()] then return end
            local path = ctx:GetFullName():match("%S+%s+(%S+)")
            contexts[path] = true
            blocked[#blocked + 1] = { path = path, i = i, key = key, behavior = row.SettingBehavior }
            row.SettingBehavior = IGNORE_PROFILE
            if BLOCK_KEYS[key] then row.Key.KeyName = FName("None") end
            n = n + 1
        end)
    else
        for _, b in ipairs(blocked) do
            pcall(function()
                contexts[b.path] = true
                local m = StaticFindObject(b.path).DefaultKeyMappings.Mappings[b.i]
                m.Key.KeyName = FName(b.key)
                m.SettingBehavior = b.behavior
                n = n + 1
            end)
        end
        blocked = {}
    end
    -- The subsystem's own RequestRebuildControlMappings leaves the live list as it was
    -- (bench 2026-12-24): P and Backspace stayed dead after the page closed.
    local lib = StaticFindObject("/Script/EnhancedInput.Default__EnhancedInputLibrary")
    for path in pairs(contexts) do
        lib:RequestRebuildControlMappingsUsingContext(StaticFindObject(path), true)
    end
    log("pausmeny: Backspace, P och Enter %s (%d)", on and "stänger inte menyn" or "tillbaka", n)
end

local function setTyping(on)
    if on == typingSent then return end
    typingSent = on
    pcall(net.send, "typing", on and "1" or "0")
    local ok, err = pcall(blockMenuKeys, on)
    if not ok then log("pausmeny: tangentspärr: %s", tostring(err)) end
end

-- The queued keys go into the box once they have waited KEY_WAIT without the game
-- typing them itself.
local function applyKeys(w, text)
    if gameTyped or #keyQueue == 0 or os.clock() - keyQueue[1].t < KEY_WAIT then return end
    for _, k in ipairs(keyQueue) do
        if k.cp == 8 then
            local last = utf8.offset(text, -1)
            if last then text = text:sub(1, last - 1) end
        elseif k.cp and utf8.len(text) < MAX_LEN then
            text = text .. utf8.char(k.cp)
        end
    end
    keyQueue = {}
    local ok, err = pcall(function() reportbox.inner(w):SetText(FText(text)) end)
    if not ok then log("pausmeny: text via coopnet: %s", tostring(err)) end
    return ok
end

function M.init(logFn, localPCFn, lobbyModule)
    log, localPC, lobby = logFn, localPCFn, lobbyModule
end

-- The guest saves its local copy every few minutes only to keep the game's
-- autosave off the singleplayer slots; the game's save notices are hidden there.
local SAVE_NOTICES = { "BP_SaveGameIndicator_C", "BP_AutoSaveGameIndicator_C", "BP_CloudSaveGameNotificationWidget_C" }
local lastNoticeCheck = 0
local function hideSaveNotices()
    if lobby.role() ~= "guest" then return end
    -- Closely right after the mod's own save, otherwise now and then: three
    -- searches of every object four times a second cost 0.3 ms a tick.
    local gap = os.time() - lobby.lastSaveAt() < 20 and 0.25 or 2
    if os.clock() - lastNoticeCheck < gap then return end
    lastNoticeCheck = os.clock()
    for _, cls in ipairs(SAVE_NOTICES) do
        local ok, found = pcall(FindObjects, 0, cls, "", 0, RF_CLASS_DEFAULT, true)
        for _, w in ipairs((ok and found) or {}) do
            pcall(function()
                if w:IsValid() and w:GetVisibility() ~= COLLAPSED then w:SetVisibility(COLLAPSED) end
            end)
        end
    end
end

-- The save terminal on the boat's wall shows the game's slot list, which saves
-- to and loads from the singleplayer slots (user 2026-11-19). In multiplayer every
-- open slot list has its slots hidden and says where the world is saved instead.
local lastSlotCheck = 0
local blockedLists = {}
local function blockSlotLists()
    if os.clock() - lastSlotCheck < 0.5 then return end
    lastSlotCheck = os.clock()
    local ok, found = pcall(FindObjects, 0, "VoyageSaveGameSlotsWidget", "", 0, RF_CLASS_DEFAULT, false)
    for _, w in ipairs((ok and found) or {}) do
        pcall(function()
            if not (w:IsValid() and w:IsVisible()) then return end
            w:SetAllSlotVisibility(COLLAPSED)
            w:SetAllSlotsState(false)
            pcall(function() w.EmptyTB:SetText(FText(T(lobby.role() == "host" and "slots_host" or "slots_guest"))) end)
            pcall(function() w.EmptyOverlay:SetVisibility(VISIBLE) end)
            local a = w:GetAddress()
            if not blockedLists[a] then
                blockedLists[a] = true
                log("spellistan med sparplatser dold i multiplayer: %s", w:GetFName():ToString())
            end
        end)
    end
end

-- The game's own Exit asks first and says unsaved progress is lost: the host's world is
-- saved while the question is up. Known by its title, which is the same text as in the
-- menu's data for the two questions, in every language.
local exitDialog, exitSaid, lastExitLook = nil, nil, 0
local EXIT_TEXT = { saving = "leave_saving", saved = "leave_saved", failed = "leave_failed" }
local function watchExit(menu)
    if lobby.role() ~= "host" or os.clock() - lastExitLook < 0.2 then return end
    lastExitLook = os.clock()
    local ok, found = pcall(FindObjects, 0, "VoyageBaseDialogWidget", "", 0, RF_CLASS_DEFAULT, false)
    local open
    for _, d in ipairs((ok and found) or {}) do
        pcall(function()
            if not (d:IsValid() and d:IsVisible()) then return end
            local title = d.TitleTB:GetText():ToString()
            if title == menu.ExitGameDialogData.Title:ToString() or title == menu.ExitDesktopDialogData.Title:ToString() then open = d end
        end)
    end
    if not open then exitDialog, exitSaid = nil, nil return end
    if exitDialog ~= open:GetAddress() then
        exitDialog, exitSaid = open:GetAddress(), nil
        log("pausmeny: frågan om att avsluta visas, sparar: %s", tostring(lobby.leaveSave()))
    end
    local say = lobby.leaveResult
    if say and say ~= exitSaid then
        exitSaid = say
        pcall(function() open.BodyRTB:SetText(FText(T(EXIT_TEXT[say]))) end)
    end
end

local function opened(menu)
    doneFor = menu:GetAddress()
    -- The tick must find it too: between its searches it took the menu for closed, and this
    -- drew it again and again.
    menuPath = menu:GetFullName():match("%S+%s+(.+)") or menuPath
    local ok, err = pcall(change, menu)
    if not ok then log("pausmeny-fel: %s", tostring(err)) end
    log("pausmeny: Save/Load dolda (%s)", tostring(lobby.role()))
end

-- The game's own buttons were seen before ours took their place, for as long as the tick took
-- to come round. Looked for every frame while the tick runs, in the DLL's live list: without
-- the DLL it would be a search of every object, so then the tick does it alone.
local lastTick, watching = -100, false
function M.frame()
    if doneFor or not require("native").liveOn then return end
    for _, m in ipairs(require("native").all("BP_VoyageInGameMenu_C", RF_CLASS_DEFAULT) or {}) do
        if isOpen(m) then return opened(m) end
    end
end
local function watch()
    lastTick = os.clock()
    if watching then return end
    watching = true
    LoopInGameThreadWithDelay(1, function()
        if os.clock() - lastTick > 1 then watching = false return true end
        pcall(M.frame)
        return false
    end)
end

-- Runs in the world while a multiplayer role is set.
function M.tick()
    watch()
    pcall(hideSaveNotices)
    pcall(blockSlotLists)
    local menu = findMenu()
    if not menu then
        doneFor, ours, hoverWas, pending, boxAddr, focusBox = nil, {}, nil, nil, nil, false
        setTyping(false)
        return
    end
    if doneFor ~= menu:GetAddress() then opened(menu) end
    -- The game may show its buttons again when the menu reopens.
    pcall(function()
        if menu.SaveBtn:GetVisibility() ~= COLLAPSED then menu.SaveBtn:SetVisibility(COLLAPSED) end
        if menu.LoadFromFileBtn:GetVisibility() ~= COLLAPSED then menu.LoadFromFileBtn:SetVisibility(COLLAPSED) end
    end)
    pcall(watchExit, menu)
    local act = pending
    pending = nil
    if act == "save" or act == "load" or act == "autos" then
        lobby.refresh()
        local which = act == "save" and "save" or act == "load" and "list" or "autos"
        local ok, err = pcall(showList, menu, which)
        if not ok then log("pausmeny-lista-fel: %s", tostring(err)) end
    elseif act and act:sub(1, 2) == "s:" then
        lobby.saveNow("Slot" .. act:sub(3))
        local ok, err = pcall(change, menu)
        if not ok then log("pausmeny-fel: %s", tostring(err)) end
    elseif act == "back" then
        local ok, err = pcall(change, menu)
        if not ok then log("pausmeny-fel: %s", tostring(err)) end
    elseif act == "report" then
        bugreport.reset()
        local ok, err = pcall(showReport, menu)
        if not ok then log("pausmeny-rapport-fel: %s", tostring(err)) end
    elseif act == "send" and bugreport.canSend() then
        bugreport.send("now", typedReport(menu))
    elseif act == "dumps" then
        bugreport.dumps = not bugreport.dumps
    elseif act == "logs" then
        local ok, err = pcall(showList, menu, "logs")
        if not ok then log("pausmeny-lista-fel: %s", tostring(err)) end
    elseif act == "logsyes" or act == "logsno" then
        bugreport.answer(act == "logsyes")
        local ok, err = pcall(change, menu)
        if not ok then log("pausmeny-fel: %s", tostring(err)) end
    elseif act == "options" then
        local ok, err = pcall(showList, menu, "options")
        if not ok then log("pausmeny-lista-fel: %s", tostring(err)) end
    elseif act and act:sub(1, 2) == "o:" then
        local key = act:sub(3)
        if lobby.role() == "host" or options.personal(key) then options.cycle(key) end
    elseif act and act:sub(1, 2) == "e:" then
        lobby.saveThen(function() lobby.newWorldFromGame("Slot" .. act:sub(3)) end)
    elseif act and act:sub(1, 2) == "w:" then
        log("pausmeny: laddar %s", act:sub(3))
        lobby.saveThen(function() lobby.loadWorld(act:sub(3)) end)
    end
    -- The question can come while the menu is open.
    if page == "main" and (bugreport.asks() ~= nil) ~= askShown then
        local ok, err = pcall(change, menu)
        if not ok then log("pausmeny-fel: %s", tostring(err)) end
    end
    -- The world list comes from coopnet a moment after it is asked for.
    if LISTS[page] and table.concat(LISTS[page](), "|") ~= listSig then
        local ok, err = pcall(showList, menu, page)
        if not ok then log("pausmeny-lista-fel: %s", tostring(err)) end
    end
    if focusBox then
        local w = reportBox(menu)
        if w and pcall(function() reportbox.inner(w):SetKeyboardFocus() end) then focusBox = false end
        if focusLog and w then
            focusLog = false
            local okF, has = pcall(function() return reportbox.inner(w):HasKeyboardFocus() end)
            log("pausmeny: rutan fokus %s, %d tecken", okF and tostring(has) or "?", #typedReport(menu))
        end
    end
    -- Players still could not type (reports 2-5/12, never on the bench): while the page
    -- is open the box takes the focus back whenever something else has it, and each
    -- loss and each change of the text is logged for the next report.
    if boxAddr and page == "report" then
        local w = reportBox(menu)
        local okF, has = pcall(function() return reportbox.inner(w):HasKeyboardFocus() end)
        if okF and not has then
            boxLost = boxLost + 1
            if boxLost == 1 or boxLost % 100 == 0 then log("pausmeny: rutan tappade fokus (%d gånger), tar tillbaka", boxLost) end
            pcall(function() reportbox.inner(w):SetKeyboardFocus() end)
        end
        local text = typedReport(menu)
        if #text ~= boxLen then
            boxLen = #text
            if not gameTyped then
                gameTyped, keyQueue = true, {}
                log("pausmeny: spelet skriver i rutan själv")
            end
            log("pausmeny: rutan %d tecken", #text)
        elseif applyKeys(w, text) then
            boxLen = #typedReport(menu)
            log("pausmeny: rutan %d tecken via coopnet", boxLen)
        end
    end
    setTyping(boxAddr ~= nil and page == "report")
    pollHover(menu)
end

return M
