#!/usr/bin/env bash
# Task: relay - a relay for a Pi whose router cannot take incoming
# connections (no public IPv4 address, such as DS-Lite or carrier-grade
# NAT, or a network that blocks incoming ports). It runs on a machine with
# a public address, such as a small rented server or a Pi at another place.
# The home Pi keeps a WireGuard tunnel open to it (the wireguard task's
# WIREGUARD_RELAY), and the relay passes the phones' and laptops' WireGuard
# packets, and optionally TCP ports such as 443, through that tunnel to the
# Pi. Their own tunnels end on the Pi: the relay holds no key of theirs and
# sees only encrypted packets.
# Settings: RELAY_* in config/rpi-setup.env (names in config/tasks/relay.env).
set -euo pipefail

TASKS+=("relay|Relay on a machine with a public address: passes the VPN (and TCP ports) on to a Pi behind a closed router")

RL_IFACE=rpi-relay
RL_DIR=/etc/wireguard
RL_NFT=/etc/wireguard/rpi-relay.nft
RL_SYSCTL=/etc/sysctl.d/90-rpi-setup-relay.conf
# The tunnel to the home Pi (tasks/wireguard.sh): the relay is .1, the Pi .2.
RL_NET=10.87.0

run_relay() {
  : "${RELAY_PORT:=51820}" "${RELAY_TUNNEL_PORT:=51821}" "${RELAY_PEER_PORT:=51820}"
  require_port RELAY_PORT
  require_port RELAY_TUNNEL_PORT
  require_port RELAY_PEER_PORT
  [[ "$RELAY_PORT" != "$RELAY_TUNNEL_PORT" ]] ||
    die "RELAY_PORT and RELAY_TUNNEL_PORT must differ (both are $RELAY_PORT)"
  local peer="${RELAY_PEER_KEY:-}" tcp
  [[ "$peer" =~ ^[A-Za-z0-9+/]{42}[AEIMQUYcgkosw048]=$ ]] ||
    die "Set RELAY_PEER_KEY to the home Pi's key for the relay, which its wireguard task prints with WIREGUARD_RELAY set (got '$peer')"
  tcp="$(relay_tcp_ports "${RELAY_TCP_PORTS:-}")" ||
    die "RELAY_TCP_PORTS must be TCP ports separated by spaces or commas, such as 443 (got '${RELAY_TCP_PORTS:-}')"

  have wg || apt_install wireguard-tools
  have nft || apt_install nftables
  install -m 0700 -d "$RL_DIR"
  local key="$RL_DIR/$RL_IFACE.key" changed=0
  if [[ ! -s "$key" ]]; then
    (umask 077 && wg genkey >"$key")
    say "Made the relay's WireGuard key ($key)"
  fi

  printf 'net.ipv4.ip_forward = 1\n' | write_if_changed "$RL_SYSCTL" 0644 || true
  sysctl -q -p "$RL_SYSCTL" >/dev/null 2>&1 || in_container ||
    die "Could not switch on IPv4 forwarding ($RL_SYSCTL)"
  relay_ruleset "$RELAY_PORT" "$RELAY_PEER_PORT" "$tcp" | write_if_changed "$RL_NFT" 0600 && changed=1
  relay_conf "$RELAY_TUNNEL_PORT" "$(cat "$key")" "$peer" | write_if_changed "$RL_DIR/$RL_IFACE.conf" 0600 && changed=1
  if [[ $changed -eq 1 ]] || ! systemctl is-active --quiet "wg-quick@$RL_IFACE"; then
    systemctl enable "wg-quick@$RL_IFACE" >/dev/null 2>&1 || true
    systemctl restart "wg-quick@$RL_IFACE" ||
      die "The relay did not start; see: journalctl -u wg-quick@$RL_IFACE"
  fi
  systemctl enable "wg-quick@$RL_IFACE" >/dev/null 2>&1

  say "Relay is up: UDP $RELAY_PORT${tcp:+ and TCP ${tcp// /, }} go on to the home Pi, which dials UDP $RELAY_TUNNEL_PORT"
  say "The relay's public key (WIREGUARD_RELAY_KEY on the Pi): $(wg pubkey <"$key")"
  info "On the home Pi: WIREGUARD_RELAY=<this machine's name>:$RELAY_TUNNEL_PORT and WIREGUARD_ENDPOINT=<this machine's name>:$RELAY_PORT"
  info "Open UDP $RELAY_PORT and $RELAY_TUNNEL_PORT${tcp:+ and TCP ${tcp// /, }} in the provider's firewall, if it has one."
}

# --- relay helpers (unit tested in ci/test-task-relay.sh) --------------------

# The TCP ports of RELAY_TCP_PORTS, space separated and without duplicates;
# false when one is not a port.
relay_tcp_ports() {
  local p out=""
  for p in ${1//,/ }; do
    [[ "$p" =~ ^[0-9]{1,5}$ ]] && (( 10#$p >= 1 && 10#$p <= 65535 )) || return 1
    p=$((10#$p))
    [[ " $out " == *" $p "* ]] || out+="${out:+ }$p"
  done
  printf '%s\n' "$out"
}

# relay_conf TUNNEL_PORT PRIVATE PEER_KEY - the relay's WireGuard
# configuration: the tunnel to the home Pi, which loads the forwarding rules
# when it comes up and removes them when it goes down. With Docker on this
# machine, its iptables FORWARD policy would drop the forwarded packets, so
# they are let through in Docker's DOCKER-USER chain too.
relay_conf() {
  printf '# Managed by rpi-setup (tasks/relay.sh); changes are overwritten.\n'
  printf '[Interface]\nAddress = %s.1/30\nListenPort = %s\nPrivateKey = %s\nMTU = 1420\n' "$RL_NET" "$1" "$2"
  printf 'PostUp = nft -f %s\n' "$RL_NFT"
  printf 'PostUp = if iptables -nL DOCKER-USER >/dev/null 2>&1; then iptables -I DOCKER-USER -i %%i -j ACCEPT; iptables -I DOCKER-USER -o %%i -j ACCEPT; fi\n'
  printf 'PostDown = nft delete table ip rpi_relay || true\n'
  printf 'PostDown = if iptables -nL DOCKER-USER >/dev/null 2>&1; then iptables -D DOCKER-USER -i %%i -j ACCEPT || true; iptables -D DOCKER-USER -o %%i -j ACCEPT || true; fi\n'
  printf '\n[Peer]\n# The home Pi\nPublicKey = %s\nAllowedIPs = %s.2/32\n' "$3" "$RL_NET"
}

# relay_ruleset PORT PEER_PORT TCP_PORTS - nftables rules: UDP PORT goes on
# to the Pi's WireGuard (PEER_PORT), the TCP ports to the same ports on the
# Pi, all through the tunnel. The relay's tunnel address becomes the
# sender, so the Pi's answers come back the same way.
relay_ruleset() {
  cat <<EOF
# Managed by rpi-setup (tasks/relay.sh); loaded when the tunnel comes up.
table ip rpi_relay
delete table ip rpi_relay
table ip rpi_relay {
  chain prerouting {
    type nat hook prerouting priority dstnat; policy accept;
    iifname != "$RL_IFACE" udp dport $1 dnat to $RL_NET.2:$2 comment "WireGuard of the phones and laptops"
EOF
  [[ -z "$3" ]] ||
    printf '    iifname != "%s" tcp dport { %s } dnat to %s.2 comment "RELAY_TCP_PORTS"\n' "$RL_IFACE" "${3// /, }" "$RL_NET"
  cat <<EOF
  }
  chain postrouting {
    type nat hook postrouting priority srcnat; policy accept;
    oifname "$RL_IFACE" masquerade
  }
}
EOF
}
