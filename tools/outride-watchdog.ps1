# Outride watchdog: restarts the app only on a silent native death —
# heartbeat stale AND no clean-exit marker AND process gone.
# Max 3 restarts/hour so a crash loop can't spin. -DryRun reports only.
param(
  [string]$Exe = "C:\OutrideTest\app\build\windows\x64\runner\Release\outride.exe",
  [switch]$DryRun,
  [int]$StaleSecs = 20
)
$logDir = Join-Path $env:LOCALAPPDATA "Outride\logs"
$hb = Join-Path $logDir "heartbeat.txt"
$clean = Join-Path $logDir "clean-exit.txt"
$wlog = Join-Path $logDir "watchdog.log"
function WLog($m) { Add-Content $wlog "$(Get-Date -Format o) $m" }
$proc = Get-Process outride -ErrorAction SilentlyContinue
if ($proc) { exit 0 }
if (Test-Path $clean) { WLog "clean exit marker present, not restarting"; exit 0 }
if (-not (Test-Path $hb)) { WLog "no heartbeat yet, not restarting"; exit 0 }
$age = ((Get-Date) - (Get-Item $hb).LastWriteTime).TotalSeconds
if ($age -lt $StaleSecs) { WLog "heartbeat fresh (${age}s), process may be starting"; exit 0 }
$hourAgo = (Get-Date).AddHours(-1)
$restarts = 0
if (Test-Path $wlog) {
  $restarts = (Get-Content $wlog | Where-Object { $_ -match " RESTART exe=" -and [datetime]($_ -split ' ')[0] -gt $hourAgo }).Count
}
if ($restarts -ge 3) { WLog "restart cap hit ($restarts/hr), not restarting"; exit 1 }
if ($DryRun) { WLog "DRYRUN would RESTART exe=$Exe heartbeatAge=${age}s"; Write-Output "DRYRUN would restart (heartbeat ${age}s stale, no clean marker)"; exit 0 }
if (-not (Test-Path $Exe)) { WLog "exe missing $Exe"; exit 1 }
WLog "RESTART exe=$Exe heartbeatAge=${age}s"
Start-Process $Exe -WorkingDirectory (Split-Path $Exe)
