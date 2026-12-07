# Runbook

Everything happens in the web app. Each step is a button on the migration's
page; its output streams into **Activity** and stays there.

## 0. Once

1. Deploy the Blueprint and set the environment variables (see the README).
2. **Image & settings > Build & push image.** This takes a few minutes. When
   it finishes, the image shows as `ready` and new sandboxes start from it.
   Rebuild after deploying changes to `sandbox/` or `image/`.
3. Read the build log's first lines (`[build] user=... arch=... os=...`).
   Record anything surprising in [spike.md](spike.md).

## 1. Prepare a migration

1. **New migration**: a name, the Heroku `DATABASE_URL`
   (`heroku config:get DATABASE_URL -a <app>`), and Render's **external**
   database URL. Schemas default to `public`.
2. **Create sandbox.** It starts from the newest image with no lifetime
   limit. Between steps it suspends after 5 minutes idle
   (`SANDBOX_IDLE_TIMEOUT_SECONDS`), and each step wakes it. It stays awake
   from Copy data until cutover, while Bucardo replicates. Its outbound
   network access is unrestricted, because Render's allow-lists admit HTTPS
   only and would block Postgres. The Sandbox step shows the allow-list it
   would have: the two database hosts, the Slack webhook if set, and
   `api.ipify.org`.
3. **More actions > Diagnostics** shows the sandbox's outbound IP. Allow that
   IP in the Render database's **Inbound IP rules**.
4. **Run preflight.** Fix every blocker and rerun until it passes. Read the
   warnings: a collation difference means someone must accept the change in
   sort order. Some warnings come with SQL to run on Render: one about
   custom SRIDs (rows added to PostGIS's `spatial_ref_sys`, which isn't
   migrated), and one about an extension Render has in another schema than
   Heroku. Each has **Copy SQL** and **Run it for me** (see below). If Render
   answers `permission denied`, have Render support run the SQL.

   **Run it for me** on a warning runs that SQL on Render. Type the
   migration's name to confirm, in a dialog that shows the SQL. The app
   runs the copy preflight saved under that SQL's hash, never SQL from the
   page, and only if the latest preflight offered it. It logs in as the role
   the steps use (`migration_super_user` once preflight set it up) and runs
   the SQL in one transaction, so a statement that fails leaves nothing
   behind. Activity shows each statement with its result. Preflight then
   runs again by itself. SQL only Render support can run, such as making
   `migration_super_user` a superuser, gets no button.
5. **Replication keys**, only if preflight reports tables without a primary
   key. See below.

### Replication keys

Bucardo needs a key on every table. A primary key works, and so does a
unique index without a `WHERE` clause or expressions. Without either,
Bucardo leaves the table out. Preflight accepts a table with such an index if
none of its key columns holds a NULL. It reports the index Bucardo will use.
It blocks the other tables, and the **Replication keys** step appears.

The step lists each blocked table and why, and shows SQL that gives each one
a surrogate key without locking it:

- a `bigint` column `mig_id` (`mig_id_1` and so on if the name is taken),
  added with no default, so the table isn't rewritten;
- a sequence default for new rows, set as its own statement;
- a backfill of the existing rows: one pass over the table's pages, 100 per
  transaction. After each batch it pauses as long as the batch took, so it
  writes rows and WAL at about half the rate it could. It works through a
  tenth of the table at a time (at least 10,000 pages) and runs `VACUUM`
  after each part, so the next part reuses the space of the old row
  versions instead of growing the table;
- a unique index built with `CREATE INDEX CONCURRENTLY`;
- the rows the app updated during the backfill, found through that index.
  Their new versions can land in pages the pass already covered.

The `ALTER TABLE` statements run with a 5-second `lock_timeout`, so they
don't queue other queries behind a long transaction. `VACUUM` and `ANALYZE`
are paced like autovacuum (`vacuum_cost_delay = 2ms`). The column gets a
comment, so pg-migrate can find it again later.

The backfill needs Postgres 14 or later on Heroku: its batches use TID range
scans, and on 13 each batch would read the whole table. pg-migrate supports
Postgres 14 and above on both sides, and preflight blocks older versions.

Run the SQL one of two ways:

- **Copy SQL** and run it in `heroku pg:psql -a <app>`. Use psql, not
  another client: the SQL uses psql's `\gexec`, and the backfill and
  `CREATE INDEX CONCURRENTLY` commit as they go, so it can't run inside a
  transaction. Then run preflight again.
- **Run it for me** runs it on Heroku with the migration's credentials. The
  dialog shows the SQL. The app runs only that SQL: if Heroku changed since
  preflight, the step stops and asks for a fresh preflight. Activity shows
  each statement with its result and time, and progress while a large table
  fills. Preflight then runs again by itself.

Either way the SQL is safe to run again if it stops partway, for example on
a lock timeout. Add the keys before **Load schema**: the schema step copies
the column, its default and its index to Render, so the two sides match
(Bucardo refuses to sync a column whose default differs between them) and
Render can find rows by key from the first replicated change. Bucardo copies
the values from Heroku.

Before you run it:

- **Disk.** Preflight and the step show how much free disk each table
  needs, at most: about a fifth of the table (at least 80 MB, at most the
  table itself), as much again as its indexes, and about 30 bytes a row for
  the new index. In a test, a 361 MB table with a 20 MB index and 3 million
  rows grew by 183 MB, against an estimate of 220 MB. A long-running
  transaction on Heroku stops `VACUUM` from freeing old row versions, and
  then the table can grow by up to its own size, so avoid running the
  backfill alongside one.

  pg-migrate can't see Heroku's free disk: Postgres doesn't report it, and
  the plan's storage limit is only in Heroku's API. It knows the database's
  size, though. When the total is at least 5% of that size, preflight warns
  and shows both numbers: check them against the storage limit in
  `heroku pg:info`. Below 5% it's an INFO line. `KEYS_DISK_WARN_PERCENT`
  on the web service changes the 5% for sandboxes created afterwards (`0`
  always warns).
- **Large tables.** The backfill writes every row once. That's a lot of WAL,
  about four times the table's size in the same test, and Heroku followers
  lag while it runs. The pauses halve the rate, so the backfill takes about
  twice as long as it would flat out.
- **Triggers.** The step warns about a table with `UPDATE` triggers: the
  backfill fires them once per row. Check that they don't change data, such
  as an `updated_at` column.
- **Ownership.** Run it for me needs the Heroku role to own the table. If it
  doesn't, the table's owner runs the SQL. The SQL creates two temporary
  procedures for the backfill, so the role also needs the `TEMP` privilege,
  which every role has unless someone revoked it.
- **The app.** The new column shows up in `SELECT *`. Code that maps columns
  by position, and exports or `COPY` jobs that expect a fixed set of
  columns, see an extra field until you remove it. `INSERT INTO t VALUES
  (...)` without a column list still works: the column is last, and it gets
  its default.

Partitioned tables, partitions and tables that use inheritance get no SQL.
Give them a key by hand.

#### Insert-only tables

The backfill is the slow, heavy part: it writes every row once, with the WAL
and follower lag that brings. A table the app only inserts into, such as an
event or page-view log, can skip it. Tick **Insert-only** next to the table
and **Save insert-only choice** (`keys.sh insert-only TABLE...`) before you
run the SQL. The table then gets the column, the sequence default and the
unique index, but no backfill:

- New rows get a key from the default. Rows from before keep a NULL key.
- Copy data copies those rows as they are, like every other row.
- Bucardo can't replicate an update or a delete of a row without a key: its
  trigger logs the row by key, and a NULL key matches nothing on Render. So
  Copy data puts one more trigger on each insert-only table on Heroku. It
  logs any update or delete of a row with a NULL key, in Bucardo's schema on
  Heroku, which the cleanup drops.

pg-migrate only takes the choice for a table Heroku's statistics show with no
updates and no deletes since they were last reset (the step shows the counts
and the date). Otherwise the step warns and the table gets the backfill like
the others. The counts tell what happened, not what the app will do: a
monthly cleanup job that hasn't run since the reset doesn't show. Choose a
table only when you know nothing updates or deletes its rows.

If something does change an old row after the copy, Status shows **Needs
attention** with the table, the operation, the count and the time of the
first one, and Cut over refuses to run. Render still has those rows as they
were before the change. Find what changes them and stop it until cutover,
then **Reset Render target** and **Copy data** to copy every table again.
Changes made before the copy's snapshot are already in the copy and aren't
reported.

The choice is recorded in the column's comment, so it survives preflight
reruns. To change it after you ran the SQL, and before **Load schema**,
remove the key (**Remove replication keys**) and add it again.

## 2. Copy and replicate

1. **Freeze schema migrations** on the Heroku app until cutover. DDL is not
   replicated. Cut over refuses to run if the indexes differ, but checks
   nothing else about the schema.
2. **Load schema**, then **Copy data**. Copy data does three things:
   - It puts Bucardo's triggers on every table on Heroku. From then on,
     Heroku records each change for Bucardo.
   - It copies every table with `pg_dump` piped into `pg_restore`, 4 copies
     at a time and largest first (`COPY_JOBS`), from one snapshot taken
     after the triggers went on. It copies a table larger than a chunk in
     chunks, ranges of its blocks, so several jobs can copy it at once.
     The default chunk size, `COPY_CHUNK_MB=auto`, is the tables' total
     size divided by 8 × `COPY_JOBS`, between 1 GB and 32 GB. Preflight
     and the job log's `copy plan:` line show what is split. The job log
     shows each table's or chunk's command, `pg_restore`'s own lines, and
     every 30 seconds (`COPY_PROGRESS_SECONDS`) the rows loaded so far per
     table, with chunks done for a table copied in chunks, so a copy that
     takes hours shows it's moving.
   - It starts Bucardo, which replays the changes made during the copy and
     then keeps replicating.

   If a table has a replication key added insert-only, Copy data first puts
   a trigger on it on Heroku that logs any update or delete of a row without
   a key (see [Insert-only tables](#insert-only-tables)).

   Status shows `Copying` and how many tables are copied, then `Copied`. If
   the step fails, its log names the table and the error. Fix the cause, then
   run the step again: it empties Render's tables with `TRUNCATE` and copies
   them all again. If only the sync failed to start, a rerun skips the copy.

   Don't run `VACUUM FULL`, `CLUSTER`, `pg_repack`, `TRUNCATE` or an
   `ALTER TABLE` that rewrites a table on Heroku during the copy. Copy data
   holds no lock on your tables for the whole copy. Each read locks its
   table (`ACCESS SHARE`, as any `SELECT` does) only while it runs, and for
   a large table a read is one chunk. A migration that needs an exclusive
   lock waits at most for that read, and your app's queries on the table
   wait behind the migration, as they would behind any long query. If a
   rewrite happens before Copy data has finished reading the table, the
   copy stops with `<table> was rewritten on Heroku during the copy` and
   you run Copy data again. A rewrite moves rows, so the copy could
   otherwise miss some or copy others twice.

   For the whole copy, Copy data keeps a transaction open on Heroku.
   During that time, vacuum on Heroku can't remove rows that were deleted
   or updated after the copy began, and Bucardo's delta tables grow with each
   write. On a busy database, check Heroku's disk before a long copy.
3. **Build indexes.** It can take hours on a large database. It runs detached
   in the sandbox, so redeploying or restarting the app doesn't stop it.
   If the sandbox dies mid-build, Render keeps building the current index.
   When you run the step again, it waits for that build (its log says
   `waiting for an index build this run didn't start` and gives the
   `pg_cancel_backend` call that stops it), then continues.
   The phase becomes `Replicating`.

   If Status shows **Invalid indexes on Render**, a build failed or was
   interrupted. Postgres can't use those indexes, and Cut over refuses to
   run. Each one shows its error and what to do. Usually that means running
   **Build indexes** again, which is enabled again until the indexes are
   valid: it drops and rebuilds them. Fix the cause first when the hint names
   one, such as a full disk. An index that is still being built is not
   listed. It appears under **Building**.
4. **More actions > Fetch artifacts** saves the schema dumps and reports as a
   download.

If Status says *Needs attention* because Bucardo or the watchdog stopped,
or because Bucardo is running without the sync, **More actions > Restart
Bucardo / watchdog** reruns `start_sync.sh`, which starts whatever stopped.
To start the copy over, use **Reset Render target**.

### Reading Render before cutover

When the steps log in as `migration_super_user`, it owns everything they
create. Load schema therefore gives the user in the Render database URL
read-only access to what it loads, in the same transaction. That user can
`SELECT` from every table, view, materialized view and sequence in the
migrated schemas. It can't write, call `nextval` or change the schema.
Cutover then makes it the owner, with every privilege. (If that user can
disable triggers itself, preflight creates no superuser, the steps log in as
that user, and it owns everything from the start.)

Use this to check data or try read-only queries on Render, with these
limits:

- **The data isn't final.** During the copy, tables fill one at a time and
  foreign keys aren't checked, so a row can reference one that isn't there
  yet. While Bucardo replicates, Render is as far behind Heroku as
  replication is. Materialized views stay empty, and reading one fails,
  until cutover refreshes them.
- **Keep reads short.** A query holds a lock on every table it reads until
  its transaction ends, and these steps wait for it:
  - Cut over changes each table's owner under an exclusive lock and gives
    up after 60 seconds. Run it again once the reads finish.
  - The copy and Reset Render target empty tables with `TRUNCATE`.
  - Build indexes waits for older transactions before each
    `CREATE INDEX CONCURRENTLY` can finish.

  Before cutover, don't point anything at Render that keeps a transaction
  open, such as a reporting job or an idle-in-transaction connection pool.
- **Don't switch the app yet.** Its writes fail with `permission denied`
  until cutover.

## 3. Rehearse

Run the whole flow, cutover included, against a staging app as a second
migration. Each migration gets its own sandbox.

## 4. Cutover window

1. Turn on Heroku maintenance mode:

   ```bash
   heroku maintenance:on -a <app>
   ```

2. Scale everything that writes to zero:

   ```bash
   heroku ps:scale web=0 worker=0 -a <app>
   ```

3. Optional: **More actions > Snapshot sandbox**.
4. **Cut over.** The dialog asks you to confirm the two steps above and type
   the migration name. The step does seven things:
   - checks that Render has the same indexes as Heroku, all valid, leaving
     out (and listing as `ignored`) any that are invalid on Heroku;
   - waits for replication;
   - compares exact row counts on every table;
   - sets sequences;
   - refreshes materialized views and runs ANALYZE;
   - if the steps logged in as `migration_super_user`, gives everything it
     created to the user in the Render database URL, which could only read
     it until now (see
     [Reading Render before cutover](#reading-render-before-cutover));
   - stops Bucardo.

   If it reports a `MISMATCH`, **do not switch the app**. Bucardo keeps
   running. For a table, investigate with **Exact row counts**. For an index,
   a schema migration probably ran on Heroku after Load schema: on Render,
   build each index it lists as missing with `CREATE INDEX CONCURRENTLY` and
   the definition it shows, and drop each one Heroku doesn't have. If it
   says Heroku changed rows that have no replication key, see
   [Insert-only tables](#insert-only-tables): Render is missing those
   changes, and only a new copy brings them. For an
   index it lists as invalid, run **Build indexes** again, which drops and
   rebuilds it. If Load schema didn't defer that index, Build indexes only
   drops it: build it as above. You can turn Heroku writes back on while you
   do.
   Then run Cut over again.
5. Point the app at Render. Use the internal URL if the app runs on Render.
6. Bring the app back up.

## 5. Clean up

1. **Clean up Heroku** drops the `bucardo` schema and Bucardo's triggers on
   Heroku (and on Render, if present).
2. Optional: **Remove replication keys**, if pg-migrate added any. A unique
   surrogate key is usually harmless, and it helps if you later use logical
   replication, which needs a key to replicate updates and deletes. Keep it
   unless something depends on the table having no key or on its exact
   columns. Otherwise copy the SQL, or let the app run it on Heroku and then
   Render. It drops each index concurrently, then its column and the sequence
   the column owns. `DROP COLUMN` takes a brief exclusive lock, so it runs
   with a 5-second `lock_timeout`. The step waits for Clean up Heroku because
   Bucardo's triggers on Heroku use the column: drop it first and every write
   to the table fails. Do this before Tear down, or run the SQL yourself
   afterwards.
3. **Remove Render superuser**, if the steps logged in as
   `migration_super_user` (preflight created it because Render's default
   user can't disable triggers). It drops the role from Render, so no
   superuser outlives the migration. A role can't drop itself, and Render's
   default user can't drop a superuser, so the step takes two sessions:
   - As `migration_super_user`, in one transaction: `REASSIGN OWNED` gives
     anything it still owns to the user in the Render database URL (cutover
     already did, so this is usually nothing), `DROP OWNED` drops its other
     privileges, and `ALTER ROLE ... NOSUPERUSER` gives up its superuser
     attribute.
   - As the user in the Render database URL, which created it: `DROP ROLE`.

   Before it changes anything, the step checks that this user can drop the
   role (on Postgres 16 and later that takes `ADMIN OPTION` on it, which its
   creator has), that the role has nothing in other databases on the
   server, and that no session is logged in as it. If a check fails, the
   step stops with the SQL to ask Render support to run instead. Then run
   the step again: it finds the role gone and records that. Afterwards
   every script that still uses Render logs in as the Render database URL's
   user, which owns everything the migration created, and preflight won't
   create `migration_super_user` again.
4. **Tear down** saves a final copy of the artifacts and terminates the
   sandbox. It refuses until the cleanup has succeeded, unless no sync was
   ever started: only **Copy data** puts anything of Bucardo's on Heroku. A
   sandbox that never got that far, for example one that couldn't reach the
   databases, can be torn down without the cleanup check. It also refuses
   while `migration_super_user` is still a superuser on Render: once the
   sandbox is gone, only Render support can drop it.
5. Keep the Heroku database until you are confident in the new one.

## More actions

These buttons are under the runbook on a migration's page. The **i** beside
each one shows a short version of this list. Only Restart and Reset run
Bucardo commands, and Exact row counts prints Bucardo's status. The scripts
are in `sandbox/`.

- **Fetch artifacts** copies `/var/lib/migrate` out of the sandbox (`logs/`,
  `artifacts/`, `state/` and `jobs/`) with Render's
  [file download](https://render.com/docs/sandboxes-files), and saves it
  under Artifacts as a `.tar.gz`, up to 200 MB. It runs no script.
- **Exact row counts** runs `status.sh --exact`: `SELECT count(*)` on every
  table on Heroku and on Render. Status counts only the smallest tables
  exactly, up to `STATUS_EXACT_COUNT_MB` (32 MB) of each database per check,
  and shows estimates, marked ≈, for the rest. This reads every row, so it is
  slow on large tables. If Bucardo is running, it also prints
  `bucardo status`
  ([viewing information](https://bucardo.org/Bucardo/cli/#viewing-information))
  and the end of the Bucardo log.
- **Snapshot sandbox** takes a Render
  [runtime snapshot](https://render.com/docs/sandboxes-snapshots) of the
  sandbox: its disk, memory and running processes. To restore it, create a
  new sandbox from the snapshot ID in the log.
- **Diagnostics** runs `diagnose.sh`, which changes nothing. It shows the
  sandbox's outbound IP for the Render database's inbound IP rules, whether
  each database's port accepts a TCP connection, and whether the control
  Postgres, Bucardo and the watchdog are running. See [spike.md](spike.md).
- **Restart Bucardo / watchdog** reruns `start_sync.sh`, the script that
  Copy data runs first with `--configure-only` (steps 1 to 5 below) and
  again at the end. It skips each step that is already done:
  1. Start the local control Postgres, which holds Bucardo's configuration.
  2. `bucardo add db` for Heroku and Render
     ([add database](https://bucardo.org/Bucardo/cli/add_database)).
  3. `bucardo add all tables` into one relgroup
     ([adding tables](https://bucardo.org/Bucardo/cli/#adding-tables),
     [relgroup](https://bucardo.org/Bucardo/object_types/relgroup)).
  4. `bucardo add sync` with `onetimecopy=0`
     ([add sync](https://bucardo.org/Bucardo/cli/add_sync),
     [onetimecopy](https://bucardo.org/Bucardo/operations/onetimecopy)).
     Bucardo validates the sync one table at a time, then moves it to the
     full relgroup, so that adding its triggers can't deadlock with the
     app's writes. The comment in `start_sync.sh` says why.
  5. `bucardo add customcols` for tables with generated columns. The
     comment in `start_sync.sh` says why.
  6. `bucardo start` if Bucardo isn't running
     ([starting Bucardo](https://bucardo.org/Bucardo/cli/#starting-bucardo)).
     If Bucardo is running without the sync, it stops Bucardo and starts it
     again.
  7. Start the watchdog if it isn't running.
  8. Wait until Bucardo runs the sync, and fail with the reason if it
     can't, for example because a database is unreachable.

  On a restart, steps 2 to 5 are already done. Bucardo never copies the
  data: the sync has `onetimecopy=0`, and the script also sets it to 0 on a
  sync that an older image configured. When Bucardo's own copy starts again,
  it empties each table on Render with `DELETE`. The space of the deleted
  rows stays in the table, and a load test ended with tables two to three
  times their size. A restart only replays the changes that wait on Heroku.
  The watchdog (`watchdog.sh`) is part of pg-migrate, not Bucardo: every
  minute it restarts the control Postgres or Bucardo if either has stopped,
  and restarts Bucardo if it's running without the sync. The button is
  enabled from when Copy data starts the sync until cutover.
- **Reset Render target** runs `reset_target.sh --confirm`. It stops the
  watchdog, runs `bucardo stop`
  ([stopping Bucardo](https://bucardo.org/Bucardo/cli/#stopping-bucardo)),
  truncates every migrated table on Render, and drops the indexes Build
  indexes created. Then it drops the `bucardo` schema on Render and the local
  `bucardo` database, which holds all of Bucardo's configuration; Copy data
  creates it again. Bucardo's triggers on Heroku stay, so run Clean up Heroku
  if you aren't copying again soon. It refuses after cutover.
- **Delete migration** removes the migration from the app: its stored
  connection strings, job logs and downloaded artifacts. It doesn't touch
  either database. It's enabled when the migration has no sandbox, or after
  Tear down.

## If something goes wrong

- **A step failed.** Its log is under Activity. Steps are safe to rerun:
  every script is idempotent, and destructive ones ask for confirmation.
- **Bucardo keeps failing.** Status shows "last Bucardo run failed" with the
  reason. The Bucardo log is under Status.
- **Heroku or Render was unreachable for a while.** Bucardo restarts itself
  when it loses a database. If the database is still down when it starts,
  the sync fails validation, and Bucardo 5.6.0 never validates it again: it
  keeps running without the sync. Its log says `Validation of sync ...
  FAILED` and `Active syncs: 0`. Changes made on Heroku meanwhile aren't
  lost: Bucardo's triggers keep them on Heroku. Status says Bucardo is
  running without the sync, and the watchdog restarts Bucardo once both
  databases answer, which replicates them. **Restart Bucardo / watchdog**
  does the same right away.
- **Copy data failed on a table.** The log names the table and gives the
  error from `pg_dump` or `pg_restore`. Tables that weren't started yet were
  skipped. Fix the cause, then run Copy data again. It empties Render's
  tables with `TRUNCATE`, which gives their space back, and copies every
  table again.
- **Start sync failed with `deadlock detected`.** Images built before
  Start sync validated one table at a time added Bucardo's triggers to
  every table on Heroku in one transaction. An app transaction that wrote
  several of the same tables deadlocked with it, and Postgres cancelled one
  of the two. Start a new sandbox from a current image (Reset Render target
  or a new migration), then rerun Copy data. A rerun in the old sandbox
  needs writes to stop while it adds the triggers. See
  [future-work.md](future-work.md).
- **Copy data stopped with `Copy data needs 3 of them`, or failed with
  `too many connections for role`.** Heroku limits connections per database
  user, and your app, pg-migrate and Bucardo usually share that user. Copy
  data needs one connection for its snapshot, one per table or chunk it
  copies at once (`COPY_JOBS`, default 4; splitting a table into chunks
  doesn't add any) and one for Status, and Bucardo needs
  several of its own while it runs. Before it changes anything, Copy data
  logs the limit and who holds the connections, by application name. With
  too few free it copies fewer tables at once; with none it stops. A table
  whose connection is refused mid-copy is tried again up to 5 times
  (`COPY_RETRIES`), 10, 20, 30, 40 and 50 seconds apart, so this error means
  the connections stayed full for minutes. Free some, for example by
  lowering your app's pool size or scaling down a process type that holds
  idle connections, then run Copy data again. `heroku pg:info` shows the
  connections in use and the limit. See [future-work.md](future-work.md).
- **Status says Heroku changed rows that have no replication key.** A row
  from before the key was added to an insert-only table was updated or
  deleted after the copy. Bucardo can't replicate that, so Render still has
  the row as it was. Find what changes those rows (a cleanup or retention
  job?) and stop it until cutover, then run **Reset Render target** and
  **Copy data**. If the table isn't insert-only after all, it needs the
  backfill, which only works before Load schema: **Clean up Heroku**,
  **Remove replication keys**, then start a new migration and add the keys
  again without ticking the table.
- **The web app was redeployed mid-step.** Nothing to do: the job resumes
  and its log says so.
- **A script in the image is wrong.** Fix it in `sandbox/`, deploy, rebuild
  the image, and start a new sandbox from it (Reset Render target or a new
  migration). A running sandbox keeps the image it started with.
