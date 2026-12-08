# Job output: approved reference

The self-contained [HTML mockup](prototype.html) records the selected-job
inspector, full-output viewer and CLI presentation the user approved on
2026-12-06 for [#145](https://github.com/boumenot/tuna/issues/145). Open it
locally; its navigation, output filters and timestamp toggle work with
illustrative data. The rules are shared choice C20 in the
[monitor UI contract](../README.md), and
[`output-status.json`](../output-status.json) holds the cases both monitors
and the CLI must reproduce.

The design preserves the [#144 reference](../failure-reasons/README.md):
compact rows, their plain-language reason line, outcome colours and selection.
No captured output appears inline in the list. The current 1080 x 760 monitor
window and 290-point inspector are retained on both platforms. Context and
output share a scrolling inspector; output also scrolls horizontally rather
than wrapping diagnostic lines.

## Views

- [Monitor](monitor.png): macOS and Windows presentation, selected failed
  job, reason box and all seven context fields.
- [Inspector output](tail.png): the same inspector scrolled to its last
  20 lines, stderr tint and `err` badges, sizes and **Show full output**.
- [Full output](viewer.png): scrollable retained start/end output, stream
  filters and elapsed timestamps enabled to demonstrate the grey column.
  The HTML starts with timestamps **off**.
- [Capture states](states.png): captured, truncated, both terminal,
  opted-out, expired, both directions of partial capture and a proposed
  incomplete-capture message.
- [CLI examples](cli.png): default output, stream prefixes, elapsed/wall
  timestamps, tail and stream filters, skipped-middle marker and job detail
  with the last 10 lines.
- Close-ups for legibility: [viewer timestamps and `err` badges](viewer-closeup.png)
  and [CLI elapsed/wall timestamps and stream tags](cli-closeup.png).

All PNGs are rendered at 2x scale.

Stored sizes are compressed zstd; raw sizes describe captured streams.
The 5 MiB cap retains about the first 1 MiB and last 4 MiB compressed.
The cap counts stored compressed bytes; raw and skipped sizes are uncompressed
bytes. The sample's 81.4 MiB raw keeps about 43 MiB raw in 5.0 MiB stored
(roughly 8.6x log compression) and skips 38.2 MiB raw.
The viewer's exact raw skipped byte/line marker supplements the shorter
inspector status. Output older than 30 days expires independently of job
history; context, outcome and original size statistics remain.

Per-line timestamps are runner receive times, not program write times.
They are stored at nanosecond precision and displayed with six fractional
digits (microseconds): elapsed `+0:01.851279`, wall `15:41:03.851279`.
OS clock accuracy is not guaranteed to 1 µs, so the last digits indicate
ordering resolution rather than measured accuracy.
The sample job is one consistent long, noisy run started at
15:41:02.000000: `go test -race -v` streams verbose tick logs, reports its
first race at `+0:01.851279`, keeps logging for about 412,000 lines (the
skipped middle) and prints `--- FAIL: TestConcurrentAdmission (227.46s)` at
`+3:49.304377` (15:44:51.304377). The monitor row and inspector therefore
show it finishing at 15:44 after 3m 49s, truncated.
Separate pipes make cross-stream order approximate. The illustrative
external Go package emits race-detector output on stderr and Go test
summaries on stdout; it does not imply a race in Tuna.

## Decisions at approval

1. Every context field stays visible in the scrolling inspector; there is
   no disclosure.
2. **Capture incomplete** is the wording for a capture error or a finished
   job whose final capture frame is missing. Capture failures are recorded
   separately from the job's outcome and never change it.
3. A stream that was not captured is disabled in the viewer's filter.

## Output viewer refinement (#155)

The later approved contract replaces the timestamp checkbox with persisted
Off / Elapsed / Local / UTC choices and adds persisted **Wrap lines** (off by
default). Local and UTC use capture start plus elapsed receive time, with six
fractional digits and `Z` for UTC; the date appears when crossing midnight in
the displayed zone. Hover tooltips show full timestamps in both zones. Clock
adjustments during capture are not reflected, and buffering may delay records.

Long lines scroll horizontally with a visible scrollbar, and row tints span the
common content width. Optional wrapping uses a hanging indent and a `↪` gutter
marker on continuations; selection, copying and accessibility retain logical
lines. The tail follows the same preferences but is not selectable: click it,
or focus it and press Space/Return, to open the full viewer. There is no separate
open button. Incomplete capture remains visible in the header and accessible
action; empty, expired and uncaptured output cannot be opened.

These refinements supersede the corresponding controls in the original
illustrative mockups. The shared `output-*` fixtures provide the paired native
review evidence.

## Original mockup validation

The PNGs were rendered at 2x with headless Chrome from this HTML and
visually reviewed. They are illustrations; the apps' fixture renders
(`job-output` and `job-output-viewer`) are the implemented presentation.
