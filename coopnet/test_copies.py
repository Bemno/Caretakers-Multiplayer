import os
import time

import pytest

import coopnet
import copies
from test_bridge import _in, _lua, _pair, _run


@pytest.fixture
def two(tmp_path):
    made = []

    def make(loss=0.0):
        # Each player's Saved folder is its own, as on two computers.
        a, b = _pair(tmp_path, loss, 47171)
        for x, n in ((a, "pa"), (b, "pb")):
            save = tmp_path / n / "SaveGames" / "Coop"
            save.mkdir(parents=True)
            x.saves = coopnet.saves.Saves(str(save))
            x.rx = coopnet.transfer.Receiver(str(save))
            x.copies = copies.Copies(x)
        made.extend((a, b))
        return a, b

    yield make
    for x in made:
        x.link.sock.close()


def play(b, name, data):
    path = os.path.join(b.saves.cur(), name + ".sav")
    with open(path, "wb") as f:
        f.write(data)
    return path


def read(b, name):
    try:
        with open(os.path.join(b.saves.cur(), name + ".sav"), "rb") as f:
            return f.read()
    except FileNotFoundError:
        return None


def join(a, b, name, data):
    path = play(a, name, data)
    _lua(b, "hello|1|x")
    b.step()
    a.step()        # the hello comes first: one during the transfer starts it over
    _lua(a, f"save|1|copy|{name}|1|0")
    _lua(a, f"sendfile|1|{path}|_klient.sav")


def test_joined_world_becomes_a_copy_without_a_second_transfer(two):
    a, b = two()
    data = os.urandom(300_000)
    join(a, b, "Slot1", data)
    assert _run(a, b, lambda: "save|0|copied|Slot1|new|" in _in(b))
    assert read(b, "Slot1") == data
    assert _in(b).count("savefile|0|") == 1 and "_kopia" not in _in(a) + _in(b)
    ids = [next(l for l in _in(x).splitlines() if "worldid" in l) for x in (a, b)]
    assert ids[0] == ids[1]
    _lua(b, "save|1|list")
    assert _run(a, b, lambda: "|guest|\n" in _in(b))


def test_every_save_follows_over_a_lossy_link(two):
    a, b = two(loss=0.2)
    join(a, b, "Slot1", b"one")
    assert _run(a, b, lambda: read(b, "Slot1") == b"one")
    auto = "Auto-Slot1-20261225-101112"
    later = os.urandom(200_000)
    play(a, auto, later)
    _lua(a, f"save|1|copy|{auto}|1|0")
    assert _run(a, b, lambda: read(b, "Slot1") == later)
    assert not os.listdir(b.copies.rx.dest_dir)


def test_newer_save_replaces_one_on_its_way(two):
    a, b = two()
    join(a, b, "Slot1", b"one")
    assert _run(a, b, lambda: a.copies.wanted and not a.outgoing and read(b, "Slot1") == b"one")
    for data in (os.urandom(400_000), b"last"):
        play(a, "Slot1", data)
        _lua(a, "save|1|copy|Slot1|1|0")
        a.step()
    assert len(a.outgoing) == 1
    assert _run(a, b, lambda: read(b, "Slot1") == b"last")


def test_an_older_guest_never_gets_a_copy(two, monkeypatch):
    a, b = two()
    monkeypatch.setattr(b.copies, "joined", lambda path: None)
    join(a, b, "Slot1", b"one")
    assert _run(a, b, lambda: "filesent" in _in(a))
    _lua(a, "save|1|copy|Slot1|1|0")
    _run(a, b, lambda: False, seconds=0.3)
    assert not a.outgoing and _in(b).count("savefile|0|") == 1 and read(b, "Slot1") is None


def test_an_older_host_is_asked_and_then_left_alone(two, monkeypatch):
    a, b = two()
    monkeypatch.setattr(copies, "ASK_EVERY", 0.01)
    monkeypatch.setattr(a.copies, "asked", lambda line: None)
    join(a, b, "Slot1", b"one")
    assert _run(a, b, lambda: b.copies.asks == copies.ASKS)
    assert read(b, "Slot1") is None


def test_two_games_sharing_the_folder_copy_nothing(two):
    a, b = two()
    b.copies.worlds = a.copies.worlds
    join(a, b, "Slot1", b"one")
    assert _run(a, b, lambda: "worldid" in _in(b))
    assert "copied" not in _in(b)
    play(a, "Slot1", os.urandom(100_000))
    _lua(a, "save|1|copy|Slot1|1|0")
    a.step()
    assert len(a.outgoing[0].lines) == 1


def test_leaving_waits_for_the_last_copy(two):
    a, b = two()
    join(a, b, "Slot1", b"one")
    assert _run(a, b, lambda: read(b, "Slot1") == b"one" and not a.outgoing)
    last = os.urandom(900_000)
    play(a, "Slot1", last)
    for line in ("save|1|copy|Slot1|1|0", "save|1|guard|off", "steam|1|leave"):
        _lua(a, line)
    a.step()
    assert a.leave_by
    _lua(b, "steam|1|leave")
    assert _run(a, b, lambda: not a.leave_by and not b.leave_by)
    assert read(b, "Slot1") == last


def test_leaving_does_not_wait_for_a_player_that_is_gone(two, monkeypatch):
    monkeypatch.setattr(copies, "QUIET", 0.2)
    a, b = two()
    join(a, b, "Slot1", b"one")
    assert _run(a, b, lambda: read(b, "Slot1") == b"one" and not a.outgoing)
    play(a, "Slot1", os.urandom(900_000))
    _lua(a, "save|1|copy|Slot1|1|0")
    _lua(a, "steam|1|leave")
    started = time.monotonic()
    coopnet.finish_copies(a, lambda: False)
    assert time.monotonic() - started < 2 and not a.outgoing


def test_a_new_session_ends_the_waiting(two):
    a, b = two()
    join(a, b, "Slot1", b"one")
    assert _run(a, b, lambda: read(b, "Slot1") == b"one")
    _lua(b, "steam|1|leave")
    b.step()
    assert b.leave_by
    _lua(b, "save|1|guard|on")
    b.step()
    assert not b.leave_by and not b.copies.has_host


def test_rubbish_from_the_other_player_is_dropped(two):
    a, b = two()
    a.send_data(b"not json\n123", copies.NAME)
    a.game.send(b"copyask|x")
    b.game.send(b"copyask|x")
    assert _run(a, b, lambda: not a.outgoing)
    _lua(a, "door|1|x")
    assert _run(a, b, lambda: "door|1|x" in _in(b))
    assert "copied" not in _in(b)


def test_both_are_told_which_world_a_new_slot_came_from(two):
    a, b = two()
    join(a, b, "Slot1", b"one")
    assert _run(a, b, lambda: "worldid" in _in(b))
    first = next(l for l in _in(b).splitlines() if "worldid" in l).split("|")[3]
    play(a, "Slot4", b"two")
    _lua(a, f"save|1|copy|Slot4|1|1|{first}")
    assert _run(a, b, lambda: read(b, "Slot4") == b"two" and _in(b).count("worldid") == 2)
    lines = [[l for l in _in(x).splitlines() if "worldid" in l][-1] for x in (a, b)]
    assert lines[0] == lines[1] and lines[0].endswith("|" + first)
