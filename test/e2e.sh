#!/usr/bin/env bash
# End-to-end test of the /opt/migrate scripts against the local harness.
#
#   test/e2e.sh            build, run, tear down
#   KEEP=1 test/e2e.sh     leave the containers running afterwards
#
# Env: SOURCE_PG_MAJOR (Heroku, default 16), TARGET_PG_MAJOR (Render,
# default 17), MIGRATOR_USER (root|postgres), PG_IMAGE, BASE_IMAGE,
# E2E_SUPERUSER (yes|no, default no). Like the app, the test always gives the
# sandbox a Render superuser password (RENDER_SUPERUSER_PASSWORD and its SCRAM
# verifier). With E2E_SUPERUSER=yes the app role (migrator) gets no grant, as
# on Render: preflight creates migration_super_user with that password, the
# test runs the SQL preflight shows for Render support, every step then logs
# in as it, migrator can only read what they create, and cutover must give
# everything to migrator. With no, the app role can disable triggers and
# preflight must create nothing.
#
# Flow: preflight (blocked by missing grant, then by tables without a key
# Bucardo can use; PostGIS's spatial_ref_sys, which the app role can't put
# triggers on, left out, and the SQL it shows for its custom SRID run on
# Render) -> keys.sh insert-only -> keys.sh add -> preflight passes -> schema -> copy_data
# (Bucardo's triggers, one snapshot, pg_dump | pg_restore, then the sync)
# -> an old row of the insert-only table changes -> reset_target -> copy_data
# stopping when Heroku's user has no connections to spare, then copying
# fewer tables at once under a connection limit and failing on a table, then
# again, trying a table whose connection Heroku refused -> build_indexes
# (detached job) -> watchdog restart test -> Render outage while Bucardo
# starts, healed by start_sync, then by the watchdog -> writes during replication ->
# status with a locked table -> cutover -> verify -> cleanup_source -> verify -> keys.sh drop -> verify ->
# remove_superuser (drops migration_super_user with E2E_SUPERUSER=yes).
set -euo pipefail
cd "$(dirname "$0")"

export SOURCE_PG_MAJOR="${SOURCE_PG_MAJOR:-16}"
export TARGET_PG_MAJOR="${TARGET_PG_MAJOR:-17}"
export MIGRATOR_USER="${MIGRATOR_USER:-root}"
export E2E_SUPERUSER="${E2E_SUPERUSER:-no}"
# Test-only: the verifier is scram_verifier("super-pass") from app/pgmigrate/vault.py, with a fixed salt.
export RENDER_SUPERUSER_PASSWORD=super-pass
export RENDER_SUPERUSER_VERIFIER='SCRAM-SHA-256$4096:cGctbWlncmF0ZS1lMmUhIQ==$NXctgxqlgiC+pV052fwoX0mhF6Hb8ZG+10cXggLHFAk=:dZ5gSlkUob4dv205WR+MiAEDqhD/MF2m7VWkqdEXTNg='
if [ "$E2E_SUPERUSER" = yes ]; then
  export TARGET_GRANT_REPLICA_ROLE=no
  STEP_ROLE=migration_super_user
else
  export TARGET_GRANT_REPLICA_ROLE=yes
  STEP_ROLE=migrator
fi
COMPOSE=(docker compose -f docker-compose.yml)
START=$(date +%s)

step() { printf '\n\033[1m=== [%3ss] %s\033[0m\n' "$(( $(date +%s) - START ))" "$*"; }
fail() { printf '\n\033[31mFAIL: %s\033[0m\n' "$*" >&2; "${COMPOSE[@]}" logs --tail 50 migrator >&2 || true; exit 1; }
pass() { printf '  \033[32mok\033[0m %s\n' "$*"; }

# Commands in the migration container, as MIGRATOR_USER (like `render sandboxes exec`).
mig() { "${COMPOSE[@]}" exec -T migrator "$@"; }
# psql as the app role on the source. On the target: as the role the steps
# log in as (dst), as the app's role (app_dst), and as the admin, standing in
# for Render support (admin_dst). dst and app_dst differ with E2E_SUPERUSER.
src() { "${COMPOSE[@]}" exec -T -e PGPASSWORD='app:pass' source psql -X -q -v ON_ERROR_STOP=1 -At -h 127.0.0.1 -U app -d app "$@"; }
dst_as() { local user="$1" pass="$2"; shift 2; "${COMPOSE[@]}" exec -T -e PGPASSWORD="$pass" target psql -X -q -v ON_ERROR_STOP=1 -At -h 127.0.0.1 -U "$user" -d app "$@"; }
app_dst() { dst_as migrator migrator-pass "$@"; }
if [ "$E2E_SUPERUSER" = yes ]; then dst() { dst_as migration_super_user super-pass "$@"; }; else dst() { app_dst "$@"; }; fi
admin_dst() { "${COMPOSE[@]}" exec -T target psql -X -q -v ON_ERROR_STOP=1 -At -U postgres -d app "$@"; }
# The source's admin, standing in for Heroku: sets the app role's CONNECTION LIMIT.
admin_src() { "${COMPOSE[@]}" exec -T source psql -X -q -v ON_ERROR_STOP=1 -At -U postgres -d app "$@"; }
admin_nogrant() { "${COMPOSE[@]}" exec -T target-nogrant psql -X -q -v ON_ERROR_STOP=1 -At -U postgres -d app "$@"; }
super_role_q="SELECT coalesce(string_agg(rolsuper::text || ' ' || rolpassword, ','), 'none') FROM pg_authid WHERE rolname = 'migration_super_user'"
# The migrated tables: pg_tables rows that no extension owns. PostGIS's
# spatial_ref_sys (test/extensions) belongs to the superuser that created it.
migrated_tables_q="SELECT * FROM pg_tables t WHERE schemaname IN ('public','billing') AND NOT EXISTS (
  SELECT 1 FROM pg_depend d WHERE d.classid = 'pg_class'::regclass AND d.deptype = 'e'
    AND d.objid = format('%I.%I', t.schemaname, t.tablename)::regclass)"

cleanup() {
  rc=$?
  [ -n "${WRITER_PID:-}" ] && kill "$WRITER_PID" 2>/dev/null || true
  [ "${#LOCK_ORDER_PIDS[@]}" -gt 0 ] && kill "${LOCK_ORDER_PIDS[@]}" 2>/dev/null || true
  if [ "${KEEP:-0}" != 1 ]; then "${COMPOSE[@]}" down -v --remove-orphans >/dev/null 2>&1 || true; fi
  [ $rc -eq 0 ] && printf '\n\033[32mE2E PASSED in %ss\033[0m\n' "$(( $(date +%s) - START ))"
  exit $rc
}
trap cleanup EXIT

wait_phase() {
  # wait_phase <phase> <timeout_s>
  local want="$1" timeout="$2" waited=0 phase st bad=0
  while :; do
    st="$(mig /opt/migrate/status.sh --json)"
    phase="$(jq -r .phase <<<"$st")"
    [ "$phase" = "$want" ] && { pass "phase=$phase after ${waited}s"; return 0; }
    # Fail fast when Bucardo keeps failing instead of waiting out the timeout.
    if jq -e '.errors | any(startswith("last Bucardo run failed"))' >/dev/null <<<"$st"; then bad=$((bad + 1)); else bad=0; fi
    [ "$bad" -lt 10 ] || { jq -r '.errors[]' <<<"$st"; fail "Bucardo runs keep failing"; }
    [ "$waited" -ge "$timeout" ] && { mig /opt/migrate/status.sh || true; fail "phase still '$phase' after ${timeout}s (wanted $want)"; }
    sleep 3; waited=$((waited + 3))
  done
}

# A writer that keeps changing the source: inserts, updates (firing the app
# trigger), deletes (cascading) and sequence use.
WRITE_SQL="
INSERT INTO public.customers (email, external_ref, name)
  SELECT 'w' || n || '@example.com', 'cus_w' || n, 'Writer ' || n
  FROM (SELECT nextval('public.customers_id_seq') AS n) s;
INSERT INTO public.orders (customer_id, customer_ref, status)
  SELECT id, external_ref, 'new' FROM public.customers ORDER BY id DESC LIMIT 1;
INSERT INTO public.order_items (order_id, line_no, sku, qty)
  SELECT max(id), 1, 'SKU-7', 2 FROM public.orders;
UPDATE public.orders SET status = 'paid' WHERE id = (SELECT min(id) FROM public.orders WHERE status = 'new');
DELETE FROM public.orders WHERE id = (SELECT min(o.id) FROM public.orders o WHERE o.status = 'cancelled'
  AND NOT EXISTS (SELECT 1 FROM billing.invoices i WHERE i.order_id = o.id));
INSERT INTO public.events (kind, payload) VALUES ('purchase', '{\"w\": true}');
INSERT INTO public.page_views (path) VALUES ('/w/' || floor(random() * 1000)::int);
INSERT INTO billing.invoices (order_id, amount_cents) SELECT max(id), 4242 FROM public.orders;
UPDATE public.products SET price_cents = price_cents + 1 WHERE sku = 'SKU-' || (1 + floor(random() * 300))::int;
INSERT INTO public.customer_tags (customer_id, tag) SELECT max(id), 'writer' FROM public.customers ON CONFLICT DO NOTHING;
UPDATE public.customer_tags SET tag = tag || '+' WHERE (customer_id, tag) = (SELECT customer_id, tag FROM public.customer_tags WHERE tag = 'vip' LIMIT 1);
UPDATE public.settings SET value = value || '.' WHERE name = 'setting_' || (1 + floor(random() * 50))::int;
UPDATE public.audit_log SET message = message || ' (seen)' WHERE mig_id = (SELECT min(mig_id) FROM public.audit_log WHERE message LIKE 'seed%' AND message NOT LIKE '%(seen)');
"
start_writer() {
  ( while :; do src -c "$WRITE_SQL" >/dev/null 2>&1 || true; sleep 0.2; done ) &
  WRITER_PID=$!
}
stop_writer() { kill "$WRITER_PID" 2>/dev/null || true; wait "$WRITER_PID" 2>/dev/null || true; WRITER_PID=; }

# Writers that lock tables in the opposite order to Bucardo's validation:
# each updates public.settings (last in Bucardo's name order), holds it for
# half a second, then writes public.events (earlier). A validation that adds
# triggers to every table in one transaction deadlocks with them: it holds
# events while it waits for settings, and a writer holds settings while it
# waits for events. Each psql runs 10 rounds, so one still running when the
# writers stop ends within 5 seconds.
LOCK_ORDER_SQL="DO \$\$ BEGIN FOR i IN 1..10 LOOP
  UPDATE public.settings SET value = value WHERE name = 'setting_' || (1 + floor(random() * 50))::int;
  PERFORM pg_sleep(0.5);
  INSERT INTO public.events (kind) VALUES ('noise');
  COMMIT;
END LOOP; END \$\$;"
LOCK_ORDER_PIDS=()
start_lock_order_writers() {
  local _
  for _ in 1 2 3 4; do
    ( while :; do src -c "$LOCK_ORDER_SQL" >/dev/null 2>&1 || true; done ) &
    LOCK_ORDER_PIDS+=($!)
  done
}
stop_lock_order_writers() {
  kill "${LOCK_ORDER_PIDS[@]}" 2>/dev/null || true; wait "${LOCK_ORDER_PIDS[@]}" 2>/dev/null || true; LOCK_ORDER_PIDS=()
  sleep 6
}
src_deadlocks() { src -c "SELECT deadlocks FROM pg_stat_database WHERE datname = current_database()"; }

# ----------------------------------------------------------------- start
step "build image and start harness (source PG $SOURCE_PG_MAJOR, target PG $TARGET_PG_MAJOR, user $MIGRATOR_USER, superuser $E2E_SUPERUSER)"
"${COMPOSE[@]}" down -v --remove-orphans >/dev/null 2>&1 || true
# Built with plain BuildKit, which takes the CA bundle as a secret directly.
# Compose builds through bake, which won't read a file outside the project
# unless granted --allow=fs.read, and `compose up --build` can't grant it.
docker build --progress=plain -f ../image/Dockerfile -t pg-migrate:test \
  --secret "id=ca,src=${CA_BUNDLE:-/etc/ssl/certs/ca-certificates.crt}" \
  --build-arg "BASE_IMAGE=${BASE_IMAGE:-}" --build-arg "GIT_SHA=${GIT_SHA:-test}" .. 2>&1 | tail -n 15
"${COMPOSE[@]}" up -d --wait --quiet-pull 2>&1 | tail -n 5
mig id
mig bash -c 'cat /opt/migrate/image.env'

# ------------------------------------------------------------- preflight
step "preflight creates migration_super_user on a target without the grant, and asks only for Render support's step"
set +e
out="$(mig env RENDER_DATABASE_URL=postgresql://migrator:migrator-pass@target-nogrant:5432/app /opt/migrate/preflight.sh 2>&1)"; rc=$?
set -e
[ $rc -ne 0 ] || fail "preflight passed against target-nogrant"
grep -q 'BLOCKER: the Render role migrator cannot SET session_replication_role = replica .* so the migration runs as migration_super_user, whose password only this app has, but it isn.t a superuser yet' <<<"$out" \
  || { echo "$out"; fail "missing replica-role blocker"; }
grep -qF '`ALTER USER migration_super_user WITH SUPERUSER;`' <<<"$out" || { echo "$out"; fail "replica-role blocker lacks the SQL for Render support"; }
grep -q 'CREATE USER' <<<"$out" && { echo "$out"; fail "preflight still asks people to create the user"; }
grep -q 'INFO: *created the Render role migration_super_user' <<<"$out" || { echo "$out"; fail "preflight didn't say it created migration_super_user"; }
grep -qF -e "$RENDER_SUPERUSER_PASSWORD" -e "$RENDER_SUPERUSER_VERIFIER" <<<"$out" && fail "preflight output shows the superuser password or verifier"
# That SQL is for Render support: Run it for me mustn't offer it. (It may
# offer other SQL, such as the custom SRIDs'.)
mig jq -e --arg s 'ALTER USER migration_super_user WITH SUPERUSER;' 'type == "array" and all(.[]; .sql != $s)' \
  /var/lib/migrate/artifacts/fixes/fixes.json >/dev/null \
  || fail "preflight offers to run SQL only Render support can run: $(mig cat /var/lib/migrate/artifacts/fixes/fixes.json)"
# Created with the verifier, so the password never reached the server.
[ "$(admin_nogrant -c "$super_role_q")" = "false $RENDER_SUPERUSER_VERIFIER" ] || fail "migration_super_user on target-nogrant: $(admin_nogrant -c "$super_role_q")"
pass "blocked, with migration_super_user created and only the support step left: $(grep -m1 'session_replication_role' <<<"$out" | cut -c1-80)..."

if [ "$E2E_SUPERUSER" = yes ]; then
  step "preflight creates migration_super_user; Render support makes it a superuser with the SQL preflight shows"
  set +e; out="$(mig /opt/migrate/preflight.sh 2>&1)"; rc=$?; set -e
  [ $rc -ne 0 ] || fail "preflight passed before migration_super_user was a superuser"
  [ "$(admin_dst -c "$super_role_q")" = "false $RENDER_SUPERUSER_VERIFIER" ] || fail "migration_super_user on target: $(admin_dst -c "$super_role_q")"
  grant_sql="$(grep -o '`ALTER USER [^`]*`' <<<"$out" | tr -d '`')"
  [ "$grant_sql" = "ALTER USER migration_super_user WITH SUPERUSER;" ] || { echo "$out"; fail "unexpected SQL for Render support: $grant_sql"; }
  admin_dst -c "$grant_sql"
  pass "preflight created migration_super_user; ran \"$grant_sql\" as the admin"
fi

step "preflight blocks tables without a key Bucardo can use, and an extension Render lacks that a view uses"
src -c "CREATE VIEW public.heroku_only_v AS SELECT heroku_ext.pgm_heroku_only() AS v"
set +e
out="$(mig /opt/migrate/preflight.sh 2>&1)"; rc=$?
set -e
src -c "DROP VIEW public.heroku_only_v"
[ $rc -ne 0 ] || fail "preflight passed with audit_log lacking a primary key"
grep -q "BLOCKER: extension pgm_heroku_only isn't available on Render, and public,billing use it: view public.heroku_only_v\. " <<<"$out" \
  || { echo "$out"; fail "expected a blocker for pgm_heroku_only, naming the view that uses it"; }
grep -q "WARN: *extension pgm_heroku_only isn't available on Render\. USED by public,billing (view public.heroku_only_v): Load schema would fail without it" <<<"$out" \
  || { echo "$out"; fail "expected a USED warning for pgm_heroku_only"; }
pass "blocked on pgm_heroku_only, and warned it's USED by public.heroku_only_v"
blk="$(grep 'BLOCKER: tables without a primary key' <<<"$out")" || { echo "$out"; fail "missing no-PK blocker"; }
grep -q 'public.audit_log, public.settings\.' <<<"$blk" || { echo "$blk"; fail "blocker should name audit_log and settings"; }
grep -q 'customer_tags' <<<"$blk" && fail "customer_tags has a unique index Bucardo can use; it must not block"
grep -q 'INFO:.*public.customer_tags has no primary key; Bucardo will use its unique index public.customer_tags_uq (customer_id, tag)' <<<"$out" \
  || { echo "$out"; fail "expected customer_tags to be keyed by its unique index"; }
grep -q 'WARN:.*public.settings: Bucardo would use its unique index public.settings_name_idx, but some rows have NULL in (name)' <<<"$out" \
  || { echo "$out"; fail "expected the NULL-key warning for settings"; }
# The seed database is about 23 MB and the keys need under 100 kB: less than
# KEYS_DISK_WARN_PERCENT's default 5%, so INFO, not WARN.
grep -q 'INFO:.*adding the replication keys needs up to about [0-9.]* [kMG]B of free disk on Heroku (public.audit_log [0-9.]* [kMG]B, public.settings [0-9.]* [kMG]B), less than KEYS_DISK_WARN_PERCENT (5%) of the database' <<<"$out" \
  || { echo "$out"; fail "expected the free disk estimate for the replication keys as INFO"; }
pass "blocked on public.audit_log and public.settings; customer_tags keyed by its unique index"
grep -q 'migrator-pass\|super-pass\|app:pass\|app%3Apass' <<<"$out" && fail "preflight output leaked a password"
pass "no secrets in output"
blocked_out="$out"
plan="$(mig cat /var/lib/migrate/artifacts/keys/plan.json)"
[ "$(jq -r '[.tables[].table] | join(",")' <<<"$plan")" = "public.audit_log,public.settings" ] || fail "plan.json tables"
sha="$(jq -r .add_sha <<<"$plan")"
jq -e '.disk_needed != null and all(.tables[]; .disk_needed != null)' <<<"$plan" >/dev/null || fail "plan.json has no disk estimate"
[ "$sha" = "$(mig sha256sum /var/lib/migrate/artifacts/keys/add_keys.sql | cut -d' ' -f1)" ] || fail "add_sha does not match add_keys.sql"
pass "plan.json and add_keys.sql written"
jq -e '.disk_warn == false and .database_size != null' <<<"$plan" >/dev/null || fail "plan.json should say the disk needed is under the threshold"
out="$(mig env KEYS_DISK_WARN_PERCENT=0 /opt/migrate/keys.sh plan 2>&1)" || { echo "$out"; fail "keys.sh plan failed with KEYS_DISK_WARN_PERCENT=0"; }
grep -q "^WARN: adding the replication keys needs up to about .*, plus room for the WAL it writes. The database is [0-9.]* [kMG]B: check that the Heroku plan's storage limit (heroku pg:info) leaves room for both$" <<<"$out" \
  || { echo "$out"; fail "expected the free disk warning with KEYS_DISK_WARN_PERCENT=0"; }
[ "$(mig jq -r .disk_warn /var/lib/migrate/artifacts/keys/plan.json)" = true ] || fail "plan.json should warn with KEYS_DISK_WARN_PERCENT=0"
[ "$(mig jq -r .add_sha /var/lib/migrate/artifacts/keys/plan.json)" = "$sha" ] || fail "the threshold changed the SQL's hash"
set +e
out="$(mig env KEYS_DISK_WARN_PERCENT=5% /opt/migrate/keys.sh plan 2>&1)"; rc=$?
set -e
[ $rc -ne 0 ] && grep -q "KEYS_DISK_WARN_PERCENT must be a percentage like 5 or 2.5" <<<"$out" || { echo "$out"; fail "keys.sh accepted KEYS_DISK_WARN_PERCENT=5%"; }
pass "KEYS_DISK_WARN_PERCENT=0 turns the free disk estimate into a warning; 5% is refused"

step "keys.sh insert-only: a table the app only inserts into gets its key without the backfill"
# page_views: no key, and only inserts. settings gets one update, so Heroku's
# statistics rule it out.
src -c "CREATE TABLE public.page_views (at timestamptz NOT NULL DEFAULT now(), path text NOT NULL)"
src -c "INSERT INTO public.page_views (path) SELECT '/p/' || g FROM generate_series(1, 200) g"
src -c "UPDATE public.settings SET value = value WHERE name = 'setting_1'"
# A session's counts reach pg_stat_all_tables when it ends, a moment later.
for _ in $(seq 1 20); do
  [ "$(src -c "SELECT n_tup_upd FROM pg_stat_all_tables WHERE relid = 'public.settings'::regclass")" -gt 0 ] && break
  sleep 0.5
done
set +e
out="$(mig /opt/migrate/keys.sh insert-only public.nope 2>&1)"; rc=$?
out2="$(mig /opt/migrate/keys.sh insert-only public.customer_tags 2>&1)"; rc2=$?
set -e
[ $rc -ne 0 ] && grep -q 'Heroku has no table public.nope' <<<"$out" || { echo "$out"; fail "keys.sh insert-only took a table Heroku doesn't have"; }
[ $rc2 -ne 0 ] && grep -q "public.customer_tags doesn't need a replication key" <<<"$out2" \
  || { echo "$out2"; fail "keys.sh insert-only took a table that has a key"; }
out="$(mig /opt/migrate/keys.sh insert-only public.page_views settings 2>&1)" || { echo "$out"; fail "keys.sh insert-only failed"; }
grep -q "^INFO: public.page_views: insert-only: its SQL adds the key without the backfill. Heroku has counted [0-9]* insert(s) and no updates or deletes on it since" <<<"$out" \
  || { echo "$out"; fail "expected page_views to be insert-only"; }
grep -q "^WARN: public.settings: chosen insert-only, but Heroku has counted [1-9][0-9]* update(s) and 0 delete(s) on it since .*, so its SQL fills the key on every row like the others$" <<<"$out" \
  || { echo "$out"; fail "expected settings, which had an update, to get the backfill anyway"; }
plan="$(mig cat /var/lib/migrate/artifacts/keys/plan.json)"
[ "$(jq -r '[.tables[] | "\(.table)=\(.mode)"] | join(" ")' <<<"$plan")" = "public.audit_log=backfill public.page_views=insert-only public.settings=backfill" ] \
  || fail "modes in plan.json: $(jq -c '[.tables[] | {table, mode}]' <<<"$plan")"
[ "$(mig cat /var/lib/migrate/artifacts/keys/insert_only.txt | paste -sd' ' -)" = "public.page_views public.settings" ] || fail "insert_only.txt"
add_sql="$(mig cat /var/lib/migrate/artifacts/keys/add_keys.sql)"
grep -qF "'public.page_views', 'mig_id'" <<<"$add_sql" && fail "page_views's SQL has the backfill"
grep -qxF 'CREATE UNIQUE INDEX CONCURRENTLY IF NOT EXISTS page_views_mig_id_key ON public.page_views (mig_id);' <<<"$add_sql" \
  || fail "page_views's SQL has no unique index"
grep -qF "'public.settings', 'mig_id'" <<<"$add_sql" || fail "settings's SQL has no backfill"
sha="$(jq -r .add_sha <<<"$plan")"
[ "$sha" = "$(mig sha256sum /var/lib/migrate/artifacts/keys/add_keys.sql | cut -d' ' -f1)" ] || fail "add_sha does not match add_keys.sql"
pass "page_views insert-only; settings, which had an update, gets the backfill anyway"

step "PostGIS's spatial_ref_sys: left out of the migration; preflight offers SQL for its custom SRID"
# The stand-in (test/extensions) lives in public, and the platform's superuser
# owns it: the app role can't put Bucardo's triggers on it.
[ "$(src -c "SELECT has_table_privilege('public.spatial_ref_sys', 'TRIGGER')")" = f ] || fail "the app role can put triggers on spatial_ref_sys"
grep -q 'cannot create triggers' <<<"$blocked_out" && { echo "$blocked_out"; fail "preflight blocks on a table an extension owns"; }
grep -q 'INFO: *not replicated, because an extension owns them and Load schema.s CREATE EXTENSION creates them on Render: public.spatial_ref_sys (postgis)$' <<<"$blocked_out" \
  || { echo "$blocked_out"; fail "expected preflight to say spatial_ref_sys isn't replicated"; }
grep -q "WARN: *Heroku's public.spatial_ref_sys has 1 custom SRID(s) that didn't come with PostGIS, and Render lacks them: 910001\. " <<<"$blocked_out" \
  || { echo "$blocked_out"; fail "expected a warning about custom SRID 910001"; }
srid_sql="$(grep -o "WARN: *Heroku's public.spatial_ref_sys .*" <<<"$blocked_out" | grep -o '`[^`]*`' | tr -d '`')"
[[ "$srid_sql" == 'CREATE SCHEMA IF NOT EXISTS "public"; CREATE EXTENSION IF NOT EXISTS "postgis" WITH SCHEMA "public"; INSERT INTO public.spatial_ref_sys '* ]] \
  || fail "unexpected SQL for the custom SRID: $srid_sql"
# Who can run it: the steps' superuser if they log in as one (Run it for me),
# else Render support. The database's own user can't write to the table.
if [ "$E2E_SUPERUSER" = yes ]; then
  srid_who='` Run it for me runs it as migration_super_user, a superuser. Run as the Render database'"'"'s own user, it may fail with permission denied for table spatial_ref_sys.'
else
  srid_who='` If Render answers permission denied for table spatial_ref_sys, ask Render support to run it.'
fi
grep "WARN: *Heroku's public.spatial_ref_sys" <<<"$blocked_out" | grep -qF -- "$srid_who" \
  || { echo "$blocked_out"; fail "the custom SRID warning doesn't say who can run its SQL (E2E_SUPERUSER=$E2E_SUPERUSER)"; }
# The app role may create the stand-in (it's trusted), but what its script
# creates belongs to the bootstrap superuser, so the INSERT is refused, all of
# it rolls back, and the warning says to ask Render support. admin_dst stands
# in for Render support.
# (On a PG 14 target the grant makes migrator a superuser; see target/01_setup.sh.)
if [ "$(admin_dst -c "SELECT rolsuper FROM pg_roles WHERE rolname = 'migrator'")" = f ]; then
  set +e; err="$(app_dst -c "$srid_sql" 2>&1)"; set -e
  grep -q 'permission denied for table spatial_ref_sys' <<<"$err" || fail "the app role's attempt at the custom SRID SQL: $err"
  [ "$(admin_dst -c "SELECT count(*) FROM pg_extension WHERE extname = 'postgis'")" = 0 ] || fail "the refused SQL left PostGIS on Render"
fi
# Run it for me: preflight saved that SQL for fix.sh under its hash, and
# nothing only Render support can run. fix.sh runs it as [render] in one
# transaction: as a superuser it adds the SRID; as migrator it's refused like
# above and leaves nothing behind.
fixes="$(mig cat /var/lib/migrate/artifacts/fixes/fixes.json)"
srid_sha="$(printf '%s' "$srid_sql" | sha256sum | cut -d' ' -f1)"
[ "$(jq -r --arg s "$srid_sha" '.[] | select(.sha == $s) | .db + " " + .sql' <<<"$fixes")" = "render $srid_sql" ] \
  || { echo "$fixes"; fail "preflight didn't save the custom SRID SQL for Run it for me"; }
set +e
out="$(mig /opt/migrate/fix.sh run --expect "$srid_sha" 2>&1)"; rc=$?
out2="$(mig /opt/migrate/fix.sh run --confirm --expect "$(printf 'f%.0s' $(seq 64))" 2>&1)"; rc2=$?
set -e
[ $rc -ne 0 ] || fail "fix.sh ran without --confirm"
[ $rc2 -ne 0 ] && grep -q "the latest preflight doesn't offer this SQL" <<<"$out2" || { echo "$out2"; fail "fix.sh ran SQL preflight didn't offer"; }
# A saved file whose content no longer has its hash isn't run either. (Before
# the run that succeeds: fix.sh removes the file once its SQL has run.)
fixf="/var/lib/migrate/artifacts/fixes/$srid_sha.sql"
mig bash -c "cp -p '$fixf' '$fixf.orig' && printf ' SELECT 1;' >>'$fixf'"
set +e; out4="$(mig /opt/migrate/fix.sh run --confirm --expect "$srid_sha" 2>&1)"; rc4=$?; set -e
mig bash -c "mv '$fixf.orig' '$fixf'"
[ $rc4 -ne 0 ] && grep -q "the saved SQL's sha256 is [0-9a-f]*, not $srid_sha" <<<"$out4" || { echo "$out4"; fail "fix.sh ran a saved file whose hash changed"; }
set +e; out3="$(mig /opt/migrate/fix.sh run --confirm --expect "$srid_sha" 2>&1)"; rc3=$?; set -e
if [ "$(dst -c "SELECT rolsuper FROM pg_roles WHERE rolname = current_user")" = t ]; then
  [ $rc3 = 0 ] && grep -q '^INSERT 0 1' <<<"$out3" && grep -q '=== Render: done' <<<"$out3" \
    || { echo "$out3"; fail "fix.sh as $STEP_ROLE, a superuser, didn't add the SRID"; }
  [ "$(dst -c "SELECT count(*) FROM public.spatial_ref_sys WHERE srid = 910001")" = 1 ] || fail "fix.sh succeeded without adding SRID 910001"
  set +e; out3="$(mig /opt/migrate/fix.sh run --confirm --expect "$srid_sha" 2>&1)"; rc3=$?; set -e
  [ $rc3 -ne 0 ] && grep -q "the latest preflight doesn't offer this SQL" <<<"$out3" || { echo "$out3"; fail "fix.sh ran the same SQL twice without a preflight in between"; }
  pass "fix.sh ran the SQL preflight saved, as $STEP_ROLE, and only once"
else
  [ $rc3 -ne 0 ] && grep -q 'permission denied for table spatial_ref_sys' <<<"$out3" && grep -q 'ask Render support to run the SQL' <<<"$out3" \
    || { echo "$out3"; fail "fix.sh as $STEP_ROLE: expected permission denied and the Render support hint"; }
  [ "$(admin_dst -c "SELECT count(*) FROM pg_extension WHERE extname = 'postgis'")" = 0 ] || fail "the failed fix.sh left PostGIS on Render"
  pass "fix.sh as $STEP_ROLE was refused, kept nothing, and said to ask Render support"
fi
grep -q 'migrator-pass\|super-pass\|app:pass\|app%3Apass' <<<"$out$out2$out3$out4" && fail "fix.sh output leaked a password"
admin_dst -c "$srid_sql" >/dev/null
admin_dst -c "$srid_sql" >/dev/null || fail "the custom SRID SQL can't run twice"
[ "$(admin_dst -c "SELECT auth_name || ' ' || srtext FROM public.spatial_ref_sys WHERE srid = 910001")" = "pgm LOCAL_CS[\"pg-migrate's test grid\"]" ] \
  || fail "the custom SRID on Render: $(admin_dst -c "SELECT * FROM public.spatial_ref_sys WHERE srid = 910001")"
pass "no trigger blocker; ran the SQL preflight showed, which added SRID 910001 on Render"

step "keys.sh add puts a replication key on each, without locking the tables"
set +e
mig /opt/migrate/keys.sh add >/dev/null 2>&1; rc=$?
mig /opt/migrate/keys.sh add --confirm --expect "$(printf '0%.0s' $(seq 64))" >"${TMPDIR:-/tmp}/pgm-keys.txt" 2>&1; rc2=$?
set -e
[ $rc -ne 0 ] || fail "keys.sh add ran without --confirm"
[ $rc2 -ne 0 ] && grep -q 'differs from the SQL the runbook showed' "${TMPDIR:-/tmp}/pgm-keys.txt" || fail "keys.sh add ran SQL with another hash"
[ "$(src -c "SELECT count(*) FROM pg_attribute WHERE attrelid = 'public.audit_log'::regclass AND attname = 'mig_id'")" = 0 ] \
  || fail "a refused keys.sh add changed the table"
mig /opt/migrate/keys.sh add --confirm --expect "$sha" 2>&1 | tee "${TMPDIR:-/tmp}/pgm-keys.txt" | grep -E '^(=== |CREATE UNIQUE INDEX|psql:.*NOTICE)' || true
for want in 'CREATE UNIQUE INDEX CONCURRENTLY IF NOT EXISTS audit_log_mig_id_key ON public.audit_log (mig_id);' \
            "CALL pg_temp.pgm_fill_pages('public.audit_log', 'mig_id', 'public.audit_log_mig_id_seq', 0, " \
            'VACUUM public.audit_log' \
            "NOTICE:  public.audit_log: 500 row(s) filled" "NOTICE:  public.settings: 51 row(s) filled" \
            "NOTICE:  public.audit_log: 0 row(s) the app updated during the backfill, now filled too" \
            '=== Heroku: done' 'replication keys added to: public.audit_log, public.page_views, public.settings'; do
  grep -qF "$want" "${TMPDIR:-/tmp}/pgm-keys.txt" || fail "keys.sh add output lacks: $want"
done
for t in audit_log settings; do
  [ "$(src -c "SELECT count(*) - count(mig_id), count(*) - count(DISTINCT mig_id) FROM public.$t")" = "0|0" ] \
    || fail "$t.mig_id is not filled and unique"
  [ "$(src -c "SELECT indisvalid FROM pg_index WHERE indexrelid = 'public.${t}_mig_id_key'::regclass")" = t ] \
    || fail "${t}_mig_id_key is not valid"
done
src -c "INSERT INTO public.audit_log (message) VALUES ('after keys')"
[ "$(src -c "SELECT mig_id IS NOT NULL FROM public.audit_log WHERE message = 'after keys'")" = t ] || fail "new rows get no mig_id"
pass "mig_id filled, unique, indexed; new rows get one from the default"
grep -q 'public.page_views: .*row(s)' "${TMPDIR:-/tmp}/pgm-keys.txt" && fail "keys.sh add filled page_views, which is insert-only"
[ "$(src -c "SELECT count(*) - count(mig_id) FROM public.page_views")" = 200 ] || fail "page_views's old rows got a mig_id"
[ "$(src -c "SELECT indisvalid FROM pg_index WHERE indexrelid = 'public.page_views_mig_id_key'::regclass")" = t ] \
  || fail "page_views_mig_id_key is not valid"
[ "$(src -c "SELECT col_description('public.page_views'::regclass, attnum) LIKE 'pg-migrate replication key, insert-only:%' FROM pg_attribute WHERE attrelid = 'public.page_views'::regclass AND attname = 'mig_id'")" = t ] \
  || fail "page_views.mig_id isn't marked insert-only"
src -c "INSERT INTO public.page_views (path) VALUES ('/after-keys')"
[ "$(src -c "SELECT mig_id IS NOT NULL FROM public.page_views WHERE path = '/after-keys'")" = t ] || fail "new page_views rows get no mig_id"
pass "page_views: no backfill, old rows keep NULL, new rows get a mig_id"
mig /opt/migrate/keys.sh add --confirm 2>&1 | grep -q 'no table needs a replication key' || fail "keys.sh add is not idempotent"
pass "rerun is a no-op"

# An index a failed CREATE INDEX CONCURRENTLY left invalid on Heroku, as a
# schema migration can. pg_dump leaves it out, so Render never gets it: the
# index checks in Build indexes and Cut over must ignore it.
if src -c "CREATE UNIQUE INDEX CONCURRENTLY orders_status_uq ON public.orders (status)" 2>/dev/null; then
  fail "a unique index on orders.status should fail to build on Heroku"
fi
[ "$(src -c "SELECT indisvalid FROM pg_index WHERE indexrelid = 'public.orders_status_uq'::regclass")" = f ] \
  || fail "public.orders_status_uq is not invalid on Heroku"

step "preflight passes"
out="$(mig /opt/migrate/preflight.sh 2>&1)" || { echo "$out"; fail "preflight should pass"; }
grep -q 'INFO:.*public.audit_log has no primary key; Bucardo will use the replication key pg-migrate added, public.audit_log_mig_id_key (mig_id)' <<<"$out" \
  || { echo "$out"; fail "expected audit_log to be keyed by mig_id"; }
grep -q 'INFO:.*public.page_views has no primary key; Bucardo will use the replication key pg-migrate added, public.page_views_mig_id_key (mig_id), added insert-only' <<<"$out" \
  || { echo "$out"; fail "expected page_views to be keyed by its insert-only mig_id"; }
grep -q "WARN: *invalid index(es) on Heroku, left by a failed CREATE INDEX CONCURRENTLY or REINDEX CONCURRENTLY: public.orders_status_uq\. " <<<"$out" \
  || { echo "$out"; fail "expected a warning about the invalid index on Heroku"; }
for w in "password" "heroku_ext" "materialized views"; do
  grep -q "WARN:.*$w" <<<"$out" || { echo "$out"; fail "expected a warning mentioning '$w'"; }
done
pass "passed with expected warnings (colon in password, heroku_ext, materialized views)"
grep -q "WARN: *extension pgm_heroku_only isn't available on Render\. NOT USED by anything in public,billing: Load schema skips it\." <<<"$out" \
  || { echo "$out"; fail "expected a NOT USED warning that Load schema skips pgm_heroku_only"; }
grep -q "USED by public,billing (" <<<"$out" && { echo "$out"; fail "a USED warning remains after the view was dropped"; }
grep -q 'INFO: *Load schema installs these extensions on Render: .*\bseg, .*pgm_needs_seg' <<<"$out" \
  || { echo "$out"; fail "expected Load schema to install seg before pgm_needs_seg"; }
grep -q 'INFO: *Load schema installs these extensions on Render: .*pgm_heroku_only' <<<"$out" \
  && { echo "$out"; fail "preflight says Load schema installs pgm_heroku_only"; }
pass "warns that Load schema skips pgm_heroku_only, which nothing uses; seg comes before pgm_needs_seg"
grep -q 'WARN:.*custom SRID' <<<"$out" && { echo "$out"; fail "preflight still warns about the custom SRID"; }
grep -q "INFO: *Render has the custom SRIDs in Heroku's public.spatial_ref_sys: 910001$" <<<"$out" \
  || { echo "$out"; fail "expected preflight to find the custom SRID on Render"; }
pass "no custom SRID warning once Render has it"
# pg_dump of the target's major, or the source's when the target is older.
want_dump=$(( TARGET_PG_MAJOR > SOURCE_PG_MAJOR ? TARGET_PG_MAJOR : SOURCE_PG_MAJOR ))
grep -q "INFO:    schema.sh and copy_data.sh will use pg_dump and pg_restore $want_dump\$" <<<"$out" || { echo "$out"; fail "expected pg_dump $want_dump"; }
pass "picked pg_dump $want_dump"
# The seed is small: no table is larger than the smallest automatic chunk.
grep -qE 'INFO: +Copy data with COPY_JOBS=4: [0-9]+ table\(s\), .*; the largest, public\.[a-z_]+, is .*\. No table is larger than a chunk \(1024 MB, COPY_CHUNK_MB=auto\), so none is split; 4 job\(s\) copy [0-9]+ item\(s\), largest first$' <<<"$out" \
  || { echo "$out"; fail "expected preflight to show Copy data's plan"; }
pass "preflight shows the copy plan: $(grep -o 'Copy data with COPY_JOBS=.*' <<<"$out")"
mig cat /var/lib/migrate/artifacts/preflight.json | jq -e '.status == "pass"' >/dev/null || fail "preflight.json status"
if [ "$E2E_SUPERUSER" = yes ]; then
  grep -q 'INFO:.*steps log in to Render as migration_super_user.*cutover gives everything they create to migrator' <<<"$out" \
    || { echo "$out"; fail "expected the steps to log in as migration_super_user"; }
  pass "the steps log in as migration_super_user"
else
  [ "$(admin_dst -c "$super_role_q")" = none ] || fail "preflight created migration_super_user though migrator can disable triggers"
  pass "migrator can disable triggers; no migration_super_user created"
fi

# ---------------------------------------------------------------- schema
step "schema.sh loads the schema without deferred indexes"
mig /opt/migrate/schema.sh 2>&1 | tee "${TMPDIR:-/tmp}/pgm-schema.txt"
grep -q "with pg_dump $want_dump\$" "${TMPDIR:-/tmp}/pgm-schema.txt" || fail "schema.sh did not dump with pg_dump $want_dump"
n_def="$(mig cat /var/lib/migrate/artifacts/schema/indexes.sql | grep -c '^CREATE')"
[ "$n_def" -ge 10 ] || fail "expected >= 10 deferred indexes, got $n_def"
kept="$(mig cat /var/lib/migrate/artifacts/schema/indexes_kept.txt)"
for i in public.customers_external_ref_idx public.audit_log_mig_id_key public.customer_tags_uq public.page_views_mig_id_key public.settings_mig_id_key; do
  grep -qx "$i" <<<"$kept" || fail "$i not kept in the schema"
  [ "$(dst -c "SELECT count(*) FROM pg_indexes WHERE schemaname || '.' || indexname = '$i'")" = 1 ] || fail "kept index $i missing on target"
done
[ "$(dst -c "SELECT pg_get_expr(d.adbin, d.adrelid) FROM pg_attrdef d JOIN pg_attribute a ON a.attrelid = d.adrelid AND a.attnum = d.adnum WHERE d.adrelid = 'public.audit_log'::regclass AND a.attname = 'mig_id'")" = "nextval('audit_log_mig_id_seq'::regclass)" ] \
  || fail "mig_id's default did not reach the target"
set +e; mig /opt/migrate/keys.sh add --confirm >/dev/null 2>&1; rc=$?; set -e
[ $rc -ne 0 ] || fail "keys.sh add ran after the schema was loaded"
[ "$(dst -c "SELECT count(*) FROM pg_indexes WHERE indexname = 'orders_customer_id_idx'")" = 0 ] || fail "deferred index exists on target"
[ "$(dst -c "SELECT count(*) FROM pg_extension WHERE extname IN ('pgcrypto','citext','pg_trgm','seg','pgm_needs_seg')")" = 5 ] || fail "extensions missing"
[ "$(dst -c "SELECT count(*) FROM pg_namespace WHERE nspname = 'heroku_ext'")" = 1 ] || fail "heroku_ext schema missing"
pass "$n_def indexes deferred; FK and Bucardo key indexes kept; extensions present"
grep -q "WARN extension pgm_heroku_only isn't available on Render\. NOT USED by anything in public,billing: skipped it" \
  "${TMPDIR:-/tmp}/pgm-schema.txt" || fail "schema.sh did not warn that it skipped pgm_heroku_only"
mig grep -q "^-- skipped: pgm_heroku_only isn't available on Render, and nothing in public,billing uses it" \
  /var/lib/migrate/artifacts/schema/extensions.sql || fail "extensions.sql doesn't note pgm_heroku_only"
[ "$(dst -c "SELECT count(*) FROM pg_extension WHERE extname = 'pgm_heroku_only'")" = 0 ] || fail "pgm_heroku_only exists on Render"
pass "skipped pgm_heroku_only with a warning; created seg, then pgm_needs_seg, which requires it"
owners="$(dst -c "SELECT string_agg(DISTINCT tableowner, ',') FROM ($migrated_tables_q) t")"
[ "$owners" = "$STEP_ROLE" ] || fail "tables belong to $owners after schema.sh, not $STEP_ROLE"
pass "tables belong to $STEP_ROLE, the role the steps log in as"
mig /opt/migrate/schema.sh >/dev/null 2>&1 || fail "schema.sh is not idempotent"
pass "rerun is a no-op"
if [ "$E2E_SUPERUSER" = yes ]; then
  step "migrator, the app role, can read what schema.sh loaded but not change it"
  grep -q 'migrator can now read the migrated tables (read-only)' "${TMPDIR:-/tmp}/pgm-schema.txt" \
    || fail "schema.sh did not report giving migrator read access"
  # Every table, view and materialized view (unpopulated until cutover, so
  # checked by privilege) and every sequence: SELECT, and nothing that writes.
  q="SELECT count(*) FILTER (WHERE NOT has_table_privilege('migrator', c.oid, 'SELECT')) || ' ' ||
            count(*) FILTER (WHERE has_table_privilege('migrator', c.oid, 'INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER'))
     FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
     WHERE n.nspname IN ('public','billing','heroku_ext') AND c.relkind IN ('r','p','v','m','f')"
  [ "$(admin_dst -c "$q")" = "0 0" ] || fail "migrator's table privileges (missing SELECT, has writes): $(admin_dst -c "$q")"
  q="SELECT count(*) FILTER (WHERE NOT has_sequence_privilege('migrator', c.oid, 'SELECT')) || ' ' ||
            count(*) FILTER (WHERE has_sequence_privilege('migrator', c.oid, 'USAGE,UPDATE'))
     FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
     WHERE n.nspname IN ('public','billing','heroku_ext') AND c.relkind = 'S'"
  [ "$(admin_dst -c "$q")" = "0 0" ] || fail "migrator's sequence privileges (missing SELECT, has USAGE or UPDATE): $(admin_dst -c "$q")"
  q="SELECT bool_and(has_schema_privilege('migrator', nspname, 'USAGE')) || ' ' || bool_or(has_schema_privilege('migrator', nspname, 'CREATE'))
     FROM pg_namespace WHERE nspname IN ('billing','heroku_ext')"
  [ "$(admin_dst -c "$q")" = "true false" ] || fail "migrator's schema privileges (USAGE, CREATE): $(admin_dst -c "$q")"
  for rel in public.orders billing.invoices public.order_tokens billing.invoice_number_seq; do
    app_dst -c "SELECT count(*) FROM $rel" >/dev/null || fail "migrator can't read $rel before cutover"
  done
  for sql in "INSERT INTO public.products (sku, title, price_cents) VALUES ('SKU-RO', 'read-only', 1)" \
             "DELETE FROM billing.invoices" "SELECT nextval('billing.invoice_number_seq')" \
             "CREATE TABLE billing.probe (id int)"; do
    if app_dst -c "$sql" >/dev/null 2>&1; then fail "migrator could run this before cutover: $sql"; fi
  done
  pass "SELECT on every table, view and sequence; no writes, nextval or DDL"
fi

# ---------------------------------------------------------- first sync run
step "copy_data.sh with writes running, some locking tables in the opposite order to Bucardo, tables over 1 MB in chunks; wait for the copy"
start_writer
start_lock_order_writers
sleep 2
deadlocks_before="$(src_deadlocks)"
# Chunks of 1 MB: the seed's larger tables (orders, order_items, events) are
# copied in ranges of their blocks while the writers insert into them.
mig env COPY_CHUNK_MB=1 /opt/migrate/copy_data.sh --jobs 3
stop_lock_order_writers
[ "$(src_deadlocks)" = "$deadlocks_before" ] || fail "$(( $(src_deadlocks) - deadlocks_before )) deadlock(s) on the source during copy_data"
mig grep -q 'Bucardo adds its triggers on Heroku one table at a time' /var/lib/migrate/logs/migrate.log || fail "copy_data didn't have Bucardo validate one table at a time"
[ "$(mig psql -X -At -h /var/run/postgresql -U postgres -d bucardo -c "
  SELECT s.herd || ' ' || (SELECT count(*) FROM bucardo.herd WHERE name = 'migrate_test_stage')
  FROM bucardo.sync s WHERE s.name = 'migrate_test'")" = "migrate_test 0" ] || fail "sync isn't on its full relgroup, or the stage relgroup is left over"
pass "Bucardo validated one table at a time: no deadlock with writers that lock tables in the other order"
# The order that loses no write: Bucardo's triggers, then the snapshot every
# pg_dump reads from, then the copy, then Bucardo, which replays the rest.
order="$(mig grep -o -e 'Bucardo is configured' -e 'snapshot [0-9A-Fa-f-]* exported on Heroku' -e 'copied [0-9]* table(s) in' \
  -e 'Bucardo is running sync' /var/lib/migrate/logs/migrate.log \
  | sed -E 's/^snapshot [0-9A-Fa-f-]+ /snapshot /; s/^copied [0-9]+ .*/copied/' | uniq | paste -sd'|' -)"
[ "$order" = "Bucardo is configured|snapshot exported on Heroku|copied|Bucardo is running sync" ] || fail "copy_data's steps ran in this order: $order"
mig grep -q 'copied public.orders in' /var/lib/migrate/logs/migrate.log || fail "copy_data didn't copy public.orders"
[ "$(mig psql -X -At -h /var/run/postgresql -U postgres -d bucardo -c "SELECT onetimecopy FROM bucardo.sync WHERE name = 'migrate_test'")" = 0 ] \
  || fail "the sync has onetimecopy on: Bucardo would copy the data itself"
pass "triggers, then one snapshot, then the copy of each table, then Bucardo with onetimecopy=0"
# The tables copied in chunks, each chunk a range of blocks read from the
# snapshot, the last with no end; the small tables with pg_dump | pg_restore.
copy_log="$(mig cat /var/lib/migrate/logs/migrate.log)"
grep -qE 'copy plan: [0-9]+ table\(s\), .*; the largest, [a-z_.]+, is .*\. [0-9]+ table\(s\) larger than a chunk \(1024 kB, COPY_CHUNK_MB=1\) are split into [0-9]+ chunks; 3 job\(s\) copy [0-9]+ item\(s\), largest first' <<<"$copy_log" \
  || { grep 'copy plan' <<<"$copy_log"; fail "copy_data didn't log its plan with tables split into chunks"; }
split_tables="$(grep -oE 'copied public\.[a-z_]+ in [0-9]+s, in [0-9]+ chunks' <<<"$copy_log" | cut -d' ' -f2 | sort -u)"
[ -n "$split_tables" ] || fail "copy_data copied no table in chunks with COPY_CHUNK_MB=1"
for t in $split_tables; do
  parts="$(grep -oE "copied ${t//./\\.} in [0-9]+s, in [0-9]+ chunks" <<<"$copy_log" | grep -oE '[0-9]+ chunks' | cut -d' ' -f1)"
  for want in "copying ${t//./\\.}, chunk 1 of $parts \\(blocks 0 to [0-9]+\\): COPY \\(SELECT \\.\\.\\. FROM ONLY ${t//./\\.} WHERE ctid >= '\\(0,0\\)'::tid AND ctid < '\\([0-9]+,0\\)'::tid\\) TO STDOUT from snapshot [0-9A-F-]+ \\| COPY ${t//./\\.} FROM STDIN" \
              "copying ${t//./\\.}, chunk $parts of $parts \\(blocks [0-9]+ and up\\)" \
              "copied ${t//./\\.}, chunk $parts of $parts in [0-9]+s"; do
    grep -qE -- "$want" <<<"$copy_log" || { grep -F "$t" <<<"$copy_log" | tail -20; fail "copy_data's log lacks: $want"; }
  done
  grep -q "pg_restore\[$t\]" <<<"$copy_log" && fail "copy_data copied $t with pg_restore as well as in chunks"
done
grep -q 'copied public\.customer_tags in [0-9]*s ([0-9]* of [0-9]* tables)' <<<"$copy_log" || fail "copy_data didn't copy the small table public.customer_tags whole"
pass "copied in chunks: $(printf '%s ' $split_tables)and the rest whole: $(grep -o 'copy plan: .*' <<<"$copy_log" | head -n1)"
mig grep -q 'Bucardo already installed' /var/lib/migrate/logs/migrate.log || fail "the image's control database has no Bucardo"
! mig grep -q 'installing Bucardo' /var/lib/migrate/logs/migrate.log || fail "start_sync installed Bucardo, which the image already has"
pass "Bucardo came installed with the image"
wait_phase copied 300
[ "$(src -c "SELECT count(*) FROM pg_namespace WHERE nspname = 'bucardo'")" = 1 ] || fail "bucardo schema missing on source"
[ "$(mig psql -X -At -h /var/run/postgresql -U postgres -d bucardo -c "SELECT count(*) FROM bucardo.goat WHERE tablename = 'spatial_ref_sys'")" = 0 ] \
  || fail "Bucardo replicates spatial_ref_sys, which PostGIS owns"
[ "$(src -c "SELECT count(*) FROM pg_trigger WHERE tgrelid = 'public.spatial_ref_sys'::regclass")" = 0 ] || fail "Bucardo put triggers on spatial_ref_sys"
mig grep -q 'leaving out public.spatial_ref_sys: an extension owns it' /var/lib/migrate/logs/migrate.log || fail "start_sync didn't say it left out spatial_ref_sys"
! mig grep -q 'copying public.spatial_ref_sys' /var/lib/migrate/logs/migrate.log || fail "copy_data copied spatial_ref_sys, which PostGIS owns"
pass "Bucardo and copy_data left out public.spatial_ref_sys"

wait_replicated() { # wait_replicated EXTERNAL_REF TIMEOUT_S
  for i in $(seq 1 "$2"); do
    [ "$(dst -c "SELECT count(*) FROM public.customers WHERE external_ref = '$1'")" = 1 ] && return 0
    sleep 1
  done
  return 1
}

step "the tables copied in chunks match Heroku once Bucardo has replayed the writes made during the copy"
# The chunks hold the rows of the snapshot, Bucardo the rest: with the
# writers stopped and a last change replicated, each table is the same on
# both sides. The final check compares every table after the second copy.
stop_writer
src -c "INSERT INTO public.customers (email, external_ref, name) VALUES ('chunks@example.com', 'cus_after_chunks', 'After chunks')"
wait_replicated cus_after_chunks 120 || fail "Bucardo didn't replicate a change made after the copy in chunks"
for t in $split_tables; do
  q="SELECT count(*) || ':' || coalesce(md5(string_agg(x::text, '|' ORDER BY x::text)), '') FROM $t x"
  for i in $(seq 1 30); do
    a="$(src -c "$q")"; b="$(dst -c "$q")"
    [ "$a" != "$b" ] || break
    sleep 1
  done
  [ "$a" = "$b" ] || fail "$t, copied in chunks, differs: heroku=$a render=$b"
  pass "$t ${a%%:*} rows, identical"
done

step "an update or delete on Heroku of a row without a replication key: status reports it"
mig grep -q 'insert-only tables: public.page_views\.' /var/lib/migrate/logs/migrate.log || fail "copy_data didn't watch page_views's old rows"
[ "$(src -c "SELECT count(*) FROM pg_trigger WHERE tgrelid = 'public.page_views'::regclass AND tgname = 'bucardo_pgmigrate_old_rows'")" = 1 ] \
  || fail "no trigger on Heroku watches page_views's old rows"
[ "$(dst -c "SELECT count(*) FROM public.page_views WHERE mig_id IS NULL")" = 200 ] || fail "page_views's old rows didn't reach Render as they are"
mig /opt/migrate/status.sh --json | jq -e 'all(.errors[]; contains("no replication key") | not)' >/dev/null \
  || fail "status reports changed rows without a key before any changed"
src -c "DELETE FROM public.page_views WHERE ctid = (SELECT ctid FROM public.page_views WHERE mig_id IS NULL ORDER BY path LIMIT 1)"
src -c "UPDATE public.page_views SET path = path || '?' WHERE ctid = (SELECT ctid FROM public.page_views WHERE mig_id IS NULL ORDER BY path LIMIT 1)"
st="$(mig /opt/migrate/status.sh --json)"
jq -e '(.healthy | not) and any(.errors[]; startswith("Heroku changed 2 row(s) that have no replication key after the copy (public.page_views: 1 DELETE since ")
       and contains("; public.page_views: 1 UPDATE since "))' >/dev/null <<<"$st" \
  || { jq -c '{healthy, errors}' <<<"$st"; fail "status didn't report the changed rows without a key"; }
# Bucardo must never see those changes: an entry with a NULL key in its delta
# table fails every run after it, for every table.
delta="$(src -c "SELECT 'bucardo.' || quote_ident(deltaname) FROM bucardo.bucardo_delta_names WHERE tablename = 'public.page_views'")"
[ -n "$delta" ] || fail "Bucardo has no delta table for public.page_views"
[ "$(src -c "SELECT count(*) FROM $delta WHERE mig_id IS NULL")" = 0 ] \
  || fail "Bucardo's delta table for page_views has entries without a key: every sync run fails on them"
src -c "INSERT INTO public.customers (email, external_ref, name) VALUES ('keyless@example.com', 'cus_after_keyless', 'After keyless')"
wait_replicated cus_after_keyless 60 \
  || { mig tail -n 20 /var/lib/migrate/logs/log.bucardo; fail "replication stopped after the changes to rows without a key"; }
pass "status reports the delete and the update Bucardo can't replicate, and replication goes on; Reset and Copy data follow"

step "reset_target.sh returns Render to the post-schema state"
stop_writer
set +e; mig /opt/migrate/reset_target.sh >/dev/null 2>&1; rc=$?; set -e
[ $rc -ne 0 ] || fail "reset_target ran without --confirm"
mig /opt/migrate/reset_target.sh --confirm
[ "$(dst -c "SELECT count(*) FROM public.orders")" = 0 ] || fail "target not truncated"
[ "$(dst -c "SELECT string_agg(srid::text, ',' ORDER BY srid) FROM public.spatial_ref_sys")" = 3857,4326,910001 ] \
  || fail "reset_target changed PostGIS's spatial_ref_sys"
[ "$(mig /opt/migrate/status.sh --json | jq -r .phase)" = schema-loaded ] || fail "phase after reset"
mig /opt/migrate/status.sh --json | jq -e '.processes.bucardo == false and .processes.watchdog == false and .markers["copy.done"] == null' >/dev/null \
  || fail "Bucardo or watchdog still running, or the copy still marked done, after reset"
pass "target empty, Bucardo stopped, local config cleared"

# ------------------------------------------- a rewrite on Heroku mid-copy
# Nothing locks Heroku's tables for the copy, so production's DDL and
# maintenance never wait behind it. A rewrite of a table the copy hasn't
# finished reading is caught instead: its file (relfilenode) is no longer
# the one in the snapshot. One job, and a CHECK on Render that sleeps per
# row in the tables copied in chunks, hold the queue on its first chunk
# while a VACUUM FULL rewrites a table the copy hasn't read yet: one copied
# in chunks, then one copied whole.
admin_dst -c "CREATE FUNCTION public.e2e_slow_rw_row() RETURNS boolean LANGUAGE sql AS 'SELECT pg_sleep(0.0002) IS NOT NULL'"
for t in orders order_items events; do
  admin_dst -c "ALTER TABLE public.$t ADD CONSTRAINT e2e_slow_rw CHECK (public.e2e_slow_rw_row()) NOT VALID"
done
rw_out="$(mktemp)"
# rewrite_during_copy TABLE|chunked: starts copy_data.sh, waits for its first
# item, a chunk, to start, then rewrites TABLE on Heroku (chunked: a table
# copied in chunks other than that chunk's). Sets $rw_target to the table it
# rewrote, $rw_rc to the copy's exit status; the copy's output is in $rw_out.
rewrite_during_copy() {
  local n0 first pid
  n0="$(mig sh -c 'wc -l </var/lib/migrate/logs/migrate.log')"
  mig env COPY_CHUNK_MB=1 COPY_JOBS=1 /opt/migrate/copy_data.sh >"$rw_out" 2>&1 &
  pid=$!
  first=""
  for i in $(seq 1 240); do
    first="$(mig tail -n "+$((n0 + 1))" /var/lib/migrate/logs/migrate.log | grep -oE -m1 'copying public\.[a-z_]+, chunk [0-9]+ of' | cut -d' ' -f2 | tr -d ',' || true)"
    [ -n "$first" ] && break
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.5
  done
  [ -n "$first" ] || { cat "$rw_out" >&2; fail "copy_data.sh never started a chunk"; }
  rw_target="$1"
  [ "$rw_target" != chunked ] || rw_target="$(printf '%s\n' public.events public.order_items public.orders | grep -vxF "$first" | head -n1)"
  admin_src -c "VACUUM FULL $rw_target"
  set +e; wait "$pid"; rw_rc=$?; set -e
}

step "copy_data.sh stops, naming the table, when a table it copies in chunks is rewritten on Heroku before it's read"
rewrite_during_copy chunked; target="$rw_target"
[ "$rw_rc" -ne 0 ] || { cat "$rw_out"; fail "copy_data.sh succeeded although $target was rewritten before its chunks were read"; }
grep -qE "copying ${target//./\\.}, chunk [0-9]+ of [0-9]+ failed: ${target//./\\.} was rewritten on Heroku during the copy \\(its file changed from [0-9]+ to [0-9]+\\)" "$rw_out" \
  || { cat "$rw_out"; fail "copy_data.sh didn't say $target was rewritten"; }
grep -q "1 table(s) failed to copy: $target " "$rw_out" || { cat "$rw_out"; fail "copy_data.sh didn't name only $target"; }
pass "VACUUM FULL $target between the snapshot and its chunks stopped the copy: $(grep -oE 'its file changed from [0-9]+ to [0-9]+' "$rw_out" | head -n1)"

step "copy_data.sh stops, naming the table, when a table it copies whole is rewritten on Heroku before it's read"
rewrite_during_copy public.customers; target="$rw_target"
[ "$rw_rc" -ne 0 ] || { cat "$rw_out"; fail "copy_data.sh succeeded although $target was rewritten before it was read"; }
grep -qE "copying ${target//./\\.} failed: ${target//./\\.} was rewritten on Heroku during the copy" "$rw_out" \
  || { cat "$rw_out"; fail "copy_data.sh didn't say $target was rewritten"; }
pass "VACUUM FULL $target before its pg_dump stopped the copy"
for t in orders order_items events; do admin_dst -c "ALTER TABLE public.$t DROP CONSTRAINT e2e_slow_rw"; done
admin_dst -c "DROP FUNCTION public.e2e_slow_rw_row()"
rm -f "$rw_out"
st="$(mig /opt/migrate/status.sh --json)"
jq -e '.phase == "schema-loaded" and .processes.bucardo == false and .markers["copy.done"] == null' >/dev/null <<<"$st" \
  || { jq -c '{phase, phase_detail, healthy, processes, errors}' <<<"$st"; fail "status after a copy stopped by a rewrite"; }

# --------------------------------------------------------- second sync run
# Heroku limits connections per user (the role's CONNECTION LIMIT). The
# copy needs one for its snapshot, one per job and one spare for Status.
step "copy_data.sh stops before anything changes when Heroku's user has no room for the copy"
admin_src -c "ALTER ROLE app CONNECTION LIMIT 2"
set +e; out="$(mig /opt/migrate/copy_data.sh 2>&1)"; rc=$?; set -e
admin_src -c "ALTER ROLE app CONNECTION LIMIT -1"
[ $rc -ne 0 ] || { printf '%s\n' "$out"; fail "copy_data.sh ran with room for no table on Heroku"; }
grep -qE 'ERROR Heroku allows 2 connections for the user in HEROKU_DATABASE_URL, and [0-9]+ are in use \(.*\)\. Copy data needs 3 of them' <<<"$out" \
  || { printf '%s\n' "$out"; fail "copy_data.sh didn't say Heroku's user has no room for the copy"; }
! grep -q 'configuring Bucardo' <<<"$out" || { printf '%s\n' "$out"; fail "copy_data.sh configured Bucardo before it found no room"; }
pass "stopped before configuring Bucardo: $(grep -o 'Heroku allows 2 connections.*needs 3 of them' <<<"$out")"

step "copy_data.sh after reset, as a detached job, with a connection limit on Heroku's user, copies fewer tables at once and fails on a table Render rejects; the rerun copies every table again"
start_writer
# A CHECK that rejects every row, which session_replication_role doesn't
# turn off: pg_restore's COPY into public.products fails. Room for 5
# connections, less the writer's when it has one open: fewer than the 4 jobs.
admin_dst -c "ALTER TABLE public.products ADD CONSTRAINT e2e_reject CHECK (false) NOT VALID"
admin_src -c "ALTER ROLE app CONNECTION LIMIT 5"
mig env COPY_RETRY_SECONDS=1 /opt/migrate/job.sh start copy_data.sh >/dev/null
set +e; mig /opt/migrate/job.sh wait copy_data.sh 600; rc=$?; set -e
admin_src -c "ALTER ROLE app CONNECTION LIMIT -1"
[ $rc -ne 0 ] || fail "copy_data.sh succeeded although Render rejects every row of public.products"
mig /opt/migrate/job.sh tail copy_data.sh 40 | grep -q 'failed to copy: .*public\.products' \
  || { mig /opt/migrate/job.sh tail copy_data.sh 40; fail "copy_data didn't name the table that failed"; }
copy_log="$(mig /opt/migrate/job.sh log copy_data.sh 0)"
for want in 'WARN Heroku allows 5 connections for the user in HEROKU_DATABASE_URL, and [01] are in use \((none|[a-z-]+: 1 \(1 [a-z ]+\))\)\. Copying [23] table\(s\) at a time instead of 4' \
            'with [23] parallel job\(s\)'; do
  grep -qE -- "$want" <<<"$copy_log" || { printf '%s\n' "$copy_log" | head -30; fail "copy_data's job log lacks: $want"; }
done
pass "with room for 5 connections, copied $(grep -oE '[23] table\(s\) at a time instead of 4' <<<"$copy_log")"
mig grep -q 'installing Bucardo' /var/lib/migrate/logs/migrate.log || fail "copy_data did not reinstall Bucardo after reset_target dropped it"
st="$(mig /opt/migrate/status.sh --json)"
jq -e '.phase == "schema-loaded" and (.phase_detail | test("last copy failed")) and .processes.bucardo == false and .healthy' >/dev/null <<<"$st" \
  || { jq -c '{phase, phase_detail, healthy, processes, errors}' <<<"$st"; fail "status after a failed copy"; }
pass "the copy failed on public.products, Bucardo didn't start, and status says to run it again"
admin_dst -c "ALTER TABLE public.products DROP CONSTRAINT e2e_reject"
# TRUNCATE gives a table a new file; DELETE, as Bucardo's onetimecopy used,
# keeps the old one and the dead rows' space in it.
filenode="$(dst -c "SELECT pg_relation_filenode('public.products')")"
# The job log (what the app shows) names pg_dump and pg_restore, streams
# pg_restore's lines, and reports progress while a table loads. A CHECK
# that sleeps per row (session_replication_role doesn't skip CHECKs) makes
# public.orders' 20,000 rows take several seconds; progress every second.
src -c "ANALYZE public.orders"
admin_dst -c "CREATE FUNCTION public.e2e_slow_row() RETURNS boolean LANGUAGE sql AS 'SELECT pg_sleep(0.0004) IS NOT NULL'"
admin_dst -c "ALTER TABLE public.orders ADD CONSTRAINT e2e_slow CHECK (public.e2e_slow_row()) NOT VALID"
# One table at a time. Once public.orders is loading, Heroku's user may have
# no more connections than the snapshot's: the next connection copy_data
# opens on Heroku, the check that public.orders wasn't rewritten or the next
# table's pg_dump, is refused ("too many connections for role"), and
# copy_data must try it again once the limit is lifted.
mig env COPY_PROGRESS_SECONDS=1 COPY_JOBS=1 COPY_RETRY_SECONDS=2 /opt/migrate/job.sh start copy_data.sh >/dev/null
wait_job_log() { # wait_job_log REGEX SECONDS
  local deadline=$(( $(date +%s) + $2 ))
  until mig /opt/migrate/job.sh log copy_data.sh 0 | grep -qE -- "$1"; do
    [ "$(date +%s)" -lt "$deadline" ] || return 1
    sleep 0.5
  done
}
wait_job_log '^pg_restore\[public\.orders\]: processing data for table "public\.orders"' 300 \
  || { mig /opt/migrate/job.sh tail copy_data.sh 30; fail "the rerun never loaded public.orders"; }
admin_src -c "ALTER ROLE app CONNECTION LIMIT 1"
if ! wait_job_log '(copying|checking that) [a-z_]+\.[a-z_]+ (wasn.t rewritten on Heroku )?failed on a connection \(attempt 1 of 6\): .*too many connections for role "app"\. Trying again in 2s' 120; then
  admin_src -c "ALTER ROLE app CONNECTION LIMIT -1"
  mig /opt/migrate/job.sh tail copy_data.sh 30; fail "copy_data didn't try again a table whose connection Heroku refused"
fi
admin_src -c "ALTER ROLE app CONNECTION LIMIT -1"
set +e; mig /opt/migrate/job.sh wait copy_data.sh 600; rc=$?; set -e
copy_log="$(mig /opt/migrate/job.sh log copy_data.sh 0)"
admin_dst -c "ALTER TABLE public.orders DROP CONSTRAINT e2e_slow" -c "DROP FUNCTION public.e2e_slow_row()"
[ $rc = 0 ] || { printf '%s\n' "$copy_log" | tail -40; fail "the rerun of copy_data.sh failed"; }
refused="$(grep -oE -m1 '(copying|checking that) [a-z_]+\.[a-z_]+ (wasn.t rewritten on Heroku )?failed on a connection' <<<"$copy_log")"
retried="$(cut -d' ' -f2 <<<"$refused")"
[ "$retried" != that ] || retried="$(cut -d' ' -f3 <<<"$refused")"
case "$refused" in
  copying*) again="copying ${retried//./\\.} again \\(attempt [2-6] of 6\\)" ;;
  *) again="checking that ${retried//./\\.} wasn't rewritten on Heroku again \\(attempt [2-6] of 6\\)" ;;
esac
for want in "$again" "copied ${retried//./\\.} in [0-9]+s"; do
  grep -qE -- "$want" <<<"$copy_log" || { printf '%s\n' "$copy_log" | grep -v '^[[:space:]]*$' | tail -40; fail "copy_data's job log lacks: $want"; }
done
pass "Heroku refused a connection for $retried; copy_data tried again and copied it: $(grep -oE -m1 -- "$again" <<<"$copy_log")"
[ "$(dst -c "SELECT pg_relation_filenode('public.products')")" != "$filenode" ] || fail "the rerun didn't empty public.products with TRUNCATE"
for want in 'using pg_dump \(PostgreSQL\) [0-9.]+.* and pg_restore \(PostgreSQL\) [0-9.]+' \
            'copying public\.orders \(~[0-9]+ rows, [0-9]+ [kMG]?B on Heroku\): pg_dump --snapshot=[0-9A-F-]+ --data-only --format=custom --compress=0 --table=public\.orders \| pg_restore --data-only --single-transaction --verbose' \
            '^pg_restore\[public\.orders\]: processing data for table "public\.orders"' \
            'progress: public\.orders: pg_restore has loaded [0-9]+ row\(s\) of ~[0-9]+ \([0-9]+%\), [0-9]+ [a-zA-Z]+, on Render' \
            'progress: [0-9]+ of [0-9]+ table\(s\) copied, [0-9]+s since the copy began' \
            'copied public\.orders in [0-9]+s'; do
  grep -qE -- "$want" <<<"$copy_log" || { printf '%s\n' "$copy_log" | grep -v '^[[:space:]]*$' | tail -60; fail "copy_data's job log lacks: $want"; }
done
grep -q 'migrator-pass\|super-pass\|app:pass\|app%3Apass' <<<"$copy_log" && fail "copy_data's job log shows a password"
pass "the rerun emptied Render's tables with TRUNCATE and copied every table; its job log shows pg_dump | pg_restore, pg_restore's lines and progress: $(grep -m1 -oE 'progress: public\.orders: [^,]*' <<<"$copy_log")"
mig /opt/migrate/start_sync.sh >/dev/null 2>&1 || fail "start_sync.sh is not idempotent"
out="$(mig /opt/migrate/copy_data.sh 2>&1)" || { printf '%s\n' "$out"; fail "copy_data.sh failed once the data was copied"; }
grep -q 'data already copied' <<<"$out" || { printf '%s\n' "$out"; fail "copy_data.sh didn't skip the copy once the data was copied"; }
pass "copy_data.sh and start_sync.sh are idempotent once the data is copied"
wait_phase copied 300
mig /opt/migrate/status.sh --json | jq -e 'all(.errors[]; contains("no replication key") | not)' >/dev/null \
  || fail "status still reports rows without a key changed before this copy"
pass "the new copy has the rows that changed before it"
mig /opt/migrate/status.sh >"${TMPDIR:-/tmp}/pgm-status.txt"; head -n 14 "${TMPDIR:-/tmp}/pgm-status.txt"
if [ "$E2E_SUPERUSER" = yes ]; then
  # reset_target truncated the tables; the grants survive it.
  [ "$(app_dst -c "SELECT count(*) FROM public.customers")" -gt 0 ] || fail "migrator can't read the copied rows before cutover"
  pass "migrator reads the copied rows while Bucardo replicates"
fi
# The keys Bucardo chose for the tables without a primary key.
goat="$(mig psql -X -At -h /var/run/postgresql -U postgres -d bucardo -c "
  SELECT schemaname || '.' || tablename || '=' || pkey FROM bucardo.goat
  WHERE tablename IN ('audit_log', 'customer_tags', 'page_views', 'settings') ORDER BY 1" | paste -sd' ' -)"
[ "$goat" = "public.audit_log=mig_id public.customer_tags=customer_id|tag public.page_views=mig_id public.settings=mig_id" ] \
  || fail "Bucardo's keys for the tables without a primary key: $goat"
pass "Bucardo keys: $goat"

# ----------------------------------------------------------- build indexes
step "build_indexes.sh as a detached job, while an index build it didn't start runs on Render"
# An index build already running on Render when the job starts, as one is
# when the job that started it died: Render keeps building after its client
# is gone. Build indexes must wait for it, not drop its index or ANALYZE the
# table under it (either deadlocks with it, and Postgres cancels one). An
# open transaction holding a ROW EXCLUSIVE lock keeps the build waiting.
admin_dst -c "BEGIN" -c "LOCK public.orders IN ROW EXCLUSIVE MODE" -c "SELECT pg_sleep(8)" -c "COMMIT" >/dev/null &
hold_orders=$!
# Another on customers, open until after the builds start: each build on
# customers then waits for it, and with --jobs 2, a second build on the same
# table would queue on the table lock and deadlock with the first.
admin_dst -c "BEGIN" -c "LOCK public.customers IN ROW EXCLUSIVE MODE" -c "SELECT pg_sleep(25)" -c "COMMIT" >/dev/null &
hold_customers=$!
lock_q="SELECT count(DISTINCT l.relation) FROM pg_locks l JOIN pg_stat_activity a ON a.pid = l.pid
  WHERE l.relation IN ('public.orders'::regclass, 'public.customers'::regclass) AND l.mode = 'RowExclusiveLock' AND l.granted
    AND a.query LIKE 'SELECT pg_sleep(%'"
for i in $(seq 1 20); do [ "$(admin_dst -c "$lock_q")" = 2 ] && break; sleep 0.5; [ "$i" -lt 20 ] || fail "could not lock public.orders and public.customers"; done
dst -c "CREATE INDEX CONCURRENTLY orders_customer_id_idx ON public.orders USING btree (customer_id)" & other_build=$!
progress_q="SELECT count(*) FROM pg_stat_progress_create_index WHERE relid = 'public.orders'::regclass"
for i in $(seq 1 20); do [ "$(admin_dst -c "$progress_q")" = 1 ] && break; sleep 0.5; [ "$i" -lt 20 ] || fail "the build on public.orders did not start"; done
mig /opt/migrate/job.sh start build_indexes.sh --jobs 2
mig /opt/migrate/job.sh wait build_indexes.sh 600 || { mig /opt/migrate/job.sh tail build_indexes.sh 80; fail "build_indexes failed"; }
wait "$other_build" || fail "the index build build_indexes.sh didn't start failed; was it cancelled?"
wait "$hold_orders" "$hold_customers"
build_log="$(mig /opt/migrate/job.sh tail build_indexes.sh 200)"
tail -n 3 <<<"$build_log"
grep -q "waiting for an index build this run didn't start: pid [0-9]*, public.orders_customer_id_idx on public.orders" <<<"$build_log" \
  || { printf '%s\n' "$build_log"; fail "build_indexes did not wait for the build it didn't start"; }
for bad in 'deadlock detected' 'dropping invalid index' 'attempt [0-9]' 'ANALYZE before the index build failed'; do
  grep -q "$bad" <<<"$build_log" && { printf '%s\n' "$build_log"; fail "build_indexes log has '$bad'"; }
done
pass "waited for the other build; no deadlocks, retries or dropped indexes with --jobs 2"
grep -q "WARN.*left out of the index check, invalid on Heroku (pg_dump leaves them out, so Render doesn't get them): public.orders_status_uq" <<<"$build_log" \
  || { printf '%s\n' "$build_log"; fail "build_indexes did not report ignoring the invalid index on Heroku"; }
[ "$(dst -c "SELECT count(*) FROM pg_class WHERE relname = 'orders_status_uq'")" = 0 ] || fail "orders_status_uq exists on Render"
pass "ignored the index that is invalid on Heroku"
[ "$(dst -c "SELECT count(*) FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid JOIN pg_namespace n ON n.oid = c.relnamespace WHERE NOT i.indisvalid AND n.nspname IN ('public','billing')")" = 0 ] \
  || fail "invalid indexes on target"
[ "$(dst -c "SELECT obj_description('billing.invoices_order_id_idx'::regclass)")" = "lookup by order" ] || fail "index comment not applied"
wait_phase replicating 60

step "build_indexes.sh again, when its connection fails mid-build and Render keeps building"
# The client of a CREATE INDEX CONCURRENTLY dies, as when a NAT drops a
# connection idle for the length of a long build, and Render keeps building.
# The next build on that table must wait for the orphan: started at once, it
# deadlocks with it, and Postgres cancels the orphan, whose scan is done,
# leaving its index invalid. Status mustn't call an index invalid while it's
# being built. Build indexes reruns after indexes.done to rebuild.
dst -c "DROP INDEX CONCURRENTLY public.orders_customer_id_idx" -c "DROP INDEX CONCURRENTLY public.orders_status_created_idx"
admin_dst -c "BEGIN" -c "LOCK public.orders IN ROW EXCLUSIVE MODE" -c "SELECT pg_sleep(12)" -c "COMMIT" >/dev/null &
hold_orders=$!
lock_q="SELECT count(*) FROM pg_locks l JOIN pg_stat_activity a ON a.pid = l.pid
  WHERE l.relation = 'public.orders'::regclass AND l.mode = 'RowExclusiveLock' AND l.granted AND a.query LIKE 'SELECT pg_sleep(%'"
for i in $(seq 1 20); do [ "$(admin_dst -c "$lock_q")" = 1 ] && break; sleep 0.5; [ "$i" -lt 20 ] || fail "could not lock public.orders"; done
mig /opt/migrate/job.sh start build_indexes.sh
for i in $(seq 1 60); do [ "$(admin_dst -c "$progress_q")" = 1 ] && break; sleep 0.5; [ "$i" -lt 60 ] || fail "the build on public.orders did not start"; done
mig pkill -f -- '-d service=render -f -' || fail "no psql client building an index to kill"
sleep 2
st="$(mig /opt/migrate/status.sh --json)"
# index_progress names an index as regclass prints it: without the schema when
# it's on the search path.
jq -e '.invalid_indexes == [] and .invalid_index_details == [] and any(.index_progress[]; .index | endswith("orders_customer_id_idx"))' >/dev/null <<<"$st" \
  || { jq -c '{invalid_indexes, invalid_index_details, index_progress}' <<<"$st"; fail "status called an index being built invalid"; }
pass "status lists the orphaned build as building, not invalid"
mig /opt/migrate/job.sh wait build_indexes.sh 600 || { mig /opt/migrate/job.sh tail build_indexes.sh 80; fail "build_indexes failed"; }
wait "$hold_orders"
build_log="$(mig /opt/migrate/job.sh tail build_indexes.sh 200)"
grep -q "waiting for an index build Render is still running after the statement failed: pid [0-9]*, public.orders_customer_id_idx on public.orders" <<<"$build_log" \
  || { printf '%s\n' "$build_log"; fail "build_indexes did not wait for the build its failed statement left running"; }
for bad in 'deadlock detected' 'dropping invalid index'; do
  grep -q "$bad" <<<"$build_log" && { printf '%s\n' "$build_log"; fail "build_indexes log has '$bad'"; }
done
mig awk -F'\t' '$1 == "public.orders_customer_id_idx" { f = 1 } END { exit !f }' /var/lib/migrate/state/index_failures.tsv \
  || fail "the failed statement wasn't recorded"
[ "$(dst -c "SELECT count(*) FROM pg_index WHERE NOT indisvalid AND indexrelid IN ('public.orders_customer_id_idx'::regclass, 'public.orders_status_created_idx'::regclass)")" = 0 ] \
  || fail "orders indexes invalid after the rerun"
pass "waited for the orphaned build: no deadlock, nothing rebuilt"
wait_phase replicating 60

# ---------------------------------------------------------------- watchdog
step "watchdog restarts a killed Bucardo"
mig bash -c 'kill "$(head -n1 /var/run/bucardo/bucardo.mcp.pid)"'
sleep 2
for i in $(seq 1 30); do
  if mig /opt/migrate/status.sh --json | jq -e '.processes.bucardo' >/dev/null 2>&1; then
    break
  fi
  sleep 1
  [ "$i" -lt 30 ] || fail "watchdog did not restart Bucardo"
done
mig grep -q 'RESTART Bucardo' /var/lib/migrate/state/watchdog.restarts || fail "restart not logged"
pass "Bucardo restarted and logged"

# Render unreachable while Bucardo starts: when the MCP loses Render it
# restarts itself (or the watchdog starts it), the sync fails validation
# while Render is down, and Bucardo never validates it again once Render is
# back. The MCP stays up without the sync, and changes wait on Heroku.
lib() { mig bash -c ". /opt/migrate/env.sh && $1"; }
# Bucardo finished starting without the sync: on top of bucardo_sync_missing
# (no controller), the MCP's title, which lists the syncs it activated, doesn't
# name it. No controller alone is also true for a moment while a new MCP starts
# the controller of a sync it did activate, and for up to ~2s while an MCP
# that lost Render cleans up (cleanup_mcp) before it respawns 15s later
# (mcp_dbproblem_sleep); with Render back by then, that one runs the sync.
bucardo_without_sync() {
  lib 'bucardo_sync_missing || exit 1
       title="$(tr "\0" "\n" <"/proc/$(bucardo_mcp_pid)/cmdline" 2>/dev/null | head -n1)"
       case "$title" in *"Active syncs: "*) ;; *) exit 1 ;; esac
       case ",${title#*Active syncs: }," in *",$SYNC_NAME,"*) exit 1 ;; esac'
}
render_outage() { # render_outage: stop the target until Bucardo has started without the sync, then start it
  "${COMPOSE[@]}" stop target >/dev/null 2>&1
  for i in $(seq 1 90); do
    bucardo_without_sync && break
    sleep 1
    [ "$i" -lt 90 ] || { "${COMPOSE[@]}" start target >/dev/null 2>&1; fail "Bucardo did not lose the sync while Render was down"; }
  done
  OUTAGE_MCP="$(lib bucardo_mcp_pid)"
  "${COMPOSE[@]}" start target >/dev/null 2>&1
  for i in $(seq 1 30); do "${COMPOSE[@]}" exec -T target pg_isready -q -h 127.0.0.1 && break; sleep 1; done
  pass "Render was down while Bucardo started, and Bucardo (MCP $OUTAGE_MCP) runs without the sync"
}
step "Restart Bucardo / watchdog brings back a sync Bucardo lost while Render was down"
mig bash -c '. /opt/migrate/env.sh && stop_watchdog'
render_outage
st="$(mig /opt/migrate/status.sh --json)"
jq -e '.healthy == false and .processes.bucardo == true and .processes.sync == false
       and any(.errors[]; startswith("Bucardo is running without sync migrate_test"))' >/dev/null <<<"$st" \
  || { jq -c '{healthy, processes, errors}' <<<"$st"; fail "status.sh does not report Bucardo running without the sync"; }
pass "status.sh: unhealthy, Bucardo running without the sync"
# With Render back, the same MCP still hasn't activated the sync.
bucardo_without_sync && [ "$(lib bucardo_mcp_pid)" = "$OUTAGE_MCP" ] \
  || fail "Bucardo changed after Render came back (MCP $OUTAGE_MCP, now $(lib bucardo_mcp_pid || echo none)); the outage didn't reproduce"
src -c "INSERT INTO public.customers (email, external_ref, name) VALUES ('outage-a@example.com', 'cus_outage_a', 'Outage A')"
! wait_replicated cus_outage_a 15 || fail "a change replicated while Bucardo had no sync; the outage didn't reproduce"
pass "changes wait on Heroku"
out="$(mig /opt/migrate/start_sync.sh 2>&1)" || { printf '%s\n' "$out"; fail "start_sync.sh failed"; }
grep -q 'Bucardo is running without sync migrate_test.*restarting Bucardo' <<<"$out" || { printf '%s\n' "$out"; fail "start_sync.sh did not restart Bucardo"; }
wait_replicated cus_outage_a 60 || fail "the change made while the sync was off never reached Render"
mig /opt/migrate/status.sh --json | jq -e '.healthy and .processes.sync' >/dev/null || fail "status still unhealthy after start_sync.sh"
pass "start_sync.sh restarted Bucardo, and the waiting change reached Render"

step "watchdog brings back a sync Bucardo lost while Render was down"
render_outage
src -c "INSERT INTO public.customers (email, external_ref, name) VALUES ('outage-b@example.com', 'cus_outage_b', 'Outage B')"
wait_replicated cus_outage_b 90 || { mig tail -n 5 /var/lib/migrate/state/watchdog.restarts; fail "the watchdog did not bring the sync back"; }
mig grep -q 'RESTART Bucardo (it was running without sync migrate_test)' /var/lib/migrate/state/watchdog.restarts \
  || fail "watchdog restart not logged"
mig /opt/migrate/status.sh --json | jq -e '.healthy and .processes.sync' >/dev/null || fail "status unhealthy after the watchdog's restart"
pass "the watchdog restarted Bucardo, and the waiting change reached Render"

# ------------------------------------------- writes during replication
step "deterministic writes during replication"
src -c "UPDATE public.customers SET name = name || ' (edited)' WHERE id % 97 = 0"
src -c "DELETE FROM public.orders WHERE id IN (SELECT o.id FROM public.orders o WHERE o.status = 'cancelled' AND NOT EXISTS (SELECT 1 FROM billing.invoices i WHERE i.order_id = o.id) LIMIT 25)"
src -c "SELECT nextval('billing.invoice_number_seq') FROM generate_series(1, 50)" >/dev/null
src -c "INSERT INTO public.products (sku, title, price_cents) VALUES ('SKU-NEW', 'Late product', 999)"
# A schema migration that slipped past the freeze: Bucardo doesn't replicate it.
src -c "CREATE INDEX orders_created_idx ON public.orders (created_at)"
sleep 5
stop_writer
pass "writer stopped (this is the 'writes to Heroku have stopped' moment)"

step "status counts small tables exactly, and marks the rest as estimates"
# Heroku no longer changes, so its counts can be compared across two runs.
exact_src="$(mig /opt/migrate/status.sh --exact --json | jq -c '[.tables[] | [.table, .source_rows]]')"
st="$(mig /opt/migrate/status.sh --json)"
jq -e '.exact_counts and all(.tables[]; .exact)' >/dev/null <<<"$st" || fail "status did not count the (small) test tables exactly"
[ "$(jq -c '[.tables[] | [.table, .source_rows]]' <<<"$st")" = "$exact_src" ] || fail "status counts differ from status.sh --exact"
mig env STATUS_EXACT_COUNT_MB=0 /opt/migrate/status.sh --json | jq -e '(.exact_counts | not) and all(.tables[]; .exact == false)' >/dev/null \
  || fail "with no budget for exact counts, status does not mark the counts as estimates"
pass "exact within STATUS_EXACT_COUNT_MB, estimates marked beyond it"

step "status doesn't wait for a table an ACCESS EXCLUSIVE lock holds"
admin_dst -c "BEGIN" -c "LOCK public.customers IN ACCESS EXCLUSIVE MODE" -c "SELECT pg_sleep(30)" -c "COMMIT" >/dev/null &
lock_pid=$!
lock_q="SELECT count(*) FROM pg_locks WHERE relation = 'public.customers'::regclass AND mode = 'AccessExclusiveLock' AND granted"
for i in $(seq 1 20); do [ "$(admin_dst -c "$lock_q")" = 1 ] && break; sleep 0.5; [ "$i" -lt 20 ] || fail "could not lock public.customers"; done
t0=$(date +%s)
st="$(mig /opt/migrate/status.sh --json)"
took=$(( $(date +%s) - t0 ))
[ "$(admin_dst -c "$lock_q")" = 1 ] || fail "the lock ended before status.sh did"
[ "$took" -lt 15 ] || fail "status.sh took ${took}s while public.customers was locked"
jq -e '.phase == "replicating" and any(.tables[]; .table == "public.customers" and .exact == false)
       and all(.tables[]; .table == "public.customers" or .exact)' >/dev/null <<<"$st" \
  || { jq -c '{phase, phase_detail, t: [.tables[] | [.table, .exact]]}' <<<"$st"; fail "status with public.customers locked"; }
wait "$lock_pid"
pass "status took ${took}s, kept the phase and estimated only the locked table"

# ---------------------------------------------------------------- cutover
step "cutover.sh"
set +e; mig /opt/migrate/cutover.sh >/dev/null 2>&1; rc=$?; set -e
[ $rc -ne 0 ] || fail "cutover ran without --confirm"
# Refuses while the index added on Heroku during replication is missing on
# Render, then while Render's copy is invalid, as a failed concurrent build
# leaves it; Bucardo keeps running.
cutover_refuses() { # GREP-PATTERN
  set +e; out="$(mig /opt/migrate/cutover.sh --confirm 2>&1)"; rc=$?; set -e
  [ $rc -ne 0 ] || fail "cutover ran with Render's indexes different from Heroku's"
  grep -q "$1" <<<"$out" || { printf '%s\n' "$out" >&2; fail "cutover did not report: $1"; }
  [ "$(mig /opt/migrate/status.sh --json | jq -r '.phase + " " + (.processes.bucardo | tostring)')" = "replicating true" ] \
    || fail "a refused cutover did not leave Bucardo replicating"
}
cutover_refuses 'MISMATCH  index public.orders_created_idx  on Heroku, not Render: CREATE INDEX orders_created_idx ON public.orders USING btree (created_at)'
if dst -c "CREATE UNIQUE INDEX CONCURRENTLY orders_created_idx ON public.orders (status)" 2>/dev/null; then
  fail "a unique index on orders.status should fail to build"
fi
cutover_refuses 'MISMATCH  index public.orders_created_idx  invalid on Render'
grep -q 'Run Build indexes again to drop and rebuild the invalid ones' <<<"$out" || { printf '%s\n' "$out" >&2; fail "cutover did not say how to fix the invalid index"; }
st="$(mig /opt/migrate/status.sh --json)"
jq -e '.invalid_indexes == ["public.orders_created_idx"] and (.invalid_index_details[0].hint | test("Run Build indexes again"))
       and (.phase_detail | test("1 invalid now"))' >/dev/null <<<"$st" \
  || { jq -c '{invalid_indexes, invalid_index_details, phase_detail}' <<<"$st"; fail "status did not report the invalid index with what to do"; }
pass "status reports the invalid index and what to do"
dst -c "DROP INDEX CONCURRENTLY public.orders_created_idx" -c "CREATE INDEX CONCURRENTLY orders_created_idx ON public.orders (created_at)"
pass "cutover refuses missing and invalid indexes and leaves Bucardo running"
mig /opt/migrate/cutover.sh --confirm | tee "${TMPDIR:-/tmp}/pgm-cutover.txt"
grep -q 'indexes: all [0-9]* on Heroku present and valid on Render' "${TMPDIR:-/tmp}/pgm-cutover.txt" || fail "cutover did not report the index check"
grep -q 'ignored   index public.orders_status_uq  invalid on Heroku, so pg_dump left it out' "${TMPDIR:-/tmp}/pgm-cutover.txt" \
  || fail "cutover did not report ignoring the invalid index on Heroku"
wait_phase cutover-done 10
if [ "$E2E_SUPERUSER" = yes ]; then
  grep -q 'ownership: everything migration_super_user created on Render now belongs to migrator' "${TMPDIR:-/tmp}/pgm-cutover.txt" \
    || fail "cutover did not report giving migration_super_user's objects to migrator"
fi

step "everything the migration created on Render belongs to the app role"
# Not PostGIS's spatial_ref_sys and its index: the extension made them.
q="SELECT string_agg(DISTINCT pg_get_userbyid(c.relowner), ',') FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
   WHERE n.nspname IN ('public','billing','heroku_ext')
     AND NOT EXISTS (SELECT 1 FROM pg_depend d WHERE d.classid = 'pg_class'::regclass AND d.deptype = 'e'
                     AND d.objid IN (c.oid, (SELECT indrelid FROM pg_index WHERE indexrelid = c.oid)))"
[ "$(dst -c "$q")" = migrator ] || fail "relations on Render belong to $(dst -c "$q")"
q="SELECT string_agg(DISTINCT pg_get_userbyid(nspowner), ',') FROM pg_namespace WHERE nspname IN ('billing','heroku_ext')"
[ "$(dst -c "$q")" = migrator ] || fail "schemas on Render belong to $(dst -c "$q")"
q="SELECT string_agg(DISTINCT pg_get_userbyid(extowner), ',') FROM pg_extension WHERE extname IN ('pgcrypto','citext','pg_trgm')"
[ "$(dst -c "$q")" = migrator ] || fail "extensions on Render belong to $(dst -c "$q")"
pass "tables, sequences, views, schemas and extensions belong to migrator"

step "verify Render matches Heroku"
# Heroku's view was last refreshed at seed time; cutover refreshed Render's
# with current data. Refresh the source too so the two can be compared.
src -c "REFRESH MATERIALIZED VIEW public.customer_order_totals"
tables="$(src -c "SELECT quote_ident(schemaname)||'.'||quote_ident(tablename) FROM pg_tables WHERE schemaname IN ('public','billing') ORDER BY 1")"
for t in $tables public.customer_order_totals; do
  q="SELECT count(*) || ':' || coalesce(md5(string_agg(x::text, '|' ORDER BY x::text)), '') FROM $t x"
  a="$(src -c "$q")"; b="$(app_dst -c "$q")"
  [ "$a" = "$b" ] || fail "$t differs: heroku=$a render=$b"
  pass "$t ${a%%:*} rows, identical"
done
seq_q="SELECT string_agg(schemaname||'.'||sequencename||'='||coalesce(last_value::text,'-'), ',' ORDER BY schemaname, sequencename) FROM pg_sequences WHERE schemaname IN ('public','billing')"
[ "$(src -c "$seq_q")" = "$(dst -c "$seq_q")" ] || fail "sequences differ: $(src -c "$seq_q") vs $(dst -c "$seq_q")"
pass "sequences match: $(dst -c "$seq_q")"
# Valid indexes only: public.orders_status_uq is invalid on Heroku and not migrated.
idx_q="SELECT string_agg(n.nspname||'.'||c.relname, ',' ORDER BY n.nspname, c.relname) FROM pg_index i
  JOIN pg_class c ON c.oid = i.indexrelid JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE i.indisvalid AND n.nspname IN ('public','billing')"
[ "$(src -c "$idx_q")" = "$(dst -c "$idx_q")" ] || fail "index sets differ: heroku=$(src -c "$idx_q") render=$(dst -c "$idx_q")"
pass "index sets match ($(dst -c "SELECT count(*) FROM pg_indexes WHERE schemaname IN ('public','billing')") indexes, none invalid)"
mig /opt/migrate/status.sh --json | jq -e '.processes.bucardo == false and .processes.watchdog == false' >/dev/null || fail "Bucardo or watchdog still running after cutover"
pass "Bucardo stopped"

step "Render works as the new primary, for the app's role"
app_dst -c "INSERT INTO public.customers (email, external_ref, name) VALUES ('new@render.test', 'cus_render', 'On Render')" \
  || fail "insert using the customers sequence failed (sequence not advanced?)"
app_dst -c "INSERT INTO public.events (kind) VALUES ('after-cutover')" || fail "identity insert failed"
before="$(app_dst -c "SELECT count(*) FROM public.audit_log")"
app_dst -c "UPDATE public.orders SET status = 'refunded' WHERE id = (SELECT min(id) FROM public.orders)"
[ "$(app_dst -c "SELECT count(*) FROM public.audit_log")" = $((before + 1)) ] || fail "app trigger did not fire on Render after cutover"
[ "$(app_dst -c "SELECT count(*) - count(DISTINCT mig_id) FROM public.audit_log")" = 0 ] || fail "audit_log.mig_id collided on Render"
app_dst -c "REFRESH MATERIALIZED VIEW public.customer_order_totals" || fail "the app's role cannot refresh the materialized view"
pass "sequences advanced (mig_id too), identity works, app triggers fire, views refresh"

# --------------------------------------------------------- cleanup source
step "keys.sh drop waits for Clean up Heroku"
set +e; out="$(mig /opt/migrate/keys.sh drop --confirm 2>&1)"; rc=$?; set -e
[ $rc -ne 0 ] && grep -q 'run Clean up Heroku first' <<<"$out" || { echo "$out"; fail "keys.sh drop ran while Bucardo's triggers were on Heroku"; }
[ "$(src -c "SELECT count(*) FROM pg_attribute WHERE attrelid = 'public.audit_log'::regclass AND attname = 'mig_id' AND NOT attisdropped")" = 1 ] \
  || fail "a refused keys.sh drop changed the table"
pass "refused while Bucardo's triggers use the columns"

step "cleanup_source.sh"
set +e; mig /opt/migrate/cleanup_source.sh --verify-only >/dev/null 2>&1; rc=$?; set -e
[ $rc -ne 0 ] || fail "verify-only should fail before cleanup"
mig /opt/migrate/cleanup_source.sh --confirm
[ "$(src -c "SELECT count(*) FROM pg_namespace WHERE nspname = 'bucardo'")" = 0 ] || fail "bucardo schema remains on source"
[ "$(src -c "SELECT count(*) FROM pg_trigger WHERE tgname LIKE 'bucardo%'")" = 0 ] || fail "Bucardo triggers remain on source"
[ "$(src -c "SELECT count(*) FROM pg_trigger WHERE tgname = 'orders_status_audit'")" = 1 ] || fail "app trigger was dropped"
mig /opt/migrate/cleanup_source.sh --verify-only >/dev/null || fail "verify-only should pass after cleanup"
pass "no Bucardo schema or triggers remain; app trigger intact"

step "keys.sh drop removes the replication keys from both databases"
drop_sha="$(mig /opt/migrate/keys.sh plan >/dev/null 2>&1; mig cat /var/lib/migrate/artifacts/keys/plan.json | jq -r .drop_sha)"
mig /opt/migrate/keys.sh drop --confirm --expect "$drop_sha" 2>&1 | tee "${TMPDIR:-/tmp}/pgm-drop.txt" | grep -E '^(=== |DROP INDEX CONCURRENTLY|ALTER TABLE)' || true
grep -qF 'replication keys removed from Heroku and Render' "${TMPDIR:-/tmp}/pgm-drop.txt" || fail "keys.sh drop did not finish"
for side in src dst; do
  [ "$($side -c "SELECT count(*) FROM pg_attribute a JOIN pg_class c ON c.oid = a.attrelid JOIN pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname IN ('public','billing') AND a.attname = 'mig_id' AND NOT a.attisdropped")" = 0 ] \
    || fail "mig_id columns remain ($side)"
  [ "$($side -c "SELECT count(*) FROM pg_class WHERE relname IN ('audit_log_mig_id_seq','audit_log_mig_id_key','page_views_mig_id_seq','page_views_mig_id_key','settings_mig_id_seq','settings_mig_id_key')")" = 0 ] \
    || fail "mig_id sequences or indexes remain ($side)"
done
src -c "INSERT INTO public.audit_log (message) VALUES ('after drop')" || fail "insert on Heroku failed after the drop"
app_dst -c "UPDATE public.orders SET status = 'paid' WHERE id = (SELECT min(id) FROM public.orders)" || fail "trigger insert on Render failed after the drop"
[ "$(app_dst -c "SELECT count(*) FROM public.customer_tags")" -gt 0 ] || fail "customer_tags lost"
pass "columns, sequences and indexes gone on both sides; writes still work"

if [ "$E2E_SUPERUSER" = yes ]; then
  step "remove_superuser.sh drops migration_super_user from Render"
  set +e; mig /opt/migrate/remove_superuser.sh --verify-only >/dev/null 2>&1; rc=$?; set -e
  [ $rc -eq 3 ] || fail "verify-only should report migration_super_user as a superuser (exit 3), got $rc"
  mig /opt/migrate/remove_superuser.sh --confirm 2>&1 | tee "${TMPDIR:-/tmp}/pgm-super.txt"
  grep -qF 'removed migration_super_user from Render' "${TMPDIR:-/tmp}/pgm-super.txt" || fail "remove_superuser.sh did not finish"
  [ "$(admin_dst -c "$super_role_q")" = none ] || fail "migration_super_user is still on the target"
  owners="$(admin_dst -c "SELECT string_agg(DISTINCT tableowner, ',') FROM ($migrated_tables_q) t")"
  [ "$owners" = migrator ] || fail "tables belong to $owners after removing the superuser, not migrator"
  app_dst -c "UPDATE public.orders SET status = 'shipped' WHERE id = (SELECT min(id) FROM public.orders)" \
    || fail "writes on Render failed after removing the superuser"
  mig /opt/migrate/remove_superuser.sh --verify-only >/dev/null || fail "verify-only should pass after the removal"
  mig /opt/migrate/remove_superuser.sh --confirm 2>&1 | grep -q 'nothing to remove' || fail "remove_superuser.sh is not idempotent"
  set +e; out="$(mig /opt/migrate/preflight.sh 2>&1)"; set -e
  grep -q "Remove Render superuser already dropped migration_super_user, so preflight won't create it again" <<<"$out" \
    || { echo "$out"; fail "preflight should refuse to create migration_super_user again"; }
  [ "$(admin_dst -c "$super_role_q")" = none ] || fail "preflight created migration_super_user again"
  pass "dropped; tables stay with migrator; preflight won't recreate it"
else
  step "remove_superuser.sh finds nothing to remove"
  mig /opt/migrate/remove_superuser.sh --confirm 2>&1 | grep -q 'no migration_super_user on Render: nothing to remove' \
    || fail "remove_superuser.sh should find no migration_super_user"
  pass "nothing to remove"
fi

step "nothing the operator downloads contains a secret"
if mig grep -rIl -e 'migrator-pass' -e 'super-pass' -e 'app:pass' -e 'app%3Apass' /var/lib/migrate; then
  fail "a file under /var/lib/migrate (fetched by fetch_artifacts.sh) contains a password"
fi
pass "no passwords under /var/lib/migrate"
