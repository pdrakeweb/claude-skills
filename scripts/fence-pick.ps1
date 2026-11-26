<#
.SYNOPSIS
  Pick the fence for load runs on Windows: the processor's lowest-ranked physical core inside
  the allowed pool. Prints "<mask-decimal> <cpuA>-<cpuB> <source>", e.g. "786432 18-19 boot-ranking".
.PARAMETER EventFile
  Test hook: read event-55 messages from a file (records separated by lines of "----")
  instead of the System event log.
.PARAMETER NoSmt
  Test hook: treat the machine as having no SMT.
.PARAMETER Explain
  Also print the per-core ranking to stderr.
#>
param([string]$EventFile, [switch]$NoSmt, [switch]$Explain)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Fence-Load.psm1') -Force

$scores = $null
if ($EventFile) {
    $raw = Get-Content -LiteralPath $EventFile -Raw
    $scores = ConvertFrom-Event55 -Messages ($raw -split '(?m)^----\s*$')
}
$smt = $null
if ($NoSmt) { $smt = $false }
$pick = Get-FencePick -Scores $scores -Smt $smt
if ($Explain) {
    if ($null -eq $scores) { try { $scores = Get-FenceRanking } catch { $scores = @{} } }
    $cfg = Get-FenceConfig
    [Console]::Error.WriteLine("config: $($cfg.ConfigPath)  pool: $((Format-FenceCpus $cfg.Pool))  reserved: $(if($cfg.Reserved.Count){Format-FenceCpus $cfg.Reserved}else{'none'})")
    foreach ($k in ($scores.Keys | Sort-Object)) { [Console]::Error.WriteLine(("cpu {0,2}: {1}" -f $k, $scores[$k])) }
}
"{0} {1} {2}" -f $pick.Mask, (Format-FenceCpus $pick.Cpus), $pick.Source
