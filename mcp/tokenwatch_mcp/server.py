import logging
import os
from contextlib import asynccontextmanager
from datetime import date
from typing import Annotated, Any

import httpx
from mcp.server.fastmcp import FastMCP
from pydantic import Field

COIN_FIELDS = (
    "id", "symbol", "last_captured_at", "snapshot_count", "holdings_units",
    "change_1d_units", "change_1d_percent", "change_3d_units", "change_3d_percent",
    "change_7d_units", "change_7d_percent",
)


def config() -> tuple[str, str]:
    url = os.environ.get("TOKENWATCH_URL", "").strip()
    token = os.environ.get("TOKENWATCH_TOKEN", "").strip()
    missing = [name for name, value in (("TOKENWATCH_URL", url), ("TOKENWATCH_TOKEN", token)) if not value]
    if missing:
        raise ValueError("Missing required environment variables: " + ", ".join(missing))
    return url, token


client: httpx.AsyncClient


@asynccontextmanager
async def lifespan(_server: FastMCP):
    global client
    url, token = config()
    async with httpx.AsyncClient(base_url=url.rstrip("/") + "/", headers={"Authorization": f"Bearer {token}"}, timeout=30) as client:
        yield


mcp = FastMCP("tokenwatch", lifespan=lifespan)


async def _get(path: str, params: Any = None) -> Any:
    try:
        response = await client.get(path, params=params)
        response.raise_for_status()
        return response.json()
    except httpx.HTTPStatusError as exc:
        status = exc.response.status_code
        raise ValueError("authentication failed" if status == 401 else f"Tokenwatch HTTP error {status}") from None
    except httpx.RequestError:
        raise ValueError("Tokenwatch request failed") from None
    except ValueError:
        raise ValueError("Tokenwatch returned invalid JSON") from None


@mcp.tool()
async def list_snapshot_coins(query: str | None = None) -> list[dict[str, Any]]:
    """List snapshot coins, optionally matching symbol or opaque id case-insensitively. Times are UTC ISO timestamps."""
    coins = await _get("/snapshot-coins")
    needle = query.casefold() if query is not None else ""
    return [{field: coin[field] for field in COIN_FIELDS} for coin in coins
            if needle in coin["symbol"].casefold() or needle in coin["id"].casefold()]


@mcp.tool()
async def list_snapshots(coin_id: str, limit: Annotated[int, Field(ge=1)] = 100,
                         offset: Annotated[int, Field(ge=0)] = 0) -> list[dict[str, Any]]:
    """List snapshots for the opaque coin id from list_snapshot_coins; limit is capped at 500. Times are UTC ISO timestamps."""
    return await _get("/snapshots", {"coin_id": coin_id, "limit": min(limit, 500), "offset": offset})


@mcp.tool()
async def get_snapshot(snapshot_id: int) -> dict[str, Any]:
    """Get a snapshot and its entity rows by snapshot id. Times are UTC ISO timestamps."""
    return await _get(f"/snapshots/{snapshot_id}")


@mcp.tool()
async def get_balance_curve(coin_id: str, entity_ids: Annotated[list[str], Field(min_length=1, max_length=100)],
                            start: date | None = None, end: date | None = None) -> dict[str, Any]:
    """Get balances for 1-100 entities and an opaque coin id. Optional start/end are inclusive UTC dates (YYYY-MM-DD); times are UTC ISO timestamps."""
    params: list[tuple[str, str]] = [("coin_id", coin_id)] + [("entity_id", entity) for entity in entity_ids]
    if start is not None:
        params.append(("start", start.isoformat()))
    if end is not None:
        params.append(("end", end.isoformat()))
    return await _get("/snapshot-curve", params)


def main() -> None:
    try:
        config()
    except ValueError as exc:
        raise SystemExit(str(exc)) from None
    logging.getLogger("httpx").setLevel(logging.WARNING)
    mcp.run(transport="stdio")
