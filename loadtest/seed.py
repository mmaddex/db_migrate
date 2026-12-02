#!/usr/bin/env python3
"""Fill a database with the load-test schema and fuzzed data, at any size.

    python loadtest/seed.py --url "$DATABASE_URL" --size 50GB
    python loadtest/seed.py --size 500GB --dry-run        # show the plan only

The size is a target for the whole schema on disk, indexes included; the
script turns it into row counts (see --dry-run) and prints the real size at
the end. Data is generated here, in Python, and streamed with COPY by
--workers processes. It's deterministic: the same --seed and --size always
produce the same rows.

Safe to interrupt. Run the same command again and it resumes: every chunk
commits together with its row in loadtest_seed_progress. The plan is stored
in the database, so a resume doesn't need --size again.

For very large sizes, run it close to the database (same region) on a
machine with many cores, or split the load across machines:

    seed.py --size 500GB --phase schema                 # once
    seed.py --phase load --shard 1/3                    # on machine 1
    seed.py --phase load --shard 2/3                    # on machine 2
    seed.py --phase load --shard 3/3                    # on machine 3
    seed.py --phase index && seed.py --phase finalize   # once, after all shards
"""

from __future__ import annotations

import argparse
import os
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from pgload.gen import RATIOS, Plan  # noqa: E402
from pgload.seeding import configure_stdout, main_phases  # noqa: E402


def shape_arg(s: str) -> tuple[str, float]:
    k, _, v = s.partition("=")
    k = k.strip()
    if not v or (k not in RATIOS and k not in Plan.__dataclass_fields__):
        raise argparse.ArgumentTypeError(
            f"{s!r}: expected NAME=VALUE with NAME one of {', '.join(sorted(_shape_names()))}")
    return k, float(v) if "." in v else int(v)


def _shape_names() -> set[str]:
    skip = {"users", "merchants", "couriers", "orders", "seed", "start", "end", "target_bytes", "chunk", "version"}
    return set(RATIOS) | {f for f in Plan.__dataclass_fields__ if f not in skip}


def shard_arg(s: str) -> tuple[int, int]:
    try:
        k, n = (int(x) for x in s.split("/"))
        assert 1 <= k <= n
        return k, n
    except (ValueError, AssertionError):
        raise argparse.ArgumentTypeError("expected K/N, e.g. 2/4") from None


def main() -> None:
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--url", default=os.environ.get("DATABASE_URL"),
                   help="postgres:// URL (default: $DATABASE_URL)")
    p.add_argument("--size", help="target size on disk, e.g. 2GB, 50GB, 500GB. Needed for a new database.")
    p.add_argument("--schema", default=os.environ.get("LOADTEST_SCHEMA", "public"),
                   help="schema for the tables (default public)")
    p.add_argument("--seed", type=int, default=1, help="random seed (default 1)")
    p.add_argument("--workers", type=int, default=os.cpu_count() or 4,
                   help="parallel processes for the load, connections for indexes (default: CPU count)")
    p.add_argument("--phase", choices=("all", "schema", "load", "index", "finalize"), default="all")
    p.add_argument("--shard", type=shard_arg, default=(1, 1), metavar="K/N",
                   help="load only shard K of N, to split --phase load across machines")
    p.add_argument("--shape", type=shape_arg, action="append", metavar="NAME=VALUE",
                   help="change the data's shape, e.g. orders_per_user=10, page_views_per_user=60, "
                        "users_per_merchant=100. Repeatable.")
    p.add_argument("--rows-per-chunk", type=int, default=100_000,
                   help="rows per chunk transaction (default 100000)")
    p.add_argument("--maintenance-work-mem", default="1GB", help="for index builds (default 1GB)")
    p.add_argument("--parallel-maintenance-workers", type=int, default=2,
                   help="max_parallel_maintenance_workers for index builds (default 2)")
    p.add_argument("--no-validate-fks", dest="validate_fks", action="store_false",
                   help="leave foreign keys NOT VALID (skips a full scan per foreign key)")
    p.add_argument("--dry-run", action="store_true", help="print the plan for --size and exit")
    p.add_argument("--reset", action="store_true", help="drop the load-test tables first (needs --yes)")
    p.add_argument("--yes", action="store_true", help="confirm --reset")
    args = p.parse_args()
    if not args.dry_run and not args.url:
        p.error("--url or DATABASE_URL is required")
    configure_stdout()
    main_phases(args)


if __name__ == "__main__":
    main()
