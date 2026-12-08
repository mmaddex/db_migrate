# shellcheck shell=bash disable=SC2016
# Matchers ShellSpec lacks, for the specs in test/e2e:
#
#   The output should match regex 'copied public\.orders in [0-9]+s'
#     a line of the subject matches the extended regular expression (grep -E)
#   The output should have line 'public.customer_tags_uq'
#     a line of the subject is exactly this text
#
# (ShellSpec's own `match pattern` is a shell glob over the whole subject, and
# its `include` a substring.)

shellspec_syntax 'shellspec_matcher_match_regex'
shellspec_matcher_match_regex() {
  shellspec_matcher__match() {
    SHELLSPEC_EXPECT=$1
    [ "${SHELLSPEC_SUBJECT+x}" ] || return 1
    printf '%s\n' "$SHELLSPEC_SUBJECT" | grep -qE -- "$SHELLSPEC_EXPECT"
  }
  shellspec_syntax_failure_message + 'expected $1 to match regex $2'
  shellspec_syntax_failure_message - 'expected $1 not to match regex $2'
  shellspec_syntax_param count [ $# -eq 1 ] || return 0
  shellspec_matcher_do_match "$@"
}

shellspec_syntax_chain 'shellspec_matcher_have'
shellspec_syntax 'shellspec_matcher_have_line'
shellspec_matcher_have_line() {
  shellspec_matcher__match() {
    SHELLSPEC_EXPECT=$1
    [ "${SHELLSPEC_SUBJECT+x}" ] || return 1
    printf '%s\n' "$SHELLSPEC_SUBJECT" | grep -qxF -- "$SHELLSPEC_EXPECT"
  }
  shellspec_syntax_failure_message + 'expected $1 to have the line $2'
  shellspec_syntax_failure_message - 'expected $1 not to have the line $2'
  shellspec_syntax_param count [ $# -eq 1 ] || return 0
  shellspec_matcher_do_match "$@"
}
