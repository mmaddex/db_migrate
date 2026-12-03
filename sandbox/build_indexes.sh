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
# any index build on Render that this run didn't start. Finishes by checking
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
  *) die "the initial copy has not finished ($reason); wait for status.sh to report phase 'copied'" ;;
esac
if has_state indexes.done; then
  log "indexes already built at $(state_time indexes.done); re-checking only"
fi
mark_state indexes.running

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

run_one() {
  # $1 = statement. Session settings make large builds bearable.
  local stmt="$1" start rc=0 errf
  errf="$(mktemp "$TMPDIR_IDX/err.XXXXXX")"
  start=$(date +%s)
  printf "SET maintenance_work_mem = '%s';\nSET statement_timeout = 0;\nSET lock_timeout = 0;\n%s\n" \
    "$INDEX_MAINTENANCE_WORK_MEM" "$stmt" | psql_dst -f - >/dev/null 2>"$errf" || rc=$?
  if [ $rc -ne 0 ]; then
    warn "failed after $(( $(date +%s) - start ))s: $stmt"
    redact <"$errf" >&2 || true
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
# line: pid, index, table, phase, progress.
other_builds() {
  psql_dst -c "
    SELECT p.pid, coalesce(quote_ident(n.nspname) || '.' || quote_ident(ic.relname), 'a new index'),
           quote_ident(n.nspname) || '.' || quote_ident(t.relname), p.phase,
           CASE WHEN p.blocks_total > 0 THEN round(100.0 * p.blocks_done / p.blocks_total) || '% of blocks' ELSE '' END
    FROM pg_stat_progress_create_index p
    JOIN pg_class t ON t.oid = p.relid JOIN pg_namespace n ON n.oid = t.relnamespace
    LEFT JOIN pg_class ic ON ic.oid = p.index_relid
    WHERE p.datid = (SELECT oid FROM pg_database WHERE datname = current_database())
      AND p.pid <> pg_backend_pid() AND n.nspname = ANY ($(schemas_sql))
    ORDER BY p.pid"
}

# Waits for every index build on Render that this run didn't start, such as
# one an earlier run left: when its job dies, Render keeps building. Dropping
# that build's index, or running ANALYZE or another build on its table,
# deadlocks with it, and Postgres cancels one of the two, often the build
# with its work done. Once it ends, its index is valid, and the build below
# skips it, or invalid, and drop_invalid drops it.
wait_for_other_builds() {
  local builds pid idx tbl phase pct next=0
  while :; do
    builds="$(other_builds </dev/null)" || die "could not check Render for index builds in progress"
    [ -n "$builds" ] || return 0
    if [ "$(date +%s)" -ge "$next" ]; then
      while IFS=$'\t' read -r pid idx tbl phase pct; do
        log "waiting for an index build this run didn't start: pid $pid, $idx on $tbl, $phase${pct:+, $pct}. An earlier run whose job died may have left it. To stop it instead, run SELECT pg_cancel_backend($pid); on Render"
      done <<<"$builds"
      next=$(( $(date +%s) + 60 ))
    fi
    sleep 5
  done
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
wait_for_other_builds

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
  wait_for_other_builds
  drop_invalid
  failed=0
  if [ "$JOBS" -le 1 ]; then
    while IFS= read -r stmt; do
      [ -n "$stmt" ] || continue
      run_one "$stmt" </dev/null || failed=$((failed + 1))
    done <"$TMPDIR_IDX/statements.sql"
  else
    export INDEX_MAINTENANCE_WORK_MEM TMPDIR_IDX PGSERVICEFILE DST_SERVICE
    export -f run_one run_table _psql psql_dst log warn _log_line ts redact
    find "$TMPDIR_IDX/tables" -name '*.sql' -print0 | sort -z |
      xargs -0 -r -P "$JOBS" -I{} bash -c 'run_table "$1"' _ {} || failed=1
  fi
  if [ -z "$(invalid_indexes)" ] && [ "$failed" -eq 0 ]; then
    break
  fi
  warn "attempt $attempt: $failed failure(s), invalid: $(invalid_indexes | tr '\n' ' ')"
done

# Statements that depend on the new indexes (ATTACH PARTITION, COMMENT ON
# INDEX, CLUSTER ON, REPLICA IDENTITY). All are no-ops when already applied.
if [ -s "$SCHEMA_OUT/index_post.sql" ]; then
  log "running dependent statements from index_post.sql"
  psql_dst -f "$SCHEMA_OUT/index_post.sql" >/dev/null 2> >(redact >&2) \
    || die "a statement in index_post.sql failed"
fi

# ---------------------------------------------------------------- verify
remaining_invalid="$(invalid_indexes)"
[ -z "$remaining_invalid" ] || die "invalid indexes remain after 3 attempts: $(printf '%s' "$remaining_invalid" | tr '\n' ' ')"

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
