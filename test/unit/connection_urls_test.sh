#!/usr/bin/env bash
# Reading the postgres:// URLs a migration is configured with: url_field,
# url_is_valid, url_password_has_colon and url_database in sandbox/lib.sh.

# shellcheck source=test/unit/helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"

# Percent-encoded user and password, a port, and query parameters.
HEROKU_URL='postgres://u%40x:p%3Aw%40x@ec2-1-2-3-4.compute-1.amazonaws.com:5433/dbname?sslmode=verify-full&connect_timeout=5'
# No port.
RENDER_URL='postgresql://r_user:simple@dpg-abc-a.oregon-postgres.render.com/r_db'

function set_up_before_script() {
  load_sandbox_env
}

function test_url_field_decodes_the_user() {
  assert_same 'u@x' "$(url_field "$HEROKU_URL" user)"
}

function test_url_field_decodes_the_password() {
  assert_same 'p:w@x' "$(url_field "$HEROKU_URL" password)"
}

function test_url_field_reads_the_host() {
  assert_same 'ec2-1-2-3-4.compute-1.amazonaws.com' "$(url_field "$HEROKU_URL" host)"
}

function test_url_field_reads_the_port() {
  assert_same '5433' "$(url_field "$HEROKU_URL" port)"
}

function test_url_field_reads_the_database_name() {
  assert_same 'dbname' "$(url_field "$HEROKU_URL" dbname)"
}

function test_url_field_gives_no_port_for_a_url_without_one() {
  assert_empty "$(url_field "$RENDER_URL" port)"
}

function test_url_field_reads_an_ipv6_host_without_its_brackets() {
  assert_same '::1' "$(url_field 'postgres://a:b@[::1]:5432/d' host)"
}

function test_url_is_valid_rejects_a_url_that_is_not_postgres() {
  assert_false url_is_valid 'mysql://x'
}

function test_url_password_has_colon_finds_a_percent_encoded_colon() {
  assert_true url_password_has_colon "$HEROKU_URL"
}

function test_url_password_has_colon_is_false_for_a_password_without_one() {
  assert_false url_password_has_colon "$RENDER_URL"
}

function test_url_database_ignores_the_host_case_and_an_explicit_default_port() {
  assert_same "$(url_database "$RENDER_URL")" \
    "$(url_database 'postgresql://su:x@DPG-ABC-A.oregon-postgres.render.com:5432/r_db')"
}
