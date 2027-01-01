#!/bin/bash
# Direct preflight only; this does not grant admission to builds or race tests.
set -euo pipefail

if [[ $# -gt 1 || ($# -eq 1 && $1 != --race) ]]; then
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
  # Go's effective settings: it silently disables cgo when its CC is absent.
  { read -r cgo && read -r cc; } < <(go -C "$root/apps/tuna" env CGO_ENABLED CC)
  if [[ $cgo != 1 ]]; then
    echo "Race gates require Go's effective CGO_ENABLED=1 (Go reports '$cgo' with CC '$cc'); install that compiler or set CC." >&2
    exit 1
  fi
  read -r -a compiler <<<"$cc"
  if [[ ${#compiler[@]} -eq 0 ]] \
    || ! command -v "${compiler[0]}" >/dev/null \
    || ! "${compiler[@]}" --version; then
    echo 'Host C compiler is missing or unusable; install a compiler or set CC before cgo/race gates.' >&2
    exit 1
  fi
fi
