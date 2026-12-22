# localceph

A disposable Ceph cluster on one machine, in one command.

```bash
MON=3 OSD=3 RGW=1 ./localceph.sh up
```

New here? Start with the short [guide](docs/GUIDE.md).

For **development, QA and benchmarking**. **Not for production**: use
[cephadm](https://docs.ceph.com/en/latest/cephadm/) for that.

Every daemon runs in its own container from the official `quay.io/ceph/ceph`
image. Nothing Ceph-related is installed on the host. All you need is
**Linux**, **bash 4.3 or newer** and podman (or docker). macOS is not
supported: its bash is 3.2, and the containers need Linux host networking. On a
Mac, see [Using a Mac](docs/GUIDE.md#11-using-a-mac).

## Install

Download the release tarball (it holds the script and the prebuilt web UI),
then run the script from the folder:

```bash
tar xzf localceph-0.0.1.tar.gz
cd localceph-0.0.1
./localceph.sh version
```

`localceph.sh` needs the `lib/` folder next to it. To run it from your PATH,
symlink it rather than copying it: `ln -s "$PWD/localceph.sh" ~/.local/bin/`.

From a git checkout, the command line works as is; the web UI must be built
once (Node 20+): `cd ui && npm ci && npm run build`. `./release.sh` builds the
tarball into `release/`.

## Quick start

```bash
./localceph.sh up                      # 1 MON, 1 MGR, 1 OSD (10G image file)
MON=3 OSD=3 RGW=1 ./localceph.sh up    # 3 MONs, 3 OSDs, S3 on :8080
./localceph.sh ceph -s                 # any ceph command
. ~/.local/share/localceph/env         # sets AWS_* and CEPH_CONF for clients
./localceph.sh down                    # stop, keep data
./localceph.sh purge                   # delete everything
```

Example output (each step shows how long it took, and the last line the total):

```
[1/6] Checking system                   ok   0.1s  podman (rootless), ceph:v21.2.0
[2/6] Starting monitors (3)             ok   4.2s  quorum: a,b,c
[3/6] Starting manager (1)              ok   1.0s  active: mgr.a
[4/6] Creating OSDs (3)                 ok    21s  osd.0 file:10G, osd.1 file:10G, osd.2 file:10G
[5/6] Starting RGW (1)                  ok   6.3s  port 8080
[6/6] Waiting for health                ok    14s  HEALTH_OK

✔ Ceph cluster is ready (HEALTH_OK) in 47s
  S3 endpoint : http://127.0.0.1:8080
  Access key  : ...
  Secret key  : ...
```

## Commands

| Command | What it does |
|---|---|
| `check` | Pre-flight check for the current profile, without changing anything. Exit 7 if it fails. |
| `up` | Check, then create the cluster or start it again. Safe to rerun. Higher counts add daemons. |
| `down` | Stop all daemons and keep the data (`noout` is set while down). |
| `status [--json]` | Show daemons, `ceph -s` and endpoints. The exit code reflects health. |
| `info [--json]` | Show endpoints and S3 keys. |
| `wait [--timeout N]` | Wait until `HEALTH_OK` (default 300s). |
| `reclaim [--osd IDS] [--quick] [--yes]` | Give the free space inside OSD image files back to the disk (see [OSD storage](#osd-storage)). |
| `upgrade [--to RELEASE \| --image IMAGE] [--yes]` | Rolling upgrade to a newer Ceph while the cluster keeps serving (see [Upgrading Ceph](#upgrading-ceph)). |
| `ceph <args>` | Run a ceph command, e.g. `./localceph.sh ceph osd tree`. |
| `rados <args>` | Run a rados command, e.g. `./localceph.sh rados df` or `./localceph.sh rados -p mypool put obj - < file`. |
| `buckets [--json]` | List S3 buckets with their size, quota, versioning and lifecycle. |
| `shell` | Open a shell with the ceph tools (`ceph`, `rados`, `rbd`, `radosgw-admin`). |
| `logs <daemon>` | Show a daemon's log, e.g. `./localceph.sh logs osd.0 -f`. |
| `stop` / `kill` / `start` / `restart <daemon>` | Failure testing (see below). |
| `collect [-o FILE]` | Bundle status, logs and config for a bug report, with secrets removed. |
| `purge [--yes]` | Delete the cluster, its data, and erase any disks it used. |
| `add-host <name>=<addr> [--osd N ...]` | Several hosts: add the host to `hosts` in the config, then `up`. `--check-only` checks it without changing anything. |
| `remove-host <name> [--yes]` | Several hosts: move a host's data to the others, remove and wipe it, and take it out of `hosts`. |
| `ui [--port N]` | Web UI on this machine, reached through an SSH tunnel (see [Web UI](#web-ui)). |
| `init` | Write a commented `localceph.conf` in the current directory. |
| `profiles` | List profiles and layouts. |

`up` options:
- `--profile dev|benchmark|production` chooses how strict the checks and settings are.
- `--layout NAME|FILE` uses a built-in layout or a config file.
- `--ignore-checks` goes ahead when a pre-flight check fails.
- `--wait-healthy` makes `up` exit 5 unless the cluster reaches `HEALTH_OK` within `--timeout N` (default 300).

## Profiles

A profile says what the cluster is for. It decides which pre-flight checks
must pass and which Ceph settings localceph changes.

```bash
./localceph.sh check --profile benchmark   # what would block a benchmark run?
./localceph.sh up --profile production     # or PROFILE=production, or profile = in the config
```

| Profile | For | Checks | Ceph settings |
|---|---|---|---|
| `dev` (default) | Development, QA | Problems are warnings | Relaxed: pool deletes allowed, size-1 pools, low-disk and PG warnings eased, deleted S3 data freed after 5 min |
| `benchmark` | Performance runs | Image-file OSDs, `DEBUG`, too few failure domains **fail** | Pool size and pool deletes only |
| `production` | A balanced, realistic cluster | Also needs ≥3 hosts, an odd number ≥3 of MONs, MGRs | Ceph defaults; nothing relaxed (pool size 3) |

`./localceph.sh check` lists every check with a fix for each problem:
container runtime, tools, image, address, ports, disks, OSD storage, disk
space, memory (`osd_memory_target` per OSD), clock sync and firewall (on
multi-host), CPU governor (benchmark), and the layout (MON count, MGRs,
pool size against failure domains). `up` runs the same checks first and
stops with exit 7 if one fails, unless you add `--ignore-checks`.

`bench_mode = true` in an older config means `profile = benchmark`.

## Layouts

A layout says which daemons to run.

```bash
./localceph.sh up --layout s3           # or LAYOUT=s3 ./localceph.sh up
./localceph.sh up --layout ./ci.conf    # any config file works as a layout
```

| Layout | Cluster |
|---|---|
| `minimal` | 1 MON, 1 MGR, 1 OSD |
| `s3` | 1 MON, 1 MGR, 3 OSDs, 1 RGW |
| `rbd` | 1 MON, 1 MGR, 3 OSDs, pool `rbd` (initialised for RBD) |
| `ha` | 3 MONs, 2 MGRs (active + standby), 3 OSDs |
| `full` | 3 MONs, 2 MGRs, 3 OSDs, 2 RGWs, pool `rbd` |

`OSD=5 ./localceph.sh up --layout ha` gives the `ha` cluster with 5 OSDs.
(The old `--profile s3` still works, with a note that it is now a layout.)

## Several hosts

Run localceph on one machine (the controller), and it sets up the others
over SSH. For example, 3 machines with a MON, MGR, 4 OSDs and an RGW each:

```ini
# localceph.conf on the controller
profile  = benchmark
hosts    = node1=192.168.1.11, node2=192.168.1.12, node3=192.168.1.13
per_host = mon=1 mgr=1 osd=4 rgw=1
osd_devices = /dev/nvme0n1, /dev/nvme1n1, /dev/nvme2n1, /dev/nvme3n1
node3.osd_devices = /dev/sdb, /dev/sdc, /dev/sdd, /dev/sde   # a host that differs
ssh_user = root                 # or a user with passwordless sudo
cluster_network = 10.0.0.0/24   # optional: replication on a separate network
```

```bash
./localceph.sh check     # SSH, sudo, and every host's checks, prefixed with the host
./localceph.sh up        # 3 MONs in quorum, OSDs grouped by host in CRUSH
./localceph.sh status    # daemons per host, then ceph -s
```

- **What each host needs:** podman or docker, bash, and SSH from the
  controller with a key (`ssh-copy-id`; the host key must already be
  known). As a non-root user, `sudo -n` must work (`ssh_sudo = auto|true|false`).
  The controller needs only bash and ssh, and can be one of the hosts.
- **What happens:** localceph copies itself (`localceph.sh` and its `lib/`
  folder) and a per-host config to `~/.localceph/` on each host, and runs each step on every host in parallel.
  Daemons are named after the host: `mon.node1`, `mgr.node1`, `rgw.node1.0`.
- **Data placement:** pools default to 3 copies (fewer if fewer hosts have
  OSDs), and CRUSH keeps each copy on a different host.
- **Commands:** every command works across hosts except `shell` and
  `status --json`. Failure testing and `collect` are described in their
  sections below.
- **Per-host settings:** `<host>.osd_devices`, `.osd_db_devices`,
  `.osd_cpus`, `.data_dir`, `.mon`, `.mgr`, `.osd`, `.rgw`, `.rack`.
- **Changing hosts:** see the next sections.

### Racks

With hosts in racks, each copy of the data goes to a different rack, so a
whole rack (its power or its switch) can fail:

```ini
hosts    = n1=10.0.1.11, n2=10.0.1.12, n3=10.0.2.11, n4=10.0.2.12, n5=10.0.3.11, n6=10.0.3.12
per_host = mon=0 mgr=0 osd=4 rgw=0
n1.mon = 1
n3.mon = 1
n5.mon = 1
racks    = r1: n1 n2, r2: n3 n4, r3: n5 n6
# n7.rack = r1                  # one host, or with add-host n7=... --rack r1
```

- `up` puts each host under its rack in CRUSH, then makes every replicated
  pool keep one copy per rack, and makes that the default, so pools made
  later (RGW's own, for example) do too. `status` shows each host's rack.
- Erasure-coded pools made after that put one chunk per rack when there
  are k+m racks (`ec` picks 2+1 with 3 racks, 2+2 with 4, 4+2 with 6). With
  fewer racks, chunks go per host, and `check` warns that losing a rack
  can lose data (`production` refuses). A pool made before racks keeps its
  own placement.
- `check` fails when a host with OSDs has no rack, or when `pool_size` is
  more than the racks. It warns when racks differ a lot in size: with one
  copy per rack, the smallest rack fills first. `production` needs 3 racks.
- `pool_size = auto` follows the racks (up to 3).
- Failure testing: `./localceph.sh stop rack:r1` stops every daemon in the
  rack, and `start rack:r1` brings it back.
- `remove-host` takes the host out of `racks` too, and refuses when the
  racks left cannot hold every copy or chunk.
- Taking `racks` out of the config and running `up` puts the hosts back
  under the root, and copies go per host again.
- Changing racks on a cluster with data moves that data: Ceph does it in
  the background (`status` shows progress).

To try it on one machine, give each simulated host its own 127.0.0.x
address (rootless podman: `ssh_sudo = false`), e.g. `hosts = n1=127.0.0.2,
n2=127.0.0.3, ...`, with `osd_size = 4G`.

### Adding and removing hosts

**Add a host:** either let localceph edit the config:

```bash
./localceph.sh add-host node4=192.168.1.14 --osd 4 --check-only   # check it, change nothing
./localceph.sh add-host node4=192.168.1.14 --osd 4                # add to hosts, then up
```

or add it to `hosts` yourself (or raise its counts, e.g. `node1.osd = 6`), then:

```bash
./localceph.sh check     # the new host is marked "new host"
./localceph.sh up        # copies the keys to it, starts its MON, MGR, OSDs and RGWs
```

`add-host` options: `--mon 0|1`, `--mgr 0|1`, `--osd N`, `--rgw N`,
`--devices LIST`. They become `node4.osd = 4` lines in the config. The
previous config is kept as `<config>.bak`.

Its MON joins the running quorum, and its OSDs go under their own host in
CRUSH. Ceph then moves data onto them in the background (`status` shows the
progress). With `pool_size = auto`, pools follow the number of hosts with
OSDs, up to 3 copies: going from 2 such hosts to 3 raises every pool to 3.

**Remove a host:**

```bash
./localceph.sh remove-host node3          # asks first; --yes to skip
```

1. Its OSDs are marked out, and the command waits until all their data has
   moved to the other hosts and every PG is `active+clean` (default timeout
   3600s; `--timeout`). If it times out, run it again to keep waiting.
2. Its MON leaves the monitor map before it stops, so quorum never depends on
   it. Its OSDs, CRUSH entry, and MGR and RGW keys are deleted.
3. The host is wiped like `purge` would: containers, data, and any
   `osd_devices` it used.
4. The other hosts get the new `ceph.conf`, and the host leaves `hosts` in the
   config file (the previous one is kept as `<config>.bak`). If you deleted it
   from `hosts` yourself first, that works too.

A **host that is down** (machine dead, no SSH) can still be removed: Ceph
rebuilds its copies from the other hosts, then the host is removed from the
cluster. Wiping it is skipped, and the command prints how to wipe it once it
is back.

`remove-host` refuses when:

- the host runs the only MON. Add a MON elsewhere and run `up` first.
- too few hosts would be left for the copies. With `pool_size = auto`,
  pools are lowered instead (3 hosts to 2 means 2 copies), and the
  confirmation says so. With a fixed `pool_size`, add a host first, or use
  `FORCE=1` to leave the data degraded.

**What else to know:**

- While `hosts` in the config differs from the cluster, other commands warn
  and keep using the cluster's own list of hosts. `up` applies additions;
  a host missing from `hosts` must go through `remove-host`.
- Fewer daemons on a host is not supported: remove the host, then add it back.
- A host cannot change its address. Hosts written without a name are named
  by position (`node1`, `node2`, ...), so removing one renames the rest:
  write `hosts` as `name=address`.
- `purge` also wipes hosts that are in the cluster but no longer in `hosts`.

## Web UI (beta)

The web UI is in **beta**: it covers the same commands, but it is newer and
less tested than the command line, which stays the stable way to use
localceph. Please report what breaks.

A browser UI for everything above: health, hosts (add, remove), daemons
(kill, stop, start a daemon or a whole host), benchmarks and their results,
logs, and the live output of every command it runs.

```bash
./localceph.sh ui                 # on the controller (the machine with the config)
```

It listens on `127.0.0.1:8090` only and prints what to do next:

```
From your computer, open a tunnel:
  ssh -N -L 8090:127.0.0.1:8090 you@192.168.1.10
then open:
  http://localhost:8090/?token=...
```

- **Access** is through the SSH tunnel only: nothing listens on the network.
  The link's token signs the browser in once (a cookie after that). A new
  `ui` run makes a new token, so old links stop working.
- **What it runs** is `localceph.sh` itself, with the same config, one
  command at a time. A command keeps running if you close the page; Cancel
  stops it the way Ctrl-C would (benchmarks clean up their pool first).
- **Needs** `python3` on the controller (standard library only). The release
  tarball has the page prebuilt in `ui/dist`: keep the `ui/` folder next to
  `localceph.sh`. From a git checkout, or to change the UI:
  `cd ui && npm ci && npm run build` (Node 20+).
- **Keep it running** after you log out: `nohup ./localceph.sh ui > ui.log 2>&1 &`
  (the link is in `ui.log`).
- `--port N` picks another port; use the same number in the tunnel.
- **Benchmarks** page: under Results, pick a tool and a metric (throughput,
  IOPS, average or p99 latency). "By test" compares up to 5 runs side by
  side; "over time" shows every run of that tool. It warns when the compared
  runs used different settings. Results stay visible after a purge.
- **Setup** page: choose the release, profile, one machine or several (hosts,
  addresses, OSDs per host), image files or disks, and networks; then Save,
  Check, or Create cluster. It writes the config file through
  `localceph.sh config set`, which refuses values that would not load.

With several machines, Setup checks each host as you type its address: can
this machine log in with a key, does sudo work without a password, how many
CPUs, how much memory, which disks are free. "Set up access" asks for the
host's password once and installs this machine's SSH key there (and, if you
tick it, passwordless sudo); the password is not saved. Free disks can then be
picked per host. The same from the command line:

```bash
./localceph.sh probe 192.168.1.11                 # login, sudo, CPUs, memory, disks
./localceph.sh ssh-setup 192.168.1.11 --user root # asks the password once
./localceph.sh ssh-setup 192.168.1.12 --user ceph --sudo   # also passwordless sudo
```

Without the UI, the same edits from the command line:

```bash
./localceph.sh config                      # show the config file
./localceph.sh config set osd=3 rgw=1      # creates ~/.config/localceph/localceph.conf if needed
./localceph.sh config set hosts="node1=10.0.0.11, node2=10.0.0.12" per_host="mon=1 mgr=1 osd=4 rgw=1"
./localceph.sh config set node2.osd=6      # one host differs
./localceph.sh config unset rgw            # back to the default
```

## QA and CI

### Exit codes

| Code | Meaning |
|---|---|
| 0 | Success / `HEALTH_OK` |
| 1 | Something failed |
| 2 | Bad command line or setting |
| 3 | Cluster is up but `HEALTH_WARN` |
| 4 | Cluster is up but `HEALTH_ERR` |
| 5 | Timed out waiting |
| 6 | No cluster, or no monitor running |
| 7 | Pre-flight check failed (`check`, or `up` without `--ignore-checks`) |

`status`, `status --json` and `wait` use the health codes, so a CI step can
simply be `./localceph.sh wait --timeout 120`.

### Failure testing

The daemon can be `osd.1`, `mon.b`, `mgr.a`, `rgw.0`, a type (`osd` means all
OSDs), or `all`.

```bash
./localceph.sh kill osd.1 --wait     # SIGKILL; --wait until Ceph marks it down
./localceph.sh status; echo $?       # 3: HEALTH_WARN, degraded
./localceph.sh start osd.1           # waits until osd.1 is back up
./localceph.sh wait --timeout 120    # 0 once recovered

./localceph.sh kill mon.b            # quorum survives with a,c
./localceph.sh kill mgr.a --wait     # about 30s (mgr grace), then the standby takes over
./localceph.sh restart rgw           # restart every RGW, wait until they answer
```

`start` and `restart` wait by default (`--no-wait` to skip). `stop` and `kill`
wait only with `--wait`. `--timeout N` defaults to 120s, and `--signal SIG`
sends another signal instead of KILL.

On several hosts, daemons are named after their host (`mon.node2`,
`mgr.node2`, `rgw.node2.0`; OSDs keep their number), and `host:<name>` means
every daemon on that host, all at once:

```bash
./localceph.sh kill host:node2 --wait     # a machine "loses power": quorum stays on node1+node3
./localceph.sh status; echo $?            # 3: "1 host (2 osds) down"
./localceph.sh bench rados --force --clients node1,node3   # performance while degraded
./localceph.sh start host:node2           # waits until each daemon is back
./localceph.sh logs osd.3 --tail 50       # fetched from whichever host runs osd.3
```

A benchmark with `--force` on an unhealthy cluster says so in its caveats.

### JSON

```bash
./localceph.sh status --json | jq -r .health
./localceph.sh info --json   | jq -r '.s3.access_key, .s3_endpoints[0]'
```

`status --json` returns `health`, `daemons` (name, type, state), `fsid`,
`image`, `mon_host`, `s3_endpoints`, `s3` (user and keys), and `ceph` (the
full `ceph status -f json`).

### Non-interactive use

`purge` fails with exit code 2 instead of prompting when there is no terminal.
Use `purge --yes`.

### Bug reports

`./localceph.sh collect` writes `localceph-collect-<time>.tar.gz` with:
- `ceph report`, status, OSD, PG and pool details, and the config dump
- every daemon's log and container details
- host details
- `ceph.conf` and the localceph log

All cephx keys and S3 credentials are replaced with `<redacted>`.

On several hosts, the bundle has `cluster/` (the Ceph outputs, once) and
`hosts/<name>/` for each host (its daemon logs, machine details, node config
and log). Each host removes secrets before sending, and the controller removes
them again using every key the cluster knows. A host that does not answer is
listed as `hosts/<name>.MISSING` instead of failing the whole bundle.

## Benchmarking

```bash
./localceph.sh bench rados                        # 4M object write, seq read, rand read (60s each)
./localceph.sh bench rbd --io-size 4K --io-pattern rand --io-type write
./localceph.sh bench fio --rw randread --bs 4k --iodepth 32 --time 60
./localceph.sh bench s3 --op mixed --obj-size 4MiB --concurrent 32   # needs RGW >= 1
./localceph.sh bench rados --fresh --yes          # rebuild the cluster first
./localceph.sh bench fio --versions squid,tentacle,umbrella --yes   # compare releases
./localceph.sh bench results                      # every saved result
```

| Benchmark | Tool | Notes |
|---|---|---|
| `rados` | `rados bench` (in the Ceph image) | `--type write\|seq\|rand\|all`, `--block-size`, `--threads`, `--time` |
| `rbd` | `rbd bench` (in the Ceph image) | `--io-type`, `--io-pattern`, `--io-size`, `--io-total`, `--threads` |
| `fio` | fio with the `rbd` engine | An image with fio from the distribution repositories is built once. `--job FILE` runs your own job, with `${POOL}` and `${RBDNAME}`. |
| `s3` | [warp](https://github.com/minio/warp) (`minio/warp` image, pinned to v1.3.1) | `--op put\|get\|mixed\|delete\|list\|stat`, `--obj-size`, `--concurrent`, `--objects`, `--time`. Load is spread over every running RGW. One result row per operation (mixed: PUT, GET, STAT, DELETE). |

`./localceph.sh bench --help` lists every option.

How the benchmarks run:
- **Pool:** each run uses a fresh pool, `localceph-bench`, with a fixed
  `--pg-num` (default 32) and the autoscaler off. The pool is deleted
  afterwards, even when the run fails; `--keep` leaves it.
- **No client cache:** librbd's writeback cache is turned off for `rbd` and
  `fio`, so writes are acknowledged by the OSDs and not by client memory.
  With the cache on, `rbd bench` showed about 38 times more write IOPS on the
  same cluster.
- **Pre-filled reads:** read tests write the whole image first, so reads hit
  real data and not empty space.
- **S3 bucket:** `bench s3` uses the bucket `localceph-bench` and removes it
  afterwards. The S3 keys are passed to warp as environment variables, not
  on the command line. Latency (avg, p99) comes from warp's whole-run report.
- **Healthy cluster only:** a run refuses to start unless the cluster is
  `HEALTH_OK`. `--force` overrides this.

### Benchmarks on several hosts

With `hosts` set, every host is a client and all of them start each test
at the same moment, so the cluster gets more load than one machine can send:

```bash
./localceph.sh bench rados                    # every host writes, then reads its own objects
./localceph.sh bench fio --rw randread        # one RBD image per client, pre-filled first
./localceph.sh bench s3 --concurrent 16       # warp: one client per host, 16 requests each
./localceph.sh bench rbd --clients node1,node2   # only these hosts as clients
```

- **Totals** add up the clients' MiB/s and IOPS. Average latency is weighted
  by IOPS, and p99 is the worst client's. The numbers for each client are
  printed too, and kept in `clients.tsv`.
- **S3** uses warp's distributed mode: a warp client on each host (port 7761,
  which the `benchmark` profile's firewall check includes), driven by a
  coordinator on the first client host. warp merges the results itself and
  reports throughput per RGW and per client.
- **Results** go to `<time>-<tool>-<release>-<N>clients/`, with each client's
  raw output and `host.txt` under `clients/<host>/`.
- **Interrupting** (Ctrl-C) stops the clients and removes the benchmark pool.
- `--fresh`, `--versions` and `--job` are single-host only for now.
- Clients that also run OSDs share CPU and network with them; the caveats say so.

### Results

Each run is saved in `results_dir` (default `./localceph-results`):

```
localceph-results/
├── summary.tsv                       # one line per test, every run: easy to diff or plot
└── 20261207-222028-rados-umbrella/
    ├── command.txt                   # exact command, to repeat it
    ├── summary.tsv                   # this run's results
    ├── rados-write.txt …             # raw tool output (fio: fio.json/fio.txt; s3: warp.txt, warp.json, warp.json.zst)
    ├── warnings.txt                  # caveats below
    ├── host.txt                      # CPU, governor, memory, disks, filesystem
    └── cluster/                      # versions, osd tree/df/metadata, pool detail, config dump, ceph.conf
```

`summary.tsv` columns: batch, time, label, release, tool, test, params,
MiB_s, IOPS, avg_lat_ms, p99_lat_ms, osds, backing (file/disk/mixed),
pool_size, dir. `--label TEXT` tags a run, for example `--label shards-8`.

### Caveats are printed with every result

- **Image-file OSDs** measure the host filesystem, not a disk.
- **Single host:** replication traffic never crosses a real network.
- **Pool size above 1 on image files:** every replica goes to the same filesystem.
- **Debug logging is on.**
- **CPU governor is not `performance`.**

### Settings for benchmarking

```ini
profile        = benchmark               # refuse image-file OSDs and DEBUG
osd_devices    = /dev/nvme1n1, /dev/nvme2n1, /dev/nvme3n1
osd_db_devices = /dev/nvme0n1p1, /dev/nvme0n1p2, -    # optional DB/WAL per OSD; '-' = none
osd_cpus       = 0-3, 4-7, 8-11          # pin each OSD's container to CPUs
osd_memory_target = 4G
ceph_options   = osd_op_num_shards=8, bluestore_cache_autotune=false
results_dir    = ./localceph-results
warp_image     = docker.io/minio/warp:v1.3.1   # S3 benchmark tool
```

- **Root:** disks, DB devices and `osd_cpus` need root. Rootless podman cannot
  pin CPUs unless the cgroup `cpuset` controller is delegated to your user.
- **When settings apply:** `ceph_options` is written to `ceph.conf [global]`,
  so restart the daemons to apply it (`./localceph.sh restart all`).
  `osd_cpus` applies when an OSD container is created (`purge`, then `up`).
- **Small image files:** with the `dev` profile, when OSDs are image files,
  `bluestore_bluefs_warn_ratio` is raised to 0.25. BlueStore's database
  (about 750M) is over the default 6% on a 10G file, and would otherwise
  leave the cluster in `HEALTH_WARN`. The option and the warning are new in
  umbrella (v21); on squid and tentacle there is nothing to raise.
- **Deleted S3 data:** RGW frees it in the background (garbage collection),
  by default only after 2 hours, so a test that rewrites data can fill small
  OSDs meanwhile. The `dev` profile frees it after 5 minutes
  (`rgw_gc_obj_min_wait` and `rgw_gc_processor_period` = 300). To free it
  now: `podman exec localceph-mon.a radosgw-admin gc process --include-all`.
- **Host disk space:** image files are sparse: they start almost empty and
  grow on the host disk as data is written, up to `osd_size` each. `check`
  adds up what the files can still grow by and warns when that would not
  fit, or would bring the disk down to the monitor's low-space warning
  (`MON_DISK_LOW`, at 10% free with `dev`, 30% otherwise; the monitor's data
  shares the disk). BlueStore reuses space freed inside a file but does not
  give it back to the host: only `purge` does.
- **Image files on an SSD:** Ceph cannot see the disk under an image file
  and tunes the OSD for a hard disk (1 op shard, I/O scheduler sized for
  315 IOPS, device class `hdd`). When the filesystem under `data_dir` is on
  an SSD or NVMe, `up` sets `bluestore_debug_enforce_settings = ssd` for
  those OSDs and gives them device class `ssd`; `up` shows `file:10G ssd`.
  An OSD that was already running needs a restart to pick up the settings.

## Configuration

Settings are applied in this order, each overriding the one before:

1. Built-in defaults
2. The profile's defaults (`production` sets pool size 3)
3. The first config file found: `$CONFIG`, `./localceph.conf`,
   `~/.config/localceph/localceph.conf`, `/etc/localceph/localceph.conf`
4. A layout (`--layout` or `LAYOUT=`)
5. Environment variables: `MON`, `MGR`, `OSD`, `RGW`, `VERSION`, `IMAGE`,
   `RUNTIME`, `DATA_DIR`

Run `./localceph.sh init` to get a config file with every setting explained.
The main ones are:

```ini
version     = umbrella          # umbrella (v21), tentacle (v20), squid (v19)
osd_devices = /dev/sdb, /dev/sdc   # empty = image files in data_dir
osd_size    = 10G               # size of each image file
pool_size   = auto              # replicas; auto = number of OSDs, at most 3
host_ip     = 127.0.0.1         # use a LAN IP to reach the cluster from elsewhere
rgw_port    = 8080
rgw_bind    = 0.0.0.0           # S3 only: reachable from the network (default: host_ip)
rgw_dns_name = localhost        # virtual-hosted style: http://<bucket>.localhost:8080
rgw_tls     = true              # S3 over HTTPS (certificate made for you, or rgw_tls_cert/_key)
rgw_lb      = true              # one S3 address (port 7480) in front of every RGW
pools       = rbd:rbd, data     # created on up; name or name:application
                                # add :ec or :ec=4+2 for erasure coding
rgw_data_pool = ec              # S3 object data erasure coded (new clusters)
buckets     = models:quota=50G, logs:expire=7   # S3 buckets made on up
s3_quota    = 100G              # most data the S3 user may hold
```

Other environment variables: `FORCE=1` erases disks that have data and skips
the prompt, and `DEBUG=osd,rgw` (or `all`) turns on verbose daemon logs.

## Erasure-coded pools

Erasure coding stores each object as k data chunks plus m coding chunks on
k+m different hosts (or OSDs), instead of whole copies: 4+2 survives two
failures and uses 1.5x the space, where 3 copies use 3x.

```ini
pools         = data:rgw:ec, wide:ec=4+2, vms:rbd:ec
rgw_data_pool = ec          # S3 object data (the bucket index stays replicated)
```

- `ec` alone picks the widest of 4+2, 2+2 and 2+1 that fits: 6 or more
  hosts with OSDs give 4+2 per host. With fewer hosts than k+m, chunks go
  to different OSDs instead, and losing one host can lose data. `check`
  warns about that, and the `production` profile refuses it.
- `ec=K+M` asks for exact numbers; `check` fails if there are fewer than
  k+m OSDs.
- An RBD pool on EC (`vms:rbd:ec`) keeps image metadata in the replicated
  pool `vms` and the data in `vms-data`, which is set as its default data
  pool: `rbd create vms/disk1 --size 10G` just works.
- Ceph keeps writing while k+1 chunks are there (`min_size`), or k when
  m = 1. So 2+1 keeps working with a rack, host or OSD down, but with no
  spare chunk until it is back: a second failure then loses what was
  written meanwhile. m = 2 (2+2, 4+2) keeps one spare; `production` warns
  about m = 1.
- A pool cannot change type. `up` keeps an existing pool as it is and warns;
  for S3 data, set `rgw_data_pool` before the first `up`.
- `remove-host` refuses to leave fewer hosts than an EC pool's k+m (unless
  `FORCE=1`), and changing `pool_size` leaves EC pools alone.

## S3 buckets, quotas and lifecycle

`up` can create S3 buckets and keep their quota, versioning and lifecycle
as the config says:

```ini
buckets  = models:quota=50G, logs:expire=7, backups:versioning:noncurrent=30, uploads:objects=100000
s3_quota = 100G          # most data the S3 user may hold over all its buckets
```

| Option | Effect |
|---|---|
| `quota=SIZE` | Uploads that would take the bucket over SIZE fail (HTTP 403). |
| `objects=N` | Uploads that would take the bucket over N objects fail. |
| `expire=DAYS` | Objects are deleted DAYS days after they were written. |
| `versioning` | Overwritten and deleted objects keep their old versions. |
| `noncurrent=DAYS` | Old versions are deleted DAYS days after they were replaced (needs `versioning`). |

- The buckets belong to `s3_user` (the keys in the env file). A bucket
  with a lifecycle also drops unfinished multipart uploads after 7 days.
- Change an option and run `up` again to apply it. Removing an option
  undoes it (versioning can only be suspended, an S3 rule), but only
  if localceph set it: a lifecycle or quota you set yourself, with the
  aws CLI for example, is kept.
- A bucket taken out of the list is left as it is, with its data:
  localceph never deletes a bucket.
- `./localceph.sh buckets` lists every bucket with its size, quota,
  versioning and lifecycle rules (`--json` for scripts).
- Ceph runs lifecycle rules once a day, at night. To test them, set
  `lifecycle_day = 60`: a "day" then lasts 60 seconds, and the rules run
  all the time (RGW restarts to apply it; the `production` profile refuses
  it). Remove it and run `up` to go back to real days.
- Requests are signed by `curl` (7.75 or newer); `check` fails if yours
  is older.

## Upgrading Ceph

```bash
./localceph.sh upgrade --to umbrella     # or --image quay.io/ceph/ceph:v21.2.0
```

The cluster keeps serving while localceph restarts each daemon on the new
image, in the order Ceph's release notes give for clusters it does not
manage itself:

1. **Checks:** every PG active+clean (it waits up to 2 minutes for that),
   the new image downloaded on every host, and the step allowed: forward
   only, at most two releases (squid → umbrella is fine).
2. `noout`, so restarting OSDs do not start data moving.
3. **Monitors** one at a time, each back in quorum before the next.
4. **Managers**, standbys first, the active one last.
5. **OSDs** one host at a time (one OSD at a time on one host), each once
   `ceph osd ok-to-stop` agrees, and every PG active again before the next.
6. **RGWs** one at a time; with `rgw_lb`, the balancer sends requests to
   the others meanwhile.
7. `require-osd-release` the new release, `noout` off, and the config's
   `version` updated so a new cluster starts on it too.

A daemon's data stays on its host; only its container is made again. If
the upgrade stops halfway (Ctrl-C, a host down), `up` refuses to run, and
`./localceph.sh upgrade` continues where it stopped. With pools of one copy
(`pool_size = 1`), restarting the OSD makes data unavailable for a few
seconds: `dev` goes ahead with a warning, other profiles need `FORCE=1`.

Tested with S3 requests every half second through the balancer: squid →
umbrella on 4 hosts, and squid → tentacle interrupted and continued, with
no failed request after the balancer retry fix (HAProxy retries a refused
connection on another RGW).

## OSD storage

- **Image files** (default): BlueStore uses a sparse file in
  `data_dir/osd/ceph-N/block`. No root is needed. Good for development and QA.
  Not suitable for benchmarking, because you measure the host filesystem.
  The file only grows: deleting objects frees space inside it, not on the
  disk (Ceph sends no discards to a file). `./localceph.sh reclaim` gives
  it back: each OSD stops for a moment, the areas BlueStore does not use
  (`ceph-bluestore-tool free-dump`) become holes in the file, and
  `fsck --deep` checks every byte before the OSD starts again. It also
  runs RGW's garbage collection first, so recently deleted S3 objects
  count. With one copy of the data (`pool_size = 1`), it is unavailable
  for those seconds. Ctrl-C lets the OSD in progress finish (checked and
  running again) and then stops; a second Ctrl-C leaves at once, and
  that OSD still finishes on its own, with `noout` left set until you
  unset it.
- **Disks**: list them in `osd_devices`, one per OSD in order. Needs root
  (`sudo`). A disk that has a filesystem, partitions or other signatures is
  refused unless `FORCE=1` is set. If there are more OSDs than disks, the
  extra OSDs use image files.

## Where things live

Rootless: `~/.local/share/localceph`. As root: `/var/lib/localceph`.

```
etc/ceph.conf, etc/ceph.client.admin.keyring   # client config
mon/ mgr/ osd/ rgw/                            # daemon data
env                                            # source it for client env vars
etc/rgw.crt, etc/rgw-ca.crt, tls/              # S3 certificate and its CA (rgw_tls)
lb/haproxy.cfg                                 # S3 balancer config (rgw_lb)
cluster-info.txt                               # endpoints and keys
localceph.log                                  # detailed log of every run
state                                          # fsid, image, S3 keys
```

Containers are named `localceph-<daemon>` (e.g. `localceph-osd.0`), use host
networking, and carry the label `localceph=1`.

## Ports

| Daemon | Port |
|---|---|
| MON a, b, c, … | 3300, 3301, … (msgr2) and 6789, 6790, … (msgr1) |
| MGR, OSD | 6800–7300, chosen by Ceph |
| RGW 0, 1, … | 8080, 8081, … |
| S3 balancer (`rgw_lb`) | 7480 (`rgw_lb_port`) |

Everything listens on `host_ip` (127.0.0.1 by default: this machine only).
To let other machines use S3 while the rest of Ceph stays local, set
`rgw_bind = 0.0.0.0` and run `up` again; it recreates the RGW containers
(S3 pauses a few seconds, no data is lost). Open the port in the firewall
if needed, e.g. `sudo firewall-cmd --add-port=8080/tcp`.

S3 clients that put the bucket in the host name (virtual-hosted style:
`http://<bucket>.<name>:8080/key`, e.g. LMCache's S3 connector) need
`rgw_dns_name`. Set it to the name clients use, e.g. `localhost`; then
`<bucket>.<name>` must resolve too (`*.localhost` does on most Linux, else
add wildcard DNS or `/etc/hosts` lines). `check` tells you, `up` recreates
the RGW containers when it changes, and `info` shows the bucket URL.

### HTTPS and one S3 address for every RGW

`rgw_tls = true` makes every RGW serve HTTPS on its port. Without
`rgw_tls_cert` and `rgw_tls_key`, localceph makes a certificate for the host
addresses, `localhost` and `rgw_dns_name` (and `*.rgw_dns_name`), signed by
a CA of its own kept in `data_dir/tls`. Clients trust `etc/rgw-ca.crt`,
which the `env` file sets as `AWS_CA_BUNDLE`; `curl --cacert` takes it too.
The CA stays the same when the certificate is made again for new addresses.
For bucket names over HTTPS, use a name with a dot, such as
`rgw_dns_name = s3.localhost`: TLS clients refuse `*.localhost`.

`rgw_lb = true` starts HAProxy (`docker.io/library/haproxy:3.2-alpine`,
`rgw_lb_image`) on port 7480 (`rgw_lb_port`). It spreads connections over
every RGW and stops using one that fails its health check (`GET /` every 2
seconds), so S3 keeps working while an RGW restarts. It forwards TCP, so
HTTPS goes through to the RGWs. `AWS_ENDPOINT_URL` in the `env` file points
at it, and `info` shows it as "S3 balanced". On several hosts it runs on the
first host with an RGW: one balancer, not a highly available pair.

Both take effect at the next `up` (the RGWs restart; data is kept).

## Limitations (0.0.1)

- One single-host cluster per user, because its container names are not
  namespaced yet. (Containers of a multi-host cluster carry the host name.)
- On one host you can add daemons, but not remove them. Use `purge` and then
  `up`. On several hosts, `remove-host` removes a whole host.
- `upgrade` moves forward only (Ceph cannot downgrade), at most two
  releases at a time. Tested squid → tentacle → umbrella on simulated hosts.
- Several hosts: tested with simulated hosts on one machine (loopback
  addresses), not yet across real machines.
- The S3 balancer (`rgw_lb`) is one HAProxy on one host: if that host goes
  down, clients must use the RGW addresses directly (no floating address).
- Web UI: "Set up access" (`ssh-setup`) not yet tested with a real password
  on a real remote host.
- Tested with rootless podman on Rocky Linux 10, with Ceph Umbrella v21.2.0
  and Tentacle v20.2.5. Not yet tested: docker, real disks (`osd_devices`,
  `osd_db_devices`), `osd_cpus` as root, and Squid.

## Contributing

Bug reports and pull requests are welcome: see [CONTRIBUTING.md](CONTRIBUTING.md).

## License

Apache License 2.0. See [LICENSE](LICENSE).
