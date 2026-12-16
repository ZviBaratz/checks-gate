# shellcheck shell=bash
#
# lib/records.sh — the run records of `checks` (docs/design.md, "Running,
# stopping, and bounding a run"), and the two witnesses a waiter reads to know
# whether a run is still alive. Reads RUNS_DIR, USER_CGROUP_DIR,
# SLICE_CGROUP_DIR, SLICE_NAME and RECORD_FORMAT from checks_load_settings;
# uses pid_start_time and ticket_field (queue.sh) and window_age_text
# (windows.sh).
#
# A record is RUNS_DIR/<pid>-<starttime> of the outer `checks`, written before
# its run starts and removed after the run's end is journaled, as key=value
# lines (the outer stage writes only these):
#
#     format       RECORD_FORMAT, so a later stage can refuse one it does not know
#     kind         heavy or exclusive
#     label        the run's label (never the command line)
#     need_mib     the need it was admitted with
#     outer_pid    the outer checks' pid, and outer_start its start time
#     started_at   epoch seconds the run was admitted
#     child_pid    the command's pid, and child_start its start time, once started
#     unit         the scope's full unit name, checks-<pid>-<starttime>.scope
#     scope_dir    that scope's cgroup directory, in the run's slice
#     in_place     1 when the command runs in place, outside any scope
#
# unit and scope_dir are fixed by the pid, start time and kind before the run
# starts, so a checks killed at that moment leaves a record that still
# witnesses its scope. The inner stage writes only <record>.inner, appending:
#
#     started      INNER_STARTED_MARK, before anything runs: the command runs
#                  in the scope only after this, so without it nothing ran
#     contained    yes, scope, limits-mismatch or misplaced: the placement proof
#     detail       what the proof found, when it is not yes or scope
#     exit         the command's status, once it returned
#     peak_mib     the scope's memory.peak in MiB, empty when unknown
#
# A run is ALIVE while its child's pid lives with the recorded start time, or
# its scope's cgroup.events reads `populated 1` (or cannot be read: a file that
# cannot be read blocks). A record whose outer checks and run are both gone is
# stale, and whoever finds it removes it.
#
# A record CLAIMS a slot from the moment it is written until it is removed or
# stale: while its run is alive, and while its outer checks is, which is
# starting the run or ending it. Claims are what the budget counts
# (read_claimed_runs): a run about to start has no live child yet, and a second
# call must still find it. A claim counts for the larger of its need and its
# scope's memory.peak so far; one that cannot be counted lets nothing start
# beside it. Uses read_byte_count (starvation.sh) and MEMORY_PEAK_FILE and
# BYTES_PER_MIB (in-scope.sh).

readonly RECORD_NAME_PATTERN='^[0-9]+-[0-9]+$'
readonly RECORD_INNER_SUFFIX=.inner
# shellcheck disable=SC2034  # written by in-scope.sh, read by contained.sh
readonly INNER_STARTED_MARK=1
readonly RECORD_HALF_WRITTEN_PREFIX=.tmp-
readonly SCOPE_UNIT_PREFIX=checks-
readonly SCOPE_UNIT_SUFFIX=.scope
readonly RECORD_IN_PLACE_MARK=1
readonly CGROUP_EVENTS_FILE=cgroup.events

# record_field RECORD KEY — prints KEY's value in RECORD (the same key=value
# lines as a ticket); nothing when the key is absent. Returns 1 when RECORD
# cannot be read.
record_field() {
    ticket_field "$1" "$2"
}

# record_write_lines RECORD LINE... — writes the lines to
# RUNS_DIR/.tmp-<this pid> and renames that over RECORD, so a reader sees all
# of a record or none of it. Prints the reason and returns 1 when it cannot.
record_write_lines() {
    local record_path=$1
    shift
    local half_written_path="$RUNS_DIR/$RECORD_HALF_WRITTEN_PREFIX$$"
    if ! printf '%s\n' "$@" >"$half_written_path" || ! mv -f -- "$half_written_path" "$record_path"; then
        printf 'checks: could not write the run record %s\n' "$record_path" >&2
        rm -f -- "$half_written_path"
        return 1
    fi
}

# run_slice_name KIND — prints the name of the slice a run of KIND goes to:
# SLICE_NAME for heavy, EXCLUSIVE_SLICE_NAME for exclusive.
run_slice_name() {
    if [[ $1 == "$TICKET_KIND_EXCLUSIVE" ]]; then
        printf '%s' "$EXCLUSIVE_SLICE_NAME"
    else
        printf '%s' "$SLICE_NAME"
    fi
}

# record_slice_dir KIND — prints the cgroup directory of the slice a run of
# KIND goes to (run_slice_name) under USER_CGROUP_DIR.
record_slice_dir() {
    printf '%s/%s' "$USER_CGROUP_DIR" "$(run_slice_name "$1")"
}

# record_create KIND LABEL NEED_MIB — writes this process's run record,
# RUNS_DIR/<pid>-<starttime>, holding every key but the child's, and prints
# its path. Returns 1, saying why, when it cannot be written: the caller then
# runs nothing.
record_create() {
    local kind=$1 label=${2//$'\n'/ } need_mib=$3 own_start_time
    if ! own_start_time=$(pid_start_time "$$"); then
        printf 'checks: could not read the start time of pid %s\n' "$$" >&2
        return 1
    fi
    local record_name="$$-$own_start_time"
    local record_path="$RUNS_DIR/$record_name"
    local unit_name="$SCOPE_UNIT_PREFIX$record_name$SCOPE_UNIT_SUFFIX"
    local scope_dir
    scope_dir="$(record_slice_dir "$kind")/$unit_name"
    record_write_lines "$record_path" "format=$RECORD_FORMAT" "kind=$kind" "label=$label" \
        "need_mib=$need_mib" "outer_pid=$$" "outer_start=$own_start_time" \
        "started_at=$EPOCHSECONDS" "unit=$unit_name" "scope_dir=$scope_dir" || return 1
    printf '%s\n' "$record_path"
}

# record_set RECORD KEY VALUE [KEY VALUE...] — sets each KEY to its VALUE in
# RECORD, keeping every other line, in one write. A newline in a value becomes
# a space. Prints the reason and returns 1 when RECORD cannot be read (it is
# never written again once gone) or written; 64 for an odd argument count.
record_set() {
    local record_path=$1
    shift
    if (( $# == 0 || $# % 2 != 0 )); then
        printf 'checks: record_set takes KEY VALUE pairs\n' >&2
        return "$EX_USAGE"
    fi
    if [[ ! -r $record_path ]]; then
        printf 'checks: the run record %s cannot be read\n' "$record_path" >&2
        return 1
    fi
    local -A new_values=()
    local -a new_keys=() record_lines=()
    while (( $# > 0 )); do
        new_keys+=("$1")
        new_values[$1]=${2//$'\n'/ }
        shift 2
    done
    local record_line line_key
    while IFS= read -r record_line; do
        line_key=${record_line%%=*}
        if [[ -n ${new_values[$line_key]+set} ]]; then
            record_lines+=("$line_key=${new_values[$line_key]}")
            unset "new_values[$line_key]"
        else
            record_lines+=("$record_line")
        fi
    done <"$record_path"
    for line_key in "${new_keys[@]}"; do
        [[ -n ${new_values[$line_key]+set} ]] && record_lines+=("$line_key=${new_values[$line_key]}")
    done
    record_write_lines "$record_path" "${record_lines[@]}"
}

# record_remove RECORD — removes RECORD and its inner stage's RECORD.inner;
# either already gone is not an error.
record_remove() {
    rm -f -- "$1" "$1$RECORD_INNER_SUFFIX"
}

# pid_lives_with_start PID START_TIME — succeeds when PID is a live process
# whose start time is START_TIME, so a reused pid is not taken for the one
# recorded. Fails when either is empty or not a number.
pid_lives_with_start() {
    local live_start_time
    [[ $1 =~ ^[0-9]+$ && $2 =~ ^[0-9]+$ ]] || return 1
    live_start_time=$(pid_start_time "$1") || return 1
    [[ $live_start_time == "$2" ]]
}

# cgroup_populated_state EVENTS_FILE — reads a cgroup.events file. Returns 0
# when it says `populated 1`, 1 for `populated 0`, 2 when it cannot be read or
# says neither.
cgroup_populated_state() {
    local events_path=$1 event_key event_value
    [[ -r $events_path ]] || return 2
    while read -r event_key event_value; do
        [[ $event_key == populated ]] || continue
        case $event_value in
            1) return 0 ;;
            0) return 1 ;;
            *) return 2 ;;
        esac
    done <"$events_path"
    return 2
}

# scope_populated_state SCOPE_DIR — as cgroup_populated_state, for a scope's
# cgroup directory; a scope with no directory (none made yet, or collected) is
# not populated (1).
scope_populated_state() {
    local scope_dir=$1
    [[ -n $scope_dir && -e $scope_dir ]] || return 1
    cgroup_populated_state "$scope_dir/$CGROUP_EVENTS_FILE"
}

# record_paths — prints the path of each run record in RUNS_DIR, one per line
# (not .inner files, not half-written ones).
record_paths() {
    local record_path
    for record_path in "$RUNS_DIR"/*; do
        [[ ${record_path##*/} =~ $RECORD_NAME_PATTERN ]] && printf '%s\n' "$record_path"
    done
    return 0
}

# record_is_stale RECORD — succeeds when RECORD can be read, its outer checks
# is gone, its child is gone (or never started), and its scope is not
# populated: nothing it describes is left.
record_is_stale() {
    local record_path=$1
    [[ -r $record_path ]] || return 1
    pid_lives_with_start "$(record_field "$record_path" outer_pid)" \
        "$(record_field "$record_path" outer_start)" && return 1
    pid_lives_with_start "$(record_field "$record_path" child_pid)" \
        "$(record_field "$record_path" child_start)" && return 1
    scope_populated_state "$(record_field "$record_path" scope_dir)"
    (( $? == 1 ))
}

# records_prune_stale — removes every stale record (record_is_stale) with its
# .inner, and every half-written .tmp-<pid> whose writer is gone.
records_prune_stale() {
    local record_path half_written_path writer_pid
    while IFS= read -r record_path; do
        [[ -n $record_path ]] || continue
        record_is_stale "$record_path" && record_remove "$record_path"
    done < <(record_paths)
    for half_written_path in "$RUNS_DIR/$RECORD_HALF_WRITTEN_PREFIX"*; do
        [[ -e $half_written_path ]] || continue
        writer_pid=${half_written_path##*/"$RECORD_HALF_WRITTEN_PREFIX"}
        [[ $writer_pid =~ ^[0-9]+$ ]] || continue
        pid_start_time "$writer_pid" >/dev/null || rm -f -- "$half_written_path"
    done
}

# live_run_line RECORD INCLUDE_AGE — prints one line about RECORD's run and
# returns 0 when that run is alive; returns 1, printing nothing, when it is
# not. The line: kind, quoted label, child pid, age (when INCLUDE_AGE is 1),
# `in place` or the scope's unit, and `its checks is gone` when the outer
# checks is. A record that cannot be read is alive: it blocks, and says so.
live_run_line() {
    local record_path=$1 include_age=$2
    if [[ ! -r $record_path ]]; then
        printf 'the run record %s cannot be read, so it counts as a live run\n' "$record_path"
        return 0
    fi
    local child_pid child_is_alive=0 scope_state
    child_pid=$(record_field "$record_path" child_pid)
    pid_lives_with_start "$child_pid" "$(record_field "$record_path" child_start)" && child_is_alive=1
    scope_populated_state "$(record_field "$record_path" scope_dir)"
    scope_state=$?
    (( child_is_alive || scope_state != 1 )) || return 1

    local run_line started_at
    run_line="$(record_field "$record_path" kind) '$(record_field "$record_path" label)', pid ${child_pid:-not started yet}"
    started_at=$(record_field "$record_path" started_at)
    if (( include_age )) && [[ $started_at =~ ^[0-9]+$ ]]; then
        run_line+=", for $(window_age_text "$(( EPOCHSECONDS - started_at ))")"
    fi
    if [[ $(record_field "$record_path" in_place) == "$RECORD_IN_PLACE_MARK" ]]; then
        run_line+=", in place"
    else
        run_line+=", scope $(record_field "$record_path" unit)"
    fi
    (( scope_state == 2 )) && run_line+=" (its $CGROUP_EVENTS_FILE cannot be read)"
    pid_lives_with_start "$(record_field "$record_path" outer_pid)" \
        "$(record_field "$record_path" outer_start)" || run_line+=", its checks is gone"
    printf '%s\n' "$run_line"
}

# live_runs [--no-age] — prints one line per live run (live_run_line) and
# returns 0 when there is any; returns 1, printing nothing, when there is none.
# With --no-age the lines leave the age out, so they stay the same from poll to
# poll: what a waiter compares to tell a changed reason from an unchanged one.
live_runs() {
    local include_age=1 record_path found_live_run=1
    [[ ${1-} == --no-age ]] && include_age=0
    while IFS= read -r record_path; do
        [[ -n $record_path ]] || continue
        live_run_line "$record_path" "$include_age" && found_live_run=0
    done < <(record_paths)
    return "$found_live_run"
}

# record_is_claim RECORD — succeeds when RECORD claims a slot: its outer checks
# is alive, or its run is (live_run_line). A record that cannot be read is a
# claim, as it is a live run.
record_is_claim() {
    local record_path=$1
    [[ -r $record_path ]] || return 0
    pid_lives_with_start "$(record_field "$record_path" outer_pid)" \
        "$(record_field "$record_path" outer_start)" && return 0
    live_run_line "$record_path" 0 >/dev/null
}

# claim_line RECORD INCLUDE_AGE — prints one line about a record that claims a
# slot: live_run_line's when its run is alive, else its kind and label and that
# its checks is starting or ending it.
claim_line() {
    local record_path=$1
    live_run_line "$record_path" "$2" && return 0
    printf "%s '%s', its checks (pid %s) is starting or ending it\n" \
        "$(record_field "$record_path" kind)" "$(record_field "$record_path" label)" \
        "$(record_field "$record_path" outer_pid)"
}

# read_run_cost_mib VARIABLE RECORD — sets VARIABLE to what RECORD's run counts
# for in the budget, in MiB: the larger of its need and its scope's
# memory.peak so far. A scope with no directory yet has used nothing, so the
# run counts at its need. Returns 1, leaving VARIABLE empty, when the run
# cannot be counted: the record cannot be read or names no need or no scope,
# the run is exclusive or in place (nothing bounds what such a run takes), or
# its scope is there and its peak cannot be read.
read_run_cost_mib() {
    local cost_variable_name=$1 record_path=$2 counted_mib scope_dir peak_bytes peak_mib
    printf -v "$cost_variable_name" '%s' ''
    [[ -r $record_path ]] || return 1
    [[ $(record_field "$record_path" kind) == "$TICKET_KIND_HEAVY" ]] || return 1
    [[ $(record_field "$record_path" in_place) == "$RECORD_IN_PLACE_MARK" ]] && return 1
    counted_mib=$(record_field "$record_path" need_mib)
    [[ $counted_mib =~ ^[0-9]+$ ]] || return 1
    scope_dir=$(record_field "$record_path" scope_dir)
    [[ -n $scope_dir ]] || return 1
    if [[ -e $scope_dir ]]; then
        read_byte_count peak_bytes "$scope_dir/$MEMORY_PEAK_FILE" || return 1
        peak_mib=$(( peak_bytes / BYTES_PER_MIB ))
        (( peak_mib > counted_mib )) && counted_mib=$peak_mib
    fi
    printf -v "$cost_variable_name" '%s' "$counted_mib"
}

# read_claimed_runs [EXCLUDED_RECORD] — reads every record that claims a slot
# (record_is_claim), but EXCLUDED_RECORD, a call's own. Sets:
#   CLAIMED_RUN_COUNT        how many there are;
#   CLAIMED_COST_MIB         what they count for together (read_run_cost_mib);
#   CLAIMS_ARE_COUNTABLE     0 when one of them cannot be counted, else 1;
#   CLAIMED_EXCLUSIVE_COUNT  how many of them are exclusive runs: measurements;
#   CLAIMED_RUN_LINES        one line a claim (claim_line), without its age,
#                            and CLAIMED_RUN_LINES_SHOWN with it.
read_claimed_runs() {
    local excluded_record=${1-} record_path run_cost_mib
    # shellcheck disable=SC2034  # CLAIMS_ARE_COUNTABLE is read by admission.sh and status.sh
    CLAIMED_RUN_COUNT=0 CLAIMED_COST_MIB=0 CLAIMS_ARE_COUNTABLE=1
    # shellcheck disable=SC2034  # read by admission.sh and status.sh
    CLAIMED_EXCLUSIVE_COUNT=0
    CLAIMED_RUN_LINES='' CLAIMED_RUN_LINES_SHOWN=''
    while IFS= read -r record_path; do
        [[ -n $record_path && $record_path != "$excluded_record" ]] || continue
        record_is_claim "$record_path" || continue
        CLAIMED_RUN_COUNT=$(( CLAIMED_RUN_COUNT + 1 ))
        record_is_exclusive "$record_path" && CLAIMED_EXCLUSIVE_COUNT=$(( CLAIMED_EXCLUSIVE_COUNT + 1 ))
        if read_run_cost_mib run_cost_mib "$record_path"; then
            CLAIMED_COST_MIB=$(( CLAIMED_COST_MIB + run_cost_mib ))
        else
            # shellcheck disable=SC2034  # read by admission.sh and status.sh
            CLAIMS_ARE_COUNTABLE=0
        fi
        CLAIMED_RUN_LINES+="${CLAIMED_RUN_LINES:+; }$(claim_line "$record_path" 0)"
        CLAIMED_RUN_LINES_SHOWN+="${CLAIMED_RUN_LINES_SHOWN:+; }$(claim_line "$record_path" 1)"
    done < <(record_paths)
}

# record_is_exclusive RECORD — succeeds when RECORD can be read and is an
# exclusive run's. One that cannot be read is not known to be: it still blocks
# as a live run, under the words for a run that cannot be counted.
record_is_exclusive() {
    [[ -r $1 && $(record_field "$1" kind) == "$TICKET_KIND_EXCLUSIVE" ]]
}

# exclusive_run_is_watched — succeeds when an exclusive run's outer checks is
# alive, setting WATCHED_EXCLUSIVE_RECORD to its record's path: a measurement
# has the machine to itself, and that checks enforces its run limit, so the
# wait behind it ends. What a call waits meanwhile is not counted toward giving
# up (admission_wait). An exclusive run whose checks is gone may never end (run
# in place, or a scope that could not be stopped): the wait behind it counts.
# Fails, with WATCHED_EXCLUSIVE_RECORD empty, otherwise.
exclusive_run_is_watched() {
    local record_path
    WATCHED_EXCLUSIVE_RECORD=''
    while IFS= read -r record_path; do
        [[ -n $record_path && -r $record_path ]] || continue
        record_is_exclusive "$record_path" || continue
        if pid_lives_with_start "$(record_field "$record_path" outer_pid)"             "$(record_field "$record_path" outer_start)"; then
            # shellcheck disable=SC2034  # read by admission.sh
            WATCHED_EXCLUSIVE_RECORD=$record_path
            return 0
        fi
    done < <(record_paths)
    return 1
}

# heavy_scope_run_is_live — succeeds when a live record of a heavy run that is
# not in place exists: a run whose scope is in the slice, which explains the
# slice being populated.
heavy_scope_run_is_live() {
    local record_path
    while IFS= read -r record_path; do
        [[ -n $record_path && -r $record_path ]] || continue
        [[ $(record_field "$record_path" kind) == "$TICKET_KIND_HEAVY" ]] || continue
        [[ $(record_field "$record_path" in_place) == "$RECORD_IN_PLACE_MARK" ]] && continue
        live_run_line "$record_path" 0 >/dev/null && return 0
    done < <(record_paths)
    return 1
}

# live_heavy_scope_dirs — prints the scope directory of each live heavy run
# that is not in place, one per line: the scopes the run records explain.
live_heavy_scope_dirs() {
    local record_path
    while IFS= read -r record_path; do
        [[ -n $record_path && -r $record_path ]] || continue
        [[ $(record_field "$record_path" kind) == "$TICKET_KIND_HEAVY" ]] || continue
        [[ $(record_field "$record_path" in_place) == "$RECORD_IN_PLACE_MARK" ]] && continue
        live_run_line "$record_path" 0 >/dev/null || continue
        record_field "$record_path" scope_dir
        printf '\n'
    done < <(record_paths)
}

# scope_is_explained_now CHILD_EVENTS_FILE — the second look at a cgroup found
# populated and on no record's list: succeeds when it is populated no more, or
# a live heavy record names it now. The list was read before the cgroup was, so
# a run that started in between is populated and not on it; and one that ended
# in between was read while it emptied.
scope_is_explained_now() {
    local child_events_path=$1 explained_dir
    local child_dir=${child_events_path%/*}
    while IFS= read -r explained_dir; do
        [[ $explained_dir == "$child_dir" ]] && return 0
    done < <(live_heavy_scope_dirs)
    cgroup_populated_state "$child_events_path"
    (( $? == 1 ))
}

# slice_unexplained_child — succeeds, printing its name, at the first cgroup
# directly inside SLICE_CGROUP_DIR that is populated, or whose cgroup.events
# cannot be read, and is no live heavy record's scope, at a second look too
# (scope_is_explained_now): with two runs at once, one explained scope must not
# hide another that nobody records. Returns 1, printing nothing, when every
# such cgroup is explained; 2 when the slice has no populated cgroup inside it
# at all, so that its own cgroup.events decides.
slice_unexplained_child() {
    local child_events_path child_dir explained_dir found_populated_child=0
    local -A is_explained_scope_dir=()
    while IFS= read -r explained_dir; do
        [[ -n $explained_dir ]] && is_explained_scope_dir[$explained_dir]=1
    done < <(live_heavy_scope_dirs)
    for child_events_path in "$SLICE_CGROUP_DIR"/*/"$CGROUP_EVENTS_FILE"; do
        [[ -e $child_events_path ]] || continue
        child_dir=${child_events_path%/*}
        cgroup_populated_state "$child_events_path"
        (( $? == 1 )) && continue
        found_populated_child=1
        if [[ -z ${is_explained_scope_dir[$child_dir]-} ]]; then
            scope_is_explained_now "$child_events_path" && continue
            printf '%s' "${child_dir##*/}"
            return 0
        fi
    done
    (( found_populated_child )) && return 1
    return 2
}

# slice_unexplained_run — the second witness. Returns 0, naming the slice,
# when SLICE_CGROUP_DIR's cgroup.events reads `populated 1` and a cgroup inside
# it is populated that no live heavy record explains (a run whose checks was
# killed, record and all), or none inside it is and no live heavy record
# explains the slice; 1, printing nothing, when the slice has no directory or
# is not populated, at the first look or at a second one once no live record
# explains it, or live records explain all of it; 2, printing why, when the
# file cannot be read.
slice_unexplained_run() {
    local events_path="$SLICE_CGROUP_DIR/$CGROUP_EVENTS_FILE" populated_state unexplained_child
    [[ -e $SLICE_CGROUP_DIR ]] || return 1
    cgroup_populated_state "$events_path"
    populated_state=$?
    case $populated_state in
        1) return 1 ;;
        2)
            printf '%s cannot be read, so it blocks' "$events_path"
            return 2
            ;;
    esac
    unexplained_child=$(slice_unexplained_child)
    case $? in
        0)
            printf '%s holds a run that no run record explains (%s in it is populated)' \
                "$SLICE_NAME" "$unexplained_child"
            return 0
            ;;
        1) return 1 ;;
    esac
    heavy_scope_run_is_live && return 1
    # A run that ended while the records were read has emptied the slice since
    # its first look, and its record is gone: read the slice once more.
    cgroup_populated_state "$events_path"
    (( $? == 1 )) && return 1
    printf '%s holds a run that no run record explains (its %s reads populated 1)' \
        "$SLICE_NAME" "$CGROUP_EVENTS_FILE"
    return 0
}
