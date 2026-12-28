# Proper Cleanup

Makes bots tidy up like a person would. In vanilla, a bot on the **Clean up items** order picks up one item, walks it to a cabinet, walks back for the next one, and so on. With Proper Cleanup the bot gathers a batch of loose items into its pockets first, then puts them away grouped by cabinet, nearest cabinet first.

<!-- screenshot: docs/images/proper-cleanup.png (in-game, added later) -->

## Get it

[Proper Cleanup on the Steam Workshop](https://steamcommunity.com/sharedfiles/filedetails/?id=3852990252). To install it from this repo instead, copy the `ProperCleanup` folder into `<Barotrauma install>\LocalMods\ProperCleanup`.

Requirements:

- Barotrauma **1.15.34.1**.
- **Lua For Barotrauma (LuaCs)**, Workshop id 2559634234, installed and enabled. Lua only; "Enable CSharp" can stay off.

## What it does

Proper Cleanup adds no items, recipes, orders or menus. Enable it with Lua For Barotrauma, then give a bot the vanilla **Clean up items** order from the command wheel, as you always have. The rest is automatic. The mod changes nothing until you give a bot that order: bots tidying on their own behave exactly as in vanilla.

- **Gather.** The bot walks to the nearest loose item as usual and picks it up into a pocket (tools and wires too, not into its hands), then goes on to the next loose item nearby.
- **Store.** The bot stops gathering when it carries 8 different kinds of item, or when it hasn't seen another item to gather for 2 seconds. It then plans one route: the items grouped by the cabinet each belongs in, the nearest cabinet first, then the cabinet nearest to that one, and so on. Once everything it carries is put away, it starts gathering again.
- **Crates and suits.** Items too big for a pocket are left to the game and carried in the hands one at a time, as in vanilla.
- **The bot's own supplies stay with it.** Only items the bot picked up loose for this order become part of a batch. When it puts a loose item away, only that item goes into the cabinet: its own items of the same kind (shotgun shells, say) stay in its pocket, even when they share a slot.
- **If the order is cancelled,** or a fire or flooding pulls the bot away, the game makes it drop what it was carrying, as in vanilla. At the end of a round a bot inside a submarine that is not an outpost drops any gathered item it still carries, so the items are tidied later. An item it picked up that has no cleanup task (the game makes them for about 100 items at once) is dropped after 6 seconds and tidied again later.

Console commands (F3): `propercleanup` shows whether batching is on and what each bot is doing; `propercleanup off` and `propercleanup on` switch batching off or on for this session (it starts on), for example to compare with vanilla. The details of how it works, all the console commands, and a comparison with vanilla are in [docs/how-it-works.md](docs/how-it-works.md).

## Testing status

- The Lua logic has offline tests run under MoonSharp, the Lua engine LuaCs uses.
- In game, on an earlier build of 0.1.0 in the sub editor: the mod loads, the order check passes, and a bot gathered six items into its pockets and stored them along its route. The other checks in [TESTING.md](TESTING.md) have not been run yet.
- Multiplayer has not been tested.

## Known issues

- **Pocket space decides the batch.** A bot with few free pocket slots gathers few items. Move spare gear out of its inventory for bigger batches.
- **Full pockets take 2 seconds to notice.** When the pockets fill up, the bot waits up to 2 seconds before it starts putting the batch away.
- **Crates wait.** A crate or suit is put away only between batches, after the small items around it.
- **Routes are planned once.** An item picked up while the bot is storing goes to the end of the route, even if its cabinet is on the way.
- **Own supplies are tidied one at a time.** A loose item of a kind the bot already carries of its own is not gathered into a batch; it is fetched between batches, as in vanilla. Stacks are put away one item after the other at the cabinet, not as a whole stack, so a big stack takes a little longer there.
- **A planned cabinet can become unreachable.** The game takes the cabinet the route planned whenever the bot has access to it; only the game's own search checks that a path still leads there. If the way was cut off (a flooded or blocked room), the bot may make a wasted trip or drop the item, where vanilla would have picked another cabinet.
- **Round end and saving: not yet known.** Whether the round-end drop happens before a campaign saves the bots' inventories is not known yet ([TESTING.md](TESTING.md) check 21). If it comes too late, a batch carried at the end of a round stays in the bot's pockets.
- **Only the Clean up items order.** Bots tidying on their own, and other orders, are untouched.
- No new order, items, settings file or menu: on and off are console commands for the session.

## Multiplayer

- Bot AI runs on the server (or the host's game in single player), so the mod runs there. Clients should not need it; on a joined client that has it, it only prints that it runs on the server. This is not yet verified in game.
- `propercleanup` works in the server console.

## For developers

The code layout, the test and lint commands and the standards are in [docs/development.md](docs/development.md). Run the tests with `lua tests/run_tests.lua` (or `pwsh -NoProfile -File tools/run_moonsharp.ps1` for MoonSharp) and lint with `luacheck ProperCleanup/Lua tests/run_tests.lua`.

## License

MIT, see [LICENSE](LICENSE).

<sub>🤖 Generated with [Claude Code](https://claude.com/claude-code), built with [Orc-istration](https://github.com/Co0pDawg/Orc-istration) 🧌 in [Orca ADE](https://github.com/stablyai/orca) 🐋</sub>
