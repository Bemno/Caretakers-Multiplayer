"""Builds CoopSync's DLL (dlls/main.dll of the mod) into out/main.dll.

    py -3 build.py <path to UE4SS.dll> [<copy the DLL here>]

Needs the MSVC build tools, nothing else. The DLL links against names listed in
src/ue4ss.def; every one of them must be in the given UE4SS.dll (package.py
passes the pinned UE4SS release it ships).
"""
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
OUT = HERE / "out"
DLL = OUT / "main.dll"
FLAGS = "/nologo /std:c++latest /O2 /MD /EHsc /W4 /WX /wd4324 /utf-8 /DNDEBUG /DNOMINMAX /DWIN32_LEAN_AND_MEAN".split()

_env = None


def msvc_env():
    global _env
    if _env is None:
        where = Path(os.environ["ProgramFiles(x86)"]) / "Microsoft Visual Studio/Installer/vswhere.exe"
        root = subprocess.check_output([where, "-latest", "-products", "*", "-property", "installationPath"], text=True).strip()
        vcvars = Path(root) / "VC/Auxiliary/Build/vcvars64.bat"
        env = dict(os.environ, PATH=f"{where.parent};{os.environ['PATH']}")  # vcvars64 looks for vswhere
        out = subprocess.check_output(f'"{vcvars}" >nul && set', shell=True, text=True, errors="replace", env=env)
        _env = dict(line.split("=", 1) for line in out.splitlines() if "=" in line)
    return _env


def run(*args, cwd=OUT):
    env = msvc_env()
    tool = shutil.which(args[0], path=env.get("Path") or env.get("PATH"))
    done = subprocess.run([tool, *map(str, args[1:])], cwd=cwd, env=env, capture_output=True, text=True, errors="replace")
    if done.returncode:
        sys.exit(done.stdout + done.stderr)
    return done.stdout


def exports(dll):
    return set(re.findall(r"^\s+\d+\s+[0-9A-F]+\s+[0-9A-F]{8}\s+(\S+)", run("dumpbin", "/nologo", "/exports", dll), re.M))


def wanted():
    return (HERE / "src/ue4ss.def").read_text().split("EXPORTS")[1].split()


def build(ue4ss_dll, dest=None):
    OUT.mkdir(exist_ok=True)
    missing = set(wanted()) - exports(ue4ss_dll)
    if missing:
        sys.exit("This UE4SS.dll lacks:\n" + "\n".join(sorted(missing)))
    run("lib", "/nologo", "/machine:x64", f"/def:{HERE / 'src/ue4ss.def'}", "/out:ue4ss.lib")
    run("cl", *FLAGS, "/LD", HERE / "src/main.cpp", "/Fe:main.dll", "/link", "ue4ss.lib")
    if dest:
        Path(dest).mkdir(parents=True, exist_ok=True)
        shutil.copy(DLL, Path(dest) / "main.dll")
    print(f"Built {DLL}")
    return DLL


if __name__ == "__main__":
    if len(sys.argv) not in (2, 3):
        sys.exit(__doc__)
    build(Path(sys.argv[1]).resolve(), sys.argv[2] if len(sys.argv) == 3 else None)
