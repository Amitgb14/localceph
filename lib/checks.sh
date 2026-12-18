# SPDX-License-Identifier: Apache-2.0
# localceph.sh: Input checks and the pre-flight check (check, and up's first step).
# Sourced by localceph.sh, not run on its own.

# --------------------------------------------------------------- checks ---

check_inputs() {
  local v
  for v in mon mgr osd rgw; do
    local val=C_$v
    is_num "${!val}" || die "${v^^} must be a number (got '${!val}')."
  done
  # Whole-cluster counts; in multi-host mode these are checked across hosts.
  if [[ -z $NODE ]] && ((!MULTI)); then
    ((C_mon >= 1 && C_mon <= 9)) || die "MON must be between 1 and 9 (got $C_mon)."
    ((C_mon % 2 == 1)) || warn "MON=$C_mon is even. An odd number (1, 3, 5) tolerates the same failures with fewer monitors."
    ((C_rgw == 0 || C_osd >= 1)) || die "RGW needs at least one OSD." "set OSD=1 or more"
    ((C_mgr >= 1)) || warn "MGR=0: the cluster will report HEALTH_WARN (no active mgr) and most status output is missing."
  fi
  if [[ $C_pool_size != auto ]]; then
    is_num "$C_pool_size" && ((C_pool_size >= 1)) || die "pool_size must be 'auto' or a number >= 1."
  fi
  OSD_SIZE_BYTES=$(numfmt --from=iec "${C_osd_size^^}" 2>/dev/null) || die "osd_size '$C_osd_size' is not a size." "use e.g. 10G or 512M"
  local kv
  while read -r kv; do
    [[ $kv == *=* && ${kv%%=*} =~ ^[a-z0-9_]+$ ]] || usage_err "ceph_options: '$kv' is not key=value." "e.g. ceph_options = osd_op_num_shards=8, bluestore_cache_autotune=false"
  done < <(split_list "$C_ceph_options" | grep -vx -- - || true)
  if [[ -n $C_osd_cpus ]]; then
    local c
    while read -r c; do
      [[ $c == - || $c =~ ^[0-9]+([,-][0-9]+)*$ ]] || usage_err "osd_cpus: '$c' is not a CPU list." "e.g. osd_cpus = 0-3, 4-7, 8-11"
    done < <(split_list "$C_osd_cpus")
    if ((ROOTLESS)) && ! grep -qw cpuset "/sys/fs/cgroup/user.slice/user-$EUID.slice/user@$EUID.service/cgroup.controllers" 2>/dev/null; then
      usage_err "osd_cpus needs CPU pinning, which rootless podman cannot do here (cgroup 'cpuset' is not delegated)." \
        "run with sudo, or delegate cpuset: https://github.com/containers/podman/blob/main/troubleshooting.md (search 'cpuset')"
    fi
  fi
  ((OSD_SIZE_BYTES >= 1073741824)) || die "osd_size must be at least 1G (got $C_osd_size)."
  if [[ -n $C_rgw_bind ]]; then
    [[ $C_rgw_bind =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] ||
      usage_err "rgw_bind must be an IPv4 address, or 0.0.0.0 for every address (got '$C_rgw_bind')."
    if ((MULTI)) || [[ -n $NODE ]]; then
      [[ $C_rgw_bind == 0.0.0.0 ]] || usage_err "With several hosts, rgw_bind can only be 0.0.0.0 (each RGW listens on its own host's address otherwise)."
    fi
  fi
  if [[ -n $C_rgw_dns_name ]]; then
    [[ $C_rgw_dns_name =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] ||
      usage_err "rgw_dns_name must be a host name such as localhost or s3.example.com (got '$C_rgw_dns_name')."
  fi
  check_rgw_tls_inputs
  check_ec_inputs
  check_bucket_inputs
  check_rack_inputs
}

# check_file_space <new image files>: image files are sparse, so a cluster
# starts small and fills the host disk as data is written. Count what the
# existing files can still grow by plus the new ones, and compare with the
# free space and with the monitor's low-space warning (mon_data_avail_warn:
# the monitor shares this disk, and warns MON_DISK_LOW below that %).
check_file_space() {
  local newfiles=$1 f grow=0 size used total avail need left pct warn_pct=30
  [[ $PROFILE == dev ]] && warn_pct=10
  mkdir -p "$DATA_DIR" 2>/dev/null || true
  read -r total avail < <(df -B1 --output=size,avail "$DATA_DIR" 2>/dev/null | tail -n 1) || return 0
  [[ -n ${avail:-} ]] || return 0
  while IFS= read -r f; do
    read -r size used < <(stat -c '%s %b %B' "$f" 2>/dev/null | awk '{print $1, $2 * $3}') || continue
    if ((size > used)); then grow=$((grow + size - used)); fi
  done < <(find "$DATA_DIR/osd" -maxdepth 2 -name block -type f 2>/dev/null)
  need=$((grow + (newfiles > 0 ? newfiles : 0) * OSD_SIZE_BYTES))
  left=$((avail - need))
  pct=$((total > 0 ? left * 100 / total : 100))
  local h_need h_avail
  h_need=$(numfmt --to=iec "$need"); h_avail=$(numfmt --to=iec "$avail")
  if ((left < 0)); then
    chk WARN "disk space" "image files may grow by $h_need more, only $h_avail free: OSDs would stop when the disk fills" \
      "free space, or lower osd_size (new OSDs) / purge and recreate smaller"
  elif ((pct <= warn_pct)); then
    chk WARN "disk space" "image files may grow by $h_need of $h_avail free, leaving ${pct}%: at ${warn_pct}% or less the monitor reports MON_DISK_LOW" \
      "free space, or lower osd_size"
  else
    chk PASS "disk space" "image files may grow by $h_need, $h_avail free"
  fi
}

check_devices() {
  mapfile -t DEVICES < <(osd_devices)
  mapfile -t DB_DEVICES < <(split_list "$C_osd_db_devices")
  local have
  have=$(existing_osds | count_lines)
  local i dev
  for ((i = have; i < C_osd && i < ${#DEVICES[@]}; i++)); do
    check_disk "${DEVICES[$i]}" "OSD $i" osd_devices
  done
  for ((i = have; i < C_osd && i < ${#DB_DEVICES[@]}; i++)); do
    dev=${DB_DEVICES[$i]}
    [[ $dev == - ]] && continue
    [[ -n ${DEVICES[$i]:-} ]] || usage_err "OSD $i has a DB device ($dev) but no data disk." "DB devices only work with disks in osd_devices"
    check_disk "$dev" "OSD $i DB" osd_db_devices
  done
}

# check_disk <device> <what> <setting>: usable, empty (or FORCE=1 to erase).
check_disk() {
  local dev=$1 what=$2 setting=$3
  {
    ((EUID == 0)) || die "$what uses the disk $dev, which needs root." "run with sudo, or remove $setting"
    [[ -b $dev ]] || die "$dev is not a block device." "check $setting in ${CONFIG_FILE:-the config}"
    if lsblk -nro MOUNTPOINT "$dev" 2>/dev/null | grep -q .; then
      die "$dev (or a partition on it) is mounted. Refusing to use it."
    fi
    local sig
    sig=$(wipefs -n "$dev" 2>/dev/null | awk 'NR>1{print $NF}' | sort -u | paste -sd, -)
    if [[ -n $sig || $(lsblk -nro NAME "$dev" | wc -l) -gt 1 ]]; then
      if [[ $FORCE == 1 ]]; then
        warn "Erasing $dev (FORCE=1). Found: ${sig:-partitions}"
        run wipefs -a "$dev"
        run dd if=/dev/zero of="$dev" bs=1M count=100 oflag=direct
      else
        die "$dev already has data (${sig:-partitions}). Refusing to wipe it." "remove it from $setting, or run with FORCE=1 to erase it"
      fi
    fi
  }
}

check_ports() {
  local i name p
  for ((i = 0; i < C_mon; i++)); do
    name=mon.$(mon_name "$i")
    [[ $(container_state "$name") == running ]] && continue
    for p in $((C_mon_port + i)) $((C_mon_v1_port + i)); do
      port_in_use "$p" && die "Port $p (for $name) is in use by another process." "stop it, or set mon_port / mon_v1_port in the config"
    done
  done
  for ((i = 0; i < C_rgw; i++)); do
    [[ $(container_state "rgw.$i") == running ]] && continue
    p=$((C_rgw_port + i))
    port_in_use "$p" "$(rgw_listen_ip)" && die "Port $p (for rgw.$i) is in use by another process." "stop it, or set rgw_port in the config"
  done
  if rgw_lb_on && ((C_rgw > 0)) && [[ $(container_state "$LB_NAME") != running ]] && port_in_use "$C_rgw_lb_port" "$(rgw_listen_ip)"; then
    die "Port $C_rgw_lb_port (for the S3 balancer) is in use by another process." "stop it, or set rgw_lb_port in the config"
  fi
  true
}

check_space() {
  local have files need avail
  have=$(existing_osds | count_lines)
  files=$((C_osd - have - ${#DEVICES[@]}))
  ((files > 0)) || return 0
  need=$((files * OSD_SIZE_BYTES))
  mkdir -p "$DATA_DIR"
  avail=$(df -B1 --output=avail "$DATA_DIR" | tail -n 1)
  if ((avail < need)); then
    warn "OSD image files may grow to $(numfmt --to=iec "$need") but only $(numfmt --to=iec "$avail") is free in $DATA_DIR."
  fi
}

ensure_image() {
  if ! rt image inspect "$IMAGE" >/dev/null 2>&1; then
    printf '%spulling %s (first time only)...%s ' "$C_DIM" "$IMAGE" "$C_RST"
    run rt pull "$IMAGE" || die "Could not pull $IMAGE." "check your network, or the release/tag name"
  fi
}

# ------------------------------------------------------------ pre-flight ---
#
# Every check adds one line: PASS, WARN or FAIL, a name, details and a fix.
# How strict a check is depends on the profile. 'up' stops on any FAIL
# unless --ignore-checks is given.

CHK_ST=() CHK_NM=() CHK_DT=() CHK_FX=()
chk() { CHK_ST+=("$1"); CHK_NM+=("$2"); CHK_DT+=("${3:-}"); CHK_FX+=("${4:-}"); }
sev() { if strict; then echo FAIL; else echo WARN; fi; }   # FAIL unless profile dev

# disk_state <dev>: ok | missing | notblock | mounted | data:<what is on it>
disk_state() {
  local dev=$1 sig
  if [[ ! -e $dev ]]; then echo missing; return; fi
  if [[ ! -b $dev ]]; then echo notblock; return; fi
  if lsblk -nro MOUNTPOINT "$dev" 2>/dev/null | grep -q .; then echo mounted; return; fi
  sig=$(wipefs -n "$dev" 2>/dev/null | awk 'NR>1{print $NF}' | sort -u | paste -sd, -)
  if [[ -n $sig || $(lsblk -nro NAME "$dev" 2>/dev/null | wc -l) -gt 1 ]]; then echo "data:${sig:-partitions}"; return; fi
  echo ok
}

check_one_disk() { # <dev> <what>
  local dev=$1 what=$2 st
  st=$(disk_state "$dev")
  case $st in
    ok)       chk PASS "$what $dev" "empty" ;;
    missing)  chk FAIL "$what $dev" "does not exist" "check osd_devices / osd_db_devices" ;;
    notblock) chk FAIL "$what $dev" "is not a block device" "check osd_devices / osd_db_devices" ;;
    mounted)  chk FAIL "$what $dev" "is mounted (or a partition on it is)" "unmount it, or use another disk" ;;
    data:*)
      if [[ $FORCE == 1 ]]; then
        chk WARN "$what $dev" "has ${st#data:}: will be ERASED (FORCE=1)"
      else
        chk FAIL "$what $dev" "has ${st#data:}" "remove it from the config, or run with FORCE=1 to erase it"
      fi ;;
  esac
}

# Names of the MONs / RGWs this host should run (single host or one node).
planned_mons() {
  local i
  if [[ -n $NODE ]]; then
    ((C_mon > 0)) && echo "$NODE $C_mon_port $C_mon_v1_port"
  else
    for ((i = 0; i < C_mon; i++)); do echo "$(mon_name "$i") $((C_mon_port + i)) $((C_mon_v1_port + i))"; done
  fi
  true
}
rgw_id() { if [[ -n $NODE ]]; then echo "$NODE.$1"; else echo "$1"; fi; }

# Checks for this machine.
run_host_checks() {
  local t missing=() v
  if [[ -n ${RT:-} ]]; then
    v=$("$RT" --version 2>/dev/null | awk '{print $NF}')
    chk PASS "container runtime" "$RT $v$( ((ROOTLESS)) && echo ' (rootless)')"
  else
    chk FAIL "container runtime" "podman or docker not found" "sudo dnf install podman   (or: sudo apt install podman)"
  fi
  if ((BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 3))); then
    chk PASS "bash" "$BASH_VERSION"
  else
    chk FAIL "bash" "$BASH_VERSION is too old" "bash 4.3 or newer is needed"
  fi
  local tools=(flock lsblk wipefs column numfmt ss curl tar awk sed realpath mktemp)
  # A made S3 certificate needs openssl (on the controller only).
  [[ -z $NODE ]] && rgw_tls_on && [[ -z $C_rgw_tls_cert ]] && tools+=(openssl)
  for t in "${tools[@]}"; do
    command -v "$t" >/dev/null || missing+=("$t")
  done
  if ((${#missing[@]})); then
    chk FAIL "tools" "missing: ${missing[*]}" "install util-linux, coreutils, iproute and curl"
  else
    chk PASS "tools" "all present"
  fi
  # buckets: S3 requests signed by curl (--aws-sigv4, curl 7.75+), on the controller.
  if [[ -z $NODE && -n $C_buckets ]] && command -v curl >/dev/null &&
      ! curl --help all 2>/dev/null | grep -q -- --aws-sigv4; then
    chk FAIL "curl" "$(curl --version | sed -n '1s/^curl \([^ ]*\).*/\1/p') cannot sign S3 requests (buckets need curl 7.75 or newer)" "update curl, or remove buckets from the config"
  fi

  # Ceph image: present, or the registry can be reached.
  if [[ -n ${RT:-} ]] && rt image inspect "$IMAGE" >/dev/null 2>&1; then
    chk PASS "ceph image" "$IMAGE (present)"
  else
    local reg=${IMAGE%%/*} code
    code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 "https://$reg/v2/" 2>/dev/null || true)
    if [[ -n $code && $code != 000 ]]; then
      chk PASS "ceph image" "$IMAGE (will be pulled; $reg reachable)"
    else
      chk FAIL "ceph image" "$IMAGE is not present and $reg cannot be reached" "check network/proxy, or load the image with '$RT load'"
    fi
  fi

  # Address the daemons use.
  if [[ $C_host_ip == 127.* ]]; then
    chk PASS "address" "$C_host_ip (loopback: reachable from this machine only)"
  elif ip -o addr show 2>/dev/null | grep -q " inet $C_host_ip/"; then
    chk PASS "address" "$C_host_ip is on this machine"
  else
    chk FAIL "address" "$C_host_ip is not an address of this machine" "check host_ip / hosts"
  fi
  if ((C_rgw > 0)) && [[ -n $C_rgw_bind && $C_rgw_bind != "$C_host_ip" ]]; then
    if [[ $C_rgw_bind == 0.0.0.0 ]]; then
      chk PASS "S3 address" "every address of this machine (reachable from the network)"
    elif [[ $C_rgw_bind == 127.* ]] || ip -o addr show 2>/dev/null | grep -q " inet $C_rgw_bind/"; then
      chk PASS "S3 address" "$C_rgw_bind"
    else
      chk FAIL "S3 address" "$C_rgw_bind is not an address of this machine" "check rgw_bind (0.0.0.0 means every address)"
    fi
  fi
  # TLS clients do not match a wildcard over one label (*.localhost).
  if ((C_rgw > 0)) && rgw_tls_on && [[ -z $C_rgw_tls_cert && -n $C_rgw_dns_name && $C_rgw_dns_name != *.* ]]; then
    chk WARN "S3 certificate" "*.$C_rgw_dns_name in a certificate is refused by TLS clients: virtual-hosted style over HTTPS fails" \
      "use a name with a dot, e.g. rgw_dns_name = s3.localhost"
  fi
  # Virtual-hosted style needs <bucket>.<rgw_dns_name> to resolve.
  if ((C_rgw > 0)) && [[ -n $C_rgw_dns_name ]]; then
    if getent hosts "localceph-check.$C_rgw_dns_name" >/dev/null 2>&1; then
      chk PASS "S3 bucket names" "<bucket>.$C_rgw_dns_name resolves (virtual-hosted style)"
    else
      chk WARN "S3 bucket names" "<bucket>.$C_rgw_dns_name does not resolve: virtual-hosted style requests will fail" \
        "add a wildcard DNS record *.$C_rgw_dns_name, or an /etc/hosts line per bucket (*.localhost works on most Linux)"
    fi
  fi

  # Ports.
  local busy=() n p1 p2 i p
  while read -r n p1 p2; do
    [[ -n $n ]] || continue
    [[ $(container_state "mon.$n") == running ]] && continue
    for p in "$p1" "$p2"; do port_in_use "$p" && busy+=("$p (mon.$n)"); done
  done < <(planned_mons)
  for ((i = 0; i < C_rgw; i++)); do
    [[ $(container_state "rgw.$(rgw_id "$i")") == running ]] && continue
    p=$((C_rgw_port + i))
    port_in_use "$p" "$(rgw_listen_ip)" && busy+=("$p (rgw.$(rgw_id "$i"))")
  done
  if rgw_lb_on && ((C_rgw > 0)) && [[ $(container_state "$LB_NAME") != running ]] && port_in_use "$C_rgw_lb_port" "$(rgw_listen_ip)"; then
    busy+=("$C_rgw_lb_port (S3 balancer)")
  fi
  if ((${#busy[@]})); then
    chk FAIL "ports" "in use: ${busy[*]}" "stop what uses them, or change mon_port / mon_v1_port / rgw_port / rgw_lb_port"
  else
    chk PASS "ports" "free"
  fi

  # Disks for OSDs that do not exist yet.
  mapfile -t DEVICES < <(osd_devices)
  mapfile -t DB_DEVICES < <(split_list "$C_osd_db_devices")
  local have ndisk=0 nfile
  have=$(existing_osds | count_lines)
  for ((i = have; i < C_osd && i < ${#DEVICES[@]}; i++)); do ndisk=$((ndisk + 1)); done
  for ((i = have; i < C_osd && i < ${#DB_DEVICES[@]}; i++)); do [[ ${DB_DEVICES[$i]} != - ]] && ndisk=$((ndisk + 1)); done
  if ((ndisk > 0 && EUID != 0)); then
    chk FAIL "privileges" "disks need root (running as $(id -un))" "run with sudo, or use ssh_user = root / ssh_sudo = true"
  elif ((ndisk > 0)); then
    for ((i = have; i < C_osd && i < ${#DEVICES[@]}; i++)); do check_one_disk "${DEVICES[$i]}" "osd disk"; done
    for ((i = have; i < C_osd && i < ${#DB_DEVICES[@]}; i++)); do
      [[ ${DB_DEVICES[$i]} == - ]] && continue
      check_one_disk "${DB_DEVICES[$i]}" "db disk"
    done
  fi
  # OSDs on image files: fine for dev, not for comparable or production numbers.
  nfile=$((C_osd - ${#DEVICES[@]}))
  ((nfile < 0)) && nfile=0
  if ((nfile > 0)); then
    if strict; then
      chk FAIL "osd storage" "$nfile of $C_osd OSDs would use image files" "list one disk per OSD in osd_devices, or use --profile dev"
    else
      chk PASS "osd storage" "$nfile OSDs on $C_osd_size image files"
      check_file_space $((C_osd - have - ${#DEVICES[@]}))
    fi
  elif ((C_osd > 0)); then
    chk PASS "osd storage" "$C_osd OSDs on disks"
  fi

  # Memory: OSDs use osd_memory_target each (Ceph default 4G), other daemons ~1G.
  local per total_kb need
  per=$(numfmt --from=iec "${C_osd_memory_target:-4G}" 2>/dev/null || echo 4294967296)
  need=$((C_osd * per + (C_mon + C_mgr + C_rgw) * 1073741824))
  total_kb=$(awk '/^MemTotal:/{print $2}' /proc/meminfo)
  if ((need > total_kb * 1024)); then
    chk WARN "memory" "daemons may want $(numfmt --to=iec "$need"), machine has $(numfmt --to=iec $((total_kb * 1024)))" "lower osd_memory_target, or run fewer OSDs"
  else
    chk PASS "memory" "need ~$(numfmt --to=iec "$need") of $(numfmt --to=iec $((total_kb * 1024)))"
  fi

  # Clocks: monitors on different hosts need them within 0.05s.
  if [[ -n $NODE ]]; then
    local sync
    sync=$(timedatectl show -p NTPSynchronized --value 2>/dev/null || true)
    case $sync in
      yes) chk PASS "clock" "synchronised (NTP)" ;;
      no)  chk "$(sev)" "clock" "not synchronised; monitors need clocks within 0.05s" "sudo systemctl enable --now chronyd" ;;
      *)   chk WARN "clock" "cannot check (no timedatectl)" "make sure NTP (chrony) is running" ;;
    esac
  fi

  if [[ $PROFILE == benchmark ]]; then
    local gov
    gov=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null || true)
    if [[ -z $gov || $gov == performance ]]; then
      chk PASS "cpu governor" "${gov:-not set (no cpufreq)}"
    else
      chk WARN "cpu governor" "'$gov': clock speed changes make results jump" "sudo cpupower frequency-set -g performance"
    fi
  fi
  if [[ -n $DEBUG ]] && strict; then
    chk FAIL "debug logging" "DEBUG=$DEBUG slows Ceph down" "unset DEBUG, or use --profile dev"
  fi

  # Other hosts answer (ICMP may be blocked, so only a warning).
  if [[ -n $C_node_peers ]]; then
    local peer unreachable=()
    for peer in ${C_node_peers//,/ }; do
      ping -c1 -W2 "$peer" >/dev/null 2>&1 || unreachable+=("$peer")
    done
    if ((${#unreachable[@]})); then
      chk WARN "network" "no ping reply from ${unreachable[*]}" "check routing/firewall between hosts (ICMP may just be blocked)"
    else
      chk PASS "network" "other hosts reachable"
    fi
  fi

  # Firewall (other hosts must reach this one; loopback is never filtered).
  if [[ -n $NODE && $C_host_ip != 127.* ]]; then
    if ! systemctl is-active -q firewalld 2>/dev/null; then
      chk PASS "firewall" "firewalld not running"
    elif ((EUID != 0)); then
      chk WARN "firewall" "firewalld is running; cannot check its ports without root" "open: $(needed_ports | paste -sd, -)"
    else
      local closed=() q svc
      while read -r q svc; do
        firewall-cmd -q --query-port="$q/tcp" 2>/dev/null && continue
        [[ -n $svc ]] && firewall-cmd -q --query-service="$svc" 2>/dev/null && continue
        closed+=("$q")
      done < <(needed_ports)
      if ((${#closed[@]})); then
        chk "$(sev)" "firewall" "closed: ${closed[*]}" "sudo firewall-cmd --permanent $(printf -- '--add-port=%s/tcp ' "${closed[@]}")&& sudo firewall-cmd --reload"
      else
        chk PASS "firewall" "Ceph ports open"
      fi
    fi
  fi
}

# Ports other hosts and clients need on this host: "<port or range> [firewalld service]".
needed_ports() {
  local i
  if ((C_mon > 0)); then echo "$C_mon_port ceph-mon"; echo "$C_mon_v1_port ceph-mon"; fi
  if ((C_osd + C_mgr > 0)); then echo "6800-7300 ceph"; fi
  for ((i = 0; i < C_rgw; i++)); do echo "$((C_rgw_port + i))"; done
  if rgw_lb_on && ((C_rgw > 0)); then echo "$C_rgw_lb_port"; fi
  # bench s3 across hosts: the coordinator reaches each host's warp client.
  if [[ -n $NODE && $PROFILE == benchmark ]] && ((C_rgw > 0)); then echo "7761 warp-client"; fi
  true
}

# Checks for the cluster as a whole. <mons> <mgrs> <osds> <rgws> <hosts> <domains>
run_layout_checks() {
  local mons=$1 mgrs=$2 osds=$3 rgws=$4 hosts=$5 domains=$6 size
  size=$(pool_size)
  if [[ $PROFILE == production ]] && ((hosts < 3)); then
    chk FAIL "hosts" "$hosts; production needs 3+ so each copy of the data is on its own machine" "set hosts = ... (multi-host), or use --profile dev/benchmark"
  else
    chk PASS "hosts" "$hosts"
  fi
  if [[ $PROFILE == production ]] && ((mons < 3 || mons % 2 == 0)); then
    chk FAIL "monitors" "$mons; production needs an odd number, 3 or more" "MON=3 (one per host)"
  elif ((mons % 2 == 0)); then
    chk WARN "monitors" "$mons is even: an odd number survives the same failures with fewer MONs"
  else
    chk PASS "monitors" "$mons"
  fi
  if ((mgrs == 0)); then
    chk "$( [[ $PROFILE == production ]] && echo FAIL || echo WARN)" "managers" "none: status, health detail and the dashboard need one" "MGR=1 or more"
  elif [[ $PROFILE == production ]] && ((mgrs < 2)); then
    chk WARN "managers" "1: no standby if it fails" "MGR=2 or more"
  else
    chk PASS "managers" "$mgrs"
  fi
  if ((rgws > 0 && osds == 0)); then
    chk FAIL "rgw" "RGW needs at least one OSD" "OSD=1 or more"
  fi
  if ((osds > 0 && size > domains)); then
    local where=OSDs
    [[ -n ${C_hosts}${NODE} ]] && where=${FAILURE_DOMAIN:-host}s
    chk "$(sev)" "pool size" "$size copies but only $domains $where to put them on: PGs never become clean" "add OSDs/hosts, or lower pool_size"
  elif [[ $PROFILE == production ]] && ((size < 3)); then
    chk WARN "pool size" "$size; Ceph's default and production practice is 3" "pool_size = 3"
  else
    chk PASS "pool size" "$size ($(( size > 1 ? size - size / 2 : 1 )) needed to keep writing)"
  fi
}

# print_checks [host-prefix]: print every line; sets CHK_FAILS and CHK_WARNS.
print_checks() {
  local i sym col
  CHK_FAILS=0 CHK_WARNS=0
  for i in "${!CHK_ST[@]}"; do
    case ${CHK_ST[$i]} in
      PASS) sym=✔ col=$C_GRN ;;
      WARN) sym=⚠ col=$C_YLW; CHK_WARNS=$((CHK_WARNS + 1)) ;;
      FAIL) sym=✘ col=$C_RED; CHK_FAILS=$((CHK_FAILS + 1)) ;;
    esac
    if [[ ${1:-} == problems && ${CHK_ST[$i]} == PASS ]]; then continue; fi
    printf '  %s%s%s %-28s %s\n' "$col" "$sym" "$C_RST" "${CHK_NM[$i]}" "${CHK_DT[$i]}"
    if [[ ${CHK_ST[$i]} != PASS && -n ${CHK_FX[$i]} ]]; then
      printf '    %sfix: %s%s\n' "$C_DIM" "${CHK_FX[$i]}" "$C_RST"
    fi
  done
}

single_host_checks() {
  CHK_ST=() CHK_NM=() CHK_DT=() CHK_FX=()
  run_host_checks
  local domains=$C_osd
  run_layout_checks "$C_mon" "$C_mgr" "$C_osd" "$C_rgw" 1 "$domains"
}

cmd_check() {
  check_inputs
  [[ -n $(state_get fsid) ]] && keep_existing_counts
  printf '%sPre-flight check%s: profile %s, 1 host, %s MON, %s MGR, %s OSD, %s RGW\n' \
    "$C_BLD" "$C_RST" "$PROFILE" "$C_mon" "$C_mgr" "$C_osd" "$C_rgw"
  single_host_checks
  print_checks
  echo
  local passed=$((${#CHK_ST[@]} - CHK_FAILS - CHK_WARNS))
  if ((CHK_FAILS)); then
    printf '%s✘ %s failed%s, %s warnings, %s passed\n' "$C_RED" "$CHK_FAILS" "$C_RST" "$CHK_WARNS" "$passed"
    exit "$EX_PREFLIGHT"
  fi
  printf '%s✔ ready%s: %s passed, %s warnings\n' "$C_GRN" "$C_RST" "$passed" "$CHK_WARNS"
}

