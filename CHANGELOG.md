# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow
[Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## Unreleased

### Added

- **A skill for coding agents, `skills/checks/SKILL.md`:** when to call `checks`, how to keep a turn in the queue and the
  command's status, what to do on each exit status, how to size `--needs-mib` from the journal, and how to measure.
  `scripts/test-skill.sh` fails when it names an option or an exit status the code does not have, leaves one out,
  states a limit that is not the code's or has no row, quotes a message the code does not print, or misplaces a journal
  column. Nothing links it until you do: the README has the line.
- **The link to another machine:** `checks-link@<name>`, a user service, holds one ssh connection to a
  machine such as a build server and keeps `$XDG_RUNTIME_DIR/checks/machines/<name>` saying what that
  machine runs and whether it answers. On the machine, `checks-report` runs while the connection is open
  and ends with it. It reads the jobs and the calls that wait from what `suite-slot` writes there,
  and suite-slot's limits from the key's line. Each line is checked before it is written; the link retries a machine that is away,
  more slowly each time, up to once in 10 minutes. The guide's "Other machines" says how to add one.
  Nothing is turned on until you do.
- **A label names the script that `npm run` starts:** `npm run lint`, where it was `npm run`. So for
  `npm run-script`, `pnpm run`, `pnpm run-script`, `yarn run`, `bun run` and `deno task` too. The name
  passes the rule a subcommand passes; a command's need is not looked up by it. The link to another
  machine takes such a label of three words from `checks-report`, and no other.
- **The journal names the repository a call ran in:** a new last column, `repository`, holds the
  origin's `owner/name` in a git checkout or a linked worktree, the main checkout's full path when
  there is no origin a host holds (of a submodule, or of a repository whose git directory is kept
  apart, the git directory's), and the working directory's full path outside a repository. Two
  worktrees of one repository were two names in `checkout`, which stays as it was. The origin's URL is
  never written, as it can hold a token.
- **The journal says what broke a starved run's count.** Beside `starved_s=N`, its longest starved
  stretch, the `detail` of a run that starved holds `starved_total_s=N`, all the time it starved, and
  `starved_breaks=N`, how often that time was broken while it went on. After a break it names what was
  missing: `breaks_memory=N`, `breaks_swap=N` and `breaks_stall=N`, and `breaks_unread=N` when a file
  could not be read or a limit of the slice was `max`. Two runs crawled for 25 minutes on 2026-12-14 without a stretch over 350 s, and
  the journal could not say why. When a run is stopped does not change.
- **The guide names a gap: a kill from outside the gate** (#9). earlyoom and its kind signal one process: SIGTERM,
  or SIGKILL once memory is lower still. The run ends with the command's own status, no `checks:` line that names a
  kill (when the command left processes running, the line that says it stopped them names no kill), and `ended` in the
  journal, with nothing that names a kill. The gate names a kill only when the run ended with 137 and its inner stage
  went with it. "Limits and known gaps" says so. The gate is unchanged.

### Changed

- **What is heavy is said by time:** a test run, a build, a linter or type-check, or `pre-commit` on all files, that runs
  30 s or more; under 30 s it is light whatever its kind. A whole suite, a build, a type-check of the tree and
  `pre-commit` on all files are wrapped from the first run, anything else once the hook has named it, and what a session
  has seen end well under 30 s it runs directly. Before, the skill called a linter over the tree heavy at any length and
  one test file light at any length. The list's one home is the skill's "Heavy" and "Light" lines; the README and the
  guide hold them as the skill has them. `scripts/test-skill.sh` fails when the skill's lines or its description name
  other kinds, when the README's or the guide's two lines differ from the skill's, or when one of the three says the
  earlier list.

- **A label never says what a stop says.** A caller reads a stop of the gate from `not run`, `stopped at
  the run limit`, `stopped: starved` or `killed` on a `checks:` line, and a waiting line quotes other
  calls' labels, so a label such as `mutant killed-never` made a wait read as a stop. Such words in a
  label, given or made from the command, now get a hyphen (`kill-ed`, `not-run`), and a control character
  becomes a space, in the lines, the queue, `--status` and the journal alike.
- **Nor does the first line of a hold, where a waiting line quotes it:** `do not run suites` is quoted as
  `do not-run suites`, in the waiting lines, `--status` and the journal alike. The hold's file and path
  stay as they are.
- **Nor does an unparsable line of a registry file,** the one other free text a waiting line quotes:
  `FILE:LINE: unparsable registry line: do not-run suites`, everywhere the hold's line is so. The
  registry file, its path and the line's number stay as they are.
- **A wait behind an `--exclusive` run is not counted toward giving up.** A call gives up with 75 once
  it has waited an hour not counting the polls in which an exclusive run had the machine, so a call
  behind a measurement keeps its place. Its wait line says `a measurement has the machine to itself:
  nothing starts beside it, and this wait is not counted toward giving up`, where it said the run's
  memory could not be counted, and `--status` says the same in `budget:`. `waited_s` still holds the
  whole wait; `detail` holds `behind_exclusive_s=N` on the `ended`, `gave-up` and `interrupted` lines.
  Every waiting call is told, not only the head of the queue. The hour is paused only while the
  measurement's own `checks` is alive, as it enforces the run limit. Over 16 days, 29 of
  110 give-ups ended behind three measurements that were healthy and quiet by design (1 to 13% of a
  core). The cost: behind a measurement that hangs, a call waits up to the two-hour run limit before
  its hour, and measurements queued one after another add up. A call made from inside the measurement, which the run itself waits for, still counts its
  whole wait.
- **A command's need is looked up past the same wrappers as its label,** where it stopped at `env`:
  `timeout 600 pre-commit run` now needs 1088 MiB, as `pre-commit run` does, not the default 1536,
  and `bash -x scripts/test-x.sh` matches `test-x.sh`. A `bash -c` string that runs more than the
  command its label names needs the default, as does a wrapper option the label does not know.
- **What a run left in memory is named more closely:** the deepest folder that holds what the run
  wrote there, so a folder many runs share is not named whole, and of two that could each account
  for it, the closer in size. A control character in a folder's name is shown as a space.

### Fixed

- **The skill's description names 143, 130 and 129:** a call that ends with one now sends a session to the skill,
  whose `128 + N` row says what to do. The description named only 75, 122, 124 and 137, so the row was read only where
  the skill was already loaded. `scripts/test-skill.sh` fails when the description leaves out a status of the code
  but 2 and 64.
- **The exit tables no longer read every 128 + N as the call interrupted** (#9). The `128 + N` rows of the skill,
  the README and the guide said `checks` itself was interrupted. 143, 130 or 129 is also the command's own when a
  signal from outside the gate, such as earlyoom's SIGTERM, ended the command or a process whose status it passes on,
  and no `checks:` line names either: the journal tells the two apart, `ended` for the command's own status,
  `interrupted` for the gate's. The rows now say so; the skill says how to find the call's journal line, and what to
  do on each.
- **Two rows of `scripts/test-checks.sh` no longer fail now and then on a fragmented disk.** "Of such a figure,
  files of 64 MiB are said, and of 63 MiB not" and "of a figure more than twice what the run's files hold" expected
  `unplaced_mib` to be the figure less the MiB the file was given. On ext4, where the table's stand-in for `/tmp`
  lies, a file split into more than four extents takes a block more for their index, and the figure read 105 for
  106, or 89 for 90. The rows now take what the file takes, as the gate counts it. The gate and its journal are
  unchanged.
- **A long hold or registry line no longer makes a waiting call late.** A waiting call quotes the hold's
  first line, or a registry line it cannot parse, at every check of the windows, with a stop's words given
  a hyphen. Each phrase found began the search again from the start of the text, so a line of 4,000
  `killed` (28,000 bytes) took 9.5 s to quote, and a call capped at 1 s gave up after 38 s. Now each
  spelling of a phrase is broken everywhere at once: that line takes about 30 ms. What a quote says is the
  same as before, for labels too.
- **A run is told it left memory only when files account for it.** The line said `in files checks could
  not place; until they are deleted …` also when there was nothing to delete: the kernel's figure was
  late and still counted files the run had deleted itself, or held shared memory the run did not write.
  Now the files written during the run have to hold at least half of the figure, all together. When they
  do and no one folder fits, the line says they are spread over several places, or in a folder that holds
  more than that. When they do not, the line says what they hold, from 64 MiB, or nothing, and the
  journal's `detail` has what they do not account for as `unplaced_mib=N`.
- **A folder whose name starts with a tab is named with it,** as is a file at the top of `/tmp`
  whose name ends with one: the line named a folder that did not exist, or another of the same name.
  And the search for that folder sums what a run wrote in one `awk` pass, where it read each file in
  a shell loop: for 100,000 files in a few folders it takes about 0.15 s, where it took about 3. Files
  at the top of `/tmp` are each an entry of their own, and still cost a step each. It needs an `awk`
  that splits records at a NUL.
- **`umask` in a `bash -c` string is passed over as a command that only prepares,** as `cd` is:
  `bash -c 'cd web && umask 022 && pre-commit run'` is `pre-commit run`, where it was `umask`, and
  needs 1088 MiB as `pre-commit` does, where it needed the default 1536.
- **A run that ends in the moment a waiting call reads the slice is no longer called a run no record
  explains.** The call read the slice as populated, then found no live record, as the run's had just
  gone; it now reads the slice once more before it says so.
- **Of two folders equally close to what a run left, the one named no longer depends on bash's hash:**
  the first by name is.

## 0.3.0 - 2026-12-13

### Added

- **The gate's files are a documented format, version 1,** for a program that shows what runs and what
  waits: the guide's "Reading the gate's state". A ticket has two new keys: `format=1`, and
  `waits_on`, which is `turn`, `run`, `memory`, `window` or `unknown`. Everything that read a ticket
  before still can.
- **A label looks past `timeout`, `systemd-run`, `bash` and `python -m`** to the command they start,
  as it did past `env`: `timeout 600 npm test` is `npm test`. When `checks` cannot tell for certain,
  the label is the wrapper's own name. A command's need is looked up as before.
- **A heavy run that leaves 64 MiB or more in memory is told so when it ends:** how much, and most
  likely in which folder of a `/tmp`, `/dev/shm` or `$XDG_RUNTIME_DIR` held in memory. The journal's
  `detail` has both, as `left_mib=N left_path=PATH`. Such files stay charged to `checks.slice`, so
  every later run has that much less, until they are deleted. `checks` deletes nothing.
- **A run stopped as starved by what ended runs left is told which folders:** the largest three that
  the journal records and that still hold a file from then.
- **`--status` says what the budget counts and how many slots are held.** For a head of the queue
  it also says how long ago it first waited on memory or on the budget, how many calls are behind
  it, and whether a call that fits may still pass it.
- **A ticket has a new key, `head_waits_since`,** and the journal's `detail` has `beside=N` and
  `passed_head=1`. The journal's columns are as they were. The runtime directory has two new lock
  files, `slot-2.lock` and `admission.lock`.

### Changed

- **Up to two heavy runs are live at once, where there was one.** A second run starts beside a live
  one when both fit a budget of 6144 MiB, each live run counted at the larger of its need and its
  scope's `memory.peak` so far. A run that needs more than the budget runs alone, as does an
  `--exclusive` run, and nothing starts beside a run that cannot be counted: one in place, or one
  whose peak cannot be read. The slice's limits are unchanged, and bound the two runs together.
- **A call that fits may start ahead of the head of the queue,** while the head could not start:
  for 10 minutes from the head's first wait on memory or on the budget. A head behind two live runs
  has not begun them. After them nothing passes it. An `--exclusive` head is never passed. Calls
  that pass do not go in their order of arrival among themselves.
- **Of two starved runs the one admitted later is stopped first.** The earlier one's time towards
  its stop does not count while the later one is stalled too.
- **A run stopped as starved is told when a run still live beside it holds most of the swap,** and
  to rerun once that run has ended, where it was told that ended runs had left it.
- **A run killed at the slice's ceiling beside another run is told that the ceiling is for the
  two,** and that the kernel kills the largest process in the slice, in whichever run it is.
- **What a run left in memory leaves out what the other live run holds,** and goes unsaid when
  another heavy run's end was journaled while it ran.
- **A slice that holds a run no record explains is read scope by scope,** and the waiter's line names
  the scope. A lock that cannot be used reads `a slot's lock cannot be used` or `the admission lock
  cannot be used`.
- **A label leaves out a second word that has a digit or a `:` in it,** as a token or a
  `user:password` has: `make e2e` is now `make`. It also leaves out the second word of `echo` and `printf`, and a first
  word that is an assignment or a whole command line.

### Fixed

- **The argument of an `env` option that `checks` does not know no longer reaches the label.**
- **A call interrupted as its run was about to start is journaled before its run record goes,** as
  every other run is.
- **A `starved` line's `detail` holds `memory.high=` and `memory.swap.max=` once,** as read when the
  run was stopped. On a slice with the wrong limits they were there twice.
- **The docs give the lowest pressure read once a starved run had stalled as it was:** 6.02, so the
  3% that counts as stalled is half of it. They also say that a stall from outside the slice
  counts, and that one that has ended counts for up to three and a half minutes more.

## 0.2.0 - 2026-12-13

### Added

- **A heavy run starved of memory is stopped, with exit status 122,** instead of crawling until the
  two-hour run limit with every other call waiting behind it (#14). It is starved when, for ten
  minutes in a row, `checks.slice` is at its `MemoryHigh` with its `MemorySwapMax` used up, and the
  run is stalled on memory for at least 3% of the last minute. A `checks:` line gives the
  readings and what to change, and the journal has a new event, `starved`. Where swap is missing,
  or full before the slice's allowance is used, a starved run is not told apart.
- **The journal's `detail` says how long a run starved:** `starved_s=N`, its longest stretch, on
  the end event of any run that did.

### Fixed

- **The docs no longer say that running out of swap ends in a kill.** Between `MemoryHigh` and
  `MemoryMax` the kernel throttles a run and leaves it alive.

## 0.1.0 - 2026-12-03

The first release: `checks` moved out of the dotfiles repository it was built in, with its
behaviour unchanged.

### Added

- **`checks`, one gate for heavy check suites, shared by every shell of one user.** A call
  queues, waits until no registered window or hold blocks it, no earlier run is alive and
  MemAvailable is at least 2048 MiB plus the command's need, then runs the command in a
  transient scope in `checks.slice` (`CPUWeight=20`, `MemoryHigh=6G`, `MemoryMax=8G`,
  `MemorySwapMax=2G`). `--exclusive` runs a measurement alone, in a scope of its own in
  `app.slice`. `--status` shows the live run and the queue, read-only.
  - **The exit statuses are a contract:** 75 means not run (report it, and do not rerun the
    command without `checks`), 124 the two-hour run limit, 64 a usage error, 137 with a
    `checks:` line a run killed by SIGKILL (the line says whether the slice counted an OOM
    kill), and 128 + N `checks` itself interrupted. Otherwise the command's own status.
  - **Containment is proved, not assumed:** the run's own cgroup and the slice's limits are read
    back from the kernel's files on every run, and the journal says `contained=yes` only when
    both hold.
  - **A command is never run twice.** When no scope could be made, it runs once, in place,
    uncontained, and the journal says so.
  - **The systemd floor is 254**, for `systemd-run --expand-environment=no`.
  - **A run's scope is described by its label**, never by its command line, so the user journal
    does not record a command line that could carry a secret.
- **`install.sh`** links `~/.local/bin/checks` and the slice into `~/.config/systemd/user`, and
  reloads the user manager. `--check` reports what is in place and changes nothing; `--remove`
  takes the links away. It never enables or starts anything, and refuses on systemd below 254
  or bash below 5.1.
- **State tables:** `scripts/test-checks.sh` (151 rows, hermetic, in CI on Ubuntu 22.04 and
  24.04), `scripts/test-install.sh` (46 rows, hermetic), and `scripts/test-checks-systemd.sh`
  (11 rows, against a real user manager, run directly and never through `checks`).
