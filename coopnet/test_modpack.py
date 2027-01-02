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


def test_mods_txt_enables_a_mod_without_a_marker(tmp_path):
    mods = tmp_path / "Mods"
    mods.mkdir()
    (mods / "OldMod" / "Scripts").mkdir(parents=True)
    (mods / "OldMod" / "Scripts" / "main.lua").write_text("return 1\n", encoding="utf-8")
    (mods / "OffMod").mkdir()
    (mods / "mods.txt").write_text("OldMod : 1\nOffMod : 0\n", encoding="utf-8")
    assert list(modpack.manifest(str(mods))) == ["OldMod"]


def test_a_dll_is_marked_and_survives_the_wire(tmp_path):
    mods = tmp_path / "Mods"
    mods.mkdir()
    _mod(mods, "LuaMod")
    base = _mod(mods, "NativeMod")
    (base / "dlls").mkdir()
    (base / "dlls" / "main.dll").write_bytes(b"MZ")
    man = modpack.manifest(str(mods))
    assert man["NativeMod"][2] is True and man["LuaMod"][2] is False
    line = modpack.encode(man)
    assert "NativeMod=" in line and ":d" in line
    assert modpack.decode(line) == man


def test_a_pack_that_fails_leaves_no_part_behind(tmp_path, monkeypatch):
    host = tmp_path / "host"
    host.mkdir()
    _mod(host, "CoolMod", files={"Scripts/main.lua": "x" * 200})
    monkeypatch.setattr(modpack, "MAX_PACKED", 10)
    out = tmp_path / "out"
    try:
        modpack.pack(str(host), ["CoolMod"], str(out))
    except ValueError:
        pass
    else:
        raise AssertionError("an oversized pack was accepted")
    assert not list(out.glob("*"))


def test_an_installed_mod_is_switched_on(tmp_path):
    host = tmp_path / "host"
    host.mkdir()
    base = host / "OldMod"
    (base / "Scripts").mkdir(parents=True)
    (base / "Scripts" / "main.lua").write_text("return 1\n", encoding="utf-8")
    (host / "mods.txt").write_text("OldMod : 1", encoding="utf-8")
    path, _ = modpack.pack(str(host), ["OldMod"], str(tmp_path / "out"))
    guest = tmp_path / "guest"
    guest.mkdir()
    (guest / "mods.txt").write_text("Other : 0\n", encoding="utf-8")
    modpack.install(str(guest), path)
    assert (guest / "OldMod" / "enabled.txt").exists()
    assert "OldMod : 1" in (guest / "mods.txt").read_text(encoding="utf-8")


def test_the_marker_file_does_not_change_the_fingerprint(tmp_path):
    mods = tmp_path / "Mods"
    mods.mkdir()
    base = _mod(mods, "ListedMod")
    with_marker = modpack.fingerprint(str(mods), "ListedMod")
    (base / "enabled.txt").unlink()
    assert modpack.fingerprint(str(mods), "ListedMod") == with_marker


def test_catalog_lists_off_mods_with_version(tmp_path):
    mods = tmp_path / "Mods"
    mods.mkdir()
    _mod(mods, "OnMod")
    (mods / "OnMod" / "CHANGELOG.md").write_text("# Changelog\n\n## 1.2.3\n- x\n", encoding="utf-8")
    (mods / "OffMod").mkdir()
    (mods / "OffMod" / "enabled.txt.av").write_text("", encoding="utf-8")
    (mods / "Keybinds").mkdir()
    (mods / "CoopSync").mkdir()
    got = {n: (on, v) for n, on, v in modpack.catalog(str(mods))}
    assert got == {"OnMod": (True, "1.2.3"), "OffMod": (False, "")}


def test_set_enabled_flips_marker_and_mods_txt(tmp_path):
    mods = tmp_path / "Mods"
    mods.mkdir()
    _mod(mods, "A")
    _mod(mods, "B")
    (mods / "B" / "enabled.txt").unlink()
    (mods / "mods.txt").write_text("; keep\nA : 1\nB : 0\nKeybinds : 1\n", encoding="utf-8")
    changed = modpack.set_enabled(str(mods), ["B"])
    assert sorted(changed) == ["A", "B"]
    assert (mods / "B" / "enabled.txt").exists() and not (mods / "A" / "enabled.txt").exists()
    assert (mods / "A" / "enabled.txt.av").exists()
    lines = (mods / "mods.txt").read_text(encoding="utf-8").splitlines()
    assert lines == ["; keep", "A : 0", "B : 1", "Keybinds : 1"]
    assert modpack.set_enabled(str(mods), ["B"]) == []


def test_mods_that_come_with_ours_are_not_listed_and_keep_their_state(tmp_path):
    mods = tmp_path / "Mods"
    mods.mkdir()
    shipped = ["BPModLoaderMod : 1", "ConsoleEnablerMod : 1", "LineTraceMod : 0", "Keybinds : 1"]
    for line in shipped:
        (mods / line.split(" ")[0]).mkdir()
    (mods / "mods.txt").write_text("\n".join(shipped) + "\n", encoding="utf-8")
    assert modpack.catalog(str(mods)) == []
    _mod(mods, "Added")
    assert [n for n, _on, _v in modpack.catalog(str(mods))] == ["Added"]
    assert modpack.set_enabled(str(mods), []) == ["Added"]
    assert (mods / "mods.txt").read_text(encoding="utf-8").splitlines() == shipped


def _game(tmp_path):
    """A game folder like the real one: <project>/Binaries/Win64/ue4ss/Mods and Content/Paks/~mods."""
    proj = tmp_path / "Voyage"
    mods = proj / "Binaries" / "Win64" / "ue4ss" / "Mods"
    mods.mkdir(parents=True)
    paks = proj / "Content" / "Paks" / "~mods"
    paks.mkdir(parents=True)
    return proj, mods, paks


def test_catalog_lists_pak_mods_and_assetbridge(tmp_path):
    proj, mods, paks = _game(tmp_path)
    _mod(mods, "Lua")
    for ext in (".pak", ".utoc", ".ucas"):
        (paks / ("Big_P" + ext)).write_bytes(b"x")
    (paks / "CableOrganizer").mkdir()
    (paks / "AssetBridge").mkdir()
    off = proj / "Content" / "~mods.av"
    off.mkdir()
    (off / "Old_P.pak").write_bytes(b"x")
    (proj / "Binaries" / "Win64" / "version.dll").write_bytes(b"MZ..AssetBridge..")
    got = {n: on for n, on, _v in modpack.catalog(str(mods))}
    assert got == {"Lua": True, "dll:AssetBridge": True, "pak:Big_P": True, "pak:CableOrganizer": True, "pak:Old_P": False}


def test_a_foreign_version_dll_is_not_listed(tmp_path):
    proj, mods, _paks = _game(tmp_path)
    (proj / "Binaries" / "Win64" / "version.dll").write_bytes(b"MZ other proxy")
    assert [n for n, _on, _v in modpack.catalog(str(mods))] == []


def test_set_enabled_moves_paks_and_renames_the_bridge(tmp_path):
    proj, mods, paks = _game(tmp_path)
    _mod(mods, "Lua")
    for ext in (".pak", ".utoc", ".ucas"):
        (paks / ("Big_P" + ext)).write_bytes(b"x")
    (paks / "CableOrganizer").mkdir()
    (paks / "CableOrganizer" / "c.pak").write_bytes(b"x")
    (paks / "AssetBridge").mkdir()
    win64 = proj / "Binaries" / "Win64"
    (win64 / "version.dll").write_bytes(b"AssetBridge")
    off = proj / "Content" / "~mods.av"
    changed = modpack.set_enabled(str(mods), ["Lua", "pak:CableOrganizer"])
    assert sorted(changed) == ["dll:AssetBridge", "pak:Big_P"]
    assert not (win64 / "version.dll").exists() and (win64 / "version.dll.av").exists()
    assert sorted(os.listdir(paks)) == ["CableOrganizer"]
    assert sorted(os.listdir(off)) == ["AssetBridge", "Big_P.pak", "Big_P.ucas", "Big_P.utoc"]
    got = {n: on for n, on, _v in modpack.catalog(str(mods))}
    assert got == {"Lua": True, "dll:AssetBridge": False, "pak:Big_P": False, "pak:CableOrganizer": True}
    changed = modpack.set_enabled(str(mods), ["Lua", "pak:CableOrganizer", "pak:Big_P", "dll:AssetBridge"])
    assert sorted(changed) == ["dll:AssetBridge", "pak:Big_P"]
    assert (win64 / "version.dll").exists()
    assert sorted(os.listdir(paks)) == ["AssetBridge", "Big_P.pak", "Big_P.ucas", "Big_P.utoc", "CableOrganizer"]
    assert modpack.set_enabled(str(mods), ["Lua", "pak:CableOrganizer", "pak:Big_P", "dll:AssetBridge"]) == []


def test_catalog_line_carries_mod_site_address(tmp_path):
    mods = tmp_path / "Mods"
    mods.mkdir()
    _mod(mods, "Linked")
    (mods / "Linked" / "README.txt").write_text("Linked v2.1.0 - a mod\nhttps://www.nexusmods.com/thelastcaretaker/mods/12.\n", encoding="utf-8")
    _mod(mods, "Hooked")
    (mods / "Hooked" / "README.md").write_text("post to https://discord.com/api/webhooks/1/abc\n", encoding="utf-8")
    line = modpack.encode_catalog(modpack.catalog(str(mods)), str(mods))
    assert "Linked=1:2.1.0@https://www.nexusmods.com/thelastcaretaker/mods/12" in line.split(";")
    assert "Hooked=1:" in line.split(";")
    assert modpack.encode_catalog([("A", True, "1")]) == "A=1:1"


def _installed(tmp_path):
    """<game>/Binaries/Win64/ue4ss/Mods, as installed, and <game>/Mods."""
    mods = tmp_path / "Voyage" / "Binaries" / "Win64" / "ue4ss" / "Mods"
    mods.mkdir(parents=True)
    return mods, tmp_path / "Voyage" / "Mods"


def _pak(content, name, data=b"12345", rel="Content/Paks/Windows/P.pak"):
    p = content / name / rel
    p.parent.mkdir(parents=True, exist_ok=True)
    p.write_bytes(data)


def test_a_mod_with_game_files_is_marked(tmp_path):
    mods, content = _installed(tmp_path)
    _mod(mods, "Pack")
    _mod(mods, "Small")
    before = modpack.manifest(str(mods))
    _pak(content, "Pack")
    (content / "Small").mkdir()            # a folder without paks is none
    man = modpack.manifest(str(mods))
    assert man["Pack"][3].isdigit() and man["Small"][3] == ""
    # The hash stays the one older versions work out for the same script.
    assert man["Pack"][:3] == before["Pack"][:3]
    line = modpack.encode(man)
    assert "Pack=%s:%d:c%s" % (man["Pack"][0], man["Pack"][1], man["Pack"][3]) in line
    assert modpack.decode(line) == man


def test_a_dll_and_game_files_both_fit_in_the_flags(tmp_path):
    mods, content = _installed(tmp_path)
    _mod(mods, "Pack", files={"dlls/main.dll": "x"})
    _pak(content, "Pack")
    man = modpack.manifest(str(mods))
    assert man["Pack"][2] is True and man["Pack"][3]
    assert modpack.decode(modpack.encode(man)) == man


def test_other_game_files_are_another_version(tmp_path):
    mods, content = _installed(tmp_path)
    _mod(mods, "Pack")
    seen = {modpack.content_id(str(mods), "Pack")}
    _pak(content, "Pack")
    first = modpack.content_id(str(mods), "Pack")
    seen.add(first)
    _pak(content, "Pack", b"123456")
    seen.add(modpack.content_id(str(mods), "Pack"))
    _pak(content, "Pack")
    assert modpack.content_id(str(mods), "Pack") == first
    _pak(content, "Pack", rel="Content/Paks/Windows/P.ucas")
    seen.add(modpack.content_id(str(mods), "Pack"))
    assert len(seen) == 4
