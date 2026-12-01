# Tuna

Machine-wide admission for expensive development commands. One per-user
broker (`tuna service`) queues and admits heavy work from every repository
and agent session on the machine, so builds, full test suites and emulators do
not overwhelm it. The `tuna` runner submits a command, waits for admission
and runs it; `Tuna Monitor.app` shows the queue and controls it.

The target is Apple Silicon macOS 26+, exercised on macOS 26.7.3/arm64 with
Xcode 27.2 (Swift 6.4.2), Go 1.27.3 and `protoc` 36.2. Repository development
uses the [Nix dev shell](#development-with-nix). A
[Windows x64 development toolchain](#windows-x64-development) and native
runner/broker adapters are available. Windows commands use unnamed
kill-on-close jobs, identity-bound termination and native 32-bit exit codes.
Windows broker supervision uses a per-user Task Scheduler logon task
([supervision](docs/supervision.md#windows)); `install all` also installs the
[Windows monitor](#windows-monitor). Real-user
installation and restart checks have run; logon startup and console
appearance still require their recorded platform gates.

## Repository layout

```text
apps/
  tuna/                 Go runner, control CLI and broker (`tuna service`)
  tuna-monitor-macos/   SwiftUI monitor and controls (Tuna Monitor.app)
  tuna-monitor-windows/ WPF monitor and controls (TunaMonitor.exe)
packages/
  tuna-contract-swift/  Generated Swift bindings for the contract (library)
  tuna-contract-dotnet/ Generated .NET (C#) bindings for the contract (library)
tool/                   Build/test orchestration and generators; not shipped
build/                  Outputs: build/tuna/, build/tuna-monitor-macos/, build/monitor-windows/
docs/                   Contract, schema, design, decisions, lifecycle, models
skills/                 Portable consumer skills
```

## Build

Builds use the pinned [Nix dev shell](#development-with-nix) on macOS, or
the [native Windows toolchain](#windows-x64-development), and a small
SDK-only Dart orchestrator, `tool/dev.dart`, with explicit application targets:

| Command | Effect |
|---|---|
| `dart tool/dev.dart list` | Applications and whether this host supports them |
| `dart tool/dev.dart build <app\|all>` | Compile into `build/<app>/`; runs no tests |
| `dart tool/dev.dart test <app\|all>` | Run the application's tests; builds nothing |
| `dart tool/dev.dart check <app\|all>` | Build, then test; reports every failure |
| `dart tool/dev.dart install all` | Install the unchanged, validated app set; builds/tests nothing. On Windows also (re)starts the supervised broker |
| `dart tool/dev.dart uninstall all` | Remove installed apps and an unloaded macOS launch agent; on Windows also stops and removes the broker logon task and user `PATH` entry; keeps data |
| `dart tool/dev.dart package skill` | Write the [Tuna skill release asset](#skill-release-asset) |
| `dart tool/dev.dart package release` | Package this platform's [release assets](#releases) from the unchanged `check all` artifacts of a clean commit |
| `dart tool/dev.dart release verify-tag\|stage ...` | Release workflow steps; see [Releases](#releases) |

`all` means the applications implemented for this host. Unknown targets exit
64; host-unsupported targets (including an empty `all`) exit 69. Aggregate
commands report skipped unsupported/unimplemented targets. A failed build
keeps the previous artifact.

| App | Build output |
|---|---|
| `tuna` | `build/tuna/tuna`, `tuna-test-broker` (integration tests only); both use `.exe` on Windows |
| `tuna-contract-swift` | SwiftPM `.build/` only (library) |
| `tuna-contract-dotnet` | MSBuild `bin/`/`obj/` under `packages/tuna-contract-dotnet` only (library; macOS and Windows) |
| `tuna-monitor-macos` | `build/tuna-monitor-macos/Tuna Monitor.app` |
| `monitor-windows` | `build/monitor-windows/TunaMonitor.exe` (Windows only) |

The orchestrator does not take part in admission itself. Run builds and test
suites through the shared broker:

```bash
"$HOME/.local/bin/tuna" --port 49783 -- nix develop -c dart tool/dev.dart check all
```

On Windows PowerShell, once a compatible shared broker is available:

```powershell
& "$env:LOCALAPPDATA\Tuna\bin\tuna.exe" --port 49783 -- dart .\tool\dev.dart check all
```

## Install and supervision

The two user-facing operations on the current Apple Silicon macOS host are
the brokered `check all` command above (build and test the Go, contract and
monitor targets) and:

```bash
nix develop -c dart tool/dev.dart install all
```

`install all` installs `build/tuna/tuna` as the regular executable
`~/.local/bin/tuna` and the signed monitor bundle under
`~/Applications/Tuna Monitor.app`. It never installs the contract libraries or
the test-only broker. No compilation, manual bundle copying or per-app
installation is needed. Prerequisites are the pinned Nix dev shell, system
Xcode tools, an absolute normal account `$HOME`, writable destinations and
an unchanged app set from a successful `check all`. That check writes
`build/validated-apps.json` with the host and SHA-256 hashes of both apps;
any later build/test/check invalidates it. Missing, modified, wrong-host or
invalid artifacts require another brokered `check all`. The installer checks
native executable format/permissions, the plist and the app signature both
before and after copying to destination-local staging.

Installation is deliberate and requires separate deployment authorization.
Drain jobs, stop the broker's launchd agent with separate permission, and quit
the monitor before installing; keep both stopped until it finishes. The
installer refuses detected running `tuna`/`TunaMonitor` processes and never
kills them, starts/restarts a service, changes broker data or login settings.
It stages both apps before replacing either and rolls both back on replacement
failure. A crash/power loss or failed rollback can leave a partial swap:
destination-local `.tuna-install-*` directories retain `previous` artifacts
and the next installation refuses to proceed. Keep apps stopped and inspect/
restore the previous pair before retrying; never delete recovery directories
blindly. OS file locks serialize orchestrators in this checkout and installers
at this home; leave their `.dev.lock`/`.tuna-install.lock` files intact.

Legacy runner symlinks are deliberately refused rather than following them
and silently replacing a launchd executable elsewhere. Reconfiguring an older
agent/symlink requires separate authorization. After installation, explicitly
start the broker using `~/.local/bin/tuna`, verify readiness on its configured
port, then open `~/Applications/Tuna Monitor.app`. Both prerelease apps must
come from the same validated set. Follow the
[supervision and installation guide](docs/supervision.md), including
[migrating an earlier installation](docs/supervision.md#migrating-an-earlier-installation)
when replacing a broker built before the current contract.

`nix develop -c dart tool/dev.dart uninstall all` removes `~/.local/bin/tuna`,
`~/Applications/Tuna Monitor.app` and the `com.github.boumenot.tuna` launch
agent plist, skipping absent ones. Like installation it needs separate
authorization, and it never stops processes or unloads the agent: it refuses
while `tuna`/`TunaMonitor` runs or the agent is loaded, and refuses a symlink,
an agent not running `~/.local/bin/tuna service` or a bundle that is not
Tuna Monitor without removing anything. It keeps broker data, logs, the
singleton lock, `~/.local/bin/tuna.previous` and PATH; see
[uninstall](docs/supervision.md#upgrade-and-uninstall).

On Windows x64, `check all` selects `tuna`, the
`tuna-contract-dotnet` library and `monitor-windows`, and a separately
authorized `dart .\tool\dev.dart install all` installs its unchanged,
validated `tuna.exe` under `%LOCALAPPDATA%\Tuna\bin` and the published
monitor directory as `%LOCALAPPDATA%\Tuna\Monitor` (start
`%LOCALAPPDATA%\Tuna\Monitor\TunaMonitor.exe`). The installer verifies
both x64 executables and the checksum of every artifact file, stages both
apps before replacement and rolls both back on a swap failure. It refuses a
running `TunaMonitor.exe` and any `tuna.exe` other than its own supervised
broker. Exit the monitor from its notification-area menu first; closing
its window only hides it. After jobs drain, the installer stops the per-user
logon task, replaces both apps, registers the task if absent, adds `bin` to
the user `PATH`, starts the task and waits for broker readiness. It adds no
monitor shortcut or login start and does not install the test-only broker.
See [Windows supervision](docs/supervision.md#windows). A Windows install
must be validated through a compatible shared broker; first bootstrap still
requires explicit authorization.

With separate authorization, `dart .\tool\dev.dart uninstall all` removes the
Windows runner and verified monitor directory after jobs are drained and the
monitor exits. It refuses other `tuna.exe` processes, a logon task that does
not run the installed runner, failed process or task inspection, non-regular
destinations, a monitor directory without `TunaMonitor.exe` and
`Tuna.Monitor.Core.dll`, and leftover recovery directories. It disables and
stops the logon task, removes the apps and user `PATH` entry, and unregisters
the task last; if a removal step fails it restores the apps, `PATH` entry and
previous task state. It preserves broker data, logs, the singleton lock,
installer lock and any runner backup. Inspect recovery artifacts before
retrying; do not delete them blindly.

An unavailable or incompatible shared broker is a build/test blocker, not
permission to build unlocked. A first bootstrap or incompatible-version
cutover needs explicit coordinated authorization.

## Usage

```bash
tuna service [--port 49783] [--data-dir DIR] [--capacity N] [--backfill-limit K] \
  [--event-max-age 24h] \
  [--event-max-count 100000] [--launch-timeout 30s] \
  [--cancel-ack-timeout 5s] [--cancel-completion-timeout 30s]  # per-user broker; one per user
tuna supervise --log ABSOLUTE_PATH [service options]  # Windows: restart the broker after exit
tuna --port 49783 [--weight heavy|light|N] [--priority N] [--repository [HOST/]OWNER/NAME] \
  [--worklog N|[HOST/]OWNER/NAME#N] [--no-wait] [--retries 0-3] \
  -- <command> [arguments...]
```

`tuna service` takes the non-blocking per-user singleton lock
(`broker.lock`, never unlinked) in the OS account's data directory and opens
`broker.db` in the data directory (default
`~/Library/Application Support/tuna` on macOS, or the account-derived
Local AppData `Tuna` directory on Windows), then serves control gRPC,
unary REST and the runner service on one IPv4 loopback port using plaintext
HTTP/2 and HTTP/1.1. It logs `ready on 127.0.0.1:PORT` once
admission is open and stops cleanly on SIGINT/SIGTERM. A second broker exits
75 on the lock even with a different port or data directory (the design leaves
the exit code unspecified); a port conflict exits 70. A per-user launchd agent
on macOS, or a per-user logon task running `tuna supervise` on Windows, can
start and supervise it at login; see the [supervision and installation
guide](docs/supervision.md) for manual-check evidence and limitations.
`--capacity` accepts a positive 32-bit integer; absent it, capacity is
`min(processors/3, memoryGiB/4)` clamped to 2–8. `--backfill-limit` accepts a non-negative 32-bit
integer, defaults to 1, and 0 disables backfill. Both are fixed for a broker
run; changing either requires a restart. Existing reservations remain held
when capacity changes, and newly submitted weights above capacity are rejected.
The runner:

- accepts `--priority` as a signed 32-bit queue-admission priority; the
  default is 1337 and lower numbers go first. Equal priorities follow durable
  queue order. This does not change OS process priority or preempt work.
- requires an explicit `--port`, a running, ready broker, and a command
  after `--`; an unreachable, incompatible or recovering broker exits 69.
  There is no fallback and no implicit broker start.
- registers a stream with a fresh runner incarnation, waits in the queue
  (or, with `--no-wait`, exits 75 when not admitted), then durably claims
  the grant before it spawns the command once, without a shell. It seals
  no-future-launch and reports start, finish or launch failure. Cancellation
  remains responsive while a claim reply or finish report is delayed; the
  runner fences its local launch and ignores a late claim reply.
- sets `TUNA_JOB_ID` to the job ID in the command's environment. A nested
  `tuna` that sees a valid marker runs its command directly, without the
  broker; an invalid marker exits 64.
- exits with the command's status (128+N for signal N; 127 not found,
  126 not executable). Cancellation kills the command root with SIGKILL.
  SIGTERM/SIGHUP are forwarded to the command; SIGINT is left to the
  terminal's process group. A signal before launch exits 128+N and the
  command never starts.
- retries an eligible nonzero exit (not a signal, cancellation or
  force-start) only with `--retries`, immediately, linking each attempt to
  the previous job.
- treats any unconfirmed claim, finish or release as held: it never spawns
  after an ambiguous claim, never resubmits under a new key and never
  relaunches on recovery. A broker lost while the command runs does not
  stop the command; its exit status still propagates, and the reservation
  stays held until the broker verifies the exit. After a runner signal, the
  runner tries to deliver a finish report for at most one second, so a
  session stop is not held by an unreachable broker; an undelivered report
  likewise leaves the reservation held until the broker verifies the exit.

The queue uses strict priority without aging, so a stream of lower-numbered
jobs can starve higher-numbered ones. Use
`tuna priority --job UUID --priority N` to change a queued job's priority,
or `tuna reorder` to place it explicitly; reorder clamps the job's priority
to its new neighbours when
needed. Bounded backfill can admit an eligible follower past a capacity-blocked
head. Force-start remains an explicit exception to normal admission.

The configurable launch-investigation clock starts at reservation commit.
When it expires, an unresolved launch without a definite outcome, reported
root or no-launch proof is marked `UNKNOWN`; the reservation remains held.
Cancellation has separate acknowledgment and completion deadlines. These
monotonic clocks restart their full current interval once a restarted broker
is ready; downtime is not charged. A timeout is never proof of exit.

For release, the broker separately discovers stable descendants using Darwin
PID/start identities and persists them. A failed or unstable identity scan
holds the reservation; a missing process in a scan is not exit evidence.
Discovery is best effort, so a descendant missed before reparenting or a
broker crash can survive release. On cancellation the runner freezes its
root, stops the descendants it can enumerate, then kills the tree; if that
fails it reports `ReportCancelFailed`. After a recorded takeover the broker
freezes and kills the tracked root and descendants (never the runner) with
fingerprint-checked signals: each signal is sent only when the PID's start
time is unchanged, the start is in the current boot, the process is not a
zombie and its uids equal the broker's. This is best effort, not
identity-bound: between the last check and `kill` the process can exit and
its PID be reused, and no timing bound is claimed. A signal, mismatch or
skipped signal is never exit evidence. A reservation without sufficient exit or
no-launch evidence stays held, including a claimed job whose root is unknown.
Process-observation failures are logged without replacing a reported native
outcome. The reported unreconciled count includes every unreleased reservation
from an earlier broker run and current reservations with outcome, cancellation
or takeover evidence.
Service identity, REST/CORS and submission equivalence are specified in the
[design](docs/design.md#6-apis-port-and-local-access-risks).
Both APIs are unauthenticated; any local process, and potentially any web
page permitted by the browser, can access exposed data and controls.

For resource history, the broker samples the observed process tree every five
seconds, checkpoints summaries at most once per minute during a run, and
stores the final summary with the outcome. Root runtime uses the runner's
monotonic exit observation and is unknown if that observation fails. CPU
includes the root's final wait counter when available; peak CPU uses 100% per
logical core, and peak memory is the largest sampled sum of process RSS.
Missing measurements remain unknown. Summaries are always partial or
unavailable: short-lived or reparented children and spikes can be missed,
summed RSS can double-count shared pages, and total tree CPU can be incomplete
or double-counted. A restart marks potentially lost samples partial. These
historical measurements never control admission or release.

The runner records the job's repository, branch and commit from the working
directory's git checkout: `HEAD`, the current branch (absent when detached)
and the host and `OWNER/NAME` of the branch's upstream remote, else
`origin`, when its URL is an `https`, `ssh` or `user@host:` GitHub-style
URL. The host is stored as `extra["repository_host"]`. Anything git cannot
report, within a 2-second limit, stays unknown. `--repository` names
another repository; the checkout's branch and commit are then kept only
when it is the same repository. `--worklog N` belongs to the job's
repository and is stored qualified as `OWNER/NAME#N` when that is known;
`--worklog [HOST/]OWNER/NAME#N` names its repository explicitly. With a
known host, `extra["worklog_url"]` records the issue URL. A runner started
by a Copilot agent records `COPILOT_AGENT_SESSION_ID` as `agent_session`
and `AI_AGENT` as `extra["ai_agent"]`. The client reports its OS from the
Go platform and, on macOS, its version from `kern.osproductversion`
(`ClientInfo.os_version`). gRPC clients may supply any of these fields,
plus purpose, target, configuration and validated extra metadata.
`tuna job --job ID` prints the recorded repository, branch, commit,
worklog and its URL, agent session and its app link, and client.

On macOS 26.7.3/arm64 (Apple A18 Pro), a locked benchmark on 2026-11-26
observed about 507 system processes and measured 7.89–8.56 ms wall time and
about 1.13 MB of Go allocations per snapshot (three runs of 30 snapshots).
This includes launching `ps`, but not the child's CPU/allocations, per-job
aggregation or checkpoint writes; cost can grow with the process table.
Reproduce with:

```bash
"$HOME/.local/bin/tuna" --port 49783 -- nix develop -c go -C apps/tuna test ./jobmetrics -run '^$' \
  -bench '^BenchmarkDarwinSnapshot$' -benchtime=30x -benchmem -count=3
```

The control domain uses the same scheduler and SQLite store as the runner,
not a REST-specific queue. The service default is port 49783; a bind conflict
is an error, never an automatic port change. It binds `127.0.0.1` only.
Host/HTTP authority checks accept that loopback listener or `localhost`;
these checks, loopback binding, CORS and private storage are **not
authentication**. Other local users/processes can read commands, arguments,
attribution and retained history, submit jobs through gRPC once runner RPCs
are served, and invoke
destructive controls. Any browser origin may read/control REST when the
browser permits local-network access. There are no tokens or API prompts.
REST responds with `Access-Control-Allow-Origin: *` (no credentials), permits
route-supported methods and the `Accept`/`Content-Type` headers in preflight,
and acknowledges supported private-network preflights; browser permission
and local-network restrictions still apply and are not bypassed.

Control commands:

```bash
tuna status --port 49783
tuna queue --json
tuna jobs --page-size 50                    # newest-first history and live jobs
tuna jobs --page-token TOKEN                # next page, with unchanged filters
tuna job --job JOB_UUID
tuna pause
tuna resume
tuna reorder --job JOB_UUID --front         # or --back/--before UUID/--after UUID
tuna cancel --job JOB_UUID --reason 'stop'
tuna force-start --job JOB_UUID
```

Controls default to port 49783 and a total five-second RPC deadline
(`--timeout 10s` overrides it); runners still require an explicit port.
`--json` emits protobuf JSON including scalar defaults while omitting unknown
optional values. `tuna status --json` and `/status` group available 1-, 5- and
15-minute load averages in that order. Human output labels forced jobs `FORCED`,
shows job times in the local time zone and reports available load averages;
only the 1-minute load affects admission. These are the last values sampled
for an admission decision, not a continuous poll; the monitor sees updates
when a status event is published, so readings can lag. Usage errors exit 64,
failed/unavailable/incompatible RPCs or output failures exit 70, successful
controls exit 0. Error output
includes the gRPC code and stable reason. All CLI controls execute without
confirmation, including cancel and force-start; monitor confirmations
remain the monitor's responsibility.

Unary REST routes are `/health`, `/status`, `/queue`, `/jobs`,
`/jobs/{job_id}` and `/submissions/{idempotency_key}` for inspection;
POST `/queue/pause`, `/queue/resume`,
`/jobs/{job_id}/move`, `/priority`, `/cancel` and `/force-start` invoke controls;
priority accepts `{"priority": N}`.
DELETE `/jobs/{job_id}` and `/history?finishedBefore=...`
delete safe terminal history. Time query parameters such as `queuedAfter`,
`queuedBefore` and `finishedBefore` accept RFC 3339 timestamps; encode `+` in
offsets as `%2B`. Responses use protobuf JSON: timestamps are RFC 3339 strings,
durations are strings such as `"1.234s"`, scalar defaults are emitted and
unknown optionals are absent. Errors use
`google.rpc.Status` JSON with the same code/message/details as gRPC.
`GET /jobs?states=JOB_STATE_FINISHED&orderByFinishedAt=true` orders retained
finished jobs by `(finished_at, job_id)` descending; without that option the
order remains `(queued_at, job_id)` descending. Each page includes the
event sequence read atomically with that page. Cursors are keyset-based, not
cross-page snapshots, and completion timestamps are wall-clock observations
that can move backwards.

To follow broker events without polling:

```bash
curl -N http://127.0.0.1:49783/events
```

The first `snapshot` contains current status, queue and active jobs; subsequent
named events contain protobuf JSON. Copy the last fully processed `id` to
resume retained events, for example:

```bash
curl -N -H 'Last-Event-ID: ID_FROM_PREVIOUS_STREAM' http://127.0.0.1:49783/events
```

Alternatively use `?afterEventId=ID_FROM_PREVIOUS_STREAM`. A reconnect after a
broker restart, expired retention or history deletion requires a fresh
snapshot: discard the ID and reconnect without it. Replay is historical, not
proof of current health; a heartbeat shows the initial replay has ended, but
newer events may still be in flight. A `stream_error`, disconnect or missed
heartbeats means the feed is no longer current. See the
[SSE contract](docs/design.md#rest-event-delivery)
for framing, errors, timeouts and resynchronization. Runner-lifecycle calls
remain gRPC-only.

Health reports a SemVer service version. Stable clients require the same
major and the minimum minor they need; prerelease clients and brokers require
an exact version match. This unreleased contract uses `3.0.0-dev.3`, so
update the broker, runner and monitor together.

gRPC `WatchEvents` starts from an atomic snapshot/cursor at sequence 0;
reconnects resume after the last processed sequence. The service maintains
separate bounded replay (initial 24 hours/100,000 events, configurable via
the control options); job history is retained indefinitely until explicitly
deleted. `OUT_OF_RANGE / EVENTS_EXPIRED` means discard the cursor and refresh
with sequence 0, including after pruning/history deletion or a replaced
database. Replayed events are past state, not evidence of a live broker.

## Contract bindings

Bindings for the canonical contract, [docs/tuna.proto](docs/tuna.proto),
are generated and committed; do not edit them by hand:

- Go: `apps/tuna/gen/tunapb/` (`protoc-gen-go` 1.36.12,
  `protoc-gen-go-grpc` 1.6.2 from the flake; runtime modules pinned in
  `apps/tuna/go.mod`).
- Swift: `packages/tuna-contract-swift/Sources/TunaContract/` (messages plus
  gRPC clients only), the library the monitor uses. Its
  direct dependencies include grpc-swift-2 2.4.4, grpc-swift-protobuf 2.5.0,
  swift-protobuf 1.41.0 and the test-only grpc-swift-nio-transport 2.13.3.
  All direct and transitive packages are pinned as non-flake inputs in
  `flake.nix`, with their commits in `flake.lock`. SwiftPM still
  needs `Package.swift` (exact requirements) and the committed
  `Package.resolved`, as does `apps/tuna-monitor-macos`, which pins the
  same packages; evaluating the flake (`nix develop`, `nix flake check`)
  fails if either package's files differ from the flake pins, and `tool/dev.dart` and the
  generator build with `--only-use-versions-from-resolved-file`. To update a
  pin, change its tag in `flake.nix` and `Package.swift`, run `nix flake lock`
  and `swift package resolve` in both packages, and commit them all. The `protoc-gen-swift`
  and `protoc-gen-grpc-swift-2` plugins are built from those same
  dependencies, so generated code always matches the runtime.
- C#: `packages/tuna-contract-dotnet/src/Tuna.Contract/` (`Tuna.cs` messages
  plus `TunaGrpc.cs` clients only, namespace `Tuna`), the `net10.0` library
  for the WPF [Windows monitor](#windows-monitor), which targets `net10.0-windows` and
  references it directly. `TunaContract.cs` adds the same service identity,
  version-compatibility check and `ErrorInfo` helpers as the Swift library.
  The repository root pins the build: `global.json` selects .NET SDK
  10.0.404 (`dotnetCorePackages.sdk_10_0-bin` in `flake.nix`, mirrored for
  Windows), `nuget.config` uses only nuget.org, and `Directory.Packages.props`
  pins Google.Protobuf 3.36.2 (the runtime for protoc 36.2), Grpc.Core.Api,
  Grpc.Net.Client, Grpc.StatusProto and Grpc.Tools 2.85.0 and MSTest 4.5.3
  exactly. Each project commits `packages.lock.json` with content hashes, and
  `tool/dev.dart` and the generators restore in locked mode. The C# gRPC
  plugin is the `grpc_csharp_plugin` shipped in the pinned Grpc.Tools
  package. To update a pin, change `Directory.Packages.props`, run
  `dotnet restore packages/tuna-contract-dotnet/TunaContract.slnx --force-evaluate`
  from the repository root, regenerate, and commit them all. Run `dotnet`
  from inside the checkout so `global.json` applies.

Regenerate after changing the contract, or verify the committed files:

```bash
"$HOME/.local/bin/tuna" --port 49783 -- nix develop -c tool/generate.sh          # regenerate
"$HOME/.local/bin/tuna" --port 49783 -- nix develop -c tool/generate.sh --check  # exit 1 if stale
```

On Windows x64, the PowerShell generator needs the pinned `protoc`, Go
plugins and .NET SDK, not Swift. It generates/checks the Go and C# outputs;
Swift generation and its check remain macOS-only. The check tolerates CRLF
checkout conversion but still detects content drift.

```powershell
& "$env:LOCALAPPDATA\Tuna\bin\tuna.exe" --port 49783 -- powershell.exe -NoProfile -File .\tool\generate.ps1
& "$env:LOCALAPPDATA\Tuna\bin\tuna.exe" --port 49783 -- powershell.exe -NoProfile -File .\tool\generate.ps1 --check
```

All three binding tests assert the same golden wire encoding, so a
cross-language mismatch fails `dart tool/dev.dart check all`. The
`tuna-contract-dotnet` test step also runs the .NET gRPC/REST
interoperability probe (`TestDotnetGRPCCompatibility`, which needs `go` and
`dotnet` on PATH) against the Go server on one shared port. Run the
additional Swift probe through the shared broker:

```bash
"$HOME/.local/bin/tuna" --port 49783 -- nix develop -c env TUNA_TEST_SWIFT=1 \
  go -C apps/tuna test ./transport -run '^TestSwiftGRPCCompatibility$' -count=1 -v
```

Real-browser CORS behavior was not verified because browser access approval
was denied; native preflight tests pass. `"$HOME/.local/bin/tuna" --port 49783 -- nix build .#tuna`
builds the executable from the flake; its `vendorHash` pins the Go module
dependencies and must be updated when the vendored package set changes,
even if `apps/tuna/go.sum` does not.

The [transactional storage library](docs/storage.md) implements jobs,
queue/reservations, launch/cancellation evidence, retries, key-only tombstones
and replayable events without scheduler policy or process signaling.
`flake.nix` defines the `modernc.org/sqlite` pin and checks it against
`apps/tuna/go.mod`; keep `go.sum` and `vendorHash` synchronized. The configured
WAL/FULL and macOS fullfsync settings are not a claim of physically verified
flush or power-loss durability (#6 remains deferred).

The [scheduler library](docs/scheduler.md) (`apps/tuna/scheduler`)
adds weighted priority admission with bounded backfill, resource sharing checks,
durable pause/reorder, force-start, queued-runner registration and grace, and
the atomic `TrySubmitAndWatch` no-wait decision, plus the launch lifecycle:
one-shot claims bound to a runner incarnation, seals, reports, cancellation
and release only with verified process exit. Every committed event batch is
published once, in commit order, to the broker's live event hub. Run the Go
tests through the shared broker:

```bash
"$HOME/.local/bin/tuna" --port 49783 -- nix develop -c go -C apps/tuna test -race ./... -count=1
```

## macOS monitor

`apps/tuna-monitor-macos` builds **Tuna Monitor.app**, a SwiftUI window
for a running `tuna service`. It needs macOS 26+ and is not started at
login; launch the build, or a copy of it, directly:

```bash
"$HOME/.local/bin/tuna" --port 49783 -- nix develop -c dart tool/dev.dart build tuna-monitor-macos
open "build/tuna-monitor-macos/Tuna Monitor.app"              # port 49783
open "build/tuna-monitor-macos/Tuna Monitor.app" --args --port 49917
```

The port comes from `--port`, then `TUNA_MONITOR_PORT`, then 49783. On
every (re)connect the monitor checks `Health` for a compatible
`tuna` service, then watches events from a snapshot and resumes
after the last processed sequence. A sequence gap or `EVENTS_EXPIRED`
rebuilds from a fresh snapshot with a notice. An empty or unrecognized event
marks the connection unavailable and retries from a snapshot after the normal
reconnect delay. No message for
max(15 s, 3 × heartbeat interval) marks the broker unavailable. When not
live it keeps the last known state dimmed and labelled with its age, never
as live, and disables controls.

It shows capacity, occupancy, running/queued counts, pause state and the
head's blocked reason; running jobs; queued jobs in order; and a compact
Recently finished section. The monitor keeps the latest 50 completions and
summarizes the last 20 by default; 10, 20, 25 and 50 are selectable. It
reconciles the completion-ordered `ListJobs` page's event sequence with the
stream, refills after deletion, and labels unavailable or catching-up history
as not current. Outcome counts, the ribbon and worklog matrix describe the
full selected window; tabs and matrix selection filter the rows. The
collapsed-by-default matrix and a row-selected right-hand inspector preserve
details and links. Elapsed statistics are root-command wall-clock time, not
CPU, and show how many jobs had measurements. See the
[approved cross-platform reference](docs/design/monitor/recently-finished/).
Running and queued counts and occupancy come from the job events, because
the broker does not publish `status_changed` for every start or finish.
Rows show the command, state, weight, outcome and warnings, including a
persistent warning for a queued job heavier than capacity. A worklog is
labelled with its repository (`owner/repo#N`) and links to its issue title
and URL from `gh issue view --repo [HOST/]OWNER/NAME`, using the job's
recorded attribution; the recorded issue URL stays a link when `gh` cannot
supply the title. Only jobs recorded without a repository fall back to
`gh` in the job's cwd; the repository is never guessed. A row also shows
the client OS and version, architecture and tuna version, and the agent
session: a `ghapp://sessions/ID` link to the Copilot app session when the
app submitted the job, otherwise its ID as text. The cwd links to its git
checkout's top-level directory and branch in Finder, or to the cwd itself
outside git, with home shown as `~`. Each available row action has its own
icon button with a descriptive tooltip (1-second default delay, overridable
by the macOS tooltip preference). Force-started jobs are marked
`FORCED`, including in history. Pause, resume and move to front/back are
sent immediately, in the order requested; a move is not offered to the job
already at that end of the queue, where it would change nothing. Every
cancel and force-start asks for confirmation, and the request is refused if
the broker stopped being live meanwhile. There is no history deletion UI.
The Dock tile shows the longest-running job's
worklog (`#?` when unattributed, `—` idle, `+N` for other running jobs) in
a green, grey or dashed red (not live) ring, with the queued count as a
badge while live. The bordered tile also has a stop light from the
broker's explicit queue state: green when idle or running, amber when
blocked (queued work that cannot be admitted now, even by backfill),
recovering or in error (durable state unavailable, shown with a banner),
red when paused, and all dark when the state is unknown, including whenever
the broker is not live. The status line names the state; `tuna status`
prints `Mode: <enabled|paused>; state: <state>` and `tuna queue` the state. A Copilot app Project link is deferred to
[#33](https://github.com/boumenot/heavy-lock/issues/33); jobs carry no
Project reference yet.

For integration tests the monitor can serve what it presents over an
opt-in, read-only HTTP endpoint. It is off unless `--diagnostics-port N`
or `TUNA_MONITOR_DIAGNOSTICS_PORT` is set, and binds only to
`127.0.0.1:N`:

```bash
open -n "build/tuna-monitor-macos/Tuna Monitor.app" --args --port 49917 --diagnostics-port 49918
curl -s http://127.0.0.1:49918/diagnostics | jq '{connection, header, queue, dock}'
```

`GET /diagnostics` returns JSON identifying the instance (pid, bundle
path, start time) and its broker (address, service version and start
time from the last `Health`); the connection state; the header's title,
detail, status line, notice and control error; queue mode, state and
counts; and the Dock tile. `dock.expected` is what `Presentation.dockTile`
gives for the monitor's current state, the same function the Dock uses;
`dock.shown` and `dock.badgeLabel` are read back from the installed Dock
tile view and `NSDockTile`, and `dock.matchesExpected` compares them. The
stop light is `go` (green), `stalled` (amber), `stopped` (red) or
`unknown` (dark); the ring is `idle`, `running` or `notLive`. Window
visibility and occlusion come from AppKit. `queue.mode` is `enabled` or
`paused` only while the monitor is live and the mode is known; otherwise
it is `unknown`. When not live, `queue.lastKnownMode` contains the mode
from the retained status if there is one, including `unknown` for an
unspecified or unrecognized mode. Other absent fields have no value.
This verifies presentation state, not pixels: it cannot show that the
Dock or window actually rendered as expected, so visual checks still
need a person or a screenshot. It exposes no job commands, arguments,
working directories or history, and has no controls: other paths get
404, other methods 405, and a `Host` other than `127.0.0.1:N` or
`localhost:N` 421, so a browser page cannot read it through DNS
rebinding. An invalid port or a port already in use is reported in the
window header and on stderr; the monitor keeps running without the
endpoint.

The API is unauthenticated loopback gRPC: any local process or user can see
full commands, arguments, working directories and history, and can control
the queue.
`dart tool/dev.dart test tuna-monitor-macos` runs the model, presentation
and session tests against a scripted broker, and an integration test
against a temporary real broker when `build/tuna/tuna-test-broker` exists
(set `TUNA_MONITOR_TEST_TUNA` to that build for direct `swift test`). That
build requires an isolated `TUNA_TEST_LOCK_DIR`, so the test never takes the
account's real singleton lock; never point the test at a production `tuna`.
The monitor integration test covers cancellation of a single running root,
not process-tree cancellation or recovery.

## Windows monitor

`apps/tuna-monitor-windows` builds `TunaMonitor.exe`, a WPF window for a
running `tuna service` on Windows x64, framework-dependent on the pinned
.NET 10 runtime. `install all` installs it as
`%LOCALAPPDATA%\Tuna\Monitor\TunaMonitor.exe` (see
[installation](#install-and-supervision)); it is not started at login and
adds no shortcut. A build can also be launched directly:

```powershell
& "$env:LOCALAPPDATA\Tuna\bin\tuna.exe" --port 49783 -- dart .\tool\dev.dart build monitor-windows
.\build\monitor-windows\TunaMonitor.exe            # port 49783
.\build\monitor-windows\TunaMonitor.exe --port 49917
& "$env:LOCALAPPDATA\Tuna\Monitor\TunaMonitor.exe" # installed
```

It shares the macOS monitor's core behavior, ported to the
`Tuna.Monitor.Core` library: the same port selection, Health compatibility
check, snapshot/replay/gap handling, heartbeat timeout and dimmed,
age-labelled stale state. The compact active-work and recently finished
tabs have selectable rows and a detail inspector, with an attention view,
queue-order strip, job controls and confirmations for cancel and force-start.
Finished history has outcome and worklog filters, and summaries over the
most recent 10, 20, 25 or 50 jobs; it is
marked current only after the event stream reaches the history query's
sequence. The cancellation category includes signals following a cancellation
request, which does not establish what caused the signal. Windows brokers
report no load averages, so the status line
omits them. The macOS Dock tile's equivalent appears as the
notification-area icon and the taskbar button: the same ring, label and
stop light, with the queued count as a taskbar overlay badge and the
state in the tooltip. The notification-area menu shows the window, pauses
or resumes the queue and exits; closing the window hides it there. Not
ported: the `gh` issue-title lookup (worklogs link to the recorded `https`
URL), git checkout/branch resolution (the cwd opens in File Explorer) and
the diagnostics endpoint. `dart tool/dev.dart test monitor-windows`
runs the core's state, presentation and session tests against a scripted
broker; the WPF layer is checked manually.

## Global Copilot skill

The portable consumer skill is [skills/tuna/SKILL.md](skills/tuna/SKILL.md).
It uses the installed runner by absolute path: `~/.local/bin/tuna` on macOS
or `%LOCALAPPDATA%\Tuna\bin\tuna.exe` on Windows. Install a compatible broker
and runner first ([macOS supervision](docs/supervision.md#install)).
Then, on macOS, choose **one** of:

```bash
# Copy (repeat after upgrades):
mkdir -p "$HOME/.copilot/skills/tuna"
cp skills/tuna/SKILL.md "$HOME/.copilot/skills/tuna/SKILL.md"

# Or symlink (only if the destination does not already exist):
mkdir -p "$HOME/.copilot/skills"
ln -s "$PWD/skills/tuna" "$HOME/.copilot/skills/tuna"
```

On Windows, from this checkout, a first-time copy can be made with:

```powershell
$Skill = Join-Path $env:USERPROFILE '.copilot\skills\tuna'
if (Test-Path -LiteralPath $Skill) {
  throw "Skill destination already exists: $Skill"
}
New-Item -ItemType Directory -Path $Skill | Out-Null
Copy-Item -LiteralPath .\skills\tuna\SKILL.md -Destination $Skill
```

Back up an existing personal skill before replacing it. If you previously
installed `heavy-work`, remove or disable that old skill after installing
`tuna` so both are not loaded. Do not use `ln -sf` over an existing directory.
A symlink needs this checkout to remain at a stable absolute path.
Restart/reload Copilot and invoke `/tuna` to confirm discovery. Other agent
products have different skill directories.

### Skill release asset

`dart tool/dev.dart package skill` writes `build/release/tuna-skill.tar`
from `skills/tuna/SKILL.md`, the maintained source. The uncompressed POSIX
tar holds only `tuna/` and `tuna/SKILL.md` with fixed modes, root ownership
and a zero timestamp, so the same skill always yields identical bytes.
`package release` writes the same bytes as `tuna-skill-<version>.tar`, the
versioned [release](#releases) asset. Repository `.github/skills/` and other
skills are not included.

To install a released asset, back up any existing `~/.copilot/skills/tuna`,
then extract it into your skills directory:

```bash
mkdir -p "$HOME/.copilot/skills"
tar -xf tuna-skill-<version>.tar -C "$HOME/.copilot/skills"
```

On Windows, extract it into `%USERPROFILE%\.copilot\skills` with the built-in
`tar.exe`. This creates `~/.copilot/skills/tuna/SKILL.md`. The skill runs
`$HOME/.local/bin/tuna` on macOS and `%LOCALAPPDATA%\Tuna\bin\tuna.exe` on
Windows, where the release installer puts the runner. Then reload Copilot and invoke `/tuna`.

[skills/list-worklogs](skills/list-worklogs/) is an optional portable
read-only queue skill; install it the same way into
`~/.copilot/skills/list-worklogs`. It needs `gh` and `jq`.
The repository's `.github/skills/` contains adapted worklog, implementation,
verification, TDD and debugging guidance; repository skills load only here.

## Releases

Releases are built only by the `Release` workflow
(`.github/workflows/release.yml`) for **macOS 26+ on Apple Silicon** and
**Windows 10/11 x64**; Linux is not supported yet
([#96](https://github.com/boumenot/tuna/issues/96)). Each release has exactly
these assets:

| Asset | Contents |
|---|---|
| `tuna-<V>-macos-arm64.tar.gz` | Runner/broker, `Tuna Monitor.app`, `tuna-install`, the launch-agent renderer, `validated-apps.json`, README, LICENSE, third-party notices and `BUILD-INFO.json` |
| `tuna-<V>-windows-x64.zip` | Runner/broker, the complete `monitor-windows/` publish directory, `tuna-install.exe`, `validated-apps.json` and the same documents |
| `tuna-<V>-<platform>.spdx.json` | SPDX 2.3 SBOM of each archive: the Go modules and toolchain linked into `tuna`, the macOS monitor's pinned Swift packages or Windows monitor's runtime NuGet packages, and the Dart runtime of `tuna-install` |
| `tuna-skill-<V>.tar` | The [Tuna skill](#skill-release-asset) |
| `SHA256SUMS` | SHA-256 of every asset above |
| `tuna-<V>.sigstore.json` | GitHub build-provenance attestation of those assets (Sigstore bundle; also stored in the repository's attestations) |

`<V>` is the Go contract's `ServiceVersion`, and the tag must be exactly
`v<V>`; a `-dev` version is refused. Each archive holds one top-level
directory, `tuna-<V>-<platform>/`, whose `README.md`
([source](tool/release/README.md)) covers verification, installation,
upgrade, rollback and uninstall. `tuna-install install` is `install all` for
the archive's apps: it rechecks the receipt and both apps' checksums,
signature and format before and after staging, refuses running or foreign
installations and replaces atomically with rollback. On Windows it also
registers the broker logon task and installs the monitor at
`%LOCALAPPDATA%\Tuna\Monitor`. The WPF monitor is framework-dependent and
requires the pinned .NET 10 Desktop Runtime; it has not been validated on
real Windows hardware. It does not install a macOS launch agent; see
[supervision](docs/supervision.md).

Nothing is signed with a developer identity or notarized. Integrity comes
from `SHA256SUMS` and the provenance attestation, which binds every asset to
this repository, `release.yml` and the tag:

```sh
gh release download v<V> -R boumenot/tuna
shasum -a 256 -c SHA256SUMS
gh attestation verify tuna-<V>-macos-arm64.tar.gz -R boumenot/tuna \
  --bundle tuna-<V>.sigstore.json \
  --signer-workflow boumenot/tuna/.github/workflows/release.yml
```

`gh release download` does not set the macOS quarantine attribute; a browser
download does, and Gatekeeper then blocks the ad-hoc-signed executables until
`xattr -dr com.apple.quarantine` is run on the verified, extracted directory.

### Release process

1. Set `ServiceVersion` in `apps/tuna/contract/health.go` to the release
   version (a SemVer prerelease such as `3.0.0-rc.1` for prereleases), merge
   it, and push the annotated tag `v<V>` on that `master` commit.
2. The workflow's macOS and Windows jobs run the full
   [CI gates](#continuous-integration) from the tag with a fresh, uncached
   toolchain, then `package release`. Packaging refuses a dirty checkout, a
   `tuna` binary whose embedded `vcs.revision` is not the commit or is
   `vcs.modified`, artifacts that differ from the `check all` receipt, and
   (on macOS) any executable linking a Nix store library. Archives, SBOMs and
   the skill tar are byte-reproducible for the same build outputs.
3. An Ubuntu job (the only one with `contents: write`, `id-token: write` and
   `attestations: write`) checks the tag again, requires both platforms'
   skill tars to be identical, writes `SHA256SUMS`, attests every asset,
   verifies the attestation and runs `release stage`.
4. `release stage` creates a **draft prerelease**. It never publishes, never
   modifies a published release and never replaces a reviewable draft. Assets
   are uploaded to a draft titled `v<V> (staging: incomplete, do not
   publish)`, verified against GitHub's SHA-256 digests, and only then
   retitled `v<V>`. A rerun after a crash deletes only a still-incomplete
   staging draft; an identical reviewable draft is accepted unchanged; any
   other draft or a moved tag stops the run. This protocol is model checked
   in [docs/model](docs/model/README.md#release-publication).
5. Review the draft and its assets, then publish it manually as a
   prerelease. To redo a version, delete its draft (never a published
   release) or release a new version.

Manual dispatch (`workflow_dispatch`) is a rehearsal: it builds, tests and
uploads the packaged assets as workflow artifacts but stages nothing. CI also
runs `package release` on every pull request.

**Linux rehearsal archive (#96).** On Ubuntu 26.04 x64, `package release`
builds `tuna-<V>-linux-x64.tar.gz` (runner/broker, `tuna-install`, its own
[README](tool/release/README.linux.md) and the same documents) for
pre-release testing on a disposable account. It is not a release asset:
`release stage` and the workflow accept only the macOS and Windows assets
above, and Linux stays unsupported until its release decision (#65, #56).
Packaging refuses any ELF executable whose interpreter is not
`/lib64/ld-linux-x86-64.so.2` or that names a Nix store path, so
`tuna-install` is compiled with the upstream Dart SDK pinned in
`tool/linux-toolchain.json` (installed by `tool/setup-linux-dart.sh`, which
verifies its SHA-256), not the Nix one.

Recommended repository settings, not applied by this repository: a tag
ruleset restricting who may create `v*` tags, and immutable releases so a
published release's assets and tag cannot change.

**Known issue (Windows):** the default port 49783 lies inside Windows' default
dynamic port range (49152–65535), and Hyper-V, WSL or Docker can reserve it
(`netsh interface ipv4 show excludedportrange protocol=tcp`), as on some
hosted CI images. The broker then cannot listen on it, and the installed logon task, which
always uses 49783, keeps retrying. A manually started broker can use another
port (`tuna service --port N`, with the same port for every client).
Changing the default is a contract change and is not part of this release.
Releases have been exercised only on GitHub-hosted Windows Server 2025
runners, not yet on a real Windows 10 or 11 machine.

## Development

See [AGENTS.md](AGENTS.md), the
[development lifecycle](docs/development-lifecycle.md), and
[technical decisions](docs/technical-decisions.md).

### Development with Nix

macOS/Linux development uses the [flake](flake.nix) dev shell with **host-installed
Go, Dart and C compiler**. Go must satisfy `apps/tuna/go.mod` (>= 1.27.3);
development commands use `GOTOOLCHAIN=local`, never an automatic SDK download.
Dart must satisfy the workspace range `>=3.13.0 <4.0.0`, enforced by
`dart pub get`. The shell requires Nix with `nix-command` and `flakes`
enabled and provides the Protocol Buffers compiler (`protoc`) and Go protobuf/gRPC plugins
(from pinned `nixpkgs-unstable`, see [flake.lock](flake.lock)), Python 3,
git, `gh`, `jq` and TLA+ 1.8 (`tlc`, `tlasany`, with a bundled Java
runtime). Dart runs only the `tool/` orchestrator. Swift comes from the
system Xcode toolchain (`xcode-select --install`), which Nix leaves
untouched. It does not inject a C compiler; cgo/race gates require a working
host compiler: Go's effective `go env CC` (`CC`, default `gcc` on Linux and
`clang` on macOS); Go silently disables cgo when that compiler is missing.
`bash tool/check-host-toolchain.sh --race`
checks the Go module minimum and Go's effective cgo compiler before those gates. Hosted CI uses
`nix develop .#ci`, which retains pinned Go/Dart; `nix build .#tuna` also
retains its pinned compiler. Windows continues using its pinned native mirror.

```bash
nix develop            # interactive shell
nix develop -c dart --version
```

Optionally, with [direnv](https://direnv.net), run `direnv allow` once to
enter the shell automatically using the repository's tracked `.envrc` (a
single `use flake` line). Trust is your explicit, per-checkout choice; nothing
in the repository grants it. Update the pinned toolchain with `nix flake
update`, then rerun all gates.

Gates, from inside `nix develop`:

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

The root `pubspec.yaml` is a pub workspace over `tool`. Focused tests, such
as `dart test tool/test/dev_test.dart` or a single Go package, run directly.

### Ubuntu 26.04 WSL2 development bootstrap

WSL is a development environment, not Linux runtime/release certification.
The Linux runner, broker and containment (#103) and broker supervision (#104)
are enabled and gated by the Ubuntu CI job; `dart tool/dev.dart check all`
covers `tuna` on Linux. Linux release assets remain #96; native-hardware
gaps, which do not block a Linux release, are tracked in #114.

The Linux platform layer (#103) includes:

- The account data directory, holding `broker.lock` and the default
  `broker.db`, is `~/.local/state/tuna` under the home directory from the
  account database by uid, never `HOME` or `XDG_STATE_HOME`. A
  `CGO_ENABLED=0` build reads only `/etc/passwd`, so an account known only
  through NSS (LDAP, SSSD, systemd-homed) fails closed.
- State directories and storage files are rejected if they carry any POSIX
  (`system.posix_acl_access`, `system.posix_acl_default`) or NFSv4 ACL
  extended attribute, including a minimal one; a filesystem without ACL
  support has none.
- The load sampler reads `MemTotal`/`MemAvailable` from `/proc/meminfo` and
  the 1-minute load from `/proc/loadavg`; Linux load also counts tasks in
  uninterruptible sleep.
- The reported client OS version is `VERSION_ID` from `/etc/os-release`
  (`/usr/lib/os-release` fallback).

Start in the Ubuntu distro, not PowerShell. Inventory before changing anything:

```bash
uname -a
cat /etc/os-release /etc/wsl.conf
systemctl is-system-running
type -a go dart cc nix git protoc
go version
dart --version
cc --version
nix --version
```

Keep the task's checkout on the Linux filesystem (for example `~/dev/tuna`),
not `/mnt/c`. An agent must use a separate Linux-filesystem snapshot of its
provided worktree, never somebody else's checkout. Do not copy `.dart_tool`,
`build`, Windows SDKs or caches into it. Verify `type -a` inside the resulting
shell: Go, Dart and the compiler must resolve to Linux executables, not
Windows interop paths.

**Installation requires explicit approval and administrator authentication.**
Preserve existing installations. Ubuntu's `nix-bin` and `nix-setup-systemd`
packages are a suitable multi-user installation:

```bash
sudo apt update
sudo apt install nix-bin nix-setup-systemd
systemctl status nix-daemon.socket
mkdir -p ~/.config/nix
# Add to the existing file without discarding other settings:
# experimental-features = nix-command flakes
```

If `nix store info` reports permission denied and the daemon socket directory
belongs to `nix-users`, obtain approval for
`sudo usermod -aG nix-users "$USER"` and refresh group membership with a new
login shell or `newgrp nix-users`. Do not loosen directory permissions.

This trusts Ubuntu's package repositories and Nix's configured binary caches.
The multi-user daemon owns `/nix` and performs privileged store operations;
do not add users to `trusted-users` or disable sandboxing. An alternative is
the official `https://nixos.org/nix/install` script: download it, inspect it,
then run `sh <saved-script> --daemon` with approval and interactive sudo.
Choose one installation method, never combine both. Start a fresh login shell
after installation; source the installer's profile only if that method created
it. No automatic WSL restart or systemd reconfiguration is needed when systemd
is already running. If either is required, obtain separate approval.

Install a **Linux x64** Go SDK >= 1.27.3 from `https://go.dev/dl/` and verify
its published SHA-256 before extraction into a new SDK directory. Install
Dart within the pubspec range from `https://dart.dev/get-dart/archive`, likewise
verifying its checksum; a user-local directory such as
`~/.local/share/tuna-toolchains/dart-sdk` avoids a system installation.
Do not overwrite an existing SDK. Export their Linux `bin` directories in
the task shell. For a missing compiler, obtain approval before
`sudo apt install build-essential`; an already working host compiler is enough.

Nix shell realization, package builds and full/race suites are heavy work.
Before any such command, including the first `nix develop` below, obtain an
explicit admission arrangement: there is
no Linux Tuna runner yet, and neither this procedure nor CI's disposable-job
exception authorizes unlocked developer builds. Record a bootstrap exception's
scope and results in the worklog; keep Windows port 49783 and its broker
untouched.

From the Linux checkout, after installation and admission:

```bash
export GOTOOLCHAIN=local
nix develop                 # default shell; .#tuna is a package, not a shell
bash tool/check-host-toolchain.sh --race
dart pub get --enforce-lockfile
dart analyze
dart format --output=none --set-exit-if-changed tool
python3 tool/test/host_toolchain_test.py
dart test tool/test/dev_test.dart --name '^targets '
dart test tool/test/ci_macos_test.dart tool/test/ci_linux_test.dart
```

Under that arrangement, run heavy commands sequentially:

```bash
nix flake check --system x86_64-linux
nix build .#tuna --no-link --print-out-paths
GOTOOLCHAIN=local go -C apps/tuna build -o ../../build/tuna-host .
go version -m build/tuna-host
CGO_ENABLED=1 GOTOOLCHAIN=local go -C apps/tuna test -race ./scheduler ./storage -count=1
```

The package build uses pinned Nix Go with cgo disabled; the separate host build
metadata and host-compiler race test prove different things. Keep `flake.lock`
and `pubspec.lock` unchanged, repeat in a fresh shell, and record unavailable
platform gates as not run, never as passed. The full tooling suite includes
macOS/Windows fixtures and is not a Linux acceptance gate; do not enable Linux
application support or weaken those fixtures to make it pass.

### Windows x64 development

Nix is not native to Windows. `flake.nix` and `flake.lock` remain authoritative:
Nix evaluation checks the version mirror in `tool/windows-toolchain.json`
against the locked packages. The mirror also pins SHA-256 hashes for the
official Windows x64 archives and TLA+ jar. When updating Nix pins, update
that mirror and verify the corresponding vendor checksums; `nix develop`
and `nix flake check` fail if its versions drift.

Install Python 3 and Java separately, and ensure `python`, `java`, and
Windows `tar.exe` are on PATH. The setup script downloads the pinned Dart,
.NET SDK, Go, protoc, Go plugins and TLA+ jar into a **new** absolute directory,
verifies each SHA-256, and changes no PATH, registry, services, or machine
settings. Choose a directory you explicitly want to create:

```powershell
$Sdk = Join-Path $env:USERPROFILE 'dev\tuna-toolchain'
powershell.exe -NoProfile -File .\tool\setup-windows-toolchain.ps1 -Destination $Sdk

# These environment changes affect this PowerShell session only.
$env:GOROOT = Join-Path $Sdk 'go'
$env:GOTOOLCHAIN = 'local'
$env:GOENV = 'off'
$env:GOTELEMETRY = 'off'
$env:GOPATH = Join-Path $Sdk 'go-work'
$env:GOCACHE = Join-Path $Sdk 'go-build-cache'
$env:PUB_CACHE = Join-Path $Sdk 'pub-cache'
$env:TLA2TOOLS_JAR = Join-Path $Sdk 'tla2tools.jar'
$env:DOTNET_ROOT = Join-Path $Sdk 'dotnet'
$env:DOTNET_CLI_HOME = Join-Path $Sdk 'dotnet-home'
$env:NUGET_PACKAGES = Join-Path $Sdk 'nuget-packages'
$env:DOTNET_CLI_TELEMETRY_OPTOUT = '1'
$env:DOTNET_NOLOGO = '1'
$env:Path = (@(
  (Join-Path $Sdk 'dart-sdk\bin')
  (Join-Path $Sdk 'dotnet')
  (Join-Path $Sdk 'go\bin')
  (Join-Path $Sdk 'protoc\bin')
  (Join-Path $Sdk 'plugins')
) + $env:Path) -join ';'
powershell.exe -NoProfile -File .\tool\check-windows-toolchain.ps1
```

The checker verifies the native core-tool versions and the x64 host/SDK reports.
The model harness runs the pinned jar with Java on Windows; it uses `tlc`
from Nix unchanged on macOS/Linux. Setup failures retain the explicitly
chosen directory for inspection and never overwrite an existing destination.

From a fresh checkout, after configuring the toolchain:

```powershell
dart pub get
dart analyze
dart format --output=none --set-exit-if-changed tool
gofmt -l apps\tuna
go -C apps\tuna vet ./...
dart test tool\test\dev_test.dart
dotnet test packages\tuna-contract-dotnet\TunaContract.slnx -p:RestoreLockedMode=true
python .\tool\test\model_command_test.py
& "$env:LOCALAPPDATA\Tuna\bin\tuna.exe" --port 49783 -- dart .\tool\dev.dart check tuna
& "$env:LOCALAPPDATA\Tuna\bin\tuna.exe" --port 49783 -- dart .\tool\dev.dart check tuna-contract-dotnet
```

Go sources check out with LF so `gofmt -l` works even with
`core.autocrlf=true`. An older checkout may retain CRLF until it is safely
refreshed; preserve local edits when doing so.

For installation, first run the brokered `check all` command above to create
the validation receipt, then separately authorize deployment, let jobs drain,
exit the monitor, and run `dart .\tool\dev.dart install all`. It stops and
restarts only its own supervised broker (logon task) and waits for readiness; see
[Windows supervision](docs/supervision.md#windows). Initial
bootstrap or cutover without a compatible shared broker requires explicit
authorization. Native Windows runner/broker adapters are implemented;
full checks and installation still require a compatible installed shared
broker. Windows has no Unix load average: the existing optional status fields
are omitted, while native memory availability and interval CPU utilization
govern resource sharing. Process CPU time and observed working-set peaks are
historical metrics, not release evidence.

### Continuous integration

The `CI` workflow (`.github/workflows/ci.yml`) runs on disposable
GitHub-hosted runners for pull requests, pushes to `master` and manual
dispatch. It never uses `pull_request_target`. Fork pull requests need
approval for all external contributors. It has read-only `contents`
permissions, does not persist checkout credentials and uses no secrets.
Actions are pinned to commits and runner images to versioned labels. A new
push to a pull request cancels its superseded run; `master` runs are not
cancelled.

| Job | Runner | Gates |
|---|---|---|
| `macOS arm64` | `xcode-27`, Xcode 27.2 (`27B52`) via `DEVELOPER_DIR` | `nix develop .#ci -c tool/ci-macos.sh` |
| `Windows x64` | `windows-2025` | `tool\ci-windows.ps1` |
| `Ubuntu 26.04 x64` | `ubuntu-26.04` | `nix develop .#ci -c tool/ci-linux.sh` |

The macOS and Windows scripts run the same gates as local development. They
first run the
direct checks: tool versions, locked `dart pub get`, `dart analyze`, Dart and
Go formatting, and `go vet`. They then run the heavy gates through a broker:
binding staleness (`generate.sh`/`generate.ps1 --check`), `dart test tool/test`,
`model_command_test.py`, `dart tool/dev.dart check all` and
`dart tool/dev.dart package release`. On macOS they also
run `nix build .#tuna` and
`go -C apps/tuna test -race ./scheduler ./storage -count=1`. macOS uses the
flake's pinned toolchain plus the pinned Xcode. Windows uses Python and Java
at exact versions, and the core SDKs, Go plugins and TLA+ jar from the
checksum-verified Windows toolchain mirror. Every failing command, formatting
check or staleness check fails the job. The macOS job caches the Nix store,
keyed on `flake.nix`, `flake.lock` and `go.sum`, and the SwiftPM repository
cache, keyed on `Package.resolved`. GitHub scopes caches written by pull
requests to that pull request, and SwiftPM builds only the revisions in
`Package.resolved`.

**The Ubuntu job runs native Linux runtime gates (#101, #103).** The
workflow first enables lingering for the job user so its systemd user manager
can delegate containment scopes. `tool/ci-linux.sh` requires Ubuntu 26.04 and
a reachable user manager and runs, inside `nix develop .#ci` (pinned Go and
Dart), the same direct checks, then builds and starts a job-local broker. It
checks runner admission and exit-status propagation, then runs the Linux
runtime and containment tests (`go test -json`) and fails if any of them is
skipped, including a helper's `HELPER-SKIP` for a missing delegated scope:
skipped coverage is never a pass. It then runs `dart test tool/test`,
`model_command_test.py`, `host_toolchain_test.py`, `check all` (`tuna` on
Linux), `nix flake check --system x86_64-linux`, `nix build .#tuna` and
`go test -race ./scheduler ./storage ./service ./runner`, all brokered, and
finally installs the pinned upstream Dart SDK and runs `package release` for
the Linux rehearsal archive (never a release asset). It does not run binding
staleness checks (they need Swift). The C
compiler for the race tests is the runner image's GCC, not pinned by the
flake. The job caches the Nix store like the macOS job. Linux release assets
remain #96.

There is no installed shared broker in a hosted job, so CI uses a
**CI-only bootstrap exception**. Each script builds one same-checkout
production runner/broker into the job's temporary directory. It starts that
broker directly with private job-local state on the shared default port
49783. Hosted Windows images can reserve that port in an excluded range, so
the Windows script then logs the ranges and uses an OS-assigned loopback
port for its job-local broker. The script waits for live/ready health with the `tuna` identity and checks
contract compatibility with `tuna status`. All heavy gates then run through
that broker. The bootstrap binary is kept separate from gate outputs, so a
gate never replaces a running executable. Broker logs are printed whether the
gates pass or fail.

The scripts refuse to run anywhere except a GitHub-hosted runner of their
platform (`RUNNER_ENVIRONMENT=github-hosted`, macOS arm64, Windows x64 or
Linux x64).
They install no service, task or persistent runner, stop only their own
broker (if any), and rely on disposable job teardown if the job is cancelled. This
exception does not authorize unlocked developer builds, persistent
self-hosted CI or changes to an installed shared broker. Passing both hosted
CI jobs (macOS arm64 and Windows x64) for the actual final commit is the
authoritative [platform shipping criterion](docs/development-lifecycle.md#shipping-criteria);
the Ubuntu x64 job must also pass.
Failed, missing or incomplete CI is not a pass. Local platform gates remain
useful for development/diagnosis but need not duplicate passing CI; agents
must not ask for waivers of those duplicate runs. Real installation/restart
and manual checks CI cannot perform remain separate. Documentation does not
configure branch protection or claim GitHub required status checks are enabled.

## Troubleshooting

- **Runner missing:** confirm `~/.local/bin/tuna` on macOS or
  `%LOCALAPPDATA%\Tuna\bin\tuna.exe` on Windows exists. Do not run heavy
  work unlocked.
- **Broker unavailable (exit 69):** check `tuna status --port 49783`, the
  launchd agent or Windows logon task and its log
  ([supervision](docs/supervision.md)). An
  incompatible broker means the runner, broker and monitor come from
  different builds; replace them together.
- **Waiting:** read the reason (queue, capacity, settling or resources), let
  the admitted job finish, or cancel your own run normally. Never delete
  broker state or the lock.
- **Monitor not live:** it shows the last known state, dimmed with its age,
  and refuses controls until it reconnects.

## Design

Current behavior is documented in [technical decisions](docs/technical-decisions.md).
The [design and decision record](docs/design.md) captures the service design,
tradeoffs and open questions, with [storage](docs/storage.md),
[scheduler](docs/scheduler.md) and [supervision](docs/supervision.md)
details. The contract is [docs/tuna.proto](docs/tuna.proto) and the storage
schema [docs/schema.sql](docs/schema.sql).
The [TLA+ model and bounded checks](docs/model/README.md) review its
concurrency and recovery assumptions; they are not implementation verification.

## License

[MIT](LICENSE).
