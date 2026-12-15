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
# - Every limit the skill states is the value of its constant.
# - Each of those rules is shown to fail: it is run on copies of the skill, and of the code, with one
#   thing changed.
#
# HERMETIC. It reads files of this checkout and writes copies in a temporary directory. The only
# thing it runs is `bin/checks --help`.
#
# WHAT IT CANNOT SEE. It compares names and numbers, never advice: a row that tells the caller the
# wrong thing to do on a right status passes. It knows a status of the code by its constant, so a row
# holds the code to writing each as one.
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
# In the skill, a whole number in this range is an exit status, and nothing else is written as one.
LOWEST_STATUS_IN_PROSE=64
HIGHEST_STATUS=255
# What the skill's front matter may hold: the limit of the skill format.
MAX_DESCRIPTION_BYTES=1024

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

# code_options TREE — prints each option a caller may give, one a line: the labels of the case in
# TREE/bin/checks's parse_arguments, without the internal ones.
code_options() {
    local option
    sed -n '/^parse_arguments() {/,/^}/p' "$1/bin/checks" |
        grep -oE '^ +(-[a-z]\|)?--[a-z-]*\)' | tr -d ' )' | tr '|' '\n' |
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
    first_cells "$1" | grep -oE '`-[^`]*`' | grep -oE -- '-[a-z-]+'
}

# skill_options FILE — prints every option FILE names: each in a first cell, and each long one
# anywhere that is not another program's.
skill_options() {
    local option
    {
        table_options "$1"
        grep -oE -- '(^|[^A-Za-z0-9-])--[a-z][a-z-]*' "$1" | grep -oE -- '--[a-z][a-z-]*'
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

# --- the rows ----------------------------------------------------------------------------

echo "=== the skill as a skill ==="
DESCRIPTION=$(sed -nE '2,/^---$/s/^description: (.+)$/\1/p' "$SKILL_FILE")
check "its front matter opens the file" "$(head -n 1 "$SKILL_FILE")" "---"
check "its name is its directory's" "$(sed -nE '2,/^---$/s/^name: (.+)$/\1/p' "$SKILL_FILE")" "$SKILL_NAME"
check "its description says when to use it" "${DESCRIPTION:0:8}" "Use when"
check "its description is within the format's limit" \
      "$(( ${#DESCRIPTION} <= MAX_DESCRIPTION_BYTES ))" "1"

echo
echo "=== options ==="
check "the code's options are found" "$(code_options "$REPOSITORY_DIR" | sort | tr '\n' ' ')" \
      "-- --exclusive --help --label --needs-mib --status -h "
check "the skill and the code name the same options" "$(option_problems "$SKILL_FILE" "$REPOSITORY_DIR")" ""
for internal_option in "${INTERNAL_OPTIONS[@]}"; do
    check "$internal_option, left out as internal, is not in the usage" \
          "$(bash "$REPOSITORY_DIR/bin/checks" --help | grep -c -- "$internal_option")" "0"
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

echo
echo "=== limits ==="
# A limit's constant, its value, and the words the skill states it in.
LIMITS=(
    'MAX_NEED_MIB|8192|At most 8192'
    'UNKNOWN_NEED_MIB|1536|any other 1536 MiB'
    'RUNS_BUDGET_MIB|6144|a budget of 6144 MiB'
    'MIN_AVAILABLE_MIB|2048|2048 MiB plus its need'
    'SLOTS|2|Two runs are live at once'
    'MAX_PASSED_S|600|for ten minutes'
    'MAX_WAIT_S|3600|it waited an hour'
    'MAX_RUN_S|7200|the run limit of two hours'
    'MAX_STARVED_S|600|starved of memory for ten minutes'
    'SLICE_MEMORY_HIGH_GIB|6|slows down above 6 GiB'
    'SLICE_MEMORY_MAX_GIB|8|killed at 8 GiB'
)
for limit in "${LIMITS[@]}"; do
    IFS='|' read -r constant_name expected_value words <<< "$limit"
    words_found=$(grep -cF -- "$words" "$SKILL_FILE")
    check "$constant_name is what the skill says: $words" \
          "$(constant_value "$REPOSITORY_DIR" "$constant_name"):$(( words_found > 0 ))" "$expected_value:1"
done

# --- the row total -------------------------------------------------------------
# The total catches a row that VANISHED (an early exit, an emptied list): every
# row that still ran would pass in silence.
EXPECTED_ROWS=44
echo
if (( PASS + FAIL != EXPECTED_ROWS )); then
    printf '\033[1;31m✗\033[0m row total: expected %d, ran %d — a check did not run\n' \
        "$EXPECTED_ROWS" "$((PASS + FAIL))"
    FAIL=$((FAIL + 1))
fi
printf '%d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 )) || exit 1
exit 0
