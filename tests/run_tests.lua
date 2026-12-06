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
--     already in one; items of one kind (prefab identifier) stack in one slot; crates and suits never
--     fit a pocket.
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

local function new_character(opts)
    opts = opts or {}
    local pos = opts.pos or { X = 0, Y = 0 }
    local c = { ID = new_id(), Name = opts.name or "Bot", IsBot = opts.bot ~= false, IsHuman = opts.human ~= false,
        IsDead = opts.dead == true, Removed = false, IsUnconscious = false, IsIncapacitated = false, Stun = 0,
        hull = opts.hull, x = pos.X, y = pos.Y, pockets = {}, hands = {}, slots = opts.pockets or 6, broken = {} }
    local proxy
    local inventory = {
        IsAnySlotAvailable = function(item)
            if c.broken.IsAnySlotAvailable then error("NullReferenceException: IsAnySlotAvailable") end
            return pocket_fits(c, item)
        end,
    }
    proxy = setmetatable({}, {
        __index = function(_, key)
            if c.broken[key] then error("Cannot access field " .. key .. " of userdata<Barotrauma.Character>") end
            if key == "CurrentHull" then return c.hull and { ID = c.hull.ID } or nil end
            if key == "WorldPosition" then return { X = c.x, Y = c.y } end
            if key == "Inventory" then return inventory end
            if key == "HeldItems" then
                local list, i = copy(c.hands), 0
                return function()
                    i = i + 1
                    return list[i]
                end
            end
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
    it.IsOwnedBy = function(character) return it.owner ~= nil and it.owner == character end
    it.Drop = function(character)
        world.drops[#world.drops + 1] = { item = proxy, by = character }
        take_out(proxy)
    end
    proxy = setmetatable({}, {
        __index = function(_, key)
            if key == "CurrentHull" then return it.hull and { ID = it.hull.ID } or nil end
            if key == "WorldPosition" then return { X = it.x, Y = it.y } end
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
    return { ID = new_id(), Name = name, x = pos.X, y = pos.Y }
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
local function new_task(bot, item, opts)
    opts = opts or {}
    local cleanup_raw = { __type = CLEANUP, character = bot.c, item = item, objectiveManager = bot.manager,
        SourceObjective = nil, Priority = 0 }
    local cleanup = setmetatable({}, {
        __index = cleanup_raw,
        __newindex = function(_, key, value)
            if key ~= "Priority" then error("the mod must not write CleanupItem." .. tostring(key)) end
            cleanup_raw.Priority = value
        end,
    })
    local move_raw = { __type = MOVE, character = bot.c, TargetItem = item, SourceObjective = cleanup,
        objectiveManager = bot.manager, Equip = opts.equip ~= false, container = opts.container }
    local move = setmetatable({}, {
        __index = function(_, key)
            if key == "TargetContainer" then
                local ct = move_raw.container
                if ct == nil then return nil end
                return { Item = { ID = ct.ID, Name = ct.Name, WorldPosition = { X = ct.x, Y = ct.y } } }
            end
            return move_raw[key]
        end,
        __newindex = function(_, key, value)
            if key ~= "Equip" then error("the mod must not write MoveItem." .. tostring(key)) end
            move_raw.Equip = value
        end,
    })
    local task = { item = item, cleanup = cleanup, move = move, vanilla = opts.vanilla }
    bot.tasks[#bot.tasks + 1] = task
    return task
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

-- One MoveItem.Act frame. Returns true when the mod skipped the original.
local function act(task)
    local _, overrides, prevented = call_patched(ACT, task.move, function() world.acts = world.acts + 1 end)
    eq("Act callback returns nothing", overrides, 0)
    return prevented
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
        c.hands[#c.hands + 1] = item
    end
    it.owner = bot.c
end

-- Walks to the item and picks it up: the first Act builds the GetItem step (not held off), the next
-- one comes after the pick-up. Returns whether that second Act was held off.
local function collect(bot, task)
    priority(bot, task) -- the loop sorts its children before the selected one acts
    check("Act before the pick-up is not held off", act(task) == false)
    pick_up(bot, task.item, task.move.Equip)
    return act(task)
end

local function put_away(bot, task)
    take_out(task.item)
    remove_task(bot, task)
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
                pick_up(bot, selected.item, selected.move.Equip)
            elseif not act(selected) then
                take_out(selected.item)
                remove_value(bot.tasks, selected)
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
    check("load line", printed("[ProperCleanup] loaded (v0.1.0)"))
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
    near("B first item", values[i2], 59.5)
    near("B second item", values[i5], 59.45)
    near("then C (nearest to B), not A (nearest to the bot)", values[i3], 59.4)
    near("A first item", values[i1], 59.35)
    near("A second item", values[i4], 59.3)
    near("unknown destination last", values[i6], 59.25)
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
    near("first", values[w.tasks[1]], 59.5)
    near("second", values[w.tasks[2]], 59.45)
    near("joined at the end", values[w.tasks[3]], 59.4)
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

scenario("roundEnd forgets every bot", function()
    load_mod()
    local w = gather_world(1)
    collect(w.bot, w.tasks[1])
    check("state exists", state(w.bot) ~= nil)
    world.hooks.roundEnd["ProperCleanup.roundEnd"]()
    eq("forgotten", next(ProperCleanup.bots), nil)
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
    check("version and switch", printed("v0.1.0: batching on, debug off"))
    check("GetPriority patch", printed("patch GetPriority: on"))
    check("MoveItem patch", printed("patch MoveItemAct: on"))
    check("register status", printed("patch register_move_item: on"))
    check("objective manager registered", printed("patch register_objective_manager: on"))
    check("counters", printed("counts: priority 3, applied 3, lowered 1, raised 0, move_act 2, equip_cleared 1, held 1"))
    check("bot line", printed("bot Bot: gather, carrying 1 (1 kinds)"))
    command("bogus")
    check("usage", printed("usage: propercleanup [on | off | debug on | debug off]"))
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
    for _, field in ipairs({ "IsUnconscious", "IsIncapacitated", "Stun" }) do
        local w = gather_world(2)
        collect(w.bot, w.tasks[1])
        advance(0.5)
        sort(w.bot)
        w.bot.raw[field] = field == "Stun" and 3 or true
        advance(10) -- the AI does not run: no sorts, only the think hook
        eq(field .. ": nothing dropped", #world.drops, 0)
        eq(field .. ": still carrying", carrying(w.bot), 1)
        eq(field .. ": still gathering", phase(w.bot), "gather")
        w.bot.raw[field] = field == "Stun" and 0 or false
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
    load_mod()
    w = gather_world(2)
    priority(w.bot, w.tasks[1])
    check("first Act not held", act(w.tasks[1]) == false)
    pick_up(w.bot, w.items[1], w.tasks[1].move.Equip)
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
