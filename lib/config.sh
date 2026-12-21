# SPDX-License-Identifier: Apache-2.0
# localceph.sh: Settings: defaults, profiles, layouts and reading localceph.conf.
# Sourced by localceph.sh, not run on its own.

# ---------------------------------------------------------------- config ---

KNOWN_KEYS=(mon mgr osd rgw version image runtime data_dir osd_devices osd_size
            osd_memory_target pool_size host_ip public_network mon_port mon_v1_port
            rgw_port rgw_bind rgw_dns_name rgw_tls rgw_tls_cert rgw_tls_key rgw_lb rgw_lb_port rgw_lb_image rgw_data_pool
            s3_user s3_quota buckets lifecycle_day pools bench_mode osd_db_devices osd_cpus ceph_options
            results_dir warp_image profile layout hosts per_host ssh_user ssh_sudo
            ssh_command cluster_network racks
            node_name node_mon_map node_fsid node_image node_hosts node_domains node_peers node_rack)
# Settings that may be given for one host only, as <host>.<key> = value.
NODE_KEYS=(osd_devices osd_db_devices osd_cpus data_dir mon mgr osd rgw rack)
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
  C_rgw_tls=false C_rgw_tls_cert='' C_rgw_tls_key=''
  C_rgw_lb=false C_rgw_lb_port=7480 C_rgw_lb_image=docker.io/library/haproxy:3.2-alpine
  C_s3_user=localceph C_rgw_data_pool=replicated
  C_s3_quota='' C_buckets='' C_lifecycle_day=''
  C_pools=''
  C_bench_mode=false C_osd_db_devices='' C_osd_cpus='' C_ceph_options=''
  C_results_dir=./localceph-results
  C_warp_image=docker.io/minio/warp:v1.3.1
  C_profile='' C_layout='' C_hosts='' C_per_host='mon=1 mgr=1 osd=1 rgw=0'
  C_ssh_user='' C_ssh_sudo=auto C_ssh_command=ssh C_cluster_network='' C_racks=''
  C_node_name='' C_node_mon_map='' C_node_fsid='' C_node_image='' C_node_hosts='' C_node_domains=''
  C_node_peers='' C_node_rack=''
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

