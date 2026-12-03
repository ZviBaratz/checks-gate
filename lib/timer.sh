# shellcheck shell=bash
#
# lib/timer.sh — the timer every wait of `checks` uses, and the
# poll arithmetic around it. A wait starts a timer (start_timer) and `wait`s on
# it, beside the run's child when one runs (wait_on_child_and_timer), so the
# traps of checks run at once on a signal; a wait that ended for another reason
# kills and reaps its timer (stop_active_timer). Waiting and running are counted
# poll by poll (measure_poll_ms), and shown in seconds or as an age.
#
# Reads POLL_MS and MILLISECONDS_PER_SECOND from config.sh, window_age_text from
# windows.sh, and from run.sh's run in place: RUN_CHILD_PID and
# RUN_CHILD_REAPED. Sets ACTIVE_TIMER_PID, POLL_ELAPSED_MS and, when the child
# ends, RUN_CHILD_REAPED and RUN_CHILD_STATUS.

# A poll adds at most this many poll intervals, so a suspend or a clock step
# cannot end a wait or a run at once.
readonly POLL_CLAMP_FACTOR=3
readonly MICROSECONDS_PER_MILLISECOND=1000
# wait's status when the pid it names is not a child it can wait for.
readonly WAIT_NO_SUCH_JOB_STATUS=127

# milliseconds_as_seconds VARIABLE MS — sets VARIABLE to MS milliseconds as
# seconds with three decimals (1500 is 1.500): what sleep takes and the journal
# records.
milliseconds_as_seconds() {
    printf -v "$1" '%d.%03d' "$(( $2 / MILLISECONDS_PER_SECOND ))" "$(( $2 % MILLISECONDS_PER_SECOND ))"
}

# milliseconds_as_age MS — prints MS as an age in its largest whole unit
# (window_age_text): 45s, 12m, 3h.
milliseconds_as_age() {
    window_age_text "$(( $1 / MILLISECONDS_PER_SECOND ))"
}

# start_timer SECONDS — starts a timer: a background subshell that closes every
# descriptor above 2 it inherited (the slot's, and any the caller passed, such
# as the fd 63 bash leaves open in a job whose stdout is a process
# substitution), puts 0, 1 and 2 on /dev/null, and execs `sleep SECONDS`. $! is
# its pid. It holds nothing of the caller's, so a caller reading checks' output
# never waits on it, and a killed checks never leaves the slot held by it.
# Always followed by `wait`, never by a foreground sleep.
start_timer() {
    local timer_seconds=$1
    (
        local inherited_fd_path inherited_fd
        for inherited_fd_path in /proc/self/fd/*; do
            inherited_fd=${inherited_fd_path##*/}
            if (( inherited_fd > 2 )); then
                exec {inherited_fd}>&-
            fi
        done
        exec </dev/null >/dev/null 2>&1
        exec sleep "$timer_seconds"
    ) &
}

# stop_active_timer — kills and reaps ACTIVE_TIMER_PID, when one runs, and
# clears it: a wait that ended for another reason never leaves its timer.
stop_active_timer() {
    [[ -n ${ACTIVE_TIMER_PID-} ]] || return 0
    # It may have ended on its own since: then there is nothing to kill, and
    # that is the outcome this wants. SIGTERM, since bash prints a job notice
    # for a child it reaps after a SIGKILL.
    kill "$ACTIVE_TIMER_PID" 2>/dev/null
    # A signal landing between a wait that reaped the timer and the line that
    # clears it brings us here for a timer already reaped: wait then says only
    # that it is not a child, which is no fault.
    wait "$ACTIVE_TIMER_PID" 2>/dev/null
    ACTIVE_TIMER_PID=''
}

# measure_poll_ms START_US — sets POLL_ELAPSED_MS to the milliseconds since
# START_US (an $EPOCHREALTIME in µs), clamped to 0 … POLL_CLAMP_FACTOR ×
# POLL_MS.
measure_poll_ms() {
    local elapsed_ms=$(( (${EPOCHREALTIME/[.,]/} - $1) / MICROSECONDS_PER_MILLISECOND ))
    local most_ms=$(( POLL_CLAMP_FACTOR * POLL_MS ))
    (( elapsed_ms < 0 )) && elapsed_ms=0
    (( elapsed_ms > most_ms )) && elapsed_ms=$most_ms
    # shellcheck disable=SC2034  # read by run.sh and admission.sh
    POLL_ELAPSED_MS=$elapsed_ms
}

# wait_on_child_and_timer TIMER_MS — starts a timer of TIMER_MS and waits until
# it or the run's child (RUN_CHILD_PID) ends; a signal whose trap returns also
# ends the wait. Whenever the timer is not what ended, it is killed and reaped.
# When the child ended, sets RUN_CHILD_REAPED=1 and RUN_CHILD_STATUS (its
# status, 128 + N when signal N killed it). Once the child is reaped it waits
# on the timer alone. Returns 0.
wait_on_child_and_timer() {
    local timer_seconds finished_pid='' wait_status
    milliseconds_as_seconds timer_seconds "$1"
    start_timer "$timer_seconds"
    ACTIVE_TIMER_PID=$!
    if (( RUN_CHILD_REAPED )); then
        wait "$ACTIVE_TIMER_PID"
        # Still running means a signal's trap ended the wait, not the timer.
        if kill -0 "$ACTIVE_TIMER_PID" 2>/dev/null; then
            stop_active_timer
        fi
        ACTIVE_TIMER_PID=''
        return 0
    fi
    wait -n -p finished_pid "$RUN_CHILD_PID" "$ACTIVE_TIMER_PID"
    wait_status=$?
    if [[ $finished_pid == "$ACTIVE_TIMER_PID" ]]; then
        ACTIVE_TIMER_PID=''
        return 0
    fi
    stop_active_timer
    if [[ $finished_pid == "$RUN_CHILD_PID" ]]; then
        RUN_CHILD_REAPED=1 RUN_CHILD_STATUS=$wait_status
    elif (( wait_status == WAIT_NO_SUCH_JOB_STATUS )); then
        # Neither is a job any more: take the child's status the plain way.
        wait "$RUN_CHILD_PID"
        # shellcheck disable=SC2034  # read by run.sh
        RUN_CHILD_STATUS=$?
        RUN_CHILD_REAPED=1
    fi
    return 0
}
