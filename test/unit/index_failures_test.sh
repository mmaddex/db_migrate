#!/usr/bin/env bash
# Why an index build failed, for status.sh: index_failure reads what the
# latest Build indexes run recorded, index_failure_hint says what to do about
# it (sandbox/lib.sh).

# shellcheck source=test/unit/helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"

function set_up_before_script() {
  load_sandbox_env
  ensure_dirs
}

function tear_down() {
  rm -f "$INDEX_FAILURES"
}

# Build indexes records one line per failure: index, time, error.
record_failures() {
  printf '%s\t%s\t%s\n' \
    public.orders_meta_gin 2026-12-03T01:00:00Z 'ERROR: deadlock detected' \
    public.orders_open_idx 2026-12-03T01:00:01Z 'ERROR: canceling statement due to user request' \
    public.orders_meta_gin 2026-12-03T02:00:00Z 'server closed the connection unexpectedly' \
    >"$INDEX_FAILURES"
}

# The first four words of the hint for ERROR.
hint() {
  index_failure_hint "$1" | cut -d' ' -f1-4
}

function test_index_failure_is_empty_when_no_failure_was_recorded() {
  assert_empty "$(index_failure public.orders_meta_gin)"
}

function test_index_failure_gives_the_time_and_error_of_the_index_s_last_failure() {
  record_failures
  assert_same "$(printf '2026-12-03T02:00:00Z\tserver closed the connection unexpectedly')" \
    "$(index_failure public.orders_meta_gin)"
}

function test_index_failure_matches_the_whole_index_name() {
  record_failures
  assert_empty "$(index_failure public.orders_meta_gi)"
}

function test_hint_for_a_full_disk() {
  assert_same "Render's database ran out" \
    "$(hint 'ERROR: could not extend file "base/16384/17000.12": No space left on device')"
}

function test_hint_for_running_out_of_memory() {
  assert_same "Render's database ran out" "$(hint 'ERROR: out of memory DETAIL: Failed on request of size 8192')"
}

function test_hint_for_a_deadlock() {
  assert_same "Another session on Render" "$(hint 'ERROR: deadlock detected DETAIL: Process 12 waits for ShareLock')"
}

function test_hint_for_rows_that_break_a_unique_index() {
  assert_same "Render has rows that" \
    "$(hint 'ERROR: could not create unique index "users_email_lower_key" DETAIL: Key (lower(email))=(a@b) is duplicated.')"
}

function test_hint_for_a_cancelled_build() {
  assert_same "Someone cancelled the build" "$(hint 'ERROR: canceling statement due to user request')"
}

function test_hint_for_a_restart() {
  assert_same "The connection to Render" \
    "$(hint 'FATAL: terminating connection due to administrator command server closed the connection unexpectedly')"
}

function test_hint_for_a_network_failure() {
  assert_same "The connection to Render" "$(hint 'SSL SYSCALL error: EOF detected connection to server was lost')"
}

function test_hint_when_no_error_was_recorded() {
  assert_same "A failed or interrupted" "$(hint '')"
}

function test_hint_for_any_other_error() {
  assert_same "A failed or interrupted" "$(hint 'ERROR: something else')"
}

function test_every_hint_says_to_run_build_indexes_again() {
  local error
  for error in 'No space left on device' 'out of memory' 'deadlock detected' \
               'canceling statement due to user request' 'server closed the connection' ''; do
    assert_contains_ignore_case 'run Build indexes again' "$(index_failure_hint "$error")"
  done
}
