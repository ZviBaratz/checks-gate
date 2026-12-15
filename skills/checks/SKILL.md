---
name: checks
description: Use when about to run a test suite, a build, a linter over a whole tree or `pre-commit run --all-files` on a machine where `checks` is on PATH, when a `checks` call waits or ends with status 75, 122, 124 or 137, or when measuring how fast something runs there.
---

# Heavy runs through `checks`

`checks` is one queue for heavy work, shared by every shell and agent of the user. It waits for a turn, runs the
command once inside a memory limit, and passes its output and exit status through.

```bash
checks -- pytest -q > test.log 2>&1; echo "status $?"
```

- **Heavy:** a whole suite, a build, a linter over the tree, `pre-commit run --all-files`. Wrap these.
- **Light:** one test file, a linter on one file, the hooks of a commit. Run these directly.
- **You wrap the command; a script never wraps itself.** A `checks` call inside a run starts at once, as part of it.

## The call

| Option | Use |
|---|---|
| `--needs-mib N` | the memory the command needs, in MiB: see "Size the claim". At most 8192 |
| `--label TEXT` | the name shown in the queue and the journal. Give one to a `bash -c` string or a script with a vague name |
| `--exclusive` | a measurement, with the machine to itself: see "Measure" |
| `--status` | what runs, what waits and why, and the memory available. Changes nothing. Exits 2 when it could not read it all |
| `-h`, `--help` | the usage |
| `--` | ends the options; the command follows |

Three habits keep a turn and its result:

- **Start it in your shell tool's own background mode,** so that you are told when it ends. The wait alone can be an hour,
  and a call that the tool kills at its time limit loses its turn.
- **Put a time limit inside, never outside:** `checks -- timeout 600 make test`. With `timeout 600 checks -- make test`
  the wait uses up the limit, and the 124 that comes back is `timeout`'s: nothing may have run.
- **Keep the status.** `checks -- make test | tail` returns `tail`'s. Write to a file as above, or `set -o pipefail`.

## What came back

Read the last `checks:` line on stderr with the status. **Without such a line, 75, 122, 124 and 137 are the
command's own**, or those of a `timeout` around it.

| Status | It means | Do |
|---|---|---|
| the command's own | it ran | read it as if `checks` were not there |
| **75** | **not run:** it waited an hour, or the gate could not work | Say it did not run. Never run the command without `checks` instead. If the line says it waited, queue it again through `checks`, once, and say that you did. If it gives another reason, report that |
| **122** | stopped: starved of memory for ten minutes | Not a test failure. Do what the line says first, usually half as many parallel jobs. A larger `--needs-mib` does not help |
| **124** | stopped at the run limit of two hours | Not a test failure. Report it; split the work into several calls |
| **137** | killed; the line says whether at the 8 GiB ceiling | Not a test failure. If another run was live beside it, the cause may be that run: run it again once, as it is. Alone, or killed twice: half as many parallel jobs |
| **64** | a usage error | Fix the call |
| **128 + N** | interrupted by signal N: 143 is SIGTERM, 130 SIGINT, 129 SIGHUP | Something stopped the call, often your own tool's time limit. It may never have run |

Lines that are not failures:

- **`running it once, in place, uncontained`**: no memory limit could be set, so the command ran without one. Its status
  is its own. Do not run it again for this; report the line.
- **`stopped N processes the command left running`**: a daemon the command started is gone. Start one that must
  outlive the run outside `checks`.
- **`left N MiB in memory when it ended, most likely PATH`**: files the run wrote to a `/tmp` held in memory take that much from
  every later run. The path is a guess: look at it, and delete it if your run made it and nobody needs it.

## The queue

- **Order of arrival.** Exclusive calls go first. Two runs are live at once when both fit a budget of 6144 MiB.
- **A run starts when** it fits beside the live one, and the memory available is at least 2048 MiB plus its need.
- **A call that fits may pass a first call that cannot start,** for ten minutes. After that, everyone waits behind it.
- **A wait is normal.** The `waiting:` lines and `checks --status` say on what. Meanwhile do what does not need the result.
  No option waits longer than the hour, or skips the queue.
- **One call for each piece of work.** A sweep of many runs is one `checks` call a run, never one around the whole sweep.
- **A hold or a window** blocks every call: a person or a workflow has the machine. Wait, or report it. If your own workflow
  set it, your calls wait on it too, until it is removed.
- **Another session's call is not yours to stop,** waiting or running. Tell the user what it is and how long it has been there.

## Size the claim

With no `--needs-mib`, a command in the tool's own table gets its measured need, and any other 1536 MiB.

- **Claim what the run uses at its peak,** not a safe maximum. Too large, and it waits for memory it does not need, then
  holds up everyone behind it. Too small, and a second run starts beside it before its real use shows.
- **Read what it used last time,** in MiB. The label is the command and its subcommand, or your `--label`. The figure counts
  cached files too, so it reads high for a build:

  ```bash
  awk -F'\t' '$2 == "ended" && $4 == "make test" { print $1, "claimed", $7, "peak", $13 }' \
    "${XDG_STATE_HOME:-$HOME/.local/state}/checks/journal.tsv" | tail -n 5
  ```

- **A claim is not a limit, and raises none.** Every heavy run slows down above 6 GiB and is killed at 8 GiB, shared with the
  run beside it.
- **A run that peaks near 6 GiB** runs alone, at the edge of that limit, and starts only with about 8 GiB available. Give it
  fewer parallel jobs and a smaller claim, and say so in your report. If it has no such setting, claim its peak and let it wait.

## Measure

```bash
checks --exclusive --label 'bench, new' -- ./bench.sh
```

- **It waits until nothing else runs through `checks`,** then runs with no CPU or memory limit.
- **Compare only like with like.** A figure from `--exclusive`, one from a plain `checks` run and one taken directly in a
  shell are three kinds. To compare with an old figure taken directly, measure the old version again with `--exclusive`
  and compare the two new figures.
- Inside a heavy run it is refused with 64.

## The journal

One tab-separated line for each event, in the file above: 1 time, 2 event, 4 label, 7 claim, 8 seconds waited, 9 what it
waited on, 10 status, 12 seconds run, 13 peak. An event `gave-up` ran nothing.
