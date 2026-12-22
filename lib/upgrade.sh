# SPDX-License-Identifier: Apache-2.0
# localceph.sh: upgrade: a rolling upgrade to a newer Ceph release.
# Sourced by localceph.sh, not run on its own.

# -------------------------------------------------------------- upgrade ---
#
#   ./localceph.sh upgrade [--to RELEASE | --image IMAGE] [--yes] [--timeout S]
#
# Ceph's order for clusters it does not manage itself (the release notes'
# "upgrading non-cephadm clusters"): set noout; restart the monitors one at
# a time; then the managers; then the OSDs, one host at a time (one OSD at
# a time on one host), each once Ceph says it is ok to stop and with every
# PG active again before the next; then the RGWs one at a time; finally
# require-osd-release and unset noout. Restarting means: stop the
# container, remove it, and create it again on the new image (the daemon's
# data stays on the host). Interrupted, upgrade runs again and continues:
# daemons already on the new image are left alone.

# image_version <image>: "<version> <release name>", e.g. "21.2.0 umbrella".
image_version() {
  rt run --rm --entrypoint ceph "$1" --version 2>>"$LOG" </dev/null | awk '{print $3, $5}'
}

# container_image <name>: the image a daemon's container was made from.
container_image() { rt inspect -f '{{.Config.Image}}' "$(cname "$1")" 2>/dev/null || true; }

# start_osd_id <id>: start (or create the container of) an existing OSD.
start_osd_id() {
  local id=$1 od=$DATA_DIR/osd/ceph-$1 idx cpus=()
  mapfile -t cpus < <(split_list "$C_osd_cpus")
  idx=$(cat "$od/localceph-index" 2>/dev/null || echo "$id")
  EXTRA_RUN=()
  if [[ -n ${cpus[$idx]:-} && ${cpus[$idx]} != - ]]; then EXTRA_RUN=(--cpuset-cpus "${cpus[$idx]}"); fi
  start_daemon "osd.$id" osd ceph-osd -i "$id" </dev/null
  EXTRA_RUN=()
}

# recreate_daemon <name>: on this host, put the daemon on $IMAGE. Prints
# "<name> upgraded" or "<name> current".
recreate_daemon() {
  local name=$1 c id
  c=$(cname "$name")
  [[ $(container_state "$name") != absent ]] || die "$name has no container on this host."
  if [[ $(container_image "$name") == "$IMAGE" ]]; then
    [[ $(container_state "$name") == running ]] || run rt start "$c" >/dev/null
    echo "$name current"
    return
  fi
  run rt stop -t 60 "$c" >/dev/null || true
  run rt rm -f "$c" >/dev/null
  id=${name#*.}
  case ${name%%.*} in
    mon)
      if [[ -n $NODE ]]; then
        start_daemon "$name" mon ceph-mon -i "$id" --public-addrv "[v2:$C_host_ip:$C_mon_port,v1:$C_host_ip:$C_mon_v1_port]"
      else
        local i
        for ((i = 0; i < 26; i++)); do [[ $(mon_name "$i") == "$id" ]] && break; done
        start_daemon "$name" mon ceph-mon -i "$id" --public-addrv "$(mon_addrv "$i")"
      fi ;;
    mgr) start_daemon "$name" mgr ceph-mgr -i "$id" ;;
    osd) start_osd_id "$id" ;;
    rgw) RGW_CERT_CHANGED=0; create_rgw "${name##*.}" ;;
    *) die "Cannot upgrade $name." ;;
  esac
  echo "$name upgraded"
}

# Every PG active (I/O possible); every PG active+clean.
pg_states() { u_ceph pg stat 2>/dev/null | sed -n 's/^[0-9]* pgs: \([^;]*\);.*/\1/p'; }
pgs_active() {
  local s
  s=$(pg_states)
  [[ -n $s ]] || return 1
  ! tr ',' '\n' <<<"$s" | grep -v active | grep -q .
}
pgs_clean() {
  local s
  s=$(u_ceph pg stat 2>/dev/null)
  # No pools yet: "0 pgs: ; ..." or no PG line at all.
  [[ $s =~ ^0\ pgs || -z $(pg_states) ]] && return 0
  ! tr ',' '\n' <<<"$(pg_states)" | sed 's/^ *[0-9]* //' | grep -vx 'active+clean' | grep -q .
}

# ---- one host or several: the same steps through these ----

u_ceph() { if ((MULTI)); then mon_run ceph "$@" </dev/null; else ceph_cmd "$@" </dev/null; fi; }

# u_list: "<host index> <daemon>" in upgrade order within each type.
u_list() { # <type>
  local i n j id
  if ((!MULTI)); then
    our_containers "$1" | sed "s/^$PREFIX-//" | sort -t. -k2 -V | sed 's/^/- /'
    return
  fi
  for i in "${!HOST_NAMES[@]}"; do
    n=${HOST_NAMES[$i]}
    case $1 in
      mon) ((HN_MON[$n] > 0)) && echo "$i mon.$n" ;;
      mgr) ((HN_MGR[$n] > 0)) && echo "$i mgr.$n" ;;
      osd)
        ((HN_OSD[$n] > 0)) || continue
        for id in $(mon_run ceph osd ls-tree "$n" 2>/dev/null </dev/null | grep -E '^[0-9]+$'); do echo "$i osd.$id"; done ;;
      rgw) for ((j = 0; j < HN_RGW[$n]; j++)); do echo "$i rgw.$n.$j"; done ;;
    esac
  done
  return 0
}

# u_recreate <host index or -> <daemon>...: prints "<name> upgraded|current".
u_recreate() {
  local i=$1; shift
  if ((MULTI)); then node_run "$i" upgrade "$UP_IMAGE" "$@" </dev/null
  else local n IMAGE=$UP_IMAGE; for n in "$@"; do recreate_daemon "$n"; done; fi
}

u_ready() { # <host index or -> <daemon>
  if ((MULTI)); then multi_ready "$1" "$2"; else daemon_ready "$2"; fi
}

u_image() { # <host index or -> <daemon>
  if ((MULTI)); then node_run "$1" images </dev/null 2>/dev/null | awk -v n="$2" '$1 == n {print $2}'
  else container_image "$2"; fi
}

# ok_to_stop <osd ids...>: wait until Ceph says the OSDs can stop without
# making data unavailable. dev: go ahead after a while with a warning
# (a 1-copy pool cannot be kept available); else stop, unless FORCE=1.
ok_to_stop() {
  local end=$((SECONDS + 120))
  until u_ceph osd ok-to-stop "$@" >/dev/null 2>&1; do
    # Recovering: wait. Every PG clean and still not ok (1-copy pools):
    # waiting changes nothing.
    if ((SECONDS >= end)) || pgs_clean; then
      if [[ $PROFILE == dev || $FORCE == 1 ]]; then
        warn "Ceph says stopping $(printf 'osd.%s ' "$@")makes some data unavailable for a moment (pools with too few copies): going ahead."
        return 0
      fi
      end_step_fail
      die "Ceph says stopping $(printf 'osd.%s ' "$@")now would make data unavailable." \
        "wait for recovery ('$0 status'), add copies, or FORCE=1 to go ahead with a short outage"
    fi
    sleep 3
  done
}

upgrade_usage() {
  cat <<EOF
Usage: $0 upgrade [--to RELEASE | --image IMAGE] [--yes] [--timeout SECONDS]

Upgrade the running cluster to a newer Ceph, one daemon at a time, while it
keeps serving: monitors, managers, OSDs (one host at a time), then RGWs.

  --to RELEASE    ${!RELEASE_TAGS[*]} (default: the config's version or image)
  --image IMAGE   a specific image, e.g. quay.io/ceph/ceph:v21.2.0
  --yes           do not ask first
  --timeout S     how long to wait for each daemon and for PGs (default 600)

Ceph supports upgrades of up to two releases at a time, never downgrades.
Interrupted, run upgrade again: it continues where it stopped.
EOF
}

cmd_upgrade() {
  local to='' img='' yes=0 t=600
  while (($# > 0)); do
    case $1 in
      --to) (($# > 1)) || usage_err "--to needs a release."; to=$2; shift ;;
      --to=*) to=${1#*=} ;;
      --image) (($# > 1)) || usage_err "--image needs an image."; img=$2; shift ;;
      --image=*) img=${1#*=} ;;
      -y|--yes) yes=1 ;;
      --timeout) (($# > 1)) && is_num "$2" || usage_err "--timeout needs a number of seconds."; t=$2; shift ;;
      --timeout=*) t=${1#*=}; is_num "$t" || usage_err "--timeout needs a number of seconds." ;;
      -h|--help) upgrade_usage; return ;;
      *) usage_err "Unknown option: $1" "see: $0 upgrade --help" ;;
    esac
    shift
  done
  [[ -z $to || -z $img ]] || usage_err "Use --to or --image, not both."
  now_us; UP_T0=$NOW_US
  if ((MULTI)); then
    multi_setup
    use_cluster_hosts
  else
    FSID=$(state_get fsid)
    IMAGE=$(state_get image)
  fi
  require_cluster
  [[ -n $(state_get fsid) ]] || usage_err "The cluster was never created." "$0 up"
  local from_img
  from_img=$(state_get image)

  # The target image.
  if [[ -n $img ]]; then
    UP_IMAGE=$img
  elif [[ -n $to ]]; then
    [[ -n ${RELEASE_TAGS[${to,,}]:-} ]] || usage_err "Unknown release '$to'." "use one of: ${!RELEASE_TAGS[*]}, or --image"
    UP_IMAGE=$CEPH_REPO:${RELEASE_TAGS[${to,,}]}
  elif [[ -n $(state_get upgrade_target) ]]; then
    UP_IMAGE=$(state_get upgrade_target)
  elif [[ -n $C_image ]]; then
    UP_IMAGE=$C_image
  else
    UP_IMAGE=$CEPH_REPO:${RELEASE_TAGS[${C_version,,}]:-}
  fi
  local pending
  pending=$(state_get upgrade_target)
  if [[ -n $pending && $pending != "$UP_IMAGE" ]]; then
    usage_err "An upgrade to $pending is not finished." "finish it first: $0 upgrade"
  fi

  if ((!MULTI)); then volumes; fi
  # Every host gets this localceph (with the upgrade action) first.
  ((MULTI)) && push_nodes

  local types=(mon mgr osd) n_rgw
  if ((MULTI)); then n_rgw=$TOT_RGW; else n_rgw=$(our_containers rgw | count_lines); fi
  ((n_rgw > 0)) && types+=(rgw)
  STEPS=$((4 + ${#types[@]}))
  printf '%sUpgrading Ceph%s\n' "$C_BLD" "$C_RST"

  step "Checking"
  u_ceph -s >/dev/null 2>&1 || { end_step_fail; DIE_CODE=$EX_DOWN die "The cluster does not answer." "start it with $0 up"; }
  local cur_versions from_v from_major to_v to_rel to_major
  cur_versions=$(u_ceph versions 2>/dev/null | grep -o 'ceph version [0-9][0-9.]*' | awk '{print $3}' | sort -uV)
  from_v=$(sed -n 1p <<<"$cur_versions")
  [[ -n $from_v ]] || { end_step_fail; die "Could not read the cluster's Ceph versions." "see $LOG"; }
  from_major=${from_v%%.*}
  step_ok "running $(paste -sd' ' - <<<"$cur_versions") ($from_img)"

  step "Downloading $UP_IMAGE"
  if ((MULTI)); then
    par_nodes pull "$UP_IMAGE"
  else
    IMAGE=$UP_IMAGE ensure_image
  fi
  read -r to_v to_rel <<<"$(image_version "$UP_IMAGE")"
  [[ $to_v =~ ^[0-9]+\. ]] || { end_step_fail; die "$UP_IMAGE does not look like a Ceph image (ceph --version failed)." "see $LOG"; }
  to_major=${to_v%%.*}
  step_ok "Ceph $to_v ($to_rel)"

  # Which way, and how far.
  if [[ $(printf '%s\n%s\n' "$from_v" "$to_v" | sort -V | sed -n 1p) == "$to_v" && $from_v != "$to_v" ]] && [[ -z $pending ]]; then
    usage_err "$UP_IMAGE is Ceph $to_v, older than the cluster's $from_v: Ceph cannot be downgraded." "purge and up to start over on an older release"
  fi
  ((to_major - from_major <= 2)) || usage_err "Ceph upgrades at most two releases at a time ($from_v to $to_v is $((to_major - from_major)))." \
    "upgrade to a release in between first (--to)"
  local tp ty all=()
  for ty in "${types[@]}"; do
    while read -r tp; do [[ -n $tp ]] && all+=("$tp"); done < <(u_list "$ty")
  done
  local todo=0 d
  for d in "${all[@]}"; do
    [[ $(u_image ${d% *} "${d#* }") == "$UP_IMAGE" ]] || todo=$((todo + 1))
  done
  if ((todo == 0)) && [[ $from_img == "$UP_IMAGE" ]]; then
    info "Every daemon already runs $UP_IMAGE (Ceph $to_v): nothing to do."
    upgrade_config
    return 0
  fi
  if [[ -z $pending ]] && ! pgs_clean; then
    # Often just settling (a new pool, the autoscaler): give it a moment.
    info "Waiting up to 120s for every PG to be active+clean ($(pg_states))..."
    local end=$((SECONDS + 120))
    until pgs_clean; do
      ((SECONDS < end)) || die "Not every PG is active+clean: $(pg_states)." "wait for recovery first ('$0 status'); an upgrade restarts every OSD"
      sleep 3
    done
  fi
  if ((!yes)) && [[ $FORCE != 1 ]]; then
    [[ -t 0 ]] || usage_err "upgrade needs confirmation, but there is no terminal to ask on." "$0 upgrade --yes"
    echo
    echo "This upgrades the cluster from Ceph $from_v to $to_v ($to_rel), restarting $todo daemons"
    echo "one at a time (OSDs one host at a time). It keeps serving; data stays on the hosts."
    read -r -p "Type 'yes' to continue: " a
    [[ $a == yes ]] || { info "Cancelled."; return 1; }
  fi
  state_set upgrade_target "$UP_IMAGE"
  u_ceph osd set noout >/dev/null 2>&1 || true

  # ---- the daemons, in Ceph's order ----
  local line i name res done_n
  for ty in "${types[@]}"; do
    local list=()
    mapfile -t list < <(u_list "$ty")
    case $ty in
      mon) step "Monitors (${#list[@]})" ;;
      mgr) step "Managers (${#list[@]})" ;;
      osd) step "OSDs (${#list[@]})" ;;
      rgw) step "RGWs (${#list[@]})" ;;
    esac
    done_n=0
    if [[ $ty == mgr ]]; then
      # Standbys first, the active one last: one failover.
      local active
      active=$(u_ceph mgr stat -f json 2>/dev/null | sed -n 's/.*"active_name": *"\([^"]*\)".*/\1/p')
      mapfile -t list < <(printf '%s\n' "${list[@]}" | awk -v a="mgr.$active" '$2 != a' ; printf '%s\n' "${list[@]}" | awk -v a="mgr.$active" '$2 == a')
    fi
    if [[ $ty == osd ]]; then
      # One host at a time (one OSD at a time on one host).
      local groups=() g ids hi
      if ((MULTI)); then
        mapfile -t groups < <(printf '%s\n' "${list[@]}" | awk '{a[$1] = a[$1] " " $2} END {for (h in a) print h a[h]}' | sort -n)
      else
        groups=("${list[@]}")
      fi
      for g in "${groups[@]}"; do
        [[ -n $g ]] || continue
        hi=${g%% *}
        local names=() need=()
        read -r -a names <<<"${g#* }"
        for name in "${names[@]}"; do
          [[ $(u_image "$hi" "$name") == "$UP_IMAGE" ]] || need+=("$name")
        done
        ((${#need[@]})) || continue
        ids=$(printf '%s\n' "${need[@]}" | sed 's/^osd\.//' | paste -sd' ' -)
        # shellcheck disable=SC2086 # ids are numbers
        ok_to_stop $ids
        res=$(u_recreate "$hi" "${need[@]}") || { end_step_fail; die "Could not upgrade ${need[*]}." "see $LOG; run '$0 upgrade' again to continue"; }
        log "upgrade: $res"
        for name in "${need[@]}"; do
          wait_until "$t" "$name to come back" u_ready "$hi" "$name"
        done
        wait_until "$t" "every PG to be active again" pgs_active
        done_n=$((done_n + ${#need[@]}))
      done
    else
      for line in "${list[@]}"; do
        [[ -n $line ]] || continue
        i=${line%% *} name=${line#* }
        [[ $(u_image "$i" "$name") == "$UP_IMAGE" ]] && continue
        res=$(u_recreate "$i" "$name") || { end_step_fail; die "Could not upgrade $name." "see $LOG; run '$0 upgrade' again to continue"; }
        log "upgrade: $res"
        wait_until "$t" "$name to come back" u_ready "$i" "$name"
        if [[ $ty == mon ]]; then
          wait_until "$t" "every monitor in quorum" u_quorum_full "${#list[@]}"
        fi
        [[ $ty == mgr ]] && wait_until "$t" "a manager to become active" u_mgr_available
        done_n=$((done_n + 1))
      done
    fi
    step_ok "$done_n upgraded, $((${#list[@]} - done_n)) already on $to_v"
  done

  step "Finishing"
  # A restarted RGW's old instance stays in the service map for about a
  # minute (mgr_service_beacon_grace): give the versions time to agree.
  local others end=$((SECONDS + 150))
  while :; do
    others=$(u_ceph versions 2>/dev/null | grep -o 'ceph version [0-9][0-9.]*' | awk '{print $3}' | sort -u | grep -vx "$to_v" || true)
    [[ -z $others ]] && break
    ((SECONDS < end)) || break
    sleep 5
  done
  if [[ -n $others ]]; then
    end_step_fail
    die "Some daemons still report Ceph $(paste -sd' ' - <<<"$others") ('$0 ceph versions')." "run '$0 upgrade' again to continue"
  fi
  if ((to_major > from_major)) && [[ -n $to_rel ]]; then
    u_ceph osd require-osd-release "$to_rel" --yes-i-really-mean-it >>"$LOG" 2>&1 ||
      warn "Could not set require-osd-release $to_rel (see $LOG)."
  fi
  u_ceph osd unset noout >/dev/null 2>&1 || true
  state_set image "$UP_IMAGE"
  state_set upgrade_target ''
  IMAGE=$UP_IMAGE
  # Hosts' configs now name the new image (for daemons added later).
  ((MULTI)) && push_nodes
  local h
  if ((MULTI)); then h=$(mon_run wait health 0 120 2>>"$LOG" </dev/null | tail -n 1); else wait_healthy 120 || true; h=$(current_health); fi
  step_ok "$to_rel; ${h:-unknown}"
  upgrade_config
  echo
  printf '%s✔ Upgraded to Ceph %s (%s) in %s%s\n' "$C_GRN$C_BLD" "$to_v" "$to_rel" "$(since "$UP_T0")" "$C_RST"
  [[ $h == HEALTH_OK* ]] || u_ceph health detail 2>/dev/null | head -n 10 | sed 's/^/  /' || true
}

# up while an upgrade is half done would start daemons on two releases.
upgrade_pending_check() {
  local p
  p=$(state_get upgrade_target)
  [[ -z $p ]] || usage_err "An upgrade to $p is not finished." "finish it with: $0 upgrade"
}

u_quorum_full() { # <monitors>
  if ((MULTI)); then
    [[ $(mon_run ceph quorum_status -f json 2>/dev/null </dev/null | grep -o '"quorum_names":\[[^]]*\]' | tr ',' '\n' | grep -c '"') -ge $1 ]]
  else
    quorum_is "$1"
  fi
}
u_mgr_available() { u_ceph mgr stat -f json 2>/dev/null | grep -q '"available": *true'; }

# Make the config name the release the cluster now runs (also after a
# resumed upgrade), so a later purge and up start on it too.
upgrade_config() {
  local rel='' r want
  for r in "${!RELEASE_TAGS[@]}"; do [[ $UP_IMAGE == "$CEPH_REPO:${RELEASE_TAGS[$r]}" ]] && rel=$r; done
  # What the config would start a new cluster on now.
  if [[ -n $C_image ]]; then want=$C_image; else want=$CEPH_REPO:${RELEASE_TAGS[${C_version,,}]:-}; fi
  [[ $want == "$UP_IMAGE" ]] && return 0
  local what
  if [[ -n $rel ]]; then what="version = $rel"; else what="image = $UP_IMAGE"; fi
  if [[ -z ${CONFIG_FILE:-} || ! -w ${CONFIG_FILE:-/} ]]; then
    info "Set $what in your config, so a new cluster starts on it too."
    return 0
  fi
  if [[ -n $rel ]]; then
    config_edit "$CONFIG_FILE" version "$rel"
    grep -qiE '^[[:space:]]*image[[:space:]]*=' "$CONFIG_FILE" && config_edit "$CONFIG_FILE" image
  else
    config_edit "$CONFIG_FILE" image "$UP_IMAGE"
  fi
  info "Updated $CONFIG_FILE: $what."
}
