# Broker supervision

This guide covers macOS (launchd) and [Windows](#windows) (Task Scheduler).

## macOS

The Tuna broker runs as one per-user launchd agent, independently of
terminals and the monitor. The renderer below creates a launchd property list
with `RunAtLoad`, `KeepAlive`, a 30-second restart throttle and a private
process umask. launchd retries a failed startup, including a port conflict or
bad storage; it never chooses another port. Inspect the error log and stop the
agent before correcting the cause.

The target is Apple Silicon macOS 26+. Development and isolated automated
checks have been run on macOS 26.7.3/arm64 with Xcode 27.2 and Go 1.27.3.
An isolated manual check covered installation, login startup, crash restart,
port conflict and retry, running-job recovery, same-build upgrade and
uninstall. A cross-version upgrade or rollback has not been verified.

The singleton lock is `broker.lock` under the OS account's home directory at
`Library/Application Support/tuna`, regardless of `$HOME`, `--port`
or `--data-dir`. Never remove or replace this file: doing so can split the
gate. The database and its `-wal` and `-shm` files must reside together on a
local filesystem supporting SQLite WAL and macOS `flock`; network filesystems
are unsupported. The broker creates new state directories with mode 0700 and
files with mode 0600, and refuses pre-existing state directories or storage
files with group/other mode permissions, symlinks, access control lists, and
files owned by another user. All ACLs are rejected conservatively, including
those that would not grant access.
It does not replace corrupt or incompatible storage. Check and repair any
reported permissions or corruption deliberately; do not delete the database,
WAL, shared-memory file or lock to make an error disappear.

Earlier builds used other lock locations (`--data-dir`, then
`Library/Application Support/heavy-lock/v2`). Stop every older broker before
using this version; brokers with different lock locations do not share a
singleton or a queue. See [migrating an earlier installation](#migrating-an-earlier-installation).

The service is unauthenticated: private files do not prevent other local
processes or browser origins from using its loopback APIs.

## Validated app installer

From a checkout, `dart tool/dev.dart install all` installs the unchanged app
artifacts produced by a successful, brokered `check all`. That check writes a
validation receipt for the host and artifact hashes; later build, test or
check commands invalidate it. The installer verifies the executable formats
and permissions, the macOS app plist and signature, and the Windows artifact
checksums before and after staging. It stages both apps before replacement
and rolls them back if replacement fails.

Installation and uninstall are deliberate deployment actions, separate from
building and testing. On macOS the installer does not stop or start the
broker, change login settings or alter broker data; stop the broker and
monitor first, then start the broker explicitly after installation. It
refuses running apps and legacy runner symlinks. On Windows it refuses a
running monitor or a runner other than its own supervised broker; its install
flow updates the per-user task and PATH as described below. Neither platform
installs test-only artifacts.

If a swap or rollback is interrupted, recovery directories may contain the
previous app pair. Keep the apps stopped, inspect and restore the matching
pair before retrying; do not delete recovery artifacts blindly. Uninstall
keeps broker state, logs and the singleton lock. An unavailable or
incompatible shared broker blocks build/test work; a first bootstrap or
cutover requires explicit coordinated authorization.

## Install

These are instructions, not an action performed by the build. Installing a
service or changing an existing one requires separate permission. Run in a
logged-in GUI session as the intended user, from this checkout. First build
and test all supported apps through the shared broker, then separately
authorize deployment, stop/drain any old broker and quit the monitor:

```sh
"$HOME/.local/bin/tuna" --port 49783 -- nix develop -c dart tool/dev.dart check all
nix develop -c dart tool/dev.dart install all
```

These install the validated runner at `~/.local/bin/tuna` and monitor at
`~/Applications/Tuna Monitor.app`; they do not install/load an agent. See the
[artifact and replacement safeguards](#validated-app-installer).
On a machine without a compatible running broker, first bootstrap/cutover
requires explicit coordinated authorization. Do not run heavy work unlocked.

The following installs a new agent only; it requires the installed runner
and refuses an existing agent configuration.
Choose another port if desired and use that same port explicitly for clients.
Paths containing spaces are supported. `$HOME` must be the OS account's normal
home for these installation paths.

```sh
set -eu
umask 077
label=com.github.boumenot.tuna
bin="$HOME/.local/bin/tuna"
state="$HOME/Library/Application Support/tuna"
plist="$HOME/Library/LaunchAgents/$label.plist"
log="$state/service.log"
port=49783
if [ ! -x "$bin" ] || [ -L "$bin" ]; then
  echo "Run install all first; the runner must be a regular executable." >&2
  exit 1
fi
if [ -e "$plist" ] || [ -L "$plist" ]; then
  echo "An agent configuration already exists; inspect it first." >&2
  exit 1
fi
launchctl print "gui/$(id -u)" >/dev/null
if launchctl print "gui/$(id -u)/$label" >/dev/null 2>&1; then
  echo "Agent already loaded; inspect it before proceeding." >&2
  exit 1
fi
mkdir -p -m 700 "$state" "$(dirname "$plist")"
: >> "$log"
sh tool/render-tuna-launch-agent.sh "$bin" "$log" "$port" > "$plist"
# Optional example: uncomment these four lines to set capacity 4 and disable backfill.
# plutil -insert ProgramArguments.4 -string --capacity "$plist"
# plutil -insert ProgramArguments.5 -string 4 "$plist"
# plutil -insert ProgramArguments.6 -string --backfill-limit "$plist"
# plutil -insert ProgramArguments.7 -string 0 "$plist"
plutil -lint "$plist"
launchctl bootstrap "gui/$(id -u)" "$plist"
launchctl print "gui/$(id -u)/$label"
tail -n 50 "$log"
```

Clients, the `tuna` skill and this agent use the same regular executable
at `~/.local/bin/tuna`; no extra symlink is needed.

The log must show `ready on 127.0.0.1:PORT`; `launchctl bootstrap` by itself
does not prove readiness. If startup fails, inspect the log, the selected port
and filesystem permissions. No service is started on demand by clients; use
`tuna --port PORT -- command ...` once the broker is ready.
Do not treat a GUI login agent as proof of availability in an SSH-only session.

Capacity defaults to an automatic value from the machine's processors and
memory (clamped to 2-8); `--capacity` accepts a
positive 32-bit integer. Use `tuna capacity N` to change capacity until the
next restart without draining or editing the launch agent. A lower capacity
does not release existing reservations; newly admitted weights are clamped
to the current capacity. `--load-limit PERCENT` sets the startup CPU sharing
limit (default 100); `tuna load-limit PERCENT` overrides it until restart.
Backfill defaults to 1; `--backfill-limit` accepts a
non-negative 32-bit integer and 0 disables backfill. Change startup arguments
only with separate authorization and after draining jobs; retain reservations
and state across restart.

## Upgrade and uninstall

### First-release cutover

Tuna 1.0.0 starts with storage schema 1 and wire protocol 1 (minimum 1).
This is not an in-place upgrade from a prerelease. The release candidates
use protocol 2 and cannot talk to 1.0.0 clients or brokers. An older
development build also used the number 1, so the numeric handshake alone
cannot detect it. Retire **all** prerelease brokers, runners and monitors.

Finish or cancel all queued and running jobs, verify that no reservations
remain, and stop the old clients and supervised broker so the old broker
cannot restart. Maintenance quiescence alone leaves queued runners waiting.
Before installing or starting 1.0.0, clear the prerelease `broker.db` and
its `broker.db-wal` and `broker.db-shm` sidecars from the
[configured data directory](usage.md). Do not remove the
machine-wide singleton lock or service configuration. The operator discards
the prerelease state offline; Tuna neither deletes it nor makes a reset
backup. Job history is empty and queue settings start at their defaults.
Install the 1.0.0 components together, then verify `/health` reports service `1.0.0`,
schema `1`, protocol `1`, minimum `1`, and readiness. Do not point a
prerelease binary at the new database.

### Upgrades between released versions

For compatible protocol ranges, a broker that supports maintenance can
upgrade without draining the queue:

```sh
tuna maintenance begin --wait     # block admission; wait for running jobs
nix develop -c dart tool/dev.dart install all
tuna maintenance end              # restore the previous queue mode
```

`maintenance begin --wait` returns once maintenance is quiescent: no
reservation remains. Queued runners stay attached and keep their places. If
running jobs still hold reservations after the drain deadline (ten minutes by
default; `--deadline DURATION` changes it, `--deadline 0` waits without one),
the broker restores the previous queue mode, nothing is changed, and the
command exits 75 naming the jobs it waited on; retry after they finish or
with a longer deadline. `tuna status` shows what the drain is waiting on.
Quit the monitor first. `install all` asks the installed `tuna` for broker
status and compares the installed and replacement executables' protocol
ranges. It refuses a live swap if either range is unavailable or the new
range does not contain the entire old range. With quiescent maintenance and
the agent loaded it tolerates waiting runners, boots the agent out, waits up
to 60 seconds until the old broker process has exited and launchd has
unloaded the job (a stopping broker closes its port first), replaces the
apps, bootstraps the same plist and waits for readiness. If the old broker
does not exit in time, nothing is replaced; the installer bootstraps the
previous broker once it has exited, or reports the `launchctl bootstrap`
command to run after inspection. It re-checks
quiescence before stopping the broker and refuses if it was lost.
Maintenance is durable, so the new broker starts in maintenance; the waiting
runners reconnect (they wait up to 30 minutes after a maintenance or shutdown
notice) and run after `tuna maintenance end`. A running executable that
cannot be removed is renamed to `.tuna-retired-*` and swept by the next
install.

The new broker migrates the database on start, after a
[pre-migration backup](storage.md#pre-migration-backups). If the new broker
fails to start after a schema change, the installer does not restart the
old executable against a migrated database; it leaves the new one stopped
and keeps the install artifacts.

Otherwise do not upgrade while jobs are queued or running. The isolated crash-recovery
check below does not establish that a live upgrade is safe. Preserve the
database and all sidecars. After a separately authorized upgrade and a new
gated build, stop the job with
`launchctl bootout "gui/$(id -u)" "$plist"`, save the previous executable,
replace it atomically, and bootstrap the same plist again. `install all`
refuses a running broker or monitor; it does not perform the bootout/bootstrap
steps. For example, with
the variables above still set:

```sh
set -eu
if [ -e "$bin.previous" ] || [ -L "$bin.previous" ]; then
  echo "Upgrade artifact already exists; inspect it first." >&2
  exit 1
fi
cp -p "$bin" "$bin.previous"
nix develop -c dart tool/dev.dart install all
launchctl bootstrap "gui/$(id -u)" "$plist"
launchctl print "gui/$(id -u)/$label"
tail -n 50 "$log"
```

Before upgrading, also preserve the matching old monitor bundle if a rollback
after service startup may be needed. If the artifact replacement fails, the
installer restores both old apps; do not bootstrap after a failed install.
If new service startup fails, boot out the agent before restoring the saved
executable and matching monitor, and investigate the log. Database schema
changes may make rollback unsafe;
do not assume an older executable can read a newer database. Back up state
only with the broker stopped and retain the database and sidecars together.

To uninstall after separate authorization, drain jobs, unload the agent and
quit the monitor, then remove the runner and monitor:

```sh
launchctl bootout "gui/$(id -u)" "$plist"
nix develop -c dart tool/dev.dart uninstall all
```

`uninstall all` refuses, without removing anything, while `tuna` or
`TunaMonitor` is running, while the agent is still loaded, when recovery
artifacts (`.tuna-install-*`/`.tuna-uninstall-*`) exist, when an app component
is a symlink, or when a bundle's identifier is not
`com.boumenot.tuna-monitor`. Absent app components are
skipped. It holds the same `~/.local/bin/.tuna-install.lock` as
`install all`, so the two never interleave. It moves each component into a sibling `.tuna-uninstall-*`
directory and restores them all if any move fails; if a rollback is
interrupted, restore the retained component from that directory before
retrying.

The agent plist is preserved unchanged, including custom arguments; uninstall
neither verifies nor removes it. To reinstall from a checkout, run the brokered
`check all` and then `install all`. Release users instead run
`./tuna-install install` from the new extracted archive; no checkout or build
commands are needed. Inspect the retained plist (in particular its runner path
and options), then restart explicitly:

```sh
launchctl bootstrap "gui/$(id -u)" "$plist"
launchctl print "gui/$(id -u)/com.github.boumenot.tuna"
tail -n 50 "$log"
```

Confirm `ready on 127.0.0.1:PORT` in the log. Installation does not load the
agent. If its plist is missing, including after uninstalling with an older
release, recreate it using the [install](#install) agent commands; an extracted
macOS archive includes `tool/render-tuna-launch-agent.sh`.
For permanent removal, explicitly delete the unloaded
`~/Library/LaunchAgents/com.github.boumenot.tuna.plist` after uninstalling.

This leaves state, logs and the singleton lock intact. Do not unlink the lock.
The optional `$bin.previous` backup and PATH are also retained. Removing
state is a separate, deliberate step once no broker is running.

## Migrating an earlier installation

Earlier builds installed the agent `com.github.boumenot.heavy-lock.tuna`
running `~/Library/Application Support/heavy-lock/bin/tuna`, with state in
`~/Library/Application Support/heavy-lock/v2`. The current build changes the
contract identity (`tuna`, service version 3), the REST paths
(no `/v1` prefix), the default state and lock directory and the agent label,
so old and new runners, brokers and monitors refuse each other and must be
replaced together. History is not migrated; the new broker starts with an
empty database. With separate authorization, once no jobs are queued or
running:

1. `launchctl bootout "gui/$(id -u)/com.github.boumenot.heavy-lock.tuna"` and
   move its plist out of `~/Library/LaunchAgents`.
2. Quit any running Tuna Monitor.
3. Obtain explicit authorization for the bootstrap build/test while no
   compatible shared broker exists; the normal heavy gate and any freeze
   cannot be bypassed implicitly. Produce the new validated app set with
   `check all`.
4. Inspect and deliberately remove the old `~/.local/bin/tuna` symlink
   (never its target or broker state) with separate permission, run
   `install all`, and create the new agent with the [install](#install)
   commands above. An agent already pointing at an older executable needs
   separately authorized reconfiguration to `~/.local/bin/tuna`.
5. Verify new broker readiness, then relaunch the newly installed matching
   monitor.

The old state directory, including its lock and database, is left untouched;
archive or remove it only deliberately, after the old broker has stopped.

## Manual launchd check

With separately authorized changes, use an isolated test macOS user/GUI
session with no existing Tuna service or real workloads. Install the agent
above, log out and back in, and confirm launchd reports the job and the log
shows readiness on the selected port. In that session, set the variables from
the installation commands again and inspect
`launchctl print "gui/$(id -u)/$label"` to identify the isolated broker PID. With explicit
permission to terminate that test process, run `kill -ABRT <isolated-broker-pid>`
with that exact PID; confirm a different PID and a new readiness line appear.

Run `launchctl bootout "gui/$(id -u)" "$plist"`. In a separate terminal in
this checkout start the test listener with
`nix develop -c python3 -m http.server "$port" --bind 127.0.0.1`; leave it
running. Bootstrap the agent with `launchctl bootstrap "gui/$(id -u)" "$plist"`
and inspect `tail -n 50 "$log"`: it must report the port conflict, with no
readiness on another port. Stop the test listener with Ctrl+C, wait at least
30 seconds for the retry, and confirm the original port becomes ready. Finally
uninstall the isolated agent. Record the actual host, commands, results and
any failures.

On November 26, 2026, the user ran a separately authorized check on
macOS 26.7.3/arm64 in the `tunatest` account's logged-in GUI domain. Commands
ran through `sudo /bin/launchctl asuser 502 /usr/bin/sudo -iu tunatest` on
port 49790. Installation, logout/login startup and crash restart passed. An
`nc -lk 127.0.0.1 49790` listener produced the expected port-conflict error;
launchd retried successfully after the listener was released.

A running `/bin/sleep 120` survived a broker crash with the same process ID
and attempt number, then finished with exit code 0. A same-build upgrade and
uninstall passed; the check did not exercise a version change or rollback.
The test removed its agent and upgrade backup but retained its database,
singleton lock, logs and results. Detailed results are recorded in
[#17](https://github.com/boumenot/heavy-lock/issues/17).

## Windows

On Windows x64 the broker is supervised by one per-user Task Scheduler task
running `tuna.exe supervise`; see the
[decision](technical-decisions.md#windows-broker-supervision). The task
`com.github.boumenot.tuna-<account SID>` starts at logon, runs only while
the user is logged on, and has an independent one-minute repeating trigger
that restarts a dead supervisor even before the next logon. `IgnoreNew`
leaves a running supervisor alone. The supervisor restarts `tuna service`
after any exit, at most once per 30 seconds, on the same port, and appends
its output to `%LOCALAPPDATA%\Tuna\service.log` (rotated to `service.log.1`
above 8 MiB).
State, the database and `broker.lock` stay in the account's Local AppData
`Tuna` directory; never remove or replace the lock.

### Windows install and upgrade

Installation is deliberate and requires separate deployment authorization.
From this checkout, in the pinned [Windows toolchain](development.md#windows-x64-development)
environment, as the intended logged-on user:

```powershell
& "$env:LOCALAPPDATA\Tuna\bin\tuna.exe" --port 49783 -- dart .\tool\dev.dart check all
dart .\tool\dev.dart install all
```

A first install, with no compatible shared broker for the brokered check,
needs explicit bootstrap authorization; do not run heavy work unlocked.
`install all` validates the runner and Windows monitor artifacts and inspects
the task and processes before staging and changing the installation. It
refuses, without stopping anything, when `TunaMonitor.exe` runs, any other
`tuna.exe` runs (runners holding queued or running jobs, manually started
brokers, control commands), or a task with its name runs something else.
Let jobs drain and exit the monitor from its notification-area menu first;
closing its window only hides it.

For compatible protocols, to upgrade without draining, run `tuna maintenance begin --wait` first and
`tuna maintenance end` after `install all`. If running jobs outlast the drain
deadline (ten minutes by default), the broker restores the previous mode and
the command exits 75 naming them; retry later or pass a longer `--deadline`. When broker status reports
quiescent maintenance and the task is running, `install all` tolerates
runners waiting in the queue and waits only for the broker processes to
exit; the waiting runners reconnect to the new broker, which stays in
maintenance. A running `tuna.exe` that cannot be deleted is renamed to
`.tuna-retired-*` beside it and removed by a later install.
The [first-release cutover](#first-release-cutover) requires a full drain
and fresh state on Windows too.

It then disables the existing task (so its repetition cannot relaunch the old
executable) and stops it, terminating the supervisor and, through its
kill-on-close job, the broker. It waits up to 30 seconds for every `tuna.exe` to
exit, rechecks that the monitor remains stopped, then replaces
`%LOCALAPPDATA%\Tuna\bin\tuna.exe` and `%LOCALAPPDATA%\Tuna\Monitor`.
It registers the task if it does not exist (an existing task definition is kept), adds the `bin`
directory to the user `PATH`, enables and starts the task and waits up to 60
seconds for `ready on 127.0.0.1:PORT` in the log. If staging or replacement
fails, the task is returned to its previous enabled and running state. If readiness times out, the command fails; the
supervisor keeps retrying, so inspect the log and stop the task if needed.
New terminals see the `PATH` change. Finally it creates or replaces the
per-user Start menu shortcut
`%APPDATA%\Microsoft\Windows\Start Menu\Programs\Tuna Monitor.lnk`, which
launches the installed `TunaMonitor.exe` with its icon and the monitor's
AppUserModelID `Tuna.Monitor`, so taskbar grouping and pinning match the
running monitor. Reinstalling rewrites the same shortcut, correcting a stale
target.

Use `tuna capacity N` or `tuna load-limit PERCENT` for runtime-only changes.
To change persistent startup options such as `--capacity`, `--load-limit`
or the port, edit the task's
arguments after `supervise --log "..."` in Task Scheduler with separate
authorization, after draining jobs; clients must use the same port. To
replace the task with the default definition, uninstall and install again.
This is also necessary to add the repeating time trigger to an earlier
logon-only task; save any customized task options first.

### Windows uninstall

After draining jobs, exiting the monitor and obtaining separate authorization:

```powershell
dart .\tool\dev.dart uninstall all
```

This disables and stops the task, moves `tuna.exe` and the verified monitor
directory to sibling `.tuna-uninstall-*` directories, removes the user `PATH`
entry and unregisters the task last; if removal fails it restores the apps,
`PATH` entry and the task's previous enabled and running state. A task left
without its runner is still removed. It then removes the Start menu shortcut
if it launches the installed monitor; a shortcut with that name that launches
anything else is kept and reported. It keeps broker state, logs, `broker.lock`, any
`tuna.exe.previous` backup and the `bin` directory with its installer lock.
It refuses, without changing anything, running monitors, the same unsupervised
`tuna.exe` processes and mismatched task as install, and `.tuna-install-*`/
`.tuna-uninstall-*` recovery artifacts.

### Inspecting the Windows broker

```powershell
$task = "com.github.boumenot.tuna-$([Security.Principal.WindowsIdentity]::GetCurrent().User.Value)"
Get-ScheduledTask -TaskPath '\' -TaskName $task | Select-Object State, @{n='Arguments';e={$_.Actions.Arguments}}
Get-ScheduledTaskInfo -TaskPath '\' -TaskName $task
Get-CimInstance Win32_Process -Filter "Name='tuna.exe'" | Select-Object ProcessId, ParentProcessId, CommandLine
Get-Content "$env:LOCALAPPDATA\Tuna\service.log" -Tail 50
```

The broker is the `tuna.exe service` process whose parent is the
`tuna.exe supervise` process. `Stop-ScheduledTask -TaskPath '\' -TaskName $task`
stops both until the next logon or minute repetition; `Disable-ScheduledTask`
keeps it stopped.

### Manual Windows check

Automated checks cover the supervisor's restart throttle, log rotation and
kill-on-close containment (terminating a real supervisor process kills its
broker), task definition rendering, and the installer's inspection,
sequencing, rollback, `PATH` and uninstall logic with fakes. They do not
register a task, log on, or change `PATH`.

On November 28, 2026, an authorized Windows x64 check covered install,
broker and supervisor crash restart, a running job surviving a broker crash,
refusal to upgrade while that job ran, a same-build upgrade, port conflict
and retry, and uninstall/reinstall with state retained. A refreshed
environment resolved the installed executable, and the existing monitor
reconnected. Actual logoff/logon, a newly opened terminal, console
appearance, and a cross-version supervised upgrade or rollback were not
checked; see [#72](https://github.com/boumenot/tuna/issues/72).

To repeat the following checks, use a logged-on Windows x64 account without
real workloads, with separate authorization, and record the host, commands
and results:

1. **Install.** Run the install commands above. Pass: exit 0, `Broker ready
   on 127.0.0.1:49783`, the task exists with `ExecutionTimeLimit` `PT0S`
   (`(Get-ScheduledTask -TaskPath '\' -TaskName $task).Settings.ExecutionTimeLimit`),
   and a new terminal resolves `tuna` via `Get-Command tuna`, and the Start
   menu lists **Tuna Monitor**, which launches the monitor.
2. **Logon.** Sign out and back in. Pass: without opening a terminal, the
   log gains a new readiness line and `tuna --port 49783 -- cmd /c echo ok`
   prints `ok`. Note whether a console window flashed.
3. **Crash restart.** Find the broker PID with the inspection commands, then
   with permission `Stop-Process -Id <broker-pid>`. Pass: within about 30
   seconds a different `tuna.exe service` PID and a new readiness line
   appear; the supervisor PID is unchanged. Repeat on the supervisor PID and
   confirm both return within about a minute.
4. **Job survives a broker crash.** Start
   `tuna --port 49783 -- powershell -NoProfile -Command "Start-Sleep 90; exit 0"`
   in another terminal, kill the broker PID as in step 3, and confirm the job
   exits 0 after the broker restarts.
5. **Upgrade while a job runs.** With a job from step 4 running, run
   `dart .\tool\dev.dart install all` after a new `check all`. Pass: it
   refuses and names the runner PID; the job and broker are unaffected and
   finish normally. Then upgrade with no jobs running. Pass: exit 0, new
   readiness, and no job is lost or run twice.
6. **Port conflict.** With the task stopped, hold the port
   (`python -m http.server 49783 --bind 127.0.0.1`), start the task, and
   confirm the log reports the conflict and no other port; release the port
   and confirm readiness within about 30 seconds.
7. **Uninstall.** Run `dart .\tool\dev.dart uninstall all`. Pass: no task,
   no `tuna.exe` process, no `PATH` entry in new terminals, no Tuna Monitor
   Start menu shortcut; state and logs
   remain.