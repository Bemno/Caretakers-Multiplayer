#!/usr/bin/env bash
# Usage: build-appimage.sh [VERSION]
# Builds Caretakers-Multiplayer-Setup-VERSION.AppImage into ./dist (same naming as the Windows installer). CI runs this inside debian:bookworm so the
# binary only needs glibc 2.36 or newer; GL, X11/Wayland and D-Bus libraries come from the host.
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
ln -s usr/bin/caretakers-launcher AppDir/AppRun

TOOL=./appimagetool
if [ ! -x "$TOOL" ]; then
  curl -fsSL -o "$TOOL" https://github.com/AppImage/appimagetool/releases/download/1.9.0/appimagetool-x86_64.AppImage
  chmod +x "$TOOL"
fi
# --appimage-extract-and-run: no FUSE needed (containers, CI)
ARCH=x86_64 "$TOOL" --appimage-extract-and-run AppDir dist/Caretakers-Multiplayer-Setup-$VERSION.AppImage
rm -rf AppDir
ls -la dist
