#!/bin/bash
# Installs the upstream Dart SDK pinned in tool/linux-toolchain.json into a
# new directory, verifying the archive's SHA-256. Linux release packaging
# compiles tuna-install with it: the Nix Dart runtime links Nix store
# libraries and would not start on a clean Ubuntu host.
set -euo pipefail

if [[ $# -ne 1 ]]; then
  echo 'Usage: tool/setup-linux-dart.sh <new-sdk-directory>' >&2
  exit 2
fi
destination=$1
if [[ -e $destination || -L $destination ]]; then
  echo "$destination already exists; choose a new directory." >&2
  exit 1
fi
if [[ $(uname -sm) != 'Linux x86_64' ]]; then
  echo 'The pinned Dart SDK is for Linux x64.' >&2
  exit 1
fi
for command in curl jq sha256sum unzip; do
  if ! command -v "$command" >/dev/null; then
    echo "$command is required." >&2
    exit 1
  fi
done

manifest="$(cd "$(dirname "$0")" && pwd)/linux-toolchain.json"
version="$(jq -er '.versions.dart' "$manifest")"
hash="$(jq -er '.sha256.dart' "$manifest")"
url="https://storage.googleapis.com/dart-archive/channels/stable/release/$version/sdk/dartsdk-linux-x64-release.zip"

parent="$(dirname "$destination")"
mkdir -p "$parent"
work="$(mktemp -d "$parent/.dart-sdk-setup.XXXXXX")"
trap 'rm -rf "$work"' EXIT

curl --fail --silent --show-error --location --retry 3 -o "$work/dart.zip" "$url"
echo "$hash  $work/dart.zip" | sha256sum --check --quiet
unzip -q "$work/dart.zip" -d "$work/extract"
reported="$("$work/extract/dart-sdk/bin/dart" --version 2>&1)"
if [[ $reported != *"Dart SDK version: $version "* ]]; then
  echo "Unexpected Dart SDK: $reported" >&2
  exit 1
fi
mv -T "$work/extract/dart-sdk" "$destination"
echo "Installed Dart $version at $destination"
