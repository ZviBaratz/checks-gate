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
# Two heavy runs share the slice, and both limits. When both are starved, the
# one admitted later is stopped first: the time a run has starved counts
# towards its stop (STARVED_DUE_MS) only while no run admitted after it is
# stalled too (later_run_is_stalled). Meanwhile that time is held, not lost: a
# later run that stalls now and then must not spare the earlier one for good.
# Stopping the later one gives the earlier one its memory back. Only a later
# run whose own checks is alive spares: nobody else would stop it.
#
# Doubt is never starvation: a file that cannot be read or parsed, or a limit
# of `max`, makes a poll that is not starved, and prints nothing, since it would
# repeat at every poll. The run limit still bounds such a run.
#
# Reads from config.sh: SLICE_CGROUP_DIR, STARVED_AT_LIMIT_PERCENT and
# STARVED_MIN_FULL_PRESSURE_PERCENT; POLL_ELAPSED_MS, milliseconds_as_seconds
# and milliseconds_as_age from timer.sh; BYTES_PER_MIB from in-scope.sh;
# recorded_left_folders_text from left-in-memory.sh; record_paths, record_field,
# pid_lives_with_start, cgroup_populated_state and CGROUP_EVENTS_FILE from
# records.sh. Sets STARVED_MS, how long the run has
# starved without a break; STARVED_DUE_MS, how much of that counts towards
# stopping it; LONGEST_STARVED_MS, its longest starved stretch; and the
# STARVED_* readings of the last poll. For the journal alone, and deciding
# nothing: STARVED_TOTAL_MS, all the time the run has starved;
# STARVED_BREAK_COUNT, how often that time was broken; and
# STARVED_BREAKS_BY_SIGN, how often each sign was missing from a poll that broke
# it.

readonly MEMORY_PRESSURE_FILE=memory.pressure
readonly WHOLE_PERCENT=100
readonly HUNDREDTHS_PER_PERCENT=100
# checks' status for a run it stopped as starved: beside timeout(1)'s 124, and
# not one that timeout, xargs, env or the shell gives a meaning of its own.
# shellcheck disable=SC2034  # read by contained.sh
readonly STARVED_STATUS=122
# What a poll that is not starved can lack: one of the three signs, or a file
# that says whether one holds. In the order the journal names them.
readonly STARVED_SIGN_MEMORY=memory
readonly STARVED_SIGN_SWAP=swap
readonly STARVED_SIGN_STALL=stall
readonly STARVED_SIGN_UNREAD=unread
readonly -a STARVED_SIGNS=("$STARVED_SIGN_MEMORY" "$STARVED_SIGN_SWAP" "$STARVED_SIGN_STALL" "$STARVED_SIGN_UNREAD")
# Keyed by STARVED_SIGNS. Declared here, as a name first used as `name[key]`
# would be an array indexed by number.
declare -A STARVED_MISSED_SIGNS=() STARVED_BREAKS_BY_SIGN=()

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

# read_other_runs_swap_bytes VARIABLE SCOPE_DIR — sets VARIABLE to the swap the
# other live runs in the slice hold: the memory.swap.current of every populated
# cgroup directly inside SLICE_CGROUP_DIR but SCOPE_DIR, 0 when there is none.
# Returns 1, leaving VARIABLE empty, when such a cgroup's state or swap cannot
# be read.
read_other_runs_swap_bytes() {
    local swap_variable_name=$1 own_scope_dir=$2 child_events_path child_dir child_swap_bytes
    local other_runs_swap_bytes=0
    printf -v "$swap_variable_name" '%s' ''
    for child_events_path in "$SLICE_CGROUP_DIR"/*/"$CGROUP_EVENTS_FILE"; do
        [[ -e $child_events_path ]] || continue
        child_dir=${child_events_path%/*}
        [[ $child_dir == "$own_scope_dir" ]] && continue
        cgroup_populated_state "$child_events_path"
        case $? in
            1) continue ;;
            2) return 1 ;;
        esac
        read_byte_count child_swap_bytes "$child_dir/memory.swap.current" || return 1
        other_runs_swap_bytes=$(( other_runs_swap_bytes + child_swap_bytes ))
    done
    printf -v "$swap_variable_name" '%s' "$other_runs_swap_bytes"
}

# note_missed_slice_sign SIGN USED_VARIABLE USED_FILE LIMIT_VARIABLE LIMIT_FILE —
# reads the slice's USED_FILE and LIMIT_FILE into the two variables, and marks in
# STARVED_MISSED_SIGNS SIGN when the first is not at the limit the second holds,
# or STARVED_SIGN_UNREAD when either cannot be read.
note_missed_slice_sign() {
    local sign=$1 used_variable_name=$2 limit_variable_name=$4
    if ! read_byte_count "$used_variable_name" "$SLICE_CGROUP_DIR/$3" ||
       ! read_byte_count "$limit_variable_name" "$SLICE_CGROUP_DIR/$5"; then
        STARVED_MISSED_SIGNS[$STARVED_SIGN_UNREAD]=1
    elif ! is_at_limit "${!used_variable_name}" "${!limit_variable_name}"; then
        STARVED_MISSED_SIGNS[$sign]=1
    fi
}

# run_is_starved SCOPE_DIR — succeeds when the heavy run in SCOPE_DIR is starved
# of memory now, by the three signs above, with the readings that say so in
# STARVED_MEMORY_BYTES, STARVED_MEMORY_LIMIT_BYTES, STARVED_SWAP_BYTES,
# STARVED_SWAP_LIMIT_BYTES and STARVED_FULL_AVG60; in STARVED_OWN_SWAP_BYTES
# how much of that swap is the run's own, and in STARVED_OTHER_RUNS_SWAP_BYTES
# how much the other live runs hold (read_other_runs_swap_bytes), each empty
# when it cannot be read: they are told to the caller, and decide nothing.
# Otherwise fails, with each of STARVED_SIGNS that was missing a key of
# STARVED_MISSED_SIGNS: all three are read at every poll, so that a poll which
# missed two names both. Prints nothing.
run_is_starved() {
    local scope_dir=$1
    STARVED_MISSED_SIGNS=()
    note_missed_slice_sign "$STARVED_SIGN_MEMORY" STARVED_MEMORY_BYTES memory.current \
        STARVED_MEMORY_LIMIT_BYTES memory.high
    note_missed_slice_sign "$STARVED_SIGN_SWAP" STARVED_SWAP_BYTES memory.swap.current \
        STARVED_SWAP_LIMIT_BYTES memory.swap.max
    if ! read_full_stall "$scope_dir"; then
        STARVED_MISSED_SIGNS[$STARVED_SIGN_UNREAD]=1
    elif (( STARVED_FULL_AVG60_HUNDREDTHS < STARVED_MIN_FULL_PRESSURE_PERCENT * HUNDREDTHS_PER_PERCENT )); then
        STARVED_MISSED_SIGNS[$STARVED_SIGN_STALL]=1
    fi
    (( ${#STARVED_MISSED_SIGNS[@]} == 0 )) || return 1
    read_byte_count STARVED_OWN_SWAP_BYTES "$scope_dir/memory.swap.current" || STARVED_OWN_SWAP_BYTES=''
    read_other_runs_swap_bytes STARVED_OTHER_RUNS_SWAP_BYTES "$scope_dir"
    return 0
}

# reset_starved_time — starts the count for a new run.
reset_starved_time() {
    STARVED_MS=0 STARVED_DUE_MS=0 LONGEST_STARVED_MS=0
    STARVED_TOTAL_MS=0 STARVED_BREAK_COUNT=0 STARVED_BREAKS_BY_SIGN=()
}

# count_starved_break — counts the poll that just found the run not starved, after
# one that did, as a break of its starved time: once in STARVED_BREAK_COUNT, and
# once in STARVED_BREAKS_BY_SIGN for each sign it missed (STARVED_MISSED_SIGNS).
count_starved_break() {
    local missed_sign
    STARVED_BREAK_COUNT=$(( STARVED_BREAK_COUNT + 1 ))
    for missed_sign in "${!STARVED_MISSED_SIGNS[@]}"; do
        STARVED_BREAKS_BY_SIGN[$missed_sign]=$(( ${STARVED_BREAKS_BY_SIGN[$missed_sign]:-0} + 1 ))
    done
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
# RECORD's has its own checks alive and its own tasks stalled on memory too,
# by the third sign (the first two are the slice's, and so the same for both):
# that run is the one to stop, and its checks will. Fails, without a RECORD,
# when there is none such: a later run whose checks was killed has nobody to
# stop it, and one whose memory.pressure cannot be read is in doubt, and
# neither spares this one. Leaves this run's own STARVED_FULL_AVG60 readings
# as they were.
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
        pid_lives_with_start "$(record_field "$record_path" outer_pid)" \
            "$(record_field "$record_path" outer_start)" || continue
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
# (POLL_ELAPSED_MS): adds it to STARVED_MS and STARVED_TOTAL_MS when the run in
# SCOPE_DIR is starved, else sets STARVED_MS back to 0, which is a break when it
# held anything (count_starved_break). Keeps the longest stretch in
# LONGEST_STARVED_MS. STARVED_DUE_MS, what the run is stopped on, goes back to
# 0 with STARVED_MS, and grows with it only in a poll in which no run admitted
# after RECORD's is stalled too (later_run_is_stalled): in one where such a run
# is, it stays as it was.
count_starved_poll() {
    if ! run_is_starved "$1"; then
        (( STARVED_MS > 0 )) && count_starved_break
        STARVED_MS=0 STARVED_DUE_MS=0
        return 0
    fi
    STARVED_MS=$(( STARVED_MS + POLL_ELAPSED_MS ))
    STARVED_TOTAL_MS=$(( STARVED_TOTAL_MS + POLL_ELAPSED_MS ))
    if (( STARVED_MS > LONGEST_STARVED_MS )); then
        LONGEST_STARVED_MS=$STARVED_MS
    fi
    later_run_is_stalled "${2-}" && return 0
    STARVED_DUE_MS=$(( STARVED_DUE_MS + POLL_ELAPSED_MS ))
}

# starved_time_text — prints, for the end event's detail, how long the run
# starved and what broke that time; nothing when it never starved:
#   starved_s=N         its longest starved stretch, in seconds: what
#                       MAX_STARVED_S is to be tuned from;
#   starved_total_s=N   every starved stretch together;
#   starved_breaks=N    how often a stretch ended while the run went on;
#   breaks_SIGN=N       for each of STARVED_SIGNS that was missing from a poll
#                       that broke one, how many it was missing from. A poll that
#                       missed two counts under both, so these can add up to more
#                       than starved_breaks.
starved_time_text() {
    local longest_seconds total_seconds sign sign_break_count
    (( LONGEST_STARVED_MS > 0 )) || return 0
    milliseconds_as_seconds longest_seconds "$LONGEST_STARVED_MS"
    milliseconds_as_seconds total_seconds "$STARVED_TOTAL_MS"
    printf 'starved_s=%s starved_total_s=%s starved_breaks=%s' \
        "$longest_seconds" "$total_seconds" "$STARVED_BREAK_COUNT"
    for sign in "${STARVED_SIGNS[@]}"; do
        sign_break_count=${STARVED_BREAKS_BY_SIGN[$sign]:-0}
        (( sign_break_count > 0 )) && printf ' breaks_%s=%s' "$sign" "$sign_break_count"
    done
    return 0
}

# starved_readings_text — prints the last starved poll's readings, for the
# detail of a run stopped as starved.
starved_readings_text() {
    printf 'memory.current=%s memory.high=%s memory.swap.current=%s memory.swap.max=%s run_swap=%s full_avg60=%s' \
        "$STARVED_MEMORY_BYTES" "$STARVED_MEMORY_LIMIT_BYTES" \
        "$STARVED_SWAP_BYTES" "$STARVED_SWAP_LIMIT_BYTES" "${STARVED_OWN_SWAP_BYTES:-unreadable}" \
        "$STARVED_FULL_AVG60"
    # Only beside another live run: alone, the detail is as it was.
    if [[ ${STARVED_OTHER_RUNS_SWAP_BYTES-0} != 0 ]]; then
        printf ' other_runs_swap=%s' "${STARVED_OTHER_RUNS_SWAP_BYTES:-unreadable}"
    fi
}

# starved_outlook_text — prints what the caller of a run stopped as starved can
# change, from whose swap it was that ran out. Most of it the run's own, or its
# own share unknown: do less at once. Most of it not its own: the other live
# runs hold at least as much of the rest as ended runs left, and the run may
# well pass once they have ended; or their share cannot be read, and the line
# blames nobody; or ended runs left most of the rest, a smaller run would
# starve too, and the line names the folders they are recorded to have left
# (recorded_left_folders_text).
starved_outlook_text() {
    local rerun_starves='rerun as it is, it would likely starve again'
    local left_folders_text other_runs_swap_bytes=${STARVED_OTHER_RUNS_SWAP_BYTES-0}
    if [[ -z $STARVED_OWN_SWAP_BYTES ]] || (( STARVED_OWN_SWAP_BYTES * 2 >= STARVED_SWAP_BYTES )); then
        printf '%s: give it less to do at once, such as fewer parallel jobs' "$rerun_starves"
        return 0
    fi
    if [[ -z $other_runs_swap_bytes ]]; then
        printf 'most of that swap is not this run'"'"'s own, and how much of it another live run holds cannot be read: rerun it once that run has ended'
        return 0
    fi
    local left_swap_bytes=$(( STARVED_SWAP_BYTES - STARVED_OWN_SWAP_BYTES - other_runs_swap_bytes ))
    if (( other_runs_swap_bytes > 0 && other_runs_swap_bytes >= left_swap_bytes )); then
        printf 'most of that swap is not this run'"'"'s own, and a run still live beside it holds %s MiB of it: rerun it once that run has ended' \
            "$(( other_runs_swap_bytes / BYTES_PER_MIB ))"
        return 0
    fi
    left_folders_text=$(recorded_left_folders_text)
    printf '%s: most of that swap was left by runs that have ended, such as files in a /tmp held in memory: clear that first%s' \
        "$rerun_starves" "${left_folders_text:+: $left_folders_text}"
}

# starved_run_line — prints, on stderr, the line for a run stopped as starved:
# for how long, what was read (how much of the swap is the run's own, and how
# much another live run's), and what its caller can change
# (starved_outlook_text).
starved_run_line() {
    local starved_age memory_text swap_text other_runs_swap_bytes=${STARVED_OTHER_RUNS_SWAP_BYTES-0}
    starved_age=$(milliseconds_as_age "$STARVED_MS")
    memory_text="$(( STARVED_MEMORY_BYTES / BYTES_PER_MIB )) of $(( STARVED_MEMORY_LIMIT_BYTES / BYTES_PER_MIB )) MiB"
    swap_text="$(( STARVED_SWAP_BYTES / BYTES_PER_MIB )) of $(( STARVED_SWAP_LIMIT_BYTES / BYTES_PER_MIB )) MiB"
    if [[ -n $STARVED_OWN_SWAP_BYTES ]]; then
        swap_text+=", $(( STARVED_OWN_SWAP_BYTES / BYTES_PER_MIB )) of it this run's own"
    fi
    if [[ -n $other_runs_swap_bytes ]] && (( other_runs_swap_bytes > 0 )); then
        swap_text+=", $(( other_runs_swap_bytes / BYTES_PER_MIB )) another live run's"
    fi
    printf 'checks: %s — stopped: starved of memory for %s at the limits of %s (memory %s; swap %s; stalled %s%% of the last minute); %s\n' \
        "$RUN_LABEL" "$starved_age" "$SLICE_NAME" "$memory_text" "$swap_text" "$STARVED_FULL_AVG60" \
        "$(starved_outlook_text)" >&2
}
