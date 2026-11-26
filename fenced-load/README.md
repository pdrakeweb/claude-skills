# fenced-load

An agent skill (Claude Code `SKILL.md` format) plus scripts that confine **deliberate CPU load** (busy-loops, stress and soak tests, repeat-under-load flake hunts, saturating benchmarks) to the machine's **least-preferred physical core**. Interactive use, desktop streaming, and the cores the OS favors for foreground work never have to compete with it.

- Picks the core the **processor itself ranks lowest** (Windows: CPPC "Maximum performance percentage" from boot-time Kernel-Processor-Power event 55; Linux: `acpi_cppc/highest_perf` or `amd_pstate_prefcore_ranking`), inside a configurable pool, never in a reserved range.
- Fences once at the top of a load script. Children inherit the affinity, so busy-loops, build tools and test workers all stay inside.
- **Fails closed**: if the fence can't be set and read back, the script stops. If the ranking can't be read, it uses a configured weak pair. It never runs unfenced.
- Ordinary builds and test suites are explicitly out of scope: they should use every core.

```bash
. fenced-load/scripts/fence-load.sh || exit 1   # fenced-load: this run is on CPUs 18-19 (mask 786432, from boot-ranking)
fence_busy 420
./gradlew $FENCE_GRADLE_ARGS :core:test --rerun
```

See [SKILL.md](SKILL.md) for the rule, configuration, gotchas (build daemons escaping the fence, re-pinning live runs) and verification.

## Install as a Claude Code skill

```bash
git clone https://github.com/pdrakeweb/claude-skills ~/src/claude-skills
ln -s ~/src/claude-skills/fenced-load ~/.claude/skills/fenced-load
mkdir -p ~/.config/fenced-load && cp ~/.claude/skills/fenced-load/config/fenced-load.conf.example ~/.config/fenced-load/fenced-load.conf   # then edit POOL / RESERVED / FALLBACK
pwsh ~/.claude/skills/fenced-load/scripts/fence-verify.ps1     # Windows
bash ~/.claude/skills/fenced-load/scripts/fence-verify.sh      # Linux
```

## Status

| Platform | Status |
|---|---|
| Windows 10/11, Git Bash or PowerShell 7 | Verified on a Threadripper PRO 5945WX (12C/24T, Windows 11) |
| Linux (taskset, sysfs CPPC / amd_pstate) | Implemented and fixture-tested, **not yet verified on hardware** |
| Windows > 64 logical CPUs | Only processor group 0 is handled |

## Tests

```bash
pwsh -NoProfile -File tests/Fence.Tests.ps1    # parser, pick rules, fail-closed (PowerShell + sh helper)
bash tests/fence-pick.test.sh                  # Linux picker against sysfs fixtures
```

## License

MIT
