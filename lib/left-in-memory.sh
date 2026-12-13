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
# the files stay, so only their sum tells. One heavy run is live at a time, so
# the difference is the run's.
#
# Which folder is a guess, since the kernel does not tell whose a page is: the
# one with the most that was written during the run, as long as it can account
# for what was left. Other programs write to /tmp too: one that holds more than
# was left is not the run's, and one that holds less than half explains little.
#
# Doubt is never said: a slice file that cannot be read prints nothing, and a
# run's status never depends on any of this.
#
# Reads from config.sh: SLICE_CGROUP_DIR, JOURNAL_PATH, LEAST_LEFT_MIB and
# TEST_MEMORY_FILE_DIRS; from run.sh: RUN_LABEL and add_run_detail; from
# contained.sh: RUN_SCOPE_DIR; read_byte_count and WHOLE_PERCENT from
# starvation.sh; BYTES_PER_MIB from in-scope.sh; scope_populated_state from
# records.sh. Sets HELD_BEFORE_RUN_BYTES and RUN_STARTED_AT.

readonly MEMORY_STAT_FILE=memory.stat
readonly SWAP_USE_FILE=memory.swap.current
# The most and the least of what was left that the folder named may hold. The
# most is over 100: files that ended runs left may be deleted during the run,
# which makes what it left read as less.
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

# read_slice_held_bytes VARIABLE — sets VARIABLE to what SLICE_NAME holds in
# swap and in files in RAM (the shmem of its memory.stat). Returns 1, printing
# nothing, when either cannot be read.
read_slice_held_bytes() {
    local held_variable_name=$1 swap_bytes stat_key stat_value shmem_bytes=''
    read_byte_count swap_bytes "$SLICE_CGROUP_DIR/$SWAP_USE_FILE" || return 1
    {
        while read -r stat_key stat_value; do
            if [[ $stat_key == shmem ]]; then
                shmem_bytes=$stat_value
                break
            fi
        done <"$SLICE_CGROUP_DIR/$MEMORY_STAT_FILE"
    } 2>/dev/null
    [[ $shmem_bytes =~ ^[0-9]+$ ]] || return 1
    printf -v "$held_variable_name" '%s' "$(( swap_bytes + shmem_bytes ))"
}

# note_held_before_run — notes, for a heavy run about to start, the time and
# what the slice holds already: nothing, when the run is the one that makes it.
# HELD_BEFORE_RUN_BYTES stays empty when that cannot be read, and then nothing
# is said at the run's end.
note_held_before_run() {
    HELD_BEFORE_RUN_BYTES=''
    RUN_STARTED_AT=${EPOCHREALTIME/,/.}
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

# find_left_folder LEFT_BYTES — sets LEFT_FOLDER to the entry of a memory
# directory (find_memory_dirs) in which this user's files written since
# RUN_STARTED_AT take the most, among those that can account for LEFT_BYTES
# (LEFT_FOLDER_LEAST_PERCENT to LEFT_FOLDER_MOST_PERCENT of it), and
# LEFT_FOLDER_BYTES to what they take. LEFT_FOLDER is empty when there is none.
# A file's change time decides: cp and npm set a modification time of old.
find_left_folder() {
    local left_bytes=$1 block_count memory_dir path_below entry_path entry_bytes
    local -A bytes_by_entry=()
    LEFT_FOLDER='' LEFT_FOLDER_BYTES=0
    find_memory_dirs
    (( ${#MEMORY_DIRS[@]} > 0 )) || return 0
    # Other users' directories cannot be read, and hold nothing of the run's.
    while IFS=$'\t' read -r -d '' block_count memory_dir path_below; do
        entry_path="$memory_dir/${path_below%%/*}"
        bytes_by_entry[$entry_path]=$(( ${bytes_by_entry[$entry_path]:-0} + block_count * FIND_BLOCK_BYTES ))
    done < <(find "${MEMORY_DIRS[@]}" -xdev -type f -user "$UID" -newerct "@$RUN_STARTED_AT" \
                  -printf '%b\t%H\t%P\0' 2>/dev/null)
    for entry_path in "${!bytes_by_entry[@]}"; do
        entry_bytes=${bytes_by_entry[$entry_path]}
        if (( entry_bytes > LEFT_FOLDER_BYTES &&
              entry_bytes * WHOLE_PERCENT <= left_bytes * LEFT_FOLDER_MOST_PERCENT &&
              entry_bytes * WHOLE_PERCENT >= left_bytes * LEFT_FOLDER_LEAST_PERCENT )); then
            LEFT_FOLDER=$entry_path LEFT_FOLDER_BYTES=$entry_bytes
        fi
    done
}

# report_left_in_memory — once a heavy run has ended and its scope is stopped:
# when it left LEAST_LEFT_MIB or more in memory, says on stderr how much and
# most likely where, and adds `left_mib=N`, and `left_path=PATH` when a folder
# accounts for it, to the end event's detail. The path comes last there, since
# it may hold spaces. Says nothing when the scope is still populated: a run that
# could not be stopped has left nothing yet.
report_left_in_memory() {
    local held_bytes left_bytes left_mib folder_text
    [[ -n ${HELD_BEFORE_RUN_BYTES-} ]] || return 0
    scope_populated_state "$RUN_SCOPE_DIR" && return 0
    read_slice_held_bytes held_bytes || return 0
    left_bytes=$(( held_bytes - HELD_BEFORE_RUN_BYTES ))
    (( left_bytes >= LEAST_LEFT_MIB * BYTES_PER_MIB )) || return 0
    left_mib=$(( left_bytes / BYTES_PER_MIB ))
    add_run_detail "left_mib=$left_mib"
    find_left_folder "$left_bytes"
    folder_text='in files checks could not place'
    if [[ -n $LEFT_FOLDER ]]; then
        folder_text="most likely $LEFT_FOLDER ($(( LEFT_FOLDER_BYTES / BYTES_PER_MIB )) MiB)"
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
        folders_text+="${folders_text:+, }$left_path ($left_mib MiB, left by $recorded_label"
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
