# Guide

What `checks` does and does not do, how to install it, how to call it and read what it says,
and how it is tested. The reasoning behind each choice is in [design.md](design.md). The
[README](../README.md) is the short version.

## What it does

`checks` is one gate for heavy check suites on a workstation where many shells and agents share
the memory: what [is heavy](#what-is-heavy) is below. Each call:

1. takes a ticket in one queue, shared by every shell and project of the user;
2. waits until no registered window or hold blocks it, it is next in the queue or may pass the
   call that is, there is room for it beside the runs still alive, and `MemAvailable` is at least
   a floor plus the command's need;
3. runs the command in a transient systemd scope in `checks.slice`, which gives it a low CPU
   weight and a memory ceiling;
4. checks from the kernel's own files that the command ran where it was meant to, and journals
   the run.

The command runs in the foreground. Its stdin, stdout and stderr are the caller's, and the exit
status is the command's own, apart from the few statuses listed under "Exit status".

What it does not do:

- **It enforces nothing.** A suite is gated only when its caller runs it through `checks`.
  Nothing rewrites commands, and CI or a server runs the same scripts without the gate.
- **It is not meant for light work:** what [is light](#what-is-heavy) is below.
- **It never runs a command twice.** A call runs its command at most once: contained, or, when
  no scope could be made, once in place.
- **It is not a job queue.** There is no daemon, no submit-and-poll, and no state that outlives
  a reboot except the journal.
- **It learns nothing from past runs.** A command's need comes from the call, a table, or a
  default.
- **It runs at most two heavy commands at a time, for one user, on one machine.** The queue lives in the
  user's runtime directory and the slice in the user's own systemd manager, so another user's
  calls have a queue and a slice of their own.

## What is heavy

- **Heavy:** a test run, a build, a linter or type-check, or `pre-commit` on all files, that runs 30 s or more. A whole
  suite, a build, a type-check of the tree and `pre-commit` on all files are wrapped from the first run, anything else once
  the hook has named it.
- **Light:** under 30 s, whatever its kind. What a session has seen end well under 30 s it runs directly.

"The hook" is a hook of the agent's harness that names a bare run of these kinds that ran 30 s or more;
this repository ships none.

These are the skill's "Heavy" and "Light" lines, [skills/checks/SKILL.md](../skills/checks/SKILL.md), the
list's one home. `scripts/test-skill.sh` fails when this guide or the README says them otherwise.

## Requirements

- **Linux with cgroup v2.** `stat -fc %T /sys/fs/cgroup` prints `cgroup2fs`.
- **bash 5.1 or later.** Every wait is `wait -n -p`, which bash 5.1 added. On an older bash
  `checks` exits 75 without running anything.
- **A systemd user manager, version 254 or later** (`systemctl --version`). Each run's scope is
  made with `systemd-run --expand-environment=no`, which arrived in 254. On an older systemd no
  scope can be made, and every run falls back to running once in place, uncontained (see
  "When no scope can be made").
- **The `cpu` and `memory` controllers delegated to the user manager.** This must list both:
  ```bash
  cat /sys/fs/cgroup/user.slice/user-$UID.slice/user@$UID.service/cgroup.controllers
  ```
  Without them the slice has no limit files, and every heavy run is journaled
  `limits-mismatch`.
- **Pressure stall information** (`/proc/pressure/memory` exists) and more swap than the slice may
  use (2 GiB), to tell a starved run. Without either, no run is stopped as starved, and nothing
  else changes.
- **Kernel 5.19 or later** for `memory.peak`. On an older kernel the journal's `peak_mib` is
  empty. Nothing else changes.
- **`XDG_RUNTIME_DIR`** set to an absolute path, as a login session sets it. Without it, as
  under cron, `checks` exits 75.
- **Tools:** `flock` and `setsid` (util-linux), `pgrep` (procps), GNU `find` (findutils: `-printf`
  and `-newerct`), an `awk` that splits records at a NUL (mawk 1.3.4 does; BusyBox's does not, and
  with it a run is never told what it left in memory), `sort`, a `date` that takes `-d`,
  and a `stat` that takes `-c %.3Y` (GNU coreutils' do both).

## Installing

```bash
./install.sh            # link the command and the slice, then reload the user manager
./install.sh --check    # report what is in place; changes nothing
./install.sh --remove   # remove the two links, then reload the user manager
```

- **It links two files,** then runs `systemctl --user daemon-reload` so the user manager loads
  the slice, and checks that it did: a manager that answers without the slice loaded (it reads
  units from its own `XDG_CONFIG_HOME`) makes the run exit 1. `~/.local/bin` must be on the
  callers' `PATH`.
  - `~/.local/bin/checks` → `bin/checks`;
  - `~/.config/systemd/user/checks.slice` → `systemd/checks.slice` (`$XDG_CONFIG_HOME` moves it).
- **It never enables or starts anything.** The first heavy run's scope starts the slice.
- **It replaces nothing of yours.** A file at a link's place that is not a link into this
  checkout is left as it is, reported, and the run exits 1. `--remove` leaves it too.
- **It refuses below the floor:** systemd below 254, where every run would fall back to running
  uncontained, or bash below 5.1. It also refuses a checkout that is not whole, or whose
  `bin/checks` is not executable. It then exits 2 and links nothing.
- **`--check` changes nothing.** It reports systemd's and bash's versions against the floor,
  cgroup v2, whether `cpu` and `memory` are delegated to the user manager, each link, whether the
  command starts, and whether the user manager has the slice loaded.
- **Exit status:** 0 done (for `--check`, everything in place), 1 something is not in place, 2
  could not run, 64 a usage error.
- **The links point into the checkout.** `bin/checks` finds `lib/` beside itself through the
  link, so moving or deleting the checkout breaks the command.
- **Update the checkout while nothing runs or waits.** A call starts its inner stage by the path
  it resolved when it started. A call queued before an update pairs its old outer stage with the
  new inner stage. If the run record's format has changed, the inner stage refuses, and the
  command runs once in place, uncontained. `checks --status` shows whether anything runs or
  waits.

## Calling it

```
checks [--needs-mib N] [--label TEXT] [--] COMMAND [ARGS...]               heavy work: wait, then run contained
checks --exclusive [--needs-mib N] [--label TEXT] [--] COMMAND [ARGS...]   a measurement: the machine to itself
checks --status                                                            read-only: runs, queue, windows, slice, memory
checks --help
```

```bash
checks -- pre-commit run --all-files
checks --needs-mib 3000 -- cargo test
checks --label 'unit tests' -- make test
checks --exclusive -- ./scripts/benchmark.sh
checks --status
```

| Option | Meaning |
|---|---|
| `--needs-mib N` | the memory the command needs, in whole MiB, at most 8192. Default: the needs table, else 1536 |
| `--label TEXT` | what the journal, the queue and `--status` call the run. It may not be empty, and [a stop's words in it get a hyphen](#the-label) |
| `--exclusive` | run alone and unthrottled, for a measurement |
| `--status` | print the gate's state and exit. It takes no other option and no command |
| `--` | ends the options. The next word is the command, even one that starts with `-` |
| `-h`, `--help` | print the usage and exit 0 |

- **Options come before the command.** The first word that is not an option starts the command,
  and every word after it is the command's.
- **The caller wraps, never the script.** A script does not call itself through `checks`;
  whoever runs it does. CI and servers then run the same scripts without the gate.
- **A waiter says why it waits**, on stderr:
  - `waiting:` when it first waits;
  - `now waiting:` whenever the reason changes;
  - `still waiting:` every 10 minutes while the reason stays the same.

  Each line names what blocks it (a hold, a window, the call ahead, the live run, memory) and
  for how long. A waiter polls every 10 s.
- **A waiter holds no lock.** Only an admitted call holds a slot.
- **A call moved to the background keeps its place.** The ticket belongs to the `checks`
  process, not to the terminal. A shell, or an agent's shell tool, that moves a long call to the
  background does not lose its turn.
- **What a run leaves behind is stopped.** When the command returns, anything it started that
  still runs (a compiler cache server, a build daemon, a dev server) gets SIGTERM, then SIGKILL
  10 s later, and `checks` prints `stopped N processes the command left running when it
  returned`. Start a daemon that must outlive the run outside `checks`.

### The label

- **`--label`**, else the basename of the command's first word, plus its second word when that
  is a subcommand (lower-case letters, `_` and `-`, at most 20 characters: `make test`,
  `npm test`) or names an existing file (then its basename: `bash test-x.sh`).
- **What only starts another command is skipped first**, one inside the other:

  | Command | Label |
  |---|---|
  | `env SECRET=x make test` | `make test` |
  | `timeout -k 5 600 npm test` | `npm test` |
  | `systemd-run --user --scope -p CPUWeight=20 cargo test` | `cargo test` |
  | `python3 -m pytest -q` | `pytest` |
  | `bash -c 'cd web && npm test \| tail'` | `npm test` |
  | `bash -x scripts/test-x.sh` | `bash test-x.sh` |

- **A subcommand that only starts a script of the project's is followed by that script's name:**
  `npm run lint` is `npm run lint`, where it was `npm run`. So for `npm run`, `npm run-script`,
  `pnpm run`, `pnpm run-script`, `yarn run`, `bun run` and `deno task`. The name passes the rule a
  subcommand passes, so `npm run build:prod`, `npm run test2` and `npm run --silent lint` stay
  `npm run`. A command's need is not looked up by it.
- **In doubt, the label is the wrapper's own name.** An option `checks` does not know ends the
  search, since its argument could be taken for the command. So does a quote, a `$` or a
  redirection in a `bash -c` string before the command's name: `bash -c 'cd "$DIR" && make'` is
  `bash`. Commands that only prepare, such as `cd`, `set` and `mkdir`, are passed over there. The code of `python -c` never shows. Give such a call a `--label`.
- **The label is never the whole command line**, which can carry secrets in assignments, flags
  and URLs. `curl -u user:pass …` is `curl`.
  - A second word with a digit or a `:` in it is left out, since a token nearly always has a digit
    and `user:password` a colon: `make e2e` is `make`. So is the second word of `echo` and `printf`.
  - A first word that is really an assignment, a URL or a whole command line
    (`checks -- 'TOKEN=x make'`) is not shown, unless a file has that name. The label is then
    `command`.
  - **What is left:** a secret of at most 20 lower-case letters, `_` and `-`, given as a program's
    very first argument, reads as a subcommand, and given as the script `npm run` or the like starts,
    as that script's name.
- **A label never says what a stop says.** A caller tells a stop of the gate from its command's own
  status by the words `not run`, `stopped at the run limit`, `stopped: starved` and `killed` on a
  `checks:` line, and a waiting line quotes the labels of other calls. So in a label such words, in any
  letter case, get a hyphen: `--label 'mutant killed-never'` is `mutant kill-ed-never`, and `not run` is
  `not-run`. A newline, a tab or another control character becomes a space. The journal, the queue and
  `--status` have the label in the same form.
- **The scope is described as `checks: <label>`**, since the command line can carry secrets. Without
  `--description=`, systemd would write all of it into the user journal.

### Exclusive runs

- **It goes ahead of every heavy ticket** and waits for the running suite to end, so no new
  heavy run starts while it waits. Windows, holds, the memory floor and the hour's limit apply.
- **It runs in a scope of its own in `app.slice`**, beside the user's applications: no CPU
  throttle and no memory ceiling.
- **Its numbers are not comparable** with ones taken in place, or in `checks.slice`. The
  journal's `contained` column says which kind each run was.
- **Inside a heavy run it is refused with 64.** It would measure the throttle.
- **A call behind one keeps its place.** While an exclusive run is live and its `checks` is alive,
  what a call waits is not counted toward the hour's limit, whatever else it waits on then. Every
  waiting call's line, the head's and those behind it, says
  `a measurement has the machine to itself: nothing starts beside it, and this wait is not counted toward giving up`,
  and its `ended`, `gave-up` or `interrupted` line holds `behind_exclusive_s=N` in `detail` (not
  its `started` line). So keep a measurement short: every other call waits for as long as it runs,
  up to the two-hour run limit for each measurement, and measurements queued one after another add
  up, with no bound on the sum.
- **Behind a measurement whose `checks` is gone, the wait is counted.** Nothing then enforces its
  run limit (a run in place, or a scope that could not be stopped), so a call behind it gives up at
  the hour as before, and `--status` says `a measurement whose checks is gone holds the machine`.
- **A call made from inside one is not behind it.** A `checks` call from the measurement's own
  command that did not inherit its admission queues as a fresh call, and the run waits for the call
  that waits for the run. Its wait is counted, it gives up at the hour, and its line says
  `this call was made from inside it`. It is known by a stale `CHECKS_ADMITTED` that names the run,
  or by the run's `checks` among its ancestors.

### Two runs at once

Up to two heavy runs are live together, when both fit a memory budget of 6144 MiB: the line at
which `checks.slice` starts to throttle what is in it.

- **A live run counts at its need, or at what it has used so far when that is more.** That is its
  scope's `memory.peak`. Most calls state no need, and the default of 1536 MiB does not see a suite
  that grows to 4 GiB. Its peak does.
- **A second run starts when the two together are within the budget.** With nothing live any run
  starts, whatever its need: a run that needs more than the budget runs alone.
- **Nothing starts beside a run that cannot be counted:** a run in place, or a run whose
  `memory.peak` cannot be read. **Nor beside an `--exclusive` run,** which is a measurement: the wait
  line says that, not that its memory cannot be counted. An `--exclusive` call still waits until
  nothing is live.
- **A call that fits may go past the head of the queue,** when the head could not start now. That
  holds for 10 minutes from the head's first wait on memory or on the budget: the two waits a
  smaller call does not share. A head behind two live runs has not begun them, since nothing could
  pass it then. After them nothing passes it, and the calls behind it wait their turn. An
  `--exclusive` head is never passed.
- **Calls that go past the head do not go in their order of arrival.** Each decides for itself at
  its own poll, so of two that fit, the one whose poll comes first starts first.
- **`--needs-mib` is what keeps two large runs apart from their start.** Claim what the run uses. A
  claim that is too large makes the run wait for a quiet slice. One that is too small lets a second
  run start beside it before its real use shows.

A call that does not fit says so:

```
checks: cargo test — waiting: live run: heavy 'pre-commit run', pid 41210, for 3m, scope checks-41187-912345.scope; no room beside it for this run's need of 3000 MiB in the budget of 6144 MiB (3410 MiB counted)
```

## Exit status

| Status | Meaning | What the caller does |
|---|---|---|
| the command's own | it ran: contained, or once in place | read it as the command's |
| **75** | **not run.** `checks` gave up without running the command | **report it, and do not run the command without `checks` instead.** If it waited the hour, queue it again through `checks`, once |
| 124 | the run outlived the run limit (two hours) and was stopped; a `checks:` line says so | report a stop by the gate, not a test failure |
| 122 | the run was starved of memory for ten minutes and was stopped; a `checks:` line says so | not a test failure. Do what the line says before running it again: usually, give it less to do at once, such as fewer parallel jobs (`cargo test -j1`) |
| 64 | a usage error | fix the call |
| 137 with a `checks:` line that says `killed` | the run was killed by SIGKILL; the line says whether the slice counted an OOM kill | report a kill, not a test failure. If the line says another run was live beside it, run it again once through `checks` |
| 128 + N | ended by SIGTERM, SIGINT or SIGHUP (N = 15, 2 or 1): `checks` itself interrupted, journaled `interrupted`; or the command's own, a signal from outside the gate to the command or to a process whose status it passes on, journaled `ended` ("A kill from outside the gate is not named"). No `checks:` line names either | `interrupted`: as for any interrupted command. `ended`: read it as the command's; report a signal from outside the gate, not a test failure |

**75 is given for any of these**, and every give-up line ends `not run; report it, and do not
rerun the command without checks`:

- an hour's wait, not counting what it waited while an exclusive run was live ("Exclusive runs");
- no `XDG_RUNTIME_DIR`;
- a runtime directory it cannot make, or refuses: a symlink, not a directory, owned by another
  user, or writable by group or others;
- a ticket or a run record it could not write;
- a module it could not load;
- a bash older than 5.1.

**64 is given for** an unknown option, a missing command, an empty `--label`, a need that is not
a whole number or is above 8192 MiB, `--status` with anything else, and `--exclusive` inside a
heavy run.

**137** is the status of any process killed by SIGKILL, so the `checks:` line marks the gate's
verdict:

- **an OOM kill counted in the slice's `memory.events`:** killed at the 8G ceiling, journaled
  `oom-kill`. The ceiling is for the two runs together, and the kernel kills the largest process
  in the slice: either run may be the one killed, also the one that did not grow. A run killed
  beside another is told so. For an exclusive run the count is `app.slice`'s, shared with every
  application, and the line says so;
- **no OOM kill counted:** the line points at `journalctl -u systemd-oomd`, which kills with
  SIGKILL without counting one.

**122** is given when, for ten minutes in a row, `checks.slice` was at its `MemoryHigh` with its
`MemorySwapMax` used up, and the run was stalled on memory for at least 3% of the last minute.
The kernel does not kill such a run. It would crawl, with every other call waiting behind it.
The line gives the readings:

```
checks: cargo test — stopped: starved of memory for 10m at the limits of checks.slice (memory 6144 of 6144 MiB; swap 2047 of 2048 MiB, 1228 of it this run's own; stalled 12.88% of the last minute); rerun as it is, it would likely starve again: give it less to do at once, such as fewer parallel jobs
```

- **When most of the swap is not the run's own,** the line says so instead, and whose it is:
  - **a run still live beside it** holds at least as much of the rest as ended runs left. The line
    gives that run's share and says to rerun once it has ended. It does not say the run would
    starve again;
  - **runs that have ended** left most of the rest, for example as files in a `/tmp` held in
    memory. A smaller run would starve too, until those files are gone. The line names up to three
    folders that the journal says such runs left and that still hold a file from then, the largest
    first. A folder emptied since, or removed and made again, is not named: clearing it would free
    nothing;
  - **the other run's share cannot be read:** the line blames nobody, and says to rerun once that
    run has ended.
- **A higher `--needs-mib` does not help.** It changes when a run is admitted, not how much it may
  use.
- **Only heavy runs in a scope are watched.**
- **Of two starved runs the one admitted later is stopped first.** While the later one is stalled
  too, the earlier one's time towards its stop does not count: it is held, and goes on once the
  later run is stopped or gets on. A later run whose `checks` was killed spares nothing, since
  nobody would stop it.

**128 + N:** while waiting, the ticket is removed; while running, the run is stopped. Both are
journaled `interrupted`. No other signal is trapped. One that ends a waiter, SIGQUIT for
example, leaves its ticket for the next caller to remove as stale, and journals nothing.

A command that itself exits 75, 122, 124 or 64 has the same status as the gate. The journal tells
them apart.

## What a run leaves in memory

Where `/tmp` is held in memory, a file a run writes there stays charged to `checks.slice` after the
run has ended. Every later run then has that much less of the slice's memory and swap, until the file
is deleted. A heavy run that leaves 64 MiB or more in files is told so on stderr when it ends, however
it ends:

```
checks: npm test — left 764 MiB in memory when it ended, most likely /tmp/suite-05h1st (762 MiB); until they are deleted, every later run has that much less of the memory and swap of checks.slice
```

- **The size is measured:** what the slice holds in swap and in files in RAM, after the run less
  before it.
- **The folder is a guess:** of the entries of `/tmp`, `/dev/shm` or `$XDG_RUNTIME_DIR` in which
  files were written during the run, the one where what was written comes closest to that size, if it
  is between half and 110% of it. The line names the deepest folder in that entry that holds all those
  files: a run that wrote below `/tmp/pytest-of-you/pytest-7` is told that folder, not
  `/tmp/pytest-of-you`, which other runs share, unless something else of yours wrote in that shared
  folder while it ran. `checks` cannot tell whose a file is.
- **When no entry fits, all of them together decide.** If what was written in them adds up to at least
  half of the size, the line says the files are spread over several places, or in a folder that holds
  more than that. If it adds up to less, the size is not the files': the kernel's figure can be late and
  still count files the run has deleted itself, or hold shared memory the run did not write. The line
  then says what the files hold, when that is 64 MiB or more, and nothing when it is less. The journal
  keeps the rest, or all of it when nothing is said, as `unplaced_mib=N`.
- **A control character in a folder's name is shown as a space,** here and in the advice to a starved
  run, so a name cannot break the line. The journal keeps the name as it is, except a line break or
  a tab, which become a space there too.
- **`checks` deletes nothing.** The files may be wanted.
- **The journal keeps what the line said,** as `left_mib=N left_path=PATH` in `detail`, without the path
  when no folder was named:

```bash
grep -o 'left_mib=.*' ~/.local/state/checks/journal.tsv
```

## `checks --status`

It is read-only. It makes no file or directory, takes or waits on no lock, and removes nothing
stale. It prints five sections, for example:

```
live runs
  heavy 'pre-commit run', pid 41210, for 3m, scope checks-41187-912345.scope, needs 1536 MiB
  budget: 3410 of 6144 MiB counted, 1 of 2 slots held

queue, in admission order
  1. heavy 'cargo test', pid 41355, needs 3000 MiB, waiting: live run: heavy 'pre-commit run', pid 41210, scope checks-41187-912345.scope; no room beside it for this run's need of 3000 MiB in the budget of 6144 MiB (for 2m)
  the head first waited on memory or the budget 2m ago, with 0 behind it; a call that fits may pass it for another 8m

windows and holds
  no windows registered
  nothing blocks

slice checks.slice
  cpu.weight 20 (expected 20) ok
  memory.high 6442450944 (expected 6442450944, 6G) ok
  memory.max 8589934592 (expected 8589934592, 8G) ok
  memory.swap.max 2147483648 (expected 2147483648, 2G) ok

memory
  MemAvailable 9120 MiB, floor 2048 MiB
```

- **A run whose `checks` was killed** reads `its checks is gone`. A slice populated by a run no
  record explains is named too.
- **`budget:`** says what the live runs count for and how many of the two slots they hold, or that
  one of them is a measurement or cannot be counted, so that nothing starts beside it, and of a
  measurement whose `checks` is gone, that a wait behind it is counted. It is absent when nothing is
  live.
- **`the head first waited`** is printed for a head that has waited on memory or on the budget:
  how long ago it first did, how many calls are behind it, and for how long a call that fits may
  still pass it. A head that has only waited for a slot has no such line.
- **A ticket nobody has touched for 60 s** is marked `stalled`: its owner is stopped or starved,
  and the queue passes over it without removing it.
- **A registered directory that is gone** is named under windows and holds.

It exits 0, or 2 when the runtime, queue or runs directory exists and cannot be read. It then
says so, and still prints the sections that do not need it.

## The journal

`~/.local/state/checks/journal.tsv` (`XDG_STATE_HOME` moves it) holds one tab-separated line per
event, with no header line. `checks` makes its directory with mode 0700.

```bash
tail -n 20 ~/.local/state/checks/journal.tsv | column -t -s $'\t'
awk -F'\t' '$2 == "gave-up"' ~/.local/state/checks/journal.tsv     # every call that did not run
```

| Column | Holds |
|---|---|
| `time` | local time, ISO 8601 with the offset |
| `event` | one of the events below |
| `kind` | `heavy` or `exclusive` |
| `label` | the run's label |
| `checkout` | the name of the nearest directory, from the working directory up, that holds `.git`; else the working directory's own |
| `pid` | the `checks` process |
| `need_mib` | the need it was admitted with |
| `waited_s` | seconds waited, counted poll by poll |
| `reason` | the last reason it waited on |
| `exit` | the call's status |
| `contained` | where the command ran: see below |
| `run_s` | seconds run, counted poll by poll |
| `peak_mib` | the scope's `memory.peak`, page cache included; empty when unknown |
| `leftovers` | how many processes were stopped after the command returned |
| `detail` | what a placement check found, the reason for a fallback, the `CHECKS_ADMITTED` a nested call honoured, or why one was stale; `starved_s=N`, the longest the run starved in a row, when it did, with `starved_total_s=N`, all the seconds it starved, and `starved_breaks=N`, how often that time was broken while the run went on; after a break, for each of `breaks_memory=N`, `breaks_swap=N` and `breaks_stall=N` that is not 0, how many breaks found the slice under its memory limit, under its swap limit, or the run hardly stalled (one break can count under several), and `breaks_unread=N` when a file could not be read, or a limit of the slice was `max`; `beside=N`, how many other runs were live when it started or when it ended, whichever is more, when any were; `passed_head=1` when it started ahead of the head of the queue; `behind_exclusive_s=N`, the seconds of its wait spent while an exclusive run was live and its `checks` alive, on a `gave-up` or `interrupted` line too, when there were any; and `left_mib=N left_path=PATH`, what it left in memory and most likely where, from 64 MiB; before them, or in their place, `unplaced_mib=N`, what no file written during the run accounts for, which the run is not told. The path is last, as it may hold spaces |
| `repository` | the repository the call ran in, so that worktrees of one repository count as one. In a git checkout, or a linked worktree of one: its origin's `owner/name`, the last two segments of the origin's path, with the host and any user or token left out. When the origin names none, or there is no origin: the main checkout's full path; for a submodule, or a repository made with `git init --separate-git-dir`, the path of its git directory. Anywhere else: the working directory's full path. A path starts with `/` and an `owner/name` never does. Lines written before this column was added end at `detail` |

- **Events:** `started`, `ended`, `gave-up`, `interrupted`, `nested`, `stale-admission`,
  `run-limit`, `starved`, `oom-kill`.
- **A run that started ends with exactly one** of `ended`, `run-limit`, `starved`, `oom-kill` or
  `interrupted`, written last. `leftovers` is empty for the last four, where the whole run was
  stopped at once.
- **A `starved` line's `detail`** also holds what was read when the run was stopped: the slice's
  `memory.current`, `memory.high`, `memory.swap.current` and `memory.swap.max`, how much of that
  swap was the run's own (`run_swap`), and the run's `full_avg60`. With `limits-mismatch`, the slice's
  other two limits come first, as found when the run started; each limit is there once.
- **A `checks` killed with SIGKILL journals nothing.** Its run record is removed once stale.
- **`contained`** takes one of these values:
  - `yes`: in `checks.slice`, with the limits `checks` expects;
  - `limits-mismatch`: the slice's cgroup files differ from the constants in `lib/config.sh`;
    `detail` holds the values found;
  - `misplaced`: the run's own cgroup is not its scope in the expected slice; `detail` holds the
    path found;
  - `scope`: an exclusive run, in `app.slice`;
  - `no`: run once in place, uncontained; `detail` holds the reason.
- **`peak_mib` reads high for a suite that writes build output**, because `memory.peak` counts
  page cache.
- **`repository` is read with two git calls** before the call waits, about 15 ms in all. Each is
  stopped after 2 s, and what git prints is not shown. When the first, which finds the repository,
  hangs or is refused, the column holds the working directory's path; when only the second, which
  reads the origin, hangs, the main checkout's. It needs git 2.31 or later; with an older one, the
  working directory's path.
- **A tab or a newline inside a field becomes a space.** Each line is one write to a file opened
  for appending, so concurrent calls never mix within a line.

## Reading the gate's state

Another program, such as a desktop widget, can show what runs and what waits by reading the gate's
own files. There is nothing to call: `checks --status` is for people, and its wording may change.
This section is version 1 of the format. What it does not name may change without notice.

| Place | Holds |
|---|---|
| `$XDG_RUNTIME_DIR/checks/queue/<arrival>-<pid>` | one file for each waiting call |
| `$XDG_RUNTIME_DIR/checks/runs/<pid>-<start>` | one file for each run |
| `~/.local/state/checks/journal.tsv` (`XDG_STATE_HOME` moves it) | one line for each event: see [The journal](#the-journal) |
| `$XDG_RUNTIME_DIR/checks/machines/<name>` | one file for each [other machine](#other-machines) with a link, by its ssh name |
| `$XDG_RUNTIME_DIR/checks/remote-runs/<pid>-<start>` | one file for each run on another machine, while it lasts. Nothing here writes it yet |

- **Read only files whose names are two whole numbers with a dash between them,** and in `machines/`
  only names that do not start with `.`. The same folders hold half-written files and the gate's own
  notes, such as `.tmp-<pid>` and `<pid>-<start>.inner`.
- **`<arrival>`** is when the call arrived, in microseconds since 1970. It never changes while the call
  waits, so a wait is counted from it. **`<start>`** is the start time of the process, field 22 of
  `/proc/<pid>/stat`, which tells it from a later process with the same pid.
- **Each file is lines of `key=value`.** The value is everything after the first `=`.

### A waiting call

| Key | Holds |
|---|---|
| `format` | `1` |
| `pid` | the `checks` process that waits |
| `start_time` | its start time, as `<start>` above |
| `kind` | `heavy` or `exclusive` |
| `label` | [the label](#the-label), never the command line |
| `need_mib` | the memory it asks for, in MiB |
| `reason` | why it waits, as a sentence for people. Empty until the gate has looked once |
| `waits_on` | the same as one word, for a program: see below |
| `since` | when the present reason began, in seconds since 1970. It starts again whenever the reason changes, and that is whenever another call becomes the next one |
| `head_waits_since` | when the call, at the head of the queue, first waited on `memory`, or on `run` with a slot free and no room in the budget, in seconds since 1970. Empty until then, also for a head behind two live runs. It never starts again |

| `waits_on` | The call waits because |
|---|---|
| `window` | a registered window or hold blocks every call |
| `turn` | another call goes first |
| `run` | an earlier run is still alive, and there is no room beside it |
| `memory` | too little memory is available |
| `unknown` | the gate has not looked yet, or cannot use its own lock |

- **The word names the first thing in the way,** in the order above. When the gate cannot tell whether
  something is in the way, that counts as being in the way, and `reason` says so.
- **The order of the queue:** `exclusive` calls first, then the earliest `<arrival>`, then the lowest
  pid. A file not touched for 60 s is passed over: its owner is stopped, starved or gone.
- **A call behind the first in that order may start before it,** while the first is `heavy`, waits on
  `run` or `memory` and could not start: for 600 s from its `head_waits_since`. Such a call's own
  `waits_on` names what stops it, and is `turn` only once that time is over.
- **A ticket with no `head_waits_since`** was written by an earlier `checks`. Read it as empty: no
  call passes it.
- **A ticket can outlive its call** when `checks` was killed, until a later call removes it. The call
  is gone when no process has that `pid` with that `start_time`.
- **A ticket with no `format`** was written by `checks` 0.2.0 or earlier. Its other keys mean the same.
  It has no `waits_on`, so read that as `unknown`.

### A run

| Key | Holds |
|---|---|
| `format` | `1` |
| `kind` | `heavy` or `exclusive` |
| `label` | the label |
| `need_mib` | the need it was admitted with, in MiB |
| `outer_pid` | the `checks` process |
| `started_at` | when it was admitted, in seconds since 1970 |
| `child_pid` | the process `checks` started for the run. Absent for a moment, until it has |
| `child_start` | its start time, as `<start>` above |
| `scope_dir` | the cgroup directory of its scope |
| `in_place` | `1` when the command runs in place, outside any scope. Absent otherwise |

- **A run is alive** while `child_pid` is a process with that `child_start`, or `cgroup.events` in its
  `scope_dir` says `populated 1`. Either is enough. A run in place has no such directory.
- **A run can outlive its `checks`,** when that was killed: `outer_pid` is gone, the run goes on, and
  the queue waits for it. **A file can outlive its run** then too, until a later call removes it.
- **A run with no `child_pid` yet is starting,** as long as its `outer_pid` lives.
- **Two `heavy` runs can be alive at once.** An `exclusive` run is alive alone.
- **A `checks` call inside a run has no file:** it is part of that run.
- **A call is in neither folder for a moment,** between leaving the queue and starting to run.

### Another machine

`machines/<name>` is one line of JSON, written by the machine's link and by nothing else. With no
link, there is no file. Every value but `format`, `machine`, `checked_at` and `reachable` can be
`null`: not known, or not sent.

| Key | Holds |
|---|---|
| `format` | `1` |
| `machine` | the machine's ssh name, as in the file's name |
| `checked_at` | when the link last heard from the machine, or last tried to, in seconds since 1970 |
| `reachable` | `true` while the connection is open and has given a good line, else `false` |
| `state_at` | when the values below arrived. When the machine stops answering, they stay, with their old time |
| `accepting` | whether the machine would take a check now, by its `suite-slot`'s limits as the link's key gives them |
| `refuses_because` | when it would not: `slots`, `load` or `memory` |
| `load1` | its load over the last minute |
| `load_limit` | the load above which it takes no check |
| `cpus` | its processors |
| `mem_available_mib` | its `MemAvailable`, in MiB |
| `slots_total` | the jobs it runs at once |
| `waiting` | the jobs waiting for a slot there |
| `jobs` | one object for each slot in use, as below |

| Key of a job | Holds |
|---|---|
| `label` | the program's name and at most one more word with no digit in it, or after `npm run` and the subcommands like it, the script's name: `npm run lint`. `null` when the machine cannot name it |
| `project` | the repository's name |
| `started_at` | when it started, by the machine's clock |
| `source` | `checks` when a `checks` call sent it, `other` for work started there directly |
| `remote_run` | the run's id on the machine, when it came from here |

- **A machine is silent** when `reachable` is `false`, or `checked_at` is more than 150 s old: the
  link hears from it at least once a minute while it answers.
- **Never a command line.** A label or project that is not plain words is sent as `null`.

### A run on another machine

`remote-runs/<pid>-<start>` is for the program that sends a run to another machine, not for the link.
**Nothing in this repository writes it yet:** this is the format such a program writes, so that a
reader can join it to `machines/<name>`. They are not in `runs/`, where the gate would take them for a
live local run and hold the queue.

| Key | Holds |
|---|---|
| `format` | `1` |
| `kind` | `heavy` or `exclusive` |
| `label` | the label |
| `need_mib` | the need it was sent with, in MiB |
| `checkout` | the checkout it runs |
| `machine` | the machine's ssh name |
| `remote_run` | the run's id there: a job of `machines/<name>` with the same `remote_run` is the same run |
| `outer_pid` | the `checks` process on this machine |
| `outer_start` | its start time. If no process has that pid with that start time, the file is dead |
| `phase` | `sending`, `preparing`, `running` or `reconnecting` |
| `phase_since` | when the present phase began, in seconds since 1970 |
| `claimed_at` | when it took its turn |
| `started_at` | when it started on the machine. Empty until then |
| `last_contact_at` | when its machine was last heard from, rewritten at most once a minute |

### What a reader may rely on

- **A file is whole.** It is written under another name, then renamed into place.
- **Waiting changes a ticket's modification time and nothing else,** about every 10 s. A new `reason`
  replaces the file.
- **A run's last line is in the journal before its file goes.** There is no last line when its `checks`
  was killed or the journal could not be written.
- **Within version 1, no key, column or word above goes or changes its meaning.** There may be new keys,
  new columns after the last one, new events, new words, and new files and folders beside these. A
  reader ignores what it does not know, and reads an unknown `waits_on` as `unknown`.
- **A change that breaks this gets a new `format` number.** A reader leaves alone a file whose number it
  does not know. The journal has no such number: if its columns had to change, it would become a file
  with another name.

**In return, a reader only reads.** It never writes, locks, renames or removes anything there.

## Other machines

A heavy check can run on another machine, such as a build server. The laptop shows what that
machine runs from a local file, `machines/<name>`, so nothing that shows it connects anywhere. One
**link** for each machine keeps that file current: a user service, `checks-link@<name>`, that holds
one ssh connection open.

- **On the machine,** the connection runs `checks-report`, one shell script. Every 10 s it reads the
  load, the memory and the folder `suite-slot` keeps there. It sends a line when what it read changed,
  and once a minute when nothing did. It ends with its connection. There is no service and no timer
  on the machine.
- **On the laptop,** the link checks each line before it writes it: known keys, plain words, numbers
  in range, at most 8192 bytes. A line that fails is dropped whole, and the file stays as it was. A
  good one rewrites the file whole. The first line dropped in a connection is said in the service's
  journal, with what failed.
- **When the connection ends,** the file says `reachable: false`, and keeps the last values with their
  time. A connection with no good line for 150 s is taken as hung, or as a report the link cannot
  read, and closed: a line that never ends counts as none. The link tries again after
  15 s, then twice as long each time, up to once in 10 minutes. That is the one thing it repeats by
  itself, and only while the machine is away.
- **The key** is the link's own, with no passphrase, since a service has no one to type it. On the
  machine it runs `checks-report` and nothing else: no shell, no forwarding, no terminal.
- **When the network is cut,** rather than the connection closed, the machine's kernel gives up on the
  connection only when its writes have gone unanswered for about 15 minutes, and the report runs until
  then. `ClientAliveInterval 60` in the machine's `sshd_config` makes that three minutes.

**What it costs** while the machine answers: on the laptop, `ssh` and one shell, and a line about once a
minute and at each start and end of a job there; on the machine, one shell that looks every 10 s.

### What the report reads on the machine

The folder `suite-slot` keeps, in that script's format 1: `~/.cache/suite-slot` (`XDG_CACHE_HOME` moves
it), unless the key's line names another. What is missing is sent as nothing, and the file says `null`.

| File | Holds |
|---|---|
| `slot<n>.lock` | one for each slot. A slot is in use while `/proc/locks` holds a lock on this file's inode. The report never takes the lock itself: that would cost a caller its turn |
| `slot<n>.job` | the job in slot n, lines of `key=value`: `format`, `pid`, `start_time`, `label`, `project`, `started_at` |
| `waiting/<pid>-<start_time>` | an empty file for each call that waits for a slot or for the load to fall |

- **A slot in use with no job file,** or with one whose process is gone or a zombie, is a job with an
  empty label: suite-slot can hold a slot without writing the file.
- **A slot not in use is passed over,** whatever its job file says, and so is a waiting call whose
  process is gone. A killed job or caller leaves its file behind.
- **`source` is `other` and `remote_run` empty** for every job: suite-slot does not say what started one.
- **The limits are in no file.** The key's line gives them to the report as `--slots` and
  `--load-limit`, suite-slot's `SUITE_SLOTS` and `SUITE_MAX_LOAD`. Without both, `accepting` is `null`.
  With both, it is `false` while every slot is in use or the load is above its limit, as suite-slot
  waits then. Memory does not count: suite-slot does not look at it.
- **A slot above `--slots`,** held under a larger `SUITE_SLOTS`, is sent as a job, but `accepting`
  counts only the slots suite-slot takes.
- **When `/proc/locks` cannot be read,** or a slot's lock file cannot, that slot counts as in use while
  its job file's process lives.

### Adding a machine

The machine needs bash 5 and Linux. You need to reach it with `ssh <name>` already, with its host
key known. In what follows `build-box` stands for its ssh name, and the commands run in this
checkout.

1. **Make the link's key,** on the laptop:
   ```bash
   ssh-keygen -t ed25519 -N '' -C checks-link -f ~/.ssh/checks-link
   ```
2. **Put the report on the machine:**
   ```bash
   ssh build-box 'mkdir -p ~/.local/bin' && scp bin/checks-report build-box:.local/bin/
   ```
3. **Let the key run the report and nothing else,** with one line in the machine's
   `~/.ssh/authorized_keys`. It gives the report suite-slot's limits, here its defaults: 2 slots, and
   a wait while the load is above 14. Give the machine's own if it sets `SUITE_SLOTS` or
   `SUITE_MAX_LOAD`.
   ```bash
   printf 'restrict,command=".local/bin/checks-report --slots 2 --load-limit 14" %s\n' "$(cat ~/.ssh/checks-link.pub)" | ssh build-box 'cat >>~/.ssh/authorized_keys'
   ```
4. **Turn the link on:**
   ```bash
   ln -s "$PWD/bin/checks-link" ~/.local/bin/checks-link
   systemctl --user link "$PWD/systemd/checks-link@.service"
   systemctl --user enable --now checks-link@build-box
   ```
5. **Check it:** `cat "$XDG_RUNTIME_DIR/checks/machines/build-box"` says `"reachable":true` within
   10 s. `journalctl --user -u checks-link@build-box` says why when it does not.

**To take a machine away,** `systemctl --user disable --now checks-link@build-box`: the file goes with
the link. Then remove the key's line from the machine's `authorized_keys`.

- **No machine is named in this repository.** Each is a link turned on by its ssh name, so the
  names, addresses and keys stay in your own ssh files and units.
- **`CHECKS_LINK_KEY`** names another key, from a drop-in for the unit.

## Windows and holds

A workflow that sometimes needs the machine to itself registers the files that say so. It writes
a registry file, one per workflow (the code calls it a lane), at
`~/.config/checks/windows.d/<name>` (`XDG_CONFIG_HOME` moves it):

```
# a kind and an absolute path on each line; `#` comments and blank lines are ignored
hold   /home/me/work/plan/HOLD
window /home/me/work/plan/window.lock
```

- **A hold** blocks every caller and never expires. A waiter quotes its first line, with a stop's words
  in it given a hyphen, as in [a label](#the-label): `do not run suites` is quoted as `do not-run
  suites`, so a wait does not read as a stop. The hold's path is quoted as it is.
- **A window** blocks every caller too, and a waiter names how long it has been open, from its
  modification time. There is no holder exemption yet: the workflow that opened a window cannot
  run its own work through `checks` while it is open.
- **A file counts as absent** only when its directory exists, can be searched, and does not
  contain it.
- **Anything that cannot be told blocks, and says so:** an unreadable file, a directory that
  cannot be searched, an unparsable line, a registry file that is not a readable regular file,
  and a registry directory that cannot be read. A waiter quotes an unparsable line as it quotes a
  hold's first line, with a stop's words given a hyphen; the registry file's path and the line's
  number are quoted as they are.
- **A directory that is gone does not block.** Every call and `--status` print a line for it, so
  a directory that moved does not silently end a workflow's protection.
- **Registry files are read in name order**, and names starting with `.` are skipped. With no
  registry directory, nothing is registered, and `--status` says `no windows registered`.
- **Register a file that means the machine is busy, not every lock a workflow holds.** A lock
  held while the workflow only waits on something remote, such as a CI run or a deploy, stalls
  every other caller's suites for as long as it is held.

## A command's need

- **The need** is `--needs-mib`, else a match in `lib/needs.tsv`, else 1536 MiB.
- **A call is admitted** only when `MemAvailable` is at least 2048 MiB plus its need.
- **The table** has one line per name, `NAME<TAB>MiB`. Lines starting with `#` are comments.
- **A command matches** by the words its label is made from, past `env`, `timeout`,
  `systemd-run`, `bash` or `sh`, and `python -m`: the basename of the program, then of the script
  an interpreter runs, then, with no wrapper but `env` in front, of the program's first argument.
  `pre-commit run` and
  `timeout 600 pre-commit run` match `pre-commit`; `bash -x scripts/test-x.sh` matches `test-x.sh`.
- **A command that cannot be told for certain needs 1536 MiB:** behind a wrapper option the label
  does not know, or in a `bash -c` string that runs more than the command its label names: after
  it (`bash -c 'pre-commit run | tee log'`), or through `source`, `.`, `command` or `trap` before
  it. Give such a call `--needs-mib`.
- **A table that cannot be read, or holds a bad line,** is ignored whole, with a line on stderr.
  Every command then needs 1536 MiB.
- **`--needs-mib` above 8192 is refused at once with 64.** That is the slice's `MemoryMax`, so a
  contained run cannot use more. A table row is not checked against that cap.
- **Measure a new row as anonymous memory**: the process tree's summed `RssAnon`, with a margin.
  `peak_mib` counts page cache and overstates.
- **The table is part of the checkout.** Editing it is a local change to the repository.

## Nested calls

- **An admitted run exports `CHECKS_ADMITTED`**: its scope's unit name, or
  `pid:<pid>:<start time>` for a run in place.
- **A call that finds it set runs its command at once**, in place, with no ticket and no record,
  and journals `nested`. It does this only when its own cgroup is inside that scope, or that pid,
  with that start time, is itself or a live ancestor. That proof stops a value inherited by
  accident, not one a caller sets on purpose (see the known gaps).
- **Any other `CHECKS_ADMITTED` is stale**, for example one a shell or a server inherited from a
  run that has ended. The call journals `stale-admission` and queues as a fresh one.
- **`--exclusive` nested inside a heavy run is refused with 64.**
- **Wrapping a script that already calls `checks`** is safe: the inner call is nested and runs
  in place.

### Replacing a script's own queue

A second queue beside `checks` admits runs that the budget does not count, which is what the one
queue exists to prevent. Make such a script a shim:

```bash
exec checks [options] -- "$@"
```

- **A shim keeps the old script's argument quirks.** If the old script ran its command as
  `exec "$@"`, a caller's leading `--` was taken as the end of options. The shim must drop it
  before calling `checks -- "$@"`, or `checks` runs `--` as the command (exit 127).
- **The old script's own floor and timeouts are gone.** Its callers now give up at 75 after an
  hour, and a run is stopped after two.

## The slice

| `checks.slice` | Value | Why |
|---|---|---|
| `CPUWeight=` | 20 | against the default 100 of `app.slice` and `session.slice`: a suite gets a small share of a busy CPU and all of an idle one |
| `MemoryHigh=` | 6G | above it the suite is throttled and its own pages are reclaimed first: it slows, and the rest of the desktop keeps its memory |
| `MemoryMax=` | 8G | a runaway suite is killed inside the slice, never anything outside it |
| `MemorySwapMax=` | 2G | the suite may spill this far into swap; past it, at `MemoryHigh` too, it can starve: a suite that has stalled there for ten minutes is stopped (status 122) |

- **The values are sized for a workstation with about 32 GiB of RAM.** On a different machine,
  change them in both `systemd/checks.slice` and `lib/config.sh`.
- **Every heavy run compares the slice's cgroup files with `lib/config.sh`.** A slice that does
  not hold them, such as one with no unit file behind it, is journaled `limits-mismatch`.
- **Each scope gets** `RuntimeMaxSec=` the run limit plus 300 s, `TimeoutStopSec=10`,
  `OOMPolicy=kill`, and `--collect`.
- **There is no `IOWeight=`.** `io.weight` takes effect only under the BFQ scheduler or
  blk-iocost, and the gate asks for only `cpu` and `memory`.
- **Never put a dash in a slice name you make for testing.** systemd reads `a-b.slice` as a child
  of `a.slice`, so a `checks-probe.slice` lands inside `checks.slice`. The gate then sees a run
  no record explains, and every caller waits behind it.

## When no scope can be made

- **`systemd-run` failed before the inner stage started** (no user bus, systemd below 254, a
  property it rejects): `checks` prints `no scope ran the command: systemd-run exited N before
  the in-scope stage started it`, journals `contained=no` with that reason, and runs the
  command once, in place, uncontained. `systemd-run`'s own error has already reached stderr.
- **A run in place** leads a process group of its own. It keeps the run limit, the stopping of
  leftovers, and the handling of interrupts, each applied to that group.
- **Its only witness is the command's pid.** If `checks` is killed, nothing bounds the run.
  Waiters still see it, and name it `its checks is gone`.
- **A scope in the wrong place, or a slice without the limits,** is printed and journaled
  (`misplaced`, `limits-mismatch`). The command still runs, once, in its scope.

## Limits and known gaps

- **Opt-in, not enforcement.** A caller that does not use `checks` is not gated.
- **Two slots and one budget, for every machine.** The budget of 6144 MiB and the 10 minutes of
  passing are constants in `lib/config.sh`, not settings. A holder exemption for windows, opening
  and closing windows through `checks`, and a per-call load cap are not built.
- **Two runs that both grow after they start can pass the budget together.** A live run is counted
  at its peak so far, which says nothing of what it will use. The two then share the slice's 6G and
  8G as one run does: the slice throttles them, and one that starves is stopped.
- **A peak never goes down, and it includes page cache.** A run that used 5 GiB for a minute counts
  5 GiB until it ends, so a call may wait for room that the kernel would have given.
- **A peak leaves out swap.** A run counts for what it held in RAM at most, and may hold up to the
  slice's 2G of swap more than it counts for.
- **Two calls can be admitted on the same free memory.** `MemAvailable` does not show what a run
  just admitted is about to use. With 3600 MiB available two default calls can both start, where
  one needs 3584 and the two together 5120. Each start had 2048 MiB plus its need available, as
  the rule says; with one run at a time the second would have waited for the first.
- **Either of two runs may be OOM-killed.** At the slice's 8G the kernel kills the largest process
  in it, which need not be in the run that grew.
- **A head that is passed waits longer.** Calls that fit start ahead of it for 10 minutes, and it
  then waits for those runs too.
- **Two live runs share the slice's OOM kill count.** A run that ends with 137 for another reason
  while the other is OOM-killed is journaled `oom-kill` too.
- **A kill from outside the gate is not named.** earlyoom and its kind signal one process: SIGTERM,
  or SIGKILL once memory is lower still. The command then ends with the status it gives when that
  process dies: 143 when the process was the command itself (137 after a SIGKILL), else whatever the
  suite makes of a child that died. `checks` passes that status on, prints no `checks:` line that names
  a kill (when the command left processes running, the line that says it stopped them names no kill),
  and journals `ended`, with nothing in `detail` that names a kill. It reads as a test failure.
  - **The gate names a kill only when the run ended with 137 and its inner stage went with it,**
    before it could write the command's status: as when an OOM kill at the slice's ceiling, or
    systemd-oomd, takes the whole scope. Then a `checks:` line says `killed`, and an OOM kill the slice
    counted is journaled `oom-kill`. A SIGKILL to one process that leaves the inner stage alive is not
    named either: the command's own status, 137 when the process was the command itself, journaled
    `ended`. Nor is any kill of a run in place.
  - **143 with no `checks:` line that names a kill is also `checks` itself stopped by SIGTERM.** The
    journal tells the two apart: `ended` for the command's own status, `interrupted` for the gate's.
- **What a run left in memory goes unsaid when another heavy run's end was journaled while it
  ran,** since what was left may be either's, and beside a run whose scope cannot be read. A run
  whose `checks` was killed journals no end: what it left is then counted as left by the run
  that outlived it.
- **A run can still be told it left memory that it did not,** when the kernel's figure is wrong and
  another program of yours wrote at least half as much, or 64 MiB, to `/tmp` while the run was live:
  `checks` cannot tell whose a file is.
- **What a run leaves where the search does not see it is in the journal only,** as `unplaced_mib=N`: in
  a folder you cannot read, in a file of another user id, such as a container's, in a tmpfs other than
  `/tmp`, `/dev/shm` and `$XDG_RUNTIME_DIR`, or in a System V segment, which stays until `ipcrm` removes
  it. `checks` cannot tell these from a wrong figure.
- **Children started through the service manager leave the scope.** A suite's child started with
  `systemd-run --user` or by D-Bus activation runs outside the run's scope: neither contained nor
  stopped with it. A `checks` call from such a child is not inside the admitted scope. It reads
  `CHECKS_ADMITTED` as stale and queues as a fresh call: it starts beside the run it is part of
  only when both fit the budget, and otherwise waits for it and gives up at 75 after the hour. From
  inside an exclusive run, a child that kept neither the variable nor the run's `checks` among its
  ancestors is taken for a call behind the measurement: its wait is not counted, and the two wait
  on each other until the run limit. So is a process of the measurement's own scope that lost the
  variable and was reparented away from its `checks` (`env -u CHECKS_ADMITTED setsid -f …`).
- **A caller can step around the queue through its environment.**
  - A private `XDG_RUNTIME_DIR` gives a call a queue and slots of its own.
  - A private `XDG_CONFIG_HOME`, or `HOME`, gives it an empty window registry.
  - `CHECKS_TEST_ROOT` naming any existing absolute directory does both, and turns on the other
    `CHECKS_TEST_*` test seams, including the one that replaces `/proc/meminfo`.
  - Against the directory variables, only the slice witness still stops such a call, while a
    heavy run populates `checks.slice`. It can start beside an exclusive run, a run in place, or
    a run whose scope is not made yet.
  - The test seams go further. `CHECKS_TEST_USER_CGROUP_DIR` moves the directory the slice
    witness reads, so a second heavy run can start beside a live one. Inside a scope, the seams
    can make the placement check pass for a slice without its limits. Such a call journals into
    its test root, so the real journal holds no line of it.
  - `CHECKS_ADMITTED` set by hand passes the nesting check in either form: `pid:<pid>:<start
    time>` naming the caller's own shell, a live ancestor of the call, or the name of a scope the
    caller started itself as `checks-<n>-<n>.scope` (any `systemd-run --user --scope --unit=…`
    can). The command runs at once, in place and uncontained, with no ticket and no memory floor,
    and is journaled only as `nested`. The check stops an admission inherited by accident, not
    one set on purpose.
  - Taking the directories from the account is planned for a later version. The seams and the
    hand-set admission have no fix yet.
- **An unknown command admitted at 3.5 GiB can grow to the slice's 8G plus 2G of swap** before it
  is killed. Only one that starves on the way is stopped sooner.
- **A starved run is not told apart where swap is missing,** or fills before the slice has used its
  2G. It holds its slot until the run limit.
- **Only a heavy run in a scope is stopped as starved.** An exclusive run has no limits to starve
  at, and a run in place has no cgroup to read. A starving run whose `checks` was killed is
  bounded only by systemd, at the run limit plus 300 s.
- **What ended runs left in memory counts against the next one.** A file left in a `/tmp` held in
  memory stays charged to `checks.slice`, so a later run reaches the swap limit sooner. `checks`
  says so from 64 MiB a run; many runs that each leave less add up unseen. A file that another
  program reads back from swap can move to that program's account, and one deleted during a run makes
  that run read as having left less.
- **A `checks` killed with SIGKILL journals nothing.** systemd stops its scope at the run limit
  plus 300 s. A run in place is bounded by nothing.
- **`scripts/test-checks-systemd.sh` is never run through `checks`**, so it is not gated itself.
  Run it when the machine is quiet.

## Testing

State table: `scripts/test-checks.sh` (344 checks, hermetic). It uses real `flock` and real child
processes, with stubs for `systemd-run` and `systemctl`. The stub models both cases in which
`systemd-run` exits 1, and a scope that stays populated while anything it started lives.

- **Every row runs under a fresh `CHECKS_TEST_ROOT`**, so the runtime, state and registry
  directories, the cgroup files, `/proc/meminfo` and `/proc/self/cgroup` are files in the table's
  temporary directory. No row reaches the real gate.
- **A few rows of "what a run leaves in memory" call its functions directly,** since through a run
  a seam replaces the search of `/tmp`, `/dev/shm` and the runtime directory. One writes a file of
  about 1 MiB in the real `/dev/shm` and removes it; one searches `/etc`, `/usr/bin` or `/bin` for this user's files, sized as a
  file there that is not this user's, and expects none.
- **A table stopped midway leaves nothing running:** on its way out it ends every process below
  it, and what a run under test left in the stub's own process groups, out of the table's tree,
  and in the group of each run in place whose record it finds under its folder: in each group, only
  what names a root of the table. Stopped with SIGKILL, it can end nothing.
- **Its harness clears `CHECKS_ADMITTED`**, so it gives the same result run directly or through
  `checks`.
- **It exits 2 rather than report rows it cannot mean:** as root, under bash below 5.1, with a
  required tool missing, with `/dev/shm` not mounted below `/dev` or no file of another user's in
  `/etc`, `/usr/bin` or `/bin`, or when started with SIGINT or SIGQUIT ignored, where its disposition
  rows would compare two ignored masks. Run it in the foreground.
- **Its sections:** arguments, settings and labels; the queue; windows and holds; admission and
  running in place (the floor, the slot, both witnesses, giving up, signals, timers and
  descriptors, the run limit, leftovers); running in a scope (nesting, never rerunning, the
  placement check, leftovers, OOM kills); a run starved of memory; what a run leaves in memory;
  two runs at once (the slots, the budget, what cannot be counted, a wait behind a measurement, the locks, passing the head, the
  later of two starved runs, what a run left beside another); `--status`; and a row that
  fails when the sentence above does not name the table's total.

**The real check, `scripts/test-checks-systemd.sh` (13 rows), runs against the user manager and
the kernel's files.** Run it directly, never through `checks`: inside a run it would find
`checks.slice` populated by the run it is part of, and its calls would wait on that run.

```bash
systemd-run --user --scope --quiet -p CPUWeight=20 bash scripts/test-checks-systemd.sh
```

- **It checks:** the slice loaded from its file; a heavy run placed in `checks.slice` with its
  limits proved, and an exclusive one in `app.slice`; the four limits read back; two heavy runs
  live at once, each in a scope of its own; arguments byte
  for byte; the caller's signal dispositions; a stop ending a child that ignores SIGTERM; a
  leftover stopped and counted; a file left in `/dev/shm` measured and its folder named; a real
  OOM kill journaled `oom-kill`; and a slice with no unit
  file reported `limits-mismatch`.
- **Its calls use a scratch `CHECKS_TEST_ROOT`** for the runtime, state and registry directories,
  and the real `systemd-run`, slice and cgroup files.
- **It exits 2 rather than run** with no user manager or no linked slice, with `checks.slice`
  already populated, as root, under bash below 5.1, with SIGINT or SIGQUIT ignored, with a tool
  missing, with `MemAvailable` under the gate's floor plus a margin, or when a call touched the
  real runtime, state or config directory.
- **It leaves `checks.slice` active**, with its `oom_kill` count one higher.

**`scripts/test-install.sh`** (46 rows, hermetic) is the table for `install.sh`: a throwaway
`HOME`, a stand-in `systemctl` and a cgroup mount of plain files.

**`scripts/test-skill.sh`** (108 rows, hermetic) is the table for the skill an agent reads,
[skills/checks/SKILL.md](../skills/checks/SKILL.md). Every option and exit status the skill names is one the code has, and
every one the code has for a caller is in the skill's tables. Each statement of a limit has a row of its own, in words the
skill uses once, and holds its constant's value; a duration or an amount of memory with no row fails. Each message of the gate
the skill quotes is in the code, and each journal column it names is in its place. The phrases it reads a stop of the gate
from are said by the code's stops alone, and are the ones the code keeps out of labels and holds. Its "Heavy" line names the kinds of
run that are heavy at 30 s or more and those wrapped from the first run, as [What is heavy](#what-is-heavy) has them; the description
names the same kinds, this guide and the README hold its two lines as it has them, and none of the three says the earlier list. Each
rule is also run on copies of the skill, of the code and of the two documents with one thing changed, where it must fail. It compares names and numbers, never the advice beside them.

**`scripts/test-checks-format.sh`** (125 rows, hermetic) is the table for
[what other programs read](#reading-the-gates-state): every documented key in files the gate and the
link really write, the same keys in this guide, and the labels, with a made-up token that must appear
nowhere. Each rule of a label has a row of its own, as has each word a waiting call's ticket gives for
what it waits on. One row makes a label in a locale whose `[a-z]` takes in `ö`, such as
`en_US.UTF-8`: with none installed, the table exits 2.

**`scripts/test-checks-link.sh`** (49 rows, hermetic) is the table for
[the link to another machine](#other-machines). A stand-in for `ssh` plays each connection, with the
real report where a row needs it, and a stand-in for `sleep` records each wait. It checks the
report's lines and when it sends them, its reading of suite-slot's folder, with slots held by real
locks and the kernel's own `/proc/locks`, the limits the guide's key line gives it, its end with the connection, the check of each line, the file
after each line, the end of a connection, the waits between tries, and a connection hung, sending
only bad lines, or a line that never ends.

- **Each table asserts its own row total.** "Could not run" is exit 2, never a pass.
- **A mutation sweep of your own goes through `checks` one mutant per call**, never as one call
  around the whole sweep. One call would hold a slot for the sweep's whole length, and
  be stopped with 124 at the run limit.
