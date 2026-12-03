# shellcheck shell=bash
#
# lib/in-scope.sh — the inner stage of a run in a scope (docs/design.md,
# "Running, stopping, and bounding a run"): `checks --in-scope RECORD --
# ARGV...`, which systemd-run starts inside the transient scope the outer
# stage (contained.sh) asked for.
#
#   * It refuses a record it cannot read, or of a format it does not know,
#     before it writes anything: the outer stage then runs the command once,
#     in place.
#   * It writes `started` to RECORD.inner before the command runs; the outer
#     stage never runs a command whose inner stage wrote it.
#   * It proves the placement from this process's own cgroup, never from
#     systemd-run's status: a heavy run's scope must sit in SLICE_NAME and that
#     slice must hold its limits (`yes`, else `limits-mismatch`); an exclusive
#     run's in EXCLUSIVE_SLICE_NAME (`scope`); anywhere else is `misplaced`.
#     A mismatch is printed and journaled, and the command still runs: it is
#     never rerun.
#   * It runs the command in the foreground with no trap, so a stop of the
#     scope takes this stage with it, and CHECKS_ADMITTED names the scope.
#
# Reads from config.sh: RECORD_FORMAT, EX_TEMPFAIL, USER_MANAGER_CGROUP_PATH,
# USER_CGROUP_DIR, SLICE_CGROUP_DIR and the slice's limits; record_field,
# run_slice_name, RECORD_INNER_SUFFIX and INNER_STARTED_MARK from records.sh;
# self_cgroup_path from nesting.sh.

readonly CONTAINED_PROVEN=yes
readonly CONTAINED_IN_EXCLUSIVE_SCOPE=scope
readonly CONTAINED_LIMITS_MISMATCH=limits-mismatch
readonly CONTAINED_MISPLACED=misplaced
readonly UNREADABLE_LIMIT=unreadable
readonly MEMORY_PEAK_FILE=memory.peak
readonly BYTES_PER_MIB=$(( 1024 * 1024 ))

# read_cgroup_value FILE — prints FILE's first line, or UNREADABLE_LIMIT when
# it cannot be read.
read_cgroup_value() {
    local cgroup_value
    if [[ -r $1 ]] && IFS= read -r cgroup_value <"$1"; then
        printf '%s' "$cgroup_value"
    else
        printf '%s' "$UNREADABLE_LIMIT"
    fi
}

# slice_limits_text — prints SLICE_CGROUP_DIR's limits as
# `memory.high=V memory.max=V memory.swap.max=V cpu.weight=V`. Succeeds when
# each is the one checks sets on that slice.
slice_limits_text() {
    local memory_high memory_max memory_swap_max cpu_weight
    memory_high=$(read_cgroup_value "$SLICE_CGROUP_DIR/memory.high")
    memory_max=$(read_cgroup_value "$SLICE_CGROUP_DIR/memory.max")
    memory_swap_max=$(read_cgroup_value "$SLICE_CGROUP_DIR/memory.swap.max")
    cpu_weight=$(read_cgroup_value "$SLICE_CGROUP_DIR/cpu.weight")
    printf 'memory.high=%s memory.max=%s memory.swap.max=%s cpu.weight=%s' \
        "$memory_high" "$memory_max" "$memory_swap_max" "$cpu_weight"
    [[ $memory_high == "$SLICE_MEMORY_HIGH_BYTES" && $memory_max == "$SLICE_MEMORY_MAX_BYTES" &&
        $memory_swap_max == "$SLICE_MEMORY_SWAP_MAX_BYTES" && $cpu_weight == "$SLICE_CPU_WEIGHT" ]]
}

# prove_placement KIND EXPECTED_PATH — sets PLACEMENT_CONTAINED and
# PLACEMENT_DETAIL from this process's cgroup (self_cgroup_path), and
# FOUND_CGROUP_PATH to it (empty when it cannot be read). Prints why, when the
# placement is not proven.
prove_placement() {
    local run_kind=$1 expected_path=$2 found_text
    PLACEMENT_DETAIL=''
    if ! FOUND_CGROUP_PATH=$(self_cgroup_path); then
        FOUND_CGROUP_PATH=''
        found_text="no cgroup: $SELF_CGROUP_PATH cannot be read"
    else
        found_text=$FOUND_CGROUP_PATH
    fi
    if [[ $FOUND_CGROUP_PATH != "$expected_path" ]]; then
        PLACEMENT_CONTAINED=$CONTAINED_MISPLACED PLACEMENT_DETAIL=$found_text
        printf 'checks: %s — not contained as asked: expected in %s, found in %s; the command still runs, once\n' \
            "$RUN_LABEL" "$expected_path" "$found_text" >&2
        return 0
    fi
    if [[ $run_kind == "$TICKET_KIND_EXCLUSIVE" ]]; then
        PLACEMENT_CONTAINED=$CONTAINED_IN_EXCLUSIVE_SCOPE
        return 0
    fi
    local limits_text
    if limits_text=$(slice_limits_text); then
        PLACEMENT_CONTAINED=$CONTAINED_PROVEN
        return 0
    fi
    PLACEMENT_CONTAINED=$CONTAINED_LIMITS_MISMATCH PLACEMENT_DETAIL=$limits_text
    printf 'checks: %s — %s does not hold the limits checks sets: %s; the command still runs, once, without them\n' \
        "$RUN_LABEL" "$SLICE_NAME" "$limits_text" >&2
}

# scope_peak_mib — prints the memory.peak of this process's cgroup
# (FOUND_CGROUP_PATH, below USER_CGROUP_DIR), in MiB; nothing when it is
# unknown.
scope_peak_mib() {
    local cgroup_below_user_manager=${FOUND_CGROUP_PATH#"$USER_MANAGER_CGROUP_PATH"}
    local peak_bytes
    [[ -n $FOUND_CGROUP_PATH && $cgroup_below_user_manager != "$FOUND_CGROUP_PATH" ]] || return 0
    peak_bytes=$(read_cgroup_value "$USER_CGROUP_DIR$cgroup_below_user_manager/$MEMORY_PEAK_FILE")
    [[ $peak_bytes =~ ^[0-9]+$ ]] || return 0
    printf '%s' "$(( peak_bytes / BYTES_PER_MIB ))"
}

# append_inner_lines INNER_PATH LINE... — appends the lines to the inner
# stage's file. Says so, and returns 1, when it cannot.
append_inner_lines() {
    local inner_path=$1
    shift
    if ! printf '%s\n' "$@" >>"$inner_path"; then
        printf 'checks --in-scope: could not write %s\n' "$inner_path" >&2
        return 1
    fi
}

# in_scope_main RECORD -- ARGV... — the inner stage. Refuses (75, with nothing
# written and nothing run) a RECORD it cannot read or whose format it does not
# know, or when it cannot write `started`. Otherwise proves the placement
# (prove_placement), appends it, exports CHECKS_ADMITTED as the scope's unit,
# runs ARGV in the foreground and appends its exit status and the scope's peak.
# Returns the command's status.
in_scope_main() {
    local record_path=$1 record_format run_kind unit_name command_status
    shift
    [[ ${1-} == -- ]] && shift
    local inner_path="$record_path$RECORD_INNER_SUFFIX"
    if ! record_format=$(record_field "$record_path" format); then
        printf 'checks --in-scope: cannot read the run record %s: running nothing\n' "$record_path" >&2
        return "$EX_TEMPFAIL"
    fi
    # shellcheck disable=SC2153  # RECORD_FORMAT is config.sh's
    if [[ $record_format != "$RECORD_FORMAT" ]]; then
        printf 'checks --in-scope: the run record %s has format %s, and this checks knows only %s: running nothing\n' \
            "$record_path" "${record_format:-(none)}" "$RECORD_FORMAT" >&2
        return "$EX_TEMPFAIL"
    fi
    # Written before anything runs, and the one line the outer stage needs to
    # know never to run the command itself.
    if ! printf 'started=%s\n' "$INNER_STARTED_MARK" >"$inner_path"; then
        printf 'checks --in-scope: could not write %s: running nothing\n' "$inner_path" >&2
        return "$EX_TEMPFAIL"
    fi
    run_kind=$(record_field "$record_path" kind)
    unit_name=$(record_field "$record_path" unit)
    RUN_LABEL=$(record_field "$record_path" label)
    prove_placement "$run_kind" "$USER_MANAGER_CGROUP_PATH/$(run_slice_name "$run_kind")/$unit_name"
    # A line that cannot be written is said; the command still runs, since
    # `started` is written and the outer stage will not run it.
    append_inner_lines "$inner_path" "contained=$PLACEMENT_CONTAINED" "detail=$PLACEMENT_DETAIL"

    CHECKS_ADMITTED=$unit_name
    export CHECKS_ADMITTED
    # exec runs only an external command, never one of checks' own functions.
    ( exec -- "$@" )
    command_status=$?
    append_inner_lines "$inner_path" "exit=$command_status" "peak_mib=$(scope_peak_mib)"
    return "$command_status"
}
