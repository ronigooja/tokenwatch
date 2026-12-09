import asyncio

import httpx
import pytest
from sqlalchemy import select

from tokenwatch.db import Coin, CoinPrice, Job, SnapshotBoost, SnapshotBoostSettings, SnapshotBoostTier, open_store
from tokenwatch.prices import ALPHA_URL, SPOT_PRICES_URL, Prices, parse_prices


def test_parsing_validation():
    spot, alpha = parse_prices([{"symbol": "ABCUSDT", "lastPrice": "3", "priceChangePercent": "30"}],
                               {"code": "000000", "data": [{"symbol": "A", "chainId": "1", "contractAddress": "0x" + "A" * 40,
                                                               "price": "NaN", "percentChange24h": "9"}]})
    assert spot["ABCUSDT"] == (3, 30)
    assert alpha[("1", "0x" + "a" * 40)][0] is None
    with pytest.raises(ValueError):
        parse_prices([], {"code": "bad", "data": []})


def test_migration_and_price_boost(tmp_path):
    store = open_store(tmp_path / "test.db")
    with store.begin() as db:
        job = db.scalar(select(Job).where(Job.kind == "prices"))
        assert job.interval_seconds == 600 and not job.enabled and job.account_id is None
        assert [(x.min_change_percent, x.interval_seconds) for x in db.scalars(select(SnapshotBoostTier).order_by(SnapshotBoostTier.min_change_percent))] == [(30, 21600), (60, 10800), (90, 3600)]
        assert db.get(SnapshotBoostSettings, 1).duration_seconds == 259200
        db.add_all([Coin(id="spot:x:a", symbol="ABC", pricing_id="shared", status="supported", sources=["spot"], deployments=[]),
                    Coin(id="alpha:1:x", symbol="XYZ", pricing_id="shared", status="supported", sources=["alpha"],
                         deployments=[{"feed": "alpha", "chain": "1", "address": "x"}])])
    state = {"change": "65", "time": 1000}
    def respond(request):
        if str(request.url) == SPOT_PRICES_URL:
            return httpx.Response(200, json=[{"symbol": "ABCUSDT", "lastPrice": "1", "priceChangePercent": state["change"]}])
        assert str(request.url) == ALPHA_URL
        return httpx.Response(200, json={"code": "000000", "data": [{"symbol": "XYZ", "chainId": "1", "contractAddress": "x", "price": "0", "percentChange24h": "99"}]})
    prices = Prices(store, None, httpx.MockTransport(respond), clock=lambda: state["time"])
    asyncio.run(prices.refresh(job))
    with store() as db:
        assert db.get(CoinPrice, "alpha:1:x") is None
        assert db.get(SnapshotBoost, "shared").interval_seconds == 10800
    def fail(request):
        return httpx.Response(503)
    with pytest.raises(httpx.HTTPStatusError):
        asyncio.run(Prices(store, None, httpx.MockTransport(fail)).refresh(job))
    with store() as db:
        assert db.get(CoinPrice, "spot:x:a").price == 1
    state.update(change="95", time=2000)
    asyncio.run(prices.refresh(job))
    state.update(change="35", time=3000)
    asyncio.run(prices.refresh(job))
    with store() as db:
        boost = db.get(SnapshotBoost, "shared")
        assert boost.interval_seconds == 3600 and boost.until == 262200
    state.update(change="35", time=300000)
    asyncio.run(prices.refresh(job))
    with store() as db:
        assert db.get(SnapshotBoost, "shared").interval_seconds == 21600
