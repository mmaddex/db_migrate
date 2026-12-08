#!/usr/bin/env bash
# Whether a process runs (pid_alive), and whether Bucardo runs the sync, from
# fake Bucardo processes: an MCP titled as Bucardo titles it ($0) and a sync
# controller, each with its pid file (sandbox/lib.sh).

# shellcheck source=test/unit/helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"

function set_up_before_script() {
  BUCARDO_PIDDIR="$(bashunit::temp_dir)"
  export BUCARDO_PIDDIR SYNC_NAME=migrate_unit
  load_sandbox_env
}

function tear_down() {
  local f
  for f in "$BUCARDO_PIDDIR"/*.pid; do
    if [ -e "$f" ]; then stop_bucardo_process "$(basename "$f")"; fi
  done
  rm -f "$BUCARDO_PIDDIR"/*.pid
}

# The fakes. Reading their titles needs /proc, so Linux only.
requires_proc() {
  bashunit::skip_unless '[ -r /proc/self/cmdline ]' "reads process titles from /proc (Linux only)"
}

# bucardo_process TITLE PIDFILE: a process titled TITLE, its pid in PIDFILE,
# once it has its title.
bucardo_process() {
  (exec -a "$1" sleep 60) &
  local pid=$! i
  echo "$pid" >"$BUCARDO_PIDDIR/$2"
  for i in $(seq 1 100); do
    tr '\0' '\n' <"/proc/$pid/cmdline" 2>/dev/null | head -n1 | grep -qxF -- "$1" && return 0
    sleep 0.05
  done
  echo "the fake $2 never got its title" >&2
  return 1
}
stop_bucardo_process() { # PIDFILE: kills it and leaves its pid file behind, as a crash does
  stop_process "$(cat "$BUCARDO_PIDDIR/$1")"
}
stop_process() { # PID: kills it and waits until it's gone
  kill -KILL "$1" 2>/dev/null || true
  wait "$1" 2>/dev/null || true
}

mcp_validating_the_syncs() { bucardo_process "Bucardo Master Control Program v5.6.0." bucardo.mcp.pid; }
mcp_started_with_syncs() { bucardo_process "Bucardo Master Control Program v5.6.0. Active syncs: $1" bucardo.mcp.pid; }
sync_controller_running() { bucardo_process "Bucardo Controller. Sync \"$SYNC_NAME\"" "bucardo.ctl.sync.$SYNC_NAME.pid"; }

function test_pid_alive_for_a_running_process() {
  sleep 30 &
  local pid=$!

  assert_true pid_alive "$pid"

  stop_process "$pid"
}

function test_pid_alive_is_false_once_the_process_exits() {
  sleep 30 &
  local pid=$!
  stop_process "$pid"

  assert_false pid_alive "$pid"
}

function test_an_mcp_still_validating_the_syncs_is_starting() {
  requires_proc
  mcp_validating_the_syncs

  assert_false bucardo_mcp_ready
  assert_false bucardo_sync_running
  assert_false bucardo_sync_missing
}

function test_an_mcp_that_started_without_the_sync_has_it_missing() {
  requires_proc
  mcp_started_with_syncs ""

  assert_true bucardo_mcp_ready
  assert_false bucardo_sync_running
  assert_true bucardo_sync_missing
}

function test_the_sync_runs_while_its_controller_runs() {
  requires_proc
  mcp_started_with_syncs "$SYNC_NAME"
  sync_controller_running

  assert_true bucardo_mcp_ready
  assert_true bucardo_sync_running
  assert_false bucardo_sync_missing
}

function test_the_sync_is_missing_once_its_controller_exits_leaving_its_pid_file() {
  requires_proc
  mcp_started_with_syncs "$SYNC_NAME"
  sync_controller_running
  stop_bucardo_process "bucardo.ctl.sync.$SYNC_NAME.pid"

  assert_true bucardo_mcp_ready
  assert_false bucardo_sync_running
  assert_true bucardo_sync_missing
}

function test_wait_for_sync_gives_up_once_the_mcp_started_without_the_sync() {
  requires_proc
  mcp_started_with_syncs ""
  local output

  output="$(wait_for_sync 30)"

  assert_unsuccessful_code
  assert_same "Bucardo started without sync $SYNC_NAME: it could not validate it (is each database reachable?). See $LOG_DIR/log.bucardo" "$output"
}

function test_wait_for_sync_gives_up_when_bucardo_is_down() {
  requires_proc
  mcp_started_with_syncs "$SYNC_NAME"
  stop_bucardo_process bucardo.mcp.pid
  local output

  output="$(wait_for_sync 30)"

  assert_unsuccessful_code
  assert_same "Bucardo stopped; see $LOG_DIR/log.bucardo" "$output"
}

function test_wait_for_sync_returns_at_once_while_the_controller_runs() {
  requires_proc
  mcp_started_with_syncs "$SYNC_NAME"
  sync_controller_running

  assert_true wait_for_sync 0
}
