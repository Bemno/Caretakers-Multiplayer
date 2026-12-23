-- The marks on the map's places, for everyone (user 2026-12-18: a place
-- marked on the map, yellow there, must be marked for the others too, and
-- other marks as well).
-- Every place on the map is a locator with a key and flags (ELocatorFlags);
-- read in the running game 2026-12-18: 151 places, flags by
-- VoyageLocatorSubsystem:TestLocatorFlag(place, flag), keys like
-- 5_HABITATNODE08_..._1967805410 that the level gives, the same in every
-- game. 1 is "on the map" (found), 4 "new", 8 and 16 "been there", 32
-- "selected", the yellow mark. Shared (CFG.SHARE): found, only ever set (a
-- place one player found is on everyone's map, also what an uplink tower
-- reveals), and selected, set and taken back. "New" and "been there" stay
-- each player's own: the game's own arrival events hang on them.
-- A click on a place is heard through the DLL (the map's own handlers
-- OnLocatorLeftClick / OnLocatorRightClick) and all places are read once
-- then (about 2 ms). What is found by sailing is seen by a slow walk through
-- the places, a few each second. Only in a session; alone nothing is read.
-- Setting a flag in another game (SetLocatorFlag / ClearLocatorFlag, as the
-- game's own blueprints do) has not been tried in a running game yet: every
-- call is guarded, and the first that fails switches this off for the world.
-- A guest asks the host for its marks once it is in the world (markask ->
-- marks) and makes its own the same.
local M = {}

local CFG = {
    SUB = "VoyageLocatorSubsystem",
    CLASS = "VoyageLocatorComponent",
    CDO = 0x10,             -- RF_ClassDefaultObject: left out of the list
    -- flag -> whether another player may also take it back
    SHARE = { [1] = false, [32] = true },
    CLICK_FNS = { "/Script/Voyage.VoyageLocatorWidget:OnLocatorLeftClick", "/Script/Voyage.VoyageLocatorWidget:OnLocatorRightClick" },
    -- Counted only, to learn from a session's log how often the game says it
    -- (too often to read on every one, perhaps).
    COUNT_FN = "/Script/Voyage.VoyageLocatorWidget:OnLocatorUpdated",
    WALK = 16,              -- places looked at each second without a click (151 places: all in 10 s)
    HOOK_EVERY = 10,
    ASK_EVERY = 5,
}
M.CFG = CFG

local log = require("log")
local net, lobby
local known             -- key -> the shared flags as last read or set here; nil: not read in this world
-- Two places can share a key (a player's portals) with different flags: each is
-- compared with itself, or the same mark is sent on every round.
local seen = {}         -- address of a place -> its flags as last read or set here
local off = false
local soon, walkAt, cursor = false, -100, 0
local hookedAt, hookDone, hookTry = {}, false, -100
local heard = { click = 0, updated = 0 }
local asked, askAt = false, -100
local FLAGS = {}
for f in pairs(CFG.SHARE) do FLAGS[#FLAGS + 1] = f end
table.sort(FLAGS)

local function valid(o) return o ~= nil and o:IsValid() end
local function native() return package.loaded.native or require("native") end

local function sub()
    local s = native().first(CFG.SUB)
    return valid(s) and s or nil
end

local function fail(what, err)
    off = true
    log.error("map marks: %s failed, not shared in this world any more (%s)", what, tostring(err))
end

-- "Coop...": the mod's own locator for the other player (main.lua, CoopKompis).
local function okKey(k) return type(k) == "string" and k ~= "" and not k:find("[^%w_%-%.]") and k:sub(1, 4) ~= "Coop" end

local function keyOf(l)
    local h = l:GetHashKey()
    if type(h) ~= "string" then h = h:ToString() end
    return h
end

local function flagsOf(s, l)
    local f = 0
    for _, b in ipairs(FLAGS) do
        if s:TestLocatorFlag(l, b) == true then f = f + b end
    end
    return f
end

local function note(key, b, on)
    known[key] = on and (known[key] or 0) | b or (known[key] or 0) & ~b
end

-- One place as it is now against what is known of it: what changed is sent.
local function see(s, l, first)
    if not valid(l) then return end
    local key = keyOf(l)
    if not okKey(key) then return end
    local addr = l:GetAddress()
    local now, was = flagsOf(s, l), seen[addr]
    seen[addr] = now
    if first or known[key] == nil then known[key] = (known[key] or 0) | now return end
    -- Not read before (loaded since, or a second one of the key): only what it adds.
    if was == nil then was = known[key] now = now | was end
    if was == now then return end
    for _, b in ipairs(FLAGS) do
        local on = (now & b) ~= 0
        if on ~= ((was & b) ~= 0) then note(key, b, on) end
        if on ~= ((was & b) ~= 0) and (on or CFG.SHARE[b]) then
            log("map mark: %s %s here (flag %d), sent", key, on and "set" or "taken back", b)
            net.send("mapmark", key, b, on and 1 or 0)
        end
    end
end

local function places()
    local ok, list = pcall(native().all, CFG.CLASS, CFG.CDO)
    return ok and list or {}
end

-- All places (the first time in a world: only noted), or the next few.
local function look(s, all)
    local list = places()
    -- The first time in a world everything is only noted (see: nothing known of a place, nothing sent).
    local first = known == nil
    if first then known, seen, all = {}, {}, true end
    local from, to = 1, #list
    if not all then
        if cursor >= #list then cursor = 0 end
        from, to = cursor + 1, math.min(cursor + CFG.WALK, #list)
        cursor = to
    end
    for i = from, to do
        local l = list[i]
        local ok, err = pcall(see, s, l, first)
        if not ok then return fail("reading a place", err) end
    end
end

local function set(s, key, b, on)
    local l = s:GetLocatorComponent(key)
    if not valid(l) then return "not here" end
    local has = s:TestLocatorFlag(l, b) == true
    if has == on then
        note(key, b, on)
        return "already so"
    end
    if on then s:SetLocatorFlag(l, b) else s:ClearLocatorFlag(l, b) end
    note(key, b, on)
    local addr = l:GetAddress()
    if seen[addr] then seen[addr] = on and seen[addr] | b or seen[addr] & ~b end
    return on and "set here" or "taken back here"
end

local function pack()
    local parts = {}
    for key, f in pairs(known) do
        if f ~= 0 then parts[#parts + 1] = f .. ":" .. key end
    end
    table.sort(parts)
    return #parts > 0 and table.concat(parts, ",") or "-", #parts
end

-- The host's marks: found places are set here too, selected ones made the same.
local function takeAll(s, text)
    local want, changed = {}, 0
    if text ~= "-" then
        for f, key in text:gmatch("(%d+):([^,]+)") do
            if okKey(key) then want[key] = tonumber(f) end
        end
    end
    local keys = {}
    for key in pairs(known) do keys[#keys + 1] = key end
    for _, key in ipairs(keys) do
        local have, w = known[key], want[key] or 0
        for _, b in ipairs(FLAGS) do
            local on, here = (w & b) ~= 0, (have & b) ~= 0
            if on ~= here and (on or CFG.SHARE[b]) then
                local res = set(s, key, b, on)
                if res == "set here" or res == "taken back here" then changed = changed + 1 end
            end
        end
    end
    return changed
end

local function hook(t)
    if hookDone or t - hookTry < CFG.HOOK_EVERY then return end
    hookTry = t
    local n = native()
    if not n.hooks() then hookDone = true return end
    local left = 0
    local function one(path, fn)
        local f = StaticFindObject(path)
        if not valid(f) then left = left + 1 return end
        local addr = f:GetAddress()
        if hookedAt[path] == addr or n.onCall(path, fn) then hookedAt[path] = addr
        else left = left + 1 end
    end
    for _, p in ipairs(CFG.CLICK_FNS) do
        one(p, function() heard.click = heard.click + 1 soon = true end)
    end
    one(CFG.COUNT_FN, function() heard.updated = heard.updated + 1 end)
    if left == 0 then
        hookDone = true
        log.debug("map marks: a click on a place is heard through the DLL")
    end
end

function M.tick(t)
    if off then return end
    local role = lobby.role()
    if role ~= "host" and role ~= "guest" then return end
    hook(t)
    if not soon and t - walkAt < 1 then return end
    local s = sub()
    if not s then return end
    if role == "guest" and known and not asked and t - askAt >= CFG.ASK_EVERY then
        askAt = t
        net.sendHost("markask")
    end
    local all = soon
    soon, walkAt = false, t
    look(s, all)
end

function M.handle(msg)
    local kind = msg[1]
    if kind ~= "mapmark" and kind ~= "markask" and kind ~= "marks" then return false end
    if off then return true end
    local s = sub()
    if not (s and known) then return true end
    if kind == "markask" then
        if lobby.role() ~= "host" or not msg.from then return true end
        look(s, true)
        if off then return true end
        local text, n = pack()
        net.sendTo(msg.from, "marks", text)
        log("map marks: %d marked places sent to player %s, who asked", n, tostring(msg.from))
        return true
    end
    if kind == "marks" then
        if lobby.role() ~= "guest" or msg.from ~= 1 or type(msg[3]) ~= "string" then return true end
        local ok, changed = pcall(takeAll, s, msg[3])
        if not ok then fail("taking the host's marks", changed) return true end
        asked = true
        log("map marks: the host's marks taken, %d changed here", changed)
        return true
    end
    local key, b, on = msg[3], math.tointeger(tonumber(msg[4])), msg[5] == "1"
    if not (okKey(key) and b and CFG.SHARE[b] ~= nil and (on or CFG.SHARE[b])) then return true end
    local ok, res = pcall(set, s, key, b, on)
    if not ok then fail("setting a mark", res) return true end
    log("map mark: %s flag %d %s by player %s: %s", key, b, on and "set" or "taken back", tostring(msg.from or "?"), res)
    return true
end

function M.init(netModule, lobbyModule, logFn)
    net, lobby, log = netModule, lobbyModule, log.of(logFn)
end

function M.reset()
    if heard.click > 0 or heard.updated > 0 then
        log("map marks: heard in this world: %d clicks on places, %d updates of places", heard.click, heard.updated)
    end
    known, seen, off, soon, walkAt, cursor = nil, {}, false, false, -100, 0
    hookDone, hookTry, asked, askAt = false, -100, false, -100
    heard = { click = 0, updated = 0 }
end

return M
