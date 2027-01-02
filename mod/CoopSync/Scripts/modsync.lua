-- Mods of the host to the guest (user 2026-12-07): the host says what it has
-- after the hello, the guest compares that with its own and asks before
-- anything is downloaded (menu, like Minecraft). Only a click in the menu makes
-- coopnet accept the chunks (modpack|want), and the host sends the world only
-- after the answer: a world saved with a mod the guest does not have breaks.
local M = {}
local T = require("text")

local net, log
local own                  -- name -> { hash, size, dll, content }: our own mods
local waitingOwn, judge    -- the host's list came before our own
local peerMan              -- guest: the host's mods, while the question stands
local hostMods             -- guest: the host's mods for the Esc menu, until leaving
local packHash             -- guest: the hash the host announced for its pack
local askedAt              -- host: os.clock() when the manifest went out
local answeredAt
local lastAsk
local pendingHello         -- host: a hello came before the manifest did
local progress             -- guest: "3/12" while the pack arrives
-- idle | asking | sending | installing | done | failed
local state = "idle"
local failure
local installed
local notice, noticeArg    -- a text key that outlives the join (the decline), and its %s
local failureKey            -- which text the failure line uses
local verifyAt              -- guest: when the check after installing was asked for
local missing, differ, extra = {}, {}, {}
-- Missing or different here, with game files of their own (new parts, items). Those lie
-- outside UE4SS's folder and are never sent (modpack.py content_id).
local byHand = {}
local ANSWER_SECONDS = 60  -- host: how long a guest may take to answer (someone is reading)
local ASK_COOPNET = 2
-- Not mods the player added: the same names as HIDDEN in coopnet/modpack.py.
local HIDDEN = { BPML_GenericFunctions = true, BPModLoaderMod = true, CheatManagerEnablerMod = true,
    ConsoleCommandsMod = true, ConsoleEnablerMod = true, CoopProbe = true, Keybinds = true,
    LineTraceMod = true, SplitScreenMod = true, jsbLuaProfilerMod = true }

-- name=hash:size;name=hash:size - coopnet's encoding, one line.
local function parse(text)
    local out = {}
    for part in (text or ""):gmatch("[^;]+") do
        local name, rest = part:match("^([^=]+)=(.*)$")
        local hash, size, flags = (rest or ""):match("^([^:]*):?(%d*):?(%w*)$")
        if name and hash and hash ~= "" then
            out[name] = { hash = hash, size = tonumber(size) or 0,
                dll = (flags or ""):find("d", 1, true) ~= nil,
                content = (flags or ""):match("c(%d+)") }
        end
    end
    return out
end

local function encode(man)
    local out = {}
    for name, e in pairs(man) do
        local flags = (e.dll and "d" or "") .. (e.content and "c" .. e.content or "")
        out[#out + 1] = name .. "=" .. e.hash .. ":" .. e.size .. (flags ~= "" and ":" .. flags or "")
    end
    table.sort(out)
    return table.concat(out, ";")
end

local function count(t)
    local n = 0
    for _ in pairs(t) do n = n + 1 end
    return n
end

local function mb(bytes)
    return string.format("%.1f", (bytes or 0) / 1048576)
end

function M.init(netModule, logFn)
    net, log = netModule, logFn
    net.send("modpack", "manifest")
    lastAsk = os.clock()
end

-- The mods menu (Multiplayer options > Mods): every mod folder here with its
-- version, ticked ones load when this player hosts. coopnet switches them with
-- the marker file and mods.txt; UE4SS reads those only while the game starts.
local cat                  -- { { name, on, version, url } }, asked from coopnet
local sel = {}             -- name -> ticked in the menu
local catApplied = false

function M.requestCatalog()
    catApplied = false
    net.send("modpack", "list")
end

function M.catalog() return cat end
-- Guest: the host's mod folders (its pak mods are not in the manifest), read only.
function M.hostMods() return hostMods or {} end

-- pak:Name and dll:Name are pak mods and AssetBridge (coopnet modpack.catalog).
function M.label(name)
    local kind, rest = name:match("^(%a+):(.+)$")
    if kind == "pak" or kind == "dll" then return rest .. " (" .. kind .. ")" end
    return name
end
function M.ticked(name) return sel[name] == true end
function M.toggle(name) sel[name] = not sel[name] end
function M.applied() return catApplied end

function M.changed()
    for _, m in ipairs(cat or {}) do
        if (sel[m.name] == true) ~= m.on then return true end
    end
    return false
end

function M.apply()
    local names = {}
    for _, m in ipairs(cat or {}) do
        if sel[m.name] then names[#names + 1] = m.name end
    end
    net.send("modpack", "apply", table.concat(names, ","))
    log("mods: ticked %s", table.concat(names, ","))
end

local function parseCatalog(text)
    local out = {}
    for part in (text or ""):gmatch("[^;]+") do
        local name, on, rest = part:match("^([^=]+)=([01]):?(.*)$")
        local version, url = (rest or ""):match("^([^@]*)@?(.*)$")
        if name then out[#out + 1] = { name = name, on = on == "1", version = version or "", url = url or "" } end
    end
    return out
end

-- What this player has itself (for the menu and for the host's hello).
function M.own() return own or {} end

-- Host: the guest joined. Say what we have and hold the world until it answers
-- (lobby asks M.guestReady before it sends).
function M.hostHello()
    if not own then
        pendingHello = true
        net.send("modpack", "manifest")
        return
    end
    pendingHello = false
    local n = count(own)
    if n == 0 then return end          -- nothing to ask about
    net.send("modman", encode(own))
    askedAt, answeredAt = os.clock(), nil
    log("mods: %d own mods offered to the guest", n)
end

-- Lobby: may the world go out now? Without an answer the host waits, but not
-- forever: an older guest never answers.
function M.guestReady()
    if not askedAt then return true end
    return answeredAt ~= nil or os.clock() - askedAt > ANSWER_SECONDS
end

local function compare(man)
    missing, differ, extra, byHand = {}, {}, {}, {}
    own = own or {}
    for name, e in pairs(man) do
        local mine = own[name]
        if e.content then
            if not (mine and mine.hash == e.hash and mine.content == e.content) then byHand[#byHand + 1] = name end
        elseif not mine then missing[#missing + 1] = name
        elseif mine.hash ~= e.hash then differ[#differ + 1] = name end
    end
    for name in pairs(own) do if not man[name] then extra[#extra + 1] = name end end
    table.sort(missing)
    table.sort(differ)
    table.sort(extra)
    table.sort(byHand)
    return #missing + #differ + #byHand
end

judge = function()
    if compare(peerMan) == 0 then
        peerMan = nil
        net.send("modok")
        log("mods: the same on both sides")
    elseif #byHand > 0 then
        -- Nothing is asked for, also not the other mods: the script alone would look
        -- installed, and the world would come without the mod's parts.
        failure, failureKey, state = table.concat(byHand, ", "), "mods_byhand", "failed"
        notice, noticeArg = failureKey, failure
        net.send("modno")
        log("mods: the player has to install these first: %s", failure)
    else
        state = "asking"
        log("mods: %d missing, %d different, %d extra", #missing, #differ, #extra)
    end
end

function M.pending()
    return state == "asking" and peerMan ~= nil and #missing + #differ > 0
end

-- The question is open, or a sync is running or failed: both get a line in
-- the menu (a finished one only gets the restart button).
function M.busy()
    return state == "sending" or state == "installing" or state == "verifying"
        or state == "failed" or state == "declined"
end

function M.toRestart() return state == "done" end
function M.installed() return installed end
-- After the join is cancelled the state is gone, so the reason is kept here.
function M.notice() return notice, noticeArg end

function M.wanted()
    local out = {}
    for _, n in ipairs(missing) do out[#out + 1] = n end
    for _, n in ipairs(differ) do out[#out + 1] = n end
    return out
end

function M.summary()
    if state == "sending" and progress then return T("mods_sending", progress) end
    if state == "installing" or state == "verifying" then return T("mods_sending", "...") end
    if state == "failed" then return T(failureKey or "mods_failed", tostring(failure)) end
    if state == "declined" then return T("mods_declined") end
    local bytes, list = 0, M.wanted()
    for _, n in ipairs(list) do
        bytes = bytes + ((peerMan and peerMan[n] and peerMan[n].size) or 0)
    end
    return T("mods_pending", tostring(#list), mb(bytes))
end

-- The lines of the consent page: what, how big, and why this is not automatic.
function M.lines()
    local out = { T("mods_warn1"), T("mods_warn2"), M.summary() }
    local list = M.wanted()
    for i, name in ipairs(list) do
        if i > 4 then break end
        out[#out + 1] = "  " .. name
    end
    if #list > 4 then out[#out + 1] = T("mods_more", tostring(#list - 4)) end
    -- A DLL is native code, not Lua: the warning has to name it.
    local dll = {}
    for _, name in ipairs(list) do
        if peerMan and peerMan[name] and peerMan[name].dll then dll[#dll + 1] = name end
    end
    if #dll > 0 then out[#out + 1] = T("mods_dll", table.concat(dll, ", ")) end
    if #extra > 0 then out[#out + 1] = T("mods_extra", table.concat(extra, ", ")) end
    return out
end

-- Guest: yes. From here on coopnet takes the chunks.
function M.accept()
    if not M.pending() then return false end
    state, notice = "sending", nil
    net.send("modpack", "want")
    net.send("modget", table.concat(M.wanted(), ","))
    log("mods: asked the host for %d mods", #M.wanted())
    return true
end

-- Guest: no. The host is told, so it does not sit waiting before the world.
-- The question stays on screen as a line instead of vanishing: without the
-- host's mods its world will not come, and that has to be readable.
function M.decline()
    if peerMan then net.send("modno") end
    state, failure, failureKey = "declined", nil, nil
    notice, noticeArg = "mods_declined", nil
end

function M.forget()
    hostMods = nil
    peerMan, packHash, askedAt, answeredAt, verifyAt = nil, nil, nil, nil, nil
    waitingOwn = false
    missing, differ, extra, byHand = {}, {}, {}, {}
    state, failure, failureKey, installed, progress = "idle", nil, nil, nil, nil
end

function M.setRole(r)
    if r ~= "host" then askedAt, answeredAt = nil, nil end
    if r == nil then M.forget() end
end

-- The manifest is cheap and asked again until coopnet answers (it may start
-- after this module); the timer is the only other work here.
function M.tick()
    if not own and os.clock() - (lastAsk or 0) > ASK_COOPNET then
        lastAsk = os.clock()
        net.send("modpack", "manifest")
    end
    if askedAt and not answeredAt and os.clock() - askedAt > ANSWER_SECONDS then
        answeredAt = askedAt
        log("mods: no answer from the guest, the world goes out as before")
        if M.onReady then M.onReady() end
    end
    if state == "verifying" and os.clock() - (verifyAt or 0) > 10 then
        failure, failureKey, state = "no manifest", "mods_failed", "failed"
        log("mods: the check after installing timed out")
    end
end

-- Guest, after the unpack: the files on disk must be what the host announced.
-- A half-written mod would only show up later as a broken world.
function M.checkInstalled()
    local bad = {}
    for _, name in ipairs(M.wanted()) do
        local mine, theirs = (own or {})[name], peerMan and peerMan[name]
        if not (mine and theirs and mine.hash == theirs.hash) then bad[#bad + 1] = name end
    end
    if #bad > 0 then
        failure, failureKey, state = table.concat(bad, ", "), "mods_mismatch", "failed"
        log("mods: installed but different: %s", failure)
        net.send("modno")
        return
    end
    state = "done"
    net.send("modrestart")
    log("mods: installed: %s", tostring(installed))
    if M.onDone then M.onDone() end
end

function M.handle(msg)
    local kind = msg[1]
    if kind == "modpack" then
        local cmd = msg[3]
        if cmd == "manifest" then
            own = parse(msg[4])
            log("mods: %d own mods", count(own))
            if waitingOwn and peerMan then waitingOwn = false judge() end
            if state == "verifying" then M.checkInstalled() end
            if pendingHello then M.hostHello() end
        elseif cmd == "list" then
            cat = parseCatalog(msg[4])
            if not catApplied then
                sel = {}
                for _, m in ipairs(cat) do sel[m.name] = m.on end
            end
        elseif cmd == "applied" then
            catApplied = true
            net.send("modpack", "list")
            log("mods: switched, changed %s", tostring(msg[4]))
        elseif cmd == "wanted" then
            log("mods: the pack may come now")
        elseif cmd == "progress" then
            progress = tostring(msg[4]) .. "/" .. tostring(msg[5])
        elseif cmd == "packed" then
            net.send("modhash", msg[4] or "", msg[5] or "")
            state = "sending"
            log("mods: %s bytes offered", tostring(msg[5]))
        elseif cmd == "received" then
            -- coopnet can report the same pack more than once: the first install took
            -- the zip away and the others failed with "no pack received" over the
            -- installed mods (user 2026-12-20, 3 x "pack is here" in one second).
            if state == "installing" or state == "verifying" or state == "done" then
                log("mods: pack reported again, already %s", state)
                return true
            end
            state, progress = "installing", nil
            log("mods: pack is here (%s), installing", tostring(msg[4]))
            net.send("modpack", "install", packHash or "")
        elseif cmd == "installed" then
            installed, state, verifyAt = msg[5] ~= "" and msg[5] or "?", "verifying", os.clock()
            log("mods: installed %s, checking the files", tostring(installed))
            net.send("modpack", "manifest")
        elseif cmd == "error" then
            failure, failureKey, state, progress = tostring(msg[4]), "mods_failed", "failed", nil
            net.send("modno")
            log("mods failed: %s", failure)
        end
        return true
    end
    if kind == "modman" then
        peerMan, notice = parse(msg[3]), nil
        hostMods = {}
        for name in pairs(peerMan) do
            if not HIDDEN[name] then hostMods[#hostMods + 1] = name end
        end
        table.sort(hostMods, function(a, b) return a:lower() < b:lower() end)
        -- modsync ticks only in a world, so on the title screen our own list was never
        -- asked for: every host mod came out missing, and Install all sent them again (20/12).
        if not own then
            waitingOwn = true
            net.send("modpack", "manifest")
            log("mods: the host's list is here, waiting for our own")
            return true
        end
        judge()
        return true
    end
    if kind == "modhash" then
        packHash = msg[3]
        return true
    end
    if kind == "modget" then
        net.send("modpack", "pack", msg[3] or "")
        return true
    end
    if kind == "modok" then
        answeredAt = askedAt
        log("mods: the guest has them, sending the world")
        if M.onReady then M.onReady() end
        return true
    end
    if kind == "modno" then
        answeredAt = askedAt
        log("mods: the guest does not want them")
        return true
    end
    if kind == "modrestart" then
        answeredAt = askedAt
        log("mods: the guest restarts, no world")
        return true
    end
    return false
end

return M
