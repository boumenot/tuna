# Using Tuna

Detailed command-line, queue, control API, event, history, security and
troubleshooting reference. For a first overview, see the
[README](../README.md).

```bash
tuna service [--port 49783] [--data-dir DIR] [--capacity N] [--backfill-limit K] \
  [--event-max-age 24h] \
  [--event-max-count 100000] [--launch-timeout 30s] \
  [--cancel-ack-timeout 5s] [--cancel-completion-timeout 30s]  # per-user broker; one per user
tuna supervise --log ABSOLUTE_PATH [service options]  # Windows: restart the broker after exit
tuna [--port 49783] [--weight heavy|light|N|auto] [--key TEXT] [--priority N] \
  [--repository [HOST/]OWNER/NAME] [--worklog N|[HOST/]OWNER/NAME#N] \
  [--no-wait] [--retries 0-3] [--no-capture] \
  -- <command> [arguments...]
```

`tuna service` takes the non-blocking per-user singleton lock
(`broker.lock`, never unlinked) in the OS account's data directory and opens
`broker.db` in the data directory (default
`~/Library/Application Support/tuna` on macOS, or the account-derived
Local AppData `Tuna` directory on Windows), then serves control gRPC,
unary REST and the runner service on one IPv4 loopback port using plaintext
HTTP/2 and HTTP/1.1. It logs `ready on 127.0.0.1:PORT` once
admission is open and stops cleanly on SIGINT/SIGTERM. Every log line
starts with a UTC timestamp (`2026-12-28T21:28:50.123Z tuna service: ...`).
The log records each job's committed lifecycle: submission (weight,
attempt, repository, agent session and command), runner connection, grant,
start, cancellation request and reason, a queued runner's disconnect and its
kind, and the finish outcome with its detail, including removal at grace
expiry. A second broker exits
75 on the lock even with a different port or data directory (the design leaves
the exit code unspecified); a port conflict exits 70. A per-user launchd agent
on macOS, or a per-user logon task running `tuna supervise` on Windows, can
start and supervise it at login; see the [supervision and installation
guide](supervision.md) for manual-check evidence and limitations.
`--capacity` sets the startup capacity: a positive 32-bit unsigned integer.
Without it, the broker uses `min(processors/3, memoryGiB/4)` clamped to 2–8.
Use [`tuna capacity N`](#live-capacity) to change it until restart.
`--load-limit PERCENT` sets the startup CPU sharing threshold (default 100).
Use [`tuna load-limit PERCENT`](#live-load-limit) to override it until restart.
`--backfill-limit` accepts a non-negative 32-bit integer, defaults to 1,
and 0 disables backfill. The backfill limit is fixed for the broker run.
Existing reservations remain held when capacity changes. The broker accepts
any positive job weight and clamps it to the current capacity at admission.
The runner:

- accepts `--priority` as a signed 32-bit queue-admission priority; the
  default is 1337 and lower numbers go first. Equal priorities follow durable
  queue order. This does not change OS process priority or preempt work.
- needs a broker port: `--port` if given, otherwise the `TUNA_PORT`
  environment variable. Both accept 1–65535; an invalid value, or neither,
  exits 64. The runner has no built-in default port, so for example
  `export TUNA_PORT=49783` lets `tuna -- npm test` omit `--port`.
- requires a running, ready broker and a command after `--`; an
  unreachable, incompatible or recovering broker exits 69. There is no port
  discovery, no fallback and no implicit broker start.
- registers a stream with a fresh runner incarnation, waits in the queue
  (or, with `--no-wait`, exits 75 when not admitted), then durably claims
  the grant before it spawns the command once, without a shell. It seals
  no-future-launch and reports start, finish or launch failure. Cancellation
  remains responsive while a claim reply or finish report is delayed; the
  runner fences its local launch and ignores a late claim reply.
- sets `TUNA_JOB_ID` to the job ID in the command's environment. A nested
  `tuna` that sees a valid marker runs its command directly, without the
  broker; an invalid marker exits 64.
- exits with the command's status (128+N for signal N; 127 not found,
  126 not executable). Cancellation kills the command root with SIGKILL.
  SIGTERM/SIGHUP are forwarded to the command; SIGINT is left to the
  terminal's process group. A signal before launch exits 128+N and the
  command never starts; the runner first cancels its job, which finishes at
  once as cancelled before start with a reason naming the signal (for
  example `runner interrupted by SIGTERM before launch`) and frees its
  place. Only if the broker cannot record the cancellation is a queued job
  left to the disconnect grace below. Resubmitting joins the back of the
  queue, so let a queued run wait, or cancel it deliberately with
  `tuna cancel`.
- captures the command's stdout and stderr for the broker while still
  passing every byte through, unless `--no-capture` is given. A stream that
  is a terminal passes straight through and is not captured; stdin is
  unchanged. Capture failures are recorded but never change the job's
  outcome or exit status. See [captured output](#captured-output).
- retries an eligible nonzero exit (not a signal, cancellation or
  force-start) only with `--retries`, immediately, linking each attempt to
  the previous job.
- treats any unconfirmed claim, finish or release as held: it never spawns
  after an ambiguous claim, never resubmits under a new key and never
  relaunches on recovery. A broker lost while the command runs does not
  stop the command; its exit status still propagates, and the reservation
  stays held until the broker verifies the exit. After a runner signal, the
  runner tries to deliver a finish report for at most one second, so a
  session stop is not held by an unreachable broker; an undelivered report
  likewise leaves the reservation held until the broker verifies the exit.

The queue uses strict priority without aging, so a stream of lower-numbered
jobs can starve higher-numbered ones. Use
`tuna priority --job UUID --priority N` to change a queued job's priority,
or `tuna reorder` to place it explicitly; reorder clamps the job's priority
to its new neighbours when
needed. Bounded backfill can admit an eligible follower past a capacity-blocked
head. Force-start remains an explicit exception to normal admission.

The configurable launch-investigation clock starts at reservation commit.
When it expires, an unresolved launch without a definite outcome, reported
root or no-launch proof is marked `UNKNOWN`; the reservation remains held.
Cancellation has separate acknowledgment and completion deadlines. These
monotonic clocks restart their full current interval once a restarted broker
is ready; downtime is not charged. A timeout is never proof of exit.

For release, the broker separately discovers stable descendants using Darwin
PID/start identities and persists them. A failed or unstable identity scan
holds the reservation; a missing process in a scan is not exit evidence.
Discovery is best effort, so a descendant missed before reparenting or a
broker crash can survive release. On cancellation the runner freezes its
root, stops the descendants it can enumerate, then kills the tree; if that
fails it reports `ReportCancelFailed`. After a recorded takeover the broker
freezes and kills the tracked root and descendants (never the runner) with
fingerprint-checked signals: each signal is sent only when the PID's start
time is unchanged, the start is in the current boot, the process is not a
zombie and its uids equal the broker's. This is best effort, not
identity-bound: between the last check and `kill` the process can exit and
its PID be reused, and no timing bound is claimed. A signal, mismatch or
skipped signal is never exit evidence. A reservation without sufficient exit or
no-launch evidence stays held, including a claimed job whose root is unknown.
Process-observation failures are logged without replacing a reported native
outcome. The reported unreconciled count includes every unreleased reservation
from an earlier broker run and current reservations with outcome, cancellation
or takeover evidence.
Service identity, REST/CORS and submission equivalence are specified in the
[design](design.md#6-apis-port-and-local-access-risks).
Both APIs are unauthenticated; any local process, and potentially any web
page permitted by the browser, can access exposed data and controls.

For resource history, the broker samples the observed process tree every five
seconds, checkpoints summaries at most once per minute during a run, and
stores the final summary with the outcome. Root runtime uses the runner's
monotonic exit observation and is unknown if that observation fails. CPU
includes the root's final wait counter when available; peak CPU uses 100% per
logical core, and peak memory is the largest sampled sum of process RSS.
Missing measurements remain unknown. Summaries are always partial or
unavailable: short-lived or reparented children and spikes can be missed,
summed RSS can double-count shared pages, and total tree CPU can be incomplete
or double-counted. A restart marks potentially lost samples partial. These
historical measurements never control admission or release.

The runner records the job's repository, branch and commit from the working
directory's git checkout: `HEAD`, the current branch (absent when detached)
and the host and `OWNER/NAME` of the branch's upstream remote, else
`origin`, when its URL is an `https`, `ssh` or `user@host:` GitHub-style
URL. The host is stored as `extra["repository_host"]`. Anything git cannot
report, within a 2-second limit, stays unknown. `--repository` names
another repository; the checkout's branch and commit are then kept only
when it is the same repository. `--worklog N` belongs to the job's
repository and is stored qualified as `OWNER/NAME#N` when that is known;
`--worklog [HOST/]OWNER/NAME#N` names its repository explicitly. With a
known host, `extra["worklog_url"]` records the issue URL. A runner started
by a Copilot agent records `COPILOT_AGENT_SESSION_ID` as `agent_session`
and `AI_AGENT` as `extra["ai_agent"]`. The client reports its OS from the
Go platform and, on macOS, its version from `kern.osproductversion`
(`ClientInfo.os_version`). gRPC clients may supply any of these fields,
plus purpose, target, configuration and validated extra metadata.
`tuna job --job ID` prints the recorded repository, branch, commit,
worklog and its URL, agent session and its app link, and client.

On macOS 26.7.3/arm64 (Apple A18 Pro), a locked benchmark on 2026-11-26
observed about 507 system processes and measured 7.89–8.56 ms wall time and
about 1.13 MB of Go allocations per snapshot (three runs of 30 snapshots).
This includes launching `ps`, but not the child's CPU/allocations, per-job
aggregation or checkpoint writes; cost can grow with the process table.
Reproduce with:

```bash
"$HOME/.local/bin/tuna" --port 49783 -- nix develop -c go -C apps/tuna test ./jobmetrics -run '^$' \
  -bench '^BenchmarkDarwinSnapshot$' -benchtime=30x -benchmem -count=3
```

## Security and local access

The control domain uses the same scheduler and SQLite store as the runner,
not a REST-specific queue. The service default is port 49783; a bind conflict
is an error, never an automatic port change. It binds `127.0.0.1` only.
Host/HTTP authority checks accept that loopback listener or `localhost`;
these checks, loopback binding, CORS and private storage are **not
authentication**. Other local users/processes can read commands, arguments,
attribution and retained history, submit jobs through gRPC once runner RPCs
are served, and invoke
destructive controls. Any browser origin may read/control REST when the
browser permits local-network access. There are no tokens or API prompts.
REST responds with `Access-Control-Allow-Origin: *` (no credentials), permits
route-supported methods and the `Accept`/`Content-Type` headers in preflight,
and acknowledges supported private-network preflights; browser permission
and local-network restrictions still apply and are not bypassed.

Control commands use `--port` if given, otherwise `TUNA_PORT`, otherwise
49783; an invalid `TUNA_PORT` exits 64. `tuna service` and `tuna supervise`
ignore `TUNA_PORT`: the broker listens on its `--port` (default 49783), so
set the variable to the port the broker was started with.

Control commands:

```bash
tuna status --port 49783
tuna capacity 4 --port 49783              # change admission capacity until restart
tuna load-limit 160 --port 49783          # change the CPU sharing limit until restart
tuna queue --json
tuna jobs --page-size 50                    # newest-first history and live jobs
tuna jobs --page-token TOKEN                # next page, with unchanged filters
tuna job JOB_UUID                           # or --job JOB_UUID; adds capture and last 10 lines
tuna weights                                # read-only automatic-weight suggestions
tuna wait JOB_UUID [--timeout DURATION] [--port PORT]
tuna logs JOB_UUID [--streams] [--timestamps[=elapsed|wall|utc]] [--tail N] [--stdout|--stderr]
tuna pause
tuna resume
tuna reorder --job JOB_UUID --front         # or --back/--before UUID/--after UUID
tuna cancel --job JOB_UUID --reason 'stop'
tuna force-start --job JOB_UUID
tuna maintenance begin [--wait] [--deadline DURATION]  # upgrade barrier; --wait until quiescent
tuna maintenance status
tuna maintenance end                        # restore the mode before maintenance
tuna version [--json]                       # this executable; no broker needed
```

Maintenance is a durable upgrade barrier: it blocks normal, no-wait and
forced admission and `tuna resume`, survives broker restarts, and lets
running jobs finish. It is quiescent once no reservation remains;
`begin --wait` waits for that. With `--wait` the broker gets a ten-minute
drain deadline by default (`--deadline DURATION` changes it; `--deadline 0`
disables it; without `--wait` only an explicit `--deadline` sets one). If
jobs still hold reservations when it passes, the broker restores the previous
mode itself and the command exits 75 naming each job it waited on (ID,
worklog or repository, running time and command). Only the begin that enters
maintenance arms a deadline; repeating it keeps the current one. The wait's
`--timeout` defaults to the deadline plus five minutes (one hour without a
deadline) and also exits 75 if it expires after the broker acknowledges the
begin. If the begin request itself times out, the outcome is unknown (exit
70); check `tuna maintenance status`. If a begin that asked for a deadline
finds maintenance on without one, because the broker predates `--deadline` or
another client began maintenance first, it exits 70 and leaves maintenance
on: run `tuna maintenance end` if this command began it, or pass
`--deadline 0` for an unbounded drain. While broker storage is unavailable
the wait cannot tell the mode, so it keeps waiting and exits 75 at the
timeout if the state is still unconfirmed.
`tuna status` reports the drain, for example
`Maintenance: draining, waiting on 1 job (grobid-rs#31, 3h 12m); gives up at 14:32`
or `Maintenance: drained, ready to upgrade`. Jobs submitted during
maintenance queue normally; queued runners keep their places and print that
the broker is in maintenance. `end` restores the previous mode, so a paused queue stays
paused. See [supervision](supervision.md#upgrade-and-uninstall).

Controls default to port 49783 and a total five-second RPC deadline
(`--timeout 10s` overrides it); runners still require an explicit port.
`--json` emits protobuf JSON including scalar defaults while omitting unknown
optional values. `tuna status --json` and `/status` group available 1-, 5- and
15-minute load averages in that order. Human output labels forced jobs `FORCED`,
shows each finished job's `outcome=` and, for anything but success, a
plain-language `reason=` (`tuna job` prints a `Reason:` line) using the
monitors' wording from
[failure reasons](design/monitor/README.md#failure-reasons),
shows job times in the local time zone and reports available load averages;
only the 1-minute load affects admission. These are the last values sampled
for an admission decision, not a continuous poll; the monitor sees updates
when a status event is published, so readings can lag. Usage errors exit 64.
Ordinary controls exit 70 on RPC or output failure and 0 on success; see
the maintenance timeout above and the job wait statuses below. Error output
includes the gRPC code and stable reason. All CLI controls execute without
confirmation, including cancel and force-start; monitor confirmations
remain the monitor's responsibility.

Unary REST routes are `/health`, `/status`, `/queue`, `/weights`, `/jobs`,
`/jobs/{job_id}`, `/jobs/{job_id}/output` and `/submissions/{idempotency_key}` for inspection;
POST `/queue/pause`, `/queue/resume`, `/queue/maintenance/begin`,
`/queue/maintenance/end`,
`/jobs/{job_id}/move`, `/priority`, `/cancel` and `/force-start` invoke controls;
priority accepts `{"priority": N}`.
DELETE `/jobs/{job_id}` and `/history?finishedBefore=...`
delete safe terminal history. GET `/analytics/jobs?from=...&bucket=3600s` returns
workload analytics: per-bucket job starts, finishes, peak concurrency and
average occupied capacity, a finished-job summary overall and by outcome,
and with `includeHostCpu=true` whole-machine CPU and memory. Buckets align to
the UTC epoch and are clipped to the range; metrics without data are absent,
never 0, and each summary metric reports how many jobs contributed. Brokers
older than this RPC return gRPC `UNIMPLEMENTED` (REST: 404 route not found). Time query parameters such as `queuedAfter`,
`queuedBefore` and `finishedBefore` accept RFC 3339 timestamps; encode `+` in
offsets as `%2B`. Responses use protobuf JSON: timestamps are RFC 3339 strings,
durations are strings such as `"1.234s"`, scalar defaults are emitted and
unknown optionals are absent. Errors use
`google.rpc.Status` JSON with the same code/message/details as gRPC.
`GET /jobs?states=JOB_STATE_FINISHED&orderByFinishedAt=true` orders retained
finished jobs by `(finished_at, job_id)` descending; without that option the
order remains `(queued_at, job_id)` descending. Each page includes the
event sequence read atomically with that page. Cursors are keyset-based, not
cross-page snapshots, and completion timestamps are wall-clock observations
that can move backwards.

### Live capacity

`tuna capacity N` accepts a positive 32-bit unsigned integer. Increasing
capacity immediately checks queued work against the existing scheduling
rules. Decreasing it keeps all held reservations and admits new work only
when it fits; a new reservation's weight is clamped to the current capacity.
The command does not change pause, maintenance, recovery, or force-start
behavior. Restarting reapplies the startup `--capacity` or the automatic
default; there is no reset command. Upgrade the broker if it does not
support the command.

### Live load limit

`tuna load-limit PERCENT` accepts a positive whole percent and reports the
effective setting on success and in `tuna status --json`. The broker
compares the one-minute load average with the logical processor count times
`PERCENT / 100`; 100 means one unit of load per logical CPU, and values
above 100 allow more sharing. An increase rechecks
admission immediately, but the 25% free-memory floor and 60-second settling
period still apply. The limit affects jobs that would share the machine,
not the first job or already held reservations. Restart restores the
startup flag or the default. Older brokers require an upgrade.

`tuna status` and both monitors keep the raw 1m, 5m, and 15m load averages
where available. When the head fits the remaining slots but cannot share
the machine, the queue-head message gives the relevant percentages, for
example `Waiting for CPU load: 302% of 6 cores (limit 100%)`. Other warnings
identify the free-memory floor, settling interval, or unavailable readings.

Windows estimates load rather than reading a Unix load average. About every
five seconds, even when no Tuna jobs are queued, the broker adds the system
processor queue length to its estimate of how many logical CPUs are busy.
Each average starts at the first valid reading and smooths later readings
over its own window. If the queue counter cannot be read, only busy CPUs
contribute. Until a valid CPU reading arrives, or while CPU readings are
unavailable, the broker omits load and jobs cannot share the machine.

### Automatic weights

`--weight auto` asks the broker to choose the weight from this work's own
past runs; it is opt-in per job and every other weight is unchanged. Runs
are grouped by a match key: the repository, the worklog and the command
without wrappers (`env`, `nix develop -c`, `caffeinate`, `time` and similar),
a shell script's setup and output filters, paths and identifiers. `--key
TEXT` (nonempty, at most 256 bytes) replaces the computed key, for example
to group a script's variants. A run is usable when it exited 0, was not
cancelled, ran at least 5 seconds and recorded its total CPU time: the
root's wait accounting on macOS and Linux (every descendant the command
waited for), or the job object's on Windows. Processes that outlive the
command are not counted.

With at least 5 usable runs, the broker takes the 90th percentile of the
newest 20 runs' average cores (total CPU / elapsed) and divides it by the
cores per slot (logical CPUs / capacity), rounding up and clamping to 1 and
the capacity. It raises the weight at once but lowers it by only one step
per 5 new usable runs. With fewer runs the weight is 2. The broker decides
once, when it accepts the submission, and stores the decision with the job,
so a retransmitted submission never changes it. `tuna job` and the job lines
of `tuna queue` and `tuna jobs` explain it, for example `weight=3 (auto: p90
4.3 cores, 20 runs)` or `weight=2 (auto: default, 3 of 5 runs)`, and show
the job's `Match key`; the monitors show it for the selected job.

`tuna weights` (and REST `/weights`) is a read-only report: each match key's
retained jobs, the weight of its latest job, its usable runs, median and
p90 cores, and the weight `--weight auto` would get now. It changes nothing,
so you can compare suggestions with today's weights before using `auto`.
Runs recorded before schema 2 have no total CPU time and are never used.
An older broker does not support `--weight auto`, `--key` or `tuna
weights`; the runner and the command exit 70 and ask you to upgrade the
broker.

### Wait for an existing job

If you're submitting the command yourself, use `tuna -- COMMAND`; it already
blocks until the command exits. If the job was submitted elsewhere, run
`tuna wait JOB_UUID` as a single blocking command (or as a background tool
call that notifies you on completion) instead of sleep-polling. Use the full
UUID from `tuna jobs`. The waiter checks immediately and then once a second
until the broker reports the job finished. It returns immediately for
retained finished jobs, does not print job output, and does not change the
job, including if you interrupt the wait. The default total timeout is
`1h`; override it with a positive duration such as `--timeout 10m`.

| Result | Exit status |
|---|---|
| Process exited or was signaled | Recorded native code, or `128 + signal` |
| Job cancelled before start or waiter interrupted | `130` |
| Job missing or history already deleted | `66` |
| Broker unavailable, incompatible, or connection lost | `69` |
| Launch failed, removed after disconnect, unknown or invalid outcome, or unexpected broker response | `70` |
| Wait deadline expired | `75` |
| Invalid arguments | `64` |

Observer errors and broker-only outcomes print a diagnostic to stderr;
the recorded process code can overlap those statuses. A broker-side deadline
error is reported as a wait timeout only once the overall deadline has elapsed.
The waiter does not reconnect after broker loss. Once the broker is back, run
a new wait for the same job ID to read its current outcome.

### Captured output

The broker keeps up to 5 MiB of zstd-compressed output per job: about the
first 1 MiB and the newest output, skipping the middle. The cap is on
compressed bytes; raw and skipped sizes are uncompressed. Output is deleted
30 days after the job finished ("Output expired"; its sizes remain) and
with the job's history. Timestamps are stored in nanoseconds and shown in
microseconds; OS clocks are not guaranteed to be accurate to 1 µs.

`tuna logs JOB` prints the retained output as the terminal showed it:
stdout to stdout, stderr to stderr. `--streams` prefixes each line with
`out │ ` or `err │ ` on stdout; `--timestamps` prefixes the elapsed time
since the command started (`+0:02.531207`), and `--timestamps=wall` the
local wall time (`15:41:04.531207`); `--timestamps=utc` uses UTC
(`23:41:04.531207Z`). These are capture-start plus elapsed receive times, not
program write times. Child buffering can delay output; clock adjustments during
capture are not reflected. `--tail N` (at most 10,000) prints the
last N lines; `--stdout` or `--stderr` selects one stream. A skipped middle
prints `··· 38.2 MiB, 412,903 lines skipped ···`. A job without captured
output, or whose output expired, prints a note on stderr and exits 0.
`--json` is not supported. `tuna job` adds a `Capture:` line such as
`Truncated · 81.4 MiB raw · 5.0 MiB stored · 38.2 MiB skipped` and the last
10 lines.

`GET /jobs/{job_id}/output` returns the same plain text with its summary.
Query `startIndex` and `limit` (default 1,000, at most 10,000) page forward,
`tail` returns the last records instead, and `stream=stdout|stderr` filters.
Brokers older than this RPC return gRPC `UNIMPLEMENTED` (REST: 404 route not
found); a runner whose broker is older continues without capture.

To follow broker events without polling:

```bash
curl -N http://127.0.0.1:49783/events
```

The first `snapshot` contains current status, queue and active jobs; subsequent
named events contain protobuf JSON. Copy the last fully processed `id` to
resume retained events, for example:

```bash
curl -N -H 'Last-Event-ID: ID_FROM_PREVIOUS_STREAM' http://127.0.0.1:49783/events
```

Alternatively use `?afterEventId=ID_FROM_PREVIOUS_STREAM`. A reconnect after a
broker restart, expired retention or history deletion requires a fresh
snapshot: discard the ID and reconnect without it. Replay is historical, not
proof of current health; a heartbeat shows the initial replay has ended, but
newer events may still be in flight. A `stream_error`, disconnect or missed
heartbeats means the feed is no longer current. See the
[SSE contract](design.md#rest-event-delivery)
for framing, errors, timeouts and resynchronization. Runner-lifecycle calls
remain gRPC-only.

Health reports the broker's protocol range (`min_protocol_version` to
`protocol_version`); a runner, control command or monitor works with any
broker whose range includes its protocol, and refuses others clearly. The
service version is informational, and each runner reconnect re-checks
health. For the incompatible prerelease-to-1.0.0 transition, follow the
[first-release cutover](supervision.md#first-release-cutover) instead of
mixing prerelease and released components.

gRPC `WatchEvents` starts from an atomic snapshot/cursor at sequence 0;
reconnects resume after the last processed sequence. The service maintains
separate bounded replay (initial 24 hours/100,000 events, configurable via
the control options); job history is retained indefinitely until explicitly
deleted. `OUT_OF_RANGE / EVENTS_EXPIRED` means discard the cursor and refresh
with sequence 0, including after pruning/history deletion or a replaced
database. Replayed events are past state, not evidence of a live broker.

## Troubleshooting

- **Runner missing:** confirm `~/.local/bin/tuna` on macOS or
  `%LOCALAPPDATA%\Tuna\bin\tuna.exe` on Windows exists. Do not run heavy
  work unlocked.
- **Broker unavailable (exit 69):** check `tuna status --port 49783`, the
  launchd agent or Windows logon task and its log
  ([supervision](supervision.md)). An
  incompatible broker means the runner, broker and monitor come from
  different builds; replace them together.
- **Waiting:** read the reason (queue, capacity, settling or resources), let
  the admitted job finish, or cancel your own run normally. Never delete
  broker state or the lock.
- **Monitor not live:** it shows the last known state, dimmed with its age,
  and refuses controls until it reconnects.
