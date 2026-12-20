-- The world's list of portal addresses, the same for everyone.
-- The game keeps it in VoyagePortalSubsystem.PortalStates, a map of address
-- ("30.8.5.94") -> FVoyagePortalPersistentState: locked, favourite, how well
-- the address is known (Confidence, KnownOctets, Source), probed/answered and
-- a name the player gave it. Read in the running game 2026-12-19: 13
-- addresses (12 portals of the level and one more), 6 of them locked, none
-- learned or named yet. Who changes it: the world's own logic unlocks a
-- destination (LogicAction_Portal: SetLocationLocked; behind it stands, among
-- others, a continuity token set on its pedestal), a trace or a dial learns
-- an address, the player marks favourites and names them at a console - each
-- in the game where it happens, and nothing carried it to the others: a
-- destination one player had unlocked stayed locked for the next.
--
--   pta|<entry>            one address changed in the sender's game
--   ptask                  a guest that is in the world asks the host
--   ptas|<entry>;<entry>   the host's whole list ("-" for none)
--   <entry>: address,locked,favourite,confidence,octets,source,probed,answered,name as hex
--   ptd|<portal's address>|<destination>   a portal was given a destination
--
-- The destination entered at a portal's console: each game's portal kept its
-- own, one player dialled and confirmed and the next stood before an empty
-- line (user 2026-12-19, 01:23, the Lazarus portal 10.15.1.10). A portal is
-- named by its own address, the same in every game for the portals of the
-- level; the destination is an address, set through the game's own call
-- (VoyagePortalComponent:SetPortalDestination with { Address = ... }, not
-- opening; tried in the running game 2026-12-19 with the destination the
-- portal had). Only while the portal here is inactive: an open one is not
-- redirected. A destination taken away is not shared (the console's edit is
-- its own until confirmed).
--
--   pto|<portal's address>|<destination>   a portal was activated (dialling, then open)
--   ptc|<portal's address>                 it was cancelled, closed or ran out
--   ptx|<portal's address>                 its open time was extended
--
-- A portal one player activated opened in that game alone: the host stood
-- before the open portal and the others saw a dark arch (user 2026-12-19,
-- 01:48; in the host's log: activate, 10 s of dialling, opening, active after
-- 20 s). Each game opens its own portal through the game's own call, the same
-- SetPortalDestination with bOpen: its own dialling, its own requirements and
-- its own cost, as when a player of that game had pressed activate. Not
-- OpenPortalImmediate, which asks for none of that. The far end is opened by
-- each game itself and is not sent. What a game was told it does not tell
-- back (gates[..].open). Each game's portal runs out by its own clock; the
-- word that it closed in another game closes it here a moment early at most.
--
-- What is taken from another game:
--   - unlocked, never locked: a game whose logic runs late or anew would lock
--     a destination behind a player who is already through (as codelocks.lua);
--   - favourite and name as they are there (a player's own marks);
--   - knowledge only upwards: the higher confidence and the more octets, an
--     address probed or answered there is so here.
-- Set through the game's own calls (SetDestinationLocked and -Favorite tried
-- in the running game 2026-12-19 with the values an address had; the map of
-- 13 is read in 0.02 ms). Not shared: the times an address was first and
-- last seen, each player's last visited list, and whether a portal is open.
local M = {}

local CFG = {
    CLASS = "VoyagePortalSubsystem",
    -- Heard through the DLL where the game tells its portals of a change
    -- (bound to the subsystem's delegates); the map is read then.
    HEAR = {
        "/Script/Voyage.VoyagePortalComponent:HandleDestinationLockChanged",
        "/Script/Voyage.VoyagePortalComponent:HandleDestinationNameChanged",
        "/Game/Blueprints/Portals/BP_Portal_Console.BP_Portal_Console_C:OnPortalDestinationChanged",
        "/Game/Blueprints/Portals/BP_Portal_Console.BP_Portal_Console_C:OnPortalStateChanged",
        "/Game/Blueprints/Portals/BP_Portal_Console.BP_Portal_Console_C:OnPortalExtended",
    },
    PORTAL = "VoyagePortalComponent",
    SCREEN = "VoyagePortalConsoleWidget",
    INACTIVE = 1,       -- EVoyagePortalState: a portal that is neither dialling nor open
    HANDSHAKE = 2, OPENING = 3, ACTIVE = 4,
    DEST_EVERY = 10,    -- s between two reads of the portals without that event
    LOOK_EVERY = 3,     -- s between two reads without that event (favourites and knowledge have none)
    HOOK_EVERY = 10,
    ASK_EVERY = 5,
    MAX_ADDR = 64,
    MAX_NAME = 96,      -- bytes of a name on the wire: the game's own limit is MaxCustomNameLength characters
    SEP = ";",
}
M.CFG = CFG

local log = require("log")
local net, lobby
local known             -- address -> entry as last read or set here; nil: not read in this world
local off = false
local soon, lookAt = false, -100
local hookDone, hookTry = false, -100
local asked, askAt = false, -100
local failed = {}       -- setter -> true: it threw once, said once
local hooked = {}       -- function path -> true: heard through the DLL (for the game run, not the world)
local dests             -- portal's address -> its destination ("" for none); nil: not read in this world
local destAt = -100
local gates             -- portal's address -> { state, left, open }; open: activated here or told so

local function valid(o) return o ~= nil and o:IsValid() end
local function native() return package.loaded.native or require("native") end

local function subsystem()
    local s = native().first(CFG.CLASS)
    return valid(s) and s or nil
end

local function okAddr(a) return type(a) == "string" and a ~= "" and #a <= CFG.MAX_ADDR and not a:find("[|;,%c]") end

local function hex(s) return (s:gsub(".", function(c) return string.format("%02x", c:byte()) end)) end
local function unhex(h)
    if #h % 2 ~= 0 or h:find("%X") then return nil end
    return (h:gsub("%x%x", function(b) return string.char(tonumber(b, 16)) end))
end

local function num(v) return math.type(v) == "integer" and v or 0 end

local function read(s)
    local all = {}
    s.PortalStates:ForEach(function(k, v)
        local st = v:get()
        all[k:get():ToString()] = {
            locked = st.bLocked == true, fav = st.bFavorite == true,
            conf = num(st.Confidence), octets = num(st.KnownOctets), source = num(st.Source),
            probed = st.bProbed == true, answered = st.bAnswered == true,
            name = st.CustomName:ToString() or "",
        }
    end)
    return all
end

local function bit(b) return b and "1" or "0" end

local function wire(addr, e)
    return table.concat({ addr, bit(e.locked), bit(e.fav), e.conf, e.octets, e.source, bit(e.probed), bit(e.answered), hex(e.name) }, ",")
end

local function parse(text)
    local f = {}
    for part in (text .. ","):gmatch("([^,]*),") do f[#f + 1] = part end
    if #f ~= 9 or not okAddr(f[1]) then return nil end
    local name = unhex(f[9])
    local conf, octets, source = math.tointeger(tonumber(f[4])), math.tointeger(tonumber(f[5])), math.tointeger(tonumber(f[6]))
    if not (name and #name <= CFG.MAX_NAME and conf and octets and source) then return nil end
    if conf < 0 or conf > 255 or source < 0 or source > 255 or octets < 0 or octets > 64 then return nil end
    return f[1], { locked = f[2] == "1", fav = f[3] == "1", conf = conf, octets = octets, source = source,
        probed = f[7] == "1", answered = f[8] == "1", name = name }
end

local NONE = { locked = false, fav = false, conf = 0, octets = 0, source = 0, probed = false, answered = false, name = "" }

-- What of `cur` another game does not have when it has `old`: the things
-- that are taken from a game (see the head).
local function news(old, cur)
    return (old.locked and not cur.locked) or old.fav ~= cur.fav or old.name ~= cur.name
        or cur.conf > old.conf or cur.octets > old.octets
        or (cur.probed and not old.probed) or (cur.answered and not old.answered)
end

local function fail(what, err)
    off = true
    log.error("portals: %s failed, the address list is not shared in this world any more (%s)", what, tostring(err))
end

-- The map as it is now against what is known: what is new is sent.
local function look(s)
    local ok, all = pcall(read, s)
    if not ok then return fail("reading the addresses", all) end
    if known == nil then known = all return end
    for addr, cur in pairs(all) do
        local old = known[addr] or NONE
        known[addr] = cur
        if okAddr(addr) and #cur.name <= CFG.MAX_NAME and news(old, cur) then
            log("portal address %s changed here (%s), sent", addr, wire(addr, cur))
            net.send("pta", wire(addr, cur))
        end
    end
end

local function set(what, fn)
    local ok, err = pcall(fn)
    if not ok and not failed[what] then
        failed[what] = true
        log.error("portals: %s failed: %s", what, tostring(err))
    end
    return ok
end

-- Another game's entry taken here. The number of things set.
local function take(s, addr, e)
    local cur = known[addr] or NONE
    local n = 0
    if cur.locked and not e.locked then
        if set("SetDestinationLocked", function() s:SetDestinationLocked(addr, false) end) then n = n + 1 end
    end
    if cur.fav ~= e.fav then
        if set("SetDestinationFavorite", function() s:SetDestinationFavorite(addr, e.fav) end) then n = n + 1 end
    end
    if cur.name ~= e.name then
        if set("SetDestinationCustomName", function() s:SetDestinationCustomName(addr, FText(e.name)) end) then n = n + 1 end
    end
    if e.conf > cur.conf or e.octets > cur.octets then
        local conf, octets = math.max(e.conf, cur.conf), math.max(e.octets, cur.octets)
        if set("NoteAddressLearned", function() s:NoteAddressLearned(addr, conf, e.source, octets) end) then n = n + 1 end
    end
    if (e.probed and not cur.probed) or (e.answered and not cur.answered) then
        local answered = e.answered or cur.answered
        if set("NoteAddressProbed", function() s:NoteAddressProbed(addr, answered) end) then n = n + 1 end
    end
    return n
end

-- The portals here by their own address.
local function portals()
    local out = {}
    for _, c in ipairs(native().all(CFG.PORTAL, 0x30)) do
        if valid(c) then
            local a = c:GetPortalAddress():ToString()
            if okAddr(a) and not out[a] then out[a] = c end
        end
    end
    return out
end

local function destOf(c)
    return c:HasDestinationAddress() == true and c:GetDestinationAddress():ToString() or ""
end

local function busy(state) return state == CFG.HANDSHAKE or state == CFG.OPENING or state == CFG.ACTIVE end

local function gateOf(c)
    local state = c:GetPortalState()
    return { state = state, left = state == CFG.ACTIVE and c:GetRemainingTime() or 0, open = false }
end

local function readDests()
    local all, st = {}, {}
    for a, c in pairs(portals()) do all[a], st[a] = destOf(c), gateOf(c) end
    return all, st
end

-- Each portal's state against what is known: activated, closed or extended
-- here is sent.
local function lookGates(all, st)
    if gates == nil then
        for _, g in pairs(st) do g.open = busy(g.state) end
        gates = st
        return
    end
    for a, g in pairs(st) do
        local was = gates[a]
        gates[a] = g
        if not was then
            g.open = busy(g.state)
        else
            -- Each step of a portal as this game takes it, with the time: a
            -- guest said the big portal stood open at once, without the
            -- activation sequence the activating player saw (user 2026-12-19,
            -- 03:10), and no log told which states its game went through.
            if g.state ~= was.state then log("portal %s: state %s -> %s here", a, tostring(was.state), tostring(g.state)) end
            g.open = was.open
            local far = gates[all[a]]
            if busy(g.state) and not g.open then
                g.open = true
                -- The far end of a portal that is open already: each game's own.
                if okAddr(all[a]) and not (far and far.open) then
                    log("portal %s was activated here for %s, sent", a, all[a])
                    net.send("pto", a, all[a])
                end
            elseif not busy(g.state) and g.open then
                g.open = false
                log("portal %s closed here, sent", a)
                net.send("ptc", a)
            -- The time left only falls by itself: more than at the last read is an extension.
            elseif g.state == CFG.ACTIVE and was.state == CFG.ACTIVE and g.left > was.left then
                log("portal %s was extended here (%.0f s left), sent", a, g.left)
                net.send("ptx", a)
            end
        end
    end
end

-- Each portal's destination as it is now against what is known: one given
-- here is sent.
local function lookDests()
    local ok, all, st = pcall(readDests)
    if not ok then return fail("reading the portals", all) end
    lookGates(all, st)
    if dests == nil then dests = all return end
    for a, d in pairs(all) do
        local old = dests[a]
        dests[a] = d
        -- On a portal that is dialling or open the game sets it itself (the
        -- far end is given the way back): that goes with the activation.
        if old ~= nil and d ~= old and okAddr(d) and st[a].state == CFG.INACTIVE then
            log("portal %s was given the destination %s here, sent", a, d)
            net.send("ptd", a, d)
        end
    end
end

-- The portal's console screen here left in its address edit shows the digits
-- typed here, not the destination: a guest pressed "destination" again and
-- walked off, the host then gave the portal another one, the guest's portal
-- had it and its screen went on showing "10.__.__.__, address incomplete"
-- (user 2026-12-19, 01:44, the guests' logs). The edit is ended, as the
-- game's own cancel does, so the screen shows what the portal has.
local function endEdit(addr)
    for _, w in ipairs(native().all(CFG.SCREEN, 0x30)) do
        if valid(w) and w:GetLocalAddress():ToString() == addr and w:IsEditingAddress() == true then
            w:CancelAddressEdit()
            log("portal %s: the address edit left open at its console here is ended", addr)
        end
    end
end

-- Another game's portal was given a destination: this game's portal too.
local function takeDest(addr, dest, from)
    local ok, err = pcall(function()
        local c = portals()[addr]
        if not c then
            log.debug("portals: no portal %s here for player %s's destination %s", addr, tostring(from), dest)
            return
        end
        if destOf(c) == dest then return end
        local state = c:GetPortalState()
        if state ~= CFG.INACTIVE then
            log("portal %s: player %s gave it the destination %s, but it is busy here (state %s): left", addr, tostring(from), dest, tostring(state))
            return
        end
        c:SetPortalDestination({ Address = dest }, false)
        local now = destOf(c)
        if dests then dests[addr] = now end
        log("portal %s: destination %s from player %s, here now %s", addr, dest, tostring(from), now ~= "" and now or "none")
        local okE, errE = pcall(endEdit, addr)
        if not okE and not failed.edit then
            failed.edit = true
            log.error("portals: ending the address edit failed: %s", tostring(errE))
        end
    end)
    if not ok and not failed.dest then
        failed.dest = true
        log.error("portals: SetPortalDestination failed: %s", tostring(err))
    end
end

-- Another game's portal was activated, closed or extended: this game's too.
local function takeGate(kind, addr, dest, from)
    local ok, err = pcall(function()
        local c = portals()[addr]
        if not c then
            log.debug("portals: no portal %s here for player %s's %s", addr, tostring(from), kind)
            return
        end
        gates = gates or {}
        local g = gateOf(c)
        g.open = gates[addr] and gates[addr].open or false
        gates[addr] = g
        if kind == "pto" then
            if busy(g.state) then g.open = true return end
            if g.state ~= CFG.INACTIVE then
                log("portal %s: player %s activated it, but it is in state %s here: left", addr, tostring(from), tostring(g.state))
                return
            end
            g.open = true
            c:SetPortalDestination({ Address = dest }, true)
            if dests then dests[addr] = destOf(c) end
            local state, pending = c:GetPortalState(), c:GetPendingPortalState()
            if not busy(state) and not busy(pending) then
                g.open = false
                log("portal %s: player %s activated it for %s, but this game did not open it (state %s, its requirements met: %s)",
                    addr, tostring(from), dest, tostring(state), tostring(c:CheckOpenRequirements()))
                return
            end
            g.state = state
            log("portal %s: activated for %s by player %s, here now state %s", addr, dest, tostring(from), tostring(state))
            pcall(endEdit, addr)
        elseif kind == "ptc" then
            g.open = false
            if g.state == CFG.ACTIVE then c:ClosePortal()
            elseif busy(g.state) then c:CancelPortal()
            else return end
            log("portal %s: closed by player %s, here too (it was in state %s)", addr, tostring(from), tostring(g.state))
            g.state = c:GetPortalState()
        elseif g.state == CFG.ACTIVE then
            c:ExtendPortal()
            local left = c:GetRemainingTime()
            log("portal %s: extended by player %s, here from %.0f to %.0f s left", addr, tostring(from), g.left, left)
            g.left = left
        end
    end)
    if not ok and not failed[kind] then
        failed[kind] = true
        log.error("portals: taking %s failed: %s", kind, tostring(err))
    end
end

local function hook(t)
    if hookDone or t - hookTry < CFG.HOOK_EVERY then return end
    hookTry = t
    local n = native()
    if not n.hooks() then hookDone = true return end
    local all = true
    for _, path in ipairs(CFG.HEAR) do
        local f = StaticFindObject(path)
        if not hooked[path] then
            if valid(f) and n.onCall(path, function() soon = true end) then hooked[path] = true else all = false end
        end
    end
    if all then
        hookDone = true
        log.debug("portals: a change of a lock or a name is heard through the DLL")
    end
end

function M.tick(t)
    if off then return end
    local role = lobby.role()
    if role ~= "host" and role ~= "guest" then return end
    hook(t)
    local ask = role == "guest" and known and not asked and t - askAt >= CFG.ASK_EVERY
    if not soon and t - lookAt < CFG.LOOK_EVERY and not ask then return end
    local s = subsystem()
    if not s then return end
    if soon or t - lookAt >= CFG.LOOK_EVERY then
        local heard = soon
        soon, lookAt = false, t
        look(s)
        if off then return end
        if heard or t - destAt >= CFG.DEST_EVERY then
            destAt = t
            lookDests()
            if off then return end
        end
    end
    if ask and known then
        askAt = t
        net.sendHost("ptask")
    end
end

function M.handle(msg)
    local kind = msg[1]
    local gate = kind == "pto" or kind == "ptc" or kind == "ptx"
    if kind ~= "pta" and kind ~= "ptask" and kind ~= "ptas" and kind ~= "ptd" and not gate then return false end
    if off then return true end
    if gate then
        if okAddr(msg[3]) and (kind ~= "pto" or okAddr(msg[4])) then takeGate(kind, msg[3], msg[4], msg.from) end
        return true
    end
    if kind == "ptd" then
        if okAddr(msg[3]) and okAddr(msg[4]) then takeDest(msg[3], msg[4], msg.from) end
        return true
    end
    local s = subsystem()
    if not (s and known) then return true end
    if kind == "ptask" then
        if lobby.role() ~= "host" or not msg.from then return true end
        look(s)
        if off then return true end
        local list = {}
        for addr, e in pairs(known) do
            if okAddr(addr) and #e.name <= CFG.MAX_NAME then list[#list + 1] = wire(addr, e) end
        end
        table.sort(list)
        net.sendTo(msg.from, "ptas", #list > 0 and table.concat(list, CFG.SEP) or "-")
        log("portals: %d addresses sent to player %s, who asked", #list, tostring(msg.from))
        lookDests()
        if off then return true end
        for a, d in pairs(dests or {}) do
            if okAddr(d) then net.sendTo(msg.from, "ptd", a, d) end
        end
        return true
    end
    local texts = {}
    if kind == "ptas" then
        if lobby.role() ~= "guest" or msg.from ~= 1 or type(msg[3]) ~= "string" then return true end
        asked = true
        if msg[3] ~= "-" then
            for text in msg[3]:gmatch("[^" .. CFG.SEP .. "]+") do texts[#texts + 1] = text end
        end
    elseif type(msg[3]) == "string" then
        texts[1] = msg[3]
    end
    -- What this game has that the sender's word does not know of goes out
    -- with the next look; what is taken here is read back first, so that it
    -- does not go out as a change of this game.
    look(s)
    if off then return true end
    local taken = 0
    for _, text in ipairs(texts) do
        local addr, e = parse(text)
        if addr then
            local n = take(s, addr, e)
            taken = taken + n
            if kind == "pta" then
                log("portal address %s changed at player %s (%s): %d set here", addr, tostring(msg.from or "?"), text, n)
            end
        end
    end
    if taken > 0 then
        local ok, all = pcall(read, s)
        if not ok then fail("reading the addresses", all) return true end
        known = all
    end
    if kind == "ptas" then log("portals: the host's %d addresses taken, %d things set here", #texts, taken) end
    return true
end

function M.init(netModule, lobbyModule, logFn)
    net, lobby, log = netModule, lobbyModule, log.of(logFn)
end

function M.reset()
    known, off, soon, lookAt = nil, false, false, -100
    hookDone, hookTry, asked, askAt = false, -100, false, -100
    dests, destAt, gates = nil, -100, nil
    failed = {}
end

return M
