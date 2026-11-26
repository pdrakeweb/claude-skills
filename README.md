# claude-skills

General-purpose agent skills (Claude Code `SKILL.md` format), one folder per skill.

| Skill | What it does |
|---|---|
| [fenced-load](fenced-load/) | Confines deliberate CPU load (stress, soak, flaky-under-load test runs) to the machine's least-preferred physical core, picked from the CPU's own ranking, so it never competes with interactive use or desktop streaming. Fails closed. Windows verified; Linux implemented. |
| [home-lab-workstation](home-lab-workstation/) | House rules for agents working on a shared home-lab / build / gaming workstation that people also use and stream desktops from. Builds use every core, deliberate load goes through `fenced-load`, GPU sharing, never reboot or touch the streaming stack without asking, and how to handle elevation. Reads a per-machine profile. |

`home-lab-workstation` depends on `fenced-load`.

## Install

Clone once and link each skill into your skills folder:

```bash
git clone https://github.com/pdrakeweb/claude-skills ~/src/claude-skills
ln -s ~/src/claude-skills/fenced-load ~/.claude/skills/fenced-load
ln -s ~/src/claude-skills/home-lab-workstation ~/.claude/skills/home-lab-workstation
```

On Windows (PowerShell, no admin needed for junctions):

```powershell
git clone https://github.com/pdrakeweb/claude-skills $HOME\Source\claude-skills
New-Item -ItemType Junction -Path $HOME\.claude\skills\fenced-load -Target $HOME\Source\claude-skills\fenced-load
New-Item -ItemType Junction -Path $HOME\.claude\skills\home-lab-workstation -Target $HOME\Source\claude-skills\home-lab-workstation
```

Then:
- fenced-load: copy `fenced-load/config/fenced-load.conf.example` to `~/.config/fenced-load/fenced-load.conf`, set your pool and reserved CPUs, and run `scripts/fence-verify.ps1` (Windows) or `scripts/fence-verify.sh` (Linux).
- home-lab-workstation: write `home-lab-workstation/machines/<hostname>.md` from `machine-profile.example.md`. `machines/` is gitignored, so keep real profiles somewhere private and link the folder in.

## License

MIT
