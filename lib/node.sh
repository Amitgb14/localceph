# SPDX-License-Identifier: Apache-2.0
# localceph.sh: Multi-host: what each host runs (_node actions).
# Sourced by localceph.sh, not run on its own.

# ------------------------------------------------------- multi-host: node ---
#
# On each host of a multi-host cluster the controller runs
#   localceph.sh _node <action>
# with CONFIG pointing at a node config it wrote (node_name, host_ip, this
# host's daemon counts and disks, the MON map, fsid and image). Every action
# only touches this host.

node_init() {
  [[ -n $NODE ]] || usage_err "_node is internal: it runs on each host of a multi-host cluster."
  FSID=$C_node_fsid
  IMAGE=$C_node_image
  [[ -n $IMAGE ]] || resolve_image
  check_inputs
  mapfile -t DEVICES < <(osd_devices)
  mapfile -t DB_DEVICES < <(split_list "$C_osd_db_devices")
  mkdir -p "$DATA_DIR"/{etc,mon,mgr,osd,rgw}
  volumes
}

cmd_node() {
  local action=${1:-}
  (($# > 0)) && shift
  case $action in
    check)
      CHK_ST=() CHK_NM=() CHK_DT=() CHK_FX=()
      IMAGE=${C_node_image:-$IMAGE}
      check_inputs
      run_host_checks
      local i iface mtu
      for i in "${!CHK_ST[@]}"; do
        printf 'CHK\t%s\t%s\t%s\t%s\n' "${CHK_ST[$i]}" "${CHK_NM[$i]}" "${CHK_DT[$i]}" "${CHK_FX[$i]}"
      done
      iface=$(ip -o addr show 2>/dev/null | awk -v ip="$C_host_ip" '{split($4, a, "/")} a[1] == ip {print $2; exit}')
      mtu=$(cat "/sys/class/net/${iface:-lo}/mtu" 2>/dev/null || echo ?)
      printf 'FACT\tmtu\t%s\n' "$mtu"
      printf 'FACT\tdone\t1\n'
      return ;;
    ps)
      local c
      for c in $(our_containers); do printf '%s\t%s\n' "${c#"$PREFIX"-}" "$(container_state "${c#"$PREFIX"-}")"; done
      return ;;
  esac
  node_init
  case $action in
    prepare)
      state_set fsid "$FSID"
      state_set image "$IMAGE"
      write_ceph_conf
      ensure_image >/dev/null
      echo "ready" ;;
    bootstrap)
      # First MON host only: keys and the initial MON map for the whole cluster.
      if [[ ! -f $DATA_DIR/etc/monmap ]]; then
        run ctool ceph-authtool --create-keyring /etc/ceph/ceph.mon.keyring --gen-key -n mon. --cap mon 'allow *'
        run ctool ceph-authtool --create-keyring /etc/ceph/ceph.client.admin.keyring --gen-key -n client.admin \
          --cap mon 'allow *' --cap osd 'allow *' --cap mds 'allow *' --cap mgr 'allow *'
        run ctool ceph-authtool /etc/ceph/ceph.mon.keyring --import-keyring /etc/ceph/ceph.client.admin.keyring
        local args=() kv
        while read -r kv; do args+=(--addv "${kv%%=*}" "${kv#*=}"); done < <(tr ';' '\n' <<<"$C_node_mon_map" | grep .)
        run ctool monmaptool --create --fsid "$FSID" "${args[@]}" /etc/ceph/monmap
      fi
      echo "keys created" ;;
    export-etc)
      tar -C "$DATA_DIR/etc" -cf - ceph.client.admin.keyring ceph.mon.keyring monmap ceph.conf ;;
    import-etc)
      tar -C "$DATA_DIR/etc" -xf - ceph.client.admin.keyring ceph.mon.keyring monmap
      chmod 600 "$DATA_DIR/etc/"*.keyring
      echo "keys received" ;;
    mon)
      ((C_mon > 0)) || { echo "no mon"; return; }
      local dir=$DATA_DIR/mon/ceph-$NODE map=/etc/ceph/monmap
      if [[ ! -f $dir/done ]]; then
        rm -rf "$dir"; mkdir -p "$dir"
        if [[ ${1:-} == join ]]; then
          # A MON added to a running cluster starts from the current map; once
          # started with its address it asks the others to let it join.
          run ceph_cmd mon getmap -o /etc/ceph/monmap.join
          map=/etc/ceph/monmap.join
        fi
        run ctool ceph-mon --mkfs -i "$NODE" --monmap "$map" --keyring /etc/ceph/ceph.mon.keyring
        touch "$dir/done"
      fi
      start_daemon "mon.$NODE" mon ceph-mon -i "$NODE" \
        --public-addrv "[v2:$C_host_ip:$C_mon_port,v1:$C_host_ip:$C_mon_v1_port]"
      echo "mon.$NODE" ;;
    mgr)
      ((C_mgr > 0)) || { echo "no mgr"; return; }
      local dir=$DATA_DIR/mgr/ceph-$NODE
      if [[ ! -f $dir/done ]]; then
        mkdir -p "$dir"
        run ceph_cmd auth get-or-create "mgr.$NODE" mon 'allow profile mgr' osd 'allow *' mds 'allow *' \
          -o "/var/lib/ceph/mgr/ceph-$NODE/keyring"
        touch "$dir/done"
      fi
      start_daemon "mgr.$NODE" mgr ceph-mgr -i "$NODE"
      echo "mgr.$NODE" ;;
    osds)
      local have i id desc=() od
      have=$(existing_osds | count_lines)
      check_devices
      for ((i = have; i < C_osd; i++)); do create_osd "$i"; done
      local cpus=() idx
      mapfile -t cpus < <(split_list "$C_osd_cpus")
      local ids=()
      mapfile -t ids < <(existing_osds)
      for id in "${ids[@]}"; do
        [[ -n $id ]] || continue
        od=$DATA_DIR/osd/ceph-$id
        if [[ -f $od/localceph-device ]]; then desc+=("osd.$id $(cat "$od/localceph-device")"); else desc+=("osd.$id file$(ssd_tag)"); fi
        idx=$(cat "$od/localceph-index" 2>/dev/null || echo "$id")
        EXTRA_RUN=()
        if [[ -n ${cpus[$idx]:-} && ${cpus[$idx]} != - ]]; then EXTRA_RUN=(--cpuset-cpus "${cpus[$idx]}"); fi
        tune_file_osd "$id"
        start_daemon "osd.$id" osd ceph-osd -i "$id" </dev/null
        EXTRA_RUN=()
      done
      (IFS=,; echo "${desc[*]}" | sed 's/,/, /g') ;;
    rgws)
      local i
      ((C_rgw > 0)) && ensure_rgw_data_pool
      ensure_rgw_tls
      for ((i = 0; i < C_rgw; i++)); do create_rgw "$i"; done
      for ((i = 0; i < C_rgw; i++)); do
        wait_until 300 "rgw.$(rgw_id "$i") on $C_host_ip:$((C_rgw_port + i))" rgw_ready $((C_rgw_port + i))
      done
      echo "$C_rgw" ;;
    lb)
      # lb <host:port>...: the S3 balancer on this host.
      (($# > 0)) || usage_err "_node lb <host:port>..."
      start_lb "$@"
      wait_until 60 "the S3 balancer on $C_host_ip:$C_rgw_lb_port" lb_ready "$(rgw_reach_ip)"
      echo ok ;;
    lb-off)
      remove_lb
      echo ok ;;
    s3user)
      ensure_s3_user
      printf '%s %s\n' "$(state_get s3_access_key)" "$(state_get s3_secret_key)" ;;
    pools)
      create_pools ;;
    pool-size)
      # pool-size <n>: the default for new pools, and every pool now.
      local n=${1:-} p cur changed=() failed=() pools=()
      is_num "$n" && ((n > 0)) || usage_err "_node pool-size <copies>"
      # ceph.conf on every host already says so (prepare); running MONs read
      # it only at start, so tell them now.
      run ceph_cmd tell 'mon.*' config set osd_pool_default_size "$n" >/dev/null || true
      # (ceph_cmd reads stdin: list the pools first, not in a pipe.)
      # Erasure-coded pools keep k+m chunks: their size cannot change.
      mapfile -t pools < <(ceph_cmd osd pool ls detail 2>>"$LOG" </dev/null |
        awk '$1 == "pool" && $4 == "replicated" {gsub("\x27", "", $3); print $3}')
      for p in "${pools[@]}"; do
        [[ -n $p ]] || continue
        cur=$(ceph_cmd osd pool get "$p" size 2>>"$LOG" </dev/null | awk '{print $2}')
        [[ $cur == "$n" ]] && continue
        if ((n == 1)); then
          run ceph_cmd config set global mon_allow_pool_size_one true </dev/null || true
          run ceph_cmd osd pool set "$p" size 1 --yes-i-really-mean-it </dev/null || { failed+=("$p"); continue; }
        else
          run ceph_cmd osd pool set "$p" size "$n" </dev/null || { failed+=("$p"); continue; }
        fi
        run ceph_cmd osd pool set "$p" min_size $((n - n / 2)) </dev/null || true
        changed+=("$p $cur->$n")
      done
      ((${#failed[@]} == 0)) || die "Could not set $n copies on: ${failed[*]}" "see $LOG"
      if ((${#changed[@]})); then (IFS=,; echo "${changed[*]}" | sed 's/,/, /g'); else echo unchanged; fi ;;
    wait)
      local what=${1:-} n=${2:-0} t=${3:-300}
      case $what in
        quorum) wait_until "$t" "$n monitors in quorum" quorum_is "$n" ;;
        mgr)    wait_until "$t" "a manager to become active" mgr_available ;;
        osds)   wait_until "$t" "$n OSDs to come up" osds_up "$n" ;;
        health) wait_healthy "$t" || true; current_health; return ;;
        *)      usage_err "_node wait: unknown '$what'" ;;
      esac
      echo ok ;;
    ceph-ec-pools)
      ec_pools ;;
    rgwadmin)
      rgwadmin_cmd "$@" ;;
    bucket-table)
      bucket_table "$@" ;;
    quotas)
      quota_ops "$@" ;;
    racks)
      apply_racks "$@" ;;
    pull)
      # pull <image>: before an upgrade.
      IMAGE=${1:?} ensure_image >/dev/null
      echo "pulled $1" ;;
    images)
      local c
      for c in $(our_containers); do printf '%s %s\n' "${c#"$PREFIX"-}" "$(container_image "${c#"$PREFIX"-}")"; done ;;
    upgrade)
      # upgrade <image> <daemon>...: put these daemons of this host on <image>.
      (($# > 1)) || usage_err "_node upgrade <image> <daemon>..."
      IMAGE=$1; shift
      local n
      for n in "$@"; do recreate_daemon "$n"; done ;;
    reclaim-sizes)
      reclaim_sizes ;;
    reclaim)
      # reclaim <osd id> <deep|quick>: punch the OSD file's free space.
      (($# == 2)) || usage_err "_node reclaim <osd id> <deep|quick>"
      reclaim_osd "$1" "$2" ;;
    ssd-classes)
      set_ssd_classes; echo ok ;;
    ceph)
      ceph_cmd "$@" ;;
    rados)
      rados_cmd "$@" ;;
    bench)
      node_bench "$@" ;;
    ctl)
      # ctl <stop|kill|start|restart> <signal> <daemon>...: this host's daemons.
      local act=${1:-} sig=${2:-KILL} n
      (($# >= 3)) || usage_err "_node ctl <action> <signal> <daemon>..."
      shift 2
      for n in "$@"; do
        [[ $(container_state "$n") != absent ]] || die "No daemon named $n on $NODE."
      done
      # A whole host fails at once (kill), or in a sensible order (stop).
      if [[ $act == kill ]]; then
        local pids=()
        for n in "$@"; do run rt kill -s "$sig" "$(cname "$n")" >/dev/null & pids+=($!); done
        for n in "${pids[@]}"; do wait "$n" || true; done
        for n in "$@"; do echo "$n"; done
        return
      fi
      for n in "$@"; do
        case $act in
          stop)    run rt stop -t 30 "$(cname "$n")" >/dev/null ;;
          start)   [[ $(container_state "$n") == running ]] || run rt start "$(cname "$n")" >/dev/null ;;
          restart) run rt restart -t 30 "$(cname "$n")" >/dev/null ;;
          *)       usage_err "_node ctl: unknown action '$act'." ;;
        esac
        echo "$n"
      done ;;
    logs)
      local n=${1:-}
      [[ -n $n ]] || usage_err "_node logs <daemon> [options]"
      shift
      [[ $(container_state "$n") != absent ]] || die "No daemon named $n on $NODE."
      exec "$RT" logs "$@" "$(cname "$n")" ;;
    collect)
      # This host's part of a bug report, as tar on stdout. Secrets are
      # removed here and again by the controller.
      local tmp d c
      tmp=$(mktemp -d "${TMPDIR:-/tmp}/localceph-collect.XXXXXX")
      d=$tmp/$NODE
      mkdir -p "$d"/{logs,host,config}
      for c in $(our_containers); do
        rt logs "$c" >"$d/logs/${c#"$PREFIX"-}.log" 2>&1 || true
        rt inspect "$c" >"$d/logs/${c#"$PREFIX"-}.inspect.json" 2>&1 || true
      done
      {
        echo "localceph $LOCALCEPH_VERSION, host $NODE ($C_host_ip)"; date -Is; echo
        uname -a; echo; cat /etc/os-release 2>/dev/null; echo
        nproc; free -h; echo; df -h "$DATA_DIR"; echo; lsblk 2>/dev/null; echo
        ip -o addr 2>/dev/null; echo
        timedatectl 2>/dev/null || true
      } >"$d/host/summary.txt" 2>&1
      rt version >"$d/host/runtime-version.txt" 2>&1 || true
      rt info >"$d/host/runtime-info.txt" 2>&1 || true
      cp "$DATA_DIR/etc/ceph.conf" "$d/config/" 2>/dev/null || true
      cp "$CONFIG_FILE" "$d/config/node.conf" 2>/dev/null || true
      grep -Ev '^s3_(access|secret)_key=' "$STATE_FILE" >"$d/config/state" 2>/dev/null || true
      cp "$LOG" "$d/config/localceph.log" 2>/dev/null || true
      redact_dir "$d" >/dev/null 2>&1
      tar -C "$tmp" -cf - "$NODE"
      rm -rf "$tmp" ;;
    down)
      local t c
      for t in lb rgw osd mgr mon; do
        for c in $(our_containers "$t"); do run rt stop -t 30 "$c" || true; done
      done
      echo stopped ;;
    purge)
      local c d
      for c in $(our_containers); do run rt rm -f -t 5 "$c" || true; done
      for d in $(cat "$DATA_DIR"/osd/ceph-*/localceph-device "$DATA_DIR"/osd/ceph-*/localceph-db-device 2>/dev/null || true); do
        if ((EUID == 0)) && [[ -b $d ]]; then
          run wipefs -a "$d" || true
          run dd if=/dev/zero of="$d" bs=1M count=100 oflag=direct || true
        fi
      done
      LOG=/dev/null
      exec 9>&- 2>/dev/null || true
      if ! rm -rf "$DATA_DIR" 2>/dev/null; then
        rt run --rm -v "$DATA_DIR:/d:z" --entrypoint bash "$IMAGE" -c 'rm -rf /d/* /d/.[!.]*' >/dev/null 2>&1 || true
        rm -rf "$DATA_DIR"
      fi
      echo purged ;;
    *) usage_err "_node: unknown action '$action'." ;;
  esac
}

