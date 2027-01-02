"""inv.lua: the host's things are put back after a death, and only then."""
import os

import pytest

lupa = pytest.importorskip("lupa")
SCRIPTS = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "mod", "CoopSync", "Scripts")
LAMP, GUN, FOOD = "/Game/Lamp.Lamp", "/Game/Gun.Gun", "/Game/Food.Food"

WORLD = r"""
logged, muted = {}, 0
local function wrap(v) return { get = function() return v end } end
local function text(s) return { ToString = function() return s end } end
local items = {}
function item(path)
    items[path] = items[path] or { path = path, IsValid = function() return true end,
        GetFullName = function() return "Item " .. path end, GetFName = function() return text(path) end }
    return items[path]
end
function StaticFindObject(p) return item(p) end
function LoadAsset(p) return item(p) end
local function inventory(name, kind, addr)
    local inv = { Type = kind, slots = {} }
    function inv:GetFName() return text(name) end
    function inv:GetAddress() return addr end
    function inv:GetAllItems() local r = {} for _, s in pairs(self.slots) do r[#r + 1] = wrap(item(s)) end return r end
    function inv:GetTotalNumItems() return #self:GetAllItems() end
    function inv:GetLastOccupiedSlot() local m = -1 for k in pairs(self.slots) do m = math.max(m, k) end return m end
    function inv:IsSlotOccupied(i) return self.slots[i] ~= nil end
    function inv:GetSlot(i, o) o.OutItemData = { AssetName = text(self.slots[i]), Data = { ItemCount = 1, Flags = 3, Version = 30, ItemData = {} } } return true end
    function inv:GetNextEmptySlot() local i = 0 while self.slots[i] do i = i + 1 end return i end
    function inv:AddToSlot(it, slot) if self.slots[slot] then return 0 end self.slots[slot] = it.path return 1 end
    function inv:ClearItems() self.slots = {} end
    return inv
end
pack, worn, vault = inventory("WeightInventory", 1, 1), inventory("EquipmentComponent", 3, 2), inventory("VaultInventory", 2, 3)
local mode = { InitialEquipmentItems = { ForEach = function(_, f) f(wrap(1), wrap(item(LAMP))) end } }
local pawn = { IsValid = function() return true end, IsA = function() return true end }
function pawn:K2_GetComponentsByClass() return { wrap(pack), wrap(worn), wrap(vault) } end
function pawn:GetComponentByClass() return { IsDead = function() return false end, GetAttributeValue = function(_, _, o) o.OutValue = 100 end,
    SetAttributeValue = function() end } end
pawn.PlayerModuleComponent = { GetResourceAmount = function() return 50 end, AddResource = function() return 1 end, RemoveResource = function() end }
local pc = { Pawn = pawn }
function pc:K2_GetComponentsByClass() return {} end
function pc:GetWorld() return { AuthorityGameMode = mode } end
local lobby = { role = function() return "host" end, home = function() return "Slot1" end, worldId = function() return WORLD_ID end,
    worldFrom = function() return {} end, foreign = function() return false end }
inv = require("inv")
inv.init(function(f, ...) logged[#logged + 1] = f:format(...) end, function() return pc end, lobby, "main",
    { muteGone = function() muted = muted + 1 end })
function play(seconds) for t = 1, seconds do now = (now or 0) + 1 inv.tick(now) end end
"""


def game(tmp_path, monkeypatch, world_id="w1", files=None):
    monkeypatch.chdir(tmp_path)
    io = tmp_path / "ue4ss/Mods/CoopSync/io/main"
    io.mkdir(parents=True)
    for name, lines in (files or {}).items():
        (io / name).write_text("\n".join(lines) + "\n")
    lua = lupa.LuaRuntime(unpack_returned_tuples=True)
    g = lua.globals()
    g.LAMP, g.WORLD_ID = LAMP, world_id
    g.package.path = SCRIPTS.replace("\\", "/") + "/?.lua;" + g.package.path
    lua.execute(WORLD)
    return g, io


def slots(inventory):
    return sorted(inventory.slots.values())


KEPT = [f"WeightInventory|0|{GUN}|1|3|30|", f"WeightInventory|1|{FOOD}|1|3|30|"]
FILES = {"spelare_Slot1.txt": KEPT, "person_w1.txt": ["#start", *KEPT]}


def text(io, name="spelare_Slot1.txt"):
    return (io / name).read_text()


@pytest.mark.parametrize("bad", [1, 9])
def test_things_not_readable_yet_are_not_an_empty_player(tmp_path, monkeypatch, bad):
    g, _ = game(tmp_path, monkeypatch, files=FILES)
    g.pack.slots[0], g.pack.slots[1] = GUN, FOOD
    read = g.pack.GetAllItems
    g.pack.GetAllItems = None
    g.play(bad)
    g.pack.GetAllItems = read
    g.play(60)
    assert slots(g.pack) == [FOOD, GUN]


def test_things_never_readable_do_not_stop_the_rest(tmp_path, monkeypatch):
    g, _ = game(tmp_path, monkeypatch, files=FILES)
    g.vault.GetAllItems = None
    g.worn.GetAllItems = None
    g.play(60)
    assert slots(g.pack) == [FOOD, GUN]


def test_things_boxed_during_the_wait_are_not_put_back(tmp_path, monkeypatch):
    g, _ = game(tmp_path, monkeypatch, files=FILES)
    g.pack.slots[0], g.pack.slots[1] = GUN, FOOD
    g.play(5)
    g.pack.slots[0], g.pack.slots[1] = None, None
    g.play(60)
    assert slots(g.pack) == []


def test_a_failed_restore_does_not_stop_the_next_world(tmp_path, monkeypatch):
    g, io = game(tmp_path, monkeypatch, files=FILES)
    g.load("""find = StaticFindObject
        StaticFindObject = function(p) if p == "/Game/Gun.Gun" then error("not loaded") end return find(p) end""")()
    g.play(30)
    g.load("StaticFindObject = find")()
    assert any("spelare-fel" in line for line in g.logged.values())
    g.inv.reset()
    g.pack.slots[3] = LAMP
    g.play(80)
    assert LAMP in text(io)
