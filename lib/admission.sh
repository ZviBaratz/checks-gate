# shellcheck shell=bash
#
# lib/admission.sh — the wait loop of `checks` (docs/design.md,
# "Admission: a queue, then one slot"). Every poll a ticket is admitted when,
# in this order, no window or hold blocks it, it is next in the queue, no run
# is alive (both witnesses), and MemAvailable is at least MIN_AVAILABLE_MIB
# plus its need. Only then is the slot tried, without waiting, and the windows
# and live runs checked again under it: NOTHING HOLDS THE SLOT WHILE WAITING.
#
# A waiter says why it waits, on stderr, when it first waits, whenever the
# reason changes, and each time NOTICE_MS passes on an unchanged one; it gives
# up at MAX_WAIT_MS with exit 75. Waiting is counted poll by poll
# (measure_poll_ms). A reason is kept in two forms: a stable one, compared from
# poll to poll and stored in the ticket (so its `since` means something), and
# the one a line shows, which adds what changes every poll: ages, MiB. Beside
# them goes one word for the condition, a WAITS_ON_* of queue.sh: the ticket's
# waits_on, for a reader that must not take the reason's words apart.
#
# Reads from the entry (bin/checks): RUN_KIND, RUN_LABEL and
# CALL_JOURNAL_FIELDS; sets SLOT_FD (the slot lock's descriptor, held on
# return 0), WAITED_MS and WAIT_REASON_SHOWN (the last reason shown), which
# run.sh journals.

# windows_blocking_reason's age suffix on an open window, left out of the
# stable form of the reason.
readonly WINDOW_AGE_SUFFIX_PATTERN=' (open for *)'
# flock(1)'s status when -n finds the lock taken.
readonly FLOCK_CONFLICT_STATUS=1

# admission_set_reason WAITS_ON STABLE [SHOWN] — sets ADMISSION_WAITS_ON to
# WAITS_ON, ADMISSION_REASON to STABLE and ADMISSION_REASON_SHOWN to SHOWN, or
# to STABLE when there is none. WAITS_ON names the condition that does not hold,
# also when it blocks because it cannot be told: STABLE says which.
admission_set_reason() {
    ADMISSION_WAITS_ON=$1
    ADMISSION_REASON=$2
    ADMISSION_REASON_SHOWN=${3:-$2}
}

# admission_window_reason — condition 1: succeeds, setting the reason, when a
# registered hold or window blocks or cannot be told.
admission_window_reason() {
    local blocking_text
    blocking_text=$(windows_blocking_reason) || return 1
    # The pattern is unquoted on purpose: it is a pattern.
    # shellcheck disable=SC2295
    admission_set_reason "$WAITS_ON_WINDOW" "${blocking_text%$WINDOW_AGE_SUFFIX_PATTERN}" "$blocking_text"
}

# admission_queue_reason TICKET — condition 2: succeeds, setting the reason,
# when TICKET is not the head of the queue.
admission_queue_reason() {
    local ticket_path=$1 head_path head_text
    head_path=$(queue_head)
    [[ $head_path == "$ticket_path" ]] && return 1
    if [[ -z $head_path ]]; then
        admission_set_reason "$WAITS_ON_TURN" "not next: this call's ticket $ticket_path is not in the queue"
        return 0
    fi
    head_text="$(ticket_field "$head_path" kind) call '$(ticket_field "$head_path" label)' (pid $(ticket_field "$head_path" pid))"
    admission_set_reason "$WAITS_ON_TURN" "not next: the $head_text goes first"
}

# admission_live_run_reason — condition 3, both witnesses: succeeds, setting
# the reason, when a run record's run is alive, or checks.slice holds a run no
# live record explains, or the slice's cgroup.events cannot be read.
admission_live_run_reason() {
    local stable_lines shown_lines slice_text slice_status
    if stable_lines=$(live_runs --no-age); then
        shown_lines=$(live_runs) || shown_lines=$stable_lines
        admission_set_reason "$WAITS_ON_RUN" "live run: ${stable_lines//$'\n'/; }" "live run: ${shown_lines//$'\n'/; }"
        return 0
    fi
    slice_text=$(slice_unexplained_run)
    slice_status=$?
    case $slice_status in
        1) return 1 ;;
        0) admission_set_reason "$WAITS_ON_RUN" "live run: $slice_text" ;;
        *) admission_set_reason "$WAITS_ON_RUN" "cannot tell whether a run is alive: $slice_text" ;;
    esac
    return 0
}

# admission_memory_reason NEED_MIB — condition 4, the floor: succeeds, setting
# the reason, when MemAvailable is below MIN_AVAILABLE_MIB + NEED_MIB or cannot
# be read.
admission_memory_reason() {
    local need_mib=$1 available_mib
    local required_mib=$(( MIN_AVAILABLE_MIB + need_mib ))
    local floor_text="the $MIN_AVAILABLE_MIB MiB floor plus this run's need of $need_mib MiB"
    if ! available_mib=$(memory_available_mib); then
        admission_set_reason "$WAITS_ON_MEMORY" "memory: MemAvailable cannot be read from $MEMINFO_PATH"
        return 0
    fi
    (( available_mib >= required_mib )) && return 1
    admission_set_reason "$WAITS_ON_MEMORY" "memory: needs $required_mib MiB available ($floor_text)" \
        "memory: $available_mib MiB available, needs $required_mib MiB ($floor_text)"
}

# admission_find_reason TICKET NEED_MIB — checks the four conditions in order;
# succeeds, setting the reason, at the first that does not hold. Returns 1, with
# the reason empty, when all hold.
admission_find_reason() {
    admission_set_reason "$WAITS_ON_UNKNOWN" ''
    admission_window_reason && return 0
    admission_queue_reason "$1" && return 0
    admission_live_run_reason && return 0
    admission_memory_reason "$2" && return 0
    return 1
}

# admission_take_slot — tries the slot lock once, without waiting, opening
# SLOT_LOCK_PATH on SLOT_FD the first time; then checks the windows and live
# runs again under it. Returns 0 holding the slot. Otherwise releases it, sets
# the reason (`slot busy`, or what the re-check found) and returns 1.
admission_take_slot() {
    local flock_status
    if [[ -z ${SLOT_FD-} ]] && ! exec {SLOT_FD}>>"$SLOT_LOCK_PATH"; then
        SLOT_FD=''
        admission_set_reason "$WAITS_ON_UNKNOWN" "cannot open the slot lock $SLOT_LOCK_PATH"
        return 1
    fi
    flock -n "$SLOT_FD"
    flock_status=$?
    if (( flock_status == FLOCK_CONFLICT_STATUS )); then
        admission_set_reason "$WAITS_ON_RUN" "slot busy: another call is starting or running its command"
        return 1
    elif (( flock_status != 0 )); then
        admission_set_reason "$WAITS_ON_UNKNOWN" "cannot lock the slot $SLOT_LOCK_PATH (flock exit $flock_status)"
        return 1
    fi
    if admission_window_reason || admission_live_run_reason; then
        flock -u "$SLOT_FD"
        return 1
    fi
    return 0
}

# admission_notice_line TEXT — prints one waiter's line on stderr, naming the
# label.
admission_notice_line() {
    printf 'checks: %s — %s\n' "$RUN_LABEL" "$1" >&2
}

# admission_print_missing_dirs — prints a line for each registry entry whose
# directory is gone (windows_missing_dirs): it blocks nothing, and must not end
# a lane's protection silently.
admission_print_missing_dirs() {
    local missing_entry
    while IFS= read -r missing_entry; do
        [[ -n $missing_entry ]] || continue
        admission_notice_line "registry entry $missing_entry: that directory is missing, so its holds and windows block nothing until the registry is fixed"
    done < <(windows_missing_dirs)
}

# admission_track_reason — compares this poll's stable reason with the last;
# on a change, records it as WAIT_REASON, since WAITED_MS, and sets
# WAIT_REASON_IS_NEW=1. Keeps WAIT_REASON_SHOWN current either way.
admission_track_reason() {
    WAIT_REASON_SHOWN=$ADMISSION_REASON_SHOWN
    WAIT_REASON_IS_NEW=0
    [[ $ADMISSION_REASON == "$WAIT_REASON" ]] && return 0
    WAIT_REASON_IS_FIRST=0
    [[ -z $WAIT_REASON ]] && WAIT_REASON_IS_FIRST=1
    WAIT_REASON=$ADMISSION_REASON
    WAIT_REASON_SINCE_MS=$WAITED_MS
    WAIT_REASON_NOTICES=0
    WAIT_REASON_IS_NEW=1
}

# admission_print_notice — the notice rule: `waiting:` on the first wait,
# `now waiting:` when the reason changed, and `still waiting:` once for each
# NOTICE_MS crossed since the reason last changed.
admission_print_notice() {
    if (( WAIT_REASON_IS_NEW )); then
        if (( WAIT_REASON_IS_FIRST )); then
            admission_notice_line "waiting: $WAIT_REASON_SHOWN"
        else
            admission_notice_line "now waiting: $WAIT_REASON_SHOWN"
        fi
        return 0
    fi
    (( NOTICE_MS > 0 )) || return 0
    local reason_age_ms=$(( WAITED_MS - WAIT_REASON_SINCE_MS ))
    local notices_due=$(( reason_age_ms / NOTICE_MS ))
    (( notices_due > WAIT_REASON_NOTICES )) || return 0
    WAIT_REASON_NOTICES=$notices_due
    admission_notice_line "still waiting: $WAIT_REASON_SHOWN (for $(milliseconds_as_age "$reason_age_ms"))"
}

# admission_give_up TICKET — removes TICKET, journals `gave-up` with how long
# it waited and on what, and prints the give-up line: the reason, its age, and
# what 75 asks of the caller.
admission_give_up() {
    local waited_seconds waited_age reason_age
    ticket_remove "$1"
    milliseconds_as_seconds waited_seconds "$WAITED_MS"
    journal_append gave-up "${CALL_JOURNAL_FIELDS[@]}" "waited_s=$waited_seconds" \
        "reason=$WAIT_REASON_SHOWN" "exit=$EX_TEMPFAIL"
    waited_age=$(milliseconds_as_age "$WAITED_MS")
    reason_age=$(milliseconds_as_age "$(( WAITED_MS - WAIT_REASON_SINCE_MS ))")
    give_up_line "$RUN_LABEL — gave up after waiting $waited_age, on: $WAIT_REASON_SHOWN (that reason for $reason_age)"
}

# admission_wait TICKET NEED_MIB — waits until TICKET is admitted. Each poll:
# prunes stale tickets and records, touches TICKET (written again under its
# arrival if it was removed), prints the registry's missing directories on the
# first poll, finds the first condition that does not hold, and only when all
# hold tries the slot. Returns 0 admitted, holding the slot on SLOT_FD, with
# TICKET removed; 75 when it gave up at MAX_WAIT_MS.
admission_wait() {
    local ticket_path=$1 need_mib=$2 poll_start_us poll_seconds is_first_poll=1
    WAITED_MS=0 WAIT_REASON='' WAIT_REASON_SHOWN='' WAIT_REASON_SINCE_MS=0 WAIT_REASON_NOTICES=0
    milliseconds_as_seconds poll_seconds "$POLL_MS"
    while true; do
        poll_start_us=${EPOCHREALTIME/[.,]/}
        queue_prune_stale
        records_prune_stale
        # Best effort: a ticket pruned between its test and its touch is
        # written again on the next poll.
        ticket_touch "$ticket_path" "$RUN_KIND" "$RUN_LABEL" "$need_mib"
        if (( is_first_poll )); then
            admission_print_missing_dirs
            is_first_poll=0
        fi
        if ! admission_find_reason "$ticket_path" "$need_mib" && admission_take_slot; then
            ticket_remove "$ticket_path"
            return 0
        fi
        # After every touch: a ticket written again has lost its reason.
        ticket_set_reason "$ticket_path" "$ADMISSION_REASON" "$ADMISSION_WAITS_ON"
        admission_track_reason
        if (( WAITED_MS >= MAX_WAIT_MS )); then
            admission_give_up "$ticket_path"
            return "$EX_TEMPFAIL"
        fi
        admission_print_notice
        start_timer "$poll_seconds"
        ACTIVE_TIMER_PID=$!
        wait "$ACTIVE_TIMER_PID"
        ACTIVE_TIMER_PID=''
        measure_poll_ms "$poll_start_us"
        WAITED_MS=$(( WAITED_MS + POLL_ELAPSED_MS ))
    done
}
