# shellcheck shell=bash
#
# lib/left-in-memory.sh — what a heavy run leaves in memory when it ends
# (docs/design.md, "What a run leaves in memory"). Its processes are gone by
# then, but a file it wrote to a /tmp held in memory stays, charged to the
# slice: every later run has that much less of the slice's memory and swap,
# until the file is deleted. checks says so to whoever made the run, journals
# it, and names the folder; it deletes nothing.
#
# How much is measured: what the slice holds in swap and in files in RAM, once
# the run has ended, less what it held before. Pages move between the two while
# the files stay, so only their sum tells. What another live run holds is in
# its own scope, and is left out both times; and a run during which another
# heavy run ended is told nothing, since the difference is then not its own.
#
# The figure alone is not enough to say it. The kernel brings memory.stat up to
# date late, so files the run deleted itself can still be counted; and a run can
# be charged for shared memory it did not write. The caller has no file to
# delete for either. So the figure is said only when the files written during
# the run, all together, hold at least half of it. When they hold less, what
# they hold is said in its place, from LEAST_LEFT_MIB, and the journal keeps the
# rest as `unplaced_mib`; or all of the figure, when nothing is said.
#
# Which folder is a guess, since the kernel does not tell whose a page is: of
# the entries of /tmp in which files were written during the run, the one whose
# size is closest to what was left, as long as it can account for it. Other
# programs write to /tmp too: one that holds more than was left is not the
# run's, and one that holds less than half explains little. The folder named is
# the deepest in that entry that holds all those files: a folder that many runs
# share, such as pytest's, is not named whole.
#
# Doubt is never said: a slice file that cannot be read prints nothing, and a
# run's status never depends on any of this.
#
# Reads from config.sh: SLICE_CGROUP_DIR, JOURNAL_PATH, LEAST_LEFT_MIB and
# TEST_MEMORY_FILE_DIRS; from run.sh: RUN_LABEL and add_run_detail; from
# contained.sh: RUN_SCOPE_DIR; read_byte_count and WHOLE_PERCENT from
# starvation.sh; BYTES_PER_MIB from in-scope.sh; scope_populated_state,
# cgroup_populated_state and CGROUP_EVENTS_FILE from records.sh;
# JOURNAL_TIME_FORMAT and CURRENT_TIME from journal.sh. Sets
# HELD_BEFORE_RUN_BYTES, RUN_STARTED_AT and RUN_STARTED_JOURNAL_TIME.

readonly MEMORY_STAT_FILE=memory.stat
readonly SWAP_USE_FILE=memory.swap.current
# The most and the least of what was left that the folder named may hold. The
# most is over 100: files that ended runs left may be deleted during the run,
# which makes what it left read as less. The least is also what all the files
# written during the run must hold together for the figure itself to be said.
readonly LEFT_FOLDER_MOST_PERCENT=110
readonly LEFT_FOLDER_LEAST_PERCENT=50
# find's %b counts blocks of this many bytes, whatever the filesystem's own.
readonly FIND_BLOCK_BYTES=512
readonly MEMORY_FILESYSTEM_TYPE=tmpfs
# How many folders the advice to a starved run names.
readonly MAX_FOLDERS_NAMED=3
# The journal's time is cut to the second, and its first characters are the
# date. A file written in the second its run's end event is dated was written
# before that event, so a file counts as the run's up to a second after it.
readonly JOURNAL_TIME_SLACK_S=1
readonly JOURNAL_DATE_LENGTH=10

# read_cgroup_held_bytes VARIABLE CGROUP_DIR — sets VARIABLE to what the
# cgroup in CGROUP_DIR holds in swap and in files in RAM (the shmem of its
# memory.stat), its children's included. Returns 1, printing nothing, when
# either cannot be read.
read_cgroup_held_bytes() {
    local held_variable_name=$1 cgroup_dir=$2 swap_bytes stat_key stat_value shmem_bytes=''
    read_byte_count swap_bytes "$cgroup_dir/$SWAP_USE_FILE" || return 1
    {
        while read -r stat_key stat_value; do
            if [[ $stat_key == shmem ]]; then
                shmem_bytes=$stat_value
                break
            fi
        done <"$cgroup_dir/$MEMORY_STAT_FILE"
    } 2>/dev/null
    [[ $shmem_bytes =~ ^[0-9]+$ ]] || return 1
    printf -v "$held_variable_name" '%s' "$(( swap_bytes + shmem_bytes ))"
}

# read_slice_held_bytes VARIABLE — sets VARIABLE to what ended runs hold in
# SLICE_NAME, in swap and in files in RAM: what the slice holds
# (read_cgroup_held_bytes), less what each populated cgroup inside it does but
# this run's own scope, RUN_SCOPE_DIR. A populated cgroup there is another live
# run, and what it holds is not left by anybody yet. Returns 1, printing
# nothing, when the slice or such a cgroup cannot be read.
read_slice_held_bytes() {
    local held_variable_name=$1 slice_bytes child_events_path child_dir child_bytes
    read_cgroup_held_bytes slice_bytes "$SLICE_CGROUP_DIR" || return 1
    for child_events_path in "$SLICE_CGROUP_DIR"/*/"$CGROUP_EVENTS_FILE"; do
        [[ -e $child_events_path ]] || continue
        child_dir=${child_events_path%/*}
        [[ $child_dir == "${RUN_SCOPE_DIR-}" ]] && continue
        cgroup_populated_state "$child_events_path"
        case $? in
            1) continue ;;
            2) return 1 ;;
        esac
        read_cgroup_held_bytes child_bytes "$child_dir" || return 1
        slice_bytes=$(( slice_bytes - child_bytes ))
    done
    printf -v "$held_variable_name" '%s' "$slice_bytes"
}

# another_heavy_run_ended_since JOURNAL_TIME — succeeds when the journal has
# the end event of another call's heavy run (a line with a run time, a pid
# other than this one's) dated JOURNAL_TIME or later: what that run left came
# to the slice while this one ran. Times are compared as the journal writes
# them, to the second, so a run that ended in the second this one started
# counts. Fails when there is none, or no journal to read.
another_heavy_run_ended_since() {
    [[ -r $JOURNAL_PATH ]] || return 1
    # The journal columns: 1 is the time, 3 the kind, 6 the pid, 12 the run time.
    awk -F'\t' -v since="$1" -v own_pid="$$" -v heavy_kind="$TICKET_KIND_HEAVY" '
        $1 >= since && $3 == heavy_kind && $6 != own_pid && $12 != "" { found = 1; exit }
        END { exit (found ? 0 : 1) }' "$JOURNAL_PATH" 2>/dev/null
}

# note_held_before_run — notes, for a heavy run about to start, the time (as a
# number, RUN_STARTED_AT, and as the journal writes it, RUN_STARTED_JOURNAL_TIME)
# and what the slice holds already: nothing, when the run is the one that makes
# it. HELD_BEFORE_RUN_BYTES stays empty when that cannot be read, and then
# nothing is said at the run's end.
note_held_before_run() {
    HELD_BEFORE_RUN_BYTES=''
    RUN_STARTED_AT=${EPOCHREALTIME/,/.}
    printf -v RUN_STARTED_JOURNAL_TIME "%($JOURNAL_TIME_FORMAT)T" "$CURRENT_TIME"
    if [[ ! -e $SLICE_CGROUP_DIR ]]; then
        HELD_BEFORE_RUN_BYTES=0
        return 0
    fi
    read_slice_held_bytes HELD_BEFORE_RUN_BYTES || HELD_BEFORE_RUN_BYTES=''
}

# find_memory_dirs — sets MEMORY_DIRS to the directories held in memory that a
# run may write to: those of /tmp, /dev/shm and the user's runtime directory
# that are a tmpfs; or what the test seam names, separated by colons.
find_memory_dirs() {
    local candidate_dir
    MEMORY_DIRS=()
    if [[ -n $TEST_MEMORY_FILE_DIRS ]]; then
        IFS=: read -ra MEMORY_DIRS <<<"$TEST_MEMORY_FILE_DIRS"
        return 0
    fi
    for candidate_dir in /tmp /dev/shm "${XDG_RUNTIME_DIR-}"; do
        [[ $candidate_dir == /* ]] || continue
        # A directory that is not there is not one held in memory.
        [[ $(stat -f -c %T -- "$candidate_dir" 2>/dev/null) == "$MEMORY_FILESYSTEM_TYPE" ]] &&
            MEMORY_DIRS+=("$candidate_dir")
    done
    return 0
}

# weigh_entries — reads on stdin the files find prints with
# -printf '%b\0%H\0%P\0', each as three fields that end in a NUL: the blocks it
# takes, the memory directory it was found in, and its path below that. Prints,
# for each entry of a memory directory that holds such a file, three fields that
# end in a NUL: the bytes those files take, the entry's path, and the deepest
# folder below the memory directory that holds every one of them, which starts
# with the entry's name. For a file at the top of a memory directory, an entry of
# its own, that folder is the file's name. One awk pass, so the shell that reads
# its output takes a step per entry, not per file; a file at the top of a memory
# directory is an entry of its own, and still takes one. A NUL ends each field,
# since a name may hold a tab, at its edge too, or a line break. Byte for byte,
# whatever the locale.
weigh_entries() {
    LC_ALL=C awk -v block_bytes="$FIND_BLOCK_BYTES" '
        BEGIN { RS = "\0"; ORS = "\0" }
        # A file is three records: its blocks, its memory directory, its path.
        NR % 3 == 1 { block_count = $0; next }
        NR % 3 == 2 { memory_dir = $0; next }
        {
            path_below = $0
            entry_name_end = index(path_below, "/")
            entry_name = entry_name_end ? substr(path_below, 1, entry_name_end - 1) : path_below
            entry_path = memory_dir "/" entry_name
            bytes_by_entry[entry_path] += block_count * block_bytes
            file_folder = path_below
            sub(/\/[^\/]*$/, "", file_folder)
            if (!(entry_path in folder_by_entry)) {
                folder_by_entry[entry_path] = file_folder
                next
            }
            # Drops components from the end of the folder until it is the
            # file folder or one of its parents. Compared with != and substr,
            # never as a pattern; files of one entry share its name, so this
            # stops there.
            common_folder = folder_by_entry[entry_path]
            while (file_folder != common_folder &&
                   substr(file_folder, 1, length(common_folder) + 1) != common_folder "/" &&
                   index(common_folder, "/"))
                sub(/\/[^\/]*$/, "", common_folder)
            folder_by_entry[entry_path] = common_folder
        }
        END {
            for (entry_path in bytes_by_entry) {
                print sprintf("%.0f", bytes_by_entry[entry_path])
                print entry_path
                print folder_by_entry[entry_path]
            }
        }'
}

# weigh_written_files — weighs this user's files changed since RUN_STARTED_AT,
# by entry of a memory directory (find_memory_dirs, weigh_entries): sets
# WRITTEN_BYTES_BY_ENTRY to what they take in each, WRITTEN_FOLDER_BY_ENTRY to
# the deepest folder below the memory directory that holds every one of them,
# and WRITTEN_FILES_BYTES to what they take in all, whoever of this user's
# programs wrote them: 0 when there is none, or no memory directory. A file's
# change time decides: cp and npm set a modification time of old.
weigh_written_files() {
    local entry_bytes entry_path folder_below
    declare -gA WRITTEN_BYTES_BY_ENTRY=() WRITTEN_FOLDER_BY_ENTRY=()
    WRITTEN_FILES_BYTES=0
    find_memory_dirs
    (( ${#MEMORY_DIRS[@]} > 0 )) || return 0
    # One pass per entry, not per file. With IFS empty, read keeps a tab or a
    # space at a name's edge. Other users' directories cannot be read, and
    # hold nothing of the run's.
    while IFS= read -r -d '' entry_bytes && IFS= read -r -d '' entry_path &&
          IFS= read -r -d '' folder_below; do
        [[ $entry_bytes =~ ^[0-9]+$ ]] || continue
        WRITTEN_BYTES_BY_ENTRY[$entry_path]=$entry_bytes
        WRITTEN_FOLDER_BY_ENTRY[$entry_path]=$folder_below
        WRITTEN_FILES_BYTES=$(( WRITTEN_FILES_BYTES + entry_bytes ))
    done < <(find "${MEMORY_DIRS[@]}" -xdev -type f -user "$UID" -newerct "@$RUN_STARTED_AT" \
                  -printf '%b\0%H\0%P\0' 2>/dev/null | weigh_entries)
}

# find_left_folder LEFT_BYTES — sets LEFT_FOLDER to where the files
# weigh_written_files weighed most likely account for LEFT_BYTES, and
# LEFT_FOLDER_BYTES to what they take. Of the entries that can account for
# LEFT_BYTES (LEFT_FOLDER_LEAST_PERCENT to LEFT_FOLDER_MOST_PERCENT of it), the
# one closest to it wins. LEFT_FOLDER is the deepest folder in that entry that
# holds every one of those files: a folder many runs share is not named whole.
# It is empty when no entry can account for LEFT_BYTES. The entries are weighed
# in the order of their paths' bytes, so of two equally close the first by name
# wins, and which is named never follows the order of bash's hash or awk's.
find_left_folder() {
    local left_bytes=$1 entry_bytes entry_path entry_distance best_distance=''
    local -a sorted_entry_paths=()
    LEFT_FOLDER='' LEFT_FOLDER_BYTES=0
    (( ${#WRITTEN_BYTES_BY_ENTRY[@]} > 0 )) || return 0
    # A path may hold any byte but NUL, a line break too.
    mapfile -t -d '' sorted_entry_paths < <(printf '%s\0' "${!WRITTEN_BYTES_BY_ENTRY[@]}" | LC_ALL=C sort -z)
    for entry_path in "${sorted_entry_paths[@]}"; do
        entry_bytes=${WRITTEN_BYTES_BY_ENTRY[$entry_path]}
        (( entry_bytes * WHOLE_PERCENT <= left_bytes * LEFT_FOLDER_MOST_PERCENT &&
           entry_bytes * WHOLE_PERCENT >= left_bytes * LEFT_FOLDER_LEAST_PERCENT )) || continue
        entry_distance=$(( entry_bytes - left_bytes ))
        (( entry_distance < 0 )) && entry_distance=$(( -entry_distance ))
        if [[ -z $best_distance ]] || (( entry_distance < best_distance )); then
            # The entry's path less its name is the memory directory, and the
            # folder below that starts with the entry's name.
            LEFT_FOLDER="${entry_path%/*}/${WRITTEN_FOLDER_BY_ENTRY[$entry_path]}"
            LEFT_FOLDER_BYTES=$entry_bytes best_distance=$entry_distance
        fi
    done
}

# set_printable_path PATH — sets PRINTABLE_PATH to PATH with each control
# character replaced by a space, as the journal does with a line break and a
# tab: a folder's name cannot split a line on stderr, nor send the terminal a
# sequence. The path is for reading, not to be used.
set_printable_path() {
    PRINTABLE_PATH=${1//[[:cntrl:]]/ }
}

# report_left_in_memory — once a heavy run has ended and its scope is stopped:
# when it left LEAST_LEFT_MIB or more in memory, says on stderr how much and
# most likely where, and adds `left_mib=N`, and `left_path=PATH` when a folder
# accounts for it, to the end event's detail. The path comes last there, since
# it may hold spaces. When the files written during the run hold less than
# LEFT_FOLDER_LEAST_PERCENT of it together, the figure is too high, or not of
# files: says what those files hold in its place, when that is LEAST_LEFT_MIB or
# more, and adds the rest as `unplaced_mib=N`, first; when it is less, says
# nothing, and `unplaced_mib=N` is the whole figure. Says nothing when the scope
# is still populated: a run that could not be stopped has left nothing yet. Says
# nothing either when another heavy run has ended since this one started
# (another_heavy_run_ended_since): what that one left would be counted as this
# one's.
report_left_in_memory() {
    local held_bytes left_bytes left_mib folder_text
    local least_left_bytes=$(( LEAST_LEFT_MIB * BYTES_PER_MIB ))
    [[ -n ${HELD_BEFORE_RUN_BYTES-} ]] || return 0
    scope_populated_state "$RUN_SCOPE_DIR" && return 0
    another_heavy_run_ended_since "$RUN_STARTED_JOURNAL_TIME" && return 0
    read_slice_held_bytes held_bytes || return 0
    left_bytes=$(( held_bytes - HELD_BEFORE_RUN_BYTES ))
    (( left_bytes >= least_left_bytes )) || return 0
    weigh_written_files
    if (( WRITTEN_FILES_BYTES * WHOLE_PERCENT < left_bytes * LEFT_FOLDER_LEAST_PERCENT )); then
        if (( WRITTEN_FILES_BYTES < least_left_bytes )); then
            add_run_detail "unplaced_mib=$(( left_bytes / BYTES_PER_MIB ))"
            return 0
        fi
        add_run_detail "unplaced_mib=$(( (left_bytes - WRITTEN_FILES_BYTES) / BYTES_PER_MIB ))"
        left_bytes=$WRITTEN_FILES_BYTES
    fi
    left_mib=$(( left_bytes / BYTES_PER_MIB ))
    add_run_detail "left_mib=$left_mib"
    find_left_folder "$left_bytes"
    folder_text='in files spread over several places, or in a folder that holds more than that'
    if [[ -n $LEFT_FOLDER ]]; then
        set_printable_path "$LEFT_FOLDER"
        folder_text="most likely $PRINTABLE_PATH ($(( LEFT_FOLDER_BYTES / BYTES_PER_MIB )) MiB)"
        add_run_detail "left_path=$LEFT_FOLDER"
    fi
    printf 'checks: %s — left %s MiB in memory when it ended, %s; until they are deleted, every later run has that much less of the memory and swap of %s\n' \
        "$RUN_LABEL" "$left_mib" "$folder_text" "$SLICE_NAME" >&2
}

# holds_what_was_left PATH LEFT_TIME — succeeds when PATH is, or holds, a file
# last changed no later than LEFT_TIME, the journal's time of the run that left
# PATH: some of what that run left is still there. A folder that has been
# emptied since, or removed and made again (by a restart too, which empties
# every directory held in memory), holds none: clearing it would free nothing
# of what the journal tells of. Fails too when LEFT_TIME cannot be read as a
# time, or PATH is gone.
holds_what_was_left() {
    local left_path=$1 left_at file_from_then
    left_at=$(date -d "$2" +%s 2>/dev/null) || return 1
    file_from_then=$(find "$left_path" -xdev -type f \
                          ! -newerct "@$(( left_at + JOURNAL_TIME_SLACK_S ))" -print -quit 2>/dev/null)
    [[ -n $file_from_then ]]
}

# recorded_left_folders_text — prints the folders the journal says ended runs
# left in memory, of those that still hold a file from then
# (holds_what_was_left): the MAX_FOLDERS_NAMED largest, as
# `PATH (N MiB, left by LABEL on DATE), …`. A path left more than once counts as
# it was left last. Prints nothing when there is none, or no journal.
recorded_left_folders_text() {
    local left_mib left_time recorded_label left_path folders_text='' named_count=0
    while (( named_count < MAX_FOLDERS_NAMED )) &&
          IFS=$'\t' read -r left_mib left_time recorded_label left_path; do
        holds_what_was_left "$left_path" "$left_time" || continue
        set_printable_path "$left_path"
        folders_text+="${folders_text:+, }$PRINTABLE_PATH ($left_mib MiB, left by $recorded_label"
        folders_text+=" on ${left_time:0:JOURNAL_DATE_LENGTH})"
        named_count=$(( named_count + 1 ))
    done < <(awk -F'\t' '
        # The journal columns: 1 is the time, 4 the label, 15 the detail.
        match($15, /(^| )left_mib=[0-9]+ left_path=/) {
            sizes = substr($15, RSTART, RLENGTH)
            gsub(/[^0-9]/, "", sizes)
            path = substr($15, RSTART + RLENGTH)
            line_by_path[path] = sizes "\t" $1 "\t" $4 "\t" path
        }
        END { for (path in line_by_path) print line_by_path[path] }' "$JOURNAL_PATH" 2>/dev/null | sort -rn)
    printf '%s' "$folders_text"
}
