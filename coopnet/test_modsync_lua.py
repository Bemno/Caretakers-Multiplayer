"""modsync.lua as host and guest, with the mod lists coopnet would send."""
import os

import pytest

import modpack

lupa = pytest.importorskip("lupa")
SCRIPTS = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "mod", "CoopSync", "Scripts")
HASH, OTHER = "abcd1234abcd1234", "ffff1234abcd1234"


class Player:
    """modsync.lua in one game. `own` is what coopnet says this player has."""

    def __init__(self, own=None):
        lua = lupa.LuaRuntime(unpack_returned_tuples=True)
        g = lua.globals()
        self.sent = []
        g.net_send = lambda *a: self.sent.append([str(x) for x in a])
        for name in ("text", "modsync"):
            with open(os.path.join(SCRIPTS, name + ".lua"), encoding="utf-8") as f:
                g["src_" + name] = f.read()
        self.mod = lua.execute("""
            T = load(src_text, "text")()
            package.loaded.text = T
            local M = load(src_modsync, "modsync")()
            M.init({ send = net_send }, function() end)
            return M""")
        self.lua = lua
        self.sent.clear()
        if own is not None:
            self.get("modpack", "0", "manifest", own)

    def get(self, *msg):
        return self.mod.handle(self.lua.table_from(msg))

    def kinds(self):
        return [m[0] for m in self.sent]

    def notice(self):
        return self.lua.eval("function(M) local k = M.notice() return k and T(M.notice()) end")(self.mod)


def _line(**mods):
    return modpack.encode(mods)


def _ask(host_line, own):
    guest = Player(own)
    guest.get("modman", "5", host_line)
    return guest


def test_a_mod_with_game_files_is_the_players_to_install():
    """Its parts lie outside UE4SS's folder and are never sent: with the script alone the
    guest looked up to date and had none of them (NWG Extender Pack, 2026-12-30)."""
    guest = _ask(_line(Pack=(HASH, 2048, False, "77"), Small=(OTHER, 10, False, "")), "")
    assert guest.kinds() == ["modno"]
    assert not guest.mod.pending() and not guest.mod.accept()
    assert guest.mod.busy() and "Pack" in guest.mod.summary() and "Small" not in guest.mod.summary()
    guest.mod.forget()                     # the join is cancelled: still said
    assert not guest.mod.busy() and "Pack" in guest.notice()


@pytest.mark.parametrize("own", [
    _line(Pack=(HASH, 2048, False, "")),       # the script an older version sent, without the parts
    _line(Pack=(HASH, 2048, False, "78")),     # another version of the parts
    _line(Pack=(OTHER, 2048, False, "77")),    # another version of the script
])
def test_half_a_mod_or_another_version_is_not_the_same(own):
    guest = _ask(_line(Pack=(HASH, 2048, False, "77")), own)
    assert guest.kinds() == ["modno"] and "Pack" in guest.mod.summary()


def test_the_same_mod_with_game_files_is_no_question():
    line = _line(Pack=(HASH, 2048, False, "77"))
    guest = _ask(line, line)
    assert guest.kinds() == ["modok"] and not guest.mod.busy() and guest.notice() is None


def test_an_older_host_names_no_game_files():
    guest = _ask("Pack=%s:2048" % HASH, _line(Pack=(HASH, 2048, False, "77")))
    assert guest.kinds() == ["modok"]


def test_a_list_that_waited_for_our_own_is_judged_the_same():
    guest = _ask(_line(Pack=(HASH, 2048, False, "77")), None)
    assert guest.kinds() == ["modpack"]        # asks coopnet for our own list first
    guest.get("modpack", "0", "manifest", "")
    assert guest.kinds() == ["modpack", "modno"]


def test_other_mods_are_still_asked_about_and_sent():
    guest = _ask(_line(Small=(HASH, 2048, False, "")), "")
    assert guest.mod.pending() and guest.mod.accept()
    assert ["modget", "Small"] in guest.sent


def test_the_reason_goes_once_the_mod_is_here():
    line = _line(Pack=(HASH, 2048, False, "77"))
    guest = _ask(line, "")
    guest.mod.forget()
    guest.get("modpack", "0", "manifest", line)
    guest.get("modman", "5", line)
    assert guest.notice() is None and guest.kinds()[-1] == "modok"


def test_a_declined_question_names_no_mod():
    guest = _ask(_line(Pack=(HASH, 2048, False, "77")), "")
    guest.mod.forget()
    guest.get("modman", "5", _line(Small=(HASH, 2048, False, "")))
    guest.mod.decline()
    assert "Pack" not in guest.notice()


def test_the_host_passes_on_what_coopnet_marked():
    """The marks were left out, so the guest never saw the warning about a DLL."""
    line = _line(Dll=(HASH, 10, True, ""), Pack=(HASH, 2048, True, "77"), Plain=(OTHER, 5, False, ""))
    host = Player(line)
    host.mod.hostHello()
    assert host.sent == [["modman", line]]
    guest = _ask(_line(Dll=(HASH, 10, True, "")), "")
    assert any("DLL" in t and "Dll" in t for t in guest.mod.lines().values())


def test_every_language_names_the_mod():
    with open(os.path.join(SCRIPTS, "text.lua"), encoding="utf-8") as f:
        src = f.read()
    lines = [s for s in src.splitlines() if s.startswith("mods_byhand = ")]
    assert len(lines) == src.count("\nmods_mismatch = ") and all(s.count("%s") == 1 for s in lines)
