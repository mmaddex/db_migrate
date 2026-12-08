#!/usr/bin/env bash
# redact (sandbox/lib.sh) replaces every secret the migration knows about with
# **** in output that might echo one.

# shellcheck source=test/unit/helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"

function set_up_before_script() {
  export HEROKU_DATABASE_URL='postgres://u%40x:p%3Aw%40x@ec2-1-2-3-4.compute-1.amazonaws.com:5433/dbname?sslmode=verify-full&connect_timeout=5'
  export RENDER_DATABASE_URL='postgresql://r_user:simple@dpg-abc-a.oregon-postgres.render.com/r_db'
  export RENDER_SUPERUSER_PASSWORD='gen3rated-Pass_word'
  export RENDER_SUPERUSER_VERIFIER='SCRAM-SHA-256$4096:c2FsdA==$c3RvcmVk:c2VydmVy'
  load_sandbox_env
}

function test_redact_hides_a_decoded_password_and_a_whole_url() {
  assert_same 'a **** b **** c' "$(printf 'a %s b %s c\n' 'p:w@x' "$RENDER_DATABASE_URL" | redact)"
}

function test_redact_hides_a_password_as_the_url_encodes_it() {
  assert_same 'x ****' "$(printf 'x %s\n' 'p%3Aw%40x' | redact)"
}

function test_redact_hides_the_render_superuser_password_and_its_verifier() {
  assert_same 'a **** b ****' \
    "$(printf 'a %s b %s\n' "$RENDER_SUPERUSER_PASSWORD" "$RENDER_SUPERUSER_VERIFIER" | redact)"
}
