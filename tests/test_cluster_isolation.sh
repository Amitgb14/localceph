#!/usr/bin/env bash
# Tests that a command only acts on the containers of its own cluster (the
# fsid in DATA_DIR's state, or in a node's config), never on another
# localceph cluster's on the same machine. No cluster or container runtime
# needed: a fake runtime holds two clusters' containers.
#
#   bash tests/test_cluster_isolation.sh
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SCRIPT=$HERE/../localceph.sh
TMP=$(mktemp -d)
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT

# Load every function (localceph.sh and lib/); sourced, it runs no command.
# shellcheck disable=SC1090
source "$SCRIPT"
set +eE
trap - ERR
trap cleanup EXIT

FAILS=0
pass() { printf 'ok   %s\n' "$1"; }
fail() { printf 'FAIL %s\n' "$1"; [[ -n ${2:-} ]] && printf '     %s\n' "$2"; FAILS=$((FAILS + 1)); }
check() { # <name> <expected> <got>
  if [[ $2 == "$3" ]]; then pass "$1"; else fail "$1" "expected [$2], got [$3]"; fi
}

# --- a fake container runtime ---------------------------------------------
# Containers: "name fsid node type running". Calls that change anything
# are recorded in $CALLS.
CONTAINERS=()
CALLS=$TMP/calls
fake_ps() {
  local all=0 f fsid='' type='' fmt='' c name cf node t run
  while (($# > 0)); do
    case $1 in
      -a) all=1 ;;
      --filter) f=$2; shift
        case $f in
          label=localceph.fsid=*) fsid=${f#label=localceph.fsid=} ;;
          label=localceph.type=*) type=${f#label=localceph.type=} ;;
        esac ;;
      --format) fmt=$2; shift ;;
    esac
    shift
  done
  for c in "${CONTAINERS[@]}"; do
    read -r name cf node t run <<<"$c"
    [[ -z $fsid || $cf == "$fsid" ]] || continue
    [[ -z $type || $t == "$type" ]] || continue
    ((all)) || [[ $run == true ]] || continue
    [[ $node == - ]] && node=''
    case $fmt in
      '{{.Names}} '*) echo "$name $node" ;;
      '{{index .Labels "localceph.fsid"}} '*) echo "$cf $node" ;;
    esac
  done
}
fake_inspect() { # -f FMT NAME
  local want=$3 c name cf node t run
  for c in "${CONTAINERS[@]}"; do
    read -r name cf node t run <<<"$c"
    [[ $name == "$want" ]] && { echo "$run $cf"; return 0; }
  done
  echo "Error: no such container $want" >&2
  return 125
}
rt() {
  case $1 in
    ps) shift; fake_ps "$@" ;;
    inspect) shift; fake_inspect "$@" ;;
    *) echo "$*" >>"$CALLS" ;;
  esac
}
RT=podman

A=aaaa-1111 B=bbbb-2222
reset_world() {
  CONTAINERS=(
    "localceph-mon.a $A - mon true"
    "localceph-osd.0 $A - osd true"
    "localceph-osd.1 $A - osd false"
  )
  : >"$CALLS"
}
use_data_dir() { # <dir> [fsid]
  DATA_DIR=$TMP/$1 STATE_FILE=$TMP/$1/state NODE='' LOG=/dev/null
  mkdir -p "$DATA_DIR"
  if [[ -n ${2:-} ]]; then echo "fsid=$2" >"$STATE_FILE"; else rm -f "$STATE_FILE"; fi
}
set_defaults
OPT_YES=1 FORCE=0

# --- listing ----------------------------------------------------------------

reset_world
use_data_dir a "$A"
check "own cluster: every container listed" \
  "localceph-mon.a localceph-osd.0 localceph-osd.1" "$(our_containers | paste -sd' ' -)"
check "own cluster: running mon found" "localceph-mon.a" "$(running_mon)"
check "own cluster: container_state running" running "$(container_state mon.a)"
check "own cluster: container_state stopped" stopped "$(container_state osd.1)"

use_data_dir empty
check "no cluster here: nothing listed" "" "$(our_containers)"
check "no cluster here: no running mon" "" "$(running_mon)"
check "no cluster here: another cluster's mon.a is absent" absent "$(container_state mon.a)"

use_data_dir b "$B"
check "other cluster: nothing listed" "" "$(our_containers)"
check "other cluster: its osd.0 is absent" absent "$(container_state osd.0)"
check "other cluster: other_clusters names it" "$A" "$(other_clusters)"

# --- down, purge and stop leave another cluster alone ------------------------

reset_world
use_data_dir empty
out=$(cmd_down 2>&1)
check "down with no cluster here: nothing stopped" "" "$(cat "$CALLS")"
if grep -q "Left alone: .*fsid $A" <<<"$out"; then pass "down says another cluster was left alone"
else fail "down says another cluster was left alone" "$out"; fi

reset_world
use_data_dir b "$B"
out=$(cmd_down 2>&1)
check "down of another cluster: nothing stopped" "" "$(cat "$CALLS")"

reset_world
rm -rf "$TMP/gone"; DATA_DIR=$TMP/gone STATE_FILE=$TMP/gone/state NODE=''
out=$(cmd_purge 2>&1)
check "purge with no cluster here: nothing removed" "" "$(cat "$CALLS")"
if grep -q "Left alone: .*fsid $A" <<<"$out"; then pass "purge says another cluster was left alone"
else fail "purge says another cluster was left alone" "$out"; fi

reset_world
use_data_dir b "$B"
out=$( (resolve_daemons osd.0) 2>&1 )
if grep -q "No daemon named osd.0" <<<"$out"; then pass "stop osd.0 of another cluster: no such daemon"
else fail "stop osd.0 of another cluster: no such daemon" "$out"; fi

reset_world
use_data_dir a "$A"
cmd_down >/dev/null 2>&1
check "down of own cluster: sets noout on its mon, stops its containers" \
  "exec -i localceph-mon.a ceph --connect-timeout 15 osd set noout|stop -t 30 localceph-osd.0|stop -t 30 localceph-osd.1|stop -t 30 localceph-mon.a" \
  "$(paste -sd'|' "$CALLS")"

# --- up still refuses to start next to another cluster ------------------------

reset_world
use_data_dir empty
out=$( (other_cluster_check) 2>&1 ); rc=$?
if ((rc != 0)) && grep -q "fsid $A" <<<"$out"; then pass "up refuses while another cluster has containers"
else fail "up refuses while another cluster has containers" "rc=$rc $out"; fi

# --- a node of a multi-host cluster: its own fsid and node only --------------

CONTAINERS=(
  "localceph-n1-osd.0 $A n1 osd true"
  "localceph-n2-osd.1 $A n2 osd true"
  "localceph-n1-osd.5 $B n1 osd true"
)
use_data_dir node
NODE=n1 C_node_fsid=$A
check "node: only this node's containers of this cluster" "localceph-n1-osd.0" "$(our_containers)"
NODE='' C_node_fsid=''

echo
if ((FAILS)); then echo "$FAILS test(s) failed"; exit 1; fi
echo "all tests passed"
