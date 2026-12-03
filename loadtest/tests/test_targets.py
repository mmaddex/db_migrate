"""The load pool stays under the database user's connection limit.

The database test needs a superuser URL in LOADTEST_TEST_URL (any Postgres;
it creates the role lt_capped there).
"""

import os

import psycopg
import pytest
from psycopg.conninfo import make_conninfo

from pgload.targets import ADMIN_POOL_MAX, Target, cap_load_pool, connection_limit

ADMIN = os.environ.get("LOADTEST_TEST_URL")


def test_the_role_limit_applies_unless_superuser():
    assert connection_limit(20, False, 500, 3, 0) == {"limit": 20, "source": "role"}
    # no role limit: the server's, less the reserved slots
    assert connection_limit(-1, False, 100, 3, 2) == {"limit": 95, "source": "server"}
    # superusers aren't held to a role limit, and may use the reserved slots
    assert connection_limit(20, True, 100, 3, 2) == {"limit": 100, "source": "server"}


def test_cap_leaves_stats_and_headroom_free():
    assert cap_load_pool(48, 20, 10) == 20 - ADMIN_POOL_MAX - 10
    assert cap_load_pool(8, 500, 10) == 8  # under the limit: concurrency decides
    assert cap_load_pool(48, None, 10) == 48  # limit not read yet
    assert cap_load_pool(48, 12, 10) == 1  # never below one connection


@pytest.mark.skipif(not ADMIN, reason="set LOADTEST_TEST_URL to a Postgres superuser URL")
async def test_pool_is_capped_under_a_role_limit():
    with psycopg.connect(ADMIN, autocommit=True) as c:
        c.execute("DROP ROLE IF EXISTS lt_capped")
        c.execute("CREATE ROLE lt_capped LOGIN PASSWORD 'pw' CONNECTION LIMIT 20")
    url = make_conninfo(ADMIN, user="lt_capped", password="pw")
    t = Target("heroku", "Heroku", url, schema="public", pool_size=48, statement_timeout_ms=5000, headroom=10)
    await t.open()
    try:
        assert t.pool.max_size == 48 and t.pool_max == 48  # nothing read yet
        async with t.admin.connection() as conn:
            await t.read_conn_limit(conn)
        assert t.conn_limit == {"limit": 20, "source": "role"}
        assert t.pool_max == t.pool.max_size == 7
        await t.resize(100)  # raising the concurrency doesn't lift the cap
        assert t.pool.max_size == 7
        await t.resize(4)  # lowering it below the cap does apply
        assert t.pool.max_size == 4 and t.view()["pool_max"] == 4
        assert t.pool.max_idle == 10  # spare connections don't linger for 10 minutes
    finally:
        await t.close()
        with psycopg.connect(ADMIN, autocommit=True) as c:
            c.execute("DROP ROLE IF EXISTS lt_capped")
