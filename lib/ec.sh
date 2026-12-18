# SPDX-License-Identifier: Apache-2.0
# localceph.sh: Erasure-coded pools: k+m choice, profiles, and the pools themselves.
# Sourced by localceph.sh, not run on its own.

# ------------------------------------------------------ erasure coding ---
#
# A pool is erasure coded when its entry in 'pools' says so:
#   pools = data:rgw:ec         k+m chosen from the cluster's size
#   pools = data:rgw:ec=4+2     k data chunks + m coding chunks
#   pools = vms:rbd:ec          RBD: 'vms' stays replicated (image metadata)
#                               and 'vms-data' holds the data, erasure coded
# and rgw_data_pool = ec (or ec=K+M) makes S3 object data erasure coded.
#
# Chunks go to different racks when racks are set and there are k+m of
# them, else to different hosts when there are at least k+m hosts with OSDs,
# else to different OSDs (one host, or few hosts: losing a host can then
# lose data). Ceph's default min_size is kept: k+1, or k when m = 1, so 2+1
# keeps writing with a chunk missing but has no spare until it is back.

is_ec_spec() { [[ $1 =~ ^ec(=[0-9]+\+[0-9]+)?$ ]]; }

# pool_spec <entry>: sets P_NAME, P_APP and P_EC ('' or ec or ec=K+M).
pool_spec() {
  local IFS=: parts p
  read -r -a parts <<<"$1"
  P_NAME=${parts[0]:-} P_APP='' P_EC=''
  for p in "${parts[@]:1}"; do
    if is_ec_spec "$p"; then P_EC=$p; elif [[ -n $p ]]; then P_APP=$p; fi
  done
}

# ec_pick <spec> <hosts with OSDs> <OSDs> [racks with OSDs]: sets EC_PICK
# to "k m domain" (rack, host or osd: the widest that has k+m), or fails
# with the reason in EC_ERR.
ec_pick() {
  local spec=$1 hosts=$2 osds=$3 racks=${4:-0} k m n
  EC_ERR='' EC_PICK=''
  if [[ $spec == ec=* ]]; then
    k=${spec#ec=}; m=${k#*+}; k=${k%+*}
    ((k >= 2)) || { EC_ERR="k must be 2 or more (got $spec)"; return 1; }
    ((m >= 1)) || { EC_ERR="m must be 1 or more (got $spec)"; return 1; }
    if ((racks >= k + m)); then EC_PICK="$k $m rack"; return 0; fi
    if ((hosts >= k + m)); then EC_PICK="$k $m host"; return 0; fi
    if ((osds >= k + m)); then EC_PICK="$k $m osd"; return 0; fi
    EC_ERR="$spec needs $((k + m)) OSDs, the cluster has $osds"
    return 1
  fi
  # Automatic: the widest of 4+2, 2+2, 2+1 that fits, racks first, then hosts.
  for n in "$racks rack" "$hosts host" "$osds osd"; do
    set -- $n
    if (($1 >= 6)); then EC_PICK="4 2 $2"; return 0; fi
    if (($1 >= 4)); then EC_PICK="2 2 $2"; return 0; fi
    if (($1 >= 3)); then EC_PICK="2 1 $2"; return 0; fi
  done
  EC_ERR="erasure coding needs at least 3 OSDs, the cluster has $osds"
  return 1
}

# Every EC request in the config: "<what> <spec>" per line.
ec_requests() {
  local e
  while read -r e; do
    pool_spec "$e"
    [[ -n $P_EC ]] && echo "pool $P_NAME $P_EC"
  done < <(pool_list)
  [[ $C_rgw_data_pool == ec* ]] && echo "rgw_data_pool $RGW_DATA_POOL $C_rgw_data_pool"
  true
}

# Checked before up: the config alone, with the planned counts.
check_ec_inputs() {
  [[ $C_rgw_data_pool == replicated ]] || is_ec_spec "$C_rgw_data_pool" ||
    usage_err "rgw_data_pool must be replicated, ec or ec=K+M (got '$C_rgw_data_pool')." "e.g. rgw_data_pool = ec=4+2"
  local e parts p
  while read -r e; do
    pool_spec "$e"
    [[ $P_NAME =~ ^[A-Za-z0-9._-]+$ ]] || usage_err "pools: '$e' has no valid pool name." "e.g. pools = rbd:rbd, data:rgw:ec"
    IFS=: read -r -a parts <<<"$e"
    for p in "${parts[@]:1}"; do
      if [[ $p == ec* ]] && ! is_ec_spec "$p"; then usage_err "pools: '$p' in '$e' is not ec or ec=K+M." "e.g. data:rgw:ec=4+2"; fi
    done
  done < <(pool_list)
  [[ -n $NODE ]] && return 0 # the controller checked the counts
  local hosts=1 osds=$C_osd racks=0 what name spec k m d msg
  ((MULTI)) && hosts=$OSD_HOSTS osds=$TOT_OSD racks=${RACKS:-0}
  while read -r what name spec; do
    [[ -n $what ]] || continue
    ec_pick "$spec" "$hosts" "$osds" "$racks" || usage_err "$what $name: $EC_ERR." "add OSDs, or use a smaller k+m"
    read -r k m d <<<"$EC_PICK"
    if [[ $d != rack ]] && ((racks > 0)); then
      msg="$what $name: EC $k+$m needs $((k + m)) racks with OSDs, there are $racks. Chunks go to different ${d}s instead, so losing one rack can lose data"
      [[ $PROFILE == production ]] && usage_err "$msg." "add racks, or use a smaller k+m"
      warn "$msg."
    elif [[ $PROFILE == production ]] && ((m == 1)); then
      warn "$what $name: EC $k+$m keeps writing with one chunk missing, with no spare left: a second failure loses data. m = 2 (e.g. 2+2, 4+2) keeps one."
    elif [[ $d == osd ]] && ((hosts > 1)); then
      msg="$what $name: EC $k+$m needs $((k + m)) hosts with OSDs, there are $hosts. Chunks go to different OSDs instead, so losing one host can lose data"
      [[ $PROFILE == production ]] && usage_err "$msg." "add hosts, or use a smaller k+m"
      warn "$msg."
    fi
  done < <(ec_requests)
}

# Live counts, from CRUSH: "<hosts with OSDs> <OSDs> <racks>".
ec_live_counts() {
  local tree
  tree=$(ceph_cmd osd tree 2>>"$LOG" </dev/null || true)
  awk '{for (i = 1; i <= 4; i++) { if ($i == "host") h++; if ($i == "rack") r++; if ($i ~ /^osd\.[0-9]+$/) o++ }}
       END {print h + 0, o + 0, r + 0}' <<<"$tree"
}

ec_profile_name() { echo "localceph-ec-$1-$2-$3"; } # k m domain

# ec_pg_num <k> <m> <osds>: ~50 PGs per OSD per chunk, a power of two in 8..256.
ec_pg_num() {
  local target=$(($3 * 50 / ($1 + $2))) pg=8
  while ((pg * 2 <= target && pg < 256)); do pg=$((pg * 2)); done
  echo "$pg"
}

# pool_type <name>: replicated, erasure, or nothing if there is no such pool.
pool_type() {
  ceph_cmd osd pool ls detail 2>>"$LOG" </dev/null | awk -v p="'$1'" '$1 == "pool" && $3 == p {print $4; exit}'
}

# create_ec_pool <name> <spec>: sets EC_DESC ("k+m per domain").
create_ec_pool() {
  local name=$1 spec=$2 hosts osds racks k m d prof
  read -r hosts osds racks <<<"$(ec_live_counts)"
  ec_pick "$spec" "$hosts" "$osds" "$racks" || die "Pool $name: $EC_ERR." "add OSDs, or use a smaller k+m"
  read -r k m d <<<"$EC_PICK"
  prof=$(ec_profile_name "$k" "$m" "$d")
  if ! ceph_cmd osd erasure-code-profile get "$prof" >/dev/null 2>&1 </dev/null; then
    run ceph_cmd osd erasure-code-profile set "$prof" "k=$k" "m=$m" "crush-failure-domain=$d" </dev/null
  fi
  local pg
  pg=$(ec_pg_num "$k" "$m" "$osds")
  run ceph_cmd osd pool create "$name" "$pg" "$pg" erasure "$prof" </dev/null
  # RBD and partial writes (CephFS, librados) need overwrites; RGW does not
  # mind them. BlueStore supports them.
  run ceph_cmd osd pool set "$name" allow_ec_overwrites true </dev/null
  EC_DESC="$k+$m per $d"
}

# create_pool_entry <entry>: one 'pools' entry. Sets POOL_DESC.
create_pool_entry() {
  pool_spec "$1"
  local name=$P_NAME app=$P_APP ec=$P_EC t desc
  t=$(pool_type "$name")
  if [[ -z $ec ]]; then
    if [[ -z $t ]]; then
      run ceph_cmd osd pool create "$name" </dev/null
      case $app in
        rbd) run tool_cmd rbd pool init "$name" </dev/null ;;
        '')  ;;
        *)   run ceph_cmd osd pool application enable "$name" "$app" </dev/null ;;
      esac
    elif [[ $t == erasure ]]; then
      warn "Pool $name is erasure coded, but 'pools' asks for a replicated one: kept as it is (a pool cannot change type)."
    fi
    POOL_DESC="$name${app:+ ($app)}"
    return
  fi
  if [[ $app == rbd ]]; then
    # RBD keeps image metadata in omap, which EC pools lack: images live in
    # the replicated pool, their data in <name>-data.
    local data=$name-data
    [[ -z $t ]] && { run ceph_cmd osd pool create "$name" </dev/null; run tool_cmd rbd pool init "$name" </dev/null; }
    if [[ -z $(pool_type "$data") ]]; then
      create_ec_pool "$data" "$ec"
      desc=$EC_DESC
      run ceph_cmd osd pool application enable "$data" rbd </dev/null
    else
      desc=$(pool_ec_desc "$data")
    fi
    run tool_cmd rbd config pool set "$name" rbd_default_data_pool "$data" </dev/null
    POOL_DESC="$name (rbd, data in $data: EC $desc)"
    return
  fi
  if [[ -z $t ]]; then
    create_ec_pool "$name" "$ec"
    desc=$EC_DESC
    [[ -n $app ]] && run ceph_cmd osd pool application enable "$name" "$app" </dev/null
  elif [[ $t == replicated ]]; then
    warn "Pool $name is replicated, but 'pools' asks for erasure coding: kept as it is (a pool cannot change type; delete it to make it again)."
    POOL_DESC="$name${app:+ ($app)}"
    return
  else
    desc=$(pool_ec_desc "$name")
  fi
  POOL_DESC="$name (${app:+$app, }EC $desc)"
}

# pool_ec_desc <name>: "k+m per domain" of an existing EC pool.
pool_ec_desc() {
  local prof
  prof=$(ceph_cmd osd pool get "$1" erasure_code_profile 2>>"$LOG" </dev/null | awk '{print $2}')
  ceph_cmd osd erasure-code-profile get "$prof" 2>>"$LOG" </dev/null |
    awk -F= '$1 == "k" {k = $2} $1 == "m" {m = $2} $1 == "crush-failure-domain" {d = $2} END {print k "+" m " per " d}'
}

# EC pools as "<name> <k+m> <domain>" lines (for remove-host).
ec_pools() {
  local p
  for p in $(ceph_cmd osd pool ls detail 2>>"$LOG" </dev/null | awk '$1 == "pool" && $4 == "erasure" {gsub("\x27", "", $3); print $3}'); do
    echo "$p $(pool_ec_desc "$p" | awk '{split($1, a, "+"); print a[1] + a[2], $3}')"
  done
}
