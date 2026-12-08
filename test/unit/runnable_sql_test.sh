#!/usr/bin/env bash
# runnable_sql (sandbox/lib.sh): SQL a preflight warning shows, saved for Run
# it for me under its sha256, which fix.sh runs only by that hash.

# shellcheck source=test/unit/helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"

SQL="INSERT INTO public.spatial_ref_sys (srid, auth_name) VALUES (910001, 'São Paulo \"grid\"') ON CONFLICT (srid) DO NOTHING;"
# A literal from Python's hashlib, not from the sha256sum the helper uses.
SQL_SHA256=bce22f44ab314e85351abc12a639d0276883596b684bf678edd008f5c1671fc8

function set_up_before_script() {
  export RENDER_DATABASE_URL='postgresql://r_user:hunter2-secret@dpg-abc-a.oregon-postgres.render.com/r_db'
  load_sandbox_env
  ensure_dirs
}

# Each test starts from a preflight that offered nothing yet.
function set_up() {
  reset_runnable_sql
}

saved_files() { find "$FIX_DIR" -name '*.sql' | wc -l | tr -d ' '; }
fixes() { jq -c "${1:-.}" "$FIX_DIR/fixes.json"; }

function test_a_reset_lists_no_sql() {
  assert_same '[]' "$(fixes)"
}

function test_prints_the_sql_as_given() {
  assert_same "$SQL" "$(runnable_sql render "$SQL")"
}

function test_saves_the_sql_under_its_sha256_without_a_trailing_newline() {
  runnable_sql render "$SQL" >/dev/null

  assert_same "$SQL" "$(cat "$FIX_DIR/$SQL_SHA256.sql")"
  assert_same "$(printf '%s' "$SQL" | wc -c)" "$(wc -c <"$FIX_DIR/$SQL_SHA256.sql")"
}

function test_lists_the_sql_with_its_hash_and_database() {
  runnable_sql render "$SQL" >/dev/null

  assert_same "$SQL_SHA256 render true" \
    "$(jq -r --arg s "$SQL" '.[] | "\(.sha) \(.db) \(.sql == $s)"' "$FIX_DIR/fixes.json")"
}

function test_lists_the_same_sql_once() {
  runnable_sql render "$SQL" >/dev/null
  runnable_sql heroku 'SELECT 1;' >/dev/null
  runnable_sql render "$SQL" >/dev/null

  assert_same 2 "$(fixes length)"
  assert_same '"heroku"' "$(fixes 'map(select(.sql == "SELECT 1;")) | .[0].db')"
}

# The page would show it as ****: printed, but never saved.
function test_prints_but_does_not_save_sql_with_a_secret_in_it() {
  local leak="ALTER ROLE r_user PASSWORD 'hunter2-secret';"

  assert_same "$leak" "$(runnable_sql render "$leak")"
  assert_same '[]' "$(fixes)"
  assert_same 0 "$(saved_files)"
}

function test_a_reset_removes_the_saved_sql() {
  runnable_sql render "$SQL" >/dev/null
  runnable_sql heroku 'SELECT 1;' >/dev/null

  reset_runnable_sql

  assert_same '[]' "$(fixes)"
  assert_same 0 "$(saved_files)"
}
