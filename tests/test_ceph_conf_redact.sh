#!/usr/bin/env bash
# Tests for the generated ceph.conf (write_ceph_conf) and for removing
# secrets from the bug bundle (redact_dir, used by 'collect').
#
#   bash tests/test_ceph_conf_redact.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

unset POOL_DOMAINS
# conf_with <profile> [setting=value...]: print the ceph.conf it writes.
conf_with() {
  local kv
  set_defaults
  PROFILE=$1 NODE='' FSID=test-fsid; shift
  C_public_network=127.0.0.1/32
  for kv in "$@"; do printf -v "${kv%%=*}" '%s' "${kv#*=}"; done
  DATA_DIR=$TMP/conf-$RANDOM
  mkdir -p "$DATA_DIR/etc"
  write_ceph_conf
  cat "$DATA_DIR/etc/ceph.conf"
}
has()    { if grep -qxF "$3" <<<"$2"; then pass "$1"; else fail "$1" "no line '$3' in:"$'\n'"$2"; fi; }
hasnt()  { if grep -qF "$3" <<<"$2"; then fail "$1" "$(grep -F "$3" <<<"$2")"; else pass "$1"; fi; }

# --- write_ceph_conf -------------------------------------------------------
c=$(conf_with dev C_mon=1 C_osd=1)
has   "fsid"                         "$c" "fsid = test-fsid"
has   "one MON"                      "$c" "mon_host = [v2:127.0.0.1:3300,v1:127.0.0.1:6789]"
has   "public network"               "$c" "public_network = 127.0.0.1/32"
has   "cephx everywhere"             "$c" "auth_client_required = cephx"
has   "one host: replicas over OSDs" "$c" "osd_crush_chooseleaf_type = 0"
has   "dev, 1 OSD: size 1"           "$c" "osd_pool_default_size = 1"
has   "size 1 allowed"               "$c" "mon_allow_pool_size_one = true"
has   "no redundancy warning off"    "$c" "mon_warn_on_pool_no_redundancy = false"
has   "pool delete allowed"          "$c" "mon_allow_pool_delete = true"
has   "dev MON_DISK_LOW at 10%"      "$c" "mon_data_avail_warn = 10"
has   "bluestore"                    "$c" "osd_objectstore = bluestore"
hasnt "no cluster network by default" "$c" "cluster_network"
hasnt "no memory target by default"  "$c" "osd_memory_target"

c=$(conf_with dev C_mon=3 C_osd=3)
has   "three MONs, ports in order"   "$c" "mon_host = [v2:127.0.0.1:3300,v1:127.0.0.1:6789],[v2:127.0.0.1:3301,v1:127.0.0.1:6790],[v2:127.0.0.1:3302,v1:127.0.0.1:6791]"
has   "dev, 3 OSDs: size 3"          "$c" "osd_pool_default_size = 3"
hasnt "size 3: no size-one setting"  "$c" "mon_allow_pool_size_one"

c=$(set_defaults; PROFILE=dev C_mon=1 FSID=f NODE='' C_public_network=x DATA_DIR=$TMP/kept
    mkdir -p "$DATA_DIR/etc" "$DATA_DIR/mon/ceph-b"; touch "$DATA_DIR/mon/ceph-b/done"
    write_ceph_conf; cat "$DATA_DIR/etc/ceph.conf")
has   "existing MONs stay in mon_host" "$c" "mon_host = [v2:127.0.0.1:3300,v1:127.0.0.1:6789],[v2:127.0.0.1:3301,v1:127.0.0.1:6790]"

c=$(conf_with benchmark C_osd=2)
has   "benchmark follows OSDs"       "$c" "osd_pool_default_size = 2"
hasnt "benchmark keeps PG limits"    "$c" "mon_max_pg_per_osd"
hasnt "benchmark keeps MON_DISK_LOW" "$c" "mon_data_avail_warn"

c=$(conf_with production C_osd=3 C_pool_size=3)
hasnt "production: Ceph's size 3 is not written" "$c" "osd_pool_default_size"
hasnt "production: no pool delete"   "$c" "mon_allow_pool_delete"
c=$(conf_with production C_osd=3 C_pool_size=2)
has   "production: a chosen size is written" "$c" "osd_pool_default_size = 2"

c=$(conf_with dev "C_ceph_options=osd_op_num_shards=8, ,bluestore_cache_autotune=false" \
               C_cluster_network=10.1.0.0/24 C_osd_memory_target=2G)
has   "ceph_options become lines"    "$c" "osd_op_num_shards = 8"
has   "every ceph_option"            "$c" "bluestore_cache_autotune = false"
has   "cluster network"              "$c" "cluster_network = 10.1.0.0/24"
has   "memory target in bytes"       "$c" "osd_memory_target = 2147483648"

c=$(conf_with dev NODE=node2 "C_node_mon_map=node1=[v2:10.0.0.1:3300,v1:10.0.0.1:6789];node3=[v2:10.0.0.3:3300,v1:10.0.0.3:6789]" C_osd=3)
has   "node: mon_host from the map"  "$c" "mon_host = [v2:10.0.0.1:3300,v1:10.0.0.1:6789],[v2:10.0.0.3:3300,v1:10.0.0.3:6789]"
hasnt "node: replicas over hosts"    "$c" "osd_crush_chooseleaf_type"

# --- redact_dir ------------------------------------------------------------
running_mon() { :; }   # no cluster: known secrets come from files only
D=$TMP/bundle
KEY=AQBzVxxlAAAAABAAq0F7mXKNgR1xHVvZ9Jkq5w==
mkdir -p "$D/etc" "$TMP/data"
DATA_DIR=$TMP/data STATE_FILE=$TMP/data/state
printf '[client.admin]\n\tkey = %s\n' "$KEY" >"$TMP/data/client.admin.keyring"
printf 's3_access_key=%s\ns3_secret_key=%s\n' ACCESSKEY1234567890AB 'Secret+Key/0123456789abcdefghijklmn' >"$STATE_FILE"
cat >"$D/log.txt" <<LOG
mon started with $KEY inline
s3 user ACCESSKEY1234567890AB ready
secret is Secret+Key/0123456789abcdefghijklmn here
{"access_key": "short", "secret_key": "also-short"}
radosgw-admin --access-key=AK --secret=SK user create
cephx_secret: AQDabcdefghijklmnopqrstuvwxyz0123==
key = AQDzzzzzzzzzzzzzzzzzzzzzzzzzzzzz==
the word key in plain text stays
fsid = 6c9e8f12-0000-4c4b-9e4e-0123456789ab
LOG
cp "$D/log.txt" "$D/etc/nested.txt"
unset KNOWN_SECRETS_DONE
redact_dir "$D"
r=$(cat "$D/log.txt")
hasnt "keyring key removed"          "$r" "$KEY"
hasnt "S3 access key removed"        "$r" "ACCESSKEY1234567890AB"
has   "S3 secret with / and + removed" "$r" "secret is <redacted> here"
has   "known keys become <redacted>" "$r" "mon started with <redacted> inline"
has   "JSON keys redacted"           "$r" '{"access_key": "<redacted>", "secret_key": "<redacted>"}'
has   "command-line keys redacted"   "$r" "radosgw-admin --access-key=<redacted> --secret=<redacted> user create"
has   "cephx_secret redacted"        "$r" "cephx_secret: <redacted>"
has   "key = ... redacted"           "$r" "key = <redacted>"
has   "plain text stays"             "$r" "the word key in plain text stays"
has   "fsid is not a secret"         "$r" "fsid = 6c9e8f12-0000-4c4b-9e4e-0123456789ab"
eq    "files in subfolders too"      "$r" "$(cat "$D/etc/nested.txt")"

finish
