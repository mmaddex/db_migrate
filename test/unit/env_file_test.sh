#!/usr/bin/env bash
# load_env_file (sandbox/lib.sh) reads KEY=VALUE lines without evaluating
# them as shell.

# shellcheck source=test/unit/helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"

function set_up_before_script() {
  load_sandbox_env
  ENV_FILE="$(bashunit::temp_file)"
  # shellcheck disable=SC2016 # $(id) is the point: it must not run.
  printf '%s\n' 'A=1' 'export B="two words"' '# comment' "C='x=\$(id)'" 'bad-key=1' >"$ENV_FILE"
  printf 'D=last-line-no-newline' >>"$ENV_FILE"
  load_env_file "$ENV_FILE"
}

function test_reads_a_plain_value() {
  assert_same 1 "$A"
}

function test_reads_a_quoted_value_after_export() {
  assert_same 'two words' "$B"
}

function test_does_not_evaluate_a_value() {
  # shellcheck disable=SC2016
  assert_same 'x=$(id)' "$C"
}

function test_reads_a_last_line_without_a_newline() {
  assert_same 'last-line-no-newline' "$D"
}
