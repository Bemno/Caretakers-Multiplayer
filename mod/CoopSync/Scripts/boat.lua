-- Boats: one game is the authority for each boat and sends its state 20 times a
-- second. The driver is the authority; with nobody driving it is the host. The
-- other game keeps its own physics running and only steers the velocity toward
-- the received state, so the boat moves smoothly between updates and anyone
-- standing on it is carried along. Pitch, roll and height stay with the local
-- buoyancy. Large errors are teleported.
local M = {}
local UEHelpers = require("UEHelpers")

local BOAT_CLASS = "/Script/Voyage.VoyageBoatPawn"
local PERSIST_CLASS = "/Script/Voyage.VoyagePersistentActorComponent"
local POS_GAIN, YAW_GAIN = 2.0, 2.0
local SNAP_DIST, SNAP_YAW = 800, 45

local net, log, localPC, now, isHost
local boats, lastScan = {}, -100      -- key -> actor
local remote = {}                     -- key -> received state
local rest = {}     -- key -> average height and tilt while not held (mooring hold)
local hold = {}     -- key -> held z/pitch/roll, and x/y/yaw once settled
-- Whoever drove a boat last keeps sending its state after leaving the helm,
-- since only that game has the throttle set; the other takes over by driving.
local peerAuthority = {}              -- key -> true while the peer drives or drove last
local described = {}
local lastPawnClass

local function boatClass()
    local c = StaticFindObject(BOAT_CLASS)
    if c and c:IsValid() then return c end
end

local function keyOf(actor)
    local pc = actor:GetComponentByClass(StaticFindObject(PERSIST_CLASS))
    if pc and pc:IsValid() then
        local id = pc.PersistentUniqueId
        if id and id ~= 0 then return "id" .. tostring(id) end
    end
    return "p" .. (actor:GetFullName():match("%S+%s+(%S+)") or "?")
end

-- The root is a plain scene component; the hull that floats is one of the
-- primitive components simulating physics.
local bodies, bodySearch = {}, {}
local function body(actor)
    local key = actor:GetAddress()
    local b = bodies[key]
    if b and b:IsValid() then
        local ok, sim = pcall(function() return b:IsSimulatingPhysics(FName("None")) end)
        if ok and sim then return b end
    end
    bodies[key] = nil
    if bodySearch[key] and now() - bodySearch[key] < 2 then return nil end
    bodySearch[key] = now()
    local comps = actor:K2_GetComponentsByClass(StaticFindObject("/Script/Engine.PrimitiveComponent"))
    for _, e in ipairs(comps or {}) do
        -- UE4SS 4 hands the array's elements wrapped; unwrapped, the hull was
        -- never found and its physics never turned off (2026-11-18).
        local c = e.get and e:get() or e
        local ok, sim = pcall(function() return c:IsSimulatingPhysics(FName("None")) end)
        if ok and sim then
            bodies[key] = c
            log("båt %s: kropp %s simulerar fysik", actor:GetFName():ToString(), c:GetFName():ToString())
            return c
        end
    end
end
M.body = body

-- A teleport keeps a simulating hull's speed; whatever moves the boat by hand
-- stills the hull too (no effect on the barge, whose hull does not simulate).
local ZERO = { X = 0, Y = 0, Z = 0 }
-- For a boat whose hull simulates physics (the barge does not: its movement
-- component moves it): the mod places it every frame, so its own physics is
-- off while it follows or lies moored, and back on, still, when this game
-- moves it.
local hulls = {}          -- key -> path of the hull whose physics the mod turned off
-- The anchors are bodies of their own on a cable from the boat's anchor
-- modules. While the boat follows (hull placed by the mod, physics off) they
-- were left behind and fell 280 m under the boat; whoever took over got a
-- hull tied to them and the boat lurched (2026-11-18). The follower holds each
-- anchor, physics off, under its spool (a pendulum's middle, measured with
-- the anchors up), dropped or not, and lets go when this game moves the boat.
local ANCHOR_IN_ROOT = { Translation = { X = 58, Y = 188, Z = -62 }, Rotation = { X = 0, Y = 0, Z = 0, W = 1 },
    Scale3D = { X = 1, Y = 1, Z = 1 } }
local anchorParts = {}      -- key -> { { anchor = path, root = path } }

-- The cached paths go stale when the boat's level instance is loaded again (the
-- player far away and back): StaticFindObject on a missing path took 8-17 ms, and
-- the anchor rules looked up eight of them each tick, 100 ms a tick for the
-- host alone until the game restarted (bench 2026-12-12). Checked once a second.
local function findAnchors(key, actor)
    local old = anchorParts[key]
    if old and now() - old.at < 1 then return old end
    if old then
        old.at = now()
        local first = old[1]
        if first then
            local m = StaticFindObject(first.module)
            if m and m:IsValid() then return old end
        elseif key:sub(1, 2) ~= "id" then
            return old
        end
    end
    local list, seen = { at = now() }, {}
    local hull = actor.RootComponent
    for i = 0, hull:GetNumChildrenComponents() - 1 do
        pcall(function()
            local o = hull:GetChildComponent(i):GetOwner()
            if not (o and o:IsValid()) or seen[o:GetAddress()] or not o:GetFName():ToString():find("Anchor_C", 1, true) then return end
            seen[o:GetAddress()] = true
            local part = {}
            for _, e in ipairs(o:K2_GetComponentsByClass(StaticFindObject("/Script/Engine.SceneComponent")) or {}) do
                local okG, c = pcall(function() return e:get() end)
                if not okG then c = e end
                local n = c:GetFName():ToString()
                if n == "Anchor" then part.anchor = c:GetFullName():match("%S+%s+(%S+)")
                elseif n == "Root" then part.root = c:GetFullName():match("%S+%s+(%S+)")
                elseif c:GetClass():GetFName():ToString() == "VoyageCableComponent" then part.cable = c:GetFullName():match("%S+%s+(%S+)") end
            end
            part.module = o:GetFullName():match("%S+%s+(%S+)")
            if part.anchor and part.root then list[#list + 1] = part end
        end)
    end
    if not old or #old ~= #list then log("båt %s: %d ankare", key, #list) end
    anchorParts[key] = list
    return list
end

local function anchorDown(part)
    local ok, down = pcall(function()
        local m = StaticFindObject(part.module)
        return m.VoyageAnchor.AnchorDropped or m.AnchorDropped
    end)
    return ok and down == true
end

-- Each anchor module's own state, by the module's actor name (the same in both
-- games): one dropped at its module leaves the boat's AnchorsDropped false, and
-- the other game never followed it; a boat stuck after mooring had one down that
-- only the host's game knew of (player report 29/11).
local function moduleAnchors(key, actor)
    local out = {}
    for _, part in ipairs(findAnchors(key, actor)) do
        if part.module then out[#out + 1] = part.module:match("[^%.]+$") .. "=" .. (anchorDown(part) and 1 or 0) end
    end
    return table.concat(out, ",")
end

local function modulesOrEmpty(key, actor)
    local ok, list = pcall(moduleAnchors, key, actor)
    return ok and list or ""
end

-- The game that moves the boat. Raised anchors hang with physics under their spool,
-- as in singleplayer and as up to 0.2.6. Only while the mod holds the boat at the
-- quay (hull physics off, the hull placed by the mod) are they frozen and fastened
-- to the spool: hanging then, one fell 1.6 km on its cable (2026-11-19). From 19/11
-- to 21/11 they stayed frozen after the hold too, standing in the world or stiff on
-- the boat, and the boat hardly moved whatever the engines did (user 2026-11-21;
-- 0.2.6's boat.lua with the rest of the mod moved it).
local function stowRaisedAnchors(key, actor, moored)
    local kml = StaticFindObject("/Script/Engine.Default__KismetMathLibrary")
    for _, part in ipairs(findAnchors(key, actor)) do
        if not part.held and part.module and not anchorDown(part) then
            local a, r = StaticFindObject(part.anchor), StaticFindObject(part.root)
            if a and a:IsValid() and r and r:IsValid() then
                local sim = a:IsSimulatingPhysics(FName("None"))
                local pa = a:GetAttachParent()
                local fastened = pa and pa:IsValid() and pa:GetAddress() == r:GetAddress()
                if moored and (sim or not fastened) then
                    a:SetSimulatePhysics(false)
                    a:K2_SetWorldTransform(kml:ComposeTransforms(ANCHOR_IN_ROOT, r:K2_GetComponentToWorld()), false, {}, true)
                    a:K2_AttachToComponent(r, FName("None"), 1, 1, 1, false)
                    local cable = part.cable and StaticFindObject(part.cable)
                    if cable and cable:IsValid() then pcall(function() cable:Reset() end) end
                    log("båt %s: förtöjd, uppdraget ankare fäst vid spolen", key)
                elseif not moored and not sim then
                    if fastened then a:K2_DetachFromComponent(1, 1, 1, false) end
                    a:K2_SetWorldTransform(kml:ComposeTransforms(ANCHOR_IN_ROOT, r:K2_GetComponentToWorld()), false, {}, true)
                    local cable = part.cable and StaticFindObject(part.cable)
                    if cable and cable:IsValid() then pcall(function() cable:Reset() end) end
                    a:SetSimulatePhysics(true)
                    a:SetPhysicsLinearVelocity({ X = 0, Y = 0, Z = 0 }, false, FName("None"))
                    a:SetPhysicsAngularVelocityInDegrees({ X = 0, Y = 0, Z = 0 }, false, FName("None"))
                    log("båt %s: uppdraget ankare hänger fritt under spolen igen", key)
                end
            end
        elseif not part.held and part.module then
            local a, r = StaticFindObject(part.anchor), StaticFindObject(part.root)
            local pa = a and a:IsValid() and a:GetAttachParent()
            if pa and pa:IsValid() and r and r:IsValid() and pa:GetAddress() == r:GetAddress() then
                a:K2_DetachFromComponent(1, 1, 1, false)
                a:SetSimulatePhysics(true)
                log("båt %s: ankaret släppt, lossat från spolen", key)
            end
        end
    end
end

local function holdAnchors(key, actor)
    local list = findAnchors(key, actor)
    local kml = StaticFindObject("/Script/Engine.Default__KismetMathLibrary")
    for _, part in ipairs(list) do
        local a, r = StaticFindObject(part.anchor), StaticFindObject(part.root)
        -- A dropped anchor sinks to the bottom as in the other game: held under its
        -- spool, the follower saw the anchors up while they were down at the driver
        -- (bench 2026-12-17). The follower's hull is placed with physics off, so
        -- the anchor's cable cannot pull it.
        if a and a:IsValid() and anchorDown(part) then
            if part.held then
                part.held = false
                pcall(function() a:SetSimulatePhysics(true) end)
                log("båt %s: ankaret nere, sjunker som hos den andra", key)
            end
        elseif a and a:IsValid() and r and r:IsValid() then
            -- The game's DropAnchors/LiftAnchors gives the anchor physics again; left on,
            -- a held anchor fell through the world on its cable (bench 2026-11-30).
            if not part.held or a:IsSimulatingPhysics(FName("None")) then
                pcall(function() a:SetSimulatePhysics(false) end)
                part.held = true
            end
            a:K2_SetWorldTransform(kml:ComposeTransforms(ANCHOR_IN_ROOT, r:K2_GetComponentToWorld()), false, {}, true)
            -- The cable's particles live in the world and trailed metres
            -- astern of the placed boat; reset, they run straight to the anchor.
            local cable = part.cable and StaticFindObject(part.cable)
            if cable and cable:IsValid() then pcall(function() cable:Reset() end) end
        else
            anchorParts[key] = nil
        end
    end
end

-- Each anchor is put under its spool before it gets physics back: once they lay
-- 1.4 km down and 400 m off on their cables, and the boat that took over was
-- pulled all the way back to where it started (2026-11-19).
local function releaseAnchors(key)
    local kml = StaticFindObject("/Script/Engine.Default__KismetMathLibrary")
    -- Only held anchors: this runs every tick in the game that moves the boat, and
    -- putting every anchor under the spool each tick shoved the hull (2026-11-19).
    for _, part in ipairs(anchorParts[key] or {}) do
        local a = part.held and StaticFindObject(part.anchor)
        if a and a:IsValid() then
            pcall(function()
                local r = StaticFindObject(part.root)
                a:K2_SetWorldTransform(kml:ComposeTransforms(ANCHOR_IN_ROOT, r:K2_GetComponentToWorld()), false, {}, true)
                local cable = part.cable and StaticFindObject(part.cable)
                if cable and cable:IsValid() then cable:Reset() end
            end)
            -- Only a dropped anchor gets physics: a raised one is kept still under its
            -- spool by the game, and given physics it fell 1.6 km on its cable while the
            -- boat lay moored (bench 2026-11-19, AnchorSimulating true, AnchorDropped false).
            if anchorDown(part) then
                pcall(function()
                    a:SetSimulatePhysics(true)
                    a:SetPhysicsLinearVelocity({ X = 0, Y = 0, Z = 0 }, false, FName("None"))
                    a:SetPhysicsAngularVelocityInDegrees({ X = 0, Y = 0, Z = 0 }, false, FName("None"))
                end)
            end
        end
        part.held = nil
    end
end

-- The follower keeps its hull's physics and only has its speed zeroed, so taking
-- over is no sudden switch. Turning it off (18/11-19/11) made the boat that took over
-- throw itself about and sink; compared on the bench 2026-11-19 (skrovpa.lua, PA=0
-- turns the old way back on).
M.keepHullPhysics = true

-- keepAnchors: the follower, which holds its anchors under the spools itself.
local function setHullPhysics(key, actor, on, force, keepAnchors)
    if on then
        if not keepAnchors then releaseAnchors(key) end
        local path = hulls[key]
        if not path then return end
        hulls[key] = nil
        local b = StaticFindObject(path)
        if b and b:IsValid() then
            pcall(function()
                b:SetSimulatePhysics(true)
                b:SetPhysicsLinearVelocity({ X = 0, Y = 0, Z = 0 }, false, FName("None"))
                b:SetPhysicsAngularVelocityInDegrees({ X = 0, Y = 0, Z = 0 }, false, FName("None"))
            end)
            -- The search waits 2 s while the hull does not simulate; whoever takes over
            -- needs it at once for the boat's speed.
            bodySearch[actor:GetAddress()] = nil
            log("båt %s: skrovets fysik på", key)
        end
        return
    end
    if hulls[key] or (M.keepHullPhysics and not force) then return end
    local b = body(actor)
    if not b then return end
    local ok = pcall(function() b:SetSimulatePhysics(false) end)
    if ok then
        hulls[key] = b:GetFullName():match("%S+%s+(%S+)")
        log("båt %s: skrovets fysik av", key)
    end
end
M.setHullPhysics = setHullPhysics
function M.anchorParts(key) return anchorParts[key] or {} end

local function stillBody(actor, spinOnly)
    local b = body(actor)
    if not b then return end
    pcall(function()
        if not spinOnly then b:SetPhysicsLinearVelocity(ZERO, false, FName("None")) end
        b:SetPhysicsAngularVelocityInDegrees(ZERO, false, FName("None"))
    end)
end

-- Taking over, the hull gets the speed the other game last sent: the follower's
-- hull is stilled every frame, and the boat stopped dead at each change of
-- owner (user 2026-11-19).
local function inheritMotion(key, actor)
    local r = remote[key]
    local b = body(actor)
    if not (b and r and r.v and now() - r.t < 1.0) then
        stillBody(actor)
        return
    end
    local ok, err = pcall(function()
        b:SetPhysicsLinearVelocity({ X = r.v.X, Y = r.v.Y, Z = r.v.Z }, false, FName("None"))
        b:SetPhysicsAngularVelocityInDegrees({ X = 0, Y = 0, Z = r.v.W }, false, FName("None"))
    end)
    log("båt %s: tar med farten %.0f cm/s (%.0f %.0f %.0f), vridning %.1f°/s%s", key,
        math.sqrt(r.v.X ^ 2 + r.v.Y ^ 2), r.v.X, r.v.Y, r.v.Z, r.v.W, ok and "" or (": " .. tostring(err)))
end

local function hullSpeed(actor)
    local b = body(actor)
    local ok, v = pcall(function() return b:GetPhysicsLinearVelocity(FName("None")) end)
    if ok and v and v.X then return math.sqrt(v.X ^ 2 + v.Y ^ 2) end
    return -1
end

local function describe(key, actor)
    if described[key] then return end
    described[key] = true
    local okA, anch = pcall(function() return actor.AnchorsDropped end)
    log("båt %s: %s, ankare %s", key, actor:GetFullName(), okA and tostring(anch) or "?")
    local comps = actor:K2_GetComponentsByClass(StaticFindObject("/Script/Engine.PrimitiveComponent"))
    -- Unwrapped, asking every component for its mass and parent crashed UE4SS
    -- in both games (2026-11-18): only the names of the simulating ones.
    local sims = {}
    for _, e in ipairs(comps or {}) do
        local c = e.get and e:get() or e
        local okS, sim = pcall(function() return c:IsSimulatingPhysics(FName("None")) end)
        if okS and sim then sims[#sims + 1] = c:GetFName():ToString() end
    end
    log("  simulerar fysik: %s", #sims > 0 and table.concat(sims, ", ") or "-")
    log("  %d primitiva komponenter, kropp: %s", #(comps or {}), (body(actor) and body(actor):GetFName():ToString()) or "ingen")
end

local function scan()
    if now() - lastScan < 5 then return end
    lastScan = now()
    local ok, found = pcall(require("native").all, "VoyageBoatPawn", 0x10)
    local fresh = {}
    for _, a in ipairs((ok and found) or {}) do
        local okK, key = pcall(function() if a:IsValid() then return keyOf(a) end end)
        if okK and key then
            fresh[key] = a
            pcall(describe, key, a)
        end
    end
    boats = fresh
end

local function drivenKey()
    local pawn = localPC().Pawn
    if not (pawn and pawn:IsValid()) then return nil end
    local cls = pawn:GetClass():GetFName():ToString()
    if cls ~= lastPawnClass then
        lastPawnClass = cls
        log("egen pawn: %s", cls)
    end
    local bc = boatClass()
    if bc and pawn:IsA(bc) then return keyOf(pawn), pawn end
end

local function wrap(a)
    return (a + 180) % 360 - 180
end

local function f1(v) return string.format("%.1f", v or 0) end

-- The barge is moved kinematically by the game's boat movement, so it has no
-- physics velocity; it is measured from the movement between sends.
local lastSent = {}
local JOLT_SPEED = 60

local function measure(key, l, r, t)
    local p = lastSent[key]
    -- Two sends in one frame: the same pose, no new speed.
    if p and t == p.t then return p.v, { Z = p.v.W } end
    local v = { X = 0, Y = 0, Z = 0, W = 0 }
    if p and t - p.t > 0.01 and t - p.t < 0.5 then
        local dt = t - p.t
        local k = 0.5
        v.X = p.v.X * (1 - k) + (l.X - p.l.X) / dt * k
        v.Y = p.v.Y * (1 - k) + (l.Y - p.l.Y) / dt * k
        v.Z = p.v.Z * (1 - k) + (l.Z - p.l.Z) / dt * k
        v.W = p.v.W * (1 - k) + wrap(r.Yaw - p.yaw) / dt * k
    end
    lastSent[key] = { t = t, l = { X = l.X, Y = l.Y, Z = l.Z }, yaw = r.Yaw, v = v }
    return v, { Z = v.W }
end

local function control(actor, fn)
    local ok, v = pcall(function() return actor[fn](actor) end)
    return (ok and type(v) == "number") and v or 0
end

-- The first jolt after a quiet spell logs what hangs on and near the hull: the boat
-- bucked for two minutes with no one aboard and gas 0 (player report 2026-11-29),
-- and the log could not say whether welded items or cables to it were behind it.
local JOLT_QUIET = 5
local lastJolt = {}
local function logJoltContext(key, actor, l, held)
    local attached, kinds = {}, {}
    actor:GetAttachedActors(attached, true, false)
    for _, x in ipairs(attached) do
        pcall(function()
            local a = x.get and x:get() or x
            if not a:IsValid() then return end
            local cls = a:GetClass():GetFName():ToString()
            kinds[cls] = (kinds[cls] or 0) + 1
        end)
    end
    local list = {}
    for cls, n in pairs(kinds) do list[#list + 1] = { cls = cls, n = n } end
    table.sort(list, function(a, b) return a.n > b.n end)
    local top = {}
    for i = 1, math.min(5, #list) do top[#top + 1] = list[i].cls .. " " .. list[i].n end
    local okP, power = pcall(require, "power")
    local okC, cables = false, nil
    if okP and power.cablesNear then okC, cables = pcall(power.cablesNear, l, 3000) end
    local okA, anch = pcall(function() return actor.AnchorsDropped end)
    local okM, mods = pcall(moduleAnchors, key, actor)
    log("båt %s: ryck börjar, fäst i skrovet %d (%s), %s, hållen %s, ankare %s (moduler %s), gas %.2f", key, #attached,
        table.concat(top, ", "), okC and cables or "kablar ?", tostring(held ~= nil), okA and tostring(anch) or "?",
        okM and mods or "?", control(actor, "GetThrottleActual"))
end

-- Between pull steps the held boat glides from the last pose to the new one, one step
-- behind; put at each step it moved in jerks five times a second. The other game gets
-- the same glided pose: sent the step target, its boat jumped at each step (2026-11-22).
local PULL_STEP = 0.2
local function heldPose(h)
    if not (h.px and h.pt and h.x) then return h.x, h.y, h.yaw end
    local f = math.min(1, (now() - h.pt) / PULL_STEP)
    return h.px + (h.x - h.px) * f, h.py + (h.y - h.py) * f, h.pyaw + wrap(h.yaw - h.pyaw) * f
end

local function sendState(key, actor, driving)
    local root = body(actor) or actor.RootComponent
    local l = root:K2_GetComponentLocation()
    local r = root:K2_GetComponentRotation()
    -- A held boat sends its held pose: read here, between the game's own move
    -- and the hold, it carried the waves (and the grinder's knocks) to the
    -- other game, whose boat shook while this one lay still (2026-11-18).
    local h = hold[key]
    if h then
        local x, y, yaw = heldPose(h)
        l = { X = x or l.X, Y = y or l.Y, Z = h.z }
        r = Rot(h.pitch, yaw or r.Yaw, h.roll)
    end
    -- The driven boat once jumped 90° to the left (2026-11-16); a big step in
    -- heading between two sends is logged with its time.
    local prev = lastSent[key]
    if driving and prev and math.abs(wrap(r.Yaw - prev.yaw)) > 15 and now() - prev.t < 0.5 then
        log("båt %s: kursen hoppade %.1f° på %.0f ms (%.1f -> %.1f), gas %.3f roder %.3f", key, wrap(r.Yaw - prev.yaw),
            (now() - prev.t) * 1000, prev.yaw, r.Yaw, control(actor, "GetThrottleActual"), control(actor, "GetSteeringActual"))
    end
    -- Stamped with the frame's time: the pose read here is the last frame's. By the
    -- clock at the call the speed of a boat at 9 m/s swung 60-500 cm/s back and forth
    -- every send and was logged as jolts (player report 2026-12-02, 0.2.30).
    local st = M.frameNow()
    -- When the host came back from 5.5 km away the hull read (0, 0) for one to a
    -- few seconds while the boat's level loaded again; sent, the guest's boat, the
    -- guest and everything on deck went to the world's origin: the guest's game
    -- crashed (2 of 3 trips), or sent the deck's loot as 164 drops and its
    -- furniture as gone (bench 2026-12-12). A step over 20 m is held back for a
    -- second, and for as long as the hull stands at the origin.
    if prev and not h then
        local dx, dy = l.X - prev.l.X, l.Y - prev.l.Y
        if dx * dx + dy * dy > 2000 * 2000 and (st - prev.t < 1 or (math.abs(l.X) < 500 and math.abs(l.Y) < 500)) then
            if not prev.heldBack then
                prev.heldBack = true
                log("båt %s: läget hoppade %.0f m på en bildruta (%.0f %.0f), skickas inte", key, math.sqrt(dx * dx + dy * dy) / 100, l.X, l.Y)
            end
            return
        end
    end
    local v, w = measure(key, l, r, st)
    -- tested 2026-11-17: with both players aboard the moored boat it jolts now
    -- and then (the quay jumps for the host). A sudden change of the hull's
    -- speed is logged with its time, to set against the other log lines.
    if prev and prev.v and now() - prev.t < 0.5 then
        local dx, dy, dz = v.X - prev.v.X, v.Y - prev.v.Y, v.Z - prev.v.Z
        local dv = math.sqrt(dx * dx + dy * dy + dz * dz)
        if dv > JOLT_SPEED then
            if now() - (lastJolt[key] or -100) > JOLT_QUIET then pcall(logJoltContext, key, actor, l, h) end
            lastJolt[key] = now()
            log("båt %s: ryck %.0f cm/s (%.0f %.0f %.0f) på %.0f ms, lutning %.1f/%.1f, gas %.2f", key, dv, dx, dy, dz,
                (st - prev.t) * 1000, RotP(r) or 0, r.Roll or 0, control(actor, "GetThrottleActual"))
        end
    end
    local okA, anch = pcall(function() return actor.AnchorsDropped end)
    net.send("boat", key, f1(l.X), f1(l.Y), f1(l.Z), string.format("%.2f", RotP(r) or 0), string.format("%.2f", r.Yaw or 0),
        string.format("%.2f", r.Roll or 0), f1(v.X), f1(v.Y), f1(v.Z), f1(w.Z), (okA and anch) and 1 or 0, driving and 1 or 0,
        string.format("%.3f", st), string.format("%.3f", control(actor, "GetThrottleActual")),
        string.format("%.3f", control(actor, "GetSteeringActual")), (h or (M.gameMoors and #M.linesOf(key) > 0)) and 1 or 0, modulesOrEmpty(key, actor))
end

local lastFollowLog = 0
local ANCHOR_STEADY = 1
local anchorHeld = {}       -- key -> { state, since }: remote[key] is a new table per message
local moduleHeld = {}       -- key -> module name -> { state, since, cmdAt }
local MODULE_ANCHOR_RETRY = 15

-- The sender's module anchors, each once it has kept its state ANCHOR_STEADY.
local function followModuleAnchors(key, actor, list)
    if not list or list == "" then return end
    local held = moduleHeld[key] or {}
    moduleHeld[key] = held
    local byName = {}
    for _, part in ipairs(findAnchors(key, actor)) do
        if part.module then byName[part.module:match("[^%.]+$")] = part end
    end
    for name, v in list:gmatch("([^,=]+)=(%d)") do
        local want = v == "1"
        local h = held[name]
        if not h or h.state ~= want then h = { state = want, since = now() } held[name] = h end
        local part = byName[name]
        -- Winding up takes about 12 s and the anchor reads as down meanwhile: called
        -- on every frame it lifted 606 times in 12 s (player report 30/11).
        if part and now() - h.since >= ANCHOR_STEADY and anchorDown(part) ~= want
            and (not h.cmdAt or now() - h.cmdAt >= MODULE_ANCHOR_RETRY) then
            h.cmdAt = now()
            local comp = StaticFindObject(part.module).VoyageAnchor
            if want then comp:DropAnchor() else comp:LiftAnchor() end
            log("båt %s: ankare %s %s som hos den andra", key, name:match("Anchor[%w_]*") or name, want and "ner" or "upp")
        end
    end
end

-- The follower plays the sender's motion back a little late, between two
-- known states stamped with the sender's clock, so arrival jitter never shows.
local RENDER_DELAY = 0.12
local clockOffset = {}     -- key -> local time minus sender time (smallest seen)

-- A game that hitches loses time on its clock, so the real offset grows and
-- the smallest one seen goes stale: playback ran up to 5 s ahead of every
-- received state and the boat froze and jumped (2026-11-15). The offset eases
-- up to the smallest delay among the buffered states instead.
local OFFSET_SLACK, OFFSET_RELAX = 0.02, 0.2
function M.relaxOffset(offset, buf, dt)
    local m
    for _, e in ipairs(buf) do if e.off and (not m or e.off < m) then m = e.off end end
    if m and m > offset + OFFSET_SLACK then return offset + math.min(m - offset - OFFSET_SLACK, OFFSET_RELAX * dt) end
    return offset
end

local function lerp(a, b, t) return a + (b - a) * t end
local function lerpAngle(a, b, t) return a + wrap(b - a) * t end

-- Course and position follow a straight line fitted to the last half second of
-- states, so the speed is even from frame to frame; uneven spacing of the
-- sender's states showed as jerks on everything aboard. Height and tilt,
-- which follow the waves, are interpolated.
local FIT_WINDOW = 0.6
local function fitLine(buf, renderT)
    local pts = {}
    for i = #buf, 1, -1 do
        if buf[i].st < renderT - FIT_WINDOW then break end
        pts[#pts + 1] = buf[i]
    end
    if #pts < 3 then return nil end
    local base = pts[#pts]
    -- A few states close together, read outside their span: a centimetre became metres
    -- (the boat jumped 28 m for the guest when its last line went, 2026-12-22).
    if pts[1].st - base.st < 0.15 or renderT < base.st then return nil end
    local n, st, stt = #pts, 0, 0
    local sx, sy, syaw, stx, sty, styaw = 0, 0, 0, 0, 0, 0
    for _, p in ipairs(pts) do
        local t = p.st - base.st
        local yaw = base.yaw + wrap(p.yaw - base.yaw)
        st, stt = st + t, stt + t * t
        sx, sy, syaw = sx + p.x, sy + p.y, syaw + yaw
        stx, sty, styaw = stx + t * p.x, sty + t * p.y, styaw + t * yaw
    end
    local den = n * stt - st * st
    if math.abs(den) < 1e-9 then return nil end
    local function at(s1, s2)
        local slope = (n * s2 - st * s1) / den
        local icpt = (s1 - slope * st) / n
        return icpt + slope * (renderT - base.st)
    end
    return at(sx, stx), at(sy, sty), at(syaw, styaw)
end

-- The frame hook runs a different time into each frame, but a frame is drawn
-- for the frame's own time: played back by the clock at the call, the guest's
-- boat moved with 30 % spread per drawn frame (4 % by the call; game build
-- 27024100, bench 2026-12-06, bat.lua). Playback uses the frame's start in the
-- mod's clock: the game's real time plus the smallest gap between the two.
-- The game's real time falls behind over hitches (about 150 ms per 10 s on the
-- guest); taken up in one step, the boat jumped 60 cm, so the gap glides up.
-- One local: the chunk is at Lua's limit of 200.
-- A frame counts at most 50 ms in the game's time. A game with many frames over that
-- lost time faster than the glide took it back, and every 2 s the debt passed RESET and
-- was paid in one step: the boat jumped 3 m (reports 20261227-0a19, -571f, -8899). What
-- such a frame did not count is added in that frame, where it belongs.
local FC = { SLEW = 0.05, RESET = 0.3, LONGEST = 0.049 }
function FC.update()
    local last = FC.t
    FC.t = nil
    if not (FC.gs and FC.gs:IsValid()) then FC.gs = StaticFindObject("/Script/Engine.Default__GameplayStatics") end
    local pc = localPC()
    if not (FC.gs and FC.gs:IsValid() and pc and pc:IsValid()) then return end
    local ok, rt = pcall(function() return FC.gs:GetRealTimeSeconds(pc) end)
    if not ok or type(rt) ~= "number" then return end
    -- The same map loaded again without the title screen in between (the game's own
    -- "continue from last save"): nothing was reset, and the guest's boat from its old
    -- save, 1.4 km away, went to the host (player report 2026-12-23).
    -- Only against a time read in the world itself: the title screen's clock runs too,
    -- and against that every normal load looked like a second one (bench 2026-12-24).
    if FC.rtInWorld and rt < FC.rt - 1 then M.restarted = true end
    FC.rtInWorld = M.inWorld
    local c = now()
    local gap = c - rt
    -- The game's real time starts again with each world; a long hitch is a jump anyway.
    if not FC.off or rt < FC.rt or gap > FC.off + FC.RESET then
        FC.off, FC.winMin, FC.prevMin, FC.winAt, FC.rt = gap, gap, gap, c, rt
    elseif rt - FC.rt >= FC.LONGEST and FC.wall then
        FC.off = math.min(gap, FC.off + math.max(0, (c - FC.wall) - (rt - FC.rt)))
    end
    if rt ~= FC.rt or not FC.wall then FC.wall = c end
    if gap < FC.winMin then FC.winMin = gap end
    if c - FC.winAt > 2 then FC.prevMin, FC.winMin, FC.winAt = FC.winMin, gap, c end
    if gap < FC.off then
        FC.off = gap
    else
        local target = math.min(FC.winMin, FC.prevMin)
        if target > FC.off then FC.off = FC.off + math.min(target - FC.off, FC.SLEW * (rt - FC.rt)) end
    end
    FC.rt = rt
    FC.t = rt + FC.off
    FC.prevT, FC.at = last, c
end
function FC.now() return FC.t or now() end
-- For main.lua's puppet: the frame's time, and the previous frame's for what a
-- pawn shows at the hook (it moves after the hook, in its own tick). Outside
-- the frame hook (menus, loading) the plain clock.
function M.frameNow()
    if FC.t and now() - FC.at < 0.1 then return FC.t end
    return now()
end
function M.prevFrameNow()
    if FC.prevT and now() - FC.at < 0.1 then return FC.prevT end
    return now()
end

local function sample(key, buf)
    local renderT = FC.now() - clockOffset[key] - RENDER_DELAY
    local r = M.rawSample(key, buf, renderT)
    -- A copy: the raw sample may be an entry of the buffer itself.
    local p = { x = r.x, y = r.y, z = r.z, pitch = r.pitch, yaw = r.yaw, roll = r.roll }
    -- Past the last pose only as far as rawSample goes: while the host's game hung
    -- in a load (1.7 s between sends) the line ran on 1.8 s, the boat drifted 13.5 m,
    -- snapped back, and the guest standing on it fell into the hull (bench 2026-12-12).
    local last = buf[#buf]
    local okF, x, y, yaw = pcall(fitLine, buf, last and math.min(renderT, last.st + 0.3) or renderT)
    if okF and x then p.x, p.y, p.yaw = x, y, yaw end
    return p
end

-- While the driver's game hangs, its boat stands still, but here it runs on along its
-- course until the next pose, which then lies up to 2 m behind: the boat was thrown back
-- (report 20261227-0a19). A pose off the course by more than OFF is reached gradually.
-- Longer than MAX is a real move.
M.ease = { OFF = 10, MAX = 600, TAU = 0.6 }
function M.eased(key, p, buf, t)
    local E = M.ease
    local last, first = buf[#buf], buf[#buf]
    for i = #buf - 1, 1, -1 do
        if buf[i].st < last.st - FIT_WINDOW then break end
        first = buf[i]
    end
    local span = last.st - first.st
    local vx, vy = 0, 0
    if span > 0.15 then vx, vy = (last.x - first.x) / span, (last.y - first.y) / span end
    local e = E[key]
    local dt = e and t - e.t
    if not e or math.abs(dt) > 1 then
        e = { ex = 0, ey = 0 }
        E[key] = e
    else
        local dx, dy = e.x + vx * dt - p.x, e.y + vy * dt - p.y
        local d = math.sqrt(dx * dx + dy * dy)
        local k = math.exp(-math.max(dt, 0) / E.TAU)
        e.ex, e.ey = e.ex * k, e.ey * k
        if d > E.MAX then e.ex, e.ey = 0, 0 elseif d > E.OFF then e.ex, e.ey = e.ex + dx, e.ey + dy end
    end
    e.x, e.y, e.t = p.x, p.y, t
    p.x, p.y = p.x + e.ex, p.y + e.ey
end

function M.rawSample(key, buf, renderT)
    local n = #buf
    for i = n - 1, 1, -1 do
        local a, b = buf[i], buf[i + 1]
        if a.st <= renderT and renderT <= b.st then
            local t = (renderT - a.st) / math.max(b.st - a.st, 0.001)
            return { x = lerp(a.x, b.x, t), y = lerp(a.y, b.y, t), z = lerp(a.z, b.z, t),
                pitch = lerpAngle(a.pitch, b.pitch, t), yaw = lerpAngle(a.yaw, b.yaw, t), roll = lerpAngle(a.roll, b.roll, t) }
        end
    end
    local last = buf[n]
    if n >= 2 and renderT > last.st then
        -- Late packets: carry on along the last motion for a moment.
        local prev = buf[n - 1]
        for i = n - 1, 1, -1 do
            prev = buf[i]
            if last.st - prev.st >= 0.04 then break end
        end
        local t = 1 + math.min(renderT - last.st, 0.3) / math.max(last.st - prev.st, 0.04)
        return { x = lerp(prev.x, last.x, t), y = lerp(prev.y, last.y, t), z = lerp(prev.z, last.z, t),
            pitch = last.pitch, yaw = lerpAngle(prev.yaw, last.yaw, t), roll = last.roll }
    end
    return last
end

-- The game's own boat movement would push the follower's boat every frame
-- against the mod; it is off while the peer controls the boat.
local movementOff = {}
-- The follower's boat keeps its own tick (ladders and other systems aboard
-- need it; with it off, nobody but the controller could climb). Instead the
-- boat ticks before the world time actor, whose tick moves it to the received
-- state, so the mod's placement is what each frame ends with.
local orderedBoats = {}
local function setOwnMovement(key, actor, on)
    if orderedBoats[key] then return end
    local ok, found = pcall(FindObjects, 0, "BP_PersistentWorldTime_C", "", 0, 0x10, false)
    local first = ok and found and found[1]
    if not (first and first:IsValid()) then return end
    orderedBoats[key] = true
    local okP, errP = pcall(function() first:AddTickPrerequisiteActor(actor) end)
    pcall(function() actor:SetActorTickEnabled(true) end)
    log("båt %s: tickar före världstiden (%s)", key, okP and "ok" or tostring(errP))
end

-- The throttle and rudder live in the boat pawn as the driver's accumulated
-- input, with no setter. Taking the helm, the mod holds the boat's own input
-- actions (through Enhanced Input injection) until this game's throttle and
-- rudder have reached the previous driver's.
local CATCHUP_SECONDS, CATCHUP_TOLERANCE = 6, 0.03
local catchup = {}          -- key -> { throttle, steer, untilT, path }

local function inputSubsystem()
    local ok, found = pcall(FindObjects, 0, "EnhancedInputLocalPlayerSubsystem", "", 0, 0x10, false)
    for _, sub in ipairs((ok and found) or {}) do
        if sub:IsValid() then return sub end
    end
end

local function press(sub, action)
    if action and action:IsValid() then
        sub:InjectInputVectorForAction(action, { X = 1, Y = 0, Z = 0 }, {}, {})
    end
end

local function runCatchup()
    for key, c in pairs(catchup) do
        local a = StaticFindObject(c.path)
        local pawn = localPC().Pawn
        local driving = a and a:IsValid() and pawn and pawn:IsValid() and pawn:GetAddress() == a:GetAddress()
        local thr, st = driving and control(a, "GetThrottleActual"), driving and control(a, "GetSteeringActual")
        local thrDone = driving and math.abs(thr - c.throttle) <= CATCHUP_TOLERANCE
        local stDone = driving and math.abs(st - c.steer) <= CATCHUP_TOLERANCE
        if not driving or (thrDone and stDone) or now() > c.untilT then
            log("båt %s: tar över klart (%s): gas %s mål %.3f, roder %s mål %.3f", key,
                not driving and "slutade köra" or (thrDone and stDone) and "nått" or "tiden slut",
                thr and string.format("%.3f", thr) or "-", c.throttle, st and string.format("%.3f", st) or "-", c.steer)
            catchup[key] = nil
        else
            local sub = inputSubsystem()
            if not sub then log("båt: hittar ingen Enhanced Input-subsystem") catchup[key] = nil return end
            if not thrDone then press(sub, thr < c.throttle and a.ThrottleForwardAction or a.ThrottleBackwardAction) end
            if not stDone then press(sub, st < c.steer and a.SteeringRightAction or a.SteeringLeftAction) end
        end
    end
end

-- Diagnosis: how far the boat has moved by itself since the mod last placed
-- it (its own tick runs in between), and how evenly the placed states move.
local drift = { at = 0, n = 0, sum = 0, max = 0, zMax = 0, yawMax = 0, setSum = 0, setMax = 0 }
local lastSet = {}
local function measureDrift(key, root, p)
    local l = root:K2_GetComponentLocation()
    local r = root:K2_GetComponentRotation()
    local t = now()
    local q = lastSet[key]
    if q and t - q.t < 0.2 then
        local d = math.sqrt((l.X - q.x) ^ 2 + (l.Y - q.y) ^ 2)
        drift.n = drift.n + 1
        drift.sum = drift.sum + d
        if d > drift.max then drift.max = d end
        local dz = math.abs(l.Z - q.z)
        if dz > drift.zMax then drift.zMax = dz end
        local dy = math.abs(wrap(r.Yaw - q.yaw))
        if dy > drift.yawMax then drift.yawMax = dy end
        local v = math.sqrt((p.x - q.x) ^ 2 + (p.y - q.y) ^ 2) / math.max(t - q.t, 0.001)
        drift.setSum = drift.setSum + v
        if v > drift.setMax then drift.setMax = v end
    end
    lastSet[key] = { t = t, x = p.x, y = p.y, z = p.z, yaw = p.yaw }
    if t - drift.at >= 5 then
        if drift.n > 0 then
            log("båt drift: %d bildrutor, egen förflyttning snitt %.2f max %.2f cm, höjd max %.2f cm, kurs max %.3f grader; lagd fart snitt %.0f max %.0f cm/s",
                drift.n, drift.sum / drift.n, drift.max, drift.zMax, drift.yawMax, drift.setSum / drift.n, drift.setMax)
        end
        drift = { at = t, n = 0, sum = 0, max = 0, zMax = 0, yawMax = 0, setSum = 0, setMax = 0 }
    end
end

M.teleport = true

-- Moves an actor without a SweepHitResult out parameter: UE4SS 3.0.1 keeps a
-- registry reference to the hit result table of every such call (about 1-5 KB
-- each, never freed); called every frame, the host's Lua memory grew by
-- 2.7 MB/s. K2_TeleportTo has no out parameter and placed boat, puppet and
-- shark exactly (2026-11-15); if it ever refuses, the old call is used.
local moveStats = { at = 0, n = 0, refused = 0, off = 0 }
-- K2_TeleportTo has no out parameter (UE4SS 3.0.1 leaked one per call) but
-- tests for a free spot: 3.75 ms per move of the loaded barge against 0.5 ms
-- for K2_SetActorLocationAndRotation, which no longer leaks in 4.x (bench
-- 2026-11-17). The guest moved the barge every frame and lost frames.
local noLeak = (function()
    local ok, major = pcall(function() return UE4SS.GetVersion() end)
    return ok and type(major) == "number" and major >= 4
end)()

function M.moveActor(a, loc, rot)
    if noLeak then
        a:K2_SetActorLocationAndRotation(loc, rot, false, {}, true)
        moveStats.n = moveStats.n + 1
        return
    end
    local ok, done = pcall(function() return a:K2_TeleportTo(loc, rot) end)
    local s = moveStats
    s.n = s.n + 1
    if not (ok and done) then
        s.refused = s.refused + 1
        if not s.who then pcall(function() s.who = a:GetClass():GetFName():ToString() end) end
        a:K2_SetActorLocationAndRotation(loc, rot, false, {}, true)
    elseif M.measure then
        local l = a:K2_GetActorLocation()
        local d = math.sqrt((l.X - loc.X) ^ 2 + (l.Y - loc.Y) ^ 2 + (l.Z - loc.Z) ^ 2)
        if d > s.off then s.off = d end
    end
    if now() - s.at >= 10 then
        if s.refused > 0 or s.off > 1 then
            log("flytt: %d, vägrade %d (t.ex. %s), största avvikelse %.1f cm", s.n, s.refused, tostring(s.who), s.off)
        end
        moveStats = { at = now(), n = 0, refused = 0, off = 0 }
    end
end

-- Per-frame measurements for the log (drift, smoothness); each costs game
-- calls every frame, so they are off unless a test turns them on.
M.measure = false
-- Moving the barge with everything on it is the mod's dearest call per frame
-- (about 1 ms), so an unchanged pose is skipped. The limits must stay tiny:
-- with 1 cm / 0.1 degree a bobbing boat moved in visible steps and the guest,
-- standing on it, saw the whole world jump (2026-11-15).
local SKIP_MOVE, SKIP_ANGLE = 0.02, 0.002
local lastPlaced = {}
local placedCount = { placed = 0, skipped = 0, stepMax = 150, turnMax = 12, teleport = 3000, capAt = 0 }
-- A step this big in one frame is a teleport, not driving: docking, a quest
-- change. Normal sailing is under 10 cm a frame in the reports.
local BOAT_JUMP_CM = 150
local lastJump = 0
-- The follower is put at the pose its playback time has reached, once per frame.
-- When that time leaps - a 360 ms frame, an offset reset - the put jumped 5 m in
-- one frame and the player on deck saw the boat fly (reports 2026-12-08). Such a
-- step is taken in pieces and the boat slides over; a real jump of the boat
-- (docking, a quest change) is more than placedCount.teleport and is put at once.

local function samePose(q, p)
    return q and math.abs(q.x - p.x) < SKIP_MOVE and math.abs(q.y - p.y) < SKIP_MOVE and math.abs(q.z - p.z) < SKIP_MOVE
        and math.abs(wrap(q.yaw - p.yaw)) < SKIP_ANGLE and math.abs(wrap(q.pitch - p.pitch)) < SKIP_ANGLE
        and math.abs(wrap(q.roll - p.roll)) < SKIP_ANGLE
end

local placedAt = {}         -- key -> last time the mod put the boat itself (follow or hold)

local function follow(key, actor, s)
    local buf = s.buf
    if not buf or #buf == 0 or not clockOffset[key] then return end
    placedAt[key] = now()
    setOwnMovement(key, actor, false)
    -- A boat moored in the other game: the hull's physics off here too. With it on,
    -- this copy drifted between frames and was put back half the frames, and the
    -- moored boat shook for this player (2026-11-19).
    if s.held or M.riding(key) then
        setHullPhysics(key, actor, false, true)
    elseif hulls[key] then
        setHullPhysics(key, actor, true, nil, true)
    end
    local t = now()
    clockOffset[key] = M.relaxOffset(clockOffset[key], buf, t - (s.relaxedAt or t))
    s.relaxedAt = t
    local p = sample(key, buf)
    local renderT = FC.now() - clockOffset[key] - RENDER_DELAY
    M.eased(key, p, buf, renderT)
    local q0 = placedCount.prevRaw
    if q0 then
        if renderT == q0.rt then
            placedCount.sameT = (placedCount.sameT or 0) + 1
        elseif p.z == q0.z then
            placedCount.flat = (placedCount.flat or 0) + 1
            if renderT > buf[#buf].st then placedCount.late = (placedCount.late or 0) + 1 end
        end
    end
    placedCount.prevRaw = { rt = renderT, z = p.z }
    placedCount.ahead = math.max(placedCount.ahead or -1e9, renderT - buf[#buf].st)
    -- An unchanged pose is only skipped while the boat is still where it was
    -- put: a moored, held boat sends the same pose for minutes, and the
    -- follower's own boat drifted off meanwhile (2026-11-18).
    local q = lastPlaced[key]
    if q then
        local root = body(actor) or actor.RootComponent
        local cl, cr = root:K2_GetComponentLocation(), root:K2_GetComponentRotation()
        if math.abs(cl.X - q.x) > 1 or math.abs(cl.Y - q.y) > 1 or math.abs(cl.Z - q.z) > 1
            or math.abs(wrap((RotP(cr) or 0) - q.pitch)) > 0.1 or math.abs(wrap((cr.Roll or 0) - q.roll)) > 0.1
            or math.abs(wrap((cr.Yaw or 0) - q.yaw)) > 0.1 then
            lastPlaced[key] = nil
        end
    end
    if not samePose(lastPlaced[key], p) then
        -- Told before the hull moves: the cables on it are dragged along and
        -- whip for a moment otherwise (user 2026-12-07).
        local was = lastPlaced[key]
        if was and now() - lastJump > 1 then
            local step = math.max(math.abs(was.x - p.x), math.abs(was.y - p.y), math.abs(was.z - p.z))
            if step > BOAT_JUMP_CM then
                lastJump = now()
                log("båt %s: hopp %.0f cm, kablarna hålls stilla", key, step)
                local e = {}
                for i = math.max(1, #buf - 5), #buf do
                    e[#e + 1] = string.format("%.3f:%.0f,%.0f,%.0f", buf[i].st - renderT, buf[i].x - was.x, buf[i].y - was.y, buf[i].z - was.z)
                end
                log("båt %s: till %.0f,%.0f,%.0f, senaste lägena (s från nu:x,y,z från förra) %s", key, p.x - was.x, p.y - was.y, p.z - was.z, table.concat(e, " "))
                if M.onJump then pcall(M.onJump) end
            end
        end
        if was then
            local dx, dy, dz = p.x - was.x, p.y - was.y, p.z - was.z
            local d = math.sqrt(dx * dx + dy * dy + dz * dz)
            if d > placedCount.stepMax and d <= placedCount.teleport then
                local k = placedCount.stepMax / d
                p.x, p.y, p.z = was.x + dx * k, was.y + dy * k, was.z + dz * k
                if now() - placedCount.capAt > 1 then
                    placedCount.capAt = now()
                    log("båt %s: steg %.0f cm togs i %d cm, spelningen hackade", key, d, placedCount.stepMax)
                end
            end
            local dyaw = wrap(p.yaw - was.yaw)
            if math.abs(dyaw) > placedCount.turnMax and math.abs(dyaw) <= 120 then
                p.yaw = was.yaw + (dyaw > 0 and placedCount.turnMax or -placedCount.turnMax)
            end
        end
        local hull = body(actor)
        if M.measure then pcall(measureDrift, key, hull or actor.RootComponent, p) end
        local loc, rot = { X = p.x, Y = p.y, Z = p.z }, Rot(p.pitch, p.yaw, p.roll)
        if hull then
            hull:K2_SetWorldLocationAndRotation(loc, rot, false, {}, M.teleport)
            -- The follower's hull has no motion of its own: something pulling
            -- it here (a data cable plugged in, 2026-11-18) built up speed
            -- under the teleports, the boat shook and could fly off once
            -- this game took over.
            stillBody(actor)
        else
            M.moveActor(actor, loc, rot)
        end
        lastPlaced[key] = p
        placedCount.placed = placedCount.placed + 1
        local q = placedCount.prev
        if q then
            local m = placedCount
            m.dPos = math.max(m.dPos or 0, math.abs(q.x - p.x), math.abs(q.y - p.y), math.abs(q.z - p.z))
            m.dAng = math.max(m.dAng or 0, math.abs(wrap(q.yaw - p.yaw)), math.abs(wrap(q.pitch - p.pitch)), math.abs(wrap(q.roll - p.roll)))
        end
        placedCount.prev = p
    else
        placedCount.skipped = placedCount.skipped + 1
    end
    -- Also when the placement is skipped: a still boat at the quay skips every
    -- frame, and an anchor dropped there was never held (bench 2026-11-30).
    local okA, errA = pcall(holdAnchors, key, actor)
    if not okA and not s.anchorErr then s.anchorErr = true log("båt %s: ankarhållning: %s", key, tostring(errA)) end
    if os.time() - lastFollowLog >= 10 then
        lastFollowLog = os.time()
        log("båt %s: följer, %d lägen, klockskillnad %.3f, deras gas %s roder %s, placerad %d hoppad %d, största steg %.2f cm %.3f grader", key, #buf, clockOffset[key],
            tostring(s.throttle), tostring(s.steer), placedCount.placed, placedCount.skipped, placedCount.dPos or 0, placedCount.dAng or 0)
        log("båt %s: samma tid %d, samma höjd %d (varav efter sista läget %d), längst före sista läget %.3f s", key,
            placedCount.sameT or 0, placedCount.flat or 0, placedCount.late or 0, placedCount.ahead or 0)
        placedCount = { placed = 0, skipped = 0, prevRaw = placedCount.prevRaw,
            stepMax = placedCount.stepMax, turnMax = placedCount.turnMax, teleport = placedCount.teleport, capAt = placedCount.capAt }
    end
    -- Only a state the sender has kept for ANCHOR_STEADY: a flag flipping every
    -- second there sent these anchors up and down with it (player report 29/11).
    local h = anchorHeld[key]
    if not h or h.state ~= s.anchors then h = { state = s.anchors, since = now() } anchorHeld[key] = h end
    if now() - h.since >= ANCHOR_STEADY and (s.anchors ~= s.anchorsSeen or now() - (s.anchorsAt or 0) > 0.5) then
        s.anchorsSeen, s.anchorsAt = s.anchors, now()
        local okA, anch = pcall(function() return actor.AnchorsDropped end)
        if okA and anch ~= s.anchors then
            if s.anchorsLogged ~= s.anchors then log("båt %s: ankare %s", key, s.anchors and "ner" or "upp") end
            s.anchorsLogged = s.anchors
            if s.anchors then actor:DropAnchors() else actor:LiftAnchors() end
        end
    end
    local okM, errM = pcall(followModuleAnchors, key, actor, s.anchorMods)
    if not okM and not s.modErr then s.modErr = true log("båt %s: modulankare: %s", key, tostring(errM)) end
end

-- Moored, the boat lies still (user 2026-11-18: in singleplayer it hardly
-- moves at the quay; in co-op it rode the waves). The game that moves the boat
-- holds it every frame while a mooring line is plugged at both ends (power.lua
-- sets M.moored), and the game's lines never move it themselves: let free with
-- the height held, they pressed the hull into the quay until it was thrown out
-- (2026-11-19). The user's rules (2026-11-19): one line, the boat stops riding
-- the waves and is pulled in slowly; a second line, it is pulled for 10 s more
-- and then locked; with one let go, the other pulls again. The mod does the
-- pulling, toward the quay ends of the taut lines, with the hull's physics off.
-- The other game follows the held boat as usual.
M.moored = false
-- Test bench (kajmatning.lua): leave the moored boat to the game alone, as in singleplayer.
M.native = false
-- The game that moves the boat lets its own lines moor it, as in singleplayer
-- (meigrafd's fork, 0.3.32, docs/mooring-by-the-game.md there). Held by the mod
-- (hull physics off, pulled and locked), the game saved lines stretched past
-- their snap length or off their sockets, and the save loaded with the boat
-- drifting free. The hull keeps its physics; its angular damping is raised
-- while a line is in, so it still lies calm (M.calmHull). false: the old hold.
M.gameMoors = true
local REST_TAU = 3
-- The game's own lines in singleplayer pull 12.7 m in 90 s (14 cm/s); the user
-- wanted it faster (28 felt the same, 2026-11-19).
local PULL_SPEED = 50
-- With two lines the boat is drawn until it has lain still LOCK_STILL s, then locked
-- (user 2026-11-22: locked once it no longer moves). A fixed 30 s before; sliding 15 m
-- along the quay took 28. TWO_LINE_SECONDS is only the outer limit.
local TWO_LINE_SECONDS = 120
local LOCK_STILL = 3
local RELEASE_GRACE = 2
-- A line pulls until the hull reaches the quay, as in singleplayer, whatever the game
-- has reeled in: it reels slower than the mod pulls, the line went slack after 6 s and
-- the boat stopped askew before any corner reached the quay (2026-11-19).
local PULL_MIN_SPAN = 200
-- power.lua: the mooring lines plugged at both ends (sockets and length), and their paths.
M.mooringLines = ""
M.mooringCables = {}

-- Each line holds only its own boat (the Surface Runner, 2026-12-11): with one list
-- for all, a line on the barge held every boat the mod knew, the Runner too wherever
-- it lay, and it could not be driven while the barge was moored. A line belongs to
-- the boat its socket's actor hangs on or lies in the level instance of; failing
-- that, to the boat nearest a line end within ML.reach. In a block of its own: the
-- main chunk is at Lua's limit of 200 locals.
do
local ML = { reach = 4000, owner = {}, by = {}, from = nil, at = 0 }

function ML.boatOf(owner)
    for _ = 1, 6 do
        if not (owner and owner:IsValid()) then return nil end
        local name = owner:GetFullName()
        for key, b in pairs(boats) do
            if key:sub(1, 2) == "id" and b:IsValid() and (b:GetAddress() == owner:GetAddress()
                or name:find(b:GetFName():ToString() .. "LevelInstance", 1, true)) then
                return key
            end
        end
        owner = owner:GetAttachParentActor()
    end
end

function ML.onVehicle(owner)
    local vc = StaticFindObject("/Script/Voyage.VoyageVehiclePawn")
    local nc = StaticFindObject("/Script/Voyage.VoyageNPCBaseCharacter")
    if not (vc and vc:IsValid() and nc and nc:IsValid()) then return false end
    for _ = 1, 6 do
        if not (owner and owner:IsValid()) then return false end
        if owner:IsA(vc) or owner:IsA(nc) then return true end
        owner = owner:GetAttachParentActor()
    end
    return false
end

-- A line from the boat to a jet ski, gyro or another boat is a tow, not a mooring:
-- counted as one, the barge got angular damping 20 and would not turn with the
-- jet ski tied on (Zanek 2026-12-20). A shark on the line locked the boat the same way
-- (player log 2026-12-22).
function ML.lineBoat(path)
    local c = StaticFindObject(path)
    if not (c and c:IsValid()) then return nil end
    local found, moving = nil, 0
    for _, conn in ipairs({ c.ConnectorMeshA, c.ConnectorMeshB }) do
        local ok, key, veh = pcall(function()
            local s = c:GetSocket(conn)
            if not (s and s:IsValid()) then return nil, false end
            local o = s:GetOwner()
            return ML.boatOf(o), ML.onVehicle(o)
        end)
        if ok and (key or veh) then moving = moving + 1 end
        if ok and key and not found then found = key end
    end
    if moving >= 2 then return nil end
    if found then return found end
    local best, bd
    for _, e in ipairs({ c.SphereA:K2_GetComponentLocation(), c.SphereB:K2_GetComponentLocation() }) do
        for key, b in pairs(boats) do
            if key:sub(1, 2) == "id" and b:IsValid() then
                local l = b:K2_GetActorLocation()
                local d = (e.X - l.X) ^ 2 + (e.Y - l.Y) ^ 2
                if d < ML.reach ^ 2 and (not bd or d < bd) then best, bd = key, d end
            end
        end
    end
    return best
end

function M.linesOf(key)
    if ML.from ~= M.mooringCables or now() - ML.at > 1 then
        ML.from, ML.at, ML.by = M.mooringCables, now(), {}
        for _, path in ipairs(M.mooringCables) do
            local o = ML.owner[path]
            if not o or now() - o.at > 5 then
                local ok, k = pcall(ML.lineBoat, path)
                o = { key = ok and k or false, at = now() }
                ML.owner[path] = o
            end
            if o.key then
                ML.by[o.key] = ML.by[o.key] or {}
                table.insert(ML.by[o.key], path)
            end
        end
    end
    return ML.by[key] or {}
end
end

-- Pulled in as in singleplayer (user 2026-11-19): each taut line drags its socket
-- toward its quay end and the boat follows as a rigid body. Where a point of the
-- hull would reach the quay it stops, and the boat turns about it until a second
-- point touches: a corner first, then the boat swings in straight. Traced from the
-- hull's outline (Hull_Hull_Geo, measured 2026-11-19: x -2178..2491, y -791..784 in
-- the boat's frame) at two heights below the bulwark. Before, only the sockets were
-- traced, and a corner went into the quay and was thrown out at release.
local MAX_TURN = 3          -- degrees per second
local QUAY_CLEAR = 60       -- cm kept between hull and quay
local QUAY_BACKOFF = 15     -- cm/s off the quay while a line draws the boat along it
local HULL_POINTS = {}
for _, x in ipairs({ -2170, -1900, -1600, -1300, -950, -600, -250, 100, 450, 800, 1150, 1500, 1850, 2200, 2480 }) do
    HULL_POINTS[#HULL_POINTS + 1] = { x = x, y = 784, nx = 0, ny = 1 }
    HULL_POINTS[#HULL_POINTS + 1] = { x = x, y = -791, nx = 0, ny = -1 }
end
for _, y in ipairs({ -700, -350, 0, 350, 700 }) do
    HULL_POINTS[#HULL_POINTS + 1] = { x = 2491, y = y, nx = 1, ny = 0 }
    HULL_POINTS[#HULL_POINTS + 1] = { x = -2178, y = y, nx = -1, ny = 0 }
end
-- The quay is uneven: at some points it was seen only high up (0..450), and the stern
-- went in between the first sampled points (2026-11-19).
local HULL_HEIGHTS = { -450, -150, 150, 400 }
local traceColor = { R = 0, G = 0, B = 0, A = 0 }

-- The taut lines: { bx, by (socket), vx, vy (its pull) }.
local function tautLines(actor, paths)
    local bl = actor.RootComponent:K2_GetComponentLocation()
    local out = {}
    for _, path in ipairs(paths) do
        local c = StaticFindObject(path)
        if c and c:IsValid() then
            local a, b = c.SphereA:K2_GetComponentLocation(), c.SphereB:K2_GetComponentLocation()
            local boatEnd, quayEnd = a, b
            if (b.X - bl.X) ^ 2 + (b.Y - bl.Y) ^ 2 < (a.X - bl.X) ^ 2 + (a.Y - bl.Y) ^ 2 then boatEnd, quayEnd = b, a end
            local sx, sy = quayEnd.X - boatEnd.X, quayEnd.Y - boatEnd.Y
            local span = math.sqrt(sx * sx + sy * sy)
            if span > PULL_MIN_SPAN then
                out[#out + 1] = { bx = boatEnd.X, by = boatEnd.Y, vx = sx / span * PULL_SPEED, vy = sy / span * PULL_SPEED }
            end
        end
    end
    return out
end

-- Turn (rad/s) the lines give about a point, averaged over the lines.
local function turnAbout(lines, px, py)
    local w = 0
    for _, ln in ipairs(lines) do
        local rx, ry = ln.bx - px, ln.by - py
        local r2 = rx * rx + ry * ry
        if r2 > 100 * 100 then w = w + (rx * ln.vy - ry * ln.vx) / r2 end
    end
    local lim = math.rad(MAX_TURN)
    return math.max(-lim, math.min(lim, w / #lines))
end

-- The boat's own parts are separate actors in its level instance: the stern face's
-- trace hit the rudder, and the boat could never move astern along the quay (user
-- 2026-11-22, lines put farther aft did not draw it). Things fastened to the boat
-- (the puppet, welded crates) are not the quay either.
local function hitsOwnBoat(actor, o, ownPrefix)
    local isOwn = false
    pcall(function()
        local c = (o.OutHit or o).Component:get()
        if c:GetFullName():find(ownPrefix, 1, true) then isOwn = true return end
        local owner = c:GetOwner()
        local parent = owner and owner:IsValid() and owner:GetAttachParentActor()
        if parent and parent:IsValid() and parent:GetAddress() == actor:GetAddress() then isOwn = true end
    end)
    return isOwn
end

-- Hull points that would reach the quay with this motion (v of the root, w rad/s)
-- over dt; skipNear: a pivot whose neighbours are not tested.
local function blockedPoints(actor, cx, cy, yaw, vx, vy, w, dt, skipNear)
    local ownPrefix = actor:GetFName():ToString() .. "LevelInstance"
    local ksl = StaticFindObject("/Script/Engine.Default__KismetSystemLibrary")
    local kml = StaticFindObject("/Script/Engine.Default__KismetMathLibrary")
    local tf = actor:GetTransform()
    local cs, sn = math.cos(math.rad(yaw)), math.sin(math.rad(yaw))
    local out = {}
    for _, p in ipairs(HULL_POINTS) do
        local wp = kml:TransformLocation(tf, { X = p.x, Y = p.y, Z = 0 })
        local near = skipNear and (wp.X - skipNear.x) ^ 2 + (wp.Y - skipNear.y) ^ 2 < 300 * 300
        local pvx, pvy = vx - w * (wp.Y - cy), vy + w * (wp.X - cx)
        local nx, ny = cs * p.nx - sn * p.ny, sn * p.nx + cs * p.ny
        local sp = math.sqrt(pvx * pvx + pvy * pvy)
        -- Moving clearly outward only: a point sliding along the quay is not stopped by it.
        if not near and sp > 0.01 and pvx * nx + pvy * ny > 0.1 * sp then
            local len = sp * dt + QUAY_CLEAR
            for _, hz in ipairs(HULL_HEIGHTS) do
                local from = kml:TransformLocation(tf, { X = p.x, Y = p.y, Z = hz })
                local to = { X = from.X + pvx / sp * len, Y = from.Y + pvy / sp * len, Z = from.Z }
                local o = {}
                local ok, hit = pcall(function()
                    return ksl:LineTraceSingle(actor, from, to, 0, false, {}, 0, o, true, traceColor, traceColor, 0)
                end)
                if ok and hit == true and not hitsOwnBoat(actor, o, ownPrefix) then
                    out[#out + 1] = { x = wp.X, y = wp.Y, px = p.x, py = p.y, nx = nx, ny = ny }
                    break
                end
            end
        end
    end
    return out
end

-- One step of the pull: returns dx, dy, dyaw (degrees) and what happened.
local function pullStep(actor, h, dt, paths)
    local lines = tautLines(actor, paths)
    if #lines == 0 then return nil, "för korta" end
    local cx, cy = h.x, h.y
    local vx, vy = 0, 0
    for _, ln in ipairs(lines) do vx, vy = vx + ln.vx, vy + ln.vy end
    vx, vy = vx / #lines, vy / #lines
    local w = #lines >= 2 and turnAbout(lines, cx, cy) or 0
    local hits = blockedPoints(actor, cx, cy, h.yaw, vx, vy, w, dt)
    if #hits == 0 then return vx * dt, vy * dt, math.deg(w * dt), "drar" end
    -- Against the quay the hull is only stopped going into it: the pull along the
    -- quay slides the boat on (a line far aft drew it back along the quay, user
    -- 2026-11-19), while the lines turn it about the touching point.
    local p = hits[1]
    local along = vx * -p.ny + vy * p.nx
    local tx, ty = -p.ny * along, p.nx * along
    if math.abs(along) < 2 then tx, ty = 0, 0 end
    local wp = turnAbout(lines, p.x, p.y)
    if math.abs(wp) < math.rad(0.05) then wp = 0 end
    -- Swung in flat against the quay (user 2026-11-22): with the bow on the quay and
    -- the stern line pulling, the boat lay at 45 degrees ("ligger an vid 1150/784"),
    -- since the lines' own turn about the touching point was blocked. Turn about it
    -- the way that brings the far end of the touching side toward the quay, whatever
    -- the lines pull, until that end touches too.
    local farX = p.px > 150 and -2170 or 2480
    local q = StaticFindObject("/Script/Engine.Default__KismetMathLibrary"):TransformLocation(actor:GetTransform(),
        { X = farX, Y = p.py, Z = 0 })
    local rx, ry = q.X - p.x, q.Y - p.y
    local toQuay = -ry * p.nx + rx * p.ny
    -- Only for a point on a side: touching with the bow or stern face, no side lies to the quay yet.
    local bx, by = 0, 0
    if tx ~= 0 or ty ~= 0 then bx, by = tx - p.nx * QUAY_BACKOFF, ty - p.ny * QUAY_BACKOFF end
    local wa = math.abs(p.py) > 780 and (toQuay >= 0 and 1 or -1) * math.rad(MAX_TURN) or 0
    local tries = {
        { wa, tx, ty, "glider och vrids in" },
        { wa, 0, 0, "vrids in" },
        { wp, tx, ty, "glider och vrider" },
        { 0, tx, ty, "glider" },
        { wp, 0, 0, "vrider" },
        -- A line put farther along the quay did not move the boat (user 2026-11-22): the
        -- hull lay within QUAY_CLEAR of the quay all along, so sliding was blocked too. It
        -- slides off the quay a little while the line draws it along.
        { 0, bx, by, "glider ut längs kajen" },
    }
    for _, t in ipairs(tries) do
        local tw, sx, sy, what = t[1], t[2], t[3], t[4]
        if tw ~= 0 or sx ~= 0 or sy ~= 0 then
            local mvx, mvy = sx - tw * (cy - p.y), sy + tw * (cx - p.x)
            if #blockedPoints(actor, cx, cy, h.yaw, mvx, mvy, tw, dt, p) == 0 then
                return mvx * dt, mvy * dt, math.deg(tw * dt), string.format("%s vid %.0f/%.0f", what, p.px, p.py)
            end
        end
    end
    return nil, string.format("ligger an mot kajen vid %.0f/%.0f", p.px, p.py)
end

-- After the hold lets go the hull gets physics back; a hull left touching the
-- quay was thrown out (2026-11-19). Its speed is capped for a few seconds.
-- The cap rises from SOFT_SPEED/SOFT_SPIN to the _END values over SOFT_SECONDS, so the
-- boat goes off slowly instead of jumping once the cap ended (user 2026-11-22).
local SOFT_SECONDS, SOFT_SPEED, SOFT_SPIN = 8, 30, 3
local SOFT_SPEED_END, SOFT_SPIN_END = 150, 10
local soft = {}             -- key -> time the cap ends

-- Anchors (user 2026-11-19): up while any mooring line is in and never set again
-- meanwhile, and up when the boat is given throttle. Done in the game that moves
-- the boat; the other mirrors its anchors. Kept up 30 s after the release too until
-- 2026-11-21, against anchors that fell by themselves (the stowed ones, now started
-- again at rest): it lifted every press of the anchor button in that time. The
-- throttle lifts them only as it is given, so an anchor dropped under way stays down.
local ANCHOR_THROTTLE, ANCHOR_RETRY = 0.05, 2
local anchorLiftAt, throttleOn = {}, {}

-- Each anchor module has its own state (VoyageAnchor.AnchorDropped): one dropped
-- at the module left the boat's AnchorsDropped false, and the rule never saw it.
-- Moored, an anchor fell again within 2 s after every lift for an hour and the
-- guest's anchors went up and down in step (player report 29/11; not repeated on
-- the bench, where one lift held). After ANCHOR_FIGHT lifts inside ANCHOR_FIGHT_SPAN
-- the rule leaves the anchors alone for ANCHOR_REST seconds.
local ANCHOR_FIGHT, ANCHOR_FIGHT_SPAN, ANCHOR_REST = 4, 20, 120
local liftTimes, anchorRestUntil = {}, {}

local function keepAnchorsUp(key, actor, why)
    if now() - (anchorLiftAt[key] or -100) < ANCHOR_RETRY then return end
    if why == "förtöjd" and now() < (anchorRestUntil[key] or -100) then return end
    local lifted, what = 0, {}
    local ok, down = pcall(function() return actor.AnchorsDropped end)
    if ok and down then
        pcall(function() actor:LiftAnchors() end)
        lifted = lifted + 1
        what[#what + 1] = "båten"
    end
    for i, part in ipairs(findAnchors(key, actor)) do
        pcall(function()
            local m = part.module and StaticFindObject(part.module)
            local comp = m and m:IsValid() and m.VoyageAnchor
            if comp and comp:IsValid() and comp.AnchorDropped then
                comp:LiftAnchor()
                lifted = lifted + 1
                what[#what + 1] = "ankare " .. i
            end
        end)
    end
    if lifted > 0 then
        anchorLiftAt[key] = now()
        log("båt %s: ankarna upp (%s, %s)", key, why, table.concat(what, ", "))
        local list = liftTimes[key] or {}
        list[#list + 1] = now()
        while #list > 0 and now() - list[1] > ANCHOR_FIGHT_SPAN do table.remove(list, 1) end
        liftTimes[key] = list
        if #list >= ANCHOR_FIGHT then
            anchorRestUntil[key] = now() + ANCHOR_REST
            liftTimes[key] = {}
            log("båt %s: ankaret faller igen efter varje lyft, lämnas i %d s", key, ANCHOR_REST)
        end
    end
end

-- A world saved moored with an anchor down loads that way: the rule above lifted the
-- anchor as soon as the world loaded (issue #4 point 9, bench log 2026-12-05 "ankarna
-- upp (förtöjd, båten)" at load). Seen within LOAD_DECIDE s of the boat's first rule
-- pass, the saved anchors stay as they are until the lines are let go.
local LOAD_DECIDE = 60
local firstRuleAt, loadHold = {}, {}
local function anyAnchorDown(key, actor)
    local ok, down = pcall(function() return actor.AnchorsDropped end)
    if ok and down then return true end
    for _, part in ipairs(findAnchors(key, actor)) do
        if part.module and anchorDown(part) then return true end
    end
    return false
end

local function anchorRules(key, actor)
    local okS, errS = pcall(stowRaisedAnchors, key, actor, hold[key] ~= nil)
    if not okS then log("båt %s: ankarstuvning: %s", key, tostring(errS)) end
    firstRuleAt[key] = firstRuleAt[key] or now()
    if #M.linesOf(key) > 0 then
        if loadHold[key] == nil and now() - firstRuleAt[key] < LOAD_DECIDE then
            local okD, down = pcall(anyAnchorDown, key, actor)
            loadHold[key] = okD and down or false
            if loadHold[key] then log("båt %s: laddad förtöjd med ankaret nere, ankaret ligger kvar", key) end
        end
        if not loadHold[key] and not M.gameMoors then keepAnchorsUp(key, actor, "förtöjd") end
    elseif loadHold[key] then
        loadHold[key] = false
    end
    local on = math.abs(control(actor, "GetThrottleActual")) > ANCHOR_THROTTLE
    -- Only throttle given in this session: a boat saved with the lever forward had its
    -- anchors lifted as soon as the world loaded (issue #4 point 9, 2026-12-05).
    if on and throttleOn[key] == false and #M.linesOf(key) == 0 then
        anchorLiftAt[key] = nil
        keepAnchorsUp(key, actor, "gas")
    end
    throttleOn[key] = on
end

-- While moored the raised anchors are fastened to their spools with physics off.
-- At release the game gave them physics again while still fastened, and they flew
-- off at 40-100 m/s on their cables: the hull was jerked 5-30 m/s in random
-- directions and rolled to 28 degrees (bench 2026-11-21, 38 jolts, then 2). They
-- are loosened and started again at rest under the spool, once per release.
local restartAnchors = {}   -- key -> true until the first frame after the release
local function restartRaisedAnchors(key)
    local kml = StaticFindObject("/Script/Engine.Default__KismetMathLibrary")
    local n = 0
    for _, part in ipairs(anchorParts[key] or {}) do
        local a, r = StaticFindObject(part.anchor), StaticFindObject(part.root)
        if a and a:IsValid() and r and r:IsValid() and not anchorDown(part) then
            local pa = a:GetAttachParent()
            if pa and pa:IsValid() and pa:GetAddress() == r:GetAddress() then a:K2_DetachFromComponent(1, 1, 1, false) end
            a:SetSimulatePhysics(false)
            a:K2_SetWorldTransform(kml:ComposeTransforms(ANCHOR_IN_ROOT, r:K2_GetComponentToWorld()), false, {}, true)
            local cable = part.cable and StaticFindObject(part.cable)
            if cable and cable:IsValid() then pcall(function() cable:Reset() end) end
            a:SetSimulatePhysics(true)
            a:SetPhysicsLinearVelocity(ZERO, false, FName("None"))
            a:SetPhysicsAngularVelocityInDegrees(ZERO, false, FName("None"))
            n = n + 1
        end
    end
    return n
end

local function softRelease()
    for key, untilT in pairs(soft) do
        local actor = boats[key]
        -- body() is throttled while the hull does not simulate, so right after the
        -- release it came back nil and the cap was dropped at once (2026-11-21).
        local live = actor and actor:IsValid() and now() < untilT
        local b = live and body(actor)
        if not live then
            soft[key] = nil
        elseif restartAnchors[key] and #M.linesOf(key) == 0 then
            restartAnchors[key] = nil
            local okA, nA = pcall(restartRaisedAnchors, key)
            log("båt %s: uppdragna ankare lossade och i vila under spolen: %s", key, tostring(nA))
        end
        if b then
            local f = math.max(0, math.min(1, 1 - (untilT - now()) / SOFT_SECONDS))
            local capV = SOFT_SPEED + (SOFT_SPEED_END - SOFT_SPEED) * f
            local capW = SOFT_SPIN + (SOFT_SPIN_END - SOFT_SPIN) * f
            local v = b:GetPhysicsLinearVelocity(FName("None"))
            local s = math.sqrt(v.X * v.X + v.Y * v.Y + v.Z * v.Z)
            if s > capV then
                local k = capV / s
                b:SetPhysicsLinearVelocity({ X = v.X * k, Y = v.Y * k, Z = v.Z * k }, false, FName("None"))
            end
            local a = b:GetPhysicsAngularVelocityInDegrees(FName("None"))
            local sa = math.sqrt(a.X * a.X + a.Y * a.Y + a.Z * a.Z)
            if sa > capW then
                local k = capW / sa
                b:SetPhysicsAngularVelocityInDegrees({ X = a.X * k, Y = a.Y * k, Z = a.Z * k }, false, FName("None"))
            end
        end
    end
end

-- here: taken over from the other game, which held the boat at exactly this pose;
-- the resting height kept from before is stale then.
local function startHold(key, actor, here)
    local root = actor.RootComponent
    local l = root:K2_GetComponentLocation()
    local s = not here and rest[key]
    local r = root:K2_GetComponentRotation()
    -- Held upright: the average tilt taken while the boat bobbed (during
    -- loading) left it standing askew (2026-11-18).
    local h = { z = s and s.z or l.Z, pitch = 0, roll = 0, x = l.X, y = l.Y, yaw = r.Yaw, lines = 0 }
    hold[key] = h
    setOwnMovement(key, actor, true)
    -- Off while moored, as on 18/11: with it on, the reeling lines built up force
    -- against the hull put back every frame, it knocked on the quay and lost health,
    -- and let go it was thrown off (2026-11-19). Back on at release.
    stillBody(actor)
    setHullPhysics(key, actor, false, true)
    log("båt %s: förtöjd, höjd %.0f och lutning %.1f/%.1f hålls (nu %.0f, %.1f/%.1f)", key, h.z, h.pitch, h.roll,
        l.Z, RotP(r) or 0, r.Roll or 0)
    return h
end

local function updateHold(key, actor, driving)
    local root = actor.RootComponent
    local l = root:K2_GetComponentLocation()
    if not M.native then
        local okA, errA = pcall(anchorRules, key, actor)
        if not okA then log("båt %s: ankarreglerna: %s", key, tostring(errA)) end
    end
    -- A line moved to another bollard leaves the boat without lines for a moment; let
    -- go and taken again, the hull got physics back each time and was knocked (2026-11-19).
    local lines = M.linesOf(key)
    local moored = #lines > 0
    if M.gameMoors then
        local okC, errC = pcall(M.calmHull, key, actor, moored)
        if not okC then log("båt %s: lugnet: %s", key, tostring(errC)) end
        if not moored then
            M.resetLevel(key)
        elseif not driving then
            local okL, errL = pcall(M.levelLoaded, key, actor)
            if not okL then log("båt %s: upprätningen: %s", key, tostring(errL)) end
        end
    end
    local h0 = hold[key]
    if h0 and not M.native and not moored then
        h0.zeroSince = h0.zeroSince or now()
        if now() - h0.zeroSince < RELEASE_GRACE then return end
    elseif h0 then
        h0.zeroSince = nil
    end
    -- Driving does not let go (user 2026-11-21): in singleplayer the boat stays
    -- put while a line is in. Released, the hull got physics against taut lines
    -- and was thrown about (12 m/s, 27 degrees, 1.3 m too deep). Only when every
    -- line is out does the boat go, driven or not.
    if not moored or M.native or M.gameMoors then
        if hold[key] then
            hold[key] = nil
            setHullPhysics(key, actor, true)
            -- The hull search waits 2 s while the hull does not simulate: found only then,
            -- the cap missed the first seconds, when the boat jumped off (2026-11-22).
            bodySearch[actor:GetAddress()] = nil
            stillBody(actor)
            soft[key] = now() + SOFT_SECONDS
            restartAnchors[key] = true
            log("båt %s: förtöjning släppt, vågorna tar båten igen (farten begränsas %d s)", key, SOFT_SECONDS)
        end
        local r = root:K2_GetComponentRotation()
        local pitch, roll = RotP(r) or 0, r.Roll or 0
        local s = rest[key]
        if not s then
            rest[key] = { z = l.Z, pitch = pitch, roll = roll, t = now() }
            return
        end
        local k = math.min(1, (now() - s.t) / REST_TAU)
        s.t = now()
        s.z = s.z + (l.Z - s.z) * k
        s.pitch = s.pitch + wrap(pitch - s.pitch) * k
        s.roll = s.roll + wrap(roll - s.roll) * k
        return
    end
    local h = hold[key] or startHold(key, actor, false)
    -- Taken over at the quay the hull search was still throttled, the hull kept
    -- simulating against the quay and lost health in that game only (2026-11-21).
    if not hulls[key] then setHullPhysics(key, actor, false, true) end
    local count = #lines
    if count ~= h.lines then
        if count >= 2 and h.lines < 2 then h.twoSince = now() end
        if count < 2 then h.twoSince = nil end
        h.lines, h.locked, h.stillSince = count, nil, nil
        log("båt %s: %d förtöjningslinor, %s", key, count,
            count >= 2 and "drar in tills den ligger still och låser sedan" or "drar in långsamt")
    end
    local pulling = count == 1 or (h.twoSince ~= nil and not h.locked and now() - h.twoSince < TWO_LINE_SECONDS)
    if not pulling then
        if not pulling and h.ux then log("båt %s: låst vid kajen (%.0f %.0f)", key, h.x, h.y) end
        h.ux, h.pt = nil, nil
        return
    end
    -- Five steps a second, each tracing up to 80 lines along the hull: at ten the mod
    -- took 12 ms a tick while pulling and the game lagged (user 2026-11-22). holdAll
    -- glides the boat between steps.
    if h.pt and now() - h.pt < PULL_STEP then return end
    local dt = math.min(now() - (h.pt or now()), 0.4)
    h.pt = now()
    h.px, h.py, h.pyaw = h.x, h.y, h.yaw
    local okP, dx, dy, dyaw, what = pcall(pullStep, actor, h, dt, lines)
    if not okP then
        if not h.pullErr then h.pullErr = true log("båt %s: dragningen: %s", key, tostring(dx)) end
        return
    end
    if not dx then what = dy end
    local state = what:gsub(" vid .*", "")
    if state ~= h.state then
        h.state = state
        log("båt %s: linorna: %s", key, what)
    end
    h.ux = dx ~= nil or nil
    if dx then h.x, h.y, h.yaw = h.x + dx, h.y + dy, h.yaw + dyaw end
    if count >= 2 then
        local moving = dx ~= nil and dt > 0 and (math.sqrt(dx * dx + dy * dy) / dt > 5 or math.abs(dyaw) / dt > 0.2)
        if moving then
            h.stillSince = nil
        else
            h.stillSince = h.stillSince or now()
            if now() - h.stillSince >= LOCK_STILL then h.locked = true end
        end
    end
end

-- Calm at the quay with the game's own mooring: the hull's angular damping
-- raised while a line is in (user 2026-11-18: moored, the boat lies still), put
-- back when the last line is out or the other game moves the boat. Read back
-- each second: the game may put its own value back. From meigrafd's fork
-- (boat.lua calmHull, ANGULAR 20; 4 was too weak).
do
local CALM = { ANGULAR = 20, CHECK = 1 }
local calm = {}             -- key -> { b = hull, ang = damping before, t, told }

local function restore(key, c, why)
    calm[key] = nil
    if c.b:IsValid() and c.ang < CALM.ANGULAR then pcall(function() c.b:SetAngularDamping(c.ang) end) end
    log("båt %s: lugnet slut (%s), vinkeldämpning %.2f igen", key, why, c.ang)
end

function M.calmHull(key, actor, want)
    local c = calm[key]
    if c and not c.b:IsValid() then c, calm[key] = nil, nil end
    if want and not c then
        local b = body(actor)
        if not b then return end
        local ang = b:GetAngularDamping()
        if type(ang) ~= "number" then return end
        if ang < CALM.ANGULAR then b:SetAngularDamping(CALM.ANGULAR) end
        calm[key] = { b = b, ang = ang, t = now() }
        log("båt %s: förtöjd av spelets linor, lugnad (vinkeldämpning %.2f -> %.2f)", key, ang, math.max(ang, CALM.ANGULAR))
    elseif want and now() - c.t >= CALM.CHECK then
        c.t = now()
        local ang = c.b:GetAngularDamping()
        if type(ang) == "number" and ang < CALM.ANGULAR - 0.01 then
            c.b:SetAngularDamping(CALM.ANGULAR)
            if not c.told then
                c.told = true
                log("båt %s: vinkeldämpningen var %.2f igen, satt till %.2f", key, ang, CALM.ANGULAR)
            end
        end
    elseif c and not want then
        restore(key, c, "ingen lina")
    end
end

-- Loaded moored, the line that came plugged in with the save held the boat at 4 degrees
-- of roll: neither a longer line nor no damping changed it, and the same line did not
-- plug in again. Levelled once with the line in, it lay level, and the cargo came along
-- in small steps (bench 2026-12-21/22). Only a steady list, not a swing in a storm.
-- Lines taken during the session pull it askew too (6 degrees, user 2026-12-24), and a
-- levelled boat was back at 3 degrees within a minute (bench), so it goes on while moored.
local LEVEL = { MIN = 2, STEADY = 3, WINDOW = 60, STEADY_LATE = 8, STEP = 0.1, DONE = 0.2 }
local level = {}            -- key -> { from, since, sign, going, n, times }

function M.resetLevel(key) if key then level[key] = nil else level = {} end end

function M.levelLoaded(key, actor)
    local s = level[key]
    if not s then s = { from = now(), times = 0 } level[key] = s end
    local r = actor:K2_GetActorRotation()
    local roll = r.Roll or 0
    if not s.going then
        local sign = roll > 0 and 1 or -1
        if math.abs(roll) < LEVEL.MIN or s.sign ~= sign then s.sign, s.since = sign, now() return end
        if now() - s.since < (now() - s.from > LEVEL.WINDOW and LEVEL.STEADY_LATE or LEVEL.STEADY) then return end
        s.going, s.n = roll, 0
    end
    s.n = s.n + 1
    if math.abs(roll) <= LEVEL.DONE or s.n > 100 then
        s.times = s.times + 1
        if s.times <= 3 or s.times % 20 == 0 then
            log("båt %s: låg snett förtöjd (%.1f grader), upprätad till %.1f på %d steg (gång %d)", key, s.going, roll, s.n, s.times)
        end
        s.going, s.sign = nil, nil
        return
    end
    local step = math.min(LEVEL.STEP, math.abs(roll))
    M.moveActor(actor, actor:K2_GetActorLocation(), Rot(RotP(r) or 0, r.Yaw or 0, roll + (roll < 0 and step or -step)))
end

function M.calmSweep()
    for key, c in pairs(calm) do
        if not c.b:IsValid() then calm[key] = nil
        elseif M.peerControls(key) then restore(key, c, "den andra styr båten") end
    end
end
end

local function holdAll()
    pcall(M.calmSweep)
    for key, h in pairs(hold) do
        local actor = boats[key]
        if actor and actor:IsValid() and not M.peerControls(key) then
            local x, y, yaw = heldPose(h)
            placedAt[key] = now()
            M.moveActor(actor, { X = x, Y = y, Z = h.z }, Rot(h.pitch, yaw, h.roll))
            stillBody(actor)
        else
            -- The other game took the moored boat: this one follows, and a follower keeps
            -- its hull's physics (turned on at a later take-over, the boat threw itself about).
            -- Not while still moored: the follower turns it off again for a held boat, and the
            -- second on against the quay shook the boat at each handover (2026-11-22);
            -- follow() turns it on when the other game lets go.
            if actor and actor:IsValid() and #M.linesOf(key) == 0 then
                pcall(setHullPhysics, key, actor, true)
                pcall(stillBody, actor)
            end
            hold[key] = nil
        end
    end
end

-- A boat that starts moving itself after being placed by the mod (taken over
-- from the other game, or let go by the mooring hold) rolled to 60 degrees
-- within 3 s and sank (guest 2026-11-18 09:14, likely the capsizing at the
-- quay 2026-11-17 too). The game moving the boat never lets it lean further
-- than this; in singleplayer it hardly leans at all.
-- At full throttle the bow rides at 10-11 degrees, and a 10 degree limit held
-- it down every frame: the boat shook and climbed into the air (2026-11-18).
-- Only for TILT_WINDOW seconds after the mod last put the boat: a lowered net
-- pitches the boat past 25 degrees in the game's own play, and levelling it every
-- few frames made it buck for minutes, alone in the world (player report 30/11).
local MAX_TILT = 25
local TILT_WINDOW = 15
local tiltLog = { at = 0, n = 0, worst = 0 }

local function limitTilt()
    for key, actor in pairs(boats) do
        if not M.native and not hold[key] and key:sub(1, 2) == "id" and actor:IsValid() and not M.peerControls(key)
            and now() - (placedAt[key] or -100) < TILT_WINDOW then
            local root = actor.RootComponent
            local r = root:K2_GetComponentRotation()
            local pitch, roll = RotP(r) or 0, r.Roll or 0
            if math.abs(pitch) > MAX_TILT or math.abs(roll) > MAX_TILT then
                setOwnMovement(key, actor, true)
                local worst = math.max(math.abs(pitch), math.abs(roll))
                tiltLog.n = tiltLog.n + 1
                if worst > tiltLog.worst then tiltLog.worst = worst end
                -- Upright, not held at the limit: kept at 25 degrees the boat stayed tipped
                -- (2026-11-19). Until that day pitch read as 0 here, which levelled it by accident.
                M.moveActor(actor, root:K2_GetComponentLocation(), Rot(0, r.Yaw or 0, 0))
                stillBody(actor)
            end
        end
    end
    if tiltLog.n > 0 and now() - tiltLog.at >= 5 then
        log("båt: lutningsgränsen tog %d bildrutor, värst %.1f°", tiltLog.n, tiltLog.worst)
        tiltLog = { at = now(), n = 0, worst = 0 }
    end
end

-- The boat the local player drives, from the tick: looking it up every frame
-- cost several game calls.
local tickMyKey



-- Following runs about 60 times a second, extrapolating between the 20 Hz
-- updates, so a kinematic boat glides instead of jumping.
local function followAll()
    for key, s in pairs(remote) do
        local actor = boats[key]
        if key ~= tickMyKey and M.peerControls(key) and now() - s.t <= 1.0 and actor and actor:IsValid() then
            do
                local ok, err = pcall(follow, key, actor, s)
                if not ok then log("båt-följ-fel: %s", tostring(err)) remote[key] = nil end
            end
        end
    end
end

-- Following runs once per rendered frame, from the world time actor's tick,
-- and the local player's pawn, its movement and the controller are made to
-- tick after that actor: moved later in the frame, the boat was a frame ahead
-- of the camera and everything on it seemed to lag. A timer loop does not keep
-- step with the frames; it stays as a fallback until the hook has fired.
local FRAME_HOOK = "/Game/Blueprints/BP_PersistentWorldTime.BP_PersistentWorldTime_C:ReceiveTick"
local orderedPawn

local function orderTicks()
    local pc = localPC()
    local pawn = pc and pc.Pawn
    if not (pawn and pawn:IsValid()) then return end
    if orderedPawn == pawn:GetAddress() then return end
    local ok, found = pcall(FindObjects, 0, "BP_PersistentWorldTime_C", "", 0, 0x10, false)
    local first = ok and found and found[1]
    if not (first and first:IsValid()) then return end
    orderedPawn = pawn:GetAddress()
    local done = {}
    for name, fn in pairs({
        pawn = function() pawn:AddTickPrerequisiteActor(first) end,
        -- At the wheel, and while a pawn is swapped, both are missing or stale: the
        -- call threw and put an error into the report log per boat (0.2.44).
        movement = function()
            local mv = pawn.CharacterMovement
            if mv and mv:IsValid() then mv:AddTickPrerequisiteActor(first) end
        end,
        controller = function() pc:AddTickPrerequisiteActor(first) end,
        camera = function()
            local cam = pc.PlayerCameraManager
            if cam and cam:IsValid() then cam:AddTickPrerequisiteActor(first) end
        end,
    }) do
        local okF = pcall(fn)
        done[#done + 1] = name .. (okF and " ok" or " -")
    end
    log("båt: tickordning för %s: %s", pawn:GetClass():GetFName():ToString(), table.concat(done, ", "))
end
local lastFrame, frameHookAt = -1, -100
-- Smoothness check: how evenly the saved boat moves from frame to frame
-- (speed per frame compared with the average), logged every 5 s.
local smooth = { n = 0, sum = 0, dev = 0, maxDev = 0, at = 0 }
local lastPos, lastPosT
local function measureFrame(t)
    for key, b in pairs(boats) do
        if key:sub(1, 2) == "id" and b:IsValid() then
            local l = b:K2_GetActorLocation()
            if lastPos and lastPosT and t > lastPosT then
                local v = math.sqrt((l.X - lastPos.X) ^ 2 + (l.Y - lastPos.Y) ^ 2) / (t - lastPosT)
                smooth.n = smooth.n + 1
                smooth.sum = smooth.sum + v
                local avg = smooth.sum / smooth.n
                local d = math.abs(v - avg)
                smooth.dev = smooth.dev + d
                if d > smooth.maxDev then smooth.maxDev = d end
            end
            lastPos, lastPosT = { X = l.X, Y = l.Y }, t
            break
        end
    end
    if t - smooth.at >= 5 then
        if smooth.n > 0 and smooth.sum / smooth.n > 50 then
            log("båt jämnhet: %d bildrutor/5 s, fart %.0f cm/s, avvikelse snitt %.0f max %.0f cm/s (%s)",
                smooth.n, smooth.sum / smooth.n, smooth.dev / smooth.n, smooth.maxDev, frameHookAt > 0 and "krok" or "loop")
        end
        smooth = { n = 0, sum = 0, dev = 0, maxDev = 0, at = t }
    end
end

-- Diagnosis of the lag on the follower: frame times, the mod's own time per
-- frame, and how much the local player moves relative to the boat.
local partCost = {}
local diag = { at = 0, frames = 0, maxDt = 0, slow = 0, luaMax = 0, luaSum = 0, relMax = 0, base = "-" }
local lastRel
local function diagnose(t, dt, luaMs)
    diag.frames = diag.frames + 1
    if dt > diag.maxDt then diag.maxDt = dt end
    if dt > 0.025 then diag.slow = diag.slow + 1 end
    diag.luaSum = diag.luaSum + luaMs
    if luaMs > diag.luaMax then diag.luaMax = luaMs end
    if M.measure then pcall(function()
        local pawn = localPC().Pawn
        for key, b in pairs(boats) do
            if key:sub(1, 2) == "id" and b:IsValid() then
                local rel = UEHelpers.GetKismetMathLibrary():InverseTransformLocation(b:GetTransform(), pawn:K2_GetActorLocation())
                if lastRel then
                    local d = math.sqrt((rel.X - lastRel.X) ^ 2 + (rel.Y - lastRel.Y) ^ 2 + (rel.Z - lastRel.Z) ^ 2)
                    if d > diag.relMax and d < 500 then diag.relMax = d end
                end
                lastRel = { X = rel.X, Y = rel.Y, Z = rel.Z }
                break
            end
        end
        local mb = pawn.BasedMovement.MovementBase
        diag.base = (mb and mb:IsValid()) and (mb:GetOwner():GetClass():GetFName():ToString() .. "/" .. mb:GetFName():ToString()) or "ingen"
    end) end
    if t - diag.at >= 5 then
        if diag.at > 0 then M.fps = diag.frames / (t - diag.at) end
        if diag.frames > 0 then
            log("diagnos: %d bildrutor, längsta %.0f ms, %d över 25 ms, mod %.2f ms snitt %.2f max per bildruta, gubbe mot båt max %.1f cm/bildruta, bas %s, %s",
                diag.frames, diag.maxDt * 1000, diag.slow, diag.luaSum / diag.frames, diag.luaMax, diag.relMax, diag.base,
                next(remote) and "följer" or "styr")
            -- ms per frame: 0 diagnose, 1 smoothness measure, 2 boat follow, 3.. callbacks in order added
            local p = {}
            for i = 0, #partCost do p[#p + 1] = string.format("%d:%.2f", i, (partCost[i] or 0) * 1000 / diag.frames) end
            log("bildrutedelar ms: %s", table.concat(p, " "))
        end
        partCost = {}
        diag = { at = t, frames = 0, maxDt = 0, slow = 0, luaMax = 0, luaSum = 0, relMax = 0, base = diag.base }
    end
end

-- Airborne on a boat (the user 2026-11-22: walking over items on the deck of a moving
-- boat slid the character backwards at the boat's speed). In the air the engine lets
-- go of the base and keeps the base's velocity, but that is zero for the hull the mod
-- places every frame (follower) and for pieces fastened without physics (both games):
-- every jump or step off an item left the character behind, 2.6 m per jump at 5 m/s
-- on the bench. While falling after standing on a boat the mod carries the character
-- with the boat's movement each frame, and the engine's own velocity hand-over is off
-- while based on a boat so it is not counted twice where the hull does move.
local MOVE_WALKING, MOVE_FALLING = 1, 3
local CARRY_MAX_DIST = 3000
local carry = { key = nil, loc = nil, rot = nil, frames = 0, dist = 0 }
local impartFor, impartOn, carryFailed

local function endCarry()
    if carry.frames > 5 then
        log("luftburen på båten: %d bildrutor, buren %.0f cm", carry.frames, carry.dist)
    end
    carry.key, carry.frames, carry.dist = nil, 0, 0
end

local function boatUnder(pawn)
    local base = pawn.BasedMovement.MovementBase
    if not (base and base:IsValid()) then return nil end
    local owner = base:GetOwner()
    for _ = 1, 5 do
        if not (owner and owner:IsValid()) then return nil end
        if M.isBoat(owner) then return owner end
        owner = owner:GetAttachParentActor()
    end
end

local function setImpart(cm, addr, on)
    if impartFor == addr and impartOn == on then return end
    impartFor, impartOn = addr, on
    cm.bImpartBaseVelocityX, cm.bImpartBaseVelocityY, cm.bImpartBaseVelocityZ = on, on, on
end

-- On the stairs of a boat the other player drives (report 20261226-56b3). On a hull with
-- physics the engine moves the character along only after the physics step, so the hull,
-- placed before his own step, had its stairs inside him and pushed him down again every
-- frame; and with the hull's physics on he stuck on the way down whatever moved him. While
-- he is on sloping floor under way the hull is without physics, and the mod carries him
-- with the boat in the frame it is placed and tells the engine that is done
-- (OldBaseLocation/OldBaseQuat). Only there: a hull that gets physics back when someone
-- takes the wheel threw the boat about (2026-11-19), so not all the time on board, and
-- LINGER is shorter than the way from the stairs to the wheel: taken over with it off, the
-- boat leapt 3 m (bench 2026-12-27, trapptag.lua).
M.ride = { SLOPE = 0.95, SPEED = 100, LINGER = 1, JUMP = 200, AHEAD = 50, EVERY = 0.1, looked = 0 }

function M.riding(key)
    local ride = M.ride
    return ride.key == key and now() - ride.at < ride.LINGER
end

function M.ride.yaw(q)
    return math.deg(math.atan(2 * (q.W * q.Z + q.X * q.Y), 1 - 2 * (q.Y * q.Y + q.Z * q.Z)))
end

-- A slow walker (crouched, heavy load) is held at the foot of the stairs and never gets
-- onto the slope, so it is also looked for just ahead of his feet, the way he walks.
function M.ride.ahead(pawn, cm)
    local ride, t = M.ride, now()
    if t - ride.looked < ride.EVERY then return false end
    ride.looked = t
    local a = cm:GetCurrentAcceleration()
    local d = math.sqrt(a.X ^ 2 + a.Y ^ 2)
    if d < 1 then return false end
    local l = pawn:K2_GetActorLocation()
    local x, y, foot = l.X + a.X / d * ride.AHEAD, l.Y + a.Y / d * ride.AHEAD, l.Z - pawn.CapsuleComponent:GetScaledCapsuleHalfHeight()
    local hit, col = {}, { R = 0, G = 0, B = 0, A = 0 }
    local found = StaticFindObject("/Script/Engine.Default__KismetSystemLibrary"):LineTraceSingle(pawn, { X = x, Y = y, Z = foot + 60 },
        { X = x, Y = y, Z = foot - 60 }, 0, false, {}, 0, hit, true, col, col, 0)
    local n = found and hit.ImpactNormal
    return n and n.Z > 0.6 and n.Z < ride.SLOPE
end

function M.carryOnStairs(pawn, cm, key)
    local ride, s = M.ride, remote[key]
    if not (s and s.v and M.peerControls(key)) then ride.key = nil return end
    if s.v.X ^ 2 + s.v.Y ^ 2 > ride.SPEED ^ 2 and (cm.CurrentFloor.HitResult.ImpactNormal.Z < ride.SLOPE or ride.ahead(pawn, cm)) then
        ride.key, ride.at = key, now()
    end
    if not (M.riding(key) and hulls[key]) then return end
    local kml = UEHelpers.GetKismetMathLibrary()
    local tr = pawn.BasedMovement.MovementBase:K2_GetComponentToWorld()
    local tl, tq, sc, ol, oq = tr.Translation, tr.Rotation, tr.Scale3D, cm.OldBaseLocation, cm.OldBaseQuat
    if math.abs(tl.X - ol.X) + math.abs(tl.Y - ol.Y) + math.abs(tl.Z - ol.Z) > ride.JUMP then return end
    local scale = { X = sc.X, Y = sc.Y, Z = sc.Z }
    local old = { Translation = { X = ol.X, Y = ol.Y, Z = ol.Z }, Rotation = { X = oq.X, Y = oq.Y, Z = oq.Z, W = oq.W }, Scale3D = scale }
    local new = { Translation = { X = tl.X, Y = tl.Y, Z = tl.Z }, Rotation = { X = tq.X, Y = tq.Y, Z = tq.Z, W = tq.W }, Scale3D = scale }
    local at = kml:TransformLocation(new, kml:InverseTransformLocation(old, pawn:K2_GetActorLocation()))
    local turn = wrap(ride.yaw(new.Rotation) - ride.yaw(old.Rotation))
    pawn:K2_SetActorLocation(at, false, {}, true)
    if math.abs(turn) > 0.0001 then
        local r = pawn:K2_GetActorRotation()
        pawn:K2_SetActorRotation(Rot(RotP(r) or 0, r.Yaw + turn, r.Roll), true)
        local pc = localPC()
        local c = pc:GetControlRotation()
        pc:SetControlRotation(Rot(RotP(c) or 0, c.Yaw + turn, c.Roll))
    end
    cm.OldBaseLocation, cm.OldBaseQuat = new.Translation, new.Rotation
end

local function carryAirborne()
    local pawn = localPC().Pawn
    if not (pawn and pawn:IsValid()) or M.isBoat(pawn) then endCarry() return end
    local cm = pawn.CharacterMovement
    if not (cm and cm:IsValid()) then endCarry() return end
    local mode = cm.MovementMode
    local addr = pawn:GetAddress()
    if mode == MOVE_WALKING then
        local b = boatUnder(pawn)
        setImpart(cm, addr, b == nil)
        endCarry()
        if b then
            local key = keyOf(b)
            M.carryOnStairs(pawn, cm, key)
            carry.key, carry.loc, carry.rot = key, b:K2_GetActorLocation(), b:K2_GetActorRotation()
        end
        return
    end
    if mode ~= MOVE_FALLING or not carry.key then endCarry() return end
    local b = M.find(carry.key)
    if not b then endCarry() return end
    local kml = UEHelpers.GetKismetMathLibrary()
    local one = { X = 1, Y = 1, Z = 1 }
    local old = kml:MakeTransform(carry.loc, carry.rot, one)
    local l, r = b:K2_GetActorLocation(), b:K2_GetActorRotation()
    local p = pawn:K2_GetActorLocation()
    local rel = kml:InverseTransformLocation(old, p)
    if math.abs(rel.X) > CARRY_MAX_DIST or math.abs(rel.Y) > CARRY_MAX_DIST then endCarry() return end
    local dest = kml:TransformLocation(kml:MakeTransform(l, r, one), rel)
    carry.loc, carry.rot = l, r
    pawn:K2_SetActorLocation(dest, true, {}, false)
    carry.frames = carry.frames + 1
    carry.dist = carry.dist + math.sqrt((dest.X - p.X) ^ 2 + (dest.Y - p.Y) ^ 2)
end

-- After loading, from shortly after the other player came in until the player first moved,
-- the character crept over the deck at 20-28 cm/s in both games with velocity and input 0
-- (user, bench 2026-12-21; the cause inside the game is not known). Its movement component
-- paused for 2 s (0.5 and 1 s were too short) put it back where it had stood and the creeping did not return.
do
local LS = { EVERY = 0.5, MIN = 8, MAX = 60, PAUSES = { 2, 2, 3 }, SETTLE = 4, n = 0, hits = 0, at = -100 }

function M.resetCreep() LS.done, LS.paused, LS.rel, LS.n, LS.hits, LS.at = nil, nil, nil, 0, 0, -100 end

function M.stopCreep()
    if LS.done then return end
    local t = now()
    if LS.paused then
        if t < LS.till then return end
        if LS.paused:IsValid() then LS.paused:SetComponentTickEnabled(true) end
        -- It glides back to its place at up to 60 cm/s: not counted as creeping.
        LS.paused, LS.rel, LS.hits, LS.at = nil, nil, 0, t + LS.SETTLE
        return
    end
    if t - LS.at < LS.EVERY then return end
    local dt = t - LS.at
    LS.at = t
    local pawn = localPC().Pawn
    if not (pawn and pawn:IsValid()) or M.isBoat(pawn) then LS.rel = nil return end
    local cm = pawn.CharacterMovement
    if not (cm and cm:IsValid()) or cm.MovementMode ~= MOVE_WALKING then LS.rel = nil return end
    local a = cm:GetCurrentAcceleration()
    if math.abs(a.X) + math.abs(a.Y) > 1 then LS.done = true return end
    local b = boatUnder(pawn)
    if not b then LS.rel = nil return end
    local rel = UEHelpers.GetKismetMathLibrary():InverseTransformLocation(b:GetTransform(), pawn:K2_GetActorLocation())
    local last = LS.rel
    LS.rel = { X = rel.X, Y = rel.Y }
    if not last then return end
    local speed = math.sqrt((rel.X - last.X) ^ 2 + (rel.Y - last.Y) ^ 2) / dt
    LS.hits = speed > LS.MIN and speed < LS.MAX and LS.hits + 1 or 0
    if LS.hits < 2 then return end
    LS.n = LS.n + 1
    local pause = LS.PAUSES[LS.n]
    if not pause then LS.done = true log("gubben glider fortfarande över däcket efter %d pauser, ger upp", LS.n - 1) return end
    cm:SetComponentTickEnabled(false)
    LS.paused, LS.till = cm, t + pause
    log("gubben gled över däcket av sig själv (%.0f cm/s), rörelsen pausad %.1f s", speed, pause)
end
end

-- Other modules that move things every frame (npc.lua).
local frameCallbacks = {}
function M.addFrame(fn) frameCallbacks[#frameCallbacks + 1] = fn end

-- Trap (2026-11-19): the boat this game moves jolted while the guest drove, never
-- while the host did. When its tilt jumps by more than TRAP_DEG in a frame, every
-- actor with collision near the hull is logged, to see what pushed it.
M.trap = true
local TRAP_DEG, TRAP_GAP, TRAP_MAX = 8, 2, 15
local trapLast, trapAt = {}, -100
local KSL = "/Script/Engine.Default__KismetSystemLibrary"

local function trapLog(key, actor, jump)
    trapAt = now()
    local root = actor.RootComponent
    local c = root:K2_GetComponentLocation()
    local found = {}
    local ok, err = pcall(function()
        StaticFindObject(KSL):SphereOverlapActors(actor, c, 2500, { 0, 1, 2, 3, 4, 5, 6 }, StaticFindObject("/Script/Engine.Actor"), { actor }, found)
    end)
    if not ok then log("fälla: sökningen gick inte: %s", tostring(err)) return end
    local kml = StaticFindObject("/Script/Engine.Default__KismetMathLibrary")
    local rows = {}
    for _, e in ipairs(found) do
        pcall(function()
            local a = e.get and e:get() or e
            if not (a and a:IsValid()) then return end
            local cls = a:GetClass():GetFName():ToString()
            if cls:find("^BP_Module") or cls:find("^BP_Attachment") then return end
            local att = a:GetAttachParentActor()
            if att and att:IsValid() and att:GetAddress() == actor:GetAddress() then
                local rp = a.RootComponent
                if not (rp and rp:IsValid() and rp:IsSimulatingPhysics(FName("None"))) and not a:GetClass():GetFName():ToString():find("SkeletalMeshActor", 1, true) then return end
            end
            local l = a:K2_GetActorLocation()
            local rel = kml:InverseTransformLocation(actor:GetTransform(), l)
            local sim = false
            pcall(function() sim = a.RootComponent:IsSimulatingPhysics(FName("None")) end)
            rows[#rows + 1] = { d = math.sqrt(rel.X ^ 2 + rel.Y ^ 2 + rel.Z ^ 2),
                s = string.format("%s %.0f/%.0f/%.0f%s", a:GetClass():GetFName():ToString(), rel.X, rel.Y, rel.Z, sim and " fysik" or "") }
        end)
    end
    table.sort(rows, function(x, y) return x.d < y.d end)
    local list = {}
    for i = 1, math.min(TRAP_MAX, #rows) do list[#list + 1] = rows[i].s end
    log("fälla: båt %s hoppade %.1f° på en bildruta (%s styr); %d aktörer nära: %s", key, jump,
        M.peerControls(key) and "den andra" or "jag", #rows, table.concat(list, "; "))
end

local function trap()
    for key, actor in pairs(boats) do
        if key:sub(1, 2) == "id" and actor:IsValid() and not M.peerControls(key) then
            local r = actor.RootComponent:K2_GetComponentRotation()
            local p, ro = r.pitch or r.Pitch or 0, r.Roll or 0
            local last = trapLast[key]
            if last then
                local jump = math.max(math.abs(wrap(p - last.p)), math.abs(wrap(ro - last.r)))
                if jump > TRAP_DEG and now() - trapAt > TRAP_GAP then trapLog(key, actor, jump) end
            end
        else
            trapLast[key] = nil
        end
    end
end

-- After the tilt limit, so its own levelling is not taken for a jolt.
local function trapStore()
    for key, actor in pairs(boats) do
        if key:sub(1, 2) == "id" and actor:IsValid() then
            local r = actor.RootComponent:K2_GetComponentRotation()
            trapLast[key] = { p = r.pitch or r.Pitch or 0, r = r.Roll or 0 }
        end
    end
end

local function onFrame(fromHook)
    if fromHook then frameHookAt = now() elseif now() - frameHookAt < 0.5 then return end
    -- Without the hook the world may be gone before the tick has seen it and reset the modules.
    if not fromHook and M.levelName() ~= "VoyageWorld2" then return end
    local t = now()
    if t == lastFrame then return end
    local dt = t - lastFrame
    lastFrame = t
    pcall(FC.update)
    if M.restarted then return end
    local c0 = os.clock()
    if M.measure then pcall(measureFrame, t) end
    local c1 = os.clock()
    if next(catchup) then
        local okC, errC = pcall(runCatchup)
        if not okC then log("båt-inställningsfel: %s", tostring(errC)) catchup = {} end
    end
    local ok, err = pcall(followAll)
    if next(hold) then
        local okH, errH = pcall(holdAll)
        if not okH then log("båt-förtöjningsfel: %s", tostring(errH)) hold = {} end
    end
    if M.trap then
        local okP, errP = pcall(trap)
        if not okP then log("fälla-fel: %s", tostring(errP)) end
    end
    if next(soft) then
        local okS, errS = pcall(softRelease)
        if not okS then log("båt-frisläppningsfel: %s", tostring(errS)) soft = {} end
    end
    local okT, errT = pcall(limitTilt)
    if not okT then log("båt-lutningsfel: %s", tostring(errT)) end
    if M.trap then pcall(trapStore) end
    local okA, errA = pcall(carryAirborne)
    local okC, errC = pcall(M.stopCreep)
    if not okC then log("glidning: %s", tostring(errC)) M.stopCreep = function() end end
    if not okA then
        if not carryFailed then log("båt-luftfel: %s", tostring(errA)) end
        carryFailed = true
        carry.key, carry.frames, carry.dist = nil, 0, 0
    end
    local parts = partCost
    parts[1] = (parts[1] or 0) + (c1 - c0)
    parts[2] = (parts[2] or 0) + (os.clock() - c1)
    for i, fn in ipairs(frameCallbacks) do
        local cf = os.clock()
        local okF, errF = pcall(fn)
        parts[i + 2] = (parts[i + 2] or 0) + (os.clock() - cf)
        if not okF then log("bildrute-fel: %s", tostring(errF)) end
    end
    if not ok then log("båt-loop-fel: %s", tostring(err)) end
    local cd = os.clock()
    if dt < 1 then diagnose(t, dt, (cd - c0) * 1000) end
    parts[0] = (parts[0] or 0) + (os.clock() - cd)
end

local looping = false
local function startLoop()
    if looping then return end
    looping = true
    LoopInGameThreadWithDelay(16, function() onFrame(false) end)
end

local hooked = false
function M.arm()
    if hooked then return end
    hooked = true
    local ok, err = pcall(RegisterHook, FRAME_HOOK, function() onFrame(true) end)
    log("båt: bildrutekrok %s", ok and "ok" or tostring(err))
end

-- Throttle and wheel are lever actors (BP_Module_NonPhysicalSwitch_Base_C) in
-- child actor components of BP_Throttle / BP_Steering. Whoever controls the
-- boat sends their values; the follower sets them, so the levers move along
-- and are already right when the follower takes the helm.
local CONTROL_CLASSES = { "BP_Throttle_C", "BP_Steering_C" }
local lastControls, lastControlSend = {}, 0

local leverLogged = false
local function controlLevers()
    local list, seen = {}, {}
    local ok, found = pcall(require("native").all, "VoyageModuleGenericSwitchActor", 0x10)
    for _, sw in ipairs((ok and found) or {}) do
        pcall(function()
            if not sw:IsValid() then return end
            local parent = sw:GetParentActor()
            if not (parent and parent:IsValid()) then return end
            local pcls = parent:GetClass():GetFName():ToString()
            if pcls:find("Throttle") or pcls:find("Steering") then seen[#seen + 1] = pcls end
            for _, cls in ipairs(CONTROL_CLASSES) do
                if pcls == cls then list[#list + 1] = { key = keyOf(parent), lever = sw } end
            end
        end)
    end
    if not leverLogged then
        leverLogged = true
        log("båt: %d spakar totalt (%s), %d gas/ratt", #((ok and found) or {}), table.concat(seen, ", "), #list)
    end
    return list
end

local function sendControls()
    if now() - lastControlSend < 0.2 then return end
    lastControlSend = now()
    for _, c in ipairs(controlLevers()) do
        local v = c.lever.Value
        if lastControls[c.key] == nil or math.abs(lastControls[c.key] - v) > 0.001 or now() % 2 < 0.2 then
            lastControls[c.key] = v
            net.send("bctl", c.key, string.format("%.4f", v))
        end
    end
end

local wantControls = {}
local function applyControls()
    if not next(wantControls) then return end
    for _, c in ipairs(controlLevers()) do
        local want = wantControls[c.key]
        if want and math.abs(c.lever.Value - want) > 0.001 then
            local ok, err = pcall(function() c.lever:SetValue(want, false) end)
            if not ok then log("båt: spak %s: %s", c.key, tostring(err)) end
        end
    end
    wantControls = {}
end

function M.init(netModule, logFn, localPCFn, nowFn, host)
    net, log, localPC, now, isHost = netModule, logFn, localPCFn, nowFn, host
    startLoop()
end

-- Before anyone has driven, the host's boat is the one that counts.
function M.peerControls(key)
    local p = peerAuthority[key]
    if p == nil then return not isHost end
    return p
end

-- Only saved boats with a root: the level also holds an empty placeholder
-- barge, and attaching the puppet to it crashed the game.
local function usable(key, b)
    if key:sub(1, 2) ~= "id" or not b:IsValid() then return false end
    local ok, root = pcall(function() return b.RootComponent end)
    return ok and root and root:IsValid()
end

function M.list()
    local out = {}
    for key, b in pairs(boats) do
        if usable(key, b) then out[key] = b end
    end
    return out
end

function M.isBoat(actor)
    local bc = boatClass()
    return bc ~= nil and actor ~= nil and actor:IsValid() and actor:IsA(bc)
end
M.keyOf = keyOf
function M.find(key)
    local b = boats[key]
    if b and usable(key, b) then return b end
end

-- For bug reports: each boat's tilt, speed, anchors and who moves it.
function M.describe()
    local out = {}
    for key, b in pairs(boats) do
        if usable(key, b) then
            local r, v = b:K2_GetActorRotation(), b:GetVelocity()
            local okA, anch = pcall(function() return b.AnchorsDropped end)
            out[#out + 1] = string.format("%s lutning %.0f/%.0f grader (pitch/roll), fart %.0f cm/s, ankare %s, %s%s",
                key, RotP(r) or 0, r.Roll, math.sqrt(v.X ^ 2 + v.Y ^ 2 + v.Z ^ 2), okA and tostring(anch) or "?",
                M.peerControls(key) and "den andra styr" or "jag styr", #M.linesOf(key) > 0 and string.format(", förtöjd med %d linor", #M.linesOf(key)) or "")
        end
    end
    return #out > 0 and table.concat(out, "; ") or "ingen båt"
end

-- No hull damage while a line is in and for a while after the last is out: the
-- boat knocked on the quay and lost health easily while moored and at the release
-- (user 2026-11-22). Each game guards its own boat; health is not synced.
-- The owner's health counts and is sent (bhp); the other game takes it. Each game
-- had its own: the guest's boat, free in the guest's world until it settled, knocked
-- on the quay on its lines and lost health the host's never did (user 2026-11-22).
local GUARD_AFTER = 30
local HEALTH_SEND = 2
local guardUntil, guardHealth, healthSent = {}, {}, {}
local function guardHull()
    for key, actor in pairs(boats) do
        if key:sub(1, 2) == "id" and actor:IsValid() then
            if #M.linesOf(key) > 0 then guardUntil[key] = now() + GUARD_AFTER end
            local on = now() < (guardUntil[key] or 0)
            local d = actor.DestructibleObjectComponent
            local hs = healthSent[key]
            if d and d:IsValid() and not M.peerControls(key) and (not hs or now() - hs.t > HEALTH_SEND) then
                local h = math.floor(d.Health + 0.5)
                if not hs or hs.h ~= h or now() - hs.t > 10 then
                    net.send("bhp", key, tostring(h))
                    healthSent[key] = { h = h, t = now() }
                end
            end
            if not on then
                guardHealth[key] = nil
            elseif d and d:IsValid() then
                local h = d.Health
                local keep = guardHealth[key]
                if not keep then
                    guardHealth[key] = h
                    log("båt %s: skyddad mot skada vid förtöjning (hälsa %.0f)", key, h)
                elseif h < keep then
                    d:OverrideHealth(keep)
                elseif h > keep then
                    guardHealth[key] = h
                end
            end
        end
    end
end

-- While driving, this loop logged "jag kör" every tick: 20 lines a second, each
-- one opening the log file. Every two seconds says the same thing.
local driveLogAt = 0

-- The game drops a boat's anchors as soon as its own player is more than 40 m from it
-- (bKillSwitch, MaxPlayerPawnDistance). It knows nothing of the other player: with this
-- one ashore and the other sailing, the anchors here fell again after every lift, and
-- taken over the boat had them down with metres of cable out (bench 2026-12-29). Off
-- while the other game moves the boat; the game that moves it keeps its own rule.
M.killSwitch = {}           -- key -> true while the mod has this boat's switch off
function M.dropWhenLeft(key, actor, follows)
    if follows and actor.bKillSwitch then
        actor.bKillSwitch = false
        if not M.killSwitch[key] then log("båt %s: den andra styr, ankaren släpps inte för att jag är långt bort", key) end
        M.killSwitch[key] = true
    elseif not follows and M.killSwitch[key] then
        actor.bKillSwitch = true
        M.killSwitch[key] = nil
        log("båt %s: spelets egen regel för övergiven båt gäller igen", key)
    end
end

function M.tick()
    scan()
    pcall(orderTicks)
    local okG, errG = pcall(guardHull)
    if not okG then log("båt-skadeskydd: %s", tostring(errG)) end
    local anyPeer = false
    -- Only saved boats count; the level also holds an empty placeholder barge.
    for key in pairs(boats) do if key:sub(1, 2) == "id" and M.peerControls(key) then anyPeer = true end end
    if anyPeer then pcall(applyControls) else pcall(sendControls) end
    local myKey, myBoat = drivenKey()
    -- One at the wheel (user 2026-11-21): stepping in while the other drives
    -- steps straight out again.
    if myKey and peerAuthority[myKey] ~= false then
        local r = remote[myKey]
        if r and r.driving and now() - r.t < 1.0 then
            local ok = pcall(function() myBoat:OnExitVehicle() end)
            log("båt %s: den andra kör redan, kliver ur (%s)", myKey, ok and "ok" or "fel")
            myKey, myBoat = nil, nil
        end
    end
    tickMyKey = myKey
    if myKey and not boats[myKey] then boats[myKey] = myBoat end
    for key, actor in pairs(boats) do
        if actor:IsValid() then
            if key:sub(1, 2) == "id" then pcall(M.dropWhenLeft, key, actor, key ~= myKey and remote[key] ~= nil and M.peerControls(key)) end
            if key == myKey then
                if peerAuthority[key] ~= false then
                    -- A moored boat stays held (hull physics off) when someone takes the wheel.
                    if not hold[key] then
                        setHullPhysics(key, actor, true)
                        inheritMotion(key, actor)
                        -- Left without physics the raised anchors stood still in the world
                        -- and their cables swung the boat in ever faster circles until the
                        -- game hung (taking over after the other released the lines, 2026-11-21).
                        local n = restartRaisedAnchors(key)
                        if n > 0 then log("båt %s: övertagen, %d uppdragna ankare i vila under spolen", key, n) end
                    end
                    if now() - driveLogAt >= 2 then
                        driveLogAt = now()
                        log("båt %s: jag kör, jag styr (gas %.3f roder %.3f)", key,
                            control(actor, "GetThrottleActual"), control(actor, "GetSteeringActual"))
                    end
                    -- A Runner saved with its drivetrain off by versions up to 0.2.95 (power.lua MS.synced).
                    pcall(function()
                        local dt = actor:GetComponentByClass(StaticFindObject("/Script/Voyage.VoyageVehicleDrivetrainComponent"))
                        if dt and dt:IsValid() and dt:GetDesiredModuleState() == 0 then
                            dt:SetDesiredModuleState(2)
                            log("båt %s: drivlinan var avstängd, slås på", key)
                        end
                    end)
                    local r = remote[key]
                    if peerAuthority[key] == true and r and r.throttle then
                        catchup[key] = { throttle = r.throttle, steer = r.steer or 0, untilT = now() + CATCHUP_SECONDS,
                            path = actor:GetFullName():match("%S+%s+(%S+)") }
                        log("båt %s: ställer in den förra förarens gas %.3f roder %.3f", key, r.throttle, r.steer or 0)
                    end
                    -- Looked up again by path: a UObject kept to a later tick has crashed UE4SS.
                    local path = actor:GetFullName():match("%S+%s+(%S+)")
                    ExecuteInGameThreadWithDelay(1500, function()
                        pcall(function()
                            local a = StaticFindObject(path)
                            if a and a:IsValid() then
                                log("båt %s: 1,5 s efter övertagandet gas %.3f roder %.3f, fart %.0f cm/s", key,
                                    control(a, "GetThrottleActual"), control(a, "GetSteeringActual"), hullSpeed(a))
                            end
                        end)
                    end)
                end
                setOwnMovement(key, actor, true)
                peerAuthority[key] = false
                if usable(key, actor) then pcall(updateHold, key, actor, true) end
                sendState(key, actor, true)
            elseif not M.peerControls(key) then
                if not (hold[key] and hold[key].x) then setHullPhysics(key, actor, true) end
                if usable(key, actor) then
                    local okH, errH = pcall(updateHold, key, actor, false)
                    if not okH then log("båt-förtöjningsfel: %s", tostring(errH)) end
                end
                sendState(key, actor, false)
            elseif remote[key] and now() - remote[key].t > 1.0 then
                log("båt %s: inga uppdateringar, släpper", key)
                -- Off for the stairs (M.ride): follow(), which turns it on, no longer runs, and the
                -- boat hung stiff when the other player was gone (bench 2026-12-27).
                if not remote[key].held then setHullPhysics(key, actor, true, nil, true) end
                remote[key] = nil
                stillBody(actor)
            end
        end
    end
end

-- Taking the boat without driving it (power.lua, on handling a mooring line):
-- this game's boat moves itself and the other follows. Not while the other
-- player is driving, and not with throttle left in this game's boat (the
-- throttle stays from when this game last drove, and the boat would sail off).
local CLAIM_THROTTLE = 0.05
function M.claim(why)
    for key, actor in pairs(boats) do
        if key:sub(1, 2) == "id" and actor:IsValid() and M.peerControls(key) then
            local r = remote[key]
            if r and r.driving and now() - r.t < 1.0 then
                log("båt %s: %s, den andra kör, tar inte över", key, why)
            elseif math.abs(control(actor, "GetThrottleActual")) > CLAIM_THROTTLE then
                log("båt %s: %s, gas %.3f kvar här, tar inte över", key, why, control(actor, "GetThrottleActual"))
            else
                peerAuthority[key] = false
                -- Moored a moment ago (the line list is from before this change): hold it
                -- here at once, hull physics staying off. Turned on and off again a second
                -- later, it shook against the quay at each handover; and pulling the last
                -- line, no hold here meant no release, the anchors stayed fastened from an
                -- earlier hold and flew off with the boat (2026-11-22). Let go, the hold
                -- releases it the usual way.
                if #M.linesOf(key) > 0 then
                    if not hold[key] then startHold(key, actor, true) end
                else
                    setHullPhysics(key, actor, true)
                    inheritMotion(key, actor)
                    restartRaisedAnchors(key)
                end
                net.send("bclaim", key)
                sendState(key, actor, false)
                log("båt %s: %s, jag styr nu", key, why)
            end
        end
    end
end

function M.handle(msg)
    if msg[1] == "bctl" then
        wantControls[msg[3]] = tonumber(msg[4])
        return true
    end
    if msg[1] == "bhp" then
        local key, h = msg[3], tonumber(msg[4])
        local actor = boats[key]
        if h and actor and actor:IsValid() and M.peerControls(key) then
            pcall(function()
                local d = actor.DestructibleObjectComponent
                if math.abs(d.Health - h) >= 1 then
                    d:OverrideHealth(h)
                    if guardHealth[key] then guardHealth[key] = h end
                end
            end)
        end
        return true
    end
    if msg[1] == "bclaim" then
        if peerAuthority[msg[3]] ~= true then
            peerAuthority[msg[3]] = true
            log("båt %s: den andra tog över (förtöjning), den andra styr", msg[3])
        end
        return true
    end
    if msg[1] ~= "boat" then return false end
    local seq, key = tonumber(msg[2]), msg[3]
    local prev = remote[key]
    if prev and seq and seq <= prev.seq and seq > prev.seq - 50 then return true end
    local n = {}
    for i = 4, 13 do n[i] = tonumber(msg[i]) end
    if not (n[4] and n[5] and n[6] and n[8]) then return true end
    if msg[15] == "1" and peerAuthority[key] ~= true then
        peerAuthority[key] = true
        log("båt %s: den andra kör, den andra styr", key)
    end
    if not boats[key] and not prev then log("båt %s från den andra, finns inte här än", key) end
    local st = tonumber(msg[16]) or now()
    local off = now() - st
    -- The smallest delay seen is the clock difference; both games run on the
    -- same kind of clock, so it does not drift.
    if not clockOffset[key] or off < clockOffset[key] then clockOffset[key] = off end
    local buf = (prev and prev.buf) or {}
    if #buf > 0 and st < buf[#buf].st - 5 then buf = {} end   -- sender restarted
    -- A hull read at the origin while its level loads again (see sendState), from
    -- a sender without that check: not followed.
    local last = buf[#buf]
    if last and math.abs(n[4]) < 500 and math.abs(n[5]) < 500 and (last.x - n[4]) ^ 2 + (last.y - n[5]) ^ 2 > 2000 * 2000 then
        return true
    end
    -- A move this long is not sailed: played back from the old place, the boat (and
    -- all aboard) went through everything in between.
    if last and (last.x - n[4]) ^ 2 + (last.y - n[5]) ^ 2 > 2000 * 2000 then
        log("båt %s: den andras båt flyttades %.0f m, följs från det nya läget", key, math.sqrt((last.x - n[4]) ^ 2 + (last.y - n[5]) ^ 2) / 100)
        buf = {}
    end
    buf[#buf + 1] = { st = st, off = off, x = n[4], y = n[5], z = n[6], pitch = n[7] or 0, yaw = n[8], roll = n[9] or 0 }
    while #buf > 30 do table.remove(buf, 1) end
    remote[key] = {
        seq = seq or 0, t = now(), buf = buf, throttle = tonumber(msg[17]), steer = tonumber(msg[18]),
        v = (n[10] and n[11] and n[12]) and { X = n[10], Y = n[11], Z = n[12], W = n[13] or 0 } or nil,
        anchors = msg[14] == "1", driving = msg[15] == "1",
        -- Kept across messages: reset with each one, the follower lifted the
        -- anchors 20 times a second (2026-11-18).
        held = msg[19] == "1",
        anchorMods = msg[20] or "",
        anchorsSeen = prev and prev.anchorsSeen, anchorsAt = prev and prev.anchorsAt, anchorsLogged = prev and prev.anchorsLogged,
    }
    return true
end

-- Host: the guest gets the world and starts over, steering nothing. Kept as "the
-- other steers" here, neither game sent the boat after a rejoin (bench 2026-12-24).
function M.peerJoined()
    for key, peer in pairs(peerAuthority) do
        if peer then
            peerAuthority[key], remote[key] = nil, nil
            log("båt %s: gästen börjar om, jag styr", key)
        end
    end
end

-- A new world in the same game run (host reload, guest following). Defined
-- last so every per-world table above is in scope: the anchors of the old
-- world were kept after a reload, and the host's boat tick took 140 ms
-- from then on (2026-11-21).
function M.reset()
    M.restarted, FC.rtInWorld = nil, nil
    M.resetCreep()
    M.resetLevel()
    M.ride.key = nil
    M.killSwitch = {}
    M.ease = { OFF = M.ease.OFF, MAX = M.ease.MAX, TAU = M.ease.TAU }
    lastPlaced, tickMyKey = {}, nil
    movementOff, clockOffset, catchup, orderedBoats, hold, rest, hulls = {}, {}, {}, {}, {}, {}, {}
    boats, lastScan, remote, peerAuthority, described, lastPawnClass, bodies, bodySearch, lastSent = {}, -100, {}, {}, {}, nil, {}, {}, {}
    anchorParts, soft, throttleOn, anchorLiftAt, lastSet, trapLast, restartAnchors = {}, {}, {}, {}, {}, {}, {}
    firstRuleAt, loadHold = {}, {}
    liftTimes, anchorRestUntil, anchorHeld, moduleHeld = {}, {}, {}, {}
    wantControls, lastControls, lastControlSend, orderedPawn, lastRel = {}, {}, 0, nil, nil
    guardUntil, guardHealth, healthSent = {}, {}, {}
end

return M
