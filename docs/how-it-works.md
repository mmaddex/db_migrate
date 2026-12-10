# How pg-migrate works

This document follows the [runbook](runbook.md) one step at a time. For each
step it says what happens in the two databases, shows the SQL that runs and
links to the source. The line links are relative, so they match the commit
you're reading. Snippets are trimmed with `…`, and shell variables become
placeholders such as `<table>` or `:schemas`.

## Architecture

The web app gives each migration its own sandbox. The sandbox image holds
Bucardo 5.6.0, a local Postgres cluster for Bucardo's control database, and
`pg_dump`/`pg_restore` for Postgres 14 to 18. Each runbook step runs a script
from `sandbox/`, detached through [job.sh](../sandbox/job.sh#L1-L13), so a
step that runs for hours survives a dropped connection or a redeploy of the
app.

Rows move in two ways. The bulk copy is `pg_dump | pg_restore` from one
exported snapshot. Bucardo carries every change made during and after the
copy: its triggers record changes in delta tables on Heroku, and its daemon
applies them to Render. Scripts connect through a libpq service file that
sets `sslmode=require`, TCP keepalives and an `application_name`, and keeps
passwords off command lines ([lib.sh:216-241](../sandbox/lib.sh#L216-L241)).

Every query that lists tables uses the same predicate
([lib.sh:321-325](../sandbox/lib.sh#L321-L325)). It leaves out tables that an
extension owns, such as PostGIS's `spatial_ref_sys`, because `CREATE
EXTENSION` creates and fills them on Render:

```sql
c.relkind IN ('r','p') AND n.nspname = ANY (:schemas)
AND NOT EXISTS (SELECT 1 FROM pg_depend x
                WHERE x.classid = 'pg_class'::regclass AND x.objid = c.oid AND x.deptype = 'e')
```

## Preflight

[preflight.sh](../sandbox/preflight.sh) reads both databases and reports
blockers, warnings and info. It changes nothing on Heroku, and on Render it
runs its trials in transactions that it rolls back. It requires TLS on both
sessions (`pg_stat_ssl`, [L95](../sandbox/preflight.sh#L95)) and Postgres 14
or later on both servers ([L100-107](../sandbox/preflight.sh#L100-L107)),
because the key backfill and the chunked copy use TID range scans. For the
client tools it picks the newest major from the source's version up to the
target's ([lib.sh:466-487](../sandbox/lib.sh#L466-L487)).

Two things depend on `session_replication_role = replica`: loading data with
triggers and FK checks off, and Bucardo's apply. Preflight tests it on Render
([L138](../sandbox/preflight.sh#L138)):

```sql
BEGIN; SET LOCAL session_replication_role = replica; ROLLBACK;
```

Render's default role can't set it. In that case, logged in as that role,
preflight creates `migration_super_user` with
`CREATE ROLE … LOGIN PASSWORD 'SCRAM-SHA-256$…'`. Passing the verifier
instead of the password keeps the plaintext out of Render's logs
([L154](../sandbox/preflight.sh#L154)). Render support then makes the role a
superuser ([L147](../sandbox/preflight.sh#L147)), and from then on every step
logs in to Render as it. On Heroku, preflight requires `CREATE` on the
database and `TRIGGER` on every migrated table
([L209-216](../sandbox/preflight.sh#L209-L216)).

Extensions get a dry run.
[heroku_extensions](../sandbox/lib.sh#L1018-L1033) lists Heroku's extensions,
each one after the extensions it requires, by walking `pg_depend` recursively.
[create_extensions](../sandbox/lib.sh#L1097-L1125) runs `CREATE EXTENSION`
for each on Render, every one in its own `SAVEPOINT` within one transaction,
using psql's `\if :ERROR` to roll back only the one that failed. The
transaction ends with `ROLLBACK` here and with `COMMIT` in Load schema. An
extension that Render can't create blocks the migration only if something
in the migrated schemas depends on it through `pg_depend`: a column, domain,
default, constraint, index, view, trigger or function signature. Function
bodies don't count ([extension_users](../sandbox/lib.sh#L1040-L1089)).

The remaining checks are catalog reads. Preflight finds custom PostGIS SRIDs
with the `extcondition` filter PostGIS registers for `spatial_ref_sys`
([L311-320](../sandbox/preflight.sh#L311-L320)). It compares encoding,
collation and ctype ([L361-368](../sandbox/preflight.sh#L361-L368)). It
lists materialized views, large objects, indexes that are invalid on Heroku,
generated columns and unlogged tables
([L371-392](../sandbox/preflight.sh#L371-L392)). It also runs `keys.sh plan`
([L239](../sandbox/preflight.sh#L239)) and prints the copy plan
([L441-461](../sandbox/preflight.sh#L441-L461)).

## Replication keys

Bucardo needs a key on every table. When a table has no primary key, Bucardo
uses a unique index with no predicate and no expressions: the one with the
fewest columns, the newest on a tie (`ORDER BY i.indnatts, i.indexrelid DESC
LIMIT 1`). [keys.sql](../sandbox/keys.sql#L89-L92) makes the same choice and
adds two checks that Bucardo skips: whether the index is valid, and whether
its columns hold NULLs ([keys.sh:97](../sandbox/keys.sh#L97)).

For each table with no usable key, [keys.jq](../sandbox/keys.jq) writes SQL
for Heroku that adds a surrogate key without rewriting the table. The column
is added nullable with no default, which changes only the catalog. A
separate statement sets the default, which applies to new rows only. Every
`ALTER` runs with a 5-second lock timeout, so none of them can queue the
app's queries behind a long transaction
([keys.jq:174-180](../sandbox/keys.jq#L174-L180)):

```sql
SET lock_timeout = '5s';
CREATE SEQUENCE IF NOT EXISTS <seq>;
ALTER TABLE <table> ADD COLUMN IF NOT EXISTS mig_id bigint;
ALTER TABLE <table> ALTER COLUMN mig_id SET DEFAULT nextval('<seq>'::regclass);
ALTER SEQUENCE <seq> OWNED BY <table>.mig_id;
COMMENT ON COLUMN <table>.mig_id IS 'pg-migrate replication key: …';
```

A procedure in `pg_temp` backfills the existing rows. It walks the heap with
TID range scans, 100 pages per transaction, and after each batch sleeps as
long as the batch took, at most one second. That holds its write rate to
about half of what it could do ([keys.jq:73-104](../sandbox/keys.jq#L73-L104)):

```sql
UPDATE <table> SET mig_id = nextval('<seq>'::regclass)
 WHERE ctid >= '(<page>,0)' AND ctid < '(<page + 100>,0)' AND mig_id IS NULL;
COMMIT;
PERFORM pg_sleep(least(<batch seconds>, 1));
```

A `\gexec` driver runs the procedure on a tenth of the table at a time. After
each part it runs `VACUUM` with `vacuum_cost_delay = 2ms`, so the next part
reuses dead-tuple space instead of growing the heap
([keys.jq:185-193](../sandbox/keys.jq#L185-L193),
[L261-262](../sandbox/keys.jq#L261-L262)). Then `CREATE UNIQUE INDEX
CONCURRENTLY` builds the index. A second procedure uses it to fill the rows
the app updated during the pass, whose new versions can land on pages the
pass had already covered ([keys.jq:110-138](../sandbox/keys.jq#L110-L138),
[L198-201](../sandbox/keys.jq#L198-L201)).

A table the app only inserts into can skip the backfill, but only if
`pg_stat_all_tables` shows no updates and no deletes on it
([keys.jq:144](../sandbox/keys.jq#L144)). Its existing rows keep a NULL key.

The app runs the SQL only while it matches the SQL the page showed:
`keys.sh add --expect <sha256>` regenerates the file from the current
catalogs and stops if the hash differs
([keys.sh:146-155](../sandbox/keys.sh#L146-L155)). Keys must be added before
Load schema, so that the column and its default reach Render with the rest
of the schema. Bucardo refuses a sync whose columns differ in `NOT NULL` or
`DEFAULT` between the two sides ([keys.sh:11-13](../sandbox/keys.sh#L11-L13)).

## Load schema

[schema.sh](../sandbox/schema.sh) refuses to run if any target table has
rows ([L40-51](../sandbox/schema.sh#L40-L51)). It dumps the schema with
`pg_dump --schema-only --no-owner --no-privileges --no-publications
--no-subscriptions --no-security-labels --no-tablespaces -n <schema>`
([L75-78](../sandbox/schema.sh#L75-L78)), then splits the dump
([split_schema.pl:23-58](../sandbox/split_schema.pl#L23-L58)). Every
`CREATE [UNIQUE] INDEX` moves to `indexes.sql`. The statements that depend on
those indexes move to `index_post.sql`: `ALTER INDEX … ATTACH PARTITION`,
`COMMENT ON INDEX`, `CLUSTER ON` and `REPLICA IDENTITY USING INDEX`.

Some indexes stay in the schema. Indexes that come from constraints
(`PRIMARY KEY`, `UNIQUE`, `EXCLUDE`) aren't `CREATE INDEX` statements in the
dump, so the split leaves them alone. Two kinds of standalone unique index
stay too: one that a foreign key references, without which
`ADD CONSTRAINT … FOREIGN KEY` fails, and the one Bucardo uses as a table's
key ([schema.sh:87-97](../sandbox/schema.sh#L87-L97),
[lib.sh:438-450](../sandbox/lib.sh#L438-L450)):

```sql
SELECT quote_ident(n.nspname) || '.' || quote_ident(i.relname)
FROM pg_constraint fk
JOIN pg_class i ON i.oid = fk.conindid
JOIN pg_namespace n ON n.oid = i.relnamespace
WHERE fk.contype = 'f'
  AND NOT EXISTS (SELECT 1 FROM pg_constraint c
                  WHERE c.conindid = fk.conindid AND c.contype IN ('p','u','x'))
UNION
<the unique index Bucardo picks for each table without a primary key>
```

The extensions are created as in preflight, this time committed
([L114-139](../sandbox/schema.sh#L114-L139)). The schema, without the
deferred indexes, then loads in one transaction (`psql -1`). When the steps
log in as `migration_super_user`, that role owns everything they create. The
same transaction therefore grants the Render URL's user `USAGE` on the
schemas and `SELECT` on their tables and sequences, so the app's own user
can read the data before cutover ([L145](../sandbox/schema.sh#L145),
[lib.sh:144-166](../sandbox/lib.sh#L144-L166)).

## Copy data

[copy_data.sh](../sandbox/copy_data.sh) puts Bucardo's triggers on Heroku,
copies every table from one snapshot taken after that, and then starts
Bucardo, which replays the changes in between.

First it fits the number of jobs to the free connections on Heroku. It
reads the role's `rolconnlimit` (or `max_connections` less the reserved
slots) and counts the client backends in use
([lib.sh:689-714](../sandbox/lib.sh#L689-L714)). If none are free, it stops
before changing anything
([copy_data.sh:134-161](../sandbox/copy_data.sh#L134-L161)).

Then `start_sync.sh --configure-only` sets up Bucardo. It adds the two
databases by service name, so Bucardo stores no passwords, then one relgroup
of all tables, then one sync with `onetimecopy=0`, so Bucardo never copies
data itself ([start_sync.sh:54](../sandbox/start_sync.sh#L54),
[L88](../sandbox/start_sync.sh#L88), [L135](../sandbox/start_sync.sh#L135)).
Adding a sync validates it, and on Heroku validation creates Bucardo's
triggers on every table of the relgroup in one transaction. Each `CREATE
TRIGGER` holds SHARE ROW EXCLUSIVE until that transaction commits, so it can
deadlock with an app transaction that writes the same tables in a different
order. The script therefore validates through a temporary relgroup that
holds one table at a time, which commits each table's triggers separately.
It then moves the sync to the full relgroup, where validation finds every
trigger in place ([L97-166](../sandbox/start_sync.sh#L97-L166)):

```sql
-- Bucardo's control database, once per table
DELETE FROM bucardo.herdmap WHERE herd = '<sync>_stage';
INSERT INTO bucardo.herdmap (herd, goat) VALUES ('<sync>_stage', <goat id>);
SELECT bucardo.validate_sync('<sync>');
-- then once
UPDATE bucardo.sync SET herd = '<sync>' WHERE name = '<sync>';
DELETE FROM bucardo.herd WHERE name = '<sync>_stage';
```

Bucardo 5.6.0 includes generated columns in its `COPY` column list, which
Postgres rejects, so tables that have them get a `customcols` clause listing
only the ordinary columns ([L174-197](../sandbox/start_sync.sh#L174-L197)).
Insert-only tables get two more triggers on Heroku
([copy_data.sh:212-217](../sandbox/copy_data.sh#L212-L217)). The first logs
any `UPDATE` or `DELETE` of a row whose key is NULL. The second is a
`BEFORE INSERT` trigger on the table's Bucardo delta table that discards
those rows: a NULL key there would fail every later sync run.

`TRUNCATE` empties Render's tables, which also gives back the space of an
earlier attempt ([L264](../sandbox/copy_data.sh#L264)). Then one psql session
on Heroku takes the snapshot. A FIFO feeds that session, so its transaction
stays open until the copy ends
([L296-300](../sandbox/copy_data.sh#L296-L300)):

```sql
SET idle_in_transaction_session_timeout = 0;
BEGIN ISOLATION LEVEL REPEATABLE READ, READ ONLY;
SELECT pg_current_snapshot();                     -- kept for cutover's insert-only check
SELECT <table>, c.relfilenode FROM pg_class c …;  -- each table's file in the snapshot
SELECT pg_export_snapshot();
```

The tables are copied `COPY_JOBS` at a time (default 4), largest first. Each
table is one pipeline, and nothing is written to the sandbox's disk.
`pg_restore` loads each table in one transaction with triggers and FK checks
off ([L350-353](../sandbox/copy_data.sh#L350-L353)):

```bash
pg_dump --snapshot=<snapshot> --data-only --format=custom --compress=0 --table=<table> … |
PGOPTIONS="-c session_replication_role=replica -c statement_timeout=0 -c lock_timeout=0 …" \
  pg_restore --data-only --single-transaction …
```

A table larger than the chunk size is split into block ranges, so that
several jobs can copy it at once. By default the chunk size is the total
size divided by 8 × `COPY_JOBS`, between 1 GB and 32 GB
([lib.sh:741-750](../sandbox/lib.sh#L741-L750)). The last range has no upper
bound, so it also covers blocks added after the plan was made. Each chunk
imports the snapshot on Heroku. Its load on Render is one transaction, which
commits only after Heroku's `COPY` has finished without an error
([copy_data.sh:487-492](../sandbox/copy_data.sh#L487-L492)):

```sql
-- Heroku
BEGIN ISOLATION LEVEL REPEATABLE READ, READ ONLY;
SET TRANSACTION SNAPSHOT '<snapshot>';
COPY (SELECT <cols> FROM ONLY <table>
      WHERE ctid >= '(<first>,0)'::tid AND ctid < '(<end>,0)'::tid) TO STDOUT;
-- Render, through a pipe
BEGIN;
SELECT pg_current_xact_id();
COPY <table> (<cols>) FROM STDIN;
COMMIT;
```

If the connection drops, `pg_xact_status('<xid>'::xid8)` on Render tells
whether the chunk committed or must be copied again
([L504-512](../sandbox/copy_data.sh#L504-L512)). Both sessions use pg_dump's
settings (`extra_float_digits=3`, `DateStyle=ISO`, the source's encoding), so
values come out as pg_dump would write them
([L253-257](../sandbox/copy_data.sh#L253-L257)).

On Heroku the copy holds no lock except the ACCESS SHARE each read takes
while it runs. A table rewrite during the copy (`VACUUM FULL`, `CLUSTER`,
`pg_repack`, `TRUNCATE` or a rewriting `ALTER TABLE`) would move rows between
chunks or hide them from the snapshot, and gives the table a new
relfilenode. After each table or chunk is read, the script compares its
relfilenode with the one recorded in the snapshot, and stops if it changed
([L417-441](../sandbox/copy_data.sh#L417-L441)).

Progress comes from `pg_stat_progress_copy` on Render
([L585-589](../sandbox/copy_data.sh#L585-L589)). Once every table is copied,
the snapshot's transaction commits ([L631](../sandbox/copy_data.sh#L631)) and
Bucardo starts ([L647](../sandbox/copy_data.sh#L647)). Its first run replays
every change recorded since the triggers went on. A change made between the
triggers and the snapshot is already in the copy, and replaying it does no
harm, because Bucardo applies a change by deleting the row on Render by key
and copying Heroku's current version
([README.md:282-286](../README.md?plain=1#L282-L286)).

## Build indexes

Load schema created only the indexes that the copy and replication need:
primary keys, `UNIQUE` and `EXCLUDE` constraints, unique indexes that a
foreign key references, and the unique index Bucardo uses as a table's key.
Every other index waits in `indexes.sql`. So Copy data loads into tables
that maintain only those indexes, and Bucardo, which applies a change by
deleting and inserting rows by key, still finds those rows through an index.
Getsafe measured copies more than 100 times faster this way
([README.md:296-297](../README.md?plain=1#L296-L297)).

[build_indexes.sh](../sandbox/build_indexes.sh) builds the rest on Render
after the copy, while Bucardo keeps replicating and the app still writes to
Heroku. The cutover window builds no indexes, it only compares the two sides
([cutover.sh:7-16](../sandbox/cutover.sh#L7-L16)). A build that runs for
hours on a large table adds nothing to the downtime:

```
Heroku  app writes ──────────────────────────────────────────────────────┤ writes stop
Render  schema │ copy, indexes deferred │ CIC builds while Bucardo applies │ cutover │ app on Render
```

The script rewrites each statement from `indexes.sql` before running it
([L54-62](../sandbox/build_indexes.sh#L54-L62)):

```sql
CREATE INDEX t_a_idx ON public.t USING btree (a);
--> CREATE INDEX CONCURRENTLY IF NOT EXISTS t_a_idx ON public.t USING btree (a);

CREATE INDEX p_a_idx ON ONLY public.p USING btree (a);   -- partitioned parent
--> CREATE INDEX IF NOT EXISTS p_a_idx ON ONLY public.p USING btree (a);
```

`CREATE INDEX CONCURRENTLY` takes SHARE UPDATE EXCLUSIVE on the table. That
mode doesn't conflict with ROW EXCLUSIVE, which Bucardo's deletes and inserts
take, or with the ACCESS SHARE that reads take. Replication therefore keeps
applying for the whole build, and lag doesn't build up. A plain `CREATE
INDEX` would take SHARE and block Bucardo's writes until it finished. CIC
builds the index in one scan of the table, and a second scan, the
validation, adds the rows written in the meantime. So the rows Bucardo
writes during the build end up in the index
([README.md:298-299](../README.md?plain=1#L298-L299)). Because of
`IF NOT EXISTS`, a rerun skips the indexes that are already built.

A partitioned parent can't be built concurrently. It gets `CREATE INDEX …
ON ONLY` instead, which only creates an invalid index on the parent in the
catalog. Each partition's index is its own statement in `indexes.sql`, built
concurrently. Then `index_post.sql` runs pg_dump's `ALTER INDEX <parent
index> ATTACH PARTITION <partition index>` statements, and the parent index
becomes valid once every partition's index is attached
([split_schema.pl:47-53](../sandbox/split_schema.pl#L47-L53),
[build_indexes.sh:244-250](../sandbox/build_indexes.sh#L244-L250)). The same
file applies `COMMENT ON INDEX`, `CLUSTER ON` and `REPLICA IDENTITY USING
INDEX` for the deferred indexes.

CIC can't run in a transaction block, so each statement runs in its own psql
call, after this preamble ([L77-78](../sandbox/build_indexes.sh#L77-L78)):

```sql
SET maintenance_work_mem = '<INDEX_MAINTENANCE_WORK_MEM>';
SET statement_timeout = 0;
SET lock_timeout = 0;
```

With `--jobs N`, N tables build at once, and each table's indexes build one
after another ([lib.sh:411-431](../sandbox/lib.sh#L411-L431),
[build_indexes.sh:197-206](../sandbox/build_indexes.sh#L197-L206)). Two
concurrent builds on one table deadlock. The second waits for the first's
SHARE UPDATE EXCLUSIVE lock, while the first, before it can finish, waits
for every transaction with an older snapshot, the second's included.
Postgres then cancels one of the two, often after its scan is done
([L198-202](../sandbox/build_indexes.sh#L198-L202)).

A build on the server outlives its client. If a job dies or its connection
drops mid-build, Render keeps building. A `DROP INDEX`, an `ANALYZE` or a
second build on that table would then deadlock with it. So the script waits
for builds it didn't start: before `ANALYZE`, before each attempt, and after
any failed statement on that table
([L111-151](../sandbox/build_indexes.sh#L111-L151),
[L184-186](../sandbox/build_indexes.sh#L184-L186),
[L82-89](../sandbox/build_indexes.sh#L82-L89)):

```sql
SELECT p.pid, <index>, <table>, p.phase,
       round(100.0 * p.blocks_done / p.blocks_total) || '% of blocks'
FROM pg_stat_progress_create_index p …
WHERE p.datid = (SELECT oid FROM pg_database WHERE datname = current_database())
  AND p.pid <> pg_backend_pid() AND n.nspname = ANY (:schemas);
```

The log prints the `SELECT pg_cancel_backend(<pid>)` call that stops such a
build. The service file sets `keepalives_idle=60`, `keepalives_interval=30`
and `keepalives_count=10`. Without keepalives, a NAT along the way can drop a
CIC session that sends nothing for hours
([lib.sh:194-202](../sandbox/lib.sh#L194-L202)).

A CIC that fails or is cancelled leaves an invalid index. Each attempt
first finds and drops those indexes, then runs every statement again. The
step makes up to three attempts
([lib.sh:352-357](../sandbox/lib.sh#L352-L357),
[build_indexes.sh:170-179](../sandbox/build_indexes.sh#L170-L179),
[L208-229](../sandbox/build_indexes.sh#L208-L229)):

```sql
SELECT <index> FROM pg_index i … WHERE NOT i.indisvalid AND n.nspname = ANY (:schemas);
DROP INDEX CONCURRENTLY IF EXISTS <index>;
```

After a statement fails, the script waits up to `INDEX_RENDER_WAIT` seconds
for Render to accept connections again, as it would after a restart or
failover ([L156-168](../sandbox/build_indexes.sh#L156-L168)). It records each
failure with its error. The step's log and Status map the error to a likely
cause: out of disk, out of memory, a deadlock, a unique violation, a
cancelled build or a lost connection
([lib.sh:385-409](../sandbox/lib.sh#L385-L409),
[status.sh:105-108](../sandbox/status.sh#L105-L108)). A unique violation
means Render has rows that break an index that holds on Heroku: replication
diverged, or Render's collation compares the key differently.

Before building, the step runs `ANALYZE` on the copied tables
([L188-192](../sandbox/build_indexes.sh#L188-L192)). At the end it checks
that Render has the same set of index names as Heroku in the migrated
schemas, all valid. Indexes that are invalid on Heroku are left out on both
sides, because pg_dump doesn't dump them
([lib.sh:359-369](../sandbox/lib.sh#L359-L369),
[build_indexes.sh:252-266](../sandbox/build_indexes.sh#L252-L266)). Cutover
runs the same comparison, so an index that a schema migration created on
Heroku during replication blocks the cutover
([cutover.sh:67-112](../sandbox/cutover.sh#L67-L112)).

Long transactions on Render slow the build. Before each CIC can finish, it
waits for every transaction with an older snapshot
([runbook.md:270-271](runbook.md?plain=1#L270-L271)), so anything that reads
Render before cutover should keep its transactions short.

## Cut over

Cut over runs once writes to Heroku have stopped: maintenance mode is on and
every writer is scaled to zero. [cutover.sh](../sandbox/cutover.sh) warns if
other sessions of the app's role are still active on Heroku
([L47-55](../sandbox/cutover.sh#L47-L55)). Then it runs these steps in order:

1. It checks the insert-only tables. A change logged on a row without a key
   counts if its transaction isn't visible in the copy's snapshot
   ([lib.sh:939-944](../sandbox/lib.sh#L939-L944)):

   ```sql
   SELECT table_name, op, count(*), min(at)
   FROM bucardo.pgmigrate_old_row_changes
   WHERE NOT pg_visible_in_snapshot(xid, '<copy snapshot>'::pg_snapshot)
   GROUP BY 1, 2;
   ```

2. It compares the indexes as Build indexes does, and prints
   `pg_get_indexdef()` for each index missing on Render
   ([L74-112](../sandbox/cutover.sh#L74-L112)).
3. It waits for replication with `bucardo kick <sync> <timeout>`, twice. A
   run that started before writes stopped can satisfy the first kick. The
   second kick waits for a run that began after it
   ([L116-131](../sandbox/cutover.sh#L116-L131)).
4. It compares an exact `SELECT count(*)` of every table on both sides
   ([L136-148](../sandbox/cutover.sh#L136-L148)).
5. It sets Render's sequences from Heroku's `pg_sequences` in one
   transaction, then compares the two sides
   ([L156-171](../sandbox/cutover.sh#L156-L171)):

   ```sql
   SELECT format('SELECT setval(%L, %s, %s);', <sequence>,
                 coalesce(last_value, start_value), (last_value IS NOT NULL)::text)
   FROM pg_sequences WHERE schemaname = ANY (:schemas);
   ```

6. It refreshes the materialized views. One view can depend on another, so
   it retries failures until a pass makes no progress, and then runs
   `ANALYZE` ([L175-206](../sandbox/cutover.sh#L175-L206)).
7. If the steps logged in as `migration_super_user`, it runs
   `REASSIGN OWNED BY CURRENT_USER TO <app_role>` with a 60-second lock
   timeout, which gives everything that role owns to the Render URL's user
   ([L214-227](../sandbox/cutover.sh#L214-L227)).
8. It stops the watchdog and Bucardo ([L230-233](../sandbox/cutover.sh#L230-L233)).

A mismatch stops the step before Bucardo stops, so writes to Heroku can
resume while the mismatch is fixed.

## Clean up

Clean up Heroku runs `DROP SCHEMA IF EXISTS bucardo CASCADE` on Heroku, and
on Render if the schema is there. Bucardo's triggers depend on functions in
that schema, so they go with it, and so do the insert-only log and its
triggers. Dropping a trigger takes a brief exclusive lock on its table, so
the drop runs with a 10-second lock timeout, up to five times
([cleanup_source.sh:70-85](../sandbox/cleanup_source.sh#L70-L85)). Then it
checks both databases for any trigger named `bucardo…` or calling a function
in the `bucardo` schema ([L31-39](../sandbox/cleanup_source.sh#L31-L39)).

Remove replication keys runs `DROP INDEX CONCURRENTLY`, then
`ALTER TABLE … DROP COLUMN` with a 5-second lock timeout, on Heroku and
then on Render. The drop takes the sequence the column owns with it.
Bucardo's triggers use the column, so the step refuses to run until they are
gone ([keys.sh:231-237](../sandbox/keys.sh#L231-L237),
[keys.jq:204-210](../sandbox/keys.jq#L204-L210)).

Remove Render superuser drops `migration_super_user`. A role can't drop
itself, and Render's default role can't drop a superuser, so the step uses
two sessions. Before it changes anything, it checks that the app role has
`CREATEROLE`, and on Postgres 16 and later `ADMIN OPTION` on the role. It
also checks that the role has no dependencies in other databases
(`pg_shdepend`) and that no session is logged in as it
([remove_superuser.sh:87-112](../sandbox/remove_superuser.sh#L87-L112)).
Then ([L117-121](../sandbox/remove_superuser.sh#L117-L121),
[L142](../sandbox/remove_superuser.sh#L142)):

```sql
-- as migration_super_user
BEGIN;
SET LOCAL lock_timeout = '60s';
REASSIGN OWNED BY CURRENT_USER TO <app_role>;
DROP OWNED BY CURRENT_USER;
ALTER ROLE CURRENT_USER NOSUPERUSER;
COMMIT;
-- as the app role
DROP ROLE "migration_super_user";
```

Tear down runs both scripts with `--verify-only`, and won't terminate the
sandbox while either finds something left
([app/pgmigrate/runbook.py:581-596](../app/pgmigrate/runbook.py#L581-L596)).

## Other actions

Reset Render target stops Bucardo and the watchdog. It truncates the migrated
tables with `RESTART IDENTITY`, drops the indexes that Build indexes created,
and drops the `bucardo` schema on Render and the local control database
([reset_target.sh:28-76](../sandbox/reset_target.sh#L28-L76)). Bucardo's
triggers stay on Heroku until Clean up Heroku. The watchdog checks every
minute that the control Postgres and Bucardo are running. It restarts
Bucardo if Bucardo is running without the sync, which happens when a
database was unreachable while Bucardo validated the sync
([watchdog.sh:45-77](../sandbox/watchdog.sh#L45-L77)). Run it for me, on a
preflight warning, runs only SQL that preflight saved under its sha256, in
one transaction, as the role the steps log in as
([fix.sh:38-55](../sandbox/fix.sh#L38-L55)).
