# SPDX-License-Identifier: Apache-2.0
# localceph.sh: Multi-host: benchmarks across hosts.
# Sourced by localceph.sh, not run on its own.

# ------------------------------------------------------ multi-host: bench ---
#
# The controller drives each step on the client hosts:
#   _node bench <step> <tool> <run-id> [--key=value ...]
# step: info, pool-create, pool-delete (on a MON host), prep, run, clean,
# fetch. Results stay in $DATA_DIR/bench/<run-id> until 'fetch' sends them
# (as tar on stdout) and removes them.

WARP_CLIENT_PORT=7761

# Sleep until BO[start-at] (epoch seconds), so every client starts together.
bench_wait_start() {
  local at=${BO[start-at]:-}
  [[ -n $at ]] || return 0
  local d
  d=$(awk -v a="$at" -v n="$(date +%s.%N)" 'BEGIN { d = a - n; if (d > 0 && d < 600) printf "%.3f", d; else print 0 }')
  sleep "$d"
}

node_bench() {
  local step=${1:-} tool=${2:-} run=${3:-} a
  (($# >= 3)) || usage_err "_node bench <step> <tool> <run-id> [--key=value ...]"
  shift 3
  [[ $run =~ ^[A-Za-z0-9_.-]+$ ]] || usage_err "bad run id '$run'"
  bench_defaults
  for a in "$@"; do
    [[ $a == --*=* ]] || usage_err "_node bench: bad argument '$a'"
    a=${a#--}
    BO[${a%%=*}]=${a#*=}
  done
  BENCH_CNAME=$PREFIX-bench
  BENCH_DIR=$DATA_DIR/bench/$run
  RESULTS_DIR=$BENCH_DIR
  BENCH_BATCH=$run BENCH_TIME=$(date -Is) BENCH_LABEL=$NODE BENCH_TOOL=$tool
  BENCH_RELEASE=$(release_name "$IMAGE") BENCH_OSDS=- BENCH_BACKING=- BENCH_SIZE=-
  RBD_IMG=bench-img-$NODE FIO_IMG=fio-img-$NODE
  BENCH_FORCE=${BO[force]:-0}
  local wc=$PREFIX-warp-client
  case $step in
    info)
      printf 'backing\t%s\n' "$(osd_backing)"
      printf 'osds\t%s\n' "$(existing_osds | count_lines)"
      printf 'governor\t%s\n' "$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null || echo unknown)"
      printf 'cpus\t%s\n' "$(nproc 2>/dev/null || echo ?)"
      return ;;
    pool-create)
      bench_pool_create "$tool" >>"$LOG" 2>&1
      ceph_cmd osd pool get "$BENCH_POOL" size -f json 2>/dev/null | sed -n 's/.*"size": *\([0-9]*\).*/\1/p'
      return ;;
    pool-delete)
      bench_pool_delete >>"$LOG" 2>&1 || true
      bench_s3_cleanup
      echo deleted
      return ;;
    clean)
      rt rm -f -t 2 "$wc" "$BENCH_CNAME" >/dev/null 2>&1 || true
      rm -rf "$BENCH_DIR"
      echo cleaned
      return ;;
    fetch)
      [[ -d $BENCH_DIR ]] || die "No results for run $run on $NODE."
      bench_host_info >"$BENCH_DIR/host.txt"
      tar -C "$BENCH_DIR" -cf - .
      rm -rf "$BENCH_DIR"
      return ;;
  esac
  mkdir -p "$BENCH_DIR"
  [[ -f $BENCH_DIR/summary.tsv ]] || echo "$SUMMARY_HEADER" >"$BENCH_DIR/summary.tsv"
  case $step/$tool in
    prep/rados) ;;
    prep/rbd)   BENCH_PHASE=prep bench_rbd ;;
    prep/fio)   BENCH_PHASE=prep bench_fio ;;
    prep/s3)
      # A warp client on this host; the coordinator sends it the work.
      local img
      img=$(warp_image)
      rt rm -f "$wc" >/dev/null 2>&1 || true
      run rt run -d --name "$wc" --label localceph=1 --label localceph.type=bench --label "localceph.node=$NODE" \
        --net=host "$img" client "$C_host_ip:$WARP_CLIENT_PORT" </dev/null
      wait_until 30 "the warp client on $C_host_ip:$WARP_CLIENT_PORT" port_in_use "$WARP_CLIENT_PORT" "$C_host_ip" ;;
    run/rados)  bench_wait_start; bench_rados ;;
    run/rbd)    BENCH_PHASE=run bench_rbd ;;
    run/fio)    BENCH_PHASE=run bench_fio ;;
    run/s3)
      # The S3 keys come on stdin, never on a command line.
      read -r S3_AK S3_SK || die "No S3 keys on stdin."
      bench_s3 ;;
    *) usage_err "_node bench: unknown step '$step' for '$tool'." ;;
  esac
}

# ---- controller side

# clients_run <step> <out-prefix> [--key=value ...]: a bench step on every
# client host in parallel. Output per host: $TMPD/<out-prefix>.<i>
clients_run() {
  local step=$1 out=$2; shift 2
  local i pids=() failed=()
  for i in "${BENCH_CLIENTS[@]}"; do
    node_run "$i" bench "$step" "$BENCH_TOOL" "$BENCH_RUN" "$@" >"$TMPD/$out.$i" 2>&1 </dev/null &
    pids+=($!)
  done
  local k
  for k in "${!pids[@]}"; do
    wait "${pids[$k]}" || failed+=("${BENCH_CLIENTS[$k]}")
  done
  for i in "${failed[@]}"; do
    {
      printf '%s── %s (%s) ──%s\n' "$C_RED" "${HOST_NAMES[$i]}" "${HOST_ADDRS[$i]}" "$C_RST"
      tail -n 15 "$TMPD/$out.$i" | sed 's/^/  /'
    } >&2
  done
  ((${#failed[@]} == 0)) || die "bench $step failed on $(for i in "${failed[@]}"; do printf '%s ' "${HOST_NAMES[$i]}"; done)" "see the output above"
}

# Combine the clients' rows: per test, sum MiB/s and IOPS, IOPS-weighted
# average latency, and the worst client's p99.
bench_aggregate() {
  local f
  for f in "$BENCH_DIR"/clients/*/summary.tsv; do
    [[ -f $f ]] || continue
    awk -F'\t' -v h="$(basename "$(dirname "$f")")" 'NR > 1 { print h "\t" $6 "\t" $7 "\t" $8 "\t" $9 "\t" $10 "\t" $11 }' "$f"
  done >"$BENCH_DIR/clients.tsv"
  awk -F'\t' '
    { t = $2; if (!(t in n)) order[++k] = t; n[t]++; par[t] = $3
      if ($4 != "-") mib[t] += $4; if ($5 != "-") iops[t] += $5
      if ($6 != "-" && $5 != "-") { lw[t] += $6 * $5; w[t] += $5 }
      if ($7 != "-" && $7 + 0 > p99[t]) p99[t] = $7 + 0 }
    END { for (j = 1; j <= k; j++) { t = order[j]
      printf "%s\t%s\t%.2f\t%.2f\t%s\t%s\t%d\n", t, par[t], mib[t], iops[t],
        (w[t] > 0 ? sprintf("%.3f", lw[t] / w[t]) : "-"), (t in p99 && p99[t] > 0 ? sprintf("%.3f", p99[t]) : "-"), n[t] } }
  ' "$BENCH_DIR/clients.tsv"
}

cmd_bench_multi() {
  local tool=${1:-}
  (($# > 0)) && shift
  case $tool in
    rados|rbd|fio|s3) ;;
    results)
      RESULTS_DIR=$(realpath -m "$C_results_dir")
      print_results "$RESULTS_DIR/summary.tsv"
      return ;;
    ''|-h|--help) bench_usage; return ;;
    *) usage_err "Unknown benchmark '$tool'." "use rados, rbd, fio or s3 (see: $0 bench --help)" ;;
  esac
  bench_defaults
  local keep=0 force=0 clients='' k keys pass=() fwd=()
  BENCH_LABEL=${BENCH_LABEL:-}
  local -n keys_ref="BENCH_KEYS_$tool"
  keys=" $keys_ref "
  while (($# > 0)); do
    case $1 in
      --keep)        keep=1; pass+=("$1") ;;
      --force)       force=1; pass+=("$1") ;;
      -y|--yes)      ;;
      --fresh|--versions|--versions=*)
                     usage_err "$1 is not available on several hosts yet." "$0 purge --yes && $0 up, then bench" ;;
      --label)       (($# > 1)) || usage_err "--label needs text."; BENCH_LABEL=$2; shift ;;
      --label=*)     BENCH_LABEL=${1#*=} ;;
      --clients)     (($# > 1)) || usage_err "--clients needs host names, e.g. node1,node2."; clients=$2; pass+=("$1" "$2"); shift ;;
      --clients=*)   clients=${1#*=}; pass+=("$1") ;;
      --*=*)         k=${1%%=*}; k=${k#--}
                     [[ $keys == *" $k "* ]] || usage_err "bench $tool has no option --$k." "see: $0 bench --help"
                     BO[$k]=${1#*=}; pass+=("$1") ;;
      --*)           k=${1#--}
                     [[ $keys == *" $k "* ]] || usage_err "bench $tool has no option --$k." "see: $0 bench --help"
                     (($# > 1)) || usage_err "--$k needs a value."
                     BO[$k]=$2; pass+=("$1" "$2"); shift ;;
      *)             usage_err "Unexpected argument: $1" "see: $0 bench --help" ;;
    esac
    shift
  done
  for k in time threads pg-num iodepth numjobs concurrent objects; do
    is_num "${BO[$k]}" && ((BO[$k] > 0)) || usage_err "--$k must be a positive number (got '${BO[$k]}')."
  done
  [[ -z ${BO[job]} ]] || usage_err "--job is not available on several hosts yet."
  for k in $keys_ref; do fwd+=("--$k=${BO[$k]}"); done

  multi_setup
  require_cluster
  # Clients: every host, or the ones named.
  BENCH_CLIENTS=()
  local i n
  if [[ -z $clients ]]; then
    BENCH_CLIENTS=("${!HOST_NAMES[@]}")
  else
    for n in ${clients//,/ }; do
      local found=''
      for i in "${!HOST_NAMES[@]}"; do [[ ${HOST_NAMES[$i]} == "$n" ]] && found=$i; done
      [[ -n $found ]] || usage_err "--clients: '$n' is not in hosts." "hosts: ${HOST_NAMES[*]}"
      BENCH_CLIENTS+=("$found")
    done
  fi
  local nc=${#BENCH_CLIENTS[@]}
  local cnames=()
  for i in "${BENCH_CLIENTS[@]}"; do cnames+=("${HOST_NAMES[$i]}"); done

  local h
  h=$(mon_run ceph health 2>/dev/null | awk '{print $1; exit}') || h=''
  [[ -n $h ]] || DIE_CODE=$EX_DOWN die "The cluster is not running." "$0 up"
  if [[ $h != HEALTH_OK ]] && ((!force)); then
    mon_run ceph health detail 2>/dev/null | head -n 10 | sed 's/^/  /' >&2 || true
    DIE_CODE=$(health_exit_code "$h") die "The cluster is $h, which would skew the results." "fix it, or run with --force"
  fi

  # What the hosts are made of.
  local files=0 disks=0 govs=() b osdhosts=0
  for i in "${!HOST_NAMES[@]}"; do
    node_run "$i" bench info "$tool" x >"$TMPD/info.$i" 2>&1 </dev/null || die "Could not reach ${HOST_NAMES[$i]}." "$(tail -n 1 "$TMPD/info.$i")"
    b=$(awk -F'\t' '$1 == "backing" {print $2}' "$TMPD/info.$i")
    n=$(awk -F'\t' '$1 == "osds" {print $2}' "$TMPD/info.$i")
    if ((n > 0)); then
      osdhosts=$((osdhosts + 1))
      case $b in file) files=1 ;; disk) disks=1 ;; mixed) files=1; disks=1 ;; esac
    fi
    local g
    g=$(awk -F'\t' '$1 == "governor" {print $2}' "$TMPD/info.$i")
    [[ $g == performance || $g == unknown || -z $g ]] || govs+=("${HOST_NAMES[$i]}=$g")
  done
  if ((files && disks)); then BENCH_BACKING=mixed; elif ((disks)); then BENCH_BACKING=disk; else BENCH_BACKING=file; fi
  if strict && [[ $BENCH_BACKING != disk ]] && ((!IGNORE_CHECKS)); then
    usage_err "Profile $PROFILE: this cluster has OSDs on image files, which measure the host filesystem." "purge, then up with osd_devices set (or --profile dev)"
  fi

  RESULTS_DIR=$(realpath -m "$C_results_dir")
  mkdir -p "$RESULTS_DIR"
  [[ -s $RESULTS_DIR/summary.tsv ]] || echo "$SUMMARY_HEADER" >"$RESULTS_DIR/summary.tsv"
  BENCH_BATCH=${LOCALCEPH_BATCH:-$(date +%Y%m%d-%H%M%S)}
  BENCH_TOOL=$tool
  BENCH_TIME=$(date -Is)
  BENCH_RELEASE=$(release_name "$IMAGE")
  BENCH_OSDS=$TOT_OSD
  BENCH_RUN=$(date +%Y%m%d-%H%M%S)-$tool
  BENCH_DIR=$RESULTS_DIR/$BENCH_RUN-$BENCH_RELEASE-${nc}clients
  mkdir -p "$BENCH_DIR/clients" "$BENCH_DIR/cluster"
  printf '%q ' "$0" bench "$tool" "${pass[@]}" >"$BENCH_DIR/command.txt"; echo >>"$BENCH_DIR/command.txt"
  echo "$SUMMARY_HEADER" >"$BENCH_DIR/summary.tsv"
  multi_header >"$BENCH_DIR/hosts.txt"
  local c
  for c in "${BENCH_SNAPSHOT_CMDS[@]}"; do
    # shellcheck disable=SC2086
    mon_run ceph $c >"$BENCH_DIR/cluster/${c// /_}.txt" 2>&1 </dev/null || true
  done
  cp "$DATA_DIR/etc/ceph.conf" "$BENCH_DIR/cluster/" 2>/dev/null || true

  # Clean up on every client and the pool, even if interrupted.
  local cleanup='for i in "${BENCH_CLIENTS[@]}"; do node_run "$i" bench clean "$BENCH_TOOL" "$BENCH_RUN" >/dev/null 2>&1 </dev/null || true; done'
  ((keep)) || cleanup+='; mon_run bench pool-delete "$BENCH_TOOL" "$BENCH_RUN" >/dev/null 2>&1 </dev/null || true'
  trap "$cleanup; rm -rf \"\$TMPD\"" EXIT
  # Ctrl-C / kill: exit through the EXIT trap, so the cleanup always runs.
  trap 'echo; warn "Interrupted: cleaning up the clients."; exit 130' INT
  trap 'exit 143' TERM

  printf '%sbench %s%s on %s: clients %s\n' "$C_BLD" "$tool" "$C_RST" "${#HOST_NAMES[@]} hosts" "${cnames[*]}"
  if [[ $tool == s3 ]]; then
    mon_run bench pool-delete s3 "$BENCH_RUN" >/dev/null 2>&1 </dev/null || true   # old bucket
    # The bucket data pool may not exist before the first upload.
    BENCH_SIZE=$({ mon_run ceph osd pool get default.rgw.buckets.data size -f json 2>/dev/null </dev/null || true; } | sed -n 's/.*"size": *\([0-9]*\).*/\1/p')
    [[ -n $BENCH_SIZE ]] || BENCH_SIZE=$(mon_run ceph config get mon osd_pool_default_size 2>/dev/null </dev/null || true)
  else
    printf 'Preparing pool %s (pg_num %s) ... ' "$BENCH_POOL" "${BO[pg-num]}"
    BENCH_SIZE=$(mon_run bench pool-create "$tool" "$BENCH_RUN" "--pg-num=${BO[pg-num]}" "--force=$force" 2>>"$LOG" </dev/null | tail -n 1) ||
      die "Could not create the benchmark pool." "see $LOG"
    printf '%sok%s  (size %s, %s OSDs on %s)\n' "$C_GRN" "$C_RST" "$BENCH_SIZE" "$BENCH_OSDS" "$BENCH_BACKING"
  fi

  # Caveats.
  {
    [[ $h == HEALTH_OK ]] || echo "The cluster was $h when the run started (--force): numbers reflect a degraded cluster."
    case $BENCH_BACKING in
      file)  echo "OSDs use image files: this measures the hosts' filesystems, not disks. Use osd_devices for real numbers." ;;
      mixed) echo "Some OSDs use image files and some use disks: results mix two kinds of storage." ;;
    esac
    [[ ${HOST_ADDRS[0]} == 127.* ]] && echo "Hosts are simulated on one machine (127.x addresses): no real network, and the 'hosts' share CPU, memory and disks."
    local shared=0
    for i in "${BENCH_CLIENTS[@]}"; do ((HN_OSD[${HOST_NAMES[$i]}] > 0)) && shared=1; done
    ((shared)) && echo "Clients run on OSD hosts, sharing their CPU and network. Dedicated client machines give cleaner numbers."
    ((${#govs[@]} == 0)) || echo "CPU frequency governor is not 'performance' on: ${govs[*]}."
    ((osdhosts >= ${BENCH_SIZE:-1})) || echo "Pool size $BENCH_SIZE is larger than the $osdhosts hosts with OSDs: PGs are degraded."
    if [[ -n ${DEBUG:-} ]] || mon_run ceph config dump 2>/dev/null </dev/null | grep -Eq '^[a-z]+ +debug_[a-z_]+ +([5-9]|1[0-9]|20)/'; then
      echo "Debug logging is on: it slows Ceph down."
    fi
  } >"$BENCH_DIR/warnings.txt"
  local w
  while read -r w; do warn "$w"; done <"$BENCH_DIR/warnings.txt"
  echo

  local start
  case $tool in
    rados)
      local tests=() t
      case ${BO[type]} in
        all) tests=(write seq rand) ;; write) tests=(write) ;; seq) tests=(write seq) ;; rand) tests=(write rand) ;;
        *) usage_err "--type must be write, seq, rand or all." ;;
      esac
      for t in "${tests[@]}"; do
        printf '%s── rados bench %s on %s clients (%ss) ──%s\n' "$C_BLD" "$t" "$nc" "${BO[time]}" "$C_RST"
        start=$(($(date +%s) + 3))
        clients_run run "run-$t" "${fwd[@]}" "--only=$t" "--start-at=$start"
      done ;;
    rbd|fio)
      printf '%s── preparing an image on each client ──%s\n' "$C_BLD" "$C_RST"
      clients_run prep prep "${fwd[@]}"
      if [[ $tool == rbd ]]; then
        printf '%s── rbd bench %s %s on %s clients ──%s\n' "$C_BLD" "${BO[io-pattern]}" "${BO[io-type]}" "$nc" "$C_RST"
      else
        printf '%s── fio %s bs=%s iodepth=%s on %s clients (%ss) ──%s\n' "$C_BLD" "${BO[rw]}" "${BO[bs]}" "${BO[iodepth]}" "$nc" "${BO[time]}" "$C_RST"
      fi
      start=$(($(date +%s) + 3))
      clients_run run run "${fwd[@]}" "--start-at=$start" ;;
    s3)
      local ak sk eps wcs=() coord=${BENCH_CLIENTS[0]}
      ak=$(state_get s3_access_key); sk=$(state_get s3_secret_key)
      eps=$(rgw_endpoints | sed -E 's#^https?://##' | paste -sd, -)
      [[ -n $eps && -n $ak ]] || usage_err "bench s3 needs RGWs." "per_host = ... rgw=1, then $0 up"
      for i in "${BENCH_CLIENTS[@]}"; do wcs+=("${HOST_ADDRS[$i]}:$WARP_CLIENT_PORT"); done
      printf '%s── starting warp clients on %s ──%s\n' "$C_BLD" "${cnames[*]}" "$C_RST"
      clients_run prep prep "${fwd[@]}"
      printf '%s── warp %s obj.size=%s concurrent=%s per client, %s clients, %s RGWs ──%s\n' "$C_BLD" "${BO[op]}" \
        "${BO[obj-size]}" "${BO[concurrent]}" "$nc" "$(tr -cd , <<<"$eps" | wc -c | awk '{print $1+1}')" "$C_RST"
      if ! printf '%s %s\n' "$ak" "$sk" | node_run "$coord" bench run s3 "$BENCH_RUN" "${fwd[@]}" \
          "--rgw-hosts=$eps" "--warp-clients=$(IFS=,; echo "${wcs[*]}")" >"$TMPD/run.$coord" 2>&1; then
        tail -n 20 "$TMPD/run.$coord" | sed 's/^/  /' >&2
        die "warp failed on ${HOST_NAMES[$coord]}." "see the output above"
      fi
      # warp's report: totals, then per RGW and per client ("Client N" is
      # the N-th host in --warp-client order).
      awk -v names="${cnames[*]}" 'BEGIN { split(names, nm, " ") }
        /^Report: / { on = 1 } /^Throughput, split/ { on = 0 }
        on && NF { if (match($0, /^Client [0-9]+ /)) { k = substr($0, 8, RLENGTH - 8); $0 = nm[k] substr($0, RLENGTH) } print "  " $0 }' \
        "$TMPD/run.$coord" || true ;;
  esac

  # Collect every client's files, then combine.
  local fetch=("${BENCH_CLIENTS[@]}")
  [[ $tool == s3 ]] && fetch=("${BENCH_CLIENTS[0]}")
  for i in "${fetch[@]}"; do
    mkdir -p "$BENCH_DIR/clients/${HOST_NAMES[$i]}"
    node_run "$i" bench fetch "$tool" "$BENCH_RUN" </dev/null 2>>"$LOG" | tar -C "$BENCH_DIR/clients/${HOST_NAMES[$i]}" -xf - ||
      warn "Could not fetch the results from ${HOST_NAMES[$i]}."
  done
  for i in "${BENCH_CLIENTS[@]}"; do
    [[ -f $TMPD/run.$i ]] && cp "$TMPD/run.$i" "$BENCH_DIR/clients/${HOST_NAMES[$i]}/output.txt" 2>/dev/null || true
  done

  local test par mib iops lat p99 cnt
  while IFS=$'\t' read -r test par mib iops lat p99 cnt; do
    if [[ $tool == s3 ]]; then
      add_result "$test" "$par clients=$nc" "$mib" "$iops" "$lat" "$p99"
    else
      add_result "$test" "$par clients=$cnt" "$mib" "$iops" "$lat" "$p99"
    fi
  done < <(bench_aggregate)

  echo
  printf '%sResults%s, all clients together (%s)\n' "$C_BLD" "$C_RST" "$BENCH_DIR"
  print_results "$BENCH_DIR/summary.tsv"
  if [[ $tool != s3 ]] && [[ -s $BENCH_DIR/clients.tsv ]]; then
    echo
    printf '%sPer client%s\n' "$C_BLD" "$C_RST"
    { printf 'Client\tTest\tMiB/s\tIOPS\tAvg ms\tp99 ms\n'; awk -F'\t' '{print $1 "\t" $2 "\t" $4 "\t" $5 "\t" $6 "\t" $7}' "$BENCH_DIR/clients.tsv"; } |
      column -t -s $'\t' | sed 's/^/  /'
  fi
  if [[ -s $BENCH_DIR/warnings.txt ]]; then
    printf '%sCaveats:%s\n' "$C_YLW" "$C_RST"
    sed 's/^/  - /' "$BENCH_DIR/warnings.txt"
  fi
  if [[ $tool != s3 ]]; then
    echo
    echo "  Totals add up the clients. Avg latency is weighted by IOPS; p99 is the worst client's."
  fi
}

