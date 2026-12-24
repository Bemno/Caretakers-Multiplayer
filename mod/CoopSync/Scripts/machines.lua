-- Machines on the boat and in the world (not the player's own fabricator).
--
-- Every machine hands out in each game what that game's own copy made; the output
-- reaches the other as a drop (drops.lua sends drops next to a machine it runs
-- whatever the distance).
--
-- Fabricators: whoever queues crafts and pays, in their own game only. The queue was
-- mirrored to the other until 0.2.90, but the game takes the material when each piece
-- starts, not when it is queued: the copy spent the other player's material on pieces
-- that were thrown away, stopped where that ran out, and went on with the rest of the
-- queue as soon as the player came by with more (bench 2026-12-24: 8 iron and 8 plastic
-- gone). Neither SetPaused (kept in the save) nor the component tick (off anyway) holds
-- a copy, so the other game only shows the printing (fabshow). A queue that came with
-- the host's world is taken out of the guest's copy.
--
-- Recyclers: each game hands out what its own copy ground. One owner for the
-- whole machine lost material: the guest fed it, the host stood closer and took
-- it over, and the guest's output was emptied (GitHub #23, 10 scraps gave 4).
-- That a thing is ground in one game only is settled at the intake (drops.lua
-- grindGuard). recin only decides whose rollers show. Contents are not sent: both
-- games sent the whole input on every start and added what came, so it doubled
-- each round, to billions of scraps and fabric pouring out (2026-11-16). A
-- recycler working with no player near (its intake took something floating
-- by) belongs to the host's world; the guest's copy empties its intake.
local M = {}

local native = require("native")

local FAB_CLASS = "/Script/Voyage.VoyageFabricatorComponent"
local INV_CLASS = "/Script/Voyage.VoyageBaseInventoryComponent"
local PAWN_CLASS = "/Script/Engine.Pawn"
local SCAN_EVERY = 3
local RECYCLER = "/Game/Blueprints/Modules/Utility/BP_Module_MasterRecycler.BP_Module_MasterRecycler_C"
local NEAR_RECYCLER = 800

local net, log, localPC, now, props, boxes, isHost
local hooked = false
local machinePaths, lastScan = {}, -100
local jobOwner = {}         -- machine actor path -> "me" | "peer"
local PEER_CLAIM_FRESH, CLAIM_RESEND = 10, 4
local peerDist, claimSent = {}, {}   -- recycler path -> { at, d } / last recin sent
local HANDED_FRESH, STARTED_NEAR = 5, 2
local handedOut, nearAt = {}, {}     -- recycler path -> last output here / last round of a job begun near me

local function pathOf(obj)
    return obj:GetFullName():match("%S+%s+(%S+)")
end

local function isRecycler(actor)
    return actor:GetClass():GetFName():ToString():find("Recycler", 1, true) ~= nil
end

local function setOwner(actor, who)
    if not (actor and actor:IsValid()) then return end
    local p = pathOf(actor)
    if jobOwner[p] ~= who then
        log("maskiner: %s körs nu hos %s", actor:GetFName():ToString(), who == "me" and "mig" or "den andra")
    end
    jobOwner[p] = who
end

-- Blueprints are build.lua's: as machines the copy's queue was sent back and
-- the placer's queue went 1 -> 2 (petrol generator, 2026-11-20).
local function isMachine(owner)
    return owner and owner:IsValid() and not owner:IsA(StaticFindObject(PAWN_CLASS))
        and not owner:GetClass():GetFName():ToString():find("Location_Fabricator", 1, true)
end

local function fabOf(id)
    local pc = props.findById(id)
    if not (pc and pc:IsValid()) then return nil end
    local owner = pc:GetOwner()
    local fab = owner and owner:IsValid() and owner:GetComponentByClass(StaticFindObject(FAB_CLASS))
    if fab and fab:IsValid() then return fab, owner end
end

-- Every inventory the fabricator may take from or refund to: the player's own
-- and the ones it sees nearby (boxes, vaults).
local function inventoriesFor(fab)
    local list, seen = {}, {}
    local function add(inv)
        if not (inv and inv:IsValid()) then return end
        local a = inv:GetAddress()
        if seen[a] then return end
        seen[a] = true
        list[#list + 1] = inv
    end
    local pawn = localPC().Pawn
    for _, c in ipairs(pawn:K2_GetComponentsByClass(StaticFindObject(INV_CLASS)) or {}) do
        local okG, inv = pcall(function() return c:get() end)
        add((okG and inv) or c)
    end
    local function addEntry(e)
        if not e then return end
        local okG, inv = pcall(function() return e:get() end)
        inv = (okG and inv) or e
        local okW, inner = pcall(function() return inv:Get() end)
        add((okW and inner) or inv)
    end
    local complete = true
    for _, field in ipairs({ "CurrentInventories", "CurrentVaults" }) do
        -- One stale entry in one of these arrays threw "[push_weakobjectproperty]
        -- Error:" and ForEach stopped right there (2026-12-06, both games). Every
        -- inventory behind it was missing from the snapshot below. Read the array element by element as
        -- well; add() drops duplicates by address, so nothing is counted twice.
        local okF = pcall(function() fab[field]:ForEach(function(_, e) addEntry(e) end) end)
        if not okF then complete = false end
        local n = 0
        pcall(function() n = fab[field]:GetArrayNum() end)
        for i = 1, n do
            local okE, e = pcall(function() return fab[field][i] end)
            if okE then addEntry(e) end
        end
    end
    if not complete then
        log("maskiner: en post i tillverkarens inventarielista gick inte att läsa, %d inventarier hittade", #list)
    end
    return list
end

local function snapshot(list)
    local s = {}
    for i, inv in ipairs(list) do s[i] = boxes.counts(inv) end
    return s
end

local function restore(list, before)
    local moved = 0
    for i, inv in ipairs(list) do
        if inv:IsValid() then
            local d, any = boxes.diff(boxes.counts(inv), before[i])
            if any then
                boxes.apply(inv, d)
                for _, n in pairs(d) do moved = moved + math.abs(n) end
            end
        end
    end
    return moved
end

-- The queue saved in the host's world, in the guest's copy: the host's game crafts it.
local function dropLoadedQueue(fab, owner)
    local list = inventoriesFor(fab)
    local before = snapshot(list)
    local n = fab:GetQueueLength()
    if fab:IsFabricating() then fab:CancelCurrentItem() end
    fab:RemoveAllFromQueue()
    restore(list, before)
    local out = owner.OutputInventoryNew
    if out and out:IsValid() then out:ClearItems(true) end
    log("maskiner: värdens kö i %s tas bort här (%d -> %d)", owner:GetFName():ToString(), n, fab:GetQueueLength())
end

local hookedNames, lastArm = {}, -100

local function arm()
    if hooked or now() - lastArm < 10 then return end
    lastArm = now()
    local hooks = {
        { "QueueItem", function(ctx, item, count)
            local owner = ctx:get():GetOwner()
            if not isMachine(owner) then return end
            M.queued[pathOf(owner)] = true
            handedOut[pathOf(owner)] = now()
            local it = item:get()
            log("maskiner: köade %s x%d", it:GetFName():ToString(), count:get())
            require("props").queuedCraft(it:GetFName():ToString())
        end },
    }
    hooks[#hooks + 1] = { RECYCLER .. ":RecycleFromInventory", function(ctx, inventory)
        local inv = inventory:get()
        local owner = ctx:get()
        local id = boxes.idOfActor(owner)
        if not (id and inv and inv:IsValid()) then return end
        local dist = math.huge
        pcall(function()
            local p, l = localPC().Pawn:K2_GetActorLocation(), owner:K2_GetActorLocation()
            dist = math.sqrt((p.X - l.X) ^ 2 + (p.Y - l.Y) ^ 2 + (p.Z - l.Z) ^ 2)
        end)
        local path = pathOf(owner)
        if dist < NEAR_RECYCLER then
            nearAt[path], handedOut[path] = now(), now()
            -- Both players near: each game's copy runs the hook every round, and
            -- the claim went back and forth twice a second (2026-12-20). The one standing closer keeps it.
            local pd = peerDist[path]
            if jobOwner[path] == "peer" and pd and now() - pd.at < PEER_CLAIM_FRESH
                and (pd.d < dist or (pd.d == dist and not isHost)) then
                return
            end
            if jobOwner[path] ~= "me" or now() - (claimSent[path] or -100) >= CLAIM_RESEND then
                if jobOwner[path] ~= "me" then log("maskiner: kvarnen %s startad intill mig, körs här", id) end
                net.send("recin", props.wire(id), string.format("%.0f", dist))
                claimSent[path] = now()
            end
            setOwner(owner, "me")
        elseif not isHost then
            -- A job begun beside me, or with what I threw in, is ground to the end.
            if now() - (nearAt[path] or -100) < STARTED_NEAR then
                nearAt[path], handedOut[path] = now(), now()
                return
            end
            inv:ClearItems(true)
        else
            handedOut[path] = now()
        end
    end }
    local left = 0
    for _, h in ipairs(hooks) do
        local fn = h[2]
        local target = h[1]:find(":", 1, true) and h[1] or (FAB_CLASS .. ":" .. h[1])
        if not hookedNames[target] then
            -- A blueprint function can only be hooked once its class is loaded.
            local ok, err = pcall(RegisterHook, target, function(...)
                local okH, errH = pcall(fn, ...)
                if not okH then log("maskiner: krok %s: %s", target:match("[^:]+$"), tostring(errH)) end
            end)
            if ok then hookedNames[target] = true else left = left + 1 end
            log("maskiner: krok %s %s", target:match("[^%.]+$"), ok and "ok" or tostring(err))
        end
    end
    hooked = left == 0
end

-- Machines that hand out items: fabricators (not the player's) and recyclers.
local machines = {}         -- { actor = path, out = output inventory path, fab = fabricator path }

local function scan()
    lastScan = now()
    machines, machinePaths = {}, {}
    local ok, comps = pcall(native.all, "VoyageFabricatorComponent", 0x10)
    for _, c in ipairs((ok and comps) or {}) do
        pcall(function()
            local owner = c:GetOwner()
            if isMachine(owner) then
                local out = owner.OutputInventoryNew
                local m = { actor = pathOf(owner), fab = pathOf(c) }
                if out and out:IsValid() then m.out = pathOf(out) machinePaths[#machinePaths + 1] = m.out end
                machines[#machines + 1] = m
            end
        end)
    end
    for _, a in ipairs(boxes.modulesNamed("Recycler")) do
        pcall(function()
            local out = a.OutputInventoryNew
            local m = { actor = pathOf(a), recycler = true }
            if out and out:IsValid() then m.out = pathOf(out) machinePaths[#machinePaths + 1] = m.out end
            machines[#machines + 1] = m
        end)
    end
end

-- Whether what appears at this machine now is this game's own output.
function M.runsJob(m) return now() - (handedOut[m.actor] or -100) < HANDED_FRESH end

-- Where the machines stand, for a quick distance check of many items at once.
function M.positions()
    if now() - lastScan >= SCAN_EVERY then scan() end
    local out = {}
    for _, m in ipairs(machines) do
        local a = StaticFindObject(m.actor)
        if a and a:IsValid() then out[#out + 1] = a:K2_GetActorLocation() end
    end
    return out
end

-- Something this player threw in is being ground: the job is ours however far off we stand.
function M.fedHere(m) nearAt[m.actor] = now() end

-- The machine nearest to a location, within radius.
function M.nearMachine(loc, radius)
    if now() - lastScan >= SCAN_EVERY then scan() end
    -- The nearest: the first within reach could be the machine beside it.
    local best, bestD = nil, radius * radius
    for _, m in ipairs(machines) do
        local a = StaticFindObject(m.actor)
        if a and a:IsValid() then
            local l = a:K2_GetActorLocation()
            local dx, dy, dz = l.X - loc.X, l.Y - loc.Y, l.Z - loc.Z
            local d = dx * dx + dy * dy + dz * dz
            if d < bestD then best, bestD = m, d end
        end
    end
    return best
end

-- Fabricators: notes that this game's copy is at work, and tells the other game what is
-- being printed, for how long, and when it stops.
local function watchFabricator(m)
    local fab, owner = StaticFindObject(m.fab), StaticFindObject(m.actor)
    if not (fab and fab:IsValid() and owner and owner:IsValid()) then return end
    local queue = fab:GetQueueLength()
    if queue > 0 and not isHost and not M.queued[m.actor] then dropLoadedQueue(fab, owner) return end
    M.queued[m.actor] = true
    if queue == 0 and not M.printing[m.actor] then return end
    local printing = queue > 0 and fab:IsFabricating()
    if printing then handedOut[m.actor] = now() end
    local job = printing and fab.CurrentFabricationId or nil
    if job == M.printing[m.actor] then return end
    local item, secs = "", 0
    if printing then
        if not (owner.FabItem and owner.FabItem:IsValid()) then return end
        item, secs = pathOf(owner.FabItem), fab.ProgressTimerRemaining
    end
    M.printing[m.actor] = job
    net.send("fabshow", props.wire(boxes.idOfActor(owner)), item, string.format("%.1f", secs))
end

-- Guest, while the world settles: the copy got through 4 pieces of the host's queue in
-- those 15 s, and the guest had them twice (bench 2026-12-24).
function M.beforeSettle()
    if now() - lastScan < 0.5 then return end
    local pawn = localPC().Pawn
    if not (pawn and pawn:IsValid()) then return end
    scan()
    for _, m in ipairs(machines) do
        if m.fab then
            local ok, err = pcall(function()
                local fab, owner = StaticFindObject(m.fab), StaticFindObject(m.actor)
                if not M.queued[m.actor] and fab:GetQueueLength() > 0 then dropLoadedQueue(fab, owner) end
            end)
            if not ok then log("maskiner: tillverkaren %s: %s", m.actor:match("[^%.]+$"), tostring(err)) end
        end
    end
end

local function watchOutputs()
    if now() - lastScan >= SCAN_EVERY then scan() end
    for _, m in ipairs(machines) do
        local out = m.out and StaticFindObject(m.out)
        if out and out:IsValid() and out:GetTotalNumItems() > 0 then handedOut[m.actor] = now() end
        if m.fab then
            local ok, err = pcall(watchFabricator, m)
            if not ok then log("maskiner: tillverkaren %s: %s", m.actor:match("[^%.]+$"), tostring(err)) end
        end
    end
end

-- The other player's print, on this game's copy: only the look.
local function showPrint(id, path, secs)
    local fab, owner = fabOf(id)
    if not fab or fab:IsFabricating() then return end
    local at = pathOf(owner)
    if path == "" then
        if M.shown[at] then M.shown[at] = nil owner:StopFabVisualization() end
        return
    end
    local item = boxes.loadItem(path)
    if not item then return end
    owner:StartFabVisualization(item)
    M.shown[at] = { t = now(), secs = math.max(secs, 0.1) }
end

-- The other player started this recycler: its output comes from their game.
local function recyclerTaken(id, dist)
    local pc = props.findById(id)
    local owner = pc and pc:IsValid() and pc:GetOwner()
    if not (owner and owner:IsValid()) then log("maskiner: kvarnen %s finns inte här", tostring(id)) return end
    local d = tonumber(dist)
    if d then peerDist[pathOf(owner)] = { at = now(), d = d } end
    setOwner(owner, "peer")
end

function M.init(netModule, logFn, localPCFn, nowFn, propsModule, boxesModule, host)
    net, log, localPC, now, props, boxes, isHost = netModule, logFn, localPCFn, nowFn, propsModule, boxesModule, host
end

-- Host: the guest gets the world and starts over, running no machine.
function M.peerJoined()
    for path, who in pairs(jobOwner) do if who == "peer" then jobOwner[path] = nil end end
    peerDist, M.printing = {}, {}
end

-- queued: fabricators whose queue is this game's; printing: the piece last told of;
-- shown: the other player's print on this copy.
function M.reset() M.spin, M.spinSent, M.belt, M.queued, M.printing, M.shown = {}, {}, {}, {}, {}, {} machinePaths, machines, lastScan, jobOwner, peerDist, claimSent, handedOut, nearAt = {}, {}, -100, {}, {}, {}, {}, {} end
M.queued, M.printing, M.shown = {}, {}, {}

-- The recycler's rollers turned only for the player running it (user 2026-11-21): its speed
-- is sent, and the other game turns its own by it. IsMoving stays false while it grinds, and
-- CurrentSpeed stops at 0.1: the belt's place tells whether it turns (bench 2026-12-22).
M.spin, M.spinSent, M.spinAt, M.belt = {}, {}, -100, {}
local function sendSpin()
    if now() - M.spinAt < 0.25 then return end
    M.spinAt = now()
    for _, m in ipairs(machines) do
        if m.recycler and jobOwner[m.actor] == "me" then
            local a = StaticFindObject(m.actor)
            if a and a:IsValid() then
                local at = a.CurrentBeltLocation
                local v = M.belt[m.actor] and at ~= M.belt[m.actor] and a.CurrentSpeed or 0
                M.belt[m.actor] = at
                if math.abs(v - (M.spinSent[m.actor] or 0)) > 0.02 or (v == 0) ~= ((M.spinSent[m.actor] or 0) == 0) then
                    M.spinSent[m.actor] = v
                    net.send("recspin", props.wire(boxes.idOfActor(a)), string.format("%.2f", v))
                end
            end
        end
    end
end

function M.frame()
    local t = now()
    local dt = math.min(t - (M.spunAt or t), 0.1)
    M.spunAt = t
    for path, s in pairs(M.shown) do
        local a = StaticFindObject(path)
        local done = (t - s.t) / s.secs
        if not (a and a:IsValid()) then M.shown[path] = nil
        elseif t - s.t > s.secs + 3 then M.shown[path] = nil a:StopFabVisualization()
        else a:UpdateProgress(math.min(done, 1)) end
    end
    for path, s in pairs(M.spin) do
        local a = StaticFindObject(path)
        if not (a and a:IsValid()) or (s.v == 0 and t - s.at > 3) or jobOwner[path] == "me" then M.spin[path] = nil
        else pcall(function()
            if s.v > 0 then a.CurrentSpeed = s.v end
            a:SetSpeed(s.v, dt)
        end) end
    end
end

function M.tick()
    arm()
    watchOutputs()
    pcall(sendSpin)
end

function M.handle(msg)
    local kind = msg[1]
    if kind == "recin" then
        recyclerTaken(msg[3], msg[4])
        return true
    end
    if kind == "recspin" then
        local pc = props.findById(msg[3])
        local a = pc and pc:IsValid() and pc:GetOwner()
        if a and a:IsValid() then M.spin[pathOf(a)] = { v = tonumber(msg[4]) or 0, at = now() } end
        return true
    end
    if kind == "fabshow" then
        showPrint(msg[3], msg[4], tonumber(msg[5]) or 0)
        return true
    end
    return false
end

return M
