# shellcheck shell=bash
#
# lib/status.sh — `checks --status` (docs/design.md, "Observability"): a
# read-only view of the gate. It prints the live runs, the queue in admission
# order, the windows and holds, the slice's limits against the expected ones, and
# MemAvailable against the floor. It never makes a directory or a file, never
# takes or waits on the slot's lock, and prunes nothing: it cannot call
# ensure_runtime_dir, ticket_create, record_create, queue_prune_stale or
# records_prune_stale, and a runtime directory that is not there yet is "idle".
# Reads the paths and limits from checks_load_settings (config.sh).

readonly STATUS_INDENT='  '
readonly STATUS_EXIT_UNREADABLE=2

# status_heading TEXT — prints a section heading, after a blank line.
status_heading() {
    printf '\n%s\n' "$1"
}

# status_item TEXT — prints one indented line.
status_item() {
    printf '%s%s\n' "$STATUS_INDENT" "$1"
}

# status_runtime_dir_state — prints nothing. Returns 0 when RUNTIME_DIR is a
# directory that can be listed and searched, 1 when there is none (no
# XDG_RUNTIME_DIR, or the directory is not made yet: nothing has ever run), 2
# when it exists but cannot be read.
status_runtime_dir_state() {
    [[ -n $RUNTIME_DIR ]] || return 1
    [[ -e $RUNTIME_DIR || -L $RUNTIME_DIR ]] || return 1
    [[ -d $RUNTIME_DIR && -r $RUNTIME_DIR && -x $RUNTIME_DIR ]] || return 2
    return 0
}

# status_dir_state DIRECTORY — prints nothing. Returns 0 when DIRECTORY is a
# directory that can be listed and searched, 1 when it does not exist, 2 when it
# exists but cannot be read (or is not a directory): a failed read is never an
# empty section.
status_dir_state() {
    [[ -e $1 || -L $1 ]] || return 1
    [[ -d $1 && -r $1 && -x $1 ]] || return 2
    return 0
}

# status_live_runs — prints each live run (live_run_line, with its need), and a
# line for a slice populated by a run no record explains. `none` when there is
# nothing. Then what the budget counts (status_budget). Reads RUNS_DIR. Returns 2, saying so, when RUNS_DIR exists and cannot
# be read; else 0.
status_live_runs() {
    local record_path run_line need_mib found_any=0 unexplained_text runs_dir_state
    status_dir_state "$RUNS_DIR"
    runs_dir_state=$?
    if (( runs_dir_state == 2 )); then
        status_item "the runs directory $RUNS_DIR cannot be read, so runs are not known"
        return 2
    fi
    while IFS= read -r record_path; do
        [[ -n $record_path ]] || continue
        run_line=$(live_run_line "$record_path" 1) || continue
        need_mib=$(record_field "$record_path" need_mib) || need_mib=''
        [[ -n $need_mib ]] && run_line+=", needs $need_mib MiB"
        status_item "$run_line"
        found_any=1
    done < <(record_paths)
    if unexplained_text=$(slice_unexplained_run); then
        status_item "$unexplained_text"
        found_any=1
    elif (( $? == 2 )); then
        status_item "$unexplained_text"
        found_any=1
    fi
    (( found_any )) || status_item none
    status_budget
    return 0
}

# status_budget — prints, when a run claims a slot, how much of the budget the
# claims count for and how many of the slots they hold (read_claimed_runs); or
# that one of them is a measurement (an exclusive run), or cannot be counted, so
# that nothing starts beside it; and, of a measurement, whether its checks is
# gone (exclusive_run_is_watched), so that a wait behind it is counted.
# Nothing when no run claims a slot.
status_budget() {
    read_claimed_runs
    (( CLAIMED_RUN_COUNT > 0 )) || return 0
    local slots_held_text="$CLAIMED_RUN_COUNT of $SLOTS slots held"
    if (( CLAIMED_EXCLUSIVE_COUNT > 0 )) && exclusive_run_is_watched; then
        status_item "budget: a measurement has the machine to itself, so nothing starts beside it ($slots_held_text)"
        return 0
    fi
    if (( CLAIMED_EXCLUSIVE_COUNT > 0 )); then
        status_item "budget: a measurement whose checks is gone holds the machine, so nothing starts beside it, and a wait behind it is counted ($slots_held_text)"
        return 0
    fi
    if (( ! CLAIMS_ARE_COUNTABLE )); then
        status_item "budget: a live run's memory cannot be counted, so nothing starts beside it ($CLAIMED_RUN_COUNT of $SLOTS slots held)"
        return 0
    fi
    status_item "budget: $CLAIMED_COST_MIB of $RUNS_BUDGET_MIB MiB counted, $CLAIMED_RUN_COUNT of $SLOTS slots held"
}

# status_head_wait HEAD_TICKET BEHIND_COUNT — prints, for a head of the queue
# that waits on memory or on a run, how long ago it first waited on memory or
# on the budget (its head_waits_since), how many calls are behind it, and
# whether a call that fits may still pass it (for MAX_PASSED_MS from then, and
# only a heavy head). Nothing for a head that waits on anything else, or has
# not said since when: one that has only waited for a slot so far.
status_head_wait() {
    local head_path=$1 behind_count=$2 head_waits_on head_waits_since waited_s passing_text
    head_waits_on=$(ticket_field "$head_path" waits_on)
    [[ $head_waits_on == "$WAITS_ON_MEMORY" || $head_waits_on == "$WAITS_ON_RUN" ]] || return 0
    head_waits_since=$(ticket_field "$head_path" head_waits_since)
    [[ $head_waits_since =~ ^[0-9]+$ ]] || return 0
    waited_s=$(( EPOCHSECONDS - head_waits_since ))
    local max_passed_s=$(( MAX_PASSED_MS / MILLISECONDS_PER_SECOND ))
    if [[ $(ticket_field "$head_path" kind) != "$TICKET_KIND_HEAVY" ]]; then
        passing_text='nothing passes an exclusive call'
    elif (( waited_s < max_passed_s )); then
        passing_text="a call that fits may pass it for another $(window_age_text "$(( max_passed_s - waited_s ))")"
    else
        passing_text='nothing passes it now'
    fi
    status_item "the head first waited on memory or the budget $(window_age_text "$waited_s") ago, with $behind_count behind it; $passing_text"
}

# status_ticket_line POSITION TICKET IS_STALLED — prints one queue line: the
# position, kind, label, pid, need, the reason it waits and for how long, and
# `stalled` for a ticket nobody has touched, which the queue passes over.
status_ticket_line() {
    local position=$1 ticket_path=$2 is_stalled=$3
    local reason since_epoch ticket_line
    reason=$(ticket_field "$ticket_path" reason)
    since_epoch=$(ticket_field "$ticket_path" since)
    ticket_line="$position. $(ticket_field "$ticket_path" kind) '$(ticket_field "$ticket_path" label)'"
    ticket_line+=", pid $(ticket_field "$ticket_path" pid)"
    ticket_line+=", needs $(ticket_field "$ticket_path" need_mib) MiB"
    if [[ -n $reason ]]; then
        ticket_line+=", waiting: $reason"
        [[ $since_epoch =~ ^[0-9]+$ ]] &&
            ticket_line+=" (for $(window_age_text "$(( EPOCHSECONDS - since_epoch ))"))"
    else
        ticket_line+=", no reason recorded yet"
    fi
    (( is_stalled )) && ticket_line+=", stalled: its owner has not touched it, so it is passed over"
    status_item "$ticket_line"
}

# status_queue — prints the queue in admission order (ticket_goes_before): the
# tickets queue_head would consider, then the stalled ones, which it passes
# over; then, for a head stuck on memory or on a run, how long it has waited
# and how many are behind it (status_head_wait).
# `empty` when there is none. A ticket that exists but cannot be read is named,
# never dropped; one gone since the glob is skipped. Reads QUEUE_DIR; touches
# nothing. Returns 2, saying so, when QUEUE_DIR exists and cannot be read.
status_queue() {
    local entry_path entry_name kind_text is_stalled sort_rank queue_dir_state
    local -a unreadable_names=()
    status_dir_state "$QUEUE_DIR"
    queue_dir_state=$?
    if (( queue_dir_state == 2 )); then
        status_item "the queue directory $QUEUE_DIR cannot be read, so the queue is not known"
        return 2
    fi
    local -a ticket_paths=() ticket_ranks=() ticket_arrivals=() ticket_pids=() ticket_stalled_flags=()
    for entry_path in "$QUEUE_DIR"/*; do
        entry_name=${entry_path##*/}
        [[ $entry_name =~ $TICKET_NAME_PATTERN ]] || continue
        # A ticket that went away since the glob is not in the queue; one that
        # is there and cannot be read is reported below.
        [[ -e $entry_path ]] || continue
        if ! kind_text=$(ticket_field "$entry_path" kind); then
            unreadable_names+=("$entry_name")
            continue
        fi
        is_stalled=0
        ticket_is_stalled "$entry_path" && is_stalled=1
        # A stalled ticket sorts after every other: two ranks per kind rank.
        sort_rank=$(( is_stalled * 2 + $(ticket_kind_rank "$kind_text") ))
        ticket_paths+=("$entry_path") ticket_ranks+=("$sort_rank")
        ticket_arrivals+=("${BASH_REMATCH[1]}") ticket_pids+=("${BASH_REMATCH[2]}")
        ticket_stalled_flags+=("$is_stalled")
    done
    if (( ${#ticket_paths[@]} == 0 && ${#unreadable_names[@]} == 0 )); then
        status_item empty
        return 0
    fi
    # Selection by repeated minimum: the queue is a handful of tickets.
    local -a already_listed=()
    local position candidate best_index head_index=''
    for (( position = 1; position <= ${#ticket_paths[@]}; position++ )); do
        best_index=''
        for candidate in "${!ticket_paths[@]}"; do
            [[ -z ${already_listed[candidate]-} ]] || continue
            if [[ -z $best_index ]] ||
               ticket_goes_before "${ticket_ranks[candidate]}" "${ticket_arrivals[candidate]}" \
                   "${ticket_pids[candidate]}" "${ticket_ranks[best_index]}" \
                   "${ticket_arrivals[best_index]}" "${ticket_pids[best_index]}"; then
                best_index=$candidate
            fi
        done
        already_listed[best_index]=1
        (( position == 1 && ! ticket_stalled_flags[best_index] )) && head_index=$best_index
        status_ticket_line "$position" "${ticket_paths[best_index]}" "${ticket_stalled_flags[best_index]}"
    done
    [[ -n $head_index ]] && status_head_wait "${ticket_paths[head_index]}" "$(( ${#ticket_paths[@]} - 1 ))"
    for entry_name in "${unreadable_names[@]}"; do
        status_item "ticket $entry_name cannot be read, so its place in the queue is not known"
    done
    return 0
}

# status_windows — prints what the window registry holds: how many entries (or
# that none is registered, or that the registry cannot be read — never "no
# windows registered" for a registry it could not read), what blocks now, and
# each entry whose directory is gone. Reads WINDOWS_DIR.
status_windows() {
    local registered_count blocking_text missing_dirs_text missing_line
    if registered_count=$(windows_registered_count); then
        if (( registered_count == 0 )); then
            status_item "no windows registered"
        else
            status_item "$registered_count registered in $WINDOWS_DIR"
        fi
    else
        status_item "the registry cannot be read: $WINDOWS_DIR"
    fi
    if blocking_text=$(windows_blocking_reason); then
        status_item "blocking: $blocking_text"
    else
        status_item "nothing blocks"
    fi
    missing_dirs_text=$(windows_missing_dirs)
    while IFS= read -r missing_line; do
        [[ -n $missing_line ]] || continue
        status_item "directory gone, so it protects nothing: $missing_line"
    done <<<"$missing_dirs_text"
}

# status_limit_line NAME EXPECTED EXPECTED_TEXT — prints one line for the slice's
# kernel file NAME: its value against EXPECTED (EXPECTED_TEXT is how systemd
# writes it), `ok` when they are equal and `MISMATCH` when not; a file that
# cannot be read is said, and is not called ok. Returns 1 on a mismatch.
status_limit_line() {
    local limit_name=$1 expected_value=$2 expected_text=$3 actual_value
    if ! { actual_value=$(<"$SLICE_CGROUP_DIR/$limit_name"); } 2>/dev/null; then
        status_item "$limit_name cannot be read in $SLICE_CGROUP_DIR, so it is not verified"
        return 0
    fi
    if [[ $actual_value == "$expected_value" ]]; then
        status_item "$limit_name $actual_value (expected $expected_text) ok"
        return 0
    fi
    status_item "$limit_name $actual_value (expected $expected_text) MISMATCH"
    return 1
}

# status_slice — prints the heavy slice's limits as the kernel has them against
# the expected ones from config.sh. A slice with no cgroup directory is said.
status_slice() {
    if [[ ! -d $SLICE_CGROUP_DIR ]]; then
        status_item "$SLICE_NAME has no cgroup yet: the first contained run makes it ($SLICE_CGROUP_DIR)"
        return 0
    fi
    status_limit_line cpu.weight "$SLICE_CPU_WEIGHT" "$SLICE_CPU_WEIGHT"
    status_limit_line memory.high "$SLICE_MEMORY_HIGH_BYTES" "$SLICE_MEMORY_HIGH_BYTES, $SLICE_MEMORY_HIGH"
    status_limit_line memory.max "$SLICE_MEMORY_MAX_BYTES" "$SLICE_MEMORY_MAX_BYTES, $SLICE_MEMORY_MAX"
    status_limit_line memory.swap.max "$SLICE_MEMORY_SWAP_MAX_BYTES" \
        "$SLICE_MEMORY_SWAP_MAX_BYTES, $SLICE_MEMORY_SWAP_MAX"
    return 0
}

# status_memory — prints MemAvailable against the floor, and whether it is below.
status_memory() {
    local available_mib
    if ! available_mib=$(memory_available_mib); then
        status_item "MemAvailable cannot be read from $MEMINFO_PATH; the floor is $MIN_AVAILABLE_MIB MiB"
        return 0
    fi
    if (( available_mib < MIN_AVAILABLE_MIB )); then
        status_item "MemAvailable $available_mib MiB, floor $MIN_AVAILABLE_MIB MiB: below it, nothing is admitted"
    else
        status_item "MemAvailable $available_mib MiB, floor $MIN_AVAILABLE_MIB MiB"
    fi
}

# status_print — prints the whole status on stdout and returns 0. Returns 2
# when the runtime directory exists and cannot be read (it then says so, and
# still prints the sections that do not need it). Read-only: see the header.
status_print() {
    local exit_status=0 runtime_state
    status_runtime_dir_state
    runtime_state=$?
    status_heading "live runs"
    case $runtime_state in
        0) status_live_runs || exit_status=$STATUS_EXIT_UNREADABLE ;;
        1) status_item "none: idle, no runtime directory yet (${RUNTIME_DIR:-XDG_RUNTIME_DIR is not set})" ;;
        *)
            status_item "the runtime directory $RUNTIME_DIR cannot be read, so runs are not known"
            exit_status=$STATUS_EXIT_UNREADABLE
            ;;
    esac
    status_heading "queue, in admission order"
    case $runtime_state in
        0) status_queue || exit_status=$STATUS_EXIT_UNREADABLE ;;
        1) status_item "empty: idle" ;;
        *) status_item "the runtime directory $RUNTIME_DIR cannot be read, so the queue is not known" ;;
    esac
    status_heading "windows and holds"
    status_windows
    status_heading "slice $SLICE_NAME"
    status_slice
    status_heading "memory"
    status_memory
    return "$exit_status"
}
