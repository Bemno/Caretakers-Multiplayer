import coopnet
import keys


class FakeUser32:
    def __init__(self):
        self.held = set()
        self.front = "UnrealWindow"

    def GetClassNameW(self, hwnd, buf, size):
        buf.value = self.front

    def GetAsyncKeyState(self, vk):
        return 0x8000 if vk in self.held else 0

    def GetKeyState(self, vk):
        return 0

    def GetForegroundWindow(self):
        return 1

    def GetWindowThreadProcessId(self, hwnd, pid):
        return 1

    def GetKeyboardLayout(self, tid):
        return 0x0409

    def MapVirtualKeyExW(self, vk, kind, hkl):
        return 0

    def ToUnicodeEx(self, vk, scan, state, buf, size, flags, hkl):
        c = chr(vk) if state[0x10] else chr(vk).lower()
        buf.value = c
        return 1


def test_typed_keys_once_per_press_with_shift_and_backspace():
    u = FakeUser32()
    t = keys.Typing(u)
    u.held = {0x41}
    assert t.poll() == []          # off until the mod asks
    t.set(True)
    assert t.poll() == [ord("a")]
    assert t.poll() == []          # held, not repeated
    u.held = {0x10, 0x42}
    assert t.poll() == [ord("B")]
    u.held = {0x08}
    assert t.poll() == [8]
    u.held = {0x11, 0x43}
    assert t.poll() == []          # ctrl+c is no text


def test_escape_only_from_the_game():
    u = FakeUser32()
    t = keys.Typing(u)
    t.set(True)
    u.held = {0x1B}
    assert t.poll() == [27]
    assert t.poll() == []
    u.held = set()
    t.poll()
    u.front = "Chrome_WidgetWin_1"
    u.held = {0x1B}
    assert t.poll() == []


def test_no_key_is_read_while_another_window_is_in_front():
    u = FakeUser32()
    t = keys.Typing(u)
    t.set(True)
    u.front = "Chrome_WidgetWin_1"
    asked = []
    real = u.GetAsyncKeyState
    u.GetAsyncKeyState = lambda vk: asked.append(vk) or real(vk)
    u.held = {0x41}
    assert t.poll() == [] and asked == []
    u.held = {0x42}
    u.front = "UnrealWindow"
    assert t.poll() == []          # held since the other window
    assert t.poll() == []
    u.held = set()
    assert t.poll() == []
    u.held = {0x42}
    assert t.poll() == [ord("b")]


def test_keys_reach_lua_while_typing(tmp_path):
    d = tmp_path / "k"
    d.mkdir()
    b = coopnet.Bridge(str(d), coopnet.UdpLink(47141, "127.0.0.1:47142"), str(tmp_path / "save"))
    b.mouse_down = lambda: False
    u = FakeUser32()
    b.typing = keys.Typing(u)
    with open(b.out_path, "ab") as f:
        f.write(b"typing|1|1\n")
    u.held = {0x48}
    b.step()
    with open(b.in_path, "rb") as f:
        assert f.read().decode().splitlines() == ["key|0|104"]
    b.link.sock.close()
