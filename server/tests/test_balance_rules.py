import asyncio

import httpx
from fastapi.testclient import TestClient
from sqlalchemy import select

from test_core import FakeUpstream, balance, core, settings  # noqa: F401
from test_snapshots import enable_snapshot_job  # noqa: F401
from tokenwatch.api import create_app
from tokenwatch.collectors import evaluate_snapshot, parse_balances
from tokenwatch.db import Coin, Event, Job, Rule, Snapshot


def test_snapshot_balance_rules(core):
    store, fake, clock, _, collectors = core
    with store.begin() as db:
        db.add(Coin(id="other", symbol="OTHER", pricing_id="abc", status="pending_support"))
        db.add_all([
            Rule(name="all", enabled=True, source="balance_diff", level="normal", push=True,
                 conditions={"coins_include": ["ABC"], "min_units": 5, "min_balance_change_pct": 20}),
            Rule(name="decrease", enabled=True, source="balance_diff", level="normal", push=False,
                 conditions={"coins_include": ["other"], "entities_include": ["down"], "direction": "decrease",
                             "min_units": 5, "min_balance_change_pct": 20}),
            Rule(name="excluded", enabled=True, source="balance_diff", level="normal", push=False,
                 conditions={"entities_include": ["down"], "entities_exclude": ["down"]}),
        ])
        job = db.scalar(select(Job).where(Job.kind == "snapshots"))
        job.interval_seconds = 1
        job_id = job.id
    first = [balance("up", 10), balance("down", 20), balance("gone", 30), balance("zero", 0),
             {**balance("null", 1), "balanceUnit": None}]
    second = [balance("up", 15), balance("down", 15), balance("new", 6), balance("zero", 7),
              balance("null", 8), {**balance("missing", 1), "balanceUnit": None}, balance("small", 4)]
    fake.responses.extend([first, second])
    with store() as db:
        job = db.get(Job, job_id)
    asyncio.run(collectors.snapshots(job))
    with store.begin() as db:
        assert not db.scalars(select(Event)).all()
        db.scalar(select(Snapshot)).truncated = True
    clock.value += 2
    asyncio.run(collectors.snapshots(job))
    with store.begin() as db:
        events = db.scalars(select(Event)).all()
        assert len(events) == 6
        by_key = {(e.coin_id, e.data["entity_id"]): e.data for e in events}
        assert set(by_key) == {("ABC", x) for x in ("up", "down", "new", "zero", "null")} | {("other", "down")}
        assert by_key["ABC", "up"]["balance_change_pct"] == 50
        assert by_key["other", "down"]["change_units"] == -5
        assert by_key["other", "down"]["balance_change_pct"] == -25
        assert all(by_key["ABC", x]["new"] and by_key["ABC", x]["balance_change_pct"] is None
                   for x in ("new", "zero", "null"))
        assert by_key["ABC", "new"]["direction"] == "increase"
        snapshot = db.scalar(select(Snapshot).order_by(Snapshot.id.desc()))
        evaluate_snapshot(db, snapshot, parse_balances(second))
        db.flush()
        assert len(db.scalars(select(Event)).all()) == 6


def test_balance_rule_validation(settings):
    app = create_app(settings, FakeUpstream(), catalog_transport=httpx.MockTransport(lambda req: httpx.Response(500)),
                     run_scheduler=False)
    body = {"name": "test", "enabled": True, "source": "balance_diff", "level": "normal", "push": False}
    with TestClient(app) as client:
        client.headers["Authorization"] = "Bearer test-token"
        for condition in ({"min_usd": 1}, {"min_usd_exclusive": 1}, {"min_units": -1}):
            assert client.post("/rules", json={**body, "conditions": condition}).status_code == 422
        for condition in ({"min_units": 1}, {"min_balance_change_pct": 1}):
            assert client.post("/rules", json={**body, "source": "transfer", "conditions": condition}).status_code == 422
        assert client.post("/rules", json={**body, "conditions": {"min_units": 1}}).status_code == 201
