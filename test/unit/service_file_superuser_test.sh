#!/usr/bin/env bash
# The libpq service file with a Render superuser: the app generated
# RENDER_SUPERUSER_PASSWORD for MIGRATION_SUPER_USER, on the Render URL's host
# and database. [render_super] is that user; [render] becomes it only once
# preflight marks it (render.superuser). The app role is always the user in
# RENDER_DATABASE_URL.

# shellcheck source=test/unit/helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"

function set_up_before_script() {
  export HEROKU_DATABASE_URL='postgres://u%40x:p%3Aw%40x@ec2-1-2-3-4.compute-1.amazonaws.com:5433/dbname?sslmode=verify-full&connect_timeout=5'
  export RENDER_DATABASE_URL='postgresql://r_user:simple@dpg-abc-a.oregon-postgres.render.com/r_db'
  export RENDER_SUPERUSER_PASSWORD='gen3rated-Pass_word'
  export RENDER_SUPERUSER_VERIFIER='SCRAM-SHA-256$4096:c2FsdA==$c3RvcmVk:c2VydmVy'
  load_sandbox_env
  ensure_dirs
}

# Each test starts before preflight has marked the superuser.
function set_up() {
  clear_state render.superuser
  write_service_file
}

preflight_marks_the_superuser() {
  mark_state render.superuser
  write_service_file
}

function test_render_super_logs_in_as_migration_super_user() {
  assert_same migration_super_user "$(service_setting render_super user)"
}

function test_render_super_uses_the_password_the_app_generated() {
  assert_same gen3rated-Pass_word "$(service_setting render_super password)"
}

function test_render_super_is_on_the_host_and_database_of_render_database_url() {
  assert_same dpg-abc-a.oregon-postgres.render.com "$(service_setting render_super host)"
  assert_same r_db "$(service_setting render_super dbname)"
}

function test_render_super_disables_channel_binding() {
  assert_same disable "$(service_setting render_super channel_binding)"
}

function test_render_super_requires_ssl() {
  assert_same require "$(service_setting render_super sslmode)"
}

function test_render_app_leaves_channel_binding_to_libpq() {
  assert_empty "$(service_setting render_app channel_binding)"
}

function test_the_superuser_role_is_migration_super_user() {
  assert_same migration_super_user "$(render_superuser_role)"
}

function test_before_preflight_marks_the_superuser_render_logs_in_as_the_app_role() {
  assert_same r_user "$(service_setting render user)"
  assert_false render_superuser_in_use
}

function test_once_preflight_marks_the_superuser_render_logs_in_as_it() {
  preflight_marks_the_superuser

  assert_same migration_super_user "$(service_setting render user)"
  assert_same disable "$(service_setting render channel_binding)"
  assert_true render_superuser_in_use
}

function test_once_preflight_marks_the_superuser_the_app_role_stays_the_url_user() {
  preflight_marks_the_superuser

  assert_same r_user "$(render_app_role)"
}
