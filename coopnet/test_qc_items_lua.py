"""boxes, peerinv, inv, props and drops.lua against a small stand-in for the game's inventories."""
import os

import pytest

lupa = pytest.importorskip("lupa")
SCRIPTS = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "mod", "CoopSync", "Scripts")

GAME = r"""
clock, logged, objects, spawned, crashed = 0, {}, {}, {}, false
local lastAddr, stamp, freed = 1000, 0, {}
local real = {}
-- The DLL's weak pointers, so native.lua answers for a freed object without touching it.
function CoopNativeHold(a) return a end
function CoopNativeAlive(a) return not freed[a] end
function CoopNativeDrop() end
function free(o) freed[o:GetAddress()] = true o.freed = true end

function new(t)
    lastAddr = lastAddr + 1
    local a = lastAddr
    t = t or {}
    function t:GetAddress() return a end
    function t:IsValid() if self.freed then crashed = true end return not self.freed and not self.gone end
    return t
end
function name(s) return { ToString = function() return s end } end
local function ref(v) return { get = function() return v end } end
function object(path, t)
    t = new(t)
    function t:GetFullName() return "Class " .. path end
    function t:GetFName() return name(path:match("[^%.]+$")) end
    objects[path] = t
    return t
end
StaticFindObject = function(p) objects[p] = objects[p] or new({ path = p }) return objects[p] end
LoadAsset = function() end
FText = function(s) return s end
FName = function(s) return s end
Rot = function(p, y, r) return { Pitch = p, Yaw = y, Roll = r } end
RotP = function(r) return r.Pitch end
FindAllOf = function() return {} end
FindObjects = function() return {} end
local INV = StaticFindObject("/Script/Voyage.VoyageBaseInventoryComponent")
local PERSIST = StaticFindObject("/Script/Voyage.VoyagePersistentActorComponent")

local function bytes(hex)
    local a = setmetatable({}, { __index = {
        GetArrayNum = function(self) return #self end,
        ForEach = function(self, f) for i = 1, #self do f(i, ref(self[i])) end end } })
    for h in hex:gmatch("%x%x") do a[#a + 1] = tonumber(h, 16) end
    return a
end
function hexOf(data)
    local out = {}
    for i = 1, #data.ItemData do out[i] = string.format("%02x", data.ItemData[i]) end
    return table.concat(out)
end

function item(n, stack) return object("/Game/Items/" .. n .. "." .. n, { stack = stack or 1 }) end

-- room: how many slots it has.
function inventory(compName, room)
    local inv = new({ slots = {}, room = room or 50, Type = 1, Name = name(""), Color = { R = 0, G = 0, B = 0, A = 0 }, PrimaryIconIndex = 0, SecondaryIconIndex = 0 })
    function inv:GetFName() return name(compName) end
    function inv:GetFullName() return "Class /World." .. compName .. self:GetAddress() end
    objects["/World." .. compName .. inv:GetAddress()] = inv
    local function order()
        local o = {}
        for i in pairs(inv.slots) do o[#o + 1] = i end
        table.sort(o)
        return o
    end
    function inv:put(it, n, hex)
        local i = 0
        while self.slots[i] do i = i + 1 end
        if i >= self.room then return nil end
        stamp = stamp + 1
        self.slots[i] = { item = it, AssetName = it:GetFName(), Data = { ItemCount = n, Flags = 0, Version = 1, Timestamp = stamp,
            ItemData = bytes(hex or ""), ItemDataMap = { ForEach = function() end } } }
        return i
    end
    function inv:GetAllItems()
        local seen, out = {}, {}
        for _, i in ipairs(order()) do local it = self.slots[i].item if not seen[it] then seen[it] = true out[#out + 1] = it end end
        return out
    end
    function inv:GetNumItems(it) local n = 0 for _, s in pairs(self.slots) do if s.item == it then n = n + s.Data.ItemCount end end return n end
    function inv:GetTotalNumItems() local n = 0 for _, s in pairs(self.slots) do n = n + s.Data.ItemCount end return n end
    function inv:GetNumOccupiedSlots() return #order() end
    function inv:GetLastOccupiedSlot() local o = order() return o[#o] or -1 end
    function inv:IsSlotOccupied(i) return self.slots[i] ~= nil end
    function inv:GetSlot(i, o) o.AssetName, o.Data = self.slots[i].AssetName, self.slots[i].Data return true end
    function inv:AddItems(map, stack)
        local added = 0
        for it, n in pairs(map) do
            for _, i in ipairs(order()) do
                local d = self.slots[i].Data
                while stack and n > 0 and self.slots[i].item == it and d.ItemCount < it.stack do
                    d.ItemCount, n, added = d.ItemCount + 1, n - 1, added + 1
                end
            end
            while n > 0 do
                local m = math.min(n, it.stack)
                if not self:put(it, m) then break end
                n, added = n - m, added + m
            end
        end
        return added
    end
    function inv:RemoveItem(it, n)
        local removed = 0
        for _, i in ipairs(order()) do
            local s = self.slots[i]
            if s.item == it and n > 0 then
                local m = math.min(n, s.Data.ItemCount)
                s.Data.ItemCount, n, removed = s.Data.ItemCount - m, n - m, removed + m
                if s.Data.ItemCount == 0 then self.slots[i] = nil end
            end
        end
        return removed
    end
    function inv:RemoveSlot(i, n)
        local s = self.slots[i]
        if not s then return false end
        s.Data.ItemCount = s.Data.ItemCount - n
        if s.Data.ItemCount <= 0 then self.slots[i] = nil end
        return true
    end
    function inv:GetOwner() return self.owner end
    function inv:SetInventoryName() end
    inv.Items = { ForEach = function(_, f) for _, i in ipairs(order()) do f(ref(i), ref(inv.slots[i])) end end }
    return inv
end

-- What is in it as "item:count:state item:count:state", sorted.
function holds(inv)
    local out = {}
    for _, s in pairs(inv.slots) do out[#out + 1] = s.AssetName:ToString() .. ":" .. s.Data.ItemCount .. ":" .. hexOf(s.Data) end
    table.sort(out)
    return table.concat(out, " ")
end

function actor(path, class, inv, id, loc)
    local a = object(path, { inv = inv, loc = loc or { X = 0, Y = 0, Z = 0 } })
    if inv then inv.owner = a end
    a.pc = id and new({ PersistentUniqueId = id, LastStoredZoneId = name("None"), GetOwner = function() return a end })
    a.RootComponent = new({ physics = false })
    local root = a.RootComponent
    function root:GetAttachParent() return nil end
    function root:IsSimulatingPhysics() return self.physics end
    function root:SetSimulatePhysics(on) self.physics = on end
    function root:K2_GetComponentLocation() return a.loc end
    function root:GetOwner() return a end
    function root:GetFullName() return "Class " .. path .. ".Root" end
    function a:GetClass() return { GetFName = function() return name(class) end } end
    function a:GetComponentByClass(c) if c == INV then return self.inv elseif c == PERSIST then return self.pc end end
    function a:K2_GetComponentsByClass() return self.inv and { self.inv } or {} end
    function a:K2_GetActorLocation() return self.loc end
    function a:K2_GetActorRotation() return { Pitch = 0, Yaw = 0, Roll = 0 } end
    function a:GetActorForwardVector() return { X = 1, Y = 0, Z = 0 } end
    function a:GetWorld() return "world" end
    function a:IsA() return true end
    function a:SetActorHiddenInGame(h) self.hidden = h end
    function a:SetActorEnableCollision(c) self.collision = c end
    return a
end

UTILS = StaticFindObject("/Script/Voyage.Default__VoyageInventoryUtils")
function UTILS:SpawnActorsForItems(_, transform, items)
    for it, n in pairs(items) do spawned[#spawned + 1] = it:GetFName():ToString() .. ":" .. n end
end
function UTILS:FindItemForActor() end

function now() return clock end
function log(f, ...) logged[#logged + 1] = string.format(f, ...) end

-- A module of the mod with its own requires and globals, as in one player's game.
function module(n, requires, globals)
    local env = setmetatable(globals or {}, { __index = _G })
    env._G = env
    env.require = function(r)
        if requires[r] then return requires[r] end
        requires[r] = module(r, requires, globals)
        return requires[r]
    end
    local f = assert(load(source(n), n, "t", env))
    return f()
end
"""


@pytest.fixture
def lua():
    rt = lupa.LuaRuntime(unpack_returned_tuples=True)

    def source(name):
        with open(os.path.join(SCRIPTS, name + ".lua"), encoding="utf-8") as f:
            return f.read()

    rt.globals().source = source
    rt.execute(GAME)
    return rt


# --- boxes.lua ---------------------------------------------------------------------------

BOXES = r"""
iron = item("Iron", 10)
sent = {}
sides = {}
function side(host)
    local s = { host = host, all = {}, pawn = actor("/World.Pawn" .. tostring(host), "Pawn") }
    local native = { all = function() return s.all end }
    s.M = module("boxes", { native = native, props = {} })
    local props = { wire = function(id) return id end, findById = function() return s.box and s.box.pc end }
    s.M.init({ send = function(kind, ...)
        local m = { kind, "1", ... }
        for i = 1, #m do m[i] = tostring(m[i]) end
        sent[#sent + 1] = { to = not host, msg = m }
    end }, log, function() return { Pawn = s.pawn } end, now, props, host)
    sides[host] = s
    return s
end
-- The box with what it holds, loaded (again): a new object with the same id.
function load_box(s, n)
    local inv = inventory("Inventory")
    if n > 0 then inv:put(iron, n) end
    s.box = actor("/World.Box" .. inv:GetAddress(), "BP_Inventory_Box_C", inv, 77)
    s.box.IsClosed, s.box.InitialLootSpawned = false, true
    s.all = { inv }
end
function unload_box(s) s.box.gone, s.box.inv.gone, s.box, s.all = true, true, nil, {} end
function run(seconds)
    for _ = 1, seconds * 2 do
        clock = clock + 0.5
        for _, s in pairs(sides) do s.M.tick() end
        while #sent > 0 do local e = table.remove(sent, 1) sides[e.to].M.handle(e.msg) end
    end
end
host, guest = side(true), side(false)
load_box(host, 5)
load_box(guest, 5)
run(6)
"""


def test_box_loaded_again_gets_what_the_host_did_meanwhile(lua):
    lua.execute(BOXES + """
        -- A change by the guest first: the numbers of its changes go on afterwards.
        guest.box.inv:RemoveItem(iron, 1)
        run(6)
        unload_box(guest)
        host.box.inv:RemoveItem(iron, 3)
        run(6)
        load_box(guest, 4)
        run(6)""")
    assert lua.eval("holds(guest.box.inv)") == "Iron:1:"
    lua.execute("guest.box.inv:RemoveItem(iron, 1) run(6)")
    assert lua.eval("holds(host.box.inv)") == ""
    assert lua.eval("holds(guest.box.inv)") == ""


def test_box_unloaded_before_the_answer_to_the_guests_change(lua):
    lua.execute(BOXES + """
        guest.box.inv:RemoveItem(iron, 1)
        clock = clock + 0.5
        guest.M.tick()
        unload_box(guest)
        host.box.inv:RemoveItem(iron, 2)
        run(3)
        load_box(guest, 4)
        run(12)""")
    assert lua.eval("holds(host.box.inv)") == "Iron:2:"
    assert lua.eval("holds(guest.box.inv)") == "Iron:2:"


def test_box_that_stays_is_asked_for_once(lua):
    lua.execute(BOXES + """
        asked = 0
        local handle = host.M.handle
        host.M.handle = function(m) if m[1] == "boxq" then asked = asked + 1 end return handle(m) end
        run(60)""")
    assert lua.eval("asked") == 0


# --- peerinv.lua -------------------------------------------------------------------------

PEER = r"""
battery, rifle = item("Battery"), item("Rifle")
packets = {}
-- Player b owns the backpack; player a has the box with its contents on b's puppet.
function player(n, room)
    local p = { pack = inventory("WeightInventory", room), pawn = actor("/World.Pawn" .. n, "Pawn"), made = {} }
    p.pawn.GetAttachedActors = function() end
    local native = { all = function() return p.made end }
    local boxes = module("boxes", { native = native })
    boxes.init(nil, log)
    local persist = { keepWhole = function() return true end }
    p.M = module("peerinv", { native = native, persist = persist })
    local pc = { Pawn = p.pawn, GetInventoryComponent = function() return p.pack end }
    p.M.init({ send = function(kind, ...) packets[#packets + 1] = { from = n, msg = { kind, "1", ... } } end },
        log, function() return pc end, now, boxes, function()
            p.box = inventory("Box")
            p.boxActor = actor("/World.PuppetBox" .. n, "BP_Inventory_PlayerBox_Small_C", p.box)
            p.made = { p.box }
        end, function() return n == "a" and p.pawn or nil end)
    return p
end
a = player("a")
function deliver()
    while #packets > 0 do
        local e = table.remove(packets, 1);
        (e.from == "a" and b or a).M.handle(e.msg)
    end
end
function run(seconds)
    for _ = 1, seconds * 2 do
        clock = clock + 0.5
        a.M.tick() b.M.tick()
        deliver()
    end
end
function slotOf(inv, hex) for i, s in pairs(inv.slots) do if hexOf(s.Data) == hex then return i end end end
"""


def test_a_move_in_the_other_backpack_survives_contents_sent_before_it(lua):
    lua.execute(PEER + """
        b = player("b")
        b.pack:put(rifle, 1)
        run(12)
        -- b's contents are on their way as a takes the rifle.
        clock = clock + 60
        b.M.tick()
        a.box:RemoveItem(rifle, 1)
        deliver()
        run(3)""")
    assert lua.eval("holds(b.pack)") == ""
    assert lua.eval("holds(a.box)") == ""


def test_what_a_full_backpack_refuses_is_laid_on_the_ground(lua):
    lua.execute(PEER + """
        b = player("b", 1)
        b.pack:put(rifle, 1)
        run(12)
        a.box:put(battery, 1)
        run(3)""")
    assert lua.eval("holds(b.pack)") == "Rifle:1:"
    assert lua.eval("table.concat(spawned, ' ')") == "Battery:1"


def test_nothing_is_laid_down_when_there_is_room(lua):
    lua.execute(PEER + """
        b = player("b", 1)
        b.pack:put(rifle, 1)
        run(12)
        -- The one out makes the room for the one in.
        a.box:RemoveItem(rifle, 1)
        a.box:put(battery, 1, "37")
        run(5)""")
    assert lua.eval("holds(b.pack)") == "Battery:1:37"
    assert lua.eval("#spawned") == 0


@pytest.fixture
def batteries(lua):
    lua.execute(PEER + """
        b = player("b")
        b.pack:put(battery, 1, "ff")
        b.pack:put(battery, 1, "00")
        run(12)""")
    assert lua.eval("holds(a.box)") == "Battery:1:00 Battery:1:ff"
    return lua


def test_the_very_battery_taken_leaves_the_owner(batteries):
    batteries.execute("a.box:RemoveSlot(slotOf(a.box, '00'), 1) run(3)")
    assert batteries.eval("holds(b.pack)") == "Battery:1:ff"


def test_a_battery_swapped_for_another_is_swapped_at_the_owner(batteries):
    batteries.execute("a.box:RemoveSlot(slotOf(a.box, 'ff'), 1) a.box:put(battery, 1, '11') run(5)")
    assert batteries.eval("holds(b.pack)") == "Battery:1:00 Battery:1:11"
    assert batteries.eval("holds(a.box)") == "Battery:1:00 Battery:1:11"


def test_state_the_game_blanks_after_writing_is_not_the_players_doing(lua):
    lua.execute(PEER + """
        b = player("b")
        b.pack:put(battery, 1, "ff")
        -- The game blanks a slot just made, a moment later, over what was written.
        for _ = 1, 40 do
            run(0.5)
            for _, s in pairs(a.box and a.box.slots or {}) do
                if not s.blanked then
                    s.blanked, s.Data.ItemData[1], s.Data.Timestamp = true, 0, s.Data.Timestamp + 1000
                end
            end
        end""")
    assert lua.eval("holds(b.pack)") == "Battery:1:ff"
    assert lua.eval("holds(a.box)") == "Battery:1:ff"


def test_the_very_battery_taken_just_after_the_contents_changed(batteries):
    batteries.execute("""
        b.pack:put(rifle, 1)
        run(1)
        a.box:RemoveSlot(slotOf(a.box, '00'), 1)
        run(5)""")
    assert batteries.eval("holds(b.pack)") == "Battery:1:ff Rifle:1:"
    assert batteries.eval("holds(a.box)") == "Battery:1:ff Rifle:1:"


@pytest.mark.parametrize("wait", ["0", "0.5", "0.7", "0.9", "1", "1.5", "2.5"])
@pytest.mark.parametrize("taken, left", [("ff", "00"), ("00", "ff")])
def test_a_late_write_does_not_change_which_battery_was_taken(batteries, wait, taken, left):
    batteries.execute("b.pack:put(rifle, 1) run(%s) a.box:RemoveSlot(slotOf(a.box, '%s'), 1) run(5)" % (wait, taken))
    assert batteries.eval("holds(b.pack)") == "Battery:1:%s Rifle:1:" % left
    assert batteries.eval("holds(a.box)") == "Battery:1:%s Rifle:1:" % left


def test_an_older_owner_still_gets_the_counts(batteries):
    """The list of what was taken out is a field of its own at the end."""
    batteries.execute("""
        a.box:RemoveSlot(slotOf(a.box, '00'), 1)
        clock = clock + 0.5
        a.M.tick()
        for _, e in ipairs(packets) do if e.msg[1] == "pinvd" then got = e.msg end end""")
    assert batteries.eval("got[3]") == "/Game/Items/Battery.Battery=-1"
    assert batteries.eval("got[4]") == ""


# --- inv.lua -----------------------------------------------------------------------------

INV = r"""
pistol, rifle = item("Pistol"), item("Rifle")
pack = inventory("WeightInventory")
pawn = actor("/World.Pawn", "Pawn", pack)
pawn.PlayerModuleComponent = { GetResourceAmount = function() return 50 end }
pc = { Pawn = pawn, K2_GetComponentsByClass = function() return {} end, GetWorld = function()
    local none = { ForEach = function() end }
    return { AuthorityGameMode = { InitialActionBars = none, InitialEquipmentItems = none } } end }
role, world = "guest", "w1"
local open, rename, remove, secs = io.open, os.rename, os.remove, 0
io.open = function(p, m) return open(root .. p, m) end
os.rename = function(x, y) return rename(root .. x, root .. y) end
os.remove = function(x) return remove(root .. x) end
os.time = function() return math.floor(clock) end
os.clock = function() return clock end
M = module("inv", { props = {} })
M.init(log, function() return pc end, { role = function() return role end, guestKey = function() return "k" end,
    guestNameKey = function() end, worldId = function() return world end, worldFrom = function() return {} end,
    ownOrigin = function() end, home = function() end }, "main", { muteGone = function() end })
function tick(n) for _ = 1, n do clock = clock + 1 M.tick(clock) end end
pack.ClearItems = function(self) self.slots = {} end
function restored()
    tick(30)
    pack:put(pistol, 1)
    tick(25)
end
"""


@pytest.fixture
def own(lua, tmp_path):
    io = tmp_path / "ue4ss" / "Mods" / "CoopSync" / "io" / "main"
    io.mkdir(parents=True)
    lua.globals().root = str(tmp_path).replace("\\", "/") + "/"
    lua.execute(INV + "restored()")
    assert "Pistol" in (io / "inv_k.txt").read_text()
    return lua, io / "inv_k.txt"


def test_a_swap_is_written_to_the_guests_file(own):
    lua, path = own
    lua.execute("pack:RemoveItem(pistol, 1) pack:put(rifle, 1) tick(25)")
    assert "Rifle" in path.read_text() and "Pistol" not in path.read_text()


def test_wear_alone_is_written_within_a_minute_or_so(own):
    lua, path = own
    lua.execute("pack.slots[0].Data.ItemData[1] = 9 pack.slots[0].Data.Timestamp = 999 tick(85)")
    assert path.read_text().splitlines()[-1].endswith("|9") or "|1|0|1|9" in path.read_text()


def test_a_change_is_written_within_seconds(own):
    lua, path = own
    lua.execute("tick(10) pack:RemoveItem(pistol, 1) tick(7)")
    assert "Pistol" not in path.read_text()


def test_nothing_new_is_not_written_again(own):
    lua, path = own
    path.write_text("untouched")
    lua.execute("tick(100)")
    assert path.read_text() == "untouched"


def test_a_draining_battery_is_not_written_within_seconds(own):
    lua, path = own
    lua.execute("""
        power, reads = 5000, 0
        pawn.PlayerModuleComponent.GetResourceAmount = function() return power end
        local get = pack.GetSlot
        pack.GetSlot = function(...) reads = reads + 1 return get(...) end
        for _ = 1, 200 do power = power - 6 tick(1) end""")
    assert 9 <= lua.eval("reads") <= 11        # every 20 s, as before


def test_flush_writes_what_was_done_since(own):
    lua, path = own
    lua.execute("pack:RemoveItem(pistol, 1) M.flush()")
    assert "Pistol" not in path.read_text()


@pytest.mark.parametrize("when", ["M.reset()", "role = 'host'", "world = 'w2'", "pawn.IsA = function() return false end", "pc.Pawn = nil"])
def test_flush_leaves_the_file_when_the_things_are_not_the_guests(own, when):
    lua, path = own
    lua.execute("pack.slots = {} " + when + " M.flush()")
    assert "Pistol" in path.read_text()


# --- props.lua ---------------------------------------------------------------------------

PROPS = r"""
crate = actor("/World.Crate", "BP_Crate_C", nil, 55)
crate.hidden, crate.collision, crate.RootComponent.physics = false, true, true
pawn = actor("/World.Pawn", "Pawn")
native = module("native", {})
native.all = function() return { crate.pc } end
boat = { list = function() return { actor("/World.Boat", "BP_Boat_C") } end }
props = module("props", { native = native, boat = boat })
out = {}
props.init({ send = function(...) out[#out + 1] = { ... } end }, log, function() return { Pawn = pawn } end, now)
props.isHost = true
clock = 100
"""


def test_a_crate_on_the_back_of_a_guest_that_left_is_shown_when_it_joins_again(lua):
    lua.execute(PROPS + "props.handle({ 'onback', '1', '55' })")
    assert lua.eval("crate.hidden") is True and lua.eval("crate.collision") is False
    lua.execute("props.peerJoined()")
    assert lua.eval("crate.hidden") is False
    assert lua.eval("crate.collision") is True
    assert lua.eval("crate.RootComponent.physics") is True


def test_a_crate_under_the_guests_own_name_is_found_before_the_pairings_go(lua):
    lua.execute(PROPS + """
        props.alias("g9", "55", crate.pc)
        props.handle({ "onback", "1", "g9" })
        props.peerJoined()""")
    assert lua.eval("crate.hidden") is False


def test_the_walk_over_loose_things_shows_them_to_drops(lua):
    lua.execute(PROPS + """
        seen = 0
        props.looseSeen = function(a) if a == crate then seen = seen + 1 end end
        FindAllOf = function() return { crate } end
        for _ = 1, 4 do clock = clock + 1 pcall(props.tick) end""")
    assert lua.eval("seen") == 1


DECK = PROPS + r"""
ship = actor("/World.Ship", "BP_Boat_C")
function ship:GetActorBounds(_, o, e) o.X, o.Y, o.Z, e.X, e.Y, e.Z = 0, 0, 0, 1000, 1000, 1000 end
function ship:GetTransform() return self end
boat.list = function() return { ship } end
StaticFindObject("/Script/Engine.Default__KismetMathLibrary").InverseTransformLocation = function(_, _, l) return l end
-- The trace finds the first in beneath that it is not told to look past.
beneath, traces = {}, 0
StaticFindObject("/Script/Engine.Default__KismetSystemLibrary").LineTraceSingle = function(_, _, _, _, _, _, skip, _, o)
    traces = traces + 1
    for _, a in ipairs(beneath) do
        local past = false
        for _, s in ipairs(skip) do past = past or s == a end
        if not past then o.Component = ref(a.RootComponent) return true end
    end
    return false
end
function part(n, on)
    local a = actor("/World." .. n, "BP_Part_C")
    function a:GetAttachParentActor() return on end
    return a
end
ref = function(v) return { get = function() return v end } end
gyro, quay = part("Gyro"), part("Quay")
seat, load_ = part("Seat", gyro), part("Load", gyro)
"""


@pytest.mark.parametrize("beneath, on", [("seat, load_, ship", True), ("seat, load_, quay", False), ("quay", False), ("ship", True), ("", True),
                                         ("seat", True)])
def test_what_is_fastened_to_a_vehicle_is_not_what_it_stands_on(lua, beneath, on):
    lua.execute(DECK + "beneath = { %s }" % beneath)
    assert lua.eval("props.deckBoat({ X = 0, Y = 0, Z = 0 }, gyro) == ship") is on


def test_a_thing_at_rest_over_its_own_part_alone_is_not_on_the_deck(lua):
    lua.execute(DECK + "beneath = { seat }")
    assert lua.eval("props.deckBoat({ X = 0, Y = 0, Z = 0 }, gyro, true)") is None


def test_a_trace_that_never_gets_past_a_part_ends(lua):
    lua.execute(DECK + """
        StaticFindObject("/Script/Engine.Default__KismetSystemLibrary").LineTraceSingle = function(_, _, _, _, _, _, _, _, o)
            traces = traces + 1
            o.Component = ref(seat.RootComponent)
            return true
        end""")
    assert lua.eval("props.deckBoat({ X = 0, Y = 0, Z = 0 }, gyro) == ship") is True
    assert lua.eval("traces") == 4


# --- drops.lua ---------------------------------------------------------------------------

DROPS = r"""
iron, cloth = item("DA_Material_Iron", 99), item("DA_Material_Cloth", 99)
pawn = actor("/World.Pawn", "Pawn")
native = module("native", {})
native.all = function() return {} end
known, out, destroyed = {}, {}, {}
local nothing = function() end
props = { sentDrops = {}, streamedOut = {}, claimedPaths = {}, isHost = true, wire = function(id) return (renamed or {})[id] or id end,
    saveId = function(pc) return pc and tostring(pc.PersistentUniqueId) end, findById = function(id) return known[id] end,
    deckBoat = nothing, onBoat = nothing, ownsPhysicsAt = function() return true end, registerOwn = nothing, alias = nothing, claimed = nothing,
    sendProp = nothing, heldComp = nothing, eachPeerMoved = nothing }
drops = module("drops", { native = native, ocean = { takeOver = nothing }, drone = { is = nothing }, boxes = { mapEncode = function() return "" end },
    persist = { destroy = function(a) destroyed[#destroyed + 1] = a end } },
    { RegisterBeginPlayPostHook = function(f) begin = f end, RegisterHook = nothing })
drops.init({ send = function(...) out[#out + 1] = { ... } end }, log, function() return { Pawn = pawn } end, now, props)
function tick(seconds) for _ = 1, seconds * 10 do clock = clock + 0.1 drops.tick() end end
function pile(it, n, id, x)
    local inv = inventory("Inventory")
    inv:put(it, n)
    local a = actor("/World.Pile" .. inv:GetAddress(), "BP_DynamicMeshActor_C", inv, id, { X = x or 100, Y = 0, Z = 0 })
    a.CurrentVisualizeItem = it
    function a:K2_SetActorLocationAndRotation(l) self.loc = l end
    known[tostring(id)] = a.pc
    return a
end
function play(a) begin({ get = function() return a end }) end
function count(kind) local n = 0 for _, m in ipairs(out) do if m[1] == kind then n = n + 1 last = m end end return n end
tick(1)
"""


def theirs(item, x=100):
    return "drops.handle({ 'drop', '1', 'g5', '/Game/Items/%s.%s', '%d', '0', '0', '0', '0', '0', '1', '' })" % (item, item, x)


def test_a_drop_beside_one_expected_from_the_other_player_is_sent(lua):
    lua.execute(DROPS + theirs("DA_Material_Cloth") + "mine = pile(iron, 1, 7) play(mine) tick(1)")
    assert lua.eval("count('drop')") == 0
    lua.execute("copy = pile(cloth, 1, 8) play(copy) tick(2)")
    assert lua.eval("count('drop')") == 1
    assert lua.eval("last[2]") == "7"


def test_an_unknown_thing_far_from_this_player_is_not_sent(lua):
    lua.execute(DROPS + theirs("DA_Material_Cloth", 3000) + "play(pile(iron, 1, 7, 3000)) tick(8)")
    assert lua.eval("count('drop')") == 0


def test_a_freed_pile_is_not_touched(lua):
    lua.execute(DROPS + """
        mine = pile(iron, 5, 7)
        play(mine)
        tick(3)
        free(mine) free(mine.RootComponent) free(mine.inv)
        tick(3)""")
    assert lua.eval("count('drop')") == 1
    assert lua.eval("crashed") is False


def test_what_is_taken_from_a_pile_in_the_save_is_sent(lua):
    lua.execute(DROPS + """
        old = pile(iron, 5, 7)
        props.looseSeen(old) props.looseSeen(old) props.looseSeen(old)
        tick(1)
        before = count("pile")
        old.inv:RemoveItem(iron, 2)
        tick(1)""")
    assert lua.eval("before") == 0
    assert lua.eval("count('pile')") == 1
    assert list(lua.eval("last").values())[1:4] == ["7", 2, "/Game/Items/DA_Material_Iron.DA_Material_Iron"]


def test_a_pile_still_loading_is_not_taken_from(lua):
    lua.execute(DROPS + """
        old = pile(iron, 9, 7)
        props.looseSeen(old)
        old.inv:RemoveItem(iron, 4)
        props.looseSeen(old) props.looseSeen(old)
        tick(1)""")
    assert lua.eval("count('pile')") == 0


def test_what_the_other_took_from_a_pile_not_followed_here_goes_once(lua):
    lua.execute(DROPS + """
        old = pile(iron, 5, 7)
        drops.handle({ "pile", "1", "7", "2" })
        props.looseSeen(old) props.looseSeen(old)
        drops.handle({ "pile", "1", "7", "1", "/Game/Items/DA_Material_Iron.DA_Material_Iron", "100", "0", "0" })
        tick(1)""")
    assert lua.eval("holds(old.inv)") == "DA_Material_Iron:2:"
    assert lua.eval("count('pile')") == 0


@pytest.mark.parametrize("where", ["'/Game/Items/DA_Material_Cloth.DA_Material_Cloth', '100', '0', '0'",
                                   "'/Game/Items/DA_Material_Iron.DA_Material_Iron', '9000', '0', '0'"])
def test_another_pile_with_the_same_save_id_is_left(lua, where):
    lua.execute(DROPS + """
        old = pile(iron, 5, 7)
        props.looseSeen(old) props.looseSeen(old)
        drops.handle({ 'pile', '1', '7', '2', %s })""" % where)
    assert lua.eval("holds(old.inv)") == "DA_Material_Iron:5:"


def test_after_a_rejoin_a_pile_goes_by_its_save_id(lua):
    lua.execute(DROPS + """
        renamed = { ["7"] = "h7" }
        mine = pile(iron, 5, 7)
        play(mine)
        tick(3)
        renamed = nil
        mine.inv:RemoveItem(iron, 2)
        tick(1)""")
    assert lua.eval("count('pile')") == 1
    assert lua.eval("last[2]") == "7"


def test_a_drop_the_player_walked_away_from_while_it_waited_is_sent(lua):
    lua.execute(DROPS + theirs("DA_Material_Cloth") + """
        play(pile(iron, 1, 7)) tick(0.5)
        pawn.loc = { X = 900, Y = 0, Z = 0 }
        tick(8)""")
    assert lua.eval("count('drop')") == 1
    assert lua.eval("last[2]") == "7"


def test_a_module_the_player_walked_away_from_while_it_waited_is_sent(lua):
    lua.execute(DROPS + theirs("DA_Material_Cloth") + """
        drops.build = { claimedNear = function() return false end }
        local a = pile(iron, 1, 7)
        -- Not a loose piece, but a module that stands still.
        a.IsA = function() return false end
        local component = a.GetComponentByClass
        a.GetComponentByClass = function(...) return component(...) or { IsValid = function() return true end } end
        a.GetClass = function() return { GetFName = function() return { ToString = function() return 'BP_Module_Reserve_C' end } end } end
        a.bHidden = false
        a.RootComponent.IsSimulatingPhysics = function() return false end
        play(a) tick(0.5)
        pawn.loc = { X = 900, Y = 0, Z = 0 }
        tick(8)""")
    assert lua.eval("count('drop')") == 1


@pytest.mark.parametrize("case", ["item comes late", "fabricator busy"])
def test_a_waiting_own_drop_is_not_taken_for_a_copy_that_comes_after_it(lua, case):
    lua.globals().late = case == "item comes late"
    lua.execute(DROPS + """
        pairs_ = {}
        props.alias = function(peer, id) pairs_[#pairs_ + 1] = peer .. "=" .. id end
        -- With a queue in the fabricator a new pile is looked at last.
        if not late then
            pawn.VoyageFabricator = { IsValid = function() return true end, IsFabricating = function() return false end,
                GetQueueLength = function() return 1 end }
            tick(1)
        end
        """ + theirs("DA_Material_Cloth") + """
        mine = pile(iron, 5, 7)
        play(mine) tick(0.5)
        drops.handle({ 'drop', '1', 'g6', '/Game/Items/DA_Material_Iron.DA_Material_Iron', '100', '0', '0', '0', '0', '0', '10', '' })
        copy = pile(iron, 1, 9)
        if late then copy.CurrentVisualizeItem = nil end
        play(copy) tick(0.3)
        copy.CurrentVisualizeItem = iron
        tick(8)""")
    assert lua.eval("table.concat(pairs_, ' ')") == "g6=9"
    assert lua.eval("holds(mine.inv)") == "DA_Material_Iron:5:"
    assert lua.eval("holds(copy.inv)") == "DA_Material_Iron:10:"
    assert lua.eval("count('drop')") == 1
    assert lua.eval("last[2]") == "7"
