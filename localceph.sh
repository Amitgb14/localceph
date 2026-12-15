#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# localceph.sh - a disposable Ceph cluster on one machine, in one command.
#
# For development, QA and benchmarking. NOT FOR PRODUCTION (use cephadm).
#
#   MON=3 OSD=3 RGW=1 ./localceph.sh up
#   ./localceph.sh status | ceph <args> | info | logs <daemon> | down | purge
#
# Every daemon runs in its own container (podman, or docker as a fallback)
# from the official quay.io/ceph/ceph image, so nothing Ceph-related is
# installed on the host.
set -Eeuo pipefail

# Checked first, in syntax old shells understand: bash 3.2 (macOS) would
# otherwise stop at the first associative array with a puzzling error.
if [ "$(uname -s)" != Linux ]; then
  printf '✘ localceph runs on Linux only (this is %s).\n  Fix: run it on a Linux machine or VM; it can still manage other Linux hosts over SSH from there.\n' "$(uname -s)" >&2
  exit 1
fi
if [ -z "${BASH_VERSINFO:-}" ] || [ "${BASH_VERSINFO[0]}" -lt 4 ] ||
   { [ "${BASH_VERSINFO[0]}" -eq 4 ] && [ "${BASH_VERSINFO[1]}" -lt 3 ]; }; then
  printf '✘ localceph needs bash 4.3 or newer (this is %s).\n  Fix: install a newer bash, then run: bash %s\n' "${BASH_VERSION:-not bash}" "$0" >&2
  exit 1
fi

LOCALCEPH_VERSION=0.0.1
PREFIX=localceph
CEPH_REPO=quay.io/ceph/ceph

# Release name -> image tag. Newest stable tag of each supported release.
declare -A RELEASE_TAGS=(
  [umbrella]=v21.2.0
  [tentacle]=v20.2.5
  [squid]=v19.2.7
)

# ---------------------------------------------------------------- output ---

if [[ -t 1 ]]; then
  C_RED=$'\e[31m' C_GRN=$'\e[32m' C_YLW=$'\e[33m' C_BLD=$'\e[1m' C_DIM=$'\e[2m' C_RST=$'\e[0m'
else
  C_RED='' C_GRN='' C_YLW='' C_BLD='' C_DIM='' C_RST=''
fi

# Exit codes (stable, for scripts and CI).
EX_OK=0          # success / HEALTH_OK
EX_ERR=1         # something failed
EX_USAGE=2       # bad command line or setting
EX_WARN=3        # cluster is up but HEALTH_WARN
EX_HEALTH_ERR=4  # cluster is up but HEALTH_ERR
EX_TIMEOUT=5     # gave up waiting
EX_DOWN=6        # no cluster, or no monitor running
EX_PREFLIGHT=7   # pre-flight check failed

LOG=/dev/null
STEP=0
STEPS=0
STEP_T0=0
UP_T0=0
IN_STEP=0

log()  { printf '%s %s\n' "$(date '+%F %T')" "$*" >>"$LOG" 2>/dev/null || true; }
info() { printf '%s\n' "$*"; log "$*"; }
PENDING_WARN=()
# Warnings raised inside a step are printed after the step's result line.
warn() {
  log "WARN: $*"
  if ((IN_STEP)); then PENDING_WARN+=("$*"); return; fi
  printf '%s⚠ %s%s\n' "$C_YLW" "$*" "$C_RST" >&2
}
flush_warnings() {
  local w
  for w in "${PENDING_WARN[@]}"; do printf '      %s⚠ %s%s\n' "$C_YLW" "$w" "$C_RST" >&2; done
  PENDING_WARN=()
}

# die "message" ["fix hint"]   (exit code: $DIE_CODE, default 1)
die() {
  end_step_fail
  printf '%s✘ %s%s\n' "$C_RED" "$1" "$C_RST" >&2
  [[ -n ${2:-} ]] && printf '  Fix: %s\n' "$2" >&2
  log "ERROR: $1"
  exit "${DIE_CODE:-$EX_ERR}"
}
usage_err() { DIE_CODE=$EX_USAGE die "$@"; }

# Microseconds since the epoch (EPOCHREALTIME; its decimal mark follows the locale).
now_us() { local t=${EPOCHREALTIME:-$SECONDS.000000}; NOW_US=${t//[.,]/}; NOW_US=$((10#$NOW_US)); }
# fmt_dur MICROSECONDS -> 0.4s, 12s, 1m 05s, 1h 02m
fmt_dur() {
  local us=$1 s=$(($1 / 1000000))
  if ((s < 10)); then printf '%d.%ds' "$s" $((us / 100000 % 10))
  elif ((s < 60)); then printf '%ds' "$s"
  elif ((s < 3600)); then printf '%dm %02ds' $((s / 60)) $((s % 60))
  else printf '%dh %02dm' $((s / 3600)) $((s % 3600 / 60))
  fi
}
# Time since $1 (from now_us), formatted.
since() { now_us; fmt_dur $((NOW_US - $1)); }

step() {
  STEP=$((STEP + 1))
  IN_STEP=1
  now_us; STEP_T0=$NOW_US
  printf '[%d/%d] %-34s' "$STEP" "$STEPS" "$1 "
  log "=== step $STEP/$STEPS: $1"
}
step_ok() {
  IN_STEP=0
  local d; d=$(since "$STEP_T0")
  printf '%sok%s %s%6s%s  %s\n' "$C_GRN" "$C_RST" "$C_DIM" "$d" "$C_RST" "${1:-}"
  log "step done in $d"
  flush_warnings
}
end_step_fail() {
  if ((IN_STEP)); then
    IN_STEP=0
    printf '%sfailed%s after %s\n' "$C_RED" "$C_RST" "$(since "$STEP_T0")"
    flush_warnings
  fi
}

on_err() {
  local rc=$? line=$1
  trap - ERR
  # Report once, from the main shell, not from each subshell on the way up.
  [[ $BASHPID == "$$" ]] || exit "$rc"
  end_step_fail
  printf '%s✘ Command failed (line %s, exit %s).%s\n' "$C_RED" "$line" "$rc" "$C_RST" >&2
  if [[ $LOG != /dev/null && -s $LOG ]]; then
    printf '%sLast lines of %s:%s\n' "$C_DIM" "$LOG" "$C_RST" >&2
    tail -n 15 "$LOG" | sed 's/^/  /' >&2
  fi
  exit "$rc"
}
trap 'on_err $LINENO' ERR

# run CMD... : run a command, sending its output to the log only.
run() {
  log "+ $*"
  "$@" >>"$LOG" 2>&1
}

# ---------------------------------------------------------------- config ---

KNOWN_KEYS=(mon mgr osd rgw version image runtime data_dir osd_devices osd_size
            osd_memory_target pool_size host_ip public_network mon_port mon_v1_port
            rgw_port rgw_bind rgw_dns_name s3_user pools bench_mode osd_db_devices osd_cpus ceph_options
            results_dir warp_image profile layout hosts per_host ssh_user ssh_sudo
            ssh_command cluster_network
            node_name node_mon_map node_fsid node_image node_hosts node_domains node_peers)
# Settings that may be given for one host only, as <host>.<key> = value.
NODE_KEYS=(osd_devices osd_db_devices osd_cpus data_dir mon mgr osd rgw)
declare -A NODE_OVR=()

set_defaults() {
  C_mon=1 C_mgr=1 C_osd=1 C_rgw=0
  C_version=umbrella C_image=''
  C_runtime=''
  if ((EUID == 0)); then
    C_data_dir=/var/lib/localceph
  else
    C_data_dir=${XDG_DATA_HOME:-$HOME/.local/share}/localceph
  fi
  C_osd_devices='' C_osd_size=10G C_osd_memory_target=''
  C_pool_size=auto
  C_host_ip=127.0.0.1 C_public_network=''
  C_mon_port=3300 C_mon_v1_port=6789 C_rgw_port=8080 C_rgw_bind='' C_rgw_dns_name=''
  C_s3_user=localceph
  C_pools=''
  C_bench_mode=false C_osd_db_devices='' C_osd_cpus='' C_ceph_options=''
  C_results_dir=./localceph-results
  C_warp_image=docker.io/minio/warp:v1.3.1
  C_profile='' C_layout='' C_hosts='' C_per_host='mon=1 mgr=1 osd=1 rgw=0'
  C_ssh_user='' C_ssh_sudo=auto C_ssh_command=ssh C_cluster_network=''
  C_node_name='' C_node_mon_map='' C_node_fsid='' C_node_image='' C_node_hosts='' C_node_domains=''
  C_node_peers=''
}

# Profiles choose settings and how strict the pre-flight check is:
#   dev         anything goes: image-file OSDs, relaxed health warnings
#   benchmark   real disks only, no debug logging, steady CPU clocks
#   production  Ceph's own defaults, nothing relaxed; 3+ hosts, 3+ MONs
PROFILE_NAMES=(dev benchmark production)
profile_desc() {
  case $1 in
    dev)        echo "anything goes: image-file OSDs, relaxed health warnings, pool size follows OSD count" ;;
    benchmark)  echo "real disks only, no debug logging, warns about CPU governor; results stay comparable" ;;
    production) echo "Ceph defaults, nothing relaxed: pool size 3, 3+ hosts, 3+ MONs, clocks in sync" ;;
  esac
}
profile_defaults() {
  case $1 in
    production) C_pool_size=3 ;;
  esac
}
strict() { [[ $PROFILE != dev ]]; }

# Layouts: ready-made daemon counts. --layout NAME picks one; --layout PATH
# loads a config file instead.
layout_text() {
  case $1 in
    minimal) echo "mon=1 mgr=1 osd=1 rgw=0" ;;
    s3)      echo "mon=1 mgr=1 osd=3 rgw=1" ;;
    rbd)     echo "mon=1 mgr=1 osd=3 rgw=0 pools=rbd:rbd" ;;
    ha)      echo "mon=3 mgr=2 osd=3 rgw=0" ;;
    full)    echo "mon=3 mgr=2 osd=3 rgw=2 pools=rbd:rbd" ;;
    *)       return 1 ;;
  esac
}
LAYOUTS=(minimal s3 rbd ha full)
layout_desc() {
  case $1 in
    minimal) echo "smallest cluster: 1 MON, 1 MGR, 1 OSD" ;;
    s3)      echo "S3 testing: 3 OSDs, 1 RGW" ;;
    rbd)     echo "block storage: 3 OSDs, pool 'rbd' ready for rbd" ;;
    ha)      echo "failure testing: 3 MONs, 2 MGRs (active + standby), 3 OSDs" ;;
    full)    echo "everything: 3 MONs, 2 MGRs, 3 OSDs, 2 RGWs, pool 'rbd'" ;;
  esac
}

load_layout() {
  local p=$1 text kv
  if [[ -f $p ]]; then
    load_config_file "$p"
    return
  fi
  text=$(layout_text "$p") || usage_err "Unknown layout '$p'." "use one of: ${LAYOUTS[*]}, or a path to a config file"
  for kv in $text; do printf -v "C_${kv%%=*}" '%s' "${kv#*=}"; done
}

QUIET_CONFIG=0 DATA_DIR_EXPLICIT=0
# Plain "key = value" file. Not sourced, so it cannot run code.
load_config_file() {
  local file=$1 line key val n=0
  while IFS= read -r line || [[ -n $line ]]; do
    n=$((n + 1))
    line=${line%%#*}
    [[ $line =~ ^[[:space:]]*$ ]] && continue
    if [[ ! $line =~ ^[[:space:]]*([A-Za-z0-9_.-]+)[[:space:]]*=[[:space:]]*(.*[^[:space:]])?[[:space:]]*$ ]]; then
      usage_err "$file:$n: cannot read line: $line" "use the form: key = value"
    fi
    key=${BASH_REMATCH[1],,}
    val=${BASH_REMATCH[2]:-}
    if [[ $key == *.* ]]; then
      # <host>.<key>: a setting for one host (multi-host mode).
      if [[ " ${NODE_KEYS[*]} " != *" ${key#*.} "* ]]; then
        ((QUIET_CONFIG)) || warn "$file:$n: '${key#*.}' cannot be set per host (ignored). Per-host settings: ${NODE_KEYS[*]}"
        continue
      fi
      NODE_OVR[$key]=$val
      continue
    fi
    if [[ " ${KNOWN_KEYS[*]} " != *" $key "* ]]; then
      ((QUIET_CONFIG)) || warn "$file:$n: unknown setting '$key' (ignored)"
      continue
    fi
    printf -v "C_$key" '%s' "$val"
    if [[ $key == data_dir ]]; then DATA_DIR_EXPLICIT=1; fi
  done <"$file"
}

find_config() {
  if [[ -n ${CONFIG:-} ]]; then
    [[ -f $CONFIG ]] || die "Config file not found: $CONFIG"
    echo "$CONFIG"; return
  fi
  local f
  for f in ./localceph.conf "${XDG_CONFIG_HOME:-$HOME/.config}/localceph/localceph.conf" /etc/localceph/localceph.conf; do
    [[ -f $f ]] && { echo "$f"; return; }
  done
  return 0
}

# Order: built-in defaults, profile defaults, config file, layout, then
# environment variables. The profile can come from any of --profile,
# PROFILE= or the config file, so the file is read once to find it.
load_config() {
  CONFIG_FILE=$(find_config)
  set_defaults
  if [[ -n $CONFIG_FILE ]]; then QUIET_CONFIG=1 load_config_file "$CONFIG_FILE"; QUIET_CONFIG=0; fi
  local file_profile=$C_profile file_bench=$C_bench_mode
  PROFILE=${OPT_PROFILE:-${PROFILE:-$file_profile}}
  LAYOUT=${OPT_LAYOUT:-${LAYOUT:-}}
  # Before v0.4, --profile/PROFILE= named a layout (minimal, s3, ...) or file.
  if [[ -n $PROFILE && " ${PROFILE_NAMES[*]} " != *" $PROFILE "* ]]; then
    if layout_text "$PROFILE" >/dev/null || [[ -f $PROFILE ]]; then
      warn "'$PROFILE' is a layout: use --layout $PROFILE (--profile is now dev, benchmark or production)."
      LAYOUT=${LAYOUT:-$PROFILE}
      PROFILE=$file_profile
    fi
  fi
  if [[ -z $PROFILE ]]; then
    if is_true "$file_bench"; then PROFILE=benchmark; else PROFILE=dev; fi
  fi
  [[ " ${PROFILE_NAMES[*]} " == *" $PROFILE "* ]] || usage_err "Unknown profile '$PROFILE'." "use one of: ${PROFILE_NAMES[*]}"

  set_defaults
  profile_defaults "$PROFILE"
  NODE_OVR=()
  [[ -n $CONFIG_FILE ]] && load_config_file "$CONFIG_FILE"
  C_profile=$PROFILE
  LAYOUT=${LAYOUT:-$C_layout}
  [[ -n $LAYOUT ]] && load_layout "$LAYOUT"
  C_mon=${MON:-$C_mon}
  C_mgr=${MGR:-$C_mgr}
  C_osd=${OSD:-$C_osd}
  C_rgw=${RGW:-$C_rgw}
  C_version=${VERSION:-$C_version}
  IMAGE_ENV=${IMAGE:-}
  C_image=${IMAGE:-$C_image}
  C_runtime=${RUNTIME:-$C_runtime}
  C_data_dir=${DATA_DIR:-$C_data_dir}
  [[ -n ${DATA_DIR:-} ]] && DATA_DIR_EXPLICIT=1
  FORCE=${FORCE:-0}
  DEBUG=${DEBUG:-}

  C_hosts=${HOSTS:-$C_hosts}
  IGNORE_CHECKS=${IGNORE_CHECKS:-${OPT_IGNORE_CHECKS:-0}}

  NODE=$C_node_name          # set only when running as one host of a multi-host cluster
  # Node containers carry the host name, so simulated hosts (or a single-host
  # cluster) on the same machine never share a container name.
  if [[ -n $NODE ]]; then PREFIX=localceph-$NODE; fi
  MULTI=0                    # this process drives a multi-host cluster
  [[ -n $C_hosts && -z $NODE ]] && MULTI=1
  DATA_DIR=$C_data_dir
  # Each host's data lives in <data_dir>/<host>; the controller's in <data_dir>/cluster.
  [[ -n $NODE ]] && DATA_DIR=$C_data_dir/$NODE
  ((MULTI)) && DATA_DIR=$C_data_dir/cluster
  STATE_FILE=$DATA_DIR/state
  [[ -n $C_public_network ]] || C_public_network="$C_host_ip/32"
}

# ----------------------------------------------------------------- state ---

state_get() {
  [[ -f $STATE_FILE ]] || return 0
  sed -n "s/^$1=//p" "$STATE_FILE" | tail -n 1
}
state_set() {
  local tmp=$STATE_FILE.tmp
  { [[ -f $STATE_FILE ]] && grep -v "^$1=" "$STATE_FILE" || true; echo "$1=$2"; } >"$tmp"
  mv "$tmp" "$STATE_FILE"
}

# --------------------------------------------------------------- runtime ---

detect_runtime() {
  if [[ -n $C_runtime ]]; then
    command -v "$C_runtime" >/dev/null || die "Container runtime '$C_runtime' not found." "install it, or remove 'runtime' from the config"
    RT=$C_runtime
  elif command -v podman >/dev/null; then
    RT=podman
  elif command -v docker >/dev/null; then
    RT=docker
  elif [[ ${1:-} == soft ]]; then
    RT='' ROOTLESS=0
    return 0
  else
    die "Neither podman nor docker is installed." "sudo dnf install podman   (or: sudo apt install podman)"
  fi
  ROOTLESS=0
  if [[ $RT == podman ]] && ((EUID != 0)); then ROOTLESS=1; fi
}

resolve_image() {
  if [[ -z $C_image && -z ${RELEASE_TAGS[${C_version,,}]:-} ]]; then
    die "Unknown Ceph release '$C_version'." "use one of: ${!RELEASE_TAGS[*]}  (or set image = <registry/image:tag>)"
  fi
  local existing
  existing=$(state_get image)
  if [[ -n $existing ]]; then
    if [[ -n $C_image && $C_image != "$existing" ]] || \
       [[ -z $C_image && -n ${VERSION:-} && ${RELEASE_TAGS[$C_version]:-} && "$CEPH_REPO:${RELEASE_TAGS[$C_version]}" != "$existing" ]]; then
      warn "This cluster was created with $existing; keeping it (upgrades are not supported, use purge then up)."
    fi
    IMAGE=$existing
    return
  fi
  if [[ -n $C_image ]]; then
    IMAGE=$C_image
  else
    local tag=${RELEASE_TAGS[${C_version,,}]:-}
    [[ -n $tag ]] || die "Unknown Ceph release '$C_version'." "use one of: ${!RELEASE_TAGS[*]}  (or set image = <registry/image:tag>)"
    IMAGE=$CEPH_REPO:$tag
  fi
}

# Every container sees the same directories at Ceph's default paths.
volumes() {
  VOLS=(
    -v "$DATA_DIR/etc:/etc/ceph:z"
    -v "$DATA_DIR/mon:/var/lib/ceph/mon:z"
    -v "$DATA_DIR/mgr:/var/lib/ceph/mgr:z"
    -v "$DATA_DIR/osd:/var/lib/ceph/osd:z"
    -v "$DATA_DIR/rgw:/var/lib/ceph/radosgw:z"
  )
  if ((EUID == 0)); then
    VOLS+=(--privileged -v /dev:/dev)
  fi
}

# One-off tool container: ctool <program> [args...]
ctool() {
  local prog=$1; shift
  rt run --rm -i --net=host --uts=host "${VOLS[@]}" --entrypoint "$prog" "$IMAGE" "$@"
}

# Container runtime, without the lock descriptor: daemons started here
# (and podman's conmon) must not keep the localceph lock held.
rt() { "$RT" "$@" 9>&-; }

cname() { echo "$PREFIX-$1"; }

container_state() { # prints running | stopped | absent
  local s
  if ! s=$(rt inspect -f '{{.State.Running}}' "$(cname "$1")" 2>/dev/null); then
    echo absent
  elif [[ $s == true ]]; then
    echo running
  else
    echo stopped
  fi
}

# list_containers <all|running> [type]: this host's (or this node's) containers.
# Several simulated nodes may share one machine, so each node only sees its
# own (label localceph.node); single-host mode sees the unlabelled ones.
list_containers() {
  local ps=(ps) filter=(--filter "label=localceph=1")
  [[ $1 == all ]] && ps+=(-a)
  [[ -n ${2:-} ]] && filter+=(--filter "label=localceph.type=$2")
  rt "${ps[@]}" "${filter[@]}" --format '{{.Names}} {{index .Labels "localceph.node"}}' 2>/dev/null |
    awk -v node="${NODE:-}" '(node == "" && ($2 == "" || $2 == "local")) || (node != "" && $2 == node) {print $1}' | sort
}
our_containers() { list_containers all "${1:-}"; }

# Container names are not namespaced per data directory, so a second
# single-host cluster would reuse (and join) the first one's containers.
other_cluster_check() {
  local mine other
  mine=$(state_get fsid)
  other=$(rt ps -a --filter label=localceph=1 --format '{{index .Labels "localceph.fsid"}} {{index .Labels "localceph.node"}}' 2>/dev/null |
    awk -v f="$mine" '($2 == "" || $2 == "local") && $1 != f {print $1; exit}')
  [[ -z $other ]] && return
  die "Another localceph cluster (fsid $other) already has containers on this machine; its data is not in $DATA_DIR." \
    "use that cluster's DATA_DIR (default ~/.local/share/localceph), or stop it first: DATA_DIR=<its folder> $0 purge"
}
running_mon() { list_containers running mon | head -n 1; }

# ceph [args...] / radosgw-admin, run inside a running monitor container.
# On a node of a multi-host cluster there may be no local monitor: then a
# one-off client container talks to the monitors on the other hosts.
ceph_cmd() {
  local m
  m=$(running_mon)
  if [[ -z $m && -n $NODE ]]; then ctool ceph --connect-timeout 15 "$@"; return; fi
  [[ -n $m ]] || DIE_CODE=$EX_DOWN die "No monitor is running." "./localceph.sh up"
  rt exec -i "$m" ceph --connect-timeout 15 "$@"
}
rgwadmin_cmd() {
  local m
  m=$(running_mon)
  if [[ -z $m && -n $NODE ]]; then ctool radosgw-admin "$@"; return; fi
  [[ -n $m ]] || DIE_CODE=$EX_DOWN die "No monitor is running." "./localceph.sh up"
  rt exec -i "$m" radosgw-admin "$@"
}

nofile_limit() {
  local h
  h=$(ulimit -Hn)
  [[ $h == unlimited ]] && h=1048576
  ((h > 1048576)) && h=1048576
  echo "$h"
}

EXTRA_RUN=()   # extra container options for the next start_daemon

# start_daemon <name> <type> <program> [args...]
start_daemon() {
  local name=$1 type=$2 prog=$3; shift 3
  case $(container_state "$name") in
    running) return 0 ;;
    stopped) run rt start "$(cname "$name")"; return 0 ;;
  esac
  local dbg=()
  if [[ ,$DEBUG, == *",$type,"* || ,$DEBUG, == *,all,* ]]; then
    case $type in
      mon) dbg=(--debug-mon=20 --debug-paxos=20 --debug-ms=1) ;;
      mgr) dbg=(--debug-mgr=20 --debug-ms=1) ;;
      osd) dbg=(--debug-osd=20 --debug-bluestore=20 --debug-ms=1) ;;
      rgw) dbg=(--debug-rgw=20 --debug-ms=1) ;;
    esac
  fi
  local n nodeargs=()
  n=$(nofile_limit)
  if [[ -n $NODE ]]; then
    # Bind to this host's address, and put OSDs under this host in CRUSH
    # (several simulated nodes can share one machine and its hostname).
    case $type in
      osd)
        nodeargs=(--public-addr "$C_host_ip" --crush-location "root=default host=$NODE")
        [[ -z $C_cluster_network ]] && nodeargs+=(--cluster-addr "$C_host_ip") ;;
      mgr) nodeargs=(--public-addr "$C_host_ip") ;;
    esac
  fi
  run rt run -d --name "$(cname "$name")" \
    --label localceph=1 --label "localceph.type=$type" --label "localceph.fsid=$FSID" \
    --label "localceph.node=${NODE:-local}" \
    --net=host --uts=host --pids-limit=-1 --ulimit "nofile=$n:$n" \
    "${VOLS[@]}" "${EXTRA_RUN[@]}" --entrypoint "$prog" "$IMAGE" \
    -f --default-log-to-file=false --default-log-to-stderr=true \
    --default-err-to-stderr=true --default-mon-cluster-log-to-stderr=true \
    "${dbg[@]}" "${nodeargs[@]}" "$@" </dev/null
}

# wait_until <seconds> <description> <command...>
wait_until() {
  local t=$1 what=$2; shift 2
  local end=$((SECONDS + t))
  until "$@" >/dev/null 2>&1; do
    ((SECONDS < end)) || DIE_CODE=$EX_TIMEOUT die "Timed out after ${t}s waiting for $what." "see ./localceph.sh logs <daemon>, and $LOG"
    sleep 2
  done
}

# ---------------------------------------------------------------- helpers ---

mon_name() { printf "\\$(printf '%03o' $((97 + $1)))"; } # 0 -> a, 1 -> b
mon_addrv() { echo "[v2:$C_host_ip:$((C_mon_port + $1)),v1:$C_host_ip:$((C_mon_v1_port + $1))]"; }

# Names of daemons whose data directory was fully created: existing <type>
existing() {
  local d
  for d in "$DATA_DIR/$1"/ceph-*; do
    if [[ -f $d/done ]]; then echo "${d##*/ceph-}"; fi
  done
}
existing_mons() { existing mon; }
existing_osds() { existing osd | sort -n; }
count_lines() { grep -c . || true; }

random_str() { # random_str <length> <tr-charset>
  local s=''
  while ((${#s} < $1)); do s+=$(head -c 256 /dev/urandom | LC_ALL=C tr -dc "$2"); done
  echo "${s:0:$1}"
}

new_uuid() { cat /proc/sys/kernel/random/uuid; }

# port_in_use <port> [ip]: is something listening on ip:port (or on all addresses)?
port_in_use() { # <port> [ip]; ip 0.0.0.0: in use on any address
  local ip=${2:-$C_host_ip}
  if [[ $ip == 0.0.0.0 ]]; then
    ss -Hltn 2>/dev/null | awk '{print $4}' | grep -qE ":$1\$"
    return
  fi
  ss -Hltn 2>/dev/null | awk '{print $4}' |
    grep -qxE "($ip|0\.0\.0\.0|\*|\[::\]|\[::ffff:$ip\]):$1"
}

is_num() { [[ $1 =~ ^[0-9]+$ ]]; }

pool_size() {
  if [[ $C_pool_size == auto ]]; then
    # Copies go on different OSDs (one host) or different hosts (multi-host).
    local n=${POOL_DOMAINS:-${C_node_domains:-$C_osd}}
    ((n < 1)) && n=1
    ((n > 3)) && n=3
    echo "$n"
  else
    echo "$C_pool_size"
  fi
}

# split_list "a, b,c": one item per line, spaces trimmed, empty items kept
# as '-' so positions still line up with OSD indexes.
split_list() {
  local IFS=,
  local d
  [[ -n $1 ]] || return 0
  for d in $1; do
    d=${d//[[:space:]]/}
    echo "${d:--}"
  done
}
osd_devices() { split_list "$C_osd_devices" | grep -vx -- - || true; }
is_true() { [[ ${1,,} == @(1|true|yes|on) ]]; }

# --------------------------------------------------------------- checks ---

check_inputs() {
  local v
  for v in mon mgr osd rgw; do
    local val=C_$v
    is_num "${!val}" || die "${v^^} must be a number (got '${!val}')."
  done
  # Whole-cluster counts; in multi-host mode these are checked across hosts.
  if [[ -z $NODE ]] && ((!MULTI)); then
    ((C_mon >= 1 && C_mon <= 9)) || die "MON must be between 1 and 9 (got $C_mon)."
    ((C_mon % 2 == 1)) || warn "MON=$C_mon is even. An odd number (1, 3, 5) tolerates the same failures with fewer monitors."
    ((C_rgw == 0 || C_osd >= 1)) || die "RGW needs at least one OSD." "set OSD=1 or more"
    ((C_mgr >= 1)) || warn "MGR=0: the cluster will report HEALTH_WARN (no active mgr) and most status output is missing."
  fi
  if [[ $C_pool_size != auto ]]; then
    is_num "$C_pool_size" && ((C_pool_size >= 1)) || die "pool_size must be 'auto' or a number >= 1."
  fi
  OSD_SIZE_BYTES=$(numfmt --from=iec "${C_osd_size^^}" 2>/dev/null) || die "osd_size '$C_osd_size' is not a size." "use e.g. 10G or 512M"
  local kv
  while read -r kv; do
    [[ $kv == *=* && ${kv%%=*} =~ ^[a-z0-9_]+$ ]] || usage_err "ceph_options: '$kv' is not key=value." "e.g. ceph_options = osd_op_num_shards=8, bluestore_cache_autotune=false"
  done < <(split_list "$C_ceph_options" | grep -vx -- - || true)
  if [[ -n $C_osd_cpus ]]; then
    local c
    while read -r c; do
      [[ $c == - || $c =~ ^[0-9]+([,-][0-9]+)*$ ]] || usage_err "osd_cpus: '$c' is not a CPU list." "e.g. osd_cpus = 0-3, 4-7, 8-11"
    done < <(split_list "$C_osd_cpus")
    if ((ROOTLESS)) && ! grep -qw cpuset "/sys/fs/cgroup/user.slice/user-$EUID.slice/user@$EUID.service/cgroup.controllers" 2>/dev/null; then
      usage_err "osd_cpus needs CPU pinning, which rootless podman cannot do here (cgroup 'cpuset' is not delegated)." \
        "run with sudo, or delegate cpuset: https://github.com/containers/podman/blob/main/troubleshooting.md (search 'cpuset')"
    fi
  fi
  ((OSD_SIZE_BYTES >= 1073741824)) || die "osd_size must be at least 1G (got $C_osd_size)."
  if [[ -n $C_rgw_bind ]]; then
    [[ $C_rgw_bind =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] ||
      usage_err "rgw_bind must be an IPv4 address, or 0.0.0.0 for every address (got '$C_rgw_bind')."
    if ((MULTI)) || [[ -n $NODE ]]; then
      [[ $C_rgw_bind == 0.0.0.0 ]] || usage_err "With several hosts, rgw_bind can only be 0.0.0.0 (each RGW listens on its own host's address otherwise)."
    fi
  fi
  if [[ -n $C_rgw_dns_name ]]; then
    [[ $C_rgw_dns_name =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] ||
      usage_err "rgw_dns_name must be a host name such as localhost or s3.example.com (got '$C_rgw_dns_name')."
  fi
}

# check_file_space <new image files>: image files are sparse, so a cluster
# starts small and fills the host disk as data is written. Count what the
# existing files can still grow by plus the new ones, and compare with the
# free space and with the monitor's low-space warning (mon_data_avail_warn:
# the monitor shares this disk, and warns MON_DISK_LOW below that %).
check_file_space() {
  local newfiles=$1 f grow=0 size used total avail need left pct warn_pct=30
  [[ $PROFILE == dev ]] && warn_pct=10
  mkdir -p "$DATA_DIR" 2>/dev/null || true
  read -r total avail < <(df -B1 --output=size,avail "$DATA_DIR" 2>/dev/null | tail -n 1) || return 0
  [[ -n ${avail:-} ]] || return 0
  while IFS= read -r f; do
    read -r size used < <(stat -c '%s %b %B' "$f" 2>/dev/null | awk '{print $1, $2 * $3}') || continue
    if ((size > used)); then grow=$((grow + size - used)); fi
  done < <(find "$DATA_DIR/osd" -maxdepth 2 -name block -type f 2>/dev/null)
  need=$((grow + (newfiles > 0 ? newfiles : 0) * OSD_SIZE_BYTES))
  left=$((avail - need))
  pct=$((total > 0 ? left * 100 / total : 100))
  local h_need h_avail
  h_need=$(numfmt --to=iec "$need"); h_avail=$(numfmt --to=iec "$avail")
  if ((left < 0)); then
    chk WARN "disk space" "image files may grow by $h_need more, only $h_avail free: OSDs would stop when the disk fills" \
      "free space, or lower osd_size (new OSDs) / purge and recreate smaller"
  elif ((pct <= warn_pct)); then
    chk WARN "disk space" "image files may grow by $h_need of $h_avail free, leaving ${pct}%: at ${warn_pct}% or less the monitor reports MON_DISK_LOW" \
      "free space, or lower osd_size"
  else
    chk PASS "disk space" "image files may grow by $h_need, $h_avail free"
  fi
}

check_devices() {
  mapfile -t DEVICES < <(osd_devices)
  mapfile -t DB_DEVICES < <(split_list "$C_osd_db_devices")
  local have
  have=$(existing_osds | count_lines)
  local i dev
  for ((i = have; i < C_osd && i < ${#DEVICES[@]}; i++)); do
    check_disk "${DEVICES[$i]}" "OSD $i" osd_devices
  done
  for ((i = have; i < C_osd && i < ${#DB_DEVICES[@]}; i++)); do
    dev=${DB_DEVICES[$i]}
    [[ $dev == - ]] && continue
    [[ -n ${DEVICES[$i]:-} ]] || usage_err "OSD $i has a DB device ($dev) but no data disk." "DB devices only work with disks in osd_devices"
    check_disk "$dev" "OSD $i DB" osd_db_devices
  done
}

# check_disk <device> <what> <setting>: usable, empty (or FORCE=1 to erase).
check_disk() {
  local dev=$1 what=$2 setting=$3
  {
    ((EUID == 0)) || die "$what uses the disk $dev, which needs root." "run with sudo, or remove $setting"
    [[ -b $dev ]] || die "$dev is not a block device." "check $setting in ${CONFIG_FILE:-the config}"
    if lsblk -nro MOUNTPOINT "$dev" 2>/dev/null | grep -q .; then
      die "$dev (or a partition on it) is mounted. Refusing to use it."
    fi
    local sig
    sig=$(wipefs -n "$dev" 2>/dev/null | awk 'NR>1{print $NF}' | sort -u | paste -sd, -)
    if [[ -n $sig || $(lsblk -nro NAME "$dev" | wc -l) -gt 1 ]]; then
      if [[ $FORCE == 1 ]]; then
        warn "Erasing $dev (FORCE=1). Found: ${sig:-partitions}"
        run wipefs -a "$dev"
        run dd if=/dev/zero of="$dev" bs=1M count=100 oflag=direct
      else
        die "$dev already has data (${sig:-partitions}). Refusing to wipe it." "remove it from $setting, or run with FORCE=1 to erase it"
      fi
    fi
  }
}

check_ports() {
  local i name p
  for ((i = 0; i < C_mon; i++)); do
    name=mon.$(mon_name "$i")
    [[ $(container_state "$name") == running ]] && continue
    for p in $((C_mon_port + i)) $((C_mon_v1_port + i)); do
      port_in_use "$p" && die "Port $p (for $name) is in use by another process." "stop it, or set mon_port / mon_v1_port in the config"
    done
  done
  for ((i = 0; i < C_rgw; i++)); do
    [[ $(container_state "rgw.$i") == running ]] && continue
    p=$((C_rgw_port + i))
    port_in_use "$p" "$(rgw_listen_ip)" && die "Port $p (for rgw.$i) is in use by another process." "stop it, or set rgw_port in the config"
  done
  true
}

check_space() {
  local have files need avail
  have=$(existing_osds | count_lines)
  files=$((C_osd - have - ${#DEVICES[@]}))
  ((files > 0)) || return 0
  need=$((files * OSD_SIZE_BYTES))
  mkdir -p "$DATA_DIR"
  avail=$(df -B1 --output=avail "$DATA_DIR" | tail -n 1)
  if ((avail < need)); then
    warn "OSD image files may grow to $(numfmt --to=iec "$need") but only $(numfmt --to=iec "$avail") is free in $DATA_DIR."
  fi
}

ensure_image() {
  if ! rt image inspect "$IMAGE" >/dev/null 2>&1; then
    printf '%spulling %s (first time only)...%s ' "$C_DIM" "$IMAGE" "$C_RST"
    run rt pull "$IMAGE" || die "Could not pull $IMAGE." "check your network, or the release/tag name"
  fi
}

# ------------------------------------------------------------ pre-flight ---
#
# Every check adds one line: PASS, WARN or FAIL, a name, details and a fix.
# How strict a check is depends on the profile. 'up' stops on any FAIL
# unless --ignore-checks is given.

CHK_ST=() CHK_NM=() CHK_DT=() CHK_FX=()
chk() { CHK_ST+=("$1"); CHK_NM+=("$2"); CHK_DT+=("${3:-}"); CHK_FX+=("${4:-}"); }
sev() { if strict; then echo FAIL; else echo WARN; fi; }   # FAIL unless profile dev

# disk_state <dev>: ok | missing | notblock | mounted | data:<what is on it>
disk_state() {
  local dev=$1 sig
  if [[ ! -e $dev ]]; then echo missing; return; fi
  if [[ ! -b $dev ]]; then echo notblock; return; fi
  if lsblk -nro MOUNTPOINT "$dev" 2>/dev/null | grep -q .; then echo mounted; return; fi
  sig=$(wipefs -n "$dev" 2>/dev/null | awk 'NR>1{print $NF}' | sort -u | paste -sd, -)
  if [[ -n $sig || $(lsblk -nro NAME "$dev" 2>/dev/null | wc -l) -gt 1 ]]; then echo "data:${sig:-partitions}"; return; fi
  echo ok
}

check_one_disk() { # <dev> <what>
  local dev=$1 what=$2 st
  st=$(disk_state "$dev")
  case $st in
    ok)       chk PASS "$what $dev" "empty" ;;
    missing)  chk FAIL "$what $dev" "does not exist" "check osd_devices / osd_db_devices" ;;
    notblock) chk FAIL "$what $dev" "is not a block device" "check osd_devices / osd_db_devices" ;;
    mounted)  chk FAIL "$what $dev" "is mounted (or a partition on it is)" "unmount it, or use another disk" ;;
    data:*)
      if [[ $FORCE == 1 ]]; then
        chk WARN "$what $dev" "has ${st#data:}: will be ERASED (FORCE=1)"
      else
        chk FAIL "$what $dev" "has ${st#data:}" "remove it from the config, or run with FORCE=1 to erase it"
      fi ;;
  esac
}

# Names of the MONs / RGWs this host should run (single host or one node).
planned_mons() {
  local i
  if [[ -n $NODE ]]; then
    ((C_mon > 0)) && echo "$NODE $C_mon_port $C_mon_v1_port"
  else
    for ((i = 0; i < C_mon; i++)); do echo "$(mon_name "$i") $((C_mon_port + i)) $((C_mon_v1_port + i))"; done
  fi
  true
}
rgw_id() { if [[ -n $NODE ]]; then echo "$NODE.$1"; else echo "$1"; fi; }

# Checks for this machine.
run_host_checks() {
  local t missing=() v
  if [[ -n ${RT:-} ]]; then
    v=$("$RT" --version 2>/dev/null | awk '{print $NF}')
    chk PASS "container runtime" "$RT $v$( ((ROOTLESS)) && echo ' (rootless)')"
  else
    chk FAIL "container runtime" "podman or docker not found" "sudo dnf install podman   (or: sudo apt install podman)"
  fi
  if ((BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 3))); then
    chk PASS "bash" "$BASH_VERSION"
  else
    chk FAIL "bash" "$BASH_VERSION is too old" "bash 4.3 or newer is needed"
  fi
  for t in flock lsblk wipefs column numfmt ss curl tar awk sed realpath mktemp; do
    command -v "$t" >/dev/null || missing+=("$t")
  done
  if ((${#missing[@]})); then
    chk FAIL "tools" "missing: ${missing[*]}" "install util-linux, coreutils, iproute and curl"
  else
    chk PASS "tools" "all present"
  fi

  # Ceph image: present, or the registry can be reached.
  if [[ -n ${RT:-} ]] && rt image inspect "$IMAGE" >/dev/null 2>&1; then
    chk PASS "ceph image" "$IMAGE (present)"
  else
    local reg=${IMAGE%%/*} code
    code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 "https://$reg/v2/" 2>/dev/null || true)
    if [[ -n $code && $code != 000 ]]; then
      chk PASS "ceph image" "$IMAGE (will be pulled; $reg reachable)"
    else
      chk FAIL "ceph image" "$IMAGE is not present and $reg cannot be reached" "check network/proxy, or load the image with '$RT load'"
    fi
  fi

  # Address the daemons use.
  if [[ $C_host_ip == 127.* ]]; then
    chk PASS "address" "$C_host_ip (loopback: reachable from this machine only)"
  elif ip -o addr show 2>/dev/null | grep -q " inet $C_host_ip/"; then
    chk PASS "address" "$C_host_ip is on this machine"
  else
    chk FAIL "address" "$C_host_ip is not an address of this machine" "check host_ip / hosts"
  fi
  if ((C_rgw > 0)) && [[ -n $C_rgw_bind && $C_rgw_bind != "$C_host_ip" ]]; then
    if [[ $C_rgw_bind == 0.0.0.0 ]]; then
      chk PASS "S3 address" "every address of this machine (reachable from the network)"
    elif [[ $C_rgw_bind == 127.* ]] || ip -o addr show 2>/dev/null | grep -q " inet $C_rgw_bind/"; then
      chk PASS "S3 address" "$C_rgw_bind"
    else
      chk FAIL "S3 address" "$C_rgw_bind is not an address of this machine" "check rgw_bind (0.0.0.0 means every address)"
    fi
  fi
  # Virtual-hosted style needs <bucket>.<rgw_dns_name> to resolve.
  if ((C_rgw > 0)) && [[ -n $C_rgw_dns_name ]]; then
    if getent hosts "localceph-check.$C_rgw_dns_name" >/dev/null 2>&1; then
      chk PASS "S3 bucket names" "<bucket>.$C_rgw_dns_name resolves (virtual-hosted style)"
    else
      chk WARN "S3 bucket names" "<bucket>.$C_rgw_dns_name does not resolve: virtual-hosted style requests will fail" \
        "add a wildcard DNS record *.$C_rgw_dns_name, or an /etc/hosts line per bucket (*.localhost works on most Linux)"
    fi
  fi

  # Ports.
  local busy=() n p1 p2 i p
  while read -r n p1 p2; do
    [[ -n $n ]] || continue
    [[ $(container_state "mon.$n") == running ]] && continue
    for p in "$p1" "$p2"; do port_in_use "$p" && busy+=("$p (mon.$n)"); done
  done < <(planned_mons)
  for ((i = 0; i < C_rgw; i++)); do
    [[ $(container_state "rgw.$(rgw_id "$i")") == running ]] && continue
    p=$((C_rgw_port + i))
    port_in_use "$p" "$(rgw_listen_ip)" && busy+=("$p (rgw.$(rgw_id "$i"))")
  done
  if ((${#busy[@]})); then
    chk FAIL "ports" "in use: ${busy[*]}" "stop what uses them, or change mon_port / mon_v1_port / rgw_port"
  else
    chk PASS "ports" "free"
  fi

  # Disks for OSDs that do not exist yet.
  mapfile -t DEVICES < <(osd_devices)
  mapfile -t DB_DEVICES < <(split_list "$C_osd_db_devices")
  local have ndisk=0 nfile
  have=$(existing_osds | count_lines)
  for ((i = have; i < C_osd && i < ${#DEVICES[@]}; i++)); do ndisk=$((ndisk + 1)); done
  for ((i = have; i < C_osd && i < ${#DB_DEVICES[@]}; i++)); do [[ ${DB_DEVICES[$i]} != - ]] && ndisk=$((ndisk + 1)); done
  if ((ndisk > 0 && EUID != 0)); then
    chk FAIL "privileges" "disks need root (running as $(id -un))" "run with sudo, or use ssh_user = root / ssh_sudo = true"
  elif ((ndisk > 0)); then
    for ((i = have; i < C_osd && i < ${#DEVICES[@]}; i++)); do check_one_disk "${DEVICES[$i]}" "osd disk"; done
    for ((i = have; i < C_osd && i < ${#DB_DEVICES[@]}; i++)); do
      [[ ${DB_DEVICES[$i]} == - ]] && continue
      check_one_disk "${DB_DEVICES[$i]}" "db disk"
    done
  fi
  # OSDs on image files: fine for dev, not for comparable or production numbers.
  nfile=$((C_osd - ${#DEVICES[@]}))
  ((nfile < 0)) && nfile=0
  if ((nfile > 0)); then
    if strict; then
      chk FAIL "osd storage" "$nfile of $C_osd OSDs would use image files" "list one disk per OSD in osd_devices, or use --profile dev"
    else
      chk PASS "osd storage" "$nfile OSDs on $C_osd_size image files"
      check_file_space $((C_osd - have - ${#DEVICES[@]}))
    fi
  elif ((C_osd > 0)); then
    chk PASS "osd storage" "$C_osd OSDs on disks"
  fi

  # Memory: OSDs use osd_memory_target each (Ceph default 4G), other daemons ~1G.
  local per total_kb need
  per=$(numfmt --from=iec "${C_osd_memory_target:-4G}" 2>/dev/null || echo 4294967296)
  need=$((C_osd * per + (C_mon + C_mgr + C_rgw) * 1073741824))
  total_kb=$(awk '/^MemTotal:/{print $2}' /proc/meminfo)
  if ((need > total_kb * 1024)); then
    chk WARN "memory" "daemons may want $(numfmt --to=iec "$need"), machine has $(numfmt --to=iec $((total_kb * 1024)))" "lower osd_memory_target, or run fewer OSDs"
  else
    chk PASS "memory" "need ~$(numfmt --to=iec "$need") of $(numfmt --to=iec $((total_kb * 1024)))"
  fi

  # Clocks: monitors on different hosts need them within 0.05s.
  if [[ -n $NODE ]]; then
    local sync
    sync=$(timedatectl show -p NTPSynchronized --value 2>/dev/null || true)
    case $sync in
      yes) chk PASS "clock" "synchronised (NTP)" ;;
      no)  chk "$(sev)" "clock" "not synchronised; monitors need clocks within 0.05s" "sudo systemctl enable --now chronyd" ;;
      *)   chk WARN "clock" "cannot check (no timedatectl)" "make sure NTP (chrony) is running" ;;
    esac
  fi

  if [[ $PROFILE == benchmark ]]; then
    local gov
    gov=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null || true)
    if [[ -z $gov || $gov == performance ]]; then
      chk PASS "cpu governor" "${gov:-not set (no cpufreq)}"
    else
      chk WARN "cpu governor" "'$gov': clock speed changes make results jump" "sudo cpupower frequency-set -g performance"
    fi
  fi
  if [[ -n $DEBUG ]] && strict; then
    chk FAIL "debug logging" "DEBUG=$DEBUG slows Ceph down" "unset DEBUG, or use --profile dev"
  fi

  # Other hosts answer (ICMP may be blocked, so only a warning).
  if [[ -n $C_node_peers ]]; then
    local peer unreachable=()
    for peer in ${C_node_peers//,/ }; do
      ping -c1 -W2 "$peer" >/dev/null 2>&1 || unreachable+=("$peer")
    done
    if ((${#unreachable[@]})); then
      chk WARN "network" "no ping reply from ${unreachable[*]}" "check routing/firewall between hosts (ICMP may just be blocked)"
    else
      chk PASS "network" "other hosts reachable"
    fi
  fi

  # Firewall (other hosts must reach this one; loopback is never filtered).
  if [[ -n $NODE && $C_host_ip != 127.* ]]; then
    if ! systemctl is-active -q firewalld 2>/dev/null; then
      chk PASS "firewall" "firewalld not running"
    elif ((EUID != 0)); then
      chk WARN "firewall" "firewalld is running; cannot check its ports without root" "open: $(needed_ports | paste -sd, -)"
    else
      local closed=() q svc
      while read -r q svc; do
        firewall-cmd -q --query-port="$q/tcp" 2>/dev/null && continue
        [[ -n $svc ]] && firewall-cmd -q --query-service="$svc" 2>/dev/null && continue
        closed+=("$q")
      done < <(needed_ports)
      if ((${#closed[@]})); then
        chk "$(sev)" "firewall" "closed: ${closed[*]}" "sudo firewall-cmd --permanent $(printf -- '--add-port=%s/tcp ' "${closed[@]}")&& sudo firewall-cmd --reload"
      else
        chk PASS "firewall" "Ceph ports open"
      fi
    fi
  fi
}

# Ports other hosts and clients need on this host: "<port or range> [firewalld service]".
needed_ports() {
  local i
  if ((C_mon > 0)); then echo "$C_mon_port ceph-mon"; echo "$C_mon_v1_port ceph-mon"; fi
  if ((C_osd + C_mgr > 0)); then echo "6800-7300 ceph"; fi
  for ((i = 0; i < C_rgw; i++)); do echo "$((C_rgw_port + i))"; done
  # bench s3 across hosts: the coordinator reaches each host's warp client.
  if [[ -n $NODE && $PROFILE == benchmark ]] && ((C_rgw > 0)); then echo "7761 warp-client"; fi
  true
}

# Checks for the cluster as a whole. <mons> <mgrs> <osds> <rgws> <hosts> <domains>
run_layout_checks() {
  local mons=$1 mgrs=$2 osds=$3 rgws=$4 hosts=$5 domains=$6 size
  size=$(pool_size)
  if [[ $PROFILE == production ]] && ((hosts < 3)); then
    chk FAIL "hosts" "$hosts; production needs 3+ so each copy of the data is on its own machine" "set hosts = ... (multi-host), or use --profile dev/benchmark"
  else
    chk PASS "hosts" "$hosts"
  fi
  if [[ $PROFILE == production ]] && ((mons < 3 || mons % 2 == 0)); then
    chk FAIL "monitors" "$mons; production needs an odd number, 3 or more" "MON=3 (one per host)"
  elif ((mons % 2 == 0)); then
    chk WARN "monitors" "$mons is even: an odd number survives the same failures with fewer MONs"
  else
    chk PASS "monitors" "$mons"
  fi
  if ((mgrs == 0)); then
    chk "$( [[ $PROFILE == production ]] && echo FAIL || echo WARN)" "managers" "none: status, health detail and the dashboard need one" "MGR=1 or more"
  elif [[ $PROFILE == production ]] && ((mgrs < 2)); then
    chk WARN "managers" "1: no standby if it fails" "MGR=2 or more"
  else
    chk PASS "managers" "$mgrs"
  fi
  if ((rgws > 0 && osds == 0)); then
    chk FAIL "rgw" "RGW needs at least one OSD" "OSD=1 or more"
  fi
  if ((osds > 0 && size > domains)); then
    chk "$(sev)" "pool size" "$size copies but only $domains $( [[ -n ${C_hosts}${NODE} ]] && echo hosts || echo OSDs) to put them on: PGs never become clean" "add OSDs/hosts, or lower pool_size"
  elif [[ $PROFILE == production ]] && ((size < 3)); then
    chk WARN "pool size" "$size; Ceph's default and production practice is 3" "pool_size = 3"
  else
    chk PASS "pool size" "$size ($(( size > 1 ? size - size / 2 : 1 )) needed to keep writing)"
  fi
}

# print_checks [host-prefix]: print every line; sets CHK_FAILS and CHK_WARNS.
print_checks() {
  local i sym col
  CHK_FAILS=0 CHK_WARNS=0
  for i in "${!CHK_ST[@]}"; do
    case ${CHK_ST[$i]} in
      PASS) sym=✔ col=$C_GRN ;;
      WARN) sym=⚠ col=$C_YLW; CHK_WARNS=$((CHK_WARNS + 1)) ;;
      FAIL) sym=✘ col=$C_RED; CHK_FAILS=$((CHK_FAILS + 1)) ;;
    esac
    if [[ ${1:-} == problems && ${CHK_ST[$i]} == PASS ]]; then continue; fi
    printf '  %s%s%s %-28s %s\n' "$col" "$sym" "$C_RST" "${CHK_NM[$i]}" "${CHK_DT[$i]}"
    if [[ ${CHK_ST[$i]} != PASS && -n ${CHK_FX[$i]} ]]; then
      printf '    %sfix: %s%s\n' "$C_DIM" "${CHK_FX[$i]}" "$C_RST"
    fi
  done
}

single_host_checks() {
  CHK_ST=() CHK_NM=() CHK_DT=() CHK_FX=()
  run_host_checks
  local domains=$C_osd
  run_layout_checks "$C_mon" "$C_mgr" "$C_osd" "$C_rgw" 1 "$domains"
}

cmd_check() {
  check_inputs
  [[ -n $(state_get fsid) ]] && keep_existing_counts
  printf '%sPre-flight check%s: profile %s, 1 host, %s MON, %s MGR, %s OSD, %s RGW\n' \
    "$C_BLD" "$C_RST" "$PROFILE" "$C_mon" "$C_mgr" "$C_osd" "$C_rgw"
  single_host_checks
  print_checks
  echo
  local passed=$((${#CHK_ST[@]} - CHK_FAILS - CHK_WARNS))
  if ((CHK_FAILS)); then
    printf '%s✘ %s failed%s, %s warnings, %s passed\n' "$C_RED" "$CHK_FAILS" "$C_RST" "$CHK_WARNS" "$passed"
    exit "$EX_PREFLIGHT"
  fi
  printf '%s✔ ready%s: %s passed, %s warnings\n' "$C_GRN" "$C_RST" "$passed" "$CHK_WARNS"
}

# ------------------------------------------------------------ ceph.conf ---

write_ceph_conf() {
  local names=() n i mon_host=''
  if [[ -n $NODE ]]; then
    # Multi-host: every MON of the cluster, as given by the controller.
    local kv
    while read -r kv; do mon_host+=${mon_host:+,}${kv#*=}; done < <(tr ';' '\n' <<<"$C_node_mon_map" | grep .)
  else
    # Monitors that exist plus the ones being created now, in index order.
    for ((i = 0; i < 9; i++)); do
      n=$(mon_name "$i")
      if ((i < C_mon)) || [[ -f $DATA_DIR/mon/ceph-$n/done ]]; then
        names+=("$n")
        mon_host+=${mon_host:+,}$(mon_addrv "$i")
      fi
    done
  fi
  local size
  size=$(pool_size)
  {
    echo "# Generated by localceph.sh. Rewritten on every 'up'."
    echo "[global]"
    echo "fsid = $FSID"
    echo "mon_host = $mon_host"
    echo "public_network = $C_public_network"
    echo "auth_cluster_required = cephx"
    echo "auth_service_required = cephx"
    echo "auth_client_required = cephx"
    echo "auth_allow_insecure_global_id_reclaim = false"
    [[ -n $C_cluster_network ]] && echo "cluster_network = $C_cluster_network"
    # One host: spread replicas over OSDs, not hosts.
    [[ -z $NODE ]] && echo "osd_crush_chooseleaf_type = 0"
    echo "# profile: $PROFILE"
    if [[ $PROFILE == production ]]; then
      # Ceph defaults: pool size 3 (min_size 2), pool deletion off, normal warnings.
      ((size == 3)) || echo "osd_pool_default_size = $size"
    else
      echo "osd_pool_default_size = $size"
      echo "mon_allow_pool_delete = true"
      if ((size == 1)); then
        echo "mon_allow_pool_size_one = true"
        echo "mon_warn_on_pool_no_redundancy = false"
      fi
    fi
    if [[ $PROFILE == dev ]]; then
      echo "mon_max_pg_per_osd = 1000"
      echo "mon_data_avail_warn = 10"
      # RGW frees deleted S3 data only after 2h by default (garbage
      # collection), so rewriting test data fills small OSDs. Free it
      # after 5 minutes instead.
      echo "rgw_gc_obj_min_wait = 300"
      echo "rgw_gc_processor_period = 300"
    fi
    echo
    local kv
    while read -r kv; do
      echo "${kv%%=*} = ${kv#*=}"
    done < <(split_list "$C_ceph_options" | grep -vx -- - || true)
    echo
    echo "[osd]"
    echo "osd_objectstore = bluestore"
    if [[ -n $C_osd_memory_target ]]; then
      echo "osd_memory_target = $(numfmt --from=iec "${C_osd_memory_target^^}")"
    fi
  } >"$DATA_DIR/etc/ceph.conf"
}

# ------------------------------------------------------------- daemons ---

bootstrap_cluster() {
  FSID=$(new_uuid)
  state_set fsid "$FSID"
  state_set image "$IMAGE"
  state_set created "$(date -Is)"
  write_ceph_conf
  run ctool ceph-authtool --create-keyring /etc/ceph/ceph.mon.keyring --gen-key -n mon. --cap mon 'allow *'
  run ctool ceph-authtool --create-keyring /etc/ceph/ceph.client.admin.keyring --gen-key -n client.admin \
    --cap mon 'allow *' --cap osd 'allow *' --cap mds 'allow *' --cap mgr 'allow *'
  run ctool ceph-authtool /etc/ceph/ceph.mon.keyring --import-keyring /etc/ceph/ceph.client.admin.keyring
  local args=() i
  for ((i = 0; i < C_mon; i++)); do args+=(--addv "$(mon_name "$i")" "$(mon_addrv "$i")"); done
  run ctool monmaptool --create --fsid "$FSID" "${args[@]}" /etc/ceph/monmap
  chmod 600 "$DATA_DIR/etc/ceph.client.admin.keyring" "$DATA_DIR/etc/ceph.mon.keyring" 2>/dev/null || true
}

create_mon() { # <index> <new-cluster: 0|1>
  local i=$1 fresh=$2 n
  n=$(mon_name "$i")
  local dir=$DATA_DIR/mon/ceph-$n
  if [[ ! -f $dir/done ]]; then
    rm -rf "$dir"; mkdir -p "$dir"
    if ((fresh)); then
      run ctool ceph-mon --mkfs -i "$n" --monmap /etc/ceph/monmap --keyring /etc/ceph/ceph.mon.keyring
    else
      # Join a running cluster: fetch its current map and mon key.
      run ceph_cmd mon getmap -o "/etc/ceph/monmap.$n"
      run ceph_cmd auth get mon. -o "/etc/ceph/mon.keyring.$n"
      run ctool ceph-mon --mkfs -i "$n" --monmap "/etc/ceph/monmap.$n" --keyring "/etc/ceph/mon.keyring.$n"
      rm -f "$DATA_DIR/etc/monmap.$n" "$DATA_DIR/etc/mon.keyring.$n"
    fi
    touch "$dir/done"
  fi
  start_daemon "mon.$n" mon ceph-mon -i "$n" --public-addrv "$(mon_addrv "$i")"
}

quorum_size() {
  local q
  q=$(ceph_cmd quorum_status -f json 2>/dev/null | grep -o '"quorum_names":\[[^]]*\]') || { echo 0; return; }
  q=${q#*[}
  q=${q%]}
  [[ -n $q ]] || { echo 0; return; }
  tr ',' '\n' <<<"$q" | grep -c .
}
quorum_is() { [[ $(quorum_size) -ge $1 ]]; }

create_mgr() { # <index>
  local n
  n=$(mon_name "$1")
  local dir=$DATA_DIR/mgr/ceph-$n
  if [[ ! -f $dir/done ]]; then
    mkdir -p "$dir"
    run ceph_cmd auth get-or-create "mgr.$n" mon 'allow profile mgr' osd 'allow *' mds 'allow *' \
      -o "/var/lib/ceph/mgr/ceph-$n/keyring"
    touch "$dir/done"
  fi
  start_daemon "mgr.$n" mgr ceph-mgr -i "$n"
}

mgr_available() { ceph_cmd mgr stat -f json 2>/dev/null | grep -q '"available": *true'; }

create_osd() { # <index>
  local idx=$1 dev=${DEVICES[$1]:-} uuid key id
  uuid=$(new_uuid)
  key=$(ctool ceph-authtool --gen-print-key 2>>"$LOG")
  id=$(printf '{"cephx_secret": "%s"}' "$key" | ceph_cmd osd new "$uuid" -i - 2>>"$LOG")
  is_num "$id" || die "Could not register a new OSD (got: '$id')."
  log "osd index $idx -> osd.$id (${dev:-file})"
  local dir=$DATA_DIR/osd/ceph-$id
  rm -rf "$dir"; mkdir -p "$dir"
  printf '[osd.%s]\n\tkey = %s\n' "$id" "$key" >"$dir/keyring"
  local mkfs=(ceph-osd -i "$id" --mkfs --osd-uuid "$uuid" --osd-objectstore bluestore
              --keyring "/var/lib/ceph/osd/ceph-$id/keyring")
  echo "$idx" >"$dir/localceph-index"
  if [[ -n $dev ]]; then
    ln -s "$dev" "$dir/block"
    echo "$dev" >"$dir/localceph-device"
    local db=${DB_DEVICES[$idx]:-}
    if [[ -n $db && $db != - ]]; then
      mkfs+=(--bluestore-block-db-path="$db")
      echo "$db" >"$dir/localceph-db-device"
    fi
  else
    mkfs+=(--bluestore-block-create=true --bluestore-block-size="$OSD_SIZE_BYTES")
  fi
  if ! run ctool "${mkfs[@]}"; then
    run ceph_cmd osd purge "$id" --yes-i-really-mean-it || true
    rm -rf "$dir"
    die "Creating osd.$id failed." "see $LOG"
  fi
  touch "$dir/done"
}

# Image-file OSDs on an SSD. Ceph cannot see the disk under a file and
# takes it for a hard disk: 1 op shard instead of 8, mClock sized for 315
# IOPS and 150 MiB/s, HDD cache and write settings, device class hdd. On an
# NVMe, an S3-write-heavy workload (LMCache) took 1.8x as long. When the
# filesystem under the data directory is on an SSD, say so
# (bluestore_debug_enforce_settings is how Ceph lets you override what it
# detects; real-disk OSDs are detected right).
data_on_ssd() {
  local src rota
  src=$(df --output=source "$DATA_DIR/osd" 2>/dev/null | tail -n 1)
  [[ $src == /dev/* ]] || return 1
  rota=$(lsblk -ndo ROTA "$src" 2>/dev/null | head -n 1 | tr -d ' ')
  [[ $rota == 0 ]]
}
ssd_tag() { if data_on_ssd; then echo ' ssd'; fi; } # for the up summary

# Before an OSD starts: SSD settings if it is an image file on an SSD.
tune_file_osd() { # <id>
  local id=$1
  [[ -f $DATA_DIR/osd/ceph-$id/localceph-device ]] && return 0
  data_on_ssd || return 0
  [[ $(ceph_cmd config get "osd.$id" bluestore_debug_enforce_settings </dev/null 2>>"$LOG") == ssd ]] && return 0
  run ceph_cmd config set "osd.$id" bluestore_debug_enforce_settings ssd </dev/null || return 0
  if [[ $(container_state "osd.$id") == running ]]; then
    warn "osd.$id is on an SSD: restart it to use SSD settings (./localceph.sh restart osd.$id)"
  fi
}

# After OSDs are up: device class ssd for the OSDs tuned above (Ceph gives
# an OSD its class on the first start, from what it detected then).
set_ssd_classes() {
  local id cls
  for id in $(ceph_cmd osd ls </dev/null 2>>"$LOG"); do
    [[ $(ceph_cmd config get "osd.$id" bluestore_debug_enforce_settings </dev/null 2>>"$LOG") == ssd ]] || continue
    cls=$(ceph_cmd osd crush get-device-class "osd.$id" </dev/null 2>>"$LOG" || true)
    [[ $cls == ssd ]] && continue
    [[ -n $cls ]] && run ceph_cmd osd crush rm-device-class "osd.$id" </dev/null
    run ceph_cmd osd crush set-device-class ssd "osd.$id" </dev/null || true
  done
}

osds_up() { ceph_cmd osd stat -f json 2>/dev/null | grep -q "\"num_up_osds\": *$1[,}]"; }

# Does the running release know this config option? (Options come and go
# between releases; setting an unknown one fails with EINVAL.)
ceph_has_option() { ceph_cmd config help "$1" </dev/null >/dev/null 2>&1; }

create_rgw() { # <index>
  local i=$1 r
  r=$(rgw_id "$i")
  local dir=$DATA_DIR/rgw/ceph-rgw.$r
  if [[ ! -f $dir/done ]]; then
    mkdir -p "$dir"
    run ceph_cmd auth get-or-create "client.rgw.$r" mon 'allow rw' osd 'allow rwx' mgr 'allow rw' \
      -o "/var/lib/ceph/radosgw/ceph-rgw.$r/keyring"
    touch "$dir/done"
  fi
  # The listen address and the DNS name are fixed when the container is
  # made: if rgw_bind or rgw_dns_name changed, make it again (RGW keeps no
  # data of its own).
  local want="endpoint=$(rgw_listen_ip):$((C_rgw_port + i))" c args dns=()
  [[ -n $C_rgw_dns_name ]] && dns=(--rgw-dns-name "$C_rgw_dns_name")
  c=$(cname "rgw.$r")
  if [[ $(container_state "rgw.$r") != absent ]]; then
    args=$(rt inspect -f '{{range .Args}}{{.}} {{end}}' "$c" 2>/dev/null || true)
    local dns_now=''
    if [[ $args =~ --rgw-dns-name\ ([^ ]+) ]]; then dns_now=${BASH_REMATCH[1]}; fi
    if [[ $args != *"$want"* ]]; then
      log "rgw.$r: listen address changed to ${want#endpoint=}, recreating its container"
      run rt rm -f "$c"
    elif [[ $dns_now != "$C_rgw_dns_name" ]]; then
      log "rgw.$r: rgw_dns_name changed to '${C_rgw_dns_name}', recreating its container"
      run rt rm -f "$c"
    fi
  fi
  start_daemon "rgw.$r" rgw radosgw -n "client.rgw.$r" \
    --keyring "/var/lib/ceph/radosgw/ceph-rgw.$r/keyring" \
    --rgw-frontends "beast $want" "${dns[@]}"
}

# Where RGW listens (rgw_bind, else host_ip), and an address to reach it at.
rgw_listen_ip() { echo "${C_rgw_bind:-$C_host_ip}"; }
rgw_reach_ip() { local b=${C_rgw_bind:-$C_host_ip}; [[ $b == 0.0.0.0 ]] && b=$C_host_ip; echo "$b"; }
rgw_ready() { curl -fsS -o /dev/null --max-time 5 "http://${2:-$(rgw_reach_ip)}:$1/"; } # <port> [ip]

ensure_s3_user() {
  [[ -n $(state_get s3_access_key) ]] && return 0
  local ak sk
  ak=$(random_str 20 'A-Z0-9')
  sk=$(random_str 40 'A-Za-z0-9')
  log "+ radosgw-admin user create --uid=$C_s3_user (keys not logged)"
  rgwadmin_cmd user create --uid="$C_s3_user" --display-name="localceph S3 user" \
    --access-key="$ak" --secret="$sk" >/dev/null 2>>"$LOG"
  state_set s3_user "$C_s3_user"
  state_set s3_access_key "$ak"
  state_set s3_secret_key "$sk"
}

# RGW's bucket data pool. Left to RGW, it is created with 1 PG, and the
# autoscaler does not grow it on a small cluster: every object then lands on
# one OSD, which is slow and fills that OSD while the others stay empty.
# Make it first with ~50 PGs per OSD (per copy), a power of two in 8..256.
# The autoscaler stays on; it keeps an explicit pg_num.
RGW_DATA_POOL=default.rgw.buckets.data
rgw_data_pg_num() {
  local osds size target pg=8
  osds=$(ceph_cmd osd ls 2>>"$LOG" | grep -c . || true)
  ((osds < 1)) && osds=1
  size=$(pool_size)
  target=$((osds * 50 / size))
  while ((pg * 2 <= target && pg < 256)); do pg=$((pg * 2)); done
  echo "$pg"
}

ensure_rgw_data_pool() {
  local pg cur
  pg=$(rgw_data_pg_num)
  if ! ceph_cmd osd pool ls 2>>"$LOG" | grep -qx "$RGW_DATA_POOL"; then
    run ceph_cmd osd pool create "$RGW_DATA_POOL" "$pg" "$pg"
    run ceph_cmd osd pool application enable "$RGW_DATA_POOL" rgw
    return
  fi
  # Clusters made before this fix: raise a 1-PG pool (an online PG split).
  cur=$({ ceph_cmd osd pool get "$RGW_DATA_POOL" pg_num -f json 2>>"$LOG" || true; } |
    sed -n 's/.*"pg_num": *\([0-9]*\).*/\1/p')
  if [[ $cur == 1 ]]; then
    log "$RGW_DATA_POOL has 1 PG: raising it to $pg"
    run ceph_cmd osd pool set "$RGW_DATA_POOL" pg_num "$pg" || true
  fi
}

pool_list() { # name:app per line
  local IFS=,
  local p
  for p in $C_pools; do
    p=${p//[[:space:]]/}
    if [[ -n $p ]]; then echo "$p"; fi
  done
}

create_pools() {
  local existing spec name app made=()
  existing=$(ceph_cmd osd pool ls 2>>"$LOG")
  while read -r spec; do
    name=${spec%%:*}
    app=''
    [[ $spec == *:* ]] && app=${spec#*:}
    if ! grep -qx "$name" <<<"$existing"; then
      run ceph_cmd osd pool create "$name"
      case $app in
        rbd) run tool_cmd rbd pool init "$name" ;;
        '')  ;;
        *)   run ceph_cmd osd pool application enable "$name" "$app" ;;
      esac
    fi
    made+=("$name${app:+ ($app)}")
  done < <(pool_list)
  (IFS=,; echo "${made[*]}" | sed 's/,/, /g')
}

# Run any ceph tool (rbd, rados, ...) inside a running monitor container.
tool_cmd() {
  local m
  m=$(running_mon)
  if [[ -z $m && -n $NODE ]]; then local p=$1; shift; ctool "$p" "$@"; return; fi
  [[ -n $m ]] || DIE_CODE=$EX_DOWN die "No monitor is running." "./localceph.sh up"
  rt exec -i "$m" "$@"
}

# ------------------------------------------------------------- health ---

# Prints HEALTH_OK / HEALTH_WARN / HEALTH_ERR, or NOT_RUNNING.
current_health() {
  if [[ -z $NODE && -z $(running_mon) ]]; then echo NOT_RUNNING; return; fi
  local h
  h=$(ceph_cmd health 2>/dev/null) || h=NOT_RUNNING
  echo "${h%% *}"
}

health_exit_code() {
  case $1 in
    HEALTH_OK)   echo "$EX_OK" ;;
    HEALTH_WARN) echo "$EX_WARN" ;;
    HEALTH_ERR)  echo "$EX_HEALTH_ERR" ;;
    *)           echo "$EX_DOWN" ;;
  esac
}

# wait_healthy <seconds>: returns 0 once HEALTH_OK, 1 on timeout.
wait_healthy() {
  local end=$((SECONDS + $1))
  while :; do
    [[ $(current_health) == HEALTH_OK ]] && return 0
    ((SECONDS < end)) || return 1
    sleep 3
  done
}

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
  other_cluster_check
  check_inputs
  ((FRESH)) || keep_existing_counts
  mapfile -t DEVICES < <(osd_devices)
  STEPS=$((4 + (C_osd > 0) + (C_rgw > 0) + ($(pool_list | count_lines) > 0)))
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
    for ((i = 0; i < C_rgw; i++)); do create_rgw "$i"; done
    for ((i = 0; i < C_rgw; i++)); do
      wait_until 300 "rgw.$i on port $((C_rgw_port + i))" rgw_ready $((C_rgw_port + i))
    done
    ensure_s3_user
    local ports=$C_rgw_port
    ((C_rgw > 1)) && ports+="-$((C_rgw_port + C_rgw - 1))"
    step_ok "port $ports"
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
    local ep="http://$(rgw_reach_ip):$C_rgw_port"
    ((MULTI)) && ep=$(rgw_endpoints | head -n 1)
    if [[ -n $ak ]] && { ((MULTI)) || [[ -n $(our_containers rgw) ]]; } && [[ -n $ep ]]; then
      echo "export AWS_ACCESS_KEY_ID=$ak"
      echo "export AWS_SECRET_ACCESS_KEY=$sk"
      echo "export AWS_ENDPOINT_URL=$ep"
      echo "export AWS_DEFAULT_REGION=default"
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
    for ((i = 0; i < n; i++)); do eps+=("http://$(rgw_reach_ip):$((C_rgw_port + i))"); done
  fi
  if ((${#eps[@]} > 0)) && [[ -n $ak ]]; then
    local e
    for e in "${eps[@]}"; do
      printf '  %-12s: %s\n' "S3 endpoint" "$e"
    done
    if [[ $C_rgw_bind == 0.0.0.0 ]]; then
      local lan
      lan=$(hostname -I 2>/dev/null | awk '{print $1}')
      printf '  %-12s: %s\n' "From network" "S3 listens on every address${lan:+ (e.g. http://$lan:$C_rgw_port)}; open the port in the firewall if needed"
    fi
    if [[ -n $C_rgw_dns_name ]]; then
      printf '  %-12s: %s\n' "Bucket URLs" "http://<bucket>.$C_rgw_dns_name:$C_rgw_port (virtual-hosted style)"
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

# ---------------------------------------------------------------- JSON ---

json_str() {
  local s=$1
  s=${s//\\/\\\\}; s=${s//\"/\\\"}; s=${s//$'\n'/\\n}; s=${s//$'\t'/\\t}; s=${s//$'\r'/}
  printf '"%s"' "$s"
}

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
      rgws+=("$(json_str "http://$(rgw_reach_ip):$((C_rgw_port + ${c##*.}))")")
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

# --------------------------------------------------- daemon control (QA) ---

# Expand arguments to daemon names: osd.1, mon.b, a type (osd) or 'all'.
resolve_daemons() {
  local a found
  (($# > 0)) || usage_err "Which daemon?" "e.g. osd.1, mon.b, rgw.0, a type like 'osd', or 'all' (see: $0 status)"
  for a in "$@"; do
    a=${a#"$PREFIX"-}
    case $a in
      all) found=$(our_containers) ;;
      mon|mgr|osd|rgw) found=$(our_containers "$a") ;;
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
      for ((i = 0; i < C_rgw; i++)); do create_rgw "$i"; done
      for ((i = 0; i < C_rgw; i++)); do
        wait_until 300 "rgw.$(rgw_id "$i") on $C_host_ip:$((C_rgw_port + i))" rgw_ready $((C_rgw_port + i))
      done
      echo "$C_rgw" ;;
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
      mapfile -t pools < <(ceph_cmd osd pool ls 2>>"$LOG" </dev/null)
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
    ssd-classes)
      set_ssd_classes; echo ok ;;
    ceph)
      ceph_cmd "$@" ;;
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
      for t in rgw osd mgr mon; do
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

# ------------------------------------------------- multi-host: controller ---
#
# The controller is wherever you run localceph.sh with 'hosts' set. It needs
# only bash and ssh: every Ceph step runs on the hosts, through _node.

HOST_NAMES=() HOST_ADDRS=()
declare -A HN_MON=() HN_MGR=() HN_OSD=() HN_RGW=()

parse_hosts() {
  local item name addr i=0
  HOST_NAMES=() HOST_ADDRS=()
  while read -r item; do
    [[ $item == - ]] && continue
    if [[ $item == *=* ]]; then name=${item%%=*} addr=${item#*=}; else name=node$((i + 1)) addr=$item; fi
    [[ $name =~ ^[a-z][a-z0-9-]{0,30}$ ]] || usage_err "Host name '$name' is not valid." "use lowercase letters, digits and '-', e.g. hosts = node1=192.168.1.11"
    [[ " ${HOST_NAMES[*]} " != *" $name "* ]] || usage_err "Host name '$name' appears twice in hosts."
    [[ " ${HOST_ADDRS[*]} " != *" $addr "* ]] || usage_err "Address '$addr' appears twice in hosts."
    HOST_NAMES+=("$name") HOST_ADDRS+=("$addr")
    i=$((i + 1))
  done < <(split_list "$C_hosts")
  ((${#HOST_NAMES[@]} > 0)) || usage_err "hosts is empty."
  # Daemons per host: per_host, then <host>.<key>, then MON/MGR/OSD/RGW (per host).
  local -A ph=([mon]=1 [mgr]=1 [osd]=1 [rgw]=0)
  local kv k
  for kv in $C_per_host; do
    k=${kv%%=*}
    [[ $k == @(mon|mgr|osd|rgw) && ${kv#*=} =~ ^[0-9]+$ ]] || usage_err "per_host: '$kv' is not valid." "e.g. per_host = mon=1 mgr=1 osd=4 rgw=1"
    ph[$k]=${kv#*=}
  done
  [[ -n ${MON:-} ]] && ph[mon]=$MON
  [[ -n ${MGR:-} ]] && ph[mgr]=$MGR
  [[ -n ${OSD:-} ]] && ph[osd]=$OSD
  [[ -n ${RGW:-} ]] && ph[rgw]=$RGW
  for name in "${HOST_NAMES[@]}"; do
    HN_MON[$name]=${NODE_OVR[$name.mon]:-${ph[mon]}}
    HN_MGR[$name]=${NODE_OVR[$name.mgr]:-${ph[mgr]}}
    HN_OSD[$name]=${NODE_OVR[$name.osd]:-${ph[osd]}}
    HN_RGW[$name]=${NODE_OVR[$name.rgw]:-${ph[rgw]}}
    for k in MON MGR OSD RGW; do
      local -n ref="HN_$k"
      is_num "${ref[$name]}" || usage_err "$name: ${k,,} count '${ref[$name]}' is not a number."
    done
    ((HN_MON[$name] <= 1)) || usage_err "$name: at most 1 MON per host in multi-host mode."
    ((HN_MGR[$name] <= 1)) || usage_err "$name: at most 1 MGR per host in multi-host mode."
  done
  host_totals
  ((TOT_MON > 0)) || usage_err "No host runs a MON." "per_host = mon=1 ..."
  # Default public network: exactly the hosts' addresses.
  # (Simulated hosts on loopback: 127.0.0.0/8, the network lo actually has.)
  if [[ $C_public_network == "$C_host_ip/32" ]]; then
    if [[ ${HOST_ADDRS[0]} == 127.* ]]; then
      C_public_network=127.0.0.0/8
    else
      C_public_network=$(printf '%s/32,' "${HOST_ADDRS[@]}"); C_public_network=${C_public_network%,}
    fi
  fi
}

# Totals over HOST_NAMES, and M0: monitors are reached through the first
# host that runs one.
host_totals() {
  local name i
  TOT_MON=0 TOT_MGR=0 TOT_OSD=0 TOT_RGW=0 OSD_HOSTS=0 M0=0
  for name in "${HOST_NAMES[@]}"; do
    TOT_MON=$((TOT_MON + HN_MON[$name])) TOT_MGR=$((TOT_MGR + HN_MGR[$name]))
    TOT_OSD=$((TOT_OSD + HN_OSD[$name])) TOT_RGW=$((TOT_RGW + HN_RGW[$name]))
    ((HN_OSD[$name] > 0)) && OSD_HOSTS=$((OSD_HOSTS + 1))
  done
  POOL_DOMAINS=$OSD_HOSTS
  for i in "${!HOST_NAMES[@]}"; do
    if ((HN_MON[${HOST_NAMES[$i]}] > 0)); then M0=$i; break; fi
  done
}

mon_map() {
  local i name out=''
  for i in "${!HOST_NAMES[@]}"; do
    name=${HOST_NAMES[$i]}
    ((HN_MON[$name] > 0)) || continue
    out+="$name=[v2:${HOST_ADDRS[$i]}:$C_mon_port,v1:${HOST_ADDRS[$i]}:$C_mon_v1_port];"
  done
  echo "${out%;}"
}

ssh_user() { echo "${C_ssh_user:-$(id -un)}"; }
is_local_addr() {
  [[ ${LOCALCEPH_FORCE_SSH:-0} == 1 ]] && return 1
  [[ $1 == 127.* || $1 == localhost ]] && return 0
  ip -o addr show 2>/dev/null | grep -q " inet $1/"
}
sudo_prefix() { # <index>
  local user
  if is_local_addr "${HOST_ADDRS[$1]}"; then user=$(id -un); else user=$(ssh_user); fi
  case ${C_ssh_sudo,,} in
    true|yes|1) echo "sudo -n" ;;
    false|no|0) echo "" ;;
    *)          [[ $user == root ]] && echo "" || echo "sudo -n" ;;
  esac
}

# node_sh <index> <shell command>: run on a host (stdin/stdout pass through).
node_sh() {
  local i=$1 cmd=$2 addr=${HOST_ADDRS[$1]}
  if is_local_addr "$addr"; then
    bash -c "$cmd"
  else
    local sshc
    read -ra sshc <<<"$C_ssh_command"
    "${sshc[@]}" -o BatchMode=yes -o ConnectTimeout=10 -o ControlMaster=auto \
      -o "ControlPath=$SSH_CTL/%C" -o ControlPersist=120 "$(ssh_user)@$addr" "$cmd"
  fi
}

# node_run <index> <_node action> [args...]
node_run() {
  local i=$1; shift
  local name=${HOST_NAMES[$i]} su
  su=$(sudo_prefix "$i")
  node_sh "$i" "$su env -u MON -u MGR -u OSD -u RGW -u PROFILE -u LAYOUT -u VERSION -u IMAGE -u DATA_DIR -u HOSTS -u RUNTIME \
CONFIG=\$HOME/.localceph/$name.conf FORCE=$FORCE DEBUG=${DEBUG:-} IGNORE_CHECKS=$IGNORE_CHECKS \
bash \$HOME/.localceph/localceph.sh _node $(printf '%q ' "$@")"
}

node_conf() { # <index>
  local i=$1 name=${HOST_NAMES[$1]} k v peers=()
  local j
  for j in "${!HOST_ADDRS[@]}"; do ((j == i)) || peers+=("${HOST_ADDRS[$j]}"); done
  echo "# Written by the localceph controller for host $name. Do not edit."
  echo "profile = $PROFILE"
  echo "node_name = $name"
  echo "host_ip = ${HOST_ADDRS[$i]}"
  echo "node_mon_map = $(mon_map)"
  echo "node_fsid = $FSID"
  echo "node_image = $IMAGE"
  echo "node_hosts = ${#HOST_NAMES[@]}"
  echo "node_domains = $OSD_HOSTS"
  echo "node_peers = $(IFS=,; echo "${peers[*]}")"
  echo "mon = ${HN_MON[$name]}"
  echo "mgr = ${HN_MGR[$name]}"
  echo "osd = ${HN_OSD[$name]}"
  echo "rgw = ${HN_RGW[$name]}"
  for k in osd_devices osd_db_devices osd_cpus; do
    v=${NODE_OVR[$name.$k]-}
    [[ -n ${NODE_OVR[$name.$k]+x} ]] || { local var=C_$k; v=${!var}; }
    echo "$k = $v"
  done
  if [[ -n ${NODE_OVR[$name.data_dir]:-} ]]; then echo "data_dir = ${NODE_OVR[$name.data_dir]}"
  elif ((DATA_DIR_EXPLICIT)); then echo "data_dir = $C_data_dir"; fi
  for k in runtime osd_size osd_memory_target pool_size public_network cluster_network \
           mon_port mon_v1_port rgw_port rgw_bind rgw_dns_name s3_user ceph_options pools; do
    local var=C_$k
    echo "$k = ${!var}"
  done
}

# Copy the script and each host's config to every host (in parallel).
push_nodes() {
  local i
  mkdir -p "$DATA_DIR/nodes"
  for i in "${!HOST_NAMES[@]}"; do node_conf "$i" >"$DATA_DIR/nodes/${HOST_NAMES[$i]}.conf"; done
  local pids=()
  for i in "${!HOST_NAMES[@]}"; do
    (
      node_sh "$i" "mkdir -p \$HOME/.localceph && cat > \$HOME/.localceph/.localceph.sh.${HOST_NAMES[$i]} && chmod +x \$HOME/.localceph/.localceph.sh.${HOST_NAMES[$i]} && mv -f \$HOME/.localceph/.localceph.sh.${HOST_NAMES[$i]} \$HOME/.localceph/localceph.sh" <"$SELF" &&
      node_sh "$i" "cat > \$HOME/.localceph/${HOST_NAMES[$i]}.conf" <"$DATA_DIR/nodes/${HOST_NAMES[$i]}.conf"
    ) >"$TMPD/push.$i" 2>&1 &
    pids+=($!)
  done
  local failed=()
  for i in "${!pids[@]}"; do
    wait "${pids[$i]}" || failed+=("${HOST_NAMES[$i]}: $(tail -n 1 "$TMPD/push.$i")")
  done
  ((${#failed[@]} == 0)) || die "Could not copy localceph to: ${failed[*]}" "$0 check shows what is wrong"
}

# par_nodes <action> [args...]: run a _node action on every host that has
# something to do for it, in parallel. Output per host: $TMPD/<action>.<i>
par_nodes() {
  local action=$1; shift
  local i name pids=() idx=() failed=()
  for i in "${!HOST_NAMES[@]}"; do
    name=${HOST_NAMES[$i]}
    case $action in
      mon)  ((HN_MON[$name] > 0)) || continue ;;
      mgr)  ((HN_MGR[$name] > 0)) || continue ;;
      osds) ((HN_OSD[$name] > 0)) || continue ;;
      rgws) ((HN_RGW[$name] > 0)) || continue ;;
    esac
    node_run "$i" "$action" "$@" >"$TMPD/$action.$i" 2>&1 &
    pids+=($!) idx+=("$i")
  done
  local k
  for k in "${!pids[@]}"; do
    wait "${pids[$k]}" || failed+=("${idx[$k]}")
  done
  for i in "${failed[@]}"; do
    {
      printf '%s── %s (%s) ──%s\n' "$C_RED" "${HOST_NAMES[$i]}" "${HOST_ADDRS[$i]}" "$C_RST"
      tail -n 15 "$TMPD/$action.$i" | sed 's/^/  /'
    } >&2
    log "$action failed on ${HOST_NAMES[$i]}: $(tr '\n' ' ' <"$TMPD/$action.$i")"
  done
  ((${#failed[@]} == 0)) || { end_step_fail; die "Step '$action' failed on $(for i in "${failed[@]}"; do printf '%s ' "${HOST_NAMES[$i]}"; done)" "see the output above"; }
}

# Run a _node action on the first reachable MON host.
mon_run() {
  local i order=("$M0")
  for i in "${!HOST_NAMES[@]}"; do ((HN_MON[${HOST_NAMES[$i]}] > 0 && i != M0)) && order+=("$i"); done
  for i in "${order[@]}"; do
    if node_run "$i" "$@"; then return 0; fi
  done
  return 1
}

multi_setup() {
  parse_hosts
  SELF=$(realpath "$0")
  TMPD=$(mktemp -d "${TMPDIR:-/tmp}/localceph.XXXXXX")
  SSH_CTL=$TMPD
  trap 'rm -rf "$TMPD"' EXIT
  FSID=$(state_get fsid)
  [[ -n $FSID ]] || FSID=$(new_uuid)
  IMAGE=$(state_get image)
  [[ -n $IMAGE ]] || resolve_image
  hosts_diff
}

# Compare 'hosts' in the config with the hosts the cluster was built on
# (state 'hosts'). Sets OLD_NAMES/OLD_HOST, and ADDED (new hosts), REMOVED
# (in the cluster, no longer in hosts) and GROWN (more daemons than before).
# HOSTS_MODE says what the command accepts:
#   up      adds hosts and daemons; a removed host must go through remove-host
#   check   anything (it only looks)
#   remove  anything (remove-host works from the cluster's own list)
#   purge   anything (purges the union)
#   ''      warns, and acts on the cluster's hosts as built
HOSTS_MODE=''
OLD_NAMES=() ADDED=() REMOVED=() GROWN=()
declare -A OLD_HOST=()
hosts_diff() {
  OLD_NAMES=() ADDED=() REMOVED=() GROWN=() OLD_HOST=()
  [[ $(state_get keys_done) == 1 ]] || return 0
  local item n i v addr m g o r
  for item in $(state_get hosts); do
    n=${item%%=*}
    OLD_NAMES+=("$n") OLD_HOST[$n]=${item#*=}
  done
  for i in "${!HOST_NAMES[@]}"; do
    n=${HOST_NAMES[$i]}
    if [[ -z ${OLD_HOST[$n]+x} ]]; then ADDED+=("$n"); continue; fi
    v=${OLD_HOST[$n]} addr=${v%:*}
    [[ $HOSTS_MODE == @(remove|purge) ]] && continue
    [[ $addr == "${HOST_ADDRS[$i]}" ]] || usage_err "Host $n was $addr when the cluster was built, now ${HOST_ADDRS[$i]}." \
      "a host cannot change address; hosts without a name are named by position (node1, node2, ...): write hosts as name=address"
    IFS=/ read -r m g o r <<<"${v##*:}"
    if ((HN_MON[$n] < m || HN_MGR[$n] < g || HN_OSD[$n] < o || HN_RGW[$n] < r)); then
      usage_err "$n now has fewer daemons than the cluster has there (mon/mgr/osd/rgw $m/$g/$o/$r -> ${HN_MON[$n]}/${HN_MGR[$n]}/${HN_OSD[$n]}/${HN_RGW[$n]})." \
        "fewer daemons on a host is not supported: $0 remove-host $n, then up to add it back"
    fi
    ((HN_MON[$n] > m || HN_MGR[$n] > g || HN_OSD[$n] > o || HN_RGW[$n] > r)) && GROWN+=("$n")
  done
  for n in "${OLD_NAMES[@]}"; do
    [[ " ${HOST_NAMES[*]} " == *" $n "* ]] || REMOVED+=("$n")
  done
  # Reach the monitors through a host whose MON already runs, not a new one.
  for i in "${!HOST_NAMES[@]}"; do
    n=${HOST_NAMES[$i]}
    [[ -n ${OLD_HOST[$n]+x} ]] || continue
    IFS=/ read -r m g o r <<<"${OLD_HOST[$n]##*:}"
    if ((m > 0)); then M0=$i; break; fi
  done
  case $HOSTS_MODE in
    check|remove|purge) ;;
    up)
      ((${#REMOVED[@]} == 0)) || usage_err "${REMOVED[*]} $( ((${#REMOVED[@]} > 1)) && echo are || echo is) part of the cluster but no longer in hosts." \
        "remove it with: $0 remove-host ${REMOVED[0]}   (moves its data to the other hosts first), or put it back in hosts" ;;
    *)
      if ((${#ADDED[@]} + ${#REMOVED[@]} + ${#GROWN[@]})); then
        local what=()
        ((${#ADDED[@]})) && what+=("new: ${ADDED[*]}")
        ((${#GROWN[@]})) && what+=("more daemons: ${GROWN[*]}")
        ((${#REMOVED[@]})) && what+=("gone: ${REMOVED[*]}")
        # Act on the cluster as it is; the change waits for up / remove-host.
        warn "hosts in the config differ from the cluster ($(IFS=';'; echo "${what[*]}" | sed 's/;/; /g')): using the cluster's hosts. $( ((${#REMOVED[@]})) && echo "$0 remove-host ${REMOVED[0]}" || echo "$0 up") applies the change."
        use_cluster_hosts
      fi ;;
  esac
}

# Make HOST_* the cluster's hosts as built (state), leaving out <skip>.
use_cluster_hosts() { # [skip]
  local n v m g o r
  HOST_NAMES=() HOST_ADDRS=()
  for n in "${OLD_NAMES[@]}"; do
    [[ $n == "${1:-}" ]] && continue
    v=${OLD_HOST[$n]}
    IFS=/ read -r m g o r <<<"${v##*:}"
    HOST_NAMES+=("$n") HOST_ADDRS+=("${v%:*}")
    HN_MON[$n]=$m HN_MGR[$n]=$g HN_OSD[$n]=$o HN_RGW[$n]=$r
  done
  host_totals
}
hosts_signature() {
  local i n out=''
  for i in "${!HOST_NAMES[@]}"; do
    n=${HOST_NAMES[$i]}
    out+="$n=${HOST_ADDRS[$i]}:${HN_MON[$n]}/${HN_MGR[$n]}/${HN_OSD[$n]}/${HN_RGW[$n]} "
  done
  echo "${out% }"
}

# Pre-flight for every host plus the cluster as a whole. Fills per-host
# check files $TMPD/check.<i>; sets MC_FAILS / MC_WARNS.
multi_checks() {
  local i name su
  CHK_ST=() CHK_NM=() CHK_DT=() CHK_FX=()
  # Reach every host, with sudo where needed.
  local unreachable=()
  for i in "${!HOST_NAMES[@]}"; do
    name=${HOST_NAMES[$i]}
    (
      if ! node_sh "$i" true >/dev/null 2>&1; then
        printf 'CHK\tFAIL\tssh\tcannot log in as %s@%s\tssh-copy-id %s@%s, and ssh to it once to accept its host key\n' "$(ssh_user)" "${HOST_ADDRS[$i]}" "$(ssh_user)" "${HOST_ADDRS[$i]}"
        exit 0
      fi
      su=$(sudo_prefix "$i")
      if [[ -n $su ]] && ! node_sh "$i" "$su true" >/dev/null 2>&1; then
        printf 'CHK\tFAIL\tsudo\tsudo asks for a password\tallow passwordless sudo for %s, or use ssh_user = root\n' "$(ssh_user)"
        exit 0
      fi
      if is_local_addr "${HOST_ADDRS[$i]}"; then printf 'CHK\tPASS\tlogin\tlocal\t\n'; else printf 'CHK\tPASS\tlogin\tssh %s@%s%s\t\n' "$(ssh_user)" "${HOST_ADDRS[$i]}" "${su:+ (sudo)}"; fi
    ) >"$TMPD/check.$i" 2>&1 || true
    grep -q '^CHK.FAIL' "$TMPD/check.$i" && unreachable+=("$i")
  done
  if ((${#unreachable[@]})); then
    chk WARN "host checks" "skipped until every host can be logged in to" "fix the login problems first"
  fi
  if ((${#unreachable[@]} == 0)); then
    push_nodes
    local pids=()
    for i in "${!HOST_NAMES[@]}"; do
      node_run "$i" check >>"$TMPD/check.$i" 2>&1 &
      pids+=($!)
    done
    for i in "${pids[@]}"; do wait "$i" || true; done
  fi
  # Cluster-wide checks.
  local loop=0 real=0 a
  for a in "${HOST_ADDRS[@]}"; do if [[ $a == 127.* ]]; then loop=$((loop + 1)); else real=$((real + 1)); fi; done
  if ((loop && real)); then
    chk FAIL "addresses" "loopback (127.x) mixed with real addresses: other hosts cannot reach 127.x" "use each host's LAN address in hosts"
  elif ((loop)); then
    chk PASS "addresses" "all loopback: simulated hosts on this machine"
  else
    chk PASS "addresses" "${#HOST_ADDRS[@]} hosts"
  fi
  local mtus
  mtus=$(cat "$TMPD"/check.* 2>/dev/null | awk -F'\t' '$1 == "FACT" && $2 == "mtu" {print $3}' | sort -u | paste -sd' ' -)
  if [[ $mtus == *' '* ]]; then
    chk WARN "mtu" "hosts differ: $mtus" "use the same MTU on every host's interface"
  elif [[ -n $mtus ]]; then
    chk PASS "mtu" "$mtus on every host"
  fi
  run_layout_checks "$TOT_MON" "$TOT_MGR" "$TOT_OSD" "$TOT_RGW" "${#HOST_NAMES[@]}" "$OSD_HOSTS"
  # Merge the host files into the same arrays, prefixing the host.
  CLUSTER_N=${#CHK_ST[@]}
  local st nm dt fx tag
  for i in "${!HOST_NAMES[@]}"; do
    while IFS=$'\t' read -r tag st nm dt fx; do
      [[ $tag == CHK ]] || continue
      chk "$st" "${HOST_NAMES[$i]}: $nm" "$dt" "$fx"
    done <"$TMPD/check.$i"
    if ((${#unreachable[@]} == 0)) && ! grep -q $'^FACT\tdone' "$TMPD/check.$i"; then
      chk FAIL "${HOST_NAMES[$i]}: check" "did not finish: $(grep -v $'^CHK\t' "$TMPD/check.$i" | tail -n 1)" "run '$0 check' again; see this host's output"
    fi
  done
}

multi_header() {
  local i n parts=()
  for i in "${!HOST_NAMES[@]}"; do
    n=${HOST_NAMES[$i]}
    local mark=''
    [[ " ${ADDED[*]} " == *" $n "* ]] && mark="  ${C_GRN}new host$C_RST"
    [[ " ${GROWN[*]} " == *" $n "* ]] && mark="  ${C_GRN}more daemons$C_RST"
    parts+=("$n ${HOST_ADDRS[$i]} (mon ${HN_MON[$n]}, mgr ${HN_MGR[$n]}, osd ${HN_OSD[$n]}, rgw ${HN_RGW[$n]})$mark")
  done
  printf '%s\n' "${parts[@]}" | sed 's/^/  /'
}

cmd_check_multi() {
  HOSTS_MODE=check
  multi_setup
  check_inputs
  printf '%sPre-flight check%s: profile %s, %s hosts, %s MON, %s MGR, %s OSD, %s RGW\n' "$C_BLD" "$C_RST" \
    "$PROFILE" "${#HOST_NAMES[@]}" "$TOT_MON" "$TOT_MGR" "$TOT_OSD" "$TOT_RGW"
  multi_header
  ((${#REMOVED[@]})) && echo "  (in the cluster, no longer in hosts: ${REMOVED[*]}: $0 remove-host ${REMOVED[0]})"
  echo
  multi_checks
  print_checks
  echo
  local passed=$((${#CHK_ST[@]} - CHK_FAILS - CHK_WARNS))
  if ((CHK_FAILS)); then
    printf '%s✘ %s failed%s, %s warnings, %s passed\n' "$C_RED" "$CHK_FAILS" "$C_RST" "$CHK_WARNS" "$passed"
    exit "$EX_PREFLIGHT"
  fi
  printf '%s✔ ready%s: %s passed, %s warnings\n' "$C_GRN" "$C_RST" "$passed" "$CHK_WARNS"
}

cmd_up_multi() {
  now_us; UP_T0=$NOW_US
  HOSTS_MODE=up
  multi_setup
  check_inputs
  local fresh=1 join=()
  [[ $(state_get keys_done) == 1 ]] && fresh=0 join=(join)
  STEPS=$((6 + fresh + (TOT_RGW > 0) + ($(pool_list | count_lines) > 0) + (${#ADDED[@]} > 0)))
  printf '%s%s hosts%s, profile %s:\n' "$C_BLD" "${#HOST_NAMES[@]}" "$C_RST" "$PROFILE"
  multi_header

  step "Pre-flight checks ($PROFILE)"
  multi_checks
  if printf '%s\n' "${CHK_ST[@]}" | grep -qx FAIL; then
    end_step_fail
    print_checks problems
    if ((!IGNORE_CHECKS)); then
      DIE_CODE=$EX_PREFLIGHT die "Pre-flight check failed for profile '$PROFILE'." "fix the items above, or add --ignore-checks ($0 check shows every check)"
    fi
    warn "Going ahead despite failed checks (--ignore-checks)."
    IN_STEP=1
  fi
  local i
  for i in "${!CHK_ST[@]}"; do [[ ${CHK_ST[$i]} == WARN ]] && warn "${CHK_NM[$i]}: ${CHK_DT[$i]}"; done
  step_ok "${#CHK_ST[@]} checks on ${#HOST_NAMES[@]} hosts"

  step "Preparing hosts"
  if ((fresh)); then
    state_set fsid "$FSID"
    state_set image "$IMAGE"
    state_set hosts "$(hosts_signature)"
    [[ -n $(state_get created) ]] || state_set created "$(date -Is)"
  fi
  par_nodes prepare
  step_ok "config and image on every host"

  if ((fresh)); then
    step "Creating keys on ${HOST_NAMES[$M0]}"
    node_run "$M0" bootstrap >>"$LOG" 2>&1 || die "Creating keys failed on ${HOST_NAMES[$M0]}." "see $LOG"
    node_run "$M0" export-etc >"$TMPD/etc.tar" 2>>"$LOG" || die "Could not read the keys from ${HOST_NAMES[$M0]}."
    for i in "${!HOST_NAMES[@]}"; do
      ((i == M0)) && continue
      node_run "$i" import-etc <"$TMPD/etc.tar" >>"$LOG" 2>&1 || die "Could not copy the keys to ${HOST_NAMES[$i]}."
    done
    # The controller keeps a copy, so clients here can use the cluster.
    mkdir -p "$DATA_DIR/etc"
    tar -C "$DATA_DIR/etc" -xf "$TMPD/etc.tar" ceph.conf ceph.client.admin.keyring
    chmod 600 "$DATA_DIR/etc/ceph.client.admin.keyring"
    state_set keys_done 1
    step_ok "copied to ${#HOST_NAMES[@]} hosts"
  fi

  if ((${#ADDED[@]})); then
    step "Adding hosts: ${ADDED[*]}"
    node_run "$M0" export-etc >"$TMPD/etc.tar" 2>>"$LOG" || die "Could not read the keys from ${HOST_NAMES[$M0]}."
    for i in "${!HOST_NAMES[@]}"; do
      [[ " ${ADDED[*]} " == *" ${HOST_NAMES[$i]} "* ]] || continue
      node_run "$i" import-etc <"$TMPD/etc.tar" >>"$LOG" 2>&1 || die "Could not copy the keys to ${HOST_NAMES[$i]}."
    done
    step_ok "keys copied from ${HOST_NAMES[$M0]}"
  fi

  step "Starting monitors ($TOT_MON)"
  par_nodes mon "${join[@]}"
  mon_run wait quorum "$TOT_MON" 300 >>"$LOG" 2>&1 || die "The $TOT_MON monitors did not form a quorum." "check clocks, firewall and $LOG"
  mon_run ceph osd unset noout >/dev/null 2>&1 || true
  step_ok "quorum: $(mon_run ceph quorum_status -f json 2>/dev/null | grep -o '"quorum_names":\[[^]]*\]' | sed 's/.*\[//; s/\]//; s/"//g')"

  step "Starting managers ($TOT_MGR)"
  par_nodes mgr
  if ((TOT_MGR > 0)); then
    mon_run wait mgr 0 300 >>"$LOG" 2>&1 || die "No manager became active." "see $LOG"
    step_ok "active: mgr.$(mon_run ceph mgr stat -f json 2>/dev/null | sed -n 's/.*"active_name": *"\([^"]*\)".*/\1/p')"
  else
    step_ok "none"
  fi

  step "Creating OSDs ($TOT_OSD)"
  par_nodes osds
  mon_run wait osds "$TOT_OSD" 600 >>"$LOG" 2>&1 || die "Not all $TOT_OSD OSDs came up." "see $LOG and each host's log"
  mon_run ssd-classes >>"$LOG" 2>&1 || true
  if [[ $PROFILE == dev ]] && grep -q ' file' "$TMPD"/osds.* 2>/dev/null; then
    # New in umbrella (v21): skip on older releases (see cmd_up).
    if mon_run ceph config help bluestore_bluefs_warn_ratio >/dev/null 2>&1; then
      mon_run ceph config set osd bluestore_bluefs_warn_ratio 0.25 >>"$LOG" 2>&1 || true
    fi
  fi
  local per=()
  for i in "${!HOST_NAMES[@]}"; do
    [[ -f $TMPD/osds.$i ]] && per+=("${HOST_NAMES[$i]}: $(grep -c 'osd\.' <<<"$(tr ',' '\n' <"$TMPD/osds.$i")")")
  done
  step_ok "$(IFS=,; echo "${per[*]}" | sed 's/,/, /g')"

  if [[ -n $(pool_list) ]]; then
    step "Creating pools"
    step_ok "$(mon_run pools 2>>"$LOG" | tail -n 1)"
  fi
  # pool_size auto follows the number of OSD hosts (up to 3).
  if ((!fresh && ${#ADDED[@]} + ${#GROWN[@]} > 0)) && [[ $C_pool_size == auto ]]; then
    local ps
    ps=$(mon_run pool-size "$(pool_size)" 2>>"$LOG" </dev/null | tail -n 1) || warn "Could not change the pools to $(pool_size) copies (see $LOG)."
    [[ -z $ps || $ps == unchanged ]] || info "  Pools now keep $(pool_size) copies (pool_size auto, $OSD_HOSTS OSD hosts): $ps"
  fi

  if ((TOT_RGW > 0)); then
    step "Starting RGWs ($TOT_RGW)"
    par_nodes rgws
    if [[ -z $(state_get s3_access_key) ]]; then
      local keys
      keys=$(mon_run s3user 2>>"$LOG" | tail -n 1)
      state_set s3_user "$C_s3_user"
      state_set s3_access_key "${keys%% *}"
      state_set s3_secret_key "${keys#* }"
    fi
    step_ok "$(rgw_endpoints | paste -sd' ' -)"
  fi

  step "Waiting for health"
  local h t=120
  ((OPT_WAIT_HEALTHY)) && t=$OPT_TIMEOUT
  h=$(mon_run wait health 0 "$t" 2>>"$LOG" | tail -n 1)
  step_ok "$h"
  # Client copy of ceph.conf (it changes on purpose only when hosts do).
  mon_run export-etc 2>/dev/null | tar -C "$DATA_DIR/etc" -xf - ceph.conf 2>/dev/null || true
  state_set hosts "$(hosts_signature)"
  write_info
  echo
  if ((${#ADDED[@]} + ${#GROWN[@]})); then
    local added=()
    ((${#ADDED[@]})) && added+=("$( ((${#ADDED[@]} > 1)) && echo hosts || echo host) ${ADDED[*]}")
    ((${#GROWN[@]})) && added+=("daemons on ${GROWN[*]}")
    info "Added ${added[0]}${added[1]:+ and ${added[1]}}. Ceph now moves data onto the new OSDs in the background ('$0 status' shows progress)."
  fi
  local took; took=$(since "$UP_T0")
  log "up finished in $took: $h"
  if [[ $h == HEALTH_OK ]]; then
    printf '%s✔ Ceph cluster is ready on %s hosts (HEALTH_OK) in %s%s\n' "$C_GRN$C_BLD" "${#HOST_NAMES[@]}" "$took" "$C_RST"
  else
    printf '%s⚠ Ceph cluster is up after %s but not healthy yet:%s\n' "$C_YLW$C_BLD" "$took" "$C_RST"
    mon_run ceph health detail 2>/dev/null | head -n 20 | sed 's/^/  /' || true
  fi
  echo
  print_info
  if ((OPT_WAIT_HEALTHY)) && [[ $h != HEALTH_OK ]]; then
    printf '%s✘ Not HEALTH_OK after %ss (--wait-healthy).%s\n' "$C_RED" "$OPT_TIMEOUT" "$C_RST" >&2
    exit "$EX_TIMEOUT"
  fi
}

rgw_endpoints() {
  local i n j
  for i in "${!HOST_NAMES[@]}"; do
    n=${HOST_NAMES[$i]}
    for ((j = 0; j < HN_RGW[$n]; j++)); do echo "http://${HOST_ADDRS[$i]}:$((C_rgw_port + j))"; done
  done
}

cmd_status_multi() {
  multi_setup
  require_cluster
  ((OPT_JSON)) && { status_json_multi; return; }
  local i line any_mon=0
  printf '%sDaemons%s\n' "$C_BLD" "$C_RST"
  for i in "${!HOST_NAMES[@]}"; do
    printf '  %s%s%s (%s)\n' "$C_BLD" "${HOST_NAMES[$i]}" "$C_RST" "${HOST_ADDRS[$i]}"
    if ! node_run "$i" ps >"$TMPD/ps.$i" 2>&1; then
      printf '    %sunreachable%s: %s\n' "$C_RED" "$C_RST" "$(tail -n 1 "$TMPD/ps.$i")"
      continue
    fi
    while IFS=$'\t' read -r line st; do
      [[ -n $line ]] && printf '    %-22s %s\n' "$line" "$st"
      [[ $line == mon.* && $st == running ]] && any_mon=1
    done <"$TMPD/ps.$i"
  done
  echo
  local h=NOT_RUNNING
  if ((any_mon)); then
    printf '%sCluster%s\n' "$C_BLD" "$C_RST"
    mon_run ceph -s 2>/dev/null | sed 's/^/  /' || true
    h=$(mon_run ceph health 2>/dev/null | awk '{print $1; exit}') || h=NOT_RUNNING
  else
    warn "No monitor is running. Start the cluster with: $0 up"
  fi
  echo
  print_info
  exit "$(health_exit_code "${h:-NOT_RUNNING}")"
}

status_json_multi() {
  local i n pids=() hosts='' all='' d st name reach cj=null h=NOT_RUNNING
  for i in "${!HOST_NAMES[@]}"; do node_run "$i" ps >"$TMPD/ps.$i" 2>&1 </dev/null & pids+=($!); done
  for i in "${!HOST_NAMES[@]}"; do
    n=${HOST_NAMES[$i]} reach=true d=''
    wait "${pids[$i]}" || reach=false
    if [[ $reach == true ]]; then
      while IFS=$'\t' read -r name st; do
        [[ -n $name && -n $st ]] || continue
        d+=${d:+,}$(printf '{"name":%s,"type":%s,"state":%s,"host":%s}' "$(json_str "$name")" "$(json_str "${name%%.*}")" "$(json_str "$st")" "$(json_str "$n")")
      done <"$TMPD/ps.$i"
    fi
    all+=${all:+${d:+,}}$d
    hosts+=${hosts:+,}$(printf '{"name":%s,"addr":%s,"reachable":%s,"mon":%s,"mgr":%s,"osd":%s,"rgw":%s,"daemons":[%s]%s}' \
      "$(json_str "$n")" "$(json_str "${HOST_ADDRS[$i]}")" "$reach" "${HN_MON[$n]}" "${HN_MGR[$n]}" "${HN_OSD[$n]}" "${HN_RGW[$n]}" "$d" \
      "$( [[ $reach == true ]] || printf ',"error":%s' "$(json_str "$(tail -n 1 "$TMPD/ps.$i")")")")
  done
  cj=$(mon_run ceph status -f json 2>/dev/null </dev/null) || cj=''
  if [[ -n $cj ]]; then
    h=$(grep -o '"status":"HEALTH_[A-Z]*"' <<<"$cj" | head -n 1 | sed 's/.*"\(HEALTH_[A-Z]*\)"/\1/')
    [[ -n $h ]] || h=NOT_RUNNING
  else
    cj=null
  fi
  printf '{"health":%s,%s,"hosts":[%s],"pending":{"added":%s,"removed":%s,"grown":%s},"daemons":[%s],%s,"ceph":%s}\n' \
    "$(json_str "$h")" "$(json_common_members)" "$hosts" "$(json_list "${ADDED[@]}")" "$(json_list "${REMOVED[@]}")" \
    "$(json_list "${GROWN[@]}")" "$all" "$(json_info_members)" "$cj"
  exit "$(health_exit_code "$h")"
}

cmd_down_multi() {
  multi_setup
  require_cluster
  mon_run ceph osd set noout >/dev/null 2>&1 || true
  local i
  for i in "${!HOST_NAMES[@]}"; do
    node_run "$i" down >"$TMPD/down.$i" 2>&1 &
  done
  wait || true
  for i in "${!HOST_NAMES[@]}"; do
    printf 'Stopping %-12s %s\n' "${HOST_NAMES[$i]}" "$(tail -n 1 "$TMPD/down.$i")"
  done
  info "Stopped. Data is kept on every host. Start again with: $0 up"
}

cmd_purge_multi() {
  HOSTS_MODE=purge
  multi_setup
  local i n v
  # Also hosts that are in the cluster but no longer in the config.
  for n in "${REMOVED[@]}"; do
    v=${OLD_HOST[$n]}
    HOST_NAMES+=("$n") HOST_ADDRS+=("${v%:*}")
    HN_MON[$n]=0 HN_MGR[$n]=0 HN_OSD[$n]=0 HN_RGW[$n]=0
  done
  if ((!OPT_YES)) && [[ $FORCE != 1 ]]; then
    [[ -t 0 ]] || usage_err "purge needs confirmation, but there is no terminal to ask on." "$0 purge --yes"
    echo "This deletes the cluster on ${#HOST_NAMES[@]} hosts permanently:"
    for i in "${!HOST_NAMES[@]}"; do
      local n=${HOST_NAMES[$i]} d
      d=$(grep -E '^osd_(db_)?devices = .' "$DATA_DIR/nodes/$n.conf" 2>/dev/null | sed 's/.* = //' | paste -sd, - || true)
      echo "  ${n} (${HOST_ADDRS[$i]}): all localceph containers and data${d:+, and ERASES $d}"
    done
    read -r -p "Type 'yes' to continue: " a
    [[ $a == yes ]] || { info "Cancelled."; return 1; }
  fi
  push_nodes 2>/dev/null || true
  for i in "${!HOST_NAMES[@]}"; do node_run "$i" purge >"$TMPD/purge.$i" 2>&1 & done
  wait || true
  local bad=0
  for i in "${!HOST_NAMES[@]}"; do
    if grep -q purged "$TMPD/purge.$i"; then
      printf 'Purged  %-12s ok\n' "${HOST_NAMES[$i]}"
    else
      bad=1
      printf 'Purged  %-12s %sfailed%s: %s\n' "${HOST_NAMES[$i]}" "$C_RED" "$C_RST" "$(tail -n 1 "$TMPD/purge.$i")"
    fi
  done
  for i in "${!HOST_NAMES[@]}"; do node_sh "$i" "rm -f \$HOME/.localceph/${HOST_NAMES[$i]}.conf" >/dev/null 2>&1 || true; done
  LOG=/dev/null
  rm -rf "$DATA_DIR"
  ((bad == 0)) || die "Some hosts were not purged (see above)." "fix them and run purge again"
  info "Purged."
}

cmd_ceph_multi() {
  multi_setup
  require_cluster
  mon_run ceph "$@"
}

cmd_wait_multi() {
  multi_setup
  require_cluster
  local h
  printf 'Waiting up to %ss for HEALTH_OK ... ' "$OPT_TIMEOUT"
  h=$(mon_run wait health 0 "$OPT_TIMEOUT" 2>/dev/null | tail -n 1)
  if [[ $h == HEALTH_OK ]]; then printf '%sok%s\n' "$C_GRN" "$C_RST"; return 0; fi
  printf '%s%s%s\n' "$C_RED" "${h:-NOT_RUNNING}" "$C_RST"
  [[ -z $h || $h == NOT_RUNNING ]] && exit "$EX_DOWN"
  exit "$EX_TIMEOUT"
}

# remove-host <name>: take a host out of a running cluster. Its OSDs are
# marked out and the data moves to the other hosts first; then its daemons
# are removed from the cluster and the host is wiped like purge would.
cmd_remove_host() {
  (($# == 1)) || usage_err "remove-host needs one host name." "e.g. $0 remove-host node3"
  local target=$1
  HOSTS_MODE=remove
  multi_setup
  require_cluster
  [[ $(state_get keys_done) == 1 ]] || usage_err "The cluster was never created." "$0 up"
  [[ -n ${OLD_HOST[$target]+x} ]] || usage_err "'$target' is not a host of this cluster." "its hosts: ${OLD_NAMES[*]}"
  local v=${OLD_HOST[$target]} taddr tm tg to tr
  taddr=${v%:*}
  IFS=/ read -r tm tg to tr <<<"${v##*:}"
  # From here on, the cluster's hosts without the target (whatever the
  # config says: new hosts there wait for the next up).
  use_cluster_hosts "$target"
  ((${#HOST_NAMES[@]} > 0)) || usage_err "$target is the cluster's only host." "$0 purge"
  ((TOT_MON > 0)) || usage_err "$target runs the cluster's only monitor." \
    "add a MON on another host first (per_host, or <host>.mon = 1), run up, then remove $target"

  mon_run ceph -s >/dev/null 2>&1 </dev/null || DIE_CODE=$EX_DOWN die "The cluster does not answer." "$0 status; start it with $0 up"
  local ids=() id
  if ((to > 0)); then
    mapfile -t ids < <(mon_run ceph osd ls-tree "$target" 2>/dev/null </dev/null | grep -E '^[0-9]+$' || true)
  fi
  # Copies of the data must still fit on the hosts that remain.
  local cur want=''
  cur=$(mon_run ceph osd dump -f json 2>/dev/null </dev/null | grep -oE '"size": *[0-9]+' | grep -oE '[0-9]+$' | sort -n | tail -n 1 || true)
  if ((${#ids[@]})) && [[ -n $cur ]] && ((cur > OSD_HOSTS)); then
    if [[ $C_pool_size == auto ]]; then
      want=$(pool_size)
    elif [[ $FORCE != 1 ]]; then
      usage_err "Pools keep $cur copies on different hosts, but only $OSD_HOSTS hosts with OSDs would remain." \
        "add a host first, lower pool_size, or FORCE=1 to remove $target anyway (data then stays degraded)"
    fi
  fi

  local daemons=() dev
  ((tm)) && daemons+=("mon.$target")
  ((tg)) && daemons+=("mgr.$target")
  for ((id = 0; id < tr; id++)); do daemons+=("rgw.$target.$id"); done
  dev=$(grep -E '^osd_(db_)?devices = .' "$DATA_DIR/nodes/$target.conf" 2>/dev/null | sed 's/.* = //' | paste -sd, - || true)
  if ((!OPT_YES)) && [[ $FORCE != 1 ]]; then
    [[ -t 0 ]] || usage_err "remove-host needs confirmation, but there is no terminal to ask on." "$0 remove-host $target --yes"
    echo "This removes $target ($taddr) from the cluster:"
    ((${#ids[@]})) && echo "  - moves the data off its OSDs ($(printf 'osd.%s ' "${ids[@]}" | sed 's/ $//')) to the other hosts, then deletes them"
    [[ -n $want ]] && echo "  - lowers pools from $cur to $want copies first (pool_size auto, $OSD_HOSTS OSD hosts remain)"
    ((${#daemons[@]})) && echo "  - removes ${daemons[*]}"
    echo "  - deletes its localceph containers and data${dev:+, and ERASES $dev}"
    read -r -p "Type 'yes' to continue: " a
    [[ $a == yes ]] || { info "Cancelled."; return 1; }
  fi
  # The other hosts run this same localceph version for the steps below.
  push_nodes
  local t=${OPT_TIMEOUT:-3600}
  STEPS=$((3 + (${#ids[@]} > 0) + (${#daemons[@]} + ${#ids[@]} > 0)))
  printf '%sRemoving host %s%s (%s)\n' "$C_BLD" "$target" "$C_RST" "$taddr"

  # The target goes last in HOST_*, with no daemons counted, so node_run
  # can reach it but mon_run and par_nodes leave it alone.
  local R=${#HOST_NAMES[@]}
  HOST_NAMES+=("$target") HOST_ADDRS+=("$taddr")
  HN_MON[$target]=0 HN_MGR[$target]=0 HN_OSD[$target]=0 HN_RGW[$target]=0
  local reach=1
  node_run "$R" ps >/dev/null 2>&1 </dev/null || reach=0
  ((reach)) || warn "$target ($taddr) does not answer: removing it from the cluster without stopping or wiping it."

  if ((${#ids[@]})); then
    step "Moving data off ${#ids[@]} OSDs"
    if [[ -n $want ]]; then
      local ps
      ps=$(mon_run pool-size "$want" 2>>"$LOG" </dev/null | tail -n 1) ||
        die "Could not lower the pools to $want copies." "see $LOG; or set pool_size = $want and try again"
      log "pool-size $want: $ps"
    fi
    # A host that does not answer is gone: say so now instead of waiting
    # for the heartbeat timeout.
    ((reach)) || mon_run ceph osd down "${ids[@]}" >>"$LOG" 2>&1 </dev/null || true
    mon_run ceph osd out "${ids[@]}" >>"$LOG" 2>&1 </dev/null || die "Could not mark the OSDs of $target out."
    # PG states lag a few seconds behind: trust only two answers in a row.
    local end=$((SECONDS + t)) next=0 pgs ok=0
    sleep 5
    while ((ok < 2)); do
      if drained "${ids[@]}"; then ok=$((ok + 1)); sleep 5; continue; fi
      ok=0
      ((SECONDS < end)) || DIE_CODE=$EX_TIMEOUT die "Data is still moving after ${t}s." \
        "$0 status shows progress; run remove-host $target again to keep waiting (--timeout SECONDS)"
      if ((SECONDS >= next)); then
        pgs=$(mon_run ceph pg stat 2>/dev/null </dev/null | head -n 1 || true)
        log "draining $target: $pgs"
        next=$((SECONDS + 30))
      fi
      sleep 5
    done
    step_ok "all PGs active+clean without $target${want:+; pools keep $want copies now}"
  fi

  if ((${#daemons[@]} + ${#ids[@]})); then
    step "Removing its daemons"
    # The MON leaves the map while it still runs, so quorum never depends on it.
    if ((tm)); then
      mon_run ceph mon remove "$target" >>"$LOG" 2>&1 </dev/null || die "Could not remove mon.$target from the monitor map."
    fi
    if ((reach)); then node_run "$R" down >>"$LOG" 2>&1 </dev/null || true; fi
    for id in "${ids[@]}"; do
      mon_run ceph osd down "$id" >>"$LOG" 2>&1 </dev/null || true
      mon_run ceph osd purge "$id" --yes-i-really-mean-it >>"$LOG" 2>&1 </dev/null || die "Could not delete osd.$id." "see $LOG"
    done
    mon_run ceph osd crush rm "$target" >>"$LOG" 2>&1 </dev/null || true
    ((tg)) && { mon_run ceph auth del "mgr.$target" >>"$LOG" 2>&1 </dev/null || true; }
    for ((id = 0; id < tr; id++)); do mon_run ceph auth del "client.rgw.$target.$id" >>"$LOG" 2>&1 </dev/null || true; done
    step_ok "$(printf 'osd.%s ' "${ids[@]}")${daemons[*]}"
  fi

  step "Wiping $target"
  if ((reach)) && node_run "$R" purge 2>>"$LOG" </dev/null | grep -q purged; then
    node_sh "$R" "rm -f \$HOME/.localceph/$target.conf" >/dev/null 2>&1 </dev/null || true
    step_ok "containers and data deleted${dev:+, $dev erased}"
  else
    step_ok "skipped: $target did not answer"
    warn "$target still has its containers and data. Once it is back, wipe it there with: CONFIG=~/.localceph/$target.conf bash ~/.localceph/localceph.sh _node purge && rm ~/.localceph/$target.conf"
  fi
  unset "HOST_NAMES[$R]" "HOST_ADDRS[$R]"
  rm -f "$DATA_DIR/nodes/$target.conf"

  step "Updating the other hosts"
  state_set hosts "$(hosts_signature)"
  push_nodes
  par_nodes prepare
  mon_run export-etc 2>/dev/null </dev/null | tar -C "$DATA_DIR/etc" -xf - ceph.conf 2>/dev/null || true
  write_info
  step_ok "${#HOST_NAMES[@]} hosts: ${HOST_NAMES[*]}"

  step "Waiting for health"
  local h
  h=$(mon_run wait health 0 120 2>>"$LOG" </dev/null | tail -n 1)
  step_ok "$h"
  echo
  printf '%s✔ %s removed.%s The cluster runs on %s.\n' "$C_GRN$C_BLD" "$target" "$C_RST" "${HOST_NAMES[*]}"
  if [[ " $(split_list "$C_hosts" | sed 's/=.*//' | tr '\n' ' ') " == *" $target "* ]]; then
    if config_drop_host "$target"; then
      info "Removed $target from hosts in $CONFIG_FILE (previous version: $CONFIG_FILE.bak)."
    else
      warn "$target is still listed in hosts in ${CONFIG_FILE:-the config}: delete it there, or the next up adds it back as a new host."
    fi
  fi
  ((TOT_MON % 2 == 0)) && warn "$TOT_MON monitors left: they survive $(((TOT_MON - 1) / 2)) failed, no more than $((TOT_MON - 1)) would. An odd number is better."
  flush_warnings
  [[ $h == HEALTH_OK ]] || mon_run ceph health detail 2>/dev/null </dev/null | head -n 10 | sed 's/^/  /' || true
}

# drained <osd id>...: their data lives elsewhere now. Running OSDs must
# hold nothing anymore (safe-to-destroy); OSDs that are down (host
# unreachable) had their copies rebuilt elsewhere. Either way, every PG must
# be active+clean again.
drained() {
  if ! mon_run ceph osd safe-to-destroy "$@" >/dev/null 2>&1 </dev/null; then
    local up
    up=$(mon_run ceph osd dump 2>/dev/null </dev/null | awk -v ids=" $* " '$1 ~ /^osd\./ && $2 == "up" && index(ids, " " substr($1, 5) " ") {print $1}')
    [[ -z $up ]] || return 1
  fi
  mon_run ceph pg stat 2>/dev/null </dev/null | grep -qE '^[0-9]+ pgs: [0-9]+ active\+clean;'
}

# ------------------------------------------------------------- bench ---
#
# Every benchmark runs in a one-off container on the host network, against
# a dedicated pool that is deleted afterwards (--keep to leave it). Each run
# is saved in its own results folder, and one line per test is added to
# <results_dir>/summary.tsv so runs and releases can be compared.

BENCH_POOL=localceph-bench
BENCH_CNAME=$PREFIX-bench
SUMMARY_HEADER=$'batch\ttime\tlabel\trelease\ttool\ttest\tparams\tMiB_s\tIOPS\tavg_lat_ms\tp99_lat_ms\tosds\tbacking\tpool_size\tdir'

declare -A BO          # bench options
BENCH_KEYS_rados="type time block-size threads pg-num"
BENCH_KEYS_rbd="io-type io-size io-pattern io-total threads image-size pg-num"
BENCH_KEYS_fio="rw bs iodepth numjobs time size job pg-num"
BENCH_KEYS_s3="op obj-size concurrent objects time"
BENCH_BUCKET=localceph-bench

bench_defaults() {
  BO=([type]=all [time]=60 [block-size]=4M [threads]=16 [pg-num]=32
      [io-type]=write [io-size]=4K [io-pattern]=rand [io-total]=1G [image-size]=10G
      [rw]=randwrite [bs]=4k [iodepth]=32 [numjobs]=1 [size]=10G [job]=''
      [op]=put [obj-size]=4MiB [concurrent]=16 [objects]=500)
}

bench_usage() {
  cat <<EOF
Usage: $0 bench <rados|rbd|fio|s3> [options]
       $0 bench results

Benchmarks (defaults in brackets):
  rados   rados bench: object write, then sequential and random reads
            --type write|seq|rand|all [all]  --time SEC [60]
            --block-size SIZE [4M]  --threads N [16]
  rbd     rbd bench: block I/O on an RBD image
            --io-type write|read|readwrite [write]  --io-pattern rand|seq [rand]
            --io-size SIZE [4K]  --io-total SIZE [1G]  --threads N [16]
            --image-size SIZE [10G]
  fio     fio with the rbd engine (an image with fio is built on first use)
            --rw randwrite|randread|write|read|randrw|rw [randwrite]
            --bs SIZE [4k]  --iodepth N [32]  --numjobs N [1]  --time SEC [60]
            --size SIZE [10G]  --job FILE (your own fio job; use \${POOL}
            and \${RBDNAME} in it)
  s3      warp (minio/warp image) against every running RGW; needs RGW >= 1
            --op put|get|mixed|delete|list|stat [put]  --obj-size SIZE [4MiB]
            --concurrent N [16]  --objects N (prepared for get, mixed,
            delete, list, stat) [500]  --time SEC [60]

Options for every benchmark:
  --pg-num N            PGs in the benchmark pool [32] (rados, rbd, fio)
  --fresh               purge and rebuild the cluster first (same settings)
  --versions a,b,...    run on each release in turn and compare
                        (umbrella, tentacle, squid; rebuilds the cluster)
  --label TEXT          tag the run in summary.tsv
  --keep                keep the benchmark pool afterwards
  --force               run even if the cluster is not HEALTH_OK
  -y, --yes             do not ask before purging (--fresh, --versions)

Several hosts ('hosts' set in the config): every host is a client by
default, and all clients start each test at the same moment. Results add up
the clients; the per-client numbers are kept too. s3 runs one warp client
per host (port $WARP_CLIENT_PORT) driven by a coordinator; --concurrent is per client.
  --clients a,b,...     run the clients on these hosts only
  (--fresh, --versions and --job are single-host only for now.)

Results: <results_dir>/<time>-<tool>-<release>/ and <results_dir>/summary.tsv
(results_dir defaults to ./localceph-results).
EOF
}

release_name() { # image -> umbrella / tentacle / squid / tag
  local img=$1 r
  for r in "${!RELEASE_TAGS[@]}"; do
    [[ $img == "$CEPH_REPO:${RELEASE_TAGS[$r]}" ]] && { echo "$r"; return; }
  done
  echo "${img##*:}"
}

osd_backing() { # file | disk | mixed
  local f=0 d=0 id
  for id in $(existing_osds); do
    if [[ -f $DATA_DIR/osd/ceph-$id/localceph-device ]]; then d=$((d + 1)); else f=$((f + 1)); fi
  done
  if ((f && d)); then echo mixed; elif ((d)); then echo disk; else echo file; fi
}

# Things that make the numbers less meaningful. One per line.
bench_warnings() {
  local backing size=$BENCH_SIZE osds gov
  backing=$(osd_backing)
  osds=$(existing_osds | count_lines)
  case $backing in
    file)  echo "OSDs use image files: this measures the host filesystem under $DATA_DIR, not a disk. Use osd_devices for real numbers." ;;
    mixed) echo "Some OSDs use image files and some use disks: results mix two kinds of storage." ;;
  esac
  if [[ $backing != disk && ${size:-1} -gt 1 ]]; then
    echo "Pool size $size: every replica of a write goes to the same host filesystem."
  fi
  echo "Single host: replication traffic never crosses a real network."
  if [[ -n $DEBUG ]] || ceph_cmd config dump 2>/dev/null | grep -Eq '^[a-z]+ +debug_[a-z_]+ +([5-9]|1[0-9]|20)/'; then
    echo "Debug logging is on: it slows Ceph down."
  fi
  gov=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null || true)
  if [[ -n $gov && $gov != performance ]]; then
    echo "CPU frequency governor is '$gov': use 'performance' for steadier numbers."
  fi
  if ((osds < ${size:-1})); then
    echo "Pool size $size is larger than the $osds OSDs: PGs are degraded."
  fi
}

# bench_container <image> <extra run args...> -- <bash script>
bench_container() {
  local img=$1; shift
  local extra=()
  while [[ $1 != -- ]]; do extra+=("$1"); shift; done
  shift
  local n
  n=$(nofile_limit)
  # On a node, the container is named after the host, so object names from
  # rados bench (benchmark_data_<hostname>_...) differ between clients even
  # when simulated hosts share one machine.
  local uts=(--uts=host)
  [[ -n $NODE ]] && uts=(--hostname "$NODE")
  rt rm -f "$BENCH_CNAME" >/dev/null 2>&1 || true
  rt run --rm --name "$BENCH_CNAME" --net=host "${uts[@]}" --pids-limit=-1 --ulimit "nofile=$n:$n" \
    -v "$DATA_DIR/etc:/etc/ceph:z" "${extra[@]}" --entrypoint bash "$img" -c "$1" </dev/null
}

# fio is not in the Ceph image: build a small image on top of it, once.
fio_image() {
  local img=localhost/localceph-fio:${IMAGE##*:}
  if ! rt image inspect "$img" >/dev/null 2>&1; then
    printf '%sbuilding %s (fio from the distribution repositories, first time only)...%s\n' "$C_DIM" "$img" "$C_RST" >&2
    local ctx
    ctx=$(mktemp -d "${TMPDIR:-/tmp}/localceph-fio.XXXXXX")
    printf 'FROM %s\nRUN dnf install -y fio fio-engine-rbd && dnf clean all\n' "$IMAGE" >"$ctx/Containerfile"
    if ! run rt build -t "$img" "$ctx"; then
      rm -rf "$ctx"
      die "Could not build the fio image." "see $LOG; the image needs network access to the distribution repositories"
    fi
    rm -rf "$ctx"
  fi
  echo "$img"
}

bench_pool_create() {
  bench_pool_delete
  run ceph_cmd osd pool create "$BENCH_POOL" "${BO[pg-num]}" "${BO[pg-num]}" --autoscale-mode=off
  case $1 in
    rados) run ceph_cmd osd pool application enable "$BENCH_POOL" rados ;;
    *)     run tool_cmd rbd pool init "$BENCH_POOL" ;;
  esac
  wait_until 120 "the benchmark pool's PGs to become active+clean" bench_pool_clean
}
# With --force (e.g. benchmarking a degraded cluster), active is enough.
bench_pool_clean() {
  local st want='"active\+clean"'
  ((${BENCH_FORCE:-0})) && want='"active[+"]'
  st=$(ceph_cmd pg ls-by-pool "$BENCH_POOL" -f json 2>/dev/null) || return 1
  grep -q '"state"' <<<"$st" || return 1
  ! grep -o '"state": *"[^"]*"' <<<"$st" | grep -Ev "$want" | grep -q .
}
bench_pool_delete() {
  if ceph_cmd osd pool ls 2>/dev/null | grep -qx "$BENCH_POOL"; then
    # The production profile keeps pool deletion off; allow it just for this.
    run ceph_cmd config set mon mon_allow_pool_delete true || true
    run ceph_cmd osd pool rm "$BENCH_POOL" "$BENCH_POOL" --yes-i-really-really-mean-it
    [[ $PROFILE == production ]] && { run ceph_cmd config rm mon mon_allow_pool_delete || true; }
  fi
}

# Snapshot of everything that explains a result.
BENCH_SNAPSHOT_CMDS=("versions" "status" "osd tree" "osd df" "osd pool ls detail" "config dump" "osd metadata")
bench_snapshot() {
  local rd=$1 c
  mkdir -p "$rd/cluster"
  for c in "${BENCH_SNAPSHOT_CMDS[@]}"; do
    # shellcheck disable=SC2086
    ceph_cmd $c >"$rd/cluster/${c// /_}.txt" 2>&1 || true
  done
  cp "$DATA_DIR/etc/ceph.conf" "$rd/cluster/" 2>/dev/null || true
  bench_host_info >"$rd/host.txt"
}
bench_host_info() {
  {
    echo "localceph $LOCALCEPH_VERSION, $(date -Is)"
    echo "image: $IMAGE"; echo
    uname -a; echo
    lscpu 2>/dev/null | grep -E '^(Model name|CPU\(s\)|Thread|Core|Socket|NUMA node|CPU max MHz)'; echo
    echo "governor: $(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null || echo unknown)"
    free -h; echo
    df -hT "$DATA_DIR"; echo
    lsblk -o NAME,MODEL,SIZE,ROTA,TYPE,FSTYPE 2>/dev/null
  } 2>&1
}

# add_result <test> <params> <MiB/s> <IOPS> <avg ms> <p99 ms>
add_result() {
  local line
  line=$(printf '%s\t' "$BENCH_BATCH" "$BENCH_TIME" "${BENCH_LABEL:--}" "$BENCH_RELEASE" "$BENCH_TOOL" "$1" "$2" \
    "${3:--}" "${4:--}" "${5:--}" "${6:--}" "$BENCH_OSDS" "$BENCH_BACKING" "$BENCH_SIZE")
  line+=$BENCH_DIR
  echo "$line" >>"$BENCH_DIR/summary.tsv"
  [[ $RESULTS_DIR == "$BENCH_DIR" ]] || echo "$line" >>"$RESULTS_DIR/summary.tsv"
}

num() { awk -v x="$1" 'BEGIN { if (x == "") print "-"; else printf "%.2f", x }'; }

# rados bench ----------------------------------------------------------------
bench_rados() {
  local tests=() t
  case ${BO[only]:+only}${BO[type]} in
    only*) tests=("${BO[only]}") ;;
    all)   tests=(write seq rand) ;;
    write) tests=(write) ;;
    seq)   tests=(write seq) ;;
    rand)  tests=(write rand) ;;
    *)     usage_err "--type must be write, seq, rand or all." ;;
  esac
  for t in "${tests[@]}"; do
    local args=(-p "$BENCH_POOL" "${BO[time]}" "$t" -t "${BO[threads]}")
    [[ $t == write ]] && args+=(-b "$(numfmt --from=iec "${BO[block-size]^^}")" --no-cleanup)
    # Each client keeps its own object list, so its reads find its writes.
    [[ -n $NODE ]] && args+=(--run-name "bench-$NODE")
    printf '%s── rados bench %s ──%s\n' "$C_BLD" "$t" "$C_RST"
    bench_container "$IMAGE" -- "rados bench ${args[*]}" | tee "$BENCH_DIR/rados-$t.txt"
    local f=$BENCH_DIR/rados-$t.txt bw iops lat maxlat
    bw=$(sed -n 's/^Bandwidth (MB\/sec): *//p' "$f")
    iops=$(sed -n 's/^Average IOPS: *//p' "$f")
    lat=$(sed -n 's/^Average Latency(s): *//p' "$f")
    add_result "rados $t" "bs=${BO[block-size]} threads=${BO[threads]} time=${BO[time]}s" \
      "$(num "$bw")" "$(num "$iops")" "$(num "$(awk -v l="$lat" 'BEGIN{ if (l != "") print l*1000 }')")" "-"
  done
}

# rbd bench ------------------------------------------------------------------
# librbd's writeback cache is turned off (rbd bench and fio), so writes are
# acknowledged by the OSDs and not by client memory.
rbd_prefill() { # <size> <image>: fill the image so reads hit real data, not holes
  printf '%s── pre-filling the image (%s sequential writes) ──%s\n' "$C_BLD" "$1" "$C_RST"
  bench_container "$IMAGE" -- "rbd bench --io-type write --io-pattern seq --io-size 4M --io-threads 16 --io-total $1 $BENCH_POOL/$2" \
    >"$BENCH_DIR/prefill.txt" 2>&1
}

# BENCH_PHASE: all (default), or prep then run, so that several clients
# pre-fill first and then all measure at the same time.
bench_prep() { [[ ${BENCH_PHASE:-all} != run ]]; }
bench_runs() { [[ ${BENCH_PHASE:-all} != prep ]]; }

bench_rbd() {
  case ${BO[io-type]} in write|read|readwrite) ;; *) usage_err "--io-type must be write, read or readwrite." ;; esac
  case ${BO[io-pattern]} in rand|seq) ;; *) usage_err "--io-pattern must be rand or seq." ;; esac
  local rimg=${RBD_IMG:-bench-img}
  if bench_prep; then
    run tool_cmd rbd create "$BENCH_POOL/$rimg" --size "${BO[image-size]}"
    if [[ ${BO[io-type]} != write ]]; then rbd_prefill "${BO[image-size]}" "$rimg"; fi
  fi
  bench_runs || return 0
  bench_wait_start
  local f=$BENCH_DIR/rbd.txt
  printf '%s── rbd bench %s %s ──%s\n' "$C_BLD" "${BO[io-pattern]}" "${BO[io-type]}" "$C_RST"
  bench_container "$IMAGE" -- "rbd bench --io-type ${BO[io-type]} --io-pattern ${BO[io-pattern]} \
    --io-size ${BO[io-size]} --io-threads ${BO[threads]} --io-total ${BO[io-total]} --rbd-cache=false $BENCH_POOL/$rimg" | tee "$f"
  # Final line: "elapsed: 10   ops: 262144   ops/sec: 26214.4   bytes/sec: 102 MiB/s"
  local last iops bw unit mib
  last=$(grep '^elapsed:' "$f" | tail -n 1)
  iops=$(sed -n 's/.*ops\/sec: *\([0-9.]*\).*/\1/p' <<<"$last")
  read -r bw unit < <(sed -n 's/.*bytes\/sec: *\([0-9.]*\) *\([KMGT]*i*B\)\/s.*/\1 \2/p' <<<"$last")
  case ${unit:-B} in
    B) mib=$(awk -v b="$bw" 'BEGIN{print b/1048576}') ;;
    KiB) mib=$(awk -v b="$bw" 'BEGIN{print b/1024}') ;;
    MiB) mib=$bw ;;
    GiB) mib=$(awk -v b="$bw" 'BEGIN{print b*1024}') ;;
    *) mib='' ;;
  esac
  local lat=''
  # Average latency from Little's law: threads / IOPS.
  [[ -n $iops ]] && lat=$(awk -v t="${BO[threads]}" -v i="$iops" 'BEGIN{ if (i > 0) print t / i * 1000 }')
  add_result "rbd ${BO[io-pattern]}-${BO[io-type]}" \
    "bs=${BO[io-size]} threads=${BO[threads]} total=${BO[io-total]}" "$(num "$mib")" "$(num "$iops")" "$(num "$lat")" "-"
}

# fio ------------------------------------------------------------------------
bench_fio() {
  local img fimg=${FIO_IMG:-fio-img}
  img=$(fio_image)
  case ${BO[rw]} in randwrite|randread|write|read|randrw|rw) ;; *) usage_err "--rw must be randwrite, randread, write, read, randrw or rw." ;; esac
  if bench_prep; then
    run tool_cmd rbd create "$BENCH_POOL/$fimg" --size "${BO[size]}"
    if [[ ${BO[rw]} == *read* || ${BO[rw]} == rw ]]; then
      printf '%s── pre-filling the image (%s sequential writes) ──%s\n' "$C_BLD" "${BO[size]}" "$C_RST"
      bench_container "$IMAGE" -- "rbd bench --io-type write --io-pattern seq --io-size 4M --io-threads 16 --io-total ${BO[size]} $BENCH_POOL/$fimg" \
        >"$BENCH_DIR/prefill.txt" 2>&1
    fi
  fi
  bench_runs || return 0
  local job=$BENCH_DIR/job.fio
  if [[ -n ${BO[job]} ]]; then
    [[ -f ${BO[job]} ]] || usage_err "fio job file not found: ${BO[job]}"
    cp "${BO[job]}" "$job"
  else
    cat >"$job" <<EOF
[global]
ioengine=rbd
clientname=admin
pool=\${POOL}
rbdname=\${RBDNAME}
rw=${BO[rw]}
bs=${BO[bs]}
iodepth=${BO[iodepth]}
numjobs=${BO[numjobs]}
runtime=${BO[time]}
time_based=1
ramp_time=5
group_reporting=1
direct=1

[localceph]
EOF
  fi
  bench_wait_start
  printf '%s── fio %s bs=%s iodepth=%s ──%s\n' "$C_BLD" "${BO[rw]}" "${BO[bs]}" "${BO[iodepth]}" "$C_RST"
  # CEPH_ARGS: librbd's writeback cache off, so fio measures the cluster.
  bench_container "$img" -v "$BENCH_DIR:/results:z" -e "POOL=$BENCH_POOL" -e "RBDNAME=$fimg" \
    -e "CEPH_ARGS=--rbd-cache=false" -- \
    'fio --output-format=normal,json --output=/results/fio.out /results/job.fio'
  # Split fio's combined output into text and JSON, then summarise.
  bench_container "$img" -v "$BENCH_DIR:/results:z" -- 'python3 - <<"EOF"
import json, re
# fio.out holds the startup lines, the JSON report ("{" ... "}" on their
# own lines), then the text report.
lines = open("/results/fio.out").read().split("\n")
a = lines.index("{")
b = lines.index("}", a)
open("/results/fio.json", "w").write("\n".join(lines[a:b + 1]) + "\n")
open("/results/fio.txt", "w").write("\n".join(lines[:a] + lines[b + 1:]))
j = json.loads("\n".join(lines[a:b + 1]))
job = j["jobs"][0]
for op in ("read", "write"):
    d = job[op]
    if d["io_bytes"] == 0:
        continue
    p99 = d["clat_ns"].get("percentile", {}).get("99.000000", 0) / 1e6
    print("%s\t%.2f\t%.2f\t%.3f\t%.3f" % (op, d["bw_bytes"] / 1048576, d["iops"], d["lat_ns"]["mean"] / 1e6, p99))
EOF' >"$BENCH_DIR/fio-summary.tsv"
  grep -v '^$' "$BENCH_DIR/fio.txt" | head -n 30
  local op bw iops lat p99
  while IFS=$'\t' read -r op bw iops lat p99; do
    add_result "fio ${BO[rw]} ($op)" "bs=${BO[bs]} iodepth=${BO[iodepth]} jobs=${BO[numjobs]} time=${BO[time]}s" \
      "$bw" "$iops" "$lat" "$p99"
  done <"$BENCH_DIR/fio-summary.tsv"
}

# s3 (warp) -------------------------------------------------------------------
warp_image() {
  local img=$C_warp_image
  if ! rt image inspect "$img" >/dev/null 2>&1; then
    printf '%spulling %s (first time only)...%s\n' "$C_DIM" "$img" "$C_RST" >&2
    run rt pull "$img" || die "Could not pull $img." "check your network, or set warp_image in the config"
  fi
  echo "$img"
}

# host:port of every running RGW, comma separated.
rgw_hosts() {
  local c hosts=()
  for c in $(our_containers rgw); do
    [[ $(container_state "${c#"$PREFIX"-}") == running ]] || continue
    hosts+=("$(rgw_reach_ip):$((C_rgw_port + ${c##*.}))")
  done
  (IFS=,; echo "${hosts[*]}")
}

bench_s3_cleanup() {
  rgwadmin_cmd bucket rm --bucket="$BENCH_BUCKET" --purge-objects >/dev/null 2>&1 || true
}

bench_s3() {
  case ${BO[op]} in put|get|mixed|delete|list|stat) ;; *) usage_err "--op must be put, get, mixed, delete, list or stat." ;; esac
  local hosts ak sk img
  hosts=${BO[rgw-hosts]:-$(rgw_hosts)}
  ak=${S3_AK:-$(state_get s3_access_key)}; sk=${S3_SK:-$(state_get s3_secret_key)}
  [[ -n $hosts && -n $ak ]] || usage_err "bench s3 needs a running RGW." "RGW=1 $0 up   (with --versions or --fresh: RGW=1 $0 bench s3 ...)"
  img=$(warp_image)
  local args=("${BO[op]}" --host "$hosts" --bucket "$BENCH_BUCKET" --obj.size "${BO[obj-size]}"
              --concurrent "${BO[concurrent]}" --duration "${BO[time]}s" --benchdata /results/warp)
  [[ ${BO[op]} != put ]] && args+=(--objects "${BO[objects]}")
  # Several hosts: this warp coordinates the warp clients on every host.
  [[ -n ${BO[warp-clients]:-} ]] && args+=(--warp-client "${BO[warp-clients]}")
  bench_wait_start
  printf '%s── warp %s obj.size=%s concurrent=%s on %s%s ──%s\n' "$C_BLD" "${BO[op]}" "${BO[obj-size]}" "${BO[concurrent]}" "$hosts" \
    "${BO[warp-clients]:+ from ${BO[warp-clients]}}" "$C_RST"
  rt rm -f "$BENCH_CNAME" >/dev/null 2>&1 || true
  # Keys go in the environment, not on the command line (visible in ps).
  rt run --rm --name "$BENCH_CNAME" --net=host -v "$BENCH_DIR:/results:z" -w /results \
    -e "WARP_ACCESS_KEY=$ak" -e "WARP_SECRET_KEY=$sk" "$img" "${args[@]}" </dev/null 2>&1 | tee "$BENCH_DIR/warp.txt"
  local data='' f
  for f in warp.json.zst warp.csv.zst; do
    if [[ -f $BENCH_DIR/$f ]]; then data=$f; break; fi
  done
  [[ -n $data ]] || die "warp did not save its results." "see $BENCH_DIR/warp.txt"
  rt run --rm -v "$BENCH_DIR:/results:z" "$img" analyze --json "/results/$data" >"$BENCH_DIR/warp.json" 2>>"$LOG" ||
    die "warp analyze failed." "see $LOG"
  bench_container "$IMAGE" -v "$BENCH_DIR:/results:z" -- 'python3 - <<"EOF"
import json, re
j = json.load(open("/results/warp.json"))
ops = j.get("by_op_type") or {"ALL": j["total"]}
# Whole-run latency: warp prints it per operation ("Report: PUT ...", then
# " * Reqs: Avg: 57.3ms, ..., 99%: 117.9ms"). The JSON only has it per
# time slice, and percentiles of slices cannot be combined.
def ms(v):
    n, unit = re.match(r"([0-9.]+)\s*(µs|us|ms|s)", v).groups()
    return float(n) * {"µs": 0.001, "us": 0.001, "ms": 1, "s": 1000}[unit]
text_lat = {}
current = None
for line in open("/results/warp.txt", encoding="utf-8", errors="replace"):
    m = re.match(r"Report: (\w+)\.", line)
    if m:
        current = m.group(1)
        continue
    m = re.search(r"Reqs: Avg: ([0-9.]+\s*\S+?s),.*?99%: ([0-9.]+\s*\S+?s),", line)
    if m and current and current not in text_lat:
        text_lat[current] = (ms(m.group(1)), ms(m.group(2)))
for name in sorted(ops):
    d = ops[name]
    t = d.get("throughput") or {}
    secs = t.get("measure_duration_millis", 0) / 1000
    if secs <= 0:
        continue
    mib = "%.2f" % (t["bytes"] / secs / 1048576) if t.get("bytes") else "-"
    reqs = [r.get("single_sized_requests") for v in (d.get("requests_by_client") or {}).values() for r in v]
    reqs = [r for r in reqs if r and r.get("requests")]
    n = sum(r["requests"] for r in reqs)
    if name in text_lat:
        avg, p99 = ("%.3f" % x for x in text_lat[name])
    else:
        # Fallback: request-weighted average; p99 unknown.
        avg = "%.3f" % (sum(r["dur_avg_millis"] * r["requests"] for r in reqs) / n) if n else "-"
        p99 = "-"
    print("%s\t%s\t%.2f\t%s\t%s\t%d" % (name, mib, t["ops"] / secs, avg, p99, d.get("total_errors", 0)))
EOF' >"$BENCH_DIR/warp-summary.tsv"
  local op bw iops lat p99 errs
  while IFS=$'\t' read -r op bw iops lat p99 errs; do
    add_result "s3 ${BO[op]} ($op)" "obj=${BO[obj-size]} concurrent=${BO[concurrent]}${BO[warp-clients]:+/client} time=${BO[time]}s rgws=$(tr -cd , <<<"$hosts" | wc -c | awk '{print $1+1}')" \
      "$bw" "$iops" "$lat" "$p99"
    ((errs == 0)) || echo "warp reported $errs failed $op requests: see warp.txt." >>"$BENCH_DIR/warnings.txt"
  done <"$BENCH_DIR/warp-summary.tsv"
}

# Table of summary.tsv rows. print_results <file> [batch]
print_results() {
  local f=$1 batch=${2:-}
  [[ -s $f ]] || { info "No results yet."; return 0; }
  awk -F'\t' -v b="$batch" 'NR == 1 { next }
    b == "" || $1 == b { printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n", substr($2, 1, 16), $3, $4, $6, $8, $9, $10, $11, $13 }' "$f" |
    { printf 'Time\tLabel\tRelease\tTest\tMiB/s\tIOPS\tAvg ms\tp99 ms\tOSDs on\n'; cat; } | column -t -s $'\t' | sed 's/^/  /'
}

confirm_destroy() { # <why>
  ((BENCH_YES)) && return 0
  [[ -t 0 ]] || usage_err "$1 deletes the current cluster and needs confirmation." "add --yes"
  [[ -f $STATE_FILE ]] || return 0
  read -r -p "$1 deletes the current cluster ($DATA_DIR). Type 'yes' to continue: " a
  [[ $a == yes ]] || { info "Cancelled."; exit "$EX_ERR"; }
}

# Rebuild the cluster with the same settings: purge, then up.
rebuild_cluster() { # [release]
  local v=${1:-}
  local prof=()
  prof=(--profile "$PROFILE")
  [[ -n $LAYOUT ]] && prof+=(--layout "$LAYOUT")
  info "Rebuilding the cluster${v:+ with $v} ..."
  "$0" purge --yes >/dev/null
  local rc=0
  if [[ -n $v ]]; then
    VERSION=$v IMAGE='' "$0" up --wait-healthy "${prof[@]}" | sed -n 's/^\(\[[0-9]\)/  \1/p' || rc=$?
  else
    "$0" up --wait-healthy "${prof[@]}" | sed -n 's/^\(\[[0-9]\)/  \1/p' || rc=$?
  fi
  ((rc == 0)) || DIE_CODE=$rc die "The cluster did not come up healthy${v:+ on $v}." "see $LOG"
  LOG=$DATA_DIR/localceph.log
}

cmd_bench() {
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
  local fresh=0 keep=0 force=0 versions='' k keys pass=()
  BENCH_YES=0 BENCH_LABEL=${BENCH_LABEL:-}
  local -n keys_ref="BENCH_KEYS_$tool"
  keys=" $keys_ref "
  while (($# > 0)); do
    case $1 in
      --fresh)       fresh=1 ;;
      --keep)        keep=1; pass+=("$1") ;;
      --force)       force=1; pass+=("$1") ;;
      -y|--yes)      BENCH_YES=1 ;;
      --versions)    (($# > 1)) || usage_err "--versions needs a list, e.g. umbrella,tentacle."; versions=$2; shift ;;
      --versions=*)  versions=${1#*=} ;;
      --label)       (($# > 1)) || usage_err "--label needs text."; BENCH_LABEL=$2; shift ;;
      --label=*)     BENCH_LABEL=${1#*=} ;;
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
  BENCH_FORCE=$force

  RESULTS_DIR=$(realpath -m "$C_results_dir")
  mkdir -p "$RESULTS_DIR"
  [[ -s $RESULTS_DIR/summary.tsv ]] || echo "$SUMMARY_HEADER" >"$RESULTS_DIR/summary.tsv"
  export LOCALCEPH_BATCH=${LOCALCEPH_BATCH:-$(date +%Y%m%d-%H%M%S)}
  BENCH_BATCH=$LOCALCEPH_BATCH

  if [[ -n $versions ]]; then
    [[ -z $C_image && -z ${IMAGE_ENV:-} ]] || usage_err "--versions cannot be used with an 'image' setting." "remove image from the config"
    local v list=()
    for v in ${versions//,/ }; do
      [[ -n ${RELEASE_TAGS[${v,,}]:-} ]] || usage_err "Unknown release '$v' in --versions." "use: ${!RELEASE_TAGS[*]}"
      list+=("${v,,}")
    done
    confirm_destroy "--versions"
    for v in "${list[@]}"; do
      printf '\n%s══ %s (%s) ══%s\n' "$C_BLD" "$v" "${RELEASE_TAGS[$v]}" "$C_RST"
      rebuild_cluster "$v"
      BENCH_LABEL=${BENCH_LABEL:-} PROFILE=$PROFILE LAYOUT=${LAYOUT:-} "$0" bench "$tool" "${pass[@]}" ||
        die "bench $tool failed on $v." "see the output above"
    done
    printf '\n%sComparison%s\n' "$C_BLD" "$C_RST"
    print_results "$RESULTS_DIR/summary.tsv" "$BENCH_BATCH"
    echo
    info "All results: $RESULTS_DIR"
    return 0
  fi

  if ((fresh)); then
    confirm_destroy "--fresh"
    rebuild_cluster
  fi

  require_cluster
  [[ -n $(running_mon) ]] || DIE_CODE=$EX_DOWN die "The cluster is not running." "$0 up"
  IMAGE=$(state_get image)
  volumes
  if strict && [[ $(osd_backing) != disk ]] && ((!IGNORE_CHECKS)); then
    usage_err "Profile $PROFILE: this cluster has OSDs on image files, which measure the host filesystem." "purge, then up with osd_devices set (or --profile dev)"
  fi
  local h
  h=$(current_health)
  if [[ $h != HEALTH_OK ]] && ((!force)); then
    ceph_cmd health detail 2>/dev/null | head -n 10 | sed 's/^/  /' >&2 || true
    DIE_CODE=$(health_exit_code "$h") die "The cluster is $h, which would skew the results." "fix it, or run with --force"
  fi

  BENCH_TOOL=$tool
  BENCH_TIME=$(date -Is)
  BENCH_RELEASE=$(release_name "$IMAGE")
  BENCH_OSDS=$(existing_osds | count_lines)
  BENCH_BACKING=$(osd_backing)
  BENCH_DIR=$RESULTS_DIR/$(date +%Y%m%d-%H%M%S)-$tool-$BENCH_RELEASE
  mkdir -p "$BENCH_DIR"
  printf '%q ' "$0" bench "$tool" "${pass[@]}" >"$BENCH_DIR/command.txt"; echo >>"$BENCH_DIR/command.txt"
  echo "$SUMMARY_HEADER" >"$BENCH_DIR/summary.tsv"

  if [[ $tool == s3 ]]; then
    # RGW keeps objects in its own pools, created with the default size.
    # The data pool appears only with the first object: until then, use the default.
    BENCH_SIZE=$({ ceph_cmd osd pool get default.rgw.buckets.data size -f json 2>/dev/null || true; } |
      sed -n 's/.*"size": *\([0-9]*\).*/\1/p')
    [[ -n $BENCH_SIZE ]] || BENCH_SIZE=$(ceph_cmd config get mon osd_pool_default_size 2>/dev/null || true)
    bench_s3_cleanup
    printf 'S3 bucket %s on %s OSDs (%s), pool size %s\n' "$BENCH_BUCKET" "$BENCH_OSDS" "$BENCH_BACKING" "$BENCH_SIZE"
  else
    printf 'Preparing pool %s (pg_num %s) ... ' "$BENCH_POOL" "${BO[pg-num]}"
    bench_pool_create "$tool"
    BENCH_SIZE=$(ceph_cmd osd pool get "$BENCH_POOL" size -f json 2>/dev/null | sed -n 's/.*"size": *\([0-9]*\).*/\1/p')
    printf '%sok%s  (size %s, %s OSDs on %s)\n' "$C_GRN" "$C_RST" "$BENCH_SIZE" "$BENCH_OSDS" "$BENCH_BACKING"
  fi
  bench_snapshot "$BENCH_DIR"
  {
    [[ $h == HEALTH_OK ]] || echo "The cluster was $h when the run started (--force): numbers reflect a degraded cluster."
    bench_warnings
  } >"$BENCH_DIR/warnings.txt"
  local w
  while read -r w; do warn "$w"; done <"$BENCH_DIR/warnings.txt"
  echo

  # Delete the pool / bucket even if the benchmark fails or is interrupted.
  trap 'rt rm -f "$BENCH_CNAME" >/dev/null 2>&1 || true' EXIT
  if ((!keep)); then
    trap 'bench_pool_delete >/dev/null 2>&1 || true; bench_s3_cleanup; rt rm -f "$BENCH_CNAME" >/dev/null 2>&1 || true' EXIT
  fi
  trap 'exit 130' INT
  trap 'exit 143' TERM
  "bench_$tool"

  echo
  printf '%sResults%s (%s)\n' "$C_BLD" "$C_RST" "$BENCH_DIR"
  print_results "$BENCH_DIR/summary.tsv"
  if [[ -s $BENCH_DIR/warnings.txt ]]; then
    printf '%sCaveats:%s\n' "$C_YLW" "$C_RST"
    sed 's/^/  - /' "$BENCH_DIR/warnings.txt"
  fi
}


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
  (($# > 0)) || usage_err "Which daemon?" "e.g. osd.3, mon.node2, rgw.node1.0, a type like 'osd', host:node2, or 'all' (see: $0 status)"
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
  [[ $name != @(all|mon|mgr|osd|rgw|host:*) && $(wc -l <<<"$m") == 1 ]] || usage_err "logs shows one daemon, e.g. $0 logs osd.3"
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
      eps=$(rgw_endpoints | sed 's#^http://##' | paste -sd, -)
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

# --------------------------------------------------------------- collect ---

# Every secret this cluster knows: cephx keys (from the cluster and the
# keyring files) and the S3 credentials. One per line.
known_secrets() {
  {
    if [[ -n $(running_mon) ]]; then
      ceph_cmd auth ls 2>/dev/null | sed -n 's/^[[:space:]]*key:[[:space:]]*//p' || true
    fi
    find "$DATA_DIR" -name '*keyring' -type f -exec sed -n 's/^[[:space:]]*key[[:space:]]*=[[:space:]]*//p' {} + 2>/dev/null || true
    state_get s3_access_key
    state_get s3_secret_key
  } | sed 's/[[:space:]]*$//' | grep -E '^[A-Za-z0-9+/=]{16,}$' | sort -u || true
}

# redact_dir <dir>: remove secrets from every file below dir.
redact_dir() {
  local d=$1 k
  # 1. Exact values we know about. Base64 never contains '|'.
  while read -r k; do
    [[ -n $k ]] || continue
    { grep -rlF -e "$k" "$d" 2>/dev/null || true; } | xargs -r sed -i "s|$k|<redacted>|g"
  done < <(if [[ -z ${KNOWN_SECRETS_DONE:-} ]]; then known_secrets; fi)
  # 2. Anything else that looks like a key or credential.
  find "$d" -type f -exec sed -i -E \
    -e 's/(^|[[:space:]"])(key|secret|cephx_secret)([[:space:]"]*[=:][[:space:]"]*)[A-Za-z0-9+\/]{20,}={0,2}/\1\2\3<redacted>/g' \
    -e 's/("(access_key|secret_key)"[[:space:]]*:[[:space:]]*)"[^"]*"/\1"<redacted>"/g' \
    -e 's/(--(access-key|secret|secret-key)=)[^ ]*/\1<redacted>/g' {} +
}

cmd_collect() {
  require_cluster
  local out=${OPT_OUTPUT:-./localceph-collect-$(date +%Y%m%d-%H%M%S).tar.gz}
  local tmp d c
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/localceph-collect.XXXXXX")
  d=$tmp/localceph-collect
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" EXIT
  mkdir -p "$d"/{ceph,logs,host,config}
  printf 'Collecting ... '
  if [[ -n $(running_mon) ]]; then
    local cmds=("status" "health detail" "report" "versions" "mon dump" "mgr dump"
                "osd tree" "osd df" "osd dump" "osd pool ls detail" "df detail"
                "pg stat" "pg dump_stuck" "config dump" "crash ls" "auth ls" "fs ls")
    for c in "${cmds[@]}"; do
      # shellcheck disable=SC2086
      ceph_cmd $c >"$d/ceph/${c// /_}.txt" 2>&1 || true
    done
  else
    echo "no monitor running" >"$d/ceph/NOT_RUNNING"
  fi
  for c in $(our_containers); do
    rt logs "$c" >"$d/logs/${c#"$PREFIX"-}.log" 2>&1 || true
    rt inspect "$c" >"$d/logs/${c#"$PREFIX"-}.inspect.json" 2>&1 || true
  done
  {
    echo "localceph $LOCALCEPH_VERSION"; date -Is; echo
    uname -a; echo; cat /etc/os-release 2>/dev/null; echo
    nproc; free -h; echo; df -h "$DATA_DIR"; echo; lsblk 2>/dev/null
  } >"$d/host/summary.txt" 2>&1
  rt version >"$d/host/runtime-version.txt" 2>&1 || true
  rt info >"$d/host/runtime-info.txt" 2>&1 || true
  cp "$DATA_DIR/etc/ceph.conf" "$d/config/" 2>/dev/null || true
  [[ -n ${CONFIG_FILE:-} ]] && cp "$CONFIG_FILE" "$d/config/" 2>/dev/null
  grep -Ev '^s3_(access|secret)_key=' "$STATE_FILE" >"$d/config/state" || true
  cp "$LOG" "$d/config/localceph.log" 2>/dev/null || true
  redact_dir "$d"
  tar -czf "$out" -C "$tmp" localceph-collect
  rm -rf "$tmp"
  printf '%sok%s\n' "$C_GRN" "$C_RST"
  info "Wrote $out ($(du -h "$out" | cut -f1)). Keys and S3 credentials are removed."
}

cmd_profiles() {
  local p
  echo "Profiles: settings and checks (--profile NAME, or profile = NAME; default dev):"
  for p in "${PROFILE_NAMES[@]}"; do
    printf '  %-11s %s\n' "$p" "$(profile_desc "$p")"
  done
  echo
  echo "Layouts: daemon counts on one host (--layout NAME, or layout = NAME):"
  for p in "${LAYOUTS[@]}"; do
    printf '  %-11s %s\n' "$p" "$(layout_desc "$p")"
    printf '  %-11s %s%s%s\n' "" "$C_DIM" "$(layout_text "$p")" "$C_RST"
  done
  echo
  echo "A layout can also be a file: --layout ./my-test.conf (same format as localceph.conf)."
}

cmd_down() {
  local list
  list=$(our_containers)
  [[ -n $list ]] || { info "Nothing is running."; return 0; }
  # Stop OSDs from being marked out (and data from rebalancing) while down.
  [[ -n $(running_mon) ]] && ceph_cmd osd set noout >/dev/null 2>&1 || true
  local t c
  for t in rgw osd mgr mon; do
    for c in $(our_containers "$t"); do
      printf 'Stopping %-22s' "$c"
      run rt stop -t 30 "$c" || true
      printf '%sok%s\n' "$C_GRN" "$C_RST"
    done
  done
  info "Stopped. Data is kept in $DATA_DIR. Start again with: $0 up"
}

cmd_purge() {
  local yes=0 a
  ((OPT_YES)) && yes=1
  [[ $FORCE == 1 ]] && yes=1
  if [[ -e $DATA_DIR && ! -f $STATE_FILE && -n $(ls -A "$DATA_DIR" 2>/dev/null) ]]; then
    die "$DATA_DIR does not look like a localceph data directory. Refusing to delete it."
  fi
  local list devs
  list=$(our_containers)
  devs=$(cat "$DATA_DIR"/osd/ceph-*/localceph-device 2>/dev/null || true)
  if [[ -z $list && ! -e $DATA_DIR ]]; then
    info "Nothing to purge."; return 0
  fi
  if ((!yes)) && [[ ! -t 0 ]]; then
    usage_err "purge needs confirmation, but there is no terminal to ask on." "$0 purge --yes"
  fi
  if ((!yes)); then
    echo "This deletes the cluster permanently:"
    [[ -n $list ]] && echo "  containers: $(echo "$list" | paste -sd' ' -)"
    echo "  data:       $DATA_DIR"
    [[ -n $devs ]] && echo "  and ERASES disks: $(echo "$devs" | paste -sd' ' -)"
    read -r -p "Type 'yes' to continue: " a
    [[ $a == yes ]] || { info "Cancelled."; return 1; }
  fi
  local c
  for c in $list; do run rt rm -f -t 5 "$c" || true; done
  local d
  for d in $devs; do
    if ((EUID == 0)) && [[ -b $d ]]; then
      info "Erasing $d"
      run wipefs -a "$d" || true
      run dd if=/dev/zero of="$d" bs=1M count=100 oflag=direct || true
    fi
  done
  LOG=/dev/null   # the log lives in DATA_DIR, which is going away
  if [[ -e $DATA_DIR ]]; then
    # Files written by containers may not be owned by us (docker), so try
    # a plain delete and fall back to deleting from inside a container.
    if ! rm -rf "$DATA_DIR" 2>/dev/null; then
      local img
      img=$(state_get image)
      run rt run --rm -v "$DATA_DIR:/d:z" --entrypoint bash "$img" -c 'rm -rf /d/* /d/.[!.]*' || true
      rm -rf "$DATA_DIR"
    fi
  fi
  info "Purged."
}

cmd_logs() {
  [[ -n ${1:-} ]] || die "Which daemon?" "e.g. $0 logs osd.0   (see: $0 status)"
  local name=${1#"$PREFIX"-}; shift
  [[ $(container_state "$name") != absent ]] || die "No daemon named $name." "see: $0 status"
  exec "$RT" logs "$@" "$(cname "$name")"
}

cmd_ceph() {
  local m
  m=$(running_mon)
  [[ -n $m ]] || DIE_CODE=$EX_DOWN die "No monitor is running." "$0 up"
  local tty=()
  [[ -t 0 && -t 1 ]] && tty=(-t)
  exec "$RT" exec -i "${tty[@]}" "$m" ceph "$@"
}

cmd_shell() {
  local m
  m=$(running_mon)
  [[ -n $m ]] || DIE_CODE=$EX_DOWN die "No monitor is running." "$0 up"
  exec "$RT" exec -it "$m" bash
}

cmd_init() {
  local f=./localceph.conf
  [[ -e $f && $FORCE != 1 ]] && die "$f already exists." "edit it, or run with FORCE=1 to overwrite"
  cat >"$f" <<'EOF'
# localceph.conf - settings for localceph.sh
# Format: key = value. Environment variables MON, MGR, OSD, RGW, VERSION,
# IMAGE, RUNTIME and DATA_DIR override the matching setting here.

# What the cluster is for (run 'localceph.sh check' to see what it requires):
#   dev        relaxed settings; problems are warnings
#   benchmark  real disks, no debug logging, enough failure domains
#   production Ceph defaults, 3+ hosts, odd MONs (3+), managers
profile = dev

# Number of each daemon.
mon = 1
mgr = 1
osd = 1
rgw = 0

# Ceph release: umbrella (v21), tentacle (v20) or squid (v19).
version = umbrella
# Or an exact image, which overrides version:
# image = quay.io/ceph/ceph:v21.2.0

# Container runtime: podman or docker (default: podman if installed).
# runtime = podman

# Where cluster data lives (default: ~/.local/share/localceph, or
# /var/lib/localceph as root).
# data_dir = /var/lib/localceph

# OSD storage. One disk per OSD, in order. Disks need root (sudo) and must
# be empty unless FORCE=1. OSDs without a disk use an image file in data_dir.
# osd_devices = /dev/sdb, /dev/sdc, /dev/sdd
osd_size = 10G

# Memory per OSD daemon (Ceph default is 4G).
# osd_memory_target = 2G

# Replicas per pool. auto = number of OSDs, at most 3.
pool_size = auto

# Network. Use the machine's LAN IP to reach the cluster from elsewhere.
host_ip = 127.0.0.1
# public_network = 127.0.0.1/32

# Ports. Monitor i uses mon_port+i (msgr2) and mon_v1_port+i (msgr1).
# RGW i listens on rgw_port+i.
mon_port = 3300
mon_v1_port = 6789
rgw_port = 8080

# Where S3 (RGW) listens. Empty: host_ip, like the rest of Ceph. 0.0.0.0:
# every address of the machine, so other machines can use S3 while Ceph
# itself stays on host_ip. Takes effect at the next 'up'.
# rgw_bind = 0.0.0.0

# Host name for virtual-hosted style S3 (http://<bucket>.<name>:port/key),
# which some clients need (LMCache, AWS SDKs with path style off). Empty:
# path style only. <bucket>.<name> must resolve: *.localhost does on most
# Linux. Takes effect at the next 'up' (recreates the RGW containers).
# rgw_dns_name = localhost

# S3 user created when RGW is enabled.
s3_user = localceph

# Pools to create on 'up', as name or name:application. Application 'rbd'
# also runs 'rbd pool init'.
# pools = rbd:rbd, mydata:rgw

# ---- Benchmarking ----
# One DB/WAL device (or partition) per OSD, in the same order as osd_devices.
# Use '-' to skip an OSD. Needs root.
# osd_db_devices = /dev/nvme0n1p1, /dev/nvme0n1p2, /dev/nvme0n1p3
# Pin each OSD to CPUs, in OSD order. Needs root (or cgroup cpuset delegation).
# osd_cpus = 0-3, 4-7, 8-11
# Extra Ceph settings, written to ceph.conf [global]. Restart daemons to apply.
# ceph_options = osd_op_num_shards=8, bluestore_cache_autotune=false
# Where 'bench' saves results.
results_dir = ./localceph-results
# S3 benchmark tool image for 'bench s3' (pinned, so runs are repeatable).
# warp_image = docker.io/minio/warp:v1.3.1

# ---- Several hosts ----
# Run localceph here; it sets up each host over SSH (key login, and root or
# passwordless sudo). Counts below are per host; mon/mgr/osd/rgw above are
# ignored when hosts is set.
# hosts = node1=192.168.1.11, node2=192.168.1.12, node3=192.168.1.13
# per_host = mon=1 mgr=1 osd=4 rgw=1
# ssh_user = root
# ssh_sudo = auto                 # auto: sudo unless ssh_user is root
# cluster_network = 10.0.0.0/24   # optional replication network
# A host that differs: <host>.<setting> (osd_devices, osd_db_devices,
# osd_cpus, data_dir, mon, mgr, osd, rgw).
# node3.osd_devices = /dev/sdb, /dev/sdc, /dev/sdd, /dev/sde
EOF
  info "Wrote $f"
}

usage() {
  cat <<EOF
localceph.sh $LOCALCEPH_VERSION - a disposable Ceph cluster on one machine or a few.
For development, QA and benchmarking.

Usage: [MON=n] [MGR=n] [OSD=n] [RGW=n] $0 [command]

Cluster:
  check           Pre-flight check for the profile; changes nothing (exit 7 on failure)
  up              Check, then create the cluster or start it again (default command)
                    --profile dev|benchmark|production   strictness (default dev)
                    --layout NAME|FILE    use a built-in layout or config file
                    --ignore-checks       go ahead even if a check fails
                    --wait-healthy        fail (exit 5) unless HEALTH_OK in time
                    --timeout SECONDS     for --wait-healthy (default 300)
  down            Stop all daemons, keep data
  status [--json] Show daemons, cluster health and endpoints
  info [--json]   Show endpoints and S3 keys
  wait [--timeout SECONDS]   Wait for HEALTH_OK (default 300s)
  purge [--yes]   Delete the cluster and all its data
  init            Write a commented localceph.conf here
  profiles        List profiles and layouts

Benchmarks (see: $0 bench --help):
  bench rados|rbd|fio|s3 [options]   Run a benchmark, save results
  bench results                   Show all saved results

Tools:
  ceph <args>     Run a ceph command, e.g. '$0 ceph osd tree'
  shell           Open a shell with the ceph tools
  logs <daemon>   Show a daemon's log, e.g. '$0 logs osd.0 -f'
  collect [-o FILE]  Bundle status, logs and config for a bug report
  ui [--port N]   Web UI (beta) on 127.0.0.1 (default 8090); prints the SSH tunnel to use
  config [show]   Show the config file; 'config set osd=3 rgw=1', 'config unset rgw'
  probe ADDR      Can this machine log in to ADDR (key, sudo)? Lists its disks
  ssh-setup ADDR  Install this machine's SSH key on ADDR (asks the password once);
                  --user U, --sudo (also allow sudo without a password there)

Failure testing (daemon: osd.1, mon.b, rgw.0, mgr.a, a type like osd, or all;
on several hosts also mon.node2, rgw.node2.0, or host:node2 for a whole host):
  stop <daemon>...     Stop gracefully
  kill <daemon>...     Kill abruptly (SIGKILL; --signal SIG for another)
  start <daemon>...    Start again and wait until it rejoins the cluster
  restart <daemon>...  Restart and wait until it rejoins
                         --wait / --no-wait, --timeout SECONDS (default 120)
                         stop/kill wait only with --wait

Exit codes:
  0 ok / HEALTH_OK   1 error   2 bad usage   3 HEALTH_WARN   4 HEALTH_ERR
  5 timed out        6 no cluster or no monitor running   7 pre-flight failed

Settings come from built-in defaults, then the first config file found
(\$CONFIG, ./localceph.conf, ~/.config/localceph/localceph.conf,
/etc/localceph/localceph.conf), then environment variables.

Other environment variables:
  VERSION=umbrella|tentacle|squid   IMAGE=<image>   DATA_DIR=<dir>
  RUNTIME=podman|docker   FORCE=1 (erase disks, skip prompts)
  DEBUG=mon,osd,rgw,mgr|all (verbose daemon logs)
  PROFILE=dev|benchmark|production   LAYOUT=<name|file>

Several hosts: set 'hosts' and 'per_host' in the config file (see '$0 init');
then check, up, status, info, ceph, wait, down and purge act on every host.
  add-host NAME=ADDR [--osd N --mon N --mgr N --rgw N --devices LIST]
                  Add it to hosts in the config, then up (--check-only: check only)
  remove-host NAME [--yes] [--timeout S]   Move its data to the other hosts,
                  then remove its daemons and wipe it (default timeout 3600s)

Examples:
  $0                                 1 MON, 1 MGR, 1 OSD
  MON=3 OSD=3 RGW=1 $0 up            3 MONs, 3 OSDs, S3 on :8080
  VERSION=squid OSD=3 $0 up          use Ceph Squid
  $0 up --layout ha --wait-healthy   CI: 3 MONs, fail unless healthy
  $0 check --profile benchmark       what would block a benchmark run?
  $0 kill osd.1 && $0 wait --timeout 60; echo \$?   expect 5 (degraded)
EOF
}

# ----------------------------------------------- config file edits ---
#
# add-host and remove-host keep 'hosts' in the config file in step with the
# cluster. The old file is kept as <config>.bak.

config_editable() {
  [[ -z ${HOSTS:-} ]] || usage_err "hosts comes from the HOSTS environment variable, so localceph cannot edit it." "set hosts in the config file instead"
  [[ -n ${CONFIG_FILE:-} && -f $CONFIG_FILE && -w $CONFIG_FILE ]] || usage_err "No config file to edit (${CONFIG_FILE:-none found})." "$0 init writes one"
  grep -qiE '^[[:space:]]*hosts[[:space:]]*=' "$CONFIG_FILE" || usage_err "$CONFIG_FILE has no 'hosts =' line." "add one, e.g. hosts = node1=192.168.1.11"
}

# config_rewrite <new hosts value> <host whose name.* lines to drop, or ''> [lines to append...]
config_rewrite() {
  local new=$1 drop=$2; shift 2
  cp -p "$CONFIG_FILE" "$CONFIG_FILE.bak"
  awk -v new="$new" -v drop="$drop" '
    !done && tolower($0) ~ /^[[:space:]]*hosts[[:space:]]*=/ {
      c = ""; i = index($0, "#"); if (i) c = "   " substr($0, i)
      print "hosts = " new c; done = 1; next }
    drop != "" && tolower($0) ~ ("^[[:space:]]*" drop "\\.") { next }
    { print }' "$CONFIG_FILE.bak" >"$CONFIG_FILE.tmp"
  local l
  for l in "$@"; do echo "$l" >>"$CONFIG_FILE.tmp"; done
  cat "$CONFIG_FILE.tmp" >"$CONFIG_FILE"
  rm -f "$CONFIG_FILE.tmp"
}

# Items of hosts, refusing unnamed ones (their names depend on position).
named_host_items() {
  local item
  while read -r item; do
    [[ $item == - ]] && continue
    [[ $item == *=* ]] || usage_err "hosts has an address without a name ($item), so changing it would rename other hosts." \
      "write every host as name=address in $CONFIG_FILE"
    echo "$item"
  done < <(split_list "$C_hosts")
}

# Drop <name> from hosts in the config file, if it is there.
config_drop_host() {
  local name=$1 items=() item keep=() found=0
  [[ -n ${HOSTS:-} || -z ${CONFIG_FILE:-} || ! -w ${CONFIG_FILE:-/} ]] && return 1
  grep -qiE '^[[:space:]]*hosts[[:space:]]*=' "$CONFIG_FILE" || return 1
  mapfile -t items < <(named_host_items 2>/dev/null) || return 1
  for item in "${items[@]}"; do
    if [[ ${item%%=*} == "$name" ]]; then found=1; else keep+=("$item"); fi
  done
  ((found)) || return 1
  ((${#keep[@]})) || return 1
  config_rewrite "$(IFS=,; echo "${keep[*]}" | sed 's/,/, /g')" "$name"
}

# add-host <name>=<address> [--mon N] [--mgr N] [--osd N] [--rgw N]
#          [--devices LIST] [--check-only] [--ignore-checks]
# Adds the host to 'hosts' in the config file, then runs up (or only check).
cmd_add_host() {
  local spec='' check_only=0 extra=() lines=() k v
  local -A cnt=()
  while (($# > 0)); do
    case $1 in
      --mon|--mgr|--osd|--rgw) (($# > 1)) || usage_err "$1 needs a number."; is_num "$2" || usage_err "$1 needs a number."; cnt[${1#--}]=$2; shift ;;
      --mon=*|--mgr=*|--osd=*|--rgw=*) k=${1%%=*} v=${1#*=}; is_num "$v" || usage_err "$k needs a number."; cnt[${k#--}]=$v ;;
      --devices) (($# > 1)) || usage_err "--devices needs a list."; cnt[devices]=$2; shift ;;
      --devices=*) cnt[devices]=${1#*=} ;;
      --check-only) check_only=1 ;;
      --ignore-checks) extra+=(--ignore-checks) ;;
      -y|--yes) ;;
      -*) usage_err "Unknown option: $1" "see: $0 --help" ;;
      *) [[ -z $spec ]] || usage_err "add-host takes one host." ; spec=$1 ;;
    esac
    shift
  done
  [[ $spec == *=* ]] || usage_err "add-host needs name=address." "e.g. $0 add-host node4=192.168.1.14 --osd 4"
  local name=${spec%%=*} addr=${spec#*=}
  [[ $name =~ ^[a-z][a-z0-9-]{0,30}$ ]] || usage_err "Host name '$name' is not valid." "lowercase letters, digits and '-'"
  [[ $addr =~ ^[A-Za-z0-9.:-]+$ ]] || usage_err "Address '$addr' is not valid."
  [[ -z ${cnt[devices]:-} || ${cnt[devices]} =~ ^[A-Za-z0-9/_.,:\ -]+$ ]] || usage_err "--devices: '${cnt[devices]}' is not a list of paths."
  ((${cnt[mon]:-0} <= 1 && ${cnt[mgr]:-0} <= 1)) || usage_err "At most 1 MON and 1 MGR per host."
  config_editable
  local items=() item
  mapfile -t items < <(named_host_items)
  for item in "${items[@]}"; do
    [[ ${item%%=*} != "$name" ]] || usage_err "$name is already in hosts."
    [[ ${item#*=} != "$addr" ]] || usage_err "$addr is already in hosts (${item%%=*})."
  done
  for k in mon mgr osd rgw; do [[ -n ${cnt[$k]:-} ]] && lines+=("$name.$k = ${cnt[$k]}"); done
  [[ -n ${cnt[devices]:-} ]] && lines+=("$name.osd_devices = ${cnt[devices]}")
  local new
  new=$(IFS=,; echo "${items[*]},$spec" | sed 's/,/, /g')
  local self
  self=$(realpath "$0")
  if ((check_only)); then
    # Check against a copy, so nothing changes.
    local real=$CONFIG_FILE copy rc=0
    copy=$(dirname "$CONFIG_FILE")/.localceph-check.$$.conf
    cp -p "$real" "$copy"
    CONFIG_FILE=$copy
    config_rewrite "$new" '' "${lines[@]}"
    rm -f "$copy.bak"
    CONFIG_FILE=$real
    CONFIG=$copy bash "$self" check || rc=$?
    rm -f "$copy"
    exit "$rc"
  fi
  config_rewrite "$new" '' ${lines[@]+"# added by add-host, $(date +%F)"} "${lines[@]}"
  info "Added $name ($addr) to hosts in $CONFIG_FILE (previous version: $CONFIG_FILE.bak)."
  local rc=0
  CONFIG=$CONFIG_FILE bash "$self" up "${extra[@]}" || rc=$?
  ((rc == 0)) || warn "$name stays in hosts. Fix the problem and run '$0 up' again, or take $name out of hosts."
  exit "$rc"
}

# config [show] [--json] | config set KEY=VALUE... | config unset KEY...
# Read or change the config file. set creates one when there is none
# (~/.config/localceph/localceph.conf). The old file is kept as .bak, and
# a change that leaves the config unreadable is undone.
CONFIG_EDITABLE=(mon mgr osd rgw version profile osd_devices osd_db_devices osd_size osd_memory_target
                 pool_size public_network cluster_network host_ip rgw_port rgw_bind rgw_dns_name mon_port mon_v1_port
                 data_dir results_dir hosts per_host ssh_user ssh_sudo ssh_command s3_user pools
                 ceph_options osd_cpus runtime image warp_image layout)

config_key_ok() {
  local k=$1
  if [[ $k == *.* ]]; then
    [[ ${k%%.*} =~ ^[a-z][a-z0-9-]{0,30}$ && " ${NODE_KEYS[*]} " == *" ${k#*.} "* ]]
  else
    [[ " ${CONFIG_EDITABLE[*]} " == *" $k "* ]]
  fi
}

# config_edit <file> <key> [value]: replace (or append) the key's line; no value: delete it.
config_edit() {
  local f=$1 k=$2
  K=$k V=${3-} SET=$(( $# > 2 )) awk '
    BEGIN { k = tolower(ENVIRON["K"]); done = 0 }
    {
      line = $0; sub(/#.*/, "", line)
      if (match(line, /^[ \t]*[A-Za-z0-9_.-]+[ \t]*=/)) {
        key = line; sub(/^[ \t]*/, "", key); sub(/[ \t]*=.*/, "", key)
        if (tolower(key) == k) {
          if (ENVIRON["SET"] == 1 && !done) { c = ""; i = index($0, "#"); if (i) c = "   " substr($0, i); print ENVIRON["K"] " = " ENVIRON["V"] c; done = 1 }
          next
        }
      }
      print
    }
    END { if (ENVIRON["SET"] == 1 && !done) print ENVIRON["K"] " = " ENVIRON["V"] }' "$f" >"$f.tmp"
  cat "$f.tmp" >"$f"
  rm -f "$f.tmp"
}

config_show_json() {
  local -A vals=()
  local line key val first=1 out='' k
  if [[ -n ${CONFIG_FILE:-} && -f $CONFIG_FILE ]]; then
    while IFS= read -r line || [[ -n $line ]]; do
      line=${line%%#*}
      [[ $line =~ ^[[:space:]]*([A-Za-z0-9_.-]+)[[:space:]]*=[[:space:]]*(.*[^[:space:]])?[[:space:]]*$ ]] || continue
      vals[${BASH_REMATCH[1],,}]=${BASH_REMATCH[2]:-}
    done <"$CONFIG_FILE"
  fi
  for k in "${!vals[@]}"; do out+=${out:+,}$(json_str "$k"):$(json_str "${vals[$k]}"); done
  printf '{"file":%s,"default_path":%s,"values":{%s},"effective":{' \
    "$(json_str "${CONFIG_FILE:-}")" "$(json_str "${XDG_CONFIG_HOME:-$HOME/.config}/localceph/localceph.conf")" "$out"
  first=1
  for k in "${CONFIG_EDITABLE[@]}"; do
    local var=C_$k
    ((first)) || printf ','
    first=0
    printf '%s:%s' "$(json_str "$k")" "$(json_str "${!var}")"
  done
  local envs=() e
  for e in MON MGR OSD RGW VERSION IMAGE DATA_DIR HOSTS PROFILE LAYOUT RUNTIME; do [[ -n $(printenv "$e") ]] && envs+=("$e"); done
  printf '},"profile":%s,"multi":%s,"env":%s,"cluster":%s}\n' "$(json_str "$PROFILE")" "$( ((MULTI)) && echo true || echo false)" \
    "$(json_list "${envs[@]}")" "$( [[ -f $STATE_FILE ]] && echo true || echo false)"
}

cmd_config() {
  local sub=${1:-show}
  (($# > 0)) && shift
  case $sub in
    show)
      if [[ ${1:-} == --json ]]; then config_show_json; return; fi
      if [[ -n ${CONFIG_FILE:-} ]]; then echo "# $CONFIG_FILE"; grep -vE '^[[:space:]]*(#|$)' "$CONFIG_FILE" || true
      else echo "No config file: built-in defaults (MON=1 MGR=1 OSD=1). '$0 config set osd=3' creates one."; fi ;;
    validate)
      # Would these settings load? (used after set; quiet on success)
      check_inputs
      ((MULTI)) && parse_hosts
      echo ok ;;
    set|unset)
      (($# > 0)) || usage_err "config $sub needs at least one key." "e.g. $0 config set osd=3 rgw=1"
      local kv k v
      for kv in "$@"; do
        if [[ $sub == set ]]; then
          [[ $kv == *=* ]] || usage_err "'$kv' is not key=value."
          k=${kv%%=*} v=${kv#*=}
        else
          k=$kv
        fi
        k=${k,,}
        config_key_ok "$k" || usage_err "'$k' is not a setting localceph can change here." "settings: ${CONFIG_EDITABLE[*]}, or <host>.<$(IFS="|"; echo "${NODE_KEYS[*]}")>"
        [[ $sub == unset || ( $v != *$'\n'* && $v != *'#'* && ${#v} -le 1000 ) ]] || usage_err "$k: the value may not contain '#' or a line break."
      done
      local f=${CONFIG_FILE:-}
      if [[ -z $f ]]; then
        f=${XDG_CONFIG_HOME:-$HOME/.config}/localceph/localceph.conf
        mkdir -p "$(dirname "$f")"
        printf '# localceph settings, written by "localceph.sh config" (or the web UI).\n# Every setting, explained: localceph.sh init\n' >"$f"
        info "Created $f"
        : >"$f.bak.new"
      else
        [[ -w $f ]] || die "Cannot write $f."
        cp -p "$f" "$f.bak"
      fi
      for kv in "$@"; do
        if [[ $sub == set ]]; then config_edit "$f" "${kv%%=*}" "${kv#*=}"; else config_edit "$f" "$kv"; fi
      done
      local err
      if ! err=$(CONFIG=$f bash "$(realpath "$0")" config validate 2>&1 >/dev/null); then
        if [[ -f $f.bak.new ]]; then rm -f "$f" "$f.bak.new"; else cp -p "$f.bak" "$f"; fi
        DIE_CODE=$EX_USAGE die "Not saved: $(sed 's/\x1b\[[0-9;]*m//g' <<<"$err" | grep -m1 '✘' | sed 's/^✘ *//')" "$(sed 's/\x1b\[[0-9;]*m//g' <<<"$err" | grep -m1 'Fix:' | sed 's/^ *Fix: *//')"
      fi
      rm -f "$f.bak.new"
      info "Saved $f$( [[ -f $f.bak ]] && echo " (previous version: $f.bak)")" ;;
    *) usage_err "config: unknown '$sub'." "$0 config [show|set|unset]" ;;
  esac
}

# ------------------------------------------------------- host access ---
# probe <addr> [--user U] [--json]: can this machine log in to a host, use
# sudo there, and which disks does it have? (Read-only.)
# ssh-setup <addr> [--user U] [--sudo]: install this machine's SSH key on a
# host (creating the key if there is none), using the password once.
# The password comes from LOCALCEPH_SSH_PASSWORD (the web UI sets it) or is
# asked for on the terminal. --sudo also lets the user run sudo without a
# password there (/etc/sudoers.d/localceph-<user>), which localceph needs
# unless it logs in as root.

okay() { printf '%s✔ %s%s\n' "$C_GRN" "$*" "$C_RST"; log "$*"; }

PROBE_SNIPPET='
echo "USER	$(id -un)"
if [ "$(id -u)" = 0 ]; then echo "SUDO	root"; elif sudo -n true 2>/dev/null; then echo "SUDO	ok";
elif command -v sudo >/dev/null 2>&1; then echo "SUDO	password"; else echo "SUDO	missing"; fi
echo "CPUS	$(nproc 2>/dev/null)"
echo "MEM	$(awk "/MemTotal/{print \$2*1024}" /proc/meminfo 2>/dev/null)"
if command -v podman >/dev/null 2>&1; then echo "RUNTIME	$(podman --version 2>/dev/null)"; elif command -v docker >/dev/null 2>&1; then echo "RUNTIME	$(docker --version 2>/dev/null)"; else echo "RUNTIME	"; fi
lsblk -dbnpPo NAME,SIZE,ROTA,TYPE,MODEL 2>/dev/null | while read -r line; do
  eval "$line"
  case $TYPE in disk) ;; *) continue ;; esac
  case $NAME in /dev/zram*|/dev/ram*|/dev/loop*) continue ;; esac
  st=free
  if lsblk -nro MOUNTPOINT "$NAME" 2>/dev/null | grep -q .; then st=mounted
  elif [ "$(lsblk -nro NAME "$NAME" 2>/dev/null | wc -l)" -gt 1 ]; then st=partitions
  else fs=$(lsblk -dnro FSTYPE "$NAME" 2>/dev/null); [ -n "$fs" ] && st="has $fs"; fi
  printf "DISK\t%s\t%s\t%s\t%s\t%s\n" "$NAME" "$SIZE" "$ROTA" "$st" "$MODEL"
done
'

# probe_ssh <user@addr> <cmd>: BatchMode ssh; never asks anything.
probe_ssh() {
  local sshc
  read -ra sshc <<<"$C_ssh_command"
  "${sshc[@]}" -o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=yes "$1" "$2"
}

cmd_probe() {
  local addr='' user='' json=0
  while (($#)); do
    case $1 in
      --user) (($# > 1)) || usage_err "--user needs a name."; user=$2; shift ;;
      --json) json=1 ;;
      -*) usage_err "probe: unknown option $1" ;;
      *) addr=$1 ;;
    esac
    shift
  done
  [[ $addr =~ ^[A-Za-z0-9.:-]{1,64}$ ]] || usage_err "probe needs a host address." "$0 probe 192.168.1.11"
  [[ -z $user || $user =~ ^[a-z_][a-z0-9_.-]{0,31}$ ]] || usage_err "--user: not a user name."
  user=${user:-$(ssh_user)}
  local login=ok message='' out='' err local=0
  if is_local_addr "$addr"; then
    local=1; user=$(id -un)
    out=$(bash -c "$PROBE_SNIPPET" 2>/dev/null) || true
  elif err=$(probe_ssh "$user@$addr" "$PROBE_SNIPPET" 2>&1 >"${TMPDIR:-/tmp}/.lc-probe.$$"); then
    out=$(cat "${TMPDIR:-/tmp}/.lc-probe.$$")
  else
    case $err in
      *"Host key verification failed"*|*"No ED25519 host key"*|*"host key for"*"not known"*) login=hostkey; message="this machine has not seen its host key yet" ;;
      *"REMOTE HOST IDENTIFICATION HAS CHANGED"*) login=hostkey-changed; message="its host key changed since the last login (reinstalled?): check, then remove the old one with ssh-keygen -R $addr" ;;
      *"Permission denied"*) login=denied; message="the key login was refused" ;;
      *"Could not resolve"*) login=unreachable; message="the name does not resolve" ;;
      *"timed out"*|*"No route"*|*"Connection refused"*|*"unreachable"*) login=unreachable; message=$(tail -1 <<<"$err" | sed 's/^ssh: //') ;;
      *) login=error; message=$(tail -1 <<<"$err" | sed 's/^ssh: //') ;;
    esac
  fi
  rm -f "${TMPDIR:-/tmp}/.lc-probe.$$"
  message=${message//[$'\r\n\t']/ }
  local sudo='' cpus='' mem='' runtime='' disks=() f
  while IFS=$'\t' read -ra f; do
    case ${f[0]:-} in
      USER) user=${f[1]} ;;
      SUDO) sudo=${f[1]} ;;
      CPUS) cpus=${f[1]:-} ;;
      MEM) mem=${f[1]:-} ;;
      RUNTIME) runtime=${f[1]:-} ;;
      DISK) disks+=("$(printf '{"path":%s,"size":%s,"rotational":%s,"state":%s,"model":%s}' "$(json_str "${f[1]}")" "${f[2]:-0}" \
              "$( [[ ${f[3]:-0} == 1 ]] && echo true || echo false)" "$(json_str "${f[4]:-}")" "$(json_str "$(xargs <<<"${f[5]:-}")")")") ;;
    esac
  done <<<"$out"
  if ((json)); then
    local d; d=$(IFS=,; echo "${disks[*]}")
    printf '{"addr":%s,"user":%s,"local":%s,"login":%s,"message":%s,"sudo":%s,"cpus":%s,"memory":%s,"runtime":%s,"disks":[%s],"key":%s}\n' \
      "$(json_str "$addr")" "$(json_str "$user")" "$( ((local)) && echo true || echo false)" "$(json_str "$login")" "$(json_str "$message")" \
      "$(json_str "$sudo")" "${cpus:-null}" "${mem:-null}" "$(json_str "$runtime")" "$d" "$(json_str "$(ssh_pubkey_file)")"
    return
  fi
  if [[ $login != ok ]]; then
    die "Cannot log in to $user@$addr: $message." "$0 ssh-setup $addr --user $user   (asks for the password once)"
  fi
  okay "$user@$addr: login ok$( ((local)) && echo " (this machine)"), sudo: ${sudo:-?}, ${cpus:-?} CPUs, $(numfmt --to=iec "${mem:-0}")B memory, ${runtime:-no container runtime}"
  local x
  for x in "${disks[@]}"; do
    python3 -c 'import json,sys; d=json.loads(sys.argv[1]); print("  %-16s %8s  %-4s %-12s %s" % (d["path"], "%.0fG" % (d["size"]/2**30), "hdd" if d["rotational"] else "ssd", d["state"], d["model"]))' "$x" 2>/dev/null || echo "  $x"
  done
  ((local)) || [[ $sudo == ok || $sudo == root ]] || warn "sudo on $addr needs a password; localceph needs it without one. Fix: $0 ssh-setup $addr --user $user --sudo"
}

ssh_pubkey_file() {
  local k
  for k in id_ed25519 id_ecdsa id_rsa; do [[ -f $HOME/.ssh/$k.pub && -f $HOME/.ssh/$k ]] && { echo "$HOME/.ssh/$k.pub"; return; }; done
  return 0
}

cmd_ssh_setup() {
  local addr='' user='' sudo=0
  while (($#)); do
    case $1 in
      --user) (($# > 1)) || usage_err "--user needs a name."; user=$2; shift ;;
      --sudo) sudo=1 ;;
      -*) usage_err "ssh-setup: unknown option $1" ;;
      *) addr=$1 ;;
    esac
    shift
  done
  [[ $addr =~ ^[A-Za-z0-9.:-]{1,64}$ ]] || usage_err "ssh-setup needs a host address." "$0 ssh-setup 192.168.1.11 --user root"
  [[ -z $user || $user =~ ^[a-z_][a-z0-9_.-]{0,31}$ ]] || usage_err "--user: not a user name."
  user=${user:-$(ssh_user)}
  is_local_addr "$addr" && { okay "$addr is this machine: nothing to set up."; return; }
  command -v ssh-copy-id >/dev/null || die "ssh-copy-id is not installed." "install openssh-clients"
  local pw=${LOCALCEPH_SSH_PASSWORD:-}
  unset LOCALCEPH_SSH_PASSWORD
  if [[ -z $pw ]]; then
    [[ -t 0 ]] || die "No password given." "run it on a terminal, or set LOCALCEPH_SSH_PASSWORD"
    read -rsp "Password for $user@$addr: " pw; echo
  fi

  local fp
  fp=$(ssh-keyscan -T 8 -t ed25519,ecdsa,rsa "$addr" 2>/dev/null | ssh-keygen -lf - 2>/dev/null | head -1 | awk '{print $2, $NF}' || true)
  [[ -n $fp ]] || die "Cannot reach $addr on port 22." "check the address, and that sshd runs there"
  info "Host key of $addr: $fp (accepted on first use and remembered in ~/.ssh/known_hosts)"

  local key; key=$(ssh_pubkey_file)
  if [[ -z $key ]]; then
    mkdir -p "$HOME/.ssh"; chmod 700 "$HOME/.ssh"
    ssh-keygen -q -t ed25519 -N '' -C "localceph@$(hostname -s)" -f "$HOME/.ssh/id_ed25519" </dev/null
    key=$HOME/.ssh/id_ed25519.pub
    okay "Created an SSH key for this machine: $key"
  else
    info "Using this machine's SSH key $key"
  fi

  # ssh asks the password through SSH_ASKPASS: no terminal needed, and it is
  # never written to disk or put on a command line.
  local dir; dir=$(mktemp -d)
  printf '#!/bin/sh\nprintf "%%s\\n" "$LC_ASKPASS_PW"\n' >"$dir/askpass"
  chmod 700 "$dir/askpass"
  local rc=0 outp
  outp=$(LC_ASKPASS_PW=$pw SSH_ASKPASS=$dir/askpass SSH_ASKPASS_REQUIRE=force DISPLAY=${DISPLAY:-:0} setsid -w \
    ssh-copy-id -i "$key" -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 -o NumberOfPasswordPrompts=1 \
      -o PreferredAuthentications=publickey,password,keyboard-interactive "$user@$addr" </dev/null 2>&1) || rc=$?
  rm -rf "$dir"
  if ((rc)); then
    grep -v '^\s*$' <<<"$outp" | sed 's/^/  /' | tail -4 >&2
    if grep -q "Permission denied" <<<"$outp"; then die "Wrong password for $user@$addr (or password login is off there)." "check the user and password; with password login off, copy $key to the host's ~/.ssh/authorized_keys yourself"; fi
    die "Could not install the key on $user@$addr."
  fi
  if grep -q "skipped because they already exist" <<<"$outp"; then okay "The key was already installed on $user@$addr"; else ok "Installed the key on $user@$addr"; fi
  probe_ssh "$user@$addr" true 2>/dev/null || die "The key is installed, but a key login to $user@$addr still fails." "check ~/.ssh permissions on $addr (700, authorized_keys 600)"
  okay "Key login works: $user@$addr"

  if [[ $user != root ]]; then
    if probe_ssh "$user@$addr" 'sudo -n true' 2>/dev/null; then
      okay "sudo works without a password on $addr"
    elif ((sudo)); then
      local f=/etc/sudoers.d/localceph-$user
      if printf '%s\n' "$pw" | probe_ssh "$user@$addr" "sudo -S -p '' sh -c 'umask 337; echo \"$user ALL=(ALL) NOPASSWD: ALL\" > $f.tmp && visudo -cqf $f.tmp && mv $f.tmp $f || { rm -f $f.tmp; exit 1; }'" >/dev/null 2>&1 \
         && probe_ssh "$user@$addr" 'sudo -n true' 2>/dev/null; then
        okay "sudo works without a password on $addr ($f)"
      else
        die "Could not set up sudo for $user on $addr." "is $user allowed to use sudo there (e.g. in the wheel group)?"
      fi
    else
      warn "sudo on $addr asks for a password; localceph needs it without one. Fix: $0 ssh-setup $addr --user $user --sudo, or log in as root"
    fi
  fi
}

# ui [--port N]: the web UI, on this machine only. Reach it from elsewhere
# through an SSH tunnel.
cmd_ui() {
  local port=8090 dir self
  while (($# > 0)); do
    case $1 in
      --port) (($# > 1)) || usage_err "--port needs a number."; port=$2; shift ;;
      --port=*) port=${1#*=} ;;
      *) usage_err "Unknown option: $1" "$0 ui [--port N]" ;;
    esac
    shift
  done
  is_num "$port" && ((port > 0 && port < 65536)) || usage_err "--port must be a port number."
  self=$(realpath "$0")
  dir=$(dirname "$self")/ui
  [[ -f $dir/server.py ]] || die "The web UI is not installed: $dir/server.py is missing." "keep the ui/ folder next to localceph.sh"
  [[ -f $dir/dist/index.html ]] || die "The web UI is not built yet." "cd $dir && npm install && npm run build"
  command -v python3 >/dev/null || die "The web UI needs python3." "dnf install python3"
  port_in_use "$port" && die "Port $port is already in use." "$0 ui --port <another>"
  local token user host
  token=$(random_str 40 'a-zA-Z0-9')
  user=$(id -un)
  host=$(hostname -I 2>/dev/null | awk '{print $1}')
  [[ -n $host ]] || host=$(hostname)
  printf '%slocalceph web UI (beta)%s on 127.0.0.1:%s (this machine only)\n\n' "$C_BLD" "$C_RST" "$port"
  echo "From your computer, open a tunnel:"
  echo "  ssh -N -L $port:127.0.0.1:$port $user@$host"
  echo "then open:"
  echo "  http://localhost:$port/?token=$token"
  echo
  echo "The link signs you in. Anyone with it can control the cluster: keep it to yourself."
  echo "Stop with Ctrl-C."
  export LOCALCEPH_UI_TOKEN=$token LOCALCEPH_SCRIPT=$self
  [[ -n ${CONFIG_FILE:-} ]] && export CONFIG=$CONFIG_FILE
  exec python3 "$dir/server.py" --port "$port" --dist "$dir/dist"
}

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
    ceph|logs|shell|_node|add-host|ui|config|probe|ssh-setup) ARGS=("$@") ;;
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
  if [[ $cmd == @(up|down|stop|start|restart|kill|remove-host) ]]; then
    exec 9>"$DATA_DIR/.lock"
    flock -n 9 || die "Another localceph up/down is running on $DATA_DIR."
  fi

  if [[ $cmd == ui ]]; then cmd_ui "${ARGS[@]}"; return; fi
  if [[ $cmd == config ]]; then cmd_config "${ARGS[@]}"; return; fi
  if [[ $cmd == probe ]]; then cmd_probe "${ARGS[@]}"; return; fi
  if [[ $cmd == ssh-setup ]]; then cmd_ssh_setup "${ARGS[@]}"; return; fi
  if [[ $cmd == _node ]]; then
    if [[ ${ARGS[0]:-} != @(check|ps|export-etc|ceph|wait|bench|logs|collect) ]]; then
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
      wait)   no_args; cmd_wait_multi ;;
      bench)  cmd_bench_multi "${ARGS[@]}" ;;
      stop|start|restart|kill) cmd_ctl_multi "$cmd" "${ARGS[@]}" ;;
      logs)   cmd_logs_multi "${ARGS[@]}" ;;
      collect) no_args; cmd_collect_multi ;;
      remove-host) cmd_remove_host "${ARGS[@]}" ;;
      add-host) cmd_add_host "${ARGS[@]}" ;;
      *)      usage_err "'$cmd' is not available in multi-host mode yet." "available: up, check, status, info, ceph, wait, bench, stop, kill, start, restart, logs, collect, down, purge, add-host, remove-host, ui" ;;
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

main "$@"
