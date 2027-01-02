# Development guide

Contributor setup and repository reference. For lifecycle and shipping gates,
see the [development lifecycle](development-lifecycle.md); for the user
installation path, see [supervision](supervision.md).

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
| `dart tool/dev.dart install all` | Install the unchanged, validated app set; builds/tests nothing. On Windows also (re)starts the supervised broker and creates the Tuna Monitor Start menu shortcut |
| `dart tool/dev.dart uninstall all` | Remove installed apps and an unloaded macOS launch agent; on Windows also stops and removes the broker logon task, user `PATH` entry and Start menu shortcut; keeps data |
| `dart tool/dev.dart package skill` | Write the [Tuna skill release asset](skills.md#skill-release-asset) |
| `dart tool/dev.dart package release` | Package this platform's [release assets](releases.md) from the unchanged `check all` artifacts of a clean commit |
| `dart tool/dev.dart release verify-tag\|stage ...` | Release workflow steps; see [Releases](releases.md) |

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

Each Swift package keeps its checkouts and compiled output (~1.9 GiB per
worktree after both are built) in its own `.build`; SwiftPM shares only its
dependency cache across worktrees. Reclaim space by archiving idle
worktrees, or run `swift package clean --package-path <package>` to drop
compiled output while keeping the checkouts release packaging reads. See
[SwiftPM caches across worktrees](technical-decisions.md#swiftpm-caches-across-worktrees).

The orchestrator does not take part in admission itself. Run builds and test
suites through the shared broker:

```bash
"$HOME/.local/bin/tuna" --port 49783 -- nix develop -c dart tool/dev.dart check all
```

On Windows PowerShell, once a compatible shared broker is available:

```powershell
& "$env:LOCALAPPDATA\Tuna\bin\tuna.exe" --port 49783 -- dart .\tool\dev.dart check all
```

## Contract bindings

Bindings for the canonical contract, [docs/tuna.proto](tuna.proto),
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
  for the WPF [Windows monitor](monitors.md#windows-monitor), which targets `net10.0-windows` and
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

The [transactional storage library](storage.md) implements jobs,
queue/reservations, launch/cancellation evidence, retries, key-only tombstones
and replayable events without scheduler policy or process signaling.
`flake.nix` defines the `modernc.org/sqlite` pin and checks it against
`apps/tuna/go.mod`; keep `go.sum` and `vendorHash` synchronized. The configured
WAL/FULL and macOS fullfsync settings are not a claim of physically verified
flush or power-loss durability (#6 remains deferred).

The [scheduler library](scheduler.md) (`apps/tuna/scheduler`)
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

## Toolchains and CI

See [AGENTS.md](../AGENTS.md), the
[development lifecycle](development-lifecycle.md), and
[technical decisions](technical-decisions.md).

### Development with Nix

macOS/Linux development uses the [flake](../flake.nix) dev shell with
**host-installed Go and C compiler**. On macOS, the default shell provides
pinned Dart; on Linux (including WSL), it uses host Dart. Go must satisfy
`apps/tuna/go.mod` (>= 1.27.3);
development commands use `GOTOOLCHAIN=local`, never an automatic SDK download.
Dart must satisfy the workspace range `>=3.13.0 <4.0.0`, enforced by
`dart pub get`. The shell requires Nix with `nix-command` and `flakes`
enabled and provides the Protocol Buffers compiler (`protoc`) and Go protobuf/gRPC plugins
(from pinned `nixpkgs-unstable`, see [flake.lock](../flake.lock)), Python 3,
git, `gh`, `jq`, `just`, ShellCheck, shfmt and TLA+ 1.7.4 (`tlc`, `tlasany`, with a bundled Java 21
runtime). Windows and Nix pin the same stable release jar and SHA-256; the
1.8.0 prerelease asset is republished upstream and must not be used as a
fixed dependency. Dart runs only the `tool/` orchestrator. Swift comes from the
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
just
just setup
"$HOME/.local/bin/tuna" --port 49783 -- just check
"$HOME/.local/bin/tuna" --port 49783 -- just verify all
```

`just check` runs the language checks listed in [AGENTS.md](../AGENTS.md#gates),
including .NET builds on hosts with .NET application targets. `just fmt`
applies Dart, Go and shell formatters, plus C# for the host's .NET solutions.
On macOS it also runs `swift format` with the root `.swift-format` on tracked
handwritten Swift; generated bindings are excluded and `just check` does not
check Swift. `just fmt --swift apps/tuna-monitor-macos/Package.swift` formats
only the named Swift file. Give one or more tracked handwritten Swift
paths relative to the repository root; regenerate bindings separately.
Use `just fmt --dry-run` or `just fmt --dry-run --swift <file...>` to see
the commands without editing files.

The root `pubspec.yaml` is a pub workspace over `tool`. Focused tests, such
as `dart test tool/test/dev_test.dart` or a single Go package, run directly.

### Ubuntu 26.04 WSL2 development bootstrap

WSL is a development environment, not Linux runtime/release certification.
The Linux runner, broker and containment (#103) and broker supervision (#104)
are enabled and gated by the Ubuntu CI job; `dart tool/dev.dart check all`
covers `tuna` on Linux, and release builds include a `linux-x64` archive
([releases](releases.md#linux-archive)). Native-hardware gaps, which do not
block a Linux release, are tracked in #114.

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
just setup
python3 tool/test/host_toolchain_test.py
dart test tool/test/dev_test.dart --name '^targets '
dart test tool/test/ci_macos_test.dart tool/test/ci_linux_test.dart
```

With a compatible Linux runner and broker installed, run the language
gates through Tuna:

```bash
"$HOME/.local/bin/tuna" --port 49783 -- just check
```

Under the admission arrangement above, run the remaining bootstrap checks
sequentially:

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

# From the checkout root. These environment changes affect this session only.
$env:GOROOT = Join-Path $Sdk 'go'
$env:GOTOOLCHAIN = 'local'
$env:GOENV = 'off'
$env:GOTELEMETRY = 'off'
$env:GOPATH = Join-Path $Sdk 'go-work'
$env:GOCACHE = Join-Path $Sdk 'go-build-cache'
$env:GOTMPDIR = [IO.Directory]::CreateDirectory((Join-Path (Get-Location).Path 'build\go-tmp')).FullName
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

The local setup and Windows CI both put Go build intermediates in the
checkout's Git-ignored `build\go-tmp` directory, separate from the Go caches.
Create it before Go starts: Go creates its per-build work directories inside
`GOTMPDIR` but doesn't create `GOTMPDIR` itself. Rerunning the setup reuses it.
If Defender already excludes the checkout, this also keeps those intermediates
out of `%TEMP%` without changing Defender settings. Keep `%TEMP%` scanned:
downloads, browsers, and installers can write files there.

From a fresh checkout, after configuring the toolchain:

```powershell
just
just setup
& "$env:LOCALAPPDATA\Tuna\bin\tuna.exe" --port 49783 -- just check
& "$env:LOCALAPPDATA\Tuna\bin\tuna.exe" --port 49783 -- just verify all
```

Install `just` with `winget install --id Casey.Just --exact`, and put
PowerShell 7.4 or newer (`pwsh.exe`) on `PATH`. Windows `just check` and
`just fmt` skip the shell-script checks and formatting; neither requires
`shellcheck` or `shfmt`. Recipes use `pwsh -CommandWithArgs` to preserve
argument boundaries even when launched from Windows PowerShell. Use
`just test all` through the same runner to run the test suites without the
orchestrator's build phase.

Focused checks are still available:

```powershell
dart test tool\test\dev_test.dart
python .\tool\test\model_command_test.py
& "$env:LOCALAPPDATA\Tuna\bin\tuna.exe" --port 49783 -- dart .\tool\dev.dart check tuna
& "$env:LOCALAPPDATA\Tuna\bin\tuna.exe" --port 49783 -- dart .\tool\dev.dart check tuna-contract-dotnet
```

Go sources check out with LF so `gofmt -l` works even with
`core.autocrlf=true`. An older checkout may retain CRLF until it is safely
refreshed; preserve local edits when doing so.

For installation, first run the brokered `just verify all` command above to create
the validation receipt, then separately authorize deployment, let jobs drain,
exit the monitor, and run `dart .\tool\dev.dart install all`. It stops and
restarts only its own supervised broker (logon task) and waits for readiness; see
[Windows supervision](supervision.md#windows). Initial
bootstrap or cutover without a compatible shared broker requires explicit
authorization. Native Windows runner/broker adapters are implemented;
full checks and installation still require a compatible installed shared
broker. Windows uses [estimated load averages](scheduler.md#policy) and
native memory availability for resource sharing. Process CPU time and
observed working-set peaks are historical metrics, not release evidence.

### Continuous integration

The CI job matrix, its hosted-runner safety boundaries and required shipping
checks are documented in the
[development lifecycle](development-lifecycle.md#continuous-integration).
