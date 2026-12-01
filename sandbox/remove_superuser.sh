#!/usr/bin/env bash
# Removes MIGRATION_SUPER_USER (migration_super_user), the Render superuser
# preflight created for this migration, once the migration is done with it.
#
#   remove_superuser.sh --confirm      remove it
#   remove_superuser.sh --verify-only  read-only, for teardown: exits 3 while
#                                      it is still a superuser on Render, 0 if
#                                      it isn't, anything else if it can't tell
#
# A role can't drop itself, and Render's app role can't drop a superuser. So
# the superuser does its part first, as itself and in one transaction: it
# gives anything it still owns to the app role (cutover already did; this
# catches anything since), drops its remaining privileges, and gives up its
# SUPERUSER attribute. Then the app role, which created it, drops the role.
# From then on [render] logs in as the app role, and preflight won't create
# the role again.
#
# Everything that could stop the drop is checked before anything changes:
# the app role's right to drop the role, objects in other databases, and
# other sessions logged in as it. Only the role pg-migrate manages is
# removed: a superuser given as RENDER_SUPERUSER_URL belongs to whoever set
# it up, so this leaves it.
set -euo pipefail
# shellcheck source=sandbox/env.sh
. "$(dirname "$0")/env.sh"
ensure_run_user "$@"
mkdir -p "$STATE_DIR" "$LOG_DIR" 2>/dev/null || true
require_env RENDER_DATABASE_URL
write_service_file

VERIFY_ONLY=0
for a in "$@"; do
  case "$a" in
    --verify-only) VERIFY_ONLY=1 ;;
    --confirm) ;;
    *) die "unknown option $a" ;;
  esac
done

if [ -n "${RENDER_SUPERUSER_URL:-}" ]; then
  say "the steps use $(render_superuser_role) from the Render superuser URL. pg-migrate didn't create it, so it leaves it: drop it yourself once nobody needs it"
  exit 0
fi
if ! render_superuser_configured; then
  say "this migration has no Render superuser"
  exit 0
fi

su_role="$MIGRATION_SUPER_USER"
app_role="$(render_app_role)"
su_lit="$(lit "$su_role")"
su_oid="(SELECT oid FROM pg_roles WHERE rolname = $su_lit)"
host="$(url_field "$RENDER_DATABASE_URL" host)"
is_super="$(psql_app -c "SELECT rolsuper FROM pg_roles WHERE rolname = $su_lit" 2> >(redact >&2))" \
  || die "cannot connect to Render as $app_role to check for $su_role"

if [ $VERIFY_ONLY = 1 ]; then
  case "$is_super" in
    t) say "$su_role is still a superuser on Render: run Remove Render superuser"; exit 3 ;;
    f) say "$su_role is on Render but isn't a superuser. Remove Render superuser drops it" ;;
    *) say "no $su_role on Render" ;;
  esac
  exit 0
fi

require_confirm "$@"
acquire_lock

removed() {
  clear_state render.superuser
  mark_state render.superuser_removed
  write_service_file
}

if [ -z "$is_super" ]; then
  if has_state render.superuser; then removed; fi
  say "no $su_role on Render: nothing to remove"
  exit 0
fi
[ "$su_role" != "$app_role" ] || die "$su_role is the role in the Render database URL; pg-migrate won't drop it"
if bucardo_running; then
  die "Bucardo is still running, as $su_role. Remove the superuser after cutover and Clean up Heroku"
fi
if has_state sync.started && ! has_state cleanup_source.done; then
  die "a sync was started and Clean up Heroku hasn't run. Remove the superuser after cutover and Clean up Heroku"
fi

support="ask Render support to run \`REASSIGN OWNED BY $(ident "$su_role") TO $(ident "$app_role"); DROP OWNED BY $(ident "$su_role"); DROP ROLE $(ident "$su_role");\` in the database at $host, then run this step again to record it"

# ----------------------------------------------- checks, before any change
# The app role drops the role once it's no longer a superuser. That takes
# CREATEROLE and, from Postgres 16, ADMIN OPTION on it, which its creator has.
can_drop="$(psql_app -c "
  SELECT r.rolcreaterole
         AND (current_setting('server_version_num')::int < 160000
              OR pg_has_role(current_user, $su_oid, 'MEMBER WITH ADMIN OPTION'))
  FROM pg_roles r WHERE r.rolname = current_user")"
[ "$can_drop" = t ] \
  || die "$app_role can't drop $su_role: it needs CREATEROLE and, on Postgres 16 and later, ADMIN OPTION on $su_role. Nothing was changed. To remove it, $support"

# DROP ROLE fails while the role owns objects or holds privileges in another
# database on the server; this step can only clear the current one.
elsewhere="$(psql_app -c "
  SELECT string_agg(DISTINCT coalesce(d.datname, s.dbid::text), ', ')
  FROM pg_shdepend s LEFT JOIN pg_database d ON d.oid = s.dbid
  WHERE s.refclassid = 'pg_authid'::regclass AND s.refobjid = $su_oid
    AND s.dbid NOT IN (0, (SELECT oid FROM pg_database WHERE datname = current_database()))")"
[ -z "$elsewhere" ] \
  || die "$su_role owns objects or has privileges in other databases on this server ($elsewhere). Nothing was changed. Hand them over there first, or $support"

# Bucardo is stopped, so nothing of pg-migrate's is logged in as it. Anything
# that is would lose its role mid-session.
sessions="$(psql_app -c "
  SELECT count(*) || ' ' || coalesce(string_agg(DISTINCT coalesce(nullif(application_name, ''), 'no application_name'), ', '), '')
  FROM pg_stat_activity WHERE usename = $su_lit")"
if [ "${sessions%% *}" != 0 ]; then
  die "${sessions%% *} session(s) are logged in to Render as $su_role (${sessions#* }). Nothing was changed. End them, then run this step again"
fi

# ------------------------------------------------------- as the superuser
if [ "$is_super" = t ]; then
  log "as $su_role: giving anything it still owns to $app_role, dropping its privileges, and giving up its superuser attribute"
  psql_super -c "BEGIN" -c "SET LOCAL lock_timeout = '60s'" \
    -c "REASSIGN OWNED BY CURRENT_USER TO $(ident "$app_role")" \
    -c "DROP OWNED BY CURRENT_USER" \
    -c "ALTER ROLE CURRENT_USER NOSUPERUSER" \
    -c "COMMIT" >/dev/null 2> >(redact >&2) \
    || die "$su_role couldn't give up its objects and superuser attribute (see above). Nothing was changed. Fix the error and retry, or $support"
else
  # Not a superuser: an earlier run got this far, or it never became one.
  # It can no longer give objects away, so it must own none. Then DROP OWNED
  # only revokes the privileges it still holds, and its default privileges
  # (ALTER DEFAULT PRIVILEGES), which REASSIGN OWNED never moves anyway.
  owned="$(psql_app -c "
    SELECT count(*) FROM pg_shdepend
    WHERE refclassid = 'pg_authid'::regclass AND refobjid = $su_oid AND deptype = 'o'
      AND classid <> 'pg_default_acl'::regclass
      AND dbid IN (0, (SELECT oid FROM pg_database WHERE datname = current_database()))")"
  [ "$owned" = 0 ] \
    || die "$su_role isn't a superuser any more and still owns $owned object(s) on Render, which it can't give away now. Nothing was changed. To remove it, $support"
  log "as $su_role: dropping the privileges it still holds"
  psql_super -c "DROP OWNED BY CURRENT_USER" >/dev/null 2> >(redact >&2) \
    || die "$su_role couldn't drop its privileges (see above). To remove it, $support"
fi

# -------------------------------------------------------- as the app role
log "as $app_role: dropping $su_role"
psql_app -c "DROP ROLE $(ident "$su_role")" >/dev/null 2> >(redact >&2) \
  || die "$app_role couldn't drop $su_role (see above). $su_role is no longer a superuser and owns nothing here. Fix the error and run this step again, or $support"
[ "$(psql_app -c "SELECT count(*) FROM pg_roles WHERE rolname = $su_lit")" = 0 ] \
  || die "$su_role is still on Render after DROP ROLE"
removed
say "removed $su_role from Render. Steps that still use Render log in as $app_role, which owns everything the migration created"
