"""Generator and sizing tests. No database needed."""

import pytest

from pgload import fuzz as F
from pgload.gen import COLUMNS, NO_INDEX_TABLES, TASK_TABLES, TASKS, Plan, generate, order_lines
from pgload.seeding import in_shard, index_stages, parse_size


@pytest.fixture(scope="module")
def plan():
    return Plan.for_size(parse_size("200MB"), seed=7, rows_per_chunk=5_000)


@pytest.mark.parametrize("text,expected", [("500GB", 500 * 1024 ** 3), ("1.5TB", int(1.5 * 1024 ** 4)),
                                           ("750mb", 750 * 1024 ** 2), ("20G", 20 * 1024 ** 3), ("4096", 4096)])
def test_parse_size(text, expected):
    assert parse_size(text) == expected


def test_parse_size_rejects_garbage():
    with pytest.raises(ValueError):
        parse_size("lots")


@pytest.mark.parametrize("size", ["100MB", "10GB", "500GB"])
def test_plan_hits_target_size(size):
    target = parse_size(size)
    p = Plan.for_size(target)
    est = sum(p.expected_bytes().values())
    assert abs(est - target) / target < 0.02, (est, target)


def test_plan_scales_with_size():
    small, big = Plan.for_size(parse_size("1GB")), Plan.for_size(parse_size("100GB"))
    assert big.users > 90 * small.users
    assert big.orders / big.users == pytest.approx(small.orders / small.users, rel=0.01)


def test_no_index_tables_are_a_minority_but_real():
    p = Plan.for_size(parse_size("500GB"))
    b = p.expected_bytes()
    share = sum(b[t] for t in NO_INDEX_TABLES) / sum(b.values())
    assert 0.15 < share < 0.5


def test_shape_overrides():
    p = Plan.for_size(parse_size("1GB"), orders_per_user=10, page_views_per_user=2)
    assert p.orders == pytest.approx(p.users * 10, rel=0.001)
    assert p.page_views_per_user == 2


def test_plan_json_round_trip(plan):
    assert Plan.from_json(plan.to_json()) == plan


def test_every_chunk_is_well_formed_and_deterministic(plan):
    for task in TASKS:
        for chunk in {0, plan.chunks(task) - 1}:
            out = generate(plan, task, chunk)
            assert set(out) == set(TASK_TABLES[task])
            for table, rows in out.items():
                for row in rows:
                    assert row.count("\t") == len(COLUMNS[table]) - 1, (table, row)
                    assert "\n" not in row and "\r" not in row, (table, row)
            assert generate(plan, task, chunk) == out


def test_chunks_cover_every_driver_once(plan):
    for task in TASKS:
        ids = [i for c in range(plan.chunks(task)) for i in plan.chunk_range(task, c)]
        assert ids == list(range(1, plan.drivers(task) + 1))


def test_order_totals_match_their_lines(plan):
    rows = generate(plan, "orders", 0)
    items = {}
    for line in rows["order_items"]:
        o, _, _, q, up, _ = line.split("\t")
        items[int(o)] = items.get(int(o), 0) + int(q) * int(up)
    for line in rows["orders"][:500]:
        cols = line.split("\t")
        assert int(cols[6]) == items[int(cols[0])]
        assert int(cols[9]) == int(cols[6]) + int(cols[7]) + int(cols[8])


def test_order_lines_use_the_stores_merchant(plan):
    for o in range(1, 200):
        store = 1 + o % plan.stores
        m = (store - 1) // plan.stores_per_merchant + 1
        lo = (m - 1) * plan.products_per_merchant + 1
        for p, q, _ in order_lines(plan, o, store):
            assert lo <= p < lo + plan.products_per_merchant and q >= 1


def test_ids_are_unique_where_indexes_are_unique(plan):
    users = [r.split("\t") for c in range(plan.chunks("users")) for r in generate(plan, "users", c)["users"]]
    emails = [u[1].lower() for u in users]
    assert len(set(emails)) == len(emails)
    assert len({u[2] for u in users}) == len(users)
    skus = [r.split("\t")[2] for c in range(plan.chunks("merchants")) for r in generate(plan, "merchants", c)["products"]]
    assert len(set(skus)) == len(skus)


@pytest.mark.parametrize("n", [1, 2, 3, 7])
def test_shards_partition_the_chunks(plan, n):
    for task in TASKS:
        for c in range(plan.chunks(task)):
            assert sum(in_shard(task, c, k, n) for k in range(1, n + 1)) == 1


def test_copy_escaping():
    assert F.esc("a\tb\nc\\d\re") == "a\\tb\\nc\\\\d\\re"
    assert F.esc(None) == "\\N"
    # hstore: quotes and backslashes escaped for hstore, then for COPY
    assert F.hstore_pair('k"ey', "v\\al") == '"k\\\\"ey"=>"v\\\\\\\\al"'
    assert F.hstore_pair("k", None) == '"k"=>NULL'
    assert F.array_lit(["a,b", "NULL", "", "x"]) == '{"a,b","NULL","",x}'


def test_index_file_parses():
    stages = index_stages()
    names = [s[0] for s in stages]
    assert names == ["primary keys", "indexes", "foreign keys", "validate foreign keys", "views"]
    assert stages[-1][1] is True  # views run in order
    stmts = [s for _, _, ss in stages for s in ss]
    assert all(s.endswith(";") for s in stmts)
    for t in NO_INDEX_TABLES:
        assert not any(f" {t} " in s or f"ON {t} " in s for s in stmts), t
