import os
import zipfile

import modpack


def _mod(mods, name, files={"Scripts/main.lua": "return 1\n"}):
    base = mods / name
    base.mkdir(parents=True, exist_ok=True)
    (base / "enabled.txt").write_text("", encoding="utf-8")
    for rel, text in files.items():
        p = base / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(text, encoding="utf-8")
    return base


def test_manifest_only_lists_enabled_mods(tmp_path):
    mods = tmp_path / "Mods"
    mods.mkdir()
    _mod(mods, "CoolMod")
    (mods / "CoopSync").mkdir()
    (mods / "CoopSync" / "enabled.txt").write_text("", encoding="utf-8")
    (mods / "shared").mkdir()
    (mods / "OffMod").mkdir()          # no enabled.txt: not loaded, not sent
    assert list(modpack.manifest(str(mods))) == ["CoolMod"]


def test_fingerprint_follows_content(tmp_path):
    mods = tmp_path / "Mods"
    mods.mkdir()
    _mod(mods, "A")
    first = modpack.fingerprint(str(mods), "A")
    assert modpack.fingerprint(str(mods), "A") == first
    (mods / "A" / "Scripts" / "main.lua").write_text("return 2\n", encoding="utf-8")
    assert modpack.fingerprint(str(mods), "A") != first


def test_encode_decodes_back(tmp_path):
    mods = tmp_path / "Mods"
    mods.mkdir()
    _mod(mods, "A")
    _mod(mods, "B Mod", files={"x.txt": "hi"})
    man = modpack.manifest(str(mods))
    line = modpack.encode(man)
    assert "|" not in line and "\n" not in line
    assert modpack.decode(line) == man


def test_roundtrip_installs_mod(tmp_path):
    host = tmp_path / "host"
    host.mkdir()
    _mod(host, "CoolMod")
    path, total = modpack.pack(str(host), ["CoolMod"], str(tmp_path / "out"))
    assert total > 0
    guest = tmp_path / "guest"
    guest.mkdir()
    names, backup = modpack.install(str(guest), path)
    assert names == ["CoolMod"] and backup is None
    assert (guest / "CoolMod" / "Scripts" / "main.lua").read_text(encoding="utf-8") == "return 1\n"
    assert not os.path.exists(path)


def test_replaces_and_keeps_the_old_one(tmp_path):
    host, guest = tmp_path / "host", tmp_path / "guest"
    host.mkdir()
    guest.mkdir()
    _mod(host, "CoolMod")
    _mod(guest, "CoolMod", files={"Scripts/main.lua": "old\n"})
    path, _ = modpack.pack(str(host), ["CoolMod"], str(tmp_path / "out"))
    names, backup = modpack.install(str(guest), path)
    assert names == ["CoolMod"] and backup
    kept = os.path.join(backup, "CoolMod", "Scripts", "main.lua")
    assert open(kept, encoding="utf-8").read() == "old\n"
    assert (guest / "CoolMod" / "Scripts" / "main.lua").read_text(encoding="utf-8") == "return 1\n"


def test_hash_mismatch_changes_nothing(tmp_path):
    host, guest = tmp_path / "host", tmp_path / "guest"
    host.mkdir()
    guest.mkdir()
    _mod(host, "CoolMod")
    path, _ = modpack.pack(str(host), ["CoolMod"], str(tmp_path / "out"))
    raised = False
    try:
        modpack.install(str(guest), path, expect="0" * 16)
    except ValueError:
        raised = True
    assert raised
    assert not (guest / "CoolMod").exists()


def test_zip_slip_is_refused(tmp_path):
    mods = tmp_path / "Mods"
    mods.mkdir()
    pack = tmp_path / "evil.zip"
    with zipfile.ZipFile(pack, "w") as z:
        z.writestr("Evil/../../outside.txt", "x")
    try:
        modpack.install(str(mods), str(pack))
    except ValueError:
        pass
    else:
        raise AssertionError(".. in a pack was accepted")
    assert not (tmp_path / "outside.txt").exists()


def test_coopsync_is_never_replaced(tmp_path):
    mods = tmp_path / "Mods"
    mods.mkdir()
    pack = tmp_path / "pack.zip"
    with zipfile.ZipFile(pack, "w") as z:
        z.writestr("CoopSync/Scripts/main.lua", "x")
    try:
        modpack.install(str(mods), str(pack))
    except ValueError:
        pass
    else:
        raise AssertionError("CoopSync was replaced")
    assert not (mods / "CoopSync").exists()
