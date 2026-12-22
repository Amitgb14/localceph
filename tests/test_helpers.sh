#!/usr/bin/env bash
# Tests for small helpers: durations, numbers and booleans, lists, JSON,
# monitor names and addresses, pool size, release names, RGW addresses.
#
#   bash tests/test_helpers.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# --- fmt_dur: microseconds -> 0.4s, 12s, 1m 05s, 1h 02m --------------------
eq "fmt_dur 0"              0.0s     "$(fmt_dur 0)"
eq "fmt_dur 0.4s"           0.4s     "$(fmt_dur 400000)"
eq "fmt_dur 9.99s"          9.9s     "$(fmt_dur 9990000)"
eq "fmt_dur 10s"            10s      "$(fmt_dur 10000000)"
eq "fmt_dur 59s"            59s      "$(fmt_dur 59999999)"
eq "fmt_dur 65s"            "1m 05s" "$(fmt_dur 65000000)"
eq "fmt_dur 59m 59s"        "59m 59s" "$(fmt_dur 3599000000)"
eq "fmt_dur 1h 02m"         "1h 02m" "$(fmt_dur 3720000000)"
eq "fmt_dur 25h"            "25h 00m" "$(fmt_dur 90000000000)"

# --- is_num, is_true -------------------------------------------------------
for v in 0 7 300 0012; do ok "is_num '$v'" is_num "$v"; done
for v in '' -1 1.5 ' 3' 3a abc; do no "is_num '$v' is not" is_num "$v"; done
for v in 1 true TRUE yes Yes on ON; do ok "is_true '$v'" is_true "$v"; done
for v in '' 0 false no off maybe 2; do no "is_true '$v' is not" is_true "$v"; done

# --- split_list: one item per line, trimmed, empty items as '-' -------------
eq "split_list empty"        ""            "$(split_list '')"
eq "split_list one"          "a"           "$(split_list 'a')"
eq "split_list trims"        $'a\nb\nc'    "$(split_list ' a , b,c ')"
eq "split_list keeps gaps"   $'/dev/sdb\n-\n/dev/sdd' "$(split_list '/dev/sdb,,/dev/sdd')"
eq "split_list inner spaces" "ab"          "$(split_list 'a b')"
C_osd_devices='/dev/sdb, ,/dev/sdc'
eq "osd_devices drops gaps"  $'/dev/sdb\n/dev/sdc' "$(osd_devices)"
C_osd_devices=''
eq "osd_devices none"        ""            "$(osd_devices)"

# --- JSON ------------------------------------------------------------------
eq "json_str plain"     '"abc"'            "$(json_str abc)"
eq "json_str empty"     '""'               "$(json_str '')"
eq "json_str quote"     '"a\"b"'           "$(json_str 'a"b')"
eq "json_str backslash" '"a\\b"'           "$(json_str 'a\b')"
eq "json_str newline"   '"a\nb"'           "$(json_str $'a\nb')"
eq "json_str tab"       '"a\tb"'           "$(json_str $'a\tb')"
eq "json_str drops CR"  '"ab"'             "$(json_str $'a\rb')"
eq "json_list empty"    '[]'               "$(json_list)"
eq "json_list items"    '["a","b c","d\"e"]' "$(json_list a 'b c' 'd"e')"
if command -v python3 >/dev/null; then
  s=$(json_list $'x\ty' 'q"\' $'1\n2')
  if python3 -c 'import json,sys; assert json.loads(sys.argv[1]) == ["x\ty", "q\"\\", "1\n2"]' "$s" 2>/dev/null
  then pass "json_list round-trips through a JSON parser"
  else fail "json_list round-trips through a JSON parser" "$s"; fi
fi

# --- monitors --------------------------------------------------------------
eq "mon_name 0" a "$(mon_name 0)"
eq "mon_name 1" b "$(mon_name 1)"
eq "mon_name 8" i "$(mon_name 8)"
C_host_ip=10.0.0.5 C_mon_port=3300 C_mon_v1_port=6789
eq "mon_addrv 0" "[v2:10.0.0.5:3300,v1:10.0.0.5:6789]" "$(mon_addrv 0)"
eq "mon_addrv 2" "[v2:10.0.0.5:3302,v1:10.0.0.5:6791]" "$(mon_addrv 2)"

# --- pool_size: auto follows OSDs (or hosts), 1..3 -------------------------
set_defaults
unset POOL_DOMAINS
for n in 0:1 1:1 2:2 3:3 7:3; do
  C_osd=${n%%:*}
  eq "pool_size auto with $C_osd OSDs" "${n#*:}" "$(pool_size)"
done
C_osd=5 POOL_DOMAINS=2
eq "pool_size auto follows host count" 2 "$(pool_size)"
unset POOL_DOMAINS
C_node_domains=1
eq "pool_size auto follows node_domains" 1 "$(pool_size)"
C_node_domains='' C_pool_size=2
eq "pool_size fixed" 2 "$(pool_size)"
set_defaults; profile_defaults production
eq "production pool size is 3" 3 "$(pool_size)"

# --- release_name: image -> release, or its tag ----------------------------
for r in "${!RELEASE_TAGS[@]}"; do
  eq "release_name $r" "$r" "$(release_name "$CEPH_REPO:${RELEASE_TAGS[$r]}")"
done
eq "release_name other tag" v18.2.4 "$(release_name quay.io/ceph/ceph:v18.2.4)"
eq "release_name other repo" "${RELEASE_TAGS[squid]}" "$(release_name example.com/ceph:${RELEASE_TAGS[squid]})"

# --- RGW addresses and ids -------------------------------------------------
C_host_ip=192.168.1.10 C_rgw_bind=''
eq "rgw_listen_ip default" 192.168.1.10 "$(rgw_listen_ip)"
eq "rgw_reach_ip default"  192.168.1.10 "$(rgw_reach_ip)"
C_rgw_bind=0.0.0.0
eq "rgw_listen_ip any"     0.0.0.0      "$(rgw_listen_ip)"
eq "rgw_reach_ip any uses host ip" 192.168.1.10 "$(rgw_reach_ip)"
C_rgw_bind=10.1.1.1
eq "rgw_reach_ip bound"    10.1.1.1     "$(rgw_reach_ip)"
NODE=''
eq "rgw_id one host" 0 "$(rgw_id 0)"
NODE=node2
eq "rgw_id multi-host" node2.1 "$(rgw_id 1)"
NODE=''

# --- layouts and profiles --------------------------------------------------
for l in "${LAYOUTS[@]}"; do
  ok "layout '$l' has counts" eval 'layout_text "$l" >/dev/null'
  [[ -n $(layout_desc "$l") ]] && pass "layout '$l' has a description" || fail "layout '$l' has a description"
done
no "unknown layout" eval 'layout_text nope >/dev/null'
for p in "${PROFILE_NAMES[@]}"; do
  [[ -n $(profile_desc "$p") ]] && pass "profile '$p' has a description" || fail "profile '$p' has a description"
done
PROFILE=dev;        no "dev is not strict" strict
eq "sev dev" WARN "$(sev)"
PROFILE=benchmark;  ok "benchmark is strict" strict
eq "sev benchmark" FAIL "$(sev)"
PROFILE=production; ok "production is strict" strict

finish
