#!/usr/bin/env bash
#
# install.sh
# ==========
#
# Put the command and its slice in place, from this checkout.
#
#   ~/.local/bin/checks                     -> bin/checks
#   ~/.config/systemd/user/checks.slice     -> systemd/checks.slice
#
# LINKS, NEVER COPIES. The checkout stays the one copy, so updating it updates
# what runs, and --check can say whether what runs is this checkout's. Keep the
# checkout where it is: moving it leaves two dangling links, which --check
# reports.
#
# NOTHING IS ENABLED OR STARTED. The slice starts with the first run's scope.
# The daemon-reload after linking is what makes the user manager read it.
#
# NOTHING OF YOURS IS REPLACED. A target that exists and is not a link into
# this checkout is left as it is, reported, and the run exits 1.
#
# THE SYSTEMD FLOOR IS 254. Each run's scope is made by
# `systemd-run --user --scope --expand-environment=no`, and an older systemd-run
# rejects that option: every run would then fall back to running in place,
# uncontained. So installing refuses below 254, and --check reports it.
#
# Usage:
#   ./install.sh            link the command and the slice; reload the user manager
#   ./install.sh --check    report what is in place; change nothing
#   ./install.sh --remove   remove the two links; reload the user manager
#
# It never touches the queue, the journal, the windows registry or a running
# scope.
#
# Exit: 0 done, or in --check everything in place
#       1 something is not in place, or could not be put there; in --check,
#         a systemd or bash below the floor too
#       2 could not install (no systemctl, a systemd or bash below the floor,
#         a checkout that is not whole)
#       64 usage
#
# Test overrides (scripts/test-install.sh): INSTALL_SYSTEMCTL names the
# systemctl to run, INSTALL_BASH the bash whose version is checked (bin/checks
# runs on the first bash on PATH), and INSTALL_CGROUP_ROOT the cgroup2 mount.
# HOME and XDG_CONFIG_HOME move the targets.

set -uo pipefail

readonly EXIT_OK=0
readonly EXIT_NOT_IN_PLACE=1
readonly EXIT_COULD_NOT_RUN=2
readonly EXIT_USAGE=64

readonly MIN_SYSTEMD_VERSION=254
readonly MIN_BASH_MAJOR=5
readonly MIN_BASH_MINOR=1
readonly COMMAND_NAME=checks
readonly SLICE_UNIT=checks.slice
# The controllers a run's limits need delegated to the user manager.
readonly -a REQUIRED_CONTROLLERS=(cpu memory)

CHECKOUT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)" || exit "$EXIT_COULD_NOT_RUN"
readonly CHECKOUT
readonly BIN_DIR="$HOME/.local/bin"
readonly CONFIG_HOME="${XDG_CONFIG_HOME:-$HOME/.config}"
readonly UNIT_DIR="$CONFIG_HOME/systemd/user"
readonly SYSTEMCTL="${INSTALL_SYSTEMCTL:-systemctl}"
readonly BASH_TO_CHECK="${INSTALL_BASH:-bash}"
readonly CGROUP_ROOT="${INSTALL_CGROUP_ROOT:-/sys/fs/cgroup}"
readonly USER_MANAGER_CGROUP="$CGROUP_ROOT/user.slice/user-$UID.slice/user@$UID.service"

# Each pair is a link's place, then the file in this checkout it points to.
readonly -a LINKS=(
    "$BIN_DIR/$COMMAND_NAME"    "$CHECKOUT/bin/$COMMAND_NAME"
    "$UNIT_DIR/$SLICE_UNIT"     "$CHECKOUT/systemd/$SLICE_UNIT"
)

problems=0
row_ok()   { printf '  \033[0;32m✓\033[0m %s\n' "$*"; }
row_bad()  { printf '  \033[1;31m✗\033[0m %s\n' "$*"; problems=$((problems + 1)); }
row_note() { printf '  · %s\n' "$*"; }
die_usage() { printf 'usage: install.sh [--check | --remove]\n' >&2; exit "$EXIT_USAGE"; }
die_cannot_run() { printf 'install.sh: %s\n' "$*" >&2; exit "$EXIT_COULD_NOT_RUN"; }

# user_systemctl ARGS... — runs the user manager's systemctl. Its status is the
# command's, and 127 when there is no systemctl at all.
user_systemctl() {
    command -v "$SYSTEMCTL" >/dev/null 2>&1 || return 127
    "$SYSTEMCTL" --user "$@"
}

# systemd_version — prints systemd's major version, from the first line of
# `systemctl --version` ("systemd 259 (259.9-…)"); returns 1 when there is no
# systemctl or the line does not say.
systemd_version() {
    local first_line version_word
    command -v "$SYSTEMCTL" >/dev/null 2>&1 || return 1
    first_line=$("$SYSTEMCTL" --version 2>/dev/null | head -n 1) || return 1
    read -r _ version_word _ <<<"$first_line"
    [[ $version_word =~ ^[0-9]+$ ]] || return 1
    printf '%s\n' "$version_word"
}

# bash_version — prints "MAJOR MINOR" of the bash bin/checks will run on;
# returns 1 when there is none.
bash_version() {
    command -v "$BASH_TO_CHECK" >/dev/null 2>&1 || return 1
    # The single quotes are the point: the version is the checked bash's own.
    # shellcheck disable=SC2016
    "$BASH_TO_CHECK" -c 'printf "%s %s\n" "${BASH_VERSINFO[0]}" "${BASH_VERSINFO[1]}"' 2>/dev/null
}

# bash_is_new_enough MAJOR MINOR — succeeds at or above the floor.
bash_is_new_enough() {
    (( $1 > MIN_BASH_MAJOR || ($1 == MIN_BASH_MAJOR && $2 >= MIN_BASH_MINOR) ))
}

# state_of_link PLACE TARGET — prints what stands at PLACE: "ours" (a link to
# TARGET), "absent", or "foreign" (anything else, which is never replaced or
# removed).
state_of_link() {
    local place="$1" target="$2"
    if [[ -L "$place" ]]; then
        [[ "$(readlink "$place")" == "$target" ]] && { echo ours; return; }
        echo foreign
    elif [[ -e "$place" ]]; then
        echo foreign
    else
        echo absent
    fi
}

# require_whole_checkout — refuses to go on from a checkout with a file
# missing: a link would dangle, or the command could not load a module.
require_whole_checkout() {
    local index
    for (( index = 1; index < ${#LINKS[@]}; index += 2 )); do
        [[ -r "${LINKS[index]}" ]] || die_cannot_run "this checkout is not whole: ${LINKS[index]} is missing"
    done
    [[ -d "$CHECKOUT/lib" ]] || die_cannot_run "this checkout is not whole: $CHECKOUT/lib is missing"
    [[ -x "$CHECKOUT/bin/$COMMAND_NAME" ]] ||
        die_cannot_run "$CHECKOUT/bin/$COMMAND_NAME is not executable: the link would fail with 126"
}

# require_platform — refuses a systemd or a bash below the floor.
require_platform() {
    local found_systemd found_bash
    found_systemd=$(systemd_version) || die_cannot_run "no systemctl answered --version"
    (( found_systemd >= MIN_SYSTEMD_VERSION )) ||
        die_cannot_run "systemd $found_systemd is older than $MIN_SYSTEMD_VERSION: every run would fall back to running uncontained"
    found_bash=$(bash_version) || die_cannot_run "no $BASH_TO_CHECK on PATH"
    # shellcheck disable=SC2086  # "MAJOR MINOR", two words on purpose
    bash_is_new_enough $found_bash ||
        die_cannot_run "bash ${found_bash/ /.} is older than $MIN_BASH_MAJOR.$MIN_BASH_MINOR, which checks needs"
}

link_everything() {
    local index place target
    for (( index = 0; index < ${#LINKS[@]}; index += 2 )); do
        place="${LINKS[index]}"; target="${LINKS[index + 1]}"
        case "$(state_of_link "$place" "$target")" in
            ours) row_ok "$place" ;;
            foreign) row_bad "$place exists and is not a link into this checkout; left as it is" ;;
            absent)
                if mkdir -p "$(dirname "$place")" && ln -s "$target" "$place"; then
                    row_ok "$place -> $target"
                else
                    row_bad "could not link $place"
                fi
                ;;
        esac
    done
}

# reload_units — tells the user manager the unit files changed. A machine with
# no user manager answering is said, and is not a failure here: --check
# reports the slice as not loaded.
reload_units() {
    if user_systemctl daemon-reload >/dev/null 2>&1; then
        row_ok "the user manager has read the units"
    else
        row_note "no systemd user manager answered; the slice takes effect when one starts"
    fi
}

# require_slice_seen — after a reload: when the user manager answers, it must
# have the slice loaded. It reads units from its own XDG_CONFIG_HOME, which a
# shell can set differently, and then the link is one it never sees.
require_slice_seen() {
    local load_state
    load_state=$(user_systemctl show "$SLICE_UNIT" --property=LoadState --value 2>/dev/null) || return 0
    if [[ $load_state == loaded ]]; then
        row_ok "the user manager has $SLICE_UNIT loaded"
    else
        row_bad "the user manager does not see $SLICE_UNIT ($load_state): it reads units from $UNIT_DIR only if its own XDG_CONFIG_HOME says so"
    fi
}

install_links() {
    require_platform
    require_whole_checkout
    link_everything
    reload_units
    require_slice_seen
    if (( problems == 0 )); then
        case ":$PATH:" in
            *":$BIN_DIR:"*) ;;
            *) row_note "$BIN_DIR is not on PATH: add it, or call $BIN_DIR/$COMMAND_NAME" ;;
        esac
    fi
}

remove_links() {
    local index place target
    for (( index = 0; index < ${#LINKS[@]}; index += 2 )); do
        place="${LINKS[index]}"; target="${LINKS[index + 1]}"
        case "$(state_of_link "$place" "$target")" in
            absent) row_ok "$place is not there" ;;
            foreign) row_bad "$place is not a link into this checkout; left as it is" ;;
            ours)
                if rm -f "$place"; then row_ok "removed $place"; else row_bad "could not remove $place"; fi
                ;;
        esac
    done
    reload_units
    row_note "the journal, the windows registry and the queue are left as they are"
}

# check_platform — rows for systemd, bash, cgroup v2 and delegation.
check_platform() {
    local found_systemd found_bash controllers_text controller missing_controllers=''
    if found_systemd=$(systemd_version); then
        if (( found_systemd >= MIN_SYSTEMD_VERSION )); then
            row_ok "systemd $found_systemd"
        else
            row_bad "systemd $found_systemd is older than $MIN_SYSTEMD_VERSION: every run would fall back to running uncontained"
        fi
    else
        row_bad "no systemctl answered --version"
    fi
    if found_bash=$(bash_version); then
        # shellcheck disable=SC2086  # "MAJOR MINOR", two words on purpose
        if bash_is_new_enough $found_bash; then
            row_ok "bash ${found_bash/ /.}"
        else
            row_bad "bash ${found_bash/ /.} is older than $MIN_BASH_MAJOR.$MIN_BASH_MINOR, which checks needs"
        fi
    else
        row_bad "no $BASH_TO_CHECK on PATH"
    fi
    if [[ ! -r $CGROUP_ROOT/cgroup.controllers ]]; then
        row_bad "no cgroup v2 at $CGROUP_ROOT: checks needs the unified hierarchy"
        return
    fi
    row_ok "cgroup v2 at $CGROUP_ROOT"
    # The braces carry the redirection to the substitution's own error.
    if ! { controllers_text=$(<"$USER_MANAGER_CGROUP/cgroup.controllers"); } 2>/dev/null; then
        row_bad "cannot read the user manager's controllers ($USER_MANAGER_CGROUP/cgroup.controllers)"
        return
    fi
    for controller in "${REQUIRED_CONTROLLERS[@]}"; do
        [[ " $controllers_text " == *" $controller "* ]] || missing_controllers+=" $controller"
    done
    if [[ -z $missing_controllers ]]; then
        row_ok "the user manager has ${REQUIRED_CONTROLLERS[*]} delegated"
    else
        row_bad "the user manager lacks:$missing_controllers (Delegate= on user@.service): the slice's limits would not apply"
    fi
}

# check_links — rows for each link.
check_links() {
    local index place target
    for (( index = 0; index < ${#LINKS[@]}; index += 2 )); do
        place="${LINKS[index]}"; target="${LINKS[index + 1]}"
        case "$(state_of_link "$place" "$target")" in
            ours)
                if [[ -r "$target" ]]; then row_ok "$place"; else row_bad "$place dangles: $target is gone"; fi
                ;;
            absent) row_bad "$place is missing: run ./install.sh" ;;
            foreign) row_bad "$place is not a link into this checkout" ;;
        esac
    done
}

# check_running — rows for the command starting and the slice being loaded.
check_running() {
    local load_state
    if "$CHECKOUT/bin/$COMMAND_NAME" --help >/dev/null 2>&1; then
        row_ok "$COMMAND_NAME starts (--help)"
    else
        row_bad "$COMMAND_NAME does not start: run '$CHECKOUT/bin/$COMMAND_NAME --help' to see why"
    fi
    if load_state=$(user_systemctl show "$SLICE_UNIT" --property=LoadState --value 2>/dev/null) &&
       [[ $load_state == loaded ]]; then
        row_ok "the user manager has $SLICE_UNIT loaded"
    else
        row_bad "the user manager does not have $SLICE_UNIT loaded (${load_state:-no answer}): run ./install.sh"
    fi
}

check_everything() {
    check_platform
    check_links
    check_running
}

(( $# <= 1 )) || die_usage
case "${1:-}" in
    "")        install_links ;;
    --check)   check_everything ;;
    --remove)  remove_links ;;
    -h|--help) sed -n '2,/^$/{s/^# \{0,1\}//;p;}' "${BASH_SOURCE[0]}"; exit "$EXIT_OK" ;;
    *)         die_usage ;;
esac

(( problems == 0 )) || exit "$EXIT_NOT_IN_PLACE"
exit "$EXIT_OK"
