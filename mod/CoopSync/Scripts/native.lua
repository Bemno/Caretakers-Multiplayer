-- The C++ part's objects (native/src/objects.hpp) for the Lua modules.
--
-- A setter called from Lua goes through the UE4SS Lua layer: 20-75 us a call
-- (docs/native-plan.md), and the mod calls hundreds a frame with eight players
-- (puppets, NPC copies, vehicles and their parts, the boat). Through the DLL
-- the same call costs well under a microsecond on top of the game's own work
-- (native test: 0.25 us). Without the DLL, or for an object whose setter the
-- DLL does not take, everything stays as it was: the caller does it in Lua.
--
-- Handles: the DLL keeps a weak pointer per object. Lua knows an object by
-- its address (GetAddress, no game call) and asks the DLL only after it found
-- the object valid once; a gone object answers nil from the DLL and its handle
-- is let go, so an address used again by a new object gets a new handle.
local M = {}

local SETTER = { actor = 1, relative = 2, world = 3, relativeRotation = 4 }
local log = require("log")
local noted = {}             -- "setter+" / "setter-" logged once
local handles = {}           -- address -> handle
local held = 0               -- handles taken since the last sweep
-- Objects that are gone and never set again (an NPC copy removed) would keep
-- their entry: after this many new handles, the gone ones are let go.
M.SWEEP_EVERY = 500

M.on = type(CoopNativeSet) == "function" and type(CoopNativeHold) == "function"

local function handleOf(obj)
    local addr = obj:GetAddress()
    local h = handles[addr]
    if h then return h, addr end
    if not obj:IsValid() then return nil end
    h = CoopNativeHold(addr)
    if h then
        handles[addr] = h
        held = held + 1
        if held >= M.SWEEP_EVERY then
            held = 0
            for a, x in pairs(handles) do
                if not CoopNativeAlive(x) then
                    handles[a] = nil
                    CoopNativeDrop(x)
                end
            end
        end
    end
    return h, addr
end

-- Calls the setter (actor / relative / world / relativeRotation) in the DLL.
-- True when done there; false when the caller must call it from Lua (no DLL,
-- or a setter the DLL does not take for this object); nil when the DLL says
-- the object is gone: then nothing may touch it from Lua either, freed memory.
function M.set(obj, setter, x, y, z, pitch, yaw, roll, teleport)
    if not M.on then return false end
    local h, addr = handleOf(obj)
    if not h then return false end
    local r = CoopNativeSet(h, SETTER[setter], x, y, z, pitch, yaw, roll, teleport and true or false)
    if r == nil then
        handles[addr] = nil
        CoopNativeDrop(h)
        return nil
    end
    -- Once per setter and outcome, so the log says whether the DLL does it.
    local note = setter .. (r and "+" or "-")
    if not noted[note] then
        noted[note] = true
        pcall(function()
            local cls = obj:GetClass():GetFName():ToString()
            if r then log("native: %s set through the DLL (first: %s)", setter, cls)
            else log("native: %s not taken by the DLL for %s, set from Lua", setter, cls) end
        end)
    end
    return r
end

-- An object kept across frames without its path: a weak handle in the DLL.
-- StaticFindObject by path took about 5 ms for a component that was gone
-- (the dismantle tool's spent effects, 33 of them every frame: 169 ms,
-- 2026-12-14); the handle answers nil at once. nil without the DLL: the
-- caller keeps its path then.
function M.keep(obj)
    if not M.on or not (obj and obj:IsValid()) then return nil end
    return CoopNativeHold(obj:GetAddress())
end

-- The object of a kept handle, or nil once it is gone.
function M.get(h)
    if not h then return nil end
    return CoopNativeObject(h)
end

function M.release(h)
    if h and M.on then CoopNativeDrop(h) end
end

-- A game object kept from one tick or frame to the next: M.hold(obj) when it
-- was just got (found, handed to a hook, spawned), M.held(k) at each later use
-- -> the object while it lives, else nil (and the hold is let go). A pointer
-- kept in Lua and asked IsValid later is not safe: the game frees objects in
-- between (a cell streamed out while sailing, a save, a creature killed,
-- something dismantled), and IsValid or a field read on freed memory ends in
-- an access violation past every pcall (crashes 2026-12-18 00:23:49 and
-- 00:33:11, a field lookup on a freed object kept for a minute). Through the
-- DLL the hold is a weak pointer (object index and serial number): "gone"
-- without touching the object, and an address in use again by another object
-- answers gone too. While it lives the wrapper got at the hold is handed out
-- again (the same object at the same address), so a use costs one call that
-- makes nothing. Without the DLL the object itself is kept and asked IsValid,
-- as before. A hold no longer reachable is let go by Lua's collector as well.
local holdMeta = { __gc = function(k) if k.h then pcall(CoopNativeDrop, k.h) k.h = nil end end }
M.holdOn = type(CoopNativeHold) == "function" and type(CoopNativeAlive) == "function" and type(CoopNativeDrop) == "function"
function M.hold(obj)
    if obj == nil then return nil end
    local ok, valid = pcall(function() return obj:IsValid() end)
    if not (ok and valid) then return nil end
    local h = M.holdOn and CoopNativeHold(obj:GetAddress()) or nil
    if M.holdOn and not h then return nil end
    return setmetatable({ h = h, o = obj }, holdMeta)
end
function M.held(k)
    if not k or k.o == nil then return nil end
    if k.h then
        if CoopNativeAlive(k.h) then return k.o end
        M.unhold(k)
        return nil
    end
    local o = k.o
    local ok, valid = pcall(function() return o:IsValid() end)
    if ok and valid then return o end
    k.o = nil
    return nil
end
function M.unhold(k)
    if not k then return end
    if k.h then CoopNativeDrop(k.h) end
    k.h, k.o = nil, nil
end

-- A key -> object table whose objects are holds: t[key] = obj holds it,
-- t[key] gives it while it lives (nil once gone, and the key is let go),
-- pairs(t) walks the live ones only. For the lists a module keeps between
-- ticks (the creatures, the doors): written and read as a plain table.
function M.heldMap()
    local holds = {}
    return setmetatable({}, {
        __index = function(_, key)
            local k = holds[key]
            if not k then return nil end
            local o = M.held(k)
            if not o then holds[key] = nil end
            return o
        end,
        __newindex = function(_, key, obj)
            local k = holds[key]
            if k then M.unhold(k) end
            holds[key] = obj ~= nil and M.hold(obj) or nil
        end,
        __pairs = function()
            local key
            return function()
                while true do
                    local k
                    key, k = next(holds, key)
                    if key == nil then return nil end
                    local o = M.held(k)
                    if o then return key, o end
                    holds[key] = nil
                end
            end
        end,
    })
end

-- Whether a map (plain or M.heldMap) has a live entry: next() sees nothing
-- in a held map (its entries are behind the metatable).
function M.any(map)
    for _ in pairs(map) do return true end
    return false
end

-- Entries whose listed fields hold game objects:
--   local make = M.heldFields("comp", "owner")
--   local e = make({ comp = root, path = p })
-- e.comp gives the object while it lives, else nil; e.comp = x holds anew.
-- Other fields are plain.
function M.heldFields(...)
    local names = {}
    for _, n in ipairs({ ... }) do names[n] = "\0" .. n end
    local mt = {
        __index = function(t, k)
            local hk = names[k]
            if hk then return M.held(rawget(t, hk)) end
            return nil
        end,
        __newindex = function(t, k, v)
            local hk = names[k]
            if not hk then rawset(t, k, v) return end
            local old = rawget(t, hk)
            if old then M.unhold(old) end
            rawset(t, hk, v ~= nil and M.hold(v) or nil)
        end,
    }
    return function(t)
        local vals = {}
        for n in pairs(names) do vals[n] = rawget(t, n) rawset(t, n, nil) end
        setmetatable(t, mt)
        for n, v in pairs(vals) do t[n] = v end
        return t
    end
end

-- FindFirstOf kept in the DLL as a weak pointer; Lua's own FindFirstOf where
-- there is no DLL.
function M.first(className)
    if type(CoopNativeFirst) == "function" then return CoopNativeFirst(className) end
    local o = FindFirstOf(className)
    if o and o:IsValid() then return o end
    return nil
end

-- New objects of one class as the game makes them (native/src/created.hpp):
-- the engine tells the DLL of each, and the DLL keeps the last ones of the
-- watched class. No walk over the object list (that took 60 to 110 ms for
-- the Niagara components, 2026-12-14). nil without the DLL.
--   M.watchNew(classObject) -> a mark (count of those noted so far), or nil
--   M.newSince(mark, max)   -> the new mark, and a list of the objects of the
--                              class made after the mark that still live,
--                              newest first (at most max, 12 at most:
--                              Lua's stack room for a C function)
M.newOn = type(CoopNativeWatchNew) == "function" and type(CoopNativeNewSince) == "function"
function M.watchNew(classObject)
    if not (M.newOn and classObject and classObject:IsValid()) then return nil end
    return CoopNativeWatchNew(classObject:GetAddress())
end

function M.newSince(mark, max)
    if not M.newOn then return nil, {} end
    local t = table.pack(CoopNativeNewSince(mark, max or 12))
    local list = {}
    for i = 2, t.n do list[#list + 1] = t[i] end
    return t[1], list
end

-- The live objects of a class (native/src/live.hpp), for the polls that
-- asked FindObjects for a whole class every few seconds: each answer made a
-- new Lua object of every one, hundreds per poll. Here Lua keeps a list per
-- class and the DLL tells it what was made and destroyed since it last
-- asked; an unchanged class costs one call that finds nothing.
--   M.all(className, banned) -> a new array of the class's objects
--       (subclasses too), as FindObjects(0, className, "", 0, banned, false)
--       gives them, except that class default objects and archetypes are
--       never in it. Without the DLL, a class whose name is not known yet, or
--       with all the DLL's slots taken: FindObjects itself (FindAllOf when
--       banned is nil, for the callers that used it).
-- The array is the caller's (a copy): a pass that walks it over several
-- ticks is not changed under it. Objects in it may be freed later: one kept
-- past this tick is asked M.liveSet (or held, M.hold) before it is touched,
-- never IsValid alone (freed memory, an access violation past every pcall).
-- The second value is the list's version: a number that is another one
-- whenever an object of the class was made or destroyed since (nil without a
-- list). A caller that keeps what it worked out from the list can keep it
-- for as long as the version stays (boxes.modulesNamed).
M.liveOn = type(CoopNativeTrack) == "function" and type(CoopNativeEvents) == "function"
M.LIVE_BANNED = 0x30
local sets = {}             -- class name -> { slot, mark, list, addrs, pos } or false (no slot)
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

-- False when no object of the class can be here: the game has never heard
-- its name. Without the DLL's lists it is not asked (true).
function M.known(className)
    return not M.liveOn or nameIndex(className) ~= nil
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

-- The DLL watches up to 256 classes (live.hpp) and the mod asks for some 40.
-- With 32 the last ones asked were refused, and nothing said so: a guest's
-- game walked the switches and the loose pieces with FindObjects at every
-- ask and did not hear of the level's builders (2026-12-20). A refusal is an
-- error line now, once per class.
local refused = {}
local function noSlot(className)
    if refused[className] then return end
    refused[className] = true
    log.error("native: the DLL does not watch %s (no slot left), its objects are walked or not heard of", className)
end

local function startSet(className)
    local idx, a = nameIndex(className), anchor()
    if not (idx and a) then return nil end
    local slot, mark = CoopNativeTrack(className, idx, a)
    if not slot then noSlot(className) return false end
    local s = { slot = slot, mark = mark, list = {}, addrs = {}, pos = {}, version = newVersion() }
    for _, o in ipairs(FindObjects(0, className, "", 0, M.LIVE_BANNED, false) or {}) do addTo(s, o) end
    if not liveNoted then
        liveNoted = true
        log.debug("native: live object lists through the DLL (first: %s, %d objects)", className, #s.list)
    end
    return s
end

-- Applies the changes since the set's mark; false when more changed than the
-- DLL keeps (the set is then started anew).
local function update(s)
    local mark = s.mark
    while true do
        local t = table.pack(CoopNativeEvents(s.slot, mark))
        if t[1] == nil then return false end
        if t[2] then return false end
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
    if not s then
        -- Without a list: what the caller asked before (banned nil: FindAllOf).
        if banned == nil then return FindAllOf(className) or {} end
        return FindObjects(0, className, "", 0, banned, false) or {}
    end
    local out = {}
    for i = 1, #s.list do out[i] = s.list[i] end
    return out, s.version
end

-- For a walk over a list from M.all that goes on over several ticks: the
-- class's live objects now, address -> position, or nil without a DLL list.
-- The DLL takes an object out when the engine frees it, so an address not in
-- it is freed and must not be touched (its IsValid is an access violation
-- past every pcall); GetAddress on the kept wrapper touches nothing. Asked
-- once per tick's slice, not kept.
function M.liveSet(className)
    local s = M.liveOn and sets[className]
    if not s then return nil end
    if not update(s) then
        M.all(className, M.LIVE_BANNED)
        s = sets[className]
        if not s then return nil end
    end
    return s.pos
end

-- Only the new objects of a class, as the game makes them, for a module that
-- waits for one (the same DLL lists; no list of the class is kept in Lua).
--   M.follow(className) -> a follower that starts now, or nil (no DLL, or the
--                          game has never heard the class's name)
--   M.made(follower)    -> the objects made since the last call that still live
-- One call that finds nothing is all an idle frame costs. When more changed
-- than the DLL keeps, the follower starts anew from now.
function M.follow(className)
    if not M.liveOn then return nil end
    local idx, a = nameIndex(className), anchor()
    if not (idx and a) then return nil end
    local slot, mark = CoopNativeTrack(className, idx, a)
    if not slot then noSlot(className) return nil end
    return { class = className, slot = slot, mark = mark }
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

-- Which objects of a class are new, and which changed in the fields named
-- (native/src/fields.hpp): compared in the DLL's own memory, well under a
-- microsecond an object, for what the game sets in its own C++ where no hook
-- hears of it.
--   M.fields(classPath, fields) -> a watch, or nil (no DLL, class not loaded,
--       a field not there). fields: names with ";" between them, "Part>Field"
--       for a field of the object a pointer field holds. The objects there
--       are now are taken as they are.
--   M.changed(watch, fn) calls fn(object, made) for every object made
--       (made true) or changed since the last call.
M.fieldsOn = type(CoopNativeFieldsWatch) == "function" and type(CoopNativeFieldsChanged) == "function"
function M.fields(classPath, names)
    if not M.fieldsOn then return nil end
    local cls = StaticFindObject(classPath)
    if not (cls and cls:IsValid()) then return nil end
    local className = classPath:match("[^.]+$")
    local idx = nameIndex(className)
    return idx and (CoopNativeFieldsWatch(className, idx, cls:GetAddress(), names))
end

function M.changed(watch, fn)
    while true do
        local t = table.pack(CoopNativeFieldsChanged(watch))
        if t.n == 0 then return end
        for i = 1, t.n, 2 do fn(t[i + 1], t[i] == 1) end
    end
end

-- Lookups by path (StaticFindObject with one string), 250 places in the
-- mod. The game parses the path and looks up each part on every call; the
-- held weapon's effects cost about 5 ms a frame each that way (169 ms with
-- the dismantle tool, 2026-12-14). An object found once is kept here by a DLL
-- handle and answered from it while it lives; one that is gone, or never
-- found, is asked of the game as before, so the answer is the same.
-- One that has another name since, or sits in something that has, is asked anew
-- as well: what the game unloads it renames and leaves valid for up to a
-- minute, and only the actor's name changes, not its component's (objects.hpp).
-- Lookups slower than SLOW_MS are counted by the line that asked, for the
-- diagnostics (M.lookupReport).
M.SLOW_MS = 0.5
local rawFind = StaticFindObject
local finds, found = {}, 0      -- path -> { handle }; new since the sweep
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
-- An object the game has and the DLL not yet is one being loaded right now:
-- the game's own lookup walks every object, the DLL the engine's hash tables,
-- which the loader fills a little later. It came once or twice in every
-- session, always an asset loaded as it was first used (M_Dismantle_Disk,
-- M_laser_dot, M_receiver_Glow, M_Waterjet_Small; 25 reports of 2026-12-17),
-- and turned the DLL off for the rest of the session: every lookup of a path
-- not there cost the game's 12-20 ms again, 600 ms in 5 s at the host's
-- machines (user 2026-12-17, 22:47: "it lags"). Such a path is answered by the
-- game's object (and its handle after that); the DLL stays on, up to
-- LATE_MAX such paths in a session (more is no loading any more).
-- The other way round as well: an actor of a map cell streaming in (user
-- 2026-12-18) and a blueprint class just loading (test copies, 2026-12-19) were
-- in the tables and not yet given out by the game, and one such path turned
-- the DLL off. The DLL leaves out what is still loading; what the game
-- withholds all the same is not there, as the game says.
M.FAST = { CHECK_FIRST = 100, CHECK_EVERY = 100, LATE_MAX = 20 }
M.fastLate = {}       -- path -> true: the game had it before the DLL (loading)
local fastLateN = 0
M.fast = type(CoopNativeFind) == "function"
local fastHits, fastMisses, fastChecked, fastNoted = 0, 0, 0, false

local function fastWrong(path, what)
    M.fast = false
    log.error("native: the DLL's lookup differs from the game's for %s (%s); lookups go to the game again", path, what)
end

-- Still being loaded, by the engine's internal flags (objects.hpp, kAsyncLoading).
-- The game's lookup from Lua gives such an object out; an actor made of a class
-- half loaded crashed the game (2026-12-19), so here it is not there yet.
local ASYNC_LOADING = 0x08000000 | 0x00400000 | 0x04000000
local function stillLoading(o)
    local ok, l = pcall(function() return o:HasAnyInternalFlags(ASYNC_LOADING) end)
    return ok and l == true
end

-- The object, and true when the answer is final (found, or not there).
local function fastFind(path)
    local r, loading = CoopNativeFind(path)
    if r == false then return nil, false end
    -- The DLL sees it loading: not there yet, and the game need not be asked.
    if r == nil and loading then return nil, true end
    local F = M.FAST
    -- One of the two has it, the other not: loading, up to LATE_MAX paths.
    local function late(which, said)
        if not M.fastLate[path] then
            M.fastLate[path] = true
            fastLateN = fastLateN + 1
        end
        if fastLateN > F.LATE_MAX then
            fastWrong(path, string.format("%s, %d paths so", which, fastLateN))
        else
            log.warn("native: %s is %s (being loaded), the game's answer taken (%d such paths this session)", path, said, fastLateN)
        end
    end
    if r == nil then
        fastMisses = fastMisses + 1
        if fastMisses <= F.CHECK_FIRST or fastMisses % F.CHECK_EVERY == 0 then
            fastChecked = fastChecked + 1
            local o = rawFind(path)
            if o and o:IsValid() and not stillLoading(o) then
                late("the game has it, the DLL does not", "in the game, not yet in the DLL's tables")
                return o, true
            end
        end
        return nil, true
    end
    fastHits = fastHits + 1
    if fastHits <= F.CHECK_FIRST or fastHits % F.CHECK_EVERY == 0 then
        fastChecked = fastChecked + 1
        local o = rawFind(path)
        if not (o and o:IsValid()) then
            late("the DLL has it, the game does not", "in the DLL's tables, not yet given out by the game")
            return nil, true
        end
        if o:GetAddress() ~= r:GetAddress() then
            fastWrong(path, "another object")
            return o, true
        end
    end
    if not fastNoted then
        fastNoted = true
        log("native: lookups by path through the DLL (first: %s)", path)
    end
    return r, true
end

function M.find(path, depth)
    local e = finds[path]
    if e then
        local o = CoopNativeObject(e[1], true)
        if o then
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
        if o and o:IsValid() and stillLoading(o) then o = nil end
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
        if h then
            finds[path] = { h }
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

-- The game's own calls, heard in the DLL (native/src/hooks.hpp) -------------
--
-- What the mod learned by looking again every so often, the game tells as
-- it happens: an actor's end (with the reason and the calls it happened in),
-- and any function of the game after it returned. M.pump hands them out once
-- a tick; nothing is called inside the game's own call.
--   M.watchEnd(actor, fn) -> a tag, or nil without the DLL's hooks.
--       fn(reason, text) once, when the actor ends play. reason: the
--       engine's EEndPlayReason (M.END_REASON names it).
--   M.unwatchEnd(tag)
--   M.onCall(functionPath, fn) -> true when hooked. fn(object) after each
--       call of that function, at the next pump.
--   M.onName(functionPath, fn) -> true when hooked. fn(object, name) for each
--       call of a native function whose first parameter is a name, also the
--       blueprints' calls, which onCall does not hear of (they go straight
--       into the engine). A name a blueprint works out inside the call is not
--       told, nor is a call from the game's C++.
-- TRACE: 1 keeps the ProcessEvent calls running per thread, so an end says
-- which script call it happened in (13 ns a call instead of 10, native
-- test); 2 keeps script-to-script calls as well; 0 keeps none.
M.TRACE = 1
M.END_REASON = { [0] = "destroyed", "level change", "end of play in the editor", "removed from the world", "quit" }
M.hooksOn = false
local hooksAsked = false
local endTags, nextTag = {}, 0       -- tag -> { fn, addr }
local callFns, nextCall = {}, 0      -- id -> fn
local lostCalls = 0
local statsAt, statsPE, statsScript = nil, 0, 0

function M.hooks()
    if hooksAsked then return M.hooksOn end
    hooksAsked = true
    if type(CoopNativeHooks) ~= "function" then return false end
    local ok, on = pcall(CoopNativeHooks)
    M.hooksOn = ok and on == true
    if M.hooksOn then
        CoopNativeTrace(M.TRACE)
        log("native: the game's calls are heard through the DLL (actor ends, functions; calls kept: level %d)", M.TRACE)
    else
        log("native: the game's calls are not heard (UE4SS has no hooks here)")
    end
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

-- The journal of the game's calls (hooks.hpp): every call is counted per
-- function in the DLL, and the calls of a function called at most `rare`
-- times in this window and the one before are kept with their time.
-- level 0 off, 1 ProcessEvent calls, 2 calls from script too.
function M.journalOn(level, windowSeconds, rare)
    if not M.hooks() or type(CoopNativeJournalOn) ~= "function" then return false end
    return CoopNativeJournalOn(level, math.floor(windowSeconds * 1000), rare) == true
end

-- What was kept since the last ask: { { age (s), function, object }, ... },
-- then how many were lost (more than the DLL keeps) and how many calls were
-- of functions it had no room to count.
function M.journal()
    local out, lost, unjudged = {}, 0, 0
    if type(CoopNativeJournal) ~= "function" then return out, lost, unjudged end
    while true do
        local t = table.pack(CoopNativeJournal())
        lost, unjudged = lost + (t[1] or 0), unjudged + (t[2] or 0)
        if t.n <= 2 then break end
        for i = 3, t.n, 3 do out[#out + 1] = { t[i] / 1000, t[i + 1], t[i + 2] } end
    end
    return out, lost, unjudged
end

function M.onCall(functionPath, fn)
    if not M.hooks() then return false end
    local f = rawFind(functionPath)
    if not (f and f:IsValid()) then return false end
    nextCall = nextCall + 1
    if CoopNativeHookFn(f:GetAddress(), nextCall) ~= true then return false end
    callFns[nextCall] = fn
    return true
end

-- The same, told with the object the function was given as its first
-- parameter: fn(object, address, class, path). The given object may be gone
-- by then (a "destroyed" handler's), so it comes as address and text, never as
-- an object. Only for a function whose first parameter is an object: that is
-- checked here, the DLL reads 8 bytes as one.
local argFns = {}                    -- id -> fn
function M.onCallArg(functionPath, fn)
    if type(CoopNativeHookArg) ~= "function" or not M.hooks() then return false end
    local f = rawFind(functionPath)
    if not (f and f:IsValid()) then return false end
    local isObject = false
    local ok = pcall(function()
        f:ForEachProperty(function(p)
            isObject = p:IsA(PropertyTypes.ObjectProperty) == true
            return true
        end)
    end)
    if not (ok and isObject) then
        log("native: %s is not heard with its parameter (its first one is not an object)", functionPath)
        return false
    end
    nextCall = nextCall + 1
    if CoopNativeHookArg(f:GetAddress(), nextCall) ~= true then return false end
    argFns[nextCall] = fn
    return true
end

local function pumpArgs()
    if next(argFns) == nil then return end
    while true do
        local t = table.pack(CoopNativeArgEvents())
        lostCalls = lostCalls + (t[1] or 0)
        if t.n <= 1 then return end
        for i = 2, t.n, 5 do
            local fn = argFns[t[i]]
            if fn then
                local ok, err = pcall(fn, t[i + 1], t[i + 2], t[i + 3], t[i + 4])
                if not ok then log.error("native: a call's handler failed: %s", tostring(err)) end
            end
        end
    end
end

local nameFns = {}                   -- id -> fn
function M.onName(functionPath, fn)
    if type(CoopNativeHookName) ~= "function" or not M.hooks() then return false end
    local f = rawFind(functionPath)
    if not (f and f:IsValid()) then return false end
    local id = #nameFns + 1
    if CoopNativeHookName(f:GetAddress(), id) ~= true then return false end
    nameFns[id] = fn
    return true
end

-- The names since the last look, each to its fn. Pumped once a tick; who needs
-- them in the same frame asks itself.
function M.pumpNames()
    if #nameFns == 0 then return end
    while true do
        local t = table.pack(CoopNativeNameEvents())
        lostCalls = lostCalls + (t[1] or 0)
        if t.n <= 1 then return end
        for i = 2, t.n, 3 do
            local fn = nameFns[t[i]]
            if fn then
                local ok, err = pcall(fn, t[i + 1], t[i + 2])
                if not ok then log.error("native: a name's handler failed: %s", tostring(err)) end
            end
        end
    end
end

-- Once a tick (main.lua): the ends and calls since the last one.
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
                if not ok then log.error("native: an end's handler failed: %s", tostring(err)) end
            end
        end
    end
    M.pumpNames()
    pumpArgs()
    if nextCall == 0 then return end
    while true do
        local t = table.pack(CoopNativeFnEvents())
        lostCalls = lostCalls + (t[1] or 0)
        if t.n <= 1 then break end
        for i = 2, t.n, 2 do
            local fn = callFns[t[i]]
            if fn then
                local ok, err = pcall(fn, t[i + 1])
                if not ok then log.error("native: a call's handler failed: %s", tostring(err)) end
            end
        end
    end
end

-- How many of the game's calls the DLL saw a second since the last report,
-- or nil (for the diagnostics: the DLL's part of a frame is this times the
-- cost per call).
function M.hookReport()
    if not M.hooksOn then return nil end
    local pe, script = CoopNativeHookStats()
    local t = os.clock()
    local text
    if statsAt and t > statsAt then
        local dt = t - statsAt
        text = string.format("%.0f ProcessEvent and %.0f script calls a second heard%s", (pe - statsPE) / dt, (script - statsScript) / dt,
            lostCalls > 0 and string.format(", %d call events lost", lostCalls) or "")
    end
    statsAt, statsPE, statsScript, lostCalls = t, pe, script, 0
    return text
end

-- An actor made in one step (native/src/spawn.hpp): the game's deferred
-- spawn at its place, with the settings in before it begins play.
--   M.spawn(context, class, loc, rot, settings) -> the actor, or nil and why.
--       A second answer "settings" with an actor: made, but as the game sets it.
--   context: any object of the world (the player's pawn).
--   settings: "Name:u8=3;Name:f32=0" (bytes and one-byte enums, floats).
M.spawnOn = type(CoopNativeSpawn) == "function"
local staticsAddr
function M.spawn(context, class, loc, rot, settings)
    if not M.spawnOn then return nil, "no DLL" end
    if not staticsAddr then
        local gs = rawFind("/Script/Engine.Default__GameplayStatics")
        if not (gs and gs:IsValid()) then return nil, "no GameplayStatics" end
        staticsAddr = gs:GetAddress()
    end
    if not (context and context:IsValid() and class and class:IsValid()) then return nil, "no world or class" end
    return CoopNativeSpawn(staticsAddr, context:GetAddress(), class:GetAddress(), loc.X, loc.Y, loc.Z,
        rot.Pitch or 0, rot.Yaw or 0, rot.Roll or 0, settings or "")
end

-- A placed thing as the game's own save record (native/src/persist.hpp,
-- placed.lua). Each answers nil and why when the DLL or the game refuses.
-- Bytes go into the DLL as hex: UE4SS hands a Lua string over only up to its
-- first zero byte.
--   M.saveBytes(subsystem, component, fresh) -> the record's bytes (fresh: written anew now)
--   M.applyProps(subsystem, actor, bytes)    -> true when the actor took the
--                                               record's saved properties
--   M.restore(subsystem, actor, id)          -> true when the game restored it
--                                               (an empty record with this id)
M.persistOn = type(CoopNativeSaveBytes) == "function" and type(CoopNativeApplyProps) == "function"
    and type(CoopNativeRestore) == "function"
--   M.saveHas(subsystem, id) -> does the world's save know this id, loaded or
--       not? nil without an answer (no DLL, the game's table not as expected).
function M.saveHas(sub, id)
    if not M.persistOn or type(CoopNativeSaveHas) ~= "function" then return nil end
    return (CoopNativeSaveHas(sub:GetAddress(), id))
end
--   M.saveNames(subsystem, component) -> how many names of save components the DLL knows
--       now. It tells a thing that is not loaded by them and learns them from
--       what is. First asked while the player was away from everything, it
--       knew none of the cables there: each was made a second time beside the
--       real one (two copies on one PC, 2026-12-19). So told after each pass,
--       and of a component going with a name not seen before.
function M.saveNames(sub, comp)
    if not M.persistOn or type(CoopNativeSaveNames) ~= "function" then return nil end
    return (CoopNativeSaveNames(sub:GetAddress(), comp and comp:GetAddress() or 0))
end
-- fresh: the record written anew from the thing as it is now (the stored
-- one is the last save's).
function M.saveBytes(sub, comp, fresh)
    if not M.persistOn then return nil, "no DLL" end
    return CoopNativeSaveBytes(sub:GetAddress(), comp:GetAddress(), fresh and 1 or 0)
end
local TO_HEX = {}
for i = 0, 255 do TO_HEX[string.char(i)] = string.format("%02x", i) end
function M.hex(bytes) return (bytes:gsub(".", TO_HEX)) end
function M.applyProps(sub, actor, bytes)
    if not M.persistOn then return nil, "no DLL" end
    return CoopNativeApplyProps(sub:GetAddress(), actor:GetAddress(), M.hex(bytes))
end
function M.restore(sub, actor, id)
    if not M.persistOn then return nil, "no DLL" end
    return CoopNativeRestore(sub:GetAddress(), actor:GetAddress(), id)
end

-- What players set at modules (native/src/settings.hpp, sigsync.lua): the
-- saved properties of watched actors compared in memory, 0.2 us an actor
-- (390 modules: 77 us, test game 2026-12-19).
--   M.settings.ignore(names)     names: a set of properties that are state
--   M.settings.watch(actor, tag) -> how many are compared (0: none, not watched)
--   M.settings.look(tag)         -> the names that differ since the last look,
--                                   ";" between them; nil when it is gone
--   M.settings.scan(us)          -> tag, names [, ...] of those that differ
--   M.settings.drop(tag)
M.settings = type(CoopNativeSettingsScan) == "function" and {
    ignore = function(names)
        local list = {}
        for n in pairs(names) do list[#list + 1] = n end
        table.sort(list)
        return CoopNativeSettingsIgnore(table.concat(list, ";"))
    end,
    watch = function(actor, tag) return CoopNativeSettingsWatch(actor:GetAddress(), tag) end,
    look = function(tag) return CoopNativeSettingsLook(tag) end,
    scan = function(us) return CoopNativeSettingsScan(us) end,
    drop = function(tag) CoopNativeSettingsDrop(tag) end,
} or nil

-- A saved value of the game as text and back, by the game's own conversion
-- (native/src/proptext.hpp, committee.lua): whole structs and maps, which
-- UE4SS' Lua can neither copy nor hand to a function.
--   M.text.get(obj, "A.B")         -> text; nil, why
--   M.text.set(obj, "A.B", text)   -> true; nil, why (nothing is changed then)
--   M.text.call(obj, "Function", text, ...) -> true [, what it gives out]; nil, why
--   M.text.watch(obj, "A.B", tag)  -> true; nil, why
--   M.text.changed(tag)            -> differs from the last look; nil when it is gone
--   M.text.drop(tag)
M.text = type(CoopNativeTextGet) == "function" and {
    get = function(obj, path) return CoopNativeTextGet(obj:GetAddress(), path) end,
    set = function(obj, path, text) return CoopNativeTextSet(obj:GetAddress(), path, text) end,
    call = function(obj, fn, ...) return CoopNativeTextCall(obj:GetAddress(), fn, ...) end,
    watch = function(obj, path, tag) return CoopNativeTextWatch(obj:GetAddress(), path, tag) end,
    changed = function(tag) return CoopNativeTextChanged(tag) end,
    drop = function(tag) CoopNativeTextDrop(tag) end,
} or nil

-- One native function of the game held for single objects, and a float that
-- falls with an actor (native/src/gate.hpp, growth.lua).
--   M.gate.hold(functionPath, obj, holder, field) -> true; nil, why
--       while the function runs for obj, the holder's bool field reads true
--   M.gate.ward(actor, obj, field) -> true; nil, why
--       the actor destroyed: obj's float field is set to 0 if it is above
--   M.gate.clear()                 nothing is held or warded any more
--   M.gate.told() -> calls held, ends not heard, the objects whose float fell
M.gate = type(CoopNativeGate) == "function" and {
    hold = function(functionPath, obj, holder, field)
        local f = rawFind(functionPath)
        if not (f and f:IsValid()) then return nil, "no such function" end
        return CoopNativeGate(f:GetAddress(), obj:GetAddress(), holder:GetAddress(), field)
    end,
    ward = function(actor, obj, field) return CoopNativeWard(actor:GetAddress(), obj:GetAddress(), field) end,
    clear = function() CoopNativeGateClear() end,
    told = function() return CoopNativeGateTold() end,
} or nil

-- The laying preview of a mounted cable (native/src/tube.hpp, layview.lua).
--   M.tubeRead(mesh) -> sides, radius, points (three float32 a point, the
--                       component's frame); false with no preview; nil and why
--   M.tubeDraw(mesh, sides, radius, line) -> true, or nil and why
M.tubeOn = type(CoopNativeTubeRead) == "function" and type(CoopNativeTubeDraw) == "function"
function M.tubeRead(mesh)
    if not M.tubeOn then return nil, "no DLL" end
    return CoopNativeTubeRead(mesh:GetAddress())
end
function M.tubeDraw(mesh, sides, radius, line)
    if not M.tubeOn then return nil, "no DLL" end
    return CoopNativeTubeDraw(mesh:GetAddress(), sides, radius, line)
end

function M.reset()
    for tag in pairs(endTags) do M.unwatchEnd(tag) end
    if M.on then for _, h in pairs(handles) do CoopNativeDrop(h) end end
    handles, held = {}, 0
    for _, e in pairs(finds) do CoopNativeDrop(e[1]) end
    finds, found = {}, 0
    -- The lists held the left world's objects; the DLL keeps watching.
    for k, s in pairs(sets) do if s then sets[k] = nil end end
end

return M
