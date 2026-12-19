import hashlib
import json
import time

import update

SETUP = b"MZ fake installer"


def release(tag, data=SETUP, digest=None):
    return {"tag_name": tag, "assets": [
        {"name": "Caretakers-Multiplayer-0.9.0-manual.zip", "browser_download_url": "zip", "digest": "sha256:00"},
        {"name": f"Caretakers-Multiplayer-Setup-{tag[1:]}.exe", "browser_download_url": "setup", "size": len(data),
         "digest": digest or "sha256:" + hashlib.sha256(data).hexdigest()},
    ]}


def fake(rel, data=SETUP):
    def fetch(url, dest=None, progress=None):
        if dest is None:
            return json.dumps(rel).encode()
        with open(dest, "wb") as f:
            f.write(data)
        progress(len(data), len(data))
    return fetch


def mod(tmp_path, version="0.2.5", enabled="1"):
    d = tmp_path / "Voyage" / "Binaries" / "Win64" / "ue4ss" / "Mods" / "CoopSync"
    d.mkdir(parents=True)
    if version:
        (d / "update.ini").write_text(f"[update]\nversion={version}\nenabled={enabled}\n")
    return d


def events(u):
    for _ in range(200):
        if not u.busy:
            break
        time.sleep(0.01)
    return [e.decode() for e in u.take_events()]


def test_newer_release_is_offered_and_downloaded(tmp_path):
    u = update.Updater(mod(tmp_path), fake(release("v0.3.0")))
    u.check()
    assert events(u) == ["update|0|available|0.3.0"]
    u.command(["get"])
    ev = events(u)
    assert ev[-1] == "update|0|ready|0.3.0" and "update|0|progress|100" in ev
    assert open(u.ready, "rb").read() == SETUP


def test_same_or_older_is_quiet(tmp_path):
    u = update.Updater(mod(tmp_path), fake(release("v0.2.5")))
    u.check()
    assert events(u) == []


def test_asked_check_answers_when_up_to_date(tmp_path):
    u = update.Updater(mod(tmp_path), fake(release("v0.2.5")))
    u.command(["check"])
    assert events(u) == ["update|0|latest|0.2.5"]


def test_asked_check_without_ini_says_unavailable(tmp_path):
    u = update.Updater(mod(tmp_path, version=None), lambda *a, **k: None)
    u.command(["check"])
    assert events(u) == ["update|0|unavailable"]


def test_no_ini_means_no_check(tmp_path):
    called = []
    u = update.Updater(mod(tmp_path, version=None), lambda *a, **k: called.append(a))
    u.check()
    assert not u.enabled and called == []


def test_disabled_ini(tmp_path):
    u = update.Updater(mod(tmp_path, enabled="0"), fake(release("v9.0.0")))
    u.check()
    assert events(u) == []


def test_bad_checksum_is_refused(tmp_path):
    u = update.Updater(mod(tmp_path), fake(release("v0.3.0", digest="sha256:" + "0" * 64)))
    u.check()
    events(u)
    u.command(["get"])
    assert events(u)[-1].startswith("update|0|error|checksum")
    assert u.ready is None


def test_game_dir(tmp_path):
    assert update.game_dir(mod(tmp_path)) == tmp_path


def _zip(version):
    import io, zipfile
    buf = io.BytesIO()
    base = "Voyage/Binaries/Win64/ue4ss/Mods/CoopSync"
    with zipfile.ZipFile(buf, "w") as z:
        z.writestr(f"{base}/Scripts/main.lua", f"-- {version}")
        z.writestr(f"{base}/coopnet/coopnet.exe", b"MZ new")
        z.writestr(f"{base}/update.ini", f"[update]\nversion={version}\n")
        z.writestr("../outside.txt", "no")
    return buf.getvalue()


def wine_release(tag, data):
    return {"tag_name": tag, "assets": [
        {"name": f"Caretakers-Multiplayer-Setup-{tag[1:]}.exe", "browser_download_url": "https://x/setup.exe", "digest": "sha256:00"},
        {"name": f"Caretakers-Multiplayer-{tag[1:]}-manual.zip", "browser_download_url": f"https://x/Caretakers-Multiplayer-{tag[1:]}-manual.zip",
         "size": len(data), "digest": "sha256:" + hashlib.sha256(data).hexdigest()},
    ]}


def test_wine_installs_the_manual_zip(tmp_path, monkeypatch):
    started = []
    monkeypatch.setattr(update.os, "startfile", started.append, raising=False)
    d = mod(tmp_path)
    (d / "coopnet").mkdir()
    (d / "coopnet" / "coopnet.exe").write_bytes(b"MZ old")
    data = _zip("0.3.0")
    u = update.Updater(d, fake(wine_release("v0.3.0", data), data), wine=True)
    u.check()
    assert events(u) == ["update|0|available|0.3.0"]
    u.command(["get"])
    assert events(u)[-1] == "update|0|ready|0.3.0"
    assert u.ready.endswith("-manual.zip")
    assert u.install()
    assert (d / "coopnet" / "coopnet.exe").read_bytes() == b"MZ new"
    assert (d / "coopnet" / "coopnet.exe.old").read_bytes() == b"MZ old"
    assert "version=0.3.0" in (d / "update.ini").read_text()
    assert (d / "Scripts" / "main.lua").read_text() == "-- 0.3.0"
    assert not (tmp_path.parent / "outside.txt").exists()
    assert started == ["steam://rungameid/1783560"]
    update.Updater(d, fake(wine_release("v0.3.0", data), data), wine=True)
    assert not list(d.rglob("*.old"))


def test_wine_without_ini_reads_release_lua(tmp_path):
    d = mod(tmp_path, version=None)
    (d / "Scripts").mkdir()
    (d / "Scripts" / "release.lua").write_text('return "0.2.30"\n')
    assert update.Updater(d, fake(release("v0.3.0")), wine=True).version == (0, 2, 30)
    assert not update.Updater(d, fake(release("v0.3.0")), wine=False).enabled


def test_old_ini_loses_to_newer_release_lua(tmp_path):
    d = mod(tmp_path)
    (d / "Scripts").mkdir()
    (d / "Scripts" / "release.lua").write_text('return "0.2.67"\n')
    u = update.Updater(d, fake(release("v0.2.67")), wine=True)
    assert u.version == (0, 2, 67)
    u.check()
    assert events(u) == []
