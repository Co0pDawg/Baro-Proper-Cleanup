-- Proper Cleanup: bots on the vanilla "Clean up items" order gather a batch of loose items into their
-- pockets, then put them away grouped by destination, nearest first. Two patches on the vanilla
-- cleanup objectives steer it; the bots never get objectives built from Lua.
--
-- Lua/Autorun (STANDARDS.md): runs only while the mod is enabled. The logic runs where bot AI runs: in
-- single player and on the server. A multiplayer client only says so.

ProperCleanup = {}
ProperCleanup.Path = ...
ProperCleanup.VERSION = "0.1.0-perf1"

function ProperCleanup.log(message)
    print("[ProperCleanup] " .. tostring(message))
end

local PC = ProperCleanup

if CLIENT and Game.IsMultiplayer then
    PC.log("loaded (v" .. PC.VERSION .. ", multiplayer client): bot AI runs on the server, so nothing runs here.")
    return
end

dofile(PC.Path .. "/Lua/core.lua")

-- The mod clock (core.lua) is fed from these: game time in seconds, which keeps running while paused,
-- and the pause flag (always false on a server).
function PC.raw_clock()
    return Timer.GetTime()
end

function PC.is_paused()
    return Game.Paused == true
end

PC.reset_counters()
PC.reset_state()

local CLEANUP_ITEM = "Barotrauma.AIObjectiveCleanupItem"
local MOVE_ITEM = "Barotrauma.AIObjectiveMoveItem"
local OBJECTIVE_MANAGER = "Barotrauma.AIObjectiveManager"

-- Neither type has an entry in the LuaCs default library; registering lets Lua read their members, and
-- is harmless if LuaCs already registers them.
local function register(name, class_name)
    local ok, err = pcall(function() LuaUserData.RegisterType(class_name) end)
    PC.patches[name] = ok and "on" or ("FAILED: " .. tostring(err))
end
register("register_move_item", MOVE_ITEM)
register("register_objective_manager", OBJECTIVE_MANAGER)

-- Registers one patch and records its status; a failure is logged once and leaves the other patch on.
local function patch(name, class_name, method, parameter_types, callback, hook_type)
    local ok, err = pcall(function()
        if parameter_types ~= nil then
            Hook.Patch("ProperCleanup." .. name, class_name, method, parameter_types, callback, hook_type)
        else
            Hook.Patch("ProperCleanup." .. name, class_name, method, callback, hook_type)
        end
    end)
    PC.patches[name] = ok and "on" or ("FAILED: " .. tostring(err))
    if not ok then PC.log("could not patch " .. class_name .. "." .. method .. ": " .. tostring(err)) end
end

-- Returns a number only to replace the vanilla priority; otherwise it returns nothing, because any
-- returned value (even nil) would replace the result. An error leaves the vanilla priority.
local function priority_callback(instance, ptable)
    local started = PC.perf_begin()
    local ok, result = pcall(PC.on_priority, instance, ptable)
    PC.perf_end("GetPriority callback", started, true)
    if not ok then
        PC.log_error("GetPriority", result)
        return
    end
    if result ~= nil then return result end
end

-- Never returns a value. An error leaves the vanilla step.
local function move_act_callback(instance, ptable)
    local started = PC.perf_begin()
    local ok, err = pcall(PC.on_move_act, instance, ptable)
    PC.perf_end("MoveItem.Act callback", started, true)
    if not ok then PC.log_error("MoveItem.Act", err) end
end

patch("GetPriority", CLEANUP_ITEM, "GetPriority", nil, priority_callback, Hook.HookMethodType.After)
patch("MoveItemAct", MOVE_ITEM, "Act", { "System.Single" }, move_act_callback, Hook.HookMethodType.Before)

Hook.Add("think", "ProperCleanup.think", function()
    PC.perf_frame()
    local started = PC.perf_begin()
    local ok, err = pcall(PC.think)
    PC.perf_end("think hook", started, true)
    if not ok then PC.log_error("think", err) end
end)

-- Drops the batches still carried inside a non-outpost submarine (no cleanup task exists next round), then
-- forgets every bot, even if the release fails.
Hook.Add("roundEnd", "ProperCleanup.roundEnd", function()
    local ok, err = pcall(PC.round_end)
    if not ok then PC.log_error("roundEnd", err) end
    PC.reset_state()
end)

do
    local ok, err = pcall(function()
        Game.AddCommand("propercleanup", "Proper Cleanup: " .. PC.USAGE, function(args) PC.command(args) end)
    end)
    if not ok then PC.log("could not add the propercleanup command: " .. tostring(err)) end
end

PC.log("loaded (v" .. PC.VERSION .. "). Type propercleanup in the console.")
