"""lobby.lua and modsync.lua as host and guest, with the lines coopnet and the other game would
send and a game that only says which level it is on."""
import os
import re

import pytest

lua54 = pytest.importorskip("lupa.lua54")
SCRIPTS = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "mod", "CoopSync", "Scripts")
STEAM = "76561198000000001"
LAN = "192.168.1.7:51000"
FILEERROR = ("fileerror", "0")


def source(name):
    with open(os.path.join(SCRIPTS, name + ".lua"), encoding="utf-8") as f:
        return f.read()


class Game:
    def __init__(self):
        self.lua = lua54.LuaRuntime(unpack_returned_tuples=True)
        g = self.lua.globals()
        self.sent, self.flushed, self.listed = [], [], True
        g.on_send = lambda *a: self.sent.append(tuple("" if x is None else str(x) for x in a))
        g.on_flush = lambda: self.flushed.append(g.level)
        for n in ("lobby", "modsync", "text"):
            g["src_" + n] = source(n)
        self.g = g
        self.lobby, self.modsync = self.lua.execute("""
            now, level, role, alive = 1000000, "Empty", nil, true
            pending, savedAt, travels, writes = false, -1e9, {}, true
            os.time, os.clock = function() return now end, function() return now end
            os.execute = function() end
            local realOpen = io.open
            io.open = function(p, m)
                if p:find("coopnet.alive", 1, true) then
                    return alive and { read = function() return tostring(now) end, close = function() end } or nil
                end
                if p:find("coopnet.exe", 1, true) then return { close = function() end } end
            end
            StaticFindObject = function() return nil end
            FName, FText = function(s) return s end, function(s) return s end
            local sub = { IsValid = function() return true end, GetFullName = function() return "Sub /x" end }
            function sub:RequestSaveGame(slot)
                savedName = slot
                if writes then savedAt = now end
                return true
            end
            function sub:HasPendingSaveGame() return pending end
            function sub:GetTimeSinceLastSave() return now - savedAt end
            FindAllOf = function(c) return c == "VoyageGameStateSubsystem" and { sub } or {} end
            local state = { ToString = function() return "MainMenu" end }
            local save = { IsValid = function() return true end, SetToDefaults = function() end, SetSlotName = function() end }
            local gi = {}
            function gi:GetCurrentState() return state end
            function gi:GotoInitialState() level = "Empty" end
            function gi:TravelToWorldWithSaveGame(_, _, slot) travels[#travels + 1] = slot return true end
            package.loaded.UEHelpers = {
                GetGameInstance = function() return gi end,
                GetGameplayStatics = function() return { LoadGameFromSlot = function() return save end,
                    CreateSaveGameObject = function() return save end } end }
            package.loaded.release = "t"
            package.loaded.options = { get = function() return 10 end, send = function() end,
                worldRenamed = function() end, worldDeleted = function() end }
            notes = {}
            package.loaded.notice = { versions = function(t) notes[#notes + 1] = t end }
            local pause = { pause = function() end }
            package.loaded.props, package.loaded.drops = pause, pause
            package.loaded.inv = { flush = on_flush }
            package.loaded.joinask = { ask = function() end }
            package.loaded.text = load(src_text, "text")()
            local net = { send = on_send, inGameQuiet = function() return false end,
                startInGame = function() return false end }
            local ms = load(src_modsync, "modsync")()
            package.loaded.modsync = ms
            ms.init(net, function() end)
            local M = load(src_lobby, "lobby")()
            M.init(net, function() end, function() return level end, function(r) role = r ms.setRole(r) end, "main")
            M.onLeave = function() role = nil ms.forget() end
            ms.onReady = function() M.guestReadyNow() end
            ms.onDone = function() pcall(M.cancelJoin) end
            return M, ms""")
        self.modsync.handle(self.lua.table_from(["modpack", "0", "manifest", ""]))
        self.sent.clear()

    def get(self, *msg):
        t = self.lua.table_from(msg)
        if msg[1] != "0" and hasattr(self.lobby, "heard") and self.lobby.heard:
            self.lobby.heard()
        return self.lobby.handle(t) or self.modsync.handle(t)

    def run(self, seconds):
        for _ in range(seconds):
            self.g.now += 1
            self.lobby.tick()

    def count(self, *head):
        return sum(m[:len(head)] == head for m in self.sent)

    def worlds(self, *names):
        for n in names:
            self.get("save", "0", "world", n, "900000", "ab12", "host", "")
        self.get("save", "0", "listdone")

    def guard(self):
        self.get("save", "0", "guard", "on")

    def enter(self, seconds=15):
        self.g.level = "VoyageWorld2"
        self.run(seconds)

    def hosting(self, mode="online", names=("Slot1", "Slot2")):
        """In a world of its own, settled, with nobody there yet."""
        self.lobby.startCoopnet()
        self.lobby.refresh()
        self.worlds(*names)
        self.lobby.host("Slot1", mode)
        self.worlds(*names)
        self.guard()
        self.run(2)
        self.enter()
        return self

    def hello(self):
        self.get("hello", "1", "0.4", "", "Guest", "t")

    def sending(self):
        self.hello()
        self.run(4)
        assert self.count("sendfile") == 1
        return self

    def waiting(self, peer=STEAM):
        """A guest on the title screen that has been welcomed."""
        self.lobby.join(peer)
        self.run(1)
        self.get("welcome", "1", "0.4", "", "Host", "t")
        self.sent.clear()
        return self

    def title(self, seconds=8):
        self.g.level = "Empty"
        self.run(seconds)


# session-33, native-52
def test_the_host_leaves_the_session_though_the_guest_never_got_the_world():
    host = Game().hosting().sending()
    host.title()
    assert host.lobby.role() is None and host.count("save", "guard", "off") == 1


def test_a_guest_that_started_over_gets_the_world():
    host = Game().hosting().sending()
    host.get(*FILEERROR, "guest started over")
    host.hello()
    host.run(15)
    assert host.count("sendfile") == 2


# session-34
def autos(n):
    return [f"Auto-Slot1-2027010{i + 1}-120000" for i in range(n)]


def test_the_oldest_autosave_is_not_pruned_before_it_is_loaded():
    host = Game().hosting(names=["Slot1", *autos(5)])
    host.run(100)                           # the last autosave is old enough for a new one
    host.sent.clear()
    host.g.load_it = lambda: host.sent.append(("load",))
    host.lobby.saveThen(host.g.load_it)
    assert host.count("load") == 0
    host.run(10)
    assert host.count("load") == 1 and host.count("save", "prune") == 0


def test_any_other_autosave_still_prunes():
    host = Game().hosting().sending()
    host.run(10)
    assert host.count("save", "prune", "5") == 1


# session-35
def installed():
    guest = Game()
    guest.modsync.handle(guest.lua.table_from(["modpack", "0", "manifest", ""]))
    guest.waiting()
    guest.get("modman", "2", "Small=abcd1234abcd1234:10")
    assert guest.modsync.accept()
    guest.get("modhash", "3", "aaaa")
    guest.get("modpack", "0", "received", "x")
    guest.get("modpack", "0", "installed", "1", "Small")
    guest.get("modpack", "0", "manifest", "Small=abcd1234abcd1234:10")
    return guest


def test_the_restart_is_still_asked_for_once_the_join_is_over():
    guest = installed()
    assert guest.lobby.role() is None
    assert guest.modsync.toRestart() and guest.modsync.installed() == "Small"


def test_no_join_before_the_restart():
    guest = installed()
    guest.sent.clear()
    guest.lobby.join(STEAM)
    guest.run(5)
    assert not guest.lobby.isJoining() and guest.count("hello") == 0
    assert guest.lobby.statusText() == "Restart the game now"


def test_a_join_that_ended_otherwise_leaves_no_restart_behind():
    guest = Game().waiting()
    guest.get("modman", "2", "Small=abcd1234abcd1234:10")
    guest.lobby.cancelJoin()
    assert not guest.modsync.toRestart() and not guest.modsync.pending()
    guest.lobby.join(STEAM)
    assert guest.lobby.isJoining()


# session-36
def test_no_new_world_until_the_list_has_come():
    me = Game()
    me.lobby.refresh()
    assert me.lobby.newWorld("Slot1", "online") is False
    me.get("save", "0", "world", "Slot1", "900000", "ab12", "host", "")
    assert me.lobby.newWorld("Slot2", "online") is False       # half a list
    me.worlds()
    assert me.lobby.newWorld("Slot1", "online") is False       # taken
    assert me.lobby.newWorld("Slot2", "online") is True


def test_the_list_is_asked_for_until_it_comes():
    me = Game()
    me.lobby.refresh()
    me.run(10)
    assert me.count("save", "list") == 4
    me.worlds("Slot1")
    me.run(10)
    assert me.count("save", "list") == 4


def test_the_old_list_stands_until_the_new_one_is_whole():
    me = Game()
    me.lobby.refresh()
    me.lobby.refresh()                      # two questions, two answers
    me.worlds("Slot1", "Slot2")
    me.worlds("Slot1", "Slot2")
    names = lambda: [w.name for w in me.lobby.worlds.values()]
    assert names() == ["Slot1", "Slot2"]
    me.lobby.refresh()
    assert names() == ["Slot1", "Slot2"]
    me.worlds("Slot2")
    assert names() == ["Slot2"]


# session-37
@pytest.mark.parametrize("word", ["hostexit", "hostmove", "hostbye"])
def test_a_waiting_guest_says_hello_again_when_the_host_goes(word):
    guest = Game().waiting()
    guest.get(word, "9")
    guest.run(7)
    assert guest.count("hello") >= 2


def test_the_next_world_is_not_left_again():
    guest = Game().waiting()
    guest.get("hostmove", "9")
    guest.run(1)
    guest.get("welcome", "1", "0.4", "", "Host", "t")
    guest.get("worldsnap", "11")
    guest.get("savefile", "0", "x/_klient.sav")
    guest.run(1)
    guest.enter(30)
    assert guest.g.level == "VoyageWorld2"


def test_an_older_hosts_last_world_is_still_followed_out_of():
    """It goes on sending the world it has left, and says nothing of another save."""
    guest = Game().waiting()
    guest.get("hostmove", "9")
    guest.run(1)
    guest.get("savefile", "0", "x/_klient.sav")
    guest.run(1)
    guest.g.level = "VoyageWorld2"
    for _ in range(30):
        guest.run(1)
        if guest.g.level == "Empty":
            break
    assert guest.g.level == "Empty"


def test_a_guest_already_loading_follows_as_before():
    guest = Game().waiting()
    guest.get("savefile", "0", "x/_klient.sav")
    guest.run(1)
    guest.get("hostexit", "9")
    assert not guest.lobby.isJoining()


def test_a_host_gone_without_a_word():
    guest = Game().waiting()
    guest.run(25)
    assert guest.count("hello") == 0
    guest.get("fileprogress", "0", "10", "100")        # slow, but it comes
    guest.run(25)
    assert guest.count("hello") == 0
    guest.run(10)
    assert guest.count("hello") >= 1


def test_the_question_about_mods_is_not_started_over():
    guest = Game().waiting()
    guest.get("modman", "2", "Small=abcd1234abcd1234:10")
    guest.run(60)
    assert guest.count("hello") == 0 and guest.modsync.pending()


def test_a_save_of_the_world_just_left_is_not_sent_from_the_next():
    host = Game().hosting()
    host.g.pending = True
    host.hello()
    host.run(3)                             # asked for, not written
    host.lobby.loadWorld("Slot2")
    host.run(1)
    host.g.pending = False
    host.enter(30)
    sent = [m for m in host.sent if m[0] == "sendfile"]
    assert len(sent) == 1 and "Auto-Slot2-" in sent[0][1]


# session-39
def test_a_save_that_could_not_be_read_is_made_again_three_times():
    host = Game().hosting().sending()
    for _ in range(6):
        host.get(*FILEERROR, "No such file")
        host.run(15)
    assert host.count("sendfile") == 4
    host.hello()                            # the guest is back: counted anew
    host.run(15)
    host.get(*FILEERROR, "No such file")
    host.run(15)
    assert host.count("sendfile") == 6


@pytest.mark.parametrize("why", ["guest gone", "guest started over", "network part started over"])
def test_no_save_for_a_guest_that_is_not_there(why):
    host = Game().hosting().sending()
    host.get(*FILEERROR, why)
    host.run(30)
    assert host.count("sendfile") == 1


# session-40, helper-58
def restart(g):
    """coopnet dies and is started again; what it is told once it answers."""
    g.g.alive = False
    g.run(60)
    g.g.alive = True
    g.run(1)
    assert g.count("save", "guard", "on") >= 1
    g.sent.clear()
    g.guard()
    return g.sent


def test_a_new_coopnet_hears_who_the_guest_is():
    host = Game().hosting()
    host.get("steam", "0", "peer", STEAM)
    assert ("steam", "join", STEAM) in restart(host)
    assert ("steam", "join", STEAM) not in restart_again(host)


def restart_again(g):
    g.sent.clear()
    g.guard()                               # a later answer tells it nothing more
    return g.sent


def test_a_lan_host_is_reachable_again():
    host = Game().hosting("lan")
    host.get("steam", "0", "peer", "lan:" + LAN)
    sent = restart(host)
    hosted = [i for i, m in enumerate(sent) if m[:3] == ("steam", "lanhost", "Slot1")]
    assert hosted and sent.index(("lan", "peer", LAN)) > hosted[0]


@pytest.mark.parametrize("peer", [STEAM, "lan:192.168.1.2:47020"])
def test_a_guest_goes_back_to_its_host(peer):
    guest = Game()
    guest.lobby.startCoopnet()
    guest.waiting(peer)
    guest.get("savefile", "0", "x/_klient.sav")
    guest.guard()
    guest.run(1)
    guest.enter()
    assert ("steam", "join", peer) in restart(guest)


def test_the_guest_of_the_last_session_is_forgotten():
    host = Game().hosting()
    host.get("steam", "0", "peer", STEAM)
    host.title()
    assert host.lobby.role() is None
    host.hosting()
    assert ("steam", "join", STEAM) not in restart(host)


def test_a_guest_after_the_restart_gets_a_world():
    host = Game().hosting().sending()
    restart(host)
    host.hello()
    host.run(15)
    assert host.count("sendfile") == 1


# the world a guest is still owed when its transfer was cut off
def waits(host, rounds=3, *more):
    """The guest stays on the title screen: it answers pings and says its name, and no hello."""
    for _ in range(rounds):
        host.get("pname", "6", "Guest")
        for _ in range(30):
            host.get("pong", "5", "1")
            for m in more:
                host.get(*m)
            host.run(1)


def test_a_guest_cut_off_by_a_restart_gets_the_world_without_a_hello():
    host = Game().hosting().sending()
    host.get("steam", "0", "peer", STEAM)
    assert ("steam", "join", STEAM) in restart(host)
    waits(host)
    assert host.count("sendfile") == 1
    host.get("filesent", "0", "_klient.sav")
    waits(host)
    assert host.count("sendfile") == 1


@pytest.mark.parametrize("why", ["guest gone", "network part started over"])
def test_a_guest_back_after_a_long_silence_gets_the_world(why):
    host = Game().hosting().sending()
    host.get(*FILEERROR, why)
    host.run(60)
    assert host.count("sendfile") == 1
    waits(host)
    assert host.count("sendfile") == 2


def test_a_guest_that_plays_is_not_sent_a_second_world():
    """The last answers were lost, but the world had come: it is loading, and then playing."""
    host = Game().hosting().sending()
    host.get(*FILEERROR, "guest gone")
    host.get("pname", "6", "Guest")
    host.run(5)
    waits(host, 3, ("pos", "7", "1.0", "0", "0", "0", "0"))
    waits(host)
    assert host.count("sendfile") == 1


def test_no_world_is_owed_when_a_slow_coopnet_sent_it_after_all():
    host = Game().hosting().sending()
    host.get("steam", "0", "peer", STEAM)
    restart(host)
    host.get("filesent", "0", "_klient.sav")
    waits(host)
    assert host.count("sendfile") == 0              # restart() starts the count again


def test_a_hello_and_the_owed_world_make_one():
    host = Game().hosting().sending()
    host.get(*FILEERROR, "guest gone")
    host.get("pname", "6", "Guest")
    host.hello()
    waits(host)
    assert host.count("sendfile") == 2


def test_no_world_is_owed_once_the_session_is_over():
    host = Game().hosting().sending()
    host.get(*FILEERROR, "guest gone")
    host.title()
    host.hosting()
    host.sent.clear()
    waits(host)
    assert host.count("sendfile") == 0


def test_a_world_is_not_handed_to_a_coopnet_that_is_still_starting():
    """It empties out.log as it starts: the order to send would be lost, and nobody would know."""
    host = Game().hosting()
    host.g.alive = False
    host.run(20)
    host.g.pending = True
    host.hello()
    host.run(20)                            # the save is asked for, and coopnet started again
    assert host.count("save", "guard", "on") >= 2
    host.g.pending = False
    host.run(5)
    assert host.count("sendfile") == 0
    host.g.alive = True
    host.guard()
    host.run(5)
    assert host.count("sendfile") == 1


def test_a_world_is_not_loaded_over_the_one_about_to_be_left():
    guest = Game().waiting()
    guest.get("hostmove", "9")
    guest.get("savefile", "0", "x/_klient.sav")
    guest.run(1)
    for level in ("Empty", "VoyageWorld2"):         # on its way in, and in it
        guest.g.level = level
        guest.run(3)
        guest.get("welcome", "1", "0.4", "", "Host", "t")
        guest.get("worldsnap", "3")
        guest.get("savefile", "0", "x/_klient.sav")
        guest.run(1)
        assert len(guest.g.travels) == 1
    guest.run(15)
    assert guest.g.level == "Empty"
    guest.sent.clear()
    guest.run(10)
    assert guest.count("hello") >= 1
    guest.get("welcome", "1", "0.4", "", "Host", "t")
    guest.get("worldsnap", "3")
    guest.get("savefile", "0", "x/_klient.sav")
    guest.run(1)
    assert len(guest.g.travels) == 2


@pytest.mark.parametrize("level", ["VoyageWorld2", "Empty"])
def test_no_world_is_loaded_while_the_guest_is_on_its_way_out(level):
    guest = Game().waiting()
    guest.get("hostmove", "9")
    guest.get("savefile", "0", "x/_klient.sav")
    guest.run(1)
    guest.g.level = "VoyageWorld2"
    for _ in range(40):
        guest.run(1)
        if guest.g.level == "Empty":
            break
    assert guest.g.level == "Empty"
    guest.g.level = level                           # the world is still being torn down, or gone
    guest.get("savefile", "0", "x/_klient.sav")
    guest.run(1)
    assert len(guest.g.travels) == 1


@pytest.mark.parametrize("when", ["before", "during"])
def test_a_steam_friend_does_not_take_the_lan_guests_place(when):
    host = Game()
    if when == "before":
        host.get("steam", "0", "peer", STEAM)       # nobody hosts yet
    host.hosting("lan")
    if when == "during":
        host.get("steam", "0", "peer", "lan:" + LAN)
        host.get("steam", "0", "peer", STEAM)
    sent = restart(host)
    assert host.count("steam", "join") == 0
    assert (("lan", "peer", LAN) in sent) == (when == "during")


# session-41
def test_the_players_own_save_is_confirmed_before_the_guests():
    host = Game().hosting()
    host.g.pending = True
    host.lobby.saveNow("Slot2")
    host.hello()
    host.run(1)
    host.g.pending = False
    host.run(15)
    assert host.lobby.saveResult == "saved" and host.count("save", "copy", "Slot2") == 1
    assert host.count("sendfile") == 1


# session-42
def test_an_old_warning_does_not_stay():
    guest = Game()
    guest.lobby.join(STEAM)
    guest.run(1)
    guest.get("welcome", "1", "0.3", "X:1", "Host", "u")
    assert guest.lobby.modWarning and guest.lobby.versionWarning
    guest.lobby.cancelJoin()
    assert guest.lobby.modWarning is None and guest.lobby.versionWarning is None


# items-16
def test_the_guests_things_are_written_before_it_leaves():
    guest = Game().waiting()
    guest.get("savefile", "0", "x/_klient.sav")
    guest.run(1)
    guest.enter()
    guest.get("hostmove", "9")
    guest.run(1)
    assert guest.flushed == ["VoyageWorld2"] and guest.g.level == "Empty"


def test_every_language_says_what_is_waited_for():
    lines = re.findall(r"^worlds_wait = \"(.+)\",$", source("text"), re.M)
    assert len(lines) == source("text").count("\nmods_loading = ") == len(set(lines)) == 13
