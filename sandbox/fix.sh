#!/usr/bin/env bash
# Runs SQL a preflight warning offered, for the runbook's Run it for me.
#
#   fix.sh run --confirm --expect SHA
#
# Preflight saves each piece of SQL the app may run for people as
# $FIX_DIR/<sha256>.sql, with the database it's for in fixes.json
# (runnable_sql in preflight.sh). This runs the file whose hash is SHA, the
# hash of the SQL the web app showed, and nothing else: no SQL comes from the
# app. If the latest preflight didn't offer it, it stops. The file runs in one
# transaction, printing each statement and its result, so a statement that
# fails leaves nothing behind. Render's statements log in as [render], the
# role Load schema uses, so what they create belongs to the same role.
set -euo pipefail
# shellcheck source=sandbox/env.sh
. "$(dirname "$0")/env.sh"
ensure_run_user "$@"
ensure_dirs
require_env HEROKU_DATABASE_URL RENDER_DATABASE_URL

cmd="${1:-}"
[ $# -gt 0 ] && shift
EXPECT=""
CONFIRM=0
while [ $# -gt 0 ]; do
  case "$1" in
    --confirm) CONFIRM=1; shift ;;
    --expect) EXPECT="${2:-}"; shift 2 || die "--expect needs a hash" ;;
    *) die "unknown option $1" ;;
  esac
done
[ "$cmd" = run ] || die "usage: fix.sh run --confirm --expect SHA"
[ $CONFIRM = 1 ] || die "this changes a database; rerun with --confirm"
[[ "$EXPECT" =~ ^[0-9a-f]{64}$ ]] || die "--expect takes the sha256 hash of the SQL preflight showed"

acquire_lock
write_service_file
file="$FIX_DIR/$EXPECT.sql"
db="$(jq -r --arg s "$EXPECT" 'first(.[] | select(.sha == $s) | .db) // empty' "$FIX_DIR/fixes.json" 2>/dev/null || true)"
if [ ! -f "$file" ] || [ -z "$db" ]; then
  die "the latest preflight doesn't offer this SQL (sha256 $EXPECT): the databases changed since, or preflight ran again. Review the warnings preflight shows now"
fi
have="$(sha256sum "$file" | cut -d' ' -f1)"
[ "$have" = "$EXPECT" ] || die "the saved SQL's sha256 is $have, not $EXPECT: run preflight again"
case "$db" in
  render) svc="$DST_SERVICE" label=Render ;;
  heroku) svc="$SRC_SERVICE" label=Heroku ;;
  *) die "the saved SQL is for an unknown database ($db): run preflight again" ;;
esac

log "running the SQL preflight showed (sha256 $EXPECT) on $label, in one transaction"
run_sql "$svc" "$label" "$file" --single-transaction \
  || die "a statement failed on $label (see above), so none of the SQL took effect. If $label answered permission denied, the role the steps log in as can't run it: ask $([ "$db" = render ] && echo 'Render support' || echo "the owner") to run the SQL, then run preflight again"
# Done: running it again needs a preflight that offers it again.
rm -f "$file"
say "ran the SQL on $label. Run preflight again to check."
