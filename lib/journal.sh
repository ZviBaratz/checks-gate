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
    # `repository` came last, after `detail`, so a reader that counts columns
    # still finds the others where they were.
    readonly -a JOURNAL_COLUMNS=(time event kind label checkout pid need_mib waited_s reason
                                 exit contained run_s peak_mib leftovers detail repository)
    readonly JOURNAL_TIME_FORMAT='%Y-%m-%dT%H:%M:%S%z'
    readonly CURRENT_TIME=-1   # printf's %(…)T reads -1 as "now"
    # Each of an origin's owner and name, as the `repository` column keeps them.
    readonly REPOSITORY_PART_PATTERN='^[A-Za-z0-9_.-]+$'
    # The longest one git call that reads where a call runs may take.
    readonly REPOSITORY_GIT_TIMEOUT_S=2
    # The common directory of a checkout or worktree whose repository is not bare.
    readonly GIT_DIR_SUFFIX=/.git
fi

# origin_owner_and_name VARIABLE URL — sets VARIABLE to `owner/name`, the last
# two segments of the path of URL, the origin of a repository a host holds:
# `scheme://[user[:token]@]host[:port]/…/owner/name[.git]`, any scheme but
# `file`, or scp's `[user@]host:…/owner/name[.git]` (a colon before any slash,
# as git reads it; an ssh alias such as `github-work:` too). One trailing slash
# or more and `.git` are dropped. The host and all before it are dropped, so a
# token in URL is never kept. Returns 1 and leaves VARIABLE alone for a local
# path, a `file://` URL, a path of fewer than two segments, or a segment that
# is `.`, `..` or holds anything but ASCII letters, digits, `_`, `.` and `-`.
origin_owner_and_name() {
    local variable_name=$1 origin_url=$2 origin_path
    if [[ $origin_url == *://* ]]; then
        [[ ${origin_url%%://*} != file ]] || return 1
        origin_path=${origin_url#*://}
        [[ $origin_path == */* ]] || return 1
        origin_path=${origin_path#*/}
    elif [[ $origin_url == ?*:* && ${origin_url%%:*} != */* ]]; then
        origin_path=${origin_url#*:}
    else
        return 1
    fi
    while [[ $origin_path == */ ]]; do
        origin_path=${origin_path%/}
    done
    origin_path=${origin_path%.git}
    [[ $origin_path == */* ]] || return 1

    local repository_name=${origin_path##*/} owner_path=${origin_path%/*}
    local owner_name=${owner_path##*/}
    # So that A-Z and a-z in the pattern are those 26 letters, in every locale.
    local LC_ALL=C
    local path_segment
    for path_segment in "$owner_name" "$repository_name"; do
        [[ $path_segment =~ $REPOSITORY_PART_PATTERN && $path_segment != . && $path_segment != .. ]] ||
            return 1
    done
    printf -v "$variable_name" '%s/%s' "$owner_name" "$repository_name"
}

# checkout_repository VARIABLE — sets VARIABLE to the repository a call runs in,
# for the journal's `repository` column. In a git checkout or a linked worktree
# of one: the `owner/name` of its origin (origin_owner_and_name), or, when it
# has no origin a host holds, the full path of the main checkout: the common
# git directory less its `/.git`. So of a bare repository, a submodule or a
# repository made with `git init --separate-git-dir`, the git directory's own
# path. Anywhere else: the full path of the working directory.
# The origin's URL itself is never kept: it can hold a token. Each git call is
# bounded by REPOSITORY_GIT_TIMEOUT_S, and what git prints is not shown, so a
# slow or broken checkout neither holds the call nor writes on its output: the
# first failing gives the working directory's path, the second the main
# checkout's.
# Needs git 2.31 or later for an absolute common directory; with an older git,
# the working directory's path.
checkout_repository() {
    local variable_name=$1 common_dir origin_url
    common_dir=$(timeout "$REPOSITORY_GIT_TIMEOUT_S" \
                 git rev-parse --path-format=absolute --git-common-dir 2>/dev/null)
    if [[ $? != 0 || $common_dir != /* ]]; then
        printf -v "$variable_name" '%s' "$PWD"
        return 0
    fi
    origin_url=$(timeout "$REPOSITORY_GIT_TIMEOUT_S" git config --get remote.origin.url 2>/dev/null)
    if [[ -n $origin_url ]] && origin_owner_and_name "$variable_name" "$origin_url"; then
        return 0
    fi
    printf -v "$variable_name" '%s' "${common_dir%"$GIT_DIR_SUFFIX"}"
}

# journal_append EVENT KEY=VALUE... — appends one line to the journal: the
# time, EVENT, then each column of JOURNAL_COLUMNS after those two from the
# KEY=VALUE pairs given (empty where none is). Every tab and newline in a field
# becomes a space, so one field never becomes two, nor one line two. Makes
# STATE_DIR when it is missing. The line is written by one printf to a file
# opened with >>, so concurrent calls never interleave within a line. Prints
# the reason and returns 1 for a KEY that is not a column, or when the journal
# cannot be written; else returns 0. STATE_DIR is made 0700, as the runtime
# directory is: its lines carry labels, checkout names, repositories' paths and a
# hold's first line.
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
