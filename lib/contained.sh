# shellcheck shell=bash
#
# lib/contained.sh — the outer stage of a run (docs/design.md, "Running,
# stopping, and bounding a run"). It asks the user manager for a transient
# scope in the run's slice and re-enters checks inside it as the in-scope stage
# (in-scope.sh), which proves the placement and runs the command.
#
#   * It never reruns a command. Only when the inner stage never wrote
#     `started` did the command not run (no scope was made, or the inner stage
#     refused); then it runs it once, in place (run_in_place).
#   * It reads OOM kills from the slice, outside the scope: OOMPolicy=kill
#     takes the inner stage with the command.
#   * It bounds the run at MAX_RUN_MS, and stops the scope on an interrupt.
#   * It stops a heavy run that has starved of memory for MAX_STARVED_MS
#     (starvation.sh).
#   * It stops what a run leaves in its scope before the slot is released,
#     and says so.
#   * It notes what the slice holds before a heavy run, so that the run's end
#     can say what it left in memory (left-in-memory.sh).
#   * It journals the run's one end event, last.
#
# Reads from config.sh: SYSTEMD_RUN_BIN, SYSTEMCTL_BIN, CHECKS_SELF, MAX_RUN_MS,
# MAX_STARVED_MS, POLL_MS, RUN_LIMIT_BACKSTOP_S, SCOPE_STOP_TIMEOUT_S,
# TEST_SCOPE_MEMORY_MAX, SLICE_NAME, EXCLUSIVE_SLICE_NAME and SLICE_MEMORY_MAX;
# from the entry, RUN_LABEL and SLOT_FD. Uses records.sh for the record's unit,
# scope directory and slice, and shares run.sh's RUN_* state, its end event and
# its interrupt helpers.

# systemctl's status for a unit that is not loaded: here, a scope that emptied
# and was collected, or one not made yet.
readonly SYSTEMCTL_NOT_LOADED_STATUS=5
# 128 + SIGKILL: an OOM kill, systemd-oomd's kill, or any other SIGKILL.
readonly SIGKILL_STATUS=137
readonly CGROUP_PROCS_FILE=cgroup.procs
readonly MEMORY_EVENTS_FILE=memory.events

# slice_oom_kills SLICE_DIR — prints the oom_kill count of SLICE_DIR's
# memory.events; 0 when SLICE_DIR does not exist (a slice not made yet has
# killed nothing). Returns 1, printing nothing, when that file cannot be read
# or holds no oom_kill count.
slice_oom_kills() {
    local events_path="$1/$MEMORY_EVENTS_FILE" event_key event_value
    if [[ ! -e $1 ]]; then
        printf 0
        return 0
    fi
    [[ -r $events_path ]] || return 1
    while read -r event_key event_value; do
        if [[ $event_key == oom_kill && $event_value =~ ^[0-9]+$ ]]; then
            printf '%s' "$event_value"
            return 0
        fi
    done <"$events_path"
    return 1
}

# scope_process_count SCOPE_DIR — prints how many processes SCOPE_DIR's
# cgroup.procs lists: what the run left behind once its child returned. 0 when
# the scope has no directory (never made, or collected once empty). Returns 1,
# saying why, when cgroup.procs cannot be read.
scope_process_count() {
    local procs_path="$1/$CGROUP_PROCS_FILE" process_line process_count=0
    if [[ ! -e $1 ]]; then
        printf 0
        return 0
    fi
    if [[ ! -r $procs_path ]]; then
        printf 'checks: could not count what the run left in its scope: %s cannot be read\n' "$procs_path" >&2
        return 1
    fi
    while IFS= read -r process_line; do
        [[ -n $process_line ]] && process_count=$(( process_count + 1 ))
    done <"$procs_path"
    printf '%s' "$process_count"
}

# stop_scope UNIT — stops the scope UNIT with `systemctl --user stop`, which
# sends SIGTERM to all of it, SIGKILL after its TimeoutStopSec=, and returns
# once it is stopped; adds the time to RUN_MS. Exit 5, not loaded, is accepted,
# and its message is kept out of the command's output: the scope emptied and
# was collected meanwhile, or is not made yet. SCOPE_WAS_NOT_LOADED is 1 then.
# Returns 1, printing systemctl's error, when the scope could not be stopped.
stop_scope() {
    local unit_name=$1 stop_error stop_status poll_start_us
    SCOPE_WAS_NOT_LOADED=0
    poll_start_us=${EPOCHREALTIME/[.,]/}
    stop_error=$("$SYSTEMCTL_BIN" --user stop "$unit_name" 2>&1 >/dev/null {SLOT_FD}>&-)
    stop_status=$?
    measure_poll_ms "$poll_start_us"
    RUN_MS=$(( RUN_MS + POLL_ELAPSED_MS ))
    case $stop_status in
        0) return 0 ;;
        "$SYSTEMCTL_NOT_LOADED_STATUS") SCOPE_WAS_NOT_LOADED=1; return 0 ;;
    esac
    printf 'checks: %s — could not stop its scope %s (systemctl exit %s): %s; its run record stays, so later calls wait while the scope is populated\n' \
        "$RUN_LABEL" "$unit_name" "$stop_status" "$stop_error" >&2
    return 1
}

# reap_scope_child — waits, poll by poll and adding to RUN_MS, for the run's
# child (systemd-run, or the inner stage it became) to end once its scope is
# stopped; after SCOPE_STOP_TIMEOUT_MS it sends SIGKILL. Returns once the
# child is reaped, with RUN_CHILD_STATUS set.
reap_scope_child() {
    local waited_ms=0 poll_start_us
    while (( ! RUN_CHILD_REAPED && waited_ms < SCOPE_STOP_TIMEOUT_MS )); do
        poll_start_us=${EPOCHREALTIME/[.,]/}
        wait_on_child_and_timer "$GROUP_STOP_POLL_MS"
        measure_poll_ms "$poll_start_us"
        waited_ms=$(( waited_ms + POLL_ELAPSED_MS ))
        RUN_MS=$(( RUN_MS + POLL_ELAPSED_MS ))
    done
    if (( ! RUN_CHILD_REAPED )); then
        # Not yet reaped, so it exists: a failure here is a fault, and says so.
        kill -s KILL "$RUN_CHILD_PID"
        wait "$RUN_CHILD_PID"
        RUN_CHILD_STATUS=$?
        RUN_CHILD_REAPED=1
    fi
}

# read_inner_outcome — reads the inner stage's file, RUN_INNER_PATH, when it is
# a readable regular file. Sets INNER_STARTED (1 when it holds started=1),
# INNER_EXIT and INNER_PEAK_MIB (empty when absent), RUN_CONTAINED and
# RUN_DETAIL.
read_inner_outcome() {
    local inner_line inner_key inner_value
    INNER_STARTED=0 INNER_EXIT='' INNER_PEAK_MIB='' RUN_CONTAINED='' RUN_DETAIL=''
    [[ -f $RUN_INNER_PATH && -r $RUN_INNER_PATH ]] || return 0
    while IFS= read -r inner_line; do
        inner_key=${inner_line%%=*}
        inner_value=${inner_line#*=}
        case $inner_key in
            started) [[ $inner_value == "$INNER_STARTED_MARK" ]] && INNER_STARTED=1 ;;
            exit) INNER_EXIT=$inner_value ;;
            peak_mib) INNER_PEAK_MIB=$inner_value ;;
            contained) RUN_CONTAINED=$inner_value ;;
            detail) RUN_DETAIL=$inner_value ;;
        esac
    done <"$RUN_INNER_PATH"
}

# stop_contained_run SIGNAL — stops a run in a scope: at the run limit, when it
# has starved, or on an interrupt (its RUN_STOP_FUNCTION). Stops the scope
# (stop_scope). When the scope was not loaded and the child still runs
# (systemd-run still making the scope), sends the child SIGNAL. Reaps the child
# (reap_scope_child), and stops the scope once more if it still reads
# populated, as a run that reached it meanwhile would. Sets RUN_CONTAINED and
# RUN_DETAIL from the inner stage's file; the peak is unknown. Returns 1 when
# the scope could not be stopped.
stop_contained_run() {
    local signal_name=$1 populated_state
    stop_scope "$RUN_UNIT" || return 1
    if (( SCOPE_WAS_NOT_LOADED && ! RUN_CHILD_REAPED )); then
        kill -s "$signal_name" "$RUN_CHILD_PID"
    fi
    reap_scope_child
    scope_populated_state "$RUN_SCOPE_DIR"
    populated_state=$?
    if (( populated_state != 1 )); then
        stop_scope "$RUN_UNIT" || return 1
    fi
    read_inner_outcome
    RUN_PEAK_MIB=''
}

# start_scope_stage RECORD SLICE UNIT ARGV... — starts systemd-run as the run's
# child: a transient scope UNIT in SLICE, with the run limit's backstop, the
# stop timeout and OOMPolicy=kill (and the test seam's memory limit, when
# set), re-entering checks in it as `checks --in-scope RECORD -- ARGV...`, with
# no `$` in ARGV expanded on the way, described as `checks: RUN_LABEL` (control
# characters made spaces) so the user journal names the label, not the command
# line. Its stdin is checks' own, or /dev/null
# when checks was started with stdin closed (open_command_stdin), the slot's
# descriptor is closed, and SIGINT and SIGQUIT are restored (bash ignores them
# in a background child). Interrupts are held from the fork until RUN_CHILD_PID
# is set. Sets RUN_CHILD_PID.
start_scope_stage() {
    local record_path=$1 run_slice=$2 unit_name=$3 stdin_fd
    shift 3
    local run_limit_backstop_ms=$(( MAX_RUN_MS + RUN_LIMIT_BACKSTOP_S * MILLISECONDS_PER_SECOND ))
    local scope_description="checks: ${RUN_LABEL//[[:cntrl:]]/ }"
    local -a test_scope_properties=()
    if [[ -n $TEST_SCOPE_MEMORY_MAX ]]; then
        test_scope_properties=(-p "MemoryMax=$TEST_SCOPE_MEMORY_MAX" -p MemorySwapMax=0)
    fi
    open_command_stdin stdin_fd
    hold_interrupts
    # --expand-environment=no: by default systemd-run expands `$NAME`, `${NAME}`
    # and `$$` in the command's words itself, as ExecStart= does, scope or not
    # (measured 2026-12-01, systemd 259: a word `$x` vanished and `$$` became
    # `$`), so an argument would not reach the command byte for byte.
    # --description: without it systemd describes the scope by its whole
    # command line, and journals `Started <unit> - [systemd-run] <command
    # line>`, which can carry a secret; the label never does.
    ( trap - INT QUIT; exec "$SYSTEMD_RUN_BIN" --user --scope --quiet --collect --expand-environment=no \
          --description="$scope_description" \
          --slice="$run_slice" --unit="${unit_name%"$SCOPE_UNIT_SUFFIX"}" \
          -p RuntimeMaxSec="${run_limit_backstop_ms}ms" -p TimeoutStopSec="$SCOPE_STOP_TIMEOUT_S" -p OOMPolicy=kill \
          "${test_scope_properties[@]}" \
          -- "$CHECKS_SELF" --in-scope "$record_path" -- "$@" ) <&"$stdin_fd" {stdin_fd}<&- {SLOT_FD}>&- &
    RUN_CHILD_PID=$!
    exec {stdin_fd}<&-
    release_interrupts
}

# contained_run_limit_reached RECORD — the run limit: says so, stops the run
# (stop_contained_run), journals `run-limit` and removes RECORD, unless the
# scope could not be stopped.
contained_run_limit_reached() {
    local record_path=$1 run_limit_seconds scope_was_stopped=1
    milliseconds_as_seconds run_limit_seconds "$MAX_RUN_MS"
    printf 'checks: %s — stopped at the run limit of %s s\n' "$RUN_LABEL" "$run_limit_seconds" >&2
    stop_contained_run TERM || scope_was_stopped=0
    end_run run-limit "$RUN_LIMIT_STATUS" ''
    (( scope_was_stopped )) && record_remove "$record_path"
}

# contained_run_starved RECORD — a run starved for MAX_STARVED_MS: says so
# (starved_run_line), stops the run (stop_contained_run), journals `starved`
# with the readings that stopped it, and removes RECORD, unless the scope could
# not be stopped. On a slice with the wrong limits the placement check has put
# them in the detail: the two that are read again here replace its own, since
# they are what the stop was decided on.
contained_run_starved() {
    local record_path=$1 scope_was_stopped=1
    starved_run_line
    stop_contained_run TERM || scope_was_stopped=0
    drop_run_detail_field memory.high
    drop_run_detail_field memory.swap.max
    add_run_detail "$(starved_readings_text)"
    end_run starved "$STARVED_STATUS" ''
    (( scope_was_stopped )) && record_remove "$record_path"
}

# oom_kill_line KIND — prints, on stderr, the line for a run of KIND killed by
# an OOM kill its slice counted. A heavy run that had another beside it
# (runs_beside_count) is told so: the ceiling is for the runs together, and
# the kernel kills the largest process in the slice, which need not be in the
# run that grew.
oom_kill_line() {
    local shared_ceiling_text=''
    if [[ $1 == "$TICKET_KIND_EXCLUSIVE" ]]; then
        printf 'checks: %s — killed by an OOM kill (exit %s), read from the oom_kill count of %s; that count is %s'"'"'s, shared with the sessions, so the kill may not have been this run'"'"'s own; its peak is unknown\n' \
            "$RUN_LABEL" "$SIGKILL_STATUS" "$EXCLUSIVE_SLICE_NAME" "$EXCLUSIVE_SLICE_NAME" >&2
    else
        if (( $(runs_beside_count) > 0 )); then
            shared_ceiling_text='; another run was live beside it, and the ceiling is for the two together: the kernel kills the largest process in the slice, in whichever run it is'
        fi
        printf 'checks: %s — killed at the slice'"'"'s %s ceiling: an OOM kill, counted in %s'"'"'s memory.events; its peak is unknown%s\n' \
            "$RUN_LABEL" "$SLICE_MEMORY_MAX" "$SLICE_NAME" "$shared_ceiling_text" >&2
    fi
}

# uncounted_sigkill_line SLICE_NAME COUNT_KNOWN — prints, on stderr, the line
# for a run killed by a SIGKILL its slice did not count as an OOM kill;
# COUNT_KNOWN is 0 when the slice's count could not be read.
uncounted_sigkill_line() {
    local count_text="no OOM kill in $1 accounts for it"
    (( $2 )) || count_text="$1's OOM kill count could not be read"
    printf 'checks: %s — killed by SIGKILL (exit %s), and %s: systemd-oomd kills that way, see journalctl -u systemd-oomd\n' \
        "$RUN_LABEL" "$SIGKILL_STATUS" "$count_text" >&2
}

# finish_contained_run RECORD KIND OOM_KILLS_BEFORE OOM_KILLS_AFTER — ends a
# run whose inner stage started, once its child has returned. Its status is
# the command's own. A run whose inner stage wrote no exit, at 137, is
# journaled `oom-kill` when the slice's count rose, else `ended`, with the line
# pointing to systemd-oomd. Whatever the run left in its scope is counted, the
# scope stopped and the count said on stderr (leftovers_stopped_line), before
# the end event is journaled (end_run) and RECORD removed. Returns the run's
# status.
finish_contained_run() {
    local record_path=$1 run_kind=$2 oom_kills_before=$3 oom_kills_after=$4
    local run_status=$RUN_CHILD_STATUS end_event=ended leftover_count scope_was_stopped=1
    RUN_PEAK_MIB=$INNER_PEAK_MIB
    if [[ -z $INNER_EXIT ]] && (( run_status == SIGKILL_STATUS )); then
        local slice_name_of_run oom_count_is_known=0
        slice_name_of_run=$(run_slice_name "$run_kind")
        [[ $oom_kills_before =~ ^[0-9]+$ && $oom_kills_after =~ ^[0-9]+$ ]] && oom_count_is_known=1
        if (( oom_count_is_known && oom_kills_after > oom_kills_before )); then
            end_event=oom-kill
            RUN_PEAK_MIB=''
            oom_kill_line "$run_kind"
        else
            uncounted_sigkill_line "$slice_name_of_run" "$oom_count_is_known"
        fi
    fi
    if leftover_count=$(scope_process_count "$RUN_SCOPE_DIR"); then
        if (( leftover_count > 0 )); then
            stop_scope "$RUN_UNIT" || scope_was_stopped=0
        fi
    else
        leftover_count=''
        stop_scope "$RUN_UNIT" || scope_was_stopped=0
    fi
    # An OOM kill took the whole scope at once: nothing was left behind.
    [[ $end_event == oom-kill ]] && leftover_count=''
    # A count that could not be read, and a stop that failed, are each said
    # where they happen; this line is for leftovers counted and stopped.
    if (( scope_was_stopped )) && [[ -n $leftover_count ]] && (( leftover_count > 0 )); then
        leftovers_stopped_line "$leftover_count"
    fi
    end_run "$end_event" "$run_status" "$leftover_count"
    (( scope_was_stopped )) && record_remove "$record_path"
    return "$run_status"
}

# run_contained RECORD KIND -- ARGV... — runs ARGV for an admitted call of KIND
# (heavy or exclusive) in a transient scope, the outer stage. Reads the slice's
# OOM count, starts the scope (start_scope_stage), records the child in RECORD
# and waits poll by poll, adding each poll to RUN_MS; at MAX_RUN_MS it stops
# the scope (contained_run_limit_reached), and so it does once a heavy run has
# starved for MAX_STARVED_MS with no later run starved beside it
# (contained_run_starved; starvation.sh's STARVED_DUE_MS); an exclusive run is
# outside the slice whose limits starve. When the child returns, a run whose
# inner stage never wrote `started` is run once in place (run_in_place, its
# reason journaled as the detail); any other ends with finish_contained_run.
# Returns the command's status, 124 at the run limit, 122 when it starved, or
# the fallback's status.
# shellcheck disable=SC2034  # RUN_* are read by run.sh's end event and its trap
run_contained() {
    local record_path=$1 run_kind=$2 unit_name scope_dir slice_dir child_start poll_start_us
    local oom_kills_before oom_kills_after
    shift 2
    [[ ${1-} == -- ]] && shift
    reset_starved_time
    unit_name=$(record_field "$record_path" unit)
    scope_dir=$(record_field "$record_path" scope_dir)
    if [[ -z $unit_name || -z $scope_dir ]]; then
        local no_scope_reason='the run record names no scope'
        printf 'checks: %s — %s; running it once, in place, uncontained\n' "$RUN_LABEL" "$no_scope_reason" >&2
        run_in_place "$record_path" "$no_scope_reason" -- "$@"
        return
    fi
    slice_dir=$(record_slice_dir "$run_kind")
    RUN_CHILD_PID='' RUN_CHILD_REAPED=0 RUN_CHILD_STATUS='' RUN_MS=0 RUN_END_STATUS=''
    RUN_CONTAINED='' RUN_DETAIL='' RUN_PEAK_MIB='' RUN_STOP_FUNCTION=stop_contained_run
    RUN_UNIT=$unit_name RUN_SCOPE_DIR=$scope_dir RUN_INNER_PATH="$record_path$RECORD_INNER_SUFFIX"
    oom_kills_before=$(slice_oom_kills "$slice_dir") || oom_kills_before=''

    [[ $run_kind == "$TICKET_KIND_HEAVY" ]] && note_held_before_run
    start_scope_stage "$record_path" "$(run_slice_name "$run_kind")" "$unit_name" "$@"
    # A child already gone has no start time; the record then names no live
    # child, which is the truth, and the scope is the witness.
    child_start=$(pid_start_time "$RUN_CHILD_PID")
    record_set "$record_path" child_pid "$RUN_CHILD_PID" child_start "$child_start" ||
        printf 'checks: the run record does not name the run: a waiter has only its scope to see it by\n' >&2

    while (( ! RUN_CHILD_REAPED )); do
        poll_start_us=${EPOCHREALTIME/[.,]/}
        wait_on_child_and_timer "$POLL_MS"
        measure_poll_ms "$poll_start_us"
        RUN_MS=$(( RUN_MS + POLL_ELAPSED_MS ))
        (( RUN_CHILD_REAPED )) && break
        if [[ $run_kind == "$TICKET_KIND_HEAVY" ]]; then
            count_starved_poll "$scope_dir" "$record_path"
        fi
        if (( RUN_MS >= MAX_RUN_MS )); then
            contained_run_limit_reached "$record_path"
            return "$RUN_LIMIT_STATUS"
        fi
        if (( STARVED_DUE_MS >= MAX_STARVED_MS )); then
            contained_run_starved "$record_path"
            return "$STARVED_STATUS"
        fi
    done

    read_inner_outcome
    if (( ! INNER_STARTED )); then
        local fallback_reason="no scope ran the command: systemd-run exited $RUN_CHILD_STATUS before the in-scope stage started it"
        printf 'checks: %s — %s; running it once, in place, uncontained\n' "$RUN_LABEL" "$fallback_reason" >&2
        run_in_place "$record_path" "$fallback_reason" -- "$@"
        return
    fi
    oom_kills_after=$(slice_oom_kills "$slice_dir") || oom_kills_after=''
    finish_contained_run "$record_path" "$run_kind" "$oom_kills_before" "$oom_kills_after"
}
