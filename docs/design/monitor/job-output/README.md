# Job output: proposal for approval

The self-contained [HTML mockup](prototype.html) proposes the selected-job
inspector and full-output viewer for
[#145](https://github.com/boumenot/tuna/issues/145). Open it locally; its
navigation, output filters and timestamp toggle work with illustrative data.
It is not implemented app behaviour and is not an approved UI contract.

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

## Review questions

1. Does the 290-point scrolling inspector provide enough immediate failure
   context, or should context become collapsible in a subsequent proposal?
   This mockup keeps every context field visible and adds no disclosure.
2. **Capture incomplete** is proposed wording, not a selected schema or
   error policy. Implementation must expose capture failures separately from
   job outcomes and identify what output and size totals are trustworthy.
3. Missing terminal streams must be labelled unavailable in a partial
   capture's full viewer. Its unavailable stream filter should be disabled;
   this mockup's interactive viewer illustrates the both-streams case only.

No runtime, schema, generated binding, Core, app or fixture changes belong
to this proposal. Approval must precede the shared contract/fixture changes
and paired native implementation described in
[Changing the monitor UI](../README.md#changing-the-monitor-ui).

## Mockup validation

The five PNGs were rendered locally from this HTML and visually reviewed.
All PNGs and close-ups were re-rendered at 2x with headless Chrome after the
microsecond timestamp and sample-timeline revisions.
JavaScript syntax and required content were checked. Live browser interaction
checks were not run: browser access approval was denied. The controls are
included for user review, but their click behaviour is not independently
verified. Native application tests and CI are not applicable to this
mockup-only change.
