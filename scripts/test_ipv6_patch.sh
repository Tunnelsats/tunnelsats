#!/bin/bash
# Test script for IPv6 handling in configure_wireguard (scripts/tunnelsats.sh)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT_UNDER_TEST="${SCRIPT_DIR}/tunnelsats.sh"

pass_count=0
fail_count=0

pass() {
    echo "PASS: $1"
    pass_count=$((pass_count + 1))
}

fail() {
    echo "FAIL: $1"
    fail_count=$((fail_count + 1))
}

run_configure_wireguard() {
    local allowed_ips="$1"
    local ipv6_sysctl="$2"
    local platform="${3:-baremetal}"
    local tmp_dir="$4"

    cat > "$tmp_dir/input.conf" <<EOF
[Interface]
PrivateKey = aaaaaa=
Address = 10.9.0.10/32
DNS = 8.8.8.8

[Peer]
PublicKey = bbbbbb=
Endpoint = vpn.tunnelsats.com:51820
AllowedIPs = ${allowed_ips}
PersistentKeepalive = 25
EOF

    SCRIPT_UNDER_TEST="$SCRIPT_UNDER_TEST" TMP_DIR="$tmp_dir" IPV6_SYSCTL="$ipv6_sysctl" PLATFORM_T="$platform" bash -c '
        set -e
        source "$SCRIPT_UNDER_TEST"
        PLATFORM="$PLATFORM_T"
        WG_INTERFACE="tunnelsatsv2"
        WG_DIR="$TMP_DIR"
        TS_FS_ROOT="$TMP_DIR"
        CONFIG_FILE="$TMP_DIR/input.conf"
        node_user="bitcoin"
        mkdir -p "$TMP_DIR/etc/wireguard" "$TMP_DIR/proc/net"
        if [[ "$IPV6_SYSCTL" == "0" ]]; then
            : > "$TMP_DIR/proc/net/if_inet6"
        fi
        resolve_wg_target_path() { echo "$TMP_DIR/tunnelsatsv2.conf"; }
        id() { echo 1001; }
        ip() {
            if [[ "$1" == "route" ]]; then
                echo "default via 192.168.1.1 dev eth0 proto dhcp metric 100"
                echo "192.168.1.0/24 dev eth0 proto kernel scope link src 192.168.1.10"
                echo "10.9.0.0/24 dev tunnelsatsv2 proto kernel scope link"
                echo "198.18.1.0/30 dev eth1 proto kernel scope link src 198.18.1.1"
                echo "blackhole 198.51.100.0/24"
                echo "0.0.0.0/0 dev eth0"
            fi
            return 0
        }
        sysctl() {
            if [[ "$*" == "-n net.ipv6.conf.all.disable_ipv6" ]]; then
                echo "$IPV6_SYSCTL"
                return 0
            fi
            echo 0
        }
        configure_wireguard >/dev/null
    '
}

test_strip() {
    local input="$1"
    local expected_grep="$2"
    local desc="$3"
    local tmp_dir
    tmp_dir=$(mktemp -d)

    run_configure_wireguard "$input" "1" "baremetal" "$tmp_dir"
    local result
    result=$(grep -E '^#?AllowedIPs' "$tmp_dir/tunnelsatsv2.conf" | head -n 1 || true)
    rm -rf "$tmp_dir"

    if echo "$result" | grep -q "$expected_grep"; then
        pass "$desc ($input -> $result)"
    else
        fail "$desc (Input: '$input', Result: '$result', Expected: '$expected_grep')"
    fi
}

echo "Testing AllowedIPs stripping via configure_wireguard when host IPv6 is disabled..."
test_strip "0.0.0.0/0, ::/0" "^AllowedIPs = 0.0.0.0/0$" "Trailing ::/0"
test_strip "::/0, 0.0.0.0/0" "^AllowedIPs = 0.0.0.0/0$" "Leading ::/0"
test_strip "::/0" "^#AllowedIPs = ::/0 (removed: ipv6 disabled)$" "Standalone ::/0 (commented out)"
test_strip "10.0.0.0/8, ::/0, 192.168.1.0/24" "^AllowedIPs = 10.0.0.0/8, 192.168.1.0/24$" "Middle ::/0"
test_strip "0.0.0.0/0" "^AllowedIPs = 0.0.0.0/0$" "IPv4 only (no change)"

echo "Testing scoped IPv6 blocking and symmetric reply routing when host IPv6 is enabled..."
for platform in baremetal raspiblitz mynode; do
    tmp_dir=$(mktemp -d)
    run_configure_wireguard "0.0.0.0/0, ::/0" "0" "$platform" "$tmp_dir"
    conf="$tmp_dir/tunnelsatsv2.conf"

    if grep -qE "^PreUp = .*/tunnelsats-route-guard\.sh arm " "$conf"; then
        pass "[$platform] configure_wireguard arms fail-closed block in PreUp"
    else
        fail "[$platform] configure_wireguard is missing PreUp fail-closed arm hook"
    fi

    if grep -q "disable_ipv6=1" "$conf"; then
        fail "[$platform] configure_wireguard must not disable IPv6 host-wide via sysctl"
    else
        pass "[$platform] configure_wireguard does not emit host-wide disable_ipv6=1 sysctl"
    fi
    if [[ -e "$tmp_dir/.tunnelsats-ipv6-disabled" ]] || [[ -e "$tmp_dir/etc/wireguard/.tunnelsats-ipv6-disabled" ]]; then
        fail "[$platform] configure_wireguard must not create .tunnelsats-ipv6-disabled"
    else
        pass "[$platform] configure_wireguard does not create .tunnelsats-ipv6-disabled"
    fi
    if grep -q 'add set ip %i lan4 { type ipv4_addr; flags interval; auto-merge; elements = {' "$conf" \
        && grep -q '100\.64\.0\.0/10' "$conf" \
        && grep -q '198\.18\.1\.0/30' "$conf" \
        && ! grep -q '198\.51\.100\.0/24' "$conf" \
        && ! grep -q '10\.9\.0\.0/24.*lan4' "$conf"; then
        pass "[$platform] configure_wireguard defines overlap-safe auto-merge @lan4 set with 100.64.0.0/10 and validated routes"
    else
        fail "[$platform] configure_wireguard is missing overlap-safe auto-merge @lan4 set"
    fi
    if grep -q 'insert rule ip %i nat skuid bitcoin meta cgroup 1118498 fib daddr type != local ip daddr != @lan4 meta oifname != %i counter drop' "$conf" \
        && grep -q 'insert rule ip %i nat fib daddr type != local ip daddr != @lan4 oifname != %i ct mark and 0xff000000 == 0x1000000 drop' "$conf"; then
        pass "[$platform] configure_wireguard references @lan4 in both killswitchNonDocker and nat"
    else
        fail "[$platform] configure_wireguard does not reference @lan4 in killswitchNonDocker and nat"
    fi
    if grep -q 'add rule ip %i prerouting ct mark and 0xff000000 == 0x1000000 meta mark set meta mark and 0x00ffffff or 0x1000000' "$conf" \
        && ! grep -q 'add rule ip %i prerouting meta mark set ct mark' "$conf"; then
        pass "[$platform] configure_wireguard preserves 0x04000000 and lower 24-bit marks in ip %i prerouting"
    else
        fail "[$platform] configure_wireguard did not tighten ip %i prerouting mark restoration"
    fi
    if grep -q 'add rule ip %i mangle ct state established,related ct direction reply ct mark and 0xff000000 == 0x4000000 return' "$conf" \
        && grep -q 'add rule ip %i mangle ct state established,related ct direction reply tcp sport { 8080, 10009, 10080 } return' "$conf" \
        && ! grep -q 'tcp sport != { 8080, 10009 }' "$conf"; then
        pass "[$platform] configure_wireguard guards ip %i mangle with reply-only 0x4000000 and { 8080, 10009, 10080 } rules"
    else
        fail "[$platform] configure_wireguard is missing reply-only rules or 10080 in ip %i mangle"
    fi
    if grep -q 'add chain ip %i postroutingmangle { type filter hook postrouting priority mangle -1; policy accept; } ; add rule ip %i postroutingmangle meta skuid 1001 tcp sport { 9735, 9736 } fib daddr type != local ip daddr != @lan4 meta oifname != %i counter drop ; add rule ip %i postroutingmangle meta mark and 0xff000000 == 0x1000000 ct mark set meta mark and 0x00ffffff xor 0x1000000' "$conf" \
        && grep -q 'add chain inet %i in { type filter hook input priority filter - 1; policy accept; } ; add rule inet %i in iifname != lo iifname != %i ct state new tcp dport != { 9735, 9736 } ct mark set ct mark and 0x00ffffff or 0x4000000' "$conf" \
        && ! grep -q 'add rule inet %i in.*drop' "$conf"; then
        pass "[$platform] configure_wireguard scopes direct IPv4 P2P drops to node uid in postroutingmangle and leaves inet %i in drop-free"
    else
        fail "[$platform] configure_wireguard is missing uid-scoped P2P drop in postroutingmangle or emitted host-wide drop in inet %i in"
    fi
    if grep -q "nft add table inet %i" "$conf" \
        && grep -q 'add chain inet %i out6 { type filter hook output priority filter - 1; policy accept; } ; add rule inet %i out6 ct state established,related ct direction reply ct mark and 0xff000000 == 0x4000000 return ; add rule inet %i out6 meta cgroup 1118498 ip6 daddr !=' "$conf" \
        && grep -q "meta skuid 1001 ip6 daddr !=" "$conf"; then
        pass "[$platform] configure_wireguard emits scoped inet IPv6 output drop rules with reply-only bypass"
    else
        fail "[$platform] configure_wireguard is missing scoped inet IPv6 output drop rules or reply-only bypass"
    fi
    if grep -q "PostDown = nft delete table inet %i" "$conf"; then
        pass "[$platform] configure_wireguard cleans up inet table in PostDown"
    else
        fail "[$platform] configure_wireguard is missing inet table cleanup in PostDown"
    fi
    rm -rf "$tmp_dir"
done

echo "Testing dynamic extra P2P port exclusion and fail-closed behavior in legacy configure_wireguard..."
tmp_dir=$(mktemp -d)
mkdir -p "$tmp_dir/home/bitcoin/.lnd" "$tmp_dir/home/bitcoin/.lightning"
printf '[Application Options]\nlisten=0.0.0.0:9735\nlisten=0.0.0.0:9737\nlisten=127.0.0.1:9739\n[watchtower]\nlisten=0.0.0.0:9911\n' > "$tmp_dir/home/bitcoin/.lnd/lnd.conf"
printf 'include extra.conf\n' > "$tmp_dir/home/bitcoin/.lightning/config"
printf 'bind-addr=wss:0.0.0.0:9738\n' > "$tmp_dir/home/bitcoin/.lightning/extra.conf"
run_configure_wireguard "0.0.0.0/0, ::/0" "0" "baremetal" "$tmp_dir"
conf="$tmp_dir/tunnelsatsv2.conf"
if grep -q 'meta skuid 1001 tcp sport { 9735, 9736, 9737, 9738 } fib daddr type != local ip daddr != @lan4 meta oifname != %i counter drop' "$conf" \
    && grep -q 'add rule inet %i in iifname != lo iifname != %i ct state new tcp dport != { 9735, 9736, 9737, 9738 } ct mark set ct mark and 0x00ffffff or 0x4000000' "$conf" \
    && ! grep -q 'add rule inet %i in.*drop' "$conf" \
    && ! grep -q '9739' "$conf" \
    && ! grep -q '9911' "$conf"; then
    pass "[legacy] configure_wireguard excludes and uid-scopes drops for extra LND (9737) and CLN include wss: (9738) P2P ports while ignoring loopback (9739) and [watchtower] (9911)"
else
    fail "[legacy] configure_wireguard did not exclude/drop 9737 and 9738 properly"
fi
# When LN_IMPL=lnd, unrelated CLN config port 9738 is not imported into LND rules
SCRIPT_UNDER_TEST="$SCRIPT_UNDER_TEST" TMP_DIR="$tmp_dir" bash -c '
    set -e
    source "$SCRIPT_UNDER_TEST"
    PLATFORM="baremetal"
    LN_IMPL="lnd"
    WG_INTERFACE="tunnelsatsv2"
    WG_DIR="$TMP_DIR"
    TS_FS_ROOT="$TMP_DIR"
    CONFIG_FILE="$TMP_DIR/input.conf"
    node_user="bitcoin"
    resolve_wg_target_path() { echo "$TMP_DIR/tunnelsatsv2.conf"; }
    id() { echo 1001; }
    sysctl() { echo 0; }
    ip() {
        if [[ "$1" == "route" ]]; then
            echo "198.18.1.0/30 dev eth1 proto kernel scope link src 198.18.1.1"
        fi
    }
    configure_wireguard >/dev/null
'
if grep -q 'tcp dport != { 9735, 9736, 9737 }' "$conf" \
    && grep -q 'meta skuid 1001 tcp sport { 9735, 9736, 9737 }' "$conf" \
    && ! grep -q '9738' "$conf"; then
    pass "[legacy] LN_IMPL=lnd scopes legacy P2P discovery to LND without importing unrelated CLN ports"
else
    fail "[legacy] LN_IMPL=lnd failed to scope legacy P2P discovery to LND"
fi
rm -rf "$tmp_dir"

# Legacy fail-closed: unreadable CLN include disables BOTH wildcard 0x4000000 reply marking AND default RPC sport bypass
tmp_dir=$(mktemp -d)
mkdir -p "$tmp_dir/home/bitcoin/.lightning"
printf 'bind-addr=0.0.0.0:9735\ninclude missing-extra.conf\n' > "$tmp_dir/home/bitcoin/.lightning/config"
run_configure_wireguard "0.0.0.0/0, ::/0" "0" "baremetal" "$tmp_dir"
conf="$tmp_dir/tunnelsatsv2.conf"
if grep -q 'meta skuid 1001 tcp sport { 9735, 9736 } fib daddr type != local ip daddr != @lan4 meta oifname != %i counter drop' "$conf" \
    && ! grep -q 'ct mark set ct mark and 0x00ffffff or 0x4000000' "$conf" \
    && ! grep -q 'tcp sport { 8080, 10009, 10080 } return' "$conf"; then
    pass "[legacy] unreadable CLN include disables both wildcard 0x4000000 marking and RPC sport bypass fail-closed while keeping uid-scoped P2P drop"
else
    fail "[legacy] unreadable CLN include did not fail closed across both inet %i in and ip %i mangle"
fi
rm -rf "$tmp_dir"

# Legacy fail-closed: unreadable CLN network=testnet sub-config disables wildcard 0x4000000 marking and RPC sport bypass
tmp_dir=$(mktemp -d)
mkdir -p "$tmp_dir/home/bitcoin/.lightning/testnet"
printf 'bind-addr=0.0.0.0:9735\nnetwork=testnet\n' > "$tmp_dir/home/bitcoin/.lightning/config"
printf 'bind-addr=0.0.0.0:9745\n' > "$tmp_dir/home/bitcoin/.lightning/testnet/config"
chmod 000 "$tmp_dir/home/bitcoin/.lightning/testnet/config"
run_configure_wireguard "0.0.0.0/0, ::/0" "0" "baremetal" "$tmp_dir"
conf="$tmp_dir/tunnelsatsv2.conf"
if ! grep -q 'ct mark set ct mark and 0x00ffffff or 0x4000000' "$conf" \
    && ! grep -q 'tcp sport { 8080, 10009, 10080 } return' "$conf"; then
    pass "[legacy] unreadable CLN network=testnet sub-config fails closed across inet %i in and ip %i mangle"
else
    fail "[legacy] unreadable CLN network=testnet sub-config did not fail closed"
fi
chmod 644 "$tmp_dir/home/bitcoin/.lightning/testnet/config"
rm -rf "$tmp_dir"

# Legacy P2P collision with default RPC ports (e.g., listen=0.0.0.0:8080) strips colliding port from ip %i mangle
tmp_dir=$(mktemp -d)
mkdir -p "$tmp_dir/home/bitcoin/.lnd"
printf '[Application Options]\nlisten=0.0.0.0:9735\nlisten=0.0.0.0:8080\n' > "$tmp_dir/home/bitcoin/.lnd/lnd.conf"
run_configure_wireguard "0.0.0.0/0, ::/0" "0" "baremetal" "$tmp_dir"
conf="$tmp_dir/tunnelsatsv2.conf"
if grep -q 'tcp sport { 10009, 10080 } return' "$conf" \
    && grep -q 'tcp dport != { 9735, 9736, 8080 }' "$conf" \
    && grep -q 'meta skuid 1001 tcp sport { 9735, 9736, 8080 }' "$conf"; then
    pass "[legacy] P2P listener colliding with port 8080 is stripped from ip %i mangle RPC bypass and excluded/uid-dropped"
else
    fail "[legacy] P2P collision with 8080 was not stripped from ip %i mangle or excluded/uid-dropped"
fi
rm -rf "$tmp_dir"

echo "--------------------------------"
echo "Passed: $pass_count"
echo "Failed: $fail_count"
echo "--------------------------------"
[[ "$fail_count" -eq 0 ]]
