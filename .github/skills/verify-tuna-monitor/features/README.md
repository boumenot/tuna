# macOS Tuna Monitor feature map

Launch and identify the isolated native instance with the
[verification skill](../SKILL.md). Expected behaviors come from the
[monitor UI contract](../../../../docs/design/monitor/README.md), not from
fixtures substituted for live evidence.

| Feature | `proof.sh journey RUN …` | Journey |
| --- | --- | --- |
| [Live connection and queue controls](connection-queue.md) | `queue` | Live, Pause Queue, submit and observe Queued, Resume Queue, observe Running and Success for the same job. |
| [Running and queued](running-queued.md) | `active` | Two held jobs through the Active, Queued, Running and Attention tabs, slots, admission order and the selected job. |
| [Recently finished and job output](recently-finished.md) | `finished` | Completion window, outcome filter with a failed fixture, selected-job details and the fixture's own output. |
| [Workload](workload.md) | `workload` | Finished-job totals and outcomes for fresh fixtures in the default window. |

Run the [consented visible picker journey](../SKILL.md#consented-visible-picker-journey)
separately for the Finished job window, Workload window, Time and Streams
menus.
