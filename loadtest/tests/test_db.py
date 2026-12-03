"""Seed two databases with different collations, run every query, validate.

Needs a Postgres with PostGIS and hstore, the en_US.UTF-8 and C.UTF-8
locales, and a superuser URL in LOADTEST_TEST_URL, e.g. the
postgis/postgis image: postgresql://postgres:pw@127.0.0.1:5432/postgres
"""

import os
import re
import subprocess
import sys
import time
from pathlib import Path

import psycopg
import pytest
from psycopg.conninfo import make_conninfo

from pgload.gen import COLUMNS
from pgload.queries import ALL
from pgload.seeding import CUSTOM_SRIDS
from pgload.targets import Target
from pgload.validate import Validator

ADMIN = os.environ.get("LOADTEST_TEST_URL")
pytestmark = pytest.mark.skipif(not ADMIN, reason="set LOADTEST_TEST_URL to a Postgres with PostGIS")
SEED = Path(__file__).resolve().parents[1] / "seed.py"
DBS = {"heroku": ("lt_source", "en_US.UTF-8"), "render": ("lt_target", "C.UTF-8")}


def url(db: str) -> str:
    return ADMIN.rsplit("/", 1)[0] + "/" + db


def seed(db: str, *args: str) -> str:
    r = subprocess.run([sys.executable, str(SEED), "--url", url(db), "--workers", "2", *args],
                       capture_output=True, text=True, timeout=600)
    assert r.returncode == 0, r.stdout + r.stderr
    return r.stdout


@pytest.fixture(scope="module")
def seeded():
    with psycopg.connect(ADMIN, autocommit=True) as c:
        for db, loc in DBS.values():
            c.execute(f"DROP DATABASE IF EXISTS {db} WITH (FORCE)")
            c.execute(f"CREATE DATABASE {db} TEMPLATE template0 ENCODING 'UTF8' LC_COLLATE '{loc}' LC_CTYPE '{loc}'")
    for db, _ in DBS.values():
        out = seed(db, "--size", "40MB", "--seed", "3")
        assert "database size" in out
    yield {k: url(db) for k, (db, _) in DBS.items()}


def counts(u: str) -> dict:
    with psycopg.connect(u) as c:
        tables = [r[0] for r in c.execute("SELECT relname FROM pg_class WHERE relkind = 'r' AND "
                                          "relnamespace = 'public'::regnamespace AND relname NOT LIKE 'loadtest%' "
                                          "AND relname <> 'spatial_ref_sys'").fetchall()]
        return {t: c.execute(f"SELECT count(*) FROM {t}").fetchone()[0] for t in tables}


def test_same_rows_under_both_collations(seeded):
    a, b = counts(seeded["heroku"]), counts(seeded["render"])
    assert a == b and len(a) == 17 and all(a.values())
    with psycopg.connect(seeded["heroku"]) as c:
        assert c.execute("SELECT sum(rows) FROM loadtest_seed_progress").fetchone()[0] == sum(a.values())
        # three tables have no index at all
        none = c.execute("SELECT array_agg(relname ORDER BY relname) FROM pg_class t WHERE relkind = 'r' "
                         "AND relnamespace = 'public'::regnamespace AND NOT EXISTS "
                         "(SELECT 1 FROM pg_index i WHERE i.indrelid = t.oid)").fetchone()[0]
        assert none == ["audit_events", "courier_pings", "page_views"]


def test_custom_srids_are_what_pg_migrate_warns_about(seeded):
    """The seed adds SRIDs PostGIS doesn't ship. pg-migrate's preflight finds
    them with the filter PostGIS registers for spatial_ref_sys, as here, and
    warns that Render lacks them."""
    with psycopg.connect(seeded["heroku"]) as c:
        table, where = c.execute(
            "SELECT format('%I.spatial_ref_sys', n.nspname), e.extcondition[array_position(e.extconfig, t.oid)] "
            "FROM pg_extension e JOIN pg_namespace n ON n.oid = e.extnamespace "
            "JOIN pg_class t ON t.relnamespace = n.oid AND t.relname = 'spatial_ref_sys' "
            "WHERE e.extname = 'postgis'").fetchone()
        assert where
        custom = [r[0] for r in c.execute(f"SELECT srid FROM {table} {where} ORDER BY srid").fetchall()]
        assert custom == [s[0] for s in CUSTOM_SRIDS] == [910001, 910002]
        # Real coordinate systems: each grid's origin is its city.
        for srid, lon, lat in ((910001, -46.633, -23.55), (910002, 8.541, 47.376)):
            x, y = c.execute("SELECT ST_X(p), ST_Y(p) FROM ST_Transform(ST_SetSRID(ST_MakePoint(%s, %s), 4326), %s) p",
                             [lon, lat, srid]).fetchone()
            assert abs(x) < 1 and abs(y) < 1, (srid, x, y)


def test_resume_changes_nothing(seeded):
    before = counts(seeded["heroku"])
    out = seed(DBS["heroku"][0], "--resume")
    assert "clear:" not in out
    assert "every chunk is already loaded" in out
    assert "indexes and finalize already done" in out
    assert counts(seeded["heroku"]) == before


def test_resume_with_other_settings_is_refused(seeded):
    r = subprocess.run([sys.executable, str(SEED), "--url", seeded["heroku"], "--resume", "--size", "80MB"],
                       capture_output=True, text=True, timeout=120)
    assert r.returncode != 0 and "different settings" in r.stderr + r.stdout


def fresh_db(name: str) -> str:
    with psycopg.connect(ADMIN, autocommit=True) as c:
        c.execute(f"DROP DATABASE IF EXISTS {name} WITH (FORCE)")
        c.execute(f"CREATE DATABASE {name} TEMPLATE template0 ENCODING 'UTF8' LC_COLLATE 'en_US.UTF-8' "
                  f"LC_CTYPE 'en_US.UTF-8'")
    return url(name)


def objects(u: str) -> set[str]:
    """Names of every relation, routine and type in public and bucardo that no extension owns."""
    with psycopg.connect(u) as c:
        return {r[0] for r in c.execute("""
            SELECT n.nspname || '.' || c.relname FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
            WHERE n.nspname IN ('public', 'bucardo') AND c.relkind IN ('r', 'v', 'm', 'S')
              AND NOT EXISTS (SELECT 1 FROM pg_depend d WHERE d.objid = c.oid AND d.deptype IN ('e', 'i', 'a'))
            UNION ALL
            SELECT n.nspname || '.' || p.proname FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
            WHERE n.nspname IN ('public', 'bucardo')
              AND NOT EXISTS (SELECT 1 FROM pg_depend d WHERE d.objid = p.oid AND d.deptype = 'e')
            UNION ALL
            SELECT n.nspname || '.' || t.typname FROM pg_type t JOIN pg_namespace n ON n.oid = t.typnamespace
            WHERE n.nspname IN ('public', 'bucardo') AND t.typtype IN ('d', 'e')
              AND NOT EXISTS (SELECT 1 FROM pg_depend d WHERE d.objid = t.oid AND d.deptype = 'e')""").fetchall()}


def test_every_run_starts_from_an_empty_database():
    """A run without --resume drops whatever is in the schema (and Bucardo's
    schema and triggers), keeps the extensions, and seeds from scratch."""
    u = fresh_db("lt_clear")
    seed("lt_clear", "--size", "10MB", "--seed", "4")
    seeded_objects, before = objects(u), checksums(u)
    with psycopg.connect(u, autocommit=True) as c:
        # Leftovers: an older seed.sql-style table, a view, a sequence, types,
        # a function, and what pg-migrate's Bucardo leaves on a source.
        c.execute("CREATE TABLE customers (id int PRIMARY KEY, name text, attrs hstore)")
        c.execute("INSERT INTO customers VALUES (1, 'Zoë', 'tier=>gold')")
        c.execute("CREATE VIEW customer_names AS SELECT name FROM customers")
        c.execute("CREATE SEQUENCE stray_seq")
        c.execute("CREATE TYPE mood AS ENUM ('ok', 'meh')")
        c.execute("CREATE DOMAIN positive AS int CHECK (VALUE > 0)")
        c.execute("CREATE TYPE cents_range AS RANGE (subtype = int)")  # brings a multirange and constructors
        c.execute("CREATE FUNCTION stray_fn(x int) RETURNS int LANGUAGE sql AS 'SELECT x + 1'")
        c.execute("CREATE SCHEMA bucardo")
        c.execute("CREATE TABLE bucardo.delta_public_users (id bigint)")
        c.execute("CREATE FUNCTION bucardo.delta_public_users() RETURNS trigger LANGUAGE plpgsql "
                  "AS 'BEGIN RETURN NULL; END'")
        c.execute("CREATE TRIGGER bucardo_delta AFTER INSERT ON users FOR EACH ROW "
                  "EXECUTE FUNCTION bucardo.delta_public_users()")
        c.execute("ALTER TABLE page_views ADD COLUMN mig_id bigint")  # pg-migrate's replication key
        exts = c.execute("SELECT array_agg(extname ORDER BY extname) FROM pg_extension").fetchone()[0]
    assert objects(u) > seeded_objects
    out = seed("lt_clear", "--size", "10MB", "--seed", "4")
    assert "clear: dropping" in out and "schema bucardo" in out
    assert objects(u) == seeded_objects
    with psycopg.connect(u) as c:
        assert c.execute("SELECT to_regnamespace('bucardo')").fetchone()[0] is None
        assert c.execute("SELECT count(*) FROM pg_trigger WHERE tgname = 'bucardo_delta'").fetchone()[0] == 0
        assert c.execute("SELECT array_agg(extname ORDER BY extname) FROM pg_extension").fetchone()[0] == exts
    assert checksums(u) == before  # same seed, same rows


def test_seeds_without_custom_srids_when_the_role_cant_add_them():
    """On Heroku the platform's superuser installs PostGIS and may own
    spatial_ref_sys. A role that can't write it seeds everything else."""
    u = fresh_db("lt_role")
    with psycopg.connect(ADMIN, autocommit=True) as c:
        c.execute("DROP ROLE IF EXISTS lt_app")
        c.execute("CREATE ROLE lt_app LOGIN PASSWORD 'lt-pass'")
        c.execute("ALTER DATABASE lt_role OWNER TO lt_app")
    with psycopg.connect(u, autocommit=True) as c:
        c.execute("CREATE EXTENSION hstore")
        c.execute("CREATE EXTENSION postgis")
        c.execute("ALTER SCHEMA public OWNER TO lt_app")
    app = make_conninfo(u, user="lt_app", password="lt-pass")
    r = subprocess.run([sys.executable, str(SEED), "--url", app, "--size", "5MB", "--workers", "2"],
                       capture_output=True, text=True, timeout=300)
    assert r.returncode == 0, r.stdout + r.stderr
    assert "custom SRIDs 910001, 910002: not added (permission denied for table spatial_ref_sys)" in r.stdout
    with psycopg.connect(u) as c:
        assert c.execute("SELECT count(*) FROM spatial_ref_sys WHERE srid >= 910001").fetchone()[0] == 0
        assert c.execute("SELECT count(*) FROM users").fetchone()[0] > 0


def test_clearing_refuses_while_another_seed_is_connected():
    u = fresh_db("lt_busy")
    seed("lt_busy", "--size", "5MB")
    before = objects(u)
    with psycopg.connect(u, application_name="pgload-seed"):
        r = subprocess.run([sys.executable, str(SEED), "--url", u, "--size", "5MB"],
                           capture_output=True, text=True, timeout=120)
    assert r.returncode != 0 and "--resume" in r.stderr + r.stdout
    assert objects(u) == before


def checksums(u: str) -> dict:
    """Row count and a hash of every column of every row, per table, in byte order."""
    with psycopg.connect(u) as c:
        return {t: c.execute(f"SELECT count(*), md5(coalesce(string_agg(x::text, '|' ORDER BY x::text COLLATE \"C\"), "
                             f"'')) FROM {t} x").fetchone() for t in COLUMNS}


def test_one_seed_and_two_joiners_share_the_load():
    """One seed, joined by two --resume processes on "other machines", splits
    the load, and the result is the same database a single run builds."""
    args = ["--seed", "5", "--rows-per-chunk", "1500", "--workers", "2"]
    many, one = fresh_db("lt_many"), fresh_db("lt_one")
    seed("lt_one", "--size", "40MB", *args)
    first = subprocess.Popen([sys.executable, str(SEED), "--url", many, "--size", "40MB", *args],
                             stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    # Join once the first has stored its plan, as a second machine would.
    for _ in range(300):
        with psycopg.connect(many) as c:
            if c.execute("SELECT to_regclass('loadtest_meta')").fetchone()[0] and \
                    c.execute("SELECT count(*) FROM loadtest_meta WHERE key = 'plan'").fetchone()[0]:
                break
        time.sleep(0.1)
    procs = [first] + [subprocess.Popen([sys.executable, str(SEED), "--url", many, "--resume", *args],
                                        stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
                       for _ in range(2)]
    outs = [p.communicate(timeout=600)[0] for p in procs]
    assert all(p.returncode == 0 for p in procs), outs
    loaded = [int(m.group(1).replace(",", "")) if (m := re.search(r"this process loaded ([\d,]+) of", o)) else 0
              for o in outs]
    total = int(re.search(r"of the ([\d,]+) chunks", next(o for o in outs if "of the" in o)).group(1).replace(",", ""))
    assert sum(loaded) == total, (loaded, total)  # every chunk loaded exactly once
    assert sum(n > 0 for n in loaded) >= 2, loaded  # and the work was shared
    assert sum("index: done" in o for o in outs) == 1, outs  # one process built the indexes
    assert checksums(many) == checksums(one)


async def open_targets(seeded) -> dict:
    ts = {k: Target(k, k.title(), u, schema="public", pool_size=4, statement_timeout_ms=30000)
          for k, u in seeded.items()}
    for t in ts.values():
        await t.open()
    return ts


async def test_every_query_runs(seeded):
    ts = await open_targets(seeded)
    try:
        for t in ts.values():
            await t.params.ensure()
            assert t.params.ready, t.params.s.error
            for name, q in ALL.items():
                async with t.pool.connection() as conn:
                    await q.run(conn, t.params)  # raises on any SQL error
    finally:
        for t in ts.values():
            await t.close()


async def test_validation_across_collations(seeded):
    ts = await open_targets(seeded)
    try:
        res = await Validator(ts, "public").run(parity=True, probes=6, windows=2)
    finally:
        for t in ts.values():
            await t.close()
    assert "error" not in res, res.get("error")
    assert res["same_collation"] is False
    s = res["summary"]
    assert s["indexes"]["fail"] == 0, [(i["index"], i["note"]) for i in res["indexes"] if i["verdict"] == "fail"]
    assert s["indexes"]["total"] >= 20
    assert s["equality_probes"]["total"] > 50 and s["equality_probes"]["matched"] == s["equality_probes"]["total"]
    for side in ("heroku", "render"):
        assert s["order_checks"][side]["ok"] == s["order_checks"][side]["checked"] > 30
    # collation-dependent results differ, byte-order ones don't
    assert s["indexes"]["expected"] >= 5
    by_name = {i["index"]: i for i in res["indexes"]}
    assert by_name["users_full_name_idx"]["verdict"] == "expected"
    assert by_name["users_full_name_c_idx"]["verdict"] == "pass"
    assert by_name["products_title_prefix_idx"]["verdict"] == "pass"
    assert s["queries"]["fail"] == 0 and s["queries"]["expected"] >= 2
    assert res["sort_demo"]["heroku"] != res["sort_demo"]["render"]
    assert sorted(res["sort_demo"]["heroku"]) == sorted(res["sort_demo"]["render"])
    assert res["inventory"]["missing"] == {"heroku": [], "render": []}
    # parity: every sampled window matches (nothing wrote to either database
    # except the writes in test_every_query_runs, which touch few rows)
    assert s["parity"]["tables"] == 14


async def test_validation_ignores_what_live_writes_change(seeded):
    """Writes on one side only (traffic after cutover, or replication lag) change
    keys the load test updates and add rows. That isn't an index problem."""
    with psycopg.connect(seeded["render"], autocommit=True) as c:
        c.execute("UPDATE users SET last_seen_at = now() - interval '1 hour' * (id % 50) WHERE status <> 'active'")
        c.execute("UPDATE payments SET status = 'captured' WHERE status IN ('pending', 'failed')")
        # New users with names that already exist: they land inside index windows.
        c.execute("INSERT INTO users (email, username, full_name, locale, region_id, status, signup_at) "
                  "SELECT 'drift+' || id || '@example.com', 'drift_' || id, full_name, locale, region_id, status, "
                  "now() FROM users WHERE id <= 2000")
    ts = await open_targets(seeded)
    try:
        res = await Validator(ts, "public").run(parity=False, probes=8, windows=3)
    finally:
        for t in ts.values():
            await t.close()
    by_name = {i["index"]: i for i in res["indexes"]}
    assert res["summary"]["indexes"]["fail"] == 0, [(i["index"], i["note"]) for i in res["indexes"]
                                                    if i["verdict"] == "fail"]
    assert by_name["users_full_name_c_idx"]["verdict"] == "pass"
    assert by_name["users_inactive_idx"]["live_columns"] == ["last_seen_at"]
    assert by_name["payments_status_created_idx"]["live_columns"] == ["status"]
    assert "load test updates" in by_name["users_inactive_idx"]["note"]


async def test_validation_catches_an_index_out_of_collation_order(seeded):
    """Build an index under en_US.UTF-8, then make the catalog claim it's in
    C order: exactly what a glibc collation change does to an old index. The
    order check must fail."""
    u = seeded["heroku"]
    with psycopg.connect(u, autocommit=True) as c:
        c.execute("DROP TABLE IF EXISTS corrupt_demo")
        c.execute("CREATE TABLE corrupt_demo (id int PRIMARY KEY, name text NOT NULL)")
        c.execute("INSERT INTO corrupt_demo SELECT id, full_name FROM users WHERE id <= 3000")
        c.execute("CREATE INDEX corrupt_demo_name_idx ON corrupt_demo (name)")
        c.execute("UPDATE pg_index SET indcollation = (SELECT oid::text FROM pg_collation WHERE collname = 'C' "
                  "AND collnamespace = 'pg_catalog'::regnamespace)::oidvector "
                  "WHERE indexrelid = 'corrupt_demo_name_idx'::regclass")
    ts = await open_targets({"heroku": u})
    try:
        res = await Validator(ts, "public").run(parity=False, probes=6, windows=3)
    finally:
        for t in ts.values():
            await t.close()
        with psycopg.connect(u, autocommit=True) as c:
            c.execute("DROP TABLE corrupt_demo")
    ix = next(i for i in res["indexes"] if i["index"] == "corrupt_demo_name_idx")
    assert ix["verdict"] == "fail", ix
    assert "disagrees" in ix["note"]
    assert sum(1 for i in res["indexes"] if i["verdict"] == "fail") == 1
