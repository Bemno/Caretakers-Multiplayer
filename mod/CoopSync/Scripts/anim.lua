-- The other player's locomotion on the puppet. The sender reads the player anim
-- blueprint's variables off its own character; the puppet character runs the
-- same blueprint, and the states it cannot see without input are written over
-- it (applyPawn).
local M = {}
local net, log

local DIR = "/Game/Characters/Mannequins/Animations/"
local ASSETS = {
    -- The game's seated idle (jet ski); the puppet stood upright in the gyro seat (user 2026-12-01).
    seated = DIR .. "Manny/MM_Jetski_Idle.MM_Jetski_Idle",
    -- Linked into the player's anim when something is in the hand (bench 2026-12-17,
    -- vapenlager.lua): without it the puppet held its weapon pointing at the floor.
    equip = DIR .. "ABP_Equipment_Base.ABP_Equipment_Base_C",
}
-- Set by main: true while the other player sits in a vehicle (not the boat).
M.seated = function() return false end
-- The blueprint lays the crafting arms over the body by CraftWeight; one
-- sequence at a time can only show them standing still.
local CRAFT_WEIGHT = 0.3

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
        if name:find("Melee", 1, true) then require("npc").swing() end
    end
    lastMontage, lastMontagePos = name, pos
end

-- The equipment layer reads its pose from the weapon in the holster (EquipmentActorRef);
-- the puppet only holds copies of the weapon's meshes, so its layer stood at PoseType 0
-- with the hand grips off and the weapon pointed at the floor (bench 2026-12-17,
-- vapenlager2.lua). The sender's PoseType and aim amount go with the position.
-- A mesh can hold an old layer instance next to the linked one (pistol after rifle,
-- bench 2026-12-17). The old ones go on pointing at the held weapon with PoseType 0, so
-- after a switch the puppet's arms hung down (bench 2026-12-21, vapenbyte.lua): the mesh
-- is asked for the linked one.
-- Its pose and the weights its graph derives from the weapon, in this order.
local POSE_KEYS = { "ADSAmount", "ControlRigAlpha", "ControlRigInfluence", "LHandIKMultiplier", "Right Handed Pose Alpha", "DuckAmount" }
local equipClass          -- set where the assets are loaded, below
local function poseField(pawn, ai)
    if not ai.bHasActiveSlotActor then return "-" end
    local cls = equipClass()
    local layer = cls and pawn.Mesh:GetLinkedAnimLayerInstanceByClass(cls)
    if not (layer and layer:IsValid()) then return "-" end
    local out = { string.format("%d", layer.PoseType or 0) }
    for _, k in ipairs(POSE_KEYS) do out[#out + 1] = string.format("%.2f", layer[k] or 0) end
    return table.concat(out, ":")
end

-- The same state for the pos message (30 a second, stamped with the sender's
-- clock), so the puppet changes gait with the body and not ahead of it.
function M.fields(pawn)
    local ai = pawn.Mesh:GetAnimInstance()
    if not (ai and ai:IsValid()) then return nil end
    local okP, pose = pcall(poseField, pawn, ai)
    return string.format("%.0f", ai.GroundSpeedForward or 0), string.format("%.0f", ai.GroundSpeedRight or 0),
        string.format("%.0f", ai.GroundSpeedUp or 0), flagsOf(ai), string.format("%.0f", ai.ClimbLadderSpeed or 0),
        string.format("%.0f", ai.pitch or 0), okP and pose or "-"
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
local cache = {}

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
equipClass = function() return asset("equip") end

function M.load()
    for path, cacheKey in pairs(toLoad) do
        toLoad[path] = nil
        local ok, loaded = pcall(LoadAsset, (path:gsub("_C$", "")))
        if ok and path:find("_C$") then loaded = StaticFindObject(path) end
        if ok and loaded and loaded:IsValid() then cache[cacheKey] = loaded
        else log("docka: kunde inte ladda %s", path) end
    end
end

local action        -- montage path waiting to be played on the puppet
local actionAt      -- when it arrived; played as late as the puppet is shown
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

local function montage(path) return find(path, path) end

local function has(flag) return want.flags:find(flag, 1, true) ~= nil end

-- The puppet is a second player character (main.lua PP): the game's
-- own anim blueprint runs on it. Its movement component does not tick and only
-- holds the velocity the legs read; the states the blueprint cannot see on a
-- character without input (sprint, crouch, swimming, ladder...) are written
-- over the blueprint's own right after its update (bench 2026-12-06, dockpawn5.lua).
function M.mesh(puppet) return puppet.Mesh end

local ABP_UPDATE = "/Game/Characters/Mannequins/Animations/ABP_Manny_New.ABP_Manny_New_C:BlueprintUpdateAnimation"
local pawnAi, override, overrideKey, hooked
-- The puppet has no controller: its anim saw Control Rotation (0,0,0) and an empty
-- ControlTransform, and placed a held weapon about 20 cm higher than the player's own
-- body (bench 2026-12-17, handhojd.lua, handkontroll.lua). The view is the puppet's
-- facing with the sent pitch.
local ctrlRot, ctrlTr
local function setControl(yaw, pitch)
    local p, y = math.rad(pitch) / 2, math.rad(yaw) / 2
    local sp, cp, sy, cy = math.sin(p), math.cos(p), math.sin(y), math.cos(y)
    ctrlRot = { pitch = pitch, Pitch = pitch, Yaw = yaw, Roll = 0 }
    ctrlTr = { Rotation = { X = sp * sy, Y = -sp * cy, Z = cp * sy, W = cp * cy },
        Translation = { X = 0, Y = 0, Z = 0 }, Scale3D = { X = 1, Y = 1, Z = 1 } }
end
local function writeControl(x)
    if not ctrlRot then return end
    x.HasController = true
    x["Control Rotation"] = ctrlRot
    x.ControlTransform = ctrlTr
end
-- On a ladder the blueprint hangs the body on CurrentAttachmentTransform, which only the
-- player's own character gets: the puppet's body was drawn at the world's origin and the
-- other player was not seen on ladders (user 2026-12-24, stegklattra.lua). The offsets are
-- the climber's own values, measured from the character.
local ladderTr, attachTr
local function fromPuppet(l, yaw, ahead, down, turn)
    local r, h = math.rad(yaw), math.rad(yaw + turn) / 2
    return { Rotation = { X = 0, Y = 0, Z = math.sin(h), W = math.cos(h) },
        Translation = { X = l.X + math.cos(r) * ahead, Y = l.Y + math.sin(r) * ahead, Z = l.Z - down },
        Scale3D = { X = 1, Y = 1, Z = 1 } }
end
local function setLadder(puppet)
    local l, yaw = puppet:K2_GetActorLocation(), puppet:K2_GetActorRotation().Yaw
    ladderTr, attachTr = fromPuppet(l, yaw, 81, 62, -180), fromPuppet(l, yaw, 80, 582, -270)
end
local function writeOverride(ctx)
    if not (pawnAi and override) then return end
    pcall(function()
        local x = ctx:get()
        if x:GetAddress() ~= pawnAi then return end
        for k, v in pairs(override) do x[k] = v end
        if ladderTr then x.CurrentLadderTransform, x.CurrentAttachmentTransform = ladderTr, attachTr end
        if want and want.pitch then x.pitch = want.pitch end
        pcall(writeControl, x)
    end)
end

local function hookPawn()
    if hooked then return end
    hooked = true
    local ok, err = pcall(RegisterHook, ABP_UPDATE, writeOverride, writeOverride)
    if not ok then log("docka: kroken på animationsblueprinten gick inte: %s", tostring(err)) end
end

-- On the puppet's equipment layer, after its own update: the pose the sender's layer had
-- and the grip and rig weights a held weapon gives it.
local EQUIP_UPDATE = "/Game/Characters/Mannequins/Animations/ABP_Equipment_Base.ABP_Equipment_Base_C:BlueprintUpdateAnimation"
-- Written last on the puppet's layer. Without a camera its hands stood about 20 cm
-- above the player's own body's (bench 2026-12-17, handhojd.lua); IKOffset,
-- EquipmentOffset and pitch moved nothing, SpringTransform lowers them, damped: -45
-- gave 5-13 cm and looked better to the user, who wanted a little more (handsank.lua).
M.equipWrite = { SpringTransform = { Translation = { X = 0, Y = 0, Z = -60 }, Rotation = { X = 0, Y = 0, Z = 0, W = 1 }, Scale3D = { X = 1, Y = 1, Z = 1 } } }
local puppetMesh, equipHooked
local function writeEquip(ctx)
    if not (puppetMesh and want and want.pose) then return end
    pcall(function()
        local x = ctx:get()
        if x:GetOuter():GetAddress() ~= puppetMesh then return end
        local v = {}
        for f in want.pose:gmatch("[^:]+") do v[#v + 1] = tonumber(f) end
        if #v ~= #POSE_KEYS + 1 then return end
        x.PoseType = v[1]
        for i, k in ipairs(POSE_KEYS) do x[k] = v[i + 1] end
        if want.pitch then x.pitch = want.pitch end
        pcall(function() x.ControlTransform = ctrlTr end)
        for k, v in pairs(M.equipWrite) do pcall(function() x[k] = v end) end
    end)
end
local function hookEquip()
    if equipHooked then return end
    equipHooked = true
    local ok, err = pcall(RegisterHook, EQUIP_UPDATE, writeEquip, writeEquip)
    if not ok then log("docka: kroken på utrustningslagret gick inte: %s", tostring(err)) end
end

local SEAT_SLOT = "DefaultSlot"
local seatedPlaying = false
local equipLinked = false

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
    puppetMesh = puppet.Mesh:GetAddress()
    setControl(puppet:K2_GetActorRotation().Yaw, want and want.pitch or 0)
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
    if want and has("L") then setLadder(puppet) else ladderTr = nil end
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
            IsAlive = not has("X"), CraftWeight = has("B") and 1 or 0, bHasActiveSlotActor = has("G"),
        }
    end
    local armed = has("G")
    if armed ~= equipLinked then
        local cls = asset("equip")
        if cls then
            equipLinked = armed
            local ok, err = pcall(function()
                if armed then puppet.Mesh:LinkAnimClassLayers(cls) else puppet.Mesh:UnlinkAnimClassLayers(cls) end
            end)
            if armed then hookEquip() end
            log("docka: utrustningslagret %s%s", armed and "länkat" or "borttaget", ok and "" or (": " .. tostring(err)))
        end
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
    ladderTr = nil
    pawnAi, override, overrideKey, seatedPlaying, action, equipLinked = nil, nil, nil, false, nil, false
    ctrlRot, ctrlTr = nil, nil
end

return M
