import asyncio
import logging
import secrets
import time
import unicodedata
from collections import defaultdict
from contextlib import asynccontextmanager, suppress
from datetime import date, datetime, timedelta, timezone
from dataclasses import replace
from importlib import import_module
from typing import Annotated, Literal
from zoneinfo import ZoneInfo

from fastapi import Depends, FastAPI, HTTPException, Query, Request, Response, WebSocket
from fastapi.responses import JSONResponse
from fastapi.exceptions import RequestValidationError
from fastapi.security import HTTPAuthorizationCredentials, HTTPBearer
from sqlalchemy import Integer, delete, func, or_, select, text
from sqlalchemy.exc import IntegrityError
from sqlalchemy.orm import Session

from . import schemas as s
from .coins import CoinCatalog, SEARCH_PATH, deployment_keys, search_candidates, sync_coin
from .hub import Hub
from .collectors import Collectors, snapshot_coins
from .prices import Prices
from .config import load_settings
from .login_session import LoginSessions
from . import novnc, managed_login_navigation
from .db import (Account, CatalogCache, CatalogExclusion, CatalogSettings, ChainObservation, Coin, CoinMapping, CoinPrice, Event, Exclusion, FuturesMapping, Job, PushLog, Rule, Snapshot,
                 SnapshotBoost, SnapshotCapture, SnapshotRow, Subscription, Transfer, TransferCoin, now, open_store)
from .scheduler import AccountUnavailable, DistributionWait, RequestGate, Scheduler
from .upstream import UpstreamError
from .browser.config import AccountConfig, proxy_parts
from .browser.timezone import detect_timezone

logger = logging.getLogger(__name__)

Page = Annotated[int, Query(ge=1, le=500)]
Offset = Annotated[int, Query(ge=0)]
bearer = HTTPBearer(auto_error=False)


def token_matches(value, settings):
    return bool(value) and secrets.compare_digest(value.encode(), settings.bearer_token.get_secret_value().encode())


def authorize(request: Request, credentials: Annotated[HTTPAuthorizationCredentials | None, Depends(bearer)]):
    if not credentials or not token_matches(credentials.credentials, request.app.state.settings):
        raise HTTPException(401, "Invalid bearer token", headers={"WWW-Authenticate": "Bearer"})


def db_session(request: Request):
    with request.app.state.store.begin() as db:
        yield db


DB = Annotated[Session, Depends(db_session, scope="function")]


def find(db, model, key):
    result = db.get(model, key)
    if result is None:
        raise HTTPException(404, "Resource not found")
    return result


def utc_naive(stamp):
    return stamp.astimezone(timezone.utc).replace(tzinfo=None) if stamp.tzinfo else stamp


def add_bounds(query, column, lower, upper):
    if lower is not None and upper is not None and lower > upper:
        raise HTTPException(422, "Lower bound exceeds upper bound")
    if lower is not None:
        query = query.where(column >= lower)
    if upper is not None:
        query = query.where(column <= upper)
    return query


def transfer_filters(query, filters):
    query = add_bounds(query, Transfer.time, utc_naive(filters.start) if filters.start else None,
                       utc_naive(filters.end) if filters.end else None)
    query = add_bounds(query, Transfer.usd, filters.min_usd, filters.max_usd)
    if filters.coin_id:
        query = query.where(Transfer.id.in_(select(TransferCoin.transfer_id).where(TransferCoin.coin_id == filters.coin_id)))
    if filters.entity:
        query = query.where(or_(Transfer.from_entity == filters.entity, Transfer.to_entity == filters.entity))
    if filters.address:
        query = query.where(or_(Transfer.from_address == filters.address, Transfer.to_address == filters.address))
    for field, value in ((Transfer.direction, filters.direction), (Transfer.chain, filters.chain), (Transfer.txhash, filters.txhash)):
        if value is not None:
            query = query.where(field == value)
    return query


def resource(app, path, model, request_model, response_model, *, key="id", key_type=s.Ref,
             generated=False, validate=None, remove=None, validate_update=None, after_save=None):
    route = f"/{path}"
    item_route = f"{route}/{{resource_id}}"
    auth = [Depends(authorize)]

    def list_items(db: DB):
        return db.scalars(select(model).order_by(getattr(model, key))).all()

    def get_item(resource_id: key_type, db: DB):
        return find(db, model, resource_id)

    def save(resource_id: key_type, body: request_model, db: DB):
        current = find(db, model, resource_id) if generated else db.get(model, resource_id)
        if not current:
            current = model(**{key: resource_id})
        if validate_update:
            validate_update(current, body)
        values = body.model_dump()
        if validate:
            validate(db, current, values)
        for field, value in values.items():
            setattr(current, field, value)
        db.add(current)
        db.flush()
        if after_save:
            after_save(db, current)
        return current

    def create(body: request_model, db: DB):
        current = model()
        values = body.model_dump()
        if validate:
            validate(db, current, values)
        for field, value in values.items():
            setattr(current, field, value)
        db.add(current)
        db.flush()
        return current

    def delete_item(resource_id: key_type, db: DB):
        current = find(db, model, resource_id)
        if remove:
            remove(db, current)
        db.delete(current)
        db.flush()
        return Response(status_code=204)

    def add(url, name, endpoint, method, schema=None, code=200):
        responses = {409: {"description": "Existing REST-only conditions were omitted"}} if (
            name == "put" and validate_update) else None
        app.add_api_route(url, endpoint, methods=[method], response_model=schema, status_code=code,
                          dependencies=auth, operation_id=f"{name}_{path}", responses=responses)

    add(route, "list", list_items, "GET", list[response_model])
    add(item_route, "get", get_item, "GET", response_model)
    add(item_route, "put", save, "PUT", response_model)
    add(item_route, "delete", delete_item, "DELETE", code=204)
    if generated:
        add(route, "create", create, "POST", response_model, 201)


def validate_account(db, current, values):
    if values["status"] == "active":
        values["pause_reason"] = None
    elif current.status != "paused":
        values["pause_reason"] = "manual"


def validate_job(db, current, values):
    if current.kind == "transfers":
        if (values["kind"] != current.kind or values["coin_id"] != current.coin_id or
                {k: v for k, v in values["options"].items() if v is not None} !=
                {k: v for k, v in current.options.items() if v is not None}):
            raise HTTPException(409, "Transfer job kind, coin and options cannot be changed")
    elif values["kind"] == "transfers":
        raise HTTPException(409, "Transfer jobs are created by subscriptions")
    if values["account_id"] is not None:
        find(db, Account, values["account_id"])
    if values["coin_id"]:
        find(db, Coin, values["coin_id"])
    values["next_run"] = 0
    values["wait_reason"] = None


def validate_subscription(db, current, values):
    find(db, Coin, current.coin_id)


# Fallback delay after a failed attempt; a successful run schedules itself from the observed transfer rate.
TRANSFER_RETRY_SECONDS = 60


def sync_transfer_job(db, subscription):
    """Keep the coin's transfer job in step with its subscription. The job uses any eligible account."""
    job = db.scalar(select(Job).where(Job.kind == "transfers", Job.coin_id == subscription.coin_id))
    if job is None:
        db.add(Job(kind="transfers", coin_id=subscription.coin_id, account_id=None, options={},
                   interval_seconds=TRANSFER_RETRY_SECONDS, enabled=subscription.enabled))
        return
    if subscription.enabled and not job.enabled:
        job.next_run, job.wait_reason = 0, None
    job.enabled = subscription.enabled


def sync_job_subscription(db, job):
    if job.kind == "transfers":
        subscription = db.get(Subscription, job.coin_id)
        if subscription:
            subscription.enabled = job.enabled


def remove_job(db, job):
    if job.kind == "transfers":
        subscription = db.get(Subscription, job.coin_id)
        if subscription:
            db.delete(subscription)


def remove_subscription(db, subscription):
    db.execute(delete(Job).where(Job.kind == "transfers", Job.coin_id == subscription.coin_id))


def sync_all_transfer_jobs(db):
    for subscription in db.scalars(select(Subscription)):
        sync_transfer_job(db, subscription)


def validate_rule_update(current, body):
    omitted = [field for field in s.REST_ONLY_RULE_CONDITIONS
               if current.conditions.get(field) is not None and field not in body.conditions.model_fields_set]
    if omitted:
        raise HTTPException(409, "Include existing rule conditions or set them to null explicitly: " + ", ".join(omitted))


def reclassify_catalog(db):
    cache = db.get(CatalogCache, "binance")
    if cache:
        CoinCatalog.reclassify(db, cache.payload)


def create_app(settings=None, upstream=None, *, catalog_transport=None, run_scheduler=True,
               timezone_detector=detect_timezone):
    @asynccontextmanager
    async def lifespan(app):
        config = settings or load_settings()
        client = upstream
        if client is None and config.upstream_factory:
            module, separator, factory = config.upstream_factory.partition(":")
            if not separator:
                raise ValueError("upstream_factory must be module:factory")
            client = getattr(import_module(module), factory)(config)
        store = open_store(config.database)
        with store.begin() as db:
            sync_all_transfer_jobs(db)
        app.state.settings, app.state.store, app.state.upstream = config, store, client
        app.state.accounts_lock = asyncio.Lock()
        app.state.timezone_detector = timezone_detector
        app.state.collectors = None
        app.state.gate = None
        app.state.hub = Hub(asyncio.get_running_loop())
        task = None
        scheduler = None
        try:
            if client is not None:
                gate = RequestGate(store, client, config)
                app.state.gate = gate
                gate.notify_account = notify_account
                catalog = CoinCatalog(store, gate, transport=catalog_transport, settings=config)
                collectors = Collectors(store, gate, config, catalog=catalog)
                app.state.collectors = collectors
                if run_scheduler:
                    scheduler = Scheduler(store, config, {
                        "transfers": collectors.transfers, "coin_catalog": catalog.refresh,
                        "snapshots": collectors.snapshots,
                        "snapshot_boosts": collectors.snapshot_boosts,
                        "prices": Prices(store, config, transport=catalog_transport).refresh,
                    }, gate=gate)
                    task = asyncio.create_task(scheduler.run())
            app.state.logins = LoginSessions(store, client, app.state.gate, config)
            app.state.logins.notify_account = notify_account
            with store() as db:
                for row in db.scalars(select(Account)):
                    app.state.hub.account(account_out(row, client), baseline=True)
            yield
        finally:
            if scheduler is None:
                scheduler = Scheduler(store, config, {}, gate=app.state.gate)
            scheduler.closing = True
            if app.state.gate:
                app.state.gate.closing = True
            if task:
                task.cancel()
                with suppress(asyncio.CancelledError):
                    await task
            await scheduler.drain(app.state.gate, config.shutdown_grace_seconds)
            if hasattr(app.state, "logins"):
                await app.state.logins.shutdown()
            if client is not None and callable(getattr(client, "aclose", None)):
                await client.aclose()
            store.kw["bind"].dispose()

    app = FastAPI(title="Tokenwatch", version="0.1.0", lifespan=lifespan)
    auth = [Depends(authorize)]
    managed_login_navigation.install(app)
    novnc.install(app)

    @app.post("/accounts/{account_id}/login", response_model=s.LoginSession, status_code=201, dependencies=auth)
    async def start_login(account_id: s.Ref, request: Request, body: s.LoginInput | None = None):
        return await request.app.state.logins.start(account_id, page=body.page if body else "login")

    @app.get("/accounts/{account_id}/login", response_model=s.LoginSession, dependencies=auth)
    async def get_login(account_id: s.Ref, request: Request, db: DB):
        find(db, Account, account_id)
        return request.app.state.logins.view(account_id)

    @app.post("/accounts/{account_id}/login/finish", response_model=s.AccountSession, dependencies=auth)
    async def finish_login(account_id: s.Ref, request: Request):
        return await request.app.state.logins.finish(account_id)

    @app.post("/accounts/{account_id}/login/cancel", response_model=s.LoginSession, dependencies=auth)
    async def cancel_login(account_id: s.Ref, request: Request):
        return await request.app.state.logins.cancel(account_id)

    @app.exception_handler(IntegrityError)
    async def conflict(_request, _error):
        return JSONResponse(status_code=409, content={"detail": "Resource conflicts with existing data"})

    @app.exception_handler(RequestValidationError)
    async def validation_error(request, error):
        if (request.url.path == "/accounts" and request.method == "POST" or
                request.url.path.startswith("/accounts/") and request.method == "PUT"):
            return JSONResponse(status_code=422, content={"detail": "Invalid account input"})
        from fastapi.encoders import jsonable_encoder
        return JSONResponse(status_code=422, content={"detail": jsonable_encoder(error.errors())})

    resource(app, "subscriptions", Subscription, s.SubscriptionInput, s.SubscriptionOut,
             key="coin_id", key_type=s.CoinRef, validate=validate_subscription,
             remove=remove_subscription, after_save=sync_transfer_job)
    resource(app, "jobs", Job, s.JobInput, s.JobOut, generated=True, key_type=int, validate=validate_job,
             remove=remove_job, after_save=sync_job_subscription)
    resource(app, "rules", Rule, s.RuleInput, s.RuleOut, generated=True, key_type=int, validate_update=validate_rule_update)

    @app.get("/entities", response_model=list[s.EntityRef], dependencies=auth, operation_id="list_entities")
    def list_entities(db: DB, q: str | None = None, limit: Annotated[int, Query(ge=1, le=5000)] = 50):
        rows = db.execute(text("""
            WITH ids AS (SELECT DISTINCT entity_id FROM snapshot_rows), entities AS (
                SELECT ids.entity_id AS id,
                    (SELECT r.entity_name FROM snapshot_rows r JOIN snapshots s ON s.id = r.snapshot_id
                     WHERE r.entity_id = ids.entity_id AND r.entity_name IS NOT NULL
                     ORDER BY s.created_at DESC, s.id DESC LIMIT 1) AS name,
                    (SELECT r.entity_type FROM snapshot_rows r JOIN snapshots s ON s.id = r.snapshot_id
                     WHERE r.entity_id = ids.entity_id
                     ORDER BY s.created_at DESC, s.id DESC LIMIT 1) AS entity_type
                FROM ids
            )
            SELECT id, name, entity_type FROM entities
            WHERE :q IS NULL OR instr(lower(id), lower(:q)) > 0 OR instr(lower(name), lower(:q)) > 0
            ORDER BY name, id LIMIT :limit
        """), {"q": q, "limit": limit}).mappings().all()
        return rows

    @app.get("/coins", response_model=list[s.CoinOut], dependencies=auth, operation_id="list_coins")
    def list_coins(db: DB, status: s.CoinStatus | None = None,
                   price_check_status: str | None = None):
        query = select(Coin).order_by(Coin.symbol, Coin.id)
        for column, value in ((Coin.status, status), (Coin.price_check_status, price_check_status)):
            if value is not None:
                query = query.where(column == value)
        return db.scalars(query).all()

    @app.get("/coins/{coin_id}", response_model=s.CoinOut, dependencies=auth, operation_id="get_coins")
    def get_coin(coin_id: s.CoinRef, db: DB):
        return find(db, Coin, coin_id)

    @app.get("/coin-catalog", response_model=s.CatalogStatus, dependencies=auth)
    def get_catalog_status(db: DB):
        cache = db.get(CatalogCache, "binance")
        return {"status": "validated" if cache and not cache.error else "unknown",
                "attempted_at": cache.attempted_at if cache else None,
                "refreshed_at": cache.refreshed_at if cache else None,
                "error": cache.error if cache else None}

    @app.get("/coin-catalog/search", dependencies=auth)
    async def search_catalog(request: Request, query: str):
        if any(unicodedata.category(char) == "Cc" for char in query):
            raise HTTPException(422, "Invalid query")
        query = query.strip()
        if not query or len(query) > 64:
            raise HTTPException(422, "Invalid query")
        gate = request.app.state.gate
        if gate is None:
            raise HTTPException(503, "No upstream account available")
        timeout = gate.upstream._config.request_timeout
        try:
            async with asyncio.timeout(timeout):
                while True:
                    try:
                        candidates = await gate.get(None, SEARCH_PATH, {"query": query}, search_candidates, single=True)
                        return {"query": query, "candidates": candidates}
                    except DistributionWait as exc:
                        if exc.reason == "no_eligible_account":
                            raise HTTPException(503, "No upstream account available") from None
                        await asyncio.sleep(max(0, exc.retry_at - gate.clock()))
        except (TimeoutError, AccountUnavailable):
            raise HTTPException(503, "Upstream unavailable") from None
        except UpstreamError:
            raise HTTPException(502, "Upstream request failed") from None

    @app.get("/coin-catalog/chains", response_model=list[s.ChainObservationOut], dependencies=auth)
    def list_chain_observations(db: DB):
        observed = defaultdict(list)
        for row in db.scalars(select(ChainObservation).order_by(ChainObservation.alpha_chain_id, ChainObservation.arkham_chain)):
            observed[row.alpha_chain_id].append(row.arkham_chain)
        return [{"alpha_chain_id": chain, "arkham_chains": names, "conflict": len(names) > 1}
                for chain, names in observed.items()]

    @app.post("/coin-catalog/rematch", response_model=s.RematchResult, dependencies=auth)
    def rematch_catalog(db: DB, body: s.RematchInput | None = None):
        statuses = body.statuses if body else ["no_match"]
        count = 0
        for coin in db.scalars(select(Coin).where(Coin.status.in_(statuses), Coin.match_status == "no_match")):
            keys = deployment_keys(coin.deployments)
            if len(keys) <= 1 or db.get(CoinMapping, coin.id) or db.get(Exclusion, coin.id):
                continue
            coin.searched_deployments = [list(min(keys))]
            coin.match_status = coin.match_reason = None
            sync_coin(db, coin)
            count += 1
        return {"count": count}

    @app.get("/coin-catalog/settings", response_model=s.CatalogSettingsInput, dependencies=auth)
    def get_catalog_settings(db: DB):
        return find(db, CatalogSettings, "matching")

    @app.put("/coin-catalog/settings", response_model=s.CatalogSettingsInput, dependencies=auth)
    def put_catalog_settings(body: s.CatalogSettingsInput, db: DB):
        row = db.merge(CatalogSettings(key="matching", **body.model_dump()))
        db.flush()
        return row

    @app.get("/coin-catalog/futures-mappings", response_model=list[s.FuturesMappingOut], dependencies=auth)
    def list_futures_mappings(db: DB):
        return db.scalars(select(FuturesMapping).order_by(FuturesMapping.base)).all()

    @app.put("/coin-catalog/futures-mappings/{base}", response_model=s.FuturesMappingOut, dependencies=auth)
    def put_futures_mapping(base: s.CatalogSymbol, body: s.FuturesMappingInput, db: DB):
        row = db.merge(FuturesMapping(base=base.upper(), symbol=body.symbol.upper()))
        db.flush()
        reclassify_catalog(db)
        return row

    @app.delete("/coin-catalog/futures-mappings/{base}", status_code=204, dependencies=auth)
    def delete_futures_mapping(base: s.CatalogSymbol, db: DB):
        db.delete(find(db, FuturesMapping, base.upper()))
        db.flush()
        reclassify_catalog(db)
        return Response(status_code=204)

    @app.get("/coin-catalog/exclusion-rules", response_model=list[s.CatalogExclusionOut], dependencies=auth)
    def list_catalog_exclusions(db: DB):
        return db.scalars(select(CatalogExclusion).order_by(CatalogExclusion.kind, CatalogExclusion.value)).all()

    @app.put("/coin-catalog/exclusion-rules/{kind}/{value}", response_model=s.CatalogExclusionOut, dependencies=auth)
    def put_catalog_exclusion(kind: s.PolicyKind, value: s.CatalogSymbol, body: s.ExclusionInput, db: DB):
        if kind == "flag" and value != "isLegalMoney":
            raise HTTPException(422, "Unknown Binance asset flag")
        row = db.merge(CatalogExclusion(kind=kind, value=value, reason=body.reason))
        db.flush()
        reclassify_catalog(db)
        return row

    @app.delete("/coin-catalog/exclusion-rules/{kind}/{value}", status_code=204, dependencies=auth)
    def delete_catalog_exclusion(kind: s.PolicyKind, value: s.CatalogSymbol, db: DB):
        db.delete(find(db, CatalogExclusion, (kind, value)))
        db.flush()
        reclassify_catalog(db)
        return Response(status_code=204)

    @app.get("/exclusions", response_model=list[s.ExclusionOut], dependencies=auth, operation_id="list_exclusions")
    def list_exclusions(db: DB):
        """List manual exclusions, excluding catalog-rule exclusions."""
        return db.scalars(select(Exclusion).order_by(Exclusion.coin_id)).all()

    @app.get("/exclusions/{coin_id}", response_model=s.ExclusionOut, dependencies=auth)
    def get_exclusion(coin_id: s.CoinRef, db: DB):
        """Get a manual exclusion by coin ID."""
        return find(db, Exclusion, coin_id)

    @app.put("/exclusions/{coin_id}", response_model=s.ExclusionOut, dependencies=auth)
    def put_exclusion(coin_id: s.CoinRef, body: s.ExclusionInput, db: DB):
        coin = find(db, Coin, coin_id)
        row = db.merge(Exclusion(coin_id=coin_id, reason=body.reason))
        db.flush()
        sync_coin(db, coin)
        return row

    @app.delete("/exclusions/{coin_id}", status_code=204, dependencies=auth)
    def delete_exclusion(coin_id: s.CoinRef, db: DB):
        db.delete(find(db, Exclusion, coin_id))
        db.flush()
        sync_coin(db, find(db, Coin, coin_id))
        return Response(status_code=204)

    def account_out(row, client):
        getter = getattr(client, "account_config", None)
        config, managed = getter(row.id) if getter else (None, False)
        gate = app.state.gate
        checked_at, status = gate.status_cache.get(row.id, (None, None)) if gate else (None, None)
        return {**s.AccountOut.model_validate(row).model_dump(), "managed": managed,
                "session_status": status, "session_checked_at": checked_at,
                "timezone": config.timezone if config else None, "persona": config.persona if config else None,
                "email": config.email if managed else None, "password": config.password if managed else None,
                "proxy_url": config.proxy_url if managed else None}

    def notify_account(account_id):
        try:
            with app.state.store() as db:
                row = db.get(Account, account_id)
                if row:
                    app.state.hub.account(account_out(row, app.state.upstream))
        except Exception:
            logger.exception("WebSocket account notification failed")

    async def timezone_for(account):
        try:
            zone = await app.state.timezone_detector(account)
            ZoneInfo(zone)
            return zone
        except Exception:
            raise HTTPException(502, "Cannot determine proxy timezone") from None

    @app.get("/accounts", response_model=list[s.AccountOut], dependencies=auth, operation_id="list_accounts")
    def list_accounts(db: DB, request: Request):
        return [account_out(row, request.app.state.upstream) for row in db.scalars(select(Account).order_by(Account.id))]

    @app.get("/accounts/{account_id}", response_model=s.AccountOut, dependencies=auth, operation_id="get_accounts")
    def get_account(account_id: s.Ref, db: DB, request: Request):
        return account_out(find(db, Account, account_id), request.app.state.upstream)

    @app.post("/accounts", response_model=s.AccountOut, status_code=201, dependencies=auth, operation_id="create_accounts")
    async def create_account(body: s.AccountCreate, request: Request):
        client = request.app.state.upstream
        if getattr(client, "manager_mode", False):
            raise HTTPException(409, "Accounts are provisioned by the operator in Browser Manager mode; "
                                     "add the profile in the Browser Manager configuration, then map it in the Tokenwatch browser configuration")
        if not callable(getattr(client, "add_account", None)):
            raise HTTPException(503, "Browser pool unavailable")
        try:
            proxy_parts(body.proxy_url)
        except ValueError:
            raise HTTPException(422, "Invalid account input") from None
        async with request.app.state.accounts_lock:
            with request.app.state.store.begin() as db:
                rows = db.scalars(select(Account)).all()
                proxy_ref = f"proxy-{body.email}"
                if any(row.id.casefold() == body.email.casefold() or row.proxy_ref == proxy_ref for row in rows):
                    raise HTTPException(409, "Account conflicts with existing data")
                used = {a.fingerprint_seed for a in getattr(client, "_accounts", {}).values()}
                seed = secrets.randbits(32)
                while seed in used:
                    seed = secrets.randbits(32)
                account = AccountConfig(body.email, body.proxy_url, seed, persona="windows",
                                        email=body.email, password=body.password)
                account = replace(account, timezone=await timezone_for(account))
                row = Account(id=body.email, proxy_ref=proxy_ref, status="active")
                db.add(row)
                db.flush()
                try:
                    await client.add_account(account)
                except ValueError:
                    raise HTTPException(409, "Account conflicts with existing data") from None
                except (OSError, UpstreamError):
                    raise HTTPException(503, "Browser pool unavailable") from None
                result = account_out(row, client)
            try:
                request.app.state.hub.account(result)
            except Exception:
                logger.exception("WebSocket account notification failed")
            return result

    @app.put("/accounts/{account_id}", response_model=s.AccountOut, dependencies=auth, operation_id="put_accounts")
    async def put_account(account_id: s.Ref, body: s.AccountInput, request: Request):
        client = request.app.state.upstream
        async with request.app.state.accounts_lock:
            with request.app.state.store.begin() as db:
                row = find(db, Account, account_id)
                values = body.model_dump(exclude_unset=True)
                if any(value is None for value in values.values()):
                    raise HTTPException(422, "Invalid account input")
                if "proxy_url" in values and getattr(client, "manager_mode", False):
                    raise HTTPException(409, "The proxy is managed by Browser Manager; on the server run "
                                             "browser-manager-admin set-proxy PROFILE_ID")
                getter = getattr(client, "account_config", None)
                config, managed = getter(account_id) if getter else (None, False)
                if {"proxy_url", "password"} & values.keys():
                    if not managed:
                        raise HTTPException(409, "Account is not managed")
                    proxy = values.get("proxy_url", config.proxy_url)
                    try:
                        proxy_parts(proxy)
                    except ValueError:
                        raise HTTPException(422, "Invalid account input") from None
                    updated = replace(config, proxy_url=proxy, password=values.get("password", config.password))
                    if proxy != config.proxy_url:
                        updated = replace(updated, timezone=await timezone_for(updated))
                    try:
                        await client.replace_account(updated)
                    except (OSError, UpstreamError):
                        raise HTTPException(503, "Browser pool unavailable") from None
                if "status" in values:
                    status_values = {"status": values["status"]}
                    validate_account(db, row, status_values)
                    for key, value in status_values.items():
                        setattr(row, key, value)
                db.flush()
                result = account_out(row, client)
            try:
                request.app.state.hub.account(result)
            except Exception:
                logger.exception("WebSocket account notification failed")
            return result

    @app.delete("/accounts/{account_id}", status_code=204, dependencies=auth, operation_id="delete_accounts")
    async def delete_account(account_id: s.Ref, request: Request):
        client = request.app.state.upstream
        async with request.app.state.accounts_lock:
            with request.app.state.store.begin() as db:
                row = find(db, Account, account_id)
                if getattr(client, "manager_mode", False):
                    raise HTTPException(409, "Accounts are removed by the operator in Browser Manager mode; "
                                             "remove the profile mapping from the Tokenwatch browser configuration")
                getter = getattr(client, "account_config", None)
                _, managed = getter(account_id) if getter else (None, False)
                if not managed or db.scalar(select(Job.id).where(Job.account_id == account_id).limit(1)) is not None:
                    raise HTTPException(409, "Account cannot be deleted")
                try:
                    await client.remove_account(account_id)
                except (OSError, UpstreamError):
                    raise HTTPException(503, "Browser pool unavailable") from None
                db.delete(row)
                db.flush()
            try:
                request.app.state.hub.deleted(account_id)
            except Exception:
                logger.exception("WebSocket account notification failed")
        return Response(status_code=204)

    @app.get("/accounts/{account_id}/session", response_model=s.AccountSession, dependencies=auth)
    async def account_session(account_id: s.Ref, db: DB, request: Request):
        find(db, Account, account_id)
        gate = request.app.state.gate
        return {"status": await gate.account_status(account_id) if gate else "unknown"}

    @app.get("/coins/{coin_id}/mapping", response_model=s.MappingInput, dependencies=auth)
    def get_mapping(coin_id: s.CoinRef, db: DB):
        return find(db, CoinMapping, coin_id)

    @app.post("/coins/{coin_id}/retry", response_model=s.CoinOut, dependencies=auth)
    def retry_coin(coin_id: s.CoinRef, db: DB):
        coin = find(db, Coin, coin_id)
        if coin.status != "match_failed":
            raise HTTPException(409, "Coin is not match_failed")
        coin.match_failures, coin.last_match_attempt = 0, None
        if db.get(CoinMapping, coin.id):
            coin.manual_status = "pending_support"
        else:
            coin.match_status = "pending_support" if coin.automatic_pricing_id else None
            coin.match_reason = None
        sync_coin(db, coin)
        return coin

    @app.put("/coins/{coin_id}/mapping", response_model=s.MappingInput, dependencies=auth)
    def put_mapping(coin_id: s.CoinRef, body: s.MappingInput, db: DB):
        coin = find(db, Coin, coin_id)
        db.merge(CoinMapping(coin_id=coin_id, pricing_id=body.pricing_id))
        db.flush()
        cache = db.get(CatalogCache, "binance")
        CoinCatalog.reclassify(db, cache.payload if cache else None)
        sync_coin(db, coin)
        coin.price_check_status = "manual"
        coin.price_check_ratio = coin.price_checked_at = coin.price_check_reason = None
        return body

    @app.delete("/coins/{coin_id}/mapping", status_code=204, dependencies=auth)
    def delete_mapping(coin_id: s.CoinRef, db: DB):
        coin = find(db, Coin, coin_id)
        db.delete(find(db, CoinMapping, coin_id))
        db.flush()
        cache = db.get(CatalogCache, "binance")
        CoinCatalog.reclassify(db, cache.payload if cache else None)
        sync_coin(db, coin)
        coin.price_check_status = coin.price_check_ratio = coin.price_checked_at = coin.price_check_reason = None
        return Response(status_code=204)

    @app.get("/transfers", response_model=list[s.TransferOut], dependencies=auth)
    def list_transfers(db: DB, coin_id: s.CoinRef | None = None, start: datetime | None = None, end: datetime | None = None,
                       min_usd: s.NonNegative | None = None, max_usd: s.NonNegative | None = None,
                       direction: s.TransferDirection | None = None, entity: str | None = None,
                       address: str | None = None, chain: str | None = None, txhash: str | None = None,
                       limit: Page = 100, offset: Offset = 0):
        filters = s.TransferFilters(coin_id=coin_id, start=start, end=end, min_usd=min_usd, max_usd=max_usd,
                                    direction=direction, entity=entity, address=address, chain=chain, txhash=txhash)
        query = transfer_filters(select(Transfer), filters)
        rows = db.scalars(query.order_by(Transfer.time.desc(), Transfer.id.desc()).offset(offset).limit(limit)).all()
        ids = {row.id: [] for row in rows}
        for transfer_id, symbol in db.execute(select(TransferCoin.transfer_id, TransferCoin.coin_id).where(
            TransferCoin.transfer_id.in_(ids)).order_by(TransferCoin.coin_id)):
            ids[transfer_id].append(symbol)
        return [{key: (ids[row.id] if key == "coin_ids" else getattr(row, key)) for key in s.TransferOut.model_fields}
                for row in rows]

    @app.get("/transfers/count", response_model=s.TransferCount, dependencies=auth, operation_id="count_transfers")
    def count_transfers(db: DB, filters: Annotated[s.TransferFilters, Query()]):
        return {"count": db.scalar(transfer_filters(select(func.count()).select_from(Transfer), filters))}

    @app.post("/transfers/delete", response_model=s.DeleteEventsResult, dependencies=auth, operation_id="delete_transfers")
    def delete_transfers(body: s.DeleteTransfersInput, db: DB):
        values = body.model_dump(include=set(s.TransferFilters.model_fields))
        if not body.all and not any(value is not None and (key not in ("entity", "address") or bool(value))
                                    for key, value in values.items()):
            raise HTTPException(422, "At least one filter or all=true is required")
        db.execute(text("BEGIN IMMEDIATE"))
        count = db.scalar(transfer_filters(select(func.count()).select_from(Transfer), body))
        if count != body.expected_count:
            raise HTTPException(409, f"Expected {body.expected_count} transfers, found {count}")
        ids = transfer_filters(select(Transfer.id), body).limit(1000)
        deleted = 0
        while True:
            result = db.execute(delete(Transfer).where(Transfer.id.in_(ids)).execution_options(synchronize_session=False))
            deleted += result.rowcount
            if not result.rowcount:
                break
        return {"deleted": deleted}

    @app.get("/events", response_model=list[s.EventOut], dependencies=auth)
    def list_events(db: DB, level: s.Level | None = None, kind: str | None = None, coin_id: s.CoinRef | None = None,
                    rule_id: int | None = None, read: bool | None = None, start: datetime | None = None,
                    end: datetime | None = None, limit: Page = 100, offset: Offset = 0):
        query = add_bounds(select(Event), Event.created_at, utc_naive(start) if start else None,
                           utc_naive(end) if end else None)
        for field, value in ((Event.level, level), (Event.kind, kind), (Event.coin_id, coin_id), (Event.rule_id, rule_id)):
            if value is not None:
                query = query.where(field == value)
        if read is not None:
            query = query.where(Event.read_at.is_not(None) if read else Event.read_at.is_(None))
        return db.scalars(query.order_by(Event.id.desc()).offset(offset).limit(limit)).all()

    @app.post("/events/delete", response_model=s.DeleteEventsResult, dependencies=auth, operation_id="delete_events")
    def delete_events(body: s.DeleteEventsInput, db: DB):
        db.execute(delete(PushLog).where(PushLog.event_id.in_(body.ids)))
        result = db.execute(delete(Event).where(Event.id.in_(body.ids)))
        return {"deleted": result.rowcount}

    @app.put("/events/{event_id}/read", response_model=s.EventOut, dependencies=auth)
    def mark_event_read(event_id: int, body: s.ReadInput, db: DB):
        row = find(db, Event, event_id)
        row.read_at = (row.read_at or now()) if body.read else None
        return row

    @app.get("/snapshot-curve", response_model=s.BalanceCurve, dependencies=auth)
    def snapshot_curve(coin_id: str, db: DB, entity_id: Annotated[list[str] | None, Query(min_length=1, max_length=100)] = None,
                       start: date | None = None, end: date | None = None,
                       granularity: Literal["snapshot", "day", "week", "month"] = "snapshot",
                       utc_offset_seconds: Annotated[int, Query(ge=-43200, le=50400)] = 0):
        day = func.date(Snapshot.created_at)
        chosen = add_bounds(select(Snapshot.id.label("id"), Snapshot.created_at.label("at"),
            Snapshot.truncated.label("truncated")).where(Snapshot.automatic_pricing_id == coin_id), day,
            start.isoformat() if start else None, end.isoformat() if end else None).subquery()
        series = {entity: [] for entity in entity_id or []}
        if granularity == "snapshot":
            snapshots = db.execute(select(chosen.c.at, chosen.c.truncated).order_by(chosen.c.at, chosen.c.id)).mappings().all()
            query = select(chosen.c.at, SnapshotRow.entity_id, SnapshotRow.entity_name, SnapshotRow.balance_unit).join(
                SnapshotRow, SnapshotRow.snapshot_id == chosen.c.id)
            if entity_id is not None:
                query = query.where(SnapshotRow.entity_id.in_(entity_id))
            rows = db.execute(query.order_by(chosen.c.at, chosen.c.id)).mappings()
        else:
            shifted = func.datetime(chosen.c.at, f"{utc_offset_seconds:+d} seconds")
            if granularity == "day":
                bucket = func.date(shifted)
            elif granularity == "week":
                weekday = (func.cast(func.strftime("%w", shifted), Integer) + 6) % 7
                bucket = func.date(shifted, func.printf("-%d days", weekday))
            else:
                bucket = func.strftime("%Y-%m", shifted)
            grouped = select(chosen, bucket.label("bucket")).subquery()
            ranked_snapshots = select(grouped.c.at, grouped.c.id,
                func.max(func.cast(grouped.c.truncated, Integer)).over(partition_by=grouped.c.bucket).label("truncated"),
                func.row_number().over(partition_by=grouped.c.bucket,
                    order_by=(grouped.c.at.desc(), grouped.c.id.desc())).label("rank")).subquery()
            snapshots = db.execute(select(ranked_snapshots.c.at, ranked_snapshots.c.truncated).where(
                ranked_snapshots.c.rank == 1).order_by(ranked_snapshots.c.at, ranked_snapshots.c.id)).mappings().all()
            query = select(grouped.c.at, grouped.c.id, SnapshotRow.entity_id, SnapshotRow.entity_name,
                SnapshotRow.balance_unit, func.row_number().over(
                    partition_by=(grouped.c.bucket, SnapshotRow.entity_id),
                    order_by=(grouped.c.at.desc(), grouped.c.id.desc())).label("rank")).join(
                        SnapshotRow, SnapshotRow.snapshot_id == grouped.c.id)
            if entity_id is not None:
                query = query.where(SnapshotRow.entity_id.in_(entity_id))
            ranked_rows = query.subquery()
            rows = db.execute(select(ranked_rows.c.at, ranked_rows.c.entity_id, ranked_rows.c.entity_name,
                ranked_rows.c.balance_unit).where(ranked_rows.c.rank == 1).order_by(
                    ranked_rows.c.at, ranked_rows.c.id)).mappings()
        for row in rows:
            series.setdefault(row.entity_id, []).append(row)
        return {"coin_id": coin_id, "snapshots": snapshots, "series": series}

    @app.get("/snapshot-coins", response_model=list[s.SnapshotCoinOut], dependencies=auth)
    def list_snapshot_coins(db: DB):
        coins = snapshot_coins()
        retained = select(Snapshot.automatic_pricing_id.label("id"), func.count().label("count")).where(
            Snapshot.automatic_pricing_id.is_not(None)).group_by(Snapshot.automatic_pricing_id).subquery()
        ids = select(coins.c.id).union(select(retained.c.id)).subquery()
        historical_symbol = select(func.min(Coin.symbol)).where(Coin.pricing_id == ids.c.id).correlate(ids).scalar_subquery()
        symbol = func.coalesce(coins.c.symbol, SnapshotCapture.last_symbol, historical_symbol, ids.c.id).label("symbol")
        result = [dict(row) for row in db.execute(select(ids.c.id, symbol, SnapshotCapture.last_captured_at,
            func.coalesce(retained.c.count, 0).label("snapshot_count")).outerjoin(
                coins, coins.c.id == ids.c.id).outerjoin(SnapshotCapture, SnapshotCapture.pricing_id == ids.c.id).outerjoin(
                retained, retained.c.id == ids.c.id).order_by(symbol, ids.c.id)).mappings()]
        prices = {}
        for coin, price in db.execute(select(Coin, CoinPrice).join(CoinPrice).order_by(Coin.symbol, Coin.id)):
            if coin.pricing_id:
                prices.setdefault(coin.pricing_id, price)
        stamp = time.time()
        boosts = {boost.pricing_id: boost for boost in db.scalars(select(SnapshotBoost).where(SnapshotBoost.until > stamp))}
        for coin in result:
            price, boost = prices.get(coin["id"]), boosts.get(coin["id"])
            coin.update(price=price.price if price else None,
                        change_24h_percent=price.change_24h_percent if price else None,
                        price_at=datetime.fromtimestamp(price.updated_at, timezone.utc) if price else None,
                        boost_until=datetime.fromtimestamp(boost.until, timezone.utc) if boost else None,
                        boost_interval_seconds=boost.interval_seconds if boost else None)
        # Rank snapshots once, then fetch only the four relevant daily snapshots in bulk.
        rows = db.execute(text("""
            WITH newest AS (
              SELECT automatic_pricing_id AS coin_id, date(max(created_at)) AS day
              FROM snapshots WHERE automatic_pricing_id IS NOT NULL GROUP BY automatic_pricing_id
            ), ranked AS (
              SELECT s.id, s.automatic_pricing_id AS coin_id, date(s.created_at) AS day,
                row_number() OVER (PARTITION BY s.automatic_pricing_id, date(s.created_at)
                  ORDER BY s.created_at DESC, s.id DESC) AS rank
              FROM newest n JOIN snapshots s ON s.automatic_pricing_id = n.coin_id
              WHERE date(s.created_at) IN (n.day, date(n.day, '-1 day'),
                                            date(n.day, '-3 days'), date(n.day, '-7 days'))
            ), daily AS (SELECT id, coin_id, day FROM ranked WHERE rank = 1)
            SELECT daily.coin_id, daily.day, newest.day AS newest_day, r.entity_id, r.balance_unit
            FROM daily JOIN newest ON newest.coin_id = daily.coin_id
            LEFT JOIN snapshot_rows r ON r.snapshot_id = daily.id
            WHERE daily.day IN (newest.day, date(newest.day, '-1 day'),
                                date(newest.day, '-3 days'), date(newest.day, '-7 days'))
        """)).mappings()
        daily = defaultdict(dict)
        newest_days = {}
        for row in rows:
            newest_days[row.coin_id] = date.fromisoformat(row.newest_day)
            balances = daily[(row.coin_id, row.day)]
            if row.entity_id is not None:
                balances[row.entity_id] = row.balance_unit
        for coin in result:
            today = newest_days.get(coin["id"])
            current = daily.get((coin["id"], today.isoformat()), {}) if today else {}
            held = [value for value in current.values() if value is not None]
            coin["holdings_units"] = sum(held) if held else None
            for days in (1, 3, 7):
                previous = daily.get((coin["id"], (today - timedelta(days=days)).isoformat()), {}) if today else {}
                matched = [entity for entity in current.keys() & previous.keys()
                           if current[entity] is not None and previous[entity] is not None]
                before = sum(previous[entity] for entity in matched)
                change = sum(current[entity] for entity in matched) - before if matched else None
                coin[f"change_{days}d_units"] = change
                coin[f"change_{days}d_percent"] = change / before * 100 if change is not None and before != 0 else None
        return result

    @app.get("/snapshots", response_model=list[s.SnapshotOut], dependencies=auth)
    def list_snapshots(coin_id: str, db: DB, limit: Page = 100, offset: Offset = 0):
        query = select(Snapshot).where(Snapshot.automatic_pricing_id == coin_id)
        return db.scalars(query.order_by(Snapshot.created_at.desc(), Snapshot.id.desc()).offset(offset).limit(limit)).all()

    @app.get("/snapshots/{snapshot_id}", response_model=s.SnapshotDetail, dependencies=auth)
    def get_snapshot(snapshot_id: int, db: DB):
        snapshot = s.SnapshotOut.model_validate(find(db, Snapshot, snapshot_id)).model_dump()
        rows = db.scalars(select(SnapshotRow).where(SnapshotRow.snapshot_id == snapshot_id)
                          .order_by(SnapshotRow.entity_id)).all()
        return {**snapshot, "rows": rows}

    @app.websocket("/ws/events")
    async def event_socket(websocket: WebSocket):
        header = websocket.headers.get("Authorization", "").split(maxsplit=1)
        if len(header) != 2 or header[0].lower() != "bearer" or not token_matches(header[1], app.state.settings):
            await websocket.close(code=1008)
            return
        store = app.state.store
        with store() as db:
            cursor = db.scalar(select(func.max(Event.id))) or 0
        queue = app.state.hub.subscribe()
        try:
            await websocket.accept()
        except BaseException:
            app.state.hub.unsubscribe(queue)
            raise
        receive = asyncio.create_task(websocket.receive())
        queued = asyncio.create_task(queue.get())
        try:
            while True:
                with store() as db:
                    batch = db.scalars(select(Event).where(Event.id > cursor, Event.push).order_by(Event.id).limit(100)).all()
                for row in batch:
                    await websocket.send_json({"type": "event", "data": s.EventOut.model_validate(row).model_dump(mode="json")})
                    with store.begin() as db:
                        db.add(PushLog(event_id=row.id))
                    cursor = row.id
                done, _ = await asyncio.wait((receive, queued), timeout=1, return_when=asyncio.FIRST_COMPLETED)
                if receive in done:
                    if receive.result()["type"] == "websocket.disconnect":
                        break
                    receive = asyncio.create_task(websocket.receive())
                if queued in done:
                    await websocket.send_json(queued.result())
                    queued = asyncio.create_task(queue.get())
        finally:
            receive.cancel()
            queued.cancel()
            app.state.hub.unsubscribe(queue)

    return app
