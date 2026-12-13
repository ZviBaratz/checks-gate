# shellcheck shell=bash
#
# lib/link-line.sh — for bin/checks-link: checks one line from another machine's checks-report,
# and writes the machine's file from what the line said. Sourced, never run.
#
# A line is tab-separated key=value fields, the first `format=1`. Every key must be known, every
# value a short plain word or a number in range, written as JSON writes it (no leading zero), and no
# key but `job` may come twice; anything else drops the whole line. So nothing the machine sends reaches the file unchecked, and the file needs
# no escaping: no value can hold a quote, a backslash or a control character.

readonly LINK_WIRE_FORMAT=1
readonly MACHINE_FILE_FORMAT=1
# The longest line taken, in bytes, not counting its newline. A line of LINK_MAX_JOBS jobs at their
# longest stays under it.
# shellcheck disable=SC2034  # read by bin/checks-link
readonly LINK_LINE_MAX_BYTES=8192
readonly LINK_MAX_JOBS=32
# A key's shape, checked before it is looked up.
readonly LINK_KEY_PATTERN='^[a-z][a-z0-9_]{0,31}$'
# Numbers as JSON writes them: no leading zero, which JSON refuses.
readonly LINK_DECIMAL='(0|[1-9][0-9]{0,3})(\.[0-9]{1,2})?'
declare -A LINK_VALUE_PATTERNS=(
    [load1]="^($LINK_DECIMAL)?\$"
    [cpus]='^([1-9][0-9]{0,3})?$'
    [mem_available_mib]='^(0|[1-9][0-9]{0,7})?$'
    [slots_total]='^(0|[1-9][0-9]{0,2})?$'
    [load_limit]="^($LINK_DECIMAL)?\$"
    [waiting]='^(0|[1-9][0-9]{0,3})?$'
    [accepting]='^(yes|no)?$'
    [refuses_because]='^(slots|load|memory)?$'
)
readonly LINK_VALUE_PATTERNS
# The fields of a job, in order, split on `|`.
readonly -a LINK_JOB_FIELDS=(label project started_at source remote_run)
declare -A LINK_JOB_PATTERNS=(
    # As checks-report's LABEL_PATTERN: a program's name and one more word, or the script that
    # `npm run` or the like starts (SCRIPT_RUNNER_SUBCOMMANDS in lib/words.sh) as a third.
    [label]='^([A-Za-z0-9][A-Za-z0-9._+-]{0,31}( [A-Za-z][A-Za-z._+-]{0,31})?|(npm|pnpm) (run|run-script) [a-z][a-z_-]{0,19}|(yarn|bun) run [a-z][a-z_-]{0,19}|deno task [a-z][a-z_-]{0,19})?$'
    [project]='^([A-Za-z0-9][A-Za-z0-9._-]{0,63})?$'
    [started_at]='^([1-9][0-9]{0,11})?$'
    [source]='^(checks|other)$'
    [remote_run]='^([A-Za-z0-9][A-Za-z0-9._-]{0,63})?$'
)
readonly LINK_JOB_PATTERNS
# The numbers of the file, written bare; the rest of the machine's fields are strings.
readonly -a MACHINE_NUMBER_KEYS=(load1 load_limit cpus mem_available_mib slots_total waiting)

# What the last good line said: its values by key, its jobs as JSON, and when it came. And why the
# last line refused was refused, for the service's journal.
line_refused_because=''
declare -A machine_values=()
machine_jobs_json='[]'
machine_state_at=''

# json_number VALUE — sets REPLY to VALUE, or to null when it is empty.
json_number() { REPLY=${1:-null}; }

# json_string VALUE — sets REPLY to VALUE quoted, or to null when it is empty. VALUE was checked
# against a pattern with no quote or backslash in it.
json_string() { if [[ -n $1 ]]; then REPLY="\"$1\""; else REPLY=null; fi; }

# job_as_json JOB_VALUE — sets REPLY to one job of a line as a JSON object, or fails when it does
# not have its five fields, each matching its pattern.
job_as_json() {
    local -a job_values
    local field_index field_name job_json='' separators=${1//[^|]/}
    (( ${#separators} == ${#LINK_JOB_FIELDS[@]} - 1 )) || return 1
    IFS='|' read -r -a job_values <<<"$1"
    for field_index in "${!LINK_JOB_FIELDS[@]}"; do
        field_name=${LINK_JOB_FIELDS[field_index]}
        [[ ${job_values[field_index]-} =~ ${LINK_JOB_PATTERNS[$field_name]} ]] || return 1
        if [[ $field_name == started_at ]]; then
            json_number "${job_values[field_index]-}"
        else
            json_string "${job_values[field_index]-}"
        fi
        job_json+="${job_json:+,}\"$field_name\":$REPLY"
    done
    REPLY="{$job_json}"
}

# shellcheck disable=SC2034  # line_refused_because is read by bin/checks-link
# take_line LINE — checks LINE; when it is good, keeps what it said as the machine's values and
# sets machine_state_at to now. Fails, changing nothing, when it is not.
take_line() {
    local -a fields
    local -A seen_values=()
    local field key value jobs_json='' job_count=0
    IFS=$'\t' read -r -a fields <<<"$1"
    line_refused_because='its first field is not format=1'
    [[ ${fields[0]-} == "format=$LINK_WIRE_FORMAT" ]] || return 1
    for field in "${fields[@]:1}"; do
        key=${field%%=*} value=${field#*=}
        line_refused_because="a field that is not a known key=value"
        [[ $field == *=* && $key =~ $LINK_KEY_PATTERN ]] || return 1
        line_refused_because="the value of $key"
        if [[ $key == job ]]; then
            job_count=$((job_count + 1))
            (( job_count <= LINK_MAX_JOBS )) || return 1
            job_as_json "$value" || return 1
            jobs_json+="${jobs_json:+,}$REPLY"
            continue
        fi
        line_refused_because="the key $key, unknown or twice"
        [[ -n ${LINK_VALUE_PATTERNS[$key]+known} && -z ${seen_values[$key]+seen} ]] || return 1
        line_refused_because="the value of $key"
        [[ $value =~ ${LINK_VALUE_PATTERNS[$key]} ]] || return 1
        seen_values[$key]=$value
    done
    line_refused_because=''
    for key in "${!LINK_VALUE_PATTERNS[@]}"; do
        machine_values[$key]=${seen_values[$key]-}
    done
    machine_jobs_json="[$jobs_json]"
    machine_state_at=$EPOCHSECONDS
}

# machine_json MACHINE IS_REACHABLE — sets REPLY to the machine's file, with its newline: the last
# values kept, and whether the machine answers now.
machine_json() {
    local key accepting_json=null reachable_json=false file_json
    [[ $2 == yes ]] && reachable_json=true
    case ${machine_values[accepting]-} in
        yes) accepting_json=true ;;
        no) accepting_json=false ;;
    esac
    json_number "$machine_state_at"
    file_json="{\"format\":$MACHINE_FILE_FORMAT,\"machine\":\"$1\",\"checked_at\":$EPOCHSECONDS"
    file_json+=",\"reachable\":$reachable_json,\"state_at\":$REPLY,\"accepting\":$accepting_json"
    json_string "${machine_values[refuses_because]-}"
    file_json+=",\"refuses_because\":$REPLY"
    for key in "${MACHINE_NUMBER_KEYS[@]}"; do
        json_number "${machine_values[$key]-}"
        file_json+=",\"$key\":$REPLY"
    done
    REPLY="$file_json,\"jobs\":$machine_jobs_json}"$'\n'
}

# write_machine_file PATH MACHINE IS_REACHABLE — writes the machine's file whole: under another
# name in the same folder, then renamed into place. Fails when it could not.
write_machine_file() {
    local temporary_path="${1%/*}/.tmp-$$"
    machine_json "$2" "$3"
    printf '%s' "$REPLY" >"$temporary_path" && mv -f -- "$temporary_path" "$1" && return 0
    rm -f -- "$temporary_path"
    return 1
}
