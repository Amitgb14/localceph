# Contributing to localceph

Thanks for helping! Bug reports, fixes, docs and ideas are all welcome.

## Reporting a bug

[Open a bug report](https://github.com/Amitgb14/localceph/issues/new?template=bug_report.yml).
The form asks for what we need. Most useful of all:

- **The command you ran**, and its full output.
- **Versions**: `./localceph.sh version`, `bash --version`, `podman --version`
  (or docker), and your Linux distribution.
- **A bug bundle**: `./localceph.sh collect` writes one `.tar.gz` file with
  status, logs and config from every host. Keys and S3 credentials are
  removed from it, but have a look before you attach it.

Never paste S3 keys, keyrings or `ui` sign-in links into an issue.

## Suggesting a feature

Open an issue first and describe what you want to do and why. A short
discussion before the code saves everyone time.

## Development setup

```bash
git clone https://github.com/Amitgb14/localceph.git
cd localceph
./localceph.sh up         # the script runs straight from the checkout
```

You need Linux, bash 4.3+, and rootless podman (or docker). For the web UI,
also Node 20+ and python3.

### The script

`localceph.sh` is a small entry file. It loads the files in `lib/`, in the
order listed in `LOCALCEPH_PARTS`, then runs the command. Each file holds
one area:

| File | What it holds |
| --- | --- |
| `output.sh` | Output, logging, steps and the error trap |
| `config.sh` | Settings: defaults, profiles, layouts, reading `localceph.conf` |
| `runtime.sh` | State file, podman/docker, starting daemons |
| `helpers.sh` | Small helpers: names, addresses, OSD sizes |
| `checks.sh` | Input checks and the pre-flight check |
| `daemons.sh` | `ceph.conf`, creating each daemon (MON, MGR, OSD, RGW), health |
| `rgw-lb.sh` | S3 over TLS (certificates) and the HAProxy balancer in front of the RGWs |
| `ec.sh` | Erasure-coded pools: choosing k+m, profiles, creating pools from `pools` |
| `buckets.sh` | S3 buckets from `buckets`: quotas, versioning, lifecycle, and the `buckets` command |
| `up.sh` | `up` on one host, and the info it prints |
| `json.sh` | `status`, and JSON output for `status` and `info` |
| `control.sh` | Failure testing on one host: `stop`, `start`, `restart`, `kill` |
| `node.sh` | Multi-host: what each host runs (`_node` actions) |
| `multi.sh` | Multi-host controller: `check`, `up`, `status`, `down`, `purge`, `remove-host` |
| `bench.sh` | Benchmarks and saved results |
| `multi-qa.sh` | Multi-host failure testing, logs and `collect` |
| `multi-bench.sh` | Multi-host benchmarks |
| `collect.sh` | The bug-report bundle |
| `commands.sh` | `profiles`, `down`, `purge`, `logs`, `ceph`, `shell`, `init`, help text |
| `config-edit.sh` | `config` and `add-host` |
| `hosts.sh` | `probe`, `ssh-setup`, `ui` |
| `main.sh` | Option parsing and the command dispatcher |

Find a command's code by searching for `cmd_<name>`, for example
`grep -n cmd_up lib/*.sh`. Files only define functions and settings;
nothing runs until `main`. A new area goes in a new file: add it to
`LOCALCEPH_PARTS`, and `release.sh` and multi-host `up` ship it too.

### The web UI

The UI is React + Vite + Tailwind in `ui/`; `ui/server.py` serves it and
runs `localceph.sh` for it (python standard library only).

```bash
cd ui && npm ci
../localceph.sh ui --port 8000                     # terminal 1: the API server
API_URL=http://127.0.0.1:8000 npm run dev          # terminal 2: the UI, live reloading
```

Open the link from terminal 1 once (`http://localhost:8000/?token=...`) to sign
in, then work on `http://localhost:5173`.

## Testing your change

Tests in `tests/` need no cluster or container runtime: run them all with
`bash tests/run.sh`, or one file with `bash tests/<file>.sh`. GitHub Actions
runs them on every pull request (`.github/workflows/tests.yml`), with
openssl, python3 and haproxy installed so that no test is skipped. They load the
script's functions without running a command, and cover settings, options,
config files, host lists, the generated `ceph.conf`, redaction, erasure-coded
pools, S3 over TLS and the balancer, and buckets. Ceph, S3 and containers
are faked: a test replaces a function such as `ceph_cmd` or `s3_req` with
one that answers from a table and records what it was asked.

To add tests, start a `tests/test_<topic>.sh` with
`source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"`, use its helpers (`eq`,
`ok`, `no`, `dies`, `lives`) and end it with `finish`. Check that a new test
fails without your change: `LOCALCEPH_SH=/path/to/old/localceph.sh bash
tests/<file>.sh` runs it against another copy of the script (with its
`lib/` folder next to it, e.g. a second checkout).

Anything that starts containers has no tests yet, so please also test by
hand and say how in your pull request:

- **Script**: `for f in localceph.sh lib/*.sh; do bash -n "$f"; done` and
  `bash tests/run.sh`, then run what you changed against a real cluster: at
  least `up`, `status`, and `purge`; for benchmarks, a short run
  (`--time 10`). For error paths, check the message and the exit code.
- **Several hosts**: if you change multi-host code, say whether you tested
  on real machines or with simulated hosts on one machine.
- **Web UI**: `npm run build` must pass with no errors. Check the page in
  dark **and** light, and at phone width (375px), and add screenshots.

Only one cluster can exist on a machine at a time (even a stopped one), so
`purge` yours before testing a fresh `up`, or test on another machine.

## Style

**Bash**

- The script runs with `set -Eeuo pipefail`: guard commands that may fail
  on purpose (`|| true`).
- Errors say what went wrong and how to fix it:
  `die "Port 8080 is in use." "stop it, or set rgw_port in the config"`.
- Keep exit codes stable: scripts and CI depend on them (see `--help`).
- Never print or log secrets (keys, keyrings, passwords, UI tokens).

**Web UI**

- Use the existing components and colour tokens; no raw colours.
- Unknown values show as `—`, never `0`.
- Every status has an icon and a word, never colour alone.

**Text**

Write messages and docs in short, plain sentences, for someone who has never
used Ceph.

## Pull requests

- One change per pull request.
- Update the README, `docs/GUIDE.md` and `CHANGELOG.md` when behaviour
  changes.
- Describe what you changed, why, and how you tested it.

## License

By contributing, you agree that your contributions are licensed under the
[Apache License 2.0](LICENSE), like the rest of the project.
