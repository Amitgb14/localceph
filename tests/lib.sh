# Shared setup for the tests in this folder. Source it from a test file:
#
#   source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
#
# It loads every function of localceph.sh without running main, makes a
# temporary folder ($TMP) that is removed on exit, and gives small
# assertion helpers. End a test file with: finish
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SCRIPT=${LOCALCEPH_SH:-$HERE/../localceph.sh}   # another copy (next to its lib/), e.g. to check a test fails
TMP=$(mktemp -d)
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT

# Load every function (localceph.sh and lib/); sourced, it runs no command.
# shellcheck disable=SC1090
source "$SCRIPT"
set +eE
trap - ERR
trap cleanup EXIT
# No colours, so messages compare as plain text.
C_RED='' C_GRN='' C_YLW='' C_BLD='' C_DIM='' C_RST=''

FAILS=0
pass() { printf 'ok   %s\n' "$1"; }
fail() { printf 'FAIL %s\n' "$1"; [[ -n ${2:-} ]] && printf '     %s\n' "$2"; FAILS=$((FAILS + 1)); }

# eq <name> <expected> <actual>
eq() {
  if [[ $3 == "$2" ]]; then pass "$1"
  else fail "$1" "expected '$2', got '$3'"; fi
}

# ok <name> <command...>: the command succeeds.
ok() { local n=$1; shift; if "$@"; then pass "$n"; else fail "$n" "'$*' failed"; fi; }
# no <name> <command...>: the command fails.
no() { local n=$1; shift; if "$@"; then fail "$n" "'$*' succeeded"; else pass "$n"; fi; }

# Run a command in a subshell (die and usage_err exit), keeping its exit
# code in RC and its stdout and stderr together in OUT.
capture() { OUT=$( ("$@") 2>&1 ); RC=$?; }

# dies <name> <exit code> <message pattern> <command...>
dies() {
  local n=$1 code=$2 pat=$3; shift 3
  capture "$@"
  if [[ $RC == "$code" && $OUT == *$pat* ]]; then pass "$n"
  else fail "$n" "expected exit $code /$pat/, got exit $RC: $OUT"; fi
}

# lives <name> <command...>: the command exits 0 (in a subshell).
lives() {
  local n=$1; shift
  capture "$@"
  if ((RC == 0)); then pass "$n"; else fail "$n" "exit $RC: $OUT"; fi
}

finish() {
  echo
  if ((FAILS)); then echo "$FAILS test(s) failed"; exit 1; fi
  echo "all tests passed"
}
