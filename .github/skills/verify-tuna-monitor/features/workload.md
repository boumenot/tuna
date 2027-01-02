# Workload

## Sub-features

Time-window selection, native charts and finished-job totals by outcome.

## How to get to it (user POV)

Select **Workload** in the macOS page picker. Use the **Workload window**
picker next to **Last**.

## Driving it with tuna-ax

`proof.sh journey RUN workload`, on a fresh isolated broker, submits one
fixture that exits 0 and one that exits 3. It waits until the broker's
read-only `/analytics/jobs` counts both finishes, then:

1. Presses the **Workload** page. It requires the **Workload window** at
   **24 hours**, **Finished jobs** with **2 jobs**, and **By outcome**
   with **Success** and **Failed (exit code)**.
2. Presses **Running & queued**, then **Workload** again, and requires
   the same window and totals.

## Gotchas

An isolated broker has no old workload. Do not expect dense charts or
nonzero CPU in every bucket, and do not populate history with real jobs.
If analytics is unavailable or the freshly finished fixture is missing,
record the actual state and fail the journey.

**Failing step: changing the time window.** The **Workload window**
picker is a menu picker (`AXPopUpButton`) with the same limitation as the
Recently finished limit: its value can't be set, and opening its menu
takes keyboard focus and can make the hidden monitor quit. The journey
proves only the default 24-hour window and records the change to 7 days
as failed. Product follow-up:
[#246](https://github.com/boumenot/tuna/issues/246).

The page loads analytics when it opens, when the window or the live
state changes, and then every 60 seconds. It asks for hour-aligned
buckets up to the current whole second, and for about a second after a
finish that request still omits it. Opening the page then showed
**1 job** until the next reload, even though a plain
`/analytics/jobs?from=…` query already counted both. So the journey
first waits until the monitor's own request shape counts both finishes.
