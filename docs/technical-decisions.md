# Tuna technical decisions

These decisions describe the current implementation and its constraints.
The [design and decision record](design.md) holds the full service design;
Git history holds superseded decisions, including the earlier Dart
`heavy-lock` runner and its monitor, which were removed in
[#35](https://github.com/boumenot/heavy-lock/issues/35).

## One repository around Tuna

**Decision.** The repository ships only the Tuna broker and runner
(`apps/tuna`), its macOS monitor (`apps/tuna-monitor-macos`) and the
generated Swift contract library (`packages/tuna-contract-swift`). Source,
generated code, paths, modules, packages and protocol, service and runtime
identifiers describe the current service without version suffixes: Go
module `github.com/boumenot/tuna/apps/tuna`, proto package `tuna`, Go
package `tunapb`, Swift module `TunaContract`, REST paths without a version
prefix, state under `~/Library/Application Support/tuna` and launch label
`com.github.boumenot.tuna`. Historical copies are not kept in the tree.

The identity change is breaking, so the service version restarted at major 3
(`3.0.0-dev.1`) and clients' minimum minor reset to 0. An earlier broker,
runner or monitor refuses the new one and vice versa; they must be replaced
together (see [supervision](supervision.md#migrating-an-earlier-installation)).
The queue-priority addition advances the prerelease to `3.0.0-dev.2` so an
older broker cannot silently ignore a new runner's requested priority.
The completion-ordered query and its event fence advance it to
`3.0.0-dev.3`; a dev.2 broker, runner or monitor cannot be mixed with dev.3.
From `3.0.0-dev.4` (#89), compatibility is decided by Health's protocol
range rather than the version string: a broker serves protocols
`min_protocol_version` through `protocol_version`. The user approved a
pre-1.0 exception for #5: protocol 2 requires minimum 2 because protocol 1
runners cannot supply boot identity. This upgrade requires a full drain of
queued and running jobs. The service version is informational.

The first release-candidate prerelease (#65) sets `ServiceVersion` to
`1.0.0-rc.1` so the tag, asset names, `BUILD-INFO.json` and `tuna --version`
agree. Only this informational string changes: protocol 2 (minimum 2) and
database schema 10 are unchanged, so it neither affects compatibility nor
requires a drain. The second prerelease (#96) sets
`1.0.0-rc.2` the same way, to stage the first Linux assets; again only the
informational string changes.

The first stable baseline (#56) sets the service version to `1.0.0`, the
storage schema to 1, and the protocol range to 1 through 1. The database
starts fresh; prerelease migration steps are folded into the initial
schema. There is no prerelease backup or adoption. The
[first-release cutover](supervision.md#first-release-cutover) retires all
prerelease binaries, including development builds whose old protocol
number happens to match. Later released upgrades keep the normal protocol
compatibility and migration guarantees.

Both monitors embed the same version as the broker (see
[releases](#releases)). `v1.0.0-rc.1` predates this and
ships monitors that report `0.1` (macOS) and `1.0.0` (Windows).

## Queue admission priority

Jobs have a signed 32-bit admission priority, default 1337; lower values
precede higher values and `queue_seq` breaks ties. This is separate from OS
process priority and never preempts reservations. Priority is strict, with
no aging; ongoing lower-numbered submissions can starve higher-numbered
jobs. Changing a waiting job's priority preserves its sequence. An explicit
reorder clamps its priority only as necessary to reach the requested place.
Bounded backfill, force-start and resource safeguards remain in effect. See
[scheduler](scheduler.md#policy) for the full interaction.

**Exceptions.** Links to existing issues keep the current GitHub repository
URL until the repository is renamed. Storage migration test data and tests
named after database schema versions (`schema_v1.sql`, `schema_v2.sql`)
describe schema versions, not service versions. The legacy event timestamp
conversion stays for databases written by earlier builds.

## Automatic job weights

**Decision (#205).** A runner may ask the broker to choose a job's weight
from the job's own past runs with `--weight auto`; an explicit numeric weight
(including the `heavy` default) is unchanged on the wire and in behavior.
The broker, not the runner, resolves `auto` because only it holds the
history, the live capacity and the processor count, and it resolves it once:
inside the write transaction that accepts the submission, before the no-wait
admission decision, so the decision, the job and its reservation commit
together. A retransmission with the same idempotency key returns the stored
weight and explanation and never recomputes against newer history; a
`--retries` retry is a new submission and resolves against the history at
its own acceptance. A no-wait busy refusal stores only its key, as before.

- **Contract.** `SubmitJobRequest` gains `weight_mode` (`AUTO`; unspecified
  means the numeric `weight`, which must then be 0 for `AUTO`, so `auto` is
  never encoded as an invalid number) and an optional `match_key`. Both join
  the canonical hash as named extensions only when present, so earlier
  hashes are unchanged. `Job` gains `match_key` and, for automatic weights,
  a `WeightDecision` (basis, runs, median and p90 cores, cores per slot,
  target, previous weight and whether capacity or the lowering limit
  applied). `ResourceSummary` gains `total_cpu_time` and its
  `total_cpu_source`; `ReportFinishedRequest` gains the runner's total and
  source. `Health.automatic_weights` advertises support. An older broker
  rejects the new request fields (its canonical hashing refuses unknown
  fields), so the runner checks `automatic_weights` first and fails an
  `auto` or `--key` submission with "upgrade the broker" before submitting.
  The protocol range stays 1-1, so numeric submissions keep working between
  any mix of old and new runners and brokers. Older clients ignore the new
  fields; older monitors show the resolved weight as before.
- **Match key.** Repository, then the worklog when recorded, then the
  command with wrappers (`env`, assignments, `nix develop/shell -c`,
  `caffeinate`, `direnv exec`, `time`, `nice`, `timeout`; a shell's `-c`
  script keeps only the steps that do the work, without `cd`, tests,
  output filters such as `| tail` and redirections), paths (POSIX or
  Windows; the program and interpreter scripts keep their base name, without
  `.exe`) and identifiers (UUIDs, hashes, numbers of four or more digits)
  removed. `--key TEXT` replaces the whole key. The broker computes and
  stores the key on every job, so numeric jobs contribute history; the
  schema migration backfills keys for existing jobs.
- **CPU source.** A job's total CPU is the CPU time the runner observes at
  the root's exit: on macOS and Linux the root's wait accounting, which
  includes every descendant the tree waited for; on Windows the job
  object's accounting of every process that ran in it. Sampling now only
  supplies peaks. Descendants that outlive or escape the root (orphans,
  daemons) are not counted, so the source is recorded and never reported as
  complete. The existing `cpu_time` keeps its meaning (sampled tree plus
  the root's final wait delta). Investigation for #205 showed it
  double-counts waited descendants that were also sampled: on this Mac 433
  of 783 runs longer than 30 s averaged more cores than their own sampled
  peak and 10 averaged more than its 6 CPUs. It is kept for compatibility
  and analytics but never used for weights.
- **Estimate.** Usable observations are runs with the same key that exited
  with code 0, were not cancelled, ran at least 5 s and recorded a total
  CPU source; cores are total CPU divided by root elapsed time. Over the
  newest 20, by a durable observation sequence assigned when the job
  finishes with a recorded total, after which it can no longer be
  cancelled (never by wall-clock time), with at least 5,
  the target is `ceil(p90 cores / cores per slot)` clamped to 1 and the
  live capacity, where cores per slot is the broker's processor count
  divided by its capacity. Percentiles use nearest rank. Each key keeps a
  durable current weight (initially the default 2) and the observation
  sequence of its last step. A higher target is adopted at once. A lower
  target lowers the weight by one, and only when at least 5 usable runs
  have been observed since the last step, so concurrent submissions over
  the same history lower it at most once and runs on an overloaded machine
  cannot pull it down quickly. Fewer than 5 usable runs falls back to 2.
  Unusable runs never enter the estimate.
- **Explanation.** The monitor's selected job and the CLI job lines show
  the stored decision, for example `auto 3 (p90 4.3 cores, 20 runs)` or
  `auto→default 2 (3 runs)`. `tuna weights` is a read-only report of each
  key's run count, median and p90 cores, current weight and the weight the
  next automatic submission would get; it never changes state.
- **Scope.** `auto` is opt-in. No broker setting makes it the default in
  this change; numeric submissions stay explicit. Enforcing budgets at run
  time (#204) and over-reservation display (#203) are separate.
- **Storage.** Schema version 2 adds the job's key, weight mode and
  decision, the summary's total CPU and source, the observation sequence
  and per-key estimates. It is Tuna's first released migration: the broker
  takes its pre-migration backup, and an older broker refuses the migrated
  database. Earlier runs have no recorded total CPU source and are never
  observations, so automatic weights start from new runs and fall back to 2
  until a key has 5 (the user chose this over a bridge from the legacy
  `cpu_time`, for simpler code).

**Alternatives.** Resolving in the runner would need the history on every
client and could not be atomic with admission. Recomputing on each read
would let a retransmission change a committed job's weight. A protocol bump
would make new runners refuse older brokers even for numeric weights.
Using the legacy `cpu_time` would learn from double-counted observations.
A machine-learning model is out of scope; the estimate uses percentiles.

## Repository skills and lifecycle

Keep `tuna-modeling` repository-local. Use the
[shared skills](skills.md) for worklogs, shipping and its tribunal,
verification, test-driven development, and debugging. The
[development lifecycle](development-lifecycle.md) defines Tuna's
additional shipping gates. [skills/tuna](../skills/tuna/SKILL.md) is the
portable consumer template for the installed `tuna` runner, and
[skills/list-worklogs](../skills/list-worklogs/SKILL.md) a read-only
worklog-list template. `dart tool/dev.dart package skill` packages only the
`tuna` skill as a deterministic, unversioned tar release asset; the release
workflow versions and publishes it. Every repository invoker of heavy work
uses the shared broker; nothing runs heavy work unlocked.

**Platform validation (2026-11-29).** Passing both hosted CI jobs for the
final commit is authoritative for platform shipping gates. Local runs are
development/diagnostic evidence, not mandatory duplicates requiring waivers.
Checks CI cannot establish remain separate. This is policy, not a claim that
GitHub branch protection is configured.

**Linux CI (2026-11-29, #101).** A hosted `ubuntu-26.04` x64 job runs
`nix develop .#ci -c tool/ci-linux.sh`. It began as bootstrap checks while
Linux refused to run; the head that lifted #103's runner/broker and the
dev-tool host gates replaced the refusal checks with native gates through a
job-local broker: runner admission and exit status, the Linux runtime and
containment tests (any skip, including a missing delegated scope, fails the
job; the workflow enables linger so the user manager can delegate),
`dart test tool/test`, `check all`, `nix flake check`, `nix build .#tuna` and
race tests, then packages the Linux release archive; the script refuses any
other machine. A following step, `tool/ci-linux-archive.sh`, installs that
archive as a disposable account outside the Nix shell (#96).

## Nix development shell

**Decision.** On macOS/Linux, repository development uses a flake dev shell
(`flake.nix`, pinned by `flake.lock`) providing `protoc` and the Go
plugins, .NET, Python 3, git, gh and jq. The default shell keeps host Go
and C compiler on macOS and Linux. It provides pinned Dart on macOS so the
orchestrator can run without a separate Dart installation; Linux (including
WSL) still uses host Dart as introduced by #100. Go must satisfy
`go.mod` with `GOTOOLCHAIN=local`, preventing automatic toolchain downloads;
`dart pub get` enforces the workspace SDK range. A direct
`tool/check-host-toolchain.sh --race` preflight checks the Go minimum and
Go's effective `CGO_ENABLED`/`CC` before cgo/race gates. It
uses `mkShellNoCC` so macOS keeps the system Xcode Swift toolchain for the
monitor and Swift library. On Windows x64, native archives are pinned by
`tool/windows-toolchain.json` and checked against the Nix package versions
when the flake is evaluated. The setup script verifies archive SHA-256 hashes
and writes only to a new, explicitly chosen directory; Python and Java are
separate prerequisites.

**Consequences.** Host development SDKs can differ within the manifest
constraints. Hosted CI uses the separate `.#ci` shell with pinned Go/Dart,
and `nix build .#tuna` retains its pinned Go compiler; Windows keeps its
pinned native mirror. No development C compiler or build container is
provisioned. Ubuntu's multi-user Nix package is suitable for WSL, but
daemon group access and flake features must be verified. Linux runtime
support shipped through #103, #104 and #96; #99's user-approved sequential WSL bootstrap exception
does not authorize other machines, extra brokers or permanent unlocked gates.
Nix is a development dependency only: the installed `tuna` binary is
self-contained. Toolchain updates are explicit `nix flake update` changes
that also update the Windows version/hash mirror and must pass all gates.
The native Windows runtime and its brokered build/install gates still depend
on the Windows runtime port.

## Application layout and build orchestration

**Decision.** Shipped applications live under `apps/` and libraries under
`packages/`. Development tooling lives in `tool/`: an SDK-only Dart
orchestrator (`dart tool/dev.dart`) with one adapter per application and the
commands `list`, `build`, `test`, `check`, `install` and `uninstall`. `build` never runs
tests, `test` never builds, and `check` runs both and reports each failure.
`all` selects the applications implemented for the host. Unknown targets
exit 64; host-unsupported targets exit 69 and never report success. Outputs
go to `build/<app>/`. A successful `check all` validates and fingerprints the
installable app set; `install all` installs only that unchanged set, staging
and validating all applications before replacement and rolling back on
failure. Windows selects `tuna` and `monitor-windows`, with x64 `.exe`
artifacts, a runner under `%LOCALAPPDATA%\Tuna\bin` and the monitor
directory at `%LOCALAPPDATA%\Tuna\Monitor`. The Swift contract package is a
library, not an install target. The root `pubspec.yaml` is a pub workspace
over `tool`.

`uninstall all` removes the installed runner on macOS and Windows. On macOS
it also removes the monitor bundle and a verified, unloaded Tuna launch
agent; it refuses running Tuna processes and indeterminate process or startup
state instead of stopping work, and preserves PATH. On Windows it removes a
verified monitor directory, refuses running monitors and `tuna.exe` processes
other than its own supervised broker, and refuses a logon task not running
the installed runner. It then disables and stops that task, removes the apps
and user PATH entry, and unregisters the task last, restoring the previous
state if a removal step fails
([Windows broker supervision](#windows-broker-supervision)). Both preserve
broker data, logs and the singleton lock. It is an
orchestrator command rather than `tuna uninstall` so the runner does not
remove itself and install/uninstall stay in one tested implementation.

**Rationale and alternatives.** The user considered replacing the Dart-only
orchestrator with a cross-platform task runner, but chose to retain Dart.
This keeps orchestration, host selection, install validation, and their
focused tests in one implementation rather than splitting them between a
task-file and a second-language installer helper. Dart remains a
tooling-only dependency in the Nix shell; it is not shipped with Tuna.
A running monitor keeps its old code until it is quit and reopened.

## Toolchain, layout and contract bindings

**Context.** The broker needs a Go executable, pinned generators and Go/Swift bindings for
`docs/tuna.proto`. The user directed that dependencies be defined in
`flake.nix` and that the current Mac (macOS 26.7.3/arm64, Xcode 27.2, Swift
6.4.2) be the baseline; the macOS 26+ floor is user-confirmed. The choices
below were delegated.

**Decision.** `tuna` is a shipped application, so its Go module lives in
`apps/tuna` (module `github.com/boumenot/tuna/apps/tuna`), not at the
repository root. The flake supplies Go, `protoc` and the Go plugins, and
exposes `packages.tuna` whose `vendorHash` pins the Go module dependencies.
Generated Go code goes to `apps/tuna/gen/tunapb`, the contract's
`go_package`.

Swift bindings live in a separate library package,
`packages/tuna-contract-swift`. It uses grpc-swift-2 2.4.4, grpc-swift-protobuf 2.5.0 and swift-protobuf
1.41.0 exactly; gRPC Swift 2 documents macOS 15+, below the macOS 26 floor. Every
resolved Swift dependency, including transitive swift-collections 1.7.6, is
defined in `flake.nix` as a non-flake input pinned by tag, so `flake.lock`
records its commit. SwiftPM cannot consume Nix store sources without
replacing URL requirements with local paths, which would break plain
`swift`/Xcode builds, so `Package.swift` and `Package.resolved` remain and
must agree with the flake: flake evaluation (`nix develop`, `nix flake
check`) throws on any difference in the pin set, location, tag, commit or
`exact:` requirement, and `tool/dev.dart` and `tool/generate.sh` build
with `--only-use-versions-from-resolved-file`, so SwiftPM cannot drift from
the verified file. The
Swift protoc plugins are built with Xcode's Swift from those same pinned
packages rather than taken from Nix. Only messages and clients are
generated: the monitor never serves the API. Generated files in every language are committed. `tool/generate.sh`
regenerates or checks Go, Swift and C# on macOS, while `tool\generate.ps1`
regenerates or checks Go and C# on Windows (see [.NET contract
library](#net-contract-library)); both run under the shared gate and
support `--check` to detect drift. `tool/dev.dart` builds and tests `tuna`
and the contract libraries on supported hosts.

**Alternatives.** Nixpkgs has `protoc-gen-swift` but no gRPC Swift 2
generator, and realizing it required ~1.3 GiB of downloads for a Nix Swift
toolchain that could drift from both Xcode and the runtime libraries. A
SwiftPM build plugin would regenerate on every monitor build, needing
`protoc` at build time outside the dev shell. A root `go.mod` contradicts
the `apps/` layout. Feeding the flake's Swift sources to SwiftPM via
`.package(path:)` or mirrors would make the package unbuildable outside the
dev shell, and pinning only in SwiftPM would leave the flake silent about
the Swift inputs, contrary to the user's direction.

**Limits.** SwiftPM, not Nix, still fetches and builds the Swift
dependencies; the flake defines and enforces their versions but the Swift
manifests must be updated alongside it. Xcode and its Swift toolchain
remain a system prerequisite. New Swift dependencies must be added as flake
inputs too, or flake evaluation fails. The `vendorHash` must be updated
when the vendored Go package set changes, even if `go.sum` does not. Only
this Mac has been exercised.

## SwiftPM caches across worktrees

**Context.** Each Copilot session builds the two Swift packages in its own
worktree, and every package keeps dependency repositories, checkouts and
compiled output in its own `.build`. A 2026-12-05 cleanup found about
34 GiB in Tuna worktrees, mostly Swift `.build` directories, where `du`
reported ~264 MiB of repositories and ~235 MiB of checkouts per package
([#137](https://github.com/boumenot/tuna/issues/137)).

**Measurements.** On this Mac (Swift 6.4.2, 2026-12-10), two and then
three fresh `git worktree`s at the same commit were built on a disposable
APFS disk image, so `df` shows physical usage including copy-on-write
clones. `--cache-path` on that volume stood in for the default cache, which
uses the same code path from `~/Library/Caches/org.swift.swiftpm` on the
same APFS volume as the worktrees. Each worktree resolved both packages,
then built the contract library and tests, the monitor in release mode
and its tests, all with `--only-use-versions-from-resolved-file` under the
shared broker. Physical growth:

| Step | Default shared cache | Cache disabled |
|---|---|---|
| Shared cache (once) | 262 MiB | none |
| Resolve, first worktree (cold, network) | 743 MiB, 26 s (includes cache) | not measured |
| Resolve, later worktree | 481 MiB, 8 s | 1012 MiB, 38 s |
| Build, both packages | 1478 MiB, 189–205 s | 1496 MiB, 220 s |
| Total per later worktree | ~1.9 GiB | ~2.5 GiB |

Each package's `.build/repositories` is an APFS clone of the cache: `du`
counts 262 MiB, but the two clones in a worktree added ~13 MiB together.
The real per-worktree cost is the checkouts (234 MiB in each package, the
same dependency set twice) and compiled output in `.build/out` (~450 MiB
for the contract library, ~985 MiB for the monitor). A no-op rebuild took
92 s and used no space. Timings varied with other load on the machine.

Reclaiming space: `swift package clean` on both packages freed 1476 MiB in
4 s, kept `repositories` and `checkouts`, and the next build took 197 s.
Removing the worktree freed 1972 MiB (its sources included) in 4 s.

Concurrency: in one heavy broker admission, two more fresh worktrees and
two fixture packages pinning swift-log 1.17.2 (Tuna's pin) and 1.16.2
started within 7 ms and resolved into one empty shared cache at once. The
two Tuna builds overlapped for 396 s; a second round with a warm cache
and removed `.build` directories overlapped for 439 s. Both rounds
succeeded. `Package.resolved` hashes did not change, both worktrees stayed
git-clean, every checkout matched its `Package.resolved` revision, each
fixture checked out its own swift-log revision, no file was written
outside the packages' `.build` directories and the cache, and the cache
held only `repositories` and `manifests`.

**Decision.** Keep SwiftPM's defaults. Its built-in dependency cache is
already shared across worktrees, safe under concurrent resolves with
different pins, and on APFS saves ~530 MiB per worktree. An explicit
shared `--cache-path` would use the same mechanism, so it saves nothing
more and was not adopted. `.build` (checkouts and compiled output) stays
private to each package and worktree. Build and CI flags are unchanged,
and the CI cache of `~/Library/Caches/org.swift.swiftpm` stays as it is.
Reclaim space explicitly:

- Archive finished sessions or remove idle worktrees; this reclaims
  ~1.9 GiB of Swift data per built worktree.
- In a worktree that stays, `swift package clean --package-path <package>`
  reclaims ~1.5 GiB of compiled output and keeps the checkouts that
  release packaging reads license files from
  (`apps/tuna-monitor-macos/.build/checkouts`). It never touches `build/`,
  so validated artifacts and installation are unaffected; the next Swift
  build is a full ~3 minute rebuild.

**Alternatives.** A shared `--scratch-path` or shared checkouts would
remove the remaining duplication but share mutable build state between
concurrent builds and different pins; that needs its own design and
concurrency evidence. A `dev.dart` clean target would only wrap `swift package clean`.
Automatic pruning or cache size limits are unnecessary: the shared cache
is bounded by the pinned dependency set, and the large data lives in each
worktree. `swift package reset` would also delete checkouts that
packaging needs until the next resolve. Machine-wide SwiftPM
configuration was not changed.

**Limits.** Clone sharing needs the cache and worktrees on the same APFS
volume; elsewhere, or after SwiftPM fetches new objects into a worktree's
repository, those copies are physical. `du` overstates cloned
repositories, so use `df` or volume usage when comparing. Only this Mac
was measured.

## .NET contract library

**Context.** The Windows monitor (#74) needs native contract bindings, as
the macOS monitor uses `packages/tuna-contract-swift`. The user confirmed
that the Windows monitor will use WPF. The remaining choices were delegated
(#73).

**Decision.** Generated C# bindings live in a separate library,
`packages/tuna-contract-dotnet/src/Tuna.Contract`, targeting plain
`net10.0`. A WPF app targets `net10.0-windows` and can reference it
directly, while the library and its MSTest tests still build and run on
macOS, so the cross-language golden encodings are checked on both hosts.
.NET 10 is the current LTS. Only messages and clients are generated
(`--grpc_opt=no_server`), in namespace `Tuna`; the proto gains no
`csharp_namespace` option, so Go and Swift descriptors are unchanged. A
handwritten `TunaContract.cs` ports the Swift identity, SemVer
compatibility and `ErrorInfo` helpers.

The SDK is 10.0.404, pinned in root `global.json` (`rollForward: disable`).
Nix supplies `dotnetCorePackages.sdk_10_0-bin`; flake evaluation throws if
its version differs from `global.json` or the Windows mirror. Windows uses
Microsoft's official SDK archive, verified by SHA-256. NuGet pins are exact
(`[x.y.z]`) in root `Directory.Packages.props` with central transitive
pinning: Google.Protobuf 3.36.2 matches protoc 36.2, and Grpc.Core.Api,
Grpc.Net.Client, Grpc.StatusProto and Grpc.Tools are 2.85.0. Each project
commits `packages.lock.json`, which records content hashes, and every
scripted restore uses locked mode. Root `nuget.config` limits sources to
nuget.org. The C# gRPC plugin is the `grpc_csharp_plugin` that ships in
the pinned Grpc.Tools package; the generators locate it through
`PkgGrpc_Tools` and run one `protoc` invocation with the Go (and, on macOS,
Swift) outputs. Generated `Tuna.cs` and `TunaGrpc.cs` are committed and
checked with `--check` on both hosts. `tool/dev.dart` builds and tests
`tuna-contract-dotnet` on macOS and Windows. Its test step also runs the
Go `TestDotnetGRPCCompatibility` probe, which drives the .NET client
against the Go server on one shared port.

**Alternatives.** Building the C# gRPC plugin from Nix's grpc would take
another toolchain, and Nix has no Windows build. Grpc.Tools' MSBuild
integration would regenerate on every build, unlike the committed Go and
Swift bindings. A `net10.0-windows` library would prevent checking the
bindings on macOS. Nix's source-built `sdk_10_0` (10.0.1xx) has no matching
official Windows archive.

**Limits.** NuGet, not Nix, fetches the packages; the lock files and exact
pins enforce versions, but a pin change needs `Directory.Packages.props`,
both lock files and a regeneration together. `dotnet` must run with cwd
inside the checkout so `global.json` applies. Nix flake evaluation and the
macOS generator check were not run when this was introduced, because no Nix
or macOS host was available (#73).

## Windows monitor

**Context.** Windows needs the macOS monitor's core (#74): connection and
version-compatible health, live status and jobs, queue controls, the error
banner and an indicator equivalent to the Dock tile, under the
[freshness rules](model/MonitorFreshness.md). The user chose WPF; Windows x64
only.

**Decision.** `apps/tuna-monitor-windows` has three projects. The
`Tuna.Monitor.Core` library (`net10.0`) ports the Swift
`TunaMonitorCore`: `MonitorState`, `MonitorSession`, presentation, controls
and links, over an `IBrokerClient` seam with a `Grpc.Net.Client`
implementation that references `packages/tuna-contract-dotnet`. Its MSTest
suite mirrors the Swift tests, including replay, gaps, unrecognized
events, heartbeat timeout and stale presentation. The `Tuna.Monitor` WPF app
(`net10.0-windows`, `win-x64`, framework-dependent `TunaMonitor.exe`) only
renders that state. The session raises `Changed` on arbitrary threads and
the UI marshals to the dispatcher; job rows are kept by id and updated in
place, so the 1-second age refresh never replaces a button under the
pointer. The Dock tile's equivalent is drawn once and used in two places:
the notification-area icon (with a tooltip and a Show/Pause or
Resume/Exit menu) and the taskbar button, whose overlay carries the queued
count. Closing the window hides it to the notification area. Load averages
are optional on the wire and Windows reports none, so the status line omits
them rather than showing zeros. `tool/dev.dart` builds
`monitor-windows` with a locked-mode `dotnet publish` into
`build/monitor-windows/`, keeping the previous output on failure, and
tests the core library.

**Alternatives.** WinUI 3 needs the Windows App SDK runtime and packaging;
WinForms lacks WPF's layout. Sharing Swift code is not possible. Putting the
core in the WPF project would make its tests Windows-only.

**Limits.** Login start and supervision of the monitor are not implemented; `install all`
installs the published directory at `%LOCALAPPDATA%\Tuna\Monitor` with no
shortcut, and it and `uninstall all` refuse while `TunaMonitor.exe` runs,
since closing the window only hides it. The diagnostics endpoint is
macOS-only. The Windows selected-job sidebar resolves issue titles and
checkout branches and opens the checkout in Windows Terminal; see the
[shared sidebar contract](design/monitor/README.md#selected-job-sidebar).

## Shared-port contract

**Decision.** A Go `net/http` listener binds `127.0.0.1` and accepts HTTP/1.1
and cleartext HTTP/2. It routes gRPC to `grpc.Server.ServeHTTP` and REST to
explicit handlers sharing one broker interface. The requested port must be
1–65535 and an occupied port reports an error, not a replacement. Identity
checks use `tuna`, the advertised protocol range and liveness, not port discovery
or authentication. Service versions are informational. The
versioned SHA-256 submission encoding, POSIX-style
argv display, REST mappings, errors and CORS are specified in
[design sections 6 and 11.2](design.md#6-apis-port-and-local-access-risks).

**Evidence.** Fake-broker probes exercised Go gRPC and HTTP/1.1/HTTP/2 REST
on the same listener, runner/control streams, shared state and errors.
Native Swift gRPC uses the test-only `grpc-swift-nio-transport` 2.13.3
TransportServices product and was tested against that same broker. All
Swift direct/transitive packages are pinned in the flake and SwiftPM.
Native CORS/private-network preflights passed; a real browser check was
not run because browser access approval was denied.

**Limits.** `grpc.Server.ServeHTTP` is experimental; rerun compatibility
probes after upgrades. Only this Mac was exercised. Loopback, Host checks and
permissive CORS do not provide isolation or authentication.

## macOS monitor

**Context.** Phase 7c ([#18](https://github.com/boumenot/heavy-lock/issues/18))
implements the Swift monitor from
[design section 3](design.md#3-monitor-controls). The user selected the
confirmation rules (initially confirm every cancel and force-start; pause,
resume and reorder unconfirmed), no history deletion and distinct forced
jobs; the choices below were delegated. Worklog #129 later added independent,
process-only opt-outs for cancel and force-start after an affirmative
confirmation; restarting the monitor restores both prompts.

**Decision.** The monitor is a SwiftUI package,
`apps/tuna-monitor-macos` (`Tuna Monitor.app`, `com.boumenot.tuna-monitor`,
macOS 26+). A `TunaMonitorCore` library holds the broker client,
event projection, session loop, control policy and presentation, so they are
tested without UI; the executable is a thin view. It uses the generated
`TunaContract` clients over the grpc-swift-nio-transport TransportServices
HTTP/2 transport, pinned with the contract library's packages and checked by
the same flake evaluation. `tool/dev.dart` builds and tests it. The port is `--port`, then `TUNA_MONITOR_PORT`,
then 49783; there is no port discovery.

On each (re)connect the monitor checks `Health` for a compatible
`tuna` service before watching, so replayed events are never shown
as live. It resumes after the last applied sequence; a non-contiguous
sequence or `EVENTS_EXPIRED` discards the cursor and rebuilds from a
snapshot with a notice. A heartbeat timeout of max(15 s, 3 × the advertised
interval) marks the broker unavailable. When not live it keeps the last
known state, dimmed and labelled with its age, and refuses controls; a
pending confirmation is re-checked for liveness before sending. Recent
history loads at most 500 jobs by `(finished_at, job_id)` on each snapshot,
then reconciles the atomic page sequence with ordered events. It refills
after a displayed deletion and reports failed or still-catching-up loads as
not current. Since #234 the selected window defaults to 50, with 50, 100 and
500 available, because 20 and 25 were nearly the same and 50 was a low
maximum. Both monitors load the broker's largest page, 500, so every choice
is filled when history allows. The monitors lift the 4 MiB gRPC receive
limit so a 500-job page of long commands still loads. A 500-job window costs more: the Windows rows
are not virtualized and are rebuilt when the visible set changes, and the
outcome ribbon draws a 22 px cell per job, about 12,500 px at 500. That cost
is accepted and will be measured before it is optimized. Its outcome ribbon,
statistics and collapsed worklog matrix describe the full window; outcome
and worklog filters affect only the list. The inspector follows row
selection on the right. Elapsed statistics exclude missing root wall-clock
measurements, disclose coverage and are not CPU measurements. The
[approved reference](design/monitor/recently-finished/) records the
cross-platform design. Running/queued counts and
occupancy are derived from the event-maintained queue and active jobs,
because the broker emits `status_changed` only for some transitions (not
reservations or starts); capacity, pause and resource figures come from the
last status. A queued job heavier than capacity gets a persistent warning
from either its blocked reason or weight versus capacity.

After the user's UI review, the Dock tile shows the longest-running
job's worklog (`#N`, `#?` unattributed, `—` idle) and `+N` other running
jobs in a state-coloured ring, with the queued count as a badge while live.
A bordered tile adds a queue stop light, since #32 driven by the broker's
explicit `QueueState` (see "Explicit queue mode and state"): green for
idle or running, amber for blocked, recovering or error, red for paused, and
dark when unknown or not live, so stale state never looks like running.
Sections are Running, Queued and Recently finished; each available row action
has its own labelled icon button with a 1-second default tooltip delay;
paths under home display as `~`. A worklog
links to its issue via `gh issue view --repo [HOST/]OWNER/NAME` from the
job's recorded attribution, keeping the recorded `worklog_url` as the link
if `gh` fails, cached per key; jobs recorded without a repository look the
issue up in the job's cwd on macOS. The selected-job sidebar uses the branch
as its checkout link and opens the git top-level directory (or cwd
outside git) in the native Terminal. It no longer links to the agent
session. See the [shared sidebar contract](design/monitor/README.md#selected-job-sidebar).

**Alternatives.** Polling REST would lose
resumable events. Trusting `BrokerStatus` counts alone showed stale counts in
a live smoke test.

**Limits.** Cancellation of a single running root is covered against a real
broker; process-tree cancellation, recovery after broker restart and the
full job lifecycle are not verified end to end until recovery (#15) lands;
a smoke test showed a runner orphaned by a broker restart staying in
"waiting for admission" and ignoring SIGTERM/SIGINT until the broker
returned. The API is unauthenticated loopback, exposing commands and
history to any local process. A manual UI review by the user is required.
Only this Mac (macOS 26.7.3/arm64, Xcode 27.2, Swift 6.4.2) was exercised.

## Explicit queue mode and state

**Decision.** The user asked for "an explicit state instead of a boolean"
(#32). `BrokerStatus` gains a durable `QueueMode` (`ENABLED`, `PAUSED`) and
a derived operational `QueueState` (`IDLE`, `RUNNING`, `BLOCKED`, `PAUSED`,
`RECOVERING`, `ERROR`, `UNKNOWN`/unspecified); `Queue` carries the same
state. `head_blocked_reason` stays as the head's diagnostic. The monitor
requires it.

- **Precedence.** `ERROR > RECOVERING > PAUSED > BLOCKED > RUNNING > IDLE`,
  so the most actionable broker-wide condition wins and a pause stays
  visible during recovery through `queue_mode`.
- **Blocked.** `BLOCKED` means queued work exists and the normal-admission
  decision admits nothing now, including bounded backfill, even while other
  jobs run. A blocked head with an admissible follower is `RUNNING`. This
  deliberately turns the Dock light amber for a stalled queue, which the
  earlier monitor did not show, because the worklog's manual check lists
  "blocked" as a distinct case.
- **Compatibility.** The deprecated `paused` field (3) is still set from
  the mode. Events from before the upgrade replay with
  unspecified mode and state; the monitor shows unknown until a fresh event
  or snapshot arrives.
- **Storage.** Schema version 2 stores `broker_state.queue_mode` text instead of
  the `paused` integer. The first migration framework
  (`apps/tuna/storage/migrate.go`) upgrades one version per step in one
  immediate transaction and commits only when every object's SQL matches
  `schema.sql` exactly. Migration is one-way; a broker refuses a database
  with a newer schema version.
- **Degraded status.** With durable storage failed, `GetStatus` still
  answers with `ERROR`, unspecified mode, `storage_unavailable` and the
  configured capacity instead of failing, so clients can show why
  admissions stopped. `WatchEvents` ends open streams with `UNAVAILABLE`
  once storage fails, because a failed write publishes no event and
  heartbeats alone would leave watchers showing stale live state. The
  monitor then reconnects, shows an error banner from the health
  `storage_detail` and does not watch events until storage recovers.
- **CLI.** `tuna status` prints `Mode: …; state: …` instead of `paused:`;
  `tuna queue` prints the state. JSON and REST output both fields.

**Alternatives.** Keeping the boolean and deriving state in each client
would duplicate scheduling policy and could not tell blocked from running.
A single enum that merged mode and state would lose a pause during recovery
or storage failure. The TLA+ model keeps its boolean `paused` abstraction,
which is equivalent to the mode.

## Monitor curl diagnostics

**Decision.** The user asked for "an HTTP endpoint into the swift app or
something else to better facilitate testing" and "curl support so
integration testing can be done". The monitor serves `GET /diagnostics`
as JSON on `127.0.0.1:N` only when `--diagnostics-port N` or
`TUNA_MONITOR_DIAGNOSTICS_PORT` is given. It is a hand-written HTTP/1.1
responder over Network.framework, adding no dependency.

- **Same source as the UI.** The header and Dock fields come from the
  session's `MonitorState` through the `Presentation` functions the window
  and Dock use; `dock.shown` and the badge are read back from the installed
  Dock tile view and `NSDockTile`, so a Dock that stopped updating shows as
  `matchesExpected: false` instead of a second broker query that would
  always agree. It reports presentation state, not rendered pixels.
- **Queue-mode freshness.** `queue.mode` is `unknown` for an unspecified or
  unrecognized mode, or when the monitor is not live. A retained mode is
  reported separately as `queue.lastKnownMode` while not live, so it cannot
  be mistaken for the current broker mode after a storage or connection
  failure.
- **Identity.** Pid, bundle path, start time, the broker address and the
  broker's `Health` version and start time distinguish monitor and broker
  instances.
- **Exposure.** Loopback only, read-only, no job commands, arguments, cwds
  or history, `Cache-Control: no-store`, no CORS, and a `Host` check against
  DNS rebinding. An explicit port is required (no port 0), so a test knows
  where to connect; an invalid or busy port is shown in the window and on
  stderr and the monitor continues without the endpoint.

**Alternatives.** Querying the broker with `curl` or `tuna status` cannot
show what the monitor presents. Accessibility or screenshot automation was
unreliable (black frames, `escape unavailable`) and slower. A file dump
would need polling and cleanup and is harder to tie to one instance.

## Windows process identity and termination

**Status.** The user approved the Windows x64 design and its policy
consequences on 2026-11-28 UTC in
[#68](https://github.com/boumenot/tuna/issues/68). This is design approval
only, not authorization to implement
[#69](https://github.com/boumenot/tuna/issues/69). Existing strict safety
rules remain unchanged; native API checks in the design remain required.

**Decision.** Identity stays PID plus start time (the `GetProcessTimes`
creation time), checked against boot time and the user SID. Exit is proven
only by an absent PID, a different creation time or a signalled process
handle; access denied fails closed. Termination opens, checks and terminates
through one handle. The runner starts the root atomically inside an unnamed
kill-on-close job object without breakaway and holds the job handle until it
exits; the broker duplicates that handle from the verified runner, so jobs
survive broker crashes and members die once no handle holder remains.
Release additionally requires an acquired job to be empty. Children share
the runner's console; outcomes are exit codes only, and cancellation
terminates with code 137. See [design](design.md) section 3 and the
[model](model/README.md#windows-process-identity-and-termination).

**Approved consequences.** Contained descendants terminate on cancellation,
takeover, or runner death without a broker handle. Persistent build servers
terminate and tools requiring breakaway are unsupported. Cancellation uses
code 137. Processes launched outside the job through services, COM, WMI,
Task Scheduler or UAC remain outside containment.

**Alternatives.** Named jobs, assigning after start, a broker-only job
handle, no kill-on-close, PID reopening, unchecked termination, putting the
runner in the job and allowing breakaway; each is rejected in the design,
most with a TLC counterexample.

**Implementation refinement (#69).** The user approved Windows-only gRPC
job-handle metadata on lifecycle and watch/reconnect calls. The broker first
checks the stored runner incarnation, creation time, boot and user SID, then
duplicates the unnamed handle. It verifies the duplicate's job type,
kill-on-close/no-breakaway limits and the root's membership (and the runner's
non-membership). Invalid handles are discarded; a live runner without a
validated handle fails closed. Acquired handles remain held until tracked
exit proof and empty-job accounting permit release. The root is atomically
assigned through `PROC_THREAD_ATTRIBUTE_JOB_LIST` and held suspended until
the start report is acknowledged. No wire schema or durable schema changes.

## Linux process identity and termination

**Status.** Selected in [#102](https://github.com/boumenot/tuna/issues/102)
for the Ubuntu 26.04 LTS x64 port
([#96](https://github.com/boumenot/tuna/issues/96)); its runtime mechanisms
are implemented in [#103](https://github.com/boumenot/tuna/issues/103) and
enabled together with the Ubuntu CI runtime gates (#101). Existing strict
safety rules are unchanged.

**Proposal.** Identity stays PID plus start time; the start time is a
shared per-boot anchor plus `/proc/<pid>/stat` start ticks, the anchor being
`btime` recorded atomically once per `boot_id` so that clock steps cannot
change a recorded identity. An identity is recorded only once certified:
after reading its start key through a pidfd, the recorder confirms that the
process still held its PID in a later `CLOCK_BOOTTIME` tick, so a same-tick
PID reuser can never match it. This adds at most 10 ms and needs no new
field. Every check binds a pidfd before reading
`/proc`, and every signal goes through that pidfd; errors, hidden entries
and namespace mismatches fail closed. The runner starts the root with
`CLONE_INTO_CGROUP` inside a job leaf of a delegated cgroup v2 scope (nested
jobs stay inside the enclosing job cgroup), is never a member itself, and is
a child subreaper. The cgroup path and id are recorded durably; the broker
verifies them before `cgroup.kill`, and release additionally requires an
unpopulated or removed cgroup. Without delegation, jobs run uncontained
under the macOS best-effort policy. Kernel floor 5.14. See
[design](design.md) section 3 and the
[model](model/README.md#linux-process-identity-and-termination).

**Approved effects.** Contained descendants (including persistent build
servers) die on cancellation and takeover. With no kill-on-close they
survive runner death until broker takeover. Members can leave the delegated
subtree deliberately, and work started through other service managers is
not contained. Undelegated environments run uncontained with an explicit
warning and best-effort cleanup rather than refusing jobs. The durable
reference is the nullable `reservations.containment_ref` (no protobuf
change), and the scope is requested through
`busctl --user`, so no D-Bus Go dependency or `vendorHash` change is needed.

**Alternatives.** Kill by PID after a `/proc` check, unchecked signals,
recording uncertified start keys (a same-tick PID reuser matches), placing
the root after start, runner in the job cgroup, unverified cgroup
path, releasing without the cgroup, `btime`-per-read start keys and
treating errors as exit, each with a TLC counterexample; pidfs inode
identity (a contract and schema change, kernel 6.9+); process groups,
`PR_SET_PDEATHSIG`, ptrace and writing into non-delegated systemd cgroups.

## Windows broker platform resources and state

**Decision (#70).** Resolve Local AppData through the account's known-folder
API, not environment variables. Use a stable, non-inheritable `broker.lock`
handle and an exclusive non-blocking `LockFileEx` byte lock; never unlink it.
New broker directories have a protected inheritable DACL for the owning SID
and LocalSystem only. Existing DACLs may also grant local administrators
(the Windows equivalent of privileged root access); ordinary other principals
are rejected. Existing directories/files are inspected and rejected
when ownership, DACL or reparse checks fail; no existing ACL is silently
rewritten. SQLite file URIs normalize Windows separators while retaining WAL,
foreign keys and synchronous FULL. Darwin alone keeps fullfsync.

Identity-bound process CPU/working-set
samples feed the existing historical aggregate and retain its incompleteness
warnings. `RtlGetVersion` provides native OS version attribution.
Console interrupt/close events use Go's interrupt/SIGTERM mappings;
Windows service-manager supervision is decided below.

**Load averages (#226).** Replace interval CPU utilization in broker status
and admission with normalized one-minute estimated load. PDH's English
`Processor Information(_Total)\% Processor Time` is the
[machine-wide aggregate across processor groups](https://www.zabbix.com/documentation/current/en/manual/appendix/items/system_cpu_util);
pair it with
`GetActiveProcessorCount(ALL_PROCESSOR_GROUPS)` for both the busy CPU
estimate and normalization. `GetSystemTimes` and Go's `runtime.NumCPU`
can describe only one group, so neither supplies inputs to this estimate.
The separate PDH `System\Processor Queue Length` counter contributes zero
if unavailable; a CPU counter failure instead makes load unavailable. The
first valid reading seeds all three windows; subsequent observations use
`exp(-elapsed/window)` as the weight on the previous average. The result is
an approximation, not a native Unix load measure. PDH queries live only
for the broker's sampling loop. Resource sharing still uses fresh native
available physical memory; historical host utilization is unchanged.
Existing optional protobuf fields carry the raw averages, processor count,
and normalized load with no wire change.

## Windows broker supervision

**Delegated decision (#72).** The user asked for an appropriate per-user
supervisor to be chosen ("implement the ones that can start in parallel").
`dart tool/dev.dart install all` registers one per-user Task Scheduler task,
`com.github.boumenot.tuna-<account SID>` in the root folder, that runs
`%LOCALAPPDATA%\Tuna\bin\tuna.exe supervise --log
"%LOCALAPPDATA%\Tuna\service.log" --port 49783` with the user's
least-privileged interactive token, only while that user is logged on. A logon
trigger starts it. An independent time trigger begins within a minute of
registration and repeats indefinitely with `IgnoreNew`, so a running
supervisor is left alone and a dead one restarts even before the next logon.
The logon trigger alone did not repeat after a manually started installation
task was killed.
The execution limit is disabled (Task Scheduler's default stops tasks after
72 hours) and battery and idle conditions are off.

`tuna supervise` is the Windows counterpart of launchd `KeepAlive`: it runs
`tuna service` from the same executable, appends its output to the log,
restarts it after any exit no sooner than 30 seconds after the previous start
(launchd's `ThrottleInterval`), never selects another port, and rotates the
log to `service.log.1` above 8 MiB between broker runs. It joins an unnamed
kill-on-close job before starting the broker and fails closed (exit 70) if it
cannot, so stopping the task, which terminates the supervisor, also
terminates the broker. That hard stop is equivalent to a broker crash, which
the #69/#70 design already makes survivable for running jobs (runners keep
their job handles; SQLite synchronous FULL). Readiness remains the log's
`ready on 127.0.0.1:PORT` line.

The installer also adds `%LOCALAPPDATA%\Tuna\bin` to the user `PATH`
(preserving the raw registry value and its kind) and broadcasts the change.
It inspects the task and every `tuna.exe` before changing anything: it stops
only the supervisor started from the installed executable and the
`tuna service` child it started, and refuses any other `tuna.exe` (runners
holding queued or running jobs, manual brokers) and a task that runs anything
else. Upgrade therefore refuses while jobs run, matching macOS. The task is
disabled before it is stopped so its repetition cannot relaunch the old
executable mid-replacement; on a failed staging or replacement it is returned
to its previous enabled and running state, and an existing task's
definition is preserved. `dart tool/dev.dart uninstall all` stops and removes
the task, the `PATH` entry and `tuna.exe`, keeping state, logs and the lock.

**Consequences.** The broker is available at logon without a terminal, and
broker crashes restart invisibly. Starting the supervisor opens a console
window briefly before it detaches. The broker stops at logoff, so it is not
available to SSH-only or other non-interactive sessions without a logged-on
user. The broker continues to fail clearly when the port or lock is taken;
the supervisor keeps retrying every 30 seconds. An authorized real-user check
covered crash restart, same-build upgrade and uninstall/reinstall; actual
logon startup and console appearance remain unverified. See
[supervision](supervision.md#manual-windows-check).

**Alternatives.** A `Run` registry key gives no restart and a visible
console. A Windows service (per-user or SCM) needs administrator rights,
runs in session 0 or needs a stored password. An S4U or password task needs
a batch-logon right or a stored credential. Task Scheduler's own
restart-on-failure setting is not documented to restart a program that exits
after starting, and captures no output. `conhost --headless`, `wscript` shims and a separate GUI-subsystem
supervisor binary are undocumented, deprecated or an extra artifact.

## Linux broker supervision

**Decision (#104), enabled with the Linux runner and broker (#101/#103).**
`tool/lib/linux_supervision.dart` renders and manages one systemd user unit,
`com.github.boumenot.tuna.service` in `~/.config/systemd/user`, running
`"<exe>" service --port 49783` with `Type=exec`, `Restart=always`,
`RestartSec=30` and `StartLimitIntervalSec=0` (the launchd `KeepAlive` and
`ThrottleInterval` counterparts, so no `tuna supervise` is needed),
`TimeoutStopSec=30`, `UMask=0077` and output appended to the service log.
`WantedBy=default.target` starts it with the user manager, like macOS GUI
login and Windows logon; lingering is not enabled because that changes
machine/user policy. `~/.local/bin` is already on Ubuntu's login `PATH`, so
no `PATH` editing is planned.

Cgroup and process settings follow the merged #102 design and the user's
Linux policies (contained descendants, build servers included, die on
cancellation or broker takeover and may survive runner death until takeover;
without delegation jobs run uncontained with a warning and best-effort
cleanup). Runners obtain their own delegated transient scopes and create job
leaves there; the broker only opens, verifies, `cgroup.kill`s, reads and
removes those leaves, which the user owns. So the broker's unit sets no
`Delegate`, which would delegate only its own cgroup. It keeps the default
control-group `KillMode`: its cgroup holds only the broker and short-lived
helpers (`ls`, `sysctl`), so stopping or restarting it never reaches runners or
jobs, which survive broker restarts as on macOS and Windows. The design
requires one PID, cgroup and time namespace and an unhidden `/proc`, plus a
writable lock and per-boot anchor in the account directory, so the unit
must never set namespacing or filesystem sandboxing (`PrivatePIDs`,
`PrivateUsers`, `ProtectProc`, `ProcSubset`, `ProtectControlGroups`,
`ProtectHome` and similar, listed in `linuxForbiddenUnitDirectives`);
existing unit files that set those directives and drop-ins that could add
them are refused before changing the service.

Expected consequence (a native-hardware check in #114): without lingering, the
user manager stops once the user's last session ends, stopping the broker
and, as units of that manager, runners' transient scopes, so contained jobs
end with the session instead of through Tuna's takeover.

Inspection mirrors Windows: it refuses a user manager whose unit path lacks
`~/.config/systemd/user`, a masked, foreign-fragment or drop-in-modified
unit, a unit with an enablement state other than `enabled` or `disabled`, an
`ExecStart` other than the installed `<exe> service`, and any same-user `tuna`
process other than the unit's main PID (runners and manual brokers), so
upgrades refuse while jobs run. An existing unit is preserved;
a missing one is written atomically, reloaded, enabled and started, and
readiness is the log's `ready on 127.0.0.1:PORT` line. On failure the
previous enabled and active state is restored when rollback is safe. systemd
does not unescape `$$` in the executable path, so paths containing `$`,
quotes, backslashes or control characters are refused; `%` is escaped as
`%%`.

On Linux `check all` builds `tuna` with
`GOOS=linux GOARCH=amd64`, requires an owner-executable little-endian ELF64
x86-64 file and records `sha256sum` checksums; the monitor stays deferred.
`install all` inspects the unit and processes under the installer lock,
stops only the supervised broker, swaps `~/.local/bin/tuna` with rollback,
then activates the unit with its log at `~/.local/state/tuna/service.log`
(#108's account data directory). If activation fails, it stops the attempted
unit, restores the prior unit and runner, and restarts the previous broker.
If stopping or restoring fails, it retains recovery artifacts for inspection
instead of replacing a possibly running executable. `uninstall all` stops and
disables the unit, removes the unit file and runner, reloads the user manager,
and on failure restores the files and the previous enabled and running state;
broker data, logs and the lock are kept.

**Prerequisites and remaining acceptance.** `linux` is in `TunaApp.hosts`
on the same head that lifts #103's runner and broker host gates (PR #110)
and replaces the Ubuntu CI refusal checks with runtime gates. #103 verified
that a separate broker unit with no `Delegate` and the default `KillMode`
could `cgroup.kill` a job leaf in a runner's scope during a fork storm.
Release-archive installation was rehearsed under #96 on a disposable WSL
user, and hosted CI installs every packaged archive as a disposable account;
native-hardware SSH and desktop-session checks are tracked in #114 and do not
block a Linux release.

## Releases

**User decisions (#65).** The first public release targets macOS 26+ on Apple
Silicon and Windows 10/11 x64; Linux (Ubuntu 26.04 LTS x64) was deferred to
[#96](https://github.com/boumenot/tuna/issues/96) and joins the releases
after `v1.0.0-rc.1`. Archives are tar.gz on macOS and Linux and ZIP on
Windows; macOS and Windows include their native monitor, and
the only consumer skill is `tuna`. Integrity comes from `SHA256SUMS`, an
OIDC-backed GitHub build-provenance attestation and an SPDX SBOM per
archive, not from developer-identity code signing. A tag stages a complete
draft for review; the user publishes it, first as a prerelease.

**Delegated choices.**

- Release assets are packaged from exactly the artifacts that `check all`
  validated (its receipt and checksums), never a separate build, by
  `dart tool/dev.dart package release`. Every CI run packages, so a broken
  release path shows up before a tag.
- The archive's installer is `tool/release_install.dart` compiled with
  `dart compile exe` and ad-hoc signed on macOS. It reuses `install all` and
  `uninstall all` with the extracted directory as the artifact root, so a
  release install has the same receipt, signature, atomic replacement and
  Windows supervision safeguards as a checkout install, and needs no Dart SDK.
  The Windows ZIP includes the complete framework-dependent WPF publish
  directory; the .NET 10 Desktop Runtime is an external prerequisite.
- Archives, SBOMs and the skill tar are deterministic writers in
  `tool/lib/archive.dart` (fixed order, modes, owners and timestamps; SBOM
  time is the commit time), using only the Dart SDK.
- Third-party notices are assembled from the license files of the Go modules
  linked into `tuna` (from `go version -m`), the monitor's pinned SwiftPM
  checkouts or the Windows monitor's runtime NuGet packages, and the Go and
  Dart SDK licenses committed in `tool/release/` (the Nix SDKs ship none).
  NuGet packages come from the published `TunaMonitor.deps.json`, located
  via locked restore's `project.assets.json`, excluding build/test packages.
  Cache license/notice files are included verbatim. gRPC 2.85.0 and Protobuf
  3.36.2 omit license text, so their upstream licenses are committed here
  and guarded by their nuspec repository revisions; changed revisions
  without reviewed text fail packaging.
- Staging uses a two-title protocol (incomplete staging title, then `v<V>`
  after verifying GitHub's asset digests) model checked in
  [ReleasePublication](model/README.md#release-publication). The publishing
  job runs on Ubuntu with the only write, OIDC and attestation permissions;
  build jobs are read-only and use no caches.
- [#186](https://github.com/boumenot/tuna/issues/186): the pushed tag is
  the only release-version input. A read-only workflow job validates it
  before starting the platform jobs; a manual rehearsal takes a synthetic
  tag and never stages. Untagged builds default to `0.0.0-dev`, and
  development versions cannot publish. The orchestrator passes the selected
  version into the Go linker, the Swift contract's C compilation and macOS
  bundle metadata, .NET assembly metadata, and the Dart installer
  compilation without editing tracked sources. Before packaging, it checks
  the staged binaries and monitor metadata against that version. Archive
  and asset names and `BUILD-INFO.json` use the same value. This removes a
  release-only source bump and keeps the informational version separate
  from protocol compatibility and storage schema.
- Informational versions use `<version>+<commit>` (and `.dirty` when the
  build starts with an edited or untracked checkout). The 12 lowercase hex
  digits are a fixed, compact diagnostic identifier, not proof of source
  identity. `BUILD-INFO.json` and `TunaCommit` in the macOS plist retain the
  full Git commit; GitHub provenance still verifies that full digest.
  Tags, archive and asset names, `CFBundleShortVersionString`, and the .NET
  project version omit metadata. Builds without Git identity outside the
  checkout orchestrator report `+unknown`; release packaging never accepts
  it or `.dirty`.

**Consequences.** Downloads are not notarized; Gatekeeper quarantines
browser downloads, so the docs prefer `gh release download`. On Windows the
installed logon task always uses port 49783, which can fall in a reserved
excluded port range; changing the default is a contract decision left open.
Tag rulesets and immutable releases are recommended repository settings,
not applied here. The WPF monitor still needs real-hardware validation;
hosted Windows Server CI is not validation of Windows 10 or 11.

**Linux archive (2026-11-29, released 2026-12-08, #96).** `package release`
on Linux builds the `linux-x64` archive. It began as a rehearsal outside the
asset set; after `v1.0.0-rc.1` shipped, `linux-x64` joined
`releasePlatforms`, so the next tag requires the Linux archive and SBOM, the
three platforms' skill tars must match, and the Release workflow's
`ubuntu-26.04` job builds it with the CI gates. `v1.0.0-rc.1` has no Linux
assets. Instead
of macOS's `otool` check, packaging parses each ELF executable and requires
the interpreter `/lib64/ld-linux-x86-64.so.2` and no `/nix/store` path in
`DT_NEEDED`, `DT_RPATH` or `DT_RUNPATH`. The Nix Dart runtime fails this
(Nix glibc interpreter, Nix icu4c/zlib RUNPATH) while the upstream SDK
passes, so Linux packaging uses the upstream Dart SDK archive pinned with its
SHA-256 in `tool/linux-toolchain.json`, which flake evaluation checks against
the locked Nix Dart version, like the Windows mirror. Hosted Ubuntu CI
installs it with `tool/setup-linux-dart.sh` and packages the archive on
every run, then `tool/ci-linux-archive.sh` installs it as a new account
(linger only during the run, `env -i` with a `PATH` of the system tools
minus the image's Go, refusing Nix, Go or Dart on it) and checks the unit,
status, `TUNA_JOB_ID`, nesting, exit propagation, reinstall, unit restart
and uninstall. The hosted image gives `/home` default ACLs, which override
the umask in new homes, so the step clears them as a clean Ubuntu home
would have and checks that `umask 077` yields 0700; the broker refuses
ACL-bearing or group-accessible state directories. The user
decided (2026-11-29) that native Ubuntu hardware acceptance does not block a
Linux release: hosted CI and a disposable-user archive install are the
acceptance evidence, and native-only gaps are tracked in #114. As on macOS,
the Linux binaries are not signed; provenance comes from the attestation.
