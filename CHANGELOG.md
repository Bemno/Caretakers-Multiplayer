# Changelog

## 0.2.95 — 2026-12-26

Things dropped in the water float for both players, the guest no longer crashes when the host flies the photo drone, and your things follow when you save into a new slot. Still a beta for 2 players; feedback is very welcome.

- Fix: what one player dropped in the water sank to the sea floor for the other
- Fix: things far away could fall through the ground for the other player before the ground had loaded
- Fix: the guest's game could crash when the host started flying the photo drone
- Fix: after saving into a new slot and quitting right away, both players could start without their things. Both players need this version
- Fix: containers could jump to the wrong place when the guest joined
- Fix: scrap and other things that appeared next to a machine were sometimes only seen by one player
- Bug reports: if the other player is not connected when you send one, their logs are sent the next time you play together

## 0.2.94 — 2026-12-25

Fixes a crash that could close the game in the middle of normal play. Still a beta for 2 players; feedback is very welcome.

- Fix: the game could suddenly crash while you were just walking around, when the mod asked about an item the game had already removed

## 0.2.93 — 2026-12-25

Both players now have the world on their own computer, so either of you can host it next time. Still a beta for 2 players; feedback is very welcome.

- When the host saves, the same world is saved for the guest too, in the same slot. A new world gets a new slot, and another world the guest already has there is never overwritten. Both players need this version
- To swap host: both close the game, the other player hosts the world and you join. Each keeps their own things
- If you both played the same world separately, the host's version takes the slot and the guest's own version is kept under Other worlds
- Slots show the date and time of the last save, and whether you were host or guest
- When the host exits to the menu, the guest goes to the main menu too instead of trying to join again
- The bear (Teddy) works for both players: each has their own, and the other player sees it. After swapping host, the bears may not remember whose they are
- Fix: the host's game could crash when leaving the world while the guest carried something
- Fix: closing the UE4SS console window on exit is no longer reported as a crash

## 0.2.92 — 2026-12-24

Leaving without saving no longer loses what you played, and cables that came loose after loading are plugged in again. Still a beta for 2 players; feedback is very welcome.

- The host's world is saved as an autosave when you pick Exit Game or Exit to desktop, and before you load another world from the Esc menu
- Start hosting asks which one to load when a world has an autosave newer than its slot
- Fix: cables could have one end loose after every load. The host now plugs that end in again when its socket is there, also in worlds that already have the problem. An end you pulled out yourself stays out

## 0.2.91 — 2026-12-24

The fabricator no longer loses materials or parts, the bug report box stays open while you type, and the boat no longer flies off when a dead guest's world reloads. Still a beta for 2 players; feedback is very welcome.

- Fix: the fabricator spent materials for the other player too, could stop halfway through a queue and gave some parts twice. Now only the one who queued pays, and both get the same parts. The other player sees the printing, but not the queue
- Fix: a guest who joined while the host was crafting or dropping things could have some of them twice
- Fix: P and Backspace closed the bug report box
- Fix: if the guest's game reloaded the world after dying, the boat could be thrown away. The guest now joins again by itself
- Fix: after the guest joined again, both games could think the other one steered the boat
- Fix: the recycler gave double material for a crate or scrap that was carried to it
- Mounted cables show the flow for both players
- A moored boat stays level over time
- The other player stands on the floor in elevators and is visible on ladders

## 0.2.90 — 2026-12-23

Fixes the mod starting its connection program several times during a long session. Still a beta for 2 players; feedback is very welcome.

- Fix: in long sessions the mod could start coopnet, the program that connects the two games, again and again although it was already running. Now there is only one per game
- Fix: because of that, a bug report could be sent many times or say that it failed

## 0.2.89 — 2026-12-23

The guest gets the starting Torch, and the Mods page only lists mods you added yourself. Still a beta for 2 players; feedback is very welcome.

- Guest: you now get the starting Torch in a new world (key 2, or hold T and pick it). Before, the key was there but the lamp was missing. Guests who already played without one get it at the next join
- The light of the Nebula head lamp is now visible to the other player
- The guest follows when the host makes a new world and loads another one right after; before, the guest stayed behind and its items could be saved for the wrong world
- Multiplayer options > Mods only lists mods you added yourself, not the ones that come with UE4SS

## 0.2.88 — 2026-12-23

The recycler gives back everything you put in, also for the guest and with both players using it at once. Still a beta for 2 players; feedback is very welcome.

- Fix: the recycler could give too little or nothing when the guest used it with the host nearby
- Fix: with both players using the recycler at the same time, some of the scrap or material could disappear
- Fix: reinstalling the mod from UE4SS's own mod list while playing crashed the game. With a guest connected it can still close the host's game, so do it before you host
- Fix: a map mark could be sent to the other player again and again

## 0.2.87 — 2026-12-23

Crafting no longer removes the same kind of item for the other player, the guest can fight creatures properly, and cables and hoses stay in sync when both players handle them. Still a beta for 2 players; feedback is very welcome.

- Fix: crafting an item could remove a finished one of the same kind on the boat in the other player's game, for example diesel engine cylinders
- Fix: the guest's shots now hurt creatures, creatures shoot at the guest too, and the guest can take dead ones apart
- Fix: a cable or hose laid by one player and moved by the other could turn into several, be impossible to pull out, or be missing for one of you
- Fix: mounted cables laid by one player could be missing for the other
- Fix: cables could lie inside the deck for the guest
- Fix: with the guest driving, the boat could stop when a machine put out an item or when it hit floating materials, and loose things and carried items slid off
- Fix: materials one player drops on the ground can be used at once for the other player's crafting, and the rest of the pile stays the same for both
- Fix: the recycler's rollers now turn for both players
- Fix: the host's game stuttered every 5 seconds after the guest had looted far away
- Known: the boat can still make a sudden jump for the guest, and it can lean when the guest tows a dead shark or whale. Please send a report if you see it

## 0.2.86 — 2026-12-22

The host's cable extenders and their cables no longer disappear when the guest takes away one of their own, and machines no longer flip between two states. Still a beta for 2 players; feedback is very welcome.

- Fix: when the guest removed a cable extender, the host could lose a different one up to 15 m away, along with its cable connections
- Fix: a machine that picks its own state could be switched back and forth between the two games for minutes

## 0.2.85 — 2026-12-22

The host no longer crashes when the guest kills a swarm creature that is already gone, and the guest sees the host's sharks where they are. Still a beta for 2 players; feedback is very welcome.

- Fix: the host's game could crash when the guest killed a swarm creature that had already died for the host
- Fix: the host's sharks and other creatures could be missing for the guest, because the copy was destroyed as soon as it was made; it is now made where the host's creature is
- Fix: a mooring line hooked into a dead shark now shows up for the guest too
- Fix: towing a dead shark no longer makes the mod treat the boat as moored

## 0.2.84 — 2026-12-22

A pile of materials in the boat's hold no longer rolls the boat onto its side. Still a beta for 2 players; feedback is very welcome.

- Fix: the mod welded loose materials dropped in the hold into the hull one by one, and a pile of them could tip an anchored or just unmoored boat right over. The mod no longer welds them; the pile still comes along with the boat

## 0.2.83 — 2026-12-22

Friendly fire can now be turned on in Multiplayer options, flames and muzzle flashes show at the other player, and a moored boat no longer loads leaning to one side. Still a beta for 2 players; feedback is very welcome.

- New: Friendly fire in Multiplayer options, set by the host and off by default. Weapons and melee then hurt the other player
- Fix: the flame of the flame pistol now shows at the other player, and automatic fire shows a muzzle flash for every shot
- Fix: the other player raises the weapon again after switching weapons
- Fix: a shark killed by the guest vanished for the guest; it now stays where it died, and the host's dead shark no longer goes on hunting
- Fix: a boat loaded while moored could lie about 4 degrees askew until the line was taken off and put back; it now rights itself shortly after loading
- Fix: right after joining, both characters could slide slowly over the deck until someone moved
- Fix: joining could fail when the network helper stopped at start, while the session's save folder was being cleared
- Fix: soil the guest puts in a plant bed now reaches the host (found by meigrafd)
- Fix: many items taken in by the recycler at once now disappear for the other player too (found by meigrafd)

## 0.2.82 — 2026-12-21

Large crates no longer fall through a boat the other player drives, and a guest entering a new area no longer sends the level's lamps, doors and spawners to the host. Still a beta for 2 players; feedback is very welcome.

- Fix: large crates dropped on a boat the other player drove fell through the hull and were saved deep under the sea (report from Mike5395). A crate that falls more than 3 m below where it lay on deck is put back and fastened to the boat
- Fix: when the guest entered a new area, the level's own lamps, door panels, spawners and triggers were sent to the host, which made extra copies of some. Only things made during play are sent now
- Fix: the game's weather volumes were sent to the other player, and removing the copy could remove the original, so weather could differ between the two games
- The bug report now shows whether the other player's flamethrower flame arrived (for the open "no fire sync" report)

## 0.2.81 — 2026-12-21

Cables you lay now reach the other player even when you walk on at once, with fixes taken from meigrafd's fork (0.3.35 to 0.3.37). Still a beta for 2 players; feedback is very welcome.

- Cables: a new cable is told from one of the save by what the game saved with it, not by how near the player stands, so a long cable or one laid while walking on reaches the other player plugged in at both ends (meigrafd)
- Cables that were unloaded and come back (sailing off and back) are not sent again
- Cables a level makes ready-wired in a room are each game's own and are no longer copied, so they no longer lie twice or loose on the floor (meigrafd)
- The dismantle tool can no longer take apart the other player's puppet or the hidden backpack crate on it, which emptied their backpack onto the ground (meigrafd)
- Boat engines no longer go out under way because of the guest's copy of the engine (meigrafd)
- Exodus rocket: hatches, door, top and countdown are shared (meigrafd)

## 0.2.80 — 2026-12-20

Recycler output stays on the boat while the other player drives, the recycler no longer flips between players, enemy copies stay for the guest, and the host's cables stay when the guest has the menu open. Still a beta for 2 players; feedback is very welcome.

- Recycler output landing on other pieces is kept on the boat for the player who is not running the boat's physics; it was left behind as the boat sailed, or lay loose in front of it and stopped it
- When both players stand at the recycler, the one closest runs it; before, it switched between the two games twice a second
- The guest's copies of the host's sharks, angels and rolling enemies are no longer removed and made again every minute
- A guest's copy of a cable without a save id (made while the Esc menu was open) no longer removes another cable at the host when it goes

## 0.2.79 — 2026-12-20

Mounted cables a guest lays no longer disappear after the host's autosave, and bug reports can be sent again after updating from the menu. Still a beta for 2 players; feedback is very welcome.

- Mounted cables: when the host remade its copy of a guest's mounted cable, the old copy's removal was sent back and took the guest's own cable; it is no longer sent
- coopnet: after an update's restart the old coopnet could quit just after the game started, and none ran for the session ("no answer from coopnet"); the mod now starts it again when its heartbeat is gone for 30 s

## 0.2.78 — 2026-12-20

The Multiplayer button opens with a controller, joining a host with the same mods no longer asks to install them, and the bug report box no longer closes on the letter p. Still a beta for 2 players; feedback is very welcome.

- Controller: pressing A on Multiplayer opened the game's hidden Developer maps dialog instead; that dialog is now closed and the Multiplayer window opened
- Mod sync: on the title screen the guest compared before it had its own mod list, so every host mod looked missing; it now waits for its own list
- Bug report box: P, Backspace and Enter are blocked in all of the game's key lists while the box is open, so typing them no longer closes the menu

## 0.2.77 — 2026-12-20

Cables no longer pop out of cable extenders the guest builds, and the DLL now keeps watch of all the classes the mod asks for, with a fix from meigrafd's fork (0.3.36). Still a beta for 2 players; feedback is very welcome.

- Building: the placement preview that the game removes when a blueprint is placed is no longer sent as a removal; it took the other player's copy of the new extender, so cables plugged into it popped out
- DLL (meigrafd): 256 watched classes instead of 32, so the last ones the mod asks for are no longer silently left out; a refused class is now logged

## 0.2.76 — 2026-12-20

Building a cable extender as guest no longer removes the host's extender nearby, along with all cables plugged into it. Still a beta for 2 players; feedback is very welcome.

- Removal of a thing without a save id is never matched to a module or extender placed in the world

## 0.2.75 — 2026-12-20

Joining a host with mods you lack installs them again without "Mod sync failed", and the mouse pointer no longer stays over the game after joining. Still a beta for 2 players; feedback is very welcome.

- Mod sync: a mod pack reported more than once no longer overwrites a finished install with "no pack received"
- After the world has loaded, the game switches the mouse back to game mode if the menu's pointer is still showing

## 0.2.74 — 2026-12-20

Code locks, portals, map marks and signal module settings are now shared, with code from meigrafd's fork (0.3.35), and the Multiplayer button works with a controller again. Still a beta for 2 players; feedback is very welcome.

- Controller: Multiplayer on the title screen can be selected and opened with A again (GitHub #18, thanks NosYaMx)
- A door's code lock that a mission opens for one player is open for the other too, also for a player who joins later (meigrafd)
- The map's yellow mark and the places one player has found show for both players (meigrafd)
- Portals: addresses, favourites, names, the destination set at a console and a portal's activation are shared (meigrafd)
- Signal modules of Update 8: a chip's program, logic gates, processors and other settings are the same in both games, and sensors show the host's reading (meigrafd)
- Cables: short cables and cables with one end already in are plugged in the game's own way for the other player (meigrafd)
- A mission step done by the other player that stays open in your list shows a short note on screen
- The guest's inventory file is kept as a backup once per world (.bak1 to .bak5 in io/main) (meigrafd)
- The C++ part is updated to meigrafd's 0.3.35

## 0.2.73 — 2026-12-20

Opening Multiplayer now asks whether to install a new version, and the game starts again by itself after updating. Still a beta for 2 players; feedback is very welcome.

- Multiplayer checks for a new version each time it opens. If there is one, you are asked: Yes downloads it, closes the game, installs and starts the game again; Not now keeps your version and does not ask again for that one (the Update button stays on Host and Join)
- After updating, the game no longer fails to start with Steam's "game already running": the installer waits until the game has fully closed

## 0.2.72 — 2026-12-20

The barge turns again when a jet ski or gyrocopter is tied to it with a mooring line. Still a beta for 2 players; feedback is very welcome.

- A mooring line between the barge and another vehicle (jet ski, gyrocopter, another boat) no longer counts as mooring the barge at a quay. Before, the mod calmed the barge as if moored and it would not turn until the jet ski was removed (reported by Zanek)

## 0.2.71 — 2026-12-20

The other player's name now shows above their head, also through walls, and can be turned off in Multiplayer options. Still a beta for 2 players; feedback is very welcome.

- The other player's name (the one chosen in Host or Join) shows above their head, through walls and at any distance: black by day, white at night
- New setting Player names on/off in Multiplayer options and the Esc menu. Each player chooses for themselves, also the guest while playing
- The Esc menu's Multiplayer options show only the settings (no host mod list)
- A crash while the game is closing (for example when quitting for an update) no longer asks for a bug report
- A bug report after a crash also includes earlier runs that never reached us

## 0.2.70 — 2026-12-20

The Mods tab in the Multiplayer window now shows each mod's version and web address. Still a beta for 2 players; feedback is very welcome.

- Multiplayer > Mods: hover a mod to see its version and its GitHub or Nexus page on the right, when the mod's readme, changelog or script names one. UE4SS's own mods link to the UE4SS page

## 0.2.69 — 2026-12-20

Short cables connected by the guest now plug in at both ends for the host, and elevators and light switches stay in sync. Still a beta for 2 players; feedback is very welcome.

- Cables: a short cable player 2 connects at both ends (for example between two modules close together) is shortened to fit on player 1's side and plugged into both sockets, instead of lying in a heap
- Elevators and light switches: pressing Up/Down or flipping a light switch as player 2 now reaches player 1 every time
- Multiplayer window: buttons on the left, the right half explains the button under the mouse; paired buttons such as Confirm/Cancel share a row
- Options: Check for updates shows the installed versions of Caretakers Multiplayer and UE4SS
- Doors dragged open by hand are logged, to find a door that did not open for the other player

## 0.2.68 — 2026-12-19

Switching between host and guest without restarting the game now asks for a restart instead of crashing, and the Multiplayer window gets a bug report button on Host and Join. Still a beta for 2 players; feedback is very welcome.

- Host and guest roles can no longer be swapped in the same game run: the game asks for a restart instead of crashing a second after joining
- Multiplayer window: bug report button on Host and Join, and each button explained in a column on its left
- No more "mods differ" warning for UE4SS's own mods or mods.txt lines without a mod folder
- Linux: the update button no longer offers the version that is already installed after updating with the launcher over a manual zip

## 0.2.67 — 2026-12-17

Fixes a guest crash about a minute after joining a host with mods the guest does not have. Still a beta for 2 players; feedback is very welcome.

- The host no longer sends the world a second time when the mod question times out; the guest reloaded it mid-play and crashed

## 0.2.66 — 2026-12-17

Made for the game's Update 8: modules that break now break for both players, loose things no longer vanish for the other player, and cables connect without crashes, with parts contributed by meigrafd. Still a beta for 2 players; feedback is very welcome.

- Update 8: cables are connected without the game function that Update 8 removed, and the crash when the other player's cable was plugged in is fixed (thanks to meigrafd)
- Update 8 clears loose things without a save id near the player in bursts; these no longer remove the other player's scrap, crates and junk
- A module that breaks for one player (e.g. the boat's diesel engine) now breaks for the other too; repairs already followed
- Placed objects in Update 8 are synced with meigrafd's new code, with end-of-play hooks in the C++ part
- Loose items without a save id can be carried and are seen by the other player, without doubles
- Things set down very far from the other player wait frozen until that player comes near instead of falling through unloaded ground
- Doors and switches changed far from the other player are set when the other player arrives
- Cables that come loose when the boat unloads far from a player are no longer sent
- The other player's weapon is held forward and aims where they look, instead of pointing down
- Muzzle flash at the other player's weapon for every shot
- The other player's figure is put back if something moves it while it stands still
- Clicks in the Multiplayer window count when the cursor just left the button (two games on one computer)
- Fixed an error in the log when the Multiplayer window opened

## 0.2.65 — 2026-12-17

Things one player changes now reach the other even where the other's game had nothing loaded, sea mines explode for both, and the Multiplayer button no longer opens "Developer maps". Still a beta for 2 players; feedback is very welcome.

- Scrapped, dismantled or picked-up things stay gone for the other player, also where they were far away or on another level: what is not found waits until that place loads, and the host keeps it with the world
- Loose items without a save id (barrels, bollards, scrap) are matched within 15 m, as they settle differently in the two games
- Items carried far away and machines switched far away are set the same when the other player arrives
- A sea mine shot by one player explodes for the other too, also when shot from far off
- Dropped anchors sink for the player who is not driving (they hung under the spools)
- A mooring line laid right after the lines were taken out is seen by the other player
- A gyrocopter or other vehicle parked on the boat rides along when the other player drives, and is no longer lost for both
- A cable into an extender the other player takes apart no longer grows longer
- Multiplayer on the title screen opens the Multiplayer window instead of the game's hidden "Developer maps"

## 0.2.64 — 2026-12-16

Fixes game crashes when laying cables, and the Linux AppImage now starts on minimal systems. Still a beta for 2 players; feedback is very welcome.

- No more crash a second or two after a cable is plugged in, for the host or the guest: cables are connected the 0.2.61 way again, without the game's ConnectCable (from two in-game bug reports)
- Linux: the AppImage carries the X11 keyboard and cursor libraries it needs, so it starts on systems without libxkbcommon-x11 (Linux launcher by WeslieDE)

## 0.2.63 — 2026-12-16

Fixes a host crash when the other player lays cables. Still a beta for 2 players; feedback is very welcome.

- The host's game no longer crashes when player 2 lays cables or builds cable extenders: the host plugs in cable copies the 0.2.61 way again, and only player 2's game uses the game's own ConnectCable (from an in-game bug report)

## 0.2.62 — 2026-12-16

A big thank you to meigrafd: this release is built on ideas and code from the fork by meigrafd (github.com/meigrafd/Caretakers-Multiplayer), with a C++ part that makes the mod faster, calmer mooring with the game's own lines and several fixes. Still a beta for 2 players; feedback is very welcome.

- New C++ part (dlls/main.dll, from meigrafd's fork): the engine tells the mod when objects appear and disappear, so the mod's world scans are 10-50 times faster. Without the DLL the mod works as before
- Mooring with the game's own lines (from meigrafd's fork): a moored boat is held by its lines as in singleplayer and lies calm at the quay
- Cables the other player plugs in are connected with the game's own ConnectCable, so both ends sit in the right sockets (from meigrafd's fork)
- Things the other player picks up or scraps stay gone after loading (removed through the game's persistence, from meigrafd's fork)
- Lazarus grow shelves get water and power for both (report by meigrafd)
- Worlds over Steam transfer faster (higher Steam send rate, from meigrafd's fork)
- coopnet is stricter with what it reads from the game and the other player, and a null-object guard turns rare engine crashes into harmless errors (from meigrafd's fork)

## 0.2.61 — 2026-12-15

Quest voice lines, phone calls and the world changes quests make now reach both players. Still a beta for 2 players; feedback is very welcome.

- Phone calls are heard by both players: the call's voice and subtitles play for the other player too, and the ringing stops (GitHub #19)
- Quest voice lines play for both players, once each
- Doors and Peco locks that a quest locks or unlocks change for both players
- Radio (uplink) towers switched on by one player are on for both, and the quest task completes for both
- The portal at Lazarus: dialing an address opens it for both players to the same place, and closing it closes it for both
- No more "Mods differ: only here: CoopSync" warning when one player installed with Vortex (GitHub #17)

## 0.2.60 — 2026-12-15

Fixes for items not syncing in places you have not visited since the last save, smaller log files, and controller support in the Multiplayer menu. Still a beta for 2 players; feedback is very welcome.

- Items picked up or carried in a newly loaded area now vanish and move for the other player too. The two games can give the same item different ids there; the item's type and place now go along, so the right one is used and nothing else disappears
- Items without a save id (common at some places) now vanish for the other player when picked up
- The io files between the mod and coopnet are emptied while playing and stay around 1 MB (GitHub #20)
- With a controller you can select and open Multiplayer on the title screen, and one press per button is enough in the Multiplayer window (GitHub #18, not yet tested with a real controller)

## 0.2.59 — 2026-12-14

Bug reports now keep the logs of your last three game runs, and this release also brings the Multiplayer window fixes from 0.2.58. Still a beta for 2 players; feedback is very welcome.

- A bug report carries the logs of the three runs before the current one, so restarting a couple of times after a problem no longer loses them (idea by Vxlancity)
- From 0.2.58: Start hosting in the Multiplayer window no longer sends you back to the title screen, and a friend joining over LAN or Tailscale gets in again (GitHub #16)
- From 0.2.58: the Multiplayer window no longer jumps between two widths (GitHub #15)

## 0.2.58 — 2026-12-14

Fixes for the new Multiplayer window on the current game build. Still a beta for 2 players; feedback is very welcome.

- Start hosting in the Multiplayer window no longer sends you back to the title screen after a few seconds (GitHub #16)
- The Multiplayer window no longer jumps between two widths, so the buttons work with one click (GitHub #15)

## 0.2.57 — 2026-12-13

A new Multiplayer window on the title screen. Still a beta for 2 players; feedback is very welcome.

- Multiplayer on the title screen now opens a window like the game's Options, with the tabs Host, Join, Options and Mods and a help text on the right for every row, in all languages
- Host: your name, a Save button with the ten slots, Steam or LAN, the invite (Steam code or your LAN address) with a Copy button, and Start hosting
- Join: your name, hosts and online friends in green, and one box for an IP address, Steam id or invite code (paste with Ctrl+V)
- Options: manage saves (play, rename, move, delete, autosaves, import singleplayer), autosave interval, friends, Check for updates, bug report, and the version with the latest changelog

## 0.2.56 — 2026-12-12

A fix for the boat being launched into the air when something landed askew on its deck. Still a beta for 2 players; feedback is very welcome.

- The host's own props that the game chose not to weld (lying askew on the deck) are no longer welded into the boat by the mod; this launched an anchored boat onto the pier. Thanks to fubsi for the detailed report and analysis (GitHub #14)
- Props from the other player now ignore the hull before they are welded into it (GitHub #14)
- A free-standing crate on the ground that player 1 moves with F is now in the new place for player 2 too

## 0.2.55 — 2026-12-12

Fixes for lag and a crash after long trips, freezing after a revive, grinder output and cables laid by player 2 on the boat. Still a beta for 2 players; feedback is very welcome.

- No more lag after the host has been far from the boat (over 5 km) and comes back
- Player 2 is no longer thrown off the boat or crashes when the host returns from far away; nothing on deck doubles or vanishes
- Less general lag for player 2 after the host has been far away
- After a revive in a cold place you stay warm for 5 minutes instead of freezing to death again
- Grinder output left in the tray by one player is no longer deleted when the other player runs the machine
- Grinders on land no longer give double output right after arriving at a new place
- Cables laid by player 2 on the boat now have the same shape for the host, plugged into the boxes (GitHub #4)
- Lamps and other things no longer vanish for player 2 when the host leaves a place

## 0.2.54 — 2026-12-11

Fixes for crates on the moored boat, junk on land, far-away egg sacks and the Surface Runner, and pak mods in the Mods menu. Still a beta for 2 players; feedback is very welcome.

- A crate player 2 sets down on the moored boat no longer falls through the deck while the lines pull the boat in
- Junk on the ground at a new place is the same for both players and no longer vanishes or doubles for player 2
- An egg sack player 2 bursts far from player 1 stays burst for both, also after save and load
- Mooring the barge no longer freezes the Surface Runner; it can be driven and follows for the other player
- Multiplayer options > Mods… also lists pak mods and AssetBridge and switches them on and off (takes effect after a restart)
- Player 2 sees the host's mods in Esc > Multiplayer options

## 0.2.53 — 2026-12-10

Creatures that player 2 kills far from player 1 now stay dead for both. Still a beta for 2 players; feedback is very welcome.

- Far apart (over 600 m), a creature player 2 kills uses up its spawner at the host too, so after save and load it does not come back (checked at Lazarus Complex on the bench)
- The host tells player 2 which spawners it has used up, so an older copy of the save does not respawn them

## 0.2.52 — 2026-12-10

Fix for things destroyed from a distance. Still a beta for 2 players; feedback is very welcome.

- A camera, nest or creature that player 2 destroys 30 to 200 m away is now removed for player 1 as well; before, anything over 30 m away was treated as the world unloading and never sent

## 0.2.51 — 2026-12-10

Two players can now be in different places on the map. Still a beta for 2 players; feedback is very welcome.

- When player 2 is far from player 1, the host loads the world around player 2 as well, so a boat sailed away and what happens there are saved with the host's world
- Far apart, player 2 runs its own creatures, swarms and loot there; back near the host, the host's apply as before
- Fix: loose items could make the mod lag for a long time when the world was loaded far from the host

## 0.2.50 — 2026-12-09

A Mods menu in Multiplayer options and a fix for a false alarm in the mod sync. Still a beta for 2 players; feedback is very welcome.

- Multiplayer options > Mods…: every mod folder is listed with its version, tick the ones that should load when you host; a restart applies the choice (the host's ticked mods are what mod sync offers the guest)
- Mod sync: after a successful install the guest no longer gets "installed but different" for every mod
- The other player's character no longer has a fallback to the old mesh puppet (the `gammal_docka.txt` file does nothing now)
- Texts for the new menu and the autosave "never" option are translated in all 13 languages

## 0.2.49 — 2026-12-08

Fixes from Vxlancity and one from last night's bug reports. Still a beta for 2 players; feedback is very welcome.

- The followed boat no longer jumps several metres in one frame: a big step is taken in pieces of 150 cm, a big turn is capped, a real teleport (docking, quest change) is unchanged (Vxlancity, PR #12)
- Dead objects answer "not alive" instead of throwing into the bug report log; boxes, gear and peer power read their mesh only when it is alive (Vxlancity, PR #11)
- Esc menu: Enter no longer presses the focused Back button while the bug report box is open
- The step limits of the followed boat now survive the counter reset every ten seconds (Vxlancity)

## 0.2.47 — 2026-12-08

Fixes from last night's bug reports. Still a beta for 2 players; feedback is very welcome.

- Junk taken apart with the dismantle tool is gone for the other player too, and cannot be taken apart twice for the same materials
- No more fan of stiff cables from a socket when a cable is laid while the other player has the Esc menu or bug report open
- The other player's draw and holster sounds no longer play as your own
- In the bug report box, Backspace and P no longer close the Esc menu; Escape still does

## 0.2.46 — 2026-12-07

Fabricator materials no longer vanish on the mirror side, and a set of silent errors is gone from the log, all contributed by Vxlancity (PR #9, #10). Still a beta for 2 players; feedback is very welcome.

- When the other player queues at the fabricator, the materials it takes from the boat's storage are put back again; one unreadable entry in the fabricator's inventory list used to hide everything behind it (Vxlancity)
- A built piece whose mount is gone is placed at its world position instead of going missing (Vxlancity)
- Dropping junk, standing at the wheel and the other player's power level no longer leave errors in the log, and the power level keeps updating while you drive the boat (Vxlancity)

## 0.2.45 — 2026-12-07

Mod sync, full cable refunds and steady cables on a jumping boat, all contributed by Vxlancity (PR #8). Still a beta for 2 players; feedback is very welcome.

- New: when the host has mods player 2 lacks, the Multiplayer menu asks first (which mods, how many MB, DLLs named), and on yes they are sent, installed with a backup and the game offers a restart (Vxlancity)
- Fixed: the player who removes a cable through the other player's copy gets the whole length back, not a stub (Vxlancity)
- Fixed: an item whose save id matched one of the host's removed items could not be thrown or moved (Vxlancity)
- Fixed: the cables on deck no longer fly about when the boat docks or jumps at a quest change (Vxlancity)

## 0.2.44 — 2026-12-07

A new Multiplayer options page, plus fixes for the cable socket on the other player and crooked builds. Still a beta for 2 players; feedback is very welcome.

- New: Multiplayer options in the Multiplayer menu and the Esc menu. The host picks the autosave interval (5 to 30 min) and player 2 follows it; more settings will come
- The save guard no longer resets the game's account save, so scanned items and other account progress made in multiplayer stay
- The cable socket on the other player sits on the chest again (it was above the head since the real character)
- Player 2's builds snapped to the grid on the boat stand straight for the host too
- More logging when a placed module is not sent to the other player

## 0.2.43 — 2026-12-07

LAN play without Steam, and a performance pass contributed by Vxlancity (PR #7). Still a beta for 2 players; feedback is very welcome.

- New: when Steam is not running, the mod keeps working over LAN: the menu offers LAN hosting, the LAN list and join by IP.
- Less work every tick: the log file stays open, the boat no longer logs every tick while driving, the level name and class lookups are read once (Vxlancity).
- Positions and pings are handled before the other message types (Vxlancity).
- Faster world transfer to player 2, and the game watcher no longer starts a process every 3 seconds (Vxlancity).
- Fixed: a message with an empty field in the middle lost every field after it (Vxlancity).
- Fixed: the mod's helper crashed at start on a broken save-guard file or a hand-copied install (Vxlancity).

## 0.2.42 — 2026-12-07

Fix for players losing their things when a world loads. Still a beta for 2 players; feedback is very welcome.

- Fixed: when the host's world loaded with an empty backpack (for example after dying), the mod did not put the things back, because it counted the build menu's items as the player's. Backpack, weapons and gear now come back from the mod's copy.

## 0.2.41 — 2026-12-07

Other UE4SS mods can now share their state between the two players through Caretakers Multiplayer. Still a beta for 2 players; feedback is very welcome.

- New: a small bridge for other mods (Scripts/mods.lua). A mod writes a line to a file and the other player's game gets it, with object ids translated to that game's ids. The first user is the RemoteSwitch mod (remote switch for junction boxes on the boat), still in testing.
- Nothing else changed in this version.

## 0.2.40 — 2026-12-06

Player 2 keeps what they wear when they rejoin: weapons, grenades, injectors, headlight and backpack are put back on, like for the host. Still a beta for 2 players; feedback is very welcome.

- When player 2 rejoined, the weapons, headlight and back unit they wore were laid on the ground behind the loading screen and were often lost. They are now worn again in the same holster and equipment slots, with their wear and attachments.

## 0.2.39 — 2026-12-06

The other player is now shown as a real player character, moved by the game's own animation: swings and the scanner show on the upper body while the legs keep walking. Still a beta for 2 players; feedback is very welcome.

- The other player is a second player character instead of a mesh puppet: walking, sprinting, crouching, falling, swimming, diving, ladders, crafting and death use the game's own animation
- Crowbar and fist swings and the scanner play on the upper body while the legs keep walking
- The new character is never saved, takes no damage and is rebuilt if it breaks
- It costs a little more CPU than the old puppet. If you lose FPS, put an empty file named `gammal_docka.txt` in `Mods\CoopSync\io` and restart the game to get the old puppet back, and tell us the difference
- Linux README: the in-game updater works under Proton

## 0.2.38 — 2026-12-06

The other player's sprint now keeps pace with the ground, the other player no longer runs on past the last position after a sharp turn, and the boat's speed is measured with the frame's time. Still a beta for 2 players; feedback is very welcome.

- The other player's sprint animation plays at a rate that follows their speed (the game's sprint speed is 690 cm/s), so the legs match the ground
- Past the newest position the other player slows down instead of running straight on, and a late position is eased in, so there is no small step back after a sharp turn
- The boat's speed and timestamps use the frame's time: logs no longer show false jolts for a boat gliding at speed

## 0.2.37 — 2026-12-06

The other player, carried crates and sharks now move smoothly even with uneven frame rate, and dead enemies lie in the same place for both. Still a beta for 2 players; feedback is very welcome.

- The other player no longer jerks or stops for a frame now and then when the frame rate is uneven
- A crate the other player carries glides smoothly
- Sharks and other enemies move smoothly for player 2
- A dead enemy lay where player 2's copy died, up to 20 m from the host's, and flickered between the two; it now lies in the same place for both

## 0.2.36 — 2026-12-06

Crates put down on a moored boat are now properly welded, and the boat moves smoothly for the player who follows even with uneven frame rate. Still a beta for 2 players; feedback is very welcome.

- Crates dropped on a moored boat were only attached, not welded into the boat; they are now welded as the game does it
- The boat no longer jerks slightly frame to frame for the player who follows when their frame rate is uneven
- Bug reports sent after a restart include the previous run's logs
- Only the 2 newest crash dumps are kept
- Nothing disappears for either player when the host loads another world while the other player holds a crate

## 0.2.35 — 2026-12-06

Quest steps now count for both players, the boat keeps its anchor down when a moored world loads, and the friend keeps their things after restarting or joining another way. Still a beta for 2 players; feedback is very welcome.

- Quest steps done by either player now count for both, so a quest finishes when the steps are done between you
- A boat saved moored with the anchor down keeps the anchor down when the world loads
- Moved and scrapped items sync again after the friend restarts the game and rejoins
- The friend keeps their inventory when joining another way (Steam or LAN)
- The bug report box takes typing even when the game steals keyboard focus
- The friend keeps a copy of the host's world, so you can swap who hosts and each keeps their own character and things
- Cable flow direction is rounded before it is sent between the games

## 0.2.34 — 2026-12-05

Fixes boats that stayed stuck with full throttle, and machine output on a boat the other player drives no longer hangs frozen at the outlet. Still a beta for 2 players; feedback is very welcome.

- Loose pieces frozen inside the boat that held it in place are found and freed automatically, also in existing saves.
- Recycler output on a boat the other player drives now appears only once it has landed, in the same spot for both players. Picked up by the other player first, it never shows.
- The bug report text box takes the keyboard focus back while the report page is open, and logs more for the next report.

## 0.2.33 — 2026-12-05

Fixes boats that would not drive because the engines ended up on for one player and off for the other, and quests now count for both players. Still a beta for 2 players; feedback is very welcome.

- Engines: one press of an engine switch now turns the engine on or off the same way for both players (it could end up off for one of them until both flipped it)
- Quests: a quest finished by one player is now finished for the other too, so it no longer starts over after the next load
- Quests are written to the log, so bug reports show what happened to them

## 0.2.32 — 2026-12-05

Doors, elevators, egg sacks and cables now match much better between the two players. Still a beta for 2 players; feedback is very welcome.

- Doors: a door dragged open by hand now follows smoothly for the other player, in both directions
- Elevators: rides stop at the same height for both players, and the Stop button no longer stays pressed for the other player
- Egg sacks that burst for the host now burst for the second player too
- Cables keep their shape for the other player without being unplugged, and a cable the other player holds follows their hand more smoothly
- Things the game unloads far away are no longer removed for the other player
- Bug reports: more details about the text box in the Esc menu

## 0.2.31 — 2026-12-02

Fixes the boat jerking and tipping over when something is dropped on the deck while driving, and bug reports from the game now tell us much more. Still a beta for 2 players; feedback is very welcome.

- Boat: items dropped on the deck while the boat is moving are fastened to it instead of being welded into the hull, which could make the boat jerk and tip over (thanks Zanek31 for the report and screenshot)
- Bug reports: the header now shows Steam or LAN, fps, ping between the players, window mode and whether a controller is plugged in
- Bug reports: both games write down the boat's tilt, speed, anchors and mooring, where each player is and what they did in the last 30 seconds when a report is sent

## 0.2.30 — 2026-12-02

Linux support (experimental) with a new AppImage launcher by WeslieDE, sharks no longer wait at the boat when a world loads, and vehicle damage is shared. Still a beta for 2 players; feedback is very welcome.

- Linux (Steam + Proton, experimental): new `Caretakers-Multiplayer-Setup-x.y.z.AppImage` launcher by WeslieDE that installs, updates and starts the mod
- The in-game update button now also works on Linux
- Bug reports now show whether they come from Windows or Linux
- Sharks no longer circle the boat every time a world is loaded
- Vehicle damage (gyrocopter and others) is the same for both players

## 0.2.29 — 2026-12-01

Fixes a crash when the other player took out a tool, and syncs machines, cable flow and night egg sacks. Still a beta for 2 players; feedback is very welcome.

- Fixed a crash ("Loading is stuck, flush will never finish") that could hit either player when the other one took out a tool such as the repair or dismantle tool.
- Turning machines on or off (fabricator, recycler, generator, pump, motor) now shows for both players.
- Fuel and power flowing through cables now shows for both players, not only for the one who loaded the machine.
- Night egg sacks in the water now rise to the surface for the guest too, instead of sinking out of sight.
- The other player now sits in the seat of the gyrocopter and other vehicles, instead of standing in the middle of it.
- The guest's inventory is now saved per world when the host saves to a new slot, and is no longer wiped while sitting in a vehicle.

## 0.2.28 — 2026-12-01

Boxes keep syncing after sea mines explode. Still a beta for 2 players; feedback is very welcome.

- Fixed: after a sea mine exploded, changes to boxes and containers stopped reaching the other player. The leftover of the exploded mine made the box sync stop on every check; it is now skipped.

## 0.2.27 — 2026-12-01

Version 0.2.27: The boat no longer goes into a rodeo when the net is lowered or raised. Still a beta for 2 players; feedback is very welcome.

- Fixed: the boat bucked back and forth for minutes after lowering or raising the net, even when playing alone. The mod's tilt limit kept levelling the boat while the net pulled the stern down; it now only applies for a few seconds after the mod itself has placed the boat, and the game's own buoyancy handles the rest.

## 0.2.26 — 2026-12-01

The other player now moves much more smoothly: their legs keep step with the ground, they change gait together with their body, and they no longer jump back now and then. Built lamps and dropped cables are also fixed. Still a beta for 2 players; feedback is very welcome.

- Smoother movement for the other player: the legs follow how they actually move on your screen, so the steps match the ground instead of sliding
- Running, crouching, swimming and climbing switch at the same moment as the body moves, not ahead of it; swings and the scanner play in step too
- The other player no longer jumps back when the connection hiccups; they slow down slightly instead
- Built lamps (and other built modules with an on/off button) now switch on and off for both players
- A cable end dropped on the ground no longer stays in the other player's hand
- Known: on/off buttons on machines are not synced yet

## 0.2.25 — 2026-11-30

Ladders are now shared between the players, plus fixes for the fabricator's small battery and for cables after loading another world. Still a beta for 2 players; feedback is very welcome.

- Extending a ladder extends it for the other player too
- The small battery made at the fabricator now shows up for the other player
- After Load world… in the Esc menu, cables the host had are no longer missing for the second player

## 0.2.24 — 2026-11-30

New save slots and autosaves, plus fixes for lost saves, growing lag for player 2 and a battery that never ran out. Still a beta for 2 players; feedback is very welcome.

- Esc > Save… now shows ten slots; a slot is only overwritten when you save into it yourself
- The mod's save every 10 minutes and the save when player 2 joins go to autosaves; the 5 newest are kept, whatever the world, under Load world… > Autosaves… and in the Host menu
- Every save is checked until the file is written and asked for again if it was not; the button shows Saving…, Saved or Save failed
- Loading a world right after start no longer says it does not exist when coopnet started late
- Player 2 no longer drifts more and more out of step at low frame rates (the mod now uses wall-clock time)
- A battery that player 2 charges from with a cable now drains for both players

## 0.2.23 — 2026-11-30

Fixes for anchors on a boat the other player is driving. Still a beta for 2 players; feedback is very welcome.

- Anchors no longer fall through the world when the player who is not driving drops or lifts them; they now stay under their spool
- The player who is not driving no longer lifts an anchor module many times a second while it winches up (new in 0.2.22)

## 0.2.22 — 2026-11-30

Fixes for items made by the other player turning into scrap, mooring lines, anchors and charging cables. Still a beta for 2 players; feedback is very welcome.

- Everything the other player made at a machine (parts, materials, backpack battery) is now picked up with E instead of turning into scrap; 0.2.20 only caught some of it. Rubbish and loot can still be scrapped as before
- Mooring lines reel in by themselves when let go, as in singleplayer, instead of standing straight up in their socket (also fixes lines already in saved worlds)
- An anchor dropped or lifted at the anchor module itself now follows for the other player too; a boat could stay stuck after mooring because of one only the host knew about
- A charging cable moved from one player to the other no longer disappears for the one watching
- A cable from a battery into the other player now shows the charging flow on both screens
- The updater and bug reports also use certifi's root certificates, for computers where GitHub gave CERTIFICATE_VERIFY_FAILED
- The log notes which hooks fire most, once a minute, to track down what costs performance

## 0.2.21 — 2026-11-30

Hotfix: the second player was thrown around the area when the other player carried a box on their back. Still a beta for 2 players; feedback is very welcome.

- A box stowed on the back (V) no longer gets fastened to the other player's own character, which threw them 100+ m and under the sea ("random teleporting")

## 0.2.20 — 2026-11-29

Fixes for crafting with two players, crafted items turning into scrap, the recycler display and the anchors while moored. Still a beta for 2 players; feedback is very welcome.

- Crafting no longer uses up the other player's backpack: when one player crafted, the materials came out of the friend's backpack, so the second player had nothing left to craft or build with
- Items made by the other player (backpack battery, parts, materials) are picked up with E instead of turning into scrap
- The recycler shows the same on both screens instead of jumping between two values
- Anchors no longer go up and down on their own while the boat is moored, and the second player's anchors only follow a settled state

## 0.2.19 — 2026-11-29

Fix for cables going through walls and the world for the other player, and more useful bug reports. Still a beta for 2 players; feedback is very welcome.

- Cables keep their shape for the other player instead of being rebuilt as a straight line through walls every minute or so
- A cable's flow direction (F) is no longer turned round for the other player when its shape arrives
- Bug reports keep the start of a long session, not only the last part, and include the game build and UE4SS version
- When the boat starts jolting, the log notes what is fastened to the hull and the cables around it, to track down the boat spasms
- Less noise in the logs, so a report reaches further back

## 0.2.18 — 2026-11-27

Hotfix: the players could not see each other, or saw each other with heavy lag, after the host went to the title screen and hosted again. Still a beta for 2 players; feedback is very welcome.

- After the host changes world (Esc, title screen, host again) both players see each other right away, without lag

## 0.2.17 — 2026-11-27

Fixes the boat stopping when the recycler runs while the other player drives, and the lag spike every couple of minutes. Still a beta for 2 players; feedback is very welcome.

- Recycler output on a moving boat no longer stops the boat or throws it around
- Lag spike every ~2 minutes: the mod now saves every 10 minutes, and both players save at the same moment
- Modules placed straight from the inventory (e.g. the big fuel reserve) are seen by both players
- A cable moved from one player to the other connects and charges correctly
- Charging between players is as fast as in singleplayer
- Fuel backpacks keep their fill level when handed to the other player
- Items put on a quay above the boat stay on the quay
- A held cable is dropped when you die
- Menu buttons work on the first click
- Enemies on land and big flying creatures go after the player who hits them; wrecks are seen by both
- Full disk: a clear message instead of a crash, and the session does not start
- Cables on land look the same for both players

## 0.2.16 — 2026-11-24

Less stutter for the host and a fix for the boat spinning after the other player builds on it. Still a beta for 2 players; feedback is very welcome.

- The host no longer gets a small hitch every second: the cable and power sync now spreads its work over several frames (bench: 62 hitches a minute down to 6).
- Modules the other player builds on the boat (lights, sockets, extenders) are now fixed into the hull like your own. Before, they could push the boat until it spun around or was thrown about, most of all while the second player was driving.

## 0.2.15 — 2026-11-24

Bug reports from inside the game, a smoother game for both players and a round of sync fixes. Still a beta for 2 players; feedback is very welcome.

- Report a multiplayer bug straight from the Esc menu, also after a crash.
- Less stutter: the mod does much less work per frame, especially in new areas, among swarms and while building.
- Fuel and power lines: the flow direction set with F is the same for both players.
- Boxes can be moved with F and hung on walls by both players.
- The boat's phone rings once for both; whoever answers takes the call.
- Weapons picked up with a short E stay weapons, ammo included.
- Power between the players charges smoothly.

## 0.2.14 — 2026-11-22

Hotfix for mooring and the other player's movement. Still a beta for 2 players; feedback is very welcome.

- Letting go of the mooring lines one player each no longer throws the boat about.
- Handing the boat over between players while moored is smooth: no more shaking.
- The boat takes no damage while a line is in and for 30 s after the last one is out.
- Boat health is now the same for both players.
- Lines put farther along the quay draw the boat along it, as in singleplayer; with two lines it locks once it lies still.
- The boat swings in flat against the quay instead of lying at an angle.
- Letting go of the last line: the boat drifts off slowly instead of jumping.
- A line stretched past its length (the boat's own, back at the old bollard) is let go instead of yanking the boat.
- Pulling in is smoother and lighter on the game.
- The other player's movement is smoother over Steam: late network packets no longer make them jump.

## 0.2.13 — 2026-11-21

Hotfix for 0.2.12: flying creatures were copied between the games and multiplied, and the second player lagged badly when arriving in a new area.

- Fixed: flying creatures (and other creatures near a player) were treated as dropped modules and multiplied between the games
- Fixed: the second player lagged heavily when many items arrived at once, for example when reaching a new area

## 0.2.12 — 2026-11-21

A big round of fixes for the boat, menus and the second player, tested together over a full evening. The boat now behaves for both players when mooring, releasing and changing driver, and the world menus work like singleplayer.

- Boat: releasing the mooring lines no longer makes the boat jump around, and the anchor button works right after releasing
- Boat: no more spinning and game freeze when the other player takes the wheel after the lines were released
- Boat: only one player can be at the wheel at a time
- Boat: no longer loses health at the quay when the other player takes over
- Boat: no more wobbling when the second player drives, and tilt forward/back is shown for both
- Boat: the driver is now seen standing at the wheel by the other player
- Boat: driving with a mooring line still in keeps the boat at the quay, like singleplayer
- Cables and mooring no longer come loose when the second player dies and respawns
- Swarm creatures no longer die from a single hit by the second player; kills by the second player count for both
- Egg sacks hit by the second player now hatch creatures for both
- Portable modules (like the petrol tank) dropped from the backpack now show up for the other player, and their fill level follows when carried and dropped
- Menus: Load world in the pause menu lists slots 1-10 and the other player follows; starting a new world no longer kicks the host out; empty slots on the Host page say "New world"
- Joining: a waiting screen with progress and a Cancel button instead of PRESS ANY KEY, and the second player gets in faster
- Less lag: menus no longer search the whole world every frame
- Fixed a crash in the helper when two copies started at the same time

## 0.2.10 — 2026-11-21

Bug fix: the boat no longer gets stuck after it has been moored.

- After mooring, the raised anchors stayed frozen in the water and held the boat, so it barely moved however hard the engines ran. Raised anchors now hang free under their spools again whenever the boat is not moored.
- When the second player drove the boat, the first player's game took every cable on the boat for a backpack cable and pulled them out and rebuilt them. Cables on the boat now stay as they are.

## 0.2.9 — 2026-11-20

Picking up, dropping and carrying for the second player: pickups are instant again, drops land on the deck, and crates can be carried on the back.

- Picking things up as the second player is instant again (it took about 3 seconds)
- Things the second player drops on the boat land on the deck instead of hanging in the air
- Crates put on the back (V) stay there, and the other player sees them on your back
- Fuel lines plugged into the backpack tank show for both players
- Scopes, badges and everything else fastened to a player show on the other player
- Portable modules built from a blueprint (petrol generator) now show for both, and are no longer queued twice
- Flamethrower: smoke and pilot flame are sent to the other player (the flame jet itself still to come)
- Photo drone: the other player should now see the drone while the body stays put (untested)

## 0.2.8 — 2026-11-19

Mooring, the recycler and saves: the boat is pulled in to the quay like in singleplayer, the recycler's output lands properly for both players, and multiplayer and singleplayer saves are now kept fully apart.

- Mooring: the lines pull the boat in to the quay and turn it straight; it slides along the quay and stops before the hull touches it
- A moored boat no longer takes damage, shakes for the other player or is thrown off when let go
- Anchors stay up while the boat is moored, for 30 s after, and when it gets throttle
- The boat keeps its speed when the other player takes the helm
- Recycler output no longer hangs in the air or bounces around for the other player
- Things that come to rest in mid-air are no longer stuck there
- A box built by one player now sits on the boat for the other player too
- Items with the same save id in both games no longer move or remove each other
- Multiplayer worlds are kept outside the game's save folder between sessions, so Continue in singleplayer never loads a multiplayer world
- The save terminal and save list can't touch singleplayer saves during multiplayer
- Looking at the other player's head to share power works again

## 0.2.6 — 2026-11-18

The mod can now update itself: when a new version is out, an update button shows up in the main menu. Run this installer once by hand; after that, updates come from inside the game.

- New: "Update multiplayer to x.y.z" button under Multiplayer in the main menu when a newer release is on GitHub
- The update is downloaded and checked against GitHub's checksum, then the game closes, the installer runs silently (Windows asks for permission once) and the game starts again through Steam
- Only the installer and the manual zip check for updates; the Nexus download does not

## 0.2.5 — 2026-11-18

First full release: the boat now holds still for both players, and the other player looks and acts much more like a real player. Feedback is very welcome.

- Things on the boat no longer shake or bounce, and the whole boat no longer trembles for the player who isn't driving
- The recycler on the boat no longer throws the boat around or tears loose
- Anchors follow the boat for both players; the boat no longer lurches when the other player takes the helm
- Moving a mooring line along the quay pulls the boat there
- Mooring lines work for both players: no stiff lines, no shaking, no boat racing off
- The boat no longer shook or flew off at full throttle
- The steering wheel no longer turns sideways for the other player
- Boat paint shows the same for both players
- The other player's backpack, paint colour, weapons and tools show in the right colours
- The electric pistol in the other player's hand: aiming pose, power cable and lightning
- The other player no longer floats above the ground
- Flying the photo drone no longer turns the other player into the drone
- A dot with the other player's name, up to 300 m
- The shark no longer hunts players who leave it alone
- No more endless night swarm creatures from the sea
- New: join a host by IP address or name (also over Tailscale/VPN)

## 0.2.0 — 2026-11-18

Beta update: the other player now moves like a real player, and a moored boat lies still at the quay. Still a beta for 2 players; feedback is very welcome.

- The other player is animated: walking and running in every direction, sprinting, crouching, jumping and falling, swimming, diving, climbing ladders and building with their hands
- The power socket on the other player's chest stays on the body instead of trailing behind
- A moored boat no longer rides the waves; it lies still at the quay for both players, also while the grinder runs
- The boat can no longer tip over and sink when the other player takes it over or casts off
- The boat no longer drifts away for the guest while it is moored
- coopnet is no longer a single packed exe, which some virus scanners flagged by mistake
- New manual install: a zip you extract into the game folder, for those who would rather not run an installer
- Menu buttons react more reliably, also when the game runs in a split screen

## 0.1.1 — 2026-11-17

Beta fix: the installer now finds The Last Caretaker in any Steam library folder. Still a beta for 2 players; feedback is very welcome.

- The installer looks through all your Steam library folders and picks the one that has the game, instead of trusting an old registry entry that could point to the wrong drive
- If it still guesses wrong you can pick the folder yourself; it checks that the game is there

## 0.1.0 — 2026-11-17

First public beta of CaretakerZ, an unofficial co-op mod for The Last Caretaker. This build is for beta testing with 2 players only. Expect bugs. Everyone is more than welcome to try it and send feedback: crashes, desyncs, anything that feels off.

- Multiplayer menu in the main menu: host a new world online (Steam) or on LAN, load your multiplayer worlds, invite to clipboard
- Player name at the top of the multiplayer menu, shown to the other player
- Friend list: add a friend by Steam id or invite code, both accept, then you see each other's status (in the menu, hosting) even when set to invisible in Steam, and can join from the list
- LAN: servers on your network show up in the multiplayer menu
- If the host quits or loses connection, the guest gets a dialog: wait for the host (rejoins when it is back) or quit
- Multiplayer worlds are saved separately from your singleplayer saves; singleplayer saves and autosaves are protected during a session
- Synced: players, the boat, doors, power and cables, building, items, inventories, weather, ocean loot, sharks and swarm creatures, machines, repairs
- Known issues: the moored boat can move more than in singleplayer; join from the main menu, not from inside a running world; item charge and wear are not synced; only 2 players
- Back up your saves before testing (%LOCALAPPDATA%\Voyage\Saved\SaveGames)
