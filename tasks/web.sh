#!/usr/bin/env bash
# Task: web - nginx web server serving a simple index page.
# Settings: WEB_* in config/rpi-setup.env (names in config/tasks/web.env).
set -euo pipefail
. "$RPI_SETUP_ROOT/lib/containers.sh"

TASKS+=("web|nginx with a start page on port 80 linking the web pages on this Pi")

run_web() {
  : "${WEB_TITLE:=Raspberry Pi}" "${WEB_DOCKER:=no}" "${WEB_UPDATES:=yes}" "${WEB_WOL_SCAN:=yes}"
  [[ -z "${WEB_PORT:-}" ]] || require_port WEB_PORT
  setting_on WEB_UPDATES || :  # dies unless yes or no
  setting_on WEB_WOL_SCAN || :
  [[ "$WEB_TITLE" != *[\<\>\&]* ]] || die "WEB_TITLE cannot contain <, > or & (got '$WEB_TITLE')"
  local err
  err="$(web_links_run_custom_parse "${WEB_LINKS:-}" 2>&1 >/dev/null)" || die "WEB_LINKS: $err"
  err="$(web_links_run_wol_parse "${WEB_WOL:-}" 2>&1 >/dev/null)" || die "WEB_WOL: $err"
  if setting_on WEB_DOCKER; then run_web_container; return; fi
  container_leave web
  local site=/etc/nginx/sites-available/default owner want cur
  want="$(web_port "$(nginx_site_port "$site" || true)")"

  if ! apt_installed nginx; then
    owner="$(port_owner 80)" || owner=""
    if [[ -n "$owner" ]]; then
      # Something else holds port 80. nginx's postinst would fail to start on
      # it and abort the install, so keep the service down during install
      # and move the default site elsewhere.
      info "Port 80 is used by '$owner'; nginx will listen on $want instead"
      local own_policy=0 prev_trap=""
      if [[ ! -e /usr/sbin/policy-rc.d ]]; then
        printf '#!/bin/sh\nexit 101\n' >/usr/sbin/policy-rc.d
        chmod 0755 /usr/sbin/policy-rc.d
        own_policy=1
        # Left in place, the file would stop every apt package from starting
        # its service, so an interrupted run removes it too: in front of the
        # EXIT trap setup.sh set (its log), which stays.
        web_exit_trap prev_trap
        # shellcheck disable=SC2064 # expanded now on purpose
        trap "rm -f /usr/sbin/policy-rc.d${prev_trap:+; $prev_trap}" EXIT
      fi
      local rc=0
      apt_install nginx || rc=$?
      if [[ $own_policy -eq 1 ]]; then
        rm -f /usr/sbin/policy-rc.d
        # shellcheck disable=SC2064  # the saved trap string is put back as it was
        if [[ -n "$prev_trap" ]]; then trap "$prev_trap" EXIT; else trap - EXIT; fi
      fi
      [[ $rc -eq 0 ]] || die 'nginx install failed'
    else
      apt_install nginx
    fi
  fi

  cur="$(nginx_site_port "$site")" ||
    die "nginx's default site $site is missing, but the start page is served from it. Restore it with: sudo apt-get install --reinstall -o Dpkg::Options::=--force-confmiss nginx-common"
  if [[ -n "$cur" && "$want" != "$cur" ]]; then
    owner="$(port_owner "$want")" || owner=""
    if [[ -n "$owner" && "$owner" != nginx ]]; then
      die "Port $want is already used by '$owner'; set WEB_PORT to a free port"
    fi
    nginx_move_port "$site" "$cur" "$want"
    info "nginx moved from port $cur to $want"
  fi

  web_index_page /var/www/html/index.html
  web_wol_install /var/www/html
  web_links_install /var/www/html
  web_updates_install /var/www/html
  web_wol_nginx_native "$site"

  nginx -t -q || die "nginx configuration test failed; check $site"
  systemctl enable --now nginx
  systemctl reload nginx 2>/dev/null || systemctl restart nginx
  web_links_refresh

  say "nginx running - open $(service_url "$(nginx_site_port "$site")") in your browser"
}

# Sets $1 to the command of the current EXIT trap (setup.sh's stop_log), or
# to nothing. Not in $( ): a subshell has no traps to print.
web_exit_trap() {
  local -n _web_exit_trap="$1"
  local t
  t="$(trap -p EXIT)"
  t="${t#trap -- \'}"
  t="${t%\' EXIT}"
  _web_exit_trap="${t//\'\\\'\'/\'}"
}

# The line that marks the start page as rpi-setup's (second line of the
# page). The page is rewritten while it holds it and left alone once it is
# removed. Pages written before the marker existed are told apart by their
# footer line (RPI_WEB_PAGE_OLD_FOOTER) and marked once, with a copy of the old
# page kept next to them.
RPI_WEB_PAGE_MARK='<!-- Written by rpi-setup (tasks/web.sh). Remove this line to keep your own edits to this page. -->'
RPI_WEB_PAGE_OLD_FOOTER='<footer>Provisioned by <a href="https://github.com/Programmer-Den/rpi-setup">rpi-setup</a>.'

# The page is (re)written while it is ours (it holds RPI_WEB_PAGE_MARK) or
# missing; a page you put there yourself, or ours without the marker line,
# is never overwritten. Either way the service list next to it
# (services.json) is kept up to date by web_links_install.
web_index_page() {
  local f="$1" page
  if [[ -f "$f" ]] && ! grep -qF "$RPI_WEB_PAGE_MARK" "$f"; then
    if ! grep -qF "$RPI_WEB_PAGE_OLD_FOOTER" "$f"; then
      info "$f is your own page; leaving it alone"
      return
    fi
    # A page from before the marker: rewritten this once, with the old one
    # kept in case it was edited.
    cp -p "$f" "$f.old"
    info "$f was written by an older rpi-setup; the old page is kept as $f.old"
  fi
  page="$(web_index_html)"
  page="${page//@MARK@/"$RPI_WEB_PAGE_MARK"}"
  printf '%s\n' "${page//@TITLE@/"$WEB_TITLE"}" | write_if_changed "$f" 0644 || true
}

# The start page, with @TITLE@ for WEB_TITLE. It follows the browser's light
# or dark setting, lists the web pages from services.json, linked on the
# address the page was opened with, and the Docker containers from
# containers.json (both re-read every 30 seconds).
web_index_html() {
  cat "$RPI_SETUP_ROOT/templates/web/index.html"
}

# --- Service list (services.json for the start page) ----------------------

RPI_WEB_LINKS_SCRIPT=/usr/local/sbin/rpi-setup-web-links
RPI_WEB_LINKS_UNIT=rpi-setup-web-links

# Install the script that writes $1/services.json and $1/containers.json, and
# a timer that runs it every minute.
web_links_install() {
  local out="$1/services.json" units=0
  install -m 0755 -d "$(dirname "$RPI_WEB_LINKS_SCRIPT")"
  web_links_script "$out" | write_if_changed "$RPI_WEB_LINKS_SCRIPT" 0755 || true
  printf '%s\n' \
    '[Unit]' \
    'Description=List the web pages on this Pi for the start page (tasks/web.sh)' \
    'After=docker.service pihole-FTL.service' \
    '' \
    '[Service]' \
    'Type=oneshot' \
    "ExecStart=$RPI_WEB_LINKS_SCRIPT" \
    'Nice=10' \
    'PrivateTmp=yes' \
    'ProtectHome=read-only' \
    'NoNewPrivileges=yes' |
    write_if_changed "/etc/systemd/system/$RPI_WEB_LINKS_UNIT.service" && units=1
  printf '%s\n' \
    '[Unit]' \
    'Description=Refresh the start page service list every minute' \
    '' \
    '[Timer]' \
    'OnBootSec=30s' \
    'OnUnitActiveSec=1min' \
    'AccuracySec=10s' \
    '' \
    '[Install]' \
    'WantedBy=timers.target' |
    write_if_changed "/etc/systemd/system/$RPI_WEB_LINKS_UNIT.timer" && units=1
  if [[ $units -eq 1 ]]; then
    systemctl daemon-reload
    systemctl restart "$RPI_WEB_LINKS_UNIT.timer" 2>/dev/null || true
  fi
  systemctl enable --now "$RPI_WEB_LINKS_UNIT.timer"
}

# Write the lists now, once the services are up, instead of within a minute.
web_links_refresh() {
  "$RPI_WEB_LINKS_SCRIPT" || warn "Could not write the lists for the start page yet; the timer tries again every minute"
}

# Print the standalone service list script writing to $1: the web_links_run_*
# functions below plus the helpers they use from lib/common.sh, so the unit
# tests exercise the very code the timer runs.
web_links_script() {
  printf '#!/usr/bin/env bash\n'
  printf '# Written by rpi-setup (tasks/web.sh): lists the web pages on this Pi for\n'
  printf '# the start page. Re-run "sudo bash setup.sh web" instead of editing this file.\n'
  printf 'set -euo pipefail\n'
  printf 'WL_OUT=%q\n' "$1"
  printf 'WL_DONE=%q\n' "${RPI_SETUP_DONE_FILE:-/var/lib/rpi-setup/tasks.done}"
  printf 'WL_TASKS=%q\n' "$(printf '%s\n' "${TASKS[@]}")"
  printf 'WL_LINKS=%q\n' "${WEB_LINKS:-}"
  printf 'WL_WOL=%q\n' "${WEB_WOL:-}"
  printf 'WL_WOL_SCAN=%q\n' "$(web_wol_scan_on && echo yes || echo no)"
  printf 'WL_SEEN=%q\n' "$RPI_WEB_WOL_SEEN"
  printf 'WL_HIDDEN=%q\n' "$RPI_WEB_WOL_HIDDEN"
  printf 'WL_PASSWORDS=%q\n' "$RPI_WEB_WOL_PASSWORDS"
  declare -f have container_dir task_in_container pihole_ftl pihole_web_ports write_if_changed \
    web_links_run_json web_links_run_known web_links_run_ports web_links_run_ip web_links_run_http \
    web_links_run_entry web_links_run_custom_parse web_links_run_custom web_links_run_list web_links_run_containers web_links_run_tasks web_links_run_teamspeak \
    web_links_run_wol_parse web_links_run_wol_neigh web_links_run_wol_seen web_links_run_wol web_links_run_wol_entry \
    web_links_run
  printf 'web_links_run\n'
}

# --- Code of the service list script (uses only WL_* variables, plain tools
# and the lib/common.sh helpers named in web_links_script) ----------------

# $1 as a JSON string: quotes and backslashes escaped, control characters
# dropped.
web_links_run_json() {
  local s="${1//[[:cntrl:]]/}"
  s="${s//\\/\\\\}"
  printf '"%s"' "${s//\"/\\\"}"
}

# Name, description and path (tab separated) of a container an rpi-setup task
# runs, "-" for one that is not a web page (or listed on its own), or exit 1
# for any other container.
web_links_run_known() {
  case "$1" in
    netalertx) printf 'NetAlertX\tWhich devices are on the network, and when\t/\n' ;;
    den-watcher) printf 'Den-Watcher\tCPU, memory, temperature and disks of this Pi, with their history\t/\n' ;;
    pihole|web|teamspeak|teamspeak-usage|samba|gateway) printf -- '-\n' ;;
    *) return 1 ;;
  esac
}

# TCP ports container $1 offers on the LAN, one per line as "port" or, for a
# port published on one address only, "port address" (an IPv6 address in
# brackets): the ports Docker publishes (not those bound to localhost only),
# and for NetAlertX on the host network its PORT setting.
web_links_run_ports() {
  if [[ "$1" == netalertx ]]; then
    sed -nE 's/^[[:space:]]*PORT:[[:space:]]*"?([0-9]+)"?[[:space:]]*$/\1/p' \
      "$(container_dir netalertx)/docker-compose.yml" 2>/dev/null | head -n1
    return 0
  fi
  docker port "$1" 2>/dev/null |
    sed -nE '/-> (127\.|\[::1\])/d; s#^[0-9]+/tcp -> (.*):([0-9]+)$#\2 \1#p; s/ (0\.0\.0\.0|\[::\])$//' |
    awk '!seen[$1]++'
}

# The Pi's LAN address: the source address of its default route (no packet
# is sent), else the first address "hostname -I" reports, else nothing.
web_links_run_ip() {
  local addr
  addr="$(ip -4 route get 1.1.1.1 2>/dev/null | sed -nE 's/.* src ([0-9.]+).*/\1/p' | head -n1)" || addr=""
  [[ -n "$addr" ]] || addr="$(hostname -I 2>/dev/null | awk '{print $1}')" || addr=""
  printf '%s\n' "$addr"
}

# HTTP status code of http://$3:$1$2 ($3: the address the port is published
# on, 127.0.0.1 when it is on every address), "000" when nothing answers.
web_links_run_http() {
  local code
  code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 4 \
    "http://${3:-127.0.0.1}:$1${2%%#*}" 2>/dev/null)" || true
  printf '%s\n' "${code:-000}"
}

# Print one service as a JSON object: name $1, description $2, port $3, path
# $4. With $5=probe it is listed only if it answers HTTP; $6 is the address
# the port is published on, if only one. Returns 1 if it was left out: a bad
# port, a port already listed, or no answer to a probe. Uses the caller's
# "seen" and "sep".
web_links_run_entry() {
  local name="${1:0:60}" desc="${2:0:160}" port="$3" path="${4:-/}" mode="${5:-}" addr="${6:-}" up=null code
  local path_re='^/[A-Za-z0-9._~/?#=&%:@+,;!-]*$' addr_re='^[][0-9A-Za-z.:]*$'
  [[ "$port" =~ ^[0-9]{1,5}$ ]] && (( 10#$port >= 1 && 10#$port <= 65535 )) || return 1
  port=$((10#$port))
  [[ -z "${seen[$port]:-}" ]] || return 1
  [[ "$path" =~ $path_re ]] || path=/
  [[ "$addr" =~ $addr_re ]] || addr=""
  if have curl; then
    code="$(web_links_run_http "$port" "$path" "$addr")"
    if [[ "$code" == 000 ]]; then up=false; else up=true; fi
  fi
  [[ "$mode" != probe || "$up" != false ]] || return 1
  seen[$port]=1
  printf '%s{"name":%s,"description":%s,"port":%s,"path":%s,"up":%s}' "$sep" \
    "$(web_links_run_json "$name")" "$(web_links_run_json "$desc")" "$port" \
    "$(web_links_run_json "$path")" "$up"
  sep=$',\n'
}

# The links of WEB_LINKS ($1), one per line as "name<TAB>url<TAB>description":
# entries separated by ";", each "name | address | description" (the
# description is optional), the address an http(s) URL or "host:port" (taken
# as http). Prints why on stderr and returns 1 at the first bad entry,
# after the good ones before it.
web_links_run_custom_parse() {
  local entry name url desc n=0 entries=()
  local url_re='^https?://([A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?|\[[0-9A-Fa-f:.]+\])(:[0-9]{1,5})?(/[A-Za-z0-9._~/?#=&%:@+,!-]*)?$'
  IFS=';' read -ra entries <<<"$1"
  for entry in "${entries[@]}"; do
    [[ "$entry" =~ [^[:space:]] ]] || continue
    n=$((n + 1))
    IFS='|' read -r name url desc <<<"$entry"
    [[ "$desc" != *'|'* ]] || { printf 'entry %s has more than 3 parts: %s\n' "$n" "$entry" >&2; return 1; }
    name="$(printf '%s' "$name" | tr -d '[:cntrl:]' | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')"
    url="$(printf '%s' "$url" | tr -d '[:cntrl:]' | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')"
    desc="$(printf '%s' "$desc" | tr -d '[:cntrl:]' | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')"
    [[ -n "$name" && -n "$url" ]] ||
      { printf 'entry %s needs "name | address | description": %s\n' "$n" "$entry" >&2; return 1; }
    [[ "$url" == *://* ]] || url="http://$url"
    [[ "$url" =~ $url_re ]] ||
      { printf 'entry %s: "%s" is not an http(s) address like 192.168.1.20:5000 or https://nas.local/\n' "$n" "$url" >&2; return 1; }
    [[ -z "${BASH_REMATCH[3]}" ]] || (( 10#${BASH_REMATCH[3]#:} >= 1 && 10#${BASH_REMATCH[3]#:} <= 65535 )) ||
      { printf 'entry %s: port %s is not between 1 and 65535\n' "$n" "${BASH_REMATCH[3]#:}" >&2; return 1; }
    (( n <= 20 )) || { printf 'at most 20 links (got more)\n' >&2; return 1; }
    printf '%s\t%s\t%s\n' "${name:0:60}" "$url" "${desc:0:160}"
  done
}

# Print the "links" of services.json: every WEB_LINKS entry (WL_LINKS) with
# "up" true when anything answers HTTP(S) at its address (a self-signed
# certificate counts), false when nothing does, null without curl. All
# addresses are asked at once, so devices that are off cost 3 s, not 3 s each.
web_links_run_custom() {
  local sep="" name url desc up i=0 n tmp
  local -a lnames=() lurls=() ldescs=()
  while IFS=$'\t' read -r name url desc; do
    lnames+=("$name") lurls+=("$url") ldescs+=("$desc")
  done < <(web_links_run_custom_parse "${WL_LINKS:-}" 2>/dev/null || true)
  n=${#lurls[@]}
  [[ $n -gt 0 ]] || return 0
  tmp="$(mktemp -d)"
  if have curl; then
    for ((i = 0; i < n; i++)); do
      curl -gks -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 3 \
        "${lurls[i]%%#*}" >"$tmp/$i" 2>/dev/null &
    done
    wait
  fi
  for ((i = 0; i < n; i++)); do
    up=null
    if have curl; then
      up=true
      [[ "$(cat "$tmp/$i" 2>/dev/null)" =~ ^[1-5][0-9][0-9]$ ]] || up=false
    fi
    printf '%s{"name":%s,"description":%s,"url":%s,"up":%s}' "$sep" "$(web_links_run_json "${lnames[i]}")" \
      "$(web_links_run_json "${ldescs[i]}")" "$(web_links_run_json "${lurls[i]}")" "$up"
    sep=$',\n'
  done
  rm -rf "$tmp"
}

# Print services.json: Pi-hole (in its container or on the host), then every
# running container, sorted by name, from one "docker inspect" of their
# labels. A container's rpi-setup.link.* labels win; rpi-setup's own
# containers have a name and description; any other container is listed
# with the first published port that answers HTTP.
web_links_run_list() {
  local -A seen=()
  local sep="" name port addr known title desc path hide lport lname lpath ldesc fmt
  printf '{"host":%s,"ip":%s,"services":[\n' "$(web_links_run_json "$(hostname 2>/dev/null || true)")" \
    "$(web_links_run_json "$(web_links_run_ip)")"
  if task_in_container pihole || systemctl is-active --quiet pihole-FTL 2>/dev/null; then
    port="$(pihole_web_ports | head -n1)"
    [[ -z "$port" ]] ||
      web_links_run_entry Pi-hole 'Blocks ads and trackers for every device on the network' "$port" /admin/ || true
  fi
  if [[ "${WL_DOCKER:-0}" -eq 1 ]]; then
    fmt=$'{{.Name}}\x1f{{index .Config.Labels "rpi-setup.link"}}\x1f{{index .Config.Labels "rpi-setup.link.port"}}\x1f'
    fmt+=$'{{index .Config.Labels "rpi-setup.link.name"}}\x1f{{index .Config.Labels "rpi-setup.link.path"}}\x1f'
    fmt+='{{index .Config.Labels "rpi-setup.link.description"}}'
    while IFS=$'\x1f' read -r name hide lport lname lpath ldesc; do
      name="${name#/}"
      [[ -n "$name" ]] || continue
      [[ ! "${hide,,}" =~ ^(no|off|false|0)$ ]] || continue
      if [[ -n "$lport" ]]; then
        web_links_run_entry "${lname:-$name}" "$ldesc" "$lport" "${lpath:-/}" || true
        continue
      fi
      if known="$(web_links_run_known "$name")"; then
        [[ "$known" != - ]] || continue
        IFS=$'\t' read -r title desc path <<<"$known"
        port="" addr=""
        read -r port addr < <(web_links_run_ports "$name" | head -n1) || true
        web_links_run_entry "$title" "$desc" "$port" "$path" '' "$addr" || true
        continue
      fi
      while read -r port addr; do
        ! web_links_run_entry "$name" '' "$port" / probe "${addr:-}" || break
      done < <(web_links_run_ports "$name")
    done < <(docker ps -q 2>/dev/null | xargs -r docker inspect -f "$fmt" 2>/dev/null | sed 's/<no value>//g' | sort)
  fi
  printf '\n],"links":[\n'
  web_links_run_custom
  printf '\n]}\n'
}

# Print containers.json: every container, running or not, by name, with its
# image, state, health, restart count, network mode and the ports it
# publishes. Start and stop are timestamps (the page works out the uptime),
# so the file only changes when a container does.
web_links_run_containers() {
  local fmt name image state health started finished restarts net ports p host ip sep="" list
  printf '{"containers":[\n'
  if [[ "${WL_DOCKER:-0}" -eq 1 ]]; then
    # Written for Docker's raw JSON (HostIp, a missing Health key), which
    # "docker inspect" falls back to when the template does not fit its types.
    fmt=$'{{.Name}}\x1f{{.Config.Image}}\x1f{{.State.Status}}\x1f{{with index .State "Health"}}{{index . "Status"}}{{end}}\x1f'
    fmt+=$'{{.State.StartedAt}}\x1f{{.State.FinishedAt}}\x1f{{.RestartCount}}\x1f{{.HostConfig.NetworkMode}}\x1f'
    # shellcheck disable=SC2016 # Go template variables, not shell ones.
    fmt+='{{range $p, $b := .NetworkSettings.Ports}}{{range $b}}{{.HostIp}}:{{.HostPort}}>{{$p}} {{end}}{{end}}'
    while IFS=$'\x1f' read -r name image state health started finished restarts net ports; do
      [[ -n "$name" ]] || continue
      [[ "$restarts" =~ ^[0-9]+$ ]] || restarts=0
      # Ports as "8090:9393/tcp", once each (IPv4 and IPv6 bindings are the same
      # port), without those bound to localhost only.
      list=""
      for p in $ports; do
        host="${p%%>*}"
        ip="${host%:*}"
        [[ "$ip" != 127.* && "$ip" != ::1 ]] || continue
        p="$(web_links_run_json "${host##*:}:${p#*>}")"
        [[ ",$list," == *",$p,"* ]] || list+="${list:+,}$p"
      done
      # "2026-10-03T09:55:01.123456789Z" -> "2026-10-03T09:55:01Z"; Docker
      # reports year 1 for a time that never happened.
      started="${started%%.*}" finished="${finished%%.*}"
      started="${started%Z}" finished="${finished%Z}"
      [[ -n "$started" && "$started" != 0001-* ]] && started+=Z || started=""
      [[ -n "$finished" && "$finished" != 0001-* ]] && finished+=Z || finished=""
      printf '%s{"name":%s,"image":%s,"state":%s,"health":%s,"started":%s,"finished":%s,"restarts":%s,"network":%s,"ports":[%s]}' \
        "$sep" "$(web_links_run_json "${name#/}")" "$(web_links_run_json "$image")" \
        "$(web_links_run_json "$state")" "$(web_links_run_json "$health")" \
        "$(web_links_run_json "$started")" "$(web_links_run_json "$finished")" \
        "$((10#$restarts))" "$(web_links_run_json "$net")" "$list"
      sep=$',\n'
    done < <(docker ps -aq 2>/dev/null | xargs -r docker inspect -f "$fmt" 2>/dev/null | sort)
  fi
  printf '\n]}\n'
}

# Print tasks.json: the rpi-setup tasks that finished on this Pi (setup.sh
# records them in $WL_DONE), by name, with their description from WL_TASKS
# ("name|description" lines). The web task is always listed: it wrote the page.
web_links_run_tasks() {
  local sep="" name line desc
  printf '{"tasks":[\n'
  while IFS= read -r name; do
    [[ "$name" =~ ^[a-z0-9_-]+$ ]] || continue
    desc=""
    while IFS= read -r line; do
      [[ "${line%%|*}" != "$name" ]] || desc="${line#*|}"
    done <<<"$WL_TASKS"
    printf '%s{"name":%s,"description":%s}' "$sep" "$(web_links_run_json "$name")" "$(web_links_run_json "$desc")"
    sep=$',\n'
  done < <({ cat "$WL_DONE" 2>/dev/null || true; echo web; } | sort -u)
  printf '\n]}\n'
}

# Copy the TeamSpeak usage summary (teamspeak task, TEAMSPEAK_USAGE) to
# teamspeak.json next to $WL_OUT while its logger keeps it fresh (it rewrites
# it every minute), else remove it so the page hides the section.
web_links_run_teamspeak() {
  local src dest="${WL_OUT%/*}/teamspeak.json"
  src="$(container_dir teamspeak)/usage/data/usage.json"
  if [[ -f "$src" && -n "$(find "$src" -mmin -10 2>/dev/null)" ]]; then
    write_if_changed "$dest" 0644 <"$src" || true
  else
    rm -f "$dest"
  fi
}

# Write the lists to $WL_OUT, and containers.json, tasks.json,
# teamspeak.json and wol.json next to it; each file only changes when its list does.
# WL_DOCKER says once whether Docker answers.
web_links_run() {
  WL_DOCKER=0
  if have docker && docker info >/dev/null 2>&1; then WL_DOCKER=1; fi
  web_links_run_list | write_if_changed "$WL_OUT" 0644 || true
  web_links_run_containers | write_if_changed "${WL_OUT%/*}/containers.json" 0644 || true
  web_links_run_tasks | write_if_changed "${WL_OUT%/*}/tasks.json" 0644 || true
  web_links_run_teamspeak
  if [[ "${WL_WOL_SCAN:-no}" == yes || -n "${WL_WOL//[[:space:];]/}" ]]; then
    web_links_run_wol | write_if_changed "${WL_OUT%/*}/wol.json" 0644 || true
  else
    rm -f "${WL_OUT%/*}/wol.json"
  fi
}

# --- Wake-on-LAN (wol.json and the wake helper for the start page) ----------

RPI_WEB_WOL_SCRIPT=/usr/local/sbin/rpi-setup-wol
RPI_WEB_WOL_UNIT=rpi-setup-wol
# Loopback only; native nginx and the container (host network) both reach it.
RPI_WEB_WOL_ADDR=127.0.0.1:9199
RPI_WEB_WOL_SNIPPET=/etc/nginx/snippets/rpi-setup-wol.conf
RPI_WEB_WOL_SEEN=/var/lib/rpi-setup/wol-seen.tsv
# Devices hidden on the page and password hashes; the wake helper keeps them
# (its StateDirectory).
RPI_WEB_WOL_HIDDEN=/var/lib/rpi-setup-wol/hidden
RPI_WEB_WOL_PASSWORDS=/var/lib/rpi-setup-wol/passwords

# True when the Wake tab is wanted: devices in WEB_WOL or WEB_WOL_SCAN=yes.
web_wol_on() {
  [[ -n "${WEB_WOL:-}" && -n "${WEB_WOL//[[:space:];]/}" ]] || web_wol_scan_on
}

# WEB_WOL_SCAN, empty meaning yes.
web_wol_scan_on() {
  local WEB_WOL_SCAN="${WEB_WOL_SCAN:-yes}"
  setting_on WEB_WOL_SCAN
}

# The devices of WEB_WOL ($1), one per line as "mac<TAB>name<TAB>description":
# entries separated by ";", each "name | MAC address | description" (the
# description is optional; the MAC with ":" or "-", printed lower case with
# ":"). Prints why on stderr and returns 1 at the first bad entry.
web_links_run_wol_parse() {
  local entry name mac desc n=0 entries=()
  IFS=';' read -ra entries <<<"$1"
  for entry in "${entries[@]}"; do
    [[ "$entry" =~ [^[:space:]] ]] || continue
    n=$((n + 1))
    IFS='|' read -r name mac desc <<<"$entry"
    [[ "$desc" != *'|'* ]] || { printf 'entry %s has more than 3 parts: %s\n' "$n" "$entry" >&2; return 1; }
    name="$(printf '%s' "$name" | tr -d '[:cntrl:]' | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')"
    mac="$(printf '%s' "$mac" | tr -d '[:space:]' | tr 'A-F-' 'a-f:')"
    desc="$(printf '%s' "$desc" | tr -d '[:cntrl:]' | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')"
    [[ -n "$name" && -n "$mac" ]] ||
      { printf 'entry %s needs "name | MAC address | description": %s\n' "$n" "$entry" >&2; return 1; }
    [[ "$mac" =~ ^([0-9a-f]{2}:){5}[0-9a-f]{2}$ ]] ||
      { printf 'entry %s: "%s" is not a MAC address like aa:bb:cc:dd:ee:ff\n' "$n" "$mac" >&2; return 1; }
    (( n <= 50 )) || { printf 'at most 50 devices (got more)\n' >&2; return 1; }
    printf '%s\t%s\t%s\n' "$mac" "${name:0:60}" "${desc:0:160}"
  done
}

# The neighbor table of the default route's interface, one "ip lladdr mac
# state" line per device with a MAC address.
web_links_run_wol_neigh() {
  local dev
  dev="$(ip -4 route show default 2>/dev/null | sed -nE 's/.* dev ([^ ]+).*/\1/p' | head -n1)" || dev=""
  [[ -z "$dev" ]] || ip -4 neigh show dev "$dev" 2>/dev/null | awk '$2 == "lladdr" {print $1, $2, $3, $NF}'
}

# Remember the devices the Pi sees on its LAN (web_links_run_wol_neigh) in
# $WL_SEEN as "mac<TAB>ip<TAB>epoch<TAB>name" named by reverse DNS (Pi-hole, the router) when it knows them. Kept 90 days,
# at most 200. Prints the MACs that answer right now, one per line.
web_links_run_wol_seen() {
  local now ip mac state name t old_ip old_name
  local -A seen_ip=() seen_name=() seen_t=()
  now="$(date +%s)"
  if [[ -f "$WL_SEEN" ]]; then
    while IFS=$'\t' read -r mac ip t name; do
      [[ "$mac" =~ ^([0-9a-f]{2}:){5}[0-9a-f]{2}$ && "$t" =~ ^[0-9]+$ ]] || continue
      (( now - t < 90 * 86400 )) || continue
      seen_ip[$mac]="$ip" seen_name[$mac]="$name" seen_t[$mac]="$t"
    done <"$WL_SEEN"
  fi
  while read -r ip _ mac state; do
    mac="${mac,,}"
    [[ "$mac" =~ ^([0-9a-f]{2}:){5}[0-9a-f]{2}$ && "$mac" != 00:00:00:00:00:00 ]] || continue
    old_ip="${seen_ip[$mac]:-}" old_name="${seen_name[$mac]:-}"
    name="$old_name"
    # shortcut: looked up once per new address, so a name added to DNS later
    # shows up when the address changes; look up again by age if that matters.
    if [[ "$ip" != "$old_ip" ]]; then
      name="$(timeout 2 getent hosts "$ip" 2>/dev/null | awk '{print $2; exit}')" || name=""
      name="${name%%.*}"
      [[ "$name" =~ ^[A-Za-z0-9_-]{1,60}$ ]] || name=""
    fi
    seen_ip[$mac]="$ip" seen_name[$mac]="$name" seen_t[$mac]="$now"
    [[ "$state" == STALE ]] || printf '%s\n' "$mac"
  done < <(web_links_run_wol_neigh)
  for mac in "${!seen_t[@]}"; do
    printf '%s\t%s\t%s\t%s\n' "$mac" "${seen_ip[$mac]}" "${seen_t[$mac]}" "${seen_name[$mac]}"
  done | sort -t$'\t' -k3,3nr -k1,1 | head -n 200 | write_if_changed "$WL_SEEN" 0600 || true
}

# Print wol.json: the devices of WEB_WOL (WL_WOL) first, then, with
# WL_WOL_SCAN=yes, every other device seen on the LAN in the last 90 days,
# the most recently seen first. "awake" is true while it answers the Pi,
# "hidden" while its MAC is in $WL_HIDDEN (the page's Hide button), "locked"
# while it has a password in $WL_PASSWORDS.
web_links_run_wol() {
  local sep="" mac name desc ip t seen awake_list=""
  local -A named=() last_ip=() last_t=() last_name=() hidden=() locked=()
  if [[ "${WL_WOL_SCAN:-no}" == yes ]]; then
    awake_list=" $(web_links_run_wol_seen | tr '\n' ' ')"
  else
    # Nothing is remembered, but the devices of WEB_WOL still get their dot.
    awake_list=" $(web_links_run_wol_neigh | awk '$4 != "STALE" {print tolower($3)}' | tr '\n' ' ')"
  fi
  if [[ -f "${WL_SEEN:-}" ]]; then
    while IFS=$'\t' read -r mac ip t name; do
      last_ip[$mac]="$ip" last_name[$mac]="$name" last_t[$mac]="$t"
    done <"$WL_SEEN"
  fi
  if [[ -f "${WL_HIDDEN:-}" ]]; then
    while read -r mac; do hidden[$mac]=1; done <"$WL_HIDDEN"
  fi
  if [[ -f "${WL_PASSWORDS:-}" ]]; then
    while IFS=$'\t' read -r mac _; do locked[$mac]=1; done <"$WL_PASSWORDS"
  fi
  printf '{"devices":[\n'
  while IFS=$'\t' read -r mac name desc; do
    [[ -z "${named[$mac]:-}" ]] || continue
    named[$mac]=1
    web_links_run_wol_entry "$mac" "$name" "$desc" yes
  done < <(web_links_run_wol_parse "${WL_WOL:-}" 2>/dev/null || true)
  if [[ "${WL_WOL_SCAN:-no}" == yes && -f "${WL_SEEN:-}" ]]; then
    while IFS=$'\t' read -r mac ip t name; do
      [[ -z "${named[$mac]:-}" ]] || continue
      web_links_run_wol_entry "$mac" "${name:-$ip}" "" no
    done <"$WL_SEEN"
  fi
  printf '\n]}\n'
}

# One device of wol.json: MAC $1, name $2, description $3, named $4 (yes/no).
# Uses the caller's sep, last_ip, last_t, hidden, locked and awake_list.
web_links_run_wol_entry() {
  local mac="$1" seen="" awake=false
  [[ -z "${last_t[$mac]:-}" ]] || seen="$(date -u -d "@${last_t[$mac]}" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null)" || seen=""
  [[ "$awake_list" != *" $mac "* ]] || awake=true
  printf '%s{"mac":"%s","name":%s,"description":%s,"ip":%s,"seen":%s,"awake":%s,"named":%s,"hidden":%s,"locked":%s}' "$sep" "$mac" \
    "$(web_links_run_json "$2")" "$(web_links_run_json "$3")" "$(web_links_run_json "${last_ip[$mac]:-}")" \
    "$(web_links_run_json "$seen")" "$awake" "$([[ "$4" == yes ]] && echo true || echo false)" \
    "$([[ -n "${hidden[$mac]:-}" ]] && echo true || echo false)" \
    "$([[ -n "${locked[$mac]:-}" ]] && echo true || echo false)"
  sep=$',\n'
}

# The nginx lines that hand POST /wol/<mac> to the wake helper.
web_wol_location() {
  web_wol_on || return 0
  cat <<EOS
# Managed by rpi-setup (tasks/web.sh, WEB_WOL settings).
location ^~ /wol/ {
    limit_except POST { deny all; }
    proxy_pass http://$RPI_WEB_WOL_ADDR;
}
EOS
}

# Native nginx: the snippet with web_wol_location, included once from the
# default site $1 (after its first server_name line). Left out of the site
# while Wake-on-LAN was never turned on.
web_wol_nginx_native() {
  local site="$1"
  if ! grep -qF "$RPI_WEB_WOL_SNIPPET" "$site"; then
    web_wol_on || return 0
    grep -qE '^[[:space:]]*server_name' "$site" ||
      { warn "No server_name line in $site; Wake-on-LAN buttons will not work (add: include $RPI_WEB_WOL_SNIPPET;)"; return 0; }
    install -m 0755 -d "$(dirname "$RPI_WEB_WOL_SNIPPET")"
    web_wol_location | write_if_changed "$RPI_WEB_WOL_SNIPPET" 0644 || true
    sed -Ei "0,/^([[:space:]]*)server_name.*/s##&\n\1include $RPI_WEB_WOL_SNIPPET;#" "$site"
    return 0
  fi
  web_wol_location | write_if_changed "$RPI_WEB_WOL_SNIPPET" 0644 || true
}

# Install (or, with Wake-on-LAN off, remove) the wake helper: a small Python
# web server on a Unix socket that nginx forwards the page's Wake buttons
# to. It sends the magic packet only to a MAC address in $1/wol.json.
web_wol_install() {
  local list="$1/wol.json" changed=0
  if ! web_wol_on; then
    if [[ -e "/etc/systemd/system/$RPI_WEB_WOL_UNIT.service" ]]; then
      systemctl disable --now "$RPI_WEB_WOL_UNIT.service" >/dev/null 2>&1 || true
      rm -f "/etc/systemd/system/$RPI_WEB_WOL_UNIT.service"
      systemctl daemon-reload
      info 'Wake-on-LAN turned off (WEB_WOL empty, WEB_WOL_SCAN=no)'
    fi
    rm -f "$RPI_WEB_WOL_SCRIPT" "$list" "$RPI_WEB_WOL_SEEN"
    return 0
  fi
  have python3 || apt_install python3
  install -m 0755 -d "$(dirname "$RPI_WEB_WOL_SCRIPT")"
  web_wol_script | write_if_changed "$RPI_WEB_WOL_SCRIPT" 0755 && changed=1
  printf '%s\n' \
    '[Unit]' \
    'Description=Wake-on-LAN buttons of the start page (tasks/web.sh)' \
    '' \
    '[Service]' \
    "ExecStart=$RPI_WEB_WOL_SCRIPT $RPI_WEB_WOL_ADDR $list" \
    'DynamicUser=yes' \
    "StateDirectory=$(basename "$(dirname "$RPI_WEB_WOL_HIDDEN")")" \
    'Restart=on-failure' \
    'NoNewPrivileges=yes' \
    'ProtectSystem=strict' \
    'ProtectHome=yes' \
    'PrivateDevices=yes' \
    'CapabilityBoundingSet=' \
    'RestrictAddressFamilies=AF_UNIX AF_INET' \
    '' \
    '[Install]' \
    'WantedBy=multi-user.target' |
    write_if_changed "/etc/systemd/system/$RPI_WEB_WOL_UNIT.service" && changed=1
  if [[ $changed -eq 1 ]]; then
    systemctl daemon-reload
    systemctl restart "$RPI_WEB_WOL_UNIT.service" 2>/dev/null || true
  fi
  systemctl enable --now "$RPI_WEB_WOL_UNIT.service"
  sleep 1
  systemctl is-active --quiet "$RPI_WEB_WOL_UNIT.service" ||
    warn "The Wake-on-LAN helper is not running, so the Wake buttons fail; see: journalctl -u $RPI_WEB_WOL_UNIT"
}

# The wake helper (python3), for POST requests with the header "X-Wake: 1"
# (which a page on another site cannot send without asking first) and an
# optional JSON body:
#   /wol/<mac>           sends the magic packet to the LAN broadcast address,
#                        port 9; {"password": ...} for a device that has one
#   /wol/<mac>/password  {"password": current, "new": new} sets, changes or,
#                        with an empty "new", removes the device's password
#   /wol/<mac>/hide|show changes the hidden list
# Hidden list and password hashes (PBKDF2) live in $STATE_DIRECTORY.
# "rpi-setup-wol clear-passwords" (as root) removes every password.
web_wol_script() {
  cat "$RPI_SETUP_ROOT/templates/web/wol.py"
}

# --- Update check (updates.json for the start page) ------------------------

RPI_WEB_UPDATES_SCRIPT=/usr/local/sbin/rpi-setup-updates
RPI_WEB_UPDATES_UNIT=rpi-setup-updates

# WEB_UPDATES=yes: install the script that writes $1/updates.json and a timer
# that runs it 15 minutes after boot (or after this install, so its
# "apt-get update" does not get in the way of the tasks still running) and
# then every 6 hours. WEB_UPDATES=no: remove them and the file.
web_updates_install() {
  local out="$1/updates.json" units=0
  if ! setting_on WEB_UPDATES; then
    if [[ -e "/etc/systemd/system/$RPI_WEB_UPDATES_UNIT.timer" ]]; then
      systemctl disable --now "$RPI_WEB_UPDATES_UNIT.timer" >/dev/null 2>&1 || true
      rm -f "/etc/systemd/system/$RPI_WEB_UPDATES_UNIT.timer" "/etc/systemd/system/$RPI_WEB_UPDATES_UNIT.service"
      systemctl daemon-reload
      info 'Update check turned off (WEB_UPDATES=no)'
    fi
    rm -f "$RPI_WEB_UPDATES_SCRIPT" "$out"
    return 0
  fi
  install -m 0755 -d "$(dirname "$RPI_WEB_UPDATES_SCRIPT")"
  web_updates_script "$out" | write_if_changed "$RPI_WEB_UPDATES_SCRIPT" 0755 || true
  printf '%s\n' \
    '[Unit]' \
    'Description=Look for updates of what rpi-setup installed, for the start page (tasks/web.sh)' \
    'After=network-online.target docker.service' \
    'Wants=network-online.target' \
    '' \
    '[Service]' \
    'Type=oneshot' \
    "ExecStart=$RPI_WEB_UPDATES_SCRIPT" \
    'Nice=10' \
    'IOSchedulingClass=idle' \
    'TimeoutStartSec=30min' \
    'PrivateTmp=yes' \
    'ProtectHome=read-only' \
    'NoNewPrivileges=yes' |
    write_if_changed "/etc/systemd/system/$RPI_WEB_UPDATES_UNIT.service" && units=1
  printf '%s\n' \
    '[Unit]' \
    'Description=Look for updates for the start page every 6 hours' \
    '' \
    '[Timer]' \
    'OnActiveSec=15min' \
    'OnUnitActiveSec=6h' \
    'RandomizedDelaySec=5min' \
    '' \
    '[Install]' \
    'WantedBy=timers.target' |
    write_if_changed "/etc/systemd/system/$RPI_WEB_UPDATES_UNIT.timer" && units=1
  if [[ $units -eq 1 ]]; then
    systemctl daemon-reload
    systemctl restart "$RPI_WEB_UPDATES_UNIT.timer" 2>/dev/null || true
  fi
  systemctl enable --now "$RPI_WEB_UPDATES_UNIT.timer"
}

# Print the standalone update check script writing to $1, built like
# web_links_script so the unit tests run the very code the timer runs.
web_updates_script() {
  printf '#!/usr/bin/env bash\n'
  printf '# Written by rpi-setup (tasks/web.sh): looks for updates of what rpi-setup\n'
  printf '# installed, for the start page. Re-run "sudo bash setup.sh web" instead of\n'
  printf '# editing this file.\n'
  printf 'set -euo pipefail\n'
  printf 'WU_OUT=%q\n' "$1"
  printf 'WU_ROOT=%q\n' "$RPI_SETUP_ROOT"
  # shellcheck disable=SC2016 # expanded by the written script
  printf ': "${WU_PIHOLE_VERSIONS:=/etc/pihole/versions}"\n'
  declare -f have container_dir task_in_container write_if_changed web_links_run_json web_updates_run_item web_updates_run_digest \
    web_updates_run_containers web_updates_run_git_as web_updates_run_git web_updates_run_apt \
    web_updates_run_pihole web_updates_run_eeprom web_updates_run_list web_updates_run
  printf 'web_updates_run\n'
}

# --- Code of the update check script (uses only WU_* variables, plain tools
# and the helpers named in web_updates_script) -----------------------------

# Print one entry of updates.json: name $1, kind $2, current version $3,
# newest version $4, update $5 (true, false or null when it could not be
# checked), then $6, more JSON fields starting with a comma. Uses the
# caller's "sep".
web_updates_run_item() {
  printf '%s{"name":%s,"kind":%s,"current":%s,"latest":%s,"update":%s%s}' "$sep" \
    "$(web_links_run_json "$1")" "$(web_links_run_json "$2")" "$(web_links_run_json "$3")" \
    "$(web_links_run_json "$4")" "$5" "${6:-}"
  sep=$',\n'
}

# The digest a registry serves for image $1 (e.g. nginx:stable-alpine or
# ghcr.io/owner/app:main) right now, without pulling it: a HEAD request for
# the manifest, with an anonymous token where the registry asks for one.
# Docker Hub does not count HEAD requests against its pull limit. Fails for
# an image pinned by digest, a private image or no answer.
web_updates_run_digest() {
  local ref="$1" reg repo tag last first url hdr realm service scope token digest
  local -a accept=(
    -H 'Accept: application/vnd.oci.image.index.v1+json'
    -H 'Accept: application/vnd.docker.distribution.manifest.list.v2+json'
    -H 'Accept: application/vnd.docker.distribution.manifest.v2+json'
    -H 'Accept: application/vnd.oci.image.manifest.v1+json'
  )
  [[ "$ref" != *@* ]] || return 1
  last="${ref##*/}"
  if [[ "$last" == *:* ]]; then tag="${last##*:}" repo="${ref%:*}"; else tag=latest repo="$ref"; fi
  first="${repo%%/*}"
  if [[ "$repo" == */* && ( "$first" == *.* || "$first" == *:* || "$first" == localhost ) ]]; then
    reg="$first" repo="${repo#*/}"
  else
    reg=docker.io
    [[ "$repo" == */* ]] || repo="library/$repo"
  fi
  [[ "$reg" != docker.io ]] || reg=registry-1.docker.io
  [[ "$reg/$repo:$tag" =~ ^[A-Za-z0-9.:-]+/[a-z0-9._/-]+:[A-Za-z0-9._-]+$ ]] || return 1
  url="https://$reg/v2/$repo/manifests/$tag"
  hdr="$(curl -sSI --max-time 20 "${accept[@]}" "$url" 2>/dev/null | tr -d '\r')" || return 1
  # The last status line: a proxy puts its own answer first.
  if [[ "$(sed -nE 's#^HTTP/[0-9.]+ ([0-9]+).*#\1#p' <<<"$hdr" | tail -n1)" == 401 ]]; then
    realm="$(sed -nE 's/^www-authenticate:.*realm="([^"]*)".*/\1/Ip' <<<"$hdr" | head -n1)"
    service="$(sed -nE 's/^www-authenticate:.*service="([^"]*)".*/\1/Ip' <<<"$hdr" | head -n1)"
    scope="$(sed -nE 's/^www-authenticate:.*scope="([^"]*)".*/\1/Ip' <<<"$hdr" | head -n1)"
    [[ "$realm" == https://* ]] || return 1
    token="$(curl -fsS --max-time 20 -G --data-urlencode "service=$service" \
      --data-urlencode "scope=${scope:-repository:$repo:pull}" "$realm" 2>/dev/null |
      sed -nE 's/.*"(token|access_token)"[[:space:]]*:[[:space:]]*"([^"]+)".*/\2/p' | head -n1)" || return 1
    [[ -n "$token" ]] || return 1
    hdr="$(curl -sSI --max-time 20 "${accept[@]}" -H "Authorization: Bearer $token" "$url" 2>/dev/null |
      tr -d '\r')" || return 1
  fi
  [[ "$(sed -nE 's#^HTTP/[0-9.]+ ([0-9]+).*#\1#p' <<<"$hdr" | tail -n1)" == 200 ]] || return 1
  digest="$(sed -nE 's/^docker-content-digest:[[:space:]]*(sha256:[0-9a-f]{64})[[:space:]]*$/\1/Ip' <<<"$hdr" | head -n1)"
  [[ -n "$digest" ]] || return 1
  printf '%s\n' "$digest"
}

# One entry per container: is the image it runs still the one its registry
# serves for that tag? Images built on the Pi and images pinned by digest
# have nothing to compare with and are left out. Each image is asked once.
web_updates_run_containers() {
  local name ref id digests current latest update
  local -A remote=()
  have docker && docker info >/dev/null 2>&1 || return 0
  while IFS=$'\x1f' read -r name ref id; do
    [[ -n "$name" && -n "$ref" && "$ref" != *@* ]] || continue
    digests="$(docker image inspect -f '{{range .RepoDigests}}{{.}} {{end}}' "$id" 2>/dev/null)" || digests=""
    [[ "$digests" == *@sha256:* ]] || continue
    current="${digests#*@}" current="${current%% *}"
    [[ -n "${remote[$ref]+x}" ]] || remote[$ref]="$(web_updates_run_digest "$ref" || true)"
    latest="${remote[$ref]}"
    if [[ -z "$latest" ]]; then update=null
    elif [[ " $digests" == *"@$latest "* ]]; then update=false
    else update=true
    fi
    web_updates_run_item "${name#/}" container "$current" "$latest" "$update" \
      ",\"image\":$(web_links_run_json "$ref")"
  done < <(docker ps -aq 2>/dev/null |
    xargs -r docker inspect -f $'{{.Name}}\x1f{{.Config.Image}}\x1f{{.Image}}' 2>/dev/null | sort)
}

# git in the rpi-setup checkout as the user who owns it (their credentials
# for a private repository, and root never touches their files), without
# ever waiting for a password.
web_updates_run_git_as() {
  local owner
  owner="$(stat -c %U "$WU_ROOT")"
  if [[ "$owner" == "$(id -un)" ]]; then
    GIT_TERMINAL_PROMPT=0 GIT_SSH_COMMAND='ssh -o BatchMode=yes' timeout 60 git -C "$WU_ROOT" "$@"
  else
    GIT_TERMINAL_PROMPT=0 GIT_SSH_COMMAND='ssh -o BatchMode=yes' timeout 60 runuser -u "$owner" -- git -C "$WU_ROOT" "$@"
  fi
}

# The rpi-setup checkout: its commit against the newest commit of the branch
# it follows (git ls-remote, so nothing in the checkout changes). A checkout
# ahead of that commit is up to date.
web_updates_run_git() {
  local head branch="" upstream=origin ref=HEAD latest update
  have git && [[ -e "$WU_ROOT/.git" ]] || return 0
  head="$(web_updates_run_git_as rev-parse HEAD 2>/dev/null)" || return 0
  if branch="$(web_updates_run_git_as symbolic-ref -q --short HEAD 2>/dev/null)"; then
    upstream="$(web_updates_run_git_as config "branch.$branch.remote" 2>/dev/null)" || upstream=origin
    ref="$(web_updates_run_git_as config "branch.$branch.merge" 2>/dev/null)" || ref="refs/heads/$branch"
  fi
  latest="$(web_updates_run_git_as ls-remote "$upstream" "$ref" 2>/dev/null | awk -v r="$ref" '$2 == r { print $1; exit }')" || latest=""
  if [[ -z "$latest" ]]; then update=null
  elif [[ "$latest" == "$head" ]]; then update=false
  elif web_updates_run_git_as merge-base --is-ancestor "$latest" "$head" 2>/dev/null; then update=false
  else update=true
  fi
  web_updates_run_item rpi-setup git "${head:0:7}" "${latest:0:7}" "$update" \
    ",\"branch\":$(web_links_run_json "$branch")"
}

# OS packages: refresh the package lists, then the packages "apt-get upgrade
# --with-new-pkgs" (what update.sh runs) would install, how many come from a
# security repository, and their names (the first 50). A busy package
# manager just leaves the lists as they are.
web_updates_run_apt() {
  local sim count security names="" p
  have apt-get || return 0
  timeout 600 apt-get update -qq >/dev/null 2>&1 || true
  sim="$(apt-get -s -q upgrade --with-new-pkgs 2>/dev/null | grep '^Inst ')" || sim=""
  count=0 security=0
  if [[ -n "$sim" ]]; then
    count="$(wc -l <<<"$sim")"
    security="$(grep -ci 'security' <<<"$sim")" || security=0
    for p in $(awk '{ print $2 }' <<<"$sim" | head -n 50); do
      names+="${names:+,}$(web_links_run_json "$p")"
    done
  fi
  web_updates_run_item 'OS packages' apt "" "" "$( ((count)) && echo true || echo false)" \
    ",\"count\":$((count)),\"security\":$((security)),\"packages\":[$names]"
}

# Pi-hole installed on the host: its own update check (the "pihole
# updatechecker" its cron job runs) keeps the installed and the newest
# versions of Core, Web and FTL in /etc/pihole/versions. With Pi-hole in its
# container the native install stays installed but stopped, and the
# container is listed with the others.
web_updates_run_pihole() {
  local f="$WU_PIHOLE_VERSIONS" part label c l cur="" new="" update=false
  have pihole && [[ -f "$f" ]] || return 0
  ! task_in_container pihole || return 0
  for part in CORE WEB FTL; do
    case "$part" in CORE) label=Core ;; WEB) label=Web ;; *) label=FTL ;; esac
    c="$(sed -nE "s/^${part}_VERSION=['\"]?([^'\"]*)['\"]?\$/\\1/p" "$f" | head -n1)"
    l="$(sed -nE "s/^GITHUB_${part}_VERSION=['\"]?([^'\"]*)['\"]?\$/\\1/p" "$f" | head -n1)"
    [[ -n "$c" ]] || continue
    cur+="${cur:+, }$label $c"
    [[ -z "$l" ]] || new+="${new:+, }$label $l"
    [[ -z "$l" || "$l" == "$c" ]] || update=true
  done
  [[ -n "$cur" ]] || return 0
  [[ -n "$new" ]] || update=null
  web_updates_run_item Pi-hole pihole "$cur" "$new" "$update"
}

# The Raspberry Pi bootloader (EEPROM): rpi-eeprom-update without options
# only reports, as update.sh would install with -a.
web_updates_run_eeprom() {
  local out update cur new
  have rpi-eeprom-update || return 0
  out="$(timeout 60 rpi-eeprom-update 2>/dev/null)" || true
  case "$out" in
    *'BOOTLOADER: update available'*) update=true ;;
    *'BOOTLOADER: up to date'*) update=false ;;
    *) return 0 ;;
  esac
  cur="$(sed -nE '/BOOTLOADER/,/^[[:space:]]*$/ s/^[[:space:]]*CURRENT:[[:space:]]*(.*[^[:space:]])[[:space:]]*\([0-9]+\).*/\1/p' <<<"$out" | head -n1)"
  new="$(sed -nE '/BOOTLOADER/,/^[[:space:]]*$/ s/^[[:space:]]*LATEST:[[:space:]]*(.*[^[:space:]])[[:space:]]*\([0-9]+\).*/\1/p' <<<"$out" | head -n1)"
  web_updates_run_item 'EEPROM firmware' eeprom "$cur" "$new" "$update"
}

# Print updates.json: when it was checked, then rpi-setup itself, Pi-hole,
# the bootloader, the containers and the OS packages.
web_updates_run_list() {
  local sep=""
  printf '{"checked":%s,"items":[\n' "$(web_links_run_json "$(date -u +%Y-%m-%dT%H:%M:%SZ)")"
  web_updates_run_git
  web_updates_run_pihole
  web_updates_run_eeprom
  web_updates_run_containers
  web_updates_run_apt
  printf '\n]}\n'
}

# Write updates.json to $WU_OUT, only once the whole list is there.
web_updates_run() {
  local list
  list="$(web_updates_run_list)"
  printf '%s\n' "$list" | write_if_changed "$WU_OUT" 0644 || true
}

# Port nginx listens on: WEB_PORT, else the port $1 it used so far, else 80,
# so http://<pi>/ opens the start page. 8080 used so far is the old fallback
# next to Pi-hole and counts as unset. Pi-hole's admin UI is moved off port
# 80 when it holds it; anything else on 80 (or PIHOLE_WEB_PORT=80) leaves
# nginx on 8080.
web_port() {
  local want="${WEB_PORT:-}" cur="${1:-}" owner to
  if [[ -z "$want" && -n "$cur" && "$cur" != 8080 ]]; then echo "$cur"; return; fi
  owner="$(port_owner "${want:-80}")" || owner=""
  if [[ "${want:-80}" == 80 && "$owner" == pihole-FTL ]]; then
    # A subshell, so the pihole settings do not leak into this task.
    to="$(load_task_config pihole >/dev/null; printf '%s' "${PIHOLE_WEB_PORT:-8080}")"
    if [[ "$to" != 80 ]]; then web_move_pihole "$to" >&2; echo 80; return; fi
    [[ -z "$want" ]] || die 'WEB_PORT=80 and PIHOLE_WEB_PORT=80 both ask for port 80; change one of them'
    warn 'PIHOLE_WEB_PORT=80 keeps Pi-hole on port 80; nginx will listen on 8080'
  elif [[ -n "$want" ]]; then
    echo "$want"; return
  elif [[ -z "$owner" || "$owner" == nginx ]]; then
    echo 80; return
  else
    warn "Port 80 is used by '$owner'; nginx will listen on 8080 (free port 80 or set WEB_PORT)"
  fi
  echo 8080
}

# Move Pi-hole's admin UI from port 80 to port $1, in its container or on the
# host. nginx on that port (8080, the old fallback) is stopped first, so the
# two can swap; the caller starts it again on port 80. web_port runs it in
# $( ), where errexit is off, so every step checks its own result.
web_move_pihole() {
  local to="$1" dir owner stopped=0 cur new
  owner="$(port_owner "$to")" || owner=""
  if [[ "$owner" == nginx ]]; then
    info "Stopping nginx on port $to so Pi-hole can move there"
    if task_in_container web; then docker stop web >/dev/null; else systemctl stop nginx; fi ||
      die "Could not stop nginx on port $to"
    owner="" stopped=1
  fi
  [[ -z "$owner" || "$owner" == pihole-FTL ]] ||
    web_move_fail "Port 80 is for the start page, but Pi-hole cannot move to $to: '$owner' uses it (set PIHOLE_WEB_PORT)"
  info "Moving Pi-hole's web admin from port 80 to $to so the start page gets port 80"
  if task_in_container pihole; then
    dir="$(container_dir pihole)"
    cur="$(sed -nE 's/^[[:space:]]*FTLCONF_webserver_port:[[:space:]]*"?([^"]*)"?.*/\1/p' "$dir/docker-compose.yml" | head -n1)" || cur=""
    new="$(pihole_port_setting "${cur:-$(pihole_default_ports)}" "$to")"
    sed -Ei "s/^([[:space:]]*FTLCONF_webserver_port:[[:space:]]*).*/\\1\"${new}\"/" "$dir/docker-compose.yml" ||
      web_move_fail "Could not change the port in $dir/docker-compose.yml"
    docker compose -f "$dir/docker-compose.yml" up -d >/dev/null || web_move_fail 'Could not restart the Pi-hole container'
  else
    cur="$(pihole-FTL --config webserver.port 2>/dev/null)" || cur=""
    new="$(pihole_port_setting "${cur:-$(pihole_default_ports)}" "$to")"
    pihole-FTL --config webserver.port "$new" >/dev/null ||
      web_move_fail "Could not set Pi-hole's web admin port to $to"
    systemctl restart pihole-FTL || web_move_fail 'Could not restart pihole-FTL'
  fi
  for _ in $(seq 1 30); do
    [[ "$(port_owner 80 || true)" == pihole-FTL ]] || break
    sleep 1
  done
  [[ "$(port_owner 80 || true)" != pihole-FTL ]] || web_move_fail 'Pi-hole still holds port 80 after the move'
  say "Pi-hole web admin moved to $(service_url "$to")/admin"
  web_move_firewall_warn "$to"
}

# A failed Pi-hole move: nginx stopped for it (the caller's "stopped") is
# started again on its old port before dying with message $1.
web_move_fail() {
  if [[ "${stopped:-0}" -eq 1 ]]; then
    if task_in_container web; then docker start web >/dev/null; else systemctl start nginx; fi ||
      warn 'Could not start nginx again; see: sudo systemctl status nginx'
  fi
  die "$1"
}

# After the move, port $1 is closed by a firewall that opened Pi-hole's old
# port: the rpi-setup firewall (its unit, or its nftables table while it is
# loaded) or ufw. The firewall task reads Pi-hole's port when it runs, so it
# has to run again.
web_move_firewall_warn() {
  local to="$1"
  if systemctl is-enabled --quiet rpi-setup-firewall.service 2>/dev/null ||
     systemctl is-active --quiet rpi-setup-firewall.service 2>/dev/null ||
     { have nft && nft list table inet rpi_setup >/dev/null 2>&1; }; then
    warn "The firewall task still blocks Pi-hole's new port $to; open it with: sudo bash setup.sh firewall"
  elif have ufw && ufw status 2>/dev/null | grep -q '^Status: active'; then
    warn "ufw is on; open port $to for Pi-hole, e.g. with: sudo ufw allow $to/tcp"
  fi
}

# The IPv4 port of the default site's first "listen" line, e.g. "80".
nginx_site_port() {
  [[ -f "$1" ]] || return 1  # the callers say what a missing site file means
  sed -nE 's/^[[:space:]]*listen[[:space:]]+([0-9]+)([[:space:];]).*/\1/p' "$1" 2>/dev/null | head -n1
}

# Change the IPv4 and IPv6 "listen <from>" lines of an nginx site to <to>.
nginx_move_port() {
  local site="$1" from="$2" to="$3"
  sed -Ei "s/^([[:space:]]*listen[[:space:]]+(\\[::\\]:)?)${from}([[:space:];])/\\1${to}\\3/" "$site"
}

# WEB_DOCKER=yes: nginx in its own container (host network), serving
# /opt/web/html with the site config from /opt/web/conf. A native nginx is
# stopped and its /var/www/html copied over once.
run_web_container() {
  : "${WEB_IMAGE:=nginx:stable-alpine}"
  local dir name=web port owner="" changed=0
  require_image_ref WEB_IMAGE
  container_require_64bit WEB_DOCKER
  container_require_docker
  dir="$(container_dir web)"

  # nginx_site_port fails (sed: no such file) when the file is missing.
  port="$(nginx_site_port "$dir/conf/default.conf" || true)"
  [[ -n "$port" ]] || port="$(nginx_site_port /etc/nginx/sites-available/default || true)"
  port="$(web_port "$port")"
  owner="$(port_owner "$port")" || owner=""
  [[ -z "$owner" || "$owner" == nginx ]] ||
    die "Port $port is already used by '$owner'; set WEB_PORT to a free port"

  install -m 0755 -d "$dir" "$dir/conf" "$dir/html"
  if web_container_compose "$dir" "$name" | write_if_changed "$dir/docker-compose.yml" 0644; then changed=1; fi
  if web_container_site "$port" | write_if_changed "$dir/conf/default.conf" 0644; then changed=1; fi
  if web_wol_location | write_if_changed "$dir/conf/wol.inc" 0644; then changed=1; fi
  container_pull "$dir"

  container_copy_once "$dir" /var/www/html "$dir/html" || true
  web_index_page "$dir/html/index.html"
  web_wol_install "$dir/html"
  web_links_install "$dir/html"
  web_updates_install "$dir/html"
  local extra=""
  if [[ -d /etc/nginx/sites-enabled ]]; then
    extra="$(find /etc/nginx/sites-enabled -mindepth 1 ! -name default -printf '%f ' 2>/dev/null)" || extra=""
  fi
  [[ -z "$extra" ]] || warn "Native nginx sites not carried over: ${extra}(add them to $dir/conf)"
  container_stop_native "$dir" nginx

  # The site config is a bind mount; nginx reads it at start.
  container_up "$dir" "$name" "$changed"
  web_links_refresh
  say "nginx container running - open $(service_url "$port") in your browser (files in $dir/html)"
}

# nginx site for the container, listening on port $1 (IPv6 too where the
# host has it; nginx will not start on a missing address family).
web_container_site() {
  local v6=""
  # /proc files report size 0, so test the content, not -s.
  [[ -z "$(cat /proc/net/if_inet6 2>/dev/null)" ]] || v6="    listen [::]:$1;"
  cat <<EOF
# Managed by rpi-setup (tasks/web.sh, WEB_* settings).
server {
    listen $1;
${v6}
    server_name _;
    root /usr/share/nginx/html;
    index index.html index.htm;
    location / {
        try_files \$uri \$uri/ =404;
    }
    include /etc/nginx/conf.d/wol.inc;
}
EOF
}

# Compose file of the web container in folder $1, container name $2: no
# privilege escalation, a process limit and only the capabilities nginx
# needs to bind its port and drop to its own user.
web_container_compose() {
  local dir="$1" name="$2"
  cat <<EOF
services:
  web:
    image: "$WEB_IMAGE"
    container_name: $name
    restart: unless-stopped
    pids_limit: 512
    security_opt:
      - no-new-privileges:true
    cap_drop:
      - ALL
    cap_add:
      - CHOWN
      - SETUID
      - SETGID
      - NET_BIND_SERVICE
    network_mode: host
    read_only: true
    tmpfs:
      - /var/cache/nginx
      - /run
      - /tmp
    environment:
      NGINX_ENTRYPOINT_QUIET_LOGS: "1"
    volumes:
      - type: bind
        source: $dir/html
        target: /usr/share/nginx/html
        read_only: true
      - type: bind
        source: $dir/conf
        target: /etc/nginx/conf.d
        read_only: true
EOF
}
