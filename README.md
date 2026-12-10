# db_migrate: Heroku Postgres to Render Postgres with Bucardo

Moves a Heroku Postgres database to Render Postgres with near-zero
downtime. Bucardo copies every table, then keeps replicating changes until
you cut over.

Everything runs on Render; nothing runs on your laptop:

- **A web app** (this repo's `app/`, deployed with `render.yaml`) where you
  create migrations, enter the connection strings, and click through the
  runbook while watching live status. Several migrations can run at once.
- **One sandbox per migration**, started from a custom image that holds
  Bucardo, a local Postgres with Bucardo's control database already set up,
  the Postgres client tools, and the migration scripts (`sandbox/`).
- **The image is built in a sandbox too**, from Render's default image, and
  pushed to your GitHub container registry. The build sandbox never sees
  your GitHub token: a brokered credential on its sandbox group adds the
  token to registry requests on the way out.

## Deploy

1. Create the Blueprint from this repo (`render.yaml`): a Python web service
   and a small Postgres for the app's own state, both in the **Production**
   environment of the **Render PG Migrate** project. The service has Render's
   authentication enabled (`authentication: enabled: true`). That signs users
   in and forwards their access token, which the app verifies on every
   request (see Access below).
2. Render asks for these when it creates the Blueprint. To change them later,
   open the web service's **Environment**:

   | Variable | Value |
   |---|---|
   | `AUTH_ISSUER` | Issuer of the access tokens your identity provider sends, e.g. `https://<org>.okta.com` (see Access below) |
   | `RENDER_API_KEY` | API key of a **workspace admin**: creating brokered credentials needs admin |
   | `RENDER_WORKSPACE_ID` | The workspace the sandboxes belong to (`tea-...`) |
   | `GITHUB_REGISTRY` | e.g. `ghcr.io/your-org` (the image becomes `ghcr.io/your-org/pg-migrate:<commit>`) |
   | `GITHUB_USERNAME` | The GitHub user the token belongs to |
   | `GITHUB_TOKEN` | Classic PAT with `write:packages` (includes `read:packages`) |

   `APP_SECRET_KEY` is generated for you. It encrypts stored connection
   strings, so don't change it once migrations exist.

   `SANDBOX_IDLE_TIMEOUT_SECONDS` (default `300`, set in `render.yaml`) is how
   long a migration sandbox waits with no step running before it suspends.
   See Suspending between steps below.

   `KEYS_DISK_WARN_PERCENT` (default `5`) sets when preflight warns about the
   free disk that adding replication keys takes on Heroku: from that
   percentage of the Heroku database's size. A number like `5` or `2.5`;
   `0` always warns. It applies to sandboxes created afterwards.

   The image covers Postgres 14 to 18 on either side, so you don't set a
   version per migration. It holds client tools for each of
   `PG_CLIENT_MAJORS` (default `14 15 16 17 18`), and the schema step dumps
   with the target's version, or the source's if the target is older.
   Preflight reports which one it will use. To support another major, add it
   to `PG_CLIENT_MAJORS` and rebuild the image. `PG_MAJOR` (default 17) is
   only the version of the sandbox's own Postgres, which holds Bucardo's
   control database, so it doesn't have to match either database.
3. Decide on sandbox groups. You don't have to create any: the app looks up
   its two groups by name in `RENDER_WORKSPACE_ID`, and creates a missing
   one the first time it needs it.

   | Group | Default name | Setting | Holds |
   |---|---|---|---|
   | Migration group | `pg-migration` | `SANDBOX_GROUP` | One sandbox per migration, and the imported image they start from |
   | Build group | `pg-migration-build` | `BUILD_SANDBOX_GROUP` | The image-build sandbox and the brokered GitHub credential |

   - **Both groups go in the app's project environment.** A Blueprint can't
     declare sandboxes, so the app puts the groups in the environment its own
     service is in (Production of Render PG Migrate): it creates a missing
     group there, and moves an existing group there the first time it uses it
     after a deploy. Their sandboxes follow their group. The app skips this
     when its service isn't in a project or is in a different workspace from
     `RENDER_WORKSPACE_ID`. If a move fails, the app logs a warning and uses
     the group where it is.
   - **To use groups you already have,** set those variables to the groups'
     names, not their `sbg-...` IDs. **Image & settings > Configuration** shows
     which groups the app is using.
   - **To choose the region,** create the group yourself in that region before
     the first build, under the name the app looks for. A group's region
     decides where its sandboxes run, and the app creates groups without
     choosing a region.
   - **Keep the two groups separate.** The build group's credential adds your
     GitHub token to registry requests from every sandbox in that group.
   - **If you change `SANDBOX_GROUP` later,** select **Import into sandbox
     group** (or rebuild) before creating sandboxes. Imported images belong
     to a group, and existing sandboxes stay in their old group.
   - **Outbound network access** is set on each sandbox when the app creates
     it, as an allow-list of hosts. A sandbox can reach nothing else.
     - **The build sandbox** uses `BUILD_NETWORK_POLICY`. `render.yaml` sets it
       to every host the build contacts: `github.com` and
       `release-assets.githubusercontent.com` (BuildKit), `mirror.gcr.io`
       (base image), `deb.debian.org` and `apt.postgresql.org` (packages, over
       HTTPS), and `ghcr.io` (push). If you change `BASE_IMAGE` or
       `GITHUB_REGISTRY`, add their hosts. It also takes `allow-all` or
       `deny-all`.
     - **Each migration sandbox** is always `allow-all`. Render's
       allow-lists admit HTTPS only, and the sandbox talks Postgres over
       TCP, so an allow-list breaks its database connections (a sandbox
       created under one reported both databases unreachable). The app
       still works out the allow-list each sandbox would need, from that
       migration's settings: the hosts of its Heroku and Render database
       URLs, its Slack webhook's host if it has one, and `api.ipify.org`
       (Diagnostics uses it to find the sandbox's outbound IP). Bucardo
       needs nothing else outside the sandbox. The list is logged when the
       sandbox is created and shown on the migration's page, but it isn't
       applied. Database hosts must be DNS names, not IP addresses: the app
       refuses a URL whose host couldn't go in an allow-list.
     - **A sandbox created under an allow-list** (by an earlier version of
       the app) can't be switched: Render can't change a sandbox's network
       policy after it's created. The migration's page says so. Tear the
       sandbox down and create it again; the new one is `allow-all`. If
       Create sandbox finds such a sandbox left over under the migration's
       name, it terminates it and creates a new one instead of reusing it.
4. Make sure credential brokering is enabled for the workspace. It's in
   alpha and Render switches it on per workspace; without it the build stops
   when it saves the credential, with a 404 from Render.
5. Open the app and go to **Image & settings > Build & push image**.
6. Select **New migration** and follow the runbook. See [docs/runbook.md](docs/runbook.md).

## How the image gets built

```
web app ──create──▶ build sandbox (Render default image, group pg-migration-build)
   │                   │ uploads image/, sandbox/, builder/ from this deploy
   │                   │ builder/build_image.sh: downloads BuildKit, builds, pushes
   │                   ▼
   │                ghcr.io ◀── GET /token gets "Authorization: Basic user:token"
   │                            added by Render's credential broker, not the sandbox
   └──import by digest──▶ sandbox group pg-migration ──▶ migration sandboxes
```

- On each build the app makes sure the build group has one brokered
  credential: id `registry-token`, domain = the registry host, path
  `/token`, injection `basic`, value `user:token`. A registry client asks
  `/token` for a short-lived bearer token before pushing. The broker
  authenticates that one request, and the push then uses the bearer token,
  which nothing overwrites. The credential is rewritten only when the token
  changes.
- Builds are tagged with the deployed commit (`RENDER_GIT_COMMIT`), so the
  image always matches the app's own `sandbox/` scripts. The build log
  starts with facts about the default image (user, arch, OS, PID 1). The
  first build therefore answers the platform questions in
  [docs/spike.md](docs/spike.md).
- The finished image is imported into the migration group by digest, using
  `GITHUB_USERNAME`/`GITHUB_TOKEN` for that one import. Render does not
  store them.

## How a migration works

[docs/how-it-works.md](docs/how-it-works.md) walks through each step's SQL,
with links to the source.

1. **Preflight** checks both databases read-only. It blocks on missing
   trigger-disable permission (`SET session_replication_role`), tables
   without a key Bucardo can use, extensions the schema uses that Render
   can't create, unreachable databases, a database older than Postgres 14
   (pg-migrate supports 14 and above), or a source newer than the image's
   client tools.
   - **Extensions.** Preflight creates every extension Heroku has on Render
     in a transaction it rolls back, each in its own savepoint, with the
     ones others require first (`postgis` before `pgrouting`). Load schema
     runs the same transaction and commits it. If Render can't create an
     extension, preflight looks for what in the migrated schemas uses it:
     column and domain types, defaults, constraints, indexes, views,
     triggers and function signatures. It warns about every such extension,
     starting with **USED** (and by what) or **NOT USED**. A used one also
     blocks, because the schema can't load without it. Load schema skips an
     unused one and logs the same warning. Function bodies aren't checked,
     so make sure the app doesn't call a skipped extension. Preflight also
     warns when Render's version is older than Heroku's, or when Render
     already has the extension in another schema.
   - **Extension tables.** A table an extension owns isn't migrated, even in
     a migrated schema: `CREATE EXTENSION` fills Render's own copy. The
     common one is PostGIS's `spatial_ref_sys`, which Heroku databases from
     before `heroku_ext` have in `public`. The platform's superuser owns it,
     so the Heroku role can't put Bucardo's triggers on it. Preflight lists
     these tables. Rows someone added to one don't reach Render. For
     PostGIS, preflight finds them with the filter PostGIS registers for
     `spatial_ref_sys` and warns about each custom SRID Render lacks. The
     warning includes SQL that adds them on Render.
   - **SQL in warnings.** A warning whose fix is SQL the migration's own
     roles can run (the custom SRIDs, or moving an extension Render has in
     another schema) offers **Run it for me** next to **Copy SQL**.
     Preflight saves that SQL in the sandbox under its sha256
     (`artifacts/fixes/`), and `fix.sh` runs the saved file whose hash the
     page sent, in one transaction, as the role the steps log in as. The
     app accepts only a hash the latest preflight offered, and preflight
     runs again afterwards. SQL that needs Render support gets no button.
   - **Replication keys.** A table needs a primary key, or a unique index
     without a predicate or expressions whose columns hold no NULLs. For the
     others, `keys.sh` writes SQL that adds a surrogate key without locking
     the table, filled in paced batches with a `VACUUM` after each tenth of
     the table, and reports how much free disk it needs on Heroku. That's
     a warning from `KEYS_DISK_WARN_PERCENT` (5%) of the database's size,
     and an INFO line below it. The
     runbook shows it to copy into `heroku pg:psql`, or runs it, and later
     removes the key the same way. A table the app only inserts into can
     skip the backfill (insert-only): old rows keep a NULL key, Copy data
     copies them as they are, and a trigger on Heroku catches any update or
     delete of one, which Status reports and Cut over refuses. See
     [docs/runbook.md](docs/runbook.md#replication-keys).
   - **Render superuser.** Render's default database user can't set
     `session_replication_role`. Preflight then creates `migration_super_user`
     itself, as that user, with a password the app generated when the
     migration was created. The password is kept with the migration's other
     encrypted secrets and never shown: `CREATE ROLE` gets its SCRAM hash, so
     it isn't in the SQL Render runs or logs either. The one thing left for
     you is the SQL preflight shows for Render support to run, which makes it
     a superuser. Once it can set the parameter, every step logs in as it,
     with `channel_binding=disable`: Render's external endpoint fails SCRAM
     channel binding for users created after the database. The Render
     database URL stays the app's own credential.
     - If `migration_super_user` already exists, preflight gives it the app's
       password while it isn't a superuser yet. If it's already a superuser
       with a password the app doesn't have, preflight asks you to have
       Render support drop it, so it can create it again.
     - Until cutover, `migration_super_user` owns everything the steps
       create. Load schema gives the user in the Render database URL
       read-only access to it (step 2), and cutover makes that user the
       owner (step 5).
     - After the migration, **Remove Render superuser** drops
       `migration_super_user` again (see step 6).
2. **Schema** first creates Heroku's extensions on Render, as preflight
   tried them, skipping with a warning any that Render can't create and
   nothing uses. `extensions.sql` in the schema artifacts lists what ran and
   what was skipped. Then it loads the Heroku schema into Render *without* its
   `CREATE INDEX` statements. Constraints stay, and so do the unique indexes
   that foreign keys or Bucardo's keys depend on. When the steps log in as
   the Render superuser, the same transaction gives the user in the Render
   database URL read-only access: `USAGE` on the migrated schemas and on
   the schemas their extensions are in, and `SELECT` on their tables, views,
   materialized views and sequences. That user can't write, call `nextval`
   or change the schema until cutover. See
   [docs/runbook.md](docs/runbook.md#reading-render-before-cutover).
3. **Copy data** copies the rows with `pg_dump` and `pg_restore`, then
   starts replication. It does these things in this order:
   1. It configures one Bucardo relgroup and one sync with `onetimecopy=0`,
      and Bucardo puts its triggers on every table on Heroku, one table at a
      time (`start_sync.sh --configure-only`). From then on, Heroku records
      every change in Bucardo's delta tables. Bucardo doesn't run yet, so the
      changes wait there.
   2. It empties Render's tables with `TRUNCATE`.
   3. It exports a snapshot on Heroku, and keeps that transaction open until
      the copy ends. Every `pg_dump` reads from this snapshot, so the copy is
      one point in time.
   4. It runs `COPY_JOBS` copies at a time (default 4, or `--jobs N`),
      largest first. For each table, `pg_dump --data-only` is piped into
      `pg_restore` on Render, in one transaction. Nothing is written to the
      sandbox's disk. Load schema deferred the indexes, so Render maintains
      only the primary keys and the unique indexes that foreign keys and
      Bucardo need while the rows load.
      A table larger than a chunk is copied in chunks instead: ranges of its
      blocks, each read from the same snapshot with
      `COPY (SELECT ... WHERE ctid >= ... AND ctid < ...)` and piped into
      `COPY ... FROM STDIN` on Render in one transaction. The chunks go in
      the same queue as the tables, so several jobs can copy one large
      table at once. Without chunks, a table that holds most of the data
      would keep one job busy long after the others have finished. A chunk
      uses one connection on each side, as a table does, so splitting adds
      no connections. Raising `COPY_JOBS` does.
      The copy holds no lock on Heroku for its whole length. Each read
      locks its table (`ACCESS SHARE`, as any `SELECT` does) only while it
      runs, and with chunks a read lasts one chunk, not the whole table. A
      `VACUUM FULL`, `CLUSTER`, `pg_repack`, `TRUNCATE` or rewriting
      `ALTER TABLE` on a table that is still being copied would move or hide
      its rows. Each of those gives the table a new file (`relfilenode`), so
      Copy data checks every table's file after reading it. If the file
      changed since the snapshot, the copy stops and names the table.
      `COPY_CHUNK_MB` sets the chunk size. The default, `auto`, is the
      tables' total size divided by 8 × `COPY_JOBS`, between 1 GB and
      32 GB. `0` copies every table whole. Chunks need Heroku on Postgres
      14 or later, which can read a range of blocks without scanning the
      whole table. Preflight shows what Copy data will split.
      The job log names the `pg_dump` and `pg_restore` versions and each
      table's command, and shows `pg_restore --verbose` output as
      `pg_restore[<table>]: ...`. Every `COPY_PROGRESS_SECONDS` (default
      30) it logs, for each table loading, the rows `pg_restore` has loaded
      on Render (from `pg_stat_progress_copy`, Postgres 14 and later)
      against Heroku's estimate, then how many tables are done.
   5. It runs `start_sync.sh`, which starts Bucardo. Bucardo replays the
      changes Heroku recorded since step 1, then keeps replicating. A change
      made between steps 1 and 3 is in the copy too. Bucardo replays a
      change by deleting the row on Render and copying Heroku's current
      version, so it does no harm to apply a change twice.

   If a table fails, the step stops. A rerun empties Render's tables and
   copies them all again. Once the data is copied, a rerun only starts the
   sync. If the copy finished but starting the sync failed, the app queues
   **Start sync** itself. A Start sync asked for before the data is copied
   (by the API, or by a page loaded before Copy data existed) runs Copy
   data instead. A watchdog restarts Bucardo or the local Postgres if either stops.
   It also restarts Bucardo when it's running without the sync, which
   happens when a database was unreachable as Bucardo started.
4. **Build indexes** creates every deferred index `CONCURRENTLY` on Render
   after the copy. Getsafe measured more than 100x faster copies this way.
   - Bucardo keeps replicating during the build, and the new indexes
     include the rows it writes.
   - It first waits for any index build on Render that it didn't start,
     such as one left running when an earlier run's job died. Render keeps
     building after its client is gone.
   - With `--jobs N`, it builds N tables at once, and each table's indexes
     one after another.
   - When a build fails, it records the error, waits for Render to answer
     again (up to `INDEX_RENDER_WAIT` seconds, as after a restart), and
     waits for any build Render is still running on that table before it
     moves on. It makes three attempts, dropping and rebuilding invalid
     indexes each time.
   - Status lists an index that a failed build left invalid, with the error
     and what to do. It doesn't list one that is still being built. While
     any are invalid, the step can run again, even after it has finished.
   - It checks that Render has every index Heroku has, all valid. It leaves
     out indexes that are invalid on Heroku, which `pg_dump` doesn't dump.
     Preflight warns about those.
5. **Cutover**, after Heroku writes stop, does seven things:
   - requires Render to have the same indexes as Heroku, all valid, which
     catches a schema migration that ran on Heroku during replication.
     Indexes that are invalid on Heroku are left out, and the report lists
     them;
   - waits for a sync that started after the stop;
   - requires exact row counts to match on every table;
   - sets sequences;
   - refreshes materialized views and runs ANALYZE;
   - if the steps logged in as the Render superuser, gives everything it
     created (schemas, tables, sequences, views, extensions) to the user in
     the Render database URL. That user, which could only read until now,
     becomes the owner, with every privilege;
   - stops Bucardo.
6. **Clean up Heroku** drops the `bucardo` schema and its triggers.
   **Remove Render superuser**, when the steps logged in as
   `migration_super_user`, drops it from Render. A role can't drop itself,
   and Render's default user can't drop a superuser, so it takes two
   sessions. First `migration_super_user`, in one transaction, gives
   anything it still owns to the user in the Render database URL, drops its
   other privileges and gives up its own superuser attribute. Then that
   user, which created it, drops the role. **Tear down** saves the artifacts
   and terminates the sandbox, and refuses while `migration_super_user` is
   still a superuser.

Every step is a job. Scripts run detached inside the sandbox (`job.sh`);
the app tails their logs and checkpoints progress in Postgres. A deploy or
restart of the web app therefore resumes running jobs instead of losing
them. Status (phase, row counts, copy and index progress) comes from the
databases, refreshed every 30 seconds while a step runs or Bucardo
replicates.

A page left open across a deploy of the app shows **pg-migrate was
updated** with a Reload button. Until it's reloaded, the app refuses the
steps it asks for, because the new deploy's steps may differ.

### Suspending between steps

A migration sandbox suspends when it's idle between steps, so you don't
pay for it while nothing happens:

- **How it suspends.** Render has no suspend call. Instead, the app creates
  each sandbox with an idle timeout, `SANDBOX_IDLE_TIMEOUT_SECONDS`
  (default 300, Render's minimum). Render suspends a sandbox after that long
  without a command or file transfer. A suspended sandbox keeps its files
  and network policy.
- **How it wakes.** Every step, Fetch artifacts, Snapshot and Tear down wake
  the sandbox first. Render resumes a sandbox on its next command, so the
  app runs `true` and waits for it to be running. A rerun of Create sandbox
  reuses a suspended sandbox rather than starting a second one.
- **When it stays awake.** Processes left running in the background don't
  count as activity, so the app keeps the sandbox busy with status checks:
  - while a step runs (its own polling does this too);
  - from **Copy data** until a **Cut over** that succeeds, or **Reset Render
    target**, because Bucardo must keep replicating. If the sandbox suspends
    anyway, for example because the web app was down for longer than the
    timeout, the next status check wakes it.

  At other times, the status check after a step reads the step's results,
  and then the app only reads the sandbox's state from the API. The Status
  panel keeps the last result and says the sandbox is suspended.
- **Caveats.**
  - The idle timeout is fixed when a sandbox is created, so a change
    applies to new sandboxes only. Sandboxes created before this feature
    never suspend.
  - Whether processes survive a suspension is still unconfirmed (see
    [docs/spike.md](docs/spike.md)). If they don't, a step interrupted by
    one fails and can be rerun, and a stopped Bucardo shows as *Needs
    attention*; **Restart Bucardo / watchdog** fixes that.
  - Set the timeout to `0` to keep sandboxes running between steps.

## Secrets

- Connection strings are encrypted in the app's database (Fernet, keyed
  from `APP_SECRET_KEY`). The browser never receives them, and job logs are
  redacted against them.
- A migration sandbox gets them as environment variables at creation. Inside
  it they go into a libpq service file outside the artifact directory, so
  passwords never appear in command lines, Bucardo's tables, script output,
  or downloadable artifacts.
- The GitHub token is used only for the brokered credential and the image
  import. Tests assert that it never appears in any sandbox command,
  environment, upload or log.
- See Access below for how every request is authenticated.

## Access

Every request except `/healthz` must carry a valid access token in
`X-Forwarded-Access-Token`, which Render's service authentication adds after
sign-in. The app checks it itself, in one of two ways (`AUTH_VERIFY`):

- **`jwt`** (default): the token must be a JWT. The app checks:
  - the signature, against the issuer's published keys, rotation included;
  - expiry, issuer, and audience when one is configured;
  - the algorithm, which must be on an asymmetric allow-list, so `none` and
    HMAC are rejected.

  Okta's org authorization server and Entra ID send JWTs.
- **`userinfo`**: the app sends the token to the issuer's userinfo endpoint,
  which says whether it's valid and whose it is. Use this when the access
  token isn't a JWT. Auth0, for example, sends an opaque or encrypted token
  unless the login asks for an API audience. Each answer is reused for 5
  minutes, so a user who loses access can keep it for up to 5 more minutes.
  The audience can't be checked this way.

A request that reaches the service without a valid token is refused,
including one over Render's private network. Anyone signed in is allowed in
unless `AUTH_ALLOWED_USERS` narrows it (users or `@domains`). The signed-in
user is shown in the top bar and recorded on every job and migration.

It works with any OpenID Connect provider:

| Setting | Default | |
|---|---|---|
| `AUTH_ISSUER` | (required) | e.g. `https://render.okta.com`, `https://<tenant>.auth0.com/`, `https://login.microsoftonline.com/<tenant>/v2.0` |
| `AUTH_VERIFY` | `jwt` | `jwt` or `userinfo` (see above) |
| `AUTH_JWKS_URL` | from `<issuer>/.well-known/openid-configuration` | Signing keys |
| `AUTH_USERINFO_URL` | from the same discovery document | Used by `userinfo`, and to show the user's name |
| `AUTH_AUDIENCE` | unset (not checked) | Required `aud`; `jwt` only |
| `AUTH_ALGORITHMS` | `RS256` | Asymmetric algorithms only |
| `AUTH_TOKEN_HEADER` | `X-Forwarded-Access-Token` | |
| `AUTH_USER_CLAIM` | `sub` | Claim that names the user, e.g. `email`. With `email`, an unverified email is refused |
| `AUTH_ALLOWED_USERS` | unset (anyone signed in) | Comma list of users and `@domains` |

For Auth0, set `AUTH_ISSUER=https://<tenant>.auth0.com/` (the trailing
slash is part of Auth0's issuer), `AUTH_VERIFY=userinfo` and
`AUTH_USER_CLAIM=email`. Auth0's `sub` is an ID like `auth0|64f...`.

The log shows the settings at startup and one line per refused request:
the reason, the kind of token that arrived (JWT with its algorithm, issuer
and audience; encrypted; or opaque), and which login headers were present.
It never logs the token itself. The user's first request each hour is
logged as a sign-in. With no `AUTH_ISSUER` the app refuses to start;
`PGM_DEV=1` turns authentication off for local development only, and is
ignored on Render. State-changing requests also need a custom header and a
same-origin `Origin`. The platform adds the token to any request from a
signed-in browser, so these checks stop cross-site request forgery.

## Layout

| Path | What |
|---|---|
| `app/` | The web app: Starlette, the Render Python SDK, Postgres for state, token verification |
| `image/` | Dockerfile for the migration image, the pinned PGDG key, `bucardorc` |
| `sandbox/` | Scripts baked into `/opt/migrate` in the image |
| `builder/` | `build_image.sh`, run in the build sandbox |
| `render.yaml` | Blueprint: web service + Postgres in the Render PG Migrate project's Production environment |
| `test/` | Docker Compose harness, shell unit tests (`unit/`) and end-to-end specs (`e2e/`) |
| `seed.sql` | A small two-table fixture (hstore, collation-sensitive names) to try a migration on |
| `loadtest/` | A complex schema with a fuzzed-data generator sized up to 500 GB and beyond, and a web app that drives traffic through a cutover rehearsal and checks indexes across the collation change. See [loadtest/README.md](loadtest/README.md) |

## Testing

The shell tests use two frameworks, pinned and installed by
`test/install_tools.sh` into `test/.tools/bin`: [bashunit](https://bashunit.com)
for the unit tests of the shell helpers (`test/unit/*_test.sh`), and
[ShellSpec](https://shellspec.info) for the end-to-end specs, written as
Describe / It / The ... should (`test/e2e/*_spec.sh`).

```bash
test/install_tools.sh && export PATH="$PWD/test/.tools/bin:$PATH"
bashunit                                  # shell helpers: URL parsing, service file, redaction
shellspec test/e2e/migration_spec.sh      # the migration scripts against Postgres containers
shellspec test/e2e/build_image_spec.sh    # builder/build_image.sh in a plain Debian container
cd app && pip install -r requirements-dev.txt && python -m pytest   # web app unit tests
PGM_E2E=1 python -m pytest tests/test_e2e.py                        # the web app end to end
cd ../loadtest && pip install -r requirements-dev.txt && python -m pytest   # loadtest/ (database tests need LOADTEST_TEST_URL)
```

`app/tests/test_e2e.py` uses a Docker-backed stand-in for the Render API. It
runs the image build in a "default image" container, pushes to a local
registry, and imports the exact digest. It then runs two migrations in
their own sandboxes: one through the whole runbook, the other blocked at
preflight. It restarts the web app mid-build to prove jobs resume. CI runs
all of these.

## What testing taught us

- **Bucardo's own initial copy left tables two to three times their size.**
  In a load test, Bucardo and the Render database restarted during the
  initial copy (`onetimecopy=1`). Each time the copy started again, Bucardo
  emptied the tables on Render with `DELETE` and then copied them again. The
  space of the deleted rows stayed in each table: the database was 7.5 GB on
  Render and 3.9 GB on Heroku. Each query that scanned a table read two to
  three times the pages, and less of the data fit in memory. Now Copy data
  copies with `pg_dump` and `pg_restore` and empties the tables with
  `TRUNCATE`, which gives the space back. The sync has `onetimecopy=0`, so
  Bucardo never copies. To repair a database that already has this problem,
  run `VACUUM FULL` on each table.
- **Two concurrent index builds on one table deadlock.** The second waits
  for the table lock. Before the first can finish, it waits for every older
  transaction, the second's included. Postgres then cancels the first, after
  its scan is done. `build_indexes.sh --jobs N` therefore runs each table's
  indexes one after another.
- **Index builds outlive their client.** If the job running
  `CREATE INDEX CONCURRENTLY` dies, Render keeps building. Dropping that
  index or running `ANALYZE` on its table deadlocks with the build in the
  same way, so `build_indexes.sh` waits for builds it didn't start.
- **A build's client can fail while Render keeps building.** When a
  connection drops mid-build (for example, a NAT drops it after a long silent
  `CREATE INDEX CONCURRENTLY`), the build goes on without its client. The
  next build on that table then deadlocks with it, and Postgres cancels the
  orphan, which leaves its index invalid after a full scan. A build that
  outlasts the drop on every attempt never finishes. The service file now
  sets TCP keepalives, and `build_indexes.sh` waits for builds still running
  on a table after a statement fails.
- **Invalid indexes on Heroku.** `pg_dump` leaves out an index that a failed
  `CREATE INDEX CONCURRENTLY` left invalid, so the index checks leave it
  out too. Otherwise Build indexes and Cut over could never pass.
- **Extension tables.** `bucardo add all tables` also adds tables that
  extensions own, such as PostGIS's `spatial_ref_sys` in `public`, and the
  Heroku role can't put triggers on them. pg-migrate leaves them out of every
  step (`migrated_tables_where` in `sandbox/lib.sh`). Bucardo's `-T` matches
  a bare table name in every schema, so `start_sync.sh` checks the
  relgroup's table count afterwards. The test harness has a stand-in PostGIS
  in `public` (`test/extensions`).
- **Generated columns.** Bucardo 5.6.0 puts generated columns in its COPY
  column list, which Postgres rejects. `start_sync.sh` adds a `customcols`
  clause listing only the ordinary columns.
- **`bucardo kick <sync> 0`** can return on a run that started before writes
  stopped, so cutover kicks twice.
- **BuildKit** finds its OCI runtime only as `runc` on `PATH`; its
  `--oci-worker-binary` flag doesn't satisfy that check.
- **Reruns.** `job.sh` used to append each run's output to the same log, so
  a rerun of preflight re-read the previous run's blockers. Each run now
  starts a fresh log.
- **Zombies** from a PID 1 that never reaps still answer `kill -0`; process
  checks treat them as dead.
- **Keys without a primary key.** `bucardo add all tables` silently skips a
  table with no primary key and no unique index. For a table without a
  primary key, Bucardo uses a unique index with no predicate and no
  expressions: the one with the fewest columns, the newest on a tie. It
  doesn't check that the index is valid or its columns NOT NULL, so
  preflight does. With its default strict checking, Bucardo refuses a sync
  where a column has a DEFAULT on one side only, so a surrogate key must
  reach Render with its default. Adding it before Load schema does that.

## Known limits

- Sandboxes, image import and credential brokering are in beta or alpha.
  Someone should watch each migration.
- Not yet run against real Render: the tests stand in for the Render API
  with Docker. The first real build and the Diagnostics action answer the
  open platform questions in [docs/spike.md](docs/spike.md).
- One-way: writes made to Render after cutover don't flow back to Heroku.
- Indexes are built under Render's collation; if preflight reports a
  difference, a person decides whether the sort-order change is acceptable.
- Large objects are not migrated.
- Rows added to an extension's own tables are not migrated. Preflight warns
  about custom SRIDs in PostGIS's `spatial_ref_sys`, with SQL that adds them
  on Render, but not about other extensions' tables.
- The app, pg-migrate and Bucardo usually share the Heroku user's
  connection limit. Copy data counts the free connections before it changes
  anything: with too few it copies fewer tables at once, and with none it
  stops and says which applications hold them. A table whose connection is
  refused mid-copy (`too many connections for role`) is tried again, up to 5
  times. Bucardo has no such check: when the app leaves it no connections,
  it can't log in to Heroku. Rerun the step once the cause is gone
  (docs/runbook.md, "If something goes wrong").
  [docs/future-work.md](docs/future-work.md) proposes a check before Bucardo
  starts. Copy data doesn't deadlock with the app's writes: Bucardo adds its
  triggers one table at a time.
- An insert-only table (Replication keys) relies on Heroku's statistics and
  on you: the step only takes a table with no updates or deletes since the
  statistics were last reset, but a job that hasn't run since then doesn't
  show. If one changes an old row after the copy, Status and Cut over catch
  it, and the fix is a full new copy. Copy data adds the trigger that
  catches it to each insert-only table, one at a time, with a 5-second lock
  timeout.
- A failed copy starts again from the first table. Copy data doesn't resume
  from the tables it already copied.
- While Copy data runs, its open transaction on Heroku stops vacuum from
  removing rows that were deleted or updated after the copy began, and
  Bucardo's delta tables on Heroku grow with every write. On a busy
  database, check Heroku's disk before a long copy.
