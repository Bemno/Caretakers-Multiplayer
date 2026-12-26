"""The host's world on the guest's computer too, so either of them can host it next.

The guest's coopnet asks (copyask) once it has the world it joined; one without this never
asks, and a host without it never answers, so nothing changes with an older version on
the other side. From then on every save the host makes is sent as one file: a line of
JSON (what world and which saves it came from, worlds.py), then the save. The world the
guest joined is already here, so for that one only the line is sent."""
import json
import os

import saves
import transfer
import worlds

NAME = "_kopia.sav"
# Chunks in flight while they play: a copy must not crowd out the game's own messages.
SLOWLY = 16
ASK_EVERY, ASKS = 2.0, 10
QUIET = 10.0                # s without a chunk or an answer before leaving stops waiting


def id_line(info):
    return f"save|0|worldid|{info['id']}|{','.join(info.get('from', []))}"


class Copies:
    def __init__(self, bridge):
        self.b = bridge
        self.worlds = worlds.Worlds(bridge.saves)
        self.rx = transfer.Receiver(os.path.join(bridge.saves.store, saves.INCOMING))
        self.reset()

    def reset(self):
        self.b.outgoing = [o for o in self.b.outgoing if o.name != NAME]
        self.info = self.path = None     # host: the last save
        self.wanted = self.headers_only = False
        self.ask = None                  # guest: the hash of the world it joined, until answered
        self.asks, self.asked_at = 0, 0.0
        self.client = None
        self.has_host = False            # guest: a host that sends copies
        self.tid, self.old_tids = None, set()
        self.heard = 0.0
        self.got_last = False
        self.rx.pending.clear()

    # --- host

    def saved(self, name, own, fresh, parent=""):
        was = self.info
        self.info = self.worlds.saved(name, own, fresh, parent)
        # The save made for a joining guest is reported twice: when written and when sent.
        if was and (was["id"], was["hash"]) == (self.info["id"], self.info["hash"]):
            return self.id_line()
        self.path = os.path.join(self.b.saves.cur(), name + ".sav")
        if self.wanted:
            self.send()
        return self.id_line()

    def id_line(self):
        return id_line(self.info)

    def send(self, header_only=False):
        data = b""
        if not (header_only or self.headers_only):
            with open(self.path, "rb") as f:
                data = f.read()
        # A newer save replaces one still on its way.
        self.b.outgoing = [o for o in self.b.outgoing if o.name != NAME]
        self.b.send_data(json.dumps(self.info).encode("utf-8") + b"\n" + data, NAME)

    def asked(self, line):
        _, _, digest, machine = line.decode("utf-8").split("|")
        if not self.info:
            return
        self.wanted, self.headers_only = True, machine == self.info["machine"]
        self.send(header_only=digest == self.info["hash"])

    # --- guest

    def joined(self, path):
        self.client, self.ask = path, worlds.file_hash(path)
        self.asks, self.asked_at = 0, 0.0

    def feed(self, pkt, now):
        """A chunk of a copy; returns lines for Lua."""
        tid = transfer.parse(pkt)[0]
        if tid in self.old_tids:
            return []
        if tid != self.tid:
            self.rx.pending.clear()
            if self.tid:
                self.old_tids.add(self.tid)
            self.tid = tid
        self.heard = now
        done = self.rx.feed(pkt)
        if not done:
            return []
        self.old_tids.add(tid)
        try:
            return self.received(done)
        except (OSError, ValueError, KeyError) as e:
            print(f"coopnet: kopian av världen togs inte emot: {e}", flush=True)
            return []
        finally:
            os.remove(done)

    def received(self, path):
        with open(path, "rb") as f:
            info = worlds.check(json.loads(f.readline(1 << 16)))
            data = f.read()
        self.ask, self.has_host, self.got_last = None, True, True
        lines = [id_line(info)]
        if info.get("machine") == self.worlds.machine():
            return lines
        src = self.client
        if data:
            src = path + ".world"
            with open(src, "wb") as f:
                f.write(data)
        try:
            name, how, kept = self.worlds.accept(info, src)
        finally:
            if data:
                os.remove(src)
        print(f"coopnet: värdens värld {info['name']} sparad här som {name} ({how}, undanlagd {kept})", flush=True)
        return lines + [f"save|0|copied|{name}|{how}|{kept or ''}"]

    # --- both

    def tick(self, now):
        if self.ask and self.asks < ASKS and now - self.asked_at >= ASK_EVERY:
            self.asks, self.asked_at = self.asks + 1, now
            self.b.game.send(f"copyask|1|{self.ask}|{self.worlds.machine()}".encode())

    def leaving(self, now):
        self.heard, self.got_last = now, False

    def busy(self, now):
        """A copy still on its way when the session ends."""
        sending = any(o.name == NAME and not o.done() for o in self.b.outgoing)
        waiting = self.has_host and not self.got_last
        return (sending or waiting) and now - self.heard < QUIET
