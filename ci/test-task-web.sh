#!/usr/bin/env bash
# test-task-web.sh - unit tests for tasks/web.sh: the start page and the
# service list script the timer runs (with docker, curl, systemctl and
# hostname replaced by stubs).
#
# Run: bash ci/test-task-web.sh
set -euo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/test-helpers.sh"
. "$ROOT/lib/common.sh"
TASKS=()
. "$ROOT/tasks/web.sh"

# web_port: the start page gets port 80, moving Pi-hole's admin UI off it.
web_port_with() {  # owner of port 80, WEB_PORT, PIHOLE_WEB_PORT, port used so far
  ( OWNER80="$1" WEB_PORT="$2" PIHOLE_WEB_PORT="$3"
    port_owner() { [[ "$1" == 80 && -n "$OWNER80" ]] && echo "$OWNER80"; }
    web_move_pihole() { echo "$1" >"$TMP/moved"; }
    web_port "${4:-}" 2>/dev/null )
}
assert_eq "web_port takes a free port 80" "80" "$(web_port_with '' '' '')"
assert_eq "web_port keeps port 80 from nginx" "80" "$(web_port_with nginx '' '')"
assert_eq "web_port moves Pi-hole off port 80" "80" "$(web_port_with pihole-FTL '' '')"
assert_eq "web_port moves Pi-hole to 8080 by default" "8080" "$(cat "$TMP/moved")"
web_port_with pihole-FTL '' 8085 >/dev/null
assert_eq "web_port moves Pi-hole to PIHOLE_WEB_PORT" "8085" "$(cat "$TMP/moved")"
assert_eq "web_port uses 8080 when Pi-hole must keep 80" "8080" "$(web_port_with pihole-FTL '' 80)"
assert_eq "web_port uses 8080 when another server has 80" "8080" "$(web_port_with apache2 '' '')"
assert_eq "web_port follows WEB_PORT" "8081" "$(web_port_with pihole-FTL 8081 '')"
assert_fails "web_port dies when WEB_PORT and PIHOLE_WEB_PORT both want 80" web_port_with pihole-FTL 80 80
assert_eq "web_port keeps the port used so far" "8090" "$(web_port_with pihole-FTL '' '' 8090)"
assert_eq "web_port leaves the old 8080 fallback for port 80" "80" "$(web_port_with pihole-FTL '' '' 8080)"
assert_eq "web_port follows WEB_PORT over the port used so far" "8091" "$(web_port_with '' 8091 '' 8090)"

# web_move_pihole: the Pi-hole container's admin port moves to PIHOLE_WEB_PORT.
mkdir -p "$TMP/opt/pihole"
printf 'services:\n  pihole:\n    environment:\n      FTLCONF_webserver_port: "80o,[::]:80o"\n' >"$TMP/opt/pihole/docker-compose.yml"
out="$( RPI_SETUP_CONTAINER_ROOT="$TMP/opt"
  task_in_container() { true; }; port_owner() { return 1; }
  # shellcheck disable=SC2032  # a stub; web.sh's xargs calls run the real docker
  docker() { :; }
  web_move_pihole 8085 2>&1 )"
assert_contains "move Pi-hole: says where the admin went" ":8085/admin" "$out"
assert_contains "move Pi-hole: rewrites the compose port" 'FTLCONF_webserver_port: "8085o,[::]:8085o"' \
    "$(cat "$TMP/opt/pihole/docker-compose.yml")"
# The HTTPS listener (443, "s" flag) stays where it is.
printf 'services:\n  pihole:\n    environment:\n      FTLCONF_webserver_port: "80o,443os,[::]:80o,[::]:443os"\n' >"$TMP/opt/pihole/docker-compose.yml"
( RPI_SETUP_CONTAINER_ROOT="$TMP/opt"
  task_in_container() { true; }; port_owner() { return 1; }
  # shellcheck disable=SC2032  # a stub; web.sh's xargs calls run the real docker
  docker() { :; }
  web_move_pihole 8085 >/dev/null 2>&1 )
assert_contains "move Pi-hole: keeps the HTTPS listener" 'FTLCONF_webserver_port: "8085o,443os,[::]:8085o,[::]:443os"' \
    "$(cat "$TMP/opt/pihole/docker-compose.yml")"
# nginx on 8080 (the old fallback) is stopped so Pi-hole can take that port.
out="$( RPI_SETUP_CONTAINER_ROOT="$TMP/opt"
  task_in_container() { [[ "$1" == pihole ]]; }; port_owner() { [[ "$1" == 8080 ]] && echo nginx; }
  systemctl() { echo "systemctl $*"; }
  # shellcheck disable=SC2032  # a stub; web.sh's xargs calls run the real docker
  docker() { :; }
  web_move_pihole 8080 2>&1 )"
assert_contains "move Pi-hole: stops nginx on the target port" "systemctl stop nginx" "$out"
assert_contains "move Pi-hole: then moves it there" ":8080/admin" "$out"
assert_contains "move Pi-hole: the rpi-setup firewall needs a re-run" "sudo bash setup.sh firewall" "$out"
# Without the rpi-setup firewall (or ufw) there is nothing to re-run.
out="$( RPI_SETUP_CONTAINER_ROOT="$TMP/opt"
  task_in_container() { [[ "$1" == pihole ]]; }; port_owner() { return 1; }
  systemctl() { return 1; }; have() { [[ "$1" != nft && "$1" != ufw ]] && command -v "$1" >/dev/null 2>&1; }
  # shellcheck disable=SC2032  # a stub; web.sh's xargs calls run the real docker
  docker() { :; }
  web_move_pihole 8085 2>&1 )"
assert_lacks "move Pi-hole: no firewall, no warning" "firewall" "$out"
# A move that fails after nginx was stopped starts nginx again.
out="$( RPI_SETUP_CONTAINER_ROOT="$TMP/opt"
  task_in_container() { [[ "$1" == pihole ]]; }
  port_owner() { case "$1" in 8080) echo nginx ;; 80) echo pihole-FTL ;; esac; }
  systemctl() { echo "systemctl $*"; }; sleep() { :; }
  # shellcheck disable=SC2032  # a stub; web.sh's xargs calls run the real docker
  docker() { :; }
  (web_move_pihole 8080 2>&1); echo "status=$?" )"
assert_contains "move Pi-hole: a failed move dies" "still holds port 80" "$out"
assert_contains "move Pi-hole: ... with status 1" "status=1" "$out"
assert_contains "move Pi-hole: ... and starts nginx again" "systemctl start nginx" "$out"

# nginx_site_port: the port of the first listen line; a missing file fails.
printf 'server {\n\tlisten 8081 default_server;\n\tlisten [::]:8081 default_server;\n}\n' >"$TMP/site"
assert_eq "site port: the first listen line" "8081" "$(nginx_site_port "$TMP/site")"
assert_fails "site port: a missing file fails" nginx_site_port "$TMP/no-such-site"
assert_eq "site port: ... quietly" "" "$(nginx_site_port "$TMP/no-such-site" 2>&1 || true)"
# run_web says what a missing default site means instead of stopping quietly.
if [[ ! -e /etc/nginx/sites-available/default ]]; then
  out="$( WEB_TITLE=Pi
    apt_installed() { true; }; container_leave() { :; }; port_owner() { return 1; }
    (run_web 2>&1); echo "status=$?" )"
  assert_contains "run_web: a missing default site dies with the way to restore it" \
    "sites-available/default is missing" "$out"
  assert_contains "run_web: ... with the command" "--force-confmiss nginx-common" "$out"
  assert_contains "run_web: ... and status 1" "status=1" "$out"
else
  skip "run_web: a missing default site (nginx is installed here)"
fi

# --- the start page --------------------------------------------------------------
WEB_TITLE='My "Pi" \1 home'
web_index_page "$TMP/index.html" >/dev/null
page="$(cat "$TMP/index.html")"
assert_contains "page: title" '<title>My "Pi" \1 home</title>' "$page"
assert_lacks "page: no placeholder left" "@TITLE@" "$page"
assert_contains "page: follows the browser's dark setting" "@media (prefers-color-scheme: dark)" "$page"
assert_contains "page: reads the service list" "get('services.json'" "$page"
assert_contains "page: reads the container list" "get('containers.json'" "$page"
assert_contains "page: reads the TeamSpeak usage" "get('teamspeak.json'" "$page"
assert_contains "page: reads the tasks set up here" "get('tasks.json'" "$page"
assert_contains "page: reads the update check" "get('updates.json'" "$page"
assert_contains "page: links the rpi-setup repository" 'href="https://github.com/Programmer-Den/rpi-setup"' "$page"
assert_contains "page: charts how many were online at once" "chartTab.render(data.concurrent)" "$page"
assert_contains "page: shows each user's server groups" "groups: u.groups" "$page"
assert_contains "page: has a Docker tab" 'href="#docker"' "$page"
assert_contains "page: has a TeamSpeak tab" 'href="#teamspeak"' "$page"
overview="${page#*<div id=\"page-overview\">}"
overview="${overview%%<div id=\"page-docker\"*}"
assert_lacks "page: the overview has no TeamSpeak data" 'TeamSpeak' "$overview"
assert_lacks "page: the overview has no container list" 'containers' "$overview"
assert_contains "page: groups visitors from the same connection" "data.connections" "$page"
assert_contains "page: TeamSpeak tab shows the server, channels and busy times" "renderServer(data.server" "$page"
assert_contains "page: TeamSpeak tab shows the internet address" "'Internet address'" "$page"
assert_contains "page: ... with the voice port on the Pi for the LAN address" "data.voice_port" "$page"
assert_eq "page: marked as rpi-setup's own on its second line" "$RPI_WEB_PAGE_MARK" "$(sed -n 2p "$TMP/index.html")"
assert_lacks "page: no marker placeholder left" "@MARK@" "$page"
WEB_TITLE=Other
web_index_page "$TMP/index.html" >/dev/null
assert_contains "page: a new WEB_TITLE replaces rpi-setup's page" "<title>Other</title>" "$(cat "$TMP/index.html")"
echo 'my own page' >"$TMP/index.html"
web_index_page "$TMP/index.html" >/dev/null
assert_eq "page: a page of your own is kept" "my own page" "$(cat "$TMP/index.html")"
# Edits are kept once the marker line is gone, whatever else the page says.
sed '2d' <<<"$page" | sed 's#<h1>#<h1>Edited #' >"$TMP/index.html"
edited="$(cat "$TMP/index.html")"
assert_contains "page: (the edited page still mentions rpi-setup)" "rpi-setup" "$edited"
web_index_page "$TMP/index.html" >/dev/null
assert_eq "page: rpi-setup's page without the marker line is kept" "$edited" "$(cat "$TMP/index.html")"
assert_fails "page: ... and no copy is made" test -e "$TMP/index.html.old"
# A page from before the marker (its old footer line) is marked once, with a copy kept.
printf '<!DOCTYPE html>\n<html><body>\n  %s\n    New services and containers show up here on their own within a minute.</footer>\n</body></html>\n' \
  "$RPI_WEB_PAGE_OLD_FOOTER" >"$TMP/index.html"
old="$(cat "$TMP/index.html")"
out="$(web_index_page "$TMP/index.html" 2>&1)"
assert_eq "page: a page from an older rpi-setup is rewritten with the marker" "$RPI_WEB_PAGE_MARK" "$(sed -n 2p "$TMP/index.html")"
assert_eq "page: ... and kept as index.html.old" "$old" "$(cat "$TMP/index.html.old")"
assert_contains "page: ... which is said" "kept as $TMP/index.html.old" "$out"
assert_lacks "page: the new page has no old footer line" "$RPI_WEB_PAGE_OLD_FOOTER" "$(cat "$TMP/index.html")"

# --- WEB_LINKS -------------------------------------------------------------------
assert_eq "links: none by default" "" "$(web_links_run_custom_parse '')"
assert_eq "links: name, address as http, description" $'Kim\thttp://kim.local:81\tGames' "$(web_links_run_custom_parse ' Kim | kim.local:81 | Games ')"
bad_link() {
  local out
  out="$(web_links_run_custom_parse "$2" 2>&1 >/dev/null)" && { fail "$1: accepted"; return; }
  assert_contains "$1" "$3" "$out"
}
bad_link "links: an entry needs an address" 'Sam' 'entry 1 needs'
bad_link "links: no javascript: links" 'Sam | javascript:alert(1)' 'not an http(s) address'
bad_link "links: no quotes in the address" 'Sam | http://a.local/"x' 'not an http(s) address'
bad_link "links: the port is checked" 'Jo | jo.local:70000' 'port 70000'
bad_link "links: at most three parts" 'Pat | pat.local | a | b' 'more than 3 parts'
bad_link "links: the second entry is named" 'Pat | pat.local; Alex' 'entry 2'
bad_link "links: at most 20" "$(printf 'A | a.local;%.0s' {1..21})" 'at most 20'

# --- WEB_WOL -------------------------------------------------------------------
assert_eq "wol: none by default" "" "$(web_links_run_wol_parse '')"
assert_eq "wol: name, MAC (lower case, with :), description" \
  $'aa:bb:cc:dd:ee:0f\tAlex-PC\tGaming PC\n11:22:33:44:55:66\tNAS\t' \
  "$(web_links_run_wol_parse ' Alex-PC | AA-BB-CC-DD-EE-0F | Gaming PC ; NAS|11:22:33:44:55:66')"
bad_wol() {
  local out
  out="$(web_links_run_wol_parse "$2" 2>&1 >/dev/null)" && { fail "$1: accepted"; return; }
  assert_contains "$1" "$3" "$out"
}
bad_wol "wol: an entry needs a MAC" 'Kim' 'entry 1 needs'
bad_wol "wol: the MAC is checked" 'Kim | aa:bb:cc:dd:ee' 'not a MAC address'
bad_wol "wol: no quotes in the MAC" 'Kim | aa:bb:cc:dd:ee:"f' 'not a MAC address'
bad_wol "wol: at most three parts" 'Kim | aa:bb:cc:dd:ee:ff | a | b' 'more than 3 parts'
bad_wol "wol: at most 50" "$(printf 'A | aa:bb:cc:dd:ee:ff;%.0s' {1..51})" 'at most 50'
assert_eq "wol: on by default (WEB_WOL_SCAN empty means yes)" on "$(WEB_WOL_SCAN='' WEB_WOL='' web_wol_on && echo on || echo off)"
assert_eq "wol: off with no devices and WEB_WOL_SCAN=no" off "$(WEB_WOL_SCAN=no WEB_WOL=' ; ' web_wol_on && echo on || echo off)"
assert_eq "wol: on with devices and WEB_WOL_SCAN=no" on "$(WEB_WOL_SCAN=no WEB_WOL='A | aa:bb:cc:dd:ee:ff' web_wol_on && echo on || echo off)"
assert_contains "wol: nginx hands /wol/ to the helper on loopback" "proxy_pass http://127.0.0.1:9199;" "$(WEB_WOL_SCAN=yes web_wol_location)"
assert_eq "wol: no nginx lines when off" "" "$(WEB_WOL_SCAN=no WEB_WOL='' web_wol_location)"
WEB_IMAGE=nginx:stable-alpine
assert_lacks "wol: the container needs no mount for the helper (host network)" "rpi-setup-wol" "$(WEB_WOL_SCAN=yes web_container_compose /opt/web web)"
assert_contains "wol: the container's site includes wol.inc" "include /etc/nginx/conf.d/wol.inc;" "$(web_container_site 80)"
# The native default site gets the include line once, after server_name.
printf 'server {\n\tlisten 80 default_server;\n\tserver_name _;\n\tlocation / {\n\t}\n}\n' >"$TMP/site"
(RPI_WEB_WOL_SNIPPET="$TMP/snippets/wol.conf" WEB_WOL_SCAN=no WEB_WOL='' web_wol_nginx_native "$TMP/site")
assert_lacks "wol: the native site is left alone while it is off" "include" "$(cat "$TMP/site")"
(RPI_WEB_WOL_SNIPPET="$TMP/snippets/wol.conf" WEB_WOL_SCAN=yes web_wol_nginx_native "$TMP/site")
(RPI_WEB_WOL_SNIPPET="$TMP/snippets/wol.conf" WEB_WOL_SCAN=yes web_wol_nginx_native "$TMP/site")
assert_eq "wol: the native site includes the snippet once, after server_name" \
  $'\tserver_name _;\n\tinclude '"$TMP"$'/snippets/wol.conf;\n\tlocation / {' "$(sed -n '3,5p' "$TMP/site")"
assert_contains "wol: ... which holds the location" "location ^~ /wol/" "$(cat "$TMP/snippets/wol.conf")"
(RPI_WEB_WOL_SNIPPET="$TMP/snippets/wol.conf" WEB_WOL_SCAN=no WEB_WOL='' web_wol_nginx_native "$TMP/site")
assert_eq "wol: turned off, the snippet is emptied (the include stays)" "" "$(cat "$TMP/snippets/wol.conf")"

# --- the service list script -----------------------------------------------------
TASKS=("base|OS update, EEPROM firmware" "web|nginx with a start page" "docker|Docker Engine")
RPI_SETUP_DONE_FILE="$TMP/tasks.done"
printf '%s\n' docker base 'bad name' gone >"$RPI_SETUP_DONE_FILE"
WEB_LINKS="NAS | 192.168.0.20:5050 | Files and photos; Printer|https://dead.local/ink?x=1 ;  ; Robin's Pi | [fd00::30]:8080/start/ | "
RPI_WEB_WOL_SEEN="$TMP/wol-seen.tsv" RPI_WEB_WOL_HIDDEN="$TMP/wol-hidden"
web_links_script "$TMP/html/services.json" >"$TMP/web-links"
unset WEB_LINKS
assert_ok "script: valid bash" bash -n "$TMP/web-links"
assert_contains "script: writes to the given file" "WL_OUT=$TMP/html/services.json" "$(cat "$TMP/web-links")"

bin="$TMP/bin" opt="$TMP/opt"
install -d "$bin" "$TMP/html" "$opt/pihole" "$opt/netalertx"
touch "$opt/pihole/docker-compose.yml"
printf 'services:\n  netalertx:\n    environment:\n      PORT: 20211\n' >"$opt/netalertx/docker-compose.yml"

cat >"$bin/docker" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"${0%/*}/docker.log"
case "$1" in
  info) exit 0 ;;
  ps) printf '%s\n' web den-watcher netalertx teamspeak myapp labelled hidden localonly evil lanonly ;;
  exec) printf '80o,443os,[::]:80o\n' ;;
  inspect)
    if [[ "$2" == --type ]]; then [[ "$4" == pihole ]]; exit; fi
    if [[ "$3" == *rpi-setup.link* ]]; then
      for name in "${@:4}"; do
        case "$name" in
          labelled) printf '/labelled\x1f\x1f9000\x1fMy App\x1f/ui/\x1fDoes things\n' ;;
          hidden) printf '/hidden\x1fno\x1f9001\x1f\x1f\x1f\n' ;;
          evil) printf '/evil\x1f\x1f9100\x1fa"b\\c\x1fjavascript:alert(1)\x1f\n' ;;
          *) printf '/%s\x1f<no value>\x1f<no value>\x1f<no value>\x1f<no value>\x1f<no value>\n' "$name" ;;
        esac
      done
      exit
    fi
    if [[ "$3" == '{{.Name}}'* ]]; then
      printf '/web\x1fnginx:stable-alpine\x1frunning\x1f\x1f2026-10-03T09:55:01.123456789Z\x1f0001-01-01T00:00:00Z\x1f0\x1fhost\x1f\n'
      printf '/old\x1fbusybox\x1fexited\x1f\x1f2026-10-01T08:00:00.5Z\x1f2026-10-02T08:00:00.5Z\x1f3\x1fbridge\x1f\n'
      printf '/den-watcher\x1fghcr.io/programmer-den/den-watcher:main\x1frunning\x1fhealthy\x1f2026-10-03T10:00:00.1Z\x1f0001-01-01T00:00:00Z\x1f0\x1fbridge\x1f'
      printf '0.0.0.0:8090>9393/tcp :::8090>9393/tcp 127.0.0.1:9999>80/tcp \n'
      exit
    fi
    exit 1 ;;
  port)
    case "$2" in
      den-watcher) printf '8080/tcp -> 0.0.0.0:8081\n8080/tcp -> [::]:8081\n' ;;
      myapp) printf '5000/tcp -> 0.0.0.0:5000\n6000/tcp -> 0.0.0.0:6000\n' ;;
      localonly) printf '80/tcp -> 127.0.0.1:9999\n' ;;
      lanonly) printf '80/tcp -> 192.168.0.9:7070\n' ;;
      teamspeak) printf '30033/tcp -> 0.0.0.0:30033\n' ;;
    esac ;;
esac
EOF
cat >"$bin/curl" <<'EOF'
#!/usr/bin/env bash
url="${*: -1}"
echo "$url" >>"${0%/*}/curl.log"
case "$url" in
  *dead.local*) printf '000'; exit 7 ;;
  *:5000/*) printf '000'; exit 7 ;;
  *:8081/*) printf '000'; exit 7 ;;
  *) printf '200' ;;
esac
EOF
printf '#!/usr/bin/env bash\nexit 3\n' >"$bin/systemctl"
cat >"$bin/hostname" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == -I ]]; then echo "192.168.0.10 172.17.0.1"; else echo rasPi; fi
EOF
printf '#!/usr/bin/env bash\necho "1.1.1.1 via 192.168.0.1 dev eth0 src 192.168.0.9 uid 0"\n' >"$bin/ip"
chmod +x "$bin"/*

run_links() { PATH="$bin:$PATH" RPI_SETUP_CONTAINER_ROOT="$opt" bash "$TMP/web-links"; }
assert_ok "script: runs" run_links
json="$(cat "$TMP/html/services.json" 2>/dev/null || true)"

if command -v python3 >/dev/null 2>&1; then
  summary="$(python3 -c '
import json, sys
d = json.load(open(sys.argv[1]))
print(d["host"], d["ip"])
for s in d["services"]:
    print("%s|%s|%s|%s|%s" % (s["name"], s["description"], s["port"], s["path"], s["up"]))
' "$TMP/html/services.json" 2>&1)" || summary="not JSON: $summary"
  expected='rasPi 192.168.0.9
Pi-hole|Blocks ads and trackers for every device on the network|80|/admin/|True
Den-Watcher|CPU, memory, temperature and disks of this Pi, with their history|8081|/|False
a"b\c||9100|/|True
My App|Does things|9000|/ui/|True
lanonly||7070|/|True
myapp||6000|/|True
NetAlertX|Which devices are on the network, and when|20211|/|True'
  assert_eq "list: Pi-hole first, then the running containers by name" "$expected" "$summary"
else
  skip "list: python3 not installed"
fi
if command -v python3 >/dev/null 2>&1; then
  links="$(python3 -c '
import json, sys
for l in json.load(open(sys.argv[1]))["links"]:
    print("%s|%s|%s|%s" % (l["name"], l["url"], l["description"], l["up"]))
' "$TMP/html/services.json" 2>&1)" || links="not JSON: $links"
  assert_eq "links: WEB_LINKS in order, host:port as http, with a dot from one request each" \
'NAS|http://192.168.0.20:5050|Files and photos|True
Printer|https://dead.local/ink?x=1||False
Robin'"'"'s Pi|http://[fd00::30]:8080/start/||True' "$links"
else
  skip "links: python3 not installed"
fi
assert_contains "links: every address is asked" "https://dead.local/ink?x=1" "$(cat "$bin/curl.log")"
assert_lacks "list: a hidden container is left out" '9001' "$json"
assert_lacks "list: a port bound to localhost only is left out" '9999' "$json"
assert_lacks "list: TeamSpeak is not a web page" '30033' "$json"
assert_lacks "list: a port that does not answer HTTP is left out" '5000' "$json"
assert_lacks "list: nginx itself is not listed" '"web"' "$json"
assert_lacks "list: a label cannot set a javascript: link" 'javascript' "$json"
assert_contains "list: a port published on the LAN address only is probed there" "http://192.168.0.9:7070/" "$(cat "$bin/curl.log")"
assert_eq "list: Docker is asked once whether it runs" 1 "$(grep -c '^info$' "$bin/docker.log")"
assert_eq "list: one inspect for the labels of every running container" 1 "$(grep -c 'rpi-setup.link' "$bin/docker.log")"

containers="$(cat "$TMP/html/containers.json" 2>/dev/null || true)"
assert_eq "containers: every container by name, ports once each, times in seconds" \
'{"containers":[
{"name":"den-watcher","image":"ghcr.io/programmer-den/den-watcher:main","state":"running","health":"healthy","started":"2026-10-03T10:00:00Z","finished":"","restarts":0,"network":"bridge","ports":["8090:9393/tcp"]},
{"name":"old","image":"busybox","state":"exited","health":"","started":"2026-10-01T08:00:00Z","finished":"2026-10-02T08:00:00Z","restarts":3,"network":"bridge","ports":[]},
{"name":"web","image":"nginx:stable-alpine","state":"running","health":"","started":"2026-10-03T09:55:01Z","finished":"","restarts":0,"network":"host","ports":[]}
]}' "$containers"
if command -v python3 >/dev/null 2>&1; then
  assert_ok "containers: valid JSON" python3 -m json.tool "$TMP/html/containers.json"
fi

assert_eq "tasks: the finished tasks by name with their description, and web" \
'{"tasks":[
{"name":"base","description":"OS update, EEPROM firmware"},
{"name":"docker","description":"Docker Engine"},
{"name":"gone","description":""},
{"name":"web","description":"nginx with a start page"}
]}' "$(cat "$TMP/html/tasks.json" 2>/dev/null)"

inode="$(stat -c %i "$TMP/html/services.json")"
cinode="$(stat -c %i "$TMP/html/containers.json")"
run_links
assert_eq "script: an unchanged list is not written again" "$inode" "$(stat -c %i "$TMP/html/services.json")"
assert_eq "script: unchanged containers are not written again" "$cinode" "$(stat -c %i "$TMP/html/containers.json")"

assert_eq "teamspeak: no teamspeak.json without the usage logger" no "$(test -e "$TMP/html/teamspeak.json" && echo yes || echo no)"
install -d "$opt/teamspeak/usage/data"
echo '{"online":[]}' >"$opt/teamspeak/usage/data/usage.json"
run_links
assert_eq "teamspeak: a fresh usage summary is copied" '{"online":[]}' "$(cat "$TMP/html/teamspeak.json" 2>/dev/null)"
touch -d '-11 minutes' "$opt/teamspeak/usage/data/usage.json"
run_links
assert_eq "teamspeak: a stale summary is removed" no "$(test -e "$TMP/html/teamspeak.json" && echo yes || echo no)"

# --- wol.json and the wake helper -------------------------------------------------
cp "$bin/ip" "$TMP/ip.saved"
cat >"$bin/ip" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  "-4 route show default") echo "default via 192.168.0.1 dev eth0 proto dhcp src 192.168.0.9 metric 100" ;;
  "-4 neigh show dev eth0")
    echo "192.168.0.1 lladdr 0c:0c:0c:0c:0c:01 REACHABLE"
    echo "192.168.0.30 lladdr AA:BB:CC:DD:EE:0F STALE"
    echo "192.168.0.40 lladdr 02:00:00:00:00:40 DELAY"
    echo "192.168.0.50 FAILED" ;;
  *) echo "1.1.1.1 via 192.168.0.1 dev eth0 src 192.168.0.9 uid 0" ;;
esac
EOF
cat >"$bin/getent" <<'EOF'
#!/usr/bin/env bash
echo "$2" >>"${0%/*}/getent.log"
case "$2" in
  192.168.0.40) echo "192.168.0.40    kims-tv.fritz.box" ;;
  192.168.0.1) echo "192.168.0.1     bad<name>" ;;
  *) exit 2 ;;
esac
EOF
chmod +x "$bin/ip" "$bin/getent"
printf '%s\t%s\t%s\t%s\n' 99:99:99:99:99:99 192.168.0.99 1000 old \
  22:22:22:22:22:22 192.168.0.22 "$(( $(date +%s) - 86400 ))" robins-pc >"$TMP/wol-seen.tsv"
echo 02:00:00:00:00:40 >"$TMP/wol-hidden"
printf "aa:bb:cc:dd:ee:0f\tpbkdf2-sha256\$1\$00\$00\n" >"$TMP/wol-passwords"
WEB_WOL="Alex-PC | aa:bb:cc:dd:ee:0f | Gaming PC" WEB_WOL_SCAN=yes \
  RPI_WEB_WOL_SEEN="$TMP/wol-seen.tsv" RPI_WEB_WOL_HIDDEN="$TMP/wol-hidden" RPI_WEB_WOL_PASSWORDS="$TMP/wol-passwords" \
  web_links_script "$TMP/html/services.json" >"$TMP/web-links"
run_links
if command -v python3 >/dev/null 2>&1; then
  wol="$(python3 -c '
import json, sys
for d in json.load(open(sys.argv[1]))["devices"]:
    print("%s|%s|%s|%s|%s|%s|%s|%s|%s" % (d["mac"], d["name"], d["description"], d["ip"], bool(d["seen"]), d["awake"], d["named"], d["hidden"], d["locked"]))
' "$TMP/html/wol.json" 2>&1)" || wol="not JSON: $wol"
  assert_eq "wol.json: WEB_WOL first, then the seen devices, newest first, hidden and locked marked, old ones dropped" \
'aa:bb:cc:dd:ee:0f|Alex-PC|Gaming PC|192.168.0.30|True|False|True|False|True
02:00:00:00:00:40|kims-tv||192.168.0.40|True|True|False|True|False
0c:0c:0c:0c:0c:01|192.168.0.1||192.168.0.1|True|True|False|False|False
22:22:22:22:22:22|robins-pc||192.168.0.22|True|False|False|False|False' "$wol"
else
  skip "wol.json: python3 not installed"
fi
run_links
assert_eq "wol: a known name is not looked up again" 3 "$(grep -c . "$bin/getent.log")"
WEB_WOL="TV | 02:00:00:00:00:40" WEB_WOL_SCAN=no RPI_WEB_WOL_SEEN="$TMP/wol-none.tsv" RPI_WEB_WOL_HIDDEN="$TMP/wol-hidden" \
  web_links_script "$TMP/html/services.json" >"$TMP/web-links"
run_links
assert_contains "wol: without the scan a device of WEB_WOL still gets its dot" '"mac":"02:00:00:00:00:40","name":"TV","description":"","ip":"","seen":"","awake":true' "$(cat "$TMP/html/wol.json")"
assert_eq "wol: ... and nothing is remembered" no "$(test -e "$TMP/wol-none.tsv" && echo yes || echo no)"
WEB_WOL="" WEB_WOL_SCAN=no RPI_WEB_WOL_SEEN="$TMP/wol-seen.tsv" RPI_WEB_WOL_HIDDEN="$TMP/wol-hidden" \
  web_links_script "$TMP/html/services.json" >"$TMP/web-links"
run_links
assert_eq "wol: no wol.json when it is off" no "$(test -e "$TMP/html/wol.json" && echo yes || echo no)"
cp "$TMP/ip.saved" "$bin/ip"

# The wake helper, on a loopback port of its own; the magic packet goes to a stub.
if command -v python3 >/dev/null 2>&1 && command -v curl >/dev/null 2>&1; then
  install -d "$TMP/wol-state"
  wolport=$((20000 + RANDOM % 20000))
  printf '{"devices":[{"mac":"aa:bb:cc:dd:ee:0f"},{"mac":"02:00:00:00:00:41"}]}\n' >"$TMP/wol.json"
  web_wol_script >"$TMP/wol.py"
  sed -i 's/^def wake(mac):/def wake(mac):\n    open(os.environ["WOL_SENT"], "a").write(mac + "\\n")\n    return\n\ndef unused(mac):/' "$TMP/wol.py"
  WOL_SENT="$TMP/wol-sent" STATE_DIRECTORY="$TMP/wol-state" python3 "$TMP/wol.py" "127.0.0.1:$wolport" "$TMP/wol.json" 2>"$TMP/wol.log" &
  wolpid=$!
  for _ in $(seq 50); do curl -s -o /dev/null "http://127.0.0.1:$wolport/" && break; sleep 0.1; done
  wolreq() { curl -s -o /dev/null -w '%{http_code}' -X POST "${@/http:\/\/x\//http://127.0.0.1:$wolport/}"; }
  wolpw() { wolreq -H 'X-Wake: 1' -d "$2" "http://x/wol/02:00:00:00:00:41$1"; }
  assert_eq "helper: wakes a device of wol.json" 200 "$(wolreq -H 'X-Wake: 1' http://x/wol/aa:bb:cc:dd:ee:0f)"
  assert_eq "helper: ... sending its packet" aa:bb:cc:dd:ee:0f "$(cat "$TMP/wol-sent" 2>/dev/null)"
  assert_eq "helper: not without the X-Wake header" 403 "$(wolreq http://x/wol/aa:bb:cc:dd:ee:0f)"
  assert_eq "helper: not a MAC that is not on the page" 404 "$(wolreq -H 'X-Wake: 1' http://x/wol/11:22:33:44:55:66)"
  assert_eq "helper: not /wol/ without a MAC" 404 "$(wolreq -H 'X-Wake: 1' http://x/wol/)"
  assert_eq "helper: not a path under an action" 404 "$(wolreq -H 'X-Wake: 1' http://x/wol/aa:bb:cc:dd:ee:0f/hide/x)"
  assert_eq "helper: not an unknown action" 404 "$(wolreq -H 'X-Wake: 1' http://x/wol/aa:bb:cc:dd:ee:0f/eject)"
  assert_eq "helper: hides a device" 200 "$(wolreq -H 'X-Wake: 1' http://x/wol/aa:bb:cc:dd:ee:0f/hide)"
  assert_eq "helper: ... in its state folder" aa:bb:cc:dd:ee:0f "$(cat "$TMP/wol-state/hidden" 2>/dev/null)"
  assert_eq "helper: shows it again" 200 "$(wolreq -H 'X-Wake: 1' http://x/wol/aa:bb:cc:dd:ee:0f/show)"
  assert_eq "helper: ... emptying the list" "" "$(cat "$TMP/wol-state/hidden" 2>/dev/null)"
  assert_contains "helper: an error is plain text (the page tells it from nginx's error pages)" "text/plain" \
    "$(curl -s -D - -o /dev/null -X POST "http://127.0.0.1:$wolport/wol/aa:bb:cc:dd:ee:0f")"
  assert_eq "password: a device without one wakes without one" 200 "$(wolpw '' '{}')"
  assert_eq "password: the first one is set without a current one" 200 "$(wolpw /password '{"new":"s3cret"}')"
  assert_contains "password: ... stored as a hash, not in plain text" "pbkdf2-sha256\$" "$(cat "$TMP/wol-state/passwords")"
  assert_lacks "password: ... (no s3cret in the file)" "s3cret" "$(cat "$TMP/wol-state/passwords")"
  assert_eq "password: ... readable only by the helper" 600 "$(stat -c %a "$TMP/wol-state/passwords")"
  assert_eq "password: now Wake needs it" 403 "$(wolpw '' '{}')"
  assert_eq "password: ... and refuses a wrong one" 403 "$(wolpw '' '{"password":"nope"}')"
  assert_eq "password: ... and takes the right one" 200 "$(wolpw '' '{"password":"s3cret"}')"
  assert_eq "password: it cannot be changed without the current one" 403 "$(wolpw /password '{"new":"other"}')"
  assert_eq "password: a new one needs 4 characters" 400 "$(wolpw /password '{"password":"s3cret","new":"abc"}')"
  assert_eq "password: other devices stay open" 200 "$(wolreq -H 'X-Wake: 1' http://x/wol/aa:bb:cc:dd:ee:0f)"
  assert_eq "password: a body that is not a JSON object is refused" 400 "$(wolpw '' '[1]')"
  assert_eq "password: removed with the current one and an empty new one" 200 "$(wolpw /password '{"password":"s3cret","new":""}')"
  assert_eq "password: ... then Wake is open again" 200 "$(wolpw '' '{}')"
  wolpw /password '{"new":"s3cret"}' >/dev/null
  out="$(STATE_DIRECTORY="$TMP/wol-state" python3 "$TMP/wol.py" clear-passwords)"
  assert_contains "password: clear-passwords removes every password" "1 device" "$out"
  assert_eq "password: ... so Wake is open again" 200 "$(wolpw '' '{}')"
  kill "$wolpid" 2>/dev/null || true
  wait "$wolpid" 2>/dev/null || true
else
  skip "helper: python3 or curl not available"
fi

printf '#!/usr/bin/env bash\nexit 1\n' >"$bin/docker"
printf '#!/usr/bin/env bash\nexit 2\n' >"$bin/ip"
rm -f "$opt/pihole/docker-compose.yml"
web_links_script "$TMP/html/services.json" >"$TMP/web-links"
assert_ok "script: runs without Docker" run_links
assert_eq "list: empty without Docker or Pi-hole; the address from hostname -I without a route" $'{"host":"rasPi","ip":"192.168.0.10","services":[\n\n],"links":[\n\n]}' "$(cat "$TMP/html/services.json")"
assert_eq "containers: empty without Docker" $'{"containers":[\n\n]}' "$(cat "$TMP/html/containers.json")"

# --- the update check script -----------------------------------------------------
d1="sha256:$(printf '1%.0s' {1..64})" d2="sha256:$(printf '2%.0s' {1..64})" d3="sha256:$(printf '3%.0s' {1..64})"
RPI_SETUP_ROOT="$TMP/checkout"
web_updates_script "$TMP/html/updates.json" >"$TMP/updates"
assert_ok "updates: valid bash" bash -n "$TMP/updates"
assert_contains "updates: writes to the given file" "WU_OUT=$TMP/html/updates.json" "$(cat "$TMP/updates")"

ubin="$TMP/ubin"
install -d "$ubin"
# Containers: web and web2 run the newest nginx, den-watcher an old image,
# built is built on the Pi, pinned is pinned by digest, private cannot be
# asked.
cat >"$ubin/docker" <<EOF
#!/usr/bin/env bash
case "\$1 \$2" in
  'info '*) exit 0 ;;
  'ps -aq') printf '%s\n' a b c d e f ;;
  'inspect -f')
    printf '/web\x1fnginx:stable-alpine\x1fsha256:i1\n'
    printf '/web2\x1fnginx:stable-alpine\x1fsha256:i1\n'
    printf '/den-watcher\x1fghcr.io/programmer-den/den-watcher:main\x1fsha256:i2\n'
    printf '/built\x1fteamspeak-usage\x1fsha256:i3\n'
    printf '/pinned\x1fbusybox@$d1\x1fsha256:i4\n'
    printf '/private\x1fghcr.io/me/private:1\x1fsha256:i5\n' ;;
  'image inspect')
    case "\${*: -1}" in
      sha256:i1) printf 'nginx@$d1 ' ;;
      sha256:i2) printf 'ghcr.io/programmer-den/den-watcher@$d1 ' ;;
      sha256:i4) printf 'busybox@$d1 ' ;;
      sha256:i5) printf 'ghcr.io/me/private@$d3 ' ;;
    esac ;;
esac
EOF
# Registries: a token first (behind a proxy), then the digest of the tag.
cat >"$ubin/curl" <<EOF
#!/usr/bin/env bash
url="\${*: -1}"
echo "\$url \$*" >>"\${0%/*}/curl.log"
case "\$url" in
  https://auth.docker.io/token|https://ghcr.io/token) echo '{"token":"t0k"}'; exit ;;
esac
if [[ "\$*" != *'Bearer t0k'* ]]; then
  realm=https://auth.docker.io/token
  [[ "\$url" != https://ghcr.io/* ]] || realm=https://ghcr.io/token
  printf 'HTTP/1.1 200 Connection established\r\n\r\nHTTP/2 401\r\nwww-authenticate: Bearer realm="%s",service="reg",scope="repository:x:pull"\r\n\r\n' "\$realm"
  exit
fi
case "\$url" in
  https://registry-1.docker.io/v2/library/nginx/manifests/stable-alpine) d=$d1 ;;
  https://ghcr.io/v2/programmer-den/den-watcher/manifests/main) d=$d2 ;;
  *) printf 'HTTP/2 403\r\n\r\n'; exit ;;
esac
printf 'HTTP/2 200\r\nDocker-Content-Digest: %s\r\n\r\n' "\$d"
EOF
cat >"$ubin/apt-get" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  update) echo update >>"${0%/*}/apt.log" ;;
  -s) printf '%s\n' 'Reading package lists...' \
    'Inst libssl3 [3.0.1] (3.0.2 Debian-Security:12/stable-security [arm64])' \
    'Inst curl [7.88.1-10] (7.88.1-11 Debian:12.5/stable [arm64])' \
    'Conf libssl3 (3.0.2 Debian-Security:12/stable-security [arm64])' ;;
esac
EOF
printf '#!/usr/bin/env bash\nexit 0\n' >"$ubin/pihole"
cat >"$ubin/rpi-eeprom-update" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' 'BOOTLOADER: update available' '   CURRENT: Mon 22 Jan 10:41:21 UTC 2024 (1705920081)' \
  '    LATEST: Thu 10 Oct 12:00:00 UTC 2024 (1728561600)' '   RELEASE: default' '' \
  '   VL805_FW: Using bootloader EEPROM' '     VL805: up to date' '   CURRENT: 000138c0 (1)'
exit 1
EOF
chmod +x "$ubin"/*
printf '%s\n' "CORE_VERSION='v6.1'" "GITHUB_CORE_VERSION='v6.2'" 'WEB_VERSION=v6.2' 'GITHUB_WEB_VERSION=v6.2' \
  'FTL_VERSION=v6.1' 'GITHUB_FTL_VERSION=' >"$TMP/pihole-versions"

# rpi-setup itself: a clone of a local "upstream" repository.
gitq() { git -c user.name=Sam -c user.email=sam@example.com -c init.defaultBranch=main "$@" >/dev/null 2>&1; }
gitq init -q --bare "$TMP/upstream.git"
gitq clone -q "$TMP/upstream.git" "$TMP/checkout"
gitq -C "$TMP/checkout" commit -q --allow-empty -m one
gitq -C "$TMP/checkout" push -q -u origin HEAD:main
head="$(git -C "$TMP/checkout" rev-parse --short=7 HEAD)"

run_updates() { PATH="$ubin:$PATH" WU_PIHOLE_VERSIONS="$TMP/pihole-versions" bash "$TMP/updates"; }
assert_ok "updates: runs" run_updates
updates="$(cat "$TMP/html/updates.json" 2>/dev/null || true)"
if command -v python3 >/dev/null 2>&1; then
  summary="$(python3 -c '
import json, sys
d = json.load(open(sys.argv[1]))
print("checked" if d["checked"].endswith("Z") else d["checked"])
for u in d["items"]:
    extra = u.get("image") or u.get("branch") or ""
    if u["kind"] == "apt":
        extra = "%s %s %s" % (u["count"], u["security"], ",".join(u["packages"]))
    print("%s|%s|%s|%s|%s|%s" % (u["name"], u["kind"], u["current"][:12], u["latest"][:12], u["update"], extra))
' "$TMP/html/updates.json" 2>&1)" || summary="not JSON: $summary"
  expected="checked
rpi-setup|git|$head|$head|False|main
Pi-hole|pihole|Core v6.1, W|Core v6.2, W|True|
EEPROM firmware|eeprom|Mon 22 Jan 1|Thu 10 Oct 1|True|
den-watcher|container|sha256:11111|sha256:22222|True|ghcr.io/programmer-den/den-watcher:main
private|container|sha256:33333||None|ghcr.io/me/private:1
web|container|sha256:11111|sha256:11111|False|nginx:stable-alpine
web2|container|sha256:11111|sha256:11111|False|nginx:stable-alpine
OS packages|apt|||True|2 1 libssl3,curl"
  assert_eq "updates: rpi-setup, Pi-hole, the bootloader, the containers by name and the OS packages" "$expected" "$summary"
else
  skip "updates: python3 not installed"
fi
assert_contains "updates: a Pi-hole part without a newest version is left out" '"latest":"Core v6.2, Web v6.2"' "$updates"
assert_eq "updates: each image is asked once" 1 "$(grep -c 'nginx/manifests/stable-alpine .*Bearer' "$ubin/curl.log")"
assert_eq "updates: the package lists are refreshed first" update "$(cat "$ubin/apt.log" 2>/dev/null)"
assert_lacks "updates: an image built on the Pi is left out" '"built"' "$updates"
assert_lacks "updates: an image pinned by digest is left out" '"pinned"' "$updates"
# With Pi-hole in its container (the native install stays, stopped) the
# container row is the only Pi-hole row.
install -d "$opt/pihole"; touch "$opt/pihole/docker-compose.yml"
PATH="$ubin:$PATH" WU_PIHOLE_VERSIONS="$TMP/pihole-versions" RPI_SETUP_CONTAINER_ROOT="$opt" bash "$TMP/updates"
assert_lacks "updates: no native Pi-hole row while Pi-hole runs in its container" '"kind":"pihole"' "$(cat "$TMP/html/updates.json")"
rm -f "$opt/pihole/docker-compose.yml"

gitq clone -q "$TMP/upstream.git" "$TMP/other"
gitq -C "$TMP/other" commit -q --allow-empty -m two
gitq -C "$TMP/other" push -q origin main
latest="$(git -C "$TMP/other" rev-parse --short=7 HEAD)"
run_updates
assert_contains "updates: a newer commit upstream is an update" \
  "\"name\":\"rpi-setup\",\"kind\":\"git\",\"current\":\"$head\",\"latest\":\"$latest\",\"update\":true" \
  "$(cat "$TMP/html/updates.json")"
gitq -C "$TMP/checkout" pull -q
gitq -C "$TMP/checkout" commit -q --allow-empty -m three
run_updates
assert_contains "updates: a checkout ahead of upstream is up to date" '"latest":"'"$latest"'","update":false' \
  "$(grep '"kind":"git"' "$TMP/html/updates.json")"

printf '#!/usr/bin/env bash\nexit 1\n' >"$ubin/docker"
printf '#!/usr/bin/env bash\nexit 0\n' >"$ubin/apt-get"
rm -f "$ubin/pihole" "$ubin/rpi-eeprom-update"
RPI_SETUP_ROOT="$TMP/no-checkout"
web_updates_script "$TMP/html/updates.json" >"$TMP/updates"
assert_ok "updates: runs without Docker, Pi-hole, a bootloader or a checkout" run_updates
assert_eq "updates: then only the OS packages, all current" \
  $'{"name":"OS packages","kind":"apt","current":"","latest":"","update":false,"count":0,"security":0,"packages":[]}\n]}' \
  "$(sed '1d' "$TMP/html/updates.json")"

finish_tests
