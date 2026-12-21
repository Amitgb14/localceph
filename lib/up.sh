# SPDX-License-Identifier: Apache-2.0
# localceph.sh: up on one host, and the info it prints.
# Sourced by localceph.sh, not run on its own.

# ------------------------------------------------------------ commands ---

# On an existing cluster, never ask for fewer daemons than exist: removing
# daemons is not supported, and the counts feed ceph.conf (pool size).
keep_existing_counts() {
  local t have var
  for t in mon mgr osd rgw; do
    have=$(existing "$t" | count_lines)
    var=C_$t
    if ((${!var} < have)); then
      local env=${t^^}
      [[ -n ${!env:-} ]] && warn "$env=${!var} is lower than the $have that exist. Removing daemons is not supported; keeping $have."
      printf -v "$var" '%s' "$have"
    fi
  done
}

cmd_up() {
  now_us; UP_T0=$NOW_US
  [[ $(state_get fsid) ]] && FRESH=0 || FRESH=1
  upgrade_pending_check
  other_cluster_check
  check_inputs
  ((FRESH)) || keep_existing_counts
  mapfile -t DEVICES < <(osd_devices)
  local bsteps=0
  ((C_rgw > 0)) && bucket_setup_wanted && bsteps=1
  STEPS=$((4 + (C_osd > 0) + (C_rgw > 0) + ($(pool_list | count_lines) > 0) + bsteps))
  if [[ -n $C_pools ]] && ((C_osd == 0)); then usage_err "pools need at least one OSD."; fi

  step "Pre-flight checks ($PROFILE)"
  single_host_checks
  if ((${#CHK_ST[@]})) && printf '%s\n' "${CHK_ST[@]}" | grep -qx FAIL; then
    end_step_fail
    print_checks problems
    if ((!IGNORE_CHECKS)); then
      DIE_CODE=$EX_PREFLIGHT die "Pre-flight check failed for profile '$PROFILE'." "fix the items above, or add --ignore-checks to go ahead anyway ($0 check shows every check)"
    fi
    warn "Going ahead despite failed checks (--ignore-checks)."
    IN_STEP=1
  fi
  local w i
  for i in "${!CHK_ST[@]}"; do
    [[ ${CHK_ST[$i]} == WARN ]] && warn "${CHK_NM[$i]}: ${CHK_DT[$i]}"
  done
  check_devices
  check_ports
  ensure_image
  local mode=''
  ((ROOTLESS)) && mode=' (rootless)'
  step_ok "$RT$mode, ${IMAGE##*/}"

  mkdir -p "$DATA_DIR"/{etc,mon,mgr,osd,rgw}
  volumes

  local i
  step "Starting monitors ($C_mon)"
  if ((FRESH)); then
    bootstrap_cluster
  else
    FSID=$(state_get fsid)
    local have
    have=$(existing_mons | count_lines)
    ((C_mon >= have)) || warn "MON=$C_mon is lower than the $have monitors that exist. Removing monitors is not supported; keeping $have."
    ((C_mon > have)) || C_mon=$have
    write_ceph_conf
  fi
  for ((i = 0; i < C_mon; i++)); do
    # A monitor that joins a running cluster needs the others up first.
    if ((!FRESH)) && [[ ! -f $DATA_DIR/mon/ceph-$(mon_name "$i")/done ]]; then
      wait_until 120 "monitor quorum" quorum_is 1
    fi
    create_mon "$i" "$FRESH"
  done
  wait_until 180 "all $C_mon monitors to join quorum" quorum_is "$C_mon"
  local names=()
  for ((i = 0; i < C_mon; i++)); do names+=("$(mon_name "$i")"); done
  step_ok "quorum: $(IFS=,; echo "${names[*]}")"
  # Older clusters restarted after 'down' had noout set; clear it.
  ceph_cmd osd unset noout >/dev/null 2>&1 || true

  step "Starting manager ($C_mgr)"
  for ((i = 0; i < C_mgr; i++)); do create_mgr "$i"; done
  if ((C_mgr > 0)); then
    wait_until 180 "the manager to become active" mgr_available
    step_ok "active: mgr.$(ceph_cmd mgr stat -f json 2>/dev/null | sed -n 's/.*"active_name": *"\([^"]*\)".*/\1/p')"
  else
    step_ok "skipped"
  fi

  if ((C_osd > 0)); then
    local have_osd
    have_osd=$(existing_osds | count_lines)
    ((C_osd >= have_osd)) || warn "OSD=$C_osd is lower than the $have_osd OSDs that exist. Removing OSDs is not supported; keeping $have_osd."
    ((C_osd > have_osd)) || C_osd=$have_osd
    step "Creating OSDs ($C_osd)"
    for ((i = have_osd; i < C_osd; i++)); do create_osd "$i"; done
    local id desc=()
    local cpus=() idx
    mapfile -t cpus < <(split_list "$C_osd_cpus")
    while read -r id; do
      local od=$DATA_DIR/osd/ceph-$id
      if [[ -f $od/localceph-device ]]; then
        desc+=("osd.$id $(cat "$od/localceph-device")$([[ -f $od/localceph-db-device ]] && echo "+db:$(cat "$od/localceph-db-device")")")
      else
        desc+=("osd.$id file:$C_osd_size$(ssd_tag)")
      fi
      idx=$(cat "$od/localceph-index" 2>/dev/null || echo "$id")
      EXTRA_RUN=()
      # CPU pinning applies when the container is created.
      if [[ -n ${cpus[$idx]:-} && ${cpus[$idx]} != - ]]; then
        EXTRA_RUN=(--cpuset-cpus "${cpus[$idx]}")
        [[ $(container_state "osd.$id") == absent ]] || \
          warn "osd.$id: osd_cpus takes effect only for new containers (purge and up to apply)."
      fi
      tune_file_osd "$id"
      start_daemon "osd.$id" osd ceph-osd -i "$id"
      EXTRA_RUN=()
    done < <(existing_osds)
    wait_until 300 "$C_osd OSDs to come up" osds_up "$C_osd"
    set_ssd_classes
    # BlueStore's database needs ~750M even on an empty OSD: over the 6%
    # warning ratio on small image files. Real disks keep the default.
    # The option (and the warning) are new in umbrella (v21): skip it on
    # older releases, which would answer "unrecognized config option".
    if [[ $PROFILE == dev && $(osd_backing) != disk ]] && ceph_has_option bluestore_bluefs_warn_ratio; then
      run ceph_cmd config set osd bluestore_bluefs_warn_ratio 0.25 || true
    fi
    step_ok "$(IFS=,; echo "${desc[*]}" | sed 's/,/, /g')"
  fi

  if [[ -n $(pool_list) ]]; then
    step "Creating pools"
    step_ok "$(create_pools)"
  fi

  if ((C_rgw > 0)); then
    step "Starting RGW ($C_rgw)"
    ensure_rgw_data_pool
    ensure_rgw_tls
    for ((i = 0; i < C_rgw; i++)); do create_rgw "$i"; done
    for ((i = 0; i < C_rgw; i++)); do
      wait_until 300 "rgw.$i on port $((C_rgw_port + i))" rgw_ready $((C_rgw_port + i))
    done
    ensure_s3_user
    up_lb
    local ports=$C_rgw_port
    ((C_rgw > 1)) && ports+="-$((C_rgw_port + C_rgw - 1))"
    rgw_lb_on && ports+=", balancer on $C_rgw_lb_port"
    step_ok "$(rgw_scheme), port $ports"
    if ((bsteps)); then
      step "Setting up buckets"
      setup_buckets
      step_ok "$BUCKETS_SUMMARY"
    fi
  else
    remove_lb
  fi

  step "Waiting for health"
  local h t=60
  ((OPT_WAIT_HEALTHY)) && t=$OPT_TIMEOUT
  wait_healthy "$t" || true
  h=$(current_health)
  step_ok "$h"

  write_info
  local took; took=$(since "$UP_T0")
  log "up finished in $took: $h"
  echo
  if [[ $h == HEALTH_OK* ]]; then
    printf '%s✔ Ceph cluster is ready (HEALTH_OK) in %s%s\n' "$C_GRN$C_BLD" "$took" "$C_RST"
  else
    printf '%s⚠ Ceph cluster is up after %s but not healthy yet:%s\n' "$C_YLW$C_BLD" "$took" "$C_RST"
    ceph_cmd health detail 2>/dev/null | sed 's/^/  /' | head -n 20 || true
  fi
  echo
  print_info
  if ((OPT_WAIT_HEALTHY)) && [[ $h != HEALTH_OK ]]; then
    printf '%s✘ Not HEALTH_OK after %ss (--wait-healthy).%s\n' "$C_RED" "$OPT_TIMEOUT" "$C_RST" >&2
    exit "$EX_TIMEOUT"
  fi
}

write_info() {
  local f=$DATA_DIR/env ak sk
  ak=$(state_get s3_access_key); sk=$(state_get s3_secret_key)
  {
    echo "# source this file: . $f"
    echo "export CEPH_CONF=$DATA_DIR/etc/ceph.conf"
    echo "export CEPH_KEYRING=$DATA_DIR/etc/ceph.client.admin.keyring"
    local ep ca
    ep=$(s3_url)
    ca=$(rgw_ca_file)
    if [[ -n $ak ]] && { ((MULTI)) || [[ -n $(our_containers rgw) ]]; } && [[ -n $ep ]]; then
      echo "export AWS_ACCESS_KEY_ID=$ak"
      echo "export AWS_SECRET_ACCESS_KEY=$sk"
      echo "export AWS_ENDPOINT_URL=$ep"
      echo "export AWS_DEFAULT_REGION=default"
      [[ -n $ca ]] && echo "export AWS_CA_BUNDLE=$ca"
    fi
  } >"$f"
  chmod 600 "$f"
  print_info >"$DATA_DIR/cluster-info.txt" 2>/dev/null || true
}

print_info() {
  local ak sk n
  ak=$(state_get s3_access_key); sk=$(state_get s3_secret_key)
  printf '  %-12s: %s\n' "Ceph" "$(state_get image)"
  printf '  %-12s: %s\n' "fsid" "$(state_get fsid)"
  printf '  %-12s: %s\n' "Data" "$DATA_DIR"
  printf '  %-12s: %s\n' "ceph.conf" "$DATA_DIR/etc/ceph.conf"
  local eps=()
  if ((MULTI)); then
    mapfile -t eps < <(rgw_endpoints)
  else
    local i
    n=$(our_containers rgw | count_lines)
    for ((i = 0; i < n; i++)); do eps+=("$(rgw_scheme)://$(rgw_reach_ip):$((C_rgw_port + i))"); done
  fi
  if ((${#eps[@]} > 0)) && [[ -n $ak ]]; then
    local e lb ca
    lb=$(lb_endpoint); ca=$(rgw_ca_file)
    [[ -n $lb ]] && printf '  %-12s: %s\n' "S3 balanced" "$lb  (use this one: spreads over every RGW below)"
    for e in "${eps[@]}"; do
      printf '  %-12s: %s\n' "S3 endpoint" "$e"
    done
    [[ -n $ca ]] && printf '  %-12s: %s\n' "S3 CA" "$ca  (self-made: trust it, e.g. AWS_CA_BUNDLE, curl --cacert)"
    if [[ $C_rgw_bind == 0.0.0.0 ]]; then
      local lan
      lan=$(hostname -I 2>/dev/null | awk '{print $1}')
      printf '  %-12s: %s\n' "From network" "S3 listens on every address${lan:+ (e.g. $(rgw_scheme)://$lan:$C_rgw_port)}; open the port in the firewall if needed"
    fi
    if [[ -n $C_rgw_dns_name ]]; then
      printf '  %-12s: %s\n' "Bucket URLs" "$(rgw_scheme)://<bucket>.$C_rgw_dns_name:$( [[ -n $lb ]] && echo "$C_rgw_lb_port" || echo "$C_rgw_port") (virtual-hosted style)"
    fi
    if [[ -n $C_buckets ]]; then
      printf '  %-12s: %s\n' "Buckets" "$(bucket_list | cut -d: -f1 | paste -sd' ' -)  (details: $0 buckets)"
    fi
    printf '  %-12s: %s\n' "Access key" "$ak"
    printf '  %-12s: %s\n' "Secret key" "$sk"
  fi
  echo
  echo "  Run commands: $0 ceph -s"
  echo "  S3/env vars:  . $DATA_DIR/env"
  echo "  Stop:         $0 down     (keeps data)"
  echo "  Remove all:   $0 purge"
}

