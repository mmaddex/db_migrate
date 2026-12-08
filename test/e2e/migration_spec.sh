# shellcheck shell=bash
# End-to-end spec of the /opt/migrate scripts, run against the local harness
# of test/docker-compose.yml: a Heroku-like source, a Render-like target (with
# and without the session_replication_role grant), and the migration image.
#
#   shellspec test/e2e/migration_spec.sh          build, run, tear down
#   KEEP=1 shellspec test/e2e/migration_spec.sh   leave the containers running
#
# Env: SOURCE_PG_MAJOR (Heroku, default 16), TARGET_PG_MAJOR (Render, default
# 17), MIGRATOR_USER (root|postgres), PG_IMAGE, BASE_IMAGE, CA_BUNDLE,
# GIT_SHA, E2E_SUPERUSER (yes|no, default no). Like the app, the spec always
# gives the sandbox a Render superuser password (RENDER_SUPERUSER_PASSWORD and
# its SCRAM verifier). With E2E_SUPERUSER=yes the app role (migrator) gets no
# grant, as on Render: preflight creates migration_super_user with that
# password, the spec runs the SQL preflight shows for Render support, every
# step then logs in as it, migrator can only read what they create, and
# cutover must give everything to migrator. With no, the app role can disable
# triggers and preflight must create nothing.
#
# The steps run in order, each from where the one before left the databases,
# so the run stops at the first failure (.shellspec: --fail-fast):
# preflight (blocked by the missing grant, then by tables without a key
# Bucardo can use; PostGIS's spatial_ref_sys, which the app role can't put
# triggers on, left out, and the SQL it shows for its custom SRID run on
# Render) -> keys.sh insert-only -> keys.sh add -> preflight passes -> schema
# -> copy_data (Bucardo's triggers, one snapshot, pg_dump | pg_restore, then
# the sync) -> an old row of the insert-only table changes -> reset_target ->
# copy_data stopping when Heroku rewrites a table mid-copy, and when Heroku's
# user has no connections to spare, then copying fewer tables at once under a
# connection limit and failing on a table, then again, trying a table whose
# connection Heroku refused -> build_indexes (detached job) -> watchdog
# restart -> Render outage while Bucardo starts, healed by start_sync, then by
# the watchdog -> writes during replication -> status with a locked table ->
# cutover -> verify -> cleanup_source -> keys.sh drop -> remove_superuser
# (drops migration_super_user with E2E_SUPERUSER=yes).

Include test/e2e/support/harness.sh

Describe "Migrating Heroku Postgres $SOURCE_PG_MAJOR to Render Postgres $TARGET_PG_MAJOR (exec as $MIGRATOR_USER, E2E_SUPERUSER=$E2E_SUPERUSER)"
  BeforeAll start_harness
  AfterAll stop_harness

  Describe 'The migration image'
    It "runs the steps as $MIGRATOR_USER, as a Render sandbox does"
      When call sandbox id -un
      The output should eq "$MIGRATOR_USER"
    End

    It 'records the commit it was built from'
      When call sandbox cat /opt/migrate/image.env
      The output should have line "IMAGE_REVISION=${GIT_SHA:-test}"
    End
  End

  # ----------------------------------------------------------- preflight

  Describe "Preflight, on a Render database where migrator can't SET session_replication_role"
    BeforeAll 'capture preflight migrate RENDER_DATABASE_URL=postgresql://migrator:migrator-pass@target-nogrant:5432/app preflight.sh'

    It 'fails'
      Assert failed preflight
    End

    It "blocks: the migration runs as migration_super_user, which isn't a superuser yet"
      The variable preflight should match regex 'BLOCKER: the Render role migrator cannot SET session_replication_role = replica .* so the migration runs as migration_super_user, whose password only this app has, but it isn.t a superuser yet'
    End

    It 'shows the SQL that makes it one, for Render support'
      The variable preflight should include '`ALTER USER migration_super_user WITH SUPERUSER;`'
    End

    It 'no longer asks people to create the user'
      The variable preflight should not include 'CREATE USER'
    End

    It 'says it created migration_super_user'
      The variable preflight should match regex 'INFO: *created the Render role migration_super_user'
    End

    It "creates it from the password's SCRAM verifier, so the password never reaches the server"
      When call nogrant_admin_psql "$SUPER_ROLE_Q"
      The output should eq "false $RENDER_SUPERUSER_VERIFIER"
    End

    It 'shows neither the password nor its verifier'
      The variable preflight should not include "$RENDER_SUPERUSER_PASSWORD"
      The variable preflight should not include "$RENDER_SUPERUSER_VERIFIER"
    End

    # That SQL is for Render support: Run it for me mustn't offer it. (It may
    # offer other SQL, such as the custom SRIDs'.)
    It "doesn't offer that SQL to Run it for me"
      When call sandbox jq -r '.[].sql' /var/lib/migrate/artifacts/fixes/fixes.json
      The status should be success
      The output should not have line 'ALTER USER migration_super_user WITH SUPERUSER;'
    End
  End

  Describe 'Preflight, on the Render database the steps log in to as migration_super_user'
    Skip if 'E2E_SUPERUSER=no' superuser_is no
    BeforeAll 'capture preflight migrate preflight.sh'
    sql_for_render_support() { grep -o '`ALTER USER [^`]*`' <<<"$preflight" | tr -d '`'; }

    It 'fails until migration_super_user is a superuser'
      Assert failed preflight
    End

    It 'creates migration_super_user, not yet a superuser'
      When call render_admin_psql "$SUPER_ROLE_Q"
      The output should eq "false $RENDER_SUPERUSER_VERIFIER"
    End

    It 'shows Render support the SQL that makes it one'
      When call sql_for_render_support
      The output should eq 'ALTER USER migration_super_user WITH SUPERUSER;'
    End

    It 'makes it one when Render support (the admin) runs that SQL'
      When call render_admin_psql "$(sql_for_render_support)" "SELECT rolsuper FROM pg_roles WHERE rolname = 'migration_super_user'"
      The output should eq t
    End
  End

  Describe 'Preflight, with tables that lack a key Bucardo can use, and a view on an extension Render lacks'
    preflight_with_a_view_on_a_heroku_only_extension() {
      heroku_psql "CREATE VIEW public.heroku_only_v AS SELECT heroku_ext.pgm_heroku_only() AS v"
      capture preflight migrate preflight.sh
      heroku_psql "DROP VIEW public.heroku_only_v"
      remember blocked_preflight "$preflight"
      add_sha="$(keys_plan .add_sha)"
    }
    BeforeAll preflight_with_a_view_on_a_heroku_only_extension

    It 'fails'
      Assert failed preflight
    End

    It 'blocks on pgm_heroku_only, naming the view that uses it'
      The variable preflight should match regex "BLOCKER: extension pgm_heroku_only isn't available on Render, and public,billing use it: view public\.heroku_only_v\. "
    End

    It 'warns that the view uses pgm_heroku_only'
      The variable preflight should match regex "WARN: *extension pgm_heroku_only isn't available on Render\. USED by public,billing \(view public\.heroku_only_v\): Load schema would fail without it"
    End

    It 'blocks on public.audit_log and public.settings, which have no primary key'
      The variable preflight should match regex 'BLOCKER: tables without a primary key.*public\.audit_log, public\.settings\.'
    End

    It "doesn't block on public.customer_tags, whose unique index Bucardo can use"
      The variable preflight should not match regex 'BLOCKER: tables without a primary key.*customer_tags'
      The variable preflight should match regex 'INFO:.*public\.customer_tags has no primary key; Bucardo will use its unique index public\.customer_tags_uq \(customer_id, tag\)'
    End

    It 'warns that some rows of public.settings have NULL in the unique index Bucardo would use'
      The variable preflight should match regex 'WARN:.*public\.settings: Bucardo would use its unique index public\.settings_name_idx, but some rows have NULL in \(name\)'
    End

    # The seed database is about 23 MB and the keys need under 100 kB: less
    # than KEYS_DISK_WARN_PERCENT's default 5%, so INFO, not WARN.
    It 'estimates the free disk the replication keys need on Heroku, as INFO under KEYS_DISK_WARN_PERCENT'
      The variable preflight should match regex 'INFO:.*adding the replication keys needs up to about [0-9.]* [kMG]B of free disk on Heroku \(public\.audit_log [0-9.]* [kMG]B, public\.settings [0-9.]* [kMG]B\), less than KEYS_DISK_WARN_PERCENT \(5%\) of the database'
    End

    It 'shows no password'
      The variable preflight should not match regex "$PASSWORDS"
    End

    Describe 'writes the plan of keys.sh'
      It 'for public.audit_log and public.settings'
        When call keys_plan '[.tables[].table] | join(",")'
        The output should eq 'public.audit_log,public.settings'
      End

      It 'with the free disk each needs'
        When call keys_plan '.disk_needed != null and all(.tables[]; .disk_needed != null)'
        The output should eq true
      End

      It "with add_keys.sql's sha256"
        When call keys_plan .add_sha
        The output should eq "$(artifact_sha256 keys/add_keys.sql)"
      End

      It "with the database's size, and no warning about the disk"
        When call keys_plan '{disk_warn, database_size_known: (.database_size != null)}'
        The output should eq '{"disk_warn":false,"database_size_known":true}'
      End
    End

    Describe 'keys.sh plan, with KEYS_DISK_WARN_PERCENT'
      It 'warns about the free disk at 0'
        When call migrate KEYS_DISK_WARN_PERCENT=0 keys.sh plan
        The status should be success
        The output should match regex "^WARN: adding the replication keys needs up to about .*, plus room for the WAL it writes\. The database is [0-9.]* [kMG]B: check that the Heroku plan's storage limit \(heroku pg:info\) leaves room for both$"
      End

      It 'says so in plan.json'
        When call keys_plan .disk_warn
        The output should eq true
      End

      It "doesn't change the SQL's hash"
        When call keys_plan .add_sha
        The output should eq "$add_sha"
      End

      It 'refuses 5%'
        When call migrate KEYS_DISK_WARN_PERCENT=5% keys.sh plan
        The status should be failure
        The output should include 'KEYS_DISK_WARN_PERCENT must be a percentage like 5 or 2.5'
      End
    End
  End

  Describe 'keys.sh insert-only'
    # page_views: no key, and only inserts. settings gets one update, so
    # Heroku's statistics rule it out.
    an_insert_only_table_and_an_update() {
      heroku_psql "CREATE TABLE public.page_views (at timestamptz NOT NULL DEFAULT now(), path text NOT NULL)" \
        "INSERT INTO public.page_views (path) SELECT '/p/' || g FROM generate_series(1, 200) g" \
        "UPDATE public.settings SET value = value WHERE name = 'setting_1'"
      # A session's counts reach pg_stat_all_tables when it ends, a moment later.
      wait_until 10 heroku_counted_an_update_of_settings || true
    }
    heroku_counted_an_update_of_settings() {
      [ "$(heroku_psql "SELECT n_tup_upd FROM pg_stat_all_tables WHERE relid = 'public.settings'::regclass")" -gt 0 ]
    }
    BeforeAll an_insert_only_table_and_an_update

    It "refuses a table Heroku doesn't have"
      When call migrate keys.sh insert-only public.nope
      The status should be failure
      The output should include 'Heroku has no table public.nope'
    End

    It 'refuses a table that has a key'
      When call migrate keys.sh insert-only public.customer_tags
      The status should be failure
      The output should include "public.customer_tags doesn't need a replication key"
    End

    It 'chooses page_views, but not settings, which Heroku has counted an update of'
      When call migrate keys.sh insert-only public.page_views settings
      The status should be success
      The output should match regex '^INFO: public\.page_views: insert-only: its SQL adds the key without the backfill\. Heroku has counted [0-9]* insert\(s\) and no updates or deletes on it since'
      The output should match regex '^WARN: public\.settings: chosen insert-only, but Heroku has counted [1-9][0-9]* update\(s\) and 0 delete\(s\) on it since .*, so its SQL fills the key on every row like the others$'
    End

    It 'plans the backfill for every table but page_views'
      When call keys_plan '[.tables[] | "\(.table)=\(.mode)"] | join(" ")'
      The output should eq 'public.audit_log=backfill public.page_views=insert-only public.settings=backfill'
    End

    It 'lists the tables chosen'
      When call artifact keys/insert_only.txt
      The line 1 of output should eq public.page_views
      The line 2 of output should eq public.settings
      The lines of output should eq 2
    End

    It "writes SQL that indexes page_views' key without filling it, and fills settings'"
      When call artifact keys/add_keys.sql
      The output should not include "'public.page_views', 'mig_id'"
      The output should have line 'CREATE UNIQUE INDEX CONCURRENTLY IF NOT EXISTS page_views_mig_id_key ON public.page_views (mig_id);'
      The output should include "'public.settings', 'mig_id'"
    End

    It "puts that SQL's sha256 in plan.json"
      When call keys_plan .add_sha
      The output should eq "$(artifact_sha256 keys/add_keys.sql)"
    End
  End

  Describe "PostGIS's spatial_ref_sys"
    # The stand-in (test/extensions) lives in public, and the platform's
    # superuser owns it: the app role can't put Bucardo's triggers on it.
    the_custom_srid_warning() {
      blocked_preflight="$(recall blocked_preflight)"
      srid_warning="$(grep "WARN: *Heroku's public.spatial_ref_sys" <<<"$blocked_preflight" || true)"
      srid_sql="$(grep -o "WARN: *Heroku's public.spatial_ref_sys .*" <<<"$blocked_preflight" | grep -o '`[^`]*`' | tr -d '`' || true)"
      srid_sha="$(printf '%s' "$srid_sql" | sha256sum | cut -d' ' -f1)"
      saved_srid_sql="/var/lib/migrate/artifacts/fixes/$srid_sha.sql"
    }
    BeforeAll the_custom_srid_warning

    It "can't get triggers from the app role on Heroku"
      When call heroku_psql "SELECT has_table_privilege('public.spatial_ref_sys', 'TRIGGER')"
      The output should eq f
    End

    It "doesn't block preflight"
      The variable blocked_preflight should not include 'cannot create triggers'
    End

    It "isn't replicated: Load schema's CREATE EXTENSION creates it on Render"
      The variable blocked_preflight should match regex 'INFO: *not replicated, because an extension owns them and Load schema.s CREATE EXTENSION creates them on Render: public\.spatial_ref_sys \(postgis\)$'
    End

    It "has a custom SRID on Heroku that Render lacks, which preflight warns of"
      The variable srid_warning should match regex "WARN: *Heroku's public\.spatial_ref_sys has 1 custom SRID\(s\) that didn't come with PostGIS, and Render lacks them: 910001\. "
    End

    It 'comes with SQL that adds the SRID on Render'
      The variable srid_sql should start with 'CREATE SCHEMA IF NOT EXISTS "public"; CREATE EXTENSION IF NOT EXISTS "postgis" WITH SCHEMA "public"; INSERT INTO public.spatial_ref_sys '
    End

    # Who can run it: the steps' superuser if they log in as one (Run it for
    # me), else Render support. The database's own user can't write to the table.
    It 'says Run it for me runs that SQL as migration_super_user'
      Skip if 'E2E_SUPERUSER=no' superuser_is no
      The variable srid_warning should include "\` Run it for me runs it as migration_super_user, a superuser. Run as the Render database's own user, it may fail with permission denied for table spatial_ref_sys."
    End

    It 'says to ask Render support if Render refuses that SQL'
      Skip if 'E2E_SUPERUSER=yes' superuser_is yes
      The variable srid_warning should include '` If Render answers permission denied for table spatial_ref_sys, ask Render support to run it.'
    End

    # The app role may create the stand-in (it's trusted), but what its script
    # creates belongs to the bootstrap superuser, so the INSERT is refused, all
    # of it rolls back, and the warning says to ask Render support. (On a PG
    # 14 target the grant makes migrator a superuser; see target/01_setup.sh.)
    Describe 'SQL, run as migrator'
      Skip if 'migrator is a superuser on Render (a Postgres 14 target)' migrator_is_a_superuser_on_render

      It 'is refused'
        When call render_app_psql "$srid_sql"
        The status should be failure
        The error should include 'permission denied for table spatial_ref_sys'
      End

      It 'leaves no PostGIS behind'
        When call render_admin_psql "SELECT count(*) FROM pg_extension WHERE extname = 'postgis'"
        The output should eq 0
      End
    End

    # Run it for me: preflight saved that SQL for fix.sh under its hash, and
    # nothing only Render support can run. fix.sh runs it as [render] in one
    # transaction: as a superuser it adds the SRID; as migrator it's refused
    # like above and leaves nothing behind.
    Describe 'SQL, offered to Run it for me (fix.sh)'
      offered_sql() { artifact fixes/fixes.json | jq -r --arg s "$1" '.[] | select(.sha == $s) | .db + " " + .sql'; }

      It 'is saved under its sha256, to run on Render'
        When call offered_sql "$srid_sha"
        The output should eq "render $srid_sql"
      End

      It "isn't run without --confirm"
        When call migrate fix.sh run --expect "$srid_sha"
        The status should be failure
        The output should include 'this changes a database; rerun with --confirm'
      End

      It "isn't run for SQL preflight didn't offer"
        When call migrate fix.sh run --confirm --expect "$(printf 'f%.0s' $(seq 64))"
        The status should be failure
        The output should include "the latest preflight doesn't offer this SQL"
        The output should not match regex "$PASSWORDS"
      End

      # (Before the run that succeeds: fix.sh removes the file once its SQL has run.)
      Describe 'from a saved file whose content no longer has its hash'
        change_the_saved_sql() { sandbox bash -c "cp -p '$saved_srid_sql' '$saved_srid_sql.orig' && printf ' SELECT 1;' >>'$saved_srid_sql'"; }
        restore_the_saved_sql() { sandbox bash -c "mv '$saved_srid_sql.orig' '$saved_srid_sql'"; }
        BeforeAll change_the_saved_sql
        AfterAll restore_the_saved_sql

        It "isn't run"
          When call migrate fix.sh run --confirm --expect "$srid_sha"
          The status should be failure
          The output should match regex "the saved SQL's sha256 is [0-9a-f]*, not $srid_sha"
          The output should not match regex "$PASSWORDS"
        End
      End

      Describe "as $STEP_ROLE, a superuser"
        Skip if "the steps log in as a role that isn't a superuser" steps_log_in_as_a_role_that_is_not_a_superuser

        It 'adds the SRID on Render'
          When call migrate fix.sh run --confirm --expect "$srid_sha"
          The status should be success
          The output should match regex '^INSERT 0 1'
          The output should include '=== Render: done'
          The output should not match regex "$PASSWORDS"
        End

        It 'leaves SRID 910001 on Render'
          When call render_psql "SELECT count(*) FROM public.spatial_ref_sys WHERE srid = 910001"
          The output should eq 1
        End

        It "isn't run twice without a preflight in between"
          When call migrate fix.sh run --confirm --expect "$srid_sha"
          The status should be failure
          The output should include "the latest preflight doesn't offer this SQL"
        End
      End

      Describe "as $STEP_ROLE, which isn't a superuser"
        Skip if 'the steps log in as a superuser' steps_log_in_as_a_superuser

        It 'is refused, and says to ask Render support'
          When call migrate fix.sh run --confirm --expect "$srid_sha"
          The status should be failure
          The output should include 'permission denied for table spatial_ref_sys'
          The output should include 'ask Render support to run the SQL'
          The output should not match regex "$PASSWORDS"
        End

        It 'leaves no PostGIS behind'
          When call render_admin_psql "SELECT count(*) FROM pg_extension WHERE extname = 'postgis'"
          The output should eq 0
        End
      End
    End

    It 'has the custom SRID on Render once Render support runs that SQL, which can run twice'
      When call render_admin_psql "$srid_sql" "$srid_sql" "SELECT auth_name || ' ' || srtext FROM public.spatial_ref_sys WHERE srid = 910001"
      The output should eq "pgm LOCAL_CS[\"pg-migrate's test grid\"]"
    End
  End

  Describe 'keys.sh add'
    BeforeAll 'add_sha="$(keys_plan .add_sha)"'

    It "won't run without --confirm"
      When call migrate keys.sh add
      The status should be failure
      The output should include "this changes Heroku's tables; rerun with --confirm"
    End

    It 'refuses SQL other than the SQL the runbook showed'
      When call migrate keys.sh add --confirm --expect "$(printf '0%.0s' $(seq 64))"
      The status should be failure
      The output should include 'differs from the SQL the runbook showed'
    End

    It 'changes nothing when it refuses'
      When call heroku_psql "SELECT count(*) FROM pg_attribute WHERE attrelid = 'public.audit_log'::regclass AND attname = 'mig_id'"
      The output should eq 0
    End

    Describe 'with --confirm and the sha256 of the SQL the runbook showed'
      BeforeAll 'capture keys migrate keys.sh add --confirm --expect "$add_sha"'

      It 'adds the replication keys'
        Assert succeeded keys
        The variable keys should include '=== Heroku: done'
        The variable keys should include 'replication keys added to: public.audit_log, public.page_views, public.settings'
      End

      It 'builds their unique indexes without locking the tables'
        The variable keys should include 'CREATE UNIQUE INDEX CONCURRENTLY IF NOT EXISTS audit_log_mig_id_key ON public.audit_log (mig_id);'
      End

      It 'fills the key of every row, a page at a time, then vacuums'
        The variable keys should include "CALL pg_temp.pgm_fill_pages('public.audit_log', 'mig_id', 'public.audit_log_mig_id_seq', 0, "
        The variable keys should include 'NOTICE:  public.audit_log: 500 row(s) filled'
        The variable keys should include 'NOTICE:  public.settings: 51 row(s) filled'
        The variable keys should include 'VACUUM public.audit_log'
      End

      It 'fills the rows the app updated during the backfill'
        The variable keys should include 'NOTICE:  public.audit_log: 0 row(s) the app updated during the backfill, now filled too'
      End

      It "doesn't fill page_views, which is insert-only"
        The variable keys should not match regex 'public\.page_views: .*row\(s\)'
      End
    End

    Describe 'leaves each table it filled'
      Parameters
        audit_log
        settings
      End

      It "with $1.mig_id filled and unique"
        When call heroku_psql "SELECT count(*) - count(mig_id), count(*) - count(DISTINCT mig_id) FROM public.$1"
        The output should eq '0|0'
      End

      It "with a valid unique index on $1.mig_id"
        When call heroku_psql "SELECT indisvalid FROM pg_index WHERE indexrelid = 'public.${1}_mig_id_key'::regclass"
        The output should eq t
      End
    End

    It 'gives new rows a mig_id from its default'
      When call heroku_psql "INSERT INTO public.audit_log (message) VALUES ('after keys')" "SELECT mig_id IS NOT NULL FROM public.audit_log WHERE message = 'after keys'"
      The output should eq t
    End

    Describe 'leaves page_views, which is insert-only,'
      It 'with no mig_id in its old rows'
        When call heroku_psql "SELECT count(*) - count(mig_id) FROM public.page_views"
        The output should eq 200
      End

      It 'with a valid unique index on mig_id'
        When call heroku_psql "SELECT indisvalid FROM pg_index WHERE indexrelid = 'public.page_views_mig_id_key'::regclass"
        The output should eq t
      End

      It 'with mig_id marked as an insert-only key'
        When call heroku_psql "SELECT col_description('public.page_views'::regclass, attnum) LIKE 'pg-migrate replication key, insert-only:%' FROM pg_attribute WHERE attrelid = 'public.page_views'::regclass AND attname = 'mig_id'"
        The output should eq t
      End

      It 'giving new rows a mig_id'
        When call heroku_psql "INSERT INTO public.page_views (path) VALUES ('/after-keys')" "SELECT mig_id IS NOT NULL FROM public.page_views WHERE path = '/after-keys'"
        The output should eq t
      End
    End

    It 'does nothing when run again'
      When call migrate keys.sh add --confirm
      The status should be success
      The output should include 'no table needs a replication key'
    End
  End

  # An index a failed CREATE INDEX CONCURRENTLY left invalid on Heroku, as a
  # schema migration can. pg_dump leaves it out, so Render never gets it: the
  # index checks in Build indexes and Cut over must ignore it.
  Describe 'A unique index on orders.status, built concurrently on Heroku'
    It 'fails'
      When call heroku_psql "CREATE UNIQUE INDEX CONCURRENTLY orders_status_uq ON public.orders (status)"
      The status should be failure
      The error should include 'could not create unique index'
    End

    It 'leaves public.orders_status_uq invalid'
      When call heroku_psql "SELECT indisvalid FROM pg_index WHERE indexrelid = 'public.orders_status_uq'::regclass"
      The output should eq f
    End
  End

  Describe 'Preflight, once every table has a key Bucardo can use'
    BeforeAll 'capture preflight migrate preflight.sh'

    It 'passes'
      Assert succeeded preflight
    End

    It 'records that it passed'
      When call json .status "$(artifact preflight.json)"
      The output should eq pass
    End

    It 'has Bucardo use the key pg-migrate added to audit_log'
      The variable preflight should match regex 'INFO:.*public\.audit_log has no primary key; Bucardo will use the replication key pg-migrate added, public\.audit_log_mig_id_key \(mig_id\)'
    End

    It "has Bucardo use page_views' insert-only key"
      The variable preflight should match regex 'INFO:.*public\.page_views has no primary key; Bucardo will use the replication key pg-migrate added, public\.page_views_mig_id_key \(mig_id\), added insert-only'
    End

    It 'warns of the index that is invalid on Heroku'
      The variable preflight should match regex "WARN: *invalid index\(es\) on Heroku, left by a failed CREATE INDEX CONCURRENTLY or REINDEX CONCURRENTLY: public\.orders_status_uq\. "
    End

    It 'warns of the colon in the password, of heroku_ext, and of materialized views'
      The variable preflight should match regex 'WARN:.*password'
      The variable preflight should match regex 'WARN:.*heroku_ext'
      The variable preflight should match regex 'WARN:.*materialized views'
    End

    It 'warns that Load schema skips pgm_heroku_only, which nothing uses now'
      The variable preflight should match regex "WARN: *extension pgm_heroku_only isn't available on Render\. NOT USED by anything in public,billing: Load schema skips it\."
      The variable preflight should not include 'USED by public,billing ('
    End

    It 'has Load schema install seg before pgm_needs_seg, which requires it, and not pgm_heroku_only'
      The variable preflight should match regex 'INFO: *Load schema installs these extensions on Render: .*\bseg, .*pgm_needs_seg'
      The variable preflight should not match regex 'INFO: *Load schema installs these extensions on Render: .*pgm_heroku_only'
    End

    It 'finds the custom SRID on Render, and no longer warns of it'
      The variable preflight should not match regex 'WARN:.*custom SRID'
      The variable preflight should match regex "INFO: *Render has the custom SRIDs in Heroku's public\.spatial_ref_sys: 910001$"
    End

    It "picks pg_dump $PG_DUMP_MAJOR"
      The variable preflight should match regex "INFO:    schema\.sh and copy_data\.sh will use pg_dump and pg_restore $PG_DUMP_MAJOR\$"
    End

    # The seed is small: no table is larger than the smallest automatic chunk.
    It "shows Copy data's plan, which splits no table"
      The variable preflight should match regex 'INFO: +Copy data with COPY_JOBS=4: [0-9]+ table\(s\), .*; the largest, public\.[a-z_]+, is .*\. No table is larger than a chunk \(1024 MB, COPY_CHUNK_MB=auto\), so none is split; 4 job\(s\) copy [0-9]+ item\(s\), largest first$'
    End

    It 'has the steps log in as migration_super_user, and cutover give what they create to migrator'
      Skip if 'E2E_SUPERUSER=no' superuser_is no
      The variable preflight should match regex 'INFO:.*steps log in to Render as migration_super_user.*cutover gives everything they create to migrator'
    End

    It 'creates no migration_super_user, as migrator can disable triggers'
      Skip if 'E2E_SUPERUSER=yes' superuser_is yes
      When call render_admin_psql "$SUPER_ROLE_Q"
      The output should eq none
    End
  End

  # --------------------------------------------------------------- schema

  Describe 'schema.sh'
    BeforeAll 'capture schema migrate schema.sh'

    It 'loads the schema'
      Assert succeeded schema
    End

    It "dumps it with pg_dump $PG_DUMP_MAJOR"
      The variable schema should match regex "with pg_dump $PG_DUMP_MAJOR\$"
    End

    deferred_indexes() { artifact schema/indexes.sql | grep -c '^CREATE'; }

    It 'defers at least 10 indexes to Build indexes'
      When call deferred_indexes
      The output should satisfy at_least 10
    End

    It "doesn't create a deferred index on Render"
      When call render_psql "SELECT count(*) FROM pg_indexes WHERE indexname = 'orders_customer_id_idx'"
      The output should eq 0
    End

    Describe 'keeps the indexes of foreign keys and Bucardo'
      Parameters
        public.customers_external_ref_idx
        public.audit_log_mig_id_key
        public.customer_tags_uq
        public.page_views_mig_id_key
        public.settings_mig_id_key
      End

      It "lists $1 in indexes_kept.txt"
        When call artifact schema/indexes_kept.txt
        The output should have line "$1"
      End

      It "creates $1 on Render"
        When call render_psql "SELECT count(*) FROM pg_indexes WHERE schemaname || '.' || indexname = '$1'"
        The output should eq 1
      End
    End

    It "gives Render mig_id's default"
      When call render_psql "SELECT pg_get_expr(d.adbin, d.adrelid) FROM pg_attrdef d JOIN pg_attribute a ON a.attrelid = d.adrelid AND a.attnum = d.adnum WHERE d.adrelid = 'public.audit_log'::regclass AND a.attname = 'mig_id'"
      The output should eq "nextval('audit_log_mig_id_seq'::regclass)"
    End

    It 'creates the extensions, seg before pgm_needs_seg, which requires it, and heroku_ext'
      When call render_psql "SELECT count(*) FROM pg_extension WHERE extname IN ('pgcrypto','citext','pg_trgm','seg','pgm_needs_seg')" "SELECT count(*) FROM pg_namespace WHERE nspname = 'heroku_ext'"
      The line 1 of output should eq 5
      The line 2 of output should eq 1
    End

    Describe 'skips pgm_heroku_only, which Render lacks and nothing uses,'
      It 'with a warning'
        The variable schema should match regex "WARN extension pgm_heroku_only isn't available on Render\. NOT USED by anything in public,billing: skipped it"
      End

      It 'noted in extensions.sql'
        When call artifact schema/extensions.sql
        The output should match regex "^-- skipped: pgm_heroku_only isn't available on Render, and nothing in public,billing uses it"
      End

      It 'leaving it off Render'
        When call render_psql "SELECT count(*) FROM pg_extension WHERE extname = 'pgm_heroku_only'"
        The output should eq 0
      End
    End

    It "gives the tables to $STEP_ROLE, the role the steps log in as"
      When call render_psql "SELECT string_agg(DISTINCT tableowner, ',') FROM ($MIGRATED_TABLES_Q) t"
      The output should eq "$STEP_ROLE"
    End

    It 'stops keys.sh add, now that the schema is loaded'
      When call migrate keys.sh add --confirm
      The status should be failure
      The output should include 'the schema was already loaded into Render'
    End

    It 'does nothing when run again'
      Assert succeeds migrate schema.sh
    End

    Describe 'lets migrator, the app role, read what it loaded but not change it'
      Skip if 'E2E_SUPERUSER=no' superuser_is no
      # Every table, view and materialized view (unpopulated until cutover,
      # so checked by privilege) and every sequence: SELECT, and nothing that
      # writes. Prints the count of relations without SELECT, then of those
      # with a privilege that writes.
      migrators_table_privileges() {
        render_admin_psql "SELECT count(*) FILTER (WHERE NOT has_table_privilege('migrator', c.oid, 'SELECT')) || ' ' ||
            count(*) FILTER (WHERE has_table_privilege('migrator', c.oid, 'INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER'))
          FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
          WHERE n.nspname IN ('public','billing','heroku_ext') AND c.relkind IN ('r','p','v','m','f')"
      }
      migrators_sequence_privileges() {
        render_admin_psql "SELECT count(*) FILTER (WHERE NOT has_sequence_privilege('migrator', c.oid, 'SELECT')) || ' ' ||
            count(*) FILTER (WHERE has_sequence_privilege('migrator', c.oid, 'USAGE,UPDATE'))
          FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
          WHERE n.nspname IN ('public','billing','heroku_ext') AND c.relkind = 'S'"
      }
      # USAGE on every schema, CREATE on none.
      migrators_schema_privileges() {
        render_admin_psql "SELECT bool_and(has_schema_privilege('migrator', nspname, 'USAGE')) || ' ' || bool_or(has_schema_privilege('migrator', nspname, 'CREATE'))
          FROM pg_namespace WHERE nspname IN ('billing','heroku_ext')"
      }

      It 'says so'
        The variable schema should include 'migrator can now read the migrated tables (read-only)'
      End

      It 'with SELECT on every table and view, and nothing that writes'
        When call migrators_table_privileges
        The output should eq '0 0'
      End

      It 'with SELECT on every sequence, and neither USAGE nor UPDATE'
        When call migrators_sequence_privileges
        The output should eq '0 0'
      End

      It 'with USAGE on the schemas, and no CREATE'
        When call migrators_schema_privileges
        The output should eq 'true false'
      End

      Describe 'before cutover, migrator'
        Parameters
          public.orders
          billing.invoices
          public.order_tokens
          billing.invoice_number_seq
        End

        It "reads $1"
          When call render_app_psql "SELECT count(*) FROM $1"
          The output should match regex '^[0-9]+$'
        End
      End

      Describe "before cutover, migrator can't"
        Parameters
          "INSERT INTO public.products (sku, title, price_cents) VALUES ('SKU-RO', 'read-only', 1)"
          "DELETE FROM billing.invoices"
          "SELECT nextval('billing.invoice_number_seq')"
          "CREATE TABLE billing.probe (id int)"
        End

        It "$1"
          When call render_app_psql "$1"
          The status should be failure
          The error should include 'permission denied'
        End
      End
    End
  End

  # ------------------------------------------------------ first sync run

  Describe 'copy_data.sh, with writes running, some locking tables in the opposite order to Bucardo, and tables over 1 MB copied in chunks'
    copy_while_writers_run() {
      start_writer
      start_lock_order_writers
      sleep 2
      deadlocks_before="$(heroku_deadlocks)"
      # Chunks of 1 MB: the seed's larger tables (orders, order_items, events)
      # are copied in ranges of their blocks while the writers insert into them.
      capture copy migrate COPY_CHUNK_MB=1 copy_data.sh --jobs 3
      stop_lock_order_writers
      deadlocks_after="$(heroku_deadlocks)"
      copy_log="$(migrate_log)"
      split_tables="$(grep -oE 'copied public\.[a-z_]+ in [0-9]+s, in [0-9]+ chunks' <<<"$copy_log" | cut -d' ' -f2 | sort -u || true)"
      remember split_tables "$split_tables"
    }
    BeforeAll copy_while_writers_run
    # The steps of the copy in the order it logged them.
    steps_of_the_copy() {
      grep -o -e 'Bucardo is configured' -e 'snapshot [0-9A-Fa-f-]* exported on Heroku' -e 'copied [0-9]* table(s) in' \
        -e 'Bucardo is running sync' <<<"$copy_log" \
        | sed -E 's/^snapshot [0-9A-Fa-f-]+ /snapshot /; s/^copied [0-9]+ .*/copied/' | uniq | paste -sd'|' -
    }

    It 'copies the data'
      Assert succeeded copy
    End

    It 'has Bucardo add its triggers on Heroku one table at a time'
      The variable copy_log should include 'Bucardo adds its triggers on Heroku one table at a time'
    End

    It 'so no deadlock with the writers that lock tables in the other order'
      The variable deadlocks_after should eq "$deadlocks_before"
    End

    It 'puts the sync on its full relgroup, and removes the stage relgroup'
      When call bucardo_psql "SELECT s.herd || ' ' || (SELECT count(*) FROM bucardo.herd WHERE name = 'migrate_test_stage') FROM bucardo.sync s WHERE s.name = 'migrate_test'"
      The output should eq 'migrate_test 0'
    End

    # The order that loses no write: Bucardo's triggers, then the snapshot
    # every pg_dump reads from, then the copy, then Bucardo, which replays the
    # rest.
    It "adds Bucardo's triggers, then exports one snapshot, then copies, then starts Bucardo"
      When call steps_of_the_copy
      The output should eq 'Bucardo is configured|snapshot exported on Heroku|copied|Bucardo is running sync'
    End

    It 'copies public.orders'
      The variable copy_log should include 'copied public.orders in'
    End

    It 'starts the sync with onetimecopy off, so Bucardo copies no data itself'
      When call bucardo_psql "SELECT onetimecopy FROM bucardo.sync WHERE name = 'migrate_test'"
      The output should eq 0
    End

    It 'logs its plan: the tables larger than a chunk split into chunks'
      The variable copy_log should match regex 'copy plan: [0-9]+ table\(s\), .*; the largest, [a-z_.]+, is .*\. [0-9]+ table\(s\) larger than a chunk \(1024 kB, COPY_CHUNK_MB=1\) are split into [0-9]+ chunks; 3 job\(s\) copy [0-9]+ item\(s\), largest first'
    End

    It 'copies tables in chunks'
      The variable split_tables should be present
    End

    It 'copies each of them in ranges of blocks read from the snapshot, the last with no end, and not with pg_restore'
      for table in $split_tables; do
        t="${table//./\\.}"
        parts="$(grep -oE "copied $t in [0-9]+s, in [0-9]+ chunks" <<<"$copy_log" | grep -oE '[0-9]+ chunks' | cut -d' ' -f1)"
        The variable copy_log should match regex "copying $t, chunk 1 of $parts \(blocks 0 to [0-9]+\): COPY \(SELECT \.\.\. FROM ONLY $t WHERE ctid >= '\(0,0\)'::tid AND ctid < '\([0-9]+,0\)'::tid\) TO STDOUT from snapshot [0-9A-F-]+ \| COPY $t FROM STDIN"
        The variable copy_log should match regex "copying $t, chunk $parts of $parts \(blocks [0-9]+ and up\)"
        The variable copy_log should match regex "copied $t, chunk $parts of $parts in [0-9]+s"
        The variable copy_log should not include "pg_restore[$table]"
      done
    End

    It 'copies the small tables whole'
      The variable copy_log should match regex 'copied public\.customer_tags in [0-9]*s \([0-9]* of [0-9]* tables\)'
    End

    It 'uses the Bucardo the image comes with'
      The variable copy_log should include 'Bucardo already installed'
      The variable copy_log should not include 'installing Bucardo'
    End

    It 'leads to the copied phase'
      When call wait_for_phase copied 300
      The output should eq copied
    End

    It "installs Bucardo's schema on Heroku"
      When call heroku_psql "SELECT count(*) FROM pg_namespace WHERE nspname = 'bucardo'"
      The output should eq 1
    End

    Describe "leaves out PostGIS's public.spatial_ref_sys"
      It 'saying so'
        The variable copy_log should include 'leaving out public.spatial_ref_sys: an extension owns it'
      End

      It 'from the sync'
        When call bucardo_psql "SELECT count(*) FROM bucardo.goat WHERE tablename = 'spatial_ref_sys'"
        The output should eq 0
      End

      It "from Bucardo's triggers"
        When call heroku_psql "SELECT count(*) FROM pg_trigger WHERE tgrelid = 'public.spatial_ref_sys'::regclass"
        The output should eq 0
      End

      It 'from the copy'
        The variable copy_log should not include 'copying public.spatial_ref_sys'
      End
    End
  End

  # The chunks hold the rows of the snapshot, Bucardo the rest: with the
  # writers stopped and a last change replicated, each table is the same on
  # both sides. The final check compares every table after the second copy.
  Describe 'The tables copied in chunks, once Bucardo has replayed the writes made during the copy'
    BeforeAll 'stop_writer; add_customer_on_heroku cus_after_chunks'

    It 'see a change made after the copy reach Render'
      When call customer_on_render cus_after_chunks 120
      The output should eq 'on Render'
    End

    It 'are the same on Heroku and Render'
      When call tables_still_differing_after 30 $(recall split_tables)
      The output should be blank
    End
  End

  Describe 'Rows without a replication key, in a table chosen insert-only'
    page_views_delta_table() {
      heroku_psql "SELECT 'bucardo.' || quote_ident(deltaname) FROM bucardo.bucardo_delta_names WHERE tablename = 'public.page_views'"
    }
    add_customer_and_wait_for_it_on_render() { add_customer_on_heroku "$1" && customer_on_render "$1" "$2"; }

    It 'reach Render as they are'
      When call render_psql "SELECT count(*) FROM public.page_views WHERE mig_id IS NULL"
      The output should eq 200
    End

    It 'are watched by copy_data'
      When call migrate_log
      The output should match regex 'insert-only tables: public\.page_views\.'
    End

    It 'are watched by a trigger on Heroku'
      When call heroku_psql "SELECT count(*) FROM pg_trigger WHERE tgrelid = 'public.page_views'::regclass AND tgname = 'bucardo_pgmigrate_old_rows'"
      The output should eq 1
    End

    It "aren't reported by status while none changes"
      When call status_json '[.errors[] | select(contains("no replication key"))]'
      The output should eq '[]'
    End

    Describe 'when Heroku deletes one and updates another'
      delete_one_and_update_another() {
        heroku_psql "DELETE FROM public.page_views WHERE ctid = (SELECT ctid FROM public.page_views WHERE mig_id IS NULL ORDER BY path LIMIT 1)"
        heroku_psql "UPDATE public.page_views SET path = path || '?' WHERE ctid = (SELECT ctid FROM public.page_views WHERE mig_id IS NULL ORDER BY path LIMIT 1)"
      }
      BeforeAll delete_one_and_update_another

      It 'make status unhealthy'
        When call status_json .healthy
        The output should eq false
      End

      It 'are reported by status, as changes Bucardo cannot replicate'
        When call status_json '.errors[]'
        The output should match regex '^Heroku changed 2 row\(s\) that have no replication key after the copy \(public\.page_views: 1 DELETE since .*; public\.page_views: 1 UPDATE since '
      End

      # Bucardo must never see those changes: an entry with a NULL key in its
      # delta table fails every run after it, for every table.
      It "stay out of Bucardo's delta table for page_views"
        When call page_views_delta_table
        The output should start with 'bucardo.'
      End

      It "leave no entry without a key there, which would fail every run"
        When call heroku_psql "SELECT count(*) FROM $(page_views_delta_table) WHERE mig_id IS NULL"
        The output should eq 0
      End

      It "don't stop replication; Reset and Copy data follow"
        When call add_customer_and_wait_for_it_on_render cus_after_keyless 60
        The output should eq 'on Render'
      End
    End
  End

  Describe 'reset_target.sh'
    BeforeAll stop_writer

    It "won't run without --confirm"
      When call migrate reset_target.sh
      The status should be failure
      The output should include 'this step is destructive; rerun with --confirm'
    End

    It 'returns Render to the state Load schema left'
      Assert succeeds migrate reset_target.sh --confirm
    End

    It 'empties the tables'
      When call render_psql "SELECT count(*) FROM public.orders"
      The output should eq 0
    End

    It "leaves PostGIS's spatial_ref_sys alone"
      When call render_psql "SELECT string_agg(srid::text, ',' ORDER BY srid) FROM public.spatial_ref_sys"
      The output should eq 3857,4326,910001
    End

    It 'stops Bucardo and the watchdog, and clears the local state'
      When call status_json '{phase, bucardo: .processes.bucardo, watchdog: .processes.watchdog, copied: .markers["copy.done"]}'
      The output should eq '{"phase":"schema-loaded","bucardo":false,"watchdog":false,"copied":null}'
    End
  End

  # ------------------------------------------- a rewrite on Heroku mid-copy
  # Nothing locks Heroku's tables for the copy, so production's DDL and
  # maintenance never wait behind it. A rewrite of a table the copy hasn't
  # finished reading is caught instead: its file (relfilenode) is no longer
  # the one in the snapshot. One job, and a CHECK on Render that sleeps per
  # row in the tables copied in chunks, hold the queue on its first chunk
  # while a VACUUM FULL rewrites a table the copy hasn't read yet: one copied
  # in chunks, then one copied whole.
  Describe "copy_data.sh, when Heroku rewrites a table it hasn't read yet"
    slow_down_the_copy_on_render() {
      render_admin_psql "CREATE FUNCTION public.e2e_slow_rw_row() RETURNS boolean LANGUAGE sql AS 'SELECT pg_sleep(0.0002) IS NOT NULL'"
      for t in orders order_items events; do
        render_admin_psql "ALTER TABLE public.$t ADD CONSTRAINT e2e_slow_rw CHECK (public.e2e_slow_rw_row()) NOT VALID"
      done
    }
    stop_slowing_down_the_copy() {
      for t in orders order_items events; do render_admin_psql "ALTER TABLE public.$t DROP CONSTRAINT e2e_slow_rw"; done
      render_admin_psql "DROP FUNCTION public.e2e_slow_rw_row()"
    }
    BeforeAll slow_down_the_copy_on_render
    AfterAll stop_slowing_down_the_copy

    # rewrite_during_copy TABLE|chunked: starts copy_data.sh, waits for its
    # first item, a chunk, to start, then rewrites TABLE on Heroku (chunked: a
    # table copied in chunks other than that chunk's). Sets $rewritten to the
    # table it rewrote (and $rewritten_re, as a regex), and $copy and
    # $copy_status to the copy's output and exit status.
    rewrite_during_copy() {
      local output="$E2E_STATE/rewrite_during_copy.out" lines_before first="" pid
      lines_before="$(sandbox sh -c 'wc -l </var/lib/migrate/logs/migrate.log')"
      migrate COPY_CHUNK_MB=1 COPY_JOBS=1 copy_data.sh >"$output" 2>&1 &
      pid=$!
      for _ in $(seq 1 240); do
        first="$(sandbox tail -n "+$((lines_before + 1))" /var/lib/migrate/logs/migrate.log \
          | grep -oE -m1 'copying public\.[a-z_]+, chunk [0-9]+ of' | cut -d' ' -f2 | tr -d ',' || true)"
        [ -z "$first" ] || break
        kill -0 "$pid" 2>/dev/null || break
        sleep 0.5
      done
      if [ -z "$first" ]; then
        wait "$pid" || true
        echo "copy_data.sh never started a chunk:" >&2
        cat "$output" >&2
        return 1
      fi
      rewritten="$1"
      [ "$rewritten" != chunked ] || rewritten="$(printf '%s\n' public.events public.order_items public.orders | grep -vxF "$first" | head -n1)"
      rewritten_re="${rewritten//./\\.}"
      heroku_admin_psql "VACUUM FULL $rewritten"
      copy_status=0
      wait "$pid" || copy_status=$?
      copy="$(cat "$output")"
    }

    Describe 'one it copies in chunks, before it reads them'
      BeforeAll 'rewrite_during_copy chunked'

      It 'stops'
        Assert failed copy
      End

      It 'says the table was rewritten, and how it knows'
        The variable copy should match regex "copying $rewritten_re, chunk [0-9]+ of [0-9]+ failed: $rewritten_re was rewritten on Heroku during the copy \(its file changed from [0-9]+ to [0-9]+\)"
      End

      It 'names only that table'
        The variable copy should include "1 table(s) failed to copy: $rewritten "
      End
    End

    Describe 'one it copies whole, before its pg_dump'
      BeforeAll 'rewrite_during_copy public.customers'

      It 'stops'
        Assert failed copy
      End

      It 'says the table was rewritten'
        The variable copy should match regex "copying $rewritten_re failed: $rewritten_re was rewritten on Heroku during the copy"
      End
    End

    It 'leaves the schema loaded, Bucardo stopped and the copy not done'
      When call status_json '{phase, bucardo: .processes.bucardo, copied: .markers["copy.done"]}'
      The output should eq '{"phase":"schema-loaded","bucardo":false,"copied":null}'
    End
  End

  # ----------------------------------------------------- second sync run
  # Heroku limits connections per user (the role's CONNECTION LIMIT). The
  # copy needs one for its snapshot, one per job and one spare for Status.
  Describe "copy_data.sh, when Heroku's user has no room for the copy"
    copy_with_room_for_2_connections() {
      heroku_admin_psql "ALTER ROLE app CONNECTION LIMIT 2"
      capture copy migrate copy_data.sh
      heroku_admin_psql "ALTER ROLE app CONNECTION LIMIT -1"
    }
    BeforeAll copy_with_room_for_2_connections

    It 'stops'
      Assert failed copy
    End

    It 'says it needs 3 connections'
      The variable copy should match regex 'ERROR Heroku allows 2 connections for the user in HEROKU_DATABASE_URL, and [0-9]+ are in use \(.*\)\. Copy data needs 3 of them'
    End

    It 'stops before configuring Bucardo'
      The variable copy should not include 'configuring Bucardo'
    End
  End

  Describe 'copy_data.sh, as a detached job, with room for 5 connections on Heroku and a table Render rejects'
    # A CHECK that rejects every row, which session_replication_role doesn't
    # turn off: pg_restore's COPY into public.products fails. Room for 5
    # connections, less the writer's when it has one open: fewer than the 4 jobs.
    copy_a_table_render_rejects() {
      start_writer
      render_admin_psql "ALTER TABLE public.products ADD CONSTRAINT e2e_reject CHECK (false) NOT VALID"
      heroku_admin_psql "ALTER ROLE app CONNECTION LIMIT 5"
      start_job COPY_RETRY_SECONDS=1 copy_data.sh
      capture copy sandbox /opt/migrate/job.sh wait copy_data.sh 600
      heroku_admin_psql "ALTER ROLE app CONNECTION LIMIT -1"
      copy_tail="$(sandbox /opt/migrate/job.sh tail copy_data.sh 40)"
      copy_log="$(job_log copy_data.sh)"
    }
    BeforeAll copy_a_table_render_rejects

    It 'fails'
      Assert failed copy
    End

    It 'names the table that failed'
      The variable copy_tail should match regex 'failed to copy: .*public\.products'
    End

    It 'copies fewer tables at once than its 4 jobs, to stay under the limit'
      The variable copy_log should match regex 'WARN Heroku allows 5 connections for the user in HEROKU_DATABASE_URL, and [01] are in use \((none|[a-z-]+: 1 \(1 [a-z ]+\))\)\. Copying [23] table\(s\) at a time instead of 4'
      The variable copy_log should match regex 'with [23] parallel job\(s\)'
    End

    It 'installs Bucardo again, which reset_target dropped'
      When call migrate_log
      The output should include 'installing Bucardo'
    End

    It "doesn't start Bucardo, and status says to run the copy again"
      When call status_json '{phase, last_copy_failed: (.phase_detail | test("last copy failed")), bucardo: .processes.bucardo, healthy}'
      The output should eq '{"phase":"schema-loaded","last_copy_failed":true,"bucardo":false,"healthy":true}'
    End

    # The job log (what the app shows) names pg_dump and pg_restore, streams
    # pg_restore's lines, and reports progress while a table loads. A CHECK
    # that sleeps per row (session_replication_role doesn't skip CHECKs) makes
    # public.orders' 20,000 rows take several seconds; progress every second.
    # One table at a time. Once public.orders is loading, Heroku's user may
    # have no more connections than the snapshot's: the next connection
    # copy_data opens on Heroku, the check that public.orders wasn't rewritten
    # or the next table's pg_dump, is refused ("too many connections for
    # role"), and copy_data must try it again once the limit is lifted.
    Describe 'run again, while Heroku refuses a connection for a moment'
      copy_again_with_a_connection_refused() {
        render_admin_psql "ALTER TABLE public.products DROP CONSTRAINT e2e_reject"
        # TRUNCATE gives a table a new file; DELETE, as Bucardo's onetimecopy
        # used, keeps the old one and the dead rows' space in it.
        products_file="$(render_psql "SELECT pg_relation_filenode('public.products')")"
        heroku_psql "ANALYZE public.orders"
        render_admin_psql "CREATE FUNCTION public.e2e_slow_row() RETURNS boolean LANGUAGE sql AS 'SELECT pg_sleep(0.0004) IS NOT NULL'"
        render_admin_psql "ALTER TABLE public.orders ADD CONSTRAINT e2e_slow CHECK (public.e2e_slow_row()) NOT VALID"
        start_job COPY_PROGRESS_SECONDS=1 COPY_JOBS=1 COPY_RETRY_SECONDS=2 copy_data.sh
        if ! wait_until 300 job_log_matches '^pg_restore\[public\.orders\]: processing data for table "public\.orders"'; then
          echo "the copy never loaded public.orders:" >&2
          sandbox /opt/migrate/job.sh tail copy_data.sh 30 >&2
          return 1
        fi
        heroku_admin_psql "ALTER ROLE app CONNECTION LIMIT 1"
        if ! wait_until 120 job_log_matches '(copying|checking that) [a-z_]+\.[a-z_]+ (wasn.t rewritten on Heroku )?failed on a connection \(attempt 1 of 6\): .*too many connections for role "app"\. Trying again in 2s'; then
          heroku_admin_psql "ALTER ROLE app CONNECTION LIMIT -1"
          echo "copy_data didn't try again a table whose connection Heroku refused:" >&2
          sandbox /opt/migrate/job.sh tail copy_data.sh 30 >&2
          return 1
        fi
        heroku_admin_psql "ALTER ROLE app CONNECTION LIMIT -1"
        capture copy sandbox /opt/migrate/job.sh wait copy_data.sh 600
        copy_log="$(job_log copy_data.sh)"
        render_admin_psql "ALTER TABLE public.orders DROP CONSTRAINT e2e_slow" "DROP FUNCTION public.e2e_slow_row()"
        # The table, and what copy_data tried again on it.
        local refused
        refused="$(grep -oE -m1 '(copying|checking that) [a-z_]+\.[a-z_]+ (wasn.t rewritten on Heroku )?failed on a connection' <<<"$copy_log" || true)"
        retried="$(cut -d' ' -f2 <<<"$refused")"
        [ "$retried" != that ] || retried="$(cut -d' ' -f3 <<<"$refused")"
        retried_re="${retried//./\\.}"
        case "$refused" in
          copying*) tried_again="copying $retried_re again \\(attempt [2-6] of 6\\)" ;;
          *) tried_again="checking that $retried_re wasn't rewritten on Heroku again \\(attempt [2-6] of 6\\)" ;;
        esac
      }
      job_log_matches() { job_log copy_data.sh | grep -E -- "$1" >/dev/null; }
      BeforeAll copy_again_with_a_connection_refused

      It 'copies every table'
        Assert succeeded copy
      End

      It 'tries again the table whose connection Heroku refused, and copies it'
        The variable copy_log should match regex "$tried_again"
        The variable copy_log should match regex "copied $retried_re in [0-9]+s"
      End

      It "empties Render's tables with TRUNCATE, which gives them new files"
        When call render_psql "SELECT pg_relation_filenode('public.products')"
        The output should not eq "$products_file"
      End

      It 'shows in its job log the pg_dump | pg_restore of each table'
        The variable copy_log should match regex 'using pg_dump \(PostgreSQL\) [0-9.]+.* and pg_restore \(PostgreSQL\) [0-9.]+'
        The variable copy_log should match regex 'copying public\.orders \(~[0-9]+ rows, [0-9]+ [kMG]?B on Heroku\): pg_dump --snapshot=[0-9A-F-]+ --data-only --format=custom --compress=0 --table=public\.orders \| pg_restore --data-only --single-transaction --verbose'
        The variable copy_log should match regex 'copied public\.orders in [0-9]+s'
      End

      It "shows in its job log pg_restore's own lines"
        The variable copy_log should match regex '^pg_restore\[public\.orders\]: processing data for table "public\.orders"'
      End

      It 'shows in its job log the progress of the copy'
        The variable copy_log should match regex 'progress: public\.orders: pg_restore has loaded [0-9]+ row\(s\) of ~[0-9]+ \([0-9]+%\), [0-9]+ [a-zA-Z]+, on Render'
        The variable copy_log should match regex 'progress: [0-9]+ of [0-9]+ table\(s\) copied, [0-9]+s since the copy began'
      End

      It 'shows no password in its job log'
        The variable copy_log should not match regex "$PASSWORDS"
      End
    End
  End

  Describe 'Once the data is copied'
    It 'start_sync.sh does nothing more'
      Assert succeeds migrate start_sync.sh
    End

    It 'copy_data.sh skips the copy'
      When call migrate copy_data.sh
      The status should be success
      The output should include 'data already copied'
    End

    It 'Bucardo reaches the copied phase'
      When call wait_for_phase copied 300
      The output should eq copied
    End

    It 'status no longer reports the rows without a key that changed before the copy'
      When call status_json '[.errors[] | select(contains("no replication key"))]'
      The output should eq '[]'
    End

    It 'status.sh shows it all'
      Assert succeeds sandbox /opt/migrate/status.sh
    End

    It 'migrator reads the copied rows while Bucardo replicates'
      Skip if 'E2E_SUPERUSER=no' superuser_is no
      # reset_target truncated the tables; the grants survive it.
      When call render_app_psql "SELECT count(*) FROM public.customers"
      The output should satisfy at_least 1
    End

    It 'Bucardo keys the tables without a primary key by mig_id, or by their unique index'
      When call bucardo_psql "SELECT string_agg(schemaname || '.' || tablename || '=' || pkey, ' ' ORDER BY schemaname, tablename) FROM bucardo.goat WHERE tablename IN ('audit_log', 'customer_tags', 'page_views', 'settings')"
      The output should eq 'public.audit_log=mig_id public.customer_tags=customer_id|tag public.page_views=mig_id public.settings=mig_id'
    End
  End

  # -------------------------------------------------------- build indexes

  # An index build already running on Render when the job starts, as one is
  # when the job that started it died: Render keeps building after its client
  # is gone. Build indexes must wait for it, not drop its index or ANALYZE the
  # table under it (either deadlocks with it, and Postgres cancels one). An
  # open transaction holding a ROW EXCLUSIVE lock keeps the build waiting.
  Describe "build_indexes.sh, as a detached job, while an index build it didn't start runs on Render"
    build_indexes_while_another_build_runs() {
      local hold_orders hold_customers other_build
      render_admin_psql "BEGIN" "LOCK public.orders IN ROW EXCLUSIVE MODE" "SELECT pg_sleep(8)" "COMMIT" >/dev/null &
      hold_orders=$!
      # Another on customers, open until after the builds start: each build on
      # customers then waits for it, and with --jobs 2, a second build on the
      # same table would queue on the table lock and deadlock with the first.
      render_admin_psql "BEGIN" "LOCK public.customers IN ROW EXCLUSIVE MODE" "SELECT pg_sleep(25)" "COMMIT" >/dev/null &
      hold_customers=$!
      if ! wait_until 10 orders_and_customers_locked; then echo "could not lock public.orders and public.customers" >&2; return 1; fi
      render_psql "CREATE INDEX CONCURRENTLY orders_customer_id_idx ON public.orders USING btree (customer_id)" &
      other_build=$!
      if ! wait_until 10 an_index_build_on_orders_runs; then echo "the build on public.orders did not start" >&2; return 1; fi
      start_job build_indexes.sh --jobs 2
      capture build sandbox /opt/migrate/job.sh wait build_indexes.sh 600
      other_build_status=0
      wait "$other_build" || other_build_status=$?
      wait "$hold_orders" "$hold_customers" || true
      build_log="$(sandbox /opt/migrate/job.sh tail build_indexes.sh 200)"
    }
    orders_and_customers_locked() {
      [ "$(render_admin_psql "SELECT count(DISTINCT l.relation) FROM pg_locks l JOIN pg_stat_activity a ON a.pid = l.pid
        WHERE l.relation IN ('public.orders'::regclass, 'public.customers'::regclass) AND l.mode = 'RowExclusiveLock' AND l.granted
          AND a.query LIKE 'SELECT pg_sleep(%'")" = 2 ]
    }
    an_index_build_on_orders_runs() {
      [ "$(render_admin_psql "SELECT count(*) FROM pg_stat_progress_create_index WHERE relid = 'public.orders'::regclass")" = 1 ]
    }
    BeforeAll build_indexes_while_another_build_runs

    It 'builds the indexes'
      Assert succeeded build
    End

    It "waits for the build it didn't start"
      The variable build_log should match regex "waiting for an index build this run didn't start: pid [0-9]*, public\.orders_customer_id_idx on public\.orders"
    End

    It "doesn't cancel that build"
      The variable other_build_status should be success
    End

    It 'neither deadlocks, retries nor drops an index, with --jobs 2'
      The variable build_log should not include 'deadlock detected'
      The variable build_log should not include 'dropping invalid index'
      The variable build_log should not match regex 'attempt [0-9]'
      The variable build_log should not include 'ANALYZE before the index build failed'
    End

    It 'leaves the index that is invalid on Heroku out of its check'
      The variable build_log should match regex "WARN.*left out of the index check, invalid on Heroku \(pg_dump leaves them out, so Render doesn't get them\): public\.orders_status_uq"
    End

    It "doesn't build that index on Render"
      When call render_psql "SELECT count(*) FROM pg_class WHERE relname = 'orders_status_uq'"
      The output should eq 0
    End

    It 'leaves no invalid index on Render'
      When call render_psql "SELECT count(*) FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid JOIN pg_namespace n ON n.oid = c.relnamespace WHERE NOT i.indisvalid AND n.nspname IN ('public','billing')"
      The output should eq 0
    End

    It 'comments the indexes as on Heroku'
      When call render_psql "SELECT obj_description('billing.invoices_order_id_idx'::regclass)"
      The output should eq 'lookup by order'
    End

    It 'leads to the replicating phase'
      When call wait_for_phase replicating 60
      The output should eq replicating
    End
  End

  # The client of a CREATE INDEX CONCURRENTLY dies, as when a NAT drops a
  # connection idle for the length of a long build, and Render keeps building.
  # The next build on that table must wait for the orphan: started at once, it
  # deadlocks with it, and Postgres cancels the orphan, whose scan is done,
  # leaving its index invalid. Status mustn't call an index invalid while it's
  # being built. Build indexes reruns after indexes.done to rebuild.
  Describe 'build_indexes.sh again, when its connection fails mid-build and Render keeps building'
    build_indexes_whose_connection_fails() {
      local hold_orders
      render_psql "DROP INDEX CONCURRENTLY public.orders_customer_id_idx" "DROP INDEX CONCURRENTLY public.orders_status_created_idx"
      render_admin_psql "BEGIN" "LOCK public.orders IN ROW EXCLUSIVE MODE" "SELECT pg_sleep(12)" "COMMIT" >/dev/null &
      hold_orders=$!
      if ! wait_until 10 orders_locked; then echo "could not lock public.orders" >&2; return 1; fi
      start_job build_indexes.sh
      if ! wait_until 30 an_index_build_on_orders_runs; then echo "the build on public.orders did not start" >&2; return 1; fi
      if ! sandbox pkill -f -- '-d service=render -f -'; then echo "no psql client building an index to kill" >&2; return 1; fi
      sleep 2
      status_while_building="$(sandbox /opt/migrate/status.sh --json 2>/dev/null)"
      capture build sandbox /opt/migrate/job.sh wait build_indexes.sh 600
      wait "$hold_orders" || true
      build_log="$(sandbox /opt/migrate/job.sh tail build_indexes.sh 200)"
    }
    orders_locked() {
      [ "$(render_admin_psql "SELECT count(*) FROM pg_locks l JOIN pg_stat_activity a ON a.pid = l.pid
        WHERE l.relation = 'public.orders'::regclass AND l.mode = 'RowExclusiveLock' AND l.granted AND a.query LIKE 'SELECT pg_sleep(%'")" = 1 ]
    }
    an_index_build_on_orders_runs() {
      [ "$(render_admin_psql "SELECT count(*) FROM pg_stat_progress_create_index WHERE relid = 'public.orders'::regclass")" = 1 ]
    }
    BeforeAll build_indexes_whose_connection_fails

    # index_progress names an index as regclass prints it: without the
    # schema when it's on the search path.
    It 'leaves status listing the orphaned build as building, not invalid'
      When call json '{invalid: .invalid_indexes, details: .invalid_index_details, building: any(.index_progress[]; .index | endswith("orders_customer_id_idx"))}' "$status_while_building"
      The output should eq '{"invalid":[],"details":[],"building":true}'
    End

    It 'builds the indexes'
      Assert succeeded build
    End

    It 'waits for the build its failed statement left running'
      The variable build_log should match regex "waiting for an index build Render is still running after the statement failed: pid [0-9]*, public\.orders_customer_id_idx on public\.orders"
    End

    It 'neither deadlocks nor drops an index'
      The variable build_log should not include 'deadlock detected'
      The variable build_log should not include 'dropping invalid index'
    End

    It 'records the failed statement'
      When call sandbox cut -f1 /var/lib/migrate/state/index_failures.tsv
      The output should have line public.orders_customer_id_idx
    End

    It 'leaves the indexes on public.orders valid'
      When call render_psql "SELECT count(*) FROM pg_index WHERE NOT indisvalid AND indexrelid IN ('public.orders_customer_id_idx'::regclass, 'public.orders_status_created_idx'::regclass)"
      The output should eq 0
    End

    It 'leads back to the replicating phase'
      When call wait_for_phase replicating 60
      The output should eq replicating
    End
  End

  # ------------------------------------------------------------- watchdog

  Describe 'The watchdog, when Bucardo is killed'
    kill_bucardo() {
      sandbox bash -c 'kill "$(head -n1 /var/run/bucardo/bucardo.mcp.pid)"'
      sleep 2
    }
    bucardo_runs() { [ "$(status_json .processes.bucardo)" = true ]; }
    BeforeAll kill_bucardo

    It 'restarts it'
      When call wait_until 60 bucardo_runs
      The status should be success
    End

    It 'logs the restart'
      When call watchdog_restarts
      The output should include 'RESTART Bucardo'
    End
  End

  # Render unreachable while Bucardo starts: when the MCP loses Render it
  # restarts itself (or the watchdog starts it), the sync fails validation
  # while Render is down, and Bucardo never validates it again once Render is
  # back. The MCP stays up without the sync, and changes wait on Heroku.
  #
  # bucardo_without_sync: Bucardo finished starting without the sync. On top
  # of bucardo_sync_missing (no controller), the MCP's title, which lists the
  # syncs it activated, doesn't name it. No controller alone is also true for
  # a moment while a new MCP starts the controller of a sync it did activate,
  # and for up to ~2s while an MCP that lost Render cleans up (cleanup_mcp)
  # before it respawns 15s later (mcp_dbproblem_sleep); with Render back by
  # then, that one runs the sync.
  bucardo_without_sync() {
    lib 'bucardo_sync_missing || exit 1
         title="$(tr "\0" "\n" <"/proc/$(bucardo_mcp_pid)/cmdline" 2>/dev/null | head -n1)"
         case "$title" in *"Active syncs: "*) ;; *) exit 1 ;; esac
         case ",${title#*Active syncs: }," in *",$SYNC_NAME,"*) exit 1 ;; esac'
  }
  render_is_ready() { "${COMPOSE[@]}" exec -T target pg_isready -q -h 127.0.0.1 </dev/null; }
  # render_outage: stops Render until Bucardo has started without the sync,
  # then starts it again. Sets $outage_mcp to that Bucardo's MCP.
  render_outage() {
    "${COMPOSE[@]}" stop target >/dev/null 2>&1
    if ! wait_until 120 bucardo_without_sync; then
      "${COMPOSE[@]}" start target >/dev/null 2>&1
      echo "Bucardo did not lose the sync while Render was down" >&2
      return 1
    fi
    outage_mcp="$(lib bucardo_mcp_pid)"
    "${COMPOSE[@]}" start target >/dev/null 2>&1
    wait_until 30 render_is_ready || true
  }

  Describe 'Bucardo, when Render was down while it started'
    BeforeAll 'lib stop_watchdog; render_outage; add_customer_on_heroku cus_outage_a'

    It 'runs without the sync, and status is unhealthy'
      When call status_json '{healthy, bucardo: .processes.bucardo, sync: .processes.sync}'
      The output should eq '{"healthy":false,"bucardo":true,"sync":false}'
    End

    It 'is reported by status'
      When call status_json '.errors[]'
      The output should match regex '^Bucardo is running without sync migrate_test'
    End

    It 'still runs without the sync now that Render is back'
      Assert bucardo_without_sync
    End

    It "is the same Bucardo, so the outage reproduced"
      When call lib bucardo_mcp_pid
      The output should eq "$outage_mcp"
    End

    It 'holds changes back on Heroku'
      When call customer_on_render cus_outage_a 15
      The line 1 of output should eq 'not on Render after 15s'
    End

    It 'is restarted by Restart Bucardo (start_sync.sh)'
      When call migrate start_sync.sh
      The status should be success
      The output should match regex 'Bucardo is running without sync migrate_test.*restarting Bucardo'
    End

    It 'then replicates the change that waited'
      When call customer_on_render cus_outage_a 60
      The output should eq 'on Render'
    End

    It 'is healthy again'
      When call status_json '{healthy, sync: .processes.sync}'
      The output should eq '{"healthy":true,"sync":true}'
    End
  End

  Describe 'Bucardo, when Render was down while it started, with the watchdog running'
    BeforeAll 'render_outage; add_customer_on_heroku cus_outage_b'

    It 'is restarted by the watchdog, and replicates the change that waited'
      When call customer_on_render cus_outage_b 90
      The output should eq 'on Render'
    End

    It 'has the watchdog log the restart'
      When call watchdog_restarts
      The output should include 'RESTART Bucardo (it was running without sync migrate_test)'
    End

    It 'is healthy again'
      When call status_json '{healthy, sync: .processes.sync}'
      The output should eq '{"healthy":true,"sync":true}'
    End
  End

  # ---------------------------------------------- writes during replication

  Describe 'Writes to Heroku during replication'
    edit_customers_delete_orders_use_a_sequence_and_add_a_product() {
      heroku_psql "UPDATE public.customers SET name = name || ' (edited)' WHERE id % 97 = 0" \
        "DELETE FROM public.orders WHERE id IN (SELECT o.id FROM public.orders o WHERE o.status = 'cancelled' AND NOT EXISTS (SELECT 1 FROM billing.invoices i WHERE i.order_id = o.id) LIMIT 25)" \
        "SELECT nextval('billing.invoice_number_seq') FROM generate_series(1, 50)" \
        "INSERT INTO public.products (sku, title, price_cents) VALUES ('SKU-NEW', 'Late product', 999)" >/dev/null
    }

    It 'edit customers, delete orders, use a sequence and add a product'
      When call edit_customers_delete_orders_use_a_sequence_and_add_a_product
      The status should be success
    End

    It "add an index, as a schema migration that slipped past the freeze would; Bucardo doesn't replicate it"
      When call heroku_psql "CREATE INDEX orders_created_idx ON public.orders (created_at)"
      The status should be success
    End
  End

  Describe 'status.sh, once writes to Heroku have stopped'
    # The writer stops: the moment writes to Heroku stop. Heroku no longer
    # changes, so its counts can be compared across two runs.
    writes_stop() {
      sleep 5
      stop_writer
      exact_counts="$(sandbox /opt/migrate/status.sh --exact --json 2>/dev/null | jq -c '[.tables[] | [.table, .source_rows]]')"
    }
    BeforeAll writes_stop

    It 'counts the small tables exactly'
      When call status_json '.exact_counts and all(.tables[]; .exact)'
      The output should eq true
    End

    It 'counts what status.sh --exact counts'
      When call status_json '[.tables[] | [.table, .source_rows]]'
      The output should eq "$exact_counts"
    End

    It 'marks its counts as estimates beyond STATUS_EXACT_COUNT_MB'
      When call status_json STATUS_EXACT_COUNT_MB=0 '(.exact_counts | not) and all(.tables[]; .exact == false)'
      The output should eq true
    End

    Describe 'while an ACCESS EXCLUSIVE lock holds a table'
      status_with_customers_locked() {
        local lock_pid t0
        render_admin_psql "BEGIN" "LOCK public.customers IN ACCESS EXCLUSIVE MODE" "SELECT pg_sleep(30)" "COMMIT" >/dev/null &
        lock_pid=$!
        if ! wait_until 10 customers_locked; then echo "could not lock public.customers" >&2; return 1; fi
        t0=$(date +%s)
        status_while_locked="$(sandbox /opt/migrate/status.sh --json 2>/dev/null)"
        status_took=$(( $(date +%s) - t0 ))
        still_locked_after_status="$(customers_locked && echo yes || echo no)"
        wait "$lock_pid" || true
      }
      customers_locked() {
        [ "$(render_admin_psql "SELECT count(*) FROM pg_locks WHERE relation = 'public.customers'::regclass AND mode = 'AccessExclusiveLock' AND granted")" = 1 ]
      }
      BeforeAll status_with_customers_locked

      It "doesn't wait for it"
        The variable status_took should satisfy less_than 15
        The variable still_locked_after_status should eq yes
      End

      It 'keeps the phase, and estimates only the count of that table'
        When call json '{phase, estimated: [.tables[] | select(.exact | not) | .table]}' "$status_while_locked"
        The output should eq '{"phase":"replicating","estimated":["public.customers"]}'
      End
    End
  End

  # -------------------------------------------------------------- cutover

  Describe 'cutover.sh'
    It "won't run without --confirm"
      When call migrate cutover.sh
      The status should be failure
      The output should include 'this step is destructive; rerun with --confirm'
    End

    # Refuses while the index added on Heroku during replication is missing on
    # Render, then while Render's copy is invalid, as a failed concurrent build
    # leaves it; Bucardo keeps running.
    It 'refuses while an index on Heroku is missing on Render'
      When call migrate cutover.sh --confirm
      The status should be failure
      The output should include 'MISMATCH  index public.orders_created_idx  on Heroku, not Render: CREATE INDEX orders_created_idx ON public.orders USING btree (created_at)'
    End

    It 'leaves Bucardo replicating when it refuses'
      When call status_json '.phase + " " + (.processes.bucardo | tostring)'
      The output should eq 'replicating true'
    End

    Describe 'when that index is invalid on Render, as a failed concurrent build leaves it'
      fail_to_build_it_on_render() {
        if render_psql "CREATE UNIQUE INDEX CONCURRENTLY orders_created_idx ON public.orders (status)" 2>/dev/null; then
          echo "a unique index on orders.status should fail to build" >&2
          return 1
        fi
      }
      BeforeAll fail_to_build_it_on_render

      It 'refuses, and says how to fix it'
        When call migrate cutover.sh --confirm
        The status should be failure
        The output should include 'MISMATCH  index public.orders_created_idx  invalid on Render'
        The output should include 'Run Build indexes again to drop and rebuild the invalid ones'
      End

      It 'leaves Bucardo replicating'
        When call status_json '.phase + " " + (.processes.bucardo | tostring)'
        The output should eq 'replicating true'
      End

      It 'leaves status reporting the invalid index, and what to do'
        When call status_json '{invalid: .invalid_indexes, hint: (.invalid_index_details[0].hint | test("Run Build indexes again")), phase_detail: (.phase_detail | test("1 invalid now"))}'
        The output should eq '{"invalid":["public.orders_created_idx"],"hint":true,"phase_detail":true}'
      End
    End

    Describe "once Render has Heroku's indexes, all valid"
      rebuild_the_index_and_cut_over() {
        render_psql "DROP INDEX CONCURRENTLY public.orders_created_idx" "CREATE INDEX CONCURRENTLY orders_created_idx ON public.orders (created_at)"
        capture cutover migrate cutover.sh --confirm
      }
      BeforeAll rebuild_the_index_and_cut_over

      It 'cuts over'
        Assert succeeded cutover
      End

      It 'checks every index'
        The variable cutover should match regex 'indexes: all [0-9]* on Heroku present and valid on Render'
      End

      It 'ignores the index that is invalid on Heroku'
        The variable cutover should include 'ignored   index public.orders_status_uq  invalid on Heroku, so pg_dump left it out'
      End

      It "gives what migration_super_user created to migrator"
        Skip if 'E2E_SUPERUSER=no' superuser_is no
        The variable cutover should include 'ownership: everything migration_super_user created on Render now belongs to migrator'
      End

      It 'leads to the cutover-done phase'
        When call wait_for_phase cutover-done 10
        The output should eq cutover-done
      End
    End
  End

  Describe 'Everything the migration created on Render belongs to migrator, the app role:'
    # Not PostGIS's spatial_ref_sys and its index: the extension made them.
    owners_of_relations() {
      render_psql "SELECT string_agg(DISTINCT pg_get_userbyid(c.relowner), ',') FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname IN ('public','billing','heroku_ext')
          AND NOT EXISTS (SELECT 1 FROM pg_depend d WHERE d.classid = 'pg_class'::regclass AND d.deptype = 'e'
                          AND d.objid IN (c.oid, (SELECT indrelid FROM pg_index WHERE indexrelid = c.oid)))"
    }

    It 'tables, sequences, indexes and views'
      When call owners_of_relations
      The output should eq migrator
    End

    It 'schemas'
      When call render_psql "SELECT string_agg(DISTINCT pg_get_userbyid(nspowner), ',') FROM pg_namespace WHERE nspname IN ('billing','heroku_ext')"
      The output should eq migrator
    End

    It 'extensions'
      When call render_psql "SELECT string_agg(DISTINCT pg_get_userbyid(extowner), ',') FROM pg_extension WHERE extname IN ('pgcrypto','citext','pg_trgm')"
      The output should eq migrator
    End
  End

  Describe 'Render, after cutover, compared with Heroku'
    # Heroku's view was last refreshed at seed time; cutover refreshed Render's
    # with current data. Refresh the source too so the two can be compared.
    BeforeAll 'heroku_psql "REFRESH MATERIALIZED VIEW public.customer_order_totals"'
    SEQUENCES_Q="SELECT string_agg(schemaname||'.'||sequencename||'='||coalesce(last_value::text,'-'), ',' ORDER BY schemaname, sequencename) FROM pg_sequences WHERE schemaname IN ('public','billing')"
    VALID_INDEXES_Q="SELECT string_agg(n.nspname||'.'||c.relname, ',' ORDER BY n.nspname, c.relname) FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid JOIN pg_namespace n ON n.oid = c.relnamespace WHERE i.indisvalid AND n.nspname IN ('public','billing')"

    It 'has the same rows in every table, and in the materialized view'
      When call tables_that_differ $(heroku_psql "$HEROKU_TABLES_Q") public.customer_order_totals
      The output should be blank
    End

    It 'has the same sequences'
      When call render_psql "$SEQUENCES_Q"
      The output should eq "$(heroku_psql "$SEQUENCES_Q")"
    End

    # Valid indexes only: public.orders_status_uq is invalid on Heroku and not migrated.
    It 'has the same valid indexes'
      When call render_psql "$VALID_INDEXES_Q"
      The output should eq "$(heroku_psql "$VALID_INDEXES_Q")"
    End

    It 'runs neither Bucardo nor the watchdog'
      When call status_json '{bucardo: .processes.bucardo, watchdog: .processes.watchdog}'
      The output should eq '{"bucardo":false,"watchdog":false}'
    End
  End

  Describe 'Render, as the new primary, for the app role'
    BeforeAll 'audit_rows_before="$(render_app_psql "SELECT count(*) FROM public.audit_log")"'

    It 'takes rows from the advanced sequence of customers'
      When call render_app_psql "INSERT INTO public.customers (email, external_ref, name) VALUES ('new@render.test', 'cus_render', 'On Render')"
      The status should be success
    End

    It 'takes rows in a table with an identity column'
      When call render_app_psql "INSERT INTO public.events (kind) VALUES ('after-cutover')"
      The status should be success
    End

    It "fires the app's triggers"
      When call render_app_psql "UPDATE public.orders SET status = 'refunded' WHERE id = (SELECT min(id) FROM public.orders)" "SELECT count(*) FROM public.audit_log"
      The output should eq "$((audit_rows_before + 1))"
    End

    It 'gives their rows a mig_id that no row has'
      When call render_app_psql "SELECT count(*) - count(DISTINCT mig_id) FROM public.audit_log"
      The output should eq 0
    End

    It 'refreshes the materialized view'
      When call render_app_psql "REFRESH MATERIALIZED VIEW public.customer_order_totals"
      The status should be success
    End
  End

  # ------------------------------------------------------- cleanup source

  Describe 'keys.sh drop, before Clean up Heroku'
    It "refuses while Bucardo's triggers use the keys"
      When call migrate keys.sh drop --confirm
      The status should be failure
      The output should include 'run Clean up Heroku first'
    End

    It 'changes nothing'
      When call heroku_psql "SELECT count(*) FROM pg_attribute WHERE attrelid = 'public.audit_log'::regclass AND attname = 'mig_id' AND NOT attisdropped"
      The output should eq 1
    End
  End

  Describe 'cleanup_source.sh'
    It 'finds Bucardo on Heroku before the cleanup'
      When call migrate cleanup_source.sh --verify-only
      The status should be failure
      The output should match regex 'Heroku: bucardo schema present=1, Bucardo triggers=[1-9]'
      The output should include 'not clean'
    End

    It 'removes Bucardo from Heroku'
      Assert succeeds migrate cleanup_source.sh --confirm
    End

    It "leaves no Bucardo schema"
      When call heroku_psql "SELECT count(*) FROM pg_namespace WHERE nspname = 'bucardo'"
      The output should eq 0
    End

    It 'leaves no Bucardo trigger'
      When call heroku_psql "SELECT count(*) FROM pg_trigger WHERE tgname LIKE 'bucardo%'"
      The output should eq 0
    End

    It "keeps the app's trigger"
      When call heroku_psql "SELECT count(*) FROM pg_trigger WHERE tgname = 'orders_status_audit'"
      The output should eq 1
    End

    It 'finds nothing left'
      Assert succeeds migrate cleanup_source.sh --verify-only
    End
  End

  Describe 'keys.sh drop'
    BeforeAll 'migrate keys.sh plan >/dev/null || true; drop_sha="$(keys_plan .drop_sha)"'

    It 'removes the replication keys from Heroku and Render'
      When call migrate keys.sh drop --confirm --expect "$drop_sha"
      The status should be success
      The output should include 'replication keys removed from Heroku and Render'
    End

    Describe 'leaves no mig_id'
      Parameters
        heroku_psql Heroku
        render_psql Render
      End

      It "column on $2"
        When call "$1" "SELECT count(*) FROM pg_attribute a JOIN pg_class c ON c.oid = a.attrelid JOIN pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname IN ('public','billing') AND a.attname = 'mig_id' AND NOT a.attisdropped"
        The output should eq 0
      End

      It "sequence or index on $2"
        When call "$1" "SELECT count(*) FROM pg_class WHERE relname IN ('audit_log_mig_id_seq','audit_log_mig_id_key','page_views_mig_id_seq','page_views_mig_id_key','settings_mig_id_seq','settings_mig_id_key')"
        The output should eq 0
      End
    End

    It 'leaves Heroku taking rows'
      When call heroku_psql "INSERT INTO public.audit_log (message) VALUES ('after drop')"
      The status should be success
    End

    It "leaves the app's trigger on Render adding rows"
      When call render_app_psql "UPDATE public.orders SET status = 'paid' WHERE id = (SELECT min(id) FROM public.orders)"
      The status should be success
    End

    It 'keeps the rows of customer_tags'
      When call render_app_psql "SELECT count(*) FROM public.customer_tags"
      The output should satisfy at_least 1
    End
  End

  Describe 'remove_superuser.sh, with migration_super_user'
    Skip if 'E2E_SUPERUSER=no' superuser_is no

    It 'finds migration_super_user still a superuser'
      When call migrate remove_superuser.sh --verify-only
      The status should eq 3
      The output should include 'migration_super_user is still a superuser on Render'
    End

    It 'drops migration_super_user from Render'
      When call migrate remove_superuser.sh --confirm
      The status should be success
      The output should include 'removed migration_super_user from Render'
    End

    It 'leaves no migration_super_user'
      When call render_admin_psql "$SUPER_ROLE_Q"
      The output should eq none
    End

    It 'leaves the tables with migrator'
      When call render_admin_psql "SELECT string_agg(DISTINCT tableowner, ',') FROM ($MIGRATED_TABLES_Q) t"
      The output should eq migrator
    End

    It 'leaves Render taking writes'
      When call render_app_psql "UPDATE public.orders SET status = 'shipped' WHERE id = (SELECT min(id) FROM public.orders)"
      The status should be success
    End

    It 'finds nothing left'
      Assert succeeds migrate remove_superuser.sh --verify-only
    End

    It 'does nothing when run again'
      When call migrate remove_superuser.sh --confirm
      The status should be success
      The output should include 'nothing to remove'
    End

    Describe 'then preflight'
      BeforeAll 'capture preflight migrate preflight.sh'

      It "says it won't create migration_super_user again"
        The variable preflight should include "Remove Render superuser already dropped migration_super_user, so preflight won't create it again"
      End

      It "doesn't"
        When call render_admin_psql "$SUPER_ROLE_Q"
        The output should eq none
      End
    End
  End

  Describe 'remove_superuser.sh, without migration_super_user'
    Skip if 'E2E_SUPERUSER=yes' superuser_is yes

    It 'finds nothing to remove'
      When call migrate remove_superuser.sh --confirm
      The status should be success
      The output should include 'no migration_super_user on Render: nothing to remove'
    End
  End

  Describe 'The files the operator downloads (fetch_artifacts.sh)'
    It 'contain no password'
      When call files_with_a_password
      The output should be blank
    End
  End
End
