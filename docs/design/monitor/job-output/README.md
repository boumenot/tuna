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

Stored sizes are compressed zstd; raw sizes describe captured streams.
The 5 MiB cap retains about the first 1 MiB and last 4 MiB compressed.
The viewer's exact raw skipped byte/line marker supplements the shorter
inspector status. Output older than 30 days expires independently of job
history; context, outcome and original size statistics remain.

Per-line timestamps are runner receive times, not program write times.
They are stored at nanosecond precision and displayed with six fractional
digits (microseconds): elapsed `+0:02.531764`, wall `15:41:04.531764`.
OS clock accuracy is not guaranteed to 1 µs, so the last digits indicate
ordering resolution rather than measured accuracy.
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
The full-output and CLI PNGs were re-rendered with headless Chrome after the
microsecond timestamp revision.
JavaScript syntax and required content were checked. Live browser interaction
checks were not run: browser access approval was denied. The controls are
included for user review, but their click behaviour is not independently
verified. Native application tests and CI are not applicable to this
mockup-only change.
