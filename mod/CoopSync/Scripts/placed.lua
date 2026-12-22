-- From meigrafd's fork (github.com/meigrafd/Caretakers-Multiplayer, 0.3.34,
-- GPL-3.0), fitted to this mod: our log is a plain function, the class is
-- loaded with LoadAsset instead of assets.lua, and a host does not name a copy
-- for later joiners (two players).
--
-- Things a player places that no other module knows, sent as the game's own
-- save record and made again from it in the other games (native/src/persist.hpp).
--
-- User 2026-12-17: the mounted power cable of Update 8 (BP_MountedCable_-
-- Electric_C, an AVoyageMountedCable, no ModulesConnectCable) that a guest
-- laid was never seen by the host. There are 15 kinds of them (power, fuel,
-- gas, water, data; normal, thin, thick). Asked for: data-driven, so that the
-- next new kind comes over without a new mod, and done by the DLL. No list of
-- kinds here: every new thing with a save component (VoyagePersistentActor-
-- Component) is a candidate. Only what the other modules already send is
-- left out (SKIP below): their own way of sending stays.
--
--   plc|<wire id>|<class path>|<parent>|<part>|x|y|z|pitch|yaw|roll|<ends>|<record as hex>|<raw id>
--   plcx|<wire id>                          it was taken away
--
-- <parent> is what the thing hangs on (the boat), keyed as power.lua keys the
-- owners of sockets ("i" + save id as props.lua sends it, "p" + path for a
-- thing of the level), "-" for none; <part> the part of it (the boat's
-- VehicleMesh); x..roll its place relative to that part, or in the world with
-- no parent. <ends>: the socket each of its saved ends (SavedEnds, a mounted
-- cable's two plugs) is plugged into, as power.lua keys sockets ("<thing>#<
-- socket name>": the boat's own sockets too, which have no save id), ";"
-- between them, "-" for an end not known; "-" for none at all.
--
-- How the copy is made, tested live in the user's game (2026-12-17): spawned
-- of its class through the save system (SpawnRuntimeActorFromClass) at its
-- place, computed from where its parent is in this game now; given the
-- record's saved properties (applyProps); fastened to the parent at the same
-- relative place; then the game's restore (native.restore, with an empty
-- record: the sender's holds its place in the sender's world): the
-- cable builds its sections and its clamps itself, plugs into its sockets and
-- is saved. Not so (each tried):
--   - made from the record (SpawnRuntimeActorFromData): nothing appeared;
--   - restore without the properties, or the properties without restore: no
--     sections;
--   - placed by world coordinates read a minute before: the boat had drifted a
--     few cm, the cable lay beside its floor and never got its clamps;
--   - spawned 50 m away and moved: the save system lost track of it;
--   - a copy next to its original on the same sockets: the game crashed.
-- The record names the ends by numbers of the placer's game (the module's
-- runtime id and its ModuleAddressCached; the socket id is the same
-- everywhere): the receiver writes its own numbers into the record first,
-- else the copy would lie there unplugged.
--
-- New: its runtime id (PersistentUniqueIdRuntime) is larger than the largest
-- the save had when this world settled (SavedLargestRuntimeId): the game
-- counts these up. A thing the world loads from the save has a smaller one and
-- is never sent; nor is a copy this module made. A new thing goes out once its
-- record stayed the same for STABLE s: a mounted cable is built section by
-- section after it is laid (blue), and a half-built one is no copy to make. A
-- record that changes later goes out again, at most every CHECK s, and the
-- others make their copy anew. A copy that is taken away in its game takes
-- the thing away everywhere.
-- In a guest's game a copy is kept out of the save (persist.keepOut): the
-- host's world is the one that is saved, where it is real.
local M = {}

local CFG = {
    ENABLED = true,
    SETTLE = 1.0,       -- s a new thing waits before it is read: the game sets it up first
    STABLE = 1.0,       -- s its record must stay the same before it goes out (built to the end)
    WAIT = 10,          -- s a new thing may go without a save id before it is dropped
    -- s a new thing may go without a save record: a mounted cable just built
    -- has none for some seconds (user's game 2026-12-17: none at 1 s, there
    -- 30 s later). A thing without one after this is nothing the game saves.
    RECORD_WAIT = 120,
    REACH = 3000,       -- cm from this player: farther, it is no thing this player placed
    CHECK = 1.0,        -- s between two reads of the own things for a newer state
    RETRY = 1.0,        -- s between two tries of a copy whose parent or ends are not here yet
    SAY_WAIT = 30,      -- s a copy waits before the log says what for (it keeps waiting)
    MAX_HEX = 60000,    -- characters of a record on the wire: one line is one UDP datagram on the LAN (64 KiB)
    NEW = 4,            -- new things looked at per tick
    PERSIST = "VoyagePersistentActorComponent",
    PERSIST_PATH = "/Script/Voyage.VoyagePersistentActorComponent",
    MODULE_PATH = "/Script/Voyage.VoyageModuleComponent",
    END_REACH = 100,    -- cm from where the record has an end to its socket (8 cm read live)
    SOCKET = "ModuleSocketComponent",
    SOCKET_PATH = "/Script/Voyage.ModuleSocketComponent",
    SCENE_PATH = "/Script/Engine.SceneComponent",
    KML = "/Script/Engine.Default__KismetMathLibrary",
    -- Sent by other modules (their file in brackets): an actor of one of
    -- these classes, or carrying one of these components, is theirs.
    SKIP_CLASSES = {
        "/Script/Engine.Pawn",                          -- creatures, vehicles, boats (npc, vehicles, boat)
        "/Script/Voyage.ModulesConnectCable",           -- cables and hoses (power)
        "/Script/Voyage.VoyageDynamicMeshActor",        -- items (props, drops)
        "/Script/Voyage.VoyageEquipmentActor",          -- held tools (gear)
    },
    SKIP_COMPONENTS = {
        "/Script/Voyage.VoyageModuleComponent",         -- modules (build, drops, boxes)
        "/Script/Voyage.PhysicsGrabComponent",          -- what can be carried (props)
        "/Script/Voyage.VoyageBaseInventoryComponent",  -- crates and chests (boxes)
    },
    SKIP_NAMES = {
        BP_Location_Fabricator_C = true,                -- blueprints (build): never made by the mod
        BP_Hook_Attachment_C = true,                    -- the hand hook of a line (power)
        WeatherVolumeActor_C = true,                    -- the game's own, every few seconds (weather)
    },
}
M.CFG = CFG

local log
local native = require("native")
local net, props, persist, power, localPC

local follower, base
local queue = {}            -- { h = handle, at = first seen, last = record, still = unchanged since }
local own = {}              -- local id -> { h, sent = bytes, at, tag, cls, path }
local copies = {}           -- local id -> { h, wire, tag, cls }
local byWire = {}           -- wire id -> local id of our copy
local waiting = {}          -- wire id -> { msg, at, said }: parent or an end not here yet
local taken = {}            -- local id -> true: taken away on a word from another game (no echo)
local lastCheck, lastRetry = -100, -100
local noted = {}            -- one-time log lines
local consts = {}

local function now() return os.clock() end

local function const(path)
    local o = consts[path]
    if o and o:IsValid() then return o end
    o = StaticFindObject(path)
    consts[path] = o
    return o
end

local function once(key, fmt, ...)
    if noted[key] then return end
    noted[key] = true
    log.debug(fmt, ...)
end

-- Hex both ways through tables: gsub with a table runs in C.
local TO_HEX, FROM_HEX = {}, {}
for i = 0, 255 do
    local c, h = string.char(i), string.format("%02x", i)
    TO_HEX[c], FROM_HEX[h] = h, c
end
local function hex(bytes) return (bytes:gsub(".", TO_HEX)) end
local function unhex(text)
    if #text % 2 ~= 0 or text:find("[^0-9a-f]") then return nil end
    return (text:gsub("..", FROM_HEX))
end
M.hex, M.unhex = hex, unhex

-- The saved ends in a record (a mounted cable's SavedEnds, VoyageSocketRef:
-- AnchorId, ModuleId, SocketId, WorldLocation, Direction, bSearchNear), as the
-- game's tagged property stream writes them: per field its name, its type,
-- its size, one flag byte, then the value. A value is found as the bytes right
-- before the next field's name, and taken only when the size written before
-- it is the size it must have. Each end: { anchorAt, anchor, moduleAt, module,
-- socket, worldAt } (positions in the record, 1-based). An end that does not
-- read so is left as the placer's game wrote it.
local function key(name) return string.pack("<i4", #name + 1) .. name .. "\0" end
local K = {
    ends = key("SavedEnds"), anchor = key("AnchorId"), module = key("ModuleId"),
    socket = key("SocketId"), world = key("WorldLocation"), dir = key("Direction"),
}
-- Where the value of size n starts that ends right before position nextAt, or nil.
local function valueBefore(bytes, nextAt, n)
    local at = nextAt - n
    if at < 6 then return nil end
    if string.unpack("<i4", bytes, at - 5) ~= n then return nil end
    return at
end
local function ends(bytes)
    local out = {}
    local from = 1
    while true do
        local s = bytes:find(K.ends, from, true)
        if not s then break end
        local stop = bytes:find(K.ends, s + #K.ends, true) or (#bytes + 1)
        local a = bytes:find(K.anchor, s, true)
        local m = a and a < stop and bytes:find(K.module, a, true)
        local so = m and m < stop and bytes:find(K.socket, m, true)
        local w = so and so < stop and bytes:find(K.world, so, true)
        local d = w and w < stop and bytes:find(K.dir, w, true)
        if d and d < stop then
            local anchorAt = valueBefore(bytes, m, 8)
            local moduleAt = valueBefore(bytes, so, 8)
            local socketAt = valueBefore(bytes, w, 4)
            local worldAt = valueBefore(bytes, d, 24)
            if anchorAt and moduleAt and socketAt and worldAt then
                out[#out + 1] = {
                    anchorAt = anchorAt, anchor = (string.unpack("<i8", bytes, anchorAt)),
                    moduleAt = moduleAt, module = (string.unpack("<i8", bytes, moduleAt)),
                    socket = (string.unpack("<I4", bytes, socketAt)), worldAt = worldAt,
                }
            end
        end
        from = s + #K.ends
    end
    return out
end
M.ends = ends

local function put(bytes, at, packed)
    return bytes:sub(1, at - 1) .. packed .. bytes:sub(at + #packed)
end

local function subsystem()
    local ps = native.first("VoyagePersistentSubsystem")
    return ps and ps:IsValid() and ps or nil
end

local function on() return CFG.ENABLED and native.persistOn end

-- Why the actor is not this module's, or nil.
local function skip(actor)
    local name = actor:GetClass():GetFName():ToString()
    if CFG.SKIP_NAMES[name] then return name end
    for _, path in ipairs(CFG.SKIP_CLASSES) do
        local c = const(path)
        if c and c:IsValid() and actor:IsA(c) then return path end
    end
    for _, path in ipairs(CFG.SKIP_COMPONENTS) do
        local c = const(path)
        if c and c:IsValid() then
            local comp = actor:GetComponentByClass(c)
            if comp and comp:IsValid() then return path end
        end
    end
    local root = actor.RootComponent
    if root and root:IsValid() and root:IsSimulatingPhysics(FName("None")) then return "loose" end
    return nil
end
M.skip = skip

local function idOf(pc)
    local id = pc.PersistentUniqueId
    if not id or id == 0 then return nil end
    return id
end

local function near(actor)
    local pc = localPC()
    local p = pc and pc.Pawn
    if not (p and p:IsValid()) then return false end
    local a, b = actor:K2_GetActorLocation(), p:K2_GetActorLocation()
    local dx, dy, dz = a.X - b.X, a.Y - b.Y, a.Z - b.Z
    return dx * dx + dy * dy + dz * dz <= CFG.REACH * CFG.REACH
end

-- The record as the game would save it, or nil and why.
local function record(ps, pc)
    local t0 = now()
    local bytes, why = native.saveBytes(ps, pc)
    local ms = (now() - t0) * 1000
    if ms > 2 and log.debugOn then log.debug("placed: record read in %.1f ms (%d bytes)", ms, bytes and #bytes or 0) end
    return bytes, why
end

-- How the other games name a thing (power.lua's keys), and the thing here.
local function refOf(actor)
    if not (actor and actor:IsValid()) then return nil end
    return power.keyOf(actor)
end
local function actorOf(ref)
    local o = power.resolveKey(ref)
    return o and o:IsValid() and o or nil
end

local function components(actor, classPath)
    local out = {}
    for _, e in ipairs(actor:K2_GetComponentsByClass(const(classPath)) or {}) do
        local c = e
        pcall(function() c = e:get() end)
        out[#out + 1] = c
    end
    return out
end

local function componentNamed(actor, name)
    for _, c in ipairs(components(actor, CFG.SCENE_PATH)) do
        local ok, n = pcall(function() return c:GetFName():ToString() end)
        if ok and n == name then return c end
    end
end

local function runtimeIdOf(actor)
    local c = const(CFG.PERSIST_PATH)
    local pc = c and actor:GetComponentByClass(c)
    local id = pc and pc:IsValid() and pc.PersistentUniqueIdRuntime
    return id and id ~= 0 and id or nil
end

-- Sender: the socket each saved end is plugged into: of the sockets with the
-- end's socket id (the same id on every module of a kind), the one where the
-- record has the end. Its runtime id cannot tell: the boat's own sockets have
-- none (AnchorId 0, read live 2026-12-17).
local function endsText(bytes)
    local list = ends(bytes)
    if #list == 0 then return "-" end
    local sockets = native.all(CFG.SOCKET) or {}
    local parts = {}
    for i, e in ipairs(list) do
        local x, y, z = string.unpack("<ddd", bytes, e.worldAt)
        local best, bestD = nil, CFG.END_REACH * CFG.END_REACH
        for _, s in ipairs(sockets) do
            local okS, sid = pcall(function() return s.SocketId end)
            if okS and sid == e.socket then
                local l = s:K2_GetComponentLocation()
                local d = (l.X - x) ^ 2 + (l.Y - y) ^ 2 + (l.Z - z) ^ 2
                if d <= bestD then best, bestD = s, d end
            end
        end
        parts[i] = best and power.socketKeyOf(best) or "-"
    end
    return table.concat(parts, ";")
end
M.endsText = endsText

local function kml() return const(CFG.KML) end

local function fmt(n) return string.format("%.3f", n) end

local function send(id, e, bytes, actor)
    local text = hex(bytes)
    if #text > CFG.MAX_HEX then
        once("big" .. id, "placed: %s %s has a record of %d bytes, too large to send", e.cls, id, #bytes)
        return
    end
    local root = actor.RootComponent
    local parent = root and root:IsValid() and root:GetAttachParent()
    local pref, part, tf = "-", "-", nil
    if parent and parent:IsValid() then
        local ref = refOf(parent:GetOwner())
        if ref then
            pref, part = ref, parent:GetFName():ToString()
            tf = kml():MakeRelativeTransform(root:K2_GetComponentToWorld(), parent:K2_GetComponentToWorld())
        end
    end
    tf = tf or actor:GetTransform()
    local l, r = tf.Translation, kml():Quat_Rotator(tf.Rotation)
    local t0 = now()
    local endsT = endsText(bytes)
    local ms = (now() - t0) * 1000
    e.sent, e.at = bytes, now()
    local wire = props.wire(tostring(id))
    net.send("plc", wire, e.path, pref, part, fmt(l.X), fmt(l.Y), fmt(l.Z),
        fmt(r.Pitch), fmt(r.Yaw), fmt(r.Roll), endsT, text, tostring(id))
    if log.debugOn then
        log.debug("placed: %s %s sent (%d bytes, on %s/%s, ends %s, found in %.1f ms)", e.cls, wire, #bytes, pref, part, endsT, ms)
    end
end

local function ended(localId, reason)
    local e = own[localId]
    local c = copies[localId]
    own[localId], copies[localId] = nil, nil
    if c and byWire[c.wire] == localId then byWire[c.wire] = nil end
    local wasTaken = taken[localId]
    taken[localId] = nil
    local entry = e or c
    if entry then native.release(entry.h) end
    -- Destroyed: taken away (not streamed out). A copy taken here goes too.
    if reason ~= 0 or wasTaken or not entry then return end
    local wire = c and c.wire or props.wire(localId)
    net.send("plcx", wire)
    log.debug("placed: %s %s taken away here, sent", entry.cls or "?", wire)
end

local function watch(actor, localId)
    return native.watchEnd(actor, function(reason) ended(localId, reason) end)
end

-- A new save component, SETTLE s after it was made. True: done with it.
local function look(q, ps, t)
    local pc = native.get(q.h)
    if not (pc and pc:IsValid()) then return true end
    local actor = pc:GetOwner()
    if not (actor and actor:IsValid()) then return true end
    local id = idOf(pc)
    if not id then return t - q.at > CFG.WAIT end
    -- What the level places has a save id of 0 or above, what a player or the
    -- game makes at run time one counted up from the lowest int64: 88 lamps,
    -- doors, spawners and triggers went out when a guest entered a new area,
    -- every one of them 0 or above, and none of 1 422 sends in 20 reports
    -- below 0 was the level's (2026-12-21).
    if id >= 0 then return true end
    local key = tostring(id)
    if own[key] or copies[key] or (props.isCopy and props.isCopy(key)) then return true end
    local rt = pc.PersistentUniqueIdRuntime
    if not rt or rt == 0 then return t - q.at > CFG.WAIT end
    if not (base and rt > base) then return true end
    local cls = actor:GetClass():GetFName():ToString()
    if not q.checked then
        local why = skip(actor)
        if why then
            once("skip" .. cls, "placed: %s left to the module of %s", cls, why)
            return true
        end
        if not near(actor) then
            once("far" .. cls, "placed: new %s %s is farther than %d cm, not sent", cls, key, CFG.REACH)
            return true
        end
        q.checked = true
    end
    if q.again and t < q.again then return false end
    local bytes, err = record(ps, pc)
    if not bytes then
        q.norec, q.again = q.norec or t, t + 0.5
        if t - q.norec <= CFG.RECORD_WAIT then return false end
        once("rec" .. cls, "placed: no record for %s after %d s: %s", cls, CFG.RECORD_WAIT, tostring(err))
        return true
    end
    if q.norec and log.debugOn then
        log.debug("placed: %s %s has its record after %.1f s", cls, key, t - q.norec)
        q.norec = nil
    end
    -- Still being built: wait until it stays the same.
    if bytes ~= q.last then
        q.last, q.still = bytes, t
        return false
    end
    if t - q.still < CFG.STABLE then return false end
    local full = actor:GetClass():GetFullName()
    local e = { h = native.keep(pc), cls = cls, path = full and full:match("%S+%s+(%S+)") or cls }
    props.registerOwn(key, pc)
    own[key] = e
    e.tag = watch(actor, key)
    send(key, e, bytes, actor)
    return true
end

-- Own things whose record changed go out again.
local function check(ps, t)
    if t - lastCheck < CFG.CHECK then return end
    lastCheck = t
    for key, e in pairs(own) do
        local pc = native.get(e.h)
        local actor = pc and pc:IsValid() and pc:GetOwner()
        if not (actor and actor:IsValid()) then
            own[key] = nil
        else
            local bytes = record(ps, pc)
            if bytes and bytes ~= e.sent then send(key, e, bytes, actor) end
        end
    end
end

local onPlaced

local function retry(t)
    if t - lastRetry < CFG.RETRY then return end
    lastRetry = t
    local list = waiting
    waiting = {}
    for _, w in pairs(list) do
        local ok, err = pcall(onPlaced, w.msg, w)
        if not ok then log.error("placed: %s", tostring(err)) end
    end
end

function M.tick()
    if not on() then
        once("off", CFG.ENABLED and "placed: the DLL has no save record calls, placed things are not sent" or "placed: off, placed things are not sent")
        return
    end
    local ps = subsystem()
    if not ps then return end
    if not follower then
        follower = native.follow(CFG.PERSIST)
        if not follower then return end
        local okB, b = pcall(function() return ps.SavedLargestRuntimeId end)
        base = okB and math.type(b) == "integer" and b or nil
        log.debug("placed: watching new things (runtime ids above %s)", tostring(base))
        if not base then once("nobase", "placed: the save's largest runtime id is not known, nothing is sent") end
    end
    local t = now()
    for _, pc in ipairs(native.made(follower)) do
        local h = native.keep(pc)
        if h then queue[#queue + 1] = { h = h, at = t } end
    end
    local looked, i = 0, 1
    while i <= #queue and looked < CFG.NEW do
        local q = queue[i]
        if t - q.at < CFG.SETTLE then break end
        looked = looked + 1
        local okL, done = pcall(look, q, ps, t)
        if not okL then log.error("placed: %s", tostring(done)) end
        if not okL or done then
            native.release(q.h)
            table.remove(queue, i)
        else
            i = i + 1
        end
    end
    check(ps, t)
    retry(t)
end

-- The world to make a thing in: the subsystem lives in it.
local function worldOf(ps)
    local w = ps:GetOuter()
    if w and w:IsValid() then return w end
    return nil
end

-- The class, or nil and "failed" when it will not load: a cable kind nobody
-- here used yet is not loaded, LoadAsset takes its package in (game thread).
local loadTried = {}        -- path -> tries
local LOAD_TRIES = 3
local function classOf(path)
    local c = StaticFindObject(path)
    if c and c:IsValid() then return c end
    local n = loadTried[path] or 0
    if n >= LOAD_TRIES then return nil, "failed" end
    loadTried[path] = n + 1
    -- Package and name: the package alone loaded nothing, and no mounted cable reached a
    -- game where none of its kind was loaded yet (bench 2026-12-22, klassladda.lua).
    pcall(LoadAsset, (path:gsub("_C$", "")))
    c = StaticFindObject(path)
    if c and c:IsValid() then return c end
    return nil
end

-- The module a socket belongs to (its ModuleOwner; the boat's own sockets
-- sit on a socket actor and belong to a module of the boat), or nil.
local function moduleOf(sock)
    local ok, m = pcall(function() return sock.ModuleOwner:Get() end)
    if ok and m and m:IsValid() then return m end
    local o = sock:GetOwner()
    local mc = o and o:IsValid() and o:GetComponentByClass(const(CFG.MODULE_PATH))
    return mc and mc:IsValid() and mc or nil
end

-- The record with this game's numbers for its ends, or nil and the socket
-- when one is not here (yet).
local function ownEnds(bytes, text)
    if text == "-" then return bytes end
    local list = ends(bytes)
    local i = 0
    for key in (text .. ";"):gmatch("([^;]*);") do
        i = i + 1
        local e = list[i]
        if e and key ~= "-" then
            local s = power.findSocket(key)
            if not (s and s:IsValid()) then return nil, key end
            local okS, sid = pcall(function() return s.SocketId end)
            if not (okS and sid == e.socket) then
                log.debug("placed: socket %s here has id %s, the record %s: end left as it came", key, tostring(sid), tostring(e.socket))
            else
                -- An end on a thing with a runtime id names it so; the boat's
                -- own sockets name none (0), and stay so.
                local o = s:GetOwner()
                local rt = e.anchor ~= 0 and o and o:IsValid() and runtimeIdOf(o)
                if rt then bytes = put(bytes, e.anchorAt, string.pack("<i8", rt)) end
                local m = moduleOf(s)
                local okM, addr = pcall(function() return m.ModuleAddressCached end)
                if m and okM and math.type(addr) == "integer" then
                    bytes = put(bytes, e.moduleAt, string.pack("<i8", addr))
                end
                local l = s:K2_GetComponentLocation()
                bytes = put(bytes, e.worldAt, string.pack("<ddd", l.X, l.Y, l.Z))
            end
        end
    end
    return bytes
end
M.ownEnds = ownEnds

-- Takes our copy of wire away for good (a newer state came, or the placer
-- took it): no word goes back.
local function dropCopy(wire)
    local key = byWire[wire]
    local c = key and copies[key]
    if not c then return false end
    local pc = native.get(c.h)
    local actor = pc and pc:IsValid() and pc:GetOwner()
    native.unwatchEnd(c.tag)
    native.release(c.h)
    copies[key], byWire[wire] = nil, nil
    if actor and actor:IsValid() then
        -- Our copy, made anew: its end is no removal. Sent as one, it took the owner's own
        -- mounted cables after each autosave (the user 2026-12-20, 0.2.77).
        pcall(function()
            local spc = actor:GetComponentByClass(StaticFindObject("/Script/Voyage.VoyagePersistentActorComponent"))
            local sid = spc and spc:IsValid() and spc.PersistentUniqueId
            if sid and sid ~= 0 then props.suppressGone(tostring(sid)) end
        end)
        persist.destroy(actor)
    end
    return true
end

-- The copy, made the tested way (see the top of the file): actor, its save
-- component and its save id, or nil and why.
local function make(ps, cls, parent, rel, bytes)
    local w = worldOf(ps)
    if not w then return nil, "no world" end
    local k = kml()
    local relT = k:MakeTransform(rel.loc, rel.rot, { X = 1, Y = 1, Z = 1 })
    local worldT = parent and k:ComposeTransforms(relT, parent:K2_GetComponentToWorld()) or relT
    local q, l = worldT.Rotation, worldT.Translation
    local tf = { Rotation = { X = q.X, Y = q.Y, Z = q.Z, W = q.W },
        Translation = { X = l.X, Y = l.Y, Z = l.Z }, Scale3D = { X = 1, Y = 1, Z = 1 } }
    local actor = ps:SpawnRuntimeActorFromClass(w, cls, nil, tf, { Value = 0 }, nil, {})
    if not (actor and actor:IsValid()) then return nil, "the game made nothing" end
    local okP, why = native.applyProps(ps, actor, bytes)
    if not okP then
        persist.destroy(actor)
        return nil, "its properties were refused: " .. tostring(why)
    end
    if parent then
        actor:K2_AttachToComponent(parent, FName("None"), 1, 1, 1, true)
        actor.RootComponent:K2_SetRelativeLocationAndRotation(rel.loc, rel.rot, false, {}, true)
    end
    local c = const(CFG.PERSIST_PATH)
    local pc = c and actor:GetComponentByClass(c)
    local id = pc and pc:IsValid() and idOf(pc)
    if not id then
        persist.destroy(actor)
        return nil, "no save id here"
    end
    local okR, whyR = native.restore(ps, actor, id)
    if not okR then
        persist.destroy(actor)
        return nil, "the game's restore refused it: " .. tostring(whyR)
    end
    return actor, pc, id
end
M.make = make

local function wait(msg, w, what)
    local wire = msg[3]
    w = w or { msg = msg, at = now() }
    waiting[wire] = w
    if not w.said and now() - w.at > CFG.SAY_WAIT then
        w.said = true
        log("placed: %s %s from player %s still waits for %s", msg[4], wire, tostring(msg.from), what)
    end
end

onPlaced = function(msg, w)
    local wire, path, pref, part = msg[3], msg[4], msg[5], msg[6]
    local endsT, text, raw = msg[13], msg[14], msg[15]
    if not (wire and path and pref and part and endsT and text) then return end
    if not on() then
        once("offrx", "placed: a placed %s came, but the DLL has no save record calls", path)
        return
    end
    local ps = subsystem()
    if not ps then return end
    local bytes = unhex(text)
    if not bytes then
        log.debug("placed: %s %s came broken", path, wire)
        return
    end
    -- The same thing from the save here: named, not made again.
    if not byWire[wire] and raw and raw ~= wire and not copies[raw] then
        local same = props.findById(raw)
        if same and same:IsValid() then
            props.alias(wire, raw, same)
            log.debug("placed: %s %s is %s here already", path, wire, raw)
            return
        end
    end
    local cls, failed = classOf(path)
    if not cls then
        if not failed then return wait(msg, w, "its class to load") end
        once("cls" .. path, "placed: %s from player %s: no such class here", path, tostring(msg.from))
        return
    end
    local parent
    if pref ~= "-" then
        local o = actorOf(pref)
        parent = o and componentNamed(o, part)
        if not parent then return wait(msg, w, pref .. "/" .. part) end
    end
    local mine, missing = ownEnds(bytes, endsT)
    if not mine then return wait(msg, w, "its end " .. tostring(missing)) end
    -- A newer state: the copy is made anew from it.
    if dropCopy(wire) then log.debug("placed: %s %s changed in player %s's game, made anew", path, wire, tostring(msg.from)) end
    local rel = {
        loc = { X = tonumber(msg[7]) or 0, Y = tonumber(msg[8]) or 0, Z = tonumber(msg[9]) or 0 },
        rot = { Pitch = tonumber(msg[10]) or 0, Yaw = tonumber(msg[11]) or 0, Roll = tonumber(msg[12]) or 0 },
    }
    local t0 = now()
    local actor, pc, id = make(ps, cls, parent, rel, mine)
    local ms = (now() - t0) * 1000
    if not actor then
        log("placed: %s %s from player %s could not be made: %s", path, wire, tostring(msg.from), tostring(pc))
        return
    end
    local key = tostring(id)
    props.alias(wire, key, pc)
    if not props.isHost then persist.keepOut(actor) end
    local e = { h = native.keep(pc), wire = wire, cls = path }
    copies[key], byWire[wire] = e, key
    e.tag = watch(actor, key)
    log.debug("placed: %s %s from player %s made here as %s in %.1f ms", path, wire, tostring(msg.from), key, ms)
end

local function onTaken(msg)
    local wire = msg[3]
    if not wire then return end
    waiting[wire] = nil
    if dropCopy(wire) then
        log.debug("placed: %s taken away in player %s's game, here too", wire, tostring(msg.from))
        return
    end
    local pc = props.findById(wire)
    if not (pc and pc:IsValid()) then return end
    local actor = pc:GetOwner()
    if not (actor and actor:IsValid()) then return end
    local id = idOf(pc)
    if id then taken[tostring(id)] = true end
    persist.destroy(actor)
    log.debug("placed: %s taken away in player %s's game, here too", wire, tostring(msg.from))
end

function M.handle(msg)
    local kind = msg[1]
    if (kind == "plc" or kind == "plcx") and not CFG.ENABLED then return true end
    if kind == "plc" then
        local ok, err = pcall(onPlaced, msg)
        if not ok then log.error("placed: %s", tostring(err)) end
        return true
    end
    if kind == "plcx" then
        local ok, err = pcall(onTaken, msg)
        if not ok then log.error("placed: %s", tostring(err)) end
        return true
    end
    return false
end

function M.init(netModule, logFn, localPCFn)
    net, localPC = netModule, localPCFn
    log = setmetatable({ debugOn = true, debug = logFn, info = logFn, warn = logFn, error = logFn },
        { __call = function(_, ...) return logFn(...) end })
    props, persist, power = require("props"), require("persist"), require("power")
end

function M.reset()
    for _, q in ipairs(queue) do native.release(q.h) end
    for _, e in pairs(own) do native.unwatchEnd(e.tag) native.release(e.h) end
    for _, e in pairs(copies) do native.unwatchEnd(e.tag) native.release(e.h) end
    follower, base, queue, own, copies, byWire, waiting, taken = nil, nil, {}, {}, {}, {}, {}, {}
    lastCheck, lastRetry = -100, -100
end

return M
