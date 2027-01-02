"""The network helper after a guest vanished, came back or was restarted (quality check of 0.2.99)."""
import os
import sys
import time

import pytest

import coopnet
import lan
import steam
import test_steam_full
import transfer
import worlds
from test_bridge import _in, _lua


class Link:
    """The other player's end in memory: what it says goes in inbox, what it is told is in sent."""
    my_id = "x"

    def __init__(self):
        self.inbox, self.sent = [], []

    def send(self, data, reliable=True):
        self.sent.append(data)

    def send_q(self, to_id, data):
        pass

    def receive(self):
        got, self.inbox = self.inbox, []
        return got

    def receive_q(self):
        return []

    def tick(self):
        pass


@pytest.fixture
def b(tmp_path):
    io = tmp_path / "ue4ss" / "Mods" / "CoopSync" / "io" / "main"
    io.mkdir(parents=True)
    x = coopnet.Bridge(str(io), Link(), str(tmp_path / "Saved" / "SaveGames" / "Coop"))
    x.mouse_down = lambda: False
    return x


def _send_world(b, tmp_path, name="_klient.sav", size=300_000):
    src = tmp_path / "w.sav"
    src.write_bytes(os.urandom(size))
    _lua(b, f"sendfile|7|{src}|{name}")
    b.step()


def _ack(b, lines):
    b.link.inbox += [b"fileack|%s|%s" % tuple(l.split(b"|")[1:3]) for l in lines if l.startswith(b"file|")]


def test_a_guest_that_starts_over_gets_a_new_world(b, tmp_path):
    _send_world(b, tmp_path)
    _ack(b, b.link.sent[:40])
    b.step()
    b.link.inbox.append(b"hello|1|0.2.99||Guest")
    b.step()
    lines = _in(b).splitlines()
    assert lines[-2:] == ["fileerror|0|guest started over", "hello|1|0.2.99||Guest"]
    assert not b.outgoing
    # The one asked for next is sent and answered as usual.
    b.link.sent.clear()
    _send_world(b, tmp_path, size=5000)
    _ack(b, b.link.sent)
    b.step()
    assert _in(b).splitlines()[-1] == "filesent|0|_klient.sav"


def test_a_hello_drops_nothing_but_the_world(b, tmp_path):
    _send_world(b, tmp_path, "coopmods.zip")
    b.send_data(b"x" * 5000, "_kopia.sav")
    b.link.inbox.append(b"hello|1|0.2.99||Guest")
    b.step()
    assert [o.name for o in b.outgoing] == ["coopmods.zip", "_kopia.sav"] and "fileerror" not in _in(b)


def test_a_world_no_one_answers_is_given_up(b, tmp_path):
    _send_world(b, tmp_path)
    now = time.monotonic()
    out = []
    b.pump_files(now + 29, out)
    assert b.outgoing and not out
    _ack(b, b.link.sent[:1])
    b.outgoing[0].heard = now - 60          # a late answer counts from when it comes
    b.step()
    b.pump_files(time.monotonic() + 29, out)
    assert b.outgoing and not out
    b.pump_files(time.monotonic() + 31, out)
    assert out == [b"fileerror|0|guest gone"] and not b.outgoing


def test_leaving_stops_every_file(b, tmp_path):
    _send_world(b, tmp_path)
    _send_world(b, tmp_path, "coopmods.zip")
    _lua(b, "steam|9|leave")
    b.step()
    assert not b.outgoing and not b.leave_by
    _ack(b, b.link.sent)
    b.step()
    assert "filesent" not in _in(b)


def test_a_world_is_not_sent_on_while_the_last_copy_goes(b, tmp_path):
    _send_world(b, tmp_path)
    b.send_data(b"x" * 50_000, "_kopia.sav")
    _lua(b, "steam|9|leave")
    b.step()
    assert b.leave_by and [o.name for o in b.outgoing] == ["_kopia.sav"]


def test_a_chunk_sent_again_after_the_world_came_shows_no_progress(b):
    chunks = transfer.chunk_data(os.urandom(50_000), "_klient.sav")
    b.link.inbox += chunks
    b.step()
    assert "savefile|0|" in _in(b)
    told, b.link.sent[:] = _in(b), []
    b.link.inbox.append(chunks[3])
    b.step()
    assert _in(b) == told
    assert any(l.startswith(b"fileack|") and l.endswith(b"|3") for l in b.link.sent)


def test_a_damaged_world_can_come_again_under_the_same_id(b):
    good = transfer.chunk_data(b"world", "_klient.sav")[0]
    head, _, _ = good.rpartition(b"|")
    b.link.inbox.append(head + b"|eHh4eHg=")
    b.step()
    assert "savefile" not in _in(b)
    b.link.inbox.append(good)
    b.step()
    assert "savefile|0|" in _in(b)


@pytest.mark.parametrize("name", ["Slot1.sav", "slot1.SAV", "_AutoSave.sav", "x/Slot1.sav"])
def test_only_the_hosts_world_is_taken(b, tmp_path, name):
    slot = tmp_path / "Saved" / "SaveGames" / "Coop" / "Slot1.sav"
    slot.write_bytes(b"mine")
    b.link.inbox += [l.replace(b"|Slot1.sav|", b"|" + name.encode() + b"|") for l in transfer.chunk_data(b"theirs", "Slot1.sav")]
    b.step()
    assert slot.read_bytes() == b"mine" and os.listdir(slot.parent) == ["Slot1.sav"]
    assert "savefile" not in _in(b) and b.link.sent[0].startswith(b"fileack|")


def test_a_new_coopnet_asks_for_a_shorter_file_under_a_new_number(b, tmp_path, monkeypatch):
    monkeypatch.setattr(coopnet, "IO_LIMIT", 10)
    asked = []
    for x in (b, coopnet.Bridge(os.path.dirname(b.out_path), Link(), str(tmp_path / "s"))):
        _lua(x, "a|1|" + "y" * 50)
        x.read_lua()
        asked.append(next(l for l in _in(x).splitlines() if l.startswith("iofull")).split("|")[2])
        time.sleep(1.1)
    assert int(asked[0]) > 1 and "1" not in asked


# --- Steam: who the other player is

OLD_HOST, GUEST, OTHER = 11, 22, 33


def test_steam_only_a_hello_makes_a_peer():
    link = test_steam_full._link()
    link.dll.inbox = [(OLD_HOST, b"pos|1|2"), (OLD_HOST, b"ping|2")]
    assert link.receive() == [] and link.peer is None
    link.dll.inbox = [(OLD_HOST, b"ping|3"), (GUEST, b"hello|1"), (OLD_HOST, b"ping|4"), (GUEST, b"pos|2")]
    assert link.receive() == [b"hello|1", b"pos|2"]
    assert link.peer == GUEST and link.dll.sent == [] and link.events == [b"steam|0|peer|22"]


def test_steam_join_on_a_host_gives_the_guest_back_after_a_restart():
    link = test_steam_full._link()
    link.join(str(GUEST))
    link.dll.inbox = [(OTHER, b"hello|1"), (GUEST, b"pos|900")]
    assert link.receive() == [b"pos|900"]
    assert link.peer == GUEST and link.dll.sent == [(OTHER, b"full|0", 0)]
    link.peer_heard -= steam.PEER_QUIET + 1     # it never came back
    link.dll.inbox = [(OTHER, b"hello|2")]
    assert link.receive() == [b"hello|2"] and link.peer == OTHER


# --- LAN

def _got(link, seconds=3):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        if got := link.receive():
            return got
        time.sleep(0.01)
    return []


def _quiet(link):
    time.sleep(0.2)
    return link.receive() == []


@pytest.fixture
def links():
    made = []

    def make(port=0):
        made.append(lan.LanLink(game_port=port, listen_port=0, announce_to=("127.0.0.1", 9)))
        return made[-1]
    yield make
    for l in made:
        l.close()


def test_lan_host_restarted_goes_on_with_its_guest(links, b):
    guest, stranger = links(), links()
    guest.join("127.0.0.1:47225")
    guest.send(b"pos|0")                        # binds its port
    b.lan = links(47225)
    _lua(b, "steam|1|lanhost|w|H|0.2")
    _lua(b, f"lan|2|peer|127.0.0.1:{guest.port()}")
    b.step()
    guest.receive()
    stranger.join("127.0.0.1:47225")
    stranger.send(b"hello|1")
    guest.send(b"door|5|x")
    assert _got(b.lan) == [b"door|5|x"]
    _lua(b, "door|6|y")
    b.step()
    assert _got(guest) == [b"door|6|y"]


def test_lan_peer_command_needs_a_lan_host(links, b):
    b.lan = links()
    for line in ("lan|1|peer|127.0.0.1:5", "lan|2|peer|rubbish", "lan|3", "lan|4|other|x"):
        _lua(b, line)
    b.step()
    assert b.lan.peer is None and b.link.sent == []


def test_lan_guest_restarted_goes_on_from_another_port(links, monkeypatch):
    host, guest, again = links(47226), links(), links()
    host.host("w", "H", "0.2")
    guest.join("127.0.0.1:47226")
    guest.send(b"hello|1")
    assert _got(host) == [b"hello|1"]
    host.take_events()
    again.join("127.0.0.1:47226")
    again.send(b"pos|1")
    assert _quiet(host)                         # the old port was just heard
    host.peer_heard -= lan.PEER_QUIET + 1
    again.send(b"pos|2")
    assert _got(host) == [b"pos|2"]
    assert host.take_events() == [f"steam|0|peer|lan:127.0.0.1:{again.port()}"]
    host.peer, host.peer_heard = ("127.0.0.2", 5), 0.0
    again.send(b"pos|3")
    assert _quiet(host)                         # another computer still has to say hello


# --- the helper's end

@pytest.mark.parametrize("back", [True, False])
def test_no_update_over_a_game_started_again(tmp_path, monkeypatch, back):
    installed = []
    io = tmp_path / "ue4ss" / "Mods" / "CoopSync" / "io" / "main"
    monkeypatch.setenv("LOCALAPPDATA", str(tmp_path / "local"))
    monkeypatch.setattr(sys, "argv", ["coopnet.py", "--udp", "--watchgame", "--dir", str(io), "--savedir", str(tmp_path / "S" / "SaveGames" / "Coop"),
                                      "--listen", "47195" if back else "47197", "--peer", "127.0.0.1:47196"])
    monkeypatch.setattr(lan, "LanLink", lambda: None)
    monkeypatch.setattr(coopnet.report, "load_webhook", lambda: "")
    monkeypatch.setattr(coopnet, "open_game", lambda pid=None: None)
    monkeypatch.setattr(coopnet, "game_alive", lambda: False)
    monkeypatch.setattr(coopnet, "find_game_pid", lambda: 4711 if back else None)
    monkeypatch.setattr(coopnet, "left_mouse_down", lambda: False)
    monkeypatch.setattr(coopnet.update.Updater, "check", lambda self, asked=False: None)
    monkeypatch.setattr(coopnet.update.Updater, "install", lambda self: installed.append(1))
    coopnet.main()
    assert installed == ([] if back else [1])


def test_checksums_have_unix_line_ends(tmp_path, monkeypatch):
    sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(coopnet.__file__))))
    import package
    monkeypatch.setattr(package, "DIST", tmp_path)
    (tmp_path / "a.exe").write_bytes(b"a")
    (tmp_path / "b.zip").write_bytes(b"b")
    raw = package.write_sums([tmp_path / "a.exe", tmp_path / "b.zip"]).read_bytes()
    assert raw.count(b"\n") == 2 and b"\r" not in raw and b"  a.exe\n" in raw


# --- saves and worlds when the network part is started again

def test_an_older_guest_away_for_long_still_gets_its_world(b, tmp_path):
    """Through the real helper and the real lobby.lua: the guest says no hello, as before."""
    pytest.importorskip("lupa.lua54")
    from test_qc_session_lobby import Game
    host = Game().hosting().sending()
    _send_world(b, tmp_path)
    _ack(b, b.link.sent[:40])
    b.step()
    read = len(_in(b))

    def tell():
        nonlocal read
        new, read = _in(b)[read:], len(_in(b))
        for line in new.splitlines():
            host.get(*line.split("|"))
    b.outgoing[0].heard -= coopnet.GUEST_GONE
    b.step()
    tell()
    assert not b.outgoing and host.count("sendfile") == 1
    b.link.sent.clear()
    b.link.inbox += [b"pong|5|1", b"pname|6|Guest"]
    b.step()
    tell()
    host.run(20)
    assert host.count("sendfile") == 2
    _send_world(b, tmp_path)
    _ack(b, b.link.sent)
    while b.outgoing:
        b.link.sent.clear()
        b.step()
        _ack(b, b.link.sent)
    tell()
    assert "filesent|0|_klient.sav" in _in(b)


def _trash(s, name):
    d = os.path.join(s.store, coopnet.saves.TRASH)
    return [open(os.path.join(d, f), "rb").read() for f in (os.listdir(d) if os.path.isdir(d) else []) if f.startswith(name + "_")]


@pytest.mark.parametrize("end", ["guard_on", "guard_off"])
def test_a_save_made_while_coopnet_starts_again_is_kept(tmp_path, end):
    coop = tmp_path / "Saved" / "SaveGames" / "Coop"
    s = coopnet.saves.Saves(str(coop))
    with open(os.path.join(s.store, "Slot1.sav"), "wb") as f:
        f.write(b"old")
    s.guard_on()
    (coop / "_klient.sav").write_bytes(b"client")
    if hasattr(s, "owner"):
        os.remove(s.owner)                          # that process is gone
    s = coopnet.saves.Saves(str(coop))
    s.recover_leftover()
    coop.mkdir(exist_ok=True)
    (coop / "Slot1.sav").write_bytes(b"the player's save")
    getattr(s, end)()
    with open(os.path.join(s.cur(), "Slot1.sav"), "rb") as f:
        assert f.read() == b"the player's save"
    assert _trash(s, "Slot1") == [b"old"] and _trash(s, "_klient") == []


# --- which world an autosave holds

AUTO = "Auto-Slot1-20261225-101112"


class Player:
    def __init__(self, root):
        self.saves = coopnet.saves.Saves(str(root / "Saved" / "SaveGames" / "Coop"))
        self.worlds = worlds.Worlds(self.saves)

    def play(self, name, data, **slot):
        with open(os.path.join(self.saves.cur(), name + ".sav"), "wb") as f:
            f.write(data)
        return self.worlds.saved(name, True, **slot)

    def ids(self):
        return {n: (i, up) for n, _, i, _, up in self.worlds.listing()}

    def rename(self, old, new):
        self.saves.rename(old, new)
        self.worlds.renamed(old, new)

    def delete(self, name):
        self.saves.delete(name)
        self.worlds.removed(name)


def test_autosave_moved_to_a_slot_knows_its_world(tmp_path):
    a = Player(tmp_path)
    first = a.play("Slot1", b"one")["id"]
    a.play(AUTO, b"two")
    a.rename(AUTO, "Slot2")
    new, up = a.ids()["Slot2"]
    assert new and new != first and up == [first]
    assert a.ids()["Slot1"] == (first, [])
    info = a.play("Slot2", b"three")
    assert (info["id"], info["from"]) == (new, [first])


def test_autosaves_keep_their_world_when_the_slot_is_used_again(tmp_path):
    a = Player(tmp_path)
    first = a.play("Slot1", b"one")["id"]
    a.play(AUTO, b"two")
    a.delete("Slot1")
    assert a.ids() == {AUTO: (first, [])}
    second = a.play("Slot1", b"new world", fresh=True)["id"]
    later = "Auto-Slot1-20261226-101112"
    assert a.play(later, b"new world, later")["id"] == second
    assert a.ids() == {AUTO: (first, []), "Slot1": (second, []), later: (second, [])}
    a.rename(AUTO, "Slot3")
    assert a.ids()["Slot3"][1] == [first]


def test_a_new_world_saved_over_a_slot_leaves_the_autosaves_theirs(tmp_path):
    a = Player(tmp_path)
    first = a.play("Slot1", b"one")["id"]
    a.play(AUTO, b"two")
    second = a.play("Slot1", b"over it", fresh=True)["id"]
    assert second != first and {n: i for n, (i, _) in a.ids().items()} == {"Slot1": second, AUTO: first}


def test_autosaves_of_a_renamed_world_keep_its_id(tmp_path):
    a = Player(tmp_path)
    first = a.play("Slot1", b"one")["id"]
    a.play(AUTO, b"two")
    a.rename("Slot1", "House")
    assert a.ids() == {"House": (first, []), AUTO: (first, [])}
    a.delete(AUTO)
    assert a.ids() == {"House": (first, [])}


def test_a_copy_from_the_host_leaves_autosaves_of_another_world(tmp_path):
    a, g = Player(tmp_path / "a"), Player(tmp_path / "g")
    old = g.play("Slot1", b"the guest's own")["id"]
    g.play(AUTO, b"the guest's own, later")
    g.delete("Slot1")
    inc = tmp_path / "in.sav"

    def give(name, data):
        info = a.play(name, data)
        inc.write_bytes(data)
        return g.worlds.accept(worlds.check(info), str(inc))

    assert give("Slot1", b"one")[:2] == ("Slot1", "new")
    g.play("Slot1", b"guest alone")
    name, how, kept = give("Slot1", b"two")
    assert (name, how) == ("Slot1", "same") and kept
    assert g.ids()[AUTO] == (old, [])           # neither renamed nor given the host's world
    assert set(g.ids()) == {"Slot1", kept, AUTO}
