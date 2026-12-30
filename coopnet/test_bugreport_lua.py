"""bugreport.lua in two games, each with its own report.Sender and a Discord that only counts."""
import os
import re
import time

import pytest

import report
from test_report import FakePost, _game

lupa = pytest.importorskip("lupa")
SCRIPTS = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "mod", "CoopSync", "Scripts")


class Player:
    clock = 0

    def __init__(self, root, name, role):
        self.root, self.name, self.role = root, name, role
        self.io = root / "ue4ss" / "Mods" / "CoopSync" / "io" / "main"
        self.io.mkdir(parents=True)
        self.game = root / "game"
        self.paths = _game(self.game, "one")
        self.other, self.linked, self.post = None, False, FakePost()
        self.start()

    def start(self):
        """A new run of the game: Lua and coopnet begin empty, only the files are left."""
        self.sender = report.Sender("https://discord.test/hook", self.paths, time.time() - 60,
                                    post=lambda *a: self.post(*a), spawn=lambda f: f())
        lua = lupa.LuaRuntime(unpack_returned_tuples=True)
        g = lua.globals()
        g.net_send, g.clock = self._send, lambda *a: int(time.time()) + Player.clock
        g.role_of = lambda: self.role if self.linked else None
        g.since_of = lambda: 0 if self.linked else 100
        g.src, g.root = open(os.path.join(SCRIPTS, "bugreport.lua"), encoding="utf-8").read(), str(self.root).replace("\\", "/") + "/"
        g.reportbox = open(os.path.join(SCRIPTS, "reportbox.lua"), encoding="utf-8").read()
        self.lua, self.log, self.notes = lua, [], []
        g.notice_of = self.notes.append
        g.log_line = self.log.append
        self.mod = lua.execute("""
            local realOpen = io.open
            io.open = function(p, m) return realOpen(root .. p, m) end
            os.time = clock
            lobby = { role = role_of, VERSION = "t", playerName = "", hostMode = "udp" }
            package.loaded.text = function(k) return k end
            package.loaded.net = { send = net_send }
            package.loaded.lobby = lobby
            package.loaded.hostlost = { since = since_of }
            package.loaded.release = "t"
            package.loaded.notice = { logsAsked = notice_of }
            package.loaded.reportbox = load(reportbox, "reportbox")()
            local M = load(src, "bugreport")()
            M.init(function(f, ...) log_line(string.format(f, ...)) end, "main")
            return M""")
        g.lobby.playerName = self.name

    def _send(self, kind, *args):
        args = ["" if a is None else str(a) for a in args]
        if kind == "report":
            self.sender.command(args)
            for line in self.sender.take_events():
                self.handle(*line.decode().split("|"))
        elif self.linked:
            self.other.handle(kind, "1", *args)

    def handle(self, *msg):
        self.mod.handle(self.lua.table_from(msg))

    def reports(self):
        return [re.search(rb'filename="report-([\w-]+)-\w+\.zip"', body)[1].decode() for _, body, _ in self.post.calls]


@pytest.fixture
def pair(tmp_path):
    Player.clock = 0
    a, b = Player(tmp_path / "a", "Anna", "host"), Player(tmp_path / "b", "Bertil", "guest")
    a.other, b.other = b, a
    return a, b


def meet(a, b, name_a=None, name_b=None):
    for p, o, name in ((a, b, name_b), (b, a, name_a)):
        p.linked = True
        p.lua.globals().lobby.peerName = name or o.name
        p.handle("hello" if p.role == "host" else "welcome", "1", "t", "", name or o.name)
    Player.clock += 6
    a.handle("ping", "1")
    b.handle("ping", "1")


def part(*players):
    for p in players:
        p.linked = False
        p.lua.globals().lobby.peerName = None


def test_the_others_logs_go_only_after_a_yes_and_only_once(pair):
    a, b = pair
    meet(a, b)
    a.mod.send("now", "boat flew")
    assert len(a.reports()) == 1 and b.reports() == []
    assert b.mod.asks() == "Anna" and b.notes == ["Anna"] and a.mod.asks() is None
    b.mod.answer(True)
    assert b.mod.asks() is None
    assert len(a.reports()) == 1 and a.reports() == b.reports()
    part(a, b)
    Player.clock += 100
    meet(a, b)
    assert len(b.reports()) == 1


def test_a_no_sends_nothing_and_is_not_asked_again(pair):
    a, b = pair
    meet(a, b)
    a.mod.send("now", "boat flew")
    b.mod.answer(False)
    for _ in range(3):
        part(a, b)
        Player.clock += 100
        meet(a, b)
    assert b.reports() == [] and b.mod.asks() is None and b.notes == ["Anna"]


def test_asked_twice_is_one_question(pair):
    a, b = pair
    meet(a, b)
    a.mod.send("now", "x")
    part(a, b)
    Player.clock += 100
    meet(a, b)
    b.mod.answer(True)
    assert b.mod.asks() is None and b.reports() == a.reports()


def test_a_yes_holds_when_the_upload_fails(pair):
    a, b = pair
    meet(a, b)
    a.mod.send("now", "x")
    b.post.fail = OSError("offline")
    b.mod.answer(True)
    assert b.reports() == []
    b.post.fail = None
    part(a, b)
    Player.clock += 100
    meet(a, b)
    assert b.mod.asks() is None and b.reports() == a.reports()


def test_dumps_are_off_each_time_the_page_opens(pair):
    a, _ = pair
    a.mod.dumps = True
    a.mod.send("now", "x")
    assert any("med kraschdumpar" in line for line in a.log)
    a.mod.reset()
    assert a.mod.dumps is False


def test_alone_the_others_logs_come_when_they_meet_again(pair):
    a, b = pair
    meet(a, b)
    part(a, b)
    a.start()
    a.mod.send("last", "saves|do not work")
    assert len(a.reports()) == 1 and b.reports() == []
    a.start()
    b.start()
    meet(a, b)
    b.mod.answer(True)
    assert b.reports() == a.reports()
    assert b"saves do not work" in b.post.calls[0][1]
    a.start()
    meet(a, b)
    assert len(b.reports()) == 1


def test_the_guest_can_be_the_one_who_reports(pair):
    a, b = pair
    meet(a, b)
    part(a, b)
    b.mod.send("now", "host gone")
    meet(a, b)
    a.mod.answer(True)
    assert a.reports() == b.reports() and len(a.reports()) == 1


def test_another_player_is_never_asked(pair):
    a, b = pair
    meet(a, b)
    part(a, b)
    a.mod.send("now", "x")
    meet(a, b, name_b="Cesar")
    assert b.mod.asks() is None and b.reports() == []


def test_no_partner_and_old_partner_owe_nothing(pair):
    a, b = pair
    a.mod.send("now", "alone")
    meet(a, b)
    assert b.mod.asks() is None and b.reports() == []
    part(a, b)
    Player.clock += 4 * 86400
    a.mod.send("now", "days later")
    meet(a, b)
    assert b.mod.asks() is None and b.reports() == []


def test_failed_upload_is_asked_for_again(pair):
    a, b = pair
    meet(a, b)
    b.post.fail = OSError("offline")
    a.mod.send("now", "x")
    b.mod.answer(True)
    assert b.reports() == []
    b.post.fail = None
    part(a, b)
    Player.clock += 100
    b.start()
    meet(a, b)
    b.mod.answer(True)
    assert b.reports() == a.reports()


def test_an_older_version_that_never_answers_is_asked_twice_at_most(pair):
    a, b = pair
    meet(a, b)
    asked = []
    b.handle = lambda *m: asked.append(m) if m[0] == "bugreport" else None
    a.mod.send("now", "x")
    for _ in range(4):
        Player.clock += 100
        meet(a, b)
    assert len(asked) == 2


def test_the_earlier_run_goes_along(pair):
    a, b = pair
    meet(a, b)
    part(a, b)
    a.mod.send("now", "x")
    report.snapshot(b.paths, b.paths.last_dir, time.time() - 60, exit_code=1)
    b.start()
    meet(a, b)
    b.mod.answer(True)
    assert b"prev/coopsync_main.log" in b.post.calls[0][1]


def test_a_long_text_is_cut_between_characters(pair):
    a, b = pair
    meet(a, b)
    a.mod.send("now", "å" * 1500)
    body = a.post.calls[0][1].decode("utf-8", "replace").replace("\\u00e5", "å")
    assert "å" * 1000 in body and "å" * 1001 not in body
    b.mod.answer(True)
    assert b.reports() == a.reports()
