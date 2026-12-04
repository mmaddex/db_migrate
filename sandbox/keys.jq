# Turns keys.sql's catalog facts into keys.sh's plan: which tables need a
# replication key, the SQL that adds them (on Heroku) and removes them later
# (on Heroku and Render), and preflight report lines.
#
#   jq -n --argjson src <keys.sql on Heroku> --argjson dst_added <.added on Render>
#         --argjson nulls <{table: "t"|"f"|"timeout"|"error"}>
#         --argjson src_major <Heroku's major> --argjson min_major <PG_MIN_MAJOR>
#         --arg disk_warn_pct <KEYS_DISK_WARN_PERCENT>
#         [--argjson insert_only <["schema.table", ...] chosen insert-only>] -f keys.jq
#
# Insert-only: a table chosen insert-only (keys.sh insert-only) gets its key
# without the backfill, if Heroku has counted no updates and no deletes on
# it. Its existing rows keep a NULL key: Copy data copies them with pg_dump,
# which needs no key, and new rows get one from the default. Bucardo can't
# replicate an update or delete of a row without a key, so Copy data watches
# for one (see copy_data.sh). A chosen table with updates or deletes gets the
# backfill, with a warning.
#
# Identifiers and literals in the input are already quoted by Postgres.
# Nothing volatile (row counts, sizes) goes into the SQL text: keys.sh
# compares its hash with the one the runbook showed before running it.

def cols: "(" + (.columns | join(", ")) + ")";

# Free disk the backfill can take on Heroku, in bytes, for a table from
# keys.sql: the part filled before the first VACUUM (a tenth of the table, at
# least 10000 pages), whose new row versions go to the end of the table; a
# tenth more for rows the app writes meanwhile; as much again as the existing
# indexes, which get an entry for every new row version and don't shrink
# after VACUUM; and about 30 bytes a row for the new unique index. WAL comes
# on top. Measured: a 361 MB table with a 20 MB index and 3M rows took 183 MB;
# this says 220 MB.
# Insert-only: only the unique index, which has an entry for every row, NULL
# or not.
def disk_needed:
  if .mode == "insert-only" then .rows * 30 | floor
  else
    ([.heap_bytes, ([.heap_bytes / 10, 10000 * 8192] | max)] | min)
    + .heap_bytes / 10 + .index_bytes + .rows * 30
    | floor
  end;

def pretty:
  if . >= 1073741824 then "\(. / 1073741824 * 10 | round / 10) GB"
  elif . >= 1048576 then "\(. / 1048576 | round) MB"
  else "\(. / 1024 | ceil) kB" end;

# Why a table needs a key, or null when Bucardo can use the one it has.
def need($nulls):
  (.key) as $k
  | if $k == null then
      (if .marked then "the replication key pg-migrate started adding has no unique index yet"
       else "no primary key or unique index" end)
    elif ($k.valid | not) then
      (if $k.marked then "the unique index on its replication key, \($k.index), is invalid (a CREATE INDEX CONCURRENTLY failed)"
       else "Bucardo would use its unique index \($k.index), which is invalid" end)
    # A key added insert-only has NULLs on the rows from before it, by design.
    elif $k.nullable and $nulls[.table] == "t" and (($k.marked and .insert_only) | not) then
      (if $k.marked then "some rows have no \(.col) yet"
       else "Bucardo would use its unique index \($k.index), but some rows have NULL in \($k | cols)" end)
    else null end;

# The two procedures the backfill calls, written once before the first table.
# They live in the session's temporary schema, so they go when it ends.
def procedures:
  [ "-- The backfill's procedures. They live in this session's temporary schema and",
    "-- go when it ends.",
    "--",
    "-- pgm_fill_pages fills col on the rows in pages first_page to last_page - 1 of",
    "-- tbl, 100 pages per transaction. After each batch it pauses as long as the",
    "-- batch took (at most a second), so it writes rows and WAL at about half the",
    "-- rate it could, and leaves the rest of the I/O to the app.",
    "CREATE OR REPLACE PROCEDURE pg_temp.pgm_fill_pages(tbl regclass, col name, seq regclass,",
    "                                                   first_page bigint, last_page bigint, total_pages bigint)",
    "LANGUAGE plpgsql AS $pgm$",
    "DECLARE",
    "  tname    text := (SELECT format('%I.%I', n.nspname, c.relname) FROM pg_class c",
    "                    JOIN pg_namespace n ON n.oid = c.relnamespace WHERE c.oid = tbl);",
    "  fill_sql text := format('UPDATE %1$s SET %2$I = nextval(%3$L::regclass)'",
    "                          ' WHERE ctid >= $1 AND ctid < $2 AND %2$I IS NULL', tname, col, seq);",
    "  page     bigint := first_page;",
    "  upto     bigint;",
    "  n        bigint;",
    "  filled   bigint := 0;",
    "  started  timestamptz;",
    "  reported timestamptz := clock_timestamp();",
    "BEGIN",
    "  WHILE page < last_page LOOP",
    "    started := clock_timestamp();",
    "    upto := least(page + 100, last_page);",
    "    EXECUTE fill_sql USING format('(%s,0)', page)::tid, format('(%s,0)', upto)::tid;",
    "    GET DIAGNOSTICS n = ROW_COUNT;",
    "    filled := filled + n;",
    "    page := upto;",
    "    COMMIT;",
    "    PERFORM pg_sleep(least(extract(epoch FROM clock_timestamp() - started), 1));",
    "    IF clock_timestamp() - reported > interval '10 seconds' THEN",
    "      RAISE NOTICE '%: % of % pages done', tname, page, total_pages;",
    "      reported := clock_timestamp();",
    "    END IF;",
    "  END LOOP;",
    "  RAISE NOTICE '%: % row(s) filled, % of % pages done', tname, filled, page, total_pages;",
    "END",
    "$pgm$;",
    "",
    "-- pgm_fill_rest fills col on the rows the app updated while pgm_fill_pages ran:",
    "-- their new versions can land in pages it had already passed. It finds them",
    "-- through the unique index on col (a B-tree index keeps NULLs), 1000 per",
    "-- transaction, so it doesn't read the whole table again.",
    "CREATE OR REPLACE PROCEDURE pg_temp.pgm_fill_rest(tbl regclass, col name, seq regclass)",
    "LANGUAGE plpgsql AS $pgm$",
    "DECLARE",
    "  tname    text := (SELECT format('%I.%I', n.nspname, c.relname) FROM pg_class c",
    "                    JOIN pg_namespace n ON n.oid = c.relnamespace WHERE c.oid = tbl);",
    "  fill_sql text := format('UPDATE %1$s SET %2$I = nextval(%3$L::regclass) WHERE %2$I IS NULL'",
    "                          ' AND ctid = ANY (ARRAY(SELECT ctid FROM %1$s WHERE %2$I IS NULL LIMIT 1000))',",
    "                          tname, col, seq);",
    "  left_sql text := format('SELECT EXISTS (SELECT 1 FROM %1$s WHERE %2$I IS NULL)', tname, col);",
    "  n        bigint;",
    "  more     boolean;",
    "  filled   bigint := 0;",
    "BEGIN",
    "  LOOP",
    "    EXECUTE fill_sql;",
    "    GET DIAGNOSTICS n = ROW_COUNT;",
    "    filled := filled + n;",
    "    COMMIT;",
    "    IF n = 0 THEN",
    "      -- None left, or the app updated the ones found before this UPDATE got",
    "      -- to them: check before stopping.",
    "      EXECUTE left_sql INTO more;",
    "      EXIT WHEN NOT more;",
    "      PERFORM pg_sleep(0.1);",
    "    END IF;",
    "  END LOOP;",
    "  RAISE NOTICE '%: % row(s) the app updated during the backfill, now filled too', tname, filled;",
    "END",
    "$pgm$;" ]
  | join("\n");

# How a table that needs a key gets it: "insert-only" if it was set up that
# way already, or it's chosen and Heroku has counted no updates and no
# deletes on it; else "backfill".
def eligible: .updates != null and .deletes != null and .updates == 0 and .deletes == 0;
def mode:
  if .insert_only then "insert-only"
  elif .chosen and eligible then "insert-only"
  else "backfill" end;

# The column, its default and its unique index, without the backfill.
def add_insert_only($i; $n):
  . as $t
  | [ "-- \($i)/\($n) \($t.table): \($t.reason). Insert-only: no backfill.",
      "SET lock_timeout = '5s';",
      "CREATE SEQUENCE IF NOT EXISTS \($t.seq);",
      "ALTER TABLE \($t.table) ADD COLUMN IF NOT EXISTS \($t.col) bigint;",
      "ALTER TABLE \($t.table) ALTER COLUMN \($t.col) SET DEFAULT nextval(\($t.seq_lit)::regclass);",
      "ALTER SEQUENCE \($t.seq) OWNED BY \($t.table).\($t.col);",
      "COMMENT ON COLUMN \($t.table).\($t.col) IS 'pg-migrate replication key, insert-only: new rows get one, rows from before it keep NULL. Lets Bucardo replicate this table. Safe to drop once the migration is done.';",
      "RESET lock_timeout;",
      "-- Rows from before this keep NULL in \($t.col): Copy data copies them as they",
      "-- are, and new rows get a key from the default. Copy data reports any update",
      "-- or delete of a row without a key, which Bucardo can't replicate." ]
    + (if $t.idx_state == "invalid" then
         ["-- An earlier CREATE INDEX CONCURRENTLY failed and left this index invalid.",
          "DROP INDEX CONCURRENTLY IF EXISTS \($t.idx_q);"]
       else [] end)
    + [ "CREATE UNIQUE INDEX CONCURRENTLY IF NOT EXISTS \($t.idx) ON \($t.table) (\($t.col));" ]
  | join("\n");

def add_one($i; $n):
  . as $t
  | [ "-- \($i)/\($n) \($t.table): \($t.reason)",
      "SET lock_timeout = '5s';",
      "CREATE SEQUENCE IF NOT EXISTS \($t.seq);",
      "ALTER TABLE \($t.table) ADD COLUMN IF NOT EXISTS \($t.col) bigint;",
      "ALTER TABLE \($t.table) ALTER COLUMN \($t.col) SET DEFAULT nextval(\($t.seq_lit)::regclass);",
      "ALTER SEQUENCE \($t.seq) OWNED BY \($t.table).\($t.col);",
      "COMMENT ON COLUMN \($t.table).\($t.col) IS 'pg-migrate replication key: lets Bucardo replicate this table. Safe to drop once the migration is done.';",
      "RESET lock_timeout;",
      "-- Fill \($t.col) on the existing rows (new rows get it from the default), a tenth",
      "-- of the table at a time and at least 10000 pages. VACUUM after each part frees",
      "-- the old row versions, so the next part reuses their space instead of",
      "-- growing the table. \\gexec runs each CALL and VACUUM this query returns.",
      "SELECT format('CALL pg_temp.pgm_fill_pages(%L, %L, %L, %s, %s, %s)',",
      "              \($t.table_lit), \($t.col_lit), \($t.seq_lit),",
      "              first_page, least(first_page + step, pages), pages),",
      "       format('VACUUM %s', \($t.table_lit))",
      "  FROM (SELECT pages, greatest(10000, ceil(pages / 10.0)::bigint) AS step",
      "          FROM (SELECT pg_relation_size(\($t.table_lit)) / current_setting('block_size')::bigint AS pages) s) p,",
      "       generate_series(0, pages - 1, step) first_page",
      " ORDER BY first_page",
      "\\gexec" ]
    + (if $t.idx_state == "invalid" then
         ["-- An earlier CREATE INDEX CONCURRENTLY failed and left this index invalid.",
          "DROP INDEX CONCURRENTLY IF EXISTS \($t.idx_q);"]
       else [] end)
    + [ "CREATE UNIQUE INDEX CONCURRENTLY IF NOT EXISTS \($t.idx) ON \($t.table) (\($t.col));",
        "-- Fresh statistics, so pgm_fill_rest's lookups use the new index.",
        "ANALYZE \($t.table);",
        "CALL pg_temp.pgm_fill_rest(\($t.table_lit), \($t.col_lit), \($t.seq_lit));" ]
  | join("\n");

def drop_one:
  [ "-- \(.table)" ]
  + [ .indexes[] | "DROP INDEX CONCURRENTLY IF EXISTS \(.);" ]
  + [ "SET lock_timeout = '5s';",
      "ALTER TABLE IF EXISTS \(.table) DROP COLUMN IF EXISTS \(.col);",
      "RESET lock_timeout;" ]
  | join("\n");

# On a Heroku older than min_major no table gets SQL: the backfill's batches
# need TID range scans (Postgres 14), and pg-migrate supports 14 and above.
($src_major < $min_major) as $too_old
| "Heroku runs Postgres \($src_major), and pg-migrate supports Postgres \($min_major) and above" as $too_old_text
| ($ARGS.named.insert_only // []) as $chosen
| (if $src.stats_reset then "since its statistics were last reset, at \($src.stats_reset)"
   else "since its statistics began" end) as $since
| ($src.tables | map(.table as $t | . + {reason: need($nulls), chosen: any($chosen[]; . == $t),
                                          insert_only: (.insert_only // false)}
                     | if $too_old and .reason != null and .manual == null then .manual = $too_old_text else . end)) as $tables
| [ $tables[] | select(.reason != null) | . + {mode: mode} ] as $needs
| [ $needs[] | select(.manual == null) | . + {disk_needed: disk_needed} ] as $auto
| [ $auto[] | select(.mode == "backfill") ] as $backfill
| [ $needs[] | select(.manual != null) ] as $manual
| [ $tables[] | select(.reason == null and .key != null) ] as $keyed
| ([ $src.added[], $dst_added[] ]
   | group_by([.table, .col])
   | map(.[0] + {indexes: ([ .[].indexes[] ] | unique)})) as $added
| ([ $auto[].disk_needed ] | add) as $disk_needed
| $src.database_bytes as $db_bytes
| ($disk_warn_pct | tonumber) as $warn_pct
# Warn about the free disk only when it's at least $warn_pct percent of the
# database's size (KEYS_DISK_WARN_PERCENT), and report it as INFO below that.
# Without the database's size, warn.
| ($disk_needed != null and ($db_bytes == null or $disk_needed * 100 >= $db_bytes * $warn_pct)) as $disk_warn
| {
    tables: [ $needs[] | {table, reason, manual, owner_ok, rows, size, update_triggers,
                          col, sequence: .seq, index: .idx_q,
                          disk_needed: (if .manual == null then (disk_needed | pretty) else null end),
                          mode, chosen, inserts, updates, deletes, insert_only_ok: eligible} ],
    insert_only_chosen: $chosen,
    stats_since: $since,
    disk_needed: (if $disk_needed == null then null else $disk_needed | pretty end),
    disk_warn: $disk_warn,
    database_size: (if $db_bytes == null then null else $db_bytes | pretty end),
    keyed: [ $keyed[] | {table, index: .key.index, columns: .key.columns, nullable: .key.nullable,
                         added: .key.marked, insert_only: (.key.marked and .insert_only), nulls: $nulls[.table]} ],
    added: $added,
    add_sql: (if $auto == [] then "" else
      ([ "-- pg-migrate: add a replication key to each table Bucardo can't replicate yet:",
         "-- a bigint column, filled in paced batches, with a unique index built without",
         "-- locking the table. Run it on Heroku with psql (heroku pg:psql -a <app>):",
         "-- it uses psql's \\gexec, and the backfill and CREATE INDEX CONCURRENTLY",
         "-- commit as they go, so it can't run inside a transaction. Safe to run again.",
         "-- Then run preflight again."]
       + (if $backfill == $auto then [] else
           [ "-- Tables marked insert-only get the column and the index without the backfill." ] end)
       + [ "SET statement_timeout = 0;" ]
       + (if $backfill == [] then [] else
           [ "-- Pace this session's VACUUM and ANALYZE like autovacuum's, not flat out.",
             "SET vacuum_cost_delay = '2ms';" ] end) | join("\n"))
      + "\n\n" + (if $backfill == [] then "" else procedures + "\n\n" end)
      + ([ $auto | length as $n | to_entries[] | (.key + 1) as $i | .value
           | if .mode == "insert-only" then add_insert_only($i; $n) else add_one($i; $n) end ] | join("\n\n"))
      + "\n"
      end),
    drop_sql: (if $added == [] then "" else
      ([ "-- pg-migrate: remove the replication keys pg-migrate added. Run it after cutover",
         "-- and Clean up Heroku: Bucardo's triggers on Heroku use these columns, and",
         "-- writes to the table fail if the column goes first. Run it on Heroku and on",
         "-- Render with psql, not inside a transaction. Safe to run again. Dropping a",
         "-- column also drops the sequence it owns.",
         "SET statement_timeout = 0;" ] | join("\n"))
      + "\n\n" + ([ $added[] | drop_one ] | join("\n\n")) + "\n"
      end),
    report: (
      (if $needs == [] then
         (if $keyed == [] then [{level: "INFO", text: "every table has a primary key"}]
          else [{level: "INFO", text: "every table has a primary key or a unique index Bucardo can use as its key"}] end)
       else
         [{level: "BLOCKER",
           text: ("tables without a primary key (Bucardo cannot replicate them): "
                  + ([ $needs[].table ] | join(", ")) + ". "
                  + (if $too_old then $too_old_text + ": upgrade it, then run preflight again"
                     elif $manual == [] then "The runbook's Replication keys step has SQL that adds one to each"
                     elif $auto == [] then "Add a primary key or unique index by hand (see the warnings)"
                     else "The runbook's Replication keys step has SQL that adds one to each except "
                       + ([ $manual[].table ] | join(", ")) + ", which need one added by hand (see the warnings)"
                     end))}]
       end)
      + [ $needs[] | select(.reason != "no primary key or unique index")
          | {level: "WARN", text: "\(.table): \(.reason)"} ]
      + [ $manual[] | select(.manual != $too_old_text)
          | {level: "WARN", text: "\(.table): no SQL generated, because \(.manual)"} ]
      + (if $disk_needed == null then [] else
          ("adding the replication keys needs up to about \($disk_needed | pretty) of free disk on Heroku ("
           + ([ $auto[] | "\(.table) \(.disk_needed | pretty)" ] | join(", ")) + ")") as $text
          | if $disk_warn then
              [{level: "WARN", text: ($text + ", plus room for the WAL it writes. "
                  + (if $db_bytes == null then "Check" else "The database is \($db_bytes | pretty): check" end)
                  + " that the Heroku plan's storage limit (heroku pg:info) leaves room for both")}]
            else
              [{level: "INFO", text: ($text + ", less than KEYS_DISK_WARN_PERCENT (\($warn_pct)%) of the database's \($db_bytes | pretty)")}]
            end
         end)
      + [ $auto[] | select(.owner_ok | not)
          | {level: "WARN", text: "\(.table): the Heroku role doesn't own it or can't create objects in its schema, so its owner must run the SQL"} ]
      + [ $auto[] | select(.chosen and .mode == "backfill")
          | {level: "WARN", text: ("\(.table): chosen insert-only, but "
              + (if .updates == null or .deletes == null then "Heroku has no statistics on it"
                 else "Heroku has counted \(.updates) update(s) and \(.deletes) delete(s) on it \($since)" end)
              + ". Bucardo can't replicate an update or delete of a row without a key, so its SQL fills the key on every row like the others")} ]
      + [ $auto[] | select(.mode == "insert-only")
          | {level: "INFO", text: "\(.table): insert-only: its SQL adds the key without the backfill. Heroku has counted \(.inserts // 0) insert(s) and no updates or deletes on it \($since). Rows from before keep a NULL key: Copy data copies them as they are and reports any update or delete of one, which Bucardo can't replicate"} ]
      + [ $auto[] | select(.mode == "backfill" and .update_triggers != [])
          | {level: "WARN", text: "\(.table): the backfill updates every row once, which fires its UPDATE trigger(s) \(.update_triggers | join(", ")) for each row. Check that they don't change data (an updated_at column, an audit log)"} ]
      + [ $keyed[] | {level: "INFO", text: ("\(.table) has no primary key; Bucardo will use "
            + (if .key.marked then "the replication key pg-migrate added, " else "its unique index " end)
            + "\(.key.index) \(.key | cols)"
            + (if .key.marked and .insert_only
               then ", added insert-only: rows from before it have none, and Copy data reports any update or delete of one"
               else "" end))} ]
      + [ $keyed[] | select(.key.nullable and (.key.marked | not) and $nulls[.table] == "f")
          | {level: "WARN", text: "\(.table): the columns of \(.key.index) allow NULL. None has one now, but a row that gets one later won't replicate its updates and deletes (cutover's row counts would catch it)"} ]
      + [ $keyed[] | select(.key.nullable and ($nulls[.table] == "timeout" or $nulls[.table] == "error"))
          | {level: "WARN", text: "\(.table): couldn't check whether \(.key | cols) of \(.key.index) holds NULLs (\(if $nulls[.table] == "timeout" then "timed out after 30s" else "query failed" end)). Rows with a NULL there won't replicate their updates and deletes"} ]
    )
  }
