"""Vehicles, boat levers, ladders, hits, map markers and progress: the real Lua with a stand-in
for the game."""
import os

import pytest

lupa = pytest.importorskip("lupa.lua54")
SCRIPTS = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "mod", "CoopSync", "Scripts")

WORLD = r"""
T, sent, objects, clock = 100, {}, {}, 0
function now() return T end
function log() end
net = { send = function(...) sent[#sent + 1] = { ... } end }
function count(kind) local n = 0 for _, m in ipairs(sent) do if m[1] == kind then n = n + 1 end end return n end
function last(kind) for i = #sent, 1, -1 do if sent[i][1] == kind then return sent[i] end end end
local addr = 0
-- An object of the game: fields and functions given, the usual ones added.
function thing(path, o)
    o = o or {}
    addr = addr + 1
    local a = addr
    o.ok = true
    o.IsValid = function(s) return s.ok end
    o.GetAddress = function() return a end
    o.GetFullName = function() return "Thing " .. path end
    o.GetFName = function() return { ToString = function() return path:match("[^.]+$") end } end
    o.GetClass = function() return thing("class") end
    objects[path] = o
    return o
end
function StaticFindObject(p) return objects[p] end
function FindFirstOf(n) return objects[n] end
function FindAllOf(n) return objects[n .. "[]"] end
function FindObjects(_, n) return objects[n .. "[]"] end
function FName(s) return s end
function Rot(p, y, r) return { Pitch = p, Yaw = y, Roll = r } end
function RotP(r) return r.Pitch end
function LoadAsset() end
hooks = {}
function RegisterHook(p, fn) hooks[p] = fn end
function LoopInGameThreadWithDelay() end
function param(v) return { get = function() return v end, set = function(_, x) v = x end } end
-- A local of the module, reached through a function of it that uses it.
function upvalue(f, name, value)
    for i = 1, 255 do
        local n, v = debug.getupvalue(f, i)
        if n == nil then error("no upvalue " .. name) end
        if n == name then
            if value ~= nil then debug.setupvalue(f, i, value) end
            return v
        end
    end
end
"""

VEHICLES = r"""
function keyObj(id) return { IsValid = function() return true end, PersistentUniqueId = id } end
function vehicle(path, id, x)
    local a = thing(path)
    a.x, a.sim, a.interactive, a.IsPossessed = x, true, true, false
    a.IsA = function() return false end
    a.K2_GetActorLocation = function(s) return { X = s.x, Y = 0, Z = 0 } end
    a.K2_GetActorRotation = function() return Rot(0, 0, 0) end
    a.GetTransform = function(s) return s end
    a.GetComponentByClass = function(_, c) if c == "persist" then return keyObj(id) end end
    a.RootComponent = { IsValid = function() return true end, SetSimulatePhysics = function(_, v) a.sim = v end,
        WakeAllRigidBodies = function() end, IsSimulatingPhysics = function() return a.sim end }
    a.InteractiveObject = { SetInteractiveState = function(_, v) a.interactive = v end }
    a.K2_AttachToActor = function(s, b) s.on = b end
    a.K2_DetachFromActor = function(s) s.on = nil end
    return a
end
objects["/Script/Voyage.VoyagePersistentActorComponent"] = "persist"
objects["/Script/Engine.Default__KismetMathLibrary"] = {
    InverseTransformLocation = function(_, b, l) return { X = l.X - b.x, Y = l.Y, Z = l.Z } end,
    InverseTransformRotation = function(_, _, r) return r end,
    TransformLocation = function(_, b, l) return { X = l.X + b.x, Y = l.Y, Z = l.Z } end,
    TransformRotation = function(_, _, r) return r end }
ship = vehicle("W.Ship", 9, 0)
gyro = vehicle("W.Gyro", 5, 100)
-- boatAt is the bounds alone; deckBoat traces to what is under the place.
under, traces = "deck", 0
package.loaded.props = { wire = function(id) return id end, boatAt = function() return ship end,
    deckBoat = function() traces = traces + 1 return under ~= "quay" and ship or nil end }
package.loaded.native = { all = function(class) return class == "VoyageVehiclePawn" and { gyro } or {} end }
follows = false
boat = { find = function(k) if k == "id9" then return ship end end, peerControls = function() return follows end,
    moveActor = function(a, l) a.x = l.X placed = l end }
pawn = nil
function localPC() return { Pawn = pawn } end
"""


class Game:
    """A module of the mod in a game made of stand-ins."""

    def __init__(self, setup=""):
        self.lua = lupa.LuaRuntime(unpack_returned_tuples=True)
        self.lua.execute(WORLD)
        self.lua.execute(setup)

    def load(self, name):
        with open(os.path.join(SCRIPTS, name + ".lua"), encoding="utf-8") as f:
            self.lua.globals().src = f.read()
        self.mod = self.lua.execute("M = assert(load(src, '%s'))() return M" % name)
        return self

    def run(self, code):
        return self.lua.execute(code)

    def get(self, *msg):
        return self.mod.handle(self.lua.table_from(msg))

    def tick(self, seconds=0.0):
        self.lua.globals().T += seconds
        self.mod.tick()


def _vehicles():
    g = Game(VEHICLES).load("vehicles")
    g.run("M.init(net, log, localPC, now, boat) M.tick()")
    return g


def _veh(g, x=100, driving="1", st=None):
    t = g.run("return T")
    g.get("veh", "1", "v5", str(x), "0", "0", "0", "0", "0", driving, "%.3f" % (t if st is None else st))


def _free(g):
    return g.run("return gyro.sim and gyro.interactive and not gyro.IsPossessed")


# --- a driver who is gone


def test_a_vehicle_is_free_again_when_its_drivers_game_is_gone():
    g = _vehicles()
    _veh(g)
    assert g.run("return not gyro.sim and not gyro.interactive and gyro.IsPossessed")
    g.tick(5)
    assert not _free(g)
    g.tick(6)
    assert _free(g)


def test_a_driver_heard_again_after_a_stall_locks_it_again():
    g = _vehicles()
    _veh(g)
    g.tick(11)
    _veh(g)
    assert g.run("return not gyro.sim and not gyro.interactive and gyro.IsPossessed")


def test_a_guest_who_starts_over_sits_in_nothing():
    g = _vehicles()
    _veh(g)
    g.run("M.peerJoined()")
    assert _free(g)


def test_a_vehicle_the_guest_left_gets_its_physics_when_they_start_over():
    g = _vehicles()
    _veh(g)
    _veh(g, driving="0")
    assert not g.run("return gyro.sim")
    g.run("M.peerJoined()")
    assert _free(g)


# --- a vehicle beside the boat


def test_a_vehicle_on_the_quay_is_not_fastened_to_the_boat():
    g = _vehicles()
    g.run("under, follows = 'quay', true")
    for _ in range(100):
        g.tick(0.1)
    assert g.run("return gyro.on == nil and gyro.sim")
    assert g.run("return traces") == 1        # each trace leaks: not one a tick


def test_a_vehicle_on_deck_still_follows_the_boat():
    g = _vehicles()
    g.run("follows = true")
    g.tick(0.1)
    assert g.run("return gyro.on == ship and not gyro.sim")


def test_a_vehicle_moved_from_the_quay_onto_the_deck_is_looked_at_again():
    g = _vehicles()
    g.run("under, follows = 'quay', true")
    g.tick(0.1)
    g.run("under = 'deck' gyro.x = 500")
    g.tick(3)
    assert g.run("return gyro.on == ship")


# --- a game that started again


def test_a_vehicle_follows_a_driver_whose_clock_started_again():
    g = _vehicles()
    _veh(g, 100, st=900)
    g.run("T = T + 60")
    for i in range(10):
        _veh(g, 1000 + i * 100, st=5 + i * 0.1)
        g.run("T = T + 0.1")
    g.run("T = T - 0.05 M.frame()")
    assert g.run("return placed.X") == pytest.approx(1850)      # 0.1 s behind, between two messages


def _boat():
    g = Game("""
        package.loaded.hullguard = { init = function() end, reset = function() end, tick = function() end }
        package.loaded.UEHelpers = {}
        package.loaded.native = { all = function() return {} end }
        function localPC() end""").load("boat")
    g.run("M.init(net, log, localPC, now, true)")
    return g


def _state(g, x, st):
    g.seq = getattr(g, "seq", 0) + 1
    g.get("boat", str(g.seq), "id1", str(x), "0", "0", "0", "0", "0", "1", "0", "0", "0", "0", "1", "%.3f" % st)


def test_the_boat_takes_the_clock_of_a_guest_who_started_again():
    g = _boat()
    _state(g, 0, 900)
    g.run("T = T + 60")
    _state(g, 10, 5)
    assert g.run("return upvalue(M.handle, 'clockOffset').id1") == pytest.approx(155)


def test_a_late_message_does_not_move_the_boats_clock():
    g = _boat()
    _state(g, 0, 90)
    g.run("T = T + 0.5")
    _state(g, 10, 90.1)
    assert g.run("return upvalue(M.handle, 'clockOffset').id1") == pytest.approx(10)


# --- levers with two boats


@pytest.mark.parametrize("host, authority, does", [
    (False, "id1 = false", "send"),        # the guest steers one; nobody has steered the other
    (True, "id1 = true", "apply"),
    (True, "id1 = false", "send"),
    (False, "id1 = true", "apply"),
    (False, "", "apply"),                  # before anyone: the host's count
    (True, "", "send"),
])
def test_levers_with_a_second_boat_nobody_steers(host, authority, does):
    g = _boat()
    g.lua.globals().host = host
    g.run("""
        M.init(net, log, localPC, now, host)
        local gone = { IsValid = function() return false end }
        upvalue(M.tick, "scan", function() end)
        upvalue(M.tick, "orderTicks", function() end)
        upvalue(M.tick, "guardHull", function() end)
        upvalue(M.tick, "drivenKey", function() end)
        upvalue(M.tick, "sendControls", function() did = "send" end)
        upvalue(M.tick, "applyControls", function() did = "apply" end)
        upvalue(M.tick, "boats", { id1 = gone, id2 = gone })
        upvalue(M.tick, "peerAuthority", { %s })
        M.tick()""" % authority)
    assert g.run("return did") == does


# --- ladders


def _ladders():
    g = Game("""
        extended = 0
        function ladder()
            local l = thing("L.Ladder1", { IsExtended = false, IsExtending = false })
            l.Extend = function(s) extended = extended + 1 s.IsExtending = true end
            objects["BP_Ladder_Extendable_C[]"] = { l }
        end""").load("ladders")
    g.run("M.init(net, log)")
    return g


def test_a_ladder_extended_while_not_loaded_here_is_extended_later():
    g = _ladders()
    g.get("ladder", "1", "L.Ladder1")
    g.run("ladder() M.tick(100) M.tick(102) M.tick(120)")
    assert g.run("return extended") == 1 and g.run("return count('ladder')") == 0


def test_a_waiting_ladder_is_forgotten_with_its_world():
    g = _ladders()
    g.get("ladder", "1", "L.Ladder1")
    g.run("M.reset() ladder() M.tick(100)")
    assert g.run("return extended") == 0


# --- hits


def _npc():
    g = Game("""
        package.loaded.native = {}
        package.loaded.alone = { on = function() return false end }
        me = thing("W.Me")
        pc = thing("W.PC", { Pawn = me })
        function localPC() return pc end
        shark = thing("W.Shark")""").load("npc")
    g.run("""
        M.init(net, log, localPC, now, nil, false)
        for _, n in ipairs({ "scan", "mirror" }) do upvalue(M.tick, n, function() end) end
        M.checkWrecks, M.stopFire, M.sendDown, M.openPuppet = function() end, function() end, function() end, function() end
        M.tick()
        local hook = upvalue(M.tick, "hookDamage")
        upvalue(hook, "keyOfCopy", function(p) return p == "W.Shark" and "id7" or nil end)
        upvalue(hook, "tamed", { [shark:GetAddress()] = true })
        function hit(d)
            local p = param(d)
            hooks["/Script/Voyage.VoyageBaseCharacter:OnTakeAnyDamageHandler"](nil, param(shark), p, nil, param(pc), param(me))
            return p:get()
        end""")
    return g


def test_many_small_hits_on_a_creature_all_reach_the_host():
    g = _npc()
    for _ in range(80):
        assert g.run("return hit(0.04)") == 0      # the host deals it
        g.tick(1 / 80)
    g.tick(0.3)
    total = g.run("local s = 0 for _, m in ipairs(sent) do if m[1] == 'npchit' then s = s + tonumber(m[3]) end end return s")
    assert total == pytest.approx(3.2, abs=0.05)
    assert g.run("return count('npchit')") <= 7


def test_a_hit_from_the_old_world_is_not_sent():
    g = _npc()
    g.tick(1)
    g.run("hit(5) M.reset()")
    g.tick(1)
    assert g.run("return count('npchit')") == 0


def test_every_hit_on_an_egg_sack_counts():
    g = Game("""
        package.loaded.native = { heldMap = function() return {} end }
        package.loaded.alone = { on = function() return false end }
        thing("/Game/Blueprints/AI/Characters/BP_EggSack01.BP_EggSack01_C:ReceiveAnyDamage")
        sack = thing("W.Sack")""").load("swarms")
    g.run("""
        M.init(net, log, function() end, now, false, function() end)
        local scan = upvalue(M.tick, "guestScan")
        for _, n in ipairs({ "stopSpawners", "myPlace", "hookDeath", "centres" }) do upvalue(scan, n, function() end) end
        upvalue(scan, "keysAround", function() return {} end)
        upvalue(scan, "startedAt", T)
        scan({})
        local hook = hooks["/Game/Blueprints/AI/Characters/BP_EggSack01.BP_EggSack01_C:ReceiveAnyDamage"]
        for _ = 1, 3 do hook(param(sack), param(10)) end
        scan({}) scan({})""")
    assert g.run("return count('swe')") == 1 and float(g.run("return last('swe')[3]")) == 30


# --- map markers


def test_a_marker_the_other_player_removes_goes_wherever_it_stood():
    g = Game("""
        icons = { { id = "pin", X = 13.46, Y = -7.46 } }
        local s = thing("W.Icons")
        s.Icons = { ForEach = function(_, fn)
            for i, e in ipairs(icons) do fn(i, param({ IconId = { ToString = function() return e.id end }, Location = e })) end
        end }
        s.RemoveIcon = function(_, i) table.remove(icons, i + 1) end
        objects.VoyageMapIconSubsystem = s""").load("mapicons")
    g.run("M.init(net, log, now) M.tick()")
    g.get("icon", "1", "-", "pin", "13.5", "-7.5")
    assert g.run("return #icons") == 0
    g.tick(2)
    assert g.run("return count('icon')") == 0


# --- progress


def _prog():
    g = Game("""
        have = { a = true }
        local skills = {}
        for _, n in ipairs({ "a", "b", "c" }) do skills[#skills + 1] = thing("S." .. n) end
        objects["VoyageSkill[]"] = skills
        objects["/Script/Voyage.Default__VoyageGameplayBlueprintFunctionLibrary"] = { GetTotalExpRequired = function() return 0 end }
        local ps = thing("W.PS")
        ps.PlayerGameProgress = { PlayerData = {}, Enhancers = { ForEach = function() end } }
        ps.GetPlayerProgressPersistentData = function() return { Level = 1, exp = 0, LevelCapExp = 0 } end
        ps.HasSkill = function(_, s) return have[s:GetFullName():match("[^.]+$")] == true end
        ps.AddSkill = function(_, s) have[s:GetFullName():match("[^.]+$")] = true return true end
        local pc = thing("W.PC", { PlayerState = ps, GetInventoryComponent = function() end })
        function localPC() return pc end""").load("prog")
    g.run("M.init(net, log, localPC, now)")
    g.tick()
    return g


def test_a_skill_bought_as_the_others_progress_arrives_is_sent():
    g = _prog()
    g.run("have.b = true")
    g.get("prog", "1", "1", "0", "0", "S.a,S.c", "")
    g.tick(0.1)
    g.tick(3)
    assert g.run("return last('prog')[5]") == "S.a,S.b,S.c" and g.run("return count('prog')") == 2


def test_progress_from_the_other_alone_is_not_sent_back():
    g = _prog()
    g.get("prog", "1", "1", "0", "0", "S.a,S.c", "")
    g.tick(0.1)
    g.tick(3)
    assert g.run("return have.c") and g.run("return count('prog')") == 1
