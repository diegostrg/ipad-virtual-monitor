# shellcheck shell=bash
#
# `ivm up` and `ivm down` — the two commands a user should need.
#
# `up` prepares everything that can be prepared without root and says what is
# still missing. `down` takes the virtual output away and stops the supervisor.
# Neither of them touches the USB layer: that needs root, it is configured once,
# and `ivm doctor` already explains how to repair it.
#
# Everything here is idempotent. Running `up` twice must be boring, and so must
# running `down` when nothing is up.

ivm_up() {
    local arg
    for arg in "$@"; do
        case $arg in
            --verbose|-v) IVM_VERBOSE=1 ;;
            -h|--help)
                cat <<'EOF'
Usage: ivm up [--verbose]

Prepares the streaming host: checks the compositor, starts Sunshine, points its
prep hook at this tool, makes sure the supervisor is running and installs the
launcher entries. It never asks for root; whatever needs root is reported with
the command to run.

AUTOSTART in the configuration decides whether the services also come back with
the next login. It is `no` by default, so nothing runs until you ask for it.
EOF
                return "$IVM_EXIT_OK"
                ;;
            *) ivm_error "up: unknown argument: $arg"; return "$IVM_EXIT_USAGE" ;;
        esac
    done

    ivm_config_load || return "$IVM_EXIT_PROBLEMS"

    printf '%sivm up%s\n' "$IVM_C_BOLD" "$IVM_C_RESET"
    _up_prepare
}

# The work of `ivm up`, without the header, so `ivm on` can print its own.
_up_prepare() {
    local failed=0

    printf '\n%sHost%s\n' "$IVM_C_BOLD" "$IVM_C_RESET"
    if ! hypr_env_discover; then
        ivm_fail 'cannot reach the Hyprland compositor'
        ivm_detail 'start the session first; nothing here works without it'
        return "$IVM_EXIT_PROBLEMS"
    fi
    local compositor
    compositor=$(platform_compositor)
    if [[ $compositor != hyprland ]]; then
        ivm_fail "compositor is '$compositor'; only Hyprland is supported today"
        return "$IVM_EXIT_PROBLEMS"
    fi
    ivm_ok "Hyprland $(platform_hyprland_version), $(platform_hyprland_dialect) configuration"

    printf '\n%sStreaming host%s\n' "$IVM_C_BOLD" "$IVM_C_RESET"
    _up_sunshine || failed=1

    printf '\n%sSupervisor%s\n' "$IVM_C_BOLD" "$IVM_C_RESET"
    _up_supervisor || failed=1

    printf '\n%sLauncher%s\n' "$IVM_C_BOLD" "$IVM_C_RESET"
    ivm_launcher_install "$IVM_INVOKED"

    printf '\n%sUSB network%s\n' "$IVM_C_BOLD" "$IVM_C_RESET"
    _up_network

    printf '\n'
    if ((failed)); then
        printf 'Some steps failed; fix the first failure above.\n'
        return "$IVM_EXIT_PROBLEMS"
    fi
    printf 'Ready. Connect from Moonlight%s.\n' "$(_up_address_hint)"
    return "$IVM_EXIT_OK"
}

_up_sunshine() {
    local unit
    if ! unit=$(sunshine_unit); then
        ivm_fail 'no Sunshine user service is installed'
        ivm_detail 'install Sunshine from your distribution, then run this again'
        return 1
    fi

    if sunshine_active; then
        ivm_ok "Sunshine is running ($unit)"
    elif systemctl --user start "$unit" 2>/dev/null; then
        local attempt=0
        until sunshine_active; do
            attempt=$((attempt + 1))
            ((attempt < 20)) || break
            sleep 0.5
        done
        if sunshine_active; then
            ivm_ok "started Sunshine ($unit)"
        else
            ivm_fail 'Sunshine did not stay up'
            ivm_detail 'it cannot connect to the compositor if it starts too early'
            return 1
        fi
    else
        ivm_fail "could not start $unit"
        ivm_detail "try it by hand: systemctl --user start $unit"
        return 1
    fi

    _up_persist "$unit"

    # Collect every change and restart once: each restart drops the session, and
    # doing it twice in a row is both slow and rude.
    local changed=0 result

    # The capture backend is not a preference: the kms backend cannot see a
    # headless output and silently streams a clone of the laptop panel.
    if sunshine_capture_is_wlr; then
        ivm_ok 'capture backend is wlr'
    else
        # The status decides, never the output: `sunshine_set_key` prints nothing,
        # so reading its output would report a failure for every case.
        result=0
        sunshine_set_key capture wlr || result=$?
        case $result in
            0)
                ivm_ok "capture backend set to wlr (backup: ${IVM_SUNSHINE_BACKUP:-none})"
                changed=1
                ;;
            1) ivm_ok 'capture backend is wlr' ;;
            *)
                ivm_fail 'could not set capture = wlr in the Sunshine configuration'
                return 1
                ;;
        esac
    fi

    local wanted=$IVM_INVOKED' display prep'
    local current
    current=$(sunshine_prep_command)

    if [[ $current == "$wanted" ]]; then
        ivm_ok 'the prep hook already runs this tool'
    else
        result=0
        sunshine_set_key global_prep_cmd "[{\"do\":\"${wanted}\"}]" || result=$?
        case $result in
            0)
                ivm_ok "prep hook set to: $wanted"
                ivm_detail "previous configuration saved as ${IVM_SUNSHINE_BACKUP:-none}"
                changed=1
                ;;
            1) ivm_ok 'the prep hook already runs this tool' ;;
            *)
                ivm_fail 'could not write the prep hook into the Sunshine configuration'
                ivm_detail "edit $(sunshine_conf_path) by hand: global_prep_cmd = [{\"do\":\"$wanted\"}]"
                return 1
                ;;
        esac
    fi

    if ((changed)); then
        _up_restart_sunshine || return 1
    elif ! display_exists && ! sunshine_session_active; then
        # No output and no stream: the next client would find nothing to capture,
        # because Sunshine only runs the prep when it launches the app. A restart
        # now arms it, and with nobody streaming it costs nothing.
        if sunshine_rearm; then
            ivm_ok 'Sunshine restarted so the next connection builds the output'
        else
            ivm_warn 'could not restart Sunshine; the next connection may clone the panel'
        fi
    fi
    return 0
}

# A configuration change only takes effect on the next start. Restarting during a
# stream would kill it, so the user decides.
_up_restart_sunshine() {
    if sunshine_session_active; then
        ivm_warn 'a client is streaming; the change applies the next time Sunshine restarts'
        return 0
    fi
    if sunshine_restart; then
        ivm_ok 'Sunshine restarted to pick up the change'
        return 0
    fi
    ivm_fail 'Sunshine did not come back after the restart'
    ivm_detail "check it with: systemctl --user status $(sunshine_unit)"
    return 1
}

_up_supervisor() {
    local unit_dir=${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user
    local unit_file=$unit_dir/ivm-watch.service
    local template=$IVM_ROOT/share/systemd/ivm-watch.service

    if [[ ! -f $unit_file ]]; then
        if [[ ! -r $template ]]; then
            ivm_warn 'the supervisor unit is missing from this checkout'
            ivm_detail 'run it by hand for now: ivm watch'
            return 0
        fi
        mkdir -p "$unit_dir" || return 1
        if ! cp -- "$template" "$unit_file"; then
            ivm_fail 'could not install the supervisor unit'
            return 1
        fi
        systemctl --user daemon-reload 2>/dev/null || true
        ivm_ok "installed $unit_file"
    fi

    _up_persist ivm-watch

    if systemctl --user is-active --quiet ivm-watch 2>/dev/null; then
        ivm_ok 'the supervisor is running'
    elif systemctl --user start ivm-watch 2>/dev/null; then
        ivm_ok 'started the supervisor'
    else
        ivm_fail 'could not start the supervisor'
        ivm_detail 'start it by hand: systemctl --user start ivm-watch'
        return 1
    fi
    return 0
}

# Whether a unit comes back with the next login.
#
# This is a preference, not a side effect: the second screen is something the user
# turns on when they need it, and a machine that is not being used as a tablet
# display should not keep a streaming server running. `AUTOSTART=no` is the
# default, so `ivm on` starts everything now and leaves the next boot alone; `yes`
# makes it persistent.
_up_persist() {
    local unit=$1

    if [[ $IVM_AUTOSTART == yes ]]; then
        if systemctl --user is-enabled --quiet "$unit" 2>/dev/null; then
            ivm_ok "$unit starts with the session"
        elif systemctl --user enable "$unit" 2>/dev/null; then
            ivm_ok "$unit will start with the session"
        else
            ivm_warn "could not enable $unit"
            ivm_detail "enable it by hand: systemctl --user enable $unit"
        fi
        return 0
    fi

    if ! systemctl --user is-enabled --quiet "$unit" 2>/dev/null; then
        ivm_ok "$unit stays off until ivm on (AUTOSTART=no)"
    elif systemctl --user disable "$unit" 2>/dev/null; then
        ivm_ok "$unit will not start with the session (AUTOSTART=no)"
    else
        ivm_warn "could not disable $unit"
        ivm_detail "disable it by hand: systemctl --user disable $unit"
    fi
    return 0
}

# `off` means off: the next login must not bring any of it back.
_down_persist() {
    local unit=$1
    systemctl --user is-enabled --quiet "$unit" 2>/dev/null || return 0
    if systemctl --user disable "$unit" 2>/dev/null; then
        ivm_ok "$unit will not start with the session"
    else
        ivm_warn "could not disable $unit"
    fi
    return 0
}

# Read-only on purpose: repairing the interface needs root, and this tool never
# asks for root without being told to.
_up_network() {
    local iface
    if ! usb_ipad_present; then
        ivm_warn 'the iPad is not on the USB bus'
        ivm_detail 'connect the cable and unlock the tablet; the rest can wait'
        return 0
    fi

    iface=$(usb_data_interface)
    if [[ -z $iface ]]; then
        # Just plugged in: give the device a moment to be switched and enumerated
        # instead of reporting a fault that resolves itself.
        iface=$(usb_wait_for_data_interface 5) || iface=''
    fi
    if [[ -z $iface ]]; then
        ivm_fail 'the iPad exposes no network interface'
        ivm_detail 'usbmuxd must request USB device mode 3; check: ivm deps status'
        return 0
    fi

    local cidr
    cidr=$(net_ipv4_cidr "$iface")
    if [[ -z $cidr ]]; then
        ivm_warn "$iface has no IPv4 address, so the iPad cannot reach this host"
        ivm_detail "create it with: nmcli connection add type ethernet ifname $iface ipv4.method shared"
        return 0
    fi

    local peer rtt
    peer=$(net_peer_address "$iface")
    if [[ -n $peer ]] && rtt=$(net_ping_ms "$peer") && [[ -n $rtt ]]; then
        ivm_ok "$iface $cidr, iPad $peer in $rtt ms"
    else
        ivm_ok "$iface $cidr"
        ivm_info 'no address seen from the iPad yet; it appears when it connects'
    fi

    # Where the tablet's internet goes decides whether an app installed from a
    # development build can open. Changing it needs root, so it is reported with
    # the command that fixes it instead of being fixed here.
    case $(net_dhcp_scope_state) in
        cable-only)
            ivm_ok 'the iPad keeps its own internet; the cable carries the stream'
            ;;
        internet)
            ivm_warn 'the iPad is told to route its internet through this host, and the firewall drops it'
            ivm_detail 'a development build installs, then refuses to open: the profile cannot be verified'
            ivm_detail 'apply the fix with: ivm net up'
            ;;
        *)
            ivm_info 'the iPad internet mode is unknown; check it with: ivm net status'
            ;;
    esac
}

# What to type into Moonlight, so the user does not have to run doctor.
_up_address_hint() {
    local iface address
    iface=$(usb_data_interface 2>/dev/null)
    [[ -n $iface ]] || return 0
    address=$(net_ipv4_addr "$iface")
    [[ -n $address ]] && printf ' to %s' "$address"
}

ivm_down() {
    local all=0 arg
    for arg in "$@"; do
        case $arg in
            --all) all=1 ;;
            -h|--help)
                cat <<'EOF'
Usage: ivm down [--all]

Removes the virtual output and stops the supervisor, so nothing brings it back.
The Sunshine configuration is left alone: it is ready for the next `ivm up`.

  --all   Also stop Sunshine, and leave neither service coming back with the
          next login. This is what `ivm off` does.

Nothing here needs root. The USB network stays configured: it is harmless
without a stream, and taking it down needs root.
EOF
                return "$IVM_EXIT_OK"
                ;;
            *) ivm_error "down: unknown argument: $arg"; return "$IVM_EXIT_USAGE" ;;
        esac
    done

    ivm_config_load || return "$IVM_EXIT_PROBLEMS"
    printf '%sivm down%s\n' "$IVM_C_BOLD" "$IVM_C_RESET"
    _down_prepare "$all"
}

# The work of `ivm down`, without the header, so `ivm off` can print its own.
_down_prepare() {
    local all=${1:-0}

    # The supervisor first: otherwise it would remove the output on its own
    # schedule and the messages would interleave.
    if systemctl --user is-active --quiet ivm-watch 2>/dev/null; then
        if systemctl --user stop ivm-watch 2>/dev/null; then
            ivm_ok 'supervisor stopped'
        else
            ivm_warn 'could not stop the supervisor'
        fi
    else
        ivm_info 'the supervisor is not running'
    fi

    if hypr_env_discover; then
        _display_remove || ivm_warn 'the virtual output could not be removed'
    else
        ivm_warn 'cannot reach the compositor, so the virtual output was not touched'
    fi

    # The output is gone, so Sunshine has to forget the session it is holding:
    # otherwise the next connection skips the prep hook and clones the panel.
    if ((all)); then
        :
    elif sunshine_session_active; then
        ivm_warn 'a client is streaming; Sunshine keeps its session until it ends'
    elif sunshine_rearm; then
        ivm_ok 'Sunshine restarted, so the next connection builds the output again'
    else
        ivm_warn 'could not restart Sunshine; the next connection may clone the panel'
    fi

    if ((all)); then
        local unit
        if unit=$(sunshine_unit) && sunshine_active; then
            if systemctl --user stop "$unit" 2>/dev/null; then
                ivm_ok 'Sunshine stopped'
            else
                ivm_warn 'could not stop Sunshine'
            fi
        else
            ivm_info 'Sunshine is not running'
        fi
        # Off is off: a stopped service that still comes back with the next login
        # would be a surprise in the morning.
        _down_persist ivm-watch
        if unit=$(sunshine_unit); then
            _down_persist "$unit"
        fi
    fi

    printf '\nBack with: ivm on\n'
    return "$IVM_EXIT_OK"
}

# The two commands the launcher entries call.
#
# They are `up` and `down --all` plus a notification, because a launcher has no
# terminal: a message printed to stdout would never be seen. Nothing else is
# different, so a terminal user can use them too.
ivm_on() {
    local arg
    for arg in "$@"; do
        case $arg in
            --verbose|-v) IVM_VERBOSE=1 ;;
            -h|--help)
                cat <<'EOF'
Usage: ivm on

Turns the second screen on: the same as `ivm up`, followed by a desktop
notification with the result. This is what the launcher entry runs, and it needs
no root and no terminal.
EOF
                return "$IVM_EXIT_OK"
                ;;
            *) ivm_error "on: unknown argument: $arg"; return "$IVM_EXIT_USAGE" ;;
        esac
    done

    ivm_config_load || return "$IVM_EXIT_PROBLEMS"
    printf '%sivm on%s\n' "$IVM_C_BOLD" "$IVM_C_RESET"

    local rc=0
    _up_prepare || rc=$?
    if ((rc)); then
        ivm_notify 'Second screen: could not start' \
            'Run ivm doctor in a terminal to see which layer failed.' critical
        return "$rc"
    fi

    local hint
    hint=$(_up_address_hint)
    if [[ -n $hint ]]; then
        ivm_notify 'Second screen: on' "Connect from Moonlight${hint}."
    else
        ivm_notify 'Second screen: on' 'Plug the iPad in and connect from Moonlight.'
    fi
    return "$IVM_EXIT_OK"
}

ivm_off() {
    local arg
    for arg in "$@"; do
        case $arg in
            --verbose|-v) IVM_VERBOSE=1 ;;
            -h|--help)
                cat <<'EOF'
Usage: ivm off

Turns the second screen off: the same as `ivm down --all`, followed by a desktop
notification. Sunshine stops, the virtual output is removed, and neither comes
back with the next login. This is what the launcher entry runs.
EOF
                return "$IVM_EXIT_OK"
                ;;
            *) ivm_error "off: unknown argument: $arg"; return "$IVM_EXIT_USAGE" ;;
        esac
    done

    ivm_config_load || return "$IVM_EXIT_PROBLEMS"
    printf '%sivm off%s\n' "$IVM_C_BOLD" "$IVM_C_RESET"

    local rc=0
    _down_prepare 1 || rc=$?
    if ((rc)); then
        ivm_notify 'Second screen: could not stop' \
            'Run ivm doctor in a terminal to see what is still running.' critical
        return "$rc"
    fi

    ivm_notify 'Second screen: off' 'Sunshine and the virtual output are stopped.'
    return "$IVM_EXIT_OK"
}

# `ivm autostart` — the preference, never the state.
#
# The state is `ivm on` / `ivm off`; this decides whether the same two things come
# back with the next login, and it can be changed without editing a file.
ivm_autostart() {
    local dry=0 value='' arg sunshine='' verb

    for arg in "$@"; do
        case $arg in
            --dry-run) dry=1 ;;
            --verbose|-v) IVM_VERBOSE=1 ;;
            on|yes) value=yes ;;
            off|no) value=no ;;
            -h|--help)
                cat <<'HELP'
Usage: ivm autostart [on|off] [--dry-run]

Without an argument, reports whether `ivm on` is meant to survive a login.

  on    Sunshine and the supervisor start with your session
  off   nothing starts until you run `ivm on` (the default)

The value is written to the configuration file, replacing only that line, so the
file never has to be edited by hand. It changes when the services start, not
whether they are running now: `ivm on` and `ivm off` are for that. No root needed.
HELP
                return "$IVM_EXIT_OK"
                ;;
            *) ivm_error "autostart: unknown argument: $arg"; return "$IVM_EXIT_USAGE" ;;
        esac
    done

    # A broken configuration must not lock the one command that can repair the
    # line it would report, so the failure is only fatal for the report.
    local config_status=0
    ivm_config_load || config_status=$?

    if [[ -z $value ]]; then
        ((config_status == 0)) || return "$IVM_EXIT_PROBLEMS"
        printf '%sivm autostart%s\n' "$IVM_C_BOLD" "$IVM_C_RESET"
        if [[ $IVM_AUTOSTART == yes ]]; then
            ivm_ok 'Sunshine and the supervisor start with your session'
            ivm_detail 'turn it off with: ivm autostart off'
        else
            ivm_ok 'nothing starts until you run ivm on'
            ivm_detail 'turn it on with: ivm autostart on'
        fi
        ivm_detail "configuration: $IVM_CONFIG_FILE"
        return "$IVM_EXIT_OK"
    fi

    printf '%sivm autostart %s%s\n' "$IVM_C_BOLD" "$value" "$IVM_C_RESET"
    sunshine=$(sunshine_unit 2>/dev/null) || sunshine=''
    verb=enable
    if [[ $value == no ]]; then
        verb=disable
    fi

    if ((dry)); then
        printf '  %splan%s write AUTOSTART=%s in %s\n' \
            "$IVM_C_YELLOW" "$IVM_C_RESET" "$value" "$IVM_CONFIG_FILE"
        printf '  %splan%s systemctl --user %s ivm-watch\n' \
            "$IVM_C_YELLOW" "$IVM_C_RESET" "$verb"
        if [[ -n $sunshine ]]; then
            printf '  %splan%s systemctl --user %s %s\n' \
                "$IVM_C_YELLOW" "$IVM_C_RESET" "$verb" "$sunshine"
        fi
        printf '\nPlan only: nothing was written\n'
        return "$IVM_EXIT_OK"
    fi

    local result=0
    ivm_config_set AUTOSTART "$value" || result=$?
    case $result in
        0) ivm_ok "AUTOSTART=$value written to $IVM_CONFIG_FILE" ;;
        1) ivm_ok "AUTOSTART was already $value" ;;
        *)
            ivm_fail "could not write $IVM_CONFIG_FILE"
            ivm_detail 'check the permissions of that file and its directory'
            return "$IVM_EXIT_PROBLEMS"
            ;;
    esac

    IVM_AUTOSTART=$value
    _up_persist ivm-watch
    if [[ -n $sunshine ]]; then
        _up_persist "$sunshine"
    else
        ivm_info 'no Sunshine user service is installed'
    fi

    if [[ $value == yes ]] && ! systemctl --user is-active --quiet ivm-watch 2>/dev/null; then
        ivm_info 'they start with the next login; for now, run: ivm on'
    fi
    return "$IVM_EXIT_OK"
}
