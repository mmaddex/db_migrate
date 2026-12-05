#!/usr/bin/env bash
# Unit tests for the shell helpers that parse secrets and config. Runs under
# bash, outside the image.
#
#   test/unit_lib.sh
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fails=0
check() { # check NAME EXPECTED ACTUAL
  if [ "$2" = "$3" ]; then printf '  ok   %s\n' "$1"; else printf '  FAIL %s\n       want: %s\n       got:  %s\n' "$1" "$2" "$3"; fails=$((fails + 1)); fi
}

echo "bash $BASH_VERSION"
(
  export WORK_DIR="$T/work" SECRETS_DIR="$T/secrets"
  export HEROKU_DATABASE_URL='postgres://u%40x:p%3Aw%40x@ec2-1-2-3-4.compute-1.amazonaws.com:5433/dbname?sslmode=verify-full&connect_timeout=5'
  export RENDER_DATABASE_URL='postgresql://r_user:simple@dpg-abc-a.oregon-postgres.render.com/r_db'
  # shellcheck source=sandbox/env.sh
  . "$ROOT/sandbox/env.sh"

  check "user decoded"      'u@x'      "$(url_field "$HEROKU_DATABASE_URL" user)"
  check "password decoded"  'p:w@x'    "$(url_field "$HEROKU_DATABASE_URL" password)"
  check "host"              'ec2-1-2-3-4.compute-1.amazonaws.com' "$(url_field "$HEROKU_DATABASE_URL" host)"
  check "port"              '5433'     "$(url_field "$HEROKU_DATABASE_URL" port)"
  check "dbname"            'dbname'   "$(url_field "$HEROKU_DATABASE_URL" dbname)"
  check "no port"           ''         "$(url_field "$RENDER_DATABASE_URL" port)"
  check "ipv6 host"         '::1'      "$(url_field 'postgres://a:b@[::1]:5432/d' host)"
  url_is_valid 'mysql://x' && v=valid || v=invalid
  check "rejects non-postgres URL" invalid "$v"
  url_password_has_colon "$HEROKU_DATABASE_URL" && v=yes || v=no
  check "colon in password detected" yes "$v"
  url_password_has_colon "$RENDER_DATABASE_URL" && v=yes || v=no
  check "no colon in password" no "$v"

  write_service_file
  svc="$(cat "$PGSERVICEFILE")"
  check "heroku keeps sslmode from URL" 1 "$(printf '%s\n' "$svc" | sed -n '/^\[heroku\]/,/^$/p' | grep -c '^sslmode=verify-full$')"
  check "heroku has no second sslmode"  1 "$(printf '%s\n' "$svc" | sed -n '/^\[heroku\]/,/^$/p' | grep -c '^sslmode=')"
  check "heroku extra query param"      1 "$(printf '%s\n' "$svc" | grep -c '^connect_timeout=5$')"
  check "render defaults to require"    1 "$(printf '%s\n' "$svc" | sed -n '/^\[render\]/,/^$/p' | grep -c '^sslmode=require$')"
  check "render default port"           1 "$(printf '%s\n' "$svc" | sed -n '/^\[render\]/,/^$/p' | grep -c '^port=5432$')"
  check "render keepalives"             3 "$(printf '%s\n' "$svc" | sed -n '/^\[render\]/,/^$/p' | grep -c '^keepalives_\(idle=60\|interval=30\|count=10\)$')"
  ka="$(service_section x 'postgres://a:b@h/d?keepalives_idle=5' | grep '^keepalives_idle=')"
  check "keepalive from the URL wins"   'keepalives_idle=5' "$ka"
  check "service file mode" 600 "$(stat -c %a "$PGSERVICEFILE" 2>/dev/null || stat -f %Lp "$PGSERVICEFILE")"
  case "$PGSERVICEFILE" in "$WORK_DIR"*) v=inside ;; *) v=outside ;; esac
  check "service file outside WORK_DIR" outside "$v"

  check "redacts passwords and URLs" 'a **** b **** c' \
    "$(printf 'a %s b %s c\n' 'p:w@x' "$RENDER_DATABASE_URL" | redact)"
  check "redacts percent-encoded password" 'x ****' "$(printf 'x %s\n' 'p%3Aw%40x' | redact)"

  # The Render superuser: [render_super] when there is one, and [render] is
  # it only once preflight marks it (render.superuser); the app role is
  # always the user in RENDER_DATABASE_URL.
  section() { sed -n "/^\[$1\]/,/^\$/p" "$PGSERVICEFILE"; }
  check "app role"                    r_user "$(render_app_role)"
  check "same database, explicit port" \
    "$(url_database "$RENDER_DATABASE_URL")" "$(url_database 'postgresql://su:x@DPG-ABC-A.oregon-postgres.render.com:5432/r_db')"
  check "render_app is the app role"  1 "$(section render_app | grep -c '^user=r_user$')"
  check "no superuser section without one" 0 "$(section render_super | grep -c .)"
  render_superuser_configured && v=yes || v=no
  check "no superuser configured"     no "$v"

  # Managed: the password the app generated, for MIGRATION_SUPER_USER on the
  # Render URL's host and database.
  export RENDER_SUPERUSER_PASSWORD='gen3rated-Pass_word' RENDER_SUPERUSER_VERIFIER='SCRAM-SHA-256$4096:c2FsdA==$c3RvcmVk:c2VydmVy'
  write_service_file
  check "managed: superuser section"  1 "$(section render_super | grep -c '^user=migration_super_user$')"
  check "managed: its password"       1 "$(section render_super | grep -c '^password=gen3rated-Pass_word$')"
  check "managed: same host"          1 "$(section render_super | grep -c '^host=dpg-abc-a.oregon-postgres.render.com$')"
  check "managed: same database"      1 "$(section render_super | grep -c '^dbname=r_db$')"
  check "managed: no channel binding" 1 "$(section render_super | grep -c '^channel_binding=disable$')"
  check "managed: sslmode require"    1 "$(section render_super | grep -c '^sslmode=require$')"
  check "render_app keeps channel binding" 0 "$(section render_app | grep -c '^channel_binding=')"
  check "managed: role name"          migration_super_user "$(render_superuser_role)"
  check "before preflight, render is the app role" 1 "$(section render | grep -c '^user=r_user$')"
  ensure_dirs
  mark_state render.superuser
  write_service_file
  check "after preflight, render is the superuser" 1 "$(section render | grep -c '^user=migration_super_user$')"
  check "render has no channel binding"   1 "$(section render | grep -c '^channel_binding=disable$')"
  render_superuser_in_use && v=yes || v=no
  check "superuser in use"            yes "$v"
  check "app role unchanged"          r_user "$(render_app_role)"
  check "redacts superuser password and verifier" 'a **** b ****' \
    "$(printf 'a %s b %s\n' "$RENDER_SUPERUSER_PASSWORD" "$RENDER_SUPERUSER_VERIFIER" | redact)"

  clear_state render.superuser
  unset RENDER_SUPERUSER_PASSWORD RENDER_SUPERUSER_VERIFIER
  write_service_file

  SCHEMAS=" public , o'brien "
  check "schemas_sql quoting" "ARRAY['public','o''brien']::text[]" "$(schemas_sql)"
  check "lit"   "'it''s'" "$(lit "it's")"
  check "ident" '"a""b"'  "$(ident 'a"b')"

  # group_index_statements: one file per table, in first-seen order, each
  # with its table's statements in order. Builds on one table must not run
  # at once (they deadlock).
  cat >"$T/stmts.sql" <<'EOF'
CREATE INDEX CONCURRENTLY IF NOT EXISTS orders_a_idx ON public.orders USING btree (a);
CREATE UNIQUE INDEX CONCURRENTLY IF NOT EXISTS "odd ON name" ON "my.schema"."Tab le" USING btree (x);
CREATE INDEX CONCURRENTLY IF NOT EXISTS orders_b_idx ON public.orders USING btree (b);
CREATE INDEX IF NOT EXISTS parent_idx ON ONLY public.parent USING btree (k);

CREATE INDEX CONCURRENTLY IF NOT EXISTS ordersx_idx ON public.ordersx USING btree (a);
CREATE INDEX CONCURRENTLY IF NOT EXISTS "Tab_le_y" ON "my.schema"."Tab le" USING gin (y);
EOF
  mkdir "$T/groups"
  group_index_statements "$T/stmts.sql" "$T/groups"
  groups="$(for f in $(find "$T/groups" -name '*.sql' | sort); do sed -E 's/^CREATE .*INDEX (CONCURRENTLY )?IF NOT EXISTS ("[^"]*"|[^ ]+) .*/\2/' "$f" | paste -sd' ' -; done)"
  check "index statements grouped by table" \
    "$(printf '%s\n' 'orders_a_idx orders_b_idx' '"odd ON name" "Tab_le_y"' 'parent_idx' 'ordersx_idx')" "$groups"
  printf 'CREATE INDEX nope;\n' >"$T/bad.sql"
  group_index_statements "$T/bad.sql" "$T/groups" 2>/dev/null && v=accepted || v=refused
  check "statement without a table refused" refused "$v"

  # index_statement_names: the index and table a statement builds, named as
  # invalid_indexes names them.
  check "index names" "$(printf 'public.orders_meta_gin\tpublic.orders')" \
    "$(index_statement_names 'CREATE INDEX CONCURRENTLY IF NOT EXISTS orders_meta_gin ON public.orders USING gin (meta);')"
  check "index names, quoted" "$(printf '"my.schema"."odd ON name"\t"my.schema"."Tab le"')" \
    "$(index_statement_names 'CREATE UNIQUE INDEX CONCURRENTLY IF NOT EXISTS "odd ON name" ON "my.schema"."Tab le" USING btree (x);')"
  check "index names, ON ONLY" "$(printf 'public.parent_idx\tpublic.parent')" \
    "$(index_statement_names 'CREATE INDEX IF NOT EXISTS parent_idx ON ONLY public.parent USING btree (k);')"
  index_statement_names 'ALTER TABLE x ADD y int;' >/dev/null && v=accepted || v=refused
  check "index names: other statement refused" refused "$v"

  # index_failure: the last failure recorded for an index; index_failure_hint:
  # what to do about it.
  check "no failures recorded" "" "$(index_failure public.orders_meta_gin)"
  mkdir -p "$STATE_DIR"
  printf '%s\t%s\t%s\n' public.orders_meta_gin 2026-12-03T01:00:00Z 'ERROR: deadlock detected' \
    public.orders_open_idx 2026-12-03T01:00:01Z 'ERROR: canceling statement due to user request' \
    public.orders_meta_gin 2026-12-03T02:00:00Z 'server closed the connection unexpectedly' >"$INDEX_FAILURES"
  check "last failure for the index" "$(printf '2026-12-03T02:00:00Z\tserver closed the connection unexpectedly')" \
    "$(index_failure public.orders_meta_gin)"
  check "no failure for another index" "" "$(index_failure public.orders_meta_gi)"
  rm -f "$INDEX_FAILURES"
  hint() { index_failure_hint "$1" | cut -d' ' -f1-4; }
  check "hint: disk"       "Render's database ran out"      "$(hint 'ERROR: could not extend file "base/16384/17000.12": No space left on device')"
  check "hint: memory"     "Render's database ran out"      "$(hint 'ERROR: out of memory DETAIL: Failed on request of size 8192')"
  check "hint: deadlock"   "Another session on Render"      "$(hint 'ERROR: deadlock detected DETAIL: Process 12 waits for ShareLock')"
  check "hint: unique"     "Render has rows that"           "$(hint 'ERROR: could not create unique index "users_email_lower_key" DETAIL: Key (lower(email))=(a@b) is duplicated.')"
  check "hint: cancelled"  "Someone cancelled the build"    "$(hint 'ERROR: canceling statement due to user request')"
  check "hint: restart"    "The connection to Render"       "$(hint 'FATAL: terminating connection due to administrator command server closed the connection unexpectedly')"
  check "hint: network"    "The connection to Render"       "$(hint 'SSL SYSCALL error: EOF detected connection to server was lost')"
  check "hint: none"       "A failed or interrupted"        "$(hint '')"
  check "hint: other"      "A failed or interrupted"        "$(hint 'ERROR: something else')"
  check "every hint says what to do" 0 \
    "$(for e in 'No space left on device' 'out of memory' 'deadlock detected' 'canceling statement due to user request' \
         'server closed the connection' ''; do index_failure_hint "$e"; done | grep -ivc 'run Build indexes again')"

  # pick_client_major SRC DST MAJOR...: the pg_dump to use.
  majors=(14 15 16 17 18)
  check "client: target's major"          17 "$(pick_client_major 14 17 "${majors[@]}")"
  check "client: same major"              14 "$(pick_client_major 14 14 "${majors[@]}")"
  check "client: target newer than all"   18 "$(pick_client_major 16 19 "${majors[@]}")"
  check "client: target older (source's)" 17 "$(pick_client_major 17 15 "${majors[@]}")"
  check "client: old source, in-range target" 15 "$(pick_client_major 12 15 "${majors[@]}")"
  check "client: target older than all"   14 "$(pick_client_major 13 13 "${majors[@]}")"
  check "client: list order ignored"      16 "$(pick_client_major 15 16 18 16 14 17 15)"
  pick_client_major 19 19 "${majors[@]}" >/dev/null && v=picked || v=none
  check "client: none can read source"    none "$v"
  check "client: no pg_dump outside image" none "$(client_pg_dump 99 || echo none)"

  printf 'A=1\nexport B="two words"\n# comment\nC='"'"'x=$(id)'"'"'\nbad-key=1\nD=last-line-no-newline' >"$T/env"
  load_env_file "$T/env"
  check "env file: plain"           1               "$A"
  check "env file: export + quotes" 'two words'     "$B"
  check "env file: no evaluation"   'x=$(id)'       "$C"
  check "env file: last line"       'last-line-no-newline' "$D"

  sleep 30 & zpid=$!
  pid_alive "$zpid" && v=alive || v=dead
  check "pid_alive live process" alive "$v"
  kill "$zpid"; wait "$zpid" 2>/dev/null || true
  pid_alive "$zpid" && v=alive || v=dead
  check "pid_alive dead process" dead "$v"

  # Whether Bucardo runs the sync, from a fake MCP (its title is what Bucardo
  # sets in $0) and a fake controller. Reads /proc, so Linux only.
  if [ -r /proc/self/cmdline ]; then
    export BUCARDO_PIDDIR="$T/bucardo" SYNC_NAME=migrate_unit
    mkdir -p "$BUCARDO_PIDDIR"
    fake() { # fake TITLE PIDFILE: a process titled TITLE, its pid in PIDFILE
      (exec -a "$1" sleep 60) & echo $! >"$BUCARDO_PIDDIR/$2"
    }
    state() {
      local r=""
      bucardo_mcp_ready && r="ready" || r="starting"
      bucardo_sync_running && r="$r,running" || r="$r,stopped"
      bucardo_sync_missing && r="$r,missing"
      printf '%s' "$r"
    }
    fake "Bucardo Master Control Program v5.6.0." bucardo.mcp.pid
    check "MCP validating, no controller yet" "starting,stopped" "$(state)"
    kill "$(cat "$BUCARDO_PIDDIR/bucardo.mcp.pid")"
    fake "Bucardo Master Control Program v5.6.0. Active syncs: " bucardo.mcp.pid
    check "MCP started without the sync" "ready,stopped,missing" "$(state)"
    fake "Bucardo Controller. Sync \"$SYNC_NAME\"" "bucardo.ctl.sync.$SYNC_NAME.pid"
    check "controller running" "ready,running" "$(state)"
    kill "$(cat "$BUCARDO_PIDDIR/bucardo.ctl.sync.$SYNC_NAME.pid")"; sleep 0.2
    check "controller pid file left behind" "ready,stopped,missing" "$(state)"
    check "wait_for_sync gives up once the MCP started without the sync" \
      "Bucardo started without sync $SYNC_NAME: it could not validate it (is each database reachable?). See $LOG_DIR/log.bucardo" \
      "$(wait_for_sync 30)"
    kill "$(cat "$BUCARDO_PIDDIR/bucardo.mcp.pid")"; sleep 0.2
    check "wait_for_sync when Bucardo is down" "Bucardo stopped; see $LOG_DIR/log.bucardo" "$(wait_for_sync 30)"
    fake "Bucardo Master Control Program v5.6.0. Active syncs: $SYNC_NAME" bucardo.mcp.pid
    fake "Bucardo Controller. Sync \"$SYNC_NAME\"" "bucardo.ctl.sync.$SYNC_NAME.pid"
    wait_for_sync 0 >/dev/null && v=ok || v=failed
    check "wait_for_sync with the controller up" ok "$v"
    for f in "$BUCARDO_PIDDIR"/*.pid; do kill "$(cat "$f")" 2>/dev/null || true; done
  fi

  exit $fails
) || fails=$?

# keys.jq: the replication key plan, from catalog facts as keys.sql gives
# them (test/e2e.sh runs the SQL itself against each Postgres major).
(
  fails=0
  table() { # table HEAP_BYTES INDEX_BYTES ROWS
    jq -n --argjson h "$1" --argjson i "$2" --argjson r "$3" '{
      table: "public.audit_log", table_lit: "'"'"'public.audit_log'"'"'", manual: null, owner_ok: true,
      rows: $r, size: "1 GB", heap_bytes: $h, index_bytes: $i, update_triggers: [], key: null, marked: false,
      col: "mig_id", col_lit: "'"'"'mig_id'"'"'", seq: "public.audit_log_mig_id_seq",
      seq_lit: "'"'"'public.audit_log_mig_id_seq'"'"'", idx: "audit_log_mig_id_key",
      idx_q: "public.audit_log_mig_id_key", idx_state: null}'
  }
  keys_plan() { # keys_plan SRC_MAJOR TABLE_JSON [DATABASE_BYTES (2 GiB)] [KEYS_DISK_WARN_PERCENT (5)]
    jq -n --argjson src "{\"tables\": [$2], \"added\": [], \"database_bytes\": ${3:-2147483648}}" \
      --argjson dst_added '[]' --argjson nulls '{}' --argjson src_major "$1" --argjson min_major 14 \
      --arg disk_warn_pct "${4:-5}" -f "$ROOT/sandbox/keys.jq"
  }
  big="$(table 1073741824 104857600 10000000)"
  p16="$(keys_plan 16 "$big")"
  sql="$(jq -r .add_sql <<<"$p16")"
  for want in "SET vacuum_cost_delay = '2ms';" 'CREATE OR REPLACE PROCEDURE pg_temp.pgm_fill_pages(tbl regclass, col name, seq regclass,' \
              "SELECT format('CALL pg_temp.pgm_fill_pages(%L, %L, %L, %s, %s, %s)'," \
              "       format('VACUUM %s', 'public.audit_log')" '\gexec' \
              'CREATE UNIQUE INDEX CONCURRENTLY IF NOT EXISTS audit_log_mig_id_key ON public.audit_log (mig_id);' \
              "CALL pg_temp.pgm_fill_rest('public.audit_log', 'mig_id', 'public.audit_log_mig_id_seq');"; do
    grep -qxF -- "$want" <<<"$sql" && v=yes || v=no
    check "keys add SQL has: $want" yes "$v"
  done
  grep -q 'DO \$pgm\$\|LIMIT 10000' <<<"$sql" && v=yes || v=no
  check "keys add SQL has no full-table cleanup loop" no "$v"
  # a tenth of 1 GiB (above the 10000-page minimum) twice, the indexes again, 30 bytes x 10M rows
  check "keys disk estimate" "591 MB" "$(jq -r .disk_needed <<<"$p16")"
  check "keys disk estimate per table" "591 MB" "$(jq -r '.tables[0].disk_needed' <<<"$p16")"
  disk_line() { jq -r '[.report[] | select(.text | startswith("adding the replication keys")) | "\(.level) \(.text)"] | join("\n")'; }
  # 591 MB of a 2 GB database is over KEYS_DISK_WARN_PERCENT's default 5%.
  check "keys disk warning" \
    "WARN adding the replication keys needs up to about 591 MB of free disk on Heroku (public.audit_log 591 MB), plus room for the WAL it writes. The database is 2 GB: check that the Heroku plan's storage limit (heroku pg:info) leaves room for both" \
    "$(disk_line <<<"$p16")"
  check "keys disk warning flag" true "$(jq -r .disk_warn <<<"$p16")"
  check "keys database size" "2 GB" "$(jq -r .database_size <<<"$p16")"
  # Of a 20 GB database it's 2.9%: INFO, and the web app shows no warning.
  p20="$(keys_plan 16 "$big" 21474836480)"
  check "keys disk under the threshold" \
    "INFO adding the replication keys needs up to about 591 MB of free disk on Heroku (public.audit_log 591 MB), less than KEYS_DISK_WARN_PERCENT (5%) of the database's 20 GB" \
    "$(disk_line <<<"$p20")"
  check "keys disk under the threshold flag" false "$(jq -r .disk_warn <<<"$p20")"
  check "keys disk estimate under the threshold" "591 MB" "$(jq -r .disk_needed <<<"$p20")"
  check "keys disk threshold of 2.5%" true "$(keys_plan 16 "$big" 21474836480 2.5 | jq -r .disk_warn)"
  check "keys disk threshold of 0 always warns" true "$(keys_plan 16 "$(table 24576 16384 500)" 21474836480 0 | jq -r .disk_warn)"
  check "keys disk warning without the database's size" \
    "WARN adding the replication keys needs up to about 591 MB of free disk on Heroku (public.audit_log 591 MB), plus room for the WAL it writes. Check that the Heroku plan's storage limit (heroku pg:info) leaves room for both" \
    "$(keys_plan 16 "$big" null | disk_line)"
  check "keys small table estimate" "58 kB" "$(keys_plan 16 "$(table 24576 16384 500)" | jq -r .disk_needed)"
  check "keys add SQL doesn't depend on the table's size" "$sql" \
    "$(keys_plan 16 "$(table 2147483648 1 77)" | jq -r .add_sql)"

  p13="$(keys_plan 13 "$big")"
  check "keys: no SQL on Postgres 13" "" "$(jq -r .add_sql <<<"$p13")"
  check "keys: no disk estimate on Postgres 13" null "$(jq -r .disk_needed <<<"$p13")"
  check "keys: no disk warning on Postgres 13" false "$(jq -r .disk_warn <<<"$p13")"
  check "keys: Postgres 13 blocker" \
    "BLOCKER tables without a primary key (Bucardo cannot replicate them): public.audit_log. Heroku runs Postgres 13, and pg-migrate supports Postgres 14 and above: upgrade it, then run preflight again" \
    "$(jq -r '[.report[] | "\(.level) \(.text)"] | join("\n")' <<<"$p13")"
  check "keys: Postgres 13 reason on the table" \
    "Heroku runs Postgres 13, and pg-migrate supports Postgres 14 and above" "$(jq -r '.tables[0].manual' <<<"$p13")"

  # Insert-only (keys.sh insert-only): the key without the backfill, for a
  # chosen table Heroku has counted no updates or deletes on.
  keys_plan_io() { # keys_plan_io TABLE_JSON CHOSEN_JSON [NULLS_JSON] [STATS_RESET_JSON]
    local nulls="${3:-}"
    [ -n "$nulls" ] || nulls='{}'
    jq -n --argjson src "{\"tables\": [$1], \"added\": [], \"database_bytes\": 2147483648, \"stats_reset\": ${4:-null}}" \
      --argjson dst_added '[]' --argjson nulls "$nulls" --argjson src_major 16 --argjson min_major 14 \
      --arg disk_warn_pct 5 --argjson insert_only "$2" -f "$ROOT/sandbox/keys.jq"
  }
  report_of() { jq -r '.report[] | "\(.level) \(.text)"'; }
  quiet="$(jq -c '. + {inserts: 10000000, updates: 0, deletes: 0, update_triggers: ["audit_touch"]}' <<<"$big")"
  pio="$(keys_plan_io "$quiet" '["public.audit_log"]')"
  sql="$(jq -r .add_sql <<<"$pio")"
  check "insert-only: mode" insert-only "$(jq -r '.tables[0].mode' <<<"$pio")"
  grep -q 'pgm_fill\|VACUUM\|vacuum_cost_delay' <<<"$sql" && v=yes || v=no
  check "insert-only: no backfill in the SQL" no "$v"
  for want in "ALTER TABLE public.audit_log ADD COLUMN IF NOT EXISTS mig_id bigint;" \
              "ALTER TABLE public.audit_log ALTER COLUMN mig_id SET DEFAULT nextval('public.audit_log_mig_id_seq'::regclass);" \
              'CREATE UNIQUE INDEX CONCURRENTLY IF NOT EXISTS audit_log_mig_id_key ON public.audit_log (mig_id);' \
              '-- Tables marked insert-only get the column and the index without the backfill.'; do
    grep -qxF -- "$want" <<<"$sql" && v=yes || v=no
    check "insert-only SQL has: $want" yes "$v"
  done
  # keys.sql and copy_data.sh find the mode by this comment.
  grep -qF "IS 'pg-migrate replication key, insert-only: " <<<"$sql" && v=yes || v=no
  check "insert-only: the column's comment says so" yes "$v"
  # 30 bytes x 10M rows for the unique index, nothing for a backfill
  check "insert-only: disk for the index only" "286 MB" "$(jq -r .disk_needed <<<"$pio")"
  report_of <<<"$pio" | grep -qxF "INFO public.audit_log: insert-only: its SQL adds the key without the backfill. Heroku has counted 10000000 insert(s) and no updates or deletes on it since its statistics began. Rows from before keep a NULL key: Copy data copies them as they are and reports any update or delete of one, which Bucardo can't replicate" \
    && v=yes || v=no
  check "insert-only: INFO line" yes "$v"
  report_of <<<"$pio" | grep -q 'fires its UPDATE trigger' && v=yes || v=no
  check "insert-only: no backfill, so no UPDATE trigger warning" no "$v"
  check "not chosen: backfill" backfill "$(keys_plan_io "$quiet" '[]' | jq -r '.tables[0].mode')"

  busy="$(jq -c '. + {inserts: 500, updates: 3, deletes: 0}' <<<"$big")"
  pb="$(keys_plan_io "$busy" '["public.audit_log"]' '' '"2026-01-02 03:04 UTC"')"
  check "insert-only with updates: backfill" backfill "$(jq -r '.tables[0].mode' <<<"$pb")"
  check "insert-only with updates: the usual SQL" "$(jq -r .add_sql <<<"$p16")" "$(jq -r .add_sql <<<"$pb")"
  report_of <<<"$pb" | grep -qxF "WARN public.audit_log: chosen insert-only, but Heroku has counted 3 update(s) and 0 delete(s) on it since its statistics were last reset, at 2026-01-02 03:04 UTC. Bucardo can't replicate an update or delete of a row without a key, so its SQL fills the key on every row like the others" \
    && v=yes || v=no
  check "insert-only with updates: WARN line" yes "$v"
  check "insert-only without statistics: backfill" backfill "$(keys_plan_io "$big" '["public.audit_log"]' | jq -r '.tables[0].mode')"

  # Once added insert-only, the NULLs on the old rows are expected.
  key='{"index": "public.audit_log_mig_id_key", "valid": true, "columns": ["mig_id"], "nullable": true, "marked": true}'
  done_io="$(jq -c --argjson k "$key" '. + {marked: true, insert_only: true, key: $k}' <<<"$quiet")"
  pd="$(keys_plan_io "$done_io" '[]' '{"public.audit_log": "t"}')"
  check "insert-only key added: nothing to add" "0 " "$(jq -r '"\(.tables | length) \(.add_sql)"' <<<"$pd")"
  check "insert-only key added: keyed insert-only" true "$(jq -r '.keyed[0].insert_only' <<<"$pd")"
  report_of <<<"$pd" | grep -qxF "INFO public.audit_log has no primary key; Bucardo will use the replication key pg-migrate added, public.audit_log_mig_id_key (mig_id), added insert-only: rows from before it have none, and Copy data reports any update or delete of one" \
    && v=yes || v=no
  check "insert-only key added: INFO line" yes "$v"
  check "insert-only key added: no blocker" 0 "$(jq '[.report[] | select(.level == "BLOCKER")] | length' <<<"$pd")"
  # The same NULLs under a key added with the backfill mean it didn't finish.
  full="$(jq -c '.insert_only = false' <<<"$done_io")"
  check "backfilled key with NULLs still needs it" "some rows have no mig_id yet" \
    "$(keys_plan_io "$full" '[]' '{"public.audit_log": "t"}' | jq -r '.tables[0].reason')"
  exit $fails
) || fails=$((fails + $?))

# acquire_lock: one step at a time, but copy_data.sh runs start_sync.sh
# under its own lock (MIGRATE_LOCK_HELD), and only that one child.
(
  fails=0
  export WORK_DIR="$T/lock" SECRETS_DIR="$T/secrets"
  # shellcheck source=sandbox/env.sh
  . "$ROOT/sandbox/env.sh"
  if command -v flock >/dev/null 2>&1; then
    mkdir -p "$STATE_DIR"
    v="$(
      acquire_lock
      ( acquire_lock ) 2>/dev/null && echo free || echo held
      MIGRATE_LOCK_HELD=1 bash -c '. "$1/sandbox/env.sh"; acquire_lock && echo "handed:${MIGRATE_LOCK_HELD:-unset}"
        ( acquire_lock ) 2>/dev/null && echo free || echo held' _ "$ROOT" 2>/dev/null
    )"
    check "lock: held, handed to one child, not to its children" "held handed:unset held" "$(printf '%s\n' "$v" | paste -sd' ' -)"
    check "lock: free once the step ends" got "$( ( acquire_lock && echo got ) 2>/dev/null || echo held)"
  else
    echo "  skip lock tests: no flock"
  fi
  exit $fails
) || fails=$((fails + $?))

# connection_error: which failures copy_data.sh tries again. The first is
# what pg_dump and pg_restore wrote when Heroku refused a connection mid-copy.
(
  fails=0
  export WORK_DIR="$T/connerr" SECRETS_DIR="$T/secrets"
  # shellcheck source=sandbox/env.sh
  . "$ROOT/sandbox/env.sh"
  mkdir -p "$T/connerr"
  ce() { # ce NAME yes|no TEXT...
    local name="$1" want="$2" i=0 f files=()
    shift 2
    for f in "$@"; do i=$((i + 1)); printf '%s\n' "$f" >"$T/connerr/$i.err"; files+=("$T/connerr/$i.err"); done
    connection_error "${files[@]}" && v=yes || v=no
    check "connection_error: $name" "$want" "$v"
    rm -f "$T"/connerr/*.err
  }
  ce "role at its limit" yes \
    'pg_dump: error: connection to server at "db.example.com" (192.0.2.1), port 5432 failed: FATAL:  too many connections for role "u1"' \
    'pg_restore: error: input file is too short (read 0, expected 5)'
  ce "server at its limit" yes 'psql: error: connection to server at "h" (192.0.2.1), port 5432 failed: FATAL:  sorry, too many clients already'
  ce "reserved slots" yes 'FATAL:  remaining connection slots are reserved for roles with the SUPERUSER attribute'
  ce "connection lost" yes 'pg_restore: error: could not execute query: server closed the connection unexpectedly'
  ce "restarting" yes 'FATAL:  the database system is starting up'
  ce "refused" yes 'connection to server at "h" (192.0.2.1), port 5432 failed: Connection refused'
  ce "empty input alone" no 'pg_restore: error: input file is too short (read 0, expected 5)'
  ce "wrong password" no 'connection to server at "h" (192.0.2.1), port 5432 failed: FATAL:  password authentication failed for user "u1"'
  ce "rejected row" no 'pg_restore: error: COPY failed for table "products": ERROR:  new row for relation "products" violates check constraint "e2e_reject"'
  ce "missing table" no 'pg_dump: error: no matching tables were found for pattern "public.gone"'
  connection_error "$T/connerr/none.err" && v=yes || v=no
  check "connection_error: no file" no "$v"
  exit $fails
) || fails=$((fails + $?))

# copy_plan: which tables Copy data splits into chunks, and the block ranges.
(
  fails=0
  export WORK_DIR="$T/plan" SECRETS_DIR="$T/secrets"
  # shellcheck source=sandbox/env.sh
  . "$ROOT/sandbox/env.sh"
  G=$((1024 * 1024 * 1024))
  row() { printf '%s\t%s\t%s\n' "$1" $(($2 / 8192)) "$2"; } # NAME BYTES (heap blocks of 8 kB)
  big="$(row public.events $((300 * G)); row public.users $((20 * G)); row public.tiny 8192)"

  check "chunk: auto aims at 8 items per job" $((10 * G)) "$(copy_chunk_bytes $((320 * G)) 4 auto)"
  check "chunk: auto is at least 1 GB" "$G" "$(copy_chunk_bytes $((2 * G)) 4 auto)"
  check "chunk: auto is at most 32 GB" $((32 * G)) "$(copy_chunk_bytes $((5 * 1024 * G)) 4 auto)"
  check "chunk: a number is MB" $((5 * 1024 * 1024)) "$(copy_chunk_bytes $((320 * G)) 4 5)"
  for v in auto 0 64; do copy_chunk_mb_ok "$v" && r=ok || r=bad; check "COPY_CHUNK_MB=$v is accepted" ok "$r"; done
  for v in '' 1.5 -1 big; do copy_chunk_mb_ok "$v" && r=ok || r=bad; check "COPY_CHUNK_MB='$v' is refused" bad "$r"; done

  plan="$(copy_plan 4 auto 1 <<<"$big")"
  check "auto: the dominant table is split into chunks of 10 GB" 30 "$(awk -F'\t' '$1 == "public.events"' <<<"$plan" | grep -c .)"
  check "auto: a table larger than a chunk is split too" 2 "$(awk -F'\t' '$1 == "public.users"' <<<"$plan" | grep -c .)"
  check "auto: a small table is one item" "public.tiny	1	1	-	-	8192	8192" "$(awk -F'\t' '$1 == "public.tiny"' <<<"$plan")"
  check "ranges start at block 0 and follow each other" "0 1310720 1310720 2621440" \
    "$(awk -F'\t' '$1 == "public.events" && $2 <= 2 { printf "%s%s %s", sep, $4, $5; sep = " " }' <<<"$plan")"
  check "the last range has no end" "30	38010880	-" "$(awk -F'\t' -v OFS='\t' '$1 == "public.events" && $2 == 30 { print $3, $4, $5 }' <<<"$plan")"
  check "largest first: chunks of 10 GB before tiny" "public.tiny" "$(tail -n1 <<<"$plan" | cut -f1)"
  check "largest first: the first item is a 10 GB chunk" $((10 * G)) "$(head -n1 <<<"$plan" | cut -f6)"
  check "COPY_CHUNK_MB=0: nothing is split" 3 "$(copy_plan 4 0 1 <<<"$big" | grep -c .)"
  check "Heroku older than 14: nothing is split" 3 "$(copy_plan 4 auto 0 <<<"$big" | grep -c .)"
  check "COPY_CHUNK_MB=102400: chunks of 100 GB" 3 "$(copy_plan 4 102400 1 <<<"$big" | awk -F'\t' '$1 == "public.events"' | grep -c .)"
  check "a table of one block isn't split" 1 "$(printf 'public.one\t1\t%s\n' $((5 * G)) | copy_plan 4 1 1 | grep -c .)"
  check "no more chunks than blocks" 3 "$(printf 'public.toast\t3\t%s\n' $((5 * G)) | copy_plan 4 1024 1 | grep -c .)"
  # Every block is in exactly one range, however the sizes divide: the first
  # starts at 0, each starts where the one before ended, the last has no end.
  for case in "1000 25" "997 7" "10 9" "3 2"; do
    set -- $case
    r="$(printf 'public.t\t%s\t%s\n' "$1" $(($2 * G)) | copy_plan 4 1024 1 | sort -t "$(printf '\t')" -k2,2n | awk -F'\t' '
      NR == 1 && $4 != 0 { bad = 1 } NR > 1 && $4 != prev { bad = 1 } { prev = $5; n = NR; parts = $3 }
      END { print ((bad || prev != "-" || n != parts) ? "gap or overlap" : "ok") }')"
    check "ranges cover $1 blocks once ($2 GB, chunks of 1 GB)" ok "$r"
  done
  check "10 blocks of 9 GB: as many chunks as ranges of 2 blocks" 5 "$(printf 'public.t\t10\t%s\n' $((9 * G)) | copy_plan 4 1024 1 | grep -c .)"

  summary="$(copy_plan 4 auto 1 <<<"$big" | copy_plan_summary 4 auto 1)"
  check "summary: largest table and share" yes "$(grep -q 'the largest, public.events, is 300 GB (94%)' <<<"$summary" && echo yes || echo "$summary")"
  check "summary: what is split" yes "$(grep -q '2 table(s) larger than a chunk (10 GB, COPY_CHUNK_MB=auto) are split into 32 chunks; 4 job(s) copy 33 item(s)' <<<"$summary" && echo yes || echo "$summary")"
  summary="$(copy_plan 4 0 1 <<<"$big" | copy_plan_summary 4 0 1)"
  check "summary: COPY_CHUNK_MB=0" yes "$(grep -q 'No table is split: COPY_CHUNK_MB is 0' <<<"$summary" && echo yes || echo "$summary")"
  summary="$(copy_plan 4 auto 0 <<<"$big" | copy_plan_summary 4 auto 0)"
  check "summary: Heroku older than 14" yes "$(grep -q 'older than Postgres 14' <<<"$summary" && echo yes || echo "$summary")"
  summary="$(row public.a $((100 * 1024 * 1024)) | copy_plan 4 auto 1 | copy_plan_summary 4 auto 1)"
  check "summary: nothing larger than a chunk" yes "$(grep -q 'No table is larger than a chunk (1024 MB, COPY_CHUNK_MB=auto), so none is split' <<<"$summary" && echo yes || echo "$summary")"
  exit $fails
) || fails=$((fails + $?))

# runnable_sql: preflight's SQL for Run it for me. The expected hash is a
# literal from Python's hashlib, not from the sha256sum the helper uses.
(
  fails=0
  export WORK_DIR="$T/fixes" SECRETS_DIR="$T/secrets"
  export RENDER_DATABASE_URL='postgresql://r_user:hunter2-secret@dpg-abc-a.oregon-postgres.render.com/r_db'
  # shellcheck source=sandbox/env.sh
  . "$ROOT/sandbox/env.sh"
  ensure_dirs
  sql="INSERT INTO public.spatial_ref_sys (srid, auth_name) VALUES (910001, 'São Paulo \"grid\"') ON CONFLICT (srid) DO NOTHING;"
  want=bce22f44ab314e85351abc12a639d0276883596b684bf678edd008f5c1671fc8
  reset_runnable_sql
  check "fixes: none after reset" '[]' "$(jq -c . "$FIX_DIR/fixes.json")"
  check "fixes: prints the SQL as given" "$sql" "$(runnable_sql render "$sql")"
  check "fixes: saved under its sha256" "$sql" "$(cat "$FIX_DIR/$want.sql" 2>/dev/null)"
  check "fixes: saved without a trailing newline" "$(printf '%s' "$sql" | wc -c)" "$(wc -c <"$FIX_DIR/$want.sql" 2>/dev/null)"
  check "fixes: listed with its database" "$want render true" \
    "$(jq -r --arg s "$sql" '.[] | "\(.sha) \(.db) \(.sql == $s)"' "$FIX_DIR/fixes.json")"
  runnable_sql heroku 'SELECT 1;' >/dev/null
  runnable_sql render "$sql" >/dev/null
  check "fixes: the same SQL once" "2 heroku" "$(jq -r '"\(length) \(map(select(.sql == "SELECT 1;")) | .[0].db)"' "$FIX_DIR/fixes.json")"
  # SQL with a secret in it would show as **** on the page: printed, never saved.
  leak="ALTER ROLE r_user PASSWORD 'hunter2-secret';"
  check "fixes: SQL redact changes is still printed" "$leak" "$(runnable_sql render "$leak")"
  check "fixes: but not saved" "2 2" "$(jq length "$FIX_DIR/fixes.json") $(find "$FIX_DIR" -name '*.sql' | wc -l | tr -d ' ')"
  reset_runnable_sql
  check "fixes: reset removes the files" "[] 0" "$(jq -c . "$FIX_DIR/fixes.json") $(find "$FIX_DIR" -name '*.sql' | wc -l | tr -d ' ')"
  exit $fails
) || fails=$((fails + $?))

if [ "$fails" -ne 0 ]; then echo "$fails failure(s)"; exit 1; fi
echo "all unit tests passed"
