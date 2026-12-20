-- The settings of the signal modules of Update 8 (chips with their program,
-- processors, sequencers, switches, sensors, displays, actuators, logic
-- gates): what one player sets in a module's screen is set in every game
-- (user 2026-12-17: "Level > 0.35" set in a chip at the host, the guests'
-- chip kept its old program).
--
-- Whole, not picked: the module's own saved properties, as the game writes
-- them into its save record (native.saveBytes, the actor's ByteData, the last
-- one in the record; persist_rec.hpp), go over as they are and are put into
-- the other games' module with the game's own reader (native.applyProps).
-- So every setting the game saves goes along, also ones no one listed here
-- (a chip's program has fixed arrays that Lua cannot read, Sources[3] and
-- Params[3]).
--
-- Fresh: the record is written anew from the module as it is now
-- (native.saveBytes(.., true)). The stored one is the last save's: a chip's
-- new program was not in it until the game saved, and nothing was sent
-- (21:23 session, user: "the value of a signal chip is not synced").
--
-- Settings, not state: a module also saves what it is doing (a chip's
-- Runtime, a processor's timer and held value, a sequencer's step). That
-- changes by itself while it runs, and each game runs its own from the same
-- inputs. The ones holding state are named in STATE; the rest go over. A block
-- is split at its properties (M.tagsOf, the game's tagged layout: name, type
-- tree, size, flags, value) and only the settings are sent; the game's
-- reader sets the properties a block holds and leaves the others alone. One
-- of every module the game has was built and left alone for two minutes
-- (2026-12-19, 634 modules): of those with a settings screen only a
-- processor's bState moved. One not named here that keeps changing is taken
-- for state after LEARN sends, and the log names it.
--
-- Which: everything whose interactive part opens a settings dialog
-- (InteractiveObjectComponent.DialogWidget), no list of classes. That is
-- every module with a settings screen of Update 8, the ones without the
-- game's property interface too (chips, stock sensor and controller, item
-- request), and will be the next update's. There was a list here: it lacked
-- the horn, the wireless relay, the conveyor junction, the item filter, the
-- vacuum, the stock controller and the item request, and named a class the
-- update had taken out.
--
-- Seen: the DLL keeps a copy of each one's saved properties and compares
-- (settings.hpp), all of the world's in well under 0.1 ms, so a change is
-- seen wherever the module stands and whoever made it. The game has an event
-- for a change in a dialog (VoyagePropertyInterface:OnPropertyChanged, heard
-- live): it comes when a dialog is opened too, with nothing changed, up to
-- 180 times a second in one case, and the chip's editor does not have it.
-- The record (a chip's: 48 kB, 1 ms) is written only for one that differs.
--
-- A module that has just come into the world (SETTLE s) is still being given
-- its saved state by the game: what changes then is not a player's. After it,
-- the last word about it (net.lua's object store) is put in if it says
-- something else: a module that was not loaded here when it was set.
--
-- Applied: the block from the other game is put into the module found by its
-- key (power.keyOf / resolveKey), then the module is told each property that
-- changed, as the dialog tells it (OnPropertyChanged). Without that a logic
-- gate kept its old operation in the part that does the work and a relay
-- stayed unlinked, though both showed the new value (test game 2026-12-19).
-- A chip runs a new program by itself. It is never given back through
-- SetProgram from Lua: Lua cannot read the program's fixed arrays, and the
-- chip came out empty.
--
-- Addresses: a processor or chip names the module it reads or drives by a
-- number (SourceModuleAddress, TargetModuleAddress; that module's
-- ModuleAddressCached). It is the same in every game for a module from the
-- save, another one in each for one built in this session. So the line says
-- which module each number is, by its key, and the other game puts its own
-- number in.
--
-- Readings: what a sensor measures (wind, heading, depth, light, nearness,
-- warmth) comes from the host. Each game measured for itself, once a second,
-- from its own wind and its own copy of the boat; the values went apart
-- (user 2026-12-17: the wind sensor's value differed), and with them every
-- chip, display and valve fed by it. The host sends the readings of its
-- sensors that changed (sensv, every SENSOR_EVERY s, all of them every
-- SENSOR_FULL s); a guest puts each one into its sensor (CurrentValue) and
-- out on the sensor's socket as the sensor does (ModuleComponent's
-- SetSignalOutput*, tried at the host with the value it had). The guest's
-- game still samples by itself (on a timer the mod cannot reach), so the
-- host's value is put back in every tick when it differs; a sensor the
-- host has not named for SENSOR_STALE s (out of its area) measures for
-- itself again.
local log = require("log")
local native = require("native")
local M = {}
local CFG = {
    ENABLED = true,
    SCAN_US = 200,        -- microseconds a tick for comparing (all of a world's take less)
    FIND_PER_TICK = 100,  -- interactive parts looked at a tick after the world loaded (about 1 ms)
    SETTLE = 5,           -- s after a module came in which changes are the game loading it
    SEND_EVERY = 0.3,     -- s between two sends of one module (a slider being dragged)
    LEARN = { SENDS = 240, SECONDS = 120 },  -- one property sent so often in that time is state: at most
                          -- 400 sends fit in it, so a slider would have to be dragged for 72 s of them
    WAIT = 60,            -- s a block for a module not found here is tried again with each index pass
    MAX_HEX = 200000,     -- a block's hex at most (a chip's program: 43 kB, 86 kB as hex)
    SENSOR_EVERY = 0.25,  -- s between two sends of changed readings (the game samples once a second)
    SENSOR_FULL = 5,      -- s between two sends of every reading (a guest that joined meanwhile)
    SENSOR_STALE = 3,     -- s without the host's word after which a guest's sensor is its own again
    SHOW_EVERY = 10,      -- s between two debug lines of how often readings were put back
}
M.CFG = CFG

-- Saved properties that hold what a module is doing, not what a player set
-- (read out of every module there is, 2026-12-17 and 2026-12-19).
M.STATE = {
    Runtime = true,                                   -- chip: rows' values, timers, outputs sent
    bState = true, bPrevA = true, bPrevB = true, bPrevC = true, Timer = true, Count = true,
    DelayQueue = true, Delayed = true, GateHeld = true, Accumulator = true, bPrimed = true,
    PidIntegral = true, ValueA = true, ValueB = true, Result = true, Held = true,  -- processor
    bRunning = true, CurrentStep = true, StepElapsed = true,         -- sequencer
    EditStep = true,                                                 -- sequencer: the step its screen shows
    InputValue = true, CurrentValue = true, Fraction = true,         -- actuator, sensor, display
    ControlValue = true, bHasSignal = true,                          -- valve
    HonkRemaining = true,                                            -- horn
    SplitCounter = true, HeldItems = true,                           -- conveyor junction: items passing
    RequestQueue = true,                                             -- item request: what is on its way
}

local net, localPC
local function now() return os.clock() end
local watched = {}    -- tag -> { actor (held), addr, cls, told, at, sentAt, names }
local tagOf = {}      -- address -> tag
local nextTag = 0
local young = {}      -- tags that came in last, in order: still settling
local dirty = {}      -- tags with a change to send, in order
local learned = {}    -- class -> { property = true }: state no one named here
local waiting = {}    -- key -> until when its block is tried again
local waitPass
local finder          -- { follow, list, at }: the interactive parts of this world
local finderAt = -100
local refKey = {}     -- a module's address (8 bytes) -> its key and component

local NAME = "\9\0\0\0ByteData\0"

-- Readings (see the top). Signal types: EVoyageSignalType.
local T_BOOL, T_INT, T_FLOAT, T_VECTOR = 1, 2, 3, 4
local sentReading = {}  -- host: key -> the reading text last sent
local lastSensor, lastFull = -100, -100
local hostReading = {}  -- guest: key -> { t, s, x, y, z, at, actor }
-- The sensor and the queued modules are holds (native.hold): kept for as long
-- as the host sends, and the game frees one dismantled or streamed out.
local readingEntry = require("native").heldFields("actor")
local putBack, lastShow = 0, -100

-- The actor's own saved properties in a record: after the last ByteData name,
-- size (int32), a flag byte, count (int32, size less 4), the bytes.
function M.propsOf(rec)
    if type(rec) ~= "string" then return nil end
    local n, from = nil, 1
    while true do
        local i = rec:find(NAME, from, true)
        if not i then break end
        n, from = i, i + 1
    end
    if not n then return nil end
    local s = n + #NAME
    for p = s, math.min(#rec - 8, s + 127) do
        local size, num = string.unpack("<i4", rec, p), string.unpack("<i4", rec, p + 5)
        if num > 0 and size == num + 4 and p + 9 + num - 1 <= #rec then return rec:sub(p + 9, p + 8 + num) end
    end
    return nil
end

-- A block's top-level properties, the game's tagged layout (UE 5.4 and on):
-- a name (int32 length, text with its 0), the type as a tree (each node a
-- name and an int32 count of the nodes under it, read depth first), int32
-- size, a flag byte (1: an int32 array index follows, 2: a 16-byte guid; 4,
-- extensions: not seen, not read), then size bytes; "None" ends the list.
-- A block begins with one byte before its first property (0 in all read).
-- -> { head = bytes before the first, list = { {name, from, to} }, tail =
-- from "None" on }, or nil when it is not this layout.
local function str(b, p)
    if p + 3 > #b then return nil end
    local n = string.unpack("<i4", b, p)
    if n < 1 or n > 1024 or p + 3 + n > #b then return nil end
    if b:byte(p + 3 + n) ~= 0 then return nil end
    return b:sub(p + 4, p + 2 + n), p + 4 + n
end
local function typeTree(b, p, depth)
    if depth > 8 then return nil end
    local _, q = str(b, p)
    if not q or q + 3 > #b then return nil end
    local n = string.unpack("<i4", b, q)
    q = q + 4
    if n < 0 or n > 16 then return nil end
    for _ = 1, n do
        q = typeTree(b, q, depth + 1)
        if not q then return nil end
    end
    return q
end
function M.tagsOf(b)
    if type(b) ~= "string" or #b < 10 then return nil end
    local p, list = 2, {}
    while true do
        local name, q = str(b, p)
        if not name then return nil end
        if name == "None" then return { head = b:sub(1, 1), list = list, tail = b:sub(p) } end
        q = typeTree(b, q, 0)
        if not q or q + 4 > #b then return nil end
        local size, flags = string.unpack("<i4", b, q), b:byte(q + 4)
        q = q + 5
        if flags & 4 ~= 0 or size < 0 then return nil end
        if flags & 1 ~= 0 then q = q + 4 end
        if flags & 2 ~= 0 then q = q + 16 end
        local to = q + size - 1
        if to > #b then return nil end
        list[#list + 1] = { name, p, to }
        p = to + 1
    end
end

-- The settings of a block: its properties but the STATE ones, as a block
-- again. -> the block, the names in it; the whole block when it is not the
-- tagged layout. more: a set of names left out as well.
function M.settingsOf(b, more)
    local t = M.tagsOf(b)
    if not t then return b, nil end
    local parts, names = { t.head }, {}
    for _, e in ipairs(t.list) do
        if not (M.STATE[e[1]] or more and more[e[1]]) then
            parts[#parts + 1] = b:sub(e[2], e[3])
            names[#names + 1] = e[1]
        end
    end
    parts[#parts + 1] = t.tail
    return table.concat(parts), names
end

-- A record around a block, as the DLL's reader takes it (persist_rec.hpp).
function M.recordOf(props)
    return NAME .. string.pack("<i4", #props + 4) .. "\0" .. string.pack("<i4", #props) .. props
end

local function subsystem()
    local ps = native.first("VoyagePersistentSubsystem")
    return ps and ps:IsValid() and ps or nil
end

local persistCls, moduleCls
local readTime, reads, lastTimeShown = 0, 0, -100
local function readProps(ps, actor, cls)
    persistCls = (persistCls and persistCls:IsValid()) and persistCls
        or StaticFindObject("/Script/Voyage.VoyagePersistentActorComponent")
    local comp = actor:GetComponentByClass(persistCls)
    if not (comp and comp:IsValid()) then return nil end
    local t0 = now()
    local rec = native.saveBytes(ps, comp, true)
    readTime, reads = readTime + (now() - t0), reads + 1
    local props = M.propsOf(rec)
    return props and (M.settingsOf(props, learned[cls])) or nil
end

local function hex(s) return require("placed").hex(s) end
local function unhex(s) return require("placed").unhex(s) end

-- Where a block names modules by address: the positions of the 8 bytes. The
-- property is found by the end of its name, wherever it is nested (a chip's
-- are in the arrays of its program).
function M.addressesOf(b)
    local out, from = {}, 1
    while true do
        local _, e = b:find("ModuleAddress\0", from, true)
        if not e then return out end
        from = e + 1
        local ty, q = str(b, e + 1)
        if ty == "UInt64Property" and q + 16 <= #b then
            local nodes, size, flags = string.unpack("<i4i4B", b, q)
            if nodes == 0 and size == 8 and flags == 0 then
                if b:sub(q + 9, q + 16) ~= "\0\0\0\0\0\0\0\0" then out[#out + 1] = q + 9 end
                from = q + 17
            end
        end
    end
end

-- Sender: which module each address in the block is, "<address as hex>=<key>#<component>;...".
local function refsOf(b)
    local at = M.addressesOf(b)
    if #at == 0 then return nil end
    local want, left = {}, 0
    for _, p in ipairs(at) do
        local ad = b:sub(p, p + 7)
        if want[ad] == nil then
            want[ad] = refKey[ad] or false
            if not want[ad] then left = left + 1 end
        end
    end
    if left > 0 then
        local power = require("power")
        for _, mc in ipairs(native.all("VoyageModuleComponent") or {}) do
            pcall(function()
                local ad = string.pack("<i8", mc.ModuleAddressCached)
                if want[ad] == false then
                    want[ad] = power.keyOf(mc:GetOwner()) .. "#" .. mc:GetFName():ToString()
                    refKey[ad] = want[ad]
                    left = left - 1
                end
            end)
            if left <= 0 then break end
        end
    end
    local out = {}
    for ad, key in pairs(want) do if key then out[#out + 1] = hex(ad) .. "=" .. key end end
    table.sort(out)
    return #out > 0 and table.concat(out, ";") or nil
end

-- Receiver: the block with this game's addresses. -> the block, how many
-- named modules are not here (their number stays: the same in every game for
-- one from the save).
local function ownAddresses(b, refs)
    if not refs or refs == "" then return b, 0 end
    local mine, missing = {}, 0
    local power = require("power")
    moduleCls = (moduleCls and moduleCls:IsValid()) and moduleCls or StaticFindObject("/Script/Voyage.VoyageModuleComponent")
    for e in refs:gmatch("[^;]+") do
        local adHex, key, name = e:match("^(%x+)=(.+)#([^#]+)$")
        local ad = adHex and unhex(adHex)
        if ad then
            local got
            local a = power.resolveKey(key)
            if a and a:IsValid() then
                for _, c in pairs(a:K2_GetComponentsByClass(moduleCls)) do
                    pcall(function()
                        local mc = type(c) == "userdata" and c.get and c:get() or c
                        if mc:GetFName():ToString() == name and mc.ModuleAddressCached ~= 0 then
                            got = string.pack("<i8", mc.ModuleAddressCached)
                        end
                    end)
                    if got then break end
                end
            end
            if got then mine[ad] = got else missing = missing + 1 end
        end
    end
    local parts, from = {}, 1
    for _, p in ipairs(M.addressesOf(b)) do
        local got = mine[b:sub(p, p + 7)]
        if got then
            parts[#parts + 1] = b:sub(from, p - 1)
            parts[#parts + 1] = got
            from = p + 8
        end
    end
    parts[#parts + 1] = b:sub(from)
    return table.concat(parts), missing
end

local KSL, propertyIface
-- Whether a module is told of its properties' changes (the game's interface).
local function takesWord(a)
    KSL = (KSL and KSL:IsValid()) and KSL or StaticFindObject("/Script/Engine.Default__KismetSystemLibrary")
    propertyIface = (propertyIface and propertyIface:IsValid()) and propertyIface
        or StaticFindObject("/Script/Voyage.VoyagePropertyInterface")
    return KSL:DoesImplementInterface(a, propertyIface) == true
end

local function forget(tag)
    local w = watched[tag]
    if not w then return end
    watched[tag] = nil
    if tagOf[w.addr] == tag then tagOf[w.addr] = nil end
    native.settings.drop(tag)
end

-- Compared from now on. -> its tag, or nil when it saves nothing of its own.
local function watch(a, t)
    local addr = a:GetAddress()
    if tagOf[addr] then forget(tagOf[addr]) end
    nextTag = nextTag + 1
    local n = native.settings.watch(a, nextTag)
    if not n or n == 0 then return nil end
    local okT, told = pcall(takesWord, a)
    watched[nextTag] = { actor = native.hold(a), addr = addr, cls = a:GetClass():GetFName():ToString(),
        told = okT and told, at = t, sentAt = -100 }
    tagOf[addr] = nextTag
    young[#young + 1] = nextTag
    return nextTag
end

-- An interactive part: its owner is watched when it opens a dialog.
local function consider(c, t)
    local d = c.DialogWidget
    if not (d and d:IsValid()) then return end
    local a = c:GetOwner()
    if not (a and a:IsValid()) then return end
    -- One made while the world's list is still walked comes twice. Its tag
    -- counts while the actor lives: a dead one's address is used again.
    local w = watched[tagOf[a:GetAddress()]]
    if w and native.held(w.actor) then return end
    watch(a, t)
end

-- The interactive parts of the world: those there are, some a tick, and
-- each new one as the game makes it.
local PART = "InteractiveObjectComponent"
local function find(t)
    if not finder then
        if t - finderAt < 2 then return end
        finderAt = t
        local f = native.follow(PART)
        if not f then return end
        finder = { follow = f, list = native.all(PART, native.LIVE_BANNED), at = 1 }
    end
    for _, c in ipairs(native.made(finder.follow)) do pcall(consider, c, t) end
    if not finder.list then return end
    local live = native.liveSet(PART)
    local last = math.min(#finder.list, finder.at + CFG.FIND_PER_TICK - 1)
    for i = finder.at, last do
        local c = finder.list[i]
        -- One the game freed since is not touched.
        if not live or live[c:GetAddress()] then pcall(consider, c, t) end
    end
    finder.at = last + 1
    if finder.at > #finder.list then
        finder.list = nil
        local n = 0
        for _ in pairs(watched) do n = n + 1 end
        log.debug("sigsync: %d modules with settings watched", n)
    end
end

-- A line's block for this game: its bytes with this game's addresses, and
-- how many modules it names are not here; nil when it came broken.
local function blockOf(h, refs)
    local props = unhex(h)
    if not props then return nil end
    return ownAddresses(props, refs)
end

-- Puts a block into a module. -> true and the changed names; or nil and why.
local function apply(a, block, t)
    local ps = subsystem()
    if not ps then return nil, "no save subsystem" end
    local tag = tagOf[a:GetAddress()]
    -- What changed here and was not sent yet is older than the word that came.
    if not tag or native.settings.look(tag) == nil then tag = watch(a, t) end
    if tag then watched[tag].names = nil end
    local ok, why = native.applyProps(ps, a, M.recordOf(block))
    if not ok then return nil, why end
    local names = tag and native.settings.look(tag) or ""
    if tag and watched[tag].told then
        for n in names:gmatch("[^;]+") do
            local okN, err = pcall(function() a:OnPropertyChanged(FName(n)) end)
            if not okN then log.debug("sigsync: %s not told of %s: %s", watched[tag].cls, n, tostring(err)) end
        end
        -- What it changed in answer is this word's too, not a player's here.
        native.settings.look(tag)
    end
    return true, names
end

local function fieldsOf(value)
    local h, refs = value:match("^([^|]*)|(.*)$")
    return h or value, refs
end

-- The word that counts for a module, put in if its settings are other ones.
local function takeStored(a, key, t)
    local value = net.stateValue("sigset", key)
    if not value then return nil end
    local block, missing = blockOf(fieldsOf(value))
    if not block then return nil end
    local okR, mine = pcall(readProps, subsystem(), a, a:GetClass():GetFName():ToString())
    if okR and mine == block then return missing == 0 end
    local ok, names = apply(a, block, t)
    if not ok then
        log("sigsync: %s: the stored settings not taken: %s", key, tostring(names))
        return nil
    end
    if names ~= "" then log.debug("sigsync: %s given what was set while it was not here (%s)", key, names) end
    return missing == 0
end

local function keyOf(a)
    local ok, key = pcall(require("power").keyOf, a)
    return ok and type(key) == "string" and key ~= "" and key or nil
end

local function settle(t)
    while young[1] do
        local w = watched[young[1]]
        if w and t - w.at < CFG.SETTLE then return end
        table.remove(young, 1)
        local a = w and native.held(w.actor)
        if a then
            w.settled = true
            local key = keyOf(a)
            if key and net.stateValue("sigset", key) then
                takeStored(a, key, t)
                return  -- one a tick: each writes a record
            end
        end
    end
end

-- Blocks whose module, or one it names, was not found here: again after each
-- pass that looked for missing things (props.lua), for WAIT s.
local function again(t)
    if not next(waiting) then return end
    local pass = require("props").passNo()
    if pass == waitPass then return end
    waitPass = pass
    for key, untilT in pairs(waiting) do
        local a = require("power").resolveKey(key)
        if a and a:IsValid() and takeStored(a, key, t) then waiting[key] = nil
        elseif t >= untilT then waiting[key] = nil end
    end
end

local function learn(w, names, t)
    w.counts = w.counts or {}
    for n in pairs(names) do
        local c = w.counts[n]
        if not c or t - c.at > CFG.LEARN.SECONDS then
            c = { at = t, n = 0 }
            w.counts[n] = c
        end
        c.n = c.n + 1
        if c.n >= CFG.LEARN.SENDS then
            learned[w.cls] = learned[w.cls] or {}
            learned[w.cls][n] = true
            log("sigsync: %s of %s changes by itself, taken for what the module is doing and no longer sent", n, w.cls)
        end
    end
end

local function send(w, t)
    local a = native.held(w.actor)
    local names = w.names
    w.names, w.sentAt = nil, t
    local ps = a and subsystem()
    local key = ps and keyOf(a)
    if not key then return end
    local okP, props = pcall(readProps, ps, a, w.cls)
    if not (okP and props) then return end
    local h = hex(props)
    if #h > CFG.MAX_HEX then
        log("sigsync: %s %s: settings of %d bytes, too many to send", key, w.cls, #props)
        return
    end
    local refs = refsOf(props)
    if net.stateValue("sigset", key) == (refs and h .. "|" .. refs or h) then return end
    net.send("sigset", key, h, refs)
    waiting[key] = nil
    learn(w, names, t)
    if log.debugOn then
        local list = {}
        for n in pairs(names) do list[#list + 1] = n end
        table.sort(list)
        log.debug("sigsync: %s (%s) changed here (%s), %d bytes sent", key, w.cls, table.concat(list, " "), #props)
    end
end

local function changed(tag, names)
    local w = watched[tag]
    if not w then return end
    if not names then forget(tag) return end
    if not w.settled then return end
    local skip = learned[w.cls]
    for n in names:gmatch("[^;]+") do
        if not (skip and skip[n]) then
            if not w.names then
                w.names = {}
                dirty[#dirty + 1] = tag
            end
            w.names[n] = true
        end
    end
end

local function settingsTick(t)
    find(t)
    settle(t)
    again(t)
    local r = table.pack(native.settings.scan(CFG.SCAN_US))
    for i = 1, r.n, 2 do changed(r[i], r[i + 1]) end
    -- One a tick: each writes a record.
    for i, tag in ipairs(dirty) do
        local w = watched[tag]
        if not (w and w.names) then
            table.remove(dirty, i)
            return
        elseif t - w.sentAt >= CFG.SEND_EVERY then
            table.remove(dirty, i)
            send(w, t)
            return
        end
    end
end

function M.tick()
    if not CFG.ENABLED or not net or not net.me then return end
    local t = now()
    if net.me == net.HOST then pcall(M.sendReadings, t) else M.followReadings(t) end
    if not (native.persistOn and native.settings) then return end
    if log.debugOn and t - lastTimeShown >= CFG.SHOW_EVERY then
        if reads > 0 then
            log.debug("sigsync: %d module records written in %.0f s, %.2f ms each", reads, t - lastTimeShown, readTime * 1000 / reads)
        end
        readTime, reads, lastTimeShown = 0, 0, t
    end
    settingsTick(t)
end

-- msg[2] is the line's sequence number; what was sent starts at msg[3]. Both
-- readers here took msg[2] for the first field: the number was read as the
-- key and the key as the block, nothing of it was hex, and no setting and
-- no sensor reading was ever taken in another game ("sigsync: 4530 came
-- broken", 69 times in the host's log of 2026-12-19, while a guest set a
-- chip's program 25 times). The tests fed the handlers without the number.
local function onSet(msg)
    local key, h, refs = msg[3], msg[4], msg[5]
    if not (key and h and native.persistOn and native.settings) then return end
    local t = now()
    local a = require("power").resolveKey(key)
    if not (a and a:IsValid()) then
        -- Kept in the store (net.lua): put in when the module comes (settle),
        -- or when its id is found (again).
        waiting[key] = t + CFG.WAIT
        log.debug("sigsync: %s from player %s is not here yet", key, tostring(msg.from))
        return
    end
    local block, missing = blockOf(h, refs)
    if not block then
        log("sigsync: %s from player %s came broken", key, tostring(msg.from))
        return
    end
    local ok, names = apply(a, block, t)
    if not ok then
        log("sigsync: %s from player %s not taken: %s", key, tostring(msg.from), tostring(names))
        return
    end
    waiting[key] = missing > 0 and t + CFG.WAIT or nil
    log.debug("sigsync: %s (%s) set from player %s: %s%s", key, a:GetClass():GetFName():ToString(), tostring(msg.from),
        names ~= "" and names or "nothing new", missing > 0 and ", " .. missing .. " module(s) it names not here" or "")
end

local function readingText(v)
    return string.format("%d,%.4f,%.3f,%.3f,%.3f", v.Type, v.Scalar, v.Vector.X, v.Vector.Y, v.Vector.Z)
end

-- Host: the readings of its sensors, the changed ones (or all), one line.
function M.sendReadings(t)
    if t - lastSensor < CFG.SENSOR_EVERY then return end
    lastSensor = t
    local full = t - lastFull >= CFG.SENSOR_FULL
    if full then lastFull = t end
    local power = require("power")
    local parts = {}
    for _, a in ipairs(native.all("VoyageModuleSignalSensorActor") or {}) do
        pcall(function()
            if not a:IsValid() then return end
            local key = power.keyOf(a)
            local text = readingText(a.CurrentValue)
            if full or sentReading[key] ~= text then
                sentReading[key] = text
                parts[#parts + 1] = key .. "," .. text
            end
        end)
    end
    if #parts > 0 then net.send("sensv", table.concat(parts, ";")) end
end

local function onReadings(msg)
    -- The host's word only; a guest's game measures for itself.
    if tonumber(msg.from) ~= net.HOST or net.me == net.HOST then return end
    local t = now()
    for e in (msg[3] or ""):gmatch("[^;]+") do
        local key, ty, sc, x, y, z = e:match("^([^,]+),(%d+),([-%d.eE]+),([-%d.eE]+),([-%d.eE]+),([-%d.eE]+)$")
        if key then
            local r = hostReading[key] or readingEntry({})
            r.t, r.s, r.x, r.y, r.z, r.at = tonumber(ty), tonumber(sc), tonumber(x), tonumber(y), tonumber(z), t
            hostReading[key] = r
        end
    end
end

-- Guest: the host's reading into its sensor and out on its socket.
local function putReading(a, r)
    local v = a.CurrentValue
    if v.Type == r.t and math.abs(v.Scalar - r.s) < 1e-4 and math.abs(v.Vector.X - r.x) < 1e-3
        and math.abs(v.Vector.Y - r.y) < 1e-3 and math.abs(v.Vector.Z - r.z) < 1e-3 then return false end
    v.Type, v.Scalar = r.t, r.s
    v.Vector.X, v.Vector.Y, v.Vector.Z = r.x, r.y, r.z
    local mc, sock, key = a.ModuleComponent, a.OutputSocket, a:GetReadingKey()
    if r.t == T_BOOL then mc:SetSignalOutputBool(sock, key, r.s ~= 0)
    elseif r.t == T_VECTOR then mc:SetSignalOutputVector(sock, key, { X = r.x, Y = r.y, Z = r.z })
    elseif r.t == T_FLOAT or r.t == T_INT then mc:SetSignalOutputFloat(sock, key, r.s) end
    return true
end

function M.followReadings(t)
    local power = require("power")
    for key, r in pairs(hostReading) do
        if t - r.at > CFG.SENSOR_STALE then
            hostReading[key] = nil
        else
            if not r.actor then
                local f = power.resolveKey(key)
                if f and f:IsValid() then r.actor = f end
            end
            local a = r.actor
            if a then
                local ok, put = pcall(putReading, a, r)
                if ok and put then putBack = putBack + 1
                elseif not ok and not r.said then
                    r.said = true
                    log("sigsync: reading of %s not put in: %s", key, tostring(put))
                end
            end
        end
    end
    if log.debugOn and t - lastShow >= CFG.SHOW_EVERY then
        if putBack > 0 then log.debug("sigsync: the host's sensor readings put back %d times in %.0f s", putBack, t - lastShow) end
        putBack, lastShow = 0, t
    end
end

function M.handle(msg)
    local kind = msg[1]
    if kind ~= "sigset" and kind ~= "sensv" then return false end
    if CFG.ENABLED then
        local ok, err = pcall(kind == "sigset" and onSet or onReadings, msg)
        if not ok then log.error("sigsync: %s", tostring(err)) end
    end
    return true
end

function M.init(netModule, logFn, localPCFn)
    net, log, localPC = netModule, log.of(logFn), localPCFn
    if native.settings then native.settings.ignore(M.STATE) end
end

function M.reset()
    if native.settings then
        for tag in pairs(watched) do native.settings.drop(tag) end
        native.settings.ignore(M.STATE)
    end
    watched, tagOf, young, dirty, waiting, waitPass, finder, finderAt, refKey = {}, {}, {}, {}, {}, nil, nil, -100, {}
    readTime, reads, lastTimeShown = 0, 0, -100
    sentReading, hostReading, lastSensor, lastFull, putBack, lastShow = {}, {}, -100, -100, 0, -100
end

return M
