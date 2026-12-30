# Caretakers Multiplayer: co-op mod for The Last Caretaker (beta)

Made out of love for The Last Caretaker. Built for my two kids; perhaps someone else would like to give it a try.

Windows and Linux (Steam + Proton, experimental)

Beta: tested with 2 players, also over Steam between two computers. Expect bugs. Testers and feedback are very welcome.

Unofficial fan mod, not affiliated with the developers of The Last Caretaker.

## Download and install

Get the latest version under [Releases](https://github.com/Bemno/Caretakers-Multiplayer/releases/latest).

- **Installer:** run `Caretakers-Multiplayer-Setup-x.y.z.exe`. It finds the game through Steam's library list. Windows may say *Windows protected your PC* because the mod is not code signed. Click **More info**, then **Run anyway**.
- **Manual:** install [UE4SS v4.0.0](https://github.com/UE4SS-RE/RE-UE4SS/releases/tag/v4.0.0) into `Voyage\Binaries\Win64`, then extract `Caretakers-Multiplayer-x.y.z-manual.zip` into the game folder (the one with `Voyage.exe`).
- **Linux** (Steam + Proton, experimental): run `Caretakers-Multiplayer-Setup-x.y.z.AppImage` (make it executable first). It installs, updates and starts the mod. Made by [WeslieDE](https://github.com/WeslieDE); see [installer-linux](installer-linux/README.md).

Start the game and click **Multiplayer**. Both players need the same version.

## Is it safe? What is in the download

It's fair to be careful with a mod that ships an exe and a DLL. Here is everything in it, and how to check it yourself.

| File | What it is |
|---|---|
| `dwmapi.dll`, `ue4ss\UE4SS.dll` and the rest of `ue4ss\` | [UE4SS](https://github.com/UE4SS-RE/RE-UE4SS) v4.0.0, the standard open source mod loader for Unreal Engine games (MIT). `dwmapi.dll` is how UE4SS loads itself into the game. The files are the official release, unmodified: the build downloads them and checks the SHA-256 (`package.py`). They are not stored in this repo. |
| `ue4ss\Mods\CoopSync\Scripts\*.lua` | The mod itself, plain Lua you can read: [`mod/CoopSync/Scripts`](mod/CoopSync/Scripts). It runs inside the game through UE4SS and syncs players, the boat, doors, items, power, building and so on. |
| `ue4ss\Mods\CoopSync\coopnet\coopnet.exe` (and the files next to it) | The network helper: [`coopnet/`](coopnet), Python compiled to an exe with [Nuitka](https://nuitka.net) so you don't need Python installed. The Lua mod starts it and talks to it through two text files. Details below. |
| `Caretakers-Multiplayer-Setup-x.y.z.exe` | The installer, made with [Inno Setup](https://jrsoftware.org/isinfo.php) from [`installer/caretakerz.iss`](installer/caretakerz.iss). |

**What coopnet does:**

- Sends game messages to the other player through Steam's own networking (`SteamNetworkingMessages` in the game's `steam_api64.dll`), or with LAN play over UDP ports 47020 (game) and 47021 (finding servers on the local network).
- Sends the host's save file to the guest when you join, and keeps a copy of your singleplayer saves while a multiplayer session runs, so multiplayer never changes them (`saves.py`).
- Reads and writes the clipboard for *Copy invite* (`clip.py`).
- Keeps a copy of the multiplayer world on the guest's computer too (`copies.py`), and sends the host's other mods to the guest if the guest accepts them (`modpack.py`).
- Checks whether the left mouse button is down, for the mod's menu buttons (`coopnet.py`).
- Reads the keyboard while the bug report box is open, because the game sometimes keeps the keys from it (`keys.py`). It only does so while the game is in front (it can't tell the game's window from another Unreal Engine game's), and reads no keys at other times.
- Sends a bug report to the developer when a player chooses to send one (`report.py`). See *Privacy*.
- Checks this repo's latest release on GitHub for the in-game update button (`update.py`). The installer it downloads is checked against the SHA-256 GitHub reports before it runs.

The mod has no servers of its own. Bug reports go to a Discord channel.

**How to check a download:**

- Every release is built by [GitHub Actions](.github/workflows/release.yml) from the source in this repo at the release tag. The build log is public, and the release notes link to it.
- Each release lists SHA-256 checksums (also in `SHA256SUMS.txt`).
- Each file has a signed build attestation from GitHub. With the [GitHub CLI](https://cli.github.com):
  ```
  gh attestation verify Caretakers-Multiplayer-Setup-x.y.z.exe --repo Bemno/Caretakers-Multiplayer
  ```
  This proves the file was built by this repo's workflow and not changed afterwards.

## Privacy

The mod only talks to the other player you choose to play with (through Steam, or directly on your LAN or by IP), to friends you have approved in the mod's friend list (whether you are hosting, the world's name and your mod version), and to GitHub to check for a newer release of this mod. To turn off the update check, delete `update.ini` in `Voyage\Binaries\Win64\ue4ss\Mods\CoopSync`.

**Bug reports** are the one thing that goes to the developer, through Discord, and only after one of the two players sends one:

- A report holds the text you wrote, the logs from this run of the game or the last one, and those of up to three earlier runs that were not sent before. It also says which versions of the mod, the game, UE4SS and Windows you have, how you were connected and how many controllers are plugged in. After a crash the game's own crash report goes along too, which names things like your processor and graphics card. Crash dumps go along only if you tick *Include crash dumps*, which is off every time you open the page.
- The other player is asked whether to send their logs too, and nothing of theirs is sent unless they say yes. (Versions up to 0.2.99 send their logs and crash dumps without asking, so both players should update.) If they are not connected, they are asked the next time you play together. Their crash dumps are never sent.
- Windows user names, player names (of three letters or more), Steam IDs and IP addresses are removed from the text files. Crash dumps are not cleaned and can hold such details.
- To turn bug reports off, for yourself and for reports the other player sends, close the game and delete `webhook.txt` in `Voyage\Binaries\Win64\ue4ss\Mods\CoopSync\coopnet`. An update puts the file back.

## Code signing

The installer is not code signed. A code signing certificate would show the developer's legal name, and free signing for open source projects requires a larger project than this one for now. Instead, every file can be checked against this repo (see *How to check a download* above), or you can build it yourself from the source below.

- Releases are built only by the [release workflow](.github/workflows/release.yml) from the source in this repo.
- Committer, reviewer and approver: [Bemno](https://github.com/Bemno), the only maintainer. Changes from others (pull requests) are reviewed before they are merged, and every release is approved by hand.
- The repository account uses two-factor authentication.

## Build it yourself

Windows, Python 3.13 and [Inno Setup 6](https://jrsoftware.org/isinfo.php):

```
py -3.13 -m pip install nuitka==4.3.5 pytest==9.2.0
py -3.13 -m pytest -q coopnet
py -3.13 package.py 0.0.0
```

The files end up in `dist\`.

## Known issues

- Only 2 players.
- Join from the main menu, not from inside a running world.
- Item charge and wear are not synced.

## Feedback

Bug reports, ideas and finding someone to play with: [Discord](https://discord.gg/X2AnHgQB2X), or open an issue here. Contact: bemno@tutamail.com

## Contributors

- [WeslieDE](https://github.com/WeslieDE): the Linux launcher (AppImage)
- [meigrafd](https://github.com/meigrafd): the C++ part (fast object lookups), mooring with the game's own lines, ConnectCable for cables, persistent removals, faster Steam transfers and the null-object guard, from the fork [meigrafd/Caretakers-Multiplayer](https://github.com/meigrafd/Caretakers-Multiplayer) (0.2.62), and the sync of placed objects, end-of-play hooks and the ConnectCable crash fix (0.2.66), and the newer C++ part, code locks, portals, map marks, signal module settings, the game's own cable plug and inventory backups from his 0.3.35 (0.2.74)
- [Vxlancity](https://github.com/Vxlancity): performance and robustness pass over the mod and coopnet (0.2.43); mod sync from host to guest, full cable refunds and steady cables on a jumping boat (0.2.45); fabricator materials kept on the mirror side and silent log errors fixed (0.2.46); boat copy stepped in pieces instead of one jump (0.2.48)

Thanks! Pull requests are welcome.

## License

Copyright (c) 2026 Bemno. Licensed under the GNU General Public License v3.0, see [LICENSE](LICENSE): you may use, change and share the code, but anything you distribute that is based on it must be released under the same license, with its source. Versions up to 0.2.6 were released under the MIT license.

The release files include UE4SS (MIT license, copyright the UE4SS team).
