# SPDX-License-Identifier: Apache-2.0
# localceph.sh: Multi-host: the controller (check, up, status, down, purge, remove-host).
# Sourced by localceph.sh, not run on its own.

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
  parse_racks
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
  rack_totals # racks: copies go to different racks instead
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
  echo "node_domains = $POOL_DOMAINS"
  echo "node_rack = ${HN_RACK[$name]:-}"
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
           mon_port mon_v1_port rgw_port rgw_bind rgw_dns_name rgw_tls rgw_lb rgw_lb_port rgw_lb_image rgw_data_pool \
           lifecycle_day s3_user ceph_options pools; do
    local var=C_$k
    echo "$k = ${!var}"
  done
}

# Copy the script and each host's config to every host (in parallel).
push_nodes() {
  local i
  mkdir -p "$DATA_DIR/nodes"
  for i in "${!HOST_NAMES[@]}"; do node_conf "$i" >"$DATA_DIR/nodes/${HOST_NAMES[$i]}.conf"; done
  # The script and its lib/ files, as one tar stream.
  local stage=$TMPD/stage p
  mkdir -p "$stage/lib"
  cp "$SELF" "$stage/localceph.sh"
  for p in "${LOCALCEPH_PARTS[@]}"; do cp "$LOCALCEPH_LIB/$p.sh" "$stage/lib/"; done
  # The S3 certificate (rgw_tls): one for every host, made here. Without
  # it (TLS off, or purge), the hosts' copies are removed.
  local tls=()
  if rgw_tls_on && ((TOT_RGW > 0)) && [[ ${HOSTS_MODE:-} != purge ]]; then
    ensure_rgw_tls "${HOST_ADDRS[@]}"
    cp "$DATA_DIR/etc/rgw.crt" "$stage/rgw.crt"
    (umask 077 && cp "$DATA_DIR/etc/rgw.key" "$stage/rgw.key")
    tls=(rgw.crt rgw.key)
  fi
  tar -C "$stage" -cf "$TMPD/localceph.tar" localceph.sh lib "${tls[@]}"
  # Unpacked into a fresh folder, then each file is renamed into place:
  # simulated hosts share one home folder, and a rename is atomic.
  local install='mkdir -p "$HOME/.localceph/lib" && d=$(mktemp -d "$HOME/.localceph/.new.XXXXXX") &&
    tar -C "$d" -xf - && for f in "$d"/lib/*.sh; do mv -f "$f" "$HOME/.localceph/lib/" || exit 1; done &&
    for f in rgw.crt rgw.key; do if [ -f "$d/$f" ]; then mv -f "$d/$f" "$HOME/.localceph/$f" || exit 1; else rm -f "$HOME/.localceph/$f"; fi; done &&
    chmod +x "$d/localceph.sh" && mv -f "$d/localceph.sh" "$HOME/.localceph/localceph.sh" && rm -rf "$d"'
  local pids=()
  for i in "${!HOST_NAMES[@]}"; do
    (
      node_sh "$i" "$install" <"$TMPD/localceph.tar" &&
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
  run_layout_checks "$TOT_MON" "$TOT_MGR" "$TOT_OSD" "$TOT_RGW" "${#HOST_NAMES[@]}" "$POOL_DOMAINS"
  rack_checks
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
  upgrade_pending_check
  check_inputs
  local fresh=1 join=()
  [[ $(state_get keys_done) == 1 ]] && fresh=0 join=(join)
  local bsteps=0 rsteps=0
  ((TOT_RGW > 0)) && bucket_setup_wanted && bsteps=1
  if ((RACKS > 0)) || [[ $(state_get racks_on) == 1 ]]; then rsteps=1; fi
  STEPS=$((6 + fresh + (TOT_RGW > 0) + ($(pool_list | count_lines) > 0) + (${#ADDED[@]} > 0) + bsteps + rsteps))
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

  if ((rsteps)); then
    # Before the pools: new pools then start with copies in different racks.
    step "$( ((RACKS > 0)) && echo "Placing hosts in racks" || echo "Taking hosts out of racks")"
    local rr args=()
    mapfile -t args < <(rack_args)
    rr=$(mon_run racks "${args[@]}" 2>>"$LOG" </dev/null | tail -n 1) || die "Could not set up the racks in CRUSH." "see $LOG"
    if ((RACKS > 0)); then state_set racks_on 1; else state_set racks_on 0; fi
    # pool_size auto follows the number of racks (up to 3).
    if ((!fresh)) && [[ $C_pool_size == auto ]]; then
      local ps
      ps=$(mon_run pool-size "$(pool_size)" 2>>"$LOG" </dev/null | tail -n 1) || warn "Could not change the pools to $(pool_size) copies (see $LOG)."
      [[ -z $ps || $ps == unchanged ]] || rr+="; pools now keep $(pool_size) copies: $ps"
    fi
    step_ok "$rr"
  fi

  if [[ -n $(pool_list) ]]; then
    step "Creating pools"
    step_ok "$(mon_run pools 2>>"$LOG" | tail -n 1)"
  fi
  # pool_size auto follows the number of OSD hosts (up to 3).
  if ((!fresh && ${#ADDED[@]} + ${#GROWN[@]} > 0)) && [[ $C_pool_size == auto ]]; then
    local ps
    ps=$(mon_run pool-size "$(pool_size)" 2>>"$LOG" </dev/null | tail -n 1) || warn "Could not change the pools to $(pool_size) copies (see $LOG)."
    [[ -z $ps || $ps == unchanged ]] || info "  Pools now keep $(pool_size) copies (pool_size auto, $POOL_DOMAINS ${FAILURE_DOMAIN}s with OSDs): $ps"
  fi

  if ((TOT_RGW > 0)); then
    step "Starting RGWs ($TOT_RGW)"
    if [[ $C_rgw_data_pool == ec* ]] && mon_run ceph osd pool ls detail 2>/dev/null </dev/null |
        awk -v p="'$RGW_DATA_POOL'" '$1 == "pool" && $3 == p && $4 == "replicated" {f = 1} END {exit !f}'; then
      warn "rgw_data_pool = $C_rgw_data_pool, but S3 data is already in a replicated pool: kept as it is (a pool cannot change type; purge and up to start over)."
    fi
    par_nodes rgws
    if [[ -z $(state_get s3_access_key) ]]; then
      local keys
      keys=$(mon_run s3user 2>>"$LOG" | tail -n 1)
      state_set s3_user "$C_s3_user"
      state_set s3_access_key "${keys%% *}"
      state_set s3_secret_key "${keys#* }"
    fi
    up_lb_multi
    local lb; lb=$(lb_endpoint)
    step_ok "$(rgw_endpoints | paste -sd' ' -)${lb:+, balanced: $lb}"
    if ((bsteps)); then
      step "Setting up buckets"
      setup_buckets
      step_ok "$BUCKETS_SUMMARY"
    fi
  else
    up_lb_multi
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
    for ((j = 0; j < HN_RGW[$n]; j++)); do echo "$(rgw_scheme)://${HOST_ADDRS[$i]}:$((C_rgw_port + j))"; done
  done
}

cmd_status_multi() {
  multi_setup
  require_cluster
  ((OPT_JSON)) && { status_json_multi; return; }
  local i line any_mon=0
  printf '%sDaemons%s\n' "$C_BLD" "$C_RST"
  for i in "${!HOST_NAMES[@]}"; do
    printf '  %s%s%s (%s%s)\n' "$C_BLD" "${HOST_NAMES[$i]}" "$C_RST" "${HOST_ADDRS[$i]}" "${HN_RACK[${HOST_NAMES[$i]}]:+, rack ${HN_RACK[${HOST_NAMES[$i]}]}}"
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
    hosts+=${hosts:+,}$(printf '{"name":%s,"addr":%s,"rack":%s,"reachable":%s,"mon":%s,"mgr":%s,"osd":%s,"rgw":%s,"daemons":[%s]%s}' \
      "$(json_str "$n")" "$(json_str "${HOST_ADDRS[$i]}")" "$(json_str_or_null "${HN_RACK[$n]:-}")" "$reach" "${HN_MON[$n]}" "${HN_MGR[$n]}" "${HN_OSD[$n]}" "${HN_RGW[$n]}" "$d" \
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

# rados on the first MON host only: unlike a ceph query, a rados command
# may write (put, rm) or read stdin, so it is never run a second time.
cmd_rados_multi() {
  multi_setup
  require_cluster
  node_run "$M0" rados "$@"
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
  # (Replicated pools only: erasure-coded ones are checked below.)
  cur=$(mon_run ceph osd pool ls detail 2>/dev/null </dev/null |
    awk '$1 == "pool" && $4 == "replicated" {for (i = 5; i < NF; i++) if ($i == "size") print $(i + 1)}' | sort -n | sed -n '$p' || true)
  if ((${#ids[@]})) && [[ -n $cur ]] && ((cur > POOL_DOMAINS)); then
    if [[ $C_pool_size == auto ]]; then
      want=$(pool_size)
    elif [[ $FORCE != 1 ]]; then
      usage_err "Pools keep $cur copies on different ${FAILURE_DOMAIN}s, but only $POOL_DOMAINS ${FAILURE_DOMAIN}s with OSDs would remain." \
        "add a host first, lower pool_size, or FORCE=1 to remove $target anyway (data then stays degraded)"
    fi
  fi

  # Erasure-coded pools spread k+m chunks over hosts: they cannot shrink.
  if ((${#ids[@]})); then
    local ecp n km d short=()
    while read -r n km d; do
      [[ -n $n && $d == host ]] && ((km > OSD_HOSTS)) && short+=("$n (k+m = $km per host)")
      [[ -n $n && $d == rack ]] && ((km > RACKS)) && short+=("$n (k+m = $km per rack)")
    done < <(mon_run ceph-ec-pools 2>/dev/null </dev/null || true)
    if ((${#short[@]})) && [[ $FORCE != 1 ]]; then
      usage_err "Erasure-coded pools need more places than would remain ($OSD_HOSTS hosts, $RACKS racks with OSDs): ${short[*]}." \
        "add a host first, or FORCE=1 to remove $target anyway (those pools then stay degraded)"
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
    [[ -n $want ]] && echo "  - lowers pools from $cur to $want copies first (pool_size auto, $POOL_DOMAINS ${FAILURE_DOMAIN}s with OSDs remain)"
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
    # Its rack, if it was the last host there (Ceph refuses a non-empty one).
    [[ -n ${HN_RACK[$target]:-} ]] && { mon_run ceph osd crush rm "${HN_RACK[$target]}" >>"$LOG" 2>&1 </dev/null || true; }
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

