-- The head lamp. The game toggles it in C++ (no hookable function on the
-- key), so the own lamp's light is polled and its state sent (lamp); the
-- other game shows a spot light on the puppet's head, with the lamp's own
-- intensity, cone, reach and colour. The glowstick's light goes the same way
-- (stick) and hangs in the puppet's hand.
local M = {}

local POLL_EVERY = 0.25
-- Without a lamp the search went through every spot light in the world four
-- times a second; a lamp found is now only checked (still there, still on the
-- own pawn) and a new search made at most this often (2026-11-21).
local FIND_EVERY = 1
local HEAD_UP, HEAD_AHEAD, PITCH = 160, 20, -10

local net, log, localPC, now, console, puppetFn
local lampPath, lastFind, lastPoll = nil, -100, -100
local sentState
-- kind: "SpotLight", or "PointLight" for the Nebula lamp, which shines all around.
local shown = { paths = {}, kind = "SpotLight", pending = nil, on = false, params = nil }
local stick = { paths = {}, kind = "PointLight", pending = nil, on = false, params = nil, hand = "hand_rSocket" }
local sentStick
local puppetAddr            -- the puppet the lights were last fastened to

local function pathOf(obj)
    return obj:GetFullName():match("%S+%s+(%S+)")
end

-- The own lamp: a SpotLightComponent (or PointLightComponent, its parent class) on a headlight actor fastened to the
-- own pawn.
local function onPawn(c, pawn)
    local o = c:GetOwner()
    if not (o and o:IsValid()) then return false end
    local pa = o:GetAttachParentActor()
    return pa and pa:IsValid() and pa:GetAddress() == pawn:GetAddress()
end

local function findLamp()
    lastFind = now()
    lampPath = nil
    local pawn = localPC().Pawn
    if not (pawn and pawn:IsValid()) then return end
    local ok, found = pcall(FindObjects, 0, "PointLightComponent", "", 0, 0x10, false)
    for _, c in ipairs((ok and found) or {}) do
        local okC, hit = pcall(function()
            if not c:IsValid() then return false end
            local o = c:GetOwner()
            if not (o and o:IsValid()) then return false end
            if not o:GetClass():GetFName():ToString():find("Headlight", 1, true) then return false end
            local pa = o:GetAttachParentActor()
            return pa and pa:IsValid() and pa:GetAddress() == pawn:GetAddress()
        end)
        if okC and hit then lampPath = pathOf(c) return end
    end
end

local function f2(v) return string.format("%.2f", tonumber(v) or 0) end

local function paramsOf(c)
    local col = c.LightColor
    return { f2(c.Intensity), f2(c.OuterConeAngle), f2(c.InnerConeAngle), f2(c.AttenuationRadius),
        tostring(col.R or 255), tostring(col.G or 255), tostring(col.B or 255),
        c:GetClass():GetFName():ToString() == "PointLightComponent" and "PointLight" or "SpotLight" }
end

-- gear.lua lists what is fastened to the own body once a second; a stick in the holster
-- hangs at another socket and is dark.
local function pollStick()
    local gear = require("gear")
    local params
    for _, path in ipairs(gear.weaponInHand and gear.weaponPaths or {}) do
        if path:find("Glowstick", 1, true) then
            local a = StaticFindObject(path)
            local c = a and a:IsValid() and not a.bHidden and a:GetComponentByClass(StaticFindObject("/Script/Engine.PointLightComponent"))
            if c and c:IsValid() and c:IsVisible() and (c.Intensity or 0) > 0
                and a:GetAttachParentSocketName():ToString():find("hand", 1, true) then params = paramsOf(c) end
        end
    end
    local state = params and table.concat(params, "|") or "0"
    if state == (sentStick or "0") then return end
    sentStick = state
    if params then net.send("stick", "1", table.unpack(params)) else net.send("stick", "0") end
    log("lysstav: %s", params and "i handen" or "borta")
end

local function poll()
    lastPoll = now()
    if lampPath then
        local found = StaticFindObject(lampPath)
        local pawn = localPC().Pawn
        local okM, mine = pcall(function() return found and found:IsValid() and pawn and pawn:IsValid() and onPawn(found, pawn) end)
        if not (okM and mine) then lampPath = nil end
    end
    if not lampPath and now() - lastFind >= FIND_EVERY then findLamp() end
    local c = lampPath and StaticFindObject(lampPath)
    local on, params = false, {}
    if c and c:IsValid() then
        local okV, v = pcall(function() return c:IsVisible() and (c.Intensity or 0) > 0 end)
        on = okV and v or false
        if on then
            pcall(function() params = paramsOf(c) end)
        end
    end
    local state = on and ("1|" .. table.concat(params, "|")) or "0"
    if state ~= sentState then
        sentState = state
        if on then net.send("lamp", "1", table.unpack(params)) else net.send("lamp", "0") end
        log("lampa: %s", on and "på" or "av")
    end
end

-- The other player's lamp ----------------------------------------------------

local function listLights(kind)
    local set = {}
    local ok, found = pcall(FindObjects, 0, kind, "", 0, 0x10, false)
    for _, a in ipairs((ok and found) or {}) do pcall(function() set[a:GetAddress()] = a end) end
    return set
end

local function applyShown(shown)
    local puppet = puppetFn()
    if not (puppet and puppet:IsValid()) then return end
    for kind, path in pairs(shown.paths) do
        local other = kind ~= shown.kind and StaticFindObject(path)
        if other and other:IsValid() then other.LightComponent:SetVisibility(false, false) end
    end
    local a = shown.paths[shown.kind] and StaticFindObject(shown.paths[shown.kind])
    if not (a and a:IsValid()) then
        if not shown.on then return end
        if shown.pending and shown.pending.kind == shown.kind and now() - shown.pending.t < 3 then
            for addr, s in pairs(listLights(shown.kind)) do
                if not shown.pending.before[addr] and not s:GetFullName():find("Default__", 1, true) then
                    shown.paths[shown.kind], shown.pending = pathOf(s), nil
                    a = s
                    break
                end
            end
            if not a then return end
        else
            shown.pending = { before = listLights(shown.kind), t = now(), kind = shown.kind }
            console("summon " .. shown.kind)
            return
        end
    end
    local l = a.LightComponent or a.SpotLightComponent
    if not (l and l:IsValid()) then return end
    local pa
    pcall(function() pa = a:GetAttachParentActor() end)
    if not (pa and pa:IsValid() and pa:GetAddress() == puppet:GetAddress()) then
        pcall(function() l:SetMobility(2) end)
        pcall(function() a.RootComponent:SetMobility(2) end)
        if shown.hand then
            a:K2_AttachToComponent(require("anim").mesh(puppet), FName(shown.hand), 2, 2, 2, false)
        else
            a:K2_AttachToActor(puppet, FName("None"), 0, 0, 0, false)
            -- The puppet's character looks along the actor's right vector.
            a.RootComponent:K2_SetRelativeLocationAndRotation({ X = 0, Y = HEAD_AHEAD, Z = HEAD_UP },
                Rot(PITCH, 90, 0), false, {}, true)
        end
        log("lampa: kompisens %s fäst vid dockan", shown.hand and "lysstav" or "lampa")
    end
    local p = shown.params
    if p then
        pcall(function() l:SetIntensity(p[1]) end)
        if shown.kind == "SpotLight" then
            pcall(function() l:SetOuterConeAngle(p[2]) end)
            pcall(function() l:SetInnerConeAngle(p[3]) end)
        end
        pcall(function() l:SetAttenuationRadius(p[4]) end)
        pcall(function() l:SetLightColor({ R = p[5] / 255, G = p[6] / 255, B = p[7] / 255, A = 1 }, true) end)
    end
    pcall(function() l:SetVisibility(shown.on, false) end)
    shown.dirty = false
end

function M.init(netModule, logFn, localPCFn, nowFn, consoleFn, puppetFunction)
    net, log, localPC, now, console, puppetFn = netModule, logFn, localPCFn, nowFn, consoleFn, puppetFunction
end

function M.reset()
    lampPath, lastFind, lastPoll, sentState = nil, -100, -100, nil
    shown = { paths = {}, kind = "SpotLight", pending = nil, on = false, params = nil }
    stick = { paths = {}, kind = "PointLight", pending = nil, on = false, params = nil, hand = "hand_rSocket" }
    sentStick, puppetAddr = nil, nil
end

-- A light already on when the guest joins was sent while nobody was there: said again.
function M.peerJoined() sentState, sentStick = nil, nil end

-- The puppet is made anew at times (main.lua); the light hung on the old one.
local function followPuppet()
    local puppet = puppetFn()
    if not (puppet and puppet:IsValid()) then return end
    local addr = puppet:GetAddress()
    if addr == puppetAddr then return end
    puppetAddr = addr
    for _, s in ipairs({ shown, stick }) do if s.on then s.dirty = true end end
end

function M.tick()
    if now() - lastPoll >= POLL_EVERY then poll() pcall(pollStick) pcall(followPuppet) end
    for _, s in ipairs({ shown, stick }) do
        if s.dirty or s.pending or (s.on and not s.paths[s.kind]) then
            local ok, err = pcall(applyShown, s)
            if not ok then log("lampa-fel: %s", tostring(err)) s.dirty = false end
        end
        -- One at a time: the new light is told by what was not there before.
        if s.pending then break end
    end
end

function M.handle(msg)
    if msg[1] ~= "lamp" and msg[1] ~= "stick" then return false end
    local s = msg[1] == "lamp" and shown or stick
    s.on = msg[3] == "1"
    if s.on then
        s.params = {}
        s.kind = msg[11] == "PointLight" and "PointLight" or "SpotLight"
        for i = 4, 10 do s.params[#s.params + 1] = tonumber(msg[i]) or 0 end
    end
    s.dirty = true
    return true
end

return M
