# shellcheck shell=bash
#
# lib/starvation.sh — telling a heavy run that is starved of memory from one
# that is only large (docs/design.md, "A starved run"), so that contained.sh
# can stop it instead of letting it hold the slot until the run limit.
#
# Between MemoryHigh and MemoryMax the kernel throttles a run instead of
# killing it. While swap takes its cold pages it still gets on; once the swap
# allowance is used up too, it can neither grow nor make room, and crawls. A
# poll finds a run starved when all three hold:
#
#   * the slice is at its memory.high;
#   * the slice is at its memory.swap.max. Both limits are the slice's, so what
#     earlier runs left charged to it counts against this one;
#   * the run's own tasks were all stalled on memory for a share of the last
#     minute (`full avg60` in its scope's memory.pressure). Without this, a run
#     that filled both and then got on with its work would be stopped.
#
# These are levels, not the kernel's event counters: once swap is used up the
# kernel stops trying it, and memory.swap.events' `max` can stand still for as
# long as the run starves (measured 2026-12-12).
#
# A machine whose swap is missing, or fills before the slice's allowance is used,
# never shows the second sign: such a run is not told apart, and holds the slot
# until the run limit.
#
# Two heavy runs share the slice, and both limits. When both are starved, only
# the one admitted later is stopped: the time a run has starved counts towards
# its stop (STARVED_DUE_MS) only while no run admitted after it is stalled too
# (later_run_is_stalled). Stopping the later one gives the earlier one its
# memory back, and its time towards a stop starts again.
#
# Doubt is never starvation: a file that cannot be read or parsed, or a limit
# of `max`, makes a poll that is not starved, and prints nothing, since it would
# repeat at every poll. The run limit still bounds such a run.
#
# Reads from config.sh: SLICE_CGROUP_DIR, STARVED_AT_LIMIT_PERCENT and
# STARVED_MIN_FULL_PRESSURE_PERCENT; POLL_ELAPSED_MS, milliseconds_as_seconds
# and milliseconds_as_age from timer.sh; BYTES_PER_MIB from in-scope.sh;
# recorded_left_folders_text from left-in-memory.sh; record_paths, record_field
# and record_is_claim from records.sh. Sets STARVED_MS, how long the run has
# starved without a break; STARVED_DUE_MS, how much of that counts towards
# stopping it; LONGEST_STARVED_MS, its longest starved stretch; and the
# STARVED_* readings of the last poll.

readonly MEMORY_PRESSURE_FILE=memory.pressure
readonly WHOLE_PERCENT=100
readonly HUNDREDTHS_PER_PERCENT=100
# checks' status for a run it stopped as starved: beside timeout(1)'s 124, and
# not one that timeout, xargs, env or the shell gives a meaning of its own.
# shellcheck disable=SC2034  # read by contained.sh
readonly STARVED_STATUS=122

# read_byte_count VARIABLE FILE — sets VARIABLE to the whole number FILE's first
# line holds. Returns 1, printing nothing, when FILE cannot be read or holds
# anything else (a limit that is not set reads `max`).
read_byte_count() {
    local count_variable_name=$1 count_path=$2 count_text=''
    { IFS= read -r count_text <"$count_path"; } 2>/dev/null
    [[ $count_text =~ ^[0-9]+$ ]] || return 1
    printf -v "$count_variable_name" '%s' "$count_text"
}

# is_at_limit USED LIMIT — succeeds when USED is at least
# STARVED_AT_LIMIT_PERCENT of LIMIT. A slice held at a limit does not sit on it
# to the byte: reclaim and the kernel's batched charges keep it just beside it.
is_at_limit() {
    (( $1 * WHOLE_PERCENT >= $2 * STARVED_AT_LIMIT_PERCENT ))
}

# read_full_stall SCOPE_DIR — sets STARVED_FULL_AVG60 to the `full avg60` of
# SCOPE_DIR's memory.pressure as the kernel prints it (12.71), and
# STARVED_FULL_AVG60_HUNDREDTHS to it in hundredths of a percent (1271).
# Returns 1, printing nothing, when it cannot be read.
read_full_stall() {
    local pressure_path="$1/$MEMORY_PRESSURE_FILE" stall_kind averages
    {
        while read -r stall_kind averages; do
            if [[ $stall_kind == full && $averages =~ (^| )avg60=([0-9]+)\.([0-9]{2})( |$) ]]; then
                STARVED_FULL_AVG60="${BASH_REMATCH[2]}.${BASH_REMATCH[3]}"
                STARVED_FULL_AVG60_HUNDREDTHS=$(( 10#${BASH_REMATCH[2]}${BASH_REMATCH[3]} ))
                return 0
            fi
        done <"$pressure_path"
    } 2>/dev/null
    return 1
}

# run_is_starved SCOPE_DIR — succeeds when the heavy run in SCOPE_DIR is starved
# of memory now, by the three signs above, with the readings that say so in
# STARVED_MEMORY_BYTES, STARVED_MEMORY_LIMIT_BYTES, STARVED_SWAP_BYTES,
# STARVED_SWAP_LIMIT_BYTES and STARVED_FULL_AVG60; and in STARVED_OWN_SWAP_BYTES
# how much of that swap is the run's own, empty when that cannot be read: it is
# told to the caller, and decides nothing. Prints nothing.
run_is_starved() {
    local scope_dir=$1
    read_byte_count STARVED_MEMORY_BYTES "$SLICE_CGROUP_DIR/memory.current" || return 1
    read_byte_count STARVED_MEMORY_LIMIT_BYTES "$SLICE_CGROUP_DIR/memory.high" || return 1
    is_at_limit "$STARVED_MEMORY_BYTES" "$STARVED_MEMORY_LIMIT_BYTES" || return 1
    read_byte_count STARVED_SWAP_BYTES "$SLICE_CGROUP_DIR/memory.swap.current" || return 1
    read_byte_count STARVED_SWAP_LIMIT_BYTES "$SLICE_CGROUP_DIR/memory.swap.max" || return 1
    is_at_limit "$STARVED_SWAP_BYTES" "$STARVED_SWAP_LIMIT_BYTES" || return 1
    read_full_stall "$scope_dir" || return 1
    read_byte_count STARVED_OWN_SWAP_BYTES "$scope_dir/memory.swap.current" || STARVED_OWN_SWAP_BYTES=''
    (( STARVED_FULL_AVG60_HUNDREDTHS >= STARVED_MIN_FULL_PRESSURE_PERCENT * HUNDREDTHS_PER_PERCENT ))
}

# reset_starved_time — starts the count for a new run.
reset_starved_time() {
    STARVED_MS=0 STARVED_DUE_MS=0 LONGEST_STARVED_MS=0
}

# run_was_admitted_later STARTED_AT NAME OTHER_STARTED_AT OTHER_NAME — succeeds
# when the run of the first pair was admitted after the run of the second: a
# later started_at, or the same second and a record name that sorts after. The
# order is total, so of two runs exactly one is the later.
run_was_admitted_later() {
    [[ $1 =~ ^[0-9]+$ && $3 =~ ^[0-9]+$ ]] || return 1
    (( $1 > $3 )) && return 0
    (( $1 < $3 )) && return 1
    [[ $2 > $4 ]]
}

# later_run_is_stalled RECORD — succeeds when a heavy run admitted after
# RECORD's claims a slot and its own tasks are stalled on memory too, by the
# third sign (the first two are the slice's, and so the same for both): that
# run is the one to stop. Fails, without a RECORD, when there is none such, or
# when its memory.pressure cannot be read: doubt about another run never
# spares this one. Leaves this run's own STARVED_FULL_AVG60 readings as they
# were.
later_run_is_stalled() {
    local own_record=${1-} record_path other_scope_dir found_later_stalled_run=1
    local own_full_avg60=${STARVED_FULL_AVG60-} own_full_avg60_hundredths=${STARVED_FULL_AVG60_HUNDREDTHS-}
    [[ -n $own_record ]] || return 1
    local own_started_at
    own_started_at=$(record_field "$own_record" started_at)
    while IFS= read -r record_path; do
        [[ -n $record_path && $record_path != "$own_record" && -r $record_path ]] || continue
        [[ $(record_field "$record_path" kind) == "$TICKET_KIND_HEAVY" ]] || continue
        run_was_admitted_later "$(record_field "$record_path" started_at)" "${record_path##*/}" \
            "$own_started_at" "${own_record##*/}" || continue
        record_is_claim "$record_path" || continue
        other_scope_dir=$(record_field "$record_path" scope_dir)
        read_full_stall "$other_scope_dir" || continue
        if (( STARVED_FULL_AVG60_HUNDREDTHS >= STARVED_MIN_FULL_PRESSURE_PERCENT * HUNDREDTHS_PER_PERCENT )); then
            found_later_stalled_run=0
            break
        fi
    done < <(record_paths)
    STARVED_FULL_AVG60=$own_full_avg60 STARVED_FULL_AVG60_HUNDREDTHS=$own_full_avg60_hundredths
    return "$found_later_stalled_run"
}

# count_starved_poll SCOPE_DIR [RECORD] — counts the poll that just ended
# (POLL_ELAPSED_MS): adds it to STARVED_MS when the run in SCOPE_DIR is starved,
# else sets STARVED_MS back to 0. Keeps the longest stretch in
# LONGEST_STARVED_MS. STARVED_DUE_MS, what the run is stopped on, grows with
# STARVED_MS only while no run admitted after RECORD's is stalled too
# (later_run_is_stalled), and goes back to 0 while one is.
count_starved_poll() {
    if ! run_is_starved "$1"; then
        STARVED_MS=0 STARVED_DUE_MS=0
        return 0
    fi
    STARVED_MS=$(( STARVED_MS + POLL_ELAPSED_MS ))
    if (( STARVED_MS > LONGEST_STARVED_MS )); then
        LONGEST_STARVED_MS=$STARVED_MS
    fi
    if later_run_is_stalled "${2-}"; then
        STARVED_DUE_MS=0
    else
        STARVED_DUE_MS=$(( STARVED_DUE_MS + POLL_ELAPSED_MS ))
    fi
}

# longest_starved_text — prints `starved_s=N`, the run's longest starved stretch
# in seconds, for its end event's detail; nothing when it never starved. It is
# what MAX_STARVED_S is to be tuned from.
longest_starved_text() {
    local starved_seconds
    (( LONGEST_STARVED_MS > 0 )) || return 0
    milliseconds_as_seconds starved_seconds "$LONGEST_STARVED_MS"
    printf 'starved_s=%s' "$starved_seconds"
}

# starved_readings_text — prints the last starved poll's readings, for the
# detail of a run stopped as starved.
starved_readings_text() {
    printf 'memory.current=%s memory.high=%s memory.swap.current=%s memory.swap.max=%s run_swap=%s full_avg60=%s' \
        "$STARVED_MEMORY_BYTES" "$STARVED_MEMORY_LIMIT_BYTES" \
        "$STARVED_SWAP_BYTES" "$STARVED_SWAP_LIMIT_BYTES" "${STARVED_OWN_SWAP_BYTES:-unreadable}" \
        "$STARVED_FULL_AVG60"
}

# starved_run_line — prints, on stderr, the line for a run stopped as starved:
# for how long, what was read, and what its caller can change. That is how much
# the run does at once, unless most of the swap used up is not the run's own:
# then runs that have ended left it there, a smaller run would starve too, and
# the line names the folders they are recorded to have left
# (recorded_left_folders_text).
starved_run_line() {
    local starved_age memory_text swap_text left_folders_text
    local advice='give it less to do at once, such as fewer parallel jobs'
    starved_age=$(milliseconds_as_age "$STARVED_MS")
    memory_text="$(( STARVED_MEMORY_BYTES / BYTES_PER_MIB )) of $(( STARVED_MEMORY_LIMIT_BYTES / BYTES_PER_MIB )) MiB"
    swap_text="$(( STARVED_SWAP_BYTES / BYTES_PER_MIB )) of $(( STARVED_SWAP_LIMIT_BYTES / BYTES_PER_MIB )) MiB"
    if [[ -n $STARVED_OWN_SWAP_BYTES ]]; then
        swap_text+=", $(( STARVED_OWN_SWAP_BYTES / BYTES_PER_MIB )) of it this run's own"
        if (( STARVED_OWN_SWAP_BYTES * 2 < STARVED_SWAP_BYTES )); then
            advice='most of that swap was left by runs that have ended, such as files in a /tmp held in memory: clear that first'
            left_folders_text=$(recorded_left_folders_text)
            advice+="${left_folders_text:+: $left_folders_text}"
        fi
    fi
    printf 'checks: %s — stopped: starved of memory for %s at the limits of %s (memory %s; swap %s; stalled %s%% of the last minute); rerun as it is, it would likely starve again: %s\n' \
        "$RUN_LABEL" "$starved_age" "$SLICE_NAME" "$memory_text" "$swap_text" "$STARVED_FULL_AVG60" "$advice" >&2
}
