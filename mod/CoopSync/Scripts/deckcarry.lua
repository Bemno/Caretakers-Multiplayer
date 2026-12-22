-- What lies loose on, or is held over, a boat the other game drives. This game places that
-- boat every frame, which gives nothing on it any speed: a held crate was left behind in the
-- world and torn out of the hand after 0.5-4.8 s at 2.4 m/s, loose materials and the host's
-- dead creatures slid aft to the rail (user, bench 2026-12-22). They are given the boat's
-- speed. Moving them by the boat's step each frame held them dead still against the deck:
-- the game drops its own physics result for a body placed every frame, and a crate could
-- not be lifted while its speed grew (bench 2026-12-22, greppspar.lua).
local M = {}

local native = require("native")
local alive = require("alive")

local log, now, boat, props, npc
local prev = {}              -- boat key -> { l, r, t }
local bodies, fresh = {}, {} -- { comp, key } of loose things on such a boat
local pass, passAt = nil, -100
local PASS_EVERY, PER_FRAME, NEAR, GAP, MAX_BODIES = 1, 40, 3000, 0.5, 30
local failed = false

-- Fastened or welded to the hull it follows by itself, and answers as simulating when the
-- hull does: 100 welded things were moved one by one every frame, torn loose and welded
-- back, at 5 frames a second (bench 2026-12-22).
local function loose(comp)
    if not comp:IsSimulatingPhysics(FName("None")) then return false end
    local pa = comp:GetAttachParent()
    if pa and pa:IsValid() then return false end
    return not StaticFindObject("/Script/Voyage.Default__VoyageMiscBlueprintFunctionLibrary"):IsPrimitiveWelded(comp)
end

-- The full difference when first met; then what the boat's own speed changes by, and up to
-- PULL against the friction of a deck that has no speed of its own.
local PULL, FIRST = 1000, 30
local given = {}             -- component address -> { x, y, at }
local function push(comp, v, t, dt, ragdoll)
    local addr = comp:GetAddress()
    local own = comp:GetPhysicsLinearVelocity(FName("None"))
    local ex, ey = v.X - own.X, v.Y - own.Y
    local g = given[addr]
    local ix, iy
    if not g or t - g.at > GAP then
        ix, iy = ex, ey
        if ex * ex + ey * ey < FIRST * FIRST then ix, iy = 0, 0 end
    else
        ix, iy = v.X - g.x, v.Y - g.y
        local e = math.sqrt(ex * ex + ey * ey)
        if e > 5 then
            local k = math.min(e * 0.5, PULL * dt) / e
            ix, iy = ix + ex * k, iy + ey * k
        end
    end
    given[addr] = { x = v.X, y = v.Y, at = t }
    if ix * ix + iy * iy < 0.25 then return end
    local imp = { X = ix, Y = iy, Z = 0 }
    if ragdoll then comp:AddImpulseToAllBodiesBelow(imp, FName("None"), true, true)
    else comp:AddImpulse(imp, FName("None"), true) end
end

local function followedAt(l)
    local b = props.boatAt(l)
    local key = b and boat.keyOf(b)
    if key and boat.peerControls(key) then return key end
end

local function scan(t, spots)
    if not pass then
        if t - passAt < PASS_EVERY then return end
        passAt = t
        local ok, list = pcall(native.all, "VoyageDynamicMeshActor", 0x10)
        pass, fresh = { list = ok and list or {}, i = 1 }, {}
        return
    end
    local last = math.min(pass.i + PER_FRAME - 1, #pass.list)
    for i = pass.i, last do
        pcall(function()
            local a = pass.list[i]
            if not a:IsValid() then return end
            local root = a.RootComponent
            if not alive.of(root) then return end
            local l = root:K2_GetComponentLocation()
            local near = false
            for _, s in ipairs(spots) do
                if (s.X - l.X) ^ 2 + (s.Y - l.Y) ^ 2 < NEAR ^ 2 then near = true break end
            end
            if not near or not loose(root) then return end
            local key = followedAt(l)
            if key and #fresh < MAX_BODIES then fresh[#fresh + 1] = { comp = root, key = key } end
        end)
    end
    pass.i = last + 1
    if pass.i <= #pass.list then return end
    if #fresh ~= #bodies and (#fresh == 0 or #bodies == 0) then log("däck: %d lösa saker följer med den andras båt", #fresh) end
    bodies, pass = fresh, nil
end

local function run()
    local t = now()
    local steps, spots = {}, {}
    for key, b in pairs(boat.list()) do
        if boat.peerControls(key) then
            local l = b:K2_GetActorLocation()
            local was = prev[key]
            local cur = { l = { X = l.X, Y = l.Y, Z = l.Z }, t = t, vx = 0, vy = 0 }
            if was and t > was.t and t - was.t < GAP then
                -- Smoothed over about 0.15 s: the steps the boat is placed in are uneven.
                local dt = t - was.t
                local k = math.min(1, dt / 0.15)
                cur.vx = was.vx + ((l.X - was.l.X) / dt - was.vx) * k
                cur.vy = was.vy + ((l.Y - was.l.Y) / dt - was.vy) * k
                steps[key] = { v = { X = cur.vx, Y = cur.vy }, dt = dt }
            elseif was and t == was.t then
                cur = was
            end
            prev[key] = cur
            spots[#spots + 1] = cur.l
        else
            prev[key] = nil
        end
    end
    if #spots == 0 then bodies, pass, given = {}, nil, {} return end
    scan(t, spots)
    local held = props.heldComp()
    local heldAddr
    if held and alive.of(held) then
        heldAddr = held:GetAddress()
        local step = steps[followedAt(held:K2_GetComponentLocation()) or ""]
        if step and loose(held) then push(held, step.v, t, step.dt) end
    end
    for i = #bodies, 1, -1 do
        local e = bodies[i]
        local there = alive.of(e.comp)
        local ok = there and pcall(function()
            local step = steps[e.key]
            if step and e.comp:GetAddress() ~= heldAddr and loose(e.comp) then push(e.comp, step.v, t, step.dt) end
        end)
        if not ok then table.remove(bodies, i) end
    end
    if npc.eachWreck then
        npc.eachWreck(function(mesh)
            local step = steps[followedAt(mesh:K2_GetComponentLocation()) or ""]
            if step and mesh:IsSimulatingPhysics(FName("None")) then push(mesh, step.v, t, step.dt, true) end
        end)
    end
end

function M.frame()
    local ok, err = pcall(run)
    if not ok and not failed then failed = true log("däck-fel: %s", tostring(err)) end
end

function M.init(logFn, nowFn, boatModule, propsModule, npcModule)
    log, now, boat, props, npc = logFn, nowFn, boatModule, propsModule, npcModule
end

function M.reset() given = {} prev, bodies, fresh, pass, passAt, failed = {}, {}, {}, nil, -100, false end

return M
