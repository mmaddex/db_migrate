"""Open-loop load generator.

Every 10 ms the scheduler starts as many requests as the target rate calls
for, whether or not earlier ones have finished, the way real traffic
arrives. Each request takes a connection from the active target's pool and
runs one query from the mix. If the number in flight reaches the concurrency
limit, the request is counted as "shed" instead of queueing, so the
achieved rate falls below the target and the readout shows it.

Switching the target sends new requests to the other database; requests in
flight finish where they started. Pausing writes takes write queries out of
the mix, as Heroku maintenance mode would.

For the history (history.py), each second also keeps a latency histogram, and
each query a per-minute tally (QueryMinute). Every event goes to on_event.
After a restart, restore() puts the saved timeline back in front of the new one.
"""

from __future__ import annotations

import asyncio
import bisect
import collections
import logging
import random
import time
from dataclasses import dataclass, field

import psycopg
from psycopg_pool import PoolTimeout

from . import hist
from .queries import ALL, Query
from .targets import Target

log = logging.getLogger("pgload.engine")
WINDOW = 900          # seconds of per-second history kept for charts
LAT_KEEP = 2000       # latency samples kept per second
TICK = 0.01
QUERY_MINUTES_KEPT = 10  # minutes of per-query tallies kept for the history writer to collect


def pct(sorted_vals: list[float], p: float) -> float | None:
    if not sorted_vals:
        return None
    k = min(len(sorted_vals) - 1, max(0, int(round(p / 100 * (len(sorted_vals) - 1)))))
    return sorted_vals[k]


@dataclass
class Second:
    t: int
    target: str
    rps_target: float
    started: int = 0
    ok: int = 0
    err: int = 0
    shed: int = 0
    writes: int = 0
    lat: list = field(default_factory=list)
    seen: int = 0
    hist: dict = field(default_factory=dict)

    def add_latency(self, ms: float) -> None:
        b = hist.bucket(ms)
        self.hist[b] = self.hist.get(b, 0) + 1
        self.seen += 1
        if len(self.lat) < LAT_KEEP:
            self.lat.append(ms)
        else:  # reservoir sampling keeps the percentiles honest at high rates
            j = random.randrange(self.seen)
            if j < LAT_KEEP:
                self.lat[j] = ms

    def summary(self) -> dict:
        s = sorted(self.lat)
        return {"t": self.t, "target": self.target, "rps_target": self.rps_target, "started": self.started,
                "ok": self.ok, "err": self.err, "shed": self.shed, "writes": self.writes,
                "p50": pct(s, 50), "p95": pct(s, 95), "p99": pct(s, 99)}


@dataclass
class QueryMinute:
    """One query's results on one database in one minute, for the history."""
    ok: int = 0
    err: int = 0
    rows: int = 0
    hist: dict = field(default_factory=dict)
    errors: dict = field(default_factory=dict)  # code -> [count, last message]


class QueryStats:
    def __init__(self):
        self.ok = 0
        self.err = 0
        self.rows = 0
        self.lat = collections.deque(maxlen=1000)
        self.recent = collections.deque()  # (t, ok) for rate
        self.last_error: dict | None = None
        self.by_target = collections.Counter()

    def view(self, now: float) -> dict:
        while self.recent and self.recent[0][0] < now - 10:
            self.recent.popleft()
        s = sorted(self.lat)
        return {"ok": self.ok, "err": self.err, "rows": self.rows, "rps": len(self.recent) / 10,
                "err_recent": sum(1 for _, ok in self.recent if not ok),
                "p50": pct(s, 50), "p95": pct(s, 95), "p99": pct(s, 99), "last_error": self.last_error,
                "by_target": dict(self.by_target)}


class Engine:
    def __init__(self, targets: dict[str, Target], *, active: str, max_rps: float, concurrency: int):
        self.targets = targets
        self.active = active
        self.max_rps = max_rps
        self.rps = 0.0
        self.writes = True
        self.paused = False
        self.concurrency = concurrency
        self.weights = {name: q.weight for name, q in ALL.items()}
        self.inflight = 0
        self.inflight_by_target = collections.Counter()
        self.seconds: collections.deque[Second] = collections.deque(maxlen=WINDOW)
        self.qstats = {name: QueryStats() for name in ALL}
        self.errors: collections.deque[dict] = collections.deque(maxlen=100)
        self.events: collections.deque[dict] = collections.deque(maxlen=500)
        self.totals = collections.Counter()
        self.write_pause_started: float | None = None
        self.write_downtimes: list[dict] = []
        self.started_at = time.time()
        self._tasks: set[asyncio.Task] = set()
        self._task: asyncio.Task | None = None
        self._pick_cache: tuple | None = None
        self.qminutes: dict[int, dict[tuple[str, str], QueryMinute]] = {}
        self.restored_series: list[dict] = []  # seconds from before a restart (restore)
        self.on_event = None  # called with every event dict (history.py saves them)
        self.event("engine", f"app started; traffic goes to {self.targets[active].label}")

    # ------------------------------------------------------------ control
    def event(self, kind: str, text: str, **extra) -> dict:
        e = {"t": time.time(), "kind": kind, "text": text, **extra}
        self.events.append(e)
        log.info("event %s: %s", kind, text)
        if self.on_event:
            self.on_event(e)
        return e

    def restore(self, events: list[dict], series: list[dict]) -> None:
        """Put the timeline saved before a restart in front of this run's: events, the
        write pauses among them, and the last few minutes of per-second results."""
        self.events = collections.deque([*events, *self.events], maxlen=self.events.maxlen)
        pauses = [e["pause"] for e in events if e.get("kind") == "writes" and isinstance(e.get("pause"), dict)]
        self.write_downtimes = pauses + self.write_downtimes
        first = self.seconds[0].t if self.seconds else int(time.time())
        self.restored_series = [s for s in series if s["t"] < first][-WINDOW:]

    def set_rps(self, rps: float) -> None:
        rps = max(0.0, min(float(rps), self.max_rps))
        if rps != self.rps:
            self.event("rps", f"rate {self.rps:g} → {rps:g} req/s")
        self.rps = rps

    def set_writes(self, on: bool, who: str = "") -> None:
        if on == self.writes:
            return
        self.writes = on
        self._pick_cache = None
        if not on:
            self.write_pause_started = time.time()
            self.event("writes", "writes paused" + (f" by {who}" if who else ""))
        else:
            dur = time.time() - self.write_pause_started if self.write_pause_started else 0
            pause = {"from": self.write_pause_started, "to": time.time(), "seconds": dur, "target": self.active}
            self.write_downtimes.append(pause)
            self.write_pause_started = None
            self.event("writes", f"writes resumed on {self.targets[self.active].label} after {dur:.1f} s"
                       + (f" by {who}" if who else ""), pause=pause)

    def set_paused(self, paused: bool) -> None:
        if paused != self.paused:
            self.paused = paused
            self.event("pause", "all traffic paused" if paused else "traffic resumed")

    def set_target(self, name: str, who: str = "") -> None:
        if name not in self.targets:
            raise ValueError(f"unknown target {name}")
        if name != self.active:
            old = self.active
            self.active = name
            self.event("target", f"traffic switched from {self.targets[old].label} to {self.targets[name].label}"
                       + (f" by {who}" if who else ""), target=name)

    def set_weights(self, weights: dict) -> None:
        for k, v in weights.items():
            if k in self.weights:
                self.weights[k] = max(0.0, float(v))
        self._pick_cache = None

    async def set_concurrency(self, n: int) -> None:
        n = max(1, min(int(n), 500))
        if n != self.concurrency:
            self.concurrency = n
            for t in self.targets.values():
                await t.resize(n)
            self.event("concurrency", f"concurrency limit {n}")

    def reset_stats(self) -> None:
        self.qstats = {name: QueryStats() for name in ALL}
        self.errors.clear()
        self.totals.clear()
        self.event("stats", "query statistics reset")

    # ------------------------------------------------------------- running
    def start(self) -> None:
        self._task = asyncio.create_task(self._loop(), name="pgload-scheduler")

    async def stop(self) -> None:
        self.event("engine", "app stopping")
        if self._task:
            self._task.cancel()
            try:
                await self._task
            except asyncio.CancelledError:
                pass
        for t in list(self._tasks):
            t.cancel()

    def _picker(self) -> tuple[list[str], list[float]]:
        if self._pick_cache is None:
            names, cum, acc = [], [], 0.0
            for name, w in self.weights.items():
                if w <= 0 or (ALL[name].write and not self.writes):
                    continue
                acc += w
                names.append(name)
                cum.append(acc)
            self._pick_cache = (names, cum)
        return self._pick_cache

    def _second(self, now: float) -> Second:
        t = int(now)
        if not self.seconds or self.seconds[-1].t != t:
            # Fill gaps so charts stay continuous.
            if self.seconds and t - self.seconds[-1].t > 1:
                for g in range(max(self.seconds[-1].t + 1, t - 5), t):
                    self.seconds.append(Second(g, self.active, 0 if self.paused else self.rps))
            self.seconds.append(Second(t, self.active, 0 if self.paused else self.rps))
        return self.seconds[-1]

    async def _loop(self) -> None:
        due = 0.0
        last = time.monotonic()
        while True:
            await asyncio.sleep(TICK)
            now_m = time.monotonic()
            dt, last = now_m - last, now_m
            sec = self._second(time.time())
            if self.paused or self.rps <= 0:
                due = 0.0
                continue
            due = min(due + self.rps * dt, self.rps + 1)  # cap the burst after a stall
            names, cum = self._picker()
            if not names:
                due = 0.0
                continue
            target = self.targets[self.active]
            # Samples load in the background; don't send requests until they're in.
            if not target.params.ready:
                self._refresh_params(target)
                due = 0.0
                continue
            while due >= 1:
                due -= 1
                sec.started += 1
                # The pool may be capped below the concurrency (Target.pool_max):
                # count the excess as shed rather than queue it for a connection.
                if self.inflight >= self.concurrency or self.inflight_by_target[target.name] >= target.pool_max:
                    sec.shed += 1
                    self.totals["shed"] += 1
                    continue
                name = names[bisect.bisect_right(cum, random.random() * cum[-1])] if len(names) > 1 else names[0]
                self.inflight += 1
                self.inflight_by_target[target.name] += 1
                task = asyncio.create_task(self._one(ALL[name], target))
                self._tasks.add(task)
                task.add_done_callback(self._tasks.discard)
            if time.monotonic() - target.params.s.loaded_at > target.params.REFRESH:
                self._refresh_params(target)

    def _refresh_params(self, target: Target) -> None:
        if target.params.loading:
            return
        task = asyncio.create_task(target.params.ensure())
        self._tasks.add(task)
        task.add_done_callback(self._tasks.discard)

    async def _one(self, q: Query, target: Target) -> None:
        t0 = time.perf_counter()
        ok, rows, err = False, 0, None
        try:
            async with target.pool.connection(timeout=2.0) as conn:
                rows = await q.run(conn, target.params)
            ok = True
        except PoolTimeout:
            err = {"code": "POOL", "message": "no connection available within 2 s (database unreachable or "
                                              "pool exhausted)"}
        except psycopg.Error as e:
            diag = getattr(e, "diag", None)
            err = {"code": getattr(e, "sqlstate", None) or type(e).__name__,
                   "message": (getattr(diag, "message_primary", None) or str(e) or type(e).__name__).strip()[:300]}
        except (IndexError, ValueError, KeyError) as e:  # empty sample lists etc.
            err = {"code": "PARAMS", "message": f"{type(e).__name__}: {e}"[:300]}
        except asyncio.CancelledError:
            raise
        except Exception as e:  # noqa: BLE001 - never kill the loop
            err = {"code": type(e).__name__, "message": str(e)[:300]}
        finally:
            self.inflight -= 1
            self.inflight_by_target[target.name] -= 1
        ms = (time.perf_counter() - t0) * 1000
        now = time.time()
        sec = self._second(now)
        qm = self._query_minute(now, q.name, target.name)
        qs = self.qstats[q.name]
        qs.recent.append((now, ok))
        qs.by_target[target.name] += 1
        if q.write:
            sec.writes += 1
        if ok:
            sec.ok += 1
            sec.add_latency(ms)
            qs.ok += 1
            qs.rows += rows or 0
            qs.lat.append(ms)
            self.totals["ok"] += 1
            qm.ok += 1
            qm.rows += rows or 0
            b = hist.bucket(ms)
            qm.hist[b] = qm.hist.get(b, 0) + 1
        else:
            sec.err += 1
            qs.err += 1
            self.totals["err"] += 1
            e = {"t": now, "query": q.name, "target": target.name, **err}
            qs.last_error = e
            self.errors.append(e)
            qm.err += 1
            n, _ = qm.errors.get(err["code"], (0, ""))
            qm.errors[err["code"]] = [n + 1, err["message"]]

    def _query_minute(self, now: float, query: str, target: str) -> QueryMinute:
        m = int(now // 60) * 60
        bucket = self.qminutes.get(m)
        if bucket is None:
            bucket = self.qminutes[m] = {}
            for old in [k for k in self.qminutes if k < m - QUERY_MINUTES_KEPT * 60]:
                del self.qminutes[old]
        qm = bucket.get((query, target))
        if qm is None:
            qm = bucket[(query, target)] = QueryMinute()
        return qm

    def take_query_minutes(self, before: float) -> dict[int, dict[tuple[str, str], QueryMinute]]:
        """Remove and return the per-query tallies of minutes that ended before `before`."""
        done = {m: v for m, v in self.qminutes.items() if m + 60 <= before}
        for m in done:
            del self.qminutes[m]
        return done

    # --------------------------------------------------------------- views
    def series(self, seconds: int = 300) -> list[dict]:
        now = int(time.time())
        return ([s for s in self.restored_series if s["t"] >= now - seconds]
                + [s.summary() for s in self.seconds if s.t >= now - seconds and s.t < now])

    def view(self) -> dict:
        now = time.time()
        last = [s for s in self.seconds if now - 11 <= s.t < now - 1]
        lat = sorted(x for s in last for x in s.lat)
        n = max(1, len(last))
        return {
            "active": self.active, "rps": self.rps, "max_rps": self.max_rps, "writes": self.writes,
            "paused": self.paused, "concurrency": self.concurrency, "inflight": self.inflight,
            "inflight_by_target": dict(self.inflight_by_target), "weights": self.weights,
            "now": {"rps": sum(s.ok + s.err for s in last) / n, "ok": sum(s.ok for s in last) / n,
                    "err": sum(s.err for s in last) / n, "shed": sum(s.shed for s in last) / n,
                    "p50": pct(lat, 50), "p95": pct(lat, 95), "p99": pct(lat, 99)},
            "totals": dict(self.totals), "started_at": self.started_at,
            "write_pause_started": self.write_pause_started, "write_downtimes": self.write_downtimes[-10:],
            "queries": {name: qs.view(now) for name, qs in self.qstats.items()},
            "errors": list(self.errors)[-30:][::-1],
            "events": list(self.events)[-200:],
            "limit": min(self.concurrency, self.targets[self.active].pool_max),
            "targets": {k: t.view() for k, t in self.targets.items()},
        }
