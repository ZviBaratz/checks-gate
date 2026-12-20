# checks-gate

One gate for heavy check suites, shared by every shell of one user. Each `checks` call waits its
turn, then runs its command contained in a capped systemd slice, so suites started in parallel
stop starving each other and the desktop.

```bash
checks -- pytest -q
checks --needs-mib 3000 -- npm test
checks --status
```

It is for a workstation where several shells, editors or coding agents start test suites,
linters and builds at the same time, and memory is what runs out. The queue and the slice
belong to one user: another user's calls have their own.

## What is heavy

- **Heavy:** a test run, a build, a linter or type-check, or `pre-commit` on all files, that runs 30 s or more. A whole
  suite, a build, a type-check of the tree and `pre-commit` on all files are wrapped from the first run, anything else once
  the hook has named it.
- **Light:** under 30 s, whatever its kind. What a session has seen end well under 30 s it runs directly.

"The hook" is a hook of the agent's harness that names a bare run of these kinds that ran 30 s or more;
this repository ships none.

The list's one home is the skill's "Heavy" and "Light" lines, [skills/checks/SKILL.md](skills/checks/SKILL.md);
`scripts/test-skill.sh` fails when this README or the guide says them otherwise.

## What it promises

- **Containment is proved, not assumed.** Every run is a transient scope in `checks.slice`
  (`CPUWeight=20`, `MemoryHigh=6G`, `MemoryMax=8G`, `MemorySwapMax=2G`). The run reads its own
  cgroup and the slice's limits back from the kernel's files, and the journal says
  `contained=yes` only when both are what they should be.
- **A slot outlives the gate.** A run is admitted only when the runs still alive leave room for
  it, and two things say what is alive: the run records, and the slice's own `populated` state. A
  `checks` killed with SIGKILL does not free the machine while the command it started still runs.
- **A command is never run twice.** When no scope can be made, the command runs once, in place,
  uncontained, and the journal and the caller are told.
- **A run starved of memory does not hold the queue.** At the slice's memory and swap limits the
  kernel can throttle a run to a crawl, and does not kill it. `checks` stops a run that has
  stalled there for ten minutes.

## How a call is admitted

- **A queue, in order of arrival,** but for the two exceptions below. An `--exclusive` call (a
  measurement that wants the machine to itself) goes ahead of heavy ones.
- **Two runs at a time, within a memory budget.** A second run starts beside a live one when
  both fit 6144 MiB, each live run counted at its need or at what it has used so far, whichever
  is more. A run that needs more, and an `--exclusive` one, runs alone.
- **A call that fits may pass a head that cannot start,** for ten minutes from the head's first
  wait on memory or on the budget. After that nothing passes it.
- **Live free memory.** MemAvailable must be at least 2048 MiB plus the command's need:
  `--needs-mib`, else a row of the needs table, else 1536 MiB.
- **Windows and holds.** A workflow can register files that mean "I have the machine"; while one
  exists, nothing is admitted.

A call that waits more than an hour gives up with 75 and runs nothing. What it waits while an
`--exclusive` run has the machine is not counted: a measurement may be long, and a call behind one
keeps its place.

## Exit statuses

| status | meaning | what a caller does |
|---|---|---|
| the command's own | the command ran | read it as usual |
| 75 | not run | report it; do not rerun the command without `checks`. If it waited the hour, queue it again through `checks`, once |
| 124 | stopped at the run limit (two hours) | report a stop by the gate, not a test failure |
| 122 | stopped after ten minutes starved of memory, at the slice's limits | not a test failure; do what its `checks:` line says (usually fewer parallel jobs), then run it again |
| 137, with a `checks:` line that says `killed` | the run was killed by SIGKILL | report a kill, not a test failure; the line says whether the slice counted an OOM kill. If it says another run was live beside it, run it again once through `checks` |
| 64 | usage error | fix the call |
| 128 + N | ended by SIGTERM, SIGINT or SIGHUP: `checks` itself interrupted, journaled `interrupted`; or the command's own, a signal from outside the gate (earlyoom's SIGTERM, say) to the command or to a process whose status it passes on, journaled `ended`. No `checks:` line names either | `interrupted`: as for any interrupted command. `ended`: read it as the command's; report a signal from outside the gate, not a test failure |

## Requirements

- Linux with cgroup v2.
- A systemd **user manager**, version 254 or later, with `cpu` and `memory` delegated to it
  (`Delegate=` on `user@.service`; recent distributions do this by default).
- Kernel 5.19 or later for the peak memory the journal records; on an older one that column
  is empty.
- bash 5.1 or later; `flock` and `setsid` (util-linux), `pgrep` (procps), GNU `find` (findutils),
  an `awk` that splits records at a NUL (mawk 1.3.4 does; BusyBox's does not), and coreutils, whose
  `sort` and `date -d` it uses.

## Install

```bash
git clone https://github.com/ZviBaratz/checks-gate.git
cd checks-gate
./install.sh          # links ~/.local/bin/checks and ~/.config/systemd/user/checks.slice
./install.sh --check  # reports what is in place, changes nothing
```

`install.sh` makes links into the checkout, never copies, and never enables or starts anything:
the slice starts with the first run's scope. `./install.sh --remove` takes the links away.

**For coding agents,** [skills/checks/SKILL.md](skills/checks/SKILL.md) says when and how to call `checks`, and what to do on each
status. Link it into the agent's skills, so that it stays this checkout's: for Claude Code,
`ln -s "$PWD/skills/checks" ~/.claude/skills/checks`. `install.sh` does not.

## What it is not

- **Not enforcement.** It gates only what is run through it. A command started without
  `checks` is not queued, throttled or counted.
- **Not a job scheduler.** It runs one command in the foreground, with its output and status
  passed through, and has no background jobs, no retries and no remote execution.
- **Not a boundary.** A child the command starts through the service manager (a `systemd-run`
  of its own, a D-Bus-activated service) leaves the scope. And a caller can step around the
  queue on purpose: through its own environment (`XDG_RUNTIME_DIR`, `XDG_CONFIG_HOME`, `HOME`,
  or the test seams' `CHECKS_TEST_ROOT`), or by setting `CHECKS_ADMITTED` to name its own
  shell or a scope it started itself, which makes the call a nested one that runs at once. The
  guide lists what each does and what is planned.

## Status

0.1.0 is the gate as it was built and run on one machine. Its limits, the memory floor and the
needs table are that machine's, written as constants. A later version is planned to make them
configurable, without any setting a caller could change from its own environment.

## Documentation

- [docs/guide.md](docs/guide.md): using and operating it — options, the journal, windows and
  holds, the needs table, nesting, the fallback, and the known gaps. "Other machines" is how the
  laptop can show what a build server runs, and how to add one.
- [docs/design.md](docs/design.md): why it is built this way.
- [SECURITY.md](SECURITY.md): reporting a way around the gate.

## Testing

```bash
bash scripts/test-checks.sh      # hermetic: stubs systemd-run and systemctl
bash scripts/test-checks-format.sh   # hermetic: the files other programs read, and the labels
bash scripts/test-checks-link.sh     # hermetic: the link to another machine, with a stand-in for ssh
bash scripts/test-install.sh     # hermetic
bash scripts/test-skill.sh       # hermetic: the skill names the options, statuses, limits, messages and columns the code has, and the list of what is heavy
# Against the real user manager. Run it directly, never through checks:
systemd-run --user --scope --quiet -p CPUWeight=20 bash scripts/test-checks-systemd.sh
```

## Licence

MIT. See [LICENSE](LICENSE).
