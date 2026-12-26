import os

import pytest

import saves
import worlds


class Player:
    def __init__(self, root):
        self.saves = saves.Saves(str(root / "Saved" / "SaveGames" / "Coop"))
        self.worlds = worlds.Worlds(self.saves)

    def play(self, name, data, own=True, **slot):
        with open(os.path.join(self.saves.cur(), name + ".sav"), "wb") as f:
            f.write(data)
        return self.worlds.saved(name, own, **slot)

    def read(self, name):
        with open(os.path.join(self.saves.cur(), name + ".sav"), "rb") as f:
            return f.read()

    def names(self):
        return {n: role for n, _, _, role, _ in self.worlds.listing()}


@pytest.fixture
def two(tmp_path):
    return Player(tmp_path / "a"), Player(tmp_path / "b")


def give(src, dst, name, info, tmp_path):
    p = tmp_path / "incoming.sav"
    p.write_bytes(src.read(name))
    return dst.worlds.accept(worlds.check(info), str(p))[:2]


def test_copy_takes_the_same_slot_and_time(two, tmp_path):
    a, b = two
    info = a.play("Slot1", b"one")
    info["time"] = 1_700_000_000
    assert give(a, b, "Slot1", info, tmp_path) == ("Slot1", "new")
    assert b.read("Slot1") == b"one"
    assert b.worlds.listing()[0][1] == 1_700_000_000
    assert (a.names(), b.names()) == ({"Slot1": "host"}, {"Slot1": "guest"})


def test_later_saves_and_autosaves_follow_into_the_slot(two, tmp_path):
    a, b = two
    give(a, b, "Slot1", a.play("Slot1", b"one"), tmp_path)
    auto = "Auto-Slot1-20261225-101112"
    assert give(a, b, auto, a.play(auto, b"two"), tmp_path) == ("Slot1", "same")
    assert b.read("Slot1") == b"two" and list(b.names()) == ["Slot1"]


def test_another_world_in_the_slot_is_never_touched(two, tmp_path):
    a, b = two
    b.play("Slot1", b"mine")
    (tmp_path / "b" / "Saved" / "CoopWorlds" / "slot2.sav").write_bytes(b"from an older version")
    assert give(a, b, "Slot1", a.play("Slot1", b"one"), tmp_path) == ("Slot3", "new")
    assert b.read("Slot1") == b"mine" and b.read("slot2") == b"from an older version"
    assert give(a, b, "Slot1", a.play("Slot1", b"two"), tmp_path) == ("Slot3", "same")


def test_host_swaps_back_and_forth(two, tmp_path):
    a, b = two
    give(a, b, "Slot1", a.play("Slot1", b"one"), tmp_path)
    auto = "Auto-Slot1-20261226-101112"
    info = b.play(auto, b"b played on")
    assert b.names() == {"Slot1": "guest", auto: "host"}
    assert give(b, a, auto, info, tmp_path) == ("Slot1", "same")
    assert a.read("Slot1") == b"b played on" and a.names() == {"Slot1": "guest"}
    assert give(a, b, "Slot1", a.play("Slot1", b"a again"), tmp_path) == ("Slot1", "same")


def test_played_on_separately_writes_over_the_slot_and_keeps_ours(two, tmp_path):
    a, b = two
    give(a, b, "Slot1", a.play("Slot1", b"one"), tmp_path)
    auto = "Auto-Slot1-20261226-101112"
    b.play("Slot1", b"b alone")
    b.play(auto, b"b alone, later")
    (tmp_path / "in.sav").write_bytes(b"a alone")
    name, how, kept = b.worlds.accept(a.play("Slot1", b"a alone"), str(tmp_path / "in.sav"))
    assert (name, how) == ("Slot1", "same") and kept.startswith("Slot1-kept-")
    assert b.read("Slot1") == b"a alone" and b.read(kept) == b"b alone"
    assert b.read(f"Auto-{kept}-20261226-101112") == b"b alone, later"
    assert b.names() == {"Slot1": "guest", kept: "host", f"Auto-{kept}-20261226-101112": "host"}
    (tmp_path / "in.sav").write_bytes(b"a more")
    assert b.worlds.accept(a.play("Slot1", b"a more"), str(tmp_path / "in.sav")) == ("Slot1", "same", None)
    assert b.read(kept) == b"b alone"


def test_an_autosave_played_alone_counts_as_played_on(two, tmp_path):
    a, b = two
    give(a, b, "Slot1", a.play("Slot1", b"one"), tmp_path)
    b.play("Auto-Slot1-20261226-101112", b"b alone")
    (tmp_path / "in.sav").write_bytes(b"a alone")
    kept = b.worlds.accept(a.play("Slot1", b"a alone"), str(tmp_path / "in.sav"))[2]
    assert b.read(kept) == b"one" and b.read(f"Auto-{kept}-20261226-101112") == b"b alone"


def test_new_world_in_a_used_slot_is_another_world(two, tmp_path):
    a, b = two
    give(a, b, "Slot1", a.play("Slot1", b"one"), tmp_path)
    with open(os.path.join(a.saves.cur(), "Slot1.sav"), "wb") as f:
        f.write(b"saved over")
    info = a.worlds.saved("Slot1", True, fresh=True)
    assert give(a, b, "Slot1", info, tmp_path) == ("Slot2", "new")
    assert b.read("Slot1") == b"one"


def test_host_with_an_older_save(two, tmp_path):
    a, b = two
    info = a.play("Slot1", b"one")
    give(a, b, "Slot1", info, tmp_path)
    b.play("Slot1", b"b played on")
    assert give(a, b, "Slot1", info, tmp_path) == ("Slot1", "ahead")
    assert b.read("Slot1") == b"b played on"


def test_damaged_copy_is_refused(two, tmp_path):
    a, b = two
    info = a.play("Slot1", b"one")
    (tmp_path / "x.sav").write_bytes(b"cut")
    with pytest.raises(ValueError):
        b.worlds.accept(info, str(tmp_path / "x.sav"))
    assert b.names() == {}


def test_names_from_the_other_player_stay_in_the_folder(two, tmp_path):
    a, b = two
    info = a.play("Slot1", b"one")
    for bad in ("..\\..\\x", "a/b", "", "_klient", "_KLIENT", ".x"):
        with pytest.raises(ValueError):
            give(a, b, "Slot1", dict(info, name=bad), tmp_path)
    for key, bad in (("id", "x"), ("hash", 3), ("history", "abc"), ("time", "now")):
        with pytest.raises(ValueError):
            worlds.check(dict(info, **{key: bad}))


def test_deleted_slot_is_a_new_world(two, tmp_path):
    a, _ = two
    first = a.play("Slot1", b"one")["id"]
    a.saves.delete("Slot1")
    a.worlds.removed("Slot1")
    assert a.play("Slot1", b"other")["id"] != first


def test_rename_keeps_the_world(two):
    a, _ = two
    first = a.play("Slot1", b"one", own=False)["id"]
    a.saves.rename("Slot1", "Slot4")
    a.worlds.renamed("Slot1", "Slot4")
    assert a.names() == {"Slot4": "guest"}
    assert a.play("Slot4", b"two")["id"] == first and a.names() == {"Slot4": "host"}


def test_all_slots_taken(two, tmp_path):
    a, b = two
    for i in range(1, 11):
        b.play(f"Slot{i}", b"%d" % i)
    assert give(a, b, "Slot1", a.play("Slot1", b"one"), tmp_path) == ("Slot1-2", "new")


def test_a_world_saved_into_another_slot_knows_where_it_came_from(two, tmp_path):
    a, b = two
    first = a.play("Slot1", b"one")
    second = a.play("Slot4", b"two", fresh=True, parent=first["id"])
    third = a.play("Slot5", b"three", fresh=True, parent=second["id"])
    assert (first["from"], second["from"], third["from"]) == ([], [first["id"]], [second["id"], first["id"]])
    give(a, b, "Slot5", third, tmp_path)
    assert {n: up for n, _, _, _, up in b.worlds.listing()} == {"Slot5": third["from"]}
    assert a.worlds.saved("Slot5")["from"] == third["from"]


def test_the_version_set_aside_knows_where_it_came_from(two, tmp_path):
    a, b = two
    info = a.play("Slot1", b"one")
    give(a, b, "Slot1", info, tmp_path)
    b.play("Slot1", b"alone")
    give(a, b, "Slot1", a.play("Slot1", b"two"), tmp_path)
    kept = next(up for n, _, _, _, up in b.worlds.listing() if "kept" in n)
    assert kept == [info["id"]]


def test_an_older_version_sends_no_parents_and_bad_ones_are_refused(two, tmp_path):
    a, b = two
    info = a.play("Slot1", b"one")
    old = {k: v for k, v in info.items() if k != "from"}
    assert give(a, b, "Slot1", old, tmp_path) == ("Slot1", "new")
    with pytest.raises(ValueError):
        worlds.check({**info, "from": ["../x"]})
