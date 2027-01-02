-- Containers (player boxes, buoys, the fishing box): the host owns what is in
-- them. Each side watches the containers near its own player. A change the
-- host makes is sent as the full contents (boxs); a change the guest makes is
-- sent as item +/- count (boxd), applied by the host, which answers with the
-- full contents for the guest to match. The guest asks for the contents the
-- first time a container comes into range (boxq), since loot can differ.
-- Contents are read with GetAllItems + GetNumItems: no out parameters (see
-- the memory leak in docs/arkiv.md).
-- Item state (charge, fill level, ammo, wear, attachments) travels beside the
-- counts: all of it in boxs, and in boxd what was put in and what was taken out,
-- so the very same item leaves the other box. RemoveItem takes the first slot, the
-- charged battery instead of the empty one beside it (bench 2026-12-29).
-- The guest numbers its changes to a box, and the host applies them in order, each once,
-- and names the last one in boxs. Contents without the guest's latest change are older
-- than it and are left alone; changes not answered are sent again. What the guest did
-- since its last look is sent before the host's contents are taken over. Without this a
-- swap made while an answer was on its way lost one item and doubled the other.
local M = {}

local native = require("native")

local INV_CLASS = "/Script/Voyage.VoyageBaseInventoryComponent"
local RANGE = 1200
local SCAN_EVERY = 2
local POLL_EVERY = 0.5
local ASK_AGAIN = 5
-- A swap within one poll leaves the counts as they were; the slots' own
-- timestamps show it. Looked at more seldom, 0.08 ms for 13 slots.
local SLOTS_EVERY = 2
local MAX_STATE_BYTES = 16384   -- a pistol with two attachments is 2352
-- A message is one packet, and over LAN one above 65507 bytes is lost without a
-- word (lan.py). Longer states go ahead in parts (boxp).
local PART = 40000

local net, log, localPC, now, props, isHost
local candidates, lastScan, lastPoll = {}, -100, -100
local known = {}            -- local id -> { counts, fp, slots, sigs, slotsAt, closed, loot,
                            --   asking, met, out, no, asked, host, answer (guest), from, last (host) }
local parts, partNo = {}, 0 -- wire id -> { key, got = { [i] = text } }
-- Changes and parts from before a restart or another world must not match new ones.
local session
local function newSession() session = string.format("%x%x", os.time(), math.random(0, 0xffffff)) end
newSession()
local loaded = {}

local function pathOf(obj)
    return obj:GetFullName():match("%S+%s+(%S+)")
end

local function loadItem(path)
    local item = loaded[path]
    if item and item:IsValid() then return item end
    item = StaticFindObject(path)
    if not (item and item:IsValid()) then
        pcall(LoadAsset, path:match("^(.-)%.") or path)
        item = StaticFindObject(path)
    end
    if item and item:IsValid() then loaded[path] = item return item end
    return nil
end

local function counts(inv)
    local out = {}
    for _, e in ipairs(inv:GetAllItems() or {}) do
        local okG, it = pcall(function() return e:get() end)
        it = (okG and it) or e
        if it:IsValid() then
            local p = pathOf(it)
            loaded[p] = it
            out[p] = inv:GetNumItems(it)
        end
    end
    return out
end

local function fingerprint(inv)
    return inv:GetTotalNumItems() .. ":" .. inv:GetNumOccupiedSlots()
end

local function encode(c)
    local parts = {}
    for p, n in pairs(c) do if n ~= 0 then parts[#parts + 1] = p .. "=" .. n end end
    table.sort(parts)
    return table.concat(parts, ";")
end

local function decode(s)
    local out = {}
    for p, n in (s or ""):gmatch("([^;=]+)=(%-?%d+)") do out[p] = tonumber(n) end
    return out
end

local function diff(from, to)
    local d, any = {}, false
    for p, n in pairs(to) do
        if n ~= (from[p] or 0) then d[p] = n - (from[p] or 0) any = true end
    end
    for p, n in pairs(from) do
        if to[p] == nil and n ~= 0 then d[p] = -n any = true end
    end
    return d, any
end

-- A slot's ItemDataMap holds what ItemData does not: a petrol backpack's fuel is the module
-- state under "Comp0" (bench 2026-11-25). Encoded "key=hex+key=hex". Written by adding an
-- empty entry and filling its Data byte by byte; a Lua byte list handed to the game in one
-- go crashed it (SetSlotData, 2026-11-22). The key is a plain string: an entry added with
-- FString(key) reads back the same here, but the game does not find it, and a battery with
-- 37 in it was worn with 0 (bench 2026-12-29; with the plain string 37).
local function mapEncode(data)
    local parts = {}
    data.ItemDataMap:ForEach(function(k, v)
        local hex = {}
        v:get().Data:ForEach(function(_, b) hex[#hex + 1] = string.format("%02x", b:get()) end)
        parts[#parts + 1] = k:get():ToString() .. "=" .. table.concat(hex)
    end)
    table.sort(parts)
    return table.concat(parts, "+")
end

local function mapWrite(data, enc)
    local n = 0
    for key, hex in (enc or ""):gmatch("([%w_]+)=(%x*)") do
        local arr
        data.ItemDataMap:ForEach(function(k, v) if k:get():ToString() == key then arr = v:get().Data end end)
        if not arr then
            data.ItemDataMap:Add(key, { Data = {} })
            data.ItemDataMap:ForEach(function(k, v) if k:get():ToString() == key then arr = v:get().Data end end)
        end
        if arr then
            arr:Empty()
            local i = 0
            for h in hex:gmatch("%x%x") do
                i = i + 1
                arr[i] = tonumber(h, 16)
            end
            n = n + 1
        end
    end
    return n
end

local function mapCount(data)
    local n = 0
    data.ItemDataMap:ForEach(function() n = n + 1 end)
    return n
end

-- What each slot holds: index -> { sig, path, n, flags, state }, state = "hex/map" or nil
-- for an item without any. A slot whose sig is that in old keeps what was read then.
local function readSlots(inv, c, old)
    local paths, out = {}, {}
    for p in pairs(c) do paths[p:match("[^%.]+$")] = p end
    inv.Items:ForEach(function(k, v)
        local s = v:get()
        local data, name = s.Data, s.AssetName:ToString()
        local path = paths[name]
        if not path then return end
        local i, len = k:get(), data.ItemData:GetArrayNum()
        local sig = table.concat({ name, data.ItemCount, tostring(data.Timestamp), len }, ":")
        if old and old[i] and old[i].sig == sig then out[i] = old[i] return end
        local e = { sig = sig, path = path, n = data.ItemCount, flags = data.Flags }
        local map = mapEncode(data)
        if (len > 0 or map ~= "") and len + #map / 2 <= MAX_STATE_BYTES then
            local hex = {}
            data.ItemData:ForEach(function(_, b) hex[#hex + 1] = string.format("%02x", b:get()) end)
            e.state = table.concat(hex) .. "/" .. map
        end
        out[i] = e
    end)
    return out
end

local function slotSigs(inv)
    local out = {}
    inv.Items:ForEach(function(k, v)
        local s = v:get()
        out[#out + 1] = table.concat({ k:get(), s.AssetName:ToString(), s.Data.ItemCount, tostring(s.Data.Timestamp) }, ":")
    end)
    table.sort(out)
    return table.concat(out, ";")
end

-- The slots with state as a list of { path, n, flags, state }.
local function stateList(slots)
    local out = {}
    for _, e in pairs(slots) do if e.state then out[#out + 1] = e end end
    return out
end

-- What is in one list and not in the other. Flags are left out of it: the backpack
-- sets them by itself, and the two games would correct each other.
local function stateDiff(from, to)
    local left, removed, added = {}, {}, {}
    local function key(e) return e.path .. "*" .. e.n .. "*" .. e.state end
    for _, e in ipairs(from) do
        local k = key(e)
        left[k] = left[k] or {}
        table.insert(left[k], e)
    end
    for _, e in ipairs(to) do
        local l = left[key(e)]
        if l and #l > 0 then table.remove(l) else added[#added + 1] = e end
    end
    for _, l in pairs(left) do for _, e in ipairs(l) do removed[#removed + 1] = e end end
    return removed, added
end

local function encodeStates(list)
    local out = {}
    for _, e in ipairs(list) do out[#out + 1] = table.concat({ e.path, e.n, e.flags, e.state }, "*") end
    table.sort(out)
    return table.concat(out, ";")
end

local function decodeStates(s)
    local out = {}
    for path, n, flags, state in (s or ""):gmatch("([^;*]+)%*(%d+)%*(%-?%d+)%*([^;*]*)") do
        out[#out + 1] = { path = path, n = tonumber(n), flags = tonumber(flags), state = state }
    end
    return out
end

-- Only into a slot just made: its array is empty, and nothing of the player's is written over.
local function writeState(inv, slot, e)
    local hex, map = e.state:match("^(%x*)/(.*)$")
    local done = false
    inv.Items:ForEach(function(k, v)
        if done or not hex or k:get() ~= slot then return end
        local data = v:get().Data
        local i = 0
        for h in hex:gmatch("%x%x") do
            i = i + 1
            data.ItemData[i] = tonumber(h, 16)
        end
        data.Flags = e.flags
        mapWrite(data, map)
        done = true
    end)
    return done
end

local function isContainer(owner)
    return owner:GetClass():GetFName():ToString():sub(1, 13) == "BP_Inventory_"
end

local function idOfActor(owner, persistCls)
    -- Placed in the level: the same name in both games, while the save id can
    -- be shared (props.idOf).
    local path = owner:GetFullName():match("%S+%s+(%S+)")
    if path and path:find("_UAID_", 1, true) then return path end
    local pc = owner:GetComponentByClass(persistCls or StaticFindObject("/Script/Voyage.VoyagePersistentActorComponent"))
    local id = pc and pc:IsValid() and pc.PersistentUniqueId
    if not id or id == 0 then return nil end
    return tostring(id)
end

-- 0x30 leaves out class defaults and templates (archetypes), exactly the ones
-- named Default__/_GEN_VARIABLE (measured, testbank/motor/skanpris.lua); with
-- the class looked up once, the scan took half the time (2026-11-21).
-- FindObjects takes 3 ms for 1800 inventories, the calls on each 41 ms, every
-- 2 s a stall (2026-11-24). What an inventory is, is kept by address and looked
-- at again after 20-40 s, spread out; one without a save id yet soon.
local invCache = {}         -- address -> { untilT, cand = { path, id }, owner } or { untilT }
local RECHECK, RECHECK_SPREAD, RECHECK_EMPTY = 20, 20, 2
local MAX_CHECKS = 300      -- after loading every inventory is new

local function scan()
    candidates = {}
    local persistCls = StaticFindObject("/Script/Voyage.VoyagePersistentActorComponent")
    local c0 = os.clock()
    local ok, comps = pcall(native.all, "VoyageBaseInventoryComponent", 0x30)
    local c1, checked = os.clock(), 0
    local t, cache = now(), {}
    for _, c in ipairs((ok and comps) or {}) do
        pcall(function()
            local addr = c:GetAddress()
            local e = invCache[addr]
            -- Over the cap an expired entry is used once more; a new one waits.
            if not (e and e.untilT > t) and checked >= MAX_CHECKS then
                if not e then return end
            elseif not (e and e.untilT > t) then
                checked = checked + 1
                e = { untilT = t + RECHECK + math.random() * RECHECK_SPREAD }
                local owner = c:GetOwner()
                if owner and owner:IsValid() and isContainer(owner) then
                    local id = idOfActor(owner, persistCls)
                    if id then e.cand, e.owner = { path = pathOf(c), id = id }, owner
                    else e.untilT = t + RECHECK_EMPTY end
                end
            end
            cache[addr] = e
            -- The puppet's box is told apart only after it is made.
            if e.cand and not (M.skip and M.skip(e.owner)) then candidates[#candidates + 1] = e.cand end
        end)
    end
    invCache = cache
    local c2 = os.clock()
    if (c2 - c0) * 1000 > 15 then
        log("lådor: genomgång %.0f ms (sökning %.0f, %d av %d kontrollerade)", (c2 - c0) * 1000, (c1 - c0) * 1000,
            checked, #((ok and comps) or {}))
    end
end

-- The containers with a save id, { path, id }, as of the last scan (ocean.lua).
function M.list() return candidates end

local function inventoryOf(id)
    local pc = props.findById(id)
    if not (pc and pc:IsValid()) then return nil end
    local owner = pc:GetOwner()
    if not (owner and owner:IsValid()) then return nil end
    local inv = owner:GetComponentByClass(StaticFindObject(INV_CLASS))
    if inv and inv:IsValid() then return inv, owner end
    return nil
end

-- Applies a per-item difference; returns how many items it could not move.
local function apply(inv, d)
    local short = 0
    for p, n in pairs(d) do
        local item = loadItem(p)
        if not item then
            short = short + math.abs(n)
            log("lådor: hittar inte föremålet %s", p)
        elseif n > 0 then
            local added = inv:AddItems({ [item] = n }, true, true, 0)
            if (added or 0) < n then short = short + n - (added or 0) end
        elseif n < 0 then
            local removed = inv:RemoveItem(item, -n, -1, true)
            if (removed or 0) < -n then short = short + (-n) - (removed or 0) end
        end
    end
    return short
end

local function slotSet(inv)
    local set = {}
    inv.Items:ForEach(function(k) set[k:get()] = true end)
    return set
end

-- As apply, with the state: removed and added are lists as from stateDiff, d the whole
-- difference per item, those included. Returns how many items it could not move. k.slots
-- keeps only the slots left alone, so note reads no more than what was moved (bench
-- 2026-12-29: 7 ms for one worn pistol into a box of 23).
local function change(inv, k, d, removed, added)
    local okR, slots = pcall(readSlots, inv, counts(inv), k.slots)
    if not okR then k.slots = nil return apply(inv, d) end
    k.slots = slots
    local want, plain = {}, {}
    local function touch(p)
        if want[p] then return end
        local item = loadItem(p)
        want[p] = { item = item, n = (item and inv:GetNumItems(item) or 0) + (d[p] or 0) }
        plain[p] = d[p] or 0
        if not item then log("lådor: hittar inte föremålet %s", p) end
    end
    for p in pairs(d) do touch(p) end
    for _, e in ipairs(removed) do touch(e.path) plain[e.path] = plain[e.path] + e.n end
    for _, e in ipairs(added) do touch(e.path) plain[e.path] = plain[e.path] - e.n end
    -- Out first, to make room.
    for _, e in ipairs(removed) do
        local at
        for i, s in pairs(slots) do
            if s.path == e.path and s.state == e.state and s.n == e.n then at = i break end
        end
        if at and inv:RemoveSlot(at, e.n, true) then slots[at] = nil
        else plain[e.path] = plain[e.path] - e.n end    -- not here: another of its kind goes
    end
    for p, n in pairs(plain) do
        if n < 0 and want[p].item then
            for i, s in pairs(slots) do
                if n < 0 and s.path == p and not s.state then
                    local take = math.min(s.n, -n)
                    if inv:RemoveSlot(i, take, true) then n = n + take slots[i] = nil end
                end
            end
            if n < 0 then
                inv:RemoveItem(want[p].item, -n, -1, true)
                for i, s in pairs(slots) do if s.path == p then slots[i] = nil end end
            end
        end
    end
    for p, n in pairs(plain) do
        if n > 0 and want[p].item then
            -- Not on top of a stack that has a state of its own.
            local stack = true
            for _, s in pairs(slots) do if s.path == p and s.state then stack = false end end
            local okA, got = pcall(function() return inv:AddItems({ [want[p].item] = n }, stack, true, 0) end)
            got = okA and got or 0
            if not stack and got < n then pcall(function() inv:AddItems({ [want[p].item] = n - got }, true, true, 0) end) end
        end
    end
    for _, e in ipairs(added) do
        local item = want[e.path].item
        if item then
            local before = slotSet(inv)
            local okA, got = pcall(function() return inv:AddItems({ [item] = e.n }, false, true, 0) end)
            if okA and (got or 0) > 0 then
                local fresh
                for i in pairs(slotSet(inv)) do if not before[i] then fresh = i end end
                local okW, done = pcall(writeState, inv, fresh, e)
                if not (okW and done) then log("lådor: %s kom in utan sitt tillstånd", e.path) end
            end
        end
    end
    local short = 0
    for p, w in pairs(want) do
        if w.item then short = short + math.abs(w.n - inv:GetNumItems(w.item)) else short = short + math.abs(d[p] or 0) end
    end
    return short
end

local function closedOf(owner)
    local ok, v = pcall(function() return owner.IsClosed end)
    if ok and type(v) == "boolean" then return v end
    return nil
end

local function setLid(owner, closed)
    if closedOf(owner) == closed then return end
    -- Open/Close only play the lid; the state is the base class's IsClosed.
    pcall(function() owner.IsClosed = closed end)
    pcall(function() if closed then owner:Close() else owner:Open() end end)
end

-- Remembers what the box holds now. fresh: read every slot again.
local function note(k, inv, fresh)
    k.counts, k.fp = counts(inv), fingerprint(inv)
    local ok, slots = pcall(readSlots, inv, k.counts, not fresh and k.slots or nil)
    if not ok and not M.stateErrLogged then M.stateErrLogged = true log("lådor: tillstånd gick inte att läsa: %s", tostring(slots)) end
    k.slots = ok and slots or nil
    local okS, sigs = pcall(slotSigs, inv)
    k.sigs, k.slotsAt = okS and sigs or nil, now()
end

-- states nil: could not be read, and the other side goes by the counts alone.
local function sendStates(kind, wire, items, states, mark, answer)
    if states and #states > PART then
        partNo = partNo + 1
        local n = math.ceil(#states / PART)
        local key = session .. "x" .. partNo
        for i = 1, n do net.send("boxp", wire, key, i, states:sub((i - 1) * PART + 1, i * PART)) end
        states = "@" .. key .. ":" .. n
    elseif states == "" then
        states = "-"
    end
    net.send(kind, wire, items, states, mark, answer)
end

-- The states of a message, "" when there are none; nil and true when parts are missing.
local function statesOf(wire, field)
    if field == nil or field == "" then return nil end
    local key, n = field:match("^@(%w+):(%d+)$")
    if not key then return field == "-" and "" or field end
    local p = parts[wire]
    parts[wire] = nil
    local all = {}
    for i = 1, tonumber(n) do
        if not (p and p.key == key and p.got[i]) then return nil, true end
        all[i] = p.got[i]
    end
    return table.concat(all)
end

-- Numbered too: over LAN an older one can overtake a newer.
local answerNo = 0
local function sendContents(id, k)
    answerNo = answerNo + 1
    sendStates("boxs", props.wire(id), encode(k.counts), k.slots and encodeStates(stateList(k.slots)), k.from and (k.from .. "." .. k.last) or "",
        session .. "." .. answerNo)
end

-- What was done in the box since note: the difference, what was taken out and put in.
-- nil when nothing was.
local function changed(k, inv)
    local before, slots = k.counts, k.slots
    note(k, inv)
    local d, any = diff(before, k.counts)
    local removed, added = {}, {}
    if slots and k.slots then removed, added = stateDiff(stateList(slots), stateList(k.slots)) end
    if not any and #removed == 0 and #added == 0 then return nil end
    return d, removed, added, slots ~= nil and k.slots ~= nil
end

-- Sent with the oldest number not answered yet: where a host that knows none of them starts.
local function sendOne(id, k, c)
    sendStates("boxd", props.wire(id), c.items, c.states, table.concat({ session, c.no, k.out[1].no }, "."))
end

local function sendChange(id, k, d, removed, added, withStates)
    k.no = (k.no or 0) + 1
    k.out = k.out or {}
    local c = { no = k.no, items = encode(d),
        states = withStates and (#removed + #added > 0 and encodeStates(added) .. "#" .. encodeStates(removed) or "") or nil }
    k.out[#k.out + 1] = c
    if #k.out == 1 then k.asked = now() end
    sendOne(id, k, c)
end

-- The question, or every change without an answer, again.
local function askAgain(id, k)
    k.asked = now()
    if k.asking then net.send("boxq", props.wire(id)) return end
    for _, c in ipairs(k.out) do sendOne(id, k, c) end
end

local function lootOf(owner)
    local ok, v = pcall(function() return owner.InitialLootSpawned end)
    return ok and v == true
end

local function sendFull(id, inv, k)
    note(k, inv, true)
    sendContents(id, k)
end

local function watch(id, inv, owner)
    local k = known[id]
    if not k then
        k = { closed = closedOf(owner), loot = lootOf(owner) }
        note(k, inv)
        k.slotsAt = now() + math.random() * SLOTS_EVERY     -- not all in the same poll
        known[id] = k
        if not isHost then
            k.asking = true
            askAgain(id, k)
        end
        return
    end
    local closed = closedOf(owner)
    if closed ~= nil and closed ~= k.closed then
        k.closed = closed
        net.send("boxlid", props.wire(id), closed and 1 or 0)
    end
    if (k.asking or k.out) and now() - k.asked > ASK_AGAIN then askAgain(id, k) end
    if k.asking then return end
    if fingerprint(inv) == k.fp then
        if now() - k.slotsAt < SLOTS_EVERY then return end
        k.slotsAt = now()
        local ok, sigs = pcall(slotSigs, inv)
        if not ok or sigs == k.sigs then return end
    end
    local d, removed, added, withStates = changed(k, inv)
    if not d then return end
    if isHost then sendContents(id, k) else sendChange(id, k, d, removed, added, withStates) end
    log("lådor: %s ändrad hos mig: %s, tillstånd +%d -%d", id, encode(d), #added, #removed)
end

-- Blueprint class names do not work in FindObjects; modules are found through
-- their C++ module component, filtered on the owner's class name.
-- Walking every module of the world (about 750, five calls each) every 3 s
-- (machines) and 5 s (terminals) gave the same answer until a module was made
-- or destroyed. It is kept per name while native.all's list version is the
-- same (meigrafd's fork, 0.3.32); without the DLL every call walks as before.
-- A component whose owner is not there yet is kept aside and asked again: the
-- version does not change when its owner comes.
local namedKept = {}        -- match -> { version, owners, open }
local function namedOwner(c, match)
    local owner = c:GetOwner()
    if not (owner and owner:IsValid()) then return nil, c:IsValid() end
    if owner:GetClass():GetFName():ToString():find(match) then
        local full = pathOf(owner)
        if not (full:find("Default__", 1, true) or full:find("_GEN_VARIABLE", 1, true)) then return owner end
    end
    return nil, false
end

function M.modulesNamed(match)
    local out = {}
    local ok, comps, version = pcall(native.all, "VoyageModuleComponent", 0x30)
    local kept = ok and version and namedKept[match]
    if kept and kept.version == version then
        local open = {}
        for _, c in ipairs(kept.open) do
            local okC, owner, later = pcall(namedOwner, c, match)
            if okC and owner then kept.owners[#kept.owners + 1] = owner
            elseif okC and later then open[#open + 1] = c end
        end
        kept.open = open
        for _, owner in ipairs(kept.owners) do
            if owner:IsValid() then out[#out + 1] = owner end
        end
        return out
    end
    local open = {}
    for _, c in ipairs((ok and comps) or {}) do
        local okC, owner, later = pcall(namedOwner, c, match)
        if okC and owner then out[#out + 1] = owner
        elseif not okC or later then open[#open + 1] = c end
    end
    namedKept[match] = ok and version and { version = version, owners = { table.unpack(out) }, open = open } or nil
    return out
end

M.counts, M.diff, M.apply, M.encode, M.decode, M.loadItem, M.idOfActor = counts, diff, apply, encode, decode, loadItem, idOfActor
M.mapEncode, M.mapWrite, M.mapCount = mapEncode, mapWrite, mapCount

function M.init(netModule, logFn, localPCFn, nowFn, propsModule, host)
    net, log, localPC, now, props, isHost = netModule, logFn, localPCFn, nowFn, propsModule, host
end

function M.reset()
    candidates, known, lastScan, lastPoll, invCache = {}, {}, -100, -100, {}
    parts = {}
    newSession()
    namedKept = {}
end

function M.tick()
    local t = now()
    if t - lastPoll < POLL_EVERY then return end
    lastPoll = t
    if t - lastScan >= SCAN_EVERY then lastScan = t scan() end
    local pawn = localPC().Pawn
    if not (pawn and pawn:IsValid()) then return end
    local me = pawn:K2_GetActorLocation()
    for _, cand in ipairs(candidates) do
        local inv = StaticFindObject(cand.path)
        local owner = inv and inv:IsValid() and inv:GetOwner()
        -- A detonated sea mine left its inventory without an owner, and the error
        -- stopped every box's sync each poll (bench 2026-12-01).
        if owner and owner:IsValid() then
            local l = owner:K2_GetActorLocation()
            local dx, dy, dz = l.X - me.X, l.Y - me.Y, l.Z - me.Z
            if dx * dx + dy * dy + dz * dz < RANGE * RANGE then
                local ok, err = pcall(watch, cand.id, inv, owner)
                if not ok then log("lådor-fel %s: %s", cand.id, tostring(err)) end
            end
        end
    end
end

function M.handle(msg)
    local kind = msg[1]
    if kind ~= "boxs" and kind ~= "boxd" and kind ~= "boxq" and kind ~= "boxlid" and kind ~= "boxp" then return false end
    local id = msg[3]
    if kind == "boxp" then
        if not id or not tonumber(msg[5]) then return true end
        if not (parts[id] and parts[id].key == msg[4]) then parts[id] = { key = msg[4], got = {} } end
        parts[id].got[tonumber(msg[5])] = msg[6] or ""
        return true
    end
    local inv, owner = inventoryOf(id)
    if not inv then
        log("lådor: %s %s finns inte här", kind, tostring(id))
        return true
    end
    local localId = idOfActor(owner) or id
    local k = known[localId]
    if not k then
        k = { closed = closedOf(owner), loot = lootOf(owner) }
        note(k, inv)
        if not isHost and kind ~= "boxs" then k.asking, k.asked = true, -100 end
        known[localId] = k
    end
    if kind == "boxlid" then
        local closed = msg[4] == "1"
        k.closed = closed
        setLid(owner, closed)
    elseif kind == "boxq" and isHost then
        sendFull(localId, inv, k)
    elseif kind == "boxd" and isHost then
        local from, no, first = (msg[6] or ""):match("^(%w+)%.(%d+)%.(%d+)$")
        no, first = tonumber(no), tonumber(first)
        local last = from and (from == k.from and k.last or first - 1)
        if from and no <= last then     -- applied already, the answer was lost
            note(k, inv)
            sendContents(localId, k)
            return true
        end
        -- One before it is missing: left unanswered, and the guest sends them all again.
        if from and no > last + 1 then return true end
        local states, lost = statesOf(id, msg[5])
        if lost then    -- unanswered, so the guest sends it all again
            log("lådor: %s: delar av gästens ändring saknas", localId)
            return true
        end
        k.from, k.last = from, no
        local d = decode(msg[4])
        -- The guest may have opened it first and spawned its own loot.
        pcall(function() owner.InitialLootSpawned = true end)
        local ok, short
        if states then
            local added, removed = states:match("^([^#]*)#?(.*)$")
            ok, short = pcall(change, inv, k, d, decodeStates(removed), decodeStates(added))
        else
            ok, short = pcall(apply, inv, d)
        end
        if not ok then log("lådor-fel %s: %s", localId, tostring(short)) short = 0 end
        log("lådor: gästen ändrade %s: %s%s", localId, msg[4] or "", short > 0 and (" (" .. short .. " fick inte plats)") or "")
        note(k, inv)
        sendContents(localId, k)
    elseif kind == "boxs" and not isHost then
        local host, answer = (msg[7] or ""):match("^(%w+)%.(%d+)$")
        answer = tonumber(answer)
        if host and host == k.host and answer <= k.answer then return true end
        if k.out then
            local from, last = (msg[6] or ""):match("^(%w+)%.(%d+)$")
            while from == session and k.out[1] and k.out[1].no <= tonumber(last) do table.remove(k.out, 1) end
            if k.out[1] then return true end     -- older than my latest change
        end
        local states, lost = statesOf(id, msg[5])
        if lost then
            log("lådor: %s: delar av värdens innehåll saknas, frågar igen", localId)
            k.out = nil
            if not k.asking then k.asking, k.asked = true, now() end
            return true
        end
        if host then k.host, k.answer = host, answer end
        local first = k.asking and not k.met
        k.out, k.asking, k.met = nil, nil, true
        local mine, out, in_, withStates = changed(k, inv)
        -- Loot this game made in a box the host answers for is not the guest's doing.
        if mine and not (first and lootOf(owner) and not k.loot) then
            sendChange(localId, k, mine, out, in_, withStates)
            return true
        end
        local d, any = diff(k.counts, decode(msg[4]))
        local removed, added = {}, {}
        if states and k.slots then removed, added = stateDiff(stateList(k.slots), decodeStates(states)) end
        if any or #removed > 0 or #added > 0 then
            local ok, short
            if states and k.slots then ok, short = pcall(change, inv, k, d, removed, added)
            else ok, short = pcall(apply, inv, d) end
            if not ok then log("lådor-fel %s: %s", localId, tostring(short)) short = 0 end
            log("lådor: %s satt som värdens: %s, tillstånd +%d -%d%s", localId, encode(d), #added, #removed,
                short > 0 and (" (" .. short .. " gick inte)") or "")
        end
        note(k, inv)
    end
    return true
end

return M
