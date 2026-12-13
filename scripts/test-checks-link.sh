#!/usr/bin/env bash
#
# scripts/test-checks-link.sh
# ===========================
#
# State table for the link to another machine: bin/checks-report, which runs on the machine, and
# bin/checks-link, which holds the connection and writes machines/<name> on the laptop. Guide:
# docs/guide.md, "Other machines".
#
# HERMETIC. No connection is made: a stand-in for ssh plays each connection from a list, running
# the real report in place where a row needs it, and a stand-in for sleep records each wait and
# returns at once. Every row runs under a fresh CHECKS_TEST_ROOT, so the machines folder, the
# report's /proc and its slot folder are files in the table's temporary directory.
#
# "Could not run" is exit 2, never a pass. The suite asserts its own row total.
#
# Requires: bash >= 5.1, cat, cut, flock, getconf, grep, head, mkfifo, mktemp, paste, python3, sed, seq, stat,
# tail, tr, wc. No sudo, no network.
#
# Usage: bash scripts/test-checks-link.sh

set -uo pipefail

REPOSITORY_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
LINK_COMMAND="$REPOSITORY_DIR/bin/checks-link"
REPORT_COMMAND="$REPOSITORY_DIR/bin/checks-report"
GUIDE_PATH="$REPOSITORY_DIR/docs/guide.md"

PASS=0; FAIL=0
ok()    { printf '  \033[0;32m✓\033[0m %s\n' "$*"; PASS=$((PASS+1)); }
bad()   { printf '  \033[1;31m✗\033[0m %s\n' "$*"; FAIL=$((FAIL+1)); }
# check NAME ACTUAL EXPECTED — one row: passes when ACTUAL is EXPECTED, byte for byte.
check() { if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1 — expected '$3', got '$2'"; fi; }
# cannot_run REASON — the table could not run: says why on stderr and exits 2.
# Never called inside $(…), where the exit would end only the substitution.
cannot_run() { printf '\033[1;31mCANNOT RUN\033[0m: %s\n' "$*" >&2; exit 2; }
# section TITLE — prints a section heading.
section() { printf '\n%s\n' "$1"; }

readonly MINIMUM_BASH_MAJOR=5 MINIMUM_BASH_MINOR=1
if (( BASH_VERSINFO[0] < MINIMUM_BASH_MAJOR ||
      (BASH_VERSINFO[0] == MINIMUM_BASH_MAJOR && BASH_VERSINFO[1] < MINIMUM_BASH_MINOR) )); then
    cannot_run "bash $BASH_VERSION is older than $MINIMUM_BASH_MAJOR.$MINIMUM_BASH_MINOR"
fi
for tool in cat cut flock getconf grep head mkfifo mktemp paste python3 sed seq stat tail tr wc; do
    command -v "$tool" >/dev/null || cannot_run "$tool is required"
done
[[ -r $GUIDE_PATH ]] || cannot_run "$GUIDE_PATH cannot be read"

while IFS= read -r seam_name; do unset "$seam_name"; done < <(compgen -v CHECKS_TEST_)
unset CHECKS_LINK_KEY

readonly MACHINE=testbox
readonly REPORT_PERIOD_S=0.05
# The rows about a hung connection close it after this; every other row has ROOMY_SILENCE_LIMIT_S,
# so a busy machine starting the stand-in slowly never closes a connection before its first line.
readonly SILENCE_LIMIT_S=1
readonly ROOMY_SILENCE_LIMIT_S=20
readonly WAIT_FOR_POLL_S=0.05
readonly WAIT_FOR_TIMEOUT_S=20
# The design's measure: gone 2 s after the laptop's side was killed.
readonly REPORT_GONE_WITHIN_S=2
# One byte past the longest line the link takes, of 8192 bytes.
readonly OVER_LONG_PREFIX_BYTES=8193
# Long enough for a line, short enough that a report every REPORT_PERIOD_S does not speak again.
# A look a second, so a heartbeat every six: a change is seen within three, and nothing comes for
# two and a half seconds after it.
readonly CHANGE_PERIOD_S=1
readonly CHANGE_SEEN_WITHIN_S=3
readonly QUIET_AFTER_CHANGE_S=2.5
# Longer than NEVER_AGAIN_PERIOD_S: the link does not close the connection itself in that row.
readonly NEVER_SILENT_LIMIT_S=60
# Longer than any row waits: a report with this period speaks once, then only at the end of its input.
readonly NEVER_AGAIN_PERIOD_S=30
# The waits between connections, from the first failure to the eighth: they double up to ten minutes.
readonly EXPECTED_RETRY_WAITS='15 30 60 120 240 480 600 600'
readonly MADE_UP_TOKEN=madeup5token7
# A line the report could send, with no job; and one with a job.
readonly GOOD_LINE=$'format=1\tload1=0.50\tcpus=16\tmem_available_mib=30000\tslots_total=2\tload_limit=12\twaiting=0\taccepting=yes\trefuses_because='
readonly GOOD_LINE_WITH_JOB=$'format=1\tload1=2.00\tcpus=16\tmem_available_mib=29000\tslots_total=2\tload_limit=12\twaiting=1\taccepting=yes\trefuses_because=\tjob=npm test|web|1700000000|checks|r-1'

T="$(mktemp -d)" || cannot_run "mktemp"
background_pids=()
# cleanup_table — kills what a row left running, then removes the temp dir.
cleanup_table() {
    local background_pid
    for background_pid in "${background_pids[@]}"; do
        # A group that has ended is the usual case, not a fault.
        kill -KILL -- "-$background_pid" 2>/dev/null
    done
    rm -rf -- "${T:?}"
}
trap cleanup_table EXIT

# The stand-in for ssh. The Nth connection does what line N of $ROOT/connections says; past the
# list, or with no list, it fails as ssh does when it cannot connect.
#   lines FILE  sends FILE's lines, then the connection ends
#   fifo        sends what the table writes to $ROOT/lines, until the table closes it
#   report      runs the real report, as sshd would, with the connection's input
#   silent      sends nothing and stays open
#   bad         sends a bad line every 0.1 s
#   endless     sends one line that never ends, 4 KiB every 0.1 s
# The report's exit status goes to $ROOT/report-status: the stand-in outlives a killed link.
readonly SSH_STAND_IN="$T/ssh"
cat >"$SSH_STAND_IN" <<'STUB' || cannot_run "writing $SSH_STAND_IN"
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$CHECKS_TEST_ROOT/ssh-calls"
connection_number=$(wc -l <"$CHECKS_TEST_ROOT/ssh-calls")
behaviour=$(sed -n "${connection_number}p" "$CHECKS_TEST_ROOT/connections" 2>/dev/null)
case $behaviour in
    lines\ *) cat -- "${behaviour#lines }" ;;
    fifo) cat -- "$CHECKS_TEST_ROOT/lines" ;;
    report)
        "$REPORT_UNDER_TEST" "$CHECKS_TEST_ROOT/slots" <&0 &
        printf '%s\n' "$!" >"$CHECKS_TEST_ROOT/report-pid"
        wait "$!"
        printf '%s\n' "$?" >"$CHECKS_TEST_ROOT/report-status" ;;
    endless) while printf '%04096d' 0; do sleep 0.1; done ;;
    silent) exec sleep 1000 ;;
    bad) while printf 'format=1\tcolour=red\n'; do sleep 0.1; done ;;
    *) printf 'ssh: connect to host: Connection refused\n' >&2; exit 255 ;;
esac
STUB
# The stand-in for sleep: records the wait, and stops the link once $ROOT/stop-after-waits waits
# have been recorded. With $ROOT/hold-waits it waits until it is stopped, as a real wait would.
readonly SLEEP_STAND_IN="$T/sleep"
cat >"$SLEEP_STAND_IN" <<'STUB' || cannot_run "writing $SLEEP_STAND_IN"
#!/usr/bin/env bash
printf '%s\n' "$1" >>"$CHECKS_TEST_ROOT/waits"
stop_after=$(cat "$CHECKS_TEST_ROOT/stop-after-waits" 2>/dev/null)
if [[ -n $stop_after ]] && (( $(wc -l <"$CHECKS_TEST_ROOT/waits") >= stop_after )); then
    kill -TERM "$PPID"
fi
[[ ! -e $CHECKS_TEST_ROOT/hold-waits ]] || exec sleep 1000
exit 0
STUB
chmod +x "$SSH_STAND_IN" "$SLEEP_STAND_IN" || cannot_run "chmod the stand-ins"
export REPORT_UNDER_TEST="$REPORT_COMMAND"

# newroot — a fresh CHECKS_TEST_ROOT, exported as ROOT, with the stand-ins in force, a /proc of
# plain files for the report (load 0.50, 16000 MiB available), an empty slot folder, and the
# machine's file path in MACHINE_FILE.
newroot() {
    ROOT="$(mktemp -d "$T/root.XXXXXX")" || cannot_run "mktemp for a test root"
    mkdir -p "$ROOT/proc" "$ROOT/slots" || cannot_run "making $ROOT"
    printf '0.50 0.40 0.30 1/100 1\n' >"$ROOT/proc/loadavg" || cannot_run "writing loadavg"
    printf 'MemTotal: 1 kB\nMemAvailable: %d kB\n' $(( 16000 * 1024 )) >"$ROOT/proc/meminfo" ||
        cannot_run "writing meminfo"
    export CHECKS_TEST_ROOT="$ROOT" CHECKS_TEST_SSH="$SSH_STAND_IN" CHECKS_TEST_SLEEP="$SLEEP_STAND_IN"
    export CHECKS_TEST_LINK_SILENCE_S=$ROOMY_SILENCE_LIMIT_S CHECKS_TEST_PROC_DIR="$ROOT/proc"
    export CHECKS_TEST_REPORT_PERIOD_S=$REPORT_PERIOD_S
    unset CHECKS_TEST_REPORT_LOOKS
    MACHINE_FILE="$ROOT/runtime/checks/machines/$MACHINE"
}

# connections BEHAVIOUR... — the stand-in's list of connections, one a line.
connections() { printf '%s\n' "$@" >"$ROOT/connections" || cannot_run "writing the connections"; }

# start_link [NAME] — starts the link in the background, in a process group of its own, and sets
# link_pid.
start_link() {
    set -m
    "$LINK_COMMAND" "${1:-$MACHINE}" </dev/null >"$ROOT/link_out" 2>&1 &
    link_pid=$!
    set +m
    disown "$link_pid"
    background_pids+=("$link_pid")
}

# wait_for WHAT COMMAND... — polls COMMAND until it succeeds; a table that waits in vain for WHAT
# could not run.
wait_for() {
    local awaited=$1 deadline_s=$(( EPOCHSECONDS + WAIT_FOR_TIMEOUT_S ))
    shift
    until "$@" >/dev/null 2>&1; do
        (( EPOCHSECONDS < deadline_s )) ||
            cannot_run "no $awaited within $WAIT_FOR_TIMEOUT_S s; the link said: $(cat "$ROOT/link_out" 2>/dev/null)"
        sleep "$WAIT_FOR_POLL_S"
    done
}

# field EXPRESSION — prints EXPRESSION of the machine's file, parsed as JSON and named `f`, or
# `not-json` when the file does not parse, or `no-file`. EXPRESSION is Python, and is only ever a
# literal written in this table: the file's contents are data, never evaluated.
field() {
    python3 -I -c '
import json, sys
try:
    f = json.load(open(sys.argv[1]))
except FileNotFoundError:
    print("no-file"); sys.exit()
except ValueError:
    print("not-json"); sys.exit()
print(json.dumps(eval(sys.argv[2])))' "$MACHINE_FILE" "$1"
}

# file_says EXPRESSION VALUE — succeeds when EXPRESSION of the machine's file is VALUE.
file_says() { [[ $(field "$1") == "$2" ]]; }
# link_is_gone — succeeds when the link has ended.
link_is_gone() { ! kill -0 "$link_pid" 2>/dev/null; }
# stop_link — stops the link and waits until it is gone.
stop_link() { kill -TERM "$link_pid" 2>/dev/null; wait_for "end of the link" link_is_gone; }
# waits_recorded COUNT — succeeds when the stand-in for sleep has recorded COUNT waits.
waits_recorded() { [[ -r $ROOT/waits ]] && (( $(wc -l <"$ROOT/waits") >= $1 )); }
# report_pid_is_known — succeeds when the stand-in has started a report.
report_pid_is_known() { [[ -s $ROOT/report-pid ]]; }

# run_report LOOKS — runs the report for LOOKS looks on the root's /proc and slot folder, with its
# input held open, and prints what it sent.
run_report() {
    local held_input_fifo="$ROOT/held-input"
    mkfifo "$held_input_fifo"
    CHECKS_TEST_REPORT_LOOKS=$1 "$REPORT_COMMAND" "$ROOT/slots" <>"$held_input_fifo"
}

# ==============================================================================
section "the report, on the machine"

newroot
check "it sends one line when it starts, then one every six looks when nothing changes" \
      "$(run_report 13 | wc -l)" 3

# The load changes as soon as the first line is out: the next look sends it, and the one after does not.
newroot
exec {held_input_fd}<> <(:)
coproc CHANGE_REPORT { CHECKS_TEST_REPORT_PERIOD_S=$CHANGE_PERIOD_S exec "$REPORT_COMMAND" "$ROOT/slots" <&"$held_input_fd"; }
background_pids+=("$CHANGE_REPORT_PID")
change_report_fd=${CHANGE_REPORT[0]}
report_lines=''
IFS= read -r -t "$WAIT_FOR_TIMEOUT_S" -u "$change_report_fd" first_line && report_lines=${first_line:9:10}
printf '0.75 0 0 1/1 1\n' >"$ROOT/proc/loadavg.new" && mv "$ROOT/proc/loadavg.new" "$ROOT/proc/loadavg"
IFS= read -r -t "$CHANGE_SEEN_WITHIN_S" -u "$change_report_fd" second_line && report_lines+=" ${second_line:9:10}"
IFS= read -r -t "$QUIET_AFTER_CHANGE_S" -u "$change_report_fd" _ && report_lines+=" again"
kill "$CHANGE_REPORT_PID" 2>/dev/null
exec {held_input_fd}<&-
check "it sends a line at the first look after a change, not at the next heartbeat, and not again for the same" \
      "$report_lines" "load1=0.50 load1=0.75"

newroot
check "it sends a line in the documented shape: format first, the machine's numbers, no job" \
      "$(CHECKS_TEST_REPORT_LOOKS=1 "$REPORT_COMMAND" "$ROOT/slots" </dev/null | tr '\t' ' ')" \
      "format=1 load1=0.50 cpus=$(getconf _NPROCESSORS_ONLN) mem_available_mib=16000 slots_total= load_limit= waiting=0 accepting= refuses_because="

newroot
"$REPORT_COMMAND" "$ROOT/slots" </dev/null >/dev/null & report_pid=$!
background_pids+=("$report_pid")
report_end=still-running
for _ in 1 2 3 4 5 6 7 8 9 10; do
    kill -0 "$report_pid" 2>/dev/null || { wait "$report_pid"; report_end="ended $?"; break; }
    sleep 0.1
done
check "it ends, status 0, at the end of its input: the end of the connection" "$report_end" "ended 0"

# Its input held open, so only a write that fails can end it: the reader is gone at once.
newroot
mkfifo "$ROOT/held-input"
"$REPORT_COMMAND" "$ROOT/slots" <>"$ROOT/held-input" 2>/dev/null | :
report_status=${PIPESTATUS[0]}
# 1 where the table was started with SIGPIPE ignored, which bash cannot undo.
[[ $report_status != 1 ]] || report_status=141
check "it ends when a line cannot be written: killed by SIGPIPE, status 141" "$report_status" 141

# --- suite-slot's folder, format 1 ---------------------------------------------
# Slots are held as suite-slot holds them: a real flock on slot<n>.lock, kept by the table. The
# report's /proc gets the kernel's own /proc/locks, copied after each change, so its lines are read
# as the kernel writes them. A live job is the table's own process; a killed one, pid 1.

own_start_time=$(cut -d' ' -f22 "/proc/$$/stat")
# A zombie that kept its start time: field 3 of its stat is Z, and its name holds a `)`.
readonly ZOMBIE_PID=99999 ZOMBIE_START_TIME=4242
held_slot_fds=()

# suite_slot_root — a fresh root whose /proc knows the table's process and the zombie.
suite_slot_root() {
    newroot
    mkdir -p "$ROOT/proc/$$" "$ROOT/proc/$ZOMBIE_PID" || cannot_run "making the report's /proc"
    cp "/proc/$$/stat" "$ROOT/proc/$$/stat" || cannot_run "copying the table's stat"
    printf '%s (a) b) Z %s %s 0 0\n' "$ZOMBIE_PID" "$(seq -s ' ' 1 18)" "$ZOMBIE_START_TIME" \
        >"$ROOT/proc/$ZOMBIE_PID/stat" || cannot_run "writing the zombie's stat"
    : >"$ROOT/proc/locks" || cannot_run "writing locks"
}

# copy_locks — gives the report's /proc the kernel's /proc/locks as it is now.
copy_locks() { cat /proc/locks >"$ROOT/proc/locks" || cannot_run "copying /proc/locks"; }

# hold_slot N — takes slot N's lock as suite-slot does, and keeps it until release_slots.
hold_slot() {
    local slot_fd
    exec {slot_fd}>"$ROOT/slots/slot$1.lock" || cannot_run "opening slot $1's lock"
    flock -n "$slot_fd" || cannot_run "taking slot $1's lock"
    held_slot_fds+=("$slot_fd")
    copy_locks
}

# release_slots — lets go of every slot the table holds.
release_slots() {
    local slot_fd
    for slot_fd in "${held_slot_fds[@]}"; do exec {slot_fd}>&-; done
    held_slot_fds=()
}

# write_job N PID START_TIME LABEL — slot N's job file, of project web, taken at 1700000000.
write_job() {
    printf 'format=1\npid=%s\nstart_time=%s\nlabel=%s\nproject=web\nstarted_at=1700000000\n' "$2" "$3" "$4" \
        >"$ROOT/slots/slot$1.job" || cannot_run "writing slot $1's job"
}

# jobs_sent — the job fields of one look at the root's slot folder, on one line.
jobs_sent() {
    CHECKS_TEST_REPORT_LOOKS=1 "$REPORT_COMMAND" "$ROOT/slots" </dev/null | grep -o 'job=[^	]*' | paste -sd ' '
}

suite_slot_root
hold_slot 1
write_job 1 "$$" "$own_start_time" 'npm test'
check "a held slot, found by its lock file's inode in /proc/locks, is sent with its job file's label and project" \
      "$(jobs_sent)" "job=npm test|web|1700000000|other|"

hold_slot 2
check "a held slot with no job file is a job with an empty label" \
      "$(jobs_sent)" "job=npm test|web|1700000000|other| job=|||other|"
release_slots

suite_slot_root
hold_slot 1
write_job 1 "$$" "$own_start_time" 'npm run lint'
hold_slot 2
write_job 2 "$$" "$own_start_time" 'npm run lint now'
hold_slot 3
write_job 3 "$$" "$own_start_time" 'npm run lint2'
hold_slot 4
write_job 4 "$$" "$own_start_time" 'psql mydb hunter'
check "a label of three words is sent; one of four, whose third has a digit, or not after npm run or the like, goes empty" \
      "$(jobs_sent)" \
      "job=npm run lint|web|1700000000|other| job=|web|1700000000|other| job=|web|1700000000|other| job=|web|1700000000|other|"
release_slots

# Beside slot 1, held: slot 2, free, whose job file's process lives, with a waiter's line and a
# POSIX lock on its inode; and slot 3, free, with a killed job's file left behind.
suite_slot_root
hold_slot 1
write_job 1 "$$" "$own_start_time" 'npm test'
: >"$ROOT/slots/slot2.lock"
write_job 2 "$$" "$own_start_time" 'cargo build'
free_slot_inode=$(stat -c %i "$ROOT/slots/slot2.lock")
printf '9: -> FLOCK  ADVISORY  WRITE 1 00:00:%s 0 EOF\n9: POSIX  ADVISORY  WRITE 1 00:00:%s 0 EOF\n' \
    "$free_slot_inode" "$free_slot_inode" >>"$ROOT/proc/locks"
: >"$ROOT/slots/slot3.lock"
write_job 3 1 1 'make test'
check "a slot not held is passed over, by its own inode: a live job file with only a waiter's or a POSIX lock, and a killed job's file" \
      "$(jobs_sent)" "job=npm test|web|1700000000|other|"
release_slots

newroot
rmdir "$ROOT/slots" || cannot_run "removing the slot folder"
check "with no slot folder, nobody is said to wait and no job is sent" \
      "$(CHECKS_TEST_REPORT_LOOKS=1 "$REPORT_COMMAND" "$ROOT/slots" </dev/null | grep -o 'waiting=[^	]*\|job=' | paste -sd ' ')" \
      "waiting="

suite_slot_root
hold_slot 1
write_job 1 1 1 'npm test'
hold_slot 2
write_job 2 "$ZOMBIE_PID" "$ZOMBIE_START_TIME" 'cargo build'
check "a held slot whose job file is a killed job's or a zombie's is a job it cannot name" \
      "$(jobs_sent)" "job=|||other| job=|||other|"
release_slots

suite_slot_root
hold_slot 1
write_job 1 "$$" "$own_start_time" "curl -u me:$MADE_UP_TOKEN"
report_line=$(CHECKS_TEST_REPORT_LOOKS=1 "$REPORT_COMMAND" "$ROOT/slots" </dev/null)
check "a job whose label is not plain words goes with an empty label" \
      "$(grep -o 'job=[^	]*' <<<"$report_line")" "job=|web|1700000000|other|"
check "the token in that label is nowhere in the line" "$(grep -c -F "$MADE_UP_TOKEN" <<<"$report_line")" 0
release_slots

suite_slot_root
mkdir -p "$ROOT/slots/waiting"
: >"$ROOT/slots/waiting/$$-$own_start_time"
: >"$ROOT/slots/waiting/1-1"
: >"$ROOT/slots/waiting/$ZOMBIE_PID-$ZOMBIE_START_TIME"
check "it counts the calls that wait, passing over a killed one and a zombie" \
      "$(CHECKS_TEST_REPORT_LOOKS=1 "$REPORT_COMMAND" "$ROOT/slots" </dev/null | grep -o 'waiting=[^	]*')" "waiting=1"

suite_slot_root
hold_slot 1
write_job 1 "$$" "$own_start_time" 'npm test'
rm -f "$ROOT/proc/locks"
: >"$ROOT/slots/slot2.lock"
write_job 2 1 1 'cargo build'
check "with /proc/locks unreadable, a slot counts as held while its job file's process lives" \
      "$(jobs_sent)" "job=npm test|web|1700000000|other|"
release_slots

# A lock file replaced between two looks, as by a folder made again: the second look reads the new
# file's inode, not the one it kept.
suite_slot_root
: >"$ROOT/slots/slot1.lock"
write_job 1 "$$" "$own_start_time" 'npm test'
exec {held_input_fd}<> <(:)
coproc REPLACED_REPORT { CHECKS_TEST_REPORT_PERIOD_S=$CHANGE_PERIOD_S exec "$REPORT_COMMAND" "$ROOT/slots" <&"$held_input_fd"; }
background_pids+=("$REPLACED_REPORT_PID")
replaced_report_fd=${REPLACED_REPORT[0]}
replaced_jobs=''
IFS= read -r -t "$WAIT_FOR_TIMEOUT_S" -u "$replaced_report_fd" first_line &&
    replaced_jobs="$(grep -c 'job=' <<<"$first_line")"
rm -f "$ROOT/slots/slot1.lock"
hold_slot 1
IFS= read -r -t "$CHANGE_SEEN_WITHIN_S" -u "$replaced_report_fd" second_line &&
    replaced_jobs+=" $(grep -o 'job=[^	]*' <<<"$second_line")"
kill "$REPLACED_REPORT_PID" 2>/dev/null
exec {held_input_fd}<&-
release_slots
check "a lock file replaced between looks is read by its new inode" \
      "$replaced_jobs" "0 job=npm test|web|1700000000|other|"

# XDG_CACHE_HOME, as suite-slot reads it, moves the folder.
suite_slot_root
mkdir -p "$ROOT/cache" || cannot_run "making the cache folder"
mv "$ROOT/slots" "$ROOT/cache/suite-slot" || cannot_run "moving the slot folder"
exec {default_slot_fd}>"$ROOT/cache/suite-slot/slot1.lock" || cannot_run "opening the lock"
flock -n "$default_slot_fd" || cannot_run "taking the lock"
copy_locks
printf 'format=1\npid=%s\nstart_time=%s\nlabel=npm test\nproject=web\nstarted_at=1700000000\n' "$$" "$own_start_time" \
    >"$ROOT/cache/suite-slot/slot1.job"
check "named no folder, it reads suite-slot's own: \$XDG_CACHE_HOME/suite-slot" \
      "$(XDG_CACHE_HOME="$ROOT/cache" CHECKS_TEST_REPORT_LOOKS=1 "$REPORT_COMMAND" </dev/null | grep -o 'job=[^	]*')" \
      "job=npm test|web|1700000000|other|"
exec {default_slot_fd}>&-

# admission_with ARGUMENT... — prints the limits, how many wait, accepting and refuses_because as the
# report sends them, given ARGUMENT..., with one slot held, load 0.50 and nobody waiting.
suite_slot_root
hold_slot 1
write_job 1 "$$" "$own_start_time" 'npm test'
admission_with() {
    CHECKS_TEST_REPORT_LOOKS=1 "$REPORT_COMMAND" "$@" "$ROOT/slots" </dev/null |
        grep -o 'slots_total=.*	refuses_because=[^	]*' | tr '\t' ' '
}
check "by suite-slot's limits, given as arguments, it would take a job" \
      "$(admission_with --slots 2 --load-limit 14)" \
      "slots_total=2 load_limit=14 waiting=0 accepting=yes refuses_because="
check "every slot taken: it refuses, because of slots" \
      "$(admission_with --slots 1 --load-limit 14)" \
      "slots_total=1 load_limit=14 waiting=0 accepting=no refuses_because=slots"
check "the load above its limit: it refuses, because of load; at its limit it takes, as suite-slot does" \
      "$(admission_with --slots 2 --load-limit 0.49) | $(admission_with --slots 2 --load-limit 0.5)" \
      "slots_total=2 load_limit=0.49 waiting=0 accepting=no refuses_because=load | slots_total=2 load_limit=0.5 waiting=0 accepting=yes refuses_because="
hold_slot 3
check "a slot held above the limit is a job but leaves suite-slot's own slots free" \
      "$(admission_with --slots 2 --load-limit 14)" \
      "slots_total=2 load_limit=14 waiting=0 accepting=yes refuses_because="
check "with one limit given it does not guess" \
      "$(admission_with --slots 2)" "slots_total=2 load_limit= waiting=0 accepting= refuses_because="
bad_argument_status=$("$REPORT_COMMAND" --slots two </dev/null >/dev/null 2>&1; echo "$?")
check "an argument it does not take: could not run, status 2" "$bad_argument_status" 2

# The guide's line for authorized_keys, its forced command split as a shell splits it: the limits
# reach the report.
guide_forced_command=$(grep -o 'command="[^"]*checks-report[^"]*"' "$GUIDE_PATH" | head -n 1)
guide_forced_command=${guide_forced_command#command=\"}
guide_forced_command=${guide_forced_command%\"}
read -r -a guide_report_arguments <<<"$guide_forced_command"
check "the guide's authorized_keys line gives the report suite-slot's limits, so it says whether it would take a job" \
      "$(admission_with "${guide_report_arguments[@]:1}")" \
      "slots_total=2 load_limit=14 waiting=0 accepting=yes refuses_because="
release_slots

# ==============================================================================
section "the link, on the laptop"

newroot
mkfifo "$ROOT/lines"
connections fifo
start_link
exec {lines_fd}>"$ROOT/lines"
whole_after_each_line=''
previous_inode=''
for load in 1.25 2.25 3.25; do
    printf '%s\n' "${GOOD_LINE/load1=0.50/load1=$load}" >&"$lines_fd"
    wait_for "load $load in the file" file_says 'f["load1"]' "$load"
    inode=$(stat -c %i "$MACHINE_FILE")
    [[ $inode != "$previous_inode" ]] || whole_after_each_line+=" written in place at $load"
    previous_inode=$inode
    whole_after_each_line+=$(field '"" if f["reachable"] and abs(f["state_at"] - f["checked_at"]) <= 1 else " stale"' | tr -d '"')
done
check "after each line the file is whole and new, renamed into place, and says the machine answers" \
      "$whole_after_each_line" ""
check "no half-written file is left beside it" "$(ls -A "$ROOT/runtime/checks/machines")" "$MACHINE"

printf '%s\n' "$GOOD_LINE_WITH_JOB" >&"$lines_fd"
wait_for "the job in the file" file_says 'len(f["jobs"])' 1
check "a job is an object with its five fields" "$(field 'f["jobs"][0]')" \
      '{"label": "npm test", "project": "web", "started_at": 1700000000, "source": "checks", "remote_run": "r-1"}'
check "accepting is true or false, and an empty value is null" \
      "$(field '[f["accepting"], f["refuses_because"]]')" '[true, null]'

bad_lines=(
    "${GOOD_LINE/format=1/format=2}"
    "${GOOD_LINE/	cpus=16/}	colour=red"
    "${GOOD_LINE/cpus=16/cpus=16x}"
    "${GOOD_LINE/load1=0.50/load1=99999}"
    "${GOOD_LINE/load1=0.50/load1=01}"
    "${GOOD_LINE/slots_total=2/slots_total=007}"
    "${GOOD_LINE}	job=npm test|web|0017|checks|"
    "${GOOD_LINE}	=x"
    "${GOOD_LINE}	job=deploy $MADE_UP_TOKEN|web|1|checks|"
    "${GOOD_LINE}	load1=0.60"
    "${GOOD_LINE}	job=npm \"test|web|1|checks|"
    "${GOOD_LINE}	job=npm test|web|1|checks"
    "${GOOD_LINE}	job=npm test|web|1|nobody|"
    "${GOOD_LINE}	job=curl -u me:$MADE_UP_TOKEN|web|1|checks|"
    "${GOOD_LINE}	job=npm run lint now|web|1|checks|"
    "${GOOD_LINE}	job=npm run $MADE_UP_TOKEN|web|1|checks|"
    "${GOOD_LINE}	job=psql mydb hunter|web|1|checks|"
    "${GOOD_LINE}	job=npm run abcdefghijklmnopqrstu|web|1|checks|"
    "no format at all"
)
# The check alone, on each: none may be taken, and what was kept stays as it was.
(
    # shellcheck source=SCRIPTDIR/../lib/link-line.sh
    source "$REPOSITORY_DIR/lib/link-line.sh"
    take_line "$GOOD_LINE_WITH_JOB" || printf 'the good line was refused; '
    kept_before="${machine_values[*]}|$machine_jobs_json|$machine_state_at"
    for bad_line in "${bad_lines[@]}"; do
        ! take_line "$bad_line" || printf 'taken: %s; ' "$bad_line"
    done
    [[ "${machine_values[*]}|$machine_jobs_json|$machine_state_at" == "$kept_before" ]] ||
        printf 'what was kept changed'
) >"$ROOT/bad_lines_taken"
check "each of ${#bad_lines[@]} bad lines fails the check, and leaves what was kept as it was" \
      "$(cat "$ROOT/bad_lines_taken")" ""

# The longest line the report can send: every field and LINK_MAX_JOBS jobs at their longest. A label of
# two words is longer than any of three, whose first two can only be `pnpm run-script` and the like.
(
    # shellcheck source=SCRIPTDIR/../lib/link-line.sh
    source "$REPOSITORY_DIR/lib/link-line.sh"
    printf -v longest_program '%032d' 0
    printf -v longest_subcommand '%32s' ''
    printf -v longest_script '%20s' ''
    printf -v longest_name '%064d' 0
    longest_label="$longest_program ${longest_subcommand// /a}"
    longest_three_word_label="pnpm run-script ${longest_script// /b}"
    (( ${#longest_three_word_label} < ${#longest_label} )) || printf 'a three-word label is longer '
    longest_job="job=$longest_label|$longest_name|999999999999|checks|$longest_name"
    longest_line=$'format=1\tload1=9999.99\tcpus=9999\tmem_available_mib=99999999\tslots_total=999'
    longest_line+=$'\tload_limit=9999.99\twaiting=9999\taccepting=yes\trefuses_because=memory'
    for (( job_index = 0; job_index < LINK_MAX_JOBS; job_index++ )); do
        longest_line+=$'\t'"$longest_job"
    done
    take_line "$longest_line" && printf 'taken '
    (( ${#longest_line} <= LINK_LINE_MAX_BYTES )) && printf 'fits'
) >"$ROOT/longest_line_taken"
check "the longest line the report can send fits the limit and is taken" \
      "$(cat "$ROOT/longest_line_taken")" "taken fits"
(
    # shellcheck source=SCRIPTDIR/../lib/link-line.sh
    source "$REPOSITORY_DIR/lib/link-line.sh"
    take_line "${GOOD_LINE}	job=npm run lint|web|1|checks|" && printf '%s' "$machine_jobs_json"
) >"$ROOT/three_word_label"
check "a job whose label is three words is taken as it is" \
      "$(cat "$ROOT/three_word_label")" \
      '[{"label":"npm run lint","project":"web","started_at":1,"source":"checks","remote_run":null}]'

# The report and the link name the script-starting subcommands in patterns of their own, since the
# report runs where lib/words.sh is not: each of the gate's must pass both, with a script name at its
# longest, 20 letters.
(
    # shellcheck source=SCRIPTDIR/../lib/words.sh
    source "$REPOSITORY_DIR/lib/words.sh"
    # shellcheck source=SCRIPTDIR/../lib/link-line.sh
    source "$REPOSITORY_DIR/lib/link-line.sh"
    eval "$(grep '^readonly LABEL_PATTERN=' "$REPORT_COMMAND")"
    IFS='|' read -r -a script_runner_subcommands <<<"${SCRIPT_RUNNER_SUBCOMMANDS#|}"
    for script_runner_subcommand in "${script_runner_subcommands[@]}"; do
        script_label="$script_runner_subcommand abcdefghijklmnopqrst"
        [[ $script_label =~ $LABEL_PATTERN ]] || printf 'the report drops [%s] ' "$script_label"
        take_line "${GOOD_LINE}	job=$script_label|web|1|checks|" || printf 'the link drops [%s] ' "$script_label"
    done
    printf 'checked %d' "${#script_runner_subcommands[@]}"
) >"$ROOT/script_runner_labels"
check "the report and the link take the script of each subcommand the gate names one for" \
      "$(cat "$ROOT/script_runner_labels")" "checked 7"

for bad_line in "${bad_lines[@]}"; do printf '%s\n' "$bad_line" >&"$lines_fd"; done
printf '%s\n' "${GOOD_LINE/load1=0.50/load1=7.00}" >&"$lines_fd"
wait_for "the good line after the bad ones" file_says 'f["load1"]' 7.0
check "the token of a dropped line is nowhere in the file" "$(grep -c -F "$MADE_UP_TOKEN" "$MACHINE_FILE")" 0

# Its last part is a line of its own, a bad one: were only the first part dropped, the rest would be
# dropped too, and counted, and the count below would be one higher.
head -c "$OVER_LONG_PREFIX_BYTES" /dev/zero | tr '\0' 'x' >&"$lines_fd"
printf 'format=1\tcolour=red\n%s\n' "${GOOD_LINE/load1=0.50/load1=8.00}" >&"$lines_fd"
wait_for "the good line after the over-long one" file_says 'f["load1"]' 8.0
check "an over-long line is dropped, and the next line is read whole" \
      "$(field 'f["load1"], f["reachable"]')" '[8.0, true]'

state_before_end=$(field 'f["state_at"], f["load1"]')
: >"$ROOT/hold-waits"
exec {lines_fd}>&-
wait_for "reachable false" file_says 'f["reachable"]' false
check "the end of the connection sets reachable to false, and keeps the last values with their time" \
      "$(field 'f["state_at"], f["load1"]')" "$state_before_end"
check "the first dropped line is said with what failed, and all are counted, the over-long one as one" \
      "$(grep -c -F -e "dropped a line from $MACHINE: it failed the check: its first field is not format=1" \
            -e "dropped $(( ${#bad_lines[@]} + 1 )) line(s) from $MACHINE in this connection" "$ROOT/link_out")" 2
stop_link
check "stopped, the link removes the file: with no link, no file" "$(field 'f')" no-file

newroot
: >"$ROOT/hold-waits"
start_link
wait_for "the first wait" waits_recorded 1
check "a machine that never answered: the file says so, with no values" \
      "$(field '[f["reachable"], f["state_at"], f["load1"], f["jobs"]]')" '[false, null, null, []]'
stop_link

newroot
printf '8\n' >"$ROOT/stop-after-waits"
start_link
wait_for "eight waits" waits_recorded 8
wait_for "end of the link" link_is_gone
check "a machine away: the waits between tries double, from 15 s up to 10 minutes" \
      "$(paste -sd' ' "$ROOT/waits")" "$EXPECTED_RETRY_WAITS"
check "each try is one ssh, by the machine's name, with its own key and no prompt" \
      "$(tail -n 1 "$ROOT/ssh-calls")" \
      "-T -o BatchMode=yes -o IdentitiesOnly=yes -i $HOME/.ssh/checks-link -o ConnectTimeout=20 -o ServerAliveInterval=60 -o ServerAliveCountMax=3 -- $MACHINE"

newroot
printf '%s\n' "$GOOD_LINE" >"$ROOT/one-line"
connections fail fail "lines $ROOT/one-line" fail
printf '4\n' >"$ROOT/stop-after-waits"
start_link
wait_for "four waits" waits_recorded 4
wait_for "end of the link" link_is_gone
check "a connection that gave a good line starts the waits again from 15 s" \
      "$(paste -sd' ' "$ROOT/waits")" "15 30 15 30"

newroot
export CHECKS_TEST_LINK_SILENCE_S=$SILENCE_LIMIT_S
connections silent
printf '1\n' >"$ROOT/stop-after-waits"
start_link
wait_for "the wait after the silent connection" waits_recorded 1
wait_for "end of the link" link_is_gone
check "a connection silent for the limit is closed as hung" \
      "$(grep -c "no good line from $MACHINE in ${SILENCE_LIMIT_S} s" "$ROOT/link_out")" 1

newroot
export CHECKS_TEST_LINK_SILENCE_S=$SILENCE_LIMIT_S
connections bad
: >"$ROOT/hold-waits"
start_link
wait_for "the wait after the connection of bad lines" waits_recorded 1
check "a connection that sends only bad lines is closed after the limit too, and the file says so" \
      "$(grep -c "no good line from $MACHINE in ${SILENCE_LIMIT_S} s" "$ROOT/link_out")|$(field 'f["reachable"]')" \
      "1|false"
check "what failed is said once, at the first line" \
      "$(grep -c -F "dropped a line from $MACHINE: it failed the check: the key colour, unknown or twice" "$ROOT/link_out")" 1
stop_link

newroot
export CHECKS_TEST_LINK_SILENCE_S=$SILENCE_LIMIT_S
connections endless
: >"$ROOT/hold-waits"
start_link
wait_for "the wait after the endless line" waits_recorded 1
check "a line that never ends is dropped, and the connection closed after the limit" \
      "$(grep -c -e "dropped a line from $MACHINE: longer than 8192 bytes" \
            -e "no good line from $MACHINE in ${SILENCE_LIMIT_S} s" "$ROOT/link_out")|$(field 'f["reachable"]')" \
      "2|false"
stop_link

# From end to end, with the real report on the other side of the stand-in. It speaks once and then
# waits on its input for longer than the row, so only the end of that input can end it in time.
newroot
export CHECKS_TEST_REPORT_PERIOD_S=$NEVER_AGAIN_PERIOD_S CHECKS_TEST_LINK_SILENCE_S=$NEVER_SILENT_LIMIT_S
connections report
start_link
wait_for "a report" report_pid_is_known
report_pid=$(cat "$ROOT/report-pid")
wait_for "the report's line in the file" file_says 'f["mem_available_mib"]' 16000
check "the report's line reaches the file" "$(field 'f["load1"], f["reachable"], f["jobs"]')" '[0.5, true, []]'
report_before_kill=gone
kill -0 "$report_pid" 2>/dev/null && report_before_kill=alive
kill -KILL "$link_pid"
report_left=alive
for _ in $(seq 1 $(( REPORT_GONE_WITHIN_S * 10 ))); do
    kill -0 "$report_pid" 2>/dev/null || { report_left=gone; break; }
    sleep 0.1
done
wait_for "the report's status" test -s "$ROOT/report-status"
check "the report ends with its connection, at the end of its input: gone within ${REPORT_GONE_WITHIN_S} s of the link killed" \
      "$report_before_kill|$report_left|status $(cat "$ROOT/report-status")" "alive|gone|status 0"

newroot
check "a name that is not an ssh name is refused, status 64" \
      "$("$LINK_COMMAND" -oProxyCommand=x 2>/dev/null; printf '%s' "$?")|$("$LINK_COMMAND" ../x 2>/dev/null; printf '%s' "$?")" \
      "64|64"

# --- the row total ------------------------------------------------------------
# The total catches a row that VANISHED: every row that still ran would pass in silence and the
# suite would print a green total.
EXPECTED_ROWS=49

check "docs/guide.md says $EXPECTED_ROWS rows" \
      "$(grep -c -F "**\`scripts/test-checks-link.sh\`** ($EXPECTED_ROWS rows" "$GUIDE_PATH")" 1

if (( PASS + FAIL != EXPECTED_ROWS )); then
    printf '\033[1;31m✗\033[0m row total: expected %d, ran %d — a check did not run\n' \
        "$EXPECTED_ROWS" "$((PASS + FAIL))"
    FAIL=$((FAIL + 1))
fi

printf '\n=== %d passed, %d failed ===\n' "$PASS" "$FAIL"
(( FAIL == 0 )) || exit 1
