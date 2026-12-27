# Machine profile: example-host

Copy to `machines/<hostname>.md` (lowercase hostname). Keep real profiles private.

## Who uses it

- Owner streams the console session with Sunshine (Moonlight clients).
- A second person streams their own desktop through a multi-seat setup (RDP session + Apollo).
- Agents run builds, tests, emulators and LLM jobs here.

## Hardware

| Part | Detail | Use |
|---|---|---|
| CPU | 12 cores / 24 threads, logical CPUs 0-23, SMT siblings adjacent | builds, tests |
| RAM | 64 GB | |
| GPU 1 | Display GPU (WDDM) | desktops + stream encoding; shared |
| GPU 2 | Compute-only GPU (optional) | CUDA / LLM / batch |
| OS | Windows 11 Pro | |

## CPU reservations and fenced-load

- Reserved for people and streaming: CPUs 0-15.
- Allowed pool for load and long background work: CPUs 16-23.
- Emulators and VMs: only if this machine needs a fixed range, add a line `- Emulators: CPUs <first>-<last>`. It wins over the sizing in `SKILL.md` §1. Without it, Android's start script uses the allowed pool above.
- `~/.config/fenced-load/fenced-load.conf`:
  ```ini
  POOL=16-23
  RESERVED=0-15
  FALLBACK=18-19
  ```
- Current data-driven pick: run `pwsh <fenced-load>/scripts/fence-pick.ps1 -Explain` and record it here.

## Streaming stack (hands off without asking)

| Component | Where | Ports |
|---|---|---|
| Game-streaming host | `C:\Program Files\<host>` (service) | 47984-48010 |
| Virtual display driver | `C:\<vdd>\settings.xml` | |
| Multi-seat service + its streaming instances | `C:\Program Files\<multiseat>` | dashboard, per-seat port blocks |
| RDP wrapper | `C:\Program Files\<wrapper>` | 3389 (LAN only) |

## Hands-off list

- Accounts: `<seat-account>` (second person's seat).
- Never reboot without the owner's OK.
- Memory Integrity stays on.

## Notes

- Backups of streaming configs live in: `<private backup location>`.
- Known quirks: `<installer X overwrites Y; restore from Z>`.
