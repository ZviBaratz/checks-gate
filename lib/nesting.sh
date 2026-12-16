# shellcheck shell=bash
#
# lib/nesting.sh — nested calls of `checks` (docs/design.md, "Nested
# calls"), and where this process is: its own cgroup.
#
# An admitted run exports CHECKS_ADMITTED: its scope's unit,
# checks-<pid>-<start>.scope, or pid:<pid>:<start> for a run in place. A call
# that finds it set honours it only when this process is inside that scope, or
# that pid, with that start time, is this process or a live ancestor. It then
# runs its command at once, in place, with no ticket and no record, and
# journals `nested`. Otherwise the variable is stale (a server or a session
# started under an earlier run inherited it): the call is journaled
# `stale-admission` and treated as a fresh one.
#
# Reads SELF_CGROUP_PATH, SLICE_NAME and EX_USAGE from config.sh;
# pid_parent_pid (queue.sh) and pid_lives_with_start (records.sh); from the
# entry, RUN_KIND, COMMAND_ARGV and CALL_JOURNAL_FIELDS. self_cgroup_path is
# read by the in-scope stage too, for its placement proof.

readonly ADMITTED_SCOPE_PATTERN='^checks-[0-9]+-[0-9]+\.scope$'
# A pid has at most 10 digits (pid_max is at most 2^22), so its arithmetic
# never overflows.
readonly ADMITTED_PID_PATTERN='^pid:([0-9]{1,10}):([0-9]+)$'
# The cgroup v2 line of /proc/PID/cgroup: hierarchy 0, no controllers.
readonly CGROUP_V2_LINE_PREFIX='0::'
# A walk up the process tree this long has met a loop, not an ancestry.
readonly MAX_ANCESTOR_STEPS=4096

# self_cgroup_path — prints this process's cgroup, the path on the `0::` line
# of SELF_CGROUP_PATH. Returns 1, printing nothing, when that file cannot be
# read or holds no such line.
self_cgroup_path() {
    local cgroup_line
    [[ -r $SELF_CGROUP_PATH ]] || return 1
    while IFS= read -r cgroup_line; do
        if [[ $cgroup_line == "$CGROUP_V2_LINE_PREFIX"* ]]; then
            printf '%s' "${cgroup_line#"$CGROUP_V2_LINE_PREFIX"}"
            return 0
        fi
    done <"$SELF_CGROUP_PATH"
    return 1
}

# admission_scope_is_own UNIT — succeeds when this process's cgroup is the
# scope UNIT or a cgroup below it, setting INHERITED_ADMISSION_SLICE to the
# name of the cgroup the scope sits in. Fails, setting STALE_ADMISSION_REASON,
# otherwise.
admission_scope_is_own() {
    local unit=$1 own_cgroup
    if ! own_cgroup=$(self_cgroup_path); then
        STALE_ADMISSION_REASON="CHECKS_ADMITTED=$unit, and this process's cgroup cannot be read from $SELF_CGROUP_PATH"
        return 1
    fi
    # A trailing slash lets one pattern match the scope itself and a cgroup
    # below it, and only a whole path component.
    local own_cgroup_slashed="$own_cgroup/"
    if [[ $own_cgroup_slashed != */"$unit"/* ]]; then
        STALE_ADMISSION_REASON="CHECKS_ADMITTED=$unit, but this process is in $own_cgroup, not inside that scope"
        return 1
    fi
    local path_above_unit=${own_cgroup_slashed%%/"$unit"/*}
    INHERITED_ADMISSION_SLICE=${path_above_unit##*/}
}

# admission_pid_is_own_or_ancestor PID START_TIME — succeeds when PID is this
# process or one of its live ancestors, with START_TIME as its start time.
# Fails, setting STALE_ADMISSION_REASON, otherwise.
admission_pid_is_own_or_ancestor() {
    local admitted_pid=$(( 10#$1 )) admitted_start=$2 candidate_pid=$$ steps_taken=0
    while (( candidate_pid > 0 && steps_taken < MAX_ANCESTOR_STEPS )); do
        if (( candidate_pid == admitted_pid )); then
            pid_lives_with_start "$candidate_pid" "$admitted_start" && return 0
            STALE_ADMISSION_REASON="CHECKS_ADMITTED=$CHECKS_ADMITTED: pid $admitted_pid is this process or an ancestor, but under another start time: a reused pid"
            return 1
        fi
        # A parent that cannot be read has ended the walk: the ancestry above
        # it cannot be told, so it does not hold the admission.
        candidate_pid=$(pid_parent_pid "$candidate_pid") || break
        steps_taken=$(( steps_taken + 1 ))
    done
    STALE_ADMISSION_REASON="CHECKS_ADMITTED=$CHECKS_ADMITTED: pid $admitted_pid is neither this process nor a live ancestor"
    return 1
}

# admission_is_inherited — succeeds when CHECKS_ADMITTED names a scope this
# process is inside (admission_scope_is_own, which sets
# INHERITED_ADMISSION_SLICE), or is pid:<pid>:<start> naming, with that start
# time, this process or a live ancestor: in the fallback, `checks -- checks --
# x` makes the inner call the admitted child itself. Fails, setting
# STALE_ADMISSION_REASON, otherwise, an unset or unknown form included.
# shellcheck disable=SC2034  # STALE_ADMISSION_REASON is read by the entry
admission_is_inherited() {
    local admitted=${CHECKS_ADMITTED-}
    INHERITED_ADMISSION_SLICE='' STALE_ADMISSION_REASON=''
    if [[ $admitted =~ $ADMITTED_SCOPE_PATTERN ]]; then
        admission_scope_is_own "$admitted"
        return
    fi
    if [[ $admitted =~ $ADMITTED_PID_PATTERN ]]; then
        admission_pid_is_own_or_ancestor "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"
        return
    fi
    STALE_ADMISSION_REASON="CHECKS_ADMITTED='$admitted' is in neither form checks exports"
    return 1
}

# call_descends_from_pid PID START_TIME — succeeds when PID, with START_TIME as
# its start time, is this process or one of its live ancestors. Says nothing;
# a PID or START_TIME that is no number fails.
call_descends_from_pid() {
    [[ $1 =~ ^[0-9]{1,10}$ && $2 =~ ^[0-9]+$ ]] || return 1
    local wanted_pid=$(( 10#$1 )) wanted_start=$2 candidate_pid=$$ steps_taken=0
    while (( candidate_pid > 0 && steps_taken < MAX_ANCESTOR_STEPS )); do
        if (( candidate_pid == wanted_pid )); then
            pid_lives_with_start "$candidate_pid" "$wanted_start"
            return
        fi
        candidate_pid=$(pid_parent_pid "$candidate_pid") || break
        steps_taken=$(( steps_taken + 1 ))
    done
    return 1
}

# call_is_inside_run RECORD — succeeds when this call was made from inside
# RECORD's run and did not inherit its admission, so that it queued as a fresh
# call: its CHECKS_ADMITTED, found stale, names that run (the scope's unit, or
# the command's pid and start time of a run in place), or the run's outer
# checks is a live ancestor of this call, which lost the variable. Such a call
# waits on the run that waits for it. A call from a child the service manager
# started, with neither the variable nor the ancestry, cannot be told.
call_is_inside_run() {
    local record_path=$1 admitted=${CHECKS_ADMITTED-} in_place_admission
    if [[ -n $admitted ]]; then
        [[ $admitted == "$(record_field "$record_path" unit)" ]] && return 0
        in_place_admission="pid:$(record_field "$record_path" child_pid):$(record_field "$record_path" child_start)"
        [[ $admitted == "$in_place_admission" ]] && return 0
    fi
    call_descends_from_pid "$(record_field "$record_path" outer_pid)" \
        "$(record_field "$record_path" outer_start)"
}

# run_nested_call — runs a call whose admission is inherited. An --exclusive
# call inside a run in SLICE_NAME is refused: it would measure that slice's
# throttle; returns 64. Otherwise journals `nested` and replaces this process
# with the command, which so runs at once, in place, with no ticket and no
# record, holding what checks was given (dispositions, stdin, descriptors),
# and its status is the call's. Returns only on a refusal.
run_nested_call() {
    if [[ $RUN_KIND == "$TICKET_KIND_EXCLUSIVE" && $INHERITED_ADMISSION_SLICE == "$SLICE_NAME" ]]; then
        printf 'checks: --exclusive inside a run contained in %s would measure its throttle: run the measurement outside that run\n' \
            "$SLICE_NAME" >&2
        return "$EX_USAGE"
    fi
    # A journal that cannot be written says so itself; the call still runs.
    journal_append nested "${CALL_JOURNAL_FIELDS[@]}" "detail=$CHECKS_ADMITTED"
    exec -- "${COMMAND_ARGV[@]}"
}
