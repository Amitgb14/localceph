# SPDX-License-Identifier: Apache-2.0
# localceph.sh: collect: the bug-report bundle, with secrets removed.
# Sourced by localceph.sh, not run on its own.

# --------------------------------------------------------------- collect ---

# Every secret this cluster knows: cephx keys (from the cluster and the
# keyring files) and the S3 credentials. One per line.
known_secrets() {
  {
    if [[ -n $(running_mon) ]]; then
      ceph_cmd auth ls 2>/dev/null | sed -n 's/^[[:space:]]*key:[[:space:]]*//p' || true
    fi
    find "$DATA_DIR" -name '*keyring' -type f -exec sed -n 's/^[[:space:]]*key[[:space:]]*=[[:space:]]*//p' {} + 2>/dev/null || true
    state_get s3_access_key
    state_get s3_secret_key
  } | sed 's/[[:space:]]*$//' | grep -E '^[A-Za-z0-9+/=]{16,}$' | sort -u || true
}

# redact_dir <dir>: remove secrets from every file below dir.
redact_dir() {
  local d=$1 k
  # 1. Exact values we know about. Base64 never contains '|'.
  while read -r k; do
    [[ -n $k ]] || continue
    { grep -rlF -e "$k" "$d" 2>/dev/null || true; } | xargs -r sed -i "s|$k|<redacted>|g"
  done < <(if [[ -z ${KNOWN_SECRETS_DONE:-} ]]; then known_secrets; fi)
  # 2. Anything else that looks like a key or credential.
  find "$d" -type f -exec sed -i -E \
    -e 's/(^|[[:space:]"])(key|secret|cephx_secret)([[:space:]"]*[=:][[:space:]"]*)[A-Za-z0-9+\/]{20,}={0,2}/\1\2\3<redacted>/g' \
    -e 's/("(access_key|secret_key)"[[:space:]]*:[[:space:]]*)"[^"]*"/\1"<redacted>"/g' \
    -e 's/(--(access-key|secret|secret-key)=)[^ ]*/\1<redacted>/g' {} +
}

cmd_collect() {
  require_cluster
  local out=${OPT_OUTPUT:-./localceph-collect-$(date +%Y%m%d-%H%M%S).tar.gz}
  local tmp d c
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/localceph-collect.XXXXXX")
  d=$tmp/localceph-collect
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" EXIT
  mkdir -p "$d"/{ceph,logs,host,config}
  printf 'Collecting ... '
  if [[ -n $(running_mon) ]]; then
    local cmds=("status" "health detail" "report" "versions" "mon dump" "mgr dump"
                "osd tree" "osd df" "osd dump" "osd pool ls detail" "df detail"
                "pg stat" "pg dump_stuck" "config dump" "crash ls" "auth ls" "fs ls")
    for c in "${cmds[@]}"; do
      # shellcheck disable=SC2086
      ceph_cmd $c >"$d/ceph/${c// /_}.txt" 2>&1 || true
    done
  else
    echo "no monitor running" >"$d/ceph/NOT_RUNNING"
  fi
  for c in $(our_containers); do
    rt logs "$c" >"$d/logs/${c#"$PREFIX"-}.log" 2>&1 || true
    rt inspect "$c" >"$d/logs/${c#"$PREFIX"-}.inspect.json" 2>&1 || true
  done
  {
    echo "localceph $LOCALCEPH_VERSION"; date -Is; echo
    uname -a; echo; cat /etc/os-release 2>/dev/null; echo
    nproc; free -h; echo; df -h "$DATA_DIR"; echo; lsblk 2>/dev/null
  } >"$d/host/summary.txt" 2>&1
  rt version >"$d/host/runtime-version.txt" 2>&1 || true
  rt info >"$d/host/runtime-info.txt" 2>&1 || true
  cp "$DATA_DIR/etc/ceph.conf" "$d/config/" 2>/dev/null || true
  [[ -n ${CONFIG_FILE:-} ]] && cp "$CONFIG_FILE" "$d/config/" 2>/dev/null
  grep -Ev '^s3_(access|secret)_key=' "$STATE_FILE" >"$d/config/state" || true
  cp "$LOG" "$d/config/localceph.log" 2>/dev/null || true
  redact_dir "$d"
  tar -czf "$out" -C "$tmp" localceph-collect
  rm -rf "$tmp"
  printf '%sok%s\n' "$C_GRN" "$C_RST"
  info "Wrote $out ($(du -h "$out" | cut -f1)). Keys and S3 credentials are removed."
}

