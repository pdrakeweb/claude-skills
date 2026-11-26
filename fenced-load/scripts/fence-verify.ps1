<#
.SYNOPSIS
  Prove the fence works on this machine: start a short fenced run, check every process in it
  carries the fence mask, and sample per-core load.
.PARAMETER Seconds
  Length of the busy loops (default 15). Sampling takes ~10 s of that.
.PARAMETER Task
  Optional real build/test command to run inside the fence alongside the busy loops, e.g.
  './gradlew $env:FENCE_GRADLE_ARGS :core:test' (run via cmd /c in -WorkingDirectory).
  Use a private daemon registry so the daemon is a fresh child, and pass its path as -DaemonMatch.
.PARAMETER DaemonMatch
  Command-line substring identifying detached daemons that belong to this run (e.g. the private
  Gradle registry path). They are checked too, since they are not in the process tree.
.EXAMPLE
  ./fence-verify.ps1
.EXAMPLE
  ./fence-verify.ps1 -WorkingDirectory C:\src\app -Task 'gradlew.bat -Dorg.gradle.daemon.registry.base=%TEMP%\fl-verify :core:test' -DaemonMatch 'fl-verify'
#>
param([int]$Seconds = 15, [string]$Task, [string]$WorkingDirectory = (Get-Location).Path, [string]$DaemonMatch)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Fence-Load.psm1') -Force

$pick = Get-FencePick
$cfg = Get-FenceConfig
$mask = [uint64]$pick.Mask
Write-Host ("fence: CPUs {0} (mask {1}, from {2}); pool {3}; reserved {4}" -f (Format-FenceCpus $pick.Cpus), $mask, $pick.Source, (Format-FenceCpus $cfg.Pool), $(if ($cfg.Reserved.Count) { Format-FenceCpus $cfg.Reserved } else { 'none' }))

$tag = "fenced-load-verify-$([guid]::NewGuid().ToString('N').Substring(0,8))"
$modPath = (Join-Path $PSScriptRoot 'Fence-Load.psm1')
$taskCmd = if ($Task) { "Start-Process -FilePath cmd.exe -ArgumentList '/c', '$($Task -replace "'", "''")' -WorkingDirectory '$WorkingDirectory' -NoNewWindow -Wait" } else { '' }
$child = @"
# $tag
Import-Module '$modPath' -Force
Enable-Fence -Quiet | Out-Null
`$b = Start-FenceBusy -Seconds $Seconds
$taskCmd
`$b | Wait-Process -ErrorAction SilentlyContinue
"@
$exe = (Get-Process -Id $PID).Path
$root = Start-Process -FilePath $exe -ArgumentList '-NoProfile', '-NonInteractive', '-Command', $child -NoNewWindow -PassThru  # shares this console: no unfenced conhost
Start-Sleep -Seconds 3

# Per-core sampling, ~10 s.
$samples = Get-Counter '\Processor(*)\% Processor Time' -SampleInterval 1 -MaxSamples 10
$avg = @{}
foreach ($s in $samples) {
    foreach ($c in $s.CounterSamples) {
        if ($c.InstanceName -match '^\d+$') { $avg[[int]$c.InstanceName] += $c.CookedValue / $samples.Count }
    }
}

# Affinity check on the run's tree plus daemons.
$procs = Get-FenceProcessTree -RootPid $root.Id -DaemonMatch $DaemonMatch
$bad = 0
$rows = foreach ($p in $procs) {
    $aff = $null
    try { $aff = [uint64][int64](Get-Process -Id $p.ProcessId -ErrorAction Stop).ProcessorAffinity } catch { continue }
    $ok = ($aff -eq $mask)
    if (-not $ok) { $bad++ }
    [pscustomobject]@{ Pid = $p.ProcessId; Name = $p.Name; Affinity = $aff; Fenced = $ok }
}
$rows | Format-Table -AutoSize | Out-String | Write-Host

$fenceAvg = ($pick.Cpus | ForEach-Object { $avg[$_] } | Measure-Object -Average).Average
$resAvg = if ($cfg.Reserved.Count) { ($cfg.Reserved | Where-Object { $avg.ContainsKey($_) } | ForEach-Object { $avg[$_] } | Measure-Object -Average).Average } else { $null }
Write-Host ("per-core load over 10 s: " + (($avg.Keys | Sort-Object | ForEach-Object { "{0}:{1:N0}" -f $_, $avg[$_] }) -join '  '))
Write-Host ("fence CPUs {0}: {1:N0}% average" -f (Format-FenceCpus $pick.Cpus), $fenceAvg)
if ($null -ne $resAvg) { Write-Host ("reserved CPUs: {0:N0}% average (other workloads count here too; reported, not asserted)" -f $resAvg) }
if ($fenceAvg -lt 80) { Write-Warning "fence CPUs averaged under 80%; the busy loops may not be running inside the fence" }

Wait-Process -Id $root.Id -Timeout ($Seconds + 600) -ErrorAction SilentlyContinue
if ($rows.Count -eq 0) { Write-Host 'FAIL: found no processes from the run'; exit 1 }
if ($bad -gt 0) { Write-Host "FAIL: $bad process(es) outside the fence"; exit 1 }
Write-Host "PASS: $($rows.Count) process(es) checked, all on mask $mask"
exit 0

