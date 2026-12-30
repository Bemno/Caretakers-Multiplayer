"""Keys typed while the mod's bug report box is open, read here and sent to the mod.

Players typed into the box and nothing came (reports 2-5/12): the box had the
focus at each click but lost it every tick to something in the game, so the
game's own text input never got the keys (report efbd 2026-12-05, host at the
boat's wheel). The mod uses these only when the box itself stays empty. No key
is read while another window is in front.
"""
import ctypes

BACKSPACE = 0x08
ESCAPE = 0x1B
SKIP = {0x10, 0x11, 0x12, 0x14, 0x0D, 0x09, 0x5B, 0x5C, 0x5D, 0xA0, 0xA1, 0xA2, 0xA3, 0xA4, 0xA5}


class Typing:
    def __init__(self, user32=None):
        self.on = False
        self.away = False
        self.down = set()
        self.u = user32

    def set(self, on):
        self.on = on
        self.away = False
        self.down = set()

    def _user32(self):
        if self.u is None:
            u = ctypes.WinDLL("user32")
            vp, ui = ctypes.c_void_p, ctypes.c_uint
            u.GetForegroundWindow.restype = vp
            u.GetWindowThreadProcessId.argtypes = [vp, vp]
            u.GetClassNameW.argtypes = [vp, ctypes.c_wchar_p, ctypes.c_int]
            u.GetKeyboardLayout.restype = vp
            u.GetKeyboardLayout.argtypes = [ctypes.c_ulong]
            u.MapVirtualKeyExW.argtypes = [ui, ui, vp]
            u.ToUnicodeEx.argtypes = [ui, ui, vp, ctypes.c_wchar_p, ctypes.c_int, ui, vp]
            self.u = u
        return self.u

    def _game_in_front(self, u):
        buf = ctypes.create_unicode_buffer(64)
        u.GetClassNameW(u.GetForegroundWindow(), buf, 64)
        return buf.value == "UnrealWindow"

    def poll(self):
        """Code points of keys pressed since the last poll (8 = backspace, 27 = Escape:
        the box keeps it to itself, so the page would not close)."""
        if not self.on:
            return []
        u = self._user32()
        if not self._game_in_front(u):
            self.away = True
            return []
        pressed = {vk for vk in range(0x08, 0xFF) if vk not in SKIP and u.GetAsyncKeyState(vk) & 0x8000}
        new = pressed - self.down
        self.down = pressed
        if self.away:
            # Keys already held when the player comes back were pressed in the other window.
            self.away = False
            return []
        if not new:
            return []
        state = (ctypes.c_ubyte * 256)()
        for vk in (0x10, 0x11, 0x12, 0xA0, 0xA1, 0xA2, 0xA3, 0xA4, 0xA5):
            if u.GetAsyncKeyState(vk) & 0x8000:
                state[vk] = 0x80
        if u.GetKeyState(0x14) & 1:
            state[0x14] = 0x01
        ctrl_only = state[0x11] and not state[0x12]
        hkl = u.GetKeyboardLayout(u.GetWindowThreadProcessId(u.GetForegroundWindow(), None))
        out = []
        for vk in sorted(new):
            if vk == BACKSPACE:
                out.append(BACKSPACE)
                continue
            if vk == ESCAPE:
                out.append(ESCAPE)
                continue
            if ctrl_only:
                continue
            buf = ctypes.create_unicode_buffer(8)
            scan = u.MapVirtualKeyExW(vk, 0, hkl)
            # Flag 4: leaves the keyboard's dead-key state alone for the game.
            n = u.ToUnicodeEx(vk, scan, state, buf, 8, 4, hkl)
            if n > 0:
                out.extend(ord(c) for c in buf.value[:n] if ord(c) >= 0x20)
        return out
