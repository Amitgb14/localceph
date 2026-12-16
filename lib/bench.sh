# SPDX-License-Identifier: Apache-2.0
# localceph.sh: Benchmarks: rados, rbd, fio, s3, and saved results.
# Sourced by localceph.sh, not run on its own.

# ------------------------------------------------------------- bench ---
#
# Every benchmark runs in a one-off container on the host network, against
# a dedicated pool that is deleted afterwards (--keep to leave it). Each run
# is saved in its own results folder, and one line per test is added to
# <results_dir>/summary.tsv so runs and releases can be compared.

BENCH_POOL=localceph-bench
BENCH_CNAME=$PREFIX-bench
SUMMARY_HEADER=$'batch\ttime\tlabel\trelease\ttool\ttest\tparams\tMiB_s\tIOPS\tavg_lat_ms\tp99_lat_ms\tosds\tbacking\tpool_size\tdir'

declare -A BO          # bench options
BENCH_KEYS_rados="type time block-size threads pg-num"
BENCH_KEYS_rbd="io-type io-size io-pattern io-total threads image-size pg-num"
BENCH_KEYS_fio="rw bs iodepth numjobs time size job pg-num"
BENCH_KEYS_s3="op obj-size concurrent objects time"
BENCH_BUCKET=localceph-bench

bench_defaults() {
  BO=([type]=all [time]=60 [block-size]=4M [threads]=16 [pg-num]=32
      [io-type]=write [io-size]=4K [io-pattern]=rand [io-total]=1G [image-size]=10G
      [rw]=randwrite [bs]=4k [iodepth]=32 [numjobs]=1 [size]=10G [job]=''
      [op]=put [obj-size]=4MiB [concurrent]=16 [objects]=500)
}

bench_usage() {
  cat <<EOF
Usage: $0 bench <rados|rbd|fio|s3> [options]
       $0 bench results

Benchmarks (defaults in brackets):
  rados   rados bench: object write, then sequential and random reads
            --type write|seq|rand|all [all]  --time SEC [60]
            --block-size SIZE [4M]  --threads N [16]
  rbd     rbd bench: block I/O on an RBD image
            --io-type write|read|readwrite [write]  --io-pattern rand|seq [rand]
            --io-size SIZE [4K]  --io-total SIZE [1G]  --threads N [16]
            --image-size SIZE [10G]
  fio     fio with the rbd engine (an image with fio is built on first use)
            --rw randwrite|randread|write|read|randrw|rw [randwrite]
            --bs SIZE [4k]  --iodepth N [32]  --numjobs N [1]  --time SEC [60]
            --size SIZE [10G]  --job FILE (your own fio job; use \${POOL}
            and \${RBDNAME} in it)
  s3      warp (minio/warp image) against every running RGW; needs RGW >= 1
            --op put|get|mixed|delete|list|stat [put]  --obj-size SIZE [4MiB]
            --concurrent N [16]  --objects N (prepared for get, mixed,
            delete, list, stat) [500]  --time SEC [60]

Options for every benchmark:
  --pg-num N            PGs in the benchmark pool [32] (rados, rbd, fio)
  --fresh               purge and rebuild the cluster first (same settings)
  --versions a,b,...    run on each release in turn and compare
                        (umbrella, tentacle, squid; rebuilds the cluster)
  --label TEXT          tag the run in summary.tsv
  --keep                keep the benchmark pool afterwards
  --force               run even if the cluster is not HEALTH_OK
  -y, --yes             do not ask before purging (--fresh, --versions)

Several hosts ('hosts' set in the config): every host is a client by
default, and all clients start each test at the same moment. Results add up
the clients; the per-client numbers are kept too. s3 runs one warp client
per host (port $WARP_CLIENT_PORT) driven by a coordinator; --concurrent is per client.
  --clients a,b,...     run the clients on these hosts only
  (--fresh, --versions and --job are single-host only for now.)

Results: <results_dir>/<time>-<tool>-<release>/ and <results_dir>/summary.tsv
(results_dir defaults to ./localceph-results).
EOF
}

release_name() { # image -> umbrella / tentacle / squid / tag
  local img=$1 r
  for r in "${!RELEASE_TAGS[@]}"; do
    [[ $img == "$CEPH_REPO:${RELEASE_TAGS[$r]}" ]] && { echo "$r"; return; }
  done
  echo "${img##*:}"
}

osd_backing() { # file | disk | mixed
  local f=0 d=0 id
  for id in $(existing_osds); do
    if [[ -f $DATA_DIR/osd/ceph-$id/localceph-device ]]; then d=$((d + 1)); else f=$((f + 1)); fi
  done
  if ((f && d)); then echo mixed; elif ((d)); then echo disk; else echo file; fi
}

# Things that make the numbers less meaningful. One per line.
bench_warnings() {
  local backing size=$BENCH_SIZE osds gov
  backing=$(osd_backing)
  osds=$(existing_osds | count_lines)
  case $backing in
    file)  echo "OSDs use image files: this measures the host filesystem under $DATA_DIR, not a disk. Use osd_devices for real numbers." ;;
    mixed) echo "Some OSDs use image files and some use disks: results mix two kinds of storage." ;;
  esac
  if [[ $backing != disk && ${size:-1} -gt 1 ]]; then
    echo "Pool size $size: every replica of a write goes to the same host filesystem."
  fi
  echo "Single host: replication traffic never crosses a real network."
  if [[ -n $DEBUG ]] || ceph_cmd config dump 2>/dev/null | grep -Eq '^[a-z]+ +debug_[a-z_]+ +([5-9]|1[0-9]|20)/'; then
    echo "Debug logging is on: it slows Ceph down."
  fi
  gov=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null || true)
  if [[ -n $gov && $gov != performance ]]; then
    echo "CPU frequency governor is '$gov': use 'performance' for steadier numbers."
  fi
  if ((osds < ${size:-1})); then
    echo "Pool size $size is larger than the $osds OSDs: PGs are degraded."
  fi
}

# bench_container <image> <extra run args...> -- <bash script>
bench_container() {
  local img=$1; shift
  local extra=()
  while [[ $1 != -- ]]; do extra+=("$1"); shift; done
  shift
  local n
  n=$(nofile_limit)
  # On a node, the container is named after the host, so object names from
  # rados bench (benchmark_data_<hostname>_...) differ between clients even
  # when simulated hosts share one machine.
  local uts=(--uts=host)
  [[ -n $NODE ]] && uts=(--hostname "$NODE")
  rt rm -f "$BENCH_CNAME" >/dev/null 2>&1 || true
  rt run --rm --name "$BENCH_CNAME" --net=host "${uts[@]}" --pids-limit=-1 --ulimit "nofile=$n:$n" \
    -v "$DATA_DIR/etc:/etc/ceph:z" "${extra[@]}" --entrypoint bash "$img" -c "$1" </dev/null
}

# fio is not in the Ceph image: build a small image on top of it, once.
fio_image() {
  local img=localhost/localceph-fio:${IMAGE##*:}
  if ! rt image inspect "$img" >/dev/null 2>&1; then
    printf '%sbuilding %s (fio from the distribution repositories, first time only)...%s\n' "$C_DIM" "$img" "$C_RST" >&2
    local ctx
    ctx=$(mktemp -d "${TMPDIR:-/tmp}/localceph-fio.XXXXXX")
    printf 'FROM %s\nRUN dnf install -y fio fio-engine-rbd && dnf clean all\n' "$IMAGE" >"$ctx/Containerfile"
    if ! run rt build -t "$img" "$ctx"; then
      rm -rf "$ctx"
      die "Could not build the fio image." "see $LOG; the image needs network access to the distribution repositories"
    fi
    rm -rf "$ctx"
  fi
  echo "$img"
}

bench_pool_create() {
  bench_pool_delete
  run ceph_cmd osd pool create "$BENCH_POOL" "${BO[pg-num]}" "${BO[pg-num]}" --autoscale-mode=off
  case $1 in
    rados) run ceph_cmd osd pool application enable "$BENCH_POOL" rados ;;
    *)     run tool_cmd rbd pool init "$BENCH_POOL" ;;
  esac
  wait_until 120 "the benchmark pool's PGs to become active+clean" bench_pool_clean
}
# With --force (e.g. benchmarking a degraded cluster), active is enough.
bench_pool_clean() {
  local st want='"active\+clean"'
  ((${BENCH_FORCE:-0})) && want='"active[+"]'
  st=$(ceph_cmd pg ls-by-pool "$BENCH_POOL" -f json 2>/dev/null) || return 1
  grep -q '"state"' <<<"$st" || return 1
  ! grep -o '"state": *"[^"]*"' <<<"$st" | grep -Ev "$want" | grep -q .
}
bench_pool_delete() {
  if ceph_cmd osd pool ls 2>/dev/null | grep -qx "$BENCH_POOL"; then
    # The production profile keeps pool deletion off; allow it just for this.
    run ceph_cmd config set mon mon_allow_pool_delete true || true
    run ceph_cmd osd pool rm "$BENCH_POOL" "$BENCH_POOL" --yes-i-really-really-mean-it
    [[ $PROFILE == production ]] && { run ceph_cmd config rm mon mon_allow_pool_delete || true; }
  fi
}

# Snapshot of everything that explains a result.
BENCH_SNAPSHOT_CMDS=("versions" "status" "osd tree" "osd df" "osd pool ls detail" "config dump" "osd metadata")
bench_snapshot() {
  local rd=$1 c
  mkdir -p "$rd/cluster"
  for c in "${BENCH_SNAPSHOT_CMDS[@]}"; do
    # shellcheck disable=SC2086
    ceph_cmd $c >"$rd/cluster/${c// /_}.txt" 2>&1 || true
  done
  cp "$DATA_DIR/etc/ceph.conf" "$rd/cluster/" 2>/dev/null || true
  bench_host_info >"$rd/host.txt"
}
bench_host_info() {
  {
    echo "localceph $LOCALCEPH_VERSION, $(date -Is)"
    echo "image: $IMAGE"; echo
    uname -a; echo
    lscpu 2>/dev/null | grep -E '^(Model name|CPU\(s\)|Thread|Core|Socket|NUMA node|CPU max MHz)'; echo
    echo "governor: $(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null || echo unknown)"
    free -h; echo
    df -hT "$DATA_DIR"; echo
    lsblk -o NAME,MODEL,SIZE,ROTA,TYPE,FSTYPE 2>/dev/null
  } 2>&1
}

# add_result <test> <params> <MiB/s> <IOPS> <avg ms> <p99 ms>
add_result() {
  local line
  line=$(printf '%s\t' "$BENCH_BATCH" "$BENCH_TIME" "${BENCH_LABEL:--}" "$BENCH_RELEASE" "$BENCH_TOOL" "$1" "$2" \
    "${3:--}" "${4:--}" "${5:--}" "${6:--}" "$BENCH_OSDS" "$BENCH_BACKING" "$BENCH_SIZE")
  line+=$BENCH_DIR
  echo "$line" >>"$BENCH_DIR/summary.tsv"
  [[ $RESULTS_DIR == "$BENCH_DIR" ]] || echo "$line" >>"$RESULTS_DIR/summary.tsv"
}

num() { awk -v x="$1" 'BEGIN { if (x == "") print "-"; else printf "%.2f", x }'; }

# rados bench ----------------------------------------------------------------
bench_rados() {
  local tests=() t
  case ${BO[only]:+only}${BO[type]} in
    only*) tests=("${BO[only]}") ;;
    all)   tests=(write seq rand) ;;
    write) tests=(write) ;;
    seq)   tests=(write seq) ;;
    rand)  tests=(write rand) ;;
    *)     usage_err "--type must be write, seq, rand or all." ;;
  esac
  for t in "${tests[@]}"; do
    local args=(-p "$BENCH_POOL" "${BO[time]}" "$t" -t "${BO[threads]}")
    [[ $t == write ]] && args+=(-b "$(numfmt --from=iec "${BO[block-size]^^}")" --no-cleanup)
    # Each client keeps its own object list, so its reads find its writes.
    [[ -n $NODE ]] && args+=(--run-name "bench-$NODE")
    printf '%s── rados bench %s ──%s\n' "$C_BLD" "$t" "$C_RST"
    bench_container "$IMAGE" -- "rados bench ${args[*]}" | tee "$BENCH_DIR/rados-$t.txt"
    local f=$BENCH_DIR/rados-$t.txt bw iops lat maxlat
    bw=$(sed -n 's/^Bandwidth (MB\/sec): *//p' "$f")
    iops=$(sed -n 's/^Average IOPS: *//p' "$f")
    lat=$(sed -n 's/^Average Latency(s): *//p' "$f")
    add_result "rados $t" "bs=${BO[block-size]} threads=${BO[threads]} time=${BO[time]}s" \
      "$(num "$bw")" "$(num "$iops")" "$(num "$(awk -v l="$lat" 'BEGIN{ if (l != "") print l*1000 }')")" "-"
  done
}

# rbd bench ------------------------------------------------------------------
# librbd's writeback cache is turned off (rbd bench and fio), so writes are
# acknowledged by the OSDs and not by client memory.
rbd_prefill() { # <size> <image>: fill the image so reads hit real data, not holes
  printf '%s── pre-filling the image (%s sequential writes) ──%s\n' "$C_BLD" "$1" "$C_RST"
  bench_container "$IMAGE" -- "rbd bench --io-type write --io-pattern seq --io-size 4M --io-threads 16 --io-total $1 $BENCH_POOL/$2" \
    >"$BENCH_DIR/prefill.txt" 2>&1
}

# BENCH_PHASE: all (default), or prep then run, so that several clients
# pre-fill first and then all measure at the same time.
bench_prep() { [[ ${BENCH_PHASE:-all} != run ]]; }
bench_runs() { [[ ${BENCH_PHASE:-all} != prep ]]; }

bench_rbd() {
  case ${BO[io-type]} in write|read|readwrite) ;; *) usage_err "--io-type must be write, read or readwrite." ;; esac
  case ${BO[io-pattern]} in rand|seq) ;; *) usage_err "--io-pattern must be rand or seq." ;; esac
  local rimg=${RBD_IMG:-bench-img}
  if bench_prep; then
    run tool_cmd rbd create "$BENCH_POOL/$rimg" --size "${BO[image-size]}"
    if [[ ${BO[io-type]} != write ]]; then rbd_prefill "${BO[image-size]}" "$rimg"; fi
  fi
  bench_runs || return 0
  bench_wait_start
  local f=$BENCH_DIR/rbd.txt
  printf '%s── rbd bench %s %s ──%s\n' "$C_BLD" "${BO[io-pattern]}" "${BO[io-type]}" "$C_RST"
  bench_container "$IMAGE" -- "rbd bench --io-type ${BO[io-type]} --io-pattern ${BO[io-pattern]} \
    --io-size ${BO[io-size]} --io-threads ${BO[threads]} --io-total ${BO[io-total]} --rbd-cache=false $BENCH_POOL/$rimg" | tee "$f"
  # Final line: "elapsed: 10   ops: 262144   ops/sec: 26214.4   bytes/sec: 102 MiB/s"
  local last iops bw unit mib
  last=$(grep '^elapsed:' "$f" | tail -n 1)
  iops=$(sed -n 's/.*ops\/sec: *\([0-9.]*\).*/\1/p' <<<"$last")
  read -r bw unit < <(sed -n 's/.*bytes\/sec: *\([0-9.]*\) *\([KMGT]*i*B\)\/s.*/\1 \2/p' <<<"$last")
  case ${unit:-B} in
    B) mib=$(awk -v b="$bw" 'BEGIN{print b/1048576}') ;;
    KiB) mib=$(awk -v b="$bw" 'BEGIN{print b/1024}') ;;
    MiB) mib=$bw ;;
    GiB) mib=$(awk -v b="$bw" 'BEGIN{print b*1024}') ;;
    *) mib='' ;;
  esac
  local lat=''
  # Average latency from Little's law: threads / IOPS.
  [[ -n $iops ]] && lat=$(awk -v t="${BO[threads]}" -v i="$iops" 'BEGIN{ if (i > 0) print t / i * 1000 }')
  add_result "rbd ${BO[io-pattern]}-${BO[io-type]}" \
    "bs=${BO[io-size]} threads=${BO[threads]} total=${BO[io-total]}" "$(num "$mib")" "$(num "$iops")" "$(num "$lat")" "-"
}

# fio ------------------------------------------------------------------------
bench_fio() {
  local img fimg=${FIO_IMG:-fio-img}
  img=$(fio_image)
  case ${BO[rw]} in randwrite|randread|write|read|randrw|rw) ;; *) usage_err "--rw must be randwrite, randread, write, read, randrw or rw." ;; esac
  if bench_prep; then
    run tool_cmd rbd create "$BENCH_POOL/$fimg" --size "${BO[size]}"
    if [[ ${BO[rw]} == *read* || ${BO[rw]} == rw ]]; then
      printf '%s── pre-filling the image (%s sequential writes) ──%s\n' "$C_BLD" "${BO[size]}" "$C_RST"
      bench_container "$IMAGE" -- "rbd bench --io-type write --io-pattern seq --io-size 4M --io-threads 16 --io-total ${BO[size]} $BENCH_POOL/$fimg" \
        >"$BENCH_DIR/prefill.txt" 2>&1
    fi
  fi
  bench_runs || return 0
  local job=$BENCH_DIR/job.fio
  if [[ -n ${BO[job]} ]]; then
    [[ -f ${BO[job]} ]] || usage_err "fio job file not found: ${BO[job]}"
    cp "${BO[job]}" "$job"
  else
    cat >"$job" <<EOF
[global]
ioengine=rbd
clientname=admin
pool=\${POOL}
rbdname=\${RBDNAME}
rw=${BO[rw]}
bs=${BO[bs]}
iodepth=${BO[iodepth]}
numjobs=${BO[numjobs]}
runtime=${BO[time]}
time_based=1
ramp_time=5
group_reporting=1
direct=1

[localceph]
EOF
  fi
  bench_wait_start
  printf '%s── fio %s bs=%s iodepth=%s ──%s\n' "$C_BLD" "${BO[rw]}" "${BO[bs]}" "${BO[iodepth]}" "$C_RST"
  # CEPH_ARGS: librbd's writeback cache off, so fio measures the cluster.
  bench_container "$img" -v "$BENCH_DIR:/results:z" -e "POOL=$BENCH_POOL" -e "RBDNAME=$fimg" \
    -e "CEPH_ARGS=--rbd-cache=false" -- \
    'fio --output-format=normal,json --output=/results/fio.out /results/job.fio'
  # Split fio's combined output into text and JSON, then summarise.
  bench_container "$img" -v "$BENCH_DIR:/results:z" -- 'python3 - <<"EOF"
import json, re
# fio.out holds the startup lines, the JSON report ("{" ... "}" on their
# own lines), then the text report.
lines = open("/results/fio.out").read().split("\n")
a = lines.index("{")
b = lines.index("}", a)
open("/results/fio.json", "w").write("\n".join(lines[a:b + 1]) + "\n")
open("/results/fio.txt", "w").write("\n".join(lines[:a] + lines[b + 1:]))
j = json.loads("\n".join(lines[a:b + 1]))
job = j["jobs"][0]
for op in ("read", "write"):
    d = job[op]
    if d["io_bytes"] == 0:
        continue
    p99 = d["clat_ns"].get("percentile", {}).get("99.000000", 0) / 1e6
    print("%s\t%.2f\t%.2f\t%.3f\t%.3f" % (op, d["bw_bytes"] / 1048576, d["iops"], d["lat_ns"]["mean"] / 1e6, p99))
EOF' >"$BENCH_DIR/fio-summary.tsv"
  grep -v '^$' "$BENCH_DIR/fio.txt" | head -n 30
  local op bw iops lat p99
  while IFS=$'\t' read -r op bw iops lat p99; do
    add_result "fio ${BO[rw]} ($op)" "bs=${BO[bs]} iodepth=${BO[iodepth]} jobs=${BO[numjobs]} time=${BO[time]}s" \
      "$bw" "$iops" "$lat" "$p99"
  done <"$BENCH_DIR/fio-summary.tsv"
}

# s3 (warp) -------------------------------------------------------------------
warp_image() {
  local img=$C_warp_image
  if ! rt image inspect "$img" >/dev/null 2>&1; then
    printf '%spulling %s (first time only)...%s\n' "$C_DIM" "$img" "$C_RST" >&2
    run rt pull "$img" || die "Could not pull $img." "check your network, or set warp_image in the config"
  fi
  echo "$img"
}

# host:port of every running RGW, comma separated.
rgw_hosts() {
  local c hosts=()
  for c in $(our_containers rgw); do
    [[ $(container_state "${c#"$PREFIX"-}") == running ]] || continue
    hosts+=("$(rgw_reach_ip):$((C_rgw_port + ${c##*.}))")
  done
  (IFS=,; echo "${hosts[*]}")
}

bench_s3_cleanup() {
  rgwadmin_cmd bucket rm --bucket="$BENCH_BUCKET" --purge-objects >/dev/null 2>&1 || true
}

bench_s3() {
  case ${BO[op]} in put|get|mixed|delete|list|stat) ;; *) usage_err "--op must be put, get, mixed, delete, list or stat." ;; esac
  local hosts ak sk img
  hosts=${BO[rgw-hosts]:-$(rgw_hosts)}
  ak=${S3_AK:-$(state_get s3_access_key)}; sk=${S3_SK:-$(state_get s3_secret_key)}
  [[ -n $hosts && -n $ak ]] || usage_err "bench s3 needs a running RGW." "RGW=1 $0 up   (with --versions or --fresh: RGW=1 $0 bench s3 ...)"
  img=$(warp_image)
  local args=("${BO[op]}" --host "$hosts" --bucket "$BENCH_BUCKET" --obj.size "${BO[obj-size]}"
              --concurrent "${BO[concurrent]}" --duration "${BO[time]}s" --benchdata /results/warp)
  [[ ${BO[op]} != put ]] && args+=(--objects "${BO[objects]}")
  # The made certificate is not in warp's trust store.
  rgw_tls_on && args+=(--tls --insecure)
  # Several hosts: this warp coordinates the warp clients on every host.
  [[ -n ${BO[warp-clients]:-} ]] && args+=(--warp-client "${BO[warp-clients]}")
  bench_wait_start
  printf '%s── warp %s obj.size=%s concurrent=%s on %s%s ──%s\n' "$C_BLD" "${BO[op]}" "${BO[obj-size]}" "${BO[concurrent]}" "$hosts" \
    "${BO[warp-clients]:+ from ${BO[warp-clients]}}" "$C_RST"
  rt rm -f "$BENCH_CNAME" >/dev/null 2>&1 || true
  # Keys go in the environment, not on the command line (visible in ps).
  rt run --rm --name "$BENCH_CNAME" --net=host -v "$BENCH_DIR:/results:z" -w /results \
    -e "WARP_ACCESS_KEY=$ak" -e "WARP_SECRET_KEY=$sk" "$img" "${args[@]}" </dev/null 2>&1 | tee "$BENCH_DIR/warp.txt"
  local data='' f
  for f in warp.json.zst warp.csv.zst; do
    if [[ -f $BENCH_DIR/$f ]]; then data=$f; break; fi
  done
  [[ -n $data ]] || die "warp did not save its results." "see $BENCH_DIR/warp.txt"
  rt run --rm -v "$BENCH_DIR:/results:z" "$img" analyze --json "/results/$data" >"$BENCH_DIR/warp.json" 2>>"$LOG" ||
    die "warp analyze failed." "see $LOG"
  bench_container "$IMAGE" -v "$BENCH_DIR:/results:z" -- 'python3 - <<"EOF"
import json, re
j = json.load(open("/results/warp.json"))
ops = j.get("by_op_type") or {"ALL": j["total"]}
# Whole-run latency: warp prints it per operation ("Report: PUT ...", then
# " * Reqs: Avg: 57.3ms, ..., 99%: 117.9ms"). The JSON only has it per
# time slice, and percentiles of slices cannot be combined.
def ms(v):
    n, unit = re.match(r"([0-9.]+)\s*(µs|us|ms|s)", v).groups()
    return float(n) * {"µs": 0.001, "us": 0.001, "ms": 1, "s": 1000}[unit]
text_lat = {}
current = None
for line in open("/results/warp.txt", encoding="utf-8", errors="replace"):
    m = re.match(r"Report: (\w+)\.", line)
    if m:
        current = m.group(1)
        continue
    m = re.search(r"Reqs: Avg: ([0-9.]+\s*\S+?s),.*?99%: ([0-9.]+\s*\S+?s),", line)
    if m and current and current not in text_lat:
        text_lat[current] = (ms(m.group(1)), ms(m.group(2)))
for name in sorted(ops):
    d = ops[name]
    t = d.get("throughput") or {}
    secs = t.get("measure_duration_millis", 0) / 1000
    if secs <= 0:
        continue
    mib = "%.2f" % (t["bytes"] / secs / 1048576) if t.get("bytes") else "-"
    reqs = [r.get("single_sized_requests") for v in (d.get("requests_by_client") or {}).values() for r in v]
    reqs = [r for r in reqs if r and r.get("requests")]
    n = sum(r["requests"] for r in reqs)
    if name in text_lat:
        avg, p99 = ("%.3f" % x for x in text_lat[name])
    else:
        # Fallback: request-weighted average; p99 unknown.
        avg = "%.3f" % (sum(r["dur_avg_millis"] * r["requests"] for r in reqs) / n) if n else "-"
        p99 = "-"
    print("%s\t%s\t%.2f\t%s\t%s\t%d" % (name, mib, t["ops"] / secs, avg, p99, d.get("total_errors", 0)))
EOF' >"$BENCH_DIR/warp-summary.tsv"
  local op bw iops lat p99 errs
  while IFS=$'\t' read -r op bw iops lat p99 errs; do
    add_result "s3 ${BO[op]} ($op)" "obj=${BO[obj-size]} concurrent=${BO[concurrent]}${BO[warp-clients]:+/client} time=${BO[time]}s rgws=$(tr -cd , <<<"$hosts" | wc -c | awk '{print $1+1}')" \
      "$bw" "$iops" "$lat" "$p99"
    ((errs == 0)) || echo "warp reported $errs failed $op requests: see warp.txt." >>"$BENCH_DIR/warnings.txt"
  done <"$BENCH_DIR/warp-summary.tsv"
}

# Table of summary.tsv rows. print_results <file> [batch]
print_results() {
  local f=$1 batch=${2:-}
  [[ -s $f ]] || { info "No results yet."; return 0; }
  awk -F'\t' -v b="$batch" 'NR == 1 { next }
    b == "" || $1 == b { printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n", substr($2, 1, 16), $3, $4, $6, $8, $9, $10, $11, $13 }' "$f" |
    { printf 'Time\tLabel\tRelease\tTest\tMiB/s\tIOPS\tAvg ms\tp99 ms\tOSDs on\n'; cat; } | column -t -s $'\t' | sed 's/^/  /'
}

confirm_destroy() { # <why>
  ((BENCH_YES)) && return 0
  [[ -t 0 ]] || usage_err "$1 deletes the current cluster and needs confirmation." "add --yes"
  [[ -f $STATE_FILE ]] || return 0
  read -r -p "$1 deletes the current cluster ($DATA_DIR). Type 'yes' to continue: " a
  [[ $a == yes ]] || { info "Cancelled."; exit "$EX_ERR"; }
}

# Rebuild the cluster with the same settings: purge, then up.
rebuild_cluster() { # [release]
  local v=${1:-}
  local prof=()
  prof=(--profile "$PROFILE")
  [[ -n $LAYOUT ]] && prof+=(--layout "$LAYOUT")
  info "Rebuilding the cluster${v:+ with $v} ..."
  "$0" purge --yes >/dev/null
  local rc=0
  if [[ -n $v ]]; then
    VERSION=$v IMAGE='' "$0" up --wait-healthy "${prof[@]}" | sed -n 's/^\(\[[0-9]\)/  \1/p' || rc=$?
  else
    "$0" up --wait-healthy "${prof[@]}" | sed -n 's/^\(\[[0-9]\)/  \1/p' || rc=$?
  fi
  ((rc == 0)) || DIE_CODE=$rc die "The cluster did not come up healthy${v:+ on $v}." "see $LOG"
  LOG=$DATA_DIR/localceph.log
}

cmd_bench() {
  local tool=${1:-}
  (($# > 0)) && shift
  case $tool in
    rados|rbd|fio|s3) ;;
    results)
      RESULTS_DIR=$(realpath -m "$C_results_dir")
      print_results "$RESULTS_DIR/summary.tsv"
      return ;;
    ''|-h|--help) bench_usage; return ;;
    *) usage_err "Unknown benchmark '$tool'." "use rados, rbd, fio or s3 (see: $0 bench --help)" ;;
  esac
  bench_defaults
  local fresh=0 keep=0 force=0 versions='' k keys pass=()
  BENCH_YES=0 BENCH_LABEL=${BENCH_LABEL:-}
  local -n keys_ref="BENCH_KEYS_$tool"
  keys=" $keys_ref "
  while (($# > 0)); do
    case $1 in
      --fresh)       fresh=1 ;;
      --keep)        keep=1; pass+=("$1") ;;
      --force)       force=1; pass+=("$1") ;;
      -y|--yes)      BENCH_YES=1 ;;
      --versions)    (($# > 1)) || usage_err "--versions needs a list, e.g. umbrella,tentacle."; versions=$2; shift ;;
      --versions=*)  versions=${1#*=} ;;
      --label)       (($# > 1)) || usage_err "--label needs text."; BENCH_LABEL=$2; shift ;;
      --label=*)     BENCH_LABEL=${1#*=} ;;
      --*=*)         k=${1%%=*}; k=${k#--}
                     [[ $keys == *" $k "* ]] || usage_err "bench $tool has no option --$k." "see: $0 bench --help"
                     BO[$k]=${1#*=}; pass+=("$1") ;;
      --*)           k=${1#--}
                     [[ $keys == *" $k "* ]] || usage_err "bench $tool has no option --$k." "see: $0 bench --help"
                     (($# > 1)) || usage_err "--$k needs a value."
                     BO[$k]=$2; pass+=("$1" "$2"); shift ;;
      *)             usage_err "Unexpected argument: $1" "see: $0 bench --help" ;;
    esac
    shift
  done
  for k in time threads pg-num iodepth numjobs concurrent objects; do
    is_num "${BO[$k]}" && ((BO[$k] > 0)) || usage_err "--$k must be a positive number (got '${BO[$k]}')."
  done
  BENCH_FORCE=$force

  RESULTS_DIR=$(realpath -m "$C_results_dir")
  mkdir -p "$RESULTS_DIR"
  [[ -s $RESULTS_DIR/summary.tsv ]] || echo "$SUMMARY_HEADER" >"$RESULTS_DIR/summary.tsv"
  export LOCALCEPH_BATCH=${LOCALCEPH_BATCH:-$(date +%Y%m%d-%H%M%S)}
  BENCH_BATCH=$LOCALCEPH_BATCH

  if [[ -n $versions ]]; then
    [[ -z $C_image && -z ${IMAGE_ENV:-} ]] || usage_err "--versions cannot be used with an 'image' setting." "remove image from the config"
    local v list=()
    for v in ${versions//,/ }; do
      [[ -n ${RELEASE_TAGS[${v,,}]:-} ]] || usage_err "Unknown release '$v' in --versions." "use: ${!RELEASE_TAGS[*]}"
      list+=("${v,,}")
    done
    confirm_destroy "--versions"
    for v in "${list[@]}"; do
      printf '\n%s══ %s (%s) ══%s\n' "$C_BLD" "$v" "${RELEASE_TAGS[$v]}" "$C_RST"
      rebuild_cluster "$v"
      BENCH_LABEL=${BENCH_LABEL:-} PROFILE=$PROFILE LAYOUT=${LAYOUT:-} "$0" bench "$tool" "${pass[@]}" ||
        die "bench $tool failed on $v." "see the output above"
    done
    printf '\n%sComparison%s\n' "$C_BLD" "$C_RST"
    print_results "$RESULTS_DIR/summary.tsv" "$BENCH_BATCH"
    echo
    info "All results: $RESULTS_DIR"
    return 0
  fi

  if ((fresh)); then
    confirm_destroy "--fresh"
    rebuild_cluster
  fi

  require_cluster
  [[ -n $(running_mon) ]] || DIE_CODE=$EX_DOWN die "The cluster is not running." "$0 up"
  IMAGE=$(state_get image)
  volumes
  if strict && [[ $(osd_backing) != disk ]] && ((!IGNORE_CHECKS)); then
    usage_err "Profile $PROFILE: this cluster has OSDs on image files, which measure the host filesystem." "purge, then up with osd_devices set (or --profile dev)"
  fi
  local h
  h=$(current_health)
  if [[ $h != HEALTH_OK ]] && ((!force)); then
    ceph_cmd health detail 2>/dev/null | head -n 10 | sed 's/^/  /' >&2 || true
    DIE_CODE=$(health_exit_code "$h") die "The cluster is $h, which would skew the results." "fix it, or run with --force"
  fi

  BENCH_TOOL=$tool
  BENCH_TIME=$(date -Is)
  BENCH_RELEASE=$(release_name "$IMAGE")
  BENCH_OSDS=$(existing_osds | count_lines)
  BENCH_BACKING=$(osd_backing)
  BENCH_DIR=$RESULTS_DIR/$(date +%Y%m%d-%H%M%S)-$tool-$BENCH_RELEASE
  mkdir -p "$BENCH_DIR"
  printf '%q ' "$0" bench "$tool" "${pass[@]}" >"$BENCH_DIR/command.txt"; echo >>"$BENCH_DIR/command.txt"
  echo "$SUMMARY_HEADER" >"$BENCH_DIR/summary.tsv"

  if [[ $tool == s3 ]]; then
    # RGW keeps objects in its own pools, created with the default size.
    # The data pool appears only with the first object: until then, use the default.
    BENCH_SIZE=$({ ceph_cmd osd pool get default.rgw.buckets.data size -f json 2>/dev/null || true; } |
      sed -n 's/.*"size": *\([0-9]*\).*/\1/p')
    [[ -n $BENCH_SIZE ]] || BENCH_SIZE=$(ceph_cmd config get mon osd_pool_default_size 2>/dev/null || true)
    bench_s3_cleanup
    printf 'S3 bucket %s on %s OSDs (%s), pool size %s\n' "$BENCH_BUCKET" "$BENCH_OSDS" "$BENCH_BACKING" "$BENCH_SIZE"
  else
    printf 'Preparing pool %s (pg_num %s) ... ' "$BENCH_POOL" "${BO[pg-num]}"
    bench_pool_create "$tool"
    BENCH_SIZE=$(ceph_cmd osd pool get "$BENCH_POOL" size -f json 2>/dev/null | sed -n 's/.*"size": *\([0-9]*\).*/\1/p')
    printf '%sok%s  (size %s, %s OSDs on %s)\n' "$C_GRN" "$C_RST" "$BENCH_SIZE" "$BENCH_OSDS" "$BENCH_BACKING"
  fi
  bench_snapshot "$BENCH_DIR"
  {
    [[ $h == HEALTH_OK ]] || echo "The cluster was $h when the run started (--force): numbers reflect a degraded cluster."
    bench_warnings
  } >"$BENCH_DIR/warnings.txt"
  local w
  while read -r w; do warn "$w"; done <"$BENCH_DIR/warnings.txt"
  echo

  # Delete the pool / bucket even if the benchmark fails or is interrupted.
  trap 'rt rm -f "$BENCH_CNAME" >/dev/null 2>&1 || true' EXIT
  if ((!keep)); then
    trap 'bench_pool_delete >/dev/null 2>&1 || true; bench_s3_cleanup; rt rm -f "$BENCH_CNAME" >/dev/null 2>&1 || true' EXIT
  fi
  trap 'exit 130' INT
  trap 'exit 143' TERM
  "bench_$tool"

  echo
  printf '%sResults%s (%s)\n' "$C_BLD" "$C_RST" "$BENCH_DIR"
  print_results "$BENCH_DIR/summary.tsv"
  if [[ -s $BENCH_DIR/warnings.txt ]]; then
    printf '%sCaveats:%s\n' "$C_YLW" "$C_RST"
    sed 's/^/  - /' "$BENCH_DIR/warnings.txt"
  fi
}


