-- The C++ part (native/, dlls/main.dll; from meigrafd's fork, GPL-3.0).
-- Without the DLL every function here falls back to what the callers did
-- before (FindObjects, FindFirstOf), so the mod runs the same without it.
local M = {}

-- First: it keeps the game's own StaticFindObject before M.find takes its place.
require("nullguard")

local log = function() end
function M.init(logFn) log = logFn end

M.on = type(CoopNativeHold) == "function" and type(CoopNativeObject) == "function"
-- Handles of objects that are gone are let go after this many new ones.
M.SWEEP_EVERY = 500

-- A weak handle in the DLL for an object kept across ticks: nil once the
-- object is gone, never a freed one. nil without the DLL.
function M.keep(obj)
    if not M.on or not (obj and obj:IsValid()) then return nil end
    return CoopNativeHold(obj:GetAddress())
end

function M.get(h)
    if not h then return nil end
    return CoopNativeObject(h)
end

function M.release(h)
    if h and M.on then CoopNativeDrop(h) end
end

-- FindFirstOf kept in the DLL as a weak pointer: the object list is walked only
-- when the object is gone. Lua's own FindFirstOf without the DLL.
function M.first(className)
    if type(CoopNativeFirst) == "function" then return CoopNativeFirst(className) end
    local o = FindFirstOf(className)
    if o and o:IsValid() then return o end
    return nil
end

-- The live objects of a class (native/src/live.hpp). The polls asked
-- FindObjects for a whole class every few seconds, and every answer made a
-- new Lua object of each one. Here Lua keeps a list per class and the DLL
-- tells it what was made and destroyed since it last asked.
--   M.all(className, banned) -> a new array of the class's objects (subclasses
--       too), as FindObjects(0, className, "", 0, banned, false) gives them,
--       except that class default objects and archetypes are never in it.
--       Without the DLL, an unknown class name or all 32 slots taken:
--       FindObjects itself. Objects in it may be destroyed later: callers
--       check IsValid as before.
--       Second value: the list's version, another number whenever an object
--       of the class was made or destroyed since (nil without a list). What a
--       caller worked out from the list holds while it stays (boxes.modulesNamed).
M.liveOn = type(CoopNativeTrack) == "function" and type(CoopNativeEvents) == "function"
local LIVE_BANNED = 0x30
local sets = {}             -- class name -> { slot, mark, list, addrs, pos }, or false (no slot)
local anchorAddr
local liveNoted = false
local liveVersion = 0
local function newVersion()
    liveVersion = liveVersion + 1
    return liveVersion
end

local function anchor()
    if anchorAddr then return anchorAddr end
    local c = StaticFindObject("/Script/CoreUObject.Object")
    if c and c:IsValid() then anchorAddr = c:GetAddress() end
    return anchorAddr
end

local function nameIndex(className)
    local ok, idx = pcall(function() return FName(className, EFindName.FNAME_Find):GetComparisonIndex() end)
    if ok and type(idx) == "number" and idx > 0 then return idx end
    return nil
end

local function addTo(s, o)
    local addr = o:GetAddress()
    if s.pos[addr] then return end
    local n = #s.list + 1
    s.list[n], s.addrs[n], s.pos[addr] = o, addr, n
end

local function removeFrom(s, addr)
    local i = s.pos[addr]
    if not i then return end
    local n = #s.list
    s.list[i], s.addrs[i] = s.list[n], s.addrs[n]
    s.pos[s.addrs[i]] = i
    s.list[n], s.addrs[n], s.pos[addr] = nil, nil, nil
end

local function startSet(className)
    local idx, a = nameIndex(className), anchor()
    if not (idx and a) then return nil end
    local slot, mark = CoopNativeTrack(className, idx, a)
    if not slot then return false end
    local s = { slot = slot, mark = mark, list = {}, addrs = {}, pos = {}, version = newVersion() }
    for _, o in ipairs(FindObjects(0, className, "", 0, LIVE_BANNED, false) or {}) do addTo(s, o) end
    if not liveNoted then
        liveNoted = true
        log("native: objektlistor via DLL:en (första: %s, %d objekt)", className, #s.list)
    end
    return s
end

-- Applies the changes since the set's mark; false when more changed than the
-- DLL keeps (the set is then started anew).
local function update(s)
    local mark = s.mark
    while true do
        local t = table.pack(CoopNativeEvents(s.slot, mark))
        if t[1] == nil or t[2] then return false end
        if t.n >= 3 then s.version = newVersion() end
        for i = 3, t.n, 2 do
            if t[i] == 1 then addTo(s, t[i + 1]) else removeFrom(s, t[i + 1]) end
        end
        if t[1] == mark then break end
        mark = t[1]
    end
    s.mark = mark
    return true
end

function M.all(className, banned)
    local s = M.liveOn and sets[className]
    if s and not update(s) then s = nil end
    if M.liveOn and s == nil then
        s = startSet(className)
        if s ~= nil then sets[className] = s end
    end
    if not s then return FindObjects(0, className, "", 0, banned or 0, false) or {} end
    local out = {}
    for i = 1, #s.list do out[i] = s.list[i] end
    return out, s.version
end

-- Only the new objects of a class, as the game makes them (meigrafd's fork).
--   M.follow(className) -> a follower that starts now, or nil
--   M.made(follower)    -> the objects made since the last call that still live
function M.follow(className)
    if not M.liveOn then return nil end
    local idx, a = nameIndex(className), anchor()
    if not (idx and a) then return nil end
    local slot, mark = CoopNativeTrack(className, idx, a)
    return slot and { class = className, slot = slot, mark = mark } or nil
end

function M.made(f)
    local out = {}
    while true do
        local t = table.pack(CoopNativeEvents(f.slot, f.mark))
        if t[1] == nil then break end
        for i = 3, t.n, 2 do
            if t[i] == 1 then out[#out + 1] = t[i + 1] end
        end
        if t[1] == f.mark then break end
        f.mark = t[1]
        if t[2] then break end
    end
    return out
end

-- An actor's end as it happens (native/src/hooks.hpp, meigrafd's fork). The
-- DLL goes into UE4SS' ProcessEvent hooks only at the first watchEnd.
--   M.watchEnd(actor, fn) -> tag, or nil; fn(reason) at the next pump
--       reason: 0 destroyed, 1 level change, 3 removed from the world, 4 quit
--   M.unwatchEnd(tag)
M.hooksOn = false
local hooksAsked = false
local endTags, nextTag = {}, 0

function M.hooks()
    if hooksAsked then return M.hooksOn end
    hooksAsked = true
    if type(CoopNativeHooks) ~= "function" then return false end
    local ok, on = pcall(CoopNativeHooks)
    M.hooksOn = ok and on == true
    if M.hooksOn then CoopNativeTrace(0) end
    log("native: aktörers slut %s via DLL:en", M.hooksOn and "hörs" or "hörs inte")
    return M.hooksOn
end

function M.watchEnd(actor, fn)
    if not M.hooks() or not (actor and actor:IsValid()) then return nil end
    nextTag = nextTag + 1
    local addr = actor:GetAddress()
    if not CoopNativeWatchEnd(addr, nextTag) then return nil end
    endTags[nextTag] = { fn = fn, addr = addr }
    return nextTag
end

function M.unwatchEnd(tag)
    local e = tag and endTags[tag]
    if not e then return end
    endTags[tag] = nil
    CoopNativeUnwatchEnd(e.addr, tag)
end

function M.pump()
    if not M.hooksOn then return end
    while true do
        local t = table.pack(CoopNativeEnded())
        if t.n == 0 then break end
        for i = 1, t.n, 3 do
            local e = endTags[t[i]]
            endTags[t[i]] = nil
            if e then
                local ok, err = pcall(e.fn, t[i + 1], t[i + 2])
                if not ok then log("native: ett slut gick fel: %s", tostring(err)) end
            end
        end
    end
end

-- A placed thing as the game's own save record (native/src/persist.hpp,
-- placed.lua). Bytes go into the DLL as hex: UE4SS hands a Lua string over
-- only up to its first zero byte.
M.persistOn = type(CoopNativeSaveBytes) == "function" and type(CoopNativeApplyProps) == "function"
    and type(CoopNativeRestore) == "function"
function M.saveBytes(sub, comp)
    if not M.persistOn then return nil, "no DLL" end
    return CoopNativeSaveBytes(sub:GetAddress(), comp:GetAddress())
end
local TO_HEX = {}
for i = 0, 255 do TO_HEX[string.char(i)] = string.format("%02x", i) end
function M.applyProps(sub, actor, bytes)
    if not M.persistOn then return nil, "no DLL" end
    return CoopNativeApplyProps(sub:GetAddress(), actor:GetAddress(), (bytes:gsub(".", TO_HEX)))
end
function M.restore(sub, actor, id)
    if not M.persistOn then return nil, "no DLL" end
    return CoopNativeRestore(sub:GetAddress(), actor:GetAddress(), id)
end

-- Lookups by path (StaticFindObject with one string), 250 places in the
-- mod. The game parses the path and looks up each part on every call; the
-- held weapon's effects cost about 5 ms a frame each that way (169 ms with
-- the dismantle tool, 2026-12-14). An object found once is kept here by a DLL
-- handle and answered from it while it lives; one that is gone, or never
-- found, is asked of the game as before, so the answer is the same.
-- A renamed object (its own name changed) is asked anew as well.
-- Lookups slower than SLOW_MS are counted by the line that asked, for the
-- diagnostics (M.lookupReport).
M.SLOW_MS = 0.5
local rawFind = StaticFindObject
local finds, found = {}, 0      -- path -> { handle, name index }; new since the sweep
local slow, asked, fromHandle = {}, 0, 0

-- A path with no handle is asked of the DLL first (CoopNativeFind,
-- objects.hpp: the engine's hash tables as UE4SS reads them), where a path
-- that is not there costs as little as one that is. Asked of the game from
-- Lua it took 12-16 ms each time (2026-12-14: 1100 of them in a quarter of
-- an hour, half from the cables' poll).
-- The DLL's answers are checked against the game's: the first CHECK_FIRST of
-- each kind (found, not there) and every CHECK_EVERY-th after that. The
-- checks cost what every lookup cost before; one answer that differs and the
-- DLL is not asked again in this session (the log names the path).
M.FAST = { CHECK_FIRST = 100, CHECK_EVERY = 100 }
M.fast = type(CoopNativeFind) == "function"
local fastHits, fastMisses, fastChecked, fastNoted = 0, 0, 0, false

local function fastWrong(path, what)
    M.fast = false
    log("native: DLL:ens uppslag skiljer sig från spelets för %s (%s); uppslagen går till spelet igen", path, what)
end

-- The object, and true when the answer is final (found, or not there).
local function fastFind(path)
    local r = CoopNativeFind(path)
    if r == false then return nil, false end
    local F = M.FAST
    if r == nil then
        fastMisses = fastMisses + 1
        if fastMisses <= F.CHECK_FIRST or fastMisses % F.CHECK_EVERY == 0 then
            fastChecked = fastChecked + 1
            local o = rawFind(path)
            if o and o:IsValid() then
                fastWrong(path, "the game has it, the DLL does not")
                return o, true
            end
        end
        return nil, true
    end
    fastHits = fastHits + 1
    if fastHits <= F.CHECK_FIRST or fastHits % F.CHECK_EVERY == 0 then
        fastChecked = fastChecked + 1
        local o = rawFind(path)
        if not (o and o:IsValid() and o:GetAddress() == r:GetAddress()) then
            fastWrong(path, o and o:IsValid() and "another object" or "the DLL has it, the game does not")
            return o, true
        end
    end
    if not fastNoted then
        fastNoted = true
        log("native: uppslag på sökväg via DLL:en (första: %s)", path)
    end
    return r, true
end

-- Asked at every lookup, of objects known to be there: UE4SS's own GetFName,
-- without the guard's look (nullguard.lua).
local rawCalls = require("nullguard").raw
local function nameIndexOf(o) return (rawCalls.GetFName or o.GetFName)(o):GetComparisonIndex() end
local function nameIdx(o)
    local ok, i = pcall(nameIndexOf, o)
    return ok and i or nil
end

function M.find(path, depth)
    local e = finds[path]
    if e then
        local o = CoopNativeObject(e[1])
        if o and nameIdx(o) == e[2] then
            fromHandle = fromHandle + 1
            return o
        end
        CoopNativeDrop(e[1])
        finds[path] = nil
    end
    local c0 = os.clock()
    local o, final
    if M.fast then o, final = fastFind(path) end
    if not final then
        asked = asked + 1
        o = rawFind(path)
    end
    local ms = (os.clock() - c0) * 1000
    local ok = o and o:IsValid()
    if ms >= M.SLOW_MS then
        local info = debug.getinfo(depth or 2, "Sl")
        local key = info and ((info.short_src or "?"):match("[^/\\]+$") or "?") .. ":" .. (info.currentline or 0) or "?"
        local r = slow[key]
        if not r then r = { n = 0, ms = 0, max = 0, gone = 0 } slow[key] = r end
        r.n, r.ms = r.n + 1, r.ms + ms
        if ms > r.max then r.max = ms end
        if not ok then r.gone = r.gone + 1 end
    end
    if ok and M.on then
        local h = CoopNativeHold(o:GetAddress())
        local idx = h and nameIdx(o)
        if idx then
            finds[path] = { h, idx }
            found = found + 1
            if found >= M.SWEEP_EVERY then
                found = 0
                for k, x in pairs(finds) do
                    if not CoopNativeAlive(x[1]) then
                        finds[k] = nil
                        CoopNativeDrop(x[1])
                    end
                end
            end
        elseif h then
            CoopNativeDrop(h)
        end
    end
    -- Not there is nil, whoever was asked. The game's own lookup answers with a
    -- wrapper around nothing: after a switch back to it (fastWrong) a weld to a
    -- part not loaded here had its name asked, and the game was gone (user
    -- 2026-12-15).
    return ok and o or nil
end

-- Every lookup by path goes through M.find (the other forms of
-- StaticFindObject go to the game as they are).
if M.on and type(rawFind) == "function" then
    StaticFindObject = function(a, ...)
        if type(a) == "string" and select("#", ...) == 0 then
            local o = M.find(a, 3)   -- not a tail call: the asking line stays on the stack
            return o
        end
        return rawFind(a, ...)
    end
end

-- The slowest lookup lines since the last call, or nil when none was slow.
function M.lookupReport()
    local list = {}
    for k, r in pairs(slow) do list[#list + 1] = { k = k, r = r } end
    local a, h = asked, fromHandle
    local dll = fastHits + fastMisses
    local dllText = dll > 0 and string.format(", %d through the DLL (%d not there, %d checked against the game)", dll, fastMisses, fastChecked) or ""
    slow, asked, fromHandle = {}, 0, 0
    if #list == 0 then return nil end
    table.sort(list, function(x, y) return x.r.ms > y.r.ms end)
    local parts = {}
    for i = 1, math.min(5, #list) do
        local r = list[i].r
        parts[#parts + 1] = string.format("%s %dx %.0f ms (max %.1f, %d not found)", list[i].k, r.n, r.ms, r.max, r.gone)
    end
    return string.format("%s; %d asked of the game, %d from handles%s", table.concat(parts, ", "), a, h, dllText)
end

-- A new world: handles of the left one's objects are let go.
function M.reset()
    for tag in pairs(endTags) do M.unwatchEnd(tag) end
    for _, e in pairs(finds) do CoopNativeDrop(e[1]) end
    finds, found = {}, 0
end

return M
