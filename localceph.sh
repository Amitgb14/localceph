#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# localceph.sh - a disposable Ceph cluster on one machine, in one command.
#
# For development, QA and benchmarking. NOT FOR PRODUCTION (use cephadm).
#
#   MON=3 OSD=3 RGW=1 ./localceph.sh up
#   ./localceph.sh status | ceph <args> | info | logs <daemon> | down | purge
#
# Every daemon runs in its own container (podman, or docker as a fallback)
# from the official quay.io/ceph/ceph image, so nothing Ceph-related is
# installed on the host.
set -Eeuo pipefail

# Checked first, in syntax old shells understand: bash 3.2 (macOS) would
# otherwise stop at the first associative array with a puzzling error.
if [ "$(uname -s)" != Linux ]; then
  printf '✘ localceph runs on Linux only (this is %s).\n  Fix: run it on a Linux machine or VM; it can still manage other Linux hosts over SSH from there.\n' "$(uname -s)" >&2
  exit 1
fi
if [ -z "${BASH_VERSINFO:-}" ] || [ "${BASH_VERSINFO[0]}" -lt 4 ] ||
   { [ "${BASH_VERSINFO[0]}" -eq 4 ] && [ "${BASH_VERSINFO[1]}" -lt 3 ]; }; then
  printf '✘ localceph needs bash 4.3 or newer (this is %s).\n  Fix: install a newer bash, then run: bash %s\n' "${BASH_VERSION:-not bash}" "$0" >&2
  exit 1
fi

LOCALCEPH_VERSION=0.0.1
PREFIX=localceph
CEPH_REPO=quay.io/ceph/ceph

# Release name -> image tag. Newest stable tag of each supported release.
declare -A RELEASE_TAGS=(
  [umbrella]=v21.2.0
  [tentacle]=v20.2.5
  [squid]=v19.2.7
)


# The code lives in lib/, next to this file (a symlink to this file works
# too). Sourced in this order; each file only defines functions and settings.
LOCALCEPH_LIB=$(dirname "$(realpath "${BASH_SOURCE[0]}")")/lib
LOCALCEPH_PARTS=(output config runtime helpers checks daemons rgw-lb ec racks buckets upgrade reclaim up json control
                 node multi bench multi-qa multi-bench collect commands
                 config-edit hosts main)
for _part in "${LOCALCEPH_PARTS[@]}"; do
  if [[ ! -f $LOCALCEPH_LIB/$_part.sh ]]; then
    printf '✘ localceph is incomplete: %s is missing.\n  Fix: keep the lib/ folder next to localceph.sh (copy both, or symlink localceph.sh into your PATH).\n' \
      "$LOCALCEPH_LIB/$_part.sh" >&2
    exit 1
  fi
  # shellcheck source=/dev/null
  source "$LOCALCEPH_LIB/$_part.sh"
done
unset _part

# Run, unless sourced (tests load the functions without running a command).
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
