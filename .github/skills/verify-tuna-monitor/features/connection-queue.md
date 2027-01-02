# Live connection and queue controls

## Sub-features

Live connection banner, queue status and pause/resume, with visible
admission of the same job after resume.

## How to get to it (user POV)

Open the native monitor. The banner and queue button are above the
segmented page picker. Use **Running & queued** for the live rows and
**Recently finished** for the terminal outcome.

## Driving it with tuna-ax

`proof.sh journey RUN queue` runs these steps; each UI step is a
`tuna-ax` action from [Drive](../SKILL.md#drive) whose record it prints.

1. Doctor, then require **Live** and **Pause Queue** in the dump and
   press **Pause Queue**. Require **Resume Queue**.
2. Doctor, then submit held fixture `f01` to the private port only, with
   `TUNA_JOB_ID` and `TUNA_PORT` unset. It prints `<label> marker`,
   writes `started` only after admission, and waits up to 180 seconds
   for `release`.
3. Press the **Queued** tab. Require the fixture's row, and from the test
   broker the same UUID in `JOB_STATE_QUEUED` with its start marker
   absent.
4. Doctor, then press **Resume Queue**. Require **Pause Queue**, the same
   UUID in `JOB_STATE_RUNNING` with its start marker present, and after
   pressing the **Running** tab, the fixture's row.
5. Release the fixture and require exit 0. Press the **Recently finished**
   page and the **All** tab, and require the **Success** row for the
   label, with `JOB_STATE_FINISHED` for the same UUID.

## Gotchas

If the fixture times out, starts before resume, is never seen running, or
is missing from finished history, report which observation failed; do not
release early or substitute backend state for the missing UI observation.
A shared bundle ID can select the installed monitor; refuse to act on
anything if Doctor cannot distinguish the windows.

Drive these controls only with `tuna-ax`. Computer Use clicks in the first
native proof moved the user's pointer while they worked in another app,
and their input interrupted two clicks. With `tuna-ax`, each action's
record must show the frontmost app and AX-focused app unchanged. A
pointer move during an action is accepted only when macOS recorded a
hardware mouse move after the action's first pointer sample; in two runs
the user moved the mouse during a press. If an action fails for either
reason, record it and rerun the journey on a fresh `serve`. Record any
control that `tuna-ax` cannot press or select here as a failed step;
never fall back to the pointer.
Launching the monitor executable directly brought its window over the
user's app; `serve` therefore launches it hidden in the background and
fails if the candidate was ever frontmost or focused.

The **Active**, **Running**, **Queued** and **Attention** tabs are
`AXButton`s whose `AXSelected` is not settable, so `select` refuses them;
`press` them. The page picker's segments are `AXRadioButton`s.
