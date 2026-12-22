#!/usr/bin/env bash
# Tests for S3 buckets from the config (lib/buckets.sh): bucket entries,
# the pre-flight check, the lifecycle XML, signed S3 requests, quotas,
# what up changes and undoes, and the buckets command's table and JSON.
# S3, radosgw-admin and containers are faked.
#
#   bash tests/test_buckets.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

LOG=/dev/null
fresh() {
  set_defaults
  PROFILE=dev NODE='' MULTI=0 C_host_ip=192.168.1.10 C_rgw=1 TOT_RGW=0 OPT_JSON=0
  DATA_DIR=$TMP/data-$RANDOM STATE_FILE=$DATA_DIR/state
  mkdir -p "$DATA_DIR"
}

# --- bucket_spec -----------------------------------------------------------
spec() { if bucket_spec "$1"; then echo "$B_NAME|$B_QUOTA|$B_QUOTA_H|$B_OBJECTS|$B_EXPIRE|$B_NONCUR|$B_VER"; else echo "ERR: $B_ERR"; fi; }
eq "name only"            "models||||||0"                     "$(spec models)"
eq "quota"                "models|53687091200|50G||||0"       "$(spec models:quota=50G)"
eq "lower-case quota"     "m10|524288000|500m||||0"           "$(spec m10:quota=500m)"
eq "objects"              "logs|||1000|||0"                   "$(spec logs:objects=1000)"
eq "expire"               "logs||||7||0"                      "$(spec logs:expire=7)"
eq "versioning"           "docs||||||1"                       "$(spec docs:versioning)"
eq "versioning and noncurrent" "docs|||||30|1"                "$(spec docs:versioning:noncurrent=30)"
eq "everything"           "all.b-1|1073741824|1G|5|2|3|1"     "$(spec all.b-1:quota=1G:objects=5:expire=2:versioning:noncurrent=3)"
eq "options in any order" "docs|||||30|1"                     "$(spec docs:noncurrent=30:versioning)"
for n in ab Ab -ab ab- a..b 192.168.1.1 a_b "$(printf 'a%.0s' {1..64})" ''; do
  [[ $(spec "$n") == "ERR: '$n' is not a valid bucket name"* ]] && pass "bad bucket name '${n:0:20}'" || fail "bad bucket name '$n'" "$(spec "$n")"
done
for n in abc a.b.c 1-2 "$(printf 'a%.0s' {1..63})" 192.168.1.x; do
  [[ $(spec "$n") != ERR* ]] && pass "good bucket name '${n:0:20}'" || fail "good bucket name '$n'" "$(spec "$n")"
done
eq "quota not a size"      "ERR: quota 'lots' is not a size (e.g. 50G, 500M)"    "$(spec b1b:quota=lots)"
eq "quota of 0"            "ERR: quota '0' is not a size (e.g. 50G, 500M)"       "$(spec b1b:quota=0)"
eq "objects not a number"  "ERR: objects 'many' is not a number above 0"         "$(spec b1b:objects=many)"
eq "objects of 0"          "ERR: objects '0' is not a number above 0"            "$(spec b1b:objects=0)"
eq "expire of 0"           "ERR: expire '0' is not a number of days above 0"     "$(spec b1b:expire=0)"
eq "expire in hours"       "ERR: expire '1h' is not a number of days above 0"    "$(spec b1b:expire=1h)"
eq "noncurrent of 0"       "ERR: noncurrent '0' is not a number of days above 0" "$(spec b1b:versioning:noncurrent=0)"
eq "noncurrent needs versioning" "ERR: noncurrent=DAYS removes old versions: it needs versioning too" "$(spec b1b:noncurrent=3)"
eq "unknown option"        "ERR: unknown option 'public' (quota=SIZE, objects=N, expire=DAYS, versioning, noncurrent=DAYS)" "$(spec b1b:public)"

fresh; C_buckets='models:quota=50G, , logs:expire=7'
eq "bucket_list" $'models:quota=50G\nlogs:expire=7' "$(bucket_list)"

# --- check_bucket_inputs ---------------------------------------------------
chk_b() { # <name> <exit code or 0> <pattern> <setting=value...>
  local n=$1 code=$2 pat=$3 kv; shift 3
  fresh
  for kv in "$@"; do printf -v "${kv%%=*}" '%s' "${kv#*=}"; done
  if [[ $code == 0 ]]; then lives "$n" check_bucket_inputs
  else dies "$n" "$code" "$pat" check_bucket_inputs; fi
}
chk_b "nothing set"                  0 ""
chk_b "buckets with an RGW"          0 ""  "C_buckets=models:quota=50G, logs:expire=7"
chk_b "buckets need an RGW"          2 "buckets and s3_quota need S3: set RGW=1 or more." C_buckets=models C_rgw=0
chk_b "s3_quota needs an RGW"        2 "need S3"  C_s3_quota=10G C_rgw=0
chk_b "hosts: RGWs over all hosts"   0 ""  C_buckets=models C_rgw=0 MULTI=1 TOT_RGW=2
chk_b "hosts: no RGW anywhere"       2 "set RGW=1 or more (rgw= in per_host)." C_buckets=models MULTI=1 TOT_RGW=0
chk_b "a bad bucket"                 2 "buckets: quota 'x' is not a size (e.g. 50G, 500M)." "C_buckets=models:quota=x"
chk_b "a bucket twice"               2 "buckets: 'models' is listed twice." "C_buckets=models, logs, models:quota=1G"
chk_b "s3_quota"                     0 ""  C_s3_quota=100g
chk_b "s3_quota not a size"          2 "s3_quota 'big' is not a size." C_s3_quota=big
chk_b "lifecycle_day"                0 ""  C_lifecycle_day=60
chk_b "lifecycle_day not a number"   2 "lifecycle_day must be a number of seconds (got '1m')." C_lifecycle_day=1m
chk_b "lifecycle_day of 0"           2 "lifecycle_day must be a number" C_lifecycle_day=0
chk_b "lifecycle_day not in production" 2 "lifecycle_day is for testing" C_lifecycle_day=60 PROFILE=production
chk_b "a node leaves buckets to the controller" 0 "" "C_buckets=bad:quota=x" C_rgw=0 NODE=node1

# --- bucket_setup_wanted, bucket_state_key ---------------------------------
fresh;                    no "nothing to do"            bucket_setup_wanted
C_buckets=models;         ok "buckets to make"          bucket_setup_wanted
fresh; C_s3_quota=1G;     ok "a user quota to set"      bucket_setup_wanted
fresh; state_set s3_quota_set 1
ok "a user quota to remove" bucket_setup_wanted
eq "state key"            bkt_my_logs_v2_quota "$(bucket_state_key my.logs-v2 quota)"

# --- lc_xml ----------------------------------------------------------------
x=$(lc_xml 7 '')
[[ $x == *"<Expiration><Days>7</Days></Expiration>"* && $x != *Noncurrent* ]] && pass "lifecycle: expire" || fail "lifecycle: expire" "$x"
x=$(lc_xml '' 30)
[[ $x == *"<NoncurrentVersionExpiration><NoncurrentDays>30</NoncurrentDays></NoncurrentVersionExpiration>"* && $x != *"<Expiration>"* ]] &&
  pass "lifecycle: old versions" || fail "lifecycle: old versions" "$x"
x=$(lc_xml 7 30)
[[ $x == *"<AbortIncompleteMultipartUpload><DaysAfterInitiation>7</DaysAfterInitiation>"* && $x == *"<ID>localceph</ID>"* && $x == *"<Status>Enabled</Status>"* ]] &&
  pass "lifecycle: id, enabled, stale uploads cleaned" || fail "lifecycle: id, enabled, stale uploads cleaned" "$x"
if command -v python3 >/dev/null; then
  python3 -c 'import sys, xml.dom.minidom as m; m.parseString(sys.argv[1])' "$x" 2>/dev/null &&
    pass "lifecycle XML is well formed" || fail "lifecycle XML is well formed" "$x"
fi

# --- s3_url ----------------------------------------------------------------
container_state() { echo absent; }
fresh
eq "S3 url: first RGW" "http://192.168.1.10:8080" "$(s3_url)"
C_rgw_tls=true
eq "S3 url over TLS"   "https://192.168.1.10:8080" "$(s3_url)"
C_rgw_lb=true; container_state() { echo running; }
eq "S3 url: the balancer" "https://192.168.1.10:7480" "$(s3_url)"
fresh; MULTI=1 HOST_NAMES=(a b) HOST_ADDRS=(10.0.0.1 10.0.0.2); declare -A HN_RGW=([a]=0 [b]=2)
eq "S3 url: first RGW of the hosts" "http://10.0.0.2:8080" "$(s3_url)"
container_state() { echo absent; }

# --- s3_req: signed, keys never on the command line ------------------------
fresh
state_set s3_access_key AKIDEXAMPLE123
state_set s3_secret_key 'sEcReT/k+y'
curl() {
  local a cfg='' out=''
  printf '%s\n' "$@" >"$TMP/curl.args"
  while (($#)); do
    case $1 in -K) cfg=$2; shift ;; -o) out=$2; shift ;; esac
    shift
  done
  cat "$cfg" >"$TMP/curl.cfg"
  printf '<Error><Code>BucketAlreadyExists</Code></Error>' >"$out"
  printf 409
}
s3_req PUT /models '<x/>'
eq "S3 status" 409 "$S3_CODE"
eq "S3 body"   "<Error><Code>BucketAlreadyExists</Code></Error>" "$S3_BODY"
eq "S3 error code" BucketAlreadyExists "$(s3_err_code)"
args=$(cat "$TMP/curl.args")
[[ $args != *AKIDEXAMPLE123* && $args != *sEcReT* ]] && pass "keys are not on curl's command line" || fail "keys are not on curl's command line" "$args"
eq "keys in curl's config file" 'user = "AKIDEXAMPLE123:sEcReT/k+y"' "$(cat "$TMP/curl.cfg")"
grep -qx -- '--aws-sigv4' <<<"$args" && grep -qx 'aws:amz:default:s3' <<<"$args" && pass "request is signed (SigV4)" || fail "request is signed (SigV4)" "$args"
grep -qx 'http://192.168.1.10:8080/models' <<<"$args" && pass "request URL" || fail "request URL" "$args"
grep -qx -- '--data-binary' <<<"$args" && pass "body sent as is" || fail "body sent as is" "$args"
eq "no temporary files left" "" "$(find "$DATA_DIR" -name '.s3*')"
curl() { return 7; }
s3_req GET /
eq "no answer is 000" 000 "$S3_CODE"
unset -f curl

# --- quota_ops -------------------------------------------------------------
RGWA=$TMP/rgwadmin
rgwadmin_cmd() { echo "$*" >>"$RGWA"; [[ " $* " != *" --bucket=broken "* ]]; }
: >"$RGWA"
eq "quota ops report each op" $'bucket|models ok\nuser|localceph ok\nbucket|old ok\nbucket|broken fail' \
  "$(quota_ops 'bucket|models|53687091200|-1' 'user|localceph|1073741824|-1' 'bucket|old|off' 'bucket|broken|5|-1')"
eq "radosgw-admin calls" "$(printf '%s\n' \
  'quota set --quota-scope=bucket --bucket=models --max-size=53687091200 --max-objects=-1' \
  'quota enable --quota-scope=bucket --bucket=models' \
  'quota set --quota-scope=user --uid=localceph --max-size=1073741824 --max-objects=-1' \
  'quota enable --quota-scope=user --uid=localceph' \
  'quota disable --quota-scope=bucket --bucket=old' \
  'quota set --quota-scope=bucket --bucket=broken --max-size=5 --max-objects=-1')" "$(cat "$RGWA")"

# --- setup_buckets: what up changes, and undoes ----------------------------
S3LOG=$TMP/s3log
declare -A S3_ANSWER=()
s3_req() { # fake: status from S3_ANSWER["METHOD path"], else 200
  echo "$1 $2${3:+ $3}" >>"$S3LOG"
  S3_CODE=${S3_ANSWER["$1 $2"]:-200}
  S3_BODY="<Error><Code>Fake$S3_CODE</Code></Error>"
}
WARNS=$TMP/warns
warn() { echo "$*" >>"$WARNS"; }
setup() { : >"$S3LOG"; : >"$WARNS"; : >"$RGWA"; setup_buckets; }
s3log() { cat "$S3LOG"; }

fresh; state_set s3_user localceph
C_buckets='models:quota=50G:objects=1000, logs:expire=7, docs:versioning:noncurrent=30, plain'
C_s3_quota=100G
setup
eq "S3 requests" "$(printf '%s\n' \
  'PUT /models' \
  'PUT /logs' "PUT /logs?lifecycle $(lc_xml 7 '')" \
  'PUT /docs' 'PUT /docs?versioning <VersioningConfiguration><Status>Enabled</Status></VersioningConfiguration>' \
  "PUT /docs?lifecycle $(lc_xml '' 30)" \
  'PUT /plain')" "$(s3log)"
eq "quotas in one batch" "$(printf '%s\n' \
  'quota set --quota-scope=bucket --bucket=models --max-size=53687091200 --max-objects=1000' \
  'quota enable --quota-scope=bucket --bucket=models' \
  'quota set --quota-scope=user --uid=localceph --max-size=107374182400 --max-objects=-1' \
  'quota enable --quota-scope=user --uid=localceph')" "$(cat "$RGWA")"
eq "summary" "models (quota 50G, max 1000 objects); logs (expire 7d); docs (versioning, old versions 30d); plain; user localceph quota 100G" "$BUCKETS_SUMMARY"
eq "no warnings" "" "$(cat "$WARNS")"
eq "what it set is recorded" "1 1 1 1 1" \
  "$(state_get bkt_models_quota) $(state_get bkt_logs_lc) $(state_get bkt_docs_ver) $(state_get bkt_docs_lc) $(state_get s3_quota_set)"

# Remove everything from the config: up undoes only what it set.
C_buckets='models, logs, docs, plain' C_s3_quota=''
setup
eq "undo: S3 requests" "$(printf '%s\n' \
  'PUT /models' \
  'PUT /logs' 'DELETE /logs?lifecycle' \
  'PUT /docs' 'PUT /docs?versioning <VersioningConfiguration><Status>Suspended</Status></VersioningConfiguration>' 'DELETE /docs?lifecycle' \
  'PUT /plain')" "$(s3log)"
eq "undo: quotas off" $'quota disable --quota-scope=bucket --bucket=models\nquota disable --quota-scope=user --uid=localceph' "$(cat "$RGWA")"
eq "undo: summary" "models (quota removed); logs (lifecycle removed); docs (versioning suspended, lifecycle removed); plain; user localceph quota removed" "$BUCKETS_SUMMARY"
eq "undo: recorded" "0 0 0 0 0" \
  "$(state_get bkt_models_quota) $(state_get bkt_logs_lc) $(state_get bkt_docs_ver) $(state_get bkt_docs_lc) $(state_get s3_quota_set)"

# Once more: nothing left to undo.
setup
eq "again: buckets only" $'PUT /models\nPUT /logs\nPUT /docs\nPUT /plain' "$(s3log)"
eq "again: no quota calls" "" "$(cat "$RGWA")"
eq "again: summary" "models; logs; docs; plain" "$BUCKETS_SUMMARY"

fresh; state_set s3_user localceph
setup
eq "nothing configured" "nothing to change" "$BUCKETS_SUMMARY"

# Failures: warn, keep going, record nothing.
fresh; state_set s3_user localceph
C_buckets='theirs:quota=1G, broken:expire=3, nolc:expire=3, ok1:versioning, bad:quota=x'
S3_ANSWER=(["PUT /theirs"]=409 ["PUT /broken"]=500 ["PUT /nolc?lifecycle"]=400 ["PUT /ok1?versioning"]=403)
setup
eq "failures: warnings" "$(printf '%s\n' \
  'Bucket theirs belongs to another S3 user (Fake409): left as it is.' \
  'Could not create bucket broken: HTTP 500 Fake500 (see /dev/null).' \
  'Could not set the lifecycle of bucket nolc: HTTP 400 Fake400.' \
  'Could not set versioning on bucket ok1: HTTP 403 Fake403.' \
  "buckets: quota 'x' is not a size (e.g. 50G, 500M).")" "$(cat "$WARNS")"
eq "failures: no quota for a bucket that is not ours" "" "$(cat "$RGWA")"
eq "failures: summary" "theirs (not ours); broken (failed); nolc; ok1" "$BUCKETS_SUMMARY"
eq "failures: nothing recorded" "  " "$(state_get bkt_nolc_lc) $(state_get bkt_ok1_ver) $(state_get bkt_theirs_quota)"
S3_ANSWER=()

fresh; state_set s3_user localceph; C_buckets='models:quota=1G'
rgwadmin_cmd() { return 1; }
setup
eq "quota that fails: warned" "Could not change the quota of bucket models (see /dev/null)." "$(cat "$WARNS")"
eq "quota that fails: not recorded" "" "$(state_get bkt_models_quota)"
eq "quota that fails: summary" "models" "$BUCKETS_SUMMARY"

fresh; state_set s3_user localceph; C_buckets='models:quota=1G' C_s3_quota=2G MULTI=1
mon_run() { echo "mon_run $*" >>"$RGWA"; printf '%s\n' 'bucket|models ok' 'user|localceph ok'; }
lb_endpoint() { echo http://10.0.0.1:7480; }
setup
eq "hosts: quotas through the MON host" "mon_run quotas bucket|models|1073741824|-1 user|localceph|2147483648|-1" "$(cat "$RGWA")"
eq "hosts: summary" "models (quota 1G); user localceph quota 2G" "$BUCKETS_SUMMARY"

# --- human_bytes -----------------------------------------------------------
eq "no limit"  -     "$(human_bytes -1)"
eq "zero"      0     "$(human_bytes 0)"
eq "1K"        1.0K  "$(human_bytes 1024)"
eq "50G"       50G   "$(human_bytes 53687091200)"

# --- cmd_buckets: table and JSON -------------------------------------------
running_mon() { echo localceph-mon-a; }
TAB=$'\t'
bucket_table() {
  printf '%s\n' \
    "models${TAB}localceph${TAB}12${TAB}1048576${TAB}53687091200${TAB}-1${TAB}off${TAB}-" \
    "docs${TAB}localceph${TAB}3${TAB}0${TAB}-1${TAB}1000${TAB}enabled${TAB}expire 7d, old versions 30d" \
    "say\"hi${TAB}other${TAB}0${TAB}0${TAB}-1${TAB}-1${TAB}off${TAB}-" \
    "#user${TAB}localceph${TAB}107374182400"
}
fresh; MULTI=0; state_set s3_user localceph
OPT_JSON=1
j=$(cmd_buckets)
if command -v python3 >/dev/null; then
  python3 - "$j" <<'PY' && pass "buckets --json" || fail "buckets --json" "$j"
import json, sys
d = json.loads(sys.argv[1])
assert d["user"] == "localceph" and d["user_quota_bytes"] == 107374182400, d
b = {x["name"]: x for x in d["buckets"]}
assert list(b) == ["models", "docs", 'say"hi'], b
m = b["models"]
assert (m["objects"], m["bytes"], m["quota_bytes"], m["quota_objects"], m["versioning"], m["lifecycle"]) == (12, 1048576, 53687091200, None, "off", None), m
assert b["docs"]["quota_objects"] == 1000 and b["docs"]["quota_bytes"] is None, b["docs"]
assert b["docs"]["lifecycle"] == "expire 7d, old versions 30d", b["docs"]
PY
fi
OPT_JSON=0
t=$(cmd_buckets)
[[ $(head -n 1 <<<"$t") == BUCKET*OWNER*OBJECTS*SIZE*QUOTA*VERSIONING*LIFECYCLE ]] && pass "table header" || fail "table header" "$t"
grep -qE '^models +localceph +12 +1.0M +50G +off +-$' <<<"$t" && pass "table: size quota" || fail "table: size quota" "$t"
grep -qE '^docs +localceph +3 +0 +1000 objects +enabled +expire 7d, old versions 30d$' <<<"$t" && pass "table: object quota and lifecycle" || fail "table: object quota and lifecycle" "$t"
[[ $t == *"S3 user localceph: quota 100G over all its buckets" ]] && pass "table: user quota" || fail "table: user quota" "$t"
[[ $t != *"#user"* ]] && pass "table: no #user row" || fail "table: no #user row" "$t"
bucket_table() { :; }
OPT_JSON=1
eq "no buckets: JSON" '{"buckets":[],"user":"localceph","user_quota_bytes":null}' "$(cmd_buckets)"
OPT_JSON=0
eq "no buckets: header only" BUCKET "$(cmd_buckets | awk '{print $1}')"
rm -f "$STATE_FILE"
dies "no cluster"            6 "No cluster found" cmd_buckets
state_set s3_user localceph; running_mon() { :; }
dies "no monitor running"    6 "No monitor is running" cmd_buckets

# --- the bucket table script, against a fake radosgw-admin -----------------
if command -v python3 >/dev/null; then
  bin=$TMP/bin; mkdir -p "$bin"
  cat >"$bin/radosgw-admin" <<'FAKE'
#!/usr/bin/env bash
case "$*" in
  "bucket stats") cat <<'J'
[{"bucket": "models", "owner": "localceph", "usage": {"rgw.main": {"num_objects": 12, "size": 1048576}},
  "bucket_quota": {"enabled": true, "max_size": 53687091200, "max_objects": -1}, "versioning": "off"},
 {"bucket": "docs", "owner": "localceph", "usage": {},
  "bucket_quota": {"enabled": false, "max_size": 5, "max_objects": 5}, "versioning": "enabled"},
 {"bucket": "odd", "owner": "localceph", "usage": {}, "bucket_quota": {}}]
J
  ;;
  "lc get --bucket models") exit 254 ;;
  "lc get --bucket docs") cat <<'J'
{"rule_map": [{"id": "localceph", "rule": {"id": "localceph", "status": "Enabled",
  "expiration": {"days": "7"}, "noncur_expiration": {"days": "30"}}},
 {"id": "off", "rule": {"id": "off", "status": "Disabled", "expiration": {"days": "1"}}}]}
J
  ;;
  "lc get --bucket odd") echo 'not json' ;;
  "user info --uid localceph") echo '{"user_quota": {"enabled": true, "max_size": 107374182400}}' ;;
  *) exit 1 ;;
esac
FAKE
  chmod +x "$bin/radosgw-admin"
  rows=$(PATH=$bin:$PATH python3 -c "$BUCKET_TABLE_PY" localceph)
  eq "bucket table rows" "$(printf '%s\n' \
    "models${TAB}localceph${TAB}12${TAB}1048576${TAB}53687091200${TAB}-1${TAB}off${TAB}-" \
    "docs${TAB}localceph${TAB}0${TAB}0${TAB}-1${TAB}-1${TAB}enabled${TAB}expire 7d, old versions 30d" \
    "odd${TAB}localceph${TAB}0${TAB}0${TAB}-1${TAB}-1${TAB}off${TAB}?" \
    "#user${TAB}localceph${TAB}107374182400")" "$rows"
  rows=$(PATH=$bin:$PATH python3 -c "$BUCKET_TABLE_PY" '')
  [[ $rows != *"#user"* ]] && pass "bucket table without a user" || fail "bucket table without a user" "$rows"
else
  echo "skip bucket table script tests: no python3"
fi

finish
