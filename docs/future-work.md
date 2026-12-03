# Future work: Start sync under live traffic, as a Render Workflow

Not built yet. This note records two ways **Start sync** failed in a load-test
rehearsal, why, and a proposal to fix both with a
[Render Workflow](https://render.com/docs/workflows).

## What happened

The load-test app (`loadtest/`) wrote to Heroku at a steady rate while
pg-migrate ran Start sync.

1. **Start sync failed with `deadlock detected`**, inside Bucardo's
   `validate_sync`, while `bucardo add sync` ran.
2. **The rerun failed with `FATAL: too many connections for role "<user>"`**
   when Bucardo logged in to Heroku.

Production apps can cause both failures too. The load test only made them
likely.

## Why

### The deadlock

`bucardo add sync` validates the sync before it saves it. Validation adds
Bucardo's triggers to every table on Heroku, in alphabetical order, in one
transaction. Each `CREATE TRIGGER` takes a `SHARE ROW EXCLUSIVE` lock and
keeps it until the transaction ends. That lock conflicts with the
`ROW EXCLUSIVE` lock that every `INSERT`, `UPDATE` and `DELETE` takes.

An app transaction that writes several tables, in any other order, can
deadlock with it. The load test's "place order" transaction writes `orders`
first, then `order_items`, `deliveries` and `audit_events`:

| | Bucardo's validation | App transaction |
|---|---|---|
| 1 | Locks `audit_events` | Writes `orders` (holds its lock) |
| 2 | Waits for `orders` | Waits for `audit_events` |

Postgres cancels one of the two transactions. When it cancels Bucardo's,
nothing is left half-done: the sync isn't saved and no trigger remains, so a
rerun starts clean. When it cancels the app's, **the app sees an error**.
While validation runs, writes to every table it has locked also wait, so on a
large schema the app can stall for the whole validation.

### The connection limit

Heroku limits connections per database user. The app, pg-migrate's steps and
Bucardo usually log in as the same user, so they share one limit. Bucardo
opens several connections to Heroku of its own while it runs. When the app's
pool holds most of the limit, Bucardo can't log in.

The load-test app made this worse: its pool could grow to 51 connections
(48 for load and 3 for Postgres readouts), and an idle pool gave back one
connection every 10 minutes. It now stays under the user's limit, leaves 10
connections free and closes idle connections after 10 seconds (see
[loadtest/README.md](../loadtest/README.md#connections)). A production app
may not do this.

## Proposal

### 1. Check connection headroom before Bucardo starts

Before `bucardo add db` and before `bucardo start`, log in to Heroku as the
user in the Heroku database URL and compare:

- **The limit**: the role's `rolconnlimit` from `pg_roles`, or, if it has none
  (`-1`), `max_connections` less `superuser_reserved_connections` and
  `reserved_connections`. A superuser has no role limit.
- **In use**: sessions of that role in `pg_stat_activity`.
- **Needed**: the connections Bucardo opens on the source while a sync runs,
  plus pg-migrate's own. Measure this in the Docker harness rather than
  guess it.

If the room left is less than what's needed, fail at once, before anything
changes, and say who holds the connections: counts by `application_name`,
`client_addr` and `state`, and how long the oldest idle session has been
idle. For example: "Heroku allows 20 connections for this user; 18 are in
use (pg-load: 15 idle; psql: 3). Bucardo needs about 5. Lower your app's pool
or wait for idle connections to close." Preflight could run the same check,
as a warning, much earlier.

### 2. Retry `bucardo add sync` on a deadlock

Retry only on SQLSTATE `40P01` (`deadlock detected`), with exponential
backoff and jitter, for example 5 tries from 2 seconds to 30 seconds. Fail at
once on anything else. Each retry is safe, because a cancelled validation
leaves nothing behind. Log each retry so the step's log shows it.

A retry fixes pg-migrate's side only. To stop app transactions from failing
too, validation would need to take its locks in a different way, for example
one table per transaction with a short `lock_timeout`. That is a change to
Bucardo itself. Until then, the runbook says to rerun Start sync, and to run
it when writes are light if the deadlock comes back.

### Why a Render Workflow

Today every step is a job: the web app starts a script inside the sandbox
(`job.sh`), follows its log, and saves progress in Postgres so a deploy can
resume it. The retry and the check could go into `start_sync.sh` as they are.
A Workflow is worth considering because it provides what the job code does by
hand, and more:

- **Retries with backoff** set per task (maximum tries, first wait, backoff
  factor), not written in shell.
- **Runs outside the web app.** A deploy or restart of pg-migrate doesn't
  touch a running task, without the app's own resume logic.
- **Each run is recorded**, with its arguments, result, retries and logs, in
  the Render Dashboard.
- **Long timeouts**: up to 24 hours per run.

A possible shape, one task per concern:

| Task | Does | Retries |
|---|---|---|
| `check_connections(migration_id)` | The headroom check above. Returns the breakdown | None: a full limit needs a person |
| `add_sync(migration_id)` | `bucardo add db`, `add all tables`, `add sync`, `add customcols` in the sandbox | On a deadlock only |
| `start_sync(migration_id)` | Runs the two above, then `bucardo start` and waits for the sync, as `start_sync.sh` does now | None |

Bucardo still runs in the sandbox: it is a long-lived process with its own
control Postgres. The tasks drive the sandbox through the Render API, as the
web app's jobs do now. They don't run Bucardo themselves.

### Things to settle first

- **Workflows are in beta**, and the SDK and API can change.
- **Blueprints can't declare a Workflow yet.** It would be created in the
  Dashboard, unlike the rest of pg-migrate (`render.yaml`).
- **A task retries on any exception.** `add_sync` must raise only for a
  deadlock, and return a failure for anything else, or a wrong password
  would be retried too.
- **Secrets.** Pass the migration's id, not its connection strings: a run's
  arguments are stored with the run. The task then needs the state
  database's URL and `APP_SECRET_KEY` to read the stored connection strings.
- **The app's view of a step.** The Activity log and Status read jobs today.
  Workflow runs would need to show there too, or the operator has two places
  to look.
