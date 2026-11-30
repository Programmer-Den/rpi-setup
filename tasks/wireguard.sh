#!/usr/bin/env bash
# Task: wireguard - a WireGuard VPN server on the Pi: phones and laptops reach
# the Pi, and the web pages it serves, through an encrypted tunnel, with only
# one UDP port forwarded on the router. Its peers come from WIREGUARD_PEERS
# and, optionally, from an app in the LAN that manages them
# (WIREGUARD_PEERS_URL), fetched every minute. Where the router cannot take
# incoming connections, the Pi dials a relay (the relay task on a machine
# with a public address, WIREGUARD_RELAY) that passes them on.
# Settings: WIREGUARD_* in config/rpi-setup.env (names in config/tasks/wireguard.env).
set -euo pipefail

TASKS+=("wireguard|WireGuard VPN: phones and laptops reach the Pi through one UDP port")

WG_IFACE=rpi-wg
WG_DIR=/etc/wireguard
WG_SYNC_SCRIPT=/usr/local/sbin/rpi-setup-wireguard-sync
WG_SYNC_UNIT=rpi-setup-wireguard-sync
# The tunnel to the relay (tasks/relay.sh): the relay is .1, the Pi .2.
WG_RELAY_IFACE=rpi-wg-relay
WG_RELAY_NET=10.87.0
# Fits in every network, also inside another tunnel (a relay) and on mobile
# networks; the apps' configurations use the same.
WG_MTU=1280

run_wireguard() {
  : "${WIREGUARD_PORT:=51820}" "${WIREGUARD_ADDRESS:=10.86.0.1/24}"
  require_port WIREGUARD_PORT
  wireguard_cidr "$WIREGUARD_ADDRESS" >/dev/null ||
    die "WIREGUARD_ADDRESS must be the Pi's address in the tunnel with the network's size, an IPv4 address with /16 to /29, such as 10.86.0.1/24 (got '$WIREGUARD_ADDRESS')"
  local static routes endpoint="" url="${WIREGUARD_PEERS_URL:-}" fp="" token=""
  static="$(wireguard_static_peers "${WIREGUARD_PEERS:-}" "$WIREGUARD_ADDRESS")" || exit 1
  routes="$(wireguard_routes "${WIREGUARD_ROUTES:-}" "$WIREGUARD_ADDRESS")" ||
    die "WIREGUARD_ROUTES must be IPv4 networks such as 10.86.0.0/24 or 192.168.1.20/32, separated by spaces or commas (got '${WIREGUARD_ROUTES:-}')"
  if [[ -n "${WIREGUARD_ENDPOINT:-}" ]]; then
    endpoint="$(wireguard_endpoint "$WIREGUARD_ENDPOINT" "$WIREGUARD_PORT")" ||
      die "WIREGUARD_ENDPOINT must be the name or IPv4 address the phones and laptops dial, with an optional :port, such as home.example.org or home.example.org:51820 (got '$WIREGUARD_ENDPOINT')"
  fi
  local relay="" relay_key="${WIREGUARD_RELAY_KEY:-}"
  if [[ -n "${WIREGUARD_RELAY:-}" ]]; then
    relay="$(wireguard_endpoint "$WIREGUARD_RELAY" 51821)" ||
      die "WIREGUARD_RELAY must be the relay's name or IPv4 address with an optional :port (its RELAY_TUNNEL_PORT, default 51821), such as relay.example.org (got '$WIREGUARD_RELAY')"
    [[ -z "$relay_key" ]] || wireguard_key_ok "$relay_key" ||
      die "WIREGUARD_RELAY_KEY must be the relay's public key, which the relay task prints at its end (got '$relay_key')"
  fi
  if [[ -n "$url" ]]; then
    wireguard_url_ok "$url" ||
      die "WIREGUARD_PEERS_URL must be an https:// address in the LAN, such as https://192.168.1.30:8443/api/peers (got '$url')"
    [[ -n "$endpoint" ]] ||
      die 'Set WIREGUARD_ENDPOINT to the public name of your router (or the relay), such as home.example.org: the app at WIREGUARD_PEERS_URL puts it into the configurations it makes'
    if [[ -n "${WIREGUARD_PEERS_FINGERPRINT:-}" ]]; then
      fp="$(wireguard_fingerprint_norm "$WIREGUARD_PEERS_FINGERPRINT")" ||
        die "WIREGUARD_PEERS_FINGERPRINT must be the SHA-256 fingerprint of the app's certificate, 64 hex digits with or without colons (got '$WIREGUARD_PEERS_FINGERPRINT')"
    fi
    token="${WIREGUARD_PEERS_TOKEN:-}"
    [[ -z "$token" || "$token" =~ ^[A-Za-z0-9._~+/=-]{16,200}$ ]] ||
      die 'WIREGUARD_PEERS_TOKEN must be 16 to 200 letters, digits and ._~+/=- (or empty to generate one)'
  fi

  have wg || apt_install wireguard-tools
  if [[ -n "$url" ]]; then
    have curl || apt_install curl
    have openssl || apt_install openssl
    if [[ -z "$token" ]] && ! token="$(load_secret wireguard WIREGUARD_PEERS_TOKEN)"; then
      new_secret token wireguard WIREGUARD_PEERS_TOKEN 'token for the app at WIREGUARD_PEERS_URL' 40
    fi
  fi

  install -m 0700 -d "$WG_DIR"
  if [[ -n "$relay" && -z "$relay_key" ]]; then
    # The relay needs the Pi's key first (RELAY_PEER_KEY), and the Pi the
    # relay's: make the Pi's now and stop until the relay's is set.
    [[ -s "$WG_DIR/$WG_RELAY_IFACE.key" ]] || (umask 077 && wg genkey >"$WG_DIR/$WG_RELAY_IFACE.key")
    say "The Pi's key for the relay: $(wg pubkey <"$WG_DIR/$WG_RELAY_IFACE.key")"
    die "Set RELAY_PEER_KEY on the relay to the key above and run its relay task, then set WIREGUARD_RELAY_KEY here to the key the relay prints and run this task again"
  fi
  local key="$WG_DIR/$WG_IFACE.key" pub pin=""
  if [[ ! -s "$key" ]]; then
    (umask 077 && wg genkey >"$key")
    say "Made the Pi's WireGuard key ($key)"
  fi
  pub="$(wg pubkey <"$key")"
  if [[ -n "$url" ]]; then
    wireguard_peers_cert "$WG_DIR/$WG_IFACE-peers.pem" "$url" "$fp" || true
    pin="$(wireguard_pin "$WG_DIR/$WG_IFACE-peers.pem")" || die "Could not read the pinned certificate $WG_DIR/$WG_IFACE-peers.pem"
  fi

  install -m 0755 -d "$(dirname "$WG_SYNC_SCRIPT")"
  wireguard_script "$WIREGUARD_ADDRESS" "$WIREGUARD_PORT" "$static" "$url" "$token" "$pin" "$pub" "$endpoint" "$routes" |
    write_if_changed "$WG_SYNC_SCRIPT" 0700 || true

  # The interface itself (address, port, key): a change needs a restart,
  # new peers do not (the script hands them over with "wg syncconf").
  local changed=0
  wireguard_interface "$WIREGUARD_ADDRESS" "$WIREGUARD_PORT" | write_if_changed "$WG_DIR/$WG_IFACE.interface" 0600 && changed=1
  "$WG_SYNC_SCRIPT" --no-apply ||
    warn "Could not fetch the peers from $url yet; the timer tries again every minute"
  [[ -s "$WG_DIR/$WG_IFACE.conf" ]] || die "No $WG_DIR/$WG_IFACE.conf was written; run $WG_SYNC_SCRIPT to see why"
  if [[ $changed -eq 1 ]] || ! systemctl is-active --quiet "wg-quick@$WG_IFACE"; then
    systemctl enable "wg-quick@$WG_IFACE" >/dev/null 2>&1 || true
    systemctl restart "wg-quick@$WG_IFACE" ||
      die "WireGuard did not start; see: journalctl -u wg-quick@$WG_IFACE"
  else
    "$WG_SYNC_SCRIPT" --apply-only || die "Could not hand the peers to WireGuard; see: wg show $WG_IFACE"
  fi
  systemctl enable "wg-quick@$WG_IFACE" >/dev/null 2>&1

  if [[ -n "$url" ]]; then
    wireguard_units | write_if_changed "/etc/systemd/system/$WG_SYNC_UNIT.service" 0644 && changed=2
    wireguard_timer | write_if_changed "/etc/systemd/system/$WG_SYNC_UNIT.timer" 0644 && changed=2
    if [[ $changed -eq 2 ]]; then
      systemctl daemon-reload
      systemctl restart "$WG_SYNC_UNIT.timer" 2>/dev/null || true
    fi
    systemctl enable --now "$WG_SYNC_UNIT.timer" >/dev/null
    say "Fetching the peers from $url every minute"
    info "Give the app the token, so it answers: WIREGUARD_PEERS_TOKEN in /var/lib/rpi-setup/secrets/wireguard.env (or your own setting)"
  elif [[ -f "/etc/systemd/system/$WG_SYNC_UNIT.timer" ]]; then
    systemctl disable --now "$WG_SYNC_UNIT.timer" >/dev/null 2>&1 || true
    rm -f "/etc/systemd/system/$WG_SYNC_UNIT.timer" "/etc/systemd/system/$WG_SYNC_UNIT.service"
    systemctl daemon-reload
  fi

  wireguard_relay "$relay" "$relay_key"

  local n
  n="$(grep -c '^\[Peer\]' "$WG_DIR/$WG_IFACE.conf" || true)"
  say "WireGuard runs on UDP port $WIREGUARD_PORT, the Pi is ${WIREGUARD_ADDRESS%/*} in the tunnel, with $n peer(s)"
  say "The Pi's public key: $pub"
  if [[ -n "$relay" ]]; then
    info "Phones and laptops send ${routes} through the tunnel, by way of the relay ${relay%:*}."
  else
    info "The router must forward UDP $WIREGUARD_PORT to this Pi. Phones and laptops send ${routes} through the tunnel."
  fi
}

# wireguard_relay ENDPOINT KEY - the tunnel the Pi keeps open to the relay
# at ENDPOINT (public key KEY), through which the relay passes the phones'
# and laptops' packets on; with ENDPOINT empty, a tunnel from an earlier run
# is taken down.
wireguard_relay() {
  local conf="$WG_DIR/$WG_RELAY_IFACE.conf" key="$WG_DIR/$WG_RELAY_IFACE.key"
  if [[ -z "$1" ]]; then
    if [[ -f "$conf" ]]; then
      systemctl disable --now "wg-quick@$WG_RELAY_IFACE" >/dev/null 2>&1 || true
      rm -f "$conf"
      say 'The tunnel to the relay is off (WIREGUARD_RELAY is empty)'
    fi
    return 0
  fi
  if [[ ! -s "$key" ]]; then
    (umask 077 && wg genkey >"$key")
  fi
  if wireguard_relay_conf "$1" "$2" "$(cat "$key")" | write_if_changed "$conf" 0600 ||
    ! systemctl is-active --quiet "wg-quick@$WG_RELAY_IFACE"; then
    systemctl enable "wg-quick@$WG_RELAY_IFACE" >/dev/null 2>&1 || true
    systemctl restart "wg-quick@$WG_RELAY_IFACE" ||
      die "The tunnel to the relay did not start; see: journalctl -u wg-quick@$WG_RELAY_IFACE"
  fi
  say "Tunnel to the relay $1 is up; the Pi's key for the relay (its RELAY_PEER_KEY): $(wg pubkey <"$key")"
}

# wireguard_relay_conf ENDPOINT KEY PRIVATE - the configuration of the
# tunnel to the relay. It carries the phones' tunnels inside it, so it is
# larger than theirs (MTU 1280 + 80 bytes of WireGuard); the keepalive holds
# the router's mapping open so the relay can always reach the Pi.
wireguard_relay_conf() {
  printf '[Interface]\nAddress = %s.2/30\nPrivateKey = %s\nMTU = 1420\n\n' "$WG_RELAY_NET" "$3"
  printf '[Peer]\nPublicKey = %s\nEndpoint = %s\nAllowedIPs = %s.1/32\nPersistentKeepalive = 25\n' "$2" "$1" "$WG_RELAY_NET"
}

# --- wireguard helpers (unit tested in ci/test-task-wireguard.sh) ------------

# IPv4 address $1 as a number; false if it is not one.
wireguard_ip_int() {
  valid_ipv4 "$1" || return 1
  local a b c d
  IFS=. read -r a b c d <<<"$1"
  printf '%s\n' "$(( (a << 24) | (b << 16) | (c << 8) | d ))"
}

# The number $1 as a dotted IPv4 address.
wireguard_int_ip() {
  printf '%d.%d.%d.%d\n' $(( ($1 >> 24) & 255 )) $(( ($1 >> 16) & 255 )) $(( ($1 >> 8) & 255 )) $(( $1 & 255 ))
}

# wireguard_cidr ADDR/PREFIX - print "network/prefix" of the Pi's tunnel
# address (prefix 16 to 29); false if it is not one or it is the network's
# first or last address.
wireguard_cidr() {
  local ip="${1%/*}" prefix="${1#*/}" n mask net
  [[ "$1" == */* && "$prefix" =~ ^[0-9]{2}$ ]] && (( 10#$prefix >= 16 && 10#$prefix <= 29 )) || return 1
  prefix=$((10#$prefix))
  n="$(wireguard_ip_int "$ip")" || return 1
  mask=$(( (0xffffffff << (32 - prefix)) & 0xffffffff ))
  net=$(( n & mask ))
  (( n != net && n != (net | (~mask & 0xffffffff)) )) || return 1
  printf '%s/%s\n' "$(wireguard_int_ip "$net")" "$prefix"
}

# wireguard_peer_ip IP PI_ADDR/PREFIX - print IP (an optional /32 dropped)
# when it is a host address of the Pi's tunnel network other than the Pi's
# own; false otherwise.
wireguard_peer_ip() {
  local ip="${1%/32}" pi="${2%/*}" prefix="${2#*/}" n p mask net
  n="$(wireguard_ip_int "$ip")" || return 1
  p="$(wireguard_ip_int "$pi")" || return 1
  mask=$(( (0xffffffff << (32 - prefix)) & 0xffffffff ))
  net=$(( p & mask ))
  (( (n & mask) == net && n != p && n != net && n != (net | (~mask & 0xffffffff)) )) || return 1
  printf '%s\n' "$ip"
}

# True if $1 is a WireGuard key: 32 bytes in base64.
wireguard_key_ok() {
  [[ "$1" =~ ^[A-Za-z0-9+/]{42}[AEIMQUYcgkosw048]=$ ]]
}

# wireguard_static_peers SETTING PI_ADDR - the peers of WIREGUARD_PEERS
# ("address=public-key" entries, separated by spaces or commas) as
# "public-key address" lines. Dies naming the bad entry.
wireguard_static_peers() {
  local entry ip key out="" seen=" "
  for entry in ${1//,/ }; do
    ip="${entry%%=*}"
    key="${entry#*=}"
    if [[ "$entry" != *=* ]] || ! wireguard_key_ok "$key" || ! ip="$(wireguard_peer_ip "$ip" "$2")"; then
      die "WIREGUARD_PEERS entries must be address=public-key, the address in the tunnel network of WIREGUARD_ADDRESS ($2) but not the Pi's own, such as 10.86.0.2=<key from wg pubkey> (got '$entry')"
    fi
    [[ "$seen" != *" $ip "* && "$seen" != *" $key "* ]] ||
      die "WIREGUARD_PEERS lists $ip or its key twice"
    seen+="$ip $key "
    out+="$key $ip"$'\n'
  done
  printf '%s' "$out"
}

# wireguard_routes SETTING PI_ADDR - the networks the phones and laptops
# send through the tunnel, as "a/n, b/m": SETTING, or by default the tunnel
# network and the Pi's own LAN address (so its pages answer as at home).
wireguard_routes() {
  local r ip prefix out="" lan
  if [[ -z "$1" ]]; then
    out="$(wireguard_cidr "$2")"
    if lan="$(pi_ip)" && valid_ipv4 "$lan"; then out+=", $lan/32"; fi
    printf '%s\n' "$out"
    return 0
  fi
  for r in ${1//,/ }; do
    ip="${r%/*}" prefix="${r#*/}"
    [[ "$r" == */* && "$prefix" =~ ^[0-9]{1,2}$ ]] && (( 10#$prefix <= 32 )) && valid_ipv4 "$ip" || return 1
    out+="${out:+, }$ip/$((10#$prefix))"
  done
  [[ -n "$out" ]] || return 1
  printf '%s\n' "$out"
}

# wireguard_endpoint SETTING PORT - "host:port" the phones and laptops dial:
# SETTING's host (a DNS name or an IPv4 address) with its port, else PORT.
wireguard_endpoint() {
  local host="$1" port="$2"
  if [[ "$1" == *:* ]]; then
    host="${1%:*}" port="${1##*:}"
    [[ "$port" =~ ^[0-9]{1,5}$ ]] && (( 10#$port >= 1 && 10#$port <= 65535 )) || return 1
    port=$((10#$port))
  fi
  valid_ipv4 "$host" || [[ ${#host} -le 253 && "$host" =~ ^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}$ ]] || return 1
  printf '%s:%s\n' "${host,,}" "$port"
}

# True if $1 is an https:// URL of a host name or IPv4 address, with an
# optional port and path, and nothing a shell or curl would read otherwise.
wireguard_url_ok() {
  [[ "$1" =~ ^https://[A-Za-z0-9]([A-Za-z0-9.-]{0,251}[A-Za-z0-9])?(:[0-9]{1,5})?(/[A-Za-z0-9._~/%-]*)?$ ]]
}

# Print SHA-256 fingerprint $1 as 64 lowercase hex digits (colons, spaces and
# an "sha256 Fingerprint=" prefix as openssl prints it are dropped); false if
# it is not one.
wireguard_fingerprint_norm() {
  local f="${1#*=}"
  f="${f//[: ]/}"
  f="${f,,}"
  [[ "$f" =~ ^[0-9a-f]{64}$ ]] || return 1
  printf '%s\n' "$f"
}

# SHA-256 fingerprint of PEM certificate file $1, normalized.
wireguard_fingerprint_of() {
  local out
  out="$(openssl x509 -noout -fingerprint -sha256 -in "$1" 2>/dev/null)" || return 1
  wireguard_fingerprint_norm "$out"
}

# curl's pin of PEM certificate file $1's public key: the base64 SHA-256 of
# its DER form, as --pinnedpubkey sha256//<pin> takes it.
wireguard_pin() {
  local pin
  pin="$(openssl x509 -in "$1" -pubkey -noout 2>/dev/null | openssl pkey -pubin -outform der 2>/dev/null |
    openssl dgst -sha256 -binary | base64)" || return 1
  [[ "$pin" =~ ^[A-Za-z0-9+/]{43}=$ ]] || return 1
  printf '%s\n' "$pin"
}

# wireguard_peers_cert FILE URL FINGERPRINT - pin the certificate of the app
# at URL in FILE. Kept when it exists and matches FINGERPRINT (or that is
# empty); otherwise fetched and, with FINGERPRINT, only accepted when it
# matches. Without it the first one seen is trusted and its fingerprint
# printed to compare. Returns 0 when FILE changed.
wireguard_peers_cert() {
  local file="$1" url="$2" want="$3" hostport host port have_fp="" tmp got
  if [[ -s "$file" ]]; then
    have_fp="$(wireguard_fingerprint_of "$file")" || have_fp=""
    if [[ -n "$have_fp" && ( -z "$want" || "$have_fp" == "$want" ) ]]; then
      return 1
    fi
  fi
  hostport="${url#https://}"
  hostport="${hostport%%/*}"
  host="${hostport%:*}"
  port=443
  [[ "$hostport" != *:* ]] || port="${hostport##*:}"
  tmp="$(mktemp)"
  if ! timeout 15 openssl s_client -connect "$host:$port" </dev/null 2>/dev/null | openssl x509 -outform PEM >"$tmp" 2>/dev/null ||
    ! got="$(wireguard_fingerprint_of "$tmp")"; then
    rm -f "$tmp"
    die "Could not read the certificate of the app at $host:$port (WIREGUARD_PEERS_URL). Check that it runs there and lets this Pi in"
  fi
  if [[ -n "$want" && "$got" != "$want" ]]; then
    rm -f "$tmp"
    die "The app at $host:$port shows a certificate with the fingerprint $got, but WIREGUARD_PEERS_FINGERPRINT is $want"
  fi
  install -m 0644 "$tmp" "$file"
  rm -f "$tmp"
  if [[ -n "$want" ]]; then
    say "Pinned the app's certificate ($got, as in WIREGUARD_PEERS_FINGERPRINT)"
  else
    warn "Pinned the certificate the app at $host:$port shows now, SHA-256 $got"
    warn 'Compare it on the app'"'"'s machine (openssl x509 -noout -fingerprint -sha256 -in <its certificate>) and put it into WIREGUARD_PEERS_FINGERPRINT'
  fi
  return 0
}

# wireguard_interface ADDR PORT - the [Interface] part of the configuration
# (the private key is added by the script, which reads it from its file).
wireguard_interface() {
  printf '[Interface]\nAddress = %s\nListenPort = %s\nMTU = %s\n' "$1" "$2" "$WG_MTU"
}

wireguard_units() {
  printf '%s\n' \
    '[Unit]' \
    'Description=Fetch the WireGuard peers (rpi-setup, tasks/wireguard.sh)' \
    'After=network-online.target' \
    'Wants=network-online.target' \
    '' \
    '[Service]' \
    'Type=oneshot' \
    "ExecStart=$WG_SYNC_SCRIPT"
}

wireguard_timer() {
  printf '%s\n' \
    '[Unit]' \
    'Description=Fetch the WireGuard peers every minute' \
    '' \
    '[Timer]' \
    'OnBootSec=30s' \
    'OnUnitActiveSec=1min' \
    'AccuracySec=5s' \
    '' \
    '[Install]' \
    'WantedBy=timers.target'
}

# Print the standalone peer script: its settings, then the wireguard_run_*
# functions below (so the unit tests exercise the very code the timer runs).
wireguard_script() {
  printf '#!/usr/bin/env bash\n'
  printf '# Written by rpi-setup (tasks/wireguard.sh): writes the WireGuard configuration\n'
  printf '# with its peers and hands them to WireGuard. Change the WIREGUARD_* settings\n'
  printf '# and re-run "sudo bash setup.sh wireguard" instead of editing this file.\n'
  printf 'set -euo pipefail\n'
  printf 'WG_IFACE=%q\nWG_DIR=%q\nWG_MTU=%q\n' "$WG_IFACE" "$WG_DIR" "$WG_MTU"
  printf 'WG_ADDRESS=%q\nWG_PORT=%q\nWG_STATIC=%q\n' "$1" "$2" "$3"
  printf 'WG_URL=%q\nWG_TOKEN=%q\nWG_PIN=%q\n' "$4" "$5" "$6"
  printf 'WG_PUBLIC_KEY=%q\nWG_ENDPOINT=%q\nWG_ROUTES=%q\n' "$7" "$8" "$9"
  declare -f valid_ipv4 wireguard_ip_int wireguard_peer_ip wireguard_key_ok wireguard_interface \
    wireguard_run_fetch wireguard_run_peers wireguard_run_conf wireguard_run_apply wireguard_run
  printf 'wireguard_run "$@"\n'
}

# --- Code of the peer script (uses only WG_* variables, plain tools and the
# helpers named in wireguard_script) -------------------------------------------

# The peer list the app at WG_URL answers, asked with the token, over HTTPS
# with the pinned public key only. The Pi tells it its public key, the
# address the phones and laptops dial, its own tunnel address and what they
# send through the tunnel, so the app can make their configurations.
wireguard_run_fetch() {
  {
    printf 'header = "Authorization: Bearer %s"\n' "$WG_TOKEN"
    printf 'header = "X-WireGuard-Public-Key: %s"\n' "$WG_PUBLIC_KEY"
    printf 'header = "X-WireGuard-Endpoint: %s"\n' "$WG_ENDPOINT"
    printf 'header = "X-WireGuard-Address: %s"\n' "$WG_ADDRESS"
    printf 'header = "X-WireGuard-Routes: %s"\n' "$WG_ROUTES"
  } | curl -fsS --noproxy '*' --connect-timeout 5 --max-time 20 --max-filesize 1000000 \
    --insecure --pinnedpubkey "sha256//$WG_PIN" -K - "$WG_URL"
}

# Read a peer list ("public-key address" per line, # comments and empty
# lines allowed) and print it as "public-key address" lines. False, naming
# the line, when one is not a peer of this tunnel or a key or address comes
# twice: then nothing of the list is used.
wireguard_run_peers() {
  local line key ip extra seen=" " n=0
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    [[ -n "${line//[[:space:]]/}" && "$line" != \#* ]] || continue
    read -r key ip extra <<<"$line"
    if [[ -n "$extra" ]] || ! wireguard_key_ok "$key" || ! ip="$(wireguard_peer_ip "$ip" "$WG_ADDRESS")" ||
      [[ "$seen" == *" $key "* || "$seen" == *" $ip "* ]]; then
      echo "Not a peer of this tunnel, or one that came twice: '$line'" >&2
      return 1
    fi
    seen+="$key $ip "
    n=$((n + 1))
    (( n <= 4096 )) || { echo 'More than 4096 peers' >&2; return 1; }
    printf '%s %s\n' "$key" "$ip"
  done
}

# Print the whole configuration: the interface with the private key in
# WG_DIR, then one [Peer] per "public-key address" line on stdin.
wireguard_run_conf() {
  local key ip
  wireguard_interface "$WG_ADDRESS" "$WG_PORT"
  printf 'PrivateKey = %s\n' "$(cat "$WG_DIR/$WG_IFACE.key")"
  while read -r key ip; do
    [[ -n "$key" ]] || continue
    printf '\n[Peer]\nPublicKey = %s\nAllowedIPs = %s/32\n' "$key" "$ip"
  done
}

# Hand the configuration's peers to the running interface; nothing to do
# while it is down (wg-quick reads the file when it starts).
wireguard_run_apply() {
  ip link show "$WG_IFACE" >/dev/null 2>&1 || return 0
  wg syncconf "$WG_IFACE" <(wg-quick strip "$WG_IFACE")
}

# wireguard_run [--no-apply|--apply-only] - write WG_DIR/WG_IFACE.conf with
# the peers of WIREGUARD_PEERS and those the app lists (the last list it
# gave is kept while it does not answer) and hand them to WireGuard.
wireguard_run() {
  local conf="$WG_DIR/$WG_IFACE.conf" list="$WG_DIR/$WG_IFACE.peers" body peers tmp
  if [[ "${1:-}" == --apply-only ]]; then
    wireguard_run_apply
    return
  fi
  local rc=0
  if [[ -n "$WG_URL" ]]; then
    if body="$(wireguard_run_fetch)" && peers="$(wireguard_run_peers <<<"$body")"; then
      if [[ ! -f "$list" ]] || [[ "$(cat "$list")" != "$peers" ]]; then
        (umask 077 && printf '%s\n' "$peers" >"$list.new" && mv -f "$list.new" "$list")
      fi
    else
      echo "Could not fetch the peers from $WG_URL; keeping the last list" >&2
      rc=1
    fi
  fi
  tmp="$(mktemp "$WG_DIR/.$WG_IFACE.XXXXXX")"
  {
    printf '%s' "$WG_STATIC"
    if [[ -n "$WG_URL" && -f "$list" ]]; then
      # Peers of WIREGUARD_PEERS win over the app's with the same key or address.
      local key ip
      while read -r key ip; do
        [[ -n "$key" && "$WG_STATIC" != *"$key "* && "$WG_STATIC" != *" $ip"$'\n'* ]] || continue
        printf '%s %s\n' "$key" "$ip"
      done <"$list"
    fi
  } | wireguard_run_conf >"$tmp"
  chmod 0600 "$tmp"
  if [[ -f "$conf" ]] && cmp -s "$tmp" "$conf"; then
    rm -f "$tmp"
    return "$rc"
  fi
  mv -f "$tmp" "$conf"
  [[ "${1:-}" == --no-apply ]] || wireguard_run_apply
  return "$rc"
}
