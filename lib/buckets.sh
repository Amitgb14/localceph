# SPDX-License-Identifier: Apache-2.0
# localceph.sh: S3 buckets from the config: quotas, versioning, lifecycle.
# Sourced by localceph.sh, not run on its own.

# ------------------------------------------------------------- buckets ---
#
# buckets = name[:quota=SIZE][:objects=N][:expire=DAYS][:versioning][:noncurrent=DAYS]
#
# up creates each bucket (owned by s3_user) and makes its quota, versioning
# and lifecycle match the config. It never deletes a bucket, and it undoes
# only what it set itself (recorded in the state file): a lifecycle or a
# quota set with the aws CLI on a bucket with none in the config is kept.

bucket_list() { split_list "$C_buckets" | grep -vx -- - || true; }

# bucket_spec <spec>: sets B_NAME B_QUOTA (bytes) B_QUOTA_H B_OBJECTS
# B_EXPIRE B_NONCUR B_VER (0/1); returns 1 with B_ERR set if it is wrong.
bucket_spec() {
  local parts p
  B_NAME='' B_QUOTA='' B_QUOTA_H='' B_OBJECTS='' B_EXPIRE='' B_NONCUR='' B_VER=0 B_ERR=''
  IFS=: read -r -a parts <<<"$1"
  B_NAME=${parts[0]:-}
  if ! [[ $B_NAME =~ ^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$ ]] || [[ $B_NAME == *..* ||
      $B_NAME =~ ^[0-9]+(\.[0-9]+){3}$ ]]; then
    B_ERR="'$B_NAME' is not a valid bucket name (3-63 characters: a-z, 0-9, '.' and '-', starting and ending with a letter or digit)"
    return 1
  fi
  for p in "${parts[@]:1}"; do
    case $p in
      quota=*)
        B_QUOTA_H=${p#*=}
        B_QUOTA=$(numfmt --from=iec "${B_QUOTA_H^^}" 2>/dev/null) && ((B_QUOTA > 0)) ||
          { B_ERR="quota '$B_QUOTA_H' is not a size (e.g. 50G, 500M)"; return 1; } ;;
      objects=*)
        B_OBJECTS=${p#*=}
        is_num "$B_OBJECTS" && ((B_OBJECTS > 0)) || { B_ERR="objects '$B_OBJECTS' is not a number above 0"; return 1; } ;;
      expire=*)
        B_EXPIRE=${p#*=}
        is_num "$B_EXPIRE" && ((B_EXPIRE > 0)) || { B_ERR="expire '$B_EXPIRE' is not a number of days above 0"; return 1; } ;;
      noncurrent=*)
        B_NONCUR=${p#*=}
        is_num "$B_NONCUR" && ((B_NONCUR > 0)) || { B_ERR="noncurrent '$B_NONCUR' is not a number of days above 0"; return 1; } ;;
      versioning) B_VER=1 ;;
      *) B_ERR="unknown option '$p' (quota=SIZE, objects=N, expire=DAYS, versioning, noncurrent=DAYS)"; return 1 ;;
    esac
  done
  if [[ -n $B_NONCUR ]] && ((!B_VER)); then
    B_ERR="noncurrent=DAYS removes old versions: it needs versioning too"
    return 1
  fi
  return 0
}

# Anything for the bucket step to do: config, or something set earlier to undo.
bucket_setup_wanted() {
  [[ -n $C_buckets || -n $C_s3_quota || $(state_get s3_quota_set) == 1 ]]
}

check_bucket_inputs() {
  if [[ -n $C_lifecycle_day ]]; then
    is_num "$C_lifecycle_day" && ((C_lifecycle_day > 0)) ||
      usage_err "lifecycle_day must be a number of seconds (got '$C_lifecycle_day')." "e.g. lifecycle_day = 60, or leave it empty for real days"
    [[ $PROFILE == production ]] &&
      usage_err "lifecycle_day is for testing: it makes lifecycle rules treat $C_lifecycle_day seconds as a day." "remove lifecycle_day from the config"
  fi
  [[ -n $NODE ]] && return 0 # buckets are set up from the controller
  if [[ -n $C_s3_quota ]]; then
    local q
    q=$(numfmt --from=iec "${C_s3_quota^^}" 2>/dev/null) && ((q > 0)) ||
      usage_err "s3_quota '$C_s3_quota' is not a size." "e.g. s3_quota = 100G"
  fi
  [[ -n $C_buckets || -n $C_s3_quota ]] || return 0
  local rgws=$C_rgw
  ((MULTI)) && rgws=$TOT_RGW
  ((rgws > 0)) || usage_err "buckets and s3_quota need S3: set RGW=1 or more$( ((MULTI)) && echo " (rgw= in per_host)")."
  local spec seen=' '
  while read -r spec; do
    bucket_spec "$spec" || usage_err "buckets: $B_ERR." "e.g. buckets = models:quota=50G, logs:expire=7"
    [[ $seen == *" $B_NAME "* ]] && usage_err "buckets: '$B_NAME' is listed twice."
    seen+="$B_NAME "
  done < <(bucket_list)
}

# ------------------------------------------------------------- S3 calls ---

# The S3 address localceph itself uses: the balancer, else the first RGW.
s3_url() {
  local ep
  ep=$(lb_endpoint)
  if [[ -z $ep ]]; then
    # sed, not head: head stops reading, and pipefail turns that into an error.
    if ((MULTI)); then ep=$(rgw_endpoints | sed -n 1p); else ep="$(rgw_scheme)://$(rgw_reach_ip):$C_rgw_port"; fi
  fi
  echo "$ep"
}

# s3_req <method> <path> [body]: a signed S3 request as s3_user. Sets
# S3_CODE (HTTP status, 000 when there was no answer) and S3_BODY.
# The keys go to curl in a file, not on its command line (ps shows that).
s3_req() {
  local method=$1 path=$2 body=${3-} cfg out
  local data=()
  [[ -n $body ]] && data=(--data-binary "$body")
  cfg=$(mktemp "$DATA_DIR/.s3req.XXXXXX")
  out=$(mktemp "$DATA_DIR/.s3out.XXXXXX")
  printf 'user = "%s:%s"\n' "$(state_get s3_access_key)" "$(state_get s3_secret_key)" >"$cfg"
  # -k: our own RGW; the request is signed, and the keys are never sent.
  S3_CODE=$(curl -sS -k --max-time 30 -K "$cfg" --aws-sigv4 "aws:amz:default:s3" \
    -X "$method" "${data[@]}" -o "$out" -w '%{http_code}' "$(s3_url)$path" 2>>"$LOG" </dev/null) || true
  S3_BODY=$(cat "$out")
  rm -f "$cfg" "$out"
  [[ -n $S3_CODE ]] || S3_CODE=000
  log "+ S3 $method $path -> $S3_CODE"
}

s3_err_code() { sed -n 's:.*<Code>\([^<]*\)</Code>.*:\1:p' <<<"$S3_BODY"; }

# radosgw-admin, on a monitor host in multi-host mode.
admin_rgw() {
  if ((MULTI)); then mon_run rgwadmin "$@" </dev/null; else rgwadmin_cmd "$@" </dev/null; fi
}

# ----------------------------------------------------------- apply ---

bucket_state_key() { local n=${1//./_}; echo "bkt_${n//-/_}_$2"; } # <bucket> <what>

lc_xml() { # <expire days> <noncurrent days>
  local r='<LifecycleConfiguration><Rule><ID>localceph</ID><Filter><Prefix></Prefix></Filter><Status>Enabled</Status>'
  [[ -n $1 ]] && r+="<Expiration><Days>$1</Days></Expiration>"
  [[ -n $2 ]] && r+="<NoncurrentVersionExpiration><NoncurrentDays>$2</NoncurrentDays></NoncurrentVersionExpiration>"
  r+='<AbortIncompleteMultipartUpload><DaysAfterInitiation>7</DaysAfterInitiation></AbortIncompleteMultipartUpload>'
  echo "$r</Rule></LifecycleConfiguration>"
}

# apply_bucket <spec>: create it and match the config. Sets BUCKET_DESC;
# returns 1 (after a warning) when part of it failed.
apply_bucket() {
  bucket_spec "$1" || { warn "buckets: $B_ERR."; return 1; }
  local b=$B_NAME k desc=() ok=0
  s3_req PUT "/$b"
  case $S3_CODE in
    200) ;;
    409)
      warn "Bucket $b belongs to another S3 user ($(s3_err_code)): left as it is."
      BUCKET_DESC="$b (not ours)"
      return 1 ;;
    *)
      warn "Could not create bucket $b: HTTP $S3_CODE $(s3_err_code) (see $LOG)."
      BUCKET_DESC="$b (failed)"
      return 1 ;;
  esac

  # Quota.
  k=$(bucket_state_key "$b" quota)
  if [[ -n $B_QUOTA || -n $B_OBJECTS ]]; then
    if admin_rgw quota set --quota-scope=bucket --bucket="$b" \
        --max-size="${B_QUOTA:--1}" --max-objects="${B_OBJECTS:--1}" >>"$LOG" 2>&1 &&
        admin_rgw quota enable --quota-scope=bucket --bucket="$b" >>"$LOG" 2>&1; then
      state_set "$k" 1
      [[ -n $B_QUOTA ]] && desc+=("quota $B_QUOTA_H")
      [[ -n $B_OBJECTS ]] && desc+=("max $B_OBJECTS objects")
    else
      warn "Could not set the quota of bucket $b (see $LOG)."; ok=1
    fi
  elif [[ $(state_get "$k") == 1 ]]; then
    if admin_rgw quota disable --quota-scope=bucket --bucket="$b" >>"$LOG" 2>&1; then
      state_set "$k" 0; desc+=("quota removed")
    else
      warn "Could not remove the quota of bucket $b (see $LOG)."; ok=1
    fi
  fi

  # Versioning: cannot be turned off once on, only suspended.
  k=$(bucket_state_key "$b" ver)
  if ((B_VER)) || [[ $(state_get "$k") == 1 ]]; then
    local st=Enabled
    ((B_VER)) || st=Suspended
    s3_req PUT "/$b?versioning" "<VersioningConfiguration><Status>$st</Status></VersioningConfiguration>"
    if [[ $S3_CODE == 200 ]]; then
      state_set "$k" "$B_VER"
      if ((B_VER)); then desc+=(versioning); else desc+=("versioning suspended"); fi
    else
      warn "Could not set versioning on bucket $b: HTTP $S3_CODE $(s3_err_code)."; ok=1
    fi
  fi

  # Lifecycle.
  k=$(bucket_state_key "$b" lc)
  if [[ -n $B_EXPIRE || -n $B_NONCUR ]]; then
    s3_req PUT "/$b?lifecycle" "$(lc_xml "$B_EXPIRE" "$B_NONCUR")"
    if [[ $S3_CODE == 200 ]]; then
      state_set "$k" 1
      [[ -n $B_EXPIRE ]] && desc+=("expire ${B_EXPIRE}d")
      [[ -n $B_NONCUR ]] && desc+=("old versions ${B_NONCUR}d")
    else
      warn "Could not set the lifecycle of bucket $b: HTTP $S3_CODE $(s3_err_code)."; ok=1
    fi
  elif [[ $(state_get "$k") == 1 ]]; then
    s3_req DELETE "/$b?lifecycle"
    if [[ $S3_CODE == 204 || $S3_CODE == 200 || $S3_CODE == 404 ]]; then
      state_set "$k" 0; desc+=("lifecycle removed")
    else
      warn "Could not remove the lifecycle of bucket $b: HTTP $S3_CODE $(s3_err_code)."; ok=1
    fi
  fi
  BUCKET_DESC=$b
  ((${#desc[@]})) && BUCKET_DESC+=" ($(IFS=,; echo "${desc[*]}" | sed 's/,/, /g'))"
  return "$ok"
}

# The s3_user's quota over all its buckets.
apply_s3_quota() {
  local u q
  u=$(state_get s3_user)
  S3Q_DESC=''
  if [[ -n $C_s3_quota ]]; then
    q=$(numfmt --from=iec "${C_s3_quota^^}")
    if admin_rgw quota set --quota-scope=user --uid="$u" --max-size="$q" --max-objects=-1 >>"$LOG" 2>&1 &&
        admin_rgw quota enable --quota-scope=user --uid="$u" >>"$LOG" 2>&1; then
      state_set s3_quota_set 1
      S3Q_DESC="user $u quota $C_s3_quota"
    else
      warn "Could not set the quota of S3 user $u (see $LOG)."
    fi
  elif [[ $(state_get s3_quota_set) == 1 ]]; then
    if admin_rgw quota disable --quota-scope=user --uid="$u" >>"$LOG" 2>&1; then
      state_set s3_quota_set 0
      S3Q_DESC="user $u quota removed"
    else
      warn "Could not remove the quota of S3 user $u (see $LOG)."
    fi
  fi
}

# The up step. Prints its summary.
setup_buckets() {
  local spec made=() n=0
  local specs=()
  mapfile -t specs < <(bucket_list)
  for spec in "${specs[@]}"; do
    BUCKET_DESC=''
    apply_bucket "$spec" || true
    [[ -n $BUCKET_DESC ]] && made+=("$BUCKET_DESC")
    n=$((n + 1))
  done
  apply_s3_quota
  [[ -n $S3Q_DESC ]] && made+=("$S3Q_DESC")
  BUCKETS_SUMMARY=$( ((${#made[@]})) && printf '%s; ' "${made[@]}" | sed 's/; $//')
  [[ -n $BUCKETS_SUMMARY ]] || BUCKETS_SUMMARY="nothing to change"
}

# ------------------------------------------------------- buckets command ---

# One line per bucket, tab separated: name owner objects bytes quota_bytes
# quota_objects versioning lifecycle; and "#user <uid> <quota_bytes>".
# Run in the monitor container (it has python3; the host may not).
BUCKET_TABLE_PY='
import json, subprocess, sys
def adm(*a):
    return json.loads(subprocess.check_output(("radosgw-admin",) + a, stderr=subprocess.DEVNULL) or b"null")
lc = {}
try:
    for e in adm("lc", "list") or []:
        p = e.get("bucket", "").split(":")
        if len(p) > 1: lc[p[1]] = e.get("status", "")
except Exception:
    pass
for d in adm("bucket", "stats") or []:
    u = d.get("usage", {}).get("rgw.main", {})
    q = d.get("bucket_quota", {})
    on = q.get("enabled")
    print("\t".join(str(x) for x in (d["bucket"], d.get("owner", ""), u.get("num_objects", 0), u.get("size", 0),
        q.get("max_size", -1) if on else -1, q.get("max_objects", -1) if on else -1,
        d.get("versioning", "off"), lc.get(d["bucket"], "-"))))
if len(sys.argv) > 1 and sys.argv[1]:
    try:
        q = adm("user", "info", "--uid", sys.argv[1]).get("user_quota", {})
        print("#user\t%s\t%s" % (sys.argv[1], q.get("max_size", -1) if q.get("enabled") else -1))
    except Exception:
        pass
'
bucket_table() { # [uid]
  local m
  m=$(running_mon)
  [[ -n $m ]] || DIE_CODE=$EX_DOWN die "No monitor is running." "$0 up"
  rt exec -i "$m" python3 -c "$BUCKET_TABLE_PY" "${1:-}" </dev/null
}

human_bytes() { if (($1 < 0)); then echo -; else numfmt --to=iec --suffix=B "$1"; fi; }

cmd_buckets() {
  local rows uid
  ((MULTI)) && multi_setup
  require_cluster
  uid=$(state_get s3_user)
  if ((MULTI)); then
    rows=$(mon_run bucket-table "$uid" </dev/null)
  else
    # Checked here: a die inside $(...) would also print "Command failed".
    [[ -n $(running_mon) ]] || DIE_CODE=$EX_DOWN die "No monitor is running." "$0 up"
    rows=$(bucket_table "$uid")
  fi
  local name owner objs bytes qb qo ver lc uq=-1
  if ((OPT_JSON)); then
    local first=1
    printf '{"buckets":['
    while IFS=$'\t' read -r name owner objs bytes qb qo ver lc; do
      [[ -n $name ]] || continue
      if [[ $name == '#user' ]]; then uq=$objs; continue; fi
      ((first)) || printf ','
      first=0
      printf '{"name":%s,"owner":%s,"objects":%s,"bytes":%s,"quota_bytes":%s,"quota_objects":%s,"versioning":%s,"lifecycle":%s}' \
        "$(json_str "$name")" "$(json_str "$owner")" "$objs" "$bytes" \
        "$( ((qb < 0)) && echo null || echo "$qb")" "$( ((qo < 0)) && echo null || echo "$qo")" \
        "$(json_str "$ver")" "$( [[ $lc == - ]] && echo null || json_str "$lc")"
    done <<<"$rows"
    printf '],"user":%s,"user_quota_bytes":%s}\n' "$(json_str_or_null "$uid")" "$( ((uq < 0)) && echo null || echo "$uq")"
    return
  fi
  {
    printf 'BUCKET\tOWNER\tOBJECTS\tSIZE\tQUOTA\tVERSIONING\tLIFECYCLE\n'
    while IFS=$'\t' read -r name owner objs bytes qb qo ver lc; do
      [[ -n $name ]] || continue
      if [[ $name == '#user' ]]; then uq=$objs; continue; fi
      local q=''
      ((qb >= 0)) && q=$(human_bytes "$qb")
      ((qo >= 0)) && q+="${q:+, }$qo objects"
      printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$name" "$owner" "$objs" "$(human_bytes "$bytes")" "${q:--}" "$ver" \
        "$( [[ $lc == - ]] && echo - || echo "on (${lc,,})")"
    done <<<"$rows"
  } | column -t -s $'\t'
  ((uq >= 0)) && printf '\nS3 user %s: quota %s over all its buckets\n' "$uid" "$(human_bytes "$uq")"
  return 0
}
