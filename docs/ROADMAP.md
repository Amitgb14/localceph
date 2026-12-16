# localceph roadmap

Goal: **the simplest way to run Ceph, from a laptop to a production
cluster.** One script, one config file, any Linux with podman or docker.
The same tool that makes a throwaway test cluster runs the real one.

This is a plan, not a promise: it changes as we learn. Status as of
2026-12-15.

## Why another tool

| Tool | Good at | Where it gets in the way |
|---|---|---|
| cephadm | Ceph's own installer, full feature set | Many concepts (orchestrator, service specs, placement), Python + systemd + root on every host, hard to make throwaway clusters |
| Rook | Ceph on Kubernetes | Needs Kubernetes; heavy if you only want storage |
| MicroCeph | Simple, Canonical-supported | Snap only (mainly Ubuntu), few services, no S3 balancer, no built-in testing |
| vstart.sh | Ceph developers | Built from source, not for users |

What localceph does differently:

- **One config file** describes the cluster: hosts, disks, daemons per host.
  `up` makes the cluster match it, every time (it is safe to run again).
- **It checks before it acts.** `check` tells you what is wrong and how to
  fix it, before anything is touched.
- **Testing is built in.** Benchmarks (`bench`), failure tests
  (`stop`/`kill`/`restart`), and a report bundle (`collect`), so you can
  prove a layout works before you rely on it.
- **Plain output.** Every error says what happened and what to do.

## What "production ready" means for localceph

A cluster can be called production ready when all of these are true:

1. It survives reboots and daemon crashes on its own.
2. You can replace a failed disk and a failed host without losing data.
3. You can upgrade Ceph (and localceph) without downtime.
4. You can see its health (metrics and alerts) without logging in.
5. Its secrets are protected and its network endpoints are encrypted.
6. Every release is tested on real multi-host clusters, including failures
   and upgrades, and the release notes say what was tested.

Phases 1 to 4 below get there. Phases 2 and 4 are the hard part: data safety and trust.

## Phase 0: done

- Single host and multi-host (SSH), profiles (dev, benchmark, production),
  layouts, `add-host` / `remove-host`, pre-flight `check`.
- Benchmarks (fio, warp), failure tests, `collect`, web UI.
- Script split into `lib/` files.
- S3 over TLS and an HAProxy balancer in front of the RGWs (PR #8).

## Phase 1: production layouts (in progress)

Model real production designs.

- [ ] Erasure-coded pools, including S3 data and RBD (PR #9).
- [ ] Buckets, quotas and lifecycle rules from the config file.
- [ ] Large layouts: racks and rooms in CRUSH (`<host>.rack = r1`),
      failure domain per pool, separate cluster network checks.
- [ ] Highly available S3 address: keepalived with a floating IP in front of
      two balancers.

## Phase 2: day-2 operations (the must-haves)

Without these, it is not a production tool.

- [ ] **Survive reboots**: generate systemd units (podman quadlets, or
      `--restart` policies for docker) so daemons start at boot and restart
      after a crash, without running `up`.
- [ ] **Disk replacement**: `replace-osd osd.N --device /dev/sdX` (drain,
      remove, recreate on the new disk), and `add-osd` on a running host.
- [ ] **Rolling upgrades**: Ceph release to release, one daemon at a time in
      Ceph's order (mon, mgr, osd, rgw), waiting for `ok-to-stop` and
      HEALTH_OK between steps; stop on the first problem.
- [ ] **localceph upgrades**: a newer localceph can manage a cluster made by
      an older one (state file versioning, migrations).
- [ ] **Backup of what cannot be rebuilt**: keys, config, state
      (`backup` / `restore` of the controller's data directory).
- [ ] Real disks and root as the default path for production (today most
      testing is rootless with image files).

## Phase 3: visibility and security

- [ ] Metrics: enable the mgr Prometheus module, node exporter per host;
      optional Prometheus + Grafana + Alertmanager with Ceph's dashboards.
- [ ] Ceph dashboard with TLS, behind `ui` or on its own.
- [ ] Alerts that matter: disk full soon, OSD down, PGs not clean, clock skew.
- [ ] Secrets: keys never in output by default (`info --show-keys` to see
      them), files 0600, a documented key rotation.
- [ ] msgr2 secure mode (encrypted traffic between daemons) as an option.
- [ ] Firewall rules generated and checked for every host.

## Phase 4: trust (proof it works)

- [ ] CI with real multi-host clusters (VMs), on every pull request:
      `up`, I/O, kill a host, replace a disk, upgrade, `down` / `up`.
- [ ] Long-running soak test (days of S3 + RBD load with failures injected).
- [ ] Tested matrix per release: distributions (Rocky/RHEL, Ubuntu, Debian),
      podman and docker, Ceph releases (current and previous).
- [ ] Versioning: semver, a changelog that lists what was tested, signed
      release tarballs. No tags until tested (as today).
- [ ] Clear support policy: which Ceph releases, which OSes, how long.
- [ ] Documentation site: install, day-2 runbooks (disk failed, host down,
      upgrade), troubleshooting.

## Phase 5: more services (after production is solid)

- CephFS (MDS) and NFS (Ganesha).
- RBD for VMs and Kubernetes (CSI configuration help).
- S3 multi-site (two clusters replicating).
- Adopting an existing cephadm cluster, or handing one over to cephadm.

## Decisions to make

- **Language.** Bash keeps the tool to one dependency-free script, but
  upgrades, state migration and error handling get harder past ~10k lines.
  Option: keep the bash CLI as the front end and move the logic into a
  single static binary (Go) later. Decide before Phase 2's upgrade work.
- **Positioning against cephadm.** localceph could stay a separate
  orchestrator, or produce cephadm-compatible clusters and focus on the
  simple config, checks and testing on top. The second is less work to keep
  production-grade, the first is simpler for users.
- **Support.** Who answers when a production cluster breaks: community only,
  or a paid option later.

## Order of work

1. Finish Phase 1 items already started (EC pools).
2. Phase 2 reboot survival, then disk replacement: the biggest risks.
3. Phase 4 CI on real VMs early, so everything after is tested for real.
4. Rolling upgrades.
5. Phase 3, then the rest of Phase 1.
