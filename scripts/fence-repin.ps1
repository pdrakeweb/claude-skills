<#
.SYNOPSIS
  Move a load run that is ALREADY running into the fence: its whole process tree plus detached
  daemons matched by command line. Non-destructive: it only changes affinity, never kills, and
  never edits the running script (bash reads scripts incrementally).
.PARAMETER RootPid
  PID of the run's top process (e.g. the bash running repeat-load.sh).
.PARAMETER Match
  Alternative to RootPid: a command-line substring identifying the run's top process(es).
.PARAMETER DaemonMatch
  Command-line substring for detached daemons of this run (e.g. its private Gradle registry path).
.EXAMPLE
  ./fence-repin.ps1 -Match 'repeat-load.sh' -DaemonMatch 'scratchpad\s6\daemons'
#>
param([int]$RootPid, [string]$Match, [string]$DaemonMatch)
$ErrorActionPreference = 'Stop'
if (-not $RootPid -and -not $Match -and -not $DaemonMatch) { throw 'Give -RootPid, -Match and/or -DaemonMatch' }
Import-Module (Join-Path $PSScriptRoot 'Fence-Load.psm1') -Force
$pick = Get-FencePick
Write-Host ("fenced-load: re-pinning onto CPUs {0} (mask {1}, from {2})" -f (Format-FenceCpus $pick.Cpus), $pick.Mask, $pick.Source)
$rows = Set-FenceAffinityTree -RootPid $RootPid -Match $Match -DaemonMatch $DaemonMatch -Pick $pick
$rows | Sort-Object Name, Pid | Format-Table -AutoSize
$pinned = @($rows | Where-Object Status -eq 'pinned').Count
Write-Host "pinned $pinned process(es). New children of pinned processes inherit the fence."
if ($pinned -eq 0) { exit 1 }
