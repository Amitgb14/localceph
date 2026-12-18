# SPDX-License-Identifier: Apache-2.0
# localceph.sh: Small helpers: names, addresses, OSD sizes.
# Sourced by localceph.sh, not run on its own.

# ---------------------------------------------------------------- helpers ---

mon_name() { printf "\\$(printf '%03o' $((97 + $1)))"; } # 0 -> a, 1 -> b
mon_addrv() { echo "[v2:$C_host_ip:$((C_mon_port + $1)),v1:$C_host_ip:$((C_mon_v1_port + $1))]"; }

# Names of daemons whose data directory was fully created: existing <type>
existing() {
  local d
  for d in "$DATA_DIR/$1"/ceph-*; do
    if [[ -f $d/done ]]; then echo "${d##*/ceph-}"; fi
  done
}
existing_mons() { existing mon; }
existing_osds() { existing osd | sort -n; }
count_lines() { grep -c . || true; }

random_str() { # random_str <length> <tr-charset>
  local s=''
  while ((${#s} < $1)); do s+=$(head -c 256 /dev/urandom | LC_ALL=C tr -dc "$2"); done
  echo "${s:0:$1}"
}

new_uuid() { cat /proc/sys/kernel/random/uuid; }

# port_in_use <port> [ip]: is something listening on ip:port (or on all addresses)?
port_in_use() { # <port> [ip]; ip 0.0.0.0: in use on any address
  local ip=${2:-$C_host_ip}
  if [[ $ip == 0.0.0.0 ]]; then
    ss -Hltn 2>/dev/null | awk '{print $4}' | grep -qE ":$1\$"
    return
  fi
  ss -Hltn 2>/dev/null | awk '{print $4}' |
    grep -qxE "($ip|0\.0\.0\.0|\*|\[::\]|\[::ffff:$ip\]):$1"
}

is_num() { [[ $1 =~ ^[0-9]+$ ]]; }

pool_size() {
  if [[ $C_pool_size == auto ]]; then
    # Copies go on different OSDs (one host) or different hosts (multi-host).
    local n=${POOL_DOMAINS:-${C_node_domains:-$C_osd}}
    ((n < 1)) && n=1
    ((n > 3)) && n=3
    echo "$n"
  else
    echo "$C_pool_size"
  fi
}

# split_list "a, b,c": one item per line, spaces trimmed, empty items kept
# as '-' so positions still line up with OSD indexes.
split_list() {
  local IFS=,
  local d
  [[ -n $1 ]] || return 0
  for d in $1; do
    d=${d//[[:space:]]/}
    echo "${d:--}"
  done
}
osd_devices() { split_list "$C_osd_devices" | grep -vx -- - || true; }
is_true() { [[ ${1,,} == @(1|true|yes|on) ]]; }

