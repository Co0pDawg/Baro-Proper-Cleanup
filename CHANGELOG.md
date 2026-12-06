# Changelog

## 0.1.0: Unreleased

First release of Proper Cleanup, for Barotrauma 1.15.34.1. Needs Lua For Barotrauma (LuaCs).

- Bots on the **Clean up items** order gather a batch of loose items into their pockets (up to 8 kinds of item, or until they see no more to gather for 2 seconds), then put them away grouped by cabinet, nearest cabinet first.
- Items too big for a pocket (crates, diving suits) are carried in the hands between batches, as in vanilla.
- Bots tidying on their own, and every other order, behave as in vanilla.
- Console commands: `propercleanup` (status), `propercleanup on` / `off`, `propercleanup debug on` / `off`.
- New. Not yet confirmed in game.
