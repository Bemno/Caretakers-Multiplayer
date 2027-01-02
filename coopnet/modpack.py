"""Mod sync: the host's mods travel to the guest as one zip over the usual
line link, and only after the guest said yes in the menu.

Nothing here writes into ue4ss/Mods unless Lua asked for it (modpack|install),
and the bridge only takes mod chunks once the guest sent modpack|want: an
unsolicited pack from the peer is acknowledged and dropped, not written.
"""
import hashlib
import re
import os
import shutil
import time
import zipfile
import zlib

SKIP = {"CoopSync", "shared"}      # ours, and UE4SS's own library
MARKER = "enabled.txt"             # UE4SS loads a mod folder that has one
MARKER_OFF = MARKER + ".av"        # the way mods are switched off here (and by hand)
# Come with our installer (UE4SS's own) or are our test tool: the menu lists only what the
# player added (user 2026-12-23), and what it does not list keeps its state in mods.txt.
HIDDEN = {"BPML_GenericFunctions", "BPModLoaderMod", "CheatManagerEnablerMod", "ConsoleCommandsMod",
          "ConsoleEnablerMod", "CoopProbe", "Keybinds", "LineTraceMod", "SplitScreenMod", "jsbLuaProfilerMod"}
MANAGER = "mods.txt"               # older UE4SS: "Name : 1" turns a mod on
MAX_PACKED = 64 << 20              # a pack over this is refused, before sending
MAX_UNPACKED = 256 << 20           # and after unpacking
PREFIX = "coopmods"                # chunk name: the receiver knows it by this
STAGE = PREFIX + ".zip"
DOWNLOAD = ".coop-download"        # chunks are collected here
INCOMING = ".coop-incoming"        # unpacked here first, moved in afterwards
BACKUP = ".coop-backup"            # replaced mods are kept here


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for block in iter(lambda: f.read(1 << 20), b""):
            h.update(block)
    return h.hexdigest()


def enabled_in_manager(mods_dir):
    """Names turned on in ue4ss/Mods/mods.txt. The marker file only came with
    UE4SS 3: a folder loaded the older way has no enabled.txt and would be
    missing from the manifest, so the guest joined without it."""
    out = set()
    try:
        with open(os.path.join(mods_dir, MANAGER), encoding="utf-8", errors="replace") as f:
            for line in f:
                name, _, flag = line.partition(":")
                if flag.strip()[:1] == "1":
                    out.add(name.strip())
    except OSError:
        pass
    return out


def mod_dirs(mods_dir):
    """Mod folders UE4SS actually loads: enabled.txt, or switched on in
    mods.txt. CoopSync itself and UE4SS's shared are never synced."""
    out = []
    try:
        names = os.listdir(mods_dir)
    except OSError:
        return out
    listed = enabled_in_manager(mods_dir)
    for name in sorted(names):
        path = os.path.join(mods_dir, name)
        if name in SKIP or name.startswith(".") or not os.path.isdir(path):
            continue
        if os.path.exists(os.path.join(path, MARKER)) or name in listed:
            out.append(name)
    return out


def has_dll(mods_dir, name):
    """A mod that ships a DLL runs native code UE4SS loads. The dialog says so."""
    for root, _dirs, files in os.walk(os.path.join(mods_dir, name)):
        for fn in files:
            if fn.lower().endswith(".dll"):
                return True
    return False


def content_id(mods_dir, name):
    """A number for the mod's own game files (new parts, items), "" when it has none. The
    game loads those from <game>/Mods/<name>, beside Binaries, not from UE4SS's folder, so
    the pack cannot carry them: its script alone looked installed but had no parts (NWG
    Extender Pack, 2026-12-30). By name and size: they can be very large, and this runs at
    every start of the game."""
    at = os.path.abspath(mods_dir)
    while os.path.basename(at).lower() != "binaries":
        up = os.path.dirname(at)
        if up == at:
            return ""
        at = up
    base = os.path.join(os.path.dirname(at), "Mods", name)
    found = []
    for root, _dirs, files in os.walk(base):
        for fn in files:
            if fn.lower().endswith((".pak", ".ucas", ".utoc")):
                full = os.path.join(root, fn)
                try:
                    size = os.path.getsize(full)
                except OSError:
                    size = -1
                found.append(f"{os.path.relpath(full, base)}:{size}".replace("\\", "/").lower())
    return str(zlib.crc32("\n".join(sorted(found)).encode("utf-8"))) if found else ""


def dir_size(path):
    total = 0
    for root, _dirs, files in os.walk(path):
        for name in files:
            try:
                total += os.path.getsize(os.path.join(root, name))
            except OSError:
                pass
    return total


def fingerprint(mods_dir, name):
    """sha256 over the mod's files: relative path and content, sorted, so the
    two games agree without shipping the files to compare them."""
    base = os.path.join(mods_dir, name)
    h = hashlib.sha256()
    for root, dirs, files in os.walk(base):
        dirs.sort()
        for fn in sorted(files):
            full = os.path.join(root, fn)
            rel = os.path.relpath(full, base).replace("\\", "/")
            # Switching a mod on adds this file on the guest; a host that lists the mod in
            # mods.txt has none, and the check after installing called every such mod different.
            if rel == MARKER:
                continue
            h.update(rel.encode("utf-8") + b"\0")
            try:
                h.update(sha256_file(full).encode() + b"\0")
            except OSError:
                h.update(b"?\0")
    return h.hexdigest()


def manifest(mods_dir):
    """name -> (hash, bytes, carries a DLL, content_id) for every active mod."""
    out = {}
    for name in mod_dirs(mods_dir):
        out[name] = (fingerprint(mods_dir, name)[:16], dir_size(os.path.join(mods_dir, name)),
                     has_dll(mods_dir, name), content_id(mods_dir, name))
    return out


def encode(man):
    """One line, no '|' and no newline: the manifest rides in a net message.
    Behind the size, 'd' marks a mod that carries a DLL, and 'c' with a number one with
    game files of its own. Digits only: an older version looks for a 'd' anywhere there."""
    parts = []
    for n, e in sorted(man.items()):
        flags = ("d" if len(e) > 2 and e[2] else "") + (f"c{e[3]}" if len(e) > 3 and e[3] else "")
        parts.append(f"{n}={e[0]}:{e[1]}" + (f":{flags}" if flags else ""))
    return ";".join(parts)


def decode(text):
    out = {}
    for part in (text or "").split(";"):
        name, _, rest = part.partition("=")
        digest, _, tail = rest.partition(":")
        size, _, flags = tail.partition(":")
        content = flags.partition("c")[2]
        if name and digest:
            try:
                out[name] = (digest, int(size or 0), "d" in flags, content)
            except ValueError:
                out[name] = (digest, 0, "d" in flags, content)
    return out


def pack(mods_dir, names, dest_dir):
    """Zip the asked-for mods; returns (path, bytes). Only names that are here
    are packed: the names come over the link."""
    wanted = [n for n in (names or []) if n in mod_dirs(mods_dir)]
    if not wanted:
        raise ValueError("no mods to send")
    os.makedirs(dest_dir, exist_ok=True)
    path = os.path.join(dest_dir, STAGE)
    tmp = path + ".part"
    total = 0
    try:
        with zipfile.ZipFile(tmp, "w", zipfile.ZIP_DEFLATED) as z:
            for name in wanted:
                base = os.path.join(mods_dir, name)
                for root, dirs, files in os.walk(base):
                    dirs.sort()
                    for fn in sorted(files):
                        full = os.path.join(root, fn)
                        rel = os.path.relpath(full, base).replace("\\", "/")
                        total += os.path.getsize(full)
                        if total > MAX_PACKED:
                            raise ValueError(f"mod pack over {MAX_PACKED} bytes")
                        z.write(full, f"{name}/{rel}")
    except BaseException:
        _discard(tmp)       # a half-written pack must not sit in the download folder
        raise
    os.replace(tmp, path)
    return path, total


def _safe_target(root, arc):
    """Where one zip member goes, or ValueError: no '..', no absolute paths,
    and always below root (zip slip)."""
    parts = [p for p in arc.replace("\\", "/").split("/") if p not in ("", ".")]
    if not parts or any(p == ".." for p in parts):
        raise ValueError(f"bad path in pack: {arc!r}")
    dest = os.path.abspath(os.path.join(root, *parts))
    if os.path.commonpath([os.path.abspath(root), dest]) != os.path.abspath(root):
        raise ValueError(f"path escapes the mods folder: {arc!r}")
    return dest, parts[0]


def enable(mods_dir, names):
    """Switch a received mod on, or UE4SS ignores it: the marker file, and an
    entry in mods.txt where that file exists (older UE4SS reads only that)."""
    added = []
    for name in names:
        folder = os.path.join(mods_dir, name)
        if not os.path.isdir(folder):
            continue
        if not os.path.exists(os.path.join(folder, MARKER)):
            try:
                open(os.path.join(folder, MARKER), "w", encoding="utf-8").close()
                added.append(name)
            except OSError:
                pass
    manager = os.path.join(mods_dir, MANAGER)
    if added and os.path.exists(manager):
        try:
            with open(manager, encoding="utf-8", errors="replace") as f:
                lines = f.read().splitlines()
            listed = enabled_in_manager(mods_dir)
            for name in added:
                if name not in listed:
                    lines.append(f"{name} : 1")
            tmp = manager + ".coop"
            with open(tmp, "w", encoding="utf-8", newline="\n") as f:
                f.write("\n".join(lines) + "\n")
            os.replace(tmp, manager)
        except OSError:
            pass
    return added


def install(mods_dir, zip_path, expect=None):
    """Check and unpack a received pack. Returns (names, backup or None).
    It is unpacked next to the mods first and only then moved in, so a broken
    pack leaves the installed mods untouched."""
    digest = sha256_file(zip_path)[:16]
    if expect and digest != expect[:16]:
        _discard(zip_path)
        raise ValueError(f"pack {digest} does not match the host's {expect}")
    staging = os.path.join(mods_dir, INCOMING)
    shutil.rmtree(staging, ignore_errors=True)
    os.makedirs(staging, exist_ok=True)
    try:
        with zipfile.ZipFile(zip_path) as z:
            infos = z.infolist()
            if sum(i.file_size for i in infos) > MAX_UNPACKED:
                raise ValueError("pack unpacks too large")
            for info in infos:
                dest, _top = _safe_target(staging, info.filename)
                if info.is_dir():
                    os.makedirs(dest, exist_ok=True)
                    continue
                os.makedirs(os.path.dirname(dest), exist_ok=True)
                with z.open(info) as src, open(dest, "wb") as out:
                    shutil.copyfileobj(src, out)
        names = sorted(n for n in os.listdir(staging) if os.path.isdir(os.path.join(staging, n)))
        if not names:
            raise ValueError("empty pack")
        if any(n in SKIP for n in names):
            raise ValueError("pack contains a protected folder")
    except (OSError, zipfile.BadZipFile, ValueError):
        shutil.rmtree(staging, ignore_errors=True)
        _discard(zip_path)
        raise
    backup = os.path.join(mods_dir, BACKUP, time.strftime("%Y%m%d-%H%M%S"))
    moved = []
    for name in names:
        target = os.path.join(mods_dir, name)
        if os.path.exists(target):
            os.makedirs(backup, exist_ok=True)
            shutil.move(target, os.path.join(backup, name))
            moved.append(name)
        shutil.move(os.path.join(staging, name), target)
    shutil.rmtree(staging, ignore_errors=True)
    _discard(zip_path)
    enable(mods_dir, names)
    return names, (backup if moved else None)


def _discard(path):
    try:
        os.remove(path)
    except OSError:
        pass


def version_of(mods_dir, name):
    """Best effort: mods have no version field. The first '## x.y.z' of CHANGELOG.md,
    a 'Version: x' line in a README or version.txt; '' when there is none."""
    base = os.path.join(mods_dir, name)
    for fn, pattern in (("version.txt", r"^\s*v?(\d[\w.\-+]*)"), ("CHANGELOG.md", r"^##\s*v?(\d[\w.\-+]*)"),
                        ("README.txt", r"(?i)^\s*version\s*[:=]?\s*v?(\d[\w.\-+]*)"),
                        ("README.md", r"(?i)^\s*version\s*[:=]?\s*v?(\d[\w.\-+]*)")):
        try:
            with open(os.path.join(base, fn), encoding="utf-8", errors="replace") as f:
                for line in f.read(8192).splitlines():
                    m = re.match(pattern, line)
                    if m:
                        return m.group(1)
        except OSError:
            continue
    m = re.search(r"(?i)\bv(\d+\.\d+[\w.\-+]*)", _head(os.path.join(base, "README.txt")).split("\n", 1)[0])
    return m.group(1) if m else ""


def _head(path, size=16384):
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            return f.read(size)
    except OSError:
        return ""


# Only mod sites, so a webhook or API address in a script never shows up in the menu.
_URL = re.compile(r"https?://(?:www\.)?(?:github\.com|nexusmods\.com|thunderstore\.io|modworkshop\.net|"
                  r"gitlab\.com|codeberg\.org|curseforge\.com|mod\.io)/[A-Za-z0-9._~/%-]+")


def url_of(mods_dir, name):
    """Best effort, like version_of: the first mod-site address in the mod's readme,
    changelog or main script (user 2026-12-20); '' when there is none."""
    base = os.path.join(mods_dir, name)
    for fn in ("README.txt", "README.md", "CHANGELOG.md", "version.txt", os.path.join("Scripts", "main.lua")):
        m = _URL.search(_head(os.path.join(base, fn)))
        if m:
            return m.group(0).rstrip(".")
    return ""


# Pak mods and AssetBridge (user 2026-12-09): a pak mod is mounted at the start of the
# game when it lies under Content/Paks, so one switched off is moved out of Paks to
# Content/~mods.av. AssetBridge is a version.dll proxy next to the game's exe; off, it
# is renamed version.dll.av, and the pak it builds at each start (~mods/AssetBridge)
# goes out with it. Their menu names carry the kind: pak:<name>, dll:AssetBridge.
PAK_PREFIX, DLL_PREFIX = "pak:", "dll:"
PAK_EXTS = (".pak", ".utoc", ".ucas", ".sig")
BRIDGE = "AssetBridge"


def _game_dirs(mods_dir):
    """(Win64, Content) from ue4ss/Mods: Mods -> ue4ss -> Win64 -> Binaries -> <project>."""
    win64 = os.path.dirname(os.path.dirname(os.path.abspath(mods_dir)))
    content = os.path.join(os.path.dirname(os.path.dirname(win64)), "Content")
    return win64, content


def _pak_dirs(mods_dir):
    _win64, content = _game_dirs(mods_dir)
    return os.path.join(content, "Paks", "~mods"), os.path.join(content, "~mods.av")


def _pak_units(folder):
    """name -> [entries]: a sub folder is one mod, loose files go together by stem."""
    units = {}
    try:
        names = os.listdir(folder)
    except OSError:
        return units
    for fn in names:
        path = os.path.join(folder, fn)
        if os.path.isdir(path):
            if fn != BRIDGE and not fn.startswith("."):
                units.setdefault(fn, []).append(fn)
        else:
            stem, ext = os.path.splitext(fn)
            if ext.lower() in PAK_EXTS:
                units.setdefault(stem, []).append(fn)
    return units


def _is_bridge(dll):
    try:
        with open(dll, "rb") as f:
            return BRIDGE.encode() in f.read()
    except OSError:
        return False


def _bridge_state(mods_dir):
    """True on, False off, None when AssetBridge is not installed."""
    win64, _content = _game_dirs(mods_dir)
    dll = os.path.join(win64, "version.dll")
    if os.path.exists(dll):
        return True if _is_bridge(dll) else None
    return False if _is_bridge(dll + ".av") else None


def _extra_catalog(mods_dir):
    out = []
    bridge = _bridge_state(mods_dir)
    if bridge is not None:
        out.append((DLL_PREFIX + BRIDGE, bridge, ""))
    on_dir, off_dir = _pak_dirs(mods_dir)
    on, off = _pak_units(on_dir), _pak_units(off_dir)
    for name in sorted(set(on) | set(off), key=str.lower):
        out.append((PAK_PREFIX + name, name in on, ""))
    return out


def _move(src_dir, dst_dir, entries):
    os.makedirs(dst_dir, exist_ok=True)
    for fn in entries:
        dst = os.path.join(dst_dir, fn)
        if os.path.exists(dst):
            if os.path.isdir(dst):
                shutil.rmtree(dst, ignore_errors=True)
            else:
                os.remove(dst)
        os.replace(os.path.join(src_dir, fn), dst)


def _set_extra(mods_dir, wanted):
    changed = []
    win64, _content = _game_dirs(mods_dir)
    on_dir, off_dir = _pak_dirs(mods_dir)
    bridge = _bridge_state(mods_dir)
    if bridge is not None and (DLL_PREFIX + BRIDGE in wanted) != bridge:
        dll = os.path.join(win64, "version.dll")
        off = dll + ".av"
        try:
            if bridge:
                os.replace(dll, off)
                if os.path.isdir(os.path.join(on_dir, BRIDGE)):
                    _move(on_dir, off_dir, [BRIDGE])
            else:
                os.replace(off, dll)
                if os.path.isdir(os.path.join(off_dir, BRIDGE)):
                    _move(off_dir, on_dir, [BRIDGE])
            changed.append(DLL_PREFIX + BRIDGE)
        except OSError:
            pass
    on, off = _pak_units(on_dir), _pak_units(off_dir)
    for name in sorted(set(on) | set(off)):
        want = PAK_PREFIX + name in wanted
        try:
            if want and name in off and name not in on:
                _move(off_dir, on_dir, off[name])
            elif not want and name in on:
                _move(on_dir, off_dir, on[name])
            else:
                continue
        except OSError:
            continue
        changed.append(PAK_PREFIX + name)
    return changed


def catalog(mods_dir):
    """Every mod folder the player added, loaded or not, then AssetBridge and the pak mods:
    [(name, on, version)]. The menu's list."""
    out = []
    try:
        names = os.listdir(mods_dir)
    except OSError:
        return out
    on = set(mod_dirs(mods_dir))
    for name in sorted(names, key=str.lower):
        if name in SKIP or name in HIDDEN or name.startswith(".") or not os.path.isdir(os.path.join(mods_dir, name)):
            continue
        out.append((name, name in on, version_of(mods_dir, name)))
    return out + _extra_catalog(mods_dir)


def set_enabled(mods_dir, names_on):
    """Switch the listed mods on and every other (listed) mod off. UE4SS reads the list
    in mods.txt first, then the marker file, so both are kept in step. Takes effect at the
    next start of the game. Returns the names whose state changed."""
    wanted = set(names_on)
    changed = _set_extra(mods_dir, wanted)
    folders = [e for e in catalog(mods_dir) if not e[0].startswith((PAK_PREFIX, DLL_PREFIX))]
    known = {n for n, _on, _v in folders}
    for name, was_on, _v in folders:
        want = name in wanted
        folder = os.path.join(mods_dir, name)
        marker, off = os.path.join(folder, MARKER), os.path.join(folder, MARKER_OFF)
        try:
            if want and not os.path.exists(marker):
                if os.path.exists(off):
                    os.replace(off, marker)
                else:
                    open(marker, "w", encoding="utf-8").close()
            elif not want and os.path.exists(marker):
                if os.path.exists(off):
                    os.remove(off)
                os.replace(marker, off)
        except OSError:
            continue
        if want != was_on:
            changed.append(name)
    manager = os.path.join(mods_dir, MANAGER)
    if os.path.exists(manager):
        try:
            with open(manager, encoding="utf-8", errors="replace") as f:
                lines = f.read().splitlines()
            seen = set()
            for i, line in enumerate(lines):
                head, sep, _flag = line.partition(":")
                n = head.strip()
                if sep and n in known and not line.lstrip().startswith(";"):
                    seen.add(n)
                    lines[i] = f"{n} : {1 if n in wanted else 0}"
            for n in sorted(wanted - seen):
                if n in known:
                    lines.append(f"{n} : 1")
            tmp = manager + ".coop"
            with open(tmp, "w", encoding="utf-8", newline="\n") as f:
                f.write("\n".join(lines) + "\n")
            os.replace(tmp, manager)
        except OSError:
            pass
    return changed


def encode_catalog(entries, mods_dir=None):
    """One line like the manifest: name=1:version;name=0:version. With mods_dir each
    entry that has an address gets @url after the version."""
    def one(n, on, v):
        url = url_of(mods_dir, n) if mods_dir else ""
        return f"{n}={1 if on else 0}:{re.sub(r'[^A-Za-z0-9._+ -]', '', v)}" + (f"@{url}" if url else "")
    return ";".join(one(n, on, v) for n, on, v in entries)
