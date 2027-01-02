# Monitor UI contract

The macOS (SwiftUI) and Windows (WPF) monitors are separate native apps that
present one design. This document is their shared UI contract
([#91](https://github.com/boumenot/tuna/issues/91)). It builds on the
approved references, which remain authoritative for their sections:

- [Running and queued](running-queued/README.md): compact active rows,
  capacity, queue order, inspector and activity matrix.
- [Recently finished](recently-finished/README.md): completion-order window,
  outcome ribbon, summary, matrix and selected-job panel.
- [Failure reasons](failure-reasons/README.md): the plain-language reason
  on finished rows that did not succeed, in the selected-job panel and in
  the CLI ([#144](https://github.com/boumenot/tuna/issues/144)), approved on
  2026-12-06.
- [Job output](job-output/README.md): the selected finished job's context,
  captured output tail, capture status and full-output viewer
  ([#145](https://github.com/boumenot/tuna/issues/145)), approved on
  2026-12-06.

Where this document and a reference differ, this document records the later,
approved decision. A UI change to either monitor must keep this contract,
the [fixtures](fixtures) and both apps in step; see
[Changing the monitor UI](#changing-the-monitor-ui).

**Status:** the contract, fixtures, Core rules, screenshot rendering and
both apps' layouts below are in place on both platforms, implementing the
whole-design mockup shared for #91. The user approved that design, this
contract's choices and the paired screenshots on 2026-12-05; #91 is merged
and closed, and the review on a real Windows x64 machine (#136) is closed.
Later changes are approved as recorded in their references.

## Structure

Both monitors have one 1080×760 window with:

1. **Header:** connection indicator and bold title (`Live · broker X.Y.Z`,
   or the unavailable/incompatible message) with `Pause Queue` or
   `Resume Queue` on the right; the banner detail when there is one; the
   status line (capacity, running, queued, queue state, free memory, load);
   and, when the queue is blocked or paused, the queue-head line in orange
   (`Queue head: …`), or during maintenance the maintenance line (C24) in
   its place. The queue state is part of the status line rather than a
   separate indicator.
2. **Three top-level views**, `Running & queued`, `Recently finished` and
   `Workload`. Changing views keeps the chosen Workload time window, the
   Active tab, and the Finished job limit, outcome and worklog filters for
   the lifetime of the window. Both job views remember the selected job
   while it remains available in the filtered list. On macOS the pages are
   rebuilt when selected, so the window owns these selections; on Windows
   the same tab controls are reused.
3. **Running & queued:** on the left,
   - a strip with **Slots** (300 wide: one cell per running or reserved job,
     proportional to its held weight (the grant's weight, which the broker
     clamps to capacity), then grey free capacity; `No capacity held`
     only when the capacity is unknown or zero) and **Admission order**
     (queue chips, `head → · priority, then FIFO`; choosing a chip selects
     the job);
   - tabs `Active`, `Running`, `Queued` and `Attention` with counts;
   - the collapsed-by-default **Worklog activity matrix** (`N groups ·
     running, queued and last 50 finished`);
   - the **Running · N** table (`Start`, `State · weight`, `Elapsed so far`)
     and the **Queued · N** table (`Queued`, `Admission status`, `Waiting so
     far`), each with the time, a marker (queue position, or a play or stop
     glyph), `FORCED` and `pN` badges, the command, `status · wN` and a bar
     relative to the table's longest. The `Attention` tab shows only the
     non-empty tables, or `Nothing needs attention`.

   On the right, a 290-wide inspector: the **overview** (title, capacity
   bar, labelled values, orange when they need attention), then the
   **Selected job**: command, warnings, and non-row details (C23).
4. **Recently finished:** `Last [50|100|500] jobs · N retained`; the
   **Outcome ribbon · full window** (newest → oldest; choosing a cell
   selects that job); outcome tabs with counts; the collapsed-by-default
   **Worklog outcome matrix** (`N groups · full window`, ✓ ✕ – ? columns and
   a `Jobs` button that filters the list by worklog); the table (`Finished`,
   outcome marker, `Command · shown/total`, `Outcome`, bar, `Elapsed`). A
   job that did not succeed has a second line under its command: the
   reason (C19) in bold in its outcome colour, then ` · detail` in grey,
   truncated, with the full text as its tooltip; successful rows stay one
   line. On the right, `Last N finished jobs` with outcome counts,
   mean/median, longest/measured and `Root wall-clock elapsed · not CPU`,
   then the **Selected job**, which shows the reason and full detail in a
   box tinted with the outcome colour, after the command, then
   **Job context** and **Output** (C20, C23). A footer explains that elapsed is
   root-command wall-clock time and `—` means not recorded. Failed rows stay
   compact; output is never shown in the list.
5. **Workload** ([#30](https://github.com/boumenot/tuna/issues/30)), from
   the broker's `GetJobAnalytics`: `Last [24 hours|7 days|30 days]` with
   1-hour, 6-hour or 1-day buckets aligned to UTC (the default is 24 hours
   in 1-hour buckets), then the window's time range. On the left, three
   charts over the buckets, oldest to newest:
   - **Jobs started and finished** per bucket (paired bars);
   - **Concurrency · capacity N**: peak concurrent started jobs (bars) and
     average occupied capacity units (line), against a dashed capacity
     rule;
   - **Host CPU and memory · whole machine**: average CPU busy % (line),
     one-minute peak CPU % (lighter line) and average memory in use as a
     share of total (line), 0–100%. Buckets without host samples are gaps,
     never 0.

   Below the charts, the **coverage notes**. On the right, a 290-wide
   panel: **Highlights** (busiest bucket, peak concurrency, how often
   capacity was full, host CPU and memory peaks), then **Finished jobs**
   (finished count, outcomes, elapsed average/p50/p90, observed CPU
   total/average and peak RSS average/maximum, each with its `N of M
   measured` coverage; a metric with no measurements reads `not recorded`)
   and **By outcome** (count, elapsed p50/p90 and average CPU per broker
   outcome). The page refreshes when shown, when the window changes and
   every minute while shown. A broker without `GetJobAnalytics`
   (UNIMPLEMENTED) shows `This broker does not provide workload analytics.
   Update the broker to see charts and summaries.` instead of the page.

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
| C6 | The finished window defaults to 50 jobs, with 50, 100 and 500 available; the monitor fetches the latest 500 (the broker's largest page) and events keep that list current, capped at 500. A selection that is no longer offered, such as a fixture's `finishedLimit` of 10, 20 or 25, falls back to 50. At 500 the Windows rows (a non-virtualized panel rebuilt when the visible set changes) and the outcome ribbon (one 22 px cell per job, about 12,500 px wide) are slower and wider; this cost is accepted until it is measured. |
| C7 | Memory uses binary units with invariant formatting, e.g. `18.4 GB`. |
| C8 | Elapsed time: `<0.1s`, one decimal under a minute (`12.3s`), then `5m 18s`, `1h 4m`. |
| C9 | Clock times use the local time zone and short time format; fixture renders use UTC and `en-US`. |
| C10 | Running & queued tabs are `Active`, `Running`, `Queued` and `Attention`. |
| C11 | Job actions are icon buttons at the end of each row, with the action title as tooltip and accessible name, also offered from a native context menu on the row. The inspector shows details only. |
| C12 | The header has the title, `Pause Queue`/`Resume Queue`, status line and orange queue-head line described above; the queue state is in the status line, not a separate indicator. The status line uses the latest capacity from `status_changed` and says `over capacity` when held work exceeds it, without attributing the excess to a particular cause. |
| C12a | Keep raw load averages in the main status line (`load 1m 18.10 / 5m 2.87 / 15m 2.15`) when present. Windows estimates these from CPU busy time and processor queue length; before a valid CPU reading they are absent, and a missing queue reading contributes zero. Show percentages in the warning for a blocked queue head: `Waiting for CPU load: 302% of 6 cores (limit 100%)` for normalized load, `Waiting for CPU utilization: 91% (limit 80%)` for older Windows brokers that reported only utilization, or `Waiting for free memory: 23.5% (floor 25%)`. Also identify settling or unavailable readings. Use the detail from the latest queue/status event; fall back to `Waiting for memory/load checks` when absent. |
| C13 | One compact row for active jobs: time, marker, `FORCED` and priority badges (priority only when not the default), command, `status · wN` and a bar relative to the longest in its table. |
| C14 | Queue chips show position, `·pN` for a non-default priority and `⚠` for attention, e.g. `1·p100`, `3 ⚠`. |
| C15 | Selected rows are tinted blue with a blue leading edge; selected tabs are blue on a light blue fill. |
| C16 | Workload bucket labels use the short local time for 1-hour buckets, `MMM d` plus the short local time for 6-hour buckets and the UTC date (`MMM d`) for 1-day buckets. |
| C17 | Workload values round half away from zero: percentages to whole numbers (`87%`) and capacity units to one decimal (`2.5`). Durations use C8 and memory C7. |
| C18 | Missing workload data is never shown as 0: unmeasured metrics read `not recorded` with their coverage, and buckets without host samples are chart gaps. |
| C20 | A selected finished job shows **Job context** (remaining repository, commit and purpose metadata; missing values omitted) and **Output**: the last 20 lines (`Last N lines`) in a monospaced box, stderr tinted red with an `err` badge, capture status and the receive note. The tail itself opens the full viewer by click, Space or Return, with hover, pointer and keyboard-focus feedback; focus is a ring or border around the tail and never restyles its text. There is no separate open button. An incomplete capture reads `Output · incomplete` and its accessible action is `Show retained output`. Empty, expired and uncaptured tails explain their state without activation. The full viewer keeps stream filtering and skipped markers. Both surfaces share persisted timestamp, wrapping and Colors preferences as specified below. |
| C19 | A finished job that did not succeed has a plain-language reason and optional detail, from the rules in [Failure reasons](#failure-reasons), shown under its command, in the selected-job panel (replacing the summary's raw `exit N`) and by the CLI. Successful jobs have none. |
| C21 | Clock ticks redraw only time-dependent text, and only while some is shown; see [Clock](#clock). |
| C22 | A job whose weight the broker chose (`--weight auto`) adds detail lines to the selected job: `Weight auto 3 · p90 4.3 cores over 20 runs`, adding ` · capped at capacity` or ` · lowering toward 2, 1 step per 5 runs` when they apply, or `Weight auto→default 2 · 3 of 5 runs needed` without enough history; then `Matched as KEY`. Cores have one decimal. Rows keep `wN`. Fixtures `auto-weight` and `auto-weight-default`. |
| C23 | All selected jobs use the [selected-job sidebar](#selected-job-sidebar) below. |
| C24 | During maintenance (`queue_mode` MAINTENANCE) the orange second header line is the maintenance line instead of `Queue head: …`, shown even when nothing is queued, since maintenance holds every admission rather than just the head's. It is worded exactly as `tuna status` prints it: `Maintenance: drained, ready to upgrade` once quiescent, else `Maintenance: draining, waiting on N job(s)`, then up to two blocking jobs longest-running first with `+N more` for the rest, joined by `; ` in parentheses (`(grobid-rs#31, 3h 12m; tuna#237, 8m; +1 more)`), then `; gives up at 14:32` while a drain deadline is armed. A job is named by its worklog's repository name and number, else its repository name, else the first eight characters of its ID; its running time, since it started or else was admitted, uses the CLI's compact two-unit form (`3h 12m`, `3h`, `5m`, `45s`) and is omitted when unknown. Blocking jobs come from `maintenance_blocking_job_ids` and are looked up in the active snapshot; one not in it is named by its short ID without a time. An older broker that names none is counted from `unreleased_reservations`. The deadline is a local 24-hour `HH:mm`, with `MMM d ` before it when it is not on the observation day; unlike C9 this matches the CLI rather than the locale's short time. Running times and the day are measured at the observation time (C1). Queued jobs still show `Broker maintenance`. Fixtures `maintenance-draining` and `maintenance-drained`. |

### Selected-job sidebar

- The heading's tooltip is the full job ID, and a copy icon beside the
  heading copies it, showing a checkmark for about 1.5 seconds after a
  successful copy. There is no **Copy job ID** context menu. No visible ID,
  session link, or repeat of the row's state, weight, start/queue time or
  elapsed/waiting time; the C22 auto-weight lines still appear.
- Worklogs show `repo · Worklog #N`, then one title line, truncated at the
  end. Both link to the same issue and show the full issue title on hover.
  Remove one leading `Worklog: ` from the displayed title. If lookup is
  unavailable, keep the recorded link and show `Title unavailable`; don't
  invent a repository.
- Checkout shows the recorded branch (or the locally resolved branch if
  absent), with the full directory on hover. Open that directory in
  Terminal on macOS and Windows Terminal on Windows; use the recorded
  working directory when the checkout root is unavailable. Use `Open
  working directory` when the branch is unknown, or plain text when there
  is no usable directory. Never evaluate a path as a shell command.
- Show the runner OS, OS version, architecture and Tuna version only when a
  known field differs from the loopback broker's host or health version.
  Unknown fields alone do not establish a difference.
- Render the command one argument per logical line, with continuation
  indentation. Keep a flag with its separate or `=` value, and dim only
  the flag. Since the recording has no option schema, a following non-flag
  token is treated as the value; `--` ends flag grouping. Unrecognized
  command quoting falls back to unsplit text. Home-relative paths are
  display-only. Commands through eight lines are fully shown; longer ones
  start with six lines and `Show all N lines`. **Copy** always copies
  the recorded command verbatim, not the displayed lines.
- **Job context** lists the repository, commit and purpose when recorded.
  The repository links to `https://HOST/OWNER/NAME` only when the runner
  recorded its host; otherwise it is plain text. The commit shows its first
  seven characters, with the full hash on hover. When the repository links,
  a hexadecimal commit links to `https://HOST/OWNER/NAME/commit/SHA` with
  the full hash, even though that commit may not have been pushed. A running job also shows
  its command's `PID`; finished jobs don't, because the number may already
  belong to another process.

### Job control confirmations

Force Start and Cancel ask for confirmation by default. Check the initially
unchecked **Do not prompt me again** box and confirm to skip subsequent
prompts for that action, across jobs and broker reconnects, until the monitor
quits. The two choices are independent. Dismissing the dialog does not save
the choice or send the action.

### Clock

Periodic redraws are limited to time-dependent content. The monitor does no
periodic redraw when nothing on screen depends on time. Broker heartbeats
while live only prove liveness and do not redraw; the last heartbeat's time
dates the last known state once the connection is lost. Broker events and the
Workload page's own data refresh are not clock ticks.
Once a second, while the condition holds:

- the header redraws its last-known age (C1) while the broker is unavailable
  and some state has been received, and its maintenance line (C24) while
  live and the line names a blocking job's running time;
- Running & queued redraws its runtimes and waits so far (rows, bars,
  `Longest running`, `Oldest wait`)
  while live with running, reserved, finishing or queued work. The rest of
  the page (slots, admission order, tabs, the worklog matrix) is not redrawn
  by the clock.

Recently finished and Workload show no time-dependent text and never redraw
on a clock. Both monitors follow this rule; the macOS monitor's
`RedrawTests` prove it by counting redraws over several seconds, and the
Windows Core's `MonitorRefreshTests` prove it with `Presentation.NeedsClock`.

Windows differs natively in two ways. A clock tick on Running & queued
redraws that visible page as a unit rather than only its time-dependent
parts. While the window is hidden to the tray or minimized, the clock stops
and redraws are deferred, keeping only the tray and taskbar indicator and
confirmations current; showing the window redraws it once.

### Failure reasons

[`failure-reasons.json`](failure-reasons.json) lists recorded outcomes with
the outcome tab, reason and detail each must produce. The macOS and Windows
Core tests and the CLI's Go tests all check every case, so the three cannot
drift apart. The rules, in order:

1. **Not run to completion:** cancelled before start reads `Cancelled
   before start`; a disconnected runner `Runner disconnected (session or
   terminal closed)`; a launch failure `Couldn't start`; a missing or
   unknown outcome `Outcome unknown`. The detail is the cancellation reason
   (before start only) and the recorded outcome detail.
2. **Exited:** without an exit code, `Outcome unknown · exit code not
   recorded`; exit 0 has no reason. Windows NTSTATUS crash codes are named
   on every OS (`0xC0000005` Access violation, `0xC0000017` Out of memory,
   `0xC000001D` Illegal instruction, `0xC0000094` Integer divide by zero,
   `0xC00000FD` Stack overflow, `0xC000013A` Interrupted, `0xC0000135`
   Missing DLL, `0xC0000142` DLL initialization failed, `0xC0000409` Stack
   buffer overrun), and 137 is `Terminated` (also Tuna's own Windows
   termination code). Unless the job's client is Windows, the shell codes
   126 `Command not executable`, 127 `Command not found`, 130 `Interrupted`
   and 143 `Terminated` are named. A named code adds `exit code N` to the
   detail; codes from `0x80000000` to `0xFFFFFFFF` are shown as `0x%08X`.
   Any other code reads `Exited with code N`.
3. **Signaled:** `SIGHUP` `Hung up (terminal closed)`, `SIGINT`
   `Interrupted`, `SIGABRT` `Aborted`, `SIGKILL` and `SIGTERM`
   `Terminated`, `SIGBUS` `Bus error`, `SIGSEGV` `Segmentation fault`, with
   the signal name (or `signal N`) in the detail; the name comes from the
   number (1, 2, 6, 9, 11, 15) when not recorded. Other signals read `Killed
   by signal NAME`, `Killed by signal N` or `Killed by a signal`.
4. **Cancellation:** a `Terminated` job with a requested cancellation reads
   `Terminated (cancelled)` with the cancellation reason in the detail;
   otherwise a requested cancellation adds `cancellation requested[:
   reason]`.
5. **Broker termination:** a job still reading `Terminated` reads
   `Terminated by broker` with the broker's reason (`runner died`,
   `cancellation not acknowledged in time`, `cancellation did not complete
   in time`, `runner failed to cancel`); otherwise the detail adds `broker
   terminated[: reason]`.
6. Finally the outcome's recorded detail. Detail parts are joined with
   ` · `, and repeated parts are dropped.

### Job output

[`output-status.json`](output-status.json) lists output summaries with the
capture status, button, note and skipped marker each must produce, and
elapsed and byte formatting cases. Both Core tests and the CLI's Go tests
check every case. The rules:

1. **Expired** (after 30 days): `Output expired`, `30-day retention` and
   the sizes `(at capture)`; the button is disabled.
2. **Neither stream captured:** `Output not captured (opted out)` when
   either stream was opted out with `--no-capture`, otherwise `Not captured
   (terminal)`; the button is disabled.
3. Otherwise the parts are `Capture incomplete` (with the capture error)
   when capture failed or a finished job's final frame is missing, else
   `Truncated` when the middle was skipped; `Partial capture: stdout only`
   (or stderr) and `stderr not captured (terminal)` (or `opted out`) when
   only one stream was captured; and the sizes, `81.4 MiB raw · 5.0 MiB
   stored · 38.2 MiB skipped`. The cap is on stored (compressed) bytes; raw
   and skipped sizes are uncompressed. An incomplete capture's button reads
   `Show retained output`.
4. The skipped marker reads `··· 38.2 MiB, 412,903 lines skipped ···` and
   stays when the viewer filters by stream.
5. The timestamp selector is **Off**, **Elapsed**, **Local**, **UTC** (default
   Off, persisted). Elapsed uses `+M:SS.ffffff`; Local uses
   `HH:mm:ss.ffffff`; UTC uses `HH:mm:ss.ffffffZ`. Wall times are capture
   `started_at + elapsed`, not job-start or write times. On crossing midnight
   in the displayed zone, prefix the first line of the new day with
   `yyyy-MM-dd`. Tooltips show full Local and UTC timestamps. Precision is
   truncated to microseconds; storage keeps nanoseconds. Missing wall timing
   reads `not recorded`. The receive-time and cross-stream-order caveats stay.
6. **Wrap lines** defaults off and persists. Unwrapped text scrolls
   horizontally with a visible scrollbar. Every row and stderr tint spans
   the common content width, at least the viewport width. Wrapped text fits
   the viewport, with `↪` on each continuation and a hanging indent under the
   text column; timestamps and err badges occur only on the first segment.
   Accessibility and copying preserve logical lines, not visual wraps. Tail
   text is not selectable; full-viewer text is selectable. Scrollbar gestures
   do not activate the tail.
7. A broker without `GetJobOutput` (UNIMPLEMENTED) shows
   `Output not available` and `This broker does not record job output`.

The full viewer's **Streams** dropdown matches the native **Time** dropdown
and keeps its visible label and accessible name. Its choices, in order, are
**All output**, `stdout`, and `stderr`. All output is the default; unavailable
streams are disabled using capture availability, and an unavailable selection
falls back to All output. Stream selection is local to each viewer.

#### ANSI SGR output

Both output surfaces interpret SGR, not a terminal screen. **Colors** defaults
on and persists with the other output preferences. The narrow tail puts Time
above the Wrap lines and Colors options; the full viewer keeps one control row.
Turning Colors off removes all
SGR styling, not the stripping: selection, copying, accessibility and future
search always use plain text without escape bytes. Prefixes, timestamps, `err`
badges, skipped markers and continuation glyphs never inherit program styles.

- Support reset (`0`), bold (`1`), dim (`2`), italic (`3`), underline (`4`),
  inverse (`7`), and resets `22` through `27` (unsupported attributes are
  ignored). `22` clears both bold and dim.
- Support foreground `30`-`37`, `90`-`97`, background `40`-`47`, `100`-`107`,
  defaults `39`/`49`, indexed `38;5;n`/`48;5;n`, and RGB
  `38;2;r;g;b`/`48;2;r;g;b`. Accept the equivalent colon color forms, including
  `38:2::r:g:b`. Components must be integers in `0`-`255`; malformed color
  commands leave the previous style unchanged.
- Carry style independently for stdout and stderr, before applying the stream
  filter. These are separately captured byte streams, not a shared terminal.
  Start both styles at default at each requested window and reset both at a
  nonconsecutive record index (including an evicted middle). Join continued
  records without losing styled spans. Drop an unterminated sequence at each
  record boundary rather than carrying partial control bytes into the next.
- Strip unsupported CSI and OSC (including hyperlink targets), other escape
  controls, malformed sequences, carriage returns and other nonprinting control
  characters except tabs. Do not emulate cursor motion, erasure or progress
  overdraw. Parsing is bounded by the record size and does not execute content.
- Use the fixed xterm 16-color palette; indexed colors `16`-`231` use the
  six-level RGB cube (`0,95,135,175,215,255`), and `232`-`255` use the grayscale
  ramp (`8 + 10 * (index - 232)`). Preserve supplied RGB/background colors. Resolve
  defaults and inverse against the actual row background, including stderr
  tint. Dim blends the foreground halfway toward that background. Where
  necessary, minimally blend foreground toward black or white to reach at least
  **4.5:1** contrast; legibility takes precedence over exact foreground color
  and dimness. This rule is identical for light and dark surfaces.

[`ansi-output.json`](ansi-output.json) is the paired Core parser contract:
records use protobuf JSON, and expected lines contain plain `text` and styled
`spans`. Each span has text and only its nondefault style fields; foreground
and background are six-digit RGB hex strings. Both Core suites check the same
cases, including state, gaps, controls, malformed input and Unicode.
Native ANSI fixtures additionally cover the tail, full viewer, disabled
Colors, horizontal scrolling and marked wrapping. Color remains output
content, not a replacement for the existing native status/stream semantics.

Captured programs often need `--color=always`, `FORCE_COLOR` or `CLICOLOR_FORCE`
to emit color without a TTY. This does not change capture, job spawning, the
broker or `tuna logs` terminal pass-through.

**Attention** includes a queued job whose runner disconnected or which is
blocked because storage is unavailable; an unfinished job with a requested cancellation or broker
termination; a job with a cancellation failure; and an unknown outcome.
Ordinary waiting for capacity is not attention.

## Native differences

These are deliberate; screenshots are not expected to match pixel for pixel.

Both window titles identify the monitor's own build with its full
informational version. The connection banner displays the broker's reported
version verbatim; neither display is used for compatibility.

| Area | macOS | Windows |
|---|---|---|
| Window | Unified title bar, Dock icon and badge | Standard title bar, taskbar and notification-area icon |
| View switching | Segmented control above the header | `TabControl` below the header |
| Typography | SF Pro / SF Mono | Segoe UI / Cascadia Mono or Consolas |
| Full dates | Foundation formatter (`12/4/26, 2:12:00 PM`) | .NET formatting (`12/4/2026 2:12:00 PM`) |
| Glyphs | SF Symbols | Segoe Fluent Icons and text glyphs (`✓ ✕ – ?`) |
| Pickers and disclosure | SwiftUI menu `Picker`, `DisclosureGroup` | `ComboBox`, `Expander` |
| Worklog title lookup without a recorded repository | Looks up the issue from the job's working directory | Shows `Title unavailable` |
| Confirmations | SwiftUI alerts with a suppression toggle | WPF modal dialogs with a suppression checkbox |
| Context menus | SwiftUI `contextMenu` | WPF `ContextMenu` |
| Workload charts | Swift Charts, with its axes and legends | Drawn on a WPF `Canvas` with the same series, colours and axis labels |
| Full-output viewer | A separate resizable window per job; reopening a job's output brings its window forward, and closing the monitor closes them | An owned, resizable window centred on the monitor, opened anew each time |

## Differences from the mockup

The apps follow the mockup's structure, with these deliberate deviations:

- The inspector uses shared warning and detail text instead of the
  mockup's label/value grid.
- Running rows use the same `status · wN` column as queued rows.
- The queue state is the orange queue-head line in the header, not a pill.
- Job actions are icon buttons on each row (C11), not buttons in the
  inspector.

## Fixtures

[`fixtures/`](fixtures) holds named, broker-independent scenarios shared by
both monitors. Each JSON file records:

- `description`, the fixed `now`, `window` size (1080×760), `port` and
  `home` directory;
- the broker `health`, the `events` the monitor received (protobuf JSON, as
  in [`docs/tuna.proto`](../../tuna.proto)), the `recent` finished-history
  page, and optionally `connection` and `lastUpdate`;
- optionally `analytics`, a `GetJobAnalyticsResponse` (protobuf JSON) for
  the Workload page, or `analyticsLoad` (`unsupported`, `loading` or
  `unavailable` with `analyticsError`);
- optionally `output`, the selected job's `GetJobOutputResponse` tail, or
  `outputLoad` (`unsupported`, `loading` or `unavailable` with
  `outputError`), and `fullOutput`, the response the viewer shows;
- optionally `sidebarIssueTitle`, a resolved issue title to render without
  contacting GitHub;
- the `view` to show: page, tab, selected job, finished window, outcome
  filter, whether the matrix is expanded, the `workloadWindow` (`24h`,
  `7d` or `30d`), `revealOutput` to scroll the inspector to the output
  panel and, for the viewer, `outputViewer`, `outputFilter` and
  `timestamps` (legacy elapsed toggle), `timestampMode` (`off`, `elapsed`,
  `local`, `utc`), `wrapLines` (false by default), `outputTimeZone` (an IANA
  zone, UTC by default), `colors` (true by default), `outputScrollX`
  (fixture-only horizontal offset) and `outputFocused` (fixture-only: gives
  the inspector's output tail keyboard focus before capture, false by
  default);
- `expect`, the presentation the Core must produce: banner, status line,
  indicator, tab counts, rows, queue chips, activity matrix, selected job and
  its actions, context and output, the finished history, the `workload`
  presentation and the `viewer` rows.

Loading a fixture replays its events through the same state paths as a live
broker. `MonitorFixtureTests` in both Core test suites load every fixture
and require each `expect` key to equal the observed value, so the platforms
cannot drift apart silently. To write or update `expect`, run the tests with
`TUNA_FIXTURE_OBSERVED_DIR=<directory>`; each suite writes what it observed
for every fixture there, and the two platforms' files must be identical.

## Screenshots

Each monitor renders a fixture to a PNG without a broker, a diagnostics port
or a visible window, at 1080×760 points and a fixed 2× scale (2160×1520
pixels), opaque on the native light window background (no alpha channel, so
it reads on any viewer), with the fixture's clock and home directory, UTC
and `en-US`:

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
