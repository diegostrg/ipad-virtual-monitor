# shellcheck shell=bash
#
# Layer 2: the private IP network carried by the USB cable.
#
# NetworkManager puts a shared IPv4 network on the data interface and runs DHCP
# for it. Nothing here changes that: these helpers only read.

# First IPv4 address of an interface, with prefix length (10.42.0.1/24).
net_ipv4_cidr() {
    local iface=$1
    ip -4 -o addr show dev "$iface" 2>/dev/null |
        awk '!found && $4 ~ /\// { print $4; found = 1 }'
}

# IPv4 address without the prefix.
net_ipv4_addr() {
    local cidr
    cidr=$(net_ipv4_cidr "$1")
    printf '%s' "${cidr%%/*}"
}

# IPv4 network in CIDR notation (10.42.0.0/24).
net_ipv4_network() {
    local iface=$1 cidr
    cidr=$(net_ipv4_cidr "$iface")
    [[ -n $cidr ]] || return 1
    local addr=${cidr%%/*} prefix=${cidr##*/}
    local a b c d
    IFS=. read -r a b c d <<<"$addr"
    local mask=$(( (0xffffffff << (32 - prefix)) & 0xffffffff ))
    printf '%d.%d.%d.%d/%d\n' \
        $(( a & (mask >> 24 & 255) )) \
        $(( b & (mask >> 16 & 255) )) \
        $(( c & (mask >> 8 & 255) )) \
        $(( d & (mask & 255) )) \
        "$prefix"
}

# The peer address seen on the interface: the iPad's lease.
net_peer_address() {
    local iface=$1
    ip neigh show dev "$iface" 2>/dev/null |
        awk '!found && $1 ~ /^[0-9.]+$/ && $NF ~ /REACHABLE|STALE|DELAY|PROBE/ { print $1; found = 1 }'
}

# Round-trip time in milliseconds to an address, or empty when unreachable.
net_ping_ms() {
    local host=$1 output
    # LC_ALL=C: the output is parsed, and a translated "tiempo=1.77 ms" is not
    # the same string as "time=1.77 ms".
    output=$(LC_ALL=C ping -c 1 -W 1 -n "$host" 2>/dev/null) || return 1
    awk 'match($0, /time=[0-9.]+/) { print substr($0, RSTART + 5, RLENGTH - 5); exit }' <<<"$output"
}

# True when something is listening for DHCP requests.
net_dhcp_listening() {
    ss -lntu 2>/dev/null | awk '$5 ~ /:67$/ { found = 1 } END { exit !found }'
}

# True when NetworkManager considers the interface unmanaged.
net_iface_unmanaged() {
    local iface=$1 state
    state=$(LC_ALL=C nmcli -g GENERAL.STATE device show "$iface" 2>/dev/null)
    [[ $state == *unmanaged* || $state == *"sin gestión"* ]]
}

# Name of the active NetworkManager connection on an interface, or empty.
net_active_connection() {
    local iface=$1
    nmcli -t -f NAME,DEVICE connection show --active 2>/dev/null |
        awk -F: -v d="$iface" '!found && $2 == d { print $1; found = 1 }'
}

# True when a firewall service is running. UFW is the reference, but iptables
# and nftables setups are reported instead of ignored.
net_firewall_active() {
    systemctl is-active --quiet ufw 2>/dev/null && return 0
    systemctl is-active --quiet firewalld 2>/dev/null && return 0
    systemctl is-active --quiet nftables 2>/dev/null && return 0
    return 1
}

# Which firewall is running, for the report.
net_firewall_name() {
    if systemctl is-active --quiet ufw 2>/dev/null; then
        printf 'ufw'
    elif systemctl is-active --quiet firewalld 2>/dev/null; then
        printf 'firewalld'
    elif systemctl is-active --quiet nftables 2>/dev/null; then
        printf 'nftables'
    else
        printf 'none'
    fi
}

# ---------------------------------------------------------------------------
# Inspecting the NetworkManager configuration
# ---------------------------------------------------------------------------
#
# Everything below reads. The commands that change the system live in `ivm net`,
# which announces each one and asks before running it as root.

# The connection profile bound to an interface: the active one, or any profile
# that names the interface. Returns non-zero when there is none yet.
net_profile_for_iface() {
    local iface=$1 name bound
    name=$(net_active_connection "$iface")
    if [[ -n $name ]]; then
        printf '%s' "$name"
        return 0
    fi
    while IFS= read -r name; do
        [[ -n $name ]] || continue
        bound=$(net_profile_field "$name" connection.interface-name)
        if [[ $bound == "$iface" ]]; then
            printf '%s' "$name"
            return 0
        fi
    done < <(LC_ALL=C nmcli -t -f NAME connection show 2>/dev/null)
    return 1
}

# One property of a saved connection profile, read-only.
net_profile_field() {
    local name=$1 field=$2
    LC_ALL=C nmcli -g "$field" connection show "$name" 2>/dev/null
}

# True when the profile is what the USB link needs: a shared IPv4 network with
# its own DHCP server, no IPv6, and automatic activation when the cable appears.
#
# A shared connection is the whole trick: NetworkManager runs dnsmasq for it, so
# the iPad gets an address without anything else being configured.
net_profile_healthy() {
    local name=$1 iface=$2 method ipv6 auto bound
    method=$(net_profile_field "$name" ipv4.method)
    [[ $method == shared ]] || return 1
    ipv6=$(net_profile_field "$name" ipv6.method)
    case $ipv6 in
        disabled|ignore) ;;
        *) return 1 ;;
    esac
    auto=$(net_profile_field "$name" connection.autoconnect)
    [[ $auto == yes ]] || return 1
    bound=$(net_profile_field "$name" connection.interface-name)
    [[ -z $bound || $bound == "$iface" ]]
}

# True when the profile is active on the interface right now.
net_profile_active() {
    local name=$1 iface=$2
    [[ $(net_active_connection "$iface") == "$name" ]]
}

# Configuration files NetworkManager reads, in the order it reads them.
IVM_NM_CONF_DIR=${IVM_NM_CONF_DIR:-/etc/NetworkManager}

net_nm_conf_files() {
    local dir=$IVM_NM_CONF_DIR file
    if [[ -r $dir/NetworkManager.conf ]]; then
        printf '%s\n' "$dir/NetworkManager.conf"
    fi
    for file in "$dir"/conf.d/*.conf; do
        [[ -r $file ]] && printf '%s\n' "$file"
    done
}

# True when a NetworkManager configuration file already marks the interface
# unmanaged, so the setting survives a reload and a reboot.
net_iface_unmanaged_configured() {
    local iface=$1 file line
    while IFS= read -r file; do
        [[ -n $file ]] || continue
        while IFS= read -r line; do
            [[ $line == *unmanaged-devices* ]] || continue
            [[ $line == *"interface-name:${iface}"* ]] && return 0
        done <"$file"
    done < <(net_nm_conf_files)
    return 1
}

# The value for `unmanaged-devices`, one entry per interface.
#
# Semicolons separate the entries; commas are what NetworkManager uses between
# properties, not between list items.
net_unmanaged_value() {
    local iface out=''
    for iface in "$@"; do
        out+="${out:+;}interface-name:${iface}"
    done
    printf '%s' "$out"
}

IVM_UFW_USER_RULES=${IVM_UFW_USER_RULES:-/etc/ufw/user.rules}

# The DHCP rule UFW has for an interface: `broad`, `narrow` or nothing.
#
# The live ruleset needs root to read; the saved one does not, and a rule that
# exists in the file but was never reloaded is a different problem that `ivm net
# up` answers by reloading.
#
# The distinction between the two kinds matters more than it looks. A DHCP client
# with no lease sends its request to 255.255.255.255 from 0.0.0.0, so a rule that
# names a destination address — `allow in on usb0 to 10.42.0.1 port 67` — matches
# renewals and not the request that would grant a new lease. The iPad then works
# until it reconnects, and never again. Only a rule with no address restriction
# covers the whole exchange.
net_ufw_dhcp_rule() {
    local iface=$1 rules=$IVM_UFW_USER_RULES
    [[ -r $rules ]] || return 1
    awk -v i="$iface" '
        $1 == "-A" && index($0, "-i " i " ") && $0 ~ /-p udp/ && $0 ~ /--dport 67( |$)/ {
            restricted = 0
            for (n = 1; n <= NF; n++) {
                if ($n != "-d" && $n != "-s") continue
                address = $(n + 1)
                if (address != "0.0.0.0/0" && address != "any" && address != "0.0.0.0") {
                    restricted = 1
                }
            }
            if (restricted) narrow = 1
            else broad = 1
        }
        END {
            if (broad) print "broad"
            else if (narrow) print "narrow"
        }' "$rules"
}

# True when the ruleset lets a fresh DHCP request through, which is what the
# tablet needs after reconnecting.
net_ufw_allows_dhcp() {
    [[ $(net_ufw_dhcp_rule "$1") == broad ]]
}

# ---------------------------------------------------------------------------
# The DHCP options: the cable carries the stream, not the tablet's internet
# ---------------------------------------------------------------------------
#
# NetworkManager's shared mode runs dnsmasq, and dnsmasq advertises itself as the
# router and the DNS server of the link unless it is told otherwise. The tablet
# then treats the cable as its way out, every packet it sends to the internet is
# dropped by the default-deny firewall, and iPadOS concludes that it is online
# when it is not: a development build lands on the tablet and then refuses to
# open because its developer profile cannot be verified.
#
# Advertising neither option leaves the tablet with the Wi-Fi it already had,
# while the on-link route to the USB subnet still carries the stream. There is no
# NAT to set up, no forwarding, nothing new open on the host, and the stream does
# not share the cable with the tablet's browsing.
#
# NetworkManager passes `--conf-dir` pointing at this directory to the dnsmasq of
# every shared connection, which is what makes one small file enough.
IVM_DNSMASQ_SHARED_DIR=${IVM_DNSMASQ_SHARED_DIR:-/etc/NetworkManager/dnsmasq-shared.d}
IVM_DHCP_SCOPE_CONF=${IVM_DHCP_SCOPE_CONF:-$IVM_DNSMASQ_SHARED_DIR/99-ivm-usb-cable-only.conf}

# The file NetworkManager reads. The comments are part of it on purpose: this is
# a root-owned file that someone will find years later and wonder about.
net_dhcp_scope_content() {
    cat <<'EOF'
# Written by ipad-virtual-monitor (ivm net up).
#
# The cable carries the video stream, not the tablet's internet. Without these
# two lines dnsmasq advertises this host as the tablet's router and DNS server,
# the tablet sends its internet traffic here, and the default-deny firewall
# drops it. iPadOS then believes it is online, cannot reach Apple, and refuses
# to verify a developer profile, so an app installed from a development build
# does not open.
#
# An option with no value is not sent, so the tablet keeps the Wi-Fi and the
# router it already had, while the on-link route to this subnet still carries
# Moonlight.
#
# NetworkManager reads this directory for every shared connection on the
# machine, not only for the iPad.
dhcp-option=3
dhcp-option=6
EOF
}

# True when the file is exactly the one this tool writes. Content, not mtime: an
# older copy from the same tool in an older format is still a file to replace.
net_dhcp_scope_ok() {
    [[ -r $IVM_DHCP_SCOPE_CONF ]] || return 1
    [[ $(<"$IVM_DHCP_SCOPE_CONF") == "$(net_dhcp_scope_content)" ]]
}

# What the link does with the tablet's internet, from the configuration:
#
#   cable-only  no gateway and no DNS are advertised
#   internet    the host is advertised as the gateway
#   unknown     the file exists but cannot be read
net_dhcp_scope_state() {
    if [[ ! -e $IVM_DHCP_SCOPE_CONF ]]; then
        printf 'internet'
    elif [[ ! -r $IVM_DHCP_SCOPE_CONF ]]; then
        printf 'unknown'
    elif net_dhcp_scope_ok; then
        printf 'cable-only'
    else
        printf 'internet'
    fi
    return 0
}

# The dnsmasq that NetworkManager started for a shared connection, or nothing.
# The PID file names the interface and is world-readable; the process list is the
# fallback for versions that put it somewhere else.
net_shared_dnsmasq_pid() {
    local iface=$1 pid='' file=/run/nm-dnsmasq-$iface.pid
    if [[ -r $file ]]; then
        pid=$(<"$file")
        if [[ $pid =~ ^[0-9]+$ && -d /proc/$pid ]]; then
            printf '%s' "$pid"
            return 0
        fi
    fi
    have pgrep || return 1
    pid=$(pgrep -f -- "--pid-file=$file" 2>/dev/null | awk 'NR == 1 { print }')
    [[ -n $pid ]] || return 1
    printf '%s' "$pid"
}

# The command line of that process, which is where the --conf-dir it was given
# appears. Returns non-zero when the process cannot be found.
net_shared_dnsmasq_args() {
    local pid
    pid=$(net_shared_dnsmasq_pid "$1") || return 1
    [[ -r /proc/$pid/cmdline ]] || return 1
    tr '\0' ' ' <"/proc/$pid/cmdline"
}

# Modification time of a path, in seconds since the epoch.
net_path_mtime() {
    local value
    value=$(stat -c %Y -- "$1" 2>/dev/null) || return 1
    [[ $value =~ ^[0-9]+$ ]] || return 1
    printf '%s' "$value"
}

# When a process started, in seconds since the epoch. /proc/<pid>/stat keeps the
# command name in parentheses, and it can contain spaces, so everything up to the
# last `)` goes first; the start time is field 22 of the original line.
net_pid_start_epoch() {
    local pid=$1 ticks btime field
    [[ -r /proc/$pid/stat ]] || return 1
    field=$(awk '{ sub(/^.*\) /, ""); print $20 }' "/proc/$pid/stat" 2>/dev/null)
    btime=$(awk '/^btime/ { print $2 }' /proc/stat 2>/dev/null)
    ticks=$(getconf CLK_TCK 2>/dev/null) || ticks=100
    [[ $field =~ ^[0-9]+$ && $btime =~ ^[0-9]+$ && $ticks =~ ^[0-9]+$ ]] || return 1
    ((ticks > 0)) || return 1
    printf '%s' $((btime + field / ticks))
}

# Whether the running dnsmasq predates the file, which is the only case in which
# the configuration is on disk but not in effect: dnsmasq reads the directory
# once, when it starts.
#
#   0  the file was there when the server started
#   1  the server started before the file was written
#   2  cannot tell (no process, no file, no /proc)
net_dhcp_scope_loaded() {
    local iface=$1 pid start mtime
    [[ -r $IVM_DHCP_SCOPE_CONF ]] || return 2
    pid=$(net_shared_dnsmasq_pid "$iface") || return 2
    start=$(net_pid_start_epoch "$pid") || return 2
    mtime=$(net_path_mtime "$IVM_DHCP_SCOPE_CONF") || return 2
    # One second of slack: the file is written just before the server starts.
    if ((start + 1 >= mtime)); then
        return 0
    fi
    return 1
}

# How many internet-bound packets from the tablet the firewall dropped in the
# last few minutes: the fingerprint of a tablet that believes the cable is its
# way out. DNS and HTTPS are the two that matter, because they are what iPadOS
# needs to verify a developer profile.
#
# The kernel log is readable without root on most systems but not on all of
# them, so an unreadable log is "cannot tell", never "no packets".
net_peer_internet_attempts() {
    local iface=$1 peer=$2 minutes=${3:-2} log
    have journalctl || return 1
    log=$(LC_ALL=C journalctl -k --since "-$minutes min" --no-pager -o cat 2>/dev/null) || return 1
    awk -v in_tag="IN=$iface " -v src_tag="SRC=$peer " '
        index($0, "UFW BLOCK") && index($0, in_tag) && index($0, src_tag) {
            for (n = 1; n <= NF; n++) {
                if ($n == "DPT=53" || $n == "DPT=443") { hits++; break }
            }
        }
        END { print hits + 0 }' <<<"$log"
}
