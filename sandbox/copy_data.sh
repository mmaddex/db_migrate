#!/usr/bin/env bash
# Copy every migrated table from Heroku to Render with pg_dump and
# pg_restore, then start replication (start_sync.sh).
#
#   copy_data.sh [--jobs N]     N copies at a time (default COPY_JOBS, 4)
#
# In this order:
#   1. start_sync.sh --configure-only configures Bucardo's sync and puts its
#      triggers on every table on Heroku. From then on Heroku records every
#      change in Bucardo's delta tables. Bucardo isn't running, so they wait
#      there.
#   2. Render's tables are emptied with TRUNCATE.
#   3. A transaction on Heroku exports a snapshot, taken after step 1, and
#      stays open until the copy ends. Every pg_dump reads from it, so the
#      copy is one point in time.
#   4. N copies at a time, largest first: pg_dump --data-only of one table,
#      piped into pg_restore on Render in one transaction. A table larger
#      than a chunk is copied in chunks instead (see Large tables). Nothing
#      is written to the sandbox's disk. Load schema deferred the indexes, so
#      Render only maintains the primary keys and the unique indexes that
#      foreign keys and Bucardo need while the rows load.
#   5. start_sync.sh starts Bucardo with onetimecopy=0: it doesn't copy, it
#      replays the changes recorded since step 1. A change made between steps
#      1 and 3 is in the copy too. Bucardo replays a change by deleting the
#      row on Render and copying Heroku's current version, so replaying it
#      again is harmless.
#
# Insert-only tables (keys.sh insert-only): their rows from before the
# replication key was added have none (NULL). The copy has them as they are
# at the snapshot, but Bucardo can't replicate a later update or delete of
# one. Its delta trigger records the change with a NULL key, and every run
# after that fails on it ("invalid input syntax for type bigint"), so
# nothing replicates for any table, and a new copy doesn't help: the entry
# stays in Heroku's delta table. So between steps 1 and 3, for each such
# table:
#   * a trigger on Heroku starts logging every such change, and the
#     snapshot's transaction list is kept in $STATE_DIR/copy.snapshot:
#     old_row_changes (lib.sh) reports the changes the copy doesn't have,
#     status.sh shows them as an error and cutover.sh refuses;
#   * a trigger on its Bucardo delta table drops entries with a NULL key, so
#     Bucardo never sees them, and the entries already there go. Those are
#     from before the snapshot, so the copy has their changes.
# The triggers, their functions and the log are in the bucardo schema, so
# Clean up Heroku removes them with Bucardo's.
#
# Connections: Heroku limits connections per database user, and the app
# usually logs in as the same user as these steps and Bucardo. The copy
# holds one connection on Heroku for its snapshot and one per job, and
# Status takes one now and then. So before step 1 it counts the user's free
# connections (src_connections in lib.sh), runs fewer jobs if they don't fit,
# and stops before anything changes if not even one does. The app's use goes
# up and down, so a table whose connection is refused or lost anyway
# ("too many connections for role") is tried again, COPY_RETRIES times,
# waiting COPY_RETRY_SECONDS longer each time, once Render confirms the table
# is still empty. pg_restore copies in one transaction, so a failed one
# leaves nothing behind.
#
# Large tables: one table is one stream, so a table that holds most of the
# data would keep one job busy long after the others have finished. A table
# larger than a chunk (COPY_CHUNK_MB, copy_plan in lib.sh) is copied as
# ranges of its blocks on Heroku, each a separate item in the same queue:
# COPY (SELECT ... FROM ONLY t WHERE ctid >= '(a,0)' AND ctid < '(b,0)') in a
# transaction that imports the snapshot, piped into COPY t FROM STDIN on
# Render in one transaction. The ranges cover every block from 0 up, the last
# with no end, so every row in the snapshot is in exactly one chunk. The
# table counts as copied once all its chunks are. A chunk uses one
# connection on each side, like a table, so splitting adds none.
#
# Rewrites on Heroku: VACUUM FULL, CLUSTER, pg_repack, TRUNCATE or a
# rewriting ALTER TABLE between two chunks moves rows to other blocks, and
# some also make a table look empty to the snapshot. Heroku serves
# production throughout, so the copy takes no lock beyond what each read
# holds while it runs: the app's DDL and maintenance never queue behind it.
# Instead each table's file (relfilenode) is recorded in the snapshot and
# checked after every table and chunk is read (copy_unchanged). A rewrite
# gives the table a new file, so the copy stops and names the table.
#
# Why not Bucardo's onetimecopy: it copies one table at a time through
# Bucardo, and a copy that restarts (Bucardo or a database restarting
# mid-copy) empties each table on Render with DELETE. The deleted rows' space
# stays in the table: a load test ended with tables two to three times their
# size. TRUNCATE gives the space back.
#
# A rerun before the copy has finished empties Render's tables and copies
# everything again, under a new snapshot. Once the data is copied, a rerun
# only runs start_sync.sh. To copy again after that, run
# reset_target.sh --confirm first.
#
# Long-running: the web app runs it detached through job.sh and tails its
# log, so it survives a dropped connection or a redeploy of the app.
set -euo pipefail
# shellcheck source=sandbox/env.sh
. "$(dirname "$0")/env.sh"
ensure_run_user "$@"
ensure_dirs
acquire_lock
require_env HEROKU_DATABASE_URL RENDER_DATABASE_URL

JOBS="$COPY_JOBS"
while [ $# -gt 0 ]; do
  case "$1" in
    --jobs) JOBS="${2:?--jobs needs a number}"; shift 2 ;;
    *) die "unknown option $1" ;;
  esac
done
case "$JOBS" in ''|*[!0-9]*|0) die "--jobs (COPY_JOBS) must be a whole number of at least 1, not '$JOBS'" ;; esac
case "$COPY_RETRIES" in ''|*[!0-9]*) die "COPY_RETRIES must be a whole number, not '$COPY_RETRIES'" ;; esac
case "$COPY_RETRY_SECONDS" in ''|*[!0-9]*) die "COPY_RETRY_SECONDS must be a whole number, not '$COPY_RETRY_SECONDS'" ;; esac
copy_chunk_mb_ok "$COPY_CHUNK_MB" || die "COPY_CHUNK_MB must be auto, 0 or a whole number of MB, not '$COPY_CHUNK_MB'"

has_state schema.done || die "schema.sh has not completed; load the schema first"
if has_state cutover.done; then
  die "cutover already completed at $(state_time cutover.done); refusing to copy over Render"
fi
write_service_file

# start_sync.sh runs under this script's lock (see acquire_lock in lib.sh).
start_sync() { MIGRATE_LOCK_HELD=1 "$MIGRATE_HOME/start_sync.sh" "$@"; }

if has_state copy.done; then
  log "data already copied at $(state_time copy.done); starting the sync"
  start_sync || die "the data is copied, but the sync didn't start (see above). Run copy_data.sh again once that's fixed: it skips the copy"
  exit 0
fi
if has_state sync.started || bucardo_running; then
  die "Bucardo is already replicating into Render, so the copy can't start over under it. Run reset_target.sh --confirm, then copy_data.sh again"
fi
use_client_tools

# ------------------------------------------------------ 0. connection room
# One connection for the snapshot, one per job, and one for Status, which
# the app runs every 30 seconds. A count short of that is taken again twice,
# 10 seconds apart, in case the app gives back idle connections meanwhile.
for attempt in 1 2 3; do
  if ! conn="$(src_connections 2>&1)"; then
    warn "could not count the connections on Heroku, so the copy runs $JOBS job(s) without checking there's room: $(printf '%s' "$conn" | redact | grep -v '^[[:space:]]*$' | tail -n1)"
    conn=""
    break
  fi
  IFS=$'\t' read -r conn_limit conn_source conn_used conn_who <<<"$conn"
  case "$conn_limit$conn_used" in ''|*[!0-9]*) warn "could not read the connections on Heroku ('$conn'), so the copy runs $JOBS job(s) without checking there's room"; conn=""; break ;; esac
  fit=$(( conn_limit - conn_used - 2 ))
  [ "$fit" -lt "$JOBS" ] && [ "$attempt" -lt 3 ] || break
  sleep 10
done
if [ -n "$conn" ]; then
  if [ "$conn_source" = role ]; then
    allows="Heroku allows $conn_limit connections for the user in HEROKU_DATABASE_URL"
  else
    allows="Heroku's server allows $conn_limit connections (max_connections less its reserved ones)"
  fi
  held="$conn_used are in use (${conn_who})"
  if [ "$fit" -lt 1 ]; then
    die "$allows, and $held. Copy data needs 3 of them: one for its snapshot, one to copy a table and one for Status. Free some, for example by lowering your app's pool size or scaling down a process that holds idle connections, then run Copy data again"
  elif [ "$fit" -lt "$JOBS" ]; then
    warn "$allows, and $held. Copying $fit table(s) at a time instead of $JOBS, so the copy (one connection for its snapshot and one per table) and Status fit in the rest"
    JOBS="$fit"
  else
    log "$allows, and $held: room for the copy's $((JOBS + 1)) (one for its snapshot and one per table) and Status"
  fi
fi

# ------------------------------------------------------------- 1. triggers
log "configuring Bucardo and putting its triggers on Heroku before the copy, so Heroku records every change made from now on"
start_sync --configure-only || die "configuring Bucardo failed (see above). Fix that, then run copy_data.sh again"

# ------------------------------------------- 1b. insert-only tables' old rows
# The column keys.sh added insert-only, found by its comment.
# With each, its Bucardo delta table (start_sync.sh --configure-only made it).
old_row_tables="$(psql_src -c "
  SELECT quote_ident(n.nspname) || '.' || quote_ident(c.relname), quote_ident(a.attname),
         coalesce((SELECT 'bucardo.' || quote_ident(d.deltaname) FROM bucardo.bucardo_delta_names d
                   WHERE d.sync = $(lit "$SYNC_NAME") AND d.tablename = n.nspname || '.' || c.relname), '')
  FROM pg_attribute a JOIN pg_class c ON c.oid = a.attrelid JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE $(migrated_tables_where) AND c.relkind = 'r' AND a.attnum > 0 AND NOT a.attisdropped
    AND col_description(c.oid, a.attnum) LIKE 'pg-migrate replication key, insert-only%'
  ORDER BY 1" </dev/null)" || die "could not list the insert-only tables on Heroku"
if [ -n "$old_row_tables" ]; then
  log "insert-only tables: $(cut -f1 <<<"$old_row_tables" | paste -sd' ' -). Bucardo can't replicate an update or delete of a row there without a key, so a trigger on Heroku logs any after the snapshot"
  # SECURITY DEFINER, like Bucardo's own trigger functions: it runs with the
  # rights of the role that created it, whichever role the app writes as.
  psql_src <<'SQL' >/dev/null 2> >(redact >&2) || die "could not create the log of changes to old rows on Heroku (see above)"
CREATE TABLE IF NOT EXISTS bucardo.pgmigrate_old_row_changes (
  table_name text NOT NULL,
  op text NOT NULL,
  xid xid8 NOT NULL DEFAULT pg_current_xact_id(),
  at timestamptz NOT NULL DEFAULT clock_timestamp());
CREATE OR REPLACE FUNCTION bucardo.pgmigrate_old_row_change() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $pgm$
BEGIN
  INSERT INTO bucardo.pgmigrate_old_row_changes (table_name, op)
  VALUES (format('%I.%I', TG_TABLE_SCHEMA, TG_TABLE_NAME), TG_OP);
  RETURN NULL;
END
$pgm$;
CREATE OR REPLACE FUNCTION bucardo.pgmigrate_skip_row() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $pgm$
BEGIN
  RETURN NULL;
END
$pgm$;
SQL
  # One table per transaction, with a short lock timeout: CREATE TRIGGER
  # waits for the table's writers, and new writers wait behind it. The
  # delta table's trigger comes before its DELETE, so the lock it takes
  # keeps new entries out until the trigger drops them.
  while IFS=$'\t' read -r t col delta; do
    [ -n "$t" ] || continue
    [ -n "$delta" ] || die "Bucardo has no delta table for $t on Heroku; run copy_data.sh again"
    done_t=0
    for attempt in 1 2 3 4 5; do
      if err="$(psql_src -c "SET lock_timeout = '5s'" -c "
           CREATE OR REPLACE TRIGGER bucardo_pgmigrate_old_rows AFTER UPDATE OR DELETE ON $t
           FOR EACH ROW WHEN (OLD.$col IS NULL) EXECUTE FUNCTION bucardo.pgmigrate_old_row_change();
           CREATE OR REPLACE TRIGGER pgmigrate_skip_keyless BEFORE INSERT ON $delta
           FOR EACH ROW WHEN (NEW.$col IS NULL) EXECUTE FUNCTION bucardo.pgmigrate_skip_row();
           DELETE FROM $delta WHERE $col IS NULL" \
           </dev/null 2>&1 >/dev/null)"; then
        done_t=1; break
      fi
      warn "watching $t's old rows: attempt $attempt failed: $(printf '%s' "$err" | redact | head -n1)"
      sleep $((attempt * 2))
    done
    [ $done_t = 1 ] || die "could not put the trigger that watches $t's old rows on Heroku. Retry Copy data when Heroku is quieter"
  done <<<"$old_row_tables"
  log "Heroku logs any update or delete of a row without a key in $(grep -c . <<<"$old_row_tables") insert-only table(s), and keeps them out of Bucardo's delta tables"
fi

# The items to copy (copy_plan in lib.sh): each table, or each chunk of a
# table larger than a chunk, largest first so the longest copies start
# first. Partitioned tables hold no rows of their own; their partitions are
# copied.
split_ok="$(copy_split_ok)" || die "could not read Heroku's Postgres version"
sizes="$(copy_sizes)" || die "could not list Heroku's tables"
total="$(printf '%s\n' "$sizes" | grep -c . || true)"
[ "$total" -gt 0 ] || die "Heroku has no tables in $SCHEMAS to copy"
plan="$(copy_plan "$JOBS" "$COPY_CHUNK_MB" "$split_ok" <<<"$sizes")"
size="$(psql_src -c "
  SELECT pg_size_pretty(sum(pg_relation_size(c.oid))) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE $(migrated_tables_where) AND c.relkind = 'r'" </dev/null)" || size="?"
# For chunks: each table's columns, as pg_dump copies them (in order, without
# dropped or generated ones), and the session settings pg_dump and pg_restore
# use, so the rows come out and go in as they would through those. Every
# table has a line, its column list empty if it has none to copy.
columns=""
if awk -F'\t' '$3 > 1 { found = 1; exit } END { exit !found }' <<<"$plan"; then
  columns="$(psql_src -c "
    SELECT quote_ident(n.nspname) || '.' || quote_ident(c.relname),
           coalesce((SELECT string_agg(quote_ident(a.attname), ', ' ORDER BY a.attnum) FROM pg_attribute a
                     WHERE a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped AND a.attgenerated = ''), '')
    FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE $(migrated_tables_where) AND c.relkind = 'r'" </dev/null)" || die "could not list the columns of Heroku's tables"
  src_encoding="$(psql_src -c "SELECT pg_encoding_to_char(encoding) FROM pg_database WHERE datname = current_database()" </dev/null)" \
    || die "could not read Heroku's database encoding"
  common="-c client_encoding=$src_encoding -c DateStyle=ISO -c IntervalStyle=postgres -c statement_timeout=0 -c lock_timeout=0 -c idle_in_transaction_session_timeout=0 -c row_security=off"
  export COPY_SRC_OPTIONS="$common -c extra_float_digits=3"
  export COPY_DST_OPTIONS="$common -c session_replication_role=replica"
fi

# -------------------------------------------------- 2. empty Render's tables
dst_tables="$(list_tables psql_dst | paste -sd, -)"
[ -n "$dst_tables" ] || die "Render has no tables in $SCHEMAS; run schema.sh first"
log "emptying Render's tables with TRUNCATE, which also gives back the space of any earlier copy"
psql_dst -c "SET lock_timeout = '60s'" -c "TRUNCATE $dst_tables" </dev/null >/dev/null 2> >(redact >&2) \
  || die "TRUNCATE on Render failed (see above)"
printf '%s\n' "$total" >"$COPY_TOTAL"
: >"$COPY_COPIED"

# ------------------------------------------------------------- 3. snapshot
COPY_TMP="$(mktemp -d)"
snap_pid="" progress_pid=""
finish() {
  if [ -n "$progress_pid" ]; then kill "$progress_pid" 2>/dev/null || true; fi
  # Closing the FIFO ends the snapshot's psql; without a COMMIT, its
  # read-only transaction rolls back.
  { exec 8>&-; } 2>/dev/null || true
  if [ -n "$snap_pid" ]; then wait "$snap_pid" 2>/dev/null || true; fi
  rm -rf "$COPY_TMP"
}
trap finish EXIT
printf '%s\n' "$plan" >"$COPY_TMP/plan"
printf '%s\n' "$columns" >"$COPY_TMP/columns"
mkdir "$COPY_TMP/chunks"

# One psql session on Heroku, fed through a FIFO so its transaction stays
# open while the copy runs. pg_dump can only take a snapshot while the
# transaction that exported it is open.
mkfifo "$COPY_TMP/snapshot.sql"
psql_src -f - <"$COPY_TMP/snapshot.sql" >/dev/null 2>"$COPY_TMP/snapshot.err" &
snap_pid=$!
exec 8>"$COPY_TMP/snapshot.sql"
# The snapshot's transaction list goes first, in the same transaction: under
# REPEATABLE READ every statement sees the same snapshot, and once the ID is
# there, the list and the file numbers are too. The file numbers
# (relfilenode) are each table's as of the snapshot, for copy_unchanged.
printf '%s\n' "SET idle_in_transaction_session_timeout = 0;" \
  "BEGIN ISOLATION LEVEL REPEATABLE READ, READ ONLY;" \
  "SELECT pg_current_snapshot() \\g $COPY_TMP/snapshot.xids" \
  "SELECT quote_ident(n.nspname) || '.' || quote_ident(c.relname), c.relfilenode FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE $(migrated_tables_where | tr '\n' ' ') AND c.relkind = 'r' \\g $COPY_TMP/filenodes" \
  "SELECT pg_export_snapshot() \\g $COPY_TMP/snapshot.id" >&8
snapshot=""
for _ in $(seq 1 120); do
  if [ -s "$COPY_TMP/snapshot.id" ]; then
    snapshot="$(tr -d '[:space:]' <"$COPY_TMP/snapshot.id")"
    [ -z "$snapshot" ] || break
  fi
  pid_alive "$snap_pid" || break
  sleep 0.5
done
case "$snapshot" in
  ''|*[!0-9A-Fa-f-]*) die "could not export a snapshot on Heroku: $(redact <"$COPY_TMP/snapshot.err" | tr -s '\n' ' ')" ;;
esac
[ -s "$COPY_TMP/filenodes" ] \
  || die "could not read the file numbers of Heroku's tables in the snapshot: $(redact <"$COPY_TMP/snapshot.err" | tr -s '\n' ' ')"
xids="$(tr -d '[:space:]' <"$COPY_TMP/snapshot.xids" 2>/dev/null || true)"
case "$xids" in
  [0-9]*:[0-9]*:*) case "$xids" in *[!0-9:,]*) xids="" ;; esac ;;
  *) xids="" ;;
esac
[ -n "$xids" ] || die "could not read the snapshot's transactions on Heroku: $(redact <"$COPY_TMP/snapshot.err" | tr -s '\n' ' ')"
# For old_row_changes (lib.sh): a logged change to an old row is in the copy
# if its transaction is visible in this snapshot.
printf '%s\n' "$xids" >"$STATE_DIR/copy.snapshot"
log "snapshot $snapshot exported on Heroku, after Bucardo's triggers were in place"

# --------------------------------------------------------------- 4. copy
# Copies one table: pg_dump of its rows in the snapshot, piped into
# pg_restore on Render in one transaction. On Render, session_replication_role
# = replica turns off foreign key checks and triggers while the tables load
# in any order (preflight checked the login can set it). After a failure,
# tables not yet started are skipped: the rerun copies them all again anyway.
# pg_restore runs with --verbose, and its lines go to the log as they come,
# each starting with "pg_restore[<table>]:". pg_dump's go to the log if it fails.
#
# A connection that was refused or lost (connection_error in lib.sh) is tried
# again, up to COPY_RETRIES times, COPY_RETRY_SECONDS longer apart each time,
# once Render says the table is still empty. pg_restore copies in one
# transaction, so a pg_restore that failed left nothing behind, unless its
# connection was lost while it committed: then the rows may all be there,
# and copying them again would fail on the primary key or, for the rows of an
# insert-only table that have no key, double them.
copy_table() {
  local t="$1" d start st err est attempt=1 tries=$((COPY_RETRIES + 1)) wait_s rows retry note=""
  [ ! -e "$COPY_TMP/stop" ] || return 0
  d="$(mktemp -d "$COPY_TMP/t.XXXXXX")"
  start=$(date +%s)
  est="$(awk -F'\t' -v t="$t" '$1 == t { print ($2 >= 0 ? "~" $2 " rows, " : "") $3 " on Heroku"; exit }' "$COPY_TMP/estimates")"
  log "copying $t (${est:-size unknown}): pg_dump --snapshot=$COPY_SNAPSHOT --data-only --format=custom --compress=0 --table=$t | pg_restore --data-only --single-transaction --verbose, with session_replication_role = replica"
  while :; do
    "$PG_DUMP" -d "$SRC_SERVICE" --snapshot="$COPY_SNAPSHOT" --data-only --format=custom --compress=0 \
        --no-owner --no-privileges --strict-names --table="$t" 2>"$d/dump.err" |
      PGOPTIONS="-c session_replication_role=replica -c statement_timeout=0 -c lock_timeout=0 -c client_min_messages=warning" \
        "$PG_RESTORE" -d "$DST_SERVICE" --data-only --single-transaction --no-owner --no-privileges --verbose 2>&1 |
      tee "$d/restore.err" | redact | sed -u "s|^pg_restore: |pg_restore[$t]: |" >&2
    st="${PIPESTATUS[0]} ${PIPESTATUS[1]}"
    if [ "$st" = "0 0" ]; then
      if ! err="$(copy_unchanged "$t" "$d")"; then
        copy_stop "$t" "$t" "$err"
        return 1
      fi
      printf '%s\n' "$t" >>"$COPY_COPIED"
      log "copied $t in $(( $(date +%s) - start ))s ($(grep -c . "$COPY_COPIED") of $(cat "$COPY_TOTAL") tables)"
      return 0
    fi
    retry=""
    if [ "${st#* }" != 0 ] && connection_error "$d/dump.err" "$d/restore.err"; then
      err="$(copy_errors "$d")"
      while [ "$attempt" -lt "$tries" ] && [ ! -e "$COPY_TMP/stop" ]; do
        wait_s=$(( attempt * COPY_RETRY_SECONDS ))
        warn "copying $t failed on a connection (attempt $attempt of $tries): ${err:-no error message}. Trying again in ${wait_s}s"
        sleep "$wait_s"
        attempt=$((attempt + 1))
        rows="$(psql_dst -c "SET statement_timeout = '60s'" -c "SELECT EXISTS (SELECT 1 FROM $t)" </dev/null 2>"$d/check.err")" || rows=""
        case "$rows" in
          f) retry=1; break ;;
          t) note=". Render has rows in $t although its pg_restore failed, so it isn't copied again"; break ;;
        esac
        err="could not check that $t is still empty on Render: $(redact <"$d/check.err" | grep -v '^[[:space:]]*$' | tail -n1)"
      done
    fi
    [ -n "$retry" ] || break
    log "copying $t again (attempt $attempt of $tries)"
  done
  : >"$COPY_TMP/stop"
  sed "s|^pg_dump: |pg_dump[$t]: |" "$d/dump.err" | redact >&2
  err="$(copy_errors "$d")"
  warn "copying $t failed after $(( $(date +%s) - start ))s$([ "$attempt" = 1 ] || printf ' and %s attempts' "$attempt") (pg_dump exit ${st% *}, pg_restore exit ${st#* }): ${err:-no error message}${note}"
  printf '%s\t%s\n' "$t" "${err:-no error message}${note}" >>"$COPY_TMP/failed"
  return 1
}

# A failed copy_table attempt's errors on one line. It leaves out
# pg_restore's --verbose progress lines when there are error lines to show.
copy_errors() { # DIR
  local err
  err="$(cat "$1/restore.err" "$1/dump.err" | redact | grep -E 'error|ERROR|FATAL|DETAIL|HINT|CONTEXT|WARNING' ||
         cat "$1/restore.err" "$1/dump.err" | redact)"
  printf '%s\n' "$err" | sed -E 's/^(pg_dump|pg_restore): //' | grep -v '^[[:space:]]*$' | tr -s '\t\n' '  ' |
    sed 's/[[:space:]]*$//' | cut -c1-500
}

# Whether TABLE still has the file (relfilenode) it had in the snapshot.
# Called once a table or chunk has been read: then an unchanged file means
# nothing rewrote the table before or while it was read, as the read held a
# lock that a rewrite waits for. VACUUM FULL, CLUSTER, pg_repack, TRUNCATE
# and the forms of ALTER TABLE that rewrite a table each give it a new file,
# and a table never gets an old one back. A rewrite moves rows to other
# blocks, so the chunks read before and after it miss some rows and read
# others twice; TRUNCATE and a rewriting ALTER TABLE also make the table
# look empty to the snapshot. Bucardo replays inserts, updates and deletes,
# so it wouldn't repair either. The copy doesn't lock Heroku's tables to
# prevent this, so the app's own DDL and maintenance never wait behind it:
# it is found here instead, and the copy stops. The check is one short
# connection to Heroku, opened once the read's own has closed, so it adds
# none at a time; Heroku refusing it is tried again, as a copy is. Returns 1
# and prints why if the table changed or it can't tell.
copy_unchanged() { # TABLE DIR
  local t="$1" d="$2" was now err wait_s attempt=1 tries=$((COPY_RETRIES + 1))
  was="$(awk -F'\t' -v t="$t" '$1 == t { print $2; exit }' "$COPY_TMP/filenodes")"
  if [ -z "$was" ]; then
    echo "Heroku's snapshot has no file number for $t, so Copy data can't tell whether it was rewritten during the copy"
    return 1
  fi
  while :; do
    if now="$(psql_src -c "SELECT relfilenode FROM pg_class WHERE oid = $(lit "$t")::regclass" </dev/null 2>"$d/filenode.err")"; then
      [ "$now" != "$was" ] || return 0
      echo "$t was rewritten on Heroku during the copy (its file changed from $was to ${now:-none}), as VACUUM FULL, CLUSTER, pg_repack, TRUNCATE or an ALTER TABLE that rewrites it does. Rows it moved may be missing on Render or copied twice. Run Copy data again once that's over"
      return 1
    fi
    err="$(redact <"$d/filenode.err" | grep -v '^[[:space:]]*$' | tail -n1)"
    if [ "$attempt" -ge "$tries" ] || ! connection_error "$d/filenode.err"; then
      echo "could not check that $t wasn't rewritten on Heroku during the copy: ${err:-no error message}"
      return 1
    fi
    wait_s=$(( attempt * COPY_RETRY_SECONDS ))
    warn "checking that $t wasn't rewritten on Heroku failed on a connection (attempt $attempt of $tries): ${err:-no error message}. Trying again in ${wait_s}s"
    sleep "$wait_s"
    attempt=$((attempt + 1))
    log "checking that $t wasn't rewritten on Heroku again (attempt $attempt of $tries)"
  done
}

# Stops the copy over TABLE: no new item starts, and the summary names it.
copy_stop() { # TABLE LABEL WHY
  : >"$COPY_TMP/stop"
  warn "copying $2 failed: $3"
  printf '%s\t%s\n' "$1" "$3" >>"$COPY_TMP/failed"
}

# Copies one chunk of a large table: the rows in a range of its blocks on
# Heroku, read in a transaction that imports the snapshot, piped into COPY
# FROM STDIN on Render. Render's side is one transaction that commits only
# after Heroku's COPY has finished without an error: a COPY that ended early
# would otherwise look like a complete one. The transaction's ID is printed
# first, so that after a lost connection pg_xact_status says whether it
# committed: then the chunk is done; if not, it's copied again, as a table
# is (COPY_RETRIES). The chunk's rows can't be told apart from the table's
# other rows on Render, so emptiness, which copy_table checks, says nothing.
copy_chunk() { # TABLE PART PARTS FIRST_BLOCK END_BLOCK|-
  local t="$1" part="$2" parts="$3" first="$4" end="$5" id d start st err line cols dst_cols where range
  local attempt=1 tries=$((COPY_RETRIES + 1)) wait_s xid xst retry committed="" label f n tstart
  [ ! -e "$COPY_TMP/stop" ] || return 0
  label="$t, chunk $part of $parts"
  id="$(printf '%s' "$t" | md5sum | cut -c1-16)"
  d="$(mktemp -d "$COPY_TMP/c.XXXXXX")"
  start=$(date +%s)
  [ -e "$COPY_TMP/chunks/$id.start" ] || printf '%s\n' "$start" >"$COPY_TMP/chunks/$id.start"
  line="$(awk -F'\t' -v t="$t" '$1 == t { print "+" $2; exit }' "$COPY_TMP/columns")"
  if [ -z "$line" ]; then
    : >"$COPY_TMP/stop"
    warn "copying $label failed: Heroku listed no columns for $t"
    printf '%s\t%s\n' "$t" "Heroku listed no columns for it" >>"$COPY_TMP/failed"
    return 1
  fi
  cols="${line#+}"
  dst_cols=""
  [ -z "$cols" ] || dst_cols=" ($cols)"
  where="ctid >= '($first,0)'::tid"
  range="blocks $first and up"
  if [ "$end" != - ]; then
    where="$where AND ctid < '($end,0)'::tid"
    range="blocks $first to $((end - 1))"
  fi
  log "copying $label ($range): COPY (SELECT ... FROM ONLY $t WHERE $where) TO STDOUT from snapshot $COPY_SNAPSHOT | COPY $t FROM STDIN in one transaction, with session_replication_role = replica"
  while :; do
    {
      printf '%s\n' "BEGIN;" "SELECT pg_current_xact_id();" "COPY $t$dst_cols FROM STDIN;"
      PGOPTIONS="$COPY_SRC_OPTIONS" psql_src -c "BEGIN ISOLATION LEVEL REPEATABLE READ, READ ONLY" \
        -c "SET TRANSACTION SNAPSHOT '$COPY_SNAPSHOT'" \
        -c "COPY (SELECT $cols FROM ONLY $t WHERE $where) TO STDOUT" </dev/null 2>"$d/dump.err" || exit $?
      printf '%s\n' '\.' "COMMIT;"
    } | PGOPTIONS="$COPY_DST_OPTIONS" psql_dst -f - >"$d/xid" 2>"$d/restore.err"
    st="${PIPESTATUS[0]} ${PIPESTATUS[1]}"
    [ "$st" != "0 0" ] || break
    retry=""
    if connection_error "$d/dump.err" "$d/restore.err"; then
      err="$(copy_errors "$d")"
      while [ "$attempt" -lt "$tries" ] && [ ! -e "$COPY_TMP/stop" ]; do
        wait_s=$(( attempt * COPY_RETRY_SECONDS ))
        warn "copying $label failed on a connection (attempt $attempt of $tries): ${err:-no error message}. Trying again in ${wait_s}s"
        sleep "$wait_s"
        attempt=$((attempt + 1))
        # No ID: Render's transaction never got as far as the COPY.
        xid="$(head -n1 "$d/xid" 2>/dev/null | tr -dc '0-9')"
        [ -n "$xid" ] || { retry=1; break; }
        xst="$(psql_dst -c "SET statement_timeout = '60s'" -c "SELECT pg_xact_status('$xid'::xid8)" </dev/null 2>"$d/check.err")" || xst=""
        case "$xst" in
          aborted) retry=1; break ;;
          committed) committed=1; break ;;
          "in progress") err="Render's transaction $xid, which copies this chunk, is still open" ;;
          *) err="could not check whether Render committed transaction $xid, which copies this chunk: $(redact <"$d/check.err" | grep -v '^[[:space:]]*$' | tail -n1)" ;;
        esac
      done
    fi
    if [ -n "$committed" ]; then
      log "Render committed $label (transaction $xid) before the connection was lost, so it isn't copied again"
      break
    fi
    if [ -z "$retry" ]; then
      : >"$COPY_TMP/stop"
      sed "s|^|heroku[$label]: |" "$d/dump.err" | redact >&2
      sed "s|^|render[$label]: |" "$d/restore.err" | redact >&2
      err="$(copy_errors "$d")"
      warn "copying $label failed after $(( $(date +%s) - start ))s$([ "$attempt" = 1 ] || printf ' and %s attempts' "$attempt") (Heroku's psql exit ${st% *}, Render's psql exit ${st#* }): ${err:-no error message}"
      printf '%s\t%s\n' "$t" "chunk $part of $parts: ${err:-no error message}" >>"$COPY_TMP/failed"
      return 1
    fi
    log "copying $label again (attempt $attempt of $tries)"
  done
  if ! err="$(copy_unchanged "$t" "$d")"; then
    copy_stop "$t" "$label" "$err"
    return 1
  fi
  # Done. The table is copied once all its chunks are; mkdir lets only one
  # of the chunks that finish last count it.
  : >"$COPY_TMP/chunks/$id.$part"
  f=("$COPY_TMP/chunks/$id".[0-9]*)
  n=${#f[@]}
  log "copied $label in $(( $(date +%s) - start ))s ($n of $parts chunks of $t)"
  if [ "$n" -ge "$parts" ] && mkdir "$COPY_TMP/chunks/$id.done" 2>/dev/null; then
    tstart="$(cat "$COPY_TMP/chunks/$id.start" 2>/dev/null || echo "$start")"
    printf '%s\n' "$t" >>"$COPY_COPIED"
    log "copied $t in $(( $(date +%s) - tstart ))s, in $parts chunks ($(grep -c . "$COPY_COPIED") of $(cat "$COPY_TOTAL") tables)"
  fi
  return 0
}

# One line of the plan (copy_plan in lib.sh): a whole table or one chunk.
copy_item() { # "TABLE<TAB>PART<TAB>PARTS<TAB>FIRST<TAB>END"
  local t part parts first end
  IFS=$'\t' read -r t part parts first end <<<"$1"
  if [ "$parts" = 1 ]; then
    copy_table "$t"
  else
    copy_chunk "$t" "$part" "$parts" "$first" "$end"
  fi
}

# Each table's rows (Heroku's estimate, -1 if never analyzed) and size, for
# the log and the progress lines.
psql_src -c "
  SELECT quote_ident(n.nspname) || '.' || quote_ident(c.relname), c.reltuples::bigint,
         pg_size_pretty(pg_relation_size(c.oid))
  FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE $(migrated_tables_where) AND c.relkind = 'r'" </dev/null >"$COPY_TMP/estimates" 2>/dev/null || : >"$COPY_TMP/estimates"

# Every COPY_PROGRESS_SECONDS while tables load: for each table loading on
# Render, the rows loaded so far (pg_stat_progress_copy, Postgres 14 and
# later): for a whole table against Heroku's estimate, for a table copied in
# chunks the rows of the chunks loading now, with how many chunks are done.
# Then how many tables (and chunks) are done.
# It runs without the migration lock's descriptor (9) and the snapshot's (8),
# and its sleep ends with it: a leftover child holding either would keep the
# lock, or the snapshot's transaction, after this script ends.
copy_progress() {
  local rows t n b k est pct parts id f chunks_line nap=""
  local chunks_total
  chunks_total="$(awk -F'\t' '$3 > 1 { n++ } END { print n + 0 }' "$COPY_TMP/plan")"
  trap 'if [ -n "$nap" ]; then kill "$nap" 2>/dev/null; fi; exit 0' TERM
  while :; do
    sleep "$COPY_PROGRESS_SECONDS" &
    nap=$!
    wait "$nap" || exit 0
    nap=""
    rows="$(psql_dst -c "
      SELECT quote_ident(n.nspname) || '.' || quote_ident(c.relname), sum(p.tuples_processed),
             pg_size_pretty(sum(p.bytes_processed)), count(*)
      FROM pg_stat_progress_copy p JOIN pg_class c ON c.oid = p.relid JOIN pg_namespace n ON n.oid = c.relnamespace
      WHERE p.command = 'COPY FROM' AND p.datname = current_database() GROUP BY 1 ORDER BY 1" </dev/null 2>/dev/null)" || rows=""
    while IFS=$'\t' read -r t n b k; do
      [ -n "$t" ] || continue
      parts="$(awk -F'\t' -v t="$t" '$1 == t { print $3; exit }' "$COPY_TMP/plan")"
      if [ "${parts:-1}" -gt 1 ]; then
        id="$(printf '%s' "$t" | md5sum | cut -c1-16)"
        f=("$COPY_TMP/chunks/$id".[0-9]*)
        [ -e "${f[0]}" ] || f=()
        log "progress: $t: ${#f[@]} of $parts chunk(s) copied; the $k loading now have loaded $n row(s), $b, on Render"
        continue
      fi
      est="$(awk -F'\t' -v t="$t" '$1 == t { print $2; exit }' "$COPY_TMP/estimates")"
      pct=""
      if [ "${est:--1}" -gt 0 ]; then pct=" of ~$est ($(( n * 100 / est ))%)"; fi
      log "progress: $t: pg_restore has loaded $n row(s)$pct, $b, on Render"
    done <<<"$rows"
    chunks_line=""
    if [ "$chunks_total" -gt 0 ]; then
      f=("$COPY_TMP/chunks/"*.[0-9]*)
      [ -e "${f[0]}" ] || f=()
      chunks_line=" (${#f[@]} of $chunks_total chunks)"
    fi
    log "progress: $(grep -c . "$COPY_COPIED") of $total table(s) copied$chunks_line, $(( $(date +%s) - started ))s since the copy began"
  done
}

log "copying $total table(s) ($size on Heroku) with $JOBS parallel job(s), largest first, using $("$PG_DUMP" --version) and $("$PG_RESTORE" --version)"
log "copy plan: $(copy_plan_summary "$JOBS" "$COPY_CHUNK_MB" "$split_ok" <"$COPY_TMP/plan")"
started=$(date +%s)
copy_progress 8>&- 9>&- &
progress_pid=$!
export COPY_SNAPSHOT="$snapshot" COPY_TMP PG_DUMP PG_RESTORE SRC_SERVICE DST_SERVICE PGSERVICEFILE COPY_TOTAL COPY_COPIED \
  COPY_RETRIES COPY_RETRY_SECONDS
export -f copy_item copy_table copy_chunk copy_unchanged copy_stop copy_errors connection_error lit psql_src psql_dst _psql log warn _log_line ts redact
cut -f1-5 "$COPY_TMP/plan" | grep . | tr '\n' '\0' |
  xargs -0 -r -n 1 -P "$JOBS" bash -c 'copy_item "$1"' copy_data 8>&- || true
kill "$progress_pid" 2>/dev/null || true
wait "$progress_pid" 2>/dev/null || true

# The snapshot is no longer needed: end its transaction now, so Heroku's
# vacuum isn't held back while the sync starts. In a subshell: if the session
# is gone, the write's SIGPIPE ends the subshell, not this script.
( printf 'COMMIT;\n' >&8 ) 2>/dev/null || true
exec 8>&-
wait "$snap_pid" 2>/dev/null || warn "the snapshot's session on Heroku ended with an error: $(redact <"$COPY_TMP/snapshot.err" | tr -s '\n' ' ')"
snap_pid=""

if [ -s "$COPY_TMP/failed" ]; then
  failed="$(cut -f1 "$COPY_TMP/failed" | sort -u | paste -sd' ' -)"
  die "$(cut -f1 "$COPY_TMP/failed" | sort -u | grep -c .) table(s) failed to copy: $failed (errors above). Tables and chunks not yet started were skipped. Run copy_data.sh again once that's fixed: it empties Render's tables and copies them all again"
fi
copied="$(grep -c . "$COPY_COPIED" || true)"
[ "$copied" -eq "$total" ] || die "copied $copied of $total table(s), with no error reported. Run copy_data.sh again"
mark_state copy.done
log "copied $total table(s) in $(( $(date +%s) - started ))s"

# ------------------------------------------------------ 5. start the sync
log "starting the sync: Bucardo replays the changes Heroku recorded since its triggers went on"
start_sync || die "the data is copied, but the sync didn't start (see above). Run copy_data.sh again once that's fixed: it skips the copy"
