# Contributor and agent guidance

This repository is Tuna: a machine-wide heavy-work broker and runner (Go)
plus a macOS monitor (Swift).
Follow [docs/development-lifecycle.md](docs/development-lifecycle.md).
Run `just` to see the repository's commands. The root `justfile` follows
the [shared convention](https://github.com/boumenot/echobase/blob/master/docs/just.md).

- Work only in the host-provided checkout/branch; preserve unrelated changes.
- The broker and runner `tuna` live in `apps/tuna`, its monitors in
  `apps/tuna-monitor-macos/` and `apps/tuna-monitor-windows/` (WPF) and the generated Swift and .NET contract
  libraries in `packages/tuna-contract-swift` and
  `packages/tuna-contract-dotnet`; the contract is `docs/tuna.proto`.
  Regenerate bindings with `tool/generate.sh` on macOS or
  `tool\generate.ps1` on Windows, never by hand.
  `tool/dev.dart` (library and tests in `tool/`) builds and tests them; the
  root `pubspec.yaml` is a pub workspace. Do not create empty projects for
  future platforms.
- Develop inside the Nix dev shell on macOS/Linux: `nix develop` (or
  `nix develop -c <command>`). On Windows x64, use the native pinned
  toolchain and version check described in README. The default shell uses
  host Go and C compiler on both platforms, and host Dart on Linux only.
  Use `GOTOOLCHAIN=local` and
  `bash tool/check-host-toolchain.sh --race` before cgo/race gates.
  Nix pins release/CI Go/Dart and development protoc via `flake.lock`;
  hosted CI uses `nix develop .#ci`. macOS Swift comes from Xcode. Keep `flake.nix` and
  docs in sync when an SDK constraint changes. Swift package dependencies of
  `packages/tuna-contract-swift` and
  `apps/tuna-monitor-macos` are pinned as `flake.nix` inputs; change them
  there, in `Package.swift` and in `Package.resolved` together, or flake
  evaluation fails. The .NET SDK is pinned in root `global.json` (matching
  the flake) and NuGet packages exactly in `Directory.Packages.props` with
  committed `packages.lock.json` files; change them together. Recompute
  `vendorHash` when the vendored Go package set
  changes.
- Preserve the documented contract (`tuna` identity, service version
  compatibility, REST paths, `TUNA_*` variables, `TUNA_JOB_ID` nesting,
  default port 49783 and the singleton lock). Coordinate any contract change
  explicitly; incompatible runners, brokers and monitors refuse each other.
- The macOS and Windows monitors share one UI contract,
  `docs/design/monitor/README.md`, and its fixtures. Change the contract and
  fixtures first, then both Core libraries (both `MonitorFixtureTests` must
  pass) and both apps together; document deliberate native differences
  there. Review the paired CI fixture screenshots; pixels need not match.
- Prefix Dart instance members with `this.`. Reuse existing admission,
  process-tree and status mechanisms.
- Do not suppress failed tests. Keep `build` free of tests and `test` free
  of builds.
- Keep docs and consumer skills consistent with behavior. Do not change
  global personal skills as part of repository work.
- For live macOS monitor journeys, use the [verify-tuna-monitor
  skill](.github/skills/verify-tuna-monitor/SKILL.md). Never drive the
  installed monitor against the shared broker for verification.

## Repository facts

### Default branch and merge method

Work only on the host-provided branch; do not switch to or update `master`
locally to integrate. Commit, push, open a PR or merge only when the user
authorizes the action, including through the
[worklog shipping loop](docs/development-lifecycle.md#ready-implementation-and-done).
When authorized to merge, squash-merge into `master`. Respect host
restrictions. For local-only work, do not push, open a PR or merge the
local candidate.

### Worklogs and decision records

Verify the issue repository; do not infer it. See the lifecycle for
[shipping authorization and manual checks](docs/development-lifecycle.md#ready-implementation-and-done)
and [worklog labels, phases and history](docs/development-lifecycle.md#worklog-state).
Creating or updating a worklog is not permission to implement it.
Creating repository labels or changing their definitions requires separate
approval; a worklog request does not authorize applying a label sync.
See [technical decisions](docs/technical-decisions.md) for durable design
records.

### Test commands

Run analyzers, formatters and focused checks directly in the development
environment above. For example, on macOS/Linux:
`nix develop -c go -C apps/tuna test ./scheduler -run '^TestWeightedFIFOWithBoundedBackfill$' -count=1`.
Use the [installed shared runner](docs/development-lifecycle.md#gates) for
full suites and compiles, including `dart tool/dev.dart check <app|all>`.
If the broker is unavailable, report it; never run heavy work unlocked,
run another checkout's code or change machine settings to bypass contention.

### Gates

`just check` runs `dart analyze --fatal-infos`, the Dart formatter check on
`tool`, `gofmt -l apps/tuna`, and `go -C apps/tuna vet ./...`. On macOS and
Linux it also runs `shellcheck --severity=style` and `shfmt -d` on tracked
`*.sh` files. It runs
locked restore, `dotnet format --verify-no-changes --no-restore`, and a
warnings-as-errors Release build on the .NET contract solution on macOS and
Windows and the WPF monitor solution on Windows.

Follow the [shipping criteria](docs/development-lifecycle.md#shipping-criteria)
for exact-head hosted CI on macOS arm64, Windows x64 and Ubuntu x64. Do not
request waivers for duplicate local gates that CI covers. Record manual and
install acceptance separately. Use the [CLI and monitor gates](docs/development-lifecycle.md#gates)
for the checks that prove the result: an analyzer is not a build, and monitor
diagnostics do not prove what the UI renders.

### Heavy commands

Run `just build <app|all>`, `just test <app|all>`, `just check`,
`just verify <app|all>`, `just coverage` and `just generate [--check]`
through the installed shared Tuna runner. Use the personal command prefix
for worklog attribution when applicable. Never run these unlocked.
`just verify all` invokes the existing `dart tool/dev.dart check all`
build-and-test gate and writes the validation receipt; `just check` does not.
Run focused tests and formatters directly.

### Live operations

Production heavy commands keep the shared runner defaults. Use a temporary
test broker, port, state and lock location only in isolated test child
processes. Do not disturb the live broker, remove shared lock files or state,
or kill runners with `SIGKILL`. Record the target port and process identity;
check broker `Health` and process liveness separately. Waiting alone is not
a failure, and cached status is not evidence that the broker is alive.

### Risk areas

- Prioritize broker/runner/monitor compatibility and process lifetime:
  singleton lock, process-tree cleanup and process identity. Match PID and
  process-start identity; snapshots can race with forks and exits.
- Check durable state and recovery, admission and sharing, nested runs, exit
  propagation, stale versus live status, and cross-repository attribution.
  Verify findings on affected supported platforms and broker heavy rechecks
  as described under [Test commands](#test-commands). Check docs and skills
  against the commands consumers actually run.
- Use real child processes and isolated test brokers for admission, nesting,
  exit codes and cancellation. Reuse fake process tables for deterministic
  snapshot races. Use handshakes or bounded condition waits, and clean up
  children and temporary paths even on failure.
