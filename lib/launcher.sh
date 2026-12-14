# shellcheck shell=bash
#
# Desktop entries, so the second screen can be turned on and off from the
# application launcher instead of a terminal.
#
# They are plain text files written by `ivm up`, next to the rest of what that
# command prepares, and they call `ivm on` and `ivm off`. Those two are the same
# commands a terminal user runs, plus a notification: a launcher has no terminal,
# so a message on stdout would never be seen.
#
# Nothing here needs root, and nothing here touches a file it did not write: the
# marker line identifies our own entries, so a hand-made one with the same name is
# never overwritten.

IVM_DESKTOP_DIR=${IVM_DESKTOP_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/applications}

# Names the pair of entries and their icon. One row per entry: the suffix, the
# visible name, the icon and the argument `ivm` receives.
_launcher_entries() {
    printf '%s\n' \
        'on|iPad second screen: on|video-display|on' \
        'off|iPad second screen: off|media-playback-stop|off'
}

# The file for one entry. `%s` is the command path, quoted because a checkout can
# live under a directory with spaces.
_launcher_desktop() {
    local suffix=$1 name=$2 icon=$3 action=$4 ivm=$5
    cat <<EOF
[Desktop Entry]
Type=Application
Version=1.0
Name=$name
Comment=Turn the iPad second screen $suffix
Exec="$ivm" $action
Icon=$icon
Terminal=false
Categories=Utility;
Keywords=iPad;monitor;display;Moonlight;second screen;
StartupNotify=false
X-IVM-Entry=$suffix
EOF
}

# Write the file only when its content changed. Returns 0 for written, 1 for
# already right, 2 for a failure and 3 for a file that is not ours, because
# "nothing to do" is not an error and a foreign file is not to be replaced.
_launcher_write() {
    local path=$1 content=$2
    if [[ -e $path ]]; then
        if ! grep -q '^X-IVM-Entry=' "$path" 2>/dev/null; then
            return 3
        fi
        if [[ $(<"$path") == "$content" ]]; then
            return 1
        fi
    fi
    if ! printf '%s\n' "$content" >"$path" 2>/dev/null; then
        return 2
    fi
    return 0
}

# Install or refresh both entries. Idempotent: a second run rewrites nothing.
ivm_launcher_install() {
    local ivm=${1:-$IVM_INVOKED}
    local dir=$IVM_DESKTOP_DIR

    if ! mkdir -p "$dir" 2>/dev/null; then
        ivm_warn "cannot create $dir, so the launcher entries were not installed"
        return 1
    fi

    local suffix name icon action path content result written=0 failed=0 foreign=0
    while IFS='|' read -r suffix name icon action; do
        [[ -n $suffix ]] || continue
        path=$dir/ivm-$suffix.desktop
        content=$(_launcher_desktop "$suffix" "$name" "$icon" "$action" "$ivm")
        result=0
        _launcher_write "$path" "$content" || result=$?
        case $result in
            0) written=$((written + 1)) ;;
            1) ;;
            3) foreign=$((foreign + 1)) ;;
            *) failed=1 ;;
        esac
    done < <(_launcher_entries)

    if ((failed)); then
        ivm_warn "could not write every launcher entry in $dir"
        ivm_detail 'check the permissions of that directory'
        return 1
    fi
    if ((foreign)); then
        ivm_warn 'a launcher entry with the same name exists and was not written by ivm'
        ivm_detail "it was left alone; remove it and run this again to get ours"
    fi
    if ((written)); then
        ivm_ok "launcher entries ready: 'iPad second screen: on' and ': off'"
        ivm_detail "written in $dir"
    else
        ivm_ok 'launcher entries already in place'
    fi
    return 0
}

# Report where the entries stand, without changing anything.
ivm_launcher_status() {
    local suffix path present=0
    while IFS='|' read -r suffix _ _ _; do
        [[ -n $suffix ]] || continue
        path=$IVM_DESKTOP_DIR/ivm-$suffix.desktop
        if [[ -r $path ]]; then
            present=$((present + 1))
        fi
    done < <(_launcher_entries)
    printf '%s' "$present"
}
