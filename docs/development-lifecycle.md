# Development lifecycle

This lifecycle covers the Tuna broker and runner (`apps/tuna`), its macOS
monitor (`apps/tuna-monitor-macos`), the Swift and .NET contract libraries
(`packages/tuna-contract-swift`, `packages/tuna-contract-dotnet`) and the
`tool/` orchestrator.

## Ready, implementation and done

1. **Capture the work.** Use a GitHub worklog for substantial features,
   architectural changes or multi-session work. Small fixes may use an
   existing active issue. Record the request, scope, non-goals, observable
   acceptance criteria, affected platforms, risks and dependencies.
   Creating/updating a worklog does not start implementation.
2. **Agree the design.** Read relevant code and technical decisions. Resolve
   material behavior choices; preserve the current broker contract by default.
   Record durable decisions with rationale and limitations, proportionate to
   risk. Document any explicitly authorized contract migration.
3. **Implement bounded changes.** Use the host branch/worktree. Keep
   platform adapters explicit. Tests belong at the layer that owns the
   behavior: policy/parsing unit tests, real process/admission integration
   tests, native monitor model/presentation checks.
4. **Verify and review.** Require passing hosted CI for the final revision;
   use applicable local checks below for development and diagnosis. Fix introduced failures,
   not the test expectations. Record each manual check as `passed`, `failed`,
   `not run` or `not applicable`, separately from whether it is a required
   gate. UI changes need a focused macOS manual check when automation cannot
   establish the visible result. Review the diff for process lifetime,
   protocol compatibility, permission boundaries and error reporting.
5. **Integrate.** "Implement #N", "ship #N", "merge #N" or "land #N"
   (a worklog or its PR) authorizes the full `ship-worklog` loop: commit,
   push, PR, gates, fixes, rebase, merge to `master` and close the worklog.
   "Implement #N" continues through PR and merge. Use judgement on
   approvals per that skill's approval criteria; it owns the loop. The
   [shipping criteria](#shipping-criteria) below are this repository's
   additional requirements. Other requests keep their scope. Respect
   explicit local-only requests and host constraints; never switch/update
   the default branch outside the provided workspace. Use required commit
   trailers when applicable.
6. **Close the loop.** Record actual results, commit/PR links, remaining
   risks and follow-ups in the worklog. Do not call local completion
   "merged". Close only when its agreed scope is done. Required unperformed
   checks need explicit acceptance, not an invented pass.

## Shipping criteria

Repository gates and criteria for the `ship-worklog` loop, in addition to
its own safety rules:

- Heavy checks run through the installed shared runner at
  `~/.local/bin/tuna` on macOS or `%LOCALAPPDATA%\Tuna\bin\tuna.exe` on
  Windows; never unlocked.
- Both hosted `CI` jobs (macOS arm64 and Windows x64) must pass for the
  actual final commit, including their analyzer, formatter, brokered
  application, package and race gates. Failed, cancelled, missing or
  incomplete CI is not a pass; changes or rebases require fresh evidence
  for the resulting head.
- The Ubuntu 26.04 x64 bootstrap `CI` job must also pass for that commit.
  It establishes pinned-toolchain and repository checks on Linux only, not
  Linux runtime or release support, which do not exist yet (#96).
- CI is authoritative for the platform gates it covers. Duplicate local
  macOS/Windows runs are useful for development and diagnosis, not additional
  shipping requirements; do not prompt for a waiver of those duplicate runs.
- Required checks CI cannot establish, such as actual installation/restart
  or manual visible behavior, remain separate and must be recorded accurately.
- The worklog records the checks run and not run, with their results.
- The worklog has exactly one `status:*` label at every phase.

## Gates

On macOS, run gates inside the Nix dev shell (`nix develop`, or prefix each
command with `nix develop -c`); see [flake.nix](../flake.nix). It provides
the pinned protoc and .NET SDK toolchains; development Go, Dart and the C
compiler come from the host. Hosted CI uses `nix develop .#ci` to retain
pinned Go/Dart. Swift comes from system Xcode.

```bash
dart pub get
export GOTOOLCHAIN=local
bash tool/check-host-toolchain.sh --race
dart analyze
dart format --output=none --set-exit-if-changed tool
gofmt -l apps/tuna
go -C apps/tuna vet ./...
"$HOME/.local/bin/tuna" --port 49783 -- dart tool/dev.dart check all
```

On Windows x64, use the pinned native toolchain and PowerShell commands in
the [Windows development instructions](../README.md#windows-x64-development).
The equivalent brokered gate is:

```powershell
& "$env:LOCALAPPDATA\Tuna\bin\tuna.exe" --port 49783 -- dart .\tool\dev.dart check all
```

`check all` builds and tests every application implemented for the host
(on macOS, `tuna`, the Swift and .NET contract libraries and the monitor; the
monitor's broker integration test runs when
`build/tuna/tuna-test-broker` exists, which `check all` builds first; on
Windows, `tuna`, the .NET contract library and `monitor-windows`); use `build`,
`test` or `check` with a target name for one application. The `tuna` test
target also runs the bounded descendant-discovery, finish-report, monitor
freshness, priority and Windows process models and their witnesses; TLC logs
go under `build/tuna-model`.
Focused tests run directly, e.g. `dart test tool/test/dev_test.dart` for the
orchestrator.
The two host-wide operations are brokered `check all` (build and test),
then `dart tool/dev.dart install all` (deploy the unchanged validated
artifacts, without builds/tests); use `nix develop -c` on macOS.
Installation is not a verification gate
and requires separate deployment authorization; use temporary destinations
in tooling tests. It stages the macOS runner at `~/.local/bin/tuna` and the
monitor at `~/Applications/Tuna Monitor.app`; on Windows it stages the runner
at `%LOCALAPPDATA%\Tuna\bin\tuna.exe` and the monitor at
`%LOCALAPPDATA%\Tuna\Monitor`. On macOS it refuses running apps and
legacy symlinks, and never manages services, login settings or state;
stop/drain and restart steps remain explicit. On Windows it refuses a running
monitor and any
`tuna.exe` other than its own supervised broker, then stops, replaces and
restarts that broker through the per-user logon task and adds the user
`PATH` entry; see [installation](../README.md#install-and-supervision).
Record unperformed live-install/restart checks separately from focused
installer tests. An unavailable/incompatible shared broker blocks heavy
validation; bootstrap/cutover exceptions must be explicitly authorized,
never inferred from another worklog.
Regenerate contract bindings through the shared runner with
`nix develop -c tool/generate.sh` on macOS, or
`powershell.exe -NoProfile -File .\tool\generate.ps1` on Windows; add
`--check` to verify them. Windows checks Go and C# bindings; macOS checks
Go, Swift and C#. The `tuna-contract-dotnet` test target runs the .NET gRPC
interoperability probe. The opt-in Swift gRPC interoperability probe
in the [README](../README.md#contract-bindings) is an
integration test and also uses the shared broker.

If the installed broker is unavailable, do not run heavy work unlocked and
do not run another checkout's build; report the blocker (see the
[troubleshooting](../README.md#troubleshooting) notes). Do not mix
incompatible runner and broker versions in actual workloads. Tests may use
temporary brokers, ports and lock directories only inside their isolated
child processes. Full/coverage suites, monitor suites and all compiles run
through the shared broker. Analyzers and formatting run directly. Targeted
checks can precede the full release gates. Monitor UI changes also need a
manual launch check
(`open "build/tuna-monitor-macos/Tuna Monitor.app" --args --port PORT`
against a temporary broker). Adding `--diagnostics-port N` lets
`curl http://127.0.0.1:N/diagnostics` check the monitor's presented
connection, status and Dock state; that is not evidence of rendered
pixels, so it does not replace a required visual check.

Check CLI exit propagation, admission/no-wait, nesting, cancellation and the
shared default port when changing runner behavior. Use temporary brokers
only for isolated tests. Record the platforms actually exercised. No fixed coverage percentage or named-model
review requirements are imported.

### Continuous integration

The `CI` workflow runs the gates above on GitHub-hosted macOS arm64
(`nix develop .#ci -c tool/ci-macos.sh`, with pinned Xcode) and Windows x64
(`tool\ci-windows.ps1`) for pull requests, pushes to `master` and manual
dispatch:

| Local gate | macOS job | Windows job | Ubuntu job |
|---|---|---|---|
| `dart pub get`, `dart analyze`, `dart format`, `gofmt -l`, `go vet` | direct | direct | direct |
| `generate.sh`/`generate.ps1 --check` | brokered | brokered | not run (needs Swift) |
| `dart test tool/test`, `model_command_test.py` | brokered | brokered | focused subset, direct |
| `dart tool/dev.dart check all` | brokered | brokered | not run (no Linux target) |
| `nix build .#tuna`, `go test -race ./scheduler ./storage` | brokered | not applicable | unbrokered, job only |

The Ubuntu 26.04 x64 job (`nix develop .#ci -c tool/ci-linux.sh`) is a
bootstrap job: Tuna has no Linux runner or broker yet. It also runs
`nix flake check` and verifies that the Linux build refuses to act as runner
or broker. Its focused tests are `host_toolchain_test.py`, the
`dev_test.dart` target cases and the CI guard tests. Native Linux runtime
gates follow the Linux platform layer (#103).

Hosted jobs have a narrowly scoped bootstrap exception. The macOS and Windows
scripts each build one
same-checkout production broker in job-local temporary storage, without
installation or service registration. It then runs the heavy gates through
that broker at port 49783, or on Windows at an OS-assigned port when the
image reserves 49783. With no Linux broker to build, the Ubuntu script runs
its few heavy checks sequentially and unbrokered within its disposable job.
This is not permission to bootstrap or run unbrokered on developer
or persistent self-hosted machines, and all three scripts refuse to run there.
See [Continuous integration](../README.md#continuous-integration).

Passing both platform jobs (macOS arm64 and Windows x64) for the final
revision is the authoritative platform shipping criterion, not merely a
regression signal; the Ubuntu bootstrap job must also pass. Record the run
URL, tested commit and each job's conclusion in the worklog. Local platform
checks need
not duplicate passing CI and require no waiver; non-CI acceptance checks
remain separate. This policy does not configure GitHub branch protections
or imply that required status checks have been configured there.

## Worklog state

Use exactly one `status:*` label and at most one `size:*`. Labels and
`Phase:` must match reality:

| Phase | Label |
|---|---|
| not started | `status:not-started` |
| intake / implementing / gating | `status:in-progress` |
| blocked | `status:blocked` |
| pr-open / awaiting user check / integrating | `status:pr-open` |
| done | `status:completed` |
| cancelled | `status:cancelled` |

PR phases apply only when a PR was requested. Local-only work can finish at
an authorized, verified commit. Preserve append-only session history.
The [worklogs skill](../.github/skills/worklogs/SKILL.md) defines the body
template; [implementing-worklogs](../.github/skills/implementing-worklogs/SKILL.md)
records the authorized scope and resumes only within it.
