#!/bin/bash
# Direct preflight only; this does not grant admission to builds or race tests.
set -euo pipefail

if [[ $# -gt 1 || ( $# -eq 1 && $1 != --race ) ]]; then
  echo 'Usage: bash tool/check-host-toolchain.sh [--race]' >&2
  exit 64
fi

root="$(cd "$(dirname "$0")/.." && pwd)"
export GOTOOLCHAIN=local
if ! command -v go >/dev/null; then
  echo 'Host Go is missing; install a Linux/macOS SDK satisfying apps/tuna/go.mod.' >&2
  exit 1
fi
if ! go -C "$root/apps/tuna" list -m; then
  echo 'Host Go must satisfy apps/tuna/go.mod with GOTOOLCHAIN=local; no toolchain download is permitted.' >&2
  exit 1
fi

if [[ ${1:-} == --race ]]; then
  if [[ ${CGO_ENABLED:-1} != 1 ]]; then
    echo 'Race gates require CGO_ENABLED=1 and a host C compiler.' >&2
    exit 1
  fi
  read -r -a compiler <<<"${CC:-cc}"
  if [[ ${#compiler[@]} -eq 0 ]] ||
    ! command -v "${compiler[0]}" >/dev/null ||
    ! "${compiler[@]}" --version; then
    echo 'Host C compiler is missing or unusable; install a compiler or set CC before cgo/race gates.' >&2
    exit 1
  fi
fi
