import os

import coopnet
from test_bridge import LossyLink


def test_mods_dir_is_ue4ss_mods(tmp_path):
    io_dir = tmp_path / "ue4ss" / "Mods" / "CoopSync" / "io" / "main"
    io_dir.mkdir(parents=True)
    link = LossyLink(47111, "127.0.0.1:47112", 0.0)
    try:
        b = coopnet.Bridge(str(io_dir), link, str(tmp_path / "save"))
        assert os.path.normcase(b.mods_dir) == os.path.normcase(str(tmp_path / "ue4ss" / "Mods"))
    finally:
        link.sock.close()
