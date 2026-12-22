#!/usr/bin/env bash
# Tests for erasure-coded pools (lib/ec.sh): pool entries, the k+m choice,
# the pre-flight check, PG counts, and the Ceph commands that make pools.
# Ceph is faked: ceph_cmd answers from a small table and records what it
# was asked to do.
#
#   bash tests/test_ec.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

unset POOL_DOMAINS
fresh() { set_defaults; PROFILE=dev NODE='' MULTI=0 OSD_HOSTS=1 TOT_OSD=1 NODE_OVR=(); }

# --- is_ec_spec, pool_spec -------------------------------------------------
for s in ec ec=2+1 ec=4+2 ec=10+4; do ok "ec spec '$s'" is_ec_spec "$s"; done
for s in '' EC ec= ec=4 ec=4+ ec=+2 ec=a+b ec:4+2 ec=4-2 erasure; do no "not an ec spec: '$s'" is_ec_spec "$s"; done

spec() { pool_spec "$1"; echo "$P_NAME|$P_APP|$P_EC"; }
eq "name only"           "data||"           "$(spec data)"
eq "name and app"        "rbd|rbd|"         "$(spec rbd:rbd)"
eq "app and ec"          "data|rgw|ec"      "$(spec data:rgw:ec)"
eq "app and ec=K+M"      "data|rgw|ec=4+2"  "$(spec data:rgw:ec=4+2)"
eq "ec before app"       "vms|rbd|ec=2+1"   "$(spec vms:ec=2+1:rbd)"
eq "ec without app"      "cold||ec"         "$(spec cold:ec)"
eq "empty parts skipped" "data|rgw|"        "$(spec data::rgw)"

# --- ec_pick <spec> <hosts with OSDs> <OSDs> -------------------------------
pick() { if ec_pick "$@"; then echo "$EC_PICK"; else echo "ERR: $EC_ERR"; fi; }
eq "auto, 1 host, 3 OSDs: 2+1 over OSDs"  "2 1 osd"  "$(pick ec 1 3)"
eq "auto, 1 host, 4 OSDs: 2+2 over OSDs"  "2 2 osd"  "$(pick ec 1 4)"
eq "auto, 1 host, 5 OSDs: still 2+2"      "2 2 osd"  "$(pick ec 1 5)"
eq "auto, 1 host, 6 OSDs: 4+2 over OSDs"  "4 2 osd"  "$(pick ec 1 6)"
eq "auto, 1 host, 12 OSDs: 4+2 at most"   "4 2 osd"  "$(pick ec 1 12)"
eq "auto, 3 hosts: 2+1 over hosts"        "2 1 host" "$(pick ec 3 9)"
eq "auto, 4 hosts: 2+2 over hosts"        "2 2 host" "$(pick ec 4 4)"
eq "auto, 6 hosts: 4+2 over hosts"        "4 2 host" "$(pick ec 6 12)"
eq "auto, 2 hosts: over OSDs"             "4 2 osd"  "$(pick ec 2 8)"
eq "auto, 2 OSDs: too few"                "ERR: erasure coding needs at least 3 OSDs, the cluster has 2" "$(pick ec 1 2)"
eq "4+2 over hosts when there are 6"      "4 2 host" "$(pick ec=4+2 6 6)"
eq "4+2 over OSDs with 5 hosts"           "4 2 osd"  "$(pick ec=4+2 5 10)"
eq "4+2 on one host with 6 OSDs"          "4 2 osd"  "$(pick ec=4+2 1 6)"
eq "4+2 with 5 OSDs"                      "ERR: ec=4+2 needs 6 OSDs, the cluster has 5" "$(pick ec=4+2 1 5)"
eq "k below 2"                            "ERR: k must be 2 or more (got ec=1+2)" "$(pick ec=1+2 1 9)"
eq "m of 0"                               "ERR: m must be 1 or more (got ec=2+0)" "$(pick ec=2+0 1 9)"
eq "wide 8+3"                             "8 3 osd"  "$(pick ec=8+3 1 11)"

# --- ec_requests -----------------------------------------------------------
fresh; RGW_DATA_POOL=default.rgw.buckets.data
C_pools='rbd:rbd, data:rgw:ec=4+2,cold:ec' C_rgw_data_pool=ec
eq "every EC request" $'pool data ec=4+2\npool cold ec\nrgw_data_pool default.rgw.buckets.data ec' "$(ec_requests)"
C_pools='rbd:rbd' C_rgw_data_pool=replicated
eq "no EC requests" "" "$(ec_requests)"

# --- check_ec_inputs -------------------------------------------------------
chk_ec() { # <name> <exit code or 0> <pattern> <setting=value...>
  local n=$1 code=$2 pat=$3 kv; shift 3
  fresh
  for kv in "$@"; do printf -v "${kv%%=*}" '%s' "${kv#*=}"; done
  if [[ $code == 0 ]]; then lives "$n" check_ec_inputs
    [[ -z $pat || $OUT == *$pat* ]] || fail "$n: message" "expected /$pat/, got: $OUT"
  else dies "$n" "$code" "$pat" check_ec_inputs; fi
}
chk_ec "replicated pools pass"          0 ""  "C_pools=rbd:rbd, data:rgw"
chk_ec "rgw_data_pool replicated"       0 ""  C_rgw_data_pool=replicated C_osd=1
chk_ec "rgw_data_pool ec with 3 OSDs"   0 ""  C_rgw_data_pool=ec C_osd=3
chk_ec "rgw_data_pool ec=4+2 with 6"    0 ""  C_rgw_data_pool=ec=4+2 C_osd=6
chk_ec "rgw_data_pool bad"              2 "rgw_data_pool must be replicated, ec or ec=K+M (got 'erasure')" C_rgw_data_pool=erasure
chk_ec "rgw_data_pool ec, 1 OSD"        2 "rgw_data_pool default.rgw.buckets.data: erasure coding needs at least 3 OSDs" \
       C_rgw_data_pool=ec C_osd=1 RGW_DATA_POOL=default.rgw.buckets.data
chk_ec "pool ec=4+2 with 3 OSDs"        2 "pool data: ec=4+2 needs 6 OSDs, the cluster has 3" "C_pools=data:rgw:ec=4+2" C_osd=3
chk_ec "pool with a bad ec part"        2 "pools: 'ec=4' in 'data:rgw:ec=4' is not ec or ec=K+M" "C_pools=data:rgw:ec=4"
chk_ec "pool with a bad name"           2 "pools: 'da/ta:rgw' has no valid pool name" "C_pools=da/ta:rgw"
chk_ec "pool with no name"              2 "has no valid pool name" "C_pools=:rgw:ec"
chk_ec "a node leaves counts to the controller" 0 "" "C_pools=data:ec=4+2" C_osd=1 NODE=node1
chk_ec "hosts: counted over the cluster" 0 "" "C_pools=data:ec=2+1" C_osd=0 MULTI=1 OSD_HOSTS=3 TOT_OSD=3
chk_ec "hosts: too few OSDs over all"   2 "needs 6 OSDs, the cluster has 4" "C_pools=data:ec=4+2" MULTI=1 OSD_HOSTS=2 TOT_OSD=4
chk_ec "few hosts: chunks over OSDs warns" 0 "EC 2+1 needs 3 hosts with OSDs, there are 2" \
       "C_pools=data:ec=2+1" MULTI=1 OSD_HOSTS=2 TOT_OSD=4
chk_ec "few hosts is an error for production" 2 "EC 2+1 needs 3 hosts with OSDs, there are 2" \
       "C_pools=data:ec=2+1" MULTI=1 OSD_HOSTS=2 TOT_OSD=4 PROFILE=production
chk_ec "one host over OSDs does not warn" 0 "" "C_pools=data:ec=2+1" C_osd=3
[[ $OUT != *"hosts with OSDs"* ]] && pass "one host: no host warning" || fail "one host: no host warning" "$OUT"

# --- small helpers ---------------------------------------------------------
eq "profile name"        localceph-ec-4-2-host "$(ec_profile_name 4 2 host)"
eq "pg_num 3 OSDs, 2+1"  32  "$(ec_pg_num 2 1 3)"    # 50
eq "pg_num 6 OSDs, 4+2"  32  "$(ec_pg_num 4 2 6)"    # 50
eq "pg_num 1 OSD"        16  "$(ec_pg_num 2 1 1)"    # 16
eq "pg_num floor of 8"    8   "$(ec_pg_num 4 2 1)"    # 8
eq "pg_num 24 OSDs, 2+1" 256 "$(ec_pg_num 2 1 24)"   # 400
eq "pg_num capped at 256" 256 "$(ec_pg_num 2 1 1000)"
eq "pg_num 12 OSDs, 4+2" 64  "$(ec_pg_num 4 2 12)"   # 100

# --- the Ceph side, faked --------------------------------------------------
LOG=/dev/null
CALLS=$TMP/calls
declare -A FAKE_POOLS=() FAKE_PROFILES=()
FAKE_TREE=''
ceph_cmd() {
  local a="$*"
  case $a in
    'osd tree') printf '%s\n' "$FAKE_TREE" ;;
    'osd pool ls detail')
      local p i=1
      for p in "${!FAKE_POOLS[@]}"; do
        echo "pool $i '$p' ${FAKE_POOLS[$p]%%|*} size 3 min_size 2 crush_rule 0"; i=$((i + 1))
      done ;;
    'osd erasure-code-profile get '*)
      [[ -n ${FAKE_PROFILES[$4]:-} ]] || return 2
      tr ' ' '\n' <<<"${FAKE_PROFILES[$4]}" ;;
    'osd pool get '*' erasure_code_profile') echo "erasure_code_profile: ${FAKE_POOLS[$4]#*|}" ;;
    *)
      echo "ceph $a" >>"$CALLS"
      case $a in
        'osd erasure-code-profile set '*) FAKE_PROFILES[$4]="${*:5}" ;;
        'osd pool create '*)
          if [[ ${7:-} == erasure ]]; then FAKE_POOLS[$4]="erasure|$8"; else FAKE_POOLS[$4]=replicated; fi ;;
      esac ;;
  esac
}
tool_cmd() { echo "$*" >>"$CALLS"; }
warn() { echo "WARN: $*" >>"$CALLS"; }
reset_fake() { FAKE_POOLS=() FAKE_PROFILES=() FAKE_TREE='' POOL_DESC='' EC_DESC=''; : >"$CALLS"; }
tree_of() { # <hosts> <osds per host>
  local h o n=0
  FAKE_TREE='ID CLASS WEIGHT TYPE NAME STATUS'$'\n''-1 0.1 root default'
  for ((h = 0; h < $1; h++)); do
    FAKE_TREE+=$'\n'"-$((h + 2)) 0.1 host node$h"
    for ((o = 0; o < $2; o++)); do FAKE_TREE+=$'\n'"$n hdd 0.01 osd.$n up 1.0"; n=$((n + 1)); done
  done
}

tree_of 1 3; eq "live counts, 1 host 3 OSDs" "1 3" "$(ec_live_counts)"
tree_of 4 2; eq "live counts, 4 hosts 8 OSDs" "4 8" "$(ec_live_counts)"
FAKE_TREE='';  eq "live counts, no answer" "0 0" "$(ec_live_counts)"

reset_fake; FAKE_POOLS=([rbd]=replicated [data]='erasure|p')
eq "pool_type replicated" replicated "$(pool_type rbd)"
eq "pool_type erasure"    erasure    "$(pool_type data)"
eq "pool_type missing"    ""         "$(pool_type nope)"
eq "pool_type is exact"   ""         "$(pool_type rb)"

calls() { cat "$CALLS"; }

# A replicated pool for RGW.
reset_fake; tree_of 1 3
create_pool_entry data:rgw
eq "replicated pool: commands" $'ceph osd pool create data\nceph osd pool application enable data rgw' "$(calls)"
eq "replicated pool: summary" "data (rgw)" "$POOL_DESC"

reset_fake
create_pool_entry rbd:rbd
eq "rbd pool is initialised" $'ceph osd pool create rbd\nrbd pool init rbd' "$(calls)"

reset_fake
create_pool_entry plain
eq "pool without app" "ceph osd pool create plain" "$(calls)"
eq "summary without app" plain "$POOL_DESC"

# An EC pool, chosen from the live cluster.
reset_fake; tree_of 1 4
create_pool_entry data:rgw:ec
eq "EC pool: profile, pool, overwrites, app" "$(printf '%s\n' \
  'ceph osd erasure-code-profile set localceph-ec-2-2-osd k=2 m=2 crush-failure-domain=osd' \
  'ceph osd pool create data 32 32 erasure localceph-ec-2-2-osd' \
  'ceph osd pool set data allow_ec_overwrites true' \
  'ceph osd pool application enable data rgw')" "$(calls)"
eq "EC pool: summary" "data (rgw, EC 2+2 per osd)" "$POOL_DESC"

# The profile is made once and shared.
: >"$CALLS"
create_pool_entry cold:ec
[[ $(calls) != *"erasure-code-profile set"* ]] && pass "existing EC profile is reused" || fail "existing EC profile is reused" "$(calls)"
eq "EC pool without app" "cold (EC 2+2 per osd)" "$POOL_DESC"

# Over hosts.
reset_fake; tree_of 6 2
create_pool_entry data:rgw:ec=4+2
[[ $(calls) == *"k=4 m=2 crush-failure-domain=host"* ]] && pass "EC over hosts" || fail "EC over hosts" "$(calls)"
eq "EC over hosts: summary" "data (rgw, EC 4+2 per host)" "$POOL_DESC"

# Not enough OSDs now, though the config check passed: die.
reset_fake; tree_of 1 2
dies "EC pool on too few live OSDs" 1 "Pool data: erasure coding needs at least 3 OSDs" create_pool_entry data:ec

# RBD with EC: metadata replicated, data in <name>-data.
reset_fake; tree_of 1 3
create_pool_entry vms:rbd:ec
eq "RBD on EC: commands" "$(printf '%s\n' \
  'ceph osd pool create vms' 'rbd pool init vms' \
  'ceph osd erasure-code-profile set localceph-ec-2-1-osd k=2 m=1 crush-failure-domain=osd' \
  'ceph osd pool create vms-data 32 32 erasure localceph-ec-2-1-osd' \
  'ceph osd pool set vms-data allow_ec_overwrites true' \
  'ceph osd pool application enable vms-data rbd' \
  'rbd config pool set vms rbd_default_data_pool vms-data')" "$(calls)"
eq "RBD on EC: summary" "vms (rbd, data in vms-data: EC 2+1 per osd)" "$POOL_DESC"

# Run again: nothing is made twice, the summary reads the existing profile.
: >"$CALLS"
create_pool_entry vms:rbd:ec
eq "RBD on EC again: only the data pool setting" "rbd config pool set vms rbd_default_data_pool vms-data" "$(calls)"
eq "RBD on EC again: summary" "vms (rbd, data in vms-data: EC 2+1 per osd)" "$POOL_DESC"
: >"$CALLS"
create_pool_entry data2:ec 2>/dev/null; : >"$CALLS"
create_pool_entry data2:ec
eq "existing EC pool: nothing to do" "" "$(calls)"
eq "existing EC pool: summary" "data2 (EC 2+1 per osd)" "$POOL_DESC"

# A pool cannot change type: warn and keep it.
reset_fake; tree_of 1 3; FAKE_POOLS=([data]=replicated)
create_pool_entry data:rgw:ec
eq "replicated pool asked to be EC: kept" \
  "WARN: Pool data is replicated, but 'pools' asks for erasure coding: kept as it is (a pool cannot change type; delete it to make it again)." "$(calls)"
eq "kept pool summary" "data (rgw)" "$POOL_DESC"
reset_fake; FAKE_POOLS=([data]='erasure|p')
create_pool_entry data:rgw
eq "EC pool asked to be replicated: kept" \
  "WARN: Pool data is erasure coded, but 'pools' asks for a replicated one: kept as it is (a pool cannot change type)." "$(calls)"

# ec_pools: what remove-host checks.
reset_fake
FAKE_POOLS=([rbd]=replicated [a]='erasure|pa' [b]='erasure|pb')
FAKE_PROFILES=([pa]='k=4 m=2 crush-failure-domain=host plugin=jerasure' [pb]='k=2 m=1 crush-failure-domain=osd')
eq "pool_ec_desc" "4+2 per host" "$(pool_ec_desc a)"
eq "ec_pools: EC pools only, k+m and domain" $'a 6 host\nb 3 osd' "$(ec_pools | sort)"

finish
