# Fork-only: start (or restart) the built T3 Code server hidden, with its own data dir.
# Never touches ~/.t3, the data dir of an official T3 Code install.
#   & scripts/fork-start.ps1            start if not running
#   & scripts/fork-start.ps1 -Restart   stop the recorded server, then start
#   & scripts/fork-start.ps1 -Stop      stop the recorded server
param([switch]$Restart, [switch]$Stop)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true

$Repo = Split-Path -Parent $PSScriptRoot
$Port = if ($env:T3_FORK_PORT) { [int]$env:T3_FORK_PORT } else { 3773 }
$BaseDir = if ($env:T3_FORK_HOME) { $env:T3_FORK_HOME } else { Join-Path $HOME '.t3-fork' }
$PidFile = Join-Path $BaseDir 'fork-server.pid'
$LogDir = Join-Path $BaseDir 'fork-logs'
New-Item -ItemType Directory -Force -Path $BaseDir, $LogDir | Out-Null

# One start or stop at a time (logon task, watchdog, update script).
$mutex = [Threading.Mutex]::new($false, 'Local\t3code-fork-start')
try { $owned = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $owned = $true }
if (-not $owned) { Write-Output 'busy: another fork-start is running'; exit 0 }

function Get-ForkNode {
  $want = (Get-Content (Join-Path $Repo 'package.json') -Raw | ConvertFrom-Json).engines.node
  $exe = Join-Path $HOME ".local/node-v$want-win-x64/node.exe"
  if (-not (Test-Path $exe)) { throw "Node $want is not installed at $exe. Run scripts/update-from-upstream.ps1, which installs it." }
  return $exe
}

function Get-RecordedServer {
  if (-not (Test-Path $PidFile)) { return $null }
  $id = [int](Get-Content $PidFile -Raw).Trim()
  $p = Get-Process -Id $id -ErrorAction SilentlyContinue
  if ($p -and $p.ProcessName -eq 'node') { return $p }
  return $null
}

function Stop-RecordedServer {
  $p = Get-RecordedServer
  if ($p) {
    # Kill only the PID captured at spawn, with its tree (agent and terminal children).
    & taskkill.exe /PID $p.Id /T /F | Out-Null
    $p.WaitForExit(15000) | Out-Null
  }
  Remove-Item $PidFile -ErrorAction SilentlyContinue
  $deadline = (Get-Date).AddSeconds(20)
  while ((Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue) -and (Get-Date) -lt $deadline) {
    Start-Sleep -Milliseconds 500
  }
  if (Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue) { throw "Port $Port is still in use after stopping the server." }
}

if ($Stop -or $Restart) { Stop-RecordedServer }
if ($Stop) { Write-Output 'stopped'; exit 0 }

$running = Get-RecordedServer
if ($running) { Write-Output "already running: pid $($running.Id), http://localhost:$Port"; exit 0 }
if (Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue) { throw "Port $Port is taken by another process." }

$node = Get-ForkNode
$bin = Join-Path $Repo 'apps/server/dist/bin.mjs'
if (-not (Test-Path $bin)) { throw "No build at $bin. Build first." }
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$proc = Start-Process -FilePath $node -WindowStyle Hidden -PassThru `
  -WorkingDirectory $HOME `
  -RedirectStandardOutput (Join-Path $LogDir "server-$stamp.out.log") `
  -RedirectStandardError (Join-Path $LogDir "server-$stamp.err.log") `
  -ArgumentList @($bin, 'serve', '--port', "$Port", '--host', '127.0.0.1', '--base-dir', $BaseDir, '--no-browser')
Set-Content -Path $PidFile -Value $proc.Id

$deadline = (Get-Date).AddSeconds(60)
while ((Get-Date) -lt $deadline) {
  if ($proc.HasExited) { throw "Server exited with code $($proc.ExitCode). See $LogDir." }
  if (Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue) {
    Write-Output "started: pid $($proc.Id), http://localhost:$Port"
    exit 0
  }
  Start-Sleep -Milliseconds 500
}
throw "Server did not listen on $Port within 60s. See $LogDir."
