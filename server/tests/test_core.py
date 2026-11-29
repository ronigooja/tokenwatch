import asyncio
import json
from collections import deque
from datetime import date, datetime
from pathlib import Path
from types import SimpleNamespace

import httpx
import pytest
from fastapi.testclient import TestClient
from sqlalchemy import func, select, text

from tokenwatch.api import create_app
from tokenwatch.collectors import Collectors
from tokenwatch.config import Settings, load_settings
from tokenwatch.db import (Account, Coin, DailyBalance, DailyCollection, Event, Exclusion,
                           Job, PushLog, Rule, Subscription, Transfer, TransferCursor, open_store)
from tokenwatch.scheduler import AccountUnavailable, RequestGate, Scheduler
from tokenwatch.upstream import AuthRequired, BadResponse, Blocked, RateLimited, RequestRejected


class FakeUpstream:
    def __init__(self):
        self.responses = deque()
        self.calls = []

    async def get_json(self, account_id, path, params=None):
        self.calls.append((account_id, path, params))
        response = self.responses.popleft()
        if isinstance(response, Exception):
            raise response
        return response

    async def account_status(self, account_id):
        return "logged_in"


class Clock:
    value = 1000

    def __call__(self):
        return self.value

    async def sleep(self, seconds):
        self.value += seconds


@pytest.fixture
def settings(tmp_path):
    return Settings(database=tmp_path / "test.db", bearer_token="test-token", signing_key="test-key",
                    request_interval=0.001, request_jitter=0, transfer_min_interval=10,
                    transfer_max_interval=3600, backoff_initial=20, backoff_max=100)


@pytest.fixture
def enable_snapshot_job():
    return False


@pytest.fixture
def core(settings, enable_snapshot_job):
    store = open_store(settings.database)
    with store.begin() as db:
        if not enable_snapshot_job:
            db.scalar(select(Job).where(Job.kind == "snapshots")).enabled = False
        db.add_all([Account(id="a", proxy_ref="p"), Account(id="b", proxy_ref="q"),
                    Coin(id="ABC", symbol="ABC", pricing_id="abc", status="supported")])
        db.flush()
        db.add(Subscription(coin_id="ABC"))
    fake, clock = FakeUpstream(), Clock()
    gate = RequestGate(store, fake, settings, clock=clock, sleep=clock.sleep)
    collectors = Collectors(store, gate, settings, clock=clock)
    yield store, fake, clock, gate, collectors
    store.kw["bind"].dispose()


def transfer(id, usd=500):
    return {"id": id, "transactionHash": f"tx-{id}", "blockTimestamp": "2026-01-10T00:00:00Z",
            "historicalUSD": usd, "fromAddress": {"address": "sender", "chain": "ethereum"},
            "toAddress": {"address": "recipient", "arkhamEntity": {"id": "e"}}}


def balance(id, amount=1):
    return {"entity": {"id": id, "name": id.upper(), "type": "exchange"}, "balanceUnit": amount,
            "balanceUsd": amount * 100, "prevBalanceUnit": 1, "prevBalanceUsd": 100}


def test_blocked_gate_diagnostics(core, settings, caplog):
    store, fake, clock, gate, _ = core
    async def run():
        fake.responses.append(Blocked("blocked", cause="challenge_403", status=403))
        assert await gate.account_status("a") == "unknown"
        with store() as db:
            data = db.scalar(select(Event).order_by(Event.id.desc())).data
            assert (data["source"], data["endpoint"], data["cause"], data["status"]) == (
                "status_probe", "/user", "challenge_403", 403)
        with store.begin() as db:
            db.get(Account, "a").status = "active"
            db.get(Account, "a").available_at = 0
        fake.responses.extend([Blocked("blocked", cause="challenge_response"), {"ok": True}])
        assert await gate.get(None, "/transfers", {}) == {"ok": True}
        with store() as db:
            assert db.get(Account, "a").failures == 0
            assert db.get(Account, "b").failures == 1
            assert db.get(Account, "b").available_at == clock.value + settings.backoff_initial
            assert db.get(Account, "a").available_at == clock.value + settings.request_interval
        assert sum("account_retry account_id=b cause=challenge_response" in r.getMessage() for r in caplog.records) == 1
        assert [call[0] for call in fake.calls] == ["a", "b", "a"]
    asyncio.run(run())


def test_browser_timeout_gate_and_next_account(core, tmp_path):
    from tokenwatch.browser import AccountConfig, BrowserConfig, BrowserUpstreamClient
    from tokenwatch.browser.client import _BrowserFailure
    from tokenwatch.browser.transport import Response

    store, _, clock, gate, _ = core
    class Forward:
        port = 1234
        alive = True
        async def wait(self): await asyncio.Future()
        async def close(self): self.alive = False
    class Forwarder:
        async def start(self, account): return Forward()
    class Session:
        def __init__(self, hang): self.hang, self.closed = hang, False
        async def open_site(self): pass
        async def title(self): return "Arkham"
        async def fetch(self, url, headers):
            if self.hang: await asyncio.Future()
            return Response(200, '{}')
        async def close(self): self.closed = True
    class Launcher:
        def __init__(self): self.calls = []
        async def launch(self, binary, profile, account, port):
            session = Session(not self.calls)
            self.calls.append((account.id, session))
            return session
    async def run():
        config = BrowserConfig(Path("chrome"), tmp_path, "key", tuple(
            AccountConfig(key, "socks5h://u:p@proxy.example:1080", 1) for key in ("a", "b")),
            request_timeout=60, close_timeout=1, page_settle_seconds=0)
        object.__setattr__(config, "request_timeout", 0.02)
        launcher = Launcher()
        client = BrowserUpstreamClient(config, launcher=launcher, forwarder=Forwarder())
        gate.upstream = client
        with pytest.raises(_BrowserFailure):
            await asyncio.wait_for(gate.get(None, "/user", None), 1)
        with store() as db:
            assert db.get(Account, "a").failures == 1
            assert db.get(Account, "a").status == "active"
        assert not gate.locks["a"].locked()
        assert launcher.calls[0][1].closed
        assert await gate.get(None, "/user", None) == {}
        assert [item[0] for item in launcher.calls] == ["a", "b"]
        assert await gate.get("a", "/user", None) == {}
        assert [item[0] for item in launcher.calls] == ["a", "b", "a"]
        await client.aclose()
    asyncio.run(run())


def test_browser_pause_diagnostics_and_screenshots(core, settings, tmp_path, caplog):
    from dataclasses import replace
    from tokenwatch.browser import AccountConfig, BrowserConfig, BrowserUpstreamClient
    from tokenwatch.browser.transport import Response

    store, _, clock, gate, _ = core
    directory = tmp_path / "blocked-screenshots"
    class Forward:
        port = 1234
        alive = True
        async def wait(self):
            await asyncio.Future()
        async def close(self):
            self.alive = False
    class Forwarder:
        async def start(self, account):
            return Forward()
    class Session:
        def __init__(self, response, mode="ok"):
            self.response, self.mode, self.calls = response, mode, 0
        async def open_site(self): pass
        async def title(self): return "Arkham"
        async def failure_context(self): return "page=https://arkm.com/login title=Just a moment..."
        async def fetch(self, url, headers):
            self.calls += 1
            return self.response
        async def screenshot(self, path):
            Path(path).write_bytes(b"partial")
            if self.mode == "failure": raise RuntimeError("private")
            if self.mode == "timeout": await asyncio.Future()
        async def close(self): pass
    class Launcher:
        def __init__(self, session): self.session = session
        async def launch(self, *args): return self.session

    config = BrowserConfig(Path("chrome"), tmp_path / "profiles", "key", (
        AccountConfig("a", "socks5h://user:password@proxy.example:1080", 1),), request_timeout=60, close_timeout=1, page_settle_seconds=0)
    async def run_case(session, browser_config, *, job=False):
        with store.begin() as db:
            account = db.get(Account, "a")
            account.status, account.available_at, account.failures = "active", 0, 0
        client = BrowserUpstreamClient(browser_config, launcher=Launcher(session), forwarder=Forwarder(), clock=clock)
        gate.upstream = client
        if job:
            async def handler(job):
                await gate.get("a", "/transfers", {"token": "secret-query"})
            with store.begin() as db:
                row = Job(account_id="a", kind="daily", interval_seconds=5, enabled=True)
                db.add(row)
                db.flush()
                job_id = row.id
            with store() as db:
                row = db.get(Job, job_id)
                await Scheduler(store, settings, {"daily": handler}, clock=clock).run_job(row)
        else:
            with pytest.raises((Blocked, RequestRejected)):
                await gate.get("a", "/transfers", {"token": "secret-query"})
        with store() as db:
            event = db.scalar(select(Event).order_by(Event.id.desc()))
            data = dict(event.data)
            assert db.get(Account, "a").status == "paused"
        await client.aclose()
        assert session.calls == 1
        return data

    async def run():
        response = Response(403, "Just a moment")
        session = Session(response)
        before = len(caplog.records)
        data = await run_case(session, config, job=True)
        assert data["cause"] == "challenge_403" and data["source"] == "job"
        assert data["job_id"] and data["job_kind"] == "daily" and data["endpoint"] == "/transfers"
        assert data["page"] == "https://arkm.com/login" and data["title"] == "Just a moment..."
        assert "screenshot" not in data and not directory.exists()
        warnings = [r.getMessage() for r in caplog.records[before:] if r.getMessage().startswith("account_paused ")]
        assert len(warnings) == 1 and "account_id=a cause=challenge_403 source=job" in warnings[0]
        assert all(secret not in warnings[0] for secret in ("secret-query", "proxy.example", "user:password", "@"))

        configured = replace(config, blocked_screenshot_dir=directory, blocked_screenshot_keep=2)
        directory.mkdir()
        (directory / "keep.txt").write_text("unrelated")
        for i in range(3):
            clock.value += 1
            data = await run_case(Session(response), configured)
            name = data["screenshot"]
            import re
            assert re.fullmatch(r"\d+-[0-9a-f]{8}\.png", name) and "@" not in name
            assert (directory / name).stat().st_mode & 0o777 == 0o600
            assert directory.stat().st_mode & 0o777 == 0o700
        assert len(list(directory.glob("*.png"))) == 2 and (directory / "keep.txt").exists()
        assert not (directory / f"{int(clock.value)-2}-ca978112.png").exists()

        for mode in ("failure", "timeout"):
            clock.value += 1
            data = await asyncio.wait_for(run_case(Session(response, mode), configured), 6)
            assert data["cause"] == "challenge_403" and "screenshot" not in data
            assert not (directory / f"{int(clock.value)}-ca978112.png").exists()
        session = Session(response)
        session.screenshot = None
        data = await run_case(session, configured)
        assert "screenshot" not in data
        data = await run_case(Session(Response(403, "{}")), configured)
        assert data["reason"] == "RequestRejected" and "cause" not in data and "screenshot" not in data
    asyncio.run(run())


def test_config_environment_and_migration(settings, tmp_path, monkeypatch):
    path = tmp_path / "config.local.toml"
    path.write_text(f'database = "{settings.database}"\nbearer_token = "file"\nsigning_key = "file"\n')
    monkeypatch.setenv("TOKENWATCH_CONFIG", str(path))
    monkeypatch.setenv("TOKENWATCH_SIGNING_KEY", "env")
    loaded = load_settings()
    assert loaded.signing_key.get_secret_value() == "env"
    assert loaded.bearer_token.get_secret_value() == "file"
    for _ in range(2):
        store = open_store(loaded.database)
        with store() as db:
            assert db.scalar(text("PRAGMA journal_mode")) == "wal"
            assert db.scalar(text("PRAGMA user_version")) == 10
        store.kw["bind"].dispose()


@pytest.mark.parametrize("attempts", [0, 2])
def test_click_attempts_pause_event_and_warning(core, caplog, attempts):
    store, fake, clock, gate, _ = core
    error = Blocked("challenge", cause="challenge_timeout")
    error.click_attempts = attempts
    fake.responses.append(error)

    async def run():
        with pytest.raises(Blocked):
            await gate.get("a", "/transfers", {})
    asyncio.run(run())
    with store() as db:
        event = db.scalar(select(Event).order_by(Event.id.desc()))
        assert event.kind == "account_paused"
        assert event.data["click_attempts"] == attempts
    warning = next(r.getMessage() for r in caplog.records if r.getMessage().startswith("account_paused "))
    for field in ("account_id=", "cause=", "source=", "endpoint=", "title=", "path=", "job_id=", "job_kind=", f"click_attempts={attempts}"):
        assert field in warning


@pytest.mark.parametrize("status,body,detail", [
    (400, '{"message":"invalid pricingIds"}', {"type": "object", "keys": ["message"], "message": "invalid pricingIds"}),
    (400, json.dumps({"message": "first\n second\t" + "x" * 150}),
     {"type": "object", "keys": ["message"], "message": ("first second" + "x" * 150)[:120]}),
    (400, '["secret"]', {"type": "json-nonobject", "length": "<=256"}),
    (400, '<html>secret</html>', {"type": "non-json", "length": "<=256"}),
    (403, '{"message":"forbidden", "private":"secret"}',
     {"type": "object", "keys": ["message", "private"], "message": "forbidden"}),
])
def test_rejected_response_pause_diagnostic(core, settings, caplog, status, body, detail):
    from tokenwatch.browser.client import _decode
    from tokenwatch.browser.transport import Response
    store, fake, clock, gate, _ = core
    with pytest.raises(RequestRejected) as caught:
        _decode(Response(status, body), clock(), "/intelligence/entity_balance_changes")
    fake.responses.append(caught.value)
    with pytest.raises(RequestRejected):
        asyncio.run(gate.get("a", "/intelligence/entity_balance_changes", {"secret": "secret"}))
    with store() as db:
        account = db.get(Account, "a")
        event = db.scalar(select(Event).order_by(Event.id.desc()))
        assert (account.status, account.pause_reason, account.failures) == ("paused", "RequestRejected", 1)
        assert event.data["status"] == status and json.loads(event.data["reject_detail"]) == detail
        assert set(event.data) == {"account_id", "reason", "source", "endpoint", "status", "reject_detail"}
    warning = next(record.getMessage() for record in caplog.records if record.getMessage().startswith("account_paused "))
    for field in ("account_id=", "cause=", "source=", "endpoint=", "title=", "path=", "job_id=", "job_kind=", "click_attempts=", "reject_detail="):
        assert field in warning
    assert "\n" not in warning and "secret" not in warning


def test_reject_detail_bounds_and_other_paths(core):
    from tokenwatch.browser.client import _decode
    from tokenwatch.browser.transport import Response
    from tokenwatch.upstream import UNSUPPORTED_TOKEN
    from tokenwatch.scheduler import pause_details
    body = json.dumps({"longkey" * 8 + str(i): "secret" for i in range(10)})
    with pytest.raises(RequestRejected) as caught:
        _decode(Response(400, body), 0, "/transfers")
    detail = json.loads(caught.value.reject_detail)
    assert len(detail["keys"]) == 8 and all(len(key) == 24 for key in detail["keys"])
    assert "secret" not in caught.value.reject_detail
    assert _decode(Response(400, '{"message":"secret"}'), 0, "/token/addresses/id") is UNSUPPORTED_TOKEN
    for response, exception in [(Response(401, '{}'), AuthRequired), (Response(429, '{}'), RateLimited),
                                (Response(403, 'Just a moment'), Blocked)]:
        with pytest.raises(exception) as error:
            _decode(response, 0, "/transfers")
        assert "reject_detail" not in pause_details(error.value, "/transfers", False)


@pytest.mark.parametrize("error", [AuthRequired(), Blocked(), RateLimited(retry_after=90)])
def test_scheduler_pauses_and_respects_backoff(core, settings, error):
    store, fake, clock, gate, _ = core
    async def handler(job):
        await gate.get(job.account_id, "/path", {})
    with store.begin() as db:
        db.add(Job(account_id="a", kind="daily", interval_seconds=5, enabled=True))
    scheduler = Scheduler(store, settings, {"daily": handler}, clock=clock)
    fake.responses.extend([error, {"other": True}, {"ok": True}])

    async def run():
        scheduler.tick()
        await scheduler.running["a"]
        with store() as db:
            account = db.get(Account, "a")
            assert account.status == "paused"
            assert account.pause_reason == type(error).__name__
            assert account.available_at == 1000 + (90 if isinstance(error, RateLimited) else 20)
            assert db.scalar(select(Job.next_run).where(Job.kind == "daily")) == account.available_at
            assert db.scalar(select(Event.kind)) == "account_paused"
        with pytest.raises(AccountUnavailable):
            await gate.get("a", "/path", {})
        assert await gate.get("b", "/path", {}) == {"other": True}
        with store.begin() as db:
            db.get(Account, "a").status = "active"
        scheduler.tick()
        assert "a" not in scheduler.running
        clock.value += 90
        scheduler.tick()
        await scheduler.running["a"]
        with store() as db:
            assert db.get(Account, "a").failures == 0
        assert [call[0] for call in fake.calls] == ["a", "b", "a"]

    asyncio.run(run())


def test_exponential_backoff_and_request_jitter(core):
    store, fake, clock, gate, _ = core
    gate.settings = gate.settings.model_copy(update={"request_interval": 5, "request_jitter": 3})
    gate.uniform = lambda lower, upper: upper
    fake.responses.extend([BadResponse(), BadResponse(), [], []])

    async def run():
        for deadline in (1020, 1060):
            with pytest.raises(BadResponse):
                await gate.get("a", "/path", {})
            with store() as db:
                account = db.get(Account, "a")
                assert account.status == "active"
                assert account.available_at == deadline
        await gate.get("a", "/path", {})
        assert clock.value == 1060
        await gate.get("a", "/path", {})
        assert clock.value == 1068

    asyncio.run(run())


def test_transfers_dedup_adaptive_and_gap(core):
    store, fake, clock, _, collectors = core
    job = SimpleNamespace(coin_id="ABC", account_id="a", interval_seconds=120)
    fake.responses.extend([{"transfers": payload} for payload in (
        [transfer("a"), transfer("a")], [transfer("b"), transfer("a")], [transfer("c")],
    )])
    assert asyncio.run(collectors.transfers(job)) == 4600
    clock.value += 100
    assert asyncio.run(collectors.transfers(job)) == 4700
    clock.value += 100
    assert asyncio.run(collectors.transfers(job)) == 3000
    with store() as db:
        assert db.scalar(select(func.count()).select_from(Transfer)) == 3
        assert db.get(Transfer, "c").gap is True
        assert db.get(Transfer, "a").gap is False
        assert db.get(TransferCursor, "ABC").rate == pytest.approx(0.01)
        assert db.scalar(select(Event.kind)) == "transfer_gap"
    for _, path, params in fake.calls:
        assert path == "/transfers"
        assert int(params["offset"]) + int(params["limit"]) <= 100


def test_daily_truncation_exclusion_and_balance_rule(core):
    store, fake, _, _, collectors = core
    with store.begin() as db:
        db.add(Coin(id="NO", symbol="NO", pricing_id="no", status="supported"))
        db.add(Rule(name="daily", enabled=True, source="balance_diff", level="normal", push=False,
                    conditions={"min_balance_change_pct": 50, "direction": "increase"}))
        db.flush()
        db.add(Exclusion(coin_id="NO", reason="test"))
    fake.responses.extend([[balance(str(i)) for i in range(50)], [balance("0", 2)]])
    day = date(2026, 1, 10)
    collectors.today = lambda: day
    job = SimpleNamespace(account_id="a", options={"balance_min": 200}, interval_seconds=3600)

    async def run():
        await collectors.daily(job)
        await collectors.daily(job)

    asyncio.run(run())
    day = date(2026, 1, 11)
    asyncio.run(collectors.daily(job))
    with store() as db:
        assert db.get(DailyCollection, (date(2026, 1, 10), "ABC")).truncated
        assert not db.get(DailyCollection, (day, "ABC")).truncated
        assert db.get(DailyBalance, (day, "ABC", "0")).balance_unit == 2
        assert db.scalar(select(func.count()).select_from(DailyBalance)) == 51
        events = {event.kind: event for event in db.scalars(select(Event))}
        assert events["balance_diff"].data["balance_change_pct"] == 100
        assert events["daily_truncated"].push
    assert len(fake.calls) == 2
    assert fake.calls[0][2] == {"interval": "7d", "orderBy": "balance_usd_pct_change", "orderDir": "desc",
                                "balanceMin": "200", "pricingIds": "abc", "limit": "50", "offset": "0"}


@pytest.mark.parametrize("value", [100000, 100000.0, 100000.5, -1, True])
def test_job_balance_min_validation(settings, value):
    fake = FakeUpstream()
    app = create_app(settings, fake, catalog_transport=httpx.MockTransport(lambda request: httpx.Response(500)), run_scheduler=False)
    with TestClient(app, headers={"Authorization": "Bearer test-token"}) as client:
        with app.state.store.begin() as db:
            db.add(Account(id="a", proxy_ref="p"))
        valid = type(value) is not bool and value >= 0 and value == int(value)
        response = client.post("/jobs", json={"kind": "daily", "account_id": "a", "interval_seconds": 60,
                                               "options": {"balance_min": value}})
        assert response.status_code == (201 if valid else 422)


@pytest.mark.parametrize("value", [100000, 100000.0, 100000.5])
def test_stored_daily_balance_min_through_scheduler(core, settings, value):
    store, fake, clock, gate, collectors = core
    with store.begin() as db:
        job = Job(account_id="a", kind="daily", interval_seconds=60, enabled=True, options={"balance_min": value})
        db.add(job)
        db.flush()
        job_id = job.id
    if value != 100000.5:
        fake.responses.append([])
    with store() as db:
        job = db.get(Job, job_id)
    asyncio.run(Scheduler(store, settings, {"daily": collectors.daily}, clock, gate).run_job(job))
    with store() as db:
        account, job = db.get(Account, "a"), db.get(Job, job_id)
        assert account.status == "active" and account.failures == 0
        if value == 100000.5:
            assert not fake.calls and job.last_error == "ValueError on unknown"
        else:
            assert fake.calls[0][2]["balanceMin"] == "100000" and job.last_error is None


def test_transfer_rules_cooldown_merge_and_filters(core):
    store, fake, clock, _, collectors = core
    conditions = {"coins_include": ["ABC"], "min_usd": 300, "entities_include": ["e"], "direction": "inbound"}
    with store.begin() as db:
        db.add_all([
            Rule(name="cooldown", enabled=True, source="transfer", conditions=conditions,
                 level="normal", push=False, cooldown_seconds=600),
            Rule(name="merge", enabled=True, source="transfer", conditions=conditions,
                 level="important", push=True, merge_seconds=600),
            Rule(name="excluded", enabled=True, source="transfer", conditions={**conditions, "coins_exclude": ["ABC"]},
                 level="log", push=False),
        ])
    job = SimpleNamespace(coin_id="ABC", account_id="a", interval_seconds=10)
    fake.responses.extend([{"transfers": [transfer("a"), transfer("small", 100)]},
                           {"transfers": [transfer("b"), transfer("a"), transfer("small", 100)]}])
    asyncio.run(collectors.transfers(job))
    clock.value += 10
    asyncio.run(collectors.transfers(job))
    with store() as db:
        by_level = {event.level: event for event in db.scalars(select(Event))}
        assert set(by_level) == {"normal", "important"}
        assert by_level["normal"].count == 1
        assert by_level["important"].count == 2
        assert by_level["important"].data["id"] == "b"


def test_new_transfer_rule_matches_exact_address_labels_and_excludes_sender_evidence(core):
    store, fake, clock, _, collectors = core
    job = SimpleNamespace(coin_id="ABC", account_id="a", interval_seconds=10)

    def labeled(id, usd=2001, *, recipient="Example Deposit", sender=None, sender_entity=None, seconds=2):
        row = transfer(id, usd)
        row["blockTimestamp"] = f"2026-01-10T00:00:{seconds:02}Z"
        row["toAddress"]["arkhamEntity"]["name"] = "Example Deposit"
        row["toAddress"]["arkhamLabel"] = {"name": recipient} if recipient is not None else None
        row["fromAddress"]["arkhamLabel"] = {"name": sender} if sender is not None else None
        if sender_entity is not None:
            row["fromAddress"]["arkhamEntity"] = {"id": sender_entity}
        return row

    previously_seen = labeled("previously-seen", seconds=3)
    fake.responses.append({"transfers": [previously_seen]})
    asyncio.run(collectors.transfers(job))
    with store.begin() as db:
        db.add(Rule(name="Deposit", enabled=True, source="transfer", level="important", push=True, conditions={
            "coins_include": ["ABC"], "to_labels_include": ["Example Deposit"], "min_usd_exclusive": 2000,
            "from_entities_exclude": ["e"], "from_labels_exclude": ["Example Deposit"],
            "transfer_after_unix": datetime.fromisoformat("2026-01-10T00:00:01Z").timestamp(),
        }))
    no_recipient_label = labeled("missing-label", recipient=None)
    no_recipient_label["arkhamLabel"] = {"name": "Example Deposit"}
    malformed_sender_label = labeled("malformed-sender-label")
    malformed_sender_label["fromAddress"]["arkhamLabel"] = "Example Deposit"
    no_recipient_entity = labeled("recipient-label-only")
    no_recipient_entity["toAddress"].pop("arkhamEntity")
    rows = [previously_seen, labeled("eligible-unattributed", 2000.01), no_recipient_entity,
            labeled("eligible-other", sender_entity="e2", sender="Example Deposit 2"),
            labeled("before-cutoff", seconds=0), labeled("at-cutoff", seconds=1), labeled("at-threshold", 2000),
            labeled("negative", -3000), labeled("unknown-usd", None), no_recipient_label, malformed_sender_label,
            labeled("wrong-case", recipient="Example deposit"), labeled("substring", recipient="Example Deposit 2"),
            labeled("internal", sender_entity="e"), labeled("sender-deposit", sender="Example Deposit")]
    fake.responses.extend([{"transfers": rows}, {"transfers": rows}])
    for _ in range(2):
        clock.value += 10
        asyncio.run(collectors.transfers(job))
    with store() as db:
        assert db.scalar(select(func.count()).select_from(Transfer)) == len(rows)
        events = {event.data["id"]: event for event in db.scalars(select(Event))}
        assert set(events) == {"eligible-unattributed", "eligible-other", "malformed-sender-label", "recipient-label-only"}
        assert all(event.level == "important" and event.push and event.data["to_label"] == "Example Deposit"
                   for event in events.values())


def test_rules_rest_preserves_advanced_conditions_against_older_editors(settings):
    app = create_app(settings, FakeUpstream(), catalog_transport=httpx.MockTransport(lambda req: httpx.Response(500)),
                     run_scheduler=False)
    conditions = {"min_usd_exclusive": 2000, "to_labels_include": ["Example Deposit"], "from_entities_exclude": ["e"],
                  "from_labels_exclude": ["Example Deposit"], "transfer_after_unix": 1768003201}
    body = {"name": "Deposit", "enabled": True, "source": "transfer", "level": "important", "push": True,
            "conditions": conditions}
    with TestClient(app) as client:
        assert client.post("/rules", json=body).status_code == 401
        client.headers["Authorization"] = "Bearer test-token"
        assert client.post("/rules", json={**body, "source": "balance_diff"}).status_code == 422
        response = client.post("/rules", json=body)
        assert response.status_code == 201
        path = f"/rules/{response.json()['id']}"
        assert client.put(path, json={**body, "enabled": False, "conditions": {}}).status_code == 409
        stored = client.get(path).json()
        assert stored["enabled"] is True
        assert {key: stored["conditions"][key] for key in conditions} == conditions
        update = {**body, "enabled": False, "conditions": {**conditions, "from_labels_exclude": None}}
        response = client.put(path, json=update)
        assert response.status_code == 200 and response.json()["enabled"] is False
        assert response.json()["conditions"]["from_labels_exclude"] is None


def test_api_crud_filters_and_socket(settings):
    fake = FakeUpstream()
    fake.responses.append({"id": "user"})
    app = create_app(settings, fake, catalog_transport=httpx.MockTransport(lambda request: httpx.Response(500)), run_scheduler=False)
    headers = {"Authorization": "Bearer test-token"}
    with TestClient(app) as client:
        assert client.get("/transfers").status_code == 401
        client.headers.update(headers)
        with app.state.store.begin() as db:
            db.add(Account(id="a", proxy_ref="p", status="active"))
            db.add(Coin(id="ABC", symbol="ABC", pricing_id="abc", automatic_pricing_id="abc",
                        match_status="supported", status="supported"))
        assert client.put("/accounts/a", json={"status": "active"}).status_code == 200
        assert client.get("/accounts/a/session").json() == {"status": "logged_in"}
        assert client.get("/coins/ABC").json()["status"] == "supported"
        assert client.put("/subscriptions/ABC", json={"enabled": True}).status_code == 200
        assert client.post("/jobs", json={"kind": "transfers", "account_id": "a", "coin_id": "ABC",
                                          "interval_seconds": 60}).status_code == 201
        assert client.post("/jobs", json={"kind": "transfers", "account_id": "a", "coin_id": "ABC",
                                          "interval_seconds": 60}).status_code == 409
        assert client.put("/exclusions/ABC", json={"reason": "test"}).status_code == 200
        assert client.delete("/exclusions/ABC").status_code == 204
        assert client.put("/coins/ABC/mapping", json={"pricing_id": "abc"}).status_code == 200
        assert client.get("/coins/ABC").json()["status"] == "pending_support"
        assert client.delete("/coins/ABC/mapping").status_code == 204
        assert client.post("/rules", json={"name": "alert", "enabled": True, "source": "transfer", "level": "normal",
                                           "push": True, "conditions": {"min_usd": 200}}).status_code == 201
        fake.responses.append({"transfers": [transfer("selected"), transfer("other", 100)]})
        with client.websocket_connect("/ws/events", headers=headers) as ws:
            asyncio.run(app.state.collectors.transfers(SimpleNamespace(coin_id="ABC", account_id="a", interval_seconds=60)))
            event = ws.receive_json()
            assert event["type"] == "event"
            event = event["data"]
            assert event["data"]["id"] == "selected"
        params = {"coin_id": "ABC", "min_usd": 300, "max_usd": 600, "chain": "ethereum", "address": "sender",
                  "entity": "e", "direction": "inbound", "txhash": "tx-selected", "start": "2026-01-09T22:00:00-02:00",
                  "end": "2026-01-10T00:00:00Z"}
        rows = client.get("/transfers", params=params).json()
        assert [row["id"] for row in rows] == ["selected"]
        assert rows[0]["time"].endswith("Z") and rows[0]["coin_ids"] == ["ABC"]
        assert client.get("/transfers", params={**params, "offset": 1}).json() == []
        assert client.get("/events", params={"read": "false", "coin_id": "ABC"}).json()[0]["id"] == event["id"]
        assert client.put(f"/events/{event['id']}/read", json={"read": True}).json()["read_at"]
        assert client.get("/events", params={"read": "false"}).json() == []
        fake.responses.append([balance("e")])
        asyncio.run(app.state.collectors.daily(SimpleNamespace(account_id="a", options={"balance_min": 100},
                                                                interval_seconds=3600)))
        curve = client.get("/balances", params=[("coin_id", "ABC"), ("entity_id", "e"), ("entity_id", "missing")]).json()
        assert not curve["days"][0]["truncated"]
        assert curve["series"]["e"][0]["balance_unit"] == 1
        assert curve["series"]["missing"] == []
        with app.state.store() as db:
            assert db.scalar(select(PushLog.event_id)) == event["id"]


def test_openapi_matches_export():
    assert json.loads((Path(__file__).parents[1] / "openapi.json").read_text()) == create_app().openapi()


def test_job_failure_logging_and_recovery(core, settings, caplog):
    store, fake, clock, gate, _ = core
    with store.begin() as db:
        db.add(Job(kind="coin_catalog", account_id="a", enabled=True, interval_seconds=30))
    fake.responses.append(BadResponse("secret cookie header token", status=503))

    async def handler(job):
        await gate.get(job.account_id, "/intelligence/search", {"query": "secret-query"})

    scheduler = Scheduler(store, settings, {"coin_catalog": handler}, clock)
    with store() as db:
        job = db.scalar(select(Job).where(Job.kind == "coin_catalog"))
    asyncio.run(scheduler.run_job(job))
    with store() as db:
        job = db.get(Job, job.id)
        assert job.last_error == "BadResponse:503 on /intelligence/search"
    assert f"job_id={job.id} job_kind=coin_catalog endpoint=/intelligence/search exception=BadResponse status=503" in caplog.text
    message = caplog.records[-1].getMessage()
    assert all(secret not in message for secret in ("secret", "cookie", "header", "token", "query="))
    async def success(job):
        return None
    scheduler.handlers["coin_catalog"] = success
    asyncio.run(scheduler.run_job(job))
    with store() as db:
        assert db.get(Job, job.id).last_error is None


def test_failure_endpoint_and_http_status_are_sanitized(caplog):
    from tokenwatch.browser.client import _decode
    from tokenwatch.browser.transport import Response
    from tokenwatch.upstream import RequestRejected
    with pytest.raises(RequestRejected) as caught:
        _decode(Response(403, 'private body'), 0, '/token/addresses/secret')
    caught.value.endpoint = '/token/addresses/secret'
    job = SimpleNamespace(id=9, kind='coin_catalog')
    assert Scheduler.log_failure(job, caught.value) == 'RequestRejected:403 on /token/addresses/'
    assert 'secret' not in caplog.text and 'private' not in caplog.text
