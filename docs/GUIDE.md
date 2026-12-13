# localceph: a simple guide

localceph gives you a working Ceph cluster in one command, for testing and
benchmarking. It is **not for production**.

Everything runs in containers. You need a **Linux** machine with **bash 4.3
or newer** and **podman** (or docker), nothing else. It does not run on macOS.

This guide covers the everyday tasks. The [README](../README.md) has every
option.

---

## 1. Your first cluster (one machine)

```bash
./localceph.sh up
```

That's it. You'll see each step, how long it took, and the total:

```
[1/6] Pre-flight checks (dev)           ok   0.2s  podman (rootless), ceph:v21.2.0
[2/6] Starting monitors (1)             ok   1.3s  quorum: a
...
✔ Ceph cluster is ready (HEALTH_OK) in 47s
```

Want more daemons? Put the numbers in front:

```bash
MON=3 OSD=3 RGW=1 ./localceph.sh up     # 3 monitors, 3 disks (OSDs), S3 on port 8080
```

## 2. Is it working?

```bash
./localceph.sh status       # every daemon, then the cluster health
./localceph.sh ceph -s      # any ceph command works after "ceph"
```

`HEALTH_OK` means all is well.

## 3. Use it

**From scripts or tools**, load the connection settings first:

```bash
. ~/.local/share/localceph/env
```

This sets `CEPH_CONF` for Ceph clients, and `AWS_*` for S3 tools (when you
have an RGW). For example:

```bash
aws s3 mb s3://test --endpoint-url $AWS_ENDPOINT_URL
```

## 4. Stop, start, delete

| You want to... | Run |
|---|---|
| Stop the cluster, keep the data | `./localceph.sh down` |
| Start it again | `./localceph.sh up` |
| Delete everything | `./localceph.sh purge` |

Only one cluster can run on a machine at a time.

## 5. Save your settings

Instead of typing `MON=3 OSD=3 ...` every time, save them:

```bash
./localceph.sh config set mon=3 osd=3 rgw=1
./localceph.sh config show
```

Then just run `./localceph.sh up`.

## 6. Several machines

Pick one machine to run localceph from (the *controller*). It sets up the
others over SSH.

**Step 1: give the controller access to each machine** (asks the password once):

```bash
./localceph.sh ssh-setup 192.168.1.12 --user root
./localceph.sh probe 192.168.1.12        # shows login, sudo, CPUs, memory and free disks
```

**Step 2: list the machines** in `localceph.conf`:

```ini
hosts       = node1=192.168.1.11, node2=192.168.1.12, node3=192.168.1.13
per_host    = mon=1 mgr=1 osd=4 rgw=1
osd_devices = /dev/sdb, /dev/sdc, /dev/sdd, /dev/sde
ssh_user    = root
```

> ⚠ Every disk in `osd_devices` is **erased**. Use `probe` to see which disks are free.

**Step 3: check, then start:**

```bash
./localceph.sh check      # finds problems before anything changes
./localceph.sh up
```

Add or remove a machine later:

```bash
./localceph.sh add-host node4=192.168.1.14 --osd 4
./localceph.sh remove-host node3      # moves its data away first
```

## 7. Benchmarks

```bash
./localceph.sh bench rados --label baseline        # object storage
./localceph.sh bench fio   --label baseline        # block storage (random writes)
./localceph.sh bench s3    --label baseline        # S3 (needs RGW=1)
./localceph.sh bench results                       # all saved results
```

- Each test runs for 60 seconds. Add `--time 10` for a quick run.
- `--label` names the run, so you can compare it with later runs.
- Results are saved in `./localceph-results/`.

**Tip:** with OSDs on image files (the default), you measure the machine's
filesystem, not a disk. Use `osd_devices` for real disk numbers.

## 8. Break things on purpose

See how Ceph copes when something fails:

```bash
./localceph.sh kill osd.1        # crash a daemon
./localceph.sh status            # watch Ceph react
./localceph.sh start osd.1       # bring it back
```

On several machines, `kill host:node2` fails a whole machine at once.

## 9. The web UI (beta)

Everything above, in your browser:

```bash
./localceph.sh ui
```

It prints two things to do on **your own computer**:

1. Open a tunnel: `ssh -N -L 8090:127.0.0.1:8090 you@server`
2. Open the link it shows: `http://localhost:8090/?token=...`

Keep the link private: anyone who has it can control the cluster.

To keep the UI running after you log out:

```bash
nohup ./localceph.sh ui > ui.log 2>&1 &
grep token= ui.log        # the link
```

## 10. When something goes wrong

| Problem | Try |
|---|---|
| `up` fails | `./localceph.sh check` tells you what's wrong, and how to fix it |
| A daemon is down | `./localceph.sh logs osd.1` |
| Not `HEALTH_OK` | `./localceph.sh ceph health detail` |
| "Another localceph cluster" | One is already running: use it, or `purge` it first |
| Need help from someone | `./localceph.sh collect` makes one file with all the logs |

Start over at any time with `./localceph.sh purge`, then `./localceph.sh up`.
