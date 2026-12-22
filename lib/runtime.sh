# SPDX-License-Identifier: Apache-2.0
# localceph.sh: State file, container runtime (podman/docker) and starting daemons.
# Sourced by localceph.sh, not run on its own.

# ----------------------------------------------------------------- state ---

state_get() {
  [[ -f $STATE_FILE ]] || return 0
  sed -n "s/^$1=//p" "$STATE_FILE" | tail -n 1
}
# The state file holds the S3 keys: readable by its owner only.
state_set() {
  local tmp=$STATE_FILE.tmp
  (umask 077 && { [[ -f $STATE_FILE ]] && grep -v "^$1=" "$STATE_FILE" || true; echo "$1=$2"; } >"$tmp")
  chmod 600 "$tmp"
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
  # A container of another cluster with this name counts as absent: it is
  # not ours to stop, start or read.
  if ! s=$(rt inspect -f '{{.State.Running}} {{index .Config.Labels "localceph.fsid"}}' "$(cname "$1")" 2>/dev/null) ||
      [[ ${s#* } != "$(this_fsid)" || -z ${s#* } ]]; then
    echo absent
  elif [[ ${s%% *} == true ]]; then
    echo running
  else
    echo stopped
  fi
}

# this_fsid: the cluster this data directory (or, on a node of a multi-host
# cluster, this node config) belongs to; empty when there is none yet.
this_fsid() {
  if [[ -n ${NODE:-} && -n ${C_node_fsid:-} ]]; then echo "$C_node_fsid"; else state_get fsid; fi
}

# list_containers <all|running> [type]: this cluster's containers on this
# host (or this node). Several clusters may share one machine (each with its
# own DATA_DIR), so only containers labelled with this cluster's fsid count:
# down, purge and stop never touch another cluster's. Several simulated
# nodes may share one machine too, so each node only sees its own (label
# localceph.node); single-host mode sees the unlabelled ones.
list_containers() {
  local fsid
  fsid=$(this_fsid)
  [[ -n $fsid ]] || return 0   # no cluster in this DATA_DIR: nothing is ours
  local ps=(ps) filter=(--filter "label=localceph=1" --filter "label=localceph.fsid=$fsid")
  [[ $1 == all ]] && ps+=(-a)
  [[ -n ${2:-} ]] && filter+=(--filter "label=localceph.type=$2")
  rt "${ps[@]}" "${filter[@]}" --format '{{.Names}} {{index .Labels "localceph.node"}}' 2>/dev/null |
    awk -v node="${NODE:-}" '(node == "" && ($2 == "" || $2 == "local")) || (node != "" && $2 == node) {print $1}' | sort
}
our_containers() { list_containers all "${1:-}"; }

# other_clusters: fsids of the other single-host clusters with containers
# on this machine, one per line.
other_clusters() {
  local mine
  mine=$(state_get fsid)
  rt ps -a --filter label=localceph=1 --format '{{index .Labels "localceph.fsid"}} {{index .Labels "localceph.node"}}' 2>/dev/null |
    awk -v f="$mine" '($2 == "" || $2 == "local") && $1 != f && !seen[$1]++ {print $1}'
}

# other_clusters_note: say that another cluster's containers were left alone.
other_clusters_note() {
  local f
  for f in $(other_clusters); do
    info "Left alone: the containers of another localceph cluster (fsid $f), whose data is not in $DATA_DIR."
    info "  To act on it, set DATA_DIR to its folder. If that folder is gone: $RT rm -f \$($RT ps -aq --filter label=localceph.fsid=$f)"
  done
}

# Container names are not namespaced per data directory, so a second
# single-host cluster would reuse (and join) the first one's containers.
other_cluster_check() {
  local other
  other=$(other_clusters | head -n 1)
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

