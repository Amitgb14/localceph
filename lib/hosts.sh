# SPDX-License-Identifier: Apache-2.0
# localceph.sh: Host access: probe, ssh-setup, and the web UI command.
# Sourced by localceph.sh, not run on its own.

# ------------------------------------------------------- host access ---
# probe <addr> [--user U] [--json]: can this machine log in to a host, use
# sudo there, and which disks does it have? (Read-only.)
# ssh-setup <addr> [--user U] [--sudo]: install this machine's SSH key on a
# host (creating the key if there is none), using the password once.
# The password comes from LOCALCEPH_SSH_PASSWORD (the web UI sets it) or is
# asked for on the terminal. --sudo also lets the user run sudo without a
# password there (/etc/sudoers.d/localceph-<user>), which localceph needs
# unless it logs in as root.

okay() { printf '%s✔ %s%s\n' "$C_GRN" "$*" "$C_RST"; log "$*"; }

PROBE_SNIPPET='
echo "USER	$(id -un)"
if [ "$(id -u)" = 0 ]; then echo "SUDO	root"; elif sudo -n true 2>/dev/null; then echo "SUDO	ok";
elif command -v sudo >/dev/null 2>&1; then echo "SUDO	password"; else echo "SUDO	missing"; fi
echo "CPUS	$(nproc 2>/dev/null)"
echo "MEM	$(awk "/MemTotal/{print \$2*1024}" /proc/meminfo 2>/dev/null)"
if command -v podman >/dev/null 2>&1; then echo "RUNTIME	$(podman --version 2>/dev/null)"; elif command -v docker >/dev/null 2>&1; then echo "RUNTIME	$(docker --version 2>/dev/null)"; else echo "RUNTIME	"; fi
lsblk -dbnpPo NAME,SIZE,ROTA,TYPE,MODEL 2>/dev/null | while read -r line; do
  eval "$line"
  case $TYPE in disk) ;; *) continue ;; esac
  case $NAME in /dev/zram*|/dev/ram*|/dev/loop*) continue ;; esac
  st=free
  if lsblk -nro MOUNTPOINT "$NAME" 2>/dev/null | grep -q .; then st=mounted
  elif [ "$(lsblk -nro NAME "$NAME" 2>/dev/null | wc -l)" -gt 1 ]; then st=partitions
  else fs=$(lsblk -dnro FSTYPE "$NAME" 2>/dev/null); [ -n "$fs" ] && st="has $fs"; fi
  printf "DISK\t%s\t%s\t%s\t%s\t%s\n" "$NAME" "$SIZE" "$ROTA" "$st" "$MODEL"
done
'

# probe_ssh <user@addr> <cmd>: BatchMode ssh; never asks anything.
probe_ssh() {
  local sshc
  read -ra sshc <<<"$C_ssh_command"
  "${sshc[@]}" -o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=yes "$1" "$2"
}

cmd_probe() {
  local addr='' user='' json=0
  while (($#)); do
    case $1 in
      --user) (($# > 1)) || usage_err "--user needs a name."; user=$2; shift ;;
      --json) json=1 ;;
      -*) usage_err "probe: unknown option $1" ;;
      *) addr=$1 ;;
    esac
    shift
  done
  [[ $addr =~ ^[A-Za-z0-9.:-]{1,64}$ ]] || usage_err "probe needs a host address." "$0 probe 192.168.1.11"
  [[ -z $user || $user =~ ^[a-z_][a-z0-9_.-]{0,31}$ ]] || usage_err "--user: not a user name."
  user=${user:-$(ssh_user)}
  local login=ok message='' out='' err local=0
  if is_local_addr "$addr"; then
    local=1; user=$(id -un)
    out=$(bash -c "$PROBE_SNIPPET" 2>/dev/null) || true
  elif err=$(probe_ssh "$user@$addr" "$PROBE_SNIPPET" 2>&1 >"${TMPDIR:-/tmp}/.lc-probe.$$"); then
    out=$(cat "${TMPDIR:-/tmp}/.lc-probe.$$")
  else
    case $err in
      *"Host key verification failed"*|*"No ED25519 host key"*|*"host key for"*"not known"*) login=hostkey; message="this machine has not seen its host key yet" ;;
      *"REMOTE HOST IDENTIFICATION HAS CHANGED"*) login=hostkey-changed; message="its host key changed since the last login (reinstalled?): check, then remove the old one with ssh-keygen -R $addr" ;;
      *"Permission denied"*) login=denied; message="the key login was refused" ;;
      *"Could not resolve"*) login=unreachable; message="the name does not resolve" ;;
      *"timed out"*|*"No route"*|*"Connection refused"*|*"unreachable"*) login=unreachable; message=$(tail -1 <<<"$err" | sed 's/^ssh: //') ;;
      *) login=error; message=$(tail -1 <<<"$err" | sed 's/^ssh: //') ;;
    esac
  fi
  rm -f "${TMPDIR:-/tmp}/.lc-probe.$$"
  message=${message//[$'\r\n\t']/ }
  local sudo='' cpus='' mem='' runtime='' disks=() f
  while IFS=$'\t' read -ra f; do
    case ${f[0]:-} in
      USER) user=${f[1]} ;;
      SUDO) sudo=${f[1]} ;;
      CPUS) cpus=${f[1]:-} ;;
      MEM) mem=${f[1]:-} ;;
      RUNTIME) runtime=${f[1]:-} ;;
      DISK) disks+=("$(printf '{"path":%s,"size":%s,"rotational":%s,"state":%s,"model":%s}' "$(json_str "${f[1]}")" "${f[2]:-0}" \
              "$( [[ ${f[3]:-0} == 1 ]] && echo true || echo false)" "$(json_str "${f[4]:-}")" "$(json_str "$(xargs <<<"${f[5]:-}")")")") ;;
    esac
  done <<<"$out"
  if ((json)); then
    local d; d=$(IFS=,; echo "${disks[*]}")
    printf '{"addr":%s,"user":%s,"local":%s,"login":%s,"message":%s,"sudo":%s,"cpus":%s,"memory":%s,"runtime":%s,"disks":[%s],"key":%s}\n' \
      "$(json_str "$addr")" "$(json_str "$user")" "$( ((local)) && echo true || echo false)" "$(json_str "$login")" "$(json_str "$message")" \
      "$(json_str "$sudo")" "${cpus:-null}" "${mem:-null}" "$(json_str "$runtime")" "$d" "$(json_str "$(ssh_pubkey_file)")"
    return
  fi
  if [[ $login != ok ]]; then
    die "Cannot log in to $user@$addr: $message." "$0 ssh-setup $addr --user $user   (asks for the password once)"
  fi
  okay "$user@$addr: login ok$( ((local)) && echo " (this machine)"), sudo: ${sudo:-?}, ${cpus:-?} CPUs, $(numfmt --to=iec "${mem:-0}")B memory, ${runtime:-no container runtime}"
  local x
  for x in "${disks[@]}"; do
    python3 -c 'import json,sys; d=json.loads(sys.argv[1]); print("  %-16s %8s  %-4s %-12s %s" % (d["path"], "%.0fG" % (d["size"]/2**30), "hdd" if d["rotational"] else "ssd", d["state"], d["model"]))' "$x" 2>/dev/null || echo "  $x"
  done
  ((local)) || [[ $sudo == ok || $sudo == root ]] || warn "sudo on $addr needs a password; localceph needs it without one. Fix: $0 ssh-setup $addr --user $user --sudo"
}

ssh_pubkey_file() {
  local k
  for k in id_ed25519 id_ecdsa id_rsa; do [[ -f $HOME/.ssh/$k.pub && -f $HOME/.ssh/$k ]] && { echo "$HOME/.ssh/$k.pub"; return; }; done
  return 0
}

cmd_ssh_setup() {
  local addr='' user='' sudo=0
  while (($#)); do
    case $1 in
      --user) (($# > 1)) || usage_err "--user needs a name."; user=$2; shift ;;
      --sudo) sudo=1 ;;
      -*) usage_err "ssh-setup: unknown option $1" ;;
      *) addr=$1 ;;
    esac
    shift
  done
  [[ $addr =~ ^[A-Za-z0-9.:-]{1,64}$ ]] || usage_err "ssh-setup needs a host address." "$0 ssh-setup 192.168.1.11 --user root"
  [[ -z $user || $user =~ ^[a-z_][a-z0-9_.-]{0,31}$ ]] || usage_err "--user: not a user name."
  user=${user:-$(ssh_user)}
  is_local_addr "$addr" && { okay "$addr is this machine: nothing to set up."; return; }
  command -v ssh-copy-id >/dev/null || die "ssh-copy-id is not installed." "install openssh-clients"
  local pw=${LOCALCEPH_SSH_PASSWORD:-}
  unset LOCALCEPH_SSH_PASSWORD
  if [[ -z $pw ]]; then
    [[ -t 0 ]] || die "No password given." "run it on a terminal, or set LOCALCEPH_SSH_PASSWORD"
    read -rsp "Password for $user@$addr: " pw; echo
  fi

  local fp
  fp=$(ssh-keyscan -T 8 -t ed25519,ecdsa,rsa "$addr" 2>/dev/null | ssh-keygen -lf - 2>/dev/null | head -1 | awk '{print $2, $NF}' || true)
  [[ -n $fp ]] || die "Cannot reach $addr on port 22." "check the address, and that sshd runs there"
  info "Host key of $addr: $fp (accepted on first use and remembered in ~/.ssh/known_hosts)"

  local key; key=$(ssh_pubkey_file)
  if [[ -z $key ]]; then
    mkdir -p "$HOME/.ssh"; chmod 700 "$HOME/.ssh"
    ssh-keygen -q -t ed25519 -N '' -C "localceph@$(hostname -s)" -f "$HOME/.ssh/id_ed25519" </dev/null
    key=$HOME/.ssh/id_ed25519.pub
    okay "Created an SSH key for this machine: $key"
  else
    info "Using this machine's SSH key $key"
  fi

  # ssh asks the password through SSH_ASKPASS: no terminal needed, and it is
  # never written to disk or put on a command line.
  local dir; dir=$(mktemp -d)
  printf '#!/bin/sh\nprintf "%%s\\n" "$LC_ASKPASS_PW"\n' >"$dir/askpass"
  chmod 700 "$dir/askpass"
  local rc=0 outp
  outp=$(LC_ASKPASS_PW=$pw SSH_ASKPASS=$dir/askpass SSH_ASKPASS_REQUIRE=force DISPLAY=${DISPLAY:-:0} setsid -w \
    ssh-copy-id -i "$key" -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 -o NumberOfPasswordPrompts=1 \
      -o PreferredAuthentications=publickey,password,keyboard-interactive "$user@$addr" </dev/null 2>&1) || rc=$?
  rm -rf "$dir"
  if ((rc)); then
    grep -v '^\s*$' <<<"$outp" | sed 's/^/  /' | tail -4 >&2
    if grep -q "Permission denied" <<<"$outp"; then die "Wrong password for $user@$addr (or password login is off there)." "check the user and password; with password login off, copy $key to the host's ~/.ssh/authorized_keys yourself"; fi
    die "Could not install the key on $user@$addr."
  fi
  if grep -q "skipped because they already exist" <<<"$outp"; then okay "The key was already installed on $user@$addr"; else ok "Installed the key on $user@$addr"; fi
  probe_ssh "$user@$addr" true 2>/dev/null || die "The key is installed, but a key login to $user@$addr still fails." "check ~/.ssh permissions on $addr (700, authorized_keys 600)"
  okay "Key login works: $user@$addr"

  if [[ $user != root ]]; then
    if probe_ssh "$user@$addr" 'sudo -n true' 2>/dev/null; then
      okay "sudo works without a password on $addr"
    elif ((sudo)); then
      local f=/etc/sudoers.d/localceph-$user
      if printf '%s\n' "$pw" | probe_ssh "$user@$addr" "sudo -S -p '' sh -c 'umask 337; echo \"$user ALL=(ALL) NOPASSWD: ALL\" > $f.tmp && visudo -cqf $f.tmp && mv $f.tmp $f || { rm -f $f.tmp; exit 1; }'" >/dev/null 2>&1 \
         && probe_ssh "$user@$addr" 'sudo -n true' 2>/dev/null; then
        okay "sudo works without a password on $addr ($f)"
      else
        die "Could not set up sudo for $user on $addr." "is $user allowed to use sudo there (e.g. in the wheel group)?"
      fi
    else
      warn "sudo on $addr asks for a password; localceph needs it without one. Fix: $0 ssh-setup $addr --user $user --sudo, or log in as root"
    fi
  fi
}

# ui [--port N]: the web UI, on this machine only. Reach it from elsewhere
# through an SSH tunnel.
cmd_ui() {
  local port=8090 dir self
  while (($# > 0)); do
    case $1 in
      --port) (($# > 1)) || usage_err "--port needs a number."; port=$2; shift ;;
      --port=*) port=${1#*=} ;;
      *) usage_err "Unknown option: $1" "$0 ui [--port N]" ;;
    esac
    shift
  done
  is_num "$port" && ((port > 0 && port < 65536)) || usage_err "--port must be a port number."
  self=$(realpath "$0")
  dir=$(dirname "$self")/ui
  [[ -f $dir/server.py ]] || die "The web UI is not installed: $dir/server.py is missing." "keep the ui/ folder next to localceph.sh"
  [[ -f $dir/dist/index.html ]] || die "The web UI is not built yet." "cd $dir && npm install && npm run build"
  command -v python3 >/dev/null || die "The web UI needs python3." "dnf install python3"
  port_in_use "$port" && die "Port $port is already in use." "$0 ui --port <another>"
  local token user host
  token=$(random_str 40 'a-zA-Z0-9')
  user=$(id -un)
  host=$(hostname -I 2>/dev/null | awk '{print $1}')
  [[ -n $host ]] || host=$(hostname)
  printf '%slocalceph web UI (beta)%s on 127.0.0.1:%s (this machine only)\n\n' "$C_BLD" "$C_RST" "$port"
  echo "From your computer, open a tunnel:"
  echo "  ssh -N -L $port:127.0.0.1:$port $user@$host"
  echo "then open:"
  echo "  http://localhost:$port/?token=$token"
  echo
  echo "The link signs you in. Anyone with it can control the cluster: keep it to yourself."
  echo "Stop with Ctrl-C."
  export LOCALCEPH_UI_TOKEN=$token LOCALCEPH_SCRIPT=$self
  [[ -n ${CONFIG_FILE:-} ]] && export CONFIG=$CONFIG_FILE
  exec python3 "$dir/server.py" --port "$port" --dist "$dir/dist"
}

