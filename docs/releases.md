# Releases

This page describes the published release assets, how to verify them, and the
maintainer release process. The instructions packaged with a release are in
[`tool/release/README.md`](../tool/release/README.md).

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
| `tuna-skill-<V>.tar` | The [Tuna skill](skills.md#skill-release-asset) |
| `SHA256SUMS` | SHA-256 of every asset above |
| `tuna-<V>.sigstore.json` | GitHub build-provenance attestation of those assets (Sigstore bundle; also stored in the repository's attestations) |

`<V>` is the Go contract's `ServiceVersion`, and the tag must be exactly
`v<V>`; a `-dev` version is refused. Each archive holds one top-level
directory, `tuna-<V>-<platform>/`, whose `README.md`
([source](../tool/release/README.md)) covers verification, installation,
upgrade, rollback and uninstall. `tuna-install install` is `install all` for
the archive's apps: it rechecks the receipt and both apps' checksums,
signature and format before and after staging, refuses running or foreign
installations and replaces atomically with rollback. On Windows it also
registers the broker logon task and installs the monitor at
`%LOCALAPPDATA%\Tuna\Monitor`. The WPF monitor is framework-dependent and
requires the pinned .NET 10 Desktop Runtime; it has not been validated on
real Windows hardware. It does not install a macOS launch agent; see
[supervision](supervision.md).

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
   [CI gates](development-lifecycle.md#continuous-integration) from the tag with a fresh, uncached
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
   in [docs/model](model/README.md#release-publication).
5. Review the draft and its assets, then publish it manually as a
   prerelease. To redo a version, delete its draft (never a published
   release) or release a new version.

Manual dispatch (`workflow_dispatch`) is a rehearsal: it builds, tests and
uploads the packaged assets as workflow artifacts but stages nothing. CI also
runs `package release` on every pull request.

## Linux rehearsal archive (#96)

On Ubuntu 26.04 x64, `package release`
builds `tuna-<V>-linux-x64.tar.gz` (runner/broker, `tuna-install`, its own
[README](../tool/release/README.linux.md) and the same documents) for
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

## Known issue: Windows

The default port 49783 lies inside Windows' default
dynamic port range (49152–65535), and Hyper-V, WSL or Docker can reserve it
(`netsh interface ipv4 show excludedportrange protocol=tcp`), as on some
hosted CI images. The broker then cannot listen on it, and the installed logon task, which
always uses 49783, keeps retrying. A manually started broker can use another
port (`tuna service --port N`, with the same port for every client).
Changing the default is a contract change and is not part of this release.
Releases have been exercised only on GitHub-hosted Windows Server 2025
runners, not yet on a real Windows 10 or 11 machine.
