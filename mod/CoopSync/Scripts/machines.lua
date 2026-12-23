-- Machines on the boat and in the world (not the player's own fabricator).
--
-- Whoever starts a job runs it (the one who handles owns, arkiv.md pattern 4):
-- the machine in their game hands out the result, the other game mirrors the
-- job for the look and empties its output just before its DropItem (a
-- pre-hook) and in the tick. The owner's output reaches the other as a drop
-- (drops.lua sends drops next to a machine it runs whatever the distance).
-- A machine nobody has used yet belongs to the host.
--
-- Fabricators: whoever queues pays for it in their own game; the queue is
-- mirrored to the other (fabq), whose game takes the materials at queue time,
-- so the mirror puts back exactly what was taken (and lends what was missing
-- for the queue to be accepted). Cancelling is mirrored the same way (fabx).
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
local OUTPUT = "/Game/Blueprints/Fabrication/BP_Physical_Inventory_Output.BP_Physical_Inventory_Output_C"
local NEAR_RECYCLER = 800

local net, log, localPC, now, props, boxes, isHost
local applying = false
local hooked = false
local machinePaths, lastScan = {}, -100
local jobOwner = {}         -- machine actor path -> "me" | "peer"
-- What this game's own jobs left in a machine's output when the other player took
-- the machine over (actor path -> counts). The output stays where nothing hands it
-- out (a built recycler without power keeps it until taken), and clearing the whole
-- output on the takeover deleted the first player's 18 materials (bench 2026-12-12).
local kept = {}
local PEER_CLAIM_FRESH, CLAIM_RESEND = 10, 4
local peerDist, claimSent = {}, {}   -- recycler path -> { at, d } / last recin sent
local HANDED_FRESH, STARTED_NEAR = 5, 2
local handedOut, nearAt = {}, {}     -- recycler path -> last output here / last round of a job begun near me

local function pathOf(obj)
    return obj:GetFullName():match("%S+%s+(%S+)")
end

local function runsJobAt(actorPath)
    local o = jobOwner[actorPath]
    if o then return o == "me" end
    return isHost
end

local function isRecycler(actor)
    return actor:GetClass():GetFName():ToString():find("Recycler", 1, true) ~= nil
end

local function setOwner(actor, who)
    if not (actor and actor:IsValid()) then return end
    local p = pathOf(actor)
    if jobOwner[p] ~= who then
        log("maskiner: %s körs nu hos %s", actor:GetFName():ToString(), who == "me" and "mig" or "den andra")
        if who == "me" then
            kept[p] = nil
        elseif runsJobAt(p) and not isRecycler(actor) then
            local out = actor.OutputInventoryNew
            if out and out:IsValid() and out:GetTotalNumItems() > 0 then
                kept[p] = boxes.counts(out)
                log("maskiner: mitt kvar i utdata behålls (%s)", boxes.encode(kept[p]))
            end
        end
    end
    jobOwner[p] = who
end

-- Removes from the copy's output what the other game's job put there, and keeps
-- what this game's own earlier jobs left. Returns what was removed, or nil.
local function trimOutput(actorPath, out)
    local have = boxes.counts(out)
    local keep = kept[actorPath]
    if not keep then
        out:ClearItems(true)
        return boxes.encode(have)
    end
    local extra, any = {}, false
    for item, n in pairs(have) do
        local k = math.min(keep[item] or 0, n)
        keep[item] = k
        if n > k then extra[item] = k - n any = true end
    end
    for item in pairs(keep) do if not have[item] then keep[item] = nil end end
    if next(keep) == nil then kept[actorPath] = nil end
    if not any then return nil end
    boxes.apply(out, extra)
    local removed = {}
    for item, n in pairs(extra) do removed[item] = -n end
    return boxes.encode(removed)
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
        -- inventory behind it was missing from the snapshot below, so what a
        -- mirrored queue took out of them was never put back: materials vanished in
        -- the game that only mirrored the job. Read the array element by element as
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

local function entries(m)
    local list = {}
    local function add(k, v)
        local okK, key = pcall(function() return k:get() end)
        key = (okK and key) or k
        local okV, val = pcall(function() return v:get() end)
        val = (okV and val) or v
        if key and tonumber(val) then list[#list + 1] = { item = key, n = tonumber(val) } end
    end
    if type(m) == "table" then
        for k, v in pairs(m) do add(k, v) end
    else
        pcall(function() m:ForEach(add) end)
    end
    return list
end

-- What the queue needs, lent to the player's inventory so the game accepts it.
local function lend(fab, item, count)
    local inv = localPC():GetInventoryComponent(1)
    if not (inv and inv:IsValid()) then return end
    local r = {}
    fab:CalculateFabricationRequirements(item, r, count)
    local res = r.Result or r
    for _, field in ipairs({ "ItemsRequired", "MaterialsRequired" }) do
        for _, e in ipairs(entries(res[field])) do
            if e.n > 0 then inv:AddItems({ [e.item] = e.n }, true, false, 0) end
        end
    end
end

local function mirrorQueue(id, path, count)
    local fab, owner = fabOf(id)
    if not fab then log("maskiner: tillverkaren %s finns inte här", tostring(id)) return end
    setOwner(owner, "peer")
    local item = boxes.loadItem(path)
    if not item then log("maskiner: hittar inte %s", path) return end
    local list = inventoriesFor(fab)
    local before = snapshot(list)
    local q0 = fab:GetQueueLength()
    applying = true
    local ok, err = pcall(function()
        fab:QueueItem(item, count)
        if fab:GetQueueLength() <= q0 then
            lend(fab, item, count)
            fab:QueueItem(item, count)
        end
    end)
    applying = false
    local moved = restore(list, before)
    log("maskiner: köade %s x%d i %s som den andra: %s, kö %d -> %d, %d föremål tillbaka", path:match("[^%.]+$") or path,
        count, id, ok and "ok" or tostring(err), q0, fab:GetQueueLength(), moved)
end

local function mirrorCancel(id, what, index)
    local fab = fabOf(id)
    if not fab then return end
    local list = inventoriesFor(fab)
    local before = snapshot(list)
    applying = true
    local ok, err = pcall(function()
        if what == "current" then fab:CancelCurrentItem()
        elseif what == "all" then fab:RemoveAllFromQueue()
        elseif what == "index" then fab:RemoveFromQueue(index) end
    end)
    applying = false
    restore(list, before)
    log("maskiner: avbröt %s %s i %s som den andra: %s, kö %d", what, tostring(index or ""), id, ok and "ok" or tostring(err), fab:GetQueueLength())
end

local function sendFor(ctx, kind, ...)
    if applying then return end
    local fab = ctx:get()
    local owner = fab:GetOwner()
    if not isMachine(owner) then return end
    local id = boxes.idOfActor(owner)
    if not id then return end
    if kind == "fabq" then setOwner(owner, "me") end
    net.send(kind, props.wire(id), ...)
end

local hookedNames, lastArm = {}, -100

local function arm()
    if hooked or now() - lastArm < 10 then return end
    lastArm = now()
    local hooks = {
        { "QueueItem", function(ctx, item, count)
            local it = item:get()
            sendFor(ctx, "fabq", pathOf(it), count:get())
            log("maskiner: köade %s x%d", it:GetFName():ToString(), count:get())
            require("props").queuedCraft(it:GetFName():ToString())
        end },
        { "CancelCurrentItem", function(ctx) sendFor(ctx, "fabx", "current", 0) end },
        { "RemoveAllFromQueue", function(ctx) sendFor(ctx, "fabx", "all", 0) end },
        { "RemoveFromQueue", function(ctx, index) sendFor(ctx, "fabx", "index", index:get()) end },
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
    hooks[#hooks + 1] = { OUTPUT .. ":DropItem", function(ctx)
        local owner = ctx:get():GetOwner()
        if not isMachine(owner) then return end
        if isRecycler(owner) or runsJobAt(pathOf(owner)) then return end
        local out = owner.OutputInventoryNew
        if out and out:IsValid() and out:GetTotalNumItems() > 0 then
            local what = trimOutput(pathOf(owner), out)
            if what then log("maskiner: min kopia av %s släpper inte %s (den andras kommer)", owner:GetFName():ToString(), what) end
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
function M.runsJob(m)
    if m.recycler then return now() - (handedOut[m.actor] or -100) < HANDED_FRESH end
    return runsJobAt(m.actor)
end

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

-- A machine whose job runs in the other game never hands anything out here.
local function emptyOutputs()
    if now() - lastScan >= SCAN_EVERY then scan() end
    for _, m in ipairs(machines) do
        if m.recycler then
            local out = m.out and StaticFindObject(m.out)
            if out and out:IsValid() and out:GetTotalNumItems() > 0 then handedOut[m.actor] = now() end
        elseif m.out and not runsJobAt(m.actor) then
            local out = StaticFindObject(m.out)
            if out and out:IsValid() and out:GetTotalNumItems() > 0 then
                local what = trimOutput(m.actor, out)
                if what then log("maskiner: tömde min kopias utdata (%s), den andras kommer som släpp", what) end
            end
        end
    end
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

function M.reset() M.spin, M.spinSent, M.belt = {}, {}, {} machinePaths, machines, lastScan, jobOwner, kept, peerDist, claimSent, handedOut, nearAt = {}, {}, -100, {}, {}, {}, {}, {}, {} end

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
    emptyOutputs()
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
    if kind == "fabq" then
        mirrorQueue(msg[3], msg[4], tonumber(msg[5]) or 1)
        return true
    elseif kind == "fabx" then
        mirrorCancel(msg[3], msg[4], tonumber(msg[5]))
        return true
    end
    return false
end

return M
