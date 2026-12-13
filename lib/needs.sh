# shellcheck shell=bash
#
# lib/needs.sh — a command's memory need, and the memory the
# machine has available (docs/design.md, "A command's need"). A call is admitted only when
# MemAvailable is at least MIN_AVAILABLE_MIB plus its need. The need is
# --needs-mib when the caller gives it (bin/checks handles that), else the
# seed table needs.tsv beside this file, else UNKNOWN_NEED_MIB. Stage one learns
# no need from its runs. Reads CHECKS_LIB_DIR and MEMINFO_PATH from config.sh.

readonly NEEDS_TABLE_PATH="$CHECKS_LIB_DIR/needs.tsv"
# One table line: a name (no tab, not starting with #), a tab, whole MiB.
readonly NEEDS_TABLE_LINE_PATTERN=$'^([^\t#][^\t]*)\t([0-9]+)$'
# /proc/meminfo reports memory in kB, which the kernel means as KiB.
readonly MEMINFO_KIB_PER_MIB=1024
readonly MEMINFO_AVAILABLE_KEY='MemAvailable:'
readonly MEMINFO_UNIT=kB

# load_known_needs VARIABLE — fills the associative array named VARIABLE (the
# caller declares it) from NEEDS_TABLE_PATH, name to MiB. Comment and blank
# lines are skipped. Prints the reason and returns 1 when the table cannot be
# read or holds a line that is not NAME<TAB>MiB.
load_known_needs() {
    local -n known_needs_by_name=$1
    local table_line line_number=0 need_text
    if [[ ! -r $NEEDS_TABLE_PATH ]]; then
        printf 'checks: the need table %s cannot be read\n' "$NEEDS_TABLE_PATH" >&2
        return 1
    fi
    while IFS= read -r table_line || [[ -n $table_line ]]; do
        line_number=$(( line_number + 1 ))
        [[ -z $table_line || $table_line == '#'* ]] && continue
        if [[ ! $table_line =~ $NEEDS_TABLE_LINE_PATTERN ]]; then
            printf 'checks: %s:%d is not NAME<TAB>MiB: %s\n' "$NEEDS_TABLE_PATH" "$line_number" "$table_line" >&2
            return 1
        fi
        # 10#: a value written with a leading zero is still decimal.
        need_text=${BASH_REMATCH[2]}
        # A nameref to the caller's associative array: the write lands there,
        # and its subscript is a name, not arithmetic.
        # shellcheck disable=SC2034,SC2004
        known_needs_by_name[${BASH_REMATCH[1]}]=$(( 10#$need_text ))
    done <"$NEEDS_TABLE_PATH"
}

# need_for_command ARGV... — prints the need of the command ARGV in MiB: the
# seed table's value for the first of these basenames it holds, else
# UNKNOWN_NEED_MIB. The words are those its label is made from
# (find_labelled_words in words.sh), past `env`, `timeout`, `systemd-run`,
# `bash` or `sh`, and `python -m`: the program's name, the script an
# interpreter runs, then the program's first argument. That last one only
# where no wrapper but `env` was crossed, as before: inside one,
# `timeout 60 make pre-commit` would claim what pre-commit needs. So
# `timeout 600 pre-commit run` needs what `pre-commit run` does. A `-c` string
# that runs more than its labelled command (after it, or by `source`, `.`,
# `command` or `trap` before it) needs UNKNOWN_NEED_MIB, as does a
# wrapper whose command cannot be told for certain: a need too small for what
# runs is the fault to avoid, a need too large only waits longer. A table that
# cannot be read is said on stderr and counts as no match, so the call waits
# for the larger, unknown need rather than failing. Returns 0.
need_for_command() {
    # As in command_label: the patterns the words are read with mean the same
    # in every locale.
    local LC_ALL=C
    local -A known_needs_mib=()
    if ! load_known_needs known_needs_mib; then
        # Lines read before the bad one are dropped too: a half-read table
        # would make the need depend on where the fault sits.
        known_needs_mib=()
        printf 'checks: every command is taken to need %s MiB until the need table is fixed\n' \
            "$UNKNOWN_NEED_MIB" >&2
    fi
    local -a LABEL_WORDS
    local LABEL_SCRIPT_NAME LABEL_COMMAND_IS_ALONE LABEL_PAST_WRAPPER
    find_labelled_words "$@"
    if (( ! LABEL_COMMAND_IS_ALONE )); then
        printf '%s\n' "$UNKNOWN_NEED_MIB"
        return 0
    fi
    local lookup_word word_name
    local -a lookup_words=("${LABEL_WORDS[0]-}" "$LABEL_SCRIPT_NAME")
    (( LABEL_PAST_WRAPPER )) || lookup_words+=("${LABEL_WORDS[1]-}")
    for lookup_word in "${lookup_words[@]}"; do
        [[ -n $lookup_word ]] || continue
        path_basename word_name "$lookup_word"
        [[ -n $word_name ]] || continue
        if [[ -n ${known_needs_mib[$word_name]-} ]]; then
            printf '%s\n' "${known_needs_mib[$word_name]}"
            return 0
        fi
    done
    printf '%s\n' "$UNKNOWN_NEED_MIB"
}

# memory_available_mib — prints MemAvailable from MEMINFO_PATH in whole MiB.
# Returns 1, printing nothing, when the file cannot be read or holds no
# MemAvailable line in kB: the caller says so, and a waiter keeps waiting.
memory_available_mib() {
    local meminfo_key meminfo_value meminfo_unit
    [[ -r $MEMINFO_PATH ]] || return 1
    while read -r meminfo_key meminfo_value meminfo_unit; do
        [[ $meminfo_key == "$MEMINFO_AVAILABLE_KEY" ]] || continue
        [[ $meminfo_value =~ ^[0-9]+$ && $meminfo_unit == "$MEMINFO_UNIT" ]] || return 1
        printf '%d\n' "$(( 10#$meminfo_value / MEMINFO_KIB_PER_MIB ))"
        return 0
    done <"$MEMINFO_PATH"
    return 1
}
