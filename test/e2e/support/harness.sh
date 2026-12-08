# shellcheck shell=bash disable=SC2034 # its settings are for migration_spec.sh
# The local harness of test/docker-compose.yml, for migration_spec.sh: its
# settings, and the commands the spec runs in its containers.

export SOURCE_PG_MAJOR="${SOURCE_PG_MAJOR:-16}"
export TARGET_PG_MAJOR="${TARGET_PG_MAJOR:-17}"
export MIGRATOR_USER="${MIGRATOR_USER:-root}"
export E2E_SUPERUSER="${E2E_SUPERUSER:-no}"
# Test-only: the verifier is scram_verifier("super-pass") from app/pgmigrate/vault.py, with a fixed salt.
export RENDER_SUPERUSER_PASSWORD=super-pass
export RENDER_SUPERUSER_VERIFIER='SCRAM-SHA-256$4096:cGctbWlncmF0ZS1lMmUhIQ==$NXctgxqlgiC+pV052fwoX0mhF6Hb8ZG+10cXggLHFAk=:dZ5gSlkUob4dv205WR+MiAEDqhD/MF2m7VWkqdEXTNg='
# The role the steps log in to Render as.
if [ "$E2E_SUPERUSER" = yes ]; then
  export TARGET_GRANT_REPLICA_ROLE=no
  STEP_ROLE=migration_super_user
else
  export TARGET_GRANT_REPLICA_ROLE=yes
  STEP_ROLE=migrator
fi
# pg_dump of the target's major, or the source's when the target is older.
PG_DUMP_MAJOR=$(( TARGET_PG_MAJOR > SOURCE_PG_MAJOR ? TARGET_PG_MAJOR : SOURCE_PG_MAJOR ))
# Every password in the harness, as an extended regular expression: no output
# and no file the operator downloads may show one.
PASSWORDS='migrator-pass|super-pass|app:pass|app%3Apass'

COMPOSE=(docker compose -f test/docker-compose.yml)

start_harness() {
  E2E_STATE="$(mktemp -d)"
  in_background clean_up clean_up_once_the_spec_ends
  "${COMPOSE[@]}" down -v --remove-orphans >/dev/null 2>&1 || true
  # Built with plain BuildKit, which takes the CA bundle as a secret directly.
  # Compose builds through bake, which won't read a file outside the project
  # unless granted --allow=fs.read, and `compose up --build` can't grant it.
  if ! docker build --progress=plain -f image/Dockerfile -t pg-migrate:test \
      --secret "id=ca,src=${CA_BUNDLE:-/etc/ssl/certs/ca-certificates.crt}" \
      --build-arg "BASE_IMAGE=${BASE_IMAGE:-}" --build-arg "GIT_SHA=${GIT_SHA:-test}" . >"$E2E_STATE/build.log" 2>&1; then
    tail -n 30 "$E2E_STATE/build.log" >&2
    return 1
  fi
  if ! "${COMPOSE[@]}" up -d --wait --quiet-pull >"$E2E_STATE/up.log" 2>&1; then
    tail -n 30 "$E2E_STATE/up.log" >&2
    return 1
  fi
}

stop_harness() {
  stop_background clean_up
  clean_up
}

# Stops the writers, and removes the containers unless KEEP=1.
clean_up() {
  stop_writer
  stop_background_lock_order_writers
  if [ "${KEEP:-0}" != 1 ]; then "${COMPOSE[@]}" down -v --remove-orphans >/dev/null 2>&1 || true; fi
  rm -rf "$E2E_STATE"
}

# A run that stops without AfterAll, as --fail-fast stops one at its first
# failure, still cleans up: once the spec's shell is gone.
clean_up_once_the_spec_ends() {
  while spec_running; do sleep 1; done
  clean_up
}

# ------------------------------------------------- the migration container

# sandbox COMMAND...: in the migration container, as MIGRATOR_USER (like
# `render sandboxes exec`).
sandbox() { "${COMPOSE[@]}" exec -T migrator "$@" </dev/null; }

# migrate [NAME=VALUE...] SCRIPT [ARG...]: a step's script from /opt/migrate,
# with its errors in its output.
migrate() {
  local env=()
  while [ $# -gt 0 ] && [[ "$1" == *=* ]]; do env+=("$1"); shift; done
  local script="$1"
  shift
  sandbox env "${env[@]}" "/opt/migrate/$script" "$@" 2>&1
}

# start_job [NAME=VALUE...] SCRIPT [ARG...]: starts a step as a detached job,
# as the app does (job.sh start). Quiet: a hook that writes to stderr fails.
start_job() {
  local env=() out
  while [ $# -gt 0 ] && [[ "$1" == *=* ]]; do env+=("$1"); shift; done
  out="$(migrate "${env[@]}" job.sh start "$@")" || { printf '%s\n' "$out" >&2; return 1; }
}

# lib SHELL-CODE: runs SHELL-CODE with the helpers of sandbox/lib.sh.
lib() { sandbox bash -c ". /opt/migrate/env.sh && $1"; }

# status_json [NAME=VALUE...] JQ-FILTER: the filter applied to status.sh --json.
status_json() {
  local env=()
  while [ $# -gt 1 ] && [[ "$1" == *=* ]]; do env+=("$1"); shift; done
  sandbox env "${env[@]}" /opt/migrate/status.sh --json | jq -rc "$1"
}

# json JQ-FILTER JSON
json() { jq -rc "$1" <<<"$2"; }

# artifact PATH: a file under /var/lib/migrate/artifacts, which the operator
# downloads; artifact_sha256 PATH: its sha256.
artifact() { sandbox cat "/var/lib/migrate/artifacts/$1"; }
artifact_sha256() { sandbox sha256sum "/var/lib/migrate/artifacts/$1" | cut -d' ' -f1; }
keys_plan() { artifact keys/plan.json | jq -rc "$1"; }

migrate_log() { sandbox cat /var/lib/migrate/logs/migrate.log; }
job_log() { sandbox /opt/migrate/job.sh log "$1" 0; }
watchdog_restarts() { sandbox cat /var/lib/migrate/state/watchdog.restarts; }

# The control database of the sandbox's Bucardo.
bucardo_psql() { sandbox psql -X -At -h /var/run/postgresql -U postgres -d bucardo -c "$1"; }

# Files under /var/lib/migrate, which fetch_artifacts.sh downloads, that
# contain a password.
files_with_a_password() {
  sandbox grep -rIlE -e "$PASSWORDS" /var/lib/migrate || [ $? = 1 ]
}

# ------------------------------------------------------------- databases

# psql_on SERVICE USER PASSWORD SQL...: each SQL in a -c of its own, on
# database app. With a PASSWORD, over TCP, as the app connects; without, as
# the server's superuser.
psql_on() {
  local service="$1" user="$2" password="$3" sql args=()
  shift 3
  for sql in "$@"; do args+=(-c "$sql"); done
  # Notices (such as "already exists, skipping") aren't errors.
  if [ -n "$password" ]; then
    "${COMPOSE[@]}" exec -T -e PGPASSWORD="$password" -e PGOPTIONS='-c client_min_messages=warning' "$service" \
      psql -X -q -v ON_ERROR_STOP=1 -At -h 127.0.0.1 -U "$user" -d app "${args[@]}" </dev/null
  else
    "${COMPOSE[@]}" exec -T -e PGOPTIONS='-c client_min_messages=warning' "$service" \
      psql -X -q -v ON_ERROR_STOP=1 -At -U "$user" -d app "${args[@]}" </dev/null
  fi
}
# Heroku as the app's role, and as Heroku itself (the admin), which sets the
# app role's CONNECTION LIMIT.
heroku_psql() { psql_on source app 'app:pass' "$@"; }
heroku_admin_psql() { psql_on source postgres '' "$@"; }
# Render as the app's role (migrator), as the role the steps log in as, and
# as the admin, standing in for Render support. With E2E_SUPERUSER=yes the
# steps log in as migration_super_user.
render_app_psql() { psql_on target migrator migrator-pass "$@"; }
if [ "$E2E_SUPERUSER" = yes ]; then
  render_psql() { psql_on target migration_super_user super-pass "$@"; }
else
  render_psql() { render_app_psql "$@"; }
fi
render_admin_psql() { psql_on target postgres '' "$@"; }
# The admin of the Render database whose app role lacks the grant.
nogrant_admin_psql() { psql_on target-nogrant postgres '' "$@"; }

superuser_is() { [ "$E2E_SUPERUSER" = "$1" ]; }
migrator_is_a_superuser_on_render() {
  [ "$(render_admin_psql "SELECT rolsuper FROM pg_roles WHERE rolname = 'migrator'")" = t ]
}
steps_log_in_as_a_superuser() {
  [ "$(render_psql "SELECT rolsuper FROM pg_roles WHERE rolname = current_user")" = t ]
}
steps_log_in_as_a_role_that_is_not_a_superuser() { ! steps_log_in_as_a_superuser; }

# Whether migration_super_user exists: "none", or "<rolsuper> <rolpassword>".
SUPER_ROLE_Q="SELECT coalesce(string_agg(rolsuper::text || ' ' || rolpassword, ','), 'none') FROM pg_authid WHERE rolname = 'migration_super_user'"
# The migrated tables: pg_tables rows that no extension owns. PostGIS's
# spatial_ref_sys (test/extensions) belongs to the superuser that created it.
MIGRATED_TABLES_Q="SELECT * FROM pg_tables t WHERE schemaname IN ('public','billing') AND NOT EXISTS (
  SELECT 1 FROM pg_depend d WHERE d.classid = 'pg_class'::regclass AND d.deptype = 'e'
    AND d.objid = format('%I.%I', t.schemaname, t.tablename)::regclass)"
# Every table on Heroku, schema-qualified.
HEROKU_TABLES_Q="SELECT quote_ident(schemaname)||'.'||quote_ident(tablename) FROM pg_tables WHERE schemaname IN ('public','billing') ORDER BY 1"

# table_digest PSQL TABLE: the table's row count and the md5 of its rows, in order.
table_digest() {
  "$1" "SELECT count(*) || ':' || coalesce(md5(string_agg(x::text, '|' ORDER BY x::text)), '') FROM $2 x"
}

# tables_that_differ TABLE...: each TABLE whose rows differ between Heroku and
# Render (read as the app's role there), with what each side has.
tables_that_differ() {
  local t a b
  for t in "$@"; do
    a="$(table_digest heroku_psql "$t")"
    b="$(table_digest render_app_psql "$t")"
    [ "$a" = "$b" ] || echo "$t: heroku=$a render=$b"
  done
}

# tables_still_differing_after SECONDS TABLE...: like tables_that_differ (as
# the role the steps log in as), giving Bucardo up to SECONDS to catch up.
tables_still_differing_after() {
  local seconds="$1" t a b
  shift
  for t in "$@"; do
    for _ in $(seq 1 "$seconds"); do
      a="$(table_digest heroku_psql "$t")"
      b="$(table_digest render_psql "$t")"
      [ "$a" != "$b" ] || break
      sleep 1
    done
    [ "$a" = "$b" ] || echo "$t: heroku=$a render=$b"
  done
}

# add_customer_on_heroku REF: a customer the app adds on Heroku, with
# external_ref REF, to see when it reaches Render.
add_customer_on_heroku() {
  heroku_psql "INSERT INTO public.customers (email, external_ref, name) VALUES ('$1@example.com', '$1', 'Customer $1')"
}

# customer_on_render REF SECONDS: "on Render" once the customer with
# external_ref REF has reached Render, or, after SECONDS, "not on Render after
# SECONDS s" and the end of Bucardo's and the watchdog's logs.
customer_on_render() {
  for _ in $(seq 1 "$2"); do
    if [ "$(render_psql "SELECT count(*) FROM public.customers WHERE external_ref = '$1'")" = 1 ]; then
      echo "on Render"
      return 0
    fi
    sleep 1
  done
  echo "not on Render after $2s"
  sandbox tail -n 10 /var/lib/migrate/logs/log.bucardo 2>&1 || true
  sandbox tail -n 5 /var/lib/migrate/state/watchdog.restarts 2>&1 || true
}

# wait_for_phase PHASE SECONDS: prints PHASE once status reports it; else,
# after SECONDS, or once Bucardo's runs fail ten times in a row, what status
# says instead.
wait_for_phase() {
  local want="$1" timeout="$2" waited=0 st phase bad=0
  while :; do
    st="$(sandbox /opt/migrate/status.sh --json)"
    phase="$(jq -r .phase <<<"$st")"
    if [ "$phase" = "$want" ]; then echo "$phase"; return 0; fi
    if jq -e '.errors | any(startswith("last Bucardo run failed"))' >/dev/null <<<"$st"; then bad=$((bad + 1)); else bad=0; fi
    if [ "$bad" -ge 10 ]; then
      echo "Bucardo runs keep failing:"
      jq -r '.errors[]' <<<"$st"
      return 0
    fi
    if [ "$waited" -ge "$timeout" ]; then
      echo "phase still '$phase' after ${timeout}s:"
      sandbox /opt/migrate/status.sh 2>&1 || true
      return 0
    fi
    sleep 3
    waited=$((waited + 3))
  done
}

# --------------------------------------------------------------- writers

# A writer that keeps changing Heroku: inserts, updates (firing the app's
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
write_forever() {
  while spec_running; do heroku_psql "$WRITE_SQL" >/dev/null 2>&1 || true; sleep 0.2; done
}
start_writer() { in_background writer write_forever; }
stop_writer() { stop_background writer; }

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
lock_in_the_other_order_forever() {
  while spec_running; do heroku_psql "$LOCK_ORDER_SQL" >/dev/null 2>&1 || true; done
}
start_lock_order_writers() {
  local n
  for n in 1 2 3 4; do in_background "lock_order_writer_$n" lock_in_the_other_order_forever; done
}
stop_background_lock_order_writers() {
  local n
  for n in 1 2 3 4; do stop_background "lock_order_writer_$n"; done
}
# Stops them, and waits for the rounds still running to end.
stop_lock_order_writers() { stop_background_lock_order_writers; sleep 6; }
heroku_deadlocks() { heroku_psql "SELECT deadlocks FROM pg_stat_database WHERE datname = current_database()"; }
