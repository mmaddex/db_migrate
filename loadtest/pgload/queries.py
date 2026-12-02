"""The query mix: what each simulated request runs.

Kinds:
  simple   primary-key lookups
  indexed  one btree index: unique, expression (lower/upper), partial,
           text_pattern_ops, composite, INCLUDE, BRIN, GIN on arrays
  text     the same, on collation-sensitive text (names, titles, cities)
  hstore   GIN on hstore: @> and ?
  spatial  GiST on PostGIS geography/geometry: KNN, DWithin, Intersects
  join     multi-table joins, lateral subqueries, aggregates, a view and a
           materialized view
  seq      the tables with no index: full scans, off by default because
           they get slower as the database grows
  write    transactions that insert, update, upsert and delete

Weights are relative. The web UI changes them at runtime.
"""

from __future__ import annotations

import random
import uuid
from dataclasses import dataclass, field
from typing import Awaitable, Callable

import psycopg

from .targets import Params

OPEN_STATUSES = ("pending", "accepted", "preparing", "ready", "en_route")
NEXT_STATUS = {"pending": "accepted", "accepted": "preparing", "preparing": "ready", "ready": "en_route",
               "en_route": "delivered"}


@dataclass
class Query:
    name: str
    label: str
    kind: str
    weight: float
    run: Callable[[psycopg.AsyncConnection, Params], Awaitable[int]]
    sql: str = ""
    indexes: tuple[str, ...] = ()
    write: bool = False
    note: str = ""
    extra: dict = field(default_factory=dict)

    def describe(self) -> dict:
        return {"name": self.name, "label": self.label, "kind": self.kind, "default_weight": self.weight,
                "write": self.write, "indexes": list(self.indexes), "sql": self.sql.strip(), "note": self.note}


def q(name, label, kind, weight, sql_text, params, indexes=(), note=""):
    """A read query: one statement, fetch everything."""

    async def run(conn: psycopg.AsyncConnection, p: Params) -> int:
        cur = await conn.execute(sql_text, params(p))
        return len(await cur.fetchall())

    return Query(name, label, kind, weight, run, sql_text, tuple(indexes), note=note)


def esc_like(s: str) -> str:
    return s.replace("\\", "\\\\").replace("%", "\\%").replace("_", "\\_")


def ts(p: Params):
    return p.moment()


# ------------------------------------------------------------------ reads
READS = [
    q("user_by_id", "User by id", "simple", 10,
      "SELECT id, email, full_name, locale, status FROM users WHERE id = %s",
      lambda p: [p.user_id()], ["users_pkey"]),
    q("order_by_id", "Order by id", "simple", 10,
      "SELECT * FROM orders WHERE id = %s", lambda p: [p.order_id()], ["orders_pkey"]),
    q("inventory_row", "Stock of a product at a store (composite PK)", "simple", 4,
      "SELECT quantity, updated_at FROM inventory WHERE store_id = %s AND product_id = %s",
      lambda p: (lambda s: [s, p.merchant_products(s, 1)[0]])(p.store_id()), ["inventory_pkey"]),
    q("login_email", "Login: user by lower(email)", "indexed", 8,
      "SELECT id, username, status FROM users WHERE lower(email) = lower(%s)",
      lambda p: [p.email()], ["users_email_lower_key"],
      "Expression index; lower() follows the database's LC_CTYPE."),
    q("user_by_username", "User by username (unique)", "text", 4,
      "SELECT id, full_name FROM users WHERE username = %s", lambda p: [p.username()], ["users_username_key"]),
    q("product_by_sku", "Product by SKU (unique)", "text", 6,
      "SELECT id, title, price_cents, attrs FROM products WHERE sku = %s", lambda p: [p.sku()],
      ["products_sku_key"]),
    q("user_orders", "A user's latest orders (composite index)", "indexed", 8,
      "SELECT id, status, placed_at, total_cents FROM orders WHERE user_id = %s ORDER BY placed_at DESC LIMIT 20",
      lambda p: [p.user_id()], ["orders_user_placed_idx"]),
    q("browse_names", "Browse users by name (collation order)", "text", 4,
      "SELECT id, full_name FROM users WHERE full_name >= %s ORDER BY full_name LIMIT 25",
      lambda p: [p.name_start()], ["users_full_name_idx"],
      "Order and range depend on the collation: Heroku and Render can return different pages."),
    q("browse_names_c", "Browse users by name, COLLATE \"C\"", "text", 2,
      'SELECT id, full_name FROM users WHERE full_name COLLATE "C" >= %s ORDER BY full_name COLLATE "C" LIMIT 25',
      lambda p: [p.name_start()], ["users_full_name_c_idx"], "Byte order: identical on every server."),
    q("title_prefix", "Product search: title prefix (text_pattern_ops)", "text", 5,
      "SELECT id, title, price_cents FROM products WHERE lower(title) LIKE %s LIMIT 20",
      lambda p: [esc_like(p.title_prefix()) + "%"], ["products_title_prefix_idx"]),
    q("products_by_title", "Products by exact title", "text", 2,
      "SELECT id, sku FROM products WHERE title = %s LIMIT 50",
      lambda p: [random.choice(p.s.titles)], ["products_title_idx"]),
    q("stores_in_city", "Stores in a city, sorted by name", "text", 3,
      "SELECT id, name, postal_code FROM stores WHERE region_id = %s AND city = %s ORDER BY name LIMIT 50",
      lambda p: (lambda s: [s[1], s[2]])(p.store()), ["stores_region_city_name_idx"]),
    q("postal_prefix", "Stores by postal code prefix", "text", 2,
      "SELECT id, name, postal_code FROM stores WHERE postal_code LIKE %s LIMIT 20",
      lambda p: [esc_like(p.store()[3][:3]) + "%"], ["stores_postal_code_prefix_idx"]),
    q("courier_by_name", "Courier lookup by name", "text", 1,
      "SELECT id, vehicle, region_id FROM couriers WHERE full_name = %s",
      lambda p: [random.choice(p.s.names)], ["couriers_full_name_idx"]),
    q("merchants_by_category", "Merchants in a category, by name", "text", 2,
      "SELECT id, name FROM merchants WHERE category = %s ORDER BY name LIMIT 25",
      lambda p: [random.choice(["grocery", "restaurant", "bakery", "café", "cafe", "Bücher", "books"])],
      ["merchants_category_name_idx"]),
    q("legal_name_prefix", "Merchants by legal-name prefix", "text", 1,
      "SELECT id, legal_name FROM merchants WHERE lower(legal_name) LIKE %s LIMIT 20",
      lambda p: [esc_like(random.choice(["caf", "bä", "ø", "zo", "the", "ün", "łó", "st", "pã", "東京"])) + "%"],
      ["merchants_legal_name_prefix_idx"]),
    q("open_orders", "Open-orders queue (partial index)", "indexed", 3,
      "SELECT id, store_id, status, placed_at FROM orders "
      "WHERE status IN ('pending', 'accepted', 'preparing', 'ready', 'en_route') ORDER BY placed_at LIMIT 50",
      lambda p: [], ["orders_open_idx"]),
    q("hour_revenue", "Revenue in one hour (BRIN on placed_at)", "indexed", 2,
      "SELECT count(*), sum(total_cents) FROM orders "
      "WHERE placed_at >= to_timestamp(%s) AND placed_at < to_timestamp(%s) + interval '1 hour'",
      lambda p: (lambda t: [t, t])(p.moment()), ["orders_placed_brin"]),
    q("coupon_orders", "Orders by coupon, upper() (partial expression index)", "indexed", 1,
      "SELECT id, placed_at FROM orders WHERE upper(coupon_code) = upper(%s) AND coupon_code IS NOT NULL LIMIT 20",
      lambda p: [p.coupon()], ["orders_coupon_idx"]),
    q("low_stock", "Low-stock items at a store (partial index)", "indexed", 2,
      "SELECT product_id, quantity FROM inventory WHERE store_id = %s AND quantity <= reorder_level",
      lambda p: [p.store_id()], ["inventory_low_stock_idx"]),
    q("tagged_products", "Products with a tag (GIN on text[])", "indexed", 2,
      "SELECT id, title FROM products WHERE tags @> ARRAY[%s]::text[] LIMIT 20",
      lambda p: [p.tag()], ["products_tags_gin"]),
    q("users_by_pref", "Users with a preference (hstore @>)", "hstore", 3,
      "SELECT id, full_name FROM users WHERE prefs @> %s::hstore LIMIT 20",
      lambda p: [p.hstore_pref()], ["users_prefs_gin"]),
    q("products_with_attr", "Products having an attribute (hstore ?)", "hstore", 3,
      "SELECT id, title, attrs -> %s FROM products WHERE attrs ? %s LIMIT 20",
      lambda p: (lambda k: [k, k])(p.product_attr_key()), ["products_attrs_gin"]),
    q("merchants_by_attrs", "Merchants by cuisine and tier (hstore @> hstore())", "hstore", 2,
      "SELECT id, name FROM merchants WHERE attrs @> hstore(ARRAY['cuisine', 'tier'], ARRAY[%s, %s]) "
      "ORDER BY name LIMIT 20", lambda p: list(p.cuisine()), ["merchants_attrs_gin"]),
    q("orders_by_meta", "Orders from a channel and experiment (hstore @>)", "hstore", 1,
      "SELECT id, placed_at FROM orders WHERE meta @> %s::hstore LIMIT 20",
      lambda p: [f"channel=>{random.choice(['ios', 'android', 'Web', 'api'])}, experiment=>{random.choice('AB')}"],
      ["orders_meta_gin"]),
    q("nearest_stores", "Nearest open stores (GiST KNN on geography)", "spatial", 6,
      "SELECT id, name, round(ST_Distance(location, q.p)::numeric) AS meters "
      "FROM stores, (SELECT ST_SetSRID(ST_MakePoint(%s, %s), 4326)::geography AS p) q "
      "WHERE is_open ORDER BY location <-> q.p LIMIT 10",
      lambda p: list(p.point()), ["stores_location_gist"]),
    q("zones_at_point", "Delivery zones covering a point (GiST, ST_Intersects)", "spatial", 4,
      "SELECT id, store_id, fee_cents FROM delivery_zones "
      "WHERE ST_Intersects(zone, ST_SetSRID(ST_MakePoint(%s, %s), 4326)) ORDER BY fee_cents, id LIMIT 20",
      lambda p: list(p.point()), ["delivery_zones_zone_gist"]),
    q("orders_near", "Orders delivered within 300 m (ST_DWithin)", "spatial", 2,
      "SELECT id, placed_at FROM orders "
      "WHERE ST_DWithin(delivery_point, ST_SetSRID(ST_MakePoint(%s, %s), 4326)::geography, 300) LIMIT 20",
      lambda p: list(p.point()), ["orders_delivery_point_gist"]),
    q("region_at_point", "Region containing a point (multipolygon)", "spatial", 1,
      "SELECT id, name FROM regions WHERE ST_Contains(boundary, ST_SetSRID(ST_MakePoint(%s, %s), 4326))",
      lambda p: list(p.point()), ["regions_boundary_gist"]),
    q("couriers_near", "Couriers near a point (GiST KNN)", "spatial", 2,
      "SELECT id, full_name FROM couriers, (SELECT ST_SetSRID(ST_MakePoint(%s, %s), 4326)::geography AS p) q "
      "WHERE last_location IS NOT NULL ORDER BY last_location <-> q.p LIMIT 5",
      lambda p: list(p.point()), ["couriers_last_location_gist"]),
    q("order_page", "Order page: 10-table join", "join", 6, """
SELECT o.id, o.status, o.placed_at, o.total_cents, u.full_name, u.email, s.name AS store, m.name AS merchant,
       r.name AS region, oi.line_no, pr.title, oi.quantity, oi.line_total_cents, pay.status AS payment,
       d.status AS delivery, c.full_name AS courier
FROM orders o
JOIN users u ON u.id = o.user_id
JOIN stores s ON s.id = o.store_id
JOIN merchants m ON m.id = s.merchant_id
JOIN regions r ON r.id = s.region_id
JOIN order_items oi ON oi.order_id = o.id
JOIN products pr ON pr.id = oi.product_id
LEFT JOIN LATERAL (SELECT status FROM payments WHERE order_id = o.id ORDER BY id DESC LIMIT 1) pay ON true
LEFT JOIN deliveries d ON d.order_id = o.id
LEFT JOIN couriers c ON c.id = d.courier_id
WHERE o.id = %s
ORDER BY oi.line_no""", lambda p: [p.order_id()],
      ["orders_pkey", "order_items_pkey", "payments_order_idx", "deliveries_order_key"]),
    q("merchant_dashboard", "Merchant dashboard: revenue per store, 30 days", "join", 2, """
SELECT s.id, s.name, count(DISTINCT o.id) AS orders, sum(oi.line_total_cents) AS revenue
FROM stores s
JOIN orders o ON o.store_id = s.id
             AND o.placed_at >= to_timestamp(%s) - interval '30 days' AND o.placed_at < to_timestamp(%s)
JOIN order_items oi ON oi.order_id = o.id
WHERE s.merchant_id = %s
GROUP BY s.id, s.name
ORDER BY revenue DESC NULLS LAST""", lambda p: (lambda t: [t, t, p.merchant_id()])(p.moment()),
      ["stores_merchant_idx", "orders_store_placed_idx", "order_items_pkey"]),
    q("store_top_products", "Top products at a store, 90 days", "join", 2, """
SELECT pr.id, pr.title, sum(oi.quantity) AS qty
FROM orders o
JOIN order_items oi ON oi.order_id = o.id
JOIN products pr ON pr.id = oi.product_id
WHERE o.store_id = %s AND o.placed_at >= to_timestamp(%s) - interval '90 days' AND o.placed_at < to_timestamp(%s)
GROUP BY pr.id, pr.title
ORDER BY qty DESC, pr.title
LIMIT 10""", lambda p: (lambda t: [p.store_id(), t, t])(p.moment()), ["orders_store_placed_idx"]),
    q("courier_report", "Courier performance (deliveries ⋈ orders)", "join", 2, """
SELECT c.id, c.full_name, count(*) AS deliveries,
       avg(extract(epoch FROM d.delivered_at - o.placed_at))::int AS avg_seconds, sum(d.distance_m) AS meters
FROM couriers c
JOIN deliveries d ON d.courier_id = c.id
JOIN orders o ON o.id = d.order_id
WHERE c.id = %s AND d.assigned_at >= to_timestamp(%s) - interval '60 days' AND d.assigned_at < to_timestamp(%s)
GROUP BY c.id, c.full_name""", lambda p: (lambda t: [p.courier_id(), t, t])(p.moment()),
      ["deliveries_courier_assigned_idx"]),
    q("product_page", "Product page: rating, stock, latest reviews", "join", 4, """
SELECT pr.id, pr.title, pr.price_cents, m.name AS merchant,
       (SELECT round(avg(rating), 2) FROM reviews WHERE product_id = pr.id) AS avg_rating,
       (SELECT count(*) FROM reviews WHERE product_id = pr.id) AS n_reviews,
       (SELECT sum(quantity) FROM inventory WHERE product_id = pr.id) AS stock,
       (SELECT json_agg(x) FROM (SELECT r.rating, r.title, u.display_name
                                 FROM reviews r JOIN users u ON u.id = r.user_id
                                 WHERE r.product_id = pr.id ORDER BY r.created_at DESC LIMIT 5) x) AS latest
FROM products pr JOIN merchants m ON m.id = pr.merchant_id
WHERE pr.id = %s""", lambda p: [p.product_id()], ["reviews_product_created_idx", "inventory_product_idx"]),
    q("in_stock_nearby", "In stock nearby: KNN + inventory + products", "join", 3, """
SELECT s.id, s.name, i.quantity, pr.title, round(ST_Distance(s.location, q.p)::numeric) AS meters
FROM (SELECT ST_SetSRID(ST_MakePoint(%s, %s), 4326)::geography AS p) q
CROSS JOIN LATERAL (SELECT id, name, location FROM stores WHERE is_open ORDER BY location <-> q.p LIMIT 30) s
JOIN inventory i ON i.store_id = s.id AND i.quantity > 0
JOIN products pr ON pr.id = i.product_id AND pr.category = %s
ORDER BY meters, pr.title
LIMIT 10""", lambda p: [*p.point(), p.category()], ["stores_location_gist", "inventory_pkey"]),
    q("user_profile", "User profile: order count, spend, favourite store, cart", "join", 3, """
WITH o AS (SELECT store_id, total_cents FROM orders WHERE user_id = %s)
SELECT u.full_name,
       (SELECT count(*) FROM o) AS orders,
       (SELECT sum(total_cents) FROM o) AS spend,
       (SELECT s.name FROM o JOIN stores s ON s.id = o.store_id GROUP BY s.name ORDER BY count(*) DESC, s.name LIMIT 1),
       (SELECT count(*) FROM cart_items WHERE user_id = u.id) AS cart
FROM users u WHERE u.id = %s""", lambda p: (lambda u: [u, u])(p.user_id()),
      ["orders_user_placed_idx", "cart_items_pkey"]),
    q("also_bought", "Customers who bought this also bought (self-join)", "join", 1, """
SELECT oi2.product_id, pr.title, count(*) AS n
FROM order_items oi1
JOIN order_items oi2 ON oi2.order_id = oi1.order_id AND oi2.product_id <> oi1.product_id
JOIN products pr ON pr.id = oi2.product_id
WHERE oi1.product_id = %s
GROUP BY oi2.product_id, pr.title
ORDER BY n DESC, pr.title
LIMIT 10""", lambda p: [p.product_id()], ["order_items_product_idx", "order_items_pkey"]),
    q("region_report", "Region report: matview + view over a 5-way join", "join", 1, """
SELECT r.name, rs.stores, rs.open_stores,
       (SELECT count(*) FROM order_overview v
        WHERE v.region = r.name AND v.placed_at >= to_timestamp(%s) AND v.placed_at < to_timestamp(%s) + interval '10 minutes')
FROM regions r JOIN region_store_stats rs ON rs.region_id = r.id
WHERE r.id = %s""", lambda p: (lambda t: [t, t, random.choice(p.s.regions)[0]])(p.moment()),
      ["region_store_stats_pk", "orders_placed_brin"],
      "Reading the materialized view fails on Render until cutover refreshes it."),
    q("ping_scan", "Courier's last GPS ping (no index: seq scan)", "seq", 0,
      "SELECT recorded_at, ST_AsText(location::geometry) FROM courier_pings WHERE courier_id = %s "
      "ORDER BY recorded_at DESC LIMIT 1", lambda p: [p.courier_id()], [],
      "courier_pings has no index; this reads the whole table."),
    q("sessions_scan", "Sessions of a user (no index: seq scan)", "seq", 0,
      "SELECT count(DISTINCT session_id) FROM page_views WHERE user_id = %s", lambda p: [p.user_id()], [],
      "page_views has no index; this reads the whole table."),
    q("audit_scan", "Audit trail of an order (no index: seq scan)", "seq", 0,
      "SELECT occurred_at, action FROM audit_events WHERE entity = 'order' AND entity_id = %s ORDER BY occurred_at",
      lambda p: [p.order_id()], [], "audit_events has no index; this reads the whole table."),
]


# ----------------------------------------------------------------- writes
async def place_order(conn: psycopg.AsyncConnection, p: Params) -> int:
    store_id, region, _city, _postal, lon, lat, _m = p.store()
    user = p.user_id()
    products = p.merchant_products(store_id, random.randint(1, 4))
    async with conn.transaction():
        cur = await conn.execute(
            "INSERT INTO orders (user_id, store_id, status, placed_at, updated_at, subtotal_cents, delivery_fee_cents,"
            " tip_cents, total_cents, currency, delivery_point, meta)"
            " VALUES (%s, %s, 'pending', now(), now(), 0, %s, %s, 0, 'EUR',"
            " ST_SetSRID(ST_MakePoint(%s, %s), 4326)::geography, hstore(ARRAY['channel', 'source'], ARRAY[%s, 'pgload']))"
            " RETURNING id",
            [user, store_id, random.randint(0, 500), random.randint(0, 600), lon + random.uniform(-0.02, 0.02),
             lat + random.uniform(-0.02, 0.02), random.choice(["ios", "android", "web"])])
        oid = (await cur.fetchone())[0]
        for line, pid in enumerate(products, start=1):
            await conn.execute(
                "INSERT INTO order_items (order_id, line_no, product_id, quantity, unit_price_cents)"
                " SELECT %s, %s, id, %s, price_cents FROM products WHERE id = %s",
                [oid, line, random.randint(1, 3), pid])
        cur = await conn.execute(
            "UPDATE orders o SET subtotal_cents = t.s, total_cents = t.s + o.delivery_fee_cents + o.tip_cents"
            " FROM (SELECT coalesce(sum(line_total_cents), 0) AS s FROM order_items WHERE order_id = %s) t"
            " WHERE o.id = %s RETURNING o.total_cents", [oid, oid])
        total = (await cur.fetchone())[0]
        await conn.execute(
            "INSERT INTO payments (order_id, method, status, amount_cents, processor_ref, created_at, details)"
            " VALUES (%s, %s, 'pending', %s, %s, now(), hstore('source', 'pgload'))",
            [oid, random.choice(["card", "apple_pay", "pix", "paypal"]), total, f"pi_live_{uuid.uuid4().hex}"])
        await conn.execute(
            "INSERT INTO audit_events (occurred_at, actor, action, entity, entity_id, message)"
            " VALUES (now(), %s, 'order.placed', 'order', %s, %s)", [f"user:{user}", oid, f"order {oid} placed"])
    return 1


async def advance_order(conn: psycopg.AsyncConnection, p: Params) -> int:
    async with conn.transaction():
        cur = await conn.execute(
            "SELECT id, status FROM orders WHERE status IN ('pending', 'accepted', 'preparing', 'ready', 'en_route')"
            " ORDER BY placed_at LIMIT 1 OFFSET %s FOR UPDATE SKIP LOCKED", [random.randint(0, 30)])
        row = await cur.fetchone()
        if not row:
            return 0
        oid, status = row
        new = NEXT_STATUS[status]
        await conn.execute("UPDATE orders SET status = %s WHERE id = %s", [new, oid])
        if new == "en_route":
            await conn.execute(
                "INSERT INTO deliveries (order_id, courier_id, status, assigned_at, picked_up_at)"
                " VALUES (%s, %s, 'en_route', now() - interval '5 minutes', now())"
                " ON CONFLICT (order_id) DO UPDATE SET status = 'en_route', picked_up_at = now()",
                [oid, p.courier_id()])
        elif new == "delivered":
            await conn.execute("UPDATE deliveries SET status = 'delivered', delivered_at = now() WHERE order_id = %s",
                               [oid])
            await conn.execute("UPDATE payments SET status = 'captured' WHERE order_id = %s AND status = 'pending'",
                               [oid])
        await conn.execute(
            "INSERT INTO audit_events (occurred_at, actor, action, entity, entity_id, details)"
            " VALUES (now(), 'system', 'order.' || %s, 'order', %s, hstore(ARRAY['old', 'new'], ARRAY[%s, %s]))",
            [new, oid, status, new])
    return 1


async def restock(conn: psycopg.AsyncConnection, p: Params) -> int:
    s = p.store_id()
    cur = await conn.execute(
        "UPDATE inventory SET quantity = greatest(0, quantity + %s), updated_at = now()"
        " WHERE store_id = %s AND product_id = ANY(%s)",
        [random.choice([-3, -2, -1, -1, 5, 20]), s, p.merchant_products(s, 3)])
    return cur.rowcount


async def cart(conn: psycopg.AsyncConnection, p: Params) -> int:
    u = p.user_id()
    if random.random() < 0.7:
        cur = await conn.execute(
            "INSERT INTO cart_items (user_id, product_id, quantity, added_at, options)"
            " VALUES (%s, %s, 1, now(), hstore('note', %s))"
            " ON CONFLICT (user_id, product_id) DO UPDATE SET quantity = cart_items.quantity + 1, added_at = now()",
            [u, p.product_id(), random.choice(["", "sans oignons", "ohne Zwiebeln", "🔥"])])
    else:
        cur = await conn.execute(
            "DELETE FROM cart_items WHERE user_id = %s"
            " AND product_id = (SELECT product_id FROM cart_items WHERE user_id = %s ORDER BY added_at LIMIT 1)",
            [u, u])
    return cur.rowcount


async def courier_ping(conn: psycopg.AsyncConnection, p: Params) -> int:
    c = p.courier_id()
    lon, lat = p.point()
    async with conn.transaction():
        await conn.execute(
            "INSERT INTO courier_pings (courier_id, recorded_at, location, speed_kmh, heading, battery_pct, accuracy_m)"
            " VALUES (%s, now(), ST_SetSRID(ST_MakePoint(%s, %s), 4326)::geography, %s, %s, %s, %s)",
            [c, lon, lat, round(random.uniform(0, 45), 1), random.randint(0, 359), random.randint(5, 100),
             round(random.uniform(3, 30), 1)])
        await conn.execute(
            "UPDATE couriers SET last_location = ST_SetSRID(ST_MakePoint(%s, %s), 4326)::geography,"
            " last_seen_at = now() WHERE id = %s", [lon, lat, c])
    return 1


async def page_view(conn: psycopg.AsyncConnection, p: Params) -> int:
    await conn.execute(
        "INSERT INTO page_views (user_id, session_id, path, referrer, user_agent, ip, props, viewed_at)"
        " VALUES (%s, %s, %s, NULL, 'pgload/1.0', %s, hstore('source', 'pgload'), now())",
        [p.user_id() if random.random() < 0.85 else None, uuid.uuid4(),
         random.choice(["/", "/cart", f"/products/{p.product_id()}", f"/stores/{p.store_id()}", "/search?q=phở"]),
         f"10.{random.randint(0, 255)}.{random.randint(0, 255)}.{random.randint(1, 254)}"])
    return 1


async def signup(conn: psycopg.AsyncConnection, p: Params) -> int:
    name = p.name()
    tag = uuid.uuid4().hex[:12]
    _, lon, lat = random.choice(p.s.regions)
    await conn.execute(
        "INSERT INTO users (email, username, full_name, locale, region_id, home, prefs, status, signup_at)"
        " VALUES (%s, %s, %s, %s, %s, ST_SetSRID(ST_MakePoint(%s, %s), 4326)::geography, hstore('source', 'pgload'),"
        " 'pending', now())",
        [f"Live.User+{tag}@Example.com", f"live_{tag}", name, random.choice(["en-US", "pt-BR", "de-DE", "tr-TR"]),
         random.choice(p.s.regions)[0], lon, lat])
    return 1


async def review(conn: psycopg.AsyncConnection, p: Params) -> int:
    await conn.execute(
        "INSERT INTO reviews (product_id, user_id, rating, title, body, language, created_at)"
        " VALUES (%s, %s, %s, %s, %s, %s, now())",
        [p.product_id(), p.user_id(), random.randint(1, 5), random.choice(["Great", "Très bien", "Meh", "Ölçülü", None]),
         random.choice(["Arrived warm.", "Zoë loved it; Émile didn't.", "Line one.\nLine two.", None]),
         random.choice(["en", "fr", "tr", None])])
    return 1


async def update_prefs(conn: psycopg.AsyncConnection, p: Params) -> int:
    k, v = random.choice([("theme", "dark"), ("theme", "light"), ("newsletter", "no"), ("dietary", "vegan"),
                          ("Straße", "Hauptstraße 1"), ("language", "pt-BR")])
    cur = await conn.execute(
        "UPDATE users SET prefs = coalesce(prefs, ''::hstore) || hstore(%s, %s), last_seen_at = now() WHERE id = %s",
        [k, v, p.user_id()])
    return cur.rowcount


WRITES = [
    Query("place_order", "Place an order (5 inserts + update, one transaction)", "write", 3, place_order,
          "INSERT orders, order_items, payments, audit_events; UPDATE orders", write=True),
    Query("advance_order", "Advance an open order (SKIP LOCKED, upsert delivery)", "write", 3, advance_order,
          "SELECT ... FOR UPDATE SKIP LOCKED; UPDATE orders (trigger); INSERT ... ON CONFLICT deliveries",
          ("orders_open_idx", "deliveries_order_key"), write=True),
    Query("restock", "Adjust stock levels (UPDATE)", "write", 2, restock, "UPDATE inventory", ("inventory_pkey",),
          write=True),
    Query("cart", "Add to / remove from cart (UPSERT / DELETE)", "write", 3, cart,
          "INSERT ... ON CONFLICT DO UPDATE cart_items; DELETE cart_items", ("cart_items_pkey",), write=True),
    Query("courier_ping", "Courier GPS ping (INSERT into a table with no index)", "write", 4, courier_ping,
          "INSERT courier_pings; UPDATE couriers", ("couriers_pkey",), write=True),
    Query("page_view", "Log a page view (INSERT into a table with no index)", "write", 4, page_view,
          "INSERT page_views", write=True),
    Query("signup", "Sign up a user (unique email and username)", "write", 1, signup, "INSERT users",
          ("users_email_lower_key", "users_username_key"), write=True),
    Query("review", "Write a review", "write", 1, review, "INSERT reviews", write=True),
    Query("update_prefs", "Update preferences (hstore ||)", "write", 2, update_prefs, "UPDATE users",
          ("users_pkey",), write=True),
]

ALL: dict[str, Query] = {x.name: x for x in READS + WRITES}
KINDS = ("simple", "indexed", "text", "hstore", "spatial", "join", "seq", "write")
