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
   (a worklog or its PR) authorizes the full shared `ship-worklog` loop:
   commit, push, PR, gates, fixes, rebase, squash-merge to `master` and
   close the worklog.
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
   checks need explicit acceptance, not an invented pass. A worklog never
   requires work or verification on two machines at once; when it would,
   split that work into a new worklog specific to the OS or OSes involved
   and link it.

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
- The Ubuntu 26.04 x64 `CI` job must also pass for that commit. It runs the
  native Linux runner, broker and containment gates, packages the Linux
  release archive and installs it as a disposable account.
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
pinned Dart, protoc and .NET SDK toolchains; development Go and the C
compiler come from the host. The default Linux shell also uses host Dart.
Hosted CI uses `nix develop .#ci` for pinned Go and Dart. Swift comes from
system Xcode.

```bash
just setup
"$HOME/.local/bin/tuna" --port 49783 -- just check
"$HOME/.local/bin/tuna" --port 49783 -- just verify all
```

On Windows x64, use the pinned native toolchain and PowerShell commands in
the [Windows development instructions](development.md#windows-x64-development).
The equivalent gates are:

```powershell
just setup
& "$env:LOCALAPPDATA\Tuna\bin\tuna.exe" --port 49783 -- just check
& "$env:LOCALAPPDATA\Tuna\bin\tuna.exe" --port 49783 -- just verify all
```

`just check` runs the [language gates](../AGENTS.md#gates), including .NET
builds on macOS and Windows. `just verify all` calls `dart tool/dev.dart
check all`, which builds and tests every application implemented for the host
(on macOS, `tuna`, the Swift and .NET contract libraries and the monitor; the
monitor's broker integration test runs when
`build/tuna/tuna-test-broker` exists, which `check all` builds first; on
Windows, `tuna`, the .NET contract library and `monitor-windows`); use `build`,
`test` or `check` with a target name for one application. The `tuna` test
target also runs focused cases from all [model families](model/README.md),
including broker/runner scenarios and their witnesses; TLC logs go under
`build/tuna-model`.
Focused tests run directly, e.g. `dart test tool/test/dev_test.dart` for the
orchestrator.
Before installing, run brokered `just verify all` (build and test),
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
`PATH` entry; see [installation](supervision.md#validated-app-installer).
Record unperformed live-install/restart checks separately from focused
installer tests. An unavailable/incompatible shared broker blocks heavy
validation; bootstrap/cutover exceptions must be explicitly authorized,
never inferred from another worklog.
Regenerate contract bindings through the shared runner with
`just generate` on macOS (inside `nix develop`) or Windows; add
`--check` to verify them. Windows checks Go and C# bindings; macOS checks
Go, Swift and C#. The `tuna-contract-dotnet` test target runs the .NET gRPC
interoperability probe. The opt-in Swift gRPC interoperability probe
in the [development guide](development.md#contract-bindings) is an
integration test and also uses the shared broker.

If the installed broker is unavailable, do not run heavy work unlocked and
do not run another checkout's build; report the blocker (see the
[troubleshooting](usage.md#troubleshooting) notes). Do not mix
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

Monitor UI changes follow the shared
[monitor UI contract](design/monitor/README.md#changing-the-monitor-ui):
update the contract and its fixtures first, keep both platforms' Core
fixture tests passing with identical observed output, change both apps
together (or record why a change is platform-specific or a deliberate native
difference), and review the paired `monitor-fixtures-macos` and
`monitor-fixtures-windows` CI screenshots against the contract. That review
is human; CI does not compare pixels.

Check CLI exit propagation, admission/no-wait, nesting, cancellation and the
shared default port when changing runner behavior. Use temporary brokers
only for isolated tests. Record the platforms actually exercised.

### Coverage

The target for Go behavior coverage of `apps/tuna` is at least 90%. It is
reported, not yet enforced. Run it through the shared broker:

```bash
"$HOME/.local/bin/tuna" --port 49783 -- just coverage
```

`just coverage` runs `dart tool/dev.dart coverage tuna`: the Go tests with
`-covermode=atomic -coverpkg=./...` write `build/coverage/tuna.out`, then
[`covercheck`](../apps/tuna/tools/covercheck/main.go) prints per-package and
total behavior coverage and whether the total meets the floor. Test failures
and checker errors fail the command; coverage below the floor does not.
Behavior coverage counts hand-written statements, including the checker's
own package, and leaves out:

- generated files (a `// Code generated ... DO NOT EDIT.` header), such as
  `gen/tunapb`;
- error-forwarding blocks: an `if X != nil` without `else` whose body is a
  single `return` that passes `X` through, optionally wrapped (for example
  `return nil, fmt.Errorf("open: %w", err)`). Compound conditions such as
  `err != nil && !errors.Is(err, sql.ErrNoRows)` still count.

Only files compiled for the measuring host and default build tags are
measured, so macOS leaves out other-OS files and the `tuna_test_broker`
build. The floor applies to the whole module, not to each package or to the
lines a PR changes. Raise coverage by testing behavior; do not add tests that
only execute forwarding or other lines to move the number. The macOS arm64 CI
job reports the number. It sits at the floor and moves by a few statements
between runs, so enforcement waits for headroom
([#223](https://github.com/boumenot/tuna/issues/223)). Windows and
Linux are not measured yet
([#222](https://github.com/boumenot/tuna/issues/222)). Swift, Dart and C#
coverage is reported in worklogs when measured, not gated.

### Continuous integration

The `CI` workflow (`../.github/workflows/ci.yml`) runs on pull requests,
pushes to `master` and manual dispatch. It uses disposable GitHub-hosted
runners, does not use `pull_request_target`, and does not persist checkout
credentials or repository secrets; permissions are read-only. Actions are
pinned to commits and runner images to versioned labels. Fork pull requests
from external contributors require approval before running. Superseded pull
request runs are cancelled; `master` runs are not. Its platform jobs are:

| Job | Runner | Gate script |
|---|---|---|
| macOS arm64 | `xcode-27` | `nix develop .#ci -c tool/ci-macos.sh` |
| Windows x64 | `windows-2025` | `tool\ci-windows.ps1` |
| Ubuntu 26.04 x64 | `ubuntu-26.04` | `nix develop .#ci -c tool/ci-linux.sh` |

The macOS and Windows jobs check pinned toolchains and locked dependencies,
then run analyzers, formatters and vet directly. Brokered checks cover binding
staleness, tooling tests, models, the host's supported apps and release
packaging. macOS also runs the Nix package build and Go race tests, and
reports [Go behavior coverage](#coverage). Ubuntu
runs the native Linux runner, broker and containment tests and fails if
required coverage is skipped; it also checks the host toolchain, Linux app,
Nix flake/package and race tests, then packages the Linux release archive
and [installs and exercises it](../tool/ci-linux-archive.sh) as a disposable
account with a minimal environment. The shipping criteria above define which job results must
pass for a final head. CI does not replace manual installation, restart or
visible-behavior checks that it cannot establish.

Hosted jobs use a narrowly scoped CI-only bootstrap: each builds a
same-checkout broker with job-local state and runs heavy checks through it.
Windows may use an OS-assigned loopback port if its image reserves 49783.
No service or persistent runner is installed; the scripts refuse to run
outside their matching GitHub-hosted runner. This exception does not
authorize unlocked developer builds, persistent self-hosted CI or changes to
an installed broker. See the [CI workflow](../.github/workflows/ci.yml) and
its [macOS](../tool/ci-macos.sh), [Windows](../tool/ci-windows.ps1) and
[Linux](../tool/ci-linux.sh) scripts for implementation details.

## Worklog state

Use exactly one `status:*` label and at most one `size:*`. The status label
is authoritative; `Phase:` is optional and only describes active work:

| Label | `Phase:` if present |
|---|---|
| `status:in-progress` | intake / implementing / gating |
| `status:pr-open` | pr-review / awaiting user check / integrating |
| `status:blocked` | retain the phase where work stopped |
| `status:not-started`, `status:completed`, `status:cancelled` | omit |

PR phases require an open PR. Local-only work can finish at
an authorized, verified commit. Preserve append-only session history.
The shared [worklogs skill](https://github.com/boumenot/echobase/blob/master/skills/worklogs/SKILL.md)
defines the body template. The shared
[ship-worklog skill](https://github.com/boumenot/echobase/blob/master/skills/ship-worklog/SKILL.md)
defines how to record and verify authorization for each action. Those links
require access to Echobase. Without the shared procedure, do not infer
permission from a worklog; get explicit authorization for each action. Preserve
legacy date-only authorization records as written; do not retrofit times,
scope or permissions. If the record does not establish authorization for an
action under shared intake, get fresh explicit authorization before acting.
