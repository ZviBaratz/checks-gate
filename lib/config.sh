# shellcheck shell=bash
# shellcheck disable=SC2034  # this module's job is to set what the other modules read
#
# lib/config.sh — the settings of `checks`, its test seams and
# its resolved paths. Sourced by bin/checks and by scripts/test-checks.sh.
#
# SETTINGS ARE CONSTANTS, NEVER CALLER ENVIRONMENT (docs/design.md, "Interface"): a
# caller cannot widen its own gate with one assignment. The only overrides are
# the named CHECKS_TEST_* seams, honoured only when CHECKS_TEST_ROOT is an
# absolute, existing directory; without it every CHECKS_TEST_* is ignored.

# Sourced twice in one shell, a second `readonly` would fail. The guard reads
# the readonly ATTRIBUTE, which no caller environment can supply, so an
# exported SLOTS=9 cannot skip the declarations: they overwrite it.
if [[ $(declare -p SLOTS 2>/dev/null) != 'declare -r'* ]]; then
    # Two heavy runs at once, decided 2026-12-13 (docs/design.md, "Decided").
    readonly SLOTS=2
    # What the heavy runs live at once may add up to, a second run's need
    # included: the slice's MemoryHigh, the line past which they are throttled
    # together. Each live run counts at the larger of its need and its scope's
    # peak so far (records.sh). Measured 2026-12-13 (docs/design.md, "Two runs
    # at once"): 84% of runs peak under 1 GiB, and two together add to 6 GiB or
    # less in 95 of 100 pairs.
    readonly RUNS_BUDGET_MIB=6144
    # A run that fits may start ahead of a head that cannot, for this long from
    # the head's first wait on memory or on the budget. Every wait on memory that ended
    # in a start cleared within 6 minutes; the stall this ends lasted 41.
    readonly MAX_PASSED_S=600
    readonly MIN_AVAILABLE_MIB=2048
    readonly UNKNOWN_NEED_MIB=1536
    readonly MAX_NEED_MIB=8192
    readonly MAX_WAIT_S=3600
    # Two hours: long enough for a suite of up to 38 min on CI runners to
    # finish at CPUWeight=20 while the rest of the machine is busy.
    readonly MAX_RUN_S=7200
    readonly RUN_LIMIT_BACKSTOP_S=300
    # A heavy run is starved when checks.slice is at both its memory.high and
    # its memory.swap.max, and the run is stalled; after this long without a
    # break it is stopped (starvation.sh). Measured both ways, 2026-12-12
    # (docs/design.md, "A starved run"): the longest healthy run known to have
    # stalled there took 4 min 18 s in all, and the two starved ones 35 and
    # 66 min.
    readonly MAX_STARVED_S=600
    # This much of a limit counts as at it.
    readonly STARVED_AT_LIMIT_PERCENT=98
    # The least `full avg60` of memory pressure that counts as stalled: half the
    # lowest reading of a starved run once it had stalled. From then on the whole
    # machine read 6.02 to 13.9; with a healthy run of 1 h 53 min that had
    # reached both limits, 0.2.
    # Time is what spares a healthy run that stalls for a few minutes: one read 6.5.
    readonly STARVED_MIN_FULL_PRESSURE_PERCENT=3
    # A heavy run that leaves this much in memory is told so
    # (left-in-memory.sh): 3% of what the slice may hold in swap. On 2026-12-13
    # one run's files in /tmp passed it, at 764 MiB; the next largest took 17.5.
    readonly LEAST_LEFT_MIB=64
    readonly POLL_S=10
    readonly NOTICE_S=600
    readonly STALLED_AFTER_S=60
    readonly SCOPE_STOP_TIMEOUT_S=10
    readonly RECORD_FORMAT=1

    # Heavy runs go to checks.slice; an exclusive run goes to app.slice, beside
    # the user's apps, since it wants the machine and not a throttle.
    readonly HEAVY_SLICE_NAME=checks.slice
    readonly EXCLUSIVE_SLICE_NAME=app.slice
    # The slice's limits. Each memory limit is written once, in GiB, and both
    # of its forms derive from that: the unit's value (systemd's G is 1024³
    # bytes) and the bytes the kernel's memory.* files report, for comparing
    # the two. Neither form can then drift from the other.
    readonly BYTES_PER_GIB=$(( 1024 * 1024 * 1024 ))
    readonly SLICE_CPU_WEIGHT=20
    readonly SLICE_MEMORY_HIGH_GIB=6
    readonly SLICE_MEMORY_MAX_GIB=8
    readonly SLICE_MEMORY_SWAP_MAX_GIB=2
    readonly SLICE_MEMORY_HIGH="${SLICE_MEMORY_HIGH_GIB}G"
    readonly SLICE_MEMORY_MAX="${SLICE_MEMORY_MAX_GIB}G"
    readonly SLICE_MEMORY_SWAP_MAX="${SLICE_MEMORY_SWAP_MAX_GIB}G"
    readonly SLICE_MEMORY_HIGH_BYTES=$(( SLICE_MEMORY_HIGH_GIB * BYTES_PER_GIB ))
    readonly SLICE_MEMORY_MAX_BYTES=$(( SLICE_MEMORY_MAX_GIB * BYTES_PER_GIB ))
    readonly SLICE_MEMORY_SWAP_MAX_BYTES=$(( SLICE_MEMORY_SWAP_MAX_GIB * BYTES_PER_GIB ))

    # Where the kernel mounts the cgroup v2 hierarchy; /proc/PID/cgroup names a
    # cgroup by its path below it.
    readonly CGROUP_FS_ROOT=/sys/fs/cgroup

    readonly MILLISECONDS_PER_SECOND=1000
    # A runtime directory with any of these mode bits set is refused.
    readonly GROUP_AND_WORLD_WRITE_BITS=$(( 8#022 ))
    readonly EX_USAGE=64
    readonly EX_TEMPFAIL=75
fi

# The directory this module lives in, resolved, and from it the command's own
# path: bin/checks sits beside lib/.
CHECKS_LIB_DIR="$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")"

# resolve_seam VARIABLE SEAM DEFAULT — sets VARIABLE to the value of the seam
# variable named SEAM when test seams are honoured and SEAM is set and not
# empty; otherwise to DEFAULT. Reads CHECKS_TEST_ROOT_IN_FORCE.
resolve_seam() {
    local variable_name=$1 seam_name=$2 default_value=$3
    local seam_value=${!seam_name-}
    if [[ -n $CHECKS_TEST_ROOT_IN_FORCE && -n $seam_value ]]; then
        printf -v "$variable_name" '%s' "$seam_value"
    else
        printf -v "$variable_name" '%s' "$default_value"
    fi
}

# resolve_timing_ms VARIABLE SEAM DEFAULT_S — sets VARIABLE to a timing in
# integer milliseconds: the seam SEAM's seconds when resolve_seam honours it
# (whole or decimal; places past the third are dropped), else DEFAULT_S.
# Prints the reason, naming SEAM, and returns 64 when that is not a number of
# seconds.
resolve_timing_ms() {
    local variable_name=$1 seam_name=$2 default_seconds=$3 timing_seconds
    resolve_seam timing_seconds "$seam_name" "$default_seconds"
    if [[ ! $timing_seconds =~ ^([0-9]+)(\.([0-9]+))?$ ]]; then
        printf 'checks: the test seam %s is not a number of seconds: %s\n' "$seam_name" "$timing_seconds" >&2
        return "$EX_USAGE"
    fi
    local whole_seconds=${BASH_REMATCH[1]} fraction_digits="${BASH_REMATCH[3]}000"
    local milliseconds=$(( 10#$whole_seconds * MILLISECONDS_PER_SECOND + 10#${fraction_digits:0:3} ))
    printf -v "$variable_name" '%d' "$milliseconds"
}

# checks_load_settings — resolves everything the other modules read: whether
# test seams are honoured (CHECKS_TEST_ROOT_IN_FORCE), SLICE_NAME, CHECKS_SELF,
# the paths RUNTIME_DIR, QUEUE_DIR, RUNS_DIR, SLOT_LOCK_PATHS (one lock a slot;
# SLOT_LOCK_PATH is the first), ADMISSION_LOCK_PATH, STATE_DIR,
# JOURNAL_PATH, WINDOWS_DIR, USER_MANAGER_CGROUP_PATH, USER_CGROUP_DIR,
# SLICE_CGROUP_DIR, MEMINFO_PATH,
# SELF_CGROUP_PATH, SYSTEMD_RUN_BIN and SYSTEMCTL_BIN, TEST_SCOPE_MEMORY_MAX,
# TEST_MEMORY_FILE_DIRS,
# and the timings POLL_MS, NOTICE_MS, MAX_WAIT_MS, MAX_RUN_MS, MAX_STARVED_MS,
# MAX_PASSED_MS and STALLED_AFTER_MS. Safe to call again (a table calls it once per test root).
# With no usable XDG_RUNTIME_DIR, RUNTIME_DIR and the paths under it are empty
# and ensure_runtime_dir says so. Prints the reason and returns 64 when a
# timing seam is not a number of seconds; else returns 0.
checks_load_settings() {
    CHECKS_TEST_ROOT_IN_FORCE=''
    if [[ ${CHECKS_TEST_ROOT-} == /* && -d ${CHECKS_TEST_ROOT-} ]]; then
        CHECKS_TEST_ROOT_IN_FORCE=$CHECKS_TEST_ROOT
    fi

    CHECKS_SELF="${CHECKS_LIB_DIR%/*}/bin/checks"
    resolve_seam SLICE_NAME CHECKS_TEST_SLICE_NAME "$HEAVY_SLICE_NAME"

    # Under a test root the runtime, state and windows directories always live
    # under it, whatever the XDG variables say.
    local home_dir=~
    if [[ -n $CHECKS_TEST_ROOT_IN_FORCE ]]; then
        RUNTIME_DIR="$CHECKS_TEST_ROOT_IN_FORCE/runtime/checks"
        STATE_DIR="$CHECKS_TEST_ROOT_IN_FORCE/state"
        WINDOWS_DIR="$CHECKS_TEST_ROOT_IN_FORCE/windows.d"
    else
        # The XDG base directory spec ignores a relative path, and so does this.
        RUNTIME_DIR=''
        [[ ${XDG_RUNTIME_DIR-} == /* ]] && RUNTIME_DIR="$XDG_RUNTIME_DIR/checks"
        local state_home="$home_dir/.local/state" config_home="$home_dir/.config"
        [[ ${XDG_STATE_HOME-} == /* ]] && state_home=$XDG_STATE_HOME
        [[ ${XDG_CONFIG_HOME-} == /* ]] && config_home=$XDG_CONFIG_HOME
        STATE_DIR="$state_home/checks"
        WINDOWS_DIR="$config_home/checks/windows.d"
    fi
    QUEUE_DIR='' RUNS_DIR='' SLOT_LOCK_PATH='' ADMISSION_LOCK_PATH=''
    SLOT_LOCK_PATHS=()
    if [[ -n $RUNTIME_DIR ]]; then
        QUEUE_DIR="$RUNTIME_DIR/queue"
        RUNS_DIR="$RUNTIME_DIR/runs"
        # The first slot keeps the name the one slot had; each further slot
        # adds its number: slot-2.lock.
        SLOT_LOCK_PATH="$RUNTIME_DIR/slot.lock"
        SLOT_LOCK_PATHS=("$SLOT_LOCK_PATH")
        local slot_number
        for (( slot_number = 2; slot_number <= SLOTS; slot_number++ )); do
            SLOT_LOCK_PATHS+=("$RUNTIME_DIR/slot-$slot_number.lock")
        done
        ADMISSION_LOCK_PATH="$RUNTIME_DIR/admission.lock"
    fi
    JOURNAL_PATH="$STATE_DIR/journal.tsv"

    # The user manager's cgroup as /proc/PID/cgroup names it, whatever directory
    # a test seam puts its files in: a run's expected cgroup is this, its
    # slice and its unit.
    USER_MANAGER_CGROUP_PATH="/user.slice/user-$UID.slice/user@$UID.service"
    local real_user_cgroup_dir="$CGROUP_FS_ROOT$USER_MANAGER_CGROUP_PATH"
    resolve_seam USER_CGROUP_DIR CHECKS_TEST_USER_CGROUP_DIR "$real_user_cgroup_dir"
    SLICE_CGROUP_DIR="$USER_CGROUP_DIR/$SLICE_NAME"
    resolve_seam MEMINFO_PATH CHECKS_TEST_MEMINFO /proc/meminfo
    resolve_seam SELF_CGROUP_PATH CHECKS_TEST_SELF_CGROUP /proc/self/cgroup
    resolve_seam SYSTEMD_RUN_BIN CHECKS_TEST_SYSTEMD_RUN systemd-run
    resolve_seam SYSTEMCTL_BIN CHECKS_TEST_SYSTEMCTL systemctl
    # Empty unless a test sets it: then the scope gets -p MemoryMax=<it> and
    # -p MemorySwapMax=0, for the real check's OOM row.
    resolve_seam TEST_SCOPE_MEMORY_MAX CHECKS_TEST_SCOPE_MEMORY_MAX ''
    # Empty unless a test sets it: then the directories, separated by colons,
    # that stand for those held in memory (left-in-memory.sh).
    resolve_seam TEST_MEMORY_FILE_DIRS CHECKS_TEST_MEMORY_FILE_DIRS ''

    resolve_timing_ms POLL_MS CHECKS_TEST_POLL_S "$POLL_S" || return
    resolve_timing_ms NOTICE_MS CHECKS_TEST_NOTICE_S "$NOTICE_S" || return
    resolve_timing_ms MAX_WAIT_MS CHECKS_TEST_MAX_WAIT_S "$MAX_WAIT_S" || return
    resolve_timing_ms MAX_RUN_MS CHECKS_TEST_MAX_RUN_S "$MAX_RUN_S" || return
    resolve_timing_ms MAX_STARVED_MS CHECKS_TEST_MAX_STARVED_S "$MAX_STARVED_S" || return
    resolve_timing_ms MAX_PASSED_MS CHECKS_TEST_MAX_PASSED_S "$MAX_PASSED_S" || return
    resolve_timing_ms STALLED_AFTER_MS CHECKS_TEST_STALLED_AFTER_S "$STALLED_AFTER_S" || return
    return 0
}

# give_up_line REASON — prints the line every give-up (exit 75) ends with: the
# reason, and what 75 asks of the caller.
give_up_line() {
    printf 'checks: %s — not run; report it, and do not rerun the command without checks\n' "$1" >&2
}

# make_private_dir PATH — makes PATH a directory with mode 0700 unless one is
# already there. A concurrent call making it first is not an error. Prints
# nothing; returns 1 when PATH is not a directory afterwards, with mkdir's error
# in MAKE_PRIVATE_DIR_ERROR.
make_private_dir() {
    local dir_path=$1
    MAKE_PRIVATE_DIR_ERROR=''
    [[ -d $dir_path && ! -L $dir_path ]] && return 0
    MAKE_PRIVATE_DIR_ERROR=$(mkdir -m 0700 -- "$dir_path" 2>&1) && return 0
    [[ -d $dir_path && ! -L $dir_path ]]
}

# ensure_runtime_dir — makes RUNTIME_DIR 0700 on a fresh boot, with queue/ and
# runs/ in it, and refuses one that is not this user's private directory: a
# symlink, not a directory, owned by someone else, or group- or
# world-writable. Returns 0, or prints the reason and returns 75.
ensure_runtime_dir() {
    if [[ -z $RUNTIME_DIR ]]; then
        give_up_line "no XDG_RUNTIME_DIR, so no runtime directory to queue in"
        return "$EX_TEMPFAIL"
    fi
    if [[ ! -e $RUNTIME_DIR && ! -L $RUNTIME_DIR ]] && ! make_private_dir "$RUNTIME_DIR"; then
        give_up_line "could not make the runtime directory $RUNTIME_DIR: $MAKE_PRIVATE_DIR_ERROR"
        return "$EX_TEMPFAIL"
    fi
    if [[ -L $RUNTIME_DIR || ! -d $RUNTIME_DIR ]]; then
        give_up_line "the runtime directory $RUNTIME_DIR is not a directory of its own (a symlink, or another file)"
        return "$EX_TEMPFAIL"
    fi
    local owner_and_mode owner_uid mode_octal stat_error
    if ! owner_and_mode=$(stat -c '%u %a' -- "$RUNTIME_DIR" 2>&1); then
        stat_error=$owner_and_mode
        give_up_line "could not read the owner of the runtime directory $RUNTIME_DIR: $stat_error"
        return "$EX_TEMPFAIL"
    fi
    owner_uid=${owner_and_mode% *}
    mode_octal=${owner_and_mode#* }
    if (( owner_uid != EUID )); then
        give_up_line "the runtime directory $RUNTIME_DIR is owned by uid $owner_uid, not by you (uid $EUID)"
        return "$EX_TEMPFAIL"
    fi
    if (( 8#$mode_octal & GROUP_AND_WORLD_WRITE_BITS )); then
        give_up_line "the runtime directory $RUNTIME_DIR is group- or world-writable (mode $mode_octal)"
        return "$EX_TEMPFAIL"
    fi
    local runtime_subdir
    for runtime_subdir in "$QUEUE_DIR" "$RUNS_DIR"; do
        if ! make_private_dir "$runtime_subdir"; then
            give_up_line "could not make $runtime_subdir in the runtime directory: ${MAKE_PRIVATE_DIR_ERROR:-it is not a directory}"
            return "$EX_TEMPFAIL"
        fi
    done
    return 0
}
