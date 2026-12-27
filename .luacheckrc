-- luacheck config for Proper Cleanup. Run from the repo root:
--   luacheck ProperCleanup/Lua tests/run_tests.lua
-- MoonSharp (the LuaCs interpreter) is close to Lua 5.2. Style: 4-space indents, double quotes.
std = "lua52"
-- 140, not luacheck's default 120: the sibling mods (Salvage Crew) use 140, and the long lines here are
-- log messages and test assertions that read worse when wrapped.
max_line_length = 140

-- Engine globals provided by LuaCs, read-only for the mod.
local luacs_globals = { "Hook", "Game", "CLIENT", "SERVER", "LuaUserData", "Timer" }
-- SBAI is the global of the Advanced AI (KAIO) mod, set only while that mod runs.
local mod_read_globals = { "SBAI" }
for _, name in ipairs(luacs_globals) do mod_read_globals[#mod_read_globals + 1] = name end

-- ProperCleanup is the mod's one global table (STANDARDS.md: one global named after the mod).
files["ProperCleanup/Lua"] = {
    globals = { "ProperCleanup" },
    read_globals = mod_read_globals,
}

-- The test runner defines stubs for the same globals, swaps print to capture log lines, and uses
-- table.pack (Lua 5.2+) to tell a callback that returns nothing from one that returns nil.
files["tests/run_tests.lua"] = {
    globals = { "ProperCleanup", "Hook", "Game", "CLIENT", "SERVER", "LuaUserData", "Timer", "print",
        "SBAI", "require" },
}
