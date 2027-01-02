-- Items dropped from the inventory: the game spawns a new dynamic mesh actor
-- with a new save id. The dropper sees it begin play next to its pawn and sends
-- item type, transform and id; the other game spawns the same item with
-- VoyageInventoryUtils.SpawnActorsForItems and maps the sender's id to the id
-- of its own copy (props.alias), so carrying and picking it up stay in sync.
local M = {}

local native = require("native")

local DYN_CLASS = "/Script/Voyage.VoyageDynamicMeshActor"
local PERSIST_CLASS = "/Script/Voyage.VoyagePersistentActorComponent"
local UTILS = "/Script/Voyage.Default__VoyageInventoryUtils"
local DROP_LIFT = 20   -- cm above the sender's spot on the boat, clear of the deck
local ARM_AFTER = 0         -- main.lua already waits until the world has settled
local DROP_RADIUS = 500
local MATCH_RADIUS = 400
local FOLLOW_SECONDS = 15
local REST_MOVE, REST_TICKS = 2, 10
local PENDING_TIMEOUT = 5
local MACHINE_RADIUS = 400

-- A frozen drop hung in the air where the hand let go, in both games
-- (2026-11-20). It is put on whatever is under it: the floor's height is
-- found by halving a downward trace (the hit point is an out parameter), and
-- the piece's bounds give how far its bottom is from its origin.
local FLOOR_DEPTH, FLOOR_STEPS = 300, 8
local function onFloor(actor, l)
    local ksl = StaticFindObject("/Script/Engine.Default__KismetSystemLibrary")
    local col = { R = 0, G = 0, B = 0, A = 0 }
    local function hits(depth)
        local ok, hit = pcall(function()
            return ksl:LineTraceSingle(actor, l, { X = l.X, Y = l.Y, Z = l.Z - depth }, 0, false, { actor }, 0, {}, true, col, col, 0)
        end)
        return ok and hit == true
    end
    if not hits(FLOOR_DEPTH) then return nil end
    local lo, hi = 0, FLOOR_DEPTH
    for _ = 1, FLOOR_STEPS do
        local mid = (lo + hi) / 2
        if hits(mid) then hi = mid else lo = mid end
    end
    local o, e = {}, {}
    actor:GetActorBounds(true, o, e, false)
    local c, x = (o.X and o) or o.Origin, (e.X and e) or e.BoxExtent
    local bottomBelowOrigin = l.Z - (c.Z - x.Z)
    return { X = l.X, Y = l.Y, Z = l.Z - hi + bottomBelowOrigin + 1 }
end

local net, log, localPC, now, props
local worldSince
local queue = {}            -- actors that began play, checked on the next tick
local pendingPeer = {}      -- spawns requested by the peer, waiting for their actor
local following = {}        -- own drops whose landing is streamed: { comp, id, untilT }
-- Game objects kept between ticks are holds (native.hold): IsValid on a freed one crashes.
local follow, heap = native.heldFields("comp"), native.heldFields("actor", "item")

local armed = false

-- A crafted item appears next to the player and flies into the inventory
-- about a second later. Taken for a drop, it hovered frozen on the guest and
-- popped up and vanished in the other game (2026-11-15). Actors that begin
-- play while the player's own fabricator works are left alone; one still
-- there after CRAFT_WAIT (inventory full) counts as a drop.
local CRAFT_WAIT = 3
local lastCrafting = -100
local function noteCrafting()
    local ok, busy = pcall(function()
        local pawn = localPC().Pawn
        -- At the wheel the pawn is the boat and has no fabricator; a stale one threw
        -- "TrivialObject" into the log on every tick (0.2.44).
        local fab = pawn and pawn:IsValid() and pawn.VoyageFabricator
        if not (fab and fab:IsValid()) then return false end
        return fab:IsFabricating() or fab:GetQueueLength() > 0
    end)
    if ok and busy then lastCrafting = now() end
end

local dynClass
local function isDynamic(actor)
    dynClass = (dynClass and dynClass:IsValid()) and dynClass or StaticFindObject(DYN_CLASS)
    return dynClass and dynClass:IsValid() and actor:IsA(dynClass)
end

local function pathOf(obj)
    return obj:GetFullName():match("%S+%s+(%S+)")
end

-- A portable module (petrol tank, battery) dropped from the inventory is a module
-- actor, not a dynamic mesh: it never reached the other game, so carrying it and
-- its level went nowhere (2026-11-21).
-- Only module actors by class name: flying Angels carry a module component too,
-- were sent as drops and multiplied between the games (0.2.12, 2026-11-21). The
-- name is checked first, as every actor streamed into a new area passes here.
local MODULE_CLASS = "/Script/Voyage.VoyageModuleComponent"
local PAWN = "/Script/Engine.Pawn"
-- Single-use modules (BP_SUModule_*, the fabricator's small battery) are modules
-- too and never reached the other game (user 2026-11-30).
local function isModule(actor)
    local cls = actor:GetClass():GetFName():ToString()
    if not (cls:find("^BP_Module_") or cls:find("^BP_SUModule_")) then return false end
    if actor:IsA(StaticFindObject(PAWN)) then return false end
    local m = actor:GetComponentByClass(StaticFindObject(MODULE_CLASS))
    return m ~= nil and m:IsValid()
end

-- Built modules sit in a socket or stand still; a dropped one falls free (or was
-- frozen here on a boat this game only follows).
local PLACED_RADIUS = 600
local function looseModule(actor, frozen)
    local root = actor.RootComponent
    local pa = root:GetAttachParent()
    return not (pa and pa:IsValid()) and (frozen or root:IsSimulatingPhysics(FName("None")))
end

-- Kept minimal: it runs for every actor that begins play. Only the path is
-- queued: a UObject kept from a hook until a later tick crashed UE4SS when Lua
-- collected it.
-- After a world change the hook is still registered while the next world
-- loads; what begins play then is the save's, never a drop. Taken for drops,
-- the host sent 5 carbon fibre from the reloaded world and the guest made them
-- a second time (2026-11-21).
local loaded, held = false, false
function M.pause() loaded, held = false, true end
local function itemOf(actor)
    local ok, item = pcall(function() return actor.CurrentVisualizeItem end)
    if ok and item and item:IsValid() then return item end
    local utils = StaticFindObject(UTILS)
    ok, item = pcall(function() return utils:FindItemForActor(actor) end)
    if ok and item and item:IsValid() then return item end
end

-- Whether a thing at this machine is what the machine handed out: a recycler gives
-- materials only, anything else beside it was thrown in.
local function handedOutBy(machine, item)
    if not (machine and M.machines.runsJob(machine)) then return false end
    return not machine.recycler or not item or item:GetFName():ToString():find("DA_Material_", 1, true) ~= nil
end

-- Begun here beside a recycler and not told to the other game yet (actor path -> true).
-- Ground before that, its "gone" went out with the bare save id, which in the other
-- game was another of the pieces thrown in there: 3 of 10 vanished (bench 2026-12-23).
local unsent = {}

local function onBeginPlay(ctx)
    if not armed or not loaded then return end
    local actor = ctx:get()
    -- Test bench spies get every actor: a second BeginPlay hook never fired.
    if M.spy then M.spy(pathOf(actor)) end
    local module = false
    if not isDynamic(actor) then
        local okM, m = pcall(isModule, actor)
        if not (okM and m) then return end
        module = true
    end
    local entry = { path = pathOf(actor), module = module, actor = actor }
    local okU, atRecycler = pcall(function()
        local m = M.machines and M.machines.nearMachine(actor:K2_GetActorLocation(), MACHINE_RADIUS)
        return m ~= nil and m.recycler
    end)
    if okU and atRecycler then unsent[entry.path] = true end
    if now() - lastCrafting < 1.5 then
        entry.crafted = now()
        queue[#queue + 1] = entry
        return
    end
    -- A drop on a boat this game only follows (moved by the mod every frame)
    -- was flung metres away within one tick and lost. It is frozen where it
    -- appeared; the copy in the game that moves the boat falls on its steady
    -- boat and this one follows it (props.watch there, weld at the end).
    do
        pcall(function()
            local pawn = localPC().Pawn
            local l = actor:K2_GetActorLocation()
            local p = pawn and pawn:IsValid() and pawn:K2_GetActorLocation()
            local near = p and math.sqrt((l.X - p.X) ^ 2 + (l.Y - p.Y) ^ 2 + (l.Z - p.Z) ^ 2) <= DROP_RADIUS
            -- A machine's output appears wherever the player is; on the
            -- following boat it bounced around (2026-11-16).
            local machine = M.machines and M.machines.nearMachine(l, MACHINE_RADIUS)
            near = near or machine ~= nil
            if near and props.deckBoat(l, actor) and not props.ownsPhysicsAt(l) then
                if handedOutBy(machine, itemOf(actor)) then
                    entry.hide = true
                    props.hideOutput(actor)
                end
                actor.RootComponent:SetSimulatePhysics(false)
                local r = actor:K2_GetActorRotation()
                local okF, floor = pcall(onFloor, actor, l)
                if okF and floor and floor.Z < l.Z then l = floor end
                entry.frozen = { loc = { X = l.X, Y = l.Y, Z = l.Z }, rot = Rot(RotP(r) or 0, r.Yaw or 0, r.Roll or 0) }
                -- Down on the belt at once: held where it was let go the recycler never got it.
                if machine and machine.recycler and not entry.hide then
                    actor:K2_SetActorLocationAndRotation(entry.frozen.loc, entry.frozen.rot, false, {}, true)
                end
            end
        end)
    end
    -- A copy the other player asked for goes first: behind a newly loaded place's
    -- 1200 loose items it was not examined within PENDING_TIMEOUT, counted as this
    -- game's own and was sent back, so the guest's recycler output came twice
    -- (DepotA, bench 2026-12-12).
    if #pendingPeer > 0 then
        local okL, l = pcall(function() return actor:K2_GetActorLocation() end)
        if okL then
            for _, p in ipairs(pendingPeer) do
                local dx, dy, dz = l.X - p.loc.X, l.Y - p.loc.Y, l.Z - p.loc.Z
                if dx * dx + dy * dy + dz * dz < MATCH_RADIUS * MATCH_RADIUS then
                    -- On until claimed it was a frozen block in the way of the boat this
                    -- game drives (bench 2026-12-22: 215 cm/s to a stop in one frame).
                    if p.machineOut then pcall(function() actor:SetActorEnableCollision(false) end) end
                    table.insert(queue, 1, entry)
                    return
                end
            end
        end
    end
    queue[#queue + 1] = entry
end

local function saveId(actor)
    local pc = actor:GetComponentByClass(StaticFindObject(PERSIST_CLASS))
    if not (pc and pc:IsValid()) then return nil end
    local id = pc.PersistentUniqueId
    if not id or id == 0 then return nil end
    return tostring(id), pc
end

local function dist(a, b)
    local dx, dy, dz = a.X - b.X, a.Y - b.Y, a.Z - b.Z
    return math.sqrt(dx * dx + dy * dy + dz * dz)
end

local function f1(v) return string.format("%.1f", v or 0) end

local INV_CLASS = "/Script/Voyage.VoyageBaseInventoryComponent"

-- A dropped stack (a cable roll is one item with the length as its count)
-- keeps its items in the actor's own inventory.
local function inventoryOf(actor)
    local inv = actor:GetComponentByClass(StaticFindObject(INV_CLASS))
    if inv and inv:IsValid() then return inv end
end

-- A single-use module or a loot actor carries no inventory component of its own;
-- indexing nil put an error into the report log on every such drop (0.2.44, host
-- and guest). One piece of junk is one piece.
local function countOf(actor, item)
    local inv = inventoryOf(actor)
    if not inv then return 1 end
    local ok, n = pcall(function() return inv:GetNumItems(item) end)
    return (ok and n and n > 0) and n or 1
end

-- The item's own state (weapon wear and attachments, charge) lies as bytes in
-- its inventory slot. Copies spawned without it were sometimes recycled into
-- materials when picked up (todo 21/11). Sent as hex with the drop.
-- SetSlotData with a byte list from Lua crashed the game (UE4SS 4, even 8
-- bytes; bench 2026-11-22), so the receiver writes into the slot's own array.
local function firstSlot(inv)
    for i = 0, 40 do if inv:IsSlotOccupied(i) then return i end end
end

local function stateOf(actor)
    local inv = inventoryOf(actor)
    local slot = inv and firstSlot(inv)
    if not slot then return "", "" end
    local o = {}
    if not inv:GetSlot(slot, o) then return "", "" end
    local d = (o.OutItemData or o).Data
    local hex = {}
    local raw = d.ItemData
    if type(raw) == "table" then
        for _, v in ipairs(raw) do hex[#hex + 1] = string.format("%02x", type(v) == "number" and v or v:get()) end
    else
        raw:ForEach(function(_, v) hex[#hex + 1] = string.format("%02x", v:get()) end)
    end
    if #hex == 0 then return "", "" end
    return table.concat(hex), tostring(d.Flags)
end

-- The slot's ItemDataMap (a petrol backpack's fuel), boxes.mapEncode.
local function mapOf(actor)
    local inv = inventoryOf(actor)
    if not inv then return "" end
    local out
    inv.Items:ForEach(function(_, v)
        if out then return end
        out = require("boxes").mapEncode(v:get().Data)
    end)
    return out or ""
end

local function applyState(actor, hex, flags, map)
    local n = 0
    inventoryOf(actor).Items:ForEach(function(_, v)
        if n > 0 then return end
        local data = v:get().Data
        if map and map ~= "" then pcall(require("boxes").mapWrite, data, map) end
        local arr = data.ItemData
        local i = 0
        for h in hex:gmatch("%x%x") do
            i = i + 1
            arr[i] = tonumber(h, 16)
        end
        if tonumber(flags) then data.Flags = tonumber(flags) end
        n = arr:GetArrayNum()
    end)
    return n
end

-- Copies without physics waiting for the sender's rest message. One never put
-- down (the message lost, or taken by another item with the same save id)
-- gets its place by the same rules as a rest after WAIT_FOR_REST.
local waiting = {}          -- { path, untilT }
-- The other game's machine output, let fall here one by one (MACHINE_GAP apart).
local machineQueue, lastMachineDrop = {}, -100
local MACHINE_GAP = 0.6

-- Machine output queued to fall stood frozen and unattached in the world while the
-- boat drove on: the hull hit it, pitched 20 degrees and stuck until the output was
-- picked up (user 2026-11-27, Zanek31 2026-11-24). Under way it is fastened instead.
local MOVING_SPEED = 50
local function boatMoving(b)
    if not (b and b:IsValid()) then return false end
    local v = b:GetVelocity()
    return v.X * v.X + v.Y * v.Y > MOVING_SPEED * MOVING_SPEED
end

-- A copy waits at least MACHINE_GAP: let go of in the tick it was made, it lost its physics
-- again (the first of a burst, bench 2026-12-22) and stood frozen until the boat ran into it.
-- Fastened to the hull in that tick it came loose again the same way, with full collision,
-- and stopped the boat at 360 cm/s.
local function releaseMachineOutput()
    local first = machineQueue[1]
    if not first or now() - first.at < MACHINE_GAP then return end
    -- Under way nothing falls, so nothing needs to wait for the one before.
    if now() - lastMachineDrop < MACHINE_GAP and not boatMoving(first.boat) then return end
    local m = table.remove(machineQueue, 1)
    local a = StaticFindObject(m.path)
    local root = a and a:IsValid() and a.RootComponent
    if not (root and root:IsValid()) then return end
    lastMachineDrop = now()
    local b = m.boat
    if b and b:IsValid() then
        a:K2_SetActorLocation(StaticFindObject("/Script/Engine.Default__KismetMathLibrary"):TransformLocation(b:GetTransform(), m.rel), false, {}, true)
        if boatMoving(b) and props.fastenOnBoat(root, b) then
            a:SetActorEnableCollision(true)
            -- The other game shows its copy only once told where this one lies.
            props.sendProp(m.id, root)
            net.send("rest", m.id)
            return
        end
    end
    a:SetActorEnableCollision(true)
    root:SetSimulatePhysics(true)
    root:WakeAllRigidBodies()
    following[#following + 1] = follow({ comp = root, id = m.id, untilT = now() + FOLLOW_SECONDS, still = 0 })
end

-- A pile of materials lies in both games, and either player's fabricator takes from it.
-- Only the whole pile going was sent: with 2 of 5 used, the other game still had all 5.
local piles = {}            -- { actor, item, path, id, n, save = true for one that came with the save }
local PILES_A_TICK = 20
local nextPile = 1

local function isMaterial(item) return item ~= nil and item:GetFName():ToString():find("DA_Material_", 1, true) ~= nil end

local function trackPile(actor, item, id, save)
    if isMaterial(item) then
        piles[#piles + 1] = heap({ actor = actor, item = item, path = pathOf(actor), id = id, n = countOf(actor, item), save = save })
    end
end

-- The pile's name now: a guest that joined again calls it by its save id.
local function pileId(p, actor)
    local _, pc = saveId(actor)
    local ok, id = pcall(props.saveId, pc)
    return ok and id and props.wire(id) or p.id
end

local function pileOf(path)
    for _, p in ipairs(piles) do
        if p.path == path and p.actor then return p end
    end
end

-- Piles that came with the save, or from before the guest joined again, are in both games
-- too. Shown each loose thing by props.freeStuckOnBoat's walk; one near this player is kept
-- once it has held the same number twice, as it may still be loading the first time.
local PILE_NEAR, PILE_APART = 3000, 1000
local pileSeen = {}         -- actor path -> "save id:count"
local function looseSeen(actor)
    local pawn = localPC().Pawn
    if not (pawn and pawn:IsValid()) or dist(actor:K2_GetActorLocation(), pawn:K2_GetActorLocation()) > PILE_NEAR then return end
    local item = itemOf(actor)
    local id = isMaterial(item) and saveId(actor)
    local path = id and pathOf(actor)
    if not id or not inventoryOf(actor) or pileOf(path) then return end
    local seen = id .. ":" .. countOf(actor, item)
    if pileSeen[path] == seen then trackPile(actor, item, props.wire(id), true) end
    pileSeen[path] = seen
end

local function watchPiles()
    for _ = 1, math.min(PILES_A_TICK, #piles) do
        if nextPile > #piles then nextPile = 1 end
        local p = piles[nextPile]
        local actor, item = p.actor, p.item
        local inv = actor and item and inventoryOf(actor)
        if not inv then
            table.remove(piles, nextPile)
        else
            local n = inv:GetNumItems(item)
            if n > 0 and n < p.n then
                local id, l = pileId(p, actor), actor:K2_GetActorLocation()
                net.send("pile", id, p.n - n, pathOf(item), f1(l.X), f1(l.Y), f1(l.Z))
                log("hög %s: %d %s tagna här, %d kvar", id, p.n - n, item:GetFName():ToString(), n)
            end
            if n > 0 then p.n = n end
            nextPile = nextPile + 1
        end
    end
end

-- The pile by that name here. A save id alone is not enough: things an area makes when it
-- first loads get theirs in another order in each game (props.identOf).
local function pileHere(id, path, loc)
    local pc = props.findById(id)
    local actor = pc and pc:IsValid() and pc:GetOwner()
    if not (actor and actor:IsValid()) then return end
    local item = itemOf(actor)
    if not isMaterial(item) or path and pathOf(item) ~= path then return end
    if loc and dist(loc, actor:K2_GetActorLocation()) > PILE_APART then return end
    return actor, item
end

local function takeFromPile(id, taken, path, loc)
    local actor, item = pileHere(id, path, loc)
    local p = actor and pileOf(pathOf(actor))
    for i = 1, actor and 0 or #piles do
        local a = piles[i].actor
        if a and piles[i].id == id and not piles[i].save and pileId(piles[i], a) == id then p, actor, item = piles[i], a, piles[i].item break end
    end
    local inv = actor and item and inventoryOf(actor)
    if not inv then return end
    local have = inv:GetNumItems(item)
    if taken >= have then
        require("persist").destroy(actor)
    else
        inv:RemoveItem(item, taken, -1, true)
        if p then p.n = inv:GetNumItems(item) end
    end
    log("hög %s: den andra tog %d, %d fanns här", id, taken, have)
end

-- Copies of the host's world loot lose the physics given in the tick they are made and stand
-- frozen in the water, in the way of the boat. Given it later they sank 44 m in 3 s, without
-- the buoyancy the host's have (bench 2026-12-22, frusenlos.lua): they stay where they are,
-- to be aimed at and picked up, but the boat passes through.
local worldLate = {}
local function clearWorldLoot()
    for i = #worldLate, 1, -1 do
        local w = worldLate[i]
        if now() - w.at >= MACHINE_GAP then
            table.remove(worldLate, i)
            local a = StaticFindObject(w.path)
            local root = a and a:IsValid() and a.RootComponent
            if root and root:IsValid() then
                local pa = root:GetAttachParent()
                if pa and pa:IsValid() then -- carried or welded meanwhile
                -- One that kept its physics sank to the sea floor beside the host's floating one;
                -- buoyancy given in the tick it is made is lost (bench 2026-12-26).
                elseif root:IsSimulatingPhysics(FName("None")) then props.physicsOn(root)
                else root:SetCollisionEnabled(1) end
            end
        end
    end
end
local WAIT_FOR_REST = FOLLOW_SECONDS + 10

local function putDownOrphans()
    for i = #waiting, 1, -1 do
        local w = waiting[i]
        if now() > w.untilT then
            table.remove(waiting, i)
            local a = StaticFindObject(w.path)
            local root = a and a:IsValid() and a.RootComponent
            if root and root:IsValid() and not root:IsSimulatingPhysics(FName("None")) then
                local pa = root:GetAttachParent()
                if not (pa and pa:IsValid()) then
                    local l = root:K2_GetComponentLocation()
                    if props.onBoat(l) then props.weldOnBoat(root, l)
                    else props.physicsOrWait(root, "släpp " .. w.path:match("[^.]+$")) end
                    log("släpp från andra: %s fick aldrig vila, läggs ner här", w.path:match("[^.]+$"))
                end
            end
        end
    end
end

-- Each game's recycler hands out what it ground (machines.lua), so a thing thrown in
-- must be ground in one game only: the one who threw it. The other's fresh copy is
-- left alone by the recycler until the "gone" message has had time to come. The same
-- goes for a thing both games already had, for as long as the other game moves it: its
-- copy followed into the intake and every crate gave double (user 2026-12-24).
local GUARD_SECONDS, GUARD_RADIUS, INTAKE_WAIT = 10, 600, 1
local BELT_RADIUS = 300     -- cm: still on the belt the copy stays guarded, the machine may be off
local guarded = {}          -- actor path -> until when
M.worldCopies = {}          -- actor path -> true: the guest's copies of the host's ocean loot

local function nearRecycler(loc, radius)
    local m = M.machines and M.machines.nearMachine(loc, radius)
    return m ~= nil and m.recycler == true
end

local function grindGuard(actor, loc)
    if not nearRecycler(loc, GUARD_RADIUS) then return end
    if require("persist").keepWhole(actor) then
        guarded[pathOf(actor)] = now() + GUARD_SECONDS
    end
end

local function guardPeerMoved(actor)
    if not (actor and actor:IsValid() and isDynamic(actor)) then return end
    local path = pathOf(actor)
    if path == M.heldPath then return end
    if guarded[path] then guarded[path] = now() + GUARD_SECONDS return end
    grindGuard(actor, actor:K2_GetActorLocation())
    if guarded[path] then log("kvarnen: %s styrs av den andra, mals inte här", path:match("[^%.]+$")) end
end

local function unguard(path)
    guarded[path] = nil
    local a = StaticFindObject(path)
    if a and a:IsValid() then require("persist").allowRecycle(a) end
end

local function releaseGuarded()
    local comp = props.heldComp()
    local okH, holding = pcall(function()
        local o = comp and comp:IsValid() and comp:GetOwner()
        return o and o:IsValid() and pathOf(o)
    end)
    -- Carried by the guest it is the guest's to throw in.
    if okH and holding then M.worldCopies[holding] = nil end
    M.heldPath = okH and holding or nil
    props.eachPeerMoved(guardPeerMoved)
    for path, untilT in pairs(guarded) do
        if okH and holding == path then
            unguard(path)
        elseif now() > untilT then
            local a = StaticFindObject(path)
            if a and a:IsValid() and nearRecycler(a:K2_GetActorLocation(), BELT_RADIUS) then
                guarded[path] = now() + 1
            else
                unguard(path)
            end
        end
    end
end

-- Returns true when the actor is the copy of a peer drop. keptAt: since when it has waited as
-- this player's own; a drop that came after that is not it.
local function claimForPeer(actor, item, loc, keptAt)
    for i, p in ipairs(pendingPeer) do
        if not (keptAt and p.t > keptAt) and (not item or p.item == pathOf(item)) and dist(loc, p.loc) < MATCH_RADIUS then
            table.remove(pendingPeer, i)
            local id, pc = saveId(actor)
            -- The boat sailed on between spawn and claim: placed where it was, the
            -- copy stood frozen in the world ahead of the hull (user 2026-11-27).
            if p.boat and p.boat:IsValid() then
                p.loc = StaticFindObject("/Script/Engine.Default__KismetMathLibrary"):TransformLocation(p.boat:GetTransform(), p.rel)
            end
            actor:K2_SetActorLocationAndRotation(p.loc, p.rot, false, {}, true)
            if id then props.alias(p.peerId, id, pc) end
            grindGuard(actor, p.loc)
            if p.world then M.worldCopies[pathOf(actor)] = true end
            props.claimedPaths[pathOf(actor)] = true
            unsent[pathOf(actor)] = nil
            -- This game moves the boat: the other froze its drop; this copy
            -- falls and is streamed back until it rests, then welded there.
            -- Ocean trash the host found is never the boat's: floating under the hull
            -- it was welded into it and threw the boat over (2026-11-19).
            local root = actor.RootComponent
            local queued = false
            if p.world then
                pcall(function() root:SetSimulatePhysics(true) end)
                worldLate[#worldLate + 1] = { path = pathOf(actor), at = now() }
            elseif p.machineOut and (p.boat and p.boat:IsValid() and props.ownsBoat(p.boat)
                or props.onBoat(p.loc) and props.ownsPhysicsAt(p.loc)) then
                -- Falls here like this game's own machine output; streamed until it rests.
                -- One at a time: arriving in a burst, five copies at the outlet at once
                -- got physics together and flew apart (2026-11-19).
                pcall(function() root:SetSimulatePhysics(false) end)
                -- No collision until then: the boat drove into the waiting copies and
                -- stopped (user, bench 2026-12-22).
                queued = true
                machineQueue[#machineQueue + 1] = { path = pathOf(actor), id = p.peerId, at = now(), boat = p.boat, rel = p.rel }
            elseif p.frozen and props.onBoat(p.loc) then
                -- The game freezes a drop on a boat and welds it where it lies; spawned
                -- with physics on the boat this game drives, several dropped at one spot
                -- burst apart and rolled the boat (2026-11-19, also 0.2.6). Welded here too.
                props.weldOnBoat(actor.RootComponent, p.loc)
            elseif props.onBoat(p.loc) and props.ownsPhysicsAt(p.loc) then
                pcall(function() root:SetSimulatePhysics(true) end)
                props.watch(p.peerId, root)
            else
                -- The sender streams it and its rest message puts it down (settle):
                -- no physics until then, here or on a boat that only follows.
                pcall(function() root:SetSimulatePhysics(false) end)
                waiting[#waiting + 1] = { path = pathOf(actor), untilT = now() + WAIT_FOR_REST }
            end
            if p.machineOut and not queued then actor:SetActorEnableCollision(true) end
            if p.state ~= "" or p.map ~= "" then
                local okA, n = pcall(applyState, actor, p.state, p.flags, p.map)
                log("släpp från andra: tillstånd %s", okA and (n .. " byte") or tostring(n))
            end
            local have = item and countOf(actor, item) or p.count
            if p.count > have then
                local ok, err = pcall(function() inventoryOf(actor):AddItems({ [item] = p.count - have }, true, true, 0) end)
                if not ok then log("släpp från andra: kunde inte fylla på antal: %s", tostring(err)) end
            end
            log("släpp från andra: %s som %s (id %s = deras %s), antal %d av %d%s", p.item, actor:GetFullName(),
                tostring(id), p.peerId, countOf(actor, item), p.count, p.machineOut and ", maskinutmatning" or "")
            if not p.world then trackPile(actor, item, p.peerId) end
            pcall(props.claimed, p.peerId)
            return true
        end
    end
    return false
end

-- Walking into a new area or a burst of spawns queued hundreds of new items,
-- each examined in full with every machine looked up by path: 50-340 ms
-- stalls several times a minute (2026-11-24). Far items are dropped early
-- when no drop from the other player is due, and the queue has a budget.
local EXAMINE_BUDGET = 0.004
local machineSpots, machineSpotsAt = {}, -100

local function farFromEverything(loc)
    if #pendingPeer > 0 then return false end
    local pawn = localPC().Pawn
    if not (pawn and pawn:IsValid()) then return false end
    if dist(loc, pawn:K2_GetActorLocation()) <= DROP_RADIUS then return false end
    if M.machines then
        if now() - machineSpotsAt > 1 then
            machineSpotsAt = now()
            local ok, spots = pcall(M.machines.positions)
            machineSpots = ok and spots or {}
        end
        for _, m in ipairs(machineSpots) do
            if dist(loc, m) < MACHINE_RADIUS then return false end
        end
    end
    return true
end

-- What the wait for the player's own crafting is not for: the other player's copies and
-- materials (never made by the player's fabricator). With a queue standing still for lack
-- of materials, what the other threw down for it came 3 s late in each game (user 2026-12-22).
local function notCrafted(actor)
    if not (actor and actor:IsValid() and isDynamic(actor)) then return false end
    local item = itemOf(actor)
    if not item then return false end
    if item:GetFName():ToString():find("DA_Material_", 1, true) then return true end
    local loc, path = actor:K2_GetActorLocation(), pathOf(item)
    for _, p in ipairs(pendingPeer) do
        if p.item == path and dist(loc, p.loc) < MATCH_RADIUS then return true end
    end
    return false
end

local function examine(entry)
    if entry.crafted then
        if now() - entry.crafted < CRAFT_WAIT and not notCrafted(entry.actor) then return "retry" end
        entry.crafted = nil
        entry.t = now()
    end
    if props.dropQuietUntil and os.time() < props.dropQuietUntil then return end
    -- The actor itself, not a lookup by name: a name that no longer exists took
    -- about 40 ms to fail, and a world loaded around a far guest (main.lua
    -- PP.streamTick) queues thousands of loose pieces (bench 2026-12-10).
    local actor = entry.actor or native.held(entry.kept)
    if not (actor and actor:IsValid()) then return end
    entry.t = entry.t or now()
    if not (actor and actor:IsValid() and (entry.module or isDynamic(actor))) then return end
    if not entry.frozen and not entry.near and farFromEverything(actor:K2_GetActorLocation()) then return end
    local item = itemOf(actor)
    -- An egg sack spawned for the host's never gets CurrentVisualizeItem, so
    -- it was never linked and the guest removed it as its own (2026-11-17).
    -- Without an item it is matched by place alone.
    if not item then
        if now() - entry.t < 1 then return "retry" end
        if not claimForPeer(actor, nil, actor:K2_GetActorLocation()) then
            log("släpp utan föremål: %s", actor:GetFullName())
            -- Never sent, so nothing answers: fastened here like any frozen drop.
            if entry.frozen then
                props.weldOnBoat(actor.RootComponent, actor:K2_GetActorLocation())
                props.revealOutput(actor, "utan föremål")
            end
        end
        return
    end
    if entry.frozen then
        pcall(function()
            actor.RootComponent:SetSimulatePhysics(false)
            actor:K2_SetActorLocationAndRotation(entry.frozen.loc, entry.frozen.rot, false, {}, true)
        end)
    end
    local loc = actor:K2_GetActorLocation()
    if claimForPeer(actor, item, loc, entry.keptAt) then return end
    if entry.module then
        local okL, loose = pcall(looseModule, actor, entry.frozen ~= nil)
        -- A module put down from the inventory (the big petrol reserve) stands
        -- still like a built one and was seen only by the one who placed it (user
        -- 2026-11-25). Built ones are build.lua's: a blueprint or ghost stood there.
        if not (okL and loose) then
            if actor.bHidden or not M.build then return end
            -- Logged: a module put down from the inventory near a blueprint is taken for a build
            -- and never sent (player report 7/12, placed things sometimes missing for the other).
            if M.build.claimedNear(loc) then log("modul vid ett bygge, tas som bygge och skickas inte härifrån: %s", actor:GetFullName()) return end
            local pawn = localPC().Pawn
            if not (pawn and pawn:IsValid()) or not entry.near and dist(loc, pawn:K2_GetActorLocation()) > PLACED_RADIUS then return end
            entry.placed = true
        end
    end
    for _, p in ipairs(pendingPeer) do
        if dist(loc, p.loc) < MATCH_RADIUS then
            -- Beside this player it is most likely its own, thrown down at the same spot: it
            -- waits until theirs is claimed or given up (PENDING_TIMEOUT). Never sent, the
            -- other player did not see it.
            local pawn = localPC().Pawn
            local own = entry.near or pawn and pawn:IsValid() and dist(loc, pawn:K2_GetActorLocation()) <= DROP_RADIUS
            if not entry.kept then log("okänd aktör vid väntande släpp, %s: %s (%s)", own and "väntar" or "skickas inte", actor:GetFullName(), pathOf(item)) end
            if not own then return end
            entry.kept, entry.actor = entry.kept or native.hold(actor), nil
            -- Still its own when the player has walked away from it meanwhile.
            entry.keptAt, entry.near = entry.keptAt or now(), true
            return "retry"
        end
    end
    local pawn = localPC().Pawn
    if not (pawn and pawn:IsValid()) then return end
    local d = dist(loc, pawn:K2_GetActorLocation())
    -- Machines: only the game that runs the job hands anything out
    -- (machines.lua), and its output is sent wherever that player is.
    local machine = M.machines and M.machines.nearMachine(loc, MACHINE_RADIUS)
    local mine = handedOutBy(machine, item)
    -- Thrown in, the recycler takes it within a second; sent before that it was ground in
    -- both games, or fastened to the boat out of the recycler's reach (GitHub #23).
    if machine and machine.recycler and not mine and now() - entry.t < INTAKE_WAIT then
        entry.near = entry.near or d <= DROP_RADIUS
        return "retry"
    end
    -- Rolled out of reach during that wait it is still what this player dropped.
    if d > DROP_RADIUS and not mine and not entry.near then
        if machine then log("släpp vid %s, %.0f cm från mig: inte min maskins, skickas inte: %s", machine.actor:match("[^%.]+$"), d, item:GetFName():ToString()) end
        return
    end
    local id, ownPc = saveId(actor)
    if not id then
        -- The save id may be assigned a moment after BeginPlay.
        if now() - entry.t < 2 then return "retry" end
        log("släpp utan save-id: %s", actor:GetFullName())
        return
    end
    local r = actor:K2_GetActorRotation()
    -- On a boat also its place on the boat: the receiver's boat lies elsewhere (the
    -- follower shows it 0.12 s late), and spawned at the world spot the piece came
    -- inside the hull and the push threw the boat over (2026-11-19, also 0.2.6).
    local bkey, rel = "", nil
    local b = props.deckBoat(loc, actor)
    if b then
        bkey = require("boat").keyOf(b)
        rel = StaticFindObject("/Script/Engine.Default__KismetMathLibrary"):InverseTransformLocation(b:GetTransform(), loc)
    end
    -- "m": frozen output of this game's machine. The game that moves the boat lets
    -- its copy fall and streams it back (claimForPeer); welded at the outlet in both
    -- games, grinder output hung in the air there (2026-11-19).
    local kind = entry.frozen and (mine and "m" or "f") or ""
    props.sentDrops[id] = true
    unsent[pathOf(actor)] = nil
    pcall(props.registerOwn, id, ownPc)
    local rawId = id
    id = props.wire(id)
    local okS, hex, flags = pcall(stateOf, actor)
    if not okS then log("släpp: kunde inte läsa föremålets tillstånd: %s", tostring(hex)) hex, flags = "", "" end
    local okM, map = pcall(mapOf, actor)
    map = okM and map or ""
    net.send("drop", id, pathOf(item), f1(loc.X), f1(loc.Y), f1(loc.Z), f1(RotP(r)), f1(r.Yaw), f1(r.Roll), countOf(actor, item),
        kind, bkey, rel and f1(rel.X) or "", rel and f1(rel.Y) or "", rel and f1(rel.Z) or "", hex, flags, map)
    -- A frozen drop is not streamed: the host's copy lands and the guest's follows.
    -- On a boat this game moves, it is watched like a let-go crate: streamed
    -- until it rests or the game welds it.
    -- A machine's output is not welded: welded into the hull at the outlet,
    -- still moving, the boat leaned until the piece was gone (2026-11-18).
    if entry.frozen then
        -- The game welds a frozen drop into the hull, which fails on the boat this
        -- game only follows (its physics off): the piece hung in the air as the boat
        -- moved on (2026-11-19). Fastened to the hull by the mod instead.
        if b and not props.ownsPhysicsAt(loc) then props.weldOnBoat(actor.RootComponent, loc) end
        if entry.hide and kind == "m" then
            pcall(function() actor:SetActorEnableCollision(false) end)
        elseif entry.hide then
            props.revealOutput(actor, "inte maskinens")
        end
    elseif b and props.ownsPhysicsAt(loc) and not machine then
        -- As our own: what the game leaves loose is not welded by us either. A heap in
        -- the hold, welded piece by piece, rolled the boat on its side (0.2.83).
        props.watch(id, actor.RootComponent, true)
    else
        following[#following + 1] = follow({ comp = actor.RootComponent, id = id, untilT = now() + FOLLOW_SECONDS, still = 0 })
    end
    trackPile(actor, item, id)
    log("släppte %s (id %s = %s, %.0f cm från mig, antal %d%s)", pathOf(item), rawId, id, d, countOf(actor, item), entry.frozen and ", fryst på båten" or "")
end

-- A thing by this player that was never sent (ocean.lua): what a crate or an egg sack
-- leaves over 5 m away beside a machine is taken for the machine's and refused above.
function M.sendLate(actor, id)
    examine({ actor = actor, near = true, t = now() - 60 })
    return props.sentDrops[id] == true
end

function M.init(netModule, logFn, localPCFn, nowFn, propsModule)
    net, log, localPC, now, props = netModule, logFn, localPCFn, nowFn, propsModule
    props.theirsHook = guardPeerMoved
    props.looseSeen = looseSeen
    props.oursHook = function(actor)
        local path = pathOf(actor)
        if guarded[path] then unguard(path) end
    end
end

-- Registered only once the world has settled: during loading BeginPlay runs
-- for thousands of actors, and entering Lua that often has crashed UE4SS.
local hooked = false

-- A short E on a loose weapon broke it into materials (SpawnDestroyedActor,
-- then RecycleItems) in MP, for copies and for the guest's own drops alike,
-- while singleplayer picks it up; the cause was not found (2026-11-22). The
-- hook picks the weapon up first, so the breaking finds an empty actor.
local DESTROY_FN = "/Script/Voyage.VoyageDestructibleObjectComponent:SpawnDestroyedActor"
local PICKUP_RADIUS = 400

-- Once the breaking has begun CollectActor says no (the other player's drop,
-- 2026-11-23). The item is moved by hand instead, item state and all, and
-- the emptied actor leaves nothing to recycle.
local function moveToPlayer(actor, item, pawn)
    local name = item:GetFName():ToString()
    local hex, flags = stateOf(actor)
    local src = inventoryOf(actor)
    if not src then log("skrotning av %s: aktören har inget inventarie", name) return false end
    local n = countOf(actor, item)
    for _, owner in ipairs({ pawn, localPC() }) do
        for _, e in ipairs(owner:K2_GetComponentsByClass(StaticFindObject(INV_CLASS)) or {}) do
            local inv = e
            pcall(function() inv = e:get() end)
            local before = inv:GetNumItems(item)
            inv:AddItems({ [item] = n }, true, true, 0)
            local got = inv:GetNumItems(item) - before
            if got > 0 then
                src:RemoveItem(item, got, -1, true)
                local applied = 0
                if hex ~= "" then
                    inv.Items:ForEach(function(_, v)
                        if applied > 0 then return end
                        pcall(function()
                            local s = v:get()
                            if s.AssetName:ToString() ~= name or s.Data.ItemData:GetArrayNum() > 0 then return end
                            local i = 0
                            for h in hex:gmatch("%x%x") do i = i + 1 s.Data.ItemData[i] = tonumber(h, 16) end
                            if tonumber(flags) then s.Data.Flags = tonumber(flags) end
                            applied = i
                        end)
                    end)
                end
                log("%s x%d flyttat till %s i stället för att skrotas, tillstånd %d byte", name, got, inv:GetFName():ToString(), applied)
                return true
            end
        end
    end
    log("%s: fick inte plats", name)
    return false
end

-- Copies the mod fastens to the boat (at a machine's outlet, props.settle) were
-- broken the same way: the guest's E turned the host's backpack battery, parts and
-- materials into scrap (player reports 29/11). World loot and rubbish is meant to
-- be scrapped with E and is left alone.
local SCRAP_OK = { "DA_ItemLoot_", "DA_Trash_", "DA_Prop_", "_Scraps" }

local function scrapOk(name)
    for _, p in ipairs(SCRAP_OK) do if name:find(p, 1, true) then return true end end
    return false
end

local function pickUpInstead(ctx)
    local actor = ctx:get():GetOwner()
    if not (actor and actor:IsValid() and isDynamic(actor)) then return end
    local item = itemOf(actor)
    local name = item and item:GetFName():ToString() or "?"
    log("skrotas: %s (%s)", actor:GetFName():ToString(), name)
    if not item then return end
    local id = saveId(actor)
    if nearRecycler(actor:K2_GetActorLocation(), 400) then
        props.groundAt = now()
        if unsent[pathOf(actor)] or (id and props.sentDrops[id]) then
            M.machines.fedHere(M.machines.nearMachine(actor:K2_GetActorLocation(), 400))
        end
    end
    if unsent[pathOf(actor)] then
        if id then props.suppressGone(id) end
        unsent[pathOf(actor)] = nil
    end
    -- Ocean loot that drifts into the recycler in both games is the host's.
    if M.worldCopies[pathOf(actor)] and not props.isHost and nearRecycler(actor:K2_GetActorLocation(), 400) then
        local inv = inventoryOf(actor)
        if inv then inv:ClearItems(true) end
        log("kvarnen: %s är värdens havsskräp, mals där", name)
        return
    end
    local weapon = name:find("DA_Weapon_", 1, true) ~= nil
    -- Loose copies were broken too (the host's crafted parts arrived loose at
    -- the guest, 2026-11-30), so only rubbish and loot are left to the game.
    if not weapon and scrapOk(name) then return end
    local pawn = localPC().Pawn
    if not (pawn and pawn:IsValid()) or dist(pawn:K2_GetActorLocation(), actor:K2_GetActorLocation()) > PICKUP_RADIUS then return end
    if weapon then
        local ok = pawn:CollectActor(actor)
        log("vapen %s: E skulle skrota det, plockat upp i stället: %s", name, tostring(ok))
        if ok then return end
    end
    if not moveToPlayer(actor, item, pawn) and not weapon then
        log("%s: E skulle skrota det, plockat upp i stället: %s", name, tostring(pawn:CollectActor(actor)))
    end
end

local function arm()
    if hooked then return end
    hooked = true
    local ok, err = pcall(RegisterBeginPlayPostHook, function(ctx) pcall(onBeginPlay, ctx) end)
    armed = ok
    log("släppsynk: %s", ok and "ok" or tostring(err))
    local okW, errW = pcall(RegisterHook, DESTROY_FN, function(ctx)
        local okP, errP = pcall(pickUpInstead, ctx)
        if not okP then log("vapenupplockning: %s", tostring(errP)) end
    end)
    log("vapen på E: %s", okW and "ok" or tostring(errW))
end

function M.tick()
    worldSince = worldSince or now()
    if now() - worldSince < ARM_AFTER then return end
    arm()
    if not loaded and not held then loaded, queue = true, {} end
    noteCrafting()
    local q = queue
    queue = {}
    local c0 = os.clock()
    for i, entry in ipairs(q) do
        if os.clock() - c0 > EXAMINE_BUDGET then
            for j = i, #q do queue[#queue + 1] = q[j] end
            break
        end
        local ok, res = pcall(examine, entry)
        if not ok then log("släpp-fel: %s", tostring(res))
        elseif res == "retry" then queue[#queue + 1] = entry end
    end
    for i = #following, 1, -1 do
        local f = following[i]
        local comp = f.comp
        if not comp then
            table.remove(following, i)
        else
            -- Relative to the boat with its key: in world coordinates the
            -- copy got physics back on a following boat and bounced.
            props.sendProp(f.id, comp)
            local l = comp:K2_GetComponentLocation()
            if f.last and dist(l, f.last) < REST_MOVE then f.still = f.still + 1 else f.still = 0 end
            f.last = { X = l.X, Y = l.Y, Z = l.Z }
            -- Followed until it rests (it was 3 s, and an item still rolling
            -- then ended elsewhere in the other game); the rest message makes
            -- the copy stay exactly there.
            if f.still >= REST_TICKS or now() > f.untilT then
                table.remove(following, i)
                net.send("rest", f.id)
            end
        end
    end
    local okM, errM = pcall(releaseMachineOutput)
    if not okM then log("släpp-fel (maskin): %s", tostring(errM)) end
    local okGr, errGr = pcall(releaseGuarded)
    if not okGr then log("släpp-fel (kvarnspärr): %s", tostring(errGr)) end
    local okP, errP = pcall(watchPiles)
    if not okP then log("släpp-fel (hög): %s", tostring(errP)) end
    local okW, errW = pcall(clearWorldLoot)
    if not okW then log("släpp-fel (värld): %s", tostring(errW)) end
    local okO, errO = pcall(putDownOrphans)
    if not okO then log("släpp-fel (väntande): %s", tostring(errO)) end
    for i = #pendingPeer, 1, -1 do
        if now() - pendingPeer[i].t > PENDING_TIMEOUT then
            log("släpp från andra kom aldrig fram: %s (deras id %s)", pendingPeer[i].item, pendingPeer[i].peerId)
            table.remove(pendingPeer, i)
        end
    end
end

local function findItem(path)
    local item = StaticFindObject(path)
    if item and item:IsValid() then return item end
    local ok, loaded = pcall(LoadAsset, path)
    if ok and loaded and loaded:IsValid() then return loaded end
end

local function spawnForPeer(msg)
    local peerId, path = msg[3], msg[4]
    local loc = { X = tonumber(msg[5]), Y = tonumber(msg[6]), Z = tonumber(msg[7]) }
    local b = msg[13] and msg[13] ~= "" and require("boat").find(msg[13])
    local rel
    if b and tonumber(msg[16]) then
        rel = { X = tonumber(msg[14]), Y = tonumber(msg[15]), Z = tonumber(msg[16]) + ((msg[12] == "f" or msg[12] == "m") and 0 or DROP_LIFT) }
        loc = StaticFindObject("/Script/Engine.Default__KismetMathLibrary"):TransformLocation(b:GetTransform(), rel)
    else
        b = nil
    end
    local rot = Rot(tonumber(msg[8]), tonumber(msg[9]), tonumber(msg[10]))
    local item = findItem(path)
    if not item then log("släpp från andra: hittar inte föremålet %s", path) return end
    pendingPeer[#pendingPeer + 1] = { peerId = peerId, item = path, loc = loc, rel = rel, boat = b, rot = rot, t = now(), count = tonumber(msg[11]) or 1, world = msg[12] == "w", frozen = msg[12] == "f" or msg[12] == "m", machineOut = msg[12] == "m", state = msg[17] or "", flags = msg[18] or "", map = msg[19] or "" }
    local transform = {
        Translation = loc,
        Rotation = { X = 0, Y = 0, Z = 0, W = 1 },
        Scale3D = { X = 1, Y = 1, Z = 1 },
    }
    local items = {}
    items[item] = 1
    local ok, err = pcall(function()
        -- Without physics until claimForPeer decides: spawned with it inside the
        -- grinder (the drop often arrives seconds late), copies were shot out, bounced
        -- about and hit the hull until the boat rolled over (2026-11-19).
        StaticFindObject(UTILS):SpawnActorsForItems(localPC():GetWorld(), transform, items,
            { bSimulatePhysics = false, bAwake = true }, 0)
    end)
    log("släpp från andra: SpawnActorsForItems(%s) -> %s", path, ok and "ok" or tostring(err))
end

function M.handle(msg)
    if msg[1] == "pile" then
        local x, y, z = tonumber(msg[6]), tonumber(msg[7]), tonumber(msg[8])
        takeFromPile(msg[3], tonumber(msg[4]) or 0, msg[5], x and y and z and { X = x, Y = y, Z = z })
        return true
    end
    if msg[1] ~= "drop" then return false end
    if require("ocean").takeOver(msg) then return true end
    spawnForPeer(msg)
    return true
end

-- A new world in the same game run; the hooks stay registered.
function M.reset()
    loaded, held = false, false
    worldSince, lastCrafting, lastMachineDrop = nil, -100, -100
    queue, pendingPeer, following, waiting, machineQueue, worldLate = {}, {}, {}, {}, {}, {}
    piles, nextPile, pileSeen = {}, 1, {}
    guarded, M.worldCopies, unsent = {}, {}, {}
end

return M
