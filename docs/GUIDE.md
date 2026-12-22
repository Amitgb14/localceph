# localceph: a simple guide

localceph gives you a working Ceph cluster in one command, for testing and
benchmarking. It is **not for production**.

Everything runs in containers. You need a **Linux** machine with **bash 4.3
or newer** and **podman** (or docker), nothing else.

On a Mac? See [Using a Mac](#11-using-a-mac) at the end.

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
./localceph.sh rados df     # and any rados command after "rados"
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

**From other machines (S3):** by default S3 answers only on this machine
(`127.0.0.1`). To open it to your network:

```bash
./localceph.sh config set rgw_bind=0.0.0.0
./localceph.sh up                              # restarts S3 only, keeps your data
sudo firewall-cmd --add-port=8080/tcp          # if a firewall blocks it
```

Then use `http://<this machine's IP>:8080` with the same keys. To close it
again: `./localceph.sh config unset rgw_bind`, then `up`.

> Anyone on the network who has the keys can use S3. Keep them private.

**Bucket in the host name (virtual-hosted style):** some S3 clients reach a
bucket as `http://<bucket>.<host>:8080/key` instead of
`http://<host>:8080/<bucket>/key` (LMCache's S3 connector does). Tell S3 which
host name to expect:

```bash
./localceph.sh config set rgw_dns_name=localhost
./localceph.sh up                              # restarts S3 only, keeps your data
```

Then `http://mybucket.localhost:8080` reaches the bucket `mybucket`. Names
ending in `.localhost` resolve on most Linux; for another name, add wildcard
DNS or `/etc/hosts` lines (`./localceph.sh check` warns when they are
missing). To turn it off: `./localceph.sh config unset rgw_dns_name`, then `up`.

**Erasure coding (less space than copies):** for a new cluster,

```bash
./localceph.sh config set rgw_data_pool=ec pools="vms:rbd:ec"
./localceph.sh up
```

S3 data and the RBD pool's data are then stored as k+m chunks (k+m chosen
from the number of hosts and OSDs; `ec=4+2` to choose). See the README's
"Erasure-coded pools" for the details.

**Buckets with limits and clean-up rules:**

```bash
./localceph.sh config set buckets="models:quota=50G, logs:expire=7"
./localceph.sh up
./localceph.sh buckets                         # size, quota, versioning, lifecycle
```

`up` makes the buckets, limits `models` to 50G, and deletes objects in
`logs` a week after they were written. Add `versioning` to keep old
versions, and `noncurrent=30` to delete those after 30 days. Running
`up` again applies changes; buckets are never deleted. To see the clean-up
work without waiting days, add `lifecycle_day=60` (a "day" then lasts a
minute). See the README's "S3 buckets, quotas and lifecycle".

**HTTPS, and one address for several RGWs:**

```bash
./localceph.sh config set rgw_tls=true rgw_lb=true
./localceph.sh up                              # restarts S3 only, keeps your data
. ~/.local/share/localceph/env                 # AWS_ENDPOINT_URL=https://…:7480, AWS_CA_BUNDLE
aws s3 ls
```

localceph makes the certificate and a CA for it; clients trust the CA file
that `info` shows (`curl --cacert <file>`). To use your own certificate:
`config set rgw_tls_cert=/path/s3.crt rgw_tls_key=/path/s3.key`. With
HTTPS, bucket names in the host need a name with a dot:
`config set rgw_dns_name=s3.localhost`. Port 7480 is the balancer: it sends
each connection to an RGW that is up. To turn either off:
`./localceph.sh config set rgw_tls=false` (or `rgw_lb=false`), then `up`.

**Move to a newer Ceph without starting over:**

```bash
./localceph.sh upgrade --to umbrella
```

It restarts each part of the cluster on the new release, one at a time,
while the cluster keeps working; your data stays. If it stops halfway, run
`./localceph.sh upgrade` again to finish. Ceph only goes forward, at most
two releases at a time.

**Get disk space back after deleting objects:**

```bash
./localceph.sh reclaim
```

The cluster's storage file does not shrink by itself when you delete
objects. `reclaim` gives the unused space back to your disk, one storage
daemon at a time, checking the data before it starts again.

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

### Choose the Ceph release

| Release | Version | |
|---|---|---|
| `umbrella` | v21.2.0 | the default |
| `tentacle` | v20.2.5 | |
| `squid` | v19.2.7 | not tested with localceph yet |

`up` downloads the release you pick; there's no separate pull step. A
running cluster can't change release, so **delete it first**. For example,
to switch to Squid:

```bash
./localceph.sh purge                       # deletes the cluster and its data
./localceph.sh config set version=squid    # remember Squid from now on
./localceph.sh up                          # downloads Squid and starts it
```

- **Just once**, without saving it: `VERSION=squid ./localceph.sh up`
- **Download ahead**, while your cluster keeps running:
  `podman pull quay.io/ceph/ceph:v19.2.7`
- **Your benchmark results are kept**: they're not part of the cluster.
- **Compare releases** in one go (rebuilds the cluster for each):
  `./localceph.sh bench rados --versions tentacle,squid --label compare`
- **In the web UI**: purge first, then pick the release on the Setup page.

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

**Machines in racks:** tell localceph which machines share a rack, and
each copy of the data goes to a different rack:

```ini
racks = r1: node1 node2, r2: node3 node4, r3: node5 node6
```

Then `./localceph.sh up`. Try a rack failure with
`./localceph.sh stop rack:r1`, and `start rack:r1` to bring it back. New
machines join a rack with `add-host node7=192.168.1.17 --osd 4 --rack r1`.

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

## 11. Using a Mac

localceph does not run on macOS itself: Ceph needs a Linux kernel. Pick one
of these two ways.

### Way 1: a Linux server, your Mac as the screen (easiest)

Run localceph on a Linux machine, and use it from your Mac.

**Commands:** log in to the server from the Mac's Terminal, then use
localceph as usual:

```bash
ssh you@server
cd localceph
./localceph.sh up
```

**Web UI:** on the server, start it:

```bash
nohup ./localceph.sh ui > ui.log 2>&1 &
grep token= ui.log        # the link
```

Then on the Mac, open a tunnel in one Terminal window and leave it open:

```bash
ssh -N -L 8090:127.0.0.1:8090 you@server
```

and open the link in your browser: `http://localhost:8090/?token=...`

### Way 2: a Linux VM on your Mac

> Not yet tested on a real Mac. Please report what goes wrong.

This uses [Lima](https://lima-vm.io), a free tool that runs a Linux VM.

**Step 1: install Lima and start a Fedora VM** (4 CPUs, 8 GB memory, 50 GB disk):

```bash
brew install lima
limactl start --name=localceph --cpus=4 --memory=8 --disk=50 template://fedora
```

**Step 2: open a shell in the VM**, and install podman:

```bash
limactl shell localceph
sudo dnf install -y podman
```

**Step 3: copy localceph into the VM.** Your Mac's home folder is visible in
the VM (read-only), so copy it from there:

```bash
cp -r /Users/$USER/localceph ~/localceph
cd ~/localceph
./localceph.sh up
```

(If the folder is somewhere else on your Mac, use that path.)

**Step 4: use it from the Mac.** Lima forwards the VM's ports to your Mac,
so S3 is at `http://127.0.0.1:8080` and the web UI needs no tunnel. Start
it in the VM with `./localceph.sh ui`, then open the link it prints in your
Mac's browser.

**Stop the VM** when you're done (the cluster's data is kept):

```bash
limactl stop localceph
```

Next time: `limactl start localceph`, `limactl shell localceph`, then
`cd ~/localceph && ./localceph.sh up`.
