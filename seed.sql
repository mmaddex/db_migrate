-- seed.sql
-- Drops everything in schema public, then installs hstore, creates two tables
-- and fills each with 12 rows. customers.attributes is an hstore column, so
-- the tables depend on the extension.
--
-- The drop takes every table, view, materialized view, foreign table,
-- sequence, function, procedure, aggregate, type and domain in public, whoever
-- made it (an earlier seed, loadtest/seed.py, the mig_id keys pg-migrate
-- adds), plus pg-migrate's bucardo schema and with it Bucardo's triggers.
-- Extensions (hstore, postgis) and the objects they own stay. It all runs in
-- the same transaction as the load, so a failure drops nothing.
-- Usage:
--   psql "postgresql://USER:PASSWORD@HOST:5432/DBNAME" -f seed.sql

\set ON_ERROR_STOP on

BEGIN;

-- Drop everything in public except what extensions own. Ordered so
-- dependents go first; CASCADE takes care of the rest, and IF EXISTS skips
-- what an earlier CASCADE already dropped.
DO $$
DECLARE
    obj     record;
    dropped integer := 0;
BEGIN
    IF to_regnamespace('bucardo') IS NOT NULL THEN
        DROP SCHEMA bucardo CASCADE;
        RAISE INFO 'dropped schema bucardo';
    END IF;

    FOR obj IN
        SELECT kind, ident FROM (
            SELECT CASE c.relkind WHEN 'm' THEN 'MATERIALIZED VIEW' WHEN 'v' THEN 'VIEW'
                                  WHEN 'f' THEN 'FOREIGN TABLE' WHEN 'S' THEN 'SEQUENCE'
                                  ELSE 'TABLE' END AS kind,
                   format('public.%I', c.relname) AS ident, c.relname AS name,
                   CASE c.relkind WHEN 'm' THEN 1 WHEN 'v' THEN 2 WHEN 'f' THEN 3
                                  WHEN 'S' THEN 5 ELSE 4 END AS ord
            FROM pg_class c
            WHERE c.relnamespace = 'public'::regnamespace
              AND c.relkind IN ('r', 'p', 'v', 'm', 'f', 'S') AND NOT c.relispartition
              -- Skip extension members, and sequences that belong to a column.
              AND NOT EXISTS (SELECT 1 FROM pg_depend d
                              WHERE d.classid = 'pg_class'::regclass AND d.objid = c.oid
                                AND d.deptype IN ('e', 'i', 'a'))
            UNION ALL
            SELECT 'ROUTINE',
                   format('public.%I(%s)', p.proname, pg_get_function_identity_arguments(p.oid)),
                   p.proname, 6
            FROM pg_proc p
            WHERE p.pronamespace = 'public'::regnamespace
              -- Skip extension members, and range constructors (they go with their type).
              AND NOT EXISTS (SELECT 1 FROM pg_depend d
                              WHERE d.classid = 'pg_proc'::regclass AND d.objid = p.oid
                                AND d.deptype IN ('e', 'i'))
            UNION ALL
            SELECT CASE t.typtype WHEN 'd' THEN 'DOMAIN' ELSE 'TYPE' END,
                   format('public.%I', t.typname), t.typname, 7
            FROM pg_type t
            WHERE t.typnamespace = 'public'::regnamespace
              AND t.typtype IN ('d', 'e', 'r', 'c')
              -- A table's row type goes with the table; only standalone composites.
              AND (t.typtype <> 'c' OR (SELECT relkind FROM pg_class WHERE oid = t.typrelid) = 'c')
              -- Skip extension members, and multiranges (they go with their range).
              AND NOT EXISTS (SELECT 1 FROM pg_depend d
                              WHERE d.classid = 'pg_type'::regclass AND d.objid = t.oid
                                AND d.deptype IN ('e', 'i'))
        ) o
        ORDER BY ord, name
    LOOP
        EXECUTE format('DROP %s IF EXISTS %s CASCADE', obj.kind, obj.ident);
        dropped := dropped + 1;
    END LOOP;

    RAISE INFO 'dropped % object(s) in schema public', dropped;
END
$$;

CREATE EXTENSION IF NOT EXISTS hstore;

-- Table WITH a primary key
CREATE TABLE customers (
    id          integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    name        text        NOT NULL,
    email       text        NOT NULL,
    city        text,
    attributes  hstore,
    created_at  timestamptz NOT NULL
);

-- Table WITHOUT a primary key (log-style)
CREATE TABLE order_events (
    customer_id integer,
    event_type  text        NOT NULL,
    note        text,
    amount      numeric(10,2),
    occurred_at timestamptz NOT NULL
);

-- Indexes on text columns (handy for testing collation behavior)
CREATE INDEX customers_name_idx ON customers (name);
CREATE INDEX order_events_event_type_idx ON order_events (event_type);

-- GIN index using hstore's operator class (gin_hstore_ops)
CREATE INDEX customers_attributes_idx ON customers USING gin (attributes);

INSERT INTO customers (name, email, city, attributes, created_at) VALUES
    ('Ana Silva',          'ana.silva@example.com',       'Lisbon',      'tier=>gold, newsletter=>yes',                  '2026-01-03 09:15:00+00'),
    ('anne-marie Dupont',  'amdupont@example.com',        'Lyon',        'tier=>silver, language=>fr',                   '2026-01-05 14:02:00+00'),
    ('Liam O''Brien',      'liam.obrien@example.com',     'Dublin',      NULL,                                           '2026-01-08 11:47:00+00'),
    ('Zoë Müller',         'zoe.mueller@example.com',     'Munich',      'tier=>gold, language=>de, "Straße"=>"Hauptstraße 1"', '2026-01-12 08:30:00+00'),
    ('de la Cruz, Maria',  'maria.delacruz@example.com',  'Manila',      '"preferred name"=>"Maria, M."',                '2026-01-15 16:20:00+00'),
    ('Ben Okafor',         'ben.okafor@example.com',      'Lagos',       'tier=>bronze, referrer=>NULL',                 '2026-01-19 10:05:00+00'),
    ('ben-okafor',         'bokafor2@example.com',        'Abuja',       '',                                             '2026-01-22 13:40:00+00'),
    ('Chen Wei',           'chen.wei@example.com',        'Shanghai',    'tier=>silver, language=>zh',                   '2026-02-01 07:55:00+00'),
    ('Søren Kierkegaard',  'soren.k@example.com',         'Copenhagen',  'newsletter=>no',                               '2026-02-04 18:12:00+00'),
    ('a b c',              'abc@example.com',             'Austin',      '"note"=>"has \"quotes\" and => arrows"',       '2026-02-09 12:00:00+00'),
    ('abc',                'abc2@example.com',            'Boise',       NULL,                                           '2026-02-11 15:33:00+00'),
    ('Émile Zola',         'emile.zola@example.com',      'Paris',       'tier=>gold, language=>fr',                     '2026-02-14 09:45:00+00');

INSERT INTO order_events (customer_id, event_type, note, amount, occurred_at) VALUES
    (1,  'order-placed',     'first order',            42.50,  '2026-03-01 10:00:00+00'),
    (1,  'order-shipped',    NULL,                     NULL,   '2026-03-02 15:30:00+00'),
    (2,  'order-placed',     'gift wrap',              18.00,  '2026-03-03 09:12:00+00'),
    (3,  'order placed',     'legacy event name',      99.99,  '2026-03-03 11:45:00+00'),
    (4,  'refund-requested', 'damaged item',           25.00,  '2026-03-04 08:20:00+00'),
    (5,  'order-placed',     NULL,                     310.75, '2026-03-05 17:05:00+00'),
    (6,  'Order-Placed',     'mixed-case event type',  12.00,  '2026-03-06 13:30:00+00'),
    (7,  'order-cancelled',  'changed mind',           NULL,   '2026-03-07 10:10:00+00'),
    (8,  'order-placed',     NULL,                     64.20,  '2026-03-08 19:45:00+00'),
    (9,  'order-shipped',    'express',                NULL,   '2026-03-09 07:25:00+00'),
    (10, 'order-placed',     NULL,                     5.99,   '2026-03-10 12:00:00+00'),
    (10, 'order-placed',     NULL,                     5.99,   '2026-03-10 12:00:00+00');

COMMIT;

-- Quick verification
SELECT 'customers' AS table_name, count(*) AS row_count FROM customers
UNION ALL
SELECT 'order_events', count(*) FROM order_events
UNION ALL
SELECT 'customers with a tier', count(*) FROM customers WHERE attributes ? 'tier';