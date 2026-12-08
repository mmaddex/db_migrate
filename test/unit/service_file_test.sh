#!/usr/bin/env bash
# The libpq service file write_service_file (sandbox/lib.sh) writes from the
# URLs, so passwords never appear in argv or output. Here without a Render
# superuser; service_file_superuser_test.sh has one.

# shellcheck source=test/unit/helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"

function set_up_before_script() {
  export HEROKU_DATABASE_URL='postgres://u%40x:p%3Aw%40x@ec2-1-2-3-4.compute-1.amazonaws.com:5433/dbname?sslmode=verify-full&connect_timeout=5'
  export RENDER_DATABASE_URL='postgresql://r_user:simple@dpg-abc-a.oregon-postgres.render.com/r_db'
  unset RENDER_SUPERUSER_PASSWORD RENDER_SUPERUSER_VERIFIER
  load_sandbox_env
  write_service_file
}

function test_heroku_keeps_the_sslmode_its_url_sets_and_has_no_other() {
  assert_same verify-full "$(service_setting heroku sslmode)"
}

function test_heroku_keeps_the_other_query_parameters_of_its_url() {
  assert_same 5 "$(service_setting heroku connect_timeout)"
}

function test_render_defaults_to_sslmode_require() {
  assert_same require "$(service_setting render sslmode)"
}

function test_render_defaults_to_port_5432() {
  assert_same 5432 "$(service_setting render port)"
}

function test_render_sends_tcp_keepalives() {
  assert_same 60 "$(service_setting render keepalives_idle)"
  assert_same 30 "$(service_setting render keepalives_interval)"
  assert_same 10 "$(service_setting render keepalives_count)"
}

function test_a_keepalive_setting_in_the_url_wins_over_the_default() {
  assert_same 'keepalives_idle=5' \
    "$(service_section x 'postgres://a:b@h/d?keepalives_idle=5' | grep '^keepalives_idle=')"
}

function test_the_service_file_is_readable_by_its_owner_only() {
  assert_file_permissions 600 "$PGSERVICEFILE"
}

function test_the_service_file_is_outside_work_dir_which_operators_download() {
  assert_string_not_starts_with "$WORK_DIR" "$PGSERVICEFILE"
}

function test_the_app_role_is_the_user_in_render_database_url() {
  assert_same r_user "$(render_app_role)"
}

function test_render_app_logs_in_as_the_app_role() {
  assert_same r_user "$(service_setting render_app user)"
}

function test_there_is_no_render_super_section_without_a_superuser_password() {
  assert_empty "$(service_file_section render_super)"
}

function test_no_render_superuser_is_configured() {
  assert_false render_superuser_configured
}
