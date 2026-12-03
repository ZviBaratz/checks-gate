#!/usr/bin/env bash
#
# scripts/test-install.sh
# =======================
#
# State table for install.sh.
#
# HERMETIC. HOME is a throwaway directory for every row, so no link is ever made
# in a real ~/.local/bin; systemctl is a stand-in that only writes down what it
# was asked, so no row reaches a real user manager; the cgroup2 mount is a
# directory of plain files. The stand-in answers `--version` with
# STUB_SYSTEMD_VERSION and `show … LoadState` with STUB_LOAD_STATE.
#
# Requires: bash >= 5.1 (the linked command's --help runs in a row). No root,
# no network, no systemd.
#
# Usage: scripts/test-install.sh
# Exit:  0 every row passed, 1 a row failed, 2 could not run.

set -uo pipefail

REPOSITORY_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
INSTALL="$REPOSITORY_DIR/install.sh"

PASS=0; FAIL=0
ok()    { printf '  \033[0;32m✓\033[0m %s\n' "$*"; PASS=$((PASS+1)); }
bad()   { printf '  \033[1;31m✗\033[0m %s\n' "$*"; FAIL=$((FAIL+1)); }
check() { if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1 — expected '$3', got '$2'"; fi; }
fatal() { printf '\033[1;31mFATAL\033[0m: %s\n' "$*" >&2; exit 2; }

[[ -r "$INSTALL" ]] || fatal "not readable: $INSTALL"
(( EUID != 0 )) || fatal "run as a user: as root, an unreadable file reads"

T="$(mktemp -d)" || fatal "cannot create a temp dir"
trap 'rm -rf "$T"' EXIT
unset XDG_CONFIG_HOME

SYSTEMCTL_LOG="$T/systemctl.log"
CGROUP_ROOT="$T/cgroup"
USER_MANAGER_CGROUP="$CGROUP_ROOT/user.slice/user-$UID.slice/user@$UID.service"

# --- the stand-ins -------------------------------------------------------------
# systemctl: logs every call. `--version` prints the version line, and
# `--user show …` the load state. STUB_FAILS names the --user verbs that fail,
# space-separated.
mkdir -p "$T/stub"
cat > "$T/stub/systemctl" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$SYSTEMCTL_LOG"
if [[ ${1-} == --version ]]; then
    printf '%s\n' "${STUB_VERSION_LINE:-systemd ${STUB_SYSTEMD_VERSION:-259} (stub)}"
    exit 0
fi
verb="${2:-}"
[[ " ${STUB_FAILS:-} " == *" $verb "* ]] && exit 1
case "$verb" in
    show) printf '%s\n' "${STUB_LOAD_STATE:-loaded}" ;;
esac
exit 0
STUB
# bash: answers the version probe with STUB_BASH_VERSION ("MAJOR MINOR").
cat > "$T/stub/old-bash" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "${STUB_BASH_VERSION:-5 0}"
STUB
chmod +x "$T/stub/systemctl" "$T/stub/old-bash"
export SYSTEMCTL_LOG INSTALL_SYSTEMCTL="$T/stub/systemctl" INSTALL_CGROUP_ROOT="$CGROUP_ROOT"

# --- helpers ---------------------------------------------------------------------
# fresh_home — a new HOME, an empty log, and a cgroup2 mount whose user manager
# has cpu, memory and pids delegated.
fresh_home() {
    rm -rf "${T:?}/home" "$CGROUP_ROOT"
    mkdir -p "$T/home" "$USER_MANAGER_CGROUP" || fatal "cannot make the fixture"
    export HOME="$T/home"
    : > "$SYSTEMCTL_LOG"
    printf 'cpuset cpu io memory pids\n' > "$CGROUP_ROOT/cgroup.controllers"
    printf 'cpu memory pids\n' > "$USER_MANAGER_CGROUP/cgroup.controllers"
}
BIN="$T/home/.local/bin"
UNITS="$T/home/.config/systemd/user"
# links_into CHECKOUT — how many of the two links are in place, each leading to
# its own file in CHECKOUT.
links_into() {
    local checkout="$1" in_place=0
    [[ -L "$BIN/checks" && "$(readlink "$BIN/checks")" == "$checkout/bin/checks" ]] &&
        in_place=$((in_place + 1))
    [[ -L "$UNITS/checks.slice" && "$(readlink "$UNITS/checks.slice")" == "$checkout/systemd/checks.slice" ]] &&
        in_place=$((in_place + 1))
    echo "$in_place"
}
asked_systemctl() { grep -c -x -F -- "--user $1" "$SYSTEMCTL_LOG"; }
count_bad_rows() { grep -c '✗' <<< "$1"; }
says() { grep -c -F -- "$1" <<< "$OUT"; }
# partial_checkout PATH... — a copy of this checkout without each PATH (relative),
# at $T/partial; prints its directory.
partial_checkout() {
    local partial_dir="$T/partial" removed_path
    rm -rf "$partial_dir"
    mkdir -p "$partial_dir" || fatal "cannot make $partial_dir"
    cp -R "$REPOSITORY_DIR/bin" "$REPOSITORY_DIR/lib" "$REPOSITORY_DIR/systemd" "$INSTALL" "$partial_dir/" ||
        fatal "cannot copy the checkout"
    for removed_path in "$@"; do
        rm -rf "${partial_dir:?}/$removed_path"
    done
    printf '%s' "$partial_dir"
}

echo
echo "=== install: two links, nothing enabled ==="
fresh_home
OUT="$(bash "$INSTALL" 2>&1)"; RC=$?
check "a first install exits 0" "$RC" "0"
check "...with both links in place, each into this checkout" "$(links_into "$REPOSITORY_DIR")" "2"
check "...and the linked command starts" \
      "$("$BIN/checks" --help >/dev/null 2>&1; echo $?)" "0"
check "...and the user manager was told to read the units" "$(asked_systemctl 'daemon-reload')" "1"
check "...and nothing was enabled or started" "$(grep -c -E 'enable|start' "$SYSTEMCTL_LOG")" "0"

OUT="$(bash "$INSTALL" 2>&1)"; RC=$?
check "a second install changes nothing and exits 0" \
      "$RC:$(links_into "$REPOSITORY_DIR"):$(count_bad_rows "$OUT")" "0:2:0"

fresh_home
OUT="$(XDG_CONFIG_HOME="$T/home/elsewhere/config" bash "$INSTALL" 2>&1)"; RC=$?
check "XDG_CONFIG_HOME moves the slice; the command stays in ~/.local/bin" \
      "$RC:$([[ -L "$BIN/checks" && -L "$T/home/elsewhere/config/systemd/user/checks.slice" ]] && echo placed)" \
      "0:placed"

fresh_home
OUT="$(STUB_FAILS="daemon-reload show" bash "$INSTALL" 2>&1)"; RC=$?
check "with no user manager answering, the links are made all the same, and it is said" \
      "$RC:$(links_into "$REPOSITORY_DIR"):$(says 'no systemd user manager answered')" "0:2:1"

fresh_home
OUT="$(STUB_LOAD_STATE=not-found bash "$INSTALL" 2>&1)"; RC=$?
check "a manager that answers but does not load the slice fails the install, saying so" \
      "$RC:$(says 'the user manager does not see checks.slice (not-found)')" "1:1"

echo
echo "=== the floor: systemd 254, bash 5.1 ==="
fresh_home
OUT="$(STUB_SYSTEMD_VERSION=253 bash "$INSTALL" 2>&1)"; RC=$?
check "systemd 253 is refused, exit 2, linking nothing" \
      "$RC:$(links_into "$REPOSITORY_DIR"):$(says 'systemd 253 is older than 254')" "2:0:1"

fresh_home
OUT="$(STUB_SYSTEMD_VERSION=254 bash "$INSTALL" 2>&1)"; RC=$?
check "systemd 254 is accepted" "$RC:$(links_into "$REPOSITORY_DIR")" "0:2"

fresh_home
OUT="$(INSTALL_SYSTEMCTL="$T/no-such-systemctl" bash "$INSTALL" 2>&1)"; RC=$?
check "no systemctl at all is refused, exit 2, linking nothing" \
      "$RC:$(links_into "$REPOSITORY_DIR"):$(says 'no systemctl answered --version')" "2:0:1"

fresh_home
OUT="$(STUB_VERSION_LINE='not a version line' bash "$INSTALL" 2>&1)"; RC=$?
check "a version line that does not say is refused, never read as new enough" \
      "$RC:$(links_into "$REPOSITORY_DIR")" "2:0"

fresh_home
OUT="$(INSTALL_BASH="$T/stub/old-bash" STUB_BASH_VERSION='5 0' bash "$INSTALL" 2>&1)"; RC=$?
check "bash 5.0 is refused, exit 2, linking nothing" \
      "$RC:$(links_into "$REPOSITORY_DIR"):$(says 'bash 5.0 is older than 5.1')" "2:0:1"

fresh_home
OUT="$(INSTALL_BASH="$T/stub/old-bash" STUB_BASH_VERSION='5 1' bash "$INSTALL" 2>&1)"; RC=$?
check "bash 5.1 is accepted" "$RC:$(links_into "$REPOSITORY_DIR")" "0:2"

fresh_home
OUT="$(INSTALL_BASH="$T/stub/old-bash" STUB_BASH_VERSION='4 4' bash "$INSTALL" 2>&1)"; RC=$?
check "bash 4.4 is refused: a minor above 1 does not make an old major new enough" \
      "$RC:$(links_into "$REPOSITORY_DIR")" "2:0"

fresh_home
OUT="$(INSTALL_BASH="$T/stub/old-bash" STUB_BASH_VERSION='6 0' bash "$INSTALL" 2>&1)"; RC=$?
check "bash 6.0 is accepted: a minor below 1 does not make a newer major too old" \
      "$RC:$(links_into "$REPOSITORY_DIR")" "0:2"

echo
echo "=== nothing of yours is replaced ==="
fresh_home
mkdir -p "$BIN"
printf 'my own script\n' > "$BIN/checks"
OUT="$(bash "$INSTALL" 2>&1)"; RC=$?
check "a file already at the command's place is left as it is" "$(cat "$BIN/checks")" "my own script"
check "...the run exits 1 and says which" \
      "$RC:$(says "$BIN/checks exists and is not a link into this checkout")" "1:1"
check "...and the slice is still linked" "$(links_into "$REPOSITORY_DIR")" "1"

fresh_home
mkdir -p "$UNITS"
ln -s /elsewhere/checks.slice "$UNITS/checks.slice"
OUT="$(bash "$INSTALL" 2>&1)"; RC=$?
check "a link into another checkout is left as it is, exit 1" \
      "$RC:$(readlink "$UNITS/checks.slice")" "1:/elsewhere/checks.slice"

fresh_home
PARTIAL="$(partial_checkout lib)"
OUT="$(bash "$PARTIAL/install.sh" 2>&1)"; RC=$?
check "a checkout without lib/ is refused, exit 2, linking nothing" \
      "$RC:$(links_into "$PARTIAL"):$(says 'this checkout is not whole')" "2:0:1"

fresh_home
PARTIAL="$(partial_checkout bin/checks)"
OUT="$(bash "$PARTIAL/install.sh" 2>&1)"; RC=$?
check "a checkout without bin/checks is refused, exit 2, linking nothing" \
      "$RC:$(links_into "$PARTIAL"):$(says "$PARTIAL/bin/checks is missing")" "2:0:1"

fresh_home
PARTIAL="$(partial_checkout systemd/checks.slice)"
OUT="$(bash "$PARTIAL/install.sh" 2>&1)"; RC=$?
check "a checkout without its slice is refused, exit 2, linking nothing" \
      "$RC:$(links_into "$PARTIAL"):$(says "$PARTIAL/systemd/checks.slice is missing")" "2:0:1"

fresh_home
PARTIAL="$(partial_checkout)"
chmod -x "$PARTIAL/bin/checks"
OUT="$(bash "$PARTIAL/install.sh" 2>&1)"; RC=$?
check "a bin/checks that is not executable is refused, exit 2, linking nothing" \
      "$RC:$(links_into "$PARTIAL"):$(says "bin/checks is not executable")" "2:0:1"

echo
echo "=== --remove ==="
fresh_home
bash "$INSTALL" >/dev/null 2>&1
: > "$SYSTEMCTL_LOG"
OUT="$(bash "$INSTALL" --remove 2>&1)"; RC=$?
check "--remove takes both links away and exits 0" "$RC:$(links_into "$REPOSITORY_DIR")" "0:0"
check "...and tells the user manager" "$(asked_systemctl 'daemon-reload')" "1"

OUT="$(bash "$INSTALL" --remove 2>&1)"; RC=$?
check "--remove with nothing there exits 0" "$RC:$(count_bad_rows "$OUT")" "0:0"

fresh_home
mkdir -p "$BIN"
printf 'my own script\n' > "$BIN/checks"
OUT="$(bash "$INSTALL" --remove 2>&1)"; RC=$?
check "--remove leaves a file that is not its link, exit 1" "$RC:$(cat "$BIN/checks")" "1:my own script"

fresh_home
mkdir -p "$UNITS"
ln -s /elsewhere/checks.slice "$UNITS/checks.slice"
OUT="$(bash "$INSTALL" --remove 2>&1)"; RC=$?
check "--remove leaves a link into another checkout, exit 1" \
      "$RC:$(readlink "$UNITS/checks.slice")" "1:/elsewhere/checks.slice"

echo
echo "=== --check: reports, changes nothing ==="
fresh_home
bash "$INSTALL" >/dev/null 2>&1
: > "$SYSTEMCTL_LOG"
OUT="$(bash "$INSTALL" --check 2>&1)"; RC=$?
check "--check after an install exits 0, every row a tick" "$RC:$(count_bad_rows "$OUT")" "0:0"
check "...and asked the manager nothing that changes it" \
      "$(grep -c -E 'daemon-reload|enable|start|stop' "$SYSTEMCTL_LOG")" "0"

fresh_home
OUT="$(bash "$INSTALL" --check 2>&1)"; RC=$?
check "--check with nothing installed exits 1, naming each missing link" \
      "$RC:$(says "$BIN/checks is missing"):$(says "$UNITS/checks.slice is missing")" "1:1:1"
check "...and makes no link" "$(links_into "$REPOSITORY_DIR")" "0"

fresh_home
PARTIAL="$(partial_checkout)"
bash "$PARTIAL/install.sh" >/dev/null 2>&1
rm -f "$PARTIAL/systemd/checks.slice"
OUT="$(bash "$PARTIAL/install.sh" --check 2>&1)"; RC=$?
check "--check names a link whose target is gone" "$RC:$(says "$UNITS/checks.slice dangles")" "1:1"

fresh_home
PARTIAL="$(partial_checkout lib/status.sh)"
OUT="$(bash "$PARTIAL/install.sh" --check 2>&1)"; RC=$?
check "--check names a command that does not start" "$RC:$(says 'checks does not start')" "1:1"

fresh_home
bash "$INSTALL" >/dev/null 2>&1
OUT="$(STUB_SYSTEMD_VERSION=253 bash "$INSTALL" --check 2>&1)"; RC=$?
check "--check reports systemd 253 as a problem, exit 1" "$RC:$(says 'systemd 253 is older than 254')" "1:1"

OUT="$(INSTALL_BASH="$T/stub/old-bash" STUB_BASH_VERSION='5 0' bash "$INSTALL" --check 2>&1)"; RC=$?
check "--check reports bash 5.0 as a problem, exit 1" "$RC:$(says 'bash 5.0 is older than 5.1')" "1:1"

OUT="$(STUB_LOAD_STATE=not-found bash "$INSTALL" --check 2>&1)"; RC=$?
check "--check reports a slice the manager has not loaded" \
      "$RC:$(says 'does not have checks.slice loaded (not-found)')" "1:1"

OUT="$(STUB_FAILS=show bash "$INSTALL" --check 2>&1)"; RC=$?
check "--check reports a manager that does not answer as not loaded" \
      "$RC:$(says 'does not have checks.slice loaded (no answer)')" "1:1"

printf 'cpu pids\n' > "$USER_MANAGER_CGROUP/cgroup.controllers"
OUT="$(bash "$INSTALL" --check 2>&1)"; RC=$?
check "--check names a controller the user manager lacks" "$RC:$(says 'the user manager lacks: memory')" "1:1"

rm -f "$USER_MANAGER_CGROUP/cgroup.controllers"
OUT="$(bash "$INSTALL" --check 2>&1)"; RC=$?
check "--check reports controllers it cannot read, never a pass" \
      "$RC:$(says "cannot read the user manager's controllers")" "1:1"

rm -f "$CGROUP_ROOT/cgroup.controllers"
OUT="$(bash "$INSTALL" --check 2>&1)"; RC=$?
check "--check reports no cgroup v2" "$RC:$(says 'no cgroup v2 at')" "1:1"

echo
echo "=== usage ==="
OUT="$(bash "$INSTALL" --arm 2>&1)"; RC=$?
check "an unknown option is a usage error, 64" "$RC" "64"
OUT="$(bash "$INSTALL" --check --remove 2>&1)"; RC=$?
check "two options are a usage error, 64" "$RC" "64"
OUT="$(bash "$INSTALL" --help 2>&1)"; RC=$?
check "--help exits 0 and prints the usage" "$RC:$(says './install.sh --check')" "0:1"

# --- the row total -------------------------------------------------------------
# The total catches a row that VANISHED (an early exit, a deleted block): every
# row that still ran would pass in silence.
EXPECTED_ROWS=46
echo
if (( PASS + FAIL != EXPECTED_ROWS )); then
    printf '\033[1;31m✗\033[0m row total: expected %d, ran %d — a check did not run\n' \
        "$EXPECTED_ROWS" "$((PASS + FAIL))"
    FAIL=$((FAIL + 1))
fi
printf '%d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 )) || exit 1
exit 0
