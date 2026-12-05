# pg-loadtest: a big, awkward database and the traffic to rehearse a cutover

`seed.sql` at the repo root stays the small two-table fixture. This directory
is the complex version, for rehearsing a full pg-migrate cutover under load:

- **A schema** (`sql/`): 17 tables in a delivery-marketplace shape, foreign
  keys, 67 indexes of every common kind, `hstore` and `postgis` columns, text
  built to make collations disagree, three tables with no index at all, and
  two custom SRIDs that pg-migrate doesn't copy.
- **A generator** (`seed.py`): fills the schema with fuzzed rows in Python, to
  any size from a few MB to 500 GB and beyond. Deterministic, parallel,
  resumable, and able to run on several machines at once.
- **A web app** (`pgload/`): stands in for your production app. It sends a
  dialable rate of simple and complex queries at Heroku, and at Render once you
  switch it there with a button. It shows live Postgres stats for both, walks
  you through the cutover, and proves the indexes on Render return correct
  results even though the collation changed.

To rehearse a cutover, seed Heroku ([Seeding](#seeding)), deploy the app
([Run it](#run-it)), then follow [A cutover rehearsal](#a-cutover-rehearsal).

## The schema

`sql/tables.sql` creates the tables with no keys or indexes, so the bulk load
is fast. `sql/indexes.sql` adds everything else afterwards. To get the empty
schema by hand:

```bash
psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f loadtest/sql/tables.sql -f loadtest/sql/indexes.sql
```

| Table | Per 1,000 users | Highlights |
|---|---|---|
| `regions` | 49 rows total | Cities like São Paulo, Zürich, İstanbul, 東京; `geometry(MultiPolygon)` boundaries, GiST |
| `users` | 1,000 | Names with accents, decomposed accents, case and punctuation variants, several scripts; unique `lower(email)`, `full_name` under the default collation and under `COLLATE "C"`, `hstore` prefs (GIN), `geography` home (GiST), partial index |
| `merchants`, `stores`, `products`, `inventory`, `delivery_zones` | 4 / 12 / 160 / 288 / 24 | `text_pattern_ops` and expression indexes, `text[]` tags (GIN), `INCLUDE` and partial indexes, store points and zone polygons (GiST) |
| `orders`, `order_items`, `payments`, `deliveries`, `reviews` | 6,000 / 15,000 / 6,500 / 5,600 / 800 | BRIN on `placed_at`, partial "open orders" index, `upper(coupon_code)`, `hstore` meta, delivery routes as `LineString`, a generated column, an `updated_at` trigger |
| `couriers`, `cart_items` | 7 / 600 | KNN on last location; composite primary key |
| `page_views`, `courier_pings`, `audit_events` | 15,000 / 10,000 / 6,000 | **No index and no primary key.** pg-migrate's preflight blocks them and its Replication keys step adds `mig_id` |

Plus a view over a five-way join (`order_overview`) and a small materialized
view (`region_store_stats`) that pg-migrate's cutover refreshes. Nothing in
the views calls an extension function, so they load on Render whether
`hstore` and `postgis` live in `heroku_ext` (Heroku) or `public` (Render).

The seed also adds two coordinate systems that PostGIS doesn't ship to
PostGIS's `spatial_ref_sys`: local metric grids centred on São Paulo (SRID
910001) and Zürich (910002). `spatial_ref_sys` belongs to PostGIS, so
pg-migrate doesn't copy it, and its preflight warns that Render lacks the two
SRIDs. If the database user can't write `spatial_ref_sys` (the platform's
superuser may own it), the seed says so and continues without them.

## Seeding

```bash
pip install -r loadtest/requirements.txt
python loadtest/seed.py --size 500GB --dry-run                   # the plan, no database
python loadtest/seed.py --url "$HEROKU_DATABASE_URL" --size 20GB  # clear, then fill
python loadtest/seed.py --url "$HEROKU_DATABASE_URL" --resume     # continue an interrupted seed
```

**Every run without `--resume` clears the database first.** It drops
everything in the target schema (`--schema`, default `public`): tables, views,
materialized views, sequences, functions and types, whoever's they are, such
as `seed.sql`'s tables or the `mig_id` keys pg-migrate added. It also drops
pg-migrate's `bucardo` schema, and with it Bucardo's triggers. Extensions
(`hstore`, `postgis`) and what they own stay. It all happens in one
transaction, so a failure drops nothing. It refuses to start while another
`seed.py` is connected, and gives up if other sessions (the load-test app,
Bucardo, an open transaction) hold locks for more than 30 seconds. `--resume`
never deletes anything.

`--size` is the target for the whole schema on disk, indexes included. The
script turns it into row counts, everything scaling with the number of users.
`--dry-run` prints the plan; at 500 GB it's 2.7 billion rows:

```
users                  40,839,575      20.0 GB
orders                245,037,454      89.0 GB
order_items           612,593,635      66.2 GB
payments              264,640,450      65.3 GB
deliveries            227,884,832      73.4 GB
page_views            612,593,625     104.4 GB  no index, no primary key
courier_pings         408,394,500      35.4 GB  no index, no primary key
audit_events          245,037,454      29.9 GB  no index, no primary key
...
total               2,734,807,314     500.0 GB
```

What it does, in four phases (`--phase` runs one):

1. **schema**: clears the database (above), creates `hstore` and `postgis`
   where the platform puts them, adds the custom SRIDs, then the tables, and
   stores the plan in `loadtest_meta`. `--resume` skips this phase.
2. **load**: `--workers` processes (default: one per CPU) generate rows and
   stream them with `COPY`. Work is split into chunks of about 100,000 rows;
   each chunk commits in one transaction together with its row in
   `loadtest_seed_progress`.
3. **index**: primary keys, then 51 indexes, then foreign keys (added
   `NOT VALID`, then validated), then the views, each stage in parallel.
   `--maintenance-work-mem` (default 1GB) and
   `--parallel-maintenance-workers` (default 2) apply.
4. **finalize**: moves identity sequences past the seeded ids, runs `ANALYZE`,
   refreshes the materialized view, and records the seeded id ranges and real
   table sizes in `loadtest_meta`. It prints real against expected sizes.

**Interrupt it whenever you like.** `seed.py --resume` picks up at the first
unfinished chunk. The plan comes from the database, so `--size` isn't needed;
`--resume` with different settings is refused. Running the original command
again, without `--resume`, clears the database and starts over.

**Deterministic.** A row depends only on `--seed`, the plan, and which chunk it
is in, and every cross-table reference is computed rather than looked up. Two
seeds with the same settings are identical row for row, however many
processes loaded them and however often they were interrupted. The tests
check this.

**More machines.** One machine with many cores is usually enough: past a
point the database, not the generator, sets the pace. If the generator is
the limit, start the seed on one machine and join it from others, at any time
after it has started:

```bash
seed.py --url "$URL" --size 500GB --workers 16    # first machine: clears, then seeds
seed.py --url "$URL" --resume --workers 16        # every other machine: joins
```

They coordinate through the database with advisory locks. Clearing, schema
creation and storing the plan happen under one lock, so a joining process
never sees a half-built schema. Each process claims a chunk for the length of
its transaction and skips chunks other processes hold, so nothing is loaded
twice and nobody waits. Every process keeps going until the last chunk is in.
A chunk a dead process was loading rolls back and is picked up by the others.
Then one process builds the indexes and finalizes, and the rest stop. Running
the first command on a second machine by mistake is refused, since it would
clear the load in progress.

**Shape.** `--shape NAME=VALUE` changes ratios, e.g. `orders_per_user=10`,
`page_views_per_user=40` (bigger no-index tables, a heavier key backfill for
pg-migrate), or `users_per_merchant=100`. `--dry-run` shows the effect.

### How long, and how big

- **Accuracy.** Bytes per row (heap, TOAST and indexes) are measured, in
  `BYTES_PER_ROW` in `pgload/gen.py`. A 3 GB target produced 3.0 GB; 600 MB
  produced 614 MB.
- **Speed.** One worker generates 20 to 50 MB/s of `COPY` data. On a 4-core
  machine running Postgres locally, 3 GB took 52 s to load and 22 s to index
  with 2 workers. At 500 GB the database is the limit: plan on hours for the
  load and more for the indexes and foreign keys, and run the generator in the
  same region as the database, on a machine with many cores.
- **Heroku storage.** Pick a plan with headroom: the indexes are included in
  `--size`, but WAL during the load, and later pg-migrate's replication-key
  backfill on the three no-index tables (about a fifth of each table; see the
  runbook's Replication keys), are not. 500 GB needs a plan with 768 GB or
  more.

## The web app

The app plays the part of your production app. It connects to **both**
databases at once, from the two URLs you give it, and sends all of its load to
one of them: the **active** database. Heroku is active when it starts. You
move the load to Render with a button in the app (see
[Switching to Render](#switching-to-render)). Whichever database is active,
the app keeps reading Postgres stats from both and runs its index checks on
both, so you can watch them side by side.

| | Active database | The other database |
|---|---|---|
| Load traffic (the rate dial) | All of it | None |
| Postgres stats, index checks | Yes | Yes |

The active database is the app's own setting, kept in its memory. Changing it
changes nothing on Heroku, on Render or in pg-migrate.

### Run it

**On Render**, as its own service next to pg-migrate:

1. In the Render Dashboard, click **New > Blueprint**, pick this repo, and set
   **Blueprint Path** to `loadtest/render.yaml`. This Blueprint is separate
   from the one at the repo root. It creates a web service, `pg-loadtest`,
   and a small database, `pg-loadtest-history`, where the app keeps its
   timeline ([Timeline and history](#timeline-and-history)). Both are in
   Virginia: change `region` in `loadtest/render.yaml` to match your
   databases.
2. Render asks for three values:
   - `AUTH_ISSUER`: the issuer of your sign-in tokens, as for pg-migrate. The
     root README's Access section lists the other `AUTH_*` settings.
   - `HEROKU_DATABASE_URL`: the output of
     `heroku config:get DATABASE_URL -a <app>`.
   - `RENDER_DATABASE_URL`: the same URL, with the same user, as the
     migration's **Render database URL** in pg-migrate. Use the internal URL
     if the app is in the database's region. Until cutover this user can only
     read, just as your production app's user would.
3. Open the service's URL and sign in. The app opens with Heroku active and
   the rate at 0, so nothing runs until you set a rate.

The app checks every request's sign-in token with pg-migrate's own
`app/pgmigrate/auth.py`.

**Locally**, with sign-in turned off:

```bash
pip install -r loadtest/requirements.txt
PGM_DEV=1 HEROKU_DATABASE_URL=... RENDER_DATABASE_URL=... \
  uvicorn --factory pgload.web:app_from_env --app-dir loadtest --port 8000
```

Then open http://127.0.0.1:8000. `PGM_DEV=1` turns authentication off and
is ignored on Render.

### Settings

All are environment variables, read once when the app starts.

| Setting | Default | What it does |
|---|---|---|
| `HEROKU_DATABASE_URL` | | The Heroku database (the migration's source) |
| `RENDER_DATABASE_URL` | | The Render database (the migration's target). Use the user in pg-migrate's Render database URL |
| `LOADTEST_TARGET` | `heroku` | `heroku` or `render`: which database is active when the app **starts**. See below |
| `LOADTEST_MAX_RPS` | `2000` | Top of the rate dial |
| `LOADTEST_CONCURRENCY` | `32` (`48` in the Blueprint) | Requests in flight, and load pool size, per database. Needs about rate × latency. Capped under the database user's connection limit: see [Connections](#connections) |
| `LOADTEST_CONN_HEADROOM` | `10` | Connections the load pool leaves free under the user's limit, for pg-migrate, Bucardo and anything else that logs in as the same user |
| `LOADTEST_STATEMENT_TIMEOUT_MS` | `5000` | `statement_timeout` for load queries |
| `LOADTEST_STATS_INTERVAL` | `5` | Seconds between Postgres readouts |
| `LOADTEST_SCHEMA` | `public` | Where the load-test tables are |
| `LOADTEST_HISTORY_URL` | | A database of its own where the app keeps its timeline. Set by the Blueprint. Without it, a restart loses the timeline. Never Heroku's or Render's database |
| `LOADTEST_HISTORY_DAYS` | `30` | Days of timeline kept. `0` keeps everything |
| `AUTH_ISSUER` | | Required, unless `PGM_DEV=1` locally |
| `PGM_DEV` | | `1` turns sign-in off. Ignored on Render |

You can leave out one of the two database URLs. Its **Traffic to** button is
then greyed out, and the app uses the other one.

**`LOADTEST_TARGET` only picks the starting database.** The app reads it once,
at startup. After that, the buttons in the app decide, and the setting is not
read again. The app keeps the rate and the active database in memory, so after
every restart or deploy it comes back with the rate at 0 and the database
`LOADTEST_TARGET` names active. The timeline survives when
`LOADTEST_HISTORY_URL` is set ([Timeline and history](#timeline-and-history)).

- For a rehearsal, leave it unset. The load starts on Heroku, where your app's
  traffic is before cutover.
- After cutover, if you keep the app running, set it to `render`. A later
  deploy then starts on Render instead of putting the load back on Heroku.
- Don't change it to switch databases during a rehearsal. A changed
  environment variable takes effect only after a deploy, and the deploy resets
  the rate to 0. Use the buttons.

If it names a database whose URL isn't set, the app starts on the other one.

### Switching to Render

Two buttons do it. They do exactly the same thing:

- **Traffic to: Heroku | Render**, in the control bar at the top of every tab.
  Click **Render**. Hover over a button to see the host it sends to.
- **Switch to Render**, in step 3 of the **Cutover** card at the top of the
  Traffic tab. It asks you to confirm.

Click **Heroku** in the control bar to switch back. You can switch either way
as often as you like.

When you switch:

- New requests go to Render at once. Requests already running finish on
  Heroku.
- Before it sends anything to a database for the first time, the app reads
  the seed's plan from that database's `loadtest_meta` table and samples a
  few hundred real ids, emails and SKUs, so nothing is sent for a moment. If
  that fails, for example because Render's tables aren't loaded yet, the app
  sends nothing, retries every 15 seconds, and writes the error to the
  service's logs.
- The charts shade the time spent on each database, and the Timeline tab
  records who switched and when.

What Render does with the traffic depends on whether pg-migrate's Cut over
has run:

| | Before Cut over | After Cut over |
|---|---|---|
| Reads | Work, with the data as far behind as replication. The report query fails: its materialized view is empty until cutover refreshes it | Work |
| Writes | Fail with `permission denied`: the app's user can only read | Work |

This is the usual setup, where pg-migrate logs in to Render as its own
superuser and gives your app's user read-only access until Cut over. If your
Render user can disable triggers itself, it owns the tables from the start and
its writes work before Cut over too (docs/runbook.md, "Reading Render before
cutover"). Don't send writes to Render before Cut over in that case.

**The button is not the cutover.** In a real migration, the runbook's cutover
window (docs/runbook.md, section 4) has two parts: **Cut over** in pg-migrate
moves the data and hands ownership to your app's user, then step 5, "Point
the app at Render", changes your app's `DATABASE_URL` and restarts it. The
button is step 5 for the load-test app. It already has both URLs, so the
switch takes one click and no restart.

### Traffic

The control bar at the top of every tab picks the active database (**Traffic
to**), sets the rate (slider, box or presets), pauses writes (**Writes**) and
pauses all traffic. The load is open-loop: requests start at the set rate
whether or not earlier ones finished, as real traffic does. When the
concurrency limit is reached, requests are counted as **shed** rather than
queued, so the achieved rate drops below the target and you see it. One
process sustains about 2,000 req/s.

The app must run as one process: the rate, the pauses and the connection
pools are held in memory. The Blueprint's start command passes `--workers 1`
to uvicorn. Without it, uvicorn starts `WEB_CONCURRENCY` worker processes,
and Render sets that from the plan's CPUs. On a 2-CPU plan, two engines each
sent the full rate, each kept its own pool under the database user's
connection limit, and each button reached only the worker that took the
request. The Timeline, which adds up every process, showed twice the rate
the control bar showed. If you change the start command, keep `--workers 1`.

The mix has 51 queries, each with a weight you can change live:

- **Primary key** and **btree** lookups: unique, expression (`lower`,
  `upper`), partial, composite, `INCLUDE`, BRIN, GIN on arrays.
- **Collation-sensitive text**: name browsing in collation order and in
  `COLLATE "C"`, title prefix search through `text_pattern_ops`, cities,
  postal codes, categories.
- **hstore** (`@>`, `?`) and **PostGIS** (KNN `<->`, `ST_DWithin`,
  `ST_Intersects`, `ST_Contains`).
- **Joins**: a 10-table order page, merchant and courier reports, a
  KNN-then-inventory search, a self-join recommender, and a report over the
  view and the materialized view.
- **Full scans** of the no-index tables, off by default: they slow down as the
  tables grow.
- **Writes**: placing an order (five inserts and an update in one
  transaction), advancing orders with `FOR UPDATE SKIP LOCKED` and an upsert,
  stock updates, cart upserts and deletes, GPS pings and page views into the
  no-index tables, sign-ups, reviews and `hstore` updates.

Each query shows its rate, p50/p95/p99 and its last error. Charts show
throughput and latency with the active database shaded and your actions
marked.

### Connections

Heroku limits connections per database user, and your app, pg-migrate and
Bucardo can all log in as that same user. When the load test takes every
connection it is allowed, Bucardo's next login fails with `too many
connections for role`, and pg-migrate's **Start sync** fails with it. So the
app keeps its load pool under the limit:

- On each database, the app reads the user's limit: the role's `CONNECTION
  LIMIT` if it has one, or else the server's `max_connections` less the slots
  reserved for superusers.
- The load pool's size is `LOADTEST_CONCURRENCY`, or the limit less 3 (the
  app's Postgres readouts) less `LOADTEST_CONN_HEADROOM`, whichever is
  smaller. On a role limited to 20, with the default headroom of 10, that is 7.
- Requests beyond what the pool can hold are shed, not queued, so a capped
  pool shows as shed requests and a lower achieved rate. The Shed tile then
  says `(capped)`.
- Idle connections close after 10 seconds, so lowering the rate gives them
  back quickly.
- The Postgres tab shows each database's limit and the pool size under
  **Load pool**, and the app's log says when it caps the pool.

If the cap is too low for your rate, ask Heroku about a higher limit, or
lower `LOADTEST_CONN_HEADROOM` if nothing else logs in as the same user.

### Postgres

Both databases side by side, every few seconds, on a separate small pool:
collation and its version, size, whether the app user can write, connections
by state, commits and rollbacks per second, cache hit ratio, rows read and
written, lock waits, the oldest open transaction, Bucardo's queued changes,
newest ids on each side (how far Render is behind), per-table index and
sequential scans, the busiest and never-used indexes, and the top statements
from `pg_stat_statements` where it's installed.

### Timeline and history

The Timeline tab shows the whole test after the fact, so you can find when
something happened and how performance changed around it.

**What's kept.** With `LOADTEST_HISTORY_URL` set, the app writes the
following to the schema `loadtest_history` in that database every 2 seconds:

- Every event: switches, rate changes, write pauses and resumes, notes and
  cutover marks, app starts and stops, and Postgres readouts failing and
  recovering.
- For each second with traffic: requests started, completed, failed and shed,
  the target rate, and latencies.
- For each query, database and minute: completed, failed, rows, latencies,
  and errors by SQLSTATE with the last message.
- Each database's Postgres readouts, every `LOADTEST_STATS_INTERVAL` seconds.

Latencies are kept as histograms, so percentiles over any range are correct
to within about 5%.

**Restarts and deploys.** When the app starts, it loads the last 15 minutes
of charts, the latest 500 events and the write-pause history back from the
database. The timeline shows `app stopping` and `app started` where the
restart happened. The rate still starts at 0, and `LOADTEST_TARGET` still
picks the active database. If the history database is unreachable, the app
runs anyway: rows wait in memory (up to 20,000 of each kind) and go out when
it's back, and the Timeline tab says how many are waiting.

**The Timeline tab:**

- **Range**: 15 minutes, 1 hour, 6 hours, 24 hours, or all. The presets
  refresh every 10 seconds. You can also type a start and end time, or drag
  across any chart to zoom in. **Zoom out** doubles the range.
- **Charts**: throughput, latency (p50, p95, p99), commits per second,
  connections (all, and this app's), sessions waiting on locks, and
  replication (the newest order id on Heroku minus the newest on Render).
  Events are marked on every chart, and the throughput and latency charts
  shade the active database.
- **Events**: filter by kind or search the text. Click an event to see the
  10 minutes around it.
- **Write pauses**: each pause, how long it lasted, and which database writes
  resumed on.
- **Queries**: each query's rate, p50, p95, p99 and errors on each database
  in the range, and the ratio of Render's p95 to Heroku's. Click a query to
  chart its latency on both.
- **Errors**: by query, database and SQLSTATE, with the last message.
- **Downloads**: the range as JSON, the series as CSV, and the events as
  CSV.

Without `LOADTEST_HISTORY_URL`, the tab lists only the latest 500 events and
the write pauses, from memory, and a restart clears them. The Traffic tab's
charts still cover the last 15 minutes.

**Size.** About 100 MB a day while traffic runs, indexes included; nothing
while the app is idle. The Blueprint gives the database 5 GB, enough for
the default 30 days. Rows older than `LOADTEST_HISTORY_DAYS` are deleted
every hour. Two copies of the app running at once, as during a deploy, each
write their own rows, and the charts add them up.

### Indexes and collation

**Run checks** proves the indexes return correct results on both sides of a
collation change, in seconds and without full scans, so it works at 500 GB.
For every btree index with a text key:

- **On each database**, it reads windows of the index in index order with
  sorting disabled, and has that server sort the same rows itself. A healthy
  index agrees with its own server's collation. One built under other
  collation rules, which is what a glibc upgrade does to existing indexes,
  doesn't, and fails here. A loose index scan also lists the first distinct
  values in index order. Rows sampled by primary key are then found again
  through the index, and `EXPLAIN` confirms the index is what's used.
- **Across databases**, the same equality lookups must return the same rows.
  Ordered results through default-collation indexes may differ when the
  collations differ: that's expected, and the report shows both orders side by
  side (en_US.UTF-8 puts `Bücher` between `books` and `cafe`; C.UTF-8 puts it
  first). Through `COLLATE "C"` and `text_pattern_ops` they must match.

It also shows the same words sorted by each server, `lower()`/`upper()` on
tricky text (they feed the expression indexes), collation-sensitive SQL
(ranges and `min`/`max` may differ; `GROUP BY`, `DISTINCT`, case mapping and
byte-order comparisons must not), data parity (every column hashed in random
id windows), and an index inventory like the one pg-migrate's cutover checks.

Lookups only use ids the seed created, in columns the load test never
changes, so live writes and replication lag don't cause false mismatches.
Data parity covers every column, so it can differ while writes flow; run it
with writes paused. Every probe is read-only, with a 2-second lock timeout, so
it can't hold up pg-migrate. The tests prove the check catches a bad index:
they build one under en_US.UTF-8, tell the catalog it's in C order, and expect
exactly that index to fail.

## A cutover rehearsal

You work in two browser tabs: pg-migrate, which moves the data, and this app,
which plays your production app's traffic.

1. **Seed Heroku**: `seed.py --url "$HEROKU_DATABASE_URL" --size ...`. It
   clears the database first, so the same command resets Heroku for the next
   rehearsal, including Bucardo's leftovers and pg-migrate's replication keys.
2. **Start traffic on Heroku.** Deploy the app ([Run it](#run-it)). It
   opens with **Traffic to** on Heroku. Set a rate, leave **Writes** on, and
   leave it running throughout.
3. **Prepare Render with pg-migrate** (docs/runbook.md). Note each step on the
   timeline with the **Add to timeline** box in the Cutover card.
   - Preflight blocks `page_views`, `courier_pings` and `audit_events`; the
     Replication keys step gives them a key while traffic keeps writing to them.
   - Preflight warns that Render lacks the custom SRIDs 910001 and 910002, and
     shows SQL that adds them. Run it on Render (if Render answers
     `permission denied`, ask Render support to run it), then run preflight
     again: the warning is gone.
   - Load schema, Start sync, Build indexes. On the Postgres tab, Bucardo's
     queue and the newest-ids table show replication keeping up.
   - Run the index checks (**Run checks** on the Indexes & collation tab) any
     time: Render is readable before cutover. Indexes Build indexes hasn't made
     yet show as incomplete, never as failures.
   - Optional: click **Render** under **Traffic to** to see what your app
     would see if it switched too early: reads work, writes fail with
     `permission denied`, and the report query fails. Click **Heroku** to
     switch back before you go on.
4. **Cut over.** The **Cutover** card at the top of the Traffic tab has the
   runbook's cutover window as four steps, left to right:
   1. **Pause writes.** Click **Pause writes** in step 1. This is the load
      test's `heroku maintenance:on`: write queries leave the mix and reads
      keep going to Heroku. The
      **Write downtime** clock starts. pg-migrate's Cut over dialog asks you
      to confirm that maintenance mode is on and that everything that writes
      is scaled to zero. For the load test, this pause covers both.
   2. **Run Cut over in pg-migrate**, on the migration's page there. Click
      **Mark started** here when you start it and **Mark finished** when it
      succeeds. They only put markers on the timeline: the app can't see
      pg-migrate. If Cut over reports a `MISMATCH`, stop and follow the
      runbook. Don't switch.
   3. **Switch to Render.** Click **Switch to Render** in step 3 and confirm.
      Reads now go to Render. This is the runbook's "Point the app at
      Render".
   4. **Resume writes.** Click **Resume writes** in step 4. Writes now go to
      Render and succeed, because Cut over made the app's user the tables'
      owner. The card shows how long writes were paused.
5. **Validate.** Run the index checks right after the switch, with writes
   paused if you want data parity to match everywhere. Then watch Render
   carry the load: errors, latency, and sequential scans on big tables.
6. **Optional: keep the app running.** Set `LOADTEST_TARGET=render` so a
   later deploy starts on Render ([Settings](#settings)).

## Layout

| Path | What |
|---|---|
| `sql/tables.sql`, `sql/indexes.sql` | The schema, before and after the load |
| `seed.py` | Generator command line |
| `pgload/fuzz.py` | Hashes, awkward text, hstore/array/EWKT builders, all pre-escaped for `COPY` |
| `pgload/gen.py` | The plan (size to row counts) and the row generators |
| `pgload/seeding.py` | Schema, parallel load, indexes, finalize |
| `pgload/web.py`, `engine.py`, `queries.py`, `targets.py` | The app, the load engine, the query mix, connection pools and parameters |
| `pgload/pgstats.py`, `pgload/validate.py` | Postgres readouts; index and collation checks |
| `pgload/history.py`, `pgload/hist.py` | The timeline kept in Postgres and read back; latency histograms |
| `render.yaml` | Blueprint for the app and its history database |

## Tests

```bash
cd loadtest && pip install -r requirements-dev.txt
python -m pytest -q
```

This runs the unit and web tests. The database tests are skipped unless
`LOADTEST_TEST_URL` is set.

**`LOADTEST_TEST_URL` is for the tests only.** The web app and `seed.py`
never read it, and it has nothing to do with `HEROKU_DATABASE_URL` or
`RENDER_DATABASE_URL`. It is a superuser URL to a throwaway Postgres server
where the tests make their own databases, standing in for Heroku (en_US.UTF-8)
and Render (C.UTF-8). **Never point it at a real database.** The tests drop
and recreate the databases `lt_source`, `lt_target`, `lt_many`, `lt_one`,
`lt_clear`, `lt_busy`, `lt_history` and `lt_history_late`, and the role
`lt_capped`, on that server.

The server needs PostGIS and the en_US.UTF-8 and C.UTF-8 locales. The
`postgis/postgis` image has all three, and CI uses it:

```bash
docker run -d --name loadtest-pg -e POSTGRES_PASSWORD=pw -p 5432:5432 postgis/postgis:17-3.5
```

```bash
LOADTEST_TEST_URL=postgresql://postgres:pw@127.0.0.1:5432/postgres python -m pytest -q
```

With it, the tests also seed two databases with different collations, check
they hold the same rows, check that `--resume` changes nothing and that a
fresh run clears leftovers (including a fake Bucardo setup) but keeps the
extensions, join one seed with two `--resume` processes and compare the
result with a single run, run every query on both, and run the validator:
with one side drifted the way live writes drift it, and with a corrupted
index it must catch. They also check that the load pool stays under a role's
connection limit, that the timeline survives a restart, and that rows wait
while the history database is down and arrive once it's up. CI runs them all.
