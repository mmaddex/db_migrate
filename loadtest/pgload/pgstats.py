"""Postgres readouts for both databases, polled every few seconds.

Everything here is cheap: catalog and pg_stat_* views, plus max(id) through
primary keys. Rates (commits/s, scans/s) come from the difference between
two polls. Each database is polled on its own small pool, so a slow or
unreachable one doesn't hold up the other or the load.

Every sample goes to on_sample (the history saves it), and on_event hears when
polling a database starts failing and when it recovers, so outages such as
"too many connections" show up on the timeline.
"""

from __future__ import annotations

import asyncio
import logging
import time

import psycopg

from .targets import Target

log = logging.getLogger("pgload.pgstats")

DB_INFO = """
SELECT version(), current_setting('server_version_num')::int, d.datcollate, d.datctype,
       pg_encoding_to_char(d.encoding), pg_database_size(d.oid), current_user,
       (SELECT setting FROM pg_settings WHERE name = 'max_connections')::int
FROM pg_database d WHERE d.datname = current_database()"""

# Provider and version columns differ by major; ask for what exists.
COLLATION_INFO = {
    170000: "SELECT datlocprovider::text, coalesce(datlocale, ''), coalesce(datcollversion, ''), "
            "coalesce(pg_database_collation_actual_version(oid), '') FROM pg_database WHERE datname = current_database()",
    160000: "SELECT datlocprovider::text, coalesce(daticulocale, ''), coalesce(datcollversion, ''), "
            "coalesce(pg_database_collation_actual_version(oid), '') FROM pg_database WHERE datname = current_database()",
    150000: "SELECT datlocprovider::text, coalesce(daticulocale, ''), coalesce(datcollversion, ''), '' "
            "FROM pg_database WHERE datname = current_database()",
    0: "SELECT 'c', '', '', ''",
}

DB_STAT = """
SELECT numbackends, xact_commit, xact_rollback, blks_read, blks_hit, tup_returned, tup_fetched,
       tup_inserted, tup_updated, tup_deleted, conflicts, temp_files, temp_bytes, deadlocks
FROM pg_stat_database WHERE datname = current_database()"""

ACTIVITY = """
SELECT count(*) FILTER (WHERE state = 'active') AS active,
       count(*) FILTER (WHERE state = 'idle') AS idle,
       count(*) FILTER (WHERE state LIKE 'idle in transaction%%') AS idle_in_tx,
       count(*) FILTER (WHERE wait_event_type = 'Lock') AS waiting_on_locks,
       count(*) FILTER (WHERE application_name LIKE 'pgload%%') AS pgload,
       count(*) FILTER (WHERE application_name ILIKE '%%bucardo%%' OR query ILIKE '%%bucardo%%') AS bucardo,
       count(*) AS total,
       coalesce(extract(epoch FROM max(now() - xact_start) FILTER (WHERE state <> 'idle'
                AND backend_type = 'client backend')), 0) AS longest_tx_s
FROM pg_stat_activity WHERE datname = current_database() AND pid <> pg_backend_pid()"""

LONGEST = """
SELECT pid, application_name, state, wait_event_type, wait_event,
       extract(epoch FROM now() - xact_start)::numeric(12,1) AS tx_s, left(query, 200)
FROM pg_stat_activity
WHERE datname = current_database() AND pid <> pg_backend_pid() AND state <> 'idle'
  AND backend_type = 'client backend' AND xact_start IS NOT NULL
ORDER BY xact_start LIMIT 5"""

TABLES = """
SELECT relname, seq_scan, coalesce(seq_tup_read, 0), coalesce(idx_scan, 0), coalesce(idx_tup_fetch, 0),
       n_tup_ins, n_tup_upd, n_tup_del, n_live_tup, n_dead_tup,
       extract(epoch FROM greatest(last_autovacuum, last_vacuum)),
       pg_total_relation_size(relid)
FROM pg_stat_user_tables WHERE schemaname = %s"""

INDEXES = """
SELECT s.indexrelname, s.relname, s.idx_scan, s.idx_tup_read, i.indisvalid, pg_relation_size(s.indexrelid)
FROM pg_stat_user_indexes s JOIN pg_index i ON i.indexrelid = s.indexrelid
WHERE s.schemaname = %s"""

MAX_IDS = """
SELECT (SELECT max(id) FROM users), (SELECT max(id) FROM orders), (SELECT max(id) FROM payments),
       (SELECT max(id) FROM reviews), (SELECT placed_at FROM orders ORDER BY id DESC LIMIT 1)"""

STATEMENTS = """
SELECT left(regexp_replace(query, '\\s+', ' ', 'g'), 160), calls, total_exec_time, mean_exec_time, rows
FROM pg_stat_statements s JOIN pg_database d ON d.oid = s.dbid
WHERE d.datname = current_database()
ORDER BY total_exec_time DESC LIMIT 10"""

BUCARDO = """
SELECT count(*) FILTER (WHERE relname LIKE 'delta%%'), coalesce(sum(n_live_tup) FILTER (WHERE relname LIKE 'delta%%'), 0),
       coalesce(sum(n_live_tup) FILTER (WHERE relname LIKE 'track%%'), 0)
FROM pg_stat_user_tables WHERE schemaname = 'bucardo'"""

WRITABLE = """
SELECT has_table_privilege('orders', 'INSERT'), has_table_privilege('orders', 'UPDATE'),
       (SELECT r.rolname FROM pg_class c JOIN pg_roles r ON r.oid = c.relowner WHERE c.oid = 'orders'::regclass)"""

LOCKS = "SELECT count(*) FROM pg_locks l JOIN pg_database d ON d.oid = l.database " \
        "WHERE NOT l.granted AND d.datname = current_database()"


class Collector:
    def __init__(self, targets: dict[str, Target], schema: str, interval: float = 5.0):
        self.targets = targets
        self.schema = schema
        self.interval = interval
        self.latest: dict[str, dict] = {k: {"ok": False, "error": "not polled yet"} for k in targets}
        self._prev: dict[str, dict] = {}
        self._static: dict[str, dict] = {}
        self._task: asyncio.Task | None = None
        self.history: dict[str, list] = {k: [] for k in targets}
        self.on_sample = None  # (target name, snapshot)
        self.on_event = None  # (kind, text)
        self._ok: dict[str, bool | None] = {k: None for k in targets}

    def start(self) -> None:
        self._task = asyncio.create_task(self._loop(), name="pgload-stats")

    async def stop(self) -> None:
        if self._task:
            self._task.cancel()
            try:
                await self._task
            except asyncio.CancelledError:
                pass

    async def _loop(self) -> None:
        while True:
            await asyncio.gather(*(self.poll(k) for k in self.targets))
            await asyncio.sleep(self.interval)

    async def poll(self, name: str) -> None:
        t = self.targets[name]
        started = time.time()
        try:
            snap = await asyncio.wait_for(self._snapshot(t), timeout=max(10.0, self.interval * 2))
            snap.update(ok=True, error=None, at=started, poll_ms=(time.time() - started) * 1000)
            self._rates(name, snap)
            self.latest[name] = snap
            self._status(name, True)
            if self.on_sample:
                self.on_sample(name, snap)
            h = self.history[name]
            h.append({"t": started, "tps": snap["rates"].get("commits"), "rollbacks": snap["rates"].get("rollbacks"),
                      "active": snap["activity"]["active"], "hit": snap["rates"].get("cache_hit"),
                      "ins": snap["rates"].get("inserted"), "upd": snap["rates"].get("updated"),
                      "del": snap["rates"].get("deleted"), "ret": snap["rates"].get("returned")})
            del h[:-180]
        except Exception as e:  # noqa: BLE001 - shown in the UI
            msg = str(e).strip().splitlines()[0][:300] if str(e).strip() else type(e).__name__
            prev = self.latest.get(name) or {}
            self.latest[name] = {**prev, "ok": False, "error": msg, "error_at": started}
            self._status(name, False, msg)

    def _status(self, name: str, ok: bool, error: str = "") -> None:
        was, self._ok[name] = self._ok[name], ok
        if was == ok or (ok and was is None) or not self.on_event:
            return
        label = self.targets[name].label
        self.on_event("stats", f"{label}: Postgres readouts recovered" if ok
                      else f"{label}: Postgres readouts failing: {error}")

    async def _snapshot(self, t: Target) -> dict:
        snap: dict = {}
        async with t.admin.connection() as conn:
            async def one(q, params=None):
                cur = await conn.execute(q, params)
                return await cur.fetchone()

            async def many(q, params=None):
                cur = await conn.execute(q, params)
                return await cur.fetchall()

            info = self._static.get(t.name)
            if not info or time.time() - info["at"] > 60:
                await t.read_conn_limit(conn)  # caps the load pool before traffic goes there
                v, num, coll, ctype, enc, size, user, maxconn = await one(DB_INFO)
                q = next(sql for floor, sql in sorted(COLLATION_INFO.items(), reverse=True) if num >= floor)
                prov, loc, cver, aver = await one(q)
                exts = dict(await many("SELECT extname, extversion FROM pg_extension"))
                info = {"at": time.time(), "version": v.split(" on ")[0], "version_num": num, "collate": coll,
                        "ctype": ctype, "encoding": enc, "size": size, "user": user, "max_connections": maxconn,
                        "provider": {"c": "libc", "i": "icu", "b": "builtin", "d": "default"}.get(prov, prov),
                        "locale": loc, "collversion": cver, "collversion_actual": aver, "extensions": exts}
                self._static[t.name] = info
            snap["info"] = {k: v for k, v in info.items() if k != "at"}
            row = await one(DB_STAT)
            keys = ("backends", "commits", "rollbacks", "blks_read", "blks_hit", "returned", "fetched", "inserted",
                    "updated", "deleted", "conflicts", "temp_files", "temp_bytes", "deadlocks")
            snap["db"] = dict(zip(keys, row)) if row else {}
            a = await one(ACTIVITY)
            snap["activity"] = dict(zip(("active", "idle", "idle_in_tx", "waiting_on_locks", "pgload", "bucardo",
                                         "total", "longest_tx_s"), a))
            snap["activity"]["longest_tx_s"] = float(snap["activity"]["longest_tx_s"] or 0)
            snap["longest"] = [dict(zip(("pid", "app", "state", "wait_type", "wait", "tx_s", "query"),
                                        (*r[:5], float(r[5] or 0), r[6]))) for r in await many(LONGEST)]
            snap["locks_waiting"] = (await one(LOCKS))[0]
            snap["tables"] = {r[0]: dict(zip(("seq_scan", "seq_tup_read", "idx_scan", "idx_tup_fetch", "ins", "upd",
                                              "del", "live", "dead", "last_vacuum", "bytes"), r[1:]))
                              for r in await many(TABLES, [self.schema])}
            snap["indexes"] = {r[0]: dict(zip(("table", "scans", "tup_read", "valid", "bytes"), r[1:]))
                               for r in await many(INDEXES, [self.schema])}
            try:
                row = await one(MAX_IDS)
                snap["max_ids"] = {"users": row[0], "orders": row[1], "payments": row[2], "reviews": row[3],
                                   "latest_order_at": row[4].timestamp() if row[4] else None}
            except psycopg.Error as e:
                snap["max_ids"] = {"error": str(e).splitlines()[0][:200]}
            try:
                row = await one(WRITABLE)
                snap["privileges"] = {"insert": row[0], "update": row[1], "owner": row[2]}
            except psycopg.Error:
                snap["privileges"] = None
            try:
                row = await one(BUCARDO)
                snap["bucardo"] = ({"delta_tables": row[0], "delta_rows": row[1], "track_rows": row[2]}
                                   if row and row[0] else None)
            except psycopg.Error:
                snap["bucardo"] = None
            snap["statements"] = None
            if "pg_stat_statements" in info["extensions"]:
                try:
                    async with conn.transaction():
                        snap["statements"] = [dict(zip(("query", "calls", "total_ms", "mean_ms", "rows"), r))
                                              for r in await many(STATEMENTS)]
                except psycopg.Error as e:
                    snap["statements"] = {"error": str(e).splitlines()[0][:200]}
        return snap

    def _rates(self, name: str, snap: dict) -> None:
        prev = self._prev.get(name)
        self._prev[name] = {"at": snap["at"], "db": snap["db"], "tables": snap["tables"],
                            "indexes": snap["indexes"]}
        rates: dict = {}
        if prev and snap["at"] > prev["at"]:
            dt = snap["at"] - prev["at"]
            for k in ("commits", "rollbacks", "returned", "fetched", "inserted", "updated", "deleted", "blks_read",
                      "blks_hit", "temp_bytes", "deadlocks"):
                a, b = prev["db"].get(k), snap["db"].get(k)
                if a is not None and b is not None and b >= a:
                    rates[k] = (b - a) / dt
            hit, read = rates.get("blks_hit"), rates.get("blks_read")
            if hit is not None and read is not None and hit + read > 0:
                rates["cache_hit"] = hit / (hit + read)
            for tname, tv in snap["tables"].items():
                pv = prev["tables"].get(tname)
                if pv:
                    tv["seq_scan_s"] = max(0, (tv["seq_scan"] - pv["seq_scan"]) / dt)
                    tv["idx_scan_s"] = max(0, (tv["idx_scan"] - pv["idx_scan"]) / dt)
                    tv["seq_tup_s"] = max(0, (tv["seq_tup_read"] - pv["seq_tup_read"]) / dt)
                    tv["writes_s"] = max(0, ((tv["ins"] + tv["upd"] + tv["del"]) - (pv["ins"] + pv["upd"] + pv["del"])) / dt)
            for iname, iv in snap["indexes"].items():
                pv = prev["indexes"].get(iname)
                if pv:
                    iv["scans_s"] = max(0, (iv["scans"] - pv["scans"]) / dt)
        snap["rates"] = rates
