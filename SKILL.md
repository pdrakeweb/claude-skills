---
name: fenced-load
description: Confine deliberate CPU load to the machine's least-preferred physical core so load, stress, soak and flaky-under-load test runs never compete with interactive use, desktop streaming, or the cores the OS prefers for foreground work. Use whenever you are about to run something that deliberately burns CPU - busy-loops, `stress`, soak tests, fuzzers run as load, saturating benchmarks, "repeat this test N times under load" scripts, or reproducing a CI flake under limited cores. Do NOT use for ordinary builds and test suites; those should use every core and finish fast. Works for any project on Windows (verified) and Linux (implemented, not yet verified on hardware).
---

# fenced-load

Deliberate load goes on **one physical core** (its 2 SMT logical CPUs, or 1 CPU without SMT), and that core is the one **the processor itself ranks lowest**, picked at run time inside an allowed pool. The cores the CPU ranks highest are where the OS scheduler puts foreground and single-threaded bursts, so those stay free for people.

## When to use / when not to

| Use it | Don't use it |
|---|---|
| Busy-loops, `stress`, `stress-ng`, CPU burners | `gradle build`, `make -j`, `cargo build`, `npm run build` |
| "Run test X 50 times under load" / flake repro scripts | A normal unit or integration test suite |
| Soak tests, fuzzers run as background load | Compiles, packaging, linting |
| Benchmarks that saturate the machine | Emulators and VMs (see gotcha 6) |
| Reproducing CI's limited cores | |

Builds and normal suites should use **all** cores: fast and done beats slow and lingering.

## The rule

1. Load runs are confined to one physical core, with at most one busy-loop per logical CPU in the fence (2 loops, never one per machine core).
2. The core is the one the processor ranks **lowest**, read at run time, inside the allowed **pool**. A **reserved** range is never used, even if it holds the weakest core.
3. **Fail closed.** If the fence cannot be set *and read back*, the run stops. If the ranking can't be read, use the configured **fallback** pair. A fallback is still a fence; there is never "no fence".

## Quick start

Bash (Git Bash on Windows, or Linux), first line of the load script:

```bash
. /path/to/fenced-load/scripts/fence-load.sh || exit 1
# now: FENCE_CPUS, FENCE_MASK, FENCE_SIZE, FENCE_SOURCE, JAVA_TOOL_OPTIONS, FENCE_GRADLE_ARGS
fence_busy 420          # one self-ending 420 s busy loop per logical CPU in the fence
./gradlew $FENCE_GRADLE_ARGS --continue :core:test --rerun
wait
```

PowerShell:

```powershell
Import-Module /path/to/fenced-load/scripts/Fence-Load.psm1
Enable-Fence | Out-Null          # throws if it can't fence: let it stop the script
$loops = Start-FenceBusy -Seconds 420
# ... run the test command here; it inherits the fence ...
$loops | Wait-Process
```

A single exe, fenced from outside: `cmd /c start "" /affinity <hexmask> <exe>` (Windows) or `taskset -c <cpus> <cmd>` (Linux). Get the mask with `scripts/fence-pick.ps1` / `scripts/fence-pick.sh`.

Every fenced run logs one line: `fenced-load: this run is on CPUs 18-19 (mask 786432, from boot-ranking)`.

## Per-machine config

`~/.config/fenced-load/fenced-load.conf` (or `$FENCED_LOAD_CONFIG`, or `config/fenced-load.conf` next to the scripts); each key can be overridden by `FENCED_LOAD_<KEY>`:

```ini
POOL=16-23       # CPUs load may use (default: all)
RESERVED=0-15    # CPUs load must never use (default: none)
FALLBACK=18-19   # weak pair used if the ranking can't be read (default: highest-numbered allowed core)
```

See `config/fenced-load.conf.example` (reference machine: Threadripper PRO 5945WX, CPUs 0-15 kept for interactive use and two desktop streams).

## How the ranking is read

**Windows (verified on Windows 11, Threadripper PRO 5945WX).** At boot the System log gets one `Microsoft-Windows-Kernel-Processor-Power` event **55** per logical CPU, with "Processor N in group G" and "Maximum performance percentage: X". X is the CPPC highest-performance figure; higher means more preferred. The picker takes the latest boot's batch (events within 5 minutes of the newest), groups CPUs into SMT pairs, scores each pair by its max, and picks the lowest score (ties go to the higher-numbered pair). On the reference machine: 12-13 and 20-21 = 144, 22-23 = 141, 16-17 = 138, 14-15 = 134, 18-19 = 131, ... 10-11 = 111. The intuitive "last core" (22-23) is the **3rd most preferred**, so the pick has to come from data.

**Linux (implemented and fixture-tested, NOT yet verified on hardware).** `/sys/devices/system/cpu/cpu*/acpi_cppc/highest_perf`, else `/sys/devices/system/cpu/cpufreq/policy*/amd_pstate_prefcore_ranking`. SMT siblings come from `cpu*/topology/thread_siblings_list`, so they don't have to be adjacent numbers. Fencing uses `taskset`.

**Topology.** On Windows SMT siblings are adjacent pairs (0+1, 2+3, ...). SMT is detected from core and logical counts; without SMT the fence is 1 CPU and 1 busy-loop.

**Limitation: Windows processor groups.** Only group 0 (CPUs 0-63) is handled, because `ProcessorAffinity` is a per-group mask. On machines with more than 64 logical CPUs, keep the pool inside group 0.

**Partial data is not trusted.** If any allowed CPU has no score, the fallback is used.

## Gotchas found the hard way

1. **Build daemons escape the fence.** Gradle, Kotlin compile, Bazel and similar daemons are long-lived and detached. A fenced script that reuses an existing daemon runs its work unfenced, and a daemon started inside the fence stays fenced for later unrelated builds. For fenced runs always use a private daemon registry (`$FENCE_GRADLE_ARGS` = `-Dorg.gradle.daemon.registry.base=<own dir> -Dorg.gradle.daemon.idletimeout=60000`) so the daemon is a fresh child. Never fence the shared daemon.
2. **Detached daemons are not in the script's process tree.** To verify or re-pin, also match them by their private-registry path on the command line (`-DaemonMatch`).
3. **Re-pinning a run already in progress**: `scripts/fence-repin.ps1 -Match 'repeat-load.sh' -DaemonMatch '<registry path>'` sets affinity on its tree and daemons. It's non-destructive. Never kill processes to "fix" load, and never edit a bash script while it runs (bash reads scripts incrementally).
4. **Results inside the fence aren't comparable with earlier unfenced runs.** Re-baseline flake rates, and label which runs were fenced.
5. **"Loaded" now means "the fence is busy"**, not "all cores busy". Say so wherever repeat counts are reported.
6. **Emulators and VMs stay outside the fence.** If they must be limited, pin them to the allowed pool, never the reserved range.
7. **Windows agent shells may block a foreground `sleep`.** Wait with a background until-loop.
8. **Other runtimes** sizing thread pools to the fence: JVM `-XX:ActiveProcessorCount` (set for you), .NET `DOTNET_PROCESSOR_COUNT=$FENCE_SIZE`, Go `GOMAXPROCS=$FENCE_SIZE`, Node `UV_THREADPOOL_SIZE=$FENCE_SIZE`, Python/numpy `OMP_NUM_THREADS=$FENCE_SIZE`, pytest-xdist `-n $FENCE_SIZE`. Most of these already respect affinity; set them when a tool reads the machine's core count directly.

## Verify

`scripts/fence-verify.ps1` (Windows) or `scripts/fence-verify.sh` (Linux; delegates to the .ps1 under Git Bash) starts a short fenced run (2 busy-loops, plus an optional real `-Task` on a private daemon). It lists every process from the run (tree walk plus `-DaemonMatch` daemons) with its affinity, and fails if any doesn't equal the mask. It also samples per-core load for 10 s: fence CPUs should be near 100%. The reserved range is reported, not asserted, since other work loads it too.

```powershell
pwsh scripts/fence-verify.ps1
pwsh scripts/fence-verify.ps1 -WorkingDirectory C:\src\app -Task 'gradlew.bat -Dorg.gradle.daemon.registry.base=%TEMP%\fl-verify :core:test' -DaemonMatch 'fl-verify'
```

`scripts/fence-pick.ps1 -Explain` prints the pick plus the whole per-CPU ranking.

## Adding this to a project

Add one line to the project's agent instructions (CLAUDE.md, AGENTS.md or similar):

> Load, stress and repeat-under-load runs use the `fenced-load` skill: scripts start with `. <path>/fenced-load/scripts/fence-load.sh || exit 1`, use `fence_busy` for synthetic load, and pass `$FENCE_GRADLE_ARGS` to Gradle. Ordinary builds and test suites use all cores.

And in the project's debugging doc, next to any flake-repro script: "This script is fenced (see fenced-load). Its 'loaded' results mean the fence was busy, not the whole machine."

## Files

| File | Purpose |
|---|---|
| `scripts/fence-load.sh` | Sourceable helper: pick, fence `$$`, read back, export vars, `fence_busy` |
| `scripts/Fence-Load.psm1` | PowerShell module: `Enable-Fence`, `Start-FenceBusy`, `Get-FencePick`, `Set-FenceAffinityTree`, ... |
| `scripts/fence-pick.ps1` / `fence-pick.sh` | Print `<mask-decimal> <cpus> <source>` |
| `scripts/fence-verify.ps1` / `.sh` | Prove the fence on this machine |
| `scripts/fence-repin.ps1` | Move a running run (+ daemons) into the fence |
| `config/fenced-load.conf.example` | Per-machine config example |
| `tests/` | `pwsh tests/Fence.Tests.ps1`, `bash tests/fence-pick.test.sh` |
