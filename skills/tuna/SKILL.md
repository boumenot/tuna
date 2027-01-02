---
name: tuna
description: Run heavy builds, full or coverage test suites, integration tests, benchmarks, and emulators through the shared tuna broker so parallel sessions do not overload this machine.
---

# Heavy work on this machine

Development sessions in this account share one Tuna broker. Run heavy work
through its installed runner so concurrent jobs are admitted together.

## What counts as heavy

Run through the broker:

- App, APK, release, or Docker image builds
- Full or coverage test suites, integration tests, and benchmarks
- Emulators and simulators for their whole lifetime
- Anything else expected to load the machine for more than a minute

Run linters, formatters, type checks, analyzers, package installs, single test
files, small focused tests, and quick scripts directly. Ordinary servers and
watchers do not need the gate unless they perform heavy work.

## How to run

Use the installed runner by absolute path and specify the shared broker port.
On macOS and Linux:

```bash
tuna="$HOME/.local/bin/tuna"
[ -x "$tuna" ] || {
  echo "tuna runner missing: $tuna" >&2
  exit 1
}

"$tuna" --port 49783 -- npm run build
"$tuna" --port 49783 -- dotnet test
"$tuna" --port 49783 --weight light -- pytest tests/unit
```

On Windows PowerShell:

```powershell
$tuna = Join-Path $env:LOCALAPPDATA 'Tuna\bin\tuna.exe'
if (-not (Test-Path -LiteralPath $tuna -PathType Leaf)) {
  throw "tuna runner missing: $tuna"
}

& $tuna --port 49783 -- cmd.exe /d /c npm.cmd run build
& $tuna --port 49783 -- dotnet test
& $tuna --port 49783 --weight light -- pytest tests/unit
```

Run from the project directory. Put the command and its arguments after `--`.
The runner does not invoke a shell. On Windows, run `.cmd` and `.bat` files
through `cmd.exe /d /c`, as in the `npm` example above (`/d` disables
AutoRun commands). Do not pass these files directly to Tuna. PowerShell's
`&` invokes the runner path, including when that path contains spaces.

In PowerShell automation, check `$LASTEXITCODE` immediately after each
Tuna invocation; a nonzero native exit code does not throw automatically.
For example, `if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }` stops a
script instead of continuing after a failed build.

Invoke a shell **inside** Tuna for shell built-ins, pipelines or multiple
commands, so all heavy stages share the admission. Do not pipe Tuna's
output into another heavy command outside the gate. In Bash on macOS and
Linux, `pipefail` preserves an upstream failure:

```bash
"$tuna" --port 49783 -- bash -o pipefail -c 'npm run build 2>&1 | tee build.log'
```

On Windows, this PowerShell pipeline preserves the test exit code and also
fails if the output step fails:

```powershell
& $tuna --port 49783 -- powershell.exe -NoProfile -Command `
  'dotnet test | Tee-Object -FilePath test.log; $ok = $?; $code = $LASTEXITCODE; if ($null -ne $code -and $code -ne 0) { exit $code }; if (-not $ok) { exit 1 }'
```

For pipelines with multiple native programs, explicitly check each program's
status; PowerShell's `$LASTEXITCODE` only holds the most recent native exit
code. Tuna returns the admitted command's exit status.

Heavy weight is the default (2 units); `--weight light` uses 1 unit for medium
jobs that may share capacity. A positive integer weight is also accepted; the
broker clamps a weight above its capacity to the capacity, so the job takes
every slot. `--weight auto` (opt-in) lets the broker choose from the same
work's past runs and uses 2 until it has 5 usable runs; `tuna weights` shows
what it would choose. The runner waits for admission;
do not bypass it because it is waiting. `--no-wait` returns 75 if the broker
does not admit the job immediately.

The broker must already be running and ready. To check it on macOS and
Linux:

```bash
"$HOME/.local/bin/tuna" status --port 49783
```

On Linux the broker is the systemd user unit
`com.github.boumenot.tuna.service`. Without lingering it stops when the
account's last session ends; report a stopped unit instead of starting a
broker yourself.

On Windows:

```powershell
& "$env:LOCALAPPDATA\Tuna\bin\tuna.exe" status --port 49783
```

If the runner is missing or the broker is unavailable, incompatible, or
recovering, report the problem rather than running heavy work unlocked. The
runner reports an unavailable broker with exit code 69; a command may itself
return 69 or 75, so inspect the diagnostics.

If the runner reports that the broker is in maintenance, the job stays
queued while the broker is upgraded and runs afterwards; keep waiting.
`tuna status` names the jobs the drain waits on and when it gives up. Do
not run `tuna maintenance end`, `resume` or `force-start` to get past it
unless the user asks.

## Queued runs

A queued run keeps its place only while its runner is alive. Do not stop,
kill or time out a waiting runner in order to resubmit it: the job is
cancelled, and the new submission joins the back of the queue. Run tuna
commands with a timeout long enough to cover the wait, or in the background,
and let a queued run wait until it is admitted. To abandon a run on
purpose, cancel it with its job ID (`tuna cancel --port 49783 --job JOB_ID
--reason '...'`), or stop its runner once and don't resubmit. Interrupting
a runner before launch exits 128+N and records the job as cancelled before
start, with the signal as the reason.

To wait for an existing job submitted elsewhere, run
`tuna wait JOB_UUID --port 49783` with the full UUID. Use one blocking
background tool call that notifies you on completion instead of alternating
`sleep` and status checks. The command returns the job's recorded result,
times out after `1h` by default (override with `--timeout`), and never
cancels the job. Inspect stderr to distinguish a wait error from an
overlapping job exit code. For a command you submit yourself, keep using
the blocking `tuna -- COMMAND` runner.

## Safety

- Never use another gate or a repository-local runner unless it delegates to
  this installed tuna runner and shared broker. Different gates do not exclude
  one another. Report conflicting repository instructions instead of
  bypassing the shared broker.
- Do not change broker port, capacity, or scheduling settings ad hoc, launch a
  second broker, or delete broker state or lock files. `tuna capacity N`
  and `tuna load-limit PERCENT` override the shared broker's admission
  settings until restart; use them only when the user explicitly asks for
  the corresponding change, never to get a job admitted.
- The runner sets `TUNA_JOB_ID` in the admitted command. Nested tuna calls
  with that marker run directly under the existing admission. Never forge the
  marker or use it for unrelated or detached work.
- Use `--worklog N` only when the worklog number is known; do not infer it from
  a branch name.
- Do not put secrets in command arguments: the broker records job arguments
  and its local control API is unauthenticated.
- Repository instructions may add stricter requirements but must not introduce
  a second gate or run heavy work unlocked.
