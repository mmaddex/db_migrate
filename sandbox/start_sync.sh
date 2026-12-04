#!/usr/bin/env bash
# Configure Bucardo (one relgroup, one sync with onetimecopy=0), start it,
# and launch the watchdog. Idempotent: rerun it to heal a sandbox where the
# local Postgres, Bucardo or the watchdog has stopped.
#
#   start_sync.sh                    configure if needed, then start
#   start_sync.sh --configure-only   configure and put the triggers on Heroku;
#                                    don't start Bucardo
#
# Bucardo never copies the data: copy_data.sh does, with pg_dump and
# pg_restore. It runs --configure-only first, so Heroku records every change
# in Bucardo's delta tables before its snapshot, then copies, then runs this
# script to start Bucardo, which replays those changes. So starting Bucardo
# requires the copy to have finished (copy.done).
set -euo pipefail
# shellcheck source=sandbox/env.sh
. "$(dirname "$0")/env.sh"
ensure_run_user "$@"
ensure_dirs
acquire_lock
require_env HEROKU_DATABASE_URL RENDER_DATABASE_URL

CONFIGURE_ONLY=0
for a in "$@"; do
  case "$a" in
    --configure-only) CONFIGURE_ONLY=1 ;;
    *) die "unknown option $a" ;;
  esac
done

has_state schema.done || die "schema.sh has not completed; load the schema first"
if has_state cutover.done; then
  die "cutover already completed at $(state_time cutover.done); refusing to restart replication"
fi
if [ $CONFIGURE_ONLY = 0 ] && ! has_state copy.done; then
  die "the data hasn't been copied: run copy_data.sh, which starts the sync once it has copied every table"
fi
write_service_file

"$MIGRATE_HOME/start_local.sh" 9>&-

q() { lit "$1"; }
ctl_count() { psql_ctl -c "$1" </dev/null; }

# ---------------------------------------------------------------- databases
add_db() {
  local name="$1" service="$2"
  if [ "$(ctl_count "SELECT count(*) FROM bucardo.db WHERE name = $(q "$name")")" = 1 ]; then
    log "Bucardo database $name already configured"
    return 0
  fi
  log "adding Bucardo database $name"
  # Credentials come from the service file; Bucardo only stores the name.
  bucardo_cli add db "$name" "service=$service" conn="sslmode=require" 2>&1 | redact >&2 \
    || die "bucardo add db $name failed"
}
add_db heroku heroku
add_db render render

# ---------------------------------------------------------------- relgroup
n_rel="$(ctl_count "SELECT count(*) FROM bucardo.herdmap WHERE herd = $(q "$SYNC_NAME")")"
if [ "$n_rel" -gt 0 ]; then
  log "relgroup $SYNC_NAME already has $n_rel table(s)"
else
  log "adding all tables in $SCHEMAS to relgroup $SYNC_NAME"
  schema_args=()
  IFS=',' read -r -a schema_list <<<"$SCHEMAS"
  for s in "${schema_list[@]}"; do
    s="$(printf '%s' "$s" | tr -d '[:space:]')"
    [ -n "$s" ] && schema_args+=(-n "$s")
  done
  # Leave out the tables extensions own (migrated_tables_where), such as
  # PostGIS's spatial_ref_sys. Bucardo's -T matches the bare table name in
  # every schema: should an app table in $SCHEMAS share one, the count check
  # below stops here.
  while IFS=$'\t' read -r t relname; do
    [ -n "$t" ] || continue
    log "leaving out $t: an extension owns it, and Render has its own from Load schema"
    schema_args+=(-T "$relname")
  done <<EOF
$(psql_src -c "
  SELECT quote_ident(n.nspname) || '.' || quote_ident(c.relname), c.relname
  FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE c.relkind IN ('r','p') AND n.nspname = ANY ($(schemas_sql))
    AND NOT ($(migrated_tables_where))
  ORDER BY 1")
EOF
  bucardo_cli add all tables db=heroku relgroup="$SYNC_NAME" "${schema_args[@]}" 2>&1 | redact >&2 \
    || die "bucardo add all tables failed"
  n_rel="$(ctl_count "SELECT count(*) FROM bucardo.herdmap WHERE herd = $(q "$SYNC_NAME")")"
  n_src="$(list_tables psql_src | grep -c . || true)"
  [ "$n_rel" -eq "$n_src" ] || die "relgroup has $n_rel table(s) but Heroku has $n_src in $SCHEMAS"
  log "relgroup $SYNC_NAME has $n_rel table(s)"
fi

# -------------------------------------------------------------------- sync
# Bucardo validates a sync when it's added. On Heroku, validation adds
# Bucardo's triggers to every table in the relgroup, in name order, in one
# transaction. Each CREATE TRIGGER takes a SHARE ROW EXCLUSIVE lock and keeps
# it until that transaction ends, and the app's INSERT, UPDATE and DELETE wait
# for it. Under steady writes that deadlocks: Bucardo holds an early table
# while it waits for a later one, and an app transaction holds the later one
# while it waits for the early one. Postgres cancels one of the two.
#
# Validation skips a trigger that already exists. So the sync starts on a
# stage relgroup that holds one table at a time, and Bucardo validates each
# table in a transaction of its own: it waits for at most one of the app's
# tables and holds no other, so it can't deadlock with the app. The sync then
# moves to the full relgroup. That validation finds every trigger in place
# and takes no lock that the app's writes wait for.
STAGE="${SYNC_NAME}_stage"
# SQL in the control database, in one transaction. Bucardo's functions name
# its tables without the schema, as the bucardo role's search_path allows.
ctl() { { psql_ctl -c "SET search_path = bucardo, public; $1" </dev/null >/dev/null; } 2>&1 | redact >&2; }
stage_sql() {
  printf 'DELETE FROM bucardo.herdmap WHERE herd = %s; INSERT INTO bucardo.herdmap (herd, goat) VALUES (%s, %s);' \
    "$(q "$STAGE")" "$(q "$STAGE")" "$1"
}
sync_herd="$(ctl_count "SELECT herd FROM bucardo.sync WHERE name = $(q "$SYNC_NAME")")"
if [ "$sync_herd" = "$SYNC_NAME" ]; then
  log "sync $SYNC_NAME already configured"
else
  # Bucardo's goat id and schema.table of each table, in Bucardo's order.
  goats="$(ctl_count "
    SELECT g.id, g.schemaname || '.' || g.tablename
    FROM bucardo.herdmap h JOIN bucardo.goat g ON g.id = h.goat
    WHERE h.herd = $(q "$SYNC_NAME") ORDER BY g.schemaname, g.tablename")"
  n_goats="$(printf '%s\n' "$goats" | grep -c . || true)"
  [ "$n_goats" -gt 0 ] || die "relgroup $SYNC_NAME has no tables"
  if [ -z "$sync_herd" ]; then
    ctl "INSERT INTO bucardo.herd (name, about) VALUES ($(q "$STAGE"), 'pg-migrate: one table at a time, for validation')
         ON CONFLICT (name) DO NOTHING; $(stage_sql "${goats%%$'\t'*}")" \
      || die "could not create relgroup $STAGE"
    log "adding sync $SYNC_NAME (heroku:source -> render:target, onetimecopy=0: copy_data.sh copies the data)"
    bucardo_cli add sync "$SYNC_NAME" relgroup="$STAGE" dbs=heroku:source,render:target onetimecopy=0 2>&1 | redact >&2 \
      || die "bucardo add sync failed"
  fi
  # The tables that already have the sync's triggers, from the run above or
  # an earlier one: the kick trigger is the last of the three Bucardo adds in
  # a table's transaction. Bucardo 5.6.0 names it after the sync, and picks
  # a random name for a sync name over 62 characters; then none is skipped.
  kick=""
  if [ "${#SYNC_NAME}" -le 48 ]; then kick="bucardo_kick_$SYNC_NAME"; elif [ "${#SYNC_NAME}" -le 62 ]; then kick="bkick_$SYNC_NAME"; fi
  have_triggers="$(psql_src -c "
    SELECT n.nspname || '.' || c.relname
    FROM pg_trigger t JOIN pg_class c ON c.oid = t.tgrelid JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE t.tgname = $(q "$kick")" </dev/null)" || die "could not list Bucardo's triggers on Heroku"
  log "Bucardo adds its triggers on Heroku one table at a time, so they can't deadlock with the app's writes"
  i=0
  while IFS=$'\t' read -r goat table; do
    [ -n "$goat" ] || continue
    i=$((i + 1))
    if [ -n "$kick" ] && grep -Fxq -- "$table" <<<"$have_triggers"; then
      log "($i/$n_goats) $table already has Bucardo's triggers"
      continue
    fi
    log "($i/$n_goats) validating $table"
    ctl "$(stage_sql "$goat") SELECT bucardo.validate_sync($(q "$SYNC_NAME"));" \
      || die "Bucardo could not validate $table"
  done <<EOF
$goats
EOF
  log "moving sync $SYNC_NAME to relgroup $SYNC_NAME; every table has Bucardo's triggers, so this validation takes no lock the app waits for"
  ctl "UPDATE bucardo.sync SET herd = $(q "$SYNC_NAME") WHERE name = $(q "$SYNC_NAME");
       DELETE FROM bucardo.herd WHERE name = $(q "$STAGE");" \
    || die "Bucardo could not validate sync $SYNC_NAME"
fi

# --------------------------------------------------------- generated columns
# Bucardo 5.6.0 predates generated columns and includes them in its COPY
# column list, which Postgres rejects ("Generated columns cannot be used in
# COPY"). A customcols clause listing only the ordinary columns fixes both
# the source SELECT and the target COPY; Render computes the generated values.
while IFS=$'\t' read -r table clause; do
  [ -n "$table" ] || continue
  have="$(ctl_count "
    SELECT count(*) FROM bucardo.customcols cc JOIN bucardo.goat g ON g.id = cc.goat
    WHERE g.schemaname || '.' || g.tablename = $(q "$table")")"
  if [ "$have" != 0 ]; then
    log "customcols for $table already configured"
    continue
  fi
  log "excluding generated columns of $table via customcols"
  bucardo_cli add customcols "$table" "$clause" sync="$SYNC_NAME" 2>&1 | redact >&2 \
    || die "bucardo add customcols $table failed"
done <<EOF
$(psql_src -c "
  SELECT n.nspname || '.' || c.relname,
         'SELECT ' || string_agg(quote_ident(a.attname), ', ' ORDER BY a.attnum)
  FROM pg_class c
  JOIN pg_namespace n ON n.oid = c.relnamespace
  JOIN pg_attribute a ON a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped AND a.attgenerated = ''
  WHERE $(migrated_tables_where)
    AND EXISTS (SELECT 1 FROM pg_attribute g
                WHERE g.attrelid = c.oid AND g.attgenerated <> '' AND NOT g.attisdropped)
  GROUP BY 1 ORDER BY 1")
EOF

# -------------------------------------------------------------- onetimecopy
# Bucardo must never copy the data itself. A copy that restarts (Bucardo or
# a database restarting mid-copy) empties each table on Render with DELETE
# before copying it again, and the deleted rows' space stays in the table:
# a load test ended with tables two to three times their size. The sync is
# added with onetimecopy=0; this also covers one configured by an older
# version of these scripts.
otc="$(ctl_count "SELECT onetimecopy FROM bucardo.sync WHERE name = $(q "$SYNC_NAME")")"
if [ "$otc" != 0 ]; then
  log "setting onetimecopy=0 on sync $SYNC_NAME (it was $otc): copy_data.sh copies the data, not Bucardo"
  ctl "UPDATE bucardo.sync SET onetimecopy = 0 WHERE name = $(q "$SYNC_NAME");" \
    || die "could not turn off onetimecopy for sync $SYNC_NAME"
fi

if [ $CONFIGURE_ONLY = 1 ]; then
  log "Bucardo is configured, and Heroku records every change in its delta tables until Bucardo starts"
  exit 0
fi

# -------------------------------------------------------------------- start
clear_state bucardo.stopped_intentionally
# Running without the sync (see bucardo_sync_missing in lib.sh): only a
# restart brings it back. Check twice, so a controller that's restarting
# between runs isn't mistaken for a missing one.
if bucardo_sync_missing && sleep 5 && bucardo_sync_missing; then
  warn "Bucardo is running without sync $SYNC_NAME, which it could not validate when it started; restarting Bucardo"
  stop_bucardo_intentionally
  clear_state bucardo.stopped_intentionally
fi
if bucardo_running; then
  log "Bucardo already running (MCP pid $(bucardo_mcp_pid))"
else
  log "starting Bucardo"
  start_bucardo "started by start_sync.sh" || die "Bucardo did not start; see $LOG_DIR/log.bucardo"
fi
has_state sync.started || mark_state sync.started

start_watchdog
log "watchdog running (pid $(watchdog_pid))"

# Bucardo validates the sync before running it, which takes a while on a
# large schema. Its first run replays every change Heroku recorded since
# copy_data.sh put the triggers on.
why="$(wait_for_sync "$SYNC_START_TIMEOUT")" || die "$why"
log "Bucardo is running sync $SYNC_NAME (controller pid $(bucardo_ctl_pid))"
say "sync $SYNC_NAME started: Bucardo replays the changes Heroku recorded since the copy began, then keeps replicating. Run build_indexes.sh next"
