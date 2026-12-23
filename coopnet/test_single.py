import os
import subprocess
import sys
import threading
import time

import coopnet

HERE = os.path.dirname(os.path.abspath(coopnet.__file__))


def test_pulse_is_never_empty(tmp_path):
    path = str(tmp_path / "coopnet.alive")
    coopnet.write_pulse(path)
    stop = threading.Event()

    def beat():
        while not stop.is_set():
            coopnet.write_pulse(path)

    t = threading.Thread(target=beat)
    t.start()
    try:
        end = time.monotonic() + 2
        while time.monotonic() < end:
            with open(path, "rb") as f:
                assert len(f.read()) == 10
    finally:
        stop.set()
        t.join()


def test_claim_is_one_per_folder(tmp_path):
    first = coopnet.claim_dir(str(tmp_path / "a"))
    assert first
    assert coopnet.claim_dir(str(tmp_path / "A")) is None
    other = coopnet.claim_dir(str(tmp_path / "b"))
    assert other
    coopnet.release_dir(first)
    again = coopnet.claim_dir(str(tmp_path / "a"))
    assert again
    coopnet.release_dir(again)
    coopnet.release_dir(other)


def _start(io_dir, save_dir, port):
    return subprocess.Popen([sys.executable, os.path.join(HERE, "coopnet.py"), "--udp", "--dir", str(io_dir),
                             "--savedir", str(save_dir), "--listen", str(port), "--peer", "127.0.0.1:47198"],
                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def test_second_coopnet_quits_and_a_new_one_starts_after_a_kill(tmp_path):
    io_dir, save_dir = tmp_path / "io", tmp_path / "save"
    alive = io_dir / "coopnet.alive"
    first = _start(io_dir, save_dir, 47191)
    third = None
    try:
        end = time.monotonic() + 20
        while not alive.exists() and time.monotonic() < end:
            time.sleep(0.05)
        assert alive.exists()
        pid = (io_dir / "coopnet.pid").read_text()
        second = _start(io_dir, save_dir, 47192)
        assert second.wait(15) == 0
        assert first.poll() is None
        assert (io_dir / "coopnet.pid").read_text() == pid
        first.kill()
        first.wait(10)
        alive.unlink()
        third = _start(io_dir, save_dir, 47193)
        end = time.monotonic() + 20
        while not alive.exists() and time.monotonic() < end:
            time.sleep(0.05)
        assert alive.exists()
    finally:
        for p in (first, third):
            if p and p.poll() is None:
                p.kill()
                p.wait(10)
