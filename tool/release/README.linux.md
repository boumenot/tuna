# Tuna {{version}} ({{platform}})

Tuna is a machine-wide heavy-work broker and runner. This archive holds the
`tuna` runner/broker validated by one `check all` run of the tagged commit
(see `BUILD-INFO.json`) and `tuna-install`, which installs exactly that runner
with the same safeguards as a checkout's `dart tool/dev.dart install all`.
There is no Linux monitor. It targets Ubuntu 26.04 LTS x64 with a systemd
user manager. Source, issues and full documentation:
https://github.com/boumenot/tuna.

Nothing here is code-signed by a developer identity;
verify the download before installing.

## Verify

Download with the GitHub CLI, then authenticate `SHA256SUMS`, check its
seven payload hashes and verify the provenance of each payload. The Sigstore
bundle cannot attest itself.

{{verification}}

After extracting, compare `sha256sum tuna/tuna` with the `tuna/tuna` entry in
`validated-apps.json`, and check `BUILD-INFO.json` names the tagged commit.

## Install

Drain work so no runners remain; `tuna-install` refuses any other `tuna`
process, such as a runner or a manually started broker, and changes nothing
then. It stops and restarts a broker that its own unit supervises.

`./tuna-install install` installs `~/.local/bin/tuna` and writes, enables and
starts the systemd user unit
`~/.config/systemd/user/com.github.boumenot.tuna.service`, which runs
`tuna service --port 49783` and appends to `~/.local/state/tuna/service.log`.
Broker data is in `~/.local/state/tuna`. Lingering is not enabled: when the
account's last session ends, the user manager stops the broker and runners'
contained jobs. An existing unit is preserved; units with drop-ins or
sandboxing directives are refused.

## Upgrade and rollback

Drain work and run `tuna-install install` from the new directory. For the
first stable cutover from any prerelease, fully drain queued and running jobs
and follow
https://github.com/boumenot/tuna/blob/v{{version}}/docs/supervision.md#first-release-cutover
before running the installer. Retire all prerelease binaries and discard
the old database offline; 1.0.0 starts fresh and takes no reset backup.
For compatible released protocol ranges, run `tuna maintenance begin --wait`
first and `tuna maintenance end` afterwards to keep queued runners waiting
through the swap. If running jobs outlast its ten-minute drain deadline, the
broker restores the previous mode and the command exits 75 naming them; retry
later or pass a longer `--deadline`. The installer refuses a live swap unless the new broker
supports the installed broker's entire protocol range. It replaces the
runner atomically and restores the previous one if replacement fails. Broker
data and logs are kept. To roll back, do the same from an older directory;
an older broker refuses a database written by a newer schema.

## Uninstall

`tuna-install uninstall` stops, disables and removes the unit and removes the
runner after the same checks, and keeps broker data and logs.
