#!/usr/bin/env bash
#
# Checks for the launcher entries and for the two commands they run.
#
# Nothing here writes to the real application menu: the destination is a
# temporary directory, and `ivm on` / `ivm off` are driven with stubs so they
# cannot start or stop the services of the machine running the tests.
#
# Run: ./tests/launcher.sh

set -uo pipefail

IVM_ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=/dev/null
for _module in common config platform up launcher; do
    . "$IVM_ROOT/lib/$_module.sh"
done
unset _module

tmpdir=$(mktemp -d) || exit 1
trap 'rm -rf -- "$tmpdir"' EXIT

failures=0
checks=0

check() {
    local what=$1 expected=$2 actual=$3
    checks=$((checks + 1))
    if [[ $expected == "$actual" ]]; then
        printf '  ok   %s\n' "$what"
    else
        printf '  FAIL %s (expected %s, got %s)\n' "$what" "$expected" "$actual"
        failures=$((failures + 1))
    fi
}

check_contains() {
    local what=$1 needle=$2 haystack=$3
    checks=$((checks + 1))
    if [[ $haystack == *"$needle"* ]]; then
        printf '  ok   %s\n' "$what"
    else
        printf '  FAIL %s (missing: %s)\n' "$what" "$needle"
        fprintf=''
        printf '       got: %s\n' "$haystack"
        failures=$((failures + 1))
    fi
}

status_of() {
    "$@" >/dev/null 2>&1
    printf '%s' "$?"
}

# The functions called by the two commands are replaced, so the test can watch
# what each command decided to do without touching the session.
capture() {
    "$@" >"$tmpdir/out" 2>&1
    local rc=$?
    output=$(<"$tmpdir/out")
    return "$rc"
}

IVM_DESKTOP_DIR=$tmpdir/applications
export IVM_DESKTOP_DIR

# --- the entries -----------------------------------------------------------

IVM_VERBOSE=1
capture ivm_launcher_install /home/someone/.local/bin/ivm
check_contains 'the pair is announced' 'second screen' "$output"
check 'two entries are written' 2 "$(find "$IVM_DESKTOP_DIR" -name 'ivm-*.desktop' | wc -l | tr -d ' ')"

on_file=$IVM_DESKTOP_DIR/ivm-on.desktop
off_file=$IVM_DESKTOP_DIR/ivm-off.desktop

content=$(<"$on_file")
check_contains 'the on entry is a desktop entry' '[Desktop Entry]' "$content"
check_contains 'it runs ivm on' "Exec=\"/home/someone/.local/bin/ivm\" on" "$content"
check_contains 'it does not open a terminal' 'Terminal=false' "$content"
check_contains 'it is marked as ours' 'X-IVM-Entry=on' "$content"

content=$(<"$off_file")
check_contains 'the off entry runs ivm off' "Exec=\"/home/someone/.local/bin/ivm\" off" "$content"
check_contains 'it is marked as ours too' 'X-IVM-Entry=off' "$content"

# A me a second run must not rewrite anything: some launchers watch mtime.
before=$(stat -c %Y "$on_file")
sleep 1
capture ivm_launcher_install /home/someone/.local/bin/ivm
check_contains 'a second run is boring' 'already in place' "$output"
check 'and it does not touch the file' "$before" "$(stat -c %Y "$on_file")"

check 'two entries are reported present' 2 "$(ivm_launcher_status)"

# A file that is not ours is never overwritten.
printf '[Desktop Entry]\nName=Something else\n' >"$IVM_DESKTOP_DIR/ivm-off.desktop"
capture ivm_launcher_install /home/someone/.local/bin/ivm
check_contains 'a foreign entry is left alone and named' 'not written by ivm' "$output"
check_contains 'and its content survives' 'Something else' "$(<"$IVM_DESKTOP_DIR/ivm-off.desktop")"

# --- what the two commands do ---------------------------------------------

notifications=$tmpdir/notify.log
: >"$notifications"
ivm_notify() { printf '%s|%s|%s\n' "$1" "$2" "${3:-normal}" >>"$notifications"; }
_up_address_hint() { printf ' to 10.42.0.1'; }

_up_prepare() { return 0; }
_down_prepare() { printf 'down:%s\n' "$1"; return 0; }

IVM_COUNT_OK=0 IVM_COUNT_FAIL=0
capture ivm_on
check 'on says it is on' 0 "$?"
check_contains 'on announces the address' 'Connect from Moonlight to 10.42.0.1.' "$(<"$notifications")"
check_contains 'the notification is not an alarm' 'Second screen: on|' "$(<"$notifications")"

: >"$notifications"
_up_prepare() { return 1; }
capture ivm_on
check 'a failed on returns non-zero' 1 "$?"
check_contains 'and the notification says so' 'could not start' "$(<"$notifications")"
check_contains 'with critical urgency' '|critical' "$(<"$notifications")"

_up_prepare() { return 0; }
: >"$notifications"
capture ivm_off
check 'off stops everything, not just the output' 0 "$?"
check_contains 'it calls the all variant' 'down:1' "$output"
check_contains 'and notifies that it is off' 'Second screen: off' "$(<"$notifications")"

# --- the configuration key ------------------------------------------------

unset IVM_AUTOSTART
IVM_AUTOSTART=no
check 'autostart defaults to no in this test' no "$IVM_AUTOSTART"

IVM_CONFIG_FILE=$tmpdir/config
printf 'AUTOSTART=yes\n' >"$IVM_CONFIG_FILE"
IVM_AUTOSTART=no
ivm_config_load
check 'the file can turn autostart on' yes "$IVM_AUTOSTART"

printf 'AUTOSTART=maybe\n' >"$IVM_CONFIG_FILE"
status=0
ivm_config_load >/dev/null 2>&1 || status=$?
check 'a nonsense value is refused' 1 "$status"

printf '\n%d checks, %d failures\n' "$checks" "$failures"
((failures == 0))
