-- Loot floating in the water (crates, tyres, trash: dynamic mesh actors showing
-- a DA_ItemLoot item) is spawned at random by BP_OceanTrashArea in each game.
-- The host owns it: the guest's areas are stopped (MaxToSpawnActive 0) and
-- loot the guest spawns anyway is removed; new loot in the host's game is sent
-- as a drop, which the guest recreates and links by id like any dropped item.
-- Loot from the shared save has the same save id in both games.
--
-- Since 2026-11-16 the same goes for every loose item the game makes on its
-- own away from the players: an egg sack or crate bursting, a recycler on
-- land. Each game burst its own and the loot was there twice, appearing out
-- of nowhere in the other game. The host's is sent; the guest's is removed.
local M = {}

local native = require("native")

local PERSIST_CLASS = "/Script/Voyage.VoyagePersistentActorComponent"
local SCAN_SECONDS = 2
local LOAD_GRACE = 60          -- loot already there or streaming in counts as the save's
local OWN_DROP_RADIUS = 500    -- drops.lua handles what a player drops
local GUEST_GRACE = 5          -- a copy of the host's loot gets linked within this

local net, log, localPC, now, props, isHost
local worldSince, lastScan = nil, -100
local known = {}               -- save id -> true: loot seen before
local suspects = {}            -- guest: save id -> first seen
local stoppedAreas = {}

-- Night water egg sacks rise from the deep on their own buoyancy. The guest's
-- copies lost it and fell kilometres under the sea while the host's floated up
-- (bench 2026-12-01), so 2an saw almost none. The host sends the place of the
-- sacks it sent once a second; the guest's copy has no physics and follows.
local SACK_SECONDS, SACK_MOVE = 1, 20
local sentSacks = {}           -- host: wire id -> actor path
local sackSent = {}            -- host: wire id -> last place sent
local sackFollow = {}          -- guest: wire id -> { comp, from, to, t0, span }
local lastSacks = -100

local function f1(v) return string.format("%.1f", v or 0) end

-- Every loose item in the world is gone through: the class is looked up once
-- per scan, not per item (scans took up to 107 ms in new areas, 2026-11-21).
-- FindObjects takes 2 ms for 1700 items, the calls on each item 27 ms, every
-- 2 s a stall (2026-11-24). What an item is, is kept by address and looked at
-- again after 20-40 s, spread so the items do not all come due at once; an
-- item without loot yet is looked at again soon.
local itemCache = {}           -- address -> { untilT, id, item, sack } or { untilT, none = true }
local RECHECK, RECHECK_SPREAD, RECHECK_EMPTY = 20, 20, 4
-- After loading every item is new: 1900 checks a scan took 20-38 ms for the
-- first minute. The rest wait for the next scans.
local MAX_CHECKS = 300

local function loot()
    local c0 = os.clock()
    local ok, found = pcall(native.all, "VoyageDynamicMeshActor", 0x10)
    local c1, checked = os.clock(), 0
    local list = {}
    local persistCls = StaticFindObject(PERSIST_CLASS)
    if not (persistCls and persistCls:IsValid()) then return list end
    local t, cache = now(), {}
    for _, a in ipairs((ok and found) or {}) do
        pcall(function()
            local addr = a:GetAddress()
            local c = itemCache[addr]
            -- Over the cap an expired entry is used once more; a new one waits.
            if not (c and c.untilT > t) and checked >= MAX_CHECKS then
                if not c then return end
            elseif not (c and c.untilT > t) then
                checked = checked + 1
                c = { untilT = t + RECHECK_EMPTY * (1 + math.random()), none = true }
                if a:IsValid() then
                    local it = a.CurrentVisualizeItem
                    local pc = it and it:IsValid() and a:GetComponentByClass(persistCls)
                    local id = pc and pc:IsValid() and pc.PersistentUniqueId
                    if id and id ~= 0 then
                        -- Placed in the level (_UAID_): part of the map in both games. Its
                        -- id in props.lua is the path, so the guest's removal of one it
                        -- took for its own was not suppressed and the host lost the
                        -- original (477 items at Lazarus Complex, bench 2026-12-11).
                        local okZ, zone = pcall(function() return pc.LastStoredZoneId:ToString() end)
                        local placed = a:GetFName():ToString():find("_UAID_", 1, true) ~= nil
                        c = { untilT = t + RECHECK + math.random() * RECHECK_SPREAD, id = tostring(id), item = it,
                            sack = a:GetClass():GetFName():ToString():find("Eggsack", 1, true) ~= nil,
                            saved = placed or (okZ and zone ~= "None" and zone ~= "") }
                    end
                end
            end
            cache[addr] = c
            if not c.none then list[#list + 1] = { actor = a, id = c.id, item = c.item, sack = c.sack, saved = c.saved } end
        end)
    end
    itemCache = cache
    local c2 = os.clock()
    if (c2 - c0) * 1000 > 15 then
        log("hav: genomgång %.0f ms (sökning %.0f, %d av %d kontrollerade, minne %.0f MB)", (c2 - c0) * 1000, (c1 - c0) * 1000,
            checked, #((ok and found) or {}), collectgarbage("count") / 1024)
    end
    return list
end

local function nearOwnPawn(a)
    local ok, near = pcall(function()
        local p, l = localPC().Pawn:K2_GetActorLocation(), a:K2_GetActorLocation()
        return (p.X - l.X) ^ 2 + (p.Y - l.Y) ^ 2 + (p.Z - l.Z) ^ 2 < OWN_DROP_RADIUS ^ 2
    end)
    return ok and near
end

-- Within reach of the player drops.lua sends what is new. What it refused (made over 5 m
-- away beside a machine, "not my machine's") was then left to it here for good once the
-- player walked up: scrap, batteries and tyres that only one of the two had, and that the
-- other's game could not find when they were taken (player reports 2026-12-25). Still
-- unsent after NEAR_GRACE it is sent. Not where the other's copy of the same lies: then
-- both games made it.
local NEAR_GRACE, TWIN = 8, 300
local function settleNear(x, items)
    if x.sack then return true end
    suspects[x.id] = suspects[x.id] or now()
    if now() - suspects[x.id] < NEAR_GRACE then return false end
    suspects[x.id] = nil
    pcall(function()
        local l, item = x.actor:K2_GetActorLocation(), x.item:GetFullName()
        for _, o in ipairs(items) do
            if o.id ~= x.id and props.isCopy(o.id) and o.item:IsValid() and o.item:GetFullName() == item then
                local p = o.actor:K2_GetActorLocation()
                if (p.X - l.X) ^ 2 + (p.Y - l.Y) ^ 2 + (p.Z - l.Z) ^ 2 < TWIN ^ 2 then return end
            end
        end
        if require("drops").sendLate(x.actor, x.id) then
            log("värld: %s (id %s) vid mig hade aldrig skickats, skickat nu", x.item:GetFName():ToString(), x.id)
        end
    end)
    return true
end

-- A copy made for the other player's drop is linked to their id.
local function isLinked(id) return props.isCopy(id) end

local function stopAreas()
    local ok, found = pcall(native.all, "VoyageOceanTrashArea", 0x10)
    for _, a in ipairs((ok and found) or {}) do
        pcall(function()
            if a:IsValid() and a.MaxToSpawnActive ~= 0 then
                local name = a:GetFName():ToString()
                if not stoppedAreas[name] then log("hav: stoppar eget skräpområde %s (max %d)", name, a.MaxToSpawnActive) end
                stoppedAreas[name] = stoppedAreas[name] or a.MaxToSpawnActive
                a.MaxToSpawnActive = 0
            end
        end)
    end
end

-- A guest alone far from the host (alone.lua): its stopped areas spawn again.
local function resumeAreas()
    local ok, found = pcall(native.all, "VoyageOceanTrashArea", 0x10)
    for _, a in ipairs((ok and found) or {}) do
        pcall(function()
            local name = a:GetFName():ToString()
            local max = stoppedAreas[name]
            if a:IsValid() and type(max) == "number" and a.MaxToSpawnActive == 0 then
                a.MaxToSpawnActive = max
                stoppedAreas[name] = nil
                log("hav: startar eget skräpområde %s igen (max %d)", name, max)
            end
        end)
    end
end

-- A copy of the guest's drop shows up a moment before drops.lua links it; sent
-- as new loot in that moment, the guest's grinder scraps came back to it and
-- lay there (2026-11-24). New loot is sent once it has stayed unlinked a while.
local HOST_GRACE = 4

-- Loot from the save streams in whenever a player comes near (world partition),
-- long after the load grace: the host sent it as new, 792 items on arriving at
-- Lazarus Complex (bench 2026-12-11), and the guest, which streamed in the same
-- items from the same save, got copies on top and removed its own. An item the
-- save has stored carries the zone it was stored in; one made this session has
-- none (LastStoredZoneId None).
local function hostScan(baseline)
    local sent = 0
    local items = loot()
    for _, x in ipairs(items) do
        if x.saved and not known[x.id] then known[x.id] = true suspects[x.id] = nil end
        if not known[x.id] and props.zeroPaired[x.actor:GetAddress()] then known[x.id] = true suspects[x.id] = nil end
        if not known[x.id] and not baseline and not isLinked(x.id) and not props.sentDrops[x.id] then
            suspects[x.id] = suspects[x.id] or now()
        end
        if not known[x.id] and (baseline or isLinked(x.id) or props.sentDrops[x.id] or now() - suspects[x.id] >= HOST_GRACE) then
            local mine = not baseline and not isLinked(x.id) and not props.sentDrops[x.id]
            local near = mine and nearOwnPawn(x.actor)
            if not near or settleNear(x, items) then known[x.id] = true suspects[x.id] = nil end
            if mine and not near then
                local l, r = x.actor:K2_GetActorLocation(), x.actor:K2_GetActorRotation()
                props.markOwn(x.id)
                if x.sack then sentSacks[props.wire(x.id)] = x.actor:GetFullName():match("%S+%s+(%S+)") end
                net.send("drop", props.wire(x.id), x.item:GetFullName():match("%S+%s+(%S+)"), f1(l.X), f1(l.Y), f1(l.Z),
                    f1(RotP(r)), f1(r.Yaw), f1(r.Roll), 1, "w")
                sent = sent + 1
                log("värld: nytt föremål %s (id %s) skickat", x.item:GetFName():ToString(), x.id)
            end
        end
    end
    return sent
end

-- Egg sacks: both games hand out the same new save ids, so a guest's own sack
-- could carry the id of a host's sack elsewhere and was kept as the host's
-- (2026-11-17). Here only sacks from the save and the mod's copies stay.
local sackPaths = {}           -- guest: path -> true for sacks present at load

local function guestSacks(baseline, items)
    for _, x in ipairs(items) do
        pcall(function()
            if not x.sack then return end
            local path = x.actor:GetFullName():match("%S+%s+(%S+)")
            if baseline or x.saved then sackPaths[path] = true return end
            if sackPaths[path] or props.claimedPaths[path] then return end
            suspects[path] = suspects[path] or now()
            if now() - suspects[path] > GUEST_GRACE then
                suspects[path] = nil
                sackPaths[path] = true
                -- Removed here: the scan below goes through the same list.
                known[x.id] = true
                props.suppressGone(x.id)
                log("värld: egen äggsäck (id %s) är inte värdens, tas bort", x.id)
                x.actor:K2_DestroyActor()
            end
        end)
    end
end

local function guestScan(baseline)
    local items = loot()
    pcall(guestSacks, baseline, items)
    for _, x in ipairs(items) do
        if not known[x.id] then
            if baseline or x.saved or isLinked(x.id) or props.sentDrops[x.id]
                or props.zeroPaired[x.actor:GetAddress()] then
                known[x.id] = true
            elseif nearOwnPawn(x.actor) then
                if settleNear(x, items) then known[x.id] = true end
            else
                suspects[x.id] = suspects[x.id] or now()
                if now() - suspects[x.id] > GUEST_GRACE then
                    known[x.id] = true
                    suspects[x.id] = nil
                    props.suppressGone(x.id)
                    log("värld: eget föremål %s (id %s) finns inte hos värden, tas bort", x.item:GetFName():ToString(), x.id)
                    pcall(function() x.actor:K2_DestroyActor() end)
                end
            end
        end
    end
end

local function sendSacks()
    if now() - lastSacks < SACK_SECONDS then return end
    lastSacks = now()
    local parts = {}
    for id, path in pairs(sentSacks) do
        local a = StaticFindObject(path)
        if not (a and a:IsValid()) then
            sentSacks[id], sackSent[id] = nil, nil
        else
            local l = a:K2_GetActorLocation()
            local was = sackSent[id]
            if not was or (l.X - was.X) ^ 2 + (l.Y - was.Y) ^ 2 + (l.Z - was.Z) ^ 2 > SACK_MOVE ^ 2 then
                sackSent[id] = { X = l.X, Y = l.Y, Z = l.Z }
                parts[#parts + 1] = string.format("%s:%s:%s:%s", id, f1(l.X), f1(l.Y), f1(l.Z))
            end
        end
    end
    if #parts > 0 then net.send("sackp", table.concat(parts, ";")) end
end

local function receiveSacks(msg)
    for id, x, y, z in (msg[3] or ""):gmatch("([^:;]+):([%d%.%-]+):([%d%.%-]+):([%d%.%-]+)") do
        pcall(function()
            local to = { X = tonumber(x), Y = tonumber(y), Z = tonumber(z) }
            local f = sackFollow[id]
            if not (f and f.comp:IsValid()) then
                local pc = props.findById(id)
                local owner = pc and pc:GetOwner()
                local root = owner and owner:IsValid() and owner.RootComponent
                if not (root and root:IsValid()) then return end
                root:SetSimulatePhysics(false)
                root:K2_SetWorldLocation(to, false, {}, true)
                sackFollow[id] = { comp = root, from = to, to = to, t0 = now(), span = SACK_SECONDS }
                log("äggsäck %s följer värden", id)
                return
            end
            local t = now()
            local k = math.min(1, (t - f.t0) / f.span)
            f.from = { X = f.from.X + (f.to.X - f.from.X) * k, Y = f.from.Y + (f.to.Y - f.from.Y) * k, Z = f.from.Z + (f.to.Z - f.from.Z) * k }
            f.to, f.t0 = to, t
        end)
    end
end

local function followSacks()
    local t = now()
    for id, f in pairs(sackFollow) do
        local ok = pcall(function()
            if not f.comp:IsValid() then error("borta") end
            local k = math.min(1, (t - f.t0) / f.span)
            f.comp:K2_SetWorldLocation({ X = f.from.X + (f.to.X - f.from.X) * k, Y = f.from.Y + (f.to.Y - f.from.Y) * k,
                Z = f.from.Z + (f.to.Z - f.from.Z) * k }, false, {}, true)
        end)
        if not ok then sackFollow[id] = nil end
    end
end

function M.handle(msg)
    if msg[1] ~= "sackp" then return false end
    if not isHost then pcall(receiveSacks, msg) end
    return true
end

function M.init(netModule, logFn, localPCFn, nowFn, propsModule, host)
    net, log, localPC, now, props, isHost = netModule, logFn, localPCFn, nowFn, propsModule, host
end

function M.reset()
    worldSince, lastScan, known, suspects, stoppedAreas, sackPaths, itemCache = nil, -100, {}, {}, {}, {}, {}
    sentSacks, sackSent, sackFollow, lastSacks = {}, {}, {}, -100
end

function M.tick()
    worldSince = worldSince or now()
    if isHost then pcall(sendSacks) else followSacks() end
    if now() - lastScan < SCAN_SECONDS then return end
    lastScan = now()
    -- Alone far from the host (alone.lua): this game's own loot and sacks are
    -- kept there; back near the host, guestScan removes them as ever.
    local alone = not isHost and require("alone").on()
    if not isHost then pcall(alone and resumeAreas or stopAreas) end
    local baseline = now() - worldSince < LOAD_GRACE
    if isHost then hostScan(baseline) elseif not alone then guestScan(baseline) end
end

return M
