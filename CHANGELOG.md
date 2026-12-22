# Changelog

## Unreleased

- **`rados <args>`** runs a rados command, like `ceph <args>`: `rados df`,
  `rados -p POOL ls`, `rados -p POOL put OBJ - < FILE`. On several hosts
  it runs once, on the first monitor host (a rados command may write).
- `reclaim`: Ctrl-C no longer leaves an OSD stopped, half punched and
  unchecked with `noout` cleared. The OSD in progress finishes (checked
  and running again) and reclaim stops; a second Ctrl-C leaves at once
  with `noout` still set while that OSD finishes on its own.

- **`reclaim`** gives the free space inside OSD image files back to the
  disk. An OSD file only grows (Ceph sends no discards to a file). One OSD
  at a time, once Ceph says it may stop: RGW garbage collection first,
  then BlueStore's free areas (`free-dump`) become holes in the file
  (`fallocate` punch-hole, size kept), and `fsck --deep` (or `--quick`)
  checks it before it starts again; a failed check leaves it stopped.
  OSDs on disks are left alone. One host or several.

- **Rolling upgrades.** `upgrade --to RELEASE` (or `--image`) moves a
  running cluster to a newer Ceph while it keeps serving: monitors one at
  a time, managers (standbys first), OSDs one host at a time after
  `ok-to-stop` with every PG active again before the next, then RGWs;
  `noout` during, `require-osd-release` after, and the config's `version`
  updated. Checks first: PGs active+clean, the image on every host,
  forward only and at most two releases. Interrupted, it continues on the
  next `upgrade`, and `up` refuses until then. One host or several.
- The S3 balancer retries a refused connection on another RGW (`retries
  3`, `option redispatch`): restarting an RGW no longer fails requests
  sent in the seconds before the health check notices.

- **Racks.** `racks = r1: n1 n2, r2: n3 n4, r3: n5 n6` (or `<host>.rack`)
  puts each host under its rack in CRUSH, and replicated pools (and new
  ones, such as RGW's) keep one copy per rack, so a whole rack can fail.
  Erasure-coded pools made afterwards put one chunk per rack when there
  are k+m racks. `check` refuses hosts with OSDs and no rack, and a
  `pool_size` above the number of racks; it warns about racks of very
  different sizes, and `production` needs 3. `stop`/`start rack:r1` test a
  rack failure; `add-host --rack` and `remove-host` keep `racks` in step,
  and `remove-host` refuses to leave too few racks for the pools. Removing
  `racks` puts the hosts back under the root. `status` shows each host's
  rack.
- Erasure coding docs: with m = 1 Ceph keeps writing while a chunk is
  missing (min_size is k, not k+1 as the README said), with no spare left;
  `production` now warns about m = 1.

- **S3 buckets from the config.** `buckets = models:quota=50G,
  logs:expire=7, backups:versioning:noncurrent=30` makes `up` create each
  bucket (owned by `s3_user`) and match its quota, object limit,
  versioning and lifecycle; running `up` again applies changes. A bucket
  taken out of the list is never deleted, and only settings localceph made
  are undone. `s3_quota` caps the S3 user over all its buckets.
  `lifecycle_day = 60` (testing only, refused with `production`) makes a
  lifecycle "day" last 60 seconds. New command: `buckets [--json]` lists
  every bucket with its size, quota, versioning and lifecycle. Requests
  are signed by curl (7.75 or newer; `check` says when it is older), with
  the keys passed in a file, never on the command line. On several hosts,
  all quota changes go to the monitor host in one call.
- The state file (it holds the S3 keys) is now readable by its owner only;
  it was readable by every user on the machine.
- **Erasure-coded pools.** `pools` entries take `:ec` (k+m chosen from the
  cluster: 4+2, 2+2 or 2+1, per host when there are enough hosts, else per
  OSD) or `:ec=K+M`; `rgw_data_pool = ec` stores S3 object data erasure
  coded. RBD pools on EC keep metadata replicated and data in
  `<name>-data`. `check` refuses impossible k+m and warns when chunks
  cannot go to different hosts (`production` refuses). `remove-host`
  will not shrink below an EC pool's k+m, and pool size changes skip EC
  pools.
- **S3 over HTTPS, and one S3 address for every RGW.** `rgw_tls = true`
  serves HTTPS on every RGW port, with your certificate (`rgw_tls_cert`,
  `rgw_tls_key`) or one localceph makes and signs with its own CA
  (`AWS_CA_BUNDLE` in the env file). `rgw_lb = true` puts HAProxy on port
  7480 (`rgw_lb_port`) in front of the RGWs, skipping one that is down;
  `AWS_ENDPOINT_URL` points at it. Works on one host and several (the
  balancer runs on the first host with an RGW). `bench s3` uses HTTPS when
  it is on, and `check` warns about `*.localhost` certificates.
- **The script is split into `lib/` files.** `localceph.sh` is now a small
  entry file that loads `lib/*.sh`; behaviour is unchanged. Keep `lib/` next
  to `localceph.sh` (a symlink to it works). Multi-host `up` copies both to
  each host, and errors name the file: `(lib/daemons.sh line 120, exit 1)`.
- **Deleted S3 data is freed after 5 minutes** with the `dev` profile, not
  after 2 hours (`rgw_gc_obj_min_wait`, `rgw_gc_processor_period`). Rewriting
  test data no longer fills small OSDs while RGW waits. Applies when RGW
  restarts.
- **`check` sees how much image files can still grow.** It counted only new
  files; it now adds what existing (sparse) files can still grow by, and
  warns when that would reach the monitor's low-space warning
  (`MON_DISK_LOW`), not only when it would fill the disk.
- `up` no longer logs `Error EINVAL: unrecognized config option
  'bluestore_bluefs_warn_ratio'` on squid and tentacle: the option is new in
  umbrella (v21), so it is now set only on releases that have it.
- **`rgw_dns_name`**: set it (e.g. `localhost`) for S3 clients that put the
  bucket in the host name (virtual-hosted style, e.g. LMCache). `up`
  recreates the RGW containers when it changes; `check` warns when
  `<bucket>.<name>` does not resolve; `info` shows the bucket URL and
  `info --json` has `s3_dns_name`.
- **Image-file OSDs on an SSD**: Ceph took them for hard disks (it cannot
  see the disk under a file) and tuned them as such: 1 op shard instead of
  8, the I/O scheduler sized for 315 IOPS and 150 MiB/s, device class `hdd`.
  `up` now checks the disk under `data_dir`, and on an SSD or NVMe sets
  `bluestore_debug_enforce_settings = ssd` for those OSDs and device class
  `ssd`. On an NVMe, a workload that writes to S3 (LMCache KV-cache
  offload, first requests) went from 1.8x slower than MinIO and SeaweedFS
  to the same time.
- **RGW data pool**: `up` now creates `default.rgw.buckets.data` itself,
  with about 50 PGs per OSD (8 to 256), before starting RGW. Left to RGW it
  got 1 PG, which Ceph's autoscaler never grew on a small cluster, so all S3
  data went to one OSD: slow, and it could fill that OSD while the others
  stayed empty. On an existing cluster, `up` raises a 1-PG data pool.

## 0.0.1 (2026-12-13)

First release.

- **Cluster**: `up`, `down`, `purge`, `status`, `info`, `wait`, `ceph`,
  `shell`, `logs`. MON, MGR, OSD and RGW in rootless podman (or docker) from
  `quay.io/ceph/ceph`. Ceph Umbrella v21 by default.
- **Timing**: `up` shows how long each step took and the total time to
  create the cluster; the web UI shows how long each command has been
  running, or took.
- Stops with a clear message on macOS or bash older than 4.3 (it used to
  fail with "umbrella: unbound variable").
- **`rgw_bind`**: `rgw_bind = 0.0.0.0` makes S3 reachable from the network
  while Ceph itself stays on `host_ip`; also on the web UI's Setup page.
- `up` refuses to start a second single-host cluster on a machine that
  already runs one (it used to join the first one's containers).
- **Profiles** (dev, benchmark, production) and a pre-flight `check`.
- **Several hosts** over SSH from one controller; `add-host` and
  `remove-host`.
- **Benchmarks**: `bench rados|rbd|fio|s3` (s3 with minio/warp), from one or
  several client hosts, results saved as CSV and JSON.
- **Failure testing**: `kill`, `stop`, `start`, `restart` a daemon or a
  whole host; `collect` gathers logs from every host.
- **Settings**: `config show|set|unset|validate`.
- **Host access**: `probe` (login, sudo, CPUs, memory, disks) and
  `ssh-setup` (installs your SSH key, optional passwordless sudo).
- **License**: Apache-2.0.
- **Web UI (beta)** (`ui`): Overview, Setup, Hosts, Daemons, Benchmarks (with
  charts), Logs and Activity, on 127.0.0.1 through an SSH tunnel.
