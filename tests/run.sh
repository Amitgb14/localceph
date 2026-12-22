#!/usr/bin/env bash
# Run every test file in this folder: bash tests/run.sh
# Exits 1 if any of them fails.
set -uo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
failed=()
for t in "$HERE"/test_*.sh; do
  echo "=== ${t##*/}"
  bash "$t" || failed+=("${t##*/}")
  echo
done
if ((${#failed[@]})); then
  echo "failed: ${failed[*]}"
  exit 1
fi
echo "every test file passed"
