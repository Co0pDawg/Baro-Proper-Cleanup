# Proper Cleanup: how it works

The full description of how a bot batches its cleanup, the console commands, and a comparison with vanilla. The README has the short version.

## How it works

**Using it.** Proper Cleanup adds no items, recipes, orders or menus. Enable it with Lua For Barotrauma, then give a bot the vanilla **Clean up items** order from the command wheel, as you always have. The rest is automatic. The only controls are the console commands listed further down.

The mod changes nothing until you give a bot the **Clean up items** order. Bots tidying on their own (no order) behave exactly as in vanilla.

1. **Gather.** The bot walks to the nearest loose item as usual and picks it up into a pocket (tools and wires too, not into its hands). Instead of putting it away, it goes on to the next loose item nearby: in the same room, or within about 600 units sideways and 150 units up or down, so a large room the game splits into several parts still counts as one.
2. **Store.** The bot stops gathering when it carries 8 different kinds of item (a stack of identical items counts once), or when it hasn't seen another item to gather for 2 seconds (an item that doesn't fit a free pocket doesn't count, so full pockets end the batch that way). It then plans one route: the items grouped by the cabinet each belongs in, the nearest cabinet first, then the cabinet nearest to that one, and so on, measured where everything is at that moment. Items whose cabinet isn't known yet come last. Each item then goes to the cabinet the route chose for it, as long as the bot has access to it and the item fits there.
3. When everything it carries is put away, it starts gathering again.

Items too big for a pocket (crates, diving suits) are left to the game: while the bot carries a batch it leaves them alone, and once its pockets hold nothing from a batch it carries them in its hands, one at a time, as in vanilla.

Only items the bot picked up loose for this order become part of a batch. Its own gear is left alone. Anything it carried before you gave the order or switched batching on that has a cleanup task is put away as in vanilla, but only that item, not its whole pocket stack. Items the game asks it to store for other reasons (such as a spent fuel rod) are handled as in vanilla.

**The bot's own supplies stay with it.** In a pocket, a gathered item stacks onto the bot's own items of its kind, and the game puts a whole pocket stack away at once. The mod keeps the bot's own items out of the cabinet in two ways. Before the pick-up, a loose item of a kind the bot already carries of its own (a bandage, say, when it has bandages in a pocket) is not gathered: while the bot carries a batch it leaves such an item alone, and between batches it fetches it as in vanilla. At the put-away, the mod has the game move each item on its own, batched or not, never the whole pocket stack, so the bot's own items in that slot stay in its pocket. This matters for every small item, because the game puts whatever a bot picks up into a pocket slot first, on top of the bot's own of that kind, even if the bot then holds it in its hands. Two loose items of one kind the bot doesn't carry yet are gathered and stacked as usual, then put away one after the other. Without the **Clean up items** order, or with batching switched off, the game stores the whole pocket stack as in vanilla.

If the order is cancelled, or a fire or flooding pulls the bot away, the game makes it drop what it was carrying, as in vanilla; it picks the items up again later. If an item it gathered stays in its pockets with no cleanup task for it for 6 seconds of game time, the mod drops it on the floor so it is tidied normally later (the console says so). That can also happen to part of a stack when there are more than about 100 loose items, because the game makes tasks for only that many at once. The mod's timers stop while the game is paused (console, pause menu) and while a bot is unconscious or stunned (not while it is only knocked over: its AI still runs then). If you take control of a bot, the mod forgets its batch and leaves the items in its inventory.

**Round end.** When a round ends, a bot inside any submarine that is not an outpost (your own, but also a wreck or a beacon station) drops every gathered item it still carries, so the items are tidied later instead of staying in its pockets: no cleanup task for them exists in the next round. In an outpost or outside a submarine it keeps them.

**With Advanced AI (KAIO).** That mod's Auto gives bots the **Clean up items** order and takes it back once nothing lies on the floor, which would make a bot drop the batch it still carries. While Advanced AI runs, this mod adds its own batches to that mod's check for a batch in progress (its `BatchActive` function, wrapped in memory; no file is changed), so Auto no longer ends the clean-up just because the floor is clear. More urgent work (a leak, a fire, a repair) can still end it; the bot then drops the batch, as when any order is cancelled. If a version of Advanced AI lacks that function, nothing is wrapped, batching works as before, and the console says so in one line. `propercleanup` shows the result as `patch AdvancedAI`, once a bot has gone for its first item.

Console commands (F3):

- `propercleanup` shows the version, whether batching is on, the patch status, counters, and each batching bot's phase and how many items it carries.
- `propercleanup off` / `propercleanup on` switches batching off or on for this session (it starts on), for example to time vanilla against the mod. `off` drops any gathered item whose cleanup task is already gone (the console says so) and leaves the rest to vanilla, which puts them away one at a time. Items already on a route may still go to the cabinet the route chose for them, because the game keeps that choice on its task. `on` starts fresh. Typing `on` when batching is already on (or `off` when it is off) changes nothing and says so.
- `propercleanup debug on` / `propercleanup debug off` prints each pick-up, each switch between gathering and storing with its reason, and each route. Without it the mod only prints its load line, errors (once each), items it dropped and, if it applies, the Advanced AI line above.
- `propercleanup perf on` / `propercleanup perf off` starts or stops timing of the mod's own work, and `propercleanup perf` prints it: for each step its calls, total and longest time, and the mod's time per frame (worst frame, and how many frames reached 16, 50 or 100 ms). Timing is off by default; while off it adds only a couple of function calls per callback. If the game hitches, switch it on, play a few minutes and read the `frames:` line: if it stays in single-digit milliseconds, the hitch is not this mod.

## Changes compared with vanilla

The mod changes how a bot on the **Clean up items** order carries and stores items. It changes no item, recipe, price or stat, and it adds nothing to the game's content.

| What | Vanilla | Proper Cleanup | Why |
|---|---|---|---|
| Items per trip | One. The bot fetches an item, stores it, then fetches the next. | A batch: the bot gathers loose items into its pockets first, then stores them. | Fewer walks between the pile and the cabinets. |
| Where a picked-up tool goes | Into the bot's hands, for any item that can be held, such as a tool. | Into a pocket slot, if one is free. | Hands hold one or two items; pockets hold a batch. |
| Which item is next | The nearest one scores highest: highest in the bot's own room, falling to zero at 5,000 units away (height counts five times). | The same while the bot carries nothing. While it carries a batch, only items in its room, or within 600 units sideways and 150 up or down, are gathered; the rest wait. | Keeps the bot from wandering off with full pockets. |
| When the bot stores what it carries | At once, after each pick-up. | When it carries 8 kinds of item, or 2 seconds after it last saw something worth gathering (full pockets end a batch this way). | Ends a batch when the pile is done or the pockets are full. |
| Order of cabinets | No plan: each item goes to its cabinet as it is picked up. | One route per batch: items grouped by cabinet, nearest cabinet first, then the nearest to that one. | One visit per cabinet. |
| Which cabinet an item goes to | Chosen by the game each time the bot turns to the item. | The game's first choice for the item is kept for the whole route, as long as the bot has access to that cabinet and the item fits. | Stops the bot doubling back when two cabinets suit an item equally. |
| Storing a pocket stack | The whole stack in that pocket slot goes into the cabinet at once. | One item at a time. | So the bot's own items of the same kind, stacked in that slot, stay with the bot. |
| A loose item of a kind the bot already carries | Tidied like any other item. | Left out of batches; the bot fetches it between batches and puts away only that item. | Same reason: the bot's own supplies stay with it. |
| Items too big for a pocket (crates, suits) | Carried in the hands, one at a time. | The same, between batches. | Unchanged on purpose. |
| Order cancelled, fire or flooding | The bot drops the item it was carrying for cleanup. | The same. An item the mod gathered that still sits in a pocket with no cleanup task for 6 seconds is dropped too. | Nothing gathered stays in a bot's pockets for good. |
| Round end | Nothing special: a bot keeps what it holds. | A bot inside a submarine that is not an outpost drops the batch it carries. | The items can be tidied next round. |
| Bots tidying on their own (no order) | One item per trip. | Unchanged. | The mod acts only on the order. |
| How many items a bot considers | Up to 100 cleanup targets, re-ranked about once a second. | Unchanged. | Not touched by the mod. |

**Numbers the mod uses**

| Setting | Value |
|---|---|
| Kinds of item that end a batch (a stack counts once) | 8 |
| Wait with nothing left to gather before storing | 2 seconds |
| "Nearby" when the item is not in the bot's own room | 600 units sideways, 150 units up or down |
| Time a gathered item may sit in a pocket with no cleanup task before the mod drops it | 6 seconds of unpaused game time |
| After `propercleanup off`: a gathered item whose task was not seen for this long is dropped | 1.5 seconds |

These are fixed in the code; there is no settings file.

*Source: the mod's values are read from `ProperCleanup/Lua/core.lua`. The vanilla column is read from the game's AI source for Barotrauma 1.15.34.1 (`AIObjectiveCleanupItem.cs`, `AIObjectiveCleanupItems.cs`, `AIObjectiveMoveItem.cs`, `AIObjectiveContainItem.cs`, `HumanAIController.cs` in FakeFishGames/Barotrauma). The game's AI is compiled code, so these cannot be read from the installed game's files, and most were not checked again since. The code for picking up, stacking and putting away was compared with 1.15.41.0 on 2026-12-28: nothing that matters here changed.*
