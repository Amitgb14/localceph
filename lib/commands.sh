# SPDX-License-Identifier: Apache-2.0
# localceph.sh: Other commands: profiles, down, purge, logs, ceph, shell, init, and the help text.
# Sourced by localceph.sh, not run on its own.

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
  for t in lb rgw osd mgr mon; do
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

# cmd_tool <ceph|rados> [args...]: run a ceph tool in a monitor container.
cmd_tool() {
  local tool=$1 m; shift
  m=$(running_mon)
  [[ -n $m ]] || DIE_CODE=$EX_DOWN die "No monitor is running." "$0 up"
  local tty=()
  [[ -t 0 && -t 1 ]] && tty=(-t)
  exec "$RT" exec -i "${tty[@]}" "$m" "$tool" "$@"
}
cmd_ceph() { cmd_tool ceph "$@"; }
cmd_rados() { cmd_tool rados "$@"; }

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

# S3 over HTTPS on every RGW port. With no certificate given, localceph
# makes one (signed by its own CA: trust DATA_DIR/etc/rgw-ca.crt, which the
# env file sets as AWS_CA_BUNDLE). Takes effect at the next 'up'.
# rgw_tls = true
# rgw_tls_cert = /path/to/s3.crt
# rgw_tls_key = /path/to/s3.key

# One S3 address for every RGW: HAProxy on rgw_lb_port spreads connections
# and skips an RGW that is down. Several hosts: it runs on the first host
# with an RGW. AWS_ENDPOINT_URL in the env file then points at it.
# rgw_lb = true
# rgw_lb_port = 7480

# S3 user created when RGW is enabled.
s3_user = localceph

# Pools to create on 'up', as name or name:application. Application 'rbd'
# also runs 'rbd pool init'. Add :ec for erasure coding (k+m chosen from
# the cluster's size) or :ec=K+M, e.g. data:rgw:ec=4+2. An RBD pool on EC
# keeps images in <name> and their data in <name>-data.
# pools = rbd:rbd, mydata:rgw

# S3 object data: replicated (default), or erasure coded: ec or ec=K+M.
# Only for a new cluster (an existing pool cannot change type).
# rgw_data_pool = ec

# S3 buckets to create on 'up', owned by s3_user. Options after the name:
#   quota=SIZE     most data the bucket may hold (e.g. 50G)
#   objects=N      most objects it may hold
#   expire=DAYS    delete objects this many days after they were written
#   versioning     keep old versions of overwritten and deleted objects
#   noncurrent=DAYS  delete old versions this many days after (needs versioning)
# Changing an option and running 'up' again changes the bucket. Buckets
# taken out of the list are left as they are (never deleted).
# buckets = models:quota=50G, logs:expire=7, backups:versioning:noncurrent=30
# Most data s3_user may hold over all its buckets.
# s3_quota = 100G
# Testing only: a lifecycle "day" lasts this many seconds, so expire=1
# deletes objects after about that long. Not allowed with --profile production.
# lifecycle_day = 60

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
# osd_cpus, data_dir, mon, mgr, osd, rgw, rack).
# node3.osd_devices = /dev/sdb, /dev/sdc, /dev/sdd, /dev/sde
# Racks: copies (and erasure-coded chunks) go to different racks, so a
# whole rack can fail. Every host with OSDs needs one; 3 racks or more for
# 3 copies. 'stop rack:r1' stops a whole rack for failure tests.
# racks = r1: node1 node2, r2: node3 node4, r3: node5 node6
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
  upgrade [--to RELEASE]     Rolling upgrade to a newer Ceph, keeps serving (see: upgrade --help)
  reclaim [--yes]            Give OSD files' free space back to the disk (see: reclaim --help)
  purge [--yes]   Delete the cluster and all its data
  init            Write a commented localceph.conf here
  profiles        List profiles and layouts

Benchmarks (see: $0 bench --help):
  bench rados|rbd|fio|s3 [options]   Run a benchmark, save results
  bench results                   Show all saved results

Tools:
  ceph <args>     Run a ceph command, e.g. '$0 ceph osd tree'
  rados <args>    Run a rados command, e.g. '$0 rados df', '$0 rados -p POOL ls'
  buckets [--json]  List S3 buckets: size, quota, versioning, lifecycle
  shell           Open a shell with the ceph tools
  logs <daemon>   Show a daemon's log, e.g. '$0 logs osd.0 -f'
  collect [-o FILE]  Bundle status, logs and config for a bug report
  ui [--port N]   Web UI (beta) on 127.0.0.1 (default 8090); prints the SSH tunnel to use
  config [show]   Show the config file; 'config set osd=3 rgw=1', 'config unset rgw'
  probe ADDR      Can this machine log in to ADDR (key, sudo)? Lists its disks
  ssh-setup ADDR  Install this machine's SSH key on ADDR (asks the password once);
                  --user U, --sudo (also allow sudo without a password there)

Failure testing (daemon: osd.1, mon.b, rgw.0, mgr.a, a type like osd, or all;
on several hosts also mon.node2, rgw.node2.0, host:node2 for a whole host, or rack:r1 for every host in a rack):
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
then check, up, status, info, ceph, buckets, upgrade, reclaim, wait, down and purge act on every host.
  add-host NAME=ADDR [--osd N --mon N --mgr N --rgw N --devices LIST --rack R]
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

