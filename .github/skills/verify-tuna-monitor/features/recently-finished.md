# Recently finished and job output

## Sub-features

Completion window and outcome filter, selected-job details, and retained
output with stream filtering.

## How to get to it (user POV)

Click **Recently finished** in the macOS page picker. Select a row and use
the output button in its inspector.

## Driving it with tuna-ax

`proof.sh journey RUN finished` submits ten fixtures that exit 0 and an
eleventh, `f11`, that exits 3. Each prints `<label> marker` to stdout,
which the runner captures. It then:

1. Presses the **Recently finished** page. It requires the default
   **Finished job window** of 50 with all 11 jobs, and **All 11**,
   **Success 10** and **Failed 1**.
2. Presses **Failed**. Only the `f11` row may remain in the table. It
   presses **Success**, where `f11` must be gone, then **All**.
3. Presses the `f11` row. The inspector must show its UUID, its command
   and its reason, **Exited with code 3**.
4. Presses the `f01` row. The inspector's output tail must contain
   `<f01 label> marker`. Pressing **Show full output** must open the
   **Output** window, whose **Retained output** contains the same marker.
5. Presses **Back to selected job**. The Output window must close, with
   `f01` still selected.

## Gotchas

A fixture with stdout attached to a terminal may not have retained stdout.
An unavailable output button or missing marker fails the output journey;
a count or unrelated job's output is not a substitute. Use the inline
viewer rather than opening external links or inspecting real job output.

The hidden journey checks the default limit and unfiltered output without
opening any menus. The [consented visible journey](../SKILL.md#consented-visible-picker-journey)
checks all Finished job window, output Time and Streams values, including
disabled choices on partially captured output.

The outcome ribbon above the table always covers the full window, so an
outcome filter changes only the table rows, which end in `, elapsed`.

In two of seven runs, `press "All"` right after **Success** returned
`kAXErrorFailure` (-25200), with the pointer and focus unchanged, and
once **Recently finished** did the same right after a fixture finished;
120 presses of the outcome tabs on an idle two-job history all
succeeded. Sampling the pointer and focus before looking the control up
did not prevent it. Journeys therefore press a rejected selection once
more (see [Drive](../SKILL.md#drive)); a toggle is never repeated.
