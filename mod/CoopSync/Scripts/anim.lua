-- The other player's locomotion on the puppet. The puppet cannot run the
-- player's anim blueprint (ABP_Manny_New froze without a pawn owner,
-- 2026-11-18), so the sender reads that blueprint's variables off its own
-- character and the puppet plays the same blend spaces and sequences the
-- blueprint uses, with the same inputs (speed in the character's frame / 2).
local M = {}
local net, log

local DIR = "/Game/Characters/Mannequins/Animations/"
local ASSETS = {
    move = DIR .. "BS_Movement.BS_Movement",
    crouch = DIR .. "BS_Crouch.BS_Crouch",
    swim = DIR .. "BS_Swimming.BS_Swimming",
    dive = DIR .. "BS_Diving_Slow.BS_Diving_Slow",
    diveFast = DIR .. "BS_Diving.BS_Diving",
    sprint = "/Game/Animations/UTA/AnimSeq_Traversal_Movement_Sprint.AnimSeq_Traversal_Movement_Sprint",
    fall = DIR .. "Manny/MM_Fall_Loop.MM_Fall_Loop",
    ladderUp = "/Game/Animations/UTA/AnimSeq_Traversal_Ladder_Climb_Up_Loop.AnimSeq_Traversal_Ladder_Climb_Up_Loop",
    ladderDown = "/Game/Animations/UTA/AnimSeq_Traversal_Ladder_Slide_Down_Loop.AnimSeq_Traversal_Ladder_Slide_Down_Loop",
    aim = "/Game/Animations/Rifle/AS_Rifle_Aim.AS_Rifle_Aim",
    craft = "/Game/Animations/Crafting/AnimationSequence_Survival_Build_Crafting_GenericMovements_Loop.AnimationSequence_Survival_Build_Crafting_GenericMovements_Loop",
    -- The game's seated idle (jet ski); the puppet stood upright in the gyro seat (user 2026-12-01).
    seated = DIR .. "Manny/MM_Jetski_Idle.MM_Jetski_Idle",
}
-- Set by main: true while the other player sits in a vehicle (not the boat).
M.seated = function() return false end
-- The blueprint lays the crafting arms over the body by CraftWeight; one
-- sequence at a time can only show them standing still.
local CRAFT_WEIGHT, CRAFT_STILL = 0.3, 30
local BLEND = { move = true, crouch = true, swim = true, dive = true, diveFast = true }
local LADDER_RATE_REF = 100

function M.init(netModule, logFn)
    net, log = netModule, logFn
end

-- Sending: at most 10 times a second, and only when something changed
-- (or once a second, so a lost message does not leave the puppet wrong).
local SEND_EVERY, KEEPALIVE, SPEED_STEP = 0.1, 1.0, 5
local lastSent, lastSentAt = nil, 0

local function flagsOf(ai)
    local f = ""
    if ai.Sprinting then f = f .. "S" end
    if ai.IsCrouching then f = f .. "C" end
    if ai.IsFalling then f = f .. "F" end
    if ai.IsSwimming then f = f .. "W" end
    if ai.IsDiving then f = f .. "D" end
    if ai.IsClimbingLadder then f = f .. "L" end
    if not ai.IsAlive then f = f .. "X" end
    if (ai.CraftWeight or 0) > CRAFT_WEIGHT then f = f .. "B" end
    -- A weapon in the hand (gear.lua sees it at the hand bone).
    local okG, gear = pcall(require, "gear")
    if okG and gear.weaponInHand then f = f .. "G" end
    return f == "" and "-" or f
end

-- Actions (crowbar and fist swings, scanner, mantling) are montages on the
-- player's anim instance. Sent once per start; a swing repeated before the
-- last one ended shows as the position jumping back.
local lastMontage, lastMontagePos = nil, 0

local function sendMontage(ai)
    local m = ai:GetCurrentActiveMontage()
    if not (m and m:IsValid()) then
        lastMontage = nil
        return
    end
    local name = m:GetFullName():match("%S+%s+(%S+)")
    local pos = ai:Montage_GetPosition(m)
    if name ~= lastMontage or pos < lastMontagePos - 0.05 then
        net.send("amon", name)
    end
    lastMontage, lastMontagePos = name, pos
end

-- The same state for the pos message (30 a second, stamped with the sender's
-- clock), so the puppet changes gait with the body and not ahead of it.
function M.fields(pawn)
    local ai = pawn.Mesh:GetAnimInstance()
    if not (ai and ai:IsValid()) then return nil end
    return string.format("%.0f", ai.GroundSpeedForward or 0), string.format("%.0f", ai.GroundSpeedRight or 0),
        string.format("%.0f", ai.GroundSpeedUp or 0), flagsOf(ai), string.format("%.0f", ai.ClimbLadderSpeed or 0)
end

function M.send(pawn, now)
    local okM, ai0 = pcall(function() return pawn.Mesh:GetAnimInstance() end)
    if okM and ai0 and ai0:IsValid() then
        local ok, err = pcall(sendMontage, ai0)
        if not ok then log("montage-sändfel: %s", tostring(err)) end
    end
    if now - lastSentAt < SEND_EVERY then return end
    local ai = pawn.Mesh:GetAnimInstance()
    if not (ai and ai:IsValid()) then return end
    local s = {
        fwd = ai.GroundSpeedForward or 0, right = ai.GroundSpeedRight or 0, up = ai.GroundSpeedUp or 0,
        flags = flagsOf(ai), ladder = ai.ClimbLadderSpeed or 0,
    }
    local p = lastSent
    local changed = not p or p.flags ~= s.flags or math.abs(p.fwd - s.fwd) > SPEED_STEP
        or math.abs(p.right - s.right) > SPEED_STEP or math.abs(p.up - s.up) > SPEED_STEP
        or math.abs(p.ladder - s.ladder) > SPEED_STEP
    if not changed and now - lastSentAt < KEEPALIVE then return end
    lastSent, lastSentAt = s, now
    net.send("anim", string.format("%.0f", s.fwd), string.format("%.0f", s.right), string.format("%.0f", s.up), s.flags,
        string.format("%.0f", s.ladder))
end

-- Receiving and playing.
local want         -- latest received state
local playing      -- asset key playing on the puppet
local blend = { x = 0, y = 0 }
local cache = {}
local lastLog = 0

-- Animations are played from the frame hook, and LoadAsset there flushes async
-- loading: "Loading is stuck, flush will never finish" took down the host and
-- the guest when the other player's dismantle montage was not loaded yet
-- (2026-12-01, since 0.2.26). The frame only finds what is loaded; the rest is
-- loaded by M.load from the mod loop.
local toLoad = {}   -- path -> cache key

local function find(cacheKey, path)
    local a = cache[cacheKey]
    if a and a:IsValid() then return a end
    a = StaticFindObject(path)
    if a and a:IsValid() then cache[cacheKey] = a return a end
    toLoad[path] = cacheKey
end

local function asset(key) return find(key, ASSETS[key]) end

function M.load()
    for path, cacheKey in pairs(toLoad) do
        toLoad[path] = nil
        local ok, loaded = pcall(LoadAsset, path)
        if ok and loaded and loaded:IsValid() then cache[cacheKey] = loaded
        else log("docka: kunde inte ladda %s", path) end
    end
end

local action        -- montage path waiting to be played on the puppet
local actionAt      -- when it arrived; played as late as the puppet is shown
local actionPlaying -- montage playing, until the puppet stops
local stampedAt = -100

-- The state that came with the position the puppet is placed at this frame.
-- While these arrive, the separate anim message (sent ahead of the shown
-- body) is only for an older mod on the other side.
function M.stamped(state)
    want, stampedAt = state, os.clock()
end

function M.handle(msg)
    if msg[1] == "amon" then
        if msg[3] and msg[3]:find("^/Game/") then
            action, actionAt = msg[3], os.clock()
            find(action, action)
            M.load()
        end
        return true
    end
    if msg[1] ~= "anim" then return false end
    if os.clock() - stampedAt < 1 then return true end
    want = {
        fwd = tonumber(msg[3]) or 0, right = tonumber(msg[4]) or 0, up = tonumber(msg[5]) or 0,
        flags = msg[6] or "-", ladder = tonumber(msg[7]) or 0,
    }
    return true
end

local function has(flag) return want.flags:find(flag, 1, true) ~= nil end

-- Which asset, and the blend position or play rate for it.
-- Sprint is one sequence, not a blend space: its play rate follows the puppet's
-- shown speed against the game's sprint speed, so the steps match the ground:
-- MaxWalkSpeed 510 x MaxWalkSprintSpeedMultiplier 1.35 cm/s (bench 2026-12-06).
local SPRINT_SPEED = 690

local function choose(moved, vel)
    if M.seated() then return "seated" end
    if has("L") then
        local down = want.ladder < 0
        return down and "ladderDown" or "ladderUp", nil, math.min(1.5, math.abs(want.ladder) / LADDER_RATE_REF)
    end
    if has("D") then return has("S") and "diveFast" or "dive", { x = want.right, y = want.up } end
    if has("W") then return "swim", { x = 0, y = math.sqrt(want.fwd ^ 2 + want.right ^ 2) } end
    if has("F") then return "fall" end
    if has("B") and math.abs(want.fwd) < CRAFT_STILL and math.abs(want.right) < CRAFT_STILL then return "craft" end
    -- The blueprint lays weapon arms over the legs; one sequence at a time
    -- shows the aim standing still. Moving, the legs matter more: the weapon
    -- run sequence moved only the upper body (2026-11-18).
    if has("G") and math.abs(want.fwd) < CRAFT_STILL and math.abs(want.right) < CRAFT_STILL then return "aim" end
    -- On the ground the legs follow how the puppet itself moves on screen, so
    -- the steps match the ground also while it eases or catches up.
    local x, y = want.right, want.fwd
    if moved then x, y = moved.right, moved.fwd end
    if has("C") then return "crouch", { x = x, y = y } end
    if has("S") and want.fwd > 50 then
        local shown = vel and math.sqrt(vel.fwd ^ 2 + vel.right ^ 2)
        return "sprint", nil, shown and math.max(0.7, math.min(1.4, shown / SPRINT_SPEED)) or 1
    end
    return "move", { x = x, y = y }
end

-- Called every frame with the puppet's mesh. Returns false before the first
-- state has arrived (an older mod on the other side), so the caller keeps its
-- speed-based animation.
local function montage(path) return find(path, path) end

-- The puppet plays a montage whole body, once, then goes back to locomotion.
local function applyAction(skc, delay)
    if action and os.clock() - actionAt < delay then return actionPlaying ~= nil end
    if action then
        local m = montage(action)
        if m then
            skc:PlayAnimation(m, false)
            pcall(function() skc:SetPlayRate(1) end)
            actionPlaying, playing = action, nil
            log("docka: %s", action:match("([^/.]+)$"))
        end
        action = nil
        return actionPlaying ~= nil
    end
    if not actionPlaying then return false end
    local ok, still = pcall(function() return skc:IsPlaying() end)
    if ok and still then return true end
    actionPlaying = nil
    return false
end

-- The blend spaces take the anim blueprint's GroundSpeed values, not cm/s.
-- Their ratio is learned from the stamped states against the puppet's own
-- movement at the same moment (start: half, as measured 2026-11-18).
local ratio, ratioLog = 0.5, 0
local RATIO_MIN_SPEED = 100

local function learnRatio(moved)
    if not moved or os.clock() - stampedAt > 1 then return end
    if has("W") or has("D") or has("L") or has("F") then return end
    local shown = math.sqrt(moved.fwd ^ 2 + moved.right ^ 2)
    local sent = math.sqrt(want.fwd ^ 2 + want.right ^ 2)
    if shown < RATIO_MIN_SPEED or sent < RATIO_MIN_SPEED * 0.25 then return end
    ratio = math.max(0.25, math.min(1, ratio * 0.98 + (sent / shown) * 0.02))
    if os.clock() - ratioLog >= 5 then
        ratioLog = os.clock()
        log("docka: ben %.0f/%.0f sänt, %.0f/%.0f visat, kvot %.2f", want.fwd, want.right, moved.fwd * ratio, moved.right * ratio, ratio)
    end
end

local lastRate, lastBlendSet = nil, nil

-- Every frame. vel is the puppet's own movement in its own frame (cm/s,
-- fwd/right/up), delay how far behind the other player it is shown.
function M.apply(skc, vel, delay, dt)
    if applyAction(skc, delay or 0) then return true end
    if not want then return false end
    if vel then learnRatio(vel) end
    local moved = vel and { fwd = vel.fwd * ratio, right = vel.right * ratio }
    local key, pos, rate = choose(moved, vel)
    if key ~= playing then
        local a = asset(key)
        if not a then return false end
        skc:PlayAnimation(a, true)
        playing, lastRate, lastBlendSet = key, nil, nil
        if os.time() - lastLog >= 2 then
            lastLog = os.time()
            log("docka: %s (%s, fram %.0f höger %.0f)", key, want.flags, want.fwd, want.right)
        end
    end
    if pos and BLEND[key] then
        -- The puppet's movement is already smoothed; sent values are eased.
        local k = moved and (key == "move" or key == "crouch") and 1 or (1 - math.exp(-(dt or 0.05) / 0.15))
        blend.x = blend.x + (pos.x - blend.x) * k
        blend.y = blend.y + (pos.y - blend.y) * k
        if not lastBlendSet or math.abs(blend.x - lastBlendSet.x) > 0.5 or math.abs(blend.y - lastBlendSet.y) > 0.5 then
            local ai = skc:GetAnimInstance()
            if ai and ai:IsValid() then ai:SetBlendSpacePosition({ X = blend.x, Y = blend.y, Z = 0 }) end
            lastBlendSet = { x = blend.x, y = blend.y }
        end
    end
    rate = math.floor((rate or 1) * 20 + 0.5) / 20
    if rate ~= lastRate then
        pcall(function() skc:SetPlayRate(rate) end)
        lastRate = rate
    end
    return true
end

function M.reset()
    playing, actionPlaying, action, lastRate, lastBlendSet = nil, nil, nil, nil, nil
end

-- The puppet as a second player character (main.lua PAWN_PUPPET): the game's
-- own anim blueprint runs on it. Its movement component does not tick and only
-- holds the velocity the legs read; the states the blueprint cannot see on a
-- character without input (sprint, crouch, swimming, ladder...) are written
-- over the blueprint's own right after its update (bench 2026-12-06, dockpawn5.lua).
M.pawnMode = false

function M.mesh(puppet)
    if M.pawnMode then return puppet.Mesh end
    return puppet.SkeletalMeshComponent
end

local ABP_UPDATE = "/Game/Characters/Mannequins/Animations/ABP_Manny_New.ABP_Manny_New_C:BlueprintUpdateAnimation"
local pawnAi, override, overrideKey, hooked
local function writeOverride(ctx)
    if not (pawnAi and override) then return end
    pcall(function()
        local x = ctx:get()
        if x:GetAddress() ~= pawnAi then return end
        for k, v in pairs(override) do x[k] = v end
    end)
end

local function hookPawn()
    if hooked then return end
    hooked = true
    local ok, err = pcall(RegisterHook, ABP_UPDATE, writeOverride, writeOverride)
    if not ok then log("docka: kroken på animationsblueprinten gick inte: %s", tostring(err)) end
end

local SEAT_SLOT = "DefaultSlot"
local seatedPlaying = false

-- Draw and holster montages carry the player's own raise/lower sound and the notifies that
-- move the tool to and from the hand. On the puppet the other player heard the sound as their
-- own (Zanek31 2026-12-07). The sequence inside has no notifies, so the puppet plays that in
-- the montage's slot instead. Path -> { seq, slot } or false.
local quiet = {}
local function quietPlay(m, path)
    local q = quiet[path]
    if q == nil then
        q = false
        pcall(function()
            local hand = false
            local arr = m.Notifies
            for i = 1, #arr do
                local o = arr[i].Notify
                local cls = o and o:IsValid() and o:GetClass():GetFName():ToString() or ""
                if cls:find("ToHand", 1, true) or cls:find("FromHand", 1, true) then hand = true end
            end
            local tr = hand and m.SlotAnimTracks[1]
            local seq = tr and tr.AnimTrack.AnimSegments[1].AnimReference
            if seq and seq:IsValid() then q = { seq = seq, slot = FName(tr.SlotName:ToString()) } end
        end)
        quiet[path] = q
    end
    return q
end

-- Every frame with the puppet character. vel is its shown movement in its own
-- frame (cm/s), delay how far behind the other player it is shown.
function M.applyPawn(puppet, vel, delay)
    local ai = puppet.Mesh:GetAnimInstance()
    if not (ai and ai:IsValid()) then return end
    hookPawn()
    pawnAi = ai:GetAddress()
    if action and os.clock() - actionAt >= (delay or 0) then
        local m = montage(action)
        if m then
            local q = quietPlay(m, action)
            if q and q.seq:IsValid() then
                ai:PlaySlotAnimationAsDynamicMontage(q.seq, q.slot, 0.2, 0.2, 1.0, 1, -1.0, 0.0)
            else
                ai:Montage_Play(m, 1.0, 0, 0.0, true)
            end
            log("docka: %s%s", action:match("([^/.]+)$"), q and " (utan notiser)" or "")
        end
        action = nil
    end
    local v = vel or { fwd = 0, right = 0, up = 0 }
    local f, r = puppet:GetActorForwardVector(), puppet:GetActorRightVector()
    local world = { X = f.X * v.fwd + r.X * v.right, Y = f.Y * v.fwd + r.Y * v.right, Z = v.up }
    local cm = puppet.CharacterMovement
    cm.Velocity = world
    cm.Acceleration = world
    puppet.RootComponent.ComponentVelocity = world
    if not want then override, overrideKey = nil, nil return end
    local seated = M.seated()
    -- This runs every frame, so the table is only built when the states change:
    -- rebuilding it was seven string searches and a new table each frame.
    local key = want.flags .. "|" .. (want.ladder or 0) .. "|" .. (seated and "1" or "0")
    if key ~= overrideKey then
        overrideKey = key
        override = {
            Sprinting = has("S"), IsCrouching = has("C"), IsFalling = has("F"), IsSwimming = has("W"),
            IsDiving = has("D"), IsClimbingLadder = has("L"), IsUsingLadder = has("L"), ClimbLadderSpeed = want.ladder,
            IsAlive = not has("X"), CraftWeight = has("B") and 1 or 0,
        }
    end
    if seated ~= seatedPlaying then
        seatedPlaying = seated
        if seated then
            local a = asset("seated")
            if a then pcall(function() ai:PlaySlotAnimationAsDynamicMontage(a, FName(SEAT_SLOT), 0.2, 0.2, 1.0, 100000, -1.0, 0.0) end)
            else seatedPlaying = false end
        else
            pcall(function() ai:StopSlotAnimation(0.2, FName(SEAT_SLOT)) end)
        end
    end
end

function M.resetPawn()
    pawnAi, override, overrideKey, seatedPlaying, action = nil, nil, nil, false, nil
end

return M
