# Changelog

## 0.1.4

- Fixed: part of a stack could stay in a bot's pocket for good. The game gives bots cleanup tasks for only about 100 items at once, so with a lot of loose cargo some items of a stack have none. A bot that picked such an item up along with the rest now drops it after 6 seconds, and it is tidied again later. A loose item of a kind the bot carries that no cabinet has room for is dropped too; the game leaves it alone until the order is given again or resumes after an interruption.
- Fixed: when combat or danger interrupted the order, and the bot then took one of the items it was tidying for itself (a weapon, a diving mask), the mod could drop it a few seconds later.
- Such an item no longer splits the rest of its stack out of the batch.
- The game code this relies on was compared between 1.15.38.1 and 1.15.41.0: nothing that matters here changed. Checked offline, not yet run in game.

## 0.1.3

- Fixed: a bot could put its own ammunition (shotgun shells, revolver rounds, rifle bullets and the like) into the cabinet along with a loose round it tidied, because both share a pocket slot and the game stores the whole slot. The same could happen with any small item of a kind the bot carried, such as bandages or handcuffs. Now a bot on the **Clean up items** order puts away only the loose items it picked up, one at a time, and its own stay in its pocket. Found by reading the code; checked offline, not yet run in game.
- Advanced AI's Auto also waits while a bot puts away such a stack item by item.
- Which items are gathered into a batch has not changed.

## 0.1.2

- Works with Advanced AI (KAIO) bots on Auto: Auto no longer ends a clean-up just because the floor is clear while a bot still carries a batch, which made the bot drop everything it had gathered. More urgent work (a leak, a fire, a repair) can still end it, and the bot then drops the batch. Checked offline against how Advanced AI 3.7.0 behaves; not yet run in game.
- If a version of Advanced AI lacks the function this relies on, the mod works as before and says so in one console line. `propercleanup` shows the result as `patch AdvancedAI`, once a bot has gone for its first item.
- Without Advanced AI nothing changes.

## 0.1.1

- New console command `propercleanup perf on` / `perf off` / `perf`: times the mod's own work (each patch callback, the per-frame hook, and the costlier steps inside them) and reports calls, total and longest time, and the mod's time per frame. It is off by default; while off it adds only a couple of function calls per callback. Use it when the game hitches to see whether this mod is involved.
- No change to how bots behave.
- Measured in one 43-minute round (one developer, Advanced AI enabled, few loose items): about 2.3 seconds of mod time in total, worst frame 19.7 ms, none at 50 ms or more. A sub with very many loose items has not been measured.

## 0.1.0

First release of Proper Cleanup, for Barotrauma 1.15.34.1. Needs Lua For Barotrauma (LuaCs).

- Bots on the **Clean up items** order gather a batch of loose items into their pockets (up to 8 kinds of item, or until they see no more to gather for 2 seconds), then put them away grouped by cabinet, nearest cabinet first.
- Items too big for a pocket (crates, diving suits) are carried in the hands between batches, as in vanilla.
- Bots tidying on their own, and every other order, behave as in vanilla.
- The mod never puts the bot's own items away together with a batch item: it checks before the pick-up (a loose item of a kind the bot carries of its own is left to vanilla) and at the put-away it moves each batch item on its own, never a whole pocket stack. Items the game stores without the mod's batching are handled as in vanilla.
- At round end a bot inside any submarine that is not an outpost (a wreck or beacon station too) drops the gathered items it still carries, so they are tidied later.
- Console commands: `propercleanup` (status), `propercleanup on` / `off`, `propercleanup debug on` / `off`. `off` drops gathered items whose cleanup task is gone and leaves the rest to vanilla; `on` or `off` again changes nothing.
- Run in game so far (sub editor, on an earlier build of 0.1.0): the mod loads, the order check passes, and a bot gathered six items into its pockets and stored them along its route. The other checks in TESTING.md have not been run yet.
