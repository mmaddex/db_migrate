-- loadtest/sql/indexes.sql
--
-- Keys, indexes, foreign keys and views for tables.sql, added after the bulk
-- load. seed.py runs the stages in order, and the statements inside a stage
-- in parallel (--workers) unless the stage is marked (serial). Every
-- statement is safe to run again: seed.py skips a constraint that already
-- exists, and the indexes say IF NOT EXISTS.
--
-- Rules for this file (seed.py parses it): one statement per `;` at the end
-- of a line, no dollar quoting, and a `-- stage: <name>` line before each
-- stage.
--
-- page_views, courier_pings and audit_events get nothing here, on purpose.

-- stage: primary keys
ALTER TABLE regions        ADD CONSTRAINT regions_pkey        PRIMARY KEY (id);
ALTER TABLE regions        ADD CONSTRAINT regions_code_key    UNIQUE (code);
ALTER TABLE users          ADD CONSTRAINT users_pkey          PRIMARY KEY (id);
ALTER TABLE couriers       ADD CONSTRAINT couriers_pkey       PRIMARY KEY (id);
ALTER TABLE merchants      ADD CONSTRAINT merchants_pkey      PRIMARY KEY (id);
ALTER TABLE stores         ADD CONSTRAINT stores_pkey         PRIMARY KEY (id);
ALTER TABLE delivery_zones ADD CONSTRAINT delivery_zones_pkey PRIMARY KEY (id);
ALTER TABLE products       ADD CONSTRAINT products_pkey       PRIMARY KEY (id);
ALTER TABLE inventory      ADD CONSTRAINT inventory_pkey      PRIMARY KEY (store_id, product_id);
ALTER TABLE orders         ADD CONSTRAINT orders_pkey         PRIMARY KEY (id);
ALTER TABLE order_items    ADD CONSTRAINT order_items_pkey    PRIMARY KEY (order_id, line_no);
ALTER TABLE payments       ADD CONSTRAINT payments_pkey       PRIMARY KEY (id);
ALTER TABLE deliveries     ADD CONSTRAINT deliveries_pkey     PRIMARY KEY (id);
ALTER TABLE reviews        ADD CONSTRAINT reviews_pkey        PRIMARY KEY (id);
ALTER TABLE cart_items     ADD CONSTRAINT cart_items_pkey     PRIMARY KEY (user_id, product_id);

-- stage: indexes
-- regions
CREATE INDEX IF NOT EXISTS regions_name_idx            ON regions (name);
CREATE INDEX IF NOT EXISTS regions_boundary_gist       ON regions USING gist (boundary);
-- users: the collation showcase. The same column under the database's
-- collation, under "C" (byte order, identical everywhere), and through
-- lower(), whose result depends on the database's LC_CTYPE.
CREATE UNIQUE INDEX IF NOT EXISTS users_email_lower_key ON users (lower(email));
CREATE UNIQUE INDEX IF NOT EXISTS users_username_key   ON users (username);
CREATE INDEX IF NOT EXISTS users_full_name_idx         ON users (full_name);
CREATE INDEX IF NOT EXISTS users_full_name_c_idx       ON users (full_name COLLATE "C");
CREATE INDEX IF NOT EXISTS users_region_signup_idx     ON users (region_id, signup_at DESC);
CREATE INDEX IF NOT EXISTS users_home_gist             ON users USING gist (home);
CREATE INDEX IF NOT EXISTS users_prefs_gin             ON users USING gin (prefs);
CREATE INDEX IF NOT EXISTS users_inactive_idx          ON users (status, last_seen_at) WHERE status <> 'active';
-- couriers
CREATE INDEX IF NOT EXISTS couriers_region_idx         ON couriers (region_id);
CREATE INDEX IF NOT EXISTS couriers_full_name_idx      ON couriers (full_name);
CREATE INDEX IF NOT EXISTS couriers_last_location_gist ON couriers USING gist (last_location);
-- merchants
CREATE INDEX IF NOT EXISTS merchants_name_idx          ON merchants (name);
CREATE INDEX IF NOT EXISTS merchants_category_name_idx ON merchants (category, name);
CREATE INDEX IF NOT EXISTS merchants_legal_name_prefix_idx ON merchants (lower(legal_name) text_pattern_ops);
CREATE INDEX IF NOT EXISTS merchants_attrs_gin         ON merchants USING gin (attrs);
-- stores
CREATE INDEX IF NOT EXISTS stores_merchant_idx         ON stores (merchant_id);
CREATE INDEX IF NOT EXISTS stores_region_city_name_idx ON stores (region_id, city, name);
CREATE INDEX IF NOT EXISTS stores_postal_code_prefix_idx ON stores (postal_code text_pattern_ops);
CREATE INDEX IF NOT EXISTS stores_location_gist        ON stores USING gist (location);
CREATE INDEX IF NOT EXISTS stores_attrs_gin            ON stores USING gin (attrs);
-- delivery_zones
CREATE INDEX IF NOT EXISTS delivery_zones_store_idx    ON delivery_zones (store_id);
CREATE INDEX IF NOT EXISTS delivery_zones_zone_gist    ON delivery_zones USING gist (zone);
-- products
CREATE UNIQUE INDEX IF NOT EXISTS products_sku_key     ON products (sku);
CREATE INDEX IF NOT EXISTS products_merchant_category_idx ON products (merchant_id, category);
CREATE INDEX IF NOT EXISTS products_title_idx          ON products (title);
CREATE INDEX IF NOT EXISTS products_title_prefix_idx   ON products (lower(title) text_pattern_ops);
CREATE INDEX IF NOT EXISTS products_category_price_idx ON products (category, price_cents);
CREATE INDEX IF NOT EXISTS products_attrs_gin          ON products USING gin (attrs);
CREATE INDEX IF NOT EXISTS products_tags_gin           ON products USING gin (tags);
-- inventory
CREATE INDEX IF NOT EXISTS inventory_product_idx       ON inventory (product_id) INCLUDE (quantity);
CREATE INDEX IF NOT EXISTS inventory_low_stock_idx     ON inventory (store_id) WHERE quantity <= reorder_level;
-- orders
CREATE INDEX IF NOT EXISTS orders_user_placed_idx      ON orders (user_id, placed_at DESC);
CREATE INDEX IF NOT EXISTS orders_store_placed_idx     ON orders (store_id, placed_at DESC);
CREATE INDEX IF NOT EXISTS orders_placed_brin          ON orders USING brin (placed_at);
CREATE INDEX IF NOT EXISTS orders_open_idx             ON orders (placed_at) WHERE status IN ('pending', 'accepted', 'preparing', 'ready', 'en_route');
CREATE INDEX IF NOT EXISTS orders_delivery_point_gist  ON orders USING gist (delivery_point);
CREATE INDEX IF NOT EXISTS orders_meta_gin             ON orders USING gin (meta);
CREATE INDEX IF NOT EXISTS orders_coupon_idx           ON orders (upper(coupon_code)) WHERE coupon_code IS NOT NULL;
-- order_items
CREATE INDEX IF NOT EXISTS order_items_product_idx     ON order_items (product_id);
-- payments
CREATE INDEX IF NOT EXISTS payments_order_idx          ON payments (order_id);
CREATE UNIQUE INDEX IF NOT EXISTS payments_processor_ref_key ON payments (processor_ref);
CREATE INDEX IF NOT EXISTS payments_status_created_idx ON payments (status, created_at);
-- deliveries
CREATE UNIQUE INDEX IF NOT EXISTS deliveries_order_key ON deliveries (order_id);
CREATE INDEX IF NOT EXISTS deliveries_courier_assigned_idx ON deliveries (courier_id, assigned_at DESC);
CREATE INDEX IF NOT EXISTS deliveries_route_gist       ON deliveries USING gist (route);
-- reviews
CREATE INDEX IF NOT EXISTS reviews_product_created_idx ON reviews (product_id, created_at DESC);
CREATE INDEX IF NOT EXISTS reviews_user_idx            ON reviews (user_id);
CREATE INDEX IF NOT EXISTS reviews_title_idx           ON reviews (title);
-- cart_items
CREATE INDEX IF NOT EXISTS cart_items_product_idx      ON cart_items (product_id);

-- stage: foreign keys
-- Added NOT VALID (instant), then validated in the next stage, which doesn't
-- block writes.
ALTER TABLE users          ADD CONSTRAINT users_region_fk          FOREIGN KEY (region_id)   REFERENCES regions (id) NOT VALID;
ALTER TABLE couriers       ADD CONSTRAINT couriers_region_fk       FOREIGN KEY (region_id)   REFERENCES regions (id) NOT VALID;
ALTER TABLE stores         ADD CONSTRAINT stores_merchant_fk       FOREIGN KEY (merchant_id) REFERENCES merchants (id) NOT VALID;
ALTER TABLE stores         ADD CONSTRAINT stores_region_fk         FOREIGN KEY (region_id)   REFERENCES regions (id) NOT VALID;
ALTER TABLE delivery_zones ADD CONSTRAINT delivery_zones_store_fk  FOREIGN KEY (store_id)    REFERENCES stores (id) ON DELETE CASCADE NOT VALID;
ALTER TABLE products       ADD CONSTRAINT products_merchant_fk     FOREIGN KEY (merchant_id) REFERENCES merchants (id) NOT VALID;
ALTER TABLE inventory      ADD CONSTRAINT inventory_store_fk       FOREIGN KEY (store_id)    REFERENCES stores (id) ON DELETE CASCADE NOT VALID;
ALTER TABLE inventory      ADD CONSTRAINT inventory_product_fk     FOREIGN KEY (product_id)  REFERENCES products (id) ON DELETE CASCADE NOT VALID;
ALTER TABLE orders         ADD CONSTRAINT orders_user_fk           FOREIGN KEY (user_id)     REFERENCES users (id) NOT VALID;
ALTER TABLE orders         ADD CONSTRAINT orders_store_fk          FOREIGN KEY (store_id)    REFERENCES stores (id) NOT VALID;
ALTER TABLE order_items    ADD CONSTRAINT order_items_order_fk     FOREIGN KEY (order_id)    REFERENCES orders (id) ON DELETE CASCADE NOT VALID;
ALTER TABLE order_items    ADD CONSTRAINT order_items_product_fk   FOREIGN KEY (product_id)  REFERENCES products (id) NOT VALID;
ALTER TABLE payments       ADD CONSTRAINT payments_order_fk        FOREIGN KEY (order_id)    REFERENCES orders (id) ON DELETE CASCADE NOT VALID;
ALTER TABLE deliveries     ADD CONSTRAINT deliveries_order_fk      FOREIGN KEY (order_id)    REFERENCES orders (id) ON DELETE CASCADE NOT VALID;
ALTER TABLE deliveries     ADD CONSTRAINT deliveries_courier_fk    FOREIGN KEY (courier_id)  REFERENCES couriers (id) NOT VALID;
ALTER TABLE reviews        ADD CONSTRAINT reviews_product_fk       FOREIGN KEY (product_id)  REFERENCES products (id) NOT VALID;
ALTER TABLE reviews        ADD CONSTRAINT reviews_user_fk          FOREIGN KEY (user_id)     REFERENCES users (id) NOT VALID;
ALTER TABLE reviews        ADD CONSTRAINT reviews_order_fk         FOREIGN KEY (order_id)    REFERENCES orders (id) ON DELETE SET NULL NOT VALID;
ALTER TABLE cart_items     ADD CONSTRAINT cart_items_user_fk       FOREIGN KEY (user_id)     REFERENCES users (id) ON DELETE CASCADE NOT VALID;
ALTER TABLE cart_items     ADD CONSTRAINT cart_items_product_fk    FOREIGN KEY (product_id)  REFERENCES products (id) ON DELETE CASCADE NOT VALID;

-- stage: validate foreign keys
ALTER TABLE users          VALIDATE CONSTRAINT users_region_fk;
ALTER TABLE couriers       VALIDATE CONSTRAINT couriers_region_fk;
ALTER TABLE stores         VALIDATE CONSTRAINT stores_merchant_fk;
ALTER TABLE stores         VALIDATE CONSTRAINT stores_region_fk;
ALTER TABLE delivery_zones VALIDATE CONSTRAINT delivery_zones_store_fk;
ALTER TABLE products       VALIDATE CONSTRAINT products_merchant_fk;
ALTER TABLE inventory      VALIDATE CONSTRAINT inventory_store_fk;
ALTER TABLE inventory      VALIDATE CONSTRAINT inventory_product_fk;
ALTER TABLE orders         VALIDATE CONSTRAINT orders_user_fk;
ALTER TABLE orders         VALIDATE CONSTRAINT orders_store_fk;
ALTER TABLE order_items    VALIDATE CONSTRAINT order_items_order_fk;
ALTER TABLE order_items    VALIDATE CONSTRAINT order_items_product_fk;
ALTER TABLE payments       VALIDATE CONSTRAINT payments_order_fk;
ALTER TABLE deliveries     VALIDATE CONSTRAINT deliveries_order_fk;
ALTER TABLE deliveries     VALIDATE CONSTRAINT deliveries_courier_fk;
ALTER TABLE reviews        VALIDATE CONSTRAINT reviews_product_fk;
ALTER TABLE reviews        VALIDATE CONSTRAINT reviews_user_fk;
ALTER TABLE reviews        VALIDATE CONSTRAINT reviews_order_fk;
ALTER TABLE cart_items     VALIDATE CONSTRAINT cart_items_user_fk;
ALTER TABLE cart_items     VALIDATE CONSTRAINT cart_items_product_fk;

-- stage: views (serial)
-- A view over a five-way join, and a small materialized view. Neither uses
-- an extension function, so they load on Render whichever schema hstore and
-- postgis end up in. pg-migrate's cutover refreshes the materialized view.
CREATE OR REPLACE VIEW order_overview AS SELECT o.id, o.placed_at, o.status, o.total_cents, o.currency, u.id AS user_id, u.full_name AS customer, s.id AS store_id, s.name AS store, m.name AS merchant, r.name AS region FROM orders o JOIN users u ON u.id = o.user_id JOIN stores s ON s.id = o.store_id JOIN merchants m ON m.id = s.merchant_id JOIN regions r ON r.id = s.region_id;
CREATE MATERIALIZED VIEW IF NOT EXISTS region_store_stats AS SELECT r.id AS region_id, r.name AS region, count(DISTINCT s.id) AS stores, count(DISTINCT s.merchant_id) AS merchants, count(DISTINCT s.id) FILTER (WHERE s.is_open) AS open_stores FROM regions r LEFT JOIN stores s ON s.region_id = r.id GROUP BY r.id, r.name WITH NO DATA;
CREATE UNIQUE INDEX IF NOT EXISTS region_store_stats_pk ON region_store_stats (region_id);
