-- Proper Cleanup core: the batching rules for bots on the "Clean up items" order. Loaded by
-- Lua/Autorun/init.lua with dofile; adds to the ProperCleanup table. On the objects the patches hand it,
-- it writes the cleanup objective's Priority and PreferredContainer, the MoveItem objective's Equip and
-- TakeWholeStack, its contain step's MoveWholeStack, and the patch's PreventExecution; it reads
-- everything else of the game's. With Advanced AI (KAIO) running it also wraps that mod's BatchActive
-- (hook_advanced_ai). It drops a gathered item itself in three cases:
-- an orphan (no cleanup task for ORPHAN_SECONDS), batching switched off (its task not seen for
-- RELEASE_SECONDS), and round end inside a non-outpost submarine. It keeps its own clock (fed by the think
-- hook from ProperCleanup.raw_clock and ProperCleanup.is_paused), so the tests can drive it.

local PC = ProperCleanup

PC.MAX_BATCH = 8 -- kinds of item (prefab identifiers) carried that end the gather phase
PC.SETTLE_SECONDS = 2 -- gather ends when no gatherable item was seen for this long (from the first pick-up)
PC.ORPHAN_SECONDS = 6 -- a carried batch item whose cleanup objective is gone this long is dropped
PC.SEEN_LOOSE_SECONDS = 10 -- a loose sighting is forgotten after this long without another
PC.RELEASE_SECONDS = 1.5 -- on "off", a carried batch item whose task was not seen this long is dropped
PC.OWN_KIND_SECONDS = 1 -- how long one inventory scan for the bot's own items of a kind is reused
PC.PRIORITY_RECENT_SECONDS = 3 -- MoveItem.Act holds an item only if the priority callback ran this recently
PC.GATHER_RANGE = 600 -- world units, horizontal: "near" across hull borders
PC.GATHER_HEIGHT = 150 -- world units, vertical
PC.THINK_INTERVAL = 1 -- seconds between orphan checks from the think hook
PC.MAX_CLOCK_STEP = 0.5 -- the mod clock never jumps more than this in one frame

-- Vanilla scores a carried cleanup item about 58 (59 for a prioritized one) and a loose one about 51
-- once its container is found (half that before); the order itself is 60. Priorities are re-sorted
-- about once a second.
PC.GATHER_CARRIED = 0.5 -- a carried item waits while the bot gathers
PC.GATHER_HOLD = 0.25 -- a loose item that is not gatherable, while the bot carries a batch
PC.STORE_FIRST = 59.9 -- the first carried item on the route
PC.STORE_STEP = 0.001 -- less for each later item on the route: 850 ranks stay distinct
PC.STORE_LAST = 59.05 -- the floor: above a held prioritized item's vanilla 59, below the order's 60

local CLEANUP_ITEM = "Barotrauma.AIObjectiveCleanupItem"
local CLEANUP_LOOP = "Barotrauma.AIObjectiveCleanupItems"

PC.enabled = true
PC.debug = false
PC.patches = {} -- name -> "on" or "FAILED: <error>"
PC.errors = {} -- error messages already logged
PC.mod_time = 0 -- seconds of unpaused game time since load
PC.last_raw = nil

PC.COUNTERS = {
    "priority", -- GetPriority callbacks
    "applied", -- of those, for a bot on the order
    "lowered",
    "raised",
    "move_act", -- MoveItem.Act callbacks for a bot on the order
    "equip_cleared",
    "held", -- put-away steps held off while gathering
    "batches",
    "orphan_drops", -- every item the mod dropped (orphan, "off" or round end)
    "errors",
}

function PC.reset_counters()
    PC.count = {}
    for _, name in ipairs(PC.COUNTERS) do PC.count[name] = 0 end
end

function PC.reset_state()
    PC.bots = {} -- character ID -> bot record
    PC.last_think = nil
end

-- Timing, for finding frame hitches. Off unless "propercleanup perf on": then each callback and a few
-- inner steps are timed with os.clock (wall time under MoonSharp; coarse per call, sound in total), and
-- the time spent in this mod between two think ticks is summed as one frame.
PC.perf = { on = false }
PC.PERF_FRAME_MS = { 16, 50, 100 } -- frames whose mod time reached these are counted

function PC.perf_reset()
    local perf = PC.perf
    perf.sections = {} -- name -> { calls, total, max } in seconds
    perf.since = os.clock()
    perf.stopped = nil -- set by "perf off", so the report keeps the measured span
    perf.frame, perf.frames, perf.max_frame = 0, 0, 0
    perf.over = {}
    for i = 1, #PC.PERF_FRAME_MS do perf.over[i] = 0 end
end
PC.perf_reset()

-- Returns the start time while timing is on, else nil (and perf_end then does nothing).
function PC.perf_begin()
    if PC.perf.on then return os.clock() end
end

-- Ends a timed step. A callback's own time also counts toward the frame.
function PC.perf_end(name, started, is_callback)
    if started == nil then return end
    local perf = PC.perf
    local elapsed = os.clock() - started
    local section = perf.sections[name]
    if section == nil then
        section = { calls = 0, total = 0, max = 0 }
        perf.sections[name] = section
    end
    section.calls = section.calls + 1
    section.total = section.total + elapsed
    if elapsed > section.max then section.max = elapsed end
    if is_callback then perf.frame = perf.frame + elapsed end
end

-- Closes a frame (called at the start of each think tick).
function PC.perf_frame()
    local perf = PC.perf
    if not perf.on then return end
    local ms = perf.frame * 1000
    perf.frame = 0
    perf.frames = perf.frames + 1
    if ms > perf.max_frame then perf.max_frame = ms end
    for i, limit in ipairs(PC.PERF_FRAME_MS) do
        if ms >= limit then perf.over[i] = perf.over[i] + 1 end
    end
end

local perf_begin, perf_end = PC.perf_begin, PC.perf_end

-- Helpers -----------------------------------------------------------------------------------------

-- Logs an error once per distinct message, never once per tick.
function PC.log_error(context, err)
    -- MoonSharp (the game's interpreter) appends a stack traceback to the message, which differs per
    -- call path: keep the first line only, so one fault is one line, logged once.
    local message = context .. ": " .. (tostring(err):match("^[^\r\n]*") or "")
    if PC.errors[message] then return end
    PC.errors[message] = true
    PC.count.errors = PC.count.errors + 1
    PC.log("error (logged once) in " .. message)
end

-- The value of fn(), or nil when it raises (the error is logged once).
local function try(context, fn)
    local ok, value = pcall(fn)
    if ok then return value end
    PC.log_error(context, value)
    return nil
end

local function debug_log(message)
    if PC.debug then PC.log(message) end
end

-- The mod clock: Timer.GetTime keeps running while the game is paused (console, pause menu, focus loss
-- in single player) and the think hook still fires then, but bot AI does not run. So every mod timer
-- uses this clock, which only advances while the game is not paused. Called from the think hook.
function PC.advance_clock()
    local raw = PC.raw_clock()
    local last = PC.last_raw
    PC.last_raw = raw
    if last == nil or raw <= last then return end
    -- An unreadable pause flag counts as not paused, so the timers never freeze for good.
    if try("Game.Paused", PC.is_paused) == true then return end
    PC.mod_time = PC.mod_time + math.min(raw - last, PC.MAX_CLOCK_STEP)
end

local function now()
    return PC.mod_time
end

local function sorted_keys(tbl)
    local keys = {}
    for key in pairs(tbl) do keys[#keys + 1] = key end
    table.sort(keys)
    return keys
end

local function count_of(tbl)
    local n = 0
    for _ in pairs(tbl) do n = n + 1 end
    return n
end

-- Distinct kinds (prefab identifiers) among the carried items: a stack is one kind.
local function count_kinds(carried)
    local kinds, n = {}, 0
    for _, entry in pairs(carried) do
        if not kinds[entry.kind] then
            kinds[entry.kind] = true
            n = n + 1
        end
    end
    return n
end

local function name_of(object)
    return tostring(try("Name", function() return object.Name end) or "?")
end

local function restart(bot)
    bot.phase = "gather"
    bot.carried = {} -- item ID -> { item, name, kind, seen, rank, pin, pinned }
    bot.dest = {} -- item ID -> { key, name, container }: the TargetContainer last seen for its MoveItem
    bot.next_rank = 0
    bot.first_pickup = nil
    bot.last_sighting = nil
end

local function bot_state(character)
    local id = character.ID
    local bot = PC.bots[id]
    if bot == nil then
        bot = { id = id, character = character, name = name_of(character), seen_loose = {}, own_kind = {},
            -- steered: item ID -> item once its pick-up is pocket-bound (Equip off)
            -- pickups: target item ID -> { item, seen, stack }: on its way to it (note_pickup)
            -- picked: item ID -> { item, name, seen }: a picked-up target and its stack (settle_pickups)
            steered = {}, pickups = {}, picked = {} }
        restart(bot)
        PC.bots[id] = bot
    end
    return bot
end

-- Rules -------------------------------------------------------------------------------------------

-- Batching applies only to a living human bot whose current objective is the "Clean up items" order.
-- The loop adds its per-item objectives without setting their SourceObjective (AIObjectiveLoop.
-- CreateObjectives), and its children are sorted and run only under the current objective. A top-level
-- cleanup objective (HumanAIController.StoreItem) is sorted while the loop may still be current; it is
-- filtered out by the "seen loose" rule in the callbacks. Never pass nil to IsOrder: IsOrder(null) is
-- true whenever there is no forced order.
local function is_order_bot(character, manager)
    if character == nil or manager == nil then return false end
    if character.IsBot ~= true or character.IsHuman ~= true or character.IsDead == true then return false end
    local loop = manager.CurrentObjective
    if loop == nil or not LuaUserData.IsTargetType(loop, CLEANUP_LOOP) then return false end
    return manager.IsOrder(loop) == true
end

local function is_batching_bot(character, manager)
    local started = perf_begin()
    local result = is_order_bot(character, manager)
    perf_end("  order check", started)
    return result
end

-- CharacterInventory.IsAnySlotAvailable checks pocket (Any) slots only, and is true for an item already
-- in one. An unreadable answer counts as fitting, so a failed read never ends a batch early.
local function has_pocket_room(character, item)
    local started = perf_begin()
    local result = try("IsAnySlotAvailable", function() return character.Inventory.IsAnySlotAvailable(item) end) ~= false
    perf_end("  pocket check", started)
    return result
end

local function is_same_hull(a, b)
    if a == nil or b == nil then return false end
    return a.ID == b.ID
end

-- Same hull as the bot, or close enough: subs often split one visible room into several hulls.
local function is_near(character, item)
    if is_same_hull(character.CurrentHull, item.CurrentHull) then return true end
    local here, there = character.WorldPosition, item.WorldPosition
    return math.abs(here.X - there.X) <= PC.GATHER_RANGE and math.abs(here.Y - there.Y) <= PC.GATHER_HEIGHT
end

-- An owned item is a batch item only if this mod first saw it loose as this bot's cleanup target under
-- the order: never the bot's own gear, an item it carried before batching started, or an item of a
-- top-level cleanup objective.
local function is_batch_candidate(bot, id)
    return bot.carried[id] ~= nil or bot.seen_loose[id] ~= nil
end

local function kind_of(item)
    return try("Prefab.Identifier", function() return tostring(item.Prefab.Identifier) end)
end

-- The bot's own supplies of an item's kind. With Equip cleared the game stacks a picked-up item onto a
-- pocket slot that holds its kind (CharacterInventory.GetFreeAnySlot), next to the bot's own. put_one_item
-- keeps those out of the cabinet; to not mix them in the first place, an item is not batched but left to
-- vanilla while the bot's inventory holds another item of its kind that is not a batch
-- candidate of this bot (an item picked up a moment ago is owned before it is tracked, and is still a
-- candidate) and did not come along with a target. An unreadable inventory counts as holding one.
local function has_own_of_kind(bot, kind)
    if kind == nil then return true end
    local started = perf_begin()
    local result = try("Inventory.AllItems", function()
        for held in bot.character.Inventory.AllItems do
            local id = held.ID
            if not is_batch_candidate(bot, id) and bot.picked[id] == nil and kind_of(held) == kind then return true end
        end
        return false
    end) ~= false
    perf_end("  own-kind inventory scan", started)
    return result
end

-- Before the pick-up: one scan per kind per OWN_KIND_SECONDS. Once an item's pick-up is pocket-bound
-- (steered) it is not judged again: the game built its pick-up step with Equip off already
-- (AIObjectiveMoveItem.Act builds it once), so it lands in a pocket anyway. It stays a batch item, and
-- put_one_item keeps the bot's own items out of its put-away.
local function is_own_kind(bot, item, time)
    if bot.steered[item.ID] then return false end
    local kind = kind_of(item)
    if kind == nil then return true end
    local cached = bot.own_kind[kind]
    if cached ~= nil and time - cached.at < PC.OWN_KIND_SECONDS then return cached.value end
    local value = has_own_of_kind(bot, kind)
    bot.own_kind[kind] = { at = time, value = value }
    return value
end

-- At the put-away: the bot's own items can share the pocket slot of an item it tidies.
--   * An item left to vanilla by the check above lands in a pocket slot too. The game puts every item it
--     picks up in one first (AIController.TakeItem); an item it then takes in the hands keeps that slot, and
--     the rest of a stack stays in the pocket (AIObjectiveGetItem.Act).
--   * An own item can join a batch item's slot after that check, at any moment up to the put.
-- The game moves the whole slot only while the contain step's MoveWholeStack is true, read at the put
-- (AIObjectiveContainItem); it is copied from the MoveItem's TakeWholeStack when that step is built, and
-- MoveItem.Act (so this patch) does not run again while the contain step exists (AIObjective.TryComplete
-- runs a sub-objective instead). So every item a bot on the order puts away goes on its own, batched or
-- not: TakeWholeStack is cleared before the contain step is built, whatever the inventory holds then. Not
-- before the pick-up: there it makes the bot take a whole stack in one go. The items of a stack have their
-- own cleanup tasks, so it still ends up in the cabinet, one item after the other; one without a task is
-- dropped (note_pickup). MoveItem.Act does not run while a contain step exists, so clearing that step's flag
-- is only a safeguard.
local function put_one_item(instance)
    try("TakeWholeStack", function() instance.TakeWholeStack = false end)
    try("ContainObjective.MoveWholeStack", function()
        local contain = instance.ContainObjective
        if contain ~= nil then contain.MoveWholeStack = false end
    end)
end

local function store_priority(rank)
    return math.max(PC.STORE_LAST, PC.STORE_FIRST - PC.STORE_STEP * rank)
end

local function where_held(character, item)
    return try("HeldItems", function()
        for held in character.HeldItems do
            if held.ID == item.ID then return "in hands" end
        end
        return "in a pocket"
    end) or "unknown"
end

-- Advanced AI (KAIO, 3.7.0) gives bots on Auto the order and takes it back once nothing lies on the floor,
-- unless its clean-up module's BatchActive() says a batch is still carried. That counts its own batches, and
-- for a few seconds any held item a cleanup step acted on, but not a batch this mod holds back or walks far
-- with. So it would end the order with this mod's batch in the pockets, and the game then drops every item
-- (AIObjectiveCleanupItems.OnDeselected). This makes BatchActive() count this mod's batches too. More urgent
-- work can still make Advanced AI end the order.
-- Runs when a pick-up is first steered, not at load: Advanced AI may load after this mod, and by now its
-- module is loaded, so require (shared by all mods, cached by name) returns that same table. A Lua reload
-- starts a new Lua state, so the function is never wrapped twice. If it is missing or renamed, nothing
-- changes and one line is logged.
local ADVANCED_AI_MODULE = "SBAI.Server.Modules.CleaningAdditions"

local function is_owned(bot, item)
    return try("IsOwnedBy", function() return item.IsOwnedBy(bot.character) end) == true
end

-- Whether any bot carries a batch item, or holds one picked up a moment ago and not tracked yet (track
-- runs at the bot's next cleanup step, and Advanced AI may ask in between), or holds an item left to vanilla
-- (is_own_kind) or one that came along with a target: a stack of those is put away one by one too.
local function carries_batch()
    if not PC.enabled then return false end
    for _, bot in pairs(PC.bots) do
        if next(bot.carried) ~= nil then return true end
        for _, item in pairs(bot.steered) do
            if is_owned(bot, item) then return true end
        end
        for _, entries in ipairs({ bot.pickups, bot.picked }) do
            for _, entry in pairs(entries) do
                if is_owned(bot, entry.item) then return true end
            end
        end
    end
    return false
end

local function hook_advanced_ai()
    if PC.patches.AdvancedAI ~= nil or SBAI == nil then return end
    local ok, module = pcall(require, ADVANCED_AI_MODULE)
    if not ok or type(module) ~= "table" or type(module.BatchActive) ~= "function" then
        PC.patches.AdvancedAI = "FAILED: BatchActive not found"
        PC.log("Advanced AI is running, but its BatchActive function was not found (another version?): its Auto may "
            .. "end a clean-up while a bot still carries a batch. Batching works as before.")
        return
    end
    local own_batch_active = module.BatchActive
    module.BatchActive = function(...)
        return carries_batch() or own_batch_active(...)
    end
    PC.patches.AdvancedAI = "on"
end

-- A pick-up takes the rest of the target's stack along: its dropped stack, or its slot in a crate
-- (AIObjectiveGetItem.Act with TakeWholeStack). The game makes cleanup tasks for about 100 items at most
-- (AIObjectiveLoop.FindTargets), so some of those may have none, and never get one once the bot carries them.
-- So the stack is noted before the pick-up; what came along and has no task is dropped like an orphan, and
-- becomes a target again. An item the bot holds of its own is never in the stack of a loose item.
-- GetStackedItems includes the target itself.
local function note_pickup(bot, item, time)
    local stack = try("GetStackedItems", function()
        local list = {}
        for member in item.GetStackedItems() do list[#list + 1] = member end
        return list
    end)
    bot.pickups[item.ID] = { item = item, seen = time, stack = stack or { item } }
end

-- Once the bot owns a target, records it and what came along.
local function settle_pickups(bot, time)
    for _, id in ipairs(sorted_keys(bot.pickups)) do
        local pickup = bot.pickups[id]
        if is_owned(bot, pickup.item) then
            bot.pickups[id] = nil
            for _, item in ipairs(pickup.stack) do
                if is_owned(bot, item) then bot.picked[item.ID] = { item = item, name = name_of(item), seen = time } end
            end
        end
    end
end

-- Every frame, for a bot with records. When something more urgent interrupts the order (combat, finding
-- safety), the game drops what has a task, and the bot may then take one of those items, or the one it was
-- walking to, for itself: a weapon, a diving mask. So walks are forgotten, and items as soon as they leave
-- the bot, not at the next sweep. A stack member that is still carried stays on record, to be dropped.
local function follow_order(bot, time)
    if next(bot.pickups) == nil and next(bot.picked) == nil and next(bot.carried) == nil then return end
    if is_order_bot(bot.character, bot.manager) then
        settle_pickups(bot, time)
        return
    end
    bot.pickups = {}
    for _, entries in ipairs({ bot.carried, bot.picked }) do
        for _, id in ipairs(sorted_keys(entries)) do
            if not is_owned(bot, entries[id].item) then entries[id] = nil end
        end
    end
end

-- A sighting of an item's cleanup task keeps its records.
local function refresh(bot, id, time)
    if bot.pickups[id] ~= nil then bot.pickups[id].seen = time end
    if bot.picked[id] ~= nil then bot.picked[id].seen = time end
end

-- Records a carried batch item; each sighting refreshes it.
local function track(bot, item, time)
    local id = item.ID
    local entry = bot.carried[id]
    if entry == nil then
        if bot.phase == "gather" and next(bot.carried) == nil then
            -- First pick-up of a batch: the settle timer starts here, or the walk to the first item
            -- would end every batch at one item.
            bot.first_pickup = time
        end
        local kind = kind_of(item)
        entry = { item = item, name = name_of(item), kind = kind or ("#" .. tostring(id)) }
        bot.carried[id] = entry
        if bot.phase == "store" then
            -- Picked up while storing: joins the end of the route, bound for its known container.
            entry.rank = bot.next_rank
            bot.next_rank = bot.next_rank + 1
            entry.pin = bot.dest[id] and bot.dest[id].container
        end
        if PC.debug then
            debug_log(bot.name .. " picked up " .. entry.name .. " (" .. where_held(bot.character, item) .. "), carrying "
                .. count_of(bot.carried) .. ".")
        end
    end
    entry.seen = time
    return entry
end

-- Fixes the put-away route once: carried items grouped by destination container, groups in
-- nearest-neighbour order from the bot, items with an unknown destination last. Every position is read
-- now, in one frame, so a moving submarine cannot skew the distances; a destination whose position
-- cannot be read goes last too. Each item remembers its routed container (pin).
local function build_route(bot)
    local here = try("WorldPosition", function()
        local position = bot.character.WorldPosition
        return { x = position.X, y = position.Y }
    end) or { x = 0, y = 0 }
    local groups, by_key, unknown = {}, {}, {}
    for _, id in ipairs(sorted_keys(bot.carried)) do
        local dest = bot.dest[id]
        local group
        if dest ~= nil then
            group = by_key[dest.key]
            if group == nil then
                local position = try("TargetContainer.WorldPosition", function()
                    local p = dest.container.Item.WorldPosition
                    return { x = p.X, y = p.Y }
                end)
                group = false
                if position ~= nil then
                    group = { key = dest.key, name = dest.name, container = dest.container, x = position.x,
                        y = position.y, ids = {} }
                    groups[#groups + 1] = group
                end
                by_key[dest.key] = group
            end
        end
        if group then
            group.ids[#group.ids + 1] = id
        else
            unknown[#unknown + 1] = id
        end
    end
    local rank, parts = 0, {}
    local function place(id, where, container)
        local entry = bot.carried[id]
        entry.rank = rank
        entry.pin = container
        rank = rank + 1
        parts[#parts + 1] = entry.name .. " -> " .. where
    end
    while #groups > 0 do
        local best, best_distance
        for i, group in ipairs(groups) do
            local dx, dy = group.x - here.x, group.y - here.y
            local distance = dx * dx + dy * dy
            if best == nil or distance < best_distance
                or (distance == best_distance and group.key < groups[best].key) then
                best, best_distance = i, distance
            end
        end
        local group = table.remove(groups, best)
        for _, id in ipairs(group.ids) do place(id, group.name, group.container) end
        here = { x = group.x, y = group.y }
    end
    for _, id in ipairs(unknown) do place(id, "unknown container") end
    bot.next_rank = rank
    return parts
end

local function start_store(bot, reason)
    bot.phase = "store"
    PC.count.batches = PC.count.batches + 1
    local parts = build_route(bot)
    debug_log(bot.name .. ": storing " .. #parts .. " item(s), " .. reason .. ".")
    debug_log(bot.name .. " route: " .. table.concat(parts, ", "))
end

-- Gather ends when the bot carries at least one batch item and the batch is full (MAX_BATCH kinds), or
-- no gatherable item was seen for SETTLE_SECONDS since the later of the first pick-up and the last
-- sighting. An item that does not fit a pocket is not gatherable, so full pockets (or only crates left)
-- end it that way.
local function check_gather_end(bot, time)
    if bot.phase ~= "gather" then return end
    if next(bot.carried) == nil then return end
    if count_kinds(bot.carried) >= PC.MAX_BATCH then
        start_store(bot, "batch full")
    else
        local since = bot.first_pickup or time
        if bot.last_sighting ~= nil and bot.last_sighting > since then since = bot.last_sighting end
        if time - since >= PC.SETTLE_SECONDS then start_store(bot, "nothing left to gather") end
    end
end

-- Drops a gathered item (never a removed one) and says why.
local function drop(bot, entry, reason)
    local dropped = try("Drop", function()
        if entry.item.Removed == true then return false end
        entry.item.Drop(bot.character)
        return true
    end)
    if dropped then
        PC.count.orphan_drops = PC.count.orphan_drops + 1
        PC.log(bot.name .. " dropped " .. entry.name .. ": " .. reason .. ".")
    end
end

-- A picked item the bot has since put in something it holds (loaded in a weapon, say) is its own now.
local function is_in_use(entry)
    return try("Container", function() return entry.item.Container ~= nil end) ~= false
end

-- Forgets gathered items the bot no longer owns, drops orphans (still owned, cleanup objective unseen
-- for ORPHAN_SECONDS), forgets stale loose sightings, and ends the store phase once the batch is put
-- away. Runs once per frame per bot.
local function sweep(bot, time)
    if bot.last_sweep == time then return end
    bot.last_sweep = time
    settle_pickups(bot, time)
    for _, id in ipairs(sorted_keys(bot.carried)) do
        local entry = bot.carried[id]
        if not is_owned(bot, entry.item) then
            bot.carried[id] = nil
        elseif time - entry.seen >= PC.ORPHAN_SECONDS then
            bot.carried[id] = nil
            drop(bot, entry, "its cleanup task was gone for " .. PC.ORPHAN_SECONDS .. " seconds")
        end
    end
    local stale = {}
    for id, seen in pairs(bot.seen_loose) do
        if time - seen > PC.SEEN_LOOSE_SECONDS and bot.carried[id] == nil then stale[#stale + 1] = id end
    end
    for _, id in ipairs(stale) do bot.seen_loose[id] = nil end
    for _, id in ipairs(sorted_keys(bot.steered)) do
        if bot.seen_loose[id] == nil and bot.carried[id] == nil then bot.steered[id] = nil end
    end
    for _, id in ipairs(sorted_keys(bot.pickups)) do
        -- Never picked up: its task is gone.
        if time - bot.pickups[id].seen >= PC.ORPHAN_SECONDS then bot.pickups[id] = nil end
    end
    for _, id in ipairs(sorted_keys(bot.picked)) do
        local entry = bot.picked[id]
        if not is_owned(bot, entry.item) or is_in_use(entry) then
            bot.picked[id] = nil
        elseif time - entry.seen >= PC.ORPHAN_SECONDS then
            bot.picked[id] = nil
            drop(bot, entry, "it had no cleanup task for " .. PC.ORPHAN_SECONDS .. " seconds")
        end
    end
    if next(bot.carried) == nil then
        if bot.phase == "store" then
            debug_log(bot.name .. ": batch put away, gathering again.")
            restart(bot)
        else
            bot.first_pickup = nil
        end
    end
end

-- While the bot is down (unconscious, incapacitated or really stunned, not just ragdolled: its AI does
-- not run), its timers stand still: carried items count as seen, and the settle timer restarts.
local function hold_timers(bot, time)
    for _, entry in pairs(bot.carried) do entry.seen = time end
    for _, entry in pairs(bot.pickups) do entry.seen = time end
    for _, entry in pairs(bot.picked) do entry.seen = time end
    if bot.phase == "gather" and next(bot.carried) ~= nil then bot.last_sighting = time end
    -- The bot's sort timer is frozen too, so its first MoveItem.Act after getting up runs before any
    -- sort: keep the "priority callback ran recently" window and the loose sightings fresh as well.
    if bot.last_priority ~= nil then bot.last_priority = time end
    for id in pairs(bot.seen_loose) do bot.seen_loose[id] = time end
end

local function set_priority(instance, value, counter)
    instance.Priority = value
    PC.count[counter] = PC.count[counter] + 1
    return value
end

-- Callbacks ---------------------------------------------------------------------------------------

-- After AIObjectiveCleanupItem.GetPriority. Returns the new priority when it changes it (and sets
-- instance.Priority, which the loop sorts by), or nil to leave the vanilla one.
function PC.on_priority(instance)
    PC.count.priority = PC.count.priority + 1
    if not PC.enabled then return nil end
    -- Also advance the clock here: the callbacks never run while paused, and if the think hook ever
    -- failed to fire the timers would otherwise stand still and a bot with full pockets with them.
    PC.advance_clock()
    local character, item = instance.character, instance.item
    if item == nil or not is_batching_bot(character, instance.objectiveManager) then return nil end
    PC.count.applied = PC.count.applied + 1
    local time = now()
    local bot = bot_state(character)
    bot.manager = instance.objectiveManager
    bot.last_priority = time
    local vanilla = instance.Priority
    local id = item.ID
    settle_pickups(bot, time)
    refresh(bot, id, time)
    local owned = item.IsOwnedBy(character) == true
    local entry, gatherable
    if owned then
        if not is_batch_candidate(bot, id) then
            return nil -- never seen loose (own gear, carried before batching, a top-level objective), or own kind
        end
        if bot.carried[id] == nil then
            if not has_pocket_room(character, item) then
                return nil -- in the hands and too big for a pocket (or pockets full): vanilla puts it away
            end
            if is_own_kind(bot, item, time) then
                bot.seen_loose[id] = nil
                return nil -- the bot holds its own items of this kind: vanilla puts it away
            end
        end
        entry = track(bot, item, time)
    else
        bot.carried[id] = nil
        if is_own_kind(bot, item, time) then
            -- Never gathered into a pocket next to the bot's own items of its kind: vanilla's.
            bot.seen_loose[id] = nil
        else
            bot.seen_loose[id] = time
            -- Gatherable: wanted (priority above 0), near, and fits a pocket. Anything else is held below
            -- the carried items while the bot carries a batch, so the bot never walks to it mid-batch.
            if vanilla > 0 and is_near(character, item) and has_pocket_room(character, item) then
                gatherable = true
                bot.last_sighting = time
            end
        end
    end
    sweep(bot, time)
    check_gather_end(bot, time)
    if bot.phase == "gather" then
        if owned then
            if vanilla > PC.GATHER_CARRIED then return set_priority(instance, PC.GATHER_CARRIED, "lowered") end
        elseif not gatherable and next(bot.carried) ~= nil and vanilla > PC.GATHER_HOLD then
            return set_priority(instance, PC.GATHER_HOLD, "lowered")
        end
        return nil
    end
    if owned and vanilla > 0 then
        if entry.rank == nil then
            entry.rank = bot.next_rank
            bot.next_rank = bot.next_rank + 1
        end
        local value = set_priority(instance, store_priority(entry.rank), "raised")
        if entry.pin ~= nil and not entry.pinned then
            -- Vanilla re-picks the container from where the bot stands whenever the objective resets;
            -- with PreferredContainer set it takes the routed one if the bot has access to it
            -- (Item.HasAccess) and the item fits (AIObjectiveCleanupItem.Act), else it searches as
            -- before. Only that search checks for a path. Once per item per route.
            entry.pinned = true
            try("PreferredContainer", function() instance.PreferredContainer = entry.pin end)
        end
        return value
    end
    return nil
end

-- Before AIObjectiveMoveItem.Act. Keeps pocket-sized items out of the hands, learns each item's
-- destination, and holds off the put-away step while the bot gathers. Never returns a value.
function PC.on_move_act(instance, ptable)
    if not PC.enabled then return end
    PC.advance_clock()
    local cleanup = instance.SourceObjective
    if cleanup == nil or not LuaUserData.IsTargetType(cleanup, CLEANUP_ITEM) then return end
    local character, item = instance.character, instance.TargetItem
    if item == nil or not is_batching_bot(character, instance.objectiveManager) then return end
    local time = now()
    local bot = bot_state(character)
    local id = item.ID
    local owned = item.IsOwnedBy(character) == true
    bot.manager = instance.objectiveManager
    if owned then
        put_one_item(instance) -- batched or not: the bot's own items may share its slot
    elseif PC.patches.GetPriority == "on" and has_pocket_room(character, item) then
        -- Before the check below: the first step of an order often runs before any sort, and the game builds
        -- the pick-up in it. Not a suit or crate: those go to the hands, and vanilla drops them itself.
        -- Without the GetPriority patch nothing would refresh the record, and a live task would look gone.
        note_pickup(bot, item, time)
        hook_advanced_ai()
    end
    -- Only while the priority callback runs for this bot: without it nothing would ever end the
    -- gather phase, and a held step would leave the bot standing still.
    if bot.last_priority == nil or time - bot.last_priority > PC.PRIORITY_RECENT_SECONDS then return end
    PC.count.move_act = PC.count.move_act + 1
    if owned and not is_batch_candidate(bot, id) then return end -- never seen loose, or own kind: vanilla
    if bot.carried[id] == nil and is_own_kind(bot, item, time) then
        bot.seen_loose[id] = nil
        return -- the bot holds its own items of this kind: vanilla, Equip untouched
    end
    if not owned then bot.seen_loose[id] = time end
    local dest = try("TargetContainer", function()
        local container = instance.TargetContainer
        if container == nil then return nil end
        local target = container.Item
        return { key = target.ID, name = tostring(target.Name), container = container }
    end)
    if dest ~= nil then bot.dest[id] = dest end
    if bot.carried[id] == nil and not has_pocket_room(character, item) then
        return -- a crate or a suit, or pockets full: vanilla carries it in the hands
    end
    if instance.Equip then
        instance.Equip = false
        PC.count.equip_cleared = PC.count.equip_cleared + 1
    end
    -- From here the game's pick-up step is built with Equip off (cleared above, or off in vanilla for
    -- an item that is not held in the hands), so the item is pocket-bound and stays a batch item.
    bot.steered[id] = item
    if not owned then return end
    track(bot, item, time)
    if bot.phase == "gather" then
        -- Skips the put-away step while gathering: the item waits in its pocket until the store phase.
        ptable.PreventExecution = true
        PC.count.held = PC.count.held + 1
    end
end

-- Character states read once a second from the think hook.
local function character_state(character)
    if character.IsDead == true or character.Removed == true then return "gone" end
    -- A player took control (Character.IsBot is false then): its AI stopped, so the batch is not ours.
    if character.IsBot ~= true then return "gone" end
    -- AICharacter.Update skips the AI while IsUnconscious, IsIncapacitated or CharacterHealth.Stun > 0.
    -- Not Character.Stun: that is 1 while the bot is ragdolled, and its AI still runs then.
    local stun = try("CharacterHealth.Stun", function() return character.CharacterHealth.Stun end) or 0
    if character.IsUnconscious == true or character.IsIncapacitated == true or stun > 0 then
        return "down"
    end
    return "active"
end

-- The think hook: advances the mod clock and follows each bot's order every frame; about once a second (mod clock) it runs the
-- orphan check, which also runs when the bot's cleanup stopped.
function PC.think()
    PC.advance_clock()
    if not PC.enabled or next(PC.bots) == nil then return end
    local time = now()
    for _, id in ipairs(sorted_keys(PC.bots)) do
        local bot = PC.bots[id]
        try("follow_order", function() follow_order(bot, time) end)
    end
    if PC.last_think ~= nil and time - PC.last_think < PC.THINK_INTERVAL then return end
    PC.last_think = time
    for _, id in ipairs(sorted_keys(PC.bots)) do
        local bot = PC.bots[id]
        local status = try("character", function() return character_state(bot.character) end)
        if status == "active" or status == nil then
            -- An unreadable state counts as active: forgetting the bot every second would quietly
            -- switch batching off (the read error is logged once).
            sweep(bot, time)
        elseif status == "down" then
            hold_timers(bot, time)
        else
            PC.bots[id] = nil -- dead, gone or player-controlled: forget the batch, leave the items alone
        end
    end
end

-- Round end: inside a submarine that is not an outpost. Unreadable counts as no.
local function is_on_own_sub(character)
    return try("Submarine", function()
        local sub = character.Submarine
        return sub ~= nil and sub.Info.IsOutpost ~= true
    end) == true
end

-- Lets go of a bot's batch and forgets it. For "off": a carried item whose cleanup task was not seen for
-- RELEASE_SECONDS is dropped at once; the others keep their task, which vanilla now runs. For round end:
-- every carried item is dropped (no task exists next round), but only inside a submarine that is not an
-- outpost. A bot that is gone (dead, removed or player-controlled) is forgotten without dropping, as in
-- the think hook. An item the bot no longer owns (put away a moment ago) is never dropped.
local function release(bot, round_end)
    PC.bots[bot.id] = nil
    if try("character", function() return character_state(bot.character) end) == "gone" then return end
    if round_end and not is_on_own_sub(bot.character) then return end
    local time = now()
    settle_pickups(bot, time)
    for _, entries in ipairs({ bot.carried, bot.picked }) do
        for _, id in ipairs(sorted_keys(entries)) do
            local entry = entries[id]
            if (round_end or time - entry.seen > PC.RELEASE_SECONDS) and is_owned(bot, entry.item)
                and not (entries == bot.picked and is_in_use(entry)) then
                drop(bot, entry, round_end and "the round ended" or "batching was switched off")
            end
        end
    end
end

-- The roundEnd hook: releases every bot's batch (init.lua then resets the state).
function PC.round_end()
    for _, id in ipairs(sorted_keys(PC.bots)) do release(PC.bots[id], true) end
end

-- Console command ---------------------------------------------------------------------------------

function PC.status_lines()
    local lines = {
        "v" .. PC.VERSION .. ": batching " .. (PC.enabled and "on" or "off") .. ", debug " .. (PC.debug and "on" or "off"),
    }
    for _, name in ipairs(sorted_keys(PC.patches)) do
        lines[#lines + 1] = "patch " .. name .. ": " .. PC.patches[name]
    end
    local counts = {}
    for _, name in ipairs(PC.COUNTERS) do counts[#counts + 1] = name .. " " .. PC.count[name] end
    lines[#lines + 1] = "counts: " .. table.concat(counts, ", ")
    local ids = sorted_keys(PC.bots)
    if #ids == 0 then lines[#lines + 1] = "no bot is batching" end
    for _, id in ipairs(ids) do
        local bot = PC.bots[id]
        lines[#lines + 1] = "bot " .. bot.name .. ": " .. bot.phase .. ", carrying " .. count_of(bot.carried)
            .. " (" .. count_kinds(bot.carried) .. " kinds)"
    end
    return lines
end

PC.USAGE = "propercleanup [on | off | debug on | debug off | perf | perf on | perf off]"

-- The timing report: per step its calls, calls per second, total and average time and the longest
-- call; then the mod's time per frame.
function PC.perf_lines()
    local perf = PC.perf
    local seconds = (perf.on and os.clock() or perf.stopped or os.clock()) - perf.since
    local lines = { string.format("timing %s for %.0f s, %d bot(s) batching", perf.on and "on" or "off", seconds,
        count_of(PC.bots)) }
    for _, name in ipairs(sorted_keys(perf.sections)) do
        local section = perf.sections[name]
        lines[#lines + 1] = string.format("%s: %d calls (%.0f/s), total %.0f ms, avg %.3f ms, max %.1f ms", name,
            section.calls, seconds > 0 and section.calls / seconds or 0, section.total * 1000,
            section.calls > 0 and section.total * 1000 / section.calls or 0, section.max * 1000)
    end
    local over = {}
    for i, limit in ipairs(PC.PERF_FRAME_MS) do over[#over + 1] = perf.over[i] .. " at " .. limit .. " ms or more" end
    lines[#lines + 1] = string.format("frames: %d, worst %.1f ms of mod time, %s", perf.frames, perf.max_frame,
        table.concat(over, ", "))
    lines[#lines + 1] = "counts: priority " .. PC.count.priority .. ", applied " .. PC.count.applied .. ", move_act "
        .. PC.count.move_act
    return lines
end

function PC.command(args)
    args = args or {}
    local verb, value = args[1], args[2]
    if verb == "on" or verb == "off" then
        local enable = verb == "on"
        if PC.enabled == enable then
            PC.log("batching is already " .. verb .. ".")
            return
        end
        if not enable then
            for _, id in ipairs(sorted_keys(PC.bots)) do release(PC.bots[id], false) end
        end
        PC.enabled = enable
        PC.reset_state()
        PC.log("batching " .. verb .. ".")
    elseif verb == "debug" and (value == "on" or value == "off") then
        PC.debug = value == "on"
        PC.log("debug " .. value .. ".")
    elseif verb == "perf" and (value == "on" or value == "off") then
        PC.perf.on = value == "on"
        if PC.perf.on then PC.perf_reset() else PC.perf.stopped = os.clock() end
        PC.log("timing " .. value .. "." .. (PC.perf.on and " Play, then type propercleanup perf." or ""))
    elseif verb == "perf" and value == nil then
        for _, line in ipairs(PC.perf_lines()) do PC.log(line) end
    elseif verb == nil then
        for _, line in ipairs(PC.status_lines()) do PC.log(line) end
    else
        PC.log("usage: " .. PC.USAGE)
    end
end
