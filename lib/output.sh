# SPDX-License-Identifier: Apache-2.0
# localceph.sh: Output, logging, steps and the error trap.
# Sourced by localceph.sh, not run on its own.

# ---------------------------------------------------------------- output ---

if [[ -t 1 ]]; then
  C_RED=$'\e[31m' C_GRN=$'\e[32m' C_YLW=$'\e[33m' C_BLD=$'\e[1m' C_DIM=$'\e[2m' C_RST=$'\e[0m'
else
  C_RED='' C_GRN='' C_YLW='' C_BLD='' C_DIM='' C_RST=''
fi

# Exit codes (stable, for scripts and CI).
EX_OK=0          # success / HEALTH_OK
EX_ERR=1         # something failed
EX_USAGE=2       # bad command line or setting
EX_WARN=3        # cluster is up but HEALTH_WARN
EX_HEALTH_ERR=4  # cluster is up but HEALTH_ERR
EX_TIMEOUT=5     # gave up waiting
EX_DOWN=6        # no cluster, or no monitor running
EX_PREFLIGHT=7   # pre-flight check failed

LOG=/dev/null
STEP=0
STEPS=0
STEP_T0=0
UP_T0=0
IN_STEP=0

log()  { printf '%s %s\n' "$(date '+%F %T')" "$*" >>"$LOG" 2>/dev/null || true; }
info() { printf '%s\n' "$*"; log "$*"; }
PENDING_WARN=()
# Warnings raised inside a step are printed after the step's result line.
warn() {
  log "WARN: $*"
  if ((IN_STEP)); then PENDING_WARN+=("$*"); return; fi
  printf '%s⚠ %s%s\n' "$C_YLW" "$*" "$C_RST" >&2
}
flush_warnings() {
  local w
  for w in "${PENDING_WARN[@]}"; do printf '      %s⚠ %s%s\n' "$C_YLW" "$w" "$C_RST" >&2; done
  PENDING_WARN=()
}

# die "message" ["fix hint"]   (exit code: $DIE_CODE, default 1)
die() {
  end_step_fail
  printf '%s✘ %s%s\n' "$C_RED" "$1" "$C_RST" >&2
  [[ -n ${2:-} ]] && printf '  Fix: %s\n' "$2" >&2
  log "ERROR: $1"
  exit "${DIE_CODE:-$EX_ERR}"
}
usage_err() { DIE_CODE=$EX_USAGE die "$@"; }

# Microseconds since the epoch (EPOCHREALTIME; its decimal mark follows the locale).
now_us() { local t=${EPOCHREALTIME:-$SECONDS.000000}; NOW_US=${t//[.,]/}; NOW_US=$((10#$NOW_US)); }
# fmt_dur MICROSECONDS -> 0.4s, 12s, 1m 05s, 1h 02m
fmt_dur() {
  local us=$1 s=$(($1 / 1000000))
  if ((s < 10)); then printf '%d.%ds' "$s" $((us / 100000 % 10))
  elif ((s < 60)); then printf '%ds' "$s"
  elif ((s < 3600)); then printf '%dm %02ds' $((s / 60)) $((s % 60))
  else printf '%dh %02dm' $((s / 3600)) $((s % 3600 / 60))
  fi
}
# Time since $1 (from now_us), formatted.
since() { now_us; fmt_dur $((NOW_US - $1)); }

step() {
  STEP=$((STEP + 1))
  IN_STEP=1
  now_us; STEP_T0=$NOW_US
  printf '[%d/%d] %-34s' "$STEP" "$STEPS" "$1 "
  log "=== step $STEP/$STEPS: $1"
}
step_ok() {
  IN_STEP=0
  local d; d=$(since "$STEP_T0")
  printf '%sok%s %s%6s%s  %s\n' "$C_GRN" "$C_RST" "$C_DIM" "$d" "$C_RST" "${1:-}"
  log "step done in $d"
  flush_warnings
}
end_step_fail() {
  if ((IN_STEP)); then
    IN_STEP=0
    printf '%sfailed%s after %s\n' "$C_RED" "$C_RST" "$(since "$STEP_T0")"
    flush_warnings
  fi
}

on_err() {
  local rc=$? line=$1 file=${2:-localceph.sh}
  file=${file#"${LOCALCEPH_LIB%/lib}/"}
  trap - ERR
  # Report once, from the main shell, not from each subshell on the way up.
  [[ $BASHPID == "$$" ]] || exit "$rc"
  end_step_fail
  printf '%s✘ Command failed (%s line %s, exit %s).%s\n' "$C_RED" "$file" "$line" "$rc" "$C_RST" >&2
  if [[ $LOG != /dev/null && -s $LOG ]]; then
    printf '%sLast lines of %s:%s\n' "$C_DIM" "$LOG" "$C_RST" >&2
    tail -n 15 "$LOG" | sed 's/^/  /' >&2
  fi
  exit "$rc"
}
# The file too: line numbers count from the top of each lib/ file.
trap 'on_err "$LINENO" "${BASH_SOURCE[0]:-}"' ERR

# run CMD... : run a command, sending its output to the log only.
run() {
  log "+ $*"
  "$@" >>"$LOG" 2>&1
}

