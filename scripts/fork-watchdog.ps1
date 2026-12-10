# Fork-only: restart the fork server if its port is down. Run every 15 minutes by a scheduled task.
# Skips while an upstream update holds its lock (the update stops and restarts the server itself).
# Each restart is logged, so a silent server death leaves a timestamp.
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true

$Port = if ($env:T3_FORK_PORT) { [int]$env:T3_FORK_PORT } else { 3773 }
$ReportDir = Join-Path $HOME '.claude/autodev/reports/t3code'
New-Item -ItemType Directory -Force -Path $ReportDir | Out-Null
$Log = Join-Path $ReportDir 'watchdog.log'
function Say([string]$msg) { "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] $msg" | Add-Content -Path $Log }

if (Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue) { exit 0 }

$lock = Join-Path $ReportDir 'update.lock'
if (Test-Path $lock) {
  $holder = (Get-Content $lock -Raw).Trim()
  if ($holder -and (Get-Process -Id ([int]$holder) -ErrorAction SilentlyContinue)) {
    Say "port $Port down, update pid $holder running: skipped"
    exit 0
  }
}

Say "port $Port down: starting server"
try {
  # File redirects, not a pipe: the server inherits fork-start's handles and would hold a pipe open.
  $outFile = Join-Path $ReportDir 'watchdog-start.out.log'
  $errFile = Join-Path $ReportDir 'watchdog-start.err.log'
  $p = Start-Process -FilePath (Get-Command pwsh).Source -WindowStyle Hidden -PassThru `
    -ArgumentList @('-NoProfile', '-File', (Join-Path $PSScriptRoot 'fork-start.ps1')) `
    -RedirectStandardOutput $outFile -RedirectStandardError $errFile
  $p.WaitForExit()
  $text = ((Get-Content $outFile, $errFile -Raw -ErrorAction SilentlyContinue) -join ' ').Trim() -replace '\s+', ' '
  Say "fork-start exit $($p.ExitCode): $text"
  if ($p.ExitCode -ne 0) { exit 1 }
} catch {
  Say "fork-start failed: $($_.Exception.Message)"
  exit 1
}
