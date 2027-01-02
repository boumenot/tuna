---
name: verify-tuna-monitor
description: Verify user journeys in the native macOS Tuna Monitor through accessibility-only actions against an isolated test broker.
---

# Verify the macOS Tuna Monitor

Use the [feature map](features/README.md) and the [monitor UI contract](../../../docs/design/monitor/README.md).
This skill does not verify the Windows monitor or the CLI. No sign-in is
needed for the loopback connection. Do not open worklog or checkout links:
the journey needs no external account or real job data.

## Launch

From the repository root on macOS, build the app and test-only broker from
the same candidate. Replace `$TUNA` before executing: use the personal
prefix if configured, otherwise use the installed runner
`"$HOME/.local/bin/tuna" --port 49783 --` as required by the
[repo gates](../../../docs/development-lifecycle.md#gates). Never run these
builds unbrokered.

```bash
$TUNA nix develop -c just build tuna
$TUNA nix develop -c just build tuna-monitor-macos
mkdir -p build/verify-tuna-monitor
$TUNA swiftc -O -o build/verify-tuna-monitor/tuna-ax \
  .github/skills/verify-tuna-monitor/ax.swift
```

Run the build commands separately and stop on failure. They submit normal
build jobs to the shared broker; nothing in the journey submits work there.
`tuna-ax` is the accessibility-only driver described under Drive.
Before the journey, record the live broker baseline per Doctor.

Then start the run-owned test broker and candidate monitor with
[`proof.sh`](proof.sh) from the repo root, as a long-lived background
command whose output you can read.

```bash
.github/skills/verify-tuna-monitor/proof.sh serve 54983 54984
```

`serve` refuses port 49783, occupied ports and non-canonical port numbers.
It starts `build/tuna/tuna-test-broker service --capacity 2` with a
private `TUNA_TEST_LOCK_DIR`, data directory and port. It then launches the candidate bundle by its
absolute path with `open -g -j -n -F … --args --port PORT
--diagnostics-port PORT`: in the background, hidden, as a new instance and
without restored windows, so the monitor is not activated and its window
starts hidden. AX actions still reach the hidden window. The focus samples
below detect, but cannot prevent, the monitor activating itself later.
It refuses to launch if any process running the candidate executable
already has this run's `--port` and `--diagnostics-port` arguments. Right
after `open`, it adopts the single such process started at or after the
launch. It then requires that PID to own the
diagnostics listener and the window to render, waiting up to 30 seconds
for each. It prints `RUN=<scratch dir>` and the `ids` file (both PIDs
and process starts). From before the launch until after `stop`, it
samples `tuna-ax focus` (pointer, frontmost app and AX-focused app) every
second. At `stop` it prints the samples and fails if the candidate
monitor was ever frontmost or focused. Other changes are the user
working; it reports how many distinct states it saw, and the `tuna-ax`
action records show none were ours. Save the samples as evidence.
It holds both processes until `proof.sh stop RUN`, at most one hour. On
any failure it still tries to stop everything it started, reports
anything that survives, and keeps `RUN` and prints its path. Never substitute
`build/tuna/tuna service`, install the bundle, modify launchd, reuse the
normal lock or state, or launch the app by name or shared bundle ID. No
user step is needed.

## Doctor

Run `proof.sh doctor RUN` before the first action and again before each
mutating action. It requires both recorded PIDs to keep their process
starts and own their listeners, and requires the monitor's read-only
diagnostics to report its own PID, the candidate bundle path, the private
broker address, matching test Health `serviceVersion` and `startedAt`, and
`connection.live` and `hasSnapshot`. It exits nonzero otherwise.
Separately record the live broker baseline with read-only requests
(`curl --noproxy '*' -fsS --max-time 3`):

| Endpoint | Required observation |
| --- | --- |
| `http://127.0.0.1:49783/health` | Record `startedAt` and `serviceVersion`, and separately the listener PID and process start (`lsof -nP -t -iTCP:49783 -sTCP:LISTEN`, `ps -p PID -o pid=,lstart=,comm=`). Compare before and after; if absent, record that rather than starting it. |

Then run `proof.sh ax RUN dump`. It rechecks the recorded monitor PID,
process start and listener, and `tuna-ax` independently rechecks the PID's
start time and that its executable is the candidate bundle's before
reading the app's own AX tree with `AXUIElementCreateApplication(PID)`.
Require the unique diagnostics URL (`http://127.0.0.1:DIAGNOSTICS_PORT/diagnostics`)
and the `Live` banner in the dump. The URL ties the window to that process;
neither the app name nor `Live` alone proves the target. The shared bundle
ID also matches the installed monitor, so never select a window or app by
name or bundle ID. If `tuna-ax` reports that `AXIsProcessTrusted()` is
false, stop and tell the user which app runs the shell; do not prompt for
or work around the permission. Without a proven target, stop.

## Drive

For hidden journeys, use the macOS segmented `Page` picker and the exact labels in the
[feature map](features/README.md). Act only through `tuna-ax`, so the
user's pointer, keyboard focus and frontmost app are never taken:

```bash
.github/skills/verify-tuna-monitor/proof.sh journey RUN queue
.github/skills/verify-tuna-monitor/proof.sh ax RUN press --role AXButton "Queued"
.github/skills/verify-tuna-monitor/proof.sh ax RUN dump
```

Each mapped journey has one repeatable command, `proof.sh journey RUN
queue|active|finished|workload`, which needs a fresh `serve` with no
fixtures yet. It runs Doctor, submits its fixtures, performs every
action, waits up to 30 seconds for each expected dump (longer only
where the journey says why), corroborates with the test broker's job
records, and prints `PASS` or the failed expectation with the last dump.
Run one journey per `serve`, and save its whole output.

For manual steps, "click" and "open" in the feature map mean `press`, and
"select" means `select` for a control whose `AXSelected` is settable,
otherwise `press`. A label matches the control's AXTitle, AXDescription
or AXHelp exactly or with a trailing count (`Queued` matches `Queued 1`);
`--contains` matches a substring, for rows. Add `--role AXButton` or
`--role AXRadioButton` when a label is ambiguous. `tuna-ax` performs only
`AXUIElementPerformAction(kAXPressAction)` or sets `kAXSelectedAttribute`.
It calls no event-posting, pointer, activation or raise API.
Each action prints one JSON line with the pointer location
(`NSEvent.mouseLocation`), the frontmost app and the AX-focused app PID
before and after, and whether a hardware mouse move happened after the
first pointer sample. It fails if the frontmost or focused app changed,
or if the pointer moved with no such hardware move to account for it. A pointer
move with hardware input is the user's, and the record shows it. Save
those lines as evidence.
If a control is missing, ambiguous or doesn't support the action,
`tuna-ax` fails. It exits 3 when the app itself rejects the action
(`kAXErrorFailure` has happened intermittently just after a re-render).
Journeys press such a page, tab, row or queue chip once more after a
second, because selecting it again is harmless, and still check the
result. They never repeat a toggle such as **Pause Queue**, or any press
that failed the pointer or focus check. Record that step as failed, with its message, in the
evidence and in that feature's Gotchas; never fall back to Computer Use
clicks, the pointer or keyboard input. Computer Use may observe, but must
never act.

Use bounded condition waits: up to 30 seconds for readiness or a visible
transition, polling `dump`, then record a failure; observe again after
broker state changes rather than blindly repeating an action. Never
control queue state through REST, CLI or diagnostics in place of the UI.

## Consented visible picker journey

The four hidden journeys do not open menus. To verify the **Finished job
window**, **Workload window**, output **Time** and **Streams** menus, run
this separate journey. Menu `AXPress` can take keyboard focus, so do not
launch the visible candidate before explicit user acknowledgement. Use
only `tuna-ax`, never pointer or keyboard input or Computer Use.

1. After the builds and read-only live broker baseline, run
   `proof.sh prepare-pickers 54983 54984` in the background. It starts a
   private broker and finishes 101 isolated fixtures before printing
   `RUN=…` and `ready for acknowledgement`. No monitor is launched in
   preparation. It copies the candidate bundle with a private bundle
   identifier so output Time choices cannot change installed-app defaults,
   and deletes that private preferences domain once the monitor stops.
2. When ready, warn the user: “Please stop using the computer now. The
   visible Tuna Monitor test will take keyboard focus for about 40
   seconds. Please acknowledge when you are ready; I'll tell you when
   you can use the computer again.” The last measured passing run took
   34 seconds (2027-01-02, 15 menu selections); update this figure
   after each measured run. Wait
   for an explicit acknowledgement of this warning, not prior shipping
   approval, silence or a status update. If declined or not acknowledged,
   use `proof.sh stop RUN` to skip (preparation also expires after five
   minutes). Record the visible journey as **not run**, never as passed.
3. Only after acknowledgement, run `proof.sh pickers RUN --acknowledged`.
   The preparation command then launches the visible candidate, proves
   the isolated target, opens each real menu with `AXPress`, and presses
   every available value. It checks the retained history count, Workload
   bucket labels and totals, timestamp text, and stream-specific markers.
   For the two partially captured fixtures, it records each unavailable
   Streams item's `AXEnabled=false` and presses only an enabled item.
   If the user asks to stop mid-run, `proof.sh stop RUN` aborts before
   the next menu and tears down. Collect the preparation command's
   output through teardown; the
   acknowledgement command itself does not establish a pass.
4. As soon as the visible monitor is confirmed stopped, tell the user
   they are free to use the computer again, even if an assertion failed.
   Record the actual interruption (visible launch through confirmed stop)
   and the journey result in the evidence. If stop cannot be proven,
   report that instead. Update the measured duration in this skill when
   it changes materially. The hidden journeys still run separately.

### Gotchas

Never open a menu on a hidden monitor: closing the native menu can close
its last window and make it quit. The menu pickers do not support setting
`AXValue`; use the consented visible route rather than trying to set it.
The output window's **Time** and **Streams** pop-ups have no AX title;
their label is the preceding `AXStaticText`, which `tuna-ax menu` matches.

## Evidence

Before setup, choose a durable note in the session's `files/` directory
(or a user-chosen evidence directory outside the worktree and the `RUN` scratch directory).
Record exact checkout revision and worktree changes, UTC action times,
each `tuna-ax` action record, sanitized AX dump excerpts, isolated broker
and monitor identities, and read-only job ID/state/outcome observations.
Use the same run-unique fixture label in the UI and the full broker job ID
in the note. Log the live Health and process comparison as well as what
was not done to the live broker. A stable live PID is not a queue audit;
the proof that fixture submission targeted the test broker is the
explicit port and that broker's record of the submitted ID.

Save only allowlisted fields. Do not capture installed-monitor job data,
raw environments, credentials, real paths containing private user data,
or unrelated process arguments. A fixture render, integration test or
diagnostics report alone does not prove native interaction. Mark every
unobserved or failed step as such, including on partial runs.

## Cleanup

A journey reaps its own fixtures on any exit. For a manual `submit`,
release a held fixture that is running (`proof.sh release RUN LABEL`)
and let `submit` exit; withdraw one that is still queued with
`proof.sh withdraw RUN LABEL`, which sends `TERM` to the fixture's runner
only if its recorded PID and process start still match. Then run
`proof.sh stop RUN`. The `serve` process rechecks each recorded PID and
start before sending `TERM` to only the monitor and test broker it
started, waits up to 30 seconds for each, confirms both private listeners
are gone and removes only its scratch directory. If it reports an identity
change or a surviving listener, report what remains and do not remove its
state. Never use name-based or forced kill. Never remove the evidence,
build outputs, or shared lock or state. Repeat the read-only live broker
check and verify the durable note still exists.

## Helpers

[`proof.sh`](proof.sh) owns the isolated run: `serve`, `doctor`,
`submit` (fixture `fNN`, labeled `monitor-proof-<suffix>-fNN`, held
until `release` or exiting with a given code, printing `<label> marker`;
it becomes the fixture's runner, whose output is in `RUN/fNN/runner.log`),
`job` (read-only state of that fixture's job and its start marker),
`ax` (the [`ax.swift`](ax.swift) accessibility driver, `tuna-ax`, bound
to the recorded monitor), `journey`, `release`, `withdraw` and `stop`.
`prepare-pickers` and `pickers` split fixture setup from the consented
visible launch; the same run owner stops the candidate on success or
failure.
[`just build`](../../../justfile)
creates `build/tuna/tuna-test-broker` and the native bundle. The sibling
`build/tuna/tuna` is used only to submit fixtures, explicitly directed to
the private port with `TUNA_JOB_ID` and `TUNA_PORT` unset. Diagnostics and
broker GETs are read-only corroboration. Use
[`/maintain-verification-skill`](https://github.com/boumenot/echobase/blob/master/skills/maintain-verification-skill/SKILL.md)
when the map drifts.
