# shellcheck shell=bash
#
# lib/windows.sh — the window registry of `checks` (docs/design.md,
# "Windows and holds"). A lane registers the files that mean "this lane has the
# machine" as a file WINDOWS_DIR/<lane> of lines
#
#     hold <absolute path>      free text, no holder, never expires
#     window <absolute path>    a lock the lane's own tooling raises
#
# `#` comments and blank lines are ignored; any other line makes the entry
# unparsable, which blocks. Stage one has no holder exemption: every hold and
# every window blocks every caller. Reads WINDOWS_DIR from checks_load_settings.
#
# A file counts as absent only when its directory exists, can be searched, and
# the file is not in it; a directory that exists but cannot be searched, or a
# file that cannot be read, blocks and says so. An entry whose directory is gone
# does not block: windows_missing_dirs reports it, and every call prints that, so
# a plan directory that moved cannot silently end a lane's protection.

readonly WINDOW_KIND_HOLD=hold
readonly WINDOW_KIND_WINDOW=window
readonly SECONDS_PER_MINUTE_FOR_AGE=60
readonly SECONDS_PER_HOUR_FOR_AGE=3600
readonly SECONDS_PER_DAY_FOR_AGE=86400

# windows_parse_line LINE — sets WINDOW_LINE_KIND and WINDOW_LINE_PATH from one
# registry line. Returns 0 for a hold or window line, 1 for a comment or blank
# line (both variables empty), 2 for a line that cannot be parsed.
windows_parse_line() {
    WINDOW_LINE_KIND='' WINDOW_LINE_PATH=''
    local line=$1
    local trimmed=${line#"${line%%[![:space:]]*}"}
    [[ -z $trimmed || $trimmed == '#'* ]] && return 1
    local kind=${trimmed%%[[:space:]]*}
    local rest=${trimmed#"$kind"}
    rest=${rest#"${rest%%[![:space:]]*}"}
    rest=${rest%"${rest##*[![:space:]]}"}
    [[ $kind == "$WINDOW_KIND_HOLD" || $kind == "$WINDOW_KIND_WINDOW" ]] || return 2
    [[ $rest == /* ]] || return 2
    WINDOW_LINE_KIND=$kind
    WINDOW_LINE_PATH=$rest
}

# window_age_text SECONDS — prints an age in its largest whole unit: 45s, 12m,
# 3h or 2d.
window_age_text() {
    local age_s=$1
    if (( age_s >= SECONDS_PER_DAY_FOR_AGE )); then
        printf '%dd' "$(( age_s / SECONDS_PER_DAY_FOR_AGE ))"
    elif (( age_s >= SECONDS_PER_HOUR_FOR_AGE )); then
        printf '%dh' "$(( age_s / SECONDS_PER_HOUR_FOR_AGE ))"
    elif (( age_s >= SECONDS_PER_MINUTE_FOR_AGE )); then
        printf '%dm' "$(( age_s / SECONDS_PER_MINUTE_FOR_AGE ))"
    else
        printf '%ds' "$(( age_s > 0 ? age_s : 0 ))"
    fi
}

# windows_dir_state DIRECTORY — tells a directory that is GONE from one whose
# state cannot be told. Returns 0 when DIRECTORY is a directory that can be
# searched; 1 when it is gone (its nearest existing ancestor is a searchable
# directory and the next component is not in it); 2 when that cannot be told: it
# exists but cannot be searched, something that is not a directory is in its
# way, or an ancestor cannot be searched. Prints nothing.
windows_dir_state() {
    local directory=$1 ancestor next_component
    if [[ -d $directory ]]; then
        [[ -x $directory ]] && return 0
        return 2
    fi
    next_component=$directory
    ancestor=${directory%/*}
    while [[ -n $ancestor && ! -d $ancestor ]]; do
        next_component=$ancestor
        ancestor=${ancestor%/*}
    done
    [[ -n $ancestor ]] || ancestor=/
    [[ -x $ancestor ]] || return 2
    # Searchable ancestor: the next component is either in it (and is then not a
    # directory, since -d said so) or it is not, which is what "gone" means.
    [[ -e $next_component || -L $next_component ]] && return 2
    return 1
}

# windows_lane_files — prints each registry entry of WINDOWS_DIR, one per line,
# in name order (hidden names skipped), whatever kind of file it is. Returns 1
# with nothing printed when the registry directory is gone; returns 2, printing
# nothing, when it cannot be told or cannot be read.
windows_lane_files() {
    local directory_state
    windows_dir_state "$WINDOWS_DIR"
    directory_state=$?
    (( directory_state == 0 )) || return "$directory_state"
    [[ -r $WINDOWS_DIR ]] || return 2
    local lane_file
    for lane_file in "$WINDOWS_DIR"/*; do
        [[ -e $lane_file || -L $lane_file ]] && printf '%s\n' "$lane_file"
    done
    return 0
}

# windows_read_lane LANE_FILE — prints a lane's text. Returns 1, printing
# nothing, when the lane is not a regular file (or a symlink to one) or cannot
# be read to its end: a failed read is never an empty lane.
windows_read_lane() {
    [[ -f $1 ]] || return 1
    local lane_text
    { lane_text=$(<"$1"); } 2>/dev/null || return 1
    printf '%s' "$lane_text"
}

# window_file_reason KIND PATH — prints why the registered file blocks and
# returns 0; returns 1 (printing nothing) when it is absent or its directory is
# truly gone (windows_missing_dirs reports that). A hold quotes its first line, with
# no stop's phrase left in it (text_without_stop_phrases, words.sh); a window names
# how long it has been open. A path is printed as it is, for whoever opens it.
window_file_reason() {
    local kind=$1 file_path=$2 directory=${2%/*} directory_state
    # A directory that is gone is a known fact, not a doubt: nothing there can
    # block, and windows_missing_dirs reports the entry so the protection does
    # not end silently. Anything else that hides the file is a
    # doubt, and blocks.
    windows_dir_state "$directory"
    directory_state=$?
    (( directory_state == 1 )) && return 1
    if (( directory_state == 2 )); then
        printf 'cannot tell whether %s %s exists: %s cannot be searched or is not a directory' \
            "$kind" "$file_path" "$directory"
        return 0
    fi
    [[ -e $file_path || -L $file_path ]] || return 1
    if [[ ! -r $file_path ]]; then
        printf '%s %s is unreadable, so it blocks' "$kind" "$file_path"
        return 0
    fi
    if [[ $kind == "$WINDOW_KIND_HOLD" ]]; then
        local first_line=''
        IFS= read -r first_line <"$file_path" || true
        text_without_stop_phrases first_line "$first_line"
        printf 'hold %s in force: %s' "$file_path" "$first_line"
        return 0
    fi
    local modified_epoch age_text
    if ! modified_epoch=$(stat -c %Y -- "$file_path"); then
        printf 'cannot tell how old window %s is: stat failed' "$file_path"
        return 0
    fi
    age_text=$(window_age_text "$(( EPOCHSECONDS - modified_epoch ))")
    printf 'window %s is open (open for %s)' "$file_path" "$age_text"
}

# windows_blocking_reason — prints the first reason a registered hold or window
# blocks and returns 0 when something blocks or cannot be told; prints nothing
# and returns 1 when everything is clear (or the registry directory is gone).
# Lanes are read in name order, lines in file order. A line that cannot be
# parsed is quoted with no stop's phrase left in it (text_without_stop_phrases).
windows_blocking_reason() {
    local lane_files lane_file lane_text line line_number parse_status shown_line
    lane_files=$(windows_lane_files)
    case $? in
        0) ;;
        1) return 1 ;;
        *)
            printf 'cannot tell what is registered: %s cannot be searched, read or is not a directory' \
                "$WINDOWS_DIR"
            return 0
            ;;
    esac
    while IFS= read -r lane_file; do
        [[ -n $lane_file ]] || continue
        if ! lane_text=$(windows_read_lane "$lane_file"); then
            printf 'registry entry %s is not a readable regular file, so it blocks' "$lane_file"
            return 0
        fi
        line_number=0
        while IFS= read -r line || [[ -n $line ]]; do
            line_number=$(( line_number + 1 ))
            windows_parse_line "$line"
            parse_status=$?
            case $parse_status in
                1) continue ;;
                2)
                    # Free text, as a hold's first line is; the file's path is
                    # quoted as it is, for whoever opens it.
                    text_without_stop_phrases shown_line "$line"
                    printf '%s:%d: unparsable registry line: %s' "$lane_file" "$line_number" "$shown_line"
                    return 0
                    ;;
            esac
            window_file_reason "$WINDOW_LINE_KIND" "$WINDOW_LINE_PATH" && return 0
        done <<<"$lane_text"
    done <<<"$lane_files"
    return 1
}

# windows_missing_dirs — prints "<lane>: <directory>" for each registry entry
# whose file's directory is gone (windows_dir_state 1), once per entry and
# directory. Prints nothing when none is gone, when there is no registry, or for
# lines or lanes that cannot be parsed or read (windows_blocking_reason reports
# those).
windows_missing_dirs() {
    local lane_files lane_file lane_text line directory reported_pairs=$'\n' pair
    lane_files=$(windows_lane_files) || return 0
    while IFS= read -r lane_file; do
        [[ -n $lane_file ]] || continue
        lane_text=$(windows_read_lane "$lane_file") || continue
        while IFS= read -r line || [[ -n $line ]]; do
            windows_parse_line "$line" || continue
            directory=${WINDOW_LINE_PATH%/*}
            windows_dir_state "$directory"
            (( $? == 1 )) || continue
            pair="${lane_file##*/}: $directory"
            [[ $reported_pairs == *$'\n'"$pair"$'\n'* ]] && continue
            reported_pairs+="$pair"$'\n'
            printf '%s\n' "$pair"
        done <<<"$lane_text"
    done <<<"$lane_files"
}

# windows_registered_count — prints how many holds and windows are registered
# (parsable lines across every lane) and returns 0; prints 0 when the registry
# directory is gone. Returns 1, printing nothing, when the registry cannot be
# read (directory not searchable, a lane that is not a readable regular file):
# the caller must not say "no windows registered" about a registry it could not
# read, while windows_blocking_reason blocks on it.
windows_registered_count() {
    local lane_files lane_file lane_text line registered_count=0
    lane_files=$(windows_lane_files)
    case $? in
        0) ;;
        1) printf 0; return 0 ;;
        *) return 1 ;;
    esac
    while IFS= read -r lane_file; do
        [[ -n $lane_file ]] || continue
        lane_text=$(windows_read_lane "$lane_file") || return 1
        while IFS= read -r line || [[ -n $line ]]; do
            windows_parse_line "$line" && registered_count=$(( registered_count + 1 ))
        done <<<"$lane_text"
    done <<<"$lane_files"
    printf '%d' "$registered_count"
}
