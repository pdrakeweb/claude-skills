# Fence-Load.psm1 - confine deliberate CPU load to the least-preferred physical core.
#
# Public functions:
#   Get-FenceConfig        resolve pool / reserved / fallback from env, config file, defaults
#   ConvertFrom-Event55    parse Kernel-Processor-Power event 55 messages into per-CPU scores
#   Get-FenceRanking       read this machine's latest-boot ranking (Windows)
#   Select-FencePair       pure: pick the lowest-ranked allowed core (ties -> higher-numbered)
#   Get-FencePick          ranking + config -> pick object (falls back, never returns "no fence")
#   Enable-Fence           fence a process (default: this one), read back, throw if it did not stick
#   Start-FenceBusy        start one self-ending busy loop per logical CPU in the fence
#   Get-FenceProcessTree   a process tree plus detached daemons matched by command line
#   Set-FenceAffinityTree  re-pin a running tree (+ daemons) into the fence, non-destructive
#
# Limitation: Windows processor groups. Only group 0 (CPUs 0-63) is handled. ProcessorAffinity
# is a per-group mask; on machines with more than 64 logical CPUs the pool must lie in group 0.

Set-StrictMode -Version Latest

$script:Here = Split-Path -Parent $MyInvocation.MyCommand.Path

function ConvertTo-CpuList {
    # "16-23" / "0-3,8,10-11" / "" -> [int[]]
    param([string]$Spec)
    $out = New-Object System.Collections.Generic.List[int]
    if (-not $Spec) { return ,@() }
    foreach ($part in ($Spec -split ',')) {
        $p = $part.Trim()
        if (-not $p) { continue }
        if ($p -match '^(\d+)-(\d+)$') {
            $a = [int]$matches[1]; $b = [int]$matches[2]
            if ($b -lt $a) { throw "Bad CPU range '$p'" }
            $a..$b | ForEach-Object { $out.Add($_) }
        } elseif ($p -match '^\d+$') {
            $out.Add([int]$p)
        } else {
            throw "Bad CPU list element '$p' in '$Spec'"
        }
    }
    return ,([int[]]($out | Sort-Object -Unique))
}

function ConvertTo-FenceMask {
    param([int[]]$Cpus)
    [uint64]$m = 0
    foreach ($c in $Cpus) {
        if ($c -lt 0 -or $c -gt 63) { throw "CPU $c is outside processor group 0 (0-63); not supported" }
        $m = $m -bor ([uint64]1 -shl $c)
    }
    return $m
}

function Read-FenceConfigFile {
    param([string]$Path)
    $h = @{}
    if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return $h }
    foreach ($line in Get-Content -LiteralPath $Path) {
        $l = $line.Trim()
        if (-not $l -or $l.StartsWith('#')) { continue }
        if ($l -match '^([A-Za-z_]+)\s*=\s*"?([^"#]*)"?') { $h[$matches[1].ToUpper()] = $matches[2].Trim() }
    }
    return $h
}

function Get-FenceConfigPath {
    if ($env:FENCED_LOAD_CONFIG) { return $env:FENCED_LOAD_CONFIG }
    $cands = @()
    if ($env:XDG_CONFIG_HOME) { $cands += (Join-Path $env:XDG_CONFIG_HOME 'fenced-load/fenced-load.conf') }
    $cands += (Join-Path $HOME '.config/fenced-load/fenced-load.conf')
    $cands += (Join-Path (Split-Path -Parent $script:Here) 'config/fenced-load.conf')
    foreach ($c in $cands) { if (Test-Path -LiteralPath $c) { return $c } }
    return $null
}

function Get-FenceConfig {
    <#
    Resolution order per key: env var FENCED_LOAD_<KEY> > config file > default.
    Keys: POOL (CPUs load may use), RESERVED (CPUs load must never use), FALLBACK (known-weak core).
    Defaults: pool = every logical CPU, reserved = none, fallback = highest-numbered physical core in the pool.
    #>
    param([int]$LogicalCount = [Environment]::ProcessorCount, [string]$ConfigPath = (Get-FenceConfigPath))
    $file = Read-FenceConfigFile $ConfigPath
    $get = {
        param($k)
        $e = [Environment]::GetEnvironmentVariable("FENCED_LOAD_$k")
        if ($e) { return $e }
        if ($file.ContainsKey($k)) { return $file[$k] }
        return $null
    }
    $poolSpec = & $get 'POOL'
    $resSpec  = & $get 'RESERVED'
    $fbSpec   = & $get 'FALLBACK'
    $maxCpu = [Math]::Min($LogicalCount, 64) - 1
    if (-not $poolSpec) { $poolSpec = "0-$maxCpu" }
    [pscustomobject]@{
        Pool       = (ConvertTo-CpuList $poolSpec)
        Reserved   = (ConvertTo-CpuList $resSpec)
        Fallback   = (ConvertTo-CpuList $fbSpec)
        ConfigPath = $ConfigPath
    }
}

function ConvertFrom-Event55 {
    <#
    Input: message strings of Microsoft-Windows-Kernel-Processor-Power event 55.
    Output: hashtable cpu -> score ("Maximum performance percentage", the CPPC highest-performance figure).
    Only group 0 is kept. Duplicate CPUs keep the first value seen (callers pass newest first).
    Malformed messages are skipped.
    #>
    param([string[]]$Messages)
    $scores = @{}
    foreach ($m in $Messages) {
        if (-not $m) { continue }
        $cpu = $null; $grp = $null; $perf = $null
        if ($m -match 'Processor\s+(\d+)\s+in\s+group\s+(\d+)') { $cpu = [int]$matches[1]; $grp = [int]$matches[2] }
        if ($m -match 'Maximum performance percentage:\s*(\d+)') { $perf = [int]$matches[1] }
        if ($null -eq $cpu -or $null -eq $perf -or $grp -ne 0) { continue }
        if (-not $scores.ContainsKey($cpu)) { $scores[$cpu] = $perf }
    }
    return $scores
}

function Get-FenceRanking {
    # Latest boot's event-55 batch (events within 5 minutes of the newest), newest first.
    param([int]$MaxEvents = 1024)
    $ev = Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-Kernel-Processor-Power'; Id = 55 } -MaxEvents $MaxEvents -ErrorAction Stop
    if (-not $ev) { return @{} }
    $newest = $ev[0].TimeCreated
    $batch = $ev | Where-Object { $_.TimeCreated -ge $newest.AddMinutes(-5) }
    return (ConvertFrom-Event55 -Messages ($batch | ForEach-Object { $_.Message }))
}

function Get-FencePairs {
    # Windows numbers SMT siblings as adjacent pairs (0+1, 2+3, ...). No SMT -> single CPUs.
    param([int[]]$Cpus, [bool]$Smt)
    $pairs = @()
    if ($Smt) {
        foreach ($base in ($Cpus | ForEach-Object { $_ - ($_ % 2) } | Sort-Object -Unique)) {
            $pairs += ,([int[]]@($base, ($base + 1)))
        }
    } else {
        foreach ($c in $Cpus) { $pairs += ,([int[]]@($c)) }
    }
    return ,$pairs
}

function Select-FencePair {
    <#
    Pure selection. $Pairs: array of int[] (each one physical core's logical CPUs).
    A pair is eligible only if every CPU is in the pool, none is reserved, and every CPU has a score.
    Score = max of its CPUs. Lowest score wins; ties go to the higher-numbered pair.
    Returns int[] or $null when nothing is eligible.
    #>
    param([object[]]$Pairs, [hashtable]$Scores, [int[]]$Pool, [int[]]$Reserved)
    $best = $null; $bestScore = $null
    foreach ($p in $Pairs) {
        $ok = $true
        foreach ($c in $p) {
            if ($Pool -notcontains $c -or $Reserved -contains $c -or -not $Scores.ContainsKey($c)) { $ok = $false; break }
        }
        if (-not $ok) { continue }
        $s = ($p | ForEach-Object { $Scores[$_] } | Measure-Object -Maximum).Maximum
        if ($null -eq $best -or $s -lt $bestScore -or ($s -eq $bestScore -and $p[0] -gt $best[0])) {
            $best = $p; $bestScore = $s
        }
    }
    return $best
}

function Get-FenceSmt {
    try {
        $cpu = Get-CimInstance Win32_Processor -ErrorAction Stop
        $cores = ($cpu | Measure-Object NumberOfCores -Sum).Sum
        $logical = ($cpu | Measure-Object NumberOfLogicalProcessors -Sum).Sum
        return ($logical -gt $cores)
    } catch { return ([Environment]::ProcessorCount -gt 1 -and [Environment]::ProcessorCount % 2 -eq 0) }
}

function Get-FencePick {
    <#
    Returns @{ Cpus; Mask (uint64); Source ('boot-ranking'|'fallback'); Score }.
    Never returns "no fence": if the ranking is unusable, uses the configured fallback pair;
    if no fallback is configured, the highest-numbered allowed physical core.
    Throws only if not even a fallback inside the pool and outside the reserved range exists.
    #>
    param(
        [hashtable]$Scores,             # omit to read this machine's ranking
        [object]$Config = (Get-FenceConfig),
        [Nullable[bool]]$Smt = $null,
        [int]$LogicalCount = [Environment]::ProcessorCount
    )
    if ($null -eq $Smt) { $Smt = Get-FenceSmt }
    if ($null -eq $Scores) {
        try { $Scores = Get-FenceRanking } catch { $Scores = @{} }
    }
    $allowed = @($Config.Pool | Where-Object { $Config.Reserved -notcontains $_ -and $_ -lt $LogicalCount -and $_ -le 63 })
    $pairs = Get-FencePairs -Cpus $allowed -Smt $Smt
    $pick = $null
    # Partial data is not trusted: every allowed CPU must have a score, otherwise use the fallback.
    $complete = $Scores.Count -gt 0 -and @($allowed | Where-Object { -not $Scores.ContainsKey($_) }).Count -eq 0
    if ($complete) { $pick = Select-FencePair -Pairs $pairs -Scores $Scores -Pool $allowed -Reserved $Config.Reserved }
    if ($pick) {
        $score = ($pick | ForEach-Object { $Scores[$_] } | Measure-Object -Maximum).Maximum
        return [pscustomobject]@{ Cpus = [int[]]$pick; Mask = (ConvertTo-FenceMask $pick); Source = 'boot-ranking'; Score = $score }
    }
    # Fallback: configured pair if it is allowed, else highest-numbered allowed physical core.
    $fb = @($Config.Fallback | Where-Object { $allowed -contains $_ })
    if ($fb.Count -eq 0 -or $fb.Count -ne @($Config.Fallback).Count) {
        $whole = @($pairs | Where-Object { $p = $_; @($p | Where-Object { $allowed -notcontains $_ }).Count -eq 0 })
        if ($whole.Count -eq 0) { throw "fenced-load: no CPU is both in the pool and outside the reserved range; refusing to run unfenced" }
        $fb = $whole[-1]
    }
    return [pscustomobject]@{ Cpus = [int[]]$fb; Mask = (ConvertTo-FenceMask $fb); Source = 'fallback'; Score = $null }
}

function Format-FenceCpus { param([int[]]$Cpus) if ($Cpus.Count -eq 1) { "$($Cpus[0])-$($Cpus[0])" } else { "$($Cpus[0])-$($Cpus[-1])" } }

function Enable-Fence {
    <#
    Fence a process (default: the current one) and read the affinity back.
    Throws if it cannot be set or does not read back equal: callers must stop, never run unfenced.
    Also sets JAVA_TOOL_OPTIONS=-XX:ActiveProcessorCount=<fence size> idempotently in this process.
    -Setter / -Reader are test hooks.
    #>
    param(
        [int]$ProcessId = $PID,
        [object]$Pick = (Get-FencePick),
        [scriptblock]$Setter = { param($procId, $mask) (Get-Process -Id $procId -ErrorAction Stop).ProcessorAffinity = [IntPtr][int64]$mask },
        [scriptblock]$Reader = { param($procId) [uint64][int64](Get-Process -Id $procId -ErrorAction Stop).ProcessorAffinity },
        [switch]$Quiet
    )
    try { & $Setter $ProcessId $Pick.Mask } catch { throw "fenced-load: could not set affinity on PID ${ProcessId}: $($_.Exception.Message). Not running unfenced." }
    $got = $null
    try { $got = & $Reader $ProcessId } catch { throw "fenced-load: could not read affinity back on PID ${ProcessId}. Not running unfenced." }
    if ([uint64]$got -ne [uint64]$Pick.Mask) { throw "fenced-load: affinity read back as $got, expected $($Pick.Mask). Not running unfenced." }

    $size = @($Pick.Cpus).Count
    $flag = "-XX:ActiveProcessorCount=$size"
    $jto = $env:JAVA_TOOL_OPTIONS
    if ($jto) { $jto = ($jto -replace '-XX:ActiveProcessorCount=\d+', '').Trim() }
    $env:JAVA_TOOL_OPTIONS = (@($jto, $flag) | Where-Object { $_ }) -join ' '
    $env:FENCE_MASK = "$($Pick.Mask)"
    $env:FENCE_CPUS = (Format-FenceCpus $Pick.Cpus)
    $env:FENCE_SOURCE = $Pick.Source
    $env:FENCE_SIZE = "$size"
    if (-not $Quiet) {
        Write-Host ("fenced-load: this run is on CPUs {0} (mask {1}, from {2})" -f $env:FENCE_CPUS, $Pick.Mask, $Pick.Source)
    }
    return $Pick
}

function Start-FenceBusy {
    # One busy loop per logical CPU in the fence, each ending by itself after $Seconds.
    # Must be called after Enable-Fence on this process so the children inherit the fence.
    param([Parameter(Mandatory)][int]$Seconds, [int]$Count = [int]($env:FENCE_SIZE))
    if (-not $env:FENCE_MASK) { throw "fenced-load: Start-FenceBusy called before Enable-Fence" }
    if ($Count -lt 1) { $Count = 1 }
    $exe = (Get-Process -Id $PID).Path
    $procs = @()
    for ($i = 0; $i -lt $Count; $i++) {
        $cmd = "`$end=[DateTime]::UtcNow.AddSeconds($Seconds); while([DateTime]::UtcNow -lt `$end){}"
        $procs += Start-Process -FilePath $exe -ArgumentList '-NoProfile', '-NonInteractive', '-Command', $cmd -WindowStyle Hidden -PassThru
    }
    return $procs
}

function Get-FenceProcessTree {
    # Root and all descendants, plus processes whose command line matches -DaemonMatch (detached daemons).
    param([int]$RootPid, [string]$DaemonMatch)
    $all = Get-CimInstance Win32_Process
    $byParent = @{}
    foreach ($p in $all) {
        $k = [int]$p.ParentProcessId
        if (-not $byParent.ContainsKey($k)) { $byParent[$k] = New-Object System.Collections.Generic.List[object] }
        $byParent[$k].Add($p)
    }
    $seen = @{}
    $result = New-Object System.Collections.Generic.List[object]
    $queue = New-Object System.Collections.Generic.Queue[int]
    if ($RootPid) {
        $root = $all | Where-Object { $_.ProcessId -eq $RootPid }
        if ($root) { $result.Add($root); $seen[$RootPid] = $true; $queue.Enqueue($RootPid) }
    }
    if ($DaemonMatch) {
        foreach ($p in $all) {
            if ($p.CommandLine -and $p.CommandLine -like "*$DaemonMatch*" -and -not $seen.ContainsKey([int]$p.ProcessId)) {
                $result.Add($p); $seen[[int]$p.ProcessId] = $true; $queue.Enqueue([int]$p.ProcessId)
            }
        }
    }
    while ($queue.Count -gt 0) {
        $cur = $queue.Dequeue()
        if ($byParent.ContainsKey($cur)) {
            foreach ($ch in $byParent[$cur]) {
                $id = [int]$ch.ProcessId
                if (-not $seen.ContainsKey($id)) { $seen[$id] = $true; $result.Add($ch); $queue.Enqueue($id) }
            }
        }
    }
    return $result
}

function Set-FenceAffinityTree {
    # Re-pin a running tree (and daemons matched by command line) into the fence. Never kills anything.
    param([int]$RootPid, [string]$Match, [string]$DaemonMatch, [object]$Pick = (Get-FencePick))
    $roots = @()
    if ($RootPid) { $roots += $RootPid }
    if ($Match) { $roots += (Get-CimInstance Win32_Process | Where-Object { $_.CommandLine -and $_.CommandLine -like "*$Match*" -and $_.ProcessId -ne $PID }).ProcessId }
    $procs = @{}
    foreach ($r in $roots) { foreach ($p in (Get-FenceProcessTree -RootPid $r)) { $procs[[int]$p.ProcessId] = $p } }
    if ($DaemonMatch) { foreach ($p in (Get-FenceProcessTree -DaemonMatch $DaemonMatch)) { $procs[[int]$p.ProcessId] = $p } }
    $rows = foreach ($id in $procs.Keys) {
        $status = 'pinned'
        try { (Get-Process -Id $id -ErrorAction Stop).ProcessorAffinity = [IntPtr][int64]$Pick.Mask } catch { $status = 'gone' }
        [pscustomobject]@{ Pid = $id; Name = $procs[$id].Name; Status = $status }
    }
    return $rows
}

Export-ModuleMember -Function ConvertTo-CpuList, ConvertTo-FenceMask, Get-FenceConfig, Get-FenceConfigPath, ConvertFrom-Event55, Get-FenceRanking, Get-FencePairs, Select-FencePair, Get-FencePick, Format-FenceCpus, Enable-Fence, Start-FenceBusy, Get-FenceProcessTree, Set-FenceAffinityTree
