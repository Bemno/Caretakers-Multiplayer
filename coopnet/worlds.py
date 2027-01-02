"""Which multiplayer world a save file holds, so both players can keep the same world.

CoopWorlds/varldar.json gives each world an id and the hashes of its saves, oldest
first. The same world is written over in the same slot on both computers, a new world
takes a new slot (user 2026-12-25). When both played on separately, the version here is
moved to a name of its own first, so nothing is lost."""
import hashlib
import json
import os
import platform
import re
import time
import uuid

import saves

HISTORY = 500
PARENTS = 10
SLOTS = 10


def file_hash(path):
    h = hashlib.sha1()
    with open(path, "rb") as f:
        for part in iter(lambda: f.read(1 << 20), b""):
            h.update(part)
    return h.hexdigest()[:12]


def origin(name):
    m = re.fullmatch(r"Auto-(.+)-\d{8}-\d{6}", name)
    return m.group(1) if m else name


class Worlds:
    def __init__(self, store):
        self.saves = store
        self.path = os.path.join(store.store, saves.INDEX)

    def _load(self):
        try:
            with open(self.path, encoding="utf-8") as f:
                d = json.load(f)
            if isinstance(d.get("worlds"), dict) and isinstance(d.get("others"), list) and d.get("machine"):
                return d
        except (OSError, ValueError, AttributeError):
            pass
        return {"machine": uuid.uuid4().hex, "worlds": {}, "others": []}

    def _store(self, d):
        tmp = f"{self.path}.{os.getpid()}.part"
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(d, f)
        os.replace(tmp, self.path)

    def machine(self):
        """Names this folder on this computer: two games that share it (split screen, the
        test bench) have the host's file already. With the computer's name in it, a folder
        moved to another computer does not pass for the same one."""
        d = self._load()
        if not os.path.exists(self.path):
            self._store(d)
        return hashlib.sha1((d["machine"] + platform.node()).encode("utf-8")).hexdigest()[:12]

    @staticmethod
    def _key(table, name):
        """The name as written in the table: Windows files ignore case."""
        return next((k for k in table if k.lower() == name.lower()), None)

    @classmethod
    def _entry(cls, table, name):
        """The key of a save's world: an autosave has an entry of its own once its slot holds another."""
        return cls._key(table, name) or cls._key(table, origin(name))

    def _file(self, name):
        return os.path.join(self.saves.cur(), name + ".sav")

    def listing(self):
        """(name, time, id, whose player is in the save, the worlds it came from) of every world."""
        d = self._load()
        others = {n.lower() for n in d["others"]}
        out = []
        for name, t in self.saves.worlds():
            key = self._entry(d["worlds"], name)
            w = d["worlds"][key] if key else {"id": ""}
            out.append((name, t, w["id"], "guest" if name.lower() in others else "host", w.get("from", [])))
        return out

    def saved(self, name, own=True, fresh=False, parent=""):
        """The host's game wrote this world. own: the player in it is the one sitting here.
        fresh: the slot held something else until now (a new world, or a world saved into
        another slot than its own). parent: the id of the world it was saved from; the
        players' things are filed by id, so they are looked for there too."""
        h = file_hash(self._file(name))
        d = self._load()
        base = origin(name)
        key = self._key(d["worlds"], base)
        if key is None or fresh:
            above = next((w for w in d["worlds"].values() if w["id"] == parent), {})
            self._keep_ids(d, base, but=name)
            d["worlds"].pop(key, None)
            key = base
            d["worlds"][key] = {"id": uuid.uuid4().hex, "history": [],
                                "from": ([parent] + above.get("from", []))[:PARENTS] if parent else []}
        w = d["worlds"][key]
        if h in w["history"]:
            w["history"].remove(h)
        w["history"] = (w["history"] + [h])[-HISTORY:]
        d["others"] = [n for n in d["others"] if n.lower() != name.lower()]
        if not own:
            d["others"].append(name)
        self._store(d)
        return {"id": w["id"], "name": key, "hash": h, "history": w["history"], "from": w.get("from", []),
                "time": int(os.path.getmtime(self._file(name))), "machine": self.machine()}

    def _keep_ids(self, d, slot, but=""):
        """The slot gets another world, or none: its autosaves that are left are still of the
        world it had, so each gets an entry of its own, with that world's id."""
        key = self._key(d["worlds"], slot)
        if key:
            for n, _ in self.saves.worlds():
                if n != but and origin(n) != n and origin(n).lower() == key.lower() and not self._key(d["worlds"], n):
                    d["worlds"][n] = dict(d["worlds"][key])

    def renamed(self, old, new):
        d = self._load()
        key = self._key(d["worlds"], old)
        self._keep_ids(d, old)
        self._keep_ids(d, new)
        if origin(old) != old:
            # A world of its own from here on; the players' things are found by where it came from.
            was = d["worlds"].get(self._entry(d["worlds"], old))
            d["worlds"].pop(key, None)
            d["worlds"].pop(self._key(d["worlds"], new), None)
            if was:
                d["worlds"][new] = {"id": uuid.uuid4().hex, "history": [],
                                    "from": ([was["id"]] + was.get("from", []))[:PARENTS]}
        elif key:
            d["worlds"][new] = d["worlds"].pop(key)
        d["others"] = [new if n.lower() == old.lower() else n for n in d["others"]]
        self._store(d)

    def removed(self, name):
        d = self._load()
        key = self._key(d["worlds"], name)
        if key:
            self._keep_ids(d, name)
            del d["worlds"][key]
        d["others"] = [n for n in d["others"] if n.lower() != name.lower()]
        self._store(d)

    def _free_name(self, d, wanted):
        used = {n.lower() for n, _ in self.saves.worlds()} | {k.lower() for k in d["worlds"]}
        for n in [wanted] + [f"Slot{i}" for i in range(1, SLOTS + 1)]:
            if n.lower() not in used:
                return n
        i = 2
        while f"{wanted}-{i}".lower() in used:
            i += 1
        return f"{wanted}-{i}"

    def _set_aside(self, d, key):
        """The world here played on without the host: it gets a name of its own, with its
        autosaves, before the host's version takes the slot."""
        kept = base = f"{key}-kept-{time.strftime('%Y%m%d-%H%M')}"
        n = 2
        while os.path.exists(self._file(kept)):
            kept, n = f"{base}-{n}", n + 1
        names = {name: kept if name.lower() == key.lower() else f"Auto-{kept}{name[-16:]}"
                 for name, _ in self.saves.worlds() if origin(name).lower() == key.lower()
                 and (name.lower() == key.lower() or not self._key(d["worlds"], name))}
        for old, new in names.items():
            os.rename(self._file(old), self._file(new))
        d["others"] = [names.get(n, n) for n in d["others"]]
        was = d["worlds"][key]
        d["worlds"][kept] = {"id": uuid.uuid4().hex, "history": was["history"],
                             "from": ([was["id"]] + was.get("from", []))[:PARENTS]}
        return kept

    def accept(self, info, path):
        """Files the host's save at `path` as this player's copy. Returns (name, how, kept):
        "same" wrote over the slot this world has here, "new" took a slot, "ahead" kept what
        is here because it is a later save of the same world. kept: the name the version
        here was moved to, when it had been played on separately."""
        with open(path, "rb") as f:
            data = f.read()
        if hashlib.sha1(data).hexdigest()[:12] != info["hash"]:
            raise ValueError("kopian stämmer inte med värdens")
        self.saves._path(info["name"])
        d = self._load()
        there = {k.lower() for n, _ in self.saves.worlds() for k in (n, origin(n))}
        d["worlds"] = {k: w for k, w in d["worlds"].items() if k.lower() in there}
        name = next((k for k, w in d["worlds"].items() if w["id"] == info["id"] and origin(k) == k), None)
        how, kept = "same", None
        if name is None:
            name, how = self._free_name(d, info["name"]), "new"
        else:
            history = d["worlds"][name]["history"]
            here = set(history[-1:])
            if os.path.isfile(self._file(name)):
                here.add(file_hash(self._file(name)))
            if not here <= set(info["history"]):
                if info["hash"] in history:
                    return name, "ahead", None
                kept = self._set_aside(d, name)
        dst = self._file(name)
        with open(dst + ".part", "wb") as f:
            f.write(data)
        os.utime(dst + ".part", (info["time"], info["time"]))
        os.replace(dst + ".part", dst)
        d["worlds"][name] = {"id": info["id"], "history": list(info["history"])[-HISTORY:], "from": info.get("from", [])}
        d["others"] = [n for n in d["others"] if n.lower() != name.lower()] + [name]
        self._store(d)
        return name, how, kept


def check(info):
    """What the other player sent, before any of it is used."""
    ok = (isinstance(info, dict) and re.fullmatch(r"[0-9a-f]{32}", str(info.get("id")))
          and re.fullmatch(r"[0-9a-f]{12}", str(info.get("hash")))
          and isinstance(info.get("name"), str) and 0 < len(info["name"]) <= 100 and "|" not in info["name"]
          and isinstance(info.get("time"), int) and 0 < info["time"] < 1 << 33
          and isinstance(info.get("history"), list) and len(info["history"]) <= HISTORY
          and all(isinstance(h, str) and re.fullmatch(r"[0-9a-f]{12}", h) for h in info["history"])
          and isinstance(info.get("from", []), list) and len(info.get("from", [])) <= PARENTS
          and all(isinstance(i, str) and re.fullmatch(r"[0-9a-f]{32}", i) for i in info.get("from", []))
          and not saves.AUTO.match(info["name"]) and info["name"].lower() != saves.CLIENT)
    if not ok:
        raise ValueError("ogiltig världsuppgift")
    return info
