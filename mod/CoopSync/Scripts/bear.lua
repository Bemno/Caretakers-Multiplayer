-- The companion bear (BP_NPC_Teddy_C). Each bear runs in the game of the player it
-- belongs to: there its AI follows that player and fetches. The other game shows a
-- copy with the AI and movement off, placed every frame. As one of the host's
-- creatures (npc.lua) the guest's own bear was hidden and fell out of the world,
-- and the copy of the host's shut down (bench 2026-12-24).
--
-- A copy is made from the item, like the game makes one: made with SpawnAIFromClass
-- it lost its power within seconds. The host's world is the one saved, so the copy
-- there is what keeps the guest's bear; whose it is stands in bjornar_<world>.txt.
local M = {}

local native = require("native")

local CLASS = "BP_NPC_Teddy_C"
local COMPANION = "/Script/Voyage.VoyageCompanionCharacter"
local ITEM = "/Game/Data/Assets/NPC/DA_NPC_Teddy.DA_NPC_Teddy"
local PERSIST_CLASS = "/Script/Voyage.VoyagePersistentActorComponent"
local KML = "/Script/Engine.Default__KismetMathLibrary"
local SCAN_EVERY, LIST_EVERY, POSE_EVERY = 1, 2, 0.05
local RENDER_DELAY = 0.15
local MAKE_TIMEOUT, MAKE_REACH = 5, 1000
local HELD_FRESH = 0.6
-- WorldStatic, WorldDynamic, physics bodies and vehicles: a copy must not push the boat.
local CHANNELS = { 0, 1, 5, 6, 7 }

local net, log, localPC, now, props, lobby, isHost, ioName
local bears = {}             -- key -> { path, id, new }
local roles = {}             -- key -> "host" | "guest"
local settled = {}           -- actor path -> true: part of the world the guest was sent
local buf, offset = {}, {}   -- key -> poses from the other game / clock offset
local heldByPeer = {}        -- key -> time of the last pose for a bear of mine
local calm = {}              -- actor path -> saved collision answers while a copy
local shown = {}             -- key -> behaviour last set here from the other game
local carried = {}           -- key -> wire id of what it holds
local making                 -- { key, before, x, y, z, t }
local guestIds               -- host: local save id -> true
local lastScan, lastList, lastPose = -100, -100, -100

local function me() return isHost and "host" or "guest" end
local function pathOf(o) return o:GetFullName():match("%S+%s+(%S+)") end
local function f1(v) return string.format("%.1f", v or 0) end
local function wrap(a) return (a + 180) % 360 - 180 end

local function actorOf(key)
    local b = bears[key]
    local a = b and StaticFindObject(b.path)
    if a and a:IsValid() and a.RootComponent and a.RootComponent:IsValid() then return a end
end

local function mine(key) return roles[key] == me() end

function M.isCompanion(a)
    local c = StaticFindObject(COMPANION)
    return c and c:IsValid() and a:IsA(c)
end

local function filePath()
    local world = isHost and lobby.home()
    return world and ("ue4ss/Mods/CoopSync/io/" .. ioName .. "/bjornar_" .. world .. ".txt")
end

local function loadFile()
    guestIds = {}
    local path = filePath()
    local f = path and io.open(path, "r")
    if not f then return end
    for line in f:lines() do if line:match("^%-?%d+$") then guestIds[line] = true end end
    f:close()
end

local function saveFile()
    local path = filePath()
    local f = path and io.open(path, "w")
    if not f then return end
    for id in pairs(guestIds) do f:write(id, "\n") end
    f:close()
end

local function calmDown(a)
    local path = pathOf(a)
    if calm[path] then return end
    local kept = { capsule = {}, mesh = {} }
    calm[path] = kept
    pcall(function() a.Controller:StopMovement() end)
    pcall(function() a.Controller:SetActorTickEnabled(false) end)
    pcall(function() a.Controller.StateTreeAI:SetComponentTickEnabled(false) end)
    pcall(function() a.CharacterMovement:SetComponentTickEnabled(false) end)
    pcall(function() a.BP_BuoyancyComponent:SetComponentTickEnabled(false) end)
    for name, c in pairs({ capsule = a.CapsuleComponent, mesh = a.Mesh }) do
        for _, ch in ipairs(CHANNELS) do
            pcall(function()
                kept[name][ch] = c:GetCollisionResponseToChannel(ch)
                c:SetCollisionResponseToChannel(ch, 0)
            end)
        end
    end
    log("björn: %s visas som kopia", path:match("[^.]+$"))
end

local function wakeUp(a)
    local path = pathOf(a)
    local kept = calm[path]
    if not kept then return end
    calm[path] = nil
    for name, c in pairs({ capsule = a.CapsuleComponent, mesh = a.Mesh }) do
        for ch, r in pairs(kept[name]) do pcall(function() c:SetCollisionResponseToChannel(ch, r) end) end
    end
    pcall(function() a.BP_BuoyancyComponent:SetComponentTickEnabled(true) end)
    pcall(function() a.CharacterMovement:SetComponentTickEnabled(true) end)
    pcall(function() a.Controller.StateTreeAI:SetComponentTickEnabled(true) end)
    pcall(function() a.Controller:SetActorTickEnabled(true) end)
    log("björn: %s styrs här", path:match("[^.]+$"))
end

local function heldNow(key) return heldByPeer[key] and now() - heldByPeer[key] < HELD_FRESH end

-- The puppet is a player character too, and a bear must not take it for its own player.
local function leadByMe(a)
    local pawn = localPC().Pawn
    local c = a.Controller
    if not (pawn and pawn:IsValid() and c and c:IsValid()) then return end
    local l = c.Leader
    if not (l and l:IsValid() and l:GetAddress() == pawn:GetAddress()) then
        c:SetLeader(pawn)
        log("björn: %s följer mig", a:GetFName():ToString())
    end
end

local function idOf(a)
    local pc = a:GetComponentByClass(StaticFindObject(PERSIST_CLASS))
    if not (pc and pc:IsValid()) then return nil end
    local id = pc.PersistentUniqueId
    if not id or id == 0 then return nil end
    return tostring(id), pc
end

local function fromSave(pc)
    local ok, zone = pcall(function() return pc.LastStoredZoneId:ToString() end)
    return ok and zone ~= "None" and zone ~= ""
end

local function claimMade(a, path, id, pc)
    if not making or making.before[path] then return false end
    local l = a:K2_GetActorLocation()
    if (l.X - making.x) ^ 2 + (l.Y - making.y) ^ 2 + (l.Z - making.z) ^ 2 > MAKE_REACH ^ 2 then return false end
    local key = making.key
    making = nil
    props.alias(key, id, pc)
    props.claimedPaths[path] = true
    roles[key] = isHost and "guest" or "host"
    bears[key] = { path = path, id = id }
    if isHost then guestIds[id] = true saveFile() end
    log("björn: den andras %s finns här som %s", key, path:match("[^.]+$"))
    pcall(props.claimed, key)
    return true
end

local function scan()
    local there = {}
    for _, a in ipairs(native.all(CLASS) or {}) do
        pcall(function()
            if not a:IsValid() or not a:GetFullName():find(":PersistentLevel.", 1, true) then return end
            if not (a.RootComponent and a.RootComponent:IsValid()) then return end
            local id, pc = idOf(a)
            if not id then return end
            local path = pathOf(a)
            local key = props.wire(id)
            if not (bears[key] and bears[key].path == path) then
                if claimMade(a, path, id, pc) then
                    key = props.wire(id)
                else
                    local new = not settled[path] and not fromSave(pc)
                    if new then
                        props.registerOwn(id, pc)
                        key = props.wire(id)
                    end
                    bears[key] = { path = path, id = id, new = new }
                    if isHost then roles[key] = guestIds[id] and "guest" or "host"
                    elseif new then roles[key] = "guest" end
                    log("björn: %s (%s) %s, %s", key, path:match("[^.]+$"), new and "ny här" or "ur sparningen", roles[key] or "ägare okänd")
                end
            end
            there[key] = true
        end)
    end
    for key in pairs(bears) do
        if not there[key] then
            log("björn: %s finns inte längre här", key)
            bears[key], buf[key], carried[key], shown[key] = nil, nil, nil, nil
        end
    end
    if making and now() - making.t > MAKE_TIMEOUT then
        log("björn: kopian av %s kom aldrig", making.key)
        making = nil
    end
end

local function make(key, x, y, z)
    local item = StaticFindObject(ITEM)
    if not (item and item:IsValid()) then
        pcall(LoadAsset, (ITEM:match("^(.-)%.")))
        item = StaticFindObject(ITEM)
    end
    if not (item and item:IsValid()) then log("björn: hittar inte föremålet") return end
    local before = {}
    for _, a in ipairs(native.all(CLASS) or {}) do pcall(function() before[pathOf(a)] = true end) end
    making = { key = key, before = before, x = x, y = y, z = z, t = now() }
    local ok, err = pcall(function()
        StaticFindObject("/Script/Voyage.Default__VoyageInventoryUtils"):SpawnActorsForItems(localPC():GetWorld(),
            { Translation = { X = x, Y = y, Z = z }, Rotation = { X = 0, Y = 0, Z = 0, W = 1 }, Scale3D = { X = 1, Y = 1, Z = 1 } },
            { [item] = 1 }, { bSimulatePhysics = false, bAwake = true }, 0)
    end)
    log("björn: gör kopia av den andras %s: %s", key, ok and "ok" or tostring(err))
end

-- On a boat the pose is the boat's: the boat is not at the same place in both games.
local function sendPose(key, a)
    local l, yaw = a:K2_GetActorLocation(), a:K2_GetActorRotation().Yaw
    local b = props.boatAt(l)
    local bk = ""
    if b then
        for k, x in pairs(require("boat").list()) do if x:GetAddress() == b:GetAddress() then bk = k end end
    end
    if bk ~= "" then
        l = StaticFindObject(KML):InverseTransformLocation(b:GetTransform(), l)
        yaw = wrap(yaw - b:K2_GetActorRotation().Yaw)
    end
    net.send("bear", key, string.format("%.3f", require("boat").frameNow()), bk, f1(l.X), f1(l.Y), f1(l.Z), f1(yaw))
end

local function sendList()
    local out = {}
    for key, b in pairs(bears) do
        local a = roles[key] and (isHost or mine(key)) and actorOf(key)
        if a then
            local l = a:K2_GetActorLocation()
            out[#out + 1] = table.concat({ key, roles[key] == "guest" and "g" or "h", (b.new and mine(key)) and "n" or "",
                tostring(a:GetBehaviour()), string.format("%.3f", a:GetBatteryFraction()), f1(l.X), f1(l.Y), f1(l.Z) }, ",")
        end
    end
    if #out > 0 then net.send("bears", table.concat(out, ";")) end
end

local function wireOfItem(item)
    if not (item and item:IsValid()) then return "" end
    local id = idOf(item)
    return id and props.wire(id) or ""
end

-- What the bear holds is streamed like a thing let go of (props.lua). The copy does not
-- hold it itself: PickUp refuses a thing fastened to the boat, and the grip is a
-- physical one a copy loses within a second (bench 2026-12-25, bjornlyft.lua).
local function followCarried(key, a)
    local w = wireOfItem(a:GetCarriedItem())
    local old = carried[key] or ""
    if w ~= old then
        carried[key] = w
        log("björn: %s %s", key, w ~= "" and ("bär " .. w) or ("lade ner " .. old))
    end
    for _, id in ipairs({ w, w ~= old and old or "" }) do
        local pc = id ~= "" and props.findById(id)
        local thing = pc and pc:IsValid() and pc:GetOwner()
        if thing and thing:IsValid() then props.keepWatch(id, thing.RootComponent) end
    end
end

-- Both bears see the same things: one the other game already moves is left to it, and
-- when both took it at once the host's keeps it.
local function yield(key, a)
    local c = a.Controller
    local target, holds = c.FetchTarget, a:GetCarriedItem()
    target = target and target:IsValid() and target:GetAddress()
    holds = not isHost and holds and holds:IsValid() and holds:GetAddress()
    if not target and not holds then return end
    props.eachPeerMoved(function(thing)
        local addr = thing:GetAddress()
        if addr == holds then
            a:PutDown()
            c:ClearFetchTarget(true)
            log("björn: %s släpper det värdens björn också tog", key)
        elseif addr == target and not a:IsCarryingItem() then
            c:ClearFetchTarget(true)
            log("björn: %s låter den andra ta %s", key, thing:GetFName():ToString())
        end
    end)
end

function M.tick()
    if not guestIds then loadFile() end
    local t = now()
    if t - lastScan >= SCAN_EVERY then
        lastScan = t
        scan()
        for key in pairs(bears) do
            pcall(function()
                local a = actorOf(key)
                if a and mine(key) and not heldNow(key) then leadByMe(a) end
            end)
        end
    end
    for key in pairs(bears) do
        local ok, err = pcall(function()
            local a = actorOf(key)
            if not a then return end
            if mine(key) then
                if heldNow(key) then calmDown(a) else wakeUp(a) yield(key, a) followCarried(key, a) end
            else
                calmDown(a)
                local b = a:GetBehaviour()
                if shown[key] and b ~= shown[key] then
                    shown[key] = b
                    net.send("bearcmd", key, tostring(b))
                    log("björn: %s fick läge %s av mig", key, tostring(b))
                end
            end
        end)
        if not ok then log("björn: %s: %s", key, tostring(err)) end
    end
    if t - lastList >= LIST_EVERY then lastList = t sendList() end
end

local function lerp(a, b, t) return a + (b - a) * t end

local function place(key, a)
    local q = buf[key]
    if not q or #q == 0 then return end
    local rt = require("boat").frameNow() - offset[key] - RENDER_DELAY
    local s = q[#q]
    for i = #q - 1, 1, -1 do
        local x, y = q[i], q[i + 1]
        if x.st <= rt and rt <= y.st and x.boat == y.boat then
            local k = (rt - x.st) / math.max(y.st - x.st, 0.001)
            s = { boat = x.boat, x = lerp(x.x, y.x, k), y = lerp(x.y, y.y, k), z = lerp(x.z, y.z, k), yaw = x.yaw + wrap(y.yaw - x.yaw) * k }
            break
        end
    end
    local loc, yaw = { X = s.x, Y = s.y, Z = s.z }, s.yaw
    if s.boat ~= "" then
        local b = require("boat").find(s.boat)
        if not b then return end
        loc = StaticFindObject(KML):TransformLocation(b:GetTransform(), loc)
        yaw = yaw + b:K2_GetActorRotation().Yaw
    end
    a:K2_SetActorLocationAndRotation(loc, Rot(0, yaw, 0), false, {}, true)
    local x, y = q[#q - 1], q[#q]
    if x and x.boat == y.boat then
        local dt = math.max(y.st - x.st, 0.001)
        local v = { X = (y.x - x.x) / dt, Y = (y.y - x.y) / dt, Z = 0 }
        pcall(function() a.LocomotionVelocity = v end)
        pcall(function() a.CharacterMovement.Velocity = v end)
    end
end

function M.frame()
    if next(bears) == nil then return end
    local t = now()
    local send = t - lastPose >= POSE_EVERY
    if send then lastPose = t end
    for key in pairs(bears) do
        pcall(function()
            local a = roles[key] and actorOf(key)
            if not a then return end
            local drive = mine(key) and not heldNow(key)
            -- Lifted by the player here: the one who holds it moves it.
            if not mine(key) and a:IsCarried() then drive = true end
            if drive then
                if send then sendPose(key, a) end
            else
                place(key, a)
            end
        end)
    end
end

function M.handle(msg)
    local kind, key = msg[1], msg[3]
    if kind == "bear" then
        local st = tonumber(msg[4]) or now()
        local off = now() - st
        if not offset[key] or off < offset[key] then offset[key] = off end
        local q = buf[key] or {}
        buf[key] = q
        q[#q + 1] = { st = st, boat = msg[5] or "", x = tonumber(msg[6]), y = tonumber(msg[7]), z = tonumber(msg[8]), yaw = tonumber(msg[9]) or 0 }
        while #q > 12 do table.remove(q, 1) end
        if mine(key) then heldByPeer[key] = now() end
        return true
    elseif kind == "bears" then
        local theirs = isHost and "guest" or "host"
        for entry in (key or ""):gmatch("[^;]+") do
            local k, who, new, beh, bat, x, y, z = entry:match("^([^,]+),(%a),(%a?),([^,]*),([^,]*),([^,]*),([^,]*),([^,]*)$")
            if k then
                who = who == "g" and "guest" or "host"
                if not isHost and roles[k] ~= who then
                    roles[k] = who
                    log("björn: %s är %s", k, who == "guest" and "min" or "värdens")
                end
                local a = who == theirs and actorOf(k)
                if a then
                    if roles[k] == theirs then
                        local b = tonumber(beh)
                        if b and shown[k] ~= b then shown[k] = b a:SetBehaviour(b) end
                        pcall(function()
                            local m = a.PlayerModuleComponent
                            local diff = tonumber(bat) * m:GetMaxResourceAmount(0) - m:GetResourceAmount(0)
                            if math.abs(diff) > 0.01 * m:GetMaxResourceAmount(0) then m:AddResource(0, diff) end
                        end)
                    end
                elseif who == theirs and new == "n" and not bears[k] and not making then
                    make(k, tonumber(x), tonumber(y), tonumber(z))
                end
            end
        end
        return true
    elseif kind == "bearcmd" then
        local a = mine(key) and actorOf(key)
        local b = tonumber(msg[4])
        if a and b then
            a:SetBehaviour(b)
            log("björn: %s får läge %d av den andra", key, b)
        end
        return true
    end
    return false
end

-- Host: the guest gets this world as saved, with every bear in it under the save's id.
function M.peerJoined()
    for _, b in pairs(bears) do settled[b.path] = true end
    bears, roles, buf, offset, heldByPeer, shown, carried, making = {}, {}, {}, {}, {}, {}, {}, nil
    lastScan = -100
end

function M.reset()
    M.peerJoined()
    settled, calm, guestIds = {}, {}, nil
    lastList, lastPose = -100, -100
end

function M.init(netModule, logFn, localPCFn, nowFn, propsModule, lobbyModule, host, io)
    net, log, localPC, now, props, lobby, isHost, ioName = netModule, logFn, localPCFn, nowFn, propsModule, lobbyModule, host, io
end

return M
