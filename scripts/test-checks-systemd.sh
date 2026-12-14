#!/usr/bin/env bash
#
# scripts/test-checks-systemd.sh
# ==============================
#
# The REAL check of bin/checks: what the hermetic table (scripts/test-checks.sh)
# can only stub, against this machine's systemd user manager and its cgroup files.
# A heavy run lands in checks.slice and an exclusive one in app.slice; the slice's
# limits read back from the kernel; the command's words arrive unexpanded and it
# starts with the caller's signal dispositions; a stop ends a child that ignores
# SIGTERM; a process left behind is stopped and counted; a real OOM kill is
# journaled `oom-kill`; and a slice with no unit file is reported
# `limits-mismatch`. Spec:
# docs/design.md, "Testing".
#
# Run it DIRECTLY, in the CPUWeight=20 wrapper below, and NEVER through `checks`:
# inside a run of checks, this check would find checks.slice populated by the run
# it is part of, and its calls would wait on that run.
#
# Every call runs with CHECKS_TEST_ROOT set to a fresh scratch directory, so the
# runtime, state and windows directories are scratch; the systemd-run, systemctl,
# cgroup, self-cgroup and meminfo seams stay UNSET, so the scope, the slice and
# every cgroup file a call reads are the real ones. Every call runs with
# CHECKS_ADMITTED unset.
#
# It refuses to run, exit 2, rather than report rows it cannot mean:
#   * with no user manager (`systemctl --user show-environment` fails);
#   * when checks.slice is not linked into ~/.config/systemd/user;
#   * when the real checks.slice reads `populated 1`, or its cgroup.events cannot
#     be read: another run there would be read as this check's own;
#   * as root, under bash < 5.1, or started with SIGINT or SIGQUIT ignored (the
#     disposition row would compare two ignored masks);
#   * when a required tool is missing, or the probe slice has a unit file;
#   * when MemAvailable is under the floor of checks plus a row's need and a
#     headroom, or either cannot be read: every row would wait and then fail;
#   * when a call created the REAL runtime, state or config directory of checks:
#     the test root was not honoured, so no row means what it says.
# "Could not run" is exit 2, never a pass. The check asserts its own row total.
#
# What it leaves behind: nothing of its own. Every scope is stopped by checks
# itself; the probe slice is stopped by its row (and by the cleanup, should the
# check end early). checks.slice stays active, as a slice does once started, and
# its memory.events `oom_kill` count is one higher after the OOM row.
#
# Requires: bash >= 5.1, systemd (a user manager), awk, cut, python3, setsid, tail.
#
# Usage: systemd-run --user --scope --quiet -p CPUWeight=20 bash scripts/test-checks-systemd.sh

set -uo pipefail

REPOSITORY_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
CHECKS_COMMAND="$REPOSITORY_DIR/bin/checks"

PASS=0; FAIL=0
ok()    { printf '  \033[0;32m✓\033[0m %s\n' "$*"; PASS=$((PASS+1)); }
bad()   { printf '  \033[1;31m✗\033[0m %s\n' "$*"; FAIL=$((FAIL+1)); }
# check NAME ACTUAL EXPECTED — one row: passes when ACTUAL is EXPECTED, byte for byte.
check() { if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1 — expected '$3', got '$2'"; fi; }
# cannot_run REASON — the check could not run: says why on stderr, records it in
# $T/harness-fault once $T exists, and exits 2. Inside $(…) that exit ends only
# the substitution; the record carries the fault to the end, which then exits 2.
cannot_run() {
    printf '\033[1;31mCANNOT RUN\033[0m: %s\n' "$*" >&2
    if [[ -n ${T-} && -d $T ]]; then
        printf '%s\n' "$*" >>"$T/harness-fault"
    fi
    exit 2
}

# --- what the rows expect, written down rather than read from config.sh -------
# so that a changed setting fails a row instead of moving the expectation with it.
readonly HEAVY_SLICE_NAME=checks.slice
readonly PROBE_SLICE_NAME=zzchecksprobe.slice   # no dash: a dashed name nests in another slice
readonly SLICE_UNIT_LINK="$HOME/.config/systemd/user/$HEAVY_SLICE_NAME"
readonly USER_MANAGER_CGROUP_DIR="/sys/fs/cgroup/user.slice/user-$UID.slice/user@$UID.service"
readonly HEAVY_SLICE_CGROUP_DIR="$USER_MANAGER_CGROUP_DIR/$HEAVY_SLICE_NAME"
readonly HEAVY_SCOPE_CGROUP_NEEDLE="/$HEAVY_SLICE_NAME/checks-"
readonly EXCLUSIVE_SCOPE_CGROUP_NEEDLE="/app.slice/checks-"
# memory.high, memory.max, memory.swap.max (6G, 8G, 2G in bytes) and cpu.weight.
readonly EXPECTED_SLICE_LIMITS="6442450944 8589934592 2147483648 20"
readonly EXPECTED_JOURNAL_COLUMNS=(time event kind label checkout pid need_mib waited_s reason exit
                                   contained run_s peak_mib leftovers detail repository)
# 128 + SIGTERM and 128 + SIGKILL.
readonly SIGTERM_EXIT_STATUS=143
readonly SIGKILL_EXIT_STATUS=137

# --- how the rows run ---------------------------------------------------------
# Every call states a small need, so memory admits it on any day this machine can
# run anything: the need is not what this check is about.
readonly ROW_NEED_MIB=64
# A call that cannot be admitted gives up (75) within this, failing its row,
# instead of waiting the real hour; a command that hangs is stopped (124) at the
# run limit below. The poll is short, so a call admitted once a row's scope has
# gone is not kept a whole real poll.
readonly ROW_MAX_WAIT_S=120
readonly ROW_MAX_RUN_S=120
readonly ROW_POLL_S=1
# The stop row: SIGTERM is ignored, so the stop's SIGKILL ends the child, after
# the scope's TimeoutStopSec= (checks' SCOPE_STOP_TIMEOUT_S, 10 s); this bound
# leaves a margin for systemd to act.
readonly STOP_ENDS_CHILD_WITHIN_S=15
readonly COMMAND_START_WAIT_S=30
# The OOM row: the scope's test-seam limit, and an allocation above it.
readonly OOM_ROW_SCOPE_MEMORY_MAX=48M
readonly OOM_ROW_ALLOCATION_MIB=64
# The row about a file left in memory: above the 64 MiB checks speaks from. Linux
# always holds /dev/shm in memory; /tmp only on some systems.
readonly MEMORY_DIR=/dev/shm
readonly LEFT_ROW_MIB=70
readonly WAIT_FOR_POLL_S=0.1
readonly MICROSECONDS_PER_SECOND=1000000
readonly CLEANUP_STOP_WAIT_S=20

# --- refusals: the conditions under which no row could mean anything ----------
readonly MINIMUM_BASH_MAJOR=5 MINIMUM_BASH_MINOR=1
readonly SIGINT_NUMBER=2 SIGQUIT_NUMBER=3
# /proc/PID/status' SigIgn is a hex mask in which signal N is bit N-1.
readonly SIGINT_AND_SIGQUIT_BITS=$(( (1 << (SIGINT_NUMBER - 1)) | (1 << (SIGQUIT_NUMBER - 1)) ))

(( EUID != 0 )) || cannot_run "run as root: checks runs in the user manager of the user who calls it"
if (( BASH_VERSINFO[0] < MINIMUM_BASH_MAJOR ||
      (BASH_VERSINFO[0] == MINIMUM_BASH_MAJOR && BASH_VERSINFO[1] < MINIMUM_BASH_MINOR) )); then
    cannot_run "bash $BASH_VERSION is older than $MINIMUM_BASH_MAJOR.$MINIMUM_BASH_MINOR"
fi
for tool in awk cut python3 setsid systemctl systemd-run tail; do
    command -v "$tool" >/dev/null || cannot_run "$tool is required"
done
# Read by a CHILD, from its own status: bash ignores SIGQUIT in every shell and
# restores the disposition it was started with only in its children.
ignored_signal_mask=$(awk '/^SigIgn:/ { print $2 }' /proc/self/status) ||
    cannot_run "could not read the inherited signal dispositions from /proc/self/status"
[[ $ignored_signal_mask =~ ^[0-9a-fA-F]+$ ]] ||
    cannot_run "this shell's SigIgn mask is unreadable: '$ignored_signal_mask'"
if (( 16#$ignored_signal_mask & SIGINT_AND_SIGQUIT_BITS )); then
    cannot_run "started with SIGINT or SIGQUIT ignored: the disposition row would compare two ignored masks" \
               "(run it in the foreground)"
fi
systemctl --user show-environment >/dev/null ||
    cannot_run "no systemd user manager answers (systemctl --user show-environment failed)"
[[ -e $SLICE_UNIT_LINK || -L $SLICE_UNIT_LINK ]] ||
    cannot_run "$HEAVY_SLICE_NAME is not linked: no $SLICE_UNIT_LINK (install.sh links it)"

# populated_line FILE — prints FILE's `populated N` line (a cgroup.events file);
# `unreadable` when FILE cannot be read or has no such line.
populated_line() {
    local events_line
    if [[ -r $1 ]]; then
        while IFS= read -r events_line; do
            [[ $events_line == 'populated '* ]] && { printf '%s' "$events_line"; return; }
        done <"$1"
    fi
    printf unreadable
}
if [[ -e $HEAVY_SLICE_CGROUP_DIR ]]; then
    case $(populated_line "$HEAVY_SLICE_CGROUP_DIR/cgroup.events") in
        'populated 0') ;;
        'populated 1')
            cannot_run "the real $HEAVY_SLICE_NAME reads populated 1:" \
                       "a run is in it, and would be read as this check's own" ;;
        *)
            cannot_run "cannot read $HEAVY_SLICE_CGROUP_DIR/cgroup.events," \
                       "so whether a run is in $HEAVY_SLICE_NAME is not known" ;;
    esac
fi
probe_slice_fragment=$(systemctl --user show -p FragmentPath --value "$PROBE_SLICE_NAME") ||
    cannot_run "could not ask the user manager about $PROBE_SLICE_NAME"
[[ -z $probe_slice_fragment ]] ||
    cannot_run "$PROBE_SLICE_NAME has a unit file ($probe_slice_fragment): its row needs a slice with none"

# checks admits a call only while MemAvailable is at least its floor plus the
# call's need. Below that, every row would wait ROW_MAX_WAIT_S and then fail:
# about 22 minutes of red for what is really "could not run". Unlike the rows'
# expectations, the floor is READ from the config.sh of the checks under test,
# in a clean bash: this refusal predicts the admission rule, so it must follow
# it. The headroom allows for MemAvailable moving during the check's minutes.
readonly CHECKS_CONFIG_PATH="$REPOSITORY_DIR/lib/config.sh"
readonly MEMORY_HEADROOM_MIB=512
readonly MEMINFO_KIB_PER_MIB=1024
checks_memory_floor_mib=$(bash --norc --noprofile -c 'source "$1" && printf "%s" "$MIN_AVAILABLE_MIB"' \
                              read-checks-floor "$CHECKS_CONFIG_PATH") ||
    cannot_run "could not read MIN_AVAILABLE_MIB from $CHECKS_CONFIG_PATH"
[[ $checks_memory_floor_mib =~ ^[0-9]+$ ]] ||
    cannot_run "MIN_AVAILABLE_MIB in $CHECKS_CONFIG_PATH is not a number of MiB: '$checks_memory_floor_mib'"
memory_available_kib=$(awk '$1 == "MemAvailable:" && $3 == "kB" { print $2 }' /proc/meminfo)
[[ $memory_available_kib =~ ^[0-9]+$ ]] ||
    cannot_run "MemAvailable cannot be read from /proc/meminfo"
memory_available_mib=$(( memory_available_kib / MEMINFO_KIB_PER_MIB ))
memory_needed_mib=$(( checks_memory_floor_mib + ROW_NEED_MIB + MEMORY_HEADROOM_MIB ))
if (( memory_available_mib < memory_needed_mib )); then
    cannot_run "MemAvailable is $memory_available_mib MiB, under the $memory_needed_mib MiB the rows need" \
               "(the $checks_memory_floor_mib MiB floor of checks, each row's need of $ROW_NEED_MIB MiB" \
               "and $MEMORY_HEADROOM_MIB MiB of headroom): every row would wait ${ROW_MAX_WAIT_S}s and fail"
fi

# --- the check's own environment ----------------------------------------------
# Nothing the caller exported may steer a row, and no inherited admission may
# make a call look nested.
while IFS= read -r seam_name; do
    unset "$seam_name"
done < <(compgen -v CHECKS_TEST_)
unset CHECKS_ADMITTED

# The REAL directories of checks, which no call here may create: under a test
# root every one of them lives under the root instead.
real_checks_dirs=()
[[ ${XDG_RUNTIME_DIR-} == /* ]] && real_checks_dirs+=("$XDG_RUNTIME_DIR/checks")
real_state_home="$HOME/.local/state"
[[ ${XDG_STATE_HOME-} == /* ]] && real_state_home=$XDG_STATE_HOME
real_config_home="$HOME/.config"
[[ ${XDG_CONFIG_HOME-} == /* ]] && real_config_home=$XDG_CONFIG_HOME
real_checks_dirs+=("$real_state_home/checks" "$real_config_home/checks")
real_dirs_present_at_start=()
for real_dir in "${real_checks_dirs[@]}"; do
    [[ -e $real_dir ]] && real_dirs_present_at_start+=("$real_dir")
done

T="$(mktemp -d)" || cannot_run "mktemp"
[[ $T == /* ]] || cannot_run "mktemp gave a relative path, $T: the test root must be absolute"
checks_pid=''
probe_slice_used=0
memory_left_dir=''

# kill_recorded_pid FILE — kills with SIGKILL the pid FILE names, when it is
# still alive: a process a row started and its run did not end.
kill_recorded_pid() {
    local recorded_pid
    [[ -r $1 ]] || return 0
    recorded_pid=$(<"$1")
    [[ $recorded_pid =~ ^[0-9]+$ ]] || return 0
    if kill -0 "$recorded_pid" 2>/dev/null; then
        kill -KILL "$recorded_pid" ||
            printf 'test-checks-systemd: could not kill pid %s, left by a row\n' "$recorded_pid" >&2
    fi
}

# cleanup_check — ends what a row started and left running: a checks still in
# the background gets SIGTERM, which stops its scope, and is waited for; a
# child or leftover a row recorded is killed; the probe slice is stopped; the
# temp dir goes, and the folder a row left in memory.
cleanup_check() {
    local waited_polls=0 cleanup_polls
    cleanup_polls=$(( CLEANUP_STOP_WAIT_S * 10 ))
    if [[ -n $checks_pid ]] && kill -0 "$checks_pid" 2>/dev/null; then
        kill -TERM "$checks_pid"
        while kill -0 "$checks_pid" 2>/dev/null && (( waited_polls < cleanup_polls )); do
            sleep "$WAIT_FOR_POLL_S"
            waited_polls=$(( waited_polls + 1 ))
        done
    fi
    kill_recorded_pid "$T/child"
    kill_recorded_pid "$T/left"
    if (( probe_slice_used )); then
        systemctl --user stop "$PROBE_SLICE_NAME" ||
            printf 'test-checks-systemd: could not stop %s; run: systemctl --user stop %s\n' \
                "$PROBE_SLICE_NAME" "$PROBE_SLICE_NAME" >&2
    fi
    [[ -z $memory_left_dir ]] || rm -rf -- "$memory_left_dir"
    rm -rf "$T"
}
trap cleanup_check EXIT

# --- the harness ----------------------------------------------------------------
# newroot — a fresh CHECKS_TEST_ROOT under $T, exported as ROOT and
# CHECKS_TEST_ROOT: runtime/ (0700, as /run/user/UID is), state/ and windows.d/
# (empty: no window registered). It unsets every seam an earlier row set, then
# exports the timing seams the rows share.
newroot() {
    local seam_name
    while IFS= read -r seam_name; do
        unset "$seam_name"
    done < <(compgen -v CHECKS_TEST_)
    ROOT="$(mktemp -d "$T/root.XXXXXX")" || cannot_run "mktemp for a test root"
    mkdir -m 0700 "$ROOT/runtime" || cannot_run "making $ROOT/runtime"
    mkdir "$ROOT/state" "$ROOT/windows.d" || cannot_run "making the directories of $ROOT"
    export CHECKS_TEST_ROOT="$ROOT"
    export CHECKS_TEST_MAX_WAIT_S="$ROW_MAX_WAIT_S"
    export CHECKS_TEST_MAX_RUN_S="$ROW_MAX_RUN_S"
    export CHECKS_TEST_POLL_S="$ROW_POLL_S"
    rm -f "$T/out"
}

# run_checks ARGS... — runs `checks --needs-mib ROW_NEED_MIB ARGS...` under the
# current root with CHECKS_ADMITTED unset, its stdout and stderr to $T/out;
# prints its exit status.
run_checks() {
    env -u CHECKS_ADMITTED "$CHECKS_COMMAND" --needs-mib "$ROW_NEED_MIB" "$@" >"$T/out" 2>&1
    printf '%s' "$?"
}

# run_checks_stdout ARGS... — as run_checks, but the command's stdout is this
# function's own (a row captures it), its stderr goes to $T/out, and its status
# is the call's.
run_checks_stdout() {
    env -u CHECKS_ADMITTED "$CHECKS_COMMAND" --needs-mib "$ROW_NEED_MIB" "$@" 2>"$T/out"
}

# journal_column_number NAME — prints the 1-based number of the journal column
# NAME, or 0 when there is none.
journal_column_number() {
    local column_name=$1 column_number=0 i
    for i in "${!EXPECTED_JOURNAL_COLUMNS[@]}"; do
        [[ ${EXPECTED_JOURNAL_COLUMNS[i]} == "$column_name" ]] && column_number=$(( i + 1 ))
    done
    printf '%d' "$column_number"
}

# journal_field NAME — prints column NAME of the journal's last line under the
# current root; `no-journal` when there is none. An unknown NAME is a harness
# fault: exit 2.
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

# journal_has WORD | KEY=VALUE — prints 1 when any line of the current root's
# journal has the event WORD, or VALUE in its column KEY; else 0, and
# `no-journal` when there is none. An unknown KEY is a harness fault.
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
    awk -F'\t' -v column="$column_number" -v value="$wanted_value" \
        '$column == value { found = 1 } END { print (found ? 1 : 0) }' "$journal_file"
}

# count_alive FILE — prints how many of the pids FILE lists, one per line, are
# alive (a zombie is not); `unreadable` when FILE cannot be read and
# `not-a-pid` for a line that is not one, so a row whose command never wrote
# its pid cannot read as "none left".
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

# cgroup_placement CGROUP_TEXT NEEDLE — prints `placed` when CGROUP_TEXT (what
# a command read from /proc/self/cgroup) holds NEEDLE, else `elsewhere:` and
# the text, so a failed row shows where the run was.
cgroup_placement() {
    if [[ $1 == *"$2"* ]]; then
        printf placed
    else
        printf 'elsewhere: %s' "$1"
    fi
}

# none_alive FILE — succeeds when count_alive reads 0 for FILE.
none_alive() {
    [[ $(count_alive "$1") == 0 ]]
}

# wait_for TIMEOUT_S COMMAND... — polls COMMAND, its output discarded, every
# WAIT_FOR_POLL_S until it succeeds (returns 0); returns 1 once TIMEOUT_S
# (whole seconds) passes.
wait_for() {
    local deadline_us=$(( ${EPOCHREALTIME/[.,]/} + $1 * MICROSECONDS_PER_SECOND ))
    shift
    until "$@" >/dev/null 2>&1; do
        (( ${EPOCHREALTIME/[.,]/} >= deadline_us )) && return 1
        sleep "$WAIT_FOR_POLL_S"
    done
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

# leave-daemon PID_FILE — leaves a `sleep` running in a session of its own, as a
# daemon a suite starts leaves the suite's process group: starts `setsid sleep`,
# waits until that process IS sleep (so setsid() has run), writes its pid to
# PID_FILE and `left-group` (or `same-group`) to PID_FILE.group, and exits 0.
LEAVE_DAEMON=$(write_harness_command leave-daemon <<'COMMAND'
#!/usr/bin/env bash
readonly LEFTOVER_SLEEP_S=300
readonly EXEC_WAIT_POLLS=50 EXEC_WAIT_POLL_S=0.1
# process_group PID — prints PID's process group, from /proc/PID/stat.
process_group() {
    local stat_text stat_fields
    stat_text=$(<"/proc/$1/stat") || return 1
    read -ra stat_fields <<<"${stat_text##*) }"
    printf '%s' "${stat_fields[2]}"
}
setsid sleep "$LEFTOVER_SLEEP_S" &
leftover_pid=$!
for (( poll = 0; poll < EXEC_WAIT_POLLS; poll++ )); do
    [[ $(<"/proc/$leftover_pid/comm") == sleep ]] && break
    sleep "$EXEC_WAIT_POLL_S"
done
printf '%s\n' "$leftover_pid" >"$1"
if [[ $(process_group "$leftover_pid") != "$(process_group $$)" ]]; then
    printf 'left-group\n' >"$1.group"
else
    printf 'same-group\n' >"$1.group"
fi
COMMAND
)

# --- placement and limits -------------------------------------------------------
printf '\nplacement and limits, against the real user manager\n'

check "the slice is loaded from its file" \
      "$(systemctl --user show -p FragmentPath --value "$HEAVY_SLICE_NAME")" "$SLICE_UNIT_LINK"

newroot
cgroup_text=$(run_checks_stdout -- cat /proc/self/cgroup)
rc=$?
check "a heavy run lands in checks.slice" \
      "$rc:$(cgroup_placement "$cgroup_text" "$HEAVY_SCOPE_CGROUP_NEEDLE")" "0:placed"
# The same run's journal: the inner stage compared the real slice's files with
# checks' constants and found them equal.
check "a heavy run in checks.slice proves its placement and limits (contained=yes)" \
      "$(journal_field contained)" "yes"

newroot
cgroup_text=$(run_checks_stdout --exclusive -- cat /proc/self/cgroup)
rc=$?
check "an exclusive run lands in app.slice" \
      "$rc:$(cgroup_placement "$cgroup_text" "$EXCLUSIVE_SCOPE_CGROUP_NEEDLE"):$(journal_field contained)" \
      "0:placed:scope"

newroot
# Read inside a run, while the slice certainly has its cgroup.
limits_text=$(run_checks_stdout -- cat "$HEAVY_SLICE_CGROUP_DIR/memory.high" "$HEAVY_SLICE_CGROUP_DIR/memory.max" \
                                      "$HEAVY_SLICE_CGROUP_DIR/memory.swap.max" "$HEAVY_SLICE_CGROUP_DIR/cpu.weight")
rc=$?
check "the four limits read back from the cgroup files" "$rc:${limits_text//$'\n'/ }" "0:$EXPECTED_SLICE_LIMITS"

# Two runs at once: the second is admitted while the first is live, since the
# kernel's memory.peak of the first's scope can be read and both fit the budget.
newroot
rm -f "$T/first_cgroup"
# shellcheck disable=SC2016  # $1 is the inner shell's, by design
env -u CHECKS_ADMITTED "$CHECKS_COMMAND" --needs-mib "$ROW_NEED_MIB" --label first-of-two -- \
    bash -c 'cat /proc/self/cgroup >"$1"; exec sleep 60' _ "$T/first_cgroup" </dev/null >"$T/first_out" 2>&1 &
checks_pid=$!
wait_for "$COMMAND_START_WAIT_S" test -s "$T/first_cgroup" ||
    cannot_run "the first of two runs never started (see $T/first_out)"
second_cgroup_text=$(run_checks_stdout -- cat /proc/self/cgroup)
rc=$?
first_alive_at_second_end=no
kill -0 "$checks_pid" 2>/dev/null && first_alive_at_second_end=yes
second_contained=$(journal_field contained)
second_detail=$(journal_field detail)
kill -TERM "$checks_pid"
wait "$checks_pid"
checks_pid=''
first_cgroup_text=$(<"$T/first_cgroup")
scopes_are_two=no
[[ ${first_cgroup_text##*/} != "${second_cgroup_text##*/}" ]] && scopes_are_two=yes
check "two heavy runs are live in checks.slice at once, each in a scope of its own, the second proved contained" \
      "$rc:$(cgroup_placement "$first_cgroup_text" "$HEAVY_SCOPE_CGROUP_NEEDLE"):$(cgroup_placement "$second_cgroup_text" "$HEAVY_SCOPE_CGROUP_NEEDLE"):$scopes_are_two:$first_alive_at_second_end:$second_contained:$second_detail" \
      "0:placed:placed:yes:yes:yes:beside=1"

# --- the command, through the real scope ------------------------------------------
printf '\nthe command, through the real scope\n'

newroot
# systemd-run expands `$` in a command's words unless told not to: here the
# real one would drop `$x` and turn `$$` into `$`.
# shellcheck disable=SC2016  # the words must arrive unexpanded
check "arguments arrive byte for byte through the real scope, no \$ expanded" \
      "$(run_checks_stdout -- printf '%s|' 'a b' '*' '$x' '$$' '${HOME}'):$(journal_has contained=no)" \
      'a b|*|$x|$$|${HOME}|:0'

newroot
# shellcheck disable=SC2016  # an awk program, not a shell expression
check "the command starts with the signal dispositions checks was given" \
      "$(run_checks_stdout -- awk '/^SigIgn/{print $2}' /proc/self/status):$(journal_has contained=no)" \
      "$(awk '/^SigIgn/{print $2}' /proc/self/status):0"

# --- stopping, leftovers, OOM kills -----------------------------------------------
printf '\nstopping, leftovers and OOM kills\n'

newroot
rm -f "$T/child"
# shellcheck disable=SC2016  # $$ and $1 are the inner shell's, by design
env -u CHECKS_ADMITTED "$CHECKS_COMMAND" --needs-mib "$ROW_NEED_MIB" -- \
    bash -c 'echo $$ >"$1"; trap "" TERM; sleep 60' _ "$T/child" </dev/null >"$T/out" 2>&1 &
checks_pid=$!
wait_for "$COMMAND_START_WAIT_S" test -s "$T/child" || cannot_run "the stop row's command never started (see $T/out)"
alive_before_stop=$(count_alive "$T/child")
kill -TERM "$checks_pid"
if wait_for "$STOP_ENDS_CHILD_WITHIN_S" none_alive "$T/child"; then
    child_after_stop="gone"
else
    child_after_stop="alive after ${STOP_ENDS_CHILD_WITHIN_S}s"
fi
wait "$checks_pid"
rc=$?
checks_pid=''
check "a stop ends a child that ignores SIGTERM within the stop timeout" \
      "$alive_before_stop:$child_after_stop:$rc" "1:gone:$SIGTERM_EXIT_STATUS"

newroot
rm -f "$T/left" "$T/left.group"
rc=$(run_checks -- "$LEAVE_DAEMON" "$T/left")
# Read once checks has returned, as the spec states it.
leftovers_alive=$(count_alive "$T/left")
slice_populated=$(populated_line "$HEAVY_SLICE_CGROUP_DIR/cgroup.events")
left_group=unwritten
[[ -r $T/left.group ]] && left_group=$(<"$T/left.group")
check "a process left behind is stopped and counted, and the slice reads populated 0" \
      "$rc:$left_group:$leftovers_alive:$(journal_field leftovers):$slice_populated" \
      "0:left-group:0:1:populated 0"

# The kernel charges the file to the slice once the run's scope is gone. Its
# counters are updated in batches, so the size is compared to within one MiB.
newroot
memory_left_dir=$(mktemp -d "$MEMORY_DIR/test-checks-left.XXXXXX") || cannot_run "mktemp in $MEMORY_DIR"
# shellcheck disable=SC2016  # $1 and $2 are the inner shell's, by design
rc=$(run_checks -- bash -c 'head -c "$1" /dev/zero >"$2/file"' _ "${LEFT_ROW_MIB}M" "$memory_left_dir")
left_detail=$(journal_field detail)
left_detail_mib=${left_detail#left_mib=}
left_detail_mib=${left_detail_mib%% *}
left_size_is_right=no
[[ $left_detail_mib =~ ^[0-9]+$ ]] &&
    (( left_detail_mib >= LEFT_ROW_MIB - 1 && left_detail_mib <= LEFT_ROW_MIB + 1 )) && left_size_is_right=yes
check "a file left in $MEMORY_DIR is measured in the slice, and its folder named ($left_detail)" \
      "$rc:$left_size_is_right:${left_detail#* }" "0:yes:left_path=$memory_left_dir"
rm -rf -- "$memory_left_dir"

newroot
export CHECKS_TEST_SCOPE_MEMORY_MAX="$OOM_ROW_SCOPE_MEMORY_MAX"
rc=$(run_checks -- python3 -c "b = bytearray($OOM_ROW_ALLOCATION_MIB << 20)")
check "a real OOM kill is journaled oom-kill" "$rc:$(journal_has oom-kill)" "$SIGKILL_EXIT_STATUS:1"

newroot
export CHECKS_TEST_SLICE_NAME="$PROBE_SLICE_NAME"
probe_slice_used=1
rc=$(run_checks -- true)
check "a slice name with no unit file is reported limits-mismatch" \
      "$rc:$(journal_field contained)" "0:limits-mismatch"
if systemctl --user stop "$PROBE_SLICE_NAME"; then
    probe_slice_used=0
else
    printf 'test-checks-systemd: could not stop %s; the cleanup tries again\n' "$PROBE_SLICE_NAME" >&2
fi

# --- the real directories ---------------------------------------------------------
# A call that made one of them ran outside its test root: no row above means
# what it says.
for real_dir in "${real_checks_dirs[@]}"; do
    [[ -e $real_dir ]] || continue
    [[ " ${real_dirs_present_at_start[*]} " == *" $real_dir "* ]] && continue
    printf 'a call created the real directory %s: remove it, it is not this check'"'"'s\n' "$real_dir" \
        >>"$T/harness-fault"
done

# --- the row total ------------------------------------------------------------
# The total catches a row that VANISHED (an early exit, a deleted block, an
# unset variable under `set -u`): every row that still ran would pass in silence.
EXPECTED_ROWS=13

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
