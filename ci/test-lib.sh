#!/usr/bin/env bash
# test-lib.sh - unit tests for the pure helpers in lib/common.sh and host/flash.sh.
#
# Sourcing host/flash.sh loads lib/common.sh too and defines the functions
# without running main(). Tests that touch /var/lib/rpi-setup (assign_uid,
# find_free_uid) only run as root and clean up after themselves.
#
# Run: bash ci/test-lib.sh        (sudo bash ci/test-lib.sh for the root-only tests)
# Many cases pass literal $ strings (settings values, eval bodies) on purpose.
# shellcheck disable=SC2016
set -euo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/test-helpers.sh"
. "$ROOT/host/flash.sh"

# --- lib/common.sh: detect_subnet (ip mocked) ----------------------------------
ip() {
    case "$*" in
        'route show default') echo 'default via 192.168.1.1 dev eth0 proto dhcp src 192.168.1.50 metric 100' ;;
        '-4 -o route show dev eth0 proto kernel scope link') echo '192.168.1.0/24 proto kernel scope link src 192.168.1.50 metric 100' ;;
    esac
}
assert_eq "detect_subnet takes the kernel's route of the default interface" \
    "192.168.1.0/24 --interface=eth0" "$(detect_subnet)"
unset -f ip
ip() { [[ "$*" == 'route show default' ]] && echo 'default via 10.0.0.1 dev wlan0'; return 0; }
assert_fails "detect_subnet fails without a route for the interface" detect_subnet
unset -f ip

# --- lib/common.sh: service_url -------------------------------------------------
# url ARGS... - service_url on a Pi whose LAN address is 192.168.1.50.
url() { ( pi_ip() { echo 192.168.1.50; }; service_url "$@" ); }
assert_eq "service_url uses the LAN address" "http://192.168.1.50:8080" "$(url 8080)"
assert_eq "service_url leaves out port 80" "http://192.168.1.50" "$(url 80)"
assert_eq "service_url leaves out an empty port" "http://192.168.1.50" "$(url '')"
assert_eq "service_url: localhost for a 127.0.0.1 bind" "http://localhost:19999" "$(url 19999 127.0.0.1)"
assert_eq "service_url: LAN address for a 0.0.0.0 bind" "http://192.168.1.50:19999" "$(url 19999 0.0.0.0)"
assert_eq "service_url falls back to the host name" "http://$(hostname):8080" \
    "$( pi_ip() { return 1; }; service_url 8080 )"

# --- lib/common.sh: pihole_web_ports (pihole-FTL mocked) ------------------------
pihole-FTL() { echo '8080o,443os,[::]:8080o,[::]:443os'; }
assert_eq "pihole_web_ports lists each port once, in order" $'8080\n443' "$(pihole_web_ports)"
pihole-FTL() { return 1; }
assert_eq "pihole_web_ports prints nothing without Pi-hole" "" "$(pihole_web_ports)"
unset -f pihole-FTL

# --- lib/common.sh: real_user -------------------------------------------------
assert_eq "real_user prefers SUDO_USER" "alice" "$(SUDO_USER=alice USER=bob real_user)"
assert_eq "real_user falls back to USER" "bob"  "$(SUDO_USER='' USER=bob real_user)"
assert_eq "real_user falls back to root" "root" "$(SUDO_USER='' USER='' real_user)"

# --- lib/common.sh: need_root / die -------------------------------------------
if [[ $EUID -ne 0 ]]; then
    assert_fails "need_root fails for non-root" need_root
    assert_contains "need_root says sudo bash setup.sh by default" "sudo bash setup.sh" "$( (need_root) 2>&1 || true)"
    assert_contains "need_root names the given command" "sudo bash update.sh [options]" \
        "$( (need_root 'update.sh [options]') 2>&1 || true)"
else
    assert_ok "need_root passes for root" need_root
fi
assert_fails "die exits non-zero" die "boom"
assert_contains "die prints message to stderr" "boom" "$( (die "boom") 2>&1 >/dev/null || true)"

# --- lib/common.sh: assign_uid / find_free_uid (root only) --------------------
if [[ $EUID -eq 0 ]] && command -v getent >/dev/null 2>&1; then
    uid_dir=/var/lib/rpi-setup/uids
    svc="citest-$$"
    cleanup_uids() { rm -f "$uid_dir/$svc" "$uid_dir/$svc-taken"; rm -rf "$TMP"; }
    trap cleanup_uids EXIT

    first="$(assign_uid "$svc")"
    if [[ "$first" =~ ^[0-9]+$ ]] && (( first >= 10000 )); then
        pass "assign_uid returns a numeric UID >= 10000 ($first)"
    else
        fail "assign_uid returned '$first'"
    fi
    assert_eq "assign_uid is stable across calls" "$first" "$(assign_uid "$svc")"
    assert_eq "assign_uid persists the UID" "$first" "$(<"$uid_dir/$svc")"

    if getent passwd "$first" >/dev/null 2>&1 || getent group "$first" >/dev/null 2>&1; then
        fail "assign_uid handed out a UID that already exists on the system ($first)"
    else
        pass "assign_uid avoids existing system accounts"
    fi

    # A UID recorded for another service must not be handed out again.
    next="$(find_free_uid)"
    printf '%s\n' "$next" >"$uid_dir/$svc-taken"
    after="$(find_free_uid)"
    if [[ "$after" != "$next" ]] && [[ "$after" != "$first" ]]; then
        pass "find_free_uid skips UIDs already assigned to other services"
    else
        fail "find_free_uid returned an already-assigned UID ($after)"
    fi
else
    skip "assign_uid / find_free_uid tests need root and getent"
fi

# --- lib/common.sh: port_owner (ss mocked) ------------------------------------
ss() {
    case "$*" in
        *':80') printf '%s\n' 'LISTEN 0 511 0.0.0.0:80 0.0.0.0:* users:(("pihole-FTL",pid=812,fd=24))' ;;
        *':81') printf '%s\n' 'LISTEN 0 511 0.0.0.0:81 0.0.0.0:*' ;;
        *) : ;;
    esac
}
assert_eq "port_owner names the listening process" "pihole-FTL" "$(port_owner 80)"
assert_eq "port_owner says 'unknown' without process info" "unknown" "$(port_owner 81)"
assert_fails "port_owner fails when nothing listens" port_owner 82
unset -f ss

# --- lib/common.sh: task_in_container (docker mocked) -------------------------
ctr="$(mktemp -d)"
install -d "$ctr/web" "$ctr/pihole" "$ctr/samba"
touch "$ctr/web/docker-compose.yml" "$ctr/pihole/docker-compose.yml"
docker() { [[ "$1 $2 $3" == "inspect --type container" && " web " == *" $4 "* ]]; }
RPI_SETUP_CONTAINER_ROOT="$ctr"
assert_ok "task_in_container: compose file and container" task_in_container web
assert_fails "task_in_container: container removed (back to native)" task_in_container pihole
assert_fails "task_in_container: no compose file" task_in_container samba
unset RPI_SETUP_CONTAINER_ROOT
unset -f docker
rm -rf "$ctr"

# --- lib/common.sh: apt_install / apt_update_now (apt-get mocked) -------------
# The stamp lives in a temp folder, so the real /var/lib/rpi-setup/apt-updated
# is never touched (a fresh one would make the next task skip apt-get update).
apt_log="$(mktemp)"
apt_tmp="$(mktemp -d)"
export RPI_SETUP_APT_STAMP="$apt_tmp/state/apt-updated"
apt-get() { printf '%s\n' "$*" >>"$apt_log"; }
apt_install foo
assert_eq "apt_install refreshes the lists on the first run" "1" "$(grep -c '^update' "$apt_log" || true)"
assert_ok "apt_update writes the stamp (and its folder)" test -f "$RPI_SETUP_APT_STAMP"
apt_install foo
assert_eq "apt_install skips 'apt-get update' within the hour" "1" "$(grep -c '^update' "$apt_log" || true)"
assert_contains "apt_install never stops at dpkg conffile prompts" "--force-confold" "$(cat "$apt_log")"
apt_update_now
assert_eq "apt_update_now refreshes even within the hour" "2" "$(grep -c '^update' "$apt_log" || true)"
touch -d '2 hours ago' "$RPI_SETUP_APT_STAMP"
apt_install foo
assert_eq "apt_install refreshes after an hour" "3" "$(grep -c '^update' "$apt_log" || true)"
unset -f apt-get
unset RPI_SETUP_APT_STAMP
rm -rf "$apt_log" "$apt_tmp"

# --- lib/common.sh: task settings ---------------------------------------------
assert_eq "config_value keeps a plain value"          "abc"          "$(config_value 'abc')"
assert_eq "config_value trims whitespace"             "abc"          "$(config_value '  abc  ')"
assert_eq "config_value drops a trailing comment"     "abc"          "$(config_value 'abc # note')"
assert_eq "config_value keeps # inside a word"        "a#b"          "$(config_value 'a#b')"
assert_eq "config_value unquotes double quotes"       "a b #c"       "$(config_value '"a b #c"  # note')"
assert_eq "config_value unquotes single quotes"       'x"y $HOME'    "$(config_value "'x\"y \$HOME'")"
assert_eq "config_value reads an empty value"         ""             "$(config_value '')"
assert_eq "config_value reads empty quotes"           ""             "$(config_value "''")"
assert_eq "config_value: an empty value before a comment is empty" "" "$(config_value '   # set on first run')"
assert_eq "config_value: a bare comment is empty"     ""             "$(config_value '#c')"
assert_eq "config_value keeps a quoted leading #"     "#1"           "$(config_value "'#1'")"
for v in 'plain' 'with space' 'a #b' '#x' 'dollar $x' "it's" 'say "hi"'; do
    assert_eq "config_quote round-trips: $v" "$v" "$(config_value "$(config_quote "$v")")"
done
assert_fails "config_quote refuses a value with both quote kinds" config_quote "a'b\"c"

cfg="$(mktemp -d)"
printf '# comment\n\nSAMBA_USER=alice\nexport SAMBA_SHARE_NAME="my share" # c\nSAMBA_PASSWORD=\r\n' >"$cfg/samba.env"
out="$(unset SAMBA_USER SAMBA_SHARE_NAME SAMBA_PASSWORD; load_task_config samba "$cfg/samba.env" >/dev/null; declare -p SAMBA_USER SAMBA_SHARE_NAME SAMBA_PASSWORD)"
assert_contains "load_task_config reads KEY=value"            'SAMBA_USER="alice"' "$out"
assert_contains "load_task_config accepts export and quotes"  'SAMBA_SHARE_NAME="my share"' "$out"
assert_contains "load_task_config reads empty values (CRLF)"  'SAMBA_PASSWORD=""' "$out"
assert_eq "load_task_config lets the environment win" "bob" \
    "$(SAMBA_USER=bob; load_task_config samba "$cfg/samba.env" >/dev/null; printf '%s' "$SAMBA_USER")"
printf 'PATH=/tmp/evil\n' >"$cfg/web.env"
assert_fails "load_task_config refuses keys of other tasks (PATH)" load_task_config web "$cfg/web.env"
printf 'WEB_PORT 80\n' >"$cfg/web.env"
assert_fails "load_task_config refuses a line without =" load_task_config web "$cfg/web.env"
assert_contains "load_task_config names the bad line, not its content" "line 1" \
    "$( (load_task_config web "$cfg/web.env") 2>&1 || true)"
assert_ok "load_task_config accepts a missing file" load_task_config web "$cfg/missing.env"
printf 'SAMBA_PASSWORD=secret\n' >"$cfg/loose.env"
chmod 0644 "$cfg/loose.env"
assert_contains "load_task_config warns about a readable password file" "chmod 600" \
    "$( (load_task_config samba "$cfg/loose.env") 2>&1 >/dev/null)"
chmod 0600 "$cfg/loose.env"
assert_eq "load_task_config is quiet about a private password file" "" \
    "$( (load_task_config samba "$cfg/loose.env") 2>&1 >/dev/null)"
printf 'RUNNER_TOKEN=abc\n' >"$cfg/token.env"
chmod 0644 "$cfg/token.env"
assert_contains "config_warn_perms warns about a readable token" "chmod 600" "$( (config_warn_perms "$cfg/token.env") 2>&1)"
printf 'RUNNER_TOKEN=\nRUNNER_REPO=alex/pis\n' >"$cfg/token.env"
assert_eq "config_warn_perms is quiet about an empty token" "" "$( (config_warn_perms "$cfg/token.env") 2>&1)"

# unit_exists: a bare name is a service, a timer keeps its suffix.
systemctl() { printf '%s\n' "$3" >>"$cfg/units.log"; [[ "$3" == ssh.service || "$3" == rpi-setup-backup.timer ]] && echo "$3 enabled"; return 0; }
assert_ok    "unit_exists finds a service by its bare name" unit_exists ssh
assert_ok    "unit_exists finds a timer by its full name" unit_exists rpi-setup-backup.timer
assert_fails "unit_exists is false for a missing unit" unit_exists nope
assert_eq "unit_exists asks systemctl for the right units" $'ssh.service\nrpi-setup-backup.timer\nnope.service' "$(cat "$cfg/units.log")"
unset -f systemctl

# split_config: the central example splits into one file per task template.
printf 'SAMBA_PASSWORD="p #1"\nWEB_PORT=8081\n' >"$cfg/rpi-setup.env"
chmod 0600 "$cfg/rpi-setup.env"
( RPI_SETUP_CONFIG_DIR="$cfg" split_config "$cfg/rpi-setup.env" ) >/dev/null
assert_ok "split_config writes one file per task" test -f "$cfg/local/samba.env" -a -f "$cfg/local/teamspeak.env"
assert_eq "split_config output is private" "600" "$(stat -c %a "$cfg/local/samba.env")"
assert_eq "split_config keeps the value" "p #1" \
    "$(unset SAMBA_PASSWORD; load_task_config samba "$cfg/local/samba.env" >/dev/null; printf '%s' "$SAMBA_PASSWORD")"
assert_eq "split_config lists every name of the task" "$(task_setting_names samba | xargs)" \
    "$(sed -nE 's/^([A-Z0-9_]+)=.*/\1/p' "$cfg/local/samba.env" | xargs)"
assert_contains "split_config routes each name to its task" "WEB_PORT='8081'" "$(cat "$cfg/local/web.env")"
printf 'USAGECONTROL_PORT=8090\nDENWATCHER_IMAGE=new\nUSAGECONTROL_IMAGE=old\n' >"$cfg/rpi-setup.env"
out="$( (RPI_SETUP_CONFIG_DIR="$cfg" split_config "$cfg/rpi-setup.env") 2>&1)"
assert_contains "split_config takes a renamed task's old name" "DENWATCHER_PORT='8090'" "$(cat "$cfg/local/denwatcher.env")"
assert_contains "split_config warns about the old name" "'USAGECONTROL_PORT' is now called 'DENWATCHER_PORT'" "$out"
assert_contains "split_config prefers the new name" "DENWATCHER_IMAGE='new'" "$(cat "$cfg/local/denwatcher.env")"
printf 'USAGECONTROL_NOPE=1\n' >"$cfg/rpi-setup.env"
assert_fails "split_config stops on an old name that has no new one" eval 'RPI_SETUP_CONFIG_DIR="$cfg" split_config "$cfg/rpi-setup.env"'
printf 'SAMBA_PASWORD=typo\n' >"$cfg/rpi-setup.env"
assert_fails "split_config stops on an unknown name" eval 'RPI_SETUP_CONFIG_DIR="$cfg" split_config "$cfg/rpi-setup.env"'
assert_ok "split_config accepts the committed example" eval \
    'RPI_SETUP_CONFIG_DIR="$cfg" split_config "$ROOT/config/rpi-setup.env.example" >/dev/null'
assert_fails "split_config explains a missing central file" eval 'RPI_SETUP_CONFIG_DIR="$cfg" split_config "$cfg/nope.env"'

# Split files left over from a deleted central file are ignored, with a warning.
rm -f "$cfg/rpi-setup.env"
printf "WEB_PORT='8081'\n" >"$cfg/local/web.env"
out="$( (RPI_SETUP_CONFIG_DIR="$cfg"; ignore_stale_local_config; unset WEB_PORT; load_task_config web; printf 'WEB_PORT=%s\n' "${WEB_PORT:-unset}") 2>&1)"
assert_contains "stale config/local is reported" "still holds settings split from it; they are ignored" "$out"
assert_contains "stale config/local is not loaded" "WEB_PORT=unset" "$out"
assert_eq "a file given by name is still read" "8081" \
    "$(RPI_SETUP_CONFIG_DIR="$cfg"; ignore_stale_local_config >/dev/null 2>&1; unset WEB_PORT; load_task_config web "$cfg/local/web.env" >/dev/null; printf '%s' "$WEB_PORT")"
assert_eq "without stale files nothing is reported" "" "$(RPI_SETUP_CONFIG_DIR="$cfg/none"; ignore_stale_local_config 2>&1)"
rm -rf "$cfg"

# config_dir: RPI_SETUP_CONFIG_DIR, else /etc/rpi-setup once it has the file, else config/.
sys="$(mktemp -d)"
assert_eq "config_dir defaults to the checkout" "$ROOT/config" \
    "$(unset RPI_SETUP_CONFIG_DIR; RPI_SETUP_SYSTEM_CONFIG_DIR="$sys" config_dir)"
touch "$sys/rpi-setup.env"
assert_eq "config_dir prefers the system folder once it holds rpi-setup.env" "$sys" \
    "$(unset RPI_SETUP_CONFIG_DIR; RPI_SETUP_SYSTEM_CONFIG_DIR="$sys" config_dir)"
assert_eq "RPI_SETUP_CONFIG_DIR still wins" "/x/cfg" \
    "$(RPI_SETUP_CONFIG_DIR=/x/cfg RPI_SETUP_SYSTEM_CONFIG_DIR="$sys" config_dir)"
assert_ok "config_is_system in the system folder" \
    env -u RPI_SETUP_CONFIG_DIR RPI_SETUP_SYSTEM_CONFIG_DIR="$sys" bash -c '. "$1/lib/common.sh"; config_is_system' _ "$ROOT"
assert_contains "a config/rpi-setup.env next to the system file is reported" "is ignored" \
    "$(fake="$(mktemp -d)"; mkdir "$fake/config"; touch "$fake/config/rpi-setup.env"
       (unset RPI_SETUP_CONFIG_DIR; RPI_SETUP_ROOT="$fake" RPI_SETUP_SYSTEM_CONFIG_DIR="$sys" warn_shadowed_config) 2>&1; rm -rf "$fake")"
rm -rf "$sys"

# move_config (root only): moves the file out of the checkout, private to root.
if [[ $EUID -eq 0 ]]; then
    sys="$(mktemp -d)/etc" fake="$(mktemp -d)"
    mkdir -p "$fake/config/local"
    printf 'WEB_TITLE=Mine\n' >"$fake/config/rpi-setup.env"
    ( unset RPI_SETUP_CONFIG_DIR; RPI_SETUP_ROOT="$fake" RPI_SETUP_SYSTEM_CONFIG_DIR="$sys" move_config ) >/dev/null 2>&1
    assert_eq "move_config moves the settings" "WEB_TITLE=Mine" "$(cat "$sys/rpi-setup.env" 2>/dev/null)"
    assert_eq "move_config makes the file root-only" "600 root" "$(stat -c '%a %U' "$sys/rpi-setup.env" 2>/dev/null)"
    assert_eq "move_config makes the folder root-only" "700" "$(stat -c %a "$sys" 2>/dev/null)"
    assert_ok "move_config removes the checkout copy and its split files" \
        test ! -e "$fake/config/rpi-setup.env" -a ! -e "$fake/config/local"
    printf 'WEB_TITLE=Other\n' >"$fake/config/rpi-setup.env"
    assert_fails "move_config never overwrites the system file" \
        env -u RPI_SETUP_CONFIG_DIR RPI_SETUP_ROOT="$fake" RPI_SETUP_SYSTEM_CONFIG_DIR="$sys" bash -c '. "$1/lib/common.sh"; move_config' _ "$ROOT"
    assert_eq "move_config left the system file alone" "WEB_TITLE=Mine" "$(cat "$sys/rpi-setup.env")"
    rm -rf "$(dirname "$sys")" "$fake"
else
    skip "move_config tests (run with sudo to include them)"
fi

for v in yes YES true on 1; do assert_ok "setting_on: $v" eval "X=$v; setting_on X"; done
for v in no False off 0; do assert_fails "setting_on: $v is off" eval "X=$v; setting_on X"; done
assert_contains "setting_on dies naming the setting" "X must be yes or no" "$( (X=maybe; setting_on X) 2>&1 || true)"
assert_ok    "require_port accepts 8080"  eval 'P=8080; require_port P'
assert_fails "require_port rejects 0"     eval 'P=0; require_port P'
assert_fails "require_port rejects 65536" eval 'P=65536; require_port P'
assert_fails "require_port rejects text"  eval 'P=http; require_port P'
assert_ok    "valid_hostname accepts homepi-1" valid_hostname homepi-1
assert_fails "valid_hostname rejects a dot"    valid_hostname home.pi
assert_fails "valid_hostname rejects a leading -" valid_hostname -pi
assert_ok    "require_image_ref accepts repo/name:tag" eval 'I=ghcr.io/netalertx/netalertx:latest; require_image_ref I'
assert_fails "require_image_ref rejects spaces" eval 'I="a b"; require_image_ref I'

s1="$(gen_secret 24)"; s2="$(gen_secret 24)"
if [[ "$s1" =~ ^[A-Za-z0-9]{24}$ && "$s1" != "$s2" ]]; then
    pass "gen_secret makes distinct 24-character alphanumeric secrets"
else
    fail "gen_secret produced '$s1' / '$s2'"
fi

tmp="$(mktemp -d)"
assert_ok    "write_if_changed writes a new file"      eval "echo a | write_if_changed '$tmp/f' 0600"
assert_fails "write_if_changed reports unchanged"      eval "echo a | write_if_changed '$tmp/f' 0600"
assert_eq    "write_if_changed applies the mode"       "600" "$(stat -c %a "$tmp/f")"
assert_ok    "write_if_changed reports a change"       eval "echo b | write_if_changed '$tmp/f'"
assert_eq    "write_if_changed wrote the new content"  "b" "$(cat "$tmp/f")"

printf 'dtparam=audio=on\n[all]\n' >"$tmp/config.txt"
assert_fails "boot_config_block leaves config.txt alone without options" eval "printf '' | boot_config_block '$tmp/config.txt'"
assert_ok    "boot_config_block adds its block" eval "printf 'dtparam=pciex1_gen=3\n' | boot_config_block '$tmp/config.txt'"
assert_fails "boot_config_block is idempotent" eval "printf 'dtparam=pciex1_gen=3\n' | boot_config_block '$tmp/config.txt'"
assert_contains "boot_config_block keeps the original lines" "dtparam=audio=on" "$(cat "$tmp/config.txt")"
assert_ok    "boot_config_block removes its block" eval "printf '' | boot_config_block '$tmp/config.txt'"
assert_eq    "boot_config_block restores the file" $'dtparam=audio=on\n[all]' "$(cat "$tmp/config.txt")"

printf 'Raspberry Pi 5 Model B Rev 1.0\0' >"$tmp/model"
assert_ok    "is_pi5 on a Pi 5"  eval "RPI_SETUP_MODEL_FILE='$tmp/model' is_pi5"
assert_ok    "is_pi on a Pi 5"   eval "RPI_SETUP_MODEL_FILE='$tmp/model' is_pi"
printf 'Raspberry Pi Compute Module 5 Rev 1.0\0' >"$tmp/model"
assert_ok    "is_pi5 on a CM5"   eval "RPI_SETUP_MODEL_FILE='$tmp/model' is_pi5"
printf 'Raspberry Pi 4 Model B Rev 1.5\0' >"$tmp/model"
assert_fails "is_pi5 is false on a Pi 4" eval "RPI_SETUP_MODEL_FILE='$tmp/model' is_pi5"
assert_fails "is_pi5 is false off a Pi"  eval "RPI_SETUP_MODEL_FILE='$tmp/missing' is_pi5"
rm -rf "$tmp"

if [[ $EUID -eq 0 ]]; then
    sec=/var/lib/rpi-setup/secrets/citest-$$.env
    save_secret "citest-$$" A one
    save_secret "citest-$$" B two
    save_secret "citest-$$" A three
    assert_eq "save_secret replaces a key and keeps others" $'B=two\nA=three' "$(cat "$sec")"
    assert_eq "save_secret file is root-only" "600" "$(stat -c %a "$sec")"
    rm -f "$sec"
else
    skip "save_secret test needs root"
fi

# --- host/flash.sh: first_partition -------------------------------------------
# The name rule only: without the stub, lsblk would list the partitions of a
# real disk with that name on the machine running the tests (a runner's NVMe
# disk starts with p13, for one).
lsblk() { return 1; }
assert_eq "first_partition sda"     "/dev/sda1"       "$(first_partition /dev/sda)"
assert_eq "first_partition vda"     "/dev/vda1"       "$(first_partition /dev/vda)"
assert_eq "first_partition mmcblk0" "/dev/mmcblk0p1"  "$(first_partition /dev/mmcblk0)"
assert_eq "first_partition nvme0n1" "/dev/nvme0n1p1"  "$(first_partition /dev/nvme0n1)"
assert_eq "first_partition loop0"   "/dev/loop0p1"    "$(first_partition /dev/loop0)"
unset -f lsblk

# --- host/flash.sh: confirm_device --------------------------------------------
assert_fails "confirm_device rejects a non-block path" confirm_device /nonexistent/device
assert_contains "confirm_device explains the rejection" "Not a block device" \
    "$( (confirm_device /nonexistent/device) 2>&1 || true)"

# --- host/flash.sh: ask_credentials (non-interactive branches) ----------------
# PI_USER/PI_PASS are pre-set so ask_credentials never reaches its read prompts.
assert_ok    "ask_credentials accepts a valid user/password"   eval 'PI_USER=pi PI_PASS=longpassword; ask_credentials'
assert_ok    "ask_credentials accepts umlauts and spaces in the password" eval $'PI_USER=pi PI_PASS=\'gr\xc3\xbc\xc3\x9fe aus k\xc3\xb6ln\'; ask_credentials'
assert_fails "ask_credentials rejects an uppercase username"   eval 'PI_USER=Pi PI_PASS=longpassword; ask_credentials'
assert_fails "ask_credentials rejects a username with spaces"  eval 'PI_USER="pi user" PI_PASS=longpassword; ask_credentials'
assert_fails "ask_credentials rejects a colon in the password" eval 'PI_USER=pi PI_PASS=a:b; ask_credentials'
assert_fails "ask_credentials rejects a tab in the password"   eval $'PI_USER=pi PI_PASS=\'long\tpassword\'; ask_credentials'
assert_contains "ask_credentials warns on short passwords" "shorter than 8" \
    "$( (PI_USER=pi PI_PASS=short ask_credentials) 2>&1 || true)"
assert_eq "flash.sh never sets USER, which real_user falls back to" "" \
    "$(grep -nE '^[[:space:]]*(export[[:space:]]+)?USER=' "$ROOT/host/flash.sh" || true)"

# --- host/flash.sh: generate_hash ---------------------------------------------
if command -v openssl >/dev/null 2>&1; then
    h="$(generate_hash 'correct horse')"
    if [[ "$h" == "\$6\$"* ]]; then
        pass "generate_hash produces a SHA-512 crypt hash"
    else
        fail "generate_hash produced '$h'"
    fi
else
    skip "generate_hash test needs openssl"
fi

# --- host/flash.sh: usage / -l do not need root --------------------------------
assert_contains "flash.sh -h prints usage" "Usage:" "$(bash "$ROOT/host/flash.sh" -h 2>&1)"
assert_ok "flash.sh -l lists candidate disks without root" bash "$ROOT/host/flash.sh" -l

finish_tests
