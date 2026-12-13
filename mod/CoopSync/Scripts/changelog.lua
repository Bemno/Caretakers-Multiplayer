return [[
0.2.56 — 2026-12-12

A fix for the boat being launched into the air when something landed askew on its deck. Still a beta for 2 players; feedback is very welcome.

- The host's own props that the game chose not to weld (lying askew on the deck) are no longer welded into the boat by the mod; this launched an anchored boat onto the pier. Thanks to fubsi for the detailed report and analysis (GitHub #14)
- Props from the other player now ignore the hull before they are welded into it (GitHub #14)
- A free-standing crate on the ground that player 1 moves with F is now in the new place for player 2 too
]]
