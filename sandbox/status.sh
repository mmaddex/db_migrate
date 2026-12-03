#!/usr/bin/env bash
# Report migration status. Read-only (except for log rotation).
#
#   status.sh            human-readable report
#   status.sh --json     machine-readable report (used by the web UI)
#   status.sh --exact    exact row counts (count(*)) for every table; without
#                        it, small tables are counted and the rest estimated
#
# The phase comes from the databases, not from Bucardo's own output, which
# Getsafe found unreliable:
#   not-started | schema-loaded | copying | copied | indexing | replicating
#   | cutting-over | cutover-done
set -uo pipefail
# shellcheck source=sandbox/env.sh
. "$(dirname "$0")/env.sh"
ensure_run_user "$@"
ensure_dirs

JSON=0 EXACT=0
for a in "$@"; do
  case "$a" in
    --json) JSON=1 ;;
    --exact) EXACT=1 ;;
    *) die "unknown option $a" ;;
  esac
done

ERRORS=()
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

if [ -n "${HEROKU_DATABASE_URL:-}" ] && [ -n "${RENDER_DATABASE_URL:-}" ]; then
  write_service_file
else
  ERRORS+=("HEROKU_DATABASE_URL / RENDER_DATABASE_URL not set in this sandbox")
fi

src_up=0 dst_up=0
psql_src -c 'SELECT 1' >/dev/null 2>&1 && src_up=1 || ERRORS+=("cannot connect to Heroku")
psql_dst -c 'SELECT 1' >/dev/null 2>&1 && dst_up=1 || ERRORS+=("cannot connect to Render")

# ----------------------------------------------------------- log rotation
BUCARDO_LOG="$LOG_DIR/log.bucardo"
if [ -f "$BUCARDO_LOG" ]; then
  size_mb=$(( $(stat -c %s "$BUCARDO_LOG" 2>/dev/null || echo 0) / 1048576 ))
  if [ "$size_mb" -ge "$LOG_ROTATE_MB" ]; then
    # Bucardo appends to an open handle, so copy then truncate in place.
    gzip -c "$BUCARDO_LOG" >"$LOG_DIR/log.bucardo.$(date -u +%Y%m%dT%H%M%SZ).gz" && : >"$BUCARDO_LOG"
    ls -1t "$LOG_DIR"/log.bucardo.*.gz 2>/dev/null | tail -n +6 | xargs -r rm -f
  fi
fi

# ------------------------------------------------------------- processes
pg_local=false; local_pg_running && pg_local=true
bucardo=false; bucardo_running && bucardo=true
# The sync's controller: whether Bucardo is running the sync, not only up.
sync_running=false; bucardo_sync_running && sync_running=true
sync_missing=false; [ "$sync_running" = false ] && bucardo_sync_missing && sync_missing=true
watchdog=false; watchdog_running && watchdog=true
hb_age=null
if [ -f "$STATE_DIR/watchdog.heartbeat" ]; then
  hb_age=$(( $(date -u +%s) - $(cat "$STATE_DIR/watchdog.heartbeat") ))
fi

# ------------------------------------------------------------ control db
otc=null sync_status=null last_run="null"
row="$(ctl_sync_row)"
if [ -n "$row" ]; then
  otc="${row%%	*}"; sync_status="$(printf '%s' "${row#*	}" | jq -R .)"
  last_run="$(psql_ctl -c "
    SELECT row_to_json(r) FROM (
      SELECT started, ended, status, inserts, deletes, truncates, lastgood, lastbad
      FROM bucardo.syncrun WHERE sync = $(lit "$SYNC_NAME")
      ORDER BY started DESC LIMIT 1) r" 2>/dev/null)"
  [ -n "$last_run" ] || last_run=null
fi

# ---------------------------------------------------------------- target
copy_progress='[]' index_progress='[]' invalid_indexes='[]'
if [ $dst_up = 1 ]; then
  copy_progress="$(psql_dst -c "
    SELECT coalesce(json_agg(json_build_object(
      'table', p.relid::regclass::text, 'tuples', p.tuples_processed,
      'bytes', p.bytes_processed)), '[]')
    FROM pg_stat_progress_copy p" 2>/dev/null || echo '[]')"
  index_progress="$(psql_dst -c "
    SELECT coalesce(json_agg(json_build_object(
      'table', p.relid::regclass::text, 'index', p.index_relid::regclass::text,
      'phase', p.phase, 'blocks_done', p.blocks_done, 'blocks_total', p.blocks_total,
      'tuples_done', p.tuples_done, 'tuples_total', p.tuples_total)), '[]')
    FROM pg_stat_progress_create_index p" 2>/dev/null || echo '[]')"
  # Invalid indexes no build is working on: a failed or interrupted build left
  # them. An index stays invalid while CREATE INDEX CONCURRENTLY builds it,
  # and index_progress lists those.
  invalid_indexes="$(psql_dst -c "
    SELECT coalesce(json_agg(quote_ident(n.nspname)||'.'||quote_ident(c.relname) ORDER BY n.nspname, c.relname), '[]')
    FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE NOT i.indisvalid AND n.nspname = ANY ($(schemas_sql))
      AND NOT EXISTS (SELECT 1 FROM pg_stat_progress_create_index p WHERE p.index_relid = i.indexrelid)" 2>/dev/null || echo '[]')"
fi
# Each one with the error Build indexes recorded for it, if any, and what to do.
invalid_details='[]'
while IFS= read -r idx; do
  [ -n "$idx" ] || continue
  rec="$(index_failure "$idx")"
  at="" err=""
  [ -z "$rec" ] || { at="${rec%%$'\t'*}"; err="${rec#*$'\t'}"; }
  invalid_details="$(jq -c --arg i "$idx" --arg at "$at" --arg e "$err" --arg h "$(index_failure_hint "$err")" \
    '. + [{index: $i, failed_at: (if $at == "" then null else $at end), error: (if $e == "" then null else $e end), hint: $h}]' \
    <<<"$invalid_details")"
done < <(jq -r '.[]' <<<"$invalid_indexes")

# ---------------------------------------------------------------- tables
# One row per table: name, rows, and whether the count is exact (t/f).
#
# The smallest tables are counted exactly with count(*), up to
# STATUS_EXACT_COUNT_MB of table data per database per run (smallest first),
# so the app's status polling reads at most that much. Estimates go stale on
# small tables, which change by too few rows for autovacuum to analyze them.
# Reading a table's size or rows waits for an ACCESS EXCLUSIVE lock (TRUNCATE,
# ALTER TABLE and LOCK take one), so tables with one held
# or requested are estimated instead; a lock taken in between hits the lock
# timeout, and then every table is estimated, which reads no table at all.
#
# Estimates: n_live_tup, which follows every insert and delete, once the
# table has been vacuumed or analyzed since the server's statistics were last
# reset (a crash resets them, and n_live_tup restarts from 0); before that,
# reltuples, which only VACUUM, ANALYZE and CREATE INDEX update. Right after
# Copy data the estimates can lag until autovacuum analyzes the tables: with
# its default settings, within a minute or so on any table above about 55
# rows. Smaller tables are counted.
estimate_sql="
    SELECT c.oid, c.relkind, quote_ident(n.nspname)||'.'||quote_ident(c.relname) AS name,
           (CASE WHEN s.last_vacuum IS NOT NULL OR s.last_autovacuum IS NOT NULL
                   OR s.last_analyze IS NOT NULL OR s.last_autoanalyze IS NOT NULL THEN s.n_live_tup
                 WHEN c.reltuples >= 0 THEN c.reltuples
                 ELSE coalesce(s.n_live_tup, 0) END)::bigint AS estimate
    FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
    LEFT JOIN pg_stat_user_tables s ON s.relid = c.oid
    WHERE $(migrated_tables_where)"
count_sql() { # count_sql BUDGET_BYTES
  printf '%s' "
  WITH e AS ($estimate_sql
  ), t AS (
    -- A partitioned table ('p') has no rows of its own: count(*) would read every partition.
    SELECT e.*, CASE WHEN relkind = 'r' AND NOT EXISTS (
                       SELECT 1 FROM pg_locks l WHERE l.relation = e.oid AND l.mode = 'AccessExclusiveLock')
                     THEN pg_relation_size(oid) END AS bytes
    FROM e
  ), counted AS (
    SELECT oid FROM (SELECT oid, sum(bytes) OVER (ORDER BY bytes, oid) AS running FROM t WHERE bytes IS NOT NULL) r
    WHERE running <= $1
  )
  SELECT name,
         CASE WHEN oid IN (SELECT oid FROM counted)
              THEN (xpath('/row/n/text()', query_to_xml(format('SELECT count(*) AS n FROM ONLY %s', oid::regclass), false, true, '')))[1]::text::bigint
              ELSE estimate END,
         oid IN (SELECT oid FROM counted)
  FROM t ORDER BY 1"
}
table_counts() { # table_counts psql_src|psql_dst
  "$1" -c "SET lock_timeout = '1s'" -c "SET statement_timeout = '20s'" \
       -c "$(count_sql $(( STATUS_EXACT_COUNT_MB * 1048576 )))" </dev/null 2>/dev/null \
    || "$1" -c "SELECT name, estimate, false FROM ($estimate_sql) e ORDER BY 1" </dev/null 2>/dev/null
}
exact_counts() {
  local side="$1" t
  while IFS= read -r t; do
    [ -n "$t" ] || continue
    printf '%s\t%s\tt\n' "$t" "$("$side" -c "SELECT count(*) FROM $t" </dev/null 2>/dev/null || echo -1)"
  done <<EOF
$(list_tables "$side" 2>/dev/null)
EOF
}
: >"$TMP/src.tsv"; : >"$TMP/dst.tsv"
if [ $EXACT = 1 ]; then
  [ $src_up = 1 ] && exact_counts psql_src >"$TMP/src.tsv"
  [ $dst_up = 1 ] && exact_counts psql_dst >"$TMP/dst.tsv"
else
  [ $src_up = 1 ] && table_counts psql_src >"$TMP/src.tsv"
  [ $dst_up = 1 ] && table_counts psql_dst >"$TMP/dst.tsv"
fi

# ----------------------------------------------------------------- phase
running_job() { [ -f "$JOB_DIR/$1.pid" ] && pid_alive "$(cat "$JOB_DIR/$1.pid")"; }
phase="not-started" detail=""
if has_state cutover.done; then
  phase="cutover-done"; detail="cutover finished at $(state_time cutover.done)"
elif has_state cutover.started; then
  phase="cutting-over"; detail="cutover started at $(state_time cutover.started)"
elif ! has_state sync.started; then
  # Copy data: Bucardo isn't running until the data is copied. Before the
  # sync starts, any COPY on Render is Copy data's.
  copied_n="$(grep -c . "$COPY_COPIED" 2>/dev/null || true)" copy_total="$(cat "$COPY_TOTAL" 2>/dev/null || true)"
  copy_rc_file="$(cat "$JOB_DIR/copy_data.rc" 2>/dev/null || true)"
  if running_job copy_data || [ "$copy_progress" != '[]' ]; then
    phase="copying"; detail="copy_data.sh: ${copied_n:-0} of ${copy_total:-?} table(s) copied"
  elif has_state copy.done; then
    phase="copying"; detail="data copied at $(state_time copy.done), but the sync didn't start; run copy_data.sh again (it skips the copy)"
  elif has_state schema.done && [ -n "$copy_rc_file" ] && [ "$copy_rc_file" != 0 ]; then
    phase="schema-loaded"; detail="the last copy failed after ${copied_n:-0} of ${copy_total:-?} table(s); run copy_data.sh again (it empties Render's tables and copies them all)"
  elif has_state schema.done; then
    phase="schema-loaded"; detail="run copy_data.sh"
  else
    detail="run preflight.sh, then schema.sh"
  fi
elif [ $src_up = 0 ] || [ $dst_up = 0 ]; then
  phase="unknown"; detail="a database is unreachable"
else
  copy_rc=0; reason="$(copy_done)" || copy_rc=$?
  indexing=false
  if running_job build_indexes || has_state indexes.running || [ "$index_progress" != '[]' ]; then indexing=true; fi
  # copy_done can't tell (2) while a table is locked. build_indexes.sh only
  # starts once the copy is confirmed, so that doesn't take a later phase
  # back to copying.
  if [ $copy_rc = 1 ] || { [ $copy_rc = 2 ] && ! has_state indexes.done && [ $indexing = false ]; }; then
    phase="copying"; detail="$reason"
  elif has_state indexes.done && [ "$invalid_indexes" != '[]' ]; then
    phase="replicating"; detail="indexes built at $(state_time indexes.done), but $(jq length <<<"$invalid_indexes") invalid now; run build_indexes.sh again"
  elif has_state indexes.done; then
    phase="replicating"; detail="indexes built at $(state_time indexes.done); ready for cutover"
  elif [ $indexing = true ]; then
    phase="indexing"; detail="build_indexes.sh in progress"
  else
    phase="copied"; detail="data copied at $(state_time copy.done) and Bucardo replicating; run build_indexes.sh"
  fi
fi

healthy=true
# A failed Bucardo run (e.g. a KID dying on a table) is retried forever and
# looks like a stalled copy; surface it.
if [ "$last_run" != null ] && jq -e '.lastbad == true or ((.status // "") | startswith("Failed"))' >/dev/null 2>&1 <<<"$last_run"; then
  case "$phase" in copying|copied|indexing|replicating)
    healthy=false
    ERRORS+=("last Bucardo run failed: $(jq -r '.status // ""' <<<"$last_run" | redact | cut -c1-300)")
  ;; esac
fi
# Bucardo and the watchdog run from the moment Copy data starts the sync, not
# while it copies.
if has_state sync.started; then case "$phase" in
  copying|copied|indexing|replicating)
    [ "$bucardo" = true ] || { healthy=false; ERRORS+=("Bucardo is not running"); }
    if [ "$sync_missing" = true ]; then
      healthy=false
      ERRORS+=("Bucardo is running without sync $SYNC_NAME: it couldn't validate the sync when it started, usually because a database was unreachable. Changes wait on Heroku until Bucardo restarts: the watchdog restarts it once both databases answer, or use Restart Bucardo / watchdog")
    fi
    [ "$pg_local" = true ] || { healthy=false; ERRORS+=("local control Postgres is not running"); }
    [ "$watchdog" = true ] || { healthy=false; ERRORS+=("watchdog is not running; rerun start_sync.sh"); }
    ;;
esac; fi

# Rows without a replication key (insert-only tables) that Heroku changed
# after the copy: Bucardo can't replicate those, so Render is wrong until the
# data is copied again. Not checked once cutover started: it refuses first.
if [ $src_up = 1 ] && has_state copy.done && ! has_state cutover.started && ! has_state cutover.done; then
  if old_rows="$(old_row_changes 2>/dev/null)" && [ -n "$old_rows" ]; then
    healthy=false
    ERRORS+=("$(old_row_changes_text "$old_rows")")
  fi
fi

# ------------------------------------------------------------------- jobs
jobs_json='[]'
for f in "$JOB_DIR"/*.cmd; do
  [ -e "$f" ] || continue
  name="$(basename "$f" .cmd)"
  st="finished"; rc=null
  running_job "$name" && st="running"
  [ -f "$JOB_DIR/$name.rc" ] && rc="$(cat "$JOB_DIR/$name.rc")"
  jobs_json="$(jq -c --arg n "$name" --arg s "$st" --argjson rc "${rc:-null}" \
    --arg started "$(cat "$JOB_DIR/$name.started" 2>/dev/null)" \
    '. + [{name: $n, state: $s, exit_code: $rc, started_at: $started}]' <<<"$jobs_json")"
done

markers='{}'
for m in keys.added schema.done copy.done sync.started indexes.running indexes.done cutover.started cutover.done cleanup_source.done keys.dropped \
         render.superuser render.superuser_removed bucardo.stopped_intentionally; do
  if has_state "$m"; then
    markers="$(jq -c --arg k "$m" --arg v "$(state_time "$m")" '. + {($k): $v}' <<<"$markers")"
  fi
done

log_tail=""
[ -f "$BUCARDO_LOG" ] && log_tail="$(tail -n 40 "$BUCARDO_LOG" | redact)"
restarts=""
[ -f "$STATE_DIR/watchdog.restarts" ] && restarts="$(tail -n 10 "$STATE_DIR/watchdog.restarts")"

REPORT="$(jq -n \
  --arg at "$(ts)" --arg image "$IMAGE_REVISION" --arg sync "$SYNC_NAME" --arg schemas "$SCHEMAS" \
  --arg phase "$phase" --arg detail "$detail" --argjson healthy "$healthy" \
  --argjson pg_local "$pg_local" --argjson bucardo "$bucardo" --argjson sync_running "$sync_running" --argjson watchdog "$watchdog" \
  --argjson hb_age "$hb_age" --argjson otc "$otc" --argjson sync_status "$sync_status" \
  --argjson last_run "$last_run" --argjson copy "$copy_progress" --argjson idx "$index_progress" \
  --argjson invalid "$invalid_indexes" --argjson invalid_details "$invalid_details" \
  --argjson jobs "$jobs_json" --argjson markers "$markers" \
  --rawfile src "$TMP/src.tsv" --rawfile dst "$TMP/dst.tsv" \
  --arg log_tail "$log_tail" --arg restarts "$restarts" \
  --args '
  def rows($s): $s | split("\n") | map(select(length > 0) | split("\t")
    | {key: .[0], value: {n: (.[1] | tonumber? // null), exact: (.[2] == "t")}}) | from_entries;
  (rows($src)) as $S | (rows($dst)) as $D |
  ([$S, $D] | map(keys) | add | unique) as $names |
  [$names[] | {table: ., source_rows: $S[.].n, target_rows: $D[.].n,
               exact: ([$S[.], $D[.]] | all(. == null or .exact))}] as $tables |
  {
    generated_at: $at, image_revision: $image, sync_name: $sync, schemas: $schemas,
    phase: $phase, phase_detail: $detail, healthy: $healthy,
    processes: {local_postgres: $pg_local, bucardo: $bucardo, sync: $sync_running, watchdog: $watchdog, watchdog_heartbeat_age_s: $hb_age},
    bucardo_sync: {onetimecopy: $otc, status: $sync_status, last_run: $last_run},
    copy_progress: $copy, index_progress: $idx, invalid_indexes: $invalid, invalid_index_details: $invalid_details,
    markers: $markers, jobs: $jobs, exact_counts: ($tables | all(.exact)),
    tables: $tables,
    totals: {source_rows: ([$S[].n] | map(. // 0) | add // 0), target_rows: ([$D[].n] | map(. // 0) | add // 0)},
    watchdog_restarts: ($restarts | split("\n") | map(select(length > 0))),
    log_tail: ($log_tail | split("\n")),
    errors: $ARGS.positional
  }' ${ERRORS[@]+"${ERRORS[@]}"})"

printf '%s\n' "$REPORT" >"$ARTIFACT_DIR/status.json"

if [ $JSON = 1 ]; then
  printf '%s\n' "$REPORT"
  exit 0
fi

# ------------------------------------------------------------- text report
jq -r '
  "pg-migrate status  \(.generated_at)  image=\(.image_revision)  sync=\(.sync_name)",
  "",
  "PHASE:    \(.phase)  (\(.phase_detail))",
  "HEALTHY:  \(.healthy)",
  "PROCS:    local_postgres=\(.processes.local_postgres) bucardo=\(.processes.bucardo) sync=\(.processes.sync) watchdog=\(.processes.watchdog) heartbeat_age=\(.processes.watchdog_heartbeat_age_s // "-")s",
  "BUCARDO:  onetimecopy=\(.bucardo_sync.onetimecopy // "-") status=\(.bucardo_sync.status // "-") last_run=\(.bucardo_sync.last_run // {} | "\(.started // "-") -> \(.ended // "running") \(.status // "")")",
  (if (.copy_progress | length) > 0 then "COPYING:  " + (.copy_progress | map("\(.table) \(.tuples) rows") | join(", ")) else empty end),
  (if (.index_progress | length) > 0 then "INDEXING: " + (.index_progress | map("\(.index) \(.phase)") | join(", ")) else empty end),
  (if (.invalid_indexes | length) > 0 then "INVALID INDEXES: " + (.invalid_indexes | join(", ")) else empty end),
  (.invalid_index_details[] | "  \(.index): \(.error // "no error recorded")", "    \(.hint)"),
  (if (.errors | length) > 0 then "ERRORS:   " + (.errors | join("; ")) else empty end),
  "",
  ("TABLE (\(if .exact_counts then "exact rows" elif any(.tables[]; .exact) then "rows, ~ estimated" else "estimated rows" end))" | . + (" " * (41 - length)) + "     SOURCE       TARGET"),
  (.tables[] | (if .exact then "" else "~" end) as $m
   | "\(.table | .[0:40] | . + (" " * (40 - length)))  \(.source_rows // "-" | tostring | $m + . | (" " * (11 - length)) + .)  \(.target_rows // "-" | tostring | $m + . | (" " * (11 - length)) + .)"),
  "TOTAL                                     \(.totals.source_rows | tostring | (" " * (11 - length)) + .)  \(.totals.target_rows | tostring | (" " * (11 - length)) + .)",
  (if (.watchdog_restarts | length) > 0 then "", "WATCHDOG RESTARTS:", (.watchdog_restarts[]) else empty end)
' <<<"$REPORT"

if [ "$bucardo" = true ]; then
  say ""
  say "--- bucardo status"
  timeout 20 bash -c 'cd "$LOG_DIR" && bucardo status' 2>&1 | redact | head -n 40
fi
if [ -n "$log_tail" ]; then
  say ""
  say "--- tail of $BUCARDO_LOG"
  printf '%s\n' "$log_tail" | tail -n 20
fi
