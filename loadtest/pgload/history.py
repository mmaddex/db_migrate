"""The timeline, kept in Postgres so it survives restarts, and read back for the Timeline tab.

Set LOADTEST_HISTORY_URL to a database of its own (loadtest/render.yaml
creates one). The app creates the schema loadtest_history there and, every
couple of seconds, writes:

- events: everything on the timeline: switches, rate changes, write pauses,
  notes, cutover marks, restarts, Postgres readouts failing and recovering
- seconds: requests started, completed, failed and shed, the target rate, and
  a latency histogram (hist.py), for each second with traffic
- minutes: the same per minute, so long ranges read fast
- query_minutes: per query, database and minute: completed, failed, rows, a
  latency histogram, and the errors by SQLSTATE with the last message
- pg_samples: each database's Postgres readouts (pgstats.py), every poll

Each running copy of the app writes under its own instance id, so two copies
overlapping during a deploy add up instead of overwriting each other.

Writing never holds up the load. If the database is unreachable, rows wait in
memory, up to MAX_PENDING of each kind with the oldest dropped first, and go
out once it's back. Rows older than LOADTEST_HISTORY_DAYS are deleted hourly.
"""

from __future__ import annotations

import asyncio
import datetime
import json
import logging
import math
import time
import uuid
from decimal import Decimal

import psycopg
from psycopg import sql
from psycopg.types.json import Jsonb
from psycopg_pool import AsyncConnectionPool

from . import hist
from .targets import redact

log = logging.getLogger("pgload.history")

SCHEMA = "loadtest_history"
MAX_PENDING = 20_000  # rows of each kind held while the database is unreachable
FLUSH_EVERY = 2.0
EVENTS_SHOWN = 5_000
NICE = (1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 900, 1800, 3600, 7200, 10800, 21600, 43200, 86400)

DDL = """
CREATE SCHEMA IF NOT EXISTS loadtest_history;
CREATE TABLE IF NOT EXISTS loadtest_history.events (
    instance text NOT NULL, n integer NOT NULL, t timestamptz NOT NULL, kind text NOT NULL, text text NOT NULL,
    extra jsonb NOT NULL DEFAULT '{}', PRIMARY KEY (instance, n));
CREATE INDEX IF NOT EXISTS events_t_idx ON loadtest_history.events (t);
CREATE TABLE IF NOT EXISTS loadtest_history.seconds (
    t timestamptz NOT NULL, instance text NOT NULL, target text NOT NULL, target_sum double precision NOT NULL,
    started integer NOT NULL, ok integer NOT NULL, err integer NOT NULL, shed integer NOT NULL,
    writes integer NOT NULL, lat_lo smallint, lat integer[], PRIMARY KEY (t, instance));
CREATE TABLE IF NOT EXISTS loadtest_history.minutes (
    t timestamptz NOT NULL, instance text NOT NULL, target text NOT NULL, target_sum double precision NOT NULL,
    started integer NOT NULL, ok integer NOT NULL, err integer NOT NULL, shed integer NOT NULL,
    writes integer NOT NULL, lat_lo smallint, lat integer[], PRIMARY KEY (t, instance, target));
CREATE TABLE IF NOT EXISTS loadtest_history.query_minutes (
    t timestamptz NOT NULL, instance text NOT NULL, query text NOT NULL, target text NOT NULL,
    ok integer NOT NULL, err integer NOT NULL, rows bigint NOT NULL, lat_lo smallint, lat integer[],
    errors jsonb NOT NULL DEFAULT '{}', PRIMARY KEY (t, instance, query, target));
CREATE TABLE IF NOT EXISTS loadtest_history.pg_samples (
    t timestamptz NOT NULL, target text NOT NULL, instance text NOT NULL, data jsonb NOT NULL,
    PRIMARY KEY (t, target, instance));
"""

_COUNTS = "target_sum, started, ok, err, shed, writes, lat_lo, lat"
_COUNTS_SET = ", ".join(f"{c} = EXCLUDED.{c}" for c in _COUNTS.split(", "))
INSERTS = {
    "events": "INSERT INTO loadtest_history.events (instance, n, t, kind, text, extra) "
              "VALUES (%s, %s, %s, %s, %s, %s) ON CONFLICT DO NOTHING",
    "seconds": f"INSERT INTO loadtest_history.seconds (t, instance, target, {_COUNTS}) "
               f"VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s) "
               f"ON CONFLICT (t, instance) DO UPDATE SET target = EXCLUDED.target, {_COUNTS_SET}",
    "minutes": f"INSERT INTO loadtest_history.minutes (t, instance, target, {_COUNTS}) "
               f"VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s) "
               f"ON CONFLICT (t, instance, target) DO UPDATE SET {_COUNTS_SET}",
    "query_minutes": "INSERT INTO loadtest_history.query_minutes "
                     "(t, instance, query, target, ok, err, rows, lat_lo, lat, errors) "
                     "VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s) "
                     "ON CONFLICT (t, instance, query, target) DO UPDATE SET ok = EXCLUDED.ok, err = EXCLUDED.err, "
                     "rows = EXCLUDED.rows, lat_lo = EXCLUDED.lat_lo, lat = EXCLUDED.lat, errors = EXCLUDED.errors",
    "pg_samples": "INSERT INTO loadtest_history.pg_samples (t, target, instance, data) VALUES (%s, %s, %s, %s) "
                  "ON CONFLICT (t, target, instance) DO UPDATE SET data = EXCLUDED.data",
}

# Postgres readouts kept per sample. Rates are averaged over a chart bucket;
# these are shown at their bucket maximum instead, so short spikes stay visible.
PEAK_KEYS = {"active", "idle_in_tx", "waiting_on_locks", "locks_waiting", "total", "pgload", "bucardo",
             "longest_tx_s", "bucardo_delta_rows", "size", "max_users", "max_orders", "max_payments", "max_reviews",
             "latest_order_at"}


def _ts(epoch: float) -> datetime.datetime:
    return datetime.datetime.fromtimestamp(epoch, tz=datetime.UTC)


def _num(v):
    if isinstance(v, bool) or v is None:
        return None
    if isinstance(v, (int, float, Decimal)):
        f = float(v)
        return f if math.isfinite(f) else None
    return None


def pg_sample(snap: dict) -> dict:
    """The numbers from a pgstats snapshot that the history charts."""
    r, a = snap.get("rates") or {}, snap.get("activity") or {}
    d = {k: r.get(k) for k in ("commits", "rollbacks", "cache_hit", "returned", "fetched", "inserted", "updated",
                               "deleted", "temp_bytes", "deadlocks")}
    d.update({k: a.get(k) for k in ("active", "idle", "idle_in_tx", "waiting_on_locks", "pgload", "bucardo",
                                    "total", "longest_tx_s")})
    d["locks_waiting"] = snap.get("locks_waiting")
    d["size"] = (snap.get("info") or {}).get("size")
    d["bucardo_delta_rows"] = (snap.get("bucardo") or {}).get("delta_rows")
    ids = snap.get("max_ids") or {}
    if "error" not in ids:
        for k in ("users", "orders", "payments", "reviews"):
            d[f"max_{k}"] = ids.get(k)
        d["latest_order_at"] = ids.get("latest_order_at")
    return {k: f for k, v in d.items() if (f := _num(v)) is not None}


def pick_bucket(span: float, points: int, floor: float = 1) -> int:
    """Chart bucket in seconds: a round number giving about `points` buckets, at least `floor`."""
    raw = max(floor, span / max(1, points))
    return next((b for b in NICE if b >= raw), int(math.ceil(raw / 86400)) * 86400)


def _jsonable(d: dict) -> dict:
    return json.loads(json.dumps(d, default=str))


class History:
    def __init__(self, url: str, *, retention_days: int = 30, stats_interval: float = 5.0):
        self.url = url
        self.display = redact(url)
        self.retention_days = retention_days
        self.stats_interval = stats_interval
        self.instance = uuid.uuid4().hex[:12]
        # Writes go through one connection of their own, so a failure reports its
        # real cause; reads (the Timeline tab) through a small pool.
        self._conn: psycopg.AsyncConnection | None = None
        self.pool = AsyncConnectionPool(url, min_size=0, max_size=2, open=False, timeout=10, name="history",
                                        kwargs={"autocommit": True, "connect_timeout": 10,
                                                "application_name": "pgload-history"},
                                        reconnect_timeout=30, max_idle=60)
        self.engine = None
        self.ready = False
        self.error: str | None = None
        self.last_write: float | None = None
        self.dropped = 0
        self._n = 0
        self._pending: dict[str, list] = {k: [] for k in INSERTS}
        self._minutes: dict[tuple[int, str], dict] = {}
        self._last_second = 0
        self._last_prune = 0.0
        self._task: asyncio.Task | None = None
        self._flushing = asyncio.Lock()

    # ------------------------------------------------------------ wiring
    def attach(self, engine, collector) -> None:
        self.engine = engine
        for e in engine.events:  # the startup event came before us
            self.record_event(e)
        engine.on_event = self.record_event
        collector.on_sample = self.record_sample

    def record_event(self, e: dict) -> None:
        self._n += 1
        extra = _jsonable({k: v for k, v in e.items() if k not in ("t", "kind", "text")})
        self._push("events", (self.instance, self._n, _ts(e["t"]), e["kind"], e["text"], Jsonb(extra)))

    def record_sample(self, target: str, snap: dict) -> None:
        self._push("pg_samples", (_ts(snap["at"]), target, self.instance, Jsonb(pg_sample(snap))))

    def _push(self, kind: str, row: tuple) -> None:
        rows = self._pending[kind]
        rows.append(row)
        if len(rows) > MAX_PENDING:
            over = len(rows) - MAX_PENDING
            del rows[:over]
            self.dropped += over

    def status(self) -> dict:
        return {"enabled": True, "display": self.display, "ok": self.ready and self.error is None,
                "error": self.error, "last_write": self.last_write, "dropped": self.dropped,
                "pending": sum(len(v) for v in self._pending.values()), "retention_days": self.retention_days,
                "instance": self.instance}

    # ------------------------------------------------------------ running
    async def open(self) -> None:
        await self.pool.open(wait=False)

    def start(self) -> None:
        self._task = asyncio.create_task(self._loop(), name="pgload-history")

    async def stop(self) -> None:
        if self._task:
            self._task.cancel()
            try:
                await self._task
            except asyncio.CancelledError:
                pass
        try:
            await asyncio.wait_for(self.flush(final=True), timeout=15)
        except (asyncio.TimeoutError, Exception) as e:  # noqa: BLE001 - shutting down anyway
            log.warning("history: last write before stopping failed: %s", e)
        await self._close_writer()
        await self.pool.close()

    async def _writer(self) -> psycopg.AsyncConnection:
        if self._conn is None or self._conn.closed:
            self._conn = await psycopg.AsyncConnection.connect(
                self.url, autocommit=True, connect_timeout=10, application_name="pgload-history")
        return self._conn

    async def _close_writer(self) -> None:
        conn, self._conn = self._conn, None
        if conn is not None:
            try:
                await conn.close()
            except Exception:  # noqa: BLE001 - it's going away either way
                pass

    async def _loop(self) -> None:
        while True:
            await asyncio.sleep(FLUSH_EVERY)
            await self.flush()

    async def _ensure_schema(self, conn: psycopg.AsyncConnection) -> None:
        if self.ready:
            return
        async with conn.transaction():
            # Two copies of the app start together during a deploy.
            await conn.execute("SELECT pg_advisory_xact_lock(hashtext('loadtest_history'))")
            await conn.execute(DDL)
        self.ready = True

    def _collect(self, now: float, final: bool = False) -> None:
        """Move finished seconds and minutes from the engine into the pending rows."""
        e = self.engine
        if e is None:
            return
        cutoff = int(now) if final else int(now) - 2
        for sec in list(e.seconds):
            if sec.t <= self._last_second or sec.t > cutoff:
                continue
            self._last_second = sec.t
            if not (sec.started or sec.ok or sec.err or sec.shed or sec.rps_target):
                continue
            self._push("seconds", (_ts(sec.t), self.instance, sec.target, sec.rps_target, sec.started, sec.ok,
                                   sec.err, sec.shed, sec.writes, *hist.pack(sec.hist)))
            m = self._minutes.setdefault((sec.t // 60 * 60, sec.target), {
                "target_sum": 0.0, "started": 0, "ok": 0, "err": 0, "shed": 0, "writes": 0, "hist": {}})
            m["target_sum"] += sec.rps_target
            for k in ("started", "ok", "err", "shed", "writes"):
                m[k] += getattr(sec, k)
            hist.add(m["hist"], sec.hist)
        for (start, target), m in list(self._minutes.items()):
            if final or start + 59 <= self._last_second:
                self._push("minutes", (_ts(start), self.instance, target, m["target_sum"], m["started"], m["ok"],
                                       m["err"], m["shed"], m["writes"], *hist.pack(m["hist"])))
                del self._minutes[(start, target)]
        for start, tallies in e.take_query_minutes(math.inf if final else now - 2).items():
            for (query, target), qm in tallies.items():
                self._push("query_minutes", (_ts(start), self.instance, query, target, qm.ok, qm.err, qm.rows,
                                             *hist.pack(qm.hist), Jsonb(_jsonable(qm.errors))))

    async def flush(self, final: bool = False) -> None:
        async with self._flushing:
            now = time.time()
            self._collect(now, final)
            batch, self._pending = self._pending, {k: [] for k in INSERTS}
            try:
                conn = await self._writer()
                await self._ensure_schema(conn)
                if any(batch.values()):
                    async with conn.transaction():
                        async with conn.cursor() as cur:
                            for kind, rows in batch.items():
                                if rows:
                                    await cur.executemany(INSERTS[kind], rows)
                    self.last_write = time.time()
                if self.retention_days > 0 and now - self._last_prune > 3600:
                    await self._prune(conn)
                    self._last_prune = now
            except BaseException as ex:  # keep the rows and try again, also when cancelled mid-write
                await self._close_writer()
                for kind, rows in batch.items():
                    self._pending[kind][:0] = rows
                    over = len(self._pending[kind]) - MAX_PENDING
                    if over > 0:
                        del self._pending[kind][:over]
                        self.dropped += over
                if not isinstance(ex, Exception):
                    raise
                msg = str(ex).strip().splitlines()[0][:300] if str(ex).strip() else type(ex).__name__
                if msg != self.error:
                    log.warning("history: can't write to %s: %s", self.display, msg)
                self.error = msg
                return
            if self.error:
                log.info("history: writing again")
            self.error = None

    async def _prune(self, conn: psycopg.AsyncConnection) -> None:
        for table in INSERTS:
            await conn.execute(sql.SQL("DELETE FROM loadtest_history.{} WHERE t < now() - make_interval(days => %s)")
                               .format(sql.Identifier(table)), [self.retention_days])

    # ------------------------------------------------------------ reading
    async def load_recent(self, seconds: int, n_events: int = 500) -> tuple[list[dict], list[dict]]:
        """The timeline before this start: the last events, and the last `seconds` of results."""
        async with self.pool.connection() as conn:
            await self._ensure_schema(conn)
            cur = await conn.execute(
                "SELECT extract(epoch FROM t)::float8, kind, text, extra FROM loadtest_history.events "
                "ORDER BY t DESC, n DESC LIMIT %s", [n_events])
            events = [{**(extra or {}), "t": t, "kind": kind, "text": text}
                      for t, kind, text, extra in reversed(await cur.fetchall())]
            cur = await conn.execute(
                "SELECT extract(epoch FROM t)::bigint, target, target_sum, started, ok, err, shed, writes, lat_lo, lat "
                "FROM loadtest_history.seconds WHERE t > now() - make_interval(secs => %s) ORDER BY t", [seconds])
            by_t: dict[int, dict] = {}
            for t, target, tsum, started, ok, err, shed, writes, lo, lat in await cur.fetchall():
                s = by_t.setdefault(t, {"t": t, "target": target, "rps_target": 0.0, "started": 0, "ok": 0,
                                        "err": 0, "shed": 0, "writes": 0, "hist": {}})
                s["rps_target"] += tsum
                for k, v in (("started", started), ("ok", ok), ("err", err), ("shed", shed), ("writes", writes)):
                    s[k] += v
                hist.add(s["hist"], hist.unpack(lo, lat))
        series = []
        for s in by_t.values():
            s["p50"], s["p95"], s["p99"] = hist.percentiles(s.pop("hist"))
            series.append(s)
        return events, series

    async def extent(self, conn) -> tuple[float | None, float | None]:
        cur = await conn.execute("""
            SELECT extract(epoch FROM least((SELECT min(t) FROM loadtest_history.minutes),
                                            (SELECT min(t) FROM loadtest_history.seconds),
                                            (SELECT min(t) FROM loadtest_history.events),
                                            (SELECT min(t) FROM loadtest_history.pg_samples)))::float8,
                   extract(epoch FROM greatest((SELECT max(t) FROM loadtest_history.seconds),
                                               (SELECT max(t) FROM loadtest_history.events),
                                               (SELECT max(t) FROM loadtest_history.pg_samples)))::float8""")
        return tuple(await cur.fetchone())

    async def view(self, t0: float | None = None, t1: float | None = None, points: int = 600) -> dict:
        """Everything the Timeline tab shows for [t0, t1): the whole history if they're left out."""
        async with self.pool.connection() as conn:
            await self._ensure_schema(conn)
            lo, hi = await self.extent(conn)
            if lo is None:
                return {"empty": True, "extent": None, "status": self.status()}
            t0 = lo if t0 is None else t0
            t1 = hi + 1 if t1 is None else t1
            if t1 - t0 < 10:
                t1 = t0 + 10
            b = pick_bucket(t1 - t0, points)
            a0, a1 = math.floor(t0 / b) * b, math.ceil(t1 / b) * b
            pb = pick_bucket(t1 - t0, points, floor=self.stats_interval)
            q0, q1 = math.floor(t0 / 60) * 60, math.ceil(t1 / 60) * 60
            series = await self._series(conn, "seconds" if b < 60 else "minutes", b, a0, a1)
            pg = await self._pg(conn, pb, math.floor(t0 / pb) * pb, math.ceil(t1 / pb) * pb)
            queries = await self._queries(conn, q0, q1)
            events, n_events = await self._events(conn, t0, t1)
        return {"empty": False, "extent": {"from": lo, "to": hi}, "range": {"from": a0, "to": a1}, "bucket": b,
                "pg_bucket": pb, "query_range": {"from": q0, "to": q1}, "series": series, "pg": pg,
                "queries": queries, "events": events, "events_total": n_events, "status": self.status()}

    async def query_view(self, name: str, t0: float, t1: float, points: int = 300) -> dict:
        """One query's rate and latency per database over [t0, t1), per minute at the finest."""
        b = pick_bucket(t1 - t0, points, floor=60)
        a0, a1 = math.floor(t0 / b) * b, math.ceil(t1 / b) * b
        async with self.pool.connection() as conn:
            where = "WHERE query = %(q)s AND t >= to_timestamp(%(t0)s) AND t < to_timestamp(%(t1)s)"
            args = {"q": name, "b": b, "t0": a0, "t1": a1}
            cur = await conn.execute(
                f"SELECT (floor(extract(epoch FROM t) / %(b)s) * %(b)s)::bigint, target, sum(ok), sum(err) "
                f"FROM loadtest_history.query_minutes {where} GROUP BY 1, 2", args)
            pts: dict[int, dict] = {}
            for t, target, ok, err in await cur.fetchall():
                pts.setdefault(t, {"t": t})[target] = {"rps": (ok + err) / b, "err": err / b, "hist": {}}
            cur = await conn.execute(
                f"SELECT (floor(extract(epoch FROM t) / %(b)s) * %(b)s)::bigint, target, lat_lo + o - 1, sum(c) "
                f"FROM loadtest_history.query_minutes, unnest(lat) WITH ORDINALITY AS u(c, o) {where} AND c > 0 "
                f"GROUP BY 1, 2, 3", args)
            for t, target, i, n in await cur.fetchall():
                pts[t][target]["hist"][i] = n
        for p in pts.values():
            for k, v in p.items():
                if k != "t":
                    v["p50"], v["p95"], v["p99"] = hist.percentiles(v.pop("hist"))
        return {"query": name, "bucket": b, "range": {"from": a0, "to": a1},
                "series": [pts[t] for t in sorted(pts)]}

    async def _series(self, conn, table: str, b: int, t0: float, t1: float) -> list[dict]:
        args = {"b": b, "t0": t0, "t1": t1}
        where = sql.SQL("WHERE t >= to_timestamp(%(t0)s) AND t < to_timestamp(%(t1)s)")
        cur = await conn.execute(sql.SQL(
            "SELECT (floor(extract(epoch FROM t) / %(b)s) * %(b)s)::bigint, mode() WITHIN GROUP (ORDER BY target), "
            "sum(target_sum), sum(started), sum(ok), sum(err), sum(shed), sum(writes) "
            "FROM loadtest_history.{} {} GROUP BY 1 ORDER BY 1").format(sql.Identifier(table), where), args)
        pts = {t: {"t": t, "target": target, "rps_target": tsum / b, "started": started / b, "ok": ok / b,
                   "err": err / b, "shed": shed / b, "writes": writes / b, "hist": {}}
               for t, target, tsum, started, ok, err, shed, writes in await cur.fetchall()}
        cur = await conn.execute(sql.SQL(
            "SELECT (floor(extract(epoch FROM t) / %(b)s) * %(b)s)::bigint, lat_lo + o - 1, sum(c) "
            "FROM loadtest_history.{}, unnest(lat) WITH ORDINALITY AS u(c, o) {} AND c > 0 GROUP BY 1, 2")
            .format(sql.Identifier(table), where), args)
        for t, i, n in await cur.fetchall():
            if t in pts:
                pts[t]["hist"][i] = n
        out = []
        for t in sorted(pts):
            p = pts[t]
            p["p50"], p["p95"], p["p99"] = hist.percentiles(p.pop("hist"))
            out.append(p)
        return out

    async def _pg(self, conn, b: int, t0: float, t1: float) -> dict[str, list[dict]]:
        cur = await conn.execute(
            "SELECT (floor(extract(epoch FROM t) / %(b)s) * %(b)s)::bigint, target, kv.key, "
            "avg(kv.value::float8), max(kv.value::float8) "
            "FROM loadtest_history.pg_samples, jsonb_each_text(data) AS kv(key, value) "
            "WHERE t >= to_timestamp(%(t0)s) AND t < to_timestamp(%(t1)s) GROUP BY 1, 2, 3",
            {"b": b, "t0": t0, "t1": t1})
        out: dict[str, dict[int, dict]] = {}
        for t, target, key, avg, peak in await cur.fetchall():
            out.setdefault(target, {}).setdefault(t, {"t": t})[key] = peak if key in PEAK_KEYS else avg
        return {target: [pts[t] for t in sorted(pts)] for target, pts in out.items()}

    async def _queries(self, conn, t0: float, t1: float) -> list[dict]:
        args = {"t0": t0, "t1": t1}
        where = "WHERE t >= to_timestamp(%(t0)s) AND t < to_timestamp(%(t1)s)"
        cur = await conn.execute(f"SELECT query, target, sum(ok), sum(err), sum(rows) "
                                 f"FROM loadtest_history.query_minutes {where} GROUP BY 1, 2", args)
        rows = {(q, t): {"query": q, "target": t, "ok": ok, "err": err, "rows": nrows, "hist": {}, "errors": []}
                for q, t, ok, err, nrows in await cur.fetchall()}
        cur = await conn.execute(f"SELECT query, target, lat_lo + o - 1, sum(c) "
                                 f"FROM loadtest_history.query_minutes, unnest(lat) WITH ORDINALITY AS u(c, o) "
                                 f"{where} AND c > 0 GROUP BY 1, 2, 3", args)
        for q, t, i, n in await cur.fetchall():
            rows[(q, t)]["hist"][i] = n
        cur = await conn.execute(f"SELECT query, target, e.key, sum((e.value->>0)::bigint), "
                                 f"(array_agg(e.value->>1 ORDER BY t DESC))[1] "
                                 f"FROM loadtest_history.query_minutes, jsonb_each(errors) AS e {where} "
                                 f"GROUP BY 1, 2, 3 ORDER BY 4 DESC", args)
        for q, t, code, n, message in await cur.fetchall():
            rows[(q, t)]["errors"].append({"code": code, "n": n, "message": message})
        for r in rows.values():
            r["p50"], r["p95"], r["p99"] = hist.percentiles(r.pop("hist"))
        return sorted(rows.values(), key=lambda r: (r["query"], r["target"]))

    async def _events(self, conn, t0: float, t1: float) -> tuple[list[dict], int]:
        args = {"t0": t0, "t1": t1, "n": EVENTS_SHOWN}
        where = "WHERE t >= to_timestamp(%(t0)s) AND t < to_timestamp(%(t1)s)"
        cur = await conn.execute(f"SELECT count(*) FROM loadtest_history.events {where}", args)
        total = (await cur.fetchone())[0]
        cur = await conn.execute(f"SELECT extract(epoch FROM t)::float8, kind, text, extra "
                                 f"FROM loadtest_history.events {where} ORDER BY t, instance, n LIMIT %(n)s", args)
        return [{**(extra or {}), "t": t, "kind": kind, "text": text} for t, kind, text, extra in await cur.fetchall()], total
