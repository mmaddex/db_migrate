# shellcheck shell=bash
#
# Helpers shared by the /opt/migrate scripts. Sourced by env.sh; do not
# source directly.
#
# Rules every helper follows:
#   * Never print a connection URL or password. Use `redact` on any output
#     that might echo one (psql errors, Bucardo logs).
#   * Stay portable bash (no associative arrays or mapfile): the unit tests
#     in test/unit run these helpers outside the image too.

# ---------------------------------------------------------------- logging --

ts() { date -u +%Y-%m-%dT%H:%M:%SZ; }

_log_line() {
  local level="$1"; shift
  local line
  line="$(ts) [$(basename "$0" .sh)] $level $*"
  printf '%s\n' "$line" >&2
  if [ -d "$LOG_DIR" ] && [ -w "$LOG_DIR" ]; then
    printf '%s\n' "$line" >>"$LOG_DIR/migrate.log" 2>/dev/null || true
  fi
}
log()  { _log_line INFO "$@"; }
warn() { _log_line WARN "$@"; }
die()  { _log_line ERROR "$@"; exit 1; }

# Print a section header to stdout (reports, not logs).
say() { printf '%s\n' "$*"; }

# ------------------------------------------------------------ environment --

# Load KEY=VALUE lines without evaluating them as shell. Supports optional
# `export ` prefixes, blank lines, comments and single or double quotes.
load_env_file() {
  local file="$1" line key value
  [ -r "$file" ] || die "cannot read env file"
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line#"${line%%[![:space:]]*}"}"
    case "$line" in ''|'#'*) continue ;; esac
    line="${line#export }"
    key="${line%%=*}"
    value="${line#*=}"
    [ "$key" != "$line" ] || continue
    case "$key" in *[!A-Za-z0-9_]*|[0-9]*|'') continue ;; esac
    case "$value" in
      \"*\") value="${value#\"}"; value="${value%\"}" ;;
      \'*\') value="${value#\'}"; value="${value%\'}" ;;
    esac
    export "$key=$value"
  done <"$file"
}

require_env() {
  local name
  for name in "$@"; do
    if [ -z "$(eval "printf '%s' \"\${$name:-}\"")" ]; then
      die "$name is not set (pass it in migration.env with --env-file)"
    fi
  done
}

# ---------------------------------------------------------------- secrets --

# Replace every password and full URL we know about with ****. Reads the
# secrets from the environment, never from argv.
redact() {
  perl -pe '
    BEGIN {
      $| = 1;  # line by line, so progress reaches the job log as it happens
      @s = ();
      for my $k (qw(HEROKU_DATABASE_URL RENDER_DATABASE_URL RENDER_DATABASE_URL_NOGRANT SLACK_WEBHOOK_URL
                    RENDER_SUPERUSER_PASSWORD RENDER_SUPERUSER_VERIFIER)) {
        my $u = $ENV{$k} // "";
        next unless length $u;
        push @s, $u;
        if ($u =~ m{^[a-z]+://[^:/@]*:([^@]*)@}i) {
          my $p = $1; push @s, $p if length $p;
          (my $d = $p) =~ s/%([0-9A-Fa-f]{2})/chr(hex($1))/ge; push @s, $d if length $d;
        }
      }
      @s = sort { length($b) <=> length($a) } @s;
    }
    for my $s (@s) { s/\Q$s\E/****/g }
  '
}

# url_field URL FIELD -> prints one field of a postgres:// URL, decoded.
# FIELD is one of: user password host port dbname query.
url_field() {
  URL_IN="$1" perl -e '
    my ($f) = @ARGV;
    my $u = $ENV{URL_IN};
    $u =~ m{^postgres(?:ql)?://(?:([^:@/]*)(?::([^@]*))?@)?(\[[^\]]+\]|[^:/?]*)(?::(\d+))?(?:/([^?]*))?(?:\?(.*))?$}i
      or exit 2;
    my %p = (user => $1, password => $2, host => $3, port => $4, dbname => $5, query => $6);
    my $v = $p{$f} // "";
    $v =~ s/%([0-9A-Fa-f]{2})/chr(hex($1))/ge unless $f eq "query";
    $v =~ s/^\[(.*)\]$/$1/ if $f eq "host";
    print $v;
  ' "$2"
}

url_is_valid() {
  local host
  host="$(url_field "$1" host 2>/dev/null)" || return 1
  [ -n "$host" ] && [ -n "$(url_field "$1" dbname)" ]
}

# url_database URL -> host:port/dbname, to tell whether two URLs reach the
# same database.
url_database() {
  local port
  port="$(url_field "$1" port)"
  printf '%s:%s/%s' "$(url_field "$1" host | tr '[:upper:]' '[:lower:]')" "${port:-5432}" "$(url_field "$1" dbname)"
}

# The role the app logs in as on Render: the user in RENDER_DATABASE_URL.
# Once the steps log in as the Render superuser instead (below), cutover
# gives what that user created to this role.
render_app_role() { url_field "${RENDER_DATABASE_URL:-}" user; }

# The Render superuser, for when the app role can't set
# session_replication_role (Render's default role can't): MIGRATION_SUPER_USER,
# which preflight creates with the password the app generated for this
# migration (RENDER_SUPERUSER_PASSWORD) and Render support makes a superuser.
# Only the app and this sandbox ever have that password.
render_superuser_configured() { [ -n "${RENDER_SUPERUSER_PASSWORD:-}" ]; }
render_superuser_role() { printf '%s' "$MIGRATION_SUPER_USER"; }
# Whether the steps log in as it: preflight marks it (render.superuser) once
# it can set session_replication_role, and [render] is that user from then on.
render_superuser_in_use() { render_superuser_configured && has_state render.superuser; }

# While the steps log in as the Render superuser, it owns everything they
# create, so until cutover the app role couldn't read any of it. This SQL
# grants the app role read-only access: USAGE on the migrated schemas and on
# the schemas their extensions live in, and SELECT on their tables, views,
# materialized views and sequences. SELECT on a sequence reads it; nextval
# needs USAGE, which it doesn't get. Bucardo's own schema is left out.
# Idempotent. Prints nothing when the steps log in as the app role, which
# owns what they create. Cutover's REASSIGN OWNED then makes the app role the
# owner, with every privilege, and these grants fold into the owner's.
app_read_grant_sql() {
  render_superuser_in_use || return 0
  local role
  role="$(lit "$(render_app_role)")"
  cat <<SQL
DO \$grant\$
DECLARE s text;
BEGIN
  FOR s IN
    SELECT n.nspname FROM pg_catalog.pg_namespace n
    WHERE (n.nspname = ANY ($(schemas_sql))
           OR n.oid IN (SELECT extnamespace FROM pg_catalog.pg_extension))
      AND n.nspname NOT IN ('pg_catalog', 'information_schema', 'bucardo')
    ORDER BY 1
  LOOP
    EXECUTE pg_catalog.format('GRANT USAGE ON SCHEMA %I TO %I', s, $role);
    EXECUTE pg_catalog.format('GRANT SELECT ON ALL TABLES IN SCHEMA %I TO %I', s, $role);
    EXECUTE pg_catalog.format('GRANT SELECT ON ALL SEQUENCES IN SCHEMA %I TO %I', s, $role);
  END LOOP;
END
\$grant\$;
SQL
}

# One service file section. With USER, logs in as USER with PASSWORD instead
# of the URL's user. sslmode defaults to require unless the URL sets it; with
# NO_CHANNEL_BINDING, channel_binding defaults to disable unless the URL sets
# it. Render's external endpoint fails SCRAM channel binding for roles
# created after the database ("SCRAM channel binding check failed"), though
# not for the role Render created.
service_section() { # NAME URL [USER PASSWORD [NO_CHANNEL_BINDING]]
  local name="$1" url="$2" user="${3:-}" password="${4:-}" no_cb="${5:-}" key val pair query
  if [ -z "$user" ]; then
    user="$(url_field "$url" user)"; password="$(url_field "$url" password)"
  fi
  printf '[%s]\n' "$name"
  printf 'host=%s\n' "$(url_field "$url" host)"
  val="$(url_field "$url" port)"; printf 'port=%s\n' "${val:-5432}"
  printf 'dbname=%s\n' "$(url_field "$url" dbname)"
  [ -z "$user" ] || printf 'user=%s\n' "$user"
  [ -z "$password" ] || printf 'password=%s\n' "$password"
  query="$(url_field "$url" query)"
  if [ -n "$query" ]; then
    printf '%s\n' "$query" | tr '&' '\n' | while IFS= read -r pair || [ -n "$pair" ]; do
      key="${pair%%=*}"; val="${pair#*=}"
      case "$key" in ''|*[!a-z_]*) continue ;; esac
      printf '%s=%s\n' "$key" "$(printf '%s' "$val" | perl -pe 's/%([0-9A-Fa-f]{2})/chr(hex($1))/ge')"
    done
  fi
  case "&$query" in *'&sslmode='*) ;; *) printf 'sslmode=require\n' ;; esac
  # A CREATE INDEX CONCURRENTLY on a large table sends nothing for hours, and
  # libpq's first keepalive otherwise waits for the kernel's default of two
  # hours. A NAT or proxy on the way can drop the quiet connection before
  # then. The client then fails while the database keeps building, and the
  # next build on that table deadlocks with the orphan. These keep the
  # connection busy enough and notice a dead one in about six minutes.
  for pair in keepalives_idle=60 keepalives_interval=30 keepalives_count=10; do
    case "&$query" in *"&${pair%%=*}="*) ;; *) printf '%s\n' "$pair" ;; esac
  done
  if [ -n "$no_cb" ]; then
    case "&$query" in *'&channel_binding='*) ;; *) printf 'channel_binding=disable\n' ;; esac
  fi
  printf 'application_name=%s\n\n' "$PGAPPNAME"
}

# The Render superuser's section, if there is one.
render_superuser_section() { # NAME
  if render_superuser_configured; then
    service_section "$1" "$RENDER_DATABASE_URL" "$MIGRATION_SUPER_USER" "$RENDER_SUPERUSER_PASSWORD" no_channel_binding
  fi
}

# Writes the libpq service file (mode 0600):
#   [heroku]        HEROKU_DATABASE_URL
#   [render_app]    RENDER_DATABASE_URL, the role the app logs in as
#   [render_super]  the Render superuser, if there is one
#   [render]        what the steps use: [render_super] once preflight has
#                   confirmed it (render_superuser_in_use), else [render_app]
write_service_file() {
  local tmp var old_umask
  for var in HEROKU_DATABASE_URL RENDER_DATABASE_URL; do
    if [ -n "${!var:-}" ] && ! url_is_valid "${!var}"; then die "$var is not a valid postgres:// URL"; fi
  done
  old_umask="$(umask)"
  umask 077
  mkdir -p "$(dirname "$PGSERVICEFILE")" || { umask "$old_umask"; die "cannot create $(dirname "$PGSERVICEFILE")"; }
  tmp="$PGSERVICEFILE.tmp.$$"
  {
    [ -z "${HEROKU_DATABASE_URL:-}" ] || service_section heroku "$HEROKU_DATABASE_URL"
    if [ -n "${RENDER_DATABASE_URL:-}" ]; then
      service_section render_app "$RENDER_DATABASE_URL"
      render_superuser_section render_super
      if render_superuser_in_use; then render_superuser_section render; else service_section render "$RENDER_DATABASE_URL"; fi
    fi
  } >"$tmp"
  mv "$tmp" "$PGSERVICEFILE"
  umask "$old_umask"
}

# Password contains a colon (Getsafe hit problems with this).
url_password_has_colon() {
  case "$(url_field "$1" password)" in *:*) return 0 ;; esac
  return 1
}

# ------------------------------------------------------------------- psql --

_psql() {
  PGOPTIONS="${PGOPTIONS:-} -c client_min_messages=warning" psql -X -q -v ON_ERROR_STOP=1 --no-psqlrc "$@"
}
# Tuples-only, unaligned, tab-separated.
psql_src() { _psql -At -F $'\t' -d "$SRC_SERVICE" "$@"; }
psql_dst() { _psql -At -F $'\t' -d "$DST_SERVICE" "$@"; }
# Render as the app role, and as the Render superuser, whichever [render] is.
psql_app()   { _psql -At -F $'\t' -d "service=render_app" "$@"; }
psql_super() { _psql -At -F $'\t' -d "service=render_super" "$@"; }
# Local control database (Bucardo's), over the unix socket.
psql_ctl() { _psql -At -F $'\t' -h "$PG_SOCKET_DIR" -U postgres -d "${CTL_DB:-bucardo}" "$@"; }

# Runs a SQL file with psql, printing each statement before it runs and its
# result (command tag, notices, errors, time) after. Extra arguments go to
# psql, e.g. --single-transaction. keys.sh and fix.sh run reviewed SQL with it.
run_sql() { # run_sql <service> <label> <file> [psql args...]
  local svc="$1" label="$2" file="$3" rc=0
  shift 3
  say ""
  say "=== $label: psql -f $(basename "$file")"
  PGOPTIONS="-c client_min_messages=notice" psql -X --no-psqlrc -v ON_ERROR_STOP=1 -d "$svc" "$@" \
    -c '\timing on' -c '\set ECHO all' -f "$file" </dev/null 2>&1 | redact || rc=$?
  if [ $rc = 0 ]; then say "=== $label: done"; else say "=== $label: failed (psql exit $rc)"; fi
  return $rc
}

# SQL that a preflight warning shows and the app can run for people (Run it
# for me). runnable_sql render|heroku SQL prints SQL, to go between the
# warning's backticks, and saves it as $FIX_DIR/<sha256>.sql with an entry in
# fixes.json. fix.sh runs a file only by that hash, which the web app takes
# from the SQL the page showed. SQL that redact would change isn't saved: the
# page couldn't show what would run. SQL only Render support can run (role
# attributes) doesn't go through here.
reset_runnable_sql() {
  rm -rf "$FIX_DIR"
  mkdir -p "$FIX_DIR"
  printf '[]\n' >"$FIX_DIR/fixes.json"
}
runnable_sql() { # render|heroku SQL
  local db="$1" sql="$2" sha
  printf '%s' "$sql"
  [ "$(printf '%s' "$sql" | redact)" = "$sql" ] || return 0
  sha="$(printf '%s' "$sql" | sha256sum | cut -d' ' -f1)"
  printf '%s' "$sql" >"$FIX_DIR/$sha.sql"
  jq --arg sha "$sha" --arg db "$db" --arg sql "$sql" '. + [{sha: $sha, db: $db, sql: $sql}] | unique_by(.sha)' \
    "$FIX_DIR/fixes.json" >"$FIX_DIR/fixes.json.tmp" && mv "$FIX_DIR/fixes.json.tmp" "$FIX_DIR/fixes.json"
}

# SQL array literal of the configured schemas: ARRAY['public','app'].
schemas_sql() {
  local out="" s
  local IFS=','
  for s in $SCHEMAS; do
    s="$(printf '%s' "$s" | tr -d '[:space:]')"
    [ -n "$s" ] || continue
    s="$(printf '%s' "$s" | sed "s/'/''/g")"
    out="${out:+$out,}'$s'"
  done
  [ -n "$out" ] || die "SCHEMAS is empty"
  printf 'ARRAY[%s]::text[]' "$out"
}

# The tables pg-migrate migrates, as a condition on pg_class c joined to
# pg_namespace n: ordinary and partitioned tables in the configured schemas
# that no extension owns. An extension's own tables, such as PostGIS's
# spatial_ref_sys when PostGIS lives in public, aren't the app's: Load
# schema's CREATE EXTENSION creates and fills them on Render. The platform's
# superuser owns them on Heroku, so the Heroku role can't put Bucardo's
# triggers on them, and on Render they aren't ours to truncate. Rows someone
# added to one stay behind; preflight warns about PostGIS's (custom SRIDs).
migrated_tables_where() {
  printf '%s' "c.relkind IN ('r','p') AND n.nspname = ANY ($(schemas_sql))
    AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_depend x
                    WHERE x.classid = 'pg_catalog.pg_class'::regclass AND x.objid = c.oid AND x.deptype = 'e')"
}

# The migrated tables (migrated_tables_where), as quoted schema.table names,
# one per line. $1 is psql_src or psql_dst.
list_tables() {
  "$1" -c "
    SELECT quote_ident(n.nspname) || '.' || quote_ident(c.relname)
    FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE $(migrated_tables_where)
    ORDER BY 1"
}

# Every index on a table in the configured schemas, as quoted schema.index
# names, one per line. Sorted here rather than in SQL so two databases with
# different collations give comm the same order. $1 is psql_src or psql_dst.
list_indexes() {
  "$1" -c "
    SELECT quote_ident(n.nspname) || '.' || quote_ident(c.relname)
    FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid
    JOIN pg_class t ON t.oid = i.indrelid JOIN pg_namespace n ON n.oid = t.relnamespace
    WHERE n.nspname = ANY ($(schemas_sql))" | LC_ALL=C sort
}

# Invalid indexes in the configured schemas, left by a failed or interrupted
# CREATE INDEX CONCURRENTLY (or REINDEX CONCURRENTLY), or still being built
# by one, as quoted schema.index names sorted like list_indexes. $1 is
# psql_dst (the default) or psql_src.
invalid_indexes() {
  "${1:-psql_dst}" -c "
    SELECT quote_ident(n.nspname)||'.'||quote_ident(c.relname)
    FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE NOT i.indisvalid AND n.nspname = ANY ($(schemas_sql))" | LC_ALL=C sort
}

# The indexes Build indexes and Cut over compare: list_indexes without the
# ones invalid on Heroku. pg_dump leaves those out, so Render never gets them,
# and Heroku's queries don't use them either. They're left out on both sides,
# so a copy someone built on Render isn't reported as extra. $1 is psql_src
# or psql_dst.
compared_indexes() {
  local all ignored
  all="$(list_indexes "$1")" || return 1
  ignored="$(invalid_indexes psql_src)" || return 1
  LC_ALL=C comm -23 <(printf '%s\n' "$all") <(printf '%s\n' "$ignored") | grep . || true
}

# index_statement_names STATEMENT -> "schema.index<TAB>schema.table" for one
# CREATE INDEX statement as indexes.sql has it. pg_dump quotes names as
# quote_ident does, so they match list_indexes and invalid_indexes. Fails for
# anything else.
index_statement_names() {
  STMT_IN="$1" perl -e '
    my $ident = qr/(?:"(?:[^"]|"")*"|[^\s."(]+)/;
    $ENV{STMT_IN} =~ /^CREATE (?:UNIQUE )?INDEX (?:CONCURRENTLY )?(?:IF NOT EXISTS )?($ident) ON (?:ONLY )?($ident)\.($ident) /
      or exit 1;
    print "$2.$1\t$2.$3\n";'
}

# index_failure INDEX -> "time<TAB>error" of the last failure the latest
# Build indexes run recorded for INDEX (schema.index), or nothing.
index_failure() {
  [ -f "$INDEX_FAILURES" ] || return 0
  awk -F'\t' -v i="$1" '$1 == i { r = $2 "\t" $3 } END { if (r != "") print r }' "$INDEX_FAILURES"
}

# index_failure_hint ERROR -> what to do about an index build that failed
# with ERROR (or with no recorded error), in one line.
index_failure_hint() {
  case "$1" in
    *'No space left on device'*|*'could not extend file'*|*'could not write to file'*)
      echo "Render's database ran out of disk. Add storage to it, then run Build indexes again." ;;
    *'out of memory'*|*'could not resize shared memory'*|*'Cannot allocate memory'*)
      echo "Render's database ran out of memory. Run Build indexes again. If it fails the same way, move the database to an instance with more memory." ;;
    *'deadlock detected'*)
      echo "Another session on Render locked the table during the build, such as an ANALYZE, a VACUUM, another index build or a schema change. Run Build indexes again." ;;
    *'could not create unique index'*)
      echo "Render has rows that break this unique index, although Heroku's copy of the index holds: the error names the key. Replication may have diverged, or Render's collation may compare the key differently. Compare those rows on both sides before you run Build indexes again." ;;
    *'canceling statement due to user request'*)
      echo "Someone cancelled the build on Render. Run Build indexes again." ;;
    *'terminating connection'*|*'server closed the connection'*|*'connection to server'*|*'SSL SYSCALL'*|*'SSL connection has been closed'*|*'could not receive data'*|*'the database system is'*|*'no connection to the server'*)
      echo "The connection to Render failed mid-build: the database restarted, the network failed, or someone ended the session. Run Build indexes again." ;;
    *)
      echo "A failed or interrupted build left it invalid, and queries can't use it. Run Build indexes again: it drops and rebuilds invalid indexes." ;;
  esac
}

# Splits CREATE INDEX statements, one per line in file $1 (as indexes.sql
# has them), into one file per table in directory $2, each with that table's
# statements in their original order. sort lists the files in the order
# their tables first appear. Build indexes runs the files in parallel and
# each file's statements one after another: two builds on one table deadlock.
group_index_statements() {
  perl -e '
    my ($in, $dir) = @ARGV;
    my $ident = qr/(?:"(?:[^"]|"")*"|[^\s."(]+)/;
    my (%file, $n);
    open my $f, "<", $in or die "$in: $!\n";
    while (my $s = <$f>) {
      next unless $s =~ /\S/;
      $s =~ /^CREATE (?:UNIQUE )?INDEX (?:CONCURRENTLY )?(?:IF NOT EXISTS )?$ident ON (?:ONLY )?($ident\.$ident) /
        or die "no table in: $s";
      $file{$1} //= sprintf "%s/%06d.sql", $dir, $n++;
      open my $o, ">>", $file{$1} or die "$file{$1}: $!\n";
      print $o $s;
      close $o;
    }' "$1" "$2"
}

# SELECT of the unique indexes Bucardo uses as keys: for each table in
# $SCHEMAS without a primary key, the index bucardo.validate_goat picks (a
# unique index with no predicate and no expressions, the one with the fewest
# columns, the newest on a tie), as quoted schema.index names. keys.sql
# reports the same choice in detail.
bucardo_key_indexes_sql() {
  printf '%s' "
  SELECT quote_ident(n.nspname) || '.' || quote_ident(ic.relname)
  FROM pg_class c
  JOIN pg_namespace n ON n.oid = c.relnamespace
  CROSS JOIN LATERAL (
    SELECT i.indexrelid FROM pg_index i
    WHERE i.indrelid = c.oid AND i.indisunique AND i.indpred IS NULL AND i.indexprs IS NULL
    ORDER BY i.indnatts, i.indexrelid DESC LIMIT 1) k
  JOIN pg_class ic ON ic.oid = k.indexrelid
  WHERE $(migrated_tables_where)
    AND NOT EXISTS (SELECT 1 FROM pg_constraint p WHERE p.conrelid = c.oid AND p.contype = 'p')"
}

# ----------------------------------------------------------- client tools --

# The oldest Postgres major pg-migrate supports, on either side. keys.sh's
# backfill needs 14's TID range scans: on 13 each batch reads the whole table.
export PG_MIN_MAJOR=14

# Major version of a server. $1 is psql_src or psql_dst.
server_major() {
  local v
  v="$("$1" -c 'SHOW server_version_num' </dev/null)" || return 1
  case "$v" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s\n' "$((v / 10000))"
}

# pick_client_major SRC DST MAJOR...: which of the client majors MAJOR...
# should dump a source of major SRC for a target of major DST.
#
# pg_dump refuses to dump a server newer than itself, and its output is only
# meant to load into its own major or a newer one. So: the newest major from
# SRC up to DST (SRC's own when the target is older than the source). When
# the target is older than every major that can read the source, the oldest
# of those; preflight warns that its output may not load into the target.
# Fails when no major is >= SRC.
pick_client_major() {
  local src="$1" dst="$2" hi best="" low="" m
  shift 2
  hi=$(( dst > src ? dst : src ))
  for m in "$@"; do
    [ "$m" -ge "$src" ] || continue
    if [ "$m" -le "$hi" ] && { [ -z "$best" ] || [ "$m" -gt "$best" ]; }; then best="$m"; fi
    if [ -z "$low" ] || [ "$m" -lt "$low" ]; then low="$m"; fi
  done
  best="${best:-$low}"
  [ -n "$best" ] || return 1
  printf '%s\n' "$best"
}

# The pg_dump and pg_restore of one client major.
client_pg_dump() {
  local bin="/usr/lib/postgresql/$1/bin/pg_dump"
  [ -x "$bin" ] || return 1
  printf '%s\n' "$bin"
}
client_pg_restore() {
  local bin="/usr/lib/postgresql/$1/bin/pg_restore"
  [ -x "$bin" ] || return 1
  printf '%s\n' "$bin"
}

# Picks the client tools for this migration's two servers. Sets
# PG_CLIENT_MAJOR, PG_DUMP and PG_RESTORE.
use_client_tools() {
  local src dst
  src="$(server_major psql_src)" || die "cannot read the source's server version"
  dst="$(server_major psql_dst)" || die "cannot read the target's server version"
  # shellcheck disable=SC2086  # PG_CLIENT_MAJORS is a space-separated list
  PG_CLIENT_MAJOR="$(pick_client_major "$src" "$dst" $PG_CLIENT_MAJORS)" \
    || die "no client tools in this image can dump Postgres $src (it has $PG_CLIENT_MAJORS); rebuild it with $src in PG_CLIENT_MAJORS"
  PG_DUMP="$(client_pg_dump "$PG_CLIENT_MAJOR")" || die "pg_dump $PG_CLIENT_MAJOR is not installed in this image"
  PG_RESTORE="$(client_pg_restore "$PG_CLIENT_MAJOR")" || die "pg_restore $PG_CLIENT_MAJOR is not installed in this image"
  export PG_CLIENT_MAJOR PG_DUMP PG_RESTORE
}

# --------------------------------------------------------------- privileges --

# Postgres refuses to run as root, and Bucardo files belong to $RUN_USER.
# When the sandbox shell is root, prepare runtime directories and re-exec
# the calling script as $RUN_USER. Usage: ensure_run_user "$@"
ensure_run_user() {
  if [ "$(id -u)" != 0 ] || [ -n "${MIGRATE_NO_DROP:-}" ]; then
    return 0
  fi
  if ! id "$RUN_USER" >/dev/null 2>&1; then
    die "running as root but user $RUN_USER does not exist"
  fi
  install -d -o "$RUN_USER" -g "$RUN_USER" -m 2775 "$PG_SOCKET_DIR"
  install -d -o "$RUN_USER" -g "$RUN_USER" -m 0755 "$BUCARDO_PIDDIR" "$WORK_DIR" \
    "$LOG_DIR" "$ARTIFACT_DIR" "$STATE_DIR" "$JOB_DIR"
  install -d -o "$RUN_USER" -g "$RUN_USER" -m 0700 "$SECRETS_DIR"
  # A copied-in fallback env file is root-owned; the run user must read it.
  if [ -n "${MIGRATE_ENV_FALLBACK:-}" ]; then
    chown "$RUN_USER" "$MIGRATE_ENV_FALLBACK" "$(dirname "$MIGRATE_ENV_FALLBACK")" 2>/dev/null || true
    chmod 0600 "$MIGRATE_ENV_FALLBACK" 2>/dev/null || true
  fi
  local self
  self="$(readlink -f "$0")"
  exec runuser -u "$RUN_USER" -- "$self" "$@"
}

# Make sure the runtime directories exist when not root.
ensure_dirs() {
  mkdir -p "$LOG_DIR" "$ARTIFACT_DIR" "$STATE_DIR" "$JOB_DIR" 2>/dev/null \
    || die "cannot create $WORK_DIR subdirectories as $(id -un)"
}

# One mutating script at a time. Read-only scripts (status, preflight) and
# the watchdog do not take the lock. No-op where flock is missing.
#
# A script that holds the lock runs another one under it by setting
# MIGRATE_LOCK_HELD=1 for that command (Copy data runs start_sync.sh): the
# child inherits fd 9, so the lock stays held. The variable is cleared here
# so the child's own children (Bucardo, the watchdog) don't inherit it.
acquire_lock() {
  if [ -n "${MIGRATE_LOCK_HELD:-}" ]; then
    unset MIGRATE_LOCK_HELD
    return 0
  fi
  command -v flock >/dev/null 2>&1 || return 0
  exec 9>"$STATE_DIR/migrate.lock"
  if ! flock -n 9; then
    die "another migration step is running (lock $STATE_DIR/migrate.lock held)"
  fi
}

# ------------------------------------------------------------------ state --

mark_state()  { ts >"$STATE_DIR/$1"; }
has_state()   { [ -f "$STATE_DIR/$1" ]; }
state_time()  { if [ -f "$STATE_DIR/$1" ]; then cat "$STATE_DIR/$1"; fi; }
clear_state() { local n; for n in "$@"; do rm -f "$STATE_DIR/$n"; done; }

# ---------------------------------------------------------------- confirm --

# Destructive scripts require --confirm. Usage: require_confirm "$@"
require_confirm() {
  local a
  for a in "$@"; do [ "$a" = "--confirm" ] && return 0; done
  die "this step is destructive; rerun with --confirm"
}
has_flag() {
  local flag="$1" a; shift
  for a in "$@"; do [ "$a" = "$flag" ] && return 0; done
  return 1
}

# -------------------------------------------------------------- processes --

# A zombie (exited, not yet reaped) still answers kill -0. Sandboxes may run
# a PID 1 that never reaps orphans, so treat zombies as dead.
pid_alive() {
  [ -n "${1:-}" ] && kill -0 "$1" 2>/dev/null || return 1
  case "$(ps -o stat= -p "$1" 2>/dev/null)" in Z*|'') return 1 ;; esac
  return 0
}

local_pg_running() {
  pg_isready -q -h "$PG_SOCKET_DIR" -p 5432 >/dev/null 2>&1
}

bucardo_mcp_pid() {
  local f="$BUCARDO_PIDDIR/bucardo.mcp.pid"
  [ -r "$f" ] && head -n1 "$f" | tr -dc '0-9'
}
bucardo_running() { pid_alive "$(bucardo_mcp_pid)"; }

# Whether the MCP has finished starting. Once it has validated the syncs, it
# names the ones it activated in its process title ("Bucardo Master Control
# Program v5.6.0. Active syncs: a,b"). Until then it's connecting to the
# databases and validating tables, which can take minutes on a large schema.
bucardo_mcp_ready() {
  local pid
  pid="$(bucardo_mcp_pid)"
  pid_alive "$pid" || return 1
  tr '\0' '\n' <"/proc/$pid/cmdline" 2>/dev/null | head -n1 | grep -q 'Active syncs:'
}

# The sync's controller (CTL). The MCP starts one for each sync it activates,
# and it stays up between runs.
bucardo_ctl_pid() {
  local f="$BUCARDO_PIDDIR/bucardo.ctl.sync.$SYNC_NAME.pid"
  [ -r "$f" ] && head -n1 "$f" | tr -dc '0-9'
}
bucardo_sync_running() { pid_alive "$(bucardo_ctl_pid)"; }

# Bucardo is up but isn't running the sync. Bucardo 5.6.0 gets stuck like this
# when a database is unreachable while the MCP starts, or while it restarts
# itself after a database error: the sync fails validation, and the MCP never
# validates it again, even once the database answers. Changes on the source
# queue up in Bucardo's delta tables there until Bucardo restarts.
# `bucardo reload sync` refuses an inactive sync, and `bucardo reload`
# activates it without kicking it, so only a restart (restart_bucardo)
# replicates what queued up.
bucardo_sync_missing() { bucardo_running && bucardo_mcp_ready && ! bucardo_sync_running; }

# Wait up to $1 seconds for Bucardo to run the sync. Fails sooner if the MCP
# exits, or finishes starting without the sync. Prints why it failed.
wait_for_sync() {
  local timeout="$1" waited=0 missing=0
  while ! bucardo_sync_running; do
    bucardo_running || { echo "Bucardo stopped; see $LOG_DIR/log.bucardo"; return 1; }
    # The MCP starts the controller right after it activates the sync.
    if bucardo_mcp_ready; then missing=$((missing + 1)); else missing=0; fi
    if [ "$missing" -gt 5 ]; then
      echo "Bucardo started without sync $SYNC_NAME: it could not validate it (is each database reachable?). See $LOG_DIR/log.bucardo"
      return 1
    fi
    [ "$waited" -lt "$timeout" ] || { echo "Bucardo is still starting after ${timeout}s; see $LOG_DIR/log.bucardo"; return 1; }
    sleep 1
    waited=$((waited + 1))
  done
}

# Start Bucardo and wait up to 30s for its MCP. Another process (the
# watchdog, start_sync.sh) starting it at the same moment counts as success.
start_bucardo() { # REASON
  bucardo_cli start "$1" 2>&1 | redact >&2 || bucardo_running || return 1
  local i=0
  while ! bucardo_running && [ $i -lt 30 ]; do sleep 1; i=$((i + 1)); done
  bucardo_running
}

# Stop Bucardo, wait for it to exit, and start it again. A fresh start
# validates the sync again and kicks it.
restart_bucardo() { # REASON
  stop_bucardo_intentionally
  clear_state bucardo.stopped_intentionally
  if bucardo_running; then
    warn "Bucardo did not stop; not starting another"
    return 1
  fi
  start_bucardo "$1"
}

# Both databases accept a connection and answer a query.
databases_reachable() {
  psql_src -c 'SELECT 1' </dev/null >/dev/null 2>&1 && psql_dst -c 'SELECT 1' </dev/null >/dev/null 2>&1
}

# Heroku limits connections per database user (the role's CONNECTION LIMIT:
# "too many connections for role"), and the app, these steps and Bucardo
# usually log in as the same user. Prints one line:
#   limit<TAB>role|server<TAB>sessions in use<TAB>who holds them
# The limit is the role's, or, for a role without one or a superuser, the
# server's max_connections less the slots it reserves; in use then counts
# every user's sessions. Who holds them is "<application_name>: <count>
# (<count> <state>, ...)" per application, most first. The session that asks
# isn't counted. Another role's sessions show no state.
src_connections() {
  psql_src -c "SET statement_timeout = '15s'" -c "
    WITH me AS (
      SELECT r.oid, r.rolconnlimit >= 0 AND NOT r.rolsuper AS by_role,
             CASE WHEN r.rolconnlimit >= 0 AND NOT r.rolsuper THEN r.rolconnlimit
                  WHEN r.rolsuper THEN current_setting('max_connections')::int
                  ELSE current_setting('max_connections')::int - current_setting('superuser_reserved_connections')::int
                       - coalesce(nullif(current_setting('reserved_connections', true), ''), '0')::int
             END AS lim
      FROM pg_roles r WHERE r.rolname = current_user),
    s AS (
      SELECT coalesce(nullif(a.application_name, ''), 'no application_name') AS app, a.state
      FROM pg_stat_activity a, me
      WHERE a.pid <> pg_backend_pid()
        AND coalesce(a.backend_type, CASE WHEN a.usesysid IS NULL THEN '' ELSE 'client backend' END) = 'client backend'
        AND (a.usesysid = me.oid OR NOT me.by_role)),
    per_state AS (SELECT app, state, count(*) AS n FROM s GROUP BY 1, 2),
    per_app AS (
      SELECT app, sum(n) AS n,
             string_agg(n || ' ' || state, ', ' ORDER BY n DESC, state) FILTER (WHERE state IS NOT NULL) AS states
      FROM per_state GROUP BY app)
    SELECT me.lim, CASE WHEN me.by_role THEN 'role' ELSE 'server' END, (SELECT count(*) FROM s),
           coalesce((SELECT string_agg(app || ': ' || n || coalesce(' (' || states || ')', ''), '; ' ORDER BY n DESC, app)
                     FROM per_app), 'none')
    FROM me" </dev/null
}

# Whether the error text in the files named is a connection that failed and
# may work if tried again: refused while the user or the server is at its
# connection limit, or while the server restarts, or lost on the way.
# Not a wrong password or a missing database: trying again doesn't help.
connection_error() { # FILE...
  cat "$@" 2>/dev/null | grep -qiE 'too many connections|too many clients|remaining connection slots are reserved|server closed the connection unexpectedly|could not receive data from server|could not send data to server|SSL SYSCALL error|SSL connection has been closed unexpectedly|terminating connection due to administrator command|the database system is (starting up|shutting down|in recovery mode|not yet accepting connections)|Connection refused|Connection timed out|Connection reset by peer|timeout expired|could not translate host name|Network is unreachable|no connection to the server'
}

# ------------------------------------------------------------- copy plan --
# Copy data copies a table as one stream unless it's larger than a chunk.
# Then it copies the table in chunks, each a range of its blocks on Heroku
# (ctid ranges), all from the same snapshot, so more than one job can copy
# that table at once. A job is one connection on each side, whatever it
# copies, so splitting doesn't add connections; COPY_JOBS does.

# Whether COPY_CHUNK_MB is a value copy_chunk_bytes takes: auto, 0 (never
# split) or a whole number of MB.
copy_chunk_mb_ok() { # VALUE
  case "$1" in auto) return 0 ;; ''|*[!0-9]*) return 1 ;; esac
}

# The chunk size in bytes for TOTAL bytes of tables copied by JOBS jobs, 0
# for no splitting. CHUNK_MB auto aims at about 8 items per job, so the job
# that gets the last item finishes soon after the others, between 1 GB and
# 32 GB a chunk.
copy_chunk_bytes() { # TOTAL JOBS CHUNK_MB
  awk -v total="$1" -v jobs="$2" -v mb="$3" 'BEGIN {
    if (mb == "auto") {
      c = total / (jobs * 8)
      if (c < 1024 ^ 3) c = 1024 ^ 3
      if (c > 32 * 1024 ^ 3) c = 32 * 1024 ^ 3
    } else c = mb * 1024 * 1024
    printf "%.0f\n", c
  }'
}

# 1 if Heroku can read a range of a table's blocks without scanning the rest
# (TID range scans, Postgres 14 and later), otherwise 0: then no table is
# split, as each chunk would scan the whole table.
copy_split_ok() {
  local v
  v="$(psql_src -c "SELECT current_setting('server_version_num')::int >= 140000" </dev/null)" || return 1
  if [ "$v" = t ]; then echo 1; else echo 0; fi
}

# The migrated tables on Heroku, one per line: name, heap blocks (what
# chunks divide) and size with TOAST (what they're balanced by).
copy_sizes() {
  psql_src -c "
    SELECT quote_ident(n.nspname) || '.' || quote_ident(c.relname),
           pg_relation_size(c.oid) / current_setting('block_size')::bigint, pg_table_size(c.oid)
    FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE $(migrated_tables_where) AND c.relkind = 'r'
    ORDER BY 1" </dev/null
}

# Reads copy_sizes' lines and prints the items to copy, largest first:
#   table<TAB>part<TAB>parts<TAB>first block<TAB>end block<TAB>bytes<TAB>table bytes
# A table larger than a chunk is split into equal block ranges (end block
# not included), parts > 1. Its last range has no end block (-), so it also
# holds rows in blocks added after copy_sizes ran. A table that isn't split
# is one item, part 1 of 1, with - for both blocks. SPLIT_OK is
# copy_split_ok's answer.
copy_plan() { # JOBS CHUNK_MB SPLIT_OK
  local sizes total chunk=0
  sizes="$(cat)"
  total="$(printf '%s\n' "$sizes" | awk -F'\t' '{ s += $3 } END { printf "%.0f\n", s }')"
  [ "$3" != 1 ] || chunk="$(copy_chunk_bytes "$total" "$1" "$2")"
  printf '%s\n' "$sizes" | awk -F'\t' -v chunk="$chunk" '
    function ceil(x) { return (x == int(x)) ? x : int(x) + 1 }
    NF >= 3 && $1 != "" {
      blocks = $2 + 0; bytes = $3 + 0; n = 1
      if (chunk > 0 && bytes > chunk && blocks > 1) {
        n = ceil(bytes / chunk)
        if (n > blocks) n = blocks
        per = ceil(blocks / n)
        n = ceil(blocks / per)
      }
      if (n == 1) { printf "%s\t1\t1\t-\t-\t%.0f\t%.0f\n", $1, bytes, bytes; next }
      for (p = 0; p < n; p++)
        printf "%s\t%d\t%d\t%.0f\t%s\t%.0f\t%.0f\n", $1, p + 1, n, p * per,
          (p == n - 1 ? "-" : sprintf("%.0f", (p + 1) * per)), bytes / n, bytes
    }' | sort -t "$(printf '\t')" -k6,6nr -k1,1 -k2,2n
}

# One line on copy_plan's items, read from stdin, for preflight and the
# Copy data log: the size, the largest table and its share, and what is
# split. The arguments are the ones copy_plan had.
copy_plan_summary() { # JOBS CHUNK_MB SPLIT_OK
  local plan total chunk=0
  plan="$(cat)"
  total="$(printf '%s\n' "$plan" | awk -F'\t' '$2 == 1 { s += $7 } END { printf "%.0f\n", s }')"
  [ "$3" != 1 ] || chunk="$(copy_chunk_bytes "$total" "$1" "$2")"
  printf '%s\n' "$plan" | awk -F'\t' -v jobs="$1" -v mb="$2" -v split_ok="$3" -v chunk="$chunk" '
    function pretty(b,   u, i) {
      split("bytes kB MB GB TB PB", u, " ")
      for (i = 1; b >= 10240 && i < 6; i++) b /= 1024
      return sprintf("%.0f %s", b, u[i])
    }
    NF >= 7 && $1 != "" {
      items++
      if ($2 == 1) { tables++; total += $7; if ($7 > max) { max = $7; big = $1 } }
      if ($3 > 1) { chunks++; if ($2 == 1) split_tables++ }
    }
    END {
      if (!tables) { print "no tables to copy"; exit }
      s = sprintf("%d table(s), %s; the largest, %s, is %s (%.0f%%). ", tables, pretty(total), big, pretty(max), total ? max * 100 / total : 0)
      if (split_ok != 1)
        s = s "No table is split: Heroku is older than Postgres 14, so reading part of a table would scan all of it"
      else if (mb == "0")
        s = s "No table is split: COPY_CHUNK_MB is 0"
      else if (!split_tables)
        s = s sprintf("No table is larger than a chunk (%s, COPY_CHUNK_MB=%s), so none is split", pretty(chunk), mb)
      else
        s = s sprintf("%d table(s) larger than a chunk (%s, COPY_CHUNK_MB=%s) are split into %d chunks", split_tables, pretty(chunk), mb, chunks)
      printf "%s; %d job(s) copy %d item(s), largest first\n", s, jobs, items
    }'
}

watchdog_pid() { [ -r "$STATE_DIR/watchdog.pid" ] && tr -dc '0-9' <"$STATE_DIR/watchdog.pid"; }
watchdog_running() { pid_alive "$(watchdog_pid)"; }

# Run the bucardo CLI from LOG_DIR: only /etc/bucardorc applies (no stray
# ./.bucardorc), and the reason files it writes to the cwd land with the logs.
# fd 9 (the migrate lock) is closed for every child that may daemonize,
# otherwise Bucardo or Postgres would hold the lock forever.
bucardo_cli() { (cd "$LOG_DIR" && bucardo --quiet "$@" 9>&-); }
bucardo_cli_verbose() { (cd "$LOG_DIR" && bucardo "$@" 9>&-); }

# True when the local control database has Bucardo installed.
bucardo_installed() {
  local_pg_running || return 1
  [ "$(CTL_DB=postgres psql_ctl -c "SELECT 1 FROM pg_database WHERE datname = 'bucardo'" 2>/dev/null)" = 1 ]
}

# Stop Bucardo on purpose: tell the watchdog to leave it alone first.
stop_bucardo_intentionally() {
  mark_state bucardo.stopped_intentionally
  if bucardo_running; then
    log "stopping Bucardo"
    bucardo_cli stop "stopped by $(basename "$0")" 2>&1 | redact || true
    local i=0
    while bucardo_running && [ $i -lt 60 ]; do sleep 1; i=$((i + 1)); done
    bucardo_running && warn "Bucardo MCP still running after 60s"
  fi
  return 0
}

stop_watchdog() {
  mark_state watchdog.stop
  local pid
  pid="$(watchdog_pid)"
  if pid_alive "$pid"; then
    kill "$pid" 2>/dev/null || true
  fi
  rm -f "$STATE_DIR/watchdog.pid"
}

# Start the watchdog detached from this exec session.
start_watchdog() {
  clear_state watchdog.stop
  if watchdog_running; then
    return 0
  fi
  setsid nohup "$MIGRATE_HOME/watchdog.sh" >>"$LOG_DIR/watchdog.log" 2>&1 </dev/null 9>&- &
  local i=0
  while ! watchdog_running && [ $i -lt 10 ]; do sleep 1; i=$((i + 1)); done
  watchdog_running || warn "watchdog did not report a pid"
}

# Optional Slack notification. Never includes secrets.
notify() {
  local msg="$1"
  [ -n "${SLACK_WEBHOOK_URL:-}" ] || return 0
  command -v curl >/dev/null 2>&1 || return 0
  jq -n --arg t "[pg-migrate ${SANDBOX_LABEL:-$SYNC_NAME}] $msg" '{text: $t}' |
    curl -fsS -m 10 -H 'Content-Type: application/json' --data @- "$SLACK_WEBHOOK_URL" >/dev/null 2>&1 || true
}

# ------------------------------------------------------- replication state --

# Bucardo's sync row in the control database: "onetimecopy<TAB>status", or
# nothing if the sync does not exist (or Bucardo is not installed).
ctl_sync_row() {
  bucardo_installed || return 0
  psql_ctl -c "SELECT onetimecopy, status FROM bucardo.sync WHERE name = '$(printf '%s' "$SYNC_NAME" | sed "s/'/''/g")'" 2>/dev/null || true
}

# Whether each table in $SCHEMAS has any rows, one line per table: its
# quoted name, a tab, then t (rows), f (empty) or locked. One query per
# database. Reading a table waits for an ACCESS EXCLUSIVE lock (TRUNCATE,
# ALTER TABLE, LOCK), so a table with one held or requested is reported as
# locked instead; a lock taken in between hits the lock timeout and fails the
# whole query. $1 is psql_src or psql_dst.
tables_with_rows() {
  "$1" -c "SET lock_timeout = '1s'" -c "SET statement_timeout = '60s'" -c "
    SELECT quote_ident(n.nspname)||'.'||quote_ident(c.relname),
           CASE WHEN EXISTS (SELECT 1 FROM pg_locks l WHERE l.relation = c.oid AND l.mode = 'AccessExclusiveLock')
                THEN 'locked'
                WHEN (xpath('/row/e/text()', query_to_xml(format('SELECT EXISTS (SELECT 1 FROM %s) AS e', c.oid::regclass),
                                                          false, true, '')))[1]::text = 'true'
                THEN 't' ELSE 'f' END
    FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE $(migrated_tables_where)
    ORDER BY 1" </dev/null
}

# Updates and deletes on Heroku, since the copy's snapshot, of rows without a
# replication key: the rows of an insert-only table (keys.sh) from before its
# key. Bucardo can't replicate those, so Render still has the rows as they
# were. copy_data.sh puts a trigger on Heroku that logs them, and keeps the
# snapshot's transaction list in $STATE_DIR/copy.snapshot; a logged change
# whose transaction is visible in that snapshot is in the copy. Prints
# "table<TAB>operation<TAB>count<TAB>first at", one line per table and
# operation, nothing if there are none (or no insert-only tables). Returns 1
# if Heroku can't be asked.
old_row_changes() {
  local snap exists
  has_state copy.done || return 0
  snap="$(cat "$STATE_DIR/copy.snapshot" 2>/dev/null || true)"
  case "$snap" in ''|*[!0-9:,]*) return 0 ;; esac
  exists="$(psql_src -c "SELECT to_regclass('bucardo.pgmigrate_old_row_changes') IS NOT NULL" </dev/null)" || return 1
  [ "$exists" = t ] || return 0
  psql_src -c "SET statement_timeout = '30s'" -c "
    SELECT table_name, op, count(*),
           to_char(min(at) AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS') || ' UTC'
    FROM bucardo.pgmigrate_old_row_changes
    WHERE NOT pg_visible_in_snapshot(xid, '$snap'::pg_snapshot)
    GROUP BY 1, 2 ORDER BY 1, 2" </dev/null
}

# What old_row_changes found, and what to do about it, as one line.
old_row_changes_text() { # old_row_changes_text "<old_row_changes output>"
  local n detail
  n="$(printf '%s\n' "$1" | awk -F'\t' 'NF >= 4 {s += $3} END {print s + 0}')"
  detail="$(printf '%s\n' "$1" | awk -F'\t' 'NF >= 4 {printf "%s%s: %s %s since %s", sep, $1, $3, $2, $4; sep = "; "}')"
  printf '%s' "Heroku changed $n row(s) that have no replication key after the copy ($detail). These tables are insert-only (Replication keys), and Bucardo can't replicate an update or delete of a row without a key, so Render still has those rows as they were. Find what updates or deletes them (a cleanup or retention job?) and stop it until cutover, then run Reset Render target and Copy data to copy every table again"
}

# The initial copy is done when: Copy data (copy_data.sh) has copied every
# table and started the sync, and every source table that has rows has at
# least one row on the target. Returns 0 when it's done, 1 when it isn't, and
# 2 when it can't tell because a table is locked or a check timed out. Prints
# a one-line reason unless 0.
copy_done() {
  has_state copy.done || { echo "data not copied yet"; return 1; }
  has_state sync.started || { echo "data copied at $(state_time copy.done), but the sync hasn't started"; return 1; }
  local src dst verdict missing locked
  if ! src="$(tables_with_rows psql_src 2>&1)"; then
    echo "could not check Heroku's tables: $(printf '%s\n' "$src" | grep -m1 'ERROR' | redact)"; return 2
  fi
  if ! dst="$(tables_with_rows psql_dst 2>&1)"; then
    echo "could not check Render's tables: $(printf '%s\n' "$dst" | grep -m1 'ERROR' | redact)"; return 2
  fi
  # A table with rows on Heroku must have rows on Render. A locked table on
  # Heroku, or one with rows there and locked on Render, can't be checked.
  verdict="$(awk -F'\t' '
    NF != 2 || $2 !~ /^(t|f|locked)$/ { next }
    FNR == NR { dst[$1] = $2; next }
    $2 == "locked" || ($2 == "t" && dst[$1] == "locked") { locked = locked " " $1; next }
    $2 == "t" && dst[$1] != "t" { missing = missing " " $1 }
    END { printf "%s\t%s\n", missing, locked }' <(printf '%s\n' "$dst") <(printf '%s\n' "$src"))"
  # (printf prints at least one line, so FNR == NR only holds for the first input.)
  missing="${verdict%%	*}" locked="${verdict#*	}"
  [ -z "$missing" ] || { echo "target still empty for:$missing"; return 1; }
  [ -z "$locked" ] || { echo "can't check tables an ACCESS EXCLUSIVE lock holds:$locked"; return 2; }
  return 0
}

# ------------------------------------------------------------ SQL quoting --

# SQL string literal: lit "O'Brien" -> 'O''Brien'
lit() { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/''/g")"; }
# SQL identifier: ident 'My Table' -> "My Table"
ident() { printf '"%s"' "$(printf '%s' "$1" | sed 's/"/""/g')"; }

# -------------------------------------------------------------- extensions --
#
# Preflight and Load schema share these: Load schema creates every extension
# Heroku has on Render, and preflight runs the same transaction and rolls it
# back. An extension Render can't create blocks the migration only if
# something in $SCHEMAS uses it; otherwise Load schema skips it with a
# warning.

# CREATE statements for one extension, keeping its schema so qualified
# references (e.g. heroku_ext.gen_random_uuid()) still resolve on Render.
# SEP ends the CREATE SCHEMA: '\; ' makes psql send both as one query.
extension_sql() { # EXT SCHEMA [SEP]
  local ext="$1" schema="$2" sep="${3:-;$'\n'}"
  case "$schema" in
    pg_catalog|'') printf 'CREATE EXTENSION IF NOT EXISTS %s;\n' "$(ident "$ext")" ;;
    *) printf 'CREATE SCHEMA IF NOT EXISTS %s%sCREATE EXTENSION IF NOT EXISTS %s WITH SCHEMA %s;\n' \
         "$(ident "$schema")" "$sep" "$(ident "$ext")" "$(ident "$schema")" ;;
  esac
}

# version_older A B: version A sorts before version B (1.5 < 1.10 < 2.0).
version_older() { [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n1)" = "$1" ]; }

# Heroku's extensions as "name<TAB>schema<TAB>version" lines, each after the
# extensions it requires (pgrouting and address_standardizer need postgis,
# which sorts after them). plpgsql is left out: every database has it.
heroku_extensions() {
  psql_src -c "
    WITH RECURSIVE req (oid, depth) AS (
      SELECT oid, 0 FROM pg_catalog.pg_extension
      UNION ALL
      SELECT d.refobjid, r.depth + 1 FROM req r
      JOIN pg_catalog.pg_depend d
        ON d.classid = 'pg_catalog.pg_extension'::regclass AND d.objid = r.oid
       AND d.refclassid = 'pg_catalog.pg_extension'::regclass AND d.deptype = 'n')
    SELECT e.extname, n.nspname, e.extversion
    FROM pg_catalog.pg_extension e
    JOIN pg_catalog.pg_namespace n ON n.oid = e.extnamespace
    JOIN (SELECT oid, max(depth) AS depth FROM req GROUP BY oid) r ON r.oid = e.oid
    WHERE e.extname <> 'plpgsql'
    ORDER BY r.depth DESC, e.extname"
}

# What in $SCHEMAS on Heroku uses extension EXT, as "column x of table
# public.t, view public.v and 3 more", or nothing. Counts what Load schema
# and Build indexes would fail on without it: column and domain types (and
# arrays of them), defaults, constraints, indexes, views, triggers, function
# signatures. Function bodies that call it aren't tracked, so they don't count.
extension_users() { # EXT
  psql_src -c 'SET search_path = pg_catalog' -c "
    WITH members AS (
      SELECT m.classid, m.objid FROM pg_catalog.pg_depend m
      JOIN pg_catalog.pg_extension e ON e.oid = m.refobjid
      WHERE m.refclassid = 'pg_catalog.pg_extension'::regclass AND m.deptype = 'e'
        AND e.extname = $(lit "$1")
      UNION  -- the array types that come with its types
      SELECT 'pg_catalog.pg_type'::regclass, t.oid FROM pg_catalog.pg_type t
      JOIN pg_catalog.pg_depend m ON m.classid = 'pg_catalog.pg_type'::regclass
       AND m.objid = t.typelem AND m.deptype = 'e'
      JOIN pg_catalog.pg_extension e ON e.oid = m.refobjid
      WHERE m.refclassid = 'pg_catalog.pg_extension'::regclass AND e.extname = $(lit "$1")
    ), users AS (
      SELECT DISTINCT d.classid, d.objid, d.objsubid,
        CASE d.classid
          WHEN 'pg_class'::regclass THEN (SELECT relnamespace FROM pg_class WHERE oid = d.objid)
          WHEN 'pg_type'::regclass THEN (SELECT typnamespace FROM pg_type WHERE oid = d.objid)
          WHEN 'pg_proc'::regclass THEN (SELECT pronamespace FROM pg_proc WHERE oid = d.objid)
          WHEN 'pg_constraint'::regclass THEN (SELECT connamespace FROM pg_constraint WHERE oid = d.objid)
          WHEN 'pg_attrdef'::regclass THEN (SELECT c.relnamespace FROM pg_attrdef a JOIN pg_class c ON c.oid = a.adrelid WHERE a.oid = d.objid)
          WHEN 'pg_rewrite'::regclass THEN (SELECT c.relnamespace FROM pg_rewrite r JOIN pg_class c ON c.oid = r.ev_class WHERE r.oid = d.objid)
          WHEN 'pg_trigger'::regclass THEN (SELECT c.relnamespace FROM pg_trigger t JOIN pg_class c ON c.oid = t.tgrelid WHERE t.oid = d.objid)
          WHEN 'pg_policy'::regclass THEN (SELECT c.relnamespace FROM pg_policy p JOIN pg_class c ON c.oid = p.polrelid WHERE p.oid = d.objid)
          WHEN 'pg_operator'::regclass THEN (SELECT oprnamespace FROM pg_operator WHERE oid = d.objid)
          WHEN 'pg_opclass'::regclass THEN (SELECT opcnamespace FROM pg_opclass WHERE oid = d.objid)
          WHEN 'pg_opfamily'::regclass THEN (SELECT opfnamespace FROM pg_opfamily WHERE oid = d.objid)
          WHEN 'pg_collation'::regclass THEN (SELECT collnamespace FROM pg_collation WHERE oid = d.objid)
          WHEN 'pg_statistic_ext'::regclass THEN (SELECT stxnamespace FROM pg_statistic_ext WHERE oid = d.objid)
          WHEN 'pg_ts_config'::regclass THEN (SELECT cfgnamespace FROM pg_ts_config WHERE oid = d.objid)
          WHEN 'pg_ts_dict'::regclass THEN (SELECT dictnamespace FROM pg_ts_dict WHERE oid = d.objid)
        END AS nsp
      FROM pg_depend d JOIN members m ON m.classid = d.refclassid AND m.objid = d.refobjid
      WHERE d.deptype IN ('n', 'a')
        -- Not part of an extension, nor of something that is (the checks of
        -- earthdistance's own earth domain use cube).
        AND NOT EXISTS (SELECT 1 FROM pg_depend x
                        WHERE x.classid = d.classid AND x.objid = d.objid AND x.deptype = 'e')
        AND NOT EXISTS (SELECT 1 FROM pg_depend o JOIN pg_depend x
                          ON x.classid = o.refclassid AND x.objid = o.refobjid AND x.deptype = 'e'
                        WHERE o.classid = d.classid AND o.objid = d.objid AND o.deptype IN ('a', 'i'))
    )
    SELECT DISTINCT CASE WHEN u.classid = 'pg_rewrite'::regclass  -- a view, not its _RETURN rule
      THEN pg_describe_object('pg_class'::regclass, (SELECT ev_class FROM pg_rewrite WHERE oid = u.objid), 0)
      ELSE pg_describe_object(u.classid, u.objid, u.objsubid) END
    FROM users u JOIN pg_namespace n ON n.oid = u.nsp
    WHERE n.nspname = ANY ($(schemas_sql))
    ORDER BY 1" </dev/null |
    awk 'NR <= 5 { printf "%s%s", (NR > 1 ? ", " : ""), $0 } END { if (NR > 5) printf " and %d more", NR - 5 }'
}

# Creates extensions on Render ([render]) in one transaction, each in its own
# savepoint so one that fails doesn't stop the others, and ends it with END:
# ROLLBACK for preflight's trial, COMMIT for Load schema. Reads
# "name<TAB>schema" lines in creation order (heroku_extensions). Prints
# "ok<TAB>name" or "fail<TAB>name<TAB>error" for each; fails, with psql's
# output on stderr, only if psql does (a lost connection).
create_extensions() { # COMMIT|ROLLBACK
  local end="$1" ext schema e out rc=0 tab=$'\t'
  out="$(
    {
      printf '\\set ON_ERROR_STOP off\nBEGIN;\n'
      while IFS=$'\t' read -r ext schema _; do
        [ -n "$ext" ] || continue
        e="$(lit "$ext")"
        cat <<SQL
SAVEPOINT pgm_extension;
$(extension_sql "$ext" "$schema" '\; ')
\\if :ERROR
ROLLBACK TO SAVEPOINT pgm_extension;
SELECT 'fail', $e, pg_catalog.replace(:'LAST_ERROR_MESSAGE', E'\\n', ' ');
\\else
RELEASE SAVEPOINT pgm_extension;
SELECT 'ok', $e;
\\endif
SQL
      done
      printf '\\set ON_ERROR_STOP on\n%s;\n' "$end"
    } | psql_dst -f - 2>&1
  )" || rc=$?
  printf '%s\n' "$out" | grep -E "^(ok|fail)$tab" || true
  if [ "$rc" -ne 0 ]; then
    printf '%s\n' "$out" | grep -vE "^(ok|fail)$tab" | redact >&2
    return "$rc"
  fi
}

# The result create_extensions printed for EXT: "ok", "fail<TAB>error", or
# nothing. Reads create_extensions' output.
extension_result() { # EXT
  awk -F'\t' -v e="$1" '
    $2 == e && $1 == "ok"   { print "ok"; exit }
    $2 == e && $1 == "fail" { m = $0; sub(/^fail\t[^\t]*\t/, "", m); print "fail\t" m; exit }'
}

# Why Render couldn't create EXT, given its extension_result: "isn't
# available on Render", or "can't be created on Render (error)". Postgres 14
# words a missing extension as a missing control file, so this asks Render.
extension_why() { # EXT RESULT
  if [ "$(psql_dst -c "SELECT 1 FROM pg_available_extensions WHERE name = $(lit "$1")" </dev/null)" = 1 ]; then
    printf "can't be created on Render (%s)" "${2#fail$'\t'}"
  else
    printf "isn't available on Render"
  fi
}
