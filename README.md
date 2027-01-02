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

**What coopnet does, and nothing else:**

- Sends game messages to the other player through Steam's own networking (`SteamNetworkingMessages` in the game's `steam_api64.dll`), or with LAN play over UDP ports 47020 (game) and 47021 (finding servers on the local network).
- Sends the host's save file to the guest when you join, and keeps a copy of your singleplayer saves while a multiplayer session runs, so multiplayer never changes them (`saves.py`).
- Reads and writes the clipboard for *Copy invite* (`clip.py`).
- Checks this repo's latest release on GitHub for the in-game update button (`update.py`). The installer it downloads is checked against the SHA-256 GitHub reports before it runs.
- Sends a bug report when you choose to send one (`report.py`). What is in it: see *Privacy* below.

It does not collect or send anything else, and it has no other servers.

**How to check a download:**

- Every release is built by [GitHub Actions](.github/workflows/release.yml) from the source in this repo at the release tag. The build log is public, and the release notes link to it.
- Each release lists SHA-256 checksums (also in `SHA256SUMS.txt`).
- Each file has a signed build attestation from GitHub. With the [GitHub CLI](https://cli.github.com):
  ```
  gh attestation verify Caretakers-Multiplayer-Setup-x.y.z.exe --repo Bemno/Caretakers-Multiplayer
  ```
  This proves the file was built by this repo's workflow and not changed afterwards.

## Privacy

The mod only talks to the other player you choose to play with (through Steam, or directly on your LAN or by IP), and to GitHub to check for a newer release of this mod. The one exception is a bug report, described below. To turn off the update check, delete `update.ini` in `Voyage\Binaries\Win64\ue4ss\Mods\CoopSync`.

**Bug reports.** The mod writes logs on your own computer while you play. They leave it only when you or the player you play with sends a bug report, which goes to the developers of the mod through a Discord channel. A report holds:

- what you wrote, and the logs of this session and of up to three earlier ones that have not been sent
- the versions of the mod, the game, UE4SS and Windows or Proton, the number of controllers, and whether you were host or guest and how you were connected
- for a report about the session you are in: the frame rate, ping and window size, where your character and the boat are, what you hold and what you did in the last 30 seconds
- after a crash: the game's crash report and crash dumps

Before the logs are sent, these are taken out: the user name in folder paths such as `C:\Users\name`, the names of the players in the session, IP addresses, and the computer and login IDs in crash reports. It is not perfect: player names of one or two letters stay, part of a user name with a space in it can stay where no folder follows it or on Linux, and a power cut can lose the list of names to take out. Steam IDs are replaced by a short code, the same one each time; someone who already knows a Steam ID can tell that it is the same.

Crash dumps are parts of the game's memory. They cannot be cleaned and can hold personal details such as your Windows user name. In 0.2.99 they go along when they fit, and the other player's logs (and dumps) are sent with yours without a question. The nightly builds of 0.3.00 send dumps only if you tick *Include crash dumps*, and ask the other player first.

Reports go to a private channel that only the mod's developers can read, and are deleted after 90 days at the latest. To have yours deleted sooner, send the report ID to bemno@tutamail.com.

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
- From inside a running world you can only join through Steam's "Join game". The game asks first, then goes through the title screen.
- Items in shared containers don't keep their charge and wear for the other player.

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
