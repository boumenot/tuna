# Releases

This page describes the published release assets, how to verify them, and the
maintainer release process. The instructions packaged with a release are in
[`tool/release/README.md`](../tool/release/README.md).

Normally, install or upgrade Tuna from the verified archive for your platform
attached to a published GitHub release, not from a draft release or a CI
artifact. Verify the download first as described
[below](#quick-check-with-ghr). For development, or to deliberately install
`master` locally to test a deployment on your machine, use a checkout build
instead; see the [build guide](development.md#build) and the
[installation and supervision guide](supervision.md#install).

Releases are built only by the `Release` workflow
(`.github/workflows/release.yml`) for **macOS 26+ on Apple Silicon**,
**Windows 10/11 x64** and **Ubuntu 26.04 LTS x64**. Linux assets start with
the first tag after `v1.0.0-rc.1`
([#96](https://github.com/boumenot/tuna/issues/96)). Each release has exactly
these assets:

| Asset | Contents |
|---|---|
| `tuna-<V>-macos-arm64.tar.gz` | Runner/broker, `Tuna Monitor.app`, `tuna-install`, the launch-agent renderer, `validated-apps.json`, README, LICENSE, third-party notices and `BUILD-INFO.json` |
| `tuna-<V>-windows-x64.zip` | Runner/broker, the complete `monitor-windows/` publish directory, `tuna-install.exe`, `validated-apps.json` and the same documents |
| `tuna-<V>-linux-x64.tar.gz` | Runner/broker, `tuna-install`, `validated-apps.json` and the same documents, with its own [README](../tool/release/README.linux.md); there is no Linux monitor |
| `tuna-<V>-<platform>.spdx.json` | SPDX 2.3 SBOM of each archive: the Go modules and toolchain linked into `tuna`, the macOS monitor's pinned Swift packages or Windows monitor's runtime NuGet packages, and the Dart runtime of `tuna-install` |
| `tuna-skill-<V>.tar` | The [Tuna skill](skills.md#skill-release-asset) |
| `SHA256SUMS` | SHA-256 of every asset above |
| `tuna-<V>.sigstore.json` | GitHub build-provenance attestation of those assets (Sigstore bundle; also stored in the repository's attestations) |
| `<asset>.sha256`, `<asset>.sigstore.json` | Beside each asset above (including `SHA256SUMS`): its SHA-256 line and a byte-identical copy of `tuna-<V>.sigstore.json`, for per-asset verifiers such as `ghr` |

`<V>` comes from the pushed `v<V>` tag. Use `vMAJOR.MINOR.PATCH`, optionally
with a SemVer prerelease suffix; development identifiers (such as `-dev`
or `-rc.dev1`) and build metadata are refused. Each archive holds one top-level
directory, `tuna-<V>-<platform>/`, whose `README.md`
([macOS and Windows](../tool/release/README.md),
[Linux](../tool/release/README.linux.md)) covers verification, installation,
upgrade, rollback and uninstall. `tuna-install --version` reports the
archive's full version, including the `+<12-digit commit>` build metadata,
without installing anything. `tuna-install install` is `install all` for
the archive's apps: it rechecks the receipt and both apps' checksums,
signature and format before and after staging, refuses running or foreign
installations and replaces atomically with rollback. On Windows it also
registers the broker logon task and installs the monitor at
`%LOCALAPPDATA%\Tuna\Monitor`; on Linux it writes, enables and starts the
systemd user unit `com.github.boumenot.tuna.service` without enabling
lingering. The WPF monitor is framework-dependent and
requires the pinned .NET 10 Desktop Runtime. Historical Windows development
included WPF visual and restart checks; these are not acceptance of a final
release package on Windows 10 and Windows 11. The installer does not install
or load a macOS launch agent. macOS uninstall requires it to be unloaded but
preserves its plist unchanged. After uninstall/reinstall, inspect and bootstrap
the retained plist; if an older uninstaller removed it, recreate it using the
[agent installation commands](supervision.md#install). Release users reinstall
with `./tuna-install install` from the new archive, not checkout build commands.
See [supervision](supervision.md#upgrade-and-uninstall) for explicit restart and
permanent-removal steps.

Moving from a prerelease to `1.0.0` requires the
[first-release cutover](supervision.md#first-release-cutover): retire the old
binaries and database and start fresh. This is separate from publishing the
release.

Nothing is signed with a developer identity or notarized. Authenticate
`SHA256SUMS` before using it, check the exact seven payloads and verify their
provenance against this repository, workflow, tag and the tag's resolved
commit. The Sigstore bundle cannot attest itself. Replace `<V>` in the
appropriate example with the release version, without the leading `v`.
GitHub CLI 2.102.0 or newer is required because older versions can accept
an attestation from a different workflow with the expected path as a prefix
([GHSA-wjmr-j3rp-mh2g](https://github.com/cli/cli/security/advisories/GHSA-wjmr-j3rp-mh2g)).

### Quick check with ghr

Every attested asset has a `<asset>.sha256` checksum and a
`<asset>.sigstore.json` copy of the provenance bundle beside it, so
[`ghr`](https://github.com/cataggar/ghr) can verify a download on its own:

```text
ghr download boumenot/tuna@v<V>
ghr download boumenot/tuna/tuna-<V>-windows-x64.zip@v<V>
ghr download boumenot/tuna/tuna-skill-<V>.tar@v<V>
```

The first picks the archive for the current platform. Accept the download
only if `ghr` prints all four of `verified github sha256`, `verified sha256`,
`verified sigstore` and `verified github attestation`, and each identity is
`https://github.com/boumenot/tuna/.github/workflows/release.yml@refs/tags/v<V>`
with issuer `https://token.actions.githubusercontent.com`. A zero exit
status alone is not enough: `ghr` succeeds with weaker checks when a release
lacks provenance. This is build provenance, not code signing. The scripts
below also bind every asset to the tag's commit and check the exact asset set.

Tuna's own Windows executables are not Authenticode-signed. Some of the
ZIP's third-party NuGet DLLs (Google.Protobuf and Grpc.*) carry vendor
signatures with legacy PKCS#9 (non RFC 3161) timestamps, which `ghr` 0.10.5
rejects before its attestation step.
For the Windows ZIP, add `--skip-authenticode` and still require all four
lines and the identity above (upstream: cataggar/ghr#270).

### macOS and Linux (Bash)

Run in an empty download directory with GitHub CLI 2.102.0 or newer installed:

```bash
set -euo pipefail
gh_version="$(gh --version)" || { echo 'Cannot run gh --version' >&2; exit 1; }
if ! printf '%s\n' "$gh_version" | awk '
  NR == 1 {
    split($3, v, "[.]")
    if ($1 != "gh" || $2 != "version" ||
        $3 !~ /^[0-9]+\.[0-9]+\.[0-9]+$/ ||
        v[1] < 2 || (v[1] == 2 && v[2] < 102)) exit 1
    valid = 1
  }
  END { if (!valid) exit 1 }
'; then
  echo 'GitHub CLI 2.102.0 or newer is required' >&2
  exit 1
fi
repo='boumenot/tuna'
tag='v<V>'
version="${tag#v}"
bundle="tuna-${version}.sigstore.json"
workflow="$repo/.github/workflows/release.yml"
gh release download "$tag" -R "$repo"
commit="$(gh api "repos/$repo/commits/$tag" --jq .sha)"
case "$commit" in
  *[!0-9a-f]*|'') echo 'Invalid tag commit' >&2; exit 1 ;;
esac
if [ "${#commit}" -ne 40 ] && [ "${#commit}" -ne 64 ]; then
  echo 'Invalid tag commit' >&2
  exit 1
fi
verify() {
  gh attestation verify "$1" -R "$repo" --bundle "$bundle" \
    --signer-workflow "$workflow" --source-ref "refs/tags/$tag" \
    --source-digest "$commit"
}
verify SHA256SUMS
assets=(
  "tuna-${version}-linux-x64.spdx.json"
  "tuna-${version}-linux-x64.tar.gz"
  "tuna-${version}-macos-arm64.spdx.json"
  "tuna-${version}-macos-arm64.tar.gz"
  "tuna-${version}-windows-x64.spdx.json"
  "tuna-${version}-windows-x64.zip"
  "tuna-skill-${version}.tar"
)
names="$(awk 'NF != 2 || length($1) != 64 || $1 !~ /^[0-9a-f]+$/ { exit 1 } { print $2 }' SHA256SUMS)" || {
  echo 'Malformed SHA256SUMS' >&2; exit 1;
}
expected="$(printf '%s\n' "${assets[@]}")"
[ "$names" = "$expected" ] || { echo 'Unexpected checksum subjects' >&2; exit 1; }
if command -v sha256sum >/dev/null; then
  sha256sum -c SHA256SUMS
else
  shasum -a 256 -c SHA256SUMS
fi
for asset in "${assets[@]}"; do verify "$asset"; done
```

### Windows (PowerShell)

Run in an empty download directory with GitHub CLI 2.102.0 or newer installed:

```powershell
$ErrorActionPreference = 'Stop'
$GhVersion = (& gh --version | Out-String)
$GhMatch = [regex]::Match($GhVersion, '^gh version ([0-9]+)\.([0-9]+)\.([0-9]+)(?:\s|$)')
if ($LASTEXITCODE -ne 0 -or -not $GhMatch.Success -or
    [int]$GhMatch.Groups[1].Value -lt 2 -or
    ([int]$GhMatch.Groups[1].Value -eq 2 -and [int]$GhMatch.Groups[2].Value -lt 102)) {
  throw 'GitHub CLI 2.102.0 or newer is required'
}
$Repo = 'boumenot/tuna'
$Tag = 'v<V>'
$Version = $Tag.Substring(1)
$Bundle = "tuna-$Version.sigstore.json"
$Workflow = "$Repo/.github/workflows/release.yml"
& gh release download $Tag -R $Repo
if ($LASTEXITCODE -ne 0) { throw 'Release download failed' }
$Commit = (& gh api "repos/$Repo/commits/$Tag" --jq '.sha' | Out-String).Trim()
if ($LASTEXITCODE -ne 0 -or $Commit -cnotmatch '^(?:[0-9a-f]{40}|[0-9a-f]{64})$') {
  throw 'Cannot resolve the tag to a commit'
}
function Test-Provenance([string] $File) {
  & gh attestation verify $File -R $Repo --bundle $Bundle `
    --signer-workflow $Workflow --source-ref "refs/tags/$Tag" `
    --source-digest $Commit
  if ($LASTEXITCODE -ne 0) { throw "Provenance verification failed: $File" }
}
Test-Provenance 'SHA256SUMS'
$Expected = @(
  "tuna-$Version-linux-x64.spdx.json"
  "tuna-$Version-linux-x64.tar.gz"
  "tuna-$Version-macos-arm64.spdx.json"
  "tuna-$Version-macos-arm64.tar.gz"
  "tuna-$Version-windows-x64.spdx.json"
  "tuna-$Version-windows-x64.zip"
  "tuna-skill-$Version.tar"
)
$Lines = @(Get-Content -LiteralPath 'SHA256SUMS')
if ($Lines.Count -ne $Expected.Count) { throw 'Unexpected checksum count' }
$Seen = @{}
foreach ($Line in $Lines) {
  $Match = [regex]::Match($Line, '^([0-9a-f]{64})  ([^/\\]+)$')
  if (-not $Match.Success) { throw 'Malformed SHA256SUMS' }
  $Hash = $Match.Groups[1].Value
  $Name = $Match.Groups[2].Value
  if ($Expected -cnotcontains $Name -or $Seen.ContainsKey($Name)) {
    throw "Unexpected or duplicate checksum: $Name"
  }
  $Seen[$Name] = $true
  if (-not (Test-Path -LiteralPath $Name -PathType Leaf)) {
    throw "Missing asset: $Name"
  }
  if ((Get-FileHash -LiteralPath $Name -Algorithm SHA256).Hash.ToLowerInvariant() -cne $Hash) {
    throw "Checksum mismatch: $Name"
  }
}
foreach ($Name in $Expected) {
  if (-not $Seen.ContainsKey($Name)) { throw "Missing checksum: $Name" }
  Test-Provenance $Name
}
```

`gh release download` does not set the macOS quarantine attribute; a browser
download does, and Gatekeeper then blocks the ad-hoc-signed executables until
`xattr -dr com.apple.quarantine` is run on the verified, extracted directory.

### Release process

1. Confirm CI passed on the `master` commit you intend to release. With
   separate release authorization, create the annotated tag `v<V>` on that
   commit and push just that tag (`git push origin v<V>`). No version-bump
   commit or PR is needed.
2. The workflow's macOS, Windows and Ubuntu 26.04 jobs run the full
   [CI gates](development-lifecycle.md#continuous-integration) from the tag with a fresh, uncached
   toolchain and stamp the validated version into the artifacts. Then
   `package release` checks that `tuna`, the monitor and `tuna-install`
   report `<V>+<12-digit commit>` for the tag's commit. The macOS short
   bundle version and .NET project version omit the build metadata;
   `BUILD-INFO.json` records the version and full commit separately.
   Packaging also refuses a dirty checkout, a
   `tuna` binary whose embedded `vcs.revision` is not the commit or is
   `vcs.modified`, artifacts that differ from the `check all` receipt, and
   any executable linking a Nix store library (macOS) or whose ELF
   interpreter is not `/lib64/ld-linux-x86-64.so.2` or names a Nix store path
   (Linux). Archives, SBOMs and
   the skill tar are byte-reproducible for the same build outputs.
3. An Ubuntu job (the only one with `contents: write`, `id-token: write` and
   `attestations: write`) checks the tag again, requires all three platforms'
   skill tars to be identical, writes `SHA256SUMS`, attests that manifest
   and all seven payloads, writes each asset's `.sha256` and `.sigstore.json`
   sidecars, verifies their provenance using GitHub CLI 2.102.0 or newer
   against each per-asset bundle and runs `release stage`.
4. `release stage` creates a **draft prerelease**. It never publishes,
   refuses an observed published release and never intentionally replaces a
   reviewable draft. Assets are uploaded to a draft titled
   `v<V> (staging: incomplete, do not publish)`, verified against GitHub's
   SHA-256 digests, and only then retitled `v<V>`. A rerun after a crash
   deletes only a still-incomplete staging draft; an identical reviewable
   draft is accepted unchanged; any other draft or a moved tag stops the run.
   This protocol is model checked in
   [docs/model](model/README.md#release-publication), subject to the
   limitations described there.
5. **Do not edit or publish any draft for the tag while staging is running.**
   GitHub does not support conditional release updates or deletion, so a
   concurrent edit or publication can race the workflow's checks. After it
   completes, confirm that the latest tag-push Release workflow run for the
   tag succeeded, its `Attest and stage draft` job succeeded, and its commit
   matches the tag before reviewing and manually publishing the draft.
   A final title alone is not evidence of success, and a manual-dispatch
   rehearsal never stages. If finalization fails, the workflow attempts to
   mark the draft incomplete, but a crash, API error or concurrent change may
   prevent that. Inspect failed or cancelled runs and drafts before retrying.
   To redo a version, delete its draft (never a published release) or release
   a new version.

Manual dispatch (`workflow_dispatch`) is a rehearsal: choose the branch and
pass a fake tag in the `tag` input (for example, `v99.0.0-rc.1`). It builds
and checks the stamped packages and uploads them as workflow artifacts, but
creates no tag and stages nothing. Ordinary pull request CI also runs
`package release`, using the neutral `0.0.0-dev` version and the checkout's
commit. A development build from an edited or untracked checkout reports
`0.0.0-dev+<12-digit commit>.dirty` and cannot be packaged.

## Linux archive

On Ubuntu 26.04 x64, `tuna-install` is compiled with the upstream Dart SDK
pinned in `tool/linux-toolchain.json` (installed by
`tool/setup-linux-dart.sh`, which verifies its SHA-256), not the Nix one, so
both shipped ELF executables use the system loader. The archive targets
Ubuntu 26.04 LTS x64 with a systemd user manager; hosted CI installs and
exercises it as a disposable account on every pull request and release
build. Native-hardware gaps are tracked in
[#114](https://github.com/boumenot/tuna/issues/114).

Recommended repository settings, not applied by this repository: a tag
ruleset restricting who may create `v*` tags, and immutable releases so a
published release's assets and tag cannot change.

## Known issue: Windows

The default port 49783 lies inside Windows' default dynamic port range
(49152–65535), and Hyper-V, WSL or Docker can reserve it, as on some hosted
CI images. If the broker cannot listen, installation reports a readiness
failure and the logon task keeps retrying on the same port; it does not
discover another port. Inspect the exclusion and the service log:

```powershell
netsh interface ipv4 show excludedportrange protocol=tcp
Get-Content "$env:LOCALAPPDATA\Tuna\service.log" -Tail 50
& "$env:LOCALAPPDATA\Tuna\bin\tuna.exe" status --port 49783
```

Do not bypass the shared broker. Changing task or shared broker settings
requires separate authorization, draining work and matching client ports;
see [Windows supervision](supervision.md#windows). Changing the default is a
contract change and is not part of this release.

Windows development and WPF visual/restart checks have been performed
historically, and packaging was rehearsed on GitHub-hosted Windows Server
2025. Neither proves final-release installation, restart or visible-monitor
acceptance on Windows 10 and Windows 11.
