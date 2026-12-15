## Development

- `ProperCleanup/` is the mod package: `filelist.xml`, `Lua/Autorun/init.lua` (start-up, patches, hooks, console command) and `Lua/core.lua` (the batching rules).
- Tests: `lua tests/run_tests.lua` (Lua 5.2 or later) loads the real Lua against stub game globals.
- The same tests on MoonSharp, the interpreter the game uses: `pwsh -NoProfile -File tools/run_moonsharp.ps1` (PowerShell 7; it finds `MoonSharp.Interpreter.dll` in the installed Lua For Barotrauma, or takes `-Dll <path>`).
- Lint: `luacheck ProperCleanup/Lua tests/run_tests.lua` (config in `.luacheckrc`).
- Coding standards: [STANDARDS.md](../STANDARDS.md). Target Lua 5.2 semantics (MoonSharp).
- In-game test script: [TESTING.md](../TESTING.md).
