#!/usr/bin/env bash
#
# Checks for the configuration: the keys, their defaults, the per-key validation
# and the command that changes them without an editor.
#
# Every path lives in a temporary directory, and systemctl is stubbed, so nothing
# here touches the configuration or the services of the machine running it.
#
# Run: ./tests/config.sh

set -uo pipefail

IVM_ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=/dev/null
for _module in common config platform up sunshine settings; do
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
        printf '       got: %s\n' "$haystack"
        failures=$((failures + 1))
    fi
}

status_of() {
    "$@" >/dev/null 2>&1
    printf '%s' "$?"
}

capture() {
    "$@" >"$tmpdir/out" 2>&1
    local rc=$?
    output=$(<"$tmpdir/out")
    return "$rc"
}

# --- the table -------------------------------------------------------------

check 'every key has a default' "${#_ivm_config_defaults[@]}" "$(wc -w <<<"$_ivm_config_keys")"

# A fresh shell, because the defaults are applied when the library is sourced.
check 'an absent file leaves the defaults' 'right MOONLIGHT' \
    "$(IVM_CONFIG=$tmpdir/absent bash -c '. "$1/lib/common.sh"; . "$1/lib/config.sh"; ivm_config_load; printf "%s %s" "$IVM_SIDE" "$IVM_OUTPUT_NAME"' _ "$IVM_ROOT")"
check 'the defaults are what the code says' MOONLIGHT "${_ivm_config_defaults[OUTPUT_NAME]}"
check 'and autostart is off' no "${_ivm_config_defaults[AUTOSTART]}"

# --- per-key validation ----------------------------------------------------

# The value lives in the variable the key names, which is how both the loader
# and `ivm config set` check it.
check_value() {
    local key=$1 value=$2
    _ivm_config_assign "$key" "$value"
    status_of _ivm_config_check "$key"
}

check 'a side the layout understands' 0 "$(check_value SIDE left)"
check 'a side it does not' 1 "$(check_value SIDE diagonal)"
check 'a width in pixels' 0 "$(check_value WIDTH 2360)"
check 'a width below the minimum' 1 "$(check_value WIDTH 300)"
check 'a width that is not a number' 1 "$(check_value WIDTH wide)"
check 'a height in pixels' 0 "$(check_value HEIGHT 1640)"
check 'a height below the minimum' 1 "$(check_value HEIGHT 200)"
check 'a refresh rate' 0 "$(check_value FPS 120)"
check 'a refresh rate out of range' 1 "$(check_value FPS 500)"
check 'a scale that divides' 0 "$(check_value SCALE 1.6)"
check 'a scale out of range' 1 "$(check_value SCALE 9)"
check 'a scale that is not a number' 1 "$(check_value SCALE big)"
check 'follow the client, yes or no' 0 "$(check_value FOLLOW_CLIENT no)"
check 'follow the client, anything else' 1 "$(check_value FOLLOW_CLIENT maybe)"
check 'a grace period' 0 "$(check_value GRACE 5)"
check 'a grace period that is too long' 1 "$(check_value GRACE 9999)"
check 'notifications on or off' 0 "$(check_value NOTIFY no)"
check 'notifications, anything else' 1 "$(check_value NOTIFY quizas)"
check 'autostart on or off' 0 "$(check_value AUTOSTART yes)"
check 'autostart, anything else' 1 "$(check_value AUTOSTART quizas)"
check 'a simple output name' 0 "$(check_value OUTPUT_NAME MOONLIGHT-2)"
check 'an output name with spaces' 1 "$(check_value OUTPUT_NAME 'my screen')"
_ivm_config_apply_defaults

# --- the writer ------------------------------------------------------------

config=$tmpdir/config
cat >"$config" <<'CFG'
# a comment that must survive
OUTPUT_NAME=MOONLIGHT
SIDE=right
GRACE=20
CFG
IVM_CONFIG_FILE=$config

status=0
ivm_config_set SIDE left || status=$?
check 'a value is written' 0 "$status"
check 'on the line of that key' 'SIDE=left' "$(awk -F= '$1 == "SIDE" { print }' "$config")"
check 'the comments survive' 1 "$(grep -c '^# a comment' "$config")"
check 'the order survives' 'OUTPUT_NAME' "$(awk 'NR == 2 { split($0, a, "="); print a[1] }' "$config")"

status=0
ivm_config_set SIDE left || status=$?
check 'writing the same value changes nothing' 1 "$status"

status=0
ivm_config_set WIDTH 2360 || status=$?
check 'a key that was not there is appended' 0 "$status"
check 'at the end' 'WIDTH=2360' "$(tail -1 "$config")"

status=0
ivm_config_unset SIDE || status=$?
check 'a key can be removed' 0 "$status"
check 'and is gone from the file' 0 "$(grep -c '^SIDE=' "$config")"

status=0
ivm_config_unset SIDE || status=$?
check 'removing it again says it was not there' 1 "$status"

status=0
ivm_config_set FOO bar || status=$?
check 'an unknown key is refused' 2 "$status"

# --- the command -----------------------------------------------------------

IVM_CONFIG_FILE=$config
: >"$tmpdir/systemctl.log"
mkdir -p "$tmpdir/bin"
cat >"$tmpdir/bin/systemctl" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$SYSTEMCTL_LOG"
case $* in
    *is-enabled*|*is-active*) exit 1 ;;
esac
exit 0
STUB
chmod +x "$tmpdir/bin/systemctl"
export SYSTEMCTL_LOG=$tmpdir/systemctl.log
PATH=$tmpdir/bin:$PATH
sunshine_unit() { return 1; }

capture ivm_config list
check 'the list succeeds' 0 "$?"
check_contains 'it shows a key' 'OUTPUT_NAME' "$output"
check_contains 'and its default' 'default MOONLIGHT' "$output"

check 'get prints one value' MOONLIGHT "$(IVM_CONFIG_FILE=$config ivm_config get OUTPUT_NAME)"
IVM_CONFIG_FILE=$config ivm_config set SIDE left >/dev/null 2>&1 || true
check 'get takes a key in any case' left "$(IVM_CONFIG_FILE=$config ivm_config get side 2>/dev/null || true)"

status=0
ivm_config get NOPE >/dev/null 2>&1 || status=$?
check 'an unknown key is a usage error' 2 "$status"

capture ivm_config set FPS 120
check 'set succeeds' 0 "$?"
check 'and it is in the file' 1 "$(grep -c '^FPS=120$' "$config")"

capture ivm_config set FPS 1000
check 'an invalid value is a usage error' 2 "$?"
check 'and nothing is written' 1 "$(grep -c '^FPS=120$' "$config")"

capture ivm_config set FPS 144 --dry-run
check_contains 'the dry run shows the change' 'plan write FPS=144' "$output"
check 'and writes nothing' 1 "$(grep -c '^FPS=120$' "$config")"

capture ivm_config unset FPS
check 'unset succeeds' 0 "$?"
check 'and the default applies again' 20 "$(IVM_CONFIG_FILE=$config ivm_config get GRACE)"

capture ivm_config set AUTOSTART yes
check_contains 'autostart is written' 'AUTOSTART=yes' "$(<"$config")"
check_contains 'and the unit follows it' '--user enable ivm-watch' "$(<"$SYSTEMCTL_LOG")"

# A broken line somewhere else must not stop another key from being fixed.
printf 'SIDE=diagonal\n' >>"$config"
status=0
ivm_config list >/dev/null 2>&1 || status=$?
check 'a broken file makes the list fail' 1 "$status"
capture ivm_config set SIDE right
check 'but a key can still be fixed' 0 "$?"
check 'and the file is valid again' 0 "$(status_of ivm_config_validate)"

printf '\n%d checks, %d failures\n' "$checks" "$failures"
((failures == 0))
