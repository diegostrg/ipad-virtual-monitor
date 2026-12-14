# shellcheck shell=bash
#
# User configuration.
#
# The file is parsed key by key against a whitelist instead of being sourced: a
# config file is not code, and sourcing it would turn a typo into arbitrary
# execution. Every key can also be changed without opening an editor; `ivm
# config` in lib/settings.sh is built on the readers and writers here.

IVM_CONFIG_FILE=${IVM_CONFIG:-${XDG_CONFIG_HOME:-$HOME/.config}/ivm/config}

# One table: the keys, their default, and the variable that holds each one. The
# defaults are assigned from here, so there is a single place to change them and
# `ivm config` can show them without a second list.
_ivm_config_keys='OUTPUT_NAME SIDE WIDTH HEIGHT FPS SCALE FOLLOW_CLIENT GRACE NOTIFY AUTOSTART'

declare -A _ivm_config_defaults=(
    [OUTPUT_NAME]=MOONLIGHT
    [SIDE]=right
    # The size Moonlight asks for with "PC/Game resolution". The client can ask
    # for another one; this is the fallback when it does not.
    [WIDTH]=1920
    [HEIGHT]=1334
    [FPS]=60
    # The scale is what makes the iPad readable: a 2360 px frame at 1.6 gives the
    # same apparent density as the laptop panel. It is not free to choose, though;
    # see display_scale_is_exact.
    [SCALE]=1.0
    [FOLLOW_CLIENT]=yes
    [GRACE]=20
    [NOTIFY]=yes
    # Off by default: the second screen is a deliberate action, and a machine that
    # is not being used as a tablet display should stay quiet.
    [AUTOSTART]=no
)

# The shell variable that holds a key: OUTPUT_NAME -> IVM_OUTPUT_NAME.
_ivm_config_var() {
    printf 'IVM_%s' "$1"
}

# Is this one of the keys the file may contain?
ivm_config_known() {
    case " $_ivm_config_keys " in
        *" $1 "*) return 0 ;;
    esac
    return 1
}

_ivm_config_assign() {
    local var
    var=$(_ivm_config_var "$1")
    printf -v "$var" '%s' "$2"
}

# A value from the environment wins over the table, and the table wins over an
# empty variable. That is also how the tests override a key.
_ivm_config_apply_defaults() {
    local key var
    for key in $_ivm_config_keys; do
        var=$(_ivm_config_var "$key")
        if [[ -z ${!var:-} ]]; then
            _ivm_config_assign "$key" "${_ivm_config_defaults[$key]}"
        fi
    done
}
_ivm_config_apply_defaults

# Load the config file, if it exists. Unknown keys are ignored, malformed values
# are refused with a message naming the key.
ivm_config_load() {
    [[ -r $IVM_CONFIG_FILE ]] || return 0

    local line key value
    while IFS= read -r line || [[ -n $line ]]; do
        line=${line%%#*}
        line=${line#"${line%%[![:space:]]*}"}
        line=${line%"${line##*[![:space:]]}"}
        [[ -z $line ]] && continue
        [[ $line == *=* ]] || continue
        key=${line%%=*}
        value=${line#*=}
        key=${key%"${key##*[![:space:]]}"}
        value=${value#"${value%%[![:space:]]*}"}

        ivm_config_known "$key" || continue
        _ivm_config_assign "$key" "$value"
    done <"$IVM_CONFIG_FILE"

    ivm_config_validate
}

# Check one key's current value. The message names the key, because a file with
# ten of them gives no hint about which line is wrong.
#
# One function per key keeps the rules in one place: `ivm config set` checks the
# key it is about to write, and `ivm_config_load` checks all of them.
_ivm_config_check() {
    local key=$1 var value
    var=$(_ivm_config_var "$key")
    value=${!var}

    case $key in
        OUTPUT_NAME)
            if [[ ! $value =~ ^[A-Za-z0-9._-]+$ ]]; then
                ivm_error "config: OUTPUT_NAME must be a simple name, got '$value'"
                return 1
            fi
            ;;
        SIDE)
            case $value in
                right|left|above|below) ;;
                *)
                    ivm_error "config: SIDE must be right, left, above or below, got '$value'"
                    return 1
                    ;;
            esac
            ;;
        WIDTH)
            if [[ ! $value =~ ^[0-9]+$ ]] || ((value < 320)); then
                ivm_error "config: WIDTH must be a pixel count above 320, got '$value'"
                return 1
            fi
            ;;
        HEIGHT)
            if [[ ! $value =~ ^[0-9]+$ ]] || ((value < 240)); then
                ivm_error "config: HEIGHT must be a pixel count above 240, got '$value'"
                return 1
            fi
            ;;
        FPS)
            if [[ ! $value =~ ^[0-9]+$ ]] || ((value < 24 || value > 240)); then
                ivm_error "config: FPS must be between 24 and 240, got '$value'"
                return 1
            fi
            ;;
        SCALE)
            # Only the shape is checked here. Whether this scale divides the size
            # into whole logical pixels depends on the mode, which may still come
            # from the client, so that test belongs where the mode is known.
            if ! awk -v s="$value" \
                'BEGIN { exit !(s ~ /^[0-9]+(\.[0-9]+)?$/ && s + 0 >= 0.5 && s + 0 <= 4) }'; then
                ivm_error "config: SCALE must be a number between 0.5 and 4, got '$value'"
                return 1
            fi
            ;;
        FOLLOW_CLIENT)
            case $value in
                yes|no) ;;
                *)
                    ivm_error "config: FOLLOW_CLIENT must be yes or no, got '$value'"
                    return 1
                    ;;
            esac
            ;;
        GRACE)
            if [[ ! $value =~ ^[0-9]+$ ]] || ((value > 600)); then
                ivm_error "config: GRACE must be a number of seconds up to 600, got '$value'"
                return 1
            fi
            ;;
        NOTIFY)
            case $value in
                yes|no) ;;
                *)
                    ivm_error "config: NOTIFY must be yes or no, got '$value'"
                    return 1
                    ;;
            esac
            ;;
        AUTOSTART)
            case $value in
                yes|no) ;;
                *)
                    ivm_error "config: AUTOSTART must be yes or no, got '$value'"
                    return 1
                    ;;
            esac
            ;;
        *) return 1 ;;
    esac
    return 0
}

# Reject values that would produce a broken command later. Failing here is much
# cheaper than failing on the compositor.
ivm_config_validate() {
    local status=$IVM_EXIT_OK key
    for key in $_ivm_config_keys; do
        _ivm_config_check "$key" || status=$IVM_EXIT_PROBLEMS
    done
    return "$status"
}

# Replace the whole file, keeping its permissions. Returns 0 or 2.
_ivm_config_write() {
    local file=$1 content=$2 tmp=$1.ivm-$$
    if ! printf '%s' "$content" >"$tmp" 2>/dev/null; then
        rm -f -- "$tmp"
        return 2
    fi
    chmod --reference="$file" "$tmp" 2>/dev/null || chmod 600 "$tmp" 2>/dev/null || true
    if ! mv -- "$tmp" "$file" 2>/dev/null; then
        rm -f -- "$tmp"
        return 2
    fi
    return 0
}

# Write one key into the configuration file, keeping every other line exactly as
# it is.
#
# The file is written by hand — comments, ordering, other keys — so a rewrite that
# dropped any of that would be a bug of its own. Only the matching line changes,
# and nothing is rewritten when the value is already right. Value validation is
# the caller's job: `ivm config` checks the one key it is about to write.
#
# Returns 0 when it wrote, 1 when it was already right, 2 when it could not write.
ivm_config_set() {
    local key=$1 value=$2 file=$IVM_CONFIG_FILE dir line found=0 changed=0 content=''

    ivm_config_known "$key" || return 2
    [[ $value != *$'\n'* ]] || return 2

    dir=$(dirname -- "$file")
    if ! mkdir -p "$dir" 2>/dev/null; then
        return 2
    fi

    if [[ -r $file ]]; then
        while IFS= read -r line || [[ -n $line ]]; do
            if [[ $line =~ ^[[:space:]]*${key}[[:space:]]*= ]]; then
                found=1
                if [[ $line != "$key=$value" ]]; then
                    changed=1
                    line=$key=$value
                fi
            fi
            content+="$line"$'\n'
        done <"$file"
    fi

    if ((found == 0)); then
        changed=1
        content+="$key=$value"$'\n'
    fi
    ((changed)) || return 1

    _ivm_config_write "$file" "$content"
}

# Remove a key, so its default applies again.
#
# Returns 0 when it removed a line, 1 when the key was not in the file, 2 when it
# could not write.
ivm_config_unset() {
    local key=$1 file=$IVM_CONFIG_FILE line found=0 content=''

    ivm_config_known "$key" || return 2
    [[ -r $file ]] || return 1

    while IFS= read -r line || [[ -n $line ]]; do
        if [[ $line =~ ^[[:space:]]*${key}[[:space:]]*= ]]; then
            found=1
            continue
        fi
        content+="$line"$'\n'
    done <"$file"

    ((found)) || return 1
    _ivm_config_write "$file" "$content"
}
