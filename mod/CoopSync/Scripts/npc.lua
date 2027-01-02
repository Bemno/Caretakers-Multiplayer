-- Creatures with their own actor (the shark: BP_NPC_Shark_C under
-- BP_SimpleAIController_C) follow the host. The host sends position and
-- heading of its active NPCs 20 times a second and their list every 2 s. The
-- guest stops its NPC spawners, turns off the AI and movement of its copies
-- and moves them to the host's positions every frame; one it lacks is
-- summoned, one the host does not have is hidden. Saved NPCs have the same
-- save id in both games.
--
-- Hits: the guest's hits on its copy are sent (npchit) and the host deals
-- them to its NPC; the host sends each NPC's health, and one dead at the
-- host stays as a wreck at the guest where the host's fell (the loot drops once, at the host, and
-- drops.lua sends it).
--
-- The one who fights owns (arkiv.md pattern 4) is built but off (HANDOVER):
-- the host hands an NPC to the guest when the guest is near it and nearer
-- than the host (npcown), and the owner's game runs its AI. Tried on the
-- bench 2026-11-16: the guest's summoned copy has no health at all (0 of 0,
-- not settable with AddOrUpdateAttribute*/Init) and with its AI on it fell
-- through the world. It needs copies made like the game's spawner makes them.
local M = {}

local native = require("native")

local PERSIST_CLASS = "/Script/Voyage.VoyagePersistentActorComponent"
local NPC_CLASS = "VoyageNPCBaseCharacter"
local SCAN_SECONDS, LIST_SECONDS = 2, 2
local RENDER_DELAY = 0.15

local net, log, localPC, now, console, isHost
local npcs, lastScan, lastList = {}, -100, -100      -- key -> actor (active ones)
local remote = {}            -- host key -> { buf, class, t }
local hostList, hostListAt = nil, nil
local copies = {}            -- host key -> local actor path (summoned)
local tamed, hidden = {}, {} -- local address -> true
local pending                -- { key, className, before, t }
local clockOffset = {}
local owner = {}             -- key -> "host" | "guest"; host when missing
local lastSwitch = {}        -- key -> time of the last hand-over
local healthSeen = {}        -- key -> { h, at } own health read for sending
local deadKeys = {}          -- key -> true once dead at the owner
local untame                 -- defined below tame

local function pathOf(o) return o:GetFullName():match("%S+%s+(%S+)") end

-- Same as boat.relaxOffset: a hitching host's clock falls behind.
local function relaxOffset(offset, buf, dt)
    local m
    for _, e in ipairs(buf) do if e.off and (not m or e.off < m) then m = e.off end end
    if m and m > offset + 0.02 then return offset + math.min(m - offset - 0.02, 0.2 * dt) end
    return offset
end
local function f1(v) return string.format("%.1f", v or 0) end

local function keyOf(a)
    local pc = a:GetComponentByClass(StaticFindObject(PERSIST_CLASS))
    if pc and pc:IsValid() then
        local id = pc.PersistentUniqueId
        if id and id ~= 0 then return "id" .. tostring(id) end
    end
    return "p" .. pathOf(a)
end

-- Active = ticking and possessed; the level also holds idle templates.
local function scan()
    if now() - lastScan < SCAN_SECONDS then return end
    lastScan = now()
    local ok, found = pcall(native.all, NPC_CLASS, 0x10)
    local fresh = {}
    for _, a in ipairs((ok and found) or {}) do
        pcall(function()
            if not a:IsValid() or a:GetFullName():find("Default__", 1, true) then return end
            if require("bear").isCompanion(a) or require("props").hasEnded(a) then return end
            local addr = a:GetAddress()
            local active = tamed[addr] or (a:IsActorTickEnabled() and a.Controller and a.Controller:IsValid())
            if active and not hidden[addr] then fresh[keyOf(a)] = a end
        end)
    end
    for key in pairs(fresh) do
        if not npcs[key] then
            log("npc: %s (%s) aktiv", key, fresh[key]:GetClass():GetFName():ToString())
            if isHost then pcall(M.hookFire, fresh[key]) end
        end
    end
    npcs = fresh
end

local HEALTH_ATTR = 8          -- EVoyageAttributeType Health (death.lua)
local HEALTH_EVERY = 0.5

-- nil for an NPC without a health system (summoned copies: 0 of 0).
local function healthOf(a)
    local h, m = {}, {}
    if not a:GetHealth(h, m) or not ((tonumber(m.MaxHealth) or 0) > 0) then return nil end
    return tonumber(h.Health)
end

local function myRole() return isHost and "host" or "guest" end
local function iOwn(key) return (owner[key] or "host") == myRole() end
M.ownerOf = function(key) return owner[key] or "host" end
M.owners = function() return owner end

local localFor               -- defined in the guest part

-- The actor this game shows for a key: the host's own, the guest's copy.
local function actorFor(key)
    if isHost then
        local a = npcs[key]
        if a and a:IsValid() then return a end
        return nil
    end
    return localFor(key)
end

-- The rolling enemy: bLocked is true while it stands opened on its legs to shoot, and the
-- animation reads it. A copy with its AI off never got it and stayed a ball
-- (report 20261227-114757-a776, bench 2026-12-27 rullai.lua, rullkopia.lua).
function M.isOpen(a)
    local ok, v = pcall(function() return a.bLocked end)
    return ok and v == true
end

local function sendOne(key, a)
    local hs = healthSeen[key]
    if not hs or now() - hs.at >= HEALTH_EVERY then
        local okH, h = pcall(healthOf, a)
        hs = { h = okH and h or (hs and hs.h), at = now() }
        healthSeen[key] = hs
    end
    -- A dead creature's mesh is a loose ragdoll and the game puts the actor
    -- where the mesh is every frame, so the mesh's pose is what is sent: with
    -- the actor's, the guest's wreck lay 22 m off where the copy had died, and
    -- the actor flickered between the two (bench 2026-12-06).
    local src = (hs.h and hs.h <= 0 and a.Mesh) or nil
    local l = src and src:K2_GetComponentLocation() or a:K2_GetActorLocation()
    local r = src and src:K2_GetComponentRotation() or a:K2_GetActorRotation()
    net.send("npc", key, pathOf(a:GetClass()), f1(l.X), f1(l.Y), f1(l.Z), f1(r.Yaw), f1(RotP(r)),
        string.format("%.3f", require("boat").frameNow()), hs.h and f1(hs.h) or "", f1(r.Roll), M.isOpen(a) and "1" or "0")
end

-- Host ---------------------------------------------------------------------

local function sendAll()
    for key, a in pairs(npcs) do
        if iOwn(key) then
            pcall(function()
                if not a:IsValid() then return end
                sendOne(key, a)
            end)
        end
    end
    if now() - lastList >= LIST_SECONDS then
        lastList = now()
        local keys = {}
        for key in pairs(npcs) do keys[#keys + 1] = key end
        net.send("npcs", table.concat(keys, ","))
    end
end

-- Damage to the guest. The puppet is registered as something the AI can see (M.show), so
-- the host's creatures choose, chase and leave the guest by the game's own rules, the
-- same as the host: sight, the hits it deals, how long they remember. Until 2026-12-27
-- the host picked for them by rules of its own, and a shark went for the guest only in
-- the water and for 30 s after the guest had hit it.
-- The puppet takes no damage, so the bite is dealt here as on a real player: 0.55 s into
-- the attack (AttackingMelee) and every 2.9 s while it goes on, the creature bites, and it
-- hits when its AttackPoint is within some 2 m; from 2.5 m it missed (bench 2026-12-27,
-- hajbettfacit.lua). It goes to the guest's game, which takes it through its combat
-- subsystem (its own health, effects and death).
local BITE_FIRST, BITE_EVERY, BITE_REACH, HUNT_EVERY = 0.55, 2.9, 230, 0.25
local lastHunt = -100
M.peer = nil                 -- function returning the guest's puppet (set by main.lua)
M.friendlyFire = nil         -- function: the host's friendly fire setting is on (set by main.lua)

local function dist(a, b) return math.sqrt((a.X - b.X) ^ 2 + (a.Y - b.Y) ^ 2 + (a.Z - b.Z) ^ 2) end

local function targetOf(c)
    local okT, t = pcall(function() return c.CurrentTarget end)
    if okT and t and t:IsValid() then return t end
end

-- Aim and fire: the host tells whom a creature is after and when its ranged weapon goes on
-- and off; the guest's copy gets the same target and fires its own weapon, whose shots
-- show and hurt there (a copy fires with its AI off, bench 2026-12-22, monsterskott.lua).
M.fireHooked, M.fireSent, M.aimSent = {}, {}, {}
function M.aimOf(a)
    local c = a.Controller
    local t = c and c:IsValid() and targetOf(c)
    if not t then return "-" end
    local doll, me = M.peer and M.peer(), localPC().Pawn
    if doll and doll:IsValid() and t:GetAddress() == doll:GetAddress() then return "g" end
    if me and me:IsValid() and t:GetAddress() == me:GetAddress() then return "h" end
    return "-"
end

function M.hookFire(a)
    local function hook(fn)
        if M.fireHooked[fn] ~= nil then return end
        local f = StaticFindObject(fn)
        if not (f and f:IsValid()) then M.fireHooked[fn] = false return end
        local ok = pcall(RegisterHook, fn, function(ctx, act)
            pcall(function()
                local x, on = ctx:get(), act:get() and true or false
                if not isHost or not x:IsValid() then return end
                local key = keyOf(x)
                local s = M.fireSent[key]
                if s and s.on == on and now() - s.at < 0.05 then return end
                M.fireSent[key] = { on = on, at = now() }
                net.send("npcfire", key, on and "1" or "0", M.aimOf(x))
                if not s then log("npc: %s avfyrar (mål %s)", key, M.aimOf(x)) end
            end)
        end)
        M.fireHooked[fn] = ok
        log("npc: skottkrok %s %s", fn:match("[^%.]+$"), ok and "ok" or "gick inte")
    end
    hook("/Script/Voyage.VoyageNPCSimpleBaseCharacter:ActivateRangedAbility")
    hook("/Script/Voyage.VoyageNPCSimpleBaseCharacter:ActivateRangedAbilityInternal")
    hook(pathOf(a:GetClass()) .. ":ActivateRangedAbilityInternal")
end

M.firing = {}                -- guest: key -> time the copy's weapon went on
function M.aimCopy(key, who, on)
    local a = localFor(key)
    if not a or not tamed[a:GetAddress()] or deadKeys[key] then return end
    local doll = M.peer and M.peer()
    local t = who == "g" and localPC().Pawn or who == "h" and doll or nil
    local c = a.Controller
    if t and t:IsValid() and c and c:IsValid() then c:SetCurrentTarget(t) end
    if on == nil then return end
    a:ActivateRangedAbilityInternal(on)
    if on and not M.firing[key] then log("npc: kopian av %s skjuter (mål %s)", key, who) end
    M.firing[key] = on and now() or nil
end

-- The off message lost, or the creature shot down while firing.
function M.stopFire()
    for key, at in pairs(M.firing) do
        if deadKeys[key] or now() - at > 15 then
            M.firing[key] = nil
            local a = localFor(key)
            if a then pcall(function() a:ActivateRangedAbilityInternal(false) end) end
        end
    end
end

-- Once per puppet: a pawn registers itself when the game makes it, the puppet does not.
M.shown = nil
M.onGuest = {}               -- key -> true: the creature is after the guest
M.nextBite = {}              -- key -> time of the bite to come in the attack going on
M.turnLogged = {}
function M.show(doll)
    if M.shown == doll:GetAddress() then return end
    local ok, seen = pcall(function()
        return StaticFindObject("/Script/AIModule.Default__AIPerceptionSystem"):RegisterPerceptionStimuliSource(
            localPC(), StaticFindObject("/Script/AIModule.AISense_Sight"), doll)
    end)
    M.shown = doll:GetAddress()
    log("npc: dockan syns för varelserna: %s", tostring(ok and seen))
end

-- The guest dead or alive again: a creature leaves a dead player by itself.
M.guestDown = false
function M.dollDown(doll)
    local s = doll.SurvivalComponent
    if s and s:IsValid() and (s.bIsDead and true or false) ~= M.guestDown then
        s.bIsDead = M.guestDown
    end
end

function M.bite()
    local doll = M.peer and M.peer()
    for key in pairs(M.onGuest) do
        pcall(function()
            local a = npcs[key]
            if M.guestDown or not (doll and doll:IsValid() and a and a:IsValid() and a.EnableMeleeAbility and a.AttackingMelee) then
                M.nextBite[key] = nil
                return
            end
            local due = M.nextBite[key]
            if not due then M.nextBite[key] = now() + BITE_FIRST return end
            if now() < due then return end
            M.nextBite[key] = due + BITE_EVERY
            local al = a.AttackPoint:K2_GetComponentLocation()
            local d = dist(al, doll:K2_GetActorLocation())
            if d > BITE_REACH then return end
            local dmg = a.MeleeAttack.Damage
            net.send("npcbite", key, f1(dmg), f1(al.X), f1(al.Y), f1(al.Z))
            log("npc: %s biter gästen (%.0f) på %.1f m", key, dmg, d / 100)
        end)
    end
end

local function hunt()
    if now() - lastHunt < HUNT_EVERY then return end
    lastHunt = now()
    local doll = M.peer and M.peer()
    if not (doll and doll:IsValid()) then return end
    M.show(doll)
    pcall(M.dollDown, doll)
    local dollAt = doll:K2_GetActorLocation()
    for key, a in pairs(npcs) do
        if owner[key] == "guest" then goto continue end
        pcall(function()
            if not a:IsValid() then return end
            local aim = M.aimOf(a)
            if M.aimSent[key] ~= aim then
                M.aimSent[key] = aim
                net.send("npcaim", key, aim)
            end
            local after = aim == "g" or nil
            local d = after and dist(a:K2_GetActorLocation(), dollAt)
            if after ~= M.onGuest[key] then
                M.onGuest[key], M.nextBite[key] = after, nil
                if now() - (M.turnLogged[key] or -100) > 5 then
                    M.turnLogged[key] = now()
                    log(after and "npc: %s jagar gästen (%.1f m)" or "npc: %s lämnar gästen", key, d and d / 100)
                end
            end
        end)
        ::continue::
    end
end

-- Guest --------------------------------------------------------------------

-- Their own numbers by path, for a guest alone far from the host (alone.lua),
-- whose spawners run again. A field: the chunk is at Lua's limit of locals.
M.stoppedSpawners = {}
-- Spawners the host has used up: the guest's own copy of the save may be older.
M.hostSpent = {}
local function stopSpawners()
    local ok, found = pcall(native.all, "VoyageNPCSpawnerActor", 0x10)
    for _, s in ipairs((ok and found) or {}) do
        pcall(function()
            if s:IsValid() and (s.MaxSpawn ~= 0 or s.ToSpawn ~= 0) then
                local p = pathOf(s)
                M.stoppedSpawners[p] = M.stoppedSpawners[p] or { s.MaxSpawn, s.ToSpawn }
                s.MaxSpawn, s.ToSpawn = 0, 0
            end
        end)
    end
end
function M.resumeSpawners()
    local n = 0
    for p, was in pairs(M.stoppedSpawners) do
        pcall(function()
            local s = StaticFindObject(p)
            if s and s:IsValid() and s.MaxSpawn == 0 and s.ToSpawn == 0 then
                s.MaxSpawn, s.ToSpawn = was[1], M.hostSpent[p] and 0 or was[2]
                n = n + 1
            end
        end)
    end
    M.stoppedSpawners = {}
    if n > 0 then log("npc: %d egna spawnare igång igen", n) end
end

-- Alone far from the host (alone.lua): a monster killed here also uses up its
-- spawner at the host (ToSpawn to 0), else it spawns again there and, as in
-- single player, a killed monster must not come back (Lazarus Complex: four
-- BP_NPC_Spawner_C with ToSpawn 1 at the host while the guest's own are spent,
-- bench 2026-12-10). Fields of M, the chunk is at Lua's limit of locals.
M.aloneSp, M.aloneConsumed, M.aloneOwn = {}, {}, {}
function M.aloneKills()
    local ok, found = pcall(FindAllOf, "VoyageNPCSpawnerActor")
    for _, sp in ipairs((ok and found) or {}) do
        pcall(function()
            if not sp:IsValid() then return end
            local p = pathOf(sp)
            local t = tonumber(sp.ToSpawn) or 0
            local was = M.aloneSp[p]
            if was and t < was then M.aloneConsumed[#M.aloneConsumed + 1] = { p = p, t = now(), at = sp:K2_GetActorLocation() } end
            M.aloneSp[p] = t
        end)
    end
    local copyPath = {}
    for _, c in pairs(copies) do copyPath[c] = true end
    for key, a in pairs(npcs) do
        pcall(function()
            if not a:IsValid() or copyPath[pathOf(a)] or tamed[a:GetAddress()] then return end
            local own = M.aloneOwn[key]
            if own == nil then
                local l = a:K2_GetActorLocation()
                local best, bd
                for _, c in ipairs(M.aloneConsumed) do
                    if now() - c.t < 15 then
                        local d = (c.at.X - l.X) ^ 2 + (c.at.Y - l.Y) ^ 2 + (c.at.Z - l.Z) ^ 2
                        if not bd or d < bd then best, bd = c, d end
                    end
                end
                M.aloneOwn[key] = best and { p = best.p } or false
                if best then log("npc: %s kommer från spawnaren %s", key, best.p:match("[^.]+$")) end
            elseif own and not own.done then
                local okH, h = pcall(healthOf, a)
                if okH and h and h <= 0 then
                    own.done = true
                    net.send("npcdone", own.p)
                    log("npc: %s dödad här, spawnaren används upp hos värden", key)
                end
            end
        end)
    end
end

-- Query only, so it never pushes the boat. A wreck answers everything but the world and
-- physics bodies, for the dismantle tool.
function M.openCopy(a, wreck)
    a:SetActorEnableCollision(true)
    for _, c in ipairs({ a.CapsuleComponent, a.Mesh }) do
        c:SetCollisionEnabled(1)
        c:SetCollisionResponseToAllChannels(wreck and 2 or 0)
        for _, ch in ipairs(wreck and { 0, 1, 5, 6, 7 } or { 3, 23, 24 }) do c:SetCollisionResponseToChannel(ch, wreck and 0 or 2) end
    end
    a.bCanBeDamaged = true
end

-- The copy is moved by the mod: no AI, no movement of its own.
local function tame(a, key)
    local addr = a:GetAddress()
    if tamed[addr] then return end
    tamed[addr] = true
    local parts = {}
    pcall(function()
        local c = a.Controller
        if c and c:IsValid() then
            pcall(function() c:StopMovement() end)
            c:SetActorTickEnabled(false)
            parts[#parts + 1] = "ai av"
        end
    end)
    pcall(function() a.CharacterMovement:SetComponentTickEnabled(false) parts[#parts + 1] = "rörelse av" end)
    -- The rolling enemy (BP_NPC_RollerBoi_ProcWalk_C) moves by physics, not a movement
    -- component: its copy kept simulating against the mod's placing and flickered at
    -- the guest (user 2026-11-24).
    pcall(function()
        local n = 0
        for _, e in ipairs(a:K2_GetComponentsByClass(StaticFindObject("/Script/Engine.PrimitiveComponent")) or {}) do
            local c = e
            pcall(function() c = e:get() end)
            if c:IsSimulatingPhysics(FName("None")) then
                c:SetSimulatePhysics(false)
                n = n + 1
            end
        end
        if n > 0 then parts[#parts + 1] = string.format("fysik av på %d delar", n) end
    end)
    -- Moved with K2_TeleportTo (boat.moveActor), which refused the copy near
    -- the sea floor (encroaching world geometry) 10-25 % of the time; the copy
    -- needs no collision with the world (channels 0 WorldStatic, 1 WorldDynamic).
    -- Nor with physics bodies and vehicles (5, 6, 7): moved into the guest's
    -- boat hull every frame it pushed the boat, which shook while the host's
    -- lay still (shark near the boat, 2026-11-18).
    for _, c in ipairs({ a.CapsuleComponent, a.Mesh }) do
        pcall(function()
            for _, ch in ipairs({ 0, 1, 5, 6, 7 }) do c:SetCollisionResponseToChannel(ch, 0) end
        end)
    end
    -- A copy without health (0 of 0): damage on it crashed the game (2026-11-16) and it had
    -- no collision, so the guest's shots went through it (user 2026-12-22). Made with
    -- SpawnAIFromClass it takes a hit, which hookDamage sends on and sets to 0
    -- (bench 2026-12-22, kopiatraff.lua): only the weapons' channels meet it.
    local h, m = {}, {}
    local okH, has = pcall(function() return a:GetHealth(h, m) and (m.MaxHealth or 0) > 0 end)
    if not (okH and has) then
        pcall(function() M.openCopy(a, false) end)
        parts[#parts + 1] = "utan liv: tar bara träffar"
    end
    log("npc: %s styrs av värden (%s)", key, table.concat(parts, ", "))
end

untame = function(a, key)
    local addr = a:GetAddress()
    if not tamed[addr] then return end
    tamed[addr] = nil
    pcall(function()
        local c = a.Controller
        if c and c:IsValid() then c:SetActorTickEnabled(true) end
    end)
    pcall(function() a.CharacterMovement:SetComponentTickEnabled(true) end)
    for _, c in ipairs({ a.CapsuleComponent, a.Mesh }) do
        pcall(function()
            c:SetCollisionResponseToChannel(0, 2)
            c:SetCollisionResponseToChannel(1, 2)
        end)
    end
    log("npc: %s styrs här (ai på)", key)
end

local function hide(a, key)
    local addr = a:GetAddress()
    if hidden[addr] then return end
    hidden[addr] = true
    pcall(function() if a.Controller and a.Controller:IsValid() then a.Controller:SetActorTickEnabled(false) end end)
    pcall(function() a:SetActorTickEnabled(false) end)
    pcall(function() a:SetActorEnableCollision(false) end)
    pcall(function() a:SetActorHiddenInGame(true) end)
    log("npc: egen %s finns inte hos värden, dold", key)
end

localFor = function(key)
    local path = copies[key]
    if path then
        local a = StaticFindObject(path)
        if a and a:IsValid() then return a end
        copies[key] = nil
    end
    local a = npcs[key]
    if a and a:IsValid() then return a end
end

-- The console's summon puts the creature in front of the player and gives a destroyed
-- actor when it does not fit there: IsValid stays true, but it has no components and
-- stands at 0,0,0. The guest then saw no shark at all (bench 2026-12-22, player log
-- 20261222-172918). Made where the host's is instead, with no collision check.
local madeAt = {}            -- host key -> time its copy was last made
local function spawnAtHost(key, r)
    local cls = StaticFindObject(r.class)
    local at = r.buf[#r.buf]
    if not (cls and cls:IsValid() and at) then return false end
    local ok, a = pcall(function()
        return StaticFindObject("/Script/AIModule.Default__AIBlueprintHelperLibrary"):SpawnAIFromClass(localPC():GetWorld(), cls, nil,
            { X = at.x, Y = at.y, Z = at.z }, Rot(at.pitch, at.yaw, at.roll), true, nil)
    end)
    if not (ok and a and a:IsValid()) then return false end
    copies[key], deadKeys[key] = pathOf(a), nil
    tame(a, key)
    pcall(function() a:SetLifeSpan(0) end)
    log("npc: kopia av %s skapad vid värdens läge: %s", key, copies[key])
    return true
end

-- A copy the game has destroyed is still valid to IsValid for a long time.
M.cut, M.wrecks = {}, {}     -- guest: wrecks taken apart here / key -> path of a wreck
function M.checkWrecks()
    for key, path in pairs(M.wrecks) do
        local a = StaticFindObject(path)
        local root = a and a:IsValid() and a.RootComponent
        if not (root and root:IsValid()) then
            M.wrecks[key] = nil
            local r = remote[key]
            local at = r and r.buf[#r.buf]
            local p = localPC().Pawn:K2_GetActorLocation()
            if at and hostList and hostList[key] and (p.X - at.x) ^ 2 + (p.Y - at.y) ^ 2 + (p.Z - at.z) ^ 2 < 1500 ^ 2 then
                M.cut[key], copies[key] = true, nil
                net.send("npccut", key)
                log("npc: vraket %s isärtaget här, tas bort hos värden", key)
            end
        end
    end
end

local function dropDestroyed(key)
    local a = copies[key] and StaticFindObject(copies[key])
    if not (a and a:IsValid()) then return end
    local root = a.RootComponent
    if root and root:IsValid() then return end
    log("npc: kopian av %s är förstörd av spelet, görs om", key)
    copies[key] = nil
end

local function adoptSummon()
    local p = pending
    if not p or now() - p.t < 0.5 then return end
    local ok, found = pcall(FindObjects, 0, p.className, "", 0, 0x10, false)
    for _, a in ipairs((ok and found) or {}) do
        if a:IsValid() and not p.before[a:GetAddress()] then
            pending = nil
            copies[p.key] = pathOf(a)
            tame(a, p.key)
            -- The copies of the host's sharks and rollers were gone after exactly
            -- 60 s and summoned again, every minute (player log 2026-12-20).
            local life = "?"
            pcall(function() life = string.format("%.0f", a:GetLifeSpan()) a:SetLifeSpan(0) end)
            log("npc: kopia av %s skapad: %s (livslängd %s s, nollad)", p.key, pathOf(a), life)
            return
        end
    end
    if now() - p.t > 5 then log("npc: summon %s gav ingen aktör", p.className) pending = nil end
end

-- Guest: a creature that died here is not made again: the host's list is up to 2 s old, so a
-- wreck taken away came back at once and stayed (report 20261227-152353-efaf, four times).
-- And a copy the host has not listed for GONE_SECONDS goes.
M.died, M.unlisted = {}, {}
local GONE_SECONDS = 6
function M.dropUnlisted()
    if now() - (hostListAt or -100) > 5 then M.unlisted = {} return end
    -- Off the host's list: the next time it is there it is really back (loaded in again).
    for key in pairs(M.died) do
        if not hostList[key] and not copies[key] then M.died[key], M.lived[key] = nil, nil end
    end
    for key, path in pairs(copies) do
        if hostList[key] then
            M.unlisted[key] = nil
        else
            M.unlisted[key] = M.unlisted[key] or now()
            if now() - M.unlisted[key] > GONE_SECONDS then
                M.unlisted[key], copies[key], M.wrecks[key], M.firing[key] = nil, nil, nil, nil
                local a = StaticFindObject(path)
                if a and a:IsValid() then
                    tamed[a:GetAddress()] = nil
                    require("props").suppressGoneOf(a)
                    log("npc: %s finns inte längre hos värden, kopian tas bort (%s)", key, require("persist").destroy(a))
                end
            end
        end
    end
end

local function mirror()
    local alone = require("alone").on()
    if alone then
        if next(M.stoppedSpawners) then pcall(M.resumeSpawners) end
        pcall(M.aloneKills)
    else
        stopSpawners()
    end
    adoptSummon()
    if not hostList then return end
    local wanted, made = {}, false
    for key in pairs(hostList) do
        local r = remote[key]
        pcall(dropDestroyed, key)
        local a = localFor(key)
        if a then
            if iOwn(key) then untame(a, key) else tame(a, key) end
            wanted[a:GetAddress()] = true
        elseif r and not M.cut[key] and not M.died[key] and not pending and not made and now() - (madeAt[key] or -100) > 5 then
            madeAt[key], made = now(), true
            local className = r.class:match("%.([^%.]+)$") or r.class
            local before = {}
            local ok, found = pcall(FindObjects, 0, className, "", 0, 0x10, false)
            for _, x in ipairs((ok and found) or {}) do before[x:GetAddress()] = true end
            local cls = StaticFindObject(r.class)
            if not (cls and cls:IsValid()) then pcall(LoadAsset, (r.class:gsub("_C$", ""))) end
            if not spawnAtHost(key, r) then
                pending = { key = key, className = className, before = before, t = now() }
                console("summon " .. className)
                log("npc: skapar kopia av värdens %s (%s)", key, className)
            end
        end
    end
    if not alone then pcall(M.dropUnlisted) end
    for key, a in pairs(npcs) do
        if not wanted[a:GetAddress()] and not tamed[a:GetAddress()] and not alone then pcall(hide, a, key) end
    end
end

-- Host: who owns each NPC. The guest takes one when near it and nearer than
-- the host by SWITCH_MARGIN; the host takes it back the same way or when the
-- guest is far off. At most one hand-over per NPC every SWITCH_GAP s.
local HANDOVER = false
local ENGAGE, RELEASE, SWITCH_MARGIN, SWITCH_GAP, OWN_EVERY = 2000, 4000, 300, 5, 0.5
local lastOwn = -100

local function decideOwners()
    if not HANDOVER or now() - lastOwn < OWN_EVERY then return end
    lastOwn = now()
    local doll = M.peer and M.peer()
    local me = localPC().Pawn
    if not (doll and doll:IsValid() and me and me:IsValid()) then return end
    local dl, ml = doll:K2_GetActorLocation(), me:K2_GetActorLocation()
    for key, a in pairs(npcs) do
        pcall(function()
            if not a:IsValid() or deadKeys[key] then return end
            if now() - (lastSwitch[key] or -100) < SWITCH_GAP then return end
            local al = a:K2_GetActorLocation()
            local dg, dh = dist(al, dl), dist(al, ml)
            local cur = owner[key] or "host"
            local want = cur
            if cur == "host" and dg < ENGAGE and dg + SWITCH_MARGIN < dh then want = "guest"
            elseif cur == "guest" and (dg > RELEASE or (dh < ENGAGE and dh + SWITCH_MARGIN < dg)) then want = "host" end
            if want == cur then return end
            owner[key], lastSwitch[key] = want, now()
            local l, r = al, a:K2_GetActorRotation()
            net.send("npcown", key, want, f1(l.X), f1(l.Y), f1(l.Z), f1(r.Yaw))
            if want == "guest" then tame(a, key) else untame(a, key) remote[key] = nil end
            log("npc: %s ägs nu av %s (gästen %.1f m, jag %.1f m)", key, want == "guest" and "gästen" or "mig", dg / 100, dh / 100)
        end)
    end
end

-- Guest: hits on a copy go to the host. The hook only reads the copy's path
-- and the damage; a UObject kept to a later tick has crashed UE4SS.
local DAMAGE_HOOK = "/Script/Voyage.VoyageBaseCharacter:OnTakeAnyDamageHandler"
local damageHooked, dealing = false, false

-- Damage to an NPC without a damage type crashed the game (read 0x118,
-- 2026-11-16), also on a shark with health.
local DAMAGE_TYPE = "/Game/Blueprints/DamageTypes/BP_DamageTypePhysicalForce.BP_DamageTypePhysicalForce_C"
local function damageType()
    local c = StaticFindObject(DAMAGE_TYPE)
    if not (c and c:IsValid()) then pcall(LoadAsset, (DAMAGE_TYPE:gsub("%.[^%.]+$", ""))) c = StaticFindObject(DAMAGE_TYPE) end
    if c and c:IsValid() then return c end
end

-- A copy summoned here, or the same NPC loaded from the save (same key).
local function keyOfCopy(path)
    for key, p in pairs(copies) do if p == path then return key end end
    for key, a in pairs(npcs) do
        local ok, hit = pcall(function() return a:IsValid() and pathOf(a) == path end)
        if ok and hit and hostList and hostList[key] then return key end
    end
end

-- A mooring line can be hooked into a creature (players tow dead sharks): the copy has a
-- save id of its own, so the line's end is named by the host's id (power.lua).
function M.actorOf(id)
    if isHost then return nil end
    return localFor("id" .. id)
end
function M.idOfCopy(path)
    if isHost then return nil end
    for key, p in pairs(copies) do
        if p == path then return key:match("^id(.+)$") end
    end
end

-- The other player's puppet hit by this player's own weapon, not by a creature of this game
-- (those hurt the real player through npcbite). Read in the hook, sent at once.
local function hitByMe(instigatedBy, causer)
    local pc = localPC()
    local pawn = pc and pc.Pawn
    if not (pawn and pawn:IsValid()) then return false end
    local okI, i = pcall(function() return instigatedBy:get() end)
    if okI and i and i:IsValid() and (i:GetAddress() == pc:GetAddress() or i:GetAddress() == pawn:GetAddress()) then return true end
    local okC, c = pcall(function() return causer:get() end)
    if not (okC and c and c:IsValid()) then return false end
    if c:GetAddress() == pawn:GetAddress() then return true end
    local okO, o = pcall(function() return c:GetOwner() end)
    return okO and o and o:IsValid() and o:GetAddress() == pawn:GetAddress() or false
end

-- Friendly fire hits are gathered and sent a few times a second: the electric pistol
-- deals some 80 hits a second of 0.01 to 0.1 each (bench 2026-12-21, dockkanal.lua).
local PVP_EVERY = 0.2
local pvpSum, pvpAt = 0, -100

local function flushPvp()
    if pvpSum <= 0 or now() - pvpAt < PVP_EVERY then return end
    pvpAt = now()
    local l = localPC().Pawn:K2_GetActorLocation()
    net.send("pvp", string.format("%.2f", pvpSum), f1(l.X), f1(l.Y), f1(l.Z))
    log("npc: jag träffade kompisen (%.2f), skickat", pvpSum)
    pvpSum = 0
end

-- Hits on creatures the same way: one by one and with one decimal, those below 0.05 came
-- to the host as 0 while the copy here took nothing either.
M.hitSum, M.hitAt = {}, -100  -- key -> damage not sent yet
local function flushHits()
    if not next(M.hitSum) or now() - M.hitAt < PVP_EVERY then return end
    M.hitAt = now()
    for key, d in pairs(M.hitSum) do
        net.send("npchit", key, string.format("%.2f", d))
        log("npc: jag träffade %s (%.2f), skickat", key, d)
    end
    M.hitSum = {}
end

-- The puppet takes weapon hits only while friendly fire is on and this player holds a
-- weapon or swings: 23 is the bolts' and flames' channel, 3 and 24 the electric pistol's and the
-- melee's (dockkanal.lua). Otherwise its capsule answers only Pawn, so the E trace and
-- the boat pass as before. The hit itself is the other game's to deal.
local WEAPON_CHANNELS = { 3, 23, 24 }
local dollOpen = nil       -- puppet address that takes hits now
-- The crowbar, the pickaxe and the fists are no actors in the hand: a swing is known by
-- its montage, and the hit comes a moment after it starts (bench 2026-12-21).
local SWING_SECONDS = 1.5
local swingUntil = -100

function M.openPuppet()
    local doll = M.peer and M.peer()
    if not (doll and doll:IsValid()) then dollOpen = nil return end
    local want = M.friendlyFire and M.friendlyFire()
        and (require("gear").weaponInHand or now() < swingUntil) or false
    local addr = doll:GetAddress()
    if want == (dollOpen == addr) then return end
    for _, ch in ipairs(WEAPON_CHANNELS) do doll.RootComponent:SetCollisionResponseToChannel(ch, want and 2 or 0) end
    doll.bCanBeDamaged = want
    dollOpen = want and addr or nil
    log("npc: dockan %s", want and "tar träffar" or "tar inte träffar")
end

-- Called by anim.lua when the player's own melee montage starts.
function M.swing()
    swingUntil = now() + SWING_SECONDS
    local ok, err = pcall(M.openPuppet)
    if not ok then log("npc: dockan, fel: %s", tostring(err)) end
end

local function hookDamage()
    if damageHooked then return end
    damageHooked = true
    local ok, err = pcall(RegisterHook, DAMAGE_HOOK, function(_, damaged, damage, _, instigatedBy, causer)
        if dealing then return end
        pcall(function()
            local a = damaged:get()
            local d = damage:get()
            if not (a and a:IsValid() and d and d > 0) then return end
            local doll = M.peer and M.peer()
            if doll and doll:IsValid() and a:GetAddress() == doll:GetAddress() then
                if M.friendlyFire and M.friendlyFire() and hitByMe(instigatedBy, causer) then pvpSum = pvpSum + d end
                damage:set(0)
                return
            end
            if isHost then return end
            local key = keyOfCopy(pathOf(a))
            if not key then return end
            -- Another copy's shot: the host's own creatures settle that among themselves.
            if tamed[a:GetAddress()] and not hitByMe(instigatedBy, causer) then damage:set(0) return end
            M.hitSum[key] = (M.hitSum[key] or 0) + d
            -- The copy killed by the guest's own hits was removed by the game within 0.2 s,
            -- while the host's dead shark lies there (bench 2026-12-21): the host deals it.
            if tamed[a:GetAddress()] and not require("alone").on() then damage:set(0) end
        end)
    end)
    log("npc: träffkrok %s", ok and "ok" or tostring(err))
end

-- Host: the guest's hit, dealt to this game's NPC.
local function takeHit(key, dmg)
    local a = npcs[key]
    if not (a and a:IsValid()) then log("npc: träff på %s som inte finns här", key) return end
    local doll = M.peer and M.peer()
    local dt = damageType()
    if not dt then log("npc: skadetypen saknas, träffen på %s tas inte", key) return end
    dealing = true
    local ok, err = pcall(function()
        local l = a:K2_GetActorLocation()
        FindFirstOf("VoyageCombatSubsystem"):DoDamage(a, (doll and doll:IsValid()) and doll or nil, (doll and doll:IsValid()) and doll or nil, dt, l,
            { X = 0, Y = 0, Z = -1 }, dmg)
    end)
    dealing = false
    local okH, h = pcall(healthOf, a)
    log("npc: gästen träffade %s (%.0f): %s, liv nu %s", key, dmg, ok and "ok" or tostring(err), okH and tostring(h) or "?")
end

-- Follower: health only goes down, by the game's own damage.
M.lived = {}                 -- guest: key -> true once seen alive at the host
-- The game's own explosion (the rolling enemy blows up) comes from a death the copy never
-- has. Not for a wreck that already lay there when this player came.
local function deathEffect(a)
    local fx = a.OnDeathSystemTemplate
    if not (type(fx) == "userdata" and fx:IsValid()) then return end
    StaticFindObject("/Script/Niagara.Default__NiagaraFunctionLibrary"):SpawnSystemAtLocation(a, fx, a:K2_GetActorLocation(), Rot(0, 0, 0),
        { X = 1, Y = 1, Z = 1 }, true, true, 0, true)
end

local function followHealth(key, a, h)
    if not h then return end
    if h > 0 then M.lived[key] = true end
    if h <= 0 then
        -- Not hidden: the host's dead creature stays where it fell (a shot-down
        -- flyer crashed to the deck and lay there) and its place is still sent; hidden
        -- here, the wreck was never seen by 2an (user 2026-11-25, bench 2026-11-27).
        -- It goes when the host's list drops it.
        if not deadKeys[key] then
            deadKeys[key] = true
            if not isHost and M.lived[key] then
                local ok, err = pcall(deathEffect, a)
                if not ok then log("npc: smällen vid döden, fel: %s", tostring(err)) end
            end
            pcall(function() a.Mesh.bPauseAnims = true end)
            -- With life left the copy counted as alive and the dismantle tool left it (user,
            -- bench 2026-12-22, vraknoll.lua). Dying gives its mesh physics; the host's place is followed.
            pcall(function()
                a:GetComponentByClass(StaticFindObject("/Script/Voyage.VoyageSurvivalComponent")):SetAttributeValue(HEALTH_ATTR, 0, true)
                a.Mesh:SetSimulatePhysics(false)
            end)
            pcall(M.openCopy, a, true)
            if not isHost then M.wrecks[key], M.died[key] = pathOf(a), true end
            log("npc: %s dog hos ägaren, ligger kvar som vrak", key)
        end
        return
    end
    local okH, mine = pcall(healthOf, a)
    local dt = damageType()
    if okH and mine and mine > h + 1 and dt then
        dealing = true
        pcall(function()
            local l = a:K2_GetActorLocation()
            FindFirstOf("VoyageCombatSubsystem"):DoDamage(a, nil, nil, dt, l, { X = 0, Y = 0, Z = -1 }, mine - h)
        end)
        dealing = false
    end
end

local function lerp(a, b, t) return a + (b - a) * t end
local function wrap(a) return (a + 180) % 360 - 180 end

-- Every frame: each copy between the two host states around the render time.
-- A copy far from the local player is placed every FAR_EVERY frames only:
-- finding and moving a character costs about 0.3 ms a frame.
local FAR_DIST, FAR_EVERY = 10000, 4
local frameNo = 0

function M.frame()
    frameNo = frameNo + 1
    local here
    for key, r in pairs(remote) do
        if frameNo % 15 == 0 or r.far == nil then
            local last = r.buf[#r.buf]
            pcall(function()
                here = here or localPC().Pawn:K2_GetActorLocation()
                r.far = last and ((last.x - here.X) ^ 2 + (last.y - here.Y) ^ 2) > FAR_DIST ^ 2 or false
            end)
        end
        local skip = r.far and frameNo % FAR_EVERY ~= 0
        local a = not skip and not iOwn(key) and (isHost or (hostList and hostList[key])) and actorFor(key)
        local buf = r.buf
        if a and #buf >= 1 and clockOffset[key] then
            pcall(function()
                local t = now()
                clockOffset[key] = relaxOffset(clockOffset[key], buf, t - (r.relaxedAt or t))
                r.relaxedAt = t
                -- The frame's time, not the clock at the call (boat.frameNow, 2026-12-06).
                local renderT = require("boat").frameNow() - clockOffset[key] - RENDER_DELAY
                local s
                for i = #buf - 1, 1, -1 do
                    local x, y = buf[i], buf[i + 1]
                    if x.st <= renderT and renderT <= y.st then
                        local t = (renderT - x.st) / math.max(y.st - x.st, 0.001)
                        s = { x = lerp(x.x, y.x, t), y = lerp(x.y, y.y, t), z = lerp(x.z, y.z, t),
                            yaw = x.yaw + wrap(y.yaw - x.yaw) * t, pitch = lerp(x.pitch, y.pitch, t),
                            roll = x.roll + wrap(y.roll - x.roll) * t,
                            vx = (y.x - x.x) / math.max(y.st - x.st, 0.001), vy = (y.y - x.y) / math.max(y.st - x.st, 0.001),
                            vz = (y.z - x.z) / math.max(y.st - x.st, 0.001) }
                        break
                    end
                end
                s = s or buf[#buf]
                if deadKeys[key] then
                    a.Mesh:K2_SetWorldLocationAndRotation({ X = s.x, Y = s.y, Z = s.z }, Rot(s.pitch or 0, s.yaw, s.roll or 0), false, {}, true)
                    return
                end
                require("boat").moveActor(a, { X = s.x, Y = s.y, Z = s.z }, Rot(s.pitch or 0, s.yaw, s.roll or 0))
                -- The animation reads the movement component's velocity.
                pcall(function() a.CharacterMovement.Velocity = { X = s.vx or 0, Y = s.vy or 0, Z = s.vz or 0 } end)
            end)
        end
    end
end

-- A shark is saved where it was and comes back there: one that circled the boat
-- (the host aims it at the guest in the water) was at the boat again at every
-- load (2026-11-23). The host removes sharks near a boat once per load; the
-- guest hides what the host lacks. Looks for 20 s once the boats are found (a
-- shark may turn active a little later), gives up without boats after a minute.
local CLEAR_RADIUS, CLEAR_WINDOW, CLEAR_GIVEUP = 10000, 20, 60
local clearedAt, clearSince
M.boats = nil                -- function returning the boats (set by main.lua)

local function clearNearBoat()
    clearSince = clearSince or now()
    if clearedAt and now() - clearedAt > CLEAR_WINDOW then return end
    if now() - clearSince > CLEAR_GIVEUP and not clearedAt then return end
    local boats = M.boats and M.boats() or {}
    if next(boats) == nil then return end
    clearedAt = clearedAt or now()
    local spots = {}
    for _, b in pairs(boats) do spots[#spots + 1] = b:K2_GetActorLocation() end
    for key, a in pairs(npcs) do
        pcall(function()
            if not a:IsValid() or not a:GetClass():GetFName():ToString():find("Shark", 1, true) then return end
            local l = a:K2_GetActorLocation()
            for _, s in ipairs(spots) do
                local d = dist(l, s)
                if d < CLEAR_RADIUS then
                    log("npc: haj %s %.0f m från båten vid laddningen, tas bort", key, d / 100)
                    npcs[key] = nil
                    require("persist").destroy(a)
                    return
                end
            end
        end)
    end
end

-- --------------------------------------------------------------------------

function M.init(netModule, logFn, localPCFn, nowFn, consoleFn, host)
    net, log, localPC, now, console, isHost = netModule, logFn, localPCFn, nowFn, consoleFn, host
end

function M.reset()
    npcs, lastScan, lastList, remote, hostList, hostListAt = {}, -100, -100, {}, nil, nil
    copies, tamed, hidden, pending, clockOffset = {}, {}, {}, nil, {}
    owner, lastSwitch, healthSeen, deadKeys, madeAt = {}, {}, {}, {}, {}
    clearedAt, clearSince = nil, nil
    M.stoppedSpawners = {}
    M.hitSum, M.hitAt = {}, -100
    M.fireSent, M.aimSent, M.firing, M.cut, M.wrecks = {}, {}, {}, {}, {}
    M.hostSpent, M.died, M.unlisted, M.lived = {}, {}, {}, {}
    M.shown, M.onGuest, M.nextBite, M.guestDown, M.downSent = nil, {}, {}, false, nil
    M.aloneSp, M.aloneConsumed, M.aloneOwn = {}, {}, {}
end

-- Host: the dead creatures' meshes (deckcarry.lua).
function M.eachWreck(fn)
    if not isHost then return end
    for key, a in pairs(npcs) do
        local s = healthSeen[key]
        if s and s.h and s.h <= 0 and a:IsValid() then pcall(fn, a.Mesh) end
    end
end

local lastMirror = -100
M.spentAt = -100
function M.sendSpent()
    if now() - M.spentAt < 3 or not (M.peer and M.peer()) then return end
    M.spentAt = now()
    local pl = M.peer():K2_GetActorLocation()
    local list = {}
    for _, sp in ipairs(FindAllOf("VoyageNPCSpawnerActor") or {}) do
        pcall(function()
            if not sp:IsValid() or (tonumber(sp.ToSpawn) or 1) > 0 then return end
            local l = sp:K2_GetActorLocation()
            if (l.X - pl.X) ^ 2 + (l.Y - pl.Y) ^ 2 < 40000 ^ 2 and #list < 16 then list[#list + 1] = pathOf(sp) end
        end)
    end
    if #list > 0 then net.send("npcspent", table.concat(list, ";")) end
end

-- Guest: said again now and then, for a host that made the puppet anew.
function M.sendDown()
    local down = localPC().Pawn:GetComponentByClass(StaticFindObject("/Script/Voyage.VoyageSurvivalComponent")):IsDead() and true or false
    if M.downSent and M.downSent.v == down and now() - M.downSent.at < 10 then return end
    M.downSent = { v = down, at = now() }
    net.send("npcdown", down and "1" or "0")
end

function M.tick()
    scan()
    local okD, errD = pcall(M.openPuppet)
    if not okD then log("npc: dockan, fel: %s", tostring(errD)) end
    pcall(flushPvp)
    pcall(flushHits)
    if isHost then
        pcall(M.sendSpent)
        clearNearBoat()
        sendAll()
        local ok, err = pcall(hunt)
        if not ok then log("npc-jakt-fel: %s", tostring(err)) end
        M.bite()
        local okO, errO = pcall(decideOwners)
        if not okO then log("npc-ägar-fel: %s", tostring(errO)) end
        hookDamage()
        for key, a in pairs(npcs) do
            if owner[key] == "guest" and a:IsValid() then pcall(function() tame(a, key) end) end
        end
    else
        if now() - lastMirror >= 1 then
            lastMirror = now()
            pcall(M.checkWrecks)
            mirror()
            hookDamage()
            M.stopFire()
            pcall(M.sendDown)
        end
        -- Owned here: position and health go to the host.
        for key, who in pairs(owner) do
            if who == "guest" and not deadKeys[key] then
                local a = localFor(key)
                if a then pcall(sendOne, key, a) end
            end
        end
    end
end

function M.handle(msg)
    local kind = msg[1]
    if kind == "npcspent" then
        if isHost then return true end
        for p in (msg[3] or ""):gmatch("[^;]+") do
            M.hostSpent[p] = true
            pcall(function()
                local sp = StaticFindObject(p)
                if sp and sp:IsValid() and (tonumber(sp.ToSpawn) or 0) > 0 and sp.MaxSpawn ~= nil and not M.stoppedSpawners[p] then
                    sp.ToSpawn = 0
                    log("npc: värdens spawnare %s är förbrukad, min likaså", p:match("[^.]+$"))
                end
            end)
        end
        return true
    elseif kind == "npcdown" then
        if isHost and M.guestDown ~= (msg[3] == "1") then
            M.guestDown = msg[3] == "1"
            pcall(function() M.dollDown(M.peer()) end)
            log("npc: gästen är %s", M.guestDown and "död, varelserna släpper" or "uppe igen")
        end
        return true
    elseif kind == "npcdone" then
        if not isHost then return true end
        pcall(function()
            local sp = StaticFindObject(msg[3])
            if sp and sp:IsValid() and (tonumber(sp.ToSpawn) or 0) > 0 then
                sp.ToSpawn = 0
                log("npc: spawnaren %s förbrukad (gästen dödade dess monster långt borta)", msg[3]:match("[^.]+$"))
            end
        end)
        return true
    elseif kind == "npcown" then
        if isHost then return true end
        local key, who = msg[3], msg[4]
        owner[key] = who
        local a = localFor(key)
        if a then
            if who == "guest" then
                pcall(function()
                    require("boat").moveActor(a, { X = tonumber(msg[5]), Y = tonumber(msg[6]), Z = tonumber(msg[7]) },
                        Rot(0, tonumber(msg[8]) or 0, 0))
                end)
                untame(a, key)
                remote[key] = nil
            else
                tame(a, key)
            end
        end
        log("npc: %s ägs nu av %s", key, who == "guest" and "mig" or "värden")
        return true
    elseif kind == "npc" then
        local key = msg[3]
        if iOwn(key) then return true end
        local st = tonumber(msg[10]) or now()
        local off = now() - st
        if not clockOffset[key] or off < clockOffset[key] then clockOffset[key] = off end
        local r = remote[key] or { buf = {}, class = msg[4] }
        remote[key] = r
        r.class, r.t = msg[4], now()
        r.buf[#r.buf + 1] = { st = st, off = off, x = tonumber(msg[5]), y = tonumber(msg[6]), z = tonumber(msg[7]),
            yaw = tonumber(msg[8]) or 0, pitch = tonumber(msg[9]) or 0, roll = tonumber(msg[12]) or 0 }
        while #r.buf > 20 do table.remove(r.buf, 1) end
        local h = tonumber(msg[11])
        if h then
            local a = actorFor(key)
            if a then followHealth(key, a, h) end
        end
        if not isHost and msg[13] and not deadKeys[key] then
            local a = actorFor(key)
            if a and M.isOpen(a) ~= (msg[13] == "1") then pcall(function() a.bLocked = msg[13] == "1" end) end
        end
        return true
    elseif kind == "npcaim" or kind == "npcfire" then
        if isHost then return true end
        local fire = kind == "npcfire"
        local ok, err = pcall(M.aimCopy, msg[3], msg[fire and 5 or 4], fire and msg[4] == "1" or (not fire and nil))
        if not ok then log("npc: sikte-fel: %s", tostring(err)) end
        return true
    elseif kind == "npccut" then
        local a = isHost and npcs[msg[3]]
        if a and a:IsValid() and (healthOf(a) or 1) <= 0 then
            npcs[msg[3]] = nil
            require("persist").destroy(a)
            log("npc: vraket %s isärtaget av gästen, borttaget", msg[3])
        end
        return true
    elseif kind == "npchit" then
        if isHost then takeHit(msg[3], tonumber(msg[4]) or 0) end
        return true
    elseif kind == "npcbite" or kind == "pvp" then
        local pvp = kind == "pvp"
        if pvp and not (M.friendlyFire and M.friendlyFire()) then
            log("npc: kompisen träffade mig, eldgivning mot varandra av")
            return true
        end
        if isHost and not pvp then return true end
        local dmg = tonumber(msg[pvp and 3 or 4]) or 0
        local from = pvp and { X = tonumber(msg[4]) or 0, Y = tonumber(msg[5]) or 0, Z = tonumber(msg[6]) or 0 }
            or { X = tonumber(msg[5]) or 0, Y = tonumber(msg[6]) or 0, Z = tonumber(msg[7]) or 0 }
        local dead = false
        pcall(function()
            dead = localPC().Pawn:GetComponentByClass(StaticFindObject("/Script/Voyage.VoyageSurvivalComponent")):IsDead()
        end)
        if dead then return true end
        local ok, err = pcall(function()
            local pawn = localPC().Pawn
            local l = pawn:K2_GetActorLocation()
            local dx, dy, dz = l.X - from.X, l.Y - from.Y, l.Z - from.Z
            local len = math.max(math.sqrt(dx * dx + dy * dy + dz * dz), 1)
            local doll = pvp and M.peer and M.peer()
            local by = pvp and (doll and doll:IsValid() and doll or nil) or localFor(msg[3])
            FindFirstOf("VoyageCombatSubsystem"):DoDamage(pawn, nil, by, pvp and damageType() or nil, l,
                { X = dx / len, Y = dy / len, Z = dz / len }, dmg)
        end)
        log("npc: %s %s mig (%.0f): %s", pvp and "kompisen" or msg[3], pvp and "träffade" or "bet", dmg, ok and "ok" or tostring(err))
        return true
    elseif kind == "npcs" then
        if isHost then return true end
        local list = {}
        for key in (msg[3] or ""):gmatch("[^,]+") do list[key] = true end
        for key in pairs(remote) do if not list[key] then remote[key] = nil end end
        hostList, hostListAt = list, now()
        return true
    end
    return false
end

return M
