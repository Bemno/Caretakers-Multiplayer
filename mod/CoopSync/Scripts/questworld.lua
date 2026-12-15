-- World state that quests change, polled like ladders.lua: send on change, the receiver
-- applies it (bench 2026-12-15, docs/arkiv.md "Uppdragens värld").
--  peco:   the global BP_GlobalActor_PecoLockStates_C.LockStates (name -> unlocked);
--          the receiver calls SetLockState.
--  uplink: BP_Uplink_Tower_V2_C.UplinkActivated going true; the receiver fills the
--          tower's charge, calls OnModuleCapacityFull and flips its activation switch,
--          which is what completes the quest task. The switch does nothing while the
--          tower's navigation array is broken; the tower holds no reference to that
--          part (70 m away at Lazarus), so parts of that class near the tower are
--          repaired first. A tower not loaded here waits.
--  portal: only the dialling portal is sent (Inactive -> Handshake while every other
--          portal is Inactive): the far end's handshake and the dialling portal's own
--          close (Opening -> Closing, while the far end turns Active) follow by themselves
--          in both games. Active -> Closing/Inactive (ClosePortal or time out) is sent
--          as close. The receiver dials the same address on the portal's console and
--          begins the handshake, or calls ClosePortal.
local M = {}

local CHECK_EVERY = 1
local LIST_EVERY = 15
local PORTAL_QUIET = 8
local ARRAY = "BP_DamagedPart_Module_Navigation_Array_C"
local ARRAY_RADIUS = 15000
local INACTIVE, HANDSHAKE, ACTIVE, CLOSING = 1, 2, 4, 5

local net, log
local towers, pendingTower = {}, {}
local portals = {}
local locks
local portalQuiet = 0
local lastCheck, lastList = -100, -100

local function pathOf(o)
    return o:GetFullName():match("%S+%s+(%S+)")
end

local function short(p)
    return p:match("([^.:]+_UAID[^.:]*)") or p:match("[^.:]+$") or p
end

local function lockMap()
    local g = FindFirstOf("BP_GlobalActor_PecoLockStates_C")
    if not (g and g:IsValid()) then return nil end
    local m = {}
    g.LockStates:ForEach(function(k, v) m[k:get():ToString()] = v:get() == true end)
    return m, g
end

local function activateTower(t)
    if t.UplinkActivated then return end
    local at = t:K2_GetActorLocation()
    for _, d in ipairs(FindAllOf(ARRAY) or {}) do
        pcall(function()
            local p = d:K2_GetActorLocation()
            if (p.X - at.X) ^ 2 + (p.Y - at.Y) ^ 2 + (p.Z - at.Z) ^ 2 > ARRAY_RADIUS ^ 2 then return end
            local mc = d.ModuleComponent
            if mc:GetDurability() < mc:GetMaxDurability() then mc:Repair(mc:GetMaxDurability()) end
        end)
    end
    pcall(function()
        local mc = t.ModuleComponent
        mc:AddResource(0, mc:GetMaxResourceAmount(0))
        t:OnModuleCapacityFull(mc)
    end)
    t:OnActivationSwitchToggleState(t.Switch, true)
end

local function portalInfo(pc)
    local s = pc:GetPortalState()
    local addr = ""
    pcall(function() addr = pc:GetDestinationAddress():ToString() end)
    return s, addr
end

local function consoleFor(pc)
    local owner = pc:GetOwner():GetAddress()
    for _, c in ipairs(FindAllOf("BP_Portal_Console_C") or {}) do
        local hit = false
        pcall(function() hit = c.SourceActor:GetAddress() == owner end)
        if hit then return c end
    end
end

local function relist(t)
    lastList = t
    for _, a in ipairs(FindAllOf("BP_Uplink_Tower_V2_C") or {}) do
        pcall(function()
            local p = pathOf(a)
            if not p or p:find("Default__", 1, true) then return end
            if towers[p] == nil then towers[p] = a.UplinkActivated == true end
            if pendingTower[p] then
                pendingTower[p] = nil
                towers[p] = true
                activateTower(a)
                log("radiotorn %s påslaget av den andra (väntade)", short(p))
            end
        end)
    end
    for _, pc in ipairs(FindAllOf("VoyagePortalComponent") or {}) do
        pcall(function()
            local p = pathOf(pc)
            if p and not p:find("Default__", 1, true) and portals[p] == nil then portals[p] = (portalInfo(pc)) end
        end)
    end
end

local function pollLocks()
    local m = lockMap()
    if not m then return end
    if not locks then locks = m return end
    for k, v in pairs(m) do
        if locks[k] ~= v then
            net.send("pecolock", k, v and "1" or "0")
            log("pecolås %s %s här, skickas", k, v and "upplåst" or "låst")
        end
    end
    locks = m
end

local function pollTowers()
    for p, was in pairs(towers) do
        local a = StaticFindObject(p)
        if a and a:IsValid() then
            local on = a.UplinkActivated == true
            if on and not was then
                net.send("uplink", p)
                log("radiotorn %s påslaget här, skickas", short(p))
            end
            towers[p] = was or on   -- the switch takes a moment after an applied activation
        else
            towers[p] = nil
        end
    end
end

local function pollPortals(t)
    local now = {}
    for p in pairs(portals) do
        local pc = StaticFindObject(p)
        if pc and pc:IsValid() then
            local s, addr = portalInfo(pc)
            now[p] = { s = s, addr = addr }
        else
            portals[p] = nil
        end
    end
    for p, n in pairs(now) do
        local was = portals[p]
        if n.s ~= was and t >= portalQuiet then
            if was == INACTIVE and n.s >= HANDSHAKE and n.s < CLOSING and n.addr ~= "" then
                local first = true
                for q, o in pairs(now) do
                    if q ~= p and (o.s ~= INACTIVE or portals[q] ~= INACTIVE) then first = false end
                end
                if first then
                    portalQuiet = t + PORTAL_QUIET
                    net.send("portal", p, "open", n.addr)
                    log("portal %s ringde %s här, skickas", short(p), n.addr)
                end
            elseif was == ACTIVE and (n.s == CLOSING or n.s == INACTIVE) then
                net.send("portal", p, "close")
                log("portal %s stängdes här, skickas", short(p))
            end
        end
        portals[p] = n.s
    end
end

function M.init(netModule, logFn)
    net, log = netModule, logFn
end

function M.tick(t)
    if t - lastList >= LIST_EVERY then relist(t) end
    if t - lastCheck < CHECK_EVERY then return end
    lastCheck = t
    pcall(pollLocks)
    pollTowers()
    pollPortals(t)
end

local function handlePortal(msg)
    local pc = StaticFindObject(msg[3])
    if not (pc and pc:IsValid()) then
        log("portal saknas här: %s", tostring(msg[3]))
        return
    end
    portalQuiet = lastCheck + PORTAL_QUIET
    local s = pc:GetPortalState()
    if msg[4] == "open" then
        if s ~= INACTIVE then return end
        local c = consoleFor(pc)
        local w = c and c.ConsoleWidget
        if not (w and w:IsValid()) then log("portalkonsol saknas här: %s", msg[3]) return end
        w:SetAddressFromString(msg[5])
        w:CommitDialedAddress()
        pc:BeginHandshake(pc.TargetDestination)
        log("portal %s ringde %s av den andra", short(msg[3]), msg[5])
    elseif msg[4] == "close" then
        if s == INACTIVE or s == CLOSING then return end
        pc:ClosePortal()
        log("portal %s stängd av den andra", short(msg[3]))
    end
end

function M.handle(msg)
    local kind = msg[1]
    if kind == "pecolock" then
        local on = msg[4] == "1"
        local ok, err = pcall(function()
            local m, g = lockMap()
            if not g then return end
            if m[msg[3]] == on then return end
            g:SetLockState(FName(msg[3]), on)
            if locks then locks[msg[3]] = on end
            log("pecolås %s %s av den andra", msg[3], on and "upplåst" or "låst")
        end)
        if not ok then log("pecolås-fel: %s", tostring(err)) end
        return true
    elseif kind == "uplink" then
        local a = StaticFindObject(msg[3])
        if not (a and a:IsValid()) then pendingTower[msg[3]] = true return true end
        towers[msg[3]] = true
        local ok, err = pcall(activateTower, a)
        log("radiotorn %s påslaget av den andra: %s", short(msg[3]), ok and "ok" or tostring(err))
        return true
    elseif kind == "portal" then
        local ok, err = pcall(handlePortal, msg)
        if not ok then log("portal-fel: %s", tostring(err)) end
        return true
    end
    return false
end

function M.reset()
    towers, pendingTower, portals, locks = {}, {}, {}, nil
    portalQuiet, lastCheck, lastList = 0, -100, -100
end

return M
