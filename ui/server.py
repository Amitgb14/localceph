#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""localceph web UI server.

Serves the built UI (dist/) and a small JSON API that runs localceph.sh.
Started by `localceph.sh ui`; listens on 127.0.0.1 only, so other machines
reach it through an SSH tunnel. Python standard library only.

Safety:
- A token (from `localceph.sh ui`, in LOCALCEPH_UI_TOKEN) signs the browser
  in once; after that an HttpOnly, SameSite=Strict cookie carries it.
- Requests must name localhost as their Host (no DNS rebinding), and POSTs
  must be JSON from the same origin.
- Only known commands run, every argument is checked, and only one command
  runs at a time (localceph.sh also locks).
"""

import argparse
import hmac
import json
import mimetypes
import os
import re
import signal
import subprocess
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

SCRIPT = os.environ.get("LOCALCEPH_SCRIPT", "")
TOKEN = os.environ.get("LOCALCEPH_UI_TOKEN", "")
COOKIE = "localceph_ui"
ANSI = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")
MAX_OUTPUT = 2_000_000
CACHE_DIR = os.path.join(os.path.expanduser("~"), ".cache", "localceph-ui")

NAME = r"[a-z][a-z0-9-]{0,30}"
HOST_NAME = re.compile(rf"^{NAME}$")
TARGET = re.compile(rf"^(all|mon|mgr|osd|rgw|host:{NAME}|osd\.\d+|(mon|mgr)\.[a-z0-9-]+|rgw\.[a-z0-9.-]+)$")
DAEMON = re.compile(r"^(osd\.\d+|(mon|mgr)\.[a-z0-9-]+|rgw\.[a-z0-9.-]+)$")
ADDRESS = re.compile(r"^[A-Za-z0-9.:-]{1,64}$")
VALUE = re.compile(r"^[A-Za-z0-9._:+-]{1,40}$")
DEVICES = re.compile(r"^[A-Za-z0-9/_.,:-]{1,400}$")
CONFIG_KEY = re.compile(r"^([a-z][a-z0-9-]{0,30}\.)?[a-z][a-z0-9_]{1,30}$")
CONFIG_VALUE = re.compile(r"^[^\n\r#]{0,1000}$")
USER = re.compile(r"^[a-z_][a-z0-9_.-]{0,31}$")
SIGNALS = {"KILL", "TERM", "INT", "STOP", "CONT", "HUP", "ABRT"}

BENCH_KEYS = {
    "rados": {"type", "time", "block-size", "threads", "pg-num"},
    "rbd": {"io-type", "io-size", "io-pattern", "io-total", "threads", "image-size", "pg-num"},
    "fio": {"rw", "bs", "iodepth", "numjobs", "time", "size", "pg-num"},
    "s3": {"op", "obj-size", "concurrent", "objects", "time"},
}


class BadRequest(Exception):
    pass


def need(cond, msg):
    if not cond:
        raise BadRequest(msg)


def as_int(v, name, lo=0, hi=1_000_000):
    try:
        n = int(v)
    except (TypeError, ValueError):
        raise BadRequest(f"{name} must be a number")
    need(lo <= n <= hi, f"{name} must be between {lo} and {hi}")
    return n


# ------------------------------------------------------------ commands ---

def build_command(req, job_id):
    """Turn a request body into (argv after the script, title, output file)."""
    cmd = req.get("cmd")
    out_file = None
    if cmd in ("up",):
        args = ["up"] + (["--ignore-checks"] if req.get("ignore_checks") else [])
        title = "Start cluster (up)"
    elif cmd in ("down", "check", "wait"):
        args = [cmd]
        title = {"down": "Stop cluster (down)", "check": "Pre-flight check", "wait": "Wait for HEALTH_OK"}[cmd]
    elif cmd in ("stop", "kill", "start", "restart"):
        targets = req.get("targets") or []
        need(isinstance(targets, list) and 0 < len(targets) <= 64, "targets: give one or more daemons")
        for t in targets:
            need(isinstance(t, str) and TARGET.match(t), f"not a daemon: {t!r}")
        args = [cmd] + targets
        if cmd == "kill" and req.get("signal"):
            need(req["signal"] in SIGNALS, "signal: not allowed")
            args += ["--signal", req["signal"]]
        if "wait" in req:
            args.append("--wait" if req["wait"] else "--no-wait")
        title = f"{cmd.capitalize()} {' '.join(targets)}"
    elif cmd == "remove-host":
        name = req.get("name", "")
        need(HOST_NAME.match(name or ""), "name: not a host name")
        args = ["remove-host", name, "--yes"]
        if req.get("timeout"):
            args += ["--timeout", str(as_int(req["timeout"], "timeout", 60, 86400))]
        title = f"Remove host {name}"
    elif cmd == "add-host":
        name, addr = req.get("name", ""), req.get("addr", "")
        need(HOST_NAME.match(name or ""), "name: lowercase letters, digits and '-'")
        need(ADDRESS.match(addr or ""), "address: not valid")
        args = ["add-host", f"{name}={addr}"]
        for k, hi in (("mon", 1), ("mgr", 1), ("osd", 64), ("rgw", 8)):
            if req.get(k) is not None and req.get(k) != "":
                args += [f"--{k}", str(as_int(req[k], k, 0, hi))]
        devices = (req.get("devices") or "").replace(" ", "")
        if devices:
            need(DEVICES.match(devices), "devices: a comma-separated list of paths")
            args += ["--devices", devices]
        if req.get("check_only"):
            args.append("--check-only")
        if req.get("ignore_checks"):
            args.append("--ignore-checks")
        title = f"{'Check' if req.get('check_only') else 'Add'} host {name}"
    elif cmd == "bench":
        tool = req.get("tool")
        need(tool in BENCH_KEYS, "tool: rados, rbd, fio or s3")
        args = ["bench", tool]
        opts = req.get("options") or {}
        need(isinstance(opts, dict), "options: an object")
        for k, v in opts.items():
            if v is None or v == "":
                continue
            need(k in BENCH_KEYS[tool], f"{tool} has no option {k}")
            need(VALUE.match(str(v)), f"{k}: not a valid value")
            args += [f"--{k}", str(v)]
        clients = req.get("clients") or []
        if clients:
            need(isinstance(clients, list) and all(isinstance(c, str) and HOST_NAME.match(c) for c in clients), "clients: host names")
            args += ["--clients", ",".join(clients)]
        if req.get("label"):
            need(VALUE.match(req["label"]), "label: letters, digits and ._:+- only")
            args += ["--label", req["label"]]
        if req.get("force"):
            args.append("--force")
        title = f"Benchmark {tool}"
    elif cmd == "collect":
        os.makedirs(CACHE_DIR, mode=0o700, exist_ok=True)
        out_file = os.path.join(CACHE_DIR, f"localceph-collect-{time.strftime('%Y%m%d-%H%M%S')}-{job_id}.tar.gz")
        args = ["collect", "-o", out_file]
        title = "Collect bug report"
    elif cmd == "ssh-setup":
        addr, user, pw = req.get("addr", ""), req.get("user", ""), req.get("password", "")
        need(isinstance(addr, str) and ADDRESS.match(addr), "addr: not an address")
        need(isinstance(user, str) and USER.match(user), "user: not a user name")
        need(isinstance(pw, str) and 0 < len(pw) <= 1024 and not any(c in pw for c in "\n\r\0"), "password: give the password")
        args = ["ssh-setup", addr, "--user", user] + (["--sudo"] if req.get("sudo") else [])
        title = f"Set up SSH access to {user}@{addr}"
    elif cmd == "purge":
        args = ["purge", "--yes"]
        title = "Purge cluster"
    else:
        raise BadRequest(f"unknown command: {cmd!r}")
    return args, title, out_file


class Job:
    def __init__(self, jid, args, title, out_file):
        self.id, self.args, self.title, self.out_file = jid, args, title, out_file
        self.state, self.exit_code = "running", None
        self.started, self.ended = time.time(), None
        self.output, self.truncated = "", False
        self.proc = None
        self.lock = threading.Lock()

    def summary(self):
        return {
            "id": self.id, "title": self.title, "command": "localceph.sh " + " ".join(self.args),
            "state": self.state, "exit_code": self.exit_code, "started": self.started, "ended": self.ended,
            "download": bool(self.out_file and self.state == "ok" and os.path.exists(self.out_file)),
        }

    def append(self, text):
        with self.lock:
            if len(self.output) < MAX_OUTPUT:
                self.output += text
            else:
                self.truncated = True


class Jobs:
    def __init__(self):
        self.lock = threading.Lock()
        self.items = {}
        self.order = []
        self.n = 0

    def running(self):
        return next((self.items[j] for j in self.order if self.items[j].state in ("running", "cancelling")), None)

    def start(self, req):
        with self.lock:
            busy = self.running()
            if busy:
                raise BadRequest(f"Another command is running: {busy.title}. Wait for it, or cancel it.")
            jid = f"j{self.n + 1}"
            args, title, out_file = build_command(req, jid)
            self.n += 1
            job = Job(jid, args, title, out_file)
            env = dict(os.environ, TERM="dumb")
            env.pop("LOCALCEPH_UI_TOKEN", None)
            if args[0] == "ssh-setup":  # only this job's environment; never logged or kept
                env["LOCALCEPH_SSH_PASSWORD"] = req["password"]
            job.proc = subprocess.Popen(
                ["bash", SCRIPT] + args, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT, env=env, start_new_session=True,
            )
            self.items[jid] = job
            self.order.append(jid)
            del self.order[:-50]
        log(f"{jid} started: localceph.sh {' '.join(args)}")
        threading.Thread(target=self._pump, args=(job,), daemon=True).start()
        return job

    def _pump(self, job):
        for raw in iter(job.proc.stdout.readline, b""):
            job.append(ANSI.sub("", raw.decode("utf-8", "replace")).replace("\r", ""))
        code = job.proc.wait()
        job.exit_code, job.ended = code, time.time()
        if job.state == "cancelling":
            job.state = "cancelled"
        else:
            job.state = "ok" if code == 0 else "failed"
        STATUS.at = 0  # the cluster changed: next status call asks again
        log(f"{job.id} {job.state} (exit {code})")

    def cancel(self, jid):
        job = self.items.get(jid)
        need(job is not None, "no such job")
        need(job.state == "running", "it is not running")
        job.state = "cancelling"
        # SIGINT first, so benchmarks clean up their pool and containers.
        try:
            os.killpg(job.proc.pid, signal.SIGINT)
        except ProcessLookupError:
            return job

        def later():
            time.sleep(20)
            if job.proc.poll() is None:
                try:
                    os.killpg(job.proc.pid, signal.SIGTERM)
                except ProcessLookupError:
                    pass
        threading.Thread(target=later, daemon=True).start()
        return job


JOBS = Jobs()


def run_script(args, timeout=60):
    env = dict(os.environ, TERM="dumb")
    env.pop("LOCALCEPH_UI_TOKEN", None)
    p = subprocess.run(["bash", SCRIPT] + args, stdin=subprocess.DEVNULL, capture_output=True, env=env, timeout=timeout)
    return p.returncode, p.stdout.decode("utf-8", "replace"), ANSI.sub("", p.stderr.decode("utf-8", "replace"))


class StatusCache:
    """status --json runs ssh to every host: share one answer for a moment."""

    def __init__(self):
        self.lock = threading.Lock()
        self.at, self.value = 0.0, None

    def get(self, fresh=False):
        with self.lock:
            if not fresh and self.value is not None and time.time() - self.at < 3:
                return self.value
            try:
                code, out, err = run_script(["status", "--json"], timeout=90)
            except subprocess.TimeoutExpired:
                return 504, {"error": "localceph.sh status did not answer within 90 seconds."}
            last = "\n".join(l for l in err.strip().splitlines() if l.strip())[-600:]
            try:
                data = json.loads(out)
                data["cluster"] = True
                data["warnings"] = [l.strip("⚠ ").strip() for l in err.splitlines() if l.strip().startswith("⚠")]
                res = (200, data)
            except ValueError:
                if code == 6:
                    res = (200, {"cluster": False, "message": last or "No cluster yet."})
                else:
                    res = (502, {"error": last or f"localceph.sh status failed (exit {code})."})
            self.at, self.value = time.time(), res
            return res


STATUS = StatusCache()


def results_dir():
    """The cluster's results folder, or the configured one when there is no cluster."""
    code, data = STATUS.get()
    if code == 200 and data.get("results_dir"):
        return data["results_dir"]
    code, out, _ = run_script(["config", "show", "--json"], timeout=30)
    try:
        d = json.loads(out)["effective"].get("results_dir") or "./localceph-results"
    except (ValueError, KeyError):
        return ""
    return os.path.normpath(os.path.join(os.getcwd(), os.path.expanduser(d)))


def bench_results(folder):
    if not folder:
        return []
    path = os.path.join(folder, "summary.tsv")
    rows = []
    try:
        with open(path, encoding="utf-8") as f:
            lines = f.read().splitlines()
    except OSError:
        return []
    if not lines:
        return []
    head = lines[0].split("\t")
    for line in lines[1:]:
        cells = line.split("\t")
        if len(cells) == len(head):
            rows.append(dict(zip(head, cells)))
    return rows[-500:][::-1]


# ------------------------------------------------------------- serving ---

def log(msg):
    print(time.strftime("%H:%M:%S"), msg, flush=True)


class Handler(BaseHTTPRequestHandler):
    server_version = "localceph-ui"
    sys_version = ""
    dist = ""

    def log_message(self, fmt, *args):  # quiet; errors only
        pass

    # --- helpers
    def send(self, code, body, ctype="application/json", headers=None):
        data = body if isinstance(body, bytes) else json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("X-Frame-Options", "DENY")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("Content-Security-Policy",
                         "default-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; "
                         "font-src 'self' data:; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'")
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(data)

    def error(self, code, msg):
        self.send(code, {"error": msg})

    def host_ok(self):
        host = (self.headers.get("Host") or "").strip().lower()
        if host.startswith("["):
            name = host[1:].split("]")[0]
        else:
            name = host.rsplit(":", 1)[0] if host.count(":") == 1 else host
        return name in ("localhost", "127.0.0.1", "::1")

    def signed_in(self):
        for part in (self.headers.get("Cookie") or "").split(";"):
            k, _, v = part.strip().partition("=")
            if k == COOKIE and hmac.compare_digest(v.encode(), TOKEN.encode()):
                return True
        return False

    def body(self):
        n = int(self.headers.get("Content-Length") or 0)
        need(n <= 65536, "request too large")
        try:
            return json.loads(self.rfile.read(n) or b"{}")
        except ValueError:
            raise BadRequest("body is not JSON")

    # --- entry points
    def do_GET(self):
        self.route("GET")

    def do_HEAD(self):
        self.route("GET")

    def do_POST(self):
        self.route("POST")

    def route(self, method):
        try:
            if not self.host_ok():
                return self.error(403, "Use http://localhost:<port>/ (through the SSH tunnel).")
            url = urlparse(self.path)
            q = parse_qs(url.query)
            token = (q.get("token") or [""])[0]
            if method == "GET" and token:
                if hmac.compare_digest(token.encode(), TOKEN.encode()):
                    return self.send(302, b"", "text/plain", {
                        "Location": "/",
                        "Set-Cookie": f"{COOKIE}={TOKEN}; Path=/; HttpOnly; SameSite=Strict",
                    })
                return self.send(403, SIGN_IN.replace("{msg}", "That link is not valid (an old one?).").encode(), "text/html; charset=utf-8")
            if not self.signed_in():
                if url.path.startswith("/api/"):
                    return self.error(401, "Not signed in: open the link that 'localceph.sh ui' printed.")
                return self.send(401, SIGN_IN.replace("{msg}", "Open the link that <code>localceph.sh ui</code> printed.").encode(), "text/html; charset=utf-8")
            if method == "POST":
                if "application/json" not in (self.headers.get("Content-Type") or ""):
                    return self.error(415, "POST JSON")
                origin = self.headers.get("Origin")
                if origin and urlparse(origin).netloc.lower() != (self.headers.get("Host") or "").lower():
                    return self.error(403, "cross-origin request refused")
            if url.path.startswith("/api/"):
                return self.api(method, url.path, q)
            if method != "GET":
                return self.error(405, "method not allowed")
            return self.static(url.path)
        except BadRequest as e:
            self.error(400, str(e))
        except BrokenPipeError:
            pass
        except Exception as e:  # keep serving; say what broke
            log(f"error: {e!r}")
            try:
                self.error(500, f"server error: {e}")
            except Exception:
                pass

    def api(self, method, path, q):
        parts = path.strip("/").split("/")[1:]
        if method == "GET" and parts == ["status"]:
            code, data = STATUS.get(fresh="fresh" in q)
            return self.send(code, data)
        if method == "GET" and parts == ["probe"]:
            addr, user = q.get("addr", [""])[0], q.get("user", [""])[0]
            need(ADDRESS.match(addr), "addr: not an address")
            need(not user or USER.match(user), "user: not a user name")
            code, out, err = run_script(["probe", addr, "--json"] + (["--user", user] if user else []), timeout=40)
            try:
                return self.send(200, json.loads(out))
            except ValueError:
                return self.error(502, err.strip().splitlines()[0] if err.strip() else f"probe failed (exit {code})")
        if method == "GET" and parts == ["config"]:
            return self.config_show()
        if method == "POST" and parts == ["config"]:
            body = self.body()
            sets, unsets = body.get("set") or {}, body.get("unset") or []
            need(isinstance(sets, dict) and isinstance(unsets, list), "set: an object, unset: a list")
            need(sets or unsets, "nothing to change")
            for k, v in sets.items():
                need(CONFIG_KEY.match(k) and isinstance(v, str) and CONFIG_VALUE.match(v), f"{k}: not allowed")
            for k in unsets:
                need(isinstance(k, str) and CONFIG_KEY.match(k), f"{k}: not allowed")
            busy = JOBS.running()
            need(busy is None, f"Wait until '{busy.title if busy else ''}' ends before changing settings.")
            for args in ((["config", "set"] + [f"{k}={v}" for k, v in sets.items()]) if sets else None,
                         (["config", "unset"] + unsets) if unsets else None):
                if not args:
                    continue
                code, out, err = run_script(args, timeout=60)
                if code != 0:
                    lines = [l.strip().lstrip("✘").strip() for l in err.strip().splitlines() if l.strip()]
                    return self.error(400, " ".join(lines[:2]) or f"exit {code}")
                log(f"settings changed: {' '.join(args[1:])[:200]}")
            STATUS.at = 0
            return self.config_show()
        if method == "GET" and parts == ["bench", "results"]:
            folder = results_dir()
            return self.send(200, {"rows": bench_results(folder), "results_dir": folder})
        if method == "GET" and parts == ["logs"]:
            daemon = (q.get("daemon") or [""])[0]
            need(DAEMON.match(daemon), "daemon: one daemon, e.g. osd.3 or mon.node1")
            tail = as_int((q.get("tail") or ["200"])[0], "tail", 1, 5000)
            try:
                code, out, err = run_script(["logs", daemon, "--tail", str(tail)], timeout=30)
            except subprocess.TimeoutExpired:
                return self.error(504, "The log did not arrive within 30 seconds.")
            if code != 0 and not out:
                return self.error(400, err.strip().splitlines()[0] if err.strip() else f"exit {code}")
            # podman sends the daemon's stderr to stderr: keep both, in order of lines.
            return self.send(200, {"daemon": daemon, "text": ANSI.sub("", out + err)[-1_000_000:]})
        if method == "GET" and parts == ["jobs"]:
            return self.send(200, {"jobs": [JOBS.items[j].summary() for j in reversed(JOBS.order)]})
        if method == "POST" and parts == ["jobs"]:
            job = JOBS.start(self.body())
            STATUS.at = 0
            return self.send(202, job.summary())
        if len(parts) >= 2 and parts[0] == "jobs":
            job = JOBS.items.get(parts[1])
            if job is None:
                return self.error(404, "No such job (the server keeps the last 50).")
            if method == "GET" and len(parts) == 2:
                start = as_int((q.get("from") or ["0"])[0], "from", 0, 10**9)
                with job.lock:
                    text = job.output[start:]
                    end = len(job.output)
                return self.send(200, dict(job.summary(), output=text, next=end, truncated=job.truncated))
            if method == "POST" and parts[2:] == ["cancel"]:
                return self.send(200, JOBS.cancel(parts[1]).summary())
            if method == "GET" and parts[2:] == ["download"]:
                need(job.out_file and job.state == "ok" and os.path.exists(job.out_file), "nothing to download")
                with open(job.out_file, "rb") as f:
                    data = f.read()
                return self.send(200, data, "application/gzip", {
                    "Content-Disposition": f'attachment; filename="{os.path.basename(job.out_file)}"'})
        return self.error(404, "unknown API path")

    def config_show(self):
        code, out, err = run_script(["config", "show", "--json"], timeout=30)
        try:
            return self.send(200, json.loads(out))
        except ValueError:
            return self.error(502, err.strip().splitlines()[0] if err.strip() else f"localceph.sh config failed (exit {code})")

    def static(self, path):
        rel = path.lstrip("/") or "index.html"
        full = os.path.realpath(os.path.join(self.dist, rel))
        if not full.startswith(self.dist + os.sep) or not os.path.isfile(full):
            full = os.path.join(self.dist, "index.html")
        ctype = mimetypes.guess_type(full)[0] or "application/octet-stream"
        if ctype.startswith("text/") or ctype in ("application/javascript", "application/json"):
            ctype += "; charset=utf-8"
        cache = "public, max-age=31536000, immutable" if "/assets/" in full else "no-cache"
        with open(full, "rb") as f:
            self.send(200, f.read(), ctype, {"Cache-Control": cache})


SIGN_IN = """<!doctype html><meta charset="utf-8"><title>localceph</title>
<style>body{font:14px Inter,system-ui,sans-serif;background:#000;color:#ededed;display:grid;place-items:center;height:100vh;margin:0}
div{max-width:28rem;border:1px solid #1f1f1f;border-radius:10px;padding:24px;background:#0a0a0a}
p{color:#8f8f8f}code{font-family:ui-monospace,monospace;color:#ededed}</style>
<div><b>localceph</b><p>{msg}</p><p>Run <code>localceph.sh ui</code> on the controller to get a new link.</p></div>"""


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--port", type=int, default=8090)
    ap.add_argument("--dist", required=True)
    a = ap.parse_args()
    if not SCRIPT or not TOKEN:
        sys.exit("Start the UI with: localceph.sh ui")
    Handler.dist = os.path.realpath(a.dist)
    srv = ThreadingHTTPServer(("127.0.0.1", a.port), Handler)
    srv.daemon_threads = True
    log(f"listening on 127.0.0.1:{a.port}")
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        busy = JOBS.running()
        if busy:
            log(f"stopping: interrupting {busy.title}")
            os.killpg(busy.proc.pid, signal.SIGINT)
        log("stopped")


if __name__ == "__main__":
    main()
