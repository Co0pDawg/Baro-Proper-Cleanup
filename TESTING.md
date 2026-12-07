# In-game test script

Agents can't launch the game, so a person runs these checks. Mark each line **pass** or **fail** from your own run. None of them has been run on v0.1.0 yet.

## Setup

1. Install the mod: copy (or link) the `ProperCleanup` folder into `<Barotrauma install>\LocalMods\ProperCleanup`. In **Settings → Mods**, enable **Lua For Barotrauma** and **Proper Cleanup**. Leave other bot AI mods off.
2. Use a test save or the sub editor's test mode, with at least two bots. Give the bot you watch at least 5 empty pocket slots (move its spare gear to a cabinet) unless a check says otherwise.
3. Open the console with **F3**. Useful commands: `propercleanup` (status), `propercleanup off` / `on`, `propercleanup debug on` (prints pick-ups, phase changes with the reason, and routes), `cl_reloadlua` (reloads the Lua after a change). To spawn items: `enablecheats`, then `spawnitem <identifier> cursor`.
4. Have a stopwatch ready for check 2.

## Checks

| # | Area | Do | Expect |
|---|---|---|---|
| 0 | Load | Start the round and read the console. Type `propercleanup`. | The line `[ProperCleanup] loaded (v0.1.0). Type propercleanup in the console.` No red lines mentioning ProperCleanup. The status shows `patch GetPriority: on`, `patch MoveItemAct: on` and `batching on`. |
| 1 | Order gate | Give a bot **Clean up items** with some items on the floor, wait 10 s, type `propercleanup`. | `applied` and `move_act` in the counts rise above 0. If `priority` rises but `applied` stays 0, the order check fails in game: note it, the mod does nothing. |
| 2 | A/B timing | Drop 10 mixed items in one room (wrench, screwdriver, ammo, ore, a bandage, morphine, and so on). `propercleanup off`, order one bot to **Clean up items**, and time it until the floor is clear; count its trips to cabinets. Drop the same 10 again, `propercleanup on`, and repeat. | With `off`: vanilla, one item per trip. With `on`: fewer trips (several items each) and a shorter time. Write down both times and trip counts. |
| 3 | Pockets | During check 2 with `propercleanup debug on`, read the `picked up` lines. | Each says `(in a pocket)`, the wrench and screwdriver included. |
| 4 | Two free pockets | Leave the bot exactly 2 empty pocket slots, drop 5 small items, give the order. | It picks up 2, then within about 2 s the console (debug on) says `storing 2 item(s), nothing left to gather`; it puts them away and comes back for the rest. It never carries a small item in its hands, and never picks an item up and drops another in a loop. |
| 5 | Two rooms | Drop 3 items in one room and 3 in a room further down the sub. Give the order. | It gathers the 3 in its own room and puts them away before walking to the other room (it does not walk over mid-batch). |
| 6 | Large room | Find a large room the game splits into several hulls (cargo bays often are; the sub editor shows the hull outlines). Spread 5 items across it. | One batch picks up all 5 (within about 600 units sideways), rather than ending at the hull border. |
| 7 | Route | Drop items that belong in two or three different cabinets (tools, medical, ammo), at least 4 in total. Debug on. | The `route:` line groups items by cabinet, nearest cabinet first, and the bot visits the cabinets in that order without going back to one it already visited. |
| 8 | Crate | Drop a crate among 4 small items. Give the order. | The bot gathers the small items in one batch, ignoring the crate, and never carries the crate together with pocket items. Once it has put the batch away and carries nothing, it carries the crate in its hands to its place, as in vanilla. The room is clear at the end. |
| 9 | Order dismissed | While the bot carries 2 or more gathered items, dismiss the order. | It drops the items (vanilla does this). Within about 6 s, any gathered item still in its pockets is dropped too, with a `dropped ... its cleanup task was gone` line. Its own gear stays in its inventory. |
| 10 | Fire or flood | Repeat check 9, but start a fire or a leak in the room instead of dismissing. | The bot leaves to deal with it or flee and drops what it gathered; nothing gathered stays in its pockets for good. Give the order again afterwards: it tidies the dropped items. |
| 11 | Two bots | Order two bots to **Clean up items** in a room with 10 items. Type `propercleanup` mid-way. | Each bot gathers and stores its own batches; the status lists both with their own phase and count. They do not fight over one item or freeze. |
| 12 | Idle bots | Dismiss every order and leave a few items on the floor. Watch bots that tidy on their own for a minute. | Vanilla: one item per trip, no `picked up` lines with debug on, `applied` in the counts does not rise. |
| 13 | Outpost | At an outpost, give a bot the order in an outpost room with loose items. | It batches as on your sub, or leaves the items as vanilla does (vanilla limits tidying in outposts). No errors in the console. |
| 14 | Off and on | During a batch, `propercleanup off`. Then `propercleanup on`. | Off: the bot goes back to vanilla at once (puts away what it holds, one item per trip); the status says `no bot is batching`. On: batching resumes. |
| 15 | Round end and reload | End the round with a bot mid-batch; start the next one. Also run `cl_reloadlua` mid-batch. | No errors; batching works in the new round and after the reload (items the bot already held when the Lua reloaded are put away one at a time, as in vanilla). |
| 15a | Pause | With more loose items still on the floor nearby and a bot carrying 2 or more gathered items, open F3 for 10 seconds, then close it. Repeat with the pause menu (ESC). | Nothing is dropped and no `dropped ...` line appears. After closing, the bot carries on gathering (it does not start putting away at once). |
| 15b | Player control | While a bot carries 2 or more gathered items, take control of it for 10 seconds, then release it. | Nothing drops out of its inventory. After you release it, `propercleanup` lists it again only once it is back on the order; the items it held are put away as in vanilla. |
| 15c | Stun | While a bot carries 2 or more gathered items, stun or knock it out for more than 6 seconds (e.g. a stun baton). | Nothing drops while it is down; once it gets up it carries on with its batch. |
| 15d | Stacks | Drop a stack of 10 rifle rounds (or similar) and 3 other items. Give the order. Debug on. | One batch takes all of them: the stack does not end the batch (the batch limit counts kinds of item, not single items). |
| 16 | Log noise | Play five minutes with debug off and one bot on the order. | Only the load line, and `dropped ...` lines if check 9 or 10 happened. No line repeats every second; no `[LUA ERROR]` lines. |
| 17 | Multiplayer | Host a server with LuaCs and Proper Cleanup. A second player joins who has LuaCs but not Proper Cleanup. Repeat check 2 (`on` only). | The player can join. The host's bots batch for both players. If the join is refused because the client lacks the mod, note it: then clients need the mod too. |

Report the results in the PR, or to the orchestrator, as `# pass/fail note`.
