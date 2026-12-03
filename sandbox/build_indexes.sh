#!/usr/bin/env bash
# Build the indexes deferred by schema.sh, on Render, while Bucardo keeps
# replicating. Runs only after the initial copy has finished.
#
#   build_indexes.sh [--jobs N]
#
# Each CREATE [UNIQUE] INDEX from indexes.sql runs as
# CREATE [UNIQUE] INDEX CONCURRENTLY IF NOT EXISTS, one statement per psql
# call (CONCURRENTLY cannot run in a transaction). With --jobs N, N tables
# build at once, each table's indexes one after another. Invalid indexes left
# by a failed or interrupted build are dropped and rebuilt, after waiting for
# any index build on Render that this run didn't start, up to three attempts.
# After a failed statement it waits for Render to answer again (up to
# INDEX_RENDER_WAIT seconds) and for any build still running on that table,
# and records the error in INDEX_FAILURES for status.sh. Finishes by checking
# that Render has every index in $SCHEMAS that Heroku has, all valid, leaving
# out the ones invalid on Heroku, which pg_dump doesn't dump.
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
write_service_file

JOBS=1
while [ $# -gt 0 ]; do
  case "$1" in
    --jobs) JOBS="${2:?--jobs needs a number}"; shift 2 ;;
    *) die "unknown option $1" ;;
  esac
done

SCHEMA_OUT="$ARTIFACT_DIR/schema"
[ -f "$SCHEMA_OUT/indexes.sql" ] || die "no $SCHEMA_OUT/indexes.sql; run schema.sh first"
copy_rc=0; reason="$(copy_done)" || copy_rc=$?
case $copy_rc in
  0) ;;
  2) die "can't confirm the initial copy finished ($reason); retry once that's over" ;;
  *) die "the copy has not finished ($reason); run copy_data.sh and wait for status.sh to report phase 'copied'" ;;
esac
if has_state indexes.done; then
  log "indexes already built at $(state_time indexes.done); checking them again and rebuilding any that are invalid"
fi
mark_state indexes.running
# Reasons from an earlier run would be stale once this one rebuilds.
rm -f "$INDEX_FAILURES"

# One CONCURRENTLY statement per line, derived from indexes.sql.
concurrent_sql() {
  perl -ne '
    next unless /^CREATE (UNIQUE )?INDEX /;
    # Partitioned parents (ON ONLY) cannot be built concurrently.
    if (/ ON ONLY /) { s/^CREATE (UNIQUE )?INDEX /CREATE $1INDEX IF NOT EXISTS /; }
    else             { s/^CREATE (UNIQUE )?INDEX /CREATE $1INDEX CONCURRENTLY IF NOT EXISTS /; }
    print;
  ' "$SCHEMA_OUT/indexes.sql"
}

# Appends why INDEX's build failed (psql's errors, in file $2) to
# INDEX_FAILURES as one line.
record_failure() {
  local err
  err="$(redact <"$2" | sed -E 's/^psql:[^:]*:[0-9]+: //; s/^psql: //' | tr -s '\t\n' '  ' | sed 's/ *$//' | cut -c1-500)" || true
  printf '%s\t%s\t%s\n' "$1" "$(ts)" "${err:-psql failed without an error message}" >>"$INDEX_FAILURES" 2>/dev/null || true
}

run_one() {
  # $1 = statement. Session settings make large builds bearable.
  local stmt="$1" start rc=0 errf names
  errf="$(mktemp "$TMPDIR_IDX/err.XXXXXX")"
  start=$(date +%s)
  printf "SET maintenance_work_mem = '%s';\nSET statement_timeout = 0;\nSET lock_timeout = 0;\n%s\n" \
    "$INDEX_MAINTENANCE_WORK_MEM" "$stmt" | psql_dst -f - >/dev/null 2>"$errf" || rc=$?
  if [ $rc -ne 0 ]; then
    warn "failed after $(( $(date +%s) - start ))s: $stmt"
    redact <"$errf" >&2 || true
    if names="$(index_statement_names "$stmt")"; then
      record_failure "${names%%$'\t'*}" "$errf"
      # When only the connection failed, Render keeps building, and the next
      # build on this table would deadlock with that build. Wait for Render
      # to answer (it may be restarting), then for builds left on the table.
      wait_for_render || true
      wait_for_other_builds "${names#*$'\t'}" || true
    fi
  else
    log "built in $(( $(date +%s) - start ))s: $(printf '%s' "$stmt" | cut -c1-160)"
  fi
  rm -f "$errf"
  return $rc
}

run_table() {
  # $1 = one table's statements (group_index_statements), run in order.
  # Fails if any failed.
  local stmt rc=0
  while IFS= read -r stmt; do
    [ -n "$stmt" ] || continue
    run_one "$stmt" </dev/null || rc=1
  done <"$1"
  return $rc
}

# Index builds on Render in $SCHEMAS that this run didn't start, one per
# line: pid, index, table, phase, progress. With $1 (schema.table), only the
# builds on that table.
other_builds() {
  local on_table=""
  [ -z "${1:-}" ] || on_table="AND p.relid = $(lit "$1")::regclass"
  psql_dst -c "
    SELECT p.pid, coalesce(quote_ident(n.nspname) || '.' || quote_ident(ic.relname), 'a new index'),
           quote_ident(n.nspname) || '.' || quote_ident(t.relname), p.phase,
           CASE WHEN p.blocks_total > 0 THEN round(100.0 * p.blocks_done / p.blocks_total) || '% of blocks' ELSE '' END
    FROM pg_stat_progress_create_index p
    JOIN pg_class t ON t.oid = p.relid JOIN pg_namespace n ON n.oid = t.relnamespace
    LEFT JOIN pg_class ic ON ic.oid = p.index_relid
    WHERE p.datid = (SELECT oid FROM pg_database WHERE datname = current_database())
      AND p.pid <> pg_backend_pid() AND n.nspname = ANY ($(schemas_sql)) $on_table
    ORDER BY p.pid"
}

# Waits for every index build on Render that this run didn't start, such as
# one an earlier run left: when its job dies, Render keeps building. Dropping
# that build's index, or running ANALYZE or another build on its table,
# deadlocks with it, and Postgres cancels one of the two, often the build
# with its work done. Once it ends, its index is valid, and the build below
# skips it, or invalid, and drop_invalid drops it. With $1 (schema.table),
# waits only for builds on that table: run_one's, after a statement failed.
# Fails if Render can't be asked.
wait_for_other_builds() {
  local table="${1:-}" builds pid idx tbl phase pct next=0
  while :; do
    builds="$(other_builds "$table" </dev/null)" || return 1
    [ -n "$builds" ] || return 0
    if [ "$(date +%s)" -ge "$next" ]; then
      while IFS=$'\t' read -r pid idx tbl phase pct; do
        if [ -n "$table" ]; then
          log "waiting for an index build Render is still running after the statement failed: pid $pid, $idx on $tbl, $phase${pct:+, $pct}. Another build on $tbl would deadlock with it"
        else
          log "waiting for an index build this run didn't start: pid $pid, $idx on $tbl, $phase${pct:+, $pct}. An earlier run whose job died may have left it. To stop it instead, run SELECT pg_cancel_backend($pid); on Render"
        fi
      done <<<"$builds"
      next=$(( $(date +%s) + 60 ))
    fi
    sleep 5
  done
}

# Waits up to INDEX_RENDER_WAIT seconds for Render's database to answer, as
# after a restart or a failover, so a retry doesn't fail on the connection
# alone. Fails if it doesn't answer in time.
wait_for_render() {
  local deadline=$(( $(date +%s) + INDEX_RENDER_WAIT )) waited=0
  until psql_dst -c 'SELECT 1' </dev/null >/dev/null 2>&1; do
    if [ "$(date +%s)" -ge "$deadline" ]; then
      warn "Render's database didn't answer for ${INDEX_RENDER_WAIT}s"
      return 1
    fi
    [ $waited = 1 ] || warn "Render's database isn't answering; waiting up to ${INDEX_RENDER_WAIT}s for it, as after a restart"
    waited=1
    sleep 10
  done
  [ $waited = 0 ] || log "Render's database is answering again"
}

drop_invalid() {
  local idx
  while IFS= read -r idx; do
    [ -n "$idx" ] || continue
    warn "dropping invalid index $idx"
    psql_dst -c "DROP INDEX CONCURRENTLY IF EXISTS $idx" </dev/null 2>&1 | redact >&2 || warn "could not drop $idx"
  done <<EOF
$(invalid_indexes)
EOF
}

TMPDIR_IDX="$(mktemp -d)"
trap 'clear_state indexes.running; rm -rf "$TMPDIR_IDX"' EXIT

# ANALYZE waits for a build's table lock, so it would deadlock with one too.
wait_for_render || die "Render's database didn't answer for ${INDEX_RENDER_WAIT}s. Run Build indexes again once it does"
wait_for_other_builds || die "could not check Render for index builds in progress"

# Fresh statistics for the copied tables: the planner uses them for the
# builds and afterwards, and status.sh's estimates become accurate.
log "running ANALYZE on the copied tables"
psql_dst -c "SET statement_timeout = 0" -c "ANALYZE $(list_tables psql_dst | paste -sd, -)" >/dev/null 2> >(redact >&2) \
  || warn "ANALYZE before the index build failed; continuing"

concurrent_sql >"$TMPDIR_IDX/statements.sql"
total="$(grep -c . "$TMPDIR_IDX/statements.sql" || true)"
log "building $total index(es) with $JOBS parallel job(s)"
if [ "$JOBS" -gt 1 ]; then
  # Different tables in parallel, each table's indexes one after another.
  # Two builds on one table deadlock: the second waits for the table lock,
  # and the first, before it can finish, waits for every transaction older
  # than its last snapshot, the second's included. Postgres then cancels the
  # first, whose scan is done.
  mkdir "$TMPDIR_IDX/tables"
  group_index_statements "$TMPDIR_IDX/statements.sql" "$TMPDIR_IDX/tables" \
    || die "could not group the statements in indexes.sql by table"
fi

for attempt in 1 2 3; do
  wait_for_render || die "Render's database didn't answer for ${INDEX_RENDER_WAIT}s. Run Build indexes again once it does: it drops and rebuilds what's invalid and skips what's built"
  wait_for_other_builds || die "could not check Render for index builds in progress"
  drop_invalid
  failed=0
  if [ "$JOBS" -le 1 ]; then
    while IFS= read -r stmt; do
      [ -n "$stmt" ] || continue
      run_one "$stmt" </dev/null || failed=$((failed + 1))
    done <"$TMPDIR_IDX/statements.sql"
  else
    export INDEX_MAINTENANCE_WORK_MEM TMPDIR_IDX PGSERVICEFILE DST_SERVICE
    export -f run_one run_table _psql psql_dst log warn _log_line ts redact lit schemas_sql \
      record_failure index_statement_names wait_for_render wait_for_other_builds other_builds
    find "$TMPDIR_IDX/tables" -name '*.sql' -print0 | sort -z |
      xargs -0 -r -P "$JOBS" -I{} bash -c 'run_table "$1"' _ {} || failed=1
  fi
  if [ -z "$(invalid_indexes)" ] && [ "$failed" -eq 0 ]; then
    break
  fi
  warn "attempt $attempt: $failed failure(s), invalid: $(invalid_indexes | tr '\n' ' ')"
done

# Checked before index_post.sql, whose statements can fail on an invalid
# index and would hide why it's invalid.
remaining_invalid="$(invalid_indexes)"
if [ -n "$remaining_invalid" ]; then
  while IFS= read -r idx; do
    rec="$(index_failure "$idx")"
    err="${rec#*$'\t'}"
    if [ -n "$err" ]; then last="Last error: ${err%.}."; else last="No error recorded."; fi
    warn "$idx is still invalid. $last $(index_failure_hint "$err")"
  done <<<"$remaining_invalid"
  die "invalid indexes remain after 3 attempts: $(printf '%s\n' "$remaining_invalid" | paste -sd' ' -). The warnings above say why and what to do"
fi

# Statements that depend on the new indexes (ATTACH PARTITION, COMMENT ON
# INDEX, CLUSTER ON, REPLICA IDENTITY). All are no-ops when already applied.
if [ -s "$SCHEMA_OUT/index_post.sql" ]; then
  log "running dependent statements from index_post.sql"
  psql_dst -f "$SCHEMA_OUT/index_post.sql" >/dev/null 2> >(redact >&2) \
    || die "a statement in index_post.sql failed"
fi

# ---------------------------------------------------------------- verify
ignored="$(invalid_indexes psql_src)"
[ -z "$ignored" ] || warn "left out of the index check, invalid on Heroku (pg_dump leaves them out, so Render doesn't get them): $(printf '%s' "$ignored" | tr '\n' ' ')"
compared_indexes psql_src >"$TMPDIR_IDX/src_idx"
compared_indexes psql_dst >"$TMPDIR_IDX/dst_idx"
n_src="$(grep -c . "$TMPDIR_IDX/src_idx" || true)"
n_dst="$(grep -c . "$TMPDIR_IDX/dst_idx" || true)"
missing="$(LC_ALL=C comm -23 "$TMPDIR_IDX/src_idx" "$TMPDIR_IDX/dst_idx" | tr '\n' ' ')"
extra="$(LC_ALL=C comm -13 "$TMPDIR_IDX/src_idx" "$TMPDIR_IDX/dst_idx" | tr '\n' ' ')"
cp "$TMPDIR_IDX/src_idx" "$ARTIFACT_DIR/indexes_source.txt"
cp "$TMPDIR_IDX/dst_idx" "$ARTIFACT_DIR/indexes_target.txt"
[ -z "$extra" ] || warn "indexes on Render that Heroku does not have: $extra"
if [ "$n_src" != "$n_dst" ] || [ -n "$missing" ]; then
  die "index count mismatch: Heroku=$n_src Render=$n_dst; missing on Render: ${missing:-none}"
fi

mark_state indexes.done
log "all $n_dst indexes present and valid on Render"
say "indexes: $n_dst/$n_src present and valid"
