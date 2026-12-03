# Reporting a problem

## A way around the gate

`checks` is a cooperative gate, not a boundary: a caller that runs its command without
`checks` is not stopped. Within that, a way for a caller of `checks` to start a run that skips
the queue, the memory floor or the slice, or to start two runs at once, is a bug worth a report.
The known ones are listed in [docs/guide.md](docs/guide.md); check there first.

## A vulnerability

Something that makes `checks` run a command twice, run a command it was not given, stop a
process it did not start, or print a command line where it promises a label, is a
vulnerability. Report it privately, through GitHub's "Report a vulnerability" on this
repository's Security tab, and not in a public issue.

## What to leave out of a report

Never paste a journal line or a `--status` output from your machine without reading it first:
a label you chose, a path or a checkout name can say more than you meant. A reproduction built
from `true`, `sleep` and `scripts/test-checks.sh`'s seams is the most useful thing to attach.
