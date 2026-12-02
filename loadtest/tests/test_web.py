"""HTTP layer: access rules and controls. The databases may be unreachable."""

import pytest
from starlette.testclient import TestClient

from pgload.web import create_app

NOWHERE = "postgresql://u:p@127.0.0.1:9/none"  # port 9: nothing listens
BASE = {"PGM_DEV": "1", "HEROKU_DATABASE_URL": NOWHERE, "RENDER_DATABASE_URL": NOWHERE.replace("none", "other")}
H = {"X-Loadtest-Request": "1", "Content-Type": "application/json"}


@pytest.fixture
def client():
    with TestClient(create_app(BASE)) as c:
        yield c


def test_needs_an_identity_provider_outside_dev():
    with pytest.raises(SystemExit, match="AUTH_ISSUER"):
        create_app({k: v for k, v in BASE.items() if k != "PGM_DEV"})
    with pytest.raises(SystemExit, match="AUTH_ISSUER"):
        create_app({**BASE, "RENDER": "true"})  # dev mode is ignored on Render


def test_starts_with_only_an_issuer_set():
    """As on Render: AUTH_ISSUER set, every other AUTH_* variable unset."""
    env = {k: v for k, v in BASE.items() if k != "PGM_DEV"}
    app = create_app({**env, "RENDER": "true", "AUTH_ISSUER": "https://issuer.example"})
    with TestClient(app) as c:
        assert c.get("/healthz").status_code == 200
        r = c.get("/api/state")  # no token: refused before any call to the issuer
        assert r.status_code == 401


def test_needs_a_database():
    with pytest.raises(SystemExit, match="DATABASE_URL"):
        create_app({"PGM_DEV": "1"})


def test_pages_and_state(client):
    assert client.get("/healthz").json() == {"ok": True}
    assert "pg-loadtest" in client.get("/").text
    s = client.get("/api/state").json()
    assert s["engine"]["active"] == "heroku" and s["engine"]["rps"] == 0
    assert set(s["engine"]["targets"]) == {"heroku", "render"}
    assert "p@" not in str(s["engine"]["targets"])  # no credentials in the UI
    q = client.get("/api/queries").json()
    assert len(q["queries"]) > 40 and "write" in q["kinds"]


def test_state_changes_need_the_custom_header(client):
    assert client.post("/api/control", json={"rps": 5}).status_code == 403
    r = client.post("/api/control", json={"rps": 5}, headers={**H, "Origin": "https://evil.example"})
    assert r.status_code == 403
    assert client.get("/api/state").json()["engine"]["rps"] == 0


def test_controls(client):
    r = client.post("/api/control", headers=H, json={
        "rps": 25, "target": "render", "writes": False, "weights": {"user_by_id": 0}, "concurrency": 8,
        "marker": "Load schema started"})
    assert r.status_code == 200
    e = client.get("/api/state").json()["engine"]
    assert (e["rps"], e["active"], e["writes"], e["weights"]["user_by_id"], e["concurrency"]) == (25, "render", False, 0, 8)
    assert e["write_pause_started"]
    client.post("/api/control", headers=H, json={"writes": True})
    e = client.get("/api/state").json()["engine"]
    assert e["writes"] and len(e["write_downtimes"]) == 1 and e["write_downtimes"][0]["target"] == "render"
    texts = [x["text"] for x in e["events"]]
    assert any("Load schema started" in t for t in texts) and any("switched" in t for t in texts)
    # the rate dial is capped
    client.post("/api/control", headers=H, json={"rps": 10 ** 9})
    assert client.get("/api/state").json()["engine"]["rps"] == 2000
    assert client.post("/api/control", headers=H, json={"target": "elsewhere"}).status_code == 400
