#!/usr/bin/env bash
# Tests for the dev profile's RGW garbage collection settings and for
# check's disk-space test (check_file_space). No cluster or container
# runtime needed: the script's functions are loaded without running main.
#
#   bash tests/test_dev_gc_disk_check.sh
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SCRIPT=$HERE/../localceph.sh
TMP=$(mktemp -d)
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT

# Load every function, but not the final 'main "$@"'.
grep -qx 'main "$@"' "$SCRIPT" || { echo "localceph.sh no longer ends in main \"\$@\""; exit 1; }
# shellcheck disable=SC1090
source <(sed '/^main "\$@"$/d' "$SCRIPT")
set +eE
trap - ERR
trap cleanup EXIT

FAILS=0
pass() { printf 'ok   %s\n' "$1"; }
fail() { printf 'FAIL %s\n' "$1"; [[ -n ${2:-} ]] && printf '     %s\n' "$2"; FAILS=$((FAILS + 1)); }

reset_checks() { CHK_ST=() CHK_NM=() CHK_DT=() CHK_FX=(); }

# Run check_file_space with df reporting <total> and <avail> bytes.
DF_TOTAL=0 DF_AVAIL=0
df() { printf 'Size Avail\n%s %s\n' "$DF_TOTAL" "$DF_AVAIL"; }

# --- dev profile: RGW frees deleted data after 5 minutes ------------------

conf_for_profile() { # <profile>
  set_defaults
  PROFILE=$1 NODE='' FSID=test-fsid C_mon=1 C_osd=1
  DATA_DIR=$TMP/conf-$1
  mkdir -p "$DATA_DIR/etc"
  write_ceph_conf
  cat "$DATA_DIR/etc/ceph.conf"
}

conf=$(conf_for_profile dev)
for kv in 'rgw_gc_obj_min_wait = 300' 'rgw_gc_processor_period = 300'; do
  if grep -qxF "$kv" <<<"$conf"; then pass "dev ceph.conf has '$kv'"
  else fail "dev ceph.conf has '$kv'" "got: $(grep rgw_gc <<<"$conf" || echo 'no rgw_gc lines')"; fi
done
for p in benchmark production; do
  conf=$(conf_for_profile "$p")
  if grep -q rgw_gc <<<"$conf"; then fail "$p ceph.conf keeps RGW GC defaults" "$(grep rgw_gc <<<"$conf")"
  else pass "$p ceph.conf keeps RGW GC defaults"; fi
done

# --- check_file_space: count what existing sparse files can still grow by --

G=$((1024 ** 3))
setup_osds() { # <n existing 10G sparse image files>
  set_defaults
  PROFILE=dev DATA_DIR=$TMP/space-$RANDOM OSD_SIZE_BYTES=$((10 * G))
  local i
  for ((i = 0; i < $1; i++)); do
    mkdir -p "$DATA_DIR/osd/ceph-$i"
    truncate -s 10G "$DATA_DIR/osd/ceph-$i/block"   # sparse: uses ~0 bytes
  done
}

expect() { # <name> <status> <detail pattern>
  local st=${CHK_ST[0]:-none} dt=${CHK_DT[0]:-}
  if [[ $st == "$2" && $dt == *$3* ]]; then pass "$1"
  else fail "$1" "expected $2 /$3/, got $st: $dt"; fi
}

# 3 existing empty 10G files can grow by 30G; only 20G free. No new files,
# so the old check (new files only) said nothing.
setup_osds 3; reset_checks
DF_TOTAL=$((100 * G)) DF_AVAIL=$((20 * G))
check_file_space 0
expect "existing files that would fill the disk warn" WARN "OSDs would stop when the disk fills"

# 30G fits in 35G free, but leaves 5% of 100G: below dev's 10% MON_DISK_LOW.
setup_osds 3; reset_checks
DF_TOTAL=$((100 * G)) DF_AVAIL=$((35 * G))
check_file_space 0
expect "growth down to MON_DISK_LOW warns (dev, 10%)" WARN "MON_DISK_LOW"

# Same numbers leave 15%: fine for dev, but below 30% for other profiles.
setup_osds 3; reset_checks
DF_TOTAL=$((100 * G)) DF_AVAIL=$((45 * G))
check_file_space 0
expect "15% left passes with dev" PASS "may grow by 30G"
PROFILE=benchmark; reset_checks
check_file_space 0
expect "15% left warns with benchmark (30%)" WARN "at 30% or less"

# New files still count: 1 existing + 2 new = 30G.
setup_osds 1; reset_checks
DF_TOTAL=$((100 * G)) DF_AVAIL=$((25 * G))
check_file_space 2
expect "new and existing files together" WARN "may grow by 30G more"

# Plenty of space.
setup_osds 2; reset_checks
DF_TOTAL=$((1000 * G)) DF_AVAIL=$((900 * G))
check_file_space 1
expect "plenty of space passes" PASS "may grow by 30G, 900G free"

echo
if ((FAILS)); then echo "$FAILS test(s) failed"; exit 1; fi
echo "all tests passed"
