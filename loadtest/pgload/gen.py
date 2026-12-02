"""Row generators and the sizing plan.

A Plan turns a target size ("500GB") into entity counts. Work is split into
tasks, each driven by one entity, and each task into chunks:

  regions    one chunk: the fixed list of cities in fuzz.REGIONS
  merchants  merchants, their stores, delivery_zones, products, inventory
  users      users, their cart_items and page_views
  couriers   couriers and their courier_pings
  orders     orders, order_items, payments, deliveries, reviews, audit_events

A chunk's rows depend only on (seed, task, chunk), and every cross-table
reference is computed, not looked up: store s belongs to merchant
(s - 1) // stores_per_merchant + 1, merchant m owns products
(m - 1) * products_per_merchant + 1 onwards, a product's price is a hash of
its id. So chunks can be generated in any order, by any number of
processes, and a rerun produces identical rows.

Generators return {table: [line, ...]} in COPY text format, columns in
COLUMNS order.
"""

from __future__ import annotations

import math
import random
from dataclasses import asdict, dataclass, field

from . import fuzz as F
from .fuzz import NULL, esc, h64, hf, pt, ts

COLUMNS: dict[str, tuple[str, ...]] = {
    "regions": ("id", "code", "name", "country", "timezone", "center", "boundary", "attrs"),
    "users": ("id", "email", "username", "full_name", "display_name", "locale", "region_id", "home", "prefs",
              "status", "signup_at", "last_seen_at", "birth_date"),
    "couriers": ("id", "full_name", "vehicle", "region_id", "phone", "last_location", "last_seen_at", "attrs",
                 "hired_on"),
    "merchants": ("id", "name", "legal_name", "category", "tax_id", "attrs", "created_at"),
    "stores": ("id", "merchant_id", "region_id", "name", "street", "city", "postal_code", "location", "opened_on",
               "is_open", "hours", "attrs"),
    "delivery_zones": ("id", "store_id", "name", "fee_cents", "zone"),
    "products": ("id", "merchant_id", "sku", "title", "description", "category", "price_cents", "tags", "attrs",
                 "created_at"),
    "inventory": ("store_id", "product_id", "quantity", "reorder_level", "updated_at"),
    "orders": ("id", "user_id", "store_id", "status", "placed_at", "updated_at", "subtotal_cents",
               "delivery_fee_cents", "tip_cents", "total_cents", "currency", "delivery_point", "coupon_code", "meta",
               "note"),
    "order_items": ("order_id", "line_no", "product_id", "quantity", "unit_price_cents", "options"),
    "payments": ("id", "order_id", "method", "status", "amount_cents", "processor_ref", "created_at", "details"),
    "deliveries": ("id", "order_id", "courier_id", "status", "assigned_at", "picked_up_at", "delivered_at",
                   "distance_m", "route", "proof"),
    "reviews": ("id", "product_id", "user_id", "order_id", "rating", "title", "body", "language", "created_at"),
    "cart_items": ("user_id", "product_id", "quantity", "added_at", "options"),
    "page_views": ("user_id", "session_id", "path", "referrer", "user_agent", "ip", "props", "viewed_at"),
    "courier_pings": ("courier_id", "recorded_at", "location", "speed_kmh", "heading", "battery_pct", "accuracy_m"),
    "audit_events": ("occurred_at", "actor", "action", "entity", "entity_id", "details", "message"),
}
TABLES = tuple(COLUMNS)
NO_INDEX_TABLES = ("page_views", "courier_pings", "audit_events")
# Tables whose id comes from an identity column, for setval after the load.
IDENTITY_TABLES = ("users", "couriers", "merchants", "stores", "delivery_zones", "products", "orders", "payments",
                   "deliveries", "reviews")
TASK_TABLES = {
    "regions": ("regions",),
    "merchants": ("merchants", "stores", "delivery_zones", "products", "inventory"),
    "users": ("users", "cart_items", "page_views"),
    "couriers": ("couriers", "courier_pings"),
    "orders": ("orders", "order_items", "payments", "deliveries", "reviews", "audit_events"),
}
TASKS = tuple(TASK_TABLES)

# On-disk bytes per row, heap plus that table's indexes and TOAST, measured
# on Postgres 16 with loadtest/sql/indexes.sql applied (see README: Sizing).
# They turn --size into row counts; seed.py prints the real size at the end.
BYTES_PER_ROW = {
    "regions": 2300, "users": 525, "couriers": 370, "merchants": 450, "stores": 490, "delivery_zones": 360,
    "products": 420, "inventory": 135, "orders": 390, "order_items": 116, "payments": 265, "deliveries": 346,
    "reviews": 293, "cart_items": 117, "page_views": 183, "courier_pings": 93, "audit_events": 131,
}


# Ratios between entities that --size scales together; seed.py --ratio and
# --shape override them. The rest of the shape is Plan's own fields.
RATIOS = {"orders_per_user": 6.0, "users_per_merchant": 250.0, "users_per_courier": 150.0,
          "pings_per_user": 10.0}


@dataclass
class Plan:
    """Entity counts and shape. Stored in loadtest_meta so a resumed seed and
    the load-test app use exactly the same numbers."""

    users: int
    merchants: int
    couriers: int
    orders: int
    seed: int = 1
    stores_per_merchant: int = 3
    products_per_merchant: int = 40
    zones_per_store: int = 2
    inventory_per_store: int = 24
    max_items_per_order: int = 4
    page_views_per_user: float = 15.0
    cart_items_per_user: float = 0.6
    pings_per_courier: int = 3000
    audit_per_order: float = 1.0
    review_rate: float = 0.15
    start: int = F.unix(2023, 1, 1)
    end: int = F.unix(2026, 12, 1)
    target_bytes: int = 0
    chunk: dict = field(default_factory=dict)
    version: int = 1

    # ---------------------------------------------------------- derived
    @property
    def stores(self) -> int:
        return self.merchants * self.stores_per_merchant

    @property
    def products(self) -> int:
        return self.merchants * self.products_per_merchant

    @property
    def regions(self) -> int:
        return len(F.REGIONS)

    def expected_rows(self) -> dict[str, int]:
        o = self.orders
        delivered_share = 0.93
        return {
            "regions": self.regions,
            "users": self.users,
            "couriers": self.couriers,
            "merchants": self.merchants,
            "stores": self.stores,
            "delivery_zones": self.stores * self.zones_per_store,
            "products": self.products,
            "inventory": self.stores * min(self.inventory_per_store, self.products_per_merchant),
            "orders": o,
            "order_items": int(o * (1 + self.max_items_per_order) / 2),
            "payments": int(o * 1.08),
            "deliveries": int(o * delivered_share),
            "reviews": int(o * self.review_rate * 0.9),
            "cart_items": int(self.users * self.cart_items_per_user),
            "page_views": int(self.users * self.page_views_per_user),
            "courier_pings": self.couriers * self.pings_per_courier,
            "audit_events": int(o * self.audit_per_order),
        }

    def expected_bytes(self) -> dict[str, int]:
        return {t: n * BYTES_PER_ROW[t] for t, n in self.expected_rows().items()}

    def drivers(self, task: str) -> int:
        return {"regions": 1, "merchants": self.merchants, "users": self.users, "couriers": self.couriers,
                "orders": self.orders}[task]

    def chunks(self, task: str) -> int:
        return math.ceil(self.drivers(task) / self.chunk[task])

    def chunk_range(self, task: str, chunk: int) -> range:
        """Driver ids (1-based) in a chunk."""
        size = self.chunk[task]
        return range(chunk * size + 1, min((chunk + 1) * size, self.drivers(task)) + 1)

    def to_json(self) -> dict:
        return asdict(self)

    @classmethod
    def from_json(cls, d: dict) -> "Plan":
        return cls(**{k: v for k, v in d.items() if k in cls.__dataclass_fields__})

    @classmethod
    def for_size(cls, target_bytes: int, *, seed: int = 1, rows_per_chunk: int = 100_000, **shape) -> "Plan":
        """Counts that fill about target_bytes. Everything scales with users."""
        ratios = dict(RATIOS)
        for k in list(shape):
            if k in ratios:
                ratios[k] = float(shape.pop(k))
        probe = cls(users=1_000_000, merchants=0, couriers=0, orders=0, seed=seed, **shape)
        probe.pings_per_courier = max(1, round(ratios["pings_per_user"] * ratios["users_per_courier"]))

        def counts(u: float) -> dict:
            return {"users": max(1, int(u)),
                    "merchants": max(2, int(u / ratios["users_per_merchant"])),
                    "couriers": max(2, int(u / ratios["users_per_courier"])),
                    "orders": max(1, int(u * ratios["orders_per_user"]))}

        def size(u: float) -> int:
            p = cls(**{**probe.to_json(), **counts(u)})
            return sum(p.expected_bytes().values())

        # size(u) is affine in u (fixed regions + per-user), so two probes solve it.
        s0, s1 = size(0), size(1_000_000)
        users = max(1.0, (target_bytes - s0) / max(1, (s1 - s0) / 1_000_000))
        plan = cls(**{**probe.to_json(), **counts(users)})
        plan.target_bytes = int(target_bytes)
        # Chunk sizes: about rows_per_chunk rows per chunk, whatever the driver.
        per_driver = {
            "regions": 1,
            "merchants": 1 + plan.stores_per_merchant * (1 + plan.zones_per_store + min(
                plan.inventory_per_store, plan.products_per_merchant)) + plan.products_per_merchant,
            "users": 1 + plan.cart_items_per_user + plan.page_views_per_user,
            "couriers": 1 + plan.pings_per_courier,
            "orders": 1 + (1 + plan.max_items_per_order) / 2 + 1.08 + 0.93 + plan.review_rate + plan.audit_per_order,
        }
        plan.chunk = {t: 1 if t == "regions" else max(1, int(rows_per_chunk / per_driver[t])) for t in TASKS}
        return plan


# ------------------------------------------------------------ helpers
def _rng(plan: Plan, task: str, chunk: int) -> random.Random:
    return random.Random(f"{plan.seed}:{task}:{chunk}")


def _k(plan: Plan, x: int, salt: int) -> int:
    """Hash input for attribute `salt` of entity x under this plan's seed."""
    return x * 0x100000001B3 + salt * 0x9E37 + plan.seed * 0x632BE59BD9B4E019


def store_region(plan: Plan, s: int) -> int:
    return h64(_k(plan, s, F.S_STORE_REGION)) % len(F.REGIONS)


def store_lonlat(plan: Plan, s: int) -> tuple[float, float]:
    r = F.REGIONS[store_region(plan, s)]
    rad = F.REGION_RADIUS_DEG * 0.8
    lat = r[5] + (hf(_k(plan, s, F.S_STORE_LAT)) * 2 - 1) * rad
    lon = r[4] + (hf(_k(plan, s, F.S_STORE_LON)) * 2 - 1) * rad / max(0.2, math.cos(math.radians(r[5])))
    return lon, lat


def merchant_of_store(plan: Plan, s: int) -> int:
    return (s - 1) // plan.stores_per_merchant + 1


def first_product(plan: Plan, m: int) -> int:
    return (m - 1) * plan.products_per_merchant + 1


def price(plan: Plan, p: int) -> int:
    x = hf(_k(plan, p, F.S_PRICE))
    return 99 + int(x * x * 9900)  # skewed towards cheap


def order_lines(plan: Plan, o: int, store: int) -> list[tuple[int, int, int]]:
    """[(product_id, quantity, unit_price_cents)] for an order."""
    n = 1 + h64(_k(plan, o, F.S_LINES)) % plan.max_items_per_order
    p0 = first_product(plan, merchant_of_store(plan, store))
    out = []
    for line in range(1, n + 1):
        p = p0 + h64(_k(plan, o * 16 + line, F.S_LINE_PRODUCT)) % plan.products_per_merchant
        q = h64(_k(plan, o * 16 + line, F.S_LINE_QTY)) % 10
        out.append((p, 1 if q < 7 else q - 5, price(plan, p)))
    return out


def user_region(plan: Plan, u: int) -> int:
    return h64(_k(plan, u, F.S_USER_REGION)) % len(F.REGIONS)


def _near(r: float, lon: float, lat: float, km: float) -> tuple[float, float]:
    """A point within about km of (lon, lat); r is a function returning [0, 1)."""
    d = km / 111.0
    return (lon + (r() * 2 - 1) * d / max(0.2, math.cos(math.radians(lat))), lat + (r() * 2 - 1) * d)


def _dist_m(lon1: float, lat1: float, lon2: float, lat2: float) -> int:
    x = math.radians(lon2 - lon1) * math.cos(math.radians((lat1 + lat2) / 2))
    y = math.radians(lat2 - lat1)
    return int(math.hypot(x, y) * 6371000)


def _pick(r, seq):
    return seq[int(r() * len(seq))]


def _name(r) -> tuple[str, int, int]:
    """(escaped full name, first index, last index)."""
    fi = int(r() * len(F.E_FIRST))
    li = int(r() * len(F.E_LAST))
    x = r()
    first, last = F.FIRST_NAMES[fi], F.LAST_NAMES[li]
    if x < 0.04:
        name = esc(f"{last}, {first}")
    elif x < 0.07:
        name = esc(f"{first} {last}".upper())
    elif x < 0.10:
        name = esc(f"{first} {last}".lower())
    elif x < 0.12:
        name = esc(f"{first} {'ABCDEFGHJKLMNOPRSTWZ'[int(r() * 20)]}. {last}")
    elif x < 0.13:
        name = esc(f" {first} {last}")  # leading space
    else:
        name = F.E_FIRST[fi] + " " + F.E_LAST[li]
    if r() < 0.1:
        name += _pick(r, F.E_DECOR)
    return name, fi, li


# -------------------------------------------------------------- tasks
def gen_regions(plan: Plan, chunk: int) -> dict[str, list[str]]:
    rows = []
    for i, (code, name, country, tz, lon, lat, alts, _postal) in enumerate(F.REGIONS, start=1):
        wob = [0.8 + 0.4 * hf(_k(plan, i * 8 + j, 0xB0)) for j in range(10)]
        poly = F.polygon(lon, lat, F.REGION_RADIUS_DEG, 10, wob)
        boundary = poly.replace("POLYGON((", "MULTIPOLYGON(((") + ")"
        attrs = ", ".join([F.hstore_pair("currency", F.CURRENCIES.get(country, "EUR")),
                           F.hstore_pair("alt_names", "; ".join(alts)),
                           F.hstore_pair("population_k", str(500 + h64(i) % 20000))])
        rows.append("\t".join((str(i), esc(code), esc(name), country, esc(tz), pt(lon, lat), boundary, attrs)))
    return {"regions": rows}


def gen_merchants(plan: Plan, chunk: int) -> dict[str, list[str]]:
    rnd = _rng(plan, "merchants", chunk)
    r = rnd.random
    out = {t: [] for t in TASK_TABLES["merchants"]}
    M, S, Z, P, I = (out["merchants"], out["stores"], out["delivery_zones"], out["products"], out["inventory"])
    span = plan.end - plan.start
    spm, ppm, zps = plan.stores_per_merchant, plan.products_per_merchant, plan.zones_per_store
    inv_n = min(plan.inventory_per_store, ppm)
    for m in plan.chunk_range("merchants", chunk):
        bi = int(r() * len(F.E_MERCHANT))
        name = F.E_MERCHANT[bi] + _pick(r, F.E_MSUFFIX)
        legal = name + _pick(r, (" Ltd", " GmbH", " S.A.", " Lda.", " AB", " Inc.", " ApS", " sp. z o.o."))
        created = plan.start - int(r() * 3 * 365 * 86400)
        tax = NULL if r() < 0.1 else f"{'PTDEFRBRSEUS'[int(r() * 6) * 2:][:2]}{int(r() * 1e9):09d}"
        M.append("\t".join((str(m), name, legal, _pick(r, F.E_CATEGORIES), tax, F.hstore(r, "merchant"),
                            ts(created))))
        mfold = F.fold(F.MERCHANT_BASES[bi])[:4].upper() or "MRC"
        if r() < 0.2:
            mfold = mfold.lower()
        # products
        p0 = first_product(plan, m)
        for p in range(p0, p0 + ppm):
            title = _pick(r, F.E_PADJ)
            title = (title + " " if title else "") + _pick(r, F.E_PNOUN) + _pick(r, F.E_PSIZE)
            desc = NULL if r() < 0.35 else " ".join(_pick(r, F.E_SENT) for _ in range(1 + int(r() * 4)))
            ntags = int(r() * 4)
            tags = F.esc("{" + ",".join(_pick(r, F.TAG_LITS) for _ in range(ntags)) + "}")
            P.append("\t".join((str(p), str(m), f"{mfold}-{F.base36(p).upper()}", title, desc,
                                _pick(r, F.E_CATEGORIES), str(price(plan, p)), tags, F.hstore(r, "product"),
                                ts(created + int(r() * span)))))
        # stores, their zones and inventory
        for s in range((m - 1) * spm + 1, m * spm + 1):
            ri = store_region(plan, s)
            reg = F.REGIONS[ri]
            lon, lat = store_lonlat(plan, s)
            city = _pick(r, F.E_CITY[ri])
            S.append("\t".join((
                str(s), str(m), str(ri + 1), F.E_MERCHANT[bi] + " " + city + _pick(r, ("", "", " Centro", " Nord", " 2")),
                f"{1 + int(r() * 300)} {_pick(r, F.E_STREETS)}", city, esc(F.postal(reg[7], s)), pt(lon, lat),
                F.date(created + int(r() * span)), "f" if r() < 0.08 else "t", F.hstore(r, "hours"),
                F.hstore(r, "store"))))
            for k in range(zps):
                zid = (s - 1) * zps + k + 1
                rad = 0.015 + 0.03 * k + 0.01 * r()
                wob = [0.7 + 0.6 * r() for _ in range(8)]
                Z.append("\t".join((str(zid), str(s), esc(("Zone A", "Zona B", "Zone C – outer", "Zöne D")[k % 4]),
                                    str(99 + int(r() * 400) + 150 * k), F.polygon(lon, lat, rad, 8, wob))))
            for j in sorted(rnd.sample(range(ppm), inv_n)):
                q = int(r() * 200)
                I.append(f"{s}\t{p0 + j}\t{q}\t{5 + int(r() * 20)}\t{ts(plan.end - int(r() * 30 * 86400))}")
    return out


def gen_users(plan: Plan, chunk: int) -> dict[str, list[str]]:
    rnd = _rng(plan, "users", chunk)
    r = rnd.random
    out = {t: [] for t in TASK_TABLES["users"]}
    U, C, V = out["users"], out["cart_items"], out["page_views"]
    span = plan.end - plan.start
    n_users, n_products, n_stores, n_orders = plan.users, plan.products, plan.stores, plan.orders
    pv_avg, cart_avg = plan.page_views_per_user, plan.cart_items_per_user
    for u in plan.chunk_range("users", chunk):
        ri = user_region(plan, u)
        reg = F.REGIONS[ri]
        full, fi, li = _name(r)
        x = r()
        if x < 0.03:  # unicode local part, mixed case
            local = esc(f"{F.FIRST_NAMES[fi]}.{F.LAST_NAMES[li]}".replace(" ", "").replace("'", ""))
        else:
            local = F.FOLD_FIRST[fi] + "." + F.FOLD_LAST[li]
            if x < 0.4:
                local = local.title()
            elif x < 0.45:
                local = local.upper()
        email = f"{local}+{u}@{_pick(r, F.E_DOMAINS)}"
        uname = F.FOLD_FIRST[fi][:12] + "_" + F.base36(u)
        if r() < 0.3:
            uname = uname.capitalize()
        signup = plan.start + int((u - 1) / n_users * span * 0.95) + int(r() * 86400)
        seen = NULL if r() < 0.05 else ts(signup + int(r() * (plan.end - signup)))
        display = NULL if r() < 0.3 else (full if r() < 0.7 else esc(F.FIRST_NAMES[fi]) + _pick(r, ("", " 🙂", "!", "_", " ★")))
        home = NULL if r() < 0.05 else pt(*_near(r, reg[4], reg[5], 18))
        birth = NULL if r() < 0.2 else F.date(F.unix(1940, 1, 1) + int(r() * 68 * 365 * 86400))
        U.append("\t".join((str(u), email, uname, full, display, _pick(r, F.E_LOCALES), str(ri + 1), home,
                            F.hstore(r, "user"), _pick(r, F.USER_STATUS), ts(signup), seen, birth)))
        if r() < cart_avg / 2.5:
            k = 1 + int(r() * 4)
            for p in sorted({1 + int(r() * n_products) for _ in range(k)}):
                C.append(f"{u}\t{p}\t{1 + int(r() * 3)}\t{ts(plan.end - int(r() * 14 * 86400))}\t"
                         f"{F.hstore(r, 'options', 2, 0.6)}")
        n = int(r() * 2 * pv_avg + 0.5)
        if n:
            sess = rnd.getrandbits(128)
            t = signup
            for _ in range(n):
                if r() < 0.25:
                    sess = rnd.getrandbits(128)
                t += int(r() * (plan.end - t) / 4)
                path = _pick(r, F.PATHS)
                if "{}" in path:
                    path = path.format(1 + int(r() * (n_products if "products" in path else
                                                      n_stores if "stores" in path else n_orders)))
                if r() < 0.5:
                    ip = f"{int(r() * 223) + 1}.{int(r() * 256)}.{int(r() * 256)}.{int(r() * 256)}"
                else:
                    ip = f"2001:db8:{int(r() * 65536):x}::{int(r() * 65536):x}"
                V.append("\t".join((NULL if r() < 0.15 else str(u), f"{sess:032x}", esc(path),
                                    _pick(r, F.E_REFERRERS), _pick(r, F.E_UA), ip,
                                    F.hstore(r, "page", 2, 0.5), ts(t))))
    return out


def gen_couriers(plan: Plan, chunk: int) -> dict[str, list[str]]:
    rnd = _rng(plan, "couriers", chunk)
    r = rnd.random
    out = {t: [] for t in TASK_TABLES["couriers"]}
    C, P = out["couriers"], out["courier_pings"]
    span = plan.end - plan.start
    for c in plan.chunk_range("couriers", chunk):
        ri = h64(_k(plan, c, F.S_COURIER_REGION)) % len(F.REGIONS)
        reg = F.REGIONS[ri]
        full, _, _ = _name(r)
        hired = plan.start + int(r() * span * 0.8)
        lon, lat = _near(r, reg[4], reg[5], 15)
        n = int(plan.pings_per_courier * (0.5 + r()))
        t = hired
        step = max(1, (plan.end - hired) // max(1, n))
        lines = []
        for _ in range(n):
            t += int(step * (0.5 + r()))
            lon += (r() - 0.5) * 0.004
            lat += (r() - 0.5) * 0.003
            if abs(lat - reg[5]) > F.REGION_RADIUS_DEG:
                lat = reg[5]
            if abs(lon - reg[4]) > F.REGION_RADIUS_DEG * 2:
                lon = reg[4]
            lines.append(f"{c}\t{ts(t)}\tSRID=4326;POINT({lon:.6f} {lat:.6f})\t{r() * 45:.1f}\t{int(r() * 360)}\t"
                         f"{int(r() * 100)}\t{3 + r() * 30:.1f}")
        P.extend(lines)
        phone = NULL if r() < 0.1 else f"+{1 + int(r() * 98)} {int(r() * 1e9):09d}"
        C.append("\t".join((str(c), full, _pick(r, F.E_VEHICLES), str(ri + 1), phone,
                            pt(lon, lat) if n else NULL, ts(t) if n else NULL, F.hstore(r, "courier"),
                            F.date(hired))))
    return out


OPEN = ("pending", "accepted", "preparing", "ready", "en_route")


def gen_orders(plan: Plan, chunk: int) -> dict[str, list[str]]:
    rnd = _rng(plan, "orders", chunk)
    r = rnd.random
    out = {t: [] for t in TASK_TABLES["orders"]}
    O, I, P, D, R, A = (out[t] for t in TASK_TABLES["orders"])
    span = plan.end - plan.start
    n_orders, n_users, n_stores, n_couriers = plan.orders, plan.users, plan.stores, plan.couriers
    open_from = int(n_orders * 0.995)
    for o in plan.chunk_range("orders", chunk):
        x = r()
        user = 1 + int(x * x * n_users)  # low ids order more
        store = 1 + int(r() * n_stores)
        slon, slat = store_lonlat(plan, store)
        country = F.REGIONS[store_region(plan, store)][2]
        placed = plan.start + int((o - 1) / n_orders * span) + int(r() * 3600)
        if o > open_from:
            status = OPEN[int(r() * len(OPEN))] if r() < 0.8 else "delivered"
        else:
            y = r()
            status = "delivered" if y < 0.9 else "cancelled" if y < 0.98 else "refunded"
        lines = order_lines(plan, o, store)
        subtotal = sum(q * up for _, q, up in lines)
        fee = 0 if r() < 0.15 else 99 + int(r() * 500)
        tip = 0 if r() < 0.4 else int(r() * 800)
        total = subtotal + fee + tip
        dlon, dlat = _near(r, slon, slat, 6)
        updated = placed + int(r() * 7200)
        coupon = _pick(r, F.E_COUPONS)
        note = NULL if r() < 0.7 else " ".join(_pick(r, F.E_SENT) for _ in range(1 + int(r() * 2)))
        O.append("\t".join((str(o), str(user), str(store), status, ts(placed), ts(updated), str(subtotal),
                            str(fee), str(tip), str(total), F.CURRENCIES.get(country, "EUR"),
                            NULL if r() < 0.02 else pt(dlon, dlat), coupon, F.hstore(r, "order"), note)))
        for ln, (p, q, up) in enumerate(lines, start=1):
            I.append(f"{o}\t{ln}\t{p}\t{q}\t{up}\t{F.hstore(r, 'options', 2, 0.7)}")
        # payments: one, sometimes a failed attempt first
        pid = 2 * o - 1
        if r() < 0.08:
            P.append("\t".join((str(pid), str(o), _pick(r, F.PAY_METHODS), "failed", str(total),
                                f"pi_{F.base36(h64(pid))}_{F.base36(pid)}", ts(placed + 5), F.hstore(r, "payment"))))
            pid += 1
        pstatus = {"cancelled": "voided", "refunded": "refunded"}.get(status, "pending" if status == "pending" else "captured")
        P.append("\t".join((str(pid), str(o), _pick(r, F.PAY_METHODS), pstatus, str(total),
                            f"pi_{F.base36(h64(pid))}_{F.base36(pid)}", ts(placed + 30), F.hstore(r, "payment"))))
        # delivery
        if status in ("delivered", "en_route", "refunded", "ready"):
            assigned = placed + 120 + int(r() * 900)
            picked = NULL if status == "ready" else ts(assigned + 300 + int(r() * 1500))
            done = ts(assigned + 900 + int(r() * 2700)) if status in ("delivered", "refunded") else NULL
            pts = [(slon, slat)]
            for k in range(1 + int(r() * 3)):
                f = (k + 1) / 5
                pts.append((slon + (dlon - slon) * f + (r() - 0.5) * 0.004, slat + (dlat - slat) * f + (r() - 0.5) * 0.004))
            pts.append((dlon, dlat))
            route = "SRID=4326;LINESTRING(" + ",".join(f"{a:.6f} {b:.6f}" for a, b in pts) + ")"
            dist = int(sum(_dist_m(*pts[i], *pts[i + 1]) for i in range(len(pts) - 1)))
            D.append("\t".join((str(o), str(o), str(1 + int(r() * n_couriers)),
                                "delivered" if status == "refunded" else status, ts(assigned), picked, done,
                                str(dist), route, F.hstore(r, "proof", 3, 0.3))))
            if status == "delivered" and r() < plan.review_rate:
                rating = 1 + int(r() ** 0.5 * 5)
                body = NULL if r() < 0.15 else " ".join(_pick(r, F.E_SENT) for _ in range(1 + int(r() * 12)))
                R.append("\t".join((str(o), str(lines[0][0]), str(user), str(o) if r() < 0.95 else NULL,
                                    str(min(rating, 5)), _pick(r, F.E_RTITLE), body, _pick(r, F.E_RLANG),
                                    ts(placed + 3600 + int(r() * 7 * 86400)))))
        # audit trail
        n = int(r() * 2 * plan.audit_per_order + 0.5)
        for k in range(n):
            act = _pick(r, F.AUDIT_ACTIONS)
            actor = f"user:{user}" if act.startswith(("order", "user")) else "system" if r() < 0.7 else "ops:Zoë"
            A.append("\t".join((ts(placed + k * 60 + int(r() * 60)), esc(actor), act, "order", str(o),
                                F.hstore(r, "audit", 3, 0.2),
                                NULL if r() < 0.5 else esc(f"{act} for order {o} → {status}"))))
    return out


GENERATORS = {"regions": gen_regions, "merchants": gen_merchants, "users": gen_users, "couriers": gen_couriers,
              "orders": gen_orders}


def generate(plan: Plan, task: str, chunk: int) -> dict[str, list[str]]:
    return GENERATORS[task](plan, chunk)
