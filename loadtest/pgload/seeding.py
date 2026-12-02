"""Create the schema, bulk-load fuzzed rows, then build keys and indexes.

Used by loadtest/seed.py; see its --help. Phases:

  schema    clear the schema (everything but extensions) and pg-migrate's
            bucardo schema, then extensions, custom SRIDs in PostGIS's
            spatial_ref_sys, tables (sql/tables.sql), and the plan in
            loadtest_meta
  load      every chunk not yet in loadtest_seed_progress, in parallel
  index     sql/indexes.sql, stage by stage, statements in parallel
  finalize  identity sequences, ANALYZE, materialized view, seeded id ranges

A run without --resume starts with the schema phase, so it always starts
from an empty database. --resume skips it and continues the seed already
there. Each chunk loads in one transaction that also records it in
loadtest_seed_progress, so a chunk is either fully in or not at all, and
--resume after an interruption carries on where the load stopped.

Several seed.py processes, on as many machines as you like, can work on one
database at once: start one normally and the rest with --resume. Advisory
locks coordinate them:
  * clearing, schema creation and plan storage happen under one lock, and
    clearing refuses while another seed.py is connected;
  * a chunk is claimed with pg_try_advisory_xact_lock, so a process skips
    chunks another one is loading instead of waiting, and a chunk whose
    process died is free again and gets loaded on a later pass;
  * every process keeps going until the last chunk is in, then one of them
    builds the indexes and finalizes while the others stop.
"""

from __future__ import annotations

import json
import multiprocessing as mp
import os
import random
import re
import sys
import threading
import time
from concurrent.futures import ThreadPoolExecutor, as_completed
from pathlib import Path

import psycopg
from psycopg import sql

from .gen import COLUMNS, IDENTITY_TABLES, NO_INDEX_TABLES, TASK_TABLES, TASKS, Plan, generate

SQL_DIR = Path(__file__).resolve().parent.parent / "sql"
EXTENSIONS = ("hstore", "postgis")
COPY_BLOCK = 4000  # rows per write to the COPY stream


def log(msg: str) -> None:
    print(time.strftime("%H:%M:%S"), msg, flush=True)


def human(n: float) -> str:
    for unit in ("B", "KB", "MB", "GB", "TB"):
        if abs(n) < 1024 or unit == "TB":
            return f"{n:.1f} {unit}" if unit != "B" else f"{int(n)} B"
        n /= 1024
    return str(n)


def parse_size(s: str) -> int:
    m = re.fullmatch(r"\s*([0-9]*\.?[0-9]+)\s*([KMGT]?)(I?B?)\s*", s.upper())
    if not m:
        raise ValueError(f"not a size: {s!r} (try 500GB, 20G, 750MB)")
    return int(float(m.group(1)) * 1024 ** "BKMGT".index(m.group(2) or "B"))


def duration(sec: float) -> str:
    sec = int(sec)
    h, r = divmod(sec, 3600)
    m, s = divmod(r, 60)
    return f"{h}h{m:02d}m" if h else f"{m}m{s:02d}s"


# ------------------------------------------------------------ connections
def ext_schemas(conn: psycopg.Connection) -> list[str]:
    rows = conn.execute(
        "SELECT DISTINCT n.nspname FROM pg_extension e JOIN pg_namespace n ON n.oid = e.extnamespace "
        "WHERE e.extname = ANY(%s) ORDER BY 1", [list(EXTENSIONS)]).fetchall()
    return [r[0] for r in rows]


def set_search_path(conn: psycopg.Connection, schema: str) -> None:
    path = [schema] + [s for s in ext_schemas(conn) if s != schema]
    if "public" not in path:
        path.append("public")
    conn.execute(sql.SQL("SET search_path TO {}").format(sql.SQL(", ").join(map(sql.Identifier, path))))


def connect(url: str, schema: str, *, autocommit: bool = True, app: str = "pgload-seed") -> psycopg.Connection:
    conn = psycopg.connect(url, autocommit=autocommit, application_name=app)
    set_search_path(conn, schema)
    return conn


def get_meta(conn: psycopg.Connection, key: str):
    if not conn.execute("SELECT to_regclass('loadtest_meta')").fetchone()[0]:
        return None
    row = conn.execute("SELECT value FROM loadtest_meta WHERE key = %s", [key]).fetchone()
    return row[0] if row else None


def put_meta(conn: psycopg.Connection, key: str, value) -> None:
    conn.execute("INSERT INTO loadtest_meta (key, value) VALUES (%s, %s) "
                 "ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value, updated_at = now()",
                 [key, json.dumps(value)])


# ----------------------------------------------------------------- schema
def schema_lock(conn: psycopg.Connection, schema: str) -> None:
    """Serialize schema creation, plan storage and resets across seed.py
    processes; held until the connection closes."""
    conn.execute("SELECT pg_advisory_lock(hashtext(%s))", [lock_key(schema, "schema")])


# Objects in a schema that can be dropped, skipping anything an extension
# owns (on Render, postgis and hstore usually live in public). Ordered so
# dependents go first; CASCADE takes care of the rest.
CLEARABLE = """
SELECT kind, name, ident, bytes FROM (
  SELECT CASE c.relkind WHEN 'm' THEN 'MATERIALIZED VIEW' WHEN 'v' THEN 'VIEW' WHEN 'f' THEN 'FOREIGN TABLE'
              WHEN 'S' THEN 'SEQUENCE' ELSE 'TABLE' END AS kind,
         c.relname AS name, format('%%I.%%I', n.nspname, c.relname) AS ident,
         CASE WHEN c.relkind IN ('r', 'p', 'm') THEN pg_total_relation_size(c.oid) ELSE 0 END AS bytes,
         CASE c.relkind WHEN 'm' THEN 1 WHEN 'v' THEN 2 WHEN 'f' THEN 3 WHEN 'S' THEN 5 ELSE 4 END AS ord
  FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE n.nspname = %(schema)s AND c.relkind IN ('r', 'p', 'v', 'm', 'f', 'S') AND NOT c.relispartition
    AND NOT EXISTS (SELECT 1 FROM pg_depend d WHERE d.classid = 'pg_class'::regclass AND d.objid = c.oid
                    AND d.deptype IN ('e', 'i', 'a'))
  UNION ALL
  SELECT 'ROUTINE', p.proname, format('%%I.%%I(%%s)', n.nspname, p.proname, pg_get_function_identity_arguments(p.oid)),
         0, 6
  FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = %(schema)s
    AND NOT EXISTS (SELECT 1 FROM pg_depend d WHERE d.classid = 'pg_proc'::regclass AND d.objid = p.oid
                    AND d.deptype IN ('e', 'i'))
  UNION ALL
  SELECT CASE t.typtype WHEN 'd' THEN 'DOMAIN' ELSE 'TYPE' END, t.typname,
         format('%%I.%%I', n.nspname, t.typname), 0, 7
  FROM pg_type t JOIN pg_namespace n ON n.oid = t.typnamespace
  WHERE n.nspname = %(schema)s AND t.typtype IN ('d', 'e', 'r', 'c')
    AND (t.typtype <> 'c' OR (SELECT relkind FROM pg_class WHERE oid = t.typrelid) = 'c')
    AND NOT EXISTS (SELECT 1 FROM pg_depend d WHERE d.classid = 'pg_type'::regclass AND d.objid = t.oid
                    AND d.deptype IN ('e', 'i'))
) o ORDER BY ord, name"""


def schema_lock(conn: psycopg.Connection, schema: str) -> None:
    """Serialize clearing, schema creation and plan storage across seed.py
    processes; held until the connection closes."""
    conn.execute("SELECT pg_advisory_lock(hashtext(%s))", [lock_key(schema, "schema")])


def clear_database(conn: psycopg.Connection, schema: str) -> None:
    """Drop everything in `schema` except what extensions own, and pg-migrate's
    bucardo schema (its triggers go with it). One transaction: all or nothing."""
    others = conn.execute("SELECT count(*) FROM pg_stat_activity WHERE datname = current_database() "
                          "AND application_name = 'pgload-seed' AND pid <> pg_backend_pid()").fetchone()[0]
    if others:
        raise SystemExit(
            "Refusing to clear the database: another seed.py is connected to it, and clearing would delete its "
            "work. To join that load from this machine, run seed.py --resume. To start over, stop it first.")
    if not conn.execute("SELECT to_regnamespace(%s)", [schema]).fetchone()[0]:
        return
    objs = conn.execute(CLEARABLE, {"schema": schema}).fetchall()
    has_bucardo = bool(conn.execute("SELECT to_regnamespace('bucardo')").fetchone()[0])
    if not objs and not has_bucardo:
        log(f"clear: schema {schema} is already empty")
        return
    counts: dict[str, int] = {}
    for kind, *_ in objs:
        counts[kind] = counts.get(kind, 0) + 1
    log(f"clear: dropping {', '.join(f'{n} {k.lower()}' + ('s' if n > 1 else '') for k, n in counts.items())} "
        f"in schema {schema} ({human(sum(o[3] for o in objs))})" + ("; and schema bucardo" if has_bucardo else ""))
    try:
        with conn.transaction():
            # Wait for other sessions' locks (the load-test app, Bucardo) a bounded time.
            conn.execute("SET LOCAL lock_timeout = '30s'")
            if has_bucardo:
                conn.execute("DROP SCHEMA bucardo CASCADE")
            for kind, _name, ident, _bytes in objs:
                # CASCADE may already have dropped it via an earlier object.
                if kind == "ROUTINE":
                    conn.execute(sql.SQL("DROP ROUTINE IF EXISTS {} CASCADE").format(sql.SQL(ident)))
                else:
                    conn.execute(sql.SQL("DROP {} IF EXISTS {} CASCADE").format(sql.SQL(kind), sql.SQL(ident)))
    except psycopg.errors.LockNotAvailable:
        raise SystemExit("clear: gave up after waiting 30 s for locks. Another session (the load-test app, Bucardo, "
                         "or an open transaction) is using these tables; stop it, or pause its traffic, and rerun. "
                         "Nothing was dropped.") from None
    except psycopg.errors.InsufficientPrivilege as e:
        raise SystemExit(f"clear: {e.diag.message_primary}. The database user must own everything in schema "
                         f"{schema} (and bucardo). Nothing was dropped.") from None
    log(f"clear: schema {schema} is empty")


def _local_grid(srid: int, city: str, lat: float, lon: float) -> tuple:
    """A spatial_ref_sys row for a metric grid centred on a city."""
    return (srid, "pgload", srid,
            f'PROJCS["pgload {city} local grid",GEOGCS["WGS 84",DATUM["WGS_1984",SPHEROID["WGS 84",6378137,'
            f'298.257223563]],PRIMEM["Greenwich",0],UNIT["degree",0.0174532925199433]],'
            f'PROJECTION["Transverse_Mercator"],PARAMETER["latitude_of_origin",{lat}],'
            f'PARAMETER["central_meridian",{lon}],PARAMETER["scale_factor",1],PARAMETER["false_easting",0],'
            f'PARAMETER["false_northing",0],UNIT["metre",1]]',
            f"+proj=tmerc +lat_0={lat} +lon_0={lon} +k=1 +x_0=0 +y_0=0 +datum=WGS84 +units=m +no_defs")


# Coordinate systems PostGIS doesn't ship, as an app might add for its own
# maps: (srid, auth_name, auth_srid, srtext, proj4text).
CUSTOM_SRIDS = [_local_grid(910001, "São Paulo", -23.55, -46.633), _local_grid(910002, "Zürich", 47.376, 8.541)]


def add_custom_srids(conn: psycopg.Connection) -> None:
    """Add CUSTOM_SRIDS to PostGIS's spatial_ref_sys. pg-migrate doesn't copy
    that table, which PostGIS owns, so its preflight warns that Render lacks
    them and shows the SQL that adds them there. They stay across seeds, like
    everything extensions own. A role that can't write the table (the
    platform's superuser may own it) seeds without them."""
    table = conn.execute("SELECT format('%I.spatial_ref_sys', n.nspname) FROM pg_extension e "
                         "JOIN pg_namespace n ON n.oid = e.extnamespace WHERE e.extname = 'postgis'").fetchone()[0]
    srids = ", ".join(str(s[0]) for s in CUSTOM_SRIDS)
    try:
        with conn.transaction(), conn.cursor() as cur:
            cur.executemany(sql.SQL("INSERT INTO {} (srid, auth_name, auth_srid, srtext, proj4text) "
                                    "VALUES (%s, %s, %s, %s, %s) ON CONFLICT (srid) DO NOTHING").format(sql.SQL(table)),
                            CUSTOM_SRIDS)
    except psycopg.errors.InsufficientPrivilege as e:
        log(f"custom SRIDs {srids}: not added ({e.diag.message_primary}), so pg-migrate's preflight won't warn "
            f"about custom SRIDs")
        return
    log(f"custom SRIDs {srids} are in {table}")


def create_schema(conn: psycopg.Connection, schema: str) -> None:
    conn.execute(sql.SQL("CREATE SCHEMA IF NOT EXISTS {}").format(sql.Identifier(schema)))
    # Extensions first, under the default search_path, so they land where the
    # platform puts them (heroku_ext on Heroku) rather than in schema.
    conn.execute("RESET search_path")
    for ext in EXTENSIONS:
        conn.execute(sql.SQL("CREATE EXTENSION IF NOT EXISTS {}").format(sql.Identifier(ext)))
    add_custom_srids(conn)
    set_search_path(conn, schema)
    conn.execute((SQL_DIR / "tables.sql").read_text())
    log(f"schema ready in {schema}; hstore/postgis in {', '.join(ext_schemas(conn))}")


def prepare(url: str, schema: str, requested: Plan | None, *, fresh: bool) -> Plan:
    """Fresh: clear the database, create the schema and store the requested plan.
    Otherwise: the stored plan, to resume or join. All under the schema lock, so
    a process joining can't see a half-built schema."""
    with psycopg.connect(url, autocommit=True, application_name="pgload-seed") as conn:
        schema_lock(conn, schema)
        if fresh:
            clear_database(conn, schema)
            create_schema(conn, schema)
            put_meta(conn, "plan", requested.to_json())
            put_meta(conn, "state", {"phase": "load", "started_at": time.time()})
            return requested
        set_search_path(conn, schema)
        stored = get_meta(conn, "plan")
        if not stored:
            raise SystemExit("Nothing to resume: this database holds no load-test plan. Start a seed with --size "
                             "(without --resume) first; other machines can join it with --resume once it's running.")
        stored = Plan.from_json(stored)
        if requested and _shape(stored) != _shape(requested):
            raise SystemExit(
                "--resume with different settings from the seed in this database:\n"
                f"  stored:    {describe(stored)}\n  requested: {describe(requested)}\n"
                "Drop --size/--seed/--shape to resume it, or run without --resume to clear it and start over.")
        return stored


def _shape(p: Plan) -> dict:
    d = p.to_json()
    d.pop("chunk", None)
    d.pop("target_bytes", None)
    return d


def describe(p: Plan) -> str:
    return (f"~{human(sum(p.expected_bytes().values()))}, seed {p.seed}: {p.users:,} users, {p.merchants:,} merchants, "
            f"{p.couriers:,} couriers, {p.orders:,} orders")


def print_plan(p: Plan) -> None:
    rows, size = p.expected_rows(), p.expected_bytes()
    print(f"Plan: {describe(p)}")
    print(f"{'table':16s} {'rows':>16s} {'est. size':>12s}  note")
    for t in COLUMNS:
        note = "no index, no primary key" if t in NO_INDEX_TABLES else ""
        print(f"{t:16s} {rows[t]:16,d} {human(size[t]):>12s}  {note}")
    print(f"{'total':16s} {sum(rows.values()):16,d} {human(sum(size.values())):>12s}")
    print("chunks: " + ", ".join(f"{t} {p.chunks(t):,} x {p.chunk[t]:,}" for t in TASKS))


# ------------------------------------------------------------------- load
_worker: dict = {}


def _init_worker(url: str, schema: str, plan_json: dict) -> None:
    _worker["url"], _worker["schema"] = url, schema
    _worker["plan"] = Plan.from_json(plan_json)
    _worker["conn"] = None


def _conn() -> psycopg.Connection:
    c = _worker.get("conn")
    if c is None or c.closed:
        c = connect(_worker["url"], _worker["schema"], autocommit=False)
        c.execute("SET synchronous_commit = off")
        c.commit()
        _worker["conn"] = c
    return c


def lock_key(schema: str, what: str) -> str:
    """Text hashed into an advisory lock key, namespaced by schema."""
    return f"pgload:{schema}:{what}"


def load_chunk(task: str, chunk: int) -> tuple[str, int, int, int, str]:
    """Claim, generate and COPY one chunk. Returns (task, chunk, rows, bytes, status), where
    status is ok, busy (another process is loading it) or done (already loaded)."""
    plan = _worker["plan"]
    for attempt in range(4):
        try:
            conn = _conn()
            nrows = nbytes = 0
            with conn.cursor() as cur:
                # Claim the chunk for this transaction. If another seed.py holds it,
                # move on rather than wait; the lock goes when that chunk commits or
                # fails, so a crashed process's chunks are picked up on a later pass.
                cur.execute("SELECT pg_try_advisory_xact_lock(hashtext(%s), %s)",
                            [lock_key(_worker["schema"], task), chunk])
                if not cur.fetchone()[0]:
                    conn.rollback()
                    return task, chunk, 0, 0, "busy"
                # Committed before its lock was released, so this sees it.
                cur.execute("INSERT INTO loadtest_seed_progress (task, chunk, rows, bytes) VALUES (%s, %s, 0, 0) "
                            "ON CONFLICT DO NOTHING RETURNING 1", [task, chunk])
                if cur.fetchone() is None:
                    conn.rollback()
                    return task, chunk, 0, 0, "done"
                out = generate(plan, task, chunk)
                for table in TASK_TABLES[task]:
                    rows = out.get(table) or []
                    if not rows:
                        continue
                    cols = sql.SQL(", ").join(map(sql.Identifier, COLUMNS[table]))
                    with cur.copy(sql.SQL("COPY {} ({}) FROM STDIN").format(sql.Identifier(table), cols)) as cp:
                        for i in range(0, len(rows), COPY_BLOCK):
                            block = "\n".join(rows[i:i + COPY_BLOCK]) + "\n"
                            nbytes += len(block)
                            cp.write(block)
                    nrows += len(rows)
                cur.execute("UPDATE loadtest_seed_progress SET rows = %s, bytes = %s, done_at = now() "
                            "WHERE task = %s AND chunk = %s", [nrows, nbytes, task, chunk])
            conn.commit()
            return task, chunk, nrows, nbytes, "ok"
        except (psycopg.OperationalError, psycopg.errors.SerializationFailure) as e:
            try:
                if _worker.get("conn") is not None:
                    _worker["conn"].close()
            finally:
                _worker["conn"] = None
            if attempt == 3:
                raise RuntimeError(f"{task} chunk {chunk}: {e}") from e
            time.sleep(2 ** attempt)
    raise AssertionError("unreachable")


def _call(args):
    return load_chunk(*args)


def pending_chunks(url: str, schema: str, plan: Plan) -> list[tuple[str, int]]:
    """Every chunk not loaded yet, tasks interleaved, starting at a random point
    so processes started together don't all try the same chunks first."""
    with connect(url, schema) as conn:
        done = {(t, c) for t, c in conn.execute(
            "SELECT task, chunk FROM loadtest_seed_progress WHERE done_at IS NOT NULL").fetchall()}
    # Interleave tasks so every table grows from the start, and big tasks
    # don't leave a long single-table tail: each step takes the task with the
    # largest share of its chunks still to go.
    queues = {t: [c for c in range(plan.chunks(t)) if (t, c) not in done] for t in TASKS}
    idx = {t: 0 for t in TASKS}
    order = []
    while True:
        live = [t for t in TASKS if idx[t] < len(queues[t])]
        if not live:
            break
        best = max(live, key=lambda t: (len(queues[t]) - idx[t]) / plan.chunks(t))
        order.append((best, queues[best][idx[best]]))
        idx[best] += 1
    k = random.randrange(len(order)) if order else 0
    return order[k:] + order[:k]


def load(url: str, schema: str, plan: Plan, *, workers: int) -> None:
    """Load every chunk not loaded yet. Any number of seed.py processes, on any
    machines, can run this against the same database at once: each claims
    chunks as it goes, and all of them return when the last chunk is in."""
    todo = pending_chunks(url, schema, plan)
    total_chunks = sum(plan.chunks(t) for t in TASKS)
    if not todo:
        log("load: every chunk is already loaded")
        return
    weights = {t: sum(plan.expected_bytes()[x] for x in TASK_TABLES[t]) / plan.chunks(t) for t in TASKS}
    total_w = sum(weights[t] * plan.chunks(t) for t in TASKS)
    log(f"load: {len(todo):,} of {total_chunks:,} chunks to go, {workers} workers. "
        f"Other seed.py processes on this database share the work.")
    ctx = mp.get_context("spawn")
    mine = rows = sent = 0
    start = last = time.monotonic()

    def progress(mon: psycopg.Connection, first: list) -> None:
        by_task = dict(mon.execute("SELECT task, count(*) FROM loadtest_seed_progress "
                                   "WHERE done_at IS NOT NULL GROUP BY task").fetchall())
        done_w = sum(weights[t] * n for t, n in by_task.items() if t in weights)
        n_all = sum(by_task.values())
        if not first:
            first.append(done_w)
        el = time.monotonic() - start
        rate = (done_w - first[0]) / el if el > 0 else 0
        eta = (total_w - done_w) / rate if rate > 0 else 0
        log(f"load {done_w / total_w * 100:5.1f}%  chunks {n_all:,}/{total_chunks:,} (all processes)  "
            f"this process: {mine:,} chunks, {rows:,} rows, {human(sent)} ({human(sent / max(el, 0.001))}/s)  "
            f"elapsed {duration(el)}  eta {duration(eta)}")

    with ctx.Pool(workers, initializer=_init_worker, initargs=(url, schema, plan.to_json())) as pool, \
            connect(url, schema) as mon:
        first: list = []
        progress(mon, first)
        try:
            while todo:
                for task, chunk, nrows, nbytes, status in pool.imap_unordered(_call, todo, chunksize=1):
                    if status == "ok":
                        mine += 1
                        rows += nrows
                        sent += nbytes
                    if time.monotonic() - last >= 10:
                        last = time.monotonic()
                        progress(mon, first)
                # What's left was being loaded by other processes during this
                # pass: wait for them, and take over any whose process died.
                todo = pending_chunks(url, schema, plan)
                if todo:
                    time.sleep(2)
                    if time.monotonic() - last >= 10:
                        last = time.monotonic()
                        progress(mon, first)
        except KeyboardInterrupt:
            pool.terminate()
            raise SystemExit("\ninterrupted: finished chunks are saved; run seed.py --resume to continue "
                             "(without --resume it clears the database and starts over)")
        progress(mon, first)
    log(f"load: done in {duration(time.monotonic() - start)}; this process loaded {mine:,} of the "
        f"{total_chunks:,} chunks")


def load_complete(url: str, schema: str, plan: Plan) -> bool:
    with connect(url, schema) as conn:
        n = conn.execute("SELECT count(*) FROM loadtest_seed_progress WHERE done_at IS NOT NULL").fetchone()[0]
    return n >= sum(plan.chunks(t) for t in TASKS)


# ------------------------------------------------------------------ index
STAGE = re.compile(r"^--\s*stage:\s*(.+?)\s*$")
ADD_CONSTRAINT = re.compile(r"^ALTER TABLE\s+(\w+)\s+ADD CONSTRAINT\s+(\w+)", re.I)
VALIDATE = re.compile(r"^ALTER TABLE\s+(\w+)\s+VALIDATE CONSTRAINT\s+(\w+)", re.I)
CREATE_IF_NOT_EXISTS = re.compile(r"^CREATE\s+(?:UNIQUE\s+)?(?:INDEX|MATERIALIZED VIEW)\s+IF NOT EXISTS\s+(\w+)", re.I)


def index_stages(text: str | None = None) -> list[tuple[str, bool, list[str]]]:
    """[(stage name, serial, [statement, ...])] from sql/indexes.sql."""
    text = text if text is not None else (SQL_DIR / "indexes.sql").read_text()
    stages: list[tuple[str, bool, list[str]]] = []
    buf: list[str] = []
    for line in text.splitlines():
        m = STAGE.match(line)
        if m:
            name = m.group(1)
            serial = name.endswith("(serial)")
            stages.append((name.replace("(serial)", "").strip(), serial, []))
            continue
        if line.lstrip().startswith("--") or not line.strip():
            continue
        buf.append(line.strip())
        if line.rstrip().endswith(";"):
            if not stages:
                raise ValueError("statement before the first '-- stage:' line in indexes.sql")
            stages[-1][2].append(" ".join(buf))
            buf = []
    if buf:
        raise ValueError(f"unterminated statement in indexes.sql: {' '.join(buf)[:80]}")
    return stages


def _short(stmt: str) -> str:
    m = re.search(r"(?:INDEX(?: IF NOT EXISTS)?|CONSTRAINT|VIEW(?: IF NOT EXISTS)?)\s+(\w+)", stmt, re.I)
    return m.group(1) if m else stmt[:60]


def _needed(conn: psycopg.Connection, stmt: str) -> bool:
    m = CREATE_IF_NOT_EXISTS.match(stmt)
    if m:  # the statement would no-op; skip it so the report says so
        return not conn.execute("SELECT to_regclass(%s)", [m.group(1)]).fetchone()[0]
    m = ADD_CONSTRAINT.match(stmt)
    if m:
        return not conn.execute(
            "SELECT 1 FROM pg_constraint WHERE conname = %s AND conrelid = to_regclass(%s)",
            [m.group(2), m.group(1)]).fetchone()
    m = VALIDATE.match(stmt)
    if m:
        row = conn.execute("SELECT convalidated FROM pg_constraint WHERE conname = %s AND conrelid = to_regclass(%s)",
                           [m.group(2), m.group(1)]).fetchone()
        return bool(row) and not row[0]
    return True


def build_indexes(url: str, schema: str, *, workers: int, maintenance_work_mem: str, parallel_workers: int,
                  validate_fks: bool) -> None:
    local = threading.local()

    def conn() -> psycopg.Connection:
        c = getattr(local, "conn", None)
        if c is None or c.closed:
            c = connect(url, schema)
            c.execute("SELECT set_config('maintenance_work_mem', %s, false)", [maintenance_work_mem])
            c.execute("SELECT set_config('max_parallel_maintenance_workers', %s, false)", [str(parallel_workers)])
            c.execute("SET statement_timeout = 0")
            local.conn = c
        return c

    def run(stmt: str) -> tuple[str, float, str]:
        c = conn()
        if not _needed(c, stmt):
            return _short(stmt), 0.0, "exists"
        t0 = time.monotonic()
        c.execute(stmt)
        return _short(stmt), time.monotonic() - t0, "ok"

    t_all = time.monotonic()
    for name, serial, stmts in index_stages():
        if name.startswith("validate") and not validate_fks:
            log(f"index: skipping stage '{name}' (--no-validate-fks); the foreign keys stay NOT VALID")
            continue
        t0 = time.monotonic()
        log(f"index: stage '{name}', {len(stmts)} statements" + (" (serial)" if serial else ""))
        if serial:
            results = [run(s) for s in stmts]
        else:
            results = []
            with ThreadPoolExecutor(max_workers=workers) as ex:
                # Longest first: the big tables' statements start right away.
                futs = [ex.submit(run, s) for s in stmts]
                for f in as_completed(futs):
                    r = f.result()
                    results.append(r)
                    if r[2] == "ok" and r[1] >= 5:
                        log(f"  {r[0]} {duration(r[1])}")
        made = sum(1 for r in results if r[2] == "ok")
        log(f"index: stage '{name}' done in {duration(time.monotonic() - t0)} ({made} built, "
            f"{len(results) - made} already there)")
    log(f"index: done in {duration(time.monotonic() - t_all)}")


# --------------------------------------------------------------- finalize
def finalize(url: str, schema: str, plan: Plan, *, workers: int) -> dict:
    with connect(url, schema) as conn:
        for t in IDENTITY_TABLES:
            conn.execute(sql.SQL("SELECT setval(pg_get_serial_sequence({t}, 'id'), "
                                 "GREATEST((SELECT max(id) FROM {i}), 1))").format(
                t=sql.Literal(t), i=sql.Identifier(t)))
        log("finalize: identity sequences set past the seeded ids")
    t0 = time.monotonic()
    with ThreadPoolExecutor(max_workers=workers) as ex:
        def analyze(t):
            with connect(url, schema) as c:
                c.execute(sql.SQL("ANALYZE {}").format(sql.Identifier(t)))
        list(ex.map(analyze, COLUMNS))
    log(f"finalize: ANALYZE in {duration(time.monotonic() - t0)}")
    with connect(url, schema) as conn:
        conn.execute("REFRESH MATERIALIZED VIEW region_store_stats")
        seeded = {"max_id": {}, "rows": {}, "finished_at": time.time()}
        for t in IDENTITY_TABLES:
            seeded["max_id"][t] = conn.execute(sql.SQL("SELECT coalesce(max(id), 0) FROM {}").format(
                sql.Identifier(t))).fetchone()[0]
        for t in ("inventory", "order_items", "cart_items"):
            seeded["max_id"][t] = None
        seeded["max_id"]["order_items_order"] = seeded["max_id"]["orders"]
        sizes = {}
        for t in COLUMNS:
            row = conn.execute("SELECT pg_total_relation_size(c.oid), c.reltuples::bigint FROM pg_class c "
                               "WHERE c.oid = to_regclass(%s)", [t]).fetchone()
            sizes[t] = {"bytes": row[0], "rows_est": row[1]}
        seeded["sizes"] = sizes
        seeded["database_bytes"] = conn.execute("SELECT pg_database_size(current_database())").fetchone()[0]
        put_meta(conn, "seeded", seeded)
        put_meta(conn, "state", {"phase": "done", "finished_at": time.time()})
    return seeded


def report(plan: Plan, seeded: dict) -> None:
    exp = plan.expected_bytes()
    print(f"{'table':16s} {'rows (est.)':>16s} {'size':>12s} {'expected':>12s} {'bytes/row':>10s}")
    tot = 0
    for t, s in seeded["sizes"].items():
        tot += s["bytes"]
        per = s["bytes"] / s["rows_est"] if s["rows_est"] > 0 else 0
        print(f"{t:16s} {s['rows_est']:16,d} {human(s['bytes']):>12s} {human(exp[t]):>12s} {per:10.0f}")
    print(f"{'total':16s} {'':16s} {human(tot):>12s} {human(sum(exp.values())):>12s}")
    print(f"database size: {human(seeded['database_bytes'])} (target {human(plan.target_bytes)})")


def main_phases(args) -> None:
    url, schema = args.url, args.schema
    requested = None
    if args.size:
        shape = dict(args.shape or {})
        requested = Plan.for_size(parse_size(args.size), seed=args.seed, rows_per_chunk=args.rows_per_chunk, **shape)
    if args.dry_run:
        if not requested:
            raise SystemExit("--dry-run needs --size")
        print_plan(requested)
        return
    # A fresh run clears the database and starts over. --resume, and the
    # single later phases, continue the seed that's already there.
    fresh = not args.resume and args.phase in ("all", "schema")
    if fresh and not requested:
        raise SystemExit("Pass --size to clear the database and seed it from scratch, or --resume to continue "
                         "(or join, from another machine) the seed already in it.")
    if args.resume and args.phase == "schema":
        raise SystemExit("--phase schema always starts over; drop --resume")
    plan = prepare(url, schema, requested, fresh=fresh)
    if fresh:
        print_plan(plan)
    phases = ["load", "index", "finalize"] if args.phase == "all" else [args.phase]
    if "load" in phases:
        load(url, schema, plan, workers=args.workers)
        if not load_complete(url, schema, plan):
            raise SystemExit("load incomplete: some chunks failed; rerun with --resume to finish it")
    if "index" not in phases and "finalize" not in phases:
        return
    if not load_complete(url, schema, plan):
        raise SystemExit("the load isn't complete yet: run the load (on any number of machines) to the end first")
    # One process builds the indexes and finalizes; the session lock is held
    # until `lead` closes.
    with connect(url, schema) as lead:
        if not lead.execute("SELECT pg_try_advisory_lock(hashtext(%s))",
                            [lock_key(schema, "post-load")]).fetchone()[0]:
            if args.phase == "all":
                log("load complete; another seed.py is building the indexes, so this one is done")
                return
            raise SystemExit("another seed.py is building the indexes or finalizing right now")
        if args.phase == "all" and (get_meta(lead, "state") or {}).get("phase") == "done":
            log("indexes and finalize already done (by another seed.py, or an earlier run)")
            seeded = get_meta(lead, "seeded")
            if seeded:
                report(plan, seeded)
            return
        if "index" in phases:
            build_indexes(url, schema, workers=args.workers, maintenance_work_mem=args.maintenance_work_mem,
                          parallel_workers=args.parallel_maintenance_workers, validate_fks=args.validate_fks)
        if "finalize" in phases:
            seeded = finalize(url, schema, plan, workers=args.workers)
            report(plan, seeded)


def configure_stdout() -> None:
    try:
        sys.stdout.reconfigure(line_buffering=True)
    except AttributeError:
        pass
    os.environ.setdefault("PYTHONUNBUFFERED", "1")
