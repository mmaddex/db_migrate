#!/usr/bin/env bash
# Dump the Heroku schema, split out the CREATE INDEX statements, and load
# extensions plus the index-free schema into Render.
#
# Output (in $ARTIFACT_DIR/schema/):
#   schema_full.sql        pg_dump --schema-only of $SCHEMAS
#   extensions.sql         the CREATE EXTENSION statements that ran on Render,
#                          and a comment for each extension it couldn't create
#   schema_no_indexes.sql  what gets loaded now
#   indexes.sql            CREATE [UNIQUE] INDEX lines, built by build_indexes.sh
#   index_post.sql         statements that need those indexes (ATTACH PARTITION,
#                          COMMENT ON INDEX, CLUSTER ON, ...), run after the build
#   indexes_kept.txt       unique indexes kept in the schema because a foreign
#                          key depends on them, or because Bucardo uses them as
#                          the key of a table without a primary key
#
# Refuses to run if any target table already contains rows. Skips, with a
# warning, an extension Render can't create that nothing in $SCHEMAS uses;
# stops before loading the schema if something uses it.
#
# When the steps log in as the Render superuser, the same transaction gives
# the app role (the user in RENDER_DATABASE_URL) read-only access to what it
# loads, so the app can read the migrated tables before cutover makes it
# their owner.
set -euo pipefail
# shellcheck source=sandbox/env.sh
. "$(dirname "$0")/env.sh"
ensure_run_user "$@"
ensure_dirs
acquire_lock
require_env HEROKU_DATABASE_URL RENDER_DATABASE_URL
write_service_file

OUT="$ARTIFACT_DIR/schema"
mkdir -p "$OUT"

# ------------------------------------------------------ target must be empty
nonempty=""
target_tables=0
while IFS= read -r t; do
  [ -n "$t" ] || continue
  target_tables=$((target_tables + 1))
  if [ "$(psql_dst -c "SELECT EXISTS (SELECT 1 FROM $t)" </dev/null)" = t ]; then
    nonempty="$nonempty $t"
  fi
done <<EOF
$(list_tables psql_dst)
EOF
if [ -n "$nonempty" ]; then
  die "refusing to load the schema: target tables already contain rows:$nonempty. Run reset_target.sh --confirm first."
fi
if [ "$target_tables" -gt 0 ]; then
  if has_state schema.done; then
    log "schema already loaded at $(state_time schema.done) ($target_tables tables); nothing to load"
    if render_superuser_in_use; then
      app_read_grant_sql | psql_dst -f - >/dev/null 2> >(redact >&2) \
        || die "giving $(render_app_role) read access to the migrated tables failed (see above)"
      log "$(render_app_role) can read the migrated tables (read-only)"
    fi
    exit 0
  fi
  die "Render already has $target_tables table(s) in $SCHEMAS that schema.sh did not load. Drop them, or run reset_target.sh --drop-schema --confirm."
fi
clear_state schema.done

# ------------------------------------------------------------------- dump
use_client_tools
log "dumping schema of $SCHEMAS from Heroku with pg_dump $PG_CLIENT_MAJOR"
dump_args=()
IFS=',' read -r -a schema_list <<<"$SCHEMAS"
for s in "${schema_list[@]}"; do
  s="$(printf '%s' "$s" | tr -d '[:space:]')"
  [ -n "$s" ] && dump_args+=(-n "$(ident "$s")")
done
"$PG_DUMP" -d "$SRC_SERVICE" --schema-only --no-owner --no-privileges \
  --no-publications --no-subscriptions --no-security-labels --no-tablespaces \
  "${dump_args[@]}" -f "$OUT/schema_full.sql" 2> >(redact >&2) \
  || die "pg_dump failed"

# ------------------------------------------- unique indexes kept in place
# A foreign key must reference a unique index. If that index is a plain
# CREATE UNIQUE INDEX (not a PRIMARY KEY/UNIQUE constraint), it has to stay
# in the schema or the ADD CONSTRAINT ... FOREIGN KEY statement fails.
# The unique index Bucardo uses as a table's key, when the table has no
# primary key, stays too: like a primary key, it lets Bucardo find rows on
# Render by key from the first change it replicates.
psql_src -c "
  SELECT quote_ident(n.nspname) || '.' || quote_ident(i.relname)
  FROM pg_constraint fk
  JOIN pg_class i ON i.oid = fk.conindid
  JOIN pg_namespace n ON n.oid = i.relnamespace
  WHERE fk.contype = 'f'
    AND NOT EXISTS (SELECT 1 FROM pg_constraint c
                    WHERE c.conindid = fk.conindid AND c.contype IN ('p','u','x'))
  UNION
  $(bucardo_key_indexes_sql)
  ORDER BY 1" >"$OUT/indexes_kept.txt"

# ------------------------------------------------------------------ split
perl "$MIGRATE_HOME/split_schema.pl" "$OUT/indexes_kept.txt" "$OUT/indexes.sql" "$OUT/index_post.sql" \
  <"$OUT/schema_full.sql" >"$OUT/schema_no_indexes.sql" \
  || die "splitting the schema dump failed"

n_tables="$(grep -c '^CREATE TABLE ' "$OUT/schema_no_indexes.sql" || true)"
n_indexes="$(grep -c . "$OUT/indexes.sql" || true)"
grep -q '^CREATE \(UNIQUE \)\?INDEX ' "$OUT/schema_no_indexes.sql" \
  && log "unique indexes kept in the schema (for foreign keys and Bucardo keys): $(tr '\n' ' ' <"$OUT/indexes_kept.txt")"

# ------------------------------------------------------------- extensions
# Every extension Heroku has, those others require first, each in its own
# savepoint. One Render can't create is skipped if nothing in $SCHEMAS uses
# it (preflight warned); if something does, preflight blocked, and the
# schema isn't loaded.
log "creating Heroku's extensions on Render"
exts="$(heroku_extensions)"
results="$(create_extensions COMMIT <<<"$exts")" || die "creating extensions on Render failed (see output above)"
missing=""
{
  echo "-- Generated by schema.sh from Heroku's pg_extension at $(ts)"
  while IFS=$'\t' read -r ext ext_schema _; do
    [ -n "$ext" ] || continue
    res="$(extension_result "$ext" <<<"$results")"
    if [ "$res" = ok ]; then
      extension_sql "$ext" "$ext_schema"
      continue
    fi
    why="$(extension_why "$ext" "$res")"
    users="$(extension_users "$ext")"
    if [ -n "$users" ]; then
      printf -- '-- missing: %s %s, and %s use it\n' "$ext" "$why" "$SCHEMAS"
      warn "extension $ext $why. USED by $SCHEMAS ($users): the schema can't load without it"
      missing="${missing:+$missing, }$ext"
    else
      printf -- '-- skipped: %s %s, and nothing in %s uses it\n' "$ext" "$why" "$SCHEMAS"
      warn "extension $ext $why. NOT USED by anything in $SCHEMAS: skipped it"
    fi
  done <<<"$exts"
} >"$OUT/extensions.sql"
[ -z "$missing" ] || die "the schema wasn't loaded: it uses extensions Render can't create (see above; preflight blocks on this): $missing"

# ------------------------------------------------------------------- load
# With the Render superuser, the same transaction gives the app role read
# access (app_read_grant_sql), so the schema never lands without it.
log "loading schema without indexes into Render (single transaction)"
{ cat "$OUT/schema_no_indexes.sql"; app_read_grant_sql; } | psql_dst -1 -f - 2>&1 >/dev/null | redact >&2 \
  || die "loading schema_no_indexes.sql failed; nothing was committed"

mark_state schema.done
if render_superuser_in_use; then
  log "$(render_app_role) can now read the migrated tables (read-only); cutover makes it their owner"
fi
log "schema loaded: $n_tables table(s); $n_indexes index(es) deferred to build_indexes.sh"
say "schema: loaded $n_tables tables, deferred $n_indexes indexes (artifacts in $OUT)"
