# shellcheck shell=bash
#
# `ivm status` — one screen, no scrolling, no root.
#
# `doctor` is for repairing: it walks every check and explains what to fix. This
# is for the everyday question "is it ready right now?", so it stays short and
# never repeats doctor's reasoning.

ivm_status() {
    local arg
    for arg in "$@"; do
        case $arg in
            --verbose|-v) IVM_VERBOSE=1 ;;
            -h|--help)
                printf 'Usage: ivm status [--verbose]\n\nShort, read-only summary. Use doctor to diagnose.\n'
                return "$IVM_EXIT_OK"
                ;;
            *) ivm_error "status: unknown argument: $arg"; return "$IVM_EXIT_USAGE" ;;
        esac
    done

    ivm_config_load || return "$IVM_EXIT_PROBLEMS"

    printf '%sivm status%s %s\n' "$IVM_C_BOLD" "$IVM_C_RESET" "$IVM_VERSION"

    _status_row 'host' "$(platform_distro), $(platform_compositor) $(platform_hyprland_version)"
    _status_usb
    _status_stream
    _status_display
    _status_supervisor

    printf '\n'
    if sunshine_session_active 2>/dev/null; then
        # A stream without the virtual output is a clone: Sunshine chose the
        # laptop panel because there was nothing else to capture. Never let that
        # pass as a normal line.
        if ! display_exists 2>/dev/null; then
            printf 'A client is streaming, but %s is missing: the iPad is showing a\n' "$(display_name)"
            printf 'clone of the laptop panel. Disconnect and connect again.\n'
            return "$IVM_EXIT_PROBLEMS"
        fi
        printf 'A client is streaming.\n'
    elif display_exists 2>/dev/null; then
        printf 'Idle. %s exists; the supervisor removes it after %ss of inactivity.\n' \
            "$(display_name)" "$IVM_GRACE"
    else
        printf 'Idle. Connect from Moonlight and the output appears on its own.\n'
    fi
    return "$IVM_EXIT_OK"
}

# Aligned `label value` row. The labels are short by design.
_status_row() {
    printf '  %-12s %s\n' "$1" "$2"
}

_status_usb() {
    local iface cidr peer
    if ! usb_ipad_present; then
        _status_row 'ipad' 'not connected (no Apple device on the USB bus)'
        return 0
    fi

    iface=$(usb_data_interface)
    if [[ -z $iface ]]; then
        _status_row 'ipad' 'connected, but it exposes no network interface'
        return 0
    fi

    cidr=$(net_ipv4_cidr "$iface")
    peer=$(net_peer_address "$iface")
    if [[ -n $peer ]]; then
        _status_row 'network' "$iface $cidr, iPad at $peer"
    else
        _status_row 'network' "$iface ${cidr:-without an address}"
    fi
    _status_internet "$iface" "$peer"
}

# Where the tablet's internet goes. It is a separate row because the network row
# only answers "is there an address", and the two have different failure modes:
# an iPad that is on the cable and online, and one that is on the cable and
# offline because it decided the cable was its way out.
_status_internet() {
    local iface=$1 peer=${2:-} attempts

    if [[ -n $peer ]] && attempts=$(net_peer_internet_attempts "$iface" "$peer" 2); then
        if ((attempts > 0)); then
            _status_row 'internet' "dropped by the firewall ($attempts in 2 min); run: ivm net up"
            return 0
        fi
    fi

    case $(net_dhcp_scope_state) in
        cable-only) _status_row 'internet' 'own Wi-Fi (the cable carries the stream)' ;;
        internet) _status_row 'internet' 'through this host, dropped; run: ivm net up' ;;
        *) _status_row 'internet' 'unknown, the DHCP options cannot be read' ;;
    esac
}

_status_stream() {
    local unit
    if ! unit=$(sunshine_unit); then
        _status_row 'sunshine' 'no user service installed'
        return 0
    fi

    if ! sunshine_active; then
        _status_row 'sunshine' "not running ($unit)"
        return 0
    fi

    local capture
    capture=$(sunshine_conf_get capture)
    if [[ $capture == wlr ]]; then
        _status_row 'sunshine' "running, capturing with wlr"
    else
        _status_row 'sunshine' "running, but capture is '${capture:-unset}' (needs wlr)"
    fi

    local hook
    hook=$(sunshine_prep_command)
    if [[ -z $hook ]]; then
        _status_row 'prep hook' 'missing, so nothing creates the output'
    else
        _status_row 'prep hook' "$hook"
    fi
}

_status_display() {
    if ! hypr_env_discover; then
        _status_row 'display' 'unknown, the compositor is unreachable'
        return 0
    fi

    if ! display_exists; then
        _status_row 'display' 'absent (created when a client connects)'
        return 0
    fi

    local note='' applied
    case $(display_adjacency) in
        gap) note=', not touching another output' ;;
    esac
    # Only the case where the request was ignored is worth a line: a configured
    # scale that cannot divide this mode was silently dropped, and the user would
    # otherwise see their setting vanish without explanation.
    applied=$(display_scale)
    if [[ $applied != "$IVM_SCALE" ]]; then
        local geom
        geom=$(hypr_monitor_field "$(display_name)" 3)
        geom=${geom%@*}
        if ! display_scale_is_exact "${geom%x*}" "${geom#*x}" "$IVM_SCALE"; then
            note="$note, the configured $IVM_SCALE cannot be applied to this size"
        fi
    fi
    _status_row 'display' "$(display_geometry), scale $(display_scale)$note"
}

_status_supervisor() {
    local enabled=no active=no unit_file
    if ! have systemctl; then
        _status_row 'supervisor' 'no systemd, so nothing removes the output'
        return 0
    fi

    unit_file=${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user/ivm-watch.service
    if systemctl --user is-enabled --quiet ivm-watch 2>/dev/null; then
        enabled=yes
    fi
    if systemctl --user is-active --quiet ivm-watch 2>/dev/null; then
        active=yes
    fi

    # Whether it comes back with the next login is the question AUTOSTART answers,
    # and it is the difference between "on" and "on until I close the session".
    if [[ $active == yes && $enabled == yes ]]; then
        _status_row 'supervisor' 'running, starts with the session'
    elif [[ $active == yes ]]; then
        _status_row 'supervisor' 'running for this session only'
    elif [[ $enabled == yes ]]; then
        _status_row 'supervisor' 'enabled but not running'
    elif [[ -f $unit_file ]]; then
        _status_row 'supervisor' 'off (ivm on brings it back)'
    else
        _status_row 'supervisor' 'not installed (ivm on installs it)'
    fi
}
