-- Proper Cleanup core: the batching rules for bots on the "Clean up items" order. Loaded by
-- Lua/Autorun/init.lua with dofile; adds to the ProperCleanup table. It only reads the fields of the
-- objects the patches hand it, and keeps its own clock (fed by the think hook from ProperCleanup.raw_clock
-- and ProperCleanup.is_paused), so the tests can drive it.

local PC = ProperCleanup

PC.MAX_BATCH = 8 -- kinds of item (prefab identifiers) carried that end the gather phase
PC.SETTLE_SECONDS = 2 -- gather ends when no gatherable item was seen for this long (from the first pick-up)
PC.ORPHAN_SECONDS = 6 -- a carried batch item whose cleanup objective is gone this long is dropped
PC.SEEN_LOOSE_SECONDS = 10 -- a loose sighting is forgotten after this long without another
PC.PRIORITY_RECENT_SECONDS = 3 -- MoveItem.Act holds an item only if the priority callback ran this recently
PC.GATHER_RANGE = 600 -- world units, horizontal: "near" across hull borders
PC.GATHER_HEIGHT = 150 -- world units, vertical
PC.THINK_INTERVAL = 1 -- seconds between orphan checks from the think hook
PC.MAX_CLOCK_STEP = 0.5 -- the mod clock never jumps more than this in one frame

-- Vanilla scores a carried cleanup item about 58 and a loose one about 51 once its container is found
-- (half that before). Priorities are re-sorted about once a second.
PC.GATHER_CARRIED = 0.5 -- a carried item waits while the bot gathers
PC.GATHER_HOLD = 0.25 -- a loose item that is not gatherable, while the bot carries a batch
PC.STORE_FIRST = 59.5 -- the first carried item on the route
PC.STORE_STEP = 0.05 -- less for each later item on the route
PC.STORE_LAST = 58.5 -- the floor, still above a carried item's vanilla 58

local CLEANUP_ITEM = "Barotrauma.AIObjectiveCleanupItem"
local CLEANUP_LOOP = "Barotrauma.AIObjectiveCleanupItems"

PC.enabled = true
PC.debug = false
PC.patches = {} -- name -> "on" or "FAILED: <error>"
PC.errors = {} -- error messages already logged
PC.mod_time = 0 -- seconds of unpaused game time since load
PC.last_raw = nil

function PC.reset_counters()
    PC.count = {
        priority = 0, -- GetPriority callbacks
        applied = 0, -- of those, for a bot on the order
        lowered = 0,
        raised = 0,
        move_act = 0, -- MoveItem.Act callbacks for a bot on the order
        equip_cleared = 0,
        held = 0, -- put-away steps held off while gathering
        batches = 0,
        orphan_drops = 0,
        errors = 0,
    }
end
PC.COUNTERS = { "priority", "applied", "lowered", "raised", "move_act", "equip_cleared", "held", "batches",
    "orphan_drops", "errors" }

function PC.reset_state()
    PC.bots = {} -- character ID -> bot record
    PC.last_think = nil
end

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
    bot.carried = {} -- item ID -> { item, name, kind, seen, rank }
    bot.dest = {} -- item ID -> { key, name, x, y }: the TargetContainer last seen for its MoveItem
    bot.next_rank = 0
    bot.first_pickup = nil
    bot.last_sighting = nil
end

local function bot_state(character)
    local id = character.ID
    local bot = PC.bots[id]
    if bot == nil then
        bot = { id = id, character = character, name = name_of(character), seen_loose = {} }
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
local function is_batching_bot(character, manager)
    if character == nil or manager == nil then return false end
    if character.IsBot ~= true or character.IsHuman ~= true or character.IsDead == true then return false end
    local loop = manager.CurrentObjective
    if loop == nil or not LuaUserData.IsTargetType(loop, CLEANUP_LOOP) then return false end
    return manager.IsOrder(loop) == true
end

-- CharacterInventory.IsAnySlotAvailable checks pocket (Any) slots only, and is true for an item already
-- in one. An unreadable answer counts as fitting, so a failed read never ends a batch early.
local function has_pocket_room(character, item)
    return try("IsAnySlotAvailable", function() return character.Inventory.IsAnySlotAvailable(item) end) ~= false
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
        local kind = try("Prefab.Identifier", function() return tostring(item.Prefab.Identifier) end)
        entry = { item = item, name = name_of(item), kind = kind or ("#" .. tostring(id)) }
        bot.carried[id] = entry
        if bot.phase == "store" then
            -- Picked up while storing: joins the end of the route.
            entry.rank = bot.next_rank
            bot.next_rank = bot.next_rank + 1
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
-- nearest-neighbour order from the bot, items with an unknown destination last.
local function build_route(bot)
    local groups, by_key, unknown = {}, {}, {}
    for _, id in ipairs(sorted_keys(bot.carried)) do
        local dest = bot.dest[id]
        if dest == nil then
            unknown[#unknown + 1] = id
        else
            local group = by_key[dest.key]
            if group == nil then
                group = { key = dest.key, name = dest.name, x = dest.x, y = dest.y, ids = {} }
                by_key[dest.key] = group
                groups[#groups + 1] = group
            end
            group.ids[#group.ids + 1] = id
        end
    end
    local here = try("WorldPosition", function()
        local position = bot.character.WorldPosition
        return { x = position.X, y = position.Y }
    end) or { x = 0, y = 0 }
    local rank, parts = 0, {}
    local function place(id, where)
        bot.carried[id].rank = rank
        rank = rank + 1
        parts[#parts + 1] = bot.carried[id].name .. " -> " .. where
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
        for _, id in ipairs(group.ids) do place(id, group.name) end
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

-- Forgets carried items the bot no longer owns, drops orphans (still owned, cleanup objective unseen
-- for ORPHAN_SECONDS), forgets stale loose sightings, and ends the store phase once the batch is put
-- away. Runs once per frame per bot.
local function sweep(bot, time)
    if bot.last_sweep == time then return end
    bot.last_sweep = time
    for _, id in ipairs(sorted_keys(bot.carried)) do
        local entry = bot.carried[id]
        local owned = try("IsOwnedBy", function() return entry.item.IsOwnedBy(bot.character) end)
        if owned ~= true then
            bot.carried[id] = nil
        elseif time - entry.seen >= PC.ORPHAN_SECONDS then
            bot.carried[id] = nil
            local dropped = try("Drop", function()
                if entry.item.Removed == true then return false end
                entry.item.Drop(bot.character)
                return true
            end)
            if dropped then
                PC.count.orphan_drops = PC.count.orphan_drops + 1
                PC.log(bot.name .. " dropped " .. entry.name .. ": its cleanup task was gone for "
                    .. PC.ORPHAN_SECONDS .. " seconds.")
            end
        end
    end
    local stale = {}
    for id, seen in pairs(bot.seen_loose) do
        if time - seen > PC.SEEN_LOOSE_SECONDS and bot.carried[id] == nil then stale[#stale + 1] = id end
    end
    for _, id in ipairs(stale) do bot.seen_loose[id] = nil end
    if next(bot.carried) == nil then
        if bot.phase == "store" then
            debug_log(bot.name .. ": batch put away, gathering again.")
            restart(bot)
        else
            bot.first_pickup = nil
        end
    end
end

-- While the bot cannot act (unconscious, incapacitated or stunned: its AI does not run), its timers
-- stand still: carried items count as seen, and the settle timer restarts.
local function hold_timers(bot, time)
    for _, entry in pairs(bot.carried) do entry.seen = time end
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
    bot.last_priority = time
    local vanilla = instance.Priority
    local id = item.ID
    local owned = item.IsOwnedBy(character) == true
    local entry, gatherable
    if owned then
        if not is_batch_candidate(bot, id) then
            return nil -- never seen loose: own gear, carried before batching, or a top-level objective
        end
        if bot.carried[id] == nil and not has_pocket_room(character, item) then
            return nil -- in the hands and too big for a pocket (or pockets full): vanilla puts it away
        end
        entry = track(bot, item, time)
    else
        bot.carried[id] = nil
        bot.seen_loose[id] = time
        -- Gatherable: wanted (priority above 0), near, and fits a pocket. Anything else is held below
        -- the carried items while the bot carries a batch, so the bot never walks to it mid-batch.
        if vanilla > 0 and is_near(character, item) and has_pocket_room(character, item) then
            gatherable = true
            bot.last_sighting = time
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
        return set_priority(instance, store_priority(entry.rank), "raised")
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
    -- Only while the priority callback runs for this bot: without it nothing would ever end the
    -- gather phase, and a held step would leave the bot standing still.
    if bot.last_priority == nil or time - bot.last_priority > PC.PRIORITY_RECENT_SECONDS then return end
    PC.count.move_act = PC.count.move_act + 1
    local id = item.ID
    local owned = item.IsOwnedBy(character) == true
    if owned then
        if not is_batch_candidate(bot, id) then return end -- never seen loose: vanilla
    else
        bot.seen_loose[id] = time
    end
    local dest = try("TargetContainer", function()
        local container = instance.TargetContainer
        if container == nil then return nil end
        local target = container.Item
        local position = target.WorldPosition
        return { key = target.ID, name = tostring(target.Name), x = position.X, y = position.Y }
    end)
    if dest ~= nil then bot.dest[id] = dest end
    if bot.carried[id] == nil and not has_pocket_room(character, item) then
        return -- a crate or a suit, or pockets full: vanilla carries it in the hands
    end
    if instance.Equip then
        instance.Equip = false
        PC.count.equip_cleared = PC.count.equip_cleared + 1
    end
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
    -- AICharacter.Update skips the AI while IsUnconscious, IsIncapacitated or Stun > 0.
    if character.IsUnconscious == true or character.IsIncapacitated == true or (character.Stun or 0) > 0 then
        return "down"
    end
    return "active"
end

-- The think hook: advances the mod clock every frame; about once a second (mod clock) it runs the
-- orphan check, which also runs when the bot's cleanup stopped.
function PC.think()
    PC.advance_clock()
    if not PC.enabled or next(PC.bots) == nil then return end
    local time = now()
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

PC.USAGE = "propercleanup [on | off | debug on | debug off]"

function PC.command(args)
    args = args or {}
    local verb, value = args[1], args[2]
    if verb == "on" or verb == "off" then
        PC.enabled = verb == "on"
        PC.reset_state()
        PC.log("batching " .. verb .. ".")
    elseif verb == "debug" and (value == "on" or value == "off") then
        PC.debug = value == "on"
        PC.log("debug " .. value .. ".")
    elseif verb == nil then
        for _, line in ipairs(PC.status_lines()) do PC.log(line) end
    else
        PC.log("usage: " .. PC.USAGE)
    end
end
