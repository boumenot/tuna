#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat >&2 <<'EOF'
Run-owned isolated broker, monitor and fixture for verify-tuna-monitor.
Usage (from the repository root, after `just build tuna` and
`just build tuna-monitor-macos`):
  proof.sh serve [PORT DIAGNOSTICS_PORT]   keep running until `stop`
  proof.sh prepare-pickers PORT DIAGNOSTICS_PORT
                                           seed fixtures and wait without launching a monitor
  proof.sh pickers RUN --acknowledged       release the visible run only after user acknowledgement
  proof.sh doctor RUN
  proof.sh submit RUN [EXIT]               submit fixture fNN and become its runner until
                                           it exits; held until `release` unless EXIT is given
  proof.sh job RUN LABEL
  proof.sh ax RUN dump | press [--role R] [--contains] LABEL | select LABEL
                                           accessibility-only UI action
  proof.sh journey RUN queue|active|finished|workload
                                           one mapped journey on a fresh serve
  proof.sh release RUN LABEL
  proof.sh withdraw RUN LABEL              stop a fixture's runner, checking PID and start
  proof.sh stop RUN
EOF
  exit 64
}

live_port=49783
root=$PWD
broker_bin="$root/build/tuna/tuna-test-broker"
runner_bin="$root/build/tuna/tuna"
ax_bin="$root/build/verify-tuna-monitor/tuna-ax"
app="$root/build/tuna-monitor-macos/Tuna Monitor.app"
curl_args=(--noproxy '*' -fsS --max-time 3)

die() {
  echo "proof: $*" >&2
  exit 1
}

started() { LC_ALL=C ps -p "$1" -o lstart= 2>/dev/null | sed 's/^ *//; s/ *$//'; }

listener() { lsof -nP -t -iTCP:"$1" -sTCP:LISTEN 2>/dev/null || true; }

await() {
  local limit=$1
  shift
  local n
  for ((n = 0; n < limit; n++)); do
    if "$@"; then return 0; fi
    sleep 1
  done
  "$@"
}

owns() { [ "$(listener "$1")" = "$2" ]; }

load() {
  [ -f "$1/ids" ] || die "no ids in $1"
  local key value
  while IFS='=' read -r key value; do
    case $key in
      run | port | diagnostics_port | app | broker_pid | broker_start | monitor_pid | monitor_start | launch_mode)
        printf -v "$key" '%s' "$value"
        ;;
      *) die "unexpected key in $1/ids: $key" ;;
    esac
  done <"$1/ids"
}

same() { [ -n "$2" ] && [ "$(started "$1")" = "$2" ]; }

exited() { case "$(ps -p "$1" -o stat= 2>/dev/null)" in "" | Z*) true ;; *) false ;; esac }

term() {
  if exited "$1"; then
    wait "$1" 2>/dev/null || true
    return 0
  fi
  if ! same "$1" "$2"; then
    echo "proof: PID $1 identity changed; not signalled" >&2
    return 1
  fi
  kill -TERM "$1"
  if ! await 30 exited "$1"; then
    echo "proof: PID $1 did not exit" >&2
    return 1
  fi
  wait "$1" 2>/dev/null || true
}

teardown() {
  local failed=0
  if [ -z "${monitor_pid:-}" ] && [ -n "${launched:-}" ]; then
    adopt_monitor || true
  fi
  if [ -n "${monitor_pid:-}" ]; then
    if term "$monitor_pid" "$monitor_start"; then
      monitor_pid=
      if [ "${launch_mode:-}" = visible ]; then
        echo "proof: visible monitor stopped; free to use the computer; interruption $(($(date +%s) - launched))s"
        forget_prefs || failed=1
      fi
    else
      failed=1
    fi
  elif [ -n "${launched:-}" ] && [ -n "$(port_monitors)" ]; then
    echo "proof: untracked candidate monitor remains: $(port_monitors)" >&2
    failed=1
  fi
  if [ -n "${broker_pid:-}" ]; then
    if term "$broker_pid" "$broker_start"; then broker_pid=; else failed=1; fi
  fi
  if [ -n "${sampler_pid:-}" ]; then stop_sampler "$run"; fi
  return "$failed"
}

abandon() {
  teardown || echo "proof: something this run started survives" >&2
  echo "proof: kept $run for inspection" >&2
}

focus() { "$ax_bin" focus "$1" >>"$run/focus.log"; }

sample() {
  while [ ! -f "$1/sampled" ]; do
    "$ax_bin" focus sample >>"$1/focus.log" || true
    sleep 1
  done
}

stop_sampler() {
  touch "$1/sampled"
  wait "$sampler_pid" || true
  sampler_pid=
}

port_ok() { [[ $1 =~ ^[1-9][0-9]*$ ]] && [ "$1" -ge 1024 ] && [ "$1" -le 65535 ] && [ "$1" != "$live_port" ]; }

epoch() { LC_ALL=C /bin/date -j -f '%a %b %e %T %Y' "$1" +%s; }

port_monitors() {
  local pid comm
  while read -r pid comm; do
    [ "$comm" = "$app/Contents/MacOS/TunaMonitor" ] || continue
    case " $(ps -p "$pid" -o args=) " in
      *" --port $port --diagnostics-port $diagnostics_port "*) echo "$pid" ;;
    esac
  done < <(ps -axo pid=,comm=)
}

launched_monitors() {
  local pid
  for pid in $(port_monitors); do
    [ "$(epoch "$(started "$pid")")" -ge "$launched" ] && echo "$pid"
  done
  return 0
}

adopt_monitor() {
  local found
  found=$(launched_monitors)
  [ -n "$found" ] && [ "$(wc -l <<<"$found")" -eq 1 ] || return 1
  monitor_start=$(started "$found")
  monitor_pid=$found
}

rendered() {
  local tree
  tree=$(ax "$1" dump 2>/dev/null) || return 1
  [[ $tree == */diagnostics* ]]
}

start_broker() {
  port=${1:-54983} diagnostics_port=${2:-54984}
  local p
  [ "$port" != "$diagnostics_port" ] || die "ports must differ"
  for p in "$port" "$diagnostics_port"; do
    port_ok "$p" || die "port $p must be 1024-65535 and not the live broker port"
    [ -z "$(listener "$p")" ] || die "port $p is in use"
  done
  [ -x "$broker_bin" ] && [ -x "$app/Contents/MacOS/TunaMonitor" ] && [ -x "$ax_bin" ] \
    || die "build tuna, tuna-monitor-macos and tuna-ax first"
  run=$(mktemp -d "${TMPDIR:-/tmp}/tuna-monitor-proof.XXXXXXXX")
  mkdir -m 700 "$run/lock" "$run/state"
  trap abandon EXIT

  env -u TUNA_JOB_ID -u TUNA_PORT TUNA_TEST_LOCK_DIR="$run/lock" \
    "$broker_bin" service --port "$port" --data-dir "$run/state" --capacity 2 \
    </dev/null >"$run/broker.log" 2>&1 &
  broker_pid=$!
  broker_start=$(started "$broker_pid")
  await 30 owns "$port" "$broker_pid" || die "test broker did not own $port"
  curl "${curl_args[@]}" "http://127.0.0.1:$port/health" >/dev/null
}

launch_monitor() {
  launch_mode=$1
  local flags=(-n -F)
  if [ "$launch_mode" = hidden ]; then flags+=(-g -j); fi
  [ -z "$(port_monitors)" ] || die "a candidate monitor already uses these ports: $(port_monitors)"
  launched=$(date +%s)
  open "${flags[@]}" --stdout "$run/monitor.log" --stderr "$run/monitor.log" \
    "$app" --args --port "$port" --diagnostics-port "$diagnostics_port" \
    || die "open failed"
  await 30 adopt_monitor || die "no single candidate monitor process for this launch"
  await 30 owns "$diagnostics_port" "$monitor_pid" \
    || die "monitor $monitor_pid did not own $diagnostics_port"

  printf '%s\n' "run=$run" "port=$port" "diagnostics_port=$diagnostics_port" \
    "app=$app" "broker_pid=$broker_pid" "broker_start=$broker_start" \
    "monitor_pid=$monitor_pid" "monitor_start=$monitor_start" \
    "launch_mode=$launch_mode" >"$run/ids"
  await 30 rendered "$run" || die "monitor window did not render"
}

serve() {
  start_broker "$@"
  focus before-launch
  sample "$run" &
  sampler_pid=$!
  launch_monitor hidden
  local seen=$monitor_pid
  focus after-launch
  echo "RUN=$run"
  cat "$run/ids"

  await 3600 test -f "$run/stop" || true
  focus before-stop
  teardown || die "teardown failed; $run kept"
  trap - EXIT
  focus after-stop
  [ -z "$(listener "$port")" ] && [ -z "$(listener "$diagnostics_port")" ] \
    || die "a private listener remains; $run kept"
  local states stolen
  cat "$run/focus.log"
  states=$(jq -c .state "$run/focus.log" | sort -u | wc -l | tr -d ' ')
  stolen=$(jq -c --argjson pid "$seen" 'select(.state.axFocusedPid == $pid
    or ((.state.frontmost // "") | endswith(" pid \($pid)")))' "$run/focus.log" | wc -l | tr -d ' ')
  rm -rf -- "$run"
  echo "proof: stopped and removed $run"
  [ "$stolen" = 0 ] || die "the candidate monitor held focus or the front in $stolen samples"
  echo "proof: the candidate monitor never held focus or the front"
  if [ "$states" = 1 ]; then
    echo "proof: pointer and focus unchanged from before launch through stop"
  else
    echo "proof: $states distinct pointer/focus states; tuna-ax action records show which, if any, were ours"
  fi
}

doctor() {
  load "$1"
  local ok=1 health diag
  if ! same "$broker_pid" "$broker_start" || ! owns "$port" "$broker_pid"; then ok=0; fi
  if ! same "$monitor_pid" "$monitor_start" || ! owns "$diagnostics_port" "$monitor_pid"; then ok=0; fi
  echo "broker $broker_pid ($broker_start) $(ps -p "$broker_pid" -o comm=)"
  echo "monitor $monitor_pid ($monitor_start) $(ps -p "$monitor_pid" -o comm=)"
  health=$(curl "${curl_args[@]}" "http://127.0.0.1:$port/health")
  diag=$(curl "${curl_args[@]}" "http://127.0.0.1:$diagnostics_port/diagnostics")
  jq -c '{startedAt, serviceVersion}' <<<"$health"
  jq -c '{pid: .monitor.pid, bundlePath: .monitor.bundlePath,
    broker: .broker.address, brokerStartedAt: .broker.startedAt,
    brokerVersion: .broker.serviceVersion, live: .connection.live,
    hasSnapshot: .connection.hasSnapshot, title: .header.title,
    statusLine: .header.statusLine}' <<<"$diag"
  jq -e --argjson pid "$monitor_pid" --arg app "$app" \
    --arg address "127.0.0.1:$port" \
    --arg version "$(jq -r .serviceVersion <<<"$health")" \
    --arg started "$(jq -r '.startedAt | sub("\\.[0-9]+"; "")' <<<"$health")" \
    '.monitor.pid == $pid and .monitor.bundlePath == $app
      and .broker.address == $address and .broker.serviceVersion == $version
      and (.broker.startedAt | sub("\\.[0-9]+"; "")) == $started
      and .connection.live and .connection.hasSnapshot' <<<"$diag" \
    >/dev/null || ok=0
  [ "$ok" = 1 ] || die "doctor failed: target identity not established"
  echo "proof: doctor ok"
}

new_fixture() {
  local code=$1 kind=${2:-} n=1 dir label
  while ! mkdir "$(printf '%s/f%02d' "$run" "$n")" 2>/dev/null; do n=$((n + 1)); done
  dir=$(printf '%s/f%02d' "$run" "$n")
  label=$(label_of "$n")
  if [ -n "$code" ]; then
    printf '%s\n' "printf '%s marker\\n' \"\$1\"" >"$dir/$label"
    if [ -n "$kind" ]; then
      printf '%s\n' "printf '%s error\\n' \"\$1\" >&2" >>"$dir/$label"
    fi
    echo "exit $code" >>"$dir/$label"
  else
    cat >"$dir/$label" <<'SH'
printf '%s marker\n' "$1"
: >started || exit 1
for n in $(/usr/bin/jot 180); do
  [ ! -f release ] || exit 0
  /bin/sleep 1
done
exit 124
SH
  fi
  echo "$n"
}

# exec keeps the PID and start time, so callers record them before the runner execs.
record_runner() { printf '%s\n' "$2" "$(started "$2")" >"$(printf '%s/f%02d' "$run" "$1")/runner"; }

run_fixture() {
  local label kind=${2:-}
  label=$(label_of "$1")
  cd "$(printf '%s/f%02d' "$run" "$1")"
  local cmd=(env -u TUNA_JOB_ID -u TUNA_PORT "$runner_bin" --port "$port" --weight light
    -- /bin/sh "./$label" "$label")
  case $kind in
    stdout) exec /usr/bin/script -q /dev/null /bin/sh -c 'exec "$@" >retained-stdout.log' sh "${cmd[@]}" </dev/null >runner.log 2>&1 ;;
    stderr) exec /usr/bin/script -q /dev/null /bin/sh -c 'exec "$@" 2>runner.log' sh "${cmd[@]}" </dev/null >/dev/null ;;
    *) exec "${cmd[@]}" </dev/null >runner.log 2>&1 ;;
  esac
}

check_broker() {
  if ! owns "$port" "$broker_pid" || ! same "$broker_pid" "$broker_start"; then
    die "test broker identity changed"
  fi
}

submit() {
  load "$1"
  local code=${2:-} n
  [ -z "$code" ] || [[ $code =~ ^[0-9]+$ ]] || die "EXIT must be a number"
  check_broker
  n=$(new_fixture "$code")
  echo "label=$(label_of "$n")"
  record_runner "$n" "$$"
  run_fixture "$n"
}

withdraw() {
  load "$1"
  local dir pid start
  dir=$(fixture "${2:?LABEL}")
  { read -r pid && read -r start; } <"$dir/runner" || die "$2 has no recorded runner"
  term "$pid" "$start" || die "$2's runner was not stopped"
}

fixture() {
  local dir=$run/${1##*-}
  [[ $1 == "monitor-proof-${run##*.}-f"[0-9][0-9] || $1 == "monitor-proof-${run##*.}-f"10[01] ]] \
    && [ -d "$dir" ] || die "unknown fixture $1"
  echo "$dir"
}

job() {
  load "$1"
  local dir id
  dir=$(fixture "${2:?LABEL}")
  id=$(fixture_id "$dir")
  [ -n "$id" ] || die "$2 has no submitted job yet"
  curl "${curl_args[@]}" "http://127.0.0.1:$port/jobs/$id" \
    | jq -c '{jobId, state, startedAt, kind: .outcome.kind, exitCode: .outcome.exitCode}'
  if [ -f "$dir/started" ]; then echo "start marker: present"; else echo "start marker: absent"; fi
}

release() {
  load "$1"
  local dir
  dir=$(fixture "${2:?LABEL}")
  touch "$dir/release"
}

ax() {
  load "$1"
  shift
  if ! same "$monitor_pid" "$monitor_start" || ! owns "$diagnostics_port" "$monitor_pid"; then
    die "monitor identity changed; refusing to act"
  fi
  [ -x "$ax_bin" ] || die "build $ax_bin first"
  local epoch
  epoch=$(epoch "$monitor_start")
  "$ax_bin" --pid "$monitor_pid" --start-epoch "$epoch" --app "$app" --mode "$launch_mode" "$@"
}

say() { echo "proof: [$journey] $*"; }

tree() { ax "$run" dump 2>/dev/null; }

has() {
  local dump pattern
  dump=$(tree) || return 1
  for pattern in "$@"; do [[ $dump == *"$pattern"* ]] || return 1; done
}

lacks() {
  local dump
  dump=$(tree) || return 1
  [[ $dump != *"$1"* ]]
}

expect() {
  local what=$1
  shift
  if ! await 30 has "$@"; then
    (tree) >&2 || true
    die "[$journey] expected $what: $*"
  fi
  say "saw $what"
}

expect_not() {
  if ! await 30 lacks "$2"; then
    (tree) >&2 || true
    die "[$journey] expected no $1: $2"
  fi
  say "no $1"
}

act() {
  say "tuna-ax $*"
  ax "$run" "$@"
}

# Only for presses that are safe to repeat (pages, tabs, rows, queue chips): retries once if tuna-ax exits 3.
pick() {
  local status=0
  act press "$@" || status=$?
  [ "$status" = 3 ] || return "$status"
  say "the app rejected the press; pressing the same selection once more"
  sleep 1
  act press "$@"
}

# Finished-table row text for fixture N; the full-window outcome ribbon omits ", elapsed".
row() {
  local label
  label=$(label_of "$2")
  case $1 in
    success) echo "Success, /bin/sh ./$label $label, elapsed" ;;
    failed) echo "Failed, Exited with code 3, /bin/sh ./$label $label, elapsed" ;;
  esac
}

label_of() { printf 'monitor-proof-%s-f%02d' "${run##*.}" "$1"; }

fixture_id() { sed -n 's/^.*tuna: submitted job //p' "$1/runner.log" 2>/dev/null | tr -d '\r' | head -1; }

uuid_of() { fixture_id "$run/$(printf 'f%02d' "$1")"; }

# The inspector's lines: those after fixture N's "Selected job" heading, until the indentation shrinks.
inspector_has() {
  local dump lines pattern
  dump=$(tree) || return 1
  lines=$(awk -v id="(help: $(uuid_of "$1")) = Selected job" '
    index($0, id) { match($0, /^ */); depth = RLENGTH; on = 1; next }
    on { match($0, /^ */); if (RLENGTH < depth) exit; print }' <<<"$dump")
  [ -n "$lines" ] || return 1
  shift
  for pattern in "$@"; do [[ $lines == *"$pattern"* ]] || return 1; done
}

expect_inspector() {
  local what=$1
  shift
  if ! await 30 inspector_has "$@"; then
    (tree) >&2 || true
    die "[$journey] expected $what in the inspector: $*"
  fi
  say "saw $what"
}

viewer_shows() {
  local lines
  lines=$(tree | grep -F 'AXTextArea | Retained output') || return 1
  [[ $lines == *"$1"* ]]
}

queued_or_done() { [ -n "$(uuid_of "$1")" ]; }

spawn() {
  local n
  check_broker
  n=$(new_fixture "${1:-}" "${2:-}")
  run_fixture "$n" "${2:-}" &
  spawned[n]=$!
  spawned_start[n]=$(started "$!")
  record_runner "$n" "$!"
  await 30 queued_or_done "$n" || die "[$journey] $(label_of "$n") was not submitted"
  say "submitted $(label_of "$n") as $(uuid_of "$n")"
}

finished() {
  local n=$1 want=$2 status=0 dir
  dir=$(printf '%s/f%02d' "$run" "$n")
  wait "${spawned[n]}" || status=$?
  unset "spawned[n]"
  cat "$dir/runner.log"
  say "$(label_of "$n") exited $status"
  [ "$status" = "$want" ] || die "[$journey] $(label_of "$n") exited $status, not $want"
}

# Releases and stops fixtures that finished has not waited for.
reap() {
  local n
  for n in "${!spawned[@]}"; do
    touch "$(printf '%s/f%02d' "$run" "$n")/release" 2>/dev/null || true
    term "${spawned[n]}" "${spawned_start[n]}" || echo "proof: fixture runner ${spawned[n]} survives" >&2
  done
}

broker_is() {
  local n=$1 want=$2 marker=$3 record
  record=$(job "$run" "$(label_of "$n")")
  [[ $record == *"\"state\":\"$want\""* && $record == *"start marker: $marker"* ]]
}

expect_job() {
  local n=$1 state=$2 marker=$3 limit=${4:-30}
  await "$limit" broker_is "$n" "$state" "$marker" \
    || die "[$journey] $(label_of "$n") is not $state with start marker $marker"
  say "broker: $(job "$run" "$(label_of "$n")" | tr '\n' ' ')"
}

journey() {
  load "$1"
  journey=${2:?queue, active, finished or workload}
  [ ! -e "$run/f01" ] || die "journey $journey needs a fresh serve; $run already has fixtures"
  spawned=() spawned_start=()
  trap reap EXIT
  doctor "$run"
  case $journey in
    queue) journey_queue ;;
    active) journey_active ;;
    finished) journey_finished ;;
    workload) journey_workload ;;
    *) die "unknown journey $journey" ;;
  esac
  say "PASS"
}

journey_queue() {
  local f01
  f01=$(label_of 1)
  expect "Live and Pause Queue" "Live · broker" "Pause Queue"
  act press "Pause Queue"
  expect "Resume Queue" "Resume Queue"
  doctor "$run"
  spawn
  pick --role AXButton "Queued"
  expect "the fixture queued" "$f01"
  expect_job 1 JOB_STATE_QUEUED absent
  doctor "$run"
  act press "Resume Queue"
  expect "Pause Queue" "Pause Queue"
  expect_job 1 JOB_STATE_RUNNING present
  pick --role AXButton "Running"
  expect "the fixture running" "$f01"
  release "$run" "$f01"
  finished 1 0
  pick --role AXRadioButton "Recently finished"
  pick --role AXButton "All"
  expect "the fixture succeeded" "$(row success 1)"
  expect_job 1 JOB_STATE_FINISHED present
}

journey_active() {
  local f01 f02
  f01=$(label_of 1) f02=$(label_of 2)
  act press "Pause Queue"
  expect "Resume Queue" "Resume Queue"
  spawn
  spawn
  expect_job 1 JOB_STATE_QUEUED absent
  expect_job 2 JOB_STATE_QUEUED absent
  pick --role AXButton "Active"
  expect "both fixtures under Active" "$f01" "$f02" "0/2 held · 2 free"
  pick --role AXButton "Queued"
  expect "both queued, admission order 1 and 2" "$f01" "$f02" "Select queued job 1" "Select queued job 2"
  pick "Select queued job 1"
  expect_inspector "the first in line selected" 1 "./$f01"
  pick "Select queued job 2"
  expect_inspector "the second in line selected" 2 "./$f02"
  pick --role AXButton "Attention"
  say "Attention while paused: $(tree | grep -c "$f01\|$f02" || true) fixture lines"
  doctor "$run"
  act press "Resume Queue"
  expect "Pause Queue" "Pause Queue"
  expect_job 1 JOB_STATE_RUNNING present
  pick --role AXButton "Running"
  expect "one running, one still queued" "$f01" "1/2 held · 1 free"
  say "the broker settles 60s after an admission before it admits the next job"
  expect_job 2 JOB_STATE_RUNNING present 90
  expect "both running, both slots held" "$f01" "$f02" "2/2 held · 0 free" "(help: Weight 1)"
  pick --contains "$f02"
  expect_inspector "the running second fixture selected" 2 "./$f02"
  pick --role AXButton "Queued"
  expect "an empty queue" "Queue is empty"
  expect_not "fixture under Queued" "$f01"
  pick --role AXButton "Attention"
  expect "nothing needing attention" "Nothing needs attention"
  release "$run" "$f01"
  release "$run" "$f02"
  finished 1 0
  finished 2 0
}

journey_finished() {
  local n last
  for n in 1 2 3 4 5 6 7 8 9 10; do
    spawn 0
    finished "$n" 0
  done
  spawn 3
  finished 11 3
  last=$(label_of 11)
  pick --role AXRadioButton "Recently finished"
  expect "the default 50-job window with all 11" "Finished job window = 50" "Last 11 finished jobs" "All 11" "Success 10" "Failed 1"
  say "not driving the Finished job window picker; see Gotchas"
  pick --role AXButton "Failed"
  expect "the failed fixture" "$(row failed 11)"
  expect_not "successful row under Failed" "$(row success 1)"
  pick --role AXButton "Success"
  expect "a successful fixture" "$(row success 1)"
  expect_not "failed row under Success" "$(row failed 11)"
  pick --role AXButton "All"
  expect "all outcomes again" "$(row failed 11)" "$(row success 10)"
  pick --contains "$last, elapsed"
  expect_inspector "the failed fixture's details" 11 "Exited with code 3" "./$last"
  pick --contains "$(label_of 1), elapsed"
  expect_inspector "the first fixture's output tail" 1 "Show full output = " "$(label_of 1) marker"
  act press "Show full output"
  expect "the full output viewer" "AXWindow | Output · /bin/sh ./$(label_of 1)" "Back to selected job"
  await 30 viewer_shows "$(label_of 1) marker" || die "[$journey] the output viewer lacks $(label_of 1) marker"
  say "saw the fixture's marker in the viewer: $(tree | grep -F 'AXTextArea | Retained output')"
  say "not driving the Streams picker; see Gotchas"
  act press "Back to selected job"
  expect_inspector "the same job selected again" 1 "./$(label_of 1)"
  expect_not "output window" "AXWindow | Output"
}

# The monitor's 24-hour request: 24 hourly buckets ending with the current one, to the current whole second.
analytics() {
  local now from to
  now=$(/bin/date -u +%s)
  from=$(/bin/date -u -r "$((now - now % 3600 - 23 * 3600))" +%Y-%m-%dT%H:%M:%SZ)
  to=$(/bin/date -u -r "$now" +%Y-%m-%dT%H:%M:%SZ)
  curl "${curl_args[@]}" "http://127.0.0.1:$port/analytics/jobs?from=$from&to=$to&bucket=3600s&includeHostCpu=true" \
    | jq -c '.summary | {finished: .all.finished, byOutcome: [.byOutcome[] | {outcome, finished: .stats.finished}]}'
}

analytics_finished() { analytics | jq -e --argjson n "$1" '.finished == $n' >/dev/null; }

journey_workload() {
  spawn 0
  finished 1 0
  spawn 3
  finished 2 3
  # The Workload page reloads only every 60s, so wait until the monitor's own request counts both finishes.
  await 30 analytics_finished 2 || die "[$journey] broker analytics never counted both finishes"
  say "broker analytics: $(analytics)"
  pick --role AXRadioButton "Workload"
  expect "the 24-hour window with both fixtures" "Workload window = 24 hours" "Finished jobs" "= 2 jobs" "By outcome" "= Success" "= Failed (exit code)"
  say "not driving the Workload window picker; see Gotchas"
  pick --role AXRadioButton "Running & queued"
  pick --role AXRadioButton "Workload"
  expect "the same totals after switching pages" "Workload window = 24 hours" "= 2 jobs"
}

prepare_pickers() {
  [ "$#" = 2 ] || usage
  journey=pickers
  spawned=() spawned_start=()
  start_broker "$@"
  trap 'reap; abandon' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  "$ax_bin" focus accessibility-check
  local n
  for ((n = 1; n <= 98; n++)); do
    spawn 0
    finished "$n" 0
  done
  spawn 0 both
  finished 99 0
  spawn 0 stdout
  finished 100 0
  spawn 0 stderr
  finished 101 0
  await 30 analytics_finished 101 || die "broker analytics never counted all 101 finished fixtures"
  say "broker analytics: $(analytics)"

  prefs_domain="com.boumenot.tuna-monitor.proof.${run##*.}"
  local source=$app
  app="$(cd "$run" && pwd -P)/Tuna Monitor.app"
  ditto "$source" "$app"
  /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $prefs_domain" "$app/Contents/Info.plist"
  /usr/bin/codesign --force --sign - "$app"
  /usr/bin/codesign --verify --strict "$app"

  touch "$run/pickers-ready"
  echo "RUN=$run"
  say "ready for acknowledgement; no monitor launched"
  if await 300 picker_decision && [ ! -f "$run/stop" ]; then
    launch_monitor visible
    doctor "$run"
    expect "the isolated live window" "Live · broker" "http://127.0.0.1:$diagnostics_port/diagnostics"
    journey_pickers
    teardown || die "teardown failed"
    say "PASS"
  else
    say "not run: no acknowledgement or run skipped"
    teardown || die "teardown failed"
  fi
  [ -z "$(listener "$port")" ] && [ -z "$(listener "$diagnostics_port")" ] \
    || die "a private listener remains; $run kept"
  trap - EXIT
  rm -rf -- "$run"
}

picker_decision() { [ -f "$run/stop" ] || [ -f "$run/pickers-acknowledged" ]; }

acknowledge_pickers() {
  [ "$#" = 2 ] && [ "$2" = --acknowledged ] || usage
  [ -f "$1/pickers-ready" ] && [ ! -f "$1/stop" ] && [ ! -e "$1/ids" ] \
    || die "no prepared picker run awaiting acknowledgement"
  touch "$1/pickers-acknowledged"
}

forget_prefs() {
  [ -n "${prefs_domain:-}" ] || return 0
  local plist=$HOME/Library/Preferences/$prefs_domain.plist
  defaults delete "$prefs_domain" >/dev/null 2>&1 || true
  rm -f -- "$plist"
  if [ -e "$plist" ]; then
    echo "proof: preferences for $prefs_domain remain" >&2
    return 1
  fi
}

menu() {
  [ ! -f "$run/stop" ] || die "[$journey] stopped on request"
  doctor "$run"
  act menu "$@"
}

expect_choice() {
  expect "$1 set to $2" "AXPopUpButton = $2"
}

output_matches() {
  local output
  output=$(ax "$run" output) || return 1
  [[ $output =~ $1 && (-z ${2:-} || ! $output =~ $2) ]] || return 1
  printf '%s\n' "$output"
}

expect_output() {
  local what=$1
  shift
  await 15 output_matches "$@" || die "[$journey] expected $what in retained output"
  say "saw $what"
}

show_output() {
  doctor "$run"
  pick --contains "$(label_of "$1"), elapsed"
  expect_inspector "the fixture's output tail" "$1" "Show full output = "
  doctor "$run"
  act press "Show full output"
  expect "the fixture's output window" "AXWindow | Output · /bin/sh ./$(label_of "$1")" "Back to selected job"
}

back_from_output() {
  doctor "$run"
  act press "Back to selected job"
  expect_not "output window" "AXWindow | Output"
}

journey_pickers() {
  local choice count buckets fixture f99 f100 f101 marker error clock
  f99=$(label_of 99) f100=$(label_of 100) f101=$(label_of 101)
  clock='[0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{6}'
  pick --role AXRadioButton "Recently finished"
  expect "the 50-job default" "Finished job window = 50" 'Last 50 finished jobs'
  for choice in 100 500 50; do
    count=$choice
    if [ "$choice" = 500 ]; then count=101; fi
    menu "Finished job window" "$choice"
    expect "window $choice with $count retained jobs" "Finished job window = $choice" "Last $count finished jobs" "jobs · $count retained"
  done

  doctor "$run"
  pick --role AXRadioButton "Workload"
  expect "the 24-hour default" "Workload window = 24 hours" "1-hour buckets" "= 101 jobs"
  for choice in '7 days' '30 days' '24 hours'; do
    case $choice in
      '7 days') buckets='6-hour buckets' ;;
      '30 days') buckets='1-day buckets' ;;
      *) buckets='1-hour buckets' ;;
    esac
    menu "Workload window" "$choice"
    expect "window $choice with $buckets" "Workload window = $choice" "$buckets" "= 101 jobs"
  done

  doctor "$run"
  pick --role AXRadioButton "Recently finished"
  show_output 99
  marker="$f99 marker" error="$f99 error"
  expect_output "both fixture streams" "$marker"$'.*\n.*'"$error|$error"$'.*\n.*'"$marker"
  for choice in Elapsed Local UTC Off; do
    menu Time "$choice" --window "Output"
    expect_choice Time "$choice"
    case $choice in
      Elapsed) expect_output "elapsed timestamp" "\+[0-9]+:[0-9]{2}\.[0-9]{6}"$'\t\t'"$marker" ;;
      Local) expect_output "local timestamp without Z" "$clock"$'\t\t'"$marker" ;;
      UTC) expect_output "UTC timestamp ending in Z" "${clock}Z"$'\t\t'"$marker" ;;
      Off) expect_output "stdout line without a timestamp" "(^|"$'\n'")"$'\t'"$marker" ;;
    esac
  done
  menu Streams stdout --window "Output"
  expect_choice Streams stdout
  expect_output "stdout only" "$marker" "$error"
  menu Streams stderr --window "Output"
  expect_choice Streams stderr
  expect_output "stderr only" "$error" "$marker"
  menu Streams "All output" --window "Output"
  expect_choice Streams "All output"
  expect_output "both streams again" "$marker"$'.*\n.*'"$error|$error"$'.*\n.*'"$marker"
  back_from_output

  for fixture in 100 101; do
    show_output "$fixture"
    if [ "$fixture" = 100 ]; then
      menu Streams stdout --window "Output" --disabled stderr
      expect_choice Streams stdout
      expect_output "stdout captured and stderr unavailable" "$f100 marker" "$f100 error"
    else
      menu Streams stderr --window "Output" --disabled stdout
      expect_choice Streams stderr
      expect_output "stderr captured and stdout unavailable" "$f101 error" "$f101 marker"
    fi
    back_from_output
  done
}

case "${1:-}" in
  serve) serve "${2:-}" "${3:-}" ;;
  prepare-pickers)
    shift
    prepare_pickers "$@"
    ;;
  pickers)
    shift
    acknowledge_pickers "$@"
    ;;
  doctor) doctor "${2:?RUN}" ;;
  submit | job | release | withdraw) "$1" "${2:?RUN}" "${3:-}" ;;
  ax) shift && ax "${1:?RUN}" "${@:2}" ;;
  journey) journey "${2:?RUN}" "${3:-}" ;;
  stop) touch "${2:?RUN}/stop" ;;
  *) usage ;;
esac
