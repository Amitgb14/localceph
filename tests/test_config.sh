#!/usr/bin/env bash
# Tests for reading and changing the config file: load_config_file,
# load_layout, load_config (what wins over what), config_key_ok,
# config_edit, config_rewrite and config_drop_host.
#
#   bash tests/test_config.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# Start from a clean environment: these variables override the config.
unset MON MGR OSD RGW VERSION IMAGE RUNTIME DATA_DIR HOSTS PROFILE LAYOUT CONFIG \
      OPT_PROFILE OPT_LAYOUT FORCE DEBUG IGNORE_CHECKS OPT_IGNORE_CHECKS
export XDG_CONFIG_HOME=$TMP/xdg HOME=$TMP/home
mkdir -p "$HOME"
cd "$TMP" || exit 1

conf() { printf '%s\n' "$@" >"$TMP/c.conf"; }
# load_config sets PROFILE, LAYOUT and DATA_DIR, which it also reads as
# overrides: a real run calls it once, so forget them between calls.
# lc [VAR=value...]: a fresh load_config with these overrides set.
OVERRIDES=(PROFILE LAYOUT DATA_DIR MON MGR OSD RGW OPT_PROFILE OPT_LAYOUT)
lc() {
  unset "${OVERRIDES[@]}"
  PREFIX=localceph
  local kv; for kv in "$@"; do printf -v "${kv%%=*}" '%s' "${kv#*=}"; done
  load_config
}

# --- load_config_file ------------------------------------------------------
set_defaults; NODE_OVR=()
conf '# a comment' '' '  mon = 3   # trailing comment' 'OSD=4' 'osd_devices = /dev/sdb, /dev/sdc' \
     'rgw_port =8081' 's3_user = ' 'node2.osd = 2' 'node2.osd_devices = /dev/vdb'
capture load_config_file "$TMP/c.conf"
eq "config file reads without messages" "" "$OUT"
load_config_file "$TMP/c.conf"
eq "key = value"                 3                  "$C_mon"
eq "keys are case-insensitive"   4                  "$C_osd"
eq "values keep inner spaces"    "/dev/sdb, /dev/sdc" "$C_osd_devices"
eq "no space around ="           8081               "$C_rgw_port"
eq "empty value"                 ""                 "$C_s3_user"
eq "per-host count"              2                  "${NODE_OVR[node2.osd]:-}"
eq "per-host devices"            /dev/vdb           "${NODE_OVR[node2.osd_devices]:-}"
eq "untouched keys keep defaults" 1                 "$C_mgr"

set_defaults; NODE_OVR=()
conf 'bogus = 1' 'node2.rgw_port = 9000' 'mon = 2'
capture load_config_file "$TMP/c.conf"
eq "unknown keys are skipped, not fatal" 0 "$RC"
[[ $OUT == *"unknown setting 'bogus'"* ]] && pass "unknown key warns" || fail "unknown key warns" "$OUT"
[[ $OUT == *"'rgw_port' cannot be set per host"* ]] && pass "non per-host key warns" || fail "non per-host key warns" "$OUT"
QUIET_CONFIG=1 capture load_config_file "$TMP/c.conf"
eq "QUIET_CONFIG hides warnings" "" "$OUT"
load_config_file "$TMP/c.conf" 2>/dev/null
eq "known keys after unknown ones still load" 2 "$C_mon"
eq "skipped per-host key is not stored" "" "${NODE_OVR[node2.rgw_port]:-}"

conf 'mon = 1' 'this is not a setting'
dies "unreadable line is a usage error" 2 "c.conf:2: cannot read line" load_config_file "$TMP/c.conf"

conf '$(touch pwned) = 1'
dies "command in a key is refused" 2 "cannot read line" load_config_file "$TMP/c.conf"
conf 'mon = `touch pwned`' 'osd = $(touch pwned)'
set_defaults; load_config_file "$TMP/c.conf"
[[ ! -e $TMP/pwned ]] && pass "config file never runs code" || fail "config file never runs code"
eq "backticks stay text" '`touch pwned`' "$C_mon"

printf 'mon = 5' >"$TMP/c.conf"   # no final newline
set_defaults; load_config_file "$TMP/c.conf"
eq "last line without newline is read" 5 "$C_mon"

set_defaults; DATA_DIR_EXPLICIT=0; conf 'data_dir = /srv/lc'
load_config_file "$TMP/c.conf"
eq "data_dir marks it explicit" 1 "$DATA_DIR_EXPLICIT"

# --- load_layout -----------------------------------------------------------
set_defaults; load_layout full
eq "layout full mon"   3       "$C_mon"
eq "layout full rgw"   2       "$C_rgw"
eq "layout full pools" rbd:rbd "$C_pools"
set_defaults; conf 'osd = 6'; load_layout "$TMP/c.conf"
eq "layout from a file" 6 "$C_osd"
dies "unknown layout" 2 "Unknown layout 'huge'" load_layout huge

# --- load_config: defaults < profile < file < layout < environment ---------
CONFIG=$TMP/c.conf
conf 'mon = 3' 'osd = 2'
lc
eq "default profile is dev"     dev "$C_profile"
eq "file sets counts"           3   "$C_mon"
eq "dev pool size is auto"      auto "$C_pool_size"
eq "public_network from host_ip" 127.0.0.1/32 "$C_public_network"
eq "one host is not multi"      0   "$MULTI"
eq "state file in data dir"     "$C_data_dir/state" "$STATE_FILE"

conf 'profile = production' 'osd = 2'
lc
eq "profile from the file"      production "$C_profile"
eq "production pool size 3"     3          "$C_pool_size"
conf 'profile = production' 'pool_size = 2'
lc
eq "file beats profile defaults" 2 "$C_pool_size"

conf 'bench_mode = true'
lc
eq "old bench_mode means benchmark" benchmark "$C_profile"

conf 'profile = dev'
lc PROFILE=benchmark
eq "PROFILE= beats the file" benchmark "$C_profile"
lc OPT_PROFILE=production PROFILE=benchmark
eq "--profile beats PROFILE=" production "$C_profile"
dies "unknown profile" 2 "Unknown profile 'fast'" lc OPT_PROFILE=fast

capture eval 'lc OPT_PROFILE=ha; echo "PROFILE=$PROFILE LAYOUT=$LAYOUT MON=$C_mon"'
[[ $OUT == *"'ha' is a layout"* && $OUT == *"PROFILE=dev LAYOUT=ha MON=3"* ]] &&
  pass "old --profile <layout> still works, with a warning" || fail "old --profile <layout> still works, with a warning" "$OUT"

conf 'mon = 1' 'layout = s3'
lc
eq "layout in the file" 3 "$C_osd"
eq "layout sets rgw"    1 "$C_rgw"
lc OPT_LAYOUT=ha
eq "--layout beats the file's layout" 3 "$C_mon"
lc MON=5 OSD=7
eq "MON= beats the layout" 5 "$C_mon"
eq "OSD= beats the layout" 7 "$C_osd"

conf 'data_dir = /srv/lc'
lc
eq "data_dir from the file" /srv/lc/state "$STATE_FILE"
lc DATA_DIR=/opt/x
eq "DATA_DIR= wins" /opt/x/state "$STATE_FILE"

conf 'hosts = node1=10.0.0.1, node2=10.0.0.2' 'data_dir = /srv/lc'
lc
eq "hosts makes it multi-host" 1 "$MULTI"
eq "controller data in cluster/" /srv/lc/cluster/state "$STATE_FILE"
conf 'node_name = node2' 'data_dir = /srv/lc' 'hosts = x'
lc
eq "a node is not the controller" 0 "$MULTI"
eq "node data in <host>/" /srv/lc/node2/state "$STATE_FILE"
eq "node containers carry its name" localceph-node2 "$PREFIX"

unset CONFIG
rm -f "$TMP/c.conf"
mkdir -p "$XDG_CONFIG_HOME/localceph"
echo 'mon = 3' >"$XDG_CONFIG_HOME/localceph/localceph.conf"
eq "finds the user config" "$XDG_CONFIG_HOME/localceph/localceph.conf" "$(find_config)"
echo 'mon = 5' >./localceph.conf
eq "./localceph.conf comes first" ./localceph.conf "$(find_config)"
rm -f ./localceph.conf
CONFIG=$TMP/missing.conf
dies "CONFIG= must exist" 1 "Config file not found" find_config
unset CONFIG

# --- config_key_ok ---------------------------------------------------------
for k in mon osd_devices rgw_dns_name hosts layout node1.osd node-2.osd_devices; do
  ok "editable: $k" config_key_ok "$k"
done
for k in node_name node_fsid bench_mode bogus node1.rgw_port 1node.osd Node.osd ''; do
  no "not editable: '$k'" config_key_ok "$k"
done

# --- config_edit -----------------------------------------------------------
F=$TMP/edit.conf
printf '%s\n' '# my cluster' 'mon = 1   # one is enough' 'OSD = 2' 'rgw = 0' >"$F"
config_edit "$F" mon 3
eq "set replaces the line, keeps its comment" \
  "$(printf '%s\n' '# my cluster' 'mon = 3   # one is enough' 'OSD = 2' 'rgw = 0')" "$(cat "$F")"
config_edit "$F" osd 4
grep -qx 'osd = 4' "$F" && ! grep -q 'OSD = 2' "$F" && pass "set matches keys case-insensitively" || fail "set matches keys case-insensitively" "$(cat "$F")"
config_edit "$F" rgw_port 9000
eq "set appends a new key" "rgw_port = 9000" "$(tail -n 1 "$F")"
config_edit "$F" rgw
! grep -q '^rgw =' "$F" && pass "unset deletes the line" || fail "unset deletes the line" "$(cat "$F")"
config_edit "$F" pools ''
grep -qx 'pools = ' "$F" && pass "set to an empty value" || fail "set to an empty value" "$(cat "$F")"
printf '%s\n' 'mon = 1' 'mon = 2' >"$F"
config_edit "$F" mon 5
eq "duplicate keys collapse to one" "mon = 5" "$(cat "$F")"
printf '%s\n' '# mon = 1' 'mon = 2' >"$F"
config_edit "$F" mon 4
eq "commented-out keys stay" "$(printf '%s\n' '# mon = 1' 'mon = 4')" "$(cat "$F")"
set_defaults; load_config_file "$F"
eq "edited file still loads" 4 "$C_mon"

# --- config_rewrite / config_drop_host -------------------------------------
CONFIG_FILE=$TMP/hosts.conf; unset HOSTS
printf '%s\n' 'mon = 1' 'hosts = a=10.0.0.1, b=10.0.0.2, c=10.0.0.3   # three' 'b.osd = 3' 'a.osd = 1' >"$CONFIG_FILE"
config_rewrite 'a=10.0.0.1, c=10.0.0.3' b 'c.osd = 2'
eq "rewrite hosts, drop b.*, append" \
  "$(printf '%s\n' 'mon = 1' 'hosts = a=10.0.0.1, c=10.0.0.3   # three' 'a.osd = 1' 'c.osd = 2')" "$(cat "$CONFIG_FILE")"
[[ -f $CONFIG_FILE.bak ]] && grep -q 'b.osd' "$CONFIG_FILE.bak" && pass "rewrite keeps a .bak" || fail "rewrite keeps a .bak"

printf '%s\n' 'hosts = a=10.0.0.1, b=10.0.0.2' 'b.osd = 3' >"$CONFIG_FILE"
C_hosts='a=10.0.0.1, b=10.0.0.2'
ok "drop a host" config_drop_host b
eq "dropped host is gone" "$(printf '%s\n' 'hosts = a=10.0.0.1')" "$(cat "$CONFIG_FILE")"
C_hosts='a=10.0.0.1'
no "never drop the last host" config_drop_host a
no "dropping an unknown host changes nothing" config_drop_host zz
C_hosts='10.0.0.1, b=10.0.0.2'
printf '%s\n' "hosts = $C_hosts" >"$CONFIG_FILE"
no "refuse when a host has no name" config_drop_host b
eq "file unchanged" "hosts = $C_hosts" "$(cat "$CONFIG_FILE")"
HOSTS=x; no "refuse when HOSTS= is set" config_drop_host b; unset HOSTS

finish
