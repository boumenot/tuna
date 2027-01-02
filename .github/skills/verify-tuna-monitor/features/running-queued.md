# Running and queued

## Sub-features

Active, Running, Queued and Attention tabs; held slots, admission order
and the selected-job inspector.

## How to get to it (user POV)

Select **Running & queued** in the macOS page picker. Tabs and job rows
are on the left; click a row to show its inspector on the right.

## Driving it with tuna-ax

`proof.sh journey RUN active` pauses the queue and submits held fixtures
`f01` and `f02`, in that order, and requires both to be `JOB_STATE_QUEUED`
with no start marker. It then:

1. Presses **Active** and requires both rows and `0/2 held · 2 free`
   (`serve` fixes the test broker's capacity at 2).
2. Presses **Queued** and requires both rows and admission chips 1 and 2.
   Pressing chip 1 must select `f01` in the inspector (the **Selected
   job** heading carries the job UUID as its help) and chip 2 must
   select `f02`. This proves the admission order.
3. Presses **Attention** and records what it shows while paused.
4. Doctor, then presses **Resume Queue**. After `f01` starts, the
   **Running** tab must show it with `1/2 held · 1 free`. After `f02`
   starts too, it must show both with `2/2 held · 0 free` and one
   `Weight 1` slot per job. Pressing the `f02` row must select it in the
   inspector.
5. **Queued** must show **Queue is empty** with no fixture row, and
   **Attention** must show **Nothing needs attention**.
6. Releases both fixtures and requires exit 0 from each. It never
   force-starts or cancels.

## Gotchas

Tab counts are dynamic, not literal selectors. A reservation can precede
launch; do not label it as running before the private broker reports
`JOB_STATE_RUNNING`. This journey does not authorize force-start or
cancellation. If the held seed is missing, report the failed precondition.

The broker admits one job, then waits a 60-second resource-settling
interval (`headResourceBlock.check` `SETTLING`) before admitting the
next. So `f02` starts about a minute after `f01`, and the journey waits
up to 90 seconds for it. While the queue was paused, **Attention** showed
neither fixture.
