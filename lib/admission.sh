# shellcheck shell=bash
#
# lib/admission.sh — the wait loop of `checks` (docs/design.md,
# "Admission: a queue, then two slots"). Every poll a ticket is admitted when,
# in this order, no window or hold blocks it, it is next in the queue or may
# pass the head, there is room for it beside the live runs (both witnesses,
# and the budget), and MemAvailable is at least MIN_AVAILABLE_MIB plus its
# need. Only then are the admission lock and a slot tried, without waiting, and
# the windows and the room checked again under them: NOTHING HOLDS A LOCK
# WHILE WAITING.
#
# Room: nothing live, any run fits. An exclusive run needs nothing live, and
# nothing starts beside one. A heavy run starts beside live ones while there
# are fewer than SLOTS, each can be counted (records.sh), and what they count
# for plus its need is within RUNS_BUDGET_MIB.
#
# Passing: a call that is not the head may start ahead of a heavy head that
# cannot start now, for MAX_PASSED_MS from the head's first wait on memory or
# on the budget: the two waits a smaller call does not share. A head behind
# full slots, or beside a run nothing may start beside, has not begun that
# time: nothing could pass it then. After the time nothing passes the head. An
# exclusive head is never passed, and an exclusive call never passes: the queue
# puts it before every heavy one.
#
# A waiter says why it waits, on stderr, when it first waits, whenever the
# reason changes, and each time NOTICE_MS passes on an unchanged one; it gives
# up at MAX_WAIT_MS with exit 75, not counting what it waited while an
# exclusive run had the machine. Waiting is counted poll by poll
# (measure_poll_ms). A reason is kept in two forms: a stable one, compared from
# poll to poll and stored in the ticket (so its `since` means something), and
# the one a line shows, which adds what changes every poll: ages, MiB. Beside
# them goes one word for the condition, a WAITS_ON_* of queue.sh: the ticket's
# waits_on, for a reader that must not take the reason's words apart.
#
# Reads from the entry (bin/checks): RUN_KIND, RUN_LABEL and
# CALL_JOURNAL_FIELDS; sets SLOT_FD (the slot lock's descriptor, held on
# return 0) and ADMISSION_FD (the admission lock's, held until the entry has
# written the run record: admission_release_turn); WAITED_MS and
# WAIT_REASON_SHOWN (the last reason shown), which run.sh journals;
# WAITED_BEHIND_EXCLUSIVE_MS, the part of WAITED_MS spent while an exclusive run
# had the machine, which is not counted toward giving up; and
# ADMITTED_BESIDE_COUNT (how many runs were live when it was admitted) and
# ADMITTED_PAST_HEAD (1 when it passed the head), for the end event's detail.

# windows_blocking_reason's age suffix on an open window, left out of the
# stable form of the reason.
readonly WINDOW_AGE_SUFFIX_PATTERN=' (open for *)'
# flock(1)'s status when -n finds the lock taken.
readonly FLOCK_CONFLICT_STATUS=1
# What a call beside an exclusive run is told, in place of the budget's words:
# such a run is a measurement, alone by design, and admission_wait does not
# count the wait behind it.
readonly MEASUREMENT_WAIT_TEXT='a measurement has the machine to itself: nothing starts beside it, and this wait is not counted toward giving up'
# What a call made from inside that run is told (call_is_inside_run): its wait
# is counted as any other, so that it gives up and the run can go on.
readonly MEASUREMENT_OWN_CALL_TEXT='a measurement has the machine to itself, and this call was made from inside it: the run waits for this call, which waits for the run'
# What a poll of admission_wait is, as to a measurement: behind none (or behind
# one whose checks is gone), behind one, or made from inside one.
readonly MEASUREMENT_POLL_NONE=none
readonly MEASUREMENT_POLL_BEHIND=behind
readonly MEASUREMENT_POLL_INSIDE=inside
# What admission_try_lock returns when it does not get the lock.
readonly TRY_LOCK_HELD_BY_ANOTHER=1
readonly TRY_LOCK_UNUSABLE=2

# admission_set_reason WAITS_ON STABLE [SHOWN] — sets ADMISSION_WAITS_ON to
# WAITS_ON, ADMISSION_REASON to STABLE and ADMISSION_REASON_SHOWN to SHOWN, or
# to STABLE when there is none. WAITS_ON names the condition that does not hold,
# also when it blocks because it cannot be told: STABLE says which. Sets
# ADMISSION_WAIT_CAN_BE_PASSED to 0: the two reasons a smaller call does not
# share, the memory floor and the budget, set it to 1 themselves.
admission_set_reason() {
    ADMISSION_WAITS_ON=$1
    ADMISSION_REASON=$2
    ADMISSION_REASON_SHOWN=${3:-$2}
    ADMISSION_WAIT_CAN_BE_PASSED=0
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

# admission_head_is_passable HEAD — succeeds when a call behind HEAD may start
# ahead of it, as far as HEAD's ticket says: HEAD is heavy, waits on memory or
# on a run, and first waited on memory or on the budget at the head less than
# MAX_PASSED_MS ago (its head_waits_since). A ticket that says none of it, or
# is gone, is not passed. Only a heavy call is ever behind a heavy head: the
# queue puts every exclusive call before it.
admission_head_is_passable() {
    local head_path=$1 head_waits_on head_waits_since
    [[ $(ticket_field "$head_path" kind) == "$TICKET_KIND_HEAVY" ]] || return 1
    head_waits_on=$(ticket_field "$head_path" waits_on)
    [[ $head_waits_on == "$WAITS_ON_MEMORY" || $head_waits_on == "$WAITS_ON_RUN" ]] || return 1
    head_waits_since=$(ticket_field "$head_path" head_waits_since)
    [[ $head_waits_since =~ ^[0-9]+$ ]] || return 1
    (( (EPOCHSECONDS - head_waits_since) * MILLISECONDS_PER_SECOND < MAX_PASSED_MS ))
}

# admission_head_can_start HEAD — succeeds when HEAD's own call would be
# admitted now, by its ticket's kind and need: there is room for it and memory
# enough. Then it goes first, and nothing passes it. A need that cannot be read
# is a head that can start: doubt does not pass.
admission_head_can_start() {
    local head_path=$1 head_need_mib
    head_need_mib=$(ticket_field "$head_path" need_mib)
    [[ $head_need_mib =~ ^[0-9]+$ ]] || return 0
    admission_live_run_reason "$head_need_mib" "$(ticket_field "$head_path" kind)" && return 1
    admission_memory_reason "$head_need_mib" && return 1
    return 0
}

# admission_queue_reason TICKET — condition 2: succeeds, setting the reason,
# when TICKET is not the head of the queue and may not pass it. Sets
# ADMISSION_IS_HEAD to 1 when TICKET is the head, and ADMISSION_PASSES_HEAD to
# 1 when it is not and may start ahead of it (admission_head_is_passable, and
# the head cannot start now).
admission_queue_reason() {
    local ticket_path=$1 head_path head_text
    ADMISSION_IS_HEAD=0 ADMISSION_PASSES_HEAD=0
    head_path=$(queue_head)
    if [[ $head_path == "$ticket_path" ]]; then
        ADMISSION_IS_HEAD=1
        return 1
    fi
    if [[ -z $head_path ]]; then
        admission_set_reason "$WAITS_ON_TURN" "not next: this call's ticket $ticket_path is not in the queue"
        return 0
    fi
    if admission_head_is_passable "$head_path" && ! admission_head_can_start "$head_path"; then
        ADMISSION_PASSES_HEAD=1
        return 1
    fi
    head_text="$(ticket_field "$head_path" kind) call '$(ticket_field "$head_path" label)' (pid $(ticket_field "$head_path" pid))"
    admission_set_reason "$WAITS_ON_TURN" "not next: the $head_text goes first"
}

# admission_live_run_reason NEED_MIB [KIND] — condition 3, both witnesses and
# the budget: succeeds, setting the reason, when there is no room for a run of
# KIND (this call's, when not given) needing NEED_MIB. That is when
# checks.slice holds a run no live record explains, or its cgroup.events cannot
# be read; or when runs claim a slot (read_claimed_runs) and the run is
# exclusive, or one of them is, or they hold every slot, or one of them cannot
# be counted, or what they count for plus NEED_MIB passes RUNS_BUDGET_MIB.
# With nothing live any run has room. Sets ADMISSION_CLAIMED_RUN_COUNT to how
# many runs claim a slot.
admission_live_run_reason() {
    local need_mib=$1 run_kind=${2:-$RUN_KIND} slice_text slice_status
    read_claimed_runs
    ADMISSION_CLAIMED_RUN_COUNT=$CLAIMED_RUN_COUNT
    slice_text=$(slice_unexplained_run)
    slice_status=$?
    if (( slice_status == 0 )); then
        admission_set_reason "$WAITS_ON_RUN" "live run: $slice_text"
        return 0
    elif (( slice_status != 1 )); then
        admission_set_reason "$WAITS_ON_RUN" "cannot tell whether a run is alive: $slice_text"
        return 0
    fi
    (( CLAIMED_RUN_COUNT == 0 )) && return 1
    local stable_reason="live run: $CLAIMED_RUN_LINES" shown_reason="live run: $CLAIMED_RUN_LINES_SHOWN"
    local budget_text
    # Nothing starts beside a measurement. What the wait behind one means,
    # admission_wait adds to whichever reason a poll finds
    # (admission_add_measurement_words).
    if (( CLAIMED_EXCLUSIVE_COUNT > 0 )); then
        admission_set_reason "$WAITS_ON_RUN" "$stable_reason" "$shown_reason"
        return 0
    fi
    if [[ $run_kind != "$TICKET_KIND_HEAVY" ]] || (( CLAIMED_RUN_COUNT >= SLOTS )); then
        admission_set_reason "$WAITS_ON_RUN" "$stable_reason" "$shown_reason"
        return 0
    fi
    if (( ! CLAIMS_ARE_COUNTABLE )); then
        budget_text='nothing starts beside a run whose memory cannot be counted'
        admission_set_reason "$WAITS_ON_RUN" "$stable_reason; $budget_text" "$shown_reason; $budget_text"
        return 0
    fi
    (( CLAIMED_COST_MIB + need_mib <= RUNS_BUDGET_MIB )) && return 1
    budget_text="no room beside it for this run's need of $need_mib MiB in the budget of $RUNS_BUDGET_MIB MiB"
    admission_set_reason "$WAITS_ON_RUN" "$stable_reason; $budget_text" \
        "$shown_reason; $budget_text ($CLAIMED_COST_MIB MiB counted)"
    # A slot is free, and a call that needs less would fit.
    ADMISSION_WAIT_CAN_BE_PASSED=1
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
    # A call that needs less may have memory enough.
    ADMISSION_WAIT_CAN_BE_PASSED=1
}

# admission_find_reason TICKET NEED_MIB — checks the four conditions in order;
# succeeds, setting the reason, at the first that does not hold. Returns 1, with
# the reason empty, when all hold.
admission_find_reason() {
    ADMISSION_IS_HEAD=0 ADMISSION_PASSES_HEAD=0
    admission_set_reason "$WAITS_ON_UNKNOWN" ''
    admission_window_reason && return 0
    admission_queue_reason "$1" && return 0
    # The head's own check, in admission_queue_reason, may have left a reason.
    admission_set_reason "$WAITS_ON_UNKNOWN" ''
    admission_live_run_reason "$2" && return 0
    admission_memory_reason "$2" && return 0
    return 1
}

# admission_try_lock VARIABLE LOCK_PATH — opens LOCK_PATH on a new descriptor
# and tries its lock once, without waiting. Returns 0 with the lock held and the
# descriptor in VARIABLE. Otherwise closes the descriptor, leaves VARIABLE
# empty and returns TRY_LOCK_HELD_BY_ANOTHER when another holds the lock, or
# TRY_LOCK_UNUSABLE when the file cannot be opened or locked, with why in
# TRY_LOCK_FAULT.
admission_try_lock() {
    local lock_variable_name=$1 lock_path=$2 lock_fd flock_status
    printf -v "$lock_variable_name" '%s' ''
    TRY_LOCK_FAULT=''
    if ! exec {lock_fd}>>"$lock_path"; then
        TRY_LOCK_FAULT="cannot open $lock_path"
        return "$TRY_LOCK_UNUSABLE"
    fi
    flock -n "$lock_fd"
    flock_status=$?
    if (( flock_status == 0 )); then
        printf -v "$lock_variable_name" '%s' "$lock_fd"
        return 0
    fi
    exec {lock_fd}>&-
    (( flock_status == FLOCK_CONFLICT_STATUS )) && return "$TRY_LOCK_HELD_BY_ANOTHER"
    TRY_LOCK_FAULT="cannot lock $lock_path (flock exit $flock_status)"
    return "$TRY_LOCK_UNUSABLE"
}

# admission_release_turn — closes the admission lock's descriptor, which lets
# the next call be admitted. The entry calls it once its run record is written:
# that record is what the next call counts.
admission_release_turn() {
    [[ -n ${ADMISSION_FD-} ]] || return 0
    exec {ADMISSION_FD}>&-
    ADMISSION_FD=''
}

# admission_release_locks — closes the slot's and the admission lock's
# descriptors, for a call that was not admitted after all.
admission_release_locks() {
    if [[ -n ${SLOT_FD-} ]]; then
        exec {SLOT_FD}>&-
        SLOT_FD=''
    fi
    admission_release_turn
}

# admission_take_slot NEED_MIB — tries the admission lock, then each slot's
# lock in turn, once and without waiting; then checks the windows and the room
# for NEED_MIB again under them. One call at a time decides, so two calls
# cannot both take the last room. Returns 0 holding a slot on SLOT_FD and the
# admission lock on ADMISSION_FD. Otherwise holds neither, has no descriptor
# of them open, sets the reason (`slot busy`, a lock that cannot be used, or
# what the re-check found) and returns 1.
admission_take_slot() {
    local need_mib=$1 slot_lock_path try_status
    SLOT_FD=''
    admission_try_lock ADMISSION_FD "$ADMISSION_LOCK_PATH"
    try_status=$?
    if (( try_status == TRY_LOCK_HELD_BY_ANOTHER )); then
        admission_set_reason "$WAITS_ON_RUN" "slot busy: another call is being admitted"
        return 1
    elif (( try_status != 0 )); then
        admission_set_reason "$WAITS_ON_UNKNOWN" "the admission lock cannot be used: $TRY_LOCK_FAULT"
        return 1
    fi
    for slot_lock_path in "${SLOT_LOCK_PATHS[@]}"; do
        admission_try_lock SLOT_FD "$slot_lock_path"
        try_status=$?
        (( try_status == 0 )) && break
        # A slot that cannot be used is not passed over for the next: it may
        # be the one a run holds.
        if (( try_status != TRY_LOCK_HELD_BY_ANOTHER )); then
            admission_release_locks
            admission_set_reason "$WAITS_ON_UNKNOWN" "a slot's lock cannot be used: $TRY_LOCK_FAULT"
            return 1
        fi
    done
    if [[ -z $SLOT_FD ]]; then
        admission_release_locks
        admission_set_reason "$WAITS_ON_RUN" "slot busy: another call is starting or running its command"
        return 1
    fi
    if admission_window_reason || admission_live_run_reason "$need_mib"; then
        admission_release_locks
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

# admission_add_measurement_words POLL_KIND — in a poll behind a watched
# measurement (POLL_KIND MEASUREMENT_POLL_BEHIND) or made from inside one
# (MEASUREMENT_POLL_INSIDE), adds what that means for the wait to the reason
# found, in both its forms, whatever the reason: a call behind the head, or
# behind a hold, is told as the head is. Nothing for MEASUREMENT_POLL_NONE.
admission_add_measurement_words() {
    local measurement_text
    case $1 in
        "$MEASUREMENT_POLL_BEHIND") measurement_text=$MEASUREMENT_WAIT_TEXT ;;
        "$MEASUREMENT_POLL_INSIDE") measurement_text=$MEASUREMENT_OWN_CALL_TEXT ;;
        *) return 0 ;;
    esac
    [[ $ADMISSION_REASON == *"$measurement_text"* ]] && return 0
    ADMISSION_REASON+="${ADMISSION_REASON:+; }$measurement_text"
    ADMISSION_REASON_SHOWN+="${ADMISSION_REASON_SHOWN:+; }$measurement_text"
}

# waited_behind_exclusive_detail — prints `behind_exclusive_s=N`, the seconds of
# this call's wait spent while an exclusive run had the machine
# (WAITED_BEHIND_EXCLUSIVE_MS), for the detail of the journal line that carries
# its waited_s. Nothing for a call that waited behind none.
waited_behind_exclusive_detail() {
    local behind_exclusive_seconds
    (( ${WAITED_BEHIND_EXCLUSIVE_MS:-0} > 0 )) || return 0
    milliseconds_as_seconds behind_exclusive_seconds "$WAITED_BEHIND_EXCLUSIVE_MS"
    printf 'behind_exclusive_s=%s' "$behind_exclusive_seconds"
}

# admission_give_up TICKET — removes TICKET, journals `gave-up` with how long
# it waited, how much of that behind an exclusive run, and on what, and prints
# the give-up line: the reason, its age, and what 75 asks of the caller.
admission_give_up() {
    local waited_seconds waited_age reason_age behind_exclusive_text=''
    ticket_remove "$1"
    milliseconds_as_seconds waited_seconds "$WAITED_MS"
    journal_append gave-up "${CALL_JOURNAL_FIELDS[@]}" "waited_s=$waited_seconds" \
        "reason=$WAIT_REASON_SHOWN" "exit=$EX_TEMPFAIL" "detail=$(waited_behind_exclusive_detail)"
    waited_age=$(milliseconds_as_age "$WAITED_MS")
    reason_age=$(milliseconds_as_age "$(( WAITED_MS - WAIT_REASON_SINCE_MS ))")
    if (( WAITED_BEHIND_EXCLUSIVE_MS > 0 )); then
        behind_exclusive_text=" ($(milliseconds_as_age "$WAITED_BEHIND_EXCLUSIVE_MS") of it behind a measurement, which is not counted)"
    fi
    give_up_line "$RUN_LABEL — gave up after waiting $waited_age$behind_exclusive_text, on: $WAIT_REASON_SHOWN (that reason for $reason_age)"
}

# admission_note_head_waits TICKET — when TICKET is the head and waits on memory
# or on the budget (ADMISSION_WAIT_CAN_BE_PASSED), records in it since when it
# has (ticket_set_head_waits_since): the first such poll, kept for as long as
# the call waits, so the time others may pass it is counted once and never
# starts again, whichever of the two it waits on later. A head that waits for a
# slot, or on a run nothing starts beside, has not begun it: no call could
# pass it then, and the time would be spent for nothing.
admission_note_head_waits() {
    (( ADMISSION_IS_HEAD )) || return 0
    (( ADMISSION_WAIT_CAN_BE_PASSED )) || return 0
    [[ -n $HEAD_WAITS_SINCE ]] || HEAD_WAITS_SINCE=$EPOCHSECONDS
    ticket_set_head_waits_since "$1" "$HEAD_WAITS_SINCE"
}

# admission_wait TICKET NEED_MIB — waits until TICKET is admitted. Each poll:
# prunes stale tickets and records, touches TICKET (written again under its
# arrival if it was removed), prints the registry's missing directories on the
# first poll, finds the first condition that does not hold, and only when all
# hold tries the slot. Returns 0 admitted, holding the slot on SLOT_FD and the
# admission lock on ADMISSION_FD, with TICKET removed; 75 when it gave up: once
# it has waited MAX_WAIT_MS, not counting the polls in which an exclusive run
# was watched (exclusive_run_is_watched: its checks, which enforces its run
# limit, is alive). A measurement is alone by design and may be long; a call
# behind one keeps its place, whatever else it waits on then, and every poll's
# reason says so (admission_add_measurement_words). Those polls still count in
# WAITED_MS, which the journal records. A call made from inside that run
# (call_is_inside_run) is not behind it, and every poll of its wait counts.
admission_wait() {
    local ticket_path=$1 need_mib=$2 poll_start_us poll_seconds is_first_poll=1 measurement_poll
    WAITED_MS=0 WAIT_REASON='' WAIT_REASON_SHOWN='' WAIT_REASON_SINCE_MS=0 WAIT_REASON_NOTICES=0
    WAITED_BEHIND_EXCLUSIVE_MS=0
    HEAD_WAITS_SINCE='' ADMITTED_BESIDE_COUNT=0 ADMITTED_PAST_HEAD=0
    milliseconds_as_seconds poll_seconds "$POLL_MS"
    while true; do
        poll_start_us=${EPOCHREALTIME/[.,]/}
        queue_prune_stale
        records_prune_stale
        # A call made from inside the measurement is not behind it: the run
        # waits for the call, so its wait is counted and it gives up as before.
        measurement_poll=$MEASUREMENT_POLL_NONE
        if exclusive_run_is_watched; then
            if call_is_inside_run "$WATCHED_EXCLUSIVE_RECORD"; then
                measurement_poll=$MEASUREMENT_POLL_INSIDE
            else
                measurement_poll=$MEASUREMENT_POLL_BEHIND
            fi
        fi
        # Best effort: a ticket pruned between its test and its touch is
        # written again on the next poll.
        ticket_touch "$ticket_path" "$RUN_KIND" "$RUN_LABEL" "$need_mib"
        if (( is_first_poll )); then
            admission_print_missing_dirs
            is_first_poll=0
        fi
        if ! admission_find_reason "$ticket_path" "$need_mib" && admission_take_slot "$need_mib"; then
            # shellcheck disable=SC2034  # both are read by run.sh
            ADMITTED_BESIDE_COUNT=$ADMISSION_CLAIMED_RUN_COUNT ADMITTED_PAST_HEAD=$ADMISSION_PASSES_HEAD
            ticket_remove "$ticket_path"
            return 0
        fi
        admission_add_measurement_words "$measurement_poll"
        # After every touch: a ticket written again has lost its reason.
        ticket_set_reason "$ticket_path" "$ADMISSION_REASON" "$ADMISSION_WAITS_ON"
        admission_note_head_waits "$ticket_path"
        admission_track_reason
        if (( WAITED_MS - WAITED_BEHIND_EXCLUSIVE_MS >= MAX_WAIT_MS )); then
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
        if [[ $measurement_poll == "$MEASUREMENT_POLL_BEHIND" ]]; then
            WAITED_BEHIND_EXCLUSIVE_MS=$(( WAITED_BEHIND_EXCLUSIVE_MS + POLL_ELAPSED_MS ))
        fi
    done
}
