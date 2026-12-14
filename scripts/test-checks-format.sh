#!/usr/bin/env bash
#
# scripts/test-checks-format.sh
# =============================
#
# State table for what other programs read of bin/checks: the files of
# docs/guide.md, "Reading the gate's state", and the labels in them. A program
# that shows the queue has only these, so a row fails when a documented key goes
# from a file the gate writes, or from the guide.
#
# HERMETIC, as scripts/test-checks.sh is: every row runs under a fresh
# CHECKS_TEST_ROOT (newroot), with a stand-in for systemd-run that runs the
# in-scope stage with no scope, and CHECKS_ADMITTED unset. The tickets, records
# and journal lines read here are written by the real command.
#
# "Could not run" is exit 2, never a pass. The suite asserts its own row total.
#
# Requires: bash >= 5.1, awk, cat, cut, env, flock, grep, mktemp, mv, paste, python3, sed, sort, stat,
# tail, tr, timeout, git 2.31 or later, and a locale whose [a-z] takes in ö, such as en_US.UTF-8. No sudo,
# no network.
#
# Usage: systemd-run --user --scope --quiet -p CPUWeight=20 bash scripts/test-checks-format.sh

set -uo pipefail

REPOSITORY_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
CHECKS_COMMAND="$REPOSITORY_DIR/bin/checks"
LINK_COMMAND="$REPOSITORY_DIR/bin/checks-link"
CHECKS_LIB_DIR="$REPOSITORY_DIR/lib"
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
for tool in awk cat cut env flock git grep mktemp mv paste python3 sed sort stat tail timeout tr; do
    command -v "$tool" >/dev/null || cannot_run "$tool is required"
done
[[ -r $GUIDE_PATH ]] || cannot_run "$GUIDE_PATH cannot be read"

# unset_seams — unsets every CHECKS_TEST_* seam, so none the caller exported
# steers a row that did not set it.
unset_seams() {
    local seam_name
    while IFS= read -r seam_name; do
        unset "$seam_name"
    done < <(compgen -v CHECKS_TEST_)
}
unset_seams
unset CHECKS_ADMITTED

T="$(mktemp -d)" || cannot_run "mktemp"
# The calls a row started, each the leader of its own group.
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

# shellcheck source=SCRIPTDIR/../lib/config.sh
source "$CHECKS_LIB_DIR/config.sh"
# shellcheck source=SCRIPTDIR/../lib/journal.sh
source "$CHECKS_LIB_DIR/journal.sh"
# shellcheck source=SCRIPTDIR/../lib/words.sh
source "$CHECKS_LIB_DIR/words.sh"
# shellcheck source=SCRIPTDIR/../lib/queue.sh
source "$CHECKS_LIB_DIR/queue.sh"

# --- the contract, written down here -------------------------------------------
# Version 1, as the guide lists it and never read from the code: a key that goes
# from the code or from the guide fails a row. A key may be added to both; it is
# then added here.
readonly EXPECTED_FORMAT=1
readonly -a DOCUMENTED_TICKET_KEYS=(format pid start_time kind label need_mib reason waits_on since
                                    head_waits_since)
readonly -a DOCUMENTED_WAITS_ON=(window turn run memory unknown)
readonly -a DOCUMENTED_RECORD_KEYS=(format kind label need_mib outer_pid started_at child_pid child_start
                                    scope_dir in_place)
readonly -a DOCUMENTED_JOURNAL_COLUMNS=(time event kind label checkout pid need_mib waited_s reason exit
                                        contained run_s peak_mib leftovers detail repository)
readonly -a DOCUMENTED_EVENTS=(started ended gave-up interrupted nested stale-admission run-limit
                               starved oom-kill)
readonly -a DOCUMENTED_MACHINE_KEYS=(format machine checked_at reachable state_at accepting refuses_because
                                     load1 load_limit cpus mem_available_mib slots_total waiting jobs)
readonly -a DOCUMENTED_MACHINE_JOB_KEYS=(label project started_at source remote_run)
readonly -a DOCUMENTED_REMOTE_RUN_KEYS=(format kind label need_mib checkout machine remote_run outer_pid
                                        outer_start phase phase_since claimed_at started_at last_contact_at)

# --- the harness ----------------------------------------------------------------
readonly KIB_PER_MIB=1024
readonly PLENTY_AVAILABLE_MIB=16384   # above the floor plus the largest need
readonly LITTLE_AVAILABLE_MIB=1000    # below the floor
readonly ROW_POLL_S=0.1
readonly WAIT_FOR_POLL_S=0.05
readonly WAIT_FOR_TIMEOUT_S=20
readonly EARLY_ARRIVAL_US=1
readonly LONG_AGO_EPOCH=1
readonly LONG_STRING_WORDS=100000
# Read whole, such a string takes many times this; the part read takes some 30 ms.
readonly LONG_STRING_LIMIT_MS=3000
# Made up: one in the shape of a token, and one of letters alone, as a password
# can be.
readonly MADE_UP_TOKEN=madeup5token7
readonly MADE_UP_PASSWORD=swordfish
# A subcommand has at most 20 letters; this has 21.
readonly SUBCOMMAND_TOO_LONG=abcdefghijklmnopqrstu
# A letter outside ASCII, and a script named with one.
readonly NON_ASCII_LETTER=ö
readonly NON_ASCII_SCRIPT_NAME=café.sh
# A command whose second word, SUBCOMMAND_TOO_LONG, is read up to where a
# bash -c string stops being read.
readonly CUT_WORD_COMMAND="lo $SUBCOMMAND_TOO_LONG"

NO_SCOPE_STUB="$T/systemd-run"
# The options end at `--`; what follows is the in-scope stage, run as it is.
cat >"$NO_SCOPE_STUB" <<'STUB' || cannot_run "writing $NO_SCOPE_STUB"
#!/usr/bin/env bash
while [[ $1 != -- ]]; do
    [[ $1 != --description=* ]] || printf '%s\n' "$1" >>"$CHECKS_TEST_ROOT/descriptions"
    shift
done
shift
exec "$@"
STUB
chmod +x "$NO_SCOPE_STUB" || cannot_run "chmod $NO_SCOPE_STUB"

# set_available_mib N — rewrites the root's meminfo so MemAvailable reads N MiB.
set_available_mib() {
    printf 'MemAvailable:   %d kB\n' "$(( $1 * KIB_PER_MIB ))" >"$ROOT/meminfo" ||
        cannot_run "writing $ROOT/meminfo"
}

# newroot — a fresh CHECKS_TEST_ROOT, exported as ROOT and CHECKS_TEST_ROOT,
# with an empty runtime/, state/ and windows.d/, an idle checks.slice, plenty of
# memory, and the stand-in for systemd-run. Loads the settings in this shell
# too, so QUEUE_DIR and RUNS_DIR are the root's.
newroot() {
    unset_seams
    ROOT_MADE_AT=$EPOCHSECONDS
    ROOT="$(mktemp -d "$T/root.XXXXXX")" || cannot_run "mktemp for a test root"
    mkdir -p "$ROOT/state" "$ROOT/windows.d" "$ROOT/cgroup/checks.slice" || cannot_run "making $ROOT"
    mkdir -m 0700 "$ROOT/runtime" || cannot_run "making $ROOT/runtime"
    printf 'populated 0\n' >"$ROOT/cgroup/checks.slice/cgroup.events" || cannot_run "writing the slice"
    printf '0::/test.scope\n' >"$ROOT/self_cgroup" || cannot_run "writing $ROOT/self_cgroup"
    export CHECKS_TEST_ROOT="$ROOT" CHECKS_TEST_USER_CGROUP_DIR="$ROOT/cgroup"
    export CHECKS_TEST_MEMINFO="$ROOT/meminfo" CHECKS_TEST_SELF_CGROUP="$ROOT/self_cgroup"
    export CHECKS_TEST_SYSTEMD_RUN="$NO_SCOPE_STUB" CHECKS_TEST_SYSTEMCTL=true
    export CHECKS_TEST_POLL_S=$ROW_POLL_S
    set_available_mib "$PLENTY_AVAILABLE_MIB"
    checks_load_settings || cannot_run "loading the settings under $ROOT"
    ensure_runtime_dir || cannot_run "making the runtime directory under $ROOT"
}

# start_call ARGS... — starts `checks ARGS...` in the background, in a process
# group of its own, and sets call_pid.
start_call() {
    set -m
    "$CHECKS_COMMAND" "$@" </dev/null >"$ROOT/call_out" 2>&1 &
    call_pid=$!
    set +m
    disown "$call_pid"
    background_pids+=("$call_pid")
}

# wait_for WHAT COMMAND... — polls COMMAND until it succeeds; a table that waits
# in vain for WHAT could not run.
wait_for() {
    local awaited=$1 deadline_s=$(( EPOCHSECONDS + WAIT_FOR_TIMEOUT_S ))
    shift
    until "$@" >/dev/null 2>&1; do
        (( EPOCHSECONDS < deadline_s )) ||
            cannot_run "no $awaited within $WAIT_FOR_TIMEOUT_S s; the call said: $(cat "$ROOT/call_out")"
        sleep "$WAIT_FOR_POLL_S"
    done
}

# find_call_file DIRECTORY NAME_PATTERN — sets call_file to the first file of
# DIRECTORY whose name matches NAME_PATTERN; returns 1 when there is none.
find_call_file() {
    local candidate_path
    for candidate_path in "$1"/*; do
        [[ ${candidate_path##*/} =~ $2 && -r $candidate_path ]] || continue
        call_file=$candidate_path
        return 0
    done
    return 1
}

# waits_with_reason REASON_START — succeeds when the ticket of call_pid, which
# it sets call_file to, gives a reason that starts with REASON_START.
waits_with_reason() {
    find_call_file "$QUEUE_DIR" "^[0-9]+-$call_pid\$" || return 1
    [[ $(ticket_field "$call_file" reason) == "$1"* ]]
}

# run_is_recorded — succeeds when the run of call_pid has a record that names
# its child, and sets call_file to it.
run_is_recorded() {
    find_call_file "$RUNS_DIR" "^$call_pid-[0-9]+\$" && [[ -n $(ticket_field "$call_file" child_pid) ]]
}

# run_is_in_place — succeeds when that record says the run is in place.
run_is_in_place() { run_is_recorded && [[ -n $(ticket_field "$call_file" in_place) ]]; }

# call_is_gone — succeeds when the call call_pid has ended.
call_is_gone() { ! kill -0 "$call_pid" 2>/dev/null; }

# end_call — stops the call call_pid and waits until it is gone.
end_call() {
    kill -TERM "$call_pid"
    wait_for "end of the stopped call" call_is_gone
}

# field_values FILE KEY... — prints the value of each KEY in FILE, each followed
# by a bar.
field_values() {
    local key_file=$1 key
    shift
    for key in "$@"; do
        printf '%s|' "$(ticket_field "$key_file" "$key")"
    done
}

# time_is_recent FILE KEY — prints `recent` when the value of KEY in FILE is a
# time in whole seconds since the current root was made, else the value.
time_is_recent() {
    local recorded_time
    recorded_time=$(ticket_field "$1" "$2")
    if [[ $recorded_time =~ ^[0-9]+$ ]] && (( recorded_time >= ROOT_MADE_AT && recorded_time <= EPOCHSECONDS )); then
        recorded_time=recent
    fi
    printf '%s' "$recorded_time"
}

# missing_keys FILE KEY... — prints each KEY with no line of its own in FILE.
missing_keys() {
    local key_file=$1 key
    shift
    for key in "$@"; do
        grep -q "^$key=" "$key_file" || printf '%s ' "$key"
    done
}

# guide_names HEADING COLUMN_NAME — prints, on one line, the first column of the
# guide's table whose first column is headed COLUMN_NAME, under HEADING.
guide_names() {
    awk -F'|' -v heading="$1" -v column_name="$2" '
        /^#/ { in_section = ($0 == heading); table_row = 0; next }
        !in_section { next }
        !/^\|/ { table_row = 0; next }
        { name = $2; gsub(/[ `]/, "", name); table_row++ }
        table_row == 1 { is_wanted = (name == column_name); next }
        is_wanted && name !~ /^-+$/ { print name }' "$GUIDE_PATH" | paste -sd' ' -
}

# ==============================================================================
section "a waiting call"

newroot
printf 'hold %s\n' "$ROOT/HOLD" >"$ROOT/windows.d/lane" || cannot_run "writing a registry entry"
printf 'measuring\n' >"$ROOT/HOLD" || cannot_run "writing a hold"
start_call --needs-mib 100 -- timeout 60 make test
wait_for "ticket behind the hold" waits_with_reason "hold "
check "a waiting call's ticket has every documented key" \
      "$(missing_keys "$call_file" "${DOCUMENTED_TICKET_KEYS[@]}")" ""
check "its values: the format, the process, the kind, the label, the need and since when" \
      "$(field_values "$call_file" format pid start_time kind label need_mib)$(time_is_recent "$call_file" since)" \
      "$EXPECTED_FORMAT|$call_pid|$(pid_start_time "$call_pid")|heavy|make test|100|recent"
check "a hold: it waits on window" "$(ticket_field "$call_file" waits_on)" window
check "a call that has not waited at the head on a run or on memory says no time for it" \
      "$(ticket_field "$call_file" head_waits_since)" ""
# The reason's age is set back first: a ticket written again would have a new one.
aged_ticket=$(sed "s/^since=.*/since=$LONG_AGO_EPOCH/" "$call_file")
# Renamed into place, as the gate's own writes are: the call reads it meanwhile.
{ printf '%s\n' "$aged_ticket" >"$ROOT/aged" && mv -f -- "$ROOT/aged" "$call_file"; } ||
    cannot_run "ageing the ticket's reason"
ticket_time=$(stat -c %.9Y "$call_file")
ticket_was_touched() { [[ $(stat -c %.9Y "$call_file") != "$ticket_time" ]]; }
wait_for "heartbeat" ticket_was_touched
check "the heartbeat changes the ticket's time and nothing else" "$(cat "$call_file")" "$aged_ticket"
printf 'neither a hold nor a window\n' >"$ROOT/windows.d/lane" || cannot_run "spoiling the registry entry"
wait_for "ticket behind a registry that cannot be read" waits_with_reason "$ROOT/windows.d/lane:1: unparsable"
check "a registry that cannot be read still counts as window" "$(ticket_field "$call_file" waits_on)" window
# Nothing is registered any more, and the next condition in line is memory.
set_available_mib "$LITTLE_AVAILABLE_MIB"
: >"$ROOT/windows.d/lane" || cannot_run "emptying the registry entry"
wait_for "ticket waiting for memory" waits_with_reason "memory: needs"
check "too little memory: the word changes with the reason" "$(ticket_field "$call_file" waits_on)" memory
head_waits_recent() { [[ $(time_is_recent "$call_file" head_waits_since) == recent ]]; }
wait_for "time since which the head waits" head_waits_recent
head_waited_since=$(ticket_field "$call_file" head_waits_since)
check "the head of the queue, waiting on memory, says since when" \
      "$(time_is_recent "$call_file" head_waits_since)" recent
check "a ticket written again for a new reason still has every documented key" \
      "$(missing_keys "$call_file" "${DOCUMENTED_TICKET_KEYS[@]}")" ""
: >"$ROOT/meminfo" || cannot_run "emptying the meminfo"
wait_for "ticket that cannot read the memory" waits_with_reason "memory: MemAvailable cannot be read"
check "memory that cannot be read still counts as memory" "$(ticket_field "$call_file" waits_on)" memory
check "that time is the head's first such wait: a new reason does not start it again" \
      "$(ticket_field "$call_file" head_waits_since)" "$head_waited_since"
first_pid=$call_pid
# The head cannot start, so for ten minutes a call behind it may: this one is
# stopped by the same memory, and says so.
start_call -- true
wait_for "ticket of a call that may pass the head" waits_with_reason "memory: "
check "a call that may pass the head waits on what stops it, and says no time of its own" \
      "$(field_values "$call_file" waits_on head_waits_since)" "memory||"
end_call
# Once the head's time to be passed is over, the call behind it waits its turn.
export CHECKS_TEST_MAX_PASSED_S=0
start_call -- true
wait_for "ticket behind another" waits_with_reason "not next: "
check "another call goes first: it waits on turn" "$(ticket_field "$call_file" waits_on)" turn
end_call
call_pid=$first_pid
end_call

# A record whose child is this table; emptied, it names no live run.
newroot
planted_record="$RUNS_DIR/$$-1"
printf 'format=1\nkind=heavy\nlabel=planted\nneed_mib=1\nchild_pid=%s\nchild_start=%s\n' \
    "$$" "$(pid_start_time "$$")" >"$planted_record" || cannot_run "planting a run record"
start_call -- true
wait_for "ticket behind a run" waits_with_reason "live run: "
check "an earlier run is alive: it waits on run" "$(ticket_field "$call_file" waits_on)" run
printf 'populated unclear\n' >"$ROOT/cgroup/checks.slice/cgroup.events" || cannot_run "spoiling the slice"
: >"$planted_record" || cannot_run "emptying the planted record"
wait_for "ticket behind a slice that cannot be read" waits_with_reason "cannot tell whether a run is alive"
check "a run that cannot be ruled out still counts as run" "$(ticket_field "$call_file" waits_on)" run
printf 'populated 0\n' >"$ROOT/cgroup/checks.slice/cgroup.events" || cannot_run "writing the slice"
wait_for "end of the call" call_is_gone

# A populated slice with no record at all: a run whose checks was killed.
newroot
printf 'populated 1\n' >"$ROOT/cgroup/checks.slice/cgroup.events" || cannot_run "populating the slice"
start_call -- true
wait_for "ticket behind a run no record explains" waits_with_reason "live run: checks.slice holds a run"
check "a run that no record explains: it waits on run" "$(ticket_field "$call_file" waits_on)" run
printf 'populated 0\n' >"$ROOT/cgroup/checks.slice/cgroup.events" || cannot_run "writing the slice"
wait_for "end of the call" call_is_gone

# plant_countable_run NEED_MIB — a record of a heavy run whose child is this
# table and whose scope has no directory yet, so that it counts at NEED_MIB.
plant_countable_run() {
    printf 'format=1\nkind=heavy\nlabel=planted\nneed_mib=%s\nchild_pid=%s\nchild_start=%s\nscope_dir=%s\n' \
        "$1" "$$" "$(pid_start_time "$$")" "$ROOT/no-scope-yet" >"$RUNS_DIR/$$-1" ||
        cannot_run "planting a run record"
}

newroot
plant_countable_run "$RUNS_BUDGET_MIB"
start_call --needs-mib 100 -- true
wait_for "ticket behind a run that leaves no room" waits_with_reason "live run: "
budget_reason=$(ticket_field "$call_file" reason)
check "no room in the budget beside a live run: it waits on run" \
      "$(ticket_field "$call_file" waits_on):${budget_reason#*; no room beside it for}" \
      "run: this run's need of 100 MiB in the budget of $RUNS_BUDGET_MIB MiB"
end_call

# The run beside it fits the budget, but an exclusive run starts alone.
newroot
plant_countable_run 1
start_call --exclusive -- true
wait_for "exclusive ticket behind a live run" waits_with_reason "live run: "
check "an exclusive call behind a live run: it waits on run" \
      "$(field_values "$call_file" kind waits_on)" "exclusive|run|"
end_call

# hold_locks LOCK_PATH... — takes each lock in this shell; HELD_LOCK_FDS are
# their descriptors.
hold_locks() {
    local lock_path lock_fd
    HELD_LOCK_FDS=()
    for lock_path in "$@"; do
        exec {lock_fd}>>"$lock_path" || cannot_run "opening the lock $lock_path"
        flock -n "$lock_fd" || cannot_run "taking the lock $lock_path"
        HELD_LOCK_FDS+=("$lock_fd")
    done
}
# release_held_locks — unlocks and closes HELD_LOCK_FDS. Unlocked first: a call
# started meanwhile inherited the descriptors, and would keep a lock that was
# only closed here.
release_held_locks() {
    local lock_fd
    for lock_fd in "${HELD_LOCK_FDS[@]}"; do
        flock -u "$lock_fd" || cannot_run "releasing a held lock"
        exec {lock_fd}>&-
    done
    HELD_LOCK_FDS=()
}

newroot
hold_locks "${SLOT_LOCK_PATHS[@]}"
start_call -- true
wait_for "ticket behind the slots" waits_with_reason "slot busy: another call is starting or running"
check "other calls hold every slot: it waits on run" "$(ticket_field "$call_file" waits_on)" run
release_held_locks
wait_for "end of the call" call_is_gone

newroot
hold_locks "$ADMISSION_LOCK_PATH"
start_call -- true
wait_for "ticket behind the admission lock" waits_with_reason "slot busy: another call is being admitted"
check "another call is being admitted: it waits on run" "$(ticket_field "$call_file" waits_on)" run
release_held_locks
wait_for "end of the call" call_is_gone

newroot
mkdir "$SLOT_LOCK_PATH" || cannot_run "putting a directory in the slot lock's place"
start_call --exclusive -- true
wait_for "ticket that cannot use the slot lock" waits_with_reason "a slot's lock cannot be used"
check "a slot lock that cannot be used: an exclusive call's ticket says so, and waits on unknown" \
      "$(field_values "$call_file" kind waits_on)" "exclusive|unknown|"
end_call

newroot
mkdir "$ADMISSION_LOCK_PATH" || cannot_run "putting a directory in the admission lock's place"
start_call -- true
wait_for "ticket that cannot use the admission lock" waits_with_reason "the admission lock cannot be used"
check "an admission lock that cannot be used: it waits on unknown" "$(ticket_field "$call_file" waits_on)" unknown
end_call

newroot
new_ticket=$(ticket_create heavy fresh 100) || cannot_run "making a ticket"
check "a ticket not looked at yet waits on unknown, has no reason, and has every documented key" \
      "$(field_values "$new_ticket" waits_on reason)$(missing_keys "$new_ticket" "${DOCUMENTED_TICKET_KEYS[@]}")" \
      "unknown||"
arrival_before_us=${EPOCHREALTIME/[.,]/}
later_ticket=$(ticket_create heavy later 100) || cannot_run "making a ticket"
later_name=${later_ticket##*/}
later_arrival_us=${later_name%-*}
check "a ticket is named by its arrival in microseconds and its pid" \
      "$(( later_arrival_us >= arrival_before_us && later_arrival_us <= ${EPOCHREALTIME/[.,]/} )):${later_name#*-}" "1:$$"

# Tickets of two versions meet in one queue while a checkout is being updated.
newroot
newer_ticket=$(ticket_create heavy newer 100) || cannot_run "making a ticket"
printf 'key_of_a_later_version=1\n' >>"$newer_ticket" || cannot_run "adding a key"
older_ticket="$QUEUE_DIR/$EARLY_ARRIVAL_US-$$"
printf 'pid=%s\nstart_time=%s\nkind=heavy\nlabel=older\nneed_mib=100\nreason=a run is live\nsince=0\n' \
    "$$" "$(pid_start_time "$$")" >"$older_ticket" || cannot_run "planting a 0.1.0 ticket"
"$CHECKS_COMMAND" --status >"$ROOT/status_out" 2>&1
check "a 0.1.0 ticket without the new keys, and one with a key not known, keep their places" \
      "$(queue_head):$(grep -o "[0-9]\. heavy '[a-z]*'" "$ROOT/status_out" | paste -sd, -)" \
      "$older_ticket:1. heavy 'older',2. heavy 'newer'"

# ==============================================================================
section "a run"

# A command that runs until the file after it exists.
# shellcheck disable=SC2016  # the words are the inner shell's, by design
UNTIL_FILE=(bash -c 'until [[ -e $1 ]]; do sleep 0.05; done' _)
RECORD_KEYS_WITH_KNOWN_VALUES=(format kind label need_mib outer_pid in_place)

newroot
start_call --needs-mib 100 --label 'in a scope' -- "${UNTIL_FILE[@]}" "$ROOT/end"
wait_for "run record" run_is_recorded
check "the record of a run in a scope has every documented key but in_place" \
      "$(missing_keys "$call_file" "${DOCUMENTED_RECORD_KEYS[@]}")" "in_place "
check "its values: the format, the kind, the label, the need, the process and when it started" \
      "$(field_values "$call_file" "${RECORD_KEYS_WITH_KNOWN_VALUES[@]}")$(time_is_recent "$call_file" started_at)" \
      "$EXPECTED_FORMAT|heavy|in a scope|100|$call_pid||recent"
recorded_child=$(ticket_field "$call_file" child_pid)
check "its child is a live process with the start time it gives" \
      "$(ticket_field "$call_file" child_start)" "$(pid_start_time "$recorded_child")"
check "its scope_dir is the scope's directory in the slice" \
      "$(ticket_field "$call_file" scope_dir)" "$ROOT/cgroup/checks.slice/checks-${call_file##*/}.scope"
: >"$ROOT/end"
wait_for "end of the run" call_is_gone
check "a run that ended leaves no record, and its last line in the journal" \
      "$(find_call_file "$RUNS_DIR" . && echo left):$(tail -n 1 "$JOURNAL_PATH" | cut -f2,4)" $':ended\tin a scope'

newroot
export CHECKS_TEST_SYSTEMD_RUN=false
start_call --exclusive --needs-mib 100 --label 'in place' -- "${UNTIL_FILE[@]}" "$ROOT/end"
wait_for "record of a run in place" run_is_in_place
check "the record of an exclusive run in place has every documented key, with in_place=1" \
      "$(missing_keys "$call_file" "${DOCUMENTED_RECORD_KEYS[@]}"):$(field_values "$call_file" "${RECORD_KEYS_WITH_KNOWN_VALUES[@]}")" \
      ":$EXPECTED_FORMAT|exclusive|in place|100|$call_pid|1|"
: >"$ROOT/end"
wait_for "end of the run" call_is_gone

# A signal between the record's writing and the command's start. The window is
# too short to hit from outside, so the trap's function is called here, with a
# journal that says whether the record was still there.
newroot
interrupted_record="$RUNS_DIR/$$-2"
: >"$interrupted_record" || cannot_run "planting a run record"
(
    # shellcheck source=SCRIPTDIR/../lib/records.sh
    source "$CHECKS_LIB_DIR/records.sh"
    # shellcheck source=SCRIPTDIR/../lib/timer.sh
    source "$CHECKS_LIB_DIR/timer.sh"
    # shellcheck source=SCRIPTDIR/../lib/run.sh
    source "$CHECKS_LIB_DIR/run.sh"
    # shellcheck disable=SC2317,SC2329  # interrupt_call calls it
    journal_append() { [[ ! -e $interrupted_record ]] || printf there >"$ROOT/record_when_journaled"; }
    # shellcheck disable=SC2034  # interrupt_call reads them
    CALL_RECORD=$interrupted_record CALL_TICKET='' RUN_CHILD_PID='' RUN_END_STATUS='' \
        ACTIVE_TIMER_PID='' WAITED_MS=0 CALL_JOURNAL_FIELDS=()
    interrupt_call TERM
)
interrupted_status=$?
record_after=there
[[ -e $interrupted_record ]] || record_after=gone
check "a call interrupted before its command started is journaled, then its record goes" \
      "$interrupted_status:$(cat "$ROOT/record_when_journaled"):$record_after" "143:there:gone"

# ==============================================================================
section "the journal and the guide"

newroot
"$CHECKS_COMMAND" --needs-mib 100 --label columns -- true >"$ROOT/call_out" 2>&1
# event, kind, label, need_mib and exit, by their documented numbers.
check "a journal line's columns stand where they are documented" \
      "$(tail -n 1 "$JOURNAL_PATH" | cut -f2,3,4,7,10)" $'ended\theavy\tcolumns\t100\t0'
check "the journal's first columns are the documented ones, in order" \
      "${JOURNAL_COLUMNS[*]:0:${#DOCUMENTED_JOURNAL_COLUMNS[@]}}" "${DOCUMENTED_JOURNAL_COLUMNS[*]}"

check "the guide lists every key of a ticket" \
      "$(guide_names '### A waiting call' Key)" "${DOCUMENTED_TICKET_KEYS[*]}"
check "the guide lists every word of waits_on" \
      "$(guide_names '### A waiting call' waits_on)" "${DOCUMENTED_WAITS_ON[*]}"
check "the guide lists every key of a run" "$(guide_names '### A run' Key)" "${DOCUMENTED_RECORD_KEYS[*]}"
check "the guide lists every column of the journal" \
      "$(guide_names '## The journal' Column)" "${DOCUMENTED_JOURNAL_COLUMNS[*]}"

# The sentence wraps, so the guide is made one line, and each event is followed
# by a comma but the last.
# shellcheck disable=SC2016  # the guide's own backticks
printf -v event_list '`%s`, ' "${DOCUMENTED_EVENTS[@]}"
check "the guide lists every event of the journal" \
      "$(tr -s '[:space:]' ' ' <"$GUIDE_PATH" | grep -c -F "**Events:** ${event_list%, }.")" 1

# ==============================================================================
section "another machine"

newroot
# A stand-in for ssh: one line from the machine's report, with one job, then the connection stays open.
link_ssh_stand_in="$ROOT/ssh"
printf '%s\n' '#!/usr/bin/env bash' \
    "printf 'format=1\\tload1=1.50\\tcpus=16\\tjob=npm test|web|100|checks|r-1\\n'" 'exec sleep 1000' \
    >"$link_ssh_stand_in" || cannot_run "writing $link_ssh_stand_in"
chmod +x "$link_ssh_stand_in" || cannot_run "chmod $link_ssh_stand_in"
export CHECKS_TEST_SSH="$link_ssh_stand_in"
CHECKS_COMMAND="$LINK_COMMAND" start_call format-box
unset CHECKS_TEST_SSH
machine_file="$RUNTIME_DIR/machines/format-box"
# machine_file_keys — prints the keys of the machine's file and of its first job, or nothing.
machine_file_keys() {
    python3 -I -c '
import json, sys
f = json.load(open(sys.argv[1]))
print(" ".join(f) + "|" + " ".join(f["jobs"][0]))' "$machine_file" 2>/dev/null
}
wait_for "the machine's file" machine_file_keys
check "a machine's file, as the link writes it, has every documented key, and a job its own" \
      "$(machine_file_keys)" "${DOCUMENTED_MACHINE_KEYS[*]}|${DOCUMENTED_MACHINE_JOB_KEYS[*]}"
end_call
check "the guide lists every key of a machine" \
      "$(guide_names '### Another machine' Key)" "${DOCUMENTED_MACHINE_KEYS[*]}"
check "the guide lists every key of a machine's job" \
      "$(guide_names '### Another machine' Keyofajob)" "${DOCUMENTED_MACHINE_JOB_KEYS[*]}"
check "the guide lists every key of a run on another machine" \
      "$(guide_names '### A run on another machine' Key)" "${DOCUMENTED_REMOTE_RUN_KEYS[*]}"

# ==============================================================================
section "labels see through what only starts another command"

# In a directory with one script in it, so that no file of the caller's is named
# like a second word.
mkdir "$T/labels" || cannot_run "making $T/labels"
cd "$T/labels" || cannot_run "cd $T/labels"
: >script-file || cannot_run "writing a script"

# check_label EXPECTED ARGV... — one row: the label of ARGV is EXPECTED.
check_label() {
    local expected_label=$1 command_text
    shift
    printf -v command_text '%q ' "$@"
    check "$command_text" "$(command_label "$@")" "$expected_label"
}

check_label "npm test" timeout 600 npm test
check_label "cargo test" timeout -vk 5 --signal=KILL --foreground 1.5h cargo test
check_label "make test" env -iu HOME --chdir=/ - A=b make test
check_label "make test" env --default-signal=PIPE make test
check_label "make test" bash -o posix -c 'make test'
check_label timeout timeout 60 -- make test
check_label timeout timeout --not-an-option word 60 make
check_label "make test" systemd-run --user --scope --quiet -p CPUWeight=20 --unit one make test
check_label "make test" systemd-run -qGpMemoryMax=1G --setenv=A=b -- env C=d make test
check_label systemd-run systemd-run --not-an-option word make
check_label systemd-run systemd-run -z word make
check_label pytest python3 -m pytest -q
check_label "pip install" .venv/bin/python3.12 -X dev -Im pip install thing
check_label "python sweep.py" python -u -W ignore tools/sweep.py now
check_label "python script-file" python script-file
check_label python3 python3 -c 'import make'
check_label python3 python3 word
check_label "bash test-x.sh" bash -eux scripts/test-x.sh all
check_label "npm test" bash -c 'npm test 2>&1 | tail -n 5'
check_label "cargo test" bash -euo pipefail -c 'cd web && A=b exec cargo test; make'
check_label "go test" sh -lc $'set -e\ncd web || exit 1\ngo test ./...'
check_label pytest systemd-run --scope timeout 60 bash -c 'timeout 50 python -m pytest'
check_label "make test" bash -c 'mkdir -p out && rm -f out/log; make test'
check_label bash bash -rcfile settings scripts/test-x.sh
check_label bash bash -c 'for word in a b; do make; done'
check_label bash bash

# Every command that only prepares is passed over, wherever the list of them
# breaks its line: a word read as the command's name would be its label.
setup_commands_not_passed_over=''
read -r -d '' -a setup_command_names <<<"$SHELL_SETUP_COMMANDS"
for setup_command_name in "${setup_command_names[@]}"; do
    [[ $(command_label bash -c "$setup_command_name x && make test") == "make test" ]] ||
        setup_commands_not_passed_over+="$setup_command_name "
done
check "each of the ${#setup_command_names[@]} commands that only prepare is passed over in a bash -c string" \
      "${setup_commands_not_passed_over}found_some=$(( ${#setup_command_names[@]} > 0 ))" "found_some=1"

# One row for each rule of the label that no other row holds. These first keep
# a secret out of it: a first word that is not a program's name is not shown,
# nor a word read only in part.
check_label command "me:$MADE_UP_PASSWORD"
check_label command ":$MADE_UP_PASSWORD"
check_label command "$MADE_UP_PASSWORD@host"
check_label command "@$MADE_UP_PASSWORD"
check_label command "login $MADE_UP_PASSWORD"
check_label login bash -c "login $MADE_UP_PASSWORD'9!'"
# shellcheck disable=SC2016  # a $ that goes on the word, by design
check_label login bash -c "login $MADE_UP_PASSWORD"'$SUFFIX'
# On either side of where the string stops being read. One character longer,
# the last letter is cut off, and the 20 read would pass for a subcommand. Just
# as long, the word is read whole, and its 21 letters do not.
printf -v padding_before_cut '%*s' "$(( MAX_SHELL_STRING_CHARS + 1 - ${#CUT_WORD_COMMAND} ))" ''
check "a word cut one letter short where the string stops being read is not a subcommand" \
      "$(command_label bash -c "$padding_before_cut$CUT_WORD_COMMAND")" lo
check "a word that ends where the string stops being read is read whole" \
      "$(command_label bash -c "${padding_before_cut# }$CUT_WORD_COMMAND")" lo
check_label bash bash -c "mkdir $MADE_UP_PASSWORD"
check_label python3 python3 -m "a/$MADE_UP_PASSWORD"
check_label login login "$SUBCOMMAND_TOO_LONG"
# A label is made in the C locale: in another, [a-z] may take in a letter such
# as ö, and a word with it would pass for a subcommand.
locale_with_wide_ranges=''
for candidate_locale in en_US.UTF-8 $(locale -a 2>/dev/null); do
    if LC_ALL=$candidate_locale bash -c '[[ $1 =~ ^[a-z]+$ ]]' _ "$NON_ASCII_LETTER" 2>/dev/null; then
        locale_with_wide_ranges=$candidate_locale
        break
    fi
done
[[ -n $locale_with_wide_ranges ]] || cannot_run "no locale here whose [a-z] takes in $NON_ASCII_LETTER, such as en_US.UTF-8"
check "in the locale $locale_with_wide_ranges, a word with $NON_ASCII_LETTER is still no subcommand" \
      "$(export LC_ALL=$locale_with_wide_ranges; command_label login "sw${NON_ASCII_LETTER}rdfish")" login
# The rules that name the right command.
: >"$NON_ASCII_SCRIPT_NAME" || cannot_run "writing a script with a non-ASCII name"
check_label "$NON_ASCII_SCRIPT_NAME" "./$NON_ASCII_SCRIPT_NAME"
check_label bash bash -es deploy.sh
check_label timeout timeout soon make

# A program whose subcommand only starts a script of the project's is named
# with that script, which passes the rule a subcommand passes. In doubt, as
# with an option before it, a digit or a colon, the label stays the subcommand.
check_label "npm run typecheck" npm run typecheck
check_label "npm run lint" npm run lint
check_label "npm run build" npm run build -- --mode production
check_label "npm run-script lint" npm run-script lint
check_label "pnpm run lint" pnpm run lint
check_label "pnpm run-script lint" pnpm run-script lint
check_label "yarn run build" yarn run build
check_label "bun run test" bun run test
check_label "deno task build" deno task build
check_label "npm run lint" timeout 600 npm run lint
check_label "npm run lint" bash -c 'cd web && npm run lint | tail -n 5'
check_label "npm run lint" /usr/local/bin/npm run lint
check_label "npm run" npm run build:prod
check_label "npm run" npm run test2
check_label "npm run" npm run --silent lint
check_label "npm run" npm run abcdefghijklmnopqrstu
check_label "npm run" npm run
check_label "npm" npm --prefix web run lint
check_label "make test" make test all
check_label "cargo run" cargo run release
check_label "uv run" uv run pytest

# A string can be a whole script, and the call is not in the queue until its
# label is made.
# Made before the clock starts: making it takes longer than labelling it.
printf -v long_string '%*s' "$LONG_STRING_WORDS" ''
long_string="npm test ${long_string// /a }"
label_start_us=${EPOCHREALTIME/[.,]/}
long_string_label=$(command_label bash -c "$long_string")
label_ms=$(( (${EPOCHREALTIME/[.,]/} - label_start_us) / 1000 ))
check "a bash -c string of $LONG_STRING_WORDS words is labelled in under $LONG_STRING_LIMIT_MS ms" \
      "$long_string_label:$(( label_ms < LONG_STRING_LIMIT_MS ))" "npm test:1"

# ==============================================================================
section "a label never carries a secret"

leaking_labels='' leak_case_count=0
# expect_no_leak ARGV... — counts a case, and adds its label to leaking_labels
# when the made-up token or password is in it.
expect_no_leak() {
    local case_label
    case_label=$(command_label "$@")
    leak_case_count=$(( leak_case_count + 1 ))
    if [[ $case_label == *"$MADE_UP_TOKEN"* || $case_label == *"$MADE_UP_PASSWORD"* ]]; then
        leaking_labels+="[$case_label] "
    fi
}
# Every place a command line could carry one: an assignment, an option's
# argument, quoted text, a pipe, a comment, code, and a first word that is a
# whole command line.
for secret in "$MADE_UP_TOKEN" "$MADE_UP_PASSWORD"; do
    expect_no_leak "TOKEN=$secret" make
    expect_no_leak "TOKEN=a/$secret make test"
    expect_no_leak "curl -u me:a/$secret"
    expect_no_leak env "TOKEN=$secret" timeout 5 make
    expect_no_leak env -a "$secret" make
    expect_no_leak env -S "TOKEN=$secret make"
    expect_no_leak env --arg "$secret" make
    expect_no_leak env --not-an-option "$secret" make
    expect_no_leak curl "me:$secret"
    expect_no_leak "login<<<$secret"
    expect_no_leak timeout 5 "login<<<$secret"
    expect_no_leak "login<<<a/$secret"
    expect_no_leak timeout 5 "login<<<a/$secret"
    expect_no_leak "curl\${IFS}example.invalid/$secret"
    expect_no_leak timeout 5 "a;b/$secret"
    expect_no_leak "curl\${IFS}-ume:$secret"
    expect_no_leak "https://me:$secret@example.invalid"
    expect_no_leak timeout 5 "https://me:$secret@example.invalid"
    expect_no_leak bash -rcfile "$secret" script-file
    expect_no_leak timeout 5 -- "$secret" make
    expect_no_leak echo "$secret"
    expect_no_leak timeout --password "$secret" 5 make
    expect_no_leak timeout -z "$secret" 5 make
    expect_no_leak timeout "$secret" make
    expect_no_leak timeout 5 "TOKEN=$secret make"
    expect_no_leak systemd-run --setenv "TOKEN=$secret" make
    expect_no_leak systemd-run -E "TOKEN=$secret" -p "Environment=TOKEN=$secret" make
    expect_no_leak systemd-run --token "$secret" make
    expect_no_leak systemd-run -z "$secret" make
    expect_no_leak systemd-run --description "$secret" make
    expect_no_leak python3 -c "login('$secret')"
    expect_no_leak python3 -W "$secret" -m "$secret/x"
    expect_no_leak python3 script-file "$secret"
    expect_no_leak python3 - "$secret"
    expect_no_leak bash -s "$secret"
    expect_no_leak bash script-file "$secret"
    expect_no_leak bash -c "TOKEN=$secret make"
    expect_no_leak bash -c "export TOKEN='a; $secret b' && make"
    expect_no_leak bash -c "export TOKEN=\"a; $secret b\" && make"
    expect_no_leak bash -c "export TOKEN=a\\;$secret; make"
    expect_no_leak bash -c "TOKEN=\$(cat; $secret) make"
    expect_no_leak bash -c "TOKEN=\`cat; $secret\` make"
    expect_no_leak bash -c "echo $secret | login --stdin"
    expect_no_leak bash -c "echo $secret"
    expect_no_leak bash -c "printf $secret | login"
    expect_no_leak bash -c "cd web # ; $secret"
    expect_no_leak bash -c $'cat <<EOF\n'"$secret"$'\nEOF'
    expect_no_leak bash -c $'cd web <<EOF\n'"$secret"$'\nEOF'
    expect_no_leak bash -c "curl -u me:$secret https://example.invalid"
    expect_no_leak bash -c "curl https://me:$secret@example.invalid/x"
    expect_no_leak bash -c make "$secret"
    expect_no_leak npm run lint "$secret"
    expect_no_leak npm run --token "$secret"
    expect_no_leak npm run "build:$secret"
    expect_no_leak bash -c "npm run lint $secret"
done
check "$leak_case_count command lines with a made-up secret: none of the labels has it" "$leaking_labels" ""
check "a first argument with a digit in it, as a token has, is no subcommand" \
      "$(command_label login "$MADE_UP_TOKEN")" login
check "a script name with a digit in it, as a token has, is not named" \
      "$(command_label npm run "$MADE_UP_TOKEN")" "npm run"

# From end to end: in everything the gate writes while the call waits, while it
# runs, and after.
newroot
set_available_mib "$LITTLE_AVAILABLE_MIB"
# gate_lines_with_token — prints how many lines of all that the gate has written
# under the root hold the token: tickets, records, journal and descriptions.
gate_lines_with_token() {
    : >>"$ROOT/descriptions"
    cat "$QUEUE_DIR"/* "$RUNS_DIR"/* "$STATE_DIR"/* "$ROOT/descriptions" 2>/dev/null |
        grep -c -F -- "$MADE_UP_TOKEN"
}
start_call -- env "TOKEN=$MADE_UP_TOKEN" timeout 60 bash -c \
    "TOKEN=$MADE_UP_TOKEN date +%s; until [[ -e $ROOT/end ]]; do sleep 0.05; done # $MADE_UP_TOKEN"
wait_for "ticket waiting for memory" waits_with_reason "memory: "
label_waiting=$(ticket_field "$call_file" label)
token_line_counts=$(gate_lines_with_token)
set_available_mib "$PLENTY_AVAILABLE_MIB"
wait_for "run record" run_is_recorded
label_running=$(ticket_field "$call_file" label)
token_line_counts+=":$(gate_lines_with_token)"
: >"$ROOT/end"
wait_for "end of the run" call_is_gone
token_line_counts+=":$(gate_lines_with_token)"
check "a token in a command line is in nothing the gate writes: waiting, running and ended" \
      "$token_line_counts" "0:0:0"
check "the ticket, the record, the journal and the scope's description have the same label" \
      "$label_waiting|$label_running|$(tail -n 1 "$JOURNAL_PATH" | cut -f4)|$(sort -u "$ROOT/descriptions")" \
      "date|date|date|--description=checks: date"

# ==============================================================================
section "the repository a call is journaled with"

# Git as these rows call it: no configuration but each repository's own, no
# repository found above the table's folder, and none named by the variables a
# git hook that runs the table may set.
readonly -a TABLE_GIT_ENVIRONMENT=(-u GIT_DIR -u GIT_WORK_TREE -u GIT_COMMON_DIR -u GIT_INDEX_FILE
                                   GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
                                   "GIT_CEILING_DIRECTORIES=$T")
readonly REPOSITORIES_DIR="$T/repositories"
readonly CLONE_DIR="$REPOSITORIES_DIR/clone-folder"
readonly LINKED_WORKTREE_DIR="$REPOSITORIES_DIR/linked-folder"
readonly NO_ORIGIN_DIR="$REPOSITORIES_DIR/no-origin"
readonly NO_ORIGIN_WORKTREE_DIR="$REPOSITORIES_DIR/no-origin-linked"
readonly PLAIN_FOLDER_DIR="$REPOSITORIES_DIR/plain/folder"
readonly BROKEN_CHECKOUT_DIR="$REPOSITORIES_DIR/broken"
readonly HANGING_GIT_BIN="$T/hanging-git-bin"
readonly HANGING_CONFIG_GIT_BIN="$T/hanging-config-git-bin"
readonly CLONE_ORIGIN_URL=git@github.com:clone-owner/clone-name.git
readonly CLONE_REPOSITORY=clone-owner/clone-name
# Longer than the bound on a git call, and than a hanging git may hold a call.
readonly HANGING_GIT_SLEEP_S=30
# Each call's output while the clone's origin was one of the forms below.
readonly ORIGIN_CALLS_OUTPUT="$T/origin-calls-output"
# What a line holds only if it holds an origin's URL, or a part of one.
readonly -a URL_PARTS=("$MADE_UP_TOKEN" github.com ://)
readonly HANGING_GIT_CALL_LIMIT_S=10
# Each form of an origin the laptop uses, then the repository journaled for it.
readonly -a HOST_ORIGIN_URLS=(github-work:alias-owner/alias-name.git git@github.com:scp-owner/scp-name.git
                              https://github.com/https-owner/https-name.git
                              "https://me:$MADE_UP_TOKEN@github.com/token-owner/token-name"
                              ssh://git@github.com:22/ssh-owner/ssh-name.git//
                              https://gitlab.com/group/subgroup/subgroup-owner/subgroup-name)
readonly HOST_ORIGIN_REPOSITORIES='alias-owner/alias-name scp-owner/scp-name https-owner/https-name token-owner/token-name ssh-owner/ssh-name subgroup-owner/subgroup-name '
# Origins that name no owner and name a host holds: each is journaled as the
# path of the main checkout.
readonly -a NO_HOST_ORIGIN_URLS=(/srv/git/local-owner/local-name.git file:///srv/file-owner/file-name.git
                                 /srv/git:mirror/colon-owner/colon-name.git https://github.com/only-name
                                 host:owner/.. host:./name)

# table_git ARGS... — runs git ARGS... as the rows call it, its output dropped;
# a git that fails could not set up a row.
table_git() {
    env "${TABLE_GIT_ENVIRONMENT[@]}" git "$@" >/dev/null 2>&1 || cannot_run "git $*"
}
# documented_column_number NAME — prints the 1-based number of the journal
# column NAME in DOCUMENTED_JOURNAL_COLUMNS, or 0 when there is none.
documented_column_number() {
    local i
    for i in "${!DOCUMENTED_JOURNAL_COLUMNS[@]}"; do
        [[ ${DOCUMENTED_JOURNAL_COLUMNS[i]} == "$1" ]] && { printf '%d' "$(( i + 1 ))"; return; }
    done
    printf 0
}
CHECKOUT_COLUMN_NUMBER=$(documented_column_number checkout)
REPOSITORY_COLUMN_NUMBER=$(documented_column_number repository)
readonly CHECKOUT_COLUMN_NUMBER REPOSITORY_COLUMN_NUMBER
(( REPOSITORY_COLUMN_NUMBER > 0 )) || cannot_run "no journal column named repository is documented"
# journaled_in DIR [ENV_ASSIGNMENT...] — runs `checks -- true` in DIR, with git
# as the rows call it and each ENV_ASSIGNMENT, and prints the checkout and the
# repository of the journal's last line as `checkout|repository`, or what the
# call said when it failed.
journaled_in() {
    local call_dir=$1
    shift
    if ! (cd "$call_dir" && env "${TABLE_GIT_ENVIRONMENT[@]}" "$@" "$CHECKS_COMMAND" --label where -- true) \
            >"$ROOT/call_out" 2>&1; then
        printf 'call failed: %s' "$(cat "$ROOT/call_out")"
        return
    fi
    tail -n 1 "$JOURNAL_PATH" | cut -f "$CHECKOUT_COLUMN_NUMBER,$REPOSITORY_COLUMN_NUMBER" | tr '\t' '|'
}
# journaled_for_origins URL... — sets the clone's origin to each URL in turn and
# prints the repository journaled for a call in it, each followed by a space.
# What each call printed is added to ORIGIN_CALLS_OUTPUT.
journaled_for_origins() {
    local origin_url
    for origin_url in "$@"; do
        table_git -C "$CLONE_DIR" remote set-url origin "$origin_url"
        printf '%s ' "$(journaled_in "$CLONE_DIR" | cut -d'|' -f2)"
        cat "$ROOT/call_out" >>"$ORIGIN_CALLS_OUTPUT"
    done
}

newroot
mkdir -p "$PLAIN_FOLDER_DIR" "$BROKEN_CHECKOUT_DIR" "$HANGING_GIT_BIN" "$HANGING_CONFIG_GIT_BIN" ||
    cannot_run "making $REPOSITORIES_DIR"
: >"$ORIGIN_CALLS_OUTPUT" || cannot_run "emptying $ORIGIN_CALLS_OUTPUT"
for repository_dir in "$CLONE_DIR" "$NO_ORIGIN_DIR"; do
    table_git init -q "$repository_dir"
    table_git -C "$repository_dir" -c user.name=table -c user.email=table@example.invalid \
        commit -q --allow-empty -m first
done
table_git -C "$CLONE_DIR" remote add origin "$CLONE_ORIGIN_URL"
table_git -C "$CLONE_DIR" worktree add -q "$LINKED_WORKTREE_DIR"
table_git -C "$NO_ORIGIN_DIR" worktree add -q "$NO_ORIGIN_WORKTREE_DIR"
mkdir -p "$CLONE_DIR/sub" || cannot_run "making $CLONE_DIR/sub"
# A .git file that names a git directory that is not there: git refuses it.
printf 'gitdir: %s\n' "$T/no-such-git-dir" >"$BROKEN_CHECKOUT_DIR/.git" || cannot_run "writing the broken .git"
printf '%s\n' '#!/usr/bin/env bash' "exec sleep $HANGING_GIT_SLEEP_S" >"$HANGING_GIT_BIN/git" ||
    cannot_run "writing the hanging git"
chmod +x "$HANGING_GIT_BIN/git" || cannot_run "making the hanging git executable"
# A git that answers where the repository is, and hangs when asked for its origin.
REAL_GIT_PATH=$(command -v git) || cannot_run "git is required"
printf '%s\n' '#!/usr/bin/env bash' "[[ \$1 != rev-parse ]] || exec '$REAL_GIT_PATH' \"\$@\"" \
    "exec sleep $HANGING_GIT_SLEEP_S" >"$HANGING_CONFIG_GIT_BIN/git" ||
    cannot_run "writing the git that hangs on config"
chmod +x "$HANGING_CONFIG_GIT_BIN/git" || cannot_run "making the git that hangs on config executable"

check "a clone, from a folder in it: its origin's owner/name, and its folder's name as checkout" \
      "$(journaled_in "$CLONE_DIR/sub")" "clone-folder|$CLONE_REPOSITORY"
check "a linked worktree: its repository's origin, and the worktree's folder's name as checkout" \
      "$(journaled_in "$LINKED_WORKTREE_DIR")" "linked-folder|$CLONE_REPOSITORY"
check "a folder in no repository: its full path" \
      "$(journaled_in "$PLAIN_FOLDER_DIR")" "folder|$PLAIN_FOLDER_DIR"
check "a repository with no origin, and a linked worktree of it: the main checkout's full path" \
      "$(journaled_in "$NO_ORIGIN_DIR") $(journaled_in "$NO_ORIGIN_WORKTREE_DIR")" \
      "no-origin|$NO_ORIGIN_DIR no-origin-linked|$NO_ORIGIN_DIR"
check "an origin in each form the laptop uses: its owner/name" \
      "$(journaled_for_origins "${HOST_ORIGIN_URLS[@]}")" "$HOST_ORIGIN_REPOSITORIES"
url_part_patterns=()
for url_part in "${URL_PARTS[@]}"; do
    url_part_patterns+=(-e "$url_part")
done
url_lines=$(grep -c -F "${url_part_patterns[@]}" "$JOURNAL_PATH")
url_lines+=":$(grep -c -F "${url_part_patterns[@]}" "$ORIGIN_CALLS_OUTPUT")"
check "an origin with a token in it: no journal line and no line of the calls' output has the token, host or URL" \
      "$url_lines" 0:0
no_host_repositories=''
for origin_url in "${NO_HOST_ORIGIN_URLS[@]}"; do
    no_host_repositories+="$CLONE_DIR "
done
check "an origin that names no owner and name a host holds: the main checkout's full path" \
      "$(journaled_for_origins "${NO_HOST_ORIGIN_URLS[@]}")" "$no_host_repositories"
table_git -C "$CLONE_DIR" remote set-url origin "host:owner/caf$NON_ASCII_LETTER"
check "in the locale $locale_with_wide_ranges, an origin's name with $NON_ASCII_LETTER is no name" \
      "$(journaled_in "$CLONE_DIR" "LC_ALL=$locale_with_wide_ranges" | cut -d'|' -f2)" "$CLONE_DIR"
table_git -C "$CLONE_DIR" remote set-url origin "$CLONE_ORIGIN_URL"
# The stand-in for systemd-run runs no scope, which the call says on stderr:
# that line is the gate's own, and every other line is the command's.
readonly NOT_CONTAINED_LINE_START='checks: where — not contained as asked'
call_output=$(cd "$BROKEN_CHECKOUT_DIR" &&
              env "${TABLE_GIT_ENVIRONMENT[@]}" "$CHECKS_COMMAND" --label where -- echo output 2>&1 |
              grep -v -F -- "$NOT_CONTAINED_LINE_START")
check "a checkout git refuses: its folder's full path, and nothing of git's on the call's output" \
      "$call_output|$(tail -n 1 "$JOURNAL_PATH" | cut -f "$REPOSITORY_COLUMN_NUMBER")" \
      "output|$BROKEN_CHECKOUT_DIR"
# From a folder below the clone, so that the working directory's path and the
# main checkout's tell apart which call was bounded.
hanging_started_s=$EPOCHSECONDS
hanging_repository=$(journaled_in "$CLONE_DIR/sub" "PATH=$HANGING_GIT_BIN:$PATH" | cut -d'|' -f2)
hanging_taken_s=$(( EPOCHSECONDS - hanging_started_s ))
check "a git that hangs: the call goes on within ${HANGING_GIT_CALL_LIMIT_S} s, with the folder's full path" \
      "$(( hanging_taken_s < HANGING_GIT_CALL_LIMIT_S )):$hanging_repository" "1:$CLONE_DIR/sub"
hanging_started_s=$EPOCHSECONDS
hanging_repository=$(journaled_in "$CLONE_DIR/sub" "PATH=$HANGING_CONFIG_GIT_BIN:$PATH" | cut -d'|' -f2)
hanging_taken_s=$(( EPOCHSECONDS - hanging_started_s ))
check "a git that hangs on the origin alone: the call goes on within ${HANGING_GIT_CALL_LIMIT_S} s, with the main checkout's full path" \
      "$(( hanging_taken_s < HANGING_GIT_CALL_LIMIT_S )):$hanging_repository" "1:$CLONE_DIR"

# --- the row total ------------------------------------------------------------
# The total catches a row that VANISHED: every row that still ran would pass in
# silence and the suite would print a green total.
EXPECTED_ROWS=125

check "docs/guide.md says $EXPECTED_ROWS rows" \
      "$(grep -c -F "**\`scripts/test-checks-format.sh\`** ($EXPECTED_ROWS rows" "$GUIDE_PATH")" 1

if (( PASS + FAIL != EXPECTED_ROWS )); then
    printf '\033[1;31m✗\033[0m row total: expected %d, ran %d — a check did not run\n' \
        "$EXPECTED_ROWS" "$((PASS + FAIL))"
    FAIL=$((FAIL + 1))
fi

printf '\n=== %d passed, %d failed ===\n' "$PASS" "$FAIL"
(( FAIL == 0 )) || exit 1
