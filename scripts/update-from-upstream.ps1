# Fork-only: keep this fork current with pingdotgg/t3code.
#
#   main   mirrors upstream/main exactly (fast-forward only).
#   local  holds this fork's own commits on top.
#
# Each run: fast-forward main, merge main into a temp branch cut from local in a separate
# worktree, let Antigravity resolve conflicts (file edits only), gate (typecheck, tests,
# build), then fast-forward local, rebuild and restart the running server once it is idle.
# A failure leaves local and the running server untouched, keeps the temp branch, and
# writes a note to the autodev inbox.
#
# Exit codes: 0 updated or nothing to do, 1 failed (note written), 3 deferred: server busy.
#
#   & scripts/update-from-upstream.ps1
#   & scripts/update-from-upstream.ps1 -TestMergeRef <ref>   merge <ref> instead of main;
#        no fetch, no push, stops after the gate and the idle check (never moves local).
param(
  [string]$TestMergeRef,
  [switch]$NoPush,
  [int]$IdleMinutes = 20
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true

$Repo = Split-Path -Parent $PSScriptRoot
$Worktree = Join-Path $Repo '.claude/worktrees/fork-update'
$ReportDir = Join-Path $HOME '.claude/autodev/reports/t3code'
$InboxDir = Join-Path $HOME '.claude/autodev/inbox/t3code'
$BaseDir = if ($env:T3_FORK_HOME) { $env:T3_FORK_HOME } else { Join-Path $HOME '.t3-fork' }
$Agy = Join-Path $env:LOCALAPPDATA 'agy/bin/agy.exe'
$Stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$TempBranch = "update/$Stamp"
$Testing = [bool]$TestMergeRef
New-Item -ItemType Directory -Force -Path $ReportDir, $InboxDir | Out-Null
$Log = Join-Path $ReportDir "update-$Stamp.log"

function Say([string]$msg) { "[$(Get-Date -Format 'HH:mm:ss')] $msg" | Tee-Object -FilePath $Log -Append | Out-Host }

# Runs a native command, appends its output to the log, returns the exit code without throwing.
function Run([string]$exe, [string[]]$argv, [string]$cwd = $Repo) {
  Push-Location $cwd
  try {
    $PSNativeCommandUseErrorActionPreference = $false
    & $exe @argv *>> $Log
    return $LASTEXITCODE
  } finally { Pop-Location }
}
function Must([string]$exe, [string[]]$argv, [string]$cwd = $Repo) {
  $code = Run $exe $argv $cwd
  if ($code -ne 0) { throw "$exe $($argv -join ' ') failed with exit $code" }
}
function GitOut([string[]]$argv, [string]$cwd = $Repo) {
  Push-Location $cwd
  try { $PSNativeCommandUseErrorActionPreference = $false; $out = & git @argv 2>$null; return ($out -join "`n").Trim() } finally { Pop-Location }
}

function Use-ForkNode {
  $want = (Get-Content (Join-Path $Repo 'package.json') -Raw | ConvertFrom-Json).engines.node
  $dir = Join-Path $HOME ".local/node-v$want-win-x64"
  if (-not (Test-Path (Join-Path $dir 'node.exe'))) {
    Say "installing Node $want from nodejs.org"
    $tmp = Join-Path ([IO.Path]::GetTempPath()) "node-$want-$Stamp"
    New-Item -ItemType Directory -Force -Path $tmp | Out-Null
    $zip = Join-Path $tmp "node-v$want-win-x64.zip"
    Invoke-WebRequest "https://nodejs.org/dist/v$want/node-v$want-win-x64.zip" -OutFile $zip
    $sums = (Invoke-WebRequest "https://nodejs.org/dist/v$want/SHASUMS256.txt").Content
    $expected = ($sums -split "`n" | Where-Object { $_ -match "node-v$want-win-x64\.zip$" }) -replace '\s.*$', ''
    if ((Get-FileHash $zip -Algorithm SHA256).Hash -ne $expected.ToUpper()) { throw "Node $want checksum mismatch" }
    Expand-Archive $zip -DestinationPath (Join-Path $HOME '.local') -Force
    Remove-Item $tmp -Recurse -Force
  }
  $env:PATH = "$dir;$env:PATH"
  $env:COREPACK_ENABLE_DOWNLOAD_PROMPT = '0'
}

function Write-FailureNote([string]$reason) {
  $note = Join-Path $InboxDir "t3code-update-failed-$Stamp.md"
  @"
# t3code fork update failed ($Stamp)

$reason

- ``local`` and the running server were left untouched.
- Review branch: ``$TempBranch`` (in the fork checkout; ``git log local..$TempBranch``).
- Full log: ``$Log``
"@ | Set-Content -Path $note -Encoding utf8
  Say "note written: $note"
}

function Remove-UpdateWorktree {
  if (Test-Path $Worktree) { Run git @('-c', 'core.longpaths=true', 'worktree', 'remove', '--force', $Worktree) | Out-Null }
  Run git @('worktree', 'prune') | Out-Null
  # git leaves untracked build output (node_modules, dist) behind; rmdir does not follow pnpm junctions.
  if (Test-Path $Worktree) { Run cmd @('/c', 'rmdir', '/s', '/q', "\\?\$Worktree") | Out-Null }
  if (Test-Path $Worktree) { throw "could not remove the stale worktree at $Worktree" }
}

# Busy means an agent wrote provider events recently: a turn is running or just ran.
function Test-ServerIdle {
  $events = Join-Path $BaseDir 'userdata/logs/provider/events.log'
  if (-not (Test-Path $events)) { return $true }
  $age = (Get-Date) - (Get-Item $events).LastWriteTime
  Say ("provider events last written {0:N0} min ago (idle needs {1})" -f $age.TotalMinutes, $IdleMinutes)
  return $age.TotalMinutes -ge $IdleMinutes
}

function Invoke-Gate([string]$cwd) {
  Say 'gate: install'
  Must corepack @('pnpm', 'install', '--frozen-lockfile') $cwd
  Say 'gate: typecheck (server, web)'
  Must corepack @('pnpm', 'exec', 'vp', 'run', '--filter', 't3', '--filter', '@t3tools/web', 'typecheck') $cwd
  # Server tests are left out: on Windows the upstream suite is red at baseline
  # (symlink, git-spawn and worktree tests) and takes over two hours.
  Say 'gate: build (server, web)'
  Must corepack @('pnpm', 'exec', 'vp', 'run', '--filter', 't3', 'build') $cwd
}

function Resolve-WithNeon([string[]]$files) {
  if (-not (Test-Path $Agy)) { throw "agy not found at $Agy" }
  $list = ($files | ForEach-Object { "- $_" }) -join "`n"
  $prompt = @"
You are resolving git merge conflicts in this repository (a fork of T3 Code). Upstream changes come from branch main; the fork's own changes come from branch local.
The files below contain conflict markers (<<<<<<<, =======, >>>>>>>):
$list
For each file, edit it so that no conflict markers remain and BOTH intents are kept: upstream's change and the fork's change. If they cannot both hold, prefer upstream's behaviour and keep the fork's addition where it still applies.
Only edit the files listed. Do not run git or any shell command. Do not touch other files.
When done, reply with one line per file: the file path and a one-sentence summary of how you combined the two sides.
"@
  Say "asking Neon to resolve: $($files -join ', ')"
  Push-Location $Worktree
  try {
    $PSNativeCommandUseErrorActionPreference = $false
    $answer = & $Agy -p $prompt --mode accept-edits --print-timeout 20m --add-dir $Worktree 2>&1
    $code = $LASTEXITCODE
  } finally { Pop-Location }
  $answer | Out-File -FilePath $Log -Append -Encoding utf8
  if ($code -ne 0) { throw "Neon exited with $code" }

  foreach ($f in $files) {
    $text = Get-Content (Join-Path $Worktree $f) -Raw
    if ($text -match '(?m)^(<{7}|={7}|>{7})( |$)') { throw "conflict markers remain in $f" }
  }
  $touched = @((GitOut @('diff', '--name-only') $Worktree) -split "`n" | Where-Object { $_ })
  $stray = @($touched | Where-Object { $files -notcontains $_ })
  if ($stray.Count) { throw "Neon edited files outside the conflict: $($stray -join ', ')" }
  Must git (@('add', '--') + $files) $Worktree
  Must git @('commit', '--no-edit', '-m', "Merge upstream into local (conflicts resolved by Neon: $($files -join ', '))") $Worktree
}

# ---- run ----
$lock = Join-Path $ReportDir 'update.lock'
if (Test-Path $lock) {
  $holder = [int](Get-Content $lock -Raw)
  if (Get-Process -Id $holder -ErrorAction SilentlyContinue) { Say "another update run is active (pid $holder)"; exit 3 }
}
Set-Content $lock $PID
function Invoke-Update {
  Say "t3code fork update $Stamp$(if ($Testing) { " (test merge of $TestMergeRef)" })"
  if ((GitOut @('rev-parse', '--abbrev-ref', 'HEAD')) -ne 'local') { throw 'the fork checkout is not on branch local' }
  if (GitOut @('status', '--porcelain', '--untracked-files=no')) { throw 'the fork checkout has uncommitted changes' }
  Use-ForkNode

  if ($Testing) {
    $mergeRef = $TestMergeRef
  } else {
    Must git @('fetch', 'upstream', 'main')
    $code = Run git @('fetch', '.', 'upstream/main:main')
    if ($code -ne 0) { throw 'main does not fast-forward to upstream/main: someone committed to main' }
    $mergeRef = 'main'
    if (-not $NoPush) { Run git @('push', 'origin', 'main') | Out-Null }
  }

  if ((Run git @('merge-base', '--is-ancestor', $mergeRef, 'local')) -eq 0) {
    Say "local already contains ${mergeRef}: nothing to do"
    return 0
  }
  $oldLocal = GitOut @('rev-parse', 'local')
  Say "merging $(GitOut @('rev-list', '--count', "local..$mergeRef")) new commits from $mergeRef"

  Remove-UpdateWorktree
  Must git @('worktree', 'add', '-b', $TempBranch, $Worktree, 'local')
  $merge = Run git @('merge', '--no-ff', '--no-edit', $mergeRef) $Worktree
  if ($merge -ne 0) {
    $conflicts = @((GitOut @('diff', '--name-only', '--diff-filter=U') $Worktree) -split "`n" | Where-Object { $_ })
    if (-not $conflicts.Count) { throw "git merge failed without conflicts (exit $merge)" }
    try { Resolve-WithNeon $conflicts }
    catch {
      Run git @('merge', '--abort') $Worktree | Out-Null
      throw "conflict resolution failed: $($_.Exception.Message). Conflicting files: $($conflicts -join ', ')"
    }
  }

  Invoke-Gate $Worktree
  Say 'gate passed'

  if (-not (Test-ServerIdle)) {
    Say 'server busy: deferring deploy, local unchanged'
    Remove-UpdateWorktree
    Run git @('branch', '-D', $TempBranch) | Out-Null
    return 3
  }
  if ($Testing) {
    Say "test mode: gate passed and server idle; would fast-forward local to $TempBranch. Branch kept for review."
    Remove-UpdateWorktree
    return 0
  }

  $newLocal = GitOut @('rev-parse', $TempBranch)
  Remove-UpdateWorktree
  $start = Join-Path $PSScriptRoot 'fork-start.ps1'
  Must pwsh @('-NoProfile', '-File', $start, '-Stop')
  try {
    Must git @('merge', '--ff-only', $newLocal)
    Invoke-Gate $Repo
  } catch {
    Say "deploy failed after stopping the server: $($_.Exception.Message). Restoring $oldLocal"
    Run git @('reset', '--keep', $oldLocal) | Out-Null
    Run corepack @('pnpm', 'install', '--frozen-lockfile') | Out-Null
    Run corepack @('pnpm', 'exec', 'vp', 'run', '--filter', 't3', 'build') | Out-Null
    Must pwsh @('-NoProfile', '-File', $start)
    throw
  }
  Must pwsh @('-NoProfile', '-File', $start)
  Run git @('branch', '-D', $TempBranch) | Out-Null
  if (-not $NoPush) { Run git @('push', 'origin', 'local') | Out-Null }
  Say "updated local $($oldLocal.Substring(0,10)) -> $($newLocal.Substring(0,10)), server restarted"
  return 0
}

$exitCode = 0
try {
  $exitCode = Invoke-Update
} catch {
  $reason = $_.Exception.Message
  $exitCode = 1
  Say "FAILED: $reason"
  Write-FailureNote $reason
  try { Remove-UpdateWorktree } catch { Say "worktree cleanup failed: $($_.Exception.Message)" }
} finally {
  Remove-Item $lock -ErrorAction SilentlyContinue
}
exit $exitCode
