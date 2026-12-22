#!/usr/bin/env bash
# Tests for what localceph accepts from the user before it touches
# anything: check_inputs (settings), parse_opts (command-line options) and
# parse_hosts (the multi-host 'hosts' and 'per_host' settings).
#
#   bash tests/test_inputs.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

unset MON MGR OSD RGW
# OSD_HOSTS and TOT_OSD: set by parse_hosts before check_inputs in multi-host mode.
fresh() { set_defaults; NODE='' MULTI=0 ROOTLESS=0 NODE_OVR=() OSD_HOSTS=1 TOT_OSD=1; }

# --- check_inputs ----------------------------------------------------------
fresh
lives "defaults are valid" check_inputs
check_inputs
eq "osd_size 10G in bytes" 10737418240 "$OSD_SIZE_BYTES"
fresh; C_osd_size=2g; check_inputs
eq "lower-case sizes" 2147483648 "$OSD_SIZE_BYTES"

bad() { # <name> <exit code> <pattern> <setting=value...>
  local n=$1 code=$2 pat=$3 kv; shift 3
  fresh
  for kv in "$@"; do printf -v "${kv%%=*}" '%s' "${kv#*=}"; done
  dies "$n" "$code" "$pat" check_inputs
}
good() { # <name> <setting=value...>
  local n=$1 kv; shift
  fresh
  for kv in "$@"; do printf -v "${kv%%=*}" '%s' "${kv#*=}"; done
  lives "$n" check_inputs
}

bad  "MON must be a number"      1 "MON must be a number (got 'x')" C_mon=x
bad  "OSD must be a number"      1 "OSD must be a number"           C_osd=-1
bad  "MON=0"                     1 "between 1 and 9"                C_mon=0
bad  "MON=10"                    1 "between 1 and 9"                C_mon=10
good "MON=9"                                                        C_mon=9
good "MON=2 only warns"                                             C_mon=2
[[ $OUT == *"MON=2 is even"* ]] && pass "even MON count warns" || fail "even MON count warns" "$OUT"
good "MGR=0 only warns"                                             C_mgr=0
[[ $OUT == *"MGR=0"* ]] && pass "MGR=0 warns" || fail "MGR=0 warns" "$OUT"
bad  "RGW needs an OSD"          1 "RGW needs at least one OSD"     C_rgw=1 C_osd=0
good "OSD=0 without RGW"                                            C_osd=0
good "multi-host skips whole-cluster counts"                        C_mon=0 MULTI=1
good "a node skips whole-cluster counts"                            C_mon=4 NODE=node1

bad  "pool_size 0"               1 "pool_size must be"              C_pool_size=0
bad  "pool_size words"           1 "pool_size must be"              C_pool_size=two
good "pool_size 2"                                                  C_pool_size=2

bad  "osd_size not a size"       1 "is not a size"                  C_osd_size=big
bad  "osd_size below 1G"         1 "at least 1G"                    C_osd_size=512M
good "osd_size 1G"                                                  C_osd_size=1G

bad  "ceph_options needs key=value" 2 "'debug_osd' is not key=value" "C_ceph_options=debug_osd"
bad  "ceph_options key charset"  2 "is not key=value"               "C_ceph_options=Bad-Key=1"
good "ceph_options list"                                            "C_ceph_options=osd_op_num_shards=8, bluestore_cache_autotune=false"
good "ceph_options with empty items"                                "C_ceph_options=a=1,,b=2"

good "osd_cpus ranges"                                              "C_osd_cpus=0-3, 4-7, 8,9"
good "osd_cpus with a gap"                                          "C_osd_cpus=0-1,,2-3"
bad  "osd_cpus not a list"       2 "'a-b' is not a CPU list"        "C_osd_cpus=a-b"

good "rgw_bind address"                                             C_rgw_bind=192.168.1.5
good "rgw_bind any"                                                 C_rgw_bind=0.0.0.0
bad  "rgw_bind host name"        2 "rgw_bind must be an IPv4"       C_rgw_bind=localhost
bad  "rgw_bind IPv6"             2 "rgw_bind must be an IPv4"       C_rgw_bind=::
bad  "rgw_bind one address with hosts" 2 "can only be 0.0.0.0"      C_rgw_bind=10.0.0.1 MULTI=1
good "rgw_bind any with hosts"                                      C_rgw_bind=0.0.0.0 NODE=node1

for n in localhost s3.example.com a S3-test.local; do good "rgw_dns_name $n" "C_rgw_dns_name=$n"; done
for n in -bad bad- 'a b' 'http://x' 'x_y'; do bad "rgw_dns_name '$n'" 2 "rgw_dns_name must be a host name" "C_rgw_dns_name=$n"; done

# --- parse_opts ------------------------------------------------------------
popts() {
  OPT_JSON='' OPT_YES='' OPT_WAIT_HEALTHY='' OPT_WAIT='' OPT_TIMEOUT='' OPT_PROFILE='' OPT_LAYOUT=''
  OPT_IGNORE_CHECKS='' OPT_OUTPUT='' OPT_SIGNAL=''
  parse_opts "$@"
}
popts --json -y --wait-healthy --ignore-checks
eq "flags" "1 1 1 1" "$OPT_JSON $OPT_YES $OPT_WAIT_HEALTHY $OPT_IGNORE_CHECKS"
popts --timeout 60 --profile benchmark --layout s3 -o out.json --signal KILL
eq "options with a value" "60 benchmark s3 out.json KILL" "$OPT_TIMEOUT $OPT_PROFILE $OPT_LAYOUT $OPT_OUTPUT $OPT_SIGNAL"
popts --timeout=5 --profile=production --layout=ha --signal=TERM
eq "--opt=value form" "5 production ha TERM" "$OPT_TIMEOUT $OPT_PROFILE $OPT_LAYOUT $OPT_SIGNAL"
popts --wait;    eq "--wait"    1 "$OPT_WAIT"
popts --no-wait; eq "--no-wait" 0 "$OPT_WAIT"
popts osd.0 --json mon.a
eq "arguments between options" "osd.0 mon.a" "${ARGS[*]}"
popts -- --json -x
eq "-- ends options" "--json -x" "${ARGS[*]}"
eq "-- leaves flags unset" "" "$OPT_JSON"
popts; eq "no arguments" 0 "${#ARGS[@]}"
dies "unknown option"          2 "Unknown option: --nope"           popts --nope
dies "--timeout needs a value" 2 "--timeout needs a number"         popts --timeout
dies "--timeout is a number"   2 "--timeout must be a number of seconds (got '1m')" popts --timeout 1m
dies "--timeout= is a number"  2 "--timeout must be a number of seconds (got '')" popts --timeout=
dies "--timeout '' is a number" 2 "--timeout must be a number"   popts --timeout ''
dies "-o needs a file"         2 "-o needs a file name"             popts -o
dies "--profile needs a name"  2 "--profile needs a name"           popts --profile
ARGS=(); lives "no_args with none" no_args
ARGS=(x); dies "no_args with one" 2 "Unexpected argument: x" no_args

# --- parse_hosts, host_totals, mon_map -------------------------------------
hosts() { # <hosts> [per_host]: parse with fresh settings
  fresh
  C_hosts=$1
  [[ -n ${2:-} ]] && C_per_host=$2
  C_public_network=$C_host_ip/32
  HN_MON=() HN_MGR=() HN_OSD=() HN_RGW=()
  parse_hosts
}
hosts 'node1=10.0.0.1, node2=10.0.0.2, node3=10.0.0.3'
eq "named hosts"         "node1 node2 node3"            "${HOST_NAMES[*]}"
eq "addresses"           "10.0.0.1 10.0.0.2 10.0.0.3"   "${HOST_ADDRS[*]}"
eq "per_host defaults"   "3 3 3 0"                      "$TOT_MON $TOT_MGR $TOT_OSD $TOT_RGW"
eq "pool spreads over hosts" 3                          "$POOL_DOMAINS"
eq "public network: the hosts" "10.0.0.1/32,10.0.0.2/32,10.0.0.3/32" "$C_public_network"
C_mon_port=3300 C_mon_v1_port=6789
eq "mon_map" "node1=[v2:10.0.0.1:3300,v1:10.0.0.1:6789];node2=[v2:10.0.0.2:3300,v1:10.0.0.2:6789];node3=[v2:10.0.0.3:3300,v1:10.0.0.3:6789]" "$(mon_map)"

hosts '127.0.0.1, 127.0.0.2'
eq "unnamed hosts get node<N>" "node1 node2" "${HOST_NAMES[*]}"
eq "loopback hosts share 127/8" 127.0.0.0/8 "$C_public_network"

fresh; C_hosts='a=10.0.0.1,b=10.0.0.2,c=10.0.0.3' C_per_host='mon=0 mgr=0 osd=2 rgw=1'
C_public_network=$C_host_ip/32 HN_MON=() HN_MGR=() HN_OSD=() HN_RGW=()
NODE_OVR=([b.mon]=1 [b.osd]=0 [c.mgr]=1)
parse_hosts
eq "per-host overrides" "1 1 4 3" "$TOT_MON $TOT_MGR $TOT_OSD $TOT_RGW"
eq "OSD hosts" 2 "$OSD_HOSTS"
eq "first MON host is the entry point" 1 "$M0"
eq "mon_map lists MON hosts only" "b=[v2:10.0.0.2:3300,v1:10.0.0.2:6789]" "$(mon_map)"

C_public_network=10.0.0.0/24
fresh; C_hosts='a=10.0.0.1' C_public_network=10.0.0.0/24 HN_MON=() HN_MGR=() HN_OSD=() HN_RGW=()
parse_hosts
eq "a set public_network is kept" 10.0.0.0/24 "$C_public_network"

capture eval 'OSD=5; hosts "a=10.0.0.1,b=10.0.0.2"; echo "$TOT_OSD"'
eq "OSD= is per host" 10 "$OUT"

dies "empty hosts"          2 "hosts is empty"               hosts ' , '
dies "bad host name"        2 "Host name 'Node1' is not valid" hosts 'Node1=10.0.0.1'
dies "name starts with a digit" 2 "is not valid"             hosts '1a=10.0.0.1'
dies "duplicate name"       2 "'a' appears twice"            hosts 'a=10.0.0.1,a=10.0.0.2'
dies "duplicate address"    2 "Address '10.0.0.1' appears twice" hosts 'a=10.0.0.1,b=10.0.0.1'
dies "bad per_host"         2 "per_host: 'disk=1' is not valid" hosts 'a=10.0.0.1' 'mon=1 disk=1'
dies "per_host not a number" 2 "per_host: 'osd=x'"           hosts 'a=10.0.0.1' 'osd=x'
dies "two MONs on a host"   2 "at most 1 MON per host"       hosts 'a=10.0.0.1' 'mon=2'
dies "two MGRs on a host"   2 "at most 1 MGR per host"       hosts 'a=10.0.0.1' 'mgr=2'
dies "no MON anywhere"      2 "No host runs a MON"           hosts 'a=10.0.0.1,b=10.0.0.2' 'mon=0'
capture eval 'NODE_OVR=([a.osd]=many); C_hosts=a=10.0.0.1; C_public_network=x; parse_hosts'
[[ $RC == 2 && $OUT == *"a: osd count 'many' is not a number"* ]] && pass "per-host count must be a number" || fail "per-host count must be a number" "exit $RC: $OUT"

finish
