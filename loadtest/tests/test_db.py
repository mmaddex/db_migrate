"""Seed two databases with different collations, run every query, validate.

Needs a Postgres with PostGIS and hstore, the en_US.UTF-8 and C.UTF-8
locales, and a superuser URL in LOADTEST_TEST_URL, e.g. the
postgis/postgis image: postgresql://postgres:pw@127.0.0.1:5432/postgres
"""

import os
import re
import subprocess
import sys
from pathlib import Path

import psycopg
import pytest

from pgload.gen import COLUMNS
from pgload.queries import ALL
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


def test_rerun_resumes_and_changes_nothing(seeded):
    before = counts(seeded["heroku"])
    out = seed(DBS["heroku"][0])
    assert "every chunk is already loaded" in out
    assert "indexes and finalize already done" in out
    assert counts(seeded["heroku"]) == before


def test_other_settings_are_refused_without_reset(seeded):
    r = subprocess.run([sys.executable, str(SEED), "--url", seeded["heroku"], "--size", "80MB"],
                       capture_output=True, text=True, timeout=120)
    assert r.returncode != 0 and "--reset" in r.stderr + r.stdout


def checksums(u: str) -> dict:
    """Row count and a hash of every column of every row, per table, in byte order."""
    with psycopg.connect(u) as c:
        return {t: c.execute(f"SELECT count(*), md5(coalesce(string_agg(x::text, '|' ORDER BY x::text COLLATE \"C\"), "
                             f"'')) FROM {t} x").fetchone() for t in COLUMNS}


def test_same_command_on_several_machines():
    """Three copies of one command, started together, split the load between
    them, and the result is the same database a single run builds."""
    args = ["--size", "30MB", "--seed", "5", "--rows-per-chunk", "2000", "--workers", "2"]
    with psycopg.connect(ADMIN, autocommit=True) as c:
        for db in ("lt_many", "lt_one"):
            c.execute(f"DROP DATABASE IF EXISTS {db} WITH (FORCE)")
            c.execute(f"CREATE DATABASE {db} TEMPLATE template0 ENCODING 'UTF8' LC_COLLATE 'en_US.UTF-8' "
                      f"LC_CTYPE 'en_US.UTF-8'")
    seed("lt_one", *args)
    procs = [subprocess.Popen([sys.executable, str(SEED), "--url", url("lt_many"), *args],
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True) for _ in range(3)]
    outs = [p.communicate(timeout=600)[0] for p in procs]
    assert all(p.returncode == 0 for p in procs), outs
    loaded = [int(m.group(1).replace(",", "")) if (m := re.search(r"this process loaded ([\d,]+) of", o)) else 0
              for o in outs]
    total = int(re.search(r"of the ([\d,]+) chunks", next(o for o in outs if "of the" in o)).group(1).replace(",", ""))
    assert sum(loaded) == total, (loaded, total)  # every chunk loaded exactly once
    assert sum(n > 0 for n in loaded) >= 2, loaded  # and the work was shared
    assert sum("index: done" in o for o in outs) == 1, outs  # one process built the indexes
    assert checksums(url("lt_many")) == checksums(url("lt_one"))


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
