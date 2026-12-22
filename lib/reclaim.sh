# SPDX-License-Identifier: Apache-2.0
# localceph.sh: reclaim: give the free space inside image-file OSDs back to
# the filesystem. Sourced by localceph.sh, not run on its own.

# ------------------------------------------------------------- reclaim ---
#
#   ./localceph.sh reclaim [--osd ID[,ID...]] [--quick] [--yes]
#
# An OSD stored in a file only grows: space BlueStore frees (deleted
# objects) stays allocated in the file, because Ceph sends no discards to a
# file ("discard not supported"). With the OSD stopped, BlueStore's own
# tool lists the areas it does not use (free-dump); those become holes in
# the file (fallocate PUNCH_HOLE, size kept), and fsck checks the OSD
# before it starts again (--deep by default: every byte against its
# checksum). One OSD at a time, each once Ceph says it may stop, with
# every PG active again before the next; noout meanwhile.

# Runs in a tool container (python3 is in the Ceph image), on the stopped
# OSD at argv[1], fsck deep if argv[2] == "deep". Exit codes:
#   0  punched and fsck passed
#   10 nothing changed (free-dump failed or its list did not fit the file)
#   11 punching stopped partway (fsck passed)
#   20 fsck failed
RECLAIM_PY=$(cat <<'EOF'
import ctypes, json, os, subprocess, sys
path, deep = sys.argv[1], sys.argv[2] == "deep"
block = os.path.join(path, "block")
tool = ["ceph-bluestore-tool", "--path", path, "--command"]
r = subprocess.run(tool + ["free-dump"], capture_output=True, text=True)
out = r.stdout
if r.returncode != 0 or "{" not in out:
    sys.stderr.write(r.stderr[-2000:]); print("free-dump failed"); sys.exit(10)
d = json.loads(out[out.index("{"):])
size = os.path.getsize(block)
ext = sorted((int(e["offset"], 16), int(e["length"], 16)) for e in d.get("extents", []))
prev = 0
for off, ln in ext:
    # In order, apart, inside the file, past the label at its start.
    if d.get("alloc_name") != "block" or d.get("capacity") != size or ln <= 0 \
            or off < max(prev, 0x2000) or off + ln > size:
        print(f"free-dump does not fit the file (area {off:#x}+{ln:#x}, size {size})"); sys.exit(10)
    prev = off + ln
libc = ctypes.CDLL("libc.so.6", use_errno=True)
fd = os.open(block, os.O_RDWR)
code = 0
for off, ln in ext:
    if libc.fallocate(fd, 3, ctypes.c_long(off), ctypes.c_long(ln)) != 0:  # KEEP_SIZE|PUNCH_HOLE
        print(f"fallocate failed at {off:#x}: {os.strerror(ctypes.get_errno())}"); code = 11; break
os.fsync(fd); os.close(fd)
r = subprocess.run(tool + ["fsck"] + (["--deep", "true"] if deep else []), capture_output=True, text=True)
if r.returncode != 0:
    sys.stderr.write((r.stdout + r.stderr)[-4000:]); print("fsck failed"); sys.exit(20)
print(f"{len(ext)} free areas, {sum(l for _, l in ext)} bytes")
sys.exit(code)
EOF
)

alloc_bytes() { stat -L -c '%b %B' "$1" | awk '{printf "%d\n", $1 * $2}'; } # <file>

# reclaim_sizes: this host's OSDs, "osd.<id> <bytes on disk> file|disk".
reclaim_sizes() {
  local d id
  for d in "$DATA_DIR"/osd/ceph-*; do
    [[ -f $d/done ]] || continue
    id=${d##*/ceph-}
    if [[ -f $d/localceph-device || -L $d/block ]]; then echo "osd.$id 0 disk"
    else echo "osd.$id $(alloc_bytes "$d/block") file"; fi
  done
}

# reclaim_osd <id> <deep|quick>: on this host. The caller has checked that
# the OSD may stop. Prints "osd.<id> <bytes before> <bytes after>". The
# OSD runs again afterwards, unless fsck failed: then it stays stopped.
reclaim_osd() {
  local id=$1 mode=$2 dir=$DATA_DIR/osd/ceph-$1 before after rc=0 out
  [[ -f $dir/done ]] || die "osd.$id is not on this host."
  [[ ! -f $dir/localceph-device && ! -L $dir/block ]] || die "osd.$id is on a disk, not in a file."
  before=$(alloc_bytes "$dir/block")
  # Stopping, punching, checking and starting must not be cut short by a
  # Ctrl-C on the controller (that would leave the OSD stopped and
  # unchecked): the runtime gets its own session, out of the terminal's
  # reach. This runs in a process of its own, so rt changes nowhere else.
  if command -v setsid >/dev/null; then rt() { setsid -w "$RT" "$@" 9>&-; }; fi
  run rt stop -t 60 "$(cname "osd.$id")" >/dev/null || true
  out=$(rt run --rm -i --net=host "${VOLS[@]}" --entrypoint python3 "$IMAGE" \
          - "/var/lib/ceph/osd/ceph-$id" "$mode" <<<"$RECLAIM_PY" 2>>"$LOG") || rc=$?
  log "reclaim osd.$id: rc=$rc $out"
  if ((rc == 20)); then
    die "osd.$id: fsck failed after punching its free space: it stays stopped." \
      "see $LOG; nothing else was changed"
  fi
  # Its container is only stopped: start that one (start_daemon would read
  # a failed inspect as "no container" and try to create a second one).
  local started=0
  for _ in 1 2 3 4 5; do
    if run rt start "$(cname "osd.$id")"; then started=1; break; fi
    sleep 2
  done
  ((started)) || die "osd.$id did not start again after reclaiming it." "start it: $0 start osd.$id; see $LOG"
  ((rc == 0 || rc == 11)) || die "osd.$id: $(tail -n 1 <<<"$out")" "it was not changed and runs again; see $LOG"
  after=$(alloc_bytes "$dir/block")
  echo "osd.$id $before $after"
}

reclaim_usage() {
  cat <<EOF
Usage: $0 reclaim [--osd ID[,ID...]] [--quick] [--yes] [--timeout SECONDS]

Give the free space inside image-file OSDs back to the filesystem. An OSD
file only grows: deleting objects frees space inside it, not on the disk.

Each OSD stops for a moment (one at a time, once Ceph says it may): its
unused areas become holes in the file, Ceph checks it, and it starts again.
With one copy of the data (pool_size = 1, the dev default), its data is
unavailable meanwhile. OSDs on real disks are left alone.

  --osd IDS     only these OSDs (default: every image-file OSD)
  --quick       check metadata only, not every byte (much faster on large OSDs)
  --yes         do not ask first
  --timeout S   how long to wait for each OSD and for PGs (default 600)

Deleted S3 objects are freed by RGW's garbage collection, after about two
hours; reclaim runs it first, so their space comes back too.
EOF
}

cmd_reclaim() {
  local yes=0 t=600 mode=deep want=''
  while (($# > 0)); do
    case $1 in
      --osd) (($# > 1)) || usage_err "--osd needs OSD ids."; want=$2; shift ;;
      --osd=*) want=${1#*=} ;;
      --quick) mode=quick ;;
      -y|--yes) yes=1 ;;
      --timeout) (($# > 1)) && is_num "$2" || usage_err "--timeout needs a number of seconds."; t=$2; shift ;;
      --timeout=*) t=${1#*=}; is_num "$t" || usage_err "--timeout needs a number of seconds." ;;
      -h|--help) reclaim_usage; return ;;
      *) usage_err "Unknown option: $1" "see: $0 reclaim --help" ;;
    esac
    shift
  done
  [[ -z $want || $want =~ ^[0-9]+(,[0-9]+)*$ ]] || usage_err "--osd takes OSD ids, like 0 or 0,3."
  now_us; local t0=$NOW_US
  if ((MULTI)); then
    multi_setup
    use_cluster_hosts
  else
    FSID=$(state_get fsid)
    IMAGE=$(state_get image)
    volumes
  fi
  require_cluster
  [[ -n $(state_get fsid) ]] || usage_err "The cluster was never created." "$0 up"
  upgrade_pending_check
  ((MULTI)) && push_nodes

  # Image-file OSDs, with where they are and what they take on disk.
  local line hi name bytes kind list=() hosts=() sizes=() skipped=0
  local -A on_disk=()
  while read -r line; do
    [[ -n $line ]] || continue
    hi=${line%% *} name=${line#* }
    if [[ -n $want ]] && ! [[ ,$want, == *",${name#osd.},"* ]]; then continue; fi
    list+=("$name"); hosts+=("$hi")
  done < <(u_list osd)
  if ((MULTI)); then
    local i
    for i in "${!HOST_NAMES[@]}"; do
      ((HN_OSD[${HOST_NAMES[$i]}] > 0)) || continue
      while read -r name bytes kind; do [[ $kind == file ]] && on_disk[$name]=$bytes; done < <(node_run "$i" reclaim-sizes </dev/null)
    done
  else
    while read -r name bytes kind; do [[ $kind == file ]] && on_disk[$name]=$bytes; done < <(reclaim_sizes)
  fi
  local n
  for n in "${!list[@]}"; do
    if [[ -z ${on_disk[${list[$n]}]:-} ]]; then unset 'list[n]' 'hosts[n]'; skipped=$((skipped + 1)); fi
  done
  list=("${list[@]}") hosts=("${hosts[@]}")
  if [[ -n $want ]]; then
    local w
    for w in ${want//,/ }; do
      printf '%s\n' "${list[@]}" | grep -qx "osd.$w" || usage_err "osd.$w is not an image-file OSD of this cluster."
    done
  fi
  ((${#list[@]})) || { info "No OSD is stored in a file: nothing to reclaim."; return 0; }

  local n_rgw
  if ((MULTI)); then n_rgw=$TOT_RGW; else n_rgw=$(our_containers rgw | count_lines); fi
  STEPS=$((3 + ${#list[@]}))
  ((n_rgw > 0)) && STEPS=$((STEPS + 1))
  printf '%sReclaiming OSD space%s\n' "$C_BLD" "$C_RST"

  step "Checking"
  u_ceph -s >/dev/null 2>&1 || { end_step_fail; DIE_CODE=$EX_DOWN die "The cluster does not answer." "start it with $0 up"; }
  if ! pgs_clean; then
    local end=$((SECONDS + 120))
    until pgs_clean; do
      ((SECONDS < end)) || { end_step_fail; die "Not every PG is active+clean: $(pg_states)." "wait for recovery first ('$0 status'); reclaim stops every OSD in turn"; }
      sleep 3
    done
  fi
  step_ok "every PG active+clean"
  if ((n_rgw > 0)); then
    step "Emptying RGW garbage"
    # Deleted objects' data, otherwise freed in about two hours.
    if u_rgwadmin gc process --include-all >>"$LOG" 2>&1; then step_ok "done"
    else step_ok "skipped (see $LOG)"; fi
  fi
  # Ceph's counts lag a few seconds behind the garbage collection.
  ((n_rgw > 0)) && sleep 5
  # Ceph's own count of what each OSD holds, for the estimate.
  local -A used=()
  while read -r name bytes; do used[$name]=$bytes; done < <(u_ceph osd df -f json 2>/dev/null |
    sed 's/},{/}\n{/g' | sed -n 's/.*"id":\([0-9]*\),.*"kb_used":\([0-9]*\),.*/osd.\1 \2/p' | awk '{print $1, $2 * 1024}')
  local est=0 total=0
  for name in "${list[@]}"; do
    total=$((total + on_disk[$name]))
    if [[ -n ${used[$name]:-} ]] && ((on_disk[$name] > used[$name])); then est=$((est + on_disk[$name] - used[$name])); fi
  done

  step "Estimating"
  step_ok "${#list[@]} OSD files, $(human_bytes "$total") on disk, about $(human_bytes "$est") to free$( ((skipped)) && echo "; $skipped on disks left alone")"

  if ((!yes)) && [[ $FORCE != 1 ]]; then
    [[ -t 0 ]] || usage_err "reclaim needs confirmation, but there is no terminal to ask on." "$0 reclaim --yes"
    echo
    echo "This stops ${#list[@]} OSD(s) one at a time, punches holes in their unused space and"
    echo "checks them ($( [[ $mode == deep ]] && echo "reading every byte" || echo "metadata only")) before they start again."
    read -r -p "Type 'yes' to continue: " a
    [[ $a == yes ]] || { info "Cancelled."; return 1; }
  fi

  u_ceph osd set noout >/dev/null 2>&1 || true
  # Any way out (a timeout, Ctrl-C) unsets noout again, unless an OSD was
  # left stopped on purpose (reclaim_fail). Chained to multi_setup's trap.
  RECLAIM_NOOUT=1 RECLAIM_STOP=0 RECLAIM_CUR=''
  local prev=''
  eval "set -- $(trap -p EXIT)"
  (($# >= 3)) && prev=$3
  # shellcheck disable=SC2064 # $prev now, the flag at exit
  trap "reclaim_noout_off; $prev" EXIT
  trap reclaim_interrupt INT TERM
  local k res before after freed=0 done_n=0 rc pid out=$DATA_DIR/.reclaim.out
  for k in "${!list[@]}"; do
    name=${list[$k]} hi=${hosts[$k]}
    step "$name"
    ok_to_stop "${name#osd.}"
    # The OSD stops, is punched, checked and started in the background:
    # a background job ignores Ctrl-C, so it always ends (reclaim_interrupt).
    RECLAIM_CUR=$name
    if ((MULTI)); then
      node_run "$hi" reclaim "${name#osd.}" "$mode" </dev/null >"$out" &
    else
      (reclaim_osd "${name#osd.}" "$mode") </dev/null >"$out" &
    fi
    pid=$!
    while :; do
      rc=0; wait "$pid" || rc=$?
      if kill -0 "$pid" 2>/dev/null; then continue; fi  # a signal ended the wait, not the job
      if ((rc > 128)); then rc=0; wait "$pid" || rc=$?; fi  # the job ended during the trap
      break
    done
    res=$(<"$out"); rm -f "$out"
    RECLAIM_CUR=''
    ((rc == 0)) || { end_step_fail; reclaim_fail "$hi" "$name"; }
    read -r _ before after <<<"$(tail -n 1 <<<"$res")"
    wait_until "$t" "$name to come back" u_ready "$hi" "$name"
    wait_until "$t" "every PG to be active again" pgs_active
    freed=$((freed + before - after)) done_n=$((done_n + 1))
    step_ok "$(human_bytes "$before") → $(human_bytes "$after")"
    if ((RECLAIM_STOP)); then break; fi
  done
  reclaim_noout_off
  if ((RECLAIM_STOP)); then
    echo
    warn "Stopped after $done_n of ${#list[@]} OSD(s); freed $(human_bytes "$freed") on disk." \
      "Run '$0 reclaim' again for the rest."
    exit 130
  fi

  step "Finishing"
  local h
  if ((MULTI)); then h=$(mon_run wait health 0 120 2>>"$LOG" </dev/null | tail -n 1); else wait_healthy 120 || true; h=$(current_health); fi
  step_ok "${h:-unknown}"
  echo
  printf '%s✔ Freed %s on disk in %s%s\n' "$C_GRN$C_BLD" "$(human_bytes "$freed")" "$(since "$t0")" "$C_RST"
  [[ $h == HEALTH_OK* ]] || u_ceph health detail 2>/dev/null | head -n 10 | sed 's/^/  /' || true
}

u_rgwadmin() { if ((MULTI)); then mon_run rgwadmin "$@" </dev/null; else rgwadmin_cmd "$@" </dev/null; fi; }

RECLAIM_NOOUT=0
reclaim_noout_off() {
  ((RECLAIM_NOOUT)) || return 0
  RECLAIM_NOOUT=0
  u_ceph osd unset noout >/dev/null 2>&1 || true
}

# Ctrl-C (or TERM). Between OSDs: leave now (noout is unset on the way
# out). While an OSD is stopped: finish it first, it must be checked and
# running again; a second Ctrl-C leaves at once, with noout still set,
# while that OSD finishes on its own.
reclaim_interrupt() {
  [[ -n $RECLAIM_CUR ]] || exit 130
  if ((RECLAIM_STOP)); then
    RECLAIM_NOOUT=0
    IN_STEP=0
    printf '\n%s⚠ Left while %s is being reclaimed: it carries on, and starts again on its own once it is checked.%s\n' \
      "$C_YLW" "$RECLAIM_CUR" "$C_RST" >&2
    printf "  noout stays set: once '%s status' shows %s up, run '%s ceph osd unset noout'.\n" "$0" "$RECLAIM_CUR" "$0" >&2
    log "reclaim: left during $RECLAIM_CUR; noout stays set"
    exit 130
  fi
  RECLAIM_STOP=1
  printf '\n%s\n' "Stopping after $RECLAIM_CUR: it is checked and started again first (Ctrl-C again to leave now)." >&2
  printf '[%d/%d] %-34s' "$STEP" "$STEPS" "$RECLAIM_CUR "
  log "reclaim: interrupted during $RECLAIM_CUR; stopping after it"
}

# After a failed OSD: noout stays set only if the OSD stays stopped.
reclaim_fail() { # <host index or -> <name>
  u_ready "$1" "$2" && die "Reclaiming $2 failed; it runs again." "see $LOG"
  RECLAIM_NOOUT=0
  die "Reclaiming $2 failed; it is stopped, and noout stays set." "see $LOG and '$0 logs $2'"
}
