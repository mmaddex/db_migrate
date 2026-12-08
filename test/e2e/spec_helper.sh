# shellcheck shell=bash
# Loaded by ShellSpec before the specs in test/e2e (.shellspec: --require
# spec_helper). What every spec can use: the matchers in support/matchers.sh,
# and these helpers.

spec_helper_configure() {
  import 'support/matchers'
}

# For `should satisfy`: The output should satisfy at_least 10
at_least() { [ "${at_least:-}" -ge "$1" ]; }
less_than() { [ "${less_than:-}" -lt "$1" ]; }

# in_background NAME COMMAND...: runs COMMAND on its own, with its pid in
# $E2E_STATE/NAME.pid for stop_background. ShellSpec waits for every process
# that holds its file descriptors, so COMMAND gets none of them.
in_background() {
  local name="$1" fd
  shift
  (
    for fd in $(seq 3 19); do eval "exec $fd>&-"; done
    "$@"
  ) </dev/null >/dev/null 2>&1 &
  echo $! >"$E2E_STATE/$name.pid"
}

# stop_background NAME: stops what in_background NAME started, if it runs.
stop_background() {
  local pidfile="$E2E_STATE/$1.pid" pid
  [ -f "$pidfile" ] || return 0
  pid="$(cat "$pidfile")"
  rm -f "$pidfile"
  kill "$pid" 2>/dev/null || return 0
  for _ in $(seq 1 50); do
    alive "$pid" || return 0
    sleep 0.1
  done
}

# alive PID: the process runs. Not a zombie, which kill -0 can't tell apart:
# what in_background starts outlives the group that started it.
alive() {
  case "$(ps -o stat= -p "$1" 2>/dev/null)" in '' | Z*) return 1 ;; esac
}

# spec_running: the spec's shell still runs. $$ is that shell in all its
# subshells, what in_background starts included. A run --fail-fast stops
# ends that shell without running AfterAll.
spec_running() { alive "$$"; }

# remember NAME VALUE, recall NAME: a value one example group finds and a
# later one uses. (Each group runs in a subshell of its own.)
remember() { printf '%s' "$2" >"$E2E_STATE/$1.value"; }
recall() { cat "$E2E_STATE/$1.value"; }

# wait_until SECONDS COMMAND...: runs COMMAND every half second until it
# succeeds, for at most SECONDS.
wait_until() {
  local deadline=$(( $(date +%s) + $1 ))
  shift
  until "$@"; do
    [ "$(date +%s)" -lt "$deadline" ] || return 1
    sleep 0.5
  done
}

# capture NAME COMMAND...: runs COMMAND (a step the examples that follow look
# at), with its output and errors in $NAME and its exit status in $NAME_status.
capture() {
  local __name="$1" __output __status=0
  shift
  __output="$("$@" 2>&1)" || __status=$?
  printf -v "$__name" '%s' "$__output"
  printf -v "${__name}_status" '%s' "$__status"
}

# For Assert, which shows what they print when they fail:
#   Assert succeeded NAME      the COMMAND capture NAME ran succeeded
#   Assert failed NAME         it failed
#   Assert succeeds COMMAND... COMMAND succeeds now
succeeded() {
  local status="${1}_status"
  [ "${!status}" = 0 ] && return 0
  printf 'exit status %s, after:\n%s\n' "${!status}" "${!1}" >&2
  return 1
}
failed() {
  local status="${1}_status"
  [ "${!status}" != 0 ] && return 0
  printf 'exit status 0, after:\n%s\n' "${!1}" >&2
  return 1
}
succeeds() {
  local output status=0
  output="$("$@" 2>&1)" || status=$?
  [ "$status" = 0 ] && return 0
  printf 'exit status %s, after:\n%s\n' "$status" "$output" >&2
  return 1
}
