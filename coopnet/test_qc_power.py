"""power.lua, lamp.lua and repair.lua on a stand-in for the game: what one player does must not
be undone, lost or counted twice because of what the other did just before."""
import os

import pytest

lupa = pytest.importorskip("lupa.lua54")
SCRIPTS = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "mod", "CoopSync", "Scripts")

WORLD = r"""
T, sent, logs, later, world, lists, hooks, asked = 1000, {}, {}, {}, {}, {}, {}, {}
local addr = 0
function now() return T end
function at(x) return { X = x, Y = 0, Z = 0 } end
function name(n) return { ToString = function() return n end } end
FName, Rot = function(n) return n end, function(...) return { ... } end
-- An object of the game: what every one of them answers, and what the test gives it.
function obj(path, class, t)
    t = t or {}
    addr = addr + 16
    local a, live = addr, true
    local base = {
        IsValid = function() return live end,
        GetAddress = function() return a end,
        GetFullName = function() return "X " .. path end,
        GetFName = function() return name(path:match("[^%.:/]+$")) end,
        GetClass = function() return obj0(class or "/Script/X.X") end,
        K2_DestroyActor = function() live = false world[path] = nil end,
        K2_GetActorLocation = function(s) return s.pos or at(0) end,
        K2_GetComponentLocation = function(s) return s.pos or at(0) end,
        K2_SetWorldLocation = function(s, l) s.pos = l end,
        GetComponentByClass = function() end,
        K2_GetComponentsByClass = function() return {} end,
        GetAttachParentActor = function() end,
        IsA = function() return true end,
    }
    world[path] = setmetatable(t, { __index = base })
    return t
end
function obj0(path)
    return { IsValid = function() return true end, GetFullName = function() return "Class " .. path end,
        GetFName = function() return name(path:match("[^%.]+$")) end }
end
function StaticFindObject(p)
    if world[p] then return world[p] end
    asked[#asked + 1] = p
end
function FindObjects(_, kind) return lists[kind] or {} end
function RegisterHook(p, fn) hooks[p] = fn end
function LoadAsset() end
function ExecuteInGameThreadWithDelay(ms, fn) later[#later + 1] = { at = T + ms / 1000, fn = fn } end
console = function() end
net = { send = function(...) sent[#sent + 1] = table.concat({ ... }, "|") end }
function logline(f, ...) logs[#logs + 1] = string.format(f, ...) end
pawn = obj("/Game/M.M:PersistentLevel.Me_UAID_0", "/Game/C.BP_Me_C")
pawn.GetWorld = function() return obj0("/Game/M.M") end
pc = { Pawn = pawn, K2_GetComponentsByClass = function() return {} end }
function localPC() return pc end
byId = {}
props = { levelName = {}, wire = function(i) return i end, findById = function(i) return byId[i] end,
    suppressGone = function() end, alias = function() end }
package.loaded.native = { all = function(k) return lists[k] or {} end, first = function() end, hooks = function() return false end,
    hold = function(o) return o end, held = function(o) return o end, unhold = function() end, LIVE_BANNED = 0x30 }
package.loaded.log = setmetatable({ error = logline, debug = logline, warn = logline }, { __call = function(_, ...) logline(...) end })
package.loaded.levelmade = { nameOf = function() end, ask = function() end, find = function() end, pump = function() end,
    gone = function() return false end, reset = function() end, CLASS = "/Script/Voyage.B" }
package.loaded.anim = { mesh = function(p) return p end }
package.loaded.gear = {}
package.loaded.fornet = { ready = function() end }
package.loaded.boat = { list = function() return {} end, addFrame = function() end }
package.loaded.npc = { idOfCopy = function() end, actorOf = function() end }
package.loaded.vehicles = { isVehicle = function() return false end }
function count(text)
    local n = 0
    for _, l in ipairs(sent) do if l:sub(1, #text) == text then n = n + 1 end end
    return n
end
function run(seconds, tick)
    for _ = 1, math.floor(seconds * 20 + 0.5) do
        T = T + 0.05
        local due = later
        later = {}
        for _, l in ipairs(due) do if T >= l.at then l.fn() else later[#later + 1] = l end end
        tick()
    end
end
-- A module placed in the level with one socket, and its name on the wire.
function outlet(n, x)
    local path = "/Game/M.M:PersistentLevel.Outlet_UAID_" .. n
    local o = obj(path, "/Game/C.BP_Outlet_C")
    local s = obj(path .. ".S", "/Script/X.S", { pos = at(x) })
    s.GetOwner = function() return o end
    s.IsSocketConnected = function() return false end
    s.IsSocketConnectedOrHasCable = function() return s.taken or false end
    s.IsValidConnection = function() return true end
    o.K2_GetComponentsByClass = function() return { s } end
    return s, "p" .. path .. "#S"
end
CABLE = "/Game/C.BP_ModuleCable_Electric_C"
function cable(n, a, b, class, metres)
    local path = "/Game/M.M:PersistentLevel.Cable_" .. n
    local c = obj(path, class or CABLE, { inA = a, inB = b, SphereA = obj(path .. ".A"), SphereB = obj(path .. ".B"),
        ConnectorMeshA = "A", ConnectorMeshB = "B", MaxLength = 9000, ItemsConsumed = 0, CableParticles = {}, CableItem = pawn,
        Cable = { CableLength = (metres or 5) * 100, NumSegments = 9, Particles = {} } })
    c.GetSocket = function(s, conn) if conn == "A" then return s.inA end return s.inB end
    c.IsConnected = function() return true end
    c.AddSegments = function() end
    c.StartCableReelIn = function() return false end
    local save = obj(path .. ".Save", "/Script/X.P", { PersistentUniqueId = n })
    save.GetOwner = function() return c end
    c.GetComponentByClass = function() return save end
    byId[tostring(n)] = save
    return c, path
end
"""


def lua(host=True):
    """A new game with its player's power.lua running."""
    rt = lupa.LuaRuntime(encoding="utf-8", unpack_returned_tuples=True)
    rt.globals().read = lambda name: open(os.path.join(SCRIPTS, name + ".lua"), encoding="utf-8").read()
    rt.globals().host = host
    rt.execute(WORLD)
    rt.execute("""
        world["/Script/Voyage.VoyagePersistentActorComponent"] = obj0("/Script/Voyage.VoyagePersistentActorComponent")
        world["/Script/Voyage.ModulesConnectCable"] = obj0("/Script/Voyage.ModulesConnectCable")
        world[CABLE] = obj0(CABLE)
        function use(name) local m = load(read(name), name)() package.loaded[name] = m return m end
        lamp = use("lamp")
        power = use("power")
        power.init(net, logline, localPC, now, props, function(c) console(c) end, host, function() return nil end)
        function cableMsg(key, a, b, class)
            power.handle({ "cable", "1", key, class or CABLE, a, b, "9000.0", "500.0", "0", "", "", "", "0" })
        end
    """)
    return rt


REPAIR = """
    near = obj("/Game/M.M:PersistentLevel.Engine_UAID_1", "/Game/C.BP_Engine_C")
    durability = 40
    local m = obj("/Game/M.M:PersistentLevel.Engine_UAID_1.Module", "/Script/X.M")
    m.GetOwner = function() return near end
    m.GetDurability = function() return durability end
    m.GetMaxDurability = function() return 100 end
    m.IsBroken = function() return durability <= 0 end
    m.Repair = function(_, n) durability = math.min(100, durability + n) end
    m.Break = function(_, n) durability = math.max(0, durability - n) end
    near.GetComponentByClass = function() return m end
    lists.VoyageModuleComponent = { m }
    byId["7"] = { IsValid = function() return true end, GetOwner = function() return near end }
    repair = use("repair")
    repair.init(net, logline, localPC, now, props, { idOfActor = function() return "7" end })
    run(1, repair.tick)
"""


def test_own_repair_to_a_value_the_other_once_sent():
    rt = lua()
    rt.execute(REPAIR)
    assert rt.execute("""
        repair.handle({ "rep", "1", "7", "100.00" })
        run(1, repair.tick)
        local echoed = #sent
        durability = 0 run(5, repair.tick)
        local broke = count("rep|7|0.00")
        durability = 100 run(1, repair.tick)
        return echoed, broke, count("rep|7|100.00")
    """) == (0, 1, 1)


def test_own_break_to_a_value_the_other_once_sent():
    rt = lua()
    rt.execute(REPAIR)
    assert rt.execute("""
        durability = 100 run(1, repair.tick)
        repair.handle({ "rep", "1", "7", "0.00" })
        run(3, repair.tick)
        durability = 100 run(1, repair.tick)
        sent = {}
        durability = 0 run(1, repair.tick)
        return count("rep|7|0.00")
    """) == 1


def test_repair_that_settles_late_is_not_echoed():
    rt = lua()
    rt.execute(REPAIR)
    assert rt.execute("""
        world["/Game/M.M:PersistentLevel.Engine_UAID_1.Module"].Repair = function() later[#later + 1] = { at = T + 0.7, fn = function() durability = 100 end } end
        repair.handle({ "rep", "1", "7", "100.00" })
        run(3, repair.tick)
        return durability, #sent
    """) == (100, 0)


LAMP = """
    puppet = obj("/Game/M.M:PersistentLevel.Puppet_1", "/Game/C.BP_Me_C")
    function light(n)
        local path = "/Game/M.M:PersistentLevel.SpotLight_" .. n
        local l = obj(path .. ".L", "/Script/X.L")
        for _, f in ipairs({ "SetMobility", "SetIntensity", "SetOuterConeAngle", "SetInnerConeAngle", "SetAttenuationRadius", "SetLightColor" }) do l[f] = function() end end
        l.SetVisibility = function(_, on) l.on = on end
        local a = obj(path, "/Script/X.SpotLight", { LightComponent = l,
            RootComponent = { SetMobility = function() end, K2_SetRelativeLocationAndRotation = function() end } })
        a.K2_AttachToActor = function(s, p) s.parent = p end
        a.GetAttachParentActor = function(s) return s.parent end
        return a
    end
    made = 0
    console = function() made = made + 1 lists.SpotLight = { light(made) } end
    lamp.init(net, logline, localPC, now, function(c) console(c) end, function() return puppet end)
"""


def test_lamp_already_on_is_told_to_the_guest_who_joins():
    rt = lua()
    rt.execute(LAMP)
    assert rt.execute("""
        local holder = obj("/Game/M.M:PersistentLevel.Headlight_1", "/Game/C.BP_Headlight_C")
        holder.GetAttachParentActor = function() return pawn end
        local c = obj("/Game/M.M:PersistentLevel.Headlight_1.Light", "/Script/Engine.SpotLightComponent",
            { Intensity = 5, LightColor = { R = 1, G = 2, B = 3 } })
        c.GetOwner = function() return holder end
        c.IsVisible = function() return true end
        lists.PointLightComponent = { c }
        run(3, lamp.tick)
        local alone = count("lamp|1")
        power.handle({ "ready", "1" })
        run(3, lamp.tick)
        return alone, count("lamp|1")
    """) == (1, 2)


@pytest.mark.parametrize("light_goes_too", [False, True])
def test_lamp_follows_the_puppet_made_anew(light_goes_too):
    rt = lua()
    rt.execute(LAMP)
    rt.globals().gone = light_goes_too
    assert rt.execute("""
        lamp.handle({ "lamp", "1", "1", "5", "40", "20", "1000", "255", "255", "255", "SpotLight" })
        run(1, lamp.tick)
        local first = lists.SpotLight[1].parent == puppet
        puppet:K2_DestroyActor()
        lists.SpotLight[1].parent = nil
        if gone then lists.SpotLight[1]:K2_DestroyActor() lists.SpotLight = {} end
        puppet = obj("/Game/M.M:PersistentLevel.Puppet_2", "/Game/C.BP_Me_C")
        run(1, lamp.tick)
        local l = lists.SpotLight[1]
        return first, l and l.parent == puppet and l.LightComponent.on, made
    """) == (True, True, 2 if light_goes_too else 1)


SWITCH = """
    FN = "/Game/Blueprints/Modules/Utility/Switches/BP_Module_Generic_Switch.BP_Module_Generic_Switch_C:StateUpdated"
    obj(FN)
    function press(s, on)
        s.on = on
        hooks[FN]({ get = function() return s end }, nil, { get = function() return on end })
    end
    function switch(path, t)
        local s = obj(path, "/Game/C.BP_Switch_C", t)
        s.IsOn = function() return s.on end
        s.ToggleSwitch = function() press(s, not s.on) end
        s.TurnOFF = function() press(s, false) end
        return s
    end
    run(0.1, power.tick)
"""


def test_switch_turned_on_after_the_other_turned_it_off_stays_on():
    rt = lua()
    rt.execute(SWITCH)
    assert rt.execute("""
        local path = "/Game/M.M:PersistentLevel.Switch_UAID_1"
        local s = switch(path, { on = true })
        power.handle({ "switch", "1", "p" .. path, "0" })
        run(2, power.tick)
        local off = s.on
        press(s, true)
        run(3, power.tick)
        return off, s.on, count("switch|p" .. path .. "|1"), #sent
    """) == (False, True, 1, 1)


def test_switch_stuck_on_is_still_turned_off():
    rt = lua()
    rt.execute(SWITCH)
    assert rt.execute("""
        local path = "/Game/M.M:PersistentLevel.Switch_UAID_1"
        local s = switch(path, { on = true, ToggleSwitch = function() end })
        s.ToggleSwitch = function() end
        power.handle({ "switch", "1", "p" .. path, "0" })
        run(4, power.tick)
        return s.on, #sent
    """) == (False, 0)


def test_engine_with_two_buttons_stays_on_too():
    """One press moves both buttons and is sent once; the button the other player used counts as pressed too."""
    rt = lua()
    rt.execute(SWITCH)
    assert rt.execute("""
        local engine = obj("/Game/M.M:PersistentLevel.Engine_UAID_1", "/Game/C.BP_Engine_C")
        local comps, pair = {}, {}
        for i, n in ipairs({ "SwitchEngine", "SwitchEngine1" }) do
            local s = switch("/Game/M.M:PersistentLevel.Button_" .. i, { on = true })
            local comp = obj("/Game/M.M:PersistentLevel.Engine_UAID_1." .. n, "/Script/Engine.ChildActorComponent", { ChildActor = s })
            comp.GetOwner = function() return engine end
            s.RootComponent = { GetAttachParent = function() return comp end }
            s.GetComponentByClass = function() return { IsValid = function() return true end, PersistentUniqueId = 50 + i } end
            s.ToggleSwitch = function() local on = not s.on press(pair[2], on) press(pair[1], on) end
            s.TurnOFF = function() press(pair[2], false) press(pair[1], false) end
            comps[i], pair[i] = comp, s
        end
        engine.K2_GetComponentsByClass = function() return comps end
        local key = "cp/Game/M.M:PersistentLevel.Engine_UAID_1/SwitchEngine"
        power.handle({ "switch", "1", key, "0" })
        run(2, power.tick)
        local off = pair[1].on
        sent = {}
        press(pair[2], true) press(pair[1], true)
        run(3, power.tick)
        return off, pair[1].on, pair[2].on, #sent
    """) == (False, True, True, 1)


def test_old_retry_does_not_plug_in_what_the_other_unplugged():
    rt = lua()
    assert rt.execute("""
        local sa, a = outlet(1, 0)
        local sb, b = outlet(2, 200000)          -- not at its place yet: the cable waits for it
        local c = cable(5, sa, nil)
        sa.SetCableConnection = function(_, free) c.inB = free end
        run(4, power.tick)
        cableMsg("i5", a, b)
        run(0.5, power.tick)
        cableMsg("i5", a, "-")
        sb.pos = at(500)
        run(4, power.tick)
        return c.inA == sa, c.inB
    """) == (True, None)


def test_waiting_retry_still_plugs_in_what_is_wanted():
    rt = lua()
    assert rt.execute("""
        local sa, a = outlet(1, 0)
        local sb, b = outlet(2, 200000)
        local c = cable(5, sa, nil)
        sa.SetCableConnection = function(_, free) c.inB = free end
        run(4, power.tick)
        cableMsg("i5", a, b)
        sb.pos = at(500)
        run(4, power.tick)
        return c.inA == sa, c.inB == sb
    """) == (True, True)


@pytest.mark.parametrize("refund", [1.0, 0.25, 0.0])
def test_two_cables_taken_at_once_give_back_their_own_length(refund):
    rt = lua()
    rt.globals().refund = refund
    assert rt.execute("""
        local item = obj("/Game/D.DA_Cable", "/Script/X.Item")
        obj("/Script/Voyage.Default__VoyageInventoryUtils").FindItemForActor = function() return item end
        local have = 7
        local inv = obj("/Game/M.M:PersistentLevel.Me_UAID_0.Inv", "/Script/X.Inv")
        inv.GetNumItems = function() return have end
        inv.RemoveItem = function(_, _, n) have = have - n return n end
        pawn.K2_GetComponentsByClass = function() return { inv } end
        for i, metres in ipairs({ 8, 20 }) do
            local sa = outlet(i * 2, 0)
            local sb = outlet(i * 2 + 1, 500)
            local c = cable(i, sa, sb, nil, metres)
            sa.ReleaseSocketCable = function() c.inA = nil have = have + math.floor(metres * refund) end
            sb.ReleaseSocketCable = function() c.inB = nil end
            props.goneHook(c, tostring(i))
            run(1, function() end)
        end
        run(8, function() end)
        local given = 0
        for _, l in ipairs(sent) do given = given + tonumber(l:match("^give|.*|(%d+)$")) end
        return given, have
    """) == (28, 7)


def test_cables_taken_one_after_the_other_are_counted_apart():
    rt = lua()
    assert rt.execute("""
        local item = obj("/Game/D.DA_Cable", "/Script/X.Item")
        obj("/Script/Voyage.Default__VoyageInventoryUtils").FindItemForActor = function() return item end
        for i = 1, 2 do
            props.goneHook(cable(i, nil, nil, nil, 10 * i), tostring(i))
            run(4, function() end)
        end
        return table.concat(sent, " ")
    """) == "give|/Game/D.DA_Cable|10 give|/Game/D.DA_Cable|20"


SPAWN = """
    world["/Script/Voyage.Default__VoyageMiscBlueprintFunctionLibrary"] = obj("/Script/Voyage.Default__VoyageMiscBlueprintFunctionLibrary")
    run(4, power.tick)
"""


def test_host_takes_the_very_cable_it_made():
    rt = lua()
    rt.execute(SPAWN)
    assert rt.execute("""
        local _, a = outlet(1, 0)
        local _, b = outlet(2, 500)
        local own, want = cable(71)
        StaticFindObject("/Script/Voyage.Default__VoyageMiscBlueprintFunctionLibrary").SpawnRuntimeActorFromClass = function()
            local made
            made, want = cable(72)
            lists.ModulesConnectCable = { own, made }       -- the list is not in the order of making
            return made
        end
        cableMsg("ig9", a, b)
        run(1, power.tick)
        return power.copyOf.ig9 and power.copyOf.ig9.path == want
    """) is True


def test_guest_does_not_take_a_cable_of_another_kind_for_the_copy():
    rt = lua(host=False)
    rt.execute(SPAWN)
    assert rt.execute("""
        local _, a = outlet(1, 0)
        local _, b = outlet(2, 500)
        cableMsg("ih9", a, b)                               -- the summon gives nothing
        lists.ModulesConnectCable = { (cable(71, nil, nil, "/Game/C.BP_ModuleCable_Data_C")) }
        run(2, power.tick)
        local wrong = power.copyOf.ih9
        lists.ModulesConnectCable[2] = (cable(72, nil, nil, "/Game/C.BP_MODULECABLE_Electric_C"))
        run(1, power.tick)
        return wrong, power.copyOf.ih9 and power.copyOf.ih9.id
    """) == (None, "72")


def test_two_copies_asked_for_at_once_are_two_cables():
    rt = lua(host=False)
    rt.execute(SPAWN)
    assert rt.execute("""
        for i = 1, 2 do
            local _, a = outlet(i * 2, 0)
            local _, b = outlet(i * 2 + 1, 500)
            cableMsg("ih" .. i, a, b)
        end
        lists.ModulesConnectCable = { (cable(71)), (cable(72)) }
        run(2, power.tick)
        return power.copyOf.ih1.id, power.copyOf.ih2.id
    """) == ("71", "72")


# The copies power.lua has asked for and not found yet, as "one end | the other".
WAITING = """
    function inside(name)
        for i = 1, 60 do
            local n, v = debug.getupvalue(power.reset, i)
            if n == name then return v end
        end
    end
    function summoned()
        local s = {}
        for _, p in ipairs(inside("pendingCables")) do s[#s + 1] = p.sockA .. " | " .. p.sockB end
        return table.concat(s, ", ")
    end
"""


def test_cable_message_held_while_loading_does_not_replace_a_newer_one():
    rt = lua(host=False)
    rt.execute(WAITING)
    assert rt.execute("""
        run(20, power.tick)
        run(inside("baselineAt") + 58 - T, power.tick)       -- the load time is 60 s
        local _, a = outlet(1, 0)
        cableMsg("i5", a, "p/Game/M.M:PersistentLevel.Outlet_UAID_2#S")      -- not loaded here yet
        run(0.5, power.tick)
        outlet(2, 500)
        cableMsg("i5", a, "-")
        local first = summoned()
        run(3, power.tick)
        return first == a .. " | -", summoned() == first
    """) == (True, True)
