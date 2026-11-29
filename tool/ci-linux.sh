#!/bin/bash
# Runs the Ubuntu x64 bootstrap checks in a disposable GitHub-hosted job, from
# inside `nix develop .#ci`. Tuna has no Linux runner or broker yet, so this
# job establishes toolchain and repository checks only, not Linux runtime
# support. See README.md "Continuous integration" for the CI-only exception;
# never run this on a developer or self-hosted machine.
set -euo pipefail

if [[ ${GITHUB_ACTIONS:-} != true ||
  ${RUNNER_ENVIRONMENT:-} != github-hosted ||
  ${RUNNER_OS:-} != Linux || ${RUNNER_ARCH:-} != X64 ||
  -z ${RUNNER_TEMP:-} ]]; then
  echo 'CI bootstrap requires a disposable GitHub-hosted Linux x64 job.' >&2
  exit 1
fi
if [[ -z ${IN_NIX_SHELL:-} ]]; then
  echo 'Run this script inside the Nix CI shell: nix develop .#ci -c tool/ci-linux.sh' >&2
  exit 1
fi
# shellcheck source=/dev/null
. /etc/os-release
if [[ ${ID:-} != ubuntu || ${VERSION_ID:-} != 26.04 ]]; then
  echo "Expected Ubuntu 26.04; the runner reports ${PRETTY_NAME:-unknown}." >&2
  exit 1
fi

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"

echo "$PRETTY_NAME $(uname -srm)"
nix --version
go version
dart --version
export GOTOOLCHAIN=local
bash tool/check-host-toolchain.sh --race
dart pub get --enforce-lockfile
dart analyze
dart format --output=none --set-exit-if-changed tool
unformatted="$(gofmt -l apps/tuna)"
if [[ -n $unformatted ]]; then
  printf 'Go files need formatting:\n%s\n' "$unformatted" >&2
  exit 1
fi
go -C apps/tuna vet ./...

python3 tool/test/host_toolchain_test.py
# Only the orchestrator's target selection and unsupported-host cases; the
# full tooling suite has macOS/Windows fixtures that do not apply to Linux.
dart test tool/test/dev_test.dart --name '^targets '
dart test tool/test/ci_macos_test.dart tool/test/ci_linux_test.dart

# No Linux broker exists to admit these; the disposable job runs them
# sequentially and alone.
nix flake check --system x86_64-linux --print-build-logs
tuna="$(nix build .#tuna --no-link --print-out-paths --print-build-logs)/bin/tuna"
go version -m "$tuna"

# The pinned Linux build must still refuse to act as a runner or broker.
expect_refusal() {
  local expected=$1
  shift
  local code=0
  local stderr
  stderr="$("$tuna" "$@" 2>&1 >/dev/null)" || code=$?
  if [[ $code != 70 || $stderr != *"$expected"* ]]; then
    printf 'Expected exit 70 and "%s" from tuna %s; got exit %s:\n%s\n' \
      "$expected" "$*" "$code" "$stderr" >&2
    exit 1
  fi
}
state="$RUNNER_TEMP/tuna-ci-linux"
mkdir "$state"
expect_refusal 'runner is implemented only on macOS and Windows' --port 49783 -- true
expect_refusal 'broker is implemented only on macOS and Windows' \
  service --port 49783 --data-dir "$state/broker"

CGO_ENABLED=1 go -C apps/tuna test -race ./scheduler ./storage -count=1
