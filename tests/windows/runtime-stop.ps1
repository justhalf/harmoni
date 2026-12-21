# Exercise the real controller and runtime stdin handshake without starting
# FastAPI, opening a socket, touching the booth profile or acquiring audio.
$ErrorActionPreference = 'Stop'
$launcher = (Resolve-Path (Join-Path $PSScriptRoot '../../deploy/windows/launcher')).Path
$errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $launcher 'Controller.ps1'), [ref]$null, [ref]$errors)
if ($errors.Count) { throw ($errors -join [Environment]::NewLine) }
$stop = $ast.Find({
    param($node)
    $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Stop-OwnedRuntime'
}, $true)
. ([scriptblock]::Create($stop.Extent.Text))
function Write-ControllerStep($Step) { $script:runtimeStep = $Step }
$script:releasedAfterExit = $false
function Release-Capture { $script:releasedAfterExit = $backendProcess.HasExited }

$fixture = @'
import asyncio, os, runpy, sys, time, types

class Config:
    def __init__(self, *args, **kwargs):
        self.loaded = False

    def load(self):
        assert not watcher_started
        self.loaded = True

watcher_started = False
class Thread:
    def __init__(self, **kwargs):
        import threading
        self.worker = threading.Thread(**kwargs)

    def start(self):
        global watcher_started
        watcher_started = True
        self.worker.start()

class Server:
    def __init__(self, config):
        self.config = config
        self.should_exit = False

    async def serve(self):
        if not self.config.loaded:
            self.config.load()
        assert watcher_started
        print("ready", flush=True)
        # Bound a regression without waiting for the production stop timeout.
        deadline = time.monotonic() + 4
        while not self.should_exit:
            if time.monotonic() >= deadline:
                os._exit(91)
            await asyncio.sleep(0.01)
        print("stopped", flush=True)

sys.modules["uvicorn"] = types.SimpleNamespace(Server=Server, Config=Config)
runtime = runpy.run_path("runtime.py")
runtime["serve"].__globals__["Thread"] = Thread
asyncio.run(runtime["serve"](0))
'@
$encoded = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($fixture))
$python = (Get-Command python.exe -CommandType Application | Select-Object -First 1).Source
$arguments = '-I -B -X utf8 -c "import base64;exec(base64.b64decode(''{0}''))" 0' -f $encoded
$start = [Diagnostics.ProcessStartInfo]::new($python, $arguments)
$start.WorkingDirectory = $launcher
$start.UseShellExecute = $false
$start.CreateNoWindow = $true
$start.RedirectStandardInput = $true
$start.RedirectStandardOutput = $true
foreach ($mode in @('controller', 'legacy')) {
    $script:releasedAfterExit = $false
    $backendProcess = [Diagnostics.Process]::Start($start)
    try {
        $ready = $backendProcess.StandardOutput.ReadLineAsync()
        if (-not $ready.Wait(8000) -or $ready.Result -cne 'ready') { throw 'Runtime fixture did not start.' }
        if ($mode -eq 'legacy') {
            # Send a BOM-prefixed command without closing the pipe, as in Windows PowerShell 5.1.
            $writer = $backendProcess.StandardInput
            if (-not $writer.Encoding.GetPreamble().Length) {
                $writer.BaseStream.Write([byte[]]@(0xEF, 0xBB, 0xBF), 0, 3)
            }
            $writer.WriteLine('stop')
            $writer.Flush()
            if (-not $backendProcess.WaitForExit(6000)) { throw 'The legacy stop command timed out.' }
        } else {
            Stop-OwnedRuntime
            if ($runtimeStep -ne 'Waiting for the audio server to stop...') { throw 'Missing audio shutdown step.' }
            if (-not $releasedAfterExit) { throw 'Capture must be released after the runtime exits.' }
        }
        if ($backendProcess.ExitCode -ne 0 -or $backendProcess.StandardOutput.ReadLine() -cne 'stopped') {
            throw "The $mode stop request did not shut down the runtime gracefully."
        }
    } finally {
        try { $backendProcess.StandardInput.Close() } catch [IO.IOException] { }
        $backendProcess.Dispose()
    }
}
Write-Output 'Runtime import order, controller shutdown and legacy stop checks passed.'
