#!/usr/bin/env bash
# The CREATE INDEX statements Build indexes runs, one per line as
# indexes.sql has them: group_index_statements and index_statement_names in
# sandbox/lib.sh.

# shellcheck source=test/unit/helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"

function set_up_before_script() {
  load_sandbox_env
}

# index_names_in_each_group DIR: the index names in each file
# group_index_statements wrote, one line per file in the order it lists them.
index_names_in_each_group() {
  local f
  for f in $(find "$1" -name '*.sql' | sort); do
    sed -E 's/^CREATE .*INDEX (CONCURRENTLY )?IF NOT EXISTS ("[^"]*"|[^ ]+) .*/\2/' "$f" | paste -sd' ' -
  done
}

# Builds on one table must not run at once: they deadlock. So one file per
# table, in the order the tables first appear, each with its table's
# statements in order.
function test_group_index_statements_writes_one_file_per_table_in_first_seen_order() {
  local dir
  dir="$(bashunit::temp_dir)"
  cat >"$dir/indexes.sql" <<'EOF'
CREATE INDEX CONCURRENTLY IF NOT EXISTS orders_a_idx ON public.orders USING btree (a);
CREATE UNIQUE INDEX CONCURRENTLY IF NOT EXISTS "odd ON name" ON "my.schema"."Tab le" USING btree (x);
CREATE INDEX CONCURRENTLY IF NOT EXISTS orders_b_idx ON public.orders USING btree (b);
CREATE INDEX IF NOT EXISTS parent_idx ON ONLY public.parent USING btree (k);

CREATE INDEX CONCURRENTLY IF NOT EXISTS ordersx_idx ON public.ordersx USING btree (a);
CREATE INDEX CONCURRENTLY IF NOT EXISTS "Tab_le_y" ON "my.schema"."Tab le" USING gin (y);
EOF
  mkdir "$dir/groups"

  group_index_statements "$dir/indexes.sql" "$dir/groups"

  assert_same "$(printf '%s\n' \
      'orders_a_idx orders_b_idx' \
      '"odd ON name" "Tab_le_y"' \
      'parent_idx' \
      'ordersx_idx')" \
    "$(index_names_in_each_group "$dir/groups")"
}

function test_group_index_statements_refuses_a_statement_without_a_table() {
  local dir error
  dir="$(bashunit::temp_dir)"
  printf 'CREATE INDEX nope;\n' >"$dir/bad.sql"
  mkdir "$dir/groups"

  error="$(group_index_statements "$dir/bad.sql" "$dir/groups" 2>&1)"

  assert_unsuccessful_code
  assert_contains 'no table in: CREATE INDEX nope;' "$error"
}

# index_statement_names names the index and its table as invalid_indexes
# names them, tab-separated.
function test_index_statement_names_gives_the_index_and_its_table() {
  assert_same "$(printf 'public.orders_meta_gin\tpublic.orders')" \
    "$(index_statement_names 'CREATE INDEX CONCURRENTLY IF NOT EXISTS orders_meta_gin ON public.orders USING gin (meta);')"
}

function test_index_statement_names_keeps_quoted_names_quoted() {
  assert_same "$(printf '"my.schema"."odd ON name"\t"my.schema"."Tab le"')" \
    "$(index_statement_names 'CREATE UNIQUE INDEX CONCURRENTLY IF NOT EXISTS "odd ON name" ON "my.schema"."Tab le" USING btree (x);')"
}

function test_index_statement_names_reads_an_index_on_only_a_partitioned_table() {
  assert_same "$(printf 'public.parent_idx\tpublic.parent')" \
    "$(index_statement_names 'CREATE INDEX IF NOT EXISTS parent_idx ON ONLY public.parent USING btree (k);')"
}

function test_index_statement_names_refuses_any_other_statement() {
  assert_false index_statement_names 'ALTER TABLE x ADD y int;'
}
