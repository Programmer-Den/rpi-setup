#!/usr/bin/env bash
# test-task-gateway.sh - unit tests for tasks/gateway.sh: the settings it
# checks before anything changes, the Caddyfile and compose file it writes,
# the pinning of the app's certificate and freeing 443 from Pi-hole.
#
# Run: bash ci/test-task-gateway.sh
set -euo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/test-helpers.sh"
. "$ROOT/lib/common.sh"
TASKS=()
. "$ROOT/tasks/gateway.sh"

# --- gateway_domain -----------------------------------------------------------------
assert_eq "domain: lowercased" "app.example.org" "$(gateway_domain APP.Example.org)"
assert_eq "domain: router DDNS name" "my-app.asuscomm.com" "$(gateway_domain my-app.asuscomm.com)"
for bad in '' nas localhost 192.168.1.10 'app.example.org:443' 'https://app.example.org' '-a.example.org' \
  'a..example.org' 'app.example.org.' 'nas example.org' 'nas.example.1'; do
  assert_fails "domain: '$bad' refused" gateway_domain "$bad"
done

# --- gateway_fingerprint_norm -------------------------------------------------------
hex="ab01$(printf '%060d' 0)"
colons="$(sed 's/../&:/g; s/:$//' <<<"${hex^^}")"
assert_eq "fingerprint: bare hex" "$hex" "$(gateway_fingerprint_norm "$hex")"
assert_eq "fingerprint: colons and upper case" "$hex" "$(gateway_fingerprint_norm "$colons")"
assert_eq "fingerprint: as openssl prints it" "$hex" "$(gateway_fingerprint_norm "sha256 Fingerprint=$colons")"
for bad in '' abc "${hex}00" "${hex:2}" "zz${hex:2}"; do
  assert_fails "fingerprint: '$bad' refused" gateway_fingerprint_norm "$bad"
done

# --- pihole_without_tls / pihole_default_ports (lib/common.sh) ----------------------
assert_eq "pihole: HTTPS entries dropped" "80o,[::]:80o" "$(pihole_without_tls "$PH_DEFAULT_PORTS")"
assert_eq "pihole: moved HTTP port kept" "8080o,[::]:8080o" "$(pihole_without_tls '8080o,443os,[::]:8080o,[::]:443os')"
assert_eq "pihole: no HTTPS entry, unchanged" "80,8080r" "$(pihole_without_tls '80,8080r')"
assert_eq "pihole: defaults without the gateway keep HTTPS" "$PH_DEFAULT_PORTS" "$(RPI_SETUP_CONTAINER_ROOT="$TMP/none" pihole_default_ports)"
mkdir -p "$TMP/opt/gateway" && touch "$TMP/opt/gateway/docker-compose.yml"
assert_eq "pihole: defaults with the gateway leave 443 to it" "80o,[::]:80o" "$(RPI_SETUP_CONTAINER_ROOT="$TMP/opt" pihole_default_ports)"

# --- gateway_caddyfile / gateway_compose --------------------------------------------
cf="$(gateway_caddyfile app.example.org 192.168.1.30 8443 me@example.org app)"
assert_contains "caddyfile: the domain on 443" $'\napp.example.org:443 {' "$cf"
assert_contains "caddyfile: no admin API" $'\tadmin off' "$cf"
assert_contains "caddyfile: no redirect from port 80" $'\tauto_https disable_redirects' "$cf"
assert_contains "caddyfile: Let's Encrypt over 443 only" 'disable_http_challenge' "$cf"
assert_contains "caddyfile: email" $'\temail me@example.org' "$cf"
assert_contains "caddyfile: HSTS for the name, without its subdomains" $'\n\theader Strict-Transport-Security "max-age=31536000"\n' "$cf"
assert_contains "caddyfile: no HTTP/3, as UDP 443 is not open" $'\t\tprotocols h1 h2' "$cf"
assert_contains "caddyfile: forwards to the app over HTTPS" 'reverse_proxy https://192.168.1.30:8443 {' "$cf"
assert_contains "caddyfile: trusts only the pinned certificate" 'tls_trust_pool file /etc/caddy/upstream-cert.pem' "$cf"
assert_contains "caddyfile: the name in the app's certificate" 'tls_server_name app' "$cf"
assert_lacks "caddyfile: no email line without one" 'email' "$(gateway_caddyfile app.example.org app-host 8443)"
assert_lacks "caddyfile: no server name without one (the address is checked)" 'tls_server_name' "$(gateway_caddyfile app.example.org app-host 8443)"
assert_lacks "caddyfile: no LAN site without an address" 'issuer internal' "$cf"
assert_contains "caddyfile: the app sees the name the browser asked for" $'\t\theader_up Host {hostport}\n' "$cf"
assert_contains "caddyfile: without a path a client's X-Forwarded-Prefix is dropped" 'header_up -X-Forwarded-Prefix' "$cf"
assert_lacks "caddyfile: without a path no decoy page" 'decoy' "$cf"
assert_lacks "caddyfile: no trust store change without a LAN site" 'skip_install_trust' "$cf"
cf="$(gateway_caddyfile app.example.org 192.168.1.30 8443 "" app 192.168.1.20)"
assert_contains "caddyfile: the LAN address on 443" $'\n192.168.1.20:443 {\n\ttls {\n\t\tissuer internal {\n\t\t\tlifetime 365d\n\t\t}\n\t}\n\treverse_proxy https://192.168.1.30:8443 {' "$cf"
assert_contains "caddyfile: the CA outlives the LAN certificate" $'\t\t\tintermediate_lifetime 730d' "$cf"
assert_contains "caddyfile: the domain keeps Let's Encrypt" $'\napp.example.org:443 {\n\ttls {' "$cf"
assert_contains "caddyfile: Caddy's CA stays out of the trust store" $'\tskip_install_trust' "$cf"
assert_eq "caddyfile: both sites trust only the pinned certificate" 2 "$(grep -c 'tls_trust_pool file /etc/caddy/upstream-cert.pem' <<<"$cf")"
assert_eq "caddyfile: both sites check the app's name" 2 "$(grep -c 'tls_server_name app' <<<"$cf")"
assert_eq "caddyfile: HSTS only for the name, not the LAN address" 1 "$(grep -c 'Strict-Transport-Security' <<<"$cf")"
cf="$(gateway_caddyfile app.example.org 192.168.1.30 8443 "" app 192.168.1.20 /app)"
assert_contains "caddyfile: the path alone goes to path/" $'\tredir /app /app/ 308\n\thandle_path /app/* {\n\t\treverse_proxy https://192.168.1.30:8443 {\n\t\t\theader_up Host {hostport}\n\t\t\theader_up X-Forwarded-Prefix /app\n' "$cf"
assert_contains "caddyfile: everything else gets the decoy page" $'\thandle {\n\t\troot * /etc/caddy/decoy\n' "$cf"
assert_contains "caddyfile: a sent decoy form fails" $'\t\t\trewrite @post /failed.html\n\t\t\tmethod @post GET\n' "$cf"
assert_eq "caddyfile: both sites keep the app under the path" 2 "$(grep -c 'handle_path /app/\*' <<<"$cf")"

cf="$(gateway_caddyfile app.example.org 192.168.1.30 8443 "" app "" "" $'/games 127.0.0.1:9002\n/wiki 10.0.0.4:80')"
assert_contains "caddyfile: a route goes to its app over HTTP" $'\tredir /games /games/ 308\n\thandle_path /games/* {\n\t\treverse_proxy http://127.0.0.1:9002 {\n\t\t\theader_up X-Forwarded-Prefix /games\n\t\t}\n\t}\n' "$cf"
assert_contains "caddyfile: every route" 'reverse_proxy http://10.0.0.4:80 {' "$cf"
assert_contains "caddyfile: with routes the app takes the rest" $'\thandle {\n\t\treverse_proxy https://192.168.1.30:8443 {' "$cf"
cf="$(gateway_caddyfile app.example.org 192.168.1.30 8443 "" app 192.168.1.20 /app $'/games 127.0.0.1:9002')"
assert_eq "caddyfile: routes on both sites" 2 "$(grep -c 'handle_path /games/\*' <<<"$cf")"
assert_contains "caddyfile: routes next to a path and the decoy" 'root * /etc/caddy/decoy' "$cf"
# shellcheck disable=SC2016 # a bcrypt hash's prefix, not an expansion
bc='$2a$14$'
cf="$(gateway_caddyfile app.example.org 192.168.1.30 8443 "" app 192.168.1.20 "" $'/games 127.0.0.1:9002' "guest ${bc}abc")"
assert_contains "caddyfile: routes behind the sign-in prompt" $'\thandle_path /games/* {\n\t\tbasic_auth {\n\t\t\tguest $2a$14$abc\n\t\t}\n\t\treverse_proxy http://127.0.0.1:9002 {' "$cf"
assert_eq "caddyfile: the prompt on both sites" 2 "$(grep -c 'basic_auth' <<<"$cf")"
cf="$(gateway_routes 192.168.1.30 8443 app "" $'/status https://127.0.0.1:9443\n/games 127.0.0.1:9002' "guest ${bc}abc")"
assert_contains "caddyfile: an HTTPS route to this Pi, with the browser's name, not behind the prompt" $'\thandle_path /status/* {\n\t\treverse_proxy https://127.0.0.1:9443 {\n\t\t\theader_up Host {hostport}\n\t\t\theader_up X-Forwarded-Prefix /status\n\t\t\ttransport http {\n\t\t\t\ttls_insecure_skip_verify\n\t\t\t}\n\t\t}\n\t}\n' "$cf"
assert_eq "caddyfile: only the HTTP route behind the prompt" 1 "$(grep -c 'basic_auth' <<<"$cf")"
assert_eq "caddyfile: the main app not behind it" 1 "$(grep -c 'basic_auth' <<<"$(gateway_routes 192.168.1.30 8443 app "" $'/games 127.0.0.1:9002' "guest ${bc}abc")")"

# --- gateway_extra_routes -------------------------------------------------------------
assert_eq "routes: empty" "" "$(gateway_extra_routes "")"
assert_eq "routes: two" $'/games 127.0.0.1:9002\n/a/b host:80' "$(gateway_extra_routes '/games/=http://127.0.0.1:9002 /a/b=http://host:080/')"
assert_eq "routes: https to this Pi" $'/status https://127.0.0.1:9443\n/games h:1' "$(gateway_extra_routes '/status=https://127.0.0.1:9443 /games=http://h:1')"
for bad in 'games=http://h:1' '/g=https://h:1' '/g=https://192.168.1.9:1' '/g=ftp://h:1' '/g=http://h' '/g=http://h:0' '/g=http://h:70000' '/g=http://h:1/x' '/=http://h:1' '/g=http://h:1 /g=http://k:2' '/g=http://bad_host:1'; do
  assert_fails "routes: '$bad' refused" gateway_extra_routes "$bad"
done
assert_fails "routes: not GATEWAY_PATH" gateway_extra_routes '/app=http://h:1' /app

# --- gateway_path / gateway_decoy ---------------------------------------------------
assert_eq "path: empty is the whole name" "" "$(gateway_path "")"
assert_eq "path: a path" /app "$(gateway_path /app)"
assert_eq "path: slash at the end dropped" /a/b-c.d_e~f "$(gateway_path /a/b-c.d_e~f/)"
for bad in / app /a//b '/a b' /a/../b /. '/a;b' '/a{b}' /a%20 '/a/*'; do
  assert_fails "path: '$bad' refused" gateway_path "$bad"
done
assert_contains "decoy: a sign-in form" '<form method="post" action="/">' "$(gateway_decoy)"
assert_lacks "decoy: no error before a try" 'Invalid' "$(gateway_decoy)"
assert_contains "decoy: every try fails" 'Invalid username or password.' "$(gateway_decoy failed)"
assert_lacks "decoy: no script" '<script' "$(gateway_decoy failed)"

assert_eq "lan: an address" 192.168.1.20 "$(gateway_lan 192.168.1.20)"
assert_eq "lan: no" "" "$(gateway_lan no)"
assert_eq "lan: OFF" "" "$(gateway_lan OFF)"
assert_fails "lan: not an address" gateway_lan pi.local
assert_fails "lan: out of range" gateway_lan 192.168.1.256
lan_with_ip() ( pi_ip() { echo 10.0.0.7; }; gateway_lan "" )
lan_without_ip() ( pi_ip() { return 1; }; gateway_lan "" )
assert_eq "lan: empty is the Pi's own address" 10.0.0.7 "$(lan_with_ip)"
assert_fails "lan: empty without an address" lan_without_ip

if command -v caddy >/dev/null 2>&1; then
  gateway_caddyfile app.example.org 192.168.1.30 8443 me@example.org app >"$TMP/Caddyfile"
  assert_ok "caddy accepts the Caddyfile" caddy adapt --config "$TMP/Caddyfile"
  gateway_caddyfile app.example.org 192.168.1.30 8443 me@example.org app 192.168.1.20 >"$TMP/Caddyfile"
  assert_ok "caddy accepts the Caddyfile with a LAN address" caddy adapt --config "$TMP/Caddyfile"
  gateway_caddyfile app.example.org 192.168.1.30 8443 "" app 192.168.1.20 /app >"$TMP/Caddyfile"
  assert_ok "caddy accepts the Caddyfile with a path" caddy adapt --config "$TMP/Caddyfile"
else
  skip "caddy adapt (caddy missing)"
fi

compose="$(gateway_compose caddy:2)"
assert_contains "compose: image" 'image: "caddy:2"' "$compose"
assert_contains "compose: container name" 'container_name: gateway' "$compose"
assert_contains "compose: host network" 'network_mode: host' "$compose"
assert_contains "compose: read-only" 'read_only: true' "$compose"
assert_contains "compose: only binding low ports" $'cap_add:\n      - NET_BIND_SERVICE' "$compose"
assert_contains "compose: Caddyfile read-only" './Caddyfile:/etc/caddy/Caddyfile:ro' "$compose"
assert_contains "compose: pinned certificate read-only" './upstream-cert.pem:/etc/caddy/upstream-cert.pem:ro' "$compose"
assert_contains "compose: decoy page read-only" './decoy:/etc/caddy/decoy:ro' "$compose"
if command -v python3 >/dev/null 2>&1 && python3 -c 'import yaml' 2>/dev/null; then
  assert_eq "compose: valid YAML" "gateway" \
    "$(printf '%s\n' "$compose" | python3 -c 'import sys,yaml; print(yaml.safe_load(sys.stdin)["services"]["gateway"]["container_name"])')"
else
  skip "compose YAML parse (python3 yaml module missing)"
fi

# --- settings are checked before anything changes -----------------------------------
container_require_docker() { echo "docker needed" >"$TMP/reached"; exit 1; }
port_owner() { return 1; }
run_with() { rm -f "$TMP/reached"; ( for kv in "$@"; do export "${kv?}"; done; run_gateway ) >/dev/null 2>"$TMP/err" || true; }
run_with GATEWAY_UPSTREAM=192.168.1.30
assert_contains "no domain stops the task" "Set GATEWAY_DOMAIN" "$(cat "$TMP/err")"
assert_ok "no domain: Docker was not touched" test ! -e "$TMP/reached"
run_with GATEWAY_DOMAIN=app.example.org
assert_contains "no upstream stops the task" "Set GATEWAY_UPSTREAM" "$(cat "$TMP/err")"
run_with GATEWAY_DOMAIN=app.example.org GATEWAY_UPSTREAM='1.2.3.4;rm'
assert_contains "a bad upstream address stops the task" "Set GATEWAY_UPSTREAM" "$(cat "$TMP/err")"
run_with GATEWAY_DOMAIN=app.example.org GATEWAY_UPSTREAM=192.168.1.30 GATEWAY_UPSTREAM_PORT=70000
assert_contains "a bad upstream port stops the task" "GATEWAY_UPSTREAM_PORT must be a port number" "$(cat "$TMP/err")"
run_with GATEWAY_DOMAIN=app.example.org GATEWAY_UPSTREAM=192.168.1.30 GATEWAY_UPSTREAM_NAME='a b'
assert_contains "a bad certificate name stops the task" "GATEWAY_UPSTREAM_NAME must be" "$(cat "$TMP/err")"
run_with GATEWAY_DOMAIN=app.example.org GATEWAY_UPSTREAM=192.168.1.30 GATEWAY_UPSTREAM_FINGERPRINT=abc
assert_contains "a bad fingerprint stops the task" "GATEWAY_UPSTREAM_FINGERPRINT must be" "$(cat "$TMP/err")"
run_with GATEWAY_DOMAIN=app.example.org GATEWAY_UPSTREAM=192.168.1.30 GATEWAY_EMAIL='a b@c'
assert_contains "a bad email stops the task" "GATEWAY_EMAIL must be" "$(cat "$TMP/err")"
run_with GATEWAY_DOMAIN=app.example.org GATEWAY_UPSTREAM=192.168.1.30 GATEWAY_PATH=app
assert_contains "a bad path stops the task" "GATEWAY_PATH must be" "$(cat "$TMP/err")"
assert_ok "bad settings: Docker was not touched" test ! -e "$TMP/reached"
run_with GATEWAY_DOMAIN=app.example.org GATEWAY_UPSTREAM=app-host GATEWAY_UPSTREAM_NAME=app GATEWAY_UPSTREAM_FINGERPRINT="$colons" GATEWAY_EMAIL=me@example.org
assert_ok "good settings go on to Docker" test -e "$TMP/reached"
port_owner() { echo nginx; }
run_with GATEWAY_DOMAIN=app.example.org GATEWAY_UPSTREAM=192.168.1.30
assert_contains "a taken port 443 stops the task" "Port 443 is used by 'nginx'" "$(cat "$TMP/err")"
assert_ok "a taken port: Docker was not touched" test ! -e "$TMP/reached"
port_owner() { echo caddy; }
task_in_container() { return 1; }
run_with GATEWAY_DOMAIN=app.example.org GATEWAY_UPSTREAM=192.168.1.30
assert_contains "another Caddy on 443 stops the task" "Port 443 is used by 'caddy'" "$(cat "$TMP/err")"
task_in_container() { [[ "$1" == gateway ]]; }
run_with GATEWAY_DOMAIN=app.example.org GATEWAY_UPSTREAM=192.168.1.30
assert_ok "the gateway's own Caddy on 443 is fine" test -e "$TMP/reached"

# Pi-hole on 443 is moved to plain HTTP, on the host and in its container.
echo 443 >"$TMP/held"
port_owner() { [[ "$(cat "$TMP/held")" == "$1" ]] && echo pihole-FTL; }
pihole-FTL() { if [[ $# -eq 2 ]]; then echo '8080o,443os,[::]:8080o,[::]:443os'; else echo "$3" >"$TMP/set"; fi; }
systemctl() { echo none >"$TMP/held"; }
task_in_container() { return 1; }
run_with GATEWAY_DOMAIN=app.example.org GATEWAY_UPSTREAM=192.168.1.30
assert_eq "Pi-hole on the host keeps plain HTTP" "8080o,[::]:8080o" "$(cat "$TMP/set" 2>/dev/null)"
assert_ok "and the task goes on" test -e "$TMP/reached"
echo 443 >"$TMP/held"
RPI_SETUP_CONTAINER_ROOT="$TMP/opt"
mkdir -p "$TMP/opt/pihole"
printf 'services:\n  pihole:\n    environment:\n      FTLCONF_webserver_port: "80o,443os,[::]:80o,[::]:443os"\n' >"$TMP/opt/pihole/docker-compose.yml"
docker() { echo none >"$TMP/held"; }
task_in_container() { [[ "$1" == pihole ]]; }
run_with GATEWAY_DOMAIN=app.example.org GATEWAY_UPSTREAM=192.168.1.30
assert_contains "Pi-hole in Docker: its compose file keeps plain HTTP" 'FTLCONF_webserver_port: "80o,[::]:80o"' "$(cat "$TMP/opt/pihole/docker-compose.yml")"
assert_ok "and the task goes on" test -e "$TMP/reached"
unset RPI_SETUP_CONTAINER_ROOT
unset -f pihole-FTL systemctl docker
unset -f container_require_docker port_owner pihole_ftl task_in_container run_with

# --- gateway_upstream_cert ----------------------------------------------------------------
if command -v openssl >/dev/null 2>&1; then
  mkcert() {
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 30 \
      -subj /CN=app -addext subjectAltName=DNS:app -keyout "$TMP/$1.key" -out "$TMP/$1.pem" 2>/dev/null
  }
  mkcert one; mkcert two
  fp1="$(gateway_fingerprint_of "$TMP/one.pem")"
  fp2="$(gateway_fingerprint_of "$TMP/two.pem")"
  assert_ok "fingerprint_of gives 64 hex digits" test "${#fp1}" -eq 64
  serving=one
  gateway_fetch_cert() { cat "$TMP/$serving.pem"; }
  pin="$TMP/upstream-cert.pem"

  out="$(gateway_upstream_cert "$pin" app-host 8443 "" 2>&1)" && rc=0 || rc=$?
  assert_eq "pin: first run pins what the app shows" "0 $fp1" "$rc $(gateway_fingerprint_of "$pin")"
  assert_contains "pin: first run prints the fingerprint to compare" "$fp1" "$out"
  serving=two
  gateway_upstream_cert "$pin" app-host 8443 "" >/dev/null 2>&1 && rc=0 || rc=$?
  assert_eq "pin: without a fingerprint the pinned one stays" "1 $fp1" "$rc $(gateway_fingerprint_of "$pin")"
  gateway_upstream_cert "$pin" app-host 8443 "$fp1" >/dev/null 2>&1 && rc=0 || rc=$?
  assert_eq "pin: a matching fingerprint keeps it" "1 $fp1" "$rc $(gateway_fingerprint_of "$pin")"
  ( gateway_upstream_cert "$pin" app-host 8443 "$hex" ) >/dev/null 2>"$TMP/err" && rc=0 || rc=$?
  assert_contains "pin: an app with another certificate stops the task" "but GATEWAY_UPSTREAM_FINGERPRINT is $hex" "$(cat "$TMP/err")"
  assert_eq "pin: and keeps the pinned one" "$fp1" "$(gateway_fingerprint_of "$pin")"
  gateway_upstream_cert "$pin" app-host 8443 "$fp2" >/dev/null 2>&1 && rc=0 || rc=$?
  assert_eq "pin: a new fingerprint pins the app's new certificate" "0 $fp2" "$rc $(gateway_fingerprint_of "$pin")"
  rm -f "$pin"
  gateway_fetch_cert() { return 1; }
  ( gateway_upstream_cert "$pin" app-host 8443 "" ) >/dev/null 2>"$TMP/err" || true
  assert_contains "pin: an unreachable app stops the task" "Could not read the certificate of the app at app-host:8443" "$(cat "$TMP/err")"
  assert_ok "pin: nothing pinned then" test ! -e "$pin"
else
  skip "certificate pinning (openssl missing)"
fi

# --- gateway_routes_hash ------------------------------------------------------------
(
  sec="$TMP/sec.env"; : >"$sec"
  save_secret() { { grep -v "^$2=" "$sec" || true; printf '%s=%s\n' "$2" "$3"; } >"$sec.new"; mv "$sec.new" "$sec"; }
  load_secret() { local v; v="$(sed -nE "s/^$2=//p" "$sec" | head -n1)"; [[ -n "$v" ]] && printf '%s\n' "$v"; }
  say() { echo "$*"; }; info() { echo "$*"; }
  GATEWAY_IMAGE=caddy:2
  docker() { echo x >>"$TMP/hashed"; printf 'noise\n%s%s\n' "$bc" "$(cat | tr -d '\n')"; }
  h1="$(gateway_routes_hash "")"
  pw="$(load_secret gateway GATEWAY_ROUTES_PASSWORD)"
  assert_eq "hash: a generated password, 24 characters" 24 "${#pw}"
  assert_eq "hash: of the generated password, from stdin" "\$2a\$14\$$pw" "$h1"
  assert_eq "hash: the saved one reused" "$h1" "$(gateway_routes_hash "")"
  assert_eq "hash: the same password not hashed again" "$h1" "$(gateway_routes_hash "$pw")"
  assert_eq "hash: Caddy ran once so far" 1 "$(wc -l <"$TMP/hashed")"
  assert_eq "hash: an own password" "${bc}mine" "$(gateway_routes_hash mine)"
  assert_eq "hash: the own password kept" mine "$(load_secret gateway GATEWAY_ROUTES_PASSWORD)"
  assert_eq "hash: and used by later empty runs" "${bc}mine" "$(gateway_routes_hash "")"
  finish_tests
)
exit $?
