# Monitor UI contract

The macOS (SwiftUI) and Windows (WPF) monitors are separate native apps that
present one design. This document is their shared UI contract
([#91](https://github.com/boumenot/tuna/issues/91)). It builds on the
approved references, which remain authoritative for their sections:

- [Running and queued](running-queued/README.md): compact active rows,
  capacity, queue order, inspector and activity matrix.
- [Recently finished](recently-finished/README.md): completion-order window,
  outcome ribbon, summary, matrix and selected-job panel.

Where this document and a reference differ, this document records the later,
approved decision. A UI change to either monitor must keep this contract,
the [fixtures](fixtures) and both apps in step; see
[Changing the monitor UI](#changing-the-monitor-ui).

**Status:** the contract, fixtures, Core rules and screenshot rendering are
in place on both platforms. Converging the two apps' view layouts onto the
structure below is in progress under #91, pending approval of the
whole-design mockup; until then the screenshots show each app's earlier
layout.

## Structure

Both monitors have one window with:

1. **Header:** connection indicator and title (`Live · broker X.Y.Z`, or the
   unavailable/incompatible message), a queue-state indicator, a
   `Pause Queue`/`Resume Queue` button, a status line (capacity, running,
   queued, queue state, free memory, load) and, when the queue is blocked or
   paused, a queue-head line.
2. **Two top-level views**, `Running & queued` and `Recently finished`.
3. **Running & queued:** tabs `Active`, `Running`, `Queued` and `Attention`
   with counts; a capacity strip; queue-order chips; a collapsed-by-default
   worklog activity matrix; compact rows on the left and the inspector
   (selected job, details and actions) on the right.
4. **Recently finished:** window choice, outcome ribbon and summary for the
   full window; outcome tabs; a collapsed-by-default worklog outcome matrix
   that can filter the list; compact rows on the left and the summary and
   selected-job panel on the right.

The presentation rules (text, counts, order, attention, available actions,
outcomes and statistics) live in the platform Core libraries,
`TunaMonitorCore` and `Tuna.Monitor.Core`, which the views only lay out.

## Shared choices

These resolve the differences the two monitors had; the fixtures assert
them on both platforms.

| | Choice |
|---|---|
| C1 | Ages are labelled (`queued 5m 42s ago`, `started 24m 47s ago`) and freeze at the last update when the broker is not live. |
| C2 | Worklog labels: `owner/repo#N`; `#N · repository unknown` (plus ` · ~/checkout` when recorded) when no repository was recorded, never guessed; `No worklog` when unattributed. |
| C3 | Worklog matrices are ordered by job count descending, then case-insensitive label, then checkout. |
| C4 | Outcomes are `Success`, `Failed`, `Cancelled` and `Unknown`; finished tabs are `All`, `Failed`, `Cancelled`, `Unknown`, `Success`. |
| C5 | Content that is not live is shown at 60% opacity, with controls disabled. |
| C6 | The finished window defaults to 20 jobs, with 10, 20, 25 and 50 available; the monitor fetches the latest 50. |
| C7 | Memory uses binary units with invariant formatting, e.g. `18.4 GB`. |
| C8 | Elapsed time: `<0.1s`, one decimal under a minute (`12.3s`), then `5m 18s`, `1h 4m`. |
| C9 | Clock times use the local time zone and short time format; fixture renders use UTC and `en-US`. |
| C10 | Running & queued tabs are `Active`, `Running`, `Queued` and `Attention`. |
| C11 | Job actions are text buttons in the inspector, also offered from a native context menu on the row. |
| C12 | The header has the title, queue indicator, `Pause Queue`/`Resume Queue`, status line and queue-head line described above. |
| C13 | One compact row for active jobs: time marker, weight, priority chip (only when not the default), command, status and an open-ended elapsed or wait bar. |
| C14 | Queue chips show position, `·pN` for a non-default priority and `⚠` for attention, e.g. `1·p100`, `3 ⚠`. |

**Attention** includes a queued job whose runner disconnected, whose weight
exceeds capacity or which is blocked because capacity or storage is
unavailable; an unfinished job with a requested cancellation or broker
termination; a job with a cancellation failure; and an unknown outcome.
Ordinary waiting for capacity is not attention.

## Native differences

These are deliberate; screenshots are not expected to match pixel for pixel.

| Area | macOS | Windows |
|---|---|---|
| Window | Unified title bar, Dock icon and badge | Standard title bar, taskbar and notification-area icon |
| View and tab switching | Segmented controls | `TabControl` and toggle-style buttons |
| Typography | SF Pro / SF Mono | Segoe UI / Cascadia Mono or Consolas |
| Glyphs | SF Symbols | Segoe glyphs or text, e.g. no `✓` before `Success` |
| Pickers | SwiftUI menu `Picker` | `ComboBox` |
| Bars | Rounded capsules in the accent color | Flat bars in system colors |
| Confirmations | SwiftUI alerts | `MessageBox` dialogs |
| Context menus | SwiftUI `contextMenu` | WPF `ContextMenu` |

## Fixtures

[`fixtures/`](fixtures) holds named, broker-independent scenarios shared by
both monitors. Each JSON file records:

- `description`, the fixed `now`, `window` size (1080×760), `port` and
  `home` directory;
- the broker `health`, the `events` the monitor received (protobuf JSON, as
  in [`docs/tuna.proto`](../../tuna.proto)), the `recent` finished-history
  page, and optionally `connection` and `lastUpdate`;
- the `view` to show: page, tab, selected job, finished window, outcome
  filter and whether the matrix is expanded;
- `expect`, the presentation the Core must produce: banner, status line,
  indicator, tab counts, rows, queue chips, activity matrix, selected job and
  its actions, and the finished history.

Loading a fixture replays its events through the same state paths as a live
broker. `MonitorFixtureTests` in both Core test suites load every fixture
and require each `expect` key to equal the observed value, so the platforms
cannot drift apart silently. To write or update `expect`, run the tests with
`TUNA_FIXTURE_OBSERVED_DIR=<directory>`; each suite writes what it observed
for every fixture there, and the two platforms' files must be identical.

## Screenshots

Each monitor renders a fixture to a PNG without a broker, a diagnostics port
or a visible window, at 1080×760 points and a fixed 2× scale (2160×1520
pixels), with the fixture's clock and home directory, UTC and `en-US`:

```sh
# macOS (after swift build in apps/tuna-monitor-macos)
apps/tuna-monitor-macos/.build/debug/TunaMonitor \
  --render-fixture docs/design/monitor/fixtures/running-queued.json \
  --output /tmp/running-queued.png
```

```powershell
# Windows (after dart tool\dev.dart build monitor-windows)
build\monitor-windows\TunaMonitor.exe `
  --render-fixture docs\design\monitor\fixtures\running-queued.json `
  --output $env:TEMP\running-queued.png
```

CI renders every fixture on both platforms and uploads the
`monitor-fixtures-macos` and `monitor-fixtures-windows` artifacts, with
matching file names per fixture. Comparing them against this contract is a
human review; CI does not compare pixels.

## Changing the monitor UI

1. Change this contract (or the referenced designs) and the fixtures first,
   and get the design approved.
2. Change both Core libraries so both `MonitorFixtureTests` pass with the
   same observed output, then both apps' views.
3. Review the paired CI screenshots against this contract; record any new
   deliberate native difference above.

A change that applies to only one platform must say why in this document.
