# shellcheck shell=bash
#
# lib/journal.sh — the journal of `checks`: one tab-separated
# line per event at JOURNAL_PATH (docs/design.md, "Observability"). It carries the label,
# never the full command line, which can hold secrets in assignments, flags and
# URLs. Reads JOURNAL_PATH and STATE_DIR from checks_load_settings.

# Guarded as config.sh's constants are, so a second source does not fail.
if [[ $(declare -p JOURNAL_COLUMNS 2>/dev/null) != 'declare -ar'* ]]; then
    # The columns, in order. `time` and `event` are filled by journal_append;
    # every other column is a KEY its caller passes, empty when it passes none.
    readonly -a JOURNAL_COLUMNS=(time event kind label checkout pid need_mib waited_s reason
                                 exit contained run_s peak_mib leftovers detail)
    readonly JOURNAL_TIME_FORMAT='%Y-%m-%dT%H:%M:%S%z'
    readonly CURRENT_TIME=-1   # printf's %(…)T reads -1 as "now"
fi

# journal_append EVENT KEY=VALUE... — appends one line to the journal: the
# time, EVENT, then each column of JOURNAL_COLUMNS after those two from the
# KEY=VALUE pairs given (empty where none is). Every tab and newline in a field
# becomes a space, so one field never becomes two, nor one line two. Makes
# STATE_DIR when it is missing. The line is written by one printf to a file
# opened with >>, so concurrent calls never interleave within a line. Prints
# the reason and returns 1 for a KEY that is not a column, or when the journal
# cannot be written; else returns 0. STATE_DIR is made 0700, as the runtime
# directory is: its lines carry labels, checkout names and a hold's first line.
journal_append() {
    local event_name=$1
    shift
    local -A values_by_column=()
    local key_value column_key
    for key_value in "$@"; do
        column_key=${key_value%%=*}
        if [[ $key_value != *=* || $column_key == time || $column_key == event ||
              " ${JOURNAL_COLUMNS[*]} " != *" $column_key "* ]]; then
            printf 'checks: journal_append: not a journal column: %s\n' "$column_key" >&2
            return 1
        fi
        values_by_column[$column_key]=${key_value#*=}
    done

    local event_time
    printf -v event_time "%($JOURNAL_TIME_FORMAT)T" "$CURRENT_TIME"
    local -a fields=("$event_time" "$event_name")
    local column_name
    for column_name in "${JOURNAL_COLUMNS[@]:2}"; do
        fields+=("${values_by_column[$column_name]-}")
    done
    fields=("${fields[@]//[$'\t\n']/ }")

    local journal_line
    printf -v journal_line '%s\t' "${fields[@]}"
    journal_line=${journal_line%$'\t'}

    local mkdir_error
    # -m is meant for STATE_DIR alone: a parent made on the way (~/.local/state)
    # is shared with other programs, and gets the umask.
    # shellcheck disable=SC2174
    if [[ ! -d $STATE_DIR ]] && ! mkdir_error=$(mkdir -p -m 0700 -- "$STATE_DIR" 2>&1); then
        printf 'checks: could not make the journal directory %s: %s\n' "$STATE_DIR" "$mkdir_error" >&2
        return 1
    fi
    # A failed open is reported by bash itself, with the reason; this line says
    # what it was for.
    if ! printf '%s\n' "$journal_line" >>"$JOURNAL_PATH"; then
        printf 'checks: could not write the journal %s\n' "$JOURNAL_PATH" >&2
        return 1
    fi
}
