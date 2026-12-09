import math
import time

import httpx
from sqlalchemy import delete, select

from .coins import ALPHA_URL, envelope, field, normalize
from .collectors import snapshot_coins
from .db import Coin, CoinPrice, Exclusion, SnapshotBoost, SnapshotBoostSettings, SnapshotBoostTier


SPOT_PRICES_URL = "https://api.binance.com/api/v3/ticker/24hr"


def numeric(value):
    if value is None or value == "":
        return None
    if isinstance(value, bool) or not isinstance(value, (int, float, str)):
        raise ValueError("invalid numeric field")
    try:
        value = float(value)
    except ValueError as exc:
        raise ValueError("invalid numeric field") from exc
    return value if math.isfinite(value) else None


def parse_prices(spot, alpha):
    if not isinstance(spot, list):
        raise ValueError("invalid spot ticker")
    spots, alphas = {}, {}
    for row in spot:
        symbol = field(row, "symbol", str)
        if symbol in spots:
            raise ValueError("duplicate spot ticker")
        if any(name not in row or type(row[name]) is not str for name in ("lastPrice", "priceChangePercent")):
            raise ValueError("invalid spot ticker fields")
        price, change = numeric(row["lastPrice"]), numeric(row["priceChangePercent"])
        spots[symbol] = (price if price is not None and price > 0 else None, change)
    for row in envelope(alpha):
        symbol = field(row, "symbol", str)
        chain = row.get("chainId")
        if not (type(chain) is str and chain or type(chain) is int and chain > 0):
            raise ValueError("invalid Alpha chainId")
        key = (str(chain), normalize(field(row, "contractAddress", str)))
        if key in alphas:
            raise ValueError("duplicate Alpha token")
        if "price" not in row or "percentChange24h" not in row:
            raise ValueError("invalid Alpha price fields")
        price, change = numeric(row["price"]), numeric(row["percentChange24h"])
        alphas[key] = (price if price is not None and price > 0 else None, change, symbol)
    return spots, alphas


class Prices:
    def __init__(self, store, settings, transport=None, clock=time.time):
        self.store, self.settings, self.transport, self.clock = store, settings, transport, clock

    async def refresh(self, job):
        proxy = getattr(self.settings, "binance_proxy_url", None)
        async with httpx.AsyncClient(timeout=20, transport=self.transport,
                                     proxy=proxy.get_secret_value() if proxy else None) as client:
            spot = await client.get(SPOT_PRICES_URL)
            spot.raise_for_status()
            alpha = await client.get(ALPHA_URL)
            alpha.raise_for_status()
            spots, alphas = parse_prices(spot.json(), alpha.json())
        stamp = self.clock()
        with self.store.begin() as db:
            eligible = set(db.scalars(select(snapshot_coins().c.id)))
            changes = {}
            db.execute(delete(CoinPrice))
            for coin in db.scalars(select(Coin)):
                value = None
                if coin.id.startswith("alpha:"):
                    for deployment in coin.deployments:
                        if deployment.get("feed") == "alpha" and deployment.get("chain") and deployment.get("address"):
                            value = alphas.get((str(deployment["chain"]), normalize(deployment["address"])))
                            if value is not None:
                                break
                elif "spot" in coin.sources:
                    value = spots.get(coin.symbol.upper() + "USDT")
                if value and value[0] is not None:
                    db.add(CoinPrice(coin_id=coin.id, price=value[0], change_24h_percent=value[1], updated_at=stamp))
                    if (coin.status == "supported" and coin.pricing_id in eligible and value[1] is not None
                            and db.get(Exclusion, coin.id) is None):
                        changes[coin.pricing_id] = max(changes.get(coin.pricing_id, value[1]), value[1])
            tiers = db.scalars(select(SnapshotBoostTier).order_by(SnapshotBoostTier.min_change_percent.desc())).all()
            settings = db.get(SnapshotBoostSettings, 1)
            if settings is None or settings.duration_seconds <= 0:
                raise ValueError("invalid snapshot boost settings")
            for pricing_id, change in changes.items():
                tier = next((tier for tier in tiers if change >= tier.min_change_percent), None)
                if tier:
                    if tier.interval_seconds <= 0:
                        raise ValueError("invalid snapshot boost tier")
                    boost = db.get(SnapshotBoost, pricing_id)
                    if boost is None:
                        boost = SnapshotBoost(pricing_id=pricing_id, interval_seconds=tier.interval_seconds, until=stamp)
                        db.add(boost)
                    boost.interval_seconds = min(boost.interval_seconds, tier.interval_seconds) if boost.until > stamp else tier.interval_seconds
                    boost.until = stamp + settings.duration_seconds
