-- Power: generic switches (levers that turn rooms and machines on and off) and
-- cable connections. Switches are synced as on/off state with TurnON/TurnOFF.
-- Cables are experimental: the sender watches every cable's connection state,
-- the receiver tries to reproduce it with TryEstablishConnection.
local M = {}
local anim = require("anim")

local SWITCH_FN = "/Game/Blueprints/Modules/Utility/Switches/BP_Module_Generic_Switch.BP_Module_Generic_Switch_C:StateUpdated"
local PERSIST_CLASS = "/Script/Voyage.VoyagePersistentActorComponent"
local SOCKET_CLASS = "/Script/Voyage.ModuleSocketComponent"

local net, log, localPC, now, props, console
local isHost = false
local puppetOf
local switchHooked = false
local quietSwitch = {}      -- key -> until time: changes there are the peer's echo

local function pathOf(obj)
    return obj:GetFullName():match("%S+%s+(%S+)")
end

-- Static level actors have the same path in both games; runtime actors (built
-- modules, dropped items) only share the save id.
-- The boat is a level instance whose number grows when the world is loaded
-- again in the same run: after the guest died, every boat socket looked
-- changed and the host unplugged all cables, mooring too (2026-11-21).
local function stablePath(path)
    return (path:gsub("_LevelInstance_%d+%.", "_LevelInstance_#."))
end

local function keyOf(actor)
    -- Placed in the level: the same name in both games, while the save id can
    -- be shared (three quay solar panels had one id, 2026-11-16).
    local path = pathOf(actor)
    if path and path:find("_UAID_", 1, true) then return "p" .. stablePath(path) end
    local creature = path and path:find("BP_NPC_", 1, true) and require("npc").idOfCopy(path)
    if creature then return "i" .. creature end
    local pc = actor:GetComponentByClass(StaticFindObject(PERSIST_CLASS))
    if pc and pc:IsValid() then
        local id = pc.PersistentUniqueId
        if id and id ~= 0 then
            -- Made by a level actor (BP_CableBuilder): each game makes its own with a
            -- save id of its own, named by the builder (levelmade.lua).
            local okL, ln = pcall(require("levelmade").nameOf, tostring(id), now())
            if okL and ln then return ln end
            return "i" .. props.wire(tostring(id))
        end
    end
    return "p" .. stablePath(pathOf(actor))
end

local instanceN = 1
local function findStable(path)
    if not path:find("_LevelInstance_#.", 1, true) then return StaticFindObject(path) end
    local function try(n)
        local a = StaticFindObject((path:gsub("_LevelInstance_#%.", "_LevelInstance_" .. n .. ".", 1)))
        if a and a:IsValid() then return a end
    end
    local a = try(instanceN)
    if a then return a end
    for n = 1, 20 do
        a = try(n)
        if a then instanceN = n return a end
    end
end

-- Player bodies have the same save id in both games, so a cable end in a body
-- is sent by who it is: "@jag" is the sender's own body, "@du" the socket on
-- the sender's puppet (peerpower.lua), i.e. the receiver's body. The receiver
-- swaps the two (swapBodies), and here they resolve to the local actors.
local BODY_SOCKET = "ElectricSocket"
local PUPPET_SOCKET = "VoyageModuleSocketView"
local puppetSocketPath = function() return nil end
-- While the pause menu is open the game hands out no save ids: the guest's copies got id 0,
-- were not found at the next state and were made again every second, a fan of stiff
-- cables from the socket (Zanek31 2026-12-07, 39 copies while the menu was open). Such a
-- copy is found by its path instead: key -> path. A field: the main chunk is at Lua's
-- limit of 200 locals.
M.unsaved = {}

local function resolve(key)
    if key == "@jag" then
        local pawn = localPC().Pawn
        return (pawn and pawn:IsValid()) and pawn or nil
    elseif key == "@du" then
        local path = puppetSocketPath()
        local a = path and StaticFindObject(path)
        return (a and a:IsValid()) and a or nil
    end
    local kind, rest = key:sub(1, 1), key:sub(2)
    if kind == "p" then
        local a = findStable(rest)
        if a and a:IsValid() then return a end
        return nil
    elseif kind == "L" then
        local b = findStable(rest)
        local comp = b and b:IsValid() and b:GetComponentByClass(StaticFindObject(require("levelmade").CLASS))
        local id = comp and comp:IsValid() and comp.SpawnedId
        if math.type(id) ~= "integer" or id == 0 then return nil end
        local pc = props.findById(tostring(id))
        local owner = pc and pc:GetOwner()
        return (owner and owner:IsValid()) and owner or nil
    end
    local pc = props.findById(rest)
    local owner = pc and pc:GetOwner()
    if owner and owner:IsValid() then return owner end
    local creature = require("npc").actorOf(rest)
    if creature then return creature end
    local path = M.unsaved[key]
    local a = path and StaticFindObject(path)
    if a and a:IsValid() then return a end
    M.unsaved[key] = nil
end

-- Switches ----------------------------------------------------------------

-- A switch inside a built module (a standing light's button) is a child actor
-- with its own save id, different in the two games ("brytare … finns inte
-- här", user 2026-11-30); it is keyed by the module's shared key and the
-- child component's name instead: c<module key>/<component>.
local CHILD_CLASS = "/Script/Engine.ChildActorComponent"

local function switchKey(sw)
    local key = keyOf(sw)
    if key:sub(1, 1) ~= "i" then return key end
    local comp = sw.RootComponent:GetAttachParent()
    if not (comp and comp:IsValid() and comp:IsA(StaticFindObject(CHILD_CLASS))) then return key end
    local parent = comp:GetOwner()
    if not (parent and parent:IsValid()) then return key end
    return "c" .. keyOf(parent) .. "/" .. comp:GetFName():ToString()
end

local function resolveSwitch(key)
    if key:sub(1, 1) ~= "c" then return resolve(key) end
    local pkey, name = key:sub(2):match("^(.*)/([^/]+)$")
    local parent = pkey and resolve(pkey)
    if not parent then return nil end
    for _, e in ipairs(parent:K2_GetComponentsByClass(StaticFindObject(CHILD_CLASS)) or {}) do
        local c = e
        pcall(function() c = e:get() end)
        if c:GetFName():ToString() == name then
            local a = c.ChildActor
            if a and a:IsValid() then return a end
        end
    end
end

local switchQueue = {}
M.pendingSw, M.pendingSwAt = {}, -100     -- switch key -> { on, tries }: not loaded here yet

-- Buttons of one module whose names differ only in a trailing number.
local function groupOf(key)
    if key:sub(1, 1) ~= "c" then return nil end
    return "group " .. (key:gsub("%d+$", ""))
end

-- The hook only queues the path; all work happens on the mod tick. A UObject
-- kept from a hook until a later tick crashed UE4SS when Lua collected it.
-- The new state is StateUpdated's bUpperThreshold, read in the hook: IsOn read on
-- the tick found a push button already sprung back, so the guest's elevator Up
-- went out as "off" twice and the host's elevator never moved (user 2026-12-17).
local function onSwitch(ctx, _, upper)
    local on
    pcall(function() on = upper:get() end)
    switchQueue[#switchQueue + 1] = { path = pathOf(ctx:get()), on = on }
end

local function processSwitch(entry)
    local path = entry.path
    local sw = StaticFindObject(path)
    if not (sw and sw:IsValid()) then return end
    -- The boat's throttle and wheel are levers too; boat.lua syncs their value.
    -- Known by name (…BP_Throttle_C_0BP_Module_Generic_Switch_CSwitch): after
    -- the boat's main switch was flipped under UE4SS 4 the guest crashed inside
    -- UE4SS, and GetParentActor was the call to avoid (2026-11-15).
    local name = sw:GetFName():ToString()
    if name:find("BP_Throttle_C", 1, true) or name:find("BP_Steering_C", 1, true) then return end
    local isOn = sw:IsOn()
    local on = entry.on
    if type(on) ~= "boolean" then on = isOn end
    local key = switchKey(sw)
    -- IsOn lags the lever, so a quick on-off from the peer looked like local
    -- changes and the two games bounced the switch between them.
    if (quietSwitch[key] or 0) > now() then return end
    -- The newest wish is ours: an older "off" from the other player, checked 3 s after it
    -- came (handleSwitch), turned the switch off again in this game only.
    quietSwitch["want " .. key] = on
    -- An engine's two buttons (SwitchEngine, SwitchEngine1) move together: one press
    -- is sent once, or the peer toggled the engine twice (bench 2026-12-05).
    local g = groupOf(key)
    if g then
        for _, k in ipairs({ "sent " .. g, "got " .. g }) do
            local q = quietSwitch[k]
            if q and q.untilT > now() and q.on == on then return end
        end
        quietSwitch["sent " .. g] = { untilT = now() + 0.5, on = on }
    end
    net.send("switch", key, on and 1 or 0)
    log("brytare %s -> %s (IsOn %s)", key, on and "på" or "av", tostring(isOn))
end

local function tryHookSwitch()
    if switchHooked then return end
    local fn = StaticFindObject(SWITCH_FN)
    if not (fn and fn:IsValid()) then return end
    -- Post hooks never fire for blueprint functions in UE4SS 3.0.1; the state
    -- is read on the next tick instead, after the switch has changed.
    local ok, err = pcall(RegisterHook, SWITCH_FN, function(ctx, actor, upper)
        pcall(onSwitch, ctx, actor, upper)
    end)
    switchHooked = true
    log("brytarsynk: %s", ok and "ok" or tostring(err))
end

-- Once per world: after the host changed world the guest never asked again, so the
-- host's snapshot (cables missing from the guest's copy of the save) never came
-- (user 2026-11-30).
local readySent = false
local function sendReady()
    if isHost or readySent or not switchHooked then return end
    readySent = true
    net.send("ready")
end

local function handleSwitch(msg)
    local key, on = msg[3], msg[4] == "1"
    local sw = resolveSwitch(key)
    if not sw then
        -- Flipped where this game had it unloaded: set once it loads (user 2026-12-17).
        if M.pendingSw[key] == nil then log("brytare %s finns inte här, läget väntar", key) end
        M.pendingSw[key] = { on = on, tries = (M.pendingSw[key] or { tries = 0 }).tries }
        return
    end
    M.pendingSw[key] = nil
    -- A push button (elevator Up/Stop) sends on and off within a second; the off
    -- found IsOn still lagging and was dropped, so Stop stayed on here (bench
    -- 2026-12-05). The latest wish is checked again below.
    quietSwitch["want " .. key] = on
    if sw:IsOn() == on then return end
    quietSwitch[key] = now() + 1.5
    local g = groupOf(key)
    local path = pathOf(sw)
    if g then
        local m = quietSwitch["members " .. g] or {}
        m[key] = true
        quietSwitch["members " .. g] = m
    end
    -- The engine's second button arriving 30-60 ms after the first found IsOn still
    -- lagging and toggled the engine back off: engines on in one game, off in the
    -- other until both players flipped them (issue #3, bench 2026-12-05).
    local got = g and quietSwitch["got " .. g]
    if got and got.untilT > now() and got.on == on then
        log("brytare %s: knappen bredvid har redan satt %s", key, on and "på" or "av")
    else
        if g then quietSwitch["got " .. g] = { untilT = now() + 1.5, on = on } end
        -- TurnON/TurnOFF alone left the lever unchanged; ToggleSwitch is what the
        -- player's interaction calls.
        local ok, err = pcall(function() sw:ToggleSwitch() end)
        if not ok then
            log("brytare %s: ToggleSwitch %s, provar TurnON/OFF", key, tostring(err))
            if on then sw:TurnON() else sw:TurnOFF() end
        end
        log("brytare %s satt %s (direkt %s)", key, on and "på" or "av", tostring(sw:IsOn()))
    end
    ExecuteInGameThreadWithDelay(3000, function()
        local s = StaticFindObject(path)
        if not (s and s:IsValid()) then return end
        local isOn = s:IsOn()
        local want = quietSwitch["want " .. key]
        log("brytare %s efter 1,5 s: %s", key, tostring(isOn))
        if isOn and want == false then
            quietSwitch[key] = now() + 1.5
            -- TurnOFF, not ToggleSwitch: toggling a push button presses it again.
            pcall(function() s:TurnOFF() end)
            log("brytare %s satt kvar på fast den andra släppt, slås av: %s", key, tostring(s:IsOn()))
        elseif g and want ~= nil and isOn ~= want and (quietSwitch["healed " .. g] or 0) < now()
            and quietSwitch["members " .. g] and next(quietSwitch["members " .. g], next(quietSwitch["members " .. g])) then
            -- Only buttons that come in pairs: a lone push button springs back by design.
            quietSwitch["healed " .. g] = now() + 2
            quietSwitch[key] = now() + 1.5
            quietSwitch["got " .. g] = { untilT = now() + 1.5, on = want }
            pcall(function() s:ToggleSwitch() end)
            log("brytare %s blev %s fast den andra har %s, växlas igen", key, isOn and "på" or "av", want and "på" or "av")
        end
    end)
end

-- Cables ------------------------------------------------------------------
-- A placed cable is a runtime actor that exists only in the game where it was
-- placed. Every second all cables are looked up afresh (holding UObject
-- references across ticks crashed UE4SS once the game freed them) and each
-- new cable or change in what its plugs are connected to is sent as
-- cable|key|class|socketA|socketB. The other game summons a cable of that
-- class if it has none with that key, maps the ids (props.alias), moves the
-- end spheres to the sockets and calls TryEstablishConnection.

local CABLE_POLL_SECONDS = 1
local copies = {}           -- local save ids of cables summoned as copies
M.copyOf = {}               -- cable key -> { id, path } of the copy made last
M.copyLen = {}              -- cable key -> length of a copy while plugged at both ends
local shapeLast = {}        -- key -> the other game's last cable shape, given again to a remade copy
local lastPoll = 0
local cableStates               -- key -> state, nil until the first scan
local applyingCable = {}        -- key -> until time (echo guard)
local pendingCables = {}        -- summoned for the peer, waiting to be found

local function socketKey(cable, connector)
    local ok, sock = pcall(function() return cable:GetSocket(connector) end)
    if not ok or not (sock and sock:IsValid()) then return "-" end
    local owner = sock:GetOwner()
    if not (owner and owner:IsValid()) then return "-" end
    local name = sock:GetFName():ToString()
    local pawn = localPC().Pawn
    if name == BODY_SOCKET and pawn and pawn:IsValid() and owner:GetAddress() == pawn:GetAddress() then return "@jag#" .. BODY_SOCKET end
    local pp = puppetSocketPath()
    if pp and pathOf(owner) == pp then return "@du#" .. PUPPET_SOCKET end
    -- Worn equipment (the backpack tank) is an actor only in the wearer's
    -- game; the other game found no socket and made no copy of a fuel cable
    -- to it (2026-11-20). Sent as "@rygg", a loose end at the puppet's back.
    -- Only while the own pawn is the character: at the wheel the pawn is the boat,
    -- every module on it hangs on the pawn, and all the boat's cables went out as
    -- loose ends at the back (2026-11-21).
    if pawn and pawn:IsValid() and owner:GetAddress() ~= pawn:GetAddress()
        and pawn:GetClass():GetFName():ToString():find("FirstPersonCharacter", 1, true) then
        local att = owner:GetAttachParentActor()
        if att and att:IsValid() and att:GetAddress() == pawn:GetAddress()
            and not owner.RootComponent:GetAttachSocketName():ToString():find("hand", 1, true) then
            return "@rygg#" .. name
        end
    end
    return keyOf(owner) .. "#" .. name
end

-- With one end loose, GetSocket reports the plugged end's socket for both
-- connectors; the end closer to that socket is the plugged one.
local function plugsOf(cable)
    local a, b = socketKey(cable, cable.ConnectorMeshA), socketKey(cable, cable.ConnectorMeshB)
    if a ~= "-" and a == b then
        local sock = cable:GetSocket(cable.ConnectorMeshA)
        local s = sock:K2_GetComponentLocation()
        local function d(c)
            local l = c:K2_GetComponentLocation()
            return (l.X - s.X) ^ 2 + (l.Y - s.Y) ^ 2 + (l.Z - s.Z) ^ 2
        end
        if d(cable.SphereA) <= d(cable.SphereB) then b = "-" else a = "-" end
    end
    return a, b
end

local function stateOf(cable)
    local a, b = plugsOf(cable)
    return string.format("%s|%s|%s", tostring(cable:IsConnected()), a, b)
end

local function allCables()
    -- 0x30: no class defaults or templates (see boxes.scan).
    local ok, found = pcall(require("native").all, "ModulesConnectCable", 0x30)
    local list = {}
    for _, c in ipairs((ok and found) or {}) do
        local okV, valid = pcall(function() return c:IsValid() and not c:GetFullName():find("Default__", 1, true) end)
        if okV and valid then list[#list + 1] = c end
    end
    return list
end

local function className(obj) return obj:GetClass():GetFName():ToString() end

-- A summoned cable has the class defaults for its length; the length of the
-- original comes from the cable item and is sent along, otherwise the copy is
-- too short and snaps (and the game destroys it) when an end is pulled.
local function lengthOf(c)
    return string.format("%.1f", c.MaxLength or 0), string.format("%.1f", c.Cable.CableLength or 0)
end

-- A loose end is only in the player's hand when it is close to them; a cable
-- pulled out by the boat sailing off lies where it fell.
local HELD_RADIUS = 400

-- In the hand is what the player's grab component holds: an end dropped next
-- to the player was within the radius and stayed in the puppet's hand at the
-- other (user 2026-11-30). The radius is the fallback if the grab cannot be read.
local function grabbing(c)
    local pawn = localPC().Pawn
    local g = pawn:GetComponentByClass(StaticFindObject("/Script/Voyage.PhysicsGrabComponent"))
    if not (g and g:IsValid()) then return nil end
    if not g:IsGrabbing() then return false end
    local comp = g.GrabbedComponent:Get()
    local o = comp and comp:IsValid() and comp:GetOwner()
    return o and o:IsValid() and o:GetAddress() == c:GetAddress() or false
end

local function looseEnd(c, a, b)
    if (a == "-") == (b == "-") then return "0", "", "", "" end
    local sphere = a == "-" and c.SphereA or c.SphereB
    local l = sphere:K2_GetComponentLocation()
    local held = "0"
    local okG, g = pcall(grabbing, c)
    if okG and g ~= nil then
        held = g and "1" or "0"
    else
        pcall(function()
            local p = localPC().Pawn:K2_GetActorLocation()
            if (p.X - l.X) ^ 2 + (p.Y - l.Y) ^ 2 + (p.Z - l.Z) ^ 2 < HELD_RADIUS ^ 2 then held = "1" end
        end)
    end
    return held, string.format("%.0f", l.X), string.format("%.0f", l.Y), string.format("%.0f", l.Z)
end

local heldSent = {}          -- key -> held as last sent for an own cable with a loose end

-- A weapon is an actor only in its owner's game; at the other the end went to
-- the body socket too and the cable looped into it twice (electric pistol,
-- 2026-11-18). It is sent as a loose end in the hand, which the other game
-- keeps at the puppet's hand.
local function weaponSocket(sk) return sk ~= "-" and sk:find("DA_Weapon_", 1, true) ~= nil end

-- How an own cable with a loose end came to rest, sent once after it was let go: the
-- cable message carries where it was let go, and the copy lay up to 8 m off. The whole
-- shape, for the end follows the particles: placed alone it sprang back as soon as the
-- cable woke (bench 2026-12-27, kabelvack.lua). Not for every loose end all the time: a cable from the save is nobody's
-- copy, and the two games would move it back and forth.
M.rest = { due = {}, SECONDS = 20, STILL = 5 }

function M.rest.hull(c)
    local ok, hull = pcall(M.rest.boatOf, c)
    return ok and hull or nil
end

function M.rest.look(key, c, a, b)
    local r = M.rest.due[key]
    if not r then return end
    if now() > r.untilT or (a == "-") == (b == "-") then M.rest.due[key] = nil return end
    local held, x, y, z = looseEnd(c, a, b)
    if held ~= "0" then r.at = nil return end
    local pts, hull = { { X = tonumber(x), Y = tonumber(y), Z = tonumber(z) } }, M.rest.hull(c)
    for _, q in ipairs(M.rest.pointsOf(c)) do pts[#pts + 1] = q end
    if hull then pts = M.rest.toFrame(pts, hull, true) end
    local p = table.remove(pts, 1)
    local o = r.at
    r.at = p
    if not o or math.abs(p.X - o.X) + math.abs(p.Y - o.Y) + math.abs(p.Z - o.Z) > M.rest.STILL then return end
    M.rest.due[key] = nil
    if #pts < 2 then return end
    local _, len = lengthOf(c)
    for i, q in ipairs(pts) do pts[i] = string.format("%.0f,%.0f,%.0f", q.X, q.Y, q.Z) end
    net.send("cend", key, a == "-" and "A" or "B", table.concat(pts, ";"), len, hull and require("boat").keyOf(hull) or "")
    log("kabel %s: lösa änden ligger still, skickas", key)
end

local function sendCable(key, c, a, b)
    local weapon = weaponSocket(a) or weaponSocket(b)
    if weaponSocket(a) then a = "-" end
    if weaponSocket(b) then b = "-" end
    local back = false
    if a:sub(1, 6) == "@rygg#" then a, back = "-", true end
    if b:sub(1, 6) == "@rygg#" then b, back = "-", true end
    local maxLen, len = lengthOf(c)
    local okL, held, x, y, z = pcall(looseEnd, c, a, b)
    if not okL then held, x, y, z = "1", "", "", "" end
    if weapon then held = "1" end
    if back then held = "2" end
    heldSent[key] = held
    local okC, consumed = pcall(function() return c.ItemsConsumed end)
    net.send("cable", key, pathOf(c:GetClass()), a, b, maxLen, len, held, x, y, z, okC and tostring(consumed) or "")
end

-- A copy of a mooring line in the game that only follows the boat pulled
-- that game's boat, and the mod put the boat back every frame: the boat
-- bounced at the quay for whoever had not moored (14-28 cm per frame,
-- 2026-11-16). There the copy hangs slack; in the game that moves the boat it
-- has the owner's length.
local MOORING_SLACK = 100
local mooringCopies = {}    -- cable path -> the owner's length
local mooringPlugged = {}   -- cable path -> true once seen in at both ends here
-- When the mod removes a mooring line, the boat brings back its own built-in
-- line at once, already plugged into the quay. Taken for the player's doing
-- it was sent, the other game's copy clashed with its own returned line, was
-- removed, and the lines went round in a loop (2026-11-18). A line appearing
-- where the mod just emptied a socket is the game's own and is never sent.
local emptiedAt = {}        -- socket key -> time the mod emptied it
local RETURN_SECONDS = 5
local returned = {}         -- cable key -> time until its changes are not sent
local function noteEmptied(a, b)
    if a and a ~= "-" then emptiedAt[a] = now() end
    if b and b ~= "-" then emptiedAt[b] = now() end
end

local function weMoveBoat()
    local ok, res = pcall(function()
        local boat = require("boat")
        for key in pairs(boat.list()) do return not boat.peerControls(key) end
        return isHost
    end)
    if ok then return res end
    return isHost
end

-- A line into the guest's copy of a creature: the copy is put where the host's lies, a
-- fixed point to a taut line. The host's own line tows it.
function M.intoCopy(c)
    for _, conn in ipairs({ c.ConnectorMeshA, c.ConnectorMeshB }) do
        local s = c:GetSocket(conn)
        local o = s and s:IsValid() and s:GetOwner()
        if o and o:IsValid() and require("npc").idOfCopy(pathOf(o)) then return true end
    end
    return false
end

local function mooringLength(c, len)
    if weMoveBoat() and not M.intoCopy(c) then c.Cable.CableLength = len return end
    local a, b = c.SphereA:K2_GetComponentLocation(), c.SphereB:K2_GetComponentLocation()
    local span = math.sqrt((a.X - b.X) ^ 2 + (a.Y - b.Y) ^ 2 + (a.Z - b.Z) ^ 2)
    c.Cable.CableLength = math.max(len, span + MOORING_SLACK)
end

local SEGMENT_CM = 12
local function setLength(c, maxLen, len)
    local ok, err = pcall(function()
        c.bCanSnapFromStretching = false
        if maxLen and maxLen > 0 then c.MaxLength = maxLen c.MaxLengthBase = maxLen end
        if not (len and len > 0) then return end
        if c.bMooringCable then
            mooringCopies[c:GetFullName():match("%S+%s+(%S+)")] = len
            mooringLength(c, len)
        else
            -- The game saves the segments, not CableLength: copies given only
            -- the length came back 96 cm long after loading (2026-11-17).
            -- A negative count removes. A segment is 20 cm since Update 8, not 12: copies
            -- got 1260 cm for 820 and were cut to 520 (bench 2026-12-27, kabelkropp.lua).
            local have, segs = c.Cable.CableLength or 0, c.Cable.NumSegments or 0
            local steps = math.floor((len - have) / (have > 0 and segs > 0 and have / segs or SEGMENT_CM) + 0.5)
            if steps ~= 0 then c:AddSegments(0, steps) end
        end
    end)
    if not ok then log("kabellängd: %s", tostring(err)) end
end

local lastMooringCheck = 0
local function keepMooringCopies()
    if now() - lastMooringCheck < 0.5 then return end
    lastMooringCheck = now()
    for path, len in pairs(mooringCopies) do
        local c = StaticFindObject(path)
        local okP, a, b = false, nil, nil
        if c and c:IsValid() then okP, a, b = pcall(plugsOf, c) end
        -- Our copy of their mooring line, unplugged here: it stood stiff at
        -- full length (2026-11-18). It is removed; the removal reaches the
        -- owner, who removes the line too, and both boats get their own
        -- built-in line back.
        if okP and a ~= "-" and b ~= "-" then mooringPlugged[path] = true end
        if okP and (a == "-" or b == "-") and mooringPlugged[path] then
            mooringCopies[path], mooringPlugged[path] = nil, nil
            noteEmptied(a, b)
            c:K2_DestroyActor()
            log("förtöjning %s: urkopplad här, kopian borttagen", path:match("[^.]+$"))
        elseif c and c:IsValid() then
            pcall(mooringLength, c, len)
        else
            mooringCopies[path] = nil
        end
    end
end

-- A mooring line pulls the boat only in the game that moves it; in the other
-- the line reels in without the boat coming, and its length yanked the boat
-- (2026-11-16). Whoever handles a mooring line therefore takes the boat over,
-- unless the other player is driving it.
local function claimBoatForMooring(c, key)
    local ok, moor = pcall(function() return c.bMooringCable end)
    if not (ok and moor) then return end
    local okB, err = pcall(function() require("boat").claim("förtöjning " .. key) end)
    if not okB then log("kabel %s: båten kunde inte tas över: %s", key, tostring(err)) end
end

-- Cables also appear when a part of the world streams in (the boat is its own
-- level instance and loads after the first scan). Such a cable is not one a
-- player just laid out: it is taken as it is, and given a few seconds to plug
-- into its sockets before changes count. Only a cable that appears close to
-- the local player once the world has settled is sent as new.
local SETTLE_SECONDS, NEW_CABLE_RADIUS, LOAD_GRACE = 5, 1500, 60
local baselineAt, settling = nil, {}

local function nearPlayer(c)
    local pawn = localPC().Pawn
    if not (pawn and pawn:IsValid()) then return false end
    local p, l = pawn:K2_GetActorLocation(), c:K2_GetActorLocation()
    return (p.X - l.X) ^ 2 + (p.Y - l.Y) ^ 2 + (p.Z - l.Z) ^ 2 < NEW_CABLE_RADIUS ^ 2
end

-- A cable end plugged in by the local player is within reach of them. Loaded
-- cables also plug themselves in when a module streams in (the guest's two
-- cables, 15.6 m, went into a guest-only module and stood up through the
-- host's deck, 2026-11-16); those are not sent.
local PLUG_REACH = 600

local function endNearPlayer(c, reach)
    reach = reach or PLUG_REACH
    local pawn = localPC().Pawn
    if not (pawn and pawn:IsValid()) then return false end
    local p = pawn:K2_GetActorLocation()
    for _, sphere in ipairs({ c.SphereA, c.SphereB }) do
        local l = sphere:K2_GetComponentLocation()
        if (p.X - l.X) ^ 2 + (p.Y - l.Y) ^ 2 + (p.Z - l.Z) ^ 2 < reach ^ 2 then return true end
    end
    return false
end

local function plugCount(st)
    local a, b = st:match("^(.-)|(.-)|")
    if not a then return 0 end
    return (a ~= "-" and 1 or 0) + (b ~= "-" and 1 or 0)
end

-- The boat's built-in line comes back plugged into the bollard it started at. Once
-- the boat had slid 15 m along the quay that line was stretched past its length:
-- given physics at the release the boat was yanked about and threw the player off,
-- and the other game's copy could not be plugged in and was made again every
-- second (user 2026-11-22). A line plugged at both ends farther apart than it can
-- reach (2000 cm at most) is let go at the quay end, as when a player lets go of it.
local MOOR_MAX_SPAN = 2100
local function stretchedOff(c, key, a, b)
    local pa, pb = c.SphereA:K2_GetComponentLocation(), c.SphereB:K2_GetComponentLocation()
    local span = math.sqrt((pa.X - pb.X) ^ 2 + (pa.Y - pb.Y) ^ 2 + (pa.Z - pb.Z) ^ 2)
    if span <= MOOR_MAX_SPAN then return false end
    local quay = a:find("Socket_Female", 1, true) and a or b:find("Socket_Female", 1, true) and b
    local sock = quay and M.findSocket(quay)
    if not (sock and sock:IsValid()) then return false end
    local ok = pcall(function() sock:ReleaseSocketCable(localPC().Pawn) end)
    log("kabel %s: förtöjningslina sträckt %.0f cm, släpps vid kajen: %s", tostring(key), span, ok and "ok" or "fel")
    return ok
end

-- F on a socket (a tank's in/out/balance) is VoyageModuleComponent:
-- SocketInteractAction, and the mode lives inside the module, not in the
-- cable: each game pumped diesel its own way (2026-11-23). The press is
-- repeated in the other game; both load the same world, so the modes start
-- equal and step alike.
local SOCKET_ACT_FN = "/Script/Voyage.VoyageModuleComponent:SocketInteractAction"
local MODULE_CLASS = "/Script/Voyage.VoyageModuleComponent"
local socketActHooked, applyingSocketAct = false, false

-- F on a fuel or power cable sets its DirectionA/DirectionB (0 balance, 1 in,
-- 2 out per end) through ModuleSocketComponent:SetSocketDirectionType, natively
-- (no hookable function runs); unsynced, diesel flowed the other way in the other game and
-- the two fought over the tank levels (2026-11-24). Sent with the socket at A,
-- since a copy may have its ends the other way round.
local dirStates = {}            -- key -> "A,B" as last read, sent or applied

local function readDir(c)
    return tostring(c.DirectionA) .. "," .. tostring(c.DirectionB)
end

local function onBody(a, b) return a:sub(1, 1) == "@" or b:sub(1, 1) == "@" end

local function pollDir(c, key, a, b, first)
    -- A cable in a player is peerpower's (pwrmode, its ends turn round).
    if onBody(a, b) then return end
    local okD, d = pcall(readDir, c)
    if not okD then return end
    local prev = dirStates[key]
    dirStates[key] = d
    if first or not prev or prev == d then return end
    -- The game sets some cables itself in the first seconds after loading;
    -- sent, that overwrote the other game's own state.
    if not baselineAt or now() - baselineAt < LOAD_GRACE then return end
    local da, db = d:match("^(%d+),(%d+)$")
    if not da then return end
    net.send("cdir", key, a, da, db)
    log("kabel %s: riktning %s -> %s, skickas", key, prev, d)
end

local function sendDir(c, key, a, b)
    if onBody(a, b) then return end
    local okD, d = pcall(readDir, c)
    if not okD then return end
    local da, db = d:match("^(%d+),(%d+)$")
    if da then net.send("cdir", key, a, da, db) end
end

local function onSocketAct(ctx, sockParam, charParam)
    if applyingSocketAct then return end
    local char = charParam:get()
    local pawn = localPC().Pawn
    if not (char and char:IsValid() and pawn and pawn:IsValid() and char:GetAddress() == pawn:GetAddress()) then return end
    local sock = sockParam:get()
    local key = keyOf(ctx:get():GetOwner())
    net.send("sockact", key, sock:GetFName():ToString())
    log("uttag %s#%s: läge bytt med F", key, sock:GetFName():ToString())
end

local function hookSocketAct()
    if socketActHooked then return end
    socketActHooked = true
    local ok, err = pcall(RegisterHook, SOCKET_ACT_FN, function(ctx, s, c)
        local okA, errA = pcall(onSocketAct, ctx, s, c)
        if not okA then log("uttagsläge-fel: %s", tostring(errA)) end
    end)
    log("uttagsläge (F): %s", ok and "ok" or tostring(err))
end

local function handleSocketAct(msg)
    local key, name = msg[3], msg[4]
    local actor = resolve(key)
    local m = actor and actor:GetComponentByClass(StaticFindObject(MODULE_CLASS))
    local pawn = localPC().Pawn
    if not (m and m:IsValid() and pawn and pawn:IsValid()) then log("uttag %s: finns inte här", tostring(key)) return end
    for _, e in ipairs(actor:K2_GetComponentsByClass(StaticFindObject(SOCKET_CLASS)) or {}) do
        local c = e
        pcall(function() c = e:get() end)
        if c:GetFName():ToString() == name then
            applyingSocketAct = true
            local ok, err = pcall(function() m:SocketInteractAction(c, pawn) end)
            applyingSocketAct = false
            log("uttag %s#%s: läge bytt av den andra: %s", key, name, ok and "ok" or tostring(err))
            return
        end
    end
    log("uttag %s#%s: uttaget finns inte här", key, name)
end

-- One poll is spread over CABLE_SLICES ticks, each taking the cables whose
-- address falls in its slice: all ~270 cables (530 plugged ends) in one tick
-- was a 40-60 ms stall every second (bench 2026-11-24, no single call
-- dominated). The states of a poll are swapped in when its last slice is done.
-- The slice counts are odd: object addresses are multiples of 16 or more, and
-- with 10 slices every cable fell in the five even ones.
local CABLE_SLICES = 7
local pass

local function inSlice(obj, slice, n) return (obj:GetAddress() // 16) % n == slice end

-- allCables for one slice: the address test before the name check, which
-- over all cables in every slice cost more than the slice itself.
local function sliceCables(slice)
    local ok, found = pcall(require("native").all, "ModulesConnectCable", 0x30)
    local list = {}
    for _, c in ipairs((ok and found) or {}) do
        local okV, valid = pcall(function()
            return inSlice(c, slice, CABLE_SLICES) and c:IsValid() and not c:GetFullName():find("Default__", 1, true)
        end)
        if okV and valid then list[#list + 1] = c end
    end
    return list
end

-- A cable the game brings back from a save has its points with it and a number
-- for each socket it was in; one made in this session has neither until the
-- world is saved (meigrafd's fork 0.3.35: 185 and 12 cables read).
M.seenKeys = {}         -- cable key -> true: in a poll of this world before
function M.ofSave(c)
    return #c.CableParticles > 0 or (c.SocketIDA or 0) ~= 0 or (c.SocketIDB or 0) ~= 0
end

-- The game plugs a saved cable in once, on load. A socket not there yet (a building
-- on land streams in later) or taken leaves that end loose for good, but the cable
-- keeps the socket's number; an end a player pulled out is saved as 0 (report
-- 20261224-123918-7270, bench 2026-12-24). The host plugs such an end in again when
-- its socket is there. Only for a cable loose at first sight: numbers are written
-- on save, so one pulled out since then still has its old one.
M.LOST_EVERY, M.LOST_TRIES, M.LOST_REACH = 5, 12, 10000
M.lost = {}             -- cable key -> { a, b, at, n }

function M.lostSocket(id, module)
    local ok, found = pcall(require("native").all, "ModuleSocketComponent", 0x30)
    for _, s in ipairs(ok and found or {}) do
        local okS, hit = pcall(function()
            return s:IsValid() and s.SocketId == id and s.ModuleOwner:Get().ModuleAddressCached == module
        end)
        if okS and hit then return s end
    end
end

-- True when the loose end was plugged in now.
function M.plugLost(c, key, a, b)
    local l = M.lost[key]
    if not l then
        if M.seenKeys[key] or (a == "-") == (b == "-") or c.bMooringCable == true then return false end
        if (a == "-" and c.SocketIDA or c.SocketIDB) == 0 then return false end
        M.lost[key] = { a = a, b = b, at = now() + M.LOST_EVERY, n = 0 }
        return false
    end
    if a ~= l.a or b ~= l.b or looseEnd(c, a, b) == "1" then M.lost[key] = nil return false end
    if now() < l.at or l.n >= M.LOST_TRIES or not endNearPlayer(c, M.LOST_REACH) then return false end
    l.at, l.n = now() + M.LOST_EVERY, l.n + 1
    local sock
    if a == "-" then sock = M.lostSocket(c.SocketIDA, c.ModuleIDA) else sock = M.lostSocket(c.SocketIDB, c.ModuleIDB) end
    local want = sock and M.socketKeyOf(sock)
    -- Too short for the way, the game drops it again within a second, on every load (report
    -- 20261226-181523-e880, where the game crashed in its cable collision right after).
    -- A cable whose socket came late lies reeled in, however long it was: by hand the game
    -- pays it out. All 11 were refused and lay loose after every load (report
    -- 20261227-230502-e57a), so it is paid out first, up to its own longest.
    if want and M.np.tooShort(c, a == "-" and want or a, b == "-" and want or b)
        and not M.np.payOut(c, M.np.span(a == "-" and want or a, b == "-" and want or b)) then
        l.n = M.LOST_TRIES
        log("kabel %s: för kort för %s, lämnas lös", key, want)
        return false
    end
    if want and M.np.plugLoose(c, a == "-" and want or a, b == "-" and want or b, a, b) then
        M.lost[key] = nil
        log("kabel %s: änden spelet tappade vid laddningen inkopplad i %s", key, want)
        return true
    end
    if l.n == M.LOST_TRIES then
        log("kabel %s: änden spelet tappade vid laddningen går inte in (%s)", key, want or "uttaget saknas")
    end
    return false
end

-- A player put back by the friend from far off (respawn, 850 m) had the boat's cables come
-- apart in their own game while it loaded, standing next to them. Some 40 were sent as
-- pulled out, the host took its own apart and the cable came back as items (report
-- 20261228-002453-6bcf). After a jump only an end in the player's hand counts as pulled;
-- what the game has not plugged in again by itself afterwards is plugged in here.
M.jump = { FAR = 5000, SPEED = 5000, GRACE = 20, untilT = 0, kept = {} }

function M.jump.watch()
    local pawn = localPC().Pawn
    if not (pawn and pawn:IsValid()) then return end
    local l, t, was = pawn:K2_GetActorLocation(), now(), M.jump.at
    M.jump.at = { X = l.X, Y = l.Y, Z = l.Z, t = t }
    if not was then return end
    local d = math.sqrt((l.X - was.X) ^ 2 + (l.Y - was.Y) ^ 2 + (l.Z - was.Z) ^ 2)
    if d < M.jump.FAR or d < M.jump.SPEED * (t - was.t) then return end
    M.jump.untilT = t + M.jump.GRACE
    log("kablar: jag flyttades %.0f m, ändar som lossnar av sig själva skickas inte på %d s", d / 100, M.jump.GRACE)
end

-- True when the change is the world loading, not the player.
function M.jump.quiet(c, key, prev, st, a, b)
    local kept = M.jump.kept[key]
    if now() >= M.jump.untilT or not (kept or plugCount(st) < plugCount(prev)) then return false end
    local okH, held = pcall(looseEnd, c, a, b)
    if okH and held == "1" then M.jump.kept[key] = nil return false end
    if not kept then
        kept = {}
        kept.a, kept.b = prev:match("^(.-)|(.-)|")
        M.jump.kept[key] = kept
    end
    -- Plugged somewhere it was not before: the player's doing.
    if (a ~= "-" and a ~= kept.a) or (b ~= "-" and b ~= kept.b) then M.jump.kept[key] = nil return false end
    return true
end

function M.jump.restore(c, key, a, b)
    local kept = M.jump.kept[key]
    if not kept or now() < M.jump.untilT then return end
    M.jump.kept[key] = nil
    if a == kept.a and b == kept.b then return end
    log("kabel %s: fortfarande lös efter flytten (%s|%s), kopplas in igen i %s|%s", key, a, b, kept.a, kept.b)
    M.jump.plug(c, key, kept.a, kept.b)
end

local function pollCables()
    pcall(M.jump.watch)
    if #pendingCables > 0 then return end
    if not pass then
        if now() - lastPoll < CABLE_POLL_SECONDS then return end
        lastPoll = now()
        pass = { slice = 0, first = cableStates == nil, states = {}, moored = false, moorLines = {}, moorPaths = {} }
        if pass.first then baselineAt = now() end
    end
    local first, states, slice = pass.first, pass.states, pass.slice
    -- Advanced first: an error in a slice must not hold the poll on it.
    pass.slice = slice + 1
    local moored = pass.moored
    local moorLines, moorPaths = pass.moorLines, pass.moorPaths
    for _, c in ipairs(sliceCables(slice)) do
        do
            local okK, key = pcall(keyOf, c)
            local okA, a, b = pcall(plugsOf, c)
            if okA and a ~= "-" and b ~= "-" then
                local okM, isMoor = pcall(function() return c.bMooringCable end)
                local okS, off = false, false
                if okM and isMoor then okS, off = pcall(stretchedOff, c, key, a, b) end
                if okS and off then
                    isMoor = false
                end
                if okM and isMoor then
                    -- Lines the mod spawned lack bIntegratedCable, which makes the game reel
                    -- a let-go line into its socket: they stood stiff (2026-11-30). Saved
                    -- worlds already hold such lines, so every one is checked.
                    pcall(function()
                        if not c.bIntegratedCable then
                            c.bIntegratedCable = true
                            log("kabel %s: förtöjningslina gjord inbyggd (rullar in när den släpps)", tostring(key))
                        end
                    end)
                    moored = true
                    local okL, len = pcall(function() return c.Cable.CableLength end)
                    moorLines[#moorLines + 1] = a .. "|" .. b .. "|" .. (okL and math.floor((len or 0) / 50) or 0)
                    moorPaths[#moorPaths + 1] = c:GetFullName():match("%S+%s+(%S+)")
                end
            end
            -- Cables without a save id are the game's temporary previews while a
            -- cable is being placed.
            local kind = okK and key:sub(1, 1)
            if okK and okA and (kind == "i" or kind == "L") then
                -- The length (in 50 cm steps) is part of the state so that a copy
                -- shortens while the owner reels the cable in.
                local okL, len = pcall(function() return c.Cable.CableLength end)
                local okP, plugged = false, false
                if isHost then okP, plugged = pcall(M.plugLost, c, key, a, b) end
                if okP and plugged then a, b = plugsOf(c) end
                local st = a .. "|" .. b .. "|" .. (okL and math.floor((len or 0) / 50) or 0)
                states[key] = st
                if okP and plugged then
                    if cableStates then cableStates[key] = st end
                    sendCable(key, c, a, b)
                end
                pollDir(c, key, a, b, first)
                local prev = not first and cableStates[key]
                -- Only a line back on its spool: the boat's own line came back plugged into
                -- the quay where the other's copy had been, the boat lay moored here and the
                -- other never saw the line (bench 2026-12-17).
                local onBoatA, onBoatB = a:find("/Game/Maps/Boats/", 1, true) ~= nil, b:find("/Game/Maps/Boats/", 1, true) ~= nil
                local toShore = a ~= "-" and b ~= "-" and onBoatA ~= onBoatB
                if not first and not prev and not toShore and ((emptiedAt[a] and now() - emptiedAt[a] < RETURN_SECONDS)
                    or (emptiedAt[b] and now() - emptiedAt[b] < RETURN_SECONDS)) then
                    returned[key] = now() + RETURN_SECONDS
                    log("kabel %s: båtens egen lina tillbaka i tömt uttag, skickas inte", key)
                end
                if returned[key] then
                    if returned[key] > now() then prev = st else returned[key] = nil prev = prev or st end
                end
                if not first and not prev and kind == "L" then
                    settling[key] = { untilT = now() + SETTLE_SECONDS, from = st }
                    log("kabel %s: gjord av nivån (%s), varje spels egen, skickas inte", key, st)
                elseif not first and not prev then
                    local okN, near = pcall(nearPlayer, c)
                    -- A cable in our own body was just plugged in by us: the
                    -- host's charging cable laid in the first minute was taken
                    -- for a loaded one and never reached the guest (2026-11-15).
                    local okB, body = pcall(function() return keyOf(localPC().Pawn) .. "#" end)
                    local inBody = okB and (a:sub(1, #body) == body or b:sub(1, #body) == body)
                    -- Plugged at both ends near us at first sight: laid by us
                    -- between two polls (the second mooring line, 2026-11-16).
                    -- A saved one has the same id in the other game, which then
                    -- only finds it there.
                    local okE, nearEnd = pcall(endNearPlayer, c)
                    local laidByUs = plugCount(st) == 2 and okE and nearEnd
                    -- Asked of the game instead of guessed by distance (meigrafd's fork
                    -- 0.3.35): a player who laid a cable and walked on was too far off
                    -- by the next poll, 8 of 11 cables laid one after the other reached
                    -- nobody. Only the boat's mooring sockets make a line anew by
                    -- themselves, so the distance stays for mooring lines.
                    local ours = inBody or laidByUs
                    local okM2, moor = pcall(function() return c.bMooringCable == true end)
                    if not ours and okM2 and moor then
                        ours = now() - baselineAt >= LOAD_GRACE and okN and near
                    elseif not ours then
                        local pcR = c:GetComponentByClass(StaticFindObject(PERSIST_CLASS))
                        local raw = pcR and pcR:IsValid() and tostring(pcR.PersistentUniqueId)
                        local okS, saved = pcall(M.ofSave, c)
                        -- One seen before in this world was unloaded and came back
                        -- (flying off), with its ends out until the game plugs them.
                        ours = okS and not saved and not (raw and copies[raw]) and not M.seenKeys[key]
                    end
                    if not ours then
                        settling[key] = { untilT = now() + SETTLE_SECONDS, from = st }
                        log("kabel %s: inladdad (%s), skickas inte", key, st)
                    else
                        -- Laid by us: sent as ours ("h"/"g" + id, props.markOwn).
                        local pcN = c:GetComponentByClass(StaticFindObject(PERSIST_CLASS))
                        local rawId = pcN and pcN:IsValid() and tostring(pcN.PersistentUniqueId)
                        if rawId and not copies[rawId] then
                            props.markOwn(rawId)
                            local okK2, key2 = pcall(keyOf, c)
                            if okK2 and key2 ~= key then
                                states[key] = nil
                                key = key2
                                states[key] = st
                            end
                        end
                    end
                end
                -- The boat's mooring sockets bring back a built-in line when they
                -- are emptied; it looks loaded, and the player plugging it into
                -- the quay within the settling seconds was swallowed: the other
                -- game never saw the line (2026-11-16). A plug-in within reach of
                -- the own player ends the settling.
                local s = settling[key]
                if s and s.untilT > now() then
                    local okE, near = pcall(endNearPlayer, c)
                    if plugCount(st) > plugCount(s.from) and okE and near then
                        settling[key] = nil
                        prev = s.from
                        log("kabel %s: inladdad men inkopplad av mig (%s -> %s)", key, s.from, st)
                    else
                        prev = st
                    end
                elseif s then
                    settling[key] = nil
                end
                local plugsChanged = not prev or prev:match("^(.*)|[^|]*$") ~= a .. "|" .. b
                local pc = c:GetComponentByClass(StaticFindObject(PERSIST_CLASS))
                local isCopy = pc and pc:IsValid() and copies[tostring(pc.PersistentUniqueId)]
                -- A copy whose module was taken apart here paid out cable: 18 m grew to 29 m
                -- while the owner's lay at 18 m (bench 2026-12-17). Kept at its plugged length.
                if isCopy and okL and len then
                    if a ~= "-" and b ~= "-" then
                        M.copyLen[key] = len
                    elseif M.copyLen[key] and len > M.copyLen[key] + 100 then
                        setLength(c, nil, M.copyLen[key])
                        log("kabel %s: kopian lös i ena änden, %.0f cm tillbaka till %.0f", key, len, M.copyLen[key])
                    end
                end
                -- Copies only report plug changes; their length follows the owner's.
                if not first and prev and plugsChanged and not isCopy and plugCount(st) > plugCount(prev)
                    and (applyingCable[key] or 0) <= now() then
                    local okE, near = pcall(endNearPlayer, c)
                    -- Only a cable of the save plugs itself in when its module streams
                    -- in; one laid in this session was plugged by its player, who may
                    -- have walked on (bench 2026-12-21, kabelfjarr.lua: 42 m cable).
                    local okS, saved = pcall(M.ofSave, c)
                    if okE and not near and not (okS and not saved) then
                        log("kabel %s: kopplades in långt från spelaren (%s -> %s), skickas inte", key, prev, st)
                        prev = st
                        plugsChanged = false
                    end
                end
                if not first and prev and plugsChanged and not c.bMooringCable and (applyingCable[key] or 0) <= now()
                    and M.jump.quiet(c, key, prev, st, a, b) then
                    prev = st
                    plugsChanged = false
                end
                M.jump.restore(c, key, a, b)
                -- An end that comes out with no player within 50 m is the world loading
                -- or unloading around it: a guest back from 1.4 km away sent two cables
                -- on the boat as unplugged and the host remade them (bench 2026-12-17;
                -- meigrafd's fork 0.3.34 found the same).
                if not first and prev and plugsChanged and not isCopy and plugCount(st) < plugCount(prev)
                    and (applyingCable[key] or 0) <= now() then
                    local okE, near = pcall(endNearPlayer, c, M.UNPLUG_REACH)
                    if okE and not near then
                        log("kabel %s: lossnade långt från spelaren (%s -> %s), världen laddas, skickas inte", key, prev, st)
                        prev = st
                        plugsChanged = false
                    end
                end
                if not first and prev ~= st and (applyingCable[key] or 0) <= now() and (plugsChanged or not isCopy) then
                    if plugsChanged then
                        log("kabel %s (%s): %s -> %s", key, className(c), tostring(prev), st)
                        if not isCopy then claimBoatForMooring(c, key) end
                    end
                    sendCable(key, c, a, b)
                    if plugsChanged and not c.bMooringCable then M.rest.due[key] = { untilT = now() + M.rest.SECONDS } end
                elseif not first and not isCopy and heldSent[key] and heldSent[key] ~= "2" and (a == "-") ~= (b == "-")
                    and (applyingCable[key] or 0) <= now() then
                    -- Let go or picked up without a plug change.
                    local okH, held = pcall(looseEnd, c, a, b)
                    if okH and held ~= heldSent[key] then
                        log("kabel %s: lösa änden %s", key, held == "1" and "upplockad" or "släppt")
                        sendCable(key, c, a, b)
                        if held == "0" and not c.bMooringCable then M.rest.due[key] = { untilT = now() + M.rest.SECONDS } end
                    end
                end
                if M.rest.due[key] then pcall(M.rest.look, key, c, a, b) end
            end
        end
    end
    pass.moored = moored
    if pass.slice < CABLE_SLICES then return end
    pass = nil
    for key in pairs(states) do M.seenKeys[key] = true end
    if first then
        local n = 0
        for _ in pairs(states) do n = n + 1 end
        log("kablar: %d", n)
    end
    cableStates = states
    table.sort(moorLines)
    pcall(function()
        local boat = require("boat")
        boat.moored = moored
        boat.mooringLines = table.concat(moorLines, ";")
        boat.mooringCables = moorPaths
    end)
end

local function findSocket(sockKey)
    if sockKey == "-" then return nil end
    local ownerKey, name = sockKey:match("^(.*)#([^#]+)$")
    local owner = ownerKey and resolve(ownerKey)
    if not owner then return nil end
    local comps = owner:K2_GetComponentsByClass(StaticFindObject(SOCKET_CLASS))
    for _, elem in ipairs(comps) do
        local okG, obj = pcall(function() return elem:get() end)
        if not okG or obj == nil then obj = elem end
        local ok, n = pcall(function() return obj:GetFName():ToString() end)
        if ok and n == name then return obj end
    end
end

-- A summoned cable has no CableItem, and TryEstablishConnection then drops
-- every socket it finds (disassembly 2026-11-16); it is the main reason only
-- 8 of 35 copies plugged in. Taken from a cable of the same class in the world.
local cableItems = {}       -- class name -> item path
local CABLE_ITEM_FALLBACK = {
    BP_ModuleCable_Electric_C = "/Game/Data/Assets/Cable/DA_Cable_Electricity.DA_Cable_Electricity",
}
local function giveCableItem(cable)
    local cur = cable.CableItem
    if cur and cur:IsValid() then return end
    local cls = cable:GetClass()
    local name = cls:GetFName():ToString()
    local path = cableItems[name]
    if not path then
        for _, c in ipairs(FindObjects(0, name, "", 0, 0, false) or {}) do
            local ok, p = pcall(function()
                local item = c.CableItem
                return item and item:IsValid() and item:GetFullName():match("%S+%s+(%S+)")
            end)
            if ok and p then path = p break end
        end
        path = path or CABLE_ITEM_FALLBACK[name]
        cableItems[name] = path
        log("kabel: CableItem för %s = %s", name, tostring(path))
    end
    local item = path and StaticFindObject(path)
    if item and item:IsValid() then cable.CableItem = item end
end

local spawnCopy
local props_goneHook
local follow = {}           -- key -> { path, side }: copy ends held by the other player

local givenAway = {}        -- key -> until time; messages about it wait until then

local INV_CLASS = "/Script/Voyage.VoyageBaseInventoryComponent"

-- Stored resources: each game ran its own power, and the guest's boat
-- battery stood empty while the host's had 272 (2026-11-15), so nothing on the
-- guest's boat had power. The host sends what the modules near either player
-- hold and the guest's modules are topped up or drained to it. Electricity
-- (type 0) only; diesel, water, oxygen and the rest were never sent, and a
-- half-full tank showed different levels (user 2026-11-22).
-- Both games burn fuel alike (bench: 22 diesel in 30 s in both), so for the
-- other types the side that changed a tank more since the last agreed level
-- (pumping, filling) wins; the guest sends its level back to the host then.
local MODULE_CLASS = "/Script/Voyage.VoyageModuleComponent"
local CHARGE_SECONDS, CHARGE_RADIUS, CHARGE_BATCH = 2, 6000, 25
local lastCharge, chargeSent = -100, {}
local typesOf = {}   -- module key -> resource types with a capacity (fixed per module)
local agreed = {}    -- guest: "key|type" -> level both games last had

-- Custom1-3 are a machine's own working state, not a store: the recycler's
-- Custom2 ran to 0 in the guest's copy and stayed 30 at the host, and the two
-- were set back and forth every 4 s for an hour (player report 29/11).
local CUSTOM_TYPES = { [7] = true, [8] = true, [9] = true }
-- EModuleResourceType::PhysicalEnergy: what a running engine makes, no store a
-- player fills by hand. A guest's copy of an engine lags the host's, and its lower
-- amount went back and cut the host's boat engine under way (meigrafd's fork 0.3.37,
-- his report 20261220-220348: "279.5 -> 103.1"). It never goes back from the guest.
M.ENGINE_ENERGY = 5

local function resourceTypes(key, m)
    local t = typesOf[key]
    if t then return t end
    t = {}
    for i = 0, 31 do
        local okM, max = pcall(function() return m:GetMaxResourceAmount(i) end)
        if okM and max and max > 0 and not CUSTOM_TYPES[i] then t[#t + 1] = i end
    end
    typesOf[key] = t
    return t
end

local function setLevel(m, t, want)
    local d = want - m:GetTotalResourcesAmountForType(t)
    if math.abs(d) < math.max(1, want * 0.02) then return end
    if t == 0 then
        if d > 0 then m:ForceAddResource(0, d) else m:RemoveResource(0, -d, 2) end
    elseif d > 0 then
        m:ForceAddResource(t, d)
    else
        -- AddResource takes a negative amount exactly (RemoveResource lagged, arkiv).
        m:AddResource(t, d)
        -- Not on a VoyageCustomModuleComponent (the gyro's fuel): the guest flew,
        -- the host stayed at 284 and the two sent their levels every 4 s (2026-12-01).
        local now2 = m:GetTotalResourcesAmountForType(t)
        if math.abs(now2 - want) > math.max(1, want * 0.02) and now2 > want then m:RemoveResource(t, now2 - want, 2) end
    end
end

-- Spread like the cable poll: 757 modules in one tick were 29 ms every 2 s.
local CHARGE_SLICES = 5
local chargeSlice

local function sendCharges()
    if not chargeSlice then
        if now() - lastCharge < CHARGE_SECONDS then return end
        lastCharge = now()
        chargeSlice = 0
    end
    local slice = chargeSlice
    chargeSlice = slice + 1 < CHARGE_SLICES and slice + 1 or nil
    local centres = {}
    local pawn = localPC().Pawn
    if pawn and pawn:IsValid() then centres[#centres + 1] = pawn:K2_GetActorLocation() end
    local puppet = puppetOf()
    if puppet and puppet:IsValid() then centres[#centres + 1] = puppet:K2_GetActorLocation() end
    if #centres == 0 then return end
    local character = StaticFindObject("/Script/Engine.Character")
    local ok, found = pcall(require("native").all, "VoyageModuleComponent", 0x30)
    local batch = {}
    local function flush()
        if #batch > 0 then net.send("charge", table.concat(batch, ";")) batch = {} end
    end
    for _, m in ipairs((ok and found) or {}) do
        if inSlice(m, slice, CHARGE_SLICES) then pcall(function()
            -- Distance first: the name check on every module of the world
            -- made this a 30 ms stall every 2 s (2026-11-17).
            if not m:IsValid() then return end
            local a = m:GetOwner()
            if not (a and a:IsValid()) then return end
            local l = a:K2_GetActorLocation()
            local near = false
            for _, c in ipairs(centres) do
                if (c.X - l.X) ^ 2 + (c.Y - l.Y) ^ 2 + (c.Z - l.Z) ^ 2 < CHARGE_RADIUS ^ 2 then near = true break end
            end
            if not near or a:IsA(character) or m:GetFullName():find("Default__", 1, true) then return end
            local key = keyOf(a)
            local parts, any = {}, false
            for _, t in ipairs(resourceTypes(key, m)) do
                local amount = m:GetTotalResourcesAmountForType(t)
                local k = key .. "|" .. t
                if amount > 0 or (chargeSent[k] and chargeSent[k] > 0) then
                    chargeSent[k] = amount
                    parts[#parts + 1] = string.format("%d:%.1f", t, amount)
                    any = true
                end
            end
            if not any then return end
            batch[#batch + 1] = key .. "=" .. table.concat(parts, ",")
            if #batch >= CHARGE_BATCH then flush() end
        end) end
    end
    flush()
end

-- Machine on/off ----------------------------------------------------------
-- A machine's on/off is the module's desired state (0 off, 2 on). Its button
-- is a Generic_Switch child, but SetDesiredModuleState turns the machine on
-- without the button moving or StateUpdated firing (bench 2026-12-01), and
-- machines were not synced for the user although every button flipped from a
-- script was (user 2026-12-01). So the desired state of modules near the
-- players is read once a second and a change is sent as mstate.
-- seen: module key -> desired state last seen or set here
local MS = { RADIUS = 6000, SETTLE = 3, SECONDS = 1, LIST_SECONDS = 10, SLICES = 5, pending = {}, tries = {}, pendingAt = -100 }
local function resetModuleStates()
    MS.list, MS.building, MS.slice, MS.lastList, MS.lastPoll, MS.seen = {}, nil, nil, -100, -100, {}
    MS.pending, MS.tries, MS.setAt = {}, {}, {}
end
resetModuleStates()

-- A fabricator goes between standby (1) and on (2) by itself for every piece. Set on the other
-- copy mid-queue that one stopped for good, with the rest of the queue left in it (bench
-- 2026-12-24: 5 of 10): for a fabricator only off and not off are synced.
function MS.ownChoice(a, was, st)
    return was ~= 0 and st ~= 0 and a:GetClass():GetFName():ToString():find("Fabricator", 1, true) ~= nil
end

-- The one module of an actor whose state is synced: a received state is set on the first.
-- The Surface Runner has two, its hull (0) and its wheels' drivetrain (2, the first), under
-- one key: 0 and 2 were sent over and over, the drivetrain ended at 0 and was saved that way,
-- and the Runner stood still for good (player reports 2026-12-26). It has no button.
function MS.synced(a, m)
    if m:GetClass():GetFName():ToString() == "VoyageVehicleDrivetrainComponent" then return false end
    return a:GetComponentByClass(StaticFindObject(MODULE_CLASS)):GetAddress() == m:GetAddress()
end

local function listModuleStates()
    if not MS.slice then
        if now() - MS.lastList < MS.LIST_SECONDS then return end
        MS.lastList = now()
        MS.slice, MS.building = 0, {}
    end
    local slice = MS.slice
    MS.slice = slice + 1 < MS.SLICES and slice + 1 or nil
    local centres = {}
    local pawn = localPC().Pawn
    if pawn and pawn:IsValid() then centres[#centres + 1] = pawn:K2_GetActorLocation() end
    local puppet = puppetOf()
    if puppet and puppet:IsValid() then centres[#centres + 1] = puppet:K2_GetActorLocation() end
    local character = StaticFindObject("/Script/Engine.Character")
    local ok, found = pcall(require("native").all, "VoyageModuleComponent", 0x30)
    for _, m in ipairs((ok and found) or {}) do
        if inSlice(m, slice, MS.SLICES) then pcall(function()
            if not m:IsValid() then return end
            local a = m:GetOwner()
            if not (a and a:IsValid()) then return end
            local l = a:K2_GetActorLocation()
            local near = false
            for _, c in ipairs(centres) do
                if (c.X - l.X) ^ 2 + (c.Y - l.Y) ^ 2 + (c.Z - l.Z) ^ 2 < MS.RADIUS ^ 2 then near = true break end
            end
            if not near or a:IsA(character) then return end
            -- Levers, throttle and wheel have their own sync (switch, boat.lua).
            local cls = a:GetClass():GetFName():ToString()
            if cls:find("Generic_Switch", 1, true) or cls:find("BP_Throttle", 1, true) or cls:find("BP_Steering", 1, true) then return end
            local path = pathOf(m)
            if path:find("Default__", 1, true) or not MS.synced(a, m) then return end
            MS.building[#MS.building + 1] = { path = path, key = keyOf(a) }
        end) end
    end
    if not MS.slice then MS.list, MS.building = MS.building, nil end
end

local function pollModuleStates()
    if now() - MS.lastPoll < MS.SECONDS then return end
    MS.lastPoll = now()
    if now() - MS.pendingAt >= 10 then
        MS.pendingAt = now()
        for key, st in pairs(MS.pending) do
            pcall(MS.handle, { "mstate", "", key, tostring(st) })
            MS.tries[key] = (MS.tries[key] or 0) + 1
            if not MS.pending[key] then
                MS.tries[key] = nil
                log("maskin %s: väntande läge %d satt", key, st)
            elseif MS.tries[key] >= 60 then
                MS.pending[key], MS.tries[key] = nil, nil
                log("maskin %s: väntande läge ges upp efter 10 min", key)
            end
        end
    end
    for _, e in ipairs(MS.list) do
        pcall(function()
            local m = StaticFindObject(e.path)
            if not (m and m:IsValid()) then return end
            local st = m:GetDesiredModuleState()
            local was = MS.seen[e.key]
            MS.seen[e.key] = st
            if was == nil or was == st or MS.ownChoice(m:GetOwner(), was, st) then return end
            -- Some machines pick their own state in each game: sent back, the two games
            -- switched one over and over for minutes (player log 2026-12-22).
            if now() - (MS.setAt[e.key] or -100) < MS.SETTLE then return end
            net.send("mstate", e.key, st)
            log("maskin %s -> läge %d", e.key, st)
        end)
    end
end

local function handleModuleState(msg)
    local key, st = msg[3], tonumber(msg[4])
    if not st then return end
    local a = resolve(key)
    local m = a and a:GetComponentByClass(StaticFindObject(MODULE_CLASS))
    if not (m and m:IsValid()) then
        -- Set where this game had it unloaded: tried again later (user 2026-12-17).
        if not MS.pending[key] then log("maskin %s finns inte här, läget väntar", key) end
        MS.pending[key] = st
        return
    end
    MS.pending[key] = nil
    if not MS.synced(a, m) then return end
    MS.seen[key] = st
    local cur = m:GetDesiredModuleState()
    if cur == st then return end
    if MS.ownChoice(a, cur, st) then MS.seen[key] = cur return end
    MS.setAt[key] = now()
    m:SetDesiredModuleState(st)
    log("maskin %s satt till läge %d (nu %s)", key, st, tostring(m:GetDesiredModuleState()))
end
MS.handle = handleModuleState

-- A module the host has and this game has not (not streamed in here) sent
-- every 2 s made a scan of every saved object each time (75 ms, 2026-11-24);
-- one not found is left alone for a while.
local MISS_SECONDS = 30
local chargeMiss = {}  -- key -> time it was not found

-- A module with a cable to this player's own body. The guest charging itself
-- from a battery drained only its copy; the host's cable goes to the puppet's
-- battery, which is closed to the game's flow, so the host's battery stayed
-- full and topped the guest's up again every 2 s (user 2026-11-30). For such
-- a module electricity goes back to the host like the other types.
local function feedsMe(key)
    local mark = "|" .. key .. "#"
    for _, st in pairs(cableStates or {}) do
        if st:find("@jag#", 1, true) and ("|" .. st):find(mark, 1, true) then return true end
    end
    return false
end

-- A store a player fills by hand (meigrafd's fork 0fefc02, his report
-- 20261221-204105: a guest's plant bed showed soil 102 %, the host's 0 %).
-- The bed's blueprint adds to its soil (type 10) when a piece hits its soil
-- box and destroys the piece, in the guest's game alone. A guest's own change
-- is found only in a host line for that type, and the host sends nothing for
-- an empty store. So the bed's hit call is heard through the DLL and the new
-- level goes to the host at once; a host line within one charge round after
-- it may be from before the host heard and is not set for that type.
M.HAND = { EVERY = 10, tryAt = -100, left = nil, done = {}, at = {}, hookedAt = {},
    FILLS = {
        { "/Game/Blueprints/Farming/New/BP_FarmingSeedBed.BP_FarmingSeedBed_C:BndEvt__BP_FarmingSeedBed_SoilCollider_K2Node_ComponentBoundEvent_0_ComponentHitSignature__DelegateSignature", { 10 } },
    } }

function M.HAND.justTold(k)
    local at = M.HAND.at[k]
    if not at then return false end
    if now() - at < CHARGE_SECONDS then return true end
    M.HAND.at[k] = nil
    return false
end

function M.HAND.filled(a, types)
    if isHost or not (a and a:IsValid()) then return end
    local m = a:GetComponentByClass(StaticFindObject(MODULE_CLASS))
    if not (m and m:IsValid()) then return end
    local key = keyOf(a)
    local has, back = {}, {}
    for _, t in ipairs(resourceTypes(key, m)) do has[t] = true end
    for _, t in ipairs(types) do
        if has[t] then
            local k = key .. "|" .. t
            local mine, was = m:GetTotalResourcesAmountForType(t), agreed[k] or 0
            if math.abs(mine - was) > math.max(1, was * 0.02) then
                agreed[k], M.HAND.at[k] = mine, now()
                back[#back + 1] = string.format("%s=%d:%.1f", key, t, mine)
                log("nivå %s typ %d fylld för hand här: %.1f -> %.1f, skickas", key, t, was, mine)
            end
        end
    end
    if #back > 0 then net.send("chargeback", table.concat(back, ";")) end
end

function M.HAND.tick()
    if isHost or M.HAND.left == 0 or now() - M.HAND.tryAt < M.HAND.EVERY then return end
    M.HAND.tryAt = now()
    local native = require("native")
    if not native.hooks() then M.HAND.left = 0 return end
    local n = 0
    for i, f in ipairs(M.HAND.FILLS) do
        if not M.HAND.done[i] then
            local fn = StaticFindObject(f[1])
            local addr = fn and fn:IsValid() and fn:GetAddress()
            if addr and (M.HAND.hookedAt[i] == addr or native.onCall(f[1], function(obj)
                local ok, err = pcall(M.HAND.filled, obj, f[2])
                if not ok then log("fylld för hand, fel: %s", tostring(err)) end
            end)) then
                M.HAND.hookedAt[i], M.HAND.done[i] = addr, true
                log("nivåer: %s hörs via DLL:en (fyller typ %s för hand)", f[1]:match("[^:]+$"), table.concat(f[2], ","))
            else
                n = n + 1
            end
        end
    end
    M.HAND.left = n
end

local function receiveCharges(msg)
    local cls = StaticFindObject(MODULE_CLASS)
    local back = {}
    for key, list in (msg[3] or ""):gmatch("([^;=]+)=([^;]+)") do
        pcall(function()
            if chargeMiss[key] and now() - chargeMiss[key] < MISS_SECONDS then return end
            local a = resolve(key)
            local m = a and a:GetComponentByClass(cls)
            if not (m and m:IsValid()) then chargeMiss[key] = now() return end
            chargeMiss[key] = nil
            for ts, v in list:gmatch("(%d+):([%d%.%-]+)") do
                local t, host = tonumber(ts), tonumber(v)
                if not CUSTOM_TYPES[t] and not M.HAND.justTold(key .. "|" .. t) then
                    local k = key .. "|" .. t
                    local mine, was = m:GetTotalResourcesAmountForType(t), agreed[k]
                    local tol = math.max(1, host * 0.02)
                    if (t ~= 0 or feedsMe(key)) and t ~= M.ENGINE_ENERGY and was and math.abs(mine - was) > math.abs(host - was) + tol then
                        agreed[k] = mine
                        back[#back + 1] = string.format("%s=%d:%.1f", key, t, mine)
                        log("nivå %s typ %d ändrad här: %.1f -> %.1f (värden %.1f), skickas", key, t, was, mine, host)
                    else
                        setLevel(m, t, host)
                        agreed[k] = host
                    end
                end
            end
        end)
    end
    if #back > 0 then net.send("chargeback", table.concat(back, ";")) end
end

-- Host: levels the guest changed itself.
local function receiveChargeBack(msg)
    local cls = StaticFindObject(MODULE_CLASS)
    for key, list in (msg[3] or ""):gmatch("([^;=]+)=([^;]+)") do
        pcall(function()
            local a = resolve(key)
            local m = a and a:GetComponentByClass(cls)
            if not (m and m:IsValid()) then return end
            for ts, v in list:gmatch("(%d+):([%d%.%-]+)") do
                local t, want = tonumber(ts), tonumber(v)
                if t ~= M.ENGINE_ENERGY then
                    local cur = m:GetTotalResourcesAmountForType(t)
                    setLevel(m, t, want)
                    log("nivå %s typ %d från gästen: %.1f -> %.1f", key, t, cur, m:GetTotalResourcesAmountForType(t))
                end
            end
        end)
    end
end

local function inventories()
    local list, seen = {}, {}
    for _, owner in ipairs({ localPC().Pawn, localPC() }) do
        local ok, comps = pcall(function() return owner:K2_GetComponentsByClass(StaticFindObject(INV_CLASS)) end)
        for _, c in ipairs((ok and comps) or {}) do
            local okG, obj = pcall(function() return c:get() end)
            local inv = (okG and obj) or c
            local addr = inv:GetAddress()
            if not seen[addr] then
                seen[addr] = true
                list[#list + 1] = inv
            end
        end
    end
    return list
end

local function counts(item)
    local t = {}
    for _, inv in ipairs(inventories()) do
        local ok, k = pcall(function() return inv:GetNumItems(item) end)
        t[inv:GetAddress()] = { inv = inv, n = (ok and k) or 0 }
    end
    return t
end

local function describe(t)
    local parts = {}
    for _, e in pairs(t) do parts[#parts + 1] = e.inv:GetFName():ToString() .. "=" .. e.n end
    return table.concat(parts, " ")
end

-- Our own cable, removed by the other player through their copy: it is
-- unplugged with our own pawn, which reels it into our inventory with its
-- full length (destroying the actor or StartCableReelIn refunded nothing).
-- The refund is then taken out of the inventory that grew and sent to the
-- player who removed it.
-- Two cables of one item within the 3 s: what came back for both was counted for the
-- first and the second was then replaced in full as well. They share one count, settled
-- by the last of them.
M.giving = {}               -- item path -> { before, expected, n }
local function giveAway(cable, key)
    givenAway[key] = now() + 5
    local utils = StaticFindObject("/Script/Voyage.Default__VoyageInventoryUtils")
    local okI, item = pcall(function() return utils:FindItemForActor(cable) end)
    local itemPath = okI and item and item:IsValid() and pathOf(item)
    local open = itemPath and M.giving[itemPath]
    local before = open and open.before or itemPath and counts(item) or {}
    -- What the cable is worth: the length it still carries. The game's own
    -- unplug put 0-33 m of a 90 m cable back and StartCableReelIn returned
    -- false every time, so the remover got a stub and the rest of the cable was
    -- gone (user report 2026-12-07). The rest is refunded below.
    local okL, _, cableLen = pcall(lengthOf, cable)
    -- CableLength is in cm (one segment is 12 cm), the inventory counts metres.
    local expected = ((okL and tonumber(cableLen)) or 0) / 100
    local pawn = localPC().Pawn
    local a, b = plugsOf(cable)
    for _, sk in ipairs({ a, b }) do
        if sk ~= "-" and cable:IsValid() then
            local sock = findSocket(sk)
            local ok, err = pcall(function() sock:ReleaseSocketCable(pawn) end)
            log("kabel %s: borttagen av den andra, släpper %s: %s", key, sk, ok and "ok" or tostring(err))
        end
    end
    -- A mooring line belongs to the boat, not the inventory: unplugged it
    -- stood stiff at full length (2026-11-18). Removed, the boat's socket
    -- brings back its built-in line, folded up, as when the owner removes it.
    local okM, moor = pcall(function() return cable.bMooringCable end)
    if okM and moor then
        noteEmptied(a, b)
        if cable:IsValid() then cable:K2_DestroyActor() end
        log("kabel %s: förtöjningslina borttagen av den andra, båtens egen lina tillbaka", key)
        return
    end
    if cable:IsValid() then
        local ok, res = pcall(function() return cable:StartCableReelIn() end)
        log("kabel %s: kvar efter urkoppling, StartCableReelIn -> %s", key, tostring(res))
    end
    if not itemPath then log("kabel %s: hittar inte kabelns föremål, stannar här", key) return end
    open = open or { before = before, expected = 0, n = 0 }
    open.expected, open.n = open.expected + expected, open.n + 1
    M.giving[itemPath] = open
    ExecuteInGameThreadWithDelay(3000, function()
        open.n = open.n - 1
        if open.n > 0 then return end
        if M.giving[itemPath] == open then M.giving[itemPath] = nil end
        local expected = open.expected
        local it = StaticFindObject(itemPath)
        local after = counts(it)
        log("kabel %s: före %s | efter %s", key, describe(before), describe(after))
        local sent = 0
        for addr, e in pairs(after) do
            local grew = e.n - ((before[addr] and before[addr].n) or 0)
            if grew > 0 then
                local ok, removed = pcall(function() return e.inv:RemoveItem(it, grew, -1, true) end)
                log("kabel %s: tar %d från %s -> %s, nu %s", key, grew, e.inv:GetFName():ToString(),
                    ok and tostring(removed) or tostring(removed), tostring(e.inv:GetNumItems(it)))
                if ok and removed and removed > 0 then sent = sent + removed end
            end
        end
        if sent > 0 then net.send("give", itemPath, sent) end
        local missing = math.floor(expected - sent + 0.5)
        if missing > 0 then
            net.send("give", itemPath, missing)
            log("kabel %s: gav %d av %d (spelet gav %d, resten ersätts)", key, sent + missing, math.floor(expected + 0.5), sent)
        end
    end)
end

local PLAYER_INVENTORY = 1   -- EVoyageInventoryType::PlayerInventory

local function receiveGive(msg)
    local path, n = msg[3], tonumber(msg[4])
    local item = StaticFindObject(path)
    if not (item and item:IsValid()) or not n or n <= 0 then log("ge: okänt föremål %s", tostring(path)) return end
    local okP, inv = pcall(function() return localPC():GetInventoryComponent(PLAYER_INVENTORY) end)
    if not (okP and inv and inv:IsValid()) then log("ge: hittar inte spelarens inventarie") return end
    local before = inv:GetNumItems(item)
    local ok, err = pcall(function() inv:AddItems({ [item] = n }, true, true, 0) end)
    log("ge: %d st %s till %s: %s (%s -> %s)", n, path, inv:GetFName():ToString(), ok and "ok" or tostring(err),
        tostring(before), tostring(inv:GetNumItems(item)))
end

-- The other player removed their copy of our cable (picked it up, or the
-- game removed it when they unplugged it): the cable goes to them.
props_goneHook = function(owner, id)
    local cableClass = StaticFindObject("/Script/Voyage.ModulesConnectCable")
    if not (cableClass and cableClass:IsValid() and owner:IsA(cableClass)) then return false end
    local pc = owner:GetComponentByClass(StaticFindObject(PERSIST_CLASS))
    local localId = pc and pc:IsValid() and tostring(pc.PersistentUniqueId)
    if localId and copies[localId] then return false end
    if localId then props.suppressGone(localId) end
    giveAway(owner, "i" .. id)
    return true
end


local goneEarly = {}         -- key -> time a gone message came for a cable we had no copy of
local consumedOf = {}        -- key -> the sender's ItemsConsumed
local looseInfo = {}         -- key -> { held, pos } for the sender's loose end
local retries = {}           -- key -> { n, at, path, args }: copies not yet plugged in as sent
local RETRY_COUNT, RETRY_SECONDS = 3, 1.5

-- From meigrafd's fork (0.3.34): the game's ConnectCable writes past its own
-- memory for a cable that has more segments than the way between the two
-- sockets (read in the game's code and two crash dumps, 2026-12-16): one
-- segment per 20 cm of that way, room for twice the count, old points moved up
-- by the count. That was the crash of 0.2.62/0.2.63: copies got their full
-- length first. So: plugged in first, length after, and only a cable whose
-- points fit. A fresh copy has 9 (fits from 1.6 m on).
-- ConnectCable and Update 8 helpers (meigrafd's fork), in M: power.lua has no local left.
M.UNPLUG_REACH = 5000
M.np = {}
M.np.PLUG_SEGMENTS_PER_CM = 0.05
M.np.CABLE_LIB = "/Script/Voyage.Default__VoyageMiscBlueprintFunctionLibrary"
M.np.AWAY_COUNT = 20
M.np.MAX_CABLE_CM = 100000

function M.np.plugFits(cable, dist)
    local need = math.floor(dist * M.np.PLUG_SEGMENTS_PER_CM)
    if need <= 1 then return true, 0, need end
    local ok, n = pcall(function() return math.max(#cable.Cable.Particles, (cable.Cable.NumSegments or 0) + 1) end)
    if not ok then return false, -1, need end
    return n <= need + 1, n, need
end

function M.np.span(sockA, sockB)
    local sa, sb = findSocket(sockA), findSocket(sockB)
    if not (sa and sb) then return nil end
    local ok, d = pcall(function()
        local a, b = sa:K2_GetComponentLocation(), sb:K2_GetComponentLocation()
        return math.sqrt((a.X - b.X) ^ 2 + (a.Y - b.Y) ^ 2 + (a.Z - b.Z) ^ 2)
    end)
    return ok and d or nil
end

-- A socket not at its place yet while its zone loads: one end of a 12 m cable
-- was 13.9 km from the other in meigrafd's logs, and the copy got that long.
function M.np.apart(dist, len)
    if not dist then return false end
    if len and len > 0 then return dist > 2 * len + 1000 end
    return dist > M.np.MAX_CABLE_CM
end

-- Longer for the way dist; false when that is more than its longest (MaxLengthBase, 20 m;
-- MaxLength is 0 on the game's own cables).
function M.np.payOut(cable, dist)
    local need, max = dist * 1.1, math.max(cable.MaxLength or 0, cable.MaxLengthBase or 0)
    if max <= 0 or dist > max then return false end
    local ok, err = pcall(function()
        local have, segs = cable.Cable.CableLength or 0, cable.Cable.NumSegments or 0
        if have <= 0 or segs <= 0 then return end
        local steps = math.ceil((math.min(need, max) - have) / (have / segs))
        if steps > 0 then cable:AddSegments(0, steps) end
    end)
    if not ok then log("kabel: förlängning %s", tostring(err)) end
    return ok and (cable.Cable.CableLength or 0) * 1.5 + 200 >= dist
end

function M.np.tooShort(cable, sockA, sockB)
    local dist, len = M.np.span(sockA, sockB), cable.Cable.CableLength or 0
    return dist ~= nil and len > 0 and dist > len * 1.5 + 200
end

-- A copy too long for the span is shortened first (MinSegments 1, removing allowed,
-- AddSegments with a negative count), as meigrafd's fork does; its length is set
-- back after plugging in (lengthLater). Without it the copy of a short cable lay
-- loose in a heap on Update 8 (player report 2026-12-20, 13 of them in one evening).
function M.np.shrinkToFit(cable, n, need)
    local ok, err = pcall(function()
        cable.MinSegments = 1
        cable.bAllowRemoveSegments = true
        cable:AddSegments(1, (need + 1) - n)
    end)
    if not ok then log("kabel: kortning %s", tostring(err)) end
    return ok
end

function M.np.plugBoth(cable, sockA, sockB, isCopy)
    if sockA == "-" or sockB == "-" then return false end
    local sa, sb = findSocket(sockA), findSocket(sockB)
    if not (sa and sb) then return false end
    local lib = StaticFindObject(M.np.CABLE_LIB)
    if not (lib and lib:IsValid()) then return false end
    local dist = M.np.span(sockA, sockB)
    if not dist then return false end
    local fits, n, need = M.np.plugFits(cable, dist)
    if not fits and isCopy and n > 0 and M.np.shrinkToFit(cable, n, need) then
        local n0 = n
        fits, n, need = M.np.plugFits(cable, dist)
        log("kabel: kortad från %d till %d punkter för %d segment (%.0f cm)", n0, n, need, dist)
    end
    if not fits then
        log("kabel: %d punkter får inte plats på %d segment (%.0f cm), inte via ConnectCable", n, need, dist)
        return false
    end
    if not pcall(function() lib:ConnectCable(cable, sa, sb) end) then return false end
    local a, b = plugsOf(cable)
    return a == sockA and b == sockB
end

-- Update 8 removed ModulesConnectCable:TryEstablishConnection (meigrafd,
-- 2026-12-16): asked of the game once by the function's own object.
function M.np.hasTry()
    if M.np.tryKnown == nil then
        local ok, f = pcall(StaticFindObject, "/Script/Voyage.ModulesConnectCable:TryEstablishConnection")
        M.np.tryKnown = (ok and f and f:IsValid()) and true or false
        log("kabel: spelet %s TryEstablishConnection", M.np.tryKnown and "har" or "saknar")
    end
    return M.np.tryKnown
end

-- Plugging the game's way without TryEstablishConnection (gone in Update 8),
-- from meigrafd's fork 0.3.35 (tried there 2026-12-19: power and data cables,
-- 9 to 34 points, short ones and hoses laid in a curve).
-- One end in, the other wanted in a socket: the socket holding the cable is
-- told the other socket and which end goes there (1 = A, 2 = B). Only when
-- the free socket is free: the game throws out whatever sits in it.
function M.np.plugLoose(cable, sockA, sockB, hereA, hereB)
    local inA, inB = hereA == sockA and hereB == "-", hereB == sockB and hereA == "-"
    if sockA == "-" or sockB == "-" or not (inA or inB) then return false end
    local holds, free = findSocket(inA and sockA or sockB), findSocket(inA and sockB or sockA)
    if not (holds and holds:IsValid() and free and free:IsValid()) then return false end
    if free:IsSocketConnectedOrHasCable() == true or holds:IsValidConnection(free) ~= true then return false end
    holds:SetCableConnection(free, inA and 2 or 1)
    if not cable:IsValid() then return false end
    local nowA, nowB = plugsOf(cable)
    return nowA == sockA and nowB == sockB
end

-- The first end: a free helper socket (the own body's, or the cable's other
-- socket) is told it holds this cable, plugs the end and forgets the cable
-- again. It must forget: a socket still noting the cable threw it out when
-- told to take the second end, and the game crashed.
function M.np.plugFirst(cable, sock, other, side)
    if not (sock and sock:IsValid()) or sock:IsSocketConnectedOrHasCable() ~= false then return false end
    local h
    for _, c in ipairs({ findSocket("@jag#" .. BODY_SOCKET) or false, other or false }) do
        if c and c:IsValid() and c:GetAddress() ~= sock:GetAddress() and c:IsSocketConnectedOrHasCable() == false then h = c break end
    end
    if not h then return false end
    local ok, err = pcall(function()
        h.ConnectionCable = cable
        h:SetCableConnection(sock, side)
    end)
    if h:IsValid() then h.ConnectionCable = nil end
    if not ok then log("kabel: spelets inkoppling av en första ände: %s", tostring(err)) end
    return ok
end

-- A cable with no end in, plugged the game's way whatever its length.
function M.np.plugEnds(cable, sockA, sockB)
    local hereA, hereB = plugsOf(cable)
    if hereA ~= "-" or hereB ~= "-" or (sockA == "-" and sockB == "-") then return false end
    local one = (sockA == "-") ~= (sockB == "-")
    -- A mooring line with one end in is reeled in by the game.
    if one and cable.bMooringCable == true then return false end
    local sa, sb = sockA ~= "-" and findSocket(sockA) or nil, sockB ~= "-" and findSocket(sockB) or nil
    if (sockA ~= "-" and not sa) or (sockB ~= "-" and not sb) then return false end
    if sa and sb and (sb:IsSocketConnectedOrHasCable() ~= false or sa:IsValidConnection(sb) ~= true) then return false end
    if not M.np.plugFirst(cable, sa or sb, sa and sb, sa and 1 or 2) or not cable:IsValid() then return false end
    hereA, hereB = plugsOf(cable)
    if sa and sb and not (hereA == sockA and hereB == sockB) then return M.np.plugLoose(cable, sockA, sockB, hereA, hereB) end
    return hereA == sockA and hereB == sockB
end

function M.np.tryEnds(cable, sockA, sockB)
    local ok, res = pcall(M.np.plugEnds, cable, sockA, sockB)
    if not ok then log("kabel: inkoppling av ändarna: %s", tostring(res)) end
    return ok and res == true
end

local function applyCable(cable, key, sockA, sockB, class, maxLen, len)
    applyingCable[key] = now() + 3
    local pc = cable:GetComponentByClass(StaticFindObject(PERSIST_CLASS))
    local localId = pc and pc:IsValid() and pc.PersistentUniqueId
    -- Only copies take the sender's length; an original keeps its own, which
    -- decides how much cable is refunded when it is removed.
    local hereA, hereB = plugsOf(cable)
    local isCopy = copies[tostring(localId)] ~= nil
    local bothWanted = sockA ~= "-" and sockB ~= "-" and not (hereA == sockA and hereB == sockB)
    local lengthLater = isCopy and bothWanted
    if isCopy then
        if not lengthLater then setLength(cable, maxLen, len) end
        if len and len > 0 then M.copyLen[key] = len end
        -- The game saves ItemsConsumed and rebuilds the length from it on
        -- load: copies saved with 0 came back 96 cm long (2026-11-17).
        local consumed = consumedOf[key]
        if consumed then pcall(function() cable.ItemsConsumed = consumed end) end
    end
    if hereA == sockA and hereB == sockB then
        -- Same plugs, the loose end let go or picked up: it stopped or starts
        -- following the puppet's hand.
        local loose = looseInfo[key]
        if loose and copies[tostring(localId)] and (sockA == "-") ~= (sockB == "-") then
            local side = sockA == "-" and "SphereA" or "SphereB"
            if loose.held then
                follow[key] = follow[key] or { path = pathOf(cable), side = side, back = loose.back }
            elseif follow[key] or loose.pos then
                follow[key] = nil
                if loose.pos then pcall(function() cable[side]:K2_SetWorldLocation(loose.pos, false, {}, true) end) end
            end
        end
        -- As wanted: a retry still waiting holds an older wish and would plug an end in again.
        retries[key] = nil
        return
    end
    -- Unplugging through the game (ReleaseSocketCable) reels the cable into
    -- this player's inventory, so it is never used here.
    if (hereA ~= "-" and hereA ~= sockA) or (hereB ~= "-" and hereB ~= sockB) then
        -- A cable from the save is in both games and counts as ours. Unplugged at one end
        -- by the other player, it was taken for removed: reeled in and refunded here,
        -- and when they plugged it in again the late messages were ignored, so it never
        -- came back (bench 2026-11-25, cables missing for the guest). With an end still
        -- in, it is replaced by a copy like any other unplugged cable.
        -- Only for a cable we did not lay: one we laid, unplugged by them through their
        -- copy, is handed over to them as before (that copy is gone in their game).
        local weLaid = key:sub(1, 2) == (isHost and "ih" or "ig")
        local oneEndIn = not weLaid and (sockA ~= "-" or sockB ~= "-")
        -- A mooring line they let go of is freed at that end, not removed: the game
        -- then reels it into its socket as in singleplayer (2026-11-30).
        local okM, moor = pcall(function() return cable.bMooringCable end)
        if oneEndIn and not copies[tostring(localId)] and okM and moor then
            local freed = false
            for i, conn in ipairs({ cable.ConnectorMeshA, cable.ConnectorMeshB }) do
                local want, here = i == 1 and sockA or sockB, i == 1 and hereA or hereB
                if want == "-" and here ~= "-" then
                    local s = cable:GetSocket(conn)
                    if s and s:IsValid() then s:BreakConnection(nil) freed = true end
                end
            end
            if freed then
                retries[key] = nil
                log("kabel %s: förtöjningslina släppt hos den andra, släppt här också", key)
                return
            end
        end
        if copies[tostring(localId)] or oneEndIn then
            if localId and localId ~= 0 then props.suppressGone(tostring(localId)) end
            -- Our copy of their cable: they unplugged an end and hold it, so
            -- the copy is re-created with only the end that is still in.
            cable:K2_DestroyActor()
            log("kabel %s: urkopplad hos den andra, %s borttagen", key, copies[tostring(localId)] and "kopian" or "vår kabel")
            if sockA ~= "-" or sockB ~= "-" then spawnCopy(key, class or pathOf(cable:GetClass()), sockA, sockB, maxLen, len) end
        else
            -- Our own cable, unplugged by them through their copy (which the
            -- game removes at once). Its removal here is sent: a copy knocked
            -- out of a socket by another cable stayed hanging in their game
            -- (2026-11-24).
            giveAway(cable, key)
        end
        return
    end
    -- A copy already plugged in at one end hardly ever took its second end
    -- (logs 2026-11-15/16: 0 of 10), while a fresh copy given both ends at
    -- once did about half the time; so it is made again with both.
    if copies[tostring(localId)] and sockA ~= "-" and sockB ~= "-" and (hereA == "-") ~= (hereB == "-") then
        if localId and localId ~= 0 then props.suppressGone(tostring(localId)) end
        local cls = class or pathOf(cable:GetClass())
        cable:K2_DestroyActor()
        log("kabel %s: andra änden kom, kopian görs om med båda", key)
        spawnCopy(key, cls, sockA, sockB, maxLen, len)
        return
    end
    if bothWanted then
        local dist = M.np.span(sockA, sockB)
        if M.np.apart(dist, isCopy and len or nil) then
            local r = retries[key]
            local away = (r and r.away or 0) + 1
            if away == 1 then log("kabel %s: uttagen %.0f m isär här, kabeln %.0f m: väntar på att de kommer på plats", key, dist / 100, (len or 0) / 100) end
            if away <= M.np.AWAY_COUNT then
                retries[key] = { n = r and r.n or 0, away = away, at = now() + RETRY_SECONDS, path = pathOf(cable),
                    args = { sockA, sockB, class, maxLen, len } }
                return
            end
            retries[key] = nil
            log("kabel %s: uttagen förblev %.0f m isär, kopplas inte in", key, dist / 100)
            return
        end
    end
    -- A cable of this game with one end in and the other plugged in at the
    -- other: the game's own plug for a second end, before anything is moved.
    if bothWanted and not isCopy then
        local okG, plugged = pcall(M.np.plugLoose, cable, sockA, sockB, hereA, hereB)
        if not okG then log("kabel %s: spelets inkoppling av en lös ände: %s", key, tostring(plugged)) end
        if okG and plugged then
            retries[key], follow[key] = nil, nil
            log("kabel %s: lösa änden inkopplad genom spelet (SetCableConnection)", key)
            return
        end
    end
    -- A loose end in the other player's hand is put at their puppet (left near
    -- our own pawn it gets plugged into our character); one lying loose is put
    -- where it lies there.
    local loose = looseInfo[key]
    local held = not loose or loose.held
    local puppet = puppetOf()
    local hand = puppet and puppet:IsValid() and puppet:K2_GetActorLocation()
    if hand then hand.Z = hand.Z + 100 end
    if not held then hand = loose.pos end
    follow[key] = nil
    if held and copies[tostring(localId)] and (sockA == "-") ~= (sockB == "-") then
        follow[key] = { path = pathOf(cable), side = sockA == "-" and "SphereA" or "SphereB", back = loose and loose.back }
    end
    for _, side in ipairs({ { sockA, hereA, cable.SphereA }, { sockB, hereB, cable.SphereB } }) do
        local want, have, sphere = side[1], side[2], side[3]
        if want ~= "-" and have ~= want then
            local sock = findSocket(want)
            if sock then
                sphere:K2_SetWorldLocation(sock:K2_GetComponentLocation(), false, {}, true)
            else
                log("kabel %s: uttag %s saknas här", key, want)
            end
        elseif want == "-" and hand then
            -- Out of reach while plugging in: at the hand it lay within 40 cm
            -- of the puppet's chest socket, the game found that socket for
            -- both ends and plugged in neither (2026-11-16).
            sphere:K2_SetWorldLocation({ X = hand.X, Y = hand.Y, Z = hand.Z + 200 }, false, {}, true)
        end
    end
    pcall(giveCableItem, cable)
    -- Both ends wanted: the game's ConnectCable, as a player's plug-in is
    -- (plugBoth only calls it when the points fit, see above).
    -- TryEstablishConnection only finds sockets near the ends and is the fallback.
    local okT, res
    if M.np.plugBoth(cable, sockA, sockB, isCopy) then
        okT, res = true, "ConnectCable"
    elseif cable:IsValid() and M.np.tryEnds(cable, sockA, sockB) then
        okT, res = true, "SetCableConnection"
    elseif M.np.hasTry() then
        okT, res = pcall(function() return cable:TryEstablishConnection(40) end)
    else
        okT, res = false, "finns inte i spelets version"
    end
    if not cable:IsValid() then
        retries[key], follow[key] = nil, nil
        log("kabel %s: borta under inkopplingen", key)
        return
    end
    if hand then
        for _, side in ipairs({ { sockA, cable.SphereA }, { sockB, cable.SphereB } }) do
            if side[1] == "-" then side[2]:K2_SetWorldLocation(hand, false, {}, true) end
        end
    end
    -- Modules built from the other game's blueprint stand a little off, and
    -- the copy then would not plug in at one end (2026-11-15). Joining the two
    -- sockets directly gives the same power link, with the cable only drawn.
    local linked = ""
    if not (okT and res) and sockA ~= "-" and sockB ~= "-" then
        local sa, sb = findSocket(sockA), findSocket(sockB)
        if sa and sb then
            local okE = pcall(function() sa:EstablishConnection(sb, 1) end)
            linked = okE and string.format(", uttagen ihopkopplade direkt: %s", tostring(sa:IsSocketConnected())) or ", direktkoppling misslyckades"
        end
    end
    log("kabel %s: ska vara %s|%s, TryEstablishConnection %s, nu %s%s", key, sockA, sockB,
        tostring(res), stateOf(cable), linked)
    -- TryEstablishConnection often misses on the first try; a few more tries.
    local nowA, nowB = plugsOf(cable)
    local r = retries[key]
    local done = nowA == sockA and nowB == sockB
    if lengthLater and (done or (r and r.n >= RETRY_COUNT and (nowA ~= "-" or nowB ~= "-"))) then
        setLength(cable, maxLen, len)
    end
    -- Without TryEstablishConnection (Update 8) nothing plugs a single end: the
    -- copy is kept with its end at the socket, not removed after the tries.
    local oneEnd = (sockA == "-") ~= (sockB == "-")
    if done then
        retries[key] = nil
    elseif oneEnd and not M.np.hasTry() and isCopy then
        retries[key] = nil
        log("kabel %s: en ände önskad, spelet kan inte koppla en ensam ände, ligger vid uttaget", key)
    elseif not r or r.n < RETRY_COUNT then
        retries[key] = { n = (r and r.n or 0) + 1, at = now() + RETRY_SECONDS, path = pathOf(cable),
            args = { sockA, sockB, class, maxLen, len } }
    else
        retries[key] = nil
        -- A copy plugged in nowhere hangs loose and is pulled around by the
        -- game: the "ghost cables" on land (2026-11-16). Better none.
        local gone = ""
        -- Also one following the puppet: plugged in nowhere, it only hangs
        -- between the players.
        if copies[tostring(localId)] and nowA == "-" and nowB == "-" then
            follow[key] = nil
            if localId and localId ~= 0 then props.suppressGone(tostring(localId)) end
            pcall(function() cable:K2_DestroyActor() end)
            gone = ", lös kopia borttagen"
        end
        log("kabel %s: kopplas inte in efter %d försök%s", key, RETRY_COUNT + 1, gone)
    end
end

local function runRetries()
    for key, r in pairs(retries) do
        if now() >= r.at then
            local cable = StaticFindObject(r.path)
            if cable and cable:IsValid() then
                r.at = math.huge
                local a = r.args
                pcall(applyCable, cable, key, a[1], a[2], a[3], a[4], a[5])
                if retries[key] == r then retries[key] = nil end
            else
                retries[key] = nil
            end
        end
    end
end

-- A copy that keeps being re-created means the two games disagree about the
-- cable; giving up beats filling the world with cables. Moving a charging cable from
-- one player to the other takes four (one end, both, unplugged, the other body), and
-- with 3 the last one waited 20 s: the cable was missing for the one watching (2026-11-30).
local spawnLog = {}
local SPAWN_LIMIT, SPAWN_WINDOW = 6, 30

local skippedMooring = {}
spawnCopy = function(key, class, sockA, sockB, maxLen, len)
    -- A copy with one end never plugs in, and a mooring line's loose end is
    -- reeled in at the owner anyway: made, removed and made again, it stood
    -- 15 m straight up (2026-11-18). Such a line is not copied until both
    -- ends are in.
    if class and class:find("Mooring", 1, true) and (sockA == "-") ~= (sockB == "-") then
        if not skippedMooring[key] then
            skippedMooring[key] = true
            log("kabel %s: förtöjningslina med en lös ände, ingen kopia", key)
        end
        return
    end
    skippedMooring[key] = nil
    local recent = {}
    for _, t in ipairs(spawnLog[key] or {}) do if now() - t < SPAWN_WINDOW then recent[#recent + 1] = t end end
    if #recent >= SPAWN_LIMIT then
        if #recent == SPAWN_LIMIT then
            log("kabel %s: %d kopior på %d s, väntar med nästa", key, SPAWN_LIMIT, SPAWN_WINDOW)
        end
        spawnLog[key] = recent
        return recent[1] + SPAWN_WINDOW
    end
    recent[#recent + 1] = now()
    spawnLog[key] = recent
    local before = {}
    for _, c in ipairs(allCables()) do before[c:GetAddress()] = true end
    pendingCables[#pendingCables + 1] = { key = key, class = class, sockA = sockA, sockB = sockB, maxLen = maxLen, len = len, before = before, t = now() }
    -- class is the full class path; a cable type nobody has nearby is not
    -- loaded yet, and summon only finds loaded classes.
    local cls = StaticFindObject(class)
    if not (cls and cls:IsValid()) then
        local err
        for _, asset in ipairs({ (class:gsub("_C$", "")), class:match("^(.-)%.") or class }) do
            local ok, e = pcall(LoadAsset, asset)
            err = ok and "ingen klass" or tostring(e)
            cls = StaticFindObject(class)
            if cls and cls:IsValid() then break end
        end
        log("kabel %s: laddar klassen %s: %s", key, class, (cls and cls:IsValid()) and "ok" or tostring(err))
    end
    -- Host: a summoned cable got save id 0 and no RuntimeActorClass, so the
    -- guest's cables were not saved in the host's world. The game's own
    -- runtime spawn gives both (tested 2026-11-15); summon stays as fallback.
    if isHost and cls and cls:IsValid() then
        local okS, made = pcall(function()
            local pawn = localPC().Pawn
            local l = pawn:K2_GetActorLocation()
            return StaticFindObject("/Script/Voyage.Default__VoyageMiscBlueprintFunctionLibrary"):SpawnRuntimeActorFromClass(pawn:GetWorld(), cls,
                { Translation = { X = l.X, Y = l.Y, Z = l.Z + 100 }, Rotation = { X = 0, Y = 0, Z = 0, W = 1 }, Scale3D = { X = 1, Y = 1, Z = 1 } },
                { Value = 0 }, nil, nil)
        end)
        if okS and made and made:IsValid() then
            pendingCables[#pendingCables].path = pathOf(made)
            log("kabel %s: skapar %s som runtime-aktör", key, class)
            return
        end
        log("kabel %s: runtime-skapande misslyckades (%s), summon i stället", key, tostring(made))
    end
    console("summon " .. (class:match("%.([^%.]+)$") or class))
    log("kabel %s: skapar %s", key, class)
end

-- The guest's copies stay out of the save room: powering it there brought up
-- the backup dialog in the guest's game, and the backup belongs to the host's
-- world. The Lazarus modules were kept out too, but the only one is the human
-- growth rack (BP_Module_Lazarus_Rack_C): the guest could not use it, and it
-- said "no water" there while it grew at the host (meigrafd 2026-12-14, his
-- fork 0.3.31). A room outlet has no link to its room, so the save room's is
-- the one with a save room light close by; 15 m took the next room's outlet,
-- 7 m is the save room itself (his fork).
local SAVE_LIGHT = "LightBP_Scifi_Ceiling_SaveRoom_C"
local SAVE_ROOM_RADIUS = 700

local function nearestSaveLight(actor)
    local ok, found = pcall(FindObjects, 0, SAVE_LIGHT, "", 0, 0, false)
    local here = actor:K2_GetActorLocation()
    local best
    for _, l in ipairs((ok and found) or {}) do
        pcall(function()
            if not l:IsValid() or l:GetFullName():find("Default__", 1, true) then return end
            local v = l:K2_GetActorLocation()
            local d = math.sqrt((v.X - here.X) ^ 2 + (v.Y - here.Y) ^ 2 + (v.Z - here.Z) ^ 2)
            if not best or d < best then best = d end
        end)
    end
    return best
end

local blockedEnds = {}      -- socket key -> true/false, decided once
local function blockedForGuest(key, sockKey)
    if isHost or sockKey == "-" then return false end
    if blockedEnds[sockKey] == nil then
        local ownerKey = sockKey:match("^(.*)#[^#]+$")
        local owner = ownerKey and resolve(ownerKey)
        if not owner then return false end
        local cls = className(owner)
        local block = false
        local dist
        if cls == "BP_Module_RoomOutlet_C" then
            dist = nearestSaveLight(owner)
            block = dist ~= nil and dist < SAVE_ROOM_RADIUS
        end
        blockedEnds[sockKey] = block
        log("kabel %s: ände i %s (%s%s)%s", key, sockKey, cls,
            dist and string.format(", sparrumslampa %.0f cm bort", dist) or "", block and " kopplas inte här" or "")
    end
    return blockedEnds[sockKey]
end

-- The guest's own cable there (loaded with the host's save) is removed only in
-- the guest's game; leaving an end loose would read as the guest unplugging
-- the host's cable.
local function dropForGuest(key)
    local cable = resolve(key)
    if not cable then return end
    local pc = cable:GetComponentByClass(StaticFindObject(PERSIST_CLASS))
    local id = pc and pc:IsValid() and pc.PersistentUniqueId
    if id and id ~= 0 then props.suppressGone(tostring(id)) end
    cable:K2_DestroyActor()
    log("kabel %s: går till sparrummet, borttagen här", key)
end

-- Both games load the same save, so the player character has the same save
-- id in both: a cable the peer plugs into their own body named our body, and
-- charging one player charged the other. That end is in the peer's body, so
-- here it is a loose end at the puppet.
local function swapBodies(sockKey)
    if sockKey == "@jag#" .. BODY_SOCKET then return "@du#" .. PUPPET_SOCKET end
    if sockKey == "@du#" .. PUPPET_SOCKET then return "@jag#" .. BODY_SOCKET end
    return sockKey
end

local function bodyEnd(sockKey)
    sockKey = swapBodies(sockKey)
    if sockKey == "-" or sockKey:sub(1, 1) == "@" then return sockKey end
    local ownerKey = sockKey:match("^(.*)#[^#]+$")
    -- Equipment the other player carries (a charging cable in their pistol:
    -- …BP_FirstPersonCharacter_New_C1-1-DA_Weapon_ElectricPistol) has the
    -- same name as ours here; plugged into ours, the copy stuck (2026-11-15).
    -- That end is in their hand, so it follows the puppet.
    if ownerKey and ownerKey:find("BP_FirstPersonCharacter", 1, true) then return "-" end
    local owner = ownerKey and resolve(ownerKey)
    local pawn = localPC().Pawn
    -- Only the character is the body: flying the gyro the pawn is the gyro, its
    -- mooring sockets read as our body and the host's hook lines never came
    -- (user 2026-12-01).
    if owner and pawn and pawn:IsValid() and owner:GetAddress() == pawn:GetAddress()
        and pawn:IsA(StaticFindObject("/Script/Engine.Character")) then return "-" end
    return sockKey
end

local dirWaiting = {}           -- key -> { msg, untilT }: direction for a cable not here yet

-- Written straight into DirectionA/B, the arrow and the pump animation
-- kept the old way; F sets them through the socket, the other end follows.
-- A loose end reports the plugged end's socket (see plugsOf).
local function setDir(c, key, a, b, da, db)
    local sa, sb = c:GetSocket(c.ConnectorMeshA), c:GetSocket(c.ConnectorMeshB)
    if a == "-" then sa = nil end
    if b == "-" then sb = nil end
    if sa and sa:IsValid() and (da ~= 0 or db == 0 or not (sb and sb:IsValid())) then pcall(function() sa:SetSocketDirectionType(da) end)
    elseif sb and sb:IsValid() then pcall(function() sb:SetSocketDirectionType(db) end) end
    if c.DirectionA ~= da or c.DirectionB ~= db then c.DirectionA, c.DirectionB = da, db end
    dirStates[key] = da .. "," .. db
end

local function handleDir(msg)
    local key, theirA, da, db = msg[3], swapBodies(msg[4]), tonumber(msg[5]), tonumber(msg[6])
    local c = resolve(key)
    if not (da and db) then return end
    if not (c and c:IsValid()) then
        -- The host's snapshot arrives before the guest's world has its cables,
        -- and before the world change that resets this module.
        dirWaiting[key] = dirWaiting[key] or { msg = msg, untilT = now() + 60 }
        return
    end
    dirWaiting[key] = nil
    local okP, a, b = pcall(plugsOf, c)
    if okP and onBody(a, b) then dirWaiting[key] = nil return end
    if okP and theirA ~= "-" and b == theirA and a ~= theirA then da, db = db, da end
    setDir(c, key, a, b, da, db)
    log("kabel %s: riktning %d,%d från den andra", key, da, db)
end

local deferred = {}          -- key -> cable message held until the world has loaded
-- key -> { msg, at }: the newest message for a cable whose copies hit the
-- limit. Plugged and unplugged four times in 8 s, the guest's last plug never
-- reached the host and the recycler ran only for the guest (2026-11-17).
local limited = {}
local missingSince = {}      -- key -> when a cable message first named a socket not here yet
local MISSING_WAIT = 6

local function handleCable(msg)
    local key, class = msg[3], msg[4]
    M.jump.kept[key] = nil
    -- The newest message for the cable: an older one still waiting put back an end pulled out since.
    local waited = deferred[key] ~= nil
    limited[key], deferred[key] = nil, nil
    local sockA, sockB = bodyEnd(msg[5]), bodyEnd(msg[6])
    local maxLen, len = tonumber(msg[7]), tonumber(msg[8])
    if tonumber(msg[13]) then consumedOf[key] = tonumber(msg[13]) end
    if msg[9] then
        local x, y, z = tonumber(msg[10]), tonumber(msg[11]), tonumber(msg[12])
        looseInfo[key] = { held = msg[9] == "1" or msg[9] == "2", back = msg[9] == "2",
            pos = x and y and z and { X = x, Y = y, Z = z } or nil }
        if not looseInfo[key].held and not looseInfo[key].pos then looseInfo[key].held = true end
    end
    -- Kept, not dropped: the other plugged the cable in again 2 s after taking it over,
    -- and it was never seen here (user 2026-12-22).
    if (givenAway[key] or 0) > now() then
        limited[key] = { msg = msg, at = givenAway[key], quiet = true }
        return
    end
    if blockedForGuest(key, sockA) or blockedForGuest(key, sockB) then dropForGuest(key) return end
    -- An end in something the other just built (a cable extender laid on land) comes a
    -- second before the build: the copy was made with one end, made again when the
    -- module came, and hit the copy limit (report 20261124-213026). Held a moment instead.
    for _, sk in ipairs({ sockA, sockB }) do
        if sk ~= "-" and sk:sub(1, 1) == "i" and not findSocket(sk) then
            if not missingSince[key] or now() - missingSince[key] > 30 then missingSince[key] = now() end
            if now() - missingSince[key] < MISSING_WAIT then
                limited[key] = { msg = msg, at = now() + 0.5, quiet = true }
                return
            end
        end
    end
    missingSince[key] = nil
    local cable = resolve(key)
    if cable then applyCable(cable, key, sockA, sockB, class, maxLen, len) return end
    if key:sub(1, 1) ~= "i" then log("kabel %s finns inte här", key) return end
    if sockA == "-" and sockB == "-" then return end
    -- Right after loading, the cable may be in a part of the world that has not
    -- streamed in yet; a copy now would sit next to the real one. When every
    -- socket it wants is here and free, it is not waiting to load: a mooring
    -- line laid in the first minute reached the other game only after it
    -- (2026-11-16).
    local ready = true
    for _, sk in ipairs({ sockA, sockB }) do
        if sk ~= "-" then
            local sock = findSocket(sk)
            local okC, used = pcall(function() return sock:IsSocketConnected() end)
            if not sock or not okC or used then ready = false end
        end
    end
    if (not baselineAt or now() - baselineAt < LOAD_GRACE) and not ready then
        if not waited then log("kabel %s: inte inladdad än, väntar", key) end
        deferred[key] = msg
        return
    end
    -- A copy needs a socket here to hang from; without one it floats loose.
    local anchored = (sockA ~= "-" and findSocket(sockA)) or (sockB ~= "-" and findSocket(sockB))
    if not anchored then
        log("kabel %s: inget av uttagen %s|%s finns här, ingen kopia", key, sockA, sockB)
        return
    end
    -- A copy already summoned and not yet found takes the newer state: two messages in
    -- one second made two copies, the second could not get the socket the first held,
    -- went into the next one, was taken for unplugged and remade until the limit left
    -- none (bench 2026-11-25, cables gone for the guest).
    for _, p in ipairs(pendingCables) do
        if p.key == key then
            p.class, p.sockA, p.sockB, p.maxLen, p.len = class, sockA, sockB, maxLen, len
            return
        end
    end
    log("kabel %s: längd max %s, kabel %s", key, tostring(maxLen), tostring(len))
    local waitUntil = spawnCopy(key, class, sockA, sockB, maxLen, len)
    if waitUntil then limited[key] = { msg = msg, at = waitUntil } end
end

-- Whether c is the copy p waits for: the very actor the host made, or for a summoned one
-- a cable of that class. Any new cable was taken, also one the player was just laying.
-- Lower case: the two games can write the same name differently.
function M.isWanted(p, c)
    if p.before[c:GetAddress()] then return false end
    if p.path then return pathOf(c) == p.path end
    return className(c):lower() == (p.class:match("%.([^%.]+)$") or p.class):lower()
end

local function adoptPending()
    if #pendingCables == 0 then return end
    local p = pendingCables[1]
    if now() - p.t < 0.5 then return end
    for _, c in ipairs(allCables()) do
        if M.isWanted(p, c) then
            table.remove(pendingCables, 1)
            for _, q in ipairs(pendingCables) do q.before[c:GetAddress()] = true end
            local pc = c:GetComponentByClass(StaticFindObject(PERSIST_CLASS))
            local id = pc and pc:IsValid() and pc.PersistentUniqueId
            if id and id ~= 0 then
                -- Never two of one cable: they read as plugged and unplugged by turns.
                local old = M.copyOf[p.key]
                if old and old.id ~= tostring(id) and copies[old.id] then
                    local o = StaticFindObject(old.path)
                    if o and o:IsValid() then
                        props.suppressGone(old.id)
                        o:K2_DestroyActor()
                        log("kabel %s: förra kopian fanns kvar, borttagen", p.key)
                    end
                end
                M.copyOf[p.key] = { id = tostring(id), path = pathOf(c) }
                props.alias(p.key:sub(2), tostring(id), pc)
                copies[tostring(id)] = true
            else
                M.unsaved[p.key] = pathOf(c)
            end
            log("kabel %s: skapad som %s (id %s)", p.key, pathOf(c), tostring(id))
            if goneEarly[p.key] and now() - goneEarly[p.key] < 30 then
                goneEarly[p.key] = nil
                if id and id ~= 0 then props.suppressGone(tostring(id)) end
                pcall(function() c:K2_DestroyActor() end)
                log("kabel %s: redan borta hos den andra, kopian borttagen", p.key)
                return
            end
            if cableStates then cableStates[p.key] = p.sockA .. "|" .. p.sockB end
            if pass and pass.states[p.key] then pass.states[p.key] = p.sockA .. "|" .. p.sockB end
            log("kabel %s: standardlängd max %s, kabel %s", p.key, lengthOf(c))
            applyCable(c, p.key, p.sockA, p.sockB, p.class, p.maxLen, p.len)
            if shapeLast[p.key] then M.wantShape(p.key, shapeLast[p.key]) end
            return
        end
    end
    if now() - p.t > 5 then
        table.remove(pendingCables, 1)
        log("kabel %s: summon gav ingen kabel", p.key)
    end
end

-- The host sends its whole cable and switch state when the guest says it is
-- ready, so whatever was done before the sync was armed is mirrored too.
local snapshotWanted = false

local function sendSnapshot()
    local cablesSent = 0
    for _, c in ipairs(allCables()) do
        local okK, key = pcall(keyOf, c)
        local okA, a, b = pcall(plugsOf, c)
        if okK and okA and key:sub(1, 1) == "i" then
            sendCable(key, c, a, b)
            sendDir(c, key, a, b)
            cablesSent = cablesSent + 1
        end
    end
    local okF, found = pcall(FindObjects, 0, "VoyageModuleGenericSwitchActor", "", 0, 0, false)
    local n = 0
    for _, sw in ipairs((okF and found) or {}) do
        local okS, key, on = pcall(function()
            if not sw:IsValid() or sw:GetFullName():find("Default__", 1, true) then return nil end
            return switchKey(sw), sw:IsOn()
        end)
        if okS and key then
            net.send("switch", key, on and 1 or 0)
            n = n + 1
        end
    end
    -- Machines too (user 2026-12-01: everything the host turned on before 2an
    -- joined should be on for 2an), in batches like the charges.
    local okM, mods = pcall(require("native").all, "VoyageModuleComponent", 0x30)
    local batch, machines = {}, 0
    for _, m in ipairs((okM and mods) or {}) do
        pcall(function()
            if not m:IsValid() then return end
            local a = m:GetOwner()
            if not (a and a:IsValid()) or m:GetFullName():find("Default__", 1, true) then return end
            local cls = a:GetClass():GetFName():ToString()
            if cls:find("Generic_Switch", 1, true) or cls:find("BP_Throttle", 1, true) or cls:find("BP_Steering", 1, true)
                or cls:find("FirstPersonCharacter", 1, true) or not MS.synced(a, m) then return end
            batch[#batch + 1] = keyOf(a) .. "=" .. m:GetDesiredModuleState()
            machines = machines + 1
            if #batch >= CHARGE_BATCH then net.send("mstates", table.concat(batch, ";")) batch = {} end
        end)
    end
    if #batch > 0 then net.send("mstates", table.concat(batch, ";")) end
    log("läge skickat: %d kablar, %d brytare, %d maskinlägen", cablesSent, n, machines)
end

-- Module interface ----------------------------------------------------------

function M.setPuppetSocket(fn) puppetSocketPath = fn end

-- They unplugged our cable through their copy while we hold ours (props.lua ignores
-- their removal): the copy here is now the real cable and sends its shape.
local function heldOver(actor)
    local pc = actor:GetComponentByClass(StaticFindObject(PERSIST_CLASS))
    local id = pc and pc:IsValid() and tostring(pc.PersistentUniqueId)
    if id and copies[id] then
        copies[id] = nil
        log("kabel %s: tagen över här, inte längre kopia", keyOf(actor))
    end
end

function M.init(netModule, logFn, localPCFn, nowFn, propsModule, consoleFn, hostRole, puppetFn)
    net, log, localPC, now, props = netModule, logFn, localPCFn, nowFn, propsModule
    puppetOf = puppetFn
    props.goneHook = props_goneHook
    props.heldGoneHook = heldOver
    -- The cable went before our copy of it existed (the guest unplugged its
    -- charging cable, the game reeled it in at once): the copy then hung at
    -- the puppet in the host's game (2026-11-16).
    props.missingGoneHook = function(id)
        limited["i" .. id] = nil
        local path = M.unsaved["i" .. id]
        local c = path and StaticFindObject(path)
        M.unsaved["i" .. id] = nil
        if c and c:IsValid() then
            follow["i" .. id] = nil
            pcall(props.suppressGoneOf, c)
            pcall(function() c:K2_DestroyActor() end)
            log("kabel i%s: borta hos den andra, kopian utan save-id borttagen", id)
            return
        end
        goneEarly["i" .. id] = now()
    end
    isHost = hostRole
    console = consoleFn
end

local worldSince
-- Time per part of the tick, logged every 5 s as "power-delar" when a part
-- reaches 5 ms (the whole module is only one entry in the diagnos line).
local partCost, partAt = {}, os.clock()
local function part(name, fn)
    local c0 = os.clock()
    local ok, err = pcall(fn)
    local ms = (os.clock() - c0) * 1000
    local e = partCost[name] or { sum = 0, max = 0, n = 0 }
    e.sum, e.n = e.sum + ms, e.n + 1
    if ms > e.max then e.max = ms end
    partCost[name] = e
    return ok, err
end
local function logParts()
    if os.clock() - partAt < 5 then return end
    partAt = os.clock()
    local out, slow = {}, false
    for name, e in pairs(partCost) do
        out[#out + 1] = string.format("%s %.1f/%.0f", name, e.sum / 5, e.max)
        if e.max >= 5 then slow = true end
    end
    partCost = {}
    if slow then log("power-delar (ms per s/max): %s", table.concat(out, ", ")) end
end
-- Cable shape. A laid cable is simulated by the engine's cable component with collision, so
-- it rests where it was dragged round corners. A copy started as a straight line between
-- its ends, through the walls, with the slack in loops (user 2026-11-25). Whoever has the
-- real cable sends its points (the engine's GetCableParticleLocations: CableParticles is
-- only filled when the game saves); the other game rebuilds its copy along them with
-- BuildFromSpline, which unplugs both ends, so they are plugged in again at once
-- (applyCable). Bench 2026-11-25.
local SHAPE_EVERY, SHAPE_MOVE, SHAPE_PER_TICK, SHAPE_AGAIN = 3, 20, 4, 30
local lastShapeRound, shapeQueue, shapeSent = -100, {}, {}   -- key -> { pts, at } last sent
local shapeWanted = {}       -- key -> { pts, t }: received, built once the copy is plugged in
local shapeBuilt = {}        -- key -> the points the copy was last built along
local shapeLogged = {}
local shapeErrLogged = false
local SPLINE = "/Script/Engine.SplineComponent"
local IDENTITY = { Translation = { X = 0, Y = 0, Z = 0 }, Rotation = { X = 0, Y = 0, Z = 0, W = 1 }, Scale3D = { X = 1, Y = 1, Z = 1 } }

-- The out parameter comes back as a table of FVectors under number keys.
local function pointsOf(c)
    local o = {}
    c.Cable:GetCableParticleLocations(o)
    local idx = {}
    for k in pairs(o) do if type(k) == "number" then idx[#idx + 1] = k end end
    table.sort(idx)
    local pts = {}
    for _, k in ipairs(idx) do
        local v = o[k]
        local okG, g = pcall(function() return v:get() end)
        if okG and g then v = g end
        pts[#pts + 1] = { X = v.X, Y = v.Y, Z = v.Z }
    end
    return pts
end

-- Whoever has the real cable sends (not a copy), and only copies are rebuilt. A cable
-- from the save is real in both games until one player moves an end; then the other
-- has a copy and the mover's shape reaches it (the host alone sending for save cables
-- left a guest's moved one straight through the wall, bench 2026-11-25).
local function sendsShape(isCopy) return not isCopy end

local function moved(a, b)
    if not b or #a ~= #b then return true end
    for i = 1, #a do
        if math.abs(a[i].X - b[i].X) + math.abs(a[i].Y - b[i].Y) + math.abs(a[i].Z - b[i].Z) > SHAPE_MOVE then return true end
    end
    return false
end

local function isCopyOf(c)
    local pc = c:GetComponentByClass(StaticFindObject(PERSIST_CLASS))
    return pc and pc:IsValid() and copies[tostring(pc.PersistentUniqueId)] or false
end

local FZ = { list = {}, MOVE = 8, checked = 0, followAt = -100 }   -- list: key -> { path, at = ends }, copies held still

-- A cable on a boat is sent in the boat's frame with the boat's key. In world
-- coordinates every shape on a moving boat counted as moved and was sent every 3 s,
-- and the copy was written where the sender's boat had been a moment before: up to
-- metres off on a boat under way, into the hull and walls (GitHub #4, cables
-- through the map; cable extenders hanging in loops, 2026-12-11).
FZ.KML = "/Script/Engine.Default__KismetMathLibrary"

function FZ.boatOf(c)
    local boat = require("boat")
    for _, conn in ipairs({ c.ConnectorMeshA, c.ConnectorMeshB }) do
        local s = c:GetSocket(conn)
        if s and s:IsValid() then
            local o = s:GetOwner()
            for _ = 1, 6 do
                if not (o and o:IsValid()) then break end
                if boat.isBoat(o) then return o end
                o = o:GetAttachParentActor()
            end
        end
    end
end

function FZ.toFrame(pts, b, inverse)
    local kml, t = StaticFindObject(FZ.KML), b:GetTransform()
    local out = {}
    for i, p in ipairs(pts) do
        local v = { X = p.X, Y = p.Y, Z = p.Z }
        local r = inverse and kml:InverseTransformLocation(t, v) or kml:TransformLocation(t, v)
        out[i] = { X = r.X, Y = r.Y, Z = r.Z }
    end
    return out
end

M.rest.boatOf, M.rest.toFrame, M.rest.pointsOf = FZ.boatOf, FZ.toFrame, pointsOf

function M.rest.receive(msg)
    local key = msg[3]
    local c = resolve(key)
    if not (c and c:IsValid()) or follow[key] or grabbing(c) then return end
    local a, b = plugsOf(c)
    if (a == "-") == (b == "-") or (msg[4] == "A") ~= (a == "-") then return end
    local pts = {}
    for x, y, z in (msg[5] or ""):gmatch("(%-?%d+),(%-?%d+),(%-?%d+)") do
        pts[#pts + 1] = { X = tonumber(x), Y = tonumber(y), Z = tonumber(z) }
    end
    if #pts < 2 then return end
    if msg[7] and msg[7] ~= "" then
        local hull = require("boat").find(msg[7])
        if not hull then return end
        pts = FZ.toFrame(pts, hull, false)
    end
    M.rest.due[key] = nil
    applyingCable[key] = now() + 3
    setLength(c, nil, tonumber(msg[6]))
    M.copyLen[key] = tonumber(msg[6])
    c[a == "-" and "SphereA" or "SphereB"]:K2_SetWorldLocation(a == "-" and pts[1] or pts[#pts], false, {}, true)
    FZ.write(key, c, pts, false)
end

local function sendShapes()
    if #shapeQueue == 0 then
        if now() - lastShapeRound < SHAPE_EVERY then return end
        lastShapeRound = now()
        for _, c in ipairs(allCables()) do shapeQueue[#shapeQueue + 1] = pathOf(c) end
    end
    for _ = 1, SHAPE_PER_TICK do
        local path = table.remove(shapeQueue)
        if not path then return end
        local okS, errS = pcall(function()
            local c = StaticFindObject(path)
            if not (c and c:IsValid()) or c.bMooringCable then return end
            local key = keyOf(c)
            if key:sub(1, 1) ~= "i" or not sendsShape(isCopyOf(c)) then return end
            local a, b = plugsOf(c)
            if a == "-" or b == "-" then return end
            local pts = pointsOf(c)
            if #pts < 2 then return end
            local b = FZ.boatOf(c)
            if b then
                pts = FZ.toFrame(pts, b, true)
                pts.boat = require("boat").keyOf(b)
            end
            local last = shapeSent[key]
            if last and not moved(pts, last.pts) and now() - last.at < SHAPE_AGAIN then return end
            if not last then log("kabel %s: form skickad, %d punkter%s", key, #pts, pts.boat and (" i båtens ram " .. pts.boat) or "") end
            shapeSent[key] = { pts = pts, at = now() }
            local parts = {}
            for i, p in ipairs(pts) do parts[i] = string.format("%.0f,%.0f,%.0f", p.X, p.Y, p.Z) end
            net.send("cshape", key, table.concat(parts, ";"), pts.boat or "")
        end)
        if not okS and not shapeErrLogged then
            shapeErrLogged = true
            log("kabelform-fel %s: %s", path, tostring(errS))
        end
    end
end

local function splineOf(c)
    local list = c:K2_GetComponentsByClass(StaticFindObject(SPLINE)) or {}
    local s = list[1]
    if s then
        local okG, g = pcall(function() return s:get() end)
        if okG and g then s = g end
        if s:IsValid() then return s end
    end
    return c:AddComponentByClass(StaticFindObject(SPLINE), true, IDENTITY, false)
end

-- Returns true when done (built, or nothing to do), false to try again later. Each copy
-- is built once: built again whenever the other's cable settled a little, a copy came
-- unplugged and was removed after its retries (bench 2026-11-25). A copy that does not
-- stay plugged in after the build is made again without a shape: straight beats gone.
local SHAPE_CHECK = 1.5
local shapeSkip = {}         -- key -> until time: copies made again after a failed build

-- The shape is written straight into the cable component's particles, as Not The Last
-- Caretaker does: the copy stays plugged in, where BuildFromSpline unplugged both ends
-- and a run of follow-up faults came of it (bench kabelpunkter.lua 2026-12-05). Off the
-- boat a written copy is frozen (bDisableSimulation, set before writing or the engine
-- moved the points once more) and thawed when an end moves, so it does not settle anew
-- and twitch; on the boat it keeps simulating, the hull moves under it.

-- Where the copy's ends are: the sockets they are plugged into. The end spheres of a
-- frozen copy stay put when the socket's module is carried off, so watching them never
-- thawed it, and its plugs hung in the air where the module had been (tomkocz420
-- 2026-12-11, a row of plugs at hand height over the extenders on the floor).
function FZ.endPoint(c, conn, sphere)
    local okS, s = pcall(function() return c:GetSocket(conn) end)
    if okS and s and s:IsValid() then return s:K2_GetComponentLocation() end
    return sphere:K2_GetComponentLocation()
end

function FZ.ends(c)
    local a, b = FZ.endPoint(c, c.ConnectorMeshA, c.SphereA), FZ.endPoint(c, c.ConnectorMeshB, c.SphereB)
    return { a.X, a.Y, a.Z, b.X, b.Y, b.Z }
end

-- Ends further apart than this from the other's shape: the modules do not stand the
-- same in the two games, and the copy is left to the engine rather than frozen.
FZ.FIT = 50

function FZ.onBoat(c)
    for _, conn in ipairs({ c.ConnectorMeshA, c.ConnectorMeshB }) do
        local s = c:GetSocket(conn)
        if s and s:IsValid() then
            local o = s:GetOwner()
            for _ = 1, 6 do
                if not (o and o:IsValid()) then break end
                if o:IsA(StaticFindObject("/Script/Voyage.VoyageBoatPawn")) or o:GetFullName():find("BP_Boat_", 1, true) then return true end
                o = o:GetAttachParentActor()
            end
        end
    end
    return false
end

function FZ.thaw(key)
    local f = FZ.list[key]
    FZ.list[key] = nil
    if not f then return end
    pcall(function()
        local c = StaticFindObject(f.path)
        if c and c:IsValid() then
            c.Cable.bDisableSimulation = false
            c.Cable:WakeUp()
        end
    end)
end

function FZ.thawMoved()
    if now() - FZ.checked < 0.5 then return end
    FZ.checked = now()
    for key, f in pairs(FZ.list) do
        local ok, still = pcall(function()
            local c = StaticFindObject(f.path)
            if not (c and c:IsValid()) or follow[key] or not c:IsConnected() then return false end
            local e = FZ.ends(c)
            for i = 1, 6 do if math.abs(e[i] - f.at[i]) > FZ.MOVE then return false end end
            return true
        end)
        if not (ok and still) then FZ.thaw(key) end
    end
end

-- The shape is bent so its ends sit on this copy's own ends: written as sent, a copy
-- whose modules stood elsewhere here got its plugs where the other's were.
function FZ.write(key, c, pts, freeze)
    local cc = c.Cable
    local ps = cc.Particles
    local n = #ps
    if n < 2 then return false end
    local e = FZ.ends(c)
    local a, b = { X = e[1], Y = e[2], Z = e[3] }, { X = e[4], Y = e[5], Z = e[6] }
    local function d2(p, q) return (p.X - q.X) ^ 2 + (p.Y - q.Y) ^ 2 + (p.Z - q.Z) ^ 2 end
    local rev = d2(pts[#pts], a) < d2(pts[1], a)
    local first, last = pts[rev and #pts or 1], pts[rev and 1 or #pts]
    local da = { X = a.X - first.X, Y = a.Y - first.Y, Z = a.Z - first.Z }
    local db = { X = b.X - last.X, Y = b.Y - last.Y, Z = b.Z - last.Z }
    local off = math.sqrt(math.max(d2(a, first), d2(b, last)))
    if off > FZ.FIT then
        freeze = false
        if not FZ.offLogged then
            FZ.offLogged = true
            log("kabel %s: ändarna %.0f cm från den andras form, kopian fryses inte", key, off)
        end
    end
    if freeze then
        cc.bDisableSimulation = true
    elseif FZ.list[key] then
        -- Frozen from an earlier shape: left frozen, the unfitting one stood still too.
        FZ.list[key] = nil
        cc.bDisableSimulation = false
    end
    for i = 1, n do
        local f = (i - 1) / (n - 1)
        local g = f
        if rev then f = 1 - f end
        local q = f * (#pts - 1) + 1
        local k = math.min(math.floor(q), #pts - 1)
        local u, p, r = q - k, pts[k], pts[k + 1]
        local x = p.X + (r.X - p.X) * u + da.X * (1 - g) + db.X * g
        local y = p.Y + (r.Y - p.Y) * u + da.Y * (1 - g) + db.Y * g
        local z = p.Z + (r.Z - p.Z) * u + da.Z * (1 - g) + db.Z * g
        local pos, old = ps[i].position, ps[i].OldPosition
        pos.X, pos.Y, pos.Z = x, y, z
        old.X, old.Y, old.Z = x, y, z
    end
    cc:WakeUp()
    if cc:IsVisible() then
        cc:SetVisibility(false, false)
        cc:SetVisibility(true, false)
    end
    if freeze then FZ.list[key] = { path = pathOf(c), at = FZ.ends(c) } end
    return true
end

-- A dock or a quest change moves the boat in one go, and every cable on it is
-- dragged that far within a frame: the particles whip for a moment while they
-- catch up (user 2026-12-07, all cables on the boat twitch when it jumps).
-- They are held still across the jump and let go once the hull has arrived.
-- One table, not three locals: power.lua's main block is at Lua's limit of 200.
local HOLD = { secs = 0.6, boat = {}, untilT = 0 }   -- boat: path -> true, we turned its simulation off

function M.boatJump()
    HOLD.untilT = now() + HOLD.secs
    for _, c in ipairs(allCables()) do
        pcall(function()
            if not c:IsValid() or c.bMooringCable then return end
            local okB, on = pcall(FZ.onBoat, c)
            local p = okB and on and pathOf(c)
            -- Only what we switch off ourselves is switched on again.
            if p and not c.Cable.bDisableSimulation then
                c.Cable.bDisableSimulation = true
                HOLD.boat[p] = true
            end
        end)
    end
end

function HOLD.release()
    if not next(HOLD.boat) or now() <= HOLD.untilT then return end
    for path in pairs(HOLD.boat) do
        pcall(function()
            local c = StaticFindObject(path)
            if c and c:IsValid() then c.Cable.bDisableSimulation = false c.Cable:WakeUp() end
        end)
    end
    HOLD.boat = {}
end

-- A copy still simulates on a boat this game only moves: a hop of the hull left cables
-- lying inside the deck, and a shape equal to the last one was never written again
-- (user 2026-12-22). The other sends its shape every SHAPE_AGAIN s; then it is looked at.
FZ.STRAYED = 40
FZ.rest, FZ.rewritten = {}, {}   -- key -> cm a copy hangs off by itself; key -> written again, not looked at since
function FZ.strayed(c, pts)
    local here = pointsOf(c)
    if pts.boat then
        local hull = require("boat").find(pts.boat)
        if not hull then return 0 end
        here = FZ.toFrame(here, hull, true)
    end
    local worst = 0
    for _, p in ipairs(here) do
        local near = math.huge
        for i = 1, #pts - 1 do
            local a, b = pts[i], pts[i + 1]
            local ux, uy, uz = b.X - a.X, b.Y - a.Y, b.Z - a.Z
            local vx, vy, vz = p.X - a.X, p.Y - a.Y, p.Z - a.Z
            local n = ux * ux + uy * uy + uz * uz
            local f = n > 0 and math.max(0, math.min(1, (vx * ux + vy * uy + vz * uz) / n)) or 0
            near = math.min(near, (vx - ux * f) ^ 2 + (vy - uy * f) ^ 2 + (vz - uz * f) ^ 2)
        end
        worst = math.max(worst, near)
    end
    return math.sqrt(worst)
end

local function applyShape(key, pts)
    local c = resolve(key)
    if not c then return false end
    if not isCopyOf(c) or (shapeSkip[key] or 0) > now() then return true end
    local a, b = plugsOf(c)
    if a == "-" or b == "-" then return false end
    -- A cable into a player's body hangs off a moving player: it keeps the game's own
    -- shape (built along the other's shape it never stayed plugged in, bench 2026-11-27).
    if a:sub(1, 1) == "@" or b:sub(1, 1) == "@" then return true end
    if follow[key] then return true end
    if type(shapeBuilt[key]) == "table" and not moved(pts, shapeBuilt[key]) then
        local off = FZ.strayed(c, pts)
        local again = FZ.rewritten[key]
        FZ.rewritten[key] = nil
        if off <= FZ.STRAYED or off <= (FZ.rest[key] or 0) + 20 then return true end
        -- Off again after being written: it hangs like that here, and was written
        -- every 30 s for nothing (bench 2026-12-22).
        if again then FZ.rest[key] = off return true end
        FZ.rewritten[key] = true
        log("kabel %s: låg %.0f cm fel mot den andras form, skrivs om", key, off)
    else
        FZ.rest[key], FZ.rewritten[key] = nil, nil
    end
    local asSent = pts
    if pts.boat then
        local hull = require("boat").find(pts.boat)
        if not hull then return false end
        pts = FZ.toFrame(pts, hull, false)
    end
    local okB, boat = pcall(FZ.onBoat, c)
    local okW, wrote = pcall(FZ.write, key, c, pts, not (okB and boat))
    if okW and wrote then
        shapeBuilt[key] = asSent
        if not shapeLogged[key] then
            shapeLogged[key] = true
            log("kabel %s: formen skriven (%d punkter, %s), nu %s", key, #pts, (okB and boat) and "på båten" or "fryst", stateOf(c))
        end
        return true
    end
    if not okW then log("kabel %s: punkterna gick inte att skriva (%s), bygger efter spline", key, tostring(wrote)) end
    local path = pathOf(c)
    if shapeBuilt[key] == path then return true end
    local spl = splineOf(c)
    if not (spl and spl:IsValid()) then return true end
    spl:ClearSplinePoints(false)
    for _, p in ipairs(pts) do spl:AddSplinePoint(p, 1, false) end
    spl:UpdateSpline()
    applyingCable[key] = now() + 3
    local cls = pathOf(c:GetClass())
    local maxLen, len = lengthOf(c)
    local da, db = tostring(c.DirectionA), tostring(c.DirectionB)
    -- BuildFromSpline lets go of the cable but leaves both sockets taken: plugsOf still
    -- showed both ends, applyCable did nothing, an end let go a moment later, and a new
    -- TryEstablishConnection plugged nothing into the taken sockets. 22 of 22 copies were
    -- remade straight, through walls (player report and bench formkoppling 2026-11-29).
    -- Freed first, the copy plugs in again and stays.
    for _, conn in ipairs({ c.ConnectorMeshA, c.ConnectorMeshB }) do
        local s = c:GetSocket(conn)
        if s and s:IsValid() then s:BreakConnection(nil) end
    end
    c:BuildFromSpline(spl)
    shapeBuilt[key] = path
    pcall(applyCable, c, key, a, b)
    -- Freeing the sockets set the direction to 0,0; read by the cable sweep it was sent
    -- and turned the other's cable round.
    if tonumber(da) and tonumber(db) then pcall(setDir, c, key, a, b, tonumber(da), tonumber(db)) end
    if not shapeLogged[key] then
        shapeLogged[key] = true
        log("kabel %s: byggd efter den andras form (%d punkter), nu %s", key, #pts, stateOf(c))
    end
    ExecuteInGameThreadWithDelay(math.floor(SHAPE_CHECK * 1000), function()
        pcall(function()
            local c2 = StaticFindObject(path)
            if not (c2 and c2:IsValid()) then return end
            local ca, cb = plugsOf(c2)
            if ca == a and cb == b and c2:IsConnected() then return end
            log("kabel %s: efter formen %s, ska vara %s|%s", key, stateOf(c2), a, b)
            local pc = c2:GetComponentByClass(StaticFindObject(PERSIST_CLASS))
            local id = pc and pc:IsValid() and pc.PersistentUniqueId
            if id and id ~= 0 then props.suppressGone(tostring(id)) end
            retries[key] = nil
            c2:K2_DestroyActor()
            shapeSkip[key] = now() + 60
            log("kabel %s: urkopplad efter formen, kopian görs om utan form", key)
            spawnCopy(key, cls, a, b, tonumber(maxLen), tonumber(len))
        end)
    end)
    return true
end

local SHAPE_WAIT = 30
local function applyWantedShapes()
    for key, w in pairs(shapeWanted) do
        local ok, done = pcall(applyShape, key, w.pts)
        if not ok and not shapeErrLogged then shapeErrLogged = true log("kabelform-fel %s: %s", key, tostring(done)) end
        if not ok or done or now() - w.t > SHAPE_WAIT then shapeWanted[key] = nil end
    end
end

function M.wantShape(key, pts)
    shapeBuilt[key] = nil
    FZ.thaw(key)
    shapeWanted[key] = { pts = pts, t = now() }
end

local function handleShape(msg)
    local key = msg[3]
    local pts = {}
    for x, y, z in (msg[4] or ""):gmatch("(%-?[%d%.]+),(%-?[%d%.]+),(%-?[%d%.]+)") do
        pts[#pts + 1] = { X = tonumber(x), Y = tonumber(y), Z = tonumber(z) }
    end
    if #pts < 2 then return end
    if msg[5] and msg[5] ~= "" then pts.boat = msg[5] end
    shapeLast[key] = pts
    shapeWanted[key] = { pts = pts, t = now() }
end

-- Cable flow shown on both sides. A machine works only in the game where the
-- material went in, so only there did the generator burn petrol and its cables
-- show flow (user 2026-12-01). Each game sends the cables where its game has
-- flow once a second (cflow); the other sets the same flow every frame for a
-- while, as peerpower does for the body cable. Cables shown for the peer are
-- not sent back.
-- A cable not found here is left alone for a while: looking it up again every
-- second scanned every saved object and the guest lagged 300 ms (2026-12-01).
local FLOW = { SECONDS = 1, HOLD = 1.6, MIN = 0.02, last = -100, forced = {}, hooked = false, miss = {} }

-- The mounted cables of Update 8 (VoyageMountedCable, no ModulesConnectCable) have no
-- FlowStrength: the game writes flow and moving phase into the custom data of their tube.
-- Never sent before 2026-12-24, so they had no colour in the game where nothing ran.
-- The game writes its own flow back last in every frame, so the other's is shown on a
-- second tube of ours in the same place, and the real one is hidden meanwhile.
FLOW.STRENGTH, FLOW.PHASE = 4, 5     -- custom data index, from 0
function FLOW.mounted(c)
    local d = c.BakedTube.CustomPrimitiveDataInternal.Data
    if #d <= FLOW.PHASE then return 0, 0 end
    return d[FLOW.STRENGTH + 1], d[FLOW.PHASE + 1]
end

function FLOW.hideMounted(f)
    pcall(function()
        local c = StaticFindObject(f.path)
        if not (c and c:IsValid()) then return end
        c.BakedTube:SetVisibility(true, false)
        local k = f.tube and StaticFindObject(f.tube)
        if k and k:IsValid() then k:K2_DestroyComponent(c) end
    end)
    f.tube = nil
end

function FLOW.makeMounted(c, f)
    local t = c.BakedTube
    local k = c:AddComponentByClass(t:GetClass(), false, t:GetRelativeTransform(), false)
    if not (k and k:IsValid()) then return end
    f.tube, f.mesh = pathOf(k), t.StaticMesh:GetAddress()
    k:SetStaticMesh(t.StaticMesh)
    k:SetMaterial(0, t:GetMaterial(0))
    k:SetCollisionEnabled(0)
    local d = t.CustomPrimitiveDataInternal.Data
    for i = 1, FLOW.STRENGTH do k:SetCustomPrimitiveDataFloat(i - 1, d[i]) end
    t:SetVisibility(false, false)
end

function FLOW.showMounted(f, t)
    local k = f.tube and StaticFindObject(f.tube)
    if not (k and k:IsValid()) then return end
    f.phase = f.phase + (f.s < 0 and -1 or 1) * math.min(t - (f.at or t), 0.1)
    f.at = t
    if f.shown ~= f.s then f.shown = f.s k:SetCustomPrimitiveDataFloat(FLOW.STRENGTH, f.s) end
    k:SetCustomPrimitiveDataFloat(FLOW.PHASE, f.phase)
end

function FLOW.frame()
    local t = now()
    for key, f in pairs(FLOW.forced) do
        if t > f.untilT then
            FLOW.forced[key] = nil
            if f.mounted then FLOW.hideMounted(f) end
        else
            local c = StaticFindObject(f.path)
            if c and c:IsValid() and f.mounted then
                pcall(FLOW.showMounted, f, t)
            elseif c and c:IsValid() then
                c.FlowStrength = f.s
                c.FlowDirection = f.d
            else
                FLOW.forced[key] = nil
            end
        end
    end
end

function FLOW.send()
    if not FLOW.hooked then
        FLOW.hooked = true
        pcall(function() require("boat").addFrame(function() pcall(FLOW.frame) end) end)
    end
    if now() - FLOW.last < FLOW.SECONDS then return end
    FLOW.last = now()
    local parts, centres = {}, {}
    local pawn, puppet = localPC().Pawn, puppetOf()
    if pawn and pawn:IsValid() then centres[#centres + 1] = pawn:K2_GetActorLocation() end
    if puppet and puppet:IsValid() then centres[#centres + 1] = puppet:K2_GetActorLocation() end
    local function add(c, st, d, l)
        pcall(function()
            if not st or math.abs(st) < FLOW.MIN then return end
            local near = false
            for _, p in ipairs(centres) do
                if (p.X - l.X) ^ 2 + (p.Y - l.Y) ^ 2 + (p.Z - l.Z) ^ 2 < MS.RADIUS ^ 2 then near = true break end
            end
            if not near then return end
            local key = keyOf(c)
            if FLOW.forced[key] then return end
            -- FlowDirection is not always a whole number; %d threw on it (player log 2026-12-05).
            parts[#parts + 1] = string.format("%s=%.2f=%d", key, st, math.floor((tonumber(d) or 0) + 0.5))
        end)
    end
    for _, c in ipairs(allCables()) do
        pcall(function() add(c, c.FlowStrength, c.FlowDirection, c.SphereA:K2_GetComponentLocation()) end)
    end
    local okM, mounted = pcall(require("native").all, "VoyageMountedCable", 0x30)
    for _, c in ipairs(okM and mounted or {}) do
        pcall(function() if c:IsValid() then add(c, (FLOW.mounted(c)), 0, c:K2_GetActorLocation()) end end)
    end
    if #parts > 0 then net.send("cflow", table.concat(parts, ";")) end
end

function FLOW.receive(msg)
    local t = now()
    for key, st, d in (msg[3] or ""):gmatch("([^;=]+)=([%d%.%-]+)=([%d%-]+)") do
        pcall(function()
            local f = FLOW.forced[key]
            if not f then
                -- A new cable's flow comes before its copy: tried again as soon as the copy is paired.
                if FLOW.miss[key] and t - FLOW.miss[key] < MISS_SECONDS and not props.hasAlias(key:sub(2)) then return end
                local c = resolve(key)
                if not (c and c:IsValid()) then FLOW.miss[key] = t return end
                FLOW.miss[key] = nil
                f = { path = pathOf(c), mounted = c:IsA(StaticFindObject("/Script/Voyage.VoyageMountedCable")) }
                if not f.mounted then FLOW.forced[key] = f end
            end
            if f.mounted then
                local c = StaticFindObject(f.path)
                if not (c and c:IsValid()) then FLOW.forced[key] = nil return end
                local own, phase = FLOW.mounted(c)
                -- Flow of its own here, or not built all the way: the game's tube is shown.
                if math.abs(own) >= FLOW.MIN or not c:IsComplete() then
                    if f.tube then FLOW.hideMounted(f) end
                    FLOW.forced[key] = nil
                    return
                end
                -- Laid anew it has another mesh.
                if f.tube and f.mesh ~= c.BakedTube.StaticMesh:GetAddress() then FLOW.hideMounted(f) end
                if not f.tube then
                    f.phase, f.shown = phase, nil
                    FLOW.makeMounted(c, f)
                end
                FLOW.forced[key] = f
            end
            f.s, f.d, f.untilT = tonumber(st), tonumber(d), t + FLOW.HOLD
        end)
    end
end

-- The copy's loose end follows the other player's hand every frame (from boat.lua's
-- frame hook); moved only on the module's turn it jerked behind the puppet
-- (player report 2026-12-02 "cable not fluid"). The tick keeps it going until the
-- frame hook runs.
function FZ.followEnds()
    for key, f in pairs(follow) do
        local okF = pcall(function()
            local c = StaticFindObject(f.path)
            local puppet = puppetOf()
            if not (c and c:IsValid()) then follow[key] = nil return end
            if not (puppet and puppet:IsValid()) then return end
            -- The plugged end in the vehicle this player flies: the end pinned to
            -- the puppet's hand every frame held the gyro down (2026-12-01).
            local pawn = localPC().Pawn
            local other = f.side == "SphereA" and c.ConnectorMeshB or c.ConnectorMeshA
            local okS, sock = pcall(function() return c:GetSocket(other) end)
            if okS and sock and sock:IsValid() and pawn and pawn:IsValid() and sock:GetOwner():GetAddress() == pawn:GetAddress() then return end
            -- The other player's hand on the puppet (their weapon's socket when
            -- they hold one); a point above the puppet sat nowhere near it.
            local okG, gear = pcall(require, "gear")
            local hand
            if f.back then
                hand = anim.mesh(puppet):GetSocketLocation(FName("PowerSocket"))
            else
                hand = okG and gear.weaponSocketPoint(puppet)
            end
            if not hand then
                hand = puppet:K2_GetActorLocation()
                hand.Z = hand.Z + 100
            end
            c[f.side]:K2_SetWorldLocation(hand, false, {}, true)
        end)
        if not okF then follow[key] = nil end
    end
end
-- Twice a second was too seldom for a line into a creature: the driving guest's boat
-- drew it tight in between, was tugged and leaned 17-25 degrees (user, bench 2026-12-22).
M.COPY_SLACK = 400
function M.slackIntoCopies()
    for path in pairs(mooringCopies) do
        local c = StaticFindObject(path)
        if c and c:IsValid() and M.intoCopy(c) then
            local a, b = c.SphereA:K2_GetComponentLocation(), c.SphereB:K2_GetComponentLocation()
            c.Cable.CableLength = math.sqrt((a.X - b.X) ^ 2 + (a.Y - b.Y) ^ 2 + (a.Z - b.Z) ^ 2) + M.COPY_SLACK
        end
    end
end

function M.frame()
    if next(mooringCopies) then pcall(M.slackIntoCopies) end
    FZ.followAt = now()
    FZ.followEnds()
end

function M.tick()
    worldSince = worldSince or now()
    if now() - worldSince < 0 then return end
    tryHookSwitch()
    sendReady()
    pcall(require("levelmade").pump, now())
    HOLD.release()
    hookSocketAct()
    for key, w in pairs(dirWaiting) do
        if now() > w.untilT then dirWaiting[key] = nil log("kabel %s: riktning, kabeln kom aldrig", key)
        else pcall(handleDir, w.msg) end
    end
    local okR, errR = part("omförsök", runRetries)
    if not okR then log("kabel-omförsök fel: %s", tostring(errR)) end
    if snapshotWanted then
        snapshotWanted = false
        local okSn, errSn = pcall(sendSnapshot)
        if not okSn then log("läges-fel: %s", tostring(errSn)) end
    end
    if now() - M.pendingSwAt >= 10 then
        M.pendingSwAt = now()
        for key, p in pairs(M.pendingSw) do
            p.tries = p.tries + 1
            pcall(handleSwitch, { "switch", "", key, p.on and "1" or "0" })
            if not M.pendingSw[key] then
                log("brytare %s: väntande läge satt", key)
            elseif p.tries >= 60 then
                M.pendingSw[key] = nil
                log("brytare %s: väntande läge ges upp efter 10 min", key)
            end
        end
    end
    local q = switchQueue
    switchQueue = {}
    for _, sw in ipairs(q) do
        local okS, errS = pcall(processSwitch, sw)
        if not okS then log("brytar-fel: %s", tostring(errS)) end
    end
    if now() - worldSince < 3 then return end
    local due = {}
    for key, l in pairs(limited) do
        if now() >= l.at then due[#due + 1] = { key = key, msg = l.msg, quiet = l.quiet } end
    end
    for _, d in ipairs(due) do
        limited[d.key] = nil
        if not d.quiet then log("kabel %s: väntan slut, senaste läget används", d.key) end
        local okL, errL = pcall(handleCable, d.msg)
        if not okL then log("kabel-fel: %s", tostring(errL)) end
    end
    if baselineAt and now() - baselineAt >= LOAD_GRACE and next(deferred) then
        local held = deferred
        deferred = {}
        for _, msg in pairs(held) do
            local okD, errD = pcall(handleCable, msg)
            if not okD then log("kabel-fel: %s", tostring(errD)) end
        end
    end
    if now() - FZ.followAt > 0.2 then FZ.followEnds() end
    local okM, errM = part("förtöjningskopior", keepMooringCopies)
    if not okM then log("kabel-fel: %s", tostring(errM)) end
    local okA, errA = part("adoptera", adoptPending)
    if not okA then log("kabel-fel: %s", tostring(errA)) end
    local ok, err = part("kabelsvep", pollCables)
    if not ok then log("kabel-fel: %s", tostring(err)) end
    -- Shapes and charges are only for the other player: alone, the host spent
    -- 15-20 ms a second on them (bench log 2026-11-26).
    local puppet = puppetOf()
    local together = puppet and puppet:IsValid()
    local okF, errF = part("form", function() if together then sendShapes() end applyWantedShapes() FZ.thawMoved() end)
    if not okF then log("kabelform-fel: %s", tostring(errF)) end
    if together then
        local okFl, errFl = part("kabelflöde", FLOW.send)
        if not okFl then log("kabelflödes-fel: %s", tostring(errFl)) end
        local okMs, errMs = part("maskinlägen", function() listModuleStates() pollModuleStates() end)
        if not okMs then log("maskinläges-fel: %s", tostring(errMs)) end
        local okH, errH = part("för hand", M.HAND.tick)
        if not okH then log("fylld för hand, fel: %s", tostring(errH)) end
    end
    if isHost and together then
        local okC, errC = part("laddning", sendCharges)
        if not okC then log("el-fel: %s", tostring(errC)) end
    end
    logParts()
end

M.findSocket, M.stateOf, M.keyOf, M.resolve = findSocket, stateOf, keyOf, resolve
M.resolveKey = resolve
M.keyOf = keyOf
M.jump.plug = function(c, key, a, b) applyCable(c, key, a, b) end
-- "<key>#<socket name>", as cables name sockets (placed.lua).
function M.socketKeyOf(sock)
    local owner = sock:GetOwner()
    if not (owner and owner:IsValid()) then return nil end
    return keyOf(owner) .. "#" .. sock:GetFName():ToString()
end

-- For the boat's jolt log: cables with an end within radius cm of loc, how many are
-- copies, loose, unplugged or made again without a shape in the last minute.
function M.cablesNear(loc, radius)
    local n, copy, loose, off, straight = 0, 0, 0, 0, 0
    local r2 = radius * radius
    for _, c in ipairs(allCables()) do
        pcall(function()
            local near = false
            for _, s in ipairs({ c.SphereA, c.SphereB }) do
                local l = s:K2_GetComponentLocation()
                if (l.X - loc.X) ^ 2 + (l.Y - loc.Y) ^ 2 + (l.Z - loc.Z) ^ 2 < r2 then near = true end
            end
            if not near then return end
            n = n + 1
            if isCopyOf(c) then copy = copy + 1 end
            local a, b = plugsOf(c)
            if a == "-" or b == "-" then loose = loose + 1 end
            if not c:IsConnected() then off = off + 1 end
            if (shapeSkip[keyOf(c)] or 0) > now() then straight = straight + 1 end
        end)
    end
    return string.format("kablar %d (kopior %d, lös ände %d, ej kopplade %d, raka utan form %d)", n, copy, loose, off, straight)
end

function M.handle(msg)
    if msg[1] == "switch" then handleSwitch(msg) return true end
    if msg[1] == "cflow" then pcall(FLOW.receive, msg) return true end
    if msg[1] == "mstates" then
        local changed = 0
        for key, st in (msg[3] or ""):gmatch("([^;=]+)=([%d%-]+)") do
            pcall(function()
                local a = resolve(key)
                local m = a and a:GetComponentByClass(StaticFindObject(MODULE_CLASS))
                if not (m and m:IsValid() and MS.synced(a, m)) then return end
                MS.seen[key] = tonumber(st)
                local cur = m:GetDesiredModuleState()
                if cur ~= tonumber(st) and not MS.ownChoice(a, cur, tonumber(st)) then
                    m:SetDesiredModuleState(tonumber(st))
                    changed = changed + 1
                end
            end)
        end
        if changed > 0 then log("maskinlägen från värden: %d ändrade", changed) end
        return true
    end
    if msg[1] == "mstate" then
        local ok, err = pcall(handleModuleState, msg)
        if not ok then log("maskinläges-fel: %s", tostring(err)) end
        return true
    end
    if msg[1] == "cable" then handleCable(msg) return true end
    if msg[1] == "sockact" then handleSocketAct(msg) return true end
    if msg[1] == "cdir" then handleDir(msg) return true end
    if msg[1] == "cshape" then pcall(handleShape, msg) return true end
    if msg[1] == "cend" then
        local ok, err = pcall(M.rest.receive, msg)
        if not ok then log("kabel %s: lösa ändens läge: %s", tostring(msg[3]), tostring(err)) end
        return true
    end
    if msg[1] == "give" then receiveGive(msg) return true end
    if msg[1] == "charge" then
        if not isHost then receiveCharges(msg) end
        return true
    end
    if msg[1] == "chargeback" then
        if isHost then receiveChargeBack(msg) end
        return true
    end
    if msg[1] == "ready" then
        if isHost then snapshotWanted = true log("gästen redo") pcall(function() require("lamp").peerJoined() end) pcall(function() require("fornet").ready() end) pcall(function() require("props").sendDeck() end) end
        return true
    end
    return false
end

-- A new world in the same game run: the first cable scan must be a fresh
-- baseline, or every cable of the new world looked changed and was sent.
function M.reset()
    quietSwitch, switchQueue, copies, applyingCable, pendingCables = {}, {}, {}, {}, {}
    M.pendingSw = {}
    cableStates, lastPoll, baselineAt, settling = nil, 0, nil, {}
    mooringCopies, mooringPlugged, emptiedAt, returned, lastMooringCheck = {}, {}, {}, {}, 0
    follow, givenAway, lastCharge, chargeSent, typesOf, agreed = {}, {}, -100, {}, {}, {}
    M.HAND.at, M.HAND.done, M.HAND.tryAt, M.HAND.left = {}, {}, -100, nil
    FZ.list, M.copyLen, M.copyOf, FZ.rest, FZ.rewritten, M.rest.due = {}, {}, {}, {}, {}, {}
    M.giving = {}
    goneEarly, consumedOf, looseInfo, retries, dirStates, chargeMiss = {}, {}, {}, {}, {}, {}
    spawnLog, skippedMooring, blockedEnds, deferred, limited, missingSince = {}, {}, {}, {}, {}, {}
    lastShapeRound, shapeQueue, shapeSent, shapeWanted, shapeLast, shapeLogged, shapeBuilt, shapeSkip = -100, {}, {}, {}, {}, {}, {}, {}
    snapshotWanted, worldSince, readySent = false, nil, false
    pass, chargeSlice = nil, nil
    HOLD.boat, HOLD.untilT = {}, 0
    resetModuleStates()
    for _, f in pairs(FLOW.forced) do if f.mounted then FLOW.hideMounted(f) end end
    FLOW.forced, FLOW.last, FLOW.miss = {}, -100, {}
    require("levelmade").reset()
    M.seenKeys = {}
    M.lost = {}
    M.jump.at, M.jump.untilT, M.jump.kept = nil, 0, {}
end

return M
