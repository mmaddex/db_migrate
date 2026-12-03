"""The timeline survives restarts and can be read back whole.

The database tests need a superuser URL in LOADTEST_TEST_URL (any Postgres;
they drop and recreate the databases lt_history and lt_history_late there).
"""

import os
import random
import time
from decimal import Decimal

import psycopg
import pytest
from psycopg.conninfo import make_conninfo
from starlette.testclient import TestClient

from pgload import hist
from pgload.engine import Engine, Second
from pgload.history import History, pg_sample, pick_bucket
from pgload.targets import Target
from pgload.web import create_app

ADMIN = os.environ.get("LOADTEST_TEST_URL")
NOWHERE = "postgresql://u:p@127.0.0.1:9/none"  # port 9: nothing listens
needs_db = pytest.mark.skipif(not ADMIN, reason="set LOADTEST_TEST_URL to a Postgres superuser URL")


# ------------------------------------------------------------------ units
def test_histogram_percentiles_are_close():
    rng = random.Random(7)
    samples = [rng.lognormvariate(1.5, 1.0) for _ in range(20_000)]
    h: dict = {}
    for ms in samples:
        hist.add(h, {hist.bucket(ms): 1})
    exact = sorted(samples)
    for p, got in zip((50, 95, 99), hist.percentiles(h)):
        want = exact[int(p / 100 * len(exact)) - 1]
        assert abs(got - want) / want < 0.06, (p, got, want)
    # adding histograms is exact: two halves give the same answer as the whole
    a, b = {}, {}
    for i, ms in enumerate(samples):
        hist.add(a if i % 2 else b, {hist.bucket(ms): 1})
    assert hist.add(a, b) == h
    assert hist.unpack(*hist.pack(h)) == h
    assert hist.pack({}) == (None, None) and hist.percentiles({}) == [None, None, None]
    assert hist.bucket(0) == 0 and hist.bucket(10 ** 9) == hist.BUCKETS - 1


def test_buckets_are_round_and_bounded():
    assert pick_bucket(300, 600) == 1
    assert pick_bucket(3600, 600) == 10
    assert pick_bucket(86400, 600) == 300
    assert pick_bucket(300, 600, floor=5) == 5
    assert pick_bucket(30 * 86400, 600) == 7200


def test_pg_sample_keeps_numbers_only():
    snap = {"rates": {"commits": 12.5, "cache_hit": None}, "activity": {"total": 9, "longest_tx_s": 1.5},
            "locks_waiting": 2, "info": {"size": 1024}, "bucardo": {"delta_rows": Decimal("7")},
            "max_ids": {"orders": 100, "latest_order_at": 1.0e9}}
    assert pg_sample(snap) == {"commits": 12.5, "total": 9.0, "longest_tx_s": 1.5, "locks_waiting": 2.0,
                               "size": 1024.0, "bucardo_delta_rows": 7.0, "max_orders": 100.0,
                               "latest_order_at": 1.0e9}
    assert "max_orders" not in pg_sample({"max_ids": {"error": "no table"}})


# --------------------------------------------------------------- database
def fresh_db(name: str) -> str:
    with psycopg.connect(ADMIN, autocommit=True) as c:
        c.execute(f"DROP DATABASE IF EXISTS {name} WITH (FORCE)")
        c.execute(f"CREATE DATABASE {name}")
    return make_conninfo(ADMIN, dbname=name)


def engine_with_traffic(now: int) -> Engine:
    """An engine whose last two minutes saw traffic, as if the scheduler had run."""
    targets = {k: Target(k, k.title(), NOWHERE, schema="public", pool_size=4, statement_timeout_ms=1000)
               for k in ("heroku", "render")}
    e = Engine(targets, active="heroku", max_rps=100, concurrency=4)
    for t in range(now - 120, now - 5):
        target = "heroku" if t < now - 60 else "render"
        s = Second(t, target, 10.0, started=10, ok=9, err=1, writes=2)
        for _ in range(9):
            s.add_latency(4.0 if target == "heroku" else 40.0)
        e.seconds.append(s)
        qm = e._query_minute(t, "user_by_id", target)
        qm.ok += 9
        qm.err += 1
        qm.hist[hist.bucket(4.0 if target == "heroku" else 40.0)] = qm.hist.get(hist.bucket(4.0), 0) + 9
        qm.errors["57014"] = [qm.errors.get("57014", [0])[0] + 1, "canceling statement due to statement timeout"]
    e.event("marker", "Load schema started")
    e.set_writes(False, "tester")
    e.set_writes(True, "tester")
    return e


@needs_db
async def test_writes_reads_and_restores():
    url = fresh_db("lt_history")
    now = int(time.time())
    e = engine_with_traffic(now)
    h = History(url, retention_days=30)

    class Stats:
        on_sample = None
    collector = Stats()
    h.attach(e, collector)
    await h.open()
    try:
        collector.on_sample("heroku", {"at": now - 30, "rates": {"commits": 50.0}, "activity": {"total": 12},
                                       "max_ids": {"orders": 1000}})
        collector.on_sample("render", {"at": now - 30, "rates": {"commits": 5.0}, "activity": {"total": 3},
                                       "max_ids": {"orders": 990}})
        await h.flush(final=True)
        assert h.status()["ok"] and h.status()["pending"] == 0, h.status()

        v = await h.view()
        assert not v["empty"]
        texts = [x["text"] for x in v["events"]]
        assert any("app started" in t for t in texts) and "Load schema started" in texts
        assert any(x.get("pause", {}).get("target") == "heroku" for x in v["events"])
        # every second with traffic is there, at 9 completed per second
        assert sum(p["ok"] * v["bucket"] for p in v["series"]) == pytest.approx(9 * 115)
        assert {p["target"] for p in v["series"]} == {"heroku", "render"}
        # per query and database: counts, latency within the histogram's precision, errors
        q = {(r["query"], r["target"]): r for r in v["queries"]}
        hq, rq = q[("user_by_id", "heroku")], q[("user_by_id", "render")]
        assert hq["ok"] + rq["ok"] == 9 * 115 and hq["err"] + rq["err"] == 115
        assert hq["p95"] == pytest.approx(4.0, rel=0.05) and rq["p95"] == pytest.approx(40.0, rel=0.05)
        assert hq["errors"][0]["code"] == "57014" and "statement timeout" in hq["errors"][0]["message"]
        assert v["pg"]["heroku"][0]["commits"] == 50.0 and v["pg"]["render"][0]["max_orders"] == 990.0

        # a narrower range: only the Render minute
        v2 = await h.view(now - 60, now)
        assert {p["target"] for p in v2["series"]} == {"render"}
        qv = await h.query_view("user_by_id", now - 600, now + 60)
        assert any("render" in p for p in qv["series"]) and any("heroku" in p for p in qv["series"])

        # a restart: the new engine gets the old timeline back
        events, series = await h.load_recent(900)
        e2 = engine_with_traffic(now)
        e2.events.clear()
        e2.write_downtimes.clear()
        e2.event("engine", "app started; traffic goes to Heroku")
        e2.seconds.clear()
        e2.restore(events, series)
        assert [x["text"] for x in e2.events][-1] == "app started; traffic goes to Heroku"
        assert "Load schema started" in [x["text"] for x in e2.events]
        assert len(e2.write_downtimes) == 1 and e2.write_downtimes[0]["target"] == "heroku"
        restored = e2.series(900)
        assert len(restored) == 115 and restored[0]["p50"] == pytest.approx(4.0, rel=0.05)
    finally:
        await h.pool.close()


@needs_db
async def test_rows_wait_while_the_database_is_down():
    with psycopg.connect(ADMIN, autocommit=True) as c:
        c.execute("DROP DATABASE IF EXISTS lt_history_late WITH (FORCE)")
    url = make_conninfo(ADMIN, dbname="lt_history_late")  # doesn't exist yet
    now = int(time.time())
    e = engine_with_traffic(now)

    class Stats:
        on_sample = None
    h = History(url)
    h.attach(e, Stats())
    await h.open()
    try:
        await h.flush()
        st = h.status()
        assert not st["ok"] and "lt_history_late" in st["error"] and st["pending"] > 100
        fresh_db("lt_history_late")
        await h.flush()
        assert h.status()["ok"] and h.status()["pending"] < 5  # only the newest second or two wait
        v = await h.view()
        assert "Load schema started" in [x["text"] for x in v["events"]]
    finally:
        await h.pool.close()


@needs_db
def test_the_app_keeps_its_timeline_across_a_restart():
    url = fresh_db("lt_history")
    env = {"PGM_DEV": "1", "HEROKU_DATABASE_URL": NOWHERE, "RENDER_DATABASE_URL": NOWHERE.replace("none", "x"),
           "LOADTEST_HISTORY_URL": url}
    H = {"X-Loadtest-Request": "1", "Content-Type": "application/json"}
    with TestClient(create_app(env)) as c:
        assert c.get("/api/state").json()["history"]["enabled"]
        c.post("/api/control", headers=H, json={"marker": "Start sync failed: deadlock"})
        c.post("/api/control", headers=H, json={"writes": False})
        c.post("/api/control", headers=H, json={"writes": True})
    with TestClient(create_app(env)) as c:
        e = c.get("/api/state").json()["engine"]
        texts = [x["text"] for x in e["events"]]
        assert any("Start sync failed: deadlock" in t for t in texts)
        assert "app stopping" in texts and texts.count("app started; traffic goes to Heroku") == 2
        assert len(e["write_downtimes"]) == 1
        v = c.get("/api/history").json()
        assert any("Start sync failed: deadlock" in x["text"] for x in v["events"])
        assert c.get("/api/history/query?name=nope&from=0&to=1").status_code == 400
    # without a history database the endpoints say how to turn it on
    env.pop("LOADTEST_HISTORY_URL")
    with TestClient(create_app(env)) as c:
        assert c.get("/api/state").json()["history"] == {"enabled": False}
        r = c.get("/api/history")
        assert r.status_code == 404 and "LOADTEST_HISTORY_URL" in r.json()["error"]
