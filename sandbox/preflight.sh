#!/usr/bin/env bash
# Read-only go/no-go checks against both databases.
#
# Exits 1 if any BLOCKER is found, 0 otherwise. Writes the report to
# $ARTIFACT_DIR/preflight.txt and preflight.json.
#
# Statements run on the target are inside transactions that are rolled back
# (the session_replication_role and CREATE EXTENSION trials), with one
# exception: when the Render role can't set session_replication_role,
# preflight creates MIGRATION_SUPER_USER with the password the app generated,
# or resets that user's password while it isn't a superuser yet.
#
# SQL a warning tells people to run, when the app can run it for them, is
# also saved in $FIX_DIR (runnable_sql) for fix.sh. Preflight never runs it.
set -euo pipefail
# shellcheck source=sandbox/env.sh
. "$(dirname "$0")/env.sh"
ensure_run_user "$@"
ensure_dirs

BLOCKERS=()
WARNINGS=()
INFOS=()
blocker() { BLOCKERS+=("$*"); }
warning() { WARNINGS+=("$*"); }
info()    { INFOS+=("$*"); }

finish() {
  local report="$ARTIFACT_DIR/preflight.txt" json="$ARTIFACT_DIR/preflight.json" status=pass
  [ ${#BLOCKERS[@]} -eq 0 ] || status=fail
  {
    say "pg-migrate preflight  $(ts)  image=$IMAGE_REVISION  sync=$SYNC_NAME  schemas=$SCHEMAS"
    say ""
    local x
    for x in ${BLOCKERS[@]+"${BLOCKERS[@]}"}; do say "BLOCKER: $x"; done
    for x in ${WARNINGS[@]+"${WARNINGS[@]}"}; do say "WARN:    $x"; done
    for x in ${INFOS[@]+"${INFOS[@]}"};     do say "INFO:    $x"; done
    say ""
    say "RESULT: $status (${#BLOCKERS[@]} blocker(s), ${#WARNINGS[@]} warning(s))"
  } | redact | tee "$report"
  jq -n --arg status "$status" --arg at "$(ts)" --arg image "$IMAGE_REVISION" \
    --args '{status: $status, generated_at: $at, image_revision: $image,
             blockers: $ARGS.positional[0] | fromjson,
             warnings: $ARGS.positional[1] | fromjson,
             info: $ARGS.positional[2] | fromjson}' \
    "$(printf '%s\n' ${BLOCKERS[@]+"${BLOCKERS[@]}"} | jq -R . | jq -s -c 'map(select(length>0))')" \
    "$(printf '%s\n' ${WARNINGS[@]+"${WARNINGS[@]}"} | jq -R . | jq -s -c 'map(select(length>0))')" \
    "$(printf '%s\n' ${INFOS[@]+"${INFOS[@]}"} | jq -R . | jq -s -c 'map(select(length>0))')" \
    | redact >"$json"
  [ "$status" = pass ]
}
# shellcheck disable=SC2154  # rc is assigned inside the trap
trap 'rc=$?; if [ $rc -ne 0 ] && [ -z "${FINISHED:-}" ]; then blocker "preflight aborted unexpectedly (exit $rc)"; FINISHED=1; finish || true; fi' EXIT

# SQL a warning shows that the app can run for people goes through
# runnable_sql (lib.sh): each preflight starts with none.
reset_runnable_sql

# ------------------------------------------------------------ configuration
for var in HEROKU_DATABASE_URL RENDER_DATABASE_URL; do
  if [ -z "${!var:-}" ]; then
    blocker "$var is not set (pass it in migration.env with --env-file)"
  elif ! url_is_valid "${!var}"; then
    blocker "$var is not a valid postgres:// URL (host and database name are required)"
  elif url_password_has_colon "${!var}"; then
    warning "$var has a ':' in its password; Getsafe saw tooling break on this. Rotate the credential if anything misbehaves."
  fi
done
# The Render superuser preflight creates, used only if the app role can't set
# session_replication_role (see the trigger-disable check below).
if [ -n "${RENDER_SUPERUSER_PASSWORD:-}" ] && [ ${#BLOCKERS[@]} -eq 0 ]; then
  case "${RENDER_SUPERUSER_VERIFIER:-}" in
    'SCRAM-SHA-256$'*) ;;
    *) blocker "RENDER_SUPERUSER_VERIFIER must be the SCRAM-SHA-256 hash of RENDER_SUPERUSER_PASSWORD" ;;
  esac
  [ -n "$(render_app_role)" ] || blocker "RENDER_DATABASE_URL must include its user: cutover gives that user everything the migration creates"
fi
if [ ${#BLOCKERS[@]} -gt 0 ]; then FINISHED=1; finish; exit 1; fi
write_service_file
case "$SYNC_NAME" in
  *[!A-Za-z0-9_]*|'') blocker "SYNC_NAME must contain only letters, digits and underscores" ;;
esac

# ------------------------------------------------------------ connectivity
src_ok=1 dst_ok=1
if ! err="$(psql_src -c 'SELECT 1' 2>&1 >/dev/null)"; then
  blocker "cannot connect to Heroku (sslmode=require): $(printf '%s' "$err" | head -n1)"; src_ok=0
fi
if ! err="$(psql_dst -c 'SELECT 1' 2>&1 >/dev/null)"; then
  blocker "cannot connect to Render (sslmode=require): $(printf '%s' "$err" | head -n1)"; dst_ok=0
fi
if [ $src_ok = 0 ] || [ $dst_ok = 0 ]; then FINISHED=1; finish; exit 1; fi

for side in src dst; do
  enc="$("psql_$side" -c "SELECT ssl FROM pg_stat_ssl WHERE pid = pg_backend_pid()")"
  [ "$enc" = t ] || blocker "connection to $([ $side = src ] && echo Heroku || echo Render) is not using TLS"
done

# ---------------------------------------------------------------- versions
src_ver="$(psql_src -c 'SHOW server_version_num')"
dst_ver="$(psql_dst -c 'SHOW server_version_num')"
src_major=$((src_ver / 10000)); dst_major=$((dst_ver / 10000))
info "Heroku Postgres $(psql_src -c 'SHOW server_version'), Render Postgres $(psql_dst -c 'SHOW server_version'); client tools in this image: $PG_CLIENT_MAJORS"
[ "$src_major" -ge "$PG_MIN_MAJOR" ] \
  || blocker "Heroku runs Postgres $src_major, and pg-migrate supports Postgres $PG_MIN_MAJOR and above. Upgrade it first"
[ "$dst_major" -ge "$PG_MIN_MAJOR" ] \
  || blocker "Render runs Postgres $dst_major, and pg-migrate supports Postgres $PG_MIN_MAJOR and above. Create the Render database with $PG_MIN_MAJOR or later"
# shellcheck disable=SC2086  # PG_CLIENT_MAJORS is a space-separated list
if ! client_major="$(pick_client_major "$src_major" "$dst_major" $PG_CLIENT_MAJORS)"; then
  blocker "no client tools in this image can dump Heroku's Postgres $src_major (it has $PG_CLIENT_MAJORS); rebuild the image with $src_major in PG_CLIENT_MAJORS"
elif ! client_pg_dump "$client_major" >/dev/null || ! client_pg_restore "$client_major" >/dev/null; then
  blocker "pg_dump or pg_restore $client_major is not installed in this image (PG_CLIENT_MAJORS says it is); rebuild the image"
else
  info "schema.sh and copy_data.sh will use pg_dump and pg_restore $client_major"
  if [ "$dst_major" -lt "$src_major" ]; then
    warning "Render ($dst_major) is older than Heroku ($src_major); the schema may use features the target lacks"
  elif [ "$client_major" -gt "$dst_major" ]; then
    warning "this image has no client tools for Render's Postgres $dst_major; the dump from pg_dump $client_major may use syntax Render rejects"
  fi
  # shellcheck disable=SC2086
  oldest="$(printf '%s\n' $PG_CLIENT_MAJORS | sort -n | head -n1)"
  [ "$src_major" -ge "$oldest" ] || [ "$src_major" -lt "$PG_MIN_MAJOR" ] \
    || warning "Heroku's Postgres $src_major is older than any client tools in this image ($PG_CLIENT_MAJORS); pg_dump $client_major can read it, but this combination is untested"
fi

# -------------------------------------------- trigger-disable permission
# The schema load, Copy data's pg_restore and Bucardo disable triggers with
# session_replication_role = replica. Render's default role can't set it, so the steps log in as a
# superuser on the same database instead. Preflight creates
# MIGRATION_SUPER_USER as the app role, with the password the app generated
# for this migration, and the only thing left for people is asking Render
# support to make it a superuser.
# Nobody else ever sees that password: CREATE ROLE gets its SCRAM hash, so it
# isn't in the SQL Render runs or logs either. Once the superuser can set the
# parameter, preflight marks it and [render] logs in as it from then on.
# SQL goes between backticks: the app shows each statement as a block with a
# Copy button.
replica_sql='BEGIN; SET LOCAL session_replication_role = replica; ROLLBACK;'
first_line() { printf '%s' "$1" | head -n1 | redact; }

# Sets up the Render superuser; adds a blocker if it isn't ready.
render_superuser_setup() { # REPLICA_ERR (why the app role can't)
  local why="$1" su_role su_q app_q host exists err support drop
  su_role="$(render_superuser_role)"
  su_q="$(psql_app -c "SELECT quote_ident($(lit "$su_role"))")"
  host="$(url_field "$RENDER_DATABASE_URL" host)"
  support="ask Render support to make $su_role a superuser on the database at $host by running \`ALTER USER $su_q WITH SUPERUSER;\`, then run preflight again."
  if [ "$su_role" = "$app_role" ]; then
    blocker "the Render role $app_role cannot SET session_replication_role = replica ($why) because it isn't a superuser yet. To fix, $support"
    return
  fi
  exists="$(psql_app -c "SELECT rolsuper FROM pg_roles WHERE rolname = $(lit "$su_role")")"
  if [ -z "$exists" ]; then
    if ! err="$(psql_app -c "CREATE ROLE $su_q WITH LOGIN PASSWORD $(lit "$RENDER_SUPERUSER_VERIFIER")" 2>&1 >/dev/null)"; then
      app_q="$(psql_app -c "SELECT quote_ident($(lit "$app_role"))")"
      blocker "the Render role $app_role cannot SET session_replication_role = replica ($why), and it couldn't create $su_role to run the migration as instead ($(first_line "$err")). Creating a role takes the CREATEROLE attribute: if $app_role lacks it, ask Render support to grant it on the database at $host by running \`ALTER USER $app_q WITH CREATEROLE;\`, then run preflight again."
      return
    fi
    info "created the Render role $su_role to run the migration as, with a password only this app has"
    exists=f
  fi
  if ! err="$(psql_super -c 'SELECT 1' 2>&1 >/dev/null)"; then
    # It was there already, with another password (or no LOGIN). While it
    # isn't a superuser, the app role can reset it; a superuser it can't touch.
    drop="ask Render support to drop it by running \`DROP ROLE $su_q;\`, then run preflight again: it creates the role anew."
    if [ "$exists" = t ]; then
      blocker "the Render role $su_role already exists and is a superuser, with a password this app doesn't have ($(first_line "$err")). To fix, $drop"
      return
    fi
    if ! err="$(psql_app -c "ALTER ROLE $su_q WITH LOGIN PASSWORD $(lit "$RENDER_SUPERUSER_VERIFIER")" 2>&1 >/dev/null)"; then
      blocker "the Render role $su_role already exists with a password this app doesn't have, and $app_role couldn't reset it ($(first_line "$err")). To fix, $drop"
      return
    fi
    info "the Render role $su_role already existed: gave it a password only this app has"
    if ! err="$(psql_super -c 'SELECT 1' 2>&1 >/dev/null)"; then
      blocker "cannot log in to Render as $su_role, which this app manages: $(first_line "$err")"
      return
    fi
  fi
  if ! err="$(psql_super -c "$replica_sql" 2>&1 >/dev/null)"; then
    blocker "the Render role $app_role cannot SET session_replication_role = replica ($why), so the migration runs as $su_role, whose password only this app has, but it isn't a superuser yet. To fix, $support"
    return
  fi
  mark_state render.superuser
  write_service_file
  info "steps log in to Render as $su_role, which this app manages; cutover gives everything they create to $app_role (the Render database URL), which can read it from Load schema on"
}

app_role="$(render_app_role)"
if render_superuser_in_use; then
  # An earlier preflight in this sandbox confirmed it; the steps log in as it.
  if err="$(psql_super -c "$replica_sql" 2>&1 >/dev/null)"; then
    info "steps log in to Render as $(render_superuser_role); cutover gives everything they create to $app_role (the Render database URL), which can read it from Load schema on"
  else
    blocker "the Render role $(render_superuser_role) can no longer SET session_replication_role = replica ($(first_line "$err"))"
  fi
elif err="$(psql_app -c "$replica_sql" 2>&1 >/dev/null)"; then
  info "Render role $app_role can set session_replication_role = replica"
elif has_state render.superuser_removed; then
  # Remove Render superuser (remove_superuser.sh) dropped it: this migration is done.
  blocker "the Render role $app_role cannot SET session_replication_role = replica ($(first_line "$err")), and Remove Render superuser already dropped $MIGRATION_SUPER_USER, so preflight won't create it again. To migrate again, create a new migration"
elif render_superuser_configured; then
  render_superuser_setup "$(first_line "$err")"
else
  blocker "the Render role $app_role cannot SET session_replication_role = replica ($(first_line "$err")), and this sandbox has no Render superuser to run the migration as. Tear the sandbox down and create it again: the app gives new sandboxes one."
fi

# ------------------------------------------------------------ privileges
[ "$(psql_src -c "SELECT has_database_privilege(current_database(), 'CREATE')")" = t ] \
  || blocker "the Heroku role lacks CREATE on its database; Bucardo needs it to create the bucardo schema"
no_trigger="$(psql_src -c "
  SELECT string_agg(quote_ident(n.nspname)||'.'||quote_ident(c.relname), ', ' ORDER BY n.nspname, c.relname)
  FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE $(migrated_tables_where)
    AND NOT has_table_privilege(c.oid, 'TRIGGER')")"
[ -z "$no_trigger" ] || blocker "the Heroku role cannot create triggers on: $no_trigger"
# Tables an extension owns aren't migrated (migrated_tables_where): say which.
ext_tables="$(psql_src -c "
  SELECT string_agg(quote_ident(n.nspname)||'.'||quote_ident(c.relname)||' ('||e.extname||')', ', '
                    ORDER BY n.nspname, c.relname)
  FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
  JOIN pg_depend d ON d.classid = 'pg_class'::regclass AND d.objid = c.oid AND d.deptype = 'e'
  JOIN pg_extension e ON e.oid = d.refobjid
  WHERE c.relkind IN ('r','p') AND n.nspname = ANY ($(schemas_sql))")"
[ -z "$ext_tables" ] || info "not replicated, because an extension owns them and Load schema's CREATE EXTENSION creates them on Render: $ext_tables"
[ "$(psql_dst -c "SELECT has_database_privilege(current_database(), 'CREATE')")" = t ] \
  || blocker "the Render role lacks CREATE on its database (needed for schemas and extensions)"

missing_schemas="$(psql_src -c "
  SELECT string_agg(s, ', ') FROM unnest($(schemas_sql)) s
  WHERE NOT EXISTS (SELECT 1 FROM pg_namespace WHERE nspname = s)")"
[ -z "$missing_schemas" ] || blocker "schemas not found on Heroku: $missing_schemas"

# ----------------------------------------------------------- primary keys
# Bucardo needs a key on every table: a primary key, or a unique index it can
# use instead. keys.sh finds the tables with neither and writes the SQL that
# adds one (artifacts/keys/), which the runbook's Replication keys step shows.
rm -f "$ARTIFACT_DIR/keys/plan.json"
if keys_out="$("$MIGRATE_HOME/keys.sh" plan 2>&1)"; then
  while IFS= read -r line; do
    case "$line" in
      'BLOCKER: '*) blocker "${line#BLOCKER: }" ;;
      'WARN: '*)    warning "${line#WARN: }" ;;
      'INFO: '*)    info "${line#INFO: }" ;;
    esac
  done <<<"$keys_out"
else
  blocker "checking which tables have a key Bucardo can use failed: $(printf '%s\n' "$keys_out" | grep -m1 ' ERROR ' | sed 's/.* ERROR //')"
fi

# ------------------------------------------------------------- extensions
# Load schema creates every extension Heroku has on Render, each in its own
# savepoint (create_extensions). This runs the same transaction and rolls it
# back. One Render can't create blocks only if something in $SCHEMAS uses it
# (extension_users); Load schema skips the others.
exts="$(heroku_extensions)"
if [ -z "$exts" ]; then
  info "Heroku has no extensions besides plpgsql"
elif ! trial="$(create_extensions ROLLBACK <<<"$exts" 2>&1)"; then
  blocker "trying Heroku's extensions on Render failed: $(printf '%s\n' "$trial" | grep -vE "^(ok|fail)$(printf '\t')" | head -n1)"
else
  created=""
  while IFS=$'\t' read -r ext ext_schema ext_version; do
    [ -n "$ext" ] || continue
    res="$(extension_result "$ext" <<<"$trial")"
    if [ "$res" != ok ]; then
      why="$(extension_why "$ext" "$res")"
      case "$why" in
        "isn't available"*) fix=". Stop using it on Heroku, or replace it with one Render offers" ;;
        *) fix="" ;;
      esac
      # A warning for every one, used or not, and a blocker for a used one.
      users="$(extension_users "$ext")"
      if [ -n "$users" ]; then
        warning "extension $ext $why. USED by $SCHEMAS ($users): Load schema would fail without it"
        blocker "extension $ext $why, and $SCHEMAS use it: $users$fix"
      else
        warning "extension $ext $why. NOT USED by anything in $SCHEMAS: Load schema skips it. Check that the app's queries and function bodies don't call it"
      fi
      continue
    fi
    created="${created:+$created, }$ext"
    # Render's version: the one installed already, or the one Load schema installs.
    IFS=$'\t' read -r r_default r_schema r_version <<<"$(psql_dst -c "
      SELECT a.default_version, coalesce(n.nspname, ''), coalesce(e.extversion, '')
      FROM pg_available_extensions a
      LEFT JOIN pg_extension e ON e.extname = a.name
      LEFT JOIN pg_namespace n ON n.oid = e.extnamespace
      WHERE a.name = $(lit "$ext")" </dev/null)"
    if [ -n "$r_version" ] && [ "$r_schema" != "$ext_schema" ]; then
      warning "extension $ext is already installed on Render in schema $r_schema, but Heroku has it in $ext_schema, and the schema dump names it there. To move it, run this on Render: \`$(runnable_sql render "CREATE SCHEMA IF NOT EXISTS $(ident "$ext_schema"); ALTER EXTENSION $(ident "$ext") SET SCHEMA $(ident "$ext_schema");")\`"
    fi
    if version_older "${r_version:-$r_default}" "$ext_version"; then
      warning "extension $ext is $ext_version on Heroku, but Render $([ -n "$r_version" ] && echo has || echo installs) ${r_version:-$r_default}; anything $ext added after that won't be there"
    fi
    if [ "$ext_schema" = heroku_ext ]; then
      warning "extension $ext lives in Heroku's heroku_ext schema; schema.sh will create heroku_ext on Render so references keep working"
    fi
  done <<<"$exts"
  [ -z "$created" ] || info "Load schema installs these extensions on Render: $created"
fi

# ---------------------------------------------------- PostGIS custom SRIDs
# PostGIS's spatial_ref_sys isn't migrated, wherever PostGIS lives: Render's
# CREATE EXTENSION fills its own with the coordinate systems PostGIS ships.
# Rows someone added on Heroku (custom SRIDs) aren't among them. PostGIS
# registers a filter that picks out exactly those rows, and pg_dump dumps them
# with it; preflight runs it on Heroku, so the filter never leaves the
# database. Without one, preflight can't tell and stays quiet. Render keeps
# its own definition of an SRID it already has: the SQL adds only the others.
srs_row="$(psql_src -c "
  SELECT quote_ident(n.nspname) || '.spatial_ref_sys', n.nspname,
         (xpath('/row/s/text()', query_to_xml(format(
            'SELECT string_agg(srid::text, '','' ORDER BY srid) AS s FROM %I.spatial_ref_sys %s', n.nspname,
            coalesce(nullif(e.extcondition[array_position(e.extconfig, c.oid)], ''), 'WHERE false')),
          false, true, '')))[1]
  FROM pg_extension e
  JOIN pg_namespace n ON n.oid = e.extnamespace
  JOIN pg_class c ON c.relnamespace = n.oid AND c.relname = 'spatial_ref_sys'
  WHERE e.extname = 'postgis'")"
IFS=$'\t' read -r srs srs_schema custom <<<"$srs_row"
# "910001, 910002 and 3 more"; $1 is a comma-separated list.
srid_list() { tr ',' '\n' <<<"$1" | awk 'NR <= 10 { printf "%s%s", (NR > 1 ? ", " : ""), $0 } END { if (NR > 10) printf " and %d more", NR - 10 }'; }
if [ -n "$custom" ]; then
  r_srs="$(psql_dst -c "
    SELECT quote_ident(n.nspname) || '.spatial_ref_sys'
    FROM pg_extension e JOIN pg_namespace n ON n.oid = e.extnamespace WHERE e.extname = 'postgis'")"
  if [ -n "$r_srs" ]; then
    missing="$(psql_dst -c "
      SELECT string_agg(s::text, ',' ORDER BY s) FROM unnest('{$custom}'::int[]) s
      WHERE NOT EXISTS (SELECT 1 FROM $r_srs r WHERE r.srid = s)")"
    create=""
  else
    # Render has no PostGIS yet: the SQL creates it where Load schema would.
    missing="$custom" r_srs="$srs"
    create="$(extension_sql postgis "$srs_schema" '; ') "
  fi
  if [ -z "$missing" ]; then
    info "Render has the custom SRIDs in Heroku's $srs: $(srid_list "$custom")"
  else
    # One line, like every report line: newlines in the text become spaces
    # (WKT and PROJ strings don't depend on them).
    values="$(psql_src -c "
      SELECT string_agg(format('(%s, %L, %L, %L, %L)', srid, translate(auth_name, E'\r\n', '  '), auth_srid,
                               translate(srtext, E'\r\n', '  '), translate(proj4text, E'\r\n', '  ')),
                        ', ' ORDER BY srid)
      FROM $srs WHERE srid = ANY ('{$missing}'::int[])")"
    n_missing="$(tr ',' '\n' <<<"$missing" | grep -c .)"
    # Who can write to Render's spatial_ref_sys: its owner (the role that
    # created PostGIS) or a superuser. The database's own user usually can't.
    if render_superuser_in_use; then
      srs_who="Run it for me runs it as $(render_superuser_role), a superuser. Run as the Render database's own user, it may fail with permission denied for table spatial_ref_sys."
    else
      srs_who="If Render answers permission denied for table spatial_ref_sys, ask Render support to run it."
    fi
    warning "Heroku's $srs has $n_missing custom SRID(s) that didn't come with PostGIS, and Render lacks them: $(srid_list "$missing"). pg-migrate doesn't copy spatial_ref_sys, because Render's PostGIS brings its own, so ST_Transform and other functions that look these SRIDs up would fail on Render. To fix, run this on Render, then run preflight again: \`$(runnable_sql render "${create}INSERT INTO $r_srs (srid, auth_name, auth_srid, srtext, proj4text) VALUES $values ON CONFLICT (srid) DO NOTHING;")\` $srs_who"
  fi
fi

# ---------------------------------------------------- collation / encoding
src_loc="$(psql_src -c "SELECT pg_encoding_to_char(encoding), datcollate, datctype FROM pg_database WHERE datname = current_database()")"
dst_loc="$(psql_dst -c "SELECT pg_encoding_to_char(encoding), datcollate, datctype FROM pg_database WHERE datname = current_database()")"
IFS=$'\t' read -r s_enc s_coll s_ctype <<<"$src_loc"
IFS=$'\t' read -r d_enc d_coll d_ctype <<<"$dst_loc"
[ "$s_enc" = "$d_enc" ] || warning "encoding differs: Heroku=$s_enc Render=$d_enc"
[ "$s_coll" = "$d_coll" ] || warning "collation differs: Heroku=$s_coll Render=$d_coll. Indexes are built under Render's collation; a person must decide whether the sort-order change is acceptable"
[ "$s_ctype" = "$d_ctype" ] || warning "ctype differs: Heroku=$s_ctype Render=$d_ctype"
info "Heroku encoding/collate/ctype: $s_enc/$s_coll/$s_ctype; Render: $d_enc/$d_coll/$d_ctype"

# ------------------------------------------------- things Bucardo skips
mviews="$(psql_src -c "
  SELECT string_agg(quote_ident(schemaname)||'.'||quote_ident(matviewname), ', ' ORDER BY schemaname, matviewname)
  FROM pg_matviews WHERE schemaname = ANY ($(schemas_sql))")"
[ -z "$mviews" ] || warning "materialized views are not replicated; cutover.sh refreshes them on Render: $mviews"

lobs="$(psql_src -c "SELECT count(*) FROM pg_largeobject_metadata")"
[ "$lobs" = 0 ] || warning "$lobs large object(s) exist on Heroku; large objects are NOT migrated"

heroku_invalid="$(invalid_indexes psql_src | paste -sd, - | sed 's/,/, /g')"
[ -z "$heroku_invalid" ] || warning "invalid index(es) on Heroku, left by a failed CREATE INDEX CONCURRENTLY or REINDEX CONCURRENTLY: $heroku_invalid. Queries don't use them, though a unique one can still reject rows. pg_dump leaves them out, so Render won't have them, and Build indexes and Cut over leave them out of their index checks. To keep one, rebuild it on Heroku before Load schema (DROP INDEX CONCURRENTLY, then CREATE INDEX CONCURRENTLY); otherwise drop it"

gencols="$(psql_src -c "
  SELECT string_agg(DISTINCT quote_ident(n.nspname)||'.'||quote_ident(c.relname), ', ')
  FROM pg_attribute a JOIN pg_class c ON c.oid = a.attrelid JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE a.attgenerated <> '' AND NOT a.attisdropped AND $(migrated_tables_where)" 2>/dev/null || true)"
[ -z "$gencols" ] || info "tables with generated columns; pg_dump and Bucardo's COPY (customcols, which start_sync.sh adds) leave those columns out, and Render computes them: $gencols"

unlogged="$(psql_src -c "
  SELECT string_agg(quote_ident(n.nspname)||'.'||quote_ident(c.relname), ', ' ORDER BY n.nspname, c.relname)
  FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE c.relpersistence = 'u' AND $(migrated_tables_where)")"
[ -z "$unlogged" ] || warning "unlogged tables (replicated, but contents are lost if Render restarts): $unlogged"

# ------------------------------------------------------ Heroku specifics
heroku_refs="$(psql_src -c "
  SELECT count(*) FROM (
    SELECT 1 FROM pg_views WHERE schemaname = ANY ($(schemas_sql)) AND definition ILIKE '%heroku_ext%'
    UNION ALL
    SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
      WHERE n.nspname = ANY ($(schemas_sql)) AND (p.prosrc ILIKE '%heroku_ext%' OR array_to_string(p.proconfig, ',') ILIKE '%heroku_ext%')
    UNION ALL
    SELECT 1 FROM pg_attrdef d JOIN pg_class c ON c.oid = d.adrelid JOIN pg_namespace n ON n.oid = c.relnamespace
      WHERE n.nspname = ANY ($(schemas_sql)) AND pg_get_expr(d.adbin, d.adrelid) ILIKE '%heroku_ext%'
    UNION ALL
    SELECT 1 FROM pg_db_role_setting s WHERE array_to_string(s.setconfig, ',') ILIKE '%heroku_ext%'
  ) x")"
[ "$heroku_refs" = 0 ] || warning "$heroku_refs object(s) or settings reference the heroku_ext schema; check search_path and qualified names after cutover"

if [ "$(psql_src -c "SELECT 1 FROM pg_namespace WHERE nspname = 'bucardo'")" = 1 ]; then
  warning "a bucardo schema already exists on Heroku (left over from an earlier run?). Copy data reuses it; cleanup_source.sh removes it"
fi

# --------------------------------------------------------- target state
dst_tables="$(psql_dst -c "
  SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE $(migrated_tables_where)")"
if [ "$dst_tables" != 0 ]; then
  if has_state schema.done; then
    info "Render already has $dst_tables table(s) in $SCHEMAS (schema loaded at $(state_time schema.done))"
  else
    warning "Render already has $dst_tables table(s) in $SCHEMAS; schema.sh expects an empty target schema"
  fi
fi

# ------------------------------------------------------------- sizing info
info "Heroku database size: $(psql_src -c "SELECT pg_size_pretty(pg_database_size(current_database()))")"
while IFS=$'\t' read -r t sz rows; do
  [ -n "$t" ] && info "table $t: $sz, ~$rows rows"
done <<EOF
$(psql_src -c "
  SELECT quote_ident(n.nspname)||'.'||quote_ident(c.relname),
         pg_size_pretty(pg_total_relation_size(c.oid)),
         greatest(c.reltuples, 0)::bigint
  FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE $(migrated_tables_where)
  ORDER BY pg_total_relation_size(c.oid) DESC LIMIT 25")
EOF
ntables="$(list_tables psql_src | grep -c . || true)"
info "$ntables table(s) in $SCHEMAS will be replicated"

# What Copy data will copy as one stream and what in chunks (copy_plan in
# lib.sh), for COPY_JOBS jobs. Copy data runs fewer if Heroku's connections
# are short, and works the plan out again when it starts.
if ! copy_chunk_mb_ok "$COPY_CHUNK_MB"; then
  blocker "COPY_CHUNK_MB must be auto, 0 or a whole number of MB, not '$COPY_CHUNK_MB'"
elif split_ok="$(copy_split_ok)" && sizes="$(copy_sizes)" && [ -n "$sizes" ]; then
  plan="$(copy_plan "$COPY_JOBS" "$COPY_CHUNK_MB" "$split_ok" <<<"$sizes")"
  info "Copy data with COPY_JOBS=$COPY_JOBS: $(copy_plan_summary "$COPY_JOBS" "$COPY_CHUNK_MB" "$split_ok" <<<"$plan")"
  # The largest table: its share of the data, size, and how many items.
  big_t="" big_share=0 big_bytes=0 big_parts=1
  IFS=$'\t' read -r big_t big_share big_bytes big_parts <<<"$(awk -F'\t' '
    $2 == 1 { tot += $7; if ($7 > max) { max = $7; t = $1; p = $3 } }
    END { if (tot > 0) printf "%s\t%.0f\t%.0f\t%d\n", t, max * 100 / tot, max, p }' <<<"$plan")" || true
  if [ -n "$big_t" ] && [ "$big_parts" = 1 ] && [ "$big_share" -gt 50 ] && [ "$big_bytes" -ge $((1024 * 1024 * 1024)) ]; then
    if [ "$split_ok" != 1 ]; then why="Heroku is older than Postgres 14, so Copy data can't read part of a table without scanning all of it"
    else why="COPY_CHUNK_MB is $COPY_CHUNK_MB"; fi
    warning "$big_t holds ${big_share}% of the data and is copied as one stream ($why), so how long Copy data takes depends mostly on that one table"
  fi
else
  warning "could not work out which tables Copy data will copy in chunks"
fi

FINISHED=1
finish
