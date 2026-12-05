#!/bin/bash
# Runs the macOS gates in a disposable GitHub-hosted job, from inside
# `nix develop .#ci`. See docs/development-lifecycle.md#continuous-integration
# for the CI-only bootstrap exception; never run this on a developer or
# self-hosted machine.
set -euo pipefail

if [[ ${GITHUB_ACTIONS:-} != true ||
  ${RUNNER_ENVIRONMENT:-} != github-hosted ||
  ${RUNNER_OS:-} != macOS || ${RUNNER_ARCH:-} != ARM64 ||
  -z ${RUNNER_TEMP:-} ]]; then
  echo 'CI bootstrap requires a disposable GitHub-hosted macOS arm64 job.' >&2
  exit 1
fi
if [[ -z ${IN_NIX_SHELL:-} ]]; then
  echo 'Run this script inside the Nix CI shell: nix develop .#ci -c tool/ci-macos.sh' >&2
  exit 1
fi

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"

xcodebuild -version
swift --version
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
gate tool/generate.sh --check
gate dart test tool/test
gate python3 tool/test/model_command_test.py
gate python3 tool/test/host_toolchain_test.py
gate dart tool/dev.dart check all
# Paired fixture screenshots for human review (docs/design/monitor); the
# workflow uploads them with the Windows job's.
screens="$RUNNER_TEMP/monitor-fixtures/macos"
mkdir -p "$screens"
for fixture in docs/design/monitor/fixtures/*.json; do
  name="$(basename "$fixture" .json)"
  "build/tuna-monitor-macos/Tuna Monitor.app/Contents/MacOS/TunaMonitor" \
    --render-fixture "$fixture" --output "$screens/$name.png"
  [[ -s $screens/$name.png ]] || { echo "No screenshot for $name." >&2; exit 1; }
  # Opaque, so the screenshot reads on any viewer background.
  sips -g hasAlpha "$screens/$name.png" | grep -q 'hasAlpha: no' ||
    { echo "Screenshot for $name has an alpha channel." >&2; exit 1; }
done
# Release assets from exactly the artifacts check all validated.
gate dart tool/dev.dart package release
gate nix build .#tuna --no-link --print-build-logs
gate go -C apps/tuna test -race ./scheduler ./storage -count=1
