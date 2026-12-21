# SPDX-License-Identifier: Apache-2.0
# localceph.sh: config show/set/unset/validate and add-host: edits to localceph.conf.
# Sourced by localceph.sh, not run on its own.

# ----------------------------------------------- config file edits ---
#
# add-host and remove-host keep 'hosts' in the config file in step with the
# cluster. The old file is kept as <config>.bak.

config_editable() {
  [[ -z ${HOSTS:-} ]] || usage_err "hosts comes from the HOSTS environment variable, so localceph cannot edit it." "set hosts in the config file instead"
  [[ -n ${CONFIG_FILE:-} && -f $CONFIG_FILE && -w $CONFIG_FILE ]] || usage_err "No config file to edit (${CONFIG_FILE:-none found})." "$0 init writes one"
  grep -qiE '^[[:space:]]*hosts[[:space:]]*=' "$CONFIG_FILE" || usage_err "$CONFIG_FILE has no 'hosts =' line." "add one, e.g. hosts = node1=192.168.1.11"
}

# config_rewrite <new hosts value> <host whose name.* lines to drop, or ''> [lines to append...]
config_rewrite() {
  local new=$1 drop=$2; shift 2
  cp -p "$CONFIG_FILE" "$CONFIG_FILE.bak"
  awk -v new="$new" -v drop="$drop" '
    !done && tolower($0) ~ /^[[:space:]]*hosts[[:space:]]*=/ {
      c = ""; i = index($0, "#"); if (i) c = "   " substr($0, i)
      print "hosts = " new c; done = 1; next }
    drop != "" && tolower($0) ~ ("^[[:space:]]*" drop "\\.") { next }
    { print }' "$CONFIG_FILE.bak" >"$CONFIG_FILE.tmp"
  local l
  for l in "$@"; do echo "$l" >>"$CONFIG_FILE.tmp"; done
  cat "$CONFIG_FILE.tmp" >"$CONFIG_FILE"
  rm -f "$CONFIG_FILE.tmp"
}

# Items of hosts, refusing unnamed ones (their names depend on position).
named_host_items() {
  local item
  while read -r item; do
    [[ $item == - ]] && continue
    [[ $item == *=* ]] || usage_err "hosts has an address without a name ($item), so changing it would rename other hosts." \
      "write every host as name=address in $CONFIG_FILE"
    echo "$item"
  done < <(split_list "$C_hosts")
}

# Drop <name> from hosts in the config file, if it is there.
config_drop_host() {
  local name=$1 items=() item keep=() found=0
  [[ -n ${HOSTS:-} || -z ${CONFIG_FILE:-} || ! -w ${CONFIG_FILE:-/} ]] && return 1
  grep -qiE '^[[:space:]]*hosts[[:space:]]*=' "$CONFIG_FILE" || return 1
  mapfile -t items < <(named_host_items 2>/dev/null) || return 1
  for item in "${items[@]}"; do
    if [[ ${item%%=*} == "$name" ]]; then found=1; else keep+=("$item"); fi
  done
  ((found)) || return 1
  ((${#keep[@]})) || return 1
  config_rewrite "$(IFS=,; echo "${keep[*]}" | sed 's/,/, /g')" "$name"
  config_drop_rack_host "$name"
  return 0
}

# Take <name> out of the racks line (a rack left empty goes too).
config_drop_rack_host() {
  local name=$1 entry rack hosts out=() entries=() h kept
  [[ -n $C_racks ]] || return 0
  IFS=, read -r -a entries <<<"$C_racks"
  for entry in "${entries[@]}"; do
    [[ $entry == *:* ]] || continue
    rack=${entry%%:*} rack=${rack//[[:space:]]/}
    kept=()
    for h in ${entry#*:}; do [[ $h == "$name" ]] || kept+=("$h"); done
    ((${#kept[@]})) && out+=("$rack: ${kept[*]}")
  done
  local new
  new=$(IFS=,; echo "${out[*]}" | sed 's/,/, /g')
  [[ $new == "$C_racks" ]] && return 0
  config_edit "$CONFIG_FILE" racks ${new:+"$new"}
}

# add-host <name>=<address> [--mon N] [--mgr N] [--osd N] [--rgw N]
#          [--devices LIST] [--rack NAME] [--check-only] [--ignore-checks]
# Adds the host to 'hosts' in the config file, then runs up (or only check).
cmd_add_host() {
  local spec='' check_only=0 extra=() lines=() k v
  local -A cnt=()
  while (($# > 0)); do
    case $1 in
      --mon|--mgr|--osd|--rgw) (($# > 1)) || usage_err "$1 needs a number."; is_num "$2" || usage_err "$1 needs a number."; cnt[${1#--}]=$2; shift ;;
      --mon=*|--mgr=*|--osd=*|--rgw=*) k=${1%%=*} v=${1#*=}; is_num "$v" || usage_err "$k needs a number."; cnt[${k#--}]=$v ;;
      --devices) (($# > 1)) || usage_err "--devices needs a list."; cnt[devices]=$2; shift ;;
      --devices=*) cnt[devices]=${1#*=} ;;
      --rack) (($# > 1)) || usage_err "--rack needs a rack name."; cnt[rack]=$2; shift ;;
      --rack=*) cnt[rack]=${1#*=} ;;
      --check-only) check_only=1 ;;
      --ignore-checks) extra+=(--ignore-checks) ;;
      -y|--yes) ;;
      -*) usage_err "Unknown option: $1" "see: $0 --help" ;;
      *) [[ -z $spec ]] || usage_err "add-host takes one host." ; spec=$1 ;;
    esac
    shift
  done
  [[ $spec == *=* ]] || usage_err "add-host needs name=address." "e.g. $0 add-host node4=192.168.1.14 --osd 4"
  local name=${spec%%=*} addr=${spec#*=}
  [[ $name =~ ^[a-z][a-z0-9-]{0,30}$ ]] || usage_err "Host name '$name' is not valid." "lowercase letters, digits and '-'"
  [[ $addr =~ ^[A-Za-z0-9.:-]+$ ]] || usage_err "Address '$addr' is not valid."
  [[ -z ${cnt[devices]:-} || ${cnt[devices]} =~ ^[A-Za-z0-9/_.,:\ -]+$ ]] || usage_err "--devices: '${cnt[devices]}' is not a list of paths."
  ((${cnt[mon]:-0} <= 1 && ${cnt[mgr]:-0} <= 1)) || usage_err "At most 1 MON and 1 MGR per host."
  config_editable
  local items=() item
  mapfile -t items < <(named_host_items)
  for item in "${items[@]}"; do
    [[ ${item%%=*} != "$name" ]] || usage_err "$name is already in hosts."
    [[ ${item#*=} != "$addr" ]] || usage_err "$addr is already in hosts (${item%%=*})."
  done
  for k in mon mgr osd rgw; do [[ -n ${cnt[$k]:-} ]] && lines+=("$name.$k = ${cnt[$k]}"); done
  [[ -n ${cnt[devices]:-} ]] && lines+=("$name.osd_devices = ${cnt[devices]}")
  if [[ -n ${cnt[rack]:-} ]]; then
    rack_name_ok "${cnt[rack]}"
    lines+=("$name.rack = ${cnt[rack]}")
  fi
  local new
  new=$(IFS=,; echo "${items[*]},$spec" | sed 's/,/, /g')
  local self
  self=$(realpath "$0")
  if ((check_only)); then
    # Check against a copy, so nothing changes.
    local real=$CONFIG_FILE copy rc=0
    copy=$(dirname "$CONFIG_FILE")/.localceph-check.$$.conf
    cp -p "$real" "$copy"
    CONFIG_FILE=$copy
    config_rewrite "$new" '' "${lines[@]}"
    rm -f "$copy.bak"
    CONFIG_FILE=$real
    CONFIG=$copy bash "$self" check || rc=$?
    rm -f "$copy"
    exit "$rc"
  fi
  config_rewrite "$new" '' ${lines[@]+"# added by add-host, $(date +%F)"} "${lines[@]}"
  info "Added $name ($addr) to hosts in $CONFIG_FILE (previous version: $CONFIG_FILE.bak)."
  local rc=0
  CONFIG=$CONFIG_FILE bash "$self" up "${extra[@]}" || rc=$?
  ((rc == 0)) || warn "$name stays in hosts. Fix the problem and run '$0 up' again, or take $name out of hosts."
  exit "$rc"
}

# config [show] [--json] | config set KEY=VALUE... | config unset KEY...
# Read or change the config file. set creates one when there is none
# (~/.config/localceph/localceph.conf). The old file is kept as .bak, and
# a change that leaves the config unreadable is undone.
CONFIG_EDITABLE=(mon mgr osd rgw version profile osd_devices osd_db_devices osd_size osd_memory_target
                 pool_size public_network cluster_network host_ip rgw_port rgw_bind rgw_dns_name mon_port mon_v1_port
                 rgw_tls rgw_tls_cert rgw_tls_key rgw_lb rgw_lb_port rgw_lb_image rgw_data_pool
                 s3_quota buckets lifecycle_day racks data_dir results_dir hosts per_host ssh_user ssh_sudo ssh_command s3_user pools
                 ceph_options osd_cpus runtime image warp_image layout)

config_key_ok() {
  local k=$1
  if [[ $k == *.* ]]; then
    [[ ${k%%.*} =~ ^[a-z][a-z0-9-]{0,30}$ && " ${NODE_KEYS[*]} " == *" ${k#*.} "* ]]
  else
    [[ " ${CONFIG_EDITABLE[*]} " == *" $k "* ]]
  fi
}

# config_edit <file> <key> [value]: replace (or append) the key's line; no value: delete it.
config_edit() {
  local f=$1 k=$2
  K=$k V=${3-} SET=$(( $# > 2 )) awk '
    BEGIN { k = tolower(ENVIRON["K"]); done = 0 }
    {
      line = $0; sub(/#.*/, "", line)
      if (match(line, /^[ \t]*[A-Za-z0-9_.-]+[ \t]*=/)) {
        key = line; sub(/^[ \t]*/, "", key); sub(/[ \t]*=.*/, "", key)
        if (tolower(key) == k) {
          if (ENVIRON["SET"] == 1 && !done) { c = ""; i = index($0, "#"); if (i) c = "   " substr($0, i); print ENVIRON["K"] " = " ENVIRON["V"] c; done = 1 }
          next
        }
      }
      print
    }
    END { if (ENVIRON["SET"] == 1 && !done) print ENVIRON["K"] " = " ENVIRON["V"] }' "$f" >"$f.tmp"
  cat "$f.tmp" >"$f"
  rm -f "$f.tmp"
}

config_show_json() {
  local -A vals=()
  local line key val first=1 out='' k
  if [[ -n ${CONFIG_FILE:-} && -f $CONFIG_FILE ]]; then
    while IFS= read -r line || [[ -n $line ]]; do
      line=${line%%#*}
      [[ $line =~ ^[[:space:]]*([A-Za-z0-9_.-]+)[[:space:]]*=[[:space:]]*(.*[^[:space:]])?[[:space:]]*$ ]] || continue
      vals[${BASH_REMATCH[1],,}]=${BASH_REMATCH[2]:-}
    done <"$CONFIG_FILE"
  fi
  for k in "${!vals[@]}"; do out+=${out:+,}$(json_str "$k"):$(json_str "${vals[$k]}"); done
  printf '{"file":%s,"default_path":%s,"values":{%s},"effective":{' \
    "$(json_str "${CONFIG_FILE:-}")" "$(json_str "${XDG_CONFIG_HOME:-$HOME/.config}/localceph/localceph.conf")" "$out"
  first=1
  for k in "${CONFIG_EDITABLE[@]}"; do
    local var=C_$k
    ((first)) || printf ','
    first=0
    printf '%s:%s' "$(json_str "$k")" "$(json_str "${!var}")"
  done
  local envs=() e
  for e in MON MGR OSD RGW VERSION IMAGE DATA_DIR HOSTS PROFILE LAYOUT RUNTIME; do [[ -n $(printenv "$e") ]] && envs+=("$e"); done
  printf '},"profile":%s,"multi":%s,"env":%s,"cluster":%s}\n' "$(json_str "$PROFILE")" "$( ((MULTI)) && echo true || echo false)" \
    "$(json_list "${envs[@]}")" "$( [[ -f $STATE_FILE ]] && echo true || echo false)"
}

cmd_config() {
  local sub=${1:-show}
  (($# > 0)) && shift
  case $sub in
    show)
      if [[ ${1:-} == --json ]]; then config_show_json; return; fi
      if [[ -n ${CONFIG_FILE:-} ]]; then echo "# $CONFIG_FILE"; grep -vE '^[[:space:]]*(#|$)' "$CONFIG_FILE" || true
      else echo "No config file: built-in defaults (MON=1 MGR=1 OSD=1). '$0 config set osd=3' creates one."; fi ;;
    validate)
      # Would these settings load? (used after set; quiet on success)
      check_inputs
      ((MULTI)) && parse_hosts
      echo ok ;;
    set|unset)
      (($# > 0)) || usage_err "config $sub needs at least one key." "e.g. $0 config set osd=3 rgw=1"
      local kv k v
      for kv in "$@"; do
        if [[ $sub == set ]]; then
          [[ $kv == *=* ]] || usage_err "'$kv' is not key=value."
          k=${kv%%=*} v=${kv#*=}
        else
          k=$kv
        fi
        k=${k,,}
        config_key_ok "$k" || usage_err "'$k' is not a setting localceph can change here." "settings: ${CONFIG_EDITABLE[*]}, or <host>.<$(IFS="|"; echo "${NODE_KEYS[*]}")>"
        [[ $sub == unset || ( $v != *$'\n'* && $v != *'#'* && ${#v} -le 1000 ) ]] || usage_err "$k: the value may not contain '#' or a line break."
      done
      local f=${CONFIG_FILE:-}
      if [[ -z $f ]]; then
        f=${XDG_CONFIG_HOME:-$HOME/.config}/localceph/localceph.conf
        mkdir -p "$(dirname "$f")"
        printf '# localceph settings, written by "localceph.sh config" (or the web UI).\n# Every setting, explained: localceph.sh init\n' >"$f"
        info "Created $f"
        : >"$f.bak.new"
      else
        [[ -w $f ]] || die "Cannot write $f."
        cp -p "$f" "$f.bak"
      fi
      for kv in "$@"; do
        if [[ $sub == set ]]; then config_edit "$f" "${kv%%=*}" "${kv#*=}"; else config_edit "$f" "$kv"; fi
      done
      local err
      if ! err=$(CONFIG=$f bash "$(realpath "$0")" config validate 2>&1 >/dev/null); then
        if [[ -f $f.bak.new ]]; then rm -f "$f" "$f.bak.new"; else cp -p "$f.bak" "$f"; fi
        DIE_CODE=$EX_USAGE die "Not saved: $(sed 's/\x1b\[[0-9;]*m//g' <<<"$err" | grep -m1 '✘' | sed 's/^✘ *//')" "$(sed 's/\x1b\[[0-9;]*m//g' <<<"$err" | grep -m1 'Fix:' | sed 's/^ *Fix: *//')"
      fi
      rm -f "$f.bak.new"
      info "Saved $f$( [[ -f $f.bak ]] && echo " (previous version: $f.bak)")" ;;
    *) usage_err "config: unknown '$sub'." "$0 config [show|set|unset]" ;;
  esac
}

