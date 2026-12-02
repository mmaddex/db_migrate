"""The two databases the app talks to, and the parameters queries draw from.

A Target owns two connection pools: one for load traffic, sized by the
concurrency setting, and a small one for stats and validation, so readouts
keep working when the load pool is saturated. Every connection sets
search_path to the load-test schema plus wherever hstore and postgis live
(heroku_ext on Heroku, usually public on Render), so the same SQL runs on
both.

Params holds what queries need to look realistic: the plan and seeded id
ranges from loadtest_meta, current max ids, and samples of real values
(emails, SKUs, names, store locations), refreshed every few minutes.
"""

from __future__ import annotations

import asyncio
import logging
import random
import time
from dataclasses import dataclass, field
from urllib.parse import urlsplit

import psycopg
from psycopg import sql
from psycopg_pool import AsyncConnectionPool

from . import fuzz as F
from .gen import Plan, first_product

log = logging.getLogger("pgload.targets")

EXT_SCHEMAS = ("SELECT DISTINCT n.nspname FROM pg_extension e JOIN pg_namespace n ON n.oid = e.extnamespace "
               "WHERE e.extname IN ('hstore', 'postgis', 'pg_stat_statements') ORDER BY 1")


def redact(url: str) -> str:
    """host:port/db with user, password and query removed."""
    try:
        u = urlsplit(url)
        return f"{u.hostname or '?'}{':' + str(u.port) if u.port else ''}{u.path or ''}"
    except ValueError:
        return "(unparseable URL)"


class Target:
    def __init__(self, name: str, label: str, url: str, *, schema: str, pool_size: int,
                 statement_timeout_ms: int):
        self.name, self.label, self.url, self.schema = name, label, url, schema
        self.display = redact(url)
        self.statement_timeout_ms = statement_timeout_ms
        kw = {"autocommit": True, "connect_timeout": 10}
        self.pool = AsyncConnectionPool(url, min_size=1, max_size=pool_size, open=False, timeout=5,
                                        configure=self._configure_load, name=f"load-{name}",
                                        kwargs={**kw, "application_name": f"pgload-{name}"},
                                        reconnect_timeout=30, max_waiting=0)
        self.admin = AsyncConnectionPool(url, min_size=0, max_size=3, open=False, timeout=15,
                                         configure=self._configure_admin, name=f"admin-{name}",
                                         kwargs={**kw, "application_name": f"pgload-{name}-stats"},
                                         reconnect_timeout=30)
        self.params = Params(self)

    async def _search_path(self, conn: psycopg.AsyncConnection) -> None:
        cur = await conn.execute(EXT_SCHEMAS)
        path = [self.schema] + [r[0] for r in await cur.fetchall() if r[0] != self.schema]
        if "public" not in path:
            path.append("public")
        await conn.execute(sql.SQL("SET search_path TO {}").format(sql.SQL(", ").join(map(sql.Identifier, path))))
        await conn.execute("SET TimeZone = 'UTC'")

    async def _configure_load(self, conn: psycopg.AsyncConnection) -> None:
        await self._search_path(conn)
        await conn.execute(sql.SQL("SET statement_timeout = {}").format(sql.Literal(self.statement_timeout_ms)))
        await conn.execute("SET lock_timeout = '5s'")

    async def _configure_admin(self, conn: psycopg.AsyncConnection) -> None:
        await self._search_path(conn)
        await conn.execute("SET statement_timeout = '60s'")
        # Forced plans in validation carry huge disable costs, which would
        # otherwise trigger JIT compilation on every probe.
        await conn.execute("SET jit = off")
        # Validation and stats must never hold up pg-migrate's cutover, which
        # takes exclusive locks with a 60-second budget.
        await conn.execute("SET lock_timeout = '2s'")
        await conn.execute("SET idle_in_transaction_session_timeout = '30s'")

    async def open(self) -> None:
        await self.pool.open(wait=False)
        await self.admin.open(wait=False)

    async def close(self) -> None:
        await self.pool.close()
        await self.admin.close()

    async def resize(self, size: int) -> None:
        await self.pool.resize(1, max(1, size))

    async def set_statement_timeout(self, ms: int) -> None:
        """Applies to new connections; existing ones are recycled by draining the pool."""
        self.statement_timeout_ms = ms
        await self.pool.drain()


# ------------------------------------------------------------------- params
@dataclass
class Samples:
    loaded_at: float = 0.0
    error: str | None = None
    plan: Plan | None = None
    seeded_max: dict = field(default_factory=dict)
    max_id: dict = field(default_factory=dict)
    emails: list = field(default_factory=list)
    usernames: list = field(default_factory=list)
    names: list = field(default_factory=list)
    skus: list = field(default_factory=list)
    titles: list = field(default_factory=list)
    categories: list = field(default_factory=list)
    stores: list = field(default_factory=list)      # (id, region_id, city, postal, lon, lat, merchant_id)
    regions: list = field(default_factory=list)     # (id, lon, lat)


class Params:
    """Random but realistic query parameters for one target."""

    REFRESH = 180.0
    SAMPLE = 400

    def __init__(self, target: Target):
        self.t = target
        self.s = Samples()
        self._lock = asyncio.Lock()

    @property
    def loading(self) -> bool:
        return self._lock.locked()

    @property
    def ready(self) -> bool:
        return self.s.loaded_at > 0 and self.s.error is None

    async def ensure(self) -> None:
        if time.monotonic() - self.s.loaded_at < self.REFRESH and self.s.loaded_at:
            return
        async with self._lock:
            if time.monotonic() - self.s.loaded_at < self.REFRESH and self.s.loaded_at:
                return
            try:
                self.s = await self._load()
            except Exception as e:  # noqa: BLE001 - shown in the UI
                log.warning("%s: loading samples failed: %s", self.t.name, e)
                self.s.error = str(e).strip().splitlines()[0][:300] if str(e) else type(e).__name__
                self.s.loaded_at = time.monotonic() - self.REFRESH + 15  # retry in 15 s

    async def _load(self) -> Samples:
        s = Samples()
        async with self.t.admin.connection() as conn:
            cur = await conn.execute("SELECT key, value FROM loadtest_meta WHERE key IN ('plan', 'seeded')")
            meta = dict(await cur.fetchall())
            if "plan" not in meta:
                raise RuntimeError("no load-test plan in loadtest_meta: seed this database with loadtest/seed.py")
            s.plan = Plan.from_json(meta["plan"])
            s.seeded_max = (meta.get("seeded") or {}).get("max_id") or {}
            cur = await conn.execute(
                "SELECT (SELECT max(id) FROM users), (SELECT max(id) FROM orders), (SELECT max(id) FROM products), "
                "(SELECT max(id) FROM stores), (SELECT max(id) FROM couriers), (SELECT max(id) FROM merchants)")
            row = await cur.fetchone()
            s.max_id = dict(zip(("users", "orders", "products", "stores", "couriers", "merchants"),
                                [x or 1 for x in row]))
            n = self.SAMPLE
            ids = lambda t: [random.randint(1, s.seeded_max.get(t) or s.max_id[t]) for _ in range(n)]  # noqa: E731
            cur = await conn.execute("SELECT email, username, full_name FROM users WHERE id = ANY(%s)", [ids("users")])
            for e, u, fn in await cur.fetchall():
                s.emails.append(e)
                s.usernames.append(u)
                s.names.append(fn)
            cur = await conn.execute("SELECT sku, title, category FROM products WHERE id = ANY(%s)", [ids("products")])
            for sku, title, cat in await cur.fetchall():
                s.skus.append(sku)
                s.titles.append(title)
                s.categories.append(cat)
            cur = await conn.execute(
                "SELECT id, region_id, city, postal_code, ST_X(location::geometry), ST_Y(location::geometry), "
                "merchant_id FROM stores WHERE id = ANY(%s)", [ids("stores")])
            s.stores = await cur.fetchall()
            cur = await conn.execute("SELECT id, ST_X(center::geometry), ST_Y(center::geometry) FROM regions")
            s.regions = await cur.fetchall()
        if not (s.emails and s.stores and s.regions):
            raise RuntimeError("the load-test tables are empty: seed this database with loadtest/seed.py")
        s.loaded_at = time.monotonic()
        return s

    # ---------------------------------------------------------- values
    def _max(self, t: str) -> int:
        return max(1, self.s.max_id.get(t) or 1)

    def user_id(self) -> int:
        x = random.random()
        return 1 + int(x * x * self._max("users"))

    def order_id(self) -> int:
        return random.randint(1, self._max("orders"))

    def product_id(self) -> int:
        return random.randint(1, self._max("products"))

    def courier_id(self) -> int:
        return random.randint(1, self._max("couriers"))

    def merchant_id(self) -> int:
        return random.randint(1, self._max("merchants"))

    def store(self) -> tuple:
        return random.choice(self.s.stores)

    def store_id(self) -> int:
        return random.randint(1, self._max("stores"))

    def email(self) -> str:
        e = random.choice(self.s.emails)
        r = random.random()
        return e.upper() if r < 0.2 else e.lower() if r < 0.4 else e

    def username(self) -> str:
        return random.choice(self.s.usernames)

    def sku(self) -> str:
        return random.choice(self.s.skus)

    def name_start(self) -> str:
        n = random.choice(self.s.names)
        return n[: random.randint(1, 3)]

    def title_prefix(self) -> str:
        t = random.choice(self.s.titles).lower()
        return t[: random.randint(2, 5)]

    def category(self) -> str:
        return random.choice(self.s.categories or ["grocery"])

    def point(self) -> tuple[float, float]:
        """(lon, lat) near a store, or in a random region."""
        if random.random() < 0.7 and self.s.stores:
            _, _, _, _, lon, lat, _ = random.choice(self.s.stores)
            return lon + random.uniform(-0.03, 0.03), lat + random.uniform(-0.02, 0.02)
        _, lon, lat = random.choice(self.s.regions)
        return lon + random.uniform(-0.15, 0.15), lat + random.uniform(-0.12, 0.12)

    def moment(self):
        """A timestamp inside the seeded range (as epoch seconds, for to_timestamp)."""
        p = self.s.plan
        if not p:
            return time.time() - 86400
        return random.uniform(p.start + 90 * 86400, p.end)

    def hstore_pref(self) -> str:
        return random.choice(["dietary=>vegan", "tier=>gold", "language=>fr", "theme=>dark", "newsletter=>yes",
                              '"preferred name"=>"Zoë"', "dietary=>végétarien", "tier=>platinum"])

    def product_attr_key(self) -> str:
        return random.choice(["color", "size", "origin", "allergens", "organic", "brand", 'weird key"quote'])

    def cuisine(self) -> tuple[str, str]:
        return (random.choice(["thai", "Thaï", "italian", "japanese", "mexican", "nordic", "turkish"]),
                random.choice(["gold", "silver", "bronze"]))

    def tag(self) -> str:
        return random.choice(["vegan", "Vegan", "gluten-free", "spicy", "økologisk", "été", "a,b", "best seller"])

    def coupon(self) -> str:
        return random.choice([c for c in F.COUPONS if c])

    def merchant_products(self, store_id: int, n: int) -> list[int]:
        p = self.s.plan
        if not p:
            return [self.product_id() for _ in range(n)]
        m = (store_id - 1) // p.stores_per_merchant + 1
        if store_id > (self.s.seeded_max.get("stores") or 0):
            m = random.randint(1, p.merchants)
        p0 = first_product(p, m)
        return random.sample(range(p0, p0 + p.products_per_merchant), min(n, p.products_per_merchant))

    def name(self) -> str:
        return f"{random.choice(F.FIRST_NAMES)} {random.choice(F.LAST_NAMES)}"
