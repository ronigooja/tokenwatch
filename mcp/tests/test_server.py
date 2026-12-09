from datetime import date

import httpx
import pytest

from tokenwatch_mcp import server


@pytest.fixture
async def mock_client(monkeypatch):
    requests = []

    def handler(request):
        requests.append(request)
        if request.url.path == "/snapshot-coins":
            coin = {field: None for field in server.COIN_FIELDS}
            coin.update(id="opaque:BTC", symbol="Bitcoin", price=42, secret_extra="hidden")
            return httpx.Response(200, json=[coin])
        return httpx.Response(200, json={"ok": True})

    async with httpx.AsyncClient(base_url="https://example.invalid", transport=httpx.MockTransport(handler)) as client:
        monkeypatch.setattr(server, "client", client, raising=False)
        yield requests


async def test_coins_filter_and_fields(mock_client):
    coins = await server.list_snapshot_coins("btc")
    assert len(coins) == 1
    assert set(coins[0]) == set(server.COIN_FIELDS)
    assert await server.list_snapshot_coins("BITCOIN") == coins
    assert await server.list_snapshot_coins("missing") == []
    assert not mock_client[0].url.query


async def test_only_snapshot_get_paths(mock_client):
    await server.list_snapshot_coins()
    assert await server.list_snapshots("opaque:id", 999, 3) == {"ok": True}
    assert await server.get_snapshot(17) == {"ok": True}
    assert await server.get_balance_curve("opaque:id", ["a", "b"], date(2025, 1, 1), date(2025, 1, 2)) == {"ok": True}
    assert {(r.method, r.url.path) for r in mock_client} == {
        ("GET", "/snapshot-coins"), ("GET", "/snapshots"),
        ("GET", "/snapshots/17"), ("GET", "/snapshot-curve"),
    }
    assert mock_client[1].url.params["limit"] == "500"
    assert mock_client[1].url.params["offset"] == "3"
    assert mock_client[3].url.params.get_list("entity_id") == ["a", "b"]
    assert mock_client[3].url.params["start"] == "2025-01-01"
    assert mock_client[3].url.params["end"] == "2025-01-02"


@pytest.mark.parametrize(("status", "message"), [(401, "authentication failed"), (403, "Tokenwatch HTTP error 403"), (500, "Tokenwatch HTTP error 500")])
async def test_http_errors_are_sanitized(monkeypatch, status, message):
    async with httpx.AsyncClient(base_url="https://example.invalid", transport=httpx.MockTransport(lambda request: httpx.Response(status, text="secret"))) as client:
        monkeypatch.setattr(server, "client", client, raising=False)
        with pytest.raises(ValueError) as exc:
            await server.list_snapshots("secret")
    assert str(exc.value) == message


@pytest.mark.parametrize("missing", ["TOKENWATCH_URL", "TOKENWATCH_TOKEN"])
def test_missing_config(monkeypatch, missing):
    monkeypatch.setenv("TOKENWATCH_URL", "https://example.invalid")
    monkeypatch.setenv("TOKENWATCH_TOKEN", "secret")
    monkeypatch.delenv(missing)
    with pytest.raises(SystemExit) as exc:
        server.main()
    assert missing in str(exc.value)
    assert "secret" not in str(exc.value)
