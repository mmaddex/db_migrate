# shellcheck shell=bash
#
# Sourced by every script in /opt/migrate. Sets PATH, directories and
# settings, then loads the helpers in lib.sh.
#
# Do not rely on image ENV, ENTRYPOINT or CMD: a Render sandbox may not apply
# them. Everything a script needs is set here.
#
# Also sourced outside the image by the unit tests in test/unit.

MIGRATE_HOME="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export MIGRATE_HOME
# Who the sandbox's exec ran as, before ensure_run_user drops to postgres.
: "${MIGRATE_EXEC_USER:=$(id -un 2>/dev/null || id -u)}"
export MIGRATE_EXEC_USER

# Build-time facts (PG_MAJOR, PG_CLIENT_MAJORS, BUCARDO_VERSION,
# IMAGE_REVISION). Missing when the helpers are loaded from a git checkout
# (tests).
if [ -r "$MIGRATE_HOME/image.env" ]; then
  # shellcheck disable=SC1091
  . "$MIGRATE_HOME/image.env"
fi
: "${PG_MAJOR:=17}"
: "${PG_CLIENT_MAJORS:=$PG_MAJOR}"
: "${BUCARDO_VERSION:=5.6.0}"
: "${IMAGE_REVISION:=dev}"
export PG_MAJOR PG_CLIENT_MAJORS BUCARDO_VERSION IMAGE_REVISION

# The control database's binaries come first, so psql is that major's. psql
# works against any server version; pg_dump does not, so schema.sh runs the
# one use_client_tools (lib.sh) picks. Outside the image the directory does
# not exist and the system psql is used instead.
if [ -d "/usr/lib/postgresql/$PG_MAJOR/bin" ]; then
  PATH="/usr/lib/postgresql/$PG_MAJOR/bin:$PATH"
fi
PATH="$PATH:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
export PATH

# Directories. WORK_DIR holds everything fetch_artifacts.sh copies out:
# artifacts (schema dumps, reports), logs, state markers and job output.
: "${WORK_DIR:=/var/lib/migrate}"
LOG_DIR="$WORK_DIR/logs"
ARTIFACT_DIR="$WORK_DIR/artifacts"
STATE_DIR="$WORK_DIR/state"
JOB_DIR="$WORK_DIR/jobs"
# Why each index build failed in the latest Build indexes run, for status.sh:
# index, time, error, one tab-separated line per failure.
INDEX_FAILURES="$STATE_DIR/index_failures.tsv"
# SQL preflight's warnings offer that the app can run (Run it for me): one
# <sha256>.sql file each, and fixes.json listing them. Each preflight
# replaces them; fix.sh runs one only by its hash.
FIX_DIR="$ARTIFACT_DIR/fixes"
# Copy data's progress, for status.sh: how many tables the latest run copies,
# and the tables it has copied, one per line.
COPY_TOTAL="$STATE_DIR/copy.total"
COPY_COPIED="$STATE_DIR/copy.copied"
export WORK_DIR LOG_DIR ARTIFACT_DIR STATE_DIR JOB_DIR INDEX_FAILURES FIX_DIR COPY_TOTAL COPY_COPIED

# Local control cluster for Bucardo. Kept outside WORK_DIR so artifact
# downloads never include it.
: "${PGDATA_LOCAL:=/var/lib/postgresql/migrate-control}"
: "${PG_SOCKET_DIR:=/var/run/postgresql}"
: "${BUCARDO_PIDDIR:=/var/run/bucardo}"
: "${BUCARDORC:=/etc/bucardorc}"
: "${RUN_USER:=postgres}"
export PGDATA_LOCAL PG_SOCKET_DIR BUCARDO_PIDDIR BUCARDORC RUN_USER

# Connection details live in a libpq service file, so passwords never appear
# in argv, in Bucardo's tables or in output. lib.sh writes it from the URLs.
# It lives outside WORK_DIR so fetch_artifacts.sh never downloads it.
: "${SECRETS_DIR:=/var/lib/postgresql/.pg-migrate}"
PGSERVICEFILE="$SECRETS_DIR/pg_service.conf"
export SECRETS_DIR PGSERVICEFILE
SRC_SERVICE="service=heroku"
DST_SERVICE="service=render"

# Fallback for sandboxes where --env-file values do not reach exec sessions
# (see docs/spike.md): an env file copied to /etc/pg-migrate/migration.env.
: "${MIGRATE_ENV_FALLBACK_FILE:=/etc/pg-migrate/migration.env}"
if [ -z "${HEROKU_DATABASE_URL:-}" ] && [ -r "$MIGRATE_ENV_FALLBACK_FILE" ]; then
  MIGRATE_ENV_FALLBACK="$MIGRATE_ENV_FALLBACK_FILE"
fi

# exec sessions may start with umask 000; nothing we write needs to be
# world-writable. Secret files set their own stricter umask.
umask 022

# Migration settings (normally from migration.env via --env-file).
: "${SYNC_NAME:=migrate}"
: "${SCHEMAS:=public}"
# The user preflight creates on Render when the role in RENDER_DATABASE_URL
# can't set session_replication_role, with the password the app generated
# (RENDER_SUPERUSER_PASSWORD; RENDER_SUPERUSER_VERIFIER is its SCRAM hash).
# Render support makes it a superuser; once it can set the parameter, every
# step logs in as it, and cutover gives what it created to the user in
# RENDER_DATABASE_URL.
: "${MIGRATION_SUPER_USER:=migration_super_user}"
: "${PGCONNECT_TIMEOUT:=15}"
: "${PGAPPNAME:=pg-migrate}"
: "${WATCHDOG_INTERVAL:=60}"
: "${LOG_ROTATE_MB:=200}"
: "${INDEX_MAINTENANCE_WORK_MEM:=512MB}"
# How many tables copy_data.sh copies at once (pg_dump | pg_restore each).
# Each one is a COPY on both databases: keep it at or below the CPUs of the
# smaller of the two plans.
: "${COPY_JOBS:=4}"
# copy_data.sh copies a table larger than this many MB in chunks, ranges of
# its blocks that more than one job can copy at once (see copy_plan in
# lib.sh). auto: the tables' total size / (8 x jobs), between 1 GB and 32 GB.
# 0: copy every table as one stream.
: "${COPY_CHUNK_MB:=auto}"
# copy_data.sh logs each table's progress this often while tables load.
: "${COPY_PROGRESS_SECONDS:=30}"
# How many times copy_data.sh tries a table again when a connection is
# refused or lost (Heroku's "too many connections for role" while the app's
# pool is at its peak), and the seconds it waits before the first retry. Each
# wait is that much longer than the one before: 10, 20, 30, 40, 50 seconds.
: "${COPY_RETRIES:=5}"
: "${COPY_RETRY_SECONDS:=10}"
# How long Build indexes waits, in seconds, for Render's database to answer
# again when it stops answering mid-build (a restart or a failover).
: "${INDEX_RENDER_WAIT:=900}"
: "${CUTOVER_KICK_TIMEOUT:=0}"
# How long start_sync.sh waits for Bucardo to validate the sync and run it.
: "${SYNC_START_TIMEOUT:=600}"
# How much table data status.sh counts exactly per database on each run (the
# app runs it every 30s), smallest tables first; the rest are estimated.
: "${STATUS_EXACT_COUNT_MB:=32}"
# keys.sh warns about the free disk adding replication keys takes on Heroku
# only from this percentage of the database's size (a number, 0 = always).
: "${KEYS_DISK_WARN_PERCENT:=5}"
export SYNC_NAME SCHEMAS PGCONNECT_TIMEOUT PGAPPNAME WATCHDOG_INTERVAL \
  LOG_ROTATE_MB INDEX_MAINTENANCE_WORK_MEM COPY_JOBS COPY_CHUNK_MB COPY_PROGRESS_SECONDS COPY_RETRIES COPY_RETRY_SECONDS INDEX_RENDER_WAIT CUTOVER_KICK_TIMEOUT SYNC_START_TIMEOUT \
  STATUS_EXACT_COUNT_MB KEYS_DISK_WARN_PERCENT

# Locale for tools; C.UTF-8 always exists in Debian.
LC_ALL="${LC_ALL:-C.UTF-8}"
export LC_ALL

# shellcheck source=sandbox/lib.sh
. "$MIGRATE_HOME/lib.sh"

if [ -n "${MIGRATE_ENV_FALLBACK:-}" ]; then
  load_env_file "$MIGRATE_ENV_FALLBACK"
fi
