#!/usr/bin/env bash
# shellcheck extended-analysis=false
#
# The directive above turns off shellcheck's dataflow analysis for this file
# alone. With it on, one shellcheck call over the repository's shell files
# needed more than 3.5 GiB of address space once this table passed 3,600 lines
# (under 2.6 GiB at 2,900), and the pre-commit hook runs it under a bound of
# 3 GiB (scripts/shellcheck-bounded.sh). With it off the same call fits in
# 1 GiB, and reports the same findings on this file as before. Measured on
# 2026-12-13 with shellcheck 0.11.0. Every other file keeps the analysis.
#
# scripts/test-checks.sh
# ======================
#
# State table for bin/checks, the per-user gate for heavy check suites,
# and its modules under lib/. Spec:
# docs/design.md.
#
# HERMETIC by the command's own test seams: every row runs under a fresh
# CHECKS_TEST_ROOT (newroot), so the runtime, state and windows directories, the
# user manager's cgroup directory, meminfo and /proc/self/cgroup are all files
# under the table's temp dir. A row that reached the real ones would queue
# behind, or be counted against, whatever the machine is running at the time.
# Every call runs with CHECKS_ADMITTED unset (outside the rows about nesting), so
# the table gives the same result run directly or through `checks`.
#
# It refuses to run, exit 2, rather than report rows it cannot mean:
#   * as root: the unreadable-file rows cannot hold for root;
#   * under bash < 5.1: the command needs `wait -n -p`;
#   * started with SIGINT or SIGQUIT ignored: the disposition rows compare the
#     command's mask with the table's own, and would compare two ignored masks.
#     Run it in the foreground for that reason, from a mutation harness too.
# "Could not run" is exit 2, never a pass. The suite asserts its own row total.
#
# Requires: bash >= 5.1, awk, cut, env, fallocate, find, flock, mktemp, paste, pgrep, sort, stat, tail,
# truncate, /dev/shm mounted below /dev as Linux mounts it, and a file of another user's in /etc,
# /usr/bin or /bin. No sudo, no root, no network.
#
# Usage: systemd-run --user --scope --quiet -p CPUWeight=20 bash scripts/test-checks.sh

# Rows print a condition's status on purpose, `$(test -e "$T/ran"; echo $?)`.
# shellcheck disable=SC2319
set -uo pipefail

REPOSITORY_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
CHECKS_COMMAND="$REPOSITORY_DIR/bin/checks"
CHECKS_LIB_DIR="$REPOSITORY_DIR/lib"

PASS=0; FAIL=0
ok()    { printf '  \033[0;32m✓\033[0m %s\n' "$*"; PASS=$((PASS+1)); }
bad()   { printf '  \033[1;31m✗\033[0m %s\n' "$*"; FAIL=$((FAIL+1)); }
# check NAME ACTUAL EXPECTED — one row: passes when ACTUAL is EXPECTED, byte for byte.
check() { if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1 — expected '$3', got '$2'"; fi; }
# cannot_run REASON — the table could not run: says why on stderr, records it in
# $T/harness-fault once $T exists, and exits 2. Rows call the harness inside
# $(…), where that exit ends only the substitution; the record is what carries
# the fault to the end of the table, which then exits 2 whatever the rows said.
cannot_run() {
    printf '\033[1;31mCANNOT RUN\033[0m: %s\n' "$*" >&2
    if [[ -n ${T-} && -d $T ]]; then
        printf '%s\n' "$*" >>"$T/harness-fault"
    fi
    exit 2
}
# section TITLE — prints a section heading.
section() { printf '\n%s\n' "$1"; }
# stop_table REASON — ends the table at once as a failure, with the tally so
# far: for a fault after which every later row would hang rather than fail.
stop_table() {
    bad "stopped: $1"
    printf '\n=== %d passed, %d failed ===\n' "$PASS" "$FAIL"
    exit 1
}

# --- refusals: the conditions under which no row could mean anything ----------
readonly MINIMUM_BASH_MAJOR=5 MINIMUM_BASH_MINOR=1
readonly SIGINT_NUMBER=2 SIGQUIT_NUMBER=3
# /proc/PID/status' SigIgn is a hex mask in which signal N is bit N-1.
readonly SIGINT_AND_SIGQUIT_BITS=$(( (1 << (SIGINT_NUMBER - 1)) | (1 << (SIGQUIT_NUMBER - 1)) ))

(( EUID != 0 )) || cannot_run "run as root: the unreadable-file rows cannot hold for root"
if (( BASH_VERSINFO[0] < MINIMUM_BASH_MAJOR ||
      (BASH_VERSINFO[0] == MINIMUM_BASH_MAJOR && BASH_VERSINFO[1] < MINIMUM_BASH_MINOR) )); then
    cannot_run "bash $BASH_VERSION is older than $MINIMUM_BASH_MAJOR.$MINIMUM_BASH_MINOR"
fi
for tool in awk cut env fallocate find flock mktemp paste pgrep sort stat tail truncate; do
    command -v "$tool" >/dev/null || cannot_run "$tool is required"
done
# Read by a CHILD, from its own status: bash ignores SIGQUIT in every shell and
# restores the disposition it was started with only in its children, so this
# shell's own /proc/$$/status shows SIGQUIT ignored however it was started.
ignored_signal_mask=$(awk '/^SigIgn:/ { print $2 }' /proc/self/status) ||
    cannot_run "could not read the inherited signal dispositions from /proc/self/status"
[[ $ignored_signal_mask =~ ^[0-9a-fA-F]+$ ]] ||
    cannot_run "this shell's SigIgn mask is unreadable: '$ignored_signal_mask'"
if (( 16#$ignored_signal_mask & SIGINT_AND_SIGQUIT_BITS )); then
    cannot_run "started with SIGINT or SIGQUIT ignored: the disposition rows would compare two ignored masks (run the table in the foreground)"
fi

# --- the table's own environment ----------------------------------------------
# unset_seams — unsets every CHECKS_TEST_* seam and every STUB_* stub switch in
# this shell, so none steers a row that did not set it.
unset_seams() {
    local seam_name
    while IFS= read -r seam_name; do
        unset "$seam_name"
    done < <(compgen -v CHECKS_TEST_; compgen -v STUB_)
}
# Nothing the caller exported may steer a row: every seam is set by the row
# that wants it, and no inherited admission makes a call look nested.
unset_seams
unset CHECKS_ADMITTED
# MEMORY_DIR is the folder newroot removes: one the caller exported is not the
# table's, and must neither be removed nor reach a row.
unset MEMORY_DIR
# 022, so a runtime directory made without an explicit mode would read 755 and
# the 0700 row could tell the difference.
umask 022

T="$(mktemp -d)" || cannot_run "mktemp"
# stop_descendants PARENT_PID — stops every process below PARENT_PID with
# SIGSTOP, from the top down, and adds each to STOPPED_DESCENDANT_PIDS. A stopped
# process can start no other, and is not reparented out of reach while the ones
# below it are looked up.
stop_descendants() {
    local child_pid
    local -a child_pids
    # Through exec, the process substitution is pgrep itself, which never lists itself.
    mapfile -t child_pids < <(exec pgrep -P "$1")
    for child_pid in "${child_pids[@]}"; do
        kill -STOP "$child_pid" 2>/dev/null || continue
        STOPPED_DESCENDANT_PIDS+=("$child_pid")
        stop_descendants "$child_pid"
    done
}
# kill_table_group_members GROUP_ID — kills each member of process group
# GROUP_ID whose environment names a root of this table. A group's number can be
# reused once its own members are gone: a member that names no root of this
# table is another program's, and is never signalled. A GROUP_ID that is not a
# group number (0 would be the table's own group) signals nothing.
kill_table_group_members() {
    local group_id=$1 member_pid
    [[ $group_id =~ ^[1-9][0-9]*$ ]] || return 0
    for member_pid in $(pgrep -g "$group_id"); do
        grep -q -z -F "CHECKS_TEST_ROOT=$T/" "/proc/$member_pid/environ" 2>/dev/null &&
            kill -KILL "$member_pid" 2>/dev/null
    done
    return 0
}
# kill_stub_groups — kills what is left in each group named in a stub_group file
# under the table's folder. The stub starts a run's inner stage in a session of
# its own, so what the run leaves there is reparented out of the table's tree.
kill_stub_groups() {
    local stub_group_path group_id
    while IFS= read -r -d '' stub_group_path; do
        read -r group_id <"$stub_group_path" 2>/dev/null || continue
        kill_table_group_members "$group_id"
    done < <(find "$T" -name stub_group -type f -print0 2>/dev/null)
}
# A run record's name, and the lines of one that say its run is in place and
# name its child, as lib/records.sh writes them. Written down here, not read from
# the module, so that the table's way out does not hang on a module it loads later.
readonly TABLE_RUN_RECORD_NAME_PATTERN='^[0-9]+-[0-9]+$'
readonly TABLE_RUN_RECORD_IN_PLACE_LINE='in_place=1'
readonly TABLE_RUN_RECORD_CHILD_KEY='child_pid='
# kill_in_place_groups FOLDER — kills what is left in the process group of each
# run in place whose run record is under FOLDER. A run in place leads a process
# group of its own, its id the child's pid (lib/run.sh), and its record names
# that pid. A checks stopped while it ran leaves its record, and what its command
# left in the group is reparented out of the table's tree, where stop_descendants
# cannot reach it. A record that cannot be read, or names no child, is passed by.
kill_in_place_groups() {
    local record_path record_line is_in_place child_pid
    while IFS= read -r -d '' record_path; do
        [[ ${record_path##*/} =~ $TABLE_RUN_RECORD_NAME_PATTERN ]] || continue
        is_in_place=0 child_pid=''
        while IFS= read -r record_line; do
            case $record_line in
                "$TABLE_RUN_RECORD_IN_PLACE_LINE") is_in_place=1 ;;
                "$TABLE_RUN_RECORD_CHILD_KEY"*) child_pid=${record_line#"$TABLE_RUN_RECORD_CHILD_KEY"} ;;
            esac
        # stderr first, so that a record removed since find listed it says nothing.
        done 2>/dev/null <"$record_path"
        (( is_in_place )) && kill_table_group_members "$child_pid"
    done < <(find "$1" -path '*/runs/*' -type f -print0 2>/dev/null)
    return 0
}
# Kills what a row started and left behind, then removes the temp dir: every
# process below the table, so that a table stopped midway leaves no holder or
# waiter running; what runs under test left in the stub's groups, and in the
# groups of runs in place whose checks was stopped; and the group of the call
# start_checks_job started last, or of the stopped call's row.
cleanup_table() {
    STOPPED_DESCENDANT_PIDS=()
    stop_descendants "$$"
    if (( ${#STOPPED_DESCENDANT_PIDS[@]} > 0 )); then
        kill -KILL "${STOPPED_DESCENDANT_PIDS[@]}" 2>/dev/null
    fi
    kill_stub_groups
    kill_in_place_groups "$T"
    if [[ -n ${checks_pid-} ]] && kill -0 -- "-$checks_pid" 2>/dev/null; then
        kill -KILL -- "-$checks_pid"
    fi
    rm -rf "$T"
}
trap cleanup_table EXIT

# The modules the label and journal rows call in this shell. A missing module is
# a wrong tree, not a table that could not run, so its rows fail as ✗ rows.
# shellcheck source=SCRIPTDIR/../lib/config.sh
source "$CHECKS_LIB_DIR/config.sh"
# shellcheck source=SCRIPTDIR/../lib/journal.sh
source "$CHECKS_LIB_DIR/journal.sh"
# shellcheck source=SCRIPTDIR/../lib/words.sh
source "$CHECKS_LIB_DIR/words.sh"
# shellcheck source=SCRIPTDIR/../lib/queue.sh
source "$CHECKS_LIB_DIR/queue.sh"
# shellcheck source=SCRIPTDIR/../lib/windows.sh
source "$CHECKS_LIB_DIR/windows.sh"
# shellcheck source=SCRIPTDIR/../lib/needs.sh
source "$CHECKS_LIB_DIR/needs.sh"
# shellcheck source=SCRIPTDIR/../lib/records.sh
source "$CHECKS_LIB_DIR/records.sh"
# shellcheck source=SCRIPTDIR/../lib/starvation.sh
source "$CHECKS_LIB_DIR/starvation.sh"

# --- the harness: reused by every section -------------------------------------
# The values the slice fixture holds are written down here, not read from the
# command's config.sh, so that a changed setting fails a row instead of moving
# the fixture with it. The kernel reports memory limits in bytes.
readonly EXPECTED_SLICE_CPU_WEIGHT=20
readonly EXPECTED_SLICE_MEMORY_HIGH_BYTES=6442450944       # MemoryHigh=6G
readonly EXPECTED_SLICE_MEMORY_MAX_BYTES=8589934592        # MemoryMax=8G
readonly EXPECTED_SLICE_MEMORY_SWAP_MAX_BYTES=2147483648   # MemorySwapMax=2G
# Above the floor plus the largest need (2048 + 8192), so memory blocks no row
# that does not set it.
readonly DEFAULT_AVAILABLE_MIB=16384
readonly FIXTURE_MEMORY_TOTAL_MIB=32768
readonly KIB_PER_MIB=1024
readonly WAIT_FOR_POLL_S=0.05
readonly MICROSECONDS_PER_SECOND=1000000
# A call that returns later than this waited on something it should not have
# (a timer, an orphan holding its output); every such call returns at once.
readonly FAST_CALL_LIMIT_S=10
# The journal's columns, in order (docs/design.md, "Observability"), written down here for
# the same reason as the slice values.
readonly EXPECTED_JOURNAL_COLUMNS=(time event kind label checkout pid need_mib waited_s reason exit
                                   contained run_s peak_mib leftovers detail repository)

# newroot — a fresh CHECKS_TEST_ROOT, exported as ROOT and CHECKS_TEST_ROOT.
# It holds runtime/ (the XDG_RUNTIME_DIR the command makes checks/ in, 0700 as
# /run/user/UID is), state/ (the journal's directory) and windows.d/; cgroup/ as
# the user manager's cgroup directory, with checks.slice/ (cgroup.events
# `populated 0`, memory.events `oom_kill 0`, cpu.weight, memory.high,
# memory.max and memory.swap.max at the expected values, and memory.current,
# memory.swap.current and the shmem of memory.stat at 0 until set_slice_use or
# set_slice_held changes them) and app.slice/
# (cgroup.events `populated 1`, memory.events `oom_kill 0`); meminfo, its
# MemAvailable at DEFAULT_AVAILABLE_MIB until set_available_mib changes it; and
# self_cgroup, naming a scope in app.slice as a session's would. It first
# unsets every seam and stub switch an earlier row set (unset_seams), so a
# forgotten one cannot steer this root's rows; then it exports the path seams,
# pointing at these files, and the systemd-run and systemctl seams, pointing at
# the stubs (which log to stub.log under the root). It also removes the table's
# per-row markers $T/ran and $T/out, and the files the last row that left
# files in memory wrote (MEMORY_DIR, left_root).
newroot() {
    unset_seams
    # A row that leaves files in memory writes them for real, up to 270 MiB:
    # they go now, so that the rows' files do not add up while the table runs.
    # Only a folder of the table's own, under $T, is removed.
    if [[ -n ${MEMORY_DIR-} ]]; then
        [[ $MEMORY_DIR == "$T"/* ]] || cannot_run "MEMORY_DIR is not under the table's folder: $MEMORY_DIR"
        rm -rf -- "$MEMORY_DIR" || cannot_run "removing $MEMORY_DIR"
        MEMORY_DIR=''
    fi
    ROOT="$(mktemp -d "$T/root.XXXXXX")" || cannot_run "mktemp for a test root"
    local slice_dir="$ROOT/cgroup/checks.slice"
    local app_slice_dir="$ROOT/cgroup/app.slice"
    mkdir -m 0700 "$ROOT/runtime" || cannot_run "making $ROOT/runtime"
    mkdir "$ROOT/state" "$ROOT/windows.d" "$ROOT/cgroup" "$slice_dir" "$app_slice_dir" ||
        cannot_run "making the directories of $ROOT"
    {
        printf 'populated 0\n' >"$slice_dir/cgroup.events" &&
        printf 'oom_kill 0\n' >"$slice_dir/memory.events" &&
        printf '%s\n' "$EXPECTED_SLICE_CPU_WEIGHT" >"$slice_dir/cpu.weight" &&
        printf '%s\n' "$EXPECTED_SLICE_MEMORY_HIGH_BYTES" >"$slice_dir/memory.high" &&
        printf '%s\n' "$EXPECTED_SLICE_MEMORY_MAX_BYTES" >"$slice_dir/memory.max" &&
        printf '%s\n' "$EXPECTED_SLICE_MEMORY_SWAP_MAX_BYTES" >"$slice_dir/memory.swap.max" &&
        printf '0\n' >"$slice_dir/memory.current" &&
        printf '0\n' >"$slice_dir/memory.swap.current" &&
        printf 'shmem 0\n' >"$slice_dir/memory.stat" &&
        printf 'populated 1\n' >"$app_slice_dir/cgroup.events" &&
        printf 'oom_kill 0\n' >"$app_slice_dir/memory.events"
    } || cannot_run "writing the cgroup fixture under $ROOT"
    local session_scope="/user.slice/user-$UID.slice/user@$UID.service/app.slice/test-checks.scope"
    printf '0::%s\n' "$session_scope" >"$ROOT/self_cgroup" || cannot_run "writing $ROOT/self_cgroup"
    export CHECKS_TEST_ROOT="$ROOT"
    export CHECKS_TEST_USER_CGROUP_DIR="$ROOT/cgroup"
    export CHECKS_TEST_MEMINFO="$ROOT/meminfo"
    export CHECKS_TEST_SELF_CGROUP="$ROOT/self_cgroup"
    export CHECKS_TEST_SYSTEMD_RUN="$SYSTEMD_RUN_STUB"
    export CHECKS_TEST_SYSTEMCTL="$SYSTEMCTL_STUB"
    set_available_mib "$DEFAULT_AVAILABLE_MIB"
    rm -f "$T/ran" "$T/out"
}

# set_available_mib N — rewrites the root's meminfo so MemAvailable reads N MiB.
set_available_mib() {
    local available_mib=$1
    {
        printf 'MemTotal:       %d kB\n' "$(( FIXTURE_MEMORY_TOTAL_MIB * KIB_PER_MIB ))"
        printf 'MemAvailable:   %d kB\n' "$(( available_mib * KIB_PER_MIB ))"
    } >"$ROOT/meminfo" || cannot_run "writing $ROOT/meminfo"
}

# run_checks ARGS... — runs `checks ARGS...` under the current root with
# CHECKS_ADMITTED unset, its stdout and stderr to $T/out; prints its exit status.
run_checks() {
    env -u CHECKS_ADMITTED "$CHECKS_COMMAND" "$@" >"$T/out" 2>&1
    printf '%s' "$?"
}

# journal_column_number NAME — prints the 1-based number of the journal column
# NAME in EXPECTED_JOURNAL_COLUMNS, or 0 when there is none.
journal_column_number() {
    local column_name=$1 column_number=0 i
    for i in "${!EXPECTED_JOURNAL_COLUMNS[@]}"; do
        [[ ${EXPECTED_JOURNAL_COLUMNS[i]} == "$column_name" ]] && column_number=$(( i + 1 ))
    done
    printf '%d' "$column_number"
}

# journal_field NAME — prints column NAME of the journal's last line under the
# current root; `no-journal` when there is no journal to read. An unknown NAME
# is a harness fault: it prints `no-such-column:NAME`, which no row expects (a
# row expecting an empty field must not pass on a misspelt column), and
# cannot_run records it, so the table exits 2.
journal_field() {
    local column_name=$1 column_number
    column_number=$(journal_column_number "$column_name")
    if (( column_number == 0 )); then
        printf 'no-such-column:%s' "$column_name"
        cannot_run "journal_field: no journal column named '$column_name'"
    fi
    local journal_file="$ROOT/state/journal.tsv"
    [[ -r $journal_file ]] || { printf 'no-journal'; return; }
    tail -n 1 "$journal_file" | cut -f "$column_number"
}

# out_has [--] NEEDLE — prints 1 when $T/out contains NEEDLE as a fixed string,
# else 0; `unreadable` when there is no $T/out to search. A leading `--` ends
# the options, for a needle that starts with a dash.
out_has() {
    [[ ${1-} == -- ]] && shift
    grep -qF -- "$1" "$T/out"
    case $? in
        0) printf 1 ;;
        1) printf 0 ;;
        *) printf unreadable ;;
    esac
}

# count_alive FILE — prints how many of the pids listed in FILE, one per line,
# are still alive (a zombie is not); `unreadable` when FILE cannot be read and
# `not-a-pid` for a line that is not one, so a row whose command never wrote
# its pids cannot read as "none left".
count_alive() {
    local pid_file=$1 pid alive_count=0 state_line
    [[ -r $pid_file ]] || { printf 'unreadable'; return; }
    while IFS= read -r pid; do
        [[ -z $pid ]] && continue
        [[ $pid =~ ^[0-9]+$ ]] || { printf 'not-a-pid'; return; }
        state_line=$(cat "/proc/$pid/stat" 2>/dev/null) || continue
        # The state is the first field after the command name's closing paren.
        state_line=${state_line##*) }
        [[ ${state_line%% *} == Z ]] || alive_count=$(( alive_count + 1 ))
    done <"$pid_file"
    printf '%s' "$alive_count"
}
# pid_file_names_none_alive FILE — succeeds when FILE names at least one pid and
# none of them is alive, for wait_for.
pid_file_names_none_alive() {
    [[ -s $1 && $(count_alive "$1") == 0 ]]
}
# stop_pid_file_processes FILE — kills each pid listed in FILE, a row's own
# leftovers once its check has read them. A FILE that cannot be read stops nothing.
stop_pid_file_processes() {
    local pid
    [[ -r $1 ]] || return 0
    while IFS= read -r pid; do
        [[ $pid =~ ^[1-9][0-9]*$ ]] && kill -KILL "$pid" 2>/dev/null
    done <"$1"
    return 0
}

# start_checks_job ARGS... — starts `checks ARGS...` itself (not run_checks) as a
# background job, and guarantees:
#   * the global checks_pid is both the job's pid and its process group: `set -m`
#     is on only while the job starts, so the job leads a group of its own and
#     the table runs every later row without job control;
#   * CHECKS_ADMITTED is unset in it;
#   * its stdout is a process substitution whose reader writes $T/eof when it
#     reads end of file, that is once every writer of the pipe has closed it.
#     Deliberately: bash also leaves that pipe open on fd 63 in the job, as it
#     does for a real caller writing through >(…), and that is what lets a row
#     test that a timer closes every inherited descriptor. Never swap it for a
#     FIFO or a plain pipe. The reader is a child of the job, in its group;
#   * $T/eof is removed first, so a stale one cannot answer for this job;
#   * its stdin is /dev/null: a job in a background group of its own that read
#     the terminal would be stopped by SIGTTIN;
#   * its stderr goes to $T/job_err, so nothing it prints lands among the rows;
#   * it is disowned, so killing it later prints no job notice into the table.
start_checks_job() {
    rm -f "$T/eof"
    set -m
    env -u CHECKS_ADMITTED "$CHECKS_COMMAND" "$@" </dev/null > >(cat >/dev/null; : >"$T/eof") 2>"$T/job_err" &
    checks_pid=$!
    set +m
    disown "$checks_pid"
}

# seconds_to_microseconds SECONDS — prints SECONDS (whole or decimal) in µs; a
# malformed value is a harness fault: exit 2.
seconds_to_microseconds() {
    local seconds=$1
    [[ $seconds =~ ^([0-9]+)(\.([0-9]{1,6}))?$ ]] ||
        cannot_run "not a number of seconds: '$seconds'"
    local whole=${BASH_REMATCH[1]} fraction=${BASH_REMATCH[3]}000000
    printf '%d' "$(( 10#$whole * MICROSECONDS_PER_SECOND + 10#${fraction:0:6} ))"
}

# wait_for TIMEOUT_S COMMAND... — polls COMMAND, its output discarded, every
# WAIT_FOR_POLL_S until it succeeds (returns 0); returns 1 once TIMEOUT_S passes.
# A malformed TIMEOUT_S is a harness fault (cannot_run records it; exit 2).
wait_for() {
    local timeout_us now_us deadline_us
    timeout_us=$(seconds_to_microseconds "$1") || exit 2
    shift
    now_us=${EPOCHREALTIME/[.,]/}
    deadline_us=$(( now_us + timeout_us ))
    until "$@" >/dev/null 2>&1; do
        (( ${EPOCHREALTIME/[.,]/} >= deadline_us )) && return 1
        sleep "$WAIT_FOR_POLL_S"
    done
}

# sleep_children_are N — succeeds when the job checks_pid has exactly N `sleep`
# children. pgrep -c exits 0 at one match or more, so wait_for cannot take it
# alone: the count it prints is compared with N here.
sleep_children_are() {
    local expected_count=$1 sleep_child_count
    sleep_child_count=$(pgrep -P "$checks_pid" -x sleep -c)
    [[ $sleep_child_count == "$expected_count" ]]
}

# run_checks_stdout ARGS... — runs `checks ARGS...` under the current root with
# CHECKS_ADMITTED unset, its stdin and stdout this function's own (a row pipes
# into it, and captures what the command printed), its stderr to $T/out. Its
# status is the call's.
run_checks_stdout() {
    env -u CHECKS_ADMITTED "$CHECKS_COMMAND" "$@" 2>"$T/out"
}

# run_checks_stdin_closed ARGS... — as run_checks, but with the call's stdin
# closed, as a wrapper's `<&-` leaves it. bash runs the command, never env or
# the command's own #! line: uutils env is a Rust program, and Rust's runtime
# opens /dev/null on a closed descriptor 0 before main, so through it checks
# would never see its stdin closed. Prints the call's exit status.
run_checks_stdin_closed() {
    ( unset CHECKS_ADMITTED; exec bash "$CHECKS_COMMAND" "$@" <&- >"$T/out" 2>&1 )
    printf '%s' "$?"
}

# journal_has WORD | KEY=VALUE — prints 1 when any line of the current root's
# journal has the event WORD, or the value VALUE in its column KEY; else 0, and
# `no-journal` when there is no journal to read. An unknown KEY is a harness
# fault, as in journal_field.
journal_has() {
    local wanted=$1 column_name=event wanted_value=$1 column_number
    if [[ $wanted == *=* ]]; then
        column_name=${wanted%%=*}
        wanted_value=${wanted#*=}
    fi
    column_number=$(journal_column_number "$column_name")
    if (( column_number == 0 )); then
        printf 'no-such-column:%s' "$column_name"
        cannot_run "journal_has: no journal column named '$column_name'"
    fi
    local journal_file="$ROOT/state/journal.tsv"
    [[ -r $journal_file ]] || { printf 'no-journal'; return; }
    # -v reads backslash escapes; no value a row looks for holds a backslash.
    awk -F'\t' -v column="$column_number" -v value="$wanted_value" \
        '$column == value { found = 1 } END { print (found ? 1 : 0) }' "$journal_file"
}

# seconds_taken COMMAND... — runs COMMAND with its stdout read to the end
# through a pipe, so the time counts until every writer of the output has
# closed it, not only until COMMAND exits. Prints `fast` when that took less
# than FAST_CALL_LIMIT_S, else `slow:<whole seconds>s`.
seconds_taken() {
    local start_us elapsed_us
    start_us=${EPOCHREALTIME/[.,]/}
    "$@" | cat >/dev/null
    elapsed_us=$(( ${EPOCHREALTIME/[.,]/} - start_us ))
    if (( elapsed_us < FAST_CALL_LIMIT_S * MICROSECONDS_PER_SECOND )); then
        printf fast
    else
        printf 'slow:%ds' "$(( elapsed_us / MICROSECONDS_PER_SECOND ))"
    fi
}

# spans_overlap FILE — reads the "START END" lines record-span appends to FILE
# ($EPOCHREALTIME values). Prints `no` when there are exactly two and they do
# not intersect, `yes` when they do; `unreadable`, `malformed` or `spans:N`
# when FILE cannot be read, holds a line that is not two times, or holds another
# number of spans, so a row whose calls did not both run cannot pass.
spans_overlap() {
    local span_file=$1 span_start span_end
    local -a span_starts_us=() span_ends_us=()
    [[ -r $span_file ]] || { printf unreadable; return; }
    while read -r span_start span_end; do
        span_start=${span_start/[.,]/} span_end=${span_end/[.,]/}
        [[ $span_start =~ ^[0-9]+$ && $span_end =~ ^[0-9]+$ ]] || { printf malformed; return; }
        span_starts_us+=("$span_start") span_ends_us+=("$span_end")
    done <"$span_file"
    (( ${#span_starts_us[@]} == 2 )) || { printf 'spans:%d' "${#span_starts_us[@]}"; return; }
    if (( span_ends_us[0] <= span_starts_us[1] || span_ends_us[1] <= span_starts_us[0] )); then
        printf no
    else
        printf yes
    fi
}

# write_harness_command NAME — writes stdin to the executable $T/bin/NAME and
# prints its path: a command the rows give checks to run.
write_harness_command() {
    local command_path="$T/bin/$1"
    mkdir -p "$T/bin" || cannot_run "making $T/bin"
    if ! cat >"$command_path" || ! chmod +x "$command_path"; then
        cannot_run "writing $command_path"
    fi
    printf '%s' "$command_path"
}

# record-span FILE — appends one line "START END" to FILE: $EPOCHREALTIME as it
# starts and as it ends, SPAN_HOLD_S apart, so two runs that overlap show it.
RECORD_SPAN=$(write_harness_command record-span <<'COMMAND'
#!/usr/bin/env bash
readonly SPAN_HOLD_S=0.3
span_start=$EPOCHREALTIME
sleep "$SPAN_HOLD_S"
printf '%s %s\n' "$span_start" "$EPOCHREALTIME" >>"$1"
COMMAND
)
# note-term TERM_FILE READY_FILE — writes `yes` to TERM_FILE and exits 0 when
# SIGTERM reaches it, touches READY_FILE once that trap is set, and meanwhile
# waits on a sleep of its own, in its process group.
NOTE_TERM=$(write_harness_command note-term <<'COMMAND'
#!/usr/bin/env bash
readonly WAIT_FOR_TERM_S=30
trap 'printf yes >"$1"; exit 0' TERM
: >"$2"
sleep "$WAIT_FOR_TERM_S" &
wait
COMMAND
)

# print-admission — prints its CHECKS_ADMITTED on one line, then pid:PID:START
# from fields 1 and 22 of its own /proc stat on the next: the pair a nested
# call compares. Its name holds no space, so awk's fields are stat's.
PRINT_ADMISSION=$(write_harness_command print-admission <<'COMMAND'
#!/usr/bin/env bash
own_pid_and_start=$(awk '{ printf "pid:%s:%s", $1, $22 }' "/proc/$$/stat")
printf '%s\n%s\n' "${CHECKS_ADMITTED-}" "$own_pid_and_start"
COMMAND
)

# --- the stubs of systemd-run and systemctl -----------------------------------
# newroot points CHECKS_TEST_SYSTEMD_RUN and CHECKS_TEST_SYSTEMCTL at these, so
# every call through a scope runs against them, under the row's root. They
# model what the outer stage reads: the scope's cgroup directory in its slice
# (cgroup.events, memory.peak, memory.pressure, cgroup.procs), the slice's memory.events, and
# SELF_CGROUP for the inner stage. A scope's processes are modelled by a
# process group (the inner stage starts under setsid), named in the scope's
# stub_group. Every place that sees that group empty sets the scope's
# cgroup.events to `populated 0` there and then, and the slice's when no other
# scope in it is populated, as the kernel does. Switches, read from
# the row's environment: STUB_SCOPE_FAIL, STUB_BREAK_INNER, STUB_RECORD_FORMAT,
# STUB_WRONG_SLICE, STUB_OOM_KILL, STUB_SIGKILL, STUB_STOP_DELAY_S,
# STUB_FULL_AVG60, STUB_RUN_SWAP_BYTES, STUB_STOP_FAIL.
#
# scope-stub-lib.sh — what both stubs share: the log, finding a scope by its
# unit, a group's emptiness, and marking a scope emptied.
write_harness_command scope-stub-lib.sh >/dev/null <<'STUB'
# shellcheck shell=bash
# The log both stubs append their arguments to, one call per line.
readonly STUB_LOG="$CHECKS_TEST_ROOT/stub.log"
# The slice whose cgroup.events a scope's populated state is mirrored to.
readonly STUB_HEAVY_SLICE_NAME=${CHECKS_TEST_SLICE_NAME:-checks.slice}
readonly STUB_POLL_S=0.05
readonly POPULATED_LINE='populated 1'
readonly EMPTIED_LINE='populated 0'

# stub_log WORD... — appends one line to the log: the words, space-separated.
stub_log() {
    printf '%s\n' "$*" >>"$STUB_LOG"
}

# stub_scope_dir UNIT — prints the directory of the scope UNIT, in whichever
# slice it is; returns 1 when there is none.
stub_scope_dir() {
    local candidate_dir
    for candidate_dir in "$CHECKS_TEST_USER_CGROUP_DIR"/*/"$1"; do
        if [[ -d $candidate_dir ]]; then
            printf '%s' "$candidate_dir"
            return 0
        fi
    done
    return 1
}

# stub_group_is_empty GROUP — succeeds when no process is left in the process
# group GROUP. kill's "No such process" is that answer, not a fault.
stub_group_is_empty() {
    ! kill -0 -- "-$1" 2>/dev/null
}

# stub_wait_group_empty GROUP SECONDS — polls until GROUP is empty; returns 1
# when SECONDS pass first.
stub_wait_group_empty() {
    local deadline_s=$(( EPOCHSECONDS + $2 ))
    until stub_group_is_empty "$1"; do
        (( EPOCHSECONDS < deadline_s )) || return 1
        sleep "$STUB_POLL_S"
    done
}

# stub_mark_scope_emptied SCOPE_DIR — sets the scope's cgroup.events to
# populated 0; and the slice's, when the slice is the heavy one and no other
# scope in it still reads populated 1.
stub_mark_scope_emptied() {
    local scope_dir=$1 slice_dir=${1%/*} other_events_path
    printf '%s\n' "$EMPTIED_LINE" >"$scope_dir/cgroup.events"
    [[ ${slice_dir##*/} == "$STUB_HEAVY_SLICE_NAME" ]] || return 0
    for other_events_path in "$slice_dir"/*.scope/cgroup.events; do
        [[ -r $other_events_path && $(<"$other_events_path") == "$POPULATED_LINE" ]] && return 0
    done
    printf '%s\n' "$EMPTIED_LINE" >"$slice_dir/cgroup.events"
}
STUB
# systemd-run — the stub of `systemd-run --user --scope …`. It logs its
# arguments. With STUB_SCOPE_FAIL=1 it exits 1 running nothing, as systemd-run
# does when it cannot make the scope. Unless given --expand-environment=no, it
# expands `$` in the command's words as the real one does by default
# (stub_expand_words). Otherwise: STUB_RECORD_FORMAT=N rewrites
# the run record's format, once the outer stage has named the child in it
# (stub_wait_for_record_child), and STUB_BREAK_INNER=1 makes <record>.inner a
# directory, before anything starts. It makes the scope's directory in its
# slice (cgroup.events `populated 1`, memory.peak 536870912, memory.pressure
# with STUB_FULL_AVG60, default 0.00, as its `full avg60` and 99.00 as every
# other average, so a reading of the wrong one shows, memory.swap.current
# STUB_RUN_SWAP_BYTES, default 0, cgroup.procs empty), points SELF_CGROUP at it (at background.slice instead with
# STUB_WRONG_SLICE=1), and marks the heavy slice populated. It starts the inner
# stage as its child, under setsid, with the dispositions and stdin it was
# given, so the rows through it test checks and not the stub, and writes that
# child's pid, the group, to the scope's stub_group. A watcher, under setsid
# with every descriptor closed (outside the caller's group, as systemd is),
# marks the scope emptied once the child and its group are gone; with
# STUB_OOM_KILL=1 it adds 1 to the slice's oom_kill and SIGKILLs the group once
# <record>.inner holds `started`, and with STUB_SIGKILL=1 it SIGKILLs it
# without counting. The stub waits for the child, writes cgroup.procs once,
# from the group's members then, and exits with the child's status (128 + the
# signal for a killed child).
SYSTEMD_RUN_STUB=$(write_harness_command systemd-run <<'STUB'
#!/usr/bin/env bash
set -u
# shellcheck source=/dev/null
source "${BASH_SOURCE[0]%/*}/scope-stub-lib.sh" || exit 2
readonly STUB_MEMORY_PEAK_BYTES=536870912
readonly STUB_OTHER_AVERAGE=99.00
readonly MISPLACED_SLICE_NAME=background.slice
# A watcher outliving this has lost its run: it gives up.
readonly WATCH_LIMIT_S=120
readonly WATCH_MODE=--stub-watch
# How long the stub waits for the outer stage to name its child in the record,
# and how often it looks.
readonly RECORD_CHILD_WAIT_S=10
readonly RECORD_CHILD_POLL_S=0.01

# stub_inner_has_started RECORD — succeeds when RECORD.inner holds `started`.
stub_inner_has_started() {
    local inner_line
    [[ -f $1.inner && -r $1.inner ]] || return 1
    while IFS= read -r inner_line; do
        [[ $inner_line == started=* ]] && return 0
    done <"$1.inner"
    return 1
}

# stub_expand_words WORD... — sets EXPANDED_WORDS to the WORDs as systemd-run
# expands them unless told --expand-environment=no (systemd.service(5),
# "Command lines"; measured on systemd 259): `$$` is a `$`, and `${NAME}`
# NAME's value, anywhere in a word; a word that is `$NAME` alone is NAME's
# value split at whitespace, so an unset NAME removes the word; any other `$`
# stays.
stub_expand_words() {
    local word expanded_word
    local whole_word_pattern='^[$]([A-Za-z_][A-Za-z0-9_]*)$'
    local braced_name_pattern='^[$][{]([A-Za-z_][A-Za-z0-9_]*)[}]'
    local -a split_words
    EXPANDED_WORDS=()
    for word in "$@"; do
        if [[ $word =~ $whole_word_pattern ]]; then
            read -ra split_words <<<"${!BASH_REMATCH[1]-}"
            EXPANDED_WORDS+=("${split_words[@]}")
            continue
        fi
        expanded_word=''
        while [[ -n $word ]]; do
            if [[ $word == '$$'* ]]; then
                expanded_word+='$'
                word=${word:2}
            elif [[ $word =~ $braced_name_pattern ]]; then
                expanded_word+=${!BASH_REMATCH[1]-}
                word=${word:${#BASH_REMATCH[0]}}
            else
                expanded_word+=${word:0:1}
                word=${word:1}
            fi
        done
        EXPANDED_WORDS+=("$expanded_word")
    done
}

# stub_count_oom_kill SLICE_DIR — adds 1 to the oom_kill of SLICE_DIR's
# memory.events.
stub_count_oom_kill() {
    local events_path="$1/memory.events" event_key event_value kill_count=0
    while read -r event_key event_value; do
        [[ $event_key == oom_kill ]] && kill_count=$event_value
    done <"$events_path"
    printf 'oom_kill %d\n' "$(( kill_count + 1 ))" >"$events_path"
}

# stub_watch SCOPE_DIR GROUP RECORD — the watcher (see above). Closes every
# descriptor above 2 it inherited first, so no caller's pipe waits on it.
stub_watch() {
    local scope_dir=$1 group=$2 record_path=$3 has_killed=0
    local inherited_fd_path inherited_fd
    for inherited_fd_path in /proc/self/fd/*; do
        inherited_fd=${inherited_fd_path##*/}
        (( inherited_fd > 2 )) && exec {inherited_fd}>&-
    done
    local deadline_s=$(( EPOCHSECONDS + WATCH_LIMIT_S ))
    while [[ -d $scope_dir ]] && (( EPOCHSECONDS < deadline_s )); do
        if (( ! has_killed )) && [[ ${STUB_OOM_KILL-} == 1 || ${STUB_SIGKILL-} == 1 ]] &&
           stub_inner_has_started "$record_path"; then
            [[ ${STUB_OOM_KILL-} == 1 ]] && stub_count_oom_kill "${scope_dir%/*}"
            kill -KILL -- "-$group"
            has_killed=1
        fi
        if ! kill -0 "$group" 2>/dev/null && stub_group_is_empty "$group"; then
            # The stub or the systemctl stub may have seen it first.
            [[ $(<"$scope_dir/cgroup.events") == "$POPULATED_LINE" ]] && stub_mark_scope_emptied "$scope_dir"
            return 0
        fi
        sleep "$STUB_POLL_S"
    done
}

if [[ ${1-} == "$WATCH_MODE" ]]; then
    shift
    stub_watch "$@"
    exit 0
fi

stub_log "${0##*/}" "$@"
if [[ ${STUB_SCOPE_FAIL-} == 1 ]]; then
    printf 'Failed to start transient scope unit: the stub was told to fail (STUB_SCOPE_FAIL=1)\n' >&2
    exit 1
fi
slice_name='' unit_name='' expands_environment=1
while (( $# > 0 )); do
    case $1 in
        --) shift; break ;;
        --slice=*) slice_name=${1#--slice=} ;;
        --unit=*) unit_name=${1#--unit=} ;;
        --expand-environment=no) expands_environment=0 ;;
        -p) shift ;;
    esac
    shift
done
if (( expands_environment )); then
    stub_expand_words "$@"
    set -- "${EXPANDED_WORDS[@]}"
fi
record_path='' previous_word=''
for command_word in "$@"; do
    if [[ $previous_word == --in-scope ]]; then
        record_path=$command_word
        break
    fi
    previous_word=$command_word
done
if [[ -z $slice_name || -z $unit_name || -z $record_path ]]; then
    printf 'systemd-run stub: no --slice, --unit or --in-scope RECORD in its arguments\n' >&2
    exit 1
fi

# stub_wait_for_record_child RECORD — waits, up to RECORD_CHILD_WAIT_S, until
# RECORD names the child: the outer stage writes that as this stub starts, by
# rewriting the whole record from what it read, so a change made to the record
# before then could be undone by it.
stub_wait_for_record_child() {
    local deadline_s=$(( SECONDS + RECORD_CHILD_WAIT_S ))
    until grep -q '^child_pid=' "$1" 2>/dev/null; do
        (( SECONDS < deadline_s )) || return 1
        sleep "$RECORD_CHILD_POLL_S"
    done
}

if [[ -n ${STUB_RECORD_FORMAT-} ]]; then
    stub_wait_for_record_child "$record_path" || exit 2
    if ! awk -v format="$STUB_RECORD_FORMAT" '/^format=/ { print "format=" format; next } { print }' \
            "$record_path" >"$record_path.stub" || ! mv -f -- "$record_path.stub" "$record_path"; then
        exit 2
    fi
fi
if [[ ${STUB_BREAK_INNER-} == 1 ]]; then
    mkdir -- "$record_path.inner" || exit 2
fi

slice_dir="$CHECKS_TEST_USER_CGROUP_DIR/$slice_name"
scope_dir="$slice_dir/$unit_name.scope"
placed_slice_name=$slice_name
[[ ${STUB_WRONG_SLICE-} == 1 ]] && placed_slice_name=$MISPLACED_SLICE_NAME
{
    mkdir -p -- "$scope_dir" &&
    printf '%s\n' "$POPULATED_LINE" >"$scope_dir/cgroup.events" &&
    printf '%s\n' "$STUB_MEMORY_PEAK_BYTES" >"$scope_dir/memory.peak" &&
    printf 'some avg10=%s avg60=%s avg300=%s total=1\nfull avg10=%s avg60=%s avg300=%s total=1\n' \
        "$STUB_OTHER_AVERAGE" "$STUB_OTHER_AVERAGE" "$STUB_OTHER_AVERAGE" \
        "$STUB_OTHER_AVERAGE" "${STUB_FULL_AVG60:-0.00}" "$STUB_OTHER_AVERAGE" >"$scope_dir/memory.pressure" &&
    printf '%s\n' "${STUB_RUN_SWAP_BYTES:-0}" >"$scope_dir/memory.swap.current" &&
    : >"$scope_dir/cgroup.procs" &&
    printf '0::/user.slice/user-%s.slice/user@%s.service/%s/%s.scope\n' \
        "$UID" "$UID" "$placed_slice_name" "$unit_name" >"$CHECKS_TEST_SELF_CGROUP"
} || exit 2
if [[ $slice_name == "$STUB_HEAVY_SLICE_NAME" ]]; then
    printf '%s\n' "$POPULATED_LINE" >"$slice_dir/cgroup.events" || exit 2
fi

exec {stdin_fd}<&0
( trap - INT QUIT; exec setsid -- "$@" ) <&"$stdin_fd" &
inner_pid=$!
exec {stdin_fd}<&-
printf '%s\n' "$inner_pid" >"$scope_dir/stub_group"
setsid -- "$0" "$WATCH_MODE" "$scope_dir" "$inner_pid" "$record_path" </dev/null >/dev/null 2>&1 &
wait "$inner_pid"
inner_status=$?
# pgrep exits 1 when the group is empty, and then writes nothing.
pgrep -g "$inner_pid" >"$scope_dir/cgroup.procs"
[[ -s $scope_dir/cgroup.procs ]] || stub_mark_scope_emptied "$scope_dir"
exit "$inner_status"
STUB
)
# systemctl — the stub of `systemctl --user stop UNIT`. It logs its arguments.
# A scope with no directory or no group, or whose group has emptied meanwhile,
# is "not loaded": exit 5, saying so on stderr, as systemd does once --collect
# has removed it. Otherwise it waits STUB_STOP_DELAY_S (default 0), sends
# SIGTERM to the group, SIGKILL after SCOPE_STOP_TIMEOUT_S (10), and returns 0
# once the group is empty, marking the scope emptied. With STUB_STOP_FAIL=1 it
# stops nothing and exits 1, as systemctl does when the manager refuses.
SYSTEMCTL_STUB=$(write_harness_command systemctl <<'STUB'
#!/usr/bin/env bash
set -u
# shellcheck source=/dev/null
source "${BASH_SOURCE[0]%/*}/scope-stub-lib.sh" || exit 2
readonly STOP_TIMEOUT_S=10
readonly KILLED_GONE_TIMEOUT_S=5
readonly NOT_LOADED_STATUS=5

stub_log "${0##*/}" "$@"
if [[ ${1-} != --user || ${2-} != stop || -z ${3-} ]]; then
    printf 'systemctl stub: only "systemctl --user stop UNIT" is modelled\n' >&2
    exit 2
fi
unit_name=$3
if [[ ${STUB_STOP_FAIL-} == 1 ]]; then
    printf 'Failed to stop %s: the stub was told to fail (STUB_STOP_FAIL=1)\n' "$unit_name" >&2
    exit 1
fi
# not_loaded — says the unit is not loaded and exits 5, as systemctl does.
not_loaded() {
    printf 'Failed to stop %s: Unit %s not loaded.\n' "$unit_name" "$unit_name" >&2
    exit "$NOT_LOADED_STATUS"
}
scope_dir=$(stub_scope_dir "$unit_name") || not_loaded
[[ -r $scope_dir/stub_group ]] || not_loaded
group=$(<"$scope_dir/stub_group")
if stub_group_is_empty "$group"; then
    stub_mark_scope_emptied "$scope_dir"
    not_loaded
fi
sleep "${STUB_STOP_DELAY_S:-0}"
kill -TERM -- "-$group" 2>/dev/null
if ! stub_wait_group_empty "$group" "$STOP_TIMEOUT_S"; then
    kill -KILL -- "-$group" 2>/dev/null
    stub_wait_group_empty "$group" "$KILLED_GONE_TIMEOUT_S" || exit 1
fi
stub_mark_scope_emptied "$scope_dir"
exit 0
STUB
)

# ==============================================================================
section "arguments, settings and labels"

newroot
check "no command is a usage error, exit 64" "$(run_checks)" 64
check "an unknown flag is exit 64" "$(run_checks --bogus -- true)" 64
check "a need above 8192 is exit 64, naming the cap, and runs nothing" \
      "$(run_checks --needs-mib 8193 -- touch "$T/ran"):$(out_has 8192):$(test -e "$T/ran"; echo $?)" "64:1:1"
check "a need that is not a number is exit 64" "$(run_checks --needs-mib lots -- true)" 64
check "--help is exit 0 and names --exclusive and --status" \
      "$(run_checks --help):$(out_has -- --exclusive):$(out_has -- --status)" "0:1:1"

# Every later row that runs a command expects a lone call on an empty queue to
# be admitted at once. When it is not (a queue that passes over a fresh ticket,
# say), each of those calls would wait out the real hour, and the table would
# hang instead of failing. This call's wait is bounded, and its failure stops
# the table.
readonly LONE_CALL_POLL_S=0.2
readonly LONE_CALL_MAX_WAIT_S=2
newroot
lone_call_status=$(CHECKS_TEST_POLL_S=$LONE_CALL_POLL_S CHECKS_TEST_MAX_WAIT_S=$LONE_CALL_MAX_WAIT_S \
                   run_checks -- touch "$T/ran")
check "a lone call on an empty queue is admitted at once" \
      "$lone_call_status:$(test -e "$T/ran"; echo $?)" "0:0"
[[ $lone_call_status == 0 ]] ||
    stop_table "a lone call was not admitted at once (exit $lone_call_status); every later row would wait an hour"

# The call's own status is part of the row: a check that made the directory and
# then refused it would still leave a 0700 directory behind.
newroot
check "a fresh runtime dir is created 0700" "$(run_checks -- true):$(stat -c %a "$ROOT/runtime/checks")" "0:700"

# The table's umask is 022, so a journal directory made without an explicit
# mode would read 755.
newroot
rmdir "$ROOT/state" || cannot_run "removing $ROOT/state"
check "a journal directory checks makes is 0700" "$(run_checks -- true):$(stat -c %a "$ROOT/state")" "0:700"

# The entry's bash version guard, read out of bin/checks and run in a bash
# of its own with BASH_VERSINFO and BASH_VERSION renamed, since this bash's
# own are readonly and cannot claim an older version.
bash_guard_block=$(sed -n -e '/^readonly EARLY_NOT_RUN_STATUS=/p' -e '/^readonly MINIMUM_BASH_MAJOR=/p' \
                          -e '/^bash_supports_checks() {$/,/^fi$/p' "$CHECKS_COMMAND" |
                   sed -e 's/BASH_VERSINFO/FAKE_BASH_VERSINFO/g' -e 's/BASH_VERSION/FAKE_BASH_VERSION/g')
# shellcheck disable=SC2016  # the inner bash expands these
readonly BASH_GUARD_RUNNER='FAKE_BASH_VERSINFO=("$@"); FAKE_BASH_VERSION="$1.$2.$3"; eval "$BASH_GUARD_BLOCK"; printf went-on'
old_bash_output=$(BASH_GUARD_BLOCK=$bash_guard_block bash -c "$BASH_GUARD_RUNNER" _ 5 0 17 2>"$T/out")
old_bash_status=$?
new_bash_output=$(BASH_GUARD_BLOCK=$bash_guard_block bash -c "$BASH_GUARD_RUNNER" _ 5 1 16 2>&1)
check "bash 5.0 is refused at 75, naming its version and 5.1, before anything runs; bash 5.1 goes on" \
      "$old_bash_status:${old_bash_output:-nothing}:$(out_has 'bash 5.0.17 is older than 5.1'):$new_bash_output" \
      "75:nothing:1:went-on"

newroot
mkdir -m 0770 "$ROOT/runtime/checks"
rc=$(run_checks -- true)
check "a group-writable runtime dir is refused, exit 75, and says why" "$rc:$(out_has 'group- or world-writable')" "75:1"

# Without the root: under one, the runtime dir is always
# the root's. HOME and the XDG homes are scratch directories, so nothing the
# call does reaches the real ones.
rm -f "$T/ran"
no_runtime_home="$T/no-runtime-home"
mkdir -p "$no_runtime_home/state" "$no_runtime_home/config"
rc=$(env -u CHECKS_TEST_ROOT -u CHECKS_ADMITTED -u XDG_RUNTIME_DIR \
         HOME="$no_runtime_home" XDG_STATE_HOME="$no_runtime_home/state" \
         XDG_CONFIG_HOME="$no_runtime_home/config" \
         "$CHECKS_COMMAND" -- touch "$T/ran" >"$T/out" 2>&1; echo $?)
check "no XDG_RUNTIME_DIR: exit 75 without running" "$rc:$(test -e "$T/ran"; echo $?)" "75:1"

# In the table's own temp dir, so a file in the caller's directory named like a
# second word (`-u`, `-m`, `abcdefghijklmnopqrstu`) cannot change a label.
cd "$T" || cannot_run "cd $T"
: >"$T/test-x.sh"
check "an assignment never reaches the label" "$(command_label env SECRET=hunter2 make test)" "make test"
check "env's options and every assignment are skipped" "$(command_label env -i A=1 B=2 cargo build)" "cargo build"
check "a flag in word two is dropped" "$(command_label curl -u a:b https://example.invalid)" curl
check "an existing script in word two gives its basename" "$(command_label bash "$T/test-x.sh")" "bash test-x.sh"
check "an interpreter's flag never reaches the label" "$(command_label python3 -m pytest)" pytest
check "a subcommand in word two is kept" "$(command_label npm test)" "npm test"
check "the script npm run starts is kept after it" "$(command_label npm run typecheck)" "npm run typecheck"
# The two words sit on either side of the 20-character limit (21 and 20), so
# moving the limit either way fails one of the rows.
check "a lower-case word two longer than 20 characters is dropped" "$(command_label tool abcdefghijklmnopqrstu)" tool
check "a lower-case word two of exactly 20 characters is kept" "$(command_label tool abcdefghijklmnopqrst)" "tool abcdefghijklmnopqrst"
check "env's -u takes its argument with it" "$(command_label env -u HOME make check)" "make check"
check "env's -C takes its argument with it" "$(command_label env -C /tmp make test)" "make test"
check "after env's -S the label is env" "$(command_label env -S 'make test')" env

# One field carries both a tab and a newline: an unreplaced tab adds a field
# past the last column, and an unreplaced newline leaves "c" and the rest on a
# last line of their own, so either fault fails the row.
newroot
( checks_load_settings && journal_append started label=$'a\tb\nc' )
check "a tab or newline in a journal field becomes a space" \
      "$(tail -n 1 "$ROOT/state/journal.tsv" | awk -F'\t' '{ print NF }'):$(journal_field label)" \
      "${#EXPECTED_JOURNAL_COLUMNS[@]}:a b c"

# ==============================================================================
section "the queue"

# queue_root — a fresh test root with its settings loaded in this shell and its
# queue directory made, so a row can call the queue functions directly.
queue_root() {
    newroot
    checks_load_settings || cannot_run "loading the settings under $ROOT"
    ensure_runtime_dir || cannot_run "making the runtime directory under $ROOT"
}
# plant_ticket NAME PID START_TIME KIND — writes a ticket file named NAME into
# the queue as ticket_create would have, for a row that needs a chosen arrival or
# pid, or a start time that is not the pid's own.
plant_ticket() {
    printf 'pid=%s\nstart_time=%s\nkind=%s\nlabel=planted\nneed_mib=100\nreason=\nsince=0\n' \
        "$2" "$3" "$4" >"$QUEUE_DIR/$1" || cannot_run "planting the ticket $1"
}
# gone_pid — prints the pid of a process that has already exited and been reaped.
gone_pid() {
    local exited_pid
    true & exited_pid=$!
    wait "$exited_pid"
    printf '%s' "$exited_pid"
}
# queue_files_of_pid PID — prints how many files in the queue, tickets and
# half-written ones, end in -PID.
queue_files_of_pid() {
    find "$QUEUE_DIR" -mindepth 1 -name "*-$1" | wc -l | tr -d ' '
}
# ago_epoch SECONDS — prints the epoch second SECONDS before now, for touch -d.
ago_epoch() { printf '%d' "$(( EPOCHSECONDS - $1 ))"; }

OLD_ARRIVAL=1000000000000001
YOUNG_ARRIVAL=1000000000000002
ANY_START_TIME=1
STALE_TICKET_AGE_S=120

queue_root
plant_ticket "$OLD_ARRIVAL-501" 501 "$ANY_START_TIME" heavy
plant_ticket "$YOUNG_ARRIVAL-502" 502 "$ANY_START_TIME" exclusive
check "an exclusive ticket goes before an older heavy one" "$(basename "$(queue_head)")" "$YOUNG_ARRIVAL-502"

queue_root
plant_ticket "$YOUNG_ARRIVAL-501" 501 "$ANY_START_TIME" heavy
plant_ticket "$OLD_ARRIVAL-502" 502 "$ANY_START_TIME" heavy
check "within a kind, the oldest ticket goes first" "$(basename "$(queue_head)")" "$OLD_ARRIVAL-502"

queue_root
plant_ticket "$OLD_ARRIVAL-100" 100 "$ANY_START_TIME" heavy
plant_ticket "$OLD_ARRIVAL-9" 9 "$ANY_START_TIME" heavy
check "two tickets in the same microsecond still order totally (by pid)" "$(basename "$(queue_head)")" "$OLD_ARRIVAL-9"

queue_root
dead_pid=$(gone_pid)
plant_ticket "$OLD_ARRIVAL-$dead_pid" "$dead_pid" "$ANY_START_TIME" heavy
: >"$QUEUE_DIR/.tmp-$dead_pid"
queue_prune_stale
check "a ticket whose pid is gone is pruned (its half-written file too)" "$(queue_files_of_pid "$dead_pid")" 0

queue_root
plant_ticket "$OLD_ARRIVAL-$$" "$$" "$(( $(pid_start_time "$$") + 1 ))" heavy
queue_prune_stale
check "a ticket whose pid was reused (start time differs) is pruned" "$(queue_files_of_pid "$$")" 0

queue_root
live_ticket=$(ticket_create heavy "make test" 300)
queue_prune_stale
check "a live ticket survives pruning" "$(test -e "$live_ticket"; echo $?)" 0

queue_root
plant_ticket "$YOUNG_ARRIVAL-502" 502 "$ANY_START_TIME" heavy
: >"$QUEUE_DIR/.tmp-$$"
touch -d "@$(ago_epoch 1)" "$QUEUE_DIR/.tmp-$$"
check "a half-written ticket is never the head" "$(basename "$(queue_head)")" "$YOUNG_ARRIVAL-502"

queue_root
plant_ticket "$OLD_ARRIVAL-501" 501 "$ANY_START_TIME" heavy
plant_ticket "$YOUNG_ARRIVAL-502" 502 "$ANY_START_TIME" heavy
stalled_ticket="$QUEUE_DIR/$OLD_ARRIVAL-501"
touch -d "@$(ago_epoch "$STALE_TICKET_AGE_S")" "$stalled_ticket"
check "a stalled ticket is passed over but not removed" \
      "$(basename "$(queue_head)"):$(test -e "$stalled_ticket"; echo $?)" "$YOUNG_ARRIVAL-502:0"

# Every waiter runs queue_head every poll, so its cost per ticket is paid
# waiters x tickets times: the mtimes come from one stat, not one per ticket.
queue_root
for planted_pid in 601 602 603 604 605; do
    plant_ticket "$OLD_ARRIVAL-$planted_pid" "$planted_pid" "$ANY_START_TIME" heavy
done
stat_calls_log="$T/stat-calls"
: >"$stat_calls_log"
# A function shadows the stat queue_head runs and counts each call in a file:
# queue_head runs in a $(…) subshell, which a counter variable would not leave.
stat() { printf 'stat\n' >>"$stat_calls_log"; command stat "$@"; }
counted_head=$(basename "$(queue_head)")
unset -f stat
check "queue_head reads the mtimes of five tickets with one stat" \
      "$counted_head:$(wc -l <"$stat_calls_log" | tr -d ' ')" "$OLD_ARRIVAL-601:1"

# The one stat reads every ticket's mtime, not only the first's: a stalled
# exclusive ticket after the first in the glob would otherwise go first.
queue_root
plant_ticket "$OLD_ARRIVAL-501" 501 "$ANY_START_TIME" heavy
plant_ticket "$YOUNG_ARRIVAL-502" 502 "$ANY_START_TIME" exclusive
touch -d "@$(ago_epoch "$STALE_TICKET_AGE_S")" "$QUEUE_DIR/$YOUNG_ARRIVAL-502"
check "a stalled exclusive ticket later in the glob is passed over too" \
      "$(basename "$(queue_head)")" "$OLD_ARRIVAL-501"

# queue_prune_stale and queue_head read each ticket into TICKET_PID,
# TICKET_START_TIME and TICKET_KIND; those are theirs and end with the call.
# Both run in this shell here, not in a $(…), so a leak would show.
queue_root
plant_ticket "$OLD_ARRIVAL-$$" "$$" "$(pid_start_time "$$")" heavy
unset TICKET_PID TICKET_START_TIME TICKET_KIND
queue_prune_stale
queue_head >/dev/null
check "the queue's readers leave no ticket variables behind" \
      "${TICKET_PID-unset}:${TICKET_START_TIME-unset}:${TICKET_KIND-unset}" "unset:unset:unset"

# A comm may hold a newline (a #! script's name becomes its comm), so a start
# time is read from the whole /proc/PID/stat, never its first line. The script
# waits on a FIFO with a builtin, so it has no child to outlive it. The oracle
# reads the stat with $(<…) and takes field 22: index 19 after the last ") ".
newline_named_script="$T/"$') x\nb'
newline_named_fifo="$T/newline-named-fifo"
mkfifo "$newline_named_fifo" || cannot_run "making a FIFO for the newline-named script"
# The script's own "$1" is written literally, for it to expand when it runs.
# shellcheck disable=SC2016
printf '#!/bin/bash\nread -r -t 30 _ <>"$1"\n' >"$newline_named_script" ||
    cannot_run "writing a script whose name holds a newline"
chmod +x "$newline_named_script" || cannot_run "making the newline-named script executable"
"$newline_named_script" "$newline_named_fifo" &
newline_named_pid=$!
comm_is_newline_name() { [[ $(<"/proc/$newline_named_pid/comm") == $') x\nb' ]]; }
wait_for 5 comm_is_newline_name || cannot_run "the newline-named script's comm never read as its name"
newline_named_stat=$(<"/proc/$newline_named_pid/stat")
read -r -a newline_named_fields <<<"${newline_named_stat##*) }"
expected_start_time=${newline_named_fields[19]-}
[[ $expected_start_time =~ ^[0-9]+$ ]] || cannot_run "reading the newline-named script's start time"
read_pid_start_time newline_named_start_time "$newline_named_pid"
kill "$newline_named_pid" 2>/dev/null
wait "$newline_named_pid" 2>/dev/null
check "a process whose name holds a newline still has its start time read" \
      "${newline_named_start_time-}" "$expected_start_time"

# queue_head and --status read a ticket with different readers; for a key
# written twice both take the first line, so they rank the ticket alike.
queue_root
plant_ticket "$OLD_ARRIVAL-501" 501 "$ANY_START_TIME" heavy
printf 'pid=502\nstart_time=%s\nkind=exclusive\nkind=heavy\nlabel=twice\nneed_mib=100\nreason=\nsince=0\n' \
    "$ANY_START_TIME" >"$QUEUE_DIR/$YOUNG_ARRIVAL-502" || cannot_run "planting a ticket with kind twice"
check "a ticket with kind written twice ranks by the first, as ticket_field reads it" \
      "$(basename "$(queue_head)"):$(ticket_field "$QUEUE_DIR/$YOUNG_ARRIVAL-502" kind)" \
      "$YOUNG_ARRIVAL-502:exclusive"

queue_root
touched_ticket=$(ticket_create exclusive "cargo test" 900)
touched_name=$(basename "$touched_ticket")
rm -f "$touched_ticket"
ticket_touch "$touched_ticket" exclusive "cargo test" 900
check "touching a ticket that was removed writes it again under its arrival" \
      "$(ls "$QUEUE_DIR"):$(ticket_field "$touched_ticket" kind):$(ticket_field "$touched_ticket" label)" \
      "$touched_name:exclusive:cargo test"

queue_root
reason_ticket=$(ticket_create heavy "make test" 300)
ticket_set_reason "$reason_ticket" "memory: 100 MiB available"
check "a ticket's reason is stored with the label and need kept" \
      "$(ticket_field "$reason_ticket" reason)|$(ticket_field "$reason_ticket" label)|$(ticket_field "$reason_ticket" need_mib)" \
      "memory: 100 MiB available|make test|300"
ticket_remove "$reason_ticket"
check "a removed ticket is gone" "$(test -e "$reason_ticket"; echo $?)" 1

# ==============================================================================
section "windows and holds"

readonly SECONDS_PER_HOUR=3600
readonly WINDOW_AGE_HOURS=3
# windows_root — a fresh test root with its settings loaded in this shell, so a
# row can call the window functions directly. Its lanes live in $WINDOWS_DIR.
windows_root() {
    newroot
    checks_load_settings || cannot_run "loading the settings under $ROOT"
}
# register_lane LANE LINE... — writes WINDOWS_DIR/LANE, one registry line per
# argument.
register_lane() {
    local lane_name=$1
    shift
    printf '%s\n' "$@" >"$WINDOWS_DIR/$lane_name" || cannot_run "writing the lane $lane_name"
}
# blocking_reason_status — runs windows_blocking_reason with its output to
# $T/out (out_has reads it) and prints its status.
blocking_reason_status() {
    windows_blocking_reason >"$T/out" 2>&1
    printf '%s' "$?"
}

windows_root
hold_file="$ROOT/lane/HOLD"
mkdir "$ROOT/lane"
printf 'operator measuring the idle baseline\nsecond line\n' >"$hold_file"
register_lane example "hold $hold_file"
rc=$(blocking_reason_status)
check "an existing hold blocks and quotes its first line" \
      "$rc:$(out_has 'operator measuring the idle baseline'):$(out_has 'second line')" "0:1:0"

# A caller reads a stop of the gate from such phrases on a `checks:` line, and a
# waiting line quotes this reason. The path is one a reader opens: it stays.
windows_root
hold_file="$ROOT/lane/not run/HOLD"
mkdir -p "${hold_file%/*}" || cannot_run "making ${hold_file%/*}"
printf 'Do not run suites:\tthe last was Killed\n' >"$hold_file" || cannot_run "writing $hold_file"
register_lane example "hold $hold_file"
rc=$(blocking_reason_status)
check "a stop's phrase in a hold's first line is broken by a hyphen, and the hold's path stays as it is" \
      "$rc:$(<"$T/out")" "0:hold $hold_file in force: Do not-run suites: the last was Kill-ed"

windows_root
window_file="$ROOT/lane/window.lock"
mkdir "$ROOT/lane"
: >"$window_file"
touch -d "@$(( EPOCHSECONDS - WINDOW_AGE_HOURS * SECONDS_PER_HOUR ))" "$window_file"
register_lane example "window $window_file"
rc=$(blocking_reason_status)
check "an existing window blocks and names its age" \
      "$rc:$(out_has "open for ${WINDOW_AGE_HOURS}h")" "0:1"

windows_root
mkdir "$ROOT/lane"
register_lane example "hold $ROOT/lane/HOLD" "window $ROOT/lane/window.lock"
check "an absent hold or window does not block" "$(blocking_reason_status):$(wc -c <"$T/out")" "1:0"

windows_root
window_file="$ROOT/lane/window.lock"
mkdir "$ROOT/lane"
: >"$window_file"
chmod 000 "$window_file"
register_lane example "window $window_file"
rc=$(blocking_reason_status)
chmod 600 "$window_file"
check "an unreadable window blocks and says unreadable" "$rc:$(out_has 'is unreadable')" "0:1"

windows_root
mkdir "$ROOT/lane"
register_lane example "window $ROOT/lane/window.lock"
chmod 600 "$ROOT/lane"
rc=$(blocking_reason_status)
chmod 700 "$ROOT/lane"
check "a file whose directory cannot be searched blocks and says it cannot tell" \
      "$rc:$(out_has 'cannot tell whether')" "0:1"

windows_root
mkdir "$ROOT/lane"
register_lane example "# a comment" "" "hold $ROOT/lane/HOLD" "windw $ROOT/lane/window.lock"
rc=$(blocking_reason_status)
check "an unparsable registry line blocks, naming the file and line" \
      "$rc:$(out_has "$WINDOWS_DIR/example:4: unparsable registry line")" "0:1"

windows_root
register_lane example "hold $ROOT/moved/HOLD" "window $ROOT/moved/window.lock"
check "a registry entry whose directory is gone is listed as missing" \
      "$(windows_missing_dirs)" "example: $ROOT/moved"

windows_root
register_lane example "window $ROOT/moved/window.lock"
rc=$(blocking_reason_status)
check "a window whose directory is gone does not block, and is listed as missing" \
      "$rc:$(wc -c <"$T/out"):$(windows_missing_dirs)" "1:0:example: $ROOT/moved"

windows_root
mkdir -p "$ROOT/lane/parent/plan"
printf 'operator measuring\n' >"$ROOT/lane/parent/plan/HOLD"
register_lane example "hold $ROOT/lane/parent/plan/HOLD"
chmod 000 "$ROOT/lane/parent"
rc=$(blocking_reason_status)
chmod 700 "$ROOT/lane/parent"
check "a hold under an unsearchable ancestor blocks rather than reading as gone" \
      "$rc:$(out_has 'cannot tell whether')" "0:1"

windows_root
rm -r "$WINDOWS_DIR"
mkdir "$ROOT/lane"
mkdir "$ROOT/lane/parent"
WINDOWS_DIR="$ROOT/lane/parent/windows.d"
chmod 000 "$ROOT/lane/parent"
rc=$(blocking_reason_status)
chmod 700 "$ROOT/lane/parent"
check "a registry directory under an unsearchable parent blocks" \
      "$rc:$(out_has 'cannot tell what is registered')" "0:1"

windows_root
rm -r "$WINDOWS_DIR"
: >"$WINDOWS_DIR"
rc=$(blocking_reason_status)
check "a registry path that is a regular file blocks" \
      "$rc:$(out_has 'cannot tell what is registered')" "0:1"

windows_root
mkdir "$WINDOWS_DIR/stray"
rc=$(blocking_reason_status)
check "a lane that is a directory blocks, naming the lane" \
      "$rc:$(out_has "registry entry $WINDOWS_DIR/stray is not a readable regular file")" "0:1"

windows_root
register_lane example "hold $ROOT/lane/HOLD"
chmod 000 "$WINDOWS_DIR"
registered_text=$(windows_registered_count)
registered_status=$?
chmod 700 "$WINDOWS_DIR"
check "an unreadable registry is not counted as none registered" \
      "$registered_status:${registered_text:-nothing}" "1:nothing"

windows_root
rmdir "$WINDOWS_DIR"
windows_blocking_reason >/dev/null
rc=$?
check "no registry directory at all: nothing blocks, and none are registered" \
      "$rc:$(windows_registered_count)" "1:0"

# ==============================================================================
section "admission and running in place"

# --- a command's need: the seed table, by name -------------------------------
check "a seed need by script name" "$(need_for_command bash scripts/test-resource-pulse-gjs.sh)" 640
check "a seed need by command name" "$(need_for_command pre-commit run --all-files)" 1088
check "a seed need after env and assignments" "$(need_for_command env A=1 pre-commit run)" 1088
check "an unknown command needs 1536" "$(need_for_command frobnicate --all)" 1536

# --- a command's need, through the wrappers its label sees through -----------
check "a seed need behind timeout" "$(need_for_command timeout 600 pre-commit run)" 1088
check "a seed need behind systemd-run" \
      "$(need_for_command systemd-run --user --scope -p MemoryMax=1G pre-commit run)" 1088
check "a seed need behind wrappers one inside the other" \
      "$(need_for_command env A=1 timeout -k 5 600 bash scripts/test-resource-pulse-gjs.sh)" 640
check "a seed need of a script, past the shell's options" \
      "$(need_for_command bash -x scripts/test-resource-pulse-gjs.sh)" 640
check "a seed need of the one command of a bash -c string" \
      "$(need_for_command bash -c 'cd /repo && pre-commit run --all-files')" 1088
check "a bash -c string that sets umask before its command is labelled and needs as that command" \
      "$(command_label bash -c 'cd /repo && umask 022 && pre-commit run'):$(need_for_command bash -c 'cd /repo && umask 022 && pre-commit run')" \
      "pre-commit run:1088"
check "the script npm run starts moves no need: it is still looked up by npm and run" \
      "$(need_for_command npm run pre-commit):$(need_for_command timeout 60 npm run pre-commit)" "1536:1536"
check "a seed need by the second word, where no wrapper is known" \
      "$(need_for_command nice pre-commit run)" 1088
check "an unknown command behind timeout needs 1536" "$(need_for_command timeout 600 frobnicate)" 1536
check "behind a wrapper, the program's first argument is not looked up" \
      "$(need_for_command timeout 60 make pre-commit)" 1536
check "in a bash -c string, the program's first argument is not looked up" \
      "$(need_for_command bash -c 'parallel pre-commit ::: a b')" 1536
check "past python -m, the module's first argument is not looked up" \
      "$(need_for_command python3 -m pytest pre-commit)" 1536
check "behind a wrapper option that is not known, the need is 1536" \
      "$(need_for_command timeout --bogus 600 pre-commit run)" 1536
check "a bash -c string that goes on past its first command needs 1536" \
      "$(need_for_command bash -c 'pre-commit run; frobnicate')" 1536
check "a bash -c string that sources a script before its command needs 1536" \
      "$(need_for_command bash -c '. ./heavy.sh && pre-commit run')" 1536
check "a bash -c string that runs a program through command before its own needs 1536" \
      "$(need_for_command bash -c 'command frobnicate; pre-commit run')" 1536
check "a bash -c string piped on needs 1536" \
      "$(need_for_command bash -c 'pre-commit run | tee log')" 1536
check "a bash -c string past its first command, inside another wrapper, needs 1536" \
      "$(need_for_command timeout 600 bash -c 'pre-commit run && frobnicate')" 1536

# --- this section's settings and helpers ---------------------------------------
# Every call here polls every ADMISSION_POLL_S and repeats a notice every
# ADMISSION_NOTICE_S; WIDE_MAX_WAIT_S bounds a wait only a broken row reaches.
# A row about giving up sets its own bound. A row that waits on a condition
# changes it on an EVENT (the ticket's reason), never on a timer.
readonly ADMISSION_POLL_S=0.2
readonly ADMISSION_NOTICE_S=1
readonly WIDE_MAX_WAIT_S=30
readonly SHORT_MAX_WAIT_S=1
# Give-up at 3 s: the unchanged reason repeats on crossing 1 s and 2 s only.
readonly NOTICE_ROW_MAX_WAIT_S=3
# A poll whose timer would outlast the row: only a call that returns with its
# command, never with its timer, ends in time.
readonly LONG_POLL_S=30
readonly ROW_RUN_LIMIT_S=0.4
# Memory around the floor of 2048 MiB plus the unknown need of 1536 MiB.
readonly BELOW_FLOOR_MIB=1000
readonly RESTORED_MEMORY_MIB=9000
# With 3000 MiB available, a need of 900 fits (2948) and one of 1000 does not.
readonly FLOOR_ROW_AVAILABLE_MIB=3000
readonly NEED_UNDER_FLOOR_ROW_MIB=900
readonly NEED_OVER_FLOOR_ROW_MIB=1000
readonly EXCLUSIVE_ROW_NEED_MIB=100
readonly LARGE_AVAILABLE_MIB=20000
# More than half the budget of 6144 MiB: two such runs never fit it together.
readonly OVER_HALF_BUDGET_NEED_MIB=4096
readonly LARGEST_NEED_MIB=8192
readonly TRIGGER_TIMEOUT_S=10
readonly GONE_TIMEOUT_S=5
# A process that outlives any row unless something stops it.
readonly LONG_SLEEP_S=300
# The member of another program in a run's group, which the table's way out must
# never signal: the row that starts it stops it, and if the table is stopped in
# between, it ends by itself this soon.
readonly FOREIGN_GROUP_MEMBER_SLEEP_S=30
readonly HOLD_TEXT='operator measuring the idle baseline'
# The status `flock -n -E` is told to give on a conflict alone, so a probe that
# fails for any other reason never reads as a held slot.
readonly SLOT_PROBE_CONFLICT_STATUS=99
readonly SECONDS_IN_A_STARTED_RUN=60
# The label of the rows that read the line about what a run left behind.
readonly LEFTOVER_ROW_LABEL=leftover-row

# admission_root — queue_root (a fresh root, its settings loaded in this shell
# and its runtime directory made), plus SLOT and JOURNAL for the rows to read,
# this section's timings exported to every call (a row overrides one after
# it), and this section's per-row files removed.
admission_root() {
    queue_root
    SLOT=$SLOT_LOCK_PATH
    JOURNAL=$JOURNAL_PATH
    export CHECKS_TEST_POLL_S=$ADMISSION_POLL_S
    export CHECKS_TEST_NOTICE_S=$ADMISSION_NOTICE_S
    export CHECKS_TEST_MAX_WAIT_S=$WIDE_MAX_WAIT_S
    rm -f "$T/order" "$T/spans" "$T/fds" "$T/left" "$T/child" "$T/got_term" "$T/ready" \
          "$T/background_out" "$T/admission" "$T/command_stdin" "$FLOCK_CALL_LOG"
}
# The command most rows run: it writes `yes` to $T/ran.
# shellcheck disable=SC2016  # $1 is the inner shell's, by design
MARK_RAN=(bash -c 'printf yes >"$1"' _ "$T/ran")
# ran_marker — prints what MARK_RAN wrote to $T/ran, or `not-run`.
ran_marker() {
    if [[ -r $T/ran ]]; then cat "$T/ran"; else printf not-run; fi
}
# A command that writes what its stdin is, the target of its descriptor 0, to
# $T/command_stdin; `closed` when it has none.
# shellcheck disable=SC2016  # $$ and $1 are the inner shell's, by design
NOTE_STDIN=(bash -c 'readlink "/proc/$$/fd/0" >"$1" || printf closed >"$1"' _ "$T/command_stdin")
# command_stdin — prints what NOTE_STDIN wrote, or `not-run`.
command_stdin() {
    if [[ -r $T/command_stdin ]]; then cat "$T/command_stdin"; else printf not-run; fi
}
# hold_machine — registers a hold that exists, quoting HOLD_TEXT, as a lane
# would; HOLD_FILE is its path.
hold_machine() {
    HOLD_FILE="$ROOT/lane/HOLD"
    mkdir -p "$ROOT/lane" || cannot_run "making $ROOT/lane"
    printf '%s\n' "$HOLD_TEXT" >"$HOLD_FILE" || cannot_run "writing $HOLD_FILE"
    register_lane example "hold $HOLD_FILE"
}
# queue_has_reason PREFIX — succeeds when a ticket in the queue is waiting on a
# reason that starts with PREFIX.
queue_has_reason() {
    local ticket_path
    for ticket_path in "$QUEUE_DIR"/*; do
        [[ $(ticket_field "$ticket_path" reason) == "$1"* ]] && return 0
    done
    return 1
}
# queue_has_ticket — succeeds when the queue holds a ticket.
queue_has_ticket() {
    compgen -G "$QUEUE_DIR/[0-9]*-[0-9]*" >/dev/null
}
# start_checks_background ARGS... — starts `checks ARGS...` as a background job
# of this shell (its process group, stdin /dev/null), CHECKS_ADMITTED unset, its
# output to $T/background_out; background_checks_pid is its pid, for kill and
# wait.
start_checks_background() {
    env -u CHECKS_ADMITTED "$CHECKS_COMMAND" "$@" >"$T/background_out" 2>&1 &
    background_checks_pid=$!
}
# start_checks_background_in_own_group ARGS... — as start_checks_background, but
# with job control on while it starts (stdin /dev/null): without it bash starts
# every background command with SIGINT and SIGQUIT ignored, which no trap can
# then take back, so only a call started this way can be sent SIGINT. The call
# leads a process group of its own; the table runs on without job control, and
# still waits for it by background_checks_pid.
start_checks_background_in_own_group() {
    set -m
    env -u CHECKS_ADMITTED "$CHECKS_COMMAND" "$@" </dev/null >"$T/background_out" 2>&1 &
    background_checks_pid=$!
    set +m
}
# A flock that appends its arguments to FLOCK_CALL_LOG, one call per line, then
# runs the real one: alone in FLOCK_LOG_BIN, so only a call whose PATH puts that
# directory first uses it. The two paths reach it as STUB_FLOCK_LOG and
# STUB_FLOCK_REAL, which newroot unsets with every other stub switch.
FLOCK_LOG_BIN="$T/flock-log-bin"
FLOCK_CALL_LOG="$T/flock_calls"
REAL_FLOCK_PATH=$(command -v flock) || cannot_run "flock is required"
mkdir -p "$FLOCK_LOG_BIN" || cannot_run "making $FLOCK_LOG_BIN"
cat >"$FLOCK_LOG_BIN/flock" <<'STUB' || cannot_run "writing $FLOCK_LOG_BIN/flock"
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$STUB_FLOCK_LOG"
exec "$STUB_FLOCK_REAL" "$@"
STUB
chmod +x "$FLOCK_LOG_BIN/flock" || cannot_run "making $FLOCK_LOG_BIN/flock executable"
# flock_call_count — prints how many calls the logged flock has made under this
# row: 0 while it has made none (it writes FLOCK_CALL_LOG on its first call).
flock_call_count() {
    if [[ ! -e $FLOCK_CALL_LOG ]]; then
        printf 0
        return 0
    fi
    awk 'END { print NR }' "$FLOCK_CALL_LOG"
}
# plant_record NAME KEY=VALUE... — writes the run record NAME into RUNS_DIR, one
# KEY=VALUE line per argument, as an earlier call would have left it.
plant_record() {
    local record_name=$1
    shift
    printf '%s\n' "$@" >"$RUNS_DIR/$record_name" || cannot_run "planting the run record $record_name"
}
# entry_count DIRECTORY — prints how many entries DIRECTORY holds, as ls lists
# them (hidden names are not counted).
entry_count() {
    compgen -G "$1/*" | wc -l
}
# run_record_count — prints how many run records RUNS_DIR holds, without the
# inner stage's .inner file that can stand beside each.
run_record_count() {
    compgen -G "$RUNS_DIR/*" | grep -cE '/[0-9]+-[0-9]+$'
}
# pid_is_gone PID — succeeds when PID no longer runs: it is gone, or a zombie.
pid_is_gone() {
    local stat_line
    { stat_line=$(<"/proc/$1/stat"); } 2>/dev/null || return 0
    stat_line=${stat_line##*) }
    [[ ${stat_line%% *} == Z ]]
}
# start_sleeper — starts `sleep LONG_SLEEP_S` in the background as SLEEPER_PID
# and returns once that process runs sleep. Until it execs, a forked child is
# a copy of this shell that still holds the table's EXIT trap: a signal sent to
# it then runs the trap, which removes $T under every later row (measured).
start_sleeper() {
    sleep "$LONG_SLEEP_S" &
    SLEEPER_PID=$!
    wait_for "$TRIGGER_TIMEOUT_S" pid_runs_sleep "$SLEEPER_PID" ||
        cannot_run "the background sleep $SLEEPER_PID never ran sleep"
}
# pid_runs_sleep PID — succeeds when PID's command name is sleep.
pid_runs_sleep() {
    local command_name
    { command_name=$(<"/proc/$1/comm"); } 2>/dev/null || return 1
    [[ $command_name == sleep ]]
}
# kill_job_group — SIGKILLs what is left in start_checks_job's process group
# (an orphaned timer, the job's output reader), when anything is.
kill_job_group() {
    if kill -0 -- "-$checks_pid" 2>/dev/null; then
        kill -KILL -- "-$checks_pid"
    fi
}
# pid_file_liveness FILE — prints kill -0's status for the pid FILE holds: 0
# alive, 1 gone; or no-pid when FILE holds none, so a command that never wrote
# its pid fails the row instead of reading as gone.
pid_file_liveness() {
    local pid_text=''
    if [[ -r $1 ]]; then pid_text=$(<"$1"); fi
    if [[ ! $pid_text =~ ^[0-9]+$ ]]; then
        printf no-pid
        return 0
    fi
    # kill's "No such process" is the answer "gone", not a fault.
    kill -0 "$pid_text" 2>/dev/null
    printf '%s' "$?"
}
# slot_is_held — succeeds while another process holds SLOT (a probe that sees a
# conflict); fails when the slot is free or cannot be probed.
slot_is_held() {
    flock -n -E "$SLOT_PROBE_CONFLICT_STATUS" "$SLOT" true
    (( $? == SLOT_PROBE_CONFLICT_STATUS ))
}

# --- admitted at once, and the memory floor -----------------------------------
admission_root
rc=$(run_checks -- "${MARK_RAN[@]}")
check "enough memory: the command runs at once" "$rc:$(ran_marker)" "0:yes"

admission_root
run_checks -- env SECRET=hunter2 true >/dev/null
check "the journal holds the label, never an assignment" \
      "$(grep -c hunter2 "$JOURNAL"):$(cut -f2,4 "$JOURNAL" | grep -c $'^started\ttrue$')" "0:1"

admission_root
set_available_mib "$BELOW_FLOOR_MIB"
( wait_for "$TRIGGER_TIMEOUT_S" queue_has_reason memory && set_available_mib "$RESTORED_MEMORY_MIB" ) &
memory_helper_pid=$!
rc=$(run_checks -- "${MARK_RAN[@]}")
wait "$memory_helper_pid"
check "below the floor: waits, says memory, then runs when memory returns" \
      "$rc:$(ran_marker):$(out_has 'waiting: memory')" "0:yes:1"

admission_root
set_available_mib "$FLOOR_ROW_AVAILABLE_MIB"
export CHECKS_TEST_MAX_WAIT_S=$SHORT_MAX_WAIT_S
check "the floor counts --needs-mib" \
      "$(run_checks --needs-mib "$NEED_UNDER_FLOOR_ROW_MIB" -- true):$(run_checks --needs-mib "$NEED_OVER_FLOOR_ROW_MIB" -- true)" \
      "0:75"

admission_root
set_available_mib "$LARGE_AVAILABLE_MIB"
check "a need of exactly 8192 is accepted" "$(run_checks --needs-mib "$LARGEST_NEED_MIB" -- true)" 0

# A script the seed table knows, run behind timeout: the call records the
# table's need, and --needs-mib still wins over it.
printf '#!/bin/bash\nexit 0\n' >"$T/test-repo-checks.sh"
admission_root
set_available_mib "$LARGE_AVAILABLE_MIB"
rc=$(run_checks -- timeout 600 bash "$T/test-repo-checks.sh")
check "a call behind timeout records the seed need of what it starts" \
      "$rc:$(journal_has need_mib=128):$(journal_has need_mib="$UNKNOWN_NEED_MIB")" "0:1:0"
admission_root
set_available_mib "$LARGE_AVAILABLE_MIB"
rc=$(run_checks --needs-mib "$NEED_UNDER_FLOOR_ROW_MIB" -- timeout 600 bash "$T/test-repo-checks.sh")
check "--needs-mib wins over the seed need behind a wrapper" \
      "$rc:$(journal_has need_mib="$NEED_UNDER_FLOOR_ROW_MIB"):$(journal_has need_mib=128)" "0:1:0"

admission_root
set_available_mib "$FLOOR_ROW_AVAILABLE_MIB"
start_checks_background -- true
wait_for "$TRIGGER_TIMEOUT_S" queue_has_reason memory
reason_seen=$?
slot_probe=$(flock -n "$SLOT" true; echo $?)
set_available_mib "$RESTORED_MEMORY_MIB"
wait "$background_checks_pid"
check "a heavy waiter at the floor never touches the slot" "$reason_seen:$slot_probe" "0:0"

# The row above reads the slot at one instant, so a waiter that takes it and
# lets it go within a poll passes it. This one logs every flock the call makes:
# none while memory holds it back (spec: flock -n is tried only once every other
# condition holds), and at least one once admitted, which proves the log works.
admission_root
set_available_mib "$FLOOR_ROW_AVAILABLE_MIB"
export STUB_FLOCK_LOG=$FLOCK_CALL_LOG STUB_FLOCK_REAL=$REAL_FLOCK_PATH
env -u CHECKS_ADMITTED PATH="$FLOCK_LOG_BIN:$PATH" "$CHECKS_COMMAND" -- true >"$T/background_out" 2>&1 &
background_checks_pid=$!
wait_for "$TRIGGER_TIMEOUT_S" queue_has_reason memory
reason_seen=$?
flock_calls_while_waiting=$(flock_call_count)
set_available_mib "$RESTORED_MEMORY_MIB"
wait "$background_checks_pid"
check "a heavy waiter at the floor makes no flock call until it is admitted" \
      "$reason_seen:$flock_calls_while_waiting:$(( $(flock_call_count) > 0 ))" "0:0:1"

admission_root
set_available_mib "$FLOOR_ROW_AVAILABLE_MIB"
# shellcheck disable=SC2016  # $1 and $2 are the inner shell's, by design
record_order=(bash -c 'printf "%s\n" "$1" >>"$2"' _)
start_checks_background -- "${record_order[@]}" heavy "$T/order"
wait_for "$TRIGGER_TIMEOUT_S" queue_has_reason memory
run_checks --exclusive --needs-mib "$EXCLUSIVE_ROW_NEED_MIB" -- "${record_order[@]}" exclusive "$T/order" >/dev/null
set_available_mib "$RESTORED_MEMORY_MIB"
wait "$background_checks_pid"
check "heavy waiting at the floor, then an exclusive arrives: the measurement runs first, the heavy run after" \
      "$(paste -sd ' ' "$T/order")" "exclusive heavy"

# --- both witnesses: run records and checks.slice ------------------------------
admission_root
start_sleeper
live_child_pid=$SLEEPER_PID
dead_outer_pid=$(gone_pid)
orphan_unit="checks-$dead_outer_pid-$ANY_START_TIME.scope"
plant_record "$dead_outer_pid-$ANY_START_TIME" format=1 kind=heavy label=old-suite need_mib=100 \
    outer_pid="$dead_outer_pid" outer_start="$ANY_START_TIME" \
    started_at="$(ago_epoch "$SECONDS_IN_A_STARTED_RUN")" \
    child_pid="$live_child_pid" child_start="$(pid_start_time "$live_child_pid")" \
    unit="$orphan_unit" scope_dir="$ROOT/cgroup/checks.slice/$orphan_unit" in_place=1
export CHECKS_TEST_MAX_WAIT_S=$SHORT_MAX_WAIT_S
rc=$(run_checks -- true)
kill "$live_child_pid"
wait "$live_child_pid"
check "a record whose child lives blocks, naming its label, and says its checks is gone" \
      "$rc:$(out_has 'old-suite'):$(out_has 'its checks is gone')" "75:1:1"

admission_root
dead_outer_pid=$(gone_pid)
scoped_unit="checks-$dead_outer_pid-$ANY_START_TIME.scope"
scoped_dir="$ROOT/cgroup/checks.slice/$scoped_unit"
mkdir "$scoped_dir"
printf 'populated 1\n' >"$scoped_dir/cgroup.events"
plant_record "$dead_outer_pid-$ANY_START_TIME" format=1 kind=heavy label=scoped-suite need_mib=100 \
    outer_pid="$dead_outer_pid" outer_start="$ANY_START_TIME" \
    started_at="$(ago_epoch "$SECONDS_IN_A_STARTED_RUN")" unit="$scoped_unit" scope_dir="$scoped_dir"
export CHECKS_TEST_MAX_WAIT_S=$SHORT_MAX_WAIT_S
rc=$(run_checks -- true)
check "a record whose scope reads populated 1 blocks" "$rc:$(out_has "$scoped_unit")" "75:1"

admission_root
printf 'populated 1\n' >"$ROOT/cgroup/checks.slice/cgroup.events"
# A scope an ended run left, there and empty: it explains nothing, and the
# slice's own file still decides.
{ mkdir -p "$ROOT/cgroup/checks.slice/checks-8-8.scope" &&
  printf 'populated 0\n' >"$ROOT/cgroup/checks.slice/checks-8-8.scope/cgroup.events"; } ||
    cannot_run "making the empty scope of an ended run"
export CHECKS_TEST_MAX_WAIT_S=$SHORT_MAX_WAIT_S
rc=$(run_checks -- true)
check "checks.slice populated with no record blocks and names the slice" \
      "$rc:$(out_has 'checks.slice holds a run that no run record explains')" "75:1"

admission_root
dead_outer_pid=$(gone_pid)
dead_child_pid=$(gone_pid)
stale_unit="checks-$dead_outer_pid-$ANY_START_TIME.scope"
plant_record "$dead_outer_pid-$ANY_START_TIME" format=1 kind=heavy label=stale-suite need_mib=100 \
    outer_pid="$dead_outer_pid" outer_start="$ANY_START_TIME" \
    started_at="$(ago_epoch "$SECONDS_IN_A_STARTED_RUN")" \
    child_pid="$dead_child_pid" child_start="$ANY_START_TIME" \
    unit="$stale_unit" scope_dir="$ROOT/cgroup/checks.slice/$stale_unit" in_place=1
rc=$(run_checks -- true)
check "a stale record is removed and does not block" "$rc:$(entry_count "$RUNS_DIR")" "0:0"

admission_root
rm -r "$ROOT/cgroup/checks.slice"
rc=$(run_checks -- "${MARK_RAN[@]}")
check "no slice directory: no run, admitted" "$rc:$(ran_marker)" "0:yes"

admission_root
chmod 000 "$ROOT/cgroup/checks.slice/cgroup.events"
export CHECKS_TEST_MAX_WAIT_S=$SHORT_MAX_WAIT_S
rc=$(run_checks -- true)
chmod 644 "$ROOT/cgroup/checks.slice/cgroup.events"
check "an unreadable cgroup.events blocks and says so" \
      "$rc:$(out_has 'checks.slice/cgroup.events cannot be read')" "75:1"

# --- giving up, and what a waiter says ----------------------------------------
admission_root
hold_machine
export CHECKS_TEST_MAX_WAIT_S=$NOTICE_ROW_MAX_WAIT_S
rc=$(run_checks -- true)
# The give-up line alone: the first `waiting:` line names the hold too. Both
# ages read the wait limit's whole seconds: the wait ends at the first poll
# past it, and a poll adds at most three of ADMISSION_POLL_S.
give_up_line_pattern="gave up after waiting ${NOTICE_ROW_MAX_WAIT_S}s, on: .*$HOLD_TEXT.* \\(that reason for ${NOTICE_ROW_MAX_WAIT_S}s\\) — not run"
check "give-up is exit 75, names the reason and its age, and says not run" \
      "$rc:$(grep -c -E -- "$give_up_line_pattern" "$T/out")" "75:1"
check "an unchanged reason is repeated exactly at each notice" "$(grep -c 'still waiting' "$T/out")" 2

admission_root
hold_machine
set_available_mib "$BELOW_FLOOR_MIB"
( wait_for "$TRIGGER_TIMEOUT_S" queue_has_reason hold && rm -f "$HOLD_FILE" &&
  wait_for "$TRIGGER_TIMEOUT_S" queue_has_reason memory && set_available_mib "$RESTORED_MEMORY_MIB" ) &
reason_helper_pid=$!
run_checks -- true >/dev/null
wait "$reason_helper_pid"
check "a changed reason is printed once, when it changes" "$(grep -c 'now waiting: memory' "$T/out")" 1

admission_root
register_lane example "window $ROOT/moved/window.lock"
rc=$(run_checks -- true)
check "a missing registry directory is printed by a call that is admitted at once" "$rc:$(out_has 'missing')" "0:1"

admission_root
start_sleeper
stopped_waiter_pid=$SLEEPER_PID
kill -STOP "$stopped_waiter_pid"
plant_ticket "$OLD_ARRIVAL-$stopped_waiter_pid" "$stopped_waiter_pid" "$(pid_start_time "$stopped_waiter_pid")" heavy
touch -d "@$(ago_epoch "$STALE_TICKET_AGE_S")" "$QUEUE_DIR/$OLD_ARRIVAL-$stopped_waiter_pid"
rc=$(run_checks -- "${MARK_RAN[@]}")
# SIGTERM, then SIGCONT to deliver it: a SIGKILL would print a job notice here.
kill -TERM "$stopped_waiter_pid"
kill -CONT "$stopped_waiter_pid"
wait "$stopped_waiter_pid"
check "a stalled ticket ahead does not block" "$rc:$(ran_marker)" "0:yes"

admission_root
hold_machine
start_checks_background -- true
wait_for "$TRIGGER_TIMEOUT_S" queue_has_reason hold
kill -TERM "$background_checks_pid"
wait "$background_checks_pid"
rc=$?
check "SIGTERM while waiting: exit 143, the ticket is gone, journaled interrupted" \
      "$rc:$(entry_count "$QUEUE_DIR"):$(journal_has interrupted)" "143:0:1"

# SIGINT and SIGHUP each have a trap of their own. Without it the call dies of
# the signal with the same status, so the ticket and the journal tell.
admission_root
hold_machine
start_checks_background_in_own_group -- true
wait_for "$TRIGGER_TIMEOUT_S" queue_has_reason hold
kill -INT "$background_checks_pid"
wait "$background_checks_pid"
rc=$?
check "SIGINT while waiting: exit 130, the ticket is gone, journaled interrupted" \
      "$rc:$(entry_count "$QUEUE_DIR"):$(journal_has interrupted)" "130:0:1"

admission_root
hold_machine
start_checks_background -- true
wait_for "$TRIGGER_TIMEOUT_S" queue_has_reason hold
kill -HUP "$background_checks_pid"
wait "$background_checks_pid"
rc=$?
check "SIGHUP while waiting: exit 129, the ticket is gone, journaled interrupted" \
      "$rc:$(entry_count "$QUEUE_DIR"):$(journal_has interrupted)" "129:0:1"

# --- the command, in place: arguments, stdin, dispositions, descriptors --------
# A row about running in place sets STUB_SCOPE_FAIL=1: systemd-run then makes no
# scope, and the call runs its command in place, the fallback.
admission_root
export STUB_SCOPE_FAIL=1
# shellcheck disable=SC2016  # '$x' is an argument that must arrive unexpanded
check "arguments arrive byte for byte, in place" "$(run_checks_stdout -- printf '%s|' 'a b' '*' '$x')" 'a b|*|$x|'

admission_root
export STUB_SCOPE_FAIL=1
check "stdin reaches the command, in place" "$(printf hello | run_checks_stdout -- cat)" hello

admission_root
export STUB_SCOPE_FAIL=1
rc=$(run_checks_stdin_closed -- "${NOTE_STDIN[@]}")
check "a call with its stdin closed runs its command in place, on /dev/null" \
      "$rc:$(command_stdin):$(journal_field contained)" "0:/dev/null:no"

admission_root
export STUB_SCOPE_FAIL=1
# shellcheck disable=SC2016  # an awk program, not a shell expression
check "in place, the command starts with the signal dispositions checks was given" \
      "$(run_checks_stdout -- awk '/^SigIgn/{print $2}' /proc/self/status)" \
      "$(awk '/^SigIgn/{print $2}' /proc/self/status)"

admission_root
export CHECKS_TEST_POLL_S=$LONG_POLL_S
check "a call returns when its command does, not when its timer would end, and leaves the slot free" \
      "$(seconds_taken run_checks_stdout -- true):$(run_checks -- false):$(flock -n "$SLOT" true; echo $?)" "fast:1:0"

admission_root
export CHECKS_TEST_POLL_S=$LONG_POLL_S
# In a job of its own, so the call's process group is $!, and anything left in
# it after `wait` returns outlived the call.
timers_left=$(
    set -m
    run_checks -- true >/dev/null &
    call_group=$!
    wait "$call_group"
    left_count=$(pgrep -g "$call_group" -c)
    printf '%s' "$left_count"
    if (( left_count > 0 )); then kill -- "-$call_group"; fi
)
check "no timer outlives a call" "$timers_left" 0

admission_root
export CHECKS_TEST_POLL_S=$LONG_POLL_S
hold_machine
start_checks_job -- true
wait_for "$TRIGGER_TIMEOUT_S" pgrep -P "$checks_pid" -x sleep
timer_seen=$?
kill -KILL "$checks_pid"
eof_speed=$(wait_for "$TRIGGER_TIMEOUT_S" test -e "$T/eof" && echo fast || echo slow)
kill_job_group
check "a checks killed with SIGKILL while waiting leaves no writer on the caller's pipe" \
      "$timer_seen:$eof_speed" "0:fast"

admission_root
export STUB_SCOPE_FAIL=1
export CHECKS_TEST_POLL_S=$LONG_POLL_S
start_checks_job -- sleep 45
wait_for "$TRIGGER_TIMEOUT_S" sleep_children_are 2
timer_seen=$?
command_pid=$(pgrep -P "$checks_pid" -fx 'sleep 45')
kill -KILL "$checks_pid"
command_gone=no-command
if [[ -n $command_pid ]]; then
    kill -KILL -- "-$command_pid"
    wait_for "$GONE_TIMEOUT_S" pid_is_gone "$command_pid"
    command_gone=$?
fi
# Read only now: the orphaned timer is the one process left that could hold it.
slot_probe=$(flock -n "$SLOT" true; echo $?)
kill_job_group
check "a checks killed with SIGKILL while running in place leaves the slot free" \
      "$timer_seen:$command_gone:$slot_probe" "0:0:0"

admission_root
export STUB_SCOPE_FAIL=1
# shellcheck disable=SC2016  # $$ and $1 are the inner shell's, by design
rc=$(run_checks -- bash -c 'ls -l "/proc/$$/fd/" >"$1"' _ "$T/fds")
check "the command holds no descriptor of the slot, in place" \
      "$rc:$(( $(grep -c ' -> ' "$T/fds") >= 3 )):$(grep -c 'slot.lock' "$T/fds")" "0:1:0"

admission_root
export CHECKS_TEST_MAX_WAIT_S=$SHORT_MAX_WAIT_S
# The holder is one process (each flock -F execs the next, and the last execs
# sleep, which keeps every lock) and a job of its own, so its group is $!.
# SIGTERM, since bash prints a job notice for a SIGKILLed job; `wait` returns
# once it is gone, and the locks with it. It holds every slot: with one held, a
# call takes another.
slot_holder_command=(sleep "$LONG_SLEEP_S")
for slot_lock_path in "${SLOT_LOCK_PATHS[@]}"; do
    slot_holder_command=(flock -F "$slot_lock_path" "${slot_holder_command[@]}")
done
set -m
"${slot_holder_command[@]}" </dev/null >/dev/null 2>&1 &
slot_holder_pid=$!
set +m
wait_for "$TRIGGER_TIMEOUT_S" slot_is_held
slot_held_seen=$?
rc=$(run_checks -- "${MARK_RAN[@]}")
kill -TERM -- "-$slot_holder_pid"
wait "$slot_holder_pid"
check "with every slot held, a call waits on slot busy and gives up at 75, not run" \
      "$slot_held_seen:$rc:$(out_has 'slot busy'):$(ran_marker)" "0:75:1:not-run"

admission_root
chmod 500 "$RUNS_DIR"
rc=$(run_checks -- "${MARK_RAN[@]}")
chmod 700 "$RUNS_DIR"
check "a run record that cannot be written: exit 75, nothing runs, journaled with reason run record" \
      "$rc:$(test -e "$T/ran"; echo $?):$(journal_has 'reason=run record')" "75:1:1"

admission_root
hold_machine
CHECKS_ADMITTED="pid:$$:$(pid_start_time "$$")"
export CHECKS_ADMITTED
( wait_for "$TRIGGER_TIMEOUT_S" queue_has_ticket && rm -f "$HOLD_FILE" ) &
ticket_watcher_pid=$!
rc=$(run_checks -- true)
wait "$ticket_watcher_pid"
ticket_seen=$?
unset CHECKS_ADMITTED
check "an inherited CHECKS_ADMITTED does not reach the table's calls" \
      "$rc:$ticket_seen:$(journal_has nested)" "0:0:0"

admission_root
export STUB_SCOPE_FAIL=1
run_checks_stdout -- "$PRINT_ADMISSION" >"$T/admission"
rc=$?
exported_admission='' own_admission=''
{ read -r exported_admission; read -r own_admission; } <"$T/admission"
own_admission_shape=malformed
if [[ $own_admission =~ ^pid:[0-9]+:[0-9]+$ ]]; then own_admission_shape=ok; fi
check "a run in place exports CHECKS_ADMITTED as its own pid and start time" \
      "$rc:$own_admission_shape:$exported_admission" "0:ok:$own_admission"

# --- the command's process group: signals, the run limit, leftovers -----------
admission_root
export STUB_SCOPE_FAIL=1
# shellcheck disable=SC2016  # an awk program, not a shell expression
pid_and_group=$(run_checks_stdout -- awk '{ print $1, $5 }' /proc/self/stat)
read -r command_pid command_group <<<"$pid_and_group"
harness_group=$(awk '{ print $5 }' "/proc/$$/stat")
group_relation=malformed
if [[ ${command_pid-} =~ ^[0-9]+$ && ${command_group-} =~ ^[0-9]+$ ]]; then
    group_relation="$(( command_pid == command_group )):$(( command_group != harness_group ))"
fi
check "a run in place is its own process group, not the caller's" "$group_relation" "1:1"

admission_root
export STUB_SCOPE_FAIL=1
start_checks_background -- "$NOTE_TERM" "$T/got_term" "$T/ready"
wait_for "$TRIGGER_TIMEOUT_S" test -e "$T/ready"
kill -TERM "$background_checks_pid"
wait "$background_checks_pid"
rc=$?
check "SIGTERM while running in place signals the command's group, and the harness survives" \
      "$rc:$(cat "$T/got_term"):$(journal_has interrupted)" "143:yes:1"

admission_root
export STUB_SCOPE_FAIL=1
export CHECKS_TEST_MAX_RUN_S=$ROW_RUN_LIMIT_S
# shellcheck disable=SC2016  # $$ and $1 are the inner shell's, by design
rc=$(run_checks -- bash -c 'echo "$$" >"$1"; sleep 30' _ "$T/child")
check "a run in place past the run limit is stopped: exit 124, journaled run-limit" \
      "$rc:$(journal_has run-limit):$(pid_file_liveness "$T/child")" "124:1:1"

admission_root
export STUB_SCOPE_FAIL=1
# shellcheck disable=SC2016  # $! and $1 are the inner shell's, by design
run_checks -- bash -c 'sleep 300 & echo "$!" >"$1"' _ "$T/left" >/dev/null
check "what a run in place leaves in its group is stopped and counted" \
      "$(pid_file_liveness "$T/left"):$(journal_field leftovers)" "1:1"

admission_root
export STUB_SCOPE_FAIL=1
# shellcheck disable=SC2016  # $! and $1 are the inner shell's, by design
run_checks --label "$LEFTOVER_ROW_LABEL" -- bash -c 'sleep 300 & echo "$!" >"$1"' _ "$T/left" >/dev/null
check "what a run in place leaves in its group is said on stderr, with the label and the count" \
      "$(out_has "checks: $LEFTOVER_ROW_LABEL — stopped 1 process the command left running when it returned")" 1

# A table stopped midway ends what a run in place left in its group, though a
# checks stopped there never stops it, and it is out of the table's tree. Here
# the group is left as a checks killed between its command's return and its stop
# leaves it: the command (the group's leader) gone, a sleep of the table's own
# reparented away, and the run's record naming the group. Beside that sleep is
# one whose environment names no root of this table, as a process that took up
# a reused group number would: the table's way out never signals it.
admission_root
# Not a group leader, so setsid does not fork: the leader's pid is $!, the
# group's id, as start_command_in_place has it. The group's members are the
# inner shell's, by design.
# shellcheck disable=SC2016
( exec setsid bash -c 'sleep "$1" & echo "$!" >"$2"; env -u CHECKS_TEST_ROOT sleep "$3" & echo "$!" >"$4"' \
      _ "$LONG_SLEEP_S" "$T/left" "$FOREIGN_GROUP_MEMBER_SLEEP_S" "$T/foreign" ) </dev/null >/dev/null 2>&1 &
stopped_in_place_child_pid=$!
wait "$stopped_in_place_child_pid"
plant_record "$stopped_in_place_child_pid-1" format=1 kind=heavy label=stopped-in-place \
    in_place=1 child_pid="$stopped_in_place_child_pid" child_start=1
kill_in_place_groups "$ROOT"
wait_for "$GONE_TIMEOUT_S" pid_file_names_none_alive "$T/left"
left_members_alive=$(count_alive "$T/left")
foreign_members_alive=$(count_alive "$T/foreign")
stop_pid_file_processes "$T/foreign"
check "a table stopped midway ends what a run in place left in its group, through the run's record" \
      "$left_members_alive" 0
check "a table stopped midway leaves running a member of that group that names no root of the table" \
      "$foreign_members_alive" 1
stop_pid_file_processes "$T/left"
rm -f "$T/foreign"
# The way out keeps its own copy of the record's name and in-place line, so that
# it does not hang on a module the table loads later; this row keeps that copy
# what lib/records.sh writes, or a changed format would leave every row green
# while a stopped table stops finding the groups.
check "the table's way out reads run records as lib/records.sh writes them" \
      "$TABLE_RUN_RECORD_NAME_PATTERN:$TABLE_RUN_RECORD_IN_PLACE_LINE" \
      "$RECORD_NAME_PATTERN:in_place=$RECORD_IN_PLACE_MARK"

# --- Review Focus 3: two calls arriving together -------------------------------
# Each needs more than half the budget, so the two never fit it together.
admission_root
env -u CHECKS_ADMITTED "$CHECKS_COMMAND" --needs-mib "$OVER_HALF_BUDGET_NEED_MIB" -- "$RECORD_SPAN" "$T/spans" \
    >"$T/first_call_out" 2>&1 &
first_call_pid=$!
env -u CHECKS_ADMITTED "$CHECKS_COMMAND" --needs-mib "$OVER_HALF_BUDGET_NEED_MIB" -- "$RECORD_SPAN" "$T/spans" \
    >"$T/second_call_out" 2>&1 &
second_call_pid=$!
wait "$first_call_pid" "$second_call_pid"
check "two concurrent calls that do not fit the budget together never overlap, and both run" \
      "$(spans_overlap "$T/spans"):$(wc -l < "$T/spans")" "no:2"

# ==============================================================================
section "running in a scope"

# --- this section's settings and helpers ---------------------------------------
# A unit as an admitted scope run exports it; no run of this table has these
# pid and start time.
readonly ADMITTED_UNIT=checks-1-2.scope
# The heavy run's slice, written down here for the same reason as the slice
# values.
readonly CONTAINED_SLICE_NAME=checks.slice

# run_checks_admitted ADMISSION ARGS... — as run_checks, but with
# CHECKS_ADMITTED=ADMISSION in the call's environment: the rows about nesting.
run_checks_admitted() {
    local admission=$1
    shift
    env CHECKS_ADMITTED="$admission" "$CHECKS_COMMAND" "$@" >"$T/out" 2>&1
    printf '%s' "$?"
}
# place_self_in_scope SLICE UNIT — rewrites the root's self_cgroup so the
# processes of the row read themselves as inside the scope UNIT in SLICE.
place_self_in_scope() {
    printf '0::/user.slice/user-%s.slice/user@%s.service/%s/%s\n' "$UID" "$UID" "$1" "$2" \
        >"$ROOT/self_cgroup" || cannot_run "writing $ROOT/self_cgroup"
}

# The slice the stub's STUB_WRONG_SLICE=1 places a scope in.
readonly MISPLACED_SLICE_NAME=background.slice
# A record format no checks writes.
readonly UNKNOWN_RECORD_FORMAT=99
# What cpu.weight reads in a slice with no unit file of ours.
readonly UNLIMITED_CPU_WEIGHT=100
# How long the systemctl stub waits before it stops a scope, in the row whose
# leftovers must be gone before the slot is free.
readonly STOP_DELAY_ROW_S=0.5
readonly MISSING_COMMAND=checks-test-no-such-command
# The command most rows here run: it appends a line to $T/runs, then exits with
# the status it is given, so a row counts how often it ran.
# shellcheck disable=SC2016  # $1 and $2 are the inner shell's, by design
COUNT_RUN_AND_EXIT=(bash -c 'printf "run\n" >>"$1"; exit "$2"' _ "$T/runs")
# A command that says it is running ($T/ready), then sleeps until stopped.
# shellcheck disable=SC2016  # $1 is the inner shell's, by design
READY_THEN_SLEEP=(bash -c ': >"$1"; exec sleep 30' _ "$T/ready")

# scope_root — admission_root, with $T/runs empty (so a command that never ran
# counts 0) and this section's other per-row files removed.
scope_root() {
    admission_root
    : >"$T/runs" || cannot_run "emptying $T/runs"
    rm -f "$T/left_alive_at_release"
}
# logged NEEDLE — prints 1 when a line of the root's stub log holds NEEDLE as a
# fixed string, else 0; `no-log` when no stub has logged anything.
logged() {
    local stub_log="$ROOT/stub.log"
    [[ -r $stub_log ]] || { printf no-log; return; }
    grep -qF -- "$1" "$stub_log"
    case $? in
        0) printf 1 ;;
        1) printf 0 ;;
        *) printf unreadable ;;
    esac
}
# logged_count STUB — prints how many calls of STUB (systemd-run or systemctl)
# the root's stub log holds; `no-log` when no stub has logged anything.
logged_count() {
    local stub_log="$ROOT/stub.log"
    [[ -r $stub_log ]] || { printf no-log; return; }
    awk -v stub="$1" '$1 == stub { calls++ } END { print calls + 0 }' "$stub_log"
}
# logged_unit — prints the unit the root's first systemd-run call asked for,
# its --unit= (without .scope); nothing when there was none.
logged_unit() {
    local stub_log="$ROOT/stub.log"
    [[ -r $stub_log ]] || return 0
    awk '$1 == "systemd-run" { for (i = 2; i <= NF; i++) if ($i ~ /^--unit=/) { print substr($i, 8); exit } }' \
        "$stub_log"
}
# set_slice_limits HIGH MAX SWAP_MAX CPU_WEIGHT — rewrites the four limit files
# of the root's checks.slice.
set_slice_limits() {
    local slice_dir="$ROOT/cgroup/$CONTAINED_SLICE_NAME"
    {
        printf '%s\n' "$1" >"$slice_dir/memory.high" &&
        printf '%s\n' "$2" >"$slice_dir/memory.max" &&
        printf '%s\n' "$3" >"$slice_dir/memory.swap.max" &&
        printf '%s\n' "$4" >"$slice_dir/cpu.weight"
    } || cannot_run "writing the limits of $slice_dir"
}
# run_record_has_child — succeeds when a run record in RUNS_DIR names its
# child: the call holds the slot and has started its run.
run_record_has_child() {
    local record_path
    for record_path in "$RUNS_DIR"/[0-9]*-[0-9]*; do
        [[ -n $(ticket_field "$record_path" child_pid) ]] && return 0
    done
    return 1
}
# note_leftover_at_release — waits for a run to have its child, then blocks on
# the slot until it is free, and writes to $T/left_alive_at_release whether a
# pid listed in $T/left still lives at that moment: yes, no, or what
# count_alive printed instead of a number.
note_leftover_at_release() {
    local alive_count verdict
    wait_for "$TRIGGER_TIMEOUT_S" run_record_has_child || cannot_run "no run record named its child"
    flock "$SLOT" true || cannot_run "flock on $SLOT"
    alive_count=$(count_alive "$T/left")
    case $alive_count in
        0) verdict=no ;;
        [1-9]*) verdict=yes ;;
        *) verdict=$alive_count ;;
    esac
    printf '%s' "$verdict" >"$T/left_alive_at_release"
}
# file_text FILE — prints FILE's text; `no-file` when it cannot be read.
file_text() {
    if [[ -r $1 ]]; then cat -- "$1"; else printf no-file; fi
}

# --- nested calls: CHECKS_ADMITTED --------------------------------------------
# A row whose call should be nested registers a hold first, with a short wait
# limit: a call that is not nested then takes a ticket, waits, and gives up at
# 75 instead of running.
admission_root
hold_machine
export CHECKS_TEST_MAX_WAIT_S=$SHORT_MAX_WAIT_S
place_self_in_scope "$CONTAINED_SLICE_NAME" "$ADMITTED_UNIT"
rc=$(run_checks_admitted "$ADMITTED_UNIT" -- "${MARK_RAN[@]}")
check "a nested call inside an admitted scope runs at once, journaled nested, with no ticket or record" \
      "$rc:$(ran_marker):$(journal_has nested):$(journal_has started)" "0:yes:1:0"

admission_root
rc=$(run_checks_admitted "$ADMITTED_UNIT" -- "${MARK_RAN[@]}")
check "a stale scope CHECKS_ADMITTED is a fresh call, journaled stale-admission" \
      "$rc:$(ran_marker):$(journal_has stale-admission):$(journal_has started)" "0:yes:1:1"

# This shell is an ancestor of every call: the call's parent is the $(…) that
# runs it, a child of this shell.
admission_root
hold_machine
export CHECKS_TEST_MAX_WAIT_S=$SHORT_MAX_WAIT_S
rc=$(run_checks_admitted "pid:$$:$(pid_start_time "$$")" -- "${MARK_RAN[@]}")
check "a pid CHECKS_ADMITTED naming a live ancestor is nested" \
      "$rc:$(ran_marker):$(journal_has nested):$(journal_has started)" "0:yes:1:0"

admission_root
export STUB_SCOPE_FAIL=1
rc=$(run_checks -- "$CHECKS_COMMAND" -- true)
check "checks -- checks -- x run in place: the inner call is the admitted child itself, and nested" \
      "$rc:$(journal_has nested):$(journal_has stale-admission)" "0:1:0"

# Its twin through the scope: the inner stage exports CHECKS_ADMITTED as the
# scope's unit, and the stub places the call in that scope.
admission_root
rc=$(run_checks -- "$CHECKS_COMMAND" -- true)
check "checks -- checks -- x through a scope: the inner call is inside the admitted scope, and nested" \
      "$rc:$(journal_has nested):$(journal_has stale-admission):$(journal_field contained)" "0:1:0:yes"

admission_root
start_sleeper
rc=$(run_checks_admitted "pid:$SLEEPER_PID:$(pid_start_time "$SLEEPER_PID")" -- true)
kill "$SLEEPER_PID"
wait "$SLEEPER_PID"
check "a pid CHECKS_ADMITTED naming a live process that is not an ancestor is stale" \
      "$rc:$(journal_has stale-admission):$(journal_has nested)" "0:1:0"

admission_root
rc=$(run_checks_admitted "pid:$$:$(( $(pid_start_time "$$") + 1 ))" -- true)
check "a pid CHECKS_ADMITTED whose start time differs is stale" \
      "$rc:$(journal_has stale-admission):$(journal_has nested)" "0:1:0"

admission_root
place_self_in_scope "$CONTAINED_SLICE_NAME" "$ADMITTED_UNIT"
rc=$(run_checks_admitted "$ADMITTED_UNIT" --exclusive -- "${MARK_RAN[@]}")
check "--exclusive nested in a contained run is refused, exit 64" \
      "$rc:$(ran_marker):$(out_has 'would measure its throttle')" "64:not-run:1"

# --- what is asked of systemd-run -----------------------------------------------
scope_root
run_checks -- true >/dev/null
# RuntimeMaxSec: MAX_RUN_S (7200) plus RUN_LIMIT_BACKSTOP_S (300), in ms.
check "the scope is asked for with the slice, run limit backstop, stop timeout and OOM policy" \
      "$(logged 'RuntimeMaxSec=7500000ms'):$(logged 'TimeoutStopSec=10'):$(logged 'OOMPolicy=kill'):$(logged 'slice=checks.slice')" \
      "1:1:1:1"

scope_root
run_checks --exclusive -- true >/dev/null
check "an exclusive run asks for app.slice, never checks.slice" \
      "$(logged 'slice=app.slice'):$(logged 'slice=checks.slice')" "1:0"

# Without --description, systemd describes the scope by its whole command line
# and journals it. The argument is no subcommand and no file, so the label is
# `true`; the needle ends at the next option, so nothing more can follow it.
scope_root
run_checks -- true --token=fixture-value >/dev/null
check "the scope is described by the run's label, never by its command line" \
      "$(logged '--description=checks: true --slice=')" "1"

# A label with a newline left in it would split the stub's one-line log entry.
scope_root
run_checks --label $'nightly\tsuite\nrun' -- true >/dev/null
check "a --label's tab and newline reach the scope's description as spaces" \
      "$(logged '--description=checks: nightly suite run --slice=')" "1"

# --- the outer stage never reruns a command -------------------------------------
scope_root
rc=$(run_checks -- "${COUNT_RUN_AND_EXIT[@]}" 1)
check "the command exits 1 inside a working scope: run once, status 1" "$rc:$(wc -l < "$T/runs")" "1:1"

scope_root
export STUB_SCOPE_FAIL=1
rc=$(run_checks -- "${COUNT_RUN_AND_EXIT[@]}" 0)
check "no scope made (systemd-run exits 1, ran nothing): runs once in place, journaled contained=no" \
      "$rc:$(wc -l < "$T/runs"):$(journal_has 'contained=no')" "0:1:1"

scope_root
export STUB_BREAK_INNER=1
rc=$(run_checks -- "${COUNT_RUN_AND_EXIT[@]}" 0)
check "an inner stage that cannot write runs nothing; the command runs once, in place" \
      "$rc:$(wc -l < "$T/runs"):$(journal_has 'contained=no')" "0:1:1"

scope_root
export STUB_RECORD_FORMAT=$UNKNOWN_RECORD_FORMAT
rc=$(run_checks -- "${COUNT_RUN_AND_EXIT[@]}" 0)
check "a record format the inner stage does not know: it runs nothing, the command runs once in place" \
      "$rc:$(wc -l < "$T/runs"):$(journal_has 'contained=no')" "0:1:1"

# --- the placement proof --------------------------------------------------------
scope_root
heavy_rc=$(run_checks -- true)
heavy_contained=$(journal_field contained)
scope_root
rc=$(run_checks --exclusive -- true)
check "slice limits as expected: journaled contained=yes; an exclusive run: contained=scope" \
      "$heavy_rc:$heavy_contained:$rc:$(journal_field contained)" "0:yes:0:scope"

scope_root
set_slice_limits max max max "$UNLIMITED_CPU_WEIGHT"
rc=$(run_checks -- "${MARK_RAN[@]}")
check "a slice with no limits: runs, prints it, journaled limits-mismatch with the values" \
      "$rc:$(ran_marker):$(out_has 'memory.max=max'):$(journal_field contained):$(journal_field detail)" \
      "0:yes:1:limits-mismatch:memory.high=max memory.max=max memory.swap.max=max cpu.weight=$UNLIMITED_CPU_WEIGHT"

scope_root
export STUB_WRONG_SLICE=1
rc=$(run_checks -- "${MARK_RAN[@]}")
misplaced_path="/user.slice/user-$UID.slice/user@$UID.service/$MISPLACED_SLICE_NAME/$(logged_unit).scope"
check "a scope outside the expected slice: runs, prints it, journaled misplaced with the path" \
      "$rc:$(ran_marker):$(out_has "$misplaced_path"):$(journal_field contained):$(journal_field detail)" \
      "0:yes:1:misplaced:$misplaced_path"

scope_root
run_checks -- true >/dev/null
check "the inner stage records the peak" "$(journal_field peak_mib)" 512

# --- what a run leaves behind ---------------------------------------------------
scope_root
# shellcheck disable=SC2016  # $! and $1 are the inner shell's, by design
run_checks -- bash -c 'sleep 300 & echo "$!" >"$1"; sleep 300 & echo "$!" >>"$1"' _ "$T/left" >/dev/null
check "what a run leaves behind is stopped before the slot is released" \
      "$(logged 'stop checks-'):$(count_alive "$T/left"):$(journal_field leftovers):$(wait_for "$GONE_TIMEOUT_S" grep -q 'populated 0' "$ROOT/cgroup/checks.slice/cgroup.events" && echo emptied || echo 'still populated')" \
      "1:0:2:emptied"

scope_root
export STUB_STOP_DELAY_S=$STOP_DELAY_ROW_S
note_leftover_at_release &
release_helper_pid=$!
# shellcheck disable=SC2016  # $! and $1 are the inner shell's, by design
run_checks -- bash -c 'sleep 300 & echo "$!" >"$1"' _ "$T/left" >/dev/null
wait "$release_helper_pid"
check "the leftovers are gone before the slot is free" "$(file_text "$T/left_alive_at_release")" no

scope_root
# shellcheck disable=SC2016  # $! and $1 are the inner shell's, by design
run_checks --label "$LEFTOVER_ROW_LABEL" -- bash -c 'sleep 300 & echo "$!" >"$1"; sleep 300 & echo "$!" >>"$1"' _ "$T/left" >/dev/null
check "what a run leaves in its scope is said on stderr, with the label and the count" \
      "$(out_has "checks: $LEFTOVER_ROW_LABEL — stopped 2 processes the command left running when it returned"):$(journal_field contained)" \
      "1:yes"

scope_root
run_checks -- true >/dev/null
check "a run that leaves nothing behind prints no line about leftovers" \
      "$(out_has 'the command left running when it returned'):$(journal_field leftovers)" "0:0"

# --- OOM kills, SIGKILLs, the run limit, stops from outside ----------------------
scope_root
export STUB_OOM_KILL=1
rc=$(run_checks -- sleep 30)
check "an OOM kill is read from the slice: exit 137, journaled oom-kill, says the 8G ceiling, no peak" \
      "$rc:$(journal_has oom-kill):$(out_has '8G ceiling'):$(journal_field peak_mib)" "137:1:1:"

scope_root
export STUB_OOM_KILL=1
rc=$(run_checks --exclusive -- sleep 30)
check "an exclusive run's OOM kill says the count is app.slice's, shared with the sessions" \
      "$rc:$(journal_has oom-kill):$(out_has 'shared with the sessions')" "137:1:1"

scope_root
export STUB_SIGKILL=1
rc=$(run_checks -- sleep 30)
check "a SIGKILL the slice did not count is not an OOM kill, and points to systemd-oomd" \
      "$rc:$(journal_has oom-kill):$(out_has systemd-oomd)" "137:0:1"

scope_root
export CHECKS_TEST_MAX_RUN_S=$ROW_RUN_LIMIT_S
rc=$(run_checks -- sleep 30)
check "a run past the run limit: the scope is stopped, exit 124, journaled run-limit" \
      "$rc:$(logged 'stop checks-'):$(journal_has run-limit)" "124:1:1"

scope_root
start_checks_background -- "${READY_THEN_SLEEP[@]}"
wait_for "$TRIGGER_TIMEOUT_S" test -e "$T/ready"
"$SYSTEMCTL_STUB" --user stop "$(logged_unit).scope"
wait "$background_checks_pid"
rc=$?
check "a scope stopped from outside reads as a failure, never a pass" "$rc" 143

scope_root
start_checks_background -- "${READY_THEN_SLEEP[@]}"
wait_for "$TRIGGER_TIMEOUT_S" test -e "$T/ready"
kill -TERM "$background_checks_pid"
wait "$background_checks_pid"
rc=$?
check "SIGTERM while running stops the scope, releases the slot, exit 143, journaled interrupted" \
      "$rc:$(logged 'stop checks-'):$(flock -n "$SLOT" true; echo $?):$(journal_has interrupted)" "143:1:0:1"

# --- the command, through the scope: arguments, stdin, dispositions, descriptors --
# Each row also reads the run's `contained`: one that fell back to running in
# place would pass the rest of the row without testing the scope.
scope_root
# shellcheck disable=SC2016  # '$x' is an argument that must arrive unexpanded
check "arguments arrive byte for byte, through the scope" \
      "$(run_checks_stdout -- printf '%s|' 'a b' '*' '$x'):$(journal_field contained)" 'a b|*|$x|:yes'

# systemd-run expands `$$`, `${NAME}` and a word `$NAME` itself unless told
# --expand-environment=no; the stub does the same (stub_expand_words). HOME is
# set wherever the stub runs, so an expanded word would read as a path.
scope_root
# shellcheck disable=SC2016  # the words must arrive unexpanded
check "no \$ in the command's words is expanded on the way into the scope" \
      "$(run_checks_stdout -- printf '%s|' '$$' '${HOME}' '$HOME'):$(journal_field contained)" '$$|${HOME}|$HOME|:yes'

scope_root
check "stdin reaches the command, through the scope" \
      "$(printf hello | run_checks_stdout -- cat):$(journal_field contained)" "hello:yes"

scope_root
rc=$(run_checks_stdin_closed -- "${NOTE_STDIN[@]}")
check "a call with its stdin closed runs its command through the scope, on /dev/null" \
      "$rc:$(command_stdin):$(journal_field contained)" "0:/dev/null:yes"

scope_root
# shellcheck disable=SC2016  # an awk program, not a shell expression
check "through the scope, the command starts with the signal dispositions checks was given" \
      "$(run_checks_stdout -- awk '/^SigIgn/{print $2}' /proc/self/status):$(journal_field contained)" \
      "$(awk '/^SigIgn/{print $2}' /proc/self/status):yes"

scope_root
# shellcheck disable=SC2016  # $$ and $1 are the inner shell's, by design
rc=$(run_checks -- bash -c 'ls -l "/proc/$$/fd/" >"$1"' _ "$T/fds")
check "the command holds no descriptor of the slot, through the scope" \
      "$rc:$(( $(grep -c ' -> ' "$T/fds") >= 3 )):$(grep -c 'slot.lock' "$T/fds"):$(journal_field contained)" "0:1:0:yes"

# --- Review Focus 5: a command that does not exist -------------------------------
scope_root
rc=$(run_checks -- "$MISSING_COMMAND")
check "a missing command exits 127 once and is not rerun" \
      "$rc:$(logged_count systemd-run):$(journal_has 'contained=no'):$(grep -c 'not found' "$T/out")" "127:1:0:1"

# --- a run starved of memory ----------------------------------------------------
section "a run starved of memory"

# What checks.slice read during the run that held the queue for 66 minutes on
# 2026-12-08: at MemoryHigh, with MemorySwapMax used up, of which the run's own
# peak was 1.2G. The pressure is the whole machine's at 21:50 that evening: the
# run's own was read only once, as an avg300 (12.71).
readonly STARVED_CASE_MEMORY_BYTES=6443405312
readonly STARVED_CASE_SWAP_BYTES=2147344384
readonly STARVED_CASE_RUN_SWAP_BYTES=1288490188
readonly STARVED_CASE_FULL_AVG60=12.88
# The machine's pressure, rounded up, during the healthy run of 2026-12-09: it
# reached both limits, ran for 1 h 53 min and passed.
readonly HEALTHY_CASE_FULL_AVG60=0.20
# The least that counts as at each limit, 98% of it rounded up to a byte, and
# the least stall that counts; each less one step does not.
readonly LEAST_STARVED_MEMORY_BYTES=6313601926
readonly LEAST_STARVED_SWAP_BYTES=2104533976
readonly LEAST_STARVED_FULL_AVG60=3.00
readonly MOST_HEALTHY_FULL_AVG60=2.99
# A stall whose digits, read together, start with zeros and hold an 8: not a
# number at all to arithmetic that takes a leading zero for octal.
readonly LEADING_ZEROS_FULL_AVG60=0.08
# Half of the swap in use: from here up, the run itself is what to change.
readonly HALF_STARVED_CASE_SWAP_BYTES=$(( STARVED_CASE_SWAP_BYTES / 2 ))
# Ten minutes, written down here for the same reason as the slice values.
readonly EXPECTED_MAX_STARVED_MS=600000
readonly ROW_STARVED_LIMIT_S=1
# A healthy run here outlasts ROW_STARVED_LIMIT_S by several polls.
readonly OUTLASTS_STARVED_LIMIT_S=2.5
# How long a run that must be stopped as starved would last if it were not: far
# past ROW_STARVED_LIMIT_S, and short, so that a broken rule fails these rows
# without holding the caller's slot for minutes.
readonly UNSTOPPED_STARVED_RUN_S=15
# systemctl's status for a unit that is not loaded, as the stub returns it.
readonly UNIT_NOT_LOADED_STATUS=5
# A starved run here ends long before this limit.
readonly WIDE_STARVED_LIMIT_S=60
readonly ONE_POLL_MS=200
# One poll this long finds a run past a run limit and a starved limit of
# ROW_STARVED_LIMIT_S each, with neither crossed at the poll before.
readonly POLL_PAST_BOTH_LIMITS_S=2

# set_slice_use MEMORY_BYTES SWAP_BYTES — rewrites what the root's checks.slice
# uses.
set_slice_use() {
    local slice_dir="$ROOT/cgroup/$CONTAINED_SLICE_NAME"
    {
        printf '%s\n' "$1" >"$slice_dir/memory.current" &&
        printf '%s\n' "$2" >"$slice_dir/memory.swap.current"
    } || cannot_run "writing the use of $slice_dir"
}
# modelled_scope_root — scope_root, with MODELLED_SCOPE_DIR a scope of its own in
# checks.slice, for the rows that call starvation.sh in this shell.
modelled_scope_root() {
    scope_root
    MODELLED_SCOPE_DIR="$ROOT/cgroup/$CONTAINED_SLICE_NAME/$ADMITTED_UNIT"
    mkdir "$MODELLED_SCOPE_DIR" || cannot_run "making $MODELLED_SCOPE_DIR"
}
# set_full_avg60 PERCENT — writes the modelled scope's memory.pressure, with
# PERCENT as its `full avg60` and every other average 99.00.
set_full_avg60() {
    printf 'some avg10=99.00 avg60=99.00 avg300=99.00 total=1\nfull avg10=99.00 avg60=%s avg300=99.00 total=1\n' \
        "$1" >"$MODELLED_SCOPE_DIR/memory.pressure" || cannot_run "writing $MODELLED_SCOPE_DIR/memory.pressure"
}
# starved_or_not — prints `starved` when run_is_starved says so of the modelled
# scope, else `not`; then anything it wrote to stderr.
starved_or_not() {
    if run_is_starved "$MODELLED_SCOPE_DIR" 2>"$T/starved_err"; then printf starved; else printf not; fi
    cat "$T/starved_err"
}
# modelled_state MEMORY_BYTES SWAP_BYTES FULL_AVG60 — starved_or_not, once the
# model reads these.
modelled_state() {
    set_slice_use "$1" "$2"
    set_full_avg60 "$3"
    starved_or_not
}
# What starved_detail prints for a run whose starved time never broke.
readonly UNBROKEN_STARVED_FIELDS='starved_s=N starved_total_s=N starved_breaks=0'
# starved_detail — prints the journal's last `detail`, the seconds in its
# `starved_s` (at least one) as N, and in its `starved_total_s` too when they are
# the same, as they are for a run whose starved time never broke.
starved_detail() {
    journal_field detail |
        sed -E 's/starved_s=([1-9][0-9]*\.[0-9]{3}) starved_total_s=\1 /starved_s=N starved_total_s=N /'
}
# set_starving_use — makes the modelled run read as starved: both limits reached
# as on 2026-12-08, with that day's stall.
set_starving_use() {
    set_slice_limits "$EXPECTED_SLICE_MEMORY_HIGH_BYTES" "$EXPECTED_SLICE_MEMORY_MAX_BYTES" \
                     "$EXPECTED_SLICE_MEMORY_SWAP_MAX_BYTES" "$EXPECTED_SLICE_CPU_WEIGHT"
    set_slice_use "$STARVED_CASE_MEMORY_BYTES" "$STARVED_CASE_SWAP_BYTES"
    set_full_avg60 "$STARVED_CASE_FULL_AVG60"
}
# count_starving_polls COUNT — counts COUNT polls of the modelled run, starving.
count_starving_polls() {
    local poll_number
    set_starving_use
    for (( poll_number = 0; poll_number < $1; poll_number++ )); do
        count_starved_poll "$MODELLED_SCOPE_DIR"
    done
}
# starved_fields — prints what the end event's detail says of the modelled run's
# starved time. Call it in a $(…) only: it loads timer.sh, which the rest of the
# table does not call in this shell.
starved_fields() {
    # shellcheck source=SCRIPTDIR/../lib/timer.sh
    source "$CHECKS_LIB_DIR/timer.sh" || cannot_run "loading timer.sh"
    starved_time_text || printf 'starved_time_text failed'
}
# starved_run_root — scope_root, with the slice and the scope of every run in it
# reading as on 2026-12-08, and a short limit on how long a run may starve.
starved_run_root() {
    scope_root
    set_slice_use "$STARVED_CASE_MEMORY_BYTES" "$STARVED_CASE_SWAP_BYTES"
    export STUB_FULL_AVG60=$STARVED_CASE_FULL_AVG60
    export STUB_RUN_SWAP_BYTES=$STARVED_CASE_RUN_SWAP_BYTES
    export CHECKS_TEST_MAX_STARVED_S=$ROW_STARVED_LIMIT_S
}

# The state table of one poll.
modelled_scope_root
check "at the limit, swap full and stalled, as on 2026-12-08: starved" \
      "$(modelled_state "$STARVED_CASE_MEMORY_BYTES" "$STARVED_CASE_SWAP_BYTES" "$STARVED_CASE_FULL_AVG60")" starved
check "exactly at all three thresholds: starved" \
      "$(modelled_state "$LEAST_STARVED_MEMORY_BYTES" "$LEAST_STARVED_SWAP_BYTES" "$LEAST_STARVED_FULL_AVG60")" starved
check "at the limit and stalled, with swap free, or a byte under its threshold: not starved" \
      "$(modelled_state "$STARVED_CASE_MEMORY_BYTES" 0 "$STARVED_CASE_FULL_AVG60"):$(
         modelled_state "$STARVED_CASE_MEMORY_BYTES" "$(( LEAST_STARVED_SWAP_BYTES - 1 ))" "$STARVED_CASE_FULL_AVG60")" \
      "not:not"
check "below the limit, or a byte under its threshold, with swap full and stalled: not starved" \
      "$(modelled_state 0 "$STARVED_CASE_SWAP_BYTES" "$STARVED_CASE_FULL_AVG60"):$(
         modelled_state "$(( LEAST_STARVED_MEMORY_BYTES - 1 ))" "$STARVED_CASE_SWAP_BYTES" "$STARVED_CASE_FULL_AVG60")" \
      "not:not"
check "at both limits but hardly stalled, as on 2026-12-09, or just under the threshold: not starved" \
      "$(modelled_state "$STARVED_CASE_MEMORY_BYTES" "$STARVED_CASE_SWAP_BYTES" "$HEALTHY_CASE_FULL_AVG60"):$(
         modelled_state "$STARVED_CASE_MEMORY_BYTES" "$STARVED_CASE_SWAP_BYTES" "$MOST_HEALTHY_FULL_AVG60")" \
      "not:not"
check "a stall whose digits start with zeros, such as 0.08, is read as a decimal number: not starved" \
      "$(modelled_state "$STARVED_CASE_MEMORY_BYTES" "$STARVED_CASE_SWAP_BYTES" "$LEADING_ZEROS_FULL_AVG60")" not

# The limits come from the slice itself, so one without them starves nothing.
set_slice_limits max "$EXPECTED_SLICE_MEMORY_MAX_BYTES" "$EXPECTED_SLICE_MEMORY_SWAP_MAX_BYTES" "$EXPECTED_SLICE_CPU_WEIGHT"
no_memory_limit_state=$(modelled_state "$STARVED_CASE_MEMORY_BYTES" "$STARVED_CASE_SWAP_BYTES" "$STARVED_CASE_FULL_AVG60")
set_slice_limits "$EXPECTED_SLICE_MEMORY_HIGH_BYTES" "$EXPECTED_SLICE_MEMORY_MAX_BYTES" max "$EXPECTED_SLICE_CPU_WEIGHT"
no_swap_limit_state=$(modelled_state "$STARVED_CASE_MEMORY_BYTES" "$STARVED_CASE_SWAP_BYTES" "$STARVED_CASE_FULL_AVG60")
check "a slice with no memory.high, or no memory.swap.max: not starved" \
      "$no_memory_limit_state:$no_swap_limit_state" "not:not"
set_slice_limits "$EXPECTED_SLICE_MEMORY_HIGH_BYTES" "$EXPECTED_SLICE_MEMORY_MAX_BYTES" 0 "$EXPECTED_SLICE_CPU_WEIGHT"
check "a slice allowed no swap has used up what it has: at the limit and stalled, starved" \
      "$(modelled_state "$STARVED_CASE_MEMORY_BYTES" 0 "$STARVED_CASE_FULL_AVG60")" starved

# Doubt never stops a run: each file in turn is missing, then the pressure is
# one no kernel writes. Nothing is printed: it would repeat at every poll.
modelled_scope_root
states_in_doubt=''
for doubtful_file in "$ROOT/cgroup/$CONTAINED_SLICE_NAME"/memory.{current,high,swap.current,swap.max} \
                     "$MODELLED_SCOPE_DIR/memory.pressure"; do
    set_slice_limits "$EXPECTED_SLICE_MEMORY_HIGH_BYTES" "$EXPECTED_SLICE_MEMORY_MAX_BYTES" \
                     "$EXPECTED_SLICE_MEMORY_SWAP_MAX_BYTES" "$EXPECTED_SLICE_CPU_WEIGHT"
    set_slice_use "$STARVED_CASE_MEMORY_BYTES" "$STARVED_CASE_SWAP_BYTES"
    set_full_avg60 "$STARVED_CASE_FULL_AVG60"
    rm "$doubtful_file" || cannot_run "removing $doubtful_file"
    states_in_doubt+="$(starved_or_not):"
done
check "a file that cannot be read, or a pressure that cannot be parsed: not starved, and nothing printed" \
      "$states_in_doubt$(modelled_state "$STARVED_CASE_MEMORY_BYTES" "$STARVED_CASE_SWAP_BYTES" lots)" \
      "not:not:not:not:not:not"

# The run's own share of the swap is told, and decides nothing.
modelled_scope_root
set_slice_use "$STARVED_CASE_MEMORY_BYTES" "$STARVED_CASE_SWAP_BYTES"
set_full_avg60 "$STARVED_CASE_FULL_AVG60"
run_is_starved "$MODELLED_SCOPE_DIR"
check "a run whose own swap cannot be read is starved all the same, and its readings say so" \
      "$?:$(starved_readings_text | grep -o 'run_swap=[^ ]*')" "0:run_swap=unreadable"

# How polls add up. POLL_ELAPSED_MS is what timer.sh sets before each count.
modelled_scope_root
# shellcheck disable=SC2034  # count_starved_poll reads it
POLL_ELAPSED_MS=$ONE_POLL_MS
set_slice_use "$STARVED_CASE_MEMORY_BYTES" "$STARVED_CASE_SWAP_BYTES"
set_full_avg60 "$STARVED_CASE_FULL_AVG60"
reset_starved_time
for (( poll = 0; poll < 3; poll++ )); do count_starved_poll "$MODELLED_SCOPE_DIR"; done
stretches="$STARVED_MS/$LONGEST_STARVED_MS"
set_full_avg60 "$HEALTHY_CASE_FULL_AVG60"
count_starved_poll "$MODELLED_SCOPE_DIR"
stretches+=" $STARVED_MS/$LONGEST_STARVED_MS"
set_full_avg60 "$STARVED_CASE_FULL_AVG60"
count_starved_poll "$MODELLED_SCOPE_DIR"
stretches+=" $STARVED_MS/$LONGEST_STARVED_MS"
check "starved polls add up, one that is not starts the count again, and the longest stretch is kept" \
      "$stretches" "600/600 0/600 200/600"

# What the journal keeps of a count that broke: the total, the breaks and the
# signs that were missing. Each sign in turn dips under its threshold by the
# least step, and the run starves again after it.
modelled_scope_root
reset_starved_time
count_starved_poll "$MODELLED_SCOPE_DIR"
never_starved_fields=$(starved_fields)
set_starving_use
set_slice_use 0 0
count_starved_poll "$MODELLED_SCOPE_DIR"
before_starving_fields=$(starved_fields)
check "a run that has not starved yet breaks nothing: no field in its detail" \
      "$never_starved_fields:$before_starving_fields" ":"
count_starving_polls 3
unbroken_fields=$(starved_fields)
set_slice_use "$(( LEAST_STARVED_MEMORY_BYTES - 1 ))" "$STARVED_CASE_SWAP_BYTES"
count_starved_poll "$MODELLED_SCOPE_DIR"
fields_after_each_dip=$(starved_fields)
count_starving_polls 1
set_slice_use "$STARVED_CASE_MEMORY_BYTES" "$(( LEAST_STARVED_SWAP_BYTES - 1 ))"
count_starved_poll "$MODELLED_SCOPE_DIR"
fields_after_each_dip+=" | $(starved_fields)"
count_starving_polls 2
set_full_avg60 "$MOST_HEALTHY_FULL_AVG60"
count_starved_poll "$MODELLED_SCOPE_DIR"
fields_after_each_dip+=" | $(starved_fields)"
count_starving_polls 1
check "starved without a break: the total is the longest stretch, and no break" \
      "$unbroken_fields" "starved_s=0.600 starved_total_s=0.600 starved_breaks=0"
check "each sign that dips breaks the count under its own name, and the total holds every stretch" \
      "$fields_after_each_dip | $(starved_fields)" \
      "starved_s=0.600 starved_total_s=0.600 starved_breaks=1 breaks_memory=1 | starved_s=0.600 starved_total_s=0.800 starved_breaks=2 breaks_memory=1 breaks_swap=1 | starved_s=0.600 starved_total_s=1.200 starved_breaks=3 breaks_memory=1 breaks_swap=1 breaks_stall=1 | starved_s=0.600 starved_total_s=1.400 starved_breaks=3 breaks_memory=1 breaks_swap=1 breaks_stall=1"

# Only the first poll of a dip breaks the count: the polls after it find nothing
# counted, whichever sign they miss.
set_slice_use "$STARVED_CASE_MEMORY_BYTES" 0
count_starved_poll "$MODELLED_SCOPE_DIR"
count_starved_poll "$MODELLED_SCOPE_DIR"
set_full_avg60 "$HEALTHY_CASE_FULL_AVG60"
count_starved_poll "$MODELLED_SCOPE_DIR"
check "a dip of several polls is one break, under the sign its first poll missed" \
      "$(starved_fields)" \
      "starved_s=0.600 starved_total_s=1.400 starved_breaks=4 breaks_memory=1 breaks_swap=2 breaks_stall=1"

reset_starved_time
check "the next run starts with no starved time and no break" "$(starved_fields)" ""
count_starving_polls 1
set_slice_use 0 0
set_full_avg60 "$HEALTHY_CASE_FULL_AVG60"
count_starved_poll "$MODELLED_SCOPE_DIR"
check "a break in which every sign was missing is one break, counted under each" \
      "$(starved_fields)" \
      "starved_s=0.200 starved_total_s=0.200 starved_breaks=1 breaks_memory=1 breaks_swap=1 breaks_stall=1"

# Doubt breaks the count as it always did, and is never called a dip.
reset_starved_time
for doubtful_file in "$ROOT/cgroup/$CONTAINED_SLICE_NAME"/memory.{current,high,swap.current,swap.max} \
                     "$MODELLED_SCOPE_DIR/memory.pressure"; do
    count_starving_polls 1
    rm "$doubtful_file" || cannot_run "removing $doubtful_file"
    count_starved_poll "$MODELLED_SCOPE_DIR"
done
check "a break because a file could not be read is counted as unread, under no sign" \
      "$(starved_fields)" "starved_s=0.200 starved_total_s=1.000 starved_breaks=5 breaks_unread=5"
reset_starved_time
count_starving_polls 1
rm "$ROOT/cgroup/$CONTAINED_SLICE_NAME/memory.current" "$MODELLED_SCOPE_DIR/memory.pressure" ||
    cannot_run "removing two files of the model"
set_slice_limits "$EXPECTED_SLICE_MEMORY_HIGH_BYTES" "$EXPECTED_SLICE_MEMORY_MAX_BYTES" max "$EXPECTED_SLICE_CPU_WEIGHT"
count_starved_poll "$MODELLED_SCOPE_DIR"
check "several files that could not be read at once, a limit of max among them, are one unread break" \
      "$(starved_fields)" "starved_s=0.200 starved_total_s=0.200 starved_breaks=1 breaks_unread=1"
reset_starved_time
count_starving_polls 1
rm "$ROOT/cgroup/$CONTAINED_SLICE_NAME/memory.current" || cannot_run "removing the model's memory.current"
printf '0\n' >"$ROOT/cgroup/$CONTAINED_SLICE_NAME/memory.swap.current" || cannot_run "writing the model's swap"
count_starved_poll "$MODELLED_SCOPE_DIR"
unread_beside_a_dip=$(starved_fields)
count_starving_polls 1
set_slice_limits "$EXPECTED_SLICE_MEMORY_HIGH_BYTES" "$EXPECTED_SLICE_MEMORY_MAX_BYTES" max "$EXPECTED_SLICE_CPU_WEIGHT"
set_full_avg60 "$HEALTHY_CASE_FULL_AVG60"
count_starved_poll "$MODELLED_SCOPE_DIR"
check "a poll that could not read one sign and found another missing is one break, counted under both" \
      "$unread_beside_a_dip | $(starved_fields)" \
      "starved_s=0.200 starved_total_s=0.200 starved_breaks=1 breaks_swap=1 breaks_unread=1 | starved_s=0.200 starved_total_s=0.400 starved_breaks=2 breaks_swap=1 breaks_stall=1 breaks_unread=2"

scope_root
# shellcheck disable=SC2153  # MAX_STARVED_MS is set by config.sh
check "a run may starve for ten minutes in a row" "$MAX_STARVED_MS" "$EXPECTED_MAX_STARVED_MS"

# The same, through a call.
starved_run_root
rc=$(run_checks -- sleep "$UNSTOPPED_STARVED_RUN_S")
check "a starved run is stopped: exit 122, its scope stopped, the slot free, no record left, one end event, starved" \
      "$rc:$(logged 'stop checks-'):$(flock -n "$SLOT" true; echo $?):$(entry_count "$RUNS_DIR"):$(journal_has starved):$(journal_has ended):$(journal_field exit):$(journal_field contained)" \
      "122:1:0:0:1:0:122:yes"
check "its line on stderr says it starved of memory, where, and what to change" \
      "$(out_has 'stopped: starved of memory for'):$(out_has "memory 6144 of 6144 MiB; swap 2047 of 2048 MiB, 1228 of it this run's own; stalled 12.88% of the last minute"):$(out_has 'fewer parallel jobs'):$(out_has 'left by runs that have ended')" \
      "1:1:1:0"
check "its end event's detail holds how long it starved and what was read" \
      "$(starved_detail)" \
      "memory.current=$STARVED_CASE_MEMORY_BYTES memory.high=$EXPECTED_SLICE_MEMORY_HIGH_BYTES memory.swap.current=$STARVED_CASE_SWAP_BYTES memory.swap.max=$EXPECTED_SLICE_MEMORY_SWAP_MAX_BYTES run_swap=$STARVED_CASE_RUN_SWAP_BYTES full_avg60=$STARVED_CASE_FULL_AVG60 $UNBROKEN_STARVED_FIELDS"

# The same use, but hardly any of the swap is the run's own.
starved_run_root
export STUB_RUN_SWAP_BYTES=0
rc=$(run_checks -- sleep "$UNSTOPPED_STARVED_RUN_S")
check "a run starved by swap that ended runs left is told that, not to run fewer jobs" \
      "$rc:$(out_has "0 of it this run's own"):$(out_has 'left by runs that have ended'):$(out_has 'fewer parallel jobs')" "122:1:1:0"

# Whose swap it is turns at half: one byte under, most of it is not the run's.
advice_around_half=''
for run_swap_bytes in "$(( HALF_STARVED_CASE_SWAP_BYTES - 1 ))" "$HALF_STARVED_CASE_SWAP_BYTES"; do
    starved_run_root
    export STUB_RUN_SWAP_BYTES=$run_swap_bytes
    rc=$(run_checks -- sleep "$UNSTOPPED_STARVED_RUN_S")
    advice_around_half+="$rc:$(out_has 'left by runs that have ended'):$(out_has 'fewer parallel jobs') "
done
check "a starved run with a byte under half of the swap is told of ended runs, with exactly half to do less at once" \
      "$advice_around_half" "122:1:0 122:0:1 "

# The placement check journals the slice's limits when they are wrong, and the
# stop journals two of them again. The command sets those two right, as somebody
# might during a run, so the row also shows which reading is kept.
starved_run_root
export CHECKS_TEST_MAX_STARVED_S=$OUTLASTS_STARVED_LIMIT_S
set_slice_limits "$STARVED_CASE_MEMORY_BYTES" max "$STARVED_CASE_SWAP_BYTES" "$UNLIMITED_CPU_WEIGHT"
# shellcheck disable=SC2016  # expanded by the command's own bash
SET_TWO_LIMITS_THEN_SLEEP=(bash -c 'printf "%s\n" "$2" >"$1/memory.high"; printf "%s\n" "$3" >"$1/memory.swap.max"; exec sleep "$4"'
                           _ "$ROOT/cgroup/$CONTAINED_SLICE_NAME" "$EXPECTED_SLICE_MEMORY_HIGH_BYTES"
                           "$EXPECTED_SLICE_MEMORY_SWAP_MAX_BYTES" "$UNSTOPPED_STARVED_RUN_S")
rc=$(run_checks -- "${SET_TWO_LIMITS_THEN_SLEEP[@]}")
check "a starved run on a slice with the wrong limits: its detail holds each limit once, as read at the stop" \
      "$rc:$(journal_field contained):$(starved_detail)" \
      "122:limits-mismatch:memory.max=max cpu.weight=$UNLIMITED_CPU_WEIGHT memory.current=$STARVED_CASE_MEMORY_BYTES memory.high=$EXPECTED_SLICE_MEMORY_HIGH_BYTES memory.swap.current=$STARVED_CASE_SWAP_BYTES memory.swap.max=$EXPECTED_SLICE_MEMORY_SWAP_MAX_BYTES run_swap=$STARVED_CASE_RUN_SWAP_BYTES full_avg60=$STARVED_CASE_FULL_AVG60 $UNBROKEN_STARVED_FIELDS"

# The record stays as the witness of a run still alive, as at the run limit.
starved_run_root
export STUB_STOP_FAIL=1
rc=$(run_checks -- sleep "$UNSTOPPED_STARVED_RUN_S")
check "a starved run that cannot be stopped: exit 122, its record stays, and its detail still says how long" \
      "$rc:$(run_record_count):$(journal_has starved):$(starved_detail | grep -o 'starved_s=.*')" "122:1:1:$UNBROKEN_STARVED_FIELDS"
unset STUB_STOP_FAIL
# A run that was not stopped as starved has ended by now, which is the row's to
# report: systemctl's "not loaded" is no fault of the table.
"$SYSTEMCTL_STUB" --user stop "$(logged_unit).scope" 2>/dev/null ||
    [[ $? == "$UNIT_NOT_LOADED_STATUS" ]] || cannot_run "stopping the run the row left alive"

# What the limit is for: the call behind a starved run gets its turn. The first
# run starves long enough for the second call to be waiting on it, which the
# second's notices prove. Its journaled reason does not: that is the last one,
# and between the first run's end and the slot's release it is `slot busy`.
starved_run_root
export CHECKS_TEST_MAX_STARVED_S=$OUTLASTS_STARVED_LIMIT_S
start_checks_background --label starving -- "${READY_THEN_SLEEP[@]}"
wait_for "$TRIGGER_TIMEOUT_S" test -e "$T/ready" || cannot_run "the starving run never started"
export CHECKS_TEST_MAX_STARVED_S=$WIDE_STARVED_LIMIT_S
# It claims the largest need, so that it does not fit beside the starving run.
rc=$(run_checks --needs-mib "$LARGEST_NEED_MIB" -- "${MARK_RAN[@]}")
wait "$background_checks_pid"
check "a call queued behind a starved run is admitted once that run is stopped" \
      "$?:$rc:$(ran_marker):$(out_has "waiting: live run: heavy 'starving'")" "122:0:yes:1"

starved_run_root
export STUB_FULL_AVG60=$HEALTHY_CASE_FULL_AVG60
rc=$(run_checks -- sleep "$OUTLASTS_STARVED_LIMIT_S")
check "a run at both limits that hardly stalls is left to finish, with nothing in its detail" \
      "$rc:$(journal_has starved):$(journal_has ended):$(journal_field detail)" "0:0:1:"

starved_run_root
rc=$(run_checks --exclusive -- sleep "$OUTLASTS_STARVED_LIMIT_S")
check "an exclusive run is never stopped for what checks.slice reads" \
      "$rc:$(journal_has starved):$(journal_field contained):$(journal_field detail)" "0:0:scope:"

starved_run_root
export CHECKS_TEST_MAX_STARVED_S=$WIDE_STARVED_LIMIT_S
rc=$(run_checks -- sleep "$OUTLASTS_STARVED_LIMIT_S")
check "a run that starved for less than the limit ends as itself, its longest stretch in the detail" \
      "$rc:$(journal_has ended):$(starved_detail)" "0:1:$UNBROKEN_STARVED_FIELDS"

# The command lets go of the slice's memory for a while, as a build between two
# compilers does, then takes it back. The file is replaced, never truncated, so
# that no poll reads it empty.
starved_run_root
export CHECKS_TEST_MAX_STARVED_S=$WIDE_STARVED_LIMIT_S
# shellcheck disable=SC2016  # expanded by the command's own bash
STARVE_DIP_STARVE=(bash -c 'sleep "$3"; echo 0 >"$1.new"; mv "$1.new" "$1"; sleep "$3"
                            echo "$2" >"$1.new"; mv "$1.new" "$1"; sleep "$3"'
                   _ "$ROOT/cgroup/$CONTAINED_SLICE_NAME/memory.current" "$STARVED_CASE_MEMORY_BYTES"
                   "$OUTLASTS_STARVED_LIMIT_S")
rc=$(run_checks -- "${STARVE_DIP_STARVE[@]}")
broken_run_detail=$(journal_field detail)
longest_then_total=$(sed -E 's/^starved_s=([0-9]+)\.([0-9]{3}) starved_total_s=([0-9]+)\.([0-9]{3}) .*/\1\2 \3\4/' <<<"$broken_run_detail")
check "a run that starves, dips and starves again ends as itself, its total above its longest stretch, the break named" \
      "$rc:$(journal_has ended):$(awk '{ print ($2 > $1 && $1 > 0) }' <<<"$longest_then_total"):${broken_run_detail#*starved_total_s=* }" \
      "0:1:1:starved_breaks=1 breaks_memory=1"

starved_run_root
export CHECKS_TEST_MAX_STARVED_S=$WIDE_STARVED_LIMIT_S
export CHECKS_TEST_MAX_RUN_S=$OUTLASTS_STARVED_LIMIT_S
rc=$(run_checks -- sleep "$LONG_SLEEP_S")
check "the run limit still stops a run that starved for less: exit 124, its longest stretch in the detail" \
      "$rc:$(journal_has run-limit):$(journal_has starved):$(starved_detail)" "124:1:0:$UNBROKEN_STARVED_FIELDS"

starved_run_root
export CHECKS_TEST_POLL_S=$POLL_PAST_BOTH_LIMITS_S
export CHECKS_TEST_MAX_RUN_S=$ROW_STARVED_LIMIT_S
rc=$(run_checks -- sleep "$UNSTOPPED_STARVED_RUN_S")
check "a poll that finds a run past both limits at once ends it at the run limit: exit 124, not 122" \
      "$rc:$(journal_has run-limit):$(journal_has starved):$(starved_detail)" "124:1:0:$UNBROKEN_STARVED_FIELDS"

# How 2026-12-08's two runs ended: someone stopped them.
starved_run_root
export CHECKS_TEST_MAX_STARVED_S=$WIDE_STARVED_LIMIT_S
# The stop is sent once the command runs, then as long again as a stretch the
# row reads: sent a fixed time after the call began, it could come before the
# call had set its traps, on a loaded machine, and nothing was journaled.
start_checks_background --label starving -- "${READY_THEN_SLEEP[@]}"
wait_for "$TRIGGER_TIMEOUT_S" test -e "$T/ready" || cannot_run "the starving run never started"
sleep "$OUTLASTS_STARVED_LIMIT_S"
kill -TERM "$background_checks_pid"
wait "$background_checks_pid"
check "a starving run stopped by hand: exit 143, journaled interrupted, its longest stretch in the detail" \
      "$?:$(journal_has interrupted):$(starved_detail)" "143:1:$UNBROKEN_STARVED_FIELDS"

# One poll outlasts the command and both limits, so the poll in which the
# command ends is also the one that crosses them.
starved_run_root
export CHECKS_TEST_POLL_S=$LONG_POLL_S
export CHECKS_TEST_MAX_RUN_S=$ROW_STARVED_LIMIT_S
rc=$(run_checks -- sleep "$OUTLASTS_STARVED_LIMIT_S")
check "a command that ended by itself in the poll that crossed both limits keeps its own status" \
      "$rc:$(journal_has ended):$(journal_has run-limit):$(journal_has starved)" "0:1:0:0"

# --- what a run leaves in memory -------------------------------------------------
section "what a run leaves in memory"

# 64 MiB, written down here for the same reason as the slice values.
readonly LEAST_LEFT_BYTES=67108864
readonly BYTES_IN_A_MIB=$(( 1024 * 1024 ))
# find's %b counts blocks of this many bytes, written down here for the same
# reason as the slice values.
readonly FIND_PRINTF_BLOCK_BYTES=512
readonly LEFT_MIB=70
readonly LEFT_BYTES=$(( LEFT_MIB * 1024 * 1024 ))
# What ended runs already held when the run started.
readonly ALREADY_HELD_BYTES=893386752
# Larger than what the run left, so it cannot be the run's.
readonly OTHER_PROGRAM_MIB=200
# What a run left, written as two files of half of it.
readonly HALF_LEFT_MIB=$(( LEFT_MIB / 2 ))
# A folder with a third of what the run left, rounded up: too little to be named.
readonly THIRD_LEFT_MIB=$(( (LEFT_MIB + 2) / 3 ))
# Two folders that together hold exactly half of what the run left, and the
# second one a MiB smaller.
readonly QUARTER_LEFT_MIB=$(( HALF_LEFT_MIB / 2 ))
readonly REST_OF_HALF_LEFT_MIB=$(( HALF_LEFT_MIB - QUARTER_LEFT_MIB ))
readonly UNDER_REST_OF_HALF_LEFT_MIB=$(( REST_OF_HALF_LEFT_MIB - 1 ))
# A figure more than twice what the run's files hold: they hold KEPT_MIB, and
# the rest of it is files the run deleted or memory it did not write.
readonly TOO_HIGH_LEFT_MIB=170
readonly KEPT_MIB=80
# The least that is said, and a MiB less.
readonly LEAST_LEFT_MIB_IN_FILES=64
readonly UNDER_LEAST_LEFT_MIB_IN_FILES=63
# What the line says in place of a folder, when the files account for what was
# left and no one folder does.
readonly SPREAD_FILES_TEXT='in files spread over several places, or in a folder that holds more than that'
# Two folders that fit beside the run's own of LEFT_MIB: one larger and closer
# (106%), one smaller and farther (86%).
readonly CLOSE_LARGER_MIB=74
readonly FARTHER_SMALLER_MIB=60
# A folder's name with a line break and an escape sequence, and how a line on
# stderr shows it: each control character a space.
readonly CONTROL_CHARACTERS_NAME=$'odd\e[2Jname\nchecks: fake'
readonly CONTROL_CHARACTERS_SHOWN='odd [2Jname checks: fake'
# How the journal keeps that name: the line break a space, the escape as it is.
readonly CONTROL_CHARACTERS_JOURNALED=$'odd\e[2Jname checks: fake'
# A recorded folder's name with an escape sequence, which the journal keeps,
# and how the advice shows it.
readonly ESCAPE_CHARACTER_NAME=$'left\e[2Jescape'
readonly ESCAPE_CHARACTER_SHOWN='left [2Jescape'
readonly LEFT_ROW_LABEL=left-row
# The folder the 12-07 run left, and how the journal told of it.
readonly RECORDED_LEFT_MIB=764
# Three more recorded folders, each smaller than the last: with the 12-07 one,
# four, one more than the advice names.
readonly SECOND_RECORDED_MIB=500
readonly THIRD_RECORDED_MIB=300
readonly FOURTH_RECORDED_MIB=200
# How the journal writes its time, written down here as the slice values are,
# and the time of a record from before the machine was last restarted.
readonly RECORD_TIME_FORMAT='%Y-%m-%dT%H:%M:%S%z'
readonly RECORD_BEFORE_RESTART_TIME='2026-11-20T10:00:00+0200'

# set_slice_held SWAP_BYTES SHMEM_BYTES — rewrites what the root's checks.slice
# holds in swap and in files kept in RAM.
set_slice_held() {
    local slice_dir="$ROOT/cgroup/$CONTAINED_SLICE_NAME"
    {
        printf '%s\n' "$1" >"$slice_dir/memory.swap.current" &&
        printf 'anon 4096\nshmem %s\nshmem_thp 1\n' "$2" >"$slice_dir/memory.stat"
    } || cannot_run "writing what $slice_dir holds"
}
# left_root — scope_root, with a directory of the root's own, MEMORY_DIR, standing
# for a /tmp held in memory, and a slice that holds what earlier runs left.
left_root() {
    scope_root
    MEMORY_DIR="$ROOT/memory"
    mkdir "$MEMORY_DIR" || cannot_run "making $MEMORY_DIR"
    export CHECKS_TEST_MEMORY_FILE_DIRS=$MEMORY_DIR
    set_slice_held 0 "$ALREADY_HELD_BYTES"
}
# A command that leaves files in memory: SLICE_DIR SWAP_BYTES SHMEM_BYTES, what
# the slice holds once it has written them, then FILE MIB for each file.
# shellcheck disable=SC2016  # the words are the inner shell's, by design
LEAVE_FILES=(bash -c '
    slice_dir=$1 swap_bytes=$2 shmem_bytes=$3
    shift 3
    while (( $# > 0 )); do
        mkdir -p -- "${1%/*}" && fallocate -l "$2MiB" -- "$1" || exit 2
        shift 2
    done
    printf "%s\n" "$swap_bytes" >"$slice_dir/memory.swap.current"
    printf "anon 4096\nshmem %s\nshmem_thp 1\n" "$shmem_bytes" >"$slice_dir/memory.stat"' _)
# run_leaving SWAP_BYTES SHMEM_BYTES [FILE MIB]... — run_checks on LEAVE_FILES
# under LEFT_ROW_LABEL; prints the exit status.
run_leaving() {
    run_checks --label "$LEFT_ROW_LABEL" -- "${LEAVE_FILES[@]}" "$ROOT/cgroup/$CONTAINED_SLICE_NAME" "$@"
}
# said_left — prints how many lines of $T/out say that a run left memory behind.
said_left() {
    grep -c -F 'in memory when it ended' "$T/out"
}
# allocated_bytes FILE — prints what FILE takes on its filesystem, as find
# counts it.
allocated_bytes() {
    local block_count
    block_count=$(find "$1" -maxdepth 0 -printf '%b')
    [[ $block_count =~ ^[0-9]+$ ]] || cannot_run "reading what $1 takes"
    printf '%s' "$(( block_count * FIND_PRINTF_BLOCK_BYTES ))"
}
# rest_of_too_high_mib FILE — prints what the journal keeps as `unplaced_mib`
# when TOO_HIGH_LEFT_MIB was left and FILE is the only file written: the figure
# less what FILE takes (allocated_bytes), in whole MiB rounded down. FILE can
# take more than its size. MEMORY_DIR stands for a /tmp held in memory but lies
# on $TMPDIR's filesystem, and on ext4 a file split into more than four extents,
# as files are when free space is fragmented, takes a block for their index, and
# one more for every 340 extents after that. Then the rest is a MiB less than
# the figure less the MiB FILE was given.
rest_of_too_high_mib() {
    local file_bytes
    file_bytes=$(allocated_bytes "$1") || exit 2
    printf '%s' "$(( (TOO_HIGH_LEFT_MIB * BYTES_IN_A_MIB - file_bytes) / BYTES_IN_A_MIB ))"
}

left_root
rc=$(run_leaving 0 "$(( ALREADY_HELD_BYTES + LEFT_BYTES ))" "$MEMORY_DIR/left here/suite/file" "$LEFT_MIB")
check "a run that leaves files in memory is told how much, and the folder, and the journal has both" \
      "$rc:$(said_left):$(out_has "$LEFT_ROW_LABEL — left $LEFT_MIB MiB in memory when it ended"):$(out_has "$MEMORY_DIR/left here/suite ($LEFT_MIB MiB)"):$(journal_field detail)" \
      "0:1:1:1:left_mib=$LEFT_MIB left_path=$MEMORY_DIR/left here/suite"

left_root
rc=$(run_leaving 0 "$ALREADY_HELD_BYTES")
check "a run that leaves nothing is told nothing, whatever earlier runs left" \
      "$rc:$(said_left):$(journal_field detail)" "0:0:"

# Pages go from RAM to swap and back while the files stay: only the sum tells.
left_root
rc=$(run_leaving "$ALREADY_HELD_BYTES" 0)
left_when_swapped_out="$rc:$(said_left):$(journal_field detail)"
left_root
rc=$(run_leaving "$(( ALREADY_HELD_BYTES + LEFT_BYTES ))" 0 "$MEMORY_DIR/own/file" "$LEFT_MIB")
check "swap and RAM are counted together: earlier files swapped out are not the run's, its own in swap are" \
      "$left_when_swapped_out $rc:$(said_left):$(journal_field detail)" \
      "0:0: 0:1:left_mib=$LEFT_MIB left_path=$MEMORY_DIR/own"

left_root
rc=$(run_leaving 0 "$(( ALREADY_HELD_BYTES + LEAST_LEFT_BYTES - 1 ))" "$MEMORY_DIR/own/file" 64)
left_just_under="$rc:$(said_left):$(journal_field detail)"
left_root
rc=$(run_leaving 0 "$(( ALREADY_HELD_BYTES + LEAST_LEFT_BYTES ))" "$MEMORY_DIR/own/file" 64)
check "a byte under 64 MiB is not said, and 64 MiB is" \
      "$left_just_under $rc:$(said_left):$(journal_field detail)" \
      "0:0: 0:1:left_mib=64 left_path=$MEMORY_DIR/own"

# The kernel's figure can be late, and count files the run has deleted itself;
# and a run can be charged for shared memory it did not write. There is no file
# to delete then, so the caller is told nothing.
left_root
rc=$(run_leaving 0 "$(( ALREADY_HELD_BYTES + LEFT_BYTES ))")
check "memory that no file written during the run accounts for is not said, and the journal keeps it under another name" \
      "$rc:$(wc -c <"$T/out"):$(journal_field detail)" "0:0:unplaced_mib=$LEFT_MIB"

# Another program fills /tmp while the run lives: more than the run left in all.
# It is the only folder written, so nothing but the bound keeps it from being
# named.
left_root
rc=$(run_leaving 0 "$(( ALREADY_HELD_BYTES + LEFT_BYTES ))" "$MEMORY_DIR/other/file" "$OTHER_PROGRAM_MIB")
check "a larger folder another program wrote meanwhile is not blamed on the run" \
      "$rc:$(journal_field detail):$(out_has "$MEMORY_DIR/other"):$(out_has "$SPREAD_FILES_TEXT")" \
      "0:left_mib=$LEFT_MIB:0:1"

left_root
rc=$(run_leaving 0 "$(( ALREADY_HELD_BYTES + LEFT_BYTES ))" "$MEMORY_DIR/first/file" "$THIRD_LEFT_MIB" \
    "$MEMORY_DIR/second/file" "$THIRD_LEFT_MIB" "$MEMORY_DIR/third/file" "$THIRD_LEFT_MIB")
check "three folders with a third each of what the run left: it is said, and none of them is named" \
      "$rc:$(said_left):$(journal_field detail):$(out_has "$SPREAD_FILES_TEXT"):$(out_has "$MEMORY_DIR")" \
      "0:1:left_mib=$LEFT_MIB:1:0"

left_root
rc=$(run_leaving 0 "$(( ALREADY_HELD_BYTES + LEFT_BYTES ))" "$MEMORY_DIR/small/file" 34)
check "a folder with less than half of what the run left, and no other file: nothing is said" \
      "$rc:$(said_left):$(journal_field detail):$(out_has "$MEMORY_DIR/small")" "0:0:unplaced_mib=$LEFT_MIB:0"

left_root
rc=$(run_leaving 0 "$(( ALREADY_HELD_BYTES + LEFT_BYTES ))" "$MEMORY_DIR/first/file" "$QUARTER_LEFT_MIB" \
    "$MEMORY_DIR/second/file" "$REST_OF_HALF_LEFT_MIB")
said_at_half="$rc:$(said_left):$(journal_field detail)"
left_root
rc=$(run_leaving 0 "$(( ALREADY_HELD_BYTES + LEFT_BYTES ))" "$MEMORY_DIR/first/file" "$QUARTER_LEFT_MIB" \
    "$MEMORY_DIR/second/file" "$UNDER_REST_OF_HALF_LEFT_MIB")
check "files in two folders that hold half of what was left together are enough to say it, and a MiB less is not" \
      "$said_at_half $rc:$(said_left):$(journal_field detail)" \
      "0:1:left_mib=$LEFT_MIB 0:0:unplaced_mib=$LEFT_MIB"

# The figure is too high, not the files wrong: what the run did leave is said by
# what its files hold, and only the rest is the journal's alone.
left_root
too_high_held_bytes=$(( ALREADY_HELD_BYTES + TOO_HIGH_LEFT_MIB * 1024 * 1024 ))
rc=$(run_leaving 0 "$too_high_held_bytes" "$MEMORY_DIR/kept/file" "$KEPT_MIB")
check "of a figure more than twice what the run's files hold, what they hold is said, with the folder, and the journal has the rest" \
      "$rc:$(out_has "left $KEPT_MIB MiB in memory when it ended, most likely $MEMORY_DIR/kept ($KEPT_MIB MiB)"):$(journal_field detail)" \
      "0:1:unplaced_mib=$(rest_of_too_high_mib "$MEMORY_DIR/kept/file") left_mib=$KEPT_MIB left_path=$MEMORY_DIR/kept"

left_root
rc=$(run_leaving 0 "$too_high_held_bytes" "$MEMORY_DIR/kept/file" "$LEAST_LEFT_MIB_IN_FILES")
said_at_least_left="$rc:$(said_left):$(journal_field detail)"
# Each run has a root of its own, so the first one's folder and rest are noted here.
least_left_dir="$MEMORY_DIR/kept"
least_left_rest_mib=$(rest_of_too_high_mib "$least_left_dir/file")
left_root
rc=$(run_leaving 0 "$too_high_held_bytes" "$MEMORY_DIR/kept/file" "$UNDER_LEAST_LEFT_MIB_IN_FILES")
check "of such a figure, files of 64 MiB are said, and of 63 MiB not" \
      "$said_at_least_left $rc:$(said_left):$(journal_field detail)" \
      "0:1:unplaced_mib=$least_left_rest_mib left_mib=$LEAST_LEFT_MIB_IN_FILES left_path=$least_left_dir 0:0:unplaced_mib=$TOO_HIGH_LEFT_MIB"

# A folder many runs share, as pytest's is, was there before: only what the run
# wrote in it counts, and the folder named is the deepest that holds all of
# that, not the shared one, which holds other runs' files too.
left_root
mkdir -p "$MEMORY_DIR/shared/run-1" || cannot_run "making $MEMORY_DIR/shared/run-1"
fallocate -l "${OTHER_PROGRAM_MIB}MiB" "$MEMORY_DIR/shared/run-1/old" ||
    cannot_run "writing $MEMORY_DIR/shared/run-1/old"
rc=$(run_leaving 0 "$(( ALREADY_HELD_BYTES + LEFT_BYTES ))" \
    "$MEMORY_DIR/shared/run-7/first/file" "$HALF_LEFT_MIB" "$MEMORY_DIR/shared/run-7/second/file" "$HALF_LEFT_MIB")
check "in a folder many runs share, only what the run wrote counts, and the deepest folder that holds it all is named" \
      "$rc:$(out_has "$MEMORY_DIR/shared/run-7 ($LEFT_MIB MiB)"):$(journal_field detail)" \
      "0:1:left_mib=$LEFT_MIB left_path=$MEMORY_DIR/shared/run-7"

# narrowed_folder PATH_BELOW... — prints the folder weigh_entries names for
# files at PATH_BELOW..., below one memory directory, given in that order. Call
# it in a $(…) only: it loads left-in-memory.sh, which the rest of the table
# does not call in this shell. Through a run, find decides the order.
narrowed_folder() {
    local path_below entry_bytes entry_path folder_below=''
    # shellcheck source=SCRIPTDIR/../lib/left-in-memory.sh
    source "$CHECKS_LIB_DIR/left-in-memory.sh" || cannot_run "loading left-in-memory.sh"
    {
        IFS= read -r -d '' entry_bytes && IFS= read -r -d '' entry_path &&
            IFS= read -r -d '' folder_below
    } < <(for path_below in "$@"; do
              printf '0\0%s\0%s\0' "$NARROWED_MEMORY_DIR" "$path_below"
          done | weigh_entries)
    printf '%s' "$folder_below"
}
# The memory directory narrowed_folder's files are given as found in.
readonly NARROWED_MEMORY_DIR=/memory
# Two files whose folders part two steps below the one they share, and a name
# that reads as a pattern matching a folder above the other file's.
check "the folder named holds every file, in either order, though one name begins another or reads as a pattern" \
      "$(narrowed_folder e/run-1/f e/run-10/f):$(narrowed_folder e/run-10/f e/run-1/f):$(narrowed_folder 'e/[ab]/f' e/a/f):$(narrowed_folder e/run-7/f e/run-7/g):$(narrowed_folder e/a/b/f e/x/y/f):$(narrowed_folder 'e/[ab]/f' e/a/x/f)" \
      "e:e:e:e/run-7:e:e"

# Three folders that could each account for what was left: the closest in size
# is named, not the largest, nor the smallest.
left_root
rc=$(run_leaving 0 "$(( ALREADY_HELD_BYTES + LEFT_BYTES ))" "$MEMORY_DIR/larger/file" "$CLOSE_LARGER_MIB" \
    "$MEMORY_DIR/own/file" "$LEFT_MIB" "$MEMORY_DIR/smaller/file" "$FARTHER_SMALLER_MIB")
check "of folders that could each account for what was left, the closest in size is named" \
      "$rc:$(journal_field detail)" "0:left_mib=$LEFT_MIB left_path=$MEMORY_DIR/own"

# --- which folders are searched, and what counts, at the level of the function ---
# Through a run the seam CHECKS_TEST_MEMORY_FILE_DIRS replaces the whole search
# (find_memory_dirs), so the rows below call the functions in a $(…), as
# narrowed_folder does. Their files are small, since a memory directory here
# may be a real one, and each row removes its own.

# memory_dirs_found TMPFS_DIR... — prints the directories find_memory_dirs
# finds, a space between two, with no seam set and a stat that calls only
# TMPFS_DIR... a tmpfs. Call it in a $(…) only, with XDG_RUNTIME_DIR set.
memory_dirs_found() {
    local tmpfs_dir
    local -A is_tmpfs_dir=()
    # shellcheck source=SCRIPTDIR/../lib/left-in-memory.sh
    source "$CHECKS_LIB_DIR/left-in-memory.sh" || cannot_run "loading left-in-memory.sh"
    for tmpfs_dir in "$@"; do
        is_tmpfs_dir[$tmpfs_dir]=1
    done
    # The one call find_memory_dirs makes: stat -f -c %T -- DIR.
    stat() {
        [[ $# == 5 && $1 == -f && $2 == -c && $3 == %T && $4 == -- ]] || return 2
        if [[ -n ${is_tmpfs_dir[$5]-} ]]; then printf 'tmpfs\n'; else printf 'ext2/ext3\n'; fi
    }
    TEST_MEMORY_FILE_DIRS=''
    find_memory_dirs
    printf '%s' "${MEMORY_DIRS[*]}"
}
SEARCH_ROW_RUNTIME_DIR="$T/search-row-runtime"
mkdir "$SEARCH_ROW_RUNTIME_DIR" || cannot_run "making $SEARCH_ROW_RUNTIME_DIR"
memory_dirs_of_each=''
for tmpfs_dirs in "/tmp /dev/shm $SEARCH_ROW_RUNTIME_DIR" /tmp /dev/shm "$SEARCH_ROW_RUNTIME_DIR" ''; do
    # shellcheck disable=SC2086  # each word is one directory that is a tmpfs, by design
    memory_dirs_of_each+="$(XDG_RUNTIME_DIR=$SEARCH_ROW_RUNTIME_DIR memory_dirs_found $tmpfs_dirs);"
done
check "/tmp, /dev/shm and the runtime directory are searched, each only while it is a tmpfs" \
      "$memory_dirs_of_each" "/tmp /dev/shm $SEARCH_ROW_RUNTIME_DIR;/tmp;/dev/shm;$SEARCH_ROW_RUNTIME_DIR;;"
rmdir "$SEARCH_ROW_RUNTIME_DIR" || cannot_run "removing $SEARCH_ROW_RUNTIME_DIR"

# left_folder_found SINCE LEFT_BYTES MEMORY_DIR... — prints the folder
# find_left_folder names for LEFT_BYTES, of the files changed since SINCE (an
# epoch time) in MEMORY_DIR..., or nothing. Call it in a $(…) only.
left_folder_found() {
    local since=$1 left_bytes=$2
    shift 2
    # shellcheck source=SCRIPTDIR/../lib/left-in-memory.sh
    source "$CHECKS_LIB_DIR/left-in-memory.sh" || cannot_run "loading left-in-memory.sh"
    printf -v TEST_MEMORY_FILE_DIRS '%s:' "$@"
    TEST_MEMORY_FILE_DIRS=${TEST_MEMORY_FILE_DIRS%:}
    RUN_STARTED_AT=$since
    weigh_written_files
    find_left_folder "$left_bytes"
    printf '%s' "$LEFT_FOLDER"
}
# The function-level rows' files, small, and left sizes around them.
readonly SPARSE_FILE_KIB=4096
readonly REAL_FILE_KIB=3072
readonly EQUALLY_CLOSE_LARGER_KIB=1050
# The bounds row's file: 1,056 KiB divides by 11, so what a folder of exactly
# 110% leaves is a whole number of bytes.
readonly BOUNDS_ROW_FILE_KIB=1056
readonly EQUALLY_CLOSE_SMALLER_KIB=950
# Names with a tab at an edge, where read with a tab in IFS would strip it.
readonly TAB_LEADING_FOLDER_NAME=$'\tsuite'
readonly TAB_TRAILING_FILE_NAME=$'top\t'
# A size no other file in a real /dev/shm is likely to have to the block.
readonly SHM_ROW_FILE_KIB=1036
# Folders of the system, each likely to hold a file of root's.
readonly -a SYSTEM_FILE_DIRS=(/etc /usr/bin /bin)
# A folder's size as tenths of a percent of what was left: just inside, at and
# just outside the bound of 110%, and at and just under the bound of 50%.
readonly FOLDER_PERMILLES_AT_THE_BOUNDS=(1099 1100 1101 500 499)
readonly FOLDER_PERMILLES_EXACTLY_AT_A_BOUND=(1100 500)
readonly WHOLE_PERMILLE=1000
# Every file of these rows counts: the directory holds nothing else.
readonly SINCE_EVER=0
# left_rows_dir — makes LEFT_ROWS_DIR fresh and empty, for one row's files.
readonly LEFT_ROWS_DIR="$T/left-rows"
left_rows_dir() {
    { rm -rf -- "$LEFT_ROWS_DIR" && mkdir "$LEFT_ROWS_DIR"; } || cannot_run "making $LEFT_ROWS_DIR"
}

# One folder, and what was left set around it.
left_rows_dir
{ mkdir "$LEFT_ROWS_DIR/fits" && fallocate -l "${BOUNDS_ROW_FILE_KIB}KiB" "$LEFT_ROWS_DIR/fits/file"; } ||
    cannot_run "writing the file of the bounds row"
fits_bytes=$(allocated_bytes "$LEFT_ROWS_DIR/fits/file")
for folder_permille in "${FOLDER_PERMILLES_EXACTLY_AT_A_BOUND[@]}"; do
    (( fits_bytes * WHOLE_PERMILLE % folder_permille == 0 )) ||
        cannot_run "the bounds row's file takes $fits_bytes bytes: no whole number left puts it at ${folder_permille}‰"
done
named_at_each_bound=''
for folder_permille in "${FOLDER_PERMILLES_AT_THE_BOUNDS[@]}"; do
    left_bytes_for_row=$(( fits_bytes * WHOLE_PERMILLE / folder_permille ))
    named_at_each_bound+="$(left_folder_found "$SINCE_EVER" "$left_bytes_for_row" "$LEFT_ROWS_DIR");"
done
check "a folder of 109.9% or 110% of what was left is named, of 110.1% not; of 50% it is, of 49.9% not" \
      "$named_at_each_bound" "$LEFT_ROWS_DIR/fits;$LEFT_ROWS_DIR/fits;;$LEFT_ROWS_DIR/fits;;"

# A sparse file is as long as what was left, and takes nothing: the folder
# that really takes 75% of it is named.
left_rows_dir
{ mkdir "$LEFT_ROWS_DIR/sparse" "$LEFT_ROWS_DIR/real" &&
  truncate -s "${SPARSE_FILE_KIB}K" "$LEFT_ROWS_DIR/sparse/file" &&
  fallocate -l "${REAL_FILE_KIB}KiB" "$LEFT_ROWS_DIR/real/file"; } || cannot_run "writing the files of the sparse row"
check "a file counts by what it takes, not by its length: a sparse one is not named" \
      "$(left_folder_found "$SINCE_EVER" "$(( SPARSE_FILE_KIB * KIB_PER_MIB ))" "$LEFT_ROWS_DIR")" \
      "$LEFT_ROWS_DIR/real"

# hash_order_reverses_bytes FIRST SECOND — succeeds when bash lists the key
# $LEFT_ROWS_DIR/SECOND before $LEFT_ROWS_DIR/FIRST in an associative array,
# whichever of the two was set first, as find_left_folder's array of entries
# would list them.
hash_order_reverses_bytes() {
    local first_key="$LEFT_ROWS_DIR/$1" second_key="$LEFT_ROWS_DIR/$2"
    local -A first_set_first=() second_set_first=()
    first_set_first[$first_key]=1 first_set_first[$second_key]=1
    second_set_first[$second_key]=1 second_set_first[$first_key]=1
    local -a first_set_first_order=("${!first_set_first[@]}") second_set_first_order=("${!second_set_first[@]}")
    [[ ${first_set_first_order[0]} == "$second_key" && ${second_set_first_order[0]} == "$second_key" ]]
}
# names_hash_lists_in_reverse FIRST_ROLE SECOND_ROLE — prints "aN-FIRST_ROLE
# bM-SECOND_ROLE", N and M digits, the first by name first, for a pair bash's
# hash lists the other way round (hash_order_reverses_bytes). The keys hold
# $T's random name, so which pairs do changes from table to table.
names_hash_lists_in_reverse() {
    local first_digit second_digit first_name second_name
    for first_digit in {0..9}; do
        for second_digit in {0..9}; do
            first_name="a$first_digit-$1" second_name="b$second_digit-$2"
            if hash_order_reverses_bytes "$first_name" "$second_name"; then
                printf '%s %s' "$first_name" "$second_name"
                return 0
            fi
        done
    done
    cannot_run "no pair of names that bash's hash lists against their byte order"
}

# Two folders equally close to what was left, one larger and one smaller: the
# first by name is named, whichever of the two it is. Each pair's names are
# ones bash's hash lists the other way round, so that a walk in the hash's
# order, or one where a tie goes to the last, names the other folder.
first_of_equally_close=''
expected_first_of_equally_close=''
for first_and_second_roles in larger:smaller smaller:larger; do
    left_rows_dir
    first_role=${first_and_second_roles%:*} second_role=${first_and_second_roles#*:}
    read -r first_name second_name < <(names_hash_lists_in_reverse "$first_role" "$second_role")
    if [[ $first_role == larger ]]; then
        larger_name=$first_name smaller_name=$second_name
    else
        larger_name=$second_name smaller_name=$first_name
    fi
    expected_first_of_equally_close+="$LEFT_ROWS_DIR/$first_name;"
    { mkdir "$LEFT_ROWS_DIR/$larger_name" "$LEFT_ROWS_DIR/$smaller_name" &&
      fallocate -l "${EQUALLY_CLOSE_LARGER_KIB}KiB" "$LEFT_ROWS_DIR/$larger_name/file" &&
      fallocate -l "${EQUALLY_CLOSE_SMALLER_KIB}KiB" "$LEFT_ROWS_DIR/$smaller_name/file"; } ||
        cannot_run "writing the files of the equally close row"
    larger_bytes=$(allocated_bytes "$LEFT_ROWS_DIR/$larger_name/file")
    smaller_bytes=$(allocated_bytes "$LEFT_ROWS_DIR/$smaller_name/file")
    halfway_bytes=$(( (larger_bytes + smaller_bytes) / 2 ))
    first_of_equally_close+="$(left_folder_found "$SINCE_EVER" "$halfway_bytes" "$LEFT_ROWS_DIR");"
done
check "of two folders equally close to what was left, the first by name is named, larger or smaller" \
      "$first_of_equally_close" "$expected_first_of_equally_close"
rm -rf -- "$LEFT_ROWS_DIR"

# /dev/shm is a filesystem of its own below /dev: searched from /dev, its files
# are not counted. Searched itself, the row's own folder there is named. The
# runtime directory, below its parent too, cannot stand in for it: from there,
# the row's file is lost among the user's other files.
[[ $(command stat -c %d /dev) != "$(command stat -c %d /dev/shm)" ]] ||
    cannot_run "/dev/shm is not a filesystem of its own below /dev"
SHM_ROW_DIR=$(mktemp -d /dev/shm/checks-table.XXXXXX) || cannot_run "making a folder in /dev/shm"
{ mkdir "$SHM_ROW_DIR/own" && fallocate -l "${SHM_ROW_FILE_KIB}KiB" "$SHM_ROW_DIR/own/file"; } ||
    cannot_run "writing the file of the /dev/shm row"
shm_row_bytes=$(allocated_bytes "$SHM_ROW_DIR/own/file")
check "a filesystem mounted below a memory directory is not searched" \
      "$(left_folder_found "$SINCE_EVER" "$shm_row_bytes" /dev);$(left_folder_found "$SINCE_EVER" "$shm_row_bytes" "$SHM_ROW_DIR")" \
      ";$SHM_ROW_DIR/own"
rm -rf -- "$SHM_ROW_DIR"

# A tab at the edge of a name is part of it: a folder whose name starts with
# one, and a file at the top whose name ends with one, are named as written,
# not as a path that does not exist.
left_rows_dir
{ mkdir "$LEFT_ROWS_DIR/$TAB_LEADING_FOLDER_NAME" &&
  fallocate -l "${REAL_FILE_KIB}KiB" "$LEFT_ROWS_DIR/$TAB_LEADING_FOLDER_NAME/file"; } ||
    cannot_run "writing the file of the leading tab row"
tab_row_bytes=$(allocated_bytes "$LEFT_ROWS_DIR/$TAB_LEADING_FOLDER_NAME/file")
named_with_tab=$(left_folder_found "$SINCE_EVER" "$tab_row_bytes" "$LEFT_ROWS_DIR")
left_rows_dir
fallocate -l "${REAL_FILE_KIB}KiB" "$LEFT_ROWS_DIR/$TAB_TRAILING_FILE_NAME" ||
    cannot_run "writing the file of the trailing tab row"
named_with_tab+=";$(left_folder_found "$SINCE_EVER" "$tab_row_bytes" "$LEFT_ROWS_DIR")"
check "a tab at the start of a folder's name, or at the end of a top file's, is kept in the path named" \
      "$named_with_tab" "$LEFT_ROWS_DIR/$TAB_LEADING_FOLDER_NAME;$LEFT_ROWS_DIR/$TAB_TRAILING_FILE_NAME"

# Beside a folder of the same name without the tab, which the run did not
# write to, the folder with the tab is named, not its namesake.
left_rows_dir
{ mkdir "$LEFT_ROWS_DIR/$TAB_LEADING_FOLDER_NAME" "$LEFT_ROWS_DIR/${TAB_LEADING_FOLDER_NAME#$'\t'}" &&
  fallocate -l "${REAL_FILE_KIB}KiB" "$LEFT_ROWS_DIR/$TAB_LEADING_FOLDER_NAME/file"; } ||
    cannot_run "writing the files of the namesake row"
check "a folder whose name starts with a tab is named, not the namesake without it" \
      "$(left_folder_found "$SINCE_EVER" "$tab_row_bytes" "$LEFT_ROWS_DIR")" "$LEFT_ROWS_DIR/$TAB_LEADING_FOLDER_NAME"
rm -rf -- "$LEFT_ROWS_DIR"

# The table cannot run as root, so a file of root's is another user's: one
# that would account for what was left exactly is not counted. Looked for in
# the first of these folders that has one.
other_users_file=$(find "${SYSTEM_FILE_DIRS[@]}" -maxdepth 1 -type f ! -user "$UID" -size +0 -print -quit 2>/dev/null)
[[ -n $other_users_file ]] || cannot_run "finding a file in ${SYSTEM_FILE_DIRS[*]} that is not this user's"
check "another user's files are not counted" \
      "$(left_folder_found "$SINCE_EVER" "$(allocated_bytes "$other_users_file")" "${other_users_file%/*}")" ""

# A folder whose name holds a line break and an escape sequence: the line on
# stderr stays one line, with a space for each. The journal keeps the path as it
# is, but for the line break, which it makes a space as it does in any field.
left_root
rc=$(run_leaving 0 "$(( ALREADY_HELD_BYTES + LEFT_BYTES ))" "$MEMORY_DIR/$CONTROL_CHARACTERS_NAME/file" "$LEFT_MIB")
check "a control character in the folder's name is a space on stderr, so the line is not split" \
      "$rc:$(out_has "$MEMORY_DIR/$CONTROL_CHARACTERS_SHOWN ($LEFT_MIB MiB)"):$(grep -c -e '^checks: fake' -e $'\e' "$T/out"):$(journal_field detail)" \
      "0:1:0:left_mib=$LEFT_MIB left_path=$MEMORY_DIR/$CONTROL_CHARACTERS_JOURNALED"

# How the run of 2026-12-07 ended: stopped, so nothing cleaned up after it.
left_root
# shellcheck disable=SC2016  # the words are the inner shell's, by design
start_checks_background --label "$LEFT_ROW_LABEL" -- bash -c '"${@:2}" && : >"$1"; exec sleep 30' _ "$T/ready" \
    "${LEAVE_FILES[@]}" "$ROOT/cgroup/$CONTAINED_SLICE_NAME" 0 "$(( ALREADY_HELD_BYTES + LEFT_BYTES ))" \
    "$MEMORY_DIR/own/file" "$LEFT_MIB"
wait_for "$TRIGGER_TIMEOUT_S" test -e "$T/ready" || cannot_run "the run never wrote its files"
kill -TERM "$background_checks_pid"
wait "$background_checks_pid"
check "a run that is stopped is told what it left, as one that ends by itself is" \
      "$?:$(grep -c -F "$MEMORY_DIR/own ($LEFT_MIB MiB)" "$T/background_out"):$(journal_has interrupted):$(journal_field detail)" \
      "143:1:1:left_mib=$LEFT_MIB left_path=$MEMORY_DIR/own"

left_root
export CHECKS_TEST_MAX_RUN_S=$ROW_STARVED_LIMIT_S STUB_STOP_FAIL=1
# shellcheck disable=SC2016  # the words are the inner shell's, by design
rc=$(run_checks -- bash -c '"$@"; exec sleep 30' _ "${LEAVE_FILES[@]}" \
    "$ROOT/cgroup/$CONTAINED_SLICE_NAME" 0 "$(( ALREADY_HELD_BYTES + LEFT_BYTES ))" "$MEMORY_DIR/own/file" "$LEFT_MIB")
check "a run that could not be stopped still uses its memory: nothing is called left" \
      "$rc:$(said_left):$(journal_field detail)" "124:0:"
unset STUB_STOP_FAIL
"$SYSTEMCTL_STUB" --user stop "$(logged_unit).scope" 2>/dev/null ||
    [[ $? == "$UNIT_NOT_LOADED_STATUS" ]] || cannot_run "stopping the run the row left alive"

left_root
rc=$(run_checks --exclusive -- "${LEAVE_FILES[@]}" "$ROOT/cgroup/$CONTAINED_SLICE_NAME" \
    0 "$(( ALREADY_HELD_BYTES + LEFT_BYTES ))" "$MEMORY_DIR/own/file" "$LEFT_MIB")
check "an exclusive run is not told of what checks.slice holds: it is not in it" \
      "$rc:$(said_left):$(journal_field detail)" "0:0:"

# Each of the two files missing before the run, then after it.
left_in_doubt=''
for doubtful_file in memory.stat memory.swap.current; do
    left_root
    rm "$ROOT/cgroup/$CONTAINED_SLICE_NAME/$doubtful_file" || cannot_run "removing $doubtful_file"
    rc=$(run_leaving 0 "$(( ALREADY_HELD_BYTES + LEFT_BYTES ))" "$MEMORY_DIR/own/file" "$LEFT_MIB")
    left_in_doubt+="$rc:$(wc -c <"$T/out"):$(journal_field detail) "
    left_root
    rc=$(run_checks -- rm "$ROOT/cgroup/$CONTAINED_SLICE_NAME/$doubtful_file")
    left_in_doubt+="$rc:$(wc -c <"$T/out"):$(journal_field detail) "
done
check "a slice file that cannot be read: the run ends as itself, and nothing is said" \
      "$left_in_doubt" "0:0: 0:0: 0:0: 0:0: "

# After a boot the slice has no directory until its first run makes it.
left_root
rm -r "$ROOT/cgroup/${CONTAINED_SLICE_NAME:?}" || cannot_run "removing the slice's directory"
rc=$(run_leaving 0 "$LEFT_BYTES" "$MEMORY_DIR/own/file" "$LEFT_MIB")
check "the first run in a slice not made yet is told what it left: the slice held nothing before" \
      "$rc:$(said_left):$(journal_field detail | grep -o 'left_mib=.*')" \
      "0:1:left_mib=$LEFT_MIB left_path=$MEMORY_DIR/own"

# --- the advice to a starved run names what was left ---
# journal_left LABEL MIB PATH — journals a run that ended and left PATH.
journal_left() {
    journal_append interrupted kind=heavy "label=$1" exit=143 contained=yes "detail=left_mib=$2 left_path=$3" ||
        cannot_run "journaling a run that left $3"
}
# journal_left_at TIME LABEL MIB PATH — as journal_left, dated TIME, which is
# written as the journal writes its time.
journal_left_at() {
    printf '%s\tinterrupted\theavy\t%s\t\t\t\t\t\t143\tyes\t\t\t\tleft_mib=%s left_path=%s\n' \
        "$1" "$2" "$3" "$4" >>"$ROOT/state/journal.tsv" || cannot_run "journaling a run that left $4"
}
# make_left_folder PATH... — makes each PATH a folder that holds a file, as a
# run leaves one.
make_left_folder() {
    local folder_path
    for folder_path in "$@"; do
        { mkdir "$folder_path" && : >"$folder_path/file"; } || cannot_run "making the left folder $folder_path"
    done
}
starved_run_root
export STUB_RUN_SWAP_BYTES=0
make_left_folder "$ROOT/left small" "$ROOT/left-large"
journal_left small-suite "$LEFT_MIB" "$ROOT/left small"
journal_left large-suite "$RECORDED_LEFT_MIB" "$ROOT/left-large"
journal_left gone-suite "$RECORDED_LEFT_MIB" "$ROOT/left-gone"
printf -v today '%(%Y-%m-%d)T' -1
rc=$(run_checks -- sleep "$UNSTOPPED_STARVED_RUN_S")
check "a run starved by what ended runs left is told which folders, the largest first, and no folder that is gone" \
      "$rc:$(out_has "clear that first: $ROOT/left-large (764 MiB, left by large-suite on $today), $ROOT/left small ($LEFT_MIB MiB, left by small-suite on $today)"):$(out_has left-gone)" \
      "122:1:0"

# A folder is named for what it still holds of what was left: one emptied
# since holds none, and neither does one removed and made again, as every folder
# in memory is by a restart. The journal's time is cut to the second, so a file
# written in the second of its record is still the run's.
starved_run_root
export STUB_RUN_SWAP_BYTES=0
mkdir "$ROOT/left-emptied" || cannot_run "making the emptied folder of the advice row"
journal_left emptied-suite "$RECORDED_LEFT_MIB" "$ROOT/left-emptied"
make_left_folder "$ROOT/left-remade" "$ROOT/left-just-now"
journal_left_at "$RECORD_BEFORE_RESTART_TIME" remade-suite "$RECORDED_LEFT_MIB" "$ROOT/left-remade"
file_changed_at=$(stat -c %Z "$ROOT/left-just-now/file") || cannot_run "reading when the left file changed"
printf -v file_changed_time "%($RECORD_TIME_FORMAT)T" "$file_changed_at"
journal_left_at "$file_changed_time" late-suite "$LEFT_MIB" "$ROOT/left-just-now"
rc=$(run_checks -- sleep "$UNSTOPPED_STARVED_RUN_S")
check "a recorded folder emptied since, or made again since, is not named; one written in its record's second is" \
      "$rc:$(out_has left-emptied):$(out_has left-remade):$(out_has "clear that first: $ROOT/left-just-now ($LEFT_MIB MiB, left by late-suite on ${file_changed_time%%T*})")" \
      "122:0:0:1"

# The journal keeps an escape character in a recorded folder's name: the advice
# shows it as a space, as the line of the run that left it did.
starved_run_root
export STUB_RUN_SWAP_BYTES=0
make_left_folder "$ROOT/$ESCAPE_CHARACTER_NAME"
journal_left escape-suite "$RECORDED_LEFT_MIB" "$ROOT/$ESCAPE_CHARACTER_NAME"
rc=$(run_checks -- sleep "$UNSTOPPED_STARVED_RUN_S")
check "a control character in a recorded folder's name is a space in the advice" \
      "$rc:$(out_has "clear that first: $ROOT/$ESCAPE_CHARACTER_SHOWN ($RECORDED_LEFT_MIB MiB"):$(grep -c $'\e' "$T/out")" \
      "122:1:0"

# Four recorded folders, one of them left twice: the three largest are named,
# each as its last record has it. By its first record the folder left twice
# would be the smallest, and by its last it is the second.
starved_run_root
export STUB_RUN_SWAP_BYTES=0
make_left_folder "$ROOT/left-first" "$ROOT/left-twice" "$ROOT/left-third" "$ROOT/left-fourth"
journal_left twice-suite-before "$LEFT_MIB" "$ROOT/left-twice"
journal_left first-suite "$RECORDED_LEFT_MIB" "$ROOT/left-first"
journal_left third-suite "$THIRD_RECORDED_MIB" "$ROOT/left-third"
journal_left fourth-suite "$FOURTH_RECORDED_MIB" "$ROOT/left-fourth"
journal_left twice-suite-after "$SECOND_RECORDED_MIB" "$ROOT/left-twice"
printf -v today '%(%Y-%m-%d)T' -1
rc=$(run_checks -- sleep "$UNSTOPPED_STARVED_RUN_S")
check "the advice names three folders at most, the largest, each as the last record of its path has it" \
      "$rc:$(out_has "clear that first: $ROOT/left-first ($RECORDED_LEFT_MIB MiB, left by first-suite on $today), $ROOT/left-twice ($SECOND_RECORDED_MIB MiB, left by twice-suite-after on $today), $ROOT/left-third ($THIRD_RECORDED_MIB MiB, left by third-suite on $today)"):$(out_has left-fourth):$(out_has twice-suite-before)" \
      "122:1:0:0"

# The run's own swap is most of it: what others left is not what to change.
starved_run_root
make_left_folder "$ROOT/left-large"
journal_left large-suite "$RECORDED_LEFT_MIB" "$ROOT/left-large"
rc=$(run_checks -- sleep "$UNSTOPPED_STARVED_RUN_S")
check "a run starved by its own swap is told to do less at once, and no folder" \
      "$rc:$(out_has 'fewer parallel jobs'):$(out_has left-large)" "122:1:0"

# ==============================================================================
# --- two runs at once -----------------------------------------------------------
section "two runs at once"

# The settings of the rule, written down here as the slice values are.
readonly EXPECTED_SLOTS=2
readonly EXPECTED_RUNS_BUDGET_MIB=6144
readonly EXPECTED_MAX_PASSED_MS=600000
# Needs around the budget of 6144 MiB. Two of the first pass it; the first and
# the second fill it to the MiB; the stub's scopes peak at 512 MiB, under each.
readonly LARGE_NEED_MIB=4096
readonly FILLS_BUDGET_NEED_MIB=2048
readonly SMALL_NEED_MIB=512
# A peak above a holder's default need of 1536 MiB: with it counted, a second
# default need passes the budget (5000 + 1536), and by need alone it would not.
readonly GROWN_PEAK_MIB=5000
# With this much available a need of 512 MiB clears the floor (2560), and the
# largest need (10240) does not.
readonly PASSING_ROW_AVAILABLE_MIB=3000
# How long a planted head has waited: inside the ten minutes by two seconds, so
# a second that ticks during the row cannot end them, and at them exactly.
readonly HEAD_WAITED_INSIDE_LIMIT_S=598
readonly HEAD_WAITED_AT_LIMIT_S=600
readonly HEAD_WAITED_FOR_STATUS_S=125
# The arrival of a planted head: before any call's, and any other planted one.
readonly PLANTED_HEAD_ARRIVAL=1000000000000000
# Two starved runs: each may starve this long, and they start further apart
# than the second their records are dated to.
readonly TWO_STARVED_LIMIT_S=3
readonly BETWEEN_TWO_STARTS_S=1.1
# How long the admission lock is watched while a call is stopped at its record.
readonly LOCK_STAYS_HELD_FOR_S=1
# Longer than the second a ticket's times are written to.
readonly PAST_ONE_SECOND_S=1.1
# What a live neighbour holds in files in RAM.
readonly NEIGHBOUR_HELD_BYTES=$(( 200 * BYTES_IN_A_MIB ))
# The polls the modelled starved run is given, and how long each took.
readonly MODELLED_POLL_MS=10000
readonly TWO_MODELLED_POLLS_MS=$(( 2 * MODELLED_POLL_MS ))

declare -A HOLDER_PIDS=()
# start_holder NAME [CHECKS_OPTION...] — starts `checks --label NAME OPTION...`
# on a command that touches $T/ready-NAME and then sleeps until stopped, and
# waits for that file: the holder is a live run. Its pid is HOLDER_PIDS[NAME],
# its output $T/holder-NAME.out.
start_holder() {
    local holder_name=$1
    shift
    rm -f "${T:?}/ready-${holder_name:?}"
    # shellcheck disable=SC2016  # $1 is the inner shell's, by design
    env -u CHECKS_ADMITTED "$CHECKS_COMMAND" --label "$holder_name" "$@" -- \
        bash -c ': >"$1"; exec sleep 30' _ "$T/ready-$holder_name" >"$T/holder-$holder_name.out" 2>&1 &
    HOLDER_PIDS[$holder_name]=$!
    wait_for "$TRIGGER_TIMEOUT_S" test -e "$T/ready-$holder_name" ||
        cannot_run "the holder $holder_name never started its command"
}
# start_waiter NAME [CHECKS_OPTION...] — as start_holder, for a call that is to
# wait in the queue: it runs MARK_RAN, and nothing waits for its command.
start_waiter() {
    local waiter_name=$1
    shift
    env -u CHECKS_ADMITTED "$CHECKS_COMMAND" --label "$waiter_name" "$@" -- "${MARK_RAN[@]}" \
        >"$T/holder-$waiter_name.out" 2>&1 &
    HOLDER_PIDS[$waiter_name]=$!
}
# start_run_until_ended NAME [CHECKS_OPTION...] — as start_holder, for a run that
# end_run ends: its command runs until $T/end-NAME exists.
start_run_until_ended() {
    local run_name=$1
    shift
    rm -f "${T:?}/ready-${run_name:?}" "${T:?}/end-${run_name:?}"
    # shellcheck disable=SC2016  # the words are the inner shell's, by design
    env -u CHECKS_ADMITTED "$CHECKS_COMMAND" --label "$run_name" "$@" -- \
        bash -c ': >"$1"; until [[ -e $2 ]]; do sleep 0.05; done' _ "$T/ready-$run_name" "$T/end-$run_name" \
        >"$T/holder-$run_name.out" 2>&1 &
    HOLDER_PIDS[$run_name]=$!
    wait_for "$TRIGGER_TIMEOUT_S" test -e "$T/ready-$run_name" ||
        cannot_run "the run $run_name never started its command"
}
# end_run NAME — lets the run start_run_until_ended started end, waits for it
# and forgets it. Returns its checks' status.
end_run() {
    local run_status
    : >"$T/end-$1" || cannot_run "ending the run $1"
    wait "${HOLDER_PIDS[$1]}"
    run_status=$?
    unset "HOLDER_PIDS[$1]"
    return "$run_status"
}
# stop_holder NAME — ends one holder, waits for it and forgets it.
stop_holder() {
    kill -TERM "${HOLDER_PIDS[$1]}" 2>/dev/null
    wait "${HOLDER_PIDS[$1]}" 2>/dev/null
    unset "HOLDER_PIDS[$1]"
}
# stop_holders — ends every holder and waiter still running, and forgets them.
stop_holders() {
    local holder_name
    for holder_name in "${!HOLDER_PIDS[@]}"; do
        kill -TERM "${HOLDER_PIDS[$holder_name]}" 2>/dev/null
    done
    for holder_name in "${!HOLDER_PIDS[@]}"; do
        wait "${HOLDER_PIDS[$holder_name]}" 2>/dev/null
    done
    HOLDER_PIDS=()
}
# holder_alive NAME — prints `yes` while the holder's checks is alive, else `no`.
holder_alive() {
    if kill -0 "${HOLDER_PIDS[$1]}" 2>/dev/null; then printf yes; else printf no; fi
}
# holder_scope_dir NAME — prints the scope directory the holder's run record
# names; a holder with no record is a harness fault.
holder_scope_dir() {
    local record_path
    for record_path in "$RUNS_DIR/${HOLDER_PIDS[$1]}"-*; do
        [[ -f $record_path && $record_path != *.inner ]] || continue
        ticket_field "$record_path" scope_dir
        return 0
    done
    cannot_run "the holder $1 has no run record"
}
# waiter_ticket NAME — prints the path of the waiter's ticket; fails when it
# has none.
waiter_ticket() {
    compgen -G "$QUEUE_DIR/[0-9]*-${HOLDER_PIDS[$1]}"
}
# waiter_head_wait NAME — prints the head_waits_since of the waiter's ticket.
waiter_head_wait() {
    local ticket_path
    ticket_path=$(waiter_ticket "$1") || return 0
    ticket_field "$ticket_path" head_waits_since
}
# waiter_noted_head_wait NAME — succeeds once the waiter's ticket says since
# when it has waited at the head.
waiter_noted_head_wait() {
    [[ $(waiter_head_wait "$1") =~ ^[0-9]+$ ]]
}
# waiter_has_reason NAME — succeeds once the waiter's ticket says why it waits.
waiter_has_reason() {
    local ticket_path
    ticket_path=$(waiter_ticket "$1") || return 1
    [[ -n $(ticket_field "$ticket_path" reason) ]]
}
# plant_head KIND NEED_MIB WAITS_ON HEAD_WAITED_S — plants a ticket that arrived
# before any call's, owned by a sleep of the table's (PLANTED_HEAD_PID, so no
# call prunes it), saying what it waits on and that it has waited at the head
# for HEAD_WAITED_S seconds; with HEAD_WAITED_S empty it says nothing of that.
plant_head() {
    local head_waits_since=''
    [[ -n $4 ]] && head_waits_since=$(ago_epoch "$4")
    start_sleeper
    PLANTED_HEAD_PID=$SLEEPER_PID
    local head_start_time
    head_start_time=$(pid_start_time "$PLANTED_HEAD_PID")
    printf 'pid=%s\nstart_time=%s\nkind=%s\nlabel=planted-head\nneed_mib=%s\nreason=planted\nwaits_on=%s\nsince=0\nhead_waits_since=%s\n' \
        "$PLANTED_HEAD_PID" "$head_start_time" "$1" "$2" "$3" "$head_waits_since" \
        >"$QUEUE_DIR/$PLANTED_HEAD_ARRIVAL-$PLANTED_HEAD_PID" || cannot_run "planting the head's ticket"
}
# remove_planted_head — ends the planted head's sleep.
remove_planted_head() {
    kill "$PLANTED_HEAD_PID" 2>/dev/null
    wait "$PLANTED_HEAD_PID" 2>/dev/null
}
# detail_fields NAME... — prints the fields named NAME (NAME=value) of the last
# journal line's detail, in the order given, separated by spaces.
detail_fields() {
    local detail_text wanted_name detail_field found_fields=''
    detail_text=$(journal_field detail)
    for wanted_name in "$@"; do
        for detail_field in $detail_text; do
            [[ $detail_field == "$wanted_name="* ]] && found_fields+="${found_fields:+ }$detail_field"
        done
    done
    printf '%s' "$found_fields"
}
# short_wait — makes every later call of the row give up after SHORT_MAX_WAIT_S.
short_wait() {
    export CHECKS_TEST_MAX_WAIT_S=$SHORT_MAX_WAIT_S
}
# lock_probe LOCK_PATH — prints 0 when the lock is free, and
# SLOT_PROBE_CONFLICT_STATUS when another process holds it.
lock_probe() {
    flock -n -E "$SLOT_PROBE_CONFLICT_STATUS" "$1" true
    printf '%s' "$?"
}
# admission_lock_is_held — succeeds while another process holds the admission
# lock.
admission_lock_is_held() {
    [[ $(lock_probe "$ADMISSION_LOCK_PATH") == "$SLOT_PROBE_CONFLICT_STATUS" ]]
}
# A flock that, on its first call, copies STUB_RECORD_TO_PLANT to
# STUB_PLANTED_RECORD_PATH, then runs the real one: alone in FLOCK_PLANT_BIN, as
# the logging flock is in its directory.
FLOCK_PLANT_BIN="$T/flock-plant-bin"
mkdir -p "$FLOCK_PLANT_BIN" || cannot_run "making $FLOCK_PLANT_BIN"
cat >"$FLOCK_PLANT_BIN/flock" <<'STUB' || cannot_run "writing $FLOCK_PLANT_BIN/flock"
#!/usr/bin/env bash
if [[ ! -e $STUB_PLANTED_RECORD_PATH ]]; then
    cp -- "$STUB_RECORD_TO_PLANT" "$STUB_PLANTED_RECORD_PATH" || exit 2
fi
exec "$STUB_FLOCK_REAL" "$@"
STUB
chmod +x "$FLOCK_PLANT_BIN/flock" || cannot_run "making $FLOCK_PLANT_BIN/flock executable"

# --- the settings ---
scope_root
# shellcheck disable=SC2153  # MAX_PASSED_MS is set by config.sh
check "two slots, a budget of 6144 MiB, and ten minutes of passing" \
      "$SLOTS:$RUNS_BUDGET_MIB:$MAX_PASSED_MS" "$EXPECTED_SLOTS:$EXPECTED_RUNS_BUDGET_MIB:$EXPECTED_MAX_PASSED_MS"
slot_lock_names=''
for slot_lock_path in "${SLOT_LOCK_PATHS[@]}"; do
    slot_lock_names+="${slot_lock_names:+ }${slot_lock_path##*/}"
done
check "each slot has a lock of its own, the first under the one slot's name, and admission a third" \
      "$slot_lock_names:${ADMISSION_LOCK_PATH##*/}" "slot.lock slot-2.lock:admission.lock"

# --- two runs side by side, and the third ---
scope_root
start_holder first
rc=$(run_checks -- "${MARK_RAN[@]}")
check "a second run that fits starts beside a live one, and its journal says so" \
      "$rc:$(ran_marker):$(holder_alive first):$(detail_fields beside passed_head)" "0:yes:yes:beside=1"
stop_holders

scope_root
rc=$(run_checks -- "${MARK_RAN[@]}")
check "a run that had the slice to itself and went in its turn journals neither" \
      "$rc:$(detail_fields beside passed_head)" "0:"

# The first run starts alone and ends while the second, started after it, lives.
scope_root
start_run_until_ended started-alone
start_holder second
end_run started-alone
check "a run that another started beside, after it, journals that when it ends" \
      "$?:$(journal_field label):$(detail_fields beside)" "0:started-alone:beside=1"
stop_holders

# The other way round: the run it started beside has ended by the time it ends.
scope_root
start_holder first
start_run_until_ended started-beside
stop_holder first
end_run started-beside
check "a run that started beside another, which ended first, still journals that it did" \
      "$?:$(journal_field label):$(detail_fields beside)" "0:started-beside:beside=1"

scope_root
start_holder first
start_holder second
short_wait
rc=$(run_checks -- "${MARK_RAN[@]}")
check "a third call waits while two runs are live: 75, not run, naming both" \
      "$rc:$(ran_marker):$(out_has "waiting: live run: heavy 'first'"):$(out_has "heavy 'second'"):$(holder_alive first)$(holder_alive second)" \
      "75:not-run:1:1:yesyes"
stop_holders

# --- a label never puts a stop's phrase into a line ---
# A caller reads a stop of the gate from these phrases on any `checks:` line, in
# whatever letter case it looks for them (skills/checks/SKILL.md).
readonly STOP_PHRASE_PATTERN='not run|stopped at the run limit|stopped: starved|killed'
# lines_read_as_stops — prints how many lines of $T/out hold a stop's phrase.
lines_read_as_stops() {
    grep -ciE -- "$STOP_PHRASE_PATTERN" "$T/out"
}
# shown_label LABEL — prints what the gate calls a run given --label LABEL.
shown_label() {
    local shown_text=''
    text_without_stop_phrases shown_text "$1"
    printf '%s' "$shown_text"
}

# The one line that may be read as a stop is the give-up line, which is one.
scope_root
start_holder 'mutant killed-never'
start_holder 'probe of not run'
short_wait
rc=$(run_checks -- "${MARK_RAN[@]}")
check "a waiting line that quotes live runs labelled with a stop's phrase is not read as a stop" \
      "$rc:$(out_has "waiting: live run: heavy 'mutant kill-ed-never'"):$(out_has "heavy 'probe of not-run'"):$(lines_read_as_stops)" \
      "75:1:1:1"
stop_holders

scope_root
start_holder measuring --exclusive
start_waiter 'a head, Killed at once' --exclusive
wait_for "$TRIGGER_TIMEOUT_S" grep -q 'waiting: ' "$T/holder-a head, Killed at once.out" ||
    cannot_run "the labelled call never waited"
env -u CHECKS_ADMITTED "$CHECKS_COMMAND" -- "${MARK_RAN[@]}" >"$T/out" 2>&1 &
HOLDER_PIDS[behind-the-head]=$!
wait_for "$TRIGGER_TIMEOUT_S" grep -q 'waiting: ' "$T/out" || cannot_run "the call behind the head never waited"
check "a waiting line that quotes the queue's head, labelled with a stop's phrase, is not read as a stop" \
      "$(out_has "not next: the exclusive call 'a head, Kill-ed at once'"):$(lines_read_as_stops)" "1:0"
stop_holders

scope_root
rc=$(run_checks --label 'stopped: starved, or killed' -- bash -c 'sleep 300 & exit 3')
check "a call's own label with a stop's phrase leaves its lines no stop, and is the same in the journal" \
      "$rc:$(out_has 'checks: stopped:-starved, or kill-ed — stopped 1 process the command left running'):$(lines_read_as_stops):$(journal_field label)" \
      "3:1:0:stopped:-starved, or kill-ed"

scope_root
PROGRAM_LABELLED_KILLED="$T/label-from-command/killed"
mkdir -p "${PROGRAM_LABELLED_KILLED%/*}" || cannot_run "making the directory of the program labelled killed"
printf '#!/bin/sh\nsleep 300 &\n' >"$PROGRAM_LABELLED_KILLED" || cannot_run "writing the program labelled killed"
chmod +x "$PROGRAM_LABELLED_KILLED" || cannot_run "making the program labelled killed executable"
rc=$(run_checks -- "$PROGRAM_LABELLED_KILLED")
check "a label made from the command is kept from a stop's phrase too" \
      "$rc:$(out_has 'checks: kill-ed — stopped 1 process'):$(lines_read_as_stops)" "0:1:0"

# A waiting line quotes two more free texts: the first line of a hold, and an
# unparsable line of a registry file.
scope_root
HOLD_FILE="$ROOT/lane/HOLD"
mkdir -p "$ROOT/lane" || cannot_run "making $ROOT/lane"
printf 'do not run suites: the last one was killed\n' >"$HOLD_FILE" || cannot_run "writing $HOLD_FILE"
register_lane example "hold $HOLD_FILE"
short_wait
rc=$(run_checks -- "${MARK_RAN[@]}")
check "a waiting line that quotes a hold with a stop's phrase is not read as a stop, and the journal has the same form" \
      "$rc:$(ran_marker):$(out_has "waiting: hold $HOLD_FILE in force: do not-run suites: the last one was kill-ed"):$(lines_read_as_stops):$(journal_field reason)" \
      "75:not-run:1:1:hold $HOLD_FILE in force: do not-run suites: the last one was kill-ed"

# A registry file's name is a path, and is quoted as it is, for whoever opens it.
scope_root
register_lane killed $'do not run suites:\tthe last one was killed'
rc=$(blocking_reason_status)
check "an unparsable registry line is quoted with no stop's phrase, its file and line number as they are" \
      "$rc:$(out_has "$WINDOWS_DIR/killed:1: unparsable registry line: do not-run suites: the last one was kill-ed")" \
      "0:1"

scope_root
register_lane example 'do not run suites: the last one was killed'
short_wait
rc=$(run_checks -- "${MARK_RAN[@]}")
check "a waiting line that quotes an unparsable registry line with a stop's phrase is not read as a stop, and the journal has the same form" \
      "$rc:$(ran_marker):$(out_has "waiting: $WINDOWS_DIR/example:1: unparsable registry line: do not-run suites: the last one was kill-ed"):$(lines_read_as_stops):$(journal_field reason)" \
      "75:not-run:1:1:$WINDOWS_DIR/example:1: unparsable registry line: do not-run suites: the last one was kill-ed"

# A free text can be long: a hold's first line or a registry line can hold
# thousands of a stop's phrases. A waiting call quotes it at every check of the
# windows, so its cost is paid on every poll. QUOTE_LIMIT_MS leaves room above
# what quoting this text took on 2026-12-18, on an 8-core laptop at a load of 17:
# 31 ms, and 9.5 s while each phrase found began the search again from the start
# of the text.
readonly LONG_FREE_TEXT_PHRASE_COUNT=4000
readonly QUOTE_LIMIT_MS=1000
readonly MICROSECONDS_PER_MILLISECOND=1000
readonly MILLISECONDS_PER_SECOND=1000
# A call behind the long text polls this often, and is timed beside a call
# behind a short text in the same row: most of a call's time is its start and
# its forks, which a loaded machine slows for both alike. The long one may take
# at most CALL_QUOTE_BUDGET_MS more. On 2026-12-18 it took about 0.1 s more, and
# 25 to 36 s more while each phrase found began the search again.
readonly GIVE_UP_ROW_POLL_S=1
readonly CALL_QUOTE_BUDGET_MS=3000
printf -v LONG_FREE_TEXT '%*s' "$LONG_FREE_TEXT_PHRASE_COUNT" ''
LONG_FREE_TEXT=${LONG_FREE_TEXT// /killed }
readonly LONG_FREE_TEXT
readonly LONG_FREE_TEXT_QUOTED=${LONG_FREE_TEXT//killed/kill-ed}
# elapsed_ms_of COMMAND... — runs COMMAND with its stdout and stderr to $T/out,
# and prints how many milliseconds it took.
elapsed_ms_of() {
    local start_us=${EPOCHREALTIME/[.,]/}
    "$@" >"$T/out" 2>&1
    printf '%d' $(( (${EPOCHREALTIME/[.,]/} - start_us) / MICROSECONDS_PER_MILLISECOND ))
}
# time_within LIMIT_MS COMMAND... — runs COMMAND as elapsed_ms_of does. Prints
# `within` when it took less than LIMIT_MS, else `slow:<ms>ms`.
time_within() {
    local limit_ms=$1 elapsed_ms
    shift
    elapsed_ms=$(elapsed_ms_of "$@")
    if (( elapsed_ms < limit_ms )); then
        printf within
    else
        printf 'slow:%dms' "$elapsed_ms"
    fi
}
# out_is TEXT — prints `same` when $T/out is TEXT exactly, else `differs`: the
# long texts are too long to show in a failed row.
out_is() {
    if [[ $(<"$T/out") == "$1" ]]; then printf same; else printf differs; fi
}
# run_checks_keeping_status ARGS... — runs `checks ARGS...` as run_checks does,
# its lines to stdout and stderr, and writes its exit status to $T/status.
run_checks_keeping_status() {
    env -u CHECKS_ADMITTED "$CHECKS_COMMAND" "$@"
    printf '%s' "$?" >"$T/status"
}
# give_up_row_wait — makes every later call of the row give up after
# SHORT_MAX_WAIT_S, checking the windows every GIVE_UP_ROW_POLL_S.
give_up_row_wait() {
    short_wait
    export CHECKS_TEST_POLL_S=$GIVE_UP_ROW_POLL_S
}
# Set by the call behind a short text, which the long one is timed beside.
short_text_call_ms=0
short_text_call_status=''
# time_call_behind_short_text — times a call that gives up behind the text in
# force, into short_text_call_ms and short_text_call_status.
time_call_behind_short_text() {
    short_text_call_ms=$(elapsed_ms_of run_checks_keeping_status -- "${MARK_RAN[@]}")
    short_text_call_status=$(<"$T/status")
}

check "a label of $LONG_FREE_TEXT_PHRASE_COUNT phrases is quoted with each broken, within ${QUOTE_LIMIT_MS} ms" \
      "$(time_within "$QUOTE_LIMIT_MS" shown_label "$LONG_FREE_TEXT"):$(out_is "$LONG_FREE_TEXT_QUOTED")" \
      "within:same"

scope_root
LONG_HOLD_FILE="$ROOT/lane/HOLD"
mkdir -p "$ROOT/lane" || cannot_run "making $ROOT/lane"
printf '%s\n' "$LONG_FREE_TEXT" >"$LONG_HOLD_FILE" || cannot_run "writing $LONG_HOLD_FILE"
register_lane example "hold $LONG_HOLD_FILE"
check "a hold whose first line is $LONG_FREE_TEXT_PHRASE_COUNT phrases is quoted with each broken, within ${QUOTE_LIMIT_MS} ms" \
      "$(time_within "$QUOTE_LIMIT_MS" windows_blocking_reason):$(out_is "hold $LONG_HOLD_FILE in force: $LONG_FREE_TEXT_QUOTED")" \
      "within:same"
give_up_row_wait
printf '%s\n' 'a short hold' >"$LONG_HOLD_FILE" || cannot_run "writing $LONG_HOLD_FILE"
time_call_behind_short_text
printf '%s\n' "$LONG_FREE_TEXT" >"$LONG_HOLD_FILE" || cannot_run "writing $LONG_HOLD_FILE"
check "a call behind that hold gives up at most ${CALL_QUOTE_BUDGET_MS} ms later than one behind a short hold" \
      "$short_text_call_status:$(time_within $(( short_text_call_ms + CALL_QUOTE_BUDGET_MS )) run_checks_keeping_status -- "${MARK_RAN[@]}"):$(<"$T/status"):$(ran_marker):$(lines_read_as_stops)" \
      "75:within:75:not-run:1"

scope_root
register_lane example "$LONG_FREE_TEXT"
check "an unparsable registry line of $LONG_FREE_TEXT_PHRASE_COUNT phrases is quoted with each broken, within ${QUOTE_LIMIT_MS} ms" \
      "$(time_within "$QUOTE_LIMIT_MS" windows_blocking_reason):$(out_is "$WINDOWS_DIR/example:1: unparsable registry line: $LONG_FREE_TEXT_QUOTED")" \
      "within:same"
give_up_row_wait
register_lane example 'a short unparsable line'
time_call_behind_short_text
register_lane example "$LONG_FREE_TEXT"
check "a call behind that registry line gives up at most ${CALL_QUOTE_BUDGET_MS} ms later than one behind a short one" \
      "$short_text_call_status:$(time_within $(( short_text_call_ms + CALL_QUOTE_BUDGET_MS )) run_checks_keeping_status -- "${MARK_RAN[@]}"):$(<"$T/status"):$(ran_marker):$(lines_read_as_stops)" \
      "75:within:75:not-run:1"

check "two copies of a phrase that share a letter are both broken" \
      "$(shown_label 'not runot run, KILLEDkilled')" "not-runot-run, KILL-EDkill-ed"
check "a stop's phrase short of its last letter stays as it was given" \
      "$(shown_label 'kille, KILLE, not ru, stopped: starve, stopped at the run limi')" \
      "kille, KILLE, not ru, stopped: starve, stopped at the run limi"
# pattern_matches PHRASE TEXT — prints `yes` when the pattern of PHRASE in any
# letter case matches the whole of TEXT, else `no`.
pattern_matches() {
    local any_case_pattern
    phrase_in_any_case_pattern any_case_pattern "$1"
    if [[ $2 =~ ^${any_case_pattern}$ ]]; then printf yes; else printf no; fi
}
check "the pattern of a phrase matches its other characters as they are, and its letters in any case" \
      "$(pattern_matches 'stopped (starved)' 'STOPPED (Starved)'):$(pattern_matches 'stopped (starved)' 'stopped starved'):$(pattern_matches 'out of memory.' 'out of memory!'):$(pattern_matches '^a\[b]*' '^A\[B]*'):$(pattern_matches '^a\[b]*' 'a[bbb')" \
      "yes:no:no:yes:no"

check "each stop's phrase in a label is broken by a hyphen, wherever and however often it stands" \
      "$(shown_label 'not run|stopped at the run limit|stopped: starved|killed|NOT RUN, Killed, killedkilled')" \
      "not-run|stopped-at the run limit|stopped:-starved|kill-ed|NOT-RUN, Kill-ed, kill-edkill-ed"
check "a newline or a tab in a label is a space before its phrases are looked for" \
      "$(shown_label $'not\nrun, stopped:\tstarved')" "not-run, stopped:-starved"
check "a label with a stop's words and no phrase stays as it was given" \
      "$(shown_label 'run not, stopped at noon, kill, ünit tests')" "run not, stopped at noon, kill, ünit tests"

scope_root
flock -F "$SLOT" sleep "$LONG_SLEEP_S" </dev/null >/dev/null 2>&1 &
slot_holder_pid=$!
wait_for "$TRIGGER_TIMEOUT_S" slot_is_held || cannot_run "the first slot was never held"
rc=$(run_checks -- "${MARK_RAN[@]}")
kill -TERM "$slot_holder_pid"
wait "$slot_holder_pid" 2>/dev/null
check "with the first slot held, a call takes the second" "$rc:$(ran_marker)" "0:yes"

# --- the budget ---
scope_root
start_holder large --needs-mib "$LARGE_NEED_MIB"
rc=$(run_checks --needs-mib "$FILLS_BUDGET_NEED_MIB" -- "${MARK_RAN[@]}")
fills_budget="$rc:$(ran_marker)"
rm -f "${T:?}/ran"
short_wait
rc=$(run_checks --needs-mib "$(( FILLS_BUDGET_NEED_MIB + 1 ))" -- "${MARK_RAN[@]}")
check "a need that fills the budget to the MiB starts beside a live run, and one MiB more waits" \
      "$fills_budget $rc:$(ran_marker):$(out_has "no room beside it for this run's need of $(( FILLS_BUDGET_NEED_MIB + 1 )) MiB in the budget of $EXPECTED_RUNS_BUDGET_MIB MiB")" \
      "0:yes 75:not-run:1"
stop_holders

scope_root
start_holder grown
grown_scope_dir=$(holder_scope_dir grown)
printf '%s\n' "$(( GROWN_PEAK_MIB * BYTES_IN_A_MIB ))" >"$grown_scope_dir/memory.peak" ||
    cannot_run "writing the holder's peak"
short_wait
rc=$(run_checks -- "${MARK_RAN[@]}")
check "a live run counts at what it has used, when that is more than its need" \
      "$rc:$(ran_marker):$(out_has "($GROWN_PEAK_MIB MiB counted)")" "75:not-run:1"
stop_holders

scope_root
rc=$(run_checks --needs-mib "$LARGEST_NEED_MIB" -- "${MARK_RAN[@]}")
check "with nothing live, a need above the budget still runs, alone" "$rc:$(ran_marker)" "0:yes"

scope_root
start_holder small --needs-mib "$SMALL_NEED_MIB"
short_wait
rc=$(run_checks --needs-mib "$LARGEST_NEED_MIB" -- "${MARK_RAN[@]}")
check "a need above the budget waits for the live run to end" "$rc:$(ran_marker)" "75:not-run"
stop_holders

# --- what cannot be counted lets nothing start beside it ---
scope_root
export STUB_SCOPE_FAIL=1
start_holder in-place
unset STUB_SCOPE_FAIL
short_wait
rc=$(run_checks -- "${MARK_RAN[@]}")
check "nothing starts beside a run in place" \
      "$rc:$(ran_marker):$(out_has 'nothing starts beside a run whose memory cannot be counted')" "75:not-run:1"
stop_holders

scope_root
start_holder unreadable
unreadable_scope_dir=$(holder_scope_dir unreadable)
rm -f "${unreadable_scope_dir:?}/memory.peak" || cannot_run "removing the holder's peak"
short_wait
rc=$(run_checks -- "${MARK_RAN[@]}")
check "nothing starts beside a run whose peak cannot be read" \
      "$rc:$(ran_marker):$(out_has 'nothing starts beside a run whose memory cannot be counted')" "75:not-run:1"
stop_holders

# A call that has been admitted and has not started its command yet: its record
# is there, its outer checks alive, no child and no scope. It counts at its need.
scope_root
start_sleeper
about_to_start_time=$(pid_start_time "$SLEEPER_PID")
plant_record "$SLEEPER_PID-$about_to_start_time" format=1 kind=heavy label=about-to-start \
    need_mib="$LARGE_NEED_MIB" outer_pid="$SLEEPER_PID" outer_start="$about_to_start_time" \
    started_at="$EPOCHSECONDS" unit=about-to-start.scope scope_dir="$ROOT/cgroup/checks.slice/about-to-start.scope"
rc=$(run_checks --needs-mib "$FILLS_BUDGET_NEED_MIB" -- "${MARK_RAN[@]}")
fits_beside_starting="$rc:$(ran_marker)"
rm -f "${T:?}/ran"
short_wait
rc=$(run_checks --needs-mib "$LARGE_NEED_MIB" -- "${MARK_RAN[@]}")
check "a run about to start counts at its need, before its command has started" \
      "$fits_beside_starting $rc:$(ran_marker):$(out_has "heavy 'about-to-start', its checks (pid $SLEEPER_PID) is starting or ending it")" \
      "0:yes 75:not-run:1"
kill "$SLEEPER_PID"
wait "$SLEEPER_PID" 2>/dev/null

# --- exclusive runs stay alone ---
# A call behind a measurement waits past the wait limit: the time it spends
# there is not counted toward giving up. "Past the limit" is read from the
# waiter's own notice, an event: its reason unchanged for twice the limit.
readonly PAST_SHORT_WAIT_S=$(( 2 * SHORT_MAX_WAIT_S ))
readonly MEASUREMENT_WAIT_TEXT='a measurement has the machine to itself: nothing starts beside it, and this wait is not counted toward giving up'
# waiter_out_has NAME NEEDLE — prints 1 when the waiter's output holds NEEDLE as
# a fixed string, else 0; `unreadable` when it has no output to search.
waiter_out_has() {
    grep -qF -- "$2" "$T/holder-$1.out"
    case $? in
        0) printf 1 ;;
        1) printf 0 ;;
        *) printf unreadable ;;
    esac
}
# waiter_still_waited_for NAME SECONDS — succeeds once the waiter has said it is
# still waiting on a reason unchanged for SECONDS.
waiter_still_waited_for() {
    grep -qE -- "still waiting: .* \\(for $2s\\)\$" "$T/holder-$1.out"
}
# wait_past_short_limit NAME — prints `past` once the waiter has waited
# PAST_SHORT_WAIT_S on one reason, `never` when it does not within
# TRIGGER_TIMEOUT_S: it gave up, or ran.
wait_past_short_limit() {
    if wait_for "$TRIGGER_TIMEOUT_S" waiter_still_waited_for "$1" "$PAST_SHORT_WAIT_S"; then
        printf past
    else
        printf never
    fi
}
# waited_behind_measurement_past_limit — prints `yes` when the last journal
# line's detail says the call waited behind a measurement for at least
# PAST_SHORT_WAIT_S, else `no:` and the field found.
waited_behind_measurement_past_limit() {
    local behind_field
    behind_field=$(detail_fields behind_exclusive_s)
    if [[ $behind_field =~ ^behind_exclusive_s=([0-9]+)\.[0-9]{3}$ ]] &&
       (( 10#${BASH_REMATCH[1]} >= PAST_SHORT_WAIT_S )); then
        printf yes
    else
        printf 'no:%s' "$behind_field"
    fi
}
# What end_waiter returns for a waiter that has not ended within
# TRIGGER_TIMEOUT_S, as timeout(1) would: no row expects it.
readonly WAITER_NEVER_ENDED_STATUS=124
# waiter_has_ended NAME — succeeds once the waiter's checks has ended.
waiter_has_ended() {
    ! kill -0 "${HOLDER_PIDS[$1]}" 2>/dev/null
}
# end_waiter NAME — waits up to TRIGGER_TIMEOUT_S for the waiter's checks,
# forgets it and returns its status; one that has not ended by then is stopped,
# and WAITER_NEVER_ENDED_STATUS returned, so that a wait with no end fails its
# row instead of hanging the table.
end_waiter() {
    local waiter_status
    if ! wait_for "$TRIGGER_TIMEOUT_S" waiter_has_ended "$1"; then
        stop_holder "$1"
        return "$WAITER_NEVER_ENDED_STATUS"
    fi
    wait "${HOLDER_PIDS[$1]}"
    waiter_status=$?
    unset "HOLDER_PIDS[$1]"
    return "$waiter_status"
}
# waiter_was_told NAME TEXT — succeeds once the waiter's output holds TEXT.
waiter_was_told() {
    grep -qF -- "$2" "$T/holder-$1.out"
}

scope_root
start_run_until_ended measurement --exclusive --needs-mib "$EXCLUSIVE_ROW_NEED_MIB"
short_wait
start_waiter behind
check "no heavy run starts beside an exclusive one, and a call behind it is still waiting past the wait limit" \
      "$(wait_past_short_limit behind):$(holder_alive behind):$(ran_marker):$(waiter_out_has behind "waiting: live run: exclusive 'measurement'")" \
      "past:yes:not-run:1"
check "a call behind an exclusive run is told a measurement has the machine, not that memory cannot be counted" \
      "$(waiter_out_has behind "$MEASUREMENT_WAIT_TEXT"):$(waiter_out_has behind 'cannot be counted')" "1:0"
end_run measurement
end_waiter behind
check "it starts once the measurement ends, and its journal says how long it waited behind one" \
      "$?:$(ran_marker):$(journal_field label):$(waited_behind_measurement_past_limit)" "0:yes:behind:yes"
stop_holders

# The measurement ends and a hold still blocks: only now does the limit run.
scope_root
start_run_until_ended measurement --exclusive --needs-mib "$EXCLUSIVE_ROW_NEED_MIB"
hold_machine
short_wait
start_waiter held
waited_behind_hold=$(wait_past_short_limit held)
check "a call behind a hold and a measurement is told of the measurement, which is not counted" \
      "$(waiter_out_has held "$MEASUREMENT_WAIT_TEXT")" "1"
end_run measurement
end_waiter held
held_status=$?
gave_up_behind_pattern='gave up after waiting [0-9]+s \([0-9]+s of it behind a measurement, which is not counted\), on: '
check "what a call waits once the measurement is over still adds up to the limit: 75, saying how much was behind one" \
      "$waited_behind_hold:$held_status:$(ran_marker):$(journal_field event):$(waited_behind_measurement_past_limit):$(grep -c -E -- "$gave_up_behind_pattern" "$T/holder-held.out")" \
      "past:75:not-run:gave-up:yes:1"
stop_holders

# A call made from inside the measurement waits on the run that waits for it:
# its wait is counted as before, so it gives up and the run goes on.
readonly MEASUREMENT_OWN_CALL_TEXT='a measurement has the machine to itself, and this call was made from inside it: the run waits for this call, which waits for the run'
# Longer than the wait limit a row sets, and far under the table's own patience:
# what ends an inner call that never gives up, in place of a hung table.
readonly INNER_CALL_TIMEOUT_S=15
# holder_record_field NAME KEY — prints the field KEY of the holder's run
# record; a holder with no record is a harness fault.
holder_record_field() {
    local record_path
    for record_path in "$RUNS_DIR/${HOLDER_PIDS[$1]}"-*; do
        [[ -f $record_path && $record_path != *.inner ]] || continue
        ticket_field "$record_path" "$2"
        return 0
    done
    cannot_run "the holder $1 has no run record"
}
# The cgroup newroot names for a session: the systemd-run stub points the root's
# self_cgroup at the scope it starts, so a row whose call must stand outside
# that scope places it back here.
readonly SESSION_SLICE_NAME=app.slice
readonly SESSION_SCOPE_UNIT=test-checks.scope
scope_root
start_holder measurement --exclusive --needs-mib "$EXCLUSIVE_ROW_NEED_MIB"
measurement_unit=$(holder_record_field measurement unit)
short_wait
place_self_in_scope "$SESSION_SLICE_NAME" "$SESSION_SCOPE_UNIT"
rc=$(run_checks_admitted "$measurement_unit" -- "${MARK_RAN[@]}")
check "a call that names the measurement it came from, from outside its scope, still gives up at the limit" \
      "$rc:$(ran_marker):$(out_has "$MEASUREMENT_OWN_CALL_TEXT"):$(journal_has stale-admission):$(detail_fields behind_exclusive_s)" \
      "75:not-run:1:1:"
stop_holders

# The measurement's own command calls checks with the variable lost: the call is
# a descendant of the run's checks, and that is how it is known.
scope_root
# shellcheck disable=SC2016  # the words are the inner shell's, by design
CALL_CHECKS_WITHOUT_ADMISSION=(bash -c 'CHECKS_TEST_MAX_WAIT_S=$3 timeout "$4" env -u CHECKS_ADMITTED "$1" -- true >"$2" 2>&1; printf "%s" "$?" >"$2.status"' \
    _ "$CHECKS_COMMAND" "$T/inner-call.out" "$SHORT_MAX_WAIT_S" "$INNER_CALL_TIMEOUT_S")
# inner_call_line_says PREFIX — prints 1 when a line of the inner call's output
# that holds PREFIX also holds MEASUREMENT_OWN_CALL_TEXT, else 0.
inner_call_line_says() {
    local matching_lines
    matching_lines=$(grep -F -- "$1" "$T/inner-call.out" 2>/dev/null)
    if grep -qF -- "$MEASUREMENT_OWN_CALL_TEXT" <<<"$matching_lines"; then
        printf 1
    else
        printf 0
    fi
}
rm -f "$T/inner-call.out" "$T/inner-call.out.status"
rc=$(run_checks --exclusive --needs-mib "$EXCLUSIVE_ROW_NEED_MIB" -- "${CALL_CHECKS_WITHOUT_ADMISSION[@]}")
check "a call made from inside a measurement, its CHECKS_ADMITTED lost, still gives up at the limit, its wait and give-up lines saying why" \
      "$rc:$(cat "$T/inner-call.out.status" 2>/dev/null):$(inner_call_line_says 'waiting: '):$(inner_call_line_says 'gave up after waiting')" \
      "0:75:1:1"

# Not only the head of the queue is told: a call behind it waits on the head,
# and is told of the measurement all the same, in its line and in --status.
scope_root
start_run_until_ended measurement --exclusive --needs-mib "$EXCLUSIVE_ROW_NEED_MIB"
short_wait
start_waiter head
wait_for "$TRIGGER_TIMEOUT_S" waiter_has_reason head || cannot_run "the waiter head never queued"
start_waiter second
told_second=no
wait_for "$TRIGGER_TIMEOUT_S" waiter_was_told second "$MEASUREMENT_WAIT_TEXT" && told_second=yes
run_checks --status >/dev/null
second_status_lines=$(grep -F -- "'second'" "$T/out")
check "a call behind the head of the queue is told a measurement has the machine, in its line and in --status" \
      "$told_second:$(grep -cF -- "$MEASUREMENT_WAIT_TEXT" <<<"$second_status_lines"):$(holder_alive second)" "yes:1:yes"
end_run measurement
stop_holders

# A measurement whose checks is gone may have no end: nothing enforces its run
# limit. The wait behind it is counted, and the call gives up at the limit.
# killed_measurement_call — kills the holder measurement's checks, leaving its
# run as it is, then makes a call bounded by INNER_CALL_TIMEOUT_S into $T/out;
# prints the call's status.
killed_measurement_call() {
    kill -KILL "${HOLDER_PIDS[measurement]}"
    wait "${HOLDER_PIDS[measurement]}" 2>/dev/null
    unset "HOLDER_PIDS[measurement]"
    timeout "$INNER_CALL_TIMEOUT_S" env -u CHECKS_ADMITTED "$CHECKS_COMMAND" -- "${MARK_RAN[@]}" >"$T/out" 2>&1
    printf '%s' "$?"
}
scope_root
export STUB_SCOPE_FAIL=1
start_holder measurement --exclusive --needs-mib "$EXCLUSIVE_ROW_NEED_MIB"
short_wait
rc=$(killed_measurement_call)
check "behind a measurement run in place whose checks is gone, a call gives up at the limit, not told its wait is not counted" \
      "$rc:$(ran_marker):$(out_has 'not counted'):$(detail_fields behind_exclusive_s)" "75:not-run:0:"
run_checks --status >/dev/null
check "--status says a measurement whose checks is gone holds the machine, and a wait behind it is counted" \
      "$(out_has 'a measurement whose checks is gone holds the machine'):$(out_has "$MEASUREMENT_WAIT_TEXT")" "1:0"
kill_in_place_groups "$ROOT"

scope_root
start_holder measurement --exclusive --needs-mib "$EXCLUSIVE_ROW_NEED_MIB"
short_wait
rc=$(killed_measurement_call)
check "behind a measurement in a scope whose checks is gone, a call gives up at the limit" \
      "$rc:$(ran_marker):$(out_has 'not counted')" "75:not-run:0"
kill_stub_groups

# CHECKS_ADMITTED in the form of a run in place, pid:<child>:<start>, from a
# call that is no descendant of the child: stale, and yet it names the
# measurement, so the call is known as made from inside it.
scope_root
export STUB_SCOPE_FAIL=1
start_holder measurement --exclusive --needs-mib "$EXCLUSIVE_ROW_NEED_MIB"
in_place_admission="pid:$(holder_record_field measurement child_pid):$(holder_record_field measurement child_start)"
short_wait
rc=$(run_checks_admitted "$in_place_admission" -- "${MARK_RAN[@]}")
check "a call whose CHECKS_ADMITTED names a measurement run in place, from outside it, still gives up at the limit" \
      "$rc:$(ran_marker):$(out_has "$MEASUREMENT_OWN_CALL_TEXT"):$(journal_has stale-admission)" "75:not-run:1:1"
stop_holders
kill_in_place_groups "$ROOT"

# A call stopped while it waits behind a measurement journals how long it was.
scope_root
start_run_until_ended measurement --exclusive --needs-mib "$EXCLUSIVE_ROW_NEED_MIB"
short_wait
start_waiter stopped
waited_behind_before_stop=$(wait_past_short_limit stopped)
stop_holder stopped
check "a call interrupted behind a measurement journals interrupted, with how long it waited behind one" \
      "$waited_behind_before_stop:$(journal_field event):$(waited_behind_measurement_past_limit)" "past:interrupted:yes"
end_run measurement
stop_holders

scope_root
start_holder first --needs-mib "$SMALL_NEED_MIB"
short_wait
rc=$(run_checks --exclusive --needs-mib "$EXCLUSIVE_ROW_NEED_MIB" -- "${MARK_RAN[@]}")
check "an exclusive call waits for every heavy run to end, however small" \
      "$rc:$(ran_marker):$(out_has "waiting: live run: heavy 'first'")" "75:not-run:1"
stop_holders

# --- the locks ---
scope_root
start_holder first
check "a live run holds one slot, and not the admission lock" \
      "$(lock_probe "$SLOT"):$(lock_probe "${SLOT_LOCK_PATHS[1]}"):$(lock_probe "$ADMISSION_LOCK_PATH")" \
      "$SLOT_PROBE_CONFLICT_STATUS:0:0"
# shellcheck disable=SC2016  # $$ and $1 are the inner shell's, by design
rc=$(run_checks -- bash -c 'ls -l "/proc/$$/fd/" >"$1"' _ "$T/fds")
check "a command started beside a live run holds no descriptor of a slot or of the admission lock" \
      "$rc:$(( $(grep -c ' -> ' "$T/fds") >= 3 )):$(grep -c -F -e 'slot.lock' -e 'slot-2.lock' -e 'admission.lock' "$T/fds")" \
      "0:1:0"
stop_holders

scope_root
set -m
flock -F "$ADMISSION_LOCK_PATH" sleep "$LONG_SLEEP_S" </dev/null >/dev/null 2>&1 &
admission_holder_pid=$!
set +m
wait_for "$TRIGGER_TIMEOUT_S" admission_lock_is_held || cannot_run "the admission lock was never held"
short_wait
rc=$(run_checks -- "${MARK_RAN[@]}")
kill -TERM -- "-$admission_holder_pid"
wait "$admission_holder_pid" 2>/dev/null
check "while another call is being admitted, a call waits: 75, not run" \
      "$rc:$(ran_marker):$(out_has 'slot busy: another call is being admitted')" "75:not-run:1"

# The record is what the next call counts, so the admission lock is held until
# it is written. A FIFO in the place of the record's half-written file stops the
# call at that write: it has its slot by then, and must still have the lock for
# as long as the write is stopped.
scope_root
# In a process group of its own, which the row ends whole: the call writes its
# record in a subshell ($(record_create …)), and that subshell stays stopped at
# the FIFO, holding both locks, after the call itself is gone. As checks_pid,
# so cleanup_table ends the group too when the table stops before this row does.
set -m
# shellcheck disable=SC2016  # $$ and the words are the inner shell's, by design
env -u CHECKS_ADMITTED bash -c 'mkfifo "$1/.tmp-$$" && exec "$2" -- true' _ "$RUNS_DIR" "$CHECKS_COMMAND" \
    </dev/null >"$T/background_out" 2>&1 &
stopped_call_pid=$!
set +m
disown "$stopped_call_pid"
checks_pid=$stopped_call_pid
# Either slot: a probe of the first, as the call tries it, sends the call to
# the second.
a_slot_is_held() {
    local slot_lock_path
    for slot_lock_path in "${SLOT_LOCK_PATHS[@]}"; do
        [[ $(lock_probe "$slot_lock_path") == "$SLOT_PROBE_CONFLICT_STATUS" ]] && return 0
    done
    return 1
}
wait_for "$TRIGGER_TIMEOUT_S" a_slot_is_held || cannot_run "the call stopped at its record never took a slot"
admission_lock_is_free() { ! admission_lock_is_held; }
lock_until_the_record=held
wait_for "$LOCK_STAYS_HELD_FOR_S" admission_lock_is_free && lock_until_the_record=released
kill -TERM "$stopped_call_pid"
wait_for "$GONE_TIMEOUT_S" pid_is_gone "$stopped_call_pid" || kill -KILL "$stopped_call_pid"
kill_job_group
check "the admission lock is held until the call's run record is written" "$lock_until_the_record" held

# A run that arrives between a call's look at the room and its locks: this
# flock plants the record of one, on its first call, and then runs the real
# flock. Under the locks the call looks again, and waits.
scope_root
start_sleeper
arrived_start_time=$(pid_start_time "$SLEEPER_PID")
printf '%s\n' format=1 kind=heavy label=arrived-meanwhile need_mib="$EXPECTED_RUNS_BUDGET_MIB" \
    outer_pid="$SLEEPER_PID" outer_start="$arrived_start_time" started_at="$EPOCHSECONDS" \
    unit=arrived.scope scope_dir="$ROOT/cgroup/checks.slice/arrived.scope" >"$T/arrived_record" ||
    cannot_run "writing the record to plant"
export STUB_FLOCK_REAL=$REAL_FLOCK_PATH STUB_RECORD_TO_PLANT="$T/arrived_record"
export STUB_PLANTED_RECORD_PATH="$RUNS_DIR/$SLEEPER_PID-$arrived_start_time"
short_wait
env -u CHECKS_ADMITTED PATH="$FLOCK_PLANT_BIN:$PATH" "$CHECKS_COMMAND" -- "${MARK_RAN[@]}" >"$T/out" 2>&1
check "a run that arrives between a call's look and its locks is seen under them, and the call waits" \
      "$?:$(ran_marker):$(out_has "live run: heavy 'arrived-meanwhile'")" "75:not-run:1"
kill "$SLEEPER_PID"
wait "$SLEEPER_PID" 2>/dev/null

# A call turned away under the locks keeps neither: it goes on waiting, and a
# slot it held meanwhile would be a slot nobody can take.
scope_root
start_sleeper
arrived_start_time=$(pid_start_time "$SLEEPER_PID")
printf '%s\n' format=1 kind=heavy label=arrived-meanwhile need_mib="$EXPECTED_RUNS_BUDGET_MIB" \
    outer_pid="$SLEEPER_PID" outer_start="$arrived_start_time" started_at="$EPOCHSECONDS" \
    unit=arrived.scope scope_dir="$ROOT/cgroup/checks.slice/arrived.scope" >"$T/arrived_record" ||
    cannot_run "writing the record to plant"
export STUB_FLOCK_REAL=$REAL_FLOCK_PATH STUB_RECORD_TO_PLANT="$T/arrived_record"
export STUB_PLANTED_RECORD_PATH="$RUNS_DIR/$SLEEPER_PID-$arrived_start_time"
env -u CHECKS_ADMITTED PATH="$FLOCK_PLANT_BIN:$PATH" "$CHECKS_COMMAND" --label turned-away -- "${MARK_RAN[@]}" \
    >"$T/holder-turned-away.out" 2>&1 &
HOLDER_PIDS[turned-away]=$!
turned_away_waits=no
wait_for "$TRIGGER_TIMEOUT_S" waiter_has_reason turned-away && turned_away_waits=yes
locks_kept_while_waiting=none
a_slot_is_held && locks_kept_while_waiting=a-slot
admission_lock_is_held && locks_kept_while_waiting+=+admission
check "a call turned away under the locks goes on waiting with no slot and no admission lock held" \
      "$turned_away_waits:$locks_kept_while_waiting:$(ran_marker)" "yes:none:not-run"
stop_holders
kill "$SLEEPER_PID"
wait "$SLEEPER_PID" 2>/dev/null

# A hold that is written between a call's look and its locks: the same flock
# plants it. Under the locks the call reads the windows again.
scope_root
HOLD_FILE="$ROOT/lane/HOLD"
mkdir -p "$ROOT/lane" || cannot_run "making $ROOT/lane"
register_lane example "hold $HOLD_FILE"
printf '%s\n' "$HOLD_TEXT" >"$T/hold_to_plant" || cannot_run "writing the hold to plant"
export STUB_FLOCK_REAL=$REAL_FLOCK_PATH STUB_RECORD_TO_PLANT="$T/hold_to_plant" STUB_PLANTED_RECORD_PATH=$HOLD_FILE
short_wait
env -u CHECKS_ADMITTED PATH="$FLOCK_PLANT_BIN:$PATH" "$CHECKS_COMMAND" -- "${MARK_RAN[@]}" >"$T/out" 2>&1
check "a hold written between a call's look and its locks is seen under them, and the call waits" \
      "$?:$(ran_marker):$(out_has "$HOLD_FILE")" "75:not-run:1"

# A record that cannot be read may be a live run's: it holds a slot, and since
# it cannot be counted nothing starts beside it.
scope_root
start_sleeper
unreadable_record_path="$RUNS_DIR/$SLEEPER_PID-$(pid_start_time "$SLEEPER_PID")"
plant_record "${unreadable_record_path##*/}" format=1 kind=heavy label=unreadable need_mib="$SMALL_NEED_MIB" \
    outer_pid="$SLEEPER_PID" outer_start="$(pid_start_time "$SLEEPER_PID")"
chmod 000 "$unreadable_record_path" || cannot_run "locking $unreadable_record_path"
short_wait
rc=$(run_checks --needs-mib "$SMALL_NEED_MIB" -- "${MARK_RAN[@]}")
check "a run record that cannot be read holds a slot, and nothing starts beside it" "$rc:$(ran_marker)" "75:not-run"
chmod 600 "$unreadable_record_path"
rm -f "${unreadable_record_path:?}"

# A record that names no need cannot be counted: not counted as nothing.
plant_record "${unreadable_record_path##*/}" format=1 kind=heavy label=no-need \
    outer_pid="$SLEEPER_PID" outer_start="$(pid_start_time "$SLEEPER_PID")" started_at="$EPOCHSECONDS" \
    unit=no-need.scope scope_dir="$ROOT/cgroup/checks.slice/no-need.scope"
rc=$(run_checks --needs-mib "$SMALL_NEED_MIB" -- "${MARK_RAN[@]}")
check "a run whose record names no need cannot be counted, and nothing starts beside it" \
      "$rc:$(ran_marker):$(out_has 'nothing starts beside a run whose memory cannot be counted')" "75:not-run:1"
rm -f "${unreadable_record_path:?}"
kill "$SLEEPER_PID"
wait "$SLEEPER_PID" 2>/dev/null

# --- the second witness, scope by scope ---
scope_root
start_holder first
unrecorded_scope_dir="$ROOT/cgroup/$CONTAINED_SLICE_NAME/checks-9-9.scope"
{ mkdir "$unrecorded_scope_dir" && printf 'populated 1\n' >"$unrecorded_scope_dir/cgroup.events"; } ||
    cannot_run "making a scope no record names"
short_wait
rc=$(run_checks -- "${MARK_RAN[@]}")
check "a populated scope no record explains blocks, though the slice's other run is recorded" \
      "$rc:$(ran_marker):$(out_has 'holds a run that no run record explains (checks-9-9.scope in it is populated)')" \
      "75:not-run:1"
printf 'populated 0\n' >"$unrecorded_scope_dir/cgroup.events" || cannot_run "emptying the unrecorded scope"
export CHECKS_TEST_MAX_WAIT_S=$WIDE_MAX_WAIT_S
rc=$(run_checks -- "${MARK_RAN[@]}")
# Beside the first run, which is still live: a call that only waited for it to
# end would have run too.
check "a scope that is there and not populated blocks nothing" "$rc:$(ran_marker):$(holder_alive first)" "0:yes:yes"
stop_holders

# slice_witness_after_records POPULATED_AFTER — prints the status of the second
# witness (slice_unexplained_run) for a slice that reads `populated 1` with no
# cgroup inside it, when no live record explains it and, once the records have
# been read, the slice reads `populated POPULATED_AFTER`: a run that ended in
# that moment, its record gone, left it 0. Call it in a $(…) only.
slice_witness_after_records() {
    local populated_after=$1
    SLICE_CGROUP_DIR="$ROOT/witness-slice"
    { mkdir -p "$SLICE_CGROUP_DIR" && printf 'populated 1\n' >"$SLICE_CGROUP_DIR/$CGROUP_EVENTS_FILE"; } ||
        cannot_run "writing the slice of the witness row"
    # The records are read: none is live, and the slice now reads as given.
    heavy_scope_run_is_live() {
        printf 'populated %s\n' "$populated_after" >"$SLICE_CGROUP_DIR/$CGROUP_EVENTS_FILE"
        return 1
    }
    slice_unexplained_run >/dev/null
    printf '%s' "$?"
}
admission_root
check "a run that ends while a waiting call reads the records is not called a run no record explains; one that stays is" \
      "$(slice_witness_after_records 0);$(slice_witness_after_records 1)" "1;0"

# A run that starts between the reading of the records and of the scopes: its
# scope is populated and on no list yet. Here the records name no scope at the
# first reading and name it at the second, as they would for such a run.
scope_root
started_meanwhile_scope_dir="$ROOT/cgroup/$CONTAINED_SLICE_NAME/checks-7-7.scope"
{ mkdir "$started_meanwhile_scope_dir" && printf 'populated 1\n' >"$started_meanwhile_scope_dir/cgroup.events"; } ||
    cannot_run "making the scope of a run that starts meanwhile"
unexplained_at_second_look=$(
    rm -f "$T/records_were_read"
    live_heavy_scope_dirs() {
        if [[ -e $T/records_were_read ]]; then printf '%s\n' "$started_meanwhile_scope_dir"; fi
        : >"$T/records_were_read"
    }
    slice_unexplained_child
    printf ':%s' "$?"
)
check "a scope found populated and on no record's list is looked at again before it is called unexplained" \
      "$unexplained_at_second_look" ":1"

# --- passing a head that cannot start ---
# ZviBaratz/checks-gate#13: a head that claims more memory than is available,
# with nothing live, and a call behind it that fits.
scope_root
set_available_mib "$PASSING_ROW_AVAILABLE_MIB"
plant_head heavy "$LARGEST_NEED_MIB" memory 0
rc=$(run_checks --needs-mib "$SMALL_NEED_MIB" -- "${MARK_RAN[@]}")
check "a run that fits goes past a head waiting on memory, and its journal says so" \
      "$rc:$(ran_marker):$(detail_fields beside passed_head)" "0:yes:passed_head=1"
remove_planted_head

scope_root
set_available_mib "$PASSING_ROW_AVAILABLE_MIB"
plant_head heavy "$LARGEST_NEED_MIB" memory "$HEAD_WAITED_INSIDE_LIMIT_S"
rc=$(run_checks --needs-mib "$SMALL_NEED_MIB" -- "${MARK_RAN[@]}")
passed_inside_limit="$rc:$(ran_marker)"
remove_planted_head
scope_root
set_available_mib "$PASSING_ROW_AVAILABLE_MIB"
plant_head heavy "$LARGEST_NEED_MIB" memory "$HEAD_WAITED_AT_LIMIT_S"
short_wait
rc=$(run_checks --needs-mib "$SMALL_NEED_MIB" -- "${MARK_RAN[@]}")
check "a head is passed until it has waited ten minutes, and not at ten" \
      "$passed_inside_limit $rc:$(ran_marker):$(out_has "not next: the heavy call 'planted-head'")" \
      "0:yes 75:not-run:1"
remove_planted_head

scope_root
plant_head heavy "$SMALL_NEED_MIB" run 0
short_wait
rc=$(run_checks --needs-mib "$SMALL_NEED_MIB" -- "${MARK_RAN[@]}")
check "a head that could start now is not passed, whatever its ticket says" \
      "$rc:$(ran_marker):$(out_has "not next: the heavy call 'planted-head'")" "75:not-run:1"
remove_planted_head

scope_root
set_available_mib "$PASSING_ROW_AVAILABLE_MIB"
plant_head exclusive "$LARGEST_NEED_MIB" memory 0
short_wait
rc=$(run_checks --needs-mib "$SMALL_NEED_MIB" -- "${MARK_RAN[@]}")
check "an exclusive head is never passed" "$rc:$(ran_marker)" "75:not-run"
remove_planted_head

scope_root
set_available_mib "$PASSING_ROW_AVAILABLE_MIB"
plant_head heavy "$LARGEST_NEED_MIB" turn 0
short_wait
rc=$(run_checks --needs-mib "$SMALL_NEED_MIB" -- "${MARK_RAN[@]}")
passed_a_head_waiting_its_turn="$rc:$(ran_marker)"
remove_planted_head
scope_root
set_available_mib "$PASSING_ROW_AVAILABLE_MIB"
plant_head heavy "$LARGEST_NEED_MIB" memory ''
short_wait
rc=$(run_checks --needs-mib "$SMALL_NEED_MIB" -- "${MARK_RAN[@]}")
check "a head that does not say it waits on memory or a run, or since when, is not passed" \
      "$passed_a_head_waiting_its_turn $rc:$(ran_marker)" "75:not-run 75:not-run"
remove_planted_head

scope_root
set_available_mib "$PASSING_ROW_AVAILABLE_MIB"
plant_head heavy '' memory "$HEAD_WAITED_FOR_STATUS_S"
short_wait
rc=$(run_checks --needs-mib "$SMALL_NEED_MIB" -- "${MARK_RAN[@]}")
check "a head whose need cannot be read is not passed: doubt does not pass" "$rc:$(ran_marker)" "75:not-run"
remove_planted_head

# The same through real calls: a head that does not fit beside the live run,
# and a small call behind it that does.
scope_root
start_holder large --needs-mib "$LARGE_NEED_MIB"
start_waiter head --needs-mib "$LARGE_NEED_MIB"
head_said_since_when=no
wait_for "$TRIGGER_TIMEOUT_S" waiter_noted_head_wait head && head_said_since_when=yes
head_wait_first=$(waiter_head_wait head)
short_wait
rc=$(run_checks --needs-mib "$SMALL_NEED_MIB" -- "${MARK_RAN[@]}")
check "a run that fits goes past a head that does not fit beside the live run, which waits on" \
      "$head_said_since_when:$rc:$(ran_marker):$(detail_fields beside passed_head):$(holder_alive head)" \
      "yes:0:yes:beside=1 passed_head=1:yes"
# The call behind must still be waiting when its ticket is read: one that had
# given up has no ticket, and would say nothing either.
export CHECKS_TEST_MAX_WAIT_S=$WIDE_MAX_WAIT_S
start_waiter behind --needs-mib "$LARGE_NEED_MIB"
behind_said_why=no
wait_for "$TRIGGER_TIMEOUT_S" waiter_has_reason behind && behind_said_why=yes
# Past a second and several polls: a time written again would be a later one.
sleep "$PAST_ONE_SECOND_S"
head_wait_is_unchanged=no
[[ -n $head_wait_first && $(waiter_head_wait head) == "$head_wait_first" ]] && head_wait_is_unchanged=yes
behind_head_wait=$(waiter_head_wait behind)
behind_still_waits=no
waiter_ticket behind >/dev/null && behind_still_waits=yes
check "the head says once since when it waits, and a call behind it says nothing of that" \
      "$head_wait_is_unchanged:$behind_said_why:$behind_still_waits:$behind_head_wait" "yes:yes:yes:"
stop_holders

# ZviBaratz/checks-gate#13 again: behind two runs nothing could pass the head,
# so its ten minutes have not begun. They begin when a slot is free and it is
# the budget that keeps the head waiting.
scope_root
start_holder large --needs-mib "$LARGE_NEED_MIB"
start_holder small --needs-mib "$SMALL_NEED_MIB"
start_waiter head --needs-mib "$LARGE_NEED_MIB"
wait_for "$TRIGGER_TIMEOUT_S" waiter_has_reason head || cannot_run "the head behind two runs never said why it waits"
# Past a second and several polls: a head that noted its wait would have by now.
sleep "$PAST_ONE_SECOND_S"
head_wait_behind_full_slots=$(waiter_head_wait head)
head_still_waits=no
waiter_ticket head >/dev/null && head_still_waits=yes
stop_holder small
head_wait_began=no
wait_for "$TRIGGER_TIMEOUT_S" waiter_noted_head_wait head && head_wait_began=yes
check "behind two live runs the head's ten minutes have not begun; they begin once a slot is free" \
      "$head_still_waits:$head_wait_behind_full_slots:$head_wait_began" "yes::yes"
stop_holders

# The ten minutes are counted once: from the budget to memory they go on.
scope_root
start_holder large --needs-mib "$LARGE_NEED_MIB"
start_waiter head --needs-mib "$LARGE_NEED_MIB"
wait_for "$TRIGGER_TIMEOUT_S" waiter_noted_head_wait head || cannot_run "the head never said since when it waits"
head_wait_first=$(waiter_head_wait head)
# Past a second: a time written again would be a later one.
sleep "$PAST_ONE_SECOND_S"
set_available_mib "$BELOW_FLOOR_MIB"
stop_holder large
head_waits_on_memory() {
    local head_ticket_path
    head_ticket_path=$(waiter_ticket head) || return 1
    [[ $(ticket_field "$head_ticket_path" waits_on) == "$WAITS_ON_MEMORY" ]]
}
head_went_to_memory=no
wait_for "$TRIGGER_TIMEOUT_S" head_waits_on_memory && head_went_to_memory=yes
sleep "$PAST_ONE_SECOND_S"
head_wait_went_on=no
[[ -n $head_wait_first && $(waiter_head_wait head) == "$head_wait_first" ]] && head_wait_went_on=yes
check "the head's ten minutes do not start again when it goes from the budget to memory" \
      "$head_went_to_memory:$head_wait_went_on" "yes:yes"
stop_holders

# --- two starved runs: the later one is stopped ---
modelled_scope_root
set_slice_use "$STARVED_CASE_MEMORY_BYTES" "$STARVED_CASE_SWAP_BYTES"
set_full_avg60 "$STARVED_CASE_FULL_AVG60"
other_scope_dir="$ROOT/cgroup/$CONTAINED_SLICE_NAME/other-run.scope"
mkdir "$other_scope_dir" || cannot_run "making $other_scope_dir"
# The modelled run's record, and the other run's.
OWN_RECORD_NAME=100-1
OTHER_RECORD_NAME=200-1
# write_other_run STARTED_AT FULL_AVG60 — the other run's record, owned by this
# shell (so it claims a slot), and its scope's memory.pressure.
write_other_run() {
    plant_record "$OTHER_RECORD_NAME" format=1 kind=heavy label=other need_mib=100 outer_pid=$$ \
        outer_start="$(pid_start_time "$$")" started_at="$1" unit=other-run.scope scope_dir="$other_scope_dir"
    printf 'some avg10=99.00 avg60=99.00 avg300=99.00 total=1\nfull avg10=99.00 avg60=%s avg300=99.00 total=1\n' \
        "$2" >"$other_scope_dir/memory.pressure" || cannot_run "writing the other run's pressure"
}
# due_after_two_polls — prints STARVED_MS/STARVED_DUE_MS/STARVED_FULL_AVG60 (the
# run's own reading, whatever another run's is) after two polls of
# MODELLED_POLL_MS of the modelled run, whose record is OWN_RECORD_NAME.
due_after_two_polls() {
    reset_starved_time
    # shellcheck disable=SC2034  # count_starved_poll reads it
    POLL_ELAPSED_MS=$MODELLED_POLL_MS
    count_starved_poll "$MODELLED_SCOPE_DIR" "$RUNS_DIR/$OWN_RECORD_NAME"
    count_starved_poll "$MODELLED_SCOPE_DIR" "$RUNS_DIR/$OWN_RECORD_NAME"
    printf '%s/%s/%s' "$STARVED_MS" "$STARVED_DUE_MS" "$STARVED_FULL_AVG60"
}
# What due_after_two_polls prints when the starved time counts, and when not.
readonly STARVED_TIME_COUNTS="$TWO_MODELLED_POLLS_MS/$TWO_MODELLED_POLLS_MS/$STARVED_CASE_FULL_AVG60"
readonly STARVED_TIME_WAITS="$TWO_MODELLED_POLLS_MS/0/$STARVED_CASE_FULL_AVG60"
plant_record "$OWN_RECORD_NAME" format=1 kind=heavy label=own need_mib=100 started_at=1000 \
    unit="$ADMITTED_UNIT" scope_dir="$MODELLED_SCOPE_DIR"
write_other_run 2000 "$STARVED_CASE_FULL_AVG60"
check "starved beside a later run that is stalled too: its time is measured, and none counts towards its stop" \
      "$(due_after_two_polls)" "$STARVED_TIME_WAITS"
write_other_run 2000 "$HEALTHY_CASE_FULL_AVG60"
check "starved beside a later run that gets on: its time counts towards its stop, and its reading stays its own" \
      "$(due_after_two_polls)" "$STARVED_TIME_COUNTS"
# A record whose checks is gone and whose scope has emptied claims no slot.
plant_record "$OTHER_RECORD_NAME" format=1 kind=heavy label=other need_mib=100 outer_pid="$(gone_pid)" \
    outer_start="$ANY_START_TIME" started_at=2000 unit=other-run.scope scope_dir="$other_scope_dir"
printf 'some avg10=99.00 avg60=99.00 avg300=99.00 total=1\nfull avg10=99.00 avg60=%s avg300=99.00 total=1\n' \
    "$STARVED_CASE_FULL_AVG60" >"$other_scope_dir/memory.pressure" || cannot_run "writing the ended run's pressure"
printf 'populated 0\n' >"$other_scope_dir/cgroup.events" || cannot_run "emptying the ended run's scope"
check "a later run that has ended, its record and its scope's files still there, spares nothing" \
      "$(due_after_two_polls)" "$STARVED_TIME_COUNTS"
write_other_run 500 "$STARVED_CASE_FULL_AVG60"
check "starved beside an earlier run: this one is the later, and its time counts" \
      "$(due_after_two_polls)" "$STARVED_TIME_COUNTS"
write_other_run 1000 "$STARVED_CASE_FULL_AVG60"
due_beside_the_later_name=$(due_after_two_polls)
rm -f "${RUNS_DIR:?}/${OTHER_RECORD_NAME:?}"
OTHER_RECORD_NAME=050-1
write_other_run 1000 "$STARVED_CASE_FULL_AVG60"
check "admitted in the same second: the record's name decides, so one of the two is the later" \
      "$due_beside_the_later_name $(due_after_two_polls)" "$STARVED_TIME_WAITS $STARVED_TIME_COUNTS"
rm -f "${RUNS_DIR:?}/${OTHER_RECORD_NAME:?}"
check "starved alone: its time counts, as before" \
      "$(due_after_two_polls)" "$STARVED_TIME_COUNTS"

# One poll alone, one beside a later run that is stalled too, one alone again:
# the first poll's time is held through the second, and the third adds to it.
OTHER_RECORD_NAME=200-1
reset_starved_time
# shellcheck disable=SC2034  # count_starved_poll reads it
POLL_ELAPSED_MS=$MODELLED_POLL_MS
count_starved_poll "$MODELLED_SCOPE_DIR" "$RUNS_DIR/$OWN_RECORD_NAME"
write_other_run 2000 "$STARVED_CASE_FULL_AVG60"
count_starved_poll "$MODELLED_SCOPE_DIR" "$RUNS_DIR/$OWN_RECORD_NAME"
due_while_spared=$STARVED_DUE_MS
rm -f "${RUNS_DIR:?}/${OTHER_RECORD_NAME:?}"
count_starved_poll "$MODELLED_SCOPE_DIR" "$RUNS_DIR/$OWN_RECORD_NAME"
check "time that counted before a later run stalled is held while it does, and goes on after" \
      "$due_while_spared:$STARVED_MS/$STARVED_DUE_MS" "$MODELLED_POLL_MS:$(( 3 * MODELLED_POLL_MS ))/$TWO_MODELLED_POLLS_MS"
check "time held while a later run stalls is in the total, and is no break" \
      "$(starved_fields)" "starved_s=30.000 starved_total_s=30.000 starved_breaks=0"

# As the earlier of the two runs of 2026-12-14 may have: every starved poll of
# it was held for the later one, so none counted towards its stop.
reset_starved_time
write_other_run 2000 "$STARVED_CASE_FULL_AVG60"
count_starved_poll "$MODELLED_SCOPE_DIR" "$RUNS_DIR/$OWN_RECORD_NAME"
count_starved_poll "$MODELLED_SCOPE_DIR" "$RUNS_DIR/$OWN_RECORD_NAME"
due_before_the_dip=$STARVED_DUE_MS
set_full_avg60 "$HEALTHY_CASE_FULL_AVG60"
count_starved_poll "$MODELLED_SCOPE_DIR" "$RUNS_DIR/$OWN_RECORD_NAME"
rm -f "${RUNS_DIR:?}/${OTHER_RECORD_NAME:?}"
set_full_avg60 "$STARVED_CASE_FULL_AVG60"
check "the end of time that was all held for a later run is a break too, under its sign" \
      "$due_before_the_dip:$(starved_fields)" \
      "0:starved_s=20.000 starved_total_s=20.000 starved_breaks=1 breaks_stall=1"

# A poll that is not starved ends the stretch: what counted towards the stop
# starts from nothing, as the stretch does.
reset_starved_time
count_starved_poll "$MODELLED_SCOPE_DIR" "$RUNS_DIR/$OWN_RECORD_NAME"
set_full_avg60 "$HEALTHY_CASE_FULL_AVG60"
count_starved_poll "$MODELLED_SCOPE_DIR" "$RUNS_DIR/$OWN_RECORD_NAME"
due_after_the_break=$STARVED_DUE_MS
set_full_avg60 "$STARVED_CASE_FULL_AVG60"
count_starved_poll "$MODELLED_SCOPE_DIR" "$RUNS_DIR/$OWN_RECORD_NAME"
check "a poll that is not starved sets what counts towards the stop back to nothing" \
      "$due_after_the_break:$STARVED_MS/$STARVED_DUE_MS" "0:$MODELLED_POLL_MS/$MODELLED_POLL_MS"

# A later run whose checks was killed: still live in its scope, and stalled,
# but nobody is there to stop it in this run's place.
plant_record "$OTHER_RECORD_NAME" format=1 kind=heavy label=other need_mib=100 outer_pid="$(gone_pid)" \
    outer_start="$ANY_START_TIME" started_at=2000 unit=other-run.scope scope_dir="$other_scope_dir"
printf 'some avg10=99.00 avg60=99.00 avg300=99.00 total=1\nfull avg10=99.00 avg60=%s avg300=99.00 total=1\n' \
    "$STARVED_CASE_FULL_AVG60" >"$other_scope_dir/memory.pressure" || cannot_run "writing the unwatched run's pressure"
printf 'populated 1\n' >"$other_scope_dir/cgroup.events" || cannot_run "populating the unwatched run's scope"
check "a later run whose checks is gone spares nothing, though it is live and stalled" \
      "$(due_after_two_polls)" "$STARVED_TIME_COUNTS"
rm -f "${RUNS_DIR:?}/${OTHER_RECORD_NAME:?}"

# Whose swap ran out. The run's own is a twentieth of it; the rest is a live
# neighbour's, or was left by ended runs, or cannot be told.
readonly SMALL_OWN_SWAP_BYTES=$(( STARVED_CASE_SWAP_BYTES / 20 ))
readonly MOST_OF_THE_SWAP_BYTES=$(( STARVED_CASE_SWAP_BYTES * 9 / 10 ))
readonly LITTLE_OF_THE_SWAP_BYTES=$(( STARVED_CASE_SWAP_BYTES / 10 ))
# starved_line_beside OTHER_SWAP_BYTES — prints the line a starved modelled run
# is given when the live neighbour's scope holds OTHER_SWAP_BYTES of swap
# (nothing readable when that is empty), then its detail. Call it in a $(…)
# only: it loads the three modules the line is built from, which the rest of
# the table does not call in this shell.
starved_line_beside() {
    local module_of_the_line
    for module_of_the_line in timer in-scope left-in-memory; do
        # shellcheck disable=SC1090  # each is linted as a file of its own
        source "$CHECKS_LIB_DIR/$module_of_the_line.sh" || cannot_run "loading $module_of_the_line.sh"
    done
    printf '%s\n' "$SMALL_OWN_SWAP_BYTES" >"$MODELLED_SCOPE_DIR/memory.swap.current" ||
        cannot_run "writing the modelled run's swap"
    rm -f "$other_scope_dir/memory.swap.current"
    if [[ -n $1 ]]; then
        printf '%s\n' "$1" >"$other_scope_dir/memory.swap.current" || cannot_run "writing the neighbour's swap"
    fi
    run_is_starved "$MODELLED_SCOPE_DIR" || cannot_run "the modelled run is not starved"
    # shellcheck disable=SC2034  # starved_run_line reads them
    STARVED_MS=$EXPECTED_MAX_STARVED_MS RUN_LABEL=modelled
    starved_run_line 2>&1
    starved_readings_text
}
# line_says LINE NEEDLE — prints 1 when LINE holds NEEDLE, else 0.
line_says() {
    if [[ $1 == *"$2"* ]]; then printf 1; else printf 0; fi
}
readonly MOST_OF_THE_SWAP_MIB=$(( MOST_OF_THE_SWAP_BYTES / BYTES_IN_A_MIB ))
starved_line=$(starved_line_beside "$MOST_OF_THE_SWAP_BYTES")
check "a run starved while a live neighbour holds most of the swap is told that, and not to clear what ended runs left" \
      "$(line_says "$starved_line" "$MOST_OF_THE_SWAP_MIB another live run's"):$(line_says "$starved_line" "a run still live beside it holds $MOST_OF_THE_SWAP_MIB MiB of it: rerun it once that run has ended"):$(line_says "$starved_line" 'left by runs that have ended'):$(line_says "$starved_line" 'it would likely starve again'):$(line_says "$starved_line" "other_runs_swap=$MOST_OF_THE_SWAP_BYTES")" \
      "1:1:0:0:1"
starved_line_beside_little=$(starved_line_beside "$LITTLE_OF_THE_SWAP_BYTES")
starved_line_beside_unknown=$(starved_line_beside '')
check "beside a neighbour that holds little of it, ended runs are named; beside one that cannot be read, nobody is" \
      "$(line_says "$starved_line_beside_little" 'most of that swap was left by runs that have ended'):$(line_says "$starved_line_beside_unknown" 'left by runs that have ended'):$(line_says "$starved_line_beside_unknown" 'how much of it another live run holds cannot be read'):$(line_says "$starved_line_beside_unknown" 'other_runs_swap=unreadable')" \
      "1:0:1:1"

starved_run_root
export CHECKS_TEST_MAX_STARVED_S=$TWO_STARVED_LIMIT_S
start_holder earlier
sleep "$BETWEEN_TWO_STARTS_S"
start_holder later
wait "${HOLDER_PIDS[later]}"
later_status=$?
earlier_alive_then=$(holder_alive earlier)
first_starved_label=$(awk -F'\t' '$2 == "starved" { print $4; exit }' "$JOURNAL")
wait "${HOLDER_PIDS[earlier]}"
check "of two starved runs the later is stopped first, with 122; the earlier only once it starves alone" \
      "$later_status:$earlier_alive_then:$first_starved_label:$?" "122:yes:later:122"
HOLDER_PIDS=()

# --- an OOM kill at a ceiling two runs share ---
scope_root
export STUB_OOM_KILL=1
rc=$(run_checks -- sleep 30)
killed_alone="$rc:$(out_has '8G ceiling'):$(out_has 'another run was live beside it')"
unset STUB_OOM_KILL
scope_root
start_holder neighbour
export STUB_OOM_KILL=1
rc=$(run_checks -- sleep 30)
unset STUB_OOM_KILL
check "a run killed at the ceiling beside another is told the ceiling is for the two, and that either may be killed" \
      "$killed_alone $rc:$(out_has '8G ceiling'):$(out_has 'another run was live beside it, and the ceiling is for the two together'):$(detail_fields beside)" \
      "137:1:0 137:1:1:beside=1"
stop_holders

# --- what a run left in memory, beside another run ---
# A command during which the neighbour writes FILE, of MIB, and its scope and
# the slice come to hold it: SCOPE_DIR SCOPE_SHMEM_BYTES SLICE_DIR
# SLICE_SHMEM_BYTES FILE MIB.
# shellcheck disable=SC2016  # the words are the inner shell's, by design
SET_NEIGHBOUR_AND_SLICE=(bash -c '
    mkdir -p -- "${5%/*}" && fallocate -l "$6MiB" -- "$5" &&
    printf "anon 4096\nshmem %s\n" "$2" >"$1/memory.stat" &&
    printf "anon 4096\nshmem %s\nshmem_thp 1\n" "$4" >"$3/memory.stat"' _)
# neighbour_holds BYTES — the live holder `neighbour` holds BYTES in files in
# RAM, and the slice that much more than ended runs left.
neighbour_holds() {
    local neighbour_scope_dir
    neighbour_scope_dir=$(holder_scope_dir neighbour)
    printf 'anon 4096\nshmem %s\n' "$1" >"$neighbour_scope_dir/memory.stat" ||
        cannot_run "writing what the neighbour holds"
    set_slice_held 0 "$(( ALREADY_HELD_BYTES + $1 ))"
}

left_root
start_holder neighbour
neighbour_holds "$NEIGHBOUR_HELD_BYTES"
rc=$(run_checks --label "$LEFT_ROW_LABEL" -- "${SET_NEIGHBOUR_AND_SLICE[@]}" "$(holder_scope_dir neighbour)" \
    "$(( NEIGHBOUR_HELD_BYTES + LEFT_BYTES ))" "$ROOT/cgroup/$CONTAINED_SLICE_NAME" \
    "$(( ALREADY_HELD_BYTES + NEIGHBOUR_HELD_BYTES + LEFT_BYTES ))" "$MEMORY_DIR/neighbour/file" "$LEFT_MIB")
check "what a live neighbour came to hold while a run ran is not counted as left by that run" \
      "$rc:$(said_left):$(detail_fields left_mib unplaced_mib)" "0:0:"
stop_holders

left_root
start_holder neighbour
neighbour_holds "$NEIGHBOUR_HELD_BYTES"
rc=$(run_leaving 0 "$(( ALREADY_HELD_BYTES + NEIGHBOUR_HELD_BYTES + LEFT_BYTES ))" "$MEMORY_DIR/beside/file" "$LEFT_MIB")
check "a run that leaves files beside a live neighbour is told how much, the neighbour's own left out" \
      "$rc:$(said_left):$(detail_fields left_mib)" "0:1:left_mib=$LEFT_MIB"
stop_holders

left_root
start_holder neighbour
set_slice_held 0 "$(( ALREADY_HELD_BYTES + NEIGHBOUR_HELD_BYTES ))"
rc=$(run_leaving 0 "$(( ALREADY_HELD_BYTES + NEIGHBOUR_HELD_BYTES + LEFT_BYTES ))" "$MEMORY_DIR/beside/file" "$LEFT_MIB")
check "beside a neighbour whose scope cannot be read, a run is told nothing of what it left" \
      "$rc:$(said_left):$(detail_fields left_mib unplaced_mib)" "0:0:"
stop_holders

# A command that journals another call's end event, dated now, then makes the
# slice hold more, as LEAVE_FILES does: JOURNAL KIND PID RUN_SECONDS, then
# SLICE_DIR SWAP_BYTES SHMEM_BYTES FILE MIB.
# shellcheck disable=SC2016  # the words are the inner shell's, by design
JOURNAL_ANOTHER_END_THEN_LEAVE=(bash -c '
    journal_path=$1 kind=$2 pid=$3 run_seconds=$4 slice_dir=$5 swap_bytes=$6 shmem_bytes=$7 file=$8 file_mib=$9
    mkdir -p -- "${file%/*}" && fallocate -l "${file_mib}MiB" -- "$file" || exit 2
    printf "%s\tended\t%s\tanother\tcheckout\t%s\t100\t0.000\t\t0\tyes\t%s\t5\t0\t\n" \
        "$(date +%Y-%m-%dT%H:%M:%S%z)" "$kind" "$pid" "$run_seconds" >>"$journal_path" || exit 2
    printf "%s\n" "$swap_bytes" >"$slice_dir/memory.swap.current"
    printf "anon 4096\nshmem %s\nshmem_thp 1\n" "$shmem_bytes" >"$slice_dir/memory.stat"' _)
# The pid the other call's end event names: no call of the table has it.
readonly ANOTHER_CALL_PID=1
# run_leaving_after_another_end KIND RUN_SECONDS — a run that leaves LEFT_BYTES,
# during which the journal gets the end event of another call of KIND that ran
# RUN_SECONDS (empty: it only waited); prints the exit status.
run_leaving_after_another_end() {
    run_checks --label "$LEFT_ROW_LABEL" -- "${JOURNAL_ANOTHER_END_THEN_LEAVE[@]}" "$JOURNAL" "$1" \
        "$ANOTHER_CALL_PID" "$2" "$ROOT/cgroup/$CONTAINED_SLICE_NAME" 0 "$(( ALREADY_HELD_BYTES + LEFT_BYTES ))" \
        "$MEMORY_DIR/own/file" "$LEFT_MIB"
}
left_root
rc=$(run_leaving_after_another_end heavy 1.000)
check "a run during which another heavy run ended is told nothing: what was left may be the other's" \
      "$rc:$(said_left):$(detail_fields left_mib unplaced_mib)" "0:0:"
left_root
rc=$(run_leaving_after_another_end exclusive 1.000)
left_after_an_exclusive_end="$rc:$(said_left):$(detail_fields left_mib)"
left_root
rc=$(run_leaving_after_another_end heavy '')
check "an exclusive run's end, or a heavy call that only waited, takes nothing from what a run is told" \
      "$left_after_an_exclusive_end $rc:$(said_left):$(detail_fields left_mib)" \
      "0:1:left_mib=$LEFT_MIB 0:1:left_mib=$LEFT_MIB"

# The journal's time is to the second: the earlier run ends more than one before
# the next starts.
left_root
earlier_status=$(run_checks --label earlier-run -- true)
sleep "$PAST_ONE_SECOND_S"
rc=$(run_leaving 0 "$(( ALREADY_HELD_BYTES + LEFT_BYTES ))" "$MEMORY_DIR/after an earlier run/file" "$LEFT_MIB")
check "a heavy run that ended before this one started takes nothing from what it is told" \
      "$earlier_status:$rc:$(said_left):$(detail_fields left_mib)" "0:0:1:left_mib=$LEFT_MIB"

# --- --status ---
scope_root
start_holder large --needs-mib "$LARGE_NEED_MIB"
run_checks --status >/dev/null
check "--status says what the budget counts and how many slots are held" \
      "$(out_has "budget: $LARGE_NEED_MIB of $EXPECTED_RUNS_BUDGET_MIB MiB counted, 1 of $EXPECTED_SLOTS slots held")" 1
stop_holders
run_checks --status >/dev/null
check "--status says nothing of the budget when nothing is live" "$(out_has 'budget:')" 0

scope_root
export STUB_SCOPE_FAIL=1
start_holder in-place
unset STUB_SCOPE_FAIL
run_checks --status >/dev/null
check "--status says when a live run cannot be counted" \
      "$(out_has "budget: a live run's memory cannot be counted, so nothing starts beside it (1 of $EXPECTED_SLOTS slots held)")" 1
stop_holders

scope_root
start_holder measurement --exclusive --needs-mib "$EXCLUSIVE_ROW_NEED_MIB"
run_checks --status >/dev/null
check "--status names a measurement that has the machine to itself" \
      "$(out_has "budget: a measurement has the machine to itself, so nothing starts beside it (1 of $EXPECTED_SLOTS slots held)"):$(out_has 'cannot be counted')" "1:0"
stop_holders

scope_root
plant_head heavy "$LARGEST_NEED_MIB" memory "$HEAD_WAITED_FOR_STATUS_S"
own_start_time=$(pid_start_time "$$")
plant_ticket "$OLD_ARRIVAL-$$" "$$" "$own_start_time" heavy
plant_ticket "$YOUNG_ARRIVAL-$$" "$$" "$own_start_time" heavy
run_checks --status >/dev/null
check "--status says how long the head has waited on memory, how many are behind it, and that it may be passed" \
      "$(out_has 'the head first waited on memory or the budget 2m ago, with 2 behind it; a call that fits may pass it for another 7m')" 1
remove_planted_head

scope_root
plant_head heavy "$LARGEST_NEED_MIB" run "$HEAD_WAITED_AT_LIMIT_S"
run_checks --status >/dev/null
status_head_past_limit=$(out_has 'the head first waited on memory or the budget 10m ago, with 0 behind it; nothing passes it now')
remove_planted_head
scope_root
plant_head exclusive "$EXCLUSIVE_ROW_NEED_MIB" run "$HEAD_WAITED_FOR_STATUS_S"
run_checks --status >/dev/null
check "--status says when nothing passes the head: after ten minutes, and an exclusive one ever" \
      "$status_head_past_limit:$(out_has 'with 0 behind it; nothing passes an exclusive call')" "1:1"
remove_planted_head

scope_root
plant_head heavy "$LARGEST_NEED_MIB" turn "$HEAD_WAITED_FOR_STATUS_S"
run_checks --status >/dev/null
status_head_waiting_turn=$(out_has 'the head first waited')
remove_planted_head
scope_root
plant_head heavy "$LARGEST_NEED_MIB" memory ''
run_checks --status >/dev/null
check "--status has no such line for a head that waits on its turn, or has not said since when" \
      "$status_head_waiting_turn:$(out_has 'the head first waited')" "0:0"
remove_planted_head

# --- --status ------------------------------------------------------------------
section "--status"

readonly STATUS_STAMP_GAP_S=0.05
readonly STATUS_HELD_SLOT_SLEEP_S=30
readonly STATUS_STALLED_TICKET_AGE_S=300
readonly STATUS_LIVE_RUN_AGE_S=125
readonly STATUS_MEMORY_MIB=9000
readonly STATUS_FLOOR_MIB=2048
readonly STATUS_SEAM_MEMORY_MIB=123456
readonly STATUS_EXCLUSIVE_ARRIVAL=1000000000000005
readonly STATUS_HEAVY_ARRIVAL=1000000000000001
readonly STATUS_STALLED_ARRIVAL=1000000000000000

# plant_status_ticket NAME PID KIND LABEL REASON — writes a ticket file into the
# queue with a chosen label and reason (plant_ticket's label is fixed).
plant_status_ticket() {
    printf 'pid=%s\nstart_time=%s\nkind=%s\nlabel=%s\nneed_mib=100\nreason=%s\nsince=0\n' \
        "$2" "$ANY_START_TIME" "$3" "$4" "$5" >"$QUEUE_DIR/$1" || cannot_run "planting the ticket $1"
}
# status_line_of NEEDLE — prints the lines of $T/out that contain NEEDLE.
status_line_of() {
    grep -F -- "$1" "$T/out"
}

# --- read-only: no file, no wait ---
admission_root
touch "$T/stamp" || cannot_run "touching $T/stamp"
sleep "$STATUS_STAMP_GAP_S"
run_checks --status >/dev/null
check "--status creates no file" "$(find "$ROOT" -newer "$T/stamp" | wc -l | tr -d ' ')" 0

admission_root
# -F: flock runs sleep in its own process, so the kill below ends the sleep and
# its hold on the slot. Forked, the sleep outlived the row by up to 30 s, and
# the table when the table ended sooner.
flock -F "$SLOT" sleep "$STATUS_HELD_SLOT_SLEEP_S" </dev/null >/dev/null 2>&1 &
status_slot_holder=$!
wait_for "$TRIGGER_TIMEOUT_S" slot_is_held || cannot_run "the slot was never held for the --status row"
check "--status does not wait on a held slot" \
      "$(timeout "$FAST_CALL_LIMIT_S" "$CHECKS_COMMAND" --status >/dev/null 2>&1; echo $?)" 0
kill "$status_slot_holder"
wait "$status_slot_holder" 2>/dev/null

# --- the queue ---
admission_root
plant_status_ticket "$STATUS_EXCLUSIVE_ARRIVAL-200" 200 exclusive label-exclusive 'a run is live'
plant_status_ticket "$STATUS_HEAVY_ARRIVAL-300" 300 heavy label-heavy 'memory 1000 MiB available'
plant_status_ticket "$STATUS_STALLED_ARRIVAL-100" 100 heavy label-stalled 'a run is live'
touch -d "@$(ago_epoch "$STATUS_STALLED_TICKET_AGE_S")" "$QUEUE_DIR/$STATUS_STALLED_ARRIVAL-100" ||
    cannot_run "ageing the stalled ticket"
run_checks --status >/dev/null
status_queue_order=$(grep -o 'label-[a-z]*' "$T/out" | paste -sd, -)
check "--status lists the queue in admission order with each reason, and marks a stalled ticket" \
      "$status_queue_order:$(status_line_of label-heavy | grep -c 'waiting: memory 1000 MiB available'):$(status_line_of label-stalled | grep -c stalled):$(status_line_of label-heavy | grep -c stalled)" \
      "label-exclusive,label-heavy,label-stalled:1:1:0"

# --- live runs ---
admission_root
start_sleeper
status_live_start=$(pid_start_time "$$")
status_sleeper_start=$(pid_start_time "$SLEEPER_PID")
status_dead_outer=$(gone_pid)
plant_record "$$-$status_live_start" format=1 kind=heavy label=label-live need_mib=700 \
    outer_pid=$$ outer_start="$status_live_start" started_at="$(ago_epoch "$STATUS_LIVE_RUN_AGE_S")" \
    unit=run-live.scope scope_dir="$ROOT/cgroup/checks.slice/run-live.scope" \
    child_pid="$SLEEPER_PID" child_start="$status_sleeper_start"
plant_record "$status_dead_outer-$ANY_START_TIME" format=1 kind=heavy label=label-orphan need_mib=300 \
    outer_pid="$status_dead_outer" outer_start="$ANY_START_TIME" started_at="$(ago_epoch "$STATUS_LIVE_RUN_AGE_S")" \
    unit=run-orphan.scope scope_dir="$ROOT/cgroup/checks.slice/run-orphan.scope" \
    child_pid="$SLEEPER_PID" child_start="$status_sleeper_start"
run_checks --status >/dev/null
check "--status shows a live run's label, age and scope, and an orphan as its checks is gone" \
      "$(status_line_of label-live | grep -c "for 2m.*scope run-live.scope.*700"):$(status_line_of label-live | grep -c 'its checks is gone'):$(status_line_of label-orphan | grep -c 'its checks is gone')" \
      "1:0:1"
kill "$SLEEPER_PID"
wait "$SLEEPER_PID" 2>/dev/null

# --- the slice's limits ---
admission_root
run_checks --status >/dev/null
status_clean_mismatches=$(grep -c MISMATCH "$T/out")
status_clean_text="$(out_has "cpu.weight 20 (expected 20)"):$(out_has "memory.max $EXPECTED_SLICE_MEMORY_MAX_BYTES")"
printf '%s\n' "$(( EXPECTED_SLICE_MEMORY_MAX_BYTES / 2 ))" >"$ROOT/cgroup/checks.slice/memory.max"
run_checks --status >/dev/null
check "--status shows the slice's limits against the expected, and flags a mismatch" \
      "$status_clean_mismatches:$status_clean_text:$(grep -c MISMATCH "$T/out"):$(status_line_of MISMATCH | grep -c 'memory.max')" \
      "0:1:1:1:1"

# --- memory ---
admission_root
set_available_mib "$STATUS_MEMORY_MIB"
run_checks --status >/dev/null
check "--status shows MemAvailable against the floor" \
      "$(out_has "$STATUS_MEMORY_MIB"):$(out_has "$STATUS_FLOOR_MIB")" "1:1"

# --- windows ---
admission_root
register_lane example "hold $ROOT/gone-plan-dir/HOLD"
run_checks --status >/dev/null
check "--status names a registry entry whose directory is gone" \
      "$(out_has "example: $ROOT/gone-plan-dir")" 1

admission_root
run_checks --status >/dev/null
check "--status says no windows registered when the registry is empty" "$(out_has 'no windows registered')" 1

admission_root
register_lane example "hold $ROOT/lane/HOLD"
chmod 000 "$WINDOWS_DIR" || cannot_run "locking $WINDOWS_DIR"
run_checks --status >/dev/null
chmod 700 "$WINDOWS_DIR" || cannot_run "unlocking $WINDOWS_DIR"
check "--status says the registry cannot be read, never no windows registered" \
      "$(out_has 'registry cannot be read'):$(out_has 'no windows registered')" "1:0"

# --- an unreadable part of the runtime directory is never an empty section ---
admission_root
chmod 000 "$QUEUE_DIR" || cannot_run "locking $QUEUE_DIR"
rc=$(run_checks --status)
chmod 700 "$QUEUE_DIR" || cannot_run "unlocking $QUEUE_DIR"
check "--status says an unreadable queue directory cannot be read, never empty" \
      "$rc:$(out_has 'queue directory'):$(status_line_of 'queue directory' | grep -c 'cannot be read'):$(out_has empty)" "2:1:1:0"

admission_root
chmod 000 "$RUNS_DIR" || cannot_run "locking $RUNS_DIR"
rc=$(run_checks --status)
chmod 700 "$RUNS_DIR" || cannot_run "unlocking $RUNS_DIR"
check "--status says an unreadable runs directory cannot be read, never none" \
      "$rc:$(status_line_of 'runs directory' | grep -c 'cannot be read'):$(status_line_of 'none' | grep -c 'runs are not known')" "2:1:0"

admission_root
plant_status_ticket "$STATUS_HEAVY_ARRIVAL-300" 300 heavy label-unreadable ''
plant_status_ticket "$STATUS_EXCLUSIVE_ARRIVAL-200" 200 exclusive label-readable 'a run is live'
chmod 000 "$QUEUE_DIR/$STATUS_HEAVY_ARRIVAL-300" || cannot_run "locking the ticket"
run_checks --status >/dev/null
chmod 600 "$QUEUE_DIR/$STATUS_HEAVY_ARRIVAL-300" || cannot_run "unlocking the ticket"
check "--status names a ticket that exists but cannot be read, and still lists the others" \
      "$(status_line_of "ticket $STATUS_HEAVY_ARRIVAL-300" | grep -c 'cannot be read'):$(out_has label-readable):$(out_has empty)" "1:1:0"

# --- no runtime directory yet ---
newroot
rc=$(run_checks --status)
check "--status with no runtime dir yet: exit 0, says idle, makes none" \
      "$rc:$(out_has idle):$(test -e "$ROOT/runtime/checks"; echo $?)" "0:1:1"

# --- seams are ignored without the root ---
# without_root_status / with_root_status print the status of a call whose
# meminfo seam names STATUS_SEAM_MEMORY_MIB; the first has no CHECKS_TEST_ROOT,
# so every directory it could touch is a scratch one under $T.
newroot
set_available_mib "$STATUS_SEAM_MEMORY_MIB"
STATUS_SCRATCH="$T/status-scratch"
mkdir -p "$STATUS_SCRATCH/home" "$STATUS_SCRATCH/runtime" "$STATUS_SCRATCH/state" "$STATUS_SCRATCH/config" ||
    cannot_run "making the scratch directories under $T"
without_root_status() {
    env -u CHECKS_ADMITTED -u CHECKS_TEST_ROOT HOME="$STATUS_SCRATCH/home" \
        XDG_RUNTIME_DIR="$STATUS_SCRATCH/runtime" XDG_STATE_HOME="$STATUS_SCRATCH/state" \
        XDG_CONFIG_HOME="$STATUS_SCRATCH/config" CHECKS_TEST_MEMINFO="$ROOT/meminfo" \
        "$CHECKS_COMMAND" --status 2>&1
}
with_root_status() {
    env -u CHECKS_ADMITTED "$CHECKS_COMMAND" --status 2>&1
}
check "a CHECKS_TEST_ seam without CHECKS_TEST_ROOT is ignored, and honoured with it" \
      "$(without_root_status | grep -c "$STATUS_SEAM_MEMORY_MIB"):$(with_root_status | grep -c "$STATUS_SEAM_MEMORY_MIB")" "0:1"

# --- the row total ------------------------------------------------------------
# The total catches a row that VANISHED (an early exit, a deleted block, an
# unset variable under `set -u`): every row that still ran would pass in silence
# and the suite would print a green total. Set here, before its last section,
# which quotes it.
EXPECTED_ROWS=344

# ==============================================================================
section "the count this table is documented as running"

# The repository this table checks, holding the page that quotes its count.
# docs_claim FILE — prints 1 when FILE, relative to the repository, holds the
# fixed needle "`scripts/test-checks.sh` (EXPECTED_ROWS checks", else 0; its
# whitespace is squashed first (the sentence may wrap between the name and the
# count), which makes the file one line, so grep -c can only say whether the
# needle is there, never how often. `cannot read FILE` when FILE cannot be read. A fixed needle built
# from the number, never a count parsed out of prose: a pattern has to guess
# the sentence's shape, and fails by matching nothing, which reads as a pass.
docs_claim() {
    local documented_path="$REPOSITORY_DIR/$1"
    [[ -r $documented_path ]] || { printf 'cannot read %s' "$1"; return; }
    tr -s '[:space:]' ' ' <"$documented_path" |
        grep -c -F "\`scripts/test-checks.sh\` ($EXPECTED_ROWS checks"
}

check "docs/guide.md says $EXPECTED_ROWS checks" "$(docs_claim docs/guide.md)" 1
# The unreadable branch needs a row of its own, or nothing ever takes it, and an
# untaken branch is free to read "could not run" as a pass.
check "a documented file that cannot be read is not a pass" \
      "$(docs_claim no/such/file.md)" "cannot read no/such/file.md"

if (( PASS + FAIL != EXPECTED_ROWS )); then
    printf '\033[1;31m✗\033[0m row total: expected %d, ran %d — a check did not run\n' \
        "$EXPECTED_ROWS" "$((PASS + FAIL))"
    FAIL=$((FAIL + 1))
fi

printf '\n=== %d passed, %d failed ===\n' "$PASS" "$FAIL"
if [[ -e $T/harness-fault ]]; then
    printf '\033[1;31mCANNOT RUN\033[0m: the harness itself failed, so no row above means anything:\n' >&2
    while IFS= read -r harness_fault_line; do
        printf '  %s\n' "$harness_fault_line" >&2
    done <"$T/harness-fault"
    exit 2
fi
(( FAIL == 0 )) || exit 1
