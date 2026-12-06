# Runs the offline tests on MoonSharp, the Lua interpreter LuaCs uses in the game, instead of reference Lua.
# From the repo root (PowerShell 7):
#   pwsh -NoProfile -File tools/run_moonsharp.ps1 [-Dll <path to MoonSharp.Interpreter.dll>]
# Without -Dll it uses the copy inside the installed "Lua For Barotrauma" Workshop item (id 2559634234).
# Exit code: 0 when every test passes, 1 when a test fails or the script raises, 2 when the DLL is missing.
param(
    [string]$Dll,
    [string]$Script = "tests/run_tests.lua"
)
$ErrorActionPreference = "Stop"

function Find-MoonSharpDll {
    $roots = @()
    $steam = (Get-ItemProperty -Path "HKCU:\Software\Valve\Steam" -ErrorAction SilentlyContinue).SteamPath
    if ($steam) {
        $roots += $steam
        $vdf = Join-Path $steam "steamapps/libraryfolders.vdf"
        if (Test-Path $vdf) {
            foreach ($line in Get-Content $vdf) {
                if ($line -match '"path"\s+"(.+)"') { $roots += $Matches[1].Replace("\\", "\") }
            }
        }
    }
    foreach ($root in $roots) {
        $candidate = Join-Path $root "steamapps/workshop/content/602960/2559634234/Windows/Client/MoonSharp.Interpreter.dll"
        if (Test-Path $candidate) { return $candidate }
    }
    return $null
}

if (-not $Dll) { $Dll = Find-MoonSharpDll }
if (-not $Dll -or -not (Test-Path $Dll)) {
    Write-Error "MoonSharp.Interpreter.dll not found. Install Lua For Barotrauma, or pass -Dll <path>." -ErrorAction Continue
    exit 2
}

Add-Type -Path $Dll
$scriptPath = (Resolve-Path $Script).Path.Replace("\", "/")

$lua = [MoonSharp.Interpreter.Script]::new([MoonSharp.Interpreter.CoreModules]::Preset_Complete)
$lua.Options.DebugPrint = [Action[string]] { param($text) [Console]::Out.WriteLine($text) }

# The tests read arg[0] to find the mod, and end with os.exit(1) on a failure.
$argTable = [MoonSharp.Interpreter.Table]::new($lua)
$argTable.Set([MoonSharp.Interpreter.DynValue]::NewNumber(0), [MoonSharp.Interpreter.DynValue]::NewString($scriptPath))
$lua.Globals.Set("arg", [MoonSharp.Interpreter.DynValue]::NewTable($argTable))
$script:exitCode = 0
$osTable = $lua.Globals.Get("os").Table
$osTable.Set("exit", [MoonSharp.Interpreter.DynValue]::NewCallback(
    [Func[MoonSharp.Interpreter.ScriptExecutionContext, MoonSharp.Interpreter.CallbackArguments, MoonSharp.Interpreter.DynValue]] {
        param($context, $arguments)
        $value = $arguments.RawGet(0, $true)
        $script:exitCode = if ($null -ne $value -and $value.Type -eq [MoonSharp.Interpreter.DataType]::Number) { [int]$value.Number } else { 0 }
        throw [System.OperationCanceledException]::new("os.exit")
    }))

try {
    [void]$lua.DoFile($scriptPath)
}
catch {
    $inner = $_.Exception
    while ($inner.InnerException) { $inner = $inner.InnerException }
    if ($inner -isnot [System.OperationCanceledException]) {
        $message = if ($inner.PSObject.Properties["DecoratedMessage"] -and $inner.DecoratedMessage) { $inner.DecoratedMessage } else { $inner.Message }
        [Console]::Error.WriteLine("MoonSharp error: $message")
        exit 1
    }
}
exit $script:exitCode
