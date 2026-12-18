# Design

Why `checks` works the way it does, for a reader deciding whether to trust it. How to install,
call and test it is in [guide.md](guide.md).

## The problem

- **Heavy work arrives in bursts from unrelated callers:** shells, editors and coding agents each
  start test tables, `pre-commit run --all-files`, compilers and test runners, unprompted.
- **Memory is what runs out.** When a dozen queued suites start at once, RAM fills, then swap,
  and every interactive process stalls with them.
- **A gate local to one project does not see another's work.** Two such queues admit two heavy
  runs at once.
- **`nice` does not help.** It orders processes only inside their own cgroup. Only `cpu.weight`
  yields across cgroups.

`checks` is one gate every project of a user calls. It decides when heavy work may start, and it
contains what runs, so a suite slows itself down instead of pushing everything else into swap.

**Anti-goals**, each a failure even when everything else works: a call waiting on a lock its own
ancestor holds; a run that went uncontained while the journal says it was contained; two heavy
runs at once because a wrapper died and its run did not; a failing suite run twice, or a killed
one reported as a pass; a gate each caller can reconfigure from its own environment.

**Alternatives.** A slice with no queue lets ten suites thrash inside one memory ceiling, and a
build machine cannot run suites that inspect the local one. Of existing tools: job queues
(pueue, task-spooler, nq) are asynchronous or let any caller change the slot count, and none
admits by live system memory or contains what it runs; GNU parallel `sem` frees its slot when `sem` is
killed while the job runs on; `batch` gates on load average; systemd 258's slice queue
(`ConcurrencySoftMax=`) promises no order, dispatches a stopped waiter, makes a nested call wait
on its own parent, and has no memory admission.

## Interface

```
checks [--needs-mib N] [--label TEXT] [--] COMMAND [ARGS...]
checks --exclusive [--needs-mib N] [--label TEXT] [--] COMMAND [ARGS...]
checks --status
```

- **Synchronous and transparent, a script on `PATH` with no daemon.** Callers are scripts and
  agents' shell tools that read output and status inline, and keep no exports between calls.

| Status | Meaning | Why this number |
|---|---|---|
| the command's own | it ran | the caller reads it as if `checks` were not there |
| 75 | not run | `EX_TEMPFAIL`: a caller can tell "refused" from "red" |
| 124 | stopped at the run limit | as `timeout(1)` reports it |
| 122 | stopped as starved of memory | beside 124, and given no meaning by `timeout`, `xargs`, `env` or the shell |
| 64 | usage error | `EX_USAGE` |
| 137, with a `checks:` line | killed by SIGKILL; an OOM kill when the slice counted one | 128 + 9 |
| 128 + N | interrupted by signal N | the shell's convention |

A command's own 75, 122, 124 or 64 is the same status as the gate's; the journal tells them apart.
Every give-up line asks the caller not to rerun the command without `checks`, which would put
back the burst the gate exists to stop.

**Settings are constants, never caller environment.** The floor, the default need, the need cap,
the wait and run limits and the slice's limits are `readonly` in `lib/config.sh`, since a caller
that would rather not wait would set a knob if there were one. The only overrides are
`CHECKS_TEST_*` seams for the tables. **Not yet watertight:** the runtime and registry
directories follow `XDG_RUNTIME_DIR`, `XDG_CONFIG_HOME` and `HOME`, and the seams apply whenever
`CHECKS_TEST_ROOT` names an existing directory, so a caller can get a private queue and slots,
and with the seams blind the slice witness. Taking the directories from the account is planned
for a later version.

## Admission: a queue, then two slots

- **Every call but a nested one writes a ticket**, named by arrival and pid, holding the pid's
  start time so a reused pid is told apart. A stale ticket is removed by whoever finds it.
- **A ticket untouched for 60 s is passed over, never removed.** Its owner is stopped or starved,
  and would otherwise hold the head of the queue while its pid stays valid.

Every 10 s a ticket is admitted when, in this order: no window or hold blocks it; it is next
(exclusive tickets first, then the oldest), or may pass the one that is; there is room for it
beside the runs that are alive; and `MemAvailable` is at least the floor plus its need.

**Why live `MemAvailable`, and no load average:** memory is what runs out, and `MemAvailable` is
the kernel's estimate of what new work can use without swapping. The load average counts tasks
blocked on I/O, swap-in included: under memory pressure, with many resident processes, it stays
high, and a load gate would admit nothing. CPU is shared by the slice's weight instead.

### Two runs at once

One run at a time was the first rule, since memory is what runs out. Measured over 2026-12-01 to
12-13 on the machine it was built for, it cost 589 hours of waiting for 145 hours of runs, while
84% of 5,779 runs peaked under 1 GiB.

- **Room is counted in memory, against one budget of 6144 MiB.** That is the slice's `MemoryHigh`,
  the line at which the kernel starts to throttle what is in it. Both runs live in the one slice,
  so its limits bound the two together as they bound one: the rest of the machine sees no change.
- **A live run counts at the larger of its need and its scope's `memory.peak` so far.** Needs alone
  do not see the large runs: of 268 runs that reached 3 GiB, 232 had stated the default of 1536.
  The peak includes page cache, and so counts too much; it leaves out swap, and so a run may hold
  up to the slice's 2G more than it counts for.
- **With nothing live, any run has room.** A need above the budget is not refused. It runs alone,
  as every run did before.
- **Doubt blocks.** Nothing starts beside a run in place, which has no scope to read, or beside
  one whose peak cannot be read. A call that has been admitted and has not started its command
  yet counts at its need: its record is written before the next call is admitted.
- **An exclusive run stays alone,** both ways. It is a measurement.
- **Replayed over those days:** with the budget at 6144 the waiting falls from 471 hours to between
  73 and 132, with the two recorded peaks adding to more than 6 GiB for 5 to 8 hours. At 4096 it
  falls to between 99 and 194, with 1 to 6 such hours. Those hours are upper estimates: two peaks
  rarely fall together.

**A call that fits may pass a head that cannot start.** A head that claims more memory than the
machine has free holds everything behind it in strict order: on 2026-12-07 one did for 41 minutes,
with 7 calls waiting.
- **Only a head that could not start now is passed.** The call that passes must itself have room
  and memory. A head that could start is never passed: it starts at its next poll.
- **For 10 minutes from the head's first wait on memory or on the budget, counted once.** Those
  are the two waits a smaller call does not share. A head behind two live runs, or beside a run
  nothing may start beside, has not begun them: no call could pass it then, and the time would be
  spent for nothing. After them nothing passes it, so a large run is not starved by a stream of
  small ones. Every wait on memory that ended in a start, over those twelve days, cleared within
  6 minutes.
- **Calls that pass are not in order among themselves.** Each decides at its own poll.
- **The head says since when, in its ticket** (`head_waits_since`). The calls behind it read that
  and decide for themselves: there is no daemon to decide for them.
- **An exclusive head is never passed.** It goes ahead of every heavy call so that nothing new
  starts while it waits.

**A wait behind an exclusive run is not counted toward giving up.** Read from the journal of
2026-12-01 to 2026-12-16 and from each scope's CPU time in the user manager's log:
- **A measurement is quiet on purpose.** Of 102 exclusive runs, 42 ran past five minutes, and every
  one of those used 1 to 13% of a core. The longest took 54 minutes and ended with 0. Low CPU does
  not mark a stuck run, so nothing is admitted beside a quiet one: it would spoil each of the 42.
- **The harm was the hour, not the run.** On three nights a measurement went ahead of 11 to 14
  calls that were already waiting, some for close to the hour, and 29 of the 110 give-ups of those
  days ended behind it. 23 of them had spent ten minutes or more of their hour there. 25 of the 29
  callers called again within three hours, from the back of the queue.
- **So the polls in which an exclusive run's `checks` is alive are left out of a waiter's hour,**
  whatever it waits on then, and every waiter's line says so, not only the head's. That `checks`
  enforces the run limit: once it is gone (a run in place, or a scope that could not be stopped),
  nothing may end the run, and the wait is counted again. They stay in `waited_s`, and `detail` says how many seconds they were.
  The measurement is untouched: it goes first, runs alone, and has the run limit.
- **The cost:** behind a measurement that hangs, a waiter gets its 75 up to two hours later, at the
  run limit. None of the 102 hung. Exclusive calls go first, so measurements queued one after
  another add up, with no bound on the sum.
- **A call made from inside the measurement is not behind it** ("Nested calls"): its hour runs.
- **The wait line names it.** It used to say `nothing starts beside a run whose memory cannot be
  counted`, which read as a fault of the gate.

**A slot is a lock file, taken by the admitted call itself.** There are two, `slot.lock` and
`slot-2.lock`, and a third lock, `admission.lock`, that makes admission one call at a time:
- **Nothing holds a lock while waiting.** `flock -n` is tried only once all four conditions hold:
  first the admission lock, then the first free slot. Windows and room are checked again under
  them. Otherwise a waiter at the memory floor would block a measurement that arrived behind it.
- **The admission lock is held until the call's run record is written.** The record is what the
  next call counts. Without the lock two calls could each see room for one more run, and both take
  it.
- **Why `flock`:** the kernel releases it when its holder dies, so a killed gate leaves no stale
  lock. It is per open file description, so a call opening a lock its ancestor holds is refused
  by that ancestor; nested calls never take it.
- **The `checks` process holds its slot for the whole run**, and releases it on exit, after
  leftovers are stopped. The command, `systemd-run`, `systemctl` and every timer start with the
  locks' descriptors closed, so nothing a run leaves behind can keep a slot.

**When the gate is killed, the lock goes and the run stays.** The kernel releases the lock of a
`checks` killed by SIGKILL or the OOM killer, while its run keeps going. Two witnesses outlive it:
- **the run record:** alive while the run's child lives with its start time, or its scope reads
  `populated 1`. It is the only witness of an exclusive run, whose `app.slice` is always
  populated, and of a run in place, which has no scope;
- **`checks.slice/cgroup.events` reading `populated 1` with no live record to explain it:** a
  heavy run whose record is gone, or was written where this call does not look. A witness file
  that cannot be read blocks. With two runs the slice is read scope by scope: each populated
  cgroup in it must be the scope of a live record, so one recorded run does not explain another
  that is not.

**Waiting is counted poll by poll**, each poll clamped to between 0 and three intervals. On the
wall clock alone, every waiter would give up on waking from a long suspend. As the sum of the
sleeps alone, the loop's own work on a thrashing machine would go uncounted.

**A waiter's timer holds none of the caller's descriptors.** Otherwise a caller reading through a
pipe would wait for an orphaned timer, and a killed `checks` would keep its slot until its timer
ended. Polling is cheap: measured on one workstation, about 38 ms of CPU per poll for one waiter,
and 0.06 of a core for twenty.

## A command's need

- **`--needs-mib`, else a seed table, else 1536 MiB.** The table matches the words the label is
  made from, past the same wrappers: the program, then the script an interpreter runs, then the
  program's first argument, this last only with no wrapper but `env` in front, since inside one
  `timeout 60 make pre-commit` would claim what `pre-commit` needs. A wrapper in front of a known command must not make it claim more
  than it needs, since with two runs at once the need decides whether a second one starts.
- **When the command cannot be told for certain, the need is 1536 MiB.** That covers a wrapper
  option the label does not know and a `bash -c` string that runs more than the command its label
  names: after it, or through `source`, `.`, `command` or `trap` before it. The need must not be
  that command's alone. A need too large only
  waits longer; one too small admits a run the machine has no room for.
- **A need above 8192 MiB is refused with 64.** That is the slice's `MemoryMax`: a contained run
  cannot use more, and a call waiting for memory the machine rarely has would hold the head of
  the queue for an hour.
- **The need is not learned from past runs.** `memory.peak` counts page cache: a scope that wrote
  and read a 64 MiB file peaked at 68 MiB with no anonymous memory (measured). A suite that
  writes build output records a peak near `MemoryHigh`, and its next call would need about 8 GiB
  free, give up hourly, and hold the head of the queue meanwhile.
- **The gap this leaves:** an unknown command admitted at 3.5 GiB can grow to 8G plus 2G of swap
  before it is killed, unless it starves on the way. A per-run `MemoryHigh` from the need would close it, at the cost of
  throttling every underestimated run.

## Windows and holds

A workflow sometimes needs the machine for a measured run, and others used to keep away by
convention only. Windows and holds make that mechanical.

- **Registered, not hard-coded.** Each workflow lists its files in a registry file of its own (the
  code calls it a lane). `checks` carries no workflow's path.
- **A hold** is free text with no holder. It blocks every caller and never expires.
- **A window** is a lock a workflow raises for a measurement. For now it blocks every caller, its
  holder included.
- **Doubt blocks.** A file is absent only when its directory exists, can be searched and lacks
  it. Reading doubt as absence would let a broken entry end a protection without a word.
- **A directory that is gone does not block, and is printed on every call.** Blocking would stop
  every caller for good; silence would end the protection when a directory moves.
- **Not built, a holder exemption:** from its own window and containment only, still queueing as
  `--exclusive` does, with windows opened through `checks` so none is raised over a running suite.

## Running, stopping, and bounding a run

- **Every run has a record**, written before it starts, naming its scope's unit and cgroup
  directory. A `checks` killed at that moment still leaves a witness. If the record cannot be
  written, the call exits 75.
- **The outer stage asks for a transient scope:**
  ```
  systemd-run --user --scope --quiet --collect --expand-environment=no \
      --description='checks: <label>' --slice=<checks.slice | app.slice> \
      --unit=checks-<pid>-<starttime> \
      -p RuntimeMaxSec=<run limit + 300 s> -p TimeoutStopSec=10 -p OOMPolicy=kill \
      -- checks --in-scope <record> -- COMMAND [ARGS...]
  ```
  Without `--expand-environment=no`, `systemd-run` expands `$NAME` and `$$` in the command's
  words. Without `--description`, systemd writes the whole command line to the user journal.
- **The inner stage proves placement.** It first writes `started` to a file of its own, then reads
  `/proc/self/cgroup` and, for a heavy run, the slice's four limit files. A mismatch is printed
  and journaled, and the command still runs. It sets no trap, so a stop or a kill ends it with
  the command, and a killed run never writes a passing status.

**Why it never reruns a command.** `systemd-run --scope` exits 1 both when it cannot make the
scope and when the command exits 1, so its status cannot say whether the command ran. The
`started` file can. Without it, the outer stage runs the command once, in place, uncontained,
and journals `contained=no`. With it, the status is the command's own. A retry would double a
failing suite's cost, and could turn a flaky failure into a pass or repeat a side effect.

- **The command starts as the caller started it.** A background child of a non-interactive bash
  starts with SIGINT and SIGQUIT ignored, which survives `exec`. The child restores both, and
  its stdin is passed explicitly.
- **What a run leaves behind is stopped.** A daemon a suite started would keep `checks.slice`
  populated and block every later run until the run limit. The outer stage counts what is left,
  stops the scope, and only then releases its slot.
- **OOM kills are read from outside the scope**, since `OOMPolicy=kill` takes the inner stage too:
  a 137 with no exit written, while the slice's `oom_kill` count rose.
- **The run limit is the outer stage's.** At two hours it stops the scope and exits 124. A hung
  suite would otherwise hold its slot, and its share of the budget, for good. `RuntimeMaxSec=`,
  300 s later, is the backstop for a `checks` that was killed; nothing journals that end.
- **A starved run is stopped long before that,** with a status of its own: see "A starved run".
- **Signals.** The outer stage waits on the command and a timer together (`wait -n`), since bash
  runs no trap while a foreground child runs.
- **A run in place**, the fallback, has only its pid as a witness: if its `checks` is killed,
  nothing bounds it.
- **Known limit:** children started through the service manager (`systemd-run --user`, D-Bus
  activation) run outside the scope, neither contained nor stopped with it.

## Containment

- **Why a scope in a capped slice:** a suite inherits its caller's cgroup. A scope moves it under
  a slice whose weight and limits apply to it alone, and the caller's siblings keep their share.
- **Why prove it from the kernel's files:** `systemd-run --slice=NAME` with no unit file creates
  a slice with no limits, exits 0, and reports it loaded. Only the cgroup files tell.

| `checks.slice` | Value | Effect |
|---|---|---|
| `CPUWeight=` | 20 | against 100 for `app.slice` and `session.slice`: a small share of a busy CPU, all of an idle one |
| `MemoryHigh=` | 6G | above it the suite is throttled, its own pages reclaimed first |
| `MemoryMax=` | 8G | a runaway suite is killed inside the slice, never anything outside it |
| `MemorySwapMax=` | 2G | a run may spill this far, instead of filling swap; past it, with `MemoryHigh` reached too, it starves |

- There is no `IOWeight=`: `io.weight` takes effect only under BFQ or blk-iocost.
- The unit file and `lib/config.sh` both hold the values, and every heavy run compares the
  kernel's files with the constants.

### A starved run

Between `MemoryHigh` and `MemoryMax` the kernel throttles a run and does not kill it. While swap
takes its cold pages, the run still gets on. Once the swap allowance is used up too, it can
neither grow nor make room, and it crawls. On 2026-12-08 one build did that twice, for 35 and then
66 minutes, until someone stopped it by hand. Ten calls waited behind the second.

**A heavy run is stopped once three things hold at every poll for ten minutes in a row:**

| Sign | Threshold | Why it is needed |
|---|---|---|
| the slice's `memory.current` | 98% of `memory.high` | below it, nothing is throttled |
| the slice's `memory.swap.current` | 98% of `memory.swap.max` | with swap free, the run still gets on |
| `full avg60` in the scope's `memory.pressure` | 3% | a run can fill both and still get on |

**Both sides were measured before the numbers were set** (2026-12-12, one workstation: the
gate's journal, the peaks systemd logs for each scope, and `sysstat`'s pressure history):

| Run | Time at both limits | `full avg60`, machine-wide |
|---|---|---|
| starved, 12-08 | up to 35 min | 0.46 a minute and a half in, then 7.0 to 8.1 |
| starved, 12-08 | up to 66 min | 6.02 seven minutes in, then 11.9 to 13.9 |
| healthy, 12-03 | at most 4 min 18 s, its whole length | not kept |
| healthy, 12-09, the starved build rerun as one job | at most 4 min 10 s | 6.5, its one sample |
| healthy, 12-09, 1 h 53 min long, passed | unknown | 0.2 or less after its first minutes |

- **Ten minutes** is more than twice the longest healthy run known to have stalled there, and
  under a third of the shortest starved one.
- **3%** is half the lowest reading of a starved run once it had stalled, 6.02. The 0.46 is from
  before that: the machine's last ten seconds then read 0.06.
- **Pressure is needed** because of the last run: the two limits alone could have killed it.
- **The limits are needed** because pressure alone does not tell the two apart: ordinary work
  on 12-07 averaged 9.4 over ten minutes.
- **The weak spot:** those pressures are the whole machine's, one sample in ten minutes. A starved
  run's own scope was read once, over five minutes: `full avg300` 12.71, where the machine's read
  11.7 to 13.8 that evening. So every run that starved at all journals its longest stretch, as
  `starved_s` in `detail`, for the numbers to be checked against.
- **A stall from outside the slice counts toward the ten minutes too:** `full avg60` holds every stall
  of the run's tasks, whoever caused it, so a busy machine can add to it while the slice is at both limits.
- **A stall that has ended counts for up to three and a half minutes more:** `full avg60` is a running
  average, which takes 210 s to fall from 100 to 3. So `starved_s` overstates the stall by as much.

**A crawl can pass the rule by, so the journal says what broke the count.** On 2026-12-14 two runs
side by side stalled the machine for about 25 minutes, at 67 to 77% `full avg60`, with 7 GB free: the
slice's throttle. The longest stretch counted was 350 s, so nothing was stopped, and the run ended by
itself after 29 minutes. One poll that misses a sign starts the count again, and `starved_s` alone
does not say which sign it was. So a run that starved also journals, in `detail`:

| Field | What it is for |
|---|---|
| `starved_total_s` | every starved stretch together: far above `starved_s`, the run crawled and the count did not see it |
| `starved_breaks` | how often a stretch ended while the run went on: many short breaks, or one long one |
| `breaks_memory`, `breaks_swap`, `breaks_stall` | how many breaks each sign was missing from, so which threshold a change would be about. A poll that missed two counts under both |
| `breaks_unread` | breaks in which a file could not be read, or a limit was `max`: doubt, not a dip |

- **They decide nothing.** The rule is as it was: one poll without a sign still starts the ten minutes
  again. Whether it should is decided once these fields have been read on real runs.
- **The poll that breaks a stretch is the one read,** not the ones after it. The run's own end is no
  break, unless a poll lands while a starved run frees its memory, just before its command returns:
  about half a second at 6 GiB, against a poll of 10 s.
- **A total far above `starved_s` is a crawl whose signs kept coming back together.** A crawl in which
  one sign stayed away after the first break is not told apart from a run that starved once and then
  got on: both have one break, and a total equal to `starved_s`. The sign named, how long the run went
  on, and the machine's own pressure then have to tell.
- **All three signs are read at every poll,** where the first one missing used to end the reading: a
  break that missed two would otherwise name only the first.

**Levels, not event counters.** In a scope starved on purpose (limits of 64 and 128 MiB, 16 MiB of
swap, 2026-12-12), all three signs held at every sample from the tenth second to the end, three
minutes in. The kernel never killed it, and `memory.swap.events`' `max` stayed at 0: with swap
used up, the kernel stops trying it.

**The slice's use, not the scope's.** What ended runs left charged to the slice, such as files in a
`/tmp` held in memory, uses up the same allowance. On 12-08 the slice's swap was full while the run
itself had peaked at 1.2G of it. The line and the journal say how much was the run's own, since
fewer parallel jobs do not help a run starved by what others left.

**Doubt never stops a run.** A file that cannot be read, or a limit of `max`, reads as not starved.
The run limit still bounds such a run.

**Of two starved runs the one admitted later is stopped first.** The first two signs are the
slice's, so both runs show them together. The earlier run's time towards its stop does not count
while a later run is stalled too, by its own scope's pressure. It is held meanwhile, not set
back: a later run that stalls in one poll of many would otherwise spare the earlier one until the
run limit. Stopping the later one gives the earlier one the slice it was admitted to. A later run
that gets on while the earlier one stalls spares nothing, and neither does one whose `checks` was
killed, which nobody would stop: the earlier one's time counts.

**Whose swap ran out is read, not assumed.** With one run, swap that was not the run's own had
been left by ended runs. With two it may be the other live run's: the line reads the swap of the
other populated scopes, blames ended runs only for the rest, and blames nobody when it cannot
read it.

**Not chosen:**
- **A `MemoryHigh` near `MemoryMax`,** so that the kernel kills instead. Every heavy run could then
  take 2G more from the desktop before anything stopped it.
- **`systemd-oomd`,** the built-in. It acts on pressure alone, and kills with the same 137 as any
  other SIGKILL.

**Not covered:**
- an exclusive run, which has neither limit, and a run in place, which has no cgroup of its own;
- a machine with no swap, or whose swap is full before the slice has used its 2G. The second sign
  never shows there, so a starved run holds its slot until the run limit.

**Exclusive runs get a scope of their own in `app.slice`.** A scope gives a measurement a witness,
a run limit that holds if `checks` is killed, and a way to stop what it leaves behind. Outside
`checks.slice`, a weight of 20 cannot spoil it and `MemoryMax` cannot kill it. The cost: its
numbers are not comparable with ones taken elsewhere, so the journal marks it `scope`.

### What a run leaves in memory

A run's processes are stopped with it, but a file it wrote to a `/tmp` held in memory stays, charged
to the slice. On 2026-12-13 one folder, left by a suite that was stopped partway six days earlier,
held 764 MiB of the 852 MiB that ended runs had in the slice.

- **`checks` tells the run that did it, as it ends.** Whoever ran it knows whether the files are
  wanted. A line in `--status` would reach only someone who looks.
- **Swap and files in RAM are added up.** The kernel moves the pages between the two while the files
  stay: that folder went from 57 MiB in swap to 434 in six minutes, and the sum did not change.
- **The slice is read, not the scope.** A run that is stopped takes its scope with it, and that is the
  run most likely to leave something. What the other live run's scope holds is taken off, before and
  after. When another heavy run ended while this one ran, nothing is said: the difference may be
  either's.
- **The folder is a guess, kept honest by the size.** The kernel does not say whose a page is. Two
  other folders, of 475 and 262 MiB, were written to `/tmp` while a run was live, and were not its:
  the slice held too little for them. So a folder that holds more than was left is never named, nor one
  that holds less than half of it.
- **Of the folders that fit, the closest in size, and the deepest.** One at 100% of what was left beats
  another program's at 107%: being larger is no sign of being the run's. And `/tmp`'s entry is not
  named whole when the run wrote below it: `pytest-of-user` held 271 MiB, of which the run's own
  `pytest-7` was 70, so the line names `pytest-7`, the deepest folder that holds all the run wrote there.
- **Files have to account for it, or nothing is said.** The figure can be wrong, or not the run's
  doing. The kernel brings `memory.stat` up to date late, by up to 2 seconds as seen: 4 of 500 runs that
  deleted their own 90 MiB were told they had left 65 to 77. And runs that open no file in `/tmp` were
  charged up to 218 MiB of shared memory, mostly while they stalled on memory; it was gone within minutes.
  It may be the graphics driver's, which is not proven. Either way the line told a caller to delete files
  that were not there. So the files written during the run have to hold, all together, at least half of
  the figure, the bound one folder has. A figure that files do not account for is
  `unplaced_mib` in the journal, so its rate can still be read; older lines have it as `left_mib`.
- **A figure that is too high hides no files.** A run that left 80 MiB and deleted 170 of its own read as
  having left 205 to 214 in 3 of 215 runs under load. Its files are less than half of that, but they are
  there, so from 64 MiB what they hold is said in place of the figure.
- **64 MiB,** 3% of the slice's swap: of what was in `/tmp` that day the one folder passed it, and the
  next largest that could be a run's took 17.5.

**Not chosen:**
- **Deleting the files.** They may be the result of the run, and the folder is a guess.
- **Waiting 2.5 seconds and reading the figure again.** It would end the late figure only, not the
  shared memory, and hold the slot and the interrupts meanwhile.
- **Giving runs a `TMPDIR` on disk.** It was on disk already. The suite's own script had set another.

## Nested calls

A suite calls a suite, and a script that calls `checks` gets wrapped in it. Without nesting, the
inner call would wait on its own run until it gave up.

- **An admitted run exports `CHECKS_ADMITTED`:** its scope's unit, or `pid:<pid>:<start time>`
  for a run in place.
- **A call honours it, running at once and in place, only when it can prove it:** its own cgroup
  is inside that scope, or that pid, with that start time, is itself or a live ancestor. A shell
  or a server started under an earlier run inherits the variable, and trusted blindly it would
  skip the gate for good. **Not yet watertight:** a caller that sets the variable on purpose
  passes the proof in either form, naming its own shell, an ancestor, or a scope it started
  itself under a `checks-<n>-<n>.scope` name, and runs at once.
- **`--exclusive` inside a heavy run is refused with 64:** it would measure the throttle.
- **A call made from inside an exclusive run, without its admission, counts its whole wait.** It
  queues as a fresh call, and the run waits for the call that waits for the run. A wait behind an
  exclusive run is otherwise not counted, and this one would then last until the run limit. It is
  known by a stale `CHECKS_ADMITTED` that names the run, or by the run's `checks` among its
  ancestors. **Not covered:** a child the service manager started, or a process of the run's own
  scope reparented away from its `checks` with the variable lost, which keep neither. No such call
  was journaled in the 16 days read on 2026-12-16.
- **`checks` never takes another gate's lock**, which its own ancestor might hold.

## Observability

- **The journal** has one tab-separated line per event. Every run that started ends with exactly
  one end event, written last.
- **The label, never the command line**, which can carry secrets in assignments, flags and URLs.
- **The label looks past what only starts another command:** `env`, `timeout`, `systemd-run`, `bash`
  and `python -m`. A third of one workstation's 5,567 runs were labelled with such a name alone. It
  gives up rather than guess, since a word it misreads can be a secret: an unknown option ends the
  search, and a `bash -c` string is read only up to the first character that is not plain. A
  command's need is looked up by the words the label is made from, as
  [A command's need](#a-commands-need) lists them.
- **The script that `npm run` and the like start is named after the subcommand:** `npm run lint`.
  One project's typecheck, lint and build all read `npm run` before, so a tile could not tell them
  apart. The name passes the subcommand's rule, and the need is not looked up by it: what a script
  needs is the project's, and no seed row names one.
- **A stop's words never stand in a label.** Callers read a stop of the gate from four phrases on a
  `checks:` line, and a waiting line quotes other calls' labels: two runs that had only waited were read
  as stopped on 2026-12-16, because a label held `killed`. Rather than have every reader judge where in a
  line the phrase stands (the line of a call that gave up says `not run` last, after the labels it
  quotes), the gate breaks the phrase with a hyphen once, where the call's label is settled. It does not
  refuse the label: a name is no reason to lose a run. Decided 2026-12-16.
- **Nor in a hold's first line, as a waiting line quotes it.** `do not run suites` is a natural thing for
  a hold to say, and it put `not run` into a line that only waits. The quote gets the label's hyphen; the
  hold's file is not touched, and its path is quoted as it is, for whoever opens it. An unparsable line
  of a registry file, the one other free text a waiting line quotes, gets the same hyphen; its file's
  path and its line number are quoted as they are.
- **The gate's files are the interface for other programs,** as a documented format with a version
  ([guide](guide.md#reading-the-gates-state)). `waits_on` says in one word what `reason` says in a
  sentence, so no program takes the sentence apart.
  - **Not chosen, `checks --status --json`:** a widget would start some 250 processes for every
    change it shows (counted with 17 calls waiting).
  - **Not chosen, one status file:** the gate has no process of its own, so every call would write it,
    racing the others, and a killed one would leave it wrong.
- **`contained` comes from the inner stage's proof**, not from `systemd-run`'s status.
- **`peak_mib` is recorded though it overstates:** it is what the slice's values are tuned from.
- **How long a run starved is recorded,** however it ended, with its longest stretch, its total and
  what broke it: it is what the ten minutes, and the rule that one poll starts them again, are tuned
  from.
- **`--status` is read-only.** It makes no file, takes no lock and removes nothing stale, so it
  cannot change what it reports.

## Testing

- **A hermetic table** drives the real script through the `CHECKS_TEST_*` seams, with real
  `flock` and real child processes. Its `systemd-run` stub models both exit-1 cases and a scope
  that stays populated while anything it started lives, both probed on a real user manager.
- **A real table** checks what only a real user manager can show: placement, limits read back,
  two runs live at once, unexpanded words, dispositions, stops, leftovers, a real OOM kill, a slice
  with no unit file.
- **"Could not run" is exit 2, never a pass,** and each table asserts its own row total.
- **Mutation sweeps,** run before 0.1.0 with a harness that is not in this repository: 39 mutants
  of the code, the guide and the table, put in one at a time, each failed at least one row of the
  hermetic table. Among them were the slot tried while waiting, `started` ignored, either witness ignored, the ancestry
  check skipped, leftovers left running, a trap in the inner stage, and a timer holding the
  caller's descriptors.

## Decided

- **One slot.** Decided 2026-11-30: memory is what runs out. Replaced on 2026-12-13.
- **Two slots, within a budget of 6144 MiB counted at real use, and ten minutes of passing.**
  Decided 2026-12-13, from the measurements in "Two runs at once". The budget goes down to 4096
  if, two weeks after it goes live, the journal counts more than 3 runs stopped as starved or
  OOM-killed while two were live (`beside=` in their `detail`). The slice's limits, the exclusive
  run and the hour's give-up stay as they were.
- **6G high, 8G max, 2G of swap, weight 20.** Decided 2026-11-30: containment ships with the
  gate, and the journal's peaks tune the values.
- **A floor of 2048 MiB, and 1536 MiB for an unknown command.** Decided 2026-11-30: on the machine
  it was built for, with about 7.6 GiB available at best while busy, 3.5 GiB admits ordinary
  compiler and test-runner calls, where 4096 plus 4096 would have turned most into give-ups.
- **No learned need; an exclusive run in its own scope; time counted poll by poll.** Decided
  2026-11-30, for the reasons in the sections above.
- **A run limit of two hours.** Decided 2026-12-02, up from one: a full suite on the machine it
  was built for took 24 to 38 minutes on CI runners and runs slower at weight 20 on a busy machine. A per-call limit was
  rejected: a caller may not widen its own gate. The cost: a hung run holds its slot for two
  hours, while its waiters give up after one; behind a hung exclusive run, they wait the two hours.
- **A wait behind an exclusive run is not counted toward giving up.** Decided 2026-12-16, from the
  counts in "Admission: a queue, then two slots". Not chosen: a call that fits starting beside a
  quiet exclusive run, a limit on an exclusive run's length, and exclusive calls in order of arrival.
- **A run starved of memory for ten minutes is stopped, with 122.** Decided 2026-12-12, for the
  reasons and from the measurements in "A starved run". The slice's limits stay as they were. The
  cost: a run that would have got through after more than ten starved minutes is stopped too.
- **A scope is described by its label**, never its command line. Decided 2026-12-02.

**Asked for, not built:** the holder exemption, windows opened through `checks`, a per-call load
cap that can only tighten, a need learned from anonymous memory, a per-run `MemoryHigh`,
admission by memory pressure, more than two slots, a budget set per machine, offloading to a
build machine.
