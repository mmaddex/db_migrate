#!/usr/bin/env bash
# Quoting values and names for SQL: schemas_sql, lit and ident in
# sandbox/lib.sh.

# shellcheck source=test/unit/helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"

function set_up_before_script() {
  load_sandbox_env
}

function test_schemas_sql_trims_and_quotes_each_schema_in_schemas() {
  SCHEMAS=" public , o'brien "
  assert_same "ARRAY['public','o''brien']::text[]" "$(schemas_sql)"
}

function test_lit_doubles_single_quotes() {
  assert_same "'it''s'" "$(lit "it's")"
}

function test_ident_doubles_double_quotes() {
  assert_same '"a""b"' "$(ident 'a"b')"
}
