# Tuna {{version}} ({{platform}})

Tuna is a machine-wide heavy-work broker and runner. This archive holds the
apps validated by one `check all` run of the tagged commit (see
`BUILD-INFO.json`) and `tuna-install`, which installs exactly those apps with
the same safeguards as a checkout's `dart tool/dev.dart install all`.
Source, issues and full documentation: https://github.com/boumenot/tuna.

Nothing here is code-signed or notarized by a
developer identity; verify the download before installing.

## Verify

Download with the GitHub CLI (which, unlike a browser, does not mark files
for macOS Gatekeeper quarantine), then authenticate `SHA256SUMS`, check its
seven payload hashes and verify the provenance of each payload. The Sigstore
bundle cannot attest itself.

{{verification}}

A browser download on macOS is quarantined; after verifying it,
`xattr -dr com.apple.quarantine <extracted directory>` clears that.

## Install

Stop or drain any running broker, runners and the monitor first;
`tuna-install` refuses running or foreign installations and changes nothing
then.

- macOS 26+ on Apple Silicon: `./tuna-install install` installs
  `~/.local/bin/tuna` and `~/Applications/Tuna Monitor.app`. It does not
  create a login agent; to add one, run the agent commands in
  https://github.com/boumenot/tuna/blob/v{{version}}/docs/supervision.md#install
  from this directory (it contains `tool/render-tuna-launch-agent.sh`).
- Windows 10/11 x64: `.\tuna-install.exe install` installs
  `%LOCALAPPDATA%\Tuna\bin\tuna.exe` and the complete Windows monitor at
  `%LOCALAPPDATA%\Tuna\Monitor`, adds the bin directory to the user
  `PATH`, and registers and starts the per-user broker logon task on port
  49783. Known issue: 49783 lies in Windows' dynamic port range and may be
  reserved (for example by Hyper-V, WSL or Docker; check with
  `netsh interface ipv4 show excludedportrange protocol=tcp`). If the broker
  cannot listen, installation reports a readiness failure and its task keeps
  retrying on the same port; inspect `%LOCALAPPDATA%\Tuna\service.log`.
  The task does not discover another port. Changing shared broker or task
  configuration requires separate authorization and matching client ports;
  do not bypass the broker. Windows and WPF development checks have been
  performed, but they do not prove final-release acceptance on Windows 10
  and Windows 11. The WPF monitor requires .NET 10 Desktop Runtime (x64)
  and is not self-contained. Launch it from the Start menu (**Tuna Monitor**)
  or with `%LOCALAPPDATA%\Tuna\Monitor\TunaMonitor.exe` after the broker is
  ready; `install` creates that per-user shortcut and `uninstall` removes it.

Then install the verified `tuna` skill from `tuna-skill-{{version}}.tar` as
described in
https://github.com/boumenot/tuna/blob/v{{version}}/docs/skills.md#skill-release-asset.

## Upgrade and rollback

Drain work, stop the broker and monitor, and run `tuna-install install`
from the new version's directory. On macOS, stop the agent with
`launchctl bootout "gui/$(id -u)/com.github.boumenot.tuna"` (do not delete
its plist). After installation, inspect the retained configuration and run
`launchctl bootstrap "gui/$(id -u)" "$HOME/Library/LaunchAgents/com.github.boumenot.tuna.plist"`
to restart the broker, then confirm readiness in its log. If the plist is
missing (including after uninstall with an older release), recreate it using
the agent commands linked under Install above.
For the first stable cutover from any prerelease, fully drain queued and
running jobs and follow
https://github.com/boumenot/tuna/blob/v{{version}}/docs/supervision.md#first-release-cutover
before running the installer. Retire all prerelease binaries and discard
the old database offline; 1.0.0 starts fresh and takes no reset backup.
For compatible released protocol ranges, a broker with maintenance support
can instead run `tuna maintenance begin --wait`; quit the monitor, install, then run
`tuna maintenance end`. If running jobs outlast its ten-minute drain
deadline, the broker restores the previous mode and the command exits 75
naming them; retry later or pass a longer `--deadline`. The installer refuses a live swap unless the new
broker supports the installed broker's entire protocol range
(see docs/supervision.md). It replaces the apps atomically and restores the
previous ones if replacement fails. Broker data and logs are kept. To roll
back, do the same from an older release's directory; an older broker refuses
a database written by a newer schema.

## Uninstall

`tuna-install uninstall` removes the installed apps (on Windows also the
logon task) after the same checks, and keeps broker data and logs.
On macOS, unload the login agent first with the `launchctl bootout` command
above and quit the monitor. Uninstall refuses running apps or a loaded agent,
but preserves the agent plist unchanged, including custom options.
To reinstall, run `./tuna-install install` from the new archive and then
bootstrap the retained plist as above; installation does not load it.
For permanent removal, explicitly delete the unloaded
`~/Library/LaunchAgents/com.github.boumenot.tuna.plist` after uninstalling.
