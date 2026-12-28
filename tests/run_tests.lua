-- Unit tests for Proper Cleanup, run on a plain Lua interpreter (5.2 or later) from the repo root:
--   lua tests/run_tests.lua
-- Loads the real Lua/Autorun/init.lua (which loads Lua/core.lua) against stub game globals. The stubs
-- model what LuaCs/MoonSharp hand to Lua, and what the probe saw in game on 1.15.34.1:
--   * Hook.Patch: Before callbacks run before the original and may set ptable.PreventExecution to skip
--     it; After callbacks run after it. A callback that returns any value (even nil) replaces the
--     result; one that returns nothing does not (LuaPatcherService: DynValue.IsVoid check).
--   * AIObjectiveCleanupItem.GetPriority (vanilla) sets and returns Priority: 58 for a carried item, 51
--     for a loose one whose container is known; a task can set its own value. The loop's
--     SortSubObjectives ignores the return value and sorts by .Priority, so every call checks both.
--   * The loop adds its per-item objectives without setting SourceObjective (it stays nil), and
--     AIObjectiveManager.IsOrder(nil) is true when there is no forced order.
--   * Engine objects are userdata: every read of CurrentHull, WorldPosition or TargetContainer returns
--     a fresh object, so only IDs compare equal. Methods are called with a dot (item.IsOwnedBy(c)).
--   * CLR lists (the console command's arguments) arrive as fresh 1-based table copies; an IEnumerable
--     property such as Character.HeldItems is iterated with for-in (MoonSharp makes it an iterator).
--   * CharacterInventory.IsAnySlotAvailable checks pocket (Any) slots only and is true for an item
--     already in one; items of one kind (prefab identifier) stack in one slot (GetFreeAnySlot tries to
--     stack first); crates and suits never fit a pocket. Inventory.AllItems is an IEnumerable (for-in).
--   * The put-away step of a cleanup objective moves the whole stack (TakeWholeStack): an item stored
--     from a pocket takes every item in its slot, i.e. every pocket item of its kind, with it.
--   * A picked-up item always goes to a pocket slot first, stacking onto the bot's own of its kind; one that
--     can be held is then in the hands as well, still in that slot (AIController.TakeItem, CharacterInventory.
--     TryPutItem). Ammunition and handcuffs stay in the pocket only. The rest of a dropped stack, or of a
--     crate slot, comes along into the pocket (AIObjectiveGetItem.Act).
--   * The game makes cleanup tasks for about 100 items at most (AIObjectiveLoop.FindTargets), so a stack member can
--     have none; once a bot carries it, it never gets one.
--   * AIObjectiveCleanupItem.Act picks the container again after a Reset: PreferredContainer when set
--     (reachable, item fits), else the search from where the bot stands (reset_task models it).
--   * Character.Stun is 1 while ragdolled, else CharacterHealth.Stun; AICharacter.Update skips the AI
--     only for CharacterHealth.Stun > 0 (and unconscious or incapacitated).
--   * World positions are the sub's offset (world.ox, world.oy) plus a local position: a moving
--     submarine shifts every world position by the same amount.
--   * Timer.GetTime keeps running while the game is paused (Game.Paused, single player) and the think
--     hook still fires then; bot AI does not run while paused, while a player controls the character
--     (IsBot false) or while it is unconscious, incapacitated or stunned. advance() is unpaused game
--     time with the think hook firing; pause() is paused time.

local script_dir = (arg and arg[0] or ""):match("^(.*)[/\\][^/\\]*$") or "."
local mod_dir = script_dir .. "/../ProperCleanup"
local init_path = mod_dir .. "/Lua/Autorun/init.lua"

local PRIORITY = "Barotrauma.AIObjectiveCleanupItem.GetPriority"
local ACT = "Barotrauma.AIObjectiveMoveItem.Act"
local CLEANUP = "Barotrauma.AIObjectiveCleanupItem"
local MOVE = "Barotrauma.AIObjectiveMoveItem"
local LOOP = "Barotrauma.AIObjectiveCleanupItems"
local CARRIED, LOOSE = 58, 51 -- vanilla priorities seen in game

local real_print = print
local passed, failed = 0, 0
local current = "?"

local function check(name, condition, detail)
    if condition then
        passed = passed + 1
    else
        failed = failed + 1
        real_print("FAIL [" .. current .. "] " .. name .. (detail and (": " .. detail) or ""))
    end
end

local function eq(name, got, want)
    check(name, got == want, "got " .. tostring(got) .. ", want " .. tostring(want))
end

local function near(name, got, want)
    check(name, type(got) == "number" and math.abs(got - want) < 1e-6, "got " .. tostring(got) .. ", want " .. tostring(want))
end

-- Stub world ----------------------------------------------------------------------------------------

local world

local function new_id()
    world.next_id = world.next_id + 1
    return world.next_id
end

local function copy(list)
    local out = {}
    for i = 1, #list do out[i] = list[i] end
    return out
end

local function remove_value(list, value)
    for i = #list, 1, -1 do
        if list[i] == value then table.remove(list, i) end
    end
end

-- Takes an item out of whatever inventory holds it.
local function take_out(item)
    local it = world.raw[item]
    if it.owner ~= nil then
        local c = world.raw[it.owner]
        remove_value(c.pockets, item)
        remove_value(c.hands, item)
    end
    it.owner = nil
end

local function read_only(kind)
    return function(_, key) error("the mod must not write " .. kind .. "." .. tostring(key)) end
end

local function new_hull()
    return { ID = new_id() }
end

-- Whether `item` fits a pocket of raw character `c`: already in one, stacks with a pocketed item of its
-- kind, or a free slot (one slot per kind). Crates and suits never fit.
local function pocket_fits(c, item)
    local it = world.raw[item]
    if it.big then return false end
    local kinds, used = {}, 0
    for _, held in ipairs(c.pockets) do
        if held == item then return true end
        local kind = world.raw[held].kind
        if kind == it.kind then return true end
        if not kinds[kind] then
            kinds[kind] = true
            used = used + 1
        end
    end
    return used < c.slots
end

local function world_position(x, y)
    return { X = x + world.ox, Y = y + world.oy }
end

-- An iterator over a fresh copy of `list`, as MoonSharp hands an IEnumerable property to for-in.
local function enumerate(list)
    local items, i = copy(list), 0
    return function()
        i = i + 1
        return items[i]
    end
end

local function new_character(opts)
    opts = opts or {}
    local pos = opts.pos or { X = 0, Y = 0 }
    local c = { ID = new_id(), Name = opts.name or "Bot", IsBot = opts.bot ~= false, IsHuman = opts.human ~= false,
        IsDead = opts.dead == true, Removed = false, IsUnconscious = false, IsIncapacitated = false,
        ragdolled = false, health_stun = 0, hull = opts.hull, x = pos.X, y = pos.Y, pockets = {}, hands = {},
        slots = opts.pockets or 6, broken = {}, sub = opts.sub or "own" }
    local proxy
    local inventory = setmetatable({
        IsAnySlotAvailable = function(item)
            if c.broken.IsAnySlotAvailable then error("NullReferenceException: IsAnySlotAvailable") end
            return pocket_fits(c, item)
        end,
    }, {
        __index = function(_, key)
            if key == "AllItems" then
                if c.broken.AllItems then error("Cannot access field AllItems of userdata<Barotrauma.CharacterInventory>") end
                local all = copy(c.hands)
                for _, item in ipairs(c.pockets) do all[#all + 1] = item end
                return enumerate(all)
            end
        end,
    })
    proxy = setmetatable({}, {
        __index = function(_, key)
            if c.broken[key] then error("Cannot access field " .. key .. " of userdata<Barotrauma.Character>") end
            if key == "CurrentHull" then return c.hull and { ID = c.hull.ID } or nil end
            if key == "WorldPosition" then return world_position(c.x, c.y) end
            if key == "Inventory" then return inventory end
            -- Character.Stun: 1 while ragdolled (and not hanging on a rope), else CharacterHealth.Stun.
            if key == "Stun" then return c.ragdolled and 1 or c.health_stun end
            if key == "CharacterHealth" then return { Stun = c.health_stun } end
            if key == "Submarine" then
                if c.sub == "none" then return nil end
                return { Info = { IsOutpost = c.sub == "outpost" } }
            end
            if key == "HeldItems" then return enumerate(c.hands) end
            return c[key]
        end,
        __newindex = read_only("Character"),
    })
    world.raw[proxy] = c
    return proxy, c
end

local function new_item(name, opts)
    opts = opts or {}
    local pos = opts.pos or { X = 0, Y = 0 }
    local it = { ID = new_id(), Name = name, hull = opts.hull, x = pos.X, y = pos.Y, big = opts.big == true,
        owner = nil, Removed = false, kind = opts.kind or name:lower() }
    local proxy
    it.GetStackedItems = function() return enumerate(it.dropped_stack or { proxy }) end
    it.IsOwnedBy = function(character) return it.owner ~= nil and it.owner == character end
    -- Item.Drop takes the item out of whatever inventory holds it: a character's or a cabinet's.
    it.Drop = function(character)
        world.drops[#world.drops + 1] = { item = proxy, by = character }
        take_out(proxy)
        remove_value(world.stored, proxy)
    end
    proxy = setmetatable({}, {
        __index = function(_, key)
            if key == "Container" and it.container_broken then error("Container unreadable") end
            if key == "CurrentHull" then return it.hull and { ID = it.hull.ID } or nil end
            if key == "WorldPosition" then return world_position(it.x, it.y) end
            if key == "Prefab" then
                -- Identifier is a struct: a fresh value each read, readable with tostring.
                return { Identifier = setmetatable({}, { __tostring = function() return it.kind end }) }
            end
            return it[key]
        end,
        __newindex = read_only("Item"),
    })
    world.raw[proxy] = it
    return proxy
end

local function new_container(name, pos)
    local ct = { ID = new_id(), Name = name, x = pos.X, y = pos.Y }
    world.containers[ct.ID] = ct
    return ct
end

-- An ItemContainer userdata for raw container `ct`: a fresh object each read; its Item reads live.
local function item_container(ct)
    local item = setmetatable({}, {
        __index = function(_, key)
            if key == "WorldPosition" then
                if ct.position_fails then error("Cannot access field WorldPosition of userdata<Barotrauma.Item>") end
                return world_position(ct.x, ct.y)
            end
            if key == "ID" or key == "Name" then return ct[key] end
        end,
        __newindex = read_only("Item"),
    })
    return setmetatable({ Item = item }, { __newindex = read_only("ItemContainer") })
end

-- A bot with its objective manager and its "Clean up items" loop (an order unless opts.order == false).
local function new_bot(opts)
    opts = opts or {}
    local c, raw = new_character(opts)
    local loop = { __type = LOOP }
    local manager = { orders = {}, forced = nil, CurrentObjective = loop }
    manager.IsOrder = function(objective)
        if objective == manager.forced then return true end -- IsOrder(null) is true without a forced order
        return manager.orders[objective] == true
    end
    if opts.order ~= false then manager.orders[loop] = true end
    return { c = c, raw = raw, manager = manager, loop = loop, tasks = {} }
end

-- A cleanup objective for `item` with its MoveItem sub-objective (TargetContainer opts.container).
-- opts.source replaces the MoveItem's SourceObjective ("none" for nil).
local function new_task(bot, item, opts)
    opts = opts or {}
    local cleanup_raw = { __type = CLEANUP, character = bot.c, item = item, objectiveManager = bot.manager,
        SourceObjective = nil, Priority = 0 }
    local cleanup = setmetatable({}, {
        __index = cleanup_raw,
        __newindex = function(_, key, value)
            if key ~= "Priority" and key ~= "PreferredContainer" then
                error("the mod must not write CleanupItem." .. tostring(key))
            end
            cleanup_raw[key] = value
        end,
    })
    local source = cleanup
    if opts.source == "none" then
        source = nil
    elseif opts.source ~= nil then
        source = opts.source
    end
    -- TakeWholeStack is true as AIObjectiveCleanupItem.Act sets it; ContainObjective is nil until the
    -- original Act builds the contain step (see act()).
    local move_raw = { __type = MOVE, character = bot.c, TargetItem = item, SourceObjective = source,
        objectiveManager = bot.manager, Equip = opts.equip ~= false, container = opts.container,
        TakeWholeStack = true, ContainObjective = nil }
    local move = setmetatable({}, {
        __index = function(_, key)
            if key == "TargetContainer" then
                local ct = move_raw.container
                if ct == nil then return nil end
                return item_container(ct)
            end
            return move_raw[key]
        end,
        __newindex = function(_, key, value)
            if key ~= "Equip" and key ~= "TakeWholeStack" then
                error("the mod must not write MoveItem." .. tostring(key))
            end
            move_raw[key] = value
        end,
    })
    local task = { bot = bot, item = item, cleanup = cleanup, cleanup_raw = cleanup_raw, move = move,
        move_raw = move_raw, vanilla = opts.vanilla }
    bot.tasks[#bot.tasks + 1] = task
    return task
end

-- The cleanup objective resets (AIObjectiveCleanupItem.Reset) and its Act picks a container again:
-- PreferredContainer when set, else the candidate nearest to where the bot stands now.
local function reset_task(bot, task, candidates)
    local preferred = task.cleanup_raw.PreferredContainer
    local chosen
    if preferred ~= nil then
        chosen = world.containers[preferred.Item.ID]
    else
        local c = bot.raw
        local best
        for _, ct in ipairs(candidates) do
            local d = (ct.x - c.x) ^ 2 + (ct.y - c.y) ^ 2
            if best == nil or d < best then chosen, best = ct, d end
        end
    end
    task.move_raw.container = chosen
    return chosen
end

local function remove_task(bot, task)
    remove_value(bot.tasks, task)
end

local stub_globals = { "CLIENT", "SERVER", "Game", "Hook", "LuaUserData", "Timer" }

local function install_stubs(opts)
    opts = opts or {}
    world = {
        time = 1000, next_id = 100, hooks = {}, patches = {}, commands = {}, printed = {}, registered = {},
        drops = {}, raw = {}, acts = 0, return_value_writes = 0, patch_fails = opts.patch_fails or {},
        containers = {}, stored = {}, ox = 0, oy = 0,
    }
    CLIENT = opts.client ~= false
    SERVER = opts.server == true
    Game = setmetatable({
        IsMultiplayer = opts.multiplayer == true,
        AddCommand = function(name, help, fn) world.commands[name] = { help = help, fn = fn } end,
    }, {
        __index = function(_, key)
            if key == "Paused" then
                if world.paused_fails then error("Cannot access field Paused") end
                return world.paused == true
            end
        end,
    })
    Timer = {
        GetTime = function()
            if world.clock_fails then error("Timer.GetTime failed") end
            return world.time
        end,
    }
    Hook = {
        HookMethodType = { Before = "Before", After = "After" },
        Add = function(event, name, fn)
            world.hooks[event] = world.hooks[event] or {}
            world.hooks[event][name] = fn
        end,
        Patch = function(identifier, class_name, method, a, b, c)
            local params, callback, hook_type = a, b, c
            if type(a) == "function" then params, callback, hook_type = nil, a, b end
            local key = class_name .. "." .. method
            if world.patch_fails[key] then error("method '" .. method .. "' not found in class '" .. class_name .. "'") end
            world.patches[key] = world.patches[key] or { Before = {}, After = {} }
            world.patches[key][hook_type or "Before"][identifier] = { fn = callback, params = params }
            return identifier
        end,
    }
    LuaUserData = {
        IsTargetType = function(obj, type_name)
            if obj == nil then error("userdata is nil") end
            return obj.__type == type_name
        end,
        RegisterType = function(name) world.registered[name] = true end,
    }
    print = function(...)
        local parts = {}
        for i = 1, select("#", ...) do parts[#parts + 1] = tostring(select(i, ...)) end
        world.printed[#world.printed + 1] = table.concat(parts, " ")
    end
end

local function load_mod(opts)
    install_stubs(opts)
    ProperCleanup = nil
    local chunk = assert(loadfile(init_path))
    chunk(mod_dir)
end

local function printed(fragment)
    for _, line in ipairs(world.printed) do
        if line:find(fragment, 1, true) then return true end
    end
    return false
end

local function count_printed(fragment)
    local n = 0
    for _, line in ipairs(world.printed) do
        if line:find(fragment, 1, true) then n = n + 1 end
    end
    return n
end

-- Calls a patched method: Before callbacks, the original unless PreventExecution, then After callbacks.
-- Returns the result, how many callbacks overrode it, and whether the original was skipped.
local function call_patched(key, instance, original)
    local patches = world.patches[key] or { Before = {}, After = {} }
    local fields = {}
    local ptable = setmetatable({}, {
        __index = fields,
        __newindex = function(_, k, v)
            if k == "ReturnValue" then world.return_value_writes = world.return_value_writes + 1 end
            fields[k] = v
        end,
    })
    local overrides = 0
    local function run(list)
        local ids = {}
        for id in pairs(list) do ids[#ids + 1] = id end
        table.sort(ids)
        for _, id in ipairs(ids) do
            local results = table.pack(list[id].fn(instance, ptable))
            if results.n > 0 then
                overrides = overrides + 1
                fields.ReturnValue = results[1]
            end
        end
    end
    run(patches.Before)
    local prevented = fields.PreventExecution == true
    local result
    if not prevented then result = original() end
    fields.OriginalReturnValue = result
    run(patches.After)
    if overrides > 0 then result = fields.ReturnValue end
    return result, overrides, prevented
end

local function vanilla_priority(bot, task)
    if task.vanilla ~= nil then return task.vanilla end
    if world.raw[task.item].owner == bot.c then return CARRIED end
    return LOOSE
end

-- One GetPriority call as SortSubObjectives makes it. Returns the Priority the loop sorts by and the
-- number of overrides; checks that a returned value agrees with Priority.
local function priority(bot, task)
    local result, overrides = call_patched(PRIORITY, task.cleanup, function()
        local value = vanilla_priority(bot, task)
        task.cleanup.Priority = value
        return value
    end)
    check("returned priority agrees with Priority", result == task.cleanup.Priority,
        "returned " .. tostring(result) .. ", Priority " .. tostring(task.cleanup.Priority))
    return task.cleanup.Priority, overrides
end

-- One priority sort of the bot's cleanup loop, in task order. Returns task -> Priority and the overrides.
local function sort(bot)
    local out, overrides = {}, 0
    for _, task in ipairs(bot.tasks) do
        local value, n = priority(bot, task)
        out[task] = value
        overrides = overrides + n
    end
    return out, overrides
end

-- An AIObjectiveContainItem: only MoveWholeStack may be written.
local function new_contain(move_whole_stack)
    local raw = { MoveWholeStack = move_whole_stack }
    return setmetatable({}, {
        __index = raw,
        __newindex = function(_, key, value)
            if key ~= "MoveWholeStack" then error("the mod must not write ContainItem." .. tostring(key)) end
            raw[key] = value
        end,
    })
end

-- One MoveItem.Act frame. Returns true when the mod skipped the original. The original, as
-- AIObjectiveMoveItem.Act: while the bot does not own the item it builds the GetItem step once, with Equip
-- as it is at that moment (task.get_equip); once it owns it, it builds the contain step once, copying
-- TakeWholeStack into MoveWholeStack.
local function act(task)
    local raw = task.move_raw
    local _, overrides, prevented = call_patched(ACT, task.move, function()
        world.acts = world.acts + 1
        if world.raw[task.item].owner ~= task.bot.c then
            if task.get_equip == nil then task.get_equip = raw.Equip end
        elseif raw.ContainObjective == nil and raw.container ~= nil then
            raw.ContainObjective = new_contain(raw.TakeWholeStack)
        end
    end)
    eq("Act callback returns nothing", overrides, 0)
    return prevented
end

-- The Equip the pick-up uses: fixed when the first Act built the GetItem step.
local function pickup_equip(task)
    if task.get_equip ~= nil then return task.get_equip end
    return task.move.Equip
end

-- Vanilla picks the item up as the GetItem objective would: a pocket when Equip is off and one is free.
-- With Equip off and no free pocket the game switches Equip back on and uses the hands.
local function pick_up(bot, item, equip)
    local it, c = world.raw[item], bot.raw
    if equip == false and not pocket_fits(c, item) then
        equip = true
        world.equip_switched = (world.equip_switched or 0) + 1
    end
    if equip == false then
        c.pockets[#c.pockets + 1] = item
    else
        it.in_pocket_too = pocket_fits(c, item)
        c.hands[#c.hands + 1] = item
    end
    it.owner = bot.c
    -- The rest of a dropped stack comes along into the pockets, never the hands, and each keeps its own
    -- cleanup task (AIObjectiveGetItem.Act with TakeWholeStack).
    for _, other in ipairs(it.dropped_stack or {}) do
        if world.raw[other].owner == nil and pocket_fits(c, other) then
            c.pockets[#c.pockets + 1] = other
            world.raw[other].owner = bot.c
        end
    end
    it.dropped_stack = nil
end

-- Walks to the item and picks it up: the first Act builds the GetItem step (not held off), the next
-- one comes after the pick-up. Returns whether that second Act was held off.
local function collect(bot, task)
    priority(bot, task) -- the loop sorts its children before the selected one acts
    check("Act before the pick-up is not held off", act(task) == false)
    pick_up(bot, task.item, pickup_equip(task))
    return act(task)
end

-- The put-away step stores the item, and with it the rest of its pocket slot when the contain step's
-- MoveWholeStack is true at the put (the MoveItem's TakeWholeStack if no contain step was built yet):
-- every pocket item of its kind, also for an item in the hands that kept its pocket slot. Items that leave end their own tasks.
local function put_away(bot, task)
    local c, kind = bot.raw, world.raw[task.item].kind
    local whole = task.move_raw.TakeWholeStack
    if task.move_raw.ContainObjective ~= nil then whole = task.move_raw.ContainObjective.MoveWholeStack end
    local leaving = { task.item }
    local in_pocket = world.raw[task.item].in_pocket_too
    for _, held in ipairs(c.pockets) do in_pocket = in_pocket or held == task.item end
    if whole and in_pocket then
        for _, other in ipairs(c.pockets) do
            if other ~= task.item and world.raw[other].kind == kind then leaving[#leaving + 1] = other end
        end
    end
    for _, item in ipairs(leaving) do
        take_out(item)
        world.stored[#world.stored + 1] = item
        for i = #bot.tasks, 1, -1 do
            if bot.tasks[i].item == item then table.remove(bot.tasks, i) end
        end
    end
end

-- Unpaused game time: the think hook fires every 0.1 s (the last step takes the remainder).
local function advance(seconds)
    local fn = world.hooks.think and world.hooks.think["ProperCleanup.think"]
    local left = seconds
    while left > 1e-9 do
        local step = math.min(0.1, left)
        world.time = world.time + step
        left = left - step
        if fn then fn() end
    end
end

-- Paused game time (console, pause menu): the clock and the think hook keep running, the AI does not.
local function pause(seconds)
    world.paused = true
    advance(seconds)
    world.paused = false
end

-- Runs the bot's cleanup loop as vanilla does, one sort every `dt` seconds for `seconds`: the task with
-- the highest Priority (first in list order on a tie) is selected. A loose one is walked to and picked
-- up; a carried one runs its put-away step, which stores the item unless the mod holds it off.
-- `observe(selected)` runs after each step.
local function run_loop(bot, seconds, dt, observe)
    for _ = 1, math.floor(seconds / dt + 0.5) do
        advance(dt)
        local values = sort(bot)
        local selected
        for _, task in ipairs(bot.tasks) do
            if values[task] > 0 and (selected == nil or values[task] > values[selected]) then selected = task end
        end
        if selected ~= nil then
            if world.raw[selected.item].owner ~= bot.c then
                act(selected)
                pick_up(bot, selected.item, pickup_equip(selected))
            elseif not act(selected) then
                put_away(bot, selected)
            end
        end
        if observe then observe(selected) end
    end
end

-- Unpaused time in which only the think hook acts (the bot's loop does not sort).
local think_for = advance

local function command(...)
    world.commands.propercleanup.fn(copy({ ... }))
end

local function state(bot)
    return ProperCleanup.bots[bot.raw.ID]
end

local function phase(bot)
    local s = state(bot)
    return s and s.phase
end

local function carrying(bot)
    local s = state(bot)
    if s == nil then return 0 end
    local n = 0
    for _ in pairs(s.carried) do n = n + 1 end
    return n
end

-- A bot in hull `hull` at the origin with `n` loose items near it, one toolbox for all.
local function gather_world(n, opts)
    opts = opts or {}
    local w = { hull = new_hull(), items = {}, tasks = {} }
    w.box = new_container("Toolbox", { X = 300, Y = 0 })
    w.bot = new_bot({ hull = w.hull, pockets = opts.pockets })
    for i = 1, n do
        w.items[i] = new_item("Item " .. i, { hull = w.hull, pos = { X = 20 * i, Y = 0 } })
        w.tasks[i] = new_task(w.bot, w.items[i], { container = w.box })
    end
    return w
end

-- Scenarios -----------------------------------------------------------------------------------------

local scenarios = {}
local function scenario(name, fn) scenarios[#scenarios + 1] = { name = name, fn = fn } end

scenario("load installs both patches, the hooks and the command", function()
    load_mod()
    local p = world.patches[PRIORITY]
    check("GetPriority patched After", p ~= nil and p.After["ProperCleanup.GetPriority"] ~= nil)
    check("GetPriority without parameter types", p ~= nil and p.After["ProperCleanup.GetPriority"].params == nil)
    local a = world.patches[ACT]
    local entry = a and a.Before["ProperCleanup.MoveItemAct"]
    check("MoveItem.Act patched Before", entry ~= nil)
    check("MoveItem.Act overload System.Single", entry ~= nil and entry.params[1] == "System.Single" and #entry.params == 1)
    check("MoveItem type registered", world.registered[MOVE] == true)
    check("AIObjectiveManager type registered", world.registered["Barotrauma.AIObjectiveManager"] == true)
    check("think hook", world.hooks.think ~= nil and world.hooks.think["ProperCleanup.think"] ~= nil)
    check("roundEnd hook", world.hooks.roundEnd ~= nil and world.hooks.roundEnd["ProperCleanup.roundEnd"] ~= nil)
    check("console command", world.commands.propercleanup ~= nil)
    check("load line", printed("[ProperCleanup] loaded (v" .. ProperCleanup.VERSION .. ")"))
    eq("only the load line", #world.printed, 1)
    eq("one global table", type(ProperCleanup), "table")
end)

scenario("a multiplayer client logs one line and installs nothing", function()
    load_mod({ client = true, multiplayer = true })
    eq("one line", #world.printed, 1)
    check("says it runs on the server", printed("multiplayer client"))
    check("no patches", next(world.patches) == nil)
    check("no hooks", next(world.hooks) == nil)
    check("no command", next(world.commands) == nil)
    eq("global defined", type(ProperCleanup), "table")
end)

scenario("a multiplayer server loads", function()
    load_mod({ client = false, server = true, multiplayer = true })
    check("GetPriority patched", world.patches[PRIORITY] ~= nil)
    check("MoveItem.Act patched", world.patches[ACT] ~= nil)
end)

scenario("gather lowers a carried item and holds off its put-away step", function()
    load_mod()
    local w = gather_world(2)
    local values, overrides = sort(w.bot)
    eq("loose item keeps vanilla", values[w.tasks[1]], LOOSE)
    eq("nothing overridden before a pick-up", overrides, 0)
    local held = collect(w.bot, w.tasks[1])
    eq("Equip cleared", w.tasks[1].move.Equip, false)
    check("tool landed in a pocket", w.bot.raw.pockets[1] == w.items[1])
    check("put-away step held off while gathering", held)
    advance(1)
    local value, n = priority(w.bot, w.tasks[1])
    near("carried item lowered", value, 0.5)
    eq("lowered by an override", n, 1)
    local loose, m = priority(w.bot, w.tasks[2])
    eq("gatherable loose item keeps vanilla", loose, LOOSE)
    eq("gatherable loose item not overridden", m, 0)
    eq("phase", phase(w.bot), "gather")
    eq("ReturnValue never written", world.return_value_writes, 0)
    eq("original Act skipped once only (first Act ran)", world.acts, 1)
end)

scenario("loose items that are not gatherable are lowered only while carrying", function()
    load_mod()
    local hull, other = new_hull(), new_hull()
    local bot = new_bot({ hull = hull })
    local box = new_container("Toolbox", { X = 300, Y = 0 })
    local first = new_task(bot, new_item("Wrench", { hull = hull, pos = { X = 50, Y = 0 } }), { container = box })
    local same_hull_far = new_task(bot, new_item("Ore", { hull = hull, pos = { X = 2000, Y = 0 } }), { container = box })
    local other_hull_near = new_task(bot, new_item("Ammo", { hull = other, pos = { X = 590, Y = -140 } }), { container = box })
    local other_hull_far = new_task(bot, new_item("Bandage", { hull = other, pos = { X = 610, Y = 0 } }), { container = box })
    local other_hull_high = new_task(bot, new_item("Tape", { hull = other, pos = { X = 100, Y = 160 } }), { container = box })
    local disallowed = new_task(bot, new_item("Flare", { hull = other, pos = { X = 3000, Y = 0 } }), { vanilla = 0 })
    local values, overrides = sort(bot)
    eq("nothing overridden while carrying nothing", overrides, 0)
    eq("far item keeps vanilla while carrying nothing", values[other_hull_far], LOOSE)
    collect(bot, first)
    advance(0.5)
    values = sort(bot)
    eq("same hull counts as near", values[same_hull_far], LOOSE)
    eq("another hull within 600 x 150 counts as near", values[other_hull_near], LOOSE)
    near("another hull beyond 600 is lowered", values[other_hull_far], 0.25)
    near("another hull above 150 is lowered", values[other_hull_high], 0.25)
    eq("a disallowed item stays at 0", values[disallowed], 0)
    near("carried item at 0.5", values[first], 0.5)
end)

scenario("gather ends when the batch is full", function()
    load_mod()
    command("debug", "on")
    local w = gather_world(9, { pockets = 10 })
    for i = 1, 7 do
        collect(w.bot, w.tasks[i])
        advance(0.5)
        sort(w.bot)
    end
    eq("still gathering at 7", phase(w.bot), "gather")
    collect(w.bot, w.tasks[8])
    advance(0.5)
    sort(w.bot)
    eq("storing at 8", phase(w.bot), "store")
    check("reason logged", printed("storing 8 item(s), batch full"))
    local values = sort(w.bot)
    check("carried items raised", values[w.tasks[8]] > CARRIED)
    eq("loose item keeps vanilla while storing", values[w.tasks[9]], LOOSE)
    eq("one batch counted", ProperCleanup.count.batches, 1)
end)

scenario("full pockets end the batch by the settle timer, and nothing goes into the hands", function()
    load_mod()
    command("debug", "on")
    local w = gather_world(4, { pockets = 2 })
    local filled_at, stored_at
    run_loop(w.bot, 6, 0.5, function()
        eq("nothing in the hands", #w.bot.raw.hands, 0)
        if filled_at == nil and #w.bot.raw.pockets == 2 then filled_at = world.time end
        if filled_at ~= nil and stored_at == nil then
            if phase(w.bot) == "store" then
                stored_at = world.time
            elseif world.time > filled_at then
                near("third item held below the carried ones", w.tasks[3].cleanup.Priority, 0.25)
                near("fourth item held below the carried ones", w.tasks[4].cleanup.Priority, 0.25)
            end
        end
    end)
    check("pockets filled", filled_at ~= nil)
    check("store reached", stored_at ~= nil)
    if filled_at ~= nil and stored_at ~= nil then
        check("store within SETTLE_SECONDS of full pockets", stored_at - filled_at <= ProperCleanup.SETTLE_SECONDS + 1e-9,
            tostring(stored_at - filled_at) .. " s")
    end
    check("reason logged", printed("storing 2 item(s), nothing left to gather."))
    eq("the game never had to switch Equip back on", world.equip_switched, nil)
end)

scenario("a crate among small items: the batch fills, vanilla takes the crate once nothing is carried", function()
    load_mod()
    local w = gather_world(1)
    local crate = new_task(w.bot, new_item("Crate", { hull = w.hull, pos = { X = 80, Y = 0 }, big = true }),
        { container = w.box })
    for i = 2, 3 do
        w.items[i] = new_item("Item " .. i, { hull = w.hull, pos = { X = 20 * i, Y = 0 } })
        w.tasks[i] = new_task(w.bot, w.items[i], { container = w.box })
    end
    local most, first_store_count, crate_taken_with
    run_loop(w.bot, 12, 0.5, function()
        local n = carrying(w.bot)
        if most == nil or n > most then most = n end
        if first_store_count == nil and phase(w.bot) == "store" then first_store_count = n end
        if crate_taken_with == nil and world.raw[crate.item].owner == w.bot.c then
            crate_taken_with = #w.bot.raw.pockets
            eq("Equip left on for the crate", crate.move.Equip, true)
            check("crate carried in the hands", w.bot.raw.hands[1] == crate.item)
            eq("crate is not a batch item", n, 0)
        end
    end)
    eq("the batch filled with all 3 small items", first_store_count, 3)
    eq("most carried at once", most, 3)
    eq("crate picked up only with empty pockets", crate_taken_with, 0)
    check("crate put away by vanilla in the end", world.raw[crate.item].owner == nil and #w.bot.tasks == 0)
    eq("the game never had to switch Equip back on for a small item", world.equip_switched, nil)
end)

scenario("gather ends after 2 s with nothing to gather, not before", function()
    load_mod()
    command("debug", "on")
    local w = gather_world(1)
    collect(w.bot, w.tasks[1])
    advance(1)
    sort(w.bot)
    eq("gathering after 1 s", phase(w.bot), "gather")
    advance(0.9)
    sort(w.bot)
    eq("gathering after 1.9 s", phase(w.bot), "gather")
    advance(0.2)
    sort(w.bot)
    eq("storing after 2.1 s", phase(w.bot), "store")
    check("reason logged", printed("nothing left to gather"))
end)

scenario("the settle timer starts at the first pick-up", function()
    load_mod()
    local hull, far_hull = new_hull(), new_hull()
    local bot = new_bot({ hull = hull })
    local box = new_container("Toolbox", { X = 300, Y = 0 })
    local seen = new_task(bot, new_item("Wrench", { hull = hull, pos = { X = 50, Y = 0 } }), { container = box })
    local far = new_task(bot, new_item("Ore", { hull = far_hull, pos = { X = 3000, Y = 0 } }), { container = box })
    sort(bot) -- the wrench is seen, gatherable
    remove_task(bot, seen) -- another bot takes it
    for _ = 1, 5 do
        advance(1)
        sort(bot) -- walking to the far item: nothing gatherable in sight
    end
    collect(bot, far)
    advance(1)
    sort(bot)
    eq("gathering 1 s after the first pick-up (6 s after the last sighting)", phase(bot), "gather")
    advance(1.1)
    sort(bot)
    eq("storing 2.1 s after the first pick-up", phase(bot), "store")
end)

scenario("the route groups by destination, nearest neighbour first, unknown last", function()
    load_mod()
    command("debug", "on")
    local hull = new_hull()
    local bot = new_bot({ hull = hull, pockets = 8 })
    local cab_b = new_container("Cabinet B", { X = 300, Y = 0 })
    local cab_a = new_container("Cabinet A", { X = -400, Y = 0 })
    local cab_c = new_container("Cabinet C", { X = 900, Y = 0 })
    local function item_task(name, container)
        return new_task(bot, new_item(name, { hull = hull, pos = { X = 10, Y = 0 } }), { container = container })
    end
    local i1 = item_task("Ammo", cab_a)
    local i2 = item_task("Wrench", cab_b)
    local i3 = item_task("Ore", cab_c)
    local i4 = item_task("Shells", cab_a)
    local i5 = item_task("Pliers", cab_b)
    local i6 = item_task("Mystery", nil)
    local stray = new_task(bot, new_item("Flare", { hull = new_hull(), pos = { X = 5000, Y = 0 } }), { container = cab_c })
    for _, task in ipairs({ i1, i2, i3, i4, i5, i6 }) do collect(bot, task) end
    advance(2.5)
    sort(bot)
    eq("storing", phase(bot), "store")
    -- Vanilla halves a carried item's priority after OnSelected resets it; the mod raises it anyway.
    for _, task in ipairs({ i1, i2, i3, i4, i5, i6 }) do task.vanilla = 29 end
    advance(1)
    local values, overrides = sort(bot)
    near("B first item", values[i2], 59.9)
    near("B second item", values[i5], 59.899)
    near("then C (nearest to B), not A (nearest to the bot)", values[i3], 59.898)
    near("A first item", values[i1], 59.897)
    near("A second item", values[i4], 59.896)
    near("unknown destination last", values[i6], 59.895)
    eq("loose item keeps vanilla while storing", values[stray], LOOSE)
    eq("six overrides (the loose item is not touched)", overrides, 6)
    check("put-away step runs while storing", act(i2) == false)
    local route
    for _, line in ipairs(world.printed) do
        if line:find("route:", 1, true) then route = line end
    end
    check("route logged", route ~= nil)
    if route ~= nil then
        local b, c, a = route:find("Cabinet B", 1, true), route:find("Cabinet C", 1, true), route:find("Cabinet A", 1, true)
        check("route order B, C, A", b ~= nil and c ~= nil and a ~= nil and b < c and c < a, route)
        check("unknown listed last", route:find("Mystery -> unknown container", 1, true) ~= nil, route)
    end
end)

scenario("an item picked up while storing joins the end of the route", function()
    load_mod()
    local w = gather_world(3)
    collect(w.bot, w.tasks[1])
    collect(w.bot, w.tasks[2])
    remove_task(w.bot, w.tasks[3])
    advance(2.5)
    sort(w.bot)
    eq("storing", phase(w.bot), "store")
    w.bot.tasks[#w.bot.tasks + 1] = w.tasks[3]
    check("not held off while storing", collect(w.bot, w.tasks[3]) == false)
    eq("Equip cleared while storing", w.tasks[3].move.Equip, false)
    advance(1)
    local values = sort(w.bot)
    near("first", values[w.tasks[1]], 59.9)
    near("second", values[w.tasks[2]], 59.899)
    near("joined at the end", values[w.tasks[3]], 59.898)
    local pin = w.tasks[3].cleanup_raw.PreferredContainer
    check("pinned to its known cabinet", pin ~= nil and pin.Item.ID == w.box.ID)
end)

scenario("store ends when the batch is put away, and gather starts clean", function()
    load_mod()
    command("debug", "on")
    local w = gather_world(3)
    collect(w.bot, w.tasks[1])
    collect(w.bot, w.tasks[2])
    remove_task(w.bot, w.tasks[3])
    advance(2.5)
    sort(w.bot)
    eq("storing", phase(w.bot), "store")
    put_away(w.bot, w.tasks[1])
    advance(1)
    sort(w.bot)
    eq("still storing with one left", phase(w.bot), "store")
    put_away(w.bot, w.tasks[2])
    w.bot.tasks[#w.bot.tasks + 1] = w.tasks[3]
    advance(1)
    local values, overrides = sort(w.bot)
    eq("gathering again", phase(w.bot), "gather")
    check("logged", printed("batch put away, gathering again"))
    eq("carrying nothing", carrying(w.bot), 0)
    eq("loose item at vanilla", values[w.tasks[3]], LOOSE)
    eq("nothing overridden", overrides, 0)
    eq("route reset", state(w.bot).next_rank, 0)
    collect(w.bot, w.tasks[3])
    advance(1.5)
    sort(w.bot)
    eq("new batch: settle timer from the new pick-up", phase(w.bot), "gather")
end)

scenario("the think hook also ends the store phase", function()
    load_mod()
    local w = gather_world(1)
    collect(w.bot, w.tasks[1])
    advance(2.5)
    sort(w.bot)
    eq("storing", phase(w.bot), "store")
    put_away(w.bot, w.tasks[1])
    think_for(1.2)
    eq("gathering again", phase(w.bot), "gather")
end)

scenario("an item too big for a pocket is left to vanilla", function()
    load_mod()
    local w = gather_world(0)
    local crate = new_task(w.bot, new_item("Crate", { hull = w.hull, pos = { X = 50, Y = 0 }, big = true }),
        { container = w.box })
    check("not held off", collect(w.bot, crate) == false)
    eq("Equip left on", crate.move.Equip, true)
    check("carried in the hands", w.bot.raw.hands[1] == crate.item)
    advance(1)
    local value, n = priority(w.bot, crate)
    eq("vanilla carried priority", value, CARRIED)
    eq("not overridden", n, 0)
    eq("not a batch item", carrying(w.bot), 0)
    check("Act still not held off", act(crate) == false)
    advance(3)
    sort(w.bot)
    eq("no batch started", phase(w.bot), "gather")
end)

scenario("a pocket item when pockets are full is left to vanilla", function()
    load_mod()
    local w = gather_world(1, { pockets = 0 })
    check("not held off", collect(w.bot, w.tasks[1]) == false)
    eq("Equip left on", w.tasks[1].move.Equip, true)
    local _, n = priority(w.bot, w.tasks[1])
    eq("not overridden", n, 0)
end)

scenario("idle tidying (not an order) is untouched", function()
    load_mod()
    local hull = new_hull()
    local idle = new_bot({ hull = hull, order = false })
    local wrench = new_task(idle, new_item("Wrench", { hull = hull }), {})
    local tape = new_task(idle, new_item("Tape", { hull = hull }), {})
    check("not held off", collect(idle, wrench) == false)
    eq("Equip unchanged", wrench.move.Equip, true)
    local values, overrides = sort(idle)
    eq("carried vanilla", values[wrench], CARRIED)
    eq("loose vanilla", values[tape], LOOSE)
    eq("no override", overrides, 0)
    eq("no state", next(ProperCleanup.bots), nil)
    -- A forced order elsewhere: the idle loop is still not the order.
    idle.manager.forced = { __type = "Barotrauma.AIObjectiveGoTo" }
    eq("still no override", select(2, sort(idle)), 0)
    -- The order exists but another objective is current: the cleanup loop is not running.
    local busy = new_bot({ hull = hull })
    local ammo = new_task(busy, new_item("Ammo", { hull = hull }), {})
    busy.manager.CurrentObjective = { __type = "Barotrauma.AIObjectiveExtinguishFires" }
    eq("order not current: no override", select(2, priority(busy, ammo)), 0)
    eq("applied counter stays 0", ProperCleanup.count.applied, 0)
end)

scenario("players, non-humans and dead bots are untouched", function()
    load_mod()
    local hull = new_hull()
    for _, opts in ipairs({ { bot = false }, { human = false }, { dead = true } }) do
        opts.hull = hull
        local who = new_bot(opts)
        local task = new_task(who, new_item("Wrench", { hull = hull }), {})
        check("not held off", collect(who, task) == false)
        eq("Equip unchanged", task.move.Equip, true)
        eq("no override", select(2, priority(who, task)), 0)
    end
    eq("no state", next(ProperCleanup.bots), nil)
end)

scenario("propercleanup off leaves both callbacks inert and forgets all state", function()
    load_mod()
    local w = gather_world(3)
    collect(w.bot, w.tasks[1])
    advance(0.5)
    sort(w.bot)
    command("off")
    check("logged", printed("batching off."))
    eq("state forgotten", next(ProperCleanup.bots), nil)
    advance(0.5)
    local values, overrides = sort(w.bot)
    eq("no override when off", overrides, 0)
    eq("carried vanilla", values[w.tasks[1]], CARRIED)
    check("not held off", collect(w.bot, w.tasks[2]) == false)
    eq("Equip unchanged", w.tasks[2].move.Equip, true)
    remove_task(w.bot, w.tasks[1])
    think_for(10)
    eq("no orphan drop when off", #world.drops, 0)
    eq("still no state", next(ProperCleanup.bots), nil)
    command("on")
    check("logged on", printed("batching on."))
    local value = priority(w.bot, w.tasks[3])
    eq("on again: loose vanilla", value, LOOSE)
    collect(w.bot, w.tasks[3])
    near("on again: carried lowered", (priority(w.bot, w.tasks[3])), 0.5)
end)

scenario("an orphan is dropped after 6 s from the think hook, not before", function()
    load_mod()
    local w = gather_world(1)
    collect(w.bot, w.tasks[1])
    remove_task(w.bot, w.tasks[1]) -- its cleanup objective is gone, the item stays in the pocket
    think_for(5.5)
    eq("not dropped at 5.5 s", #world.drops, 0)
    think_for(1.0)
    eq("dropped once", #world.drops, 1)
    check("the tracked item", world.drops[1] and world.drops[1].item == w.items[1])
    check("dropped by the bot", world.drops[1] and world.drops[1].by == w.bot.c)
    eq("logged once", count_printed("dropped Item 1"), 1)
    think_for(10)
    eq("still one drop", #world.drops, 1)
    eq("still one line", count_printed("dropped Item 1"), 1)
    eq("forgotten", carrying(w.bot), 0)
    eq("counted", ProperCleanup.count.orphan_drops, 1)
end)

scenario("an orphan is dropped from the priority callback too", function()
    load_mod()
    local w = gather_world(3)
    collect(w.bot, w.tasks[1])
    collect(w.bot, w.tasks[2])
    remove_task(w.bot, w.tasks[1])
    for _ = 1, 5 do
        advance(1)
        sort(w.bot)
    end
    eq("not dropped at 5 s", #world.drops, 0)
    advance(1.1)
    sort(w.bot)
    eq("dropped at 6.1 s", #world.drops, 1)
    check("the orphan only", world.drops[1] and world.drops[1].item == w.items[1])
    check("the other stays carried", w.bot.raw.pockets[1] == w.items[2])
end)

scenario("an untracked pocket item is never dropped", function()
    load_mod()
    local w = gather_world(1)
    local own = new_item("Own wrench", { hull = w.hull })
    pick_up(w.bot, own, false) -- the bot's own gear: never a cleanup item
    collect(w.bot, w.tasks[1])
    remove_task(w.bot, w.tasks[1])
    think_for(20)
    eq("only the tracked orphan dropped", #world.drops, 1)
    check("the tracked one", world.drops[1] and world.drops[1].item == w.items[1])
    check("own wrench kept", world.raw[own].owner == w.bot.c)
end)

scenario("a dead bot's batch is forgotten without dropping", function()
    load_mod()
    local w = gather_world(1)
    collect(w.bot, w.tasks[1])
    w.bot.raw.IsDead = true
    think_for(10)
    eq("no drop", #world.drops, 0)
    eq("state forgotten", state(w.bot), nil)
end)

scenario("a throwing engine read is a no-op, logged once", function()
    load_mod()
    local w = gather_world(2)
    w.bot.raw.broken.IsBot = true
    for _ = 1, 3 do
        local value, n = priority(w.bot, w.tasks[1])
        eq("vanilla priority", value, LOOSE)
        eq("no override", n, 0)
        check("Act not held off", act(w.tasks[1]) == false)
        eq("Equip unchanged", w.tasks[1].move.Equip, true)
        advance(1)
    end
    eq("GetPriority error logged once", count_printed("error (logged once) in GetPriority"), 1)
    eq("Act error logged once", count_printed("error (logged once) in MoveItem.Act"), 1)
    eq("no state", next(ProperCleanup.bots), nil)
    w.bot.raw.broken.IsBot = nil
    world.clock_fails = true
    advance(3)
    eq("clock error in the think hook logged once", count_printed("error (logged once) in think: "), 1)
    check("names the cause", printed("Timer.GetTime failed"))
    local _, n = priority(w.bot, w.tasks[1])
    eq("priority still answers with a stopped clock", n, 0)
    world.clock_fails = false
    world.paused_fails = true
    local before = ProperCleanup.mod_time
    advance(1)
    check("unreadable pause flag counts as not paused", ProperCleanup.mod_time > before + 0.5)
    eq("pause flag error logged once", count_printed("Cannot access field Paused"), 1)
end)

scenario("an unreadable pocket check counts as fitting", function()
    load_mod()
    local w = gather_world(2)
    w.bot.raw.broken.IsAnySlotAvailable = true
    local held = collect(w.bot, w.tasks[1])
    eq("Equip cleared", w.tasks[1].move.Equip, false)
    check("held off", held)
    advance(0.5)
    local values = sort(w.bot)
    near("carried lowered", values[w.tasks[1]], 0.5)
    eq("loose still gatherable", values[w.tasks[2]], LOOSE)
    eq("phase", phase(w.bot), "gather")
    eq("logged once", count_printed("IsAnySlotAvailable"), 1)
end)

scenario("an error whose text carries a stack traceback is logged once, first line only", function()
    load_mod()
    -- MoonSharp appends "stack traceback: ..." to the message, different for each call path.
    ProperCleanup.log_error("IsOwnedBy", "boom\nstack traceback:\n\tpath one")
    ProperCleanup.log_error("IsOwnedBy", "boom\r\nstack traceback:\n\tpath two")
    eq("logged once", count_printed("IsOwnedBy: boom"), 1)
    eq("no traceback in the log", count_printed("stack traceback"), 0)
    eq("counted once", ProperCleanup.count.errors, 1)
end)

local function round_end()
    world.hooks.roundEnd["ProperCleanup.roundEnd"]()
end

scenario("roundEnd drops a carried batch on the bot's own sub, never in an outpost or outside", function()
    for _, case in ipairs({ { sub = "own", drops = 2 }, { sub = "outpost", drops = 0 }, { sub = "none", drops = 0 },
        { sub = "unreadable", drops = 0 } }) do
        load_mod()
        local hull = new_hull()
        local box = new_container("Toolbox", { X = 300, Y = 0 })
        local bot = new_bot({ hull = hull, sub = case.sub == "unreadable" and "own" or case.sub })
        local gear = new_item("Own wrench", { hull = hull })
        pick_up(bot, gear, false)
        local t1 = new_task(bot, new_item("Ammo", { hull = hull, pos = { X = 20, Y = 0 } }), { container = box })
        local t2 = new_task(bot, new_item("Tape", { hull = hull, pos = { X = 40, Y = 0 } }), { container = box })
        new_task(bot, new_item("Ore", { hull = hull, pos = { X = 60, Y = 0 } }), { container = box })
        collect(bot, t1)
        collect(bot, t2)
        advance(0.5)
        sort(bot) -- both carried items were seen just now: round end drops them anyway
        if case.sub == "unreadable" then bot.raw.broken.Submarine = true end
        round_end()
        eq(case.sub .. ": drops", #world.drops, case.drops)
        eq(case.sub .. ": forgotten", next(ProperCleanup.bots), nil)
        check(case.sub .. ": own gear kept", world.raw[gear].owner == bot.c)
        if case.drops > 0 then
            check(case.sub .. ": logged", printed("Bot dropped Ammo: the round ended."))
        else
            eq(case.sub .. ": batch left in the pockets", #bot.raw.pockets, 3)
        end
    end
    eq("unreadable submarine logged once", count_printed("error (logged once) in Submarine"), 1)
end)

scenario("roundEnd forgets every bot even when the release fails", function()
    load_mod()
    local w = gather_world(1)
    collect(w.bot, w.tasks[1])
    ProperCleanup.round_end = function() error("release failed") end
    round_end()
    eq("forgotten", next(ProperCleanup.bots), nil)
    eq("logged once", count_printed("error (logged once) in roundEnd: "), 1)
end)

scenario("without debug only the load line is logged; debug adds the events", function()
    load_mod()
    local w = gather_world(2)
    collect(w.bot, w.tasks[1])
    collect(w.bot, w.tasks[2])
    advance(2.5)
    sort(w.bot)
    put_away(w.bot, w.tasks[1])
    put_away(w.bot, w.tasks[2])
    advance(1)
    think_for(1.2)
    eq("a whole batch, only the load line", #world.printed, 1)
    load_mod()
    command("debug", "on")
    w = gather_world(2)
    collect(w.bot, w.tasks[1])
    check("pick-up line says where it landed", printed("picked up Item 1 (in a pocket), carrying 1."))
    collect(w.bot, w.tasks[2])
    advance(2.5)
    sort(w.bot)
    check("phase change with reason", printed("storing 2 item(s), nothing left to gather."))
    check("route", printed("route: Item 1 -> Toolbox, Item 2 -> Toolbox"))
    command("debug", "off")
    local before = #world.printed
    put_away(w.bot, w.tasks[1])
    put_away(w.bot, w.tasks[2])
    think_for(1.2)
    eq("quiet again", #world.printed, before)
end)

scenario("the status lists version, switch, patches, counters and bots", function()
    load_mod()
    local w = gather_world(2)
    collect(w.bot, w.tasks[1])
    advance(0.5)
    sort(w.bot)
    command()
    check("version and switch", printed("v" .. ProperCleanup.VERSION .. ": batching on, debug off"))
    check("GetPriority patch", printed("patch GetPriority: on"))
    check("MoveItem patch", printed("patch MoveItemAct: on"))
    check("register status", printed("patch register_move_item: on"))
    check("objective manager registered", printed("patch register_objective_manager: on"))
    local counts = {}
    for _, line in ipairs(world.printed) do
        if line:find("counts: ", 1, true) then
            for name, n in line:gmatch("([%a_]+) (%d+)") do counts[name] = tonumber(n) end
        end
    end
    for _, name in ipairs(ProperCleanup.COUNTERS) do
        check("counter " .. name .. " listed and counted", type(counts[name]) == "number"
            and counts[name] == ProperCleanup.count[name], tostring(counts[name]))
    end
    eq("one pick-up held", counts.held, 1)
    eq("one Equip cleared", counts.equip_cleared, 1)
    eq("one carried item lowered", counts.lowered, 1)
    eq("nothing raised while gathering", counts.raised, 0)
    check("bot line", printed("bot Bot: gather, carrying 1 (1 kinds)"))
    command("bogus")
    check("usage", printed("usage: propercleanup [on | off | debug on | debug off | perf | perf on | perf off]"))
    command("off")
    command()
    check("off shown", printed("batching off, debug off"))
    check("no bots", printed("no bot is batching"))
end)

scenario("a failed patch is reported and the other one still installs", function()
    load_mod({ patch_fails = { [PRIORITY] = true } })
    check("logged", printed("could not patch Barotrauma.AIObjectiveCleanupItem.GetPriority"))
    check("Act patched", world.patches[ACT] ~= nil)
    command()
    check("status shows the failure", printed("patch GetPriority: FAILED: ") and printed("method 'GetPriority' not found"))
    check("status shows the other on", printed("patch MoveItemAct: on"))
end)

scenario("two bots keep separate batches", function()
    load_mod()
    local hull = new_hull()
    local box = new_container("Toolbox", { X = 300, Y = 0 })
    local a, b = new_bot({ hull = hull, name = "A" }), new_bot({ hull = hull, name = "B" })
    local ta = new_task(a, new_item("Wrench", { hull = hull }), { container = box })
    local tb = new_task(b, new_item("Pliers", { hull = hull }), { container = box })
    local tb2 = new_task(b, new_item("Tape", { hull = hull }), { container = box })
    collect(a, ta)
    collect(b, tb)
    advance(1)
    sort(a)
    sort(b)
    advance(1.5)
    sort(a)
    eq("A storing", phase(a), "store")
    eq("B still gathering (it still sees tape)", (function() sort(b); return phase(b) end)(), "gather")
    eq("A carries one", carrying(a), 1)
    eq("B carries one", carrying(b), 1)
    near("B's tape is gatherable", (priority(b, tb2)), LOOSE)
end)

-- Pause, player control and incapacity: the mod clock ---------------------------------------------

scenario("a 7 s pause mid-gather drops nothing and keeps the phase", function()
    load_mod()
    local w = gather_world(4)
    collect(w.bot, w.tasks[1])
    collect(w.bot, w.tasks[2])
    collect(w.bot, w.tasks[3])
    advance(0.5)
    sort(w.bot)
    pause(7) -- console open: game time and the think hook run, the AI does not
    eq("nothing dropped during the pause", #world.drops, 0)
    eq("still gathering", phase(w.bot), "gather")
    eq("still carrying 3", carrying(w.bot), 3)
    sort(w.bot)
    eq("nothing dropped by the first sort after unpausing", #world.drops, 0)
    eq("still gathering after unpausing", phase(w.bot), "gather")
end)

scenario("a pause does not use up the settle timer", function()
    load_mod()
    local w = gather_world(1)
    collect(w.bot, w.tasks[1])
    advance(1)
    sort(w.bot)
    pause(7)
    sort(w.bot)
    eq("gathering: only 1 s of game time passed", phase(w.bot), "gather")
    advance(1.1)
    sort(w.bot)
    eq("storing after 2.1 s of game time", phase(w.bot), "store")
end)

scenario("the orphan drop still fires after 6 s of unpaused time", function()
    load_mod()
    local w = gather_world(1)
    collect(w.bot, w.tasks[1])
    remove_task(w.bot, w.tasks[1]) -- the cleanup task is really gone
    pause(10)
    eq("not dropped while paused", #world.drops, 0)
    advance(5.5)
    eq("not dropped after 5.5 s unpaused", #world.drops, 0)
    advance(1)
    eq("dropped after 6.5 s unpaused", #world.drops, 1)
end)

scenario("one long frame moves the mod clock by at most 0.5 s", function()
    load_mod()
    local w = gather_world(1)
    collect(w.bot, w.tasks[1])
    remove_task(w.bot, w.tasks[1])
    advance(0.1)
    local before = ProperCleanup.mod_time
    world.time = world.time + 10 -- a 10 s hitch, one think call
    world.hooks.think["ProperCleanup.think"]()
    near("clamped step", ProperCleanup.mod_time - before, 0.5)
    eq("nothing dropped", #world.drops, 0)
end)

scenario("a character a player takes over drops nothing and is forgotten", function()
    load_mod()
    local w = gather_world(3)
    collect(w.bot, w.tasks[1])
    collect(w.bot, w.tasks[2])
    advance(0.5)
    sort(w.bot)
    w.bot.raw.IsBot = false -- Character.Controlled: IsBot false, the AI stops
    advance(7)
    eq("nothing dropped", #world.drops, 0)
    eq("forgotten", state(w.bot), nil)
    eq("items stay with the character", #w.bot.raw.pockets, 2)
    local _, n = priority(w.bot, w.tasks[1])
    eq("no override while player-controlled", n, 0)
end)

scenario("an incapacitated bot drops nothing for 10 s and resumes normally", function()
    load_mod()
    -- health_stun is CharacterHealth.Stun (a real stun: Character.Stun reads it too).
    for _, field in ipairs({ "IsUnconscious", "IsIncapacitated", "health_stun" }) do
        local w = gather_world(2)
        collect(w.bot, w.tasks[1])
        advance(0.5)
        sort(w.bot)
        w.bot.raw[field] = field == "health_stun" and 3 or true
        advance(10) -- the AI does not run: no sorts, only the think hook
        eq(field .. ": nothing dropped", #world.drops, 0)
        eq(field .. ": still carrying", carrying(w.bot), 1)
        eq(field .. ": still gathering", phase(w.bot), "gather")
        w.bot.raw[field] = field == "health_stun" and 0 or false
        local values = sort(w.bot)
        near(field .. ": carried lowered again", values[w.tasks[1]], 0.5)
        eq(field .. ": loose gatherable", values[w.tasks[2]], LOOSE)
        remove_task(w.bot, w.tasks[2])
        advance(1)
        sort(w.bot)
        eq(field .. ": gathering 1 s later", phase(w.bot), "gather")
        advance(1.1)
        sort(w.bot)
        eq(field .. ": storing after the settle time", phase(w.bot), "store")
        put_away(w.bot, w.tasks[1])
        advance(1.2)
    end
    eq("never dropped", #world.drops, 0)
end)

scenario("a bot that gets up after 10 s still holds its batch before the first sort", function()
    load_mod()
    local w = gather_world(3)
    collect(w.bot, w.tasks[1])
    collect(w.bot, w.tasks[2])
    advance(0.5)
    sort(w.bot)
    w.bot.raw.IsUnconscious = true
    advance(10) -- no sorts while down: the bot's sort timer is frozen with its AI
    w.bot.raw.IsUnconscious = false
    check("the first Act after getting up is still held off", act(w.tasks[1]) == true)
    eq("still gathering", phase(w.bot), "gather")
    eq("nothing dropped", #world.drops, 0)
end)

scenario("two carried items survive 10 s down, a think sweep and the next sort", function()
    load_mod()
    local w = gather_world(3)
    collect(w.bot, w.tasks[1])
    collect(w.bot, w.tasks[2])
    advance(0.5)
    sort(w.bot)
    w.bot.raw.IsUnconscious = true
    advance(10)
    w.bot.raw.IsUnconscious = false
    advance(1.1) -- a think tick sweeps before any sort
    eq("nothing dropped by the sweep", #world.drops, 0)
    eq("still carrying both", carrying(w.bot), 2)
    local values = sort(w.bot)
    near("first carried lowered again", values[w.tasks[1]], 0.5)
    near("second carried lowered again", values[w.tasks[2]], 0.5)
    eq("nothing dropped after the sort", #world.drops, 0)
end)

scenario("the timers still run when the think hook never fires", function()
    load_mod()
    local w = gather_world(1)
    collect(w.bot, w.tasks[1])
    sort(w.bot)
    eq("gathering at first", phase(w.bot), "gather")
    for _ = 1, 8 do
        world.time = world.time + 1 -- time passes with no think tick: only the sorts advance the clock
        sort(w.bot)
    end
    eq("the settle timer still ends the batch", phase(w.bot), "store")
    eq("nothing dropped", #world.drops, 0)
end)

-- Only items first seen loose are batch items --------------------------------------------------------

scenario("a top-level cleanup objective sorted while the loop is current stays vanilla", function()
    load_mod()
    local w = gather_world(2)
    -- A fuel rod the bot holds for HumanAIController.StoreItem: a top-level AIObjectiveCleanupItem, not a
    -- child of the loop. SortObjectives runs its GetPriority while CurrentObjective is still the loop.
    local rod = new_item("Fuel rod", { hull = w.hull })
    pick_up(w.bot, rod, false)
    local top = new_task(w.bot, rod, { container = w.box })
    remove_task(w.bot, top) -- not in the loop
    collect(w.bot, w.tasks[1])
    collect(w.bot, w.tasks[2])
    local stored = false
    for _ = 1, 12 do
        advance(1)
        local value, n = priority(w.bot, top)
        eq("top-level objective not re-prioritised", n, 0)
        eq("top-level objective at vanilla", value, CARRIED)
        sort(w.bot)
        check("rod never tracked", state(w.bot) == nil or state(w.bot).carried[world.raw[rod].ID] == nil)
        if phase(w.bot) == "store" then
            for _, t in ipairs({ w.tasks[1], w.tasks[2] }) do
                if world.raw[t.item].owner == w.bot.c then put_away(w.bot, t) end
            end
            stored = true
        end
    end
    check("the batch was stored", stored)
    eq("back to gather once the real batch is stored", phase(w.bot), "gather")
    eq("rod never dropped", #world.drops, 0)
    check("rod still held", world.raw[rod].owner == w.bot.c)
    check("its Act is not held", act(top) == false)
    eq("its Equip is unchanged", top.move.Equip, true)
end)

scenario("an item carried before batching was switched on is left to vanilla", function()
    load_mod()
    local w = gather_world(2)
    command("off")
    collect(w.bot, w.tasks[1]) -- vanilla pick-up, into the hands
    pick_up(w.bot, w.items[2], false) -- and one already in a pocket
    command("on")
    advance(0.5)
    local values, overrides = sort(w.bot)
    eq("no override", overrides, 0)
    eq("hand item at vanilla", values[w.tasks[1]], CARRIED)
    eq("pocket item at vanilla", values[w.tasks[2]], CARRIED)
    check("hand item's Act not held", act(w.tasks[1]) == false)
    check("pocket item's Act not held", act(w.tasks[2]) == false)
    eq("not tracked", carrying(w.bot), 0)
    advance(10)
    eq("never dropped", #world.drops, 0)
end)

-- Batch size, Act hold, guards -----------------------------------------------------------------------

scenario("a stack counts as one kind: 10 identical items plus 3 others are one batch", function()
    load_mod()
    local hull = new_hull()
    local box = new_container("Ammo shelf", { X = 300, Y = 0 })
    local bot = new_bot({ hull = hull, pockets = 6 })
    local tasks = {}
    for i = 1, 10 do
        tasks[#tasks + 1] = new_task(bot, new_item("Round " .. i, { hull = hull, kind = "rifleround" }), { container = box })
    end
    for _, kind in ipairs({ "wrench", "bandage", "ore" }) do
        tasks[#tasks + 1] = new_task(bot, new_item(kind, { hull = hull, kind = kind }), { container = box })
    end
    for _, task in ipairs(tasks) do
        collect(bot, task)
        advance(0.3)
        sort(bot)
        eq("gathering while kinds < 8", phase(bot), "gather")
    end
    eq("13 items carried", carrying(bot), 13)
    advance(2.1)
    sort(bot)
    eq("one batch, ended by the settle timer", phase(bot), "store")
    eq("one batch counted", ProperCleanup.count.batches, 1)
end)

scenario("eight kinds end the batch", function()
    load_mod()
    local w = gather_world(9, { pockets = 9 })
    for i = 1, 8 do collect(w.bot, w.tasks[i]) end
    sort(w.bot)
    eq("storing at 8 kinds", phase(w.bot), "store")
end)

scenario("MoveItem.Act holds nothing without a recent priority callback", function()
    load_mod({ patch_fails = { [PRIORITY] = true } })
    local w = gather_world(2)
    check("broken priority patch: not held", collect(w.bot, w.tasks[1]) == false)
    eq("broken priority patch: Equip unchanged", w.tasks[1].move.Equip, true)
    eq("broken priority patch: nothing tracked", carrying(w.bot), 0)
    advance(8) -- a long walk to the cabinet
    eq("broken priority patch: nothing dropped", #world.drops, 0)
    load_mod()
    w = gather_world(2)
    priority(w.bot, w.tasks[1])
    check("first Act not held", act(w.tasks[1]) == false)
    pick_up(w.bot, w.items[1], pickup_equip(w.tasks[1]))
    advance(3.5) -- the loop stopped sorting
    check("priority callback 3.5 s ago: not held", act(w.tasks[1]) == false)
    priority(w.bot, w.tasks[1])
    check("priority callback just ran: held", act(w.tasks[1]) == true)
end)

scenario("a removed item is never dropped", function()
    load_mod()
    local w = gather_world(1)
    collect(w.bot, w.tasks[1])
    world.raw[w.items[1]].Removed = true
    remove_task(w.bot, w.tasks[1])
    advance(7)
    eq("no Drop on a removed item", #world.drops, 0)
    eq("no drop line", count_printed("dropped Item 1"), 0)
    eq("forgotten", carrying(w.bot), 0)
end)

scenario("another order as current objective is untouched", function()
    load_mod()
    local hull = new_hull()
    local bot = new_bot({ hull = hull })
    local repair = { __type = "Barotrauma.AIObjectiveRepairItems" }
    bot.manager.orders[repair] = true
    bot.manager.CurrentObjective = repair -- an order, but not the cleanup loop
    local task = new_task(bot, new_item("Wrench", { hull = hull }), {})
    check("not held", collect(bot, task) == false)
    eq("Equip unchanged", task.move.Equip, true)
    eq("no override", select(2, priority(bot, task)), 0)
    eq("no state", next(ProperCleanup.bots), nil)
end)

-- The bot's own supplies ----------------------------------------------------------------------------

scenario("a loose item of a kind the bot already holds is left to vanilla, and its own stay", function()
    load_mod()
    local hull = new_hull()
    local box = new_container("Cabinet", { X = 300, Y = 0 })
    local bot = new_bot({ hull = hull })
    local own = {}
    for i = 1, 2 do
        own[i] = new_item("Bandage", { hull = hull, kind = "bandage" })
        pick_up(bot, own[i], false) -- the bot's own supplies, stacked in one pocket slot
    end
    local wrench = new_task(bot, new_item("Wrench", { hull = hull, pos = { X = 30, Y = 0 } }), { container = box })
    local bandage = new_task(bot, new_item("Bandage", { hull = hull, pos = { X = 60, Y = 0 }, kind = "bandage" }),
        { container = box })
    local bandage_id = world.raw[bandage.item].ID
    local wrench_tracked, held_while_carrying = false, false
    run_loop(bot, 12, 0.5, function()
        local s = state(bot)
        if s ~= nil and s.carried[world.raw[wrench.item].ID] ~= nil then wrench_tracked = true end
        check("the loose bandage is never tracked", s == nil or s.carried[bandage_id] == nil)
        eq("its Equip is untouched", bandage.move.Equip, true)
        if phase(bot) == "gather" and carrying(bot) > 0 and world.raw[bandage.item].owner == nil then
            near("not gatherable while the wrench is carried", bandage.cleanup.Priority, 0.25)
            held_while_carrying = true
        end
    end)
    check("the wrench was gathered", wrench_tracked)
    check("the bandage was held while the wrench was carried", held_while_carrying)
    check("vanilla put the loose bandage away in the end", world.raw[bandage.item].owner == nil and #bot.tasks == 0)
    for i = 1, 2 do check("own bandage " .. i .. " still in a pocket", world.raw[own[i]].owner == bot.c) end
    eq("the game never had to switch Equip back on", world.equip_switched, nil)
end)

scenario("two loose items of one kind, none owned before, are both batch items", function()
    load_mod()
    local w = gather_world(0)
    local a = new_task(w.bot, new_item("Bandage", { hull = w.hull, pos = { X = 20, Y = 0 }, kind = "bandage" }),
        { container = w.box })
    local b = new_task(w.bot, new_item("Bandage", { hull = w.hull, pos = { X = 40, Y = 0 }, kind = "bandage" }),
        { container = w.box })
    priority(w.bot, a)
    check("first Act not held", act(a) == false)
    pick_up(w.bot, a.item, pickup_equip(a))
    -- The other bandage is sorted after the pick-up, before the first one's next Act tracks it.
    advance(1.1)
    eq("the second still gatherable", (priority(w.bot, b)), LOOSE)
    check("the first is held once tracked", act(a) == true)
    check("the second is held too", collect(w.bot, b) == true)
    eq("both tracked", carrying(w.bot), 2)
    eq("both stacked in one pocket slot", #w.bot.raw.pockets, 2)
    eq("both Equip cleared", tostring(a.move.Equip) .. tostring(b.move.Equip), "falsefalse")
end)

scenario("own supplies are judged from the inventory at the time, not from an earlier sighting", function()
    load_mod()
    local w = gather_world(2)
    local bandage = new_task(w.bot, new_item("Bandage", { hull = w.hull, pos = { X = 60, Y = 0 }, kind = "bandage" }),
        { container = w.box })
    eq("seen loose, gatherable", (priority(w.bot, bandage)), LOOSE)
    local own = new_item("Bandage", { hull = w.hull, kind = "bandage" })
    pick_up(w.bot, own, false) -- the bot gets a bandage of its own
    advance(1.1)
    pick_up(w.bot, bandage.item, false) -- lands in the same pocket slot
    local value, n = priority(w.bot, bandage)
    eq("vanilla carried priority", value, CARRIED)
    eq("no override", n, 0)
    eq("not tracked", carrying(w.bot), 0)
    check("its Act is not held", act(bandage) == false)
    put_away(w.bot, bandage)
    check("own bandage still in a pocket", world.raw[own].owner == w.bot.c)
end)

-- At the put-away: own items that joined a batch item's pocket slot after the pick-up decision.

local function is_stored(item)
    for _, stored in ipairs(world.stored) do
        if stored == item then return true end
    end
    return false
end

local function bandage_task(w, x)
    return new_task(w.bot, new_item("Bandage", { hull = w.hull, pos = { X = x, Y = 0 }, kind = "bandage" }),
        { container = w.box })
end

scenario("R1: an own item that arrives during the walk stays when the gathered one is put away", function()
    load_mod()
    local w = gather_world(0)
    local bandage = bandage_task(w, 60)
    priority(w.bot, bandage)
    check("first Act not held", act(bandage) == false)
    eq("the pick-up step is built with Equip off", bandage.get_equip, false)
    local own = new_item("Bandage", { hull = w.hull, kind = "bandage" })
    pick_up(w.bot, own, false) -- the bot gets a bandage of its own during the walk
    advance(1.1)
    priority(w.bot, bandage)
    act(bandage)
    pick_up(w.bot, bandage.item, pickup_equip(bandage))
    eq("stacked in one pocket slot", #w.bot.raw.pockets, 2)
    run_loop(w.bot, 12, 0.5)
    check("own bandage still in a pocket", world.raw[own].owner == w.bot.c)
    check("gathered bandage in the cabinet", is_stored(bandage.item))
end)

scenario("R2: an own item that stacks onto a pocketed batch item stays when it is put away", function()
    load_mod()
    local w = gather_world(1)
    local bandage = bandage_task(w, 60)
    collect(w.bot, w.tasks[1])
    collect(w.bot, bandage)
    local own = new_item("Bandage", { hull = w.hull, kind = "bandage" })
    pick_up(w.bot, own, false) -- stacks onto the gathered bandage
    run_loop(w.bot, 12, 0.5)
    check("own bandage still in a pocket", world.raw[own].owner == w.bot.c)
    check("gathered bandage in the cabinet", is_stored(bandage.item))
    check("the other batch item in the cabinet", is_stored(w.items[1]))
end)

scenario("an own item that arrives after the put-away step was built stays too", function()
    load_mod()
    local w = gather_world(1)
    local bandage = bandage_task(w, 60)
    collect(w.bot, w.tasks[1])
    collect(w.bot, bandage)
    advance(2.5)
    sort(w.bot)
    eq("storing", phase(w.bot), "store")
    check("put-away step runs", act(bandage) == false)
    local contain = bandage.move_raw.ContainObjective
    -- The game does not run MoveItem.Act (or its patch) again while the contain step exists
    -- (AIObjective.TryComplete), so the step must already be built to move one item.
    check("the contain step is built to move one item", contain ~= nil and contain.MoveWholeStack == false)
    local own = new_item("Bandage", { hull = w.hull, kind = "bandage" })
    pick_up(w.bot, own, false) -- arrives during the walk to the cabinet; no further Act runs
    put_away(w.bot, bandage)
    check("own bandage still in a pocket", world.raw[own].owner == w.bot.c)
    check("gathered bandage in the cabinet", is_stored(bandage.item))
end)

scenario("R1 for an item vanilla already pockets (Equip off): the own one stays", function()
    load_mod()
    local w = gather_world(0)
    local pill = new_task(w.bot, new_item("Pill", { hull = w.hull, pos = { X = 60, Y = 0 }, kind = "pill" }),
        { container = w.box, equip = false })
    priority(w.bot, pill)
    check("first Act not held", act(pill) == false)
    eq("the pick-up step is built with Equip off", pill.get_equip, false)
    local own = new_item("Pill", { hull = w.hull, kind = "pill" })
    pick_up(w.bot, own, false) -- the bot gets a pill of its own during the walk
    advance(1.1)
    priority(w.bot, pill)
    act(pill)
    pick_up(w.bot, pill.item, pickup_equip(pill))
    run_loop(w.bot, 12, 0.5)
    check("own pill still in a pocket", world.raw[own].owner == w.bot.c)
    check("gathered pill in the cabinet", is_stored(pill.item))
end)

scenario("a gathered stack is put away one item at a time, and all of it", function()
    load_mod()
    local w = gather_world(0)
    local tasks = {}
    for i = 1, 5 do
        tasks[i] = bandage_task(w, 10 * i)
        collect(w.bot, tasks[i])
    end
    eq("five carried", carrying(w.bot), 5)
    advance(2.5)
    sort(w.bot)
    eq("storing", phase(w.bot), "store")
    check("put-away step runs", act(tasks[1]) == false)
    eq("TakeWholeStack cleared", tasks[1].move_raw.TakeWholeStack, false)
    put_away(w.bot, tasks[1])
    eq("one item stored by one put", #world.stored, 1)
    run_loop(w.bot, 20, 0.5)
    eq("all five stored in the end", #world.stored, 5)
    eq("pockets empty", #w.bot.raw.pockets, 0)
    advance(11)
    sort(w.bot)
    eq("no steered marks left once the batch is gone", next(state(w.bot).steered), nil)
end)

scenario("an unreadable inventory at the put-away moves one item at a time", function()
    load_mod()
    local w = gather_world(0)
    local a, b = bandage_task(w, 20), bandage_task(w, 40)
    collect(w.bot, a)
    collect(w.bot, b)
    advance(2.5)
    sort(w.bot)
    eq("storing", phase(w.bot), "store")
    w.bot.raw.broken.AllItems = true
    check("put-away step runs", act(a) == false)
    eq("TakeWholeStack cleared", a.move_raw.TakeWholeStack, false)
    put_away(w.bot, a)
    eq("one item stored", #world.stored, 1)
    eq("the other still in a pocket", #w.bot.raw.pockets, 1)
end)

scenario("an item put away a moment ago is never pulled back out of the cabinet", function()
    for _, how in ipairs({ "off", "round end" }) do
        load_mod()
        local w = gather_world(2)
        collect(w.bot, w.tasks[1])
        collect(w.bot, w.tasks[2])
        advance(2.5)
        sort(w.bot)
        eq(how .. ": storing", phase(w.bot), "store")
        advance(1.6) -- no sorts: both unseen for 1.6 s; the think sweeps keep them, still owned
        put_away(w.bot, w.tasks[1]) -- stored; the record keeps it until the next sweep
        check(how .. ": still on the record", state(w.bot).carried[world.raw[w.items[1]].ID] ~= nil)
        if how == "off" then command("off") else round_end() end
        check(how .. ": still in the cabinet", is_stored(w.items[1]))
        eq(how .. ": only the carried one dropped", #world.drops, 1)
        check(how .. ": the carried one", world.drops[1] and world.drops[1].item == w.items[2])
    end
end)

-- Left to vanilla (not batched) because the bot holds its own items of the kind: they can still land in the
-- same pocket slot, so they are put away one item at a time too.

-- A bot with `own` items of `kind` in a pocket and `loose` ones on the floor, each with a task.
local function own_and_loose(kind, own, loose, equip)
    local w = gather_world(0)
    w.own, w.loose, w.loose_items = {}, {}, {}
    for i = 1, own do
        w.own[i] = new_item(kind, { hull = w.hull, kind = kind })
        pick_up(w.bot, w.own[i], false)
    end
    for i = 1, loose do
        w.loose_items[i] = new_item(kind, { hull = w.hull, pos = { X = 40, Y = 0 }, kind = kind })
        w.loose[i] = new_task(w.bot, w.loose_items[i], { container = w.box, equip = equip })
    end
    return w
end

local function check_only_loose_stored(label, w)
    for i, item in ipairs(w.loose_items) do check(label .. ": loose " .. i .. " in the cabinet", is_stored(item)) end
    for i, item in ipairs(w.own) do
        check(label .. ": own " .. i .. " still in a pocket", world.raw[item].owner == w.bot.c)
    end
end

scenario("own supplies stay when a loose item of their kind is put away", function()
    for _, case in ipairs({ { "shotgunshell", false }, { "bandage", true } }) do -- pocket only; held in the hands
        load_mod()
        local kind = case[1]
        local w = own_and_loose(kind, 6, 1, case[2])
        run_loop(w.bot, 10, 0.5)
        check_only_loose_stored(kind, w)
        eq(kind .. ": never tracked as a batch", ProperCleanup.count.batches, 0)
    end
end)

scenario("own items stay when a dropped stack of their kind is put away", function()
    for _, case in ipairs({ { "bandage", true }, { "shotgunshell", false } }) do
        load_mod()
        local w = own_and_loose(case[1], 2, 4, case[2])
        world.raw[w.loose_items[1]].dropped_stack = w.loose_items
        run_loop(w.bot, 15, 0.5)
        check_only_loose_stored(case[1], w)
        eq(case[1] .. ": pockets hold only the bot's own", #w.bot.raw.pockets, 2)
    end
end)

scenario("own ammunition stays next to a batch, and the batch is still gathered whole", function()
    load_mod()
    local w = own_and_loose("shotgunshell", 6, 1, false)
    local others = {}
    for i = 1, 3 do
        others[i] = new_item("Part " .. i, { hull = w.hull, pos = { X = 10 * i, Y = 0 } })
        new_task(w.bot, others[i], { container = w.box })
    end
    local most = 0
    run_loop(w.bot, 20, 0.5, function() most = math.max(most, carrying(w.bot)) end)
    eq("the three others were one batch", most, 3)
    for i = 1, 3 do check("part " .. i .. " stored", is_stored(others[i])) end
    check_only_loose_stored("shell", w)
end)

scenario("a stack member with no cleanup task is dropped to be tidied again, not kept", function()
    for _, own in ipairs({ 2, 0 }) do
        load_mod()
        local label = "own " .. own
        local w = own_and_loose("shotgunshell", own, 4, false)
        world.raw[w.loose_items[1]].dropped_stack = w.loose_items
        remove_task(w.bot, w.loose[4]) -- past the game's limit of about 100 tasks
        run_loop(w.bot, 20, 0.5)
        for i = 1, 3 do check(label .. ": loose " .. i .. " stored", is_stored(w.loose_items[i])) end
        eq(label .. ": one drop", #world.drops, 1)
        check(label .. ": the one with no task", world.drops[1] and world.drops[1].item == w.loose_items[4])
        for _, item in ipairs(w.own) do check(label .. ": own stays", world.raw[item].owner == w.bot.c) end
        new_task(w.bot, w.loose_items[4], { container = w.box, equip = false }) -- a target again
        run_loop(w.bot, 10, 0.5)
        check_only_loose_stored(label, w)
    end
end)

scenario("a task-less stack member does not split the rest of its stack from the batch", function()
    load_mod()
    local w = own_and_loose("shotgunshell", 0, 4, false)
    world.raw[w.loose_items[1]].dropped_stack = w.loose_items
    remove_task(w.bot, w.loose[4])
    sort(w.bot)
    act(w.loose[1])
    pick_up(w.bot, w.loose_items[1], false)
    advance(1.1)
    sort(w.bot)
    eq("the three with a task are one batch", carrying(w.bot), 3)
end)

scenario("a sort between two think checks already knows what came along with the target", function()
    load_mod()
    local w = own_and_loose("shotgunshell", 0, 4, false)
    world.raw[w.loose_items[1]].dropped_stack = w.loose_items
    remove_task(w.bot, w.loose[4])
    sort(w.bot)
    advance(0.1) -- a think check
    advance(0.6)
    sort(w.bot)
    act(w.loose[1])
    advance(0.45) -- the next one
    pick_up(w.bot, w.loose_items[1], false)
    advance(0.6) -- the inventory scan is due again, the think check is not
    sort(w.bot)
    eq("one batch", carrying(w.bot), 3)
end)

scenario("a stack is still known after a long or interrupted walk to it", function()
    for _, case in ipairs({ "long walk", "stun" }) do
        load_mod()
        local w = own_and_loose("shotgunshell", 2, 2, false)
        world.raw[w.loose_items[1]].dropped_stack = w.loose_items
        remove_task(w.bot, w.loose[2])
        sort(w.bot)
        act(w.loose[1])
        if case == "stun" then
            w.bot.raw.health_stun = 3
            think_for(10)
            w.bot.raw.health_stun = 0
            think_for(1.5)
        else
            for _ = 1, 10 do
                advance(1)
                sort(w.bot)
            end
        end
        pick_up(w.bot, w.loose_items[1], false)
        run_loop(w.bot, 10, 0.5)
        eq(case .. ": the one with no task is dropped", #world.drops, 1)
    end
end)

scenario("a task-less stack member: down, off, round end, loaded, taken away or never picked up", function()
    for _, case in ipairs({ "down", "off", "off, loaded", "round end", "loaded", "put elsewhere", "not picked up" }) do
        load_mod()
        local w = own_and_loose("shotgunshell", 2, 2, false)
        local stray = w.loose_items[2]
        world.raw[w.loose_items[1]].dropped_stack = w.loose_items
        remove_task(w.bot, w.loose[2])
        sort(w.bot)
        act(w.loose[1])
        if case == "not picked up" then
            -- Another bot takes the target; this one later arms itself with the other round.
            world.raw[w.loose_items[1]].dropped_stack = nil
            pick_up(new_bot({ hull = w.hull }), w.loose_items[1], false)
            remove_task(w.bot, w.loose[1])
            think_for(8)
            pick_up(w.bot, stray, false)
            take_out(w.loose_items[1])
            pick_up(w.bot, w.loose_items[1], false)
        else
            pick_up(w.bot, w.loose_items[1], false)
        end
        local want = 0
        if case == "down" then
            sort(w.bot)
            w.bot.raw.health_stun = 3
            think_for(10)
            w.bot.raw.health_stun = 0
            think_for(1.5) -- up again, before its next sort
        elseif case == "off, loaded" then
            advance(2)
            sort(w.bot)
            world.raw[stray].Container = { ID = new_id() }
            command("off")
        elseif case == "off" then
            advance(2)
            sort(w.bot)
            command("off")
            want = 1
        elseif case == "round end" then
            round_end()
            want = 2
        elseif case == "loaded" then
            sort(w.bot)
            world.raw[stray].Container = { ID = new_id() } -- in a weapon the bot holds
            think_for(10)
            check("loaded: not dropped", world.raw[stray].owner == w.bot.c)
            want = 1 -- the target: its task is not sorted in think_for
        elseif case == "put elsewhere" then
            sort(w.bot)
            take_out(stray)
            take_out(w.loose_items[1])
            think_for(10)
        else
            think_for(10)
        end
        eq(case .. ": drops", #world.drops, want)
        for _, item in ipairs(w.own) do check(case .. ": own stays", world.raw[item].owner == w.bot.c) end
    end
end)

-- The order stops being current (combat, finding safety): the game drops every carried item that has a task
-- (AIObjectiveCleanupItems.OnDeselected). resume() makes it current again.
local function interrupt(bot)
    bot.manager.CurrentObjective = { __type = "Barotrauma.AIObjectiveCombat" }
    for _, task in ipairs(bot.tasks) do
        if world.raw[task.item].owner == bot.c then task.item.Drop(bot.c) end
    end
end

local function resume(bot) bot.manager.CurrentObjective = bot.loop end

scenario("a weapon or mask the bot takes for itself after an interruption is not dropped", function()
    for _, own in ipairs({ 0, 1 }) do
        for _, delay in ipairs({ 0.3, 3 }) do
            load_mod()
            local label = "walking to it, own " .. own .. ", " .. delay .. " s"
            local w = own_and_loose("revolver", own, 1, true)
            sort(w.bot)
            act(w.loose[1])
            interrupt(w.bot)
            advance(delay)
            pick_up(w.bot, w.loose_items[1], true)
            advance(15)
            eq(label, #world.drops, 0)
        end
        load_mod()
        local w = own_and_loose("revolver", own, 1, true)
        sort(w.bot)
        act(w.loose[1])
        pick_up(w.bot, w.loose_items[1], pickup_equip(w.loose[1]))
        advance(1.2)
        sort(w.bot)
        interrupt(w.bot)
        eq("carrying it, own " .. own .. ": the game drops it", #world.drops, 1)
        advance(0.3)
        pick_up(w.bot, w.loose_items[1], true)
        advance(15)
        eq("carrying it, own " .. own .. ": kept once taken back", #world.drops, 1)
    end
end)

scenario("a stack is noted when the first step of an order runs before any sort, or long after one", function()
    for _, case in ipairs({ "new order", "after an interruption" }) do
        for _, own in ipairs({ 2, 0 }) do
            load_mod()
            local w = own_and_loose("shotgunshell", own, 4, false)
            world.raw[w.loose_items[1]].dropped_stack = w.loose_items
            remove_task(w.bot, w.loose[4])
            if case ~= "new order" then
                sort(w.bot)
                interrupt(w.bot)
                advance(8)
                resume(w.bot)
            end
            act(w.loose[1])
            advance(0.1)
            pick_up(w.bot, w.loose_items[1], pickup_equip(w.loose[1]))
            run_loop(w.bot, 20, 0.5)
            check(case .. ", own " .. own .. ": the one with no task is not kept", world.raw[w.loose_items[4]].owner == nil)
            for i = 1, 3 do check(case .. ": loose " .. i .. " stored", is_stored(w.loose_items[i])) end
            for _, item in ipairs(w.own) do check(case .. ": own stays", world.raw[item].owner == w.bot.c) end
        end
    end
end)

scenario("a stack picked up just before an interruption leaves nothing in the pocket", function()
    load_mod()
    local w = own_and_loose("shotgunshell", 2, 4, false)
    world.raw[w.loose_items[1]].dropped_stack = w.loose_items
    remove_task(w.bot, w.loose[4])
    sort(w.bot)
    act(w.loose[1])
    advance(0.2)
    pick_up(w.bot, w.loose_items[1], false)
    advance(0.1)
    interrupt(w.bot)
    advance(8)
    for i = 1, 4 do check("loose " .. i .. " not kept", world.raw[w.loose_items[i]].owner == nil) end
    for _, item in ipairs(w.own) do check("own stays", world.raw[item].owner == w.bot.c) end
end)

scenario("unreadable stack or container: nothing of the bot's is dropped, one line logged", function()
    load_mod()
    local w = own_and_loose("shotgunshell", 2, 2, false)
    world.raw[w.loose_items[1]].dropped_stack = w.loose_items
    world.raw[w.loose_items[1]].GetStackedItems = function() error("no stack") end
    run_loop(w.bot, 15, 0.5)
    check_only_loose_stored("stack", w)
    eq("stack: one line", count_printed("error (logged once) in GetStackedItems"), 1)
    load_mod()
    w = own_and_loose("shotgunshell", 2, 1, false)
    world.raw[w.loose_items[1]].container_broken = true
    sort(w.bot)
    act(w.loose[1])
    pick_up(w.bot, w.loose_items[1], false)
    remove_task(w.bot, w.loose[1])
    think_for(10)
    eq("container: no drop", #world.drops, 0)
    eq("container: one line", count_printed("error (logged once) in Container"), 1)
end)

scenario("a loose item of an own kind whose task is given up is dropped, the bot's own are not", function()
    load_mod()
    local w = own_and_loose("shotgunshell", 2, 1, false)
    sort(w.bot)
    act(w.loose[1])
    pick_up(w.bot, w.loose_items[1], false)
    advance(1)
    sort(w.bot)
    remove_task(w.bot, w.loose[1]) -- no cabinet has room
    think_for(7)
    eq("one drop", #world.drops, 1)
    check("the loose one", world.drops[1] and world.drops[1].item == w.loose_items[1])
end)

scenario("a diving suit of a kind the bot wears is never taken off it", function()
    load_mod()
    local w = gather_world(0)
    pick_up(w.bot, new_item("Suit", { hull = w.hull, big = true, kind = "suit" }), true)
    local loose = new_task(w.bot, new_item("Suit", { hull = w.hull, big = true, kind = "suit" }), { container = w.box })
    sort(w.bot)
    act(loose)
    pick_up(w.bot, loose.item, true)
    sort(w.bot)
    remove_task(w.bot, loose)
    think_for(10)
    eq("nothing dropped", #world.drops, 0)
end)

scenario("a loose round is batched once the bot has used up its own", function()
    load_mod()
    local w = own_and_loose("shotgunshell", 1, 1, false)
    local id = world.raw[w.loose_items[1]].ID
    sort(w.bot)
    eq("left out of batches at first", state(w.bot).seen_loose[id], nil)
    take_out(w.own[1]) -- fired
    advance(1.1)
    sort(w.bot)
    check("no longer left out", state(w.bot).seen_loose[id] ~= nil)
    check("held as a batch item", collect(w.bot, w.loose[1]) == true)
    eq("tracked", carrying(w.bot), 1)
end)

scenario("own ammunition stays after a long walk, a stun, a restart, or with no recent sort", function()
    for _, case in ipairs({ "long walk", "stun", "off and on", "no recent sort" }) do
        load_mod()
        local w = own_and_loose("shotgunshell", 6, 1, false)
        local task = w.loose[1]
        priority(w.bot, task)
        check(case .. ": first Act not held", act(task) == false)
        eq(case .. ": a loose stack is still picked up whole", task.move_raw.TakeWholeStack, true)
        pick_up(w.bot, task.item, pickup_equip(task))
        if case == "long walk" then
            for _ = 1, 15 do
                advance(1)
                sort(w.bot)
            end
        elseif case == "stun" then
            w.bot.raw.health_stun = 3
            advance(15)
            w.bot.raw.health_stun = 0
        elseif case == "off and on" then
            command("off")
            command("on")
            sort(w.bot)
        else
            advance(5)
        end
        check(case .. ": put-away step runs", act(task) == false)
        put_away(w.bot, task)
        check_only_loose_stored(case, w)
    end
end)

scenario("an unreadable inventory leaves the item to vanilla", function()
    load_mod()
    local w = gather_world(2)
    w.bot.raw.broken.AllItems = true
    check("not held", collect(w.bot, w.tasks[1]) == false)
    eq("Equip untouched", w.tasks[1].move.Equip, true)
    advance(0.5)
    local values, overrides = sort(w.bot)
    eq("no override", overrides, 0)
    eq("carried at vanilla", values[w.tasks[1]], CARRIED)
    eq("not tracked", carrying(w.bot), 0)
    eq("logged once", count_printed("error (logged once) in Inventory.AllItems"), 1)
end)

-- On, off and round end ------------------------------------------------------------------------------

scenario("propercleanup on when already on changes nothing", function()
    load_mod()
    local w = gather_world(3)
    collect(w.bot, w.tasks[1])
    collect(w.bot, w.tasks[2])
    remove_task(w.bot, w.tasks[1]) -- its task is gone: the orphan drop is due in 6 s
    advance(0.5)
    sort(w.bot)
    local before = state(w.bot)
    command("on")
    command("on")
    eq("says so twice", count_printed("batching is already on."), 2)
    eq("no switch line", count_printed("batching on."), 0)
    check("the same record", state(w.bot) == before)
    eq("still carrying both", carrying(w.bot), 2)
    eq("nothing dropped", #world.drops, 0)
    think_for(6)
    eq("the orphan is still dropped on time", #world.drops, 1)
    check("the orphan only", world.drops[1] and world.drops[1].item == w.items[1])
end)

scenario("propercleanup off drops what has no task, leaves the rest to vanilla, then is inert", function()
    load_mod()
    local w = gather_world(3)
    collect(w.bot, w.tasks[1])
    collect(w.bot, w.tasks[2])
    remove_task(w.bot, w.tasks[1]) -- its task is gone: awaiting the orphan drop
    for _ = 1, 3 do
        advance(1)
        sort(w.bot)
    end
    advance(1.2) -- the other item was seen 1.2 s ago: its task still exists
    command("off")
    eq("one drop", #world.drops, 1)
    check("the item with no task", world.drops[1] and world.drops[1].item == w.items[1])
    check("logged", printed("Bot dropped Item 1: batching was switched off."))
    check("the other stays with the bot for vanilla", world.raw[w.items[2]].owner == w.bot.c)
    check("switched off", printed("batching off."))
    eq("state forgotten", next(ProperCleanup.bots), nil)
    command("off")
    check("already off said", printed("batching is already off."))
    think_for(10)
    eq("inert: no more drops", #world.drops, 1)
    local _, n = priority(w.bot, w.tasks[2])
    eq("inert: no override", n, 0)
end)

scenario("propercleanup off drops nothing from a character a player just took over", function()
    load_mod()
    local w = gather_world(2)
    collect(w.bot, w.tasks[1])
    remove_task(w.bot, w.tasks[1]) -- unseen from here on
    advance(2.5)
    sort(w.bot)
    w.bot.raw.IsBot = false -- a player takes over; the think hook has not forgotten the bot yet
    command("off")
    eq("nothing dropped", #world.drops, 0)
    eq("forgotten", next(ProperCleanup.bots), nil)
end)

-- Incapacity -------------------------------------------------------------------------------------------

scenario("a ragdolled bot is active, a stunned one is down", function()
    load_mod()
    local w = gather_world(1)
    collect(w.bot, w.tasks[1])
    remove_task(w.bot, w.tasks[1]) -- orphaned
    w.bot.raw.ragdolled = true
    eq("Character.Stun reads 1 while ragdolled", w.bot.c.Stun, 1)
    think_for(6.5)
    eq("ragdolled: its AI runs, the orphan is dropped on time", #world.drops, 1)
    load_mod()
    w = gather_world(1)
    collect(w.bot, w.tasks[1])
    remove_task(w.bot, w.tasks[1])
    w.bot.raw.health_stun = 3
    think_for(10)
    eq("stunned: down, nothing dropped", #world.drops, 0)
    eq("stunned: still carrying", carrying(w.bot), 1)
end)

-- Route: pinned cabinets, priorities, positions ---------------------------------------------------------

scenario("storing pins each item's routed cabinet once, never while gathering, never without one", function()
    load_mod()
    local hull = new_hull()
    local bot = new_bot({ hull = hull })
    local near_cab = new_container("Near cabinet", { X = 300, Y = 0 })
    local far_cab = new_container("Far cabinet", { X = 900, Y = 0 })
    local other = new_container("Other cabinet", { X = 1300, Y = 0 })
    local a = new_task(bot, new_item("Wrench", { hull = hull, pos = { X = 10, Y = 0 } }), { container = near_cab })
    local b = new_task(bot, new_item("Ammo", { hull = hull, pos = { X = 20, Y = 0 } }), { container = far_cab })
    local u = new_task(bot, new_item("Mystery", { hull = hull, pos = { X = 30, Y = 0 } }), {})
    local writes = 0
    for _, task in ipairs({ a, b, u }) do
        local mt = getmetatable(task.cleanup)
        local write = mt.__newindex
        mt.__newindex = function(t, key, value)
            if key == "PreferredContainer" then writes = writes + 1 end
            write(t, key, value)
        end
    end
    for _, task in ipairs({ a, b, u }) do collect(bot, task) end
    advance(1)
    sort(bot)
    eq("no pin while gathering", writes, 0)
    advance(1.5)
    sort(bot)
    eq("storing", phase(bot), "store")
    local pin_a, pin_b = a.cleanup_raw.PreferredContainer, b.cleanup_raw.PreferredContainer
    check("first item pinned to its routed cabinet", pin_a ~= nil and pin_a.Item.ID == near_cab.ID)
    check("second item pinned to its routed cabinet", pin_b ~= nil and pin_b.Item.ID == far_cab.ID)
    eq("no pin without a known destination", u.cleanup_raw.PreferredContainer, nil)
    for _ = 1, 3 do
        advance(1)
        sort(bot)
    end
    eq("pinned once per item", writes, 2)
    -- The bot stands at the far end; vanilla resets the ammo's objective and would pick the cabinet
    -- nearest to it.
    bot.raw.x = 1250
    eq("the re-pick uses the pinned cabinet", reset_task(bot, b, { near_cab, far_cab, other }), far_cab)
    eq("an unpinned item re-picks from where the bot stands", reset_task(bot, u, { near_cab, far_cab, other }), other)
end)

scenario("store priorities stay distinct along the route, down to the floor", function()
    load_mod()
    local hull = new_hull()
    local bot = new_bot({ hull = hull })
    local cab_a = new_container("Cabinet A", { X = 300, Y = 0 })
    local cab_b = new_container("Cabinet B", { X = -500, Y = 0 })
    local kinds = { "wrench", "bandage", "ore" }
    local tasks = {}
    for i = 1, 25 do
        local kind = kinds[(i - 1) % 3 + 1]
        tasks[i] = new_task(bot, new_item(kind .. " " .. i, { hull = hull, pos = { X = 10, Y = 0 }, kind = kind }),
            { container = (i % 2 == 0) and cab_a or cab_b })
    end
    for _, task in ipairs(tasks) do collect(bot, task) end
    eq("25 carried", carrying(bot), 25)
    advance(2.5)
    sort(bot)
    eq("storing", phase(bot), "store")
    advance(1)
    local values = sort(bot)
    local s = state(bot)
    local by_rank = {}
    for _, task in ipairs(tasks) do
        local entry = s.carried[world.raw[task.item].ID]
        by_rank[entry.rank + 1] = task
    end
    for rank = 1, 25 do
        local value = values[by_rank[rank]]
        check("rank " .. rank .. " between 59 and 60", value > 59 and value < 60, tostring(value))
        if rank > 1 then
            check("rank " .. rank .. " below rank " .. (rank - 1), value < values[by_rank[rank - 1]],
                tostring(value) .. " vs " .. tostring(values[by_rank[rank - 1]]))
        end
    end
    s.next_rank = 1000 -- far down a long route
    local late = new_task(bot, new_item("Tape", { hull = hull, pos = { X = 10, Y = 0 } }), { container = cab_a })
    collect(bot, late)
    advance(0.5)
    near("past rank 850 the floor holds", (priority(bot, late)), 59.05)
end)

scenario("the route measures every distance when it is built, on a moving submarine", function()
    load_mod()
    command("debug", "on")
    local hull = new_hull()
    local bot = new_bot({ hull = hull })
    local cab_a = new_container("Cabinet A", { X = -400, Y = 0 })
    local cab_b = new_container("Cabinet B", { X = 300, Y = 0 })
    collect(bot, new_task(bot, new_item("Ammo", { hull = hull, pos = { X = 10, Y = 0 } }), { container = cab_a }))
    collect(bot, new_task(bot, new_item("Wrench", { hull = hull, pos = { X = 20, Y = 0 } }), { container = cab_b }))
    world.ox = -2000 -- the sub moved since the cabinets were seen: every world position shifts
    advance(2.5)
    sort(bot)
    eq("storing", phase(bot), "store")
    check("nearest cabinet first by the positions now", printed("route: Wrench -> Cabinet B, Ammo -> Cabinet A"))
end)

scenario("a destination whose position cannot be read goes last", function()
    load_mod()
    command("debug", "on")
    local hull = new_hull()
    local bot = new_bot({ hull = hull })
    local cab_a = new_container("Cabinet A", { X = 900, Y = 0 })
    local cab_b = new_container("Cabinet B", { X = 300, Y = 0 })
    collect(bot, new_task(bot, new_item("Ammo", { hull = hull, pos = { X = 10, Y = 0 } }), { container = cab_a }))
    collect(bot, new_task(bot, new_item("Wrench", { hull = hull, pos = { X = 20, Y = 0 } }), { container = cab_b }))
    cab_b.position_fails = true
    advance(2.5)
    sort(bot)
    check("listed last as unknown", printed("route: Ammo -> Cabinet A, Wrench -> unknown container"))
    eq("logged once", count_printed("error (logged once) in TargetContainer.WorldPosition"), 1)
end)

-- Guards -------------------------------------------------------------------------------------------------

scenario("a near loose item vanilla scores 0 never holds the gather open", function()
    load_mod()
    local w = gather_world(1)
    local unwanted = new_task(w.bot, new_item("Flare", { hull = w.hull, pos = { X = 40, Y = 0 } }),
        { container = w.box, vanilla = 0 })
    collect(w.bot, w.tasks[1])
    advance(1)
    local values = sort(w.bot)
    eq("stays 0 while carrying", values[unwanted], 0)
    eq("gathering after 1 s", phase(w.bot), "gather")
    advance(1.1)
    values = sort(w.bot)
    eq("storing after the settle time", phase(w.bot), "store")
    eq("still 0", values[unwanted], 0)
end)

scenario("a carried batch item vanilla scores 0 stays 0 in both phases", function()
    load_mod()
    local w = gather_world(2)
    collect(w.bot, w.tasks[1])
    collect(w.bot, w.tasks[2])
    w.tasks[1].vanilla = 0
    advance(0.5)
    local value, n = priority(w.bot, w.tasks[1])
    eq("gather: stays 0", value, 0)
    eq("gather: no override", n, 0)
    advance(2)
    sort(w.bot)
    eq("storing", phase(w.bot), "store")
    advance(0.5)
    value, n = priority(w.bot, w.tasks[1])
    eq("store: stays 0", value, 0)
    eq("store: no override", n, 0)
    check("store: the other is raised", (priority(w.bot, w.tasks[2])) > CARRIED)
end)

scenario("a MoveItem that is not a cleanup item's put-away step is untouched", function()
    for _, source in ipairs({ "none", { __type = "Barotrauma.AIObjectiveLoadItem" } }) do
        load_mod()
        local label = source == "none" and "no SourceObjective" or "another objective"
        local w = gather_world(1)
        local foreign = new_task(w.bot, new_item("Fuel rod", { hull = w.hull, pos = { X = 40, Y = 0 } }),
            { container = w.box, source = source })
        remove_task(w.bot, foreign) -- not one of the loop's children
        check(label .. ": not held", act(foreign) == false)
        eq(label .. ": no state", next(ProperCleanup.bots), nil)
        sort(w.bot) -- the priority callback has run for this bot
        check(label .. ": not held after a sort", act(foreign) == false)
        eq(label .. ": Equip untouched", foreign.move.Equip, true)
        local id = world.raw[foreign.item].ID
        check(label .. ": never seen loose", state(w.bot).seen_loose[id] == nil)
        pick_up(w.bot, foreign.item, true)
        check(label .. ": not held once carried", act(foreign) == false)
        eq(label .. ": not tracked", carrying(w.bot), 0)
    end
end)

scenario("a removed bot is forgotten without dropping anything", function()
    load_mod()
    local w = gather_world(1)
    collect(w.bot, w.tasks[1])
    remove_task(w.bot, w.tasks[1])
    w.bot.raw.Removed = true
    think_for(10)
    eq("no drop", #world.drops, 0)
    eq("forgotten", state(w.bot), nil)
end)

scenario("a character state that cannot be read keeps the batch, logged once", function()
    load_mod()
    local w = gather_world(2)
    collect(w.bot, w.tasks[1])
    advance(0.5)
    sort(w.bot)
    w.bot.raw.broken.IsDead = true -- only the think hook runs from here
    think_for(3)
    check("record kept", state(w.bot) ~= nil)
    eq("still carrying", carrying(w.bot), 1)
    eq("nothing dropped", #world.drops, 0)
    eq("logged once", count_printed("error (logged once) in character: "), 1)
end)

scenario("a loose sighting expires after 10 s unseen: owned later, the item stays vanilla", function()
    load_mod()
    local w = gather_world(2)
    sort(w.bot) -- both seen loose
    remove_task(w.bot, w.tasks[2]) -- no more sightings of the second
    think_for(11)
    pick_up(w.bot, w.items[2], false) -- in the bot's pocket for another reason
    w.bot.tasks[#w.bot.tasks + 1] = w.tasks[2]
    local value, n = priority(w.bot, w.tasks[2])
    eq("vanilla carried priority", value, CARRIED)
    eq("no override", n, 0)
    eq("not tracked", carrying(w.bot), 0)
    check("its Act is not held", act(w.tasks[2]) == false)
end)

scenario("an item another bot carries is never this bot's, and cannot hold its gather open", function()
    load_mod()
    local hull = new_hull()
    local box = new_container("Toolbox", { X = 300, Y = 0 })
    local a, b = new_bot({ hull = hull, name = "A" }), new_bot({ hull = hull, name = "B" })
    local mine = new_task(a, new_item("Wrench", { hull = hull, pos = { X = 20, Y = 0 } }), { container = box })
    local pliers = new_item("Pliers", { hull = hull, pos = { X = 40, Y = 0 } })
    local listed = new_task(a, pliers, { container = box }) -- A's loop still lists it
    collect(a, mine)
    collect(b, new_task(b, pliers, { container = box })) -- B gathers it first
    local id = world.raw[pliers].ID
    for _ = 1, 3 do
        advance(0.5)
        local values = sort(a)
        sort(b)
        check("never raised by A", values[listed] <= LOOSE, tostring(values[listed]))
        check("never tracked by A", state(a).carried[id] == nil)
    end
    check("B carries it", state(b).carried[id] ~= nil)
    eq("A still gathering while its task lists it", phase(a), "gather")
    remove_task(a, listed) -- vanilla abandons A's task: the item is in another inventory
    advance(1)
    sort(a)
    eq("A gathering 1 s later", phase(a), "gather")
    advance(1.1)
    sort(a)
    eq("A storing after the settle time", phase(a), "store")
    check("never tracked by A", state(a).carried[id] == nil)
    check("B still carries it", world.raw[pliers].owner == b.c)
end)

scenario("timing is off by default and records nothing", function()
    load_mod()
    local w = gather_world(2)
    collect(w.bot, w.tasks[1])
    advance(1)
    sort(w.bot)
    eq("off", ProperCleanup.perf.on, false)
    eq("no steps recorded", next(ProperCleanup.perf.sections), nil)
    eq("no frames counted", ProperCleanup.perf.frames, 0)
end)

scenario("propercleanup perf on times the callbacks and the report lists them", function()
    load_mod()
    command("perf", "on")
    check("says so", printed("timing on."))
    local w = gather_world(3)
    collect(w.bot, w.tasks[1])
    advance(1)
    local values = sort(w.bot)
    near("behaviour unchanged: carried lowered", values[w.tasks[1]], 0.5)
    local sections = ProperCleanup.perf.sections
    check("priority callback timed", sections["GetPriority callback"] ~= nil and sections["GetPriority callback"].calls >= 3)
    check("move callback timed", sections["MoveItem.Act callback"] ~= nil)
    check("think hook timed", sections["think hook"] ~= nil)
    check("order check timed", sections["  order check"] ~= nil)
    check("frames counted", ProperCleanup.perf.frames >= 10)
    command("perf")
    check("report header", printed("timing on for"))
    check("report lists the priority callback", printed("GetPriority callback: "))
    check("report lists frames", printed("frames: "))
    command("perf", "off")
    local calls = sections["GetPriority callback"].calls
    sort(w.bot)
    eq("nothing recorded once off", sections["GetPriority callback"].calls, calls)
    command("perf", "on")
    eq("on again starts from zero", next(ProperCleanup.perf.sections), nil)
end)

-- The scenario below swaps os.clock for a fake one, so the reported numbers are exact.
-- luacheck: push ignore 122
scenario("the timing report gives the right numbers", function()
    load_mod()
    local real_clock, fake = os.clock, 100
    os.clock = function() return fake end
    local ok, err = pcall(function()
        command("perf", "on")
        local started = ProperCleanup.perf_begin()
        eq("begin returns the clock", started, 100)
        fake = 100.010
        ProperCleanup.perf_end("step", started, true) -- 10 ms, a callback
        started = ProperCleanup.perf_begin()
        fake = 100.040
        ProperCleanup.perf_end("step", started, true) -- 30 ms, a callback
        started = ProperCleanup.perf_begin()
        fake = 100.045
        ProperCleanup.perf_end("  inner", started) -- 5 ms inside a callback: not added to the frame
        local step = ProperCleanup.perf.sections["step"]
        eq("calls", step.calls, 2)
        near("total", step.total, 0.040)
        near("max", step.max, 0.030)
        near("frame sum counts callbacks only, once each", ProperCleanup.perf.frame, 0.040)
        ProperCleanup.perf_frame()
        near("worst frame in ms", ProperCleanup.perf.max_frame, 40)
        eq("frame closed", ProperCleanup.perf.frame, 0)
        fake = 110
        command("perf")
        check("header", printed("timing on for 10 s"))
        check("step line", printed("step: 2 calls (0/s), total 40 ms, avg 20.000 ms, max 30.0 ms"))
        check("inner line", printed("  inner: 1 calls (0/s), total 5 ms, avg 5.000 ms, max 5.0 ms"))
        check("frames line", printed("frames: 1, worst 40.0 ms of mod time, 1 at 16 ms or more, 0 at 50 ms or more, "
            .. "0 at 100 ms or more"))
        command("perf", "off")
        fake = 200
        command("perf")
        check("the span stops at perf off", printed("timing off for 10 s"))
    end)
    os.clock = real_clock
    if not ok then error(err, 0) end
end)
-- luacheck: pop

-- Advanced AI (KAIO) 3.7.0's Auto gives and takes back the order itself. A stand-in, written from how it
-- behaves with its own batching off, not from its code: Auto keeps the job while an item lies on the floor, else only while its
-- clean-up module's BatchActive() is true. Taking the order back makes the game drop every carried item
-- that has a task (AIObjectiveCleanupItems.OnDeselected).
local ADVANCED_AI_MODULE = "SBAI.Server.Modules.CleaningAdditions"

local function with_advanced_ai(module, fn)
    local real_require, required = require, {}
    require = function(name)
        required[#required + 1] = name
        if name == ADVANCED_AI_MODULE and module ~= nil then return module end
        error("module '" .. name .. "' not found")
    end
    local ok, err = pcall(fn, required)
    require, SBAI = real_require, nil
    if not ok then error(err, 0) end
end

local function auto_plan(bot, items, module)
    if bot.manager.CurrentObjective ~= bot.loop then return end
    for _, item in ipairs(items) do
        local it = world.raw[item]
        local stored = false
        for _, other in ipairs(world.stored) do stored = stored or other == item end
        if it.owner == nil and not stored then return end
    end
    if module.BatchActive() then return end
    bot.manager.orders[bot.loop] = nil
    bot.manager.CurrentObjective = { __type = "Barotrauma.AIObjectiveIdle" }
    for _, task in ipairs(copy(bot.tasks)) do
        if world.raw[task.item].owner == bot.c then task.item.Drop(bot.c) end
    end
    bot.tasks = {}
end

scenario("Advanced AI's Auto keeps the order until the whole batch is put away", function()
    local module = { BatchActive = function() return false end }
    with_advanced_ai(module, function()
        load_mod()
        SBAI = {} -- Advanced AI loads after this mod
        local w = gather_world(4)
        run_loop(w.bot, 15, 0.5, function() auto_plan(w.bot, w.items, module) end)
        eq("items the game dropped", #world.drops, 0)
        eq("items stored", #world.stored, 4)
        think_for(2)
        eq("no batch claimed once all is stored", module.BatchActive(), false)
        check("then Auto takes the order back", w.bot.manager.CurrentObjective ~= w.bot.loop)
    end)
end)

scenario("the Advanced AI hook keeps its own answer and ends with 'off'", function()
    local own = false
    local module = { BatchActive = function() return own end }
    with_advanced_ai(module, function(required)
        load_mod()
        SBAI = {}
        local w = gather_world(2)
        collect(w.bot, w.tasks[1])
        collect(w.bot, w.tasks[2])
        eq("claimed while carrying", module.BatchActive(), true)
        eq("hooked once", #required, 1)
        eq("status says so", ProperCleanup.patches.AdvancedAI, "on")
        eq("nothing logged but the load line", #world.printed, 1)
        command("off")
        eq("not claimed when switched off", module.BatchActive(), false)
        own = true
        eq("its own batch still counts", module.BatchActive(), true)
    end)
end)

scenario("Advanced AI's Auto keeps the order for a single item, asked right after its pick-up", function()
    local module = { BatchActive = function() return false end }
    with_advanced_ai(module, function()
        load_mod()
        SBAI = {}
        local w = gather_world(1)
        sort(w.bot)
        act(w.tasks[1])
        eq("no claim while the item is still loose", module.BatchActive(), false)
        pick_up(w.bot, w.items[1], pickup_equip(w.tasks[1]))
        eq("not tracked yet", carrying(w.bot), 0)
        eq("claimed at once", module.BatchActive(), true)
        run_loop(w.bot, 8, 0.5, function() auto_plan(w.bot, w.items, module) end)
        eq("items the game dropped", #world.drops, 0)
        eq("items stored", #world.stored, 1)
        eq("claim gone once stored", module.BatchActive(), false)
    end)
end)

scenario("the Advanced AI claim counts a batch item that was picked up without this mod's steering", function()
    local module = { BatchActive = function() return false end }
    with_advanced_ai(module, function()
        load_mod()
        SBAI = {}
        local w = gather_world(3)
        collect(w.bot, w.tasks[1]) -- installs the hook
        take_out(w.items[1])
        remove_task(w.bot, w.tasks[1])
        advance(1.5) -- the think hook forgets it
        sort(w.bot) -- the other two are seen loose
        eq("no claim with nothing carried", module.BatchActive(), false)
        pick_up(w.bot, w.items[2], false)
        priority(w.bot, w.tasks[2])
        eq("tracked", carrying(w.bot), 1)
        eq("never steered", state(w.bot).steered[w.items[2].ID], nil)
        eq("claimed", module.BatchActive(), true)
    end)
end)

scenario("Advanced AI's Auto lets a bot put a whole dropped stack of an own kind away", function()
    local module = { BatchActive = function() return false end }
    with_advanced_ai(module, function()
        load_mod()
        SBAI = {}
        local w = gather_world(0)
        local own = new_item("Shell", { hull = w.hull, kind = "shell" })
        pick_up(w.bot, own, false)
        local loose = {}
        for i = 1, 4 do
            loose[i] = new_item("Shell", { hull = w.hull, pos = { X = 40, Y = 0 }, kind = "shell" })
            new_task(w.bot, loose[i], { container = w.box, equip = false })
        end
        world.raw[loose[1]].dropped_stack = loose
        run_loop(w.bot, 10, 0.5, function() auto_plan(w.bot, loose, module) end)
        eq("items the game dropped", #world.drops, 0)
        eq("items stored", #world.stored, 4)
        check("the bot's own stays", world.raw[own].owner == w.bot.c)
        eq("claim gone once stored", module.BatchActive(), false)
        check("then Auto takes the order back", w.bot.manager.CurrentObjective ~= w.bot.loop)
    end)
end)

scenario("the Advanced AI claim for an own-kind item ends when its cleanup task is gone", function()
    local module = { BatchActive = function() return false end }
    with_advanced_ai(module, function()
        load_mod()
        SBAI = {}
        local w = gather_world(0)
        pick_up(w.bot, new_item("Shell", { hull = w.hull, kind = "shell" }), false)
        local task = new_task(w.bot, new_item("Shell", { hull = w.hull, pos = { X = 40, Y = 0 }, kind = "shell" }),
            { container = w.box, equip = false })
        priority(w.bot, task)
        act(task)
        eq("no claim while loose", module.BatchActive(), false)
        pick_up(w.bot, task.item, false)
        eq("claimed once picked up", module.BatchActive(), true)
        w.bot.raw.health_stun = 3
        think_for(10)
        eq("still claimed while the bot is down", module.BatchActive(), true)
        w.bot.raw.health_stun = 0
        think_for(1.5)
        eq("still claimed once it is up again, before its next sort", module.BatchActive(), true)
        for _ = 1, 10 do
            advance(1)
            sort(w.bot)
        end
        eq("still claimed on a long walk", module.BatchActive(), true)
        remove_task(w.bot, task)
        think_for(7)
        eq("not claimed without a task", module.BatchActive(), false)
        eq("dropped to be tidied again", #world.drops, 1)
    end)
end)

scenario("the Advanced AI claim ends at round end and when a player takes the bot", function()
    for _, ending in ipairs({ "round end", "player control" }) do
        local module = { BatchActive = function() return false end }
        with_advanced_ai(module, function()
            load_mod()
            SBAI = {}
            local w = gather_world(2)
            collect(w.bot, w.tasks[1])
            eq("claimed before " .. ending, module.BatchActive(), true)
            if ending == "round end" then
                world.hooks.roundEnd["ProperCleanup.roundEnd"]()
            else
                w.bot.raw.IsBot = false
                think_for(1.5)
            end
            eq("not claimed after " .. ending, module.BatchActive(), false)
        end)
    end
end)

scenario("without Advanced AI nothing is hooked and nothing is logged", function()
    with_advanced_ai(nil, function(required)
        load_mod()
        local w = gather_world(1)
        collect(w.bot, w.tasks[1])
        eq("require not called", #required, 0)
        eq("batching", carrying(w.bot), 1)
        eq("only the load line", #world.printed, 1)
    end)
end)

scenario("Advanced AI without BatchActive: batching as before, and one line logged", function()
    -- The function renamed or not a function, the module not a table, the module gone (require raises).
    for _, module in ipairs({ { IsBatchActive = print }, { BatchActive = 1 }, true, "gone" }) do
        local before = type(module) == "table" and module.BatchActive or nil
        if module == "gone" then module = nil end
        with_advanced_ai(module, function(required)
            load_mod()
            SBAI = {}
            local w = gather_world(4)
            run_loop(w.bot, 15, 0.5)
            eq("items stored", #world.stored, 4)
            eq("one batch", ProperCleanup.count.batches, 1)
            eq("no errors", ProperCleanup.count.errors, 0)
            eq("looked up once", #required, 1)
            eq("one line", count_printed("BatchActive function was not found"), 1)
            eq("no other line but the load line", #world.printed, 2)
            if type(module) == "table" then eq("module left alone", module.BatchActive, before) end
        end)
    end
end)

-- Runner ------------------------------------------------------------------------------------------

for _, s in ipairs(scenarios) do
    current = s.name
    local ok, err = xpcall(s.fn, debug.traceback)
    if not ok then
        failed = failed + 1
        real_print("ERROR [" .. current .. "] " .. tostring(err))
    end
end

print = real_print
for _, name in ipairs(stub_globals) do _G[name] = nil end
ProperCleanup = nil
print(string.format("%d passed, %d failed", passed, failed))
if failed > 0 then os.exit(1) end
