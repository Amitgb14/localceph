#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Builds release/localceph-<version>.tar.gz: the script, the docs and the
# prebuilt web UI, so users need neither Node nor npm.
set -Eeuo pipefail
cd "$(dirname "$(realpath "$0")")"

v=$(sed -n 's/^LOCALCEPH_VERSION=//p' localceph.sh)
[[ -n $v ]] || { echo "No LOCALCEPH_VERSION in localceph.sh" >&2; exit 1; }
bash -n localceph.sh
python3 -m py_compile ui/server.py

(
  cd ui
  [[ -d node_modules ]] || npm ci
  npm run build
)

name=localceph-$v
out=release/$name
rm -rf "$out" "$out.tar.gz"
mkdir -p "$out/ui"
cp localceph.sh README.md CHANGELOG.md LICENSE "$out/"
mkdir -p "$out/docs" && cp docs/GUIDE.md "$out/docs/"
cp ui/server.py "$out/ui/"
cp -r ui/dist "$out/ui/dist"
tar -C release --owner=0 --group=0 -czf "$out.tar.gz" "$name"
(cd release && sha256sum "$name.tar.gz" >"$name.tar.gz.sha256")
rm -rf "$out"
echo "Built $out.tar.gz"
cat "$out.tar.gz.sha256"
