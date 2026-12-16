#!/usr/bin/env bash
# Usage: build-appimage.sh [VERSION]
# Builds Caretakers-Multiplayer-Setup-VERSION.AppImage into ./dist (same naming as the Windows installer). CI runs this inside debian:bookworm so the
# binary only needs glibc 2.36 or newer; GL, libX11/libxcb, Wayland and D-Bus libraries come from the host. The X11 helper libraries
# winit loads at runtime (xkbcommon, Xcursor, Xrandr, Xi) are bundled: minimal systems lack libxkbcommon-x11 (AppImageHub test,
# 2026-12-14), and without it the window never opens.
set -euo pipefail
cd "$(dirname "$0")"
VERSION="${1:-0.0.0}"
cargo build --release --locked
BIN="${CARGO_TARGET_DIR:-target}/release/caretakers-launcher"

rm -rf AppDir dist && mkdir -p AppDir/usr/bin dist
install -m755 "$BIN" AppDir/usr/bin/
install -m644 packaging/caretakers-launcher.desktop AppDir/
install -m644 assets/icon.png AppDir/caretakers-launcher.png
ln -s caretakers-launcher.png AppDir/.DirIcon

mkdir -p AppDir/usr/lib
for lib in libxkbcommon.so.0 libxkbcommon-x11.so.0 libxcb-xkb.so.1 libXcursor.so.1 libXrandr.so.2 libXi.so.6 libXrender.so.1 libXfixes.so.3; do
  path=$(ldconfig -p | awk -v l="$lib" '$1 == l && /x86-64/ { print $NF; exit }')
  [ -n "$path" ] || { echo "missing $lib (apt-get install libxkbcommon-x11-0 libxcursor1 libxrandr2 libxi6)" >&2; exit 1; }
  cp -L "$path" AppDir/usr/lib/
done
cat > AppDir/AppRun <<'RUN'
#!/bin/sh
HERE="$(dirname "$(readlink -f "$0")")"
export LD_LIBRARY_PATH="$HERE/usr/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
exec "$HERE/usr/bin/caretakers-launcher" "$@"
RUN
chmod 755 AppDir/AppRun

TOOL=./appimagetool
if [ ! -x "$TOOL" ]; then
  curl -fsSL -o "$TOOL" https://github.com/AppImage/appimagetool/releases/download/1.9.0/appimagetool-x86_64.AppImage
  chmod +x "$TOOL"
fi
# --appimage-extract-and-run: no FUSE needed (containers, CI)
ARCH=x86_64 "$TOOL" --appimage-extract-and-run AppDir dist/Caretakers-Multiplayer-Setup-$VERSION.AppImage
rm -rf AppDir
ls -la dist
