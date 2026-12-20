#!/usr/bin/env bash
# shellcheck disable=SC2016  # the backticks below are the skill's markdown, looked for as written
#
# scripts/test-skill.sh
# =====================
#
# State table for skills/checks/SKILL.md: the skill an agent reads before it calls `checks` says
# what the code does.
#
# - Every option and exit status the skill names is one the code has, and every one the code has for
#   a caller is in the skill's tables.
# - Every limit the skill states has a row of its own, is stated in that row's words once, and is the
#   value of its constant; a duration or an amount of memory with no row fails.
# - Every message of the gate the skill quotes is in the code, and every journal column it names is in
#   its place in JOURNAL_COLUMNS.
# - Its front matter stays plain: no `: ` or ` #` in the description.
# - Its description names every exit status of the code but 2 and 64, so a session whose call ends
#   with one is sent to the skill.
# - The phrases the skill reads a stop of the gate from are said by the code's stops alone: each opens
#   what follows the dash of a `checks:` line, and no other `checks:` line holds one. Every
#   `checks:` line of the code is read, and how many stops say each phrase is pinned. No other text
#   of the code holds one, such as the reason a waiting line quotes from a variable.
# - The code keeps the same phrases out of the labels and the holds its lines quote (STOP_PHRASES).
# - What is heavy (decision 187 (a) of the workflow review, 2026-12-18) has one home, the skill's
#   "Heavy" and "Light" lines. The Heavy line names the kinds of run that are heavy at 30 s or more, and
#   the kinds wrapped from the first run; the Light line says the rest. The description names the same
#   kinds, README.md and docs/guide.md hold the two lines as the skill has them, and none of the three
#   says the earlier list. A script reads the kinds as heavy_kinds and first_run_kinds do: the Heavy
#   bullet, its wrapped lines joined with one space (as bullet_line does), then its text after its
#   marker and before ", that runs 30 s or more.", cut at each ", " with a
#   leading "or " dropped; and the next sentence before " are wrapped from the first run", cut at each
#   ", " and " and ", its first letter in lower case.
# - Each of those rules is shown to fail: it is run on copies of the skill, and of the code, with one
#   thing changed.
#
# HERMETIC. It reads files of this checkout and writes copies in a temporary directory. The only
# thing it runs is `bin/checks --help`.
#
# WHAT IT CANNOT SEE. It compares names and numbers, never advice: a row that tells the caller the
# wrong thing to do on a right status passes. It knows a status of the code by its constant, and only
# by one whose name has STATUS, EXIT or EX as a word; a row holds the code to writing each status of two
# digits or more as one, but a bare one-digit `exit 3` is not seen. It knows a message the skill quotes
# by its words, between the skill's placeholders, so a short quote is found easily. It knows a stop of
# the gate by its shape, a phrase right after the line's dash: a line that is not a stop and is written
# that way is seen only by the pinned count of stops per phrase, so one that comes with a stop losing
# the same phrase passes. A phrase that a line puts together from two texts passes, and so does one in
# text that is not the code's, such as a path (scripts/test-checks.sh has the rows for a label, for
# a hold's first line and for an unparsable registry line). It knows a function that prints a
# `checks:` line around its text by a `printf` of `checks:` that is given "$1".
#
# Requires: bash >= 5.1.
#
# Usage: scripts/test-skill.sh
# Exit:  0 every row passed, 1 a row failed, 2 could not run.

set -uo pipefail
# One order for every sort, and lengths in bytes.
export LC_ALL=C

REPOSITORY_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
SKILL_NAME=checks
SKILL_FILE="$REPOSITORY_DIR/skills/$SKILL_NAME/SKILL.md"

# An option `checks` gives only to itself: its inner stage is started with it.
INTERNAL_OPTIONS=(--in-scope)
# Options of other programs, in the skill's examples.
OTHER_PROGRAMS_OPTIONS=(--all-files)
# Constants that hold what another program, or a builtin of bash, returned. No caller of `checks`
# gets them.
OTHER_PROGRAMS_STATUS_CONSTANTS=(FLOCK_CONFLICT_STATUS SYSTEMCTL_NOT_LOADED_STATUS WAIT_NO_SUCH_JOB_STATUS)
# The statuses of the code the description need not name: --status's 2, and 64, a call written wrong.
STATUSES_THE_DESCRIPTION_LEAVES_OUT=(2 64)
# In the skill, a whole number in this range is an exit status, and nothing else is written as one.
LOWEST_STATUS_IN_PROSE=64
HIGHEST_STATUS=255
# What the skill's front matter may hold: the limit of the skill format.
MAX_DESCRIPTION_BYTES=1024
# What would end or cut the description's plain YAML scalar.
FRONT_MATTER_BREAK_PATTERN=': | #'
# The case label that catches every unknown option.
CATCH_ALL_OPTION_LABEL='-*'
# Words that begin a command in the skill's prose: a quoted span that starts with one is a command,
# not a message of the gate.
COMMAND_WORDS=(checks bash set pre-commit timeout tail make awk)
# In a quoted message, what stands for a value: a word in capitals (N, PATH, LABEL) or an ellipsis.
MESSAGE_PLACEHOLDER_PATTERN='\b[A-Z]+\b|…'
# The words that open the skill's sentence naming the phrases a stop of the gate says.
STOP_SENTENCE_MARKER='The gate refused or stopped the call only when one says'
# What stands right before a stop's phrase: the dash that follows the run's label.
STOP_PHRASE_PREFIX='— '
# Code that prints a `checks:` line itself: a printf whose format begins with it, in either quote.
CHECKS_PRINTF_PATTERN="printf ['\"]checks: "
# The functions that print a `checks:` line around the text they are given, each with what its line
# puts before that text. A row holds this list to the code.
CHECKS_LINE_FUNCTIONS=(
    'admission_notice_line|checks: %s — '
    'give_up_line|checks: '
    'usage_error|checks: '
)
# A `checks: ` in the code that is no line on stderr: the description of a run's systemd scope.
NOT_A_CHECKS_LINE_PATTERN='scope_description="checks: '
# How many `checks:` lines of the code say each stop phrase right after their dash. A stop added,
# dropped or reworded changes it, and the change is made here on purpose.
EXPECTED_STOPS_PER_PHRASE='not run=3;stopped at the run limit=2;stopped: starved=1;killed=3;'
# The code's own list of those phrases, which it keeps out of labels and of a hold's quoted line.
CODE_STOP_PHRASES_DECLARATION='readonly -a STOP_PHRASES=('
# Lines of the code that hold a stop phrase and are printed in no `checks:` line: that list, and the
# exit statuses in the usage.
NOT_LINE_TEXTS_WITH_STOP_PHRASE=(
    "$CODE_STOP_PHRASES_DECLARATION"
    'not rerun COMMAND without checks); 124 stopped at the run limit; 122 stopped'
)
# The words that open the skill's list of journal columns.
JOURNAL_LEGEND_MARKER='Its columns:'
# What is heavy: the skill's two lines that say it, which README.md and docs/guide.md hold as they are.
DOCUMENTS_WITH_THE_LIST=(README.md docs/guide.md)
HEAVY_LINE_MARKER='- **Heavy:** '
LIGHT_LINE_MARKER='- **Light:** '
# The time at which a run of a heavy kind is heavy, in the words of the three texts.
HEAVY_THRESHOLD_WORDS='30 s'
# What ends the Heavy line's list of heavy kinds, and the next sentence's list of kinds wrapped from the
# first run.
HEAVY_KINDS_END=", that runs $HEAVY_THRESHOLD_WORDS or more."
FIRST_RUN_KINDS_END=' are wrapped from the first run'
# The rest of the Heavy line, after the kinds wrapped from the first run.
HEAVY_LINE_TAIL=', anything else once the hook has named it.'
# The kinds of decision 187 (a), in its words: the names the hook and the rule carry.
EXPECTED_HEAVY_KINDS='a test run;a build;a linter or type-check;`pre-commit` on all files;'
EXPECTED_FIRST_RUN_KINDS='a whole suite;a build;a type-check of the tree;`pre-commit` on all files;'
EXPECTED_LIGHT_LINE="${LIGHT_LINE_MARKER}under $HEAVY_THRESHOLD_WORDS, whatever its kind. What a session has seen end well under $HEAVY_THRESHOLD_WORDS it runs directly."
# What the description says right after the Heavy line's kinds.
DESCRIPTION_THRESHOLD_WORDS=", which is heavy when it runs $HEAVY_THRESHOLD_WORDS or more"
# The list before decision 187 (a): a linter over the tree heavy at any length, one test file light.
EARLIER_LIST_PHRASES=('a linter over the tree' 'a linter over a whole tree' 'one test file' 'a linter on one file')
# A limit in words: an amount of memory, a duration, or a number of four digits or more.
LIMIT_PHRASE_PATTERN='[0-9]+ ?(MiB|GiB)\b|\b(half an|an|one|two|three|four|five|six|ten|twenty|thirty|[0-9]+) (hours?|minutes?|seconds?)\b|\bthe hour\b|\b[0-9]{4,}\b'
# Each statement of a limit in the skill: its constant, the constant's value, and the words, which
# occur once in the skill.
LIMITS=(
    'MAX_NEED_MIB|8192|At most 8192'
    'UNKNOWN_NEED_MIB|1536|any other 1536 MiB'
    'RUNS_BUDGET_MIB|6144|a budget of 6144 MiB'
    'MIN_AVAILABLE_MIB|2048|2048 MiB plus its need'
    'SLOTS|2|Two runs are live at once'
    'MAX_PASSED_S|600|may pass it for ten minutes'
    'MAX_WAIT_S|3600|The wait alone can be an hour'
    'MAX_WAIT_S|3600|it waited an hour'
    'MAX_WAIT_S|3600|No option waits longer than the hour'
    'MAX_RUN_S|7200|the run limit of two hours'
    'MAX_STARVED_S|600|starved of memory for ten minutes'
    'SLICE_MEMORY_HIGH_GIB|6|slows down above 6 GiB'
    'SLICE_MEMORY_MAX_GIB|8|killed at 8 GiB'
    'SLICE_MEMORY_MAX_GIB|8|at the 8 GiB ceiling'
)

PASS=0; FAIL=0
ok()    { printf '  \033[0;32m✓\033[0m %s\n' "$*"; PASS=$((PASS+1)); }
bad()   { printf '  \033[1;31m✗\033[0m %s\n' "$*"; FAIL=$((FAIL+1)); }
check() { if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1 — expected '$3', got '$2'"; fi; }
fatal() { printf '\033[1;31mFATAL\033[0m: %s\n' "$*" >&2; exit 2; }

[[ -r "$SKILL_FILE" ]] || fatal "not readable: $SKILL_FILE"
[[ -r "$REPOSITORY_DIR/bin/checks" ]] || fatal "not readable: $REPOSITORY_DIR/bin/checks"

T="$(mktemp -d)" || fatal "cannot create a temp dir"
trap 'rm -rf "$T"' EXIT

# --- what the code has -----------------------------------------------------------

# is_listed WORD LIST... — succeeds when WORD is one of LIST.
is_listed() {
    local word=$1 listed
    shift
    for listed in "$@"; do
        [[ $word == "$listed" ]] && return 0
    done
    return 1
}

# code_options TREE — prints each option a caller may give, one a line: every label that begins with
# `-` of the case in TREE/bin/checks's parse_arguments, each alternative of a `|` on its own and
# without an `=…` pattern, but for the catch-all and the internal ones.
code_options() {
    local label option
    sed -n '/^parse_arguments() {/,/^}/p' "$1/bin/checks" |
        grep -oE '^ +-[^ )]*\)' | tr -d ' )' |
        while IFS= read -r label; do
            [[ $label == "$CATCH_ALL_OPTION_LABEL" ]] || tr '|' '\n' <<< "$label"
        done | sed -E 's/=.*//' |
        while IFS= read -r option; do
            is_listed "$option" "${INTERNAL_OPTIONS[@]}" || printf '%s\n' "$option"
        done
}

# code_statuses TREE — prints each exit status of the gate's own, one a line: the constants of
# TREE/bin/checks and TREE/lib whose name says status or exit, and SIGNAL_EXIT_BASE plus each signal
# set_interrupt_traps traps.
code_statuses() {
    local declaration constant_name signal_name signal_base
    grep -hoE '\b([A-Z]+_)*(STATUS|EXIT|EX)(_[A-Z]+)*=[0-9]+\b' "$1/bin/checks" "$1"/lib/*.sh |
        while IFS= read -r declaration; do
            constant_name=${declaration%%=*}
            is_listed "$constant_name" SIGNAL_EXIT_BASE "${OTHER_PROGRAMS_STATUS_CONSTANTS[@]}" ||
                printf '%s\n' "${declaration#*=}"
        done | sort -un
    signal_base=$(sed -nE 's/^readonly SIGNAL_EXIT_BASE=([0-9]+)$/\1/p' "$1/lib/run.sh")
    sed -n '/^set_interrupt_traps() {/,/^}/p' "$1/lib/run.sh" |
        sed -nE "s/^ +trap '[^']*' ([A-Z0-9]+)$/\1/p" |
        while IFS= read -r signal_name; do
            printf '%s\n' "$(( signal_base + $(kill -l "$signal_name") ))"
        done
}

# --- what the skill says -----------------------------------------------------------

# first_cells FILE — prints the first cell of every table row of FILE.
first_cells() {
    sed -nE 's/^\| *([^|]*[^| ]) *\|.*/\1/p' "$1"
}

# table_options FILE — prints each option in a first cell of FILE's tables, `--` among them.
table_options() {
    first_cells "$1" | grep -oE '`-[^`]*`' | grep -oE -- '-[a-z0-9-]+'
}

# skill_options FILE — prints every option FILE names: each in a first cell, and each long one
# anywhere that is not another program's.
skill_options() {
    local option
    {
        table_options "$1"
        grep -oE -- '(^|[^A-Za-z0-9-])--[a-z][a-z0-9-]*' "$1" | grep -oE -- '--[a-z][a-z0-9-]*'
    } | sort -u | while IFS= read -r option; do
        is_listed "$option" "${OTHER_PROGRAMS_OPTIONS[@]}" || printf '%s\n' "$option"
    done
}

# skill_statuses FILE — prints every exit status FILE names: each whole number from
# LOWEST_STATUS_IN_PROSE to HIGHEST_STATUS, and each number after `status` or `exits`.
skill_statuses() {
    local number
    {
        grep -oE '\b[0-9]+\b' "$1" | while IFS= read -r number; do
            (( 10#$number >= LOWEST_STATUS_IN_PROSE && 10#$number <= HIGHEST_STATUS )) && printf '%s\n' "$number"
        done
        grep -oiE '\b(status|exits?) [0-9]+\b' "$1" | grep -oE '[0-9]+'
    } | sort -un
}

# skill_table_statuses FILE — prints the statuses a caller finds in FILE's tables: in a first cell,
# after `Exits` in an option's row, and the signals' in the row of 128 + N.
skill_table_statuses() {
    first_cells "$1" | grep -oE '^\**[0-9]+\**$' | tr -d '*'
    sed -nE 's/^\| `--.*Exits ([0-9]+) .*/\1/p' "$1"
    grep -E '^\| \**128 \+ N\**' "$1" | grep -oE '\b[0-9]+\b'
}

# --- the comparisons: each prints one line a problem, and nothing when there is none ----

# missing_from WHAT HAVE WANT — for each line of WANT that is no line of HAVE, prints WHAT and it.
missing_from() {
    local wanted
    while IFS= read -r wanted; do
        [[ -z $wanted ]] || grep -qxF -- "$wanted" <<< "$2" || printf '%s %s\n' "$1" "$wanted"
    done <<< "$3"
}

# option_problems SKILL TREE
option_problems() {
    local in_code in_skill in_tables
    in_code=$(code_options "$2") in_skill=$(skill_options "$1")
    in_tables=$(table_options "$1")
    missing_from 'not in the code:' "$in_code" "$in_skill"
    missing_from 'not in the skill:' "$in_tables" "$in_code"
}

# status_problems SKILL TREE
status_problems() {
    local in_code signal_base=128
    in_code=$(code_statuses "$2")
    missing_from 'not in the code:' "$in_code"$'\n'"$signal_base" "$(skill_statuses "$1")"
    missing_from 'not in the skill:' "$(skill_table_statuses "$1")" "$in_code"
}

# constant_value TREE NAME — prints the value lib/config.sh gives NAME.
constant_value() {
    sed -nE "s/^ *readonly $2=([0-9]+)$/\1/p" "$1/lib/config.sh"
}

# limit_row_problems SKILL TREE LIMIT — LIMIT is a line of LIMITS: its constant is not its value in
# TREE, or its words are not in SKILL exactly once.
limit_row_problems() {
    local constant_name expected_value words actual_value occurrences
    IFS='|' read -r constant_name expected_value words <<< "$3"
    actual_value=$(constant_value "$2" "$constant_name")
    [[ $actual_value == "$expected_value" ]] ||
        printf '%s is %s, not %s: %s\n' "$constant_name" "${actual_value:-unset}" "$expected_value" "$words"
    occurrences=$(grep -oF -- "$words" "$1" | wc -l)
    (( occurrences == 1 )) || printf 'stated %s times: %s\n' "$occurrences" "$words"
}

# unlisted_limits SKILL — prints each limit in words (LIMIT_PHRASE_PATTERN) that SKILL states outside
# the words of every line of LIMITS.
unlisted_limits() {
    local remaining_text limit words
    remaining_text=$(< "$1")
    for limit in "${LIMITS[@]}"; do
        words=${limit##*|}
        remaining_text=${remaining_text//"$words"/}
    done
    grep -oE -- "$LIMIT_PHRASE_PATTERN" <<< "$remaining_text" | sed 's/^/no row: /'
}

# limit_problems SKILL TREE — every row of LIMITS, then the limits with none.
limit_problems() {
    local limit
    for limit in "${LIMITS[@]}"; do
        limit_row_problems "$1" "$2" "$limit"
    done
    unlisted_limits "$1"
}

# prose_spans FILE — prints each `quoted` span of FILE outside its fenced code.
prose_spans() {
    awk '/^ *```/ { fenced = !fenced; next } !fenced' "$1" | grep -oE '`[^`]+`' | tr -d '`'
}

# message_problems SKILL TREE — prints each message of the gate SKILL quotes that TREE's code, its
# comments left out, does not hold: a quoted span that is not an option, a path or a command, is
# cut at its placeholders, and each piece must be in the code.
message_problems() {
    local code_text span first_word fragment
    code_text=$(grep -hv '^[[:space:]]*#' "$2/bin/checks" "$2"/lib/*.sh)
    prose_spans "$1" | sort -u | while IFS= read -r span; do
        [[ $span == -* || $span == /* ]] && continue
        first_word=${span%% *}
        is_listed "$first_word" "${COMMAND_WORDS[@]}" && continue
        while IFS= read -r fragment; do
            fragment=$(sed -E 's/^ +//; s/ +$//' <<< "$fragment")
            if [[ -n $fragment ]] && ! grep -qF -- "$fragment" <<< "$code_text"; then
                printf 'not in the code: %s\n' "$span"
                break
            fi
        done < <(sed -E "s/$MESSAGE_PLACEHOLDER_PATTERN/\n/g" <<< "$span")
    done
}

# journal_columns TREE — prints the names of TREE's JOURNAL_COLUMNS, one a line, in order.
journal_columns() {
    sed -n '/readonly -a JOURNAL_COLUMNS=(/,/)/p' "$1/lib/journal.sh" |
        sed -E 's/.*\(//; s/\).*//' | tr -s ' \t' '\n' | grep -v '^$'
}

# legend_columns FILE — prints `NUMBER NAME` for each journal column in FILE's list after
# JOURNAL_LEGEND_MARKER.
legend_columns() {
    grep -F -- "$JOURNAL_LEGEND_MARKER" "$1" | grep -oE '\b[0-9]+ [a-z_]+'
}

# awk_columns FILE — prints `NUMBER NAME` for each column FILE's awk reads: each `"name", $N` it
# prints, the one it tests for an event and the one it tests for a label.
awk_columns() {
    grep -oE '"[a-z_]+", \$[0-9]+' "$1" | sed -E 's/"([a-z_]+)", \$([0-9]+)/\2 \1/'
    grep -oE '\$[0-9]+ ~ /\^\(ended' "$1" | sed -E 's/^\$([0-9]+).*/\1 event/'
    grep -oE '\$[0-9]+ == "' "$1" | sed -E 's/^\$([0-9]+).*/\1 label/'
}

# column_problems SKILL TREE — prints each column SKILL names at a place TREE's journal does not
# give it, and says so when SKILL's awk reads a column in a way awk_columns does not know.
column_problems() {
    local number name columns_read columns_known
    local -a columns
    mapfile -t columns < <(journal_columns "$2")
    while read -r number name; do
        [[ ${columns[number - 1]-} == "$name" ]] || printf 'column %s is not %s\n' "$number" "$name"
    done < <(legend_columns "$1"; awk_columns "$1")
    columns_read=$(grep -oE '\$[0-9]+' "$1" | wc -l)
    columns_known=$(awk_columns "$1" | wc -l)
    (( columns_read == columns_known )) || printf 'the awk reads %s columns, %s by a known name\n' "$columns_read" "$columns_known"
}

# stop_phrases FILE — prints each phrase FILE's sentence after STOP_SENTENCE_MARKER quotes, one a
# line: the phrases a stop of the gate says.
stop_phrases() {
    local skill_text sentence
    skill_text=$(tr '\n' ' ' < "$1")
    [[ $skill_text == *"$STOP_SENTENCE_MARKER"* ]] || return 0
    sentence=${skill_text#*"$STOP_SENTENCE_MARKER"}
    sentence=${sentence%%.*}
    grep -oE '`[^`]+`' <<< "$sentence" | tr -d '`'
}

# code_files TREE — prints the path of each file of TREE's code, one a line.
code_files() {
    printf '%s\n' "$1"/bin/* "$1"/lib/*.sh
}

# checks_line_pattern — prints the pattern of a line of code that prints a `checks:` line: a printf
# of one, or a call of a function of CHECKS_LINE_FUNCTIONS with its text.
checks_line_pattern() {
    local function_entry function_names=''
    for function_entry in "${CHECKS_LINE_FUNCTIONS[@]}"; do
        function_names+="${function_names:+|}${function_entry%%|*}"
    done
    printf '%s|(%s) "' "$CHECKS_PRINTF_PATTERN" "$function_names"
}

# checks_line_templates TREE — prints, for each place in TREE's code that prints a `checks:` line,
# its place (PATH:LINE, PATH from TREE), a tab and the line as it is printed: a printf's format as
# written, and a call's text after what the called function puts before it.
checks_line_templates() {
    local match location code_line function_entry function_call
    local -a code_paths
    mapfile -t code_paths < <(code_files "$1")
    grep -nE -- "$(checks_line_pattern)" "${code_paths[@]}" |
        while IFS= read -r match; do
            location=${match#"$1/"}
            location=${location%%:*}:$(cut -d: -f2 <<< "$match")
            code_line=$(cut -d: -f3- <<< "$match")
            [[ $code_line =~ ^[[:space:]]*# ]] && continue
            for function_entry in "${CHECKS_LINE_FUNCTIONS[@]}"; do
                function_call="${function_entry%%|*} \""
                code_line=${code_line/"$function_call"/${function_entry#*|}}
            done
            printf '%s\t%s\n' "$location" "$code_line"
        done
}

# checks_line_function_problems TREE — prints each function of TREE's code that prints a `checks:`
# line around the text it is given ("$1") and is not in CHECKS_LINE_FUNCTIONS, and each one there
# that does not.
checks_line_function_problems() {
    local -a code_paths
    mapfile -t code_paths < <(code_files "$1")
    local printing_functions listed_functions function_entry
    printing_functions=$(awk -v printf_pattern="$CHECKS_PRINTF_PATTERN" '
        /^[a-z_]+\(\) \{/ { function_name = $1; sub(/\(\)$/, "", function_name) }
        $0 ~ printf_pattern && /"\$1"/ { print function_name }' "${code_paths[@]}" | sort -u)
    listed_functions=$(for function_entry in "${CHECKS_LINE_FUNCTIONS[@]}"; do
        printf '%s\n' "${function_entry%%|*}"
    done | sort -u)
    comm -23 <(printf '%s\n' "$printing_functions") <(printf '%s\n' "$listed_functions") |
        sed 's/^/not in CHECKS_LINE_FUNCTIONS: /'
    comm -13 <(printf '%s\n' "$printing_functions") <(printf '%s\n' "$listed_functions") |
        sed 's/^/prints no checks: line: /'
}

# unread_checks_lines TREE — prints the place of each line of TREE's code, outside a comment, that
# holds `checks: ` and is not one checks_line_templates reads (NOT_A_CHECKS_LINE_PATTERN left out).
unread_checks_lines() {
    local -a code_paths
    mapfile -t code_paths < <(code_files "$1")
    local read_places
    read_places=$(checks_line_templates "$1" | cut -f1)
    grep -nF -- 'checks: ' "${code_paths[@]}" | grep -vE '^[^:]+:[0-9]+:[[:space:]]*#' |
        grep -vF -- "$NOT_A_CHECKS_LINE_PATTERN" | cut -d: -f1,2 | sed "s|^$1/||" |
        while IFS= read -r place; do
            grep -qxF -- "$place" <<< "$read_places" || printf 'not read: %s\n' "$place"
        done
}

# stops_per_phrase SKILL TREE — prints, for each phrase of SKILL's stops, how many `checks:` lines of
# TREE say it right after their dash: `PHRASE=N;`, on one line.
stops_per_phrase() {
    local phrase
    local -a templates
    mapfile -t templates < <(checks_line_templates "$2" | cut -f2)
    while IFS= read -r phrase; do
        printf '%s=%s;' "$phrase" "$(printf '%s\n' "${templates[@]}" | grep -cF -- "$STOP_PHRASE_PREFIX$phrase")"
    done < <(stop_phrases "$1")
}

# stop_phrase_problems SKILL TREE — prints each phrase of SKILL's stops that no `checks:` line of
# TREE says right after its dash, and each `checks:` line of TREE that holds such a phrase anywhere
# else, in any letter case: a line that is not a stop and would be read as one. A stop says its phrase
# in the skill's own case.
stop_phrase_problems() {
    local -a phrases templates
    local phrase template location stops_saying_it occurrences occurrences_as_stop
    mapfile -t phrases < <(stop_phrases "$1")
    (( ${#phrases[@]} > 0 )) || printf 'the skill names no stop phrase after: %s\n' "$STOP_SENTENCE_MARKER"
    mapfile -t templates < <(checks_line_templates "$2")
    for phrase in "${phrases[@]}"; do
        stops_saying_it=0
        for template in "${templates[@]}"; do
            location=${template%%$'\t'*}
            template=${template#*$'\t'}
            occurrences=$(grep -oiF -- "$phrase" <<< "$template" | wc -l)
            occurrences_as_stop=$(grep -oF -- "$STOP_PHRASE_PREFIX$phrase" <<< "$template" | wc -l)
            (( occurrences_as_stop > 0 )) && stops_saying_it=$((stops_saying_it + 1))
            (( occurrences == occurrences_as_stop )) ||
                printf 'not a stop, and says %s: %s\n' "$phrase" "$location"
        done
        (( stops_saying_it > 0 )) || printf 'no stop of the code says: %s\n' "$phrase"
    done
}

# code_stop_phrases TREE — prints each phrase of TREE's STOP_PHRASES, one a line.
code_stop_phrases() {
    grep -F -- "$CODE_STOP_PHRASES_DECLARATION" "$1/lib/words.sh" | grep -oE "'[^']+'" | tr -d "'"
}

# stray_stop_phrases SKILL TREE — prints the place of each line of TREE's code, outside a comment,
# that holds a phrase of SKILL's stops, in any letter case, and is neither a place
# checks_line_templates reads, which stop_phrase_problems judges, nor one of
# NOT_LINE_TEXTS_WITH_STOP_PHRASE: a text that can reach a `checks:` line through a variable, as the
# reason of a wait does.
stray_stop_phrases() {
    local -a code_paths
    mapfile -t code_paths < <(code_files "$2")
    local read_places place
    read_places=$(checks_line_templates "$2" | cut -f1)
    grep -niF -- "$(stop_phrases "$1")" "${code_paths[@]}" | grep -vE '^[^:]+:[0-9]+:[[:space:]]*#' |
        grep -vF -- "$(printf '%s\n' "${NOT_LINE_TEXTS_WITH_STOP_PHRASE[@]}")" |
        cut -d: -f1,2 | sed "s|^$2/||" |
        while IFS= read -r place; do
            grep -qxF -- "$place" <<< "$read_places" || printf 'a stop phrase in another text: %s\n' "$place"
        done
}

# without_line_numbers — reads problem lines and drops each PATH:LINE's line number, so a row's
# expected text does not move with the code.
without_line_numbers() {
    sed -E 's/(\.sh|bin\/checks):[0-9]+$/\1/'
}

# front_matter_problems FILE — says so when FILE's description holds what ends or cuts a plain YAML
# scalar.
front_matter_problems() {
    local description
    description=$(sed -nE '2,/^---$/s/^description: (.+)$/\1/p' "$1")
    grep -qE -- "$FRONT_MATTER_BREAK_PATTERN" <<< "$description" &&
        printf 'the description is not plain YAML: %s\n' "$(grep -oE -- "$FRONT_MATTER_BREAK_PATTERN" <<< "$description" | head -n 1)"
}

# --- what is heavy ------------------------------------------------------------------

# bullet_line FILE MARKER — prints each bullet of FILE, outside its fenced code, that opens with MARKER,
# its continuation lines joined to it with one space.
bullet_line() {
    awk -v marker="$2" '
        collecting {
            if ($0 ~ /^  +[^ -]/) { continuation = $0; sub(/^ +/, "", continuation); text = text " " continuation; next }
            print text; collecting = 0
        }
        /^ *```/ { fenced = !fenced; next }
        !fenced && index($0, marker) == 1 { text = $0; collecting = 1 }
        END { if (collecting) print text }' "$1"
}

# heavy_kinds_text FILE — prints the Heavy line's list of heavy kinds as written, or nothing when the
# line does not say it.
heavy_kinds_text() {
    local heavy_line
    heavy_line=$(bullet_line "$1" "$HEAVY_LINE_MARKER")
    [[ $heavy_line == "$HEAVY_LINE_MARKER"*"$HEAVY_KINDS_END"* ]] || return 0
    heavy_line=${heavy_line#"$HEAVY_LINE_MARKER"}
    printf '%s\n' "${heavy_line%%"$HEAVY_KINDS_END"*}"
}

# heavy_kinds FILE — prints each heavy kind the Heavy line names, one a line.
heavy_kinds() {
    heavy_kinds_text "$1" | sed -E 's/, /\n/g' | sed -E 's/^or //'
}

# first_run_kinds FILE — prints each kind the Heavy line wraps from the first run, one a line, its
# first letter in lower case.
first_run_kinds() {
    local heavy_line kind
    heavy_line=$(bullet_line "$1" "$HEAVY_LINE_MARKER")
    [[ $heavy_line == *"$HEAVY_KINDS_END "*"$FIRST_RUN_KINDS_END"* ]] || return 0
    heavy_line=${heavy_line#*"$HEAVY_KINDS_END "}
    heavy_line=${heavy_line%%"$FIRST_RUN_KINDS_END"*}
    while IFS= read -r kind; do
        printf '%s\n' "${kind,}"
    done < <(sed -E 's/, | and /\n/g' <<< "$heavy_line")
}

# heavy_line_problems FILE — prints one line for each part of the Heavy and Light lines that is not
# what decision 187 (a) says, besides the kinds.
heavy_line_problems() {
    [[ $(bullet_line "$1" "$HEAVY_LINE_MARKER") == *"$FIRST_RUN_KINDS_END$HEAVY_LINE_TAIL" ]] ||
        printf 'the Heavy line does not end: %s\n' "$FIRST_RUN_KINDS_END$HEAVY_LINE_TAIL"
    [[ $(bullet_line "$1" "$LIGHT_LINE_MARKER") == "$EXPECTED_LIGHT_LINE" ]] ||
        printf 'the Light line is not: %s\n' "$EXPECTED_LIGHT_LINE"
}

# description_list_problems SKILL — prints a line when SKILL's description does not name the Heavy
# line's kinds, as written there, and the time at which they are heavy.
description_list_problems() {
    local description kinds_text
    description=$(sed -nE '2,/^---$/s/^description: (.+)$/\1/p' "$1")
    kinds_text=$(heavy_kinds_text "$1")
    [[ -n $kinds_text && $description == *"$kinds_text$DESCRIPTION_THRESHOLD_WORDS"* ]] ||
        printf 'the description does not say: %s\n' "$kinds_text$DESCRIPTION_THRESHOLD_WORDS"
}

# description_status_problems SKILL TREE — prints each status of TREE's code that SKILL's description
# does not name, but those of STATUSES_THE_DESCRIPTION_LEAVES_OUT: a session whose call ends with one
# is sent to the skill by its description alone.
description_status_problems() {
    local description status
    description=$(sed -nE '2,/^---$/s/^description: (.+)$/\1/p' "$1")
    while IFS= read -r status; do
        is_listed "$status" "${STATUSES_THE_DESCRIPTION_LEAVES_OUT[@]}" && continue
        [[ $description =~ (^|[^0-9])$status([^0-9]|$) ]] || printf 'the description does not name: %s\n' "$status"
    done < <(code_statuses "$2" | sort -un)
}

# list_copy_problems SKILL DOCUMENT — prints a line for each of the skill's Heavy and Light lines that
# DOCUMENT does not hold as SKILL has it, once.
list_copy_problems() {
    local marker
    for marker in "$HEAVY_LINE_MARKER" "$LIGHT_LINE_MARKER"; do
        [[ $(bullet_line "$2" "$marker") == "$(bullet_line "$1" "$marker")" ]] ||
            printf 'not as the skill has it: %s\n' "$marker"
    done
}

# earlier_list_phrases FILE — prints each phrase of the list before decision 187 (a) that FILE holds.
earlier_list_phrases() {
    local phrase
    for phrase in "${EARLIER_LIST_PHRASES[@]}"; do
        grep -qiF -- "$phrase" "$1" && printf 'says the earlier list: %s\n' "$phrase"
    done
    return 0
}

# --- copies with one thing changed -----------------------------------------------------

# changed_skill SED_EXPRESSION — prints the path of a copy of the skill changed by SED_EXPRESSION.
# A change that changes nothing stops the table: its row would pass without testing anything.
changed_skill() {
    sed -E "$1" "$SKILL_FILE" > "$T/SKILL.md"
    if cmp -s "$SKILL_FILE" "$T/SKILL.md"; then
        printf 'changed nothing: %s\n' "$1" >&2
        return 1
    fi
    printf '%s' "$T/SKILL.md"
}

# changed_tree FILE SED_EXPRESSION — prints the path of a copy of bin/ and lib/ with FILE changed.
changed_tree() {
    rm -rf "$T/tree"
    mkdir "$T/tree" && cp -R "$REPOSITORY_DIR/bin" "$REPOSITORY_DIR/lib" "$T/tree/" || return 1
    sed -E "$2" "$REPOSITORY_DIR/$1" > "$T/tree/$1"
    if cmp -s "$REPOSITORY_DIR/$1" "$T/tree/$1"; then
        printf 'changed nothing: %s\n' "$2" >&2
        return 1
    fi
    printf '%s' "$T/tree"
}

# changed_document FILE SED_EXPRESSION — prints the path of a copy of the checkout's FILE changed by
# SED_EXPRESSION.
changed_document() {
    sed -E "$2" "$REPOSITORY_DIR/$1" > "$T/document.md"
    if cmp -s "$REPOSITORY_DIR/$1" "$T/document.md"; then
        printf 'changed nothing: %s\n' "$2" >&2
        return 1
    fi
    printf '%s' "$T/document.md"
}

# --- the rows ----------------------------------------------------------------------------

echo "=== the skill as a skill ==="
DESCRIPTION=$(sed -nE '2,/^---$/s/^description: (.+)$/\1/p' "$SKILL_FILE")
check "its front matter opens the file" "$(head -n 1 "$SKILL_FILE")" "---"
check "its name is its directory's" "$(sed -nE '2,/^---$/s/^name: (.+)$/\1/p' "$SKILL_FILE")" "$SKILL_NAME"
check "its description says when to use it" "${DESCRIPTION:0:8}" "Use when"
check "its description is within the format's limit" \
      "$(( ${#DESCRIPTION} <= MAX_DESCRIPTION_BYTES ))" "1"
check "its description is plain YAML" "$(front_matter_problems "$SKILL_FILE")" ""
SKILL=$(changed_skill 's/^(description: Use when)/\1 #1/') || fatal "a copy could not be changed: see any failed row above"
check "a description with a comment mark fails" "$(front_matter_problems "$SKILL")" "the description is not plain YAML:  #"

echo
echo "=== options ==="
check "the code's options are found" "$(code_options "$REPOSITORY_DIR" | sort | tr '\n' ' ')" \
      "-- --exclusive --help --label --needs-mib --status -h "
check "the skill and the code name the same options" "$(option_problems "$SKILL_FILE" "$REPOSITORY_DIR")" ""
USAGE_TEXT=$(bash "$REPOSITORY_DIR/bin/checks" --help)
for internal_option in "${INTERNAL_OPTIONS[@]}"; do
    check "the usage names --needs-mib, and not $internal_option, left out as internal" \
          "$(grep -c -- --needs-mib <<< "$USAGE_TEXT" | grep -c '^[1-9]'):$(grep -c -- "$internal_option" <<< "$USAGE_TEXT")" "1:0"
done
SKILL=$(changed_skill 's/^(- \*\*A wait is normal\.\*\*)/\1 Give it --max-wait 7200./') || fatal "a copy could not be changed: see any failed row above"
check "an option the code does not have, in prose, fails" \
      "$(option_problems "$SKILL" "$REPOSITORY_DIR")" "not in the code: --max-wait"
SKILL=$(changed_skill 's/^\| `--status` /| `--state` /') || fatal "a copy could not be changed: see any failed row above"
check "an option renamed in the table fails both ways" \
      "$(option_problems "$SKILL" "$REPOSITORY_DIR" | tr '\n' ';')" "not in the code: --state;not in the skill: --status;"
while IFS= read -r option; do
    SKILL=$(changed_skill "/^\| .*\`$option( [A-Z]+)?\`.* \|/d") || fatal "a copy could not be changed: see any failed row above"
    check "the table without $option fails" \
          "$(option_problems "$SKILL" "$REPOSITORY_DIR" | grep -cxF -- "not in the skill: $option")" "1"
done < <(code_options "$REPOSITORY_DIR")
TREE=$(changed_tree bin/checks 's/^( +)--exclusive\) /\1--nice) RUN_KIND=heavy ;;\n&/') || fatal "a copy could not be changed: see any failed row above"
check "a new option of the code fails" "$(option_problems "$SKILL_FILE" "$TREE")" "not in the skill: --nice"
TREE=$(changed_tree bin/checks 's/^( +)--exclusive\) /\1--nice=*) RUN_KIND=heavy ;;\n&/') || fatal "a copy could not be changed: see any failed row above"
check "a new option that takes =VALUE fails" "$(option_problems "$SKILL_FILE" "$TREE")" "not in the skill: --nice"
TREE=$(changed_tree bin/checks 's/^( +)--exclusive\) /\1-x) RUN_KIND=heavy ;;\n&/') || fatal "a copy could not be changed: see any failed row above"
check "a new short option alone fails" "$(option_problems "$SKILL_FILE" "$TREE")" "not in the skill: -x"
TREE=$(changed_tree bin/checks 's/^( +)--exclusive\) /\1--wait|--max-wait) RUN_KIND=heavy ;;\n&/') || fatal "a copy could not be changed: see any failed row above"
check "two new long options of one label fail" "$(option_problems "$SKILL_FILE" "$TREE" | tr '\n' ';')" \
      "not in the skill: --wait;not in the skill: --max-wait;"
TREE=$(changed_tree bin/checks 's/^( +)--exclusive\) /\1--nice2) RUN_KIND=heavy ;;\n&/') || fatal "a copy could not be changed: see any failed row above"
check "a new option with a digit fails" "$(option_problems "$SKILL_FILE" "$TREE")" "not in the skill: --nice2"

echo
echo "=== exit statuses ==="
check "the code's statuses are found" "$(code_statuses "$REPOSITORY_DIR" | sort -n | tr '\n' ' ')" \
      "2 64 75 122 124 129 130 137 143 "
check "the skill and the code name the same statuses" "$(status_problems "$SKILL_FILE" "$REPOSITORY_DIR")" ""
check "the code writes no status of two digits or more as a bare number" \
      "$(grep -hE '^[^#]*\b(return|exit) [0-9]{2,}\b' "$REPOSITORY_DIR/bin/checks" "$REPOSITORY_DIR"/lib/*.sh)" ""
SKILL=$(changed_skill 's/^(- \*\*A wait is normal\.\*\*)/\1 A full queue is refused with 69./') || fatal "a copy could not be changed: see any failed row above"
check "a status the code does not have, in prose, fails" \
      "$(status_problems "$SKILL" "$REPOSITORY_DIR")" "not in the code: 69"
SKILL=$(changed_skill 's/^(- \*\*A wait is normal\.\*\*)/\1 A full queue gives status 3./') || fatal "a copy could not be changed: see any failed row above"
check "a low one the code does not have fails" "$(status_problems "$SKILL" "$REPOSITORY_DIR")" "not in the code: 3"
SKILL=$(changed_skill 's/^\| \*\*122\*\*/| **121**/') || fatal "a copy could not be changed: see any failed row above"
check "a status renamed in the table fails both ways" \
      "$(status_problems "$SKILL" "$REPOSITORY_DIR" | tr '\n' ';')" "not in the code: 121;not in the skill: 122;"
for status in 64 75 122 124 137; do
    SKILL=$(changed_skill "/^\| \*\*$status\*\*/d") || fatal "a copy could not be changed: see any failed row above"
    check "the table without $status fails" "$(status_problems "$SKILL" "$REPOSITORY_DIR")" "not in the skill: $status"
done
SKILL=$(changed_skill '/^\| \*\*128 \+ N\*\*/d') || fatal "a copy could not be changed: see any failed row above"
check "the table without the signals fails" \
      "$(status_problems "$SKILL" "$REPOSITORY_DIR" | tr '\n' ';')" \
      "not in the skill: 143;not in the skill: 130;not in the skill: 129;"
SKILL=$(changed_skill 's/ Exits 2 when [^|]*\|/ |/') || fatal "a copy could not be changed: see any failed row above"
check "the row of --status without its 2 fails" "$(status_problems "$SKILL" "$REPOSITORY_DIR")" "not in the skill: 2"
TREE=$(changed_tree lib/starvation.sh 's/^readonly STARVED_STATUS=122$/readonly STARVED_STATUS=123/') || fatal "a copy could not be changed: see any failed row above"
check "a status the code changes fails both ways" \
      "$(status_problems "$SKILL_FILE" "$TREE" | tr '\n' ';')" "not in the code: 122;not in the skill: 123;"
TREE=$(changed_tree lib/config.sh 's/^( +)readonly EX_USAGE=64$/&\n\1readonly EX_UNAVAILABLE=69/') || fatal "a copy could not be changed: see any failed row above"
check "a new status of the code fails" "$(status_problems "$SKILL_FILE" "$TREE")" "not in the skill: 69"
TREE=$(changed_tree lib/run.sh "s/^    trap 'interrupt_call HUP' HUP\$/&\n    trap 'interrupt_call QUIT' QUIT/") || fatal "a copy could not be changed: see any failed row above"
check "a signal the code starts to trap fails" "$(status_problems "$SKILL_FILE" "$TREE")" "not in the skill: 131"
check "the description names every status of the code but 2 and 64" \
      "$(description_status_problems "$SKILL_FILE" "$REPOSITORY_DIR")" ""
SKILL=$(changed_skill 's/^(description: .* 137), 143,/\1,/') || fatal "a copy could not be changed: see any failed row above"
check "a description without 143 fails" \
      "$(description_status_problems "$SKILL" "$REPOSITORY_DIR")" "the description does not name: 143"
check "a signal the code starts to trap, not in the description, fails" \
      "$(description_status_problems "$SKILL_FILE" "$TREE")" "the description does not name: 131"

echo
echo "=== limits ==="
for limit in "${LIMITS[@]}"; do
    check "${limit%%|*} is what the skill says, once: ${limit##*|}" \
          "$(limit_row_problems "$SKILL_FILE" "$REPOSITORY_DIR" "$limit")" ""
done
check "every limit the skill states has a row" "$(unlisted_limits "$SKILL_FILE")" ""
SKILL=$(changed_skill 's/The wait alone can be an hour/The wait alone can be half an hour/') || fatal "a copy could not be changed: see any failed row above"
check "a limit changed in one of its statements fails" "$(limit_problems "$SKILL" "$REPOSITORY_DIR" | tr '\n' ';')" \
      "stated 0 times: The wait alone can be an hour;no row: half an hour;"
SKILL=$(changed_skill 's/^(- \*\*A wait is normal\.\*\*)/\1 It can take 90 minutes./') || fatal "a copy could not be changed: see any failed row above"
check "a limit with no row fails" "$(limit_problems "$SKILL" "$REPOSITORY_DIR")" "no row: 90 minutes"
SKILL=$(changed_skill 's/^(- \*\*A wait is normal\.\*\*)/\1 So it waited an hour./') || fatal "a copy could not be changed: see any failed row above"
check "a row's words stated twice fail" "$(limit_problems "$SKILL" "$REPOSITORY_DIR")" "stated 2 times: it waited an hour"
TREE=$(changed_tree lib/config.sh 's/^( +readonly MAX_WAIT_S=)3600$/\17200/') || fatal "a copy could not be changed: see any failed row above"
check "a limit the code changes fails in each of its statements" "$(limit_problems "$SKILL_FILE" "$TREE" | tr '\n' ';')" \
      "MAX_WAIT_S is 7200, not 3600: The wait alone can be an hour;MAX_WAIT_S is 7200, not 3600: it waited an hour;MAX_WAIT_S is 7200, not 3600: No option waits longer than the hour;"

echo
echo "=== messages and journal columns ==="
check "every message the skill quotes is in the code" "$(message_problems "$SKILL_FILE" "$REPOSITORY_DIR")" ""
SKILL=$(changed_skill 's/`running it once, in place, uncontained`/`running it once, uncontained`/') || fatal "a copy could not be changed: see any failed row above"
check "a quote the code does not hold fails" "$(message_problems "$SKILL" "$REPOSITORY_DIR")" \
      "not in the code: running it once, uncontained"
TREE=$(changed_tree lib/contained.sh 's/running it once, in place, uncontained/running it once, in place, unlimited/') || fatal "a copy could not be changed: see any failed row above"
check "a message the code rewords fails" "$(message_problems "$SKILL_FILE" "$TREE")" \
      "not in the code: running it once, in place, uncontained"
check "the code's journal columns are found" "$(journal_columns "$REPOSITORY_DIR" | wc -l)" "16"
check "every journal column the skill names is in its place" "$(column_problems "$SKILL_FILE" "$REPOSITORY_DIR")" ""
SKILL=$(changed_skill 's/13 peak_mib/12 peak_mib/') || fatal "a copy could not be changed: see any failed row above"
check "a column misnumbered in the list fails" "$(column_problems "$SKILL" "$REPOSITORY_DIR")" "column 12 is not peak_mib"
SKILL=$(changed_skill 's/"peak_mib", \$13/"peak_mib", $12/') || fatal "a copy could not be changed: see any failed row above"
check "a column misnumbered in the awk fails" "$(column_problems "$SKILL" "$REPOSITORY_DIR")" "column 12 is not peak_mib"
SKILL=$(changed_skill 's/"peak_mib", \$13/$13/') || fatal "a copy could not be changed: see any failed row above"
check "a column the awk reads with no name fails" "$(column_problems "$SKILL" "$REPOSITORY_DIR")" \
      "the awk reads 9 columns, 8 by a known name"
TREE=$(changed_tree lib/journal.sh 's/ run_s peak_mib / peak_mib run_s /') || fatal "a copy could not be changed: see any failed row above"
check "columns the code reorders fail" "$(column_problems "$SKILL_FILE" "$TREE" | sort -u | tr '\n' ';')" \
      "column 12 is not run_s;column 13 is not peak_mib;"

echo
echo "=== stops ==="
check "the skill names the phrases of the gate's stops" "$(stop_phrases "$SKILL_FILE" | tr '\n' ';')" \
      "not run;stopped at the run limit;stopped: starved;killed;"
check "the functions that print a checks: line around their text are CHECKS_LINE_FUNCTIONS" \
      "$(checks_line_function_problems "$REPOSITORY_DIR")" ""
check "every checks: line of the code is read" "$(unread_checks_lines "$REPOSITORY_DIR")" ""
check "as many stops say each phrase as EXPECTED_STOPS_PER_PHRASE" \
      "$(stops_per_phrase "$SKILL_FILE" "$REPOSITORY_DIR")" "$EXPECTED_STOPS_PER_PHRASE"
TREE=$(changed_tree lib/config.sh 's/^(give_up_line\(\) \{)$/notice_line() {\n    printf '"'checks: %s\\\\n'"' "$1" >\&2\n}\n\n\1/') || fatal "a copy could not be changed: see any failed row above"
check "a new function that prints a checks: line fails" \
      "$(checks_line_function_problems "$TREE")" "not in CHECKS_LINE_FUNCTIONS: notice_line"
TREE=$(changed_tree lib/run.sh 's/^( +)printf (.checks: the run record)/\1echo \2/') || fatal "a copy could not be changed: see any failed row above"
check "a checks: line printed another way fails" \
      "$(unread_checks_lines "$TREE" | without_line_numbers)" "not read: lib/run.sh"
TREE=$(changed_tree bin/checks 's/usage_error "no command given"/usage_error "no command given, or it was killed"/') || fatal "a copy could not be changed: see any failed row above"
check "a usage error that is not a stop, saying killed, fails" \
      "$(stop_phrase_problems "$SKILL_FILE" "$TREE" | without_line_numbers)" "not a stop, and says killed: bin/checks"
TREE=$(changed_tree lib/config.sh 's/— not run; report it/— refused; report it/') || fatal "a copy could not be changed: see any failed row above"
check "a stop that loses its phrase, while others say it, fails" \
      "$(stops_per_phrase "$SKILL_FILE" "$TREE")" "${EXPECTED_STOPS_PER_PHRASE/not run=3/not run=2}"
TREE=$(changed_tree lib/run.sh 's/(the run record does not name the command)/\1 — killed nothing/') || fatal "a copy could not be changed: see any failed row above"
check "a line that is not a stop, with a phrase after its dash, fails" \
      "$(stops_per_phrase "$SKILL_FILE" "$TREE")" "${EXPECTED_STOPS_PER_PHRASE/killed=3/killed=4}"
check "each stop phrase is said by a stop, and by no other checks: line" \
      "$(stop_phrase_problems "$SKILL_FILE" "$REPOSITORY_DIR")" ""
TREE=$(changed_tree lib/run.sh 's/(the run record does not name the command)/\1, and if checks is killed/') || fatal "a copy could not be changed: see any failed row above"
check "a line that is not a stop, saying killed, fails" \
      "$(stop_phrase_problems "$SKILL_FILE" "$TREE" | without_line_numbers)" "not a stop, and says killed: lib/run.sh"
TREE=$(changed_tree lib/admission.sh 's/(admission_notice_line "waiting: \$WAIT_REASON_SHOWN)"/\1; it has not run"/') || fatal "a copy could not be changed: see any failed row above"
check "a waiting line that says not run fails" \
      "$(stop_phrase_problems "$SKILL_FILE" "$TREE" | without_line_numbers)" "not a stop, and says not run: lib/admission.sh"
TREE=$(changed_tree lib/admission.sh 's/(admission_notice_line "waiting: \$WAIT_REASON_SHOWN)"/\1; not Killed"/') || fatal "a copy could not be changed: see any failed row above"
check "a waiting line that says Killed, with a capital, fails" \
      "$(stop_phrase_problems "$SKILL_FILE" "$TREE" | without_line_numbers)" "not a stop, and says killed: lib/admission.sh"
TREE=$(changed_tree bin/checks "s/(printf \"checks: run 'checks --help' for usage)/\1, or it is killed/") || fatal "a copy could not be changed: see any failed row above"
check "a line in double quotes that is not a stop fails" \
      "$(stop_phrase_problems "$SKILL_FILE" "$TREE" | without_line_numbers)" "not a stop, and says killed: bin/checks"
TREE=$(changed_tree lib/starvation.sh 's/— stopped: starved of memory/— starved of memory/') || fatal "a copy could not be changed: see any failed row above"
check "a phrase no stop of the code says fails" \
      "$(stop_phrase_problems "$SKILL_FILE" "$TREE")" "no stop of the code says: stopped: starved"
SKILL=$(changed_skill 's/`stopped: starved` or `killed`/`stopped: starved`, `killed` or `aborted`/') || fatal "a copy could not be changed: see any failed row above"
check "a phrase the skill adds, which no stop says, fails" \
      "$(stop_phrase_problems "$SKILL" "$REPOSITORY_DIR")" "no stop of the code says: aborted"
check "no other text of the code holds a stop phrase" "$(stray_stop_phrases "$SKILL_FILE" "$REPOSITORY_DIR")" ""
TREE=$(changed_tree lib/admission.sh 's/"slot busy: another call is being admitted"/"slot busy: this call has not run, another is being admitted"/') || fatal "a copy could not be changed: see any failed row above"
check "a reason that says not run fails" \
      "$(stray_stop_phrases "$SKILL_FILE" "$TREE" | without_line_numbers)" "a stop phrase in another text: lib/admission.sh"
TREE=$(changed_tree lib/admission.sh 's/"slot busy: another call is being admitted"/"slot busy: Not run yet, another call is being admitted"/') || fatal "a copy could not be changed: see any failed row above"
check "a reason that says Not run, with a capital, fails" \
      "$(stray_stop_phrases "$SKILL_FILE" "$TREE" | without_line_numbers)" "a stop phrase in another text: lib/admission.sh"
TREE=$(changed_tree lib/records.sh 's/, its checks is gone"/, its checks was killed"/') || fatal "a copy could not be changed: see any failed row above"
check "a live run's line that says killed fails" \
      "$(stray_stop_phrases "$SKILL_FILE" "$TREE" | without_line_numbers)" "a stop phrase in another text: lib/records.sh"
check "the phrases the code keeps out of labels are the skill's" \
      "$(code_stop_phrases "$REPOSITORY_DIR")" "$(stop_phrases "$SKILL_FILE")"
TREE=$(changed_tree lib/words.sh "/^ *readonly -a STOP_PHRASES=/s/ 'killed'//") || fatal "a copy could not be changed: see any failed row above"
check "a phrase the code stops keeping out of labels fails" \
      "$(missing_from 'left in labels:' "$(code_stop_phrases "$TREE")" "$(stop_phrases "$SKILL_FILE")")" "left in labels: killed"

echo
echo "=== what is heavy ==="
check "the Heavy line names the kinds of decision 187 (a)" \
      "$(heavy_kinds "$SKILL_FILE" | tr '\n' ';')" "$EXPECTED_HEAVY_KINDS"
check "the Heavy line names the kinds wrapped from the first run" \
      "$(first_run_kinds "$SKILL_FILE" | tr '\n' ';')" "$EXPECTED_FIRST_RUN_KINDS"
check "the Heavy and Light lines say the rest of decision 187 (a)" "$(heavy_line_problems "$SKILL_FILE")" ""
check "the description names the Heavy line's kinds and their time" "$(description_list_problems "$SKILL_FILE")" ""
for document in "${DOCUMENTS_WITH_THE_LIST[@]}"; do
    check "$document holds the Heavy and Light lines as the skill has them" \
          "$(list_copy_problems "$SKILL_FILE" "$REPOSITORY_DIR/$document")" ""
done
for text in skills/checks/SKILL.md "${DOCUMENTS_WITH_THE_LIST[@]}"; do
    check "$text does not say the earlier list" "$(earlier_list_phrases "$REPOSITORY_DIR/$text")" ""
done
SKILL=$(changed_skill 's/^(- \*\*Heavy:\*\* a test run, a build), a linter or type-check/\1/') || fatal "a copy could not be changed: see any failed row above"
check "a kind dropped from the Heavy line fails" \
      "$(heavy_kinds "$SKILL" | tr '\n' ';')" "${EXPECTED_HEAVY_KINDS/a linter or type-check;/}"
SKILL=$(changed_skill 's/^(- \*\*Heavy:\*\* .*), that runs 30 s or more\./\1, that runs 60 s or more./') || fatal "a copy could not be changed: see any failed row above"
check "another time in the Heavy line fails" "$(heavy_kinds "$SKILL")" ""
SKILL=$(changed_skill 's/^(  suite, a build, a type-check of the tree) and/\1, a linter over a tree and/') || fatal "a copy could not be changed: see any failed row above"
check "a kind added to those wrapped from the first run fails" \
      "$(first_run_kinds "$SKILL" | tr '\n' ';')" "${EXPECTED_FIRST_RUN_KINDS/the tree;/the tree;a linter over a tree;}"
SKILL=$(changed_skill 's/^(  the hook has named it)\./\1 twice./') || fatal "a copy could not be changed: see any failed row above"
check "another rule for the rest fails" "$(heavy_line_problems "$SKILL")" \
      "the Heavy line does not end: $FIRST_RUN_KINDS_END$HEAVY_LINE_TAIL"
SKILL=$(changed_skill 's/^(- \*\*Light:\*\* under 30 s), whatever its kind\./\1, if it is not a suite./') || fatal "a copy could not be changed: see any failed row above"
check "a Light line with a condition fails" "$(heavy_line_problems "$SKILL")" "the Light line is not: $EXPECTED_LIGHT_LINE"
SKILL=$(changed_skill 's/^(description: .*), a linter or type-check(, or `pre-commit`)/\1\2/') || fatal "a copy could not be changed: see any failed row above"
check "a description that leaves a kind out fails" "$(description_list_problems "$SKILL")" \
      "the description does not say: $(heavy_kinds_text "$SKILL_FILE")$DESCRIPTION_THRESHOLD_WORDS"
DOCUMENT=$(changed_document README.md 's/^(- \*\*Light:\*\* under) 30 s,/\1 10 s,/') || fatal "a copy could not be changed: see any failed row above"
check "a README with another time in its Light line fails" \
      "$(list_copy_problems "$SKILL_FILE" "$DOCUMENT")" "not as the skill has it: $LIGHT_LINE_MARKER"
DOCUMENT=$(changed_document docs/guide.md 's/^(  suite, a build), a type-check of the tree/\1/') || fatal "a copy could not be changed: see any failed row above"
check "a guide whose Heavy line leaves a kind out fails" \
      "$(list_copy_problems "$SKILL_FILE" "$DOCUMENT")" "not as the skill has it: $HEAVY_LINE_MARKER"
DOCUMENT=$(changed_document docs/guide.md '/^- \*\*Light:\*\*/d') || fatal "a copy could not be changed: see any failed row above"
check "a guide with no Light line fails" \
      "$(list_copy_problems "$SKILL_FILE" "$DOCUMENT")" "not as the skill has it: $LIGHT_LINE_MARKER"
DOCUMENT=$(changed_document docs/guide.md 's/^(- \*\*It is not meant for light work:\*\*) .*/\1 one test file./') || fatal "a copy could not be changed: see any failed row above"
check "a guide that says the earlier list elsewhere fails" \
      "$(earlier_list_phrases "$DOCUMENT")" "says the earlier list: one test file"

# --- the row total -------------------------------------------------------------
# The total catches a row that VANISHED (an early exit, an emptied list): every
# row that still ran would pass in silence.
EXPECTED_ROWS=111
echo
if (( PASS + FAIL != EXPECTED_ROWS )); then
    printf '\033[1;31m✗\033[0m row total: expected %d, ran %d — a check did not run\n' \
        "$EXPECTED_ROWS" "$((PASS + FAIL))"
    FAIL=$((FAIL + 1))
fi
printf '%d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 )) || exit 1
exit 0
