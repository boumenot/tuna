# Monitor apps

The optional monitor apps show broker status and queued work. Both follow
the shared [monitor UI contract](design/monitor/README.md), whose fixtures
each app can render to a screenshot without a broker
(`--render-fixture <fixture.json> --output <image.png>`). This page
preserves the platform-specific details; the
[supervision guide](supervision.md) explains how to install and start the
broker.

Both monitors show captured output for a selected finished job. Click the tail
panel, or focus it and press Space/Return, to open the full viewer; copy text
there. The header marks incomplete output. Empty, expired and uncaptured
output explains its state and cannot be opened.

The **Time** selector offers Off (default), Elapsed, Local and UTC, and
**Wrap lines** defaults off. These choices persist across launches and apply to
the tail and full viewer. With wrapping off, a visible horizontal scrollbar
reveals long lines; stderr tint spans the whole row. Wrapping adds a `↪` gutter
marker and hanging indent to each continuation, without adding markers to copied
text or creating separate accessible lines. Local and UTC are derived from
capture start plus elapsed receive time, truncated to microseconds; UTC adds
`Z`, and the first line crossing midnight includes the date. Hover a line for
full timestamps in both zones. These are receive times, not program write
times: child buffering may delay them, and clock changes during capture are
not reflected.

**Colors** defaults on and also persists for both surfaces. SGR colors and
bold, dim, italic, underline and inverse styles are supported, including the
16 basic/bright colors, the 256-color palette and RGB colors. Foregrounds are
adjusted only as needed for readable contrast on the actual background,
including stderr tint; dimming never overrides that minimum. Colors off
shows stripped plain text, not escape codes. Copying always produces plain
text, without hidden hyperlink targets or visual wrap markers.

Styles carry independently across each captured stream and reset at the
start of a requested window or a gap in retained records. Unsupported cursor
and erase commands, OSC titles/hyperlinks, malformed escapes and carriage
returns are stripped; the viewer does not replay a terminal or progress bar.
Many tools suppress colors without a TTY, so captured jobs may need
`--color=always`, `FORCE_COLOR` or `CLICOLOR_FORCE`. Capture and
`tuna logs` terminal pass-through are unchanged.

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
head's blocked reason in the header, and the contract's two views:
Running & queued (capacity slots, admission order, running and queued
tables and an inspector) and Recently finished. The monitor keeps the latest 50 completions and
summarizes the last 20 by default; 10, 20, 25 and 50 are selectable. It
reconciles the completion-ordered `ListJobs` page's event sequence with the
stream, refills after deletion, and labels unavailable or catching-up history
as not current. Outcome counts, the ribbon and worklog matrix describe the
full selected window; tabs and matrix selection filter the rows. The
collapsed-by-default matrix and a row-selected right-hand inspector preserve
details and links. Elapsed statistics are root-command wall-clock time, not
CPU, and show how many jobs had measurements. See the
[approved cross-platform reference](design/monitor/recently-finished/).
The Workload view charts the last 24 hours (1-hour buckets), 7 days
(6-hour buckets) or 30 days (daily buckets) from `GetJobAnalytics`: jobs
started and finished, peak running jobs against average occupied units and
the capacity line, and whole-machine CPU (average and peak) and memory in
use, with gaps where the broker has no host samples. Buckets are aligned to
UTC and labelled in local time. The inspector highlights the busiest bucket,
time at full capacity and CPU and memory peaks, and summarizes jobs finished
in the window: elapsed time (average and p50/p90), observed CPU and peak
RSS, overall and by outcome, each labelled with how many jobs had the
measurement; a statistic no job recorded
shows as "not recorded", never as zero. Notes say when deleted history or
missing host samples leave part of the window uncovered. It refreshes every
minute while shown and live; a broker without the call shows that it is
unsupported, and a failed refresh keeps the previous result with a note.
Running and queued counts and occupancy come from the job events, because
the broker does not publish `status_changed` for every start or finish.
Rows show the command, state, weight, outcome and warnings, including a
persistent warning for a queued job heavier than capacity. The selected-job
sidebar links `repo · Worklog #N` and the issue title, resolved with `gh`.
The recorded issue URL stays usable without a title. The branch opens
Terminal in the checkout (or the recorded working directory when the
checkout cannot be resolved); hover to see the full path. The heading's
tooltip shows the ID; the copy icon beside the heading (which briefly shows
a checkmark) and the **Copy job ID** item in both context menus copy it. Job
context links the repository and commit when the repository's host is
recorded, shortens the commit to seven characters (full hash on hover) and
shows a running job's PID. The commit link may not resolve if the commit
was never pushed.
The command block shortens home paths and folds long commands; **Copy**
keeps the original command verbatim. Client platform and Tuna version
appear only when they differ from the broker's. Each job's available actions
are icon buttons at the end of its row and in the row's context menu; tooltips
use a 1-second default delay, overridable by the macOS tooltip preference. Force-started jobs are marked
`FORCED`, including in history. Pause, resume and move to front/back are
sent immediately, in the order requested; a move is not offered to the job
already at that end of the queue, where it would change nothing. Cancel and
force-start ask for confirmation by default. Checking "Do not prompt me again"
and confirming suppresses future prompts for that action only, across jobs
and reconnections until the app exits; restarting the app restores both
prompts. Dismissing a confirmation never saves the choice. The request is
refused if the broker stopped being live meanwhile. There is no history
deletion UI. The Dock tile shows the longest-running job's
worklog (`#?` when unattributed, `—` idle, `+N` for other running jobs) in
a green, grey or dashed red (not live) ring, with the queued count as a
badge while live. The bordered tile also has a stop light from the
broker's explicit queue state: green when idle or running, amber when
blocked (queued work that cannot be admitted now, even by backfill),
recovering or in error (durable state unavailable, shown with a banner),
red when paused or in maintenance, and all dark when the state is unknown,
including whenever the broker is not live. In maintenance the status line
reads "Broker maintenance" and pause/resume are hidden (end maintenance with
`tuna maintenance end`); both monitors show a mode they do not recognize as
unknown. The status line names the state; `tuna status`
prints `Mode: <enabled|paused|maintenance>; state: <state>` and `tuna queue` the state. A Copilot app Project link is deferred to
[#33](https://github.com/boumenot/heavy-lock/issues/33); jobs carry no
Project reference yet.

For integration tests the monitor can serve what it presents over an
opt-in, read-only HTTP endpoint. It is off unless `--diagnostics-port N`
or `TUNA_MONITOR_DIAGNOSTICS_PORT` is set, and binds only to
`127.0.0.1:N`. While it listens, the window header shows its URL as a
link that opens the JSON in the default browser:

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
visibility and occlusion come from AppKit. `queue.mode` is `enabled`,
`paused` or `maintenance` only while the monitor is live and the mode is known; otherwise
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
[installation](supervision.md#validated-app-installer)); it is not started at
login. Install adds a per-user **Tuna Monitor** Start menu shortcut with the
monitor's AppUserModelID, and uninstall removes it. A build can also be
launched directly:

```powershell
& "$env:LOCALAPPDATA\Tuna\bin\tuna.exe" --port 49783 -- dart .\tool\dev.dart build monitor-windows
.\build\monitor-windows\TunaMonitor.exe            # port 49783
.\build\monitor-windows\TunaMonitor.exe --port 49917
& "$env:LOCALAPPDATA\Tuna\Monitor\TunaMonitor.exe" # installed
```

It shares the macOS monitor's core behavior, ported to the
`Tuna.Monitor.Core` library: the same port selection, Health compatibility
check, snapshot/replay/gap handling, heartbeat timeout and dimmed,
age-labelled stale state. Its Running & queued, Recently finished and
Workload tabs have the contract's layout: selectable rows and an inspector, capacity
slots, the admission-order strip, the attention view, job action buttons on
each row and in its context menu, and confirmations for cancel and force-start.
The session-only confirmation opt-outs are macOS-only; Windows continues to
confirm every cancel and force-start.
Finished history has outcome and worklog filters, and summaries over the
most recent 10, 20, 25 or 50 jobs; it is
marked current only after the event stream reaches the history query's
sequence. The Workload tab draws the same charts, inspector and notes as
the macOS view. The cancellation category includes signals following a cancellation
request, which does not establish what caused the signal. Windows brokers
report no load averages, so the status line
omits them. The macOS Dock tile's equivalent appears as the
notification-area icon and the taskbar button: the same ring, label and
stop light, with the queued count as a taskbar overlay badge and the
state in the tooltip. The notification-area menu shows the window, pauses
or resumes the queue and exits; closing the window hides it there.
Checkout links open Windows Terminal, not File Explorer. The diagnostics
endpoint is macOS-only. `dart tool/dev.dart test monitor-windows`
runs the core's state, presentation and session tests against a scripted
broker; the WPF layer is checked manually.

The executable embeds the idle indicator tile as its shell icon
(`Assets\TunaMonitor.ico`, rendered by `TileRenderer` at 16, 32, 48, 64 and
256 pixels). This prevents shortcuts and taskbar groups from falling back
to the generic Windows application icon. The running window and
notification-area icon still update from the live indicator; the queued
count remains a separate taskbar overlay, positioned in the lower-right
by Windows. The monitor sets the explicit process identity `Tuna.Monitor`
before creating its window, rather than relying on shortcut-derived
taskbar grouping.
