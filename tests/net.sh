#!/usr/bin/env bash
#
# Checks for the USB network command.
#
# The two things worth testing without root are the plan and the parsing that
# feeds it: which commands `ivm net up` would run, in which order, and whether it
# recognises a configuration that is already right. Running the plan for real is
# covered by the `_net_step` checks, which use a plain file as the "command".
#
# Run: ./tests/net.sh

set -uo pipefail

IVM_ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=/dev/null
for _module in common config platform usb network net; do
    . "$IVM_ROOT/lib/$_module.sh"
done
unset _module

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

check_lacks() {
    local what=$1 needle=$2 haystack=$3
    checks=$((checks + 1))
    if [[ $haystack != *"$needle"* ]]; then
        printf '  ok   %s\n' "$what"
    else
        printf '  FAIL %s (unexpected: %s)\n' "$what" "$needle"
        failures=$((failures + 1))
    fi
}

status_of() {
    "$@" >/dev/null 2>&1
    printf '%s' "$?"
}

# Run a plan in this shell, keeping its output.
#
# Not `output=$(...)`: a command substitution is a subshell, so the counters a
# plan updates would be thrown away and the checks would read zero.
capture() {
    "$@" >"$tmpdir/out" 2>&1
    output=$(<"$tmpdir/out")
}

tmpdir=$(mktemp -d) || exit 1
trap 'rm -rf -- "$tmpdir"' EXIT

# The DHCP options live in a root-owned directory on a real machine. The tests
# point the tool at a copy so nothing outside the temporary directory is read.
IVM_DNSMASQ_SHARED_DIR=$tmpdir/dnsmasq-shared.d
IVM_DHCP_SCOPE_CONF=$IVM_DNSMASQ_SHARED_DIR/99-ivm-usb-cable-only.conf
mkdir -p "$IVM_DNSMASQ_SHARED_DIR"
net_dhcp_scope_content >"$IVM_DHCP_SCOPE_CONF"

# --- quoting ---------------------------------------------------------------

check 'plain words need no quotes' \
    'sudo nmcli connection up ipad-usb' "$(_net_quote sudo nmcli connection up ipad-usb)"
check 'a word with spaces is quoted' \
    "sudo nmcli connection up 'my link'" "$(_net_quote sudo nmcli connection up 'my link')"
check 'a single quote is escaped' \
    "echo 'it'\\''s'" "$(_net_quote echo "it's")"
check 'an empty word is visible' \
    'echo ""' "$(_net_quote echo '')"

# --- the unmanaged list ----------------------------------------------------

check 'one interface' 'interface-name:usb1' "$(net_unmanaged_value usb1)"
check 'two interfaces are separated by a semicolon' \
    'interface-name:usb1;interface-name:usb2' "$(net_unmanaged_value usb1 usb2)"

# --- reading the configuration --------------------------------------------

mkdir -p "$tmpdir/nm/conf.d"
cat >"$tmpdir/nm/conf.d/99-ivm-usb.conf" <<'EOF'
[keyfile]
unmanaged-devices=interface-name:usb1
EOF
IVM_NM_CONF_DIR=$tmpdir/nm
check 'a configured private interface is recognised' \
    0 "$(status_of net_iface_unmanaged_configured usb1)"
check 'the data interface is not in the list' \
    1 "$(status_of net_iface_unmanaged_configured usb0)"

IVM_NM_CONF_DIR=$tmpdir/absent
check 'a missing configuration directory is not an error' \
    1 "$(status_of net_iface_unmanaged_configured usb1)"

# --- the ufw rule ----------------------------------------------------------

cat >"$tmpdir/user.rules" <<'EOF'
*filter
:ufw-user-input - [0:0]
### tuple ### allow udp 67 0.0.0.0/0 any 0.0.0.0/0 in_usb0
-A ufw-user-input -i usb0 -p udp --dport 67 -j ACCEPT
COMMIT
EOF
IVM_UFW_USER_RULES=$tmpdir/user.rules
check 'a DHCP rule for the interface is found' 0 "$(status_of net_ufw_allows_dhcp usb0)"
check 'another interface does not match it' 1 "$(status_of net_ufw_allows_dhcp usb9)"

# A rule that names a destination covers renewals but not the broadcast that
# would grant a new lease. This is the difference between "works until the
# tablet reconnects" and working.
cat >"$tmpdir/narrow.rules" <<'EOF'
-A ufw-user-input -i usb0 -p udp -d 10.42.0.1 --dport 67 -j ACCEPT
EOF
IVM_UFW_USER_RULES=$tmpdir/narrow.rules
check 'a destination-limited rule is narrow' narrow "$(net_ufw_dhcp_rule usb0)"
check 'it does not count as DHCP allowed' 1 "$(status_of net_ufw_allows_dhcp usb0)"

cat >"$tmpdir/source.rules" <<'EOF'
-A ufw-user-input -i usb0 -p udp -s 10.42.0.0/24 --dport 67 -j ACCEPT
EOF
IVM_UFW_USER_RULES=$tmpdir/source.rules
check 'a source-limited rule is narrow too' narrow "$(net_ufw_dhcp_rule usb0)"

cat >"$tmpdir/open.rules" <<'EOF'
-A ufw-user-input -i usb0 -p udp -d 0.0.0.0/0 --dport 67 -j ACCEPT
EOF
IVM_UFW_USER_RULES=$tmpdir/open.rules
check 'an explicit any-destination rule is broad' broad "$(net_ufw_dhcp_rule usb0)"
check 'and it counts as DHCP allowed' 0 "$(status_of net_ufw_allows_dhcp usb0)"

cat >"$tmpdir/wrong-port.rules" <<'EOF'
-A ufw-user-input -i usb0 -p udp --dport 68 -j ACCEPT
-A ufw-user-input -i usb0 -p tcp --dport 67 -j ACCEPT
EOF
IVM_UFW_USER_RULES=$tmpdir/wrong-port.rules
check 'the wrong port is not accepted' 1 "$(status_of net_ufw_allows_dhcp usb0)"
check 'the wrong protocol is not accepted' 1 "$(status_of net_ufw_allows_dhcp usb0)"

IVM_UFW_USER_RULES=$tmpdir/missing.rules
check 'a missing rules file means "no rule"' 1 "$(status_of net_ufw_allows_dhcp usb0)"

# --- the DHCP options ------------------------------------------------------

# Two options with no value. A value would advertise the host as the gateway or
# the DNS server again, which is exactly the state that leaves the tablet online
# on paper and offline in practice.
content=$(net_dhcp_scope_content)
check_contains 'the router option is suppressed' 'dhcp-option=3' "$content"
check_contains 'the DNS option is suppressed too' 'dhcp-option=6' "$content"
check_lacks 'the router is not pointed anywhere' 'dhcp-option=3,' "$content"

check 'the file this tool writes is recognised' 0 "$(status_of net_dhcp_scope_ok)"
check 'and the mode is cable-only' cable-only "$(net_dhcp_scope_state)"

cp -- "$IVM_DHCP_SCOPE_CONF" "$tmpdir/scope.bak"
printf 'dhcp-option=3,10.42.0.1\n' >"$IVM_DHCP_SCOPE_CONF"
check 'a file that names the host is not the one this tool writes' \
    1 "$(status_of net_dhcp_scope_ok)"
check 'and the mode is internet' internet "$(net_dhcp_scope_state)"

: >"$IVM_DHCP_SCOPE_CONF"
check 'an empty file is not accepted' 1 "$(status_of net_dhcp_scope_ok)"

rm -f -- "$IVM_DHCP_SCOPE_CONF"
check 'a missing file means the host is still the gateway' internet "$(net_dhcp_scope_state)"

net_dhcp_scope_content >"$IVM_DHCP_SCOPE_CONF"
chmod 000 "$IVM_DHCP_SCOPE_CONF"
check 'a file that cannot be read is unknown, not a guess' unknown "$(net_dhcp_scope_state)"
chmod 644 "$IVM_DHCP_SCOPE_CONF"

# The server reads the directory once, when it starts. A file written after that
# is on disk and not in effect, which is a state the report has to name.
net_shared_dnsmasq_pid() { printf '4242'; }
net_pid_start_epoch() { printf '%s' "$fake_start"; }
net_path_mtime() { printf '%s' "$fake_mtime"; }

fake_start=2000 fake_mtime=1000
check 'a server that started after the file has read it' 0 "$(status_of net_dhcp_scope_loaded usb0)"
fake_start=1000 fake_mtime=2000
check 'a server older than the file has not read it' 1 "$(status_of net_dhcp_scope_loaded usb0)"

net_shared_dnsmasq_pid() { return 1; }
check 'no server is "cannot tell", never a verdict' 2 "$(status_of net_dhcp_scope_loaded usb0)"
unset -f net_shared_dnsmasq_pid net_pid_start_epoch net_path_mtime

# --- the evidence the run-time reports use -------------------------------

# The kernel log is the only witness of a tablet that is really sending its
# internet down the cable. A stub stands in for journalctl so the parsing is
# tested without touching this machine's log.
mkdir -p "$tmpdir/bin"
cat >"$tmpdir/bin/journalctl" <<'EOF'
#!/usr/bin/env bash
cat <<'LOG'
dic 14 00:30:05 host kernel: [UFW BLOCK] IN=usb0 OUT= MAC=aa:bb:cc:dd:ee:ff SRC=10.42.0.42 DST=10.42.0.1 LEN=64 PROTO=UDP SPT=65012 DPT=53 LEN=44
dic 14 00:30:06 host kernel: [UFW BLOCK] IN=usb0 OUT= MAC=aa:bb:cc:dd:ee:ff SRC=10.42.0.42 DST=57.1.2.3 LEN=60 PROTO=TCP SPT=5000 DPT=443 LEN=40
dic 14 00:30:07 host kernel: [UFW BLOCK] IN=usb0 OUT= MAC=aa:bb:cc:dd:ee:ff SRC=10.42.0.42 DST=10.42.0.1 LEN=64 PROTO=UDP SPT=68 DPT=67 LEN=44
dic 14 00:30:08 host kernel: [UFW BLOCK] IN=wlan0 OUT= MAC=aa:bb:cc:dd:ee:ff SRC=10.42.0.42 DST=57.1.2.3 LEN=60 PROTO=TCP SPT=5000 DPT=443 LEN=40
dic 14 00:30:09 host kernel: [UFW BLOCK] IN=usb0 OUT= MAC=aa:bb:cc:dd:ee:ff SRC=10.42.0.99 DST=57.1.2.3 LEN=60 PROTO=TCP SPT=5000 DPT=443 LEN=40
dic 14 00:30:10 host kernel: [UFW ALLOW] IN=usb0 OUT= MAC=aa:bb:cc:dd:ee:ff SRC=10.42.0.42 DST=10.42.0.1 LEN=64 PROTO=UDP SPT=65012 DPT=53 LEN=44
LOG
EOF
chmod +x "$tmpdir/bin/journalctl"
save_path=$PATH
PATH=$tmpdir/bin:$PATH
check 'only internet-bound packets from the tablet are counted' 2 \
    "$(net_peer_internet_attempts usb0 10.42.0.42 2)"
check 'a peer that never appears counts zero' 0 \
    "$(net_peer_internet_attempts usb0 10.42.0.77 2)"

cat >"$tmpdir/bin/journalctl" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
chmod +x "$tmpdir/bin/journalctl"
check 'an unreadable log is "cannot tell"' 1 \
    "$(status_of net_peer_internet_attempts usb0 10.42.0.42 2)"
PATH=$save_path

# --- a step prints, or runs ------------------------------------------------

IVM_NET_STEPS=0 IVM_NET_APPLY=0
capture _net_step 'did nothing' touch "$tmpdir/never"
check 'the plan shows the command' \
    "  plan touch $tmpdir/never" "$output"
check 'the plan counts one step' 1 "$IVM_NET_STEPS"
check 'the plan runs nothing' 0 "$([[ -e $tmpdir/never ]] && echo 1 || echo 0)"

IVM_NET_STEPS=0 IVM_NET_APPLY=1 IVM_NET_DONE=0 IVM_NET_FAILED=0
capture _net_step 'created the marker' touch "$tmpdir/marker"
check 'applying runs the command' 1 "$([[ -e $tmpdir/marker ]] && echo 1 || echo 0)"
check 'applying reports success' 0 "$IVM_NET_FAILED"
check 'applying counts it' 1 "$IVM_NET_DONE"

IVM_NET_STEPS=0 IVM_NET_APPLY=1 IVM_NET_DONE=0 IVM_NET_FAILED=0
status=0
_net_step 'this one fails' false >/dev/null 2>&1 || status=$?
check 'a failing step is reported' 1 "$IVM_NET_FAILED"
check 'a failing step returns non-zero' 1 "$status"

# --- the plan for a healthy link ------------------------------------------

usb_private_interfaces() { printf 'usb1\n'; }
net_iface_unmanaged() { return 0; }
net_iface_unmanaged_configured() { return 0; }
net_firewall_name() { printf 'none'; }

net_profile_for_iface() { printf 'iPad-USB-Tethering'; }
net_profile_healthy() { return 0; }
net_profile_active() { return 0; }
IVM_NET_STEPS=0 IVM_NET_APPLY=0
capture _net_converge_profile usb0
check 'a healthy, active profile needs no command' '' "$output"

# The DHCP options are part of the link, so a link without them is not healthy
# even when the profile is perfect.
rm -f -- "$IVM_DHCP_SCOPE_CONF"
IVM_NET_STEPS=0
capture _net_converge_profile usb0
check_contains 'the DHCP options are written' "write $IVM_DHCP_SCOPE_CONF" "$output"
check_contains 'the file suppresses the gateway' 'dhcp-option=3' "$output"
check_contains 'the link is reactivated so the tablet renews' \
    'connection up iPad-USB-Tethering' "$output"
write_line=$(awk '/plan.*write / { print NR; exit }' <<<"$output")
up_line=$(awk '/connection up/ { print NR; exit }' <<<"$output")
check 'the file is on disk before the server starts' yes \
    "$([[ -n $write_line && -n $up_line && $write_line -lt $up_line ]] && printf yes || printf no)"
check 'two commands: the file and the activation' 2 "$IVM_NET_STEPS"

# Restored for the checks below, which are about the profile.
net_dhcp_scope_content >"$IVM_DHCP_SCOPE_CONF"

# --- an unhealthy profile --------------------------------------------------

net_profile_healthy() { return 1; }
IVM_NET_STEPS=0
capture _net_converge_profile usb0
check_contains 'it is set to shared' 'ipv4.method shared' "$output"
check_contains 'IPv6 is disabled' 'ipv6.method disabled' "$output"
check_contains 'it is reactivated afterwards' 'connection up iPad-USB-Tethering' "$output"
check 'two commands, in order' 2 "$IVM_NET_STEPS"

# --- no profile yet --------------------------------------------------------

net_profile_for_iface() { return 1; }
IVM_NET_STEPS=0
capture _net_converge_profile usb0
check_contains 'a profile is created on the interface' \
    'connection add type ethernet ifname usb0' "$output"
check_contains 'the new profile is shared' 'ipv4.method shared' "$output"
check_contains 'and it is activated' 'connection up ipad-usb' "$output"

# --- a NetworkManager without the shared directory -------------------------

IVM_DNSMASQ_SHARED_DIR=$tmpdir/absent-dir
IVM_DHCP_SCOPE_CONF=$IVM_DNSMASQ_SHARED_DIR/99-ivm-usb-cable-only.conf
net_profile_for_iface() { printf 'iPad-USB-Tethering'; }
net_profile_healthy() { return 0; }
net_profile_active() { return 0; }
IVM_NET_STEPS=0
capture _net_converge_profile usb0
check_contains 'the directory is created first' \
    "install -d -m 0755 $IVM_DNSMASQ_SHARED_DIR" "$output"
check_contains 'then the options are written' "write $IVM_DHCP_SCOPE_CONF" "$output"
IVM_DNSMASQ_SHARED_DIR=$tmpdir/dnsmasq-shared.d
IVM_DHCP_SCOPE_CONF=$IVM_DNSMASQ_SHARED_DIR/99-ivm-usb-cable-only.conf

# --- what the report says about the mode -----------------------------------

net_shared_dnsmasq_args() {
    printf -- '--conf-dir=%s --dhcp-range=10.42.0.10,10.42.0.254 ' "$IVM_DNSMASQ_SHARED_DIR"
}
net_peer_internet_attempts() { printf '0'; }

IVM_COUNT_OK=0 IVM_COUNT_WARN=0 IVM_COUNT_FAIL=0 IVM_VERBOSE=1
capture _net_report_scope usb0 ''
check_contains 'a cable-only link is reported as healthy' 'cable-only' "$output"
check 'and it is not a failure' 0 "$IVM_COUNT_FAIL"

rm -f -- "$IVM_DHCP_SCOPE_CONF"
IVM_COUNT_FAIL=0
capture _net_report_scope usb0 ''
check_contains 'a link that advertises the host is a failure' 'gateway' "$output"
check_contains 'and it names the command that fixes it' 'ivm net up' "$output"
check 'it counts as a failure' 1 "$IVM_COUNT_FAIL"

net_dhcp_scope_content >"$IVM_DHCP_SCOPE_CONF"
net_shared_dnsmasq_args() { printf -- '--conf-dir=/somewhere/else '; }
IVM_COUNT_FAIL=0
capture _net_report_scope usb0 ''
check_contains 'a server that ignores the directory is named' 'does not read' "$output"
check 'and it counts as a failure too' 1 "$IVM_COUNT_FAIL"

# --- the Apple private interface ------------------------------------------

net_iface_unmanaged() { return 1; }
IVM_NET_STEPS=0
capture _net_converge_unmanaged
check_contains 'the configuration file is shown' "write $IVM_NET_CONF" "$output"
check_contains 'with the interface excluded' 'unmanaged-devices=interface-name:usb1' "$output"
check_contains 'NetworkManager is reloaded' 'nmcli general reload conf' "$output"

net_iface_unmanaged() { return 0; }
net_iface_unmanaged_configured() { return 1; }
IVM_NET_STEPS=0
capture _net_converge_unmanaged
check_contains 'a runtime-only exclusion is made permanent' 'unmanaged-devices' "$output"

net_iface_unmanaged_configured() { return 0; }
IVM_NET_STEPS=0
capture _net_converge_unmanaged
check 'a permanent exclusion needs nothing' '' "$output"

# --- the firewall ----------------------------------------------------------

net_firewall_name() { printf 'ufw'; }
IVM_UFW_USER_RULES=$tmpdir/user.rules
IVM_NET_STEPS=0
capture _net_converge_firewall usb0
check 'an existing rule needs nothing' '' "$output"

IVM_UFW_USER_RULES=$tmpdir/wrong-port.rules
IVM_NET_STEPS=0
capture _net_converge_firewall usb0
check_contains 'a missing rule is added' 'ufw allow in on usb0' "$output"
check_contains 'scoped to the interface' 'to any port 67 proto udp' "$output"

IVM_UFW_USER_RULES=$tmpdir/narrow.rules
IVM_NET_STEPS=0
capture _net_converge_firewall usb0
check_contains 'a destination-limited rule is not accepted' 'ufw allow in on usb0' "$output"
check_contains 'and the reason is given' 'limited to a fixed address' "$output"

net_firewall_name() { printf 'none'; }
IVM_UFW_USER_RULES=$tmpdir/wrong-port.rules
IVM_NET_STEPS=0
capture _net_converge_firewall usb0
check 'no firewall means no rule' '' "$output"

# --- taking it down --------------------------------------------------------

net_profile_for_iface() { printf 'iPad-USB-Tethering'; }
net_profile_active() { return 0; }
IVM_NET_STEPS=0
capture _net_plan_down usb0
check_contains 'the shared connection is deactivated' \
    'nmcli connection down iPad-USB-Tethering' "$output"

net_profile_active() { return 1; }
IVM_NET_STEPS=0
capture _net_plan_down usb0
check 'an inactive connection needs nothing' '' "$output"

net_profile_for_iface() { return 1; }
IVM_NET_STEPS=0
capture _net_plan_down usb0
check 'nothing bound to the interface needs nothing' '' "$output"

# --- waiting for the interface after the cable appears --------------------

# Not a real sleep: the wait is bounded by the clock, and the tests should not
# take ten seconds to prove it.
sleep() { :; }

# A file counts the calls: the probe runs inside a command substitution, so a
# shell variable would be incremented in a subshell and never come back.
calls=$tmpdir/calls
: >"$calls"
usb_data_interface() {
    printf 'call\n' >>"$calls"
    return 0
}
status=0
usb_wait_for_data_interface 1 >/dev/null 2>&1 || status=$?
check 'an interface that never appears times out' 1 "$status"
check 'it polls four times a second' 5 "$(wc -l <"$calls" | tr -d ' ')"

: >"$calls"
usb_data_interface() {
    printf 'call\n' >>"$calls"
    if (($(wc -l <"$calls") >= 3)); then
        printf 'usb0'
    fi
    return 0
}
check 'an interface that appears is returned' 'usb0' "$(usb_wait_for_data_interface 1)"
check 'it stops polling once it has one' 3 "$(wc -l <"$calls" | tr -d ' ')"

usb_data_interface() { return 0; }
check 'a nonsense timeout still terminates' 1 "$(status_of usb_wait_for_data_interface notanumber)"

printf '\n%d checks, %d failures\n' "$checks" "$failures"
((failures == 0))
