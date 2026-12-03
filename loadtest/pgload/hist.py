"""Latency histograms that add up.

Percentiles of a long range can't be built from per-second percentiles, so
the history keeps latencies as counts in log-spaced buckets instead: eight
buckets per doubling, from 0.05 ms to about 200 s. Adding histograms is exact,
and a percentile read from one is within about 4.5% of the true value (each
bucket reports its geometric midpoint).

A histogram is a dict {bucket: count}. Stored, it is packed as the first
non-empty bucket plus the counts from there to the last non-empty one.
"""

from __future__ import annotations

import math

BASE_MS = 0.05
PER_DOUBLING = 8
BUCKETS = 176  # BASE_MS * 2 ** (176 / 8) ≈ 210 s


def bucket(ms: float) -> int:
    if ms <= BASE_MS:
        return 0
    return min(BUCKETS - 1, int(math.log2(ms / BASE_MS) * PER_DOUBLING))


def value(i: int) -> float:
    """Midpoint (geometric) of bucket i, in ms."""
    return BASE_MS * 2 ** ((i + 0.5) / PER_DOUBLING)


def add(into: dict, other: dict) -> dict:
    for i, n in other.items():
        into[i] = into.get(i, 0) + n
    return into


def percentiles(h: dict, ps=(50, 95, 99)) -> list[float | None]:
    total = sum(h.values())
    if not total:
        return [None for _ in ps]
    out = []
    items = sorted(h.items())
    for p in ps:
        rank = max(1, math.ceil(p / 100 * total))
        acc = 0
        for i, n in items:
            acc += n
            if acc >= rank:
                out.append(value(i))
                break
    return out


def pack(h: dict) -> tuple[int | None, list[int] | None]:
    keys = [i for i, n in h.items() if n]
    if not keys:
        return None, None
    lo, hi = min(keys), max(keys)
    return lo, [h.get(i, 0) for i in range(lo, hi + 1)]


def unpack(lo: int | None, counts: list[int] | None) -> dict:
    if lo is None or not counts:
        return {}
    return {lo + k: n for k, n in enumerate(counts) if n}
