-- The electric pistol's lightning. A shot shows the weapon's ray spline meshes
-- (RaysCyl) for about 0.1 s, with start and end in world space (from the
-- muzzle to where the bolts strike; tested 2026-11-18). The firing game polls
-- them every frame and sends the rays of each shot; the other game draws the
-- same rays from spline meshes of its own for as long.
local M = {}
local anim = require("anim")
local net, log, localPC, now

local SPLINE_CLASS = "/Script/Engine.SplineMeshComponent"
local REFRESH_SECONDS, SHOW_SECONDS = 2, 0.12

local rays, lastRefresh = {}, -100   -- own weapon's ray component paths
local wasVisible = false
local lastSentAt = 0

local function pathOf(o) return o:GetFullName():match("%S+%s+(%S+)") end
local UEHelpers = require("UEHelpers")
local function v3(v) return string.format("%.0f,%.0f,%.0f", v.X, v.Y, v.Z) end

function M.init(netModule, logFn, localPCFn, nowFn)
    net, log, localPC, now = netModule, logFn, localPCFn, nowFn
end

local function refresh()
    lastRefresh = now()
    rays = {}
    local okG, gear = pcall(require, "gear")
    if not okG then return end
    for _, path in ipairs(gear.weaponPaths or {}) do
        local a = StaticFindObject(path)
        if a and a:IsValid() then
            for _, e in ipairs(a:K2_GetComponentsByClass(StaticFindObject(SPLINE_CLASS)) or {}) do
                local c = e.get and e:get() or e
                rays[#rays + 1] = pathOf(c)
            end
        end
    end
end

-- Sending: every frame, cheap (a visibility read per ray).
local function poll()
    if now() - lastRefresh >= REFRESH_SECONDS then refresh() end
    if #rays == 0 then wasVisible = false return end
    local visible, parts, material, mesh = false, {}, nil, nil
    for _, path in ipairs(rays) do
        local c = StaticFindObject(path)
        if c and c:IsValid() and c:IsVisible() then
            visible = true
            -- The rays' thickness and axis too: without them the copies were
            -- drawn at scale 1, a broad sheet out of the puppet (2026-11-18).
            local ss, es, ws = c:GetStartScale(), c:GetEndScale(), c:K2_GetComponentScale()
            parts[#parts + 1] = table.concat({ v3(c:GetStartPosition()), v3(c:GetStartTangent()),
                v3(c:GetEndPosition()), v3(c:GetEndTangent()),
                string.format("%.4f,%.4f,%.4f,%.4f,%d", ss.X, ss.Y, es.X, es.Y, c:GetForwardAxis()),
                string.format("%.4f,%.4f,%.4f", ws.X, ws.Y, ws.Z) }, ",")
            if not mesh then
                mesh = c.StaticMesh and c.StaticMesh:IsValid() and pathOf(c.StaticMesh)
                local m = c:GetMaterial(0)
                material = m and m:IsValid() and pathOf(m)
            end
        end
    end
    -- A new shot, or the rays moved while the trigger is held.
    if visible and (not wasVisible or now() - lastSentAt >= 0.1) then
        lastSentAt = now()
        net.send("zap", mesh or "-", material or "-", table.concat(parts, ";"))
    end
    wasVisible = visible
end

-- Muzzle flashes of the projectile weapons. Each shot adds a sound component
-- to the held weapon (bolt sniper, 2026-11-18); the flash itself is a Niagara
-- system spawned loose in the world. A new sound only opens a short window in
-- which a muzzle system that has just started near the weapon is the shot:
-- the bolt's second sound after a shot was taken for a shot of its own, and
-- the other player saw two flashes (user 2026-12-17). The flash goes relative
-- to the hand socket and is played attached to the puppet's hand; at a world
-- place it hung behind the moving puppet.
local AUDIO_CLASS = "/Script/Engine.AudioComponent"
local SHOT_WINDOW = 0.2
local MUZZLE_REACH = 300
local held, heldSounds = nil, -1
local shotUntil = 0
local muzzleSeen = {}      -- address -> path: a muzzle system flashed and still active

local function heldWeapon()
    local okG, gear = pcall(require, "gear")
    if not okG then return nil end
    for _, path in ipairs(gear.weaponPaths or {}) do
        local a = StaticFindObject(path)
        if a and a:IsValid() and a.RootComponent:GetAttachSocketName():ToString():find("hand", 1, true) then return a end
    end
end

-- The muzzle system that started since the last flash, near the weapon, or nil.
local function newMuzzle(a)
    local wl = a:K2_GetActorLocation()
    local ok, list = pcall(require("native").all, "NiagaraComponent", 0x10)
    for _, c in ipairs((ok and list) or {}) do
        local okC, hit = pcall(function()
            if not c:IsValid() or muzzleSeen[c:GetAddress()] or not c:IsActive() then return false end
            local sys = c:GetAsset()
            local name = sys and sys:IsValid() and sys:GetFName():ToString() or ""
            if not name:find("Muzzle", 1, true) then return false end
            local l = c:K2_GetComponentLocation()
            return (l.X - wl.X) ^ 2 + (l.Y - wl.Y) ^ 2 + (l.Z - wl.Z) ^ 2 < MUZZLE_REACH ^ 2
        end)
        if okC and hit then return c end
    end
end

-- A flashed system counts again once it has gone out (the game may reuse it).
local function rearmMuzzles()
    for addr, path in pairs(muzzleSeen) do
        local c = StaticFindObject(path)
        if not (c and c:IsValid()) or not c:IsActive() then muzzleSeen[addr] = nil end
    end
end

-- Automatic fire keeps one sound and one muzzle system going, so only the first
-- shot of a burst was seen (bench 2026-12-21: 1 flash for ~70 shots). A bolt
-- weapon's ammo count falls once a shot: each fall sends the weapon's flash again.
local heldAmmo, lastFlash = nil, {}      -- lastFlash: weapon class -> the fxh fields

local function pollShots()
    rearmMuzzles()
    local a = heldWeapon()
    if not a then held, heldSounds, shotUntil, heldAmmo = nil, -1, 0, nil return end
    if held ~= a:GetAddress() then heldAmmo = nil end
    local cls = a:GetClass():GetFName():ToString()
    if cls:find("Bolt", 1, true) then
        local ammo = a:GetCurrentAmmoAmount()
        local fired = heldAmmo and ammo < heldAmmo
        heldAmmo = ammo
        if lastFlash[cls] then
            held = a:GetAddress()
            if fired then net.send("fxh", table.unpack(lastFlash[cls])) end
            return
        end
        if fired then shotUntil = now() + SHOT_WINDOW end
    end
    local n = #(a:K2_GetComponentsByClass(StaticFindObject(AUDIO_CLASS)) or {})
    local addr = a:GetAddress()
    if held ~= addr then held, heldSounds, shotUntil = addr, n, 0 return end
    if n > heldSounds and not a:GetClass():GetFName():ToString():find("Electric", 1, true) then shotUntil = now() + SHOT_WINDOW end
    heldSounds = n
    if now() > shotUntil then return end
    local c = newMuzzle(a)
    if not c then return end
    shotUntil = 0
    muzzleSeen[c:GetAddress()] = pathOf(c)
    local root = a.RootComponent
    local socket = root:GetAttachSocketName():ToString()
    local body = root:GetAttachParent()
    local kml = UEHelpers.GetKismetMathLibrary()
    local st = body:GetSocketTransform(FName(socket), 0)
    local l = kml:InverseTransformLocation(st, c:K2_GetComponentLocation())
    local r = kml:InverseTransformRotation(st, c:K2_GetComponentRotation())
    lastFlash[cls] = { pathOf(c:GetAsset()), socket, v3(l), string.format("%.1f,%.1f,%.1f", r.pitch or RotP(r) or 0, r.Yaw or 0, r.Roll or 0) }
    net.send("fxh", table.unpack(lastFlash[cls]))
    log("mynning: skott med %s, %s", a:GetClass():GetFName():ToString(), c:GetAsset():GetFName():ToString())
end

-- Effects on the held weapon (the flamethrower's flame, smoke and heat haze
-- are Niagara components on it, 2026-11-20): each one switching on or off
-- is sent with its place relative to the hand bone; the other game runs the
-- same system attached to the puppet's hand.
local NIAGARA_CLASS = "/Script/Niagara.NiagaraComponent"
-- Firing adds components of its own (the flame jet was not among those on the
-- weapon when drawn, 2026-11-20), so the list is read again now and then.
local FX_RESCAN = 0.3
local fxHeld, fxComps, fxOn, fxScanAt = nil, {}, {}, -100

-- The game drives the effects through float user parameters: the flame pistol's fire has
-- Multiplier 0 of itself, so the copy at the puppet ran but showed nothing (bench
-- 2026-12-21, fxparam.lua). Read from the component's own store, sent while it is on.
local FX_PARAMS = { ["User.Multiplier"] = "Multiplier", ["User.Charge"] = "Charge", ["User.Amount"] = "Amount",
    ["User.RefractionPower"] = "RefractionPower" }
local FX_PARAM_EVERY = 0.1

local function fxParams(c)
    local store, out = c.OverrideParameters, {}
    local offsets, data = store.SortedParameterOffsets, store.ParameterData
    for i = 1, #offsets do
        local name = FX_PARAMS[offsets[i].Name:ToString()]
        if name then
            local o = offsets[i].Offset
            local v = string.unpack("<f", string.char(data[o + 1], data[o + 2], data[o + 3], data[o + 4]))
            out[#out + 1] = string.format("%s:%.2f", name, v)
        end
    end
    return table.concat(out, ",")
end

local function setFxParams(c, s)
    for name, v in (s or ""):gmatch("(%a+):([%d%.%-]+)") do c:SetVariableFloat(FName(name), tonumber(v) or 0) end
end

local function pollWeaponFx()
    local a = heldWeapon()
    local addr = a and a:GetAddress()
    if addr ~= fxHeld then
        for key in pairs(fxOn) do net.send("wfx", key, "0") end
        fxHeld, fxComps, fxOn, fxScanAt = addr, {}, {}, -100
        if not a then return end
    end
    if not a then return end
    if now() - fxScanAt >= FX_RESCAN then
        fxScanAt = now()
        -- Grinding makes new effect components and drops old ones; the list grew
        -- without end while the dismantle tool was used (2026-11-20).
        local alive = {}
        for _, f in ipairs(fxComps) do
            local c = StaticFindObject(f.path)
            if c and c:IsValid() then alive[#alive + 1] = f
            elseif fxOn[f.key] then net.send("wfx", f.key, "0") fxOn[f.key] = nil end
        end
        fxComps = alive
        local seen = {}
        for _, f in ipairs(fxComps) do seen[f.path] = true end
        for _, e in ipairs(a:K2_GetComponentsByClass(StaticFindObject(NIAGARA_CLASS)) or {}) do
            local c = e.get and e:get() or e
            local p = pathOf(c)
            if not seen[p] then
                fxComps[#fxComps + 1] = { key = c:GetFName():ToString(), path = p }
                log("vapeneffekter: %s får %s", a:GetClass():GetFName():ToString(), c:GetFName():ToString())
            end
        end
    end
    for _, f in ipairs(fxComps) do
        local c = StaticFindObject(f.path)
        local on = c and c:IsValid() and c:IsActive() and c:IsVisible()
        if on and not fxOn[f.key] then
            local sys = c:GetAsset()
            if sys and sys:IsValid() then
                local root = a.RootComponent
                local socket = root:GetAttachSocketName():ToString()
                local body = root:GetAttachParent()
                local kml = UEHelpers.GetKismetMathLibrary()
                local st = body:GetSocketTransform(FName(socket), 0)
                local l = kml:InverseTransformLocation(st, c:K2_GetComponentLocation())
                local r = kml:InverseTransformRotation(st, c:K2_GetComponentRotation())
                net.send("wfx", f.key, "1", pathOf(sys), socket, v3(l), string.format("%.1f,%.1f,%.1f", r.pitch or r.Pitch or 0, r.Yaw or 0, r.Roll or 0))
                f.params, f.paramsAt = nil, -100
                log("vapeneffekt på: %s", sys:GetFName():ToString())
            end
            fxOn[f.key] = true
        elseif not on and fxOn[f.key] then
            net.send("wfx", f.key, "0")
            fxOn[f.key] = nil
        end
        if on and fxOn[f.key] and now() - (f.paramsAt or -100) >= FX_PARAM_EVERY then
            f.paramsAt = now()
            local p = fxParams(c)
            if p ~= "" and p ~= f.params then
                f.params = p
                net.send("wfx", f.key, "p", p)
            end
        end
    end
end

-- Drawing at the other game.
local drawn = {}           -- ray component paths on this side
local hideAt = 0
local drawnFor             -- puppet address the components belong to
local cache = {}

local function load(path)
    if not path or path == "-" then return nil end
    local o = cache[path]
    if o and o:IsValid() then return o end
    o = StaticFindObject(path)
    if not (o and o:IsValid()) then
        local ok, l = pcall(LoadAsset, path)
        o = ok and l or nil
    end
    if o and o:IsValid() then cache[path] = o return o end
end

local IDENTITY = { Translation = { X = 0, Y = 0, Z = 0 }, Rotation = { X = 0, Y = 0, Z = 0, W = 1 }, Scale3D = { X = 1, Y = 1, Z = 1 } }

local function rayComponent(puppet, i, mesh, material)
    local c = drawn[i] and StaticFindObject(drawn[i])
    if c and c:IsValid() then return c end
    c = puppet:AddComponentByClass(StaticFindObject(SPLINE_CLASS), true, IDENTITY, false)
    pcall(function() c:SetMobility(2) end)
    pcall(function() c:SetCollisionEnabled(0) end)
    if mesh then c:SetStaticMesh(mesh) end
    if material then c:SetMaterial(0, material) end
    drawn[i] = pathOf(c)
    return c
end

local function nums(s)
    local t = {}
    for n in s:gmatch("[^,]+") do t[#t + 1] = tonumber(n) or 0 end
    return t
end

local function playFx(msg)
    local sys = load(msg[3])
    if not sys then return end
    local l, r = {}, {}
    for n in (msg[4] or ""):gmatch("[^,]+") do l[#l + 1] = tonumber(n) or 0 end
    for n in (msg[5] or ""):gmatch("[^,]+") do r[#r + 1] = tonumber(n) or 0 end
    if #l < 3 or #r < 3 then return end
    StaticFindObject("/Script/Niagara.Default__NiagaraFunctionLibrary"):SpawnSystemAtLocation(localPC(), sys,
        { X = l[1], Y = l[2], Z = l[3] }, { pitch = r[1], Pitch = r[1], Yaw = r[2], Roll = r[3] }, { X = 1, Y = 1, Z = 1 }, true, true, 0, false)
end

-- A shot's flash at the puppet's hand, gone by itself.
local function playHandFx(msg, puppet)
    if not (puppet and puppet:IsValid()) then return end
    local sys = load(msg[3])
    if not sys then return end
    log("mynning: den andras skott, %s vid handen", msg[3]:match("[^.]+$"))
    local l, r = nums(msg[5] or ""), nums(msg[6] or "")
    if #l < 3 or #r < 3 then return end
    StaticFindObject("/Script/Niagara.Default__NiagaraFunctionLibrary"):SpawnSystemAttached(sys,
        anim.mesh(puppet), FName(msg[4]), { X = l[1], Y = l[2], Z = l[3] }, { pitch = r[1], Pitch = r[1], Yaw = r[2], Roll = r[3] },
        0, true, true, 0, true)
end

local puppetFx, puppetFxFor = {}, nil   -- key -> component path on the puppet

local function handleWeaponFx(msg, puppet)
    if not (puppet and puppet:IsValid()) then return end
    local addr = puppet:GetAddress()
    if puppetFxFor ~= addr then puppetFx, puppetFxFor = {}, addr end
    local key = msg[3]
    local old = puppetFx[key] and StaticFindObject(puppetFx[key])
    if msg[4] == "p" then
        if old and old:IsValid() then setFxParams(old, msg[5]) end
        return
    end
    if old and old:IsValid() then pcall(function() old:K2_DestroyComponent(old) end) end
    puppetFx[key] = nil
    if msg[4] ~= "1" then return end
    local sys = load(msg[5])
    if not sys then log("den andras vapeneffekt %s: kunde inte laddas", tostring(msg[5])) return end
    local l, r = nums(msg[7] or ""), nums(msg[8] or "")
    if #l < 3 or #r < 3 then return end
    local c = StaticFindObject("/Script/Niagara.Default__NiagaraFunctionLibrary"):SpawnSystemAttached(sys,
        anim.mesh(puppet), FName(msg[6]), { X = l[1], Y = l[2], Z = l[3] }, { pitch = r[1], Pitch = r[1], Yaw = r[2], Roll = r[3] },
        0, false, true, 0, true)
    if c and c:IsValid() then puppetFx[key] = pathOf(c) end
    log("den andras vapeneffekt på: %s vid %s, %s", sys:GetFName():ToString(), msg[6], c and c:IsValid() and "visas" or "gjordes inte")
end

function M.handle(msg, puppet)
    if msg[1] == "wfx" then
        local ok, err = pcall(handleWeaponFx, msg, puppet)
        if not ok then log("vapeneffekt-fel: %s", tostring(err)) end
        return true
    end
    if msg[1] == "fxh" then
        local ok, err = pcall(playHandFx, msg, puppet)
        if not ok then log("mynning-fel: %s", tostring(err)) end
        return true
    end
    if msg[1] == "fx" then
        local ok, err = pcall(playFx, msg)
        if not ok then log("mynning-fel: %s", tostring(err)) end
        return true
    end
    if msg[1] ~= "zap" then return false end
    if not (puppet and puppet:IsValid()) then return true end
    local addr = puppet:GetAddress()
    if drawnFor ~= addr then drawn, drawnFor = {}, addr end
    local mesh, material = load(msg[3]), load(msg[4])
    local i = 0
    for ray in (msg[5] or ""):gmatch("[^;]+") do
        local n = nums(ray)
        if #n >= 12 then
            i = i + 1
            local ok, err = pcall(function()
                local c = rayComponent(puppet, i, mesh, material)
                if #n >= 20 then
                    c:SetWorldScale3D({ X = n[18], Y = n[19], Z = n[20] })
                    c:SetForwardAxis(math.floor(n[17]), false)
                    c:SetStartScale({ X = n[13], Y = n[14] }, false)
                    c:SetEndScale({ X = n[15], Y = n[16] }, false)
                end
                c:SetStartAndEnd({ X = n[1], Y = n[2], Z = n[3] }, { X = n[4], Y = n[5], Z = n[6] },
                    { X = n[7], Y = n[8], Z = n[9] }, { X = n[10], Y = n[11], Z = n[12] }, true)
                c:SetVisibility(true, false)
            end)
            if not ok then log("blixt-fel: %s", tostring(err)) end
        end
    end
    hideAt = now() + SHOW_SECONDS
    return true
end

-- Called every frame from the position sending.
function M.frame()
    local ok, err = pcall(poll)
    if not ok then log("blixt-fel: %s", tostring(err)) rays = {} end
    local okS, errS = pcall(pollShots)
    if not okS then log("skott-fel: %s", tostring(errS)) held = nil end
    local okF, errF = pcall(pollWeaponFx)
    if not okF then log("vapeneffekt-fel: %s", tostring(errF)) fxHeld = nil end
    if hideAt > 0 and now() >= hideAt then
        hideAt = 0
        for _, path in pairs(drawn) do
            local c = StaticFindObject(path)
            if c and c:IsValid() then pcall(function() c:SetVisibility(false, false) end) end
        end
    end
end

function M.reset()
    rays, lastRefresh, wasVisible, drawn, drawnFor, hideAt = {}, -100, false, {}, nil, 0
    held, heldSounds, shotUntil, muzzleSeen = nil, -1, 0, {}
    fxHeld, fxComps, fxOn, fxScanAt, puppetFx, puppetFxFor = nil, {}, {}, -100, {}, nil
end

return M
