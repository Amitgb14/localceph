# SPDX-License-Identifier: Apache-2.0
# localceph.sh: Option parsing and the command dispatcher (main).
# Sourced by localceph.sh, not run on its own.

# ----------------------------------------------------------------- main ---

OPT_JSON=0 OPT_YES=0 OPT_WAIT_HEALTHY=0 OPT_TIMEOUT='' OPT_PROFILE='' OPT_OUTPUT=''
OPT_SIGNAL=KILL OPT_WAIT='' OPT_LAYOUT='' OPT_IGNORE_CHECKS=0
ARGS=()

# Options may appear anywhere after the command. 'ceph' and 'logs' pass
# their arguments through untouched.
parse_opts() {
  ARGS=()
  while (($# > 0)); do
    case $1 in
      --json)          OPT_JSON=1 ;;
      -y|--yes)        OPT_YES=1 ;;
      --wait-healthy)  OPT_WAIT_HEALTHY=1 ;;
      --wait)          OPT_WAIT=1 ;;
      --no-wait)       OPT_WAIT=0 ;;
      --timeout)       (($# > 1)) || usage_err "--timeout needs a number of seconds."; OPT_TIMEOUT=$2; shift ;;
      --timeout=*)     OPT_TIMEOUT=${1#*=} ;;
      --profile)       (($# > 1)) || usage_err "--profile needs a name: ${PROFILE_NAMES[*]}."; OPT_PROFILE=$2; shift ;;
      --profile=*)     OPT_PROFILE=${1#*=} ;;
      --layout)        (($# > 1)) || usage_err "--layout needs a name or file."; OPT_LAYOUT=$2; shift ;;
      --layout=*)      OPT_LAYOUT=${1#*=} ;;
      --ignore-checks) OPT_IGNORE_CHECKS=1 ;;
      -o|--output)     (($# > 1)) || usage_err "$1 needs a file name."; OPT_OUTPUT=$2; shift ;;
      --signal)        (($# > 1)) || usage_err "--signal needs a signal name."; OPT_SIGNAL=$2; shift ;;
      --signal=*)      OPT_SIGNAL=${1#*=} ;;
      --)              shift; ARGS+=("$@"); break ;;
      -*)              usage_err "Unknown option: $1" "see: $0 --help" ;;
      *)               ARGS+=("$1") ;;
    esac
    shift
  done
  if [[ -n $OPT_TIMEOUT ]]; then
    is_num "$OPT_TIMEOUT" || usage_err "--timeout must be a number of seconds (got '$OPT_TIMEOUT')."
  fi
}

no_args() { ((${#ARGS[@]} == 0)) || usage_err "Unexpected argument: ${ARGS[0]}" "see: $0 --help"; }

main() {
  local cmd=${1:-up}
  [[ $# -gt 0 ]] && shift
  local cmdline="$*"
  case $cmd in
    -h|--help|help) usage; return ;;
    version|--version) echo "localceph.sh $LOCALCEPH_VERSION"; return ;;
    init) set_defaults; FORCE=${FORCE:-0}; cmd_init; return ;;
    profiles) cmd_profiles; return ;;
  esac
  case $cmd in
    ceph|rados|logs|shell|_node|add-host|ui|config|probe|ssh-setup|upgrade|reclaim) ARGS=("$@") ;;
    bench)
      # Bench parses its own options; only --profile matters before loading config.
      ARGS=()
      while (($# > 0)); do
        case $1 in
          --profile) OPT_PROFILE=${2:-}; shift ;;
          --profile=*) OPT_PROFILE=${1#*=} ;;
          --layout) OPT_LAYOUT=${2:-}; shift ;;
          --layout=*) OPT_LAYOUT=${1#*=} ;;
          *) ARGS+=("$1") ;;
        esac
        shift
      done ;;
    *) parse_opts "$@" ;;
  esac
  case $cmd in
    up) OPT_TIMEOUT=${OPT_TIMEOUT:-300} ;;
    wait) OPT_TIMEOUT=${OPT_TIMEOUT:-300} ;;
    start|restart) OPT_TIMEOUT=${OPT_TIMEOUT:-120}; OPT_WAIT=${OPT_WAIT:-1} ;;
    stop|kill) OPT_TIMEOUT=${OPT_TIMEOUT:-120}; OPT_WAIT=${OPT_WAIT:-0} ;;
  esac

  load_config
  if [[ $cmd == check ]] || ((MULTI)) || [[ $cmd == _node && ${ARGS[0]:-} == check ]]; then
    detect_runtime soft
  else
    detect_runtime
  fi
  mkdir -p "$DATA_DIR"
  LOG=$DATA_DIR/localceph.log
  if [[ $cmd == up ]]; then
    log "--- localceph $LOCALCEPH_VERSION: $cmd $cmdline (profile=$PROFILE MON=$C_mon MGR=$C_mgr OSD=$C_osd RGW=$C_rgw${LAYOUT:+ layout=$LAYOUT})"
  else
    log "--- localceph $LOCALCEPH_VERSION: $cmd $cmdline"
  fi

  # Commands that change the cluster run one at a time per data directory.
  if [[ $cmd == @(up|down|stop|start|restart|kill|remove-host|upgrade|reclaim) ]]; then
    exec 9>"$DATA_DIR/.lock"
    flock -n 9 || die "Another localceph up/down is running on $DATA_DIR."
  fi

  if [[ $cmd == ui ]]; then cmd_ui "${ARGS[@]}"; return; fi
  if [[ $cmd == config ]]; then cmd_config "${ARGS[@]}"; return; fi
  if [[ $cmd == probe ]]; then cmd_probe "${ARGS[@]}"; return; fi
  if [[ $cmd == ssh-setup ]]; then cmd_ssh_setup "${ARGS[@]}"; return; fi
  if [[ $cmd == _node ]]; then
    if [[ ${ARGS[0]:-} != @(check|ps|images|reclaim-sizes|export-etc|ceph|rados|rgwadmin|bucket-table|wait|bench|logs|collect) ]]; then
      exec 9>"$DATA_DIR/.lock"
      flock -w 600 9 || die "Another localceph action is running on $DATA_DIR."
    fi
    cmd_node "${ARGS[@]}"
    return
  fi
  if ((MULTI)); then
    case $cmd in
      up)     no_args; resolve_image; cmd_up_multi ;;
      check)  no_args; resolve_image; cmd_check_multi ;;
      status) no_args; cmd_status_multi ;;
      info)   no_args; multi_setup; require_cluster; print_info ;;
      down)   no_args; cmd_down_multi ;;
      purge)  no_args; cmd_purge_multi ;;
      ceph)   cmd_ceph_multi "${ARGS[@]}" ;;
      rados)  cmd_rados_multi "${ARGS[@]}" ;;
      buckets) no_args; cmd_buckets ;;
      upgrade) cmd_upgrade "${ARGS[@]}" ;;
      reclaim) cmd_reclaim "${ARGS[@]}" ;;
      wait)   no_args; cmd_wait_multi ;;
      bench)  cmd_bench_multi "${ARGS[@]}" ;;
      stop|start|restart|kill) cmd_ctl_multi "$cmd" "${ARGS[@]}" ;;
      logs)   cmd_logs_multi "${ARGS[@]}" ;;
      collect) no_args; cmd_collect_multi ;;
      remove-host) cmd_remove_host "${ARGS[@]}" ;;
      add-host) cmd_add_host "${ARGS[@]}" ;;
      *)      usage_err "'$cmd' is not available in multi-host mode yet." "available: up, check, status, info, ceph, rados, buckets, upgrade, reclaim, wait, bench, stop, kill, start, restart, logs, collect, down, purge, add-host, remove-host, ui" ;;
    esac
    return
  fi
  case $cmd in
    up)      no_args; resolve_image; cmd_up ;;
    check)   no_args; resolve_image; cmd_check ;;
    down)    no_args; cmd_down ;;
    status)  no_args; cmd_status ;;
    info)    no_args; cmd_info ;;
    wait)    no_args; cmd_wait ;;
    ceph)    cmd_ceph "${ARGS[@]}" ;;
    rados)   cmd_rados "${ARGS[@]}" ;;
    buckets) no_args; cmd_buckets ;;
    upgrade) cmd_upgrade "${ARGS[@]}" ;;
    reclaim) cmd_reclaim "${ARGS[@]}" ;;
    shell)   cmd_shell ;;
    logs)    cmd_logs "${ARGS[@]}" ;;
    purge)   no_args; cmd_purge ;;
    collect) no_args; cmd_collect ;;
    bench)   cmd_bench "${ARGS[@]}" ;;
    stop|start|restart|kill) cmd_ctl "$cmd" "${ARGS[@]}" ;;
    add-host) usage_err "add-host is for clusters on several hosts (set 'hosts' in the config)." "see '$0 init' for the hosts setting" ;;
    remove-host) usage_err "remove-host is for clusters on several hosts (set 'hosts' in the config)." "on one host, OSD=n $0 up adds OSDs" ;;
    *)       usage >&2; usage_err "Unknown command: $cmd" ;;
  esac
}

