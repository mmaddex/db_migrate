# pg-loadtest: a big, awkward database and the traffic to rehearse a cutover

`seed.sql` at the repo root stays the small two-table fixture. This directory
is the complex version, for rehearsing a full pg-migrate cutover under load:

- **A schema** (`sql/`): 17 tables in a delivery-marketplace shape, foreign
  keys, 67 indexes of every common kind, `hstore` and `postgis` columns, text
  built to make collations disagree, and three tables with no index at all.
- **A generator** (`seed.py`): fills the schema with fuzzed rows in Python, to
  any size from a few MB to 500 GB and beyond. Deterministic, parallel,
  resumable, and able to run on several machines at once.
- **A web app** (`pgload/`): sends a dialable rate of simple and complex
  queries at Heroku or Render, shows live Postgres stats for both, walks you
  through the cutover, and proves the indexes on Render return correct
  results even though the collation changed.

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
   where the platform puts them, then the tables, and stores the plan in
   `loadtest_meta`. `--resume` skips this phase.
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

```bash
pip install -r loadtest/requirements.txt
PGM_DEV=1 HEROKU_DATABASE_URL=... RENDER_DATABASE_URL=... \
  uvicorn --factory pgload.web:app_from_env --app-dir loadtest --port 8000
```

On Render, create a Blueprint from this repo with **Blueprint Path**
`loadtest/render.yaml`. It deploys one web service with Render's service
authentication, and verifies every request's token with pg-migrate's own
`app/pgmigrate/auth.py` (set `AUTH_ISSUER`; the root README's Access section
lists the rest). `PGM_DEV=1` turns authentication off for local use and is
ignored on Render.

| Setting | Default | |
|---|---|---|
| `HEROKU_DATABASE_URL`, `RENDER_DATABASE_URL` | | Either can be unset. Give Render the same user as the migration's Render database URL |
| `LOADTEST_TARGET` | `heroku` | Where traffic starts |
| `LOADTEST_MAX_RPS` | `2000` | Top of the rate dial |
| `LOADTEST_CONCURRENCY` | `32` | Requests in flight, and pool size, per database. Needs about rate × latency |
| `LOADTEST_STATEMENT_TIMEOUT_MS` | `5000` | For load queries |
| `LOADTEST_SCHEMA` | `public` | Where the tables are |

The rate and everything you change in the UI live in memory: a restart or
deploy sets the rate back to 0 and clears the timeline.

### Traffic

The control bar picks the database, sets the rate (slider, box or presets),
pauses writes and pauses all traffic. The load is open-loop: requests start at
the set rate whether or not earlier ones finished, as real traffic does. When
the concurrency limit is reached, requests are counted as **shed** rather than
queued, so the achieved rate drops below the target and you see it. One
process sustains about 2,000 req/s.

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

### Postgres

Both databases side by side, every few seconds, on a separate small pool:
collation and its version, size, whether the app user can write, connections
by state, commits and rollbacks per second, cache hit ratio, rows read and
written, lock waits, the oldest open transaction, Bucardo's queued changes,
newest ids on each side (how far Render is behind), per-table index and
sequential scans, the busiest and never-used indexes, and the top statements
from `pg_stat_statements` where it's installed.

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

1. **Seed Heroku**: `seed.py --url "$HEROKU_DATABASE_URL" --size ...`. It
   clears the database first, so the same command resets Heroku for the next
   rehearsal, including Bucardo's leftovers and pg-migrate's replication keys.
2. **Start traffic.** Deploy the app, point it at Heroku, and dial the rate,
   writes on. Leave it running throughout.
3. **Prepare Render with pg-migrate** (docs/runbook.md). Use the **Add to
   timeline** box to note each step.
   - Preflight blocks `page_views`, `courier_pings` and `audit_events`; the
     Replication keys step gives them a key while traffic keeps writing to them.
   - Load schema, Start sync, Build indexes. On the Postgres tab, Bucardo's
     queue and the newest-ids table show replication keeping up.
   - Run the index checks any time: Render is readable before cutover. Indexes
     Build indexes hasn't made yet show as incomplete, never as failures.
     Switching traffic to Render now shows what the app would see: reads work,
     writes fail with `permission denied`, and the report query fails until
     cutover refreshes its materialized view.
4. **Cut over.** The Traffic tab's Cutover card follows the runbook:
   1. **Pause writes**, the app's maintenance mode. Reads continue on Heroku.
   2. Run **Cut over** in pg-migrate; mark when it starts and finishes.
   3. **Switch to Render.**
   4. **Resume writes.** The card shows how long writes were paused.
5. **Validate.** Run the index checks right after the switch, with writes
   paused if you want data parity to match everywhere. Then watch Render
   carry the load: errors, latency, and sequential scans on big tables.

## Layout and tests

| Path | What |
|---|---|
| `sql/tables.sql`, `sql/indexes.sql` | The schema, before and after the load |
| `seed.py` | Generator command line |
| `pgload/fuzz.py` | Hashes, awkward text, hstore/array/EWKT builders, all pre-escaped for `COPY` |
| `pgload/gen.py` | The plan (size to row counts) and the row generators |
| `pgload/seeding.py` | Schema, parallel load, indexes, finalize |
| `pgload/web.py`, `engine.py`, `queries.py`, `targets.py` | The app, the load engine, the query mix, connection pools and parameters |
| `pgload/pgstats.py`, `pgload/validate.py` | Postgres readouts; index and collation checks |
| `render.yaml` | Blueprint for the app |

```bash
cd loadtest && pip install -r requirements-dev.txt
python -m pytest -q                                     # unit and web tests
LOADTEST_TEST_URL=postgresql://postgres:pw@127.0.0.1:5432/postgres python -m pytest -q
```

With `LOADTEST_TEST_URL` (a superuser on a server with PostGIS and the
en_US.UTF-8 and C.UTF-8 locales, such as the `postgis/postgis` image) the
tests also seed two databases with different collations, check they hold the
same rows, check that `--resume` changes nothing and that a fresh run clears
leftovers (including a fake Bucardo setup) but keeps the extensions, join one
seed with two `--resume` processes and compare the result with a single run,
run every query on both, and run the validator: with one side drifted the way
live writes drift it, and with a corrupted index it must catch. CI runs them
all.
