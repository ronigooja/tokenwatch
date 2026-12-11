import asyncio
from datetime import datetime

from fastapi.testclient import TestClient
import pytest
from sqlalchemy import select, text

from test_core import balance, core, settings  # noqa: F401
from tokenwatch.api import create_app
from tokenwatch.collectors import BALANCE_PATH, Collectors, parse_balances
from tokenwatch.db import Account, Coin, CoinPrice, Exclusion, Job, Snapshot, SnapshotBoost, SnapshotBoostSchedule, SnapshotCapture, SnapshotRow, SnapshotSchedule, open_store
from tokenwatch.scheduler import RequestGate, Scheduler
from tokenwatch.upstream import RateLimited


@pytest.fixture
def enable_snapshot_job():
    return True


def test_snapshot_parser_ignores_token_balances():
    payload = balance("entity", 7)
    payload["tokenBalances"] = [{"balanceUnit": 7, "balanceUsd": 700}]
    row, = parse_balances([payload], require_totals=True)
    assert row["balance_unit"] == 7 and row["balance_usd"] == 700
    assert "token_balances" not in row


def test_boost_extra_slot_preserves_base_rotation(core):
    store, fake, clock, gate, collectors = core
    with store.begin() as db:
        db.add(Coin(id="other", symbol="OTHER", pricing_id="other", status="supported"))
        db.add(SnapshotBoost(pricing_id="abc", interval_seconds=100, until=5000))
        job = db.scalar(select(Job).where(Job.kind == "snapshots"))
        job.interval_seconds = 400
        job_id = job.id
    fake.responses.extend([[], [], []])
    async def run():
        with store() as db:
            job = db.get(Job, job_id)
        await collectors.snapshots(job)
        with store() as db:
            base_at = db.get(SnapshotSchedule, 1).next_slot_at
            assert db.get(SnapshotCapture, "abc").last_attempt_at == 1000
        clock.value = 1100
        await collectors.snapshot_boosts(job)
        with store() as db:
            assert db.get(SnapshotSchedule, 1).next_slot_at == base_at == 1200
            assert db.get(SnapshotCapture, "abc").last_attempt_at == 1000
            assert db.get(SnapshotBoostSchedule, 1).next_slot_at == 1300
        clock.value = 1200
        await collectors.snapshots(job)
        assert [call[2]["pricingIds"] for call in fake.calls] == ["abc", "abc", "other"]
        with store.begin() as db:
            db.get(SnapshotBoost, "abc").until = 1200
        clock.value = 1300
        with pytest.raises(Exception) as exc:
            await collectors.snapshot_boosts(job)
        assert getattr(exc.value, "reason", None) == "waiting_for_snapshot_boost"
    asyncio.run(run())


def test_automatic_snapshot_rotation_waits_failure_and_restart(core, settings):
    store, fake, clock, gate, collectors = core
    with store.begin() as db:
        db.add_all([
            Coin(id="duplicate", symbol="ZZZ", pricing_id="abc", status="supported"),
            Coin(id="case", symbol="ABC", pricing_id="AbC", status="supported"),
            Coin(id="native:ZZ", symbol="NATIVE", pricing_id="native", status="supported"),
            Coin(id="excluded", symbol="AAA", pricing_id="excluded", status="supported"),
            Coin(id="pending", symbol="PENDING", pricing_id="pending", status="pending_support"),
            Coin(id="unmapped", symbol="UNMAPPED", status="supported"),
        ])
        db.flush()
        db.add(Exclusion(coin_id="excluded", reason="test"))
        for account in db.scalars(select(Account)):
            account.status = "paused"
        job = db.scalar(select(Job).where(Job.kind == "snapshots"))
        job.options = {"balance_min": 234567}
        job_id = job.id

    async def tick(scheduler):
        scheduler.tick()
        await asyncio.gather(*scheduler.running.values())

    async def run():
        scheduler = Scheduler(store, settings, {"snapshots": collectors.snapshots}, clock, gate)
        await tick(scheduler)
        assert not fake.calls
        with store.begin() as db:
            job = db.get(Job, job_id)
            assert job.enabled and job.interval_seconds == 86400
            job.interval_seconds = 300
            job.next_run = 0
        await tick(scheduler)
        with store() as db:
            assert db.get(Job, job_id).wait_reason == "no_eligible_account"
            assert db.get(SnapshotSchedule, 1).next_slot_at == 0
        clock.value += 500
        with store.begin() as db:
            for account in db.scalars(select(Account)):
                account.status = "active"
                account.available_at = 1600
        await tick(scheduler)
        with store() as db:
            assert db.get(Job, job_id).wait_reason == "waiting_for_account_request_gate"
            assert db.get(SnapshotSchedule, 1).next_slot_at == 0
            assert not db.scalars(select(SnapshotCapture)).all()
        assert not fake.calls
        fake.responses.extend([RateLimited(retry_after=1000), [balance(str(i)) for i in range(50)], [], []])
        clock.value = 1800
        await tick(scheduler)
        await tick(scheduler)
        with store() as db:
            assert db.get(Job, job_id).next_run == 1900
            assert db.get(Job, job_id).last_error == f"RateLimited on {BALANCE_PATH}"
            assert db.get(Account, "a").available_at == 2800
            assert db.get(Account, "a").status == "paused"
            assert db.get(SnapshotCapture, "AbC").last_captured_at is None
        assert [(account, params["pricingIds"]) for account, _, params in fake.calls] == [("a", "AbC")]
        clock.value = 1900
        await tick(scheduler)
        with store() as db:
            snapshot = db.scalar(select(Snapshot))
            assert snapshot.truncated and snapshot.automatic_pricing_id == "abc"
            assert snapshot.balance_min == 234567
            assert len(db.scalars(select(SnapshotRow)).all()) == 50
        with store.begin() as db:
            # Job reconfiguration or an interrupted scheduler can leave this due after restart.
            db.get(Job, job_id).next_run = 0
        reopened = open_store(settings.database)
        try:
            gate2 = RequestGate(reopened, fake, settings, clock=clock, sleep=clock.sleep)
            collector2 = Collectors(reopened, gate2, settings, clock=clock)
            resumed = Scheduler(reopened, settings, {"snapshots": collector2.snapshots}, clock, gate2)
            await tick(resumed)
            assert len(fake.calls) == 2
            with reopened() as db:
                assert db.get(Job, job_id).next_run == 2000
            clock.value = 2500
            await tick(resumed)
            await tick(resumed)
            assert len(fake.calls) == 3
            clock.value = 2600
            await tick(resumed)
        finally:
            reopened.kw["bind"].dispose()
        assert [params["pricingIds"] for _, _, params in fake.calls] == ["AbC", "abc", "native", "AbC"]
        assert all(path == BALANCE_PATH and params == {
            "interval": "7d", "orderBy": "balance_usd_pct_change", "orderDir": "desc", "limit": "50",
            "offset": "0", "pricingIds": params["pricingIds"], "balanceMin": "234567",
        } for _, path, params in fake.calls)

    asyncio.run(run())


def test_in_flight_snapshot_keeps_requested_identity_and_does_not_catch_up(core, settings):
    store, fake, clock, gate, collectors = core
    with store.begin() as db:
        job = db.scalar(select(Job).where(Job.kind == "snapshots"))
        job.enabled, job.interval_seconds = True, 100
        job_id = job.id

    get_json = fake.get_json

    async def slow_fetch(*args):
        clock.value += 300
        with store.begin() as db:
            db.get(Coin, "ABC").pricing_id = "different"
            db.add(Exclusion(coin_id="ABC", reason="operator change"))
        return await get_json(*args)

    fake.get_json = slow_fetch
    fake.responses.extend([[], []])

    async def run():
        scheduler = Scheduler(store, settings, {"snapshots": collectors.snapshots}, clock, gate)
        scheduler.tick()
        await asyncio.gather(*scheduler.running.values())
        scheduler.tick()
        assert not scheduler.running
        clock.value = 1400
        scheduler.tick()
        await asyncio.gather(*scheduler.running.values())
        assert len(fake.calls) == 1
        with store.begin() as db:
            assert db.get(Job, job_id).wait_reason == "no_eligible_snapshot_coin"
            db.delete(db.get(Exclusion, "ABC"))
            db.get(Coin, "ABC").symbol = "NEW"
        fake.get_json = get_json
        # The first newly eligible coin is picked up on the next tick, not in a week.
        clock.value = 1401
        scheduler.tick()
        await asyncio.gather(*scheduler.running.values())
        assert [params["pricingIds"] for _, _, params in fake.calls] == ["abc", "different"]

    asyncio.run(run())
    with store() as db:
        assert db.get(Job, job_id).next_run == 1501
        old = db.get(SnapshotCapture, "abc")
        assert old.last_captured_at == datetime.utcfromtimestamp(1300) and old.last_symbol == "ABC"
        snapshot_id = db.scalars(select(Snapshot.id).where(Snapshot.automatic_pricing_id == "abc")).one()
    app = create_app(settings, run_scheduler=False)
    with TestClient(app, headers={"Authorization": "Bearer test-token"}) as client:
        snapshots = {row["id"]: row for row in client.get("/snapshot-coins").json()}
        assert snapshots["abc"]["symbol"] == "ABC" and snapshots["abc"]["snapshot_count"] == 1
        assert snapshots["different"]["symbol"] == "NEW"
        assert [row["id"] for row in client.get("/snapshots", params={"coin_id": "abc"}).json()] == [snapshot_id]


def test_generic_failure_after_reservation_keeps_next_slot(core, settings):
    store, fake, clock, gate, collectors = core
    with store.begin() as db:
        db.add(Coin(id="B", symbol="B", status="supported", pricing_id="b"))
        job = db.scalar(select(Job).where(Job.kind == "snapshots"))
        job.interval_seconds = 200
        job_id = job.id
    fake.responses.extend([RuntimeError("synthetic post-reservation failure"), []])

    async def run():
        scheduler = Scheduler(store, settings, {"snapshots": collectors.snapshots}, clock, gate)
        scheduler.tick()
        await asyncio.gather(*scheduler.running.values())
        with store() as db:
            job = db.get(Job, job_id)
            assert job.next_run == 1100 and job.last_error == "RuntimeError on unknown"
            assert job.next_run == db.get(SnapshotSchedule, 1).next_slot_at
        clock.value = 1100
        scheduler.tick()
        await asyncio.gather(*scheduler.running.values())
        assert [params["pricingIds"] for _, _, params in fake.calls] == ["abc", "b"]

    asyncio.run(run())


def test_restart_after_unsettled_reservation_waits_a_fresh_slot(core, settings):
    store, fake, clock, gate, collectors = core
    with store.begin() as db:
        job = db.scalar(select(Job).where(Job.kind == "snapshots"))
        job.enabled, job.interval_seconds = True, 100
        job_id = job.id
        schedule = db.get(SnapshotSchedule, 1)
        schedule.next_slot_at, schedule.pending_spacing = 800, 100
        db.add(SnapshotCapture(pricing_id="abc", last_attempt_at=700))
    fake.responses.append([])

    async def run():
        scheduler = Scheduler(store, settings, {"snapshots": collectors.snapshots}, clock, gate)
        scheduler.tick()
        await asyncio.gather(*scheduler.running.values())
        assert not fake.calls
        with store() as db:
            assert db.get(Job, job_id).next_run == 1100
            assert db.get(SnapshotSchedule, 1).pending_spacing is None
        clock.value = 1100
        scheduler.tick()
        await asyncio.gather(*scheduler.running.values())
        assert len(fake.calls) == 1

    asyncio.run(run())


def test_entities_from_snapshots(settings):
    app = create_app(settings, run_scheduler=False)
    with TestClient(app) as client:
        assert client.get("/entities").status_code == 401
        client.headers.update({"Authorization": "Bearer test-token"})
        assert client.get("/entities").json() == []
        with app.state.store.begin() as db:
            db.add_all([Snapshot(id=1, created_at=datetime(2026, 1, 2), interval="7d", truncated=False),
                        Snapshot(id=2, created_at=datetime(2026, 1, 1), interval="7d", truncated=False),
                        Snapshot(id=3, created_at=datetime(2026, 1, 3), interval="7d", truncated=False)])
            db.flush()
            db.add_all([SnapshotRow(snapshot_id=1, entity_id="alpha", entity_name="New Name", entity_type="fund"),
                        SnapshotRow(snapshot_id=2, entity_id="alpha", entity_name="Old Name", entity_type="old"),
                        SnapshotRow(snapshot_id=3, entity_id="alpha", entity_type="exchange"),
                        SnapshotRow(snapshot_id=1, entity_id="beta", entity_name="New Name"),
                        SnapshotRow(snapshot_id=1, entity_id="null")])
        assert client.get("/entities").json() == [
            {"id": "null", "name": None, "entity_type": None},
            {"id": "alpha", "name": "New Name", "entity_type": "exchange"},
            {"id": "beta", "name": "New Name", "entity_type": None},
        ]
        assert [e["id"] for e in client.get("/entities", params={"q": "NEW", "limit": 1}).json()] == ["alpha"]
        assert [e["id"] for e in client.get("/entities", params={"q": "ET"}).json()] == ["beta"]
        assert client.get("/entities", params={"q": "Old Name"}).json() == []
        assert client.get("/entities", params={"q": "%"}).json() == []
        assert client.get("/entities", params={"limit": 0}).status_code == 422
        assert client.get("/entities", params={"limit": 5001}).status_code == 422


def test_snapshot_coin_changes_match_daily_entities(settings):
    app = create_app(settings, run_scheduler=False)
    with TestClient(app, headers={"Authorization": "Bearer test-token"}) as client:
        with app.state.store.begin() as db:
            db.add(Coin(id="x", symbol="X", pricing_id="x", status="supported"))
            for sid, day, hour in [(1, 10, 1), (2, 10, 2), (3, 9, 1), (4, 7, 1), (5, 3, 1)]:
                db.add(Snapshot(id=sid, created_at=datetime(2026, 1, day, hour), interval="7d",
                                automatic_pricing_id="x", truncated=False))
            db.flush()
            db.add_all([SnapshotRow(snapshot_id=sid, entity_id=entity, balance_unit=value)
                        for sid, entity, value in [(1, "a", 999), (2, "a", 30), (2, "b", 100),
                                                   (3, "a", 10), (3, "c", 1000), (4, "a", 0),
                                                   (5, "other", 10)]])
        coin = client.get("/snapshot-coins").json()[0]
        assert coin["holdings_units"] == 130
        assert coin["change_1d_units"] == 20 and coin["change_1d_percent"] == 200
        assert coin["change_3d_units"] == 30 and coin["change_3d_percent"] is None
        assert coin["change_7d_units"] is None and coin["change_7d_percent"] is None
        with app.state.store.begin() as db:
            db.delete(db.get(Snapshot, 3))
        coin = client.get("/snapshot-coins").json()[0]
        assert coin["change_1d_units"] is None and coin["change_1d_percent"] is None


def test_snapshot_api_filters_and_jobs(settings):
    app = create_app(settings, run_scheduler=False)
    headers = {"Authorization": "Bearer test-token"}
    captured_at = datetime(2026, 1, 1)
    # Treat the API identifier as opaque, including characters outside the CoinRef allowlist.
    exact_id = " AbC+/ Ω "
    with TestClient(app) as client:
        assert client.get("/snapshot-coins").status_code == 401
        client.headers.update(headers)
        with app.state.store.begin() as db:
            db.add_all([
                Coin(id="one", symbol="ZZZ", pricing_id=exact_id, status="supported"),
                Coin(id="two", symbol="AAA", pricing_id=exact_id, status="supported"),
                Coin(id="three", symbol="BBB", pricing_id=exact_id.lower(), status="supported"),
                Coin(id="four", symbol="CCC", pricing_id="lost", status="excluded"),
                Coin(id="five", symbol="DDD", pricing_id="expired", status="supported"),
                SnapshotCapture(pricing_id=exact_id, last_attempt_at=1000, last_captured_at=captured_at, last_symbol="AAA"),
                SnapshotCapture(pricing_id="lost", last_attempt_at=1000, last_captured_at=captured_at, last_symbol="OLD"),
                SnapshotCapture(pricing_id="expired", last_attempt_at=1000, last_captured_at=captured_at, last_symbol="OLD"),
                Snapshot(id=2, interval="7d", pricing_ids=[exact_id], automatic_pricing_id=exact_id, truncated=False),
                Snapshot(id=3, interval="7d", pricing_ids=["lost"], automatic_pricing_id="lost", truncated=False),
                Snapshot(id=4, interval="7d", pricing_ids=[exact_id], automatic_pricing_id=exact_id, truncated=False),
            ])
            db.flush()
            db.add_all([
                SnapshotRow(snapshot_id=2, entity_id="z"),
                SnapshotRow(snapshot_id=2, entity_id="a", balance_unit=7, prev_balance_unit=3),
            ])
        changes = {f"change_{days}d_{kind}": None for days in (1, 3, 7) for kind in ("units", "percent")}
        changes.update(price=None, change_24h_percent=None, price_at=None, boost_until=None, boost_interval_seconds=None)
        assert client.get("/snapshot-coins").json() == [
            {"id": exact_id, "symbol": "AAA", "last_captured_at": "2026-01-01T00:00:00Z", "snapshot_count": 2,
             "holdings_units": None, **changes},
            {"id": exact_id.lower(), "symbol": "BBB", "last_captured_at": None, "snapshot_count": 0,
             "holdings_units": None, **changes},
            {"id": "expired", "symbol": "DDD", "last_captured_at": "2026-01-01T00:00:00Z", "snapshot_count": 0,
             "holdings_units": None, **changes},
            {"id": "lost", "symbol": "OLD", "last_captured_at": "2026-01-01T00:00:00Z", "snapshot_count": 1,
             "holdings_units": None, **changes},
        ]
        with app.state.store.begin() as db:
            db.add_all([CoinPrice(coin_id="one", price=2, change_24h_percent=3, updated_at=1000),
                        CoinPrice(coin_id="two", price=4, change_24h_percent=5, updated_at=2000),
                        SnapshotBoost(pricing_id=exact_id, interval_seconds=3600, until=4102444800)])
        priced = client.get("/snapshot-coins").json()[0]
        assert (priced["price"], priced["change_24h_percent"], priced["price_at"]) == (4, 5, "1970-01-01T00:33:20Z")
        assert priced["boost_interval_seconds"] == 3600 and priced["boost_until"] == "2100-01-01T00:00:00Z"
        for params, ids in (({"coin_id": exact_id}, [4, 2]),
                            ({"coin_id": exact_id, "limit": 1, "offset": 1}, [2]),
                            ({"coin_id": exact_id.lower()}, []), ({"coin_id": exact_id.strip()}, []),
                            ({"coin_id": "lost"}, [3])):
            assert [item["id"] for item in client.get("/snapshots", params=params).json()] == ids
        for params in ({}, {"legacy": True}):
            missing = client.get("/snapshots", params=params)
            assert missing.status_code == 422 and missing.json()["detail"][0]["loc"] == ["query", "coin_id"]
        paths = app.openapi()["paths"]
        assert {param["name"] for param in paths["/snapshots"]["get"]["parameters"]} == {"coin_id", "limit", "offset"}
        assert "/snapshots/compare" not in paths
        assert client.get("/snapshots/compare?before=2&after=4").status_code == 422
        detail = client.get("/snapshots/2").json()
        summary = client.get("/snapshots", params={"coin_id": exact_id, "offset": 1}).json()[0]
        assert set(summary) == {"id", "created_at", "interval", "truncated"}
        rows = detail.pop("rows")
        assert detail == summary and summary["interval"] == "7d"
        assert [row["entity_id"] for row in rows] == ["a", "z"]
        assert rows[0] == {"entity_id": "a", "entity_name": None, "entity_type": None, "balance_unit": 7,
                           "balance_usd": None, "prev_balance_unit": 3, "prev_balance_usd": None}
        assert client.get("/snapshots/1").status_code == 404
        assert client.post("/snapshots", json={}).status_code == 405
        job, = [job for job in client.get("/jobs").json() if job["kind"] == "snapshots"]
        assert job["kind"] == "snapshots" and job["enabled"]
        url = f"/jobs/{job['id']}"
        update = {"kind": "snapshots", "interval_seconds": 600, "enabled": True, "options": {"balance_min": 10}}
        assert client.put(url, json={**update, "options": {}}).status_code == 422
        assert client.put(url, json={**update, "account_id": "a"}).status_code == 422
        assert client.put(url, json={**update, "coin_id": "one"}).status_code == 422
        assert client.put(url, json=update).json()["interval_seconds"] == 600
        assert client.post("/jobs", json=update).status_code == 409


def test_snapshot_list_orders_by_creation_time_and_pages(settings):
    app = create_app(settings, run_scheduler=False)
    with TestClient(app, headers={"Authorization": "Bearer test-token"}) as client:
        with app.state.store.begin() as db:
            db.add_all([
                Snapshot(id=1, created_at=datetime(2026, 12, 5, 10), interval="7d",
                         automatic_pricing_id="coin", truncated=False),
                Snapshot(id=2, created_at=datetime(2026, 11, 28, 22, 22), interval="7d",
                         automatic_pricing_id="coin", truncated=False),
                Snapshot(id=3, created_at=datetime(2026, 11, 28), interval="7d",
                         automatic_pricing_id="coin", truncated=False),
                Snapshot(id=4, created_at=datetime(2026, 11, 28, 22, 22), interval="7d",
                         automatic_pricing_id="coin", truncated=False),
            ])
        def ids(**params):
            response = client.get("/snapshots", params={"coin_id": "coin", **params})
            assert response.status_code == 200
            return [row["id"] for row in response.json()]

        assert ids() == [1, 4, 2, 3]
        assert ids(limit=1) == [1]
        assert ids(limit=2, offset=0) + ids(limit=2, offset=2) == [1, 4, 2, 3]
        assert ids(limit=2, offset=4) == []


def test_v13_drops_token_balances_preserving_rows(settings):
    store = open_store(settings.database)
    with store.begin() as db:
        db.add(Snapshot(id=9, interval="7d", automatic_pricing_id="abc", truncated=False))
        db.flush()
        db.add(SnapshotRow(snapshot_id=9, entity_id="entity", entity_name="Name", entity_type="exchange",
                           balance_unit=7, balance_usd=14, prev_balance_unit=3, prev_balance_usd=6))
        db.flush()
        db.execute(text("ALTER TABLE snapshot_rows ADD COLUMN token_balances JSON"))
        db.execute(text("UPDATE snapshot_rows SET token_balances = :value"), {"value": '[{"balance": 7}]'})
        db.execute(text("PRAGMA user_version=13"))
    store.kw["bind"].dispose()
    for _ in range(2):
        store = open_store(settings.database)
        with store() as db:
            assert db.scalar(text("PRAGMA user_version")) == 15
            assert "token_balances" not in {r[1] for r in db.execute(text("PRAGMA table_info(snapshot_rows)"))}
            row = db.get(SnapshotRow, (9, "entity"))
            assert (row.entity_name, row.entity_type, row.balance_unit, row.balance_usd,
                    row.prev_balance_unit, row.prev_balance_usd) == ("Name", "exchange", 7, 14, 3, 6)
            assert db.execute(text("PRAGMA foreign_key_check")).all() == []
        store.kw["bind"].dispose()


def test_v8_migration_removes_manual_snapshots_and_seeds_once(settings):
    store = open_store(settings.database)
    with store.begin() as db:
        db.add(Snapshot(id=7, interval="30d", pricing_ids=["legacy"], truncated=False, balance_min=1.5))
        db.flush()
        db.add(SnapshotRow(snapshot_id=7, entity_id="entity"))
        db.flush()
        db.execute(text("DELETE FROM jobs WHERE kind = 'snapshots'"))
        db.execute(text("DROP INDEX ix_snapshots_automatic_pricing_id"))
        db.execute(text("ALTER TABLE snapshots DROP COLUMN automatic_pricing_id"))
        db.execute(text("DROP TABLE snapshot_captures"))
        db.execute(text("DROP TABLE snapshot_schedule"))
        db.execute(text("PRAGMA user_version=8"))
    store.kw["bind"].dispose()
    migrated = open_store(settings.database)
    with migrated.begin() as db:
        assert db.scalar(text("PRAGMA user_version")) == 15
        assert db.get(Snapshot, 7) is None
        assert db.get(SnapshotRow, (7, "entity")) is None
        job = db.scalar(select(Job).where(Job.kind == "snapshots"))
        assert job.enabled and job.interval_seconds == 86400
        db.delete(job)
    migrated.kw["bind"].dispose()
    reopened = open_store(settings.database)
    with reopened() as db:
        assert db.scalar(select(Job).where(Job.kind == "snapshots")) is None
    reopened.kw["bind"].dispose()


def test_v9_migration_removes_only_manual_snapshots_and_their_rows(settings):
    store = open_store(settings.database)
    captured_at = datetime(2026, 1, 1)
    with store.begin() as db:
        db.add_all([
            Snapshot(id=1, interval="30d", pricing_ids=["AbC"], balance_min=1.5, truncated=False),
            Snapshot(id=2, interval="7d", pricing_ids=["AbC"], automatic_pricing_id="AbC", truncated=True,
                     created_at=captured_at),
            Snapshot(id=3, interval="14d", truncated=False),
            Snapshot(id=4, interval="7d", pricing_ids=["AbC"], automatic_pricing_id="AbC", truncated=False),
        ])
        db.flush()
        db.add_all([
            SnapshotRow(snapshot_id=1, entity_id="shared"),
            SnapshotRow(snapshot_id=1, entity_id="manual"),
            SnapshotRow(snapshot_id=2, entity_id="shared", balance_unit=10),
            SnapshotRow(snapshot_id=3, entity_id="shared"),
            SnapshotRow(snapshot_id=4, entity_id="shared", prev_balance_unit=10),
        ])
        db.add_all([
            SnapshotCapture(pricing_id="AbC", last_attempt_at=1000, last_captured_at=captured_at, last_symbol="ABC"),
            SnapshotCapture(pricing_id="failed", last_attempt_at=1100),
        ])
        schedule = db.get(SnapshotSchedule, 1)
        schedule.next_slot_at, schedule.pending_spacing = 1200, 100
        job = db.scalar(select(Job).where(Job.kind == "snapshots"))
        job.enabled, job.interval_seconds, job.next_run, job.wait_reason = False, 600, 1250, "test_wait"
        db.execute(text("PRAGMA user_version=9"))
    store.kw["bind"].dispose()

    for _ in range(2):
        migrated = open_store(settings.database)
        with migrated() as db:
            assert db.scalar(text("PRAGMA user_version")) == 15
            assert db.scalar(text("PRAGMA foreign_keys")) == 1
            assert db.execute(text("PRAGMA foreign_key_check")).all() == []
            first, second = db.scalars(select(Snapshot).order_by(Snapshot.id)).all()
            assert (first.id, first.automatic_pricing_id, first.pricing_ids, first.created_at, first.truncated) == (
                2, "AbC", ["AbC"], captured_at, True)
            assert (second.id, second.automatic_pricing_id, second.truncated) == (4, "AbC", False)
            rows = db.scalars(select(SnapshotRow).order_by(SnapshotRow.snapshot_id)).all()
            assert [(row.snapshot_id, row.entity_id, row.balance_unit, row.prev_balance_unit)
                    for row in rows] == [(2, "shared", 10, None), (4, "shared", None, 10)]
            capture, failed = db.scalars(select(SnapshotCapture).order_by(SnapshotCapture.pricing_id)).all()
            assert (capture.pricing_id, capture.last_attempt_at, capture.last_captured_at, capture.last_symbol) == (
                "AbC", 1000, captured_at, "ABC")
            assert (failed.pricing_id, failed.last_attempt_at, failed.last_captured_at, failed.last_symbol) == (
                "failed", 1100, None, None)
            schedule = db.get(SnapshotSchedule, 1)
            assert (schedule.next_slot_at, schedule.pending_spacing) == (1200, 100)
            job = db.scalars(select(Job).where(Job.kind == "snapshots")).one()
            assert (job.enabled, job.interval_seconds, job.next_run, job.wait_reason) == (False, 86400, 1250, "test_wait")
        migrated.kw["bind"].dispose()


def test_missing_snapshot_floor_fails_without_request(core, settings):
    store, fake, clock, gate, collectors = core
    with store.begin() as db:
        job = db.scalar(select(Job).where(Job.kind == "snapshots"))
        job.options = {}
        job_id = job.id
    with store() as db:
        job = db.get(Job, job_id)
        with pytest.raises(ValueError, match="snapshots job requires balance_min"):
            asyncio.run(collectors.snapshots(job))
    assert not fake.calls


def test_v10_snapshot_floor_migration_preserves_history(settings):
    store = open_store(settings.database)
    with store.begin() as db:
        job = db.scalar(select(Job).where(Job.kind == "snapshots"))
        assert job.options == {"balance_min": 100000}
        job.options = {}
        db.add(Snapshot(id=88, interval="7d", pricing_ids=["abc"], automatic_pricing_id="abc", truncated=False))
        db.flush()
        db.add(SnapshotRow(snapshot_id=88, entity_id="entity"))
        db.add(SnapshotCapture(pricing_id="abc", last_attempt_at=123))
        db.execute(text("PRAGMA user_version=10"))
    store.kw["bind"].dispose()
    migrated = open_store(settings.database)
    with migrated.begin() as db:
        job = db.scalar(select(Job).where(Job.kind == "snapshots"))
        assert job.options == {"balance_min": 100000}
        assert db.get(Snapshot, 88).balance_min is None
        assert db.get(SnapshotRow, (88, "entity")) is not None
        assert db.get(SnapshotCapture, "abc").last_attempt_at == 123
        job.options = {"balance_min": 42}
    migrated.kw["bind"].dispose()
    reopened = open_store(settings.database)
    with reopened() as db:
        assert db.scalar(select(Job).where(Job.kind == "snapshots")).options == {"balance_min": 42}
    reopened.kw["bind"].dispose()


def test_v11_daily_backfill_and_reopen(settings):
    store = open_store(settings.database)
    with store.begin() as db:
        db.add_all([Coin(id='a', symbol='A', pricing_id='same'), Coin(id='b', symbol='B', pricing_id='same')])
        db.add(Snapshot(id=50, created_at=datetime(2026, 1, 1), interval='7d', automatic_pricing_id='same', truncated=False))
        db.add(Job(kind='daily', options={'balance_min': 77}, interval_seconds=60, enabled=True))
        db.flush()
        db.execute(text('CREATE TABLE daily_collections (date DATE, coin_id VARCHAR, truncated BOOLEAN, PRIMARY KEY (date, coin_id))'))
        db.execute(text('CREATE TABLE daily_entity_balances (date DATE, coin_id VARCHAR, entity_id VARCHAR, entity_name VARCHAR, entity_type VARCHAR, balance_unit FLOAT, balance_usd FLOAT, PRIMARY KEY (date, coin_id, entity_id))'))
        db.execute(text("INSERT INTO daily_collections VALUES ('2026-01-01','a',1),('2026-01-01','b',0),('2026-01-02','b',0)"))
        db.execute(text("INSERT INTO daily_entity_balances VALUES ('2026-01-01','a','e','A','x',1,2),('2026-01-01','b','e','B','x',9,9),('2026-01-02','b','f',NULL,NULL,3,4)"))
        db.execute(text('PRAGMA user_version=11'))
    store.kw['bind'].dispose()
    for _ in range(2):
        store = open_store(settings.database)
        with store() as db:
            snapshots = db.scalars(select(Snapshot).order_by(Snapshot.id)).all()
            assert len(snapshots) == 3 and snapshots[0].id == 50
            assert [(s.created_at, s.truncated, s.balance_min, s.pricing_ids) for s in snapshots[1:]] == [
                (datetime(2026, 1, 1), True, 77, ['same']), (datetime(2026, 1, 2), False, 77, ['same'])]
            rows = db.scalars(select(SnapshotRow).order_by(SnapshotRow.snapshot_id)).all()
            assert [(r.entity_id, r.balance_unit, r.prev_balance_unit, r.prev_balance_usd) for r in rows] == [('e', 1, None, None), ('f', 3, None, None)]
            assert db.scalar(select(Job.interval_seconds).where(Job.kind == 'snapshots')) == 86400
            assert db.scalar(select(Job).where(Job.kind == 'daily')) is None
            assert db.scalar(text('PRAGMA user_version')) == 15
            assert not db.execute(text("SELECT name FROM sqlite_master WHERE name IN ('daily_collections','daily_entity_balances')")).all()
        store.kw['bind'].dispose()


def test_snapshot_curve_all_snapshots_gaps_bounds_and_auth(settings):
    app = create_app(settings, run_scheduler=False)
    with TestClient(app) as client:
        assert client.get('/snapshot-curve', params={'coin_id': 'x', 'entity_id': 'e'}).status_code == 401
        client.headers.update({'Authorization': 'Bearer test-token'})
        with app.state.store.begin() as db:
            db.add_all([Snapshot(id=1, created_at=datetime(2026, 1, 1, 12), interval='7d', automatic_pricing_id='x', truncated=False),
                        Snapshot(id=2, created_at=datetime(2026, 1, 1, 12), interval='7d', automatic_pricing_id='x', truncated=True),
                        Snapshot(id=3, created_at=datetime(2026, 1, 3), interval='7d', automatic_pricing_id='x', truncated=False),
                        Snapshot(id=4, created_at=datetime(2026, 1, 1, 18), interval='7d', automatic_pricing_id='x', truncated=False)])
            db.flush()
            db.add_all([SnapshotRow(snapshot_id=1, entity_id='e', balance_unit=100), SnapshotRow(snapshot_id=2, entity_id='e', balance_unit=2), SnapshotRow(snapshot_id=3, entity_id='other', balance_unit=3), SnapshotRow(snapshot_id=4, entity_id='e', balance_unit=4)])
        params = [('coin_id', 'x'), ('entity_id', 'e'), ('entity_id', 'missing')]
        result = client.get('/snapshot-curve', params=params).json()
        assert result['snapshots'] == [{'at': '2026-01-01T12:00:00Z', 'truncated': False}, {'at': '2026-01-01T12:00:00Z', 'truncated': True}, {'at': '2026-01-01T18:00:00Z', 'truncated': False}, {'at': '2026-01-03T00:00:00Z', 'truncated': False}]
        assert result['series'] == {'e': [{'at': at, 'entity_id': 'e', 'entity_name': None, 'balance_unit': value} for at, value in [('2026-01-01T12:00:00Z', 100), ('2026-01-01T12:00:00Z', 2), ('2026-01-01T18:00:00Z', 4)]], 'missing': []}
        assert client.get('/snapshot-curve', params=params + [('start', '2026-01-02')]).json()['series']['e'] == []
        assert client.get('/snapshot-curve', params=params + [('end', '2026-01-01')]).json()['snapshots'] == result['snapshots'][:3]
        assert client.get('/snapshot-curve', params={'coin_id': 'unknown', 'entity_id': 'e'}).json() == {'coin_id': 'unknown', 'snapshots': [], 'series': {'e': []}}
        all_entities = client.get('/snapshot-curve', params={'coin_id': 'x'}).json()
        assert all_entities['snapshots'] == result['snapshots']
        assert all_entities['series']['e'] == result['series']['e']
        assert all_entities['series']['other'] == [{'at': '2026-01-03T00:00:00Z', 'entity_id': 'other', 'entity_name': None, 'balance_unit': 3}]
        assert set(client.get('/snapshot-curve', params={'coin_id': 'x', 'start': '2026-01-02'}).json()['series']) == {'other'}
        assert set(client.get('/snapshot-curve', params={'coin_id': 'x', 'end': '2026-01-01'}).json()['series']) == {'e'}
        assert client.get('/snapshot-curve', params={'coin_id': 'unknown'}).json() == {'coin_id': 'unknown', 'snapshots': [], 'series': {}}
        assert client.get('/snapshot-curve', params=[('coin_id', 'x')] + [('entity_id', str(i)) for i in range(101)]).status_code == 422
        detail = client.get('/snapshots/2').json()['rows'][0]
        assert detail['prev_balance_unit'] is None and detail['prev_balance_usd'] is None and 'token_balances' not in detail


def test_v14_snapshot_index_migration_and_batched_retention(core, settings):
    store, _, _, gate, _ = core
    with store.begin() as db:
        db.execute(text('DROP INDEX ix_snapshots_created_at'))
        db.execute(text('PRAGMA user_version=14'))
        for i in range(2001):
            db.add(Snapshot(id=i + 1, created_at=datetime(2000, 1, 1), interval='7d',
                            automatic_pricing_id='abc', truncated=False))
        db.add(Snapshot(id=3000, created_at=datetime(2100, 1, 1), interval='7d',
                        automatic_pricing_id='abc', truncated=False))
        db.flush()
        db.add_all([SnapshotRow(snapshot_id=1, entity_id='old'), SnapshotRow(snapshot_id=3000, entity_id='new')])
    store.kw['bind'].dispose()
    store = open_store(settings.database)
    with store() as db:
        assert db.scalar(text('PRAGMA user_version')) == 15
        assert 'ix_snapshots_created_at' in {r[1] for r in db.execute(text('PRAGMA index_list(snapshots)'))}
    Scheduler(store, settings, {}, gate=gate).prune()
    with store() as db:
        assert db.scalars(select(Snapshot.id)).all() == [3000]
        assert db.get(SnapshotRow, (1, 'old')) is None
        assert db.get(SnapshotRow, (3000, 'new')) is not None
    store.kw['bind'].dispose()


def test_snapshot_curve_calendar_buckets(settings):
    app = create_app(settings, run_scheduler=False)
    with TestClient(app, headers={'Authorization': 'Bearer test-token'}) as client:
        with app.state.store.begin() as db:
            times = [datetime(2026, 1, 31, 22), datetime(2026, 1, 31, 23, 30),
                     datetime(2026, 2, 1, 23), datetime(2026, 2, 2, 1)]
            for i, at in enumerate(times, 1):
                db.add(Snapshot(id=i, created_at=at, interval='7d', automatic_pricing_id='x', truncated=i == 2))
            db.flush()
            db.add_all([SnapshotRow(snapshot_id=1, entity_id='a', balance_unit=1),
                        SnapshotRow(snapshot_id=2, entity_id='b', balance_unit=2),
                        SnapshotRow(snapshot_id=3, entity_id='a', balance_unit=3),
                        SnapshotRow(snapshot_id=4, entity_id='a', balance_unit=4)])
        def curve(granularity, **params):
            response = client.get('/snapshot-curve', params={'coin_id': 'x', 'granularity': granularity,
                                                           'utc_offset_seconds': 3600, **params})
            assert response.status_code == 200
            return response.json()
        day = curve('day')
        assert [s['at'] for s in day['snapshots']] == ['2026-01-31T22:00:00Z', '2026-01-31T23:30:00Z', '2026-02-02T01:00:00Z']
        assert [s['truncated'] for s in day['snapshots']] == [False, True, False]
        assert [p['balance_unit'] for p in day['series']['a']] == [1, 4]
        assert [p['balance_unit'] for p in day['series']['b']] == [2]
        week = curve('week')
        assert [s['at'] for s in week['snapshots']] == ['2026-01-31T23:30:00Z', '2026-02-02T01:00:00Z']
        assert [s['truncated'] for s in week['snapshots']] == [True, False]
        assert [p['balance_unit'] for p in week['series']['a']] == [1, 4]
        month = curve('month')
        assert [s['at'] for s in month['snapshots']] == ['2026-01-31T22:00:00Z', '2026-02-02T01:00:00Z']
        assert [s['truncated'] for s in month['snapshots']] == [False, True]
        assert [p['balance_unit'] for p in month['series']['a']] == [1, 4]
        assert len(curve('month', end='2026-01-31')['snapshots']) == 2
        for params in ({'granularity': 'year'}, {'utc_offset_seconds': -43201}, {'utc_offset_seconds': 50401}):
            assert client.get('/snapshot-curve', params={'coin_id': 'x', **params}).status_code == 422
