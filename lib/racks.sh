# SPDX-License-Identifier: Apache-2.0
# localceph.sh: Racks: hosts grouped in racks, and copies spread over racks.
# Sourced by localceph.sh, not run on its own.

# ---------------------------------------------------------------- racks ---
#
#   racks = r1: n1 n2 n3, r2: n4 n5 n6, r3: n7 n8 n9
#   n10.rack = r1                (one host; wins over racks)
#
# With racks, every host with OSDs must be in one. up puts each host under
# its rack in CRUSH and makes replicated pools (and new ones, such as RGW's)
# keep each copy in a different rack; erasure-coded pools made after that
# put each chunk in a different rack when there are k+m racks. Taking racks
# out of the config puts the hosts back under the root.

declare -A HN_RACK=()
RACK_NAMES=() RACKS=0 FAILURE_DOMAIN=host

# parse_racks: fills HN_RACK from racks and <host>.rack (needs HOST_NAMES).
parse_racks() {
  local entry rack hosts h n entries=()
  HN_RACK=()
  if [[ -n $C_racks ]]; then
    IFS=, read -r -a entries <<<"$C_racks"
    for entry in "${entries[@]}"; do
      [[ $entry =~ ^[[:space:]]*$ ]] && continue
      [[ $entry == *:* ]] || usage_err "racks: '${entry# }' has no ':'." "e.g. racks = r1: node1 node2, r2: node3 node4"
      rack=${entry%%:*} rack=${rack//[[:space:]]/}
      hosts=${entry#*:}
      rack_name_ok "$rack"
      [[ -n ${hosts//[[:space:]]/} ]] || usage_err "racks: rack $rack has no hosts." "e.g. racks = $rack: node1 node2"
      for h in $hosts; do
        [[ " ${HOST_NAMES[*]} " == *" $h "* ]] || usage_err "racks: '$h' (in rack $rack) is not in hosts." "hosts: ${HOST_NAMES[*]}"
        [[ -z ${HN_RACK[$h]:-} ]] || usage_err "racks: $h is in two racks (${HN_RACK[$h]} and $rack)."
        HN_RACK[$h]=$rack
      done
    done
  fi
  for n in "${HOST_NAMES[@]}"; do
    if [[ -n ${NODE_OVR[$n.rack]:-} ]]; then
      rack_name_ok "${NODE_OVR[$n.rack]}"
      HN_RACK[$n]=${NODE_OVR[$n.rack]}
    fi
  done
  for n in "${!HN_RACK[@]}"; do
    [[ " ${HOST_NAMES[*]} " == *" ${HN_RACK[$n]} "* ]] &&
      usage_err "Rack '${HN_RACK[$n]}' has the name of a host: CRUSH needs different names." "e.g. rack1, rack2"
  done
  return 0
}

rack_name_ok() {
  [[ $1 =~ ^[a-z0-9][a-z0-9-]{0,30}$ ]] ||
    usage_err "Rack name '$1' is not valid." "use lowercase letters, digits and '-', e.g. racks = r1: node1 node2"
}

# rack_totals: RACKS (racks that hold OSDs), RACK_NAMES, FAILURE_DOMAIN, and
# POOL_DOMAINS (where copies can go). Called from host_totals.
rack_totals() {
  local n
  local -A seen=()
  RACK_NAMES=()
  for n in "${HOST_NAMES[@]}"; do
    [[ -n ${HN_RACK[$n]:-} ]] || continue
    ((HN_OSD[$n] > 0)) || continue
    [[ -n ${seen[${HN_RACK[$n]}]:-} ]] && continue
    seen[${HN_RACK[$n]}]=1
    RACK_NAMES+=("${HN_RACK[$n]}")
  done
  RACKS=${#RACK_NAMES[@]}
  if ((RACKS > 0)); then FAILURE_DOMAIN=rack POOL_DOMAINS=$RACKS; else FAILURE_DOMAIN=host; fi
}

racks_wanted() { ((RACKS > 0)) || [[ ${#HN_RACK[@]} -gt 0 ]]; }

check_rack_inputs() {
  [[ -n $NODE ]] && return 0
  if ((!MULTI)); then
    [[ -z $C_racks ]] || usage_err "racks group hosts: set 'hosts' (several hosts) to use them." "on one host, copies already go to different OSDs"
    return 0
  fi
  racks_wanted || return 0
  local n missing=()
  for n in "${HOST_NAMES[@]}"; do
    ((HN_OSD[$n] > 0)) && [[ -z ${HN_RACK[$n]:-} ]] && missing+=("$n")
  done
  ((${#missing[@]} == 0)) || usage_err "With racks, every host with OSDs needs a rack: ${missing[*]} has none." \
    "add it to racks (racks = r1: ${missing[0]} ...), or set ${missing[0]}.rack = <rack>"
  if [[ $C_pool_size != auto ]] && ((C_pool_size > RACKS)); then
    usage_err "pool_size = $C_pool_size, but copies go to different racks and there are $RACKS." "add racks, or lower pool_size"
  fi
}

# Checks for the pre-flight (chk lines).
rack_checks() {
  ((RACKS > 0)) || return 0
  local r n per=() lo=0 hi=0 c
  for r in "${RACK_NAMES[@]}"; do
    c=0
    for n in "${HOST_NAMES[@]}"; do [[ ${HN_RACK[$n]:-} == "$r" ]] && c=$((c + HN_OSD[$n])); done
    per+=("$r: $c OSDs")
    ((lo == 0 || c < lo)) && lo=$c
    ((c > hi)) && hi=$c
  done
  if [[ $PROFILE == production ]] && ((RACKS < 3)); then
    chk FAIL "racks" "$RACKS; production needs 3+ so each copy is in its own rack" "add racks, or remove racks to spread copies over hosts"
  elif ((RACKS < $(pool_size))); then
    chk WARN "racks" "$RACKS racks for $(pool_size) copies" "add racks"
  elif ((lo > 0 && hi > lo * 3 / 2)) && ((RACKS <= $(pool_size))); then
    # With one copy per rack, the smallest rack holds as much as the largest.
    chk WARN "racks" "sizes differ (${per[*]}): each holds one copy, so the smallest fills first" "give each rack about as many OSDs"
  else
    chk PASS "racks" "$RACKS (${per[*]}): one copy per rack"
  fi
}

# ------------------------------------------------- CRUSH (on a MON host) ---

RACK_RULE=localceph-rack

# apply_racks [rack=host,host ...]: put the hosts in their racks, and make
# replicated pools and new pools keep copies in different racks. No
# arguments: take hosts out of racks, and back to copies per host.
apply_racks() {
  local spec rack h hosts rid p tree
  local -A want=()
  for spec in "$@"; do
    rack=${spec%%=*}
    IFS=, read -r -a hosts <<<"${spec#*=}"
    want[$rack]=1
    run ceph_cmd osd crush add-bucket "$rack" rack </dev/null >/dev/null
    run ceph_cmd osd crush move "$rack" root=default </dev/null >/dev/null
    for h in "${hosts[@]}"; do
      # A host gets its CRUSH bucket with its first OSD.
      ceph_cmd osd crush ls "$h" >/dev/null 2>&1 </dev/null || continue
      run ceph_cmd osd crush move "$h" "rack=$rack" </dev/null >/dev/null
    done
  done
  tree=$(ceph_cmd osd tree 2>>"$LOG" </dev/null || true)
  # Racks no longer wanted: hosts back to the root, then the empty rack goes.
  local old
  for old in $(awk '$3 == "rack" {print $4}' <<<"$tree"); do
    [[ -n ${want[$old]:-} ]] && continue
    for h in $(ceph_cmd osd crush ls "$old" 2>>"$LOG" </dev/null); do
      run ceph_cmd osd crush move "$h" root=default </dev/null >/dev/null
    done
    run ceph_cmd osd crush rm "$old" </dev/null >/dev/null || true
  done

  local rule=replicated_rule
  if ((${#want[@]})); then
    run ceph_cmd osd crush rule create-replicated "$RACK_RULE" default rack </dev/null >/dev/null
    rule=$RACK_RULE
    rid=$(ceph_cmd osd crush rule dump "$RACK_RULE" -f json 2>>"$LOG" </dev/null | sed -n 's/.*"rule_id": *\([0-9]*\).*/\1/p' | sed -n 1p)
    [[ -n $rid ]] || die "Could not read the id of CRUSH rule $RACK_RULE." "see $LOG"
    run ceph_cmd config set global osd_pool_default_crush_rule "$rid" </dev/null
  else
    run ceph_cmd config rm global osd_pool_default_crush_rule </dev/null || true
  fi
  # Replicated pools follow the rule (erasure-coded ones keep their own).
  local changed=() pools=()
  mapfile -t pools < <(ceph_cmd osd pool ls detail 2>>"$LOG" </dev/null |
    awk '$1 == "pool" && $4 == "replicated" {gsub("\x27", "", $3); print $3}')
  for p in "${pools[@]}"; do
    [[ -n $p ]] || continue
    [[ $(ceph_cmd osd pool get "$p" crush_rule 2>>"$LOG" </dev/null | awk '{print $2}') == "$rule" ]] && continue
    run ceph_cmd osd pool set "$p" crush_rule "$rule" </dev/null >/dev/null && changed+=("$p")
  done
  if ((${#want[@]})); then
    printf '%s racks%s\n' "${#want[@]}" "${changed[*]:+; pools now one copy per rack: ${changed[*]}}"
  else
    printf 'racks removed%s\n' "${changed[*]:+; pools back to one copy per host: ${changed[*]}}"
  fi
}

# Controller: the "racks" up step's arguments, rack=host,host per rack.
rack_args() {
  local r n hs
  for r in "${RACK_NAMES[@]}"; do
    hs=()
    for n in "${HOST_NAMES[@]}"; do [[ ${HN_RACK[$n]:-} == "$r" ]] && hs+=("$n"); done
    echo "$r=$(IFS=,; echo "${hs[*]}")"
  done
}

# rack:<name> for failure tests: the hosts in that rack.
rack_hosts() {
  local n
  for n in "${HOST_NAMES[@]}"; do [[ ${HN_RACK[$n]:-} == "$1" ]] && echo "$n"; done
  return 0
}
