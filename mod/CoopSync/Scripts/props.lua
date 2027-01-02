-- Carried objects: whatever the local player's PhysicsGrabComponent holds is
-- sent 20 times a second, and for a few seconds after release so the landing
-- matches. Objects are matched by their save id (VoyagePersistentActorComponent
-- .PersistentUniqueId), because the actors themselves get runtime names that
-- differ between the two games. The receiver places the object every frame
-- with physics off, eased between updates and relative to the boat it is on.
local M = {}

local native = require("native")

-- Dead objects answer false without a line in the report log (see alive.lua).
local alive = require("alive")

local GRAB_CLASS = "/Script/Voyage.PhysicsGrabComponent"
local PERSIST_CLASS = "/Script/Voyage.VoyagePersistentActorComponent"
local MISC = "/Script/Voyage.Default__VoyageMiscBlueprintFunctionLibrary"
local KML = "/Script/Engine.Default__KismetMathLibrary"
local REMOTE_TIMEOUT = 1.5

-- The class objects are looked up once, not by name each time: grabbed() and
-- stowed() run several times a tick, and every StaticFindObject searches all
-- objects in the game. An invalid one (world change) is looked up again.
local classCache = {}
local function cls(path)
    if not path then return nil end
    local c = classCache[path]
    if c and c:IsValid() then return c end
    c = StaticFindObject(path)
    classCache[path] = c
    return c
end

local net, log, localPC, now
local held, heldId = nil, nil
-- Objects kept from one tick to the next are holds (native.hold): the game frees a
-- thing in between and IsValid still says true on what lies there afterwards; GetOwner
-- on it ended in an access violation past every pcall (report 20261225-144000-4477).
local heldHold = nil
local kept, keptBox = native.heldFields("comp", "owner"), native.heldFields("actor", "root")
local hiddenOnBack = {}   -- wired id -> true: the other player carries it on the back
local HELD_INTERVAL = 1 / 30
local lastHeldSent = -100
local weldSent = false
local remote = {}   -- id -> { comp, lastUpdate, from, to, span, boatKey }
local boxQuiet = {}  -- box root address -> until time: placed by a message, not moved here
local current, place, loosen
-- Crates the guest lets go of are settled by the host. On the guest's boat,
-- which the mod moves every frame, they bounced around, knocked other crates
-- loose and never welded. So the guest freezes its crate and follows the
-- host's copy, which falls on the host's steady boat and is welded there.
local FREEZE_GRACE = 2
local LIFT_ON_RELEASE = 40
local WATCH_SECONDS = 15
local REST_MOVE, REST_TICKS = 3, 10
local WELD_IGNORE = { 6, 22 }
local WELDED_TYPE, LOOSE_TYPE = 22, 5
M.isHost = false
M.seaJunk = {}      -- host: own ids of loose things ocean.lua sent that the other player has not touched
M.sentDrops = {}    -- own ids drops.lua sent, so ocean.lua does not send them again
M.claimedPaths = {} -- actor paths drops.lua made as copies of the peer's drops
local missing = {}
-- Poses, rest and weld for a drop whose copy is not made here yet: the owner's
-- grinder output landed and rested before the copy existed, which then hung at
-- the outlet (2026-11-19). Replayed when drops.lua links the copy (M.claimed).
local early = {}    -- id -> { t, pose, rest, weld }
local EARLY_SECONDS = 30
local function noteEarly(id, field, value)
    local e = early[id]
    if not e or now() - e.t > EARLY_SECONDS then e = { t = now() } early[id] = e end
    e[field] = value
end

-- Persistent components are looked up on demand. NotifyOnNewObject is not used
-- here: thousands of them are created on the streaming thread, and entering Lua
-- from there while the game thread runs the mod crashes UE4SS.
local persistComps, byId, lastScan = {}, native.heldMap(), -100
local indexed = {}          -- component address -> its raw id once in byId
local indexedAs = {}        -- component address -> the id it is in byId under

local function scanPersistent()
    if now() - lastScan < 2 then return false end
    lastScan = now()
    -- 0x30: no class defaults or templates (see boxes.scan), a third fewer.
    local ok, found = pcall(native.all, "VoyagePersistentActorComponent", 0x30)
    if not ok or not found then
        ok, found = pcall(FindAllOf, "VoyagePersistentActorComponent")
    end
    persistComps = (ok and found) or {}
    log("sökte föremål: %d hittade", #persistComps)
    return true
end

-- Only the save id is shared; runtime ids differ between the two games.
-- Actors placed in the level (_UAID_ in the name) go by their path, the same
-- in both games: three quay solar panels shared one save id (2026-11-16), and
-- cables and repairs went to the wrong one.
local function idOf(pc)
    if not pc then return nil end
    local id = pc.PersistentUniqueId
    if not id or id == 0 then return nil end
    -- A merged-away actor keeps no owner: GetOwner() came back empty and the match
    -- threw into the log (0.2.44). The save id is still the answer.
    local okP, path = pcall(function()
        local owner = pc:GetOwner()
        if not alive.of(owner) then return nil end
        return owner:GetFullName():match("%S+%s+(%S+)")
    end)
    if okP and path and path:find("_UAID_", 1, true) then return path end
    return tostring(id)
end

local UTILS = "/Script/Voyage.Default__VoyageInventoryUtils"
local function itemName(actor)
    if not alive.of(actor) then return nil end
    local ok, it = pcall(function() return actor.CurrentVisualizeItem end)
    if not (ok and it and it:IsValid()) then
        ok, it = pcall(function() return StaticFindObject(UTILS):FindItemForActor(actor) end)
    end
    if ok and it and it:IsValid() then return it:GetFName():ToString() end
end

-- Loose items the game creates when an area loads for the first time get their
-- save ids in creation order, which differs between the two games: the same scrap
-- at the same spot had another id there, and its id named a book 76 m away (bench
-- 2026-12-15, DepotA; Gearpuller: looted rooms stayed full for the other). A bare id
-- goes with its class, item and place, and the receiver checks it (resolveIdent).
local function identOf(actor)
    local item = itemName(actor)
    if not item then return nil end
    local l = actor:K2_GetActorLocation()
    return string.format("@%s@%s|%.0f|%.0f|%.0f", actor:GetClass():GetFName():ToString(), item, l.X, l.Y, l.Z)
end
local identLeft = {}   -- wired id -> { fp, n }: the first poses of a carry carry the ident
M.zeroIds, M.zeroN = {}, 0  -- owner address -> the mod's id for a thing without a save id
-- Owner addresses of things carried under such an id, here or by the other
-- player: the game gives one a save id when it is moved, and ocean.lua then
-- took it for new loot and sent it, a second one at the guest (bench 2026-12-17).
M.zeroPaired = {}
local function isZero(id) return id == "0" or (id or ""):match("^z[hg]%d+$") ~= nil end
local identNone = {}   -- peer ids whose item is not here: our thing with that id is another one
local removedZero = {}  -- addresses of items without a save id removed on the peer's word
-- A module or extender without a save id is the game's see-through preview of one being
-- placed. Its end went out as a removal when the player turned it away or was slow to
-- place it; it waited at the host, and took the guest's real extender 45 cm off the
-- second it was built, so the guest's cables had nothing to sit in (report 0a19).
local function isPreview(id, className)
    return id == "0" and className ~= nil and (className:find("^BP_Cable_Extender") or className:find("^BP_Module_")) ~= nil
end

local DOOR_CLASS = "/Game/Blueprints/Modules/Utility/Door/BP_DoorBase.BP_DoorBase_C"

-- Both games start from the same save, so they hand out the same new save
-- ids: the guest's copy of one host drop got the id of another host drop, and
-- the scan below let it answer for that one (2026-11-15). Paired ids win.
local aliased = native.heldMap()   -- peer id -> our component
local pairedLocal = {}      -- our ids that are copies of a peer object

-- Things made during the session carry their maker on the wire: "h<id>" was
-- made by the host, "g<id>" by the guest. Both games hand out the same new
-- ids in step, so a bare new id named one thing here and another there: the
-- host's rubber and the guest's cloth shared one, and poses moved the wrong
-- copy (2026-11-19); a flamethrower the guest dropped vanished when the host
-- picked it up (2026-11-20). Ids from the save stay bare, the same in both.
local ownNew = {}           -- our ids made here this session
local function myTag() return M.isHost and "h" or "g" end

-- A component found earlier may have been freed with its streamed-out cell and its
-- address taken by another object, which is valid and answered for the old id: a
-- gone message for scrap at Lazarus Complex removed two floodlights at the quay in
-- the guest's game, which crashed a second later (bench 2026-12-12). A hit counts only
-- while it still carries the id.
local function stillIs(pc, id)
    if not (pc and pc:IsValid()) then return false end
    if id:find("_UAID_", 1, true) then
        local ok, pid = pcall(idOf, pc)
        return ok and pid == id
    end
    local ok, raw = pcall(function() return tostring(pc.PersistentUniqueId) end)
    return ok and raw == id
end

local function findLocal(id)
    local hit = byId[id]
    if stillIs(hit, id) then return hit end
    byId[id] = nil
    -- Each component is indexed once it has its id, and only after a fresh
    -- scan: going through all of them on every miss took up to 28 ms, and a
    -- charge message with many unknown modules 19 ms (2026-11-17).
    for _, pc in ipairs(scanPersistent() and persistComps or {}) do
        -- Keyed by address and raw id together: a freed address is reused.
        local okA, addr, raw = pcall(function() return pc:IsValid() and pc:GetAddress(), pc.PersistentUniqueId end)
        -- Loaded again at the same address the thing is a new object: the old hold is dead.
        if okA and addr and raw and raw ~= 0 and (indexed[addr] ~= raw or not byId[indexedAs[addr]]) then
            local okId, pid = pcall(idOf, pc)
            if okId and pid then byId[pid] = pc indexed[addr], indexedAs[addr] = raw, pid end
        end
    end
    hit = byId[id]
    if stillIs(hit, id) then return hit end
    return nil
end

-- Levels of a portable module (barrel, battery): each game counts its resources
-- itself, and a half-full diesel barrel carried by one came out full or empty at
-- the other (user 2026-11-18). The one who let it go sends what it held, the
-- other sets its copy exactly. Resource types 0..31 with a capacity.
local MODULE_CLASS = "/Script/Voyage.VoyageModuleComponent"
local function levelsOf(actor)
    -- The game hands back null components too (a merged-away actor keeps one), and
    -- IsValid itself threw into the log on those (0.2.44).
    if not alive.of(actor) then return nil end
    local m = actor:GetComponentByClass(StaticFindObject(MODULE_CLASS))
    if not alive.of(m) then return nil end
    local out = {}
    for t = 0, 31 do
        local okM, max = pcall(function() return m:GetMaxResourceAmount(t) end)
        if okM and max and max > 0 then
            out[#out + 1] = string.format("%d=%.2f", t, m:GetTotalResourcesAmountForType(t))
        end
    end
    if #out > 0 then return table.concat(out, ",") end
end

local function sendLevels(comp, wiredId)
    local okL, lv = pcall(function() return levelsOf(comp:GetOwner()) end)
    if okL and lv then net.send("lvl", wiredId, lv) end
end

local function findById(id)
    -- Save ids are mostly large negative numbers.
    local tag, rest = id:match("^([hg])(%-?%d+)$")
    if tag then
        -- Made here, taken over by the other player and given back as a copy: it keeps our
        -- id on the wire. Not found, a charging cable was copied a second time beside the
        -- first and plugged itself in again each second (user 2026-12-22). Our removed
        -- original answers IsValid for over 40 s; only its owner is gone (dodkomp.lua).
        if tag == myTag() then
            for _, pc in ipairs({ aliased[id] or false, findLocal(rest) or false }) do
                local owner = pc and pc:IsValid() and pc:GetOwner()
                if owner and owner:IsValid() then return pc end
            end
            return nil
        end
        local paired = aliased[id]
        if paired and paired:IsValid() then return paired end
        return nil
    end
    local paired = aliased[id]
    if paired and paired:IsValid() then return paired end
    if identNone[id] then return nil end
    -- Our copy of some other peer object that happens to carry this id. Checked
    -- before the index too: there the peer's pose for its own new item moved our
    -- unrelated copy, and the two games removed each other's items (2026-11-19).
    if pairedLocal[id] then return nil end
    -- Nor something we made this session: the peer names those "h"/"g". A bare
    -- id here is something the peer's game made unmarked; its removal took
    -- the guest's own fresh iron with the same id (2026-11-20).
    if ownNew[id] then return nil end
    return findLocal(id)
end

-- Objects that disappear for real (picked up into the inventory, demolished)
-- end play with reason Destroyed; streaming out uses other reasons. The other
-- game removes the same object. Ids removed on request are not echoed back.
local END_DESTROYED = 0
-- Creatures and things placed in the level (_UAID_ in the name: nests, cameras)
-- are shot from far away; a camera 63 m off and a nest 40 m off were thrown
-- away as unloads and stayed alive at the other player (bench 2026-12-10).
-- Streaming out does not end play with Destroyed, so this reach can be long.
M.FIXED_FAR = 20000
local removedByPeer = {}
M.ZERO_REACH = 500
M.ZERO_BURST = 2

-- Items dropped by one player get a different save id in each game; toPeer
-- translates our id to theirs when sending, byId maps theirs to our component.
local toPeer = {}
local function wire(id)
    if toPeer[id] then return toPeer[id] end
    if ownNew[id] then return myTag() .. id end
    return id
end

M.wire = wire
-- Something made here this session (a drop, a module, a cable, ocean loot).
function M.markOwn(id) if id then ownNew[tostring(id)] = true end end
-- Our copy of something the peer made.
function M.isCopy(id) return toPeer[id] ~= nil end
function M.suppressGone(localId) removedByPeer[localId] = true end
-- Our copy without a save id, removed here because the peer's original went: its
-- "gone 0" was matched at the peer to another cable 7 m off, which was removed
-- (player log 2026-12-20).
function M.suppressGoneOf(actor)
    local pc = actor:GetComponentByClass(StaticFindObject(PERSIST_CLASS))
    local id = pc and pc:IsValid() and idOf(pc)
    if id then removedByPeer[id] = true else removedZero[actor:GetAddress()] = true end
end
-- Local clean-ups (the guest emptying its copy of the host's inventory) are
-- not removals the peer should mirror.
local muteUntil = 0
local goneQueue = {}
local zeroHold = {}
local reloadWait = {}
-- Junk taken apart with the dismantle tool spawns in each game with its own save id:
-- the gone message found nothing and the other player could take it apart again for
-- the same materials (Zanek31 2026-12-07, 136 and 274 misses in one evening). Its
-- class and place go along, and the nearest one of that class within PLACE_RADIUS goes.
-- Untested whether both games place it at the same spot: a miss logs the nearest distance.
local BY_PLACE = { BP_Actor_Recycler_C = true }
M.BY_PLACE = BY_PLACE
-- Tight: a wider radius took a neighbouring piece of the same class on the bench.
local PLACE_RADIUS = 50
function M.muteGone(seconds) muteUntil = os.time() + seconds end
M.findById = function(id) return findById(id) end

-- drops.lua: an own drop just sent. The index is refreshed only every 2 s, and the
-- other game's poses for it came first: "saknas här", and the grinder's output hung
-- at the outlet in this game (2026-11-19).
function M.registerOwn(id, pc)
    ownNew[id] = true
    byId[id] = pc
    local ok, addr, raw = pcall(function() return pc:GetAddress(), pc.PersistentUniqueId end)
    if ok then indexed[addr], indexedAs[addr] = raw, id end
end

function M.alias(peerId, localId, pc)
    toPeer[localId] = peerId
    aliased[peerId] = pc
    if localId ~= peerId then pairedLocal[localId] = true end
end

function M.hasAlias(peerId) return aliased[peerId] ~= nil end

-- The peer's thing peerId is ours pc, which the level made without a save id (ocean.lua).
function M.pairZero(peerId, pc)
    local id = idOf(pc)
    if id then M.alias(peerId, id, pc) else aliased[peerId] = pc end
    M.zeroPaired[pc:GetOwner():GetAddress()] = true
end

-- The player character and what hangs on it (equipment, weapons, named after
-- the character) carry the same save id in both games, since both load one
-- save. The host leaving its world sent its character as gone, and the guest
-- removed its own (2026-11-21). Equipment is synced by gear.lua, never here.
-- Matched by name only: a crate stowed on the back hangs on the character too
-- and still counts when it goes.
local PLAYER_CLASS = "BP_FirstPersonCharacter_New_C"
local function onPlayerBody(actor)
    if not actor then return false end
    local ok, res = pcall(function() return actor:GetFName():ToString():find(PLAYER_CLASS, 1, true) ~= nil end)
    return ok and res
end

-- A destroyed actor is still listed, answers IsValid and even denies that it is being
-- destroyed until the game collects it (bench 2026-12-28, spokbord.lua). The game renames
-- it to 32 hex digits. Address -> old name and time, since a new actor can get the address.
M.ended = {}
local ENDED_KEEP, endedSwept = 600, 0
function M.noteEnded(actor)
    M.ended[actor:GetAddress()] = { name = actor:GetFName():ToString(), t = now() }
    if now() - endedSwept < 60 then return end
    endedSwept = now()
    for addr, e in pairs(M.ended) do
        if now() - e.t > ENDED_KEEP then M.ended[addr] = nil end
    end
end
function M.hasEnded(actor)
    local e = M.ended[actor:GetAddress()]
    if not e then return false end
    local name = actor:GetFName():ToString()
    return name == e.name or (#name == 32 and name:find("^%x+$") ~= nil)
end

local function onEndPlay(ctx, reason)
    local okR, r = pcall(function() return reason:get() end)
    if not okR or r ~= END_DESTROYED then return end
    pcall(function() M.noteEnded(ctx:get()) end)
    if os.time() < muteUntil then return end
    local actor = ctx:get()
    if onPlayerBody(actor) then return end
    local pc = actor:GetComponentByClass(StaticFindObject(PERSIST_CLASS))
    if not (pc and pc:IsValid()) then return end
    local okV, notMine = pcall(function()
        return actor:IsA(StaticFindObject("/Script/Voyage.VoyageVehiclePawn")) and not require("vehicles").ownsActor(actor)
    end)
    if okV and notMine then
        log("fordon borta här men inte kört härifrån, skickas inte: %s", actor:GetFullName())
        return
    end
    local id = idOf(pc)
    -- Items the game spawned without a save id (0: a tower's loot, bench 2026-12-15,
    -- about half of 150 there in both games) go as "0" with their ident only.
    if not id then
        local addr = actor:GetAddress()
        if removedZero[addr] then removedZero[addr] = nil return end
        id = "0"
    end
    -- The wire name is taken before the id is freed below: the other game knows
    -- this object by it ("h"/"g" for something made this session).
    local wireId = wire(id)
    -- Our object with this id is gone, so the id belongs to the save again: both
    -- games hand out the same new save ids, and this tag kept the id ours for
    -- the rest of the session. A save object sharing the id stayed unreachable
    -- (the guest's barrel was not found at the host after the host's scraps with
    -- the same id went, and a throw of it did nothing, 2026-12-07).
    if ownNew[id] then ownNew[id] = nil end
    if byId[id] then
        if not alive.of(byId[id]) then byId[id] = nil end
    end
    if removedByPeer[id] then removedByPeer[id] = nil return end
    -- Two safety nets from Not The Last Caretaker: an actor destroyed more than
    -- 30 m from this player is the world unloading it, not a removal; and a tick
    -- with more than 25 removals is a mass unload, sent as nothing (flushGone).
    local far, dist2 = false, nil
    pcall(function()
        local pawn = localPC().Pawn
        local a, b = pawn:K2_GetActorLocation(), actor:K2_GetActorLocation()
        local dx, dy, dz = a.X - b.X, a.Y - b.Y, a.Z - b.Z
        dist2 = dx * dx + dy * dy + dz * dz
        local cls = actor:GetClass():GetFName():ToString()
        -- Sea mines are shot from far off too; one shot at 40 m stayed at the other player (bench 2026-12-17).
        local placed = cls:find("^BP_NPC_") or cls:find("^BP_SeaMine") or actor:GetFName():ToString():find("_UAID_", 1, true)
        local limit = placed and M.FIXED_FAR or 3000
        far = dx * dx + dy * dy + dz * dz > limit * limit
    end)
    -- The host's sea junk nobody touched: the game takes it away for good about 175 s
    -- after it came. Counted as unloading, 174 pieces stayed at the guest in 75 min
    -- (report 20261226-121410-e242). Sent if the game marks it as gone for good (flushGone).
    local junk = far and M.seaJunk[id]
    M.seaJunk[id] = nil
    if junk then
        goneQueue[#goneQueue + 1] = { id = id, wireId = wireId, name = actor:GetFullName(), addr = actor:GetAddress(), far = true }
        return
    end
    if far then
        log("borta långt bort, räknas som urladdning: %s (id %s)", actor:GetFullName(), id)
        return
    end
    local g = { id = id, wireId = wireId, name = actor:GetFullName(), addr = actor:GetAddress() }
    local zero = id == "0"
    local cls = actor:GetClass():GetFName():ToString()
    if cls == "BP_Boat_Barge_PlaceHolder_C" then return end
    if BY_PLACE[cls] then
        local l = actor:K2_GetActorLocation()
        -- What a recycler makes of a thing for a moment while grinding it exists in this
        -- game only; matched by place it could take the other player's own (drops.lua).
        if M.groundAt and now() - M.groundAt < 2 and require("machines").nearMachine(l, 400) then return end
        g.place = string.format("%s|%.0f|%.0f|%.0f", cls, l.X, l.Y, l.Z)
    elseif wireId:match("^%-?%d+$") then
        local okI, fp = pcall(identOf, actor)
        if okI and fp then g.place = fp end
    end
    if zero and not g.place then return end
    -- Update 8 destroys loose things without a save id near the player in bursts
    -- (2 102 in a guest's evening, up to 35 a second), and each went as a gone that
    -- took the nearest like thing within 15 m in the other game (user 2026-12-17).
    -- Only one within reach of the player is sent; a burst is dropped in flushGone.
    -- Ground in a recycler it is sent from farther off: the other game's copy is not ground there.
    if zero and not (dist2 and dist2 <= M.ZERO_REACH * M.ZERO_REACH) then
        local okN, m = pcall(function() return require("machines").nearMachine(actor:K2_GetActorLocation(), 400) end)
        if not (okN and m and m.recycler) then return end
    elseif isPreview(id, cls) then
        local okN, m = pcall(function() return require("machines").nearMachine(actor:K2_GetActorLocation(), 400) end)
        if not (okN and m and m.recycler) then
            log("borta: %s utan spar-id, förhandsvisning, skickas inte", g.name)
            return
        end
    end
    -- The boat's level instance (its crates, furniture, modules) loads again under a
    -- new name when the player comes back from far away, and its actors end play as
    -- Destroyed right beside the player: the host sent two of the boat's crates as
    -- gone on each trip (bench 2026-12-12). Sent only if nothing with the id is
    -- back after 15 s (the crates came back after more than 5 s once).
    if not zero and g.name:find("_LevelInstance_", 1, true) then
        g.at = now() + 5
        reloadWait[#reloadWait + 1] = g
        return
    end
    goneQueue[#goneQueue + 1] = g
end

local blueprintAt = {}   -- short item name -> when a blueprint of it was placed here
function M.placedBlueprint(item)
    local short = tostring(item):match("([^%./]+)$")
    if short then blueprintAt[short] = now() end
end

-- Also a player's own fabricator, which is no machine to measure from.
local craftedAt = {}   -- short item name -> when it was queued in a fabricator here
M.CRAFT_KEEP = 3600   -- s: a long queue starts the last of it late
function M.queuedCraft(item) craftedAt[tostring(item)] = now() end

-- What the game itself destroyed in play (meigrafd's fork 0fefc02, his
-- report 20261221-005049): a crate thrown into the recycler spilled 74
-- stacks that the recycler took in at once, 40 and 64 a tick, and over 25
-- removals in a tick count as unloading below, so at the other player they
-- hung in the air. The save system tells the scatter subsystem of each of its
-- things removed for good (OnPersistentActorDestroyed, heard through the DLL
-- with the thing's address); for a thing it only unloads it does not. A
-- removal with that mark is sent however many there are. A mark left over is
-- dropped after KEEP s, so it cannot speak for another thing at that address.
local PLAYED = { FN = "/Script/Voyage.VoyageScatterSubsystem:OnPersistentActorDestroyed",
    KEEP = 2, ASK = 5, at = {}, on = false, asked = -100, said = false }
M.PLAYED = PLAYED

function PLAYED.listen()
    if PLAYED.on or now() - PLAYED.asked < PLAYED.ASK then return end
    PLAYED.asked = now()
    PLAYED.on = native.onCallArg(PLAYED.FN, function(_, addr) if addr and addr ~= 0 then PLAYED.at[addr] = now() end end) == true
    if PLAYED.on then
        log("props: spelets borttagningar för gott hörs via DLL:en: sådana skickas hur många de än är")
    elseif not PLAYED.said then
        PLAYED.said = true
        log("props: spelets borttagningar hörs inte (inga DLL-krokar): fler än 25 i ett tick skickas inte")
    end
end

-- A fabricator shows what it makes as a thing without a save id and destroys it when
-- done: sent, it took the nearest like thing within 15 m in the other game, and saved
-- engine cylinders on the boat went, other ones in each game (user 2026-12-22).
M.FAB_REACH = 600
function M.fabricatorNear(place)
    local x, y, z = (place or ""):match("|(%-?%d+)|(%-?%d+)|(%-?%d+)$")
    x, y, z = tonumber(x), tonumber(y), tonumber(z)
    if not x then return nil end
    local best
    for _, comp in ipairs(FindAllOf("VoyageFabricatorComponent") or {}) do
        pcall(function()
            local a = alive.of(comp) and comp:GetOwner()
            if not alive.of(a) or a:IsA(StaticFindObject("/Script/Engine.Character")) then return end
            local l = a:K2_GetActorLocation()
            local d = math.sqrt((l.X - x) ^ 2 + (l.Y - y) ^ 2 + (l.Z - z) ^ 2)
            if not best or d < best then best = d end
        end)
    end
    return best and best <= M.FAB_REACH and best or nil
end

local function flushGone()
    PLAYED.listen()
    if PLAYED.on then native.pump() end
    for i = #reloadWait, 1, -1 do
        local g = reloadWait[i]
        if now() >= g.at then
            table.remove(reloadWait, i)
            -- A destroyed actor stays valid and indexed a while; only another one
            -- (the reloaded level's, under a new instance name) counts.
            byId[g.id] = nil
            if now() - lastScan >= 0.5 then lastScan = -100 end   -- a fresh scan, not a skipped one
            local pc = findLocal(g.id)
            local ok, back = pcall(function() return pc and pc:GetOwner():GetFullName() ~= g.name end)
            if ok and back then
                log("borta men laddad igen (båtens nivå), skickas inte: %s", g.name)
            elseif (g.tries or 0) < 2 then
                g.tries, g.at = (g.tries or 0) + 1, now() + 5
                reloadWait[#reloadWait + 1] = g
            else
                goneQueue[#goneQueue + 1] = g
            end
        end
    end
    local q = {}
    for _, g in ipairs(goneQueue) do
        if g.far and not PLAYED.at[g.addr] then
            log("borta långt bort, räknas som urladdning: %s (id %s)", g.name, g.id)
        else
            q[#q + 1] = g
        end
    end
    goneQueue = {}
    local played, rest = 0, 0
    for _, g in ipairs(q) do
        if g.addr and PLAYED.at[g.addr] then
            PLAYED.at[g.addr] = nil
            g.played, played = true, played + 1
        else
            rest = rest + 1
        end
    end
    if next(PLAYED.at) ~= nil then
        for addr, t in pairs(PLAYED.at) do if now() - t > PLAYED.KEEP then PLAYED.at[addr] = nil end end
    end
    if #q == 0 and #zeroHold == 0 then return end
    if rest > 25 then
        if played == 0 then
            log("%d borttagningar på en gång skickas inte (urladdning), t.ex. %s", #q, q[1].name)
            return
        end
        log("%d borttagningar på en gång: %d borttagna för gott av spelet skickas, %d inte (urladdning)", #q, played, rest)
        local only = {}
        for _, g in ipairs(q) do if g.played then only[#only + 1] = g end end
        q = only
    elseif played > 0 and #q > 25 then
        log("%d borttagningar på en gång, %d borttagna för gott av spelet: alla skickas", #q, played)
    end
    -- Without a save id: held a second, and dropped if more came meanwhile.
    local keep = {}
    for _, g in ipairs(q) do
        if g.id == "0" and not g.played then
            g.at = now() + 1
            zeroHold[#zeroHold + 1] = g
        else
            keep[#keep + 1] = g
        end
    end
    q = keep
    if #zeroHold > M.ZERO_BURST then
        log("%d borttagningar utan spar-id inom en sekund skickas inte (spelet rensar), t.ex. %s", #zeroHold, zeroHold[1].name)
        zeroHold = {}
    elseif #zeroHold > 0 and now() >= zeroHold[1].at then
        for _, g in ipairs(zeroHold) do
            -- Placing a blueprint destroys the placement preview, a thing of the built
            -- item without a save id: sent, it took the other game's copy of each
            -- extender the guest built, and its cables popped out (20/12).
            local item = (g.place or ""):match("^@[^@]+@([^|]+)")
            local t = item and blueprintAt[item]
            if t and now() - t < 3 then
                log("borta: förhandsvisningen av %s skickas inte (%s)", item, g.name)
            else
                local made = item and craftedAt[item]
                if (made and now() - made < M.CRAFT_KEEP) or M.fabricatorNear(g.place) then
                    log("borta: %s utan spar-id, tillverkarens visning, skickas inte (%s)", tostring(item), g.name)
                else
                    q[#q + 1] = g
                end
            end
        end
        zeroHold = {}
    end
    for _, g in ipairs(q) do
        if g.place then
            net.send("gone", g.wireId or wire(g.id), g.place)
        else
            net.send("gone", g.wireId or wire(g.id))
        end
        log("borta: %s (id %s)", g.name, g.id)
    end
end

function M.init(netModule, logFn, localPCFn, nowFn)
    net, log, localPC, now = netModule, logFn, localPCFn, nowFn
end

-- Guest: bumping a welded crate on the boat unwelds it (the game detaches
-- crates on impact). Loose on the guest's boat it bounced or fell through,
-- and the host never knew; it is welded back where it was.
local DETACH_HOOK = "/Script/Voyage.VoyageLocatorSubsystem:OnActorDetached"
local detached = {}   -- { child = path, parent = path, loc, rot }, queued by the hook

-- Things that stand on the boat: where they stood when knocked loose, and the host's
-- places for them when the guest comes in (report 20261226-102707-2a4c: desk and screens
-- stood at the host and lay on the floor at the guest).
local DECK = { queue = {}, passes = {}, CLOSE = 10, UP = 0.97, PER_TICK = 15, fastened = {}, solidAt = -100, SOLID = 350, SOLID_EVERY = 0.2 }

-- The boat a thing stands on, straight or on top of another thing (a screen on a desk).
function DECK.boatUnder(comp)
    local owner = comp:GetOwner()
    for _ = 1, 5 do
        if not (owner and owner:IsValid()) then return nil end
        if require("boat").isBoat(owner) then return owner end
        owner = owner:GetAttachParentActor()
    end
end

function DECK.isThing(owner)
    return owner and owner:IsValid() and owner:IsA(StaticFindObject("/Script/Voyage.VoyageDynamicMeshActor"))
end

function DECK.relative(comp, parent)
    local kml = StaticFindObject(KML)
    local rel = kml:MakeRelativeTransform(comp:K2_GetComponentToWorld(), parent:K2_GetComponentToWorld())
    local l, q = rel.Translation, kml:Quat_Rotator(rel.Rotation)
    return { X = l.X, Y = l.Y, Z = l.Z }, Rot(RotP(q), q.Yaw, q.Roll)
end

function DECK.putBack(root, parent, loc, rot)
    local kml = StaticFindObject(KML)
    pcall(function() root:SetSimulatePhysics(false) end)
    root:K2_SetWorldLocationAndRotation(kml:TransformLocation(parent:K2_GetComponentToWorld(), loc),
        kml:ComposeRotators(rot, parent:K2_GetComponentRotation()), false, {}, true)
end

-- Registered once the world has settled; during loading EndPlay runs for many
-- actors and entering Lua that often has crashed UE4SS.
-- The hooks stay registered when a world is left and the next one loads; they
-- only act while live (from arm in a settled world until pause/reset). Live
-- through a reload, the teardown and the load sent removals of the save's
-- own objects to the other game.
-- pause holds until the world is left (reset): main arms every tick, and
-- re-armed before the teardown ran, the host still sent its own pawn as gone.
local armed, live, paused = false, false, false
function M.pause() live, paused = false, true end
function M.arm()
    if not paused then live = true end
    if armed then return end
    armed = true
    local ok, err = pcall(RegisterEndPlayPreHook, function(ctx, reason)
        if not live then return end
        local okCb, errCb = pcall(onEndPlay, ctx, reason)
        if not okCb then log("endplay-fel: %s", tostring(errCb)) end
    end)
    log("borttagningssynk: %s", ok and "ok" or tostring(err))
    local okD, errD = pcall(RegisterHook, DETACH_HOOK, function(_, child, parent)
        if not live then return end
        pcall(function()
            local c, p = child:get(), parent:get()
            if not (c and c:IsValid() and p and p:IsValid()) then return end
            if p:GetFName():ToString() ~= "VehicleMesh" and not DECK.isThing(p:GetOwner()) then return end
            local b = DECK.boatUnder(p)
            if b and not M.ownsBoat(b) then
                local d = { child = c:GetFullName():match("%S+%s+(%S+)"), parent = p:GetFullName():match("%S+%s+(%S+)") }
                pcall(function() d.loc, d.rot = DECK.relative(c.RootComponent, p) end)
                detached[#detached + 1] = d
            end
        end)
    end)
    log("lossningskrok: %s", okD and "ok" or tostring(errD))
end

-- Returns the grabbed primitive component and the save id of its actor.
local function grabbed()
    local pawn = localPC().Pawn
    if not (pawn and pawn:IsValid()) then return nil end
    local grab = pawn:GetComponentByClass(cls(GRAB_CLASS))
    if not (grab and grab:IsValid()) then return nil end
    local ok, comp = pcall(function() return grab.GrabbedComponent:Get() end)
    if not ok or not (comp and comp:IsValid()) then return nil end
    local owner = comp:GetOwner()
    if not (owner and owner:IsValid()) then return nil end
    -- Doors are grabbed too, but they are synced by doors.lua.
    local door = cls(DOOR_CLASS)
    if door and door:IsValid() and owner:IsA(door) then return nil end
    -- Cables are synced by power.lua; moving the whole actor would tear them.
    local cable = StaticFindObject("/Script/Voyage.ModulesConnectCable")
    if cable and cable:IsValid() and owner:IsA(cable) then return nil end
    -- Levers (the wheel, the throttle) are grabbed to turn them; carried like
    -- a crate, the other game's wheel was turned 90 degrees (2026-11-18).
    -- boat.lua and power.lua sync their values.
    local lever = StaticFindObject("/Script/Voyage.VoyageModuleGenericSwitchActor")
    if lever and lever:IsValid() and owner:IsA(lever) then return nil end
    -- Vehicles (the gyro) are vehicles.lua's. Grabbed by 2an and handed over like
    -- a crate, the host's gyro got the crate's physics, flew 19 m in a second
    -- and was destroyed in both games (user 2026-12-01).
    local vehicle = StaticFindObject("/Script/Voyage.VoyageVehiclePawn")
    if vehicle and vehicle:IsValid() and owner:IsA(vehicle) then return nil end
    local pc = owner:GetComponentByClass(cls(PERSIST_CLASS))
    if not (pc and pc:IsValid()) then return comp, nil end
    local id = idOf(pc)
    if id then return comp, id end
    -- No save id (PersistentUniqueId 0: about half the loose things at
    -- NomadsTower, bench 2026-12-15): the mod's own id for this carry, "z" and
    -- the maker, which the other game pairs by class, item and place
    -- (resolveIdent) from the first poses.
    local addr = owner:GetAddress()
    if not M.zeroIds[addr] then
        M.zeroN = M.zeroN + 1
        M.zeroIds[addr] = "z" .. myTag() .. M.zeroN
        M.zeroPaired[addr] = true
    end
    return comp, M.zeroIds[addr]
end

-- What the game itself has on the player's back (PhysicsGrabComponent
-- .StowedComponent): anything grabbable under MaxMassStow and
-- MaxStowBoundsRadius, stowed from the hand or straight from the ground.
local function stowed()
    local pawn = localPC().Pawn
    if not (pawn and pawn:IsValid()) then return nil end
    local grab = pawn:GetComponentByClass(cls(GRAB_CLASS))
    if not (grab and grab:IsValid()) then return nil end
    local comp = grab.StowedComponent:Get()
    if not (comp and comp:IsValid()) then return nil end
    local owner = comp:GetOwner()
    if not (owner and owner:IsValid()) then return nil end
    local pc = owner:GetComponentByClass(cls(PERSIST_CLASS))
    if not (pc and pc:IsValid()) then return comp, nil end
    return comp, idOf(pc)
end

local function f1(v) return string.format("%.1f", v or 0) end

-- The game welds a crate to whatever it lands on (bAutoWeld). The welded
-- position is sent relative to the parent's component, both matched by save
-- id and component name, so the other game welds its copy the same way.
local function sendWeld(comp, id)
    local parent = comp:GetAttachParent()
    if not (parent and parent:IsValid()) then log("svetsad id %s men utan förälder", id) return end
    local owner = parent:GetOwner()
    -- Both characters have the same path, so a crate on the back sent as welded
    -- to the character was fastened in the other's own body there and threw them
    -- 100+ m about (player report 29/11). onback covers the back.
    if onPlayerBody(owner) then return end
    local ppc = owner and owner:IsValid() and owner:GetComponentByClass(StaticFindObject(PERSIST_CLASS))
    local pid = ppc and ppc:IsValid() and idOf(ppc)
    -- A wall of the world has no save id; it goes by its path ("p" + path),
    -- or a crate hung on it fell in the other game (2026-11-24).
    local path = not pid and owner and owner:IsValid() and owner:GetFullName():match("%S+%s+(%S+)")
    if not pid and not path then log("svetsad id %s på %s utan spar-id, skickas inte", id, owner and owner:GetFullName() or "?") return end
    local rel = StaticFindObject(KML):MakeRelativeTransform(comp:K2_GetComponentToWorld(), parent:K2_GetComponentToWorld())
    local l = rel.Translation
    local r = StaticFindObject(KML):Quat_Rotator(rel.Rotation)
    net.send("weld", wire(id), pid and wire(pid) or "p" .. path, parent:GetFName():ToString(),
        f1(l.X), f1(l.Y), f1(l.Z), f1(RotP(r)), f1(r.Yaw), f1(r.Roll))
    log("svetsad id %s på %s/%s, skickad", id, owner:GetFullName(), parent:GetFName():ToString())
end

-- GetActorBounds has out parameters, which UE4SS 3.0.1 never frees (see
-- boat.moveActor), and it ran 30 times a second while a crate was carried:
-- each boat's bounds are kept for BOUNDS_SECONDS.
local BOUNDS_SECONDS = 1
local boundsCache = {}      -- actor address -> { at, c, x }

local function bounds(actor)
    local key = actor:GetAddress()
    local b = boundsCache[key]
    if b and now() - b.at < BOUNDS_SECONDS then return b.c, b.x end
    local o, e = {}, {}
    actor:GetActorBounds(true, o, e, false)
    local c, x = (o.X and o) or o.Origin, (e.X and e) or e.BoxExtent
    boundsCache[key] = { at = now(), c = { X = c.X, Y = c.Y, Z = c.Z }, x = { X = x.X, Y = x.Y, Z = x.Z } }
    return c, x
end

-- The boat whose bounds hold the location, and not under its deck: the bounds reach
-- 7 m below the root, and trash floating under the hull counted as on board and was
-- welded into it (2026-11-19). On the barge, crates on deck rest at -330.
local DECK_MIN_Z = -420
local function boatAt(l)
    for _, b in pairs(require("boat").list()) do
        local c, x = bounds(b)
        if math.abs(l.X - c.X) <= x.X and math.abs(l.Y - c.Y) <= x.Y and l.Z >= c.Z - x.Z and l.Z <= c.Z + x.Z + 200
            and StaticFindObject(KML):InverseTransformLocation(b:GetTransform(), l).Z >= DECK_MIN_Z then
            return b
        end
    end
end

-- boatAt with what is under the place: the bounds reach 200 cm over the boat, and a
-- battery set on a quay hanging over the deck was welded to the hull and swung with it
-- (user 2026-11-24). Something fixed under it that is not the boat (or fastened to it)
-- means the world; nothing under it keeps boatAt's answer. One trace with an out
-- parameter, so only for single decisions (a drop, the end of a watch), not per tick.
local UNDER_DEPTH = 300
local function partOfBoat(c, b)
    local ba = b:GetAddress()
    local owner = c:GetOwner()
    if owner:GetAddress() == ba then return true end
    if c:GetFullName():find(b:GetFName():ToString() .. "LevelInstance", 1, true) then return true end
    local p = owner:GetAttachParentActor()
    if p and p:IsValid() and p:GetAddress() == ba then return true end
    -- A loose crate resting on deck in the game that runs the boat's physics.
    if c:IsSimulatingPhysics(FName("None")) then return true end
    -- Recycler output piles up, and in the game that does not run the boat's
    -- physics the piece below is frozen and not yet fastened: each new piece
    -- counted as the world and was left behind as the boat sailed (2026-12-20).
    if not owner:GetFName():ToString():find("DynamicMeshActor", 1, true) then return false end
    local under = boatAt(owner:K2_GetActorLocation())
    return under ~= nil and under:GetAddress() == ba
end

-- resting: the thing rests on something, so nothing under it means it is not on the deck.
local function deckBoat(l, ignore, resting)
    local b = boatAt(l)
    if not b then return nil end
    local col, skip = { R = 0, G = 0, B = 0, A = 0 }, ignore and { ignore } or {}
    local o, ok, hit
    for _ = 1, 4 do
        o = {}
        ok, hit = pcall(function()
            return StaticFindObject("/Script/Engine.Default__KismetSystemLibrary"):LineTraceSingle(ignore or b, l,
                { X = l.X, Y = l.Y, Z = l.Z - UNDER_DEPTH }, 0, false, skip, 0, o, ignore ~= nil, col, col, 0)
        end)
        if not (ignore and ok and hit == true) then break end
        -- Fastened to the thing itself (mounted or carried on a vehicle) it says nothing of
        -- what the thing stands on: looked past.
        local okF, fastened = pcall(function()
            local owner = (o.OutHit or o).Component:get():GetOwner()
            local p = owner:GetAttachParentActor()
            return p and p:IsValid() and p:GetAddress() == ignore:GetAddress() and owner
        end)
        if not (okF and fastened) then break end
        skip[#skip + 1], hit = fastened, false
    end
    if not (ok and hit == true) then return not (ok and resting) and b or nil end
    local okC, own, what = pcall(function()
        local c = (o.OutHit or o).Component:get()
        return partOfBoat(c, b), c:GetFullName()
    end)
    if okC and own == false then
        log("över båten men står på %s, räknas som världen", tostring(what))
        return nil
    end
    return b
end
M.deckBoat = deckBoat

-- Physics on a boat runs in the game that moves the boat (whoever drives or
-- moored last, boat.lua); the other game places its boat every frame and
-- crates there bounce metres. Off a boat the host keeps it, as before.
-- (Was always the host until 2026-11-16; the boat can now be the guest's.)
local function ownsBoatPhysics(b)
    local boat = require("boat")
    local ok, mine = pcall(function() return not boat.peerControls(boat.keyOf(b)) end)
    if ok then return mine end
    return M.isHost
end

M.ownsBoat = ownsBoatPhysics

function M.ownsPhysicsAt(l)
    local b = boatAt(l)
    if b then return ownsBoatPhysics(b) end
    return M.isHost
end

local function ownsPhysicsForKey(key)
    local b = key and require("boat").find(key)
    if b then return ownsBoatPhysics(b) end
    return M.isHost
end

-- The game welds crates to the boat's VehicleMesh.
local function hullOf(b)
    local comps = b:K2_GetComponentsByClass(StaticFindObject("/Script/Engine.PrimitiveComponent"))
    for _, el in ipairs(comps or {}) do
        local cc = el
        pcall(function() cc = el:get() end)
        local okN, n = pcall(function() return cc:GetFName():ToString() end)
        if okN and n == "VehicleMesh" then return cc end
    end
end

-- Where a crate is, for the log: in the boat's frame when it is on one.
local function where(comp)
    if not alive.of(comp) then return "borta" end
    local l = comp:K2_GetComponentLocation()
    local b = boatAt(l)
    if not b then return string.format("världen %.0f %.0f %.0f, ingen båt", l.X, l.Y, l.Z) end
    local r = StaticFindObject(KML):InverseTransformLocation(b:GetTransform(), l)
    return string.format("på båten %.0f %.0f %.0f", r.X, r.Y, r.Z)
end
M.where = where

-- Collision and physics state, for the log: the host's copy of a crate the
-- guest let go of fell through the boat and the sea floor.
local function physState(comp)
    local parts = {}
    local function add(label, fn)
        local ok, v = pcall(fn)
        parts[#parts + 1] = label .. " " .. (ok and tostring(v) or "?")
    end
    add("aktörskollision", function() return comp:GetOwner():GetActorEnableCollision() end)
    add("kollision", function() return comp:GetCollisionEnabled() end)
    add("profil", function() return comp:GetCollisionProfileName():ToString() end)
    add("typ", function() return comp:GetCollisionObjectType() end)
    add("fysik", function() return comp:IsSimulatingPhysics(FName("None")) end)
    add("skala", function() local sc = comp:K2_GetComponentScale() return string.format("%.2f/%.2f/%.2f", sc.X, sc.Y, sc.Z) end)
    add("förälder", function() local pa = comp:GetAttachParent() return pa and pa:IsValid() and pa:GetFName():ToString() or "-" end)
    add("massa", function() return string.format("%.1f", comp:GetMass()) end)
    add("aktörsfysik", function() local o = comp:GetOwner() return tostring(o.bSimulatePhysics) .. "/" .. tostring(o.bAwake) end)
    -- Responses per channel (0 WorldStatic, 1 WorldDynamic, 2 Pawn,
    -- 3 Visibility, 4 Camera, 5 PhysicsBody, 6 Vehicle, 7 Destructible, then
    -- the game's own): 0 ignore, 1 overlap, 2 block.
    add("svar", function()
        local r = {}
        for ch = 0, 31 do r[#r + 1] = tostring(comp:GetCollisionResponseToChannel(ch)) end
        return table.concat(r)
    end)
    add("objekt", function() return comp:GetFName():ToString() end)
    return table.concat(parts, ", ")
end
M.physState = physState

-- Positions are sent relative to the boat the crate is on: the boats are a
-- little apart in the two games, and moving, world positions put the crate
-- inside the hull.
-- st: the frame time the pose belongs to (see boat.frameNow); by default the
-- latest frame's, which is right outside the frame hook.
local function sendProp(id, comp, st)
    st = string.format("%.3f", st or require("boat").frameNow())
    local l = comp:K2_GetComponentLocation()
    local b = boatAt(l)
    local ident = identLeft[id]
    if ident then
        ident.n = ident.n - 1
        if ident.n <= 0 then identLeft[id] = nil end
        st = st .. "|" .. ident.fp
    end
    if b then
        local kml = StaticFindObject(KML)
        local rel = kml:MakeRelativeTransform(comp:K2_GetComponentToWorld(), b:GetTransform())
        local t, r = rel.Translation, kml:Quat_Rotator(rel.Rotation)
        net.send("prop", id, f1(t.X), f1(t.Y), f1(t.Z), f1(RotP(r)), f1(r.Yaw), f1(r.Roll), require("boat").keyOf(b), st)
    else
        local r = comp:K2_GetComponentRotation()
        net.send("prop", id, f1(l.X), f1(l.Y), f1(l.Z), f1(RotP(r)), f1(r.Yaw), f1(r.Roll), "", st)
    end
end
M.sendProp = sendProp

-- A welded crate differs from a loose one in its collision object type (the
-- game's welded type 22 instead of PhysicsBody 5) and in ignoring channels 6
-- (Vehicle, the hull) and 22; the game switches back when its own player
-- grabs the crate. Set loose as welded, the host's copy fell through the boat
-- and the sea floor. (The PhysicsActor profile also changed the game's other
-- channels, and the guest's crates could then be grabbed only once.)
-- The game's weld also tags the actor Detachable and WeldChain and its grab
-- removes them; without Detachable the grab refuses a welded crate
-- (GetGrabbableComponent gave nil), so a crate the mod welded went up only once.
local WELD_TAGS = { "Detachable", "WeldChain" }

local function setWeldTags(actor, welded)
    local keep, has = {}, {}
    actor.Tags:ForEach(function(_, e)
        local n = e:get():ToString()
        has[n] = true
        local isWeldTag = n == WELD_TAGS[1] or n == WELD_TAGS[2]
        if welded or not isWeldTag then keep[#keep + 1] = n end
    end)
    if welded then
        for _, t in ipairs(WELD_TAGS) do
            if not has[t] then actor.Tags[#actor.Tags + 1] = FName(t) end
        end
    elseif #keep < #actor.Tags then
        actor.Tags:Empty()
        for i, n in ipairs(keep) do actor.Tags[i] = FName(n) end
    end
end

local function setWelded(comp, welded)
    pcall(function() comp:SetCollisionObjectType(welded and WELDED_TYPE or LOOSE_TYPE) end)
    for _, ch in ipairs(WELD_IGNORE) do
        pcall(function() comp:SetCollisionResponseToChannel(ch, welded and 0 or 2) end)
    end
    local ok, err = pcall(setWeldTags, comp:GetOwner(), welded)
    if not ok then log("svetstaggar: %s", tostring(err)) end
end
M.setWelded = setWelded

loosen = function(comp)
    setWelded(comp, false)
    pcall(function() comp:SetCollisionEnabled(3) end)
end

-- Welded with the game's own function. Its second
-- argument is welded into the first: (crate, hull) welded the boat into the
-- crate and the guest fell through the whole boat.
local fastenWithoutWeld

-- Under way a weld changes the moving hull's body: a piece dropped on the deck at
-- full throttle was welded in, the boat jerked the same second and lay 27/22
-- degrees against the quay when the piece was taken away again (player report
-- 2026-12-02), like machine output at the outlet before (2026-11-27).
M.underwaySpeed = 50
local function underway(parent)
    local owner = alive.of(parent) and parent:GetOwner()
    if not alive.of(owner) then return false end
    local v = owner:GetVelocity()
    return math.sqrt(v.X * v.X + v.Y * v.Y) > M.underwaySpeed
end

local function weldInto(comp, parent)
    pcall(function() comp:GetOwner():SetActorEnableCollision(true) end)
    -- On a boat whose physics runs in the other game the hull is placed every
    -- frame; each piece welded in shifted its body and the whole boat shook
    -- until the piece was picked up (2026-11-18). Fastened without welding.
    local okO, foreign = pcall(function() return not ownsBoatPhysics(parent:GetOwner()) end)
    local okU, moving = pcall(underway, parent)
    if okU and moving and not (okO and foreign) then
        fastenWithoutWeld(comp, parent)
        log("båten är under gång: fäst utan svetsning")
        local pa = comp:GetAttachParent()
        return alive.of(pa) and pa:GetAddress() == parent:GetAddress(), false
    end
    if okO and foreign then
        fastenWithoutWeld(comp, parent)
        local pa = comp:GetAttachParent()
        return alive.of(pa) and pa:GetAddress() == parent:GetAddress(), false
    end
    pcall(function() comp:SetCollisionEnabled(3) end)
    pcall(function() comp:SetSimulatePhysics(true) end)
    -- Ignoring the hull before the weld: a piece overlapping the deck pushed the
    -- hull it was welded into (GitHub #14).
    setWelded(comp, true)
    -- WeldPrimitive only welds into a hull with physics on; a moored boat's hull has
    -- it off, and the crate was only attached, without physics or the hull's body
    -- (13 435 of 13 559 welds in player logs). On just for the call: the weld stays
    -- when it goes off again, and the boat does not move (bench 2026-12-06).
    -- Only the hull itself: a built part on it would come loose with physics on.
    local hullOff = false
    pcall(function()
        local hp = parent:GetAttachParent()
        if parent:GetFName():ToString() == "VehicleMesh" and not (hp and hp:IsValid())
            and not parent:IsSimulatingPhysics(FName("None")) then
            parent:SetSimulatePhysics(true)
            hullOff = true
        end
    end)
    local ok, res = pcall(function() return StaticFindObject(MISC):WeldPrimitive(parent, comp) end)
    if hullOff then pcall(function() parent:SetSimulatePhysics(false) end) end
    local welded = StaticFindObject(MISC):IsPrimitiveWelded(comp)
    if not welded then
        log("WeldPrimitive gav %s, fäster med Unreals svetsning", ok and tostring(res) or tostring(res))
        pcall(function() comp:K2_AttachToComponent(parent, FName("None"), 1, 1, 1, true) end)
        welded = StaticFindObject(MISC):IsPrimitiveWelded(comp)
    end
    -- WeldPrimitive leaves the collision as it was.
    setWelded(comp, true)
    local pa = comp:GetAttachParent()
    local hp = parent:GetAttachParent()
    log("svetsning: lådans förälder %s, skrovets förälder %s", pa and pa:IsValid() and pa:GetFName():ToString() or "-",
        hp and hp:IsValid() and hp:GetFName():ToString() or "-")
    return alive.of(pa) and pa:GetAddress() == parent:GetAddress(), welded
end
M.weldInto = weldInto

-- b: the boat when the caller knows it (a built module hangs on it, at the bow
-- or on a wall outside boatAt's deck box). Only a built module is welded: a loose thing
-- welded into the hull can throw the boat (see watch).
function M.weldOnBoat(comp, l, b)
    local built = b ~= nil
    b = b or deckBoat(l, comp:GetOwner())
    local hull = b and hullOf(b)
    if not hull then
        -- Frozen over the deck but resting on the quay: it lies there like any drop.
        pcall(function() comp:SetSimulatePhysics(true) end)
        return
    end
    if not built then
        fastenWithoutWeld(comp, hull)
        log("fryst släpp fäst på båten utan svetsning")
        return
    end
    local attached, welded = weldInto(comp, hull)
    log("fryst släpp svetsat direkt på båten (fäst %s, svetsad %s)", tostring(attached), tostring(welded))
end

-- This game's machine output on the boat the other game drives is not shown
-- until the other game's copy has fallen and come to rest; then it appears
-- where that one lies (user 2026-12-05). Frozen at the outlet, unattached pieces
-- wedged the hull and the boat stood still with full throttle (craftcore14).
-- Picked up or used over there first, the gone message removes it unseen.
local HIDDEN_SECONDS = 30
-- By path: a held reference to an actor destroyed meanwhile crashed the game
-- when touched 35 s later (bench 2026-12-05).
local hiddenOutput = {}  -- actor address -> { path, untilT }

function M.hideOutput(actor)
    pcall(function() actor:SetActorHiddenInGame(true) end)
    pcall(function() actor:SetActorEnableCollision(false) end)
    hiddenOutput[actor:GetAddress()] = { path = actor:GetFullName():match("%S+%s+(%S+)"), untilT = now() + HIDDEN_SECONDS }
end

local function revealOutput(actor, why)
    if not alive.of(actor) then return end
    local addr = actor:GetAddress()
    if not hiddenOutput[addr] then return end
    hiddenOutput[addr] = nil
    pcall(function() actor:SetActorHiddenInGame(false) end)
    log("maskinutmatning visas (%s): %s", why, actor:GetFName():ToString())
end
M.revealOutput = revealOutput

local function revealLateOutput()
    for addr, h in pairs(hiddenOutput) do
        if now() > h.untilT then
            hiddenOutput[addr] = nil
            local a = h.path and StaticFindObject(h.path)
            if a and a:IsValid() then
                hiddenOutput[addr] = h
                local root = a.RootComponent
                local pa = root:GetAttachParent()
                if pa and pa:IsValid() then pcall(function() a:SetActorEnableCollision(true) end)
                else M.weldOnBoat(root, root:K2_GetComponentLocation()) end
                revealOutput(a, "inget svar")
            end
        end
    end
end

-- Machine output under way: welded at the outlet it shoved the hull sideways
-- 6 m/s and stopped the boat (bench 2026-11-27), as on the guest 2026-11-18.
function M.fastenOnBoat(comp, b)
    local hull = b and b:IsValid() and hullOf(b)
    if not hull then return false end
    fastenWithoutWeld(comp, hull)
    log("maskinutmatning fäst utan svetsning på båten i fart: %s", physState(comp))
    return true
end

-- Follows the boat without becoming part of the hull's body and without
-- physics: loose on the guest's boat, which the mod places every frame, a
-- piece shook until picked up (2026-11-18).
fastenWithoutWeld = function(comp, hull)
    pcall(function() comp:SetSimulatePhysics(false) end)
    pcall(function() comp:K2_AttachToComponent(hull, FName("None"), 1, 1, 1, false) end)
    setWelded(comp, true)
    -- Query only: seen, aimed at and picked up, but it cannot push. With full
    -- collision, grinder output fastened at the outlet kept shoving the hull once
    -- this game moved the boat (2026-11-19).
    pcall(function() comp:SetCollisionEnabled(1) end)
    DECK.fastened[comp:GetAddress()] = { hold = native.hold(comp) }
end

-- Host: the other player's crate after they let go falls with physics on
-- the host's steady boat, its position streamed back to them, and once it
-- rests in the boat's frame it is welded there like the game does on release.
local watching = {}  -- id -> { comp, untilT, still, last }

-- Anything within SUPPORT_DEPTH under the piece (the piece itself ignored). A trace
-- that fails counts as supported, so the old behaviour stays.
local SUPPORT_DEPTH = 120
local function supported(comp)
    local ok, hit = pcall(function()
        local l = comp:K2_GetComponentLocation()
        local col = { R = 0, G = 0, B = 0, A = 0 }
        return StaticFindObject("/Script/Engine.Default__KismetSystemLibrary"):LineTraceSingle(comp:GetOwner(), l,
            { X = l.X, Y = l.Y, Z = l.Z - SUPPORT_DEPTH }, 0, false, {}, 0, {}, true, col, col, 0)
    end)
    return not ok or hit == true
end

-- A crate let go of on a boat this game does not move (the other player drives,
-- the hull is placed every frame) fell straight through the hull and on down at
-- 10 m/s; the host's save then kept it 125 m under the sea, gone for both
-- (Mike5395 2026-12-20, report 20261220-172346-2a33: three large containers).
-- One that leaves its boat downwards is put back where it last was on it and
-- fastened there without physics.
M.FELL_BELOW = 300
function M.fellThrough(id, w, comp, l)
    local b = w.boatPath and StaticFindObject(w.boatPath)
    if not (b and b:IsValid()) then return false end
    local rel = StaticFindObject(KML):InverseTransformLocation(b:GetTransform(), l)
    if rel.Z > w.onRel.Z - M.FELL_BELOW then return false end
    local hull = hullOf(b)
    if not hull then return false end
    local back = StaticFindObject(KML):TransformLocation(b:GetTransform(), w.onRel)
    pcall(function() comp:SetSimulatePhysics(false) end)
    pcall(function() comp:GetOwner():K2_SetActorLocation(back, false, {}, true) end)
    fastenWithoutWeld(comp, hull)
    watching[id] = nil
    sendProp(id, comp)
    log("låda %s föll genom båten (%.0f cm under däcksläget), tillbaka på båten och fäst: %s", id, w.onRel.Z - rel.Z, where(comp))
    return true
end

local function watchTick(id, w)
    local comp = w.comp
    if not comp then watching[id] = nil return end
    local okO, gone = pcall(function()
        local o = comp:GetOwner()
        return not comp:IsValid() or comp:IsBeingDestroyed() or not (o and o:IsValid())
    end)
    if not okO or gone then watching[id] = nil return end
    if StaticFindObject(MISC):IsPrimitiveWelded(comp) then
        watching[id] = nil
        sendWeld(comp, id)
        log("låda %s svetsad av spelet under bevakning", id)
        return
    end
    sendProp(id, comp)
    if not w.logAt or now() - w.logAt >= 1 then
        w.logAt = now()
        log("låda %s bevakas: %s, %s", id, where(comp), physState(comp))
    end
    local l = comp:K2_GetComponentLocation()
    local b = boatAt(l)
    local p = b and StaticFindObject(KML):InverseTransformLocation(b:GetTransform(), l) or l
    if b then
        w.boatPath, w.onRel = b:GetFullName():match("%S+%s+(%S+)"), { X = p.X, Y = p.Y, Z = p.Z }
    elseif w.onRel and M.fellThrough(id, w, comp, l) then
        return
    end
    local moved = 1e9
    if w.last then
        local dx, dy, dz = p.X - w.last.X, p.Y - w.last.Y, p.Z - w.last.Z
        moved = math.sqrt(dx * dx + dy * dy + dz * dz)
    end
    w.last = { X = p.X, Y = p.Y, Z = p.Z }
    if moved < REST_MOVE then w.still = w.still + 1 else w.still = 0 end
    -- A crate that landed askew on others may keep trembling; at the end of
    -- the watch it is welded where it is.
    if w.still < REST_TICKS and now() <= w.untilT then return end
    -- Still with nothing under it is not at rest: thrown things were welded 8 m above
    -- the deck (2026-11-19). It gets woken and watched on; at the end it is left loose.
    local floating = not supported(comp)
    if floating and now() <= w.untilT then
        w.still = 0
        if not w.floatLogged then
            w.floatLogged = true
            log("låda %s står still i luften, väcks och bevakas vidare: %s, %s", id, where(comp), physState(comp))
        end
        pcall(function() comp:SetSimulatePhysics(true) end)
        pcall(function() comp:WakeAllRigidBodies() end)
        return
    end
    watching[id] = nil
    if floating then
        log("låda %s ligger fortfarande i luften efter bevakningen, svetsas inte: %s", id, where(comp))
        sendProp(id, comp)
        net.send("rest", id)
        return
    end
    log("låda %s slutar bevakas efter %s: %s", id, w.still >= REST_TICKS and "stilla" or "tiden", where(comp))
    -- Our own prop the game chose not to weld (askew against the deck) is left to
    -- the game: welding it here launched the anchored boat 5 m up onto the pier
    -- (GitHub #14, 0.2.55).
    if w.own then
        sendProp(id, comp)
        net.send("rest", id)
        log("egen låda %s ligger still, svetsas inte av oss", id)
        return
    end
    local hull = b and deckBoat(l, comp:GetOwner()) and hullOf(b)
    -- Attached with welding, like the game's own welded crates. WeldPrimitive
    -- welded its second argument into the first: the boat into the crate.
    -- A loose piece is only fastened: a heap in the hold, welded piece by piece, rolled
    -- the boat over (bench 2026-12-22: 120 degrees, egenhog.lua PEER=1). So is everything
    -- else loose: a diesel cylinder welded in against the engine threw the boat 75 degrees
    -- over at 10 m/s (report 20261227-193621-b9f3, cylsvets.lua).
    if hull then
        fastenWithoutWeld(comp, hull)
        sendWeld(comp, id)
        log("den andras bit %s ligger still, fäst utan svetsning", id)
    else
        sendProp(id, comp)
        net.send("rest", id)
        log("den andras låda %s ligger still utanför båten", id)
    end
end

-- Query-only pieces let a carried thing through: a monitor set on the desk sank into it,
-- and the owner's game, where the desk was solid, threw it out again (report
-- 20261226-105325-c1bb). They are solid while something is carried or lands beside them.
-- Collision on an attached piece makes the engine weld it into the hull unless bAutoWeld
-- is off; welded, a desk hit by a crate came loose and fell through the boat (bench 2026-12-26).
function DECK.setSolid(c, on)
    if on then
        c.BodyInstance.bAutoWeld = false
        c:SetCollisionEnabled(3)
    else
        if alive.of(c:GetAttachParent()) then c:SetCollisionEnabled(1) end
        c.BodyInstance.bAutoWeld = true
    end
end

function DECK.solidTick()
    if M.solidOff or now() - DECK.solidAt < DECK.SOLID_EVERY then return end
    DECK.solidAt = now()
    local places, busy = {}, {}
    local function add(c)
        if not alive.of(c) then return end
        busy[c:GetAddress()] = true
        places[#places + 1] = c:K2_GetComponentLocation()
    end
    if held then pcall(add, held) end
    for _, w in pairs(watching) do pcall(add, w.comp) end
    if #places == 0 and not DECK.anySolid then return end
    DECK.anySolid = false
    for addr, f in pairs(DECK.fastened) do
        local c = native.held(f.hold)
        if not c or busy[addr] or not alive.of(c:GetAttachParent()) or StaticFindObject(MISC):IsPrimitiveWelded(c) then
            if c and f.solid then DECK.setSolid(c, false) end
            if c then native.unhold(f.hold) end
            DECK.fastened[addr] = nil
        else
            local near = false
            local l = #places > 0 and c:K2_GetComponentLocation()
            for _, p in ipairs(places) do
                near = near or (l.X - p.X) ^ 2 + (l.Y - p.Y) ^ 2 + (l.Z - p.Z) ^ 2 < DECK.SOLID ^ 2
            end
            if near ~= (f.solid == true) then
                DECK.setSolid(c, near)
                f.solid = near
            end
            DECK.anySolid = DECK.anySolid or near
        end
    end
end

-- drops.lua: whether a place is on a boat, and (host) streaming a copy of the
-- guest's frozen drop until it rests and is welded.
function M.onBoat(l) return boatAt(l) ~= nil end
M.boatAt = boatAt
-- The thing in the hand, while it lives.
local function refreshHeld()
    if held and not native.held(heldHold) then held, heldId, heldHold = nil, nil, nil end
end
function M.heldComp() refreshHeld() return held end
function M.watch(id, comp, own)
    watching[id] = kept({ comp = comp, untilT = now() + WATCH_SECONDS, still = 0, own = own })
end

-- Carried by something other than the player (bear.lua): streamed for as long as this is called.
function M.keepWatch(id, comp)
    local w = watching[id]
    if not w then return M.watch(id, comp, true) end
    w.still, w.untilT = 0, now() + WATCH_SECONDS
end

-- Things the other game moves right now (drops.lua keeps their copies out of the recycler).
function M.eachPeerMoved(fn)
    for _, rem in pairs(remote) do
        pcall(function() if alive.of(rem.comp) then fn(rem.comp:GetOwner()) end end)
    end
end

local THROWN_SPEED = 150  -- cm/s; slower is set down, not thrown

-- The other player stopped carrying. On the host, a crate the guest let go
-- of is set down; otherwise physics comes back on.
function M.takeOver(id)
    local rem = remote[id]
    if not rem then return end
    remote[id] = nil
    -- The game merges piles of the same material; the merged-away one stays valid
    -- without an owner at the origin and was welded into the hull. It also keeps a
    -- null component, on which IsValid itself threw into the log (0.2.44).
    local comp = rem.comp
    local owner = alive.of(comp) and comp:GetOwner()
    if not (alive.of(owner) and not comp:IsBeingDestroyed()) then
        log("låda %s finns inte längre här, tas inte över", id)
        return
    end
    -- Shown RENDER_DELAY late; physics takes over from the newest pose.
    if rem.to then pcall(function() rem.buf, rem.from = nil, nil place(rem, now()) end) end
    if ownsPhysicsForKey(rem.boatKey) then
        if M.oursHook then pcall(M.oursHook, owner) end
        -- A moored hull has no physics and the mooring pull teleports it: a 200 kg
        -- crate set down on it with physics fell through the deck to the sea floor
        -- while the boat was turned in to the quay (report 20261207-234054). Set down
        -- on the deck, it is welded where the other player let go.
        local tv = rem.throw
        local thrown = tv and (tv.X * tv.X + tv.Y * tv.Y + tv.Z * tv.Z) > THROWN_SPEED * THROWN_SPEED
        local mb = rem.boatKey and not thrown and require("boat").find(rem.boatKey)
        local mhull = mb and hullOf(mb)
        local okS, hullStill = pcall(function() return mhull and not mhull:IsSimulatingPhysics(FName("None")) end)
        if okS and hullStill and supported(rem.comp) then
            loosen(rem.comp)
            local attached, welded = weldInto(rem.comp, mhull)
            if welded then sendWeld(rem.comp, id) else sendProp(id, rem.comp) net.send("rest", id) end
            log("den andras låda %s satt på förtöjd båt, svetsad direkt (fäst %s, svetsad %s), %s", id,
                tostring(attached), tostring(welded), physState(rem.comp))
            return
        end
        loosen(rem.comp)
        pcall(function() rem.comp:GetOwner():SetActorEnableCollision(true) end)
        pcall(function() rem.comp:SetSimulatePhysics(true) end)
        pcall(function() rem.comp:WakeAllRigidBodies() end)
        if rem.throw then pcall(function() rem.comp:SetPhysicsLinearVelocity(rem.throw, false, FName("None")) end) end
        watching[id] = kept({ comp = rem.comp, untilT = now() + WATCH_SECONDS, still = 0 })
        log("tar över den andras låda %s: %s (senast %s), %s", id, where(rem.comp), rem.boatKey and "relativt båten" or "i världen", physState(rem.comp))
        return
    end
    -- On the guest's boat, which the mod places every frame, physics never
    -- settles (measured: crates kept bouncing and sliding metres while the
    -- host's came to rest in a second). The crate stays where the host's
    -- copy ended, fixed to the hull; on land it gets physics back.
    local b = rem.boatKey and require("boat").find(rem.boatKey)
    local hull = b and hullOf(b)
    pcall(function() rem.comp:GetOwner():SetActorEnableCollision(true) end)
    if hull then
        local attached, welded = weldInto(rem.comp, hull)
        log("låda %s: svetsad där värden lämnade den (fäst %s, svetsad %s), %s", id, tostring(attached), tostring(welded), physState(rem.comp))
        return
    end
    loosen(rem.comp)
    pcall(function()
        local l = rem.comp:K2_GetComponentLocation()
        rem.comp:K2_SetWorldLocation({ X = l.X, Y = l.Y, Z = l.Z + LIFT_ON_RELEASE }, false, {}, true)
    end)
    pcall(function() rem.comp:SetSimulatePhysics(true) end)
end

-- The owner's copy came to rest (rest message after its last pose): this copy
-- is put exactly there and stays without physics, welded when on a boat. With
-- physics back on it fell again on its own and ended elsewhere, and on the
-- boat the mod moves every frame it bounced (2026-11-16).
-- A copy set down where this game has nothing loaded fell through the missing
-- ground with physics on (user 2026-12-17: whatever one player does must reach
-- the other wherever it is). It stays frozen at the owner's place until this
-- player comes near, then gets its physics. Kept by path: a UObject kept to a
-- later tick has crashed UE4SS.
M.FAR_FROZEN = 15000        -- cm: farther than this the ground may not be loaded here
M.NEAR_AGAIN = 10000
M.farFrozen, M.farFrozenAt = {}, -100
-- A copy is made without physics, and one given it later has no buoyancy: what the other
-- player dropped in the water floated there and lay on the sea floor here (bench 2026-12-26).
-- SetSimulatingComponent gives it back; it only counts with physics on, and then it lasts.
function M.physicsOn(comp)
    comp:SetSimulatePhysics(true)
    pcall(function()
        local b = comp:GetOwner().BuoyancyComponent
        if b and b:IsValid() then b:SetSimulatingComponent(comp) end
    end)
end
-- Only at the surface (z 0): what lies on the sea floor needs the floor.
local FLOATS_ABOVE = -300
local function overWater(comp)
    local ok, wet = pcall(function()
        return comp:K2_GetComponentLocation().Z > FLOATS_ABOVE and comp:GetOwner().BuoyancyComponent:IsOverlappingWaterBody()
    end)
    return ok and wet == true
end
local GROUND_WAIT = 20      -- s near with neither ground nor water found: physics anyway
local function ownPawnDist(l)
    local pawn = localPC().Pawn
    if not (pawn and pawn:IsValid()) then return nil end
    local p = pawn:K2_GetActorLocation()
    return math.sqrt((p.X - l.X) ^ 2 + (p.Y - l.Y) ^ 2 + (p.Z - l.Z) ^ 2)
end
function M.physicsOrWait(comp, what)
    local d = ownPawnDist(comp:K2_GetComponentLocation())
    if d and d > M.FAR_FROZEN then
        pcall(function() comp:SetSimulatePhysics(false) end)
        M.farFrozen[#M.farFrozen + 1] = { path = comp:GetFullName():match("%S+%s+(%S+)"), what = what }
        log("%s: %.0f m bort, oladdat här: fryst tills spelaren kommer nära", what, d / 100)
        return false
    end
    pcall(M.physicsOn, comp)
    return true
end
function M.wakeFarFrozen()
    if #M.farFrozen == 0 or now() - M.farFrozenAt < 2 then return end
    M.farFrozenAt = now()
    for i = #M.farFrozen, 1, -1 do
        local f = M.farFrozen[i]
        local c = StaticFindObject(f.path)
        if not (c and c:IsValid()) then
            table.remove(M.farFrozen, i)
        else
            local d = ownPawnDist(c:K2_GetComponentLocation())
            local pa = c:GetAttachParent()
            if alive.of(pa) or c:IsSimulatingPhysics(FName("None")) then
                table.remove(M.farFrozen, i)
            elseif d and d < M.NEAR_AGAIN then
                -- Near is not loaded: after a teleport or a revive the ground came later.
                f.since = f.since or now()
                local ground, water = supported(c), overWater(c)
                if ground or water or now() - f.since > GROUND_WAIT then
                    table.remove(M.farFrozen, i)
                    pcall(M.physicsOn, c)
                    log("%s: spelaren nära (%.0f m), fysik på (%s)", f.what, d / 100, ground and "mark" or water and "vatten" or "varken mark eller vatten")
                end
            end
        end
    end
end

function M.settle(id)
    local rem = remote[id]
    if not rem then return end
    remote[id] = nil
    -- Our copy is often gone by the time the owner's rest message arrives (the
    -- crate was merged away or taken here); calls on the null component threw
    -- (0.2.44).
    local comp = rem.comp
    if not alive.of(comp) then return end
    local owner = comp:GetOwner()
    pcall(function() boxQuiet[comp:GetAddress()] = now() + 2 end)
    pcall(function() rem.buf, rem.from = nil, nil place(rem, now()) end)
    if alive.of(owner) then pcall(function() owner:SetActorEnableCollision(true) end) end
    local b = rem.boatKey and require("boat").find(rem.boatKey)
    if b then
        -- The arguments are read before pcall runs the function, so they belong inside.
        local okD, d = pcall(function() return deckBoat(comp:K2_GetComponentLocation(), owner) end)
        if okD and not d then b = nil end
    end
    local hull = b and hullOf(b)
    -- At a machine's outlet a piece welded into the hull pushed against the
    -- machine: the guest's boat bounced, threw the guest off and tore the
    -- recycler loose (2026-11-18). Fastened without physics and without
    -- collision against the hull, it follows the boat but cannot push it.
    local atMachine = false
    pcall(function() atMachine = require("machines").nearMachine(rem.comp:K2_GetComponentLocation(), 400) ~= nil end)
    if hull and atMachine then
        fastenWithoutWeld(rem.comp, hull)
        log("föremål %s vilar hos ägaren vid en maskin, fäst utan svetsning: %s", id, physState(rem.comp))
        revealOutput(owner, "vilar hos den andra")
        return
    end
    if hull then
        local attached, welded = weldInto(rem.comp, hull)
        log("föremål %s vilar hos ägaren, svetsat här (fäst %s, svetsad %s)", id, tostring(attached), tostring(welded))
        revealOutput(owner, "vilar hos den andra")
        return
    end
    -- On land the copy keeps physics: frozen, the game's grab could not lift it
    -- (2026-11-17). Only the guest's boat is too unsteady for physics.
    pcall(function() rem.comp:SetCollisionEnabled(3) end)
    if M.physicsOrWait(rem.comp, "föremål " .. id) then
        log("föremål %s vilar hos ägaren, ligger här med fysik: %s", id, where(rem.comp))
    end
    revealOutput(owner, "vilar hos den andra")
end

local lastReweld = {}   -- id -> time
local REWELD_GAP = 5

local PICKUP_GRACE_MS = 4000
local function reweld(d, grabbedNow)
    local actor, parent = StaticFindObject(d.child), StaticFindObject(d.parent)
    if not (alive.of(actor) and alive.of(parent)) then return end
    -- A module the game detaches is being dismantled or moved; welded back,
    -- the recycler being dismantled shook the guest's boat (2026-11-16).
    local mod = actor:GetComponentByClass(StaticFindObject("/Script/Voyage.VoyageModuleComponent"))
    if alive.of(mod) then return end
    local root = actor.RootComponent
    if not alive.of(root) then return end
    local grabbedOwner = alive.of(grabbedNow) and grabbedNow:GetOwner()
    if alive.of(grabbedOwner) and grabbedOwner:GetAddress() == actor:GetAddress() then return end
    local pc = actor:GetComponentByClass(StaticFindObject(PERSIST_CLASS))
    local id = alive.of(pc) and idOf(pc)
    if not id or remote[wire(id)] then return end
    local pa = root:GetAttachParent()
    if alive.of(pa) then return end
    -- Welded into the hull right where the guest stood picking it up, a
    -- material threw the guest hundreds of metres (2026-11-15). Things next
    -- to the own player are left loose.
    local near = false
    pcall(function()
        local p, l = localPC().Pawn:K2_GetActorLocation(), actor:K2_GetActorLocation()
        near = (p.X - l.X) ^ 2 + (p.Y - l.Y) ^ 2 + (p.Z - l.Z) ^ 2 < 250 ^ 2
    end)
    -- Picking a piece up detaches it first; fastened back at once, the pickup
    -- stalled until the game gave up and took it anyway, 3.2 s after each
    -- press on the guest (2026-11-20). A piece still here and loose after
    -- PICKUP_GRACE was knocked loose, not picked up.
    if near then
        local rootPath, parentPath = root:GetFullName():match("%S+%s+(%S+)"), d.parent
        ExecuteInGameThreadWithDelay(PICKUP_GRACE_MS, function()
            pcall(function()
                local r, pa2 = StaticFindObject(rootPath), StaticFindObject(parentPath)
                if not (r and r:IsValid() and pa2 and pa2:IsValid()) then return end
                local cur = r:GetAttachParent()
                if cur and cur:IsValid() then return end
                if remote[wire(id)] or (alive.of(held) and held:GetAddress() == r:GetAddress()) then return end
                if d.loc then DECK.putBack(r, pa2, d.loc, d.rot) end
                fastenWithoutWeld(r, pa2)
                log("låda %s stöttes loss intill mig, fäst utan svetsning", id)
            end)
        end)
        return
    end
    if d.loc then DECK.putBack(root, parent, d.loc, d.rot) end
    -- Standing on another thing: fastened to it, never welded (weldInto asks who runs
    -- the boat's physics by the parent's owner, which is a desk here).
    if parent:GetFName():ToString() ~= "VehicleMesh" then
        fastenWithoutWeld(root, parent)
        log("sak %s stöttes loss från en annan sak, tillbaka på den", id)
        return
    end
    -- Knocked loose again right after a weld: something overlaps it, and each
    -- weld shoved the boat (five in a second, 2026-11-16).
    if lastReweld[id] and now() - lastReweld[id] < REWELD_GAP then
        fastenWithoutWeld(root, parent)
        log("låda %s stöttes loss igen inom %d s, fäst utan svetsning", id, REWELD_GAP)
        return
    end
    lastReweld[id] = now()
    pcall(function() root:SetSimulatePhysics(false) end)
    local attached, welded = weldInto(root, parent)
    log("låda %s stöttes loss, svetsad tillbaka (fäst %s, svetsad %s)", id, tostring(attached), tostring(welded))
end

-- A crate put on the back (V while carrying) is let go by the grab and
-- fastened to the character a moment later. Handled as a drop it was welded
-- into the hull behind the player (2026-11-20). Release is judged after
-- RELEASE_WAIT, and a crate on the own body is only reported: the other game
-- hides its copy, the puppet shows it (gear.lua).
local RELEASE_WAIT = 0.25
local releasedAt
local onBack = {}   -- wired id -> local id while it hangs on the own body

local function onMyBody(comp)
    local owner = comp:GetOwner()
    local att = owner and owner:IsValid() and owner:GetAttachParentActor()
    local pawn = localPC().Pawn
    return att and att:IsValid() and pawn and pawn:IsValid() and att:GetAddress() == pawn:GetAddress()
end

-- Taken off the back and put down, a crate is never in the hand, and the
-- other game's copy stayed hidden (2026-11-20). Off the body it is sent where
-- it is and then let go like a crate from the hand.
local function checkBack()
    for w, localId in pairs(onBack) do
        local pc = findById(w)
        local owner = alive.of(pc) and pc:GetOwner()
        local root = alive.of(owner) and owner.RootComponent
        if not alive.of(root) then
            onBack[w] = nil
        elseif not onMyBody(root) then
            onBack[w] = nil
            sendProp(w, root)
            held, heldId, heldHold, weldSent = root, localId, native.hold(root), false
            releasedAt = now()
            log("låda %s av ryggen", tostring(localId))
            return
        end
    end
end

-- F moves a placed player box as a blueprint and E twice puts it there, with no
-- grab, so nothing was sent (2026-11-24). The other game's box stayed put, and
-- on the guest's boat the copy, fastened without collision, got physics from the
-- placement and fell through the deck. The game offers F only on boxes tagged
-- Fabricated; boxes that came through the mod lacked the tags a built one has.
local BOX_CLASSES = { "BP_Inventory_PlayerBox_Small_C", "BP_Inventory_PlayerBox_C", "BP_Inventory_PlayerBox_Large_C" }
local FAB_TAGS = { "Fabricated", "ExcludeFromModuleGroups" }
local BOX_POLL, BOX_LIST, BOX_MOVE = 0.5, 5, 10
local boxes, boxListAt, boxPollAt = {}, -100, -100
local boxSeen = {}   -- root address -> { key = parent address, p = place, boat = boat address, w = place in the world }
local boxBoats = {}  -- boat address -> its place at the last poll

local function refreshBoxes()
    local list = {}
    for _, cls in ipairs(BOX_CLASSES) do
        for _, a in ipairs(FindObjects(0, cls, "", 0, 0x30, false) or {}) do
            pcall(function()
                if not a:IsValid() or a.bHidden or a:GetFullName():find("Default__", 1, true) then return end
                if a:GetClass():GetFName():ToString() ~= cls then return end
                for _, t in ipairs(FAB_TAGS) do
                    if not a:ActorHasTag(FName(t)) then a.Tags[a.Tags:GetArrayNum() + 1] = FName(t) end
                end
                list[#list + 1] = keptBox({ actor = a, root = a.RootComponent })
            end)
        end
    end
    boxes = list
end

local function boxPlace(root)
    -- A crate root that went null: say so with nil instead of throwing (0.2.44).
    if not alive.of(root) then return nil end
    local pa = root:GetAttachParent()
    local l = root:K2_GetComponentLocation()
    local b = boatAt(l)
    local p = b and StaticFindObject(KML):InverseTransformLocation(b:GetTransform(), l) or l
    return alive.of(pa) and pa:GetAddress() or 0, p, b, l
end

local function apart(a, b) return math.sqrt((a.X - b.X) ^ 2 + (a.Y - b.Y) ^ 2 + (a.Z - b.Z) ^ 2) end

-- How far a box went since the last poll, nil when that cannot be told. Its place is
-- kept in the boat's frame on board and in the world ashore: compared across the two, a
-- box standing still had moved 10 km while the boat streamed in, and the guest wrote its
-- places over the host's (seven boxes, player report 2026-12-25). Across them only the
-- places in the world count, beyond what the boat itself moved.
local BOX_REACH, BOAT_SHIFT = 1500, 300
local function boxMoved(o, n, boatsBefore, boatsNow)
    if o.boat == n.boat then return apart(o.p, n.p) end
    local shift = 0
    for _, b in ipairs({ o.boat, n.boat }) do
        if b ~= 0 then
            if not (boatsBefore[b] and boatsNow[b]) then return nil end
            shift = math.max(shift, apart(boatsBefore[b], boatsNow[b]))
        end
    end
    local d = apart(o.w, n.w)
    return shift < BOAT_SHIFT and d > shift + BOX_MOVE and d < BOX_REACH and d or nil
end

local function boxBusy(root)
    local addr = root:GetAddress()
    if alive.of(held) and held:GetAddress() == addr then return true end
    for _, r in pairs(remote) do
        if alive.of(r.comp) and r.comp:GetAddress() == addr then return true end
    end
    for _, w in pairs(watching) do
        if alive.of(w.comp) and w.comp:GetAddress() == addr then return true end
    end
    return false
end

local function pollBoxes()
    if now() - boxListAt > BOX_LIST then boxListAt = now() refreshBoxes() end
    if now() - boxPollAt < BOX_POLL then return end
    boxPollAt = now()
    local boatsBefore, boatsNow = boxBoats, {}
    for _, b in pairs(require("boat").list()) do
        pcall(function()
            local l = b:K2_GetActorLocation()
            boatsNow[b:GetAddress()] = { X = l.X, Y = l.Y, Z = l.Z }
        end)
    end
    boxBoats = boatsNow
    for _, e in ipairs(boxes) do
        pcall(function()
            local root = e.root
            local key, p, b, w = boxPlace(root)
            if key == nil then return end
            local addr = root:GetAddress()
            local o = boxSeen[addr]
            local n = { key = key, p = p, boat = b and b:GetAddress() or 0, w = w }
            boxSeen[addr] = n
            if not o or boxBusy(root) or (boxQuiet[addr] or 0) > now() then return end
            -- Stowed on a back it moves with the character: not an F move.
            local parent = root:GetAttachParent()
            if onPlayerBody(parent and parent:IsValid() and parent:GetOwner()) then return end
            local d = boxMoved(o, n, boatsBefore, boatsNow)
            if not d or (key == o.key and d < BOX_MOVE) then return end
            -- A box that fell or was knocked is physics; F places it still.
            if root:IsSimulatingPhysics(FName("None")) then return end
            local pc = e.actor:GetComponentByClass(StaticFindObject(PERSIST_CLASS))
            local id = pc and pc:IsValid() and idOf(pc)
            if not id then return end
            sendProp(wire(id), root)
            local pa = root:GetAttachParent()
            if pa and pa:IsValid() then sendWeld(root, id) else net.send("rest", wire(id)) end
            log("låda %s flyttad med F (%.0f cm), skickad: %s", id, d, where(root))
        end)
    end
end

-- The placement turns physics on; a copy fastened query-only (fastenWithoutWeld)
-- then falls through the boat at once, so it is caught in the same frame.
local function catchFallingBoxes()
    for _, e in ipairs(boxes) do
        pcall(function()
            local root = e.root
            if not alive.of(root) or root:GetCollisionEnabled() ~= 1 or not root:IsSimulatingPhysics(FName("None")) then return end
            local b = boatAt(root:K2_GetComponentLocation())
            local hull = b and hullOf(b)
            if hull then fastenWithoutWeld(root, hull) else root:SetCollisionEnabled(3) end
            log("låda %s fick fysik utan kollision (flyttad med F), %s", e.actor:GetFName():ToString(), hull and "fäst vid båten igen" or "kollision på")
        end)
    end
end

-- A loose piece left frozen inside the boat (no physics, collision on, fastened to
-- nothing) is a fixed wall the hull runs into: fifteen pieces of scrap in the hold
-- held a player's boat still at full throttle, saved that way, even without the mod
-- (2026-12-05). The mod freezes pieces while it waits for the other game (a copy
-- being carried, a drop on the boat it only follows); a word that never came left
-- them so. One found frozen at the same place twice, STUCK_SECONDS apart, gets
-- physics back where this game moves the boat, else is fastened to the hull.
local STUCK_SECONDS, STUCK_PER_TICK, STUCK_NEAR = 10, 100, 3000
local stuckSeen, stuckPass, lastStuckScan = {}, nil, -100

local function stuckCheck(a, pass)
    local l = a:K2_GetActorLocation()
    local near = false
    for _, c in ipairs(pass.boats) do
        if (c.X - l.X) ^ 2 + (c.Y - l.Y) ^ 2 < STUCK_NEAR ^ 2 then near = true break end
    end
    if not near then return end
    local root = a.RootComponent
    if not alive.of(root) or pass.busy[root:GetAddress()] or root:IsSimulatingPhysics(FName("None")) then return end
    local pa = root:GetAttachParent()
    if alive.of(pa) or not a:GetActorEnableCollision() then return end
    local b = boatAt(l)
    if not b then return end
    local key = a:GetAddress()
    local was = stuckSeen[key]
    if not (was and (was.X - l.X) ^ 2 + (was.Y - l.Y) ^ 2 + (was.Z - l.Z) ^ 2 < 25) then
        pass.seen[key] = { X = l.X, Y = l.Y, Z = l.Z }
        return
    end
    if ownsBoatPhysics(b) then
        root:SetSimulatePhysics(true)
        root:WakeAllRigidBodies()
        pass.freed = pass.freed + 1
    else
        local hull = hullOf(b)
        if hull then fastenWithoutWeld(root, hull) pass.fastened = pass.fastened + 1 end
    end
end

-- Spread over ticks: the whole list at once took 45 ms in a built-up world.
local function freeStuckOnBoat()
    if not stuckPass then
        if now() - lastStuckScan < STUCK_SECONDS then return end
        lastStuckScan = now()
        local boats = {}
        for _, b in pairs(require("boat").list()) do
            pcall(function() boats[#boats + 1] = b:K2_GetActorLocation() end)
        end
        if #boats == 0 then return end
        local busy = {}
        for _, rem in pairs(remote) do pcall(function() busy[rem.comp:GetAddress()] = true end) end
        local grabbedComp = grabbed()
        if grabbedComp then busy[grabbedComp:GetAddress()] = true end
        local list = {}
        for _, a in ipairs(FindAllOf("BP_DynamicMeshActor_C") or {}) do list[#list + 1] = native.hold(a) end
        stuckPass = { list = list, i = 1, boats = boats, busy = busy, seen = {}, freed = 0, fastened = 0 }
        return
    end
    local pass = stuckPass
    local last = math.min(pass.i + STUCK_PER_TICK - 1, #pass.list)
    for i = pass.i, last do
        local a = native.held(pass.list[i])
        if a then pcall(stuckCheck, a, pass) end
        if a and M.looseSeen then pcall(M.looseSeen, a) end     -- drops.lua: piles from the save
    end
    pass.i = last + 1
    if pass.i <= #pass.list then return end
    stuckSeen, stuckPass = pass.seen, nil
    if pass.freed + pass.fastened > 0 then
        log("frusna bitar i båten: %d fick fysik, %d fästa i skrovet", pass.freed, pass.fastened)
    end
end

local retryPending
function M.tick()
    refreshHeld()
    local okFz, errFz = pcall(M.wakeFarFrozen)
    if not okFz then log("frysta långt bort: %s", tostring(errFz)) end
    local okSt, errSt = pcall(freeStuckOnBoat)
    if not okSt then log("frusna bitar: %s", tostring(errSt)) end
    local okHo, errHo = pcall(revealLateOutput)
    if not okHo then log("dold utmatning: %s", tostring(errHo)) end
    local okG, errG = pcall(flushGone)
    if not okG then log("borta-fel: %s", tostring(errG)) end
    local okPg, errPg = pcall(retryPending)
    if not okPg then log("väntande borta-fel: %s", tostring(errPg)) end
    local okBx, errBx = pcall(pollBoxes)
    if not okBx then log("låd-fel: %s", tostring(errBx)) end
    local okDk, errDk = pcall(DECK.tick)
    if not okDk then DECK.queue = {} log("saker på däck: %s", tostring(errDk)) end
    local okSo, errSo = pcall(DECK.solidTick)
    if not okSo then log("fast intill: %s", tostring(errSo)) end
    local comp, id = grabbed()
    if comp then releasedAt = nil end
    -- Stowed straight from the ground it was never in the hand, and the other
    -- game's copy stayed where it lay. The game's own stowed slot is read.
    local okS, sComp, sId = pcall(stowed)
    if okS and sComp and sId and not onBack[wire(sId)]
        and not (comp and comp:GetAddress() == sComp:GetAddress()) and onMyBody(sComp) then
        onBack[wire(sId)] = sId
        net.send("onback", wire(sId))
        log("låda %s på ryggen (spelets ryggplats)", tostring(sId))
        if heldId == sId then held, heldId, releasedAt = nil, nil, nil end
    end
    if not comp and not held and next(onBack) then
        local okB, errB = pcall(checkBack)
        if not okB then log("rygg-fel: %s", tostring(errB)) end
    end
    if not comp and held then
        releasedAt = releasedAt or now()
        if now() - releasedAt < RELEASE_WAIT then return end
        releasedAt = nil
        local okB, back = pcall(onMyBody, held)
        if okB and back and heldId then
            if not onBack[wire(heldId)] then
                onBack[wire(heldId)] = heldId
                net.send("onback", wire(heldId))
                log("låda %s på ryggen", tostring(heldId))
            end
            held, heldId = nil, nil
            return
        end
    end
    if comp then
        if not held or held:GetAddress() ~= comp:GetAddress() then
            if id and onBack[wire(id)] then
                onBack[wire(id)] = nil
                log("låda %s tagen från ryggen till handen", tostring(id))
            end
            held, heldId, heldHold, weldSent = comp, id, native.hold(comp), false
            if id and (wire(id):match("^%-?%d+$") or isZero(id)) then
                local okI, fp = pcall(identOf, comp:GetOwner())
                if okI and fp then identLeft[wire(id)] = { fp = fp, n = 5 } end
            end
            -- A crate the mod welded keeps the welded collision when grabbed
            -- (the game's grab restores what it saw at its own weld) and
            -- would pass through the hull in the hand.
            local okT, t = pcall(function() return comp:GetCollisionObjectType() end)
            if okT and t == WELDED_TYPE then setWelded(comp, false) end
            -- A piece fastened query-only (fastenWithoutWeld) gets full collision in the hand.
            pcall(function() comp:SetCollisionEnabled(3) end)
            local holder = alive.of(comp) and comp:GetOwner()
            log("håller %s (id %s), %s", alive.of(holder) and holder:GetFullName() or "utan ägare", tostring(id), physState(comp))
        end
    elseif held and not (function()
        local ok, mine = pcall(function() return M.ownsPhysicsAt(held:K2_GetComponentLocation()) end)
        return ok and mine
    end)() then
        -- Hung on a wall: the game welded it to what it touched when let go.
        -- Handed over loose, it fell in the other game and only the small box
        -- seemed to stay on a wall (2026-11-24); the weld is sent instead.
        local okF, fixed = pcall(function()
            local pa = held:GetAttachParent()
            return StaticFindObject(MISC):IsPrimitiveWelded(held) or (pa ~= nil and pa:IsValid())
        end)
        if heldId and held:IsValid() and okF and fixed then
            -- The game's weld keeps the loose collision of the hand (type 5); welded
            -- crates here are type 22, which ignores the hull (bench 2026-12-06).
            local okW, w = pcall(function() return StaticFindObject(MISC):IsPrimitiveWelded(held) end)
            if okW and w then setWelded(held, true) end
            sendProp(wire(heldId), held)
            local okS, errS = pcall(sendWeld, held, heldId)
            if not okS then log("svets-fel: %s", tostring(errS)) end
            log("släppt id %s, fast hos mig (%s), svetsen skickas", tostring(heldId), where(held))
        elseif heldId and alive.of(held) then
            -- Owner or root can be gone right here (a crate merged away this
            -- instant); the null root used to go into remote and every later call
            -- on it threw (0.2.44). The peer is told either way, with a zero throw.
            local owner = held:GetOwner()
            local root = alive.of(owner) and owner.RootComponent
            -- A throw: the speed goes along so the host's copy flies the same.
            local okV, v = pcall(function() return held:GetPhysicsLinearVelocity(FName("None")) end)
            v = okV and v or { X = 0, Y = 0, Z = 0 }
            if alive.of(root) then
                pcall(function() root:SetSimulatePhysics(false) end)
                pcall(function() owner:SetActorEnableCollision(false) end)
                remote[wire(heldId)] = kept({ comp = root, lastUpdate = now() + FREEZE_GRACE })
                if M.theirsHook then pcall(M.theirsHook, owner) end
            end
            net.send("letgo", wire(heldId), f1(v.X), f1(v.Y), f1(v.Z))
            sendLevels(held, wire(heldId))
            log("släpper id %s: %s", tostring(heldId), where(root))
        end
        log("släppt id %s, den andra tar över fysiken", tostring(heldId))
        held, heldId = nil, nil
    elseif held then
        -- The host's own crate is streamed until it rests or the game welds
        -- it, so the guest's copy ends exactly where it lies here.
        if heldId and held:IsValid() and not weldSent then
            watching[wire(heldId)] = kept({ comp = held, untilT = now() + WATCH_SECONDS, still = 0, own = true })
        end
        if heldId and held:IsValid() then sendLevels(held, wire(heldId)) end
        log("släppt id %s, svetsad %s", tostring(heldId), tostring(weldSent))
        held, heldId = nil, nil
    end
    if held and not comp and heldId and not weldSent and held:IsValid() then
        local okW, welded = pcall(function() return StaticFindObject(MISC):IsPrimitiveWelded(held) end)
        if okW and welded then
            weldSent = true
            local okS, errS = pcall(sendWeld, held, heldId)
            if not okS then log("svets-fel: %s", tostring(errS)) end
        end
    end
    -- Sent from the frame hook (M.frame); here only when that has stopped.
    if held and heldId and held:IsValid() and now() - lastHeldSent > 0.1 then
        lastHeldSent = now()
        sendProp(wire(heldId), held)
    end

    if #detached > 0 then
        local list = detached
        detached = {}
        for _, d in ipairs(list) do
            local okR, errR = pcall(reweld, d, comp)
            if not okR then log("återsvetsning: %s", tostring(errR)) end
        end
    end

    for id, rem in pairs(remote) do
        if now() - rem.lastUpdate > REMOTE_TIMEOUT then
            M.takeOver(id)
        end
    end
    for id, w in pairs(watching) do
        local okW, err = pcall(watchTick, id, w)
        if not okW then watching[id] = nil log("bevakning %s: %s", id, tostring(err)) end
    end
end

-- Test bench helper: the item shown by some loaded dynamic mesh actor.
-- A pose that arrives after the item went at its owner found another item
-- with the same new save id here (both games hand out the same ones) and
-- moved that (2026-11-16).
local goneAt = {}

-- Host, when the guest's world has settled: everything welded on the boat with its place,
-- what stands on the hull before what stands on that. Twice, as the guest's boat may
-- still be catching up at the first.
function M.sendDeck()
    DECK.passes = { now() + 3, now() + 20 }
end

function DECK.collect()
    local misc, list = StaticFindObject(MISC), {}
    for _, a in ipairs(FindAllOf("VoyageDynamicMeshActor") or {}) do
        pcall(function()
            local root = a:IsValid() and a.RootComponent
            local parent = alive.of(root) and root:GetAttachParent()
            if not alive.of(parent) or not misc:IsPrimitiveWelded(root) then return end
            local onHull = parent:GetFName():ToString() == "VehicleMesh"
            local powner = parent:GetOwner()
            if not onHull and not DECK.isThing(powner) then return end
            if not DECK.boatUnder(parent) then return end
            local pc, ppc = a:GetComponentByClass(StaticFindObject(PERSIST_CLASS)), powner:GetComponentByClass(StaticFindObject(PERSIST_CLASS))
            local id, pid = alive.of(pc) and idOf(pc), alive.of(ppc) and idOf(ppc)
            if not id or not pid then return end
            local l, q = DECK.relative(root, parent)
            list[#list + 1] = { onHull and 0 or 1, wire(id), wire(pid), parent:GetFName():ToString(),
                f1(l.X), f1(l.Y), f1(l.Z), f1(RotP(q)), f1(q.Yaw), f1(q.Roll) }
        end)
    end
    table.sort(list, function(x, y) return x[1] < y[1] end)
    return list
end

function DECK.tick()
    if DECK.passes[1] and now() >= DECK.passes[1] then
        table.remove(DECK.passes, 1)
        DECK.queue = DECK.collect()
        log("saker på däck: %d lägen skickas till gästen", #DECK.queue)
    end
    for _ = 1, math.min(DECK.PER_TICK, #DECK.queue) do
        local e = table.remove(DECK.queue, 1)
        net.send("deckat", table.unpack(e, 2))
    end
end

local function nearestByPlace(cls, x, y, z)
    local best, bestD = nil, math.huge
    for _, a in ipairs(FindAllOf(cls) or {}) do
        if a:IsValid() then
            local l = a:K2_GetActorLocation()
            local d = (l.X - x) ^ 2 + (l.Y - y) ^ 2 + (l.Z - z) ^ 2
            if d < bestD then best, bestD = a, d end
        end
    end
    return best, math.sqrt(bestD)
end

-- The peer's item under a bare id: kept if ours with that id is the same item,
-- else the nearest actor of the class with that item within IDENT_RADIUS, paired
-- with the peer's id; nothing (nil) if there is none, so a wrong one is never used.
-- Physics moved a few pieces metres apart in the bench (median 3 m), most stayed
-- within centimetres.
local IDENT_RADIUS = 300
-- Items without a save id are made when an area first loads, and each game's physics
-- settles them on its own: a barrel lay 2-4 m from the other game's (bench 2026-12-17).
local IDENT_RADIUS_ZERO = 1500
-- An extender does not roll: a guest's own extender without an id, taken away, removed
-- the host's saved extenders 7 and 14 m off with their cables (player log 2026-12-22).
-- Nor does any other module: a battery the host built and took away before it had an id
-- removed the guest's own built-in boat battery 14.6 m off (report 20261226-184850-5643).
local IDENT_RADIUS_MODULE = 100
local function resolveIdent(id, pc, tag, x, y, z, quiet)
    local className, item = (tag or ""):match("^@([^@]+)@(.+)$")
    x, y, z = tonumber(x), tonumber(y), tonumber(z)
    if not (className and item and x and y and z) then return pc end
    local owner = alive.of(pc) and pc:GetOwner()
    if alive.of(owner) and itemName(owner) == item then return pc end
    -- Cables are paired by power.lua through their ends; a guess by place took a
    -- real cable 7 m from the peer's copy without an id (2026-12-20).
    if isZero(id) and className:find("ModuleCable", 1, true) then
        if not quiet then log("id 0: %s (%s) paras inte på plats", item, className) end
        return nil
    end
    local radius = isZero(id) and IDENT_RADIUS_ZERO or IDENT_RADIUS
    if isZero(id) and (className:find("BP_Cable_Extender", 1, true) or className:find("^BP_Module_")) then
        radius = IDENT_RADIUS_MODULE
    end
    local best, bestD = nil, radius * radius
    local nearD = math.huge
    for _, a in ipairs(FindAllOf(className) or {}) do
        if alive.of(a) then
            local l = a:K2_GetActorLocation()
            local d = (l.X - x) ^ 2 + (l.Y - y) ^ 2 + (l.Z - z) ^ 2
            if d < nearD and itemName(a) == item then nearD = d end
            if d < bestD then
                local apc = a:GetComponentByClass(StaticFindObject(PERSIST_CLASS))
                local aid = alive.of(apc) and idOf(apc)
                local free = aid and not pairedLocal[aid] and not ownNew[aid]
                -- A placed level actor has the same path id in both games, so the peer's
                -- thing without one is never it: a guest's extender being built went as
                -- id 0 and took the host's saved extender 8 m off, with its cables (20/12).
                if free and isZero(id) and (aid:find("_UAID_", 1, true) or a:GetFullName():find("LevelInstance", 1, true)) then free = false end
                -- Ours without an id: the peer's may have got one when something bumped it.
                if alive.of(apc) and (free or not aid) and itemName(a) == item then
                    best, bestD = apc, d
                end
            end
        end
    end
    if not best then
        if not quiet then
            log("id %s: %s finns inte här inom %d cm (%s med id:t, närmaste %s)", id, item, radius,
                alive.of(owner) and tostring(itemName(owner)) or "inget",
                nearD < math.huge and string.format("%.0f cm", math.sqrt(nearD)) or "ingen")
        end
        if id ~= "0" then identNone[id] = true end
        return nil
    end
    local bid = idOf(best)
    if id ~= "0" and bid then
        identNone[id] = nil
        M.alias(id, bid, best)
    elseif id ~= "0" then
        -- The other game's carry id for a thing without a save id here too.
        identNone[id] = nil
        aliased[id] = best
        pcall(function() M.zeroPaired[best:GetOwner():GetAddress()] = true end)
    end
    log("id %s: %s är %s här (%.0f cm från den andras plats)", id, item, tostring(bid), math.sqrt(bestD))
    return best
end

-- The boat's own cable sockets hang on its built-in battery and tank. With the module
-- gone they hung on nothing, and the boat sailed away from them with the cables still
-- plugged in, stretched for a kilometre (report 20261226-184850-5643).
local function keepSockets(owner)
    local parent = owner:GetAttachParentActor()
    if not alive.of(parent) then return end
    local list, n = {}, 0
    owner:GetAttachedActors(list, true, false)
    for _, e in ipairs(list) do
        local okG, a = pcall(function() return e:get() end)
        a = (okG and a) or e
        if alive.of(a) and a:GetClass():GetFName():ToString():find("AttachmentVirtualSocketActor", 1, true) then
            a:K2_AttachToActor(parent, FName("None"), 1, 1, 1, false)
            n = n + 1
        end
    end
    if n > 0 then log("%d uttag på %s hängs om på %s", n, owner:GetFName():ToString(), parent:GetFName():ToString()) end
end
M.keepSockets = keepSockets

-- Returns true when the thing was removed here or needs nothing more, false when it
-- was not found (then it waits in pendingGone).
local function handleGone(id, msg, retry)
    goneAt[id] = now()
    if retry then identNone[id] = nil end
    local pc = id ~= "0" and findById(id) or nil
    if msg and (msg[4] or ""):sub(1, 1) == "@" then
        pc = resolveIdent(id, pc, msg[4], msg[5], msg[6], msg[7], retry)
    end
    local owner = pc and pc:GetOwner()
    local cls = msg and msg[4]
    if not (owner and owner:IsValid()) and cls and BY_PLACE[cls] and tonumber(msg[7]) then
        local a, d = nearestByPlace(cls, tonumber(msg[5]), tonumber(msg[6]), tonumber(msg[7]))
        if a and d > PLACE_RADIUS then
            if not retry then log("borta %s: ingen %s på platsen, närmaste %.0f cm bort", id, cls, d) end
        elseif a then
            local apc = a:GetComponentByClass(StaticFindObject(PERSIST_CLASS))
            local aid = apc and apc:IsValid() and idOf(apc)
            if aid then removedByPeer[aid] = true end
            log("tar bort %s på platsen (%.0f cm, id %s här, %s där)", a:GetFullName(), d, tostring(aid), id)
            require("persist").destroy(a)
            return true
        end
    end
    if not (owner and owner:IsValid()) then
        if retry then return false end
        if M.missingGoneHook and id ~= "0" then pcall(M.missingGoneHook, id) end
        log("borta-meddelande för %s, finns inte här, väntar tills det laddas", id)
        return false
    end
    local okH, heldNow = pcall(function()
        local grab = localPC().Pawn:GetComponentByClass(StaticFindObject(GRAB_CLASS))
        local comp = grab.GrabbedComponent:Get()
        return comp and comp:IsValid() and comp:GetOwner():GetAddress() == owner:GetAddress()
    end)
    if okH and heldNow then
        log("borta-meddelande för %s ignoreras, jag håller den", id)
        if M.heldGoneHook then pcall(M.heldGoneHook, owner) end
        return true
    end
    if M.goneHook and M.goneHook(owner, id) then return true end
    -- The bench world lost its boat on 2026-11-15 without a known cause.
    if owner:GetClass():GetFName():ToString():find("Boat", 1, true) then
        log("borta-meddelande för båten %s (id %s) ignoreras", owner:GetFullName(), id)
        return true
    end
    local ownId = idOf(pc)
    if ownId then removedByPeer[ownId] = true else removedZero[owner:GetAddress()] = true end
    remote[id] = nil
    hiddenOutput[owner:GetAddress()] = nil
    -- A mine shot in the other game blows up here too, with its own sound and blast
    -- (user 2026-12-17: it only vanished). The loot it leaves is matched by ocean.lua.
    if owner:GetClass():GetFName():ToString():find("^BP_SeaMine") then
        local okD, errD = pcall(function() owner:Detonate() end)
        log("mina %s (id %s) sprängs som hos den andra: %s", owner:GetFullName(), id, okD and "ok" or tostring(errD))
        if okD then return true end
    end
    local okS, errS = pcall(keepSockets, owner)
    if not okS then log("uttag hängs om: %s", tostring(errS)) end
    log("tar bort %s (id %s): %s", owner:GetFullName(), id, require("persist").destroy(owner))
    return true
end

-- Removals the other player made where this game had nothing loaded (the host 26 m
-- off on another level of the quay, or far away) wait here and are tried again while
-- this player is near their place; the host keeps them with the world, so they reach
-- its save even after a restart (user 2026-12-17: whatever one player does must reach
-- the other wherever it is).
local pendingGone = {}       -- { id, f = { msg[4..7] }, misses, tries }
local pendingNext, pendingFor = 0, nil
local PENDING_EVERY = 5
local PENDING_LOADED = 15000  -- cm: farther than this the place is not loaded here
local PENDING_NEAR = 3000     -- cm: this close, a miss means it is not here at all
local PENDING_MISSES = 3
local PENDING_BARE_TRIES = 360  -- without a place: given up after half an hour

local function pendingPath()
    local world = require("lobby").home()
    return M.isHost and world and M.ioName and ("ue4ss/Mods/CoopSync/io/" .. M.ioName .. "/borta_" .. world .. ".txt")
end

local function savePending()
    local path = pendingPath()
    if not path then return end
    local f = io.open(path, "w")
    if not f then return end
    for _, e in ipairs(pendingGone) do
        if tonumber(e.f[4]) then
            local row = { e.id, e.f[1], e.f[2], e.f[3], e.f[4] }
            if e.move then for _, v in ipairs(e.move) do row[#row + 1] = v end end
            f:write(table.concat(row, "\t"), "\n")
        end
    end
    f:close()
end

local function placeOf(e) return tonumber(e.f[2]), tonumber(e.f[3]), tonumber(e.f[4]) end

local ensureLoaded, applyMove
local function addPending(id, msg)
    if isPreview(id, (msg[4] or ""):match("^@([^@]+)@")) then return end
    ensureLoaded()
    local e = { id = id, f = { msg[4], msg[5], msg[6], msg[7] }, misses = 0, tries = 0 }
    for _, o in ipairs(pendingGone) do
        if o.id == e.id and o.f[1] == e.f[1] and o.f[2] == e.f[2] and o.f[3] == e.f[3] then return end
    end
    pendingGone[#pendingGone + 1] = e
    if tonumber(e.f[4]) then savePending() end
end

local function loadPending()
    pendingFor = require("lobby").home()
    local path = pendingPath()
    local f = path and io.open(path, "r")
    if not f then return end
    local n = 0
    for line in f:lines() do
        local parts = {}
        for v in (line .. "\t"):gmatch("([^\t]*)\t") do parts[#parts + 1] = v end
        if #parts >= 5 then
            local e = { id = parts[1], f = { parts[2], parts[3], parts[4], parts[5] }, misses = 0, tries = 0 }
            if #parts >= 11 then e.move = { parts[6], parts[7], parts[8], parts[9], parts[10], parts[11] } end
            if not isPreview(e.id, (e.f[1] or ""):match("^@([^@]+)@")) then
                pendingGone[#pendingGone + 1] = e
                n = n + 1
            end
        end
    end
    f:close()
    log("borta: %d väntande borttagningar från förra gången (%s)", n, path)
end

-- A thing the other player carried off and set down where this game had nothing
-- loaded: put at its last pose once it is found here (user 2026-12-17).
-- e.f = { ident tag, x, y, z } where it was picked up, e.move = { x, y, z, pitch, yaw, roll }.
function applyMove(e)
    local pc = e.id ~= "0" and findById(e.id) or nil
    if (e.f[1] or ""):sub(1, 1) == "@" then pc = resolveIdent(e.id, pc, e.f[1], e.f[2], e.f[3], e.f[4], true) end
    local owner = alive.of(pc) and pc:GetOwner()
    if not alive.of(owner) then return false end
    local m = e.move
    owner:K2_SetActorLocationAndRotation({ X = tonumber(m[1]), Y = tonumber(m[2]), Z = tonumber(m[3]) },
        Rot(tonumber(m[4]), tonumber(m[5]), tonumber(m[6])), false, {}, true)
    return true
end

function M.addPendingMove(id, pose)
    ensureLoaded()
    local tag = (pose[12] or ""):sub(1, 1) == "@" and pose[12] or "-"
    local e = { id = id, f = { tag, pose[13] or pose[4], pose[14] or pose[5], pose[15] or pose[6] }, misses = 0, tries = 0,
        move = { pose[4], pose[5], pose[6], pose[7], pose[8], pose[9] } }
    for i = #pendingGone, 1, -1 do
        if pendingGone[i].id == id and pendingGone[i].move then table.remove(pendingGone, i) end
    end
    pendingGone[#pendingGone + 1] = e
    log("flytt: %s saknas här, väntar tills det laddas", id)
    savePending()
end

function ensureLoaded()
    if M.isHost and pendingFor ~= require("lobby").home() then
        pendingGone = {}
        loadPending()
    end
end

function retryPending()
    ensureLoaded()
    if #pendingGone == 0 then return end
    -- One a tick: 25 of them at once took 100 ms every 5 s (user 2026-12-22, the
    -- guest had looted scrap the host had not loaded).
    pendingNext = pendingNext > 1 and pendingNext - 1 or #pendingGone
    local due = pendingGone[pendingNext]
    if not due then pendingNext = 0 return end
    if now() - (due.at or -100) < PENDING_EVERY then return end
    due.at = now()
    local okP, me = pcall(function() return localPC().Pawn:K2_GetActorLocation() end)
    if not (okP and me) then return end
    local changed = false
    for i = pendingNext, pendingNext do
        local e = pendingGone[i]
        local x, y, z = placeOf(e)
        local d = x and math.sqrt((me.X - x) ^ 2 + (me.Y - y) ^ 2 + (me.Z - z) ^ 2)
        if not d or d < PENDING_LOADED then
            local msg = { "gone", "", e.id, e.f[1], e.f[2], e.f[3], e.f[4] }
            local okG, done
            if e.move then
                okG, done = pcall(applyMove, e)
            else
                okG, done = pcall(handleGone, e.id, msg, true)
            end
            e.tries = e.tries + 1
            if okG and done then
                log("%s: väntande %s (%s) %s nu", e.move and "flytt" or "borta", e.id, tostring(e.f[1]), e.move and "flyttad" or "borttagen")
                table.remove(pendingGone, i)
                changed = true
            elseif d and d < PENDING_NEAR then
                e.misses = e.misses + 1
                if e.misses >= PENDING_MISSES then
                    log("borta: väntande %s (%s) finns inte på platsen, ges upp", e.id, tostring(e.f[1]))
                    table.remove(pendingGone, i)
                    changed = true
                end
            elseif not d and e.tries >= PENDING_BARE_TRIES then
                table.remove(pendingGone, i)
            end
        end
    end
    if changed then savePending() end
end

local function componentNamed(actor, name)
    local comps = actor:K2_GetComponentsByClass(StaticFindObject("/Script/Engine.PrimitiveComponent"))
    for _, e in ipairs(comps or {}) do
        local c = e
        pcall(function() c = e:get() end)
        local ok, n = pcall(function() return c:GetFName():ToString() end)
        if ok and n == name then return c end
    end
end

local function handleWeld(msg)
    local id, pid, compName = msg[3], msg[4], msg[5]
    local pc = findById(id)
    local owner = pc and pc:GetOwner()
    local root = owner and owner:IsValid() and owner.RootComponent
    local powner
    if pid:sub(1, 2) == "p/" then
        powner = StaticFindObject(pid:sub(2))
    else
        local ppc = findById(pid)
        powner = ppc and ppc:GetOwner()
    end
    if onPlayerBody(powner) then log("svetsning %s på en spelare, ignoreras", id) return end
    local parent = powner and powner:IsValid() and componentNamed(powner, compName)
    if not (alive.of(root) and alive.of(parent)) then
        if not alive.of(root) then noteEarly(id, "weld", msg) end
        log("svetsning %s på %s/%s: hittar inte %s", id, pid, compName, alive.of(root) and "föräldern" or "föremålet")
        return
    end
    remote[id] = nil
    local kml = StaticFindObject(KML)
    local loc = { X = tonumber(msg[6]), Y = tonumber(msg[7]), Z = tonumber(msg[8]) }
    local rot = Rot(tonumber(msg[9]), tonumber(msg[10]), tonumber(msg[11]))
    -- Never WeldPrimitive(crate, hull): it welded the boat into the crate and
    -- the guest fell through the whole boat.
    pcall(function() root:SetSimulatePhysics(false) end)
    root:K2_SetWorldLocationAndRotation(kml:TransformLocation(parent:K2_GetComponentToWorld(), loc),
        kml:ComposeRotators(rot, parent:K2_GetComponentRotation()), false, {}, true)
    boxQuiet[root:GetAddress()] = now() + 2
    local attached, welded = weldInto(root, parent)
    log("svetsar %s på %s/%s: fäst %s, svetsad %s, %s", id, powner:GetFullName(), compName, tostring(attached), tostring(welded), physState(root))
    revealOutput(owner, "svetsad hos den andra")
end

local function lerp(a, b, k) return a + (b - a) * k end
local function lerpAngle(a, b, k) return a + ((b - a + 180) % 360 - 180) * k end

-- The pose to show at time t, in the boat's frame when it is on one.
current = function(rem, t)
    local to, from = rem.to, rem.from
    if not from then return to end
    local k = math.max(math.min((t - rem.lastUpdate) / rem.span, 1), 0)
    return {
        loc = { X = lerp(from.loc.X, to.loc.X, k), Y = lerp(from.loc.Y, to.loc.Y, k), Z = lerp(from.loc.Z, to.loc.Z, k) },
        rot = Rot(lerpAngle(RotP(from.rot), RotP(to.rot), k), lerpAngle(from.rot.Yaw, to.rot.Yaw, k), lerpAngle(from.rot.Roll, to.rot.Roll, k)),
    }
end

-- Poses stamped with the sender's clock are played back RENDER_DELAY late,
-- between the two around that time (like the puppet and the boat), so the
-- arrival jitter of the file queue and the network never shows. Messages
-- without a stamp (tests, drops.lua) use the eased pose above.
local RENDER_DELAY, MAX_EXTRAPOLATE = 0.12, 0.2
local stampOffset

local function stamped(rem, t)
    local buf = rem.buf
    local n = buf and #buf or 0
    if n == 0 or not stampOffset then return nil end
    local renderT = t - stampOffset - RENDER_DELAY
    for i = n - 1, 1, -1 do
        local a, b = buf[i], buf[i + 1]
        if a.st <= renderT and renderT <= b.st then
            local k = (renderT - a.st) / math.max(b.st - a.st, 0.001)
            return {
                loc = { X = lerp(a.loc.X, b.loc.X, k), Y = lerp(a.loc.Y, b.loc.Y, k), Z = lerp(a.loc.Z, b.loc.Z, k) },
                rot = Rot(lerpAngle(RotP(a.rot), RotP(b.rot), k), lerpAngle(a.rot.Yaw, b.rot.Yaw, k), lerpAngle(a.rot.Roll, b.rot.Roll, k)),
            }
        end
    end
    local last = buf[n]
    if n >= 2 and renderT > last.st then
        local prev = buf[n - 1]
        local k = 1 + math.min(renderT - last.st, MAX_EXTRAPOLATE) / math.max(last.st - prev.st, 0.001)
        return { loc = { X = lerp(prev.loc.X, last.loc.X, k), Y = lerp(prev.loc.Y, last.loc.Y, k), Z = lerp(prev.loc.Z, last.loc.Z, k) },
            rot = last.rot }
    end
    return renderT < buf[1].st and buf[1] or last
end

place = function(rem, t)
    -- Stamped poses by the frame's time: a frame is drawn for its own time (2026-12-06).
    local p = stamped(rem, require("boat").frameNow()) or current(rem, t)
    local boat = require("boat")
    local b = rem.boatKey and boat.find(rem.boatKey)
    local loc, rot = p.loc, p.rot
    if b then
        local kml = StaticFindObject(KML)
        -- Location and rotation only: a whole transform built from Lua may
        -- carry a broken scale, and a crate scaled to nothing fell through.
        loc, rot = kml:TransformLocation(b:GetTransform(), p.loc), kml:ComposeRotators(p.rot, b:K2_GetActorRotation())
    end
    -- The comp is the crate's root, so moving the actor moves it (without the
    -- hit result out parameter that leaks in UE4SS, see boat.moveActor).
    rem.owner = rem.owner or rem.comp:GetOwner()
    boat.moveActor(rem.owner, loc, rot)
end

-- Every frame (from boat.lua, after the boat has been placed), so a crate
-- moves with the boat between updates instead of being left behind.
function M.frame()
    local t = now()
    refreshHeld()
    catchFallingBoxes()
    if held and heldId and t - lastHeldSent >= HELD_INTERVAL then
        lastHeldSent = t
        -- In the frame hook the crate is where the previous frame left it, like the pawn.
        pcall(function() if held:IsValid() then sendProp(wire(heldId), held, require("boat").prevFrameNow()) end end)
    end
    for id, rem in pairs(remote) do
        if rem.to and t >= (rem.lastUpdate or 0) then
            local ok = pcall(function()
                if alive.of(rem.comp) then place(rem, t) else remote[id] = nil end
            end)
            if not ok then remote[id] = nil end
        end
    end
end

-- drops.lua: the copy of the peer's drop is linked; what came before it is applied.
function M.claimed(id)
    local e = early[id]
    early[id], missing[id] = nil, nil
    -- Gone before the copy existed: scraps from the guest's grinder were picked
    -- up in its game within a second, and the copies stayed here and came back
    -- to it as new loot (2026-11-24).
    if goneAt[id] and now() - goneAt[id] < 10 then
        local pc = findById(id)
        local owner = pc and pc:GetOwner()
        if owner and owner:IsValid() then
            removedByPeer[idOf(pc) or id] = true
            log("föremål %s: borta hos den andra innan kopian fanns, tas bort", id)
            require("persist").destroy(owner)
        end
        return
    end
    if not e or now() - e.t > EARLY_SECONDS then return end
    log("föremål %s: tillämpar det som kom före kopian (%s%s%s)", id, e.pose and "läge " or "",
        e.rest and "vila " or "", e.weld and "svetsning" or "")
    if e.pose then M.handle(e.pose) end
    if e.weld then handleWeld(e.weld) elseif e.rest then M.settle(id) end
end

local TOUCH = { prop = true, weld = true, onback = true, letgo = true, rest = true }
function M.handle(msg)
    if TOUCH[msg[1]] and next(M.seaJunk) then
        local pc = findById(msg[3])
        local id = pc and idOf(pc)
        if id then M.seaJunk[id] = nil end
    end
    if msg[1] == "deckat" then
        local ok, err = pcall(DECK.handle, msg)
        if not ok then log("sak på däck %s: %s", tostring(msg[3]), tostring(err)) end
        return true
    end
    if msg[1] == "gone" then
        -- BP_Actor_Recycler_C is the dismantle tool's own helper, made with a fresh save
        -- id in the cutting game only (bench 2026-12-17: the same id came up at the host
        -- and the guest minutes apart); the item it took apart goes as its own message.
        if not handleGone(msg[3], msg) and not BY_PLACE[msg[4] or ""] then addPending(msg[3], msg) end
        return true
    end
    if msg[1] == "weld" then handleWeld(msg) return true end
    if msg[1] == "rest" then
        if not remote[msg[3]] and not findById(msg[3]) then
            noteEarly(msg[3], "rest", true)
            local e = early[msg[3]]
            if e and e.pose then M.addPendingMove(msg[3], e.pose) end
        end
        M.settle(msg[3])
        return true
    end
    if msg[1] == "letgo" then
        local rem = remote[msg[3]]
        if rem then rem.throw = { X = tonumber(msg[4]) or 0, Y = tonumber(msg[5]) or 0, Z = tonumber(msg[6]) or 0 } end
        M.takeOver(msg[3])
        return true
    end
    if msg[1] == "lvl" then
        local pc = findById(msg[3])
        local owner = pc and pc:GetOwner()
        local m = owner and owner:IsValid() and owner:GetComponentByClass(StaticFindObject(MODULE_CLASS))
        if not (m and m:IsValid()) then log("nivå för %s: ingen modul här", msg[3]) return true end
        local done = {}
        for ts, ws in (msg[4] or ""):gmatch("(%d+)=([%-%d%.]+)") do
            local t, want = tonumber(ts), tonumber(ws)
            local cur = m:GetTotalResourcesAmountForType(t)
            -- AddResource takes a negative amount exactly (RemoveResource lagged, arkiv).
            if math.abs(want - cur) > 0.01 then m:AddResource(t, want - cur) end
            done[#done + 1] = string.format("%d: %.1f -> %.1f", t, cur, m:GetTotalResourcesAmountForType(t))
        end
        log("nivå för %s satt (%s)", msg[3], table.concat(done, ", "))
        return true
    end
    if msg[1] == "onback" then
        local pc = findById(msg[3])
        local owner = pc and pc:GetOwner()
        if owner and owner:IsValid() then
            remote[msg[3]] = nil
            pcall(function() owner.RootComponent:SetSimulatePhysics(false) end)
            pcall(function() owner:SetActorEnableCollision(false) end)
            pcall(function() owner:SetActorHiddenInGame(true) end)
            hiddenOnBack[msg[3]] = true
            log("låda %s på den andras rygg, kopian dold", msg[3])
        end
        return true
    end
    if msg[1] ~= "prop" then return false end
    local id = msg[3]
    if hiddenOnBack[id] then
        hiddenOnBack[id] = nil
        pcall(function()
            local owner = findById(id):GetOwner()
            owner:SetActorHiddenInGame(false)
        end)
        log("låda %s av den andras rygg, kopian syns igen", id)
    end
    local rem = remote[id]
    if rem and not alive.of(rem.comp) then rem, remote[id] = nil, nil end
    if not rem and goneAt[id] and now() - goneAt[id] < 10 then return true end
    if not rem then
        local pc = findById(id)
        if (msg[12] or ""):sub(1, 1) == "@" then pc = resolveIdent(id, pc, msg[12], msg[13], msg[14], msg[15]) end
        local owner = alive.of(pc) and pc:GetOwner()
        local root = alive.of(owner) and owner.RootComponent
        if not alive.of(root) then
            noteEarly(id, "pose", msg)
            if not missing[id] then missing[id] = true log("föremål %s saknas här", id) end
            return true
        end
        -- A welded crate is attached to what it sat on; lifting it unwelds.
        pcall(function()
            local pa = root:GetAttachParent()
            if pa and pa:IsValid() then root:K2_DetachFromComponent(1, 1, 1, false) end
        end)
        pcall(function() root:SetSimulatePhysics(false) end)
        -- Moved by teleport through the boat it shoved the boat; no collision
        -- while the other player carries it.
        pcall(function() owner:SetActorEnableCollision(false) end)
        rem = kept({ comp = root })
        remote[id] = rem
        log("tar emot föremål %s: %s", id, owner:GetFullName())
    end
    local t = now()
    local loc = { X = tonumber(msg[4]), Y = tonumber(msg[5]), Z = tonumber(msg[6]) }
    local rot = Rot(tonumber(msg[7]), tonumber(msg[8]), tonumber(msg[9]))
    local key = msg[10] ~= "" and msg[10] or nil
    local st = tonumber(msg[11])
    if st then
        local off = t - st
        -- The smallest offset has the least delay; a much larger one means
        -- the other game restarted.
        if not stampOffset or off < stampOffset or off - stampOffset > 1 then stampOffset = off end
        if not rem.buf or rem.boatKey ~= key then rem.buf = {} end
        rem.buf[#rem.buf + 1] = { st = st, loc = loc, rot = rot }
        if #rem.buf > 20 then table.remove(rem.buf, 1) end
    else
        rem.buf = nil
    end
    -- Eased from where it is shown now towards the new pose over the time
    -- between the last two updates.
    rem.from = rem.to and rem.boatKey == key and current(rem, t) or nil
    rem.span = math.min(math.max(t - (rem.lastUpdate or t), 0.02), 0.2)
    rem.to, rem.boatKey, rem.lastUpdate = { loc = loc, rot = rot }, key, t
    place(rem, t)
    return true
end

-- The player who carried these on the back is gone: their copies stood hidden here, out of
-- reach with what was in them. By their old names, so before the pairings are forgotten.
function M.showBacks()
    for id in pairs(hiddenOnBack) do
        local ok, err = pcall(function()
            local pc = findById(id)
            local owner = alive.of(pc) and pc:GetOwner()
            if not alive.of(owner) then return end
            owner:SetActorHiddenInGame(false)
            owner:SetActorEnableCollision(true)
            local root = owner.RootComponent
            if not alive.of(root:GetAttachParent()) then M.physicsOrWait(root, "låda " .. id) end
            log("låda %s: den som bar den är borta, kopian syns igen", id)
        end)
        if not ok then log("låda %s gick inte att visa igen: %s", id, tostring(err)) end
    end
    hiddenOnBack = {}
end

-- The host sends its world to a guest that joins (again): the guest's world is the
-- save just made, where every thing carries its plain save id. Marks of things made
-- here and pairings with the guest's ids from before the save named nothing in the
-- guest's new world: after the guest restarted, moved and scrapped things no longer
-- reached the other game in either direction (issue #4 point 5, 2026-12-05).
function M.peerJoined()
    M.showBacks()
    local n = 0
    for _ in pairs(ownNew) do n = n + 1 end
    for _ in pairs(toPeer) do n = n + 1 end
    aliased, pairedLocal, ownNew, toPeer, removedByPeer = native.heldMap(), {}, {}, {}, {}
    zeroHold = {}
    identLeft, identNone = {}, {}
    remote, missing, early = {}, {}, {}
    log("föremål: gästen får världen, %d egna märken och parningar glömda", n)
end

-- Guest: a thing that stands elsewhere than at the host is put back there. Left alone
-- while someone holds or moves it.
function DECK.handle(msg)
    local id = msg[3]
    if remote[id] or watching[id] or onBack[id] or (goneAt[id] and now() - goneAt[id] < 10) then return end
    local pc, ppc = findById(id), findById(msg[4])
    local owner, powner = pc and pc:GetOwner(), ppc and ppc:GetOwner()
    local root = alive.of(owner) and owner.RootComponent
    local parent = alive.of(powner) and componentNamed(powner, msg[5])
    if not (alive.of(root) and alive.of(parent)) then return end
    if alive.of(held) and held:GetAddress() == root:GetAddress() then return end
    local n = {}
    for i = 6, 11 do n[#n + 1] = tonumber(msg[i]) or 0 end
    local loc, rot = { X = n[1], Y = n[2], Z = n[3] }, Rot(n[4], n[5], n[6])
    local kml = StaticFindObject(KML)
    local l, q = DECK.relative(root, parent)
    local d = apart(l, loc)
    local u, w = kml:GetUpVector(q), kml:GetUpVector(rot)
    local f, g = kml:GetForwardVector(q), kml:GetForwardVector(rot)
    local same = u.X * w.X + u.Y * w.Y + u.Z * w.Z > DECK.UP and f.X * g.X + f.Y * g.Y + f.Z * g.Z > DECK.UP
    local pa = root:GetAttachParent()
    if d < DECK.CLOSE and same and alive.of(pa) then return end
    DECK.putBack(root, parent, loc, rot)
    boxQuiet[root:GetAddress()] = now() + 2
    fastenWithoutWeld(root, parent)
    log("sak %s stod %.0f cm fel mot värdens%s, tillbaka på plats", id, d, alive.of(pa) and "" or " och var lös")
end

-- A new world in the same game run (the guest following the host to another
-- world, a rejoin): ids, pairings and indexed components of the old world
-- must not carry over. A freed address with the same save id kept pointing at
-- the old, invalid component, and old pairings sent our ids as the peer's.
function M.reset()
    held, heldId, releasedAt, weldSent, lastHeldSent = nil, nil, nil, false, -100
    hiddenOnBack, remote, missing, early = {}, {}, {}, {}
    M.sentDrops, M.claimedPaths, M.seaJunk = {}, {}, {}
    M.farFrozen = {}
    persistComps, byId, indexed, indexedAs, lastScan = {}, native.heldMap(), {}, {}, -100
    aliased, pairedLocal, ownNew, toPeer, removedByPeer = native.heldMap(), {}, {}, {}, {}
    zeroHold = {}
    DECK.queue, DECK.passes, DECK.fastened, DECK.anySolid, DECK.solidAt = {}, {}, {}, false, -100
    detached, boundsCache, watching, lastReweld, onBack, goneAt = {}, {}, {}, {}, {}, {}
    hiddenOutput, identLeft, identNone, removedZero = {}, {}, {}, {}
    M.zeroIds, M.zeroPaired = {}, {}
    muteUntil, stampOffset, goneQueue, reloadWait = 0, nil, {}, {}
    PLAYED.at = {}
    pendingGone, pendingFor = {}, nil
    boxes, boxListAt, boxPollAt, boxSeen, boxQuiet = {}, -100, -100, {}, {}
    live, paused = false, false
end


-- sigsync.lua (meigrafd) tries modules it did not find again when this moves;
-- his props.lua counts finished index passes, which this one has not: every 5 s.
function M.passNo() return math.floor(os.clock() / 5) end

return M
