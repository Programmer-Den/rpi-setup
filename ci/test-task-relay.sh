#!/usr/bin/env bash
# test-task-relay.sh - unit tests for tasks/relay.sh: the settings it checks,
# the WireGuard configuration and the forwarding rules it writes.
# Nothing on the system is touched (nft -c checks the rules where it may).
#
# Run: bash ci/test-task-relay.sh
set -euo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/test-helpers.sh"
. "$ROOT/lib/common.sh"
TASKS=()
. "$ROOT/tasks/relay.sh"

assert_contains "relay registers its task" "relay|" "${TASKS[*]}"

key="$(printf 'a%.0s' {1..42})A="

# --- relay_tcp_ports ------------------------------------------------------------------
assert_eq "tcp ports: none" "" "$(relay_tcp_ports "")"
assert_eq "tcp ports: spaces, commas, duplicates" "443 8443" "$(relay_tcp_ports "443, 8443 443")"
for bad in 0 65536 x 443/tcp '443;1'; do
  assert_fails "tcp ports: '$bad' refused" relay_tcp_ports "$bad"
done

# --- run_relay refuses bad settings before changing anything -----------------------------
peer=RELAY_PEER_KEY
for setting in "$peer=" "$peer=nope" "RELAY_PORT=0" "RELAY_TUNNEL_PORT=51820" "RELAY_TCP_PORTS=x"; do
  out="$( (RELAY_PEER_KEY="$key"; export "${setting?}"; apt_install() { echo INSTALLED; }; run_relay) 2>&1 || true)"
  assert_lacks "run_relay: $setting stops before installing" INSTALLED "$out"
done

# --- relay_conf / relay_ruleset ---------------------------------------------------------
conf="$(relay_conf 51821 PRIV "$key")"
assert_contains "conf: the relay's address, port and key" $'[Interface]\nAddress = 10.87.0.1/30\nListenPort = 51821\nPrivateKey = PRIV\nMTU = 1420' "$conf"
assert_contains "conf: loads the rules when up" "PostUp = nft -f /etc/wireguard/rpi-relay.nft" "$conf"
assert_contains "conf: removes them when down" "PostDown = nft delete table ip rpi_relay || true" "$conf"
assert_contains "conf: lets the tunnel through Docker's chain" "iptables -I DOCKER-USER -i %i -j ACCEPT" "$conf"
assert_contains "conf: the home Pi as the only peer" $'[Peer]\n# The home Pi\nPublicKey = '"$key"$'\nAllowedIPs = 10.87.0.2/32' "$conf"

rules="$(relay_ruleset 51820 51820 "")"
assert_contains "rules: the VPN port goes to the Pi" 'iifname != "rpi-relay" udp dport 51820 dnat to 10.87.0.2:51820' "$rules"
assert_contains "rules: the relay becomes the sender" 'oifname "rpi-relay" masquerade' "$rules"
assert_lacks "rules: no TCP without RELAY_TCP_PORTS" "tcp dport" "$rules"
rules="$(relay_ruleset 443 51820 "443 8443")"
assert_contains "rules: another public port" "udp dport 443 dnat to 10.87.0.2:51820" "$rules"
assert_contains "rules: the TCP ports" 'tcp dport { 443, 8443 } dnat to 10.87.0.2' "$rules"
if command -v nft >/dev/null 2>&1 && [[ $EUID -eq 0 ]] && nft -c -f - <<<'table ip rpi_relay_probe' >/dev/null 2>&1; then
  assert_ok "rules: nft accepts them" nft -c -f <(printf '%s\n' "$rules")
else
  skip "rules: nft -c needs root and nftables"
fi

finish_tests
