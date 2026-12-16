# shellcheck shell=bash
#
# lib/run.sh — running an admitted command in place, the
# fallback for a run no scope holds; bounding it and stopping it (docs/design.md,
# "Running, stopping, and bounding a run"); and what every run shares: its one
# end event and the interrupt trap. Its waits use timer.sh. The scope's outer
# stage is contained.sh.
#
# A run in place starts as `( trap - INT QUIT; exec setsid -- COMMAND ) &`, so
# the command gets the signal dispositions and the stdin checks was given, holds
# no descriptor of the slot, and leads a process group of its own. checks waits
# on it beside a poll timer (`wait -n`), so its traps run at once; it stops the
# group at the run limit or on a signal, and stops what the command leaves in
# its group when it returns, saying so. Waiting and running are counted poll by
# poll.
#
# Reads from the entry (bin/checks): RUN_KIND, RUN_LABEL,
# CALL_JOURNAL_FIELDS (kind, label, checkout, pid, need_mib), CALL_TICKET,
# CALL_RECORD and SLOT_FD; from admission.sh: WAITED_MS and WAIT_REASON_SHOWN.
# Sets RUN_CHILD_PID, RUN_CHILD_REAPED, RUN_CHILD_STATUS, RUN_MS, and
# RUN_END_STATUS once the run's one end event is journaled. Every run sets, for
# its end event, RUN_CONTAINED, RUN_DETAIL and RUN_PEAK_MIB, and names in
# RUN_STOP_FUNCTION what stops it on an interrupt. journal_run_end adds how
# long the run starved and what broke that time, from starvation.sh, and what it
# left in memory, from left-in-memory.sh.

# How often a stop checks whether the run's process group has emptied.
readonly GROUP_STOP_POLL_MS=100
# shellcheck disable=SC2153  # SCOPE_STOP_TIMEOUT_S is config.sh's
readonly SCOPE_STOP_TIMEOUT_MS=$(( SCOPE_STOP_TIMEOUT_S * MILLISECONDS_PER_SECOND ))
readonly SIGNAL_EXIT_BASE=128
# timeout(1)'s status for a command it stopped at its limit.
readonly RUN_LIMIT_STATUS=124
# The journal's `contained` for a run in place; its detail is the reason no
# scope ran the command.
readonly CONTAINED_IN_PLACE=no

# run_group_has_processes — succeeds while any process is left in the run's
# process group (the group id is the child's pid), a zombie not yet reaped
# included.
run_group_has_processes() {
    # kill's "No such process" here is the answer "empty", not a fault.
    kill -0 -- "-$RUN_CHILD_PID" 2>/dev/null
}

# signal_run_group SIGNAL — sends SIGNAL to the run's process group, never to
# checks' own. A group that emptied meanwhile is not an error.
signal_run_group() {
    kill -s "$1" -- "-$RUN_CHILD_PID" 2>/dev/null
}

# stop_run_group SIGNAL — stops the run's process group: SIGNAL to all of it,
# then up to SCOPE_STOP_TIMEOUT_S for it to empty (reaping the child, if it is
# still checks' to reap), then SIGKILL to whatever is left. Adds the time to
# RUN_MS. Returns once the child is reaped.
stop_run_group() {
    local signal_name=$1 stop_ms=0 poll_start_us
    signal_run_group "$signal_name"
    while run_group_has_processes && (( stop_ms < SCOPE_STOP_TIMEOUT_MS )); do
        poll_start_us=${EPOCHREALTIME/[.,]/}
        wait_on_child_and_timer "$GROUP_STOP_POLL_MS"
        measure_poll_ms "$poll_start_us"
        stop_ms=$(( stop_ms + POLL_ELAPSED_MS ))
        RUN_MS=$(( RUN_MS + POLL_ELAPSED_MS ))
    done
    if run_group_has_processes; then
        signal_run_group KILL
    fi
    if (( ! RUN_CHILD_REAPED )); then
        wait "$RUN_CHILD_PID"
        RUN_CHILD_STATUS=$?
        RUN_CHILD_REAPED=1
    fi
}

# leftovers_stopped_line COUNT — prints, on stderr, the line that says the
# run's command returned and left COUNT processes running, which checks has
# stopped: a daemon the command started (sccache, a Gradle daemon, a dev
# server) is gone after the run, and this line is the caller's one trace of why.
leftovers_stopped_line() {
    local leftover_count=$1 process_noun=processes
    (( leftover_count == 1 )) && process_noun=process
    printf 'checks: %s — stopped %s %s the command left running when it returned\n' \
        "$RUN_LABEL" "$leftover_count" "$process_noun" >&2
}

# count_group_leftovers — prints how many processes are left in the run's
# process group once its command has returned (pgrep -g). Returns 1, saying
# why, when that cannot be counted.
count_group_leftovers() {
    local leftover_count
    leftover_count=$(pgrep -g "$RUN_CHILD_PID" -c)
    # pgrep exits 1 when it matches nothing, and still prints 0.
    if [[ ! $leftover_count =~ ^[0-9]+$ ]]; then
        printf 'checks: could not count what the run left in its process group %s\n' "$RUN_CHILD_PID" >&2
        return 1
    fi
    printf '%s' "$leftover_count"
}

# add_run_detail TEXT — adds TEXT to RUN_DETAIL, after a space when it already
# holds something; an empty TEXT adds nothing.
add_run_detail() {
    [[ -n $1 ]] || return 0
    RUN_DETAIL="${RUN_DETAIL:+$RUN_DETAIL }$1"
}

# drop_run_detail_field NAME — takes the field NAME=VALUE out of RUN_DETAIL, whose
# fields are separated by spaces; one that is not there changes nothing.
drop_run_detail_field() {
    local field_start=" $1=" padded_detail=" $RUN_DETAIL " text_before text_after
    [[ $padded_detail == *"$field_start"* ]] || return 0
    text_before=${padded_detail%%"$field_start"*}
    text_after=${padded_detail#*"$field_start"}
    # What follows the value's closing space; that space pads the end.
    text_after=${text_after#* }
    RUN_DETAIL="$text_before $text_after"
    RUN_DETAIL=${RUN_DETAIL# }
    RUN_DETAIL=${RUN_DETAIL% }
}

# runs_beside_count — prints how many other runs claimed a slot as this call's
# run was admitted (ADMITTED_BESIDE_COUNT) or claim one now, whichever is more.
# A run that came and went between those two moments is not counted.
runs_beside_count() {
    local beside_count=${ADMITTED_BESIDE_COUNT:-0}
    read_claimed_runs "${CALL_RECORD-}"
    (( CLAIMED_RUN_COUNT > beside_count )) && beside_count=$CLAIMED_RUN_COUNT
    printf '%s' "$beside_count"
}

# admitted_how_text — prints, for the end event's detail, what the admission
# did that one run at a time would not have: `beside=N` when N other runs
# claimed a slot as this one was admitted or as it ended, whichever is more,
# `passed_head=1` when it started ahead of the head of the queue, and
# `behind_exclusive_s=N` when part of its wait was behind an exclusive run
# (waited_behind_exclusive_detail). Nothing for a run that had the slice to
# itself, went in its turn and waited behind no measurement (runs_beside_count).
admitted_how_text() {
    local beside_count how_text='' behind_exclusive_text
    beside_count=$(runs_beside_count)
    (( beside_count > 0 )) && how_text="beside=$beside_count"
    (( ${ADMITTED_PAST_HEAD:-0} )) && how_text+="${how_text:+ }passed_head=1"
    behind_exclusive_text=$(waited_behind_exclusive_detail)
    [[ -n $behind_exclusive_text ]] && how_text+="${how_text:+ }$behind_exclusive_text"
    printf '%s' "$how_text"
}

# journal_run_end EVENT EXIT LEFTOVERS — journals the run's one end event
# (ended, run-limit, starved, oom-kill or interrupted) with its exit status, how
# long it waited and ran, the reason it last waited on, LEFTOVERS, and the run's
# RUN_CONTAINED, RUN_PEAK_MIB and RUN_DETAIL, with how long it starved and what
# broke that time added (starved_time_text), how it was admitted
# (admitted_how_text), then what it left in memory, which is also said on stderr
# (report_left_in_memory), whichever way it ended.
journal_run_end() {
    local waited_seconds run_seconds
    add_run_detail "$(starved_time_text)"
    add_run_detail "$(admitted_how_text)"
    report_left_in_memory
    milliseconds_as_seconds waited_seconds "$WAITED_MS"
    milliseconds_as_seconds run_seconds "$RUN_MS"
    journal_append "$1" "${CALL_JOURNAL_FIELDS[@]}" "waited_s=$waited_seconds" \
        "reason=$WAIT_REASON_SHOWN" "exit=$2" "contained=${RUN_CONTAINED-}" \
        "run_s=$run_seconds" "peak_mib=${RUN_PEAK_MIB-}" "leftovers=$3" "detail=${RUN_DETAIL-}"
}

# end_run EVENT EXIT LEFTOVERS — journals the run's one end event
# (journal_run_end) and sets RUN_END_STATUS to EXIT, with interrupts held
# between the two: a signal landing after the line is written but before the
# status is set would otherwise journal `interrupted` as a second end event.
# A signal held meanwhile is handled once both are done (release_interrupts),
# as one arriving after the end event is.
end_run() {
    hold_interrupts
    journal_run_end "$1" "$2" "$3"
    RUN_END_STATUS=$2
    release_interrupts
}

# set_interrupt_traps — sets the traps for SIGTERM, SIGINT and SIGHUP to
# interrupt_call.
set_interrupt_traps() {
    trap 'interrupt_call TERM' TERM
    trap 'interrupt_call INT' INT
    trap 'interrupt_call HUP' HUP
}

# hold_interrupts — until release_interrupts, a SIGTERM, SIGINT or SIGHUP only
# records itself in HELD_INTERRUPT_SIGNAL. Bash runs a trap between commands,
# so a signal landing in a fork is then handled after the line that records
# the child's pid, never before it.
hold_interrupts() {
    HELD_INTERRUPT_SIGNAL=''
    trap 'HELD_INTERRUPT_SIGNAL=TERM' TERM
    trap 'HELD_INTERRUPT_SIGNAL=INT' INT
    trap 'HELD_INTERRUPT_SIGNAL=HUP' HUP
}

# release_interrupts — sets the interrupt traps again (set_interrupt_traps), and
# handles a signal held meanwhile (interrupt_call, which exits).
release_interrupts() {
    set_interrupt_traps
    if [[ -n $HELD_INTERRUPT_SIGNAL ]]; then
        interrupt_call "$HELD_INTERRUPT_SIGNAL"
    fi
}

# open_command_stdin VARIABLE — opens a descriptor for the run's child to read
# as its stdin and sets VARIABLE to its number: a copy of checks' own stdin (a
# background child's would be /dev/null), or /dev/null when checks was started
# with stdin closed (a `<&-` in a wrapper). A closed stdin means nothing to
# read, never a reason not to run, and the child is started all the same. Only
# when /dev/null cannot be opened either does bash print why; VARIABLE is then
# empty, the child's redirection fails, and the run ends non-zero.
open_command_stdin() {
    local stdin_variable_name=$1 command_stdin_fd=''
    # Its own error is no fault: a closed stdin is the case handled here.
    if ! { exec {command_stdin_fd}<&0; } 2>/dev/null; then
        exec {command_stdin_fd}</dev/null
    fi
    printf -v "$stdin_variable_name" '%s' "$command_stdin_fd"
}

# start_command_in_place ARGV... — starts ARGV as the run's child: stdin is
# checks' own (open_command_stdin), the slot's descriptor is closed, SIGINT and
# SIGQUIT are restored to what checks was given (bash ignores them in a
# background child), CHECKS_ADMITTED names the child itself, and setsid makes it
# the leader of a process group of its own (it is not one already, so setsid
# does not fork and the pid stays the group id). Interrupts are held from the
# fork until RUN_CHILD_PID is set, so a signal there cannot leave the child
# running unsupervised. Sets RUN_CHILD_PID.
start_command_in_place() {
    local stdin_fd
    open_command_stdin stdin_fd
    hold_interrupts
    (
        # The child's pid is read here, once: inside $(…) $BASHPID names the
        # substitution's own fork, whose start time can be a later tick.
        local admitted_child_pid=$BASHPID admitted_child_start
        # A start time that cannot be read is exported empty, never another
        # process's.
        admitted_child_start=$(pid_start_time "$admitted_child_pid") || admitted_child_start=''
        CHECKS_ADMITTED="pid:$admitted_child_pid:$admitted_child_start"
        export CHECKS_ADMITTED
        trap - INT QUIT
        exec setsid -- "$@"
    ) <&"$stdin_fd" {stdin_fd}<&- {SLOT_FD}>&- &
    RUN_CHILD_PID=$!
    exec {stdin_fd}<&-
    release_interrupts
}

# run_in_place RECORD REASON -- ARGV... — runs ARGV in place, uncontained, as
# the fallback for a run no scope holds; REASON says why, in the end event's
# detail. Marks RECORD in_place and records the child's pid and start time;
# waits poll by poll, adding each poll to RUN_MS; at MAX_RUN_MS sends SIGTERM
# to the child's group, SIGKILL SCOPE_STOP_TIMEOUT_S later. When the command
# returns by itself, whatever it left in its group is counted, stopped the
# same way, and said on stderr (leftovers_stopped_line). Journals the run's one
# end event last (end_run: `ended` with the leftovers counted, or `run-limit`),
# then removes RECORD. Returns the command's status, or 124 at the run limit.
run_in_place() {
    local record_path=$1 poll_start_us child_start leftover_count='' run_limit_seconds
    shift
    RUN_DETAIL=$1
    shift
    [[ ${1-} == -- ]] && shift
    RUN_CHILD_PID='' RUN_CHILD_REAPED=0 RUN_CHILD_STATUS='' RUN_MS=0 RUN_END_STATUS=''
    RUN_CONTAINED=$CONTAINED_IN_PLACE RUN_PEAK_MIB='' RUN_STOP_FUNCTION=stop_run_group

    start_command_in_place "$@"
    # A command that has already exited and been reaped has no start time to
    # read; its record then names no live child, which is the truth.
    child_start=$(pid_start_time "$RUN_CHILD_PID")
    record_set "$record_path" in_place "$RECORD_IN_PLACE_MARK" \
        child_pid "$RUN_CHILD_PID" child_start "$child_start" ||
        printf 'checks: the run record does not name the command: a waiter cannot see it if checks dies before it\n' >&2

    while (( ! RUN_CHILD_REAPED )); do
        poll_start_us=${EPOCHREALTIME/[.,]/}
        wait_on_child_and_timer "$POLL_MS"
        measure_poll_ms "$poll_start_us"
        RUN_MS=$(( RUN_MS + POLL_ELAPSED_MS ))
        if (( ! RUN_CHILD_REAPED && RUN_MS >= MAX_RUN_MS )); then
            milliseconds_as_seconds run_limit_seconds "$MAX_RUN_MS"
            printf 'checks: %s — stopped at the run limit of %s s\n' "$RUN_LABEL" "$run_limit_seconds" >&2
            stop_run_group TERM
            end_run run-limit "$RUN_LIMIT_STATUS" ''
            record_remove "$record_path"
            return "$RUN_LIMIT_STATUS"
        fi
    done

    if ! leftover_count=$(count_group_leftovers) || (( leftover_count > 0 )); then
        stop_run_group TERM
        # A count that could not be read is said by count_group_leftovers.
        if [[ -n $leftover_count ]]; then
            leftovers_stopped_line "$leftover_count"
        fi
    fi
    end_run ended "$RUN_CHILD_STATUS" "$leftover_count"
    record_remove "$record_path"
    return "$RUN_CHILD_STATUS"
}

# interrupt_call SIGNAL — the trap for SIGTERM, SIGINT and SIGHUP. Running:
# stops the run with its RUN_STOP_FUNCTION SIGNAL (in place, stop_run_group
# sends SIGNAL to the run's process group, never checks' own; in a scope, the
# scope is stopped), journals `interrupted` and removes the record, unless the
# stop failed: the record then stays as the witness of a run still alive.
# Waiting: removes the ticket and journals `interrupted`, with what it waited
# behind an exclusive run in its detail. Either way the timer
# is stopped first, and checks exits 128 + the signal. A second signal
# meanwhile does not restart this. Once the run's end event is journaled, a
# signal only removes the record and exits with the run's status: a run has
# one end event.
interrupt_call() {
    local signal_name=$1 signal_number interrupted_status waited_seconds
    trap : TERM INT HUP
    if [[ -n ${RUN_END_STATUS-} ]]; then
        record_remove "$CALL_RECORD"
        exit "$RUN_END_STATUS"
    fi
    signal_number=$(kill -l "$signal_name")
    interrupted_status=$(( SIGNAL_EXIT_BASE + signal_number ))
    stop_active_timer
    if [[ -n ${RUN_CHILD_PID-} ]]; then
        local run_was_stopped=1
        "$RUN_STOP_FUNCTION" "$signal_name" || run_was_stopped=0
        journal_run_end interrupted "$interrupted_status" ''
        (( run_was_stopped )) && record_remove "$CALL_RECORD"
        exit "$interrupted_status"
    fi
    [[ -z ${CALL_TICKET-} ]] || ticket_remove "$CALL_TICKET"
    milliseconds_as_seconds waited_seconds "${WAITED_MS:-0}"
    journal_append interrupted "${CALL_JOURNAL_FIELDS[@]}" "waited_s=$waited_seconds" \
        "reason=${WAIT_REASON_SHOWN-}" "exit=$interrupted_status" \
        "detail=$(waited_behind_exclusive_detail)"
    # After the line: a reader that sees a record go finds its end journaled.
    [[ -z ${CALL_RECORD-} ]] || record_remove "$CALL_RECORD"
    exit "$interrupted_status"
}
