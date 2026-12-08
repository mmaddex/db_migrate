#!/usr/bin/env bash
# keys.jq: the replication key plan for tables Bucardo can't replicate
# without one, from catalog facts as keys.sql gives them.
# test/e2e/migration_spec.sh runs keys.sql itself against each Postgres major.

# shellcheck source=test/unit/helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"

GIB=1073741824

# audit_log HEAP_BYTES INDEX_BYTES ROWS: what keys.sql reports for
# public.audit_log, a table without a primary key.
audit_log() {
  jq -n --argjson h "$1" --argjson i "$2" --argjson r "$3" '{
    table: "public.audit_log", table_lit: "'"'"'public.audit_log'"'"'", manual: null, owner_ok: true,
    rows: $r, size: "1 GB", heap_bytes: $h, index_bytes: $i, update_triggers: [], key: null, marked: false,
    col: "mig_id", col_lit: "'"'"'mig_id'"'"'", seq: "public.audit_log_mig_id_seq",
    seq_lit: "'"'"'public.audit_log_mig_id_seq'"'"'", idx: "audit_log_mig_id_key",
    idx_q: "public.audit_log_mig_id_key", idx_state: null}'
}

# keys_plan HEROKU_MAJOR TABLE_JSON [DATABASE_BYTES (2 GiB)] [KEYS_DISK_WARN_PERCENT (5)]
keys_plan() {
  jq -n --argjson src "{\"tables\": [$2], \"added\": [], \"database_bytes\": ${3:-2147483648}}" \
    --argjson dst_added '[]' --argjson nulls '{}' --argjson src_major "$1" --argjson min_major 14 \
    --arg disk_warn_pct "${4:-5}" -f "$REPO_ROOT/sandbox/keys.jq"
}

# keys_plan_insert_only TABLE_JSON CHOSEN_JSON [NULLS_JSON] [STATS_RESET_JSON]:
# the plan on Heroku 16 with the tables in CHOSEN_JSON marked insert-only
# (keys.sh insert-only).
keys_plan_insert_only() {
  local nulls="${3:-}"
  [ -n "$nulls" ] || nulls='{}'
  jq -n --argjson src "{\"tables\": [$1], \"added\": [], \"database_bytes\": 2147483648, \"stats_reset\": ${4:-null}}" \
    --argjson dst_added '[]' --argjson nulls "$nulls" --argjson src_major 16 --argjson min_major 14 \
    --arg disk_warn_pct 5 --argjson insert_only "$2" -f "$REPO_ROOT/sandbox/keys.jq"
}

field() { jq -r "$1"; }                                       # field JQ_FILTER <PLAN
report() { jq -r '.report[] | "\(.level) \(.text)"'; }        # report <PLAN: LEVEL TEXT lines
disk_report() {                                               # disk_report <PLAN: its free disk line
  jq -r '[.report[] | select(.text | startswith("adding the replication keys")) | "\(.level) \(.text)"] | join("\n")'
}

function set_up_before_script() {
  # 1 GiB of heap, 100 MiB of indexes, 10M rows.
  LARGE="$(audit_log "$GIB" 104857600 10000000)"
  SMALL="$(audit_log 24576 16384 500)"
  PLAN="$(keys_plan 16 "$LARGE")"
  ADD_SQL="$(field .add_sql <<<"$PLAN")"
  # The app only inserts into it, Heroku's statistics say, and it has an
  # UPDATE trigger.
  INSERTS_ONLY="$(jq -c '. + {inserts: 10000000, updates: 0, deletes: 0, update_triggers: ["audit_touch"]}' <<<"$LARGE")"
}

# ------------------------------------------------- with the backfill

function test_the_add_sql_fills_the_key_page_by_page_then_vacuums_and_indexes_it() {
  local line
  for line in \
      "SET vacuum_cost_delay = '2ms';" \
      'CREATE OR REPLACE PROCEDURE pg_temp.pgm_fill_pages(tbl regclass, col name, seq regclass,' \
      "SELECT format('CALL pg_temp.pgm_fill_pages(%L, %L, %L, %s, %s, %s)'," \
      "       format('VACUUM %s', 'public.audit_log')" \
      '\gexec' \
      'CREATE UNIQUE INDEX CONCURRENTLY IF NOT EXISTS audit_log_mig_id_key ON public.audit_log (mig_id);' \
      "CALL pg_temp.pgm_fill_rest('public.audit_log', 'mig_id', 'public.audit_log_mig_id_seq');"; do
    assert_has_line "$line" "$ADD_SQL"
  done
}

function test_the_add_sql_has_no_cleanup_loop_over_the_whole_table() {
  assert_not_contains 'DO $pgm$' "$ADD_SQL"
  assert_not_contains 'LIMIT 10000' "$ADD_SQL"
}

function test_the_add_sql_is_the_same_whatever_the_table_s_size() {
  assert_same "$ADD_SQL" "$(keys_plan 16 "$(audit_log $((2 * GIB)) 1 77)" | field .add_sql)"
}

# A tenth of 1 GiB (above the 10000-page minimum) twice, the indexes again,
# and 30 bytes for each of 10M rows.
function test_the_disk_estimate_for_the_table_and_in_all() {
  assert_same "591 MB" "$(field .disk_needed <<<"$PLAN")"
  assert_same "591 MB" "$(field '.tables[0].disk_needed' <<<"$PLAN")"
}

function test_the_disk_estimate_for_a_small_table() {
  assert_same "58 kB" "$(keys_plan 16 "$SMALL" | field .disk_needed)"
}

# 591 MB of a 2 GB database is over KEYS_DISK_WARN_PERCENT's default 5%.
function test_warns_about_free_disk_above_keys_disk_warn_percent_of_the_database() {
  assert_same "WARN adding the replication keys needs up to about 591 MB of free disk on Heroku (public.audit_log 591 MB), plus room for the WAL it writes. The database is 2 GB: check that the Heroku plan's storage limit (heroku pg:info) leaves room for both" \
    "$(disk_report <<<"$PLAN")"
  assert_same true "$(field .disk_warn <<<"$PLAN")"
  assert_same "2 GB" "$(field .database_size <<<"$PLAN")"
}

# Of a 20 GB database it's 2.9%: INFO, and the web app shows no warning.
function test_only_informs_about_free_disk_below_keys_disk_warn_percent() {
  local plan
  plan="$(keys_plan 16 "$LARGE" $((20 * GIB)))"

  assert_same "INFO adding the replication keys needs up to about 591 MB of free disk on Heroku (public.audit_log 591 MB), less than KEYS_DISK_WARN_PERCENT (5%) of the database's 20 GB" \
    "$(disk_report <<<"$plan")"
  assert_same false "$(field .disk_warn <<<"$plan")"
  assert_same "591 MB" "$(field .disk_needed <<<"$plan")"
}

function test_keys_disk_warn_percent_can_be_a_fraction() {
  assert_same true "$(keys_plan 16 "$LARGE" $((20 * GIB)) 2.5 | field .disk_warn)"
}

function test_keys_disk_warn_percent_of_0_always_warns() {
  assert_same true "$(keys_plan 16 "$SMALL" $((20 * GIB)) 0 | field .disk_warn)"
}

function test_warns_about_free_disk_without_the_database_s_size() {
  assert_same "WARN adding the replication keys needs up to about 591 MB of free disk on Heroku (public.audit_log 591 MB), plus room for the WAL it writes. Check that the Heroku plan's storage limit (heroku pg:info) leaves room for both" \
    "$(keys_plan 16 "$LARGE" null | disk_report)"
}

# ---------------------------------------------------- Heroku on Postgres 13

function test_on_postgres_13_there_is_no_sql_and_no_disk_estimate() {
  local plan
  plan="$(keys_plan 13 "$LARGE")"

  assert_empty "$(field .add_sql <<<"$plan")"
  assert_same null "$(field .disk_needed <<<"$plan")"
  assert_same false "$(field .disk_warn <<<"$plan")"
}

function test_on_postgres_13_a_table_without_a_key_blocks_the_migration() {
  local plan
  plan="$(keys_plan 13 "$LARGE")"

  assert_same "BLOCKER tables without a primary key (Bucardo cannot replicate them): public.audit_log. Heroku runs Postgres 13, and pg-migrate supports Postgres 14 and above: upgrade it, then run preflight again" \
    "$(report <<<"$plan")"
  assert_same "Heroku runs Postgres 13, and pg-migrate supports Postgres 14 and above" "$(field '.tables[0].manual' <<<"$plan")"
}

# ----------------------------------- insert-only (keys.sh insert-only)
# The key without the backfill, for a chosen table Heroku has counted no
# updates or deletes on.

function test_insert_only_a_chosen_table_with_inserts_only() {
  assert_same insert-only "$(keys_plan_insert_only "$INSERTS_ONLY" '["public.audit_log"]' | field '.tables[0].mode')"
}

function test_insert_only_the_sql_adds_the_column_default_and_index_without_the_backfill() {
  local sql line
  sql="$(keys_plan_insert_only "$INSERTS_ONLY" '["public.audit_log"]' | field .add_sql)"

  for line in \
      "ALTER TABLE public.audit_log ADD COLUMN IF NOT EXISTS mig_id bigint;" \
      "ALTER TABLE public.audit_log ALTER COLUMN mig_id SET DEFAULT nextval('public.audit_log_mig_id_seq'::regclass);" \
      'CREATE UNIQUE INDEX CONCURRENTLY IF NOT EXISTS audit_log_mig_id_key ON public.audit_log (mig_id);' \
      '-- Tables marked insert-only get the column and the index without the backfill.'; do
    assert_has_line "$line" "$sql"
  done
  assert_not_contains 'pgm_fill' "$sql"
  assert_not_contains 'VACUUM' "$sql"
  assert_not_contains 'vacuum_cost_delay' "$sql"
}

# keys.sql and copy_data.sh find the mode by the column's comment.
function test_insert_only_the_column_s_comment_says_so() {
  assert_contains "IS 'pg-migrate replication key, insert-only: " \
    "$(keys_plan_insert_only "$INSERTS_ONLY" '["public.audit_log"]' | field .add_sql)"
}

# 30 bytes for each of 10M rows for the unique index, nothing for a backfill.
function test_insert_only_needs_disk_for_the_index_only() {
  assert_same "286 MB" "$(keys_plan_insert_only "$INSERTS_ONLY" '["public.audit_log"]' | field .disk_needed)"
}

function test_insert_only_informs_that_old_rows_keep_a_null_key() {
  local report
  report="$(keys_plan_insert_only "$INSERTS_ONLY" '["public.audit_log"]' | report)"

  assert_has_line "INFO public.audit_log: insert-only: its SQL adds the key without the backfill. Heroku has counted 10000000 insert(s) and no updates or deletes on it since its statistics began. Rows from before keep a NULL key: Copy data copies them as they are and reports any update or delete of one, which Bucardo can't replicate" \
    "$report"
  # Without a backfill, the UPDATE trigger doesn't fire.
  assert_not_contains 'fires its UPDATE trigger' "$report"
}

function test_a_table_not_chosen_insert_only_gets_the_backfill() {
  assert_same backfill "$(keys_plan_insert_only "$INSERTS_ONLY" '[]' | field '.tables[0].mode')"
}

function test_a_table_chosen_insert_only_that_had_updates_gets_the_backfill_anyway() {
  local updated plan
  updated="$(jq -c '. + {inserts: 500, updates: 3, deletes: 0}' <<<"$LARGE")"
  plan="$(keys_plan_insert_only "$updated" '["public.audit_log"]' '' '"2026-01-02 03:04 UTC"')"

  assert_same backfill "$(field '.tables[0].mode' <<<"$plan")"
  assert_same "$ADD_SQL" "$(field .add_sql <<<"$plan")"
  assert_has_line "WARN public.audit_log: chosen insert-only, but Heroku has counted 3 update(s) and 0 delete(s) on it since its statistics were last reset, at 2026-01-02 03:04 UTC. Bucardo can't replicate an update or delete of a row without a key, so its SQL fills the key on every row like the others" \
    "$(report <<<"$plan")"
}

function test_a_table_chosen_insert_only_without_statistics_gets_the_backfill() {
  assert_same backfill "$(keys_plan_insert_only "$LARGE" '["public.audit_log"]' | field '.tables[0].mode')"
}

# Once a key is added insert-only, the NULLs in its old rows are expected.
added_insert_only() {
  local key='{"index": "public.audit_log_mig_id_key", "valid": true, "columns": ["mig_id"], "nullable": true, "marked": true}'
  jq -c --argjson k "$key" '. + {marked: true, insert_only: true, key: $k}' <<<"$INSERTS_ONLY"
}

function test_once_added_insert_only_with_null_keys_there_is_nothing_to_add() {
  local plan
  plan="$(keys_plan_insert_only "$(added_insert_only)" '[]' '{"public.audit_log": "t"}')"

  assert_same 0 "$(field '.tables | length' <<<"$plan")"
  assert_empty "$(field .add_sql <<<"$plan")"
  assert_same true "$(field '.keyed[0].insert_only' <<<"$plan")"
  assert_same 0 "$(field '[.report[] | select(.level == "BLOCKER")] | length' <<<"$plan")"
  assert_has_line "INFO public.audit_log has no primary key; Bucardo will use the replication key pg-migrate added, public.audit_log_mig_id_key (mig_id), added insert-only: rows from before it have none, and Copy data reports any update or delete of one" \
    "$(report <<<"$plan")"
}

# The same NULLs under a key added with the backfill mean it didn't finish.
function test_a_backfilled_key_with_null_keys_still_needs_the_backfill() {
  local backfilled
  backfilled="$(added_insert_only | jq -c '.insert_only = false')"

  assert_same "some rows have no mig_id yet" \
    "$(keys_plan_insert_only "$backfilled" '[]' '{"public.audit_log": "t"}' | field '.tables[0].reason')"
}
