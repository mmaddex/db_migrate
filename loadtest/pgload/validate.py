"""Show that indexes return correct results on both sides of a collation change.

Heroku and Render may sort text differently (en_US.UTF-8 under one glibc
versus C.UTF-8 or another glibc). pg-migrate builds Render's indexes on
Render, under Render's collation. This module checks, without full scans so
it stays fast on a 500 GB database:

On each database, for every btree index with a collatable key:
  * Order: read windows of the index in index order (sorting disabled) and
    have the server sort the same rows itself. A healthy index agrees with
    its server's comparator; an index built under different collation rules
    doesn't. This is what corrupts indexes after a glibc upgrade.
  * Round trip: rows sampled by primary key are found again through the
    index with an equality lookup on their own values.
  * Plan: EXPLAIN shows the lookups really use that index.

Across the two databases:
  * Equality lookups (=, IN, lower(), upper()) through each index return the
    same rows on both. Deterministic collations agree on equality.
  * Ordered results (ORDER BY, ranges, min/max) through default-collation
    indexes may differ when the collations differ. That's expected, and the
    report shows both orders side by side. Through COLLATE "C" and
    text_pattern_ops indexes they must match.
  * The same rows, hashed in id windows, match (data parity), and both
    databases have the same indexes, all valid.

Lookups are restricted to ids the seed created (loadtest_meta), which the
load test never changes in the columns checked, so replication lag and live
writes don't cause false mismatches. Data parity covers every column, so it
can show mismatches while writes still flow; run it with writes paused.
"""

from __future__ import annotations

import asyncio
import hashlib
import logging
import random
import re
import time

import psycopg
from psycopg import sql

from .targets import Target

log = logging.getLogger("pgload.validate")

SORT_WORDS = ["apple", "Apple", "APPLE", "Äpfel", "Zoë", "zoe", "Zoe", "Émile", "emile", "Ørsted", "Oslo", "_under",
              "-dash", "co-op", "coop", "Co op", "10", "9", "ß", "ss", "İstanbul", "istanbul", "ılgın", "O’Brien",
              "OBrien", "O'Brien", "résumé", "resume", "Resume", "東京", "Москва", "zz", "Ångström", "Angstrom",
              " leading space", "a b", "ab"]
CASE_SAMPLES = ["ZOË MÜLLER", "ÉMILE ŁÓDŹ", "İSTANBUL", "ılgın", "STRAẞE", "straße", "ÇAY5", "Ωmega Σ", "ǅemal",
                "ÅSA ØSTERGAARD"]

INDEXES_SQL = """
SELECT ic.relname AS index, c.relname AS table, i.indnkeyatts AS nkeys, i.indisunique, i.indisvalid,
       pg_get_expr(i.indpred, i.indrelid) AS pred,
       array(SELECT pg_get_indexdef(i.indexrelid, k, true) FROM generate_series(1, i.indnkeyatts) k) AS exprs,
       array(SELECT coalesce(co.collname, '') FROM generate_series(1, i.indnkeyatts) k
             LEFT JOIN pg_collation co ON co.oid = i.indcollation[k - 1] ORDER BY k) AS colls,
       array(SELECT op.opcname FROM generate_series(1, i.indnkeyatts) k
             JOIN pg_opclass op ON op.oid = i.indclass[k - 1] ORDER BY k) AS opcs,
       array(SELECT format_type(a.atttypid, a.atttypmod) FROM generate_series(1, i.indnkeyatts) k
             JOIN pg_attribute a ON a.attrelid = i.indexrelid AND a.attnum = k ORDER BY k) AS types,
       pg_relation_size(i.indexrelid) AS bytes,
       EXISTS (SELECT 1 FROM pg_attribute a WHERE a.attrelid = c.oid AND a.attname = 'id' AND NOT a.attisdropped)
         AS has_id
FROM pg_index i
JOIN pg_class ic ON ic.oid = i.indexrelid
JOIN pg_class c ON c.oid = i.indrelid
JOIN pg_am am ON am.oid = ic.relam
WHERE c.relnamespace = %s::regnamespace AND am.amname = 'btree' AND c.relkind = 'r'
  AND EXISTS (SELECT 1 FROM unnest(i.indcollation) x WHERE x <> 0)
  AND c.relname NOT LIKE 'loadtest%%'
ORDER BY c.relname, ic.relname"""

ALL_INDEXES_SQL = """
SELECT ic.relname, pg_get_indexdef(i.indexrelid), i.indisvalid
FROM pg_index i JOIN pg_class ic ON ic.oid = i.indexrelid JOIN pg_class c ON c.oid = i.indrelid
WHERE c.relnamespace = %s::regnamespace
  AND NOT EXISTS (SELECT 1 FROM pg_depend d WHERE d.classid = 'pg_class'::regclass AND d.objid = c.oid
                  AND d.deptype = 'e')"""

# Tables compared in id windows, with the key that orders them.
PARITY = [("users", "id"), ("merchants", "id"), ("stores", "id"), ("products", "id"), ("couriers", "id"),
          ("orders", "id"), ("payments", "id"), ("deliveries", "id"), ("reviews", "id"), ("delivery_zones", "id"),
          ("order_items", "order_id"), ("inventory", "store_id"), ("cart_items", "user_id"), ("regions", "id")]
PARITY_MAX_KEY = {"order_items": "orders", "inventory": "stores", "cart_items": "users", "payments": "payments",
                  "deliveries": "orders", "reviews": "orders", "delivery_zones": "delivery_zones"}

# Columns the load test's writes change in rows the seed created (keep in step
# with queries.WRITES). An index keyed on one of them can legitimately differ
# between Heroku and Render, so it's checked on each database separately.
LIVE_COLUMNS = {
    "users": {"prefs", "last_seen_at"},
    "orders": {"status", "updated_at", "subtotal_cents", "total_cents"},
    "payments": {"status"},
    "deliveries": {"status", "courier_id", "picked_up_at", "delivered_at"},
    "inventory": {"quantity", "updated_at"},
    "couriers": {"last_location", "last_seen_at"},
    "cart_items": {"quantity", "added_at", "options"},
}


class Index:
    """One btree index with a collatable key, and the SQL to probe it."""

    def __init__(self, row: dict):
        self.name, self.table = row["index"], row["table"]
        self.qtable = '"' + self.table.replace('"', '""') + '"'
        self.exprs: list[str] = row["exprs"]
        self.colls: list[str] = row["colls"]
        self.opcs: list[str] = row["opcs"]
        self.types: list[str] = row["types"]
        self.pred: str | None = row["pred"]
        self.has_id: bool = row["has_id"]
        self.unique: bool = row["indisunique"]
        self.bytes = row["bytes"]

    @property
    def kind(self) -> str:
        if any(o.endswith("pattern_ops") for o in self.opcs):
            return "pattern"
        text_colls = [c for c in self.colls if c]
        if text_colls and all(c in ("C", "POSIX") for c in text_colls):
            return "C"
        return "collation"

    def key(self, k: int) -> str:
        e = self.exprs[k]
        if not e.startswith("("):
            e = f"({e})"
        c = self.colls[k]
        return f'{e} COLLATE "{c}"' if c and c != "default" else e

    def order(self, k: int, expr: str | None = None) -> str:
        e = expr or self.key(k)
        return f"{e} USING ~<~" if self.opcs[k].endswith("pattern_ops") else e

    def where_pred(self) -> str:
        return f" AND ({self.pred})" if self.pred else ""

    def live_columns(self) -> set[str]:
        """Columns in the key or predicate that the load test updates."""
        words = set(re.findall(r"[a-z_][a-z0-9_]*", " ".join([*self.exprs, self.pred or ""]).lower()))
        return LIVE_COLUMNS.get(self.table, set()) & words

    def describe(self) -> dict:
        return {"index": self.name, "table": self.table, "keys": self.exprs, "collations": self.colls,
                "opclasses": self.opcs, "kind": self.kind, "partial": self.pred, "unique": self.unique,
                "bytes": self.bytes}


def _hash(ids) -> str:
    return hashlib.md5(",".join(map(str, ids)).encode()).hexdigest()[:12]


async def _rows(conn, q, params=None):
    cur = await conn.execute(q, params)
    return await cur.fetchall()


async def _one(conn, q, params=None):
    cur = await conn.execute(q, params)
    return await cur.fetchone()


async def _forced(conn, q, params=None, *, no_sort=False, timeout="10s"):
    """Run q in a short read-only transaction that steers the planner to indexes."""
    async with conn.transaction():
        await conn.execute("SET TRANSACTION READ ONLY")
        await conn.execute("SET LOCAL enable_seqscan = off")
        await conn.execute(sql.SQL("SET LOCAL statement_timeout = {}").format(sql.Literal(timeout)))
        if no_sort:
            await conn.execute("SET LOCAL enable_sort = off")
            await conn.execute("SET LOCAL enable_incremental_sort = off")
        return await _rows(conn, q, params)


async def _explain(conn, q, params=None, *, no_sort=False) -> dict:
    rows = await _forced(conn, "EXPLAIN (FORMAT JSON) " + q, params, no_sort=no_sort)
    plan = rows[0][0][0]["Plan"]
    used, nodes = [], []

    def walk(n):
        nodes.append(n["Node Type"])
        if n.get("Index Name"):
            used.append(f'{n["Node Type"]} using {n["Index Name"]}')
        for c in n.get("Plans", []):
            walk(c)
    walk(plan)
    return {"uses": used, "nodes": nodes, "sorts": any(x in ("Sort", "Incremental Sort") for x in nodes)}


class Validator:
    def __init__(self, targets: dict[str, Target], schema: str):
        self.targets = targets
        self.schema = schema
        self.result: dict | None = None
        self.running = False
        self.progress = ""
        self._task: asyncio.Task | None = None

    def start(self, *, parity: bool = True, probes: int = 8, windows: int = 3) -> bool:
        if self.running:
            return False
        self.running = True
        self._task = asyncio.create_task(self._run(parity=parity, probes=probes, windows=windows))
        return True

    async def _run(self, **kw) -> None:
        started = time.time()
        try:
            res = await self.run(**kw)
        except Exception as e:  # noqa: BLE001 - shown in the UI
            log.exception("validation failed")
            res = {"error": f"{type(e).__name__}: {e}"}
        res["started_at"], res["finished_at"] = started, time.time()
        self.result = res
        self.running = False
        self.progress = ""

    def view(self) -> dict:
        return {"running": self.running, "progress": self.progress, "result": self.result}

    # ----------------------------------------------------------------- run
    async def run(self, *, parity: bool, probes: int, windows: int) -> dict:
        names = list(self.targets)
        res: dict = {"targets": {n: {"label": self.targets[n].label, "display": self.targets[n].display}
                                 for n in names}}
        conns: dict[str, psycopg.AsyncConnection] = {}
        try:
            for n in names:
                try:
                    conns[n] = await self.targets[n].admin.getconn(timeout=15)
                except Exception as e:  # noqa: BLE001
                    res["targets"][n]["error"] = f"can't connect: {e}"
            if not conns:
                return {**res, "error": "neither database is reachable"}
            self.progress = "environment"
            res["environment"] = {n: await self._environment(c) for n, c in conns.items()}
            envs = [e for e in res["environment"].values() if "collate" in e]
            res["same_collation"] = (len(envs) == 2 and envs[0]["collate"] == envs[1]["collate"]
                                     and envs[0]["provider"] == envs[1]["provider"]
                                     and envs[0].get("collversion") == envs[1].get("collversion"))
            res["sort_demo"] = {n: await self._sort_demo(c) for n, c in conns.items()}
            res["case_mapping"] = {n: await self._case(c) for n, c in conns.items()}
            seeded = {n: await self._seeded(c) for n, c in conns.items()}
            ref = next((n for n in names if n in conns and seeded.get(n)), None)
            if not ref:
                return {**res, "error": "no seeded load-test data found (loadtest_meta)"}
            res["reference"] = ref
            smax = seeded[ref]

            self.progress = "index inventory"
            inv = {n: {r[0]: {"def": r[1], "valid": r[2]} for r in await _rows(c, ALL_INDEXES_SQL, [self.schema])}
                   for n, c in conns.items()}
            res["inventory"] = self._inventory(inv, names, conns)

            ref_indexes = [Index(r) for r in await self._dict_rows(conns[ref], INDEXES_SQL, [self.schema])]
            res["indexes"] = []
            for i, ix in enumerate(ref_indexes, start=1):
                self.progress = f"index {i}/{len(ref_indexes)}: {ix.name}"
                res["indexes"].append(await self._check_index(ix, conns, inv, ref, smax, probes, windows))

            self.progress = "collation-sensitive queries"
            res["queries"] = await self._queries(conns, smax)
            if parity and len(conns) == 2:
                self.progress = "data parity"
                res["parity"] = await self._parity(conns, smax)
            res["summary"] = self._summary(res)
            return res
        finally:
            for n, c in conns.items():
                await self.targets[n].admin.putconn(c)

    async def _dict_rows(self, conn, q, params=None) -> list[dict]:
        cur = await conn.execute(q, params)
        cols = [d.name for d in cur.description]
        return [dict(zip(cols, r)) for r in await cur.fetchall()]

    async def _environment(self, conn) -> dict:
        try:
            num = (await _one(conn, "SHOW server_version_num"))[0]
            row = await _one(conn, "SELECT datcollate, datctype, version() FROM pg_database "
                                   "WHERE datname = current_database()")
            env = {"collate": row[0], "ctype": row[1], "version": row[2].split(" on ")[0], "provider": "libc",
                   "collversion": "", "collversion_actual": ""}
            if int(num) >= 150000:
                loc = "datlocale" if int(num) >= 170000 else "daticulocale"
                r = await _one(conn, f"SELECT datlocprovider::text, coalesce({loc}, ''), coalesce(datcollversion, '') "
                                     "FROM pg_database WHERE datname = current_database()")
                env["provider"] = {"c": "libc", "i": "icu", "b": "builtin"}.get(r[0], r[0])
                env["locale"], env["collversion"] = r[1], r[2]
            if int(num) >= 160000:
                r = await _one(conn, "SELECT coalesce(pg_database_collation_actual_version(oid), '') FROM pg_database "
                                     "WHERE datname = current_database()")
                env["collversion_actual"] = r[0]
            return env
        except psycopg.Error as e:
            return {"error": str(e).splitlines()[0]}

    async def _sort_demo(self, conn) -> list[str]:
        r = await _one(conn, "SELECT array_agg(x ORDER BY x) FROM unnest(%s::text[]) x", [SORT_WORDS])
        return r[0]

    async def _case(self, conn) -> list[dict]:
        rows = await _rows(conn, "SELECT x, lower(x), upper(x) FROM unnest(%s::text[]) x", [CASE_SAMPLES])
        return [{"input": a, "lower": b, "upper": c} for a, b, c in rows]

    async def _seeded(self, conn) -> dict | None:
        try:
            r = await _one(conn, "SELECT value FROM loadtest_meta WHERE key = 'seeded'")
            return (r[0] or {}).get("max_id") if r else None
        except psycopg.Error:
            return None

    def _inventory(self, inv: dict, names: list[str], conns: dict) -> dict:
        out = {"counts": {n: len(inv[n]) for n in inv}, "invalid": {n: sorted(k for k, v in inv[n].items()
                                                                              if not v["valid"]) for n in inv}}
        if len(conns) == 2:
            a, b = names
            out["missing"] = {b: sorted(set(inv[a]) - set(inv[b])), a: sorted(set(inv[b]) - set(inv[a]))}
            out["different"] = sorted(k for k in set(inv[a]) & set(inv[b])
                                      if _norm(inv[a][k]["def"]) != _norm(inv[b][k]["def"]))
        return out

    # ------------------------------------------------------------ indexes
    async def _check_index(self, ix: Index, conns: dict, inv: dict, ref: str, smax: dict, probes: int,
                           windows: int) -> dict:
        out = {**ix.describe(), "per_db": {}, "cross": {}}
        present = {n: ix.name in inv[n] and inv[n][ix.name]["valid"] for n in conns}
        for n in conns:
            out["per_db"][n] = {"present": ix.name in inv[n], "valid": inv[n].get(ix.name, {}).get("valid")}
        if not ix.has_id:
            out["verdict"], out["note"] = "skipped", "table has no id column to sample by"
            return out
        id_max = smax.get(ix.table) or 0
        if not id_max:  # not recorded by seed.py (regions): the reference's current max
            id_max = (await _one(conns[ref], sql.SQL("SELECT coalesce(max(id), 0) FROM {}").format(
                sql.Identifier(ix.table))))[0]
        if not id_max:
            out["verdict"], out["note"] = "skipped", "table is empty"
            return out
        eq = " AND ".join(f"{ix.key(k)} = %s::{ix.types[k]}" for k in range(len(ix.exprs)))
        lookup = f"SELECT array_agg(id ORDER BY id) FROM {ix.qtable} WHERE {eq} AND id <= %s{ix.where_pred()}"
        if not present.get(ref):
            out["verdict"], out["note"] = "skipped", f"index not on {ref}"
            return out
        # Keys the load test updates can legitimately differ between the two
        # databases (live writes, replication lag, writes resumed on Render),
        # so such indexes are probed with each database's own rows and not
        # compared across.
        live = ix.live_columns()
        out["live_columns"] = sorted(live)
        try:
            shared = None if live else await self._probes(conns[ref], ix, id_max, probes)
        except psycopg.Error as e:
            out["verdict"], out["note"] = "error", f"sampling failed: {str(e).splitlines()[0]}"
            return out
        if shared:
            out["probes"] = [list(r[1:]) for r in shared[1]]
        lookups: dict[str, list] = {}
        for n, conn in conns.items():
            d = out["per_db"][n]
            if not present[n]:
                d["note"] = "index missing" if not d["present"] else "index invalid"
                continue
            try:
                sample, chosen = shared or await self._probes(conn, ix, id_max, probes)
                if chosen:
                    d["plan"] = await _explain(conn, lookup, [*chosen[0][1:], id_max])
                found, results = 0, []
                for row in chosen:
                    ids = (await _forced(conn, lookup, [*row[1:], id_max]))[0][0] or []
                    found += row[0] in ids
                    results.append(_hash(ids))
                d["roundtrip"] = {"found": found, "probes": len(chosen)}
                lookups[n] = results
                d["windows"] = await self._windows(conn, ix, chosen[:windows] or sample[:windows], id_max)
                d["distinct"] = await self._distinct(conn, ix, id_max)
            except psycopg.Error as e:
                d["error"] = str(e).splitlines()[0][:300]
        # Cross-database comparison.
        if len(lookups) == 2 and not live:
            a, b = list(lookups)
            same = sum(x == y for x, y in zip(lookups[a], lookups[b]))
            out["cross"]["equality"] = {"matched": same, "probes": len(lookups[a])}
            da, db = out["per_db"][a].get("distinct"), out["per_db"][b].get("distinct")
            if da and db:
                complete = da["complete"] and db["complete"]
                out["cross"]["distinct"] = {
                    "complete": complete,
                    "same_set": (sorted(da["values"]) == sorted(db["values"])) if complete else None,
                    "same_order": da["values"] == db["values"]}
            wa, wb = out["per_db"][a].get("windows"), out["per_db"][b].get("windows")
            # Windows start from the same keys on both sides; compare those both could read.
            pairs = [(x, y) for x, y in zip((wa or {}).get("samples", []), (wb or {}).get("samples", []))
                     if x["rows"] and y["rows"]]
            if pairs:
                out["cross"]["order"] = {"same": all(x["keys"] == y["keys"] for x, y in pairs),
                                         "a": pairs[0][0]["keys"][:10], "b": pairs[0][1]["keys"][:10],
                                         "start": pairs[0][0]["start"]}
        out["verdict"], out["note"] = self._index_verdict(out, ix)
        return out

    async def _probes(self, conn, ix: Index, id_max: int, probes: int) -> tuple[list, list]:
        """(sample, chosen): rows sampled by primary key with their key values as
        text, and up to `probes` of them whose values match at most 2,000 rows,
        so every lookup stays cheap."""
        cols = ", ".join(f"({ix.key(k)})::text AS k{k}" for k in range(len(ix.exprs)))
        sample = await _rows(conn, f"SELECT id, {cols} FROM {ix.qtable} WHERE id = ANY(%s){ix.where_pred()}",
                             [random.sample(range(1, id_max + 1), min(id_max, probes * 6))])
        sample = [r for r in sample if all(v is not None for v in r[1:])]
        random.shuffle(sample)
        eq = " AND ".join(f"{ix.key(k)} = %s::{ix.types[k]}" for k in range(len(ix.exprs)))
        count_q = f"SELECT count(*) FROM (SELECT 1 FROM {ix.qtable} WHERE {eq}{ix.where_pred()} LIMIT 2001) x"
        chosen = []
        for row in sample:
            if len(chosen) >= probes:
                break
            try:
                n = (await _forced(conn, count_q, list(row[1:])))[0][0]
            except psycopg.Error:
                continue
            if n <= 2000:
                chosen.append(row)
        return sample, chosen

    async def _windows(self, conn, ix: Index, starts: list, id_max: int) -> dict:
        """Index-ordered windows vs. the server's own sort of the same rows."""
        nk = len(ix.exprs)
        # Aliased: a bare name in ORDER BY would otherwise bind to the ::text output column.
        cols = ", ".join(f"({ix.key(k)})::text AS k{k}" for k in range(nk))
        if nk == 1 and ix.opcs[0].endswith("pattern_ops"):
            cond = f"{ix.key(0)} ~>=~ %s::{ix.types[0]}"
        else:
            cond = f"({', '.join(ix.key(k) for k in range(nk))}) >= ({', '.join(f'%s::{t}' for t in ix.types)})"
        order = ", ".join(ix.order(k) for k in range(nk))
        # Seeded rows only: rows the load test inserts would shift the windows.
        q = (f"SELECT {cols} FROM {ix.qtable} WHERE {cond}{ix.where_pred()} AND id <= {int(id_max)} "
             f"ORDER BY {order} LIMIT 200")
        plan = await _explain(conn, q, list(starts[0][1:]), no_sort=True) if starts else None
        ok_all, samples = True, []
        for s in starts:
            rows = await _forced(conn, q, list(s[1:]), no_sort=True)
            if not rows:  # keep the slot so both databases' samples line up by start key
                samples.append({"start": list(s[1:]), "rows": 0, "ok": True, "keys": []})
                continue
            arrays = [[r[k] for r in rows] for k in range(nk)]
            u_cols = ", ".join(f"c{k}" for k in range(nk))
            u_args = ", ".join(f"%s::text[]::{t}[]" for t in ix.types)
            u_order = ", ".join(ix.order(k, f'c{k}' + (f' COLLATE "{ix.colls[k]}"' if ix.colls[k] and ix.colls[k] != "default" else ""))
                                for k in range(nk))
            check = (f"SELECT array_agg(o ORDER BY {u_order}, o) FROM unnest({u_args}) WITH ORDINALITY u({u_cols}, o)")
            async with conn.transaction():
                await conn.execute("SET LOCAL enable_sort = on")
                ordered = (await _rows(conn, check, arrays))[0][0]
            ok = list(ordered) == list(range(1, len(rows) + 1))
            ok_all &= ok
            samples.append({"start": list(s[1:]), "rows": len(rows), "ok": ok,
                            "keys": [r[0] if nk == 1 else list(r) for r in rows[:12]]})
        return {"ok": ok_all, "checked": len(samples), "plan": plan, "samples": samples}

    async def _distinct(self, conn, ix: Index, id_max: int, limit: int = 60) -> dict:
        """The first distinct values of the leading key among seeded rows, read in
        index order with a loose index scan (one index probe per value), checked
        against the server's own sort."""
        k, order = ix.key(0), ix.order(0)
        pred = f"{ix.where_pred()} AND id <= {int(id_max)}"
        gt = "~>~" if ix.opcs[0].endswith("pattern_ops") else ">"
        q = (f"WITH RECURSIVE r(v, n) AS ("
             f"(SELECT {k}, 1 FROM {ix.qtable} WHERE {k} IS NOT NULL{pred} ORDER BY {order} LIMIT 1) "
             f"UNION ALL SELECT (SELECT {k} FROM {ix.qtable} WHERE {k} {gt} r.v{pred} ORDER BY {order} LIMIT 1), n + 1 "
             f"FROM r WHERE r.v IS NOT NULL AND n <= {limit}) "
             f"SELECT v::text FROM r WHERE v IS NOT NULL")
        plan = await _explain(conn, q, no_sort=True)
        vals = [r[0] for r in await _forced(conn, q, no_sort=True)]
        complete = len(vals) <= limit
        vals = vals[:limit]
        coll = f' COLLATE "{ix.colls[0]}"' if ix.colls[0] and ix.colls[0] != "default" else ""
        check = (f"SELECT array_agg(o ORDER BY {ix.order(0, 'v' + coll)}, o) "
                 f"FROM unnest(%s::text[]::{ix.types[0]}[]) WITH ORDINALITY u(v, o)")
        async with conn.transaction():
            await conn.execute("SET LOCAL enable_sort = on")
            ordered = (await _rows(conn, check, [vals]))[0][0] or []
        return {"values": vals, "complete": complete, "ok": list(ordered) == list(range(1, len(vals) + 1)),
                "plan": plan}

    def _index_verdict(self, out: dict, ix: Index) -> tuple[str, str]:
        problems, notes = [], []
        if out.get("live_columns") and len(out["per_db"]) == 2:
            notes.append(f"keyed on {', '.join(out['live_columns'])}, which the load test updates, so it's checked "
                         f"on each database with that database's own rows and not compared across")
        for n, d in out["per_db"].items():
            lbl = self.targets[n].label
            if d.get("error"):
                problems.append(f"{lbl}: {d['error']}")
            elif d.get("note"):
                notes.append(f"{lbl}: {d['note']}")
            else:
                w, rt, dv = d.get("windows") or {}, d.get("roundtrip") or {}, d.get("distinct") or {}
                if (w and not w["ok"]) or (dv and not dv["ok"]):
                    problems.append(f"{lbl}: index order disagrees with the server's collation")
                if rt and not rt["probes"]:
                    notes.append(f"{lbl}: no equality probes (every sampled value matches over 2,000 rows); "
                                 f"order and distinct-value checks only")
                if rt and rt["found"] < rt["probes"]:
                    problems.append(f"{lbl}: {rt['probes'] - rt['found']} sampled rows not found through the index")
                plan = d.get("plan") or {}
                if plan and not any(ix.name in u for u in plan.get("uses", [])):
                    notes.append(f"{lbl}: planner didn't use the index for the lookup")
        eqc = out["cross"].get("equality")
        if eqc and eqc["matched"] < eqc["probes"]:
            problems.append(f"equality lookups differ for {eqc['probes'] - eqc['matched']} of {eqc['probes']} probes")
        dc = out["cross"].get("distinct")
        if dc and dc["same_set"] is False:
            problems.append("the databases have different distinct values")
        oc = out["cross"].get("order")
        if dc and not dc["same_order"]:
            oc = oc or {"same": False}
            oc = {**oc, "same": False}
        if oc and not oc["same"]:
            if ix.kind == "collation":
                notes.append("ordered results differ between the databases: expected, the collations differ")
            else:
                problems.append(f"ordered results differ through a {ix.kind} index, which should be byte order on both")
        if problems:
            return "fail", "; ".join(problems + notes)
        if any("missing" in x or "invalid" in x for x in notes):
            return "incomplete", "; ".join(notes)
        if oc and not oc["same"]:
            return "expected", "; ".join(notes)
        return "pass", "; ".join(notes)

    # -------------------------------------------- collation-sensitive SQL
    async def _queries(self, conns: dict, smax: dict) -> list[dict]:
        um = smax.get("users") or 1
        lo = max(1, um // 3)
        hi = min(um, lo + 50_000)
        checks = [
            ("Range: full_name between 'M' and 'N' (default collation)", "differs-ok",
             "SELECT count(*), md5(string_agg(id::text, ',' ORDER BY id)) FROM users "
             "WHERE id BETWEEN %s AND %s AND full_name >= 'M' AND full_name < 'N'"),
            ("Range: same, COLLATE \"C\"", "match",
             "SELECT count(*), md5(string_agg(id::text, ',' ORDER BY id)) FROM users "
             "WHERE id BETWEEN %s AND %s AND full_name COLLATE \"C\" >= 'M' AND full_name COLLATE \"C\" < 'N'"),
            ("min/max(full_name) in an id window", "differs-ok",
             "SELECT min(full_name), max(full_name) FROM users WHERE id BETWEEN %s AND %s"),
            ("min/max(full_name COLLATE \"C\")", "match",
             "SELECT min(full_name COLLATE \"C\"), max(full_name COLLATE \"C\") FROM users WHERE id BETWEEN %s AND %s"),
            ("First 10 names in ORDER BY full_name", "differs-ok",
             "SELECT array_agg(full_name ORDER BY full_name, id) FROM (SELECT full_name, id FROM users "
             "WHERE id BETWEEN %s AND %s ORDER BY full_name, id LIMIT 10) x"),
            ("Distinct names (equality only)", "match",
             "SELECT count(DISTINCT full_name) FROM users WHERE id BETWEEN %s AND %s"),
            ("GROUP BY city: groups and counts", "match",
             "SELECT md5(string_agg(city || ':' || n, ',' ORDER BY city COLLATE \"C\")) FROM "
             "(SELECT city, count(*) n FROM stores WHERE id <= %s GROUP BY city) x WHERE %s > 0"),
            ("lower(email) in an id window (LC_CTYPE case mapping)", "match",
             "SELECT md5(string_agg(lower(email), ',' ORDER BY id)) FROM users WHERE id BETWEEN %s AND %s"),
            ("upper(full_name) in an id window", "match",
             "SELECT md5(string_agg(upper(full_name), ',' ORDER BY id)) FROM users WHERE id BETWEEN %s AND %s"),
            ("lower(title) LIKE 'cr%' (text_pattern_ops)", "match",
             "SELECT count(*), md5(string_agg(id::text, ',' ORDER BY id)) FROM products "
             "WHERE lower(title) LIKE 'cr%%' AND id <= %s AND %s > 0"),
            ("ILIKE '%straße%' / '%STRASSE%' on product titles", "match",
             "SELECT count(*) FILTER (WHERE title ILIKE '%%straße%%'), count(*) FILTER (WHERE title ILIKE '%%STRASSE%%') "
             "FROM products WHERE id <= %s AND %s > 0"),
        ]
        out = []
        for label, expect, q in checks:
            params = [lo, hi]
            if "stores" in q:
                params = [smax.get("stores") or 0, 1]
            if "products" in q:
                params = [smax.get("products") or 0, 1]
            r = {"label": label, "sql": q.replace("%%", "%"), "expect": expect, "results": {}}
            for n, conn in conns.items():
                try:
                    async with conn.transaction():
                        await conn.execute("SET TRANSACTION READ ONLY")
                        await conn.execute("SET LOCAL statement_timeout = '20s'")
                        row = await _one(conn, q, params)
                    r["results"][n] = [_jsonable(v) for v in row]
                except psycopg.Error as e:
                    r["results"][n] = {"error": str(e).splitlines()[0][:200]}
            vals = list(r["results"].values())
            if len(vals) == 2 and not any(isinstance(v, dict) for v in vals):
                same = vals[0] == vals[1]
                r["verdict"] = ("pass" if same else "fail") if expect == "match" else (
                    "pass" if same else "expected")
            else:
                r["verdict"] = "error" if any(isinstance(v, dict) for v in vals) else "single"
            out.append(r)
        return out

    # -------------------------------------------------------------- parity
    async def _parity(self, conns: dict, smax: dict, windows: int = 3, width: int = 500) -> list[dict]:
        out = []
        a, b = list(conns)
        for table, key in PARITY:
            top = smax.get(PARITY_MAX_KEY.get(table, table)) or 0
            if table == "regions":
                top = 100
            if not top:
                continue
            res = {"table": table, "windows": [], "matched": 0}
            for _ in range(windows):
                lo = random.randint(1, max(1, top - width))
                hi = min(top, lo + width - 1)
                # Byte order, so the hash doesn't depend on either collation.
                q = sql.SQL("SELECT count(*), md5(coalesce(string_agg(t::text, '|' ORDER BY t::text COLLATE \"C\"), ''))"
                            " FROM {} t WHERE {} BETWEEN %s AND %s").format(sql.Identifier(table), sql.Identifier(key))
                got = {}
                for n in (a, b):
                    try:
                        async with conns[n].transaction():
                            await conns[n].execute("SET TRANSACTION READ ONLY")
                            await conns[n].execute("SET LOCAL statement_timeout = '20s'")
                            got[n] = list(await _one(conns[n], q, [lo, hi]))
                    except psycopg.Error as e:
                        got[n] = {"error": str(e).splitlines()[0][:200]}
                same = got[a] == got[b] and not isinstance(got[a], dict)
                res["matched"] += same
                res["windows"].append({"from": lo, "to": hi, "same": same,
                                       **{n: (g if isinstance(g, dict) else {"rows": g[0], "md5": g[1][:12]})
                                          for n, g in got.items()}})
            res["verdict"] = "pass" if res["matched"] == len(res["windows"]) else "mismatch"
            out.append(res)
        return out

    def _summary(self, res: dict) -> dict:
        ix = res.get("indexes", [])
        count = lambda v: sum(1 for i in ix if i.get("verdict") == v)  # noqa: E731
        q = res.get("queries", [])
        par = res.get("parity") or []
        eq = [i["cross"]["equality"] for i in ix if i.get("cross", {}).get("equality")]
        return {
            "indexes": {"total": len(ix), "pass": count("pass"), "expected": count("expected"),
                        "fail": count("fail"), "incomplete": count("incomplete"), "skipped": count("skipped"),
                        "error": count("error")},
            "equality_probes": {"matched": sum(e["matched"] for e in eq), "total": sum(e["probes"] for e in eq)},
            "order_checks": {n: {"ok": sum(1 for i in ix for c in ("windows", "distinct")
                                           if ((i["per_db"].get(n) or {}).get(c) or {}).get("ok")),
                                 "checked": sum(1 for i in ix for c in ("windows", "distinct")
                                                if (i["per_db"].get(n) or {}).get(c))}
                             for n in res.get("targets", {})},
            "queries": {"pass": sum(1 for x in q if x.get("verdict") == "pass"),
                        "expected": sum(1 for x in q if x.get("verdict") == "expected"),
                        "fail": sum(1 for x in q if x.get("verdict") == "fail"), "total": len(q)},
            "parity": {"tables": len(par), "matched": sum(1 for p in par if p["verdict"] == "pass")},
        }


def _norm(d: str) -> str:
    """Index definitions minus schema qualification, which differs between hosts."""
    return re.sub(r"\b(public|heroku_ext)\.", "", d)


def _jsonable(v):
    if isinstance(v, (list, tuple)):
        return [_jsonable(x) for x in v]
    if hasattr(v, "isoformat"):
        return v.isoformat()
    if isinstance(v, (int, float, str, bool)) or v is None:
        return v
    return str(v)
