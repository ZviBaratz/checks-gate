# shellcheck shell=bash
#
# lib/queue.sh — the ticket queue of `checks` (docs/design.md, "Admission:
# a queue, then two slots"). A caller that wants to run takes a ticket, a small
# file in QUEUE_DIR named <arrival-µs>-<pid>, and only the ticket at the head
# may try for a slot, or one that may pass it for a while (admission.sh). The
# head is an exclusive ticket before any heavy one,
# then the lowest arrival, then the lowest pid, so the order is total. Reads
# QUEUE_DIR and STALLED_AFTER_MS from checks_load_settings.
#
# A ticket is key=value lines: format (TICKET_FORMAT), pid, start_time (field 22
# of /proc/PID/stat, so a reused pid is told from its predecessor), kind (heavy
# or exclusive), label, need_mib, reason, waits_on (a WAITS_ON_* word: what the
# reason comes to, for a reader), since (epoch seconds the current reason
# began) and head_waits_since (epoch seconds at which the ticket, at the head of
# the queue, first waited on memory or on the budget; empty until then: a run
# that fits may start ahead of such a head for MAX_PASSED_S from it,
# admission.sh).
# Its mtime is the owner's heartbeat: a ticket nobody touches is "stalled" and
# passed over.
#
# Other programs read these files: the keys, the file's name and the order are a
# documented format (docs/guide.md, "Reading the gate's state"). Within one
# format a key may be added; none goes or changes its meaning.

readonly TICKET_NAME_PATTERN='^([0-9]+)-([0-9]+)$'
readonly TICKET_KIND_HEAVY=heavy
readonly TICKET_KIND_EXCLUSIVE=exclusive
readonly TICKET_FORMAT=1
# What a ticket waits on: the condition of admission.sh that does not hold.
# `unknown` is a ticket not looked at yet, or a slot lock that cannot be used.
# shellcheck disable=SC2034  # the words admission.sh uses
readonly WAITS_ON_TURN=turn WAITS_ON_RUN=run WAITS_ON_MEMORY=memory WAITS_ON_WINDOW=window
readonly WAITS_ON_UNKNOWN=unknown
# After the last ')' of /proc/PID/stat the fields restart at field 3 (the
# state), so field 22, the start time, is the 20th of them (index 19), and
# field 4, the parent's pid, the 2nd (index 1).
readonly START_TIME_INDEX_AFTER_COMM=19
readonly PARENT_PID_INDEX_AFTER_COMM=1

# read_pid_stat_field VARIABLE PID INDEX — sets VARIABLE to the field of
# /proc/PID/stat at INDEX, counted from the state (field 3) as 0: the stat is
# parsed after the last ')' because a comm may hold spaces and parentheses.
# Returns 1, leaving VARIABLE empty, when the process is gone, its stat cannot
# be read or parsed, or the field is not a whole number. It forks nothing, so
# the waiters' poll loops call it once per ticket (pid_stat_field prints).
read_pid_stat_field() {
    local stat_field_variable=$1 stat_field_index=$3 stat_line='' stat_tail stat_field_value
    local -a stat_fields_after_comm
    printf -v "$stat_field_variable" '%s' ''
    # The braces carry the redirect: bash's own "No such file" for a gone pid
    # would otherwise print, and a gone pid is an answer, not a fault. -d ''
    # reads the whole stat, not its first line, since a comm may hold a
    # newline; it returns 1 at the end of the file, so an empty read is the
    # failure.
    { IFS= read -r -d '' stat_line <"/proc/$2/stat"; } 2>/dev/null
    [[ -n $stat_line ]] || return 1
    stat_tail=${stat_line##*) }
    [[ $stat_tail != "$stat_line" ]] || return 1
    read -r -a stat_fields_after_comm <<<"$stat_tail"
    stat_field_value=${stat_fields_after_comm[$stat_field_index]-}
    [[ $stat_field_value =~ ^[0-9]+$ ]] || return 1
    printf -v "$stat_field_variable" '%s' "$stat_field_value"
}

# pid_stat_field PID INDEX — prints what read_pid_stat_field sets; returns 1,
# printing nothing, where it does.
pid_stat_field() {
    local pid_stat_field_value
    read_pid_stat_field pid_stat_field_value "$1" "$2" || return 1
    printf '%s' "$pid_stat_field_value"
}

# read_pid_start_time VARIABLE PID — sets VARIABLE to the start time of PID,
# field 22 of its /proc/PID/stat; returns 1 as read_pid_stat_field does.
read_pid_start_time() {
    read_pid_stat_field "$1" "$2" "$START_TIME_INDEX_AFTER_COMM"
}

# pid_start_time PID — prints the start time of PID, field 22 of its
# /proc/PID/stat; returns 1, printing nothing, as pid_stat_field does.
pid_start_time() {
    pid_stat_field "$1" "$START_TIME_INDEX_AFTER_COMM"
}

# pid_parent_pid PID — prints the pid of PID's parent, field 4 of its
# /proc/PID/stat; returns 1, printing nothing, as pid_stat_field does.
pid_parent_pid() {
    pid_stat_field "$1" "$PARENT_PID_INDEX_AFTER_COMM"
}

# ticket_field TICKET KEY — prints the value of KEY in TICKET (everything after
# the first '='); nothing when the key is absent. Returns 1 when TICKET cannot
# be read.
ticket_field() {
    local ticket_line
    [[ -r $1 ]] || return 1
    while IFS= read -r ticket_line; do
        if [[ ${ticket_line%%=*} == "$2" ]]; then
            printf '%s' "${ticket_line#*=}"
            return 0
        fi
    done <"$1"
    return 0
}

# read_ticket_identity TICKET — reads TICKET once and sets TICKET_PID,
# TICKET_START_TIME and TICKET_KIND to its pid, start_time and kind, each from
# the first line with that key as ticket_field reads it (empty when absent).
# It forks nothing: the waiters' poll loops read every ticket, every poll, and
# three ticket_field substitutions cost three forks per ticket. Its callers
# declare the three local, so they end with the call that read them. Returns 1,
# leaving all three empty, when TICKET cannot be read.
read_ticket_identity() {
    local identity_line identity_key has_pid=0 has_start_time=0 has_kind=0
    TICKET_PID='' TICKET_START_TIME='' TICKET_KIND=''
    [[ -r $1 ]] || return 1
    # The braces carry the redirect: a ticket removed between the test and the
    # open fails the loop (1) quietly, and is unreadable rather than empty.
    {
        while IFS= read -r identity_line; do
            identity_key=${identity_line%%=*}
            case $identity_key in
                pid)
                    (( has_pid )) || TICKET_PID=${identity_line#*=}
                    has_pid=1 ;;
                start_time)
                    (( has_start_time )) || TICKET_START_TIME=${identity_line#*=}
                    has_start_time=1 ;;
                kind)
                    (( has_kind )) || TICKET_KIND=${identity_line#*=}
                    has_kind=1 ;;
            esac
        done <"$1"
    } 2>/dev/null || { TICKET_PID='' TICKET_START_TIME='' TICKET_KIND=''; return 1; }
    return 0
}

# write_ticket_file TICKET PID START_TIME KIND LABEL NEED_MIB REASON SINCE
# WAITS_ON [HEAD_WAITS_SINCE] — writes the ticket's lines to
# QUEUE_DIR/.tmp-<this pid> and renames that into place, so a reader sees all
# of a ticket or none. A newline in the label or reason becomes a space.
# Returns 1, saying why, when it cannot write.
write_ticket_file() {
    local ticket_path=$1 label=${5//$'\n'/ } reason=${7//$'\n'/ } head_waits_since=${10-}
    local half_written_path="$QUEUE_DIR/.tmp-$$"
    local -a ticket_lines=("format=$TICKET_FORMAT" "pid=$2" "start_time=$3" "kind=$4" "label=$label"
                           "need_mib=$6" "reason=$reason" "waits_on=$9" "since=$8"
                           "head_waits_since=$head_waits_since")
    if ! printf '%s\n' "${ticket_lines[@]}" >"$half_written_path" ||
       ! mv -f -- "$half_written_path" "$ticket_path"; then
        printf 'checks: could not write the ticket %s\n' "$ticket_path" >&2
        rm -f -- "$half_written_path"
        return 1
    fi
}

# ticket_create KIND LABEL NEED_MIB — makes this process's ticket, named
# <arrival-µs>-<pid> from $EPOCHREALTIME, and prints its path. KIND is heavy or
# exclusive. Returns 64 for another KIND, 1 when it cannot be written.
ticket_create() {
    local kind=$1 label=$2 need_mib=$3
    if [[ $kind != "$TICKET_KIND_HEAVY" && $kind != "$TICKET_KIND_EXCLUSIVE" ]]; then
        printf 'checks: a ticket is heavy or exclusive, not %s\n' "$kind" >&2
        return "$EX_USAGE"
    fi
    local own_start_time arrival_us="${EPOCHREALTIME/[.,]/}"
    own_start_time=$(pid_start_time "$$") || {
        printf 'checks: could not read the start time of pid %s\n' "$$" >&2
        return 1
    }
    local ticket_path="$QUEUE_DIR/$arrival_us-$$"
    write_ticket_file "$ticket_path" "$$" "$own_start_time" "$kind" "$label" "$need_mib" '' \
        "$EPOCHSECONDS" "$WAITS_ON_UNKNOWN" || return 1
    printf '%s\n' "$ticket_path"
}

# ticket_touch TICKET [KIND LABEL NEED_MIB] — the owner's heartbeat: updates
# TICKET's mtime. When TICKET is gone, writes it again under the same name (so
# it keeps its arrival) from KIND, LABEL and NEED_MIB, which the owner knows and
# the file no longer does; without them it cannot, and returns 1.
ticket_touch() {
    local ticket_path=$1
    if [[ -e $ticket_path ]]; then
        touch -c -- "$ticket_path"
        return
    fi
    if (( $# < 4 )); then
        printf 'checks: the ticket %s is gone and cannot be written again without its kind, label and need\n' \
            "$ticket_path" >&2
        return 1
    fi
    local own_start_time
    own_start_time=$(pid_start_time "$$") || return 1
    write_ticket_file "$ticket_path" "$$" "$own_start_time" "$2" "$3" "$4" '' "$EPOCHSECONDS" \
        "$WAITS_ON_UNKNOWN"
}

# ticket_set_reason TICKET REASON [WAITS_ON] — records why TICKET is waiting, in
# words and as one WAITS_ON_* word (unknown when not given), and since when
# (now), keeping every other line. Does nothing when REASON is the one already
# there, so `since` stays the start of that reason. Returns 1 when TICKET
# cannot be read or written.
ticket_set_reason() {
    local ticket_path=$1 new_reason=$2 waits_on=${3:-$WAITS_ON_UNKNOWN}
    [[ -r $ticket_path ]] || return 1
    [[ $(ticket_field "$ticket_path" reason) == "$new_reason" ]] && return 0
    write_ticket_file "$ticket_path" "$(ticket_field "$ticket_path" pid)" \
        "$(ticket_field "$ticket_path" start_time)" "$(ticket_field "$ticket_path" kind)" \
        "$(ticket_field "$ticket_path" label)" "$(ticket_field "$ticket_path" need_mib)" \
        "$new_reason" "$EPOCHSECONDS" "$waits_on" "$(ticket_field "$ticket_path" head_waits_since)"
}

# ticket_set_head_waits_since TICKET EPOCH_SECONDS — records since when TICKET,
# at the head of the queue, has waited on memory or on the budget, keeping every
# other line. Does nothing when that is the value already there. Returns 1 when
# TICKET cannot be read or written.
ticket_set_head_waits_since() {
    local ticket_path=$1 head_waits_since=$2
    [[ -r $ticket_path ]] || return 1
    [[ $(ticket_field "$ticket_path" head_waits_since) == "$head_waits_since" ]] && return 0
    write_ticket_file "$ticket_path" "$(ticket_field "$ticket_path" pid)" \
        "$(ticket_field "$ticket_path" start_time)" "$(ticket_field "$ticket_path" kind)" \
        "$(ticket_field "$ticket_path" label)" "$(ticket_field "$ticket_path" need_mib)" \
        "$(ticket_field "$ticket_path" reason)" "$(ticket_field "$ticket_path" since)" \
        "$(ticket_field "$ticket_path" waits_on)" "$head_waits_since"
}

# ticket_remove TICKET — removes TICKET; one already gone is not an error.
ticket_remove() {
    rm -f -- "$1"
}

# ticket_age_ms TICKET — prints how many milliseconds ago TICKET's mtime was.
# Returns 1 when it has no mtime to read (it is gone).
ticket_age_ms() {
    local mtime_seconds_dot_millis now_ms mtime_ms
    mtime_seconds_dot_millis=$(stat -c %.3Y -- "$1" 2>/dev/null) || return 1
    mtime_ms=${mtime_seconds_dot_millis/[.,]/}
    now_ms=$(( ${EPOCHREALTIME/[.,]/} / 1000 ))
    printf '%d' "$(( now_ms - 10#$mtime_ms ))"
}

# ticket_is_stalled TICKET — succeeds when TICKET's mtime is older than
# STALLED_AFTER_MS. A ticket that is gone is not stalled.
ticket_is_stalled() {
    local age_ms
    age_ms=$(ticket_age_ms "$1") || return 1
    (( age_ms > STALLED_AFTER_MS ))
}

# queue_prune_stale — removes every ticket, and every half-written .tmp-<pid>
# file, whose owner is gone: its pid no longer exists, or exists with a start
# time other than the one the ticket recorded (the pid was reused).
queue_prune_stale() {
    local entry_path entry_name owner_pid recorded_start_time live_start_time
    local TICKET_PID TICKET_START_TIME TICKET_KIND
    for entry_path in "$QUEUE_DIR"/* "$QUEUE_DIR"/.tmp-*; do
        [[ -e $entry_path ]] || continue
        entry_name=${entry_path##*/}
        recorded_start_time=''
        if [[ $entry_name =~ $TICKET_NAME_PATTERN ]]; then
            read_ticket_identity "$entry_path" || continue
            owner_pid=$TICKET_PID recorded_start_time=$TICKET_START_TIME
        elif [[ $entry_name == .tmp-* ]]; then
            owner_pid=${entry_name#.tmp-}
        else
            continue
        fi
        [[ $owner_pid =~ ^[0-9]+$ ]] || continue
        if ! read_pid_start_time live_start_time "$owner_pid" ||
           [[ -n $recorded_start_time && $live_start_time != "$recorded_start_time" ]]; then
            rm -f -- "$entry_path"
        fi
    done
}

# read_ticket_kind_rank VARIABLE KIND — sets VARIABLE to 0 for an exclusive
# ticket and 1 for any other: the first key of the admission order.
read_ticket_kind_rank() {
    if [[ $2 == "$TICKET_KIND_EXCLUSIVE" ]]; then
        printf -v "$1" '%d' 0
    else
        printf -v "$1" '%d' 1
    fi
}

# ticket_kind_rank KIND — prints the rank read_ticket_kind_rank sets.
ticket_kind_rank() {
    local ticket_kind_rank_value
    read_ticket_kind_rank ticket_kind_rank_value "$1"
    printf '%s' "$ticket_kind_rank_value"
}

# read_ticket_mtimes_ms VARIABLE TICKET... — fills the associative array named
# VARIABLE (the caller declares it) with each TICKET's mtime in epoch
# milliseconds, keyed by its path, from ONE stat for them all (ticket_age_ms
# runs one per ticket). A ticket gone before the stat, or whose mtime does not
# read as seconds with three decimals, has no entry.
read_ticket_mtimes_ms() {
    local -n mtimes_ms_by_path=$1
    shift
    local mtime_text mtime_path
    mtimes_ms_by_path=()
    (( $# )) || return 0
    while read -r mtime_text mtime_path; do
        [[ $mtime_text =~ ^[0-9]+[.,][0-9]{3}$ ]] || continue
        # A nameref to the caller's associative array: the write lands there,
        # and its subscript is a path, not arithmetic.
        # shellcheck disable=SC2034,SC2004
        mtimes_ms_by_path[$mtime_path]=$(( 10#${mtime_text/[.,]/} ))
    done < <(stat -c '%.3Y %n' -- "$@" 2>/dev/null)
}

# ticket_goes_before RANK_A ARRIVAL_A PID_A RANK_B ARRIVAL_B PID_B — succeeds
# when ticket A is admitted before ticket B: the lower kind rank, then the lower
# arrival, then the lower pid. The one definition of the admission order, used
# by queue_head and by --status.
ticket_goes_before() {
    local rank_a=$1 arrival_a=$2 pid_a=$3 rank_b=$4 arrival_b=$5 pid_b=$6
    (( rank_a < rank_b )) && return 0
    (( rank_a > rank_b )) && return 1
    (( 10#$arrival_a < 10#$arrival_b )) && return 0
    (( 10#$arrival_a > 10#$arrival_b )) && return 1
    (( 10#$pid_a < 10#$pid_b ))
}

# queue_head — prints the path of the ticket that goes next, among the names
# matching <arrival>-<pid> that are not stalled: exclusive before heavy, then
# the lowest arrival, then the lowest pid (ticket_goes_before). Prints nothing
# when there is none. Every waiter calls it every poll, so it forks once per
# call (one stat for every mtime) rather than per ticket.
queue_head() {
    local entry_path entry_name arrival_us owner_pid kind_rank now_ms mtime_ms
    local best_path='' best_rank='' best_arrival='' best_pid=''
    local TICKET_PID TICKET_START_TIME TICKET_KIND
    local -a ticket_paths=()
    local -A ticket_mtimes_ms=()
    for entry_path in "$QUEUE_DIR"/*; do
        [[ ${entry_path##*/} =~ $TICKET_NAME_PATTERN ]] && ticket_paths+=("$entry_path")
    done
    (( ${#ticket_paths[@]} )) || return 0
    read_ticket_mtimes_ms ticket_mtimes_ms "${ticket_paths[@]}"
    now_ms=$(( ${EPOCHREALTIME/[.,]/} / 1000 ))
    for entry_path in "${ticket_paths[@]}"; do
        entry_name=${entry_path##*/}
        [[ $entry_name =~ $TICKET_NAME_PATTERN ]] || continue
        arrival_us=${BASH_REMATCH[1]} owner_pid=${BASH_REMATCH[2]}
        # Stalled as ticket_is_stalled says: older than STALLED_AFTER_MS. A
        # ticket with no mtime is gone, and is not stalled.
        mtime_ms=${ticket_mtimes_ms[$entry_path]-}
        [[ -n $mtime_ms ]] && (( now_ms - mtime_ms > STALLED_AFTER_MS )) && continue
        # A ticket removed since the glob cannot be read and is not in the queue.
        read_ticket_identity "$entry_path" || continue
        read_ticket_kind_rank kind_rank "$TICKET_KIND"
        if [[ -z $best_path ]] ||
           ticket_goes_before "$kind_rank" "$arrival_us" "$owner_pid" "$best_rank" "$best_arrival" "$best_pid"; then
            best_path=$entry_path best_rank=$kind_rank best_arrival=$arrival_us best_pid=$owner_pid
        fi
    done
    [[ -z $best_path ]] || printf '%s\n' "$best_path"
}
