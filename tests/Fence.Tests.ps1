# Fence.Tests.ps1 - dependency-free tests for the Windows side and the shell helper's fail-closed path.
# Run: pwsh -NoProfile -File tests/Fence.Tests.ps1     (exit code = number of failures)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $root 'scripts/Fence-Load.psm1') -Force
$fx = Join-Path $PSScriptRoot 'fixtures'
foreach ($v in 'FENCED_LOAD_POOL', 'FENCED_LOAD_RESERVED', 'FENCED_LOAD_FALLBACK') { Remove-Item "env:$v" -ErrorAction SilentlyContinue }
$env:FENCED_LOAD_CONFIG = Join-Path $fx 'none.conf'   # no file -> defaults unless a test sets env vars

$script:fail = 0; $script:pass = 0
function Check($name, [scriptblock]$cond) {
    try { $ok = & $cond } catch { $ok = $false; $err = $_.Exception.Message }
    if ($ok) { $script:pass++; Write-Host "  ok   $name" } else { $script:fail++; Write-Host "  FAIL $name $err" -ForegroundColor Red }
}
function Load-Events($file) { ConvertFrom-Event55 -Messages ((Get-Content -LiteralPath (Join-Path $fx $file) -Raw) -split '(?m)^----\s*$') }
function Cfg($pool, $res, $fb) {
    [pscustomobject]@{ Pool = (ConvertTo-CpuList $pool); Reserved = (ConvertTo-CpuList $res); Fallback = (ConvertTo-CpuList $fb); ConfigPath = $null }
}
function Same($a, $b) { (@($a) -join ',') -eq (@($b) -join ',') }

Write-Host 'parser'
$real = Load-Events 'event55-threadripper-5945wx.txt'
Check 'reads all 24 CPUs from the real capture' { $real.Count -eq 24 }
Check 'CPU 12 scores 144, CPU 10 scores 111, CPU 18 scores 131' { $real[12] -eq 144 -and $real[10] -eq 111 -and $real[18] -eq 131 }
Check 'malformed text yields no scores' { (Load-Events 'event55-malformed.txt').Count -eq 0 }
Check 'group 1 CPUs are ignored' { -not (ConvertFrom-Event55 -Messages @("Processor 3 in group 1 exposes`nMaximum performance percentage: 90")).ContainsKey(3) }

Write-Host 'pick'
$p = Get-FencePick -Scores $real -Config (Cfg '16-23' '0-15' '22-23') -Smt $true -LogicalCount 24
Check 'reference machine, pool 16-23 -> 18-19 (131) from boot-ranking' { (Same $p.Cpus @(18, 19)) -and $p.Source -eq 'boot-ranking' -and $p.Mask -eq 786432 }
$p = Get-FencePick -Scores $real -Config (Cfg '0-23' '' '') -Smt $true -LogicalCount 24
Check 'whole machine -> 10-11 (111), the weakest core' { Same $p.Cpus @(10, 11) }
$tie = Load-Events 'event55-tie.txt'
$p = Get-FencePick -Scores $tie -Config (Cfg '0-3' '' '') -Smt $true -LogicalCount 4
Check 'ties go to the higher-numbered pair' { Same $p.Cpus @(2, 3) }
$missing = Load-Events 'event55-missing-cpu19.txt'
$p = Get-FencePick -Scores $missing -Config (Cfg '16-23' '0-15' '22-23') -Smt $true -LogicalCount 24
Check 'a missing CPU in the pool -> configured fallback' { (Same $p.Cpus @(22, 23)) -and $p.Source -eq 'fallback' }
$p = Get-FencePick -Scores (Load-Events 'event55-malformed.txt') -Config (Cfg '16-23' '0-15' '22-23') -Smt $true -LogicalCount 24
Check 'malformed ranking -> configured fallback' { (Same $p.Cpus @(22, 23)) -and $p.Source -eq 'fallback' }
$p = Get-FencePick -Scores @{} -Config (Cfg '16-23' '0-15' '') -Smt $true -LogicalCount 24
Check 'no ranking and no fallback configured -> highest allowed core, still a fence' { (Same $p.Cpus @(22, 23)) -and $p.Source -eq 'fallback' }
$p = Get-FencePick -Scores @{} -Config (Cfg '16-23' '0-15' '2-3') -Smt $true -LogicalCount 24
Check 'a fallback inside the reserved range is refused' { Same $p.Cpus @(22, 23) }
$p = Get-FencePick -Scores $real -Config (Cfg '16-23' '0-15' '') -Smt $false -LogicalCount 24
Check 'no SMT -> one logical CPU fence (18/19 tie at 131 -> 19)' { @($p.Cpus).Count -eq 1 -and $p.Cpus[0] -eq 19 }
Check 'pool entirely reserved -> throws (never unfenced)' { try { Get-FencePick -Scores $real -Config (Cfg '0-7' '0-15' '') -Smt $true -LogicalCount 24 | Out-Null; $false } catch { $true } }

$rng = [Random]::new(7); $leak = 0
for ($i = 0; $i -lt 300; $i++) {
    $a = $rng.Next(0, 24); $b = $rng.Next($a, 24); $r1 = $rng.Next(0, 24); $r2 = $rng.Next($r1, 24)
    $cfg = Cfg "$a-$b" "$r1-$r2" ''
    $scores = @{}; 0..23 | ForEach-Object { $scores[$_] = $rng.Next(100, 150) }
    try { $pk = Get-FencePick -Scores $scores -Config $cfg -Smt $true -LogicalCount 24 } catch { continue }
    foreach ($c in $pk.Cpus) { if ($cfg.Reserved -contains $c -or $cfg.Pool -notcontains $c) { $leak++ } }
}
Check 'pick never returns a reserved or out-of-pool CPU (300 random configs)' { $leak -eq 0 }

Write-Host 'fail closed (PowerShell)'
$pk = [pscustomobject]@{ Cpus = [int[]]@(22, 23); Mask = [uint64]12582912; Source = 'test' }
Check 'Enable-Fence throws when affinity cannot be set' { try { Enable-Fence -Pick $pk -Setter { throw 'denied' } -Reader { 12582912 } -Quiet | Out-Null; $false } catch { $_.Exception.Message -like '*Not running unfenced*' } }
Check 'Enable-Fence throws when the read-back differs' { try { Enable-Fence -Pick $pk -Setter { } -Reader { 16777215 } -Quiet | Out-Null; $false } catch { $_.Exception.Message -like '*read back*' } }
$env:JAVA_TOOL_OPTIONS = '-Xmx1g -XX:ActiveProcessorCount=24'
Enable-Fence -Pick $pk -Setter { } -Reader { 12582912 } -Quiet | Out-Null
Check 'JAVA_TOOL_OPTIONS set idempotently' { $env:JAVA_TOOL_OPTIONS -eq '-Xmx1g -XX:ActiveProcessorCount=2' }
Enable-Fence -Pick $pk -Setter { } -Reader { 12582912 } -Quiet | Out-Null
Check 'JAVA_TOOL_OPTIONS unchanged on second call' { $env:JAVA_TOOL_OPTIONS -eq '-Xmx1g -XX:ActiveProcessorCount=2' }

Write-Host 'fail closed (fence-load.sh)'
$bash = @('C:\Program Files\Git\bin\bash.exe', '/bin/bash', '/usr/bin/bash') | Where-Object { Test-Path $_ } | Select-Object -First 1
if ($bash) {
    $helper = (Join-Path $root 'scripts/fence-load.sh') -replace '\\', '/'
    function Run-Bash($envs) {
        $cmd = "$envs; . '$helper' >/dev/null 2>&1 || { echo FENCE_FAILED; exit 7; }; echo `"OK `$FENCE_MASK `$FENCE_SIZE `$JAVA_TOOL_OPTIONS`""
        $out = & $bash -c $cmd
        return @{ Code = $LASTEXITCODE; Out = ($out -join ' ') }
    }
    $r = Run-Bash 'FENCED_LOAD_TEST_PICK="12582912 22-23 test" FENCED_LOAD_TEST_FAIL_SET=1'
    Check 'helper exits non-zero when affinity cannot be set' { $r.Code -eq 7 -and $r.Out -eq 'FENCE_FAILED' }
    $r = Run-Bash 'FENCED_LOAD_TEST_PICK="12582912 22-23 test" FENCED_LOAD_TEST_READBACK=16777215'
    Check 'helper exits non-zero when read-back differs' { $r.Code -eq 7 }
    $r = Run-Bash 'FENCED_LOAD_TEST_PICK="garbage" FENCED_LOAD_TEST_READBACK=1'
    Check 'helper exits non-zero on a bad pick' { $r.Code -eq 7 }
    $r = Run-Bash 'FENCED_LOAD_TEST_PICK="12582912 22-23 test" FENCED_LOAD_TEST_READBACK=12582912 JAVA_TOOL_OPTIONS="-XX:ActiveProcessorCount=24"'
    Check 'helper succeeds and exports size 2 + JVM flag when read-back matches' { $r.Code -eq 0 -and $r.Out -eq 'OK 12582912 2 -XX:ActiveProcessorCount=2' }
} else { Write-Host '  skip (no bash found)' }

Write-Host "`n$script:pass passed, $script:fail failed"
exit $script:fail

