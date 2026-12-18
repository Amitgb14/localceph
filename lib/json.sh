# SPDX-License-Identifier: Apache-2.0
# localceph.sh: JSON output for status and info, and the status command.
# Sourced by localceph.sh, not run on its own.

# ---------------------------------------------------------------- JSON ---

json_str() {
  local s=$1
  s=${s//\\/\\\\}; s=${s//\"/\\\"}; s=${s//$'\n'/\\n}; s=${s//$'\t'/\\t}; s=${s//$'\r'/}
  printf '"%s"' "$s"
}

json_str_or_null() { if [[ -n $1 ]]; then json_str "$1"; else printf null; fi; }

json_list() { local o='' x; for x in "$@"; do o+=${o:+,}$(json_str "$x"); done; printf '[%s]' "$o"; }

# Endpoints, S3 user and cluster identity as one JSON object's members.
json_info_members() {
  local ak sk mon_host rgws=() c first=1
  ak=$(state_get s3_access_key); sk=$(state_get s3_secret_key)
  mon_host=$(sed -n 's/^mon_host = //p' "$DATA_DIR/etc/ceph.conf" 2>/dev/null || true)
  if ((MULTI)); then
    while read -r c; do [[ -n $c ]] && rgws+=("$(json_str "$c")"); done < <(rgw_endpoints)
  else
    for c in $(our_containers rgw); do
      rgws+=("$(json_str "$(rgw_scheme)://$(rgw_reach_ip):$((C_rgw_port + ${c##*.}))")")
    done
  fi
  printf '"version":%s,"fsid":%s,"image":%s,"data_dir":%s,' \
    "$(json_str "$LOCALCEPH_VERSION")" "$(json_str "$(state_get fsid)")" \
    "$(json_str "$(state_get image)")" "$(json_str "$DATA_DIR")"
  printf '"ceph_conf":%s,"admin_keyring":%s,"env_file":%s,' \
    "$(json_str "$DATA_DIR/etc/ceph.conf")" \
    "$(json_str "$DATA_DIR/etc/ceph.client.admin.keyring")" "$(json_str "$DATA_DIR/env")"
  printf '"mon_host":%s,"s3_endpoints":[%s],' "$(json_str "$mon_host")" "$(IFS=,; echo "${rgws[*]}")"
  printf '"s3_dns_name":%s,' "$(json_str "$C_rgw_dns_name")"
  printf '"s3_balanced_endpoint":%s,"s3_ca_bundle":%s,' "$(json_str_or_null "$(lb_endpoint)")" "$(json_str_or_null "$(rgw_ca_file)")"
  if [[ -n $ak ]]; then
    printf '"s3":{"user":%s,"access_key":%s,"secret_key":%s}' \
      "$(json_str "$(state_get s3_user)")" "$(json_str "$ak")" "$(json_str "$sk")"
  else
    printf '"s3":null'
  fi
}

json_daemons() {
  local c n first=1
  printf '['
  for c in $(our_containers); do
    n=${c#"$PREFIX"-}
    ((first)) || printf ','
    first=0
    printf '{"name":%s,"type":%s,"state":%s}' "$(json_str "$n")" "$(json_str "${n%%.*}")" \
      "$(json_str "$(container_state "$n")")"
  done
  printf ']'
}

# Members every status --json has, one host or several.
json_common_members() {
  printf '"mode":%s,"profile":%s,"config_file":%s,"results_dir":%s,"created":%s' \
    "$(json_str "$( ((MULTI)) && echo multi || echo single)")" "$(json_str "$PROFILE")" \
    "$(json_str "${CONFIG_FILE:-}")" "$(json_str "$(realpath -m "$C_results_dir")")" \
    "$(json_str "$(state_get created)")"
}

require_cluster() {
  [[ -f $STATE_FILE ]] || DIE_CODE=$EX_DOWN die "No cluster found in $DATA_DIR." "$0 up"
}

cmd_info() {
  require_cluster
  if ((OPT_JSON)); then
    printf '{%s}\n' "$(json_info_members)"
  else
    print_info
  fi
}

cmd_status() {
  require_cluster
  local h
  h=$(current_health)
  if ((OPT_JSON)); then
    local cj=null
    [[ $h != NOT_RUNNING ]] && cj=$(ceph_cmd status -f json 2>/dev/null) || true
    [[ -n $cj ]] || cj=null
    local d t; local -A cnt=([mon]=0 [mgr]=0 [osd]=0 [rgw]=0)
    d=$(json_daemons)
    for t in mon mgr osd rgw; do cnt[$t]=$(our_containers "$t" | count_lines); done
    printf '{"health":%s,%s,"hosts":[{"name":"local","addr":%s,"reachable":true,"mon":%s,"mgr":%s,"osd":%s,"rgw":%s,"daemons":%s}],"pending":{"added":[],"removed":[],"grown":[]},"daemons":%s,%s,"ceph":%s}\n' \
      "$(json_str "$h")" "$(json_common_members)" "$(json_str "$C_host_ip")" \
      "${cnt[mon]}" "${cnt[mgr]}" "${cnt[osd]}" "${cnt[rgw]}" "$d" "$d" "$(json_info_members)" "$cj"
    exit "$(health_exit_code "$h")"
  fi
  local c
  printf '%sDaemons%s\n' "$C_BLD" "$C_RST"
  while read -r c; do
    [[ -n $c ]] || continue
    printf '  %-22s %s\n' "$c" "$(container_state "${c#"$PREFIX"-}")"
  done < <(our_containers)
  echo
  if [[ -n $(running_mon) ]]; then
    printf '%sCluster%s\n' "$C_BLD" "$C_RST"
    ceph_cmd -s | sed 's/^/  /'
  else
    warn "No monitor is running, so cluster status is not available. Start it with: $0 up"
  fi
  echo
  print_info
  exit "$(health_exit_code "$h")"
}

cmd_wait() {
  require_cluster
  local h
  printf 'Waiting up to %ss for HEALTH_OK ... ' "$OPT_TIMEOUT"
  if wait_healthy "$OPT_TIMEOUT"; then
    printf '%sok%s\n' "$C_GRN" "$C_RST"
    return 0
  fi
  h=$(current_health)
  printf '%s%s%s\n' "$C_RED" "$h" "$C_RST"
  [[ $h == NOT_RUNNING ]] && exit "$EX_DOWN"
  ceph_cmd health detail 2>/dev/null | head -n 20 | sed 's/^/  /' || true
  exit "$EX_TIMEOUT"
}

