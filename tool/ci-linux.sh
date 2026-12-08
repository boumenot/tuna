#!/bin/bash
# Runs the Ubuntu x64 native gates in a disposable GitHub-hosted job, from
# inside `nix develop .#ci`: toolchain and repository checks, then a
# same-checkout broker that admits the Linux runtime, containment and tooling
# gates, then packages the Linux release archive; tool/ci-linux-archive.sh
# installs it as a disposable account afterwards. Native-hardware gaps are
# tracked in #114.
# See docs/development-lifecycle.md#continuous-integration for the CI-only
# bootstrap exception;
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
# Containment needs the job user's systemd manager to delegate a scope; the
# workflow starts it (linger) before entering the Nix shell.
systemctl --user --no-pager show --property=Version,DefaultDelegate 2>/dev/null ||
  true
if ! busctl --user status >/dev/null 2>&1; then
  echo 'The user systemd manager is not reachable; Linux containment cannot be verified.' >&2
  exit 1
fi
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

# Build one same-checkout broker outside the gate's output directory, so
# check all can replace its own artifacts without replacing a running binary.
ci="$RUNNER_TEMP/tuna-ci"
mkdir "$ci"
tuna="$ci/tuna"
CGO_ENABLED=0 go -C apps/tuna build -trimpath -o "$tuna" .

"$tuna" service --port 49783 --data-dir "$ci/state" \
  >"$ci/broker.stdout.log" 2>"$ci/broker.stderr.log" &
broker=$!

cleanup() {
  local code=$?
  # No service registration or restart: retire this job's broker only.
  if kill -0 "$broker" 2>/dev/null; then
    kill -TERM "$broker"
    wait "$broker" || true
  fi
  for name in broker.stdout.log broker.stderr.log; do
    if [[ -f $ci/$name ]]; then
      echo "=== $name ==="
      cat "$ci/$name"
    fi
  done
  exit "$code"
}
trap cleanup EXIT

ready=0
for _ in $(seq 240); do
  if ! kill -0 "$broker" 2>/dev/null; then
    wait "$broker" && code=0 || code=$?
    echo "CI broker exited before readiness (exit $code)." >&2
    exit 1
  fi
  if health="$(curl --fail --silent --show-error --max-time 2 http://127.0.0.1:49783/health 2>/dev/null)" &&
    jq -e '.live and .ready and .serviceIdentity == "tuna"' <<<"$health" >/dev/null; then
    ready=1
    break
  fi
  sleep 0.25
done
if [[ $ready != 1 ]]; then
  echo 'CI broker did not become ready on port 49783 within 60 seconds.' >&2
  exit 1
fi
"$tuna" status --port 49783 --json

gate() {
  "$tuna" --port 49783 -- "$@"
}

# The runner admits, runs and reports the job's own exit status.
gate /bin/sh -c 'test -n "$TUNA_JOB_ID"'
code=0
gate /bin/sh -c 'exit 3' || code=$?
if [[ $code != 3 ]]; then
  echo "Expected the runner to propagate exit 3; got $code." >&2
  exit 1
fi

# Linux runtime and containment coverage. Helper scenarios report
# HELPER-SKIP without a delegated scope; any skip other than the helper
# entry points themselves fails the gate rather than passing silently. The
# clock-step validation runs separately below.
coverage="$ci/linux-coverage.json"
gate go -C apps/tuna test -json -count=1 \
  ./runner ./procid ./service ./jobmetrics ./scheduler \
  -run 'Linux|Cgroup|Certify|SameTick|BindFails|ExitedAndSignal|ParseStat|Anchor' \
  -skip '^TestLinuxAnchorAcrossClockStep$' \
  >"$coverage" || {
  jq -r 'select(.Action == "output") | .Output' "$coverage" >&2 || true
  exit 1
}
jq -r 'select(.Action == "pass" or .Action == "skip") | select(.Test) |
  "\(.Action)\t\(.Package | split("/") | last)\t\(.Test)"' "$coverage" | sort
skipped="$(jq -r 'select(.Action == "skip" and .Test and
  .Test != "TestLinuxContainmentHelper" and .Test != "TestLinuxKillHelper" and
  .Test != "TestLinuxNamespaceHelper") |
  "\(.Package) \(.Test)"' "$coverage")"
if [[ -n $skipped ]]; then
  printf 'Linux runtime coverage was skipped, not verified:\n%s\n' "$skipped" >&2
  jq -r 'select(.Action == "output" and (.Output | test("SKIP|HELPER-SKIP|no delegated|no cgroup2|no POSIX ACL|namespaces are unavailable|unshare"))) | .Output' \
    "$coverage" >&2
  exit 1
fi

# Step this disposable runner's realtime clock an hour forward and back: the
# per-boot anchor must keep start keys stable while /proc/stat btime moves.
# Never set TUNA_TEST_CLOCK_STEP on a shared or developer machine.
clockstep="$ci/linux-clock-step.json"
TUNA_TEST_CLOCK_STEP=1 gate go -C apps/tuna test -json -count=1 ./procid \
  -run '^TestLinuxAnchorAcrossClockStep$' >"$clockstep" || {
  jq -r 'select(.Action == "output") | .Output' "$clockstep" >&2 || true
  exit 1
}
if ! jq -e -s 'any(.[]; .Action == "pass" and .Test == "TestLinuxAnchorAcrossClockStep")' \
  "$clockstep" >/dev/null; then
  echo 'The clock-step validation did not pass.' >&2
  jq -r 'select(.Action == "output") | .Output' "$clockstep" >&2 || true
  exit 1
fi

gate dart test tool/test
gate python3 tool/test/model_command_test.py
gate python3 tool/test/host_toolchain_test.py
gate dart tool/dev.dart check all
gate nix flake check --system x86_64-linux --print-build-logs
gate nix build .#tuna --no-link --print-build-logs
gate go -C apps/tuna test -race ./scheduler ./storage ./service ./runner -count=1

# Release packaging: the installer must come from the pinned upstream Dart
# SDK, not Nix Dart, so it runs on a clean Ubuntu account.
bash tool/setup-linux-dart.sh "$ci/dart-sdk"
gate env PATH="$ci/dart-sdk/bin:$PATH" dart tool/dev.dart package release