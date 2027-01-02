"""Bug reports: the logs of the last session are copied when the game closes
(the next start overwrites UE4SS.log), and a report is packed, cleaned of
personal details and posted to a Discord webhook."""
import glob
import hashlib
import io
import json
import os
import re
import shutil
import sys
import threading
import time
import urllib.request

import tls
import uuid
import zipfile

TAIL = 3_000_000
# The start of a session (versions, world, who joined) was cut from long logs:
# the host's report of 2026-11-29 began an hour in. Kept along with the end.
HEAD = 200_000
LIMIT = 9_500_000   # Discord takes 10 MB per webhook call
TEXT_EXT = (".log", ".txt", ".xml", ".runtime-xml", ".json", ".ini")
MIN_GAP = 60
KEEP_CRASHES = 2
# The runs before this one kept for a report: last, last2, last3 (Vxlancity 2026-12-13,
# a player who restarted twice after the problem had lost its logs).
KEEP_RUNS = 3
AGENT = "CaretakersMultiplayer (https://github.com/Bemno/Caretakers-Multiplayer)"
# The name of the folder can have spaces in it: all of it goes, unless no end of it is in sight.
USER_RE = re.compile(r"[A-Za-z]:[\\/]+users[\\/]+(?:[^\\/:*?\"<>|\r\n\t]{1,64}(?=[\\/\"<>|\r\n]|\Z)|[^\\/\s\"'<>|]+)", re.I)
# Under Proton the Linux home shows up as Z:\home\<name> or /home/<name>.
HOME_RE = re.compile(r"(?:[A-Za-z]:)?[\\/]+(?:var[\\/]+)?home[\\/]+[^\\/\s\"'<>|]+", re.I)
SID_RE = re.compile(r"7656119\d{10}")
CRASH_ID_RE = re.compile(r"<(MachineId|LoginId|EpicAccountId|UserName)>[^<]*</\1>")
IP_RE = re.compile(r"(?<![\d.])(?!0\.0\.0\.0|127\.)(?:\d{1,3}\.){3}\d{1,3}(?![\d.])")
# IPv6: eight groups, or fewer around "::" (not :: and ::1, this computer itself). A clock time has
# no "::", and a name such as Foo::Bar or Face::Add has no digit. A port after it is kept, as for IPv4.
_H = "[0-9A-Fa-f]{1,4}"
IP6_RE = re.compile(rf"(?<![0-9A-Za-z_])(?=[A-Fa-f:]*[0-9])(?:(?:{_H}:){{7}}{_H}|{_H}(?::{_H}){{0,6}}::(?:{_H}(?::{_H}){{0,6}})?|::{_H}(?::{_H}){{1,6}})"
                    r"(?:(?![0-9A-Za-z_]|:[0-9A-Fa-f:]|\.[0-9])|(?=:[0-9]{1,5}(?![0-9A-Za-z_:])))")


class Paths:
    def __init__(self, io_dir, localappdata):
        io_dir = os.path.abspath(io_dir)
        self.io_name = os.path.basename(io_dir)
        self.io_dir = io_dir
        self.mod_dir = os.path.dirname(os.path.dirname(io_dir))
        self.ue4ss_dir = os.path.dirname(os.path.dirname(self.mod_dir))
        self.ue4ss_log = os.path.join(self.ue4ss_dir, "UE4SS.log")
        self.coopsync_log = os.path.join(self.mod_dir, f"coopsync_{self.io_name}.log")
        self.coopnet_log = os.path.join(io_dir, "coopnet.log")
        # Each start moves the last run's log here (main.lua, coopnet.py).
        self.coopsync_prev = os.path.join(self.mod_dir, f"coopsync_{self.io_name}.prev.log")
        self.coopnet_prev = os.path.join(io_dir, "coopnet.prev.log")
        self.crashes = os.path.join(localappdata, "Voyage", "Saved", "Crashes")
        reports = os.path.join(self.mod_dir, "reports", self.io_name)
        self.last_dir = os.path.join(reports, "last")
        self.run_dirs = [self.last_dir] + [os.path.join(reports, f"last{i}") for i in range(2, KEEP_RUNS + 1)]
        self.now_dir = os.path.join(reports, "now")
        self.names_file = os.path.join(reports, "names.json")    # this run's, for a run that is never saved
        self.send_dir = os.path.join(reports, "send")


def crashed(exit_code, crash_dir, ue4ss_dump, exit_crash=False):
    return bool(crash_dir or (ue4ss_dump and not exit_crash)) or exit_code not in (None, 0)


# STATUS_CONTROL_C_EXIT: ended from outside, as when UE4SS' console window is closed.
CLOSED_FROM_OUTSIDE = 0xC000013A


def closed_normally(log_path):
    """UE4SS writes "Event loop end" when the game shuts down normally."""
    try:
        with open(log_path, "rb") as f:
            f.seek(max(0, os.path.getsize(log_path) - 4000))
            return b"Event loop end" in f.read()
    except OSError:
        return False


def closed_before(log_path, dump):
    """A dump after a normal close with exit code 0 is a crash while closing (in the graphics driver for a
    player quitting to install an update, 2026-12-20): nothing lost, so no prompt."""
    try:
        return closed_normally(log_path) and os.path.getmtime(dump) >= os.path.getmtime(log_path)
    except OSError:
        return False


def _newest(paths, since):
    fresh = [p for p in paths if os.path.getmtime(p) >= since]
    return max(fresh, key=os.path.getmtime) if fresh else None


def snapshot(paths, dest, since, exit_code=None, names=()):
    shutil.rmtree(dest, ignore_errors=True)
    os.makedirs(dest, exist_ok=True)
    for src in (paths.ue4ss_log, paths.coopsync_log, paths.coopnet_log):
        try:
            shutil.copy2(src, dest)
        except OSError:
            pass
    crash = _newest(glob.glob(os.path.join(paths.crashes, "UECC-*")), since) if os.path.isdir(paths.crashes) else None
    if crash:
        shutil.copytree(crash, os.path.join(dest, "crash"), dirs_exist_ok=True)
    dump = _newest(glob.glob(os.path.join(paths.ue4ss_dir, "crash_*.dmp")), since)
    if dump:
        shutil.copy2(dump, dest)
    exit_crash = bool(dump) and not crash and exit_code == 0 and closed_before(paths.ue4ss_log, dump)
    # Quit to desktop and the console closed on the way out: reported as a crash by a
    # player who had just saved (report 20261224-172400-d836).
    ended = 0 if exit_code == CLOSED_FROM_OUTSIDE and closed_normally(paths.ue4ss_log) else exit_code
    info = {"time": time.time(), "since": since, "exit_code": exit_code,
            "crashed": crashed(ended, crash, dump, exit_crash), "exit_crash": exit_crash,
            "crash_dir": os.path.basename(crash) if crash else None, "sent": False,
            "names": list(names)}
    with open(os.path.join(dest, "info.json"), "w", encoding="utf-8") as f:
        json.dump(info, f)
    return info


def keep_older(paths):
    """Before a new last run is written: last becomes last2, last2 last3, the oldest goes."""
    dirs = paths.run_dirs
    shutil.rmtree(dirs[-1], ignore_errors=True)
    for newer, older in zip(reversed(dirs[:-1]), reversed(dirs[1:])):
        if os.path.isdir(newer):
            os.replace(newer, older)


def _run_info(d):
    try:
        with open(os.path.join(d, "info.json"), encoding="utf-8") as f:
            return json.load(f)
    except (OSError, ValueError):
        return None


def add_previous(paths, dest, skip=0):
    """The runs before this one go along as prev/, prev2/, prev3/ until each has
    reached Discord once: a player who restarted after the problem sent a report
    without it (report 2026-12-05). Returns [(run folder, info)], newest first."""
    out = []
    for i, d in enumerate(paths.run_dirs):
        if i < skip:
            continue
        info = _run_info(d)
        if not info or info.get("uploaded"):
            continue
        shutil.copytree(d, os.path.join(dest, "prev" if i == 0 else f"prev{i + 1}"), dirs_exist_ok=True)
        out.append((d, info))
    return out


def mark_uploaded(runs):
    for d, info in runs:
        info = dict(info, sent=True, uploaded=True)
        try:
            with open(os.path.join(d, "info.json"), "w", encoding="utf-8") as f:
                json.dump(info, f)
        except OSError:
            pass


def prune(paths, keep=KEEP_CRASHES):
    """Each crash leaves a UE4SS dump (~60 MB) and a crash folder of the game's;
    only the newest are kept, the reports never read older ones."""
    dumps = glob.glob(os.path.join(paths.ue4ss_dir, "crash_*.dmp"))
    dirs = glob.glob(os.path.join(paths.crashes, "UECC-*")) if os.path.isdir(paths.crashes) else []
    removed = 0
    for group in (dumps, dirs):
        for old in sorted(group, key=os.path.getmtime, reverse=True)[keep:]:
            try:
                shutil.rmtree(old) if os.path.isdir(old) else os.remove(old)
                removed += 1
            except OSError:
                pass
    return removed


def save_names(paths, names):
    try:
        os.makedirs(os.path.dirname(paths.names_file), exist_ok=True)
        with open(paths.names_file, "w", encoding="utf-8") as f:
            json.dump({"names": sorted(names)}, f)
    except OSError:
        pass


def take_names(paths):
    """The names of the run before this one."""
    try:
        with open(paths.names_file, encoding="utf-8") as f:
            names = list(json.load(f)["names"])
    except (OSError, ValueError, TypeError, KeyError):
        names = []
    try:
        os.remove(paths.names_file)
    except OSError:
        pass
    return names


def recover_unsaved(paths):
    """The last run ended without a snapshot (power cut, coopnet killed): its
    logs, moved aside at this start, become last. UE4SS.log is gone by then."""
    names = take_names(paths)
    prev = [p for p in (paths.coopsync_prev, paths.coopnet_prev) if os.path.exists(p)]
    if not prev:
        return None
    # No snapshot at all: the first start after updating from a version
    # without reports, not a crash.
    try:
        with open(os.path.join(paths.last_dir, "info.json"), encoding="utf-8") as f:
            saved_at = json.load(f).get("time", 0)
    except (OSError, ValueError):
        return None
    # coopnet writes its last lines just after the snapshot.
    newest = max(os.path.getmtime(p) for p in prev)
    if newest <= saved_at + 30:
        return None
    keep_older(paths)
    os.makedirs(paths.last_dir, exist_ok=True)
    for p in prev:
        shutil.copy2(p, paths.last_dir)
    info = {"time": time.time(), "since": None, "exit_code": None, "crashed": True,
            "crash_dir": None, "sent": False, "partial": True, "names": names}
    with open(os.path.join(paths.last_dir, "info.json"), "w", encoding="utf-8") as f:
        json.dump(info, f)
    return info


def steamapps_of(paths):
    """<SteamLibrary>/steamapps above .../common/Voyage/Voyage/Binaries/Win64/ue4ss."""
    d = paths.ue4ss_dir
    for _ in range(6):
        d = os.path.dirname(d)
    return d


def environment(paths, steamapps=None):
    """The game's Steam build and the UE4SS version, for the report header."""
    acf = os.path.join(steamapps or steamapps_of(paths), "appmanifest_1783560.acf")
    try:
        with open(acf, encoding="utf-8", errors="replace") as f:
            m = re.search(r'"buildid"\s+"(\d+)"', f.read())
        build = m.group(1) if m else "?"
    except OSError:
        build = "?"
    try:
        with open(paths.ue4ss_log, encoding="utf-8", errors="replace") as f:
            m = re.search(r"UE4SS - (v[\w.\-]+)", f.read(4000))
        ue4ss = m.group(1) if m else "?"
    except OSError:
        ue4ss = "?"
    return f"build={build} ue4ss={ue4ss}"


def platform():
    """os=windows build=N, or os=linux wine=X under Proton (Wine's ntdll exports wine_get_version)."""
    import ctypes
    try:
        get = ctypes.WinDLL("ntdll").wine_get_version
    except (OSError, AttributeError):
        win = getattr(sys, "getwindowsversion", None)
        return f"os=windows build={win().build}" if win else "os=?"
    get.restype = ctypes.c_char_p
    return f"os=linux wine={get().decode('ascii', 'replace')}"


def gamepads():
    """pads=N: XInput controllers plugged in (a controller can keep the game's menus
    from taking the mouse and keyboard; player report 2026-12-02)."""
    import ctypes
    try:
        xi = ctypes.WinDLL("xinput1_4")
    except OSError:
        return "pads=?"
    state = ctypes.create_string_buffer(16)
    return f"pads={sum(1 for i in range(4) if xi.XInputGetState(i, state) == 0)}"


def scrub(text, names):
    text = USER_RE.sub("<user>", text)
    text = HOME_RE.sub("<home>", text)
    text = SID_RE.sub(lambda m: "sid-" + hashlib.sha256(m.group().encode()).hexdigest()[:8], text)
    text = CRASH_ID_RE.sub(r"<\1></\1>", text)
    text = IP_RE.sub("<ip>", text)
    text = IP6_RE.sub("<ip>", text)
    for i, name in enumerate(names):
        if len(name) >= 3:
            text = text.replace(name, f"<player{i + 1}>")
    return text


def build_zip(src_dir, names, limit=LIMIT):
    """The report as a zip, and the dumps left out to stay under the limit."""
    texts, dumps = [], []
    for root, _, files in os.walk(src_dir):
        for name in sorted(files):
            path = os.path.join(root, name)
            arc = os.path.relpath(path, src_dir).replace(os.sep, "/")
            if name.lower().endswith(TEXT_EXT):
                size = os.path.getsize(path)
                with open(path, "rb") as f:
                    if size <= TAIL:
                        data = f.read()
                    else:
                        head = f.read(HEAD)
                        f.seek(size - (TAIL - HEAD))
                        data = head + f"\n[... {size - TAIL} bytes left out ...]\n".encode() + f.read()
                texts.append((arc, scrub(data.decode("utf-8", "replace"), names).encode("utf-8")))
            else:
                dumps.append((arc, path))

    def pack(with_dumps):
        buf = io.BytesIO()
        with zipfile.ZipFile(buf, "w", zipfile.ZIP_DEFLATED) as z:
            for arc, data in texts:
                z.writestr(arc, data)
            for arc, path in with_dumps:
                z.write(path, arc)
        return buf.getvalue()

    data = pack(dumps)
    if len(data) <= limit or not dumps:
        return data, []
    return pack([]), [arc for arc, _ in dumps]


def load_webhook():
    path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "webhook.txt")
    try:
        with open(path, encoding="utf-8") as f:
            return f.read().strip() or None
    except OSError:
        return os.environ.get("COOPNET_WEBHOOK") or None


def http_post(url, body, content_type):
    req = urllib.request.Request(url, data=body, method="POST",
                                 headers={"Content-Type": content_type, "User-Agent": AGENT})
    with urllib.request.urlopen(req, timeout=30, context=tls.context()) as r:
        r.read()


def multipart(payload, filename, data):
    boundary = uuid.uuid4().hex
    head = (f'--{boundary}\r\nContent-Disposition: form-data; name="payload_json"\r\n'
            f'Content-Type: application/json\r\n\r\n{json.dumps(payload)}\r\n'
            f'--{boundary}\r\nContent-Disposition: form-data; name="files[0]"; filename="{filename}"\r\n'
            'Content-Type: application/zip\r\n\r\n').encode("utf-8")
    return head + data + f"\r\n--{boundary}--\r\n".encode(), f"multipart/form-data; boundary={boundary}"


def _thread(fn):
    t = threading.Thread(target=fn, daemon=True)
    t.start()
    return t


class Sender:
    """report|<seq>|send|<id>|<now|last>|<names>|<header>|<text> and
    report|<seq>|dismiss and report|<seq>|names|<a,b> from Lua; answers report|0|sent|failed|disabled."""

    def __init__(self, webhook, paths, session_start, post=http_post, spawn=_thread, clock=time.monotonic, transport=lambda: "?"):
        self.webhook, self.paths, self.session_start = webhook, paths, session_start
        self.transport = transport
        self.post, self.spawn, self.clock = post, spawn, clock
        self.events, self.lock = [], threading.Lock()
        self.done_ids, self.last_send = set(), None
        self.threads = []
        # Every name seen this session; a "last" report is sent after the
        # other player has left and Lua no longer knows theirs.
        self.names = set()

    def _event(self, line):
        with self.lock:
            self.events.append(line.encode("utf-8"))

    def take_events(self):
        with self.lock:
            out, self.events = self.events, []
        return out

    def _info_path(self):
        return os.path.join(self.paths.last_dir, "info.json")

    def _last_info(self):
        try:
            with open(self._info_path(), encoding="utf-8") as f:
                return json.load(f)
        except (OSError, ValueError):
            return None

    def _mark_sent(self, uploaded=False):
        info = self._last_info()
        if info:
            info["sent"] = True
            info["uploaded"] = info.get("uploaded") or uploaded
            with open(self._info_path(), "w", encoding="utf-8") as f:
                json.dump(info, f)

    def pending(self):
        info = self._last_info()
        if not info or info.get("sent"):
            return None
        return f"report|0|pending|{1 if info.get('crashed') else 0}|{int(info.get('time', 0))}".encode()

    def wait(self, timeout):
        """Lets a report sent just before the game closed finish uploading."""
        end = time.monotonic() + timeout
        for t in self.threads:
            if t is not None:
                t.join(max(0, end - time.monotonic()))

    def command(self, args):
        if args[:1] == ["dismiss"]:
            self._mark_sent()
            return
        if args[:1] == ["names"] and len(args) > 1:
            self.names.update(n for n in args[1].split(",") if n)
            save_names(self.paths, self.names)
            return
        if args[:1] != ["send"] or len(args) < 6:
            return
        rid, which, names, header, text = args[1], args[2], args[3], args[4], "|".join(args[5:])
        if not re.fullmatch(r"[\w-]{1,40}", rid):
            return
        if not self.webhook:
            self._event("report|0|disabled")
            return
        if rid in self.done_ids:
            return
        # The other game's request comes with the report it belongs to.
        peer = which == "peer"
        now = self.clock()
        if not peer and self.last_send is not None and now - self.last_send < MIN_GAP:
            self._event(f"report|0|failed|{rid}|too soon")
            return
        self.done_ids.add(rid)
        if not peer:
            self.last_send = now
        which = "now" if peer else which
        self.threads = [t for t in self.threads if t is not None and t.is_alive()]
        self.threads.append(self.spawn(lambda: self._send(rid, which, [n for n in names.split(",") if n], header, text)))

    def _send(self, rid, which, names, header, text):
        try:
            if which == "last" and not os.path.isdir(self.paths.last_dir):
                which = "now"
            prev = []
            if which == "last":
                # The runs before last go along too: a run that only closed for an
                # update counted as a crash and was sent in place of the real crash
                # one run earlier (Zanek 2026-12-20).
                src, info = self.paths.send_dir, self._last_info() or {}
                shutil.rmtree(src, ignore_errors=True)
                shutil.copytree(self.paths.last_dir, src)
                prev = add_previous(self.paths, src, skip=1)
                for _, old in prev:
                    info = dict(info, names=info.get("names", []) + old.get("names", []))
            else:
                src = self.paths.now_dir
                info = snapshot(self.paths, src, self.session_start)
                prev = add_previous(self.paths, src)
                for _, old in prev:
                    info = dict(info, names=info.get("names", []) + old.get("names", []))
            names = names + [n for n in sorted(self.names) + info.get("names", []) if n not in names]
            data, dropped = build_zip(src, names)
            role = (re.search(r"role=(\w+)", header) or [None, self.paths.io_name])[1]
            content = (f"**Bug report {rid}** ({which}, crash: {'yes' if info.get('crashed') else 'no'})\n"
                       f"{scrub(header, names)} net={self.transport()} {environment(self.paths)} {platform()} {gamepads()}\n> {scrub(text.strip(), names) or '(no text)'}")
            if prev:
                runs = ", ".join(f"{'prev' if d == self.paths.last_dir else 'prev' + d[-1]}/ (crash: {'yes' if old.get('crashed') else 'no'})" for d, old in prev)
                content += f"\nPrevious run{'s' if len(prev) > 1 else ''} in {runs}"
            if dropped:
                content += f"\nLeft out (too big): {', '.join(dropped)}"
            body, ctype = multipart({"content": content[:2000], "allowed_mentions": {"parse": []}},
                                    f"report-{rid}-{role}.zip", data)
            self.post(self.webhook, body, ctype)
        except Exception as e:  # network, disk, Discord: the player only needs to know it failed
            self.done_ids.discard(rid)
            self.last_send = None
            print(f"coopnet: felrapport {rid} misslyckades: {e}", flush=True)
            detail = re.sub(r"[|\r\n]+", "/", str(e))[:120]
            self._event(f"report|0|failed|{rid}|{detail}")
            return
        if which == "last":
            self._mark_sent(uploaded=True)
        mark_uploaded(prev)
        print(f"coopnet: felrapport {rid} skickad ({len(data)} byte)", flush=True)
        self._event(f"report|0|sent|{rid}")
