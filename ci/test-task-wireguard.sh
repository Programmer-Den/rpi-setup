#!/usr/bin/env bash
# test-task-wireguard.sh - unit tests for tasks/wireguard.sh: the settings it
# checks before anything changes, the peer list it accepts from the app, the
# configuration it writes and the script the timer runs.
# Everything runs in temporary folders; nothing on the system is touched.
#
# Run: bash ci/test-task-wireguard.sh
set -euo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/test-helpers.sh"
. "$ROOT/lib/common.sh"
TASKS=()
. "$ROOT/tasks/wireguard.sh"

assert_contains "wireguard registers its task" "wireguard|" "${TASKS[*]}"

k1="$(printf 'a%.0s' {1..42})A="
k2="$(printf 'b%.0s' {1..42})E="
k3="$(printf 'c%.0s' {1..42})w="

# --- wireguard_cidr / wireguard_peer_ip ----------------------------------------------
assert_eq "cidr: the network of the Pi's address" "10.86.0.0/24" "$(wireguard_cidr 10.86.0.1/24)"
assert_eq "cidr: a /16" "10.86.0.0/16" "$(wireguard_cidr 10.86.3.7/16)"
assert_eq "cidr: a /29" "192.168.77.8/29" "$(wireguard_cidr 192.168.77.9/29)"
for bad in '' 10.86.0.1 10.86.0.0/24 10.86.0.255/24 10.86.0.1/8 10.86.0.1/30 10.86.0.1/x 10.86.0.256/24 'fd00::1/64'; do
  assert_fails "cidr: '$bad' refused" wireguard_cidr "$bad"
done
assert_eq "peer ip: in the network" "10.86.0.2" "$(wireguard_peer_ip 10.86.0.2 10.86.0.1/24)"
assert_eq "peer ip: /32 dropped" "10.86.0.200" "$(wireguard_peer_ip 10.86.0.200/32 10.86.0.1/24)"
for bad in 10.86.0.1 10.86.0.0 10.86.0.255 10.86.1.2 192.168.1.2 10.86.0.2/24 x; do
  assert_fails "peer ip: '$bad' refused" wireguard_peer_ip "$bad" 10.86.0.1/24
done

# --- wireguard_key_ok / wireguard_static_peers ----------------------------------------
assert_ok "key: a real key" wireguard_key_ok "$(wg genkey 2>/dev/null || echo "$k1")"
for bad in '' "${k1%=}" "${k1}=" "$(printf 'a%.0s' {1..42})B=" "x$k1" 'not a key'; do
  assert_fails "key: '$bad' refused" wireguard_key_ok "$bad"
done
assert_eq "static peers: address=key entries" "$k1 10.86.0.2"$'\n'"$k2 10.86.0.3" \
  "$(wireguard_static_peers "10.86.0.2=$k1, 10.86.0.3=$k2" 10.86.0.1/24)"
assert_eq "static peers: none" "" "$(wireguard_static_peers "" 10.86.0.1/24)"
for bad in "$k1" "10.86.0.2" "10.86.0.1=$k1" "10.86.1.2=$k1" "10.86.0.2=x" "10.86.0.2=$k1 10.86.0.2=$k2" "10.86.0.2=$k1 10.86.0.3=$k1"; do
  assert_fails "static peers: '$bad' refused" wireguard_static_peers "$bad" 10.86.0.1/24
done

# --- wireguard_routes / wireguard_endpoint / wireguard_url_ok --------------------------
pi_ip() { echo 192.168.1.20; }
assert_eq "routes: default is the tunnel and the Pi's LAN address" "10.86.0.0/24, 192.168.1.20/32" "$(wireguard_routes "" 10.86.0.1/24)"
assert_eq "routes: from the setting" "10.86.0.0/24, 192.168.1.0/24" "$(wireguard_routes "10.86.0.0/24 192.168.1.0/24" 10.86.0.1/24)"
assert_eq "routes: commas too" "0.0.0.0/0" "$(wireguard_routes "0.0.0.0/0," 10.86.0.1/24)"
pi_ip() { return 1; }
assert_eq "routes: only the tunnel without a LAN address" "10.86.0.0/24" "$(wireguard_routes "" 10.86.0.1/24)"
for bad in 10.0.0.1 10.0.0.0/33 'a/24' '10.0.0.0/24;x'; do
  assert_fails "routes: '$bad' refused" wireguard_routes "$bad" 10.86.0.1/24
done
assert_eq "endpoint: the port added" "home.example.org:51820" "$(wireguard_endpoint Home.Example.org 51820)"
assert_eq "endpoint: its own port" "relay.example.org:443" "$(wireguard_endpoint relay.example.org:443 51820)"
assert_eq "endpoint: an address" "203.0.113.9:51820" "$(wireguard_endpoint 203.0.113.9 51820)"
for bad in home home.example.org:0 home.example.org:65536 'home.example.org:x' 'https://home.example.org' 'a b.org'; do
  assert_fails "endpoint: '$bad' refused" wireguard_endpoint "$bad" 51820
done
assert_ok "url: address, port and path" wireguard_url_ok https://192.168.1.30:8443/api/vpn/peers
assert_ok "url: name only" wireguard_url_ok https://app.lan
# shellcheck disable=SC2016 # a literal $(id) in the URL
for bad in http://192.168.1.30/x 'https://a.lan/x?y=1' 'https://a.lan/$(id)' 'https://a.lan/ x' 'https://user@a.lan/'; do
  assert_fails "url: '$bad' refused" wireguard_url_ok "$bad"
done

# --- wireguard_fingerprint_norm / wireguard_pin ----------------------------------------
hex="ab01$(printf '%060d' 0)"
assert_eq "fingerprint: as openssl prints it" "$hex" "$(wireguard_fingerprint_norm "sha256 Fingerprint=$(sed 's/../&:/g; s/:$//' <<<"${hex^^}")")"
assert_fails "fingerprint: too short refused" wireguard_fingerprint_norm abc
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout "$TMP/key.pem" \
  -out "$TMP/cert.pem" -subj /CN=app -days 2 2>/dev/null
want="$(openssl pkey -in "$TMP/key.pem" -pubout -outform der 2>/dev/null | openssl dgst -sha256 -binary | base64)"
assert_eq "pin: the certificate's public key" "$want" "$(wireguard_pin "$TMP/cert.pem")"
assert_eq "pin: the fingerprint of the file" "$(openssl x509 -noout -fingerprint -sha256 -in "$TMP/cert.pem" | sed 's/.*=//; s/://g' | tr 'A-F' 'a-f')" \
  "$(wireguard_fingerprint_of "$TMP/cert.pem")"
assert_fails "pin: not a certificate" wireguard_pin "$TMP/key.pem"
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout "$TMP/key2.pem" \
  -out "$TMP/cert2.pem" -subj /CN=app -days 2 2>/dev/null
assert_fails "peers cert: kept when it matches (nothing changed)" wireguard_peers_cert "$TMP/cert.pem" https://127.0.0.1:1/ ""
assert_fails "peers cert: kept when it matches the fingerprint" wireguard_peers_cert "$TMP/cert.pem" https://127.0.0.1:1/ \
  "$(wireguard_fingerprint_of "$TMP/cert.pem")"
out="$( (wireguard_peers_cert "$TMP/cert.pem" https://127.0.0.1:1/ "$(wireguard_fingerprint_of "$TMP/cert2.pem")") 2>&1 || true)"
assert_contains "peers cert: a new fingerprint fetches the certificate" "Could not read the certificate of the app at 127.0.0.1:1" "$out"

# --- the peer script ------------------------------------------------------------------
script="$(wireguard_script 10.86.0.1/24 51820 "$k3 10.86.0.9"$'\n' https://192.168.1.30:8443/api/vpn/peers \
  'tok en' "$want" "$k1" home.example.org:51820 '10.86.0.0/24, 192.168.1.20/32')"
assert_ok "script: valid bash" bash -n <(printf '%s\n' "$script")
assert_contains "script: the token, quoted" "WG_TOKEN=tok\\ en" "$script"
assert_contains "script: runs wireguard_run" $'\nwireguard_run "$@"' "$script"
if command -v shellcheck >/dev/null 2>&1; then
  assert_ok "script: shellcheck" shellcheck -s bash <(printf '%s\n' "$script")
else
  skip "script: shellcheck is not installed"
fi

run_script() {
  (
    WG_IFACE=rpi-wg WG_DIR="$TMP/wg" WG_ADDRESS=10.86.0.1/24 WG_PORT=51820 WG_STATIC="$k3 10.86.0.9"$'\n'
    WG_URL=https://192.168.1.30:8443/api/vpn/peers WG_TOKEN=tok WG_PIN="$want" WG_PUBLIC_KEY="$k1"
    WG_ENDPOINT=home.example.org:51820 WG_ROUTES=10.86.0.0/24
    wireguard_run_fetch() { [[ -f "$TMP/answer" ]] || return 22; cat "$TMP/answer"; }
    wireguard_run_apply() { echo applied >>"$TMP/applied"; }
    wireguard_run "$@"
  )
}
mkdir -p "$TMP/wg" && echo PRIVATE >"$TMP/wg/rpi-wg.key"
printf '# peers\n%s 10.86.0.2\n\n%s 10.86.0.3/32\r\n%s 10.86.0.4\n' "$k1" "$k2" "$k3" >"$TMP/answer"
assert_ok "run: writes the configuration" run_script
conf="$(cat "$TMP/wg/rpi-wg.conf")"
assert_contains "run: the interface" $'[Interface]\nAddress = 10.86.0.1/24\nListenPort = 51820\nMTU = 1280\nPrivateKey = PRIVATE' "$conf"
assert_contains "run: the static peer" $'[Peer]\nPublicKey = '"$k3"$'\nAllowedIPs = 10.86.0.9/32' "$conf"
assert_contains "run: the app's peers" $'[Peer]\nPublicKey = '"$k1"$'\nAllowedIPs = 10.86.0.2/32' "$conf"
assert_contains "run: a /32 and a CRLF line" $'[Peer]\nPublicKey = '"$k2"$'\nAllowedIPs = 10.86.0.3/32' "$conf"
assert_eq "run: the static peer wins over the app's with the same key" 1 "$(grep -c "$k3" <<<"$conf")"
assert_eq "run: the configuration is root-only" 600 "$(stat -c %a "$TMP/wg/rpi-wg.conf")"
assert_eq "run: handed to WireGuard once" 1 "$(wc -l <"$TMP/applied")"
assert_ok "run: again without a change" run_script
assert_eq "run: nothing handed over without a change" 1 "$(wc -l <"$TMP/applied")"

printf '%s 10.86.0.2\n%s 10.86.0.2\n' "$k1" "$k2" >"$TMP/answer"
assert_fails "run: an address twice fails" run_script
assert_eq "run: and keeps the last list" "$conf" "$(cat "$TMP/wg/rpi-wg.conf")"
for bad in "$k1 10.86.1.2" "$k1 10.86.0.1" "x 10.86.0.2" "$k1 10.86.0.2 extra" "$k1"; do
  printf '%s\n' "$bad" >"$TMP/answer"
  assert_fails "run: '$bad' refused" run_script
done
assert_eq "run: the list is unchanged after bad answers" "$conf" "$(cat "$TMP/wg/rpi-wg.conf")"
rm -f "$TMP/answer"
assert_fails "run: an app that does not answer fails" run_script
assert_eq "run: and keeps the last list" "$conf" "$(cat "$TMP/wg/rpi-wg.conf")"
: >"$TMP/answer"
assert_ok "run: an empty list" run_script
assert_eq "run: leaves only the static peer" 1 "$(grep -c '^\[Peer\]' "$TMP/wg/rpi-wg.conf")"
assert_eq "run: handed to WireGuard" 2 "$(wc -l <"$TMP/applied")"
printf '%s 10.86.0.2\n' "$k1" >"$TMP/answer"
assert_ok "run: --no-apply writes" run_script --no-apply
assert_eq "run: --no-apply does not hand it over" 2 "$(wc -l <"$TMP/applied")"
assert_eq "run: --no-apply wrote the peer" 2 "$(grep -c '^\[Peer\]' "$TMP/wg/rpi-wg.conf")"

# --- the tunnel to the relay ----------------------------------------------------------
rc="$(wireguard_relay_conf relay.example.org:51821 "$k3" PRIV)"
assert_contains "relay conf: the Pi's address and key" $'[Interface]\nAddress = 10.87.0.2/30\nPrivateKey = PRIV\nMTU = 1420' "$rc"
assert_contains "relay conf: the relay as peer, kept open" $'[Peer]\nPublicKey = '"$k3"$'\nEndpoint = relay.example.org:51821\nAllowedIPs = 10.87.0.1/32\nPersistentKeepalive = 25' "$rc"
assert_eq "relay: default tunnel port" "relay.example.org:51821" "$(wireguard_endpoint relay.example.org 51821)"

finish_tests
