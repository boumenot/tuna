# Contributor and agent guidance

This repository is Tuna: a machine-wide heavy-work broker and runner (Go)
plus a macOS monitor (Swift).
Follow [docs/development-lifecycle.md](docs/development-lifecycle.md).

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
- Full suites and compiles use the installed shared runner: on macOS,
  `"$HOME/.local/bin/tuna" --port 49783 -- <command>`; on Windows PowerShell,
  `& "$env:LOCALAPPDATA\Tuna\bin\tuna.exe" --port 49783 -- <command>`.
  If the broker is unavailable, report the blocker; never run heavy work
  unlocked, run a different checkout's code or change machine settings to
  bypass contention. Analyzers, formatters and focused tests run directly.
- Run `dart analyze`, formatter checks, `go vet`, focused tests and brokered
  `dart tool/dev.dart check <app|all>` (build and tests; `check all` covers
  the monitor on macOS) as useful local development/diagnostic checks.
  Passing hosted CI (macOS arm64 and Windows x64) for the actual final head
  is authoritative for platform shipping gates; the Ubuntu x64 job
  (native runtime gates and the Linux archive install) must also pass. Do not request waivers for
  duplicate local gates CI covers. Failed/missing/incomplete CI is not a pass.
  Non-CI manual/install acceptance remains separate; this does not configure
  branch protections. Keep `build` free of tests and `test` free of builds.
- Tests may use temporary brokers, ports and lock directories only inside
  their isolated child processes; production heavy commands keep the shared
  defaults.
- Do not remove shared lock files or broker state, kill runners with
  SIGKILL, suppress failed tests, infer issue repositories, or claim stale
  status is live.
- Keep docs and consumer skills consistent with behavior. Do not change
  global personal skills as part of repository work.
- Commit only when requested. Do not push, open a PR, merge or modify another
  branch unless the user explicitly requests that action. Worklog creation
  and implementation are separate permissions. A worklog never requires
  work or verification on two machines at once; split such work into a new
  worklog for the OS or OSes involved. Exception: "implement/ship/
  merge/land #N" authorizes the full `ship-worklog` loop, including PR and
  merge, under the
  [lifecycle](docs/development-lifecycle.md) step 5 and its
  [shipping criteria](docs/development-lifecycle.md#shipping-criteria).
