#!/usr/bin/env bash
# Tests for S3 over TLS and the S3 balancer (lib/rgw-lb.sh): settings,
# the RGW frontend, certificates (made with openssl, when it is there),
# the HAProxy config, the balanced address, and where the balancer runs.
# Containers and other hosts are faked.
#
#   bash tests/test_rgw_lb.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

LOG=/dev/null
fresh() {
  set_defaults
  PROFILE=dev NODE='' MULTI=0 C_host_ip=192.168.1.10 C_rgw_port=8080
  DATA_DIR=$TMP/data-$RANDOM STATE_FILE=$DATA_DIR/state
  mkdir -p "$DATA_DIR/etc"
}

# --- switches --------------------------------------------------------------
fresh
no  "TLS off by default"      rgw_tls_on
no  "balancer off by default" rgw_lb_on
eq  "http by default"         http  "$(rgw_scheme)"
C_rgw_tls=yes
ok  "rgw_tls = yes"           rgw_tls_on
eq  "https with TLS"          https "$(rgw_scheme)"

# --- check_rgw_tls_inputs --------------------------------------------------
chk_tls() { # <name> <exit code or 0> <pattern> <setting=value...>
  local n=$1 code=$2 pat=$3 kv; shift 3
  fresh
  for kv in "$@"; do printf -v "${kv%%=*}" '%s' "${kv#*=}"; done
  if [[ $code == 0 ]]; then lives "$n" check_rgw_tls_inputs
  else dies "$n" "$code" "$pat" check_rgw_tls_inputs; fi
}
touch "$TMP/c.pem" "$TMP/k.pem"
chk_tls "defaults pass"               0 ""
chk_tls "TLS and balancer on"         0 ""  C_rgw_tls=true C_rgw_lb=on
chk_tls "rgw_tls not a boolean"       2 "rgw_tls must be true or false (got 'maybe')" C_rgw_tls=maybe
chk_tls "rgw_lb not a boolean"        2 "rgw_lb must be true or false (got '2')" C_rgw_lb=2
chk_tls "rgw_lb_port not a number"    2 "rgw_lb_port must be a port number (got 'x')" C_rgw_lb_port=x
chk_tls "rgw_lb_port 0"               2 "rgw_lb_port must be a port number" C_rgw_lb_port=0
chk_tls "rgw_lb_port above 65535"     2 "rgw_lb_port must be a port number" C_rgw_lb_port=70000
chk_tls "rgw_lb_port among RGW ports" 2 "rgw_lb_port (8081) is in the RGW port range (8080 and up)" C_rgw_lb=true C_rgw_lb_port=8081
chk_tls "last RGW port (+99) is taken" 2 "is in the RGW port range" C_rgw_lb=true C_rgw_lb_port=8179
chk_tls "RGW port range ends at +99"  0 ""  C_rgw_lb=true C_rgw_lb_port=8180
chk_tls "port in range, balancer off" 0 ""  C_rgw_lb=false C_rgw_lb_port=8081
chk_tls "cert without key"            2 "rgw_tls_cert and rgw_tls_key go together" "C_rgw_tls_cert=$TMP/c.pem"
chk_tls "key without cert"            2 "go together" "C_rgw_tls_key=$TMP/k.pem"
chk_tls "both files"                  0 ""  C_rgw_tls=true "C_rgw_tls_cert=$TMP/c.pem" "C_rgw_tls_key=$TMP/k.pem"
chk_tls "missing cert file"           2 "rgw_tls_cert: cannot read $TMP/none.pem" C_rgw_tls=true "C_rgw_tls_cert=$TMP/none.pem" "C_rgw_tls_key=$TMP/k.pem"
chk_tls "missing key file"            2 "rgw_tls_key: cannot read" C_rgw_tls=true "C_rgw_tls_cert=$TMP/c.pem" "C_rgw_tls_key=$TMP/none.pem"
chk_tls "files unchecked with TLS off" 0 "" C_rgw_tls=false "C_rgw_tls_cert=$TMP/none.pem" "C_rgw_tls_key=$TMP/none.pem"
chk_tls "a node leaves files to the controller" 0 "" C_rgw_tls=true NODE=node1 "C_rgw_tls_cert=$TMP/none.pem" "C_rgw_tls_key=$TMP/none.pem"

# --- rgw_frontend ----------------------------------------------------------
fresh
eq "plain frontend"         "endpoint=192.168.1.10:8080" "$(rgw_frontend 0)"
eq "second RGW's port"      "endpoint=192.168.1.10:8082" "$(rgw_frontend 2)"
C_rgw_bind=0.0.0.0
eq "bound to every address" "endpoint=0.0.0.0:8081"      "$(rgw_frontend 1)"
C_rgw_tls=true
eq "TLS frontend" "ssl_endpoint=0.0.0.0:8080 ssl_certificate=/etc/ceph/rgw.crt ssl_private_key=/etc/ceph/rgw.key" "$(rgw_frontend 0)"

# --- certificate names -----------------------------------------------------
fresh
eq "SANs: localhost and the addresses" "DNS:localhost,IP:127.0.0.1,IP:192.168.1.10" "$(rgw_cert_sans 192.168.1.10)"
eq "SANs: no 0.0.0.0, no blanks, no repeats" "DNS:localhost,IP:127.0.0.1,IP:10.0.0.1" "$(rgw_cert_sans 0.0.0.0 '' 10.0.0.1 127.0.0.1 10.0.0.1)"
C_rgw_dns_name=s3.test
eq "SANs: rgw_dns_name and its buckets" "DNS:localhost,IP:127.0.0.1,DNS:s3.test,DNS:*.s3.test,IP:10.0.0.1" "$(rgw_cert_sans 10.0.0.1)"
fresh
eq "cert addresses: host ip" $'192.168.1.10\n192.168.1.10' "$(rgw_cert_addrs)"
C_rgw_bind=10.9.9.9
eq "cert addresses: bound address" $'192.168.1.10\n10.9.9.9' "$(rgw_cert_addrs)"

# --- certificates, made for real -------------------------------------------
if command -v openssl >/dev/null; then
  fresh; C_rgw_tls=true
  state_set fsid 0123456789abcdef
  ensure_rgw_tls 192.168.1.10
  d=$DATA_DIR/tls
  [[ -f $d/ca.crt && -f $d/rgw.crt && -f $d/rgw.key ]] && pass "made a CA and a certificate" || fail "made a CA and a certificate" "$(ls "$d")"
  if openssl verify -CAfile "$d/ca.crt" "$d/rgw.crt" >/dev/null 2>&1; then pass "certificate is signed by the CA"
  else fail "certificate is signed by the CA" "$(openssl verify -CAfile "$d/ca.crt" "$d/rgw.crt" 2>&1)"; fi
  sans=$(openssl x509 -noout -ext subjectAltName -in "$d/rgw.crt" 2>/dev/null | tail -n 1)
  [[ $sans == *"DNS:localhost"* && $sans == *"IP Address:192.168.1.10"* && $sans == *"IP Address:127.0.0.1"* ]] &&
    pass "certificate names the address" || fail "certificate names the address" "$sans"
  [[ $(openssl x509 -noout -subject -in "$d/ca.crt") == *"localceph S3 CA 01234567"* ]] &&
    pass "CA named after the fsid" || fail "CA named after the fsid" "$(openssl x509 -noout -subject -in "$d/ca.crt")"
  eq "key is private" 600 "$(stat -c %a "$d/rgw.key")"
  eq "tls folder is private" 700 "$(stat -c %a "$d")"
  cmp -s "$d/rgw.crt" "$DATA_DIR/etc/rgw.crt" && pass "RGWs get the certificate" || fail "RGWs get the certificate"
  cmp -s "$d/ca.crt" "$DATA_DIR/etc/rgw-ca.crt" && pass "clients get the CA" || fail "clients get the CA"
  eq "installed key is private" 600 "$(stat -c %a "$DATA_DIR/etc/rgw.key")"
  eq "first install counts as a change" 1 "$RGW_CERT_CHANGED"
  ok "key belongs to the certificate" rgw_cert_pair_ok "$d/rgw.crt" "$d/rgw.key"
  eq "rgw_ca_file" "$DATA_DIR/etc/rgw-ca.crt" "$(rgw_ca_file)"

  ca=$(cat "$d/ca.crt") crt=$(cat "$d/rgw.crt")
  ensure_rgw_tls 192.168.1.10
  eq "same addresses: nothing changes" 0 "$RGW_CERT_CHANGED"
  eq "same addresses: same certificate" "$crt" "$(cat "$d/rgw.crt")"
  ensure_rgw_tls 192.168.1.10 192.168.1.11
  eq "new address: new certificate" 1 "$RGW_CERT_CHANGED"
  eq "new address: the CA is kept" "$ca" "$(cat "$d/ca.crt")"
  openssl verify -CAfile "$d/ca.crt" "$d/rgw.crt" >/dev/null 2>&1 && pass "new certificate, same CA" || fail "new certificate, same CA"

  # Your own certificate.
  own=$TMP/own; mkdir -p "$own"
  openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=own -keyout "$own/k.pem" -out "$own/c.pem" >/dev/null 2>&1
  openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=other -keyout "$own/k2.pem" -out "$own/c2.pem" >/dev/null 2>&1
  C_rgw_tls_cert=$own/c.pem C_rgw_tls_key=$own/k.pem
  chmod 644 "$own/k.pem"
  ensure_rgw_tls
  eq "your readable key is installed private" 600 "$(stat -c %a "$DATA_DIR/etc/rgw.key")"
  cmp -s "$own/c.pem" "$DATA_DIR/etc/rgw.crt" && pass "your certificate is installed" || fail "your certificate is installed"
  [[ ! -e $DATA_DIR/etc/rgw-ca.crt ]] && pass "no localceph CA with your certificate" || fail "no localceph CA with your certificate"
  eq "rgw_ca_file empty with your certificate" "" "$(rgw_ca_file)"
  no "a key of another certificate" rgw_cert_pair_ok "$own/c.pem" "$own/k2.pem"
  C_rgw_tls_key=$own/k2.pem
  dies "mismatched key and certificate" 1 "rgw_tls_key does not belong to rgw_tls_cert" ensure_rgw_tls

  # A node gets the controller's copy, pushed next to the script.
  fresh; C_rgw_tls=true NODE=node2
  LOCALCEPH_LIB=$TMP/pushed/lib; mkdir -p "$LOCALCEPH_LIB"
  cp "$own/c.pem" "$TMP/pushed/rgw.crt"; cp "$own/k.pem" "$TMP/pushed/rgw.key"
  ensure_rgw_tls
  cmp -s "$own/c.pem" "$DATA_DIR/etc/rgw.crt" && pass "node installs the pushed certificate" || fail "node installs the pushed certificate"
  rm -f "$TMP/pushed/rgw.key"
  dies "node without the pushed files" 1 "The S3 certificate is missing" ensure_rgw_tls

  # TLS off: the copies go.
  fresh; touch "$DATA_DIR/etc/rgw.crt" "$DATA_DIR/etc/rgw.key" "$DATA_DIR/etc/rgw-ca.crt"
  ensure_rgw_tls
  [[ ! -e $DATA_DIR/etc/rgw.crt && ! -e $DATA_DIR/etc/rgw.key && ! -e $DATA_DIR/etc/rgw-ca.crt ]] &&
    pass "TLS off removes the certificate copies" || fail "TLS off removes the certificate copies" "$(ls "$DATA_DIR/etc")"
  C_rgw_tls=false; touch "$DATA_DIR/etc/rgw-ca.crt"
  eq "rgw_ca_file empty with TLS off" "" "$(rgw_ca_file)"
else
  echo "skip certificate tests: no openssl"
fi

# --- lb_cfg ----------------------------------------------------------------
fresh; C_rgw_lb_port=7480
cfg=$(lb_cfg 10.0.0.1:8080 10.0.0.2:8080 10.0.0.2:8081)
has() { if grep -qxF "$3" <<<"$2"; then pass "$1"; else fail "$1" "no line '$3' in:"$'\n'"$2"; fi; }
has "balancer is TCP"                "$cfg" "  mode tcp"
has "listens on rgw_lb_port"         "$cfg" "  bind 192.168.1.10:7480"
has "fewest connections first"       "$cfg" "  balance leastconn"
has "health check over HTTP"         "$cfg" "  option httpchk GET /"
has "plain checks without TLS"       "$cfg" "  default-server check inter 2s fall 2 rise 2"
has "first RGW"                      "$cfg" "  server rgw0 10.0.0.1:8080"
has "third RGW"                      "$cfg" "  server rgw2 10.0.0.2:8081"
eq  "one server line per RGW" 3 "$(grep -c '^  server ' <<<"$cfg")"
C_rgw_tls=true C_rgw_bind=0.0.0.0
cfg=$(lb_cfg 10.0.0.1:8080)
has "TLS checks"                     "$cfg" "  default-server check inter 2s fall 2 rise 2 check-ssl verify none"
has "bound to every address"         "$cfg" "  bind 0.0.0.0:7480"
if command -v haproxy >/dev/null; then
  lb_cfg 127.0.0.1:8080 >"$TMP/h.cfg"
  haproxy -c -f "$TMP/h.cfg" >/dev/null 2>&1 && pass "haproxy accepts the config" || fail "haproxy accepts the config" "$(haproxy -c -f "$TMP/h.cfg" 2>&1)"
else
  echo "skip haproxy config check: no haproxy"
fi

# --- lb_endpoint -----------------------------------------------------------
LB_STATE=absent
container_state() { echo "$LB_STATE"; }
fresh; C_rgw_lb=true C_rgw_lb_port=7480
eq "no balancer container: no address" "" "$(lb_endpoint)"
LB_STATE=running
eq "one host: balanced address" "http://192.168.1.10:7480" "$(lb_endpoint)"
C_rgw_tls=true
eq "balanced address over TLS" "https://192.168.1.10:7480" "$(lb_endpoint)"
C_rgw_lb=false
eq "balancer off: no address" "" "$(lb_endpoint)"
C_rgw_lb=true C_rgw_tls=false MULTI=1
eq "hosts: none yet" "" "$(lb_endpoint)"
state_set lb_host 10.0.0.2
eq "hosts: on the recorded host" "http://10.0.0.2:7480" "$(lb_endpoint)"

# --- up_lb (one host) ------------------------------------------------------
CALLS=$TMP/calls
start_lb()   { echo "start_lb $*" >>"$CALLS"; }
remove_lb()  { echo "remove_lb" >>"$CALLS"; }
wait_until() { echo "wait_until $1" >>"$CALLS"; }
warn()       { echo "WARN: $*" >>"$CALLS"; }
calls() { cat "$CALLS"; }

fresh; : >"$CALLS"; C_rgw_lb=true C_rgw=3
up_lb
eq "balancer over every RGW" $'start_lb 192.168.1.10:8080 192.168.1.10:8081 192.168.1.10:8082\nwait_until 60' "$(calls)"
fresh; : >"$CALLS"; C_rgw_lb=true C_rgw=0
up_lb
eq "balancer with no RGW: warn, remove" $'WARN: rgw_lb is on, but there is no RGW to balance (set rgw = 1 or more).\nremove_lb' "$(calls)"
fresh; : >"$CALLS"; C_rgw_lb=false C_rgw=2
up_lb
eq "balancer off: removed" "remove_lb" "$(calls)"

# --- up_lb_multi (several hosts) -------------------------------------------
TMPD=$TMP
node_run() { echo "node_run $*" >>"$CALLS"; }
multi() { # <rgws per host...>: hosts a, b, c... at 10.0.0.1, .2, ...
  local i=0 n
  HOST_NAMES=() HOST_ADDRS=() HN_RGW=()
  for n in "$@"; do
    HOST_NAMES+=("h$i") HOST_ADDRS+=("10.0.0.$((i + 1))"); HN_RGW[h$i]=$n; i=$((i + 1))
  done
}
fresh; : >"$CALLS"; C_rgw_lb=true MULTI=1
multi 0 2 1
up_lb_multi
eq "on the first host with an RGW" "node_run 1 lb 10.0.0.2:8080 10.0.0.2:8081 10.0.0.3:8080" "$(calls)"
eq "its host is recorded" 10.0.0.2 "$(state_get lb_host)"

: >"$CALLS"; multi 1 0 1
up_lb_multi
eq "moves when that host has no RGW now" $'node_run 1 lb-off\nnode_run 0 lb 10.0.0.1:8080 10.0.0.3:8080' "$(calls)"
eq "new host recorded" 10.0.0.1 "$(state_get lb_host)"

: >"$CALLS"; C_rgw_lb=false
up_lb_multi
eq "turned off: removed from its host" "node_run 0 lb-off" "$(calls)"
eq "no host recorded" "" "$(state_get lb_host)"

: >"$CALLS"
up_lb_multi
eq "off and nothing running: nothing to do" "" "$(calls)"

: >"$CALLS"; C_rgw_lb=true; multi 0 0
up_lb_multi
eq "no RGW on any host: warn" "WARN: rgw_lb is on, but there is no RGW to balance (set rgw in per_host)." "$(calls)"

node_run() { echo "haproxy: no such image" >&2; return 1; }
multi 1
dies "balancer that fails to start" 1 "Could not start the S3 balancer on h0: haproxy: no such image" up_lb_multi

finish
