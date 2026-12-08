#!/usr/bin/env bash
# connection_error (sandbox/lib.sh): which failures copy_data.sh tries again.
# It reads the error output of pg_dump and pg_restore from files.

# shellcheck source=test/unit/helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"

function set_up_before_script() {
  load_sandbox_env
}

# retried TEXT...: whether copy_data.sh tries again after a copy that wrote
# TEXT, one file per TEXT.
retried() {
  local dir text files=() i=0
  dir="$(bashunit::temp_dir)"
  for text in "$@"; do
    i=$((i + 1))
    printf '%s\n' "$text" >"$dir/$i.err"
    files+=("$dir/$i.err")
  done
  connection_error "${files[@]}"
}

# What pg_dump and pg_restore wrote when Heroku refused a connection mid-copy.
function test_retries_a_role_at_its_connection_limit() {
  assert_true retried \
    'pg_dump: error: connection to server at "db.example.com" (192.0.2.1), port 5432 failed: FATAL:  too many connections for role "u1"' \
    'pg_restore: error: input file is too short (read 0, expected 5)'
}

function test_retries_a_server_at_its_connection_limit() {
  assert_true retried 'psql: error: connection to server at "h" (192.0.2.1), port 5432 failed: FATAL:  sorry, too many clients already'
}

function test_retries_when_only_reserved_slots_are_left() {
  assert_true retried 'FATAL:  remaining connection slots are reserved for roles with the SUPERUSER attribute'
}

function test_retries_a_lost_connection() {
  assert_true retried 'pg_restore: error: could not execute query: server closed the connection unexpectedly'
}

function test_retries_while_the_server_starts() {
  assert_true retried 'FATAL:  the database system is starting up'
}

function test_retries_a_refused_connection() {
  assert_true retried 'connection to server at "h" (192.0.2.1), port 5432 failed: Connection refused'
}

function test_does_not_retry_empty_input_alone() {
  assert_false retried 'pg_restore: error: input file is too short (read 0, expected 5)'
}

function test_does_not_retry_a_wrong_password() {
  assert_false retried 'connection to server at "h" (192.0.2.1), port 5432 failed: FATAL:  password authentication failed for user "u1"'
}

function test_does_not_retry_a_row_render_rejected() {
  assert_false retried 'pg_restore: error: COPY failed for table "products": ERROR:  new row for relation "products" violates check constraint "e2e_reject"'
}

function test_does_not_retry_a_missing_table() {
  assert_false retried 'pg_dump: error: no matching tables were found for pattern "public.gone"'
}

function test_does_not_retry_without_an_error_file() {
  assert_false connection_error "$(bashunit::temp_dir)/none.err"
}
