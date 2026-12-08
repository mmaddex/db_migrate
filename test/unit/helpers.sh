# shellcheck shell=bash
# Sourced by the unit tests (test/unit/*_test.sh), which test the helpers in
# sandbox/lib.sh outside the image, under bash.

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

# Loads sandbox/env.sh, and with it lib.sh, as the scripts in /opt/migrate
# do, with WORK_DIR and SECRETS_DIR in a temporary directory. Export the
# settings a test needs (HEROKU_DATABASE_URL, ...) first.
load_sandbox_env() {
  local tmp
  tmp="$(bashunit::temp_dir)"
  export WORK_DIR="$tmp/work" SECRETS_DIR="$tmp/secrets"
  # shellcheck source=sandbox/env.sh
  . "$REPO_ROOT/sandbox/env.sh"
}

# service_file_section NAME: the [NAME] section of the libpq service file
# write_service_file wrote, or nothing.
service_file_section() {
  sed -n "/^\[$1\]\$/,/^\$/p" "$PGSERVICEFILE"
}

# service_setting NAME KEY: each value KEY has in the [NAME] section, one per
# line.
service_setting() {
  service_file_section "$1" | sed -n "s/^$2=//p"
}

# assert_has_line LINE TEXT: one of TEXT's lines is LINE, whole.
assert_has_line() {
  bashunit::assert_that "a line: $1" "$2" grep -qxF -- "$1" <<<"$2"
}
