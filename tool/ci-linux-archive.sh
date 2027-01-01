#!/bin/bash
# Installs and exercises the packaged Linux release archive as a disposable
# account in a GitHub-hosted Ubuntu 26.04 job, outside the Nix shell and with
# a minimal environment: no repository checkout, Nix, Go or Dart. Run it
# after tool/ci-linux.sh, whose broker must no longer hold port 49783.
# See docs/releases.md#linux-archive; never run this on a developer or
# self-hosted machine.
set -euo pipefail

if [[ ${GITHUB_ACTIONS:-} != true ||
  ${RUNNER_ENVIRONMENT:-} != github-hosted ||
  ${RUNNER_OS:-} != Linux || ${RUNNER_ARCH:-} != X64 ||
  -z ${RUNNER_TEMP:-} ]]; then
  echo 'The archive smoke requires a disposable GitHub-hosted Linux x64 job.' >&2
  exit 1
fi
if [[ -n ${IN_NIX_SHELL:-} ]]; then
  echo 'Run the archive smoke outside the Nix shell.' >&2
  exit 1
fi

root="$(cd "$(dirname "$0")/.." && pwd)"
shopt -s nullglob
archives=("$root"/build/release/tuna-*-linux-x64.tar.gz)
if [[ ${#archives[@]} != 1 ]]; then
  echo "Expected one packaged Linux archive; found ${#archives[@]}." >&2
  exit 1
fi
archive="${archives[0]}"
name="$(basename "$archive" .tar.gz)"
echo "Archive: $name $(sha256sum "$archive" | cut -d' ' -f1)"

if curl --silent --max-time 2 http://127.0.0.1:49783/health >/dev/null; then
  echo 'Port 49783 is already serving; stop the CI broker first.' >&2
  exit 1
fi

user="tunaarchive$$"
sudo useradd --create-home --shell /bin/bash "$user"
uid="$(id -u "$user")"
home="$(getent passwd "$user" | cut -d: -f6)"
# The hosted image gives /home default ACLs, which new homes inherit and
# which override the umask (the broker refuses ACLs). A clean Ubuntu home
# has none, so remove them.
sudo setfacl --recursive --remove-all "$home"

# The hosted image installs Go in /usr/bin. Give the account a PATH of the
# system tools without any development toolchain.
tools="$(mktemp -d /tmp/tunaarchive-path.XXXXXX)"
chmod 0755 "$tools"
for tool in /usr/bin/*; do
  case "$(basename "$tool")" in
    go | go[0-9]* | gofmt | dart* | nix*) ;;
    *) ln -s "$tool" "$tools/" ;;
  esac
done

# Start from / so the account never inherits the runner's working directory.
as_user() {
  cd / && sudo -u "$user" env -i HOME="$home" USER="$user" LOGNAME="$user" \
    PATH="$tools" LANG=C.UTF-8 XDG_RUNTIME_DIR="/run/user/$uid" \
    DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$uid/bus" "$@"
}

cleanup() {
  local code=$?
  sudo stat -c '%a %U %n' "$home/.local" "$home/.local/state" \
    "$home/.local/state/tuna" 2>&1 || true
  if sudo test -f "$home/.local/state/tuna/service.log"; then
    echo '=== service.log ==='
    sudo cat "$home/.local/state/tuna/service.log" || true
  fi
  if [[ $code != 0 ]] && sudo test -x "$home/$name/tuna-install"; then
    as_user "$home/$name/tuna-install" uninstall || true
  fi
  sudo loginctl disable-linger "$user" || true
  sudo systemctl stop "user@$uid.service" || true
  sudo loginctl terminate-user "$user" 2>/dev/null || true
  sudo userdel --remove "$user" 2>/dev/null || true
  rm -rf "$tools"
  exit "$code"
}
trap cleanup EXIT

# Lingering only for this run, so the account's user manager is available
# without a login session. The account's runtime directory is private, so
# probe it as root.
sudo loginctl enable-linger "$user"
sudo systemctl start "user@$uid.service"
for _ in $(seq 60); do
  sudo test -S "/run/user/$uid/bus" && break
  sleep 0.5
done
if ! sudo test -S "/run/user/$uid/bus"; then
  echo "The user manager of $user did not start." >&2
  exit 1
fi

sudo install -o "$user" -m 0644 "$archive" "$home/$name.tar.gz"
as_user tar -xzf "$home/$name.tar.gz" -C "$home"

# shellcheck disable=SC2016 # Expanded by the disposable account's shell.
as_user /bin/bash -euo pipefail -c '
cd "$HOME"
/bin/sh -c '"'"'umask 077 && mkdir -p -- "$1"'"'"' sh "$HOME/probe/a"
mode="$(stat -c %a "$HOME/probe/a")"
rm -rf "$HOME/probe"
if [[ $mode != 700 ]]; then
  echo "The account home ignores umask 077 (mode $mode); clear its ACLs." >&2
  exit 1
fi
for tool in nix go dart; do
  if command -v "$tool" >/dev/null; then
    echo "Unexpected development tool on PATH: $(command -v "$tool")" >&2
    exit 1
  fi
done
directory="$HOME/$1"
# The README check: the runner matches the validation receipt.
hash="$(sha256sum "$directory/tuna/tuna" | cut -d" " -f1)"
grep -q "$hash" "$directory/validated-apps.json"
"$directory/tuna-install" --help >/dev/null
expected="${1#tuna-}"
expected="${expected%-linux-x64}"
build_version="$(jq -er .version "$directory/BUILD-INFO.json")"
commit="$(jq -er ".commit | select(test(\"^([0-9a-f]{40}|[0-9a-f]{64})$\"))" "$directory/BUILD-INFO.json")"
full_version="$expected+${commit:0:12}"
installer_version="$("$directory/tuna-install" --version)"
if [[ $build_version != "$expected" || $installer_version != "$full_version" ||
      $expected != "${2:-$expected}" || $commit != "${3:-$commit}" ]]; then
  echo "Archive, BUILD-INFO and installer build identities disagree." >&2
  exit 1
fi
unit=com.github.boumenot.tuna.service
tuna="$HOME/.local/bin/tuna"

ready() {
  for _ in $(seq 120); do
    "$tuna" status --port 49783 >/dev/null 2>&1 && return 0
    sleep 0.5
  done
  echo "The installed broker did not become ready." >&2
  return 1
}

exercise() {
  ready
  if [[ $("$tuna" version --json | jq -er .service_version) != "$full_version" ||
        $(curl --fail --silent --show-error --max-time 2 http://127.0.0.1:49783/health |
          jq -er .serviceVersion) != "$full_version" ]]; then
    echo "Installed runner or broker does not report $full_version." >&2
    return 1
  fi
  "$tuna" status --port 49783
  "$tuna" --port 49783 -- /bin/sh -c "test -n \"\$TUNA_JOB_ID\""
  # A nested runner inherits the job instead of queueing behind it.
  "$tuna" --port 49783 -- "$tuna" --port 49783 -- /bin/true
  code=0
  "$tuna" --port 49783 -- /bin/sh -c "exit 3" || code=$?
  if [[ $code != 3 ]]; then
    echo "Expected the runner to propagate exit 3; got $code." >&2
    exit 1
  fi
}

"$directory/tuna-install" install
systemctl --user is-enabled "$unit"
systemctl --user is-active "$unit"
exercise
echo "--- reinstall"
"$directory/tuna-install" install
exercise
echo "--- unit restart"
systemctl --user restart "$unit"
exercise
echo "--- uninstall"
"$directory/tuna-install" uninstall
if [[ -e $tuna || -e $HOME/.config/systemd/user/$unit ]]; then
  echo "Uninstall left the runner or unit behind." >&2
  exit 1
fi
if systemctl --user is-active --quiet "$unit"; then
  echo "The unit is still active after uninstall." >&2
  exit 1
fi
test -d "$HOME/.local/state/tuna"
' bash "$name" "${TUNA_BUILD_VERSION:-}" "${TUNA_BUILD_COMMIT:-}"
echo "Linux archive install smoke passed as disposable account $user."
