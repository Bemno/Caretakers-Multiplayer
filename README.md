![A fishing boat and a lighthouse at night](installer-linux/assets/banner.jpg)

# Caretakers Multiplayer

**Two-player co-op for [The Last Caretaker](https://store.steampowered.com/app/1783560/).** Play over Steam or on your local network, on Windows or Linux (Steam + Proton, experimental).

[Download](https://github.com/Bemno/Caretakers-Multiplayer/releases/latest) · [Changelog](CHANGELOG.md) · [Discord](https://discord.gg/X2AnHgQB2X) · [Report a bug](https://github.com/Bemno/Caretakers-Multiplayer/issues)

> **Beta.** The mod is tested with 2 players, also over Steam between two computers. Expect bugs. Testers and feedback are very welcome.

Made out of love for The Last Caretaker, and built for my two kids. Perhaps someone else would like to give it a try. This is an unofficial fan mod, not affiliated with the game's developers.

## Contents

- [Features](#features)
- [Install](#install)
- [Play together](#play-together)
- [Update and uninstall](#update-and-uninstall)
- [Known issues](#known-issues)
- [What is in the download](#what-is-in-the-download)
- [Privacy](#privacy)
- [Build it yourself](#build-it-yourself)
- [Help and feedback](#help-and-feedback)
- [Contributors](#contributors)
- [License](#license)

## Features

- **A shared world:** players, the boat, doors, items, power and cables, building, machines, weather, sea loot and enemies are synced.
- **Easy to join:** use the friend list, a Steam invite code, or an IP address on your LAN or a VPN such as Tailscale.
- **Separate saves:** multiplayer worlds have ten slots of their own, plus autosaves. You can also copy a singleplayer world into multiplayer.
- **Either of you can host:** the guest gets a copy of the world when the host saves.
- **Mod sync:** the host's other mods can be sent to the guest, who is asked first.
- **Your choice of rules:** the host sets the autosave interval and friendly fire.

## Install

Both players need the mod, in the same version. Get it from [Releases](https://github.com/Bemno/Caretakers-Multiplayer/releases/latest).

### Windows installer

1. Close the game.
2. Run `Caretakers-Multiplayer-Setup-x.y.z.exe`. It finds the game through Steam's library list.
3. Windows may say *Windows protected your PC*, because the mod is not [code signed](#code-signing). You can [check the file](#check-a-download) first. To continue, click **More info**, then **Run anyway**.

### Manual install

1. Install [UE4SS v4.0.0](https://github.com/UE4SS-RE/RE-UE4SS/releases/tag/v4.0.0) into `Voyage\Binaries\Win64`.
2. Extract `Caretakers-Multiplayer-x.y.z-manual.zip` into the game folder (the one with `Voyage.exe`).

### Linux (Steam + Proton, experimental)

1. Download `Caretakers-Multiplayer-Setup-x.y.z.AppImage` and make it executable.
2. Run it. It installs, updates and starts the mod.

The launcher is made by [WeslieDE](https://github.com/WeslieDE). See [installer-linux](installer-linux/README.md) for details.

## Play together

Start the game and click **Multiplayer** in the main menu.

**To host:** on the **Host** tab, pick a world, choose **Steam** or **LAN**, copy the invite and send it to your friend. Then click **Start hosting**.

**To join:** on the **Join** tab, pick a friend who is hosting, or paste the invite code or IP address and click **Connect**. Join from the main menu, not from inside a running world.

During play, the Esc menu has the multiplayer save, load, options and bug report buttons. Saving and loading are for the host.

## Update and uninstall

**Update:** when a new version is out, the Multiplayer menu offers it. You can also run the new installer over the old version. On Windows, **Options > Updates** lets you choose *Stable* (the default) or *Nightly* (the newest builds, for testers).

**Uninstall:** if you used the installer, remove *Caretakers Multiplayer* in Windows Settings under Apps. If you installed by hand, delete `Voyage\Binaries\Win64\ue4ss\Mods\CoopSync`.

Both ways leave UE4SS in place, because other mods may use it. If you have no other mods, you can also delete `dwmapi.dll` and the `ue4ss` folder in `Voyage\Binaries\Win64`.

## Known issues

- The mod supports 2 players only.
- You can't join from inside a running world.
- Items in shared containers don't keep their charge and wear for the other player.

## What is in the download

It's fair to be careful with a mod that ships an exe and a DLL. This is everything in it, and how to check it yourself.

| File | What it is |
|---|---|
| `dwmapi.dll`, `ue4ss\UE4SS.dll` and the rest of `ue4ss\` | [UE4SS](https://github.com/UE4SS-RE/RE-UE4SS) v4.0.0, an open source mod loader for Unreal Engine games (MIT). `dwmapi.dll` is how UE4SS loads itself into the game. These are the official release files, unmodified. They are not stored in this repo: the build downloads them and checks their SHA-256 ([`package.py`](package.py)). Not in the manual zip. |
| `ue4ss\Mods\CoopSync\Scripts\*.lua` | The mod itself, in plain Lua you can read: [`mod/CoopSync/Scripts`](mod/CoopSync/Scripts). It runs inside the game through UE4SS. |
| `ue4ss\Mods\CoopSync\dlls\main.dll` | The mod's C++ part, built from [`native/`](native). It runs inside the game through UE4SS and does the work that would be too slow in Lua, such as keeping track of the game's objects. |
| `ue4ss\Mods\CoopSync\coopnet\coopnet.exe` and the files next to it | The network helper, built from [`coopnet/`](coopnet). It is Python compiled with [Nuitka](https://nuitka.net), so you don't need Python installed. The mod starts it and talks to it through two text files. |
| `Caretakers-Multiplayer-Setup-x.y.z.exe` | The installer, made with [Inno Setup](https://jrsoftware.org/isinfo.php) from [`installer/caretakerz.iss`](installer/caretakerz.iss). |

### What coopnet does

**Network**

- Sends game messages to the other player through Steam's own networking (`SteamNetworkingMessages` in the game's `steam_api64.dll`). LAN play uses UDP ports 47020 (game) and 47021 (finding games on the local network).
- Sends the host's save file to the guest when they join, and a copy of the world when the host saves (`copies.py`).
- Sends the host's other mods to the guest, if the guest accepts them (`modpack.py`).
- Checks GitHub for a newer version (`update.py`). A download is checked against the SHA-256 that GitHub reports before it is installed.
- Sends a bug report to the developer when a player chooses to send one (`report.py`). See [Privacy](#privacy).

**On your computer**

- Protects your singleplayer saves: they are copied when a multiplayer session starts and put back if they change (`saves.py`). The exception is the game's own account save, which holds progress that follows you between worlds.
- Reads and writes the clipboard for invites (`clip.py`).
- Checks whether the left mouse button is down, for the mod's menu buttons (`coopnet.py`).
- Reads the keyboard while the bug report box is open, because the game sometimes keeps the keys from it (`keys.py`). It only does so while the game is in front (it can't tell the game's window from another Unreal Engine game's), and reads no keys at other times.

### Check a download

- **Public builds:** every release is built by [GitHub Actions](.github/workflows/release.yml) from the source in this repo at the release tag. The build log is public, and the release notes link to it.
- **Checksums:** each release lists SHA-256 checksums, also in `SHA256SUMS.txt`.
- **Build attestation:** GitHub signs a statement for each installer, AppImage and zip that it was built by this repo's workflow and not changed afterwards. Check it with the [GitHub CLI](https://cli.github.com):

  ```
  gh attestation verify Caretakers-Multiplayer-Setup-x.y.z.exe --repo Bemno/Caretakers-Multiplayer
  ```

### Code signing

The installer is not code signed. A certificate would show the developer's legal name, and free signing for open source projects requires a larger project than this one for now. You can [check a download](#check-a-download) against this repo instead, or [build it yourself](#build-it-yourself).

- Releases are built only by the [release workflow](.github/workflows/release.yml) from the source in this repo.
- [Bemno](https://github.com/Bemno) is the only maintainer, and is committer, reviewer and approver. Pull requests are reviewed before they are merged, and every release is approved by hand.
- The repository account uses two-factor authentication.

## Privacy

The mod has no servers of its own. It talks only to:

- **the other player**, through Steam, or directly on your LAN or by IP.
- **friends you have approved** in the mod's friend list. They can see whether you are hosting, the world's name and your mod version.
- **GitHub**, to check for a newer version. To turn this off, delete `update.ini` in `Voyage\Binaries\Win64\ue4ss\Mods\CoopSync`.
- **the developer's Discord channel**, but only when a bug report is sent.

### Bug reports

- **What is sent:** the text you wrote, the logs from this run of the game or the last one, and those of up to three earlier runs that were not sent before. A report also names your versions of the mod, the game, UE4SS and Windows, how you were connected and how many controllers are plugged in. After a crash it includes the game's own crash report, which names things like your processor and graphics card.
- **Crash dumps** are sent only if you tick *Include crash dumps*, which is off every time you open the page.
- **The other player** is asked whether to send their logs too, and nothing of theirs is sent unless they say yes. If they are not connected, they are asked the next time you play together. Their crash dumps are never sent. Versions up to 0.2.99 send both without asking, so both players should update.
- **What is removed:** Windows user names, player names (of three letters or more), Steam IDs and IP addresses are removed from the text files. Crash dumps are not cleaned and can hold such details.
- **To turn bug reports off,** for yourself and for reports the other player sends, close the game and delete `webhook.txt` in `Voyage\Binaries\Win64\ue4ss\Mods\CoopSync\coopnet`. An update puts the file back.

## Build it yourself

You need Windows, Python 3.13, the Microsoft C++ (MSVC) build tools and [Inno Setup 6](https://jrsoftware.org/isinfo.php).

```
py -3.13 -m pip install nuitka==4.3.5 pytest==9.2.0
py -3.13 -m pytest -q coopnet
py -3.13 package.py 0.0.0
```

The files end up in `dist\`. The Linux launcher is built separately, see [installer-linux](installer-linux/README.md).

## Help and feedback

- **Chat, ideas and finding someone to play with:** [Discord](https://discord.gg/X2AnHgQB2X)
- **Bugs:** use *Report a multiplayer bug* in the game, or [open an issue](https://github.com/Bemno/Caretakers-Multiplayer/issues)
- **Email:** bemno@tutamail.com

Pull requests are welcome.

## Contributors

Thank you to everyone who has helped:

- **[WeslieDE](https://github.com/WeslieDE):** the Linux launcher (AppImage).
- **[meigrafd](https://github.com/meigrafd)**, from the fork [meigrafd/Caretakers-Multiplayer](https://github.com/meigrafd/Caretakers-Multiplayer):
  - 0.2.62: the C++ part (fast object lookups), mooring with the game's own lines, ConnectCable for cables, persistent removals, faster Steam transfers and the null-object guard.
  - 0.2.66: the sync of placed objects, end-of-play hooks and the ConnectCable crash fix.
  - 0.2.74: the newer C++ part, code locks, portals, map marks, signal module settings, the game's own cable plug and inventory backups (from fork version 0.3.35).
- **[Vxlancity](https://github.com/Vxlancity):**
  - 0.2.43: a performance and robustness pass over the mod and coopnet.
  - 0.2.45: mod sync from host to guest, full cable refunds and steady cables on a jumping boat.
  - 0.2.46: fabricator materials kept on the mirror side, and silent log errors fixed.
  - 0.2.48: the boat copy stepped in pieces instead of one jump.

## License

Copyright (c) 2026 Bemno. Licensed under the GNU General Public License v3.0, see [LICENSE](LICENSE). You may use, change and share the code, but anything you distribute that is based on it must be released under the same license, with its source. Versions up to 0.2.6 were released under the MIT license.

The Windows installer includes UE4SS (MIT license, copyright the UE4SS team).
