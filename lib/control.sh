# SPDX-License-Identifier: Apache-2.0
# localceph.sh: Failure testing on one host: stop, start, restart, kill.
# Sourced by localceph.sh, not run on its own.

# --------------------------------------------------- daemon control (QA) ---

# Expand arguments to daemon names: osd.1, mon.b, a type (osd) or 'all'.
resolve_daemons() {
  local a found
  (($# > 0)) || usage_err "Which daemon?" "e.g. osd.1, mon.b, rgw.0, a type like 'osd', or 'all' (see: $0 status)"
  for a in "$@"; do
    a=${a#"$PREFIX"-}
    case $a in
      all) found=$(our_containers) ;;
      mon|mgr|osd|rgw|lb) found=$(our_containers "$a") ;;
      *)
        [[ $(container_state "$a") != absent ]] || usage_err "No daemon named $a." "see: $0 status"
        found=$(cname "$a") ;;
    esac
    [[ -n $found ]] || usage_err "No $a daemons exist."
    echo "$found"
  done | sed "s/^$PREFIX-//" | awk '!seen[$0]++'
}

# daemon_ready <name>: is this daemon back in the cluster?
daemon_ready() {
  local n=$1
  case ${n%%.*} in
    mon) ceph_cmd quorum_status -f json 2>/dev/null | grep -o '"quorum_names":\[[^]]*\]' | grep -q "\"${n#mon.}\"" ;;
    mgr) ceph_cmd mgr dump -f json 2>/dev/null | grep -Eq "\"active_name\": *\"${n#mgr.}\"|\"name\": *\"${n#mgr.}\"" ;;
    osd) ceph_cmd osd dump 2>/dev/null | grep -q "^$n up " ;;
    rgw) rgw_ready $((C_rgw_port + ${n#rgw.})) ;;
    lb) lb_ready ;;
  esac
}

# daemon_gone <name>: has the cluster noticed this daemon is down?
daemon_gone() {
  local n=$1
  case ${n%%.*} in
    mon) ! ceph_cmd quorum_status -f json 2>/dev/null | grep -o '"quorum_names":\[[^]]*\]' | grep -q "\"${n#mon.}\"" ;;
    osd) ceph_cmd osd dump 2>/dev/null | grep -q "^$n down " ;;
    mgr) ! ceph_cmd mgr dump -f json 2>/dev/null | grep -Eq "\"(active_name|name)\": *\"${n#mgr.}\"" ;;
    rgw) ! rgw_ready $((C_rgw_port + ${n#rgw.})) ;;
    lb) ! lb_ready ;;
  esac
}

cmd_ctl() { # <stop|start|restart|kill> [options] daemon...
  local action=$1; shift
  require_cluster
  local list names=() n
  list=$(resolve_daemons "$@") || exit $?
  mapfile -t names <<<"$list"
  volumes
  for n in "${names[@]}"; do
    printf '%-8s %-12s ' "${action^}" "$n"
    case $action in
      stop)    run rt stop -t 30 "$(cname "$n")" ;;
      kill)    run rt kill -s "$OPT_SIGNAL" "$(cname "$n")" ;;
      start)   [[ $(container_state "$n") == running ]] || run rt start "$(cname "$n")" ;;
      restart) run rt restart -t 30 "$(cname "$n")" ;;
    esac
    printf '%sok%s\n' "$C_GRN" "$C_RST"
  done
  ((OPT_WAIT)) || return 0
  case $action in
    start|restart)
      for n in "${names[@]}"; do
        printf 'Waiting for %-12s to rejoin ... ' "$n"
        wait_until "$OPT_TIMEOUT" "$n to rejoin the cluster" daemon_ready "$n"
        printf '%sok%s\n' "$C_GRN" "$C_RST"
      done ;;
    stop|kill)
      # Only meaningful if a monitor is left to ask.
      [[ -n $(running_mon) ]] || return 0
      for n in "${names[@]}"; do
        printf 'Waiting for cluster to see %-8s down ... ' "$n"
        wait_until "$OPT_TIMEOUT" "the cluster to mark $n down" daemon_gone "$n"
        printf '%sok%s\n' "$C_GRN" "$C_RST"
      done ;;
  esac
}

