"""pausemenu.lua with a game menu of plain tables, and main.lua with every other module
answering anything: who is told when a session ends."""
import os

import pytest

lua54 = pytest.importorskip("lupa.lua54")
SCRIPTS = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "mod", "CoopSync", "Scripts")


def source(name):
    with open(os.path.join(SCRIPTS, name + ".lua"), encoding="utf-8") as f:
        return f.read()


PAUSE = """
now, sent, flushed, role = 100, {}, 0, "host"
os.clock = function() return now end
local addr = 0
function widget(t)
    addr = addr + 1
    local a, kids = addr, {}
    t = t or {}
    t.kids = kids
    t.Slot = { IsValid = function() return false end }
    local text = t.text or ""
    local own = { IsValid = function() return true end, GetAddress = function() return a end,
        IsVisible = function() return true end, IsInViewport = function() return true end,
        GetParent = function() return t.parent end, GetAllChildren = function() return kids end,
        AddChild = function(_, w) kids[#kids + 1] = w w.parent = t return w.Slot end,
        RemoveChild = function(_, w) for i, k in ipairs(kids) do if k == w then table.remove(kids, i) end end end,
        GetFullName = function() return "W /W" .. a end, IsHovered = function() return false end,
        HasKeyboardFocus = function() return true end, GetVisibility = function() return 1 end,
        GetText = function() return { ToString = function() return text end } end }
    return setmetatable(t, { __index = function(_, k) return own[k] or (k:match("^Set") and function() end) or nil end })
end
local function title(s) return { Title = { ToString = function() return s end } } end
panel = widget()
menu = widget({ SaveBtn = widget(), LoadFromFileBtn = widget(), ContinueBtn = widget(), WidgetTree = {},
    ExitGameDialogData = title("to menu"), ExitDesktopDialogData = title("to desktop") })
for _, w in ipairs({ menu.ContinueBtn, menu.SaveBtn, menu.LoadFromFileBtn }) do panel:AddChild(w) end
menuOpen, question = true, nil
function ask(t) question = widget({ TitleTB = widget({ text = t }), BodyRTB = widget() }) end

local function name(s) return { ToString = function() return s end } end
FName, FText = name, function(s) return s end
local act = { GetAddress = function() return 7 end }
rows = {}
for i, k in ipairs({ "P", "BackSpace", "Escape" }) do rows[i] = { Key = { KeyName = name(k) }, Action = act, SettingBehavior = 0 } end
ctx = { IsValid = function() return true end, GetFullName = function() return "C /Ctx" end, DefaultKeyMappings = { Mappings = rows } }
contextThere, rebuilt = true, 0
FindAllOf = function(c) return c == "InputMappingContext" and { ctx } or {} end
FindObjects = function(_, cls)
    if cls == "BP_VoyageInGameMenu_C" then return menuOpen and { menu } or {} end
    if cls == "VoyageBaseDialogWidget" then return question and { question } or {} end
    return {}
end
local lib = { RequestRebuildControlMappingsUsingContext = function(_, c) assert(c, "no context") rebuilt = rebuilt + 1 end }
StaticFindObject = function(p)
    if p == "/Ctx" then return contextThere and ctx or nil end
    if p:find("EnhancedInput", 1, true) then return lib end
    if p:find("WidgetBlueprintLibrary", 1, true) then return { Create = function() return widget() end } end
    if p:sub(1, 2) == "/W" then return menuOpen and menu or nil end
end
LoopInGameThreadWithDelay = function() end
package.loaded.text = function(k) return k end
package.loaded.net = { send = function(...) sent[#sent + 1] = table.concat({ ... }, "|") end }
package.loaded.bugreport = { asks = function() end, reset = function() end, status = function() return "" end, canSend = function() return false end }
package.loaded.reportbox = { MAX = 100, create = function() return widget() end, inner = function(w) return w end }
package.loaded.options = { DEFS = {} }
package.loaded.notice, package.loaded.menu = {}, { copyLook = function() end }
package.loaded.native = {}
package.loaded.inv = { flush = function() flushed = flushed + 1 end }
lobby = { role = function() return role end, worlds = {}, listed = true, lastSaveAt = function() return 0 end,
    leaveSave = function() return false end, refresh = function() end }
local M = load(src, "pausemenu")()
M.init(function() end, function() return {} end, lobby)
return M"""


class Menu:
    def __init__(self):
        self.lua = lua54.LuaRuntime(unpack_returned_tuples=True)
        self.g = self.lua.globals()
        self.g.src = source("pausemenu")
        self.mod = self.lua.execute(PAUSE)

    def tick(self, n=1):
        for _ in range(n):
            self.g.now += 1
            self.mod.tick()

    def keys(self):
        return [r.Key.KeyName.ToString() for r in self.g.rows.values()]

    def sent(self, kind):
        return [s for s in self.g.sent.values() if s.startswith(kind + "|")]


@pytest.mark.parametrize("there", [True, False])
def test_the_keys_come_back_when_the_world_ends_under_the_report(there):
    m = Menu()
    m.tick()
    m.mod.openReport()
    m.tick()
    assert m.keys() == ["None", "None", "Escape"] and m.sent("typing") == ["typing|1"]
    m.g.contextThere = there                # the game may have freed it with the world
    m.mod.reset()
    assert m.sent("typing") == ["typing|1", "typing|0"] and not m.mod.typing()
    if there:
        assert m.keys() == ["P", "BackSpace", "Escape"] and m.g.rebuilt == 2
    m.mod.reset()                           # every tick on the title screen
    assert len(m.sent("typing")) == 2


def test_what_the_guest_carries_is_written_as_it_opens_the_menu():
    m = Menu()
    m.g.role = "guest"
    m.tick(5)
    assert m.g.flushed == 1


def test_the_host_writes_no_guest_file():
    m = Menu()
    m.tick(5)
    assert m.g.flushed == 0


@pytest.mark.skipif("setCopyFast" not in source("pausemenu") and "CoopNativeNetStart" not in source("net"),
                    reason="the network part in the game is the nightly's")
def test_the_last_copy_goes_fast_while_the_desktop_question_is_up():
    m = Menu()
    m.tick()
    m.g.ask("to menu")
    m.tick(2)
    assert m.sent("copyfast") == []
    m.g.ask("to desktop")
    m.tick(3)
    assert m.sent("copyfast") == ["copyfast|1"]
    m.g.question = None
    m.tick(3)
    assert m.sent("copyfast") == ["copyfast|1", "copyfast|0"]
    m.g.ask("to desktop")
    m.tick()
    m.g.menuOpen = False
    m.tick()
    assert m.sent("copyfast")[-1] == "copyfast|0"


MAIN = """
local any
any = setmetatable({}, { __index = function(_, k) if type(k) == "string" then return any end end,
    __newindex = function() end, __call = function() return nil end })
calls, lines, loop, level = {}, {}, nil, "VoyageWorld2"
local function mod(name, t)
    return setmetatable(t or {}, { __index = function(_, k)
        return function() calls[#calls + 1] = name .. "." .. tostring(k) end
    end })
end
local real = require
require = function(name)
    if not package.loaded[name] then package.loaded[name] = mod(name) end
    return package.loaded[name]
end
handled = {}
package.loaded.net = mod("net", { receive = function() local l = lines lines = {} return l end })
package.loaded.lobby = mod("lobby", { handle = function(m) handled[#handled + 1] = m[1] return true end })
package.loaded.nullguard = { done = true, init = function() end }
package.loaded.log = mod("log", { TAG = {} })
package.loaded.UEHelpers = { GetKismetSystemLibrary = function()
    return { GetCommandLine = function() return { ToString = function() return "" end } end } end }
package.loaded.boat = mod("boat", { list = {} })
for _, n in ipairs({ "LoopAsync", "ExecuteInGameThread", "RegisterHook", "RegisterKeyBind", "NotifyOnNewObject", "ExecuteInGameThreadWithDelay",
    "RegisterConsoleCommandHandler", "RegisterKeyBindAsync" }) do _G[n] = function() end end
LoopInGameThreadWithDelay = function(ms, fn) if ms == 50 then loop = fn end end
StaticFindObject, FindFirstOf, StaticConstructObject = function() end, function() end, function() end
FindAllOf = function() return {} end
Key, ModifierKey = any, any
io.open = function() end
load(src, "main")()
return package.loaded.lobby"""


@pytest.fixture
def main():
    lua = lua54.LuaRuntime(unpack_returned_tuples=True)
    lua.globals().src = source("main")
    return lua, lua.execute(MAIN)


def _called(lua, fn):
    return fn in list(lua.globals().calls.values())


def test_the_end_of_a_session_reaches_the_menu(main):
    lua, lobby = main
    lobby.onLeave()
    assert _called(lua, "pausemenu.reset")


def test_a_guest_is_announced_to_the_vehicles_too(main):
    lua, lobby = main
    lobby.onSendWorld()
    assert _called(lua, "machines.peerJoined") and _called(lua, "vehicles.peerJoined")


def test_the_lobby_hears_the_host_and_its_goodbye(main):
    lua, lobby = main
    g = lua.globals()
    g.lines = lua.eval('{ { "save", "0", "x" } }')
    g.loop()
    assert list(g.handled.values()) == ["save"] and not _called(lua, "lobby.heard")
    g.lines = lua.eval('{ { "hostbye", "4" } }')
    g.loop()
    assert list(g.handled.values()) == ["save", "hostbye"] and _called(lua, "lobby.heard") and _called(lua, "hostlost.hostBye")
