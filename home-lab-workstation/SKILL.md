---
name: home-lab-workstation
description: House rules for working on a shared home-lab / build / gaming workstation that people also use interactively, often streaming desktops from it at the same time. Read before running builds, test suites, load or stress tests, emulators or VMs, GPU / LLM jobs, installs, service or driver changes, reboots, or anything touching remote-desktop or game-streaming software on such a machine. Covers CPU policy (builds use every core; deliberate load goes through the fenced-load skill), GPU sharing, what never to touch without asking, elevation, waiting, and config backups. Loads this machine's own profile (hardware, reserved cores, streaming stack, hands-off list) from machines/<hostname>.md.
---

# Home-lab workstation

A home-lab workstation is a **shared, interactive** machine. People sit at it or stream desktops from it (Sunshine/Moonlight, Apollo, RDP, Parsec) while agents build, test and run jobs on it. Anything you run competes with live video streams and people working. Be fast, but never starve the machine, and never surprise the people using it.

## 0. Load this machine's profile first

Run `hostname`, then read `machines/<hostname-lowercase>.md` next to this file. The profile has the hardware, which cores and GPU are reserved for people, the streaming stack and its ports, the hands-off list, and the local `fenced-load` config. **Profile rules override the defaults below.**

If there's no profile, follow the defaults, tell the user once that there isn't one, and offer to write one from `machine-profile.example.md` (inspect the machine read-only to fill it in).

## 1. CPU

**Builds and ordinary test suites use every core.** Compiles, Gradle/Kotlin/cargo/`make -j` builds, unit and integration suites, packaging, linting: anything that just finishes sooner with more parallelism. Don't limit its cores: a fast build that ends beats a slow one that lingers through someone's evening. Lower its priority instead.

**Priorities, lowest first: builds, then emulators and VMs, then people's apps.** On Windows that is `Idle`, `BelowNormal`, `Normal`. **Why:** a test on an emulator waits on a clock, and a build doesn't. At equal priority a full build starves it. Read the priority back from the process that does the work: a build tool's daemon may have been started earlier, by someone else, at another one.

**Deliberate load REQUIRES the `fenced-load` skill.** Busy-loops, `stress`, soak tests, fuzzers run as load, saturating benchmarks, "repeat this test N times under load" flake hunts, reproducing CI's limited cores: load the `fenced-load` skill and follow it. In short, load scripts start with `. <fenced-load>/scripts/fence-load.sh || exit 1`. That confines the run to the one physical core the CPU ranks lowest, outside the reserved range, and fails closed. Never hand-roll affinity masks or hard-code "the last core": on real CPUs the last core is often one of the most preferred.

**Long-running background work** (indexers, crawlers, batch conversions, model downloads with decompression) belongs outside the reserved cores too: use the profile's CPUs for background work, or lower the priority (`Start-Process -Priority BelowNormal`, `nice -n 10`).

**Emulators and VMs** get cores sized from need and supply each time one starts, unless the profile names a range:

- **Need:** how many this job runs at once, plus those already running, anyone's, times the logical CPUs each uses when busy (4 for an Android phone emulator).
- **Supply:** every logical CPU except the lowest-numbered ones, which always stay with people's apps: about a third, at least 4, but never more than half of a small machine. Hand out whole cores from the top down.
- **More need than supply:** a job of one always starts, sharing the emulators' cores, and says it will be slow. A job of two runs them one after the other, unless the test needs both at once: then it may borrow the missing CPUs from people's share, highest-numbered first and still at low priority, and says which. A job of three or more starts fewer. Never overfill quietly. Never move or stop someone else's.
- **Two at once only when the test is about two devices talking to each other.** Two OS versions can go one after the other.
- For Android, `start-emulator.ps1` in the `android-app-development` skill does all of this. Start Android emulators with `-no-window` when the desktop is locked or streaming.

**More hardware comes last.** Measure who uses the CPU first: leftover emulators and builds at the wrong priority look like too few cores. On a machine people also use, a separate build machine beats more cores.

## 2. GPU

- One GPU usually drives the desktops and encodes the streams (NVENC/AMF/QSV). Treat it as shared.
- Put CUDA / LLM inference / batch GPU work on a compute-only GPU if the profile lists one, unless the job needs the display GPU specifically.
- No GPU stress tests or long full-load jobs on the display GPU while anyone is streaming. Ask first.
- Don't change GPU driver modes (WDDM/TCC), clocks, power limits or drivers without asking.

## 3. Never without explicit OK

- **Reboots**, or anything that forces one (driver installs, some Windows features, firmware). A reboot drops every stream and every session on the box.
- The streaming stack: game-streaming hosts, virtual display drivers, multi-seat software, RDP wrappers, their configs and ports (exact paths in the profile).
- Restarting Remote Desktop Services / display managers: it can drop other people's sessions.
- Other people's accounts and sessions on the machine.
- Security settings: antivirus exclusions, Memory Integrity/VBS, firewall rules opened to the internet.
- Anything listed in the profile's hands-off section.

Ending another agent's or person's processes counts too. If something is hogging the machine, find out what it is, report it, and offer a non-destructive fix first (affinity, priority, `fenced-load`'s `fence-repin`).

## 4. How things work on these machines

- **Elevation (Windows):** agent shells run as the user, not elevated. For admin work, write a script that logs with `Start-Transcript`, launch it with `Start-Process pwsh -Verb RunAs -ArgumentList '-NoProfile','-ExecutionPolicy','Bypass','-File',<script>`, and tell the user a UAC prompt is waiting on their desktop. Read the transcript back afterwards. Screen-control tools can't click elevated windows or UAC.
- **Waiting:** foreground `sleep` may be blocked in agent shells. Run a background command with an until-loop, and let its completion notify you.
- **Scripts:** write multi-line scripts to files rather than inline heredocs (Windows quoting).
- **Config changes:** back up first, say where the backup is, and verify after. Prefer installers' unattended flags. Read any installer script before running it on a configured machine: generic installers often "fix" existing config (display drivers, ports) in ways that break a working setup.
- **Downloads:** official sources only. Check the published checksum or signature, and say when there isn't one.

## Writing a machine profile

Copy `machine-profile.example.md` to `machines/<hostname>.md`. Keep real profiles **out of public repos**: they name people, accounts, ports and hostnames. In this repo `machines/` is gitignored and meant to be a link to a private location.
