# SPDX-License-Identifier: Apache-2.0
# localceph.sh: Multi-host: failure testing, logs and collect across hosts.
# Sourced by localceph.sh, not run on its own.

# ------------------------------------------- multi-host: QA and bug reports ---

# Every daemon of the cluster: "<host index> <name> <state>" per line.
multi_daemons() {
  local i n st
  for i in "${!HOST_NAMES[@]}"; do
    if ! node_run "$i" ps >"$TMPD/ps.$i" 2>&1 </dev/null; then
      warn "${HOST_NAMES[$i]} did not answer: $(tail -n 1 "$TMPD/ps.$i")"
      continue
    fi
    while IFS=$'\t' read -r n st; do
      [[ -n $n ]] && echo "$i $n $st"
    done <"$TMPD/ps.$i"
  done
}

# Expand arguments: osd.3, mon.node2, rgw.node1.0, a type, all, or host:<name>.
# Output "<host index> <name>" per line.
multi_resolve() {
  local all a out=''
  (($# > 0)) || usage_err "Which daemon?" "e.g. osd.3, mon.node2, rgw.node1.0, a type like 'osd', host:node2, rack:r1, or 'all' (see: $0 status)"
  all=$(multi_daemons)
  for a in "$@"; do
    local m=''
    case $a in
      all)             m=$(awk '{print $1, $2}' <<<"$all") ;;
      mon|mgr|osd|rgw) m=$(awk -v t="$a" 'index($2, t ".") == 1 {print $1, $2}' <<<"$all") ;;
      host:*)
        local h=${a#host:} idx='' i
        for i in "${!HOST_NAMES[@]}"; do [[ ${HOST_NAMES[$i]} == "$h" ]] && idx=$i; done
        [[ -n $idx ]] || usage_err "No host named '$h'." "hosts: ${HOST_NAMES[*]}"
        m=$(awk -v i="$idx" '$1 == i {print $1, $2}' <<<"$all") ;;
      rack:*)
        local r=${a#rack:} rh idxs=' ' i
        ((${#RACK_NAMES[@]})) || usage_err "This cluster has no racks." "set racks in the config"
        [[ " ${RACK_NAMES[*]} " == *" $r "* ]] || usage_err "No rack named '$r'." "racks: ${RACK_NAMES[*]}"
        for rh in $(rack_hosts "$r"); do
          for i in "${!HOST_NAMES[@]}"; do [[ ${HOST_NAMES[$i]} == "$rh" ]] && idxs+="$i "; done
        done
        m=$(awk -v l="$idxs" 'index(l, " " $1 " ") {print $1, $2}' <<<"$all") ;;
      *)               m=$(awk -v n="$a" '$2 == n {print $1, $2}' <<<"$all")
                       [[ -n $m ]] || usage_err "No daemon named $a." "see: $0 status" ;;
    esac
    [[ -n $m ]] || usage_err "No $a daemons exist."
    out+=$m$'\n'
  done
  printf '%s' "$out" | grep . | awk '!seen[$0]++'
}

multi_ceph() { mon_run ceph "$@" </dev/null; }

# Is this daemon (back) in the cluster? Asked from the controller.
multi_ready() { # <host index> <name>
  local i=$1 n=$2
  case ${n%%.*} in
    mon) multi_ceph quorum_status -f json 2>/dev/null | grep -o '"quorum_names":\[[^]]*\]' | grep -q "\"${n#mon.}\"" ;;
    mgr) multi_ceph mgr dump -f json 2>/dev/null | grep -Eq "\"(active_name|name)\": *\"${n#mgr.}\"" ;;
    osd) multi_ceph osd dump 2>/dev/null | grep -q "^$n up " ;;
    rgw) rgw_ready $((C_rgw_port + ${n##*.})) "${HOST_ADDRS[$i]}" ;;
  esac
}
multi_gone() { # <host index> <name>
  local i=$1 n=$2
  case ${n%%.*} in
    mon) ! multi_ceph quorum_status -f json 2>/dev/null | grep -o '"quorum_names":\[[^]]*\]' | grep -q "\"${n#mon.}\"" ;;
    mgr) ! multi_ceph mgr dump -f json 2>/dev/null | grep -Eq "\"(active_name|name)\": *\"${n#mgr.}\"" ;;
    osd) multi_ceph osd dump 2>/dev/null | grep -q "^$n down " ;;
    rgw) ! rgw_ready $((C_rgw_port + ${n##*.})) "${HOST_ADDRS[$i]}" ;;
  esac
}

cmd_ctl_multi() { # <stop|start|restart|kill> daemon...
  local action=$1; shift
  multi_setup
  require_cluster
  local list
  list=$(multi_resolve "$@") || exit $?
  # One call per host, all hosts in parallel (so host:x or 'all' fail together).
  local i pids=() idx=() names
  for i in "${!HOST_NAMES[@]}"; do
    names=$(awk -v i="$i" '$1 == i {print $2}' <<<"$list")
    [[ -n $names ]] || continue
    # shellcheck disable=SC2086
    node_run "$i" ctl "$action" "$OPT_SIGNAL" $names >"$TMPD/ctl.$i" 2>&1 </dev/null &
    pids+=($!) idx+=("$i")
  done
  local k bad=0 n
  for k in "${!pids[@]}"; do
    i=${idx[$k]}
    if wait "${pids[$k]}"; then
      while read -r n; do
        [[ -n $n ]] && printf '%-8s %-16s on %-10s %sok%s\n' "${action^}" "$n" "${HOST_NAMES[$i]}" "$C_GRN" "$C_RST"
      done <"$TMPD/ctl.$i"
    else
      bad=1
      printf '%-8s on %-10s %sfailed%s: %s\n' "${action^}" "${HOST_NAMES[$i]}" "$C_RED" "$C_RST" "$(tail -n 1 "$TMPD/ctl.$i")"
    fi
  done
  ((bad == 0)) || exit "$EX_ERR"
  ((OPT_WAIT)) || return 0
  local host
  case $action in
    start|restart)
      while read -r host n; do
        printf 'Waiting for %-16s to rejoin ... ' "$n"
        wait_until "$OPT_TIMEOUT" "$n to rejoin the cluster" multi_ready "$host" "$n"
        printf '%sok%s\n' "$C_GRN" "$C_RST"
      done <<<"$list" ;;
    stop|kill)
      while read -r host n; do
        printf 'Waiting for cluster to see %-16s down ... ' "$n"
        wait_until "$OPT_TIMEOUT" "the cluster to mark $n down" multi_gone "$host" "$n"
        printf '%sok%s\n' "$C_GRN" "$C_RST"
      done <<<"$list" ;;
  esac
}

cmd_logs_multi() {
  [[ -n ${1:-} ]] || die "Which daemon?" "e.g. $0 logs osd.3   (see: $0 status)"
  multi_setup
  require_cluster
  local name=$1; shift
  local m
  m=$(multi_resolve "$name") || exit $?
  [[ $name != @(all|mon|mgr|osd|rgw|host:*|rack:*) && $(wc -l <<<"$m") == 1 ]] || usage_err "logs shows one daemon, e.g. $0 logs osd.3"
  node_run "${m%% *}" logs "${m#* }" "$@"
}

# Keys from the whole cluster, for redaction on the controller.
multi_known_secrets() {
  {
    multi_ceph auth ls 2>/dev/null | sed -n 's/^[[:space:]]*key:[[:space:]]*//p' || true
    find "$DATA_DIR" -name '*keyring' -type f -exec sed -n 's/^[[:space:]]*key[[:space:]]*=[[:space:]]*//p' {} + 2>/dev/null || true
    state_get s3_access_key
    state_get s3_secret_key
  } | sed 's/[[:space:]]*$//' | grep -E '^[A-Za-z0-9+/=]{16,}$' | sort -u || true
}

cmd_collect_multi() {
  multi_setup
  require_cluster
  local out=${OPT_OUTPUT:-./localceph-collect-$(date +%Y%m%d-%H%M%S).tar.gz}
  local d=$TMPD/localceph-collect c i
  mkdir -p "$d"/{cluster/ceph,cluster/config,hosts}
  printf 'Collecting from %s hosts ... ' "${#HOST_NAMES[@]}"
  local cmds=("status" "health detail" "report" "versions" "mon dump" "mgr dump"
              "osd tree" "osd df" "osd dump" "osd pool ls detail" "df detail"
              "pg stat" "pg dump_stuck" "config dump" "crash ls" "auth ls" "fs ls")
  if multi_ceph -s >/dev/null 2>&1; then
    for c in "${cmds[@]}"; do
      # shellcheck disable=SC2086
      multi_ceph $c >"$d/cluster/ceph/${c// /_}.txt" 2>&1 || true
    done
  else
    echo "no monitor answered" >"$d/cluster/ceph/NOT_RUNNING"
  fi
  # Each host in parallel; a host that does not answer is noted, not fatal.
  local pids=() missing=()
  for i in "${!HOST_NAMES[@]}"; do
    node_run "$i" collect >"$TMPD/collect.$i.tar" 2>"$TMPD/collect.$i.err" </dev/null &
    pids+=($!)
  done
  for i in "${!pids[@]}"; do
    if wait "${pids[$i]}" && tar -C "$d/hosts" -xf "$TMPD/collect.$i.tar" 2>/dev/null; then :; else
      missing+=("${HOST_NAMES[$i]}")
      { echo "host did not answer:"; cat "$TMPD/collect.$i.err"; } >"$d/hosts/${HOST_NAMES[$i]}.MISSING" 2>/dev/null
    fi
  done
  multi_header >"$d/cluster/hosts.txt"
  cp "$DATA_DIR/etc/ceph.conf" "$d/cluster/config/" 2>/dev/null || true
  [[ -n ${CONFIG_FILE:-} ]] && cp "$CONFIG_FILE" "$d/cluster/config/" 2>/dev/null
  grep -Ev '^s3_(access|secret)_key=' "$STATE_FILE" >"$d/cluster/config/state" || true
  cp "$LOG" "$d/cluster/config/localceph.log" 2>/dev/null || true
  # Redact with every key the cluster knows, plus the patterns.
  local k
  while read -r k; do
    [[ -n $k ]] || continue
    { grep -rlF -e "$k" "$d" 2>/dev/null || true; } | xargs -r sed -i "s|$k|<redacted>|g"
  done < <(multi_known_secrets)
  KNOWN_SECRETS_DONE=1 redact_dir "$d"
  tar -czf "$out" -C "$TMPD" localceph-collect
  printf '%sok%s\n' "$C_GRN" "$C_RST"
  ((${#missing[@]} == 0)) || warn "No logs from: ${missing[*]} (noted in the bundle)."
  info "Wrote $out ($(du -h "$out" | cut -f1)). Keys and S3 credentials are removed."
}


