-- Doors with a code lock, unlocked for everyone.
-- The game keeps every code lock's state in one global actor,
-- BP_GlobalActor_PecoLockStates_C: LockStates, a map of terminal id -> open
-- (saved), SetLockState(Key, State) to change one, and the lock on each door
-- (BP_Door_Extension_Peco_Lock_C) follows the store's OnLockStateChanged.
-- Read in the game's program and in the running game 2026-12-18 (3 entries:
-- "ID:Beacon 49", "ID:Hall of Humanity", "ID:Norfolk", all open). Who sets
-- it: a mission's own logic (BP_QuestLogic_Unlock_Peco_Lock) and a world
-- logic action (LogicAction_GlobalQuestChecker), each in the game where it
-- runs; nothing carried it to the others, so a door one player's mission had
-- unlocked could stay shut for another.
-- Only "open" is shared: a lock opened in one game is opened in all. A lock
-- is not shut for the others by word: a game whose mission logic runs late
-- or anew would shut a door in front of a player who is already through.
-- The store's SetLockState is heard through the DLL (native.onCall) and the
-- map read then; without that event (and for what a loaded save brings) the
-- map is read every LOOK_EVERY s. Only in a session.
-- A guest asks the host for its open locks once it is in the world
-- (lockask -> locks) and opens them here.
local M = {}

local CFG = {
    CLASS = "BP_GlobalActor_PecoLockStates_C",
    SET_FN = "/Game/Blueprints/Modules/Utility/Door/BP_GlobalActor_PecoLockStates.BP_GlobalActor_PecoLockStates_C:SetLockState",
    LOOK_EVERY = 10,
    HOOK_EVERY = 10,
    ASK_EVERY = 5,
    SEP = ";",
}
M.CFG = CFG

local log = require("log")
local net, lobby
local known             -- terminal id -> true: open here as last read or set; nil: not read in this world
local off = false
local soon, lookAt = false, -100
local hookedAt, hookDone, hookTry = nil, false, -100
local asked, askAt = false, -100

local function valid(o) return o ~= nil and o:IsValid() end
local function native() return package.loaded.native or require("native") end

local function store()
    local s = native().first(CFG.CLASS)
    return valid(s) and s or nil
end

local function fail(what, err)
    off = true
    log.error("code locks: %s failed, not shared in this world any more (%s)", what, tostring(err))
end

local function okKey(k) return type(k) == "string" and k ~= "" and #k <= 120 and not k:find("[|;%c]") end

local function read(s)
    local open = {}
    s.LockStates:ForEach(function(k, v)
        if v:get() == true then open[k:get():ToString()] = true end
    end)
    return open
end

-- The map as it is now against what is known: what is newly open is sent.
local function look(s)
    local ok, open = pcall(read, s)
    if not ok then return fail("reading the locks", open) end
    if known == nil then known = open return end
    for key in pairs(open) do
        if not known[key] then
            known[key] = true
            if okKey(key) then
                log("code lock: %s opened here, sent", key)
                net.send("lock", key)
            end
        end
    end
end

local function open(s, key)
    if known[key] then return "already open" end
    known[key] = true
    s:SetLockState(FName(key), true)
    return "opened here"
end

local function hook(t)
    if hookDone or t - hookTry < CFG.HOOK_EVERY then return end
    hookTry = t
    local n = native()
    if not n.hooks() then hookDone = true return end
    local f = StaticFindObject(CFG.SET_FN)
    if not valid(f) then return end
    local addr = f:GetAddress()
    if hookedAt == addr or n.onCall(CFG.SET_FN, function() soon = true end) then
        hookedAt, hookDone = addr, true
        log.debug("code locks: a change is heard through the DLL")
    end
end

function M.tick(t)
    if off then return end
    local role = lobby.role()
    if role ~= "host" and role ~= "guest" then return end
    hook(t)
    if not soon and t - lookAt < CFG.LOOK_EVERY then
        if not (role == "guest" and known and not asked and t - askAt >= CFG.ASK_EVERY) then return end
    end
    local s = store()
    if not s then return end
    if soon or t - lookAt >= CFG.LOOK_EVERY then
        soon, lookAt = false, t
        look(s)
        if off then return end
    end
    if role == "guest" and known and not asked and t - askAt >= CFG.ASK_EVERY then
        askAt = t
        net.sendHost("lockask")
    end
end

function M.handle(msg)
    local kind = msg[1]
    if kind ~= "lock" and kind ~= "lockask" and kind ~= "locks" then return false end
    if off then return true end
    local s = store()
    if not (s and known) then return true end
    if kind == "lockask" then
        if lobby.role() ~= "host" or not msg.from then return true end
        look(s)
        if off then return true end
        local keys = {}
        for key in pairs(known) do if okKey(key) then keys[#keys + 1] = key end end
        table.sort(keys)
        net.sendTo(msg.from, "locks", #keys > 0 and table.concat(keys, CFG.SEP) or "-")
        log("code locks: %d open locks sent to player %s, who asked", #keys, tostring(msg.from))
        return true
    end
    local keys = {}
    if kind == "locks" then
        if lobby.role() ~= "guest" or msg.from ~= 1 or type(msg[3]) ~= "string" then return true end
        asked = true
        if msg[3] ~= "-" then
            for key in msg[3]:gmatch("[^" .. CFG.SEP .. "]+") do keys[#keys + 1] = key end
        end
    else
        keys[1] = msg[3]
    end
    local opened = 0
    for _, key in ipairs(keys) do
        if okKey(key) then
            local ok, res = pcall(open, s, key)
            if not ok then fail("opening a lock", res) return true end
            if res == "opened here" then opened = opened + 1 end
            if kind == "lock" then log("code lock: %s opened by player %s: %s", key, tostring(msg.from or "?"), res) end
        end
    end
    if kind == "locks" then log("code locks: the host's %d open locks taken, %d opened here", #keys, opened) end
    return true
end

function M.init(netModule, lobbyModule, logFn)
    net, lobby, log = netModule, lobbyModule, log.of(logFn)
end

function M.reset()
    known, off, soon, lookAt = nil, false, false, -100
    hookDone, hookTry, asked, askAt = false, -100, false, -100
end

return M
