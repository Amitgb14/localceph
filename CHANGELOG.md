# Changelog

## 0.0.1 (2026-12-12)

First release.

- **Cluster**: `up`, `down`, `purge`, `status`, `info`, `wait`, `ceph`,
  `shell`, `logs`. MON, MGR, OSD and RGW in rootless podman (or docker) from
  `quay.io/ceph/ceph`. Ceph Umbrella v21 by default.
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
- **Web UI** (`ui`): Overview, Setup, Hosts, Daemons, Benchmarks (with
  charts), Logs and Activity, on 127.0.0.1 through an SSH tunnel.
