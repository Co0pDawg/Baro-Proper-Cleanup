<!-- orc standards: stacks=python; imports=lua.md; sha256=950343fddbf671e6e7cd5261f665e81f54cce81618c79bc3fdc45757912b6295 -->
# Coding standards

Builders follow the sections for the stacks they touch. Refuters check each diff against the Review checklist of every section whose stack the diff touches. The team may edit this file, but a re-apply (`tools/orc.mjs standards apply` in the setup checkout) then needs `--force`, which keeps a backup.

Contents:

- Python (`python`)
- Imported: lua.md

## Python

Style follows PEP 8 and PEP 257. Ruff (lint and format) enforces the mechanical parts, mypy checks types, and pytest runs the tests.

### Tooling and formatting
- Keep tool settings in `pyproject.toml` (or `ruff.toml`); the closest config file to a source file wins. [3]
- Format with `ruff format` and lint with `ruff check`; `ruff format --check` verifies formatting without rewriting files. [3][4]
- Sort imports with `ruff check --select I --fix` before formatting, because the formatter does not sort them. [4]
- Use the formatter's line length (88 for Ruff) unless the repo's config says otherwise; PEP 8 itself says 79 for code and 72 for comments and docstrings. [1][3]
- Indent with 4 spaces, never mix tabs and spaces, and leave no trailing whitespace. [1]
- Put imports at the top of the file in three groups (standard library, third party, local) separated by blank lines. [1]
- Import each module on its own line and never use `from x import *`. [1]
- Declare project metadata in `[project]` (`name`, `version`, `requires-python`, `dependencies`) and name the build backend under `[build-system]`. [7]
- Declare development-only dependencies (testing, linting) in `[dependency-groups]`; keep `optional-dependencies` for extras that add a feature to the package. [7]
- Keep the virtual environment out of version control, and recreate it from the requirements instead of copying it. [8]

### Naming
- Use `snake_case` for functions, methods and variables, `CapWords` for classes, and `UPPER_SNAKE_CASE` for constants. [1]
- Keep acronyms fully capitalised inside CapWords names (`HTTPServerError`). [1]
- End exception class names with `Error` when they signal an error. [1]
- Never use `l`, `O` or `I` as a single-character name. [1]
- Name the first parameter `self` for instance methods and `cls` for class methods. [1]
- Prefix non-public names with one underscore; append an underscore to dodge a keyword (`class_`). [1]

### Language and API usage
- Run mypy with `--strict` (or at least `--disallow-untyped-defs`) so function definitions without annotations are reported. [5]
- Write `X | None` instead of `Optional[X]`, and `list[int]` / `dict[str, int]` instead of `typing.List` / `typing.Dict`. [6]
- Do not give a parameter `Optional` just because it has a default; use `arg: int = 0`. [6]
- Annotate parameters with abstract collection types (`Sequence`, `Mapping`, `Iterable` from `collections.abc`) rather than `list` or `dict`. [6]
- Annotate a value that may be of any type with `object`, which stays type-safe, and keep `Any` for values you deliberately leave dynamically typed. [6]
- Model dicts with fixed keys as a `TypedDict` rather than an untyped `dict`. [6]
- Remove `# type: ignore` comments that are no longer needed; `--strict` includes `--warn-unused-ignores`, which reports them. [5]
- Compare to `None` with `is` / `is not`, and never compare booleans with `== True`. [1]
- Use `isinstance()` for type checks, and test empty sequences by truthiness rather than `len()`. [1]
- Use `startswith()` / `endswith()` instead of slicing to test prefixes and suffixes. [1]
- If any `return` yields a value, make every `return` (and a reachable function end) return explicitly, using `return None` where needed. [1]
- Open files, locks and other resources with `with`, which runs the cleanup even when the block raises. [1][16]
- Join paths with the `/` operator of `pathlib.Path`, which does what `os.path.join()` does; pass `encoding=` to `read_text()` and create directories with `mkdir(parents=True, exist_ok=True)`. [9]
- Give every module and public class, function and method a docstring in triple double quotes. [1][2]
- Start a docstring with a one-line imperative summary ending in a period; in multi-line docstrings put a blank line after it and the closing quotes on their own line. [2]
- Document arguments, return value, side effects and raised exceptions in function docstrings, using the exact parameter names. [2]
- Use inline comments with two spaces before `#` and one after, and wrap long lines in parentheses rather than backslashes. [1]

### Errors, logging and nulls
- Never write a bare `except:`; name the specific exceptions you handle, and write `except Exception:` when you must catch every program error. [1]
- Keep each `try` body to the minimum code that can raise the handled error. [1]
- Chain with `raise NewError(...) from err` when translating an exception. [1]
- Derive custom exceptions from `Exception`, not `BaseException`. [1]
- Avoid `return`, `break` or `continue` inside `finally`, since they discard an active exception. [1][16]
- Get a logger with `logging.getLogger(__name__)` in each module instead of logging through the root logger. [10]
- Pass log arguments lazily (`logger.info("loaded %s", name)`), not pre-built f-strings. [10]
- Log caught errors with `logger.exception(...)` and only inside an `except` block. [10]
- Libraries attach only a `NullHandler`; handler and level configuration belongs to the application entry point. [10]

### Testing
- Write tests with pytest and plain `assert`; pytest shows the compared values when one fails. [11]
- Assert exceptions with `with pytest.raises(X, match=...)`, and note it also accepts subclasses of `X`. [11]
- Compare floats with `pytest.approx` rather than hand-written tolerances. [11]
- Name test files `test_*.py` or `*_test.py`, functions `test_*`, and classes `Test*` without an `__init__`. [12]
- Prefer a `src/` layout, which lets tests run against an installed copy of the package; tests may live in a `tests/` directory outside the application code. [12]
- Run tests inside the project's virtual environment against an editable or installed copy of the package. [12]

### Security
- Do not load pickled data from an untrusted origin: crafted input can run arbitrary code while it is being loaded. A format such as `json` does not carry that risk. [14]
- Run external commands with `subprocess.run([...])` and an argument list, adding `check=True` to raise on failure and `timeout=` to bound the wait; leave `shell=True` off to avoid shell injection. [13]
- If `shell=True` is unavoidable, quote every interpolated value yourself; `shlex.quote()` can do this on the platforms it supports. [13]
- Bind SQL values with placeholders (`?` or `:name`), never with f-strings, `%` or `.format()`. [15]
- Remember a `sqlite3` connection used in `with` commits or rolls back but does not close; close it or wrap it in `contextlib.closing`. [15]

### Review checklist
- [ ] `ruff check` and `ruff format --check` pass with the repo's config, and imports are sorted. [3][4]
- [ ] mypy passes under `--strict` or `--disallow-untyped-defs`, with no unneeded `# type: ignore`. [5]
- [ ] No bare `except:`, no swallowed exceptions, and translated exceptions use `raise ... from`. [1]
- [ ] Files and locks are opened with `with`. [16]
- [ ] Paths are joined with `pathlib.Path` and `/`, and `read_text()` calls pass `encoding`. [9]
- [ ] Logging uses a module logger with lazy arguments rather than the root logger. [10]
- [ ] No `pickle` on untrusted data, no `shell=True` with interpolated input, and SQL uses placeholders. [13][14][15]
- [ ] Public names have docstrings, and `None` is compared with `is`. [1][2]
- [ ] New behavior has pytest tests, and exception paths use `pytest.raises`. [11]
- [ ] Development-only dependencies land in `[dependency-groups]`, and no virtual environment is committed. [7][8]

### Sources

1. https://peps.python.org/pep-0008/
2. https://peps.python.org/pep-0257/
3. https://docs.astral.sh/ruff/configuration/
4. https://docs.astral.sh/ruff/formatter/
5. https://mypy.readthedocs.io/en/stable/command_line.html
6. https://docs.python.org/3/library/typing.html
7. https://packaging.python.org/en/latest/guides/writing-pyproject-toml/
8. https://docs.python.org/3/library/venv.html
9. https://docs.python.org/3/library/pathlib.html
10. https://docs.python.org/3/howto/logging.html
11. https://docs.pytest.org/en/stable/how-to/assert.html
12. https://docs.pytest.org/en/stable/explanation/goodpractices.html
13. https://docs.python.org/3/library/subprocess.html
14. https://docs.python.org/3/library/pickle.html
15. https://docs.python.org/3/library/sqlite3.html
16. https://docs.python.org/3/reference/compound_stmts.html

Reviewed 2026-11-18.

## Imported: lua.md

### Lua (5.2 semantics, MoonSharp and LuaCs)

Rules for Lua scripts run by the MoonSharp interpreter, including mods loaded through LuaCs for Barotrauma (scripts in `Lua/Autorun`). luacheck enforces the mechanical rules; the interpreter is close to Lua 5.2, so write to 5.2, not 5.4.

#### Tooling and formatting
- Run luacheck over the scripts, and keep them passing with default settings or with a `.luacheckrc` that records each deliberate exception. [4][5][7]
- List engine-provided globals (such as `Hook`, `Game`, `CLIENT` and `SERVER`) under `read_globals` in `.luacheckrc`, so warnings 111 to 113 about undefined globals keep catching real leaks. [4][5]
- Remove unused locals, arguments and loop variables (warnings 211 to 213); name an intentionally ignored loop variable `_`. [4][6][7]
- Indent with spaces, never tabs and never a mix. [6][7]
- State the formatter's indent width and string-quote style as the repo's choice, because the two style guides differ (2 or 3 spaces, single or double quotes): follow the repo's formatter config, and keep one style per file. [6][7]
- Use LF line endings. [7]

#### Naming
- Use `snake_case` for local variables, functions and methods, unless the repo's existing convention says otherwise. [6][7]
- Reserve `UPPER_CASE` for true constants, and do not begin an uppercase name with an underscore. [7]
- Prefix functions that return a boolean with `is_` or `has_`. [6][7]
- Never name a parameter `arg`. [6]
- Name a module's file after the module, and name the method receiver `self`. [6]

#### Language and API usage
- Declare every variable with `local`; an undeclared assignment creates a global that every other script can see. [4][6][7]
- Declare a variable close to its first use, and write `local function name()` rather than `local name = function()`. [6][7]
- Write for Lua 5.2: the 5.2 manual has no `//` operator, bitwise operators or integer subtype, and MoonSharp reports 99% compatibility with 5.2. Do not use `//`, `<const>` or `<close>`, which the 5.4 manual adds. [1][3][13]
- Do not rely on weak tables (`__mode`); MoonSharp does not support them. [2][3]
- Treat MoonSharp's own additions (the `|x| x + 1` lambda shorthand, `string.startsWith`, `string.contains`) as non-portable, and use them only in code that will never run on reference Lua. [2]
- Iterate with an explicit `pairs` or `ipairs`; in MoonSharp a bare `for ... in` over a table yields its values, not its keys. [2]
- Do not take `#` of a table that has holes; its length is only defined for a sequence, so keep a separate count field if `nil` can appear. [1][6]
- Build a table in one constructor, with a trailing comma on every field, using `key =` syntax for identifier keys and dot access for known fields. [7]
- Share code between files with `require` and a dotted path, which runs a file once and returns its cached result. [8]
- Give `require` a unique path such as `"AuthorName.ModName.Script"`; a bare `"Script"` can resolve to a file in a different enabled mod. [8]
- Put start-up scripts in `Lua/Autorun`. `Lua/ForcedAutorun` is no different: LuaCs runs both only while the mod is enabled (LuaCs source, `ModConfigService.cs`, checked 2026-12-15; the manual [8] is out of date).
- Expose at most one global table named after the mod, and keep everything else `local`; prefer returning values through `require` over cross-file globals. [8]
- Write Autorun top-level code so that running it again (`cl_reloadlua` on a client or in single player, `reloadlua` on a server, re-executes every script) does not duplicate hooks or state. [8]

#### Hooks and patches (LuaCs)
- Register events with `Hook.Add(eventName, hookName, func)`; event names are case-insensitive, so use one spelling throughout. [9][12]
- Use `Hook.Patch` for patching game methods; `Hook.HookMethod` is deprecated. [12]
- Pass the optional `identifier` to `Hook.Patch` (unique per patched method), and keep it so `Hook.RemovePatch` can remove the patch later. [12]
- Name the class fully qualified (`"Barotrauma.Character"`), and pass `parameterTypes` to choose one overload; write an `out` parameter as `"out System.Single"`. [9][12]
- Give a patch callback the signature `function(instance, ptable)`; read parameters from `ptable` by parameter name. [9][12]
- Use `Hook.HookMethodType.After` to observe a call, and `Before` only to change arguments or skip the original; `Before` is the default. [9][12]
- Skip the original method only with `ptable.PreventExecution = true`, and say why in a comment. [9]
- Return nothing from a patch callback unless you mean to override the result: any returned value, even `nil`, replaces the original return value. [9]
- Keep patches few and narrow, because patching can be unstable depending on the method. [9]
- Gate side-specific code on the `CLIENT` and `SERVER` globals; `CLIENT` is also true in singleplayer, so test `Game.IsSingleplayer` (or `Game.IsMultiplayer`) when singleplayer matters. [10]

#### Errors, logging and nulls
- Wrap calls that may raise (such as a `require` of an optional third-party script) in `pcall`, and check its first result before using the second. [1][8]
- Guard a value against `nil` before indexing it; indexing `nil` is the cause of "attempt to index a nil value". [11]
- Never pass `nil` to a C# method that expects an object; it surfaces as a `NullReferenceException` from the game code. [11]
- Call instance members on an instance, not on the static class table (`Item.ItemList[1].Drop()`, not `Item.Drop()`). [11]
- Read only fields that exist on a C# type; a missing field raises "Cannot access field" on userdata. [11]
- Return early on invalid input rather than nesting the main path. [6]

#### Testing
- After each change, run `cl_reloadlua` (single player or client) or `reloadlua` (server) in the game console and confirm the console shows no `[LUA ERROR]` lines. [8][11]
- Try a short snippet with the `cl_lua` console command (single player or client; `lua` on a server) before putting it in a file. [8]

#### Security
- Do not load Lua chunks you did not write. LuaCs has no `loadsafe` or `loadfilesafe`, and its `load` runs the chunk in the shared environment unless you pass an environment table (LuaCs source, `LuaScriptManagementService.cs`, checked 2026-12-15).
- Do not `require` or `dofile` a path built from untrusted input, since `require` searches every enabled mod. [8]

#### Review checklist
- [ ] luacheck passes on the changed files, and any new `.luacheckrc` exception is recorded with a reason.
- [ ] Every variable is declared `local`, and engine globals are declared as read-only in `.luacheckrc`.
- [ ] No Lua 5.3 or 5.4 syntax (`//`, bitwise operators, `<const>`, `<close>`) and no weak tables.
- [ ] Loops use explicit `pairs` or `ipairs`, and no `#` is applied to a table that can have holes.
- [ ] `require` paths are unique to the mod, and start-up scripts are in `Lua/Autorun`.
- [ ] Each `Hook.Patch` names a fully qualified class, passes `parameterTypes` for overloaded methods, and has an `identifier`.
- [ ] Patch callbacks return a value only when they mean to replace the original result, and `PreventExecution` is justified.
- [ ] Code that differs between client and server is gated on `CLIENT`, `SERVER` or `Game.IsSingleplayer`.
- [ ] Re-running the script through `cl_reloadlua` / `reloadlua` does not register duplicate hooks or accumulate state.
- [ ] Risky calls (optional `require`, C# calls that can receive `nil`) are guarded or wrapped in `pcall`.

#### Sources

1. https://www.lua.org/manual/5.2/manual.html
2. https://www.moonsharp.org/moonluadifferences.html
3. https://github.com/moonsharp-devs/moonsharp
4. https://luacheck.readthedocs.io/en/stable/warnings.html
5. https://luacheck.readthedocs.io/en/stable/config.html
6. https://github.com/Olivine-Labs/lua-style-guide
7. https://github.com/luarocks/lua-style-guide
8. https://evilfactory.github.io/LuaCsForBarotrauma/lua-docs/manual/getting-started/
9. https://evilfactory.github.io/LuaCsForBarotrauma/lua-docs/manual/how-to-use-hooks/
10. https://evilfactory.github.io/LuaCsForBarotrauma/lua-docs/manual/networking/
11. https://evilfactory.github.io/LuaCsForBarotrauma/lua-docs/manual/common-questions/
12. https://evilfactory.github.io/LuaCsForBarotrauma/lua-docs/code/hook/
13. https://www.lua.org/manual/5.4/manual.html

Reviewed 2026-12-03.
