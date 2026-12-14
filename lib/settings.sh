# shellcheck shell=bash
#
# `ivm config` — the configuration, from the command line.
#
# The file stays the source of truth, but it is no longer the only way in: every
# key can be listed, read, set and unset here. `set` validates the single value
# it is about to write, so a typo is refused instead of stored, and the file is
# edited in place: comments, order and every other key stay exactly as they are.

_config_usage() {
    cat <<'EOF'
Usage:
  ivm config                      Every key, its value and its default
  ivm config get KEY              Print one value
  ivm config set KEY VALUE        Change one value, validated
  ivm config unset KEY            Remove it, so the default applies again

Keys: OUTPUT_NAME SIDE WIDTH HEIGHT FPS SCALE FOLLOW_CLIENT GRACE NOTIFY AUTOSTART

`set` and `unset` accept --dry-run. Only the line of that key changes; comments,
order and the other keys are kept. No root is needed.
EOF
}

# The current value of a key.
_config_value() {
    local var
    var=$(_ivm_config_var "$1")
    printf '%s' "${!var}"
}

ivm_config() {
    local sub=${1:-list}
    if (($#)); then shift; fi

    case $sub in
        list|'') _config_list "$@" ;;
        get) _config_get "$@" ;;
        set) _config_set "$@" ;;
        unset) _config_unset "$@" ;;
        help|-h|--help) _config_usage ;;
        *)
            ivm_error "config: unknown subcommand: $sub"
            _config_usage >&2
            return "$IVM_EXIT_USAGE"
            ;;
    esac
}

_config_list() {
    local arg key value default status=0
    for arg in "$@"; do
        case $arg in
            --verbose|-v) IVM_VERBOSE=1 ;;
            -h|--help) _config_usage; return "$IVM_EXIT_OK" ;;
            *) ivm_error "config: unknown argument: $arg"; return "$IVM_EXIT_USAGE" ;;
        esac
    done

    # A broken file is worth seeing whole: the list still shows every key, and the
    # exit code says something in it needs fixing.
    ivm_config_load || status=$?

    printf '%sivm config%s\n' "$IVM_C_BOLD" "$IVM_C_RESET"
    printf '  %-14s %-12s %s\n' 'key' 'value' 'default'
    for key in $_ivm_config_keys; do
        value=$(_config_value "$key")
        default=${_ivm_config_defaults[$key]}
        printf '  %-14s %-12s %sdefault %s%s\n' \
            "$key" "$value" "$IVM_C_DIM" "$default" "$IVM_C_RESET"
    done
    printf '\nChange one with: ivm config set KEY VALUE\n'
    printf 'Configuration file: %s\n' "$IVM_CONFIG_FILE"
    return "$status"
}

_config_get() {
    local arg key=''
    for arg in "$@"; do
        case $arg in
            -h|--help) _config_usage; return "$IVM_EXIT_OK" ;;
            --verbose|-v) IVM_VERBOSE=1 ;;
            -*) ivm_error "config get: unknown argument: $arg"; return "$IVM_EXIT_USAGE" ;;
            *)
                if [[ -n $key ]]; then
                    ivm_error 'config get: takes exactly one key'
                    return "$IVM_EXIT_USAGE"
                fi
                key=${arg^^}
                ;;
        esac
    done
    if [[ -z $key ]]; then
        ivm_error 'config get: needs a key'
        return "$IVM_EXIT_USAGE"
    fi
    if ! ivm_config_known "$key"; then
        ivm_error "config: unknown key: $key"
        ivm_detail "keys: $_ivm_config_keys"
        return "$IVM_EXIT_USAGE"
    fi
    ivm_config_load || true
    _config_value "$key"
    printf '\n'
}

# Say when the change takes effect. A setting that silently waits for the next
# connection would otherwise look like it did nothing.
_config_effect() {
    local key=$1 value=$2 unit

    case $key in
        OUTPUT_NAME|SIDE|WIDTH|HEIGHT|FPS|SCALE|FOLLOW_CLIENT)
            ivm_detail 'it applies the next time the output is created'
            ;;
        GRACE)
            ivm_detail 'the supervisor reads it when it starts: systemctl --user restart ivm-watch'
            ;;
        NOTIFY)
            ivm_detail 'it applies to the next notification'
            ;;
        AUTOSTART)
            # The preference is useless if the units are left the other way, so
            # the two services follow it, exactly like `ivm autostart`.
            declare -F _up_persist >/dev/null || return 0
            IVM_AUTOSTART=$value
            _up_persist ivm-watch
            if unit=$(sunshine_unit 2>/dev/null); then
                _up_persist "$unit"
            fi
            ;;
    esac
}

_config_set() {
    local -a words=()
    local arg dry=0 key value old var result=0

    for arg in "$@"; do
        case $arg in
            --dry-run) dry=1 ;;
            --verbose|-v) IVM_VERBOSE=1 ;;
            -h|--help) _config_usage; return "$IVM_EXIT_OK" ;;
            -*) ivm_error "config set: unknown argument: $arg"; return "$IVM_EXIT_USAGE" ;;
            *) words+=("$arg") ;;
        esac
    done
    if ((${#words[@]} != 2)); then
        ivm_error 'config set: needs a key and a value'
        ivm_detail "keys: $_ivm_config_keys"
        return "$IVM_EXIT_USAGE"
    fi
    key=${words[0]^^}
    value=${words[1]}

    if ! ivm_config_known "$key"; then
        ivm_error "config: unknown key: $key"
        ivm_detail "keys: $_ivm_config_keys"
        return "$IVM_EXIT_USAGE"
    fi

    # Validate the one key, on the value about to be written. A broken line
    # somewhere else must not stop this one from being fixed.
    ivm_config_load || true
    var=$(_ivm_config_var "$key")
    old=${!var}
    _ivm_config_assign "$key" "$value"
    if ! _ivm_config_check "$key"; then
        _ivm_config_assign "$key" "$old"
        return "$IVM_EXIT_USAGE"
    fi

    printf '%sivm config set %s=%s%s\n' "$IVM_C_BOLD" "$key" "$value" "$IVM_C_RESET"

    if ((dry)); then
        printf '  %splan%s write %s=%s in %s\n' \
            "$IVM_C_YELLOW" "$IVM_C_RESET" "$key" "$value" "$IVM_CONFIG_FILE"
        printf '\nPlan only: nothing was written\n'
        return "$IVM_EXIT_OK"
    fi

    ivm_config_set "$key" "$value" || result=$?
    case $result in
        0) ivm_ok "$key=$value written to $IVM_CONFIG_FILE" ;;
        1) ivm_ok "$key was already $value" ;;
        *)
            ivm_fail "could not write $IVM_CONFIG_FILE"
            ivm_detail 'check the permissions of that file and its directory'
            return "$IVM_EXIT_PROBLEMS"
            ;;
    esac

    _config_effect "$key" "$value"
    return "$IVM_EXIT_OK"
}

_config_unset() {
    local -a words=()
    local arg dry=0 key result=0

    for arg in "$@"; do
        case $arg in
            --dry-run) dry=1 ;;
            --verbose|-v) IVM_VERBOSE=1 ;;
            -h|--help) _config_usage; return "$IVM_EXIT_OK" ;;
            -*) ivm_error "config unset: unknown argument: $arg"; return "$IVM_EXIT_USAGE" ;;
            *) words+=("$arg") ;;
        esac
    done
    if ((${#words[@]} != 1)); then
        ivm_error 'config unset: needs exactly one key'
        ivm_detail "keys: $_ivm_config_keys"
        return "$IVM_EXIT_USAGE"
    fi
    key=${words[0]^^}

    if ! ivm_config_known "$key"; then
        ivm_error "config: unknown key: $key"
        ivm_detail "keys: $_ivm_config_keys"
        return "$IVM_EXIT_USAGE"
    fi

    printf '%sivm config unset %s%s\n' "$IVM_C_BOLD" "$key" "$IVM_C_RESET"

    if ((dry)); then
        printf '  %splan%s remove %s from %s\n' \
            "$IVM_C_YELLOW" "$IVM_C_RESET" "$key" "$IVM_CONFIG_FILE"
        printf '\nPlan only: nothing was written\n'
        return "$IVM_EXIT_OK"
    fi

    ivm_config_unset "$key" || result=$?
    case $result in
        0) ivm_ok "$key removed; the default (${_ivm_config_defaults[$key]}) applies again" ;;
        1) ivm_ok "$key was not in the file; the default (${_ivm_config_defaults[$key]}) already applied" ;;
        *)
            ivm_fail "could not write $IVM_CONFIG_FILE"
            return "$IVM_EXIT_PROBLEMS"
            ;;
    esac

    _ivm_config_assign "$key" "${_ivm_config_defaults[$key]}"
    _config_effect "$key" "${_ivm_config_defaults[$key]}"
    return "$IVM_EXIT_OK"
}
