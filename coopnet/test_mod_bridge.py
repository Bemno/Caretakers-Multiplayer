import os
import time

import modpack
from test_bridge import _in, _lua, _pair, _run


def _mod(mods, name="CoolMod"):
    base = mods / name
    (base / "Scripts").mkdir(parents=True, exist_ok=True)
    (base / "enabled.txt").write_text("", encoding="utf-8")
    (base / "Scripts" / "main.lua").write_text("return 1\n", encoding="utf-8")


def _wire(a, b, tmp_path):
    """Both bridges look at their own ue4ss/Mods, as in a real install."""
    host_mods, guest_mods = tmp_path / "host_mods", tmp_path / "guest_mods"
    host_mods.mkdir(exist_ok=True)
    guest_mods.mkdir(exist_ok=True)
    _mod(host_mods)
    for bridge, mods in ((a, host_mods), (b, guest_mods)):
        bridge.mods_dir = str(mods)
        bridge.mod_stage = os.path.join(str(mods), modpack.DOWNLOAD)
    return host_mods, guest_mods


def test_mod_pack_is_dropped_until_the_guest_says_yes(tmp_path):
    a, b = _pair(tmp_path)
    host_mods, guest_mods = _wire(a, b, tmp_path)
    path, _ = modpack.pack(str(host_mods), ["CoolMod"], str(tmp_path / "out"))
    _lua(a, f"sendfile|9|{path}|{modpack.STAGE}")
    end = time.monotonic() + 3
    while time.monotonic() < end:
        a.step()
        b.step()
        time.sleep(0.002)
    assert not os.path.exists(os.path.join(str(guest_mods), modpack.DOWNLOAD))
    assert not (guest_mods / "CoolMod").exists()
    a.link.sock.close()
    b.link.sock.close()


def test_the_guest_gets_and_installs_the_pack(tmp_path):
    a, b = _pair(tmp_path)
    host_mods, guest_mods = _wire(a, b, tmp_path)
    _lua(b, "modpack|5|want")            # the click in the menu
    assert _run(a, b, lambda: "modpack|0|wanted" in _in(b), seconds=5)
    _lua(a, "modpack|6|pack|CoolMod")    # the host answers modget
    assert _run(a, b, lambda: "modpack|0|packed|" in _in(a), seconds=10)
    packed = [l for l in _in(a).splitlines() if l.startswith("modpack|0|packed|")][-1]
    digest = packed.split("|")[3]
    assert _run(a, b, lambda: "modpack|0|received|" in _in(b), seconds=20)
    _lua(b, f"modpack|7|install|{digest}")
    assert _run(a, b, lambda: "modpack|0|installed|1|CoolMod" in _in(b), seconds=10)
    assert (guest_mods / "CoolMod" / "Scripts" / "main.lua").read_text(encoding="utf-8") == "return 1\n"
    a.link.sock.close()
    b.link.sock.close()
