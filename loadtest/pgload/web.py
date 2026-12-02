"""Load-test web app: dial traffic against Heroku or Render and watch Postgres.

Run: uvicorn --factory pgload.web:app_from_env --app-dir loadtest

Settings (environment):
  HEROKU_DATABASE_URL           source database (Heroku)
  RENDER_DATABASE_URL           destination database (Render); either may be unset
  LOADTEST_SCHEMA               schema holding the load-test tables (default public)
  LOADTEST_TARGET               where traffic starts: heroku (default) or render
  LOADTEST_MAX_RPS              ceiling for the rate dial (default 2000)
  LOADTEST_CONCURRENCY          requests in flight, and load pool size, per database (default 32)
  LOADTEST_STATEMENT_TIMEOUT_MS statement_timeout for load queries (default 5000)
  LOADTEST_STATS_INTERVAL       seconds between Postgres readouts (default 5)

Access works like pg-migrate's web app (app/pgmigrate/auth.py, reused here):
every request except /healthz needs a valid access token from Render's
service authentication (AUTH_ISSUER and friends). PGM_DEV=1 switches it off
for local development and is ignored on Render. State-changing requests also
need X-Loadtest-Request: 1, JSON, and a same-origin Origin.
"""

from __future__ import annotations

import contextlib
import datetime
import decimal
import json
import logging
import os
import sys
from pathlib import Path
from urllib.parse import urlsplit

from starlette.applications import Starlette
from starlette.middleware import Middleware
from starlette.middleware.base import BaseHTTPMiddleware
from starlette.requests import Request
from starlette.responses import FileResponse, Response
from starlette.responses import JSONResponse as _JSONResponse
from starlette.routing import Mount, Route
from starlette.staticfiles import StaticFiles

from .engine import Engine
from .pgstats import Collector
from .queries import ALL, KINDS
from .targets import Target
from .validate import Validator

# Reuse pg-migrate's token verification rather than a second copy of it.
_APP_DIR = Path(__file__).resolve().parents[2] / "app"
if _APP_DIR.is_dir() and str(_APP_DIR) not in sys.path:
    sys.path.append(str(_APP_DIR))
from pgmigrate.auth import AuthError, Authenticator, settings_from_env  # noqa: E402

log = logging.getLogger("pgload.web")
STATIC = Path(__file__).parent / "static"
LABELS = {"heroku": "Heroku", "render": "Render"}


def _default(o):
    if isinstance(o, decimal.Decimal):
        return float(o)
    if isinstance(o, (datetime.datetime, datetime.date)):
        return o.isoformat()
    return str(o)


class JSONResponse(_JSONResponse):
    """Postgres values (numeric, timestamps) in readouts serialize as numbers and ISO strings."""

    def render(self, content) -> bytes:
        return json.dumps(content, default=_default, ensure_ascii=False, separators=(",", ":")).encode()


def err(status: int, message: str) -> JSONResponse:
    return JSONResponse({"error": message}, status_code=status)


def _int(get, key: str, default: int) -> int:
    v = get(key)
    try:
        return int(v) if v not in (None, "") else default
    except ValueError:
        raise SystemExit(f"{key} must be a whole number, got {v!r}") from None


def create_app(env: dict | None = None, *, authenticator: Authenticator | None = None) -> Starlette:
    env = dict(os.environ if env is None else env)

    def get(name: str) -> str:
        # Unset reads as "", trimmed, as pg-migrate's config does: its
        # settings_from_env (reused below) calls .split() on optional values.
        return (env.get(name) or "").strip()
    on_render = get("RENDER") == "true"
    dev = get("PGM_DEV") == "1" and not on_render
    if authenticator is None and (settings := settings_from_env(get)) is not None:
        authenticator = Authenticator(settings)
    if authenticator is None:
        if not dev:
            raise SystemExit("Set AUTH_ISSUER (your identity provider) so every request's access token can be "
                             "verified. PGM_DEV=1 turns authentication off for local development, and is ignored "
                             "on Render.")
        log.warning("PGM_DEV=1 and no AUTH_ISSUER: authentication is OFF. Use this only on 127.0.0.1.")

    schema = get("LOADTEST_SCHEMA") or "public"
    concurrency = _int(get, "LOADTEST_CONCURRENCY", 32)
    timeout_ms = _int(get, "LOADTEST_STATEMENT_TIMEOUT_MS", 5000)
    targets: dict[str, Target] = {}
    for name, var in (("heroku", "HEROKU_DATABASE_URL"), ("render", "RENDER_DATABASE_URL")):
        if get(var):
            targets[name] = Target(name, LABELS[name], get(var), schema=schema, pool_size=concurrency,
                                   statement_timeout_ms=timeout_ms)
    if not targets:
        raise SystemExit("Set HEROKU_DATABASE_URL and/or RENDER_DATABASE_URL.")
    first = (get("LOADTEST_TARGET") or "heroku").lower()
    if first not in targets:
        first = next(iter(targets))
    engine = Engine(targets, active=first, max_rps=float(_int(get, "LOADTEST_MAX_RPS", 2000)),
                    concurrency=concurrency)
    collector = Collector(targets, schema, interval=float(_int(get, "LOADTEST_STATS_INTERVAL", 5)))
    validator = Validator(targets, schema)

    @contextlib.asynccontextmanager
    async def lifespan(app):
        for t in targets.values():
            await t.open()
        engine.start()
        collector.start()
        try:
            yield
        finally:
            await engine.stop()
            await collector.stop()
            for t in targets.values():
                await t.close()

    def who(request: Request) -> str:
        return getattr(request.state, "user", "") or ""

    async def index(request: Request) -> Response:
        return FileResponse(STATIC / "index.html")

    async def healthz(request: Request) -> Response:
        return JSONResponse({"ok": True})

    async def state(request: Request) -> Response:
        try:
            seconds = max(30, min(900, int(request.query_params.get("seconds", "300"))))
        except ValueError:
            seconds = 300
        v = validator.view()
        return JSONResponse({
            "user": who(request), "schema": schema,
            "engine": engine.view(), "series": engine.series(seconds),
            "pg": collector.latest, "pg_history": collector.history,
            "validation": {"running": v["running"], "progress": v["progress"],
                           "finished_at": (v["result"] or {}).get("finished_at"),
                           "summary": (v["result"] or {}).get("summary")},
        })

    async def catalog(request: Request) -> Response:
        return JSONResponse({"kinds": KINDS, "queries": [q.describe() for q in ALL.values()]})

    async def validation(request: Request) -> Response:
        return JSONResponse(validator.view())

    async def body(request: Request) -> dict:
        try:
            data = await request.json()
        except ValueError:
            return {}
        return data if isinstance(data, dict) else {}

    async def control(request: Request) -> Response:
        b = await body(request)
        user = who(request)
        try:
            if "target" in b:
                engine.set_target(str(b["target"]), user)
            if "rps" in b:
                engine.set_rps(float(b["rps"]))
            if "writes" in b:
                engine.set_writes(bool(b["writes"]), user)
            if "paused" in b:
                engine.set_paused(bool(b["paused"]))
            if "weights" in b and isinstance(b["weights"], dict):
                engine.set_weights({k: float(v) for k, v in b["weights"].items()})
            if "concurrency" in b:
                await engine.set_concurrency(int(b["concurrency"]))
            if "statement_timeout_ms" in b:
                ms = max(100, min(600_000, int(b["statement_timeout_ms"])))
                for t in targets.values():
                    await t.set_statement_timeout(ms)
                engine.event("timeout", f"statement_timeout {ms} ms")
            if b.get("reset_stats"):
                engine.reset_stats()
            if b.get("marker"):
                engine.event("marker", str(b["marker"])[:200] + (f" ({user})" if user else ""))
        except (TypeError, ValueError) as e:
            return err(400, str(e))
        return JSONResponse({"ok": True, "engine": engine.view()})

    async def run_validation(request: Request) -> Response:
        b = await body(request)
        started = validator.start(parity=bool(b.get("parity", True)))
        if started:
            engine.event("validation", "index and collation checks started" + (f" by {who(request)}" if who(request) else ""))
        return JSONResponse({"started": started, **validator.view()}, status_code=202 if started else 409)

    routes = [
        Route("/", index), Route("/healthz", healthz),
        Route("/api/state", state), Route("/api/queries", catalog),
        Route("/api/validation", validation),
        Route("/api/control", control, methods=["POST"]),
        Route("/api/validate", run_validation, methods=["POST"]),
        Mount("/static", StaticFiles(directory=STATIC), name="static"),
    ]
    app = Starlette(routes=routes, lifespan=lifespan, middleware=[Middleware(Guard, authenticator=authenticator)])
    app.state.engine, app.state.collector, app.state.validator = engine, collector, validator
    app.state.targets = targets
    return app


class Guard(BaseHTTPMiddleware):
    """Authentication on every request but /healthz, then cross-site request checks
    (same rules as pg-migrate's web app)."""

    def __init__(self, app, authenticator: Authenticator | None):
        super().__init__(app)
        self.auth = authenticator

    async def dispatch(self, request: Request, call_next):
        if request.url.path == "/healthz":
            return await call_next(request)
        if self.auth is None:
            request.state.user = "dev"
        else:
            raw = request.headers.get(self.auth.header)
            try:
                claims = await self.auth.verify(raw)
            except AuthError as e:
                log.warning("refused %s %s: %s (%d). Token: %s", request.method, request.url.path, e, e.status,
                            self.auth.describe_token(raw))
                return err(e.status, str(e))
            request.state.user = self.auth.user_of(claims)
        if request.method not in ("GET", "HEAD"):
            if request.headers.get("x-loadtest-request") != "1" or \
                    not request.headers.get("content-type", "").startswith("application/json"):
                return err(403, "missing request header")
            origin = request.headers.get("origin")
            if origin and urlsplit(origin).netloc.lower() != (request.headers.get("host") or "").lower():
                return err(403, "cross-origin request refused")
        resp = await call_next(request)
        h = resp.headers
        h["X-Content-Type-Options"] = "nosniff"
        h["Referrer-Policy"] = "no-referrer"
        h["X-Frame-Options"] = "DENY"
        h["Cache-Control"] = "no-store"
        h["Content-Security-Policy"] = (
            "default-src 'self'; script-src 'self'; style-src 'self' 'unsafe-inline' https://fonts.googleapis.com; "
            "font-src 'self' https://fonts.gstatic.com; img-src 'self' data:; connect-src 'self'; "
            "frame-ancestors 'none'; base-uri 'none'; form-action 'self'")
        if request.url.scheme == "https" or request.headers.get("x-forwarded-proto") == "https":
            h["Strict-Transport-Security"] = "max-age=31536000"
        return resp


def app_from_env() -> Starlette:
    """Entry point: uvicorn --factory pgload.web:app_from_env --app-dir loadtest"""
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s %(message)s")
    return create_app()
