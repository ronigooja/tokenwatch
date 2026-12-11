import json
import math
import time
from datetime import datetime, timezone

from sqlalchemy import func, select

from .db import (Coin, Exclusion, Job, Snapshot, SnapshotBoost, SnapshotBoostSchedule, SnapshotCapture, SnapshotRow, SnapshotSchedule,
                 Subscription, Transfer, TransferCoin, TransferCursor, now)
from .rules import alert, evaluate
from .scheduler import DistributionWait
from .upstream import BadResponse


BALANCE_PATH = "/intelligence/entity_balance_changes"
BALANCE_LIMIT = 50
TRANSFER_LIMIT = 100
TRANSFER_OVERLAP = 0.2


def balance_params(interval, balance_min, pricing_ids):
    params = {"interval": interval, "orderBy": "balance_usd_pct_change", "orderDir": "desc",
              "limit": str(BALANCE_LIMIT), "offset": "0"}
    if balance_min is not None:
        if (type(balance_min) not in (int, float) or balance_min < 0 or
                type(balance_min) is float and (not math.isfinite(balance_min) or not balance_min.is_integer())):
            raise ValueError("balance_min must be a non-negative integer")
        params["balanceMin"] = str(int(balance_min))
    if pricing_ids:
        params["pricingIds"] = ",".join(pricing_ids)
    return params


def number(value):
    if value is None:
        return None
    result = float(value)
    if not math.isfinite(result):
        raise ValueError("non-finite number")
    return result


def entity_fields(entity):
    return entity.get("id"), entity.get("name"), entity.get("type")


def parse_balances(payload, require_totals=False):
    try:
        if not isinstance(payload, list) or len(payload) > BALANCE_LIMIT:
            raise ValueError("invalid balance page")
        rows = {}
        for raw in payload:
            entity = raw.get("entity") or raw.get("arkhamEntity") or {
                "id": raw.get("entityId", raw.get("id")), "name": raw.get("entityName", raw.get("name")),
                "type": raw.get("entityType", raw.get("type")),
            }
            entity_id, entity_name, entity_type = entity_fields(entity)
            if not isinstance(entity_id, str) or not entity_id or entity_id in rows:
                raise ValueError("missing or repeated balance entity ID")
            row = {"entity_id": entity_id, "entity_name": entity_name, "entity_type": entity_type,
                   "balance_unit": number(raw.get("balanceUnit")), "balance_usd": number(raw.get("balanceUsd")),
                   "prev_balance_unit": number(raw.get("prevBalanceUnit")),
                   "prev_balance_usd": number(raw.get("prevBalanceUsd"))}
            if require_totals and (row["balance_unit"] is None or row["balance_usd"] is None):
                raise ValueError("missing balance totals")
            rows[entity_id] = row
        return list(rows.values())
    except (AttributeError, KeyError, OverflowError, TypeError, ValueError) as exc:
        raise BadResponse("invalid balance payload") from exc


def address_label(address):
    label = address.get("arkhamLabel")
    name = label.get("name") if isinstance(label, dict) else None
    return name if isinstance(name, str) and name else None


def parse_transfers(payload):
    try:
        raw_transfers = payload["transfers"]
        if not isinstance(raw_transfers, list) or len(raw_transfers) > TRANSFER_LIMIT:
            raise ValueError("invalid transfer page")
        transfers = {}
        for raw in raw_transfers:
            transfer_id = raw["id"]
            if not isinstance(transfer_id, str) or not transfer_id:
                raise ValueError("invalid transfer ID")
            sender, recipient = raw.get("fromAddress") or {}, raw.get("toAddress") or {}
            from_entity = (sender.get("arkhamEntity") or {}).get("id")
            to_entity = (recipient.get("arkhamEntity") or {}).get("id")
            direction = ("internal" if from_entity and from_entity == to_entity else
                         "entity_to_entity" if from_entity and to_entity else "outbound" if from_entity else
                         "inbound" if to_entity else "unknown")
            stamp = datetime.fromisoformat(raw["blockTimestamp"].replace("Z", "+00:00"))
            if stamp.tzinfo is not None:
                stamp = stamp.astimezone(timezone.utc).replace(tzinfo=None)
            transfers[transfer_id] = {"id": transfer_id, "txhash": raw.get("transactionHash"),
                                      "chain": raw.get("chain") or sender.get("chain") or recipient.get("chain"),
                                      "from_address": sender.get("address"), "to_address": recipient.get("address"),
                                      "from_entity": from_entity, "to_entity": to_entity, "direction": direction,
                                      "from_label": address_label(sender), "to_label": address_label(recipient),
                                      "usd": number(raw.get("historicalUSD", raw.get("usdValue"))), "time": stamp}
        return transfers
    except (AttributeError, KeyError, OverflowError, TypeError, ValueError) as exc:
        raise BadResponse("invalid transfer payload") from exc


def eligible_coins():
    return select(Coin).where(Coin.status == "supported", Coin.pricing_id.is_not(None),
                              ~select(Exclusion.coin_id).where(Exclusion.coin_id == Coin.id).exists())


def snapshot_coins():
    return eligible_coins().with_only_columns(Coin.pricing_id.label("id"), func.min(Coin.symbol).label("symbol")).where(
        Coin.pricing_id != "").group_by(Coin.pricing_id).subquery()


def evaluate_snapshot(db, snapshot, rows):
    previous = db.scalar(select(Snapshot).where(
        Snapshot.automatic_pricing_id == snapshot.automatic_pricing_id,
        (Snapshot.created_at < snapshot.created_at) | ((Snapshot.created_at == snapshot.created_at) & (Snapshot.id < snapshot.id)),
    ).order_by(Snapshot.created_at.desc(), Snapshot.id.desc()).limit(1))
    if previous is None:
        return
    balances = {row.entity_id: row.balance_unit for row in db.scalars(
        select(SnapshotRow).where(SnapshotRow.snapshot_id == previous.id))}
    coin_ids = db.scalars(select(Coin.id).where(Coin.pricing_id == snapshot.automatic_pricing_id).order_by(Coin.id)).all()
    for row in rows:
        current = row["balance_unit"]
        if current is None:
            continue
        old = balances.get(row["entity_id"])
        new = old is None or old <= 0
        change = current if new else current - old
        if not new and change == 0:
            continue
        data = {"pricing_id": snapshot.automatic_pricing_id, "entity_id": row["entity_id"],
                "entity_name": row["entity_name"], "entities": [row["entity_id"]],
                "balance_unit": current, "previous_balance_unit": old, "change_units": change,
                "balance_change_pct": None if new else change / old * 100, "new": new,
                "direction": "increase" if new or change > 0 else "decrease",
                "snapshot_id": snapshot.id, "time": snapshot.created_at.isoformat() + "Z"}
        source_id = json.dumps([snapshot.id, row["entity_id"]])
        for coin_id in coin_ids:
            evaluate(db, "balance_diff", source_id, coin_id, {**data, "coin_id": coin_id})


class Collectors:
    def __init__(self, store, gate, settings, clock=time.time, today=lambda: now().date(), catalog=None):
        self.store, self.gate, self.settings, self.clock, self.today = store, gate, settings, clock, today
        self.catalog = catalog

    async def transfers(self, job):
        with self.store() as db:
            coin = db.scalar(eligible_coins().join(Subscription, Subscription.coin_id == Coin.id).where(
                Coin.id == job.coin_id, Subscription.enabled))
        if not coin:
            return None
        rows = await self.gate.get(job.account_id, "/transfers", {
            "base": "all", "flow": "all", "sortKey": "time", "sortDir": "desc",
            "limit": str(TRANSFER_LIMIT), "offset": "0", "tokens": coin.pricing_id,
        }, parse_transfers)
        stamp = self.clock()
        minimum, maximum = self.settings.transfer_min_interval, self.settings.transfer_max_interval
        with self.store.begin() as db:
            if db.scalar(eligible_coins().join(Subscription, Subscription.coin_id == Coin.id).where(
                Coin.id == coin.id, Coin.pricing_id == coin.pricing_id, Subscription.enabled)) is None:
                return None
            cursor = db.get(TransferCursor, coin.id)
            baseline = cursor if cursor and cursor.pricing_id == coin.pricing_id else None
            linked = set(db.scalars(select(TransferCoin.transfer_id).where(TransferCoin.coin_id == coin.id,
                                                                          TransferCoin.transfer_id.in_(rows))))
            known = linked | (set(baseline.ids) if baseline else set())
            new_ids = set(rows) - known
            gap = bool(rows and baseline and baseline.ids and not known.intersection(rows))
            rate = baseline.rate if baseline else None
            if rate is None and len(rows) >= 2:
                times = [row["time"] for row in rows.values()]
                span = (max(times) - min(times)).total_seconds()
                if span > 0:
                    rate = len(rows) / span
            if baseline and stamp > baseline.last_poll:
                observed = len(new_ids) / (stamp - baseline.last_poll)
                rate = observed if rate is None else (observed + rate) / 2
            interval = (1 - TRANSFER_OVERLAP) * TRANSFER_LIMIT / rate if rate else maximum
            if gap:
                interval = min(interval, baseline.interval) / 2
                alert(db, f"transfer_gap:{coin.id}:{next(iter(rows))}", "transfer_gap",
                      {"transfer_id": next(iter(rows))}, coin.id)
            interval = max(minimum, min(maximum, interval))
            for transfer_id, data in rows.items():
                if transfer_id in linked:
                    continue
                existing = db.get(Transfer, transfer_id)
                if existing is None:
                    if transfer_id not in new_ids:
                        continue
                    db.add(Transfer(**{key: value for key, value in data.items() if key not in {"from_label", "to_label"}},
                                    gap=gap))
                    db.flush()
                elif gap:
                    existing.gap = True
                db.add(TransferCoin(transfer_id=transfer_id, coin_id=coin.id))
                if transfer_id in new_ids:
                    evaluate(db, "transfer", transfer_id, coin.id, {
                        **data, "time": data["time"].isoformat() + "Z", "gap": gap,
                        "entities": [item for item in (data["from_entity"], data["to_entity"]) if item],
                    })
            if cursor is None:
                cursor = TransferCursor(coin_id=coin.id)
                db.add(cursor)
            cursor.pricing_id = coin.pricing_id
            cursor.ids = list(rows) or (baseline.ids if baseline else [])
            cursor.last_poll, cursor.rate, cursor.interval = stamp, rate, interval
        return stamp + interval

    async def snapshots(self, job, extra=False):
        if job.options.get("balance_min") is None:
            raise ValueError("snapshots job requires balance_min")
        balance_min = job.options["balance_min"]
        stamp = self.clock()
        coins = snapshot_coins()
        with self.store.begin() as db:
            schedule = db.get(SnapshotSchedule, 1)
            extra_schedule = db.get(SnapshotBoostSchedule, 1)
            if not extra and schedule.pending_spacing is not None:
                # A previous process stopped after dispatch reservation but before
                # settling. The send time is unknown; wait a full slot from recovery.
                schedule.next_slot_at = max(schedule.next_slot_at, stamp + schedule.pending_spacing)
                schedule.pending_spacing = None
            if extra and extra_schedule.pending_spacing is not None:
                extra_schedule.next_slot_at = max(extra_schedule.next_slot_at, stamp + extra_schedule.pending_spacing)
                extra_schedule.pending_spacing = None
            next_slot = schedule.next_slot_at
        with self.store() as db:
            count = db.scalar(select(func.count()).select_from(coins))
            if not count:
                raise DistributionWait("no_eligible_snapshot_coin", stamp)
            due = func.max(func.coalesce(SnapshotCapture.last_attempt_at, 0),
                           func.coalesce(SnapshotBoost.last_attempt_at, 0)) + SnapshotBoost.interval_seconds
            boosted = db.execute(select(coins.c.id, due.label("due")).join(
                SnapshotBoost, SnapshotBoost.pricing_id == coins.c.id).outerjoin(
                SnapshotCapture, SnapshotCapture.pricing_id == coins.c.id).where(
                SnapshotBoost.until > stamp
            ).order_by(due, coins.c.id).limit(1)).first()
            extra_at = max(extra_schedule.next_slot_at, boosted.due) if boosted else float("inf")
            if extra:
                if not boosted or extra_at > stamp:
                    raise DistributionWait("waiting_for_snapshot_boost", extra_at if boosted else stamp)
                pricing_id = boosted.id
            elif next_slot <= stamp:
                pricing_id = db.scalar(select(coins.c.id).outerjoin(
                    SnapshotCapture, SnapshotCapture.pricing_id == coins.c.id).order_by(
                    SnapshotCapture.last_attempt_at, coins.c.id).limit(1))
            else:
                raise DistributionWait("waiting_for_snapshot_slot", next_slot)
        if pricing_id is None:
            raise DistributionWait("no_eligible_snapshot_coin", stamp)

        reserved_symbol = None

        def reserve(db, stamp):
            nonlocal reserved_symbol
            current = db.get(Job, job.id)
            if not current or not current.enabled or current.kind != job.kind or current.interval_seconds != job.interval_seconds:
                raise DistributionWait("snapshot_job_reconfigured", stamp)
            schedule = db.get(SnapshotSchedule, 1)
            extra_schedule = db.get(SnapshotBoostSchedule, 1)
            if not extra and schedule.next_slot_at > stamp:
                raise DistributionWait("waiting_for_snapshot_slot", schedule.next_slot_at)
            symbol = db.scalar(select(coins.c.symbol).where(coins.c.id == pricing_id))
            if symbol is None:
                raise DistributionWait("snapshot_coin_no_longer_eligible", stamp)
            # Reserve the slot and rotate the target in the same commit as account spacing,
            # before any upstream work. Failures and process interruption still consume it.
            spacing = current.interval_seconds / db.scalar(select(func.count()).select_from(coins))
            if extra:
                boost = db.get(SnapshotBoost, pricing_id)
                capture = db.get(SnapshotCapture, pricing_id)
                last = max(boost.last_attempt_at or 0, (capture.last_attempt_at or 0) if capture else 0) if boost else 0
                if (not boost or boost.until <= stamp or last + boost.interval_seconds > stamp or
                        extra_schedule.next_slot_at > stamp):
                    raise DistributionWait("snapshot_boost_reconfigured", stamp)
                extra_schedule.next_slot_at = stamp + spacing
                extra_schedule.pending_spacing = spacing
                boost.last_attempt_at = stamp
            else:
                schedule.next_slot_at = stamp + spacing
                schedule.pending_spacing = spacing
            reserved_symbol = symbol
            if not extra and (capture := db.get(SnapshotCapture, pricing_id)) is None:
                db.add(SnapshotCapture(pricing_id=pricing_id, last_attempt_at=stamp))
            elif not extra:
                capture.last_attempt_at = stamp

        interval = "7d"
        try:
            rows = await self.gate.get(None, BALANCE_PATH, balance_params(interval, balance_min, [pricing_id]), parse_balances,
                                       single=True, reserve=reserve)
        finally:
            if reserved_symbol is not None:
                # Browser readiness can delay the physical fetch after dispatch. Do not
                # let that delay leave the next account with an already overdue slot.
                with self.store.begin() as db:
                    schedule = db.get(SnapshotBoostSchedule if extra else SnapshotSchedule, 1)
                    if schedule.pending_spacing is not None:
                        schedule.next_slot_at = max(schedule.next_slot_at, self.clock() + schedule.pending_spacing)
                        schedule.pending_spacing = None
        with self.store.begin() as db:
            captured_at = datetime.fromtimestamp(self.clock(), timezone.utc).replace(tzinfo=None)
            snapshot = Snapshot(interval=interval, pricing_ids=[pricing_id], automatic_pricing_id=pricing_id,
                                created_at=captured_at, balance_min=balance_min, truncated=len(rows) == BALANCE_LIMIT)
            db.add(snapshot)
            db.flush()
            db.add_all(SnapshotRow(snapshot_id=snapshot.id, **row) for row in rows)
            evaluate_snapshot(db, snapshot, rows)
            capture = db.get(SnapshotCapture, pricing_id)
            if capture is None:
                capture = SnapshotCapture(pricing_id=pricing_id, last_attempt_at=None)
                db.add(capture)
            capture.last_captured_at, capture.last_symbol = captured_at, reserved_symbol
            return db.get(SnapshotSchedule, 1).next_slot_at

    async def snapshot_boosts(self, job):
        return await self.snapshots(job, extra=True)
