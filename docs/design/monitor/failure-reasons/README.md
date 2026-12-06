# Failure reasons: approved reference

The [mockup](prototype.html) and [screenshot](approved.png) record the
failed-row design the user approved on 2026-12-06 for
[#144](https://github.com/boumenot/tuna/issues/144). Download the HTML and
open it locally; it is self-contained and uses illustrative, not live, jobs.
It shows the macOS and Windows Recently finished rows, the selected-job
panel and the CLI output for: command not found, couldn't start with its
detail, cancelled with a reason, runner disconnected and `Exited with code N`.

The rules are shared choice C19 in the [monitor UI contract](../README.md),
and [`failure-reasons.json`](../failure-reasons.json) holds the cases both
monitors and the CLI must reproduce.

Decisions confirmed with the approval:

1. Every finished job that did not succeed (Failed, Cancelled and Unknown)
   shows its reason, not only Failed jobs.
2. A termination after a requested cancellation reads `Terminated
   (cancelled)`; one the broker took over reads `Terminated by broker`.
3. Beyond the issue's list, well-known codes are named: exit 137
   (`Terminated`, also Tuna's own Windows termination code), `SIGHUP`,
   `SIGABRT`, `SIGBUS`, `SIGSEGV` and a few Windows NTSTATUS crash codes.
4. The POSIX shell codes 126, 127, 130 and 143 are not interpreted for jobs
   whose client is Windows; there they read `Exited with code N`.

The mockup's second line under the command is also where captured output
([#145](https://github.com/boumenot/tuna/issues/145)) can be added later.
