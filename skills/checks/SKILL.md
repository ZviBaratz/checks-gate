---
name: checks
description: Use when about to start a test run, a build, a linter or type-check, or `pre-commit` on all files, which is heavy when it runs 30 s or more, on a machine where `checks` is on PATH, when a `checks` call waits or ends with status 75, 122, 124, 137, or 128 + N such as 143, 130 or 129, or when measuring how fast something runs there.
---

# Heavy runs through `checks`

`checks` is one queue for heavy work, shared by every shell and agent of the user. It waits for a turn, runs the
command once inside a memory limit, and passes its output and exit status through.

```bash
checks -- pytest -q > test.log 2>&1; echo "status $?"
```

- **Heavy:** a test run, a build, a linter or type-check, or `pre-commit` on all files, that runs 30 s or more. A whole
  suite, a build, a type-check of the tree and `pre-commit` on all files are wrapped from the first run, anything else once
  the hook has named it.
- **Light:** under 30 s, whatever its kind. What a session has seen end well under 30 s it runs directly.
- **You wrap the command; a script never wraps itself.** A `checks` call inside a run starts at once, as part of it.

## The call

| Option | Use |
|---|---|
| `--needs-mib N` | the memory the command needs, in MiB: see "Size the claim". At most 8192 |
| `--label TEXT` | the name shown in the queue and the journal. Give one to a script with a vague name, and to a `bash -c` string: `checks -- a && b` gates `a` alone. A stop's phrase in it ("What came back") is shown and journaled with a hyphen: "kill-ed", "not-run", "stopped-at the run limit", "stopped:-starved" |
| `--exclusive` | a measurement, with the machine to itself: see "Measure" |
| `--status` | what runs, what waits and why, and the memory available. Changes nothing. Exits 2 when the runtime, queue or runs directory cannot be read |
| `-h`, `--help` | the usage |
| `--` | ends the options; the command follows |

Three habits keep a turn and its result:

- **Start it in your shell tool's own background mode,** so that you are told when it ends. The wait alone can be an hour,
  and longer behind a measurement, and a call that the tool kills at its time limit loses its turn.
- **If it needs a time limit, put it inside, never outside:** `checks -- timeout 600 make test`. With `timeout 600 checks -- make test`
  the wait uses up the limit, and the 124 that comes back is `timeout`'s: nothing may have run.
- **Keep the status.** `checks -- make test | tail` returns `tail`'s. Write to a file as above, or `set -o pipefail`.

## What came back

Read every `checks:` line on stderr, not only the last. The gate refused or stopped the call only when one says
`not run`, `stopped at the run limit`, `stopped: starved` or `killed`. **With none of these, 75, 122, 124 and 137 are
the command's own**, or a `timeout`'s around it. A `waiting:` line does not change that.

| Status | It means | Do |
|---|---|---|
| the command's own | it ran | read it as if `checks` were not there |
| **75** | **not run:** it waited an hour, time behind a measurement not counted, or the gate could not work | Say it did not run. Never run the command without `checks` instead. If the line says it waited, queue it again through `checks`, once, with the claim corrected if it was too large, and say that you did. If it gives another reason, report that |
| **122** | stopped: starved of memory for ten minutes | Not a test failure. Do what the line says first, usually half as many parallel jobs; files it names are a guess, as below. A larger `--needs-mib` does not help |
| **124** | stopped at the run limit of two hours | Not a test failure, but the command may have hung: look at its last output. Report it; if it was working, split it into several calls |
| **137** | killed; the line says whether at the 8 GiB ceiling | Not a test failure. If the line says another run was live beside it, the cause may be that run: run it again once, as it is. Alone, or killed twice: half as many parallel jobs |
| **64** | a usage error | Fix the call |
| **128 + N** | ended by signal N: 143 is SIGTERM, 130 SIGINT, 129 SIGHUP. Either `checks` itself was interrupted, or the status is the command's own: a signal from outside the gate, such as earlyoom's SIGTERM, to the command or to a process whose status it passes on. No `checks:` line names either | Your own tool says when its time limit stopped the call. Otherwise the journal tells the two apart ("The journal"): the call's line is the last `ended` or `interrupted` with its label (column 4) and checkout (column 5). `interrupted`: something stopped the call; with no `run_s` it never ran. Start it again in your tool's background mode. `ended`: the command's own. Report a signal from outside the gate, not a test failure, and run it again once, as it is |

Lines that are not failures:

- **`running it once, in place, uncontained`**: no memory limit could be set, so the command ran without one. Its status
  is its own. Do not run it again for this; report the line.
- **`the command left running when it returned`**: a daemon the command started is gone. Start one that must
  outlive the run outside `checks`.
- **`left N MiB in memory when it ended`**: files the run wrote to a `/tmp` held in memory take that much from every later
  run. The path after `most likely` is a guess: look at it, and delete it if your run made it and nobody needs it.

## The queue

- **Order of arrival,** with exclusive calls before every other. Two runs are live at once when both fit a budget of 6144 MiB.
- **A run starts when** it fits beside the live one, and the memory available is at least 2048 MiB plus its need.
- **A call that fits may pass a first call that cannot start,** and may pass it for ten minutes. After that, everyone waits
  behind it. A first call that is exclusive is never passed: nothing starts from when it queues until it has ended.
- **A wait is normal.** The `waiting:` lines and `checks --status` say on what. Meanwhile do what does not need the result.
  No option waits longer than the hour, not counting time behind a measurement. Only `--exclusive` goes ahead, and it
  is for measurements.
- **Behind a measurement a call keeps its place.** While an `--exclusive` run is live nothing starts, and the line says
  `a measurement has the machine to itself`. What a call waits then is not counted toward giving up, up to the two-hour
  run limit for each measurement.
- **One call for each piece of work.** A sweep of many runs is one `checks` call a run, never one around the whole sweep.
- **A hold or a window** blocks every call: a person or a workflow has the machine. Wait, or report it. If your own workflow
  set it, your calls wait on it too, until it is removed.
- **Another session's call is not yours to stop,** waiting or running. Tell the user what it is and how long it has been there.

## Size the claim

With no `--needs-mib`, a command in the tool's own table gets its measured need, and any other 1536 MiB.

- **Claim what the run uses at its peak,** not a safe maximum. Too large, and it waits for memory it does not need, then
  holds up everyone behind it. Too small, and a second run starts beside it before its real use shows.
- **Your own call waits on a claim you now know is too large:** stop it and queue it again with the right claim, also when a
  project's note gives the larger one.
- **Read what it used last time,** in MiB. Take the label from the call's own `checks:` lines (`checks: LABEL — …`), or give a
  `--label`: `make -j4 test` and `make -C web test` are both labelled `make`. The journal holds every project's runs: keep
  the lines of yours. A run that failed in seconds says nothing of its need. The figure counts cached files too, so it reads
  high for a build:

  ```bash
  awk -F'\t' '$2 ~ /^(ended|run-limit|starved|oom-kill)$/ && $4 == "make test" {
    print "time", $1, "event", $2, "exit", $10, "run_s", $12, "need_mib", $7, "peak_mib", $13, "repository", $16 }' \
    "${XDG_STATE_HOME:-$HOME/.local/state}/checks/journal.tsv" | tail -n 5
  ```

- **A claim is not a limit, and raises none.** Every heavy run slows down above 6 GiB and is killed at 8 GiB, shared with the
  run beside it.
- **A run that peaks near that limit** runs alone, at its edge, and waits long for the memory to start. Give it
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
- **Keep it short, and call `checks` from inside it only directly.** Every other call waits for as long as it runs, and none
  gives up meanwhile. A `checks` call from its own command runs at once when it inherits the run's environment and cgroup;
  one that does not waits for the run that waits for it.

## The journal

One tab-separated line for each event, in the file above. Its columns: 1 time, 2 event, 4 label, 5 checkout, 7 need_mib, 8 waited_s, 9 reason, 10 exit, 12 run_s, 13 peak_mib, 16 repository.
An event `gave-up` ran nothing, nor did an `interrupted` one with no `run_s`.
