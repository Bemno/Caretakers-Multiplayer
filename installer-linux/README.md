# Caretakers Multiplayer: Linux launcher

Small AppImage (about 4.5 MB) that installs, updates and starts the co-op mod for The Last Caretaker on Linux (Steam + Proton).

- Finds the game from Steam's own config (`~/.steam/registry.vdf`, `libraryfolders.vdf`, `appmanifest_1783560.acf`). If Steam is not found, pick the game folder (the one with `Voyage.exe`) in a file dialog.
- **Install / Update:** downloads the latest `-manual.zip` release and the pinned UE4SS build (both SHA-256 checked), copies them into the game folder and sets `dwmapi=native,builtin` in the game's Proton prefix. No launch option needed. If the prefix does not exist yet, start the game once from Steam and install again.
- **Play:** starts the game through Steam (`steam://rungameid/1783560`).

Download `Caretakers-Multiplayer-Setup-x.y.z.AppImage` from the [Releases](https://github.com/Bemno/Caretakers-Multiplayer/releases/latest), make it executable and run it. The in-game updater works on Linux too: on the Multiplayer page, Update to … downloads the manual zip under Proton instead of the Windows installer. Running this launcher again also updates.

## Build

Rust (stable) is enough. CI builds in `debian:bookworm` (glibc 2.36 or newer; OpenGL, X11/Wayland and D-Bus come from the host).

```
./build-appimage.sh 0.0.0        # -> dist/Caretakers-Multiplayer-Setup-0.0.0.AppImage
cargo test --release -- --include-ignored   # includes a network test against a throw-away fake game folder
```
