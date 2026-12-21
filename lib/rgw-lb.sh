# SPDX-License-Identifier: Apache-2.0
# localceph.sh: S3 over TLS, and one load-balanced S3 address in front of the RGWs.
# Sourced by localceph.sh, not run on its own.

# ------------------------------------------------- RGW TLS and S3 balancer ---
#
# rgw_tls = true: every RGW serves HTTPS on its own port (beast ssl_endpoint).
#   The certificate is rgw_tls_cert + rgw_tls_key, or one localceph makes:
#   a small CA of its own ($DATA_DIR/tls) signs a certificate for the host
#   addresses, rgw_dns_name (and *.rgw_dns_name) and localhost. Clients trust
#   it with $DATA_DIR/etc/rgw-ca.crt (AWS_CA_BUNDLE in the env file).
#   RGWs read the copy in $DATA_DIR/etc (/etc/ceph in the containers).
# rgw_lb = true: HAProxy listens on rgw_lb_port and spreads connections over
#   every RGW, leaving out one that fails its health check. It works on TCP,
#   so TLS goes through it to the RGWs untouched. Several hosts: it runs on
#   the first host with an RGW (one balancer, not a highly available one).

RGW_CRT=/etc/ceph/rgw.crt RGW_KEY=/etc/ceph/rgw.key # inside the containers
RGW_CERT_CHANGED=0

rgw_tls_on() { is_true "$C_rgw_tls"; }
rgw_lb_on() { is_true "$C_rgw_lb"; }
rgw_scheme() { if rgw_tls_on; then echo https; else echo http; fi; }

check_rgw_tls_inputs() {
  local k v
  for k in rgw_tls rgw_lb; do
    v=C_$k
    [[ ${!v,,} == @(1|0|true|false|yes|no|on|off) ]] || usage_err "$k must be true or false (got '${!v}')."
  done
  is_num "$C_rgw_lb_port" && ((C_rgw_lb_port >= 1 && C_rgw_lb_port <= 65535)) ||
    usage_err "rgw_lb_port must be a port number (got '$C_rgw_lb_port')."
  if rgw_lb_on && ((C_rgw_lb_port >= C_rgw_port && C_rgw_lb_port < C_rgw_port + 100)); then
    usage_err "rgw_lb_port ($C_rgw_lb_port) is in the RGW port range ($C_rgw_port and up)." "e.g. rgw_lb_port = 7480"
  fi
  if [[ -n $C_rgw_tls_cert$C_rgw_tls_key ]]; then
    [[ -n $C_rgw_tls_cert && -n $C_rgw_tls_key ]] ||
      usage_err "rgw_tls_cert and rgw_tls_key go together." "set both, or neither (localceph then makes a certificate)"
  fi
  # Nodes get the certificate from the controller; the files are checked there.
  if [[ -z $NODE ]] && rgw_tls_on && [[ -n $C_rgw_tls_cert ]]; then
    [[ -r $C_rgw_tls_cert ]] || usage_err "rgw_tls_cert: cannot read $C_rgw_tls_cert."
    [[ -r $C_rgw_tls_key ]] || usage_err "rgw_tls_key: cannot read $C_rgw_tls_key."
  fi
  true
}

# The beast frontend for RGW <index>.
rgw_frontend() {
  local ep
  ep="$(rgw_listen_ip):$((C_rgw_port + $1))"
  if rgw_tls_on; then
    echo "ssl_endpoint=$ep ssl_certificate=$RGW_CRT ssl_private_key=$RGW_KEY"
  else
    echo "endpoint=$ep"
  fi
}

# Names and addresses a made certificate is for: rgw_cert_sans <address>...
rgw_cert_sans() {
  local a sans=(DNS:localhost IP:127.0.0.1)
  [[ -n $C_rgw_dns_name ]] && sans+=("DNS:$C_rgw_dns_name" "DNS:*.$C_rgw_dns_name")
  for a in "$@"; do [[ -n $a && $a != 0.0.0.0 ]] && sans+=("IP:$a"); done
  printf '%s\n' "${sans[@]}" | awk '!seen[$0]++' | paste -sd, -
}

# Addresses clients may use for S3 on this host.
rgw_cert_addrs() {
  echo "$C_host_ip"
  rgw_reach_ip
  if [[ $C_rgw_bind == 0.0.0.0 ]]; then hostname -I 2>/dev/null | tr ' ' '\n' | grep -E '^[0-9.]+$' || true; fi
}

# make_rgw_cert <sans>: the CA is made once and kept, so clients that trust
# it keep working when the addresses change and the certificate is made again.
make_rgw_cert() {
  local sans=$1 d=$DATA_DIR/tls
  command -v openssl >/dev/null || die "rgw_tls needs openssl to make a certificate." \
    "install openssl, or give your own: rgw_tls_cert and rgw_tls_key"
  mkdir -p "$d"
  chmod 700 "$d"
  if [[ ! -f $d/ca.key || ! -f $d/ca.crt ]]; then
    log "+ making the localceph S3 CA in $d"
    (umask 077 && openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -sha256 \
      -subj "/CN=localceph S3 CA $(state_get fsid | cut -c1-8)" \
      -addext 'basicConstraints=critical,CA:TRUE' -addext 'keyUsage=critical,keyCertSign,cRLSign' \
      -addext 'subjectKeyIdentifier=hash' \
      -keyout "$d/ca.key" -out "$d/ca.crt") >>"$LOG" 2>&1 || die "Could not make the S3 CA." "see $LOG"
    rm -f "$d/rgw.crt"
  fi
  [[ -f $d/rgw.crt && -f $d/rgw.key && $(cat "$d/sans" 2>/dev/null) == "$sans" ]] && return 0
  log "+ making the S3 certificate for $sans"
  printf '%s\n' "basicConstraints=critical,CA:FALSE" "keyUsage=critical,digitalSignature,keyEncipherment" \
    "extendedKeyUsage=serverAuth" "subjectKeyIdentifier=hash" "authorityKeyIdentifier=keyid" \
    "subjectAltName=$sans" >"$d/ext"
  (umask 077 &&
    openssl req -new -newkey rsa:2048 -nodes -subj "/CN=localceph S3" -keyout "$d/rgw.key" -out "$d/rgw.csr" &&
    openssl x509 -req -in "$d/rgw.csr" -CA "$d/ca.crt" -CAkey "$d/ca.key" -CAcreateserial -days 825 -sha256 \
      -extfile "$d/ext" -out "$d/rgw.crt") >>"$LOG" 2>&1 || die "Could not make the S3 certificate." "see $LOG"
  rm -f "$d/rgw.csr"
  echo "$sans" >"$d/sans"
}

# Does the key belong to the certificate?
rgw_cert_pair_ok() { # <crt> <key>
  command -v openssl >/dev/null || return 0
  local a b
  a=$(openssl x509 -noout -pubkey -in "$1" 2>/dev/null) || return 1
  b=$(openssl pkey -pubout -in "$2" 2>/dev/null) || return 1
  [[ $a == "$b" ]]
}

# install_rgw_cert <crt> <key>: the copy RGWs read. Sets RGW_CERT_CHANGED.
install_rgw_cert() {
  local etc=$DATA_DIR/etc
  [[ -r $1 && -r $2 ]] || die "The S3 certificate is missing ($1)." "run up again from the controller"
  mkdir -p "$etc"
  if ! cmp -s "$1" "$etc/rgw.crt"; then
    cp "$1" "$etc/.rgw.crt.new" && chmod 644 "$etc/.rgw.crt.new" && mv -f "$etc/.rgw.crt.new" "$etc/rgw.crt"
    RGW_CERT_CHANGED=1
  fi
  if ! cmp -s "$2" "$etc/rgw.key"; then
    (umask 077 && cp "$2" "$etc/.rgw.key.new") && mv -f "$etc/.rgw.key.new" "$etc/rgw.key"
    RGW_CERT_CHANGED=1
  fi
}

# ensure_rgw_tls [address...]: put the certificate in place before RGWs
# start. Addresses (several hosts: every host's) go into a made certificate.
ensure_rgw_tls() {
  RGW_CERT_CHANGED=0
  if ! rgw_tls_on; then
    rm -f "$DATA_DIR/etc/rgw.crt" "$DATA_DIR/etc/rgw.key" "$DATA_DIR/etc/rgw-ca.crt"
    return 0
  fi
  if [[ -n $NODE ]]; then # pushed by the controller, next to the script
    install_rgw_cert "${LOCALCEPH_LIB%/lib}/rgw.crt" "${LOCALCEPH_LIB%/lib}/rgw.key"
    return 0
  fi
  if [[ -n $C_rgw_tls_cert ]]; then
    rgw_cert_pair_ok "$C_rgw_tls_cert" "$C_rgw_tls_key" ||
      die "rgw_tls_key does not belong to rgw_tls_cert (or one is not PEM)." "check both files"
    install_rgw_cert "$C_rgw_tls_cert" "$C_rgw_tls_key"
    rm -f "$DATA_DIR/etc/rgw-ca.crt"
  else
    (($# > 0)) || set -- $(rgw_cert_addrs)
    make_rgw_cert "$(rgw_cert_sans "$@")"
    install_rgw_cert "$DATA_DIR/tls/rgw.crt" "$DATA_DIR/tls/rgw.key"
    cp "$DATA_DIR/tls/ca.crt" "$DATA_DIR/etc/rgw-ca.crt"
  fi
}

# The CA file clients should trust, if localceph made the certificate.
rgw_ca_file() { [[ -f $DATA_DIR/etc/rgw-ca.crt ]] && rgw_tls_on && echo "$DATA_DIR/etc/rgw-ca.crt"; true; }

# ----------------------------------------------------------- the balancer ---

LB_NAME=lb

lb_cfg() { # <host:port>...
  local b i=0 chk=''
  rgw_tls_on && chk=' check-ssl verify none'
  cat <<EOF
# Made by localceph: the S3 balancer. Changes are overwritten at 'up'.
global
  maxconn 20000
defaults
  mode tcp
  timeout connect 5s
  timeout client 10m
  timeout server 10m
  timeout check 3s
  # An RGW that stops (an upgrade, a restart) refuses connections before
  # the health check notices: try again, on another RGW.
  retries 3
  option redispatch 1
frontend s3
  bind $(rgw_listen_ip):$C_rgw_lb_port
  default_backend rgws
backend rgws
  balance leastconn
  option httpchk GET /
  http-check expect status 200
  default-server check inter 2s fall 2 rise 2$chk
EOF
  for b in "$@"; do echo "  server rgw$i $b"; i=$((i + 1)); done
}

# start_lb <host:port>...: (re)start the balancer for these RGWs. The
# container is made again when its config changes.
start_lb() {
  local dir=$DATA_DIR/lb c sum
  mkdir -p "$dir"
  lb_cfg "$@" >"$dir/.haproxy.cfg.new"
  chmod 644 "$dir/.haproxy.cfg.new"
  mv -f "$dir/.haproxy.cfg.new" "$dir/haproxy.cfg"
  sum=$(sha256sum "$dir/haproxy.cfg" | cut -c1-16)
  c=$(cname "$LB_NAME")
  if [[ $(container_state "$LB_NAME") != absent &&
        $(rt inspect -f '{{index .Config.Labels "localceph.cfg"}}' "$c" 2>/dev/null) != "$sum" ]]; then
    log "$LB_NAME: its settings changed, recreating its container"
    run rt rm -f "$c"
  fi
  case $(container_state "$LB_NAME") in
    running) return 0 ;;
    stopped) run rt start "$c"; return 0 ;;
  esac
  if ! rt image inspect "$C_rgw_lb_image" >/dev/null 2>&1; then
    run rt pull "$C_rgw_lb_image" </dev/null || die "Could not pull $C_rgw_lb_image." "check your network, or set rgw_lb_image in the config"
  fi
  run rt run -d --name "$c" \
    --label localceph=1 --label "localceph.type=$LB_NAME" --label "localceph.fsid=$FSID" \
    --label "localceph.node=${NODE:-local}" --label "localceph.cfg=$sum" \
    --net=host -v "$dir/haproxy.cfg:/usr/local/etc/haproxy/haproxy.cfg:ro,z" \
    "$C_rgw_lb_image" </dev/null
}

remove_lb() {
  [[ $(container_state "$LB_NAME") == absent ]] && return 0
  log "$LB_NAME: rgw_lb is off, removing the balancer"
  run rt rm -f "$(cname "$LB_NAME")" || true
  rm -rf "$DATA_DIR/lb"
}

lb_ready() { curl -kfsS -o /dev/null --max-time 5 "$(rgw_scheme)://${1:-$(rgw_reach_ip)}:$C_rgw_lb_port/"; } # [ip]

# The balanced S3 address, if there is one.
lb_endpoint() {
  rgw_lb_on || return 0
  if ((MULTI)); then
    local h
    h=$(state_get lb_host)
    [[ -n $h ]] && echo "$(rgw_scheme)://$h:$C_rgw_lb_port"
  elif [[ $(container_state "$LB_NAME") != absent ]]; then
    echo "$(rgw_scheme)://$(rgw_reach_ip):$C_rgw_lb_port"
  fi
  true
}

# One host: the balancer for this host's RGWs.
up_lb() {
  if ! rgw_lb_on || ((C_rgw == 0)); then
    rgw_lb_on && warn "rgw_lb is on, but there is no RGW to balance (set rgw = 1 or more)."
    remove_lb
    return 0
  fi
  local i backends=()
  for ((i = 0; i < C_rgw; i++)); do backends+=("$(rgw_reach_ip):$((C_rgw_port + i))"); done
  start_lb "${backends[@]}"
  wait_until 60 "the S3 balancer on port $C_rgw_lb_port" lb_ready
}

# Several hosts: the balancer on the first host with an RGW, removed from
# the host that had it before if that changed.
up_lb_multi() {
  local i n lb=-1 old backends=() j
  old=$(state_get lb_host)
  if rgw_lb_on; then
    for i in "${!HOST_NAMES[@]}"; do
      n=${HOST_NAMES[$i]}
      for ((j = 0; j < HN_RGW[$n]; j++)); do backends+=("${HOST_ADDRS[$i]}:$((C_rgw_port + j))"); done
      ((HN_RGW[$n] > 0 && lb < 0)) && lb=$i
    done
    ((lb < 0)) && warn "rgw_lb is on, but there is no RGW to balance (set rgw in per_host)."
  fi
  if [[ -n $old ]] && { ((lb < 0)) || [[ $old != "${HOST_ADDRS[$lb]}" ]]; }; then
    for i in "${!HOST_ADDRS[@]}"; do
      [[ ${HOST_ADDRS[$i]} == "$old" ]] && { node_run "$i" lb-off >>"$LOG" 2>&1 || true; }
    done
    state_set lb_host ''
  fi
  ((lb < 0)) && return 0
  node_run "$lb" lb "${backends[@]}" >"$TMPD/lb.out" 2>&1 ||
    die "Could not start the S3 balancer on ${HOST_NAMES[$lb]}: $(tail -n 1 "$TMPD/lb.out")" "see $LOG"
  state_set lb_host "${HOST_ADDRS[$lb]}"
}
